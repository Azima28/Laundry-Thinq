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

def get_switch_code(cloud_client, device_id):
    """Detect which function code represents the switch."""
    try:
        res = cloud_client.cloudrequest(f"/v1.0/devices/{device_id}")
        if isinstance(res, dict) and res.get("success"):
            status_list = res["result"].get("status", [])
            codes = [status.get("code") for status in status_list]
            for c in ["switch_1", "switch", "gas_sensor_state"]:
                if c in codes:
                    return c
    except Exception:
        pass
    return "switch_1"

import threading
import time

_tuya_state_cache = {}
_tuya_cache_lock = threading.Lock()
_tuya_thread_running = False
_scanned_lan_ips = {}
_scanned_lan_lock = threading.Lock()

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

        with _scanned_lan_lock:
            for d in cz_devs:
                dev_id = d.get("id")
                lan_info = _scanned_lan_ips.get(dev_id)
                is_alive = False
                if lan_info:
                    try:
                        outlet = tinytuya.OutletDevice(
                            dev_id=dev_id,
                            address=lan_info["ip"],
                            local_key=d.get("local_key"),
                            version=lan_info.get("version", 3.4)
                        )
                        outlet.set_socketTimeout(0.25)
                        st = outlet.status()
                        if isinstance(st, dict) and "dps" in st:
                            is_alive = True
                    except Exception:
                        is_alive = False

                if not is_alive:
                    _scanned_lan_ips.pop(dev_id, None)
                    missing_devs.append(d)

        if missing_devs:
            # Determine local subnets to check
            candidate_subnets = []
            try:
                s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
                s.connect(("8.8.8.8", 80))
                local_ip = s.getsockname()[0]
                s.close()
                prefix = ".".join(local_ip.split(".")[:3]) + "."
                candidate_subnets.append(prefix)
            except Exception:
                pass

            for fallback_sub in ["192.168.18.", "192.168.89.", "192.168.88.", "192.168.1.", "192.168.0."]:
                if fallback_sub not in candidate_subnets:
                    candidate_subnets.append(fallback_sub)

            # Probe port 6668 on candidate subnets for unmapped devices
            for sub in candidate_subnets[:2]:  # Check primary subnets
                for i in range(1, 255):
                    if not missing_devs:
                        break
                    probe_ip = f"{sub}{i}"
                    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
                    s.settimeout(0.035)  # 35ms fast timeout
                    res = s.connect_ex((probe_ip, 6668))
                    s.close()
                    if res == 0:
                        # Test which missing device matches this IP
                        for dev in list(missing_devs):
                            for ver in [3.4, 3.3, 3.5, 3.1]:
                                try:
                                    outlet = tinytuya.OutletDevice(
                                        dev_id=dev["id"],
                                        address=probe_ip,
                                        local_key=dev["local_key"],
                                        version=ver
                                    )
                                    outlet.set_socketTimeout(0.2)
                                    stat_check = outlet.status()
                                    if isinstance(stat_check, dict) and "dps" in stat_check:
                                        with _scanned_lan_lock:
                                            _scanned_lan_ips[dev["id"]] = {
                                                "ip": probe_ip,
                                                "version": ver
                                            }
                                        missing_devs.remove(dev)
                                        print(f"[Tuya LAN Probe] Found {dev.get('name')} at {probe_ip} (v{ver})!")
                                        break
                                except Exception:
                                    pass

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
                if loop_count % 6 == 0:  # Scan local network every ~30s
                    scan_and_update_local_ips()

                cz_devs = get_cz_devices()
                for dev in cz_devs:
                    name = dev.get("name")
                    if not name:
                        continue
                    stat = get_dryer_status(name)
                    norm_name = name.lower().replace("_", " ").strip()
                    with _tuya_cache_lock:
                        _tuya_state_cache[norm_name] = stat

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
        d.set_socketTimeout(0.8)
        return d
    except Exception as e:
        print(f"[Tuya Local] Error initializing local outlet device: {e}")
        return None

def start_dryer_local(dev, duration_minutes):
    """Priority 1: Attempt to start dryer via local Wi-Fi (Offline TCP LAN) with hardware countdown."""
    outlet = get_local_outlet(dev)
    if not outlet:
        return False, "No local key/device configuration"
    try:
        duration_seconds = (duration_minutes * 60) if (duration_minutes and duration_minutes > 0) else 0
        # Turn on switch (DPS 1) and set hardware timer (DPS 9)
        res = outlet.set_multiple_values({
            1: True,
            9: duration_seconds
        })
        if isinstance(res, dict) and not res.get("Error"):
            print(f"[Tuya Local] Successfully turned ON {dev.get('name')} (Countdown: {duration_seconds}s) via LAN")
            return True, None

        # Fallback to single turn_on + set_value
        res2 = outlet.turn_on(switch=1)
        if isinstance(res2, dict) and not res2.get("Error"):
            try:
                outlet.set_value(9, duration_seconds)
            except Exception:
                pass
            print(f"[Tuya Local] Successfully turned ON {dev.get('name')} via LAN (0ms offline)")
            return True, None
        return False, res2.get("Error", "Local command failed")
    except Exception as e:
        return False, str(e)

def stop_dryer_local(dev):
    """Priority 1: Attempt to stop dryer via local Wi-Fi (Offline TCP LAN)."""
    outlet = get_local_outlet(dev)
    if not outlet:
        return False, "No local key/device configuration"
    try:
        # Turn off switch and clear hardware countdown
        res = outlet.set_multiple_values({
            1: False,
            9: 0
        })
        if isinstance(res, dict) and not res.get("Error"):
            print(f"[Tuya Local] Successfully turned OFF {dev.get('name')} via Local LAN (0ms offline)")
            return True, None

        res2 = outlet.turn_off(switch=1)
        if isinstance(res2, dict) and not res2.get("Error"):
            try:
                outlet.set_value(9, 0)
            except Exception:
                pass
            return True, None
        return False, res2.get("Error", "Local command failed")
    except Exception as e:
        return False, str(e)

