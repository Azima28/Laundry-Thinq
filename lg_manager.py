import os
import json
import asyncio
import threading
import time
from datetime import datetime
import requests
import uuid
import base64
from wideq.core_async import ClientAsync
from wideq.factory import get_lge_device
from config import MONITORING_INTERVAL, CONFIG_JSON_PATH, get_base_path, resolve_appdata_file
import database
from sse_manager import broadcast, latest_state

def get_message_id():
    return base64.urlsafe_b64encode(uuid.uuid4().bytes).decode('ascii').rstrip('=')

def get_pat_headers(pat, country):
    return {
        "Authorization": f"Bearer {pat}",
        "x-message-id": get_message_id(),
        "x-country": country,
        "x-client-id": "laundry-app-desktop-client",
        "x-api-key": "v6GFvkweNo7DK7yD3ylIZ9w52aKBU0eJ7wLXkSR3",
    }


def _get_customer_name(target_name):
    try:
        import machine_manager
        info = machine_manager.get_customer_info(target_name)
        if info and info.get("name"):
            return info.get("name")
    except Exception:
        pass
    return None


# Dynamic device list - auto-populated from LG ThinQ
discovered_devices = []
discovered_devices_lock = threading.Lock()
pat_devices_cache = None
_last_scan_attempt_time = 0
LG_CACHE_FILE = resolve_appdata_file("thinq_devices_cache.json")

_route_server_cache = {}
_route_server_cache_lock = threading.Lock()
_per_machine_fail_streak = {}
_per_machine_fail_streak_lock = threading.Lock()
LG_ROUTE_CACHE_TTL_SECS = 3600
LG_OFFLINE_FALLBACK_THRESHOLD = 2


def _should_enter_lg_offline_fallback(streak, is_rate_limit):
    return bool(is_rate_limit) or int(streak or 0) >= LG_OFFLINE_FALLBACK_THRESHOLD


def _resolve_route_server_cached(country):
    default_server = "https://api-kic.lgthinq.com"
    cc_key = (country or "ID").strip().upper() or "ID"
    with _route_server_cache_lock:
        cached = _route_server_cache.get(cc_key)
        if cached and (time.time() - cached[1]) < LG_ROUTE_CACHE_TTL_SECS:
            return cached[0]
    try:
        route_headers = {
            "x-message-id": get_message_id(),
            "x-country": country or "ID",
            "x-service-phase": "OP",
            "x-api-key": "v6GFvkweNo7DK7yD3ylIZ9w52aKBU0eJ7wLXkSR3",
        }
        r_route = requests.get(f"{default_server}/route", headers=route_headers, timeout=5)
        if r_route.status_code == 200:
            resolved = r_route.json().get("response", {}).get("apiServer", default_server)
            if resolved:
                resolved = str(resolved).rstrip("/")
                with _route_server_cache_lock:
                    _route_server_cache[cc_key] = (resolved, time.time())
                return resolved
    except Exception as e:
        print(f"[LG PAT] Route API warning: {e}")
    return default_server

class PatDeviceInfo:
    def __init__(self, dev_id, name, device_type):
        self.id = dev_id
        self.name = name
        self.deviceType = device_type

def _load_cached_pat_devices():
    """Load discovered ThinQ devices from persistent JSON cache or database fallback."""
    global pat_devices_cache, discovered_devices
    if pat_devices_cache:
        return pat_devices_cache
    if os.path.exists(LG_CACHE_FILE):
        try:
            with open(LG_CACHE_FILE, "r", encoding="utf-8") as f:
                cached_data = json.load(f)
            if isinstance(cached_data, list) and cached_data:
                loaded = []
                for d in cached_data:
                    loaded.append(PatDeviceInfo(
                        dev_id=d.get("deviceId") or d.get("id"),
                        name=d.get("alias") or d.get("name") or "LG_Device",
                        device_type=d.get("deviceType")
                    ))
                pat_devices_cache = loaded
                with discovered_devices_lock:
                    discovered_devices = [d.name.replace(' ', '_') for d in pat_devices_cache]
                print(f"[LG PAT] Loaded {len(pat_devices_cache)} devices from persistent cache: {discovered_devices}")
                return pat_devices_cache
        except Exception as e:
            print(f"[LG PAT] Error loading device cache: {e}")

    # Fallback to database registered machines if cache file not yet present
    try:
        db_m = database.get_all_machines()
        washers = [m for m in db_m if m.get("machine_type") == "cuci" or (m.get("url") and "cuci" in m.get("url", "").lower())]
        if washers:
            loaded = [
                PatDeviceInfo(
                    dev_id=w.get("url"),
                    name=w.get("url"),
                    device_type="WASHER"
                )
                for w in washers
            ]
            pat_devices_cache = loaded
            with discovered_devices_lock:
                discovered_devices = [d.name.replace(' ', '_') for d in pat_devices_cache]
            print(f"[LG PAT] Initialized {len(pat_devices_cache)} devices from database: {discovered_devices}")
            return pat_devices_cache
    except Exception as e:
        print(f"[LG PAT] Error loading fallback devices from DB: {e}")

    return []

