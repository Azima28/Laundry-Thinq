import os
import json
import sqlite3
import sys
from datetime import datetime
import tinytuya
import lg_manager
from config import DEVICES_JSON_PATH, get_base_path

def load_tuya_credentials():
    """Load Tuya credentials from config.json, with fallback to devices.json."""
    config = lg_manager.load_lg_config()
    
    access_id = config.get("tuya_access_id")
    access_secret = config.get("tuya_access_secret")
    app_uid = config.get("tuya_app_uid")
    endpoint = config.get("tuya_endpoint", "https://openapi.tuyaus.com")
    
    # Fallback to devices.json
    if not (access_id and access_secret and app_uid) and os.path.exists(DEVICES_JSON_PATH):
        try:
            with open(DEVICES_JSON_PATH, "r", encoding="utf-8") as f:
                data = json.load(f)
                creds = data.get("api_credentials", {})
                access_id = access_id or creds.get("access_id")
                access_secret = access_secret or creds.get("access_secret")
                app_uid = app_uid or creds.get("app_uid")
        except Exception as e:
            print(f"[Tuya] Error reading fallback credentials: {e}")
            
    return {
        "access_id": access_id,
        "access_secret": access_secret,
        "app_uid": app_uid,
        "endpoint": endpoint
    }

def load_devices_list():
    """Load devices from devices.json."""
    if os.path.exists(DEVICES_JSON_PATH):
        try:
            with open(DEVICES_JSON_PATH, "r", encoding="utf-8") as f:
                data = json.load(f)
                return data.get("devices", [])
        except Exception as e:
            print(f"[Tuya] Error loading devices list: {e}")
    return []

def get_cz_devices():
    """Get list of Bardi devices filtered by category 'cz' (Smart Plugs)."""
    devices = load_devices_list()
    return [d for d in devices if d.get("category") == "cz"]

def save_tuya_devices_list(creds, devices):
    """Save credentials and devices list to devices.json."""
    try:
        os.makedirs(os.path.dirname(DEVICES_JSON_PATH), exist_ok=True)
        config_data = {
            "api_credentials": {
                "access_id": creds.get("access_id"),
                "access_secret": creds.get("access_secret"),
                "app_uid": creds.get("app_uid")
            },
            "devices": devices
        }
        with open(DEVICES_JSON_PATH, "w", encoding="utf-8") as f:
            json.dump(config_data, f, indent=4, ensure_ascii=False)
        print(f"[Tuya] Devices and credentials saved to {DEVICES_JSON_PATH}")
        return True
    except Exception as e:
        print(f"[Tuya] Error saving devices list: {e}")
        return False

def sync_tuya_keys(access_id, access_secret, app_uid, endpoint="https://openapi.tuyaus.com"):
    """Fetch all devices from Tuya Cloud API and save them locally."""
    print(f"[Tuya] Connecting to Tuya Cloud API (region us)...")
    try:
        c = tinytuya.Cloud(
            apiRegion="us",
            apiKey=access_id,
            apiSecret=access_secret
        )
        res = c.cloudrequest(f"/v1.0/users/{app_uid}/devices")
        if isinstance(res, dict) and res.get("success"):
            devices = res.get("result", [])
            creds = {
                "access_id": access_id,
                "access_secret": access_secret,
                "app_uid": app_uid
            }
            save_tuya_devices_list(creds, devices)
            
            # Save into config.json as well to stay in sync
            config = lg_manager.load_lg_config()
            config["tuya_access_id"] = access_id
            config["tuya_access_secret"] = access_secret
            config["tuya_app_uid"] = app_uid
            config["tuya_endpoint"] = endpoint
            lg_manager.save_lg_config(config)
            
            # Auto-register newly synced plugs
            auto_register_cz_devices()
            
            # Return only category 'cz' devices for client representation
            cz_devs = [d for d in devices if d.get("category") == "cz"]
            return {"success": True, "devices": cz_devs}
        else:
            msg = res.get("msg") if isinstance(res, dict) else "Unknown error"
            return {"success": False, "error": msg}
    except Exception as e:
        print(f"[Tuya] Sync keys failed: {e}")
        return {"success": False, "error": str(e)}

def resolve_tuya_device(entity_id):
    """Find a Tuya device that matches the entity_id (case-insensitive name comparison)."""
    devices = load_devices_list()
    normalized_ent = entity_id.lower().replace("_", " ").strip()
    for dev in devices:
        name = dev.get("name", "")
        if name.lower().replace("_", " ").strip() == normalized_ent:
            return dev
    return None

_switch_code_cache = {}