_last_tuya_log_state = {}
_last_tuya_log_lock = threading.Lock()

def get_dryer_status_local(dev):
    """Priority 1: Read exact live status and hardware countdown directly from Tuya chip via LAN."""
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
        return None
    except Exception as e:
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

    # --- 1. LOCAL LAN FIRST (OFFLINE 0ms) ---
    ok_local, err_local = start_dryer_local(dev, duration_minutes)
    if ok_local:
        with _tuya_cache_lock:
            norm = str(entity_id).lower().replace("_", " ").strip()
            _tuya_state_cache[norm] = {
                "success": True,
                "online": True,
                "switch": True,
                "countdown": (duration_minutes * 60) if duration_minutes > 0 else 0,
                "power": 0.0,
                "mode": "local_lan"
            }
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
        switch_code = get_switch_code(c, device_id)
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
                },
                {
                    "code": "relay_status",
                    "value": "off"
                }
            ]
        }

        print(f"[Tuya Cloud] Starting dryer {entity_id} ({device_id}) for {duration_minutes} min...")
        res = c.sendcommand(device_id, payload)
        if isinstance(res, dict) and res.get("success"):
            with _tuya_cache_lock:
                norm = str(entity_id).lower().replace("_", " ").strip()
                _tuya_state_cache[norm] = {
                    "success": True,
                    "online": True,
                    "switch": True,
                    "countdown": duration_seconds,
                    "power": 0.0,
                    "mode": "cloud"
                }
            return {"success": True, "mode": "cloud"}
        else:
            msg = res.get("msg") if isinstance(res, dict) else "Cloud command rejected"
            return {"success": False, "error": msg}
    except Exception as e:
        print(f"[Tuya] Error starting dryer {entity_id}: {e}")
        return {"success": False, "error": str(e)}

def stop_dryer(entity_id):
    """Turn Bardi smart plug OFF: Local LAN First -> Fallback to Cloud."""
    dev = resolve_tuya_device(entity_id)
    if not dev:
        print(f"[Tuya] Device matching {entity_id} not found in devices.json")
        return {"success": False, "error": "Device not found"}

    # Always reset cache & broadcast immediately for responsive UI
    with _tuya_cache_lock:
        norm = str(entity_id).lower().replace("_", " ").strip()
        _tuya_state_cache[norm] = {
            "success": True,
            "online": True,
            "switch": False,
            "countdown": 0,
            "power": 0.0,
            "mode": "local_lan"
        }
    try:
        import sse_manager
        sensor = entity_id.replace(" ", "_")
        st = f"{sensor}|Ready|Idle|--:--|-|-|0|-"
        sse_manager.latest_state[sensor] = st
        sse_manager.broadcast(st)
    except Exception:
        pass

    # --- 1. LOCAL LAN FIRST (OFFLINE 0ms) ---
    ok_local, err_local = stop_dryer_local(dev)
    if ok_local:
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
        switch_code = get_switch_code(c, device_id)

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
            return {"success": True, "mode": "cloud"}
        else:
            msg = res.get("msg") if isinstance(res, dict) else "Cloud command rejected"
            return {"success": False, "error": msg}
    except Exception as e:
        print(f"[Tuya] Error stopping dryer {entity_id}: {e}")
        return {"success": False, "error": str(e)}

def get_dryer_status(entity_id):
    """Query smart plug status: Local LAN First -> Fallback to Cloud."""
    dev = resolve_tuya_device(entity_id)
    if not dev:
        return {"success": False, "error": "Device not found", "online": False}

    norm = str(entity_id).lower().replace("_", " ").strip()

    # --- 1. LOCAL LAN FIRST (OFFLINE 0ms) ---
    local_stat = get_dryer_status_local(dev)
    if local_stat:
        with _tuya_cache_lock:
            _tuya_state_cache[norm] = local_stat
        return local_stat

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
                    "mode": "cloud"
                }
                with _tuya_cache_lock:
                    _tuya_state_cache[norm] = cloud_stat
                return cloud_stat
        except Exception as e:
            pass

    # --- 3. CACHED IN-MEMORY OR DEFAULT ---
    with _tuya_cache_lock:
        cached = _tuya_state_cache.get(norm)
        if cached and cached.get("success"):
            return cached

    with _last_tuya_log_lock:
        if _last_tuya_log_state.get(entity_id) != "offline":
            _last_tuya_log_state[entity_id] = "offline"
            print(f"[Tuya Offline] {entity_id} unreachable via LAN & Cloud -> OFFLINE")

    default_stat = {
        "success": False,
        "online": False,
        "switch": False,
        "countdown": 0,
        "power": 0.0,
        "mode": "offline"
    }
    with _tuya_cache_lock:
        _tuya_state_cache[norm] = default_stat
    return default_stat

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
        
        for dev in cz_devices:
            raw_name = dev.get("name", "Pengering Bardi")
            target_url = raw_name.replace(" ", "_")
            
            if target_url not in existing_urls:
                cursor.execute(
                    "INSERT INTO machines (machine_type, name, url, key, created_at, sort_order) VALUES (?, ?, ?, ?, ?, ?)",
                    ("pengering", raw_name, target_url, "pengering", now_str, 0)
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