def _save_cached_pat_devices(devices_list):
    """Save discovered ThinQ devices to persistent JSON cache."""
    if not devices_list:
        return
    try:
        data = []
        for d in devices_list:
            data.append({
                "deviceId": d.id,
                "alias": d.name,
                "deviceType": d.deviceType
            })
        with open(LG_CACHE_FILE, "w", encoding="utf-8") as f:
            json.dump(data, f, indent=2)
        print(f"[LG PAT] Saved {len(data)} devices to persistent cache.")
    except Exception as e:
        print(f"[LG PAT] Error saving device cache: {e}")

# Completion tracker - stores state transitions to log only once per cycle
# Format: { "machine_name": { "last_log": timestamp, "was_completed": bool } }
completion_tracker = {}
completion_tracker_lock = threading.Lock()
COMPLETION_DEDUPE_SECONDS = 300  # 5 minutes

# Smart polling tracking
# Format: { "machine_name": next_poll_timestamp }
per_machine_next_poll = {}
per_machine_next_poll_lock = threading.Lock()

def set_next_poll_time(entity_id, delay_seconds):
    """Set the next poll time for a machine."""
    with per_machine_next_poll_lock:
        per_machine_next_poll[entity_id] = time.time() + delay_seconds
        print(f"[SmartPoll] Force next poll for {entity_id} in {delay_seconds}s")

# ThinQ degradation / auto-bypass tracking
consecutive_failures = 0
MAX_FAILURES_BEFORE_DEGRADED = 10
thinq_degraded = False

def register_success():
    global consecutive_failures, thinq_degraded
    consecutive_failures = 0
    thinq_degraded = False

def register_failure():
    global consecutive_failures, thinq_degraded
    consecutive_failures += 1
    if consecutive_failures >= MAX_FAILURES_BEFORE_DEGRADED:
        if not thinq_degraded:
            print(f"[LG] ThinQ connection degraded! Reached {consecutive_failures} failures.")
        thinq_degraded = True

def auto_register_machines(devices_info):
    """Automatically register discovered ThinQ devices in sqlite database if not already present."""
    from datetime import datetime
    try:
        import database
        conn = database.get_db_connection()
        cursor = conn.cursor()

        # Ensure machines table exists
        cursor.execute("SELECT name FROM sqlite_master WHERE type='table' AND name='machines'")
        if not cursor.fetchone():
            conn.close()
            return

        # Fetch existing machines to check duplicates
        cursor.execute("SELECT url FROM machines")
        existing_urls = {row[0] for row in cursor.fetchall()}

        has_new = False
        for dev in devices_info:
            target_name = dev.name.replace(' ', '_')
            if target_name not in existing_urls:
                display_name = dev.name
                # Auto-detect category
                dev_lower = dev.name.lower()
                key = 'cuci'
                if any(x in dev_lower for x in ['dryer', 'pengering', 'dry', 'drying', 'pengeringan']):
                    key = 'pengering'

                created_at = datetime.now().strftime('%Y-%m-%d %H:%M:%S')

                cursor.execute(
                    "INSERT INTO machines (name, url, key, machine_type, created_at) VALUES (?, ?, ?, ?, ?)",
                    (display_name, target_name, key, key, created_at)
                )
                print(f"[LG] Auto-registered new machine in DB: {display_name} ({target_name}, type: {key})")
                has_new = True

        if has_new:
            conn.commit()

    except Exception as e:
        print(f"[LG] Error auto-registering machines: {e}")
    finally:
        try:
            conn.close()
        except:
            pass

def get_discovered_devices():
    """Return list of discovered LG ThinQ device names."""
    with discovered_devices_lock:
        return list(discovered_devices)

def get_manual_dryers():
    """Return list of manual dryer names from config."""
    config = load_lg_config()
    return list(config.get("dryer_triggers", {}).keys())

def load_triggers():
    """Load machine triggers from config.json (ThinQ machines)."""
    config = load_lg_config()
    return config.get("machine_triggers", {})

def load_dryer_triggers():
    """Load dryer triggers from config.json (Manual machines)."""
    config = load_lg_config()
    return config.get("dryer_triggers", {})

def get_trigger_url(device_name):
    """Get trigger URL for a device (checks both ThinQ and Manual triggers)."""
    # Check manual dryers first
    dryers = load_dryer_triggers()
    if device_name in dryers:
        url = dryers.get(device_name, "")
        return url if url else None

    # Then check ThinQ machines
    triggers = load_triggers()
    url = triggers.get(device_name, "")
    return url if url else None

def save_triggers(triggers):
    """Save machine triggers to config.json."""
    config = load_lg_config()
    config["machine_triggers"] = triggers
    return save_lg_config(config)

def sync_triggers(devices):
    """Sync config.json triggers with discovered devices. Add new devices with empty URLs."""
    triggers = load_triggers()
    updated = False
    for device in devices:
        if device not in triggers:
            triggers[device] = ""
            updated = True
    if updated:
        save_triggers(triggers)
        print(f"[LG] config.json triggers updated with new devices")
    return triggers