def get_switch_code(cloud_client, device_id, dev=None):
    """Detect which function code represents the switch (cached in memory to save Cloud RTTs)."""
    if dev and str(dev.get("switch_code") or "").strip():
        return str(dev["switch_code"]).strip()
    if device_id in _switch_code_cache:
        return _switch_code_cache[device_id]
    try:
        res = cloud_client.cloudrequest(f"/v1.0/devices/{device_id}")
        if isinstance(res, dict) and res.get("success"):
            status_list = res["result"].get("status", [])
            codes = [status.get("code") for status in status_list]
            for c in ["switch_1", "switch", "gas_sensor_state"]:
                if c in codes:
                    _switch_code_cache[device_id] = c
                    return c
    except Exception:
        pass
    _switch_code_cache[device_id] = "switch_1"
    return "switch_1"

import threading
import time
from concurrent.futures import ThreadPoolExecutor

LAN_CONNECT_TIMEOUT_SECS = 1.4
LAN_CONTROL_TIMEOUT_SECS = 2.2
LAN_SCAN_CONNECT_TIMEOUT_SECS = 0.45
LAN_HEALTH_COOLDOWN_SECS = 45.0
CLOUD_START_GRACE_SECS = 18.0
LAN_START_GRACE_SECS = 6.0
TUYA_OFFLINE_GRACE_FAILURES = 3
TUYA_OFFLINE_GRACE_MAX_AGE_SECS = 45.0

_tuya_state_cache = {}
_tuya_cache_seq = 0
_tuya_cache_lock = threading.Lock()
_tuya_runtime_state = {}
_tuya_runtime_lock = threading.Lock()
_device_lan_locks = {}
_device_lan_locks_guard = threading.Lock()
_tuya_thread_running = False
_scanned_lan_ips = {}
_scanned_lan_lock = threading.Lock()

def _device_lan_mutex(dev_id):
    key = str(dev_id or "").strip().lower()
    with _device_lan_locks_guard:
        lock = _device_lan_locks.get(key)
        if lock is None:
            lock = threading.Lock()
            _device_lan_locks[key] = lock
        return lock

def _record_lan_health(entity_id, ok):
    norm = str(entity_id).lower().replace("_", " ").strip()
    with _tuya_runtime_lock:
        st = _tuya_runtime_state.setdefault(norm, {
            "lan_failures": 0,
            "lan_unhealthy_until": 0.0,
            "cmd_epoch": 0,
            "last_cmd_at": 0.0,
            "last_cmd_mode": "",
            "last_cmd_switch": None,
        })
        if ok:
            st["lan_failures"] = 0
            st["lan_unhealthy_until"] = 0.0
        else:
            st["lan_failures"] = st.get("lan_failures", 0) + 1
            if st["lan_failures"] >= 2:
                st["lan_unhealthy_until"] = time.time() + LAN_HEALTH_COOLDOWN_SECS

def _should_skip_lan_fast_path(entity_id):
    norm = str(entity_id).lower().replace("_", " ").strip()
    now = time.time()
    with _tuya_runtime_lock:
        st = _tuya_runtime_state.get(norm)
        if not st:
            return False
        until = float(st.get("lan_unhealthy_until", 0.0) or 0.0)
        if now < until:
            return True
        if until > 0.0:
            st["lan_unhealthy_until"] = 0.0
        return False

def _current_command_epoch(entity_id):
    norm = str(entity_id).lower().replace("_", " ").strip()
    with _tuya_runtime_lock:
        return int(_tuya_runtime_state.get(norm, {}).get("cmd_epoch", 0))

def _begin_tuya_command(entity_id):
    norm = str(entity_id).lower().replace("_", " ").strip()
    with _tuya_runtime_lock:
        st = _tuya_runtime_state.setdefault(norm, {
            "lan_failures": 0,
            "lan_unhealthy_until": 0.0,
            "cmd_epoch": 0,
            "last_cmd_at": 0.0,
            "last_cmd_mode": "",
            "last_cmd_switch": None,
        })
        st["cmd_epoch"] = st.get("cmd_epoch", 0) + 1
        return st["cmd_epoch"]

def _finish_tuya_command(entity_id, mode, switch_on):
    norm = str(entity_id).lower().replace("_", " ").strip()
    with _tuya_runtime_lock:
        st = _tuya_runtime_state.setdefault(norm, {
            "lan_failures": 0,
            "lan_unhealthy_until": 0.0,
            "cmd_epoch": 0,
            "last_cmd_at": 0.0,
            "last_cmd_mode": "",
            "last_cmd_switch": None,
        })
        st["cmd_epoch"] = st.get("cmd_epoch", 0) + 1
        st["last_cmd_at"] = time.time()
        st["last_cmd_mode"] = str(mode)
        st["last_cmd_switch"] = bool(switch_on)

def _confirm_live_switch_state(entity_id, switch_on):
    norm = str(entity_id).lower().replace("_", " ").strip()
    with _tuya_runtime_lock:
        st = _tuya_runtime_state.get(norm)
        if st and st.get("last_cmd_switch") is bool(switch_on):
            st["last_cmd_switch"] = None

