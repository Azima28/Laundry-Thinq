import sys
import threading
import queue
import time
import json
from collections import deque
from datetime import datetime

# Global ring buffer for recent log lines
_LOG_BUFFER_MAX = 1000
_log_buffer = deque(maxlen=_LOG_BUFFER_MAX)
_log_buffer_lock = threading.RLock()

# Active debug streaming subscribers
_debug_subscribers = set()
_debug_subscribers_lock = threading.RLock()

class _DebugCaptureStream:
    """Intercepts stdout/stderr writes to feed live terminal and ring buffer."""
    def __init__(self, original_stream, stream_type="stdout"):
        self.original_stream = original_stream
        self.stream_type = stream_type
        self._partial_line = ""

    def write(self, text):
        if not text:
            return

        # 1. Forward to original terminal console unconditionally
        target = self.original_stream or (sys.__stdout__ if self.stream_type == "stdout" else sys.__stderr__)
        if target:
            try:
                target.write(text)
                target.flush()
            except Exception:
                pass

        # 2. Buffer and split lines for SSE live stream
        self._partial_line += text
        if "\n" in self._partial_line:
            lines = self._partial_line.split("\n")
            # All except last are complete lines
            for line in lines[:-1]:
                line_str = line.rstrip("\r")
                if line_str:
                    now_str = datetime.now().strftime("%H:%M:%S")
                    entry = {
                        "time": now_str,
                        "msg": line_str,
                        "type": self.stream_type
                    }

                    # Add to circular buffer
                    with _log_buffer_lock:
                        _log_buffer.append(entry)

                    # Forward to live subscribers snapshot
                    with _debug_subscribers_lock:
                        subs = list(_debug_subscribers)

                    if subs:
                        json_data = json.dumps(entry)
                        for q in subs:
                            try:
                                q.put_nowait(json_data)
                            except Exception:
                                pass

            self._partial_line = lines[-1]

    def flush(self):
        target = self.original_stream or (sys.__stdout__ if self.stream_type == "stdout" else sys.__stderr__)
        if target:
            try:
                target.flush()
            except Exception:
                pass


def install_debug_logger():
    """Install the global stdout/stderr interceptor."""
    original_out = sys.__stdout__ or sys.stdout
    original_err = sys.__stderr__ or sys.stderr

    sys.stdout = _DebugCaptureStream(original_out, "stdout")
    sys.stderr = _DebugCaptureStream(original_err, "stderr")
    print(f"[System] DebugLogger interceptor installed at {datetime.now().strftime('%Y-%m-%d %H:%M:%S')}")


def get_all_buffered_logs():
    """Return copy of all currently buffered log entries."""
    with _log_buffer_lock:
        return list(_log_buffer)


def clear_buffered_logs():
    """Clear in-memory debug log buffer."""
    with _log_buffer_lock:
        _log_buffer.clear()
    print("[System] In-memory debug log buffer cleared by administrator.")


def get_debug_sse_stream(keep_alive_timeout=5):
    """Generator for streaming real-time terminal output via Server-Sent Events."""
    q = queue.Queue(maxsize=500)
    with _debug_subscribers_lock:
        _debug_subscribers.add(q)
        sub_count = len(_debug_subscribers)
    print(f"[Debug] Client connected to live debug stream. Total subscribers: {sub_count}")

    try:
        # 1. Immediately yield connection handshake
        now_str = datetime.now().strftime("%H:%M:%S")
        yield f"data: {json.dumps({'time': now_str, 'msg': '[System] Connected to live debug stream.', 'type': 'stdout'})}\n\n"

        # 2. Send recent snapshot logs to newly connected client
        initial_logs = get_all_buffered_logs()
        for entry in initial_logs[-150:]:  # Send last 150 lines
            yield f"data: {json.dumps(entry)}\n\n"

        # 3. Stream new logs live as they arrive
        while True:
            try:
                data = q.get(timeout=keep_alive_timeout)
                yield f"data: {data}\n\n"
            except queue.Empty:
                # SSE keep-alive heartbeat ping
                yield ": ping\n\n"
    finally:
        with _debug_subscribers_lock:
            _debug_subscribers.discard(q)
            sub_count = len(_debug_subscribers)
        print(f"[Debug] Client disconnected from live debug stream. Total subscribers: {sub_count}")


def run_full_diagnostics():
    """Execute a comprehensive on-demand diagnostic probe of all hardware and software layers."""
    print("=" * 60)
    print(f"[DIAGNOSTICS] Starting Comprehensive Hardware & System Audit")
    print(f"[DIAGNOSTICS] Time: {datetime.now().strftime('%Y-%m-%d %H:%M:%S')}")
    print("=" * 60)

    # 1. Network & Subnet Audit
    import socket
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.connect(("8.8.8.8", 80))
        local_ip = s.getsockname()[0]
        s.close()
        print(f"[DIAG-NET] Local Host IPv4: {local_ip}")
    except Exception as e:
        print(f"[DIAG-NET] Error checking local IP: {e}")

    # 2. Tuya Bardi Smartplug Audit
    import tuya_manager
    try:
        print("[DIAG-TUYA] Scanning local LAN subnet for Tuya port 6668...")
        tuya_manager.scan_and_update_local_ips()
        cz_devs = tuya_manager.get_cz_devices()
        print(f"[DIAG-TUYA] Configured Bardi Plugs in devices.json: {len(cz_devs)}")
        for d in cz_devs:
            d_name = d.get("name")
            stat = tuya_manager.get_dryer_status(d_name)
            mode = stat.get("mode", "unknown")
            is_on = stat.get("switch", False)
            online = stat.get("online", False)
            print(f"[DIAG-TUYA] -> {d_name}: Online={online}, Relay={'ON' if is_on else 'OFF'}, Mode={mode}, Volts={stat.get('voltage', 0)}V")
    except Exception as e:
        print(f"[DIAG-TUYA] Error during Tuya probe: {e}")

    # 3. LG ThinQ Cloud Audit
    import lg_manager
    try:
        cfg = lg_manager.load_lg_config()
        has_pat = bool(cfg.get("pat_token"))
        print(f"[DIAG-LG] PAT Token configured: {has_pat}")
        lg_devs = lg_manager.get_discovered_devices()
        print(f"[DIAG-LG] Discovered LG Machines: {lg_devs}")
        for m in lg_devs:
            st = lg_manager.latest_state.get(m, "No State")
            print(f"[DIAG-LG] -> {m}: {st}")
    except Exception as e:
        print(f"[DIAG-LG] Error during LG probe: {e}")

    # 4. Database Audit
    import database
    try:
        all_m = database.get_all_machines()
        print(f"[DIAG-DB] Registered database machines: {len(all_m)}")
        active_timers = database.get_all_active_timers()
        print(f"[DIAG-DB] Active timer records: {len(active_timers)}")
    except Exception as e:
        print(f"[DIAG-DB] Error during DB probe: {e}")

    print("=" * 60)
    print(f"[DIAGNOSTICS] Hardware & System Audit Complete")
    print("=" * 60)
    return {"success": True, "message": "Diagnostics completed"}