def load_lg_config():
    import config
    cfg = config.get_config()
    if not cfg:
        return {"country": "ID", "language": "id-ID", "refresh_token": None}
    return cfg

def save_lg_config(config_dict):
    import config
    return config.save_config(config_dict)

def _is_lg_db_machine(m):
    """Return True if a machines table row represents an LG ThinQ washer (not manual or Tuya dryer)."""
    m_type = str(m.get("machine_type") or "").strip().lower()
    m_key = str(m.get("key") or "").strip().lower()
    m_url = str(m.get("url") or "").strip()
    if m_type == "pengering" or m_key in ("pengering", "kering", "dry", "manual"):
        return False
    if m_url == "-":
        return False
    return True


def _resolve_lg_target_from_db(m):
    """Extract canonical LG ThinQ entity name regardless of SetupWizard/ThinQSettings/legacy origin."""
    m_url = str(m.get("url") or "").strip()
    m_key = str(m.get("key") or "").strip()
    m_name = str(m.get("name") or "").strip()
    if m_url and m_url not in ("-", "api/washer/state") and not m_url.startswith("http"):
        return m_url.replace(" ", "_")
    if m_key and m_key.lower() not in ("cuci", "manual", "pengering", "kering", "dry"):
        return m_key.replace(" ", "_")
    return m_name.replace(" ", "_")


def reload_devices_from_db():
    """Memuat ulang daftar perangkat LG ThinQ dari database lokal machines."""
    global discovered_devices
    try:
        machines_data = database.get_all_machines()
        lg_devs = []
        for m in machines_data:
            if not _is_lg_db_machine(m):
                continue
            target = _resolve_lg_target_from_db(m)
            if target and target not in lg_devs:
                lg_devs.append(target)
        with discovered_devices_lock:
            discovered_devices = lg_devs
        print(f"[LG] Reloaded {len(lg_devs)} ThinQ devices from database: {lg_devs}")
    except Exception as e:
        print(f"[LG] Error reloading devices from DB: {e}")

def discover_thinq_devices(force=False):
    """Mengambil daftar perangkat ThinQ langsung dari LG API (on-demand / caching)."""
    global pat_devices_cache, discovered_devices, _last_scan_attempt_time

    # 1. Load from persistent cache first if in-memory cache is empty
    if not pat_devices_cache:
        _load_cached_pat_devices()

    now = time.time()
    # 2. Cooldown guard to avoid spamming LG API (especially on 401 rate limits)
    cooldown = 86400 if pat_devices_cache else 120
    if not force and (now - _last_scan_attempt_time) < cooldown:
        res = []
        if pat_devices_cache:
            for d in pat_devices_cache:
                res.append({
                    "deviceId": d.id,
                    "alias": d.name,
                    "deviceType": d.deviceType
                })
        return res

    config = load_lg_config()
    pat_token = config.get("pat_token")
    country = config.get("country", "ID")
    if not pat_token:
        print("[LG PAT] discover_thinq_devices: No PAT token in config")
        return []

    _last_scan_attempt_time = now
    try:
        print("[LG PAT] Scanning devices from ThinQ API...")
        headers = get_pat_headers(pat_token, country)
        r_route = "https://api-kic.lgthinq.com"
        try:
            route_headers = {
                "x-message-id": get_message_id(),
                "x-country": country,
                "x-service-phase": "OP",
                "x-api-key": "v6GFvkweNo7DK7yD3ylIZ9w52aKBU0eJ7wLXkSR3",
            }
            r_r = requests.get(f"{r_route}/route", headers=route_headers, timeout=5)
            if r_r.status_code == 200:
                r_route = r_r.json().get("response", {}).get("apiServer", r_route)
        except Exception as re:
            print(f"[LG PAT] Route scan warning: {re}")

        r_devs = requests.get(f"{r_route}/devices", headers=headers, timeout=10)
        if r_devs.status_code == 200:
            devs_data = r_devs.json().get("response", [])
            pat_devices_cache = [
                PatDeviceInfo(
                    dev_id=d.get("deviceId"),
                    name=d.get("deviceInfo", {}).get("alias") or d.get("deviceInfo", {}).get("modelName") or "LG_Device",
                    device_type=d.get("deviceInfo", {}).get("deviceType")
                )
                for d in devs_data
            ]
            _save_cached_pat_devices(pat_devices_cache)
            auto_register_machines(pat_devices_cache)
            register_success()

            with discovered_devices_lock:
                discovered_devices = [d.name.replace(' ', '_') for d in pat_devices_cache]
            sync_triggers(discovered_devices)
        else:
            print(f"[LG PAT] Scan failed with code {r_devs.status_code}: {r_devs.text}")
            # If scan failed, ensure we don't scan again for at least 120s
            _last_scan_attempt_time = now
    except Exception as e:
        print(f"[LG PAT] Exception during scan: {e}")
        _last_scan_attempt_time = now

    res = []
    if pat_devices_cache:
        for d in pat_devices_cache:
            res.append({
                "deviceId": d.id,
                "alias": d.name,
                "deviceType": d.deviceType
            })
    return res