def is_within_start_grace_period(entity_id):
    norm = str(entity_id).lower().replace("_", " ").strip()
    with _tuya_runtime_lock:
        st = _tuya_runtime_state.get(norm)
        if not st or st.get("last_cmd_switch") is not True:
            return False
        cmd_at = float(st.get("last_cmd_at", 0.0) or 0.0)
        if cmd_at <= 0.0:
            return False
        grace = CLOUD_START_GRACE_SECS if st.get("last_cmd_mode") == "cloud" else LAN_START_GRACE_SECS
        return (time.time() - cmd_at) < grace

def _record_poll_online(entity_id):
    norm = str(entity_id).lower().replace("_", " ").strip()
    with _tuya_runtime_lock:
        st = _tuya_runtime_state.setdefault(norm, {
            "lan_failures": 0,
            "lan_unhealthy_until": 0.0,
            "offline_failures": 0,
            "cmd_epoch": 0,
            "last_cmd_at": 0.0,
            "last_cmd_mode": "",
            "last_cmd_switch": None,
        })
        st["offline_failures"] = 0

def _reconcile_failed_tuya_poll(entity_id, max_grace_failures=TUYA_OFFLINE_GRACE_FAILURES, max_grace_age_secs=TUYA_OFFLINE_GRACE_MAX_AGE_SECS):
    """Hold last-good status briefly across Wi-Fi/Cloud glitches without touching cache age or seq."""
    norm = str(entity_id).lower().replace("_", " ").strip()
    with _tuya_runtime_lock:
        st = _tuya_runtime_state.setdefault(norm, {
            "lan_failures": 0,
            "lan_unhealthy_until": 0.0,
            "offline_failures": 0,
            "cmd_epoch": 0,
            "last_cmd_at": 0.0,
            "last_cmd_mode": "",
            "last_cmd_switch": None,
        })
        st["offline_failures"] = int(st.get("offline_failures", 0) or 0) + 1
        failures = st["offline_failures"]

    with _tuya_cache_lock:
        cached = _tuya_state_cache.get(norm)
        if cached and cached.get("success") and cached.get("online"):
            cache_age = time.time() - float(cached.get("_updated_at", 0.0) or 0.0)
            if failures < int(max_grace_failures) and cache_age < float(max_grace_age_secs):
                return dict(cached)

    with _last_tuya_log_lock:
        if _last_tuya_log_state.get(entity_id) != "offline":
            _last_tuya_log_state[entity_id] = "offline"
            print(f"[Tuya Offline] {entity_id} unreachable via LAN & Cloud ({failures}x) -> OFFLINE")

    default_stat = {
        "success": False,
        "online": False,
        "switch": False,
        "countdown": 0,
        "power": 0.0,
        "mode": "offline"
    }
    _cache_dryer_status(entity_id, default_stat)
    return default_stat

def _cache_dryer_status(entity_id, stat):
    global _tuya_cache_seq
    norm = str(entity_id).lower().replace("_", " ").strip()
    entry = dict(stat)
    entry.setdefault("_updated_at", time.time())
    with _tuya_cache_lock:
        _tuya_cache_seq += 1
        entry["_seq"] = _tuya_cache_seq
        _tuya_state_cache[norm] = entry

def get_cached_dryer_snapshot(entity_id):
    """Retrieve (status_dict, age_secs, seq) in 0ms without blocking network calls."""
    norm = str(entity_id).lower().replace("_", " ").strip()
    now = time.time()
    with _tuya_cache_lock:
        entry = _tuya_state_cache.get(norm)
        if not entry:
            return None, 9999.0, 0
        updated_at = float(entry.get("_updated_at", 0.0) or 0.0)
        age = max(0.0, now - updated_at) if updated_at > 0.0 else 9999.0
        seq = int(entry.get("_seq", 0) or 0)
        return dict(entry), age, seq

def _is_private_ip(ip):
    """Check if the provided IP is a local private LAN IP address."""
    if not ip:
        return False
    return str(ip).startswith((
        "192.168.", "10.", "172.16.", "172.17.", "172.18.", "172.19.",
        "172.20.", "172.21.", "172.22.", "172.23.", "172.24.", "172.25.",
        "172.26.", "172.27.", "172.28.", "172.29.", "172.30.", "172.31.",
        "127."
    ))

def scan_and_update_local_ips():
    """Discover local IP addresses and protocol versions of Tuya smartplugs via UDP broadcast and subnet probe."""
    global _scanned_lan_ips
    import socket
    try:
        scanned = tinytuya.deviceScan(verbose=False, maxretry=1)
        if scanned and isinstance(scanned, dict):
            with _scanned_lan_lock:
                for ip, info in scanned.items():
                    gw_id = info.get("gwId") or info.get("id")
                    if gw_id:
                        _scanned_lan_ips[gw_id] = {
                            "ip": ip,
                            "version": float(info.get("version", 3.4))
                        }

        # Validate cached / scanned LAN IPs to eliminate stale records
        devices = load_devices_list()
        cz_devs = [d for d in devices if d.get("category") == "cz"]
        missing_devs = []

        for d in cz_devs:
            dev_id = d.get("id")
            with _scanned_lan_lock:
                lan_info = _scanned_lan_ips.get(dev_id)
            if not lan_info and _is_private_ip(d.get("local_ip")):
                try:
                    lan_info = {"ip": d.get("local_ip"), "version": float(d.get("version") or 3.4)}
                except Exception:
                    lan_info = None
            is_alive = False
            if lan_info:
                with _device_lan_mutex(dev_id):
                    for attempt in range(2):
                        try:
                            outlet = tinytuya.OutletDevice(
                                dev_id=dev_id,
                                address=lan_info["ip"],
                                local_key=d.get("local_key"),
                                version=lan_info.get("version", 3.4)
                            )
                            outlet.set_socketRetryLimit(1)
                            outlet.set_socketTimeout(1.2)
                            st = outlet.status()
                            if isinstance(st, dict) and "dps" in st:
                                is_alive = True
                                with _scanned_lan_lock:
                                    _scanned_lan_ips[dev_id] = lan_info
                                _record_lan_health(d.get("name", dev_id), True)
                                break
                        except Exception:
                            is_alive = False
                        if attempt == 0:
                            time.sleep(0.12)

            if not is_alive:
                with _scanned_lan_lock:
                    _scanned_lan_ips.pop(dev_id, None)
                missing_devs.append(d)

        if missing_devs:
            # Prioritize subnets already seen on sibling devices (e.g. 192.168.18.x when Kasir is on 192.168.88.x)
            candidate_subnets = []
            for d in devices:
                cand_ip = d.get("local_ip") or d.get("ip")
                if _is_private_ip(cand_ip):
                    parts = str(cand_ip).strip().split(".")
                    if len(parts) == 4:
                        sub = f"{parts[0]}.{parts[1]}.{parts[2]}."
                        if sub not in candidate_subnets:
                            candidate_subnets.append(sub)
            try:
                s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
                s.connect(("8.8.8.8", 80))
                local_ip = s.getsockname()[0]
                s.close()
                prefix = ".".join(local_ip.split(".")[:3]) + "."
                if prefix not in candidate_subnets:
                    candidate_subnets.append(prefix)
            except Exception:
                pass

            for fallback_sub in ["192.168.18.", "192.168.89.", "192.168.88.", "192.168.1.", "192.168.0."]:
                if fallback_sub not in candidate_subnets:
                    candidate_subnets.append(fallback_sub)

            def _check_tcp_6668(ip_addr):
                sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
                sock.settimeout(LAN_SCAN_CONNECT_TIMEOUT_SECS)
                try:
                    return ip_addr if sock.connect_ex((ip_addr, 6668)) == 0 else None
                except Exception:
                    return None
                finally:
                    try:
                        sock.close()
                    except Exception:
                        pass

            # Probe up to 4 candidate subnets concurrently for unmapped devices
            for sub in candidate_subnets[:4]:
                if not missing_devs:
                    break
                with ThreadPoolExecutor(max_workers=64) as ex:
                    open_ips = [ip for ip in ex.map(_check_tcp_6668, [f"{sub}{i}" for i in range(1, 255)]) if ip]

                for probe_ip in open_ips:
                    if not missing_devs:
                        break
                    for dev in list(missing_devs):
                        with _device_lan_mutex(dev["id"]):
                            matched_dev = False
                            for ver in [3.4, 3.3, 3.5, 3.1]:
                                try:
                                    outlet = tinytuya.OutletDevice(
                                        dev_id=dev["id"],
                                        address=probe_ip,
                                        local_key=dev["local_key"],
                                        version=ver
                                    )
                                    outlet.set_socketRetryLimit(1)
                                    outlet.set_socketTimeout(0.8)
                                    stat_check = outlet.status()
                                    if isinstance(stat_check, dict) and "dps" in stat_check:
                                        with _scanned_lan_lock:
                                            _scanned_lan_ips[dev["id"]] = {
                                                "ip": probe_ip,
                                                "version": ver
                                            }
                                        _record_lan_health(dev.get("name", dev["id"]), True)
                                        missing_devs.remove(dev)
                                        matched_dev = True
                                        print(f"[Tuya LAN Probe] Found {dev.get('name')} at {probe_ip} (v{ver})!")
                                        break
                                except Exception:
                                    pass
                            if matched_dev:
                                break

        # Update local_ip and version in devices.json if changed
        updated = False
        for dev in devices:
            dev_id = dev.get("id")
            with _scanned_lan_lock:
                lan_info = _scanned_lan_ips.get(dev_id)
            if lan_info:
                new_ip = lan_info["ip"]
                new_ver = lan_info["version"]
                if dev.get("local_ip") != new_ip or dev.get("version") != new_ver:
                    dev["local_ip"] = new_ip
                    dev["version"] = new_ver
                    updated = True
                    print(f"[Tuya LAN] Auto-mapped {dev.get('name')} to local LAN IP: {new_ip} (v{new_ver})")
        if updated:
            creds = load_tuya_credentials()
            save_tuya_devices_list(creds, devices)
    except Exception as e:
        print(f"[Tuya LAN Scan] Warning: {e}")