def _get_fallback_remaining_time(target_name):
    try:
        import machine_manager
        with machine_manager.machine_status_lock:
            end_time = machine_manager.machine_status.get(target_name)
        if end_time:
            from datetime import datetime
            rem = (end_time - datetime.now()).total_seconds()
            if rem > 0:
                m = int(rem) // 60
                s = int(rem) % 60
                return f"{m}:{s:02d}", rem
            else:
                return "0:00", rem
        else:
            # Fallback to database active timer record if memory status was not populated
            import database
            db_timer = database.get_active_timer(target_name)
            if db_timer:
                last_remain = db_timer.get("last_remain_seconds")
                if last_remain is not None and last_remain > 0:
                    from datetime import datetime, timedelta
                    now = datetime.now()
                    new_end = now + timedelta(seconds=last_remain)
                    with machine_manager.machine_status_lock:
                        machine_manager.machine_status[target_name] = new_end
                    m = int(last_remain) // 60
                    s = int(last_remain) % 60
                    return f"{m}:{s:02d}", last_remain
    except Exception as e:
        print(f"[Fallback] Error in _get_fallback_remaining_time for {target_name}: {e}")
    return None, 0

def _update_running_machine_fallback(target_name, status_ready, cust_name):
    if status_ready != "ready" or (cust_name and cust_name not in ("", "-", "None", "null")):
        is_running_state = False
        is_booking_only = False
        try:
            import machine_manager
            with machine_manager.state_transitions_lock:
                tracker = dict(machine_manager.state_transitions.get(target_name, {}))
            if tracker.get("cycle_completed", False):
                return False
            is_running_state = bool(tracker.get("saw_running") or tracker.get("wa_start_sent"))
        except Exception:
            pass

        # Also check database flag (strictly is_running == 1, NEVER mere booking customer_name!)
        if not is_running_state:
            try:
                import database
                db_t = database.get_active_timer(target_name)
                if db_t:
                    if db_t.get("is_running"):
                        is_running_state = True
                    elif int(db_t.get("duration_minutes") or 0) <= 5:
                        is_booking_only = True
            except Exception:
                pass

        if is_running_state:
            fb_time, fb_sec = _get_fallback_remaining_time(target_name)
            if fb_time:
                output = f"{target_name}|Running|Running (Offline)|{fb_time}|-|-|0|{cust_name}"
                latest_state[target_name] = output
                broadcast(output)

                try:
                    import database
                    database.update_active_timer_checkpoint(
                        target_name,
                        remain_seconds=fb_sec,
                        run_state="Running (Offline)",
                        is_running=1
                    )
                except Exception:
                    pass

                if fb_sec <= 0:
                    print(f"[Fallback] Backup timer expired for {target_name} while offline, triggering completion.")
                    try:
                        import machine_manager
                        machine_manager.on_thinq_state_change(target_name, "Completed", "0:00", is_completed=True)
                    except Exception as e:
                        print(f"[Fallback] Error triggering completion for {target_name}: {e}")
                return True
        elif is_booking_only or status_ready != "ready":
            # Unstarted 5-minute booking: keep Idle booking display and expire cleanly if countdown elapsed
            fb_time, fb_sec = _get_fallback_remaining_time(target_name)
            if fb_time and fb_sec > 0:
                output = f"{target_name}|Ready|Idle|{fb_time}|-|-|0|{cust_name}"
                latest_state[target_name] = output
                broadcast(output)
                return True
            elif fb_time is not None and fb_sec <= 0:
                print(f"[Fallback] Unstarted booking expired for {target_name} during offline poll, auto-releasing without WA.")
                try:
                    import machine_manager
                    machine_manager._expire_booking(target_name)
                except Exception as e:
                    print(f"[Fallback] Error expiring booking for {target_name}: {e}")
                return True
    return False

def _check_all_running_machines_fallback():
    try:
        import machine_manager
        with machine_manager.machine_status_lock:
            active_machines = list(machine_manager.machine_status.keys())

        for target_name in active_machines:
            existing = latest_state.get(target_name, "")
            parts = existing.split("|") if existing else []
            run_st = parts[2] if len(parts) > 2 else ""

            # If the machine is ALREADY reporting live online sensor data from LG ThinQ, DO NOT overwrite with fallback!
            if len(parts) >= 6 and "Offline" not in run_st and (machine_manager._is_active_run_state(run_st) or run_st in ("Completed", "Idle", "Standby", "Initial", "Error")):
                continue

            is_running_state = False
            try:
                with machine_manager.state_transitions_lock:
                    tracker = machine_manager.state_transitions.get(target_name, {})
                    is_running_state = tracker.get("wa_start_sent", False)
            except Exception:
                pass

            if is_running_state:
                cust_name = _get_customer_name(target_name) or "-"
                _update_running_machine_fallback(target_name, "unready", cust_name)
    except Exception as e:
        print(f"[Fallback] Error in global fallback check: {e}")