def get_cached_dryer_status(entity_id):
    """Retrieve cached dryer status in 0ms without blocking network calls."""
    with _tuya_cache_lock:
        norm = str(entity_id).lower().replace("_", " ").strip()
        return _tuya_state_cache.get(norm, {})

def start_tuya_thread():
    """Background worker to continuously poll Tuya smartplugs and broadcast live SSE states."""
    global _tuya_thread_running
    if _tuya_thread_running:
        return
    _tuya_thread_running = True

    def _worker():
        import sse_manager
        print("[Tuya] Starting Tuya smartplug background polling worker (LAN first, Cloud fallback)...")
        loop_count = 0
        # Initial scan for local LAN IPs
        scan_and_update_local_ips()

        while _tuya_thread_running:
            try:
                loop_count += 1
                if loop_count % 12 == 0:  # Scan local network every ~60s
                    scan_and_update_local_ips()

                cz_devs = get_cz_devices()
                for dev in cz_devs:
                    name = dev.get("name")
                    if not name:
                        continue
                    stat = get_dryer_status(name)

                    # Synchronize live state across SSE and dashboard
                    import machine_manager
                    sensor = name.replace(" ", "_")
                    cust_info = machine_manager.get_customer_info(sensor)
                    has_customer = bool(cust_info.get("name"))
                    status_ready = machine_manager.get_machine_status(sensor)

                    is_online = bool(stat.get("online", False) and stat.get("success", False))
                    is_on = bool(stat.get("switch", False))
                    cd = stat.get("countdown", 0)

                    if not has_customer and status_ready == "ready":
                        if not is_online:
                            # Honest OFFLINE state: do not disguise as Ready/Idle
                            st = f"{sensor}|OFFLINE|Offline (Terputus)|--:--|-|-|0|-"
                        elif is_on:
                            rem_str = f"{cd//60}:{cd%60:02d}" if cd > 0 else "--:--"
                            st = f"{sensor}|Ready|Relay ON|{rem_str}|-|-|0|-"
                        else:
                            st = f"{sensor}|Ready|Idle|--:--|-|-|0|-"

                        sse_manager.latest_state[sensor] = st
                        sse_manager.broadcast(st)
                    elif is_online:
                        # Device is online with active customer: clear any stale OFFLINE state!
                        curr_st = sse_manager.latest_state.get(sensor, "")
                        if "OFFLINE" in curr_st or "Offline (Terputus)" in curr_st:
                            rem_sec = machine_manager.get_remaining_seconds(sensor)
                            rem_str = f"{rem_sec//60}:{rem_sec%60:02d}" if rem_sec > 0 else "--:--"
                            c_name = cust_info.get("name", "-")
                            is_running = rem_sec > 0 and status_ready != "ready"
                            st_name = "Running" if is_running else "Ready"
                            st_run = f"{rem_sec//60} Menit" if is_running else "Idle"
                            st = f"{sensor}|{st_name}|{st_run}|{rem_str}|-|-|0|{c_name}"
                            sse_manager.latest_state[sensor] = st
                            sse_manager.broadcast(st)
            except Exception as e:
                print(f"[Tuya Background] Error: {e}")
            time.sleep(5)

    t = threading.Thread(target=_worker, daemon=True)
    t.start()

def get_local_outlet(dev):
    """Instantiate a local tinytuya OutletDevice configured for offline LAN socket control."""
    if not dev or not dev.get("id") or not dev.get("local_key"):
        return None
    try:
        dev_id = dev["id"]
        ip = dev.get("local_ip") or dev.get("ip")
        version = float(dev.get("version", 3.3))

        # Check dynamically discovered local IP
        with _scanned_lan_lock:
            lan_info = _scanned_lan_ips.get(dev_id)
            if lan_info:
                ip = lan_info["ip"]
                version = lan_info["version"]

        if not _is_private_ip(ip):
            return None  # Skip LAN socket attempt if IP is a public WAN address

        d = tinytuya.OutletDevice(
            dev_id=dev_id,
            address=ip,
            local_key=dev["local_key"],
            version=version
        )
        d.set_socketPersistent(False)
        d.set_socketRetryLimit(1)
        d.set_socketTimeout(LAN_CONNECT_TIMEOUT_SECS)
        return d
    except Exception as e:
        print(f"[Tuya Local] Error initializing local outlet device: {e}")
        return None

def _is_transport_error(err_msg):
    low = str(err_msg or "").lower()
    return any(tok in low for tok in ("timeout", "timed out", "refused", "901", "902", "903", "904", "905", "914", "network", "socket", "unreachable"))

def start_dryer_local(dev, duration_minutes):
    """Priority 1: Attempt to start dryer via local Wi-Fi (Offline TCP LAN) with hardware countdown."""
    outlet = get_local_outlet(dev)
    if not outlet:
        return False, "No local key/device configuration"
    with _device_lan_mutex(dev.get("id")):
        try:
            duration_seconds = (duration_minutes * 60) if (duration_minutes and duration_minutes > 0) else 0
            # Turn on switch (DPS 1) and set hardware timer (DPS 9) atomically in one fast attempt
            res = outlet.set_multiple_values({
                1: True,
                9: duration_seconds
            })
            if isinstance(res, dict) and not res.get("Error"):
                print(f"[Tuya Local] Successfully turned ON {dev.get('name')} (Countdown: {duration_seconds}s) via LAN")
                return True, None

            err1 = res.get("Error", "Local command failed") if isinstance(res, dict) else "Local command failed"
            if _is_transport_error(err1):
                return False, err1

            # Split DPS fallback only when device rejected combined DPs (not transport/timeout)
            res2 = outlet.turn_on(switch=1)
            if isinstance(res2, dict) and not res2.get("Error"):
                if duration_seconds > 0:
                    res9 = outlet.set_value(9, duration_seconds)
                    if isinstance(res9, dict) and res9.get("Error"):
                        return False, f"DP9 countdown gagal diset: {res9.get('Error')}"
                else:
                    try:
                        outlet.set_value(9, 0)
                    except Exception:
                        pass
                print(f"[Tuya Local] Successfully turned ON {dev.get('name')} via LAN (split DPs)")
                return True, None
            return False, res2.get("Error", "Local command failed") if isinstance(res2, dict) else err1
        except Exception as e:
            return False, str(e)

def stop_dryer_local(dev):
    """Priority 1: Attempt to stop dryer via local Wi-Fi (Offline TCP LAN)."""
    outlet = get_local_outlet(dev)
    if not outlet:
        return False, "No local key/device configuration"
    with _device_lan_mutex(dev.get("id")):
        try:
            # Turn off switch and clear hardware countdown
            res = outlet.set_multiple_values({
                1: False,
                9: 0
            })
            if isinstance(res, dict) and not res.get("Error"):
                print(f"[Tuya Local] Successfully turned OFF {dev.get('name')} via Local LAN (0ms offline)")
                return True, None

            err1 = res.get("Error", "Local command failed") if isinstance(res, dict) else "Local command failed"
            if _is_transport_error(err1):
                return False, err1

            res2 = outlet.turn_off(switch=1)
            if isinstance(res2, dict) and not res2.get("Error"):
                try:
                    outlet.set_value(9, 0)
                except Exception:
                    pass
                return True, None
            return False, res2.get("Error", "Local command failed") if isinstance(res2, dict) else err1
        except Exception as e:
            return False, str(e)

_last_tuya_log_state = {}
_last_tuya_log_lock = threading.Lock()

def get_dryer_status_local(dev):
    """Priority 1: Read exact live status and hardware countdown directly from Tuya chip via LAN."""
    if not get_local_outlet(dev):
        return None
    with _device_lan_mutex(dev.get("id")):
        for attempt in range(2):
            outlet = get_local_outlet(dev)
            if not outlet:
                return None
            try:
                data = outlet.status()
                if isinstance(data, dict) and "dps" in data:
                    dps = data["dps"]
                    switch_val = bool(dps.get("1") or dps.get(1) or dps.get("switch_1") or False)
                    countdown_val = int(dps.get("9") or dps.get(9) or dps.get("countdown_1") or dps.get("countdown") or 0)
                    power_val = float(dps.get("19", 0)) / 10.0 if ("19" in dps or 19 in dps) else 0.0
                    voltage_val = float(dps.get("20", 0)) / 10.0 if ("20" in dps or 20 in dps) else 0.0

                    d_name = dev.get("name", "Bardi Plug")
                    log_key = f"{switch_val}_{countdown_val > 0}_{round(power_val, 1)}"
                    with _last_tuya_log_lock:
                        if _last_tuya_log_state.get(d_name) != log_key:
                            _last_tuya_log_state[d_name] = log_key
                            print(f"[Tuya LAN] {d_name} connected: Relay={'ON' if switch_val else 'OFF'}, Countdown={countdown_val}s, Power={power_val}W, Volts={voltage_val}V")

                    return {
                        "success": True,
                        "online": True,
                        "switch": switch_val,
                        "countdown": countdown_val,
                        "power": power_val,
                        "voltage": voltage_val,
                        "mode": "local_lan"
                    }
            except Exception:
                pass
            if attempt == 0:
                time.sleep(0.15)
        return None