async def lg_polling_loop():
    """Background loop to fetch machine status from LG ThinQ (official PAT API only)."""
    global pat_devices_cache, discovered_devices
    print("[LG] Starting Polling Loop...")
    
    # Load devices list from DB initially
    reload_devices_from_db()
    
    # Cache for official PAT devices list to avoid rate limits
    PAT_DEVICES_FETCH_INTERVAL = 86400  # refresh list once every 24 hours (fallback)
    first_run = True
    
    while True:
        if not first_run:
            await asyncio.sleep(MONITORING_INTERVAL)
        first_run = False
        
        config = load_lg_config()
        
        # --- AUTO BYPASS WHEN DEGRADED ---
        global thinq_degraded
        if thinq_degraded:
            if not hasattr(lg_polling_loop, "degraded_retry_counter"):
                lg_polling_loop.degraded_retry_counter = 0
            lg_polling_loop.degraded_retry_counter += 1
            
            # Check every 2 minutes (120 seconds) based on MONITORING_INTERVAL (default 5s)
            cycles_to_wait = max(1, 120 // MONITORING_INTERVAL)
            
            if lg_polling_loop.degraded_retry_counter % cycles_to_wait != 1:
                # Behave like bypass/simulation mode (ONLY for washer / cuci machines, never overwrite Tuya dryers!)
                try:
                    db_m = database.get_all_machines()
                    devices_to_poll = [
                        m.get("name").replace(' ', '_')
                        for m in db_m
                        if str(m.get("key") or "").lower() != "pengering"
                        and str(m.get("machine_type") or "").lower() != "pengering"
                    ]
                    if not devices_to_poll:
                        devices_to_poll = ["Mesin_Cuci_1", "Mesin_Cuci_2", "Mesin_Cuci_3", "Mesin_Cuci_4", "Mesin_Cuci_5"]
                except Exception:
                    devices_to_poll = ["Mesin_Cuci_1", "Mesin_Cuci_2", "Mesin_Cuci_3", "Mesin_Cuci_4", "Mesin_Cuci_5"]
                sync_triggers(devices_to_poll)
                
                for target_name in devices_to_poll:
                    try:
                        import machine_manager
                        status_ready = machine_manager.get_machine_status(target_name)
                    except Exception:
                        status_ready = "ready"
                        
                    cust_name = _get_customer_name(target_name) or "-"
                    if status_ready == "ready":
                        output = f"{target_name}|Ready|Idle|--:--|-|-|0|{cust_name}"
                        latest_state[target_name] = output
                        broadcast(output)
                    else:
                        _update_running_machine_fallback(target_name, status_ready, cust_name)
                continue

        pat_token = config.get("pat_token")
        if not pat_token:
            print("[LG] No PAT token found in config.json. Please configure PAT Token in Settings.")
            await asyncio.sleep(30)
            continue
            
        # --- OFFICIAL REST PAT API FLOW ---
        try:
            country = config.get("country", "ID")
            headers = get_pat_headers(pat_token, country)
            
            # Resolve route server (cached 1h to avoid extra HTTPS failures every cycle)
            api_server = _resolve_route_server_cached(country)
            
            # Load or Scan devices on start/request (with persistent cache fallback)
            if not pat_devices_cache:
                discover_thinq_devices(force=False)
                if not pat_devices_cache:
                    await asyncio.sleep(15)
                    continue
            
            # Filter ThinQ devices based on database (supports ThinQ Settings, Setup Wizard, & Legacy registrations)
            try:
                db_m = database.get_all_machines()
                db_active_targets = set()
                for m in db_m:
                    if not _is_lg_db_machine(m):
                        continue
                    t_canon = _resolve_lg_target_from_db(m)
                    if t_canon:
                        db_active_targets.add(t_canon.lower())
                    m_name = str(m.get("name") or "").strip().replace(" ", "_")
                    if m_name:
                        db_active_targets.add(m_name.lower())
                devices_info = [
                    d for d in (pat_devices_cache or [])
                    if not db_active_targets or d.name.replace(" ", "_").lower() in db_active_targets
                ]
            except Exception as db_err:
                print(f"[LG PAT] Error filtering registered machines: {db_err}")
                devices_info = pat_devices_cache or []
            
            # Stagger initial poll scheduling for discovered devices so they don't poll concurrently
            for idx, dev in enumerate(devices_info):
                t_name = dev.name.replace(' ', '_')
                with per_machine_next_poll_lock:
                    if t_name not in per_machine_next_poll:
                        # Space devices 25 seconds apart
                        per_machine_next_poll[t_name] = time.time() + (idx * 25)

            def poll_pat_device(dev):
                global consecutive_failures, thinq_degraded
                target_name = dev.name.replace(' ', '_')
                current_time = time.time()

                # 1. Check if the machine is active / has active timer
                try:
                    import machine_manager
                    status_ready = machine_manager.get_machine_status(target_name)
                except Exception:
                    status_ready = "ready"

                # 2. Smart adaptive polling: check if it's time to poll
                with per_machine_next_poll_lock:
                    next_poll = per_machine_next_poll.get(target_name, 0)
                if current_time < next_poll:
                    return

                def _handle_pat_poll_failure(is_rate_limit=False, err_msg=None):
                    with _per_machine_fail_streak_lock:
                        streak = _per_machine_fail_streak.get(target_name, 0) + 1
                        _per_machine_fail_streak[target_name] = streak
                    use_fallback = _should_enter_lg_offline_fallback(streak, is_rate_limit)
                    if is_rate_limit:
                        backoff = 300
                        print(f"[LG PAT] Rate limit/quota reached on {target_name}, backing off {backoff}s (5 menit) to recover API quota...")
                    elif use_fallback:
                        backoff = 30
                        if err_msg:
                            print(f"[LG PAT] Error polling {target_name} (streak {streak}): {err_msg}")
                    else:
                        backoff = 10
                        if err_msg:
                            print(f"[LG PAT] Transient glitch polling {target_name} (1/{LG_OFFLINE_FALLBACK_THRESHOLD}, retry in 10s): {err_msg}")
                    if use_fallback:
                        cust_name = _get_customer_name(target_name) or "-"
                        if not _update_running_machine_fallback(target_name, status_ready, cust_name):
                            if target_name not in latest_state:
                                latest_state[target_name] = f"{target_name}|Ready|Idle|--:--|-|-|0|-"
                                broadcast(latest_state[target_name])
                    elif target_name not in latest_state:
                        latest_state[target_name] = f"{target_name}|Ready|Idle|--:--|-|-|0|-"
                        broadcast(latest_state[target_name])
                    with per_machine_next_poll_lock:
                        per_machine_next_poll[target_name] = current_time + backoff

                try:
                    r_state = None
                    state_url = f"{api_server}/devices/{dev.id}/state"
                    for attempt in range(2):
                        try:
                            req_headers = headers.copy()
                            req_headers["x-message-id"] = get_message_id()
                            r_state = requests.get(state_url, headers=req_headers, timeout=10)
                            break
                        except requests.RequestException:
                            if attempt == 0:
                                time.sleep(0.3)
                            else:
                                raise
                    if r_state.status_code == 200:
                        # Reset connectivity failures on successful API call
                        register_success()
                        with _per_machine_fail_streak_lock:
                            _per_machine_fail_streak[target_name] = 0

                        state_resp = r_state.json().get("response", [{}])
                        state_data = state_resp[0] if isinstance(state_resp, list) and state_resp else {}

                        # Parse state and parameters
                        run_state_obj = state_data.get("runState", {})
                        current_state_val = run_state_obj.get("currentState") if isinstance(run_state_obj, dict) else str(run_state_obj)
                        if not current_state_val:
                                current_state_val = "unknown"

                        raw_state_str = str(current_state_val).upper()
                        if raw_state_str in ["POWER_OFF", "POWEROFF", "OFF"]:
                            state = "Ready"
                            run_state = "Idle"
                        elif raw_state_str in ["INITIAL", "INIT", "STANDBY", "STAND_BY", "POWER_ON", "POWERON"]:
                            state = "Ready"
                            run_state = "Standby"
                        elif "PAUSE" in raw_state_str:
                            state = "Running"
                            run_state = "Pause"
                        elif "ERROR" in raw_state_str or "FAULT" in raw_state_str or raw_state_str in ["DIAGNOSIS"]:
                            state = "ERROR"
                            run_state = "Error"
                        elif raw_state_str in [
                            "RUNNING", "RUN", "WASHING", "RINSING", "SPINNING",
                            "DRYING", "DETECTING", "COOLING", "WRINKLE_CARE",
                            "SOAK", "STEAM_SOFTENING", "RINSE_HOLD", "TUB_CLEAN",
                            "ADD_DRAIN", "DEHYDRATION"
                        ]:
                            state = "Running"
                            run_state = current_state_val.capitalize()
                        elif raw_state_str in ["END", "COMPLETE", "COMPLETED"]:
                            state = "Ready"
                            run_state = "Completed"
                        else:
                            state = "Ready"
                            run_state = current_state_val.capitalize()

                        timer_data = state_data.get("timer", {})
                        washer_data = state_data.get("washer", {})
                        dryer_data = state_data.get("dryer", {})

                        rem_h = 0
                        rem_m = 0
                        if isinstance(timer_data, dict):
                            rem_h = int(timer_data.get("remainHour", 0) or timer_data.get("remainTimeHour", 0) or 0)
                            rem_m = int(timer_data.get("remainMinute", 0) or timer_data.get("remainTimeMinute", 0) or 0)

                        if not (rem_h or rem_m):
                            if isinstance(washer_data, dict):
                                rem_h = int(washer_data.get("remainHour", 0) or washer_data.get("remainTimeHour", 0) or 0)
                                rem_m = int(washer_data.get("remainMinute", 0) or washer_data.get("remainTimeMinute", 0) or 0)
                            elif isinstance(dryer_data, dict):
                                rem_h = int(dryer_data.get("remainHour", 0) or dryer_data.get("remainTimeHour", 0) or 0)
                                rem_m = int(dryer_data.get("remainMinute", 0) or dryer_data.get("remainTimeMinute", 0) or 0)

                        if not (rem_h or rem_m):
                            rem_h = int(state_data.get("remainHour", 0) or 0)
                            rem_m = int(state_data.get("remainMinute", 0) or state_data.get("remainTime", 0) or 0)

                        remain_time = f"{rem_h}:{rem_m:02d}" if (rem_h or rem_m) else "--:--"
                        raw_thinq_remain = remain_time
                        fb_sec_used = None

                        if (remain_time == "--:--" or not remain_time) and state == "Running" and run_state != "Detecting":
                            fb_time, fb_sec = _get_fallback_remaining_time(target_name)
                            if fb_time:
                                remain_time = fb_time
                                fb_sec_used = fb_sec

                        current_course = "-"
                        error_msg = "-"

                        is_run_completed = raw_state_str in ["END", "COMPLETE", "COMPLETED"]
                        completed_str = "1" if is_run_completed else "0"

                        with completion_tracker_lock:
                            tracker = completion_tracker.get(target_name, {"last_log": 0, "was_completed": False})
                            now = time.time()
                            if is_run_completed and not tracker.get("was_completed", False):
                                if (now - tracker.get("last_log", 0)) > COMPLETION_DEDUPE_SECONDS:
                                    database.log_machine_completion(target_name)
                                    tracker["last_log"] = now
                                    broadcast(f"ML_LOG|{datetime.now().strftime('%Y-%m-%d %H:%M:%S')}|{target_name}")
                            tracker["was_completed"] = is_run_completed
                            completion_tracker[target_name] = tracker

                        import machine_manager
                        try:
                            # Pass live ThinQ HH:MM (or '--:--'), NEVER MM:SS fallback, into state machine
                            machine_manager.on_thinq_state_change(target_name, run_state, raw_thinq_remain, is_run_completed)
                        except Exception as wa_err:
                            print(f"[LG PAT] WA notification error for {target_name}: {wa_err}")

                        # Refresh status & customer after state transition
                        status_ready = machine_manager.get_machine_status(target_name)
                        cust_name = _get_customer_name(target_name)

                        # If machine still reports stale END/Completed while a fresh booking hasn't started yet,
                        # preserve booking display instead of overwriting with Completed.
                        display_state = state
                        display_run_state = run_state
                        display_remain = remain_time
                        display_completed = completed_str
                        if is_run_completed and status_ready == "unready" and cust_name:
                            with machine_manager.state_transitions_lock:
                                tr_now = machine_manager.state_transitions.get(target_name, {})
                                saw_run_now = tr_now.get("saw_running", False)
                            if not saw_run_now:
                                rem_b = machine_manager.get_remaining_seconds(target_name)
                                display_state = "Ready"
                                display_run_state = "Idle"
                                display_remain = f"{rem_b // 60}:{rem_b % 60:02d}" if rem_b > 0 else "--:--"
                                display_completed = "0"

                        output = f"{target_name}|{display_state}|{display_run_state}|{display_remain}|{current_course}|{error_msg}|{display_completed}|{cust_name if cust_name else '-'}"

                        latest_state[target_name] = output
                        broadcast(output)

                        # Calculate and set the next smart polling time using live ThinQ HH:MM (or fallback seconds)
                        remain_minutes = machine_manager._parse_thinq_remain_minutes(raw_thinq_remain)
                        if remain_minutes is None:
                            if fb_sec_used is not None:
                                remain_minutes = max(0, int(fb_sec_used) // 60)
                            else:
                                remain_minutes = 999

                        # Load dynamic intervals with quota safety minimums
                        cfg_idle = max(180, int(config.get("interval_idle", 180)))        # Tahap 1: 3 menit (180s)
                        cfg_booking = max(60, int(config.get("interval_booking", 120)))   # Tahap 2: 2 menit (120s)
                        cfg_run_high = max(60, int(config.get("interval_running_high", 120))) # Tahap 4 Fase A: 2 menit (120s)
                        cfg_run_low = int(config.get("interval_running_low", 30))         # Tahap 4 Fase B & C: 30 detik

                        # Calculate and set dynamic interval based on the 5 lifecycle stages:
                        is_running = machine_manager._is_active_run_state(run_state) and "OFFLINE" not in state
                        if "PAUSE" in raw_state_str or run_state.lower() == "pause":
                            interval = 30  # Mesin Pause -> 30 detik
                        elif run_state == "Detecting" or raw_state_str == "DETECTING":
                            interval = 120  # Tahap 3: Menimbang beban (Detecting) -> 2 menit (120s)
                        elif is_running:
                            if "Offline" in run_state:
                                interval = 30  # Mesin Offline -> 30 detik
                            elif remain_minutes <= 3:
                                interval = 30  # Tahap 4 Fase C: Menit Kritis Akhir (<= 3 Menit) -> 30 detik
                            elif remain_minutes <= 8:
                                interval = 30  # Tahap 4 Fase B: Fase Pengawasan (4 s/d 8 Menit) -> 30 detik
                            else:
                                interval = cfg_run_high  # Tahap 4 Fase A: Running > 8 Menit -> 2 menit (120s)
                        elif run_state in ("Standby", "Initial") or raw_state_str in ["INITIAL", "INIT"]:
                            interval = cfg_booking  # Tahap 2: Standby / Initial -> 2 menit (120s)
                        elif status_ready == "unready":
                            interval = cfg_booking  # Tahap 2: Booking window (Baru Dipesan) -> 2 menit (120s)
                        else:
                            interval = cfg_idle  # Tahap 1: Idle / Off state -> 3 menit (180s)

                        with per_machine_next_poll_lock:
                            per_machine_next_poll[target_name] = current_time + interval
                        print(f"[SmartPoll PAT] Next poll for {target_name} in {interval}s (state={run_state}, remain={remain_time})")
                    else:
                        is_rate_limit = r_state.status_code == 401 or r_state.status_code == 429 or "1314" in r_state.text or "Exceeded" in r_state.text
                        _handle_pat_poll_failure(is_rate_limit=is_rate_limit, err_msg=f"HTTP {r_state.status_code}")
                except Exception as ex:
                    _handle_pat_poll_failure(is_rate_limit=False, err_msg=str(ex))
            
            loop = asyncio.get_running_loop()
            tasks = [loop.run_in_executor(None, poll_pat_device, d) for d in devices_info]
            await asyncio.gather(*tasks)
            
            # Global fallback check for any other running machines that were not updated
            _check_all_running_machines_fallback()
            
        except Exception as e:
            now_str = datetime.now().strftime('%H:%M:%S')
            print(f"[LG PAT] [{now_str}] Global poll error: {e}")
            register_failure()
            try:
                _check_all_running_machines_fallback()
            except Exception:
                pass
            
        await asyncio.sleep(MONITORING_INTERVAL)

async def get_machine_attributes(target_name):
    """Fetch raw attributes for a specific machine name via PAT."""
    config = load_lg_config()
    pat_token = config.get("pat_token")
    if not pat_token:
        return {"error": "No credentials found in config.json"}

    try:
        api_server = "https://api-kic.lgthinq.com"
        headers = get_pat_headers(pat_token, config.get("country", "ID"))
        
        # Fetch route to resolve server URL
        try:
            route_headers = {
                "x-message-id": get_message_id(),
                "x-country": config.get("country", "ID"),
                "x-service-phase": "OP",
                "x-api-key": "v6GFvkweNo7DK7yD3ylIZ9w52aKBU0eJ7wLXkSR3",
            }
            r_route = requests.get(f"{api_server}/route", headers=route_headers, timeout=5)
            if r_route.status_code == 200:
                api_server = r_route.json().get("response", {}).get("apiServer", api_server)
        except:
            pass

        r_devs = requests.get(f"{api_server}/devices", headers=headers, timeout=10)
        if r_devs.status_code == 200:
            devs = r_devs.json().get("response", [])
            for d in devs:
                dev_info = d.get("deviceInfo", {})
                alias = dev_info.get("alias") or dev_info.get("modelName") or ""
                if alias.replace(' ', '_') == target_name:
                    dev_id = d.get("deviceId")
                    r_state = requests.get(f"{api_server}/devices/{dev_id}/state", headers=headers, timeout=10)
                    if r_state.status_code == 200:
                        state_resp = r_state.json().get("response", [{}])
                        state_data = state_resp[0] if isinstance(state_resp, list) and state_resp else {}
                        
                        run_state_obj = state_data.get("runState", {})
                        current_state_val = run_state_obj.get("currentState") if isinstance(run_state_obj, dict) else str(run_state_obj)
                        raw_state_str = str(current_state_val).upper()
                        is_run_completed = raw_state_str in ["END", "COMPLETE", "COMPLETED"]
                        
                        return {
                            "device_id": dev_id,
                            "name": alias,
                            "type": dev_info.get("deviceType"),
                            "is_online": True,
                            "is_run_completed": is_run_completed,
                            "features": state_data,
                            "raw_data": state_data,
                            "last_update": datetime.now().strftime("%H:%M:%S")
                        }
                    return {"error": f"Failed to fetch state ({r_state.status_code})"}
            return {"error": f"Device '{target_name}' not found in your LG account"}
        return {"error": f"Failed to fetch devices list ({r_devs.status_code})"}
    except Exception as e:
        return {"error": str(e)}

def start_lg_thread():
    def run_loop():
        loop = asyncio.new_event_loop()
        asyncio.set_event_loop(loop)
        loop.run_until_complete(lg_polling_loop())
        loop.close()
    threading.Thread(target=run_loop, daemon=True).start()