def start_dryer(entity_id, duration_minutes=None):
    """Turn Bardi smart plug ON: Local LAN First -> Fallback to Cloud."""
    config = lg_manager.load_lg_config()
    is_always_on = config.get("dryer_always_on", False)
    if duration_minutes is None or duration_minutes < 0:
        duration_minutes = config.get("dryer_duration_minutes", 45)

    if is_always_on:
        duration_minutes = 0

    dev = resolve_tuya_device(entity_id)
    if not dev:
        print(f"[Tuya] Device matching {entity_id} not found in devices.json")
        return {"success": False, "error": "Device not found"}

    _begin_tuya_command(entity_id)

    # --- 1. SMART LOCAL LAN FIRST (Fast-path skips degraded LAN) ---
    if _should_skip_lan_fast_path(entity_id):
        ok_local, err_local = False, "LAN cooldown active (fast-path Cloud)"
    else:
        ok_local, err_local = start_dryer_local(dev, duration_minutes)
        if err_local != "No local key/device configuration":
            _record_lan_health(entity_id, ok_local)

    if ok_local:
        _finish_tuya_command(entity_id, "local_lan", True)
        _cache_dryer_status(entity_id, {
            "success": True,
            "online": True,
            "switch": True,
            "countdown": (duration_minutes * 60) if duration_minutes > 0 else 0,
            "power": 0.0,
            "mode": "local_lan",
        })
        return {"success": True, "mode": "local_lan"}

    print(f"[Tuya] Local LAN failed ({err_local}), falling back to Tuya Cloud API...")

    # --- 2. FALLBACK: TUYA CLOUD API ---
    creds = load_tuya_credentials()
    if not (creds["access_id"] and creds["access_secret"]):
        return {"success": False, "error": f"Local LAN failed ({err_local}) and Tuya Cloud credentials not configured"}

    try:
        c = tinytuya.Cloud(
            apiRegion="us",
            apiKey=creds["access_id"],
            apiSecret=creds["access_secret"]
        )
        device_id = dev["id"]
        switch_code = get_switch_code(c, device_id, dev=dev)
        duration_seconds = (duration_minutes * 60) if duration_minutes > 0 else 0

        payload = {
            "commands": [
                {
                    "code": switch_code,
                    "value": True
                },
                {
                    "code": "countdown_1",
                    "value": duration_seconds
                }
            ]
        }

        print(f"[Tuya Cloud] Starting dryer {entity_id} ({device_id}) for {duration_minutes} min...")
        res = c.sendcommand(device_id, payload)
        if isinstance(res, dict) and res.get("success"):
            _finish_tuya_command(entity_id, "cloud", True)
            _cache_dryer_status(entity_id, {
                "success": True,
                "online": True,
                "switch": True,
                "countdown": duration_seconds,
                "power": 0.0,
                "mode": "cloud",
            })
            return {"success": True, "mode": "cloud"}
        else:
            msg = res.get("msg") if isinstance(res, dict) else "Cloud command rejected"
            return {"success": False, "error": msg}
    except Exception as e:
        print(f"[Tuya] Error starting dryer {entity_id}: {e}")
        return {"success": False, "error": str(e)}

def stop_dryer(entity_id):
    """Turn Bardi smart plug OFF: Smart Local LAN First -> Fast Fallback to Cloud."""
    dev = resolve_tuya_device(entity_id)
    if not dev:
        print(f"[Tuya] Device matching {entity_id} not found in devices.json")
        return {"success": False, "error": "Device not found"}

    _begin_tuya_command(entity_id)

    def _mark_stopped(mode):
        _finish_tuya_command(entity_id, mode, False)
        _cache_dryer_status(entity_id, {
            "success": True,
            "online": True,
            "switch": False,
            "countdown": 0,
            "power": 0.0,
            "mode": mode,
        })
        try:
            import sse_manager
            sensor = entity_id.replace(" ", "_")
            st = f"{sensor}|Ready|Idle|--:--|-|-|0|-"
            sse_manager.latest_state[sensor] = st
            sse_manager.broadcast(st)
        except Exception:
            pass

    # --- 1. SMART LOCAL LAN FIRST ---
    if _should_skip_lan_fast_path(entity_id):
        ok_local, err_local = False, "LAN cooldown active (fast-path Cloud)"
    else:
        ok_local, err_local = stop_dryer_local(dev)
        if err_local != "No local key/device configuration":
            _record_lan_health(entity_id, ok_local)

    if ok_local:
        _mark_stopped("local_lan")
        return {"success": True, "mode": "local_lan"}

    print(f"[Tuya] Local LAN failed ({err_local}), falling back to Tuya Cloud API...")

    # --- 2. FALLBACK: TUYA CLOUD API ---
    creds = load_tuya_credentials()
    if not (creds["access_id"] and creds["access_secret"]):
        return {"success": False, "error": f"Local LAN failed ({err_local}) and Tuya Cloud credentials not configured"}

    try:
        c = tinytuya.Cloud(
            apiRegion="us",
            apiKey=creds["access_id"],
            apiSecret=creds["access_secret"]
        )
        device_id = dev["id"]
        switch_code = get_switch_code(c, device_id, dev=dev)

        payload = {
            "commands": [
                {
                    "code": switch_code,
                    "value": False
                },
                {
                    "code": "countdown_1",
                    "value": 0
                }
            ]
        }

        print(f"[Tuya Cloud] Stopping dryer {entity_id} ({device_id})...")
        res = c.sendcommand(device_id, payload)
        if isinstance(res, dict) and res.get("success"):
            _mark_stopped("cloud")
            return {"success": True, "mode": "cloud"}
        else:
            msg = res.get("msg") if isinstance(res, dict) else "Cloud command rejected"
            return {"success": False, "error": msg}
    except Exception as e:
        print(f"[Tuya] Error stopping dryer {entity_id}: {e}")
        return {"success": False, "error": str(e)}

def _reconcile_polled_status(entity_id, poll_epoch, stat):
    if _current_command_epoch(entity_id) != poll_epoch:
        newer = get_cached_dryer_status(entity_id)
        if newer:
            return newer
    out = dict(stat)
    if out.get("success"):
        if out.get("online"):
            _record_poll_online(entity_id)
        if out.get("switch"):
            _confirm_live_switch_state(entity_id, True)
        elif is_within_start_grace_period(entity_id):
            out["switch"] = True
            if int(out.get("countdown") or 0) <= 0:
                prev = get_cached_dryer_status(entity_id)
                if prev and int(prev.get("countdown") or 0) > 0:
                    out["countdown"] = prev["countdown"]
    _cache_dryer_status(entity_id, out)
    return out

def get_dryer_status(entity_id):
    """Query smart plug status: Smart Local LAN First -> Fallback to Cloud -> Fresh cache (<15s)."""
    dev = resolve_tuya_device(entity_id)
    if not dev:
        return {"success": False, "error": "Device not found", "online": False}

    norm = str(entity_id).lower().replace("_", " ").strip()
    poll_epoch = _current_command_epoch(entity_id)

    # --- 1. LOCAL LAN FIRST (Skip while unhealthy cooldown active) ---
    if not _should_skip_lan_fast_path(entity_id):
        local_stat = get_dryer_status_local(dev)
        if local_stat:
            _record_lan_health(entity_id, True)
            return _reconcile_polled_status(entity_id, poll_epoch, local_stat)
        if _is_private_ip(dev.get("local_ip") or dev.get("ip")) or _scanned_lan_ips.get(dev.get("id")):
            _record_lan_health(entity_id, False)

    # --- 2. FALLBACK: TUYA CLOUD API ---
    creds = load_tuya_credentials()
    if creds.get("access_id") and creds.get("access_secret"):
        try:
            c = tinytuya.Cloud(
                apiRegion="us",
                apiKey=creds["access_id"],
                apiSecret=creds["access_secret"]
            )
            device_id = dev["id"]
            res = c.getstatus(device_id)

            if isinstance(res, dict) and res.get("success"):
                result = res.get("result", [])
                switch_val = False
                countdown_val = 0
                power_val = 0.0

                for status in result:
                    code = status.get("code")
                    val = status.get("value")
                    if code in ["switch_1", "switch"]:
                        switch_val = bool(val)
                    elif code == "countdown_1":
                        countdown_val = int(val or 0)
                    elif code == "cur_power":
                        power_val = float(val or 0.0)

                cloud_stat = {
                    "success": True,
                    "online": True,
                    "switch": switch_val,
                    "countdown": countdown_val,
                    "power": power_val,
                    "mode": "cloud",
                }
                return _reconcile_polled_status(entity_id, poll_epoch, cloud_stat)
        except Exception:
            pass

    if _current_command_epoch(entity_id) != poll_epoch:
        newer = get_cached_dryer_status(entity_id)
        if newer:
            return newer

    return _reconcile_failed_tuya_poll(entity_id)

def auto_register_cz_devices():
    """Automatically register Bardi plugs (category cz) into SQLite database if not present."""
    import database
    cz_devices = get_cz_devices()
    if not cz_devices:
        return 0

    try:
        conn = database.get_db_connection()
        cursor = conn.cursor()
        
        # Get existing machine urls
        cursor.execute("SELECT url FROM machines")
        existing_urls = {row[0] for row in cursor.fetchall()}
        
        added_count = 0
        now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
        
        cursor.execute("SELECT COALESCE(MAX(sort_order), 0) FROM machines WHERE machine_type = 'pengering'")
        max_sort = cursor.fetchone()[0] or 0

        for dev in cz_devices:
            raw_name = dev.get("name", "Pengering Bardi")
            target_url = raw_name.replace(" ", "_")
            
            if target_url not in existing_urls:
                next_sort = (max_sort + 1) if max_sort > 0 else 0
                if max_sort > 0:
                    max_sort = next_sort
                cursor.execute(
                    "INSERT INTO machines (machine_type, name, url, key, created_at, sort_order) VALUES (?, ?, ?, ?, ?, ?)",
                    ("pengering", raw_name, target_url, "pengering", now_str, next_sort)
                )
                existing_urls.add(target_url)
                added_count += 1
                print(f"[Tuya] Auto-registered new dryer machine: {raw_name} -> {target_url}")
                
        conn.commit()
        conn.close()
        return added_count
    except Exception as e:
        print(f"[Tuya] Error auto-registering Bardi devices: {e}")
        return 0
