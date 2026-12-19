import time
import threading
from datetime import datetime, timedelta
from config import (
    PERINTAH_HIDUP, PERINTAH_MATI
)
import database
from sse_manager import broadcast
import lg_manager
import wa_bridge
import tuya_manager

# Status tracking for each machine (unready/ready/occupied)
# Format: { "entity_id": end_datetime_object }
# For occupied (bypass): end_datetime_object = None (no timer)
machine_status = {}
machine_status_lock = threading.Lock()

# Customer info tracking for active machines
# Format: { "entity_id": { "name": "Agus", "phone": "08123..." } }
customer_info = {}
customer_info_lock = threading.Lock()

# Track active countdown threads and generation tokens to cancel stale countdowns immediately
active_countdown_threads = {}
countdown_generation = {}

# Track state transitions for WA notification triggers
# Format: { "entity_id": { "last_state": "Idle", "wa_start_sent": False, "wa_completion_sent": False } }
state_transitions = {}
state_transitions_lock = threading.Lock()

# Track why a machine was most recently released ("booking_expired", "completed", "stopped", "replaced")
# so Flutter clients switching tabs never mistake a completed session for an expired booking.
last_release_reason = {}

# Orders whose completion WA dispatch is currently in flight (prevents parallel duplicate sends
# WITHOUT prematurely marking orders.wa_completion_sent=1 before WA delivery/outbox completes).
_in_flight_order_wa = set()
_in_flight_wa_lock = threading.Lock()
_machine_op_locks = {}
_machine_op_locks_guard = threading.Lock()
_started_session_meta = {}


def _machine_op_mutex(entity_id):
    key = str(entity_id or "").strip().lower()
    with _machine_op_locks_guard:
        lock = _machine_op_locks.get(key)
        if lock is None:
            lock = threading.RLock()
            _machine_op_locks[key] = lock
        return lock


def _check_active_session_conflict(entity_id, order_id, customer_name):
    if get_machine_status(entity_id) != "unready":
        return None
    active = get_customer_info(entity_id)
    active_name = str(active.get("name") or "").strip() if active else ""
    if not active_name or active_name == "-":
        return None

    act_oid = active.get("order_id")
    if order_id and act_oid and int(order_id) == int(act_oid):
        return "already_started", 200

    if not order_id and customer_name:
        req_name = str(customer_name).strip()
        meta = _started_session_meta.get(entity_id)
        if meta and (time.time() - meta[2]) < 20.0 and active_name.lower() == req_name.lower():
            return "already_started", 200

    return (
        f"Mesin {entity_id} sedang aktif dipakai oleh {active_name}. Gunakan menu Ganti Pelanggan jika ingin mengganti.",
        409,
    )


def _dispatch_completion_wa(phone, customer_name, entity_id, order_id=None, wa_message=None, force=False):
    """Send completion WA in a background thread with atomic in-flight deduplication and accurate DB marking."""
    if not phone:
        return False
    oid = int(order_id) if order_id else None
    if oid:
        with _in_flight_wa_lock:
            if not force and oid in _in_flight_order_wa:
                print(f"[WA] Completion WA already in-flight for order #{oid} on {entity_id}. Skipping duplicate thread.")
                return False
            _in_flight_order_wa.add(oid)

    def _worker():
        try:
            if wa_message:
                _send_custom_completion_wa(phone, wa_message, entity_id, oid)
            else:
                wa_bridge.send_wa_cucian_selesai(phone, customer_name or "Pelanggan", entity_id, oid)
        finally:
            if oid:
                with _in_flight_wa_lock:
                    _in_flight_order_wa.discard(oid)

    threading.Thread(target=_worker, daemon=True).start()
    return True


def get_last_release_reason(entity_id):
    """Return the most recent release reason for entity_id, or empty string."""
    with customer_info_lock:
        return str(last_release_reason.get(entity_id, "") or "")


NON_RUNNING_STATES = {
    "idle", "-", "", "ready", "standby", "initial",
    "completed", "end", "finish", "finished",
    "unknown", "error", "error_occurred", "fault", "diagnosis",
    "stop", "offline", "offline (terputus)", "relay on"
}


def _is_active_run_state(run_state):
    """Return True only when run_state represents a genuinely active machine cycle."""
    val = str(run_state or "").strip().lower()
    if not val or val in NON_RUNNING_STATES:
        return False
    if "error" in val or "fault" in val or "offline" in val:
        return False
    return True


def _phones_conflict(phone_a, phone_b):
    """Return True if both phones normalize to valid numbers and they differ."""
    if not phone_a or not phone_b:
        return False
    na = wa_bridge._normalize_phone(phone_a)
    nb = wa_bridge._normalize_phone(phone_b)
    return bool(na and nb and na != nb)


def get_machine_status(entity_id):
    """Get machine status.
    Returns: 'ready' (no active booking timer) or 'unready' (booking timer active)
    """
    with machine_status_lock:
        end_time = machine_status.get(entity_id)
        if end_time and datetime.now() < end_time:
            return "unready"
    return "ready"


def get_active_order_for_customer(phone, name):
    """Find the most recent active order ID for this customer (prioritizing orders not yet WA'd)."""
    try:
        conn = database.get_db_connection()
        cursor = conn.cursor()
        normalized_phone = wa_bridge._normalize_phone(phone) if phone else None

        cutoff = (datetime.now() - timedelta(hours=48)).isoformat()
        cursor.execute(
            """
            SELECT id, customer_phone, customer_name, COALESCE(wa_completion_sent, 0)
            FROM orders
            WHERE LOWER(status) NOT IN ('completed', 'bypass clear', 'cancelled')
              AND order_date >= ?
            ORDER BY COALESCE(wa_completion_sent, 0) ASC, id DESC
            """,
            (cutoff,),
        )
        orders = cursor.fetchall()

        for oid, ophone, oname, _ in orders:
            dec_ophone = database.decrypt_val(ophone)
            dec_oname = database.decrypt_val(oname)
            norm_ophone = wa_bridge._normalize_phone(dec_ophone) if dec_ophone else None
            matched = False
            if norm_ophone and normalized_phone:
                if norm_ophone == normalized_phone:
                    matched = True
                else:
                    # Both have valid phones and they differ -> different people with same name
                    continue
            if not matched and dec_oname and name:
                n1 = dec_oname.strip().lower()
                n2 = name.strip().lower()
                if n1 == n2 and n2 not in ("pelanggan", "guest", "", "-", "unknown"):
                    matched = True
            if matched:
                conn.close()
                return oid
        conn.close()
    except Exception as e:
        print(f"[DB] Error finding active order for customer: {e}")
    return None


def has_pending_items_in_orders(phone, name, order_id=None):
    """Check if the customer/order has any pending/unstarted laundry/drying runs."""
    try:
        conn = database.get_db_connection()
        cursor = conn.cursor()

        # Normalize phone
        normalized_phone = wa_bridge._normalize_phone(phone) if phone else None

        matching_order_ids = []
        if order_id:
            # Explicit order_id: do NOT exclude 'finished' (which Flutter may set when reusing a washer slot
            # while drying is still pending); rely on exact usage count below.
            cursor.execute(
                "SELECT id FROM orders WHERE id = ? AND LOWER(status) NOT IN ('completed', 'bypass clear', 'cancelled')",
                (int(order_id),),
            )
            if cursor.fetchone():
                matching_order_ids.append(int(order_id))

        if not matching_order_ids and not order_id:
            # Fallback scan only when order_id was not supplied
            cutoff = (datetime.now() - timedelta(hours=48)).isoformat()
            cursor.execute(
                "SELECT id, customer_phone, customer_name FROM orders WHERE LOWER(status) NOT IN ('completed', 'finished', 'bypass clear', 'cancelled') AND order_date >= ? ORDER BY id DESC",
                (cutoff,),
            )
            orders = cursor.fetchall()

            for oid, ophone, oname in orders:
                dec_ophone = database.decrypt_val(ophone)
                dec_oname = database.decrypt_val(oname)
                norm_ophone = wa_bridge._normalize_phone(dec_ophone) if dec_ophone else None
                matched = False
                if norm_ophone and normalized_phone:
                    if norm_ophone == normalized_phone:
                        matched = True
                    else:
                        # Different phones -> different customers, never collide by name
                        continue
                if not matched and dec_oname and name:
                    n1 = dec_oname.strip().lower()
                    n2 = name.strip().lower()
                    if n1 == n2 and n2 not in ("pelanggan", "guest", "", "-", "unknown"):
                        matched = True
                if matched:
                    matching_order_ids.append(oid)

        if not matching_order_ids:
            conn.close()
            return False

        total_remaining = 0
        for oid in matching_order_ids:
            # Count total laundry runs in this order
            cursor.execute("""
                SELECT oi.item_name, oi.quantity, t.machine_type
                FROM order_items oi
                LEFT JOIN transactions t ON oi.item_id = t.id
                WHERE oi.order_id = ?
            """, (oid,))
            items = cursor.fetchall()

            total_wash = 0
            total_dry = 0
            for item_name, quantity, machine_type in items:
                m_type = str(machine_type or '').lower().strip()
                n = str(item_name or '').lower()
                qty = int(quantity or 1)
                if m_type == 'paket_cuci_kering':
                    total_wash += qty
                    total_dry += qty
                elif m_type == 'cuci':
                    total_wash += qty
                elif m_type in ('pengering', 'kering'):
                    total_dry += qty
                elif not m_type:
                    is_iron = any(k in n for k in ('gosok', 'setrika', 'iron', 'lipat'))
                    if not is_iron:
                        has_wash = ('cuci' in n or 'wash' in n or 'basah' in n) and 'kering saja' not in n
                        has_dry = 'kering' in n or 'pengering' in n or 'dry' in n
                        if has_wash:
                            total_wash += qty
                        if has_dry:
                            total_dry += qty

            if (total_wash + total_dry) == 0:
                continue

            # Count resolved usages in history separated strictly by machine_type first, then name fallback
            cursor.execute("""
                SELECT COUNT(*) FROM machine_usage_history muh
                LEFT JOIN machines m ON muh.machine_id = m.id
                WHERE muh.order_id = ? AND muh.status IN ('Success', 'Bypass Clear')
                AND (
                    LOWER(COALESCE(m.machine_type, '')) = 'cuci'
                    OR (
                        (m.id IS NULL OR COALESCE(m.machine_type, '') = '')
                        AND (
                            LOWER(muh.machine_name) LIKE '%bypass clear (cuci)%'
                            OR ((LOWER(muh.machine_name) LIKE '%cuci%' OR LOWER(muh.machine_name) LIKE '%wash%')
                                AND LOWER(muh.machine_name) NOT LIKE '%pengering%'
                                AND LOWER(muh.machine_name) NOT LIKE '%dry%')
                        )
                    )
                )
            """, (oid,))
            used_wash = cursor.fetchone()[0] or 0

            cursor.execute("""
                SELECT COUNT(*) FROM machine_usage_history muh
                LEFT JOIN machines m ON muh.machine_id = m.id
                WHERE muh.order_id = ? AND muh.status IN ('Success', 'Bypass Clear')
                AND (
                    LOWER(COALESCE(m.machine_type, '')) IN ('pengering', 'kering')
                    OR (
                        (m.id IS NULL OR COALESCE(m.machine_type, '') = '')
                        AND (
                            LOWER(muh.machine_name) LIKE '%bypass clear (pengering)%'
                            OR LOWER(muh.machine_name) LIKE '%pengering%'
                            OR LOWER(muh.machine_name) LIKE '%kering%'
                            OR LOWER(muh.machine_name) LIKE '%dry%'
                        )
                    )
                )
            """, (oid,))
            used_dry = cursor.fetchone()[0] or 0

            rem_wash = max(0, total_wash - used_wash)
            rem_dry = max(0, total_dry - used_dry)
            total_remaining += (rem_wash + rem_dry)

        conn.close()
        return total_remaining > 0
    except Exception as e:
        print(f"[DB] Error checking pending items in orders: {e}")
        return False


def is_machine_actively_running(eid):
    """Check if a specific machine is currently in an active running cycle (not completed/idle/stopped)."""
    try:
        with state_transitions_lock:
            tracker = dict(state_transitions.get(eid, {}))

        if tracker.get("wa_completion_sent", False) or tracker.get("cycle_completed", False):
            return False

        last_st = str(tracker.get("last_state") or "").strip()
        if _is_active_run_state(last_st):
            return True

        # Check LG ThinQ latest_state
        st = lg_manager.latest_state.get(eid, "")
        if st:
            parts = st.split("|")
            if len(parts) >= 3:
                state_val = parts[1].strip().upper()
                run_st_val = parts[2].strip()
                is_comp = parts[6].strip() if len(parts) > 6 else "0"
                if is_comp == "1" or not _is_active_run_state(run_st_val):
                    pass
                elif state_val in ("RUNNING", "RUN") or _is_active_run_state(run_st_val):
                    return True

        # Check Tuya dryer status
        is_tuya = tuya_manager.resolve_tuya_device(eid) is not None
        if is_tuya:
            try:
                status = tuya_manager.get_cached_dryer_status(eid)
                if status and status.get("success") and status.get("switch", False):
                    rem_sec = get_remaining_seconds(eid)
                    if rem_sec > 10:
                        return True
            except Exception:
                pass

        # Check countdown / timer for Tuya, booking, or manual offline machine
        rem_sec = get_remaining_seconds(eid)
        if rem_sec > 10:
            if tracker.get("saw_running", False) or tracker.get("wa_start_sent", False):
                return True
            if "Running" in last_st or "Offline" in last_st or "Menit" in last_st:
                return True
            # Also treat an active booking window for the same order as active so premature WA isn't sent
            with machine_status_lock:
                if active_countdown_threads.get(eid, False):
                    return True
    except Exception as e:
        print(f"[Monitor] Error checking active running state for {eid}: {e}")
    return False


def is_last_machine_for_customer(entity_id):
    """Check if this is the last active machine for the order (or customer if no order_id).

    Enforces 'cukup sekali dalam 1 nota' strictly per order_id so 2 separate notas
    for the same customer never block or cross-contaminate each other.
    """
    info = get_customer_info(entity_id)
    if not info:
        return True

    name = (info.get("name") or "").strip().lower()
    phone = info.get("phone")
    order_id = info.get("order_id")

    # Anti-duplicate rule: CUKUP SEKALI DALAM 1 NOTA
    if order_id:
        with _in_flight_wa_lock:
            if int(order_id) in _in_flight_order_wa:
                print(f"[WA] Completion WA already in-flight for order #{order_id}. Skipping.")
                return False
        if database.is_order_wa_completion_sent(order_id) or database.has_pending_wa_outbox_for_order(order_id):
            print(f"[WA] Completion WA already sent/queued for order #{order_id} on customer {name}. Skipping.")
            return False

    normalized_phone = wa_bridge._normalize_phone(phone) if phone else None
    # Global 15-min phone cooldown only applies when there is no distinct order_id
    if not order_id and normalized_phone and database.has_phone_received_event_recently(normalized_phone, "complete", cooldown_seconds=900):
        print(f"[WA] Phone {normalized_phone} received complete WA in last 15 min (no order_id). Skipping duplicate for {entity_id}.")
        return False

    # If this order (or customer without order_id) still has pending unstarted items, NOT last machine.
    if has_pending_items_in_orders(phone, name, order_id=order_id):
        print(f"[WA] Machine {entity_id} is not last: order #{order_id} / customer {name} still has pending unstarted items.")
        return False

    with customer_info_lock:
        other_entries = [(eid, dict(cinfo)) for eid, cinfo in customer_info.items() if eid != entity_id]

    for eid, cinfo in other_entries:
        match = False
        other_order_id = cinfo.get("order_id")
        if order_id and other_order_id:
            # Both machines have explicit order_id: ONLY match if they belong to the SAME nota!
            match = (int(order_id) == int(other_order_id))
        elif order_id or other_order_id:
            # One has an order_id and the other does not -> treat as independent
            match = False
        else:
            # Neither has order_id -> match by phone, or by name if phones don't conflict
            p = cinfo.get("phone")
            norm_p = wa_bridge._normalize_phone(p) if p else None
            if norm_p and normalized_phone:
                match = (norm_p == normalized_phone)
            elif not (norm_p and normalized_phone):
                n = (cinfo.get("name") or "").strip().lower()
                if n and name and n == name and name not in ("pelanggan", "guest", "", "-", "unknown"):
                    match = True

        if match and is_machine_actively_running(eid):
            print(f"[WA] Machine {entity_id} is not last: companion machine {eid} is still actively running.")
            return False

    return True


def get_other_active_machines(entity_id):
    """Return display names of other actively running machines belonging to this order/customer."""
    info = get_customer_info(entity_id)
    if not info:
        return []

    name = (info.get("name") or "").strip().lower()
    phone = info.get("phone")
    order_id = info.get("order_id")
    normalized_phone = wa_bridge._normalize_phone(phone) if phone else None

    with customer_info_lock:
        other_entries = [(eid, dict(cinfo)) for eid, cinfo in customer_info.items() if eid != entity_id]

    other_machines = []
    for eid, cinfo in other_entries:
        match = False
        other_order_id = cinfo.get("order_id")
        if order_id and other_order_id:
            match = (int(order_id) == int(other_order_id))
        elif not order_id and not other_order_id:
            p = cinfo.get("phone")
            norm_p = wa_bridge._normalize_phone(p) if p else None
            if norm_p and normalized_phone:
                match = (norm_p == normalized_phone)
            elif not (norm_p and normalized_phone):
                n = (cinfo.get("name") or "").strip().lower()
                if n and name and n == name and name not in ("pelanggan", "guest", "", "-", "unknown"):
                    match = True

        if match and is_machine_actively_running(eid):
            other_machines.append(eid.replace("_", " "))

    return other_machines


def is_wa_completion_sent(entity_id):
    """Check if WA completion notification was already sent for this machine or its active order."""
    with state_transitions_lock:
        tracker = state_transitions.get(entity_id, {})
        if tracker.get("wa_completion_sent", False):
            return True
    info = get_customer_info(entity_id)
    order_id = info.get("order_id") if info else None
    if order_id:
        with _in_flight_wa_lock:
            if int(order_id) in _in_flight_order_wa:
                return True
        if database.is_order_wa_completion_sent(order_id) or database.has_pending_wa_outbox_for_order(order_id):
            return True
    return False


def get_remaining_seconds(entity_id):
    """Get remaining seconds for a machine timer."""
    with machine_status_lock:
        end_time = machine_status.get(entity_id)
        if end_time:
            remaining = (end_time - datetime.now()).total_seconds()
            return max(0, int(remaining))
    return 0


def get_customer_info(entity_id):
    """Get customer info for an active machine."""
    with customer_info_lock:
        return customer_info.get(entity_id, {})


def set_customer_info(entity_id, name, phone, order_id=None):
    """Set customer info for an active machine."""
    with customer_info_lock:
        last_release_reason.pop(entity_id, None)
        customer_info[entity_id] = {
            "name": name,
            "phone": phone,
            "order_id": int(order_id) if order_id else None
        }


def clear_customer_info(entity_id, release_reason=None):
    """Clear customer info when machine becomes ready, recording release reason if provided."""
    with customer_info_lock:
        if entity_id in customer_info:
            del customer_info[entity_id]
        if release_reason is not None:
            last_release_reason[entity_id] = str(release_reason)


def set_machine_unready(entity_id, duration_seconds=300, source='customer',
                        customer_name=None, customer_phone=None, order_id=None):
    """Set machine to unready status (monitoring booking window).

    In v2 monitoring-only mode, this only:
    1. Sets the booking window timer (default 5 min)
    2. Saves customer info for WA notifications
    3. Schedules auto-release when timer expires
    No relay/ESP commands are sent.
    """
    end_time = datetime.now() + timedelta(seconds=duration_seconds)
    duration_minutes = duration_seconds // 60

    with machine_status_lock:
        machine_status[entity_id] = end_time
        gen = countdown_generation.get(entity_id, 0) + 1
        countdown_generation[entity_id] = gen
        active_countdown_threads[entity_id] = True

    # Save customer info
    if customer_name or customer_phone or order_id:
        set_customer_info(entity_id, customer_name, customer_phone, order_id=order_id)

    # Save to database for persistence (include customer info and initial checkpoint)
    database.save_active_timer(
        entity_id, end_time, source=source, duration_minutes=duration_minutes,
        customer_name=customer_name, customer_phone=customer_phone,
        last_remain_seconds=duration_seconds, is_running=0, run_state="Idle",
        wa_start_sent=0, wa_completion_sent=0, order_id=order_id
    )

    # Initialize state transition tracker for WA notifications
    with state_transitions_lock:
        state_transitions[entity_id] = {
            "last_state": "Idle",
            "wa_start_sent": False,
            "wa_completion_sent": False,
            "cycle_completed": False,
            "saw_running": False
        }

    # Start countdown broadcast
    _start_countdown_broadcast(entity_id, end_time, duration_minutes)


def _expire_booking(entity_id):
    """Handle expiration of booking window without starting (auto-release machine cleanly)."""
    print(f"[Timer] Booking window expired for {entity_id}. Auto-releasing machine cleanly.")

    # Capture order/customer info BEFORE clearing so expired usage returns to queue immediately
    info = get_customer_info(entity_id)
    expired_order_id = info.get("order_id") if info else None
    expired_cust_name = info.get("name") if info else None
    if expired_order_id:
        database.cancel_expired_booking_usage(expired_order_id, entity_id, customer_name=expired_cust_name)

    # 1. Clean up memory status & cancel countdown thread
    with machine_status_lock:
        active_countdown_threads[entity_id] = False
        countdown_generation[entity_id] = countdown_generation.get(entity_id, 0) + 1
        if entity_id in machine_status:
            del machine_status[entity_id]

    # 2. Log booking expiration
    database.log_usage(entity_id, "BOOKING_EXPIRED", source='system')
    now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    broadcast(f"LOG|{now_str}|{entity_id}|BOOKING_EXPIRED|{entity_id}|system")

    # 3. Clean database active timer
    database.remove_active_timer(entity_id)

    # 4. Clean customer info and state transitions
    clear_customer_info(entity_id, release_reason="booking_expired")
    _started_session_meta.pop(entity_id, None)
    with state_transitions_lock:
        if entity_id in state_transitions:
            del state_transitions[entity_id]

    # 5. Broadcast clean Ready/Idle state
    off_state = f"{entity_id}|Ready|Idle|--:--|-|-|0|-"
    lg_manager.latest_state[entity_id] = off_state
    broadcast(off_state)


def _release_machine(entity_id, reason="stopped"):
    """Release a machine back to Ready status (internal)."""
    # Cancel any active countdown thread & timer release
    with machine_status_lock:
        active_countdown_threads[entity_id] = False
        countdown_generation[entity_id] = countdown_generation.get(entity_id, 0) + 1
        if entity_id in machine_status:
            del machine_status[entity_id]

    # Log the release
    database.log_usage(entity_id, "RELEASE", source='system')
    now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    broadcast(f"LOG|{now_str}|{entity_id}|RELEASE|{entity_id}|system")

    # Broadcast Ready state immediately
    off_state = f"{entity_id}|Ready|Idle|--:--|-|-|0|-"
    lg_manager.latest_state[entity_id] = off_state
    broadcast(off_state)

    # Remove from database and memory
    database.remove_active_timer(entity_id)

    # Clear customer info and state transitions
    clear_customer_info(entity_id, release_reason=reason)
    _started_session_meta.pop(entity_id, None)
    with state_transitions_lock:
        if entity_id in state_transitions:
            del state_transitions[entity_id]


def _parse_thinq_remain_minutes(remain_time_str):
    """Parse ThinQ HH:MM (or single integer minutes) into integer minutes, or None if unavailable."""
    raw = str(remain_time_str or "").strip()
    if not raw or raw in ("--:--", "-", "None", "null"):
        return None
    try:
        parts = raw.split(":")
        if len(parts) == 1:
            return max(0, int(parts[0].strip()))
        elif len(parts) >= 2:
            p0 = int(parts[0].strip())
            p1 = int(parts[1].strip())
            return max(0, p0 * 60 + p1)
    except Exception:
        return None
    return None


def _finalize_completed_session(entity_id, final_run_state, is_completed):
    """Auto-release a machine cleanly once its wash/dry cycle has finished so the customer never gets stuck."""
    with machine_status_lock:
        active_countdown_threads[entity_id] = False
        countdown_generation[entity_id] = countdown_generation.get(entity_id, 0) + 1
        if entity_id in machine_status:
            del machine_status[entity_id]

    database.remove_active_timer(entity_id)
    clear_customer_info(entity_id, release_reason="completed")
    _started_session_meta.pop(entity_id, None)

    clean_run_state = "Completed" if is_completed else (final_run_state or "Idle")
    with state_transitions_lock:
        state_transitions[entity_id] = {
            "last_state": clean_run_state,
            "wa_start_sent": True,
            "wa_completion_sent": True,
            "cycle_completed": True,
            "saw_running": False,
        }

    comp_flag = "1" if is_completed else "0"
    rem_str = "0:00" if is_completed else "--:--"
    output = f"{entity_id}|Ready|{clean_run_state}|{rem_str}|-|-{('|' + comp_flag + '|-')}"
    lg_manager.latest_state[entity_id] = output
    broadcast(output)


def on_thinq_state_change(entity_id, new_run_state, remain_time_str, is_completed):
    """Called by lg_manager when ThinQ polling detects a state change.

    Core lifecycle rules:
    - Ignores stale END/Completed reports until the current booking has physically started running (saw_running=True).
    - While running: updates backup timer from live ThinQ remain time so long (>40m) cycles never trigger WA early.
    - Early WA trigger (remain <= 3 min while running, non-paused): sends completion WA once per nota,
      persists wa_completion_sent to DB, and keeps customer attached while drum finishes spinning.
    - Cycle ended (is_completed OR running -> Idle/Ready/Standby/Initial): sends completion WA if not already sent
      and is last machine for the nota, then auto-releases customer cleanly so card returns to Ready (no stuck state).
    - Physical hardware start after cycle_completed without booking: prevents ghost session hijacking (Case 1).
    """
    with state_transitions_lock:
        tracker = dict(state_transitions.get(entity_id, {}))
        last_state = tracker.get("last_state", "Idle")
        wa_start_sent = tracker.get("wa_start_sent", False)
        wa_completion_sent = tracker.get("wa_completion_sent", False)
        cycle_completed = tracker.get("cycle_completed", False)
        saw_running = tracker.get("saw_running", False)
        wait_prev_until = tracker.get("wait_prev_cycle_finish_until")

    # Get customer info for this machine
    info = get_customer_info(entity_id)
    customer_name = info.get("name")
    customer_phone = info.get("phone")
    order_id = info.get("order_id")

    # Strictly distinguish genuine active running states from Idle/Standby/Completed/Unknown/Error
    is_running = _is_active_run_state(new_run_state)
    is_paused = "pause" in str(new_run_state or "").lower()
    parsed_live_minutes = _parse_thinq_remain_minutes(remain_time_str)

    # Tail-end guard: if replace_customer occurred while previous wash was in its final <=5m spin,
    # ignore the lingering 0:01..0:05 tail of the previous cycle so the newly booked customer
    # is NOT prematurely WA'd and auto-released before loading their clothes.
    if wait_prev_until and not saw_running:
        now_dt = datetime.now()
        new_cycle_started = (
            str(new_run_state or "").strip().lower() == "detecting"
            or (is_running and parsed_live_minutes is not None and parsed_live_minutes > 5)
        )
        prev_cycle_ended = (not is_running) or is_completed or now_dt >= wait_prev_until
        if new_cycle_started or prev_cycle_ended:
            with state_transitions_lock:
                if entity_id in state_transitions:
                    state_transitions[entity_id].pop("wait_prev_cycle_finish_until", None)
            if not new_cycle_started:
                with state_transitions_lock:
                    if entity_id in state_transitions:
                        state_transitions[entity_id]["last_state"] = new_run_state
                return
        elif is_running:
            return

    with machine_status_lock:
        has_active_countdown = active_countdown_threads.get(entity_id, False)

    # CASE 1 FIX: Ghost Session Hijacking Prevention
    # Trigger ONLY when an actual active cycle (NOT Completed/Idle/Unknown) starts after previous cycle truly finished.
    if is_running and not is_completed and cycle_completed and not has_active_countdown:
        prev_name = customer_name or "Pelanggan"
        print(f"[LG] Physical cycle started on {entity_id} after previous cycle for {prev_name} completed.")
        print(f"[LG] Auto-releasing {prev_name} to prevent ghost session hijacking.")

        clear_customer_info(entity_id, release_reason="completed")
        _started_session_meta.pop(entity_id, None)
        customer_name = None
        customer_phone = None
        order_id = None
        info = {}

        with state_transitions_lock:
            state_transitions[entity_id] = {
                "last_state": new_run_state,
                "wa_start_sent": True,
                "wa_completion_sent": False,
                "cycle_completed": False,
                "saw_running": True,
            }

        config = lg_manager.load_lg_config()
        washer_dur = max(15, int(config.get("washer_duration_minutes", 40) or 40))
        end_time = datetime.now() + timedelta(minutes=washer_dur)
        with machine_status_lock:
            machine_status[entity_id] = end_time

        database.save_active_timer(
            entity_id, end_time, source='hardware', duration_minutes=washer_dur,
            customer_name=None, customer_phone=None,
            is_running=1, run_state=new_run_state
        )

        state = f"{entity_id}|Running|{new_run_state}|{remain_time_str}|-|-|0|-"
        lg_manager.latest_state[entity_id] = state
        broadcast(state)
        return

    if is_running:
        # Cancel any 5-minute booking countdown thread because machine has physically started running
        with machine_status_lock:
            if active_countdown_threads.get(entity_id, False):
                active_countdown_threads[entity_id] = False
                countdown_generation[entity_id] = countdown_generation.get(entity_id, 0) + 1
                print(f"[Countdown] Cancelled booking countdown for {entity_id} as physical cycle started ({new_run_state}).")

        # Keep saw_running updated in state_transitions
        with state_transitions_lock:
            if entity_id not in state_transitions:
                state_transitions[entity_id] = {
                    "last_state": new_run_state,
                    "wa_start_sent": False,
                    "wa_completion_sent": wa_completion_sent,
                    "cycle_completed": False,
                    "saw_running": True,
                }
            else:
                state_transitions[entity_id]["saw_running"] = True
                state_transitions[entity_id]["cycle_completed"] = False
        saw_running = True

    if is_running and not wa_start_sent:
        with state_transitions_lock:
            state_transitions[entity_id]["wa_start_sent"] = True
            state_transitions[entity_id]["last_state"] = new_run_state
            state_transitions[entity_id]["cycle_completed"] = False
            state_transitions[entity_id]["saw_running"] = True
        wa_start_sent = True

        config = lg_manager.load_lg_config()
        base_dur = max(15, int(config.get("washer_duration_minutes", 40) or 40))
        if parsed_live_minutes is not None and 0 < parsed_live_minutes <= 360:
            backup_minutes = min(240, max(base_dur, parsed_live_minutes + 10))
        else:
            backup_minutes = base_dur

        end_time = datetime.now() + timedelta(minutes=backup_minutes)
        with machine_status_lock:
            machine_status[entity_id] = end_time

        try:
            db_timer = database.get_active_timer(entity_id)
            source = db_timer['source'] if db_timer and 'source' in db_timer else 'customer'
        except Exception:
            db_timer = None
            source = 'customer'

        timer_order_id = order_id or (db_timer.get("order_id") if db_timer else None)
        database.save_active_timer(
            entity_id, end_time, source=source, duration_minutes=backup_minutes,
            customer_name=customer_name, customer_phone=customer_phone,
            is_running=1, run_state=new_run_state,
            wa_start_sent=1, wa_completion_sent=1 if wa_completion_sent else 0,
            order_id=timer_order_id
        )
    elif is_running and parsed_live_minutes is not None and 0 < parsed_live_minutes <= 360:
        # Dynamically sync backup timer with live ThinQ remaining time so >40-min cycles never expire prematurely
        desired_end = datetime.now() + timedelta(minutes=min(240, parsed_live_minutes + 10))
        with machine_status_lock:
            curr_end = machine_status.get(entity_id)
            if not curr_end or (desired_end - curr_end).total_seconds() > 120:
                machine_status[entity_id] = desired_end

    # Compute effective remaining minutes: prioritize live ThinQ sensor over backup timer
    if parsed_live_minutes is not None:
        remain_minutes = parsed_live_minutes
    else:
        remain_minutes = 999
        rem_sec = get_remaining_seconds(entity_id)
        if rem_sec > 0 and rem_sec <= 180:
            remain_minutes = (rem_sec + 59) // 60

    was_running = saw_running or wa_start_sent or _is_active_run_state(last_state)
    new_run_lower = str(new_run_state or "").strip().lower()
    is_stopped_now = (not is_running) and (new_run_lower in ("idle", "ready", "standby", "initial", "completed", "end", "finish", "finished", "-"))

    # 1. Early completion notice (<= 3 minutes left while actively running, non-paused)
    # Sends WA once per nota, persists wa_completion_sent, and keeps customer attached while drum finishes spinning.
    early_trigger = (
        is_running and not is_paused and not is_completed and
        remain_minutes <= 3 and not wa_completion_sent
    )
    if early_trigger and customer_phone:
        if is_last_machine_for_customer(entity_id):
            print(f"[WA] Machine {entity_id} early completion trigger (rem={remain_minutes}m, state={new_run_state}), sending completion WA (LAST machine)")
            _dispatch_completion_wa(customer_phone, customer_name, entity_id, order_id=order_id)
            wa_completion_sent = True
            with state_transitions_lock:
                if entity_id in state_transitions:
                    state_transitions[entity_id]["wa_completion_sent"] = True
            database.update_active_timer_checkpoint(
                entity_id,
                remain_seconds=max(0, remain_minutes * 60),
                run_state=new_run_state,
                is_running=1,
                wa_completion_sent=1,
            )
        else:
            print(f"[WA] Machine {entity_id} early trigger (rem={remain_minutes}m), but NOT last machine for order #{order_id} / {customer_name}. Suppressing WA.")

    # 2. Physical cycle actually finished (is_completed OR running -> Idle/Ready/Standby/Initial)
    # Require was_running=True so stale END/Completed reports on a brand-new booking NEVER fire prematurely.
    if was_running and (is_completed or is_stopped_now):
        if not wa_completion_sent and customer_phone:
            if is_last_machine_for_customer(entity_id):
                print(f"[WA] Machine {entity_id} cycle ended (is_comp={is_completed}, state={new_run_state}), sending completion WA (LAST machine)")
                _dispatch_completion_wa(customer_phone, customer_name, entity_id, order_id=order_id)
                wa_completion_sent = True
            else:
                print(f"[WA] Machine {entity_id} cycle ended, but NOT last machine for order #{order_id} / {customer_name}. Suppressing WA.")

        # Auto-release machine cleanly so customer disappears from card (never stuck / never reverts to BOOKING)
        _finalize_completed_session(entity_id, new_run_state, is_completed)
        return

    # Update last state (keep cycle_completed intact if machine was already idle/completed)
    with state_transitions_lock:
        if entity_id in state_transitions:
            state_transitions[entity_id]["last_state"] = new_run_state


def _evaluate_tuya_switch_off_sample(
    within_grace,
    status_ok_online,
    switch_on,
    is_running_or_long,
    cache_seq,
    last_off_seq,
    off_streak,
):
    """Require 3 distinct polls reporting switch=False after grace window before stopping dryer."""
    if within_grace:
        return "grace", 0, 0
    if not status_ok_online:
        return "confirming", last_off_seq, off_streak
    if switch_on:
        return "reset", 0, 0
    if not is_running_or_long:
        return "reset", 0, 0
    if cache_seq != last_off_seq:
        last_off_seq = cache_seq
        off_streak += 1
    if off_streak >= 3:
        return "confirmed_off", last_off_seq, off_streak
    return "confirming", last_off_seq, off_streak


def _start_countdown_broadcast(entity_id, end_time, duration_minutes=5):
    """Start a countdown broadcast thread for a machine.

    For LG machines: Adds control time to existing LG state as position 7.
    For manual-only machines: Creates full state with control time.
    Periodically checkpoints remaining seconds and timestamp to SQLite database.
    """
    with machine_status_lock:
        gen = countdown_generation.get(entity_id, 0) + 1
        countdown_generation[entity_id] = gen
        active_countdown_threads[entity_id] = True

    # Determine if this is an LG ThinQ machine (by checking discovered devices list)
    is_lg_machine = entity_id in lg_manager.get_discovered_devices()

    def _update_countdown(ent, end_dt, dur_min, is_lg, my_gen):
        is_tuya = tuya_manager.resolve_tuya_device(ent) is not None
        cancelled = False
        loop_tick = 0
        consecutive_switch_off = 0
        last_off_cache_seq = 0
        try:
            while True:
                # Check cancellation token & generation
                if countdown_generation.get(ent) != my_gen or not active_countdown_threads.get(ent, False):
                    cancelled = True
                    break

                with machine_status_lock:
                    if ent not in machine_status:
                        cancelled = True
                        break

                with state_transitions_lock:
                    tracker = state_transitions.get(ent, {})
                    is_running_flag = tracker.get("wa_start_sent", False) or (tracker.get("last_state") == "Running (Offline)")

                # Smooth 1-second wall-clock decrement from locked end_dt
                remaining = max(0, (end_dt - datetime.now()).total_seconds())

                # Periodic hardware switch verification every 5 seconds for Tuya smartplugs
                if is_tuya and (loop_tick % 5 == 0):
                    try:
                        status, age_secs, seq = tuya_manager.get_cached_dryer_snapshot(ent)
                        if not status or (not status.get("success") and age_secs >= 12.0) or age_secs >= 8.0:
                            status = tuya_manager.get_dryer_status(ent)
                            status, age_secs, seq = tuya_manager.get_cached_dryer_snapshot(ent)

                        within_grace = tuya_manager.is_within_start_grace_period(ent)
                        decision, last_off_cache_seq, consecutive_switch_off = _evaluate_tuya_switch_off_sample(
                            within_grace=within_grace,
                            status_ok_online=bool(status and status.get("success") and status.get("online", True)),
                            switch_on=bool(status and status.get("switch", False)),
                            is_running_or_long=(is_running_flag or dur_min > 5),
                            cache_seq=seq,
                            last_off_seq=last_off_cache_seq,
                            off_streak=consecutive_switch_off,
                        )
                        if decision == "confirmed_off":
                            print(f"[Tuya] Active dryer {ent} switch confirmed OFF ({consecutive_switch_off}/3). Stopping countdown.")
                            break
                        if decision == "confirming" and consecutive_switch_off > 0 and status and status.get("success"):
                            print(f"[Tuya] Suspected switch OFF for {ent} (sample {consecutive_switch_off}/3), confirming...")
                            status = tuya_manager.get_dryer_status(ent)
                    except Exception:
                        pass

                if remaining <= 0:
                    break

                m = int(remaining) // 60
                s = int(remaining) % 60
                control_time = f"{m}:{s:02d}"

                # Periodic checkpointing to SQLite database every 5 seconds
                if int(remaining) % 5 == 0 or remaining <= 5:
                    try:
                        curr_st = lg_manager.latest_state.get(ent, "")
                        parts = curr_st.split("|") if curr_st else []
                        curr_run_st = parts[2] if len(parts) > 2 else "Idle"
                        is_run = 1 if (curr_run_st not in ("Idle", "-", "", "Ready") or "Offline" in curr_run_st) else 0
                        database.update_active_timer_checkpoint(
                            ent,
                            remain_seconds=int(remaining),
                            run_state=curr_run_st,
                            is_running=is_run
                        )
                    except Exception as db_err:
                        pass

                import lg_manager
                config = lg_manager.load_lg_config()
                is_degraded_or_bypass = lg_manager.thinq_degraded or config.get("monitoring_mode") == "bypass"

                cust_info = get_customer_info(ent)
                cust_name_str = cust_info.get("name") if cust_info else "-"

                if is_lg and not is_degraded_or_bypass:
                    # Check if LG machine is currently reporting active wash cycle sensor data from ThinQ cloud
                    existing_state = lg_manager.latest_state.get(ent, "")
                    existing_parts = existing_state.split("|") if existing_state else []
                    run_st_val = existing_parts[2] if len(existing_parts) > 2 else ""

                    is_live_cloud_sensor = (
                        len(existing_parts) >= 6 and
                        ("Offline" not in run_st_val and "Menit" not in run_st_val) and
                        (_is_active_run_state(run_st_val) or run_st_val in ("Completed", "Error"))
                    )

                    if is_live_cloud_sensor:
                        # Machine is online and actively running cycle monitored by LG Cloud API!
                        # Preserve live cloud sensor data and customer name in slot 7 without overwriting.
                        while len(existing_parts) < 7:
                            existing_parts.append("-")
                        if len(existing_parts) == 7:
                            existing_parts.append(cust_name_str)
                        else:
                            existing_parts[7] = cust_name_str
                        state = "|".join(existing_parts)
                        lg_manager.latest_state[ent] = state
                    elif is_running_flag:
                        # Machine is offline / cloud degraded but has active customer run -> show fallback timer
                        state = f"{ent}|Running|Running (Offline)|{control_time}|-|-|0|{cust_name_str}"
                        lg_manager.latest_state[ent] = state
                        broadcast(state)
                    else:
                        # Booking window timer ticking down
                        state = f"{ent}|Ready|Idle|{control_time}|-|-|0|{cust_name_str}"
                        lg_manager.latest_state[ent] = state
                        broadcast(state)
                else:
                    # Manual/Tuya machine or degraded/bypass LG machine - broadcast directly
                    config = lg_manager.load_lg_config()
                    is_always_on = config.get("dryer_always_on", False)
                    if is_always_on and (is_tuya or 'pengering' in ent.lower() or 'dry' in ent.lower() or 'kering' in ent.lower()):
                        state = f"{ent}|Ready|Relay ON|--:--|-|-|0|{cust_name_str}"
                    elif is_running_flag or dur_min > 5:
                        if is_tuya or 'pengering' in ent.lower() or 'dry' in ent.lower() or 'kering' in ent.lower():
                            siklus_label = f"{dur_min} Menit"
                            state = f"{ent}|Running|{siklus_label}|{control_time}|-|-|0|{cust_name_str}"
                        else:
                            state = f"{ent}|Running|Running (Offline)|{control_time}|-|-|0|{cust_name_str}"
                    else:
                        state = f"{ent}|Ready|Idle|{control_time}|-|-|0|{cust_name_str}"
                    lg_manager.latest_state[ent] = state
                    broadcast(state)

                time.sleep(1)  # Smooth 1-second countdown tick
                loop_tick += 1

            if cancelled or countdown_generation.get(ent) != my_gen:
                print(f"[Countdown] Thread for {ent} (gen={my_gen}) exiting silently (cancelled/superseded).")
                return

            with _machine_op_mutex(ent):
                if countdown_generation.get(ent) != my_gen:
                    print(f"[Countdown] Thread for {ent} (gen={my_gen}) superseded before completion.")
                    return

                cust_info = get_customer_info(ent)
                cust_name = cust_info.get("name") if cust_info else None
                cust_name_str = cust_name if cust_name else "-"

                if is_tuya or 'pengering' in ent.lower() or 'dry' in ent.lower() or 'kering' in ent.lower():
                    # Check if this was an actual drying run (dur_min > 5 or is_running_flag)
                    if is_running_flag or dur_min > 5:
                        print(f"[Tuya] Completed drying cycle for {ent}. Triggering notifications.")
                        finish_and_notify(ent, send_wa=True)
                    else:
                        print(f"[Tuya] Booking window expired for {ent}. Setting Ready without WA selesai.")
                        _expire_booking(ent)
                elif is_lg:
                    # If it was an OFFLINE washer cycle (dur_min > 5 or is_running_flag), notify & auto-release cleanly
                    if is_running_flag or dur_min > 5:
                        print(f"[LG Offline] Offline wash cycle countdown ended for {ent}. Sending WA (if last) & auto-releasing cleanly.")
                        cust_phone = cust_info.get("phone") if cust_info else None
                        order_id = cust_info.get("order_id") if cust_info else None
                        if cust_phone and not is_wa_completion_sent(ent):
                            if is_last_machine_for_customer(ent):
                                _dispatch_completion_wa(cust_phone, cust_name, ent, order_id=order_id)
                            else:
                                print(f"[LG Offline] Machine {ent} completed, but NOT last machine for order #{order_id} / {cust_name}. Suppressing WA.")
                        _finalize_completed_session(ent, "Completed", is_completed=True)
                    else:
                        print(f"[LG] Booking window expired for {ent}. Setting Ready without WA selesai.")
                        _expire_booking(ent)
                else:
                    # Clean up memory status & notify for manual washers
                    if is_running_flag or dur_min > 5:
                        cust_phone = cust_info.get("phone") if cust_info else None
                        order_id = cust_info.get("order_id") if cust_info else None
                        if cust_phone and not is_wa_completion_sent(ent):
                            if is_last_machine_for_customer(ent):
                                _dispatch_completion_wa(cust_phone, cust_name, ent, order_id=order_id)
                        _finalize_completed_session(ent, "Completed", is_completed=True)
                    else:
                        _expire_booking(ent)
        finally:
            with machine_status_lock:
                if countdown_generation.get(ent) == my_gen:
                    if ent in active_countdown_threads:
                        del active_countdown_threads[ent]

    threading.Thread(target=_update_countdown, args=(entity_id, end_time, duration_minutes, is_lg_machine, gen), daemon=True).start()


def resume_active_timers():
    """Resume active timers and restore customer info from database after server restart/relog.

    Supports dual-mode recovery:
    1. Real-time Clock Mode (when PC clock is valid & synchronized with CMOS/NTP)
    2. Fallback State Mode (when PC clock is inaccurate / CMOS battery dead / clock reset)
    """
    timers = database.get_all_active_timers()
    now = datetime.now()
    resumed_count = 0

    for timer in timers:
        entity_id = timer['entity_id']
        end_time_str = timer.get('end_time')
        started_at_str = timer.get('started_at')
        last_saved_str = timer.get('last_saved_time') or started_at_str
        last_remain_seconds = timer.get('last_remain_seconds')
        source = timer.get('source', 'customer')
        customer_name = timer.get('customer_name')
        customer_phone = timer.get('customer_phone')
        duration_minutes = timer.get('duration_minutes', 40 if ('cuci' in entity_id.lower() or 'wash' in entity_id.lower()) else 45)
        is_running = timer.get('is_running', 0) == 1
        saved_run_state = timer.get('run_state') or ('Running (Offline)' if is_running else 'Idle')
        wa_start_sent = timer.get('wa_start_sent', 0) == 1
        wa_completion_sent = timer.get('wa_completion_sent', 0) == 1

        is_lg_machine = entity_id in lg_manager.get_discovered_devices()

        # Restore customer info (always, even if timer expired, so completion check has order_id)
        saved_order_id = timer.get('order_id')
        if customer_name or customer_phone or saved_order_id:
            if not saved_order_id and (customer_phone or customer_name):
                saved_order_id = get_active_order_for_customer(customer_phone, customer_name)
            set_customer_info(entity_id, customer_name, customer_phone, order_id=saved_order_id)

        # Determine if WA completion or start has been sent previously (check order flag + 24h wa_sent_log)
        if not wa_completion_sent and saved_order_id:
            wa_completion_sent = database.is_order_wa_completion_sent(saved_order_id)
        if not wa_completion_sent and customer_phone:
            wa_completion_sent = database.has_wa_been_sent(entity_id, "complete", customer_phone, cooldown_seconds=86400)
        if not wa_start_sent and customer_phone:
            wa_start_sent = database.has_wa_been_sent(entity_id, "start", customer_phone, cooldown_seconds=86400)

        with state_transitions_lock:
            state_transitions[entity_id] = {
                "last_state": saved_run_state,
                "wa_start_sent": wa_start_sent or is_running,
                "wa_completion_sent": wa_completion_sent,
                "cycle_completed": False,
                "saw_running": is_running or _is_active_run_state(saved_run_state),
            }

        # Parse timestamps
        last_saved_dt = None
        if last_saved_str:
            try:
                last_saved_dt = datetime.strptime(last_saved_str, "%Y-%m-%d %H:%M:%S")
            except Exception:
                pass

        end_time_dt = None
        if end_time_str:
            try:
                end_time_dt = datetime.strptime(end_time_str, "%Y-%m-%d %H:%M:%S")
            except Exception:
                pass

        # Fallback if last_remain_seconds is None or invalid
        if last_remain_seconds is None or last_remain_seconds < 0:
            if end_time_dt and last_saved_dt:
                last_remain_seconds = max(0, int((end_time_dt - last_saved_dt).total_seconds()))
            else:
                last_remain_seconds = duration_minutes * 60

        # For Tuya smartplugs, prioritize reading live hardware countdown from Tuya device
        is_tuya_device = tuya_manager.resolve_tuya_device(entity_id) is not None
        tuya_hardware_read = False
        effective_remaining = 0

        if is_tuya_device:
            try:
                tuya_stat = tuya_manager.get_dryer_status(entity_id)
                if tuya_stat and tuya_stat.get("success"):
                    is_on = tuya_stat.get("switch", False)
                    tuya_countdown = tuya_stat.get("countdown", 0)
                    if is_on and tuya_countdown > 0:
                        effective_remaining = int(tuya_countdown)
                        tuya_hardware_read = True
                        print(f"[Timer Recovery - Tuya Hardware Direct] {entity_id}: read exact hardware countdown directly from Tuya chip: {effective_remaining}s ({effective_remaining//60}m {effective_remaining%60}s)")
                    elif not is_on:
                        effective_remaining = 0
                        tuya_hardware_read = True
                        print(f"[Timer Recovery - Tuya Hardware Direct] {entity_id}: Tuya hardware reported switch OFF. Marking expired.")
            except Exception as tuya_e:
                print(f"[Timer Recovery] Error reading direct hardware countdown from Tuya for {entity_id}: {tuya_e}")

        if not tuya_hardware_read:
            # Check clock validity & Prioritize Real-time Clock (jam, tgl, tahun, menit, detik)
            if end_time_dt and now.year >= 2024:
                # Priority 1: Real-time Clock against target end_time (date, year, month, day, hour, min, sec)
                rem_from_end = (end_time_dt - now).total_seconds()
                if rem_from_end > 0:
                    effective_remaining = int(rem_from_end)
                    print(f"[Timer Recovery - Real Clock Priority] {entity_id}: target end_time={end_time_str} (now={now.strftime('%Y-%m-%d %H:%M:%S')}). Exact remaining: {effective_remaining}s ({effective_remaining//60}m {effective_remaining%60}s)")
                else:
                    effective_remaining = 0
                    print(f"[Timer Recovery - Expired] {entity_id}: target end_time={end_time_str} has passed (now={now.strftime('%Y-%m-%d %H:%M:%S')}).")
            elif last_saved_dt and last_remain_seconds is not None and now.year >= 2024:
                # Priority 2: Elapsed time since last saved checkpoint
                elapsed = max(0, (now - last_saved_dt).total_seconds())
                effective_remaining = max(0, int(last_remain_seconds - elapsed))
                print(f"[Timer Recovery - Checkpoint] {entity_id}: elapsed {int(elapsed)}s since {last_saved_str}. Remaining: {effective_remaining}s")
            else:
                # Priority 3: Fallback if clock reset / CMOS battery dead
                effective_remaining = max(0, int(last_remain_seconds)) if last_remain_seconds is not None else 0
                print(f"[Timer Recovery - State Fallback] {entity_id}: clock invalid, using last recorded seconds: {effective_remaining}s")

        if effective_remaining > 0:
            # Calculate new target end_time based on current runtime reference
            new_end_time = end_time_dt if (end_time_dt and end_time_dt > now) else (now + timedelta(seconds=effective_remaining))
            with machine_status_lock:
                machine_status[entity_id] = new_end_time

            # Update database checkpoint with new reference
            database.update_active_timer_checkpoint(
                entity_id,
                remain_seconds=effective_remaining,
                run_state=saved_run_state,
                is_running=1 if is_running else 0,
                wa_start_sent=1 if (wa_start_sent or is_running) else 0,
                wa_completion_sent=1 if wa_completion_sent else 0,
                end_time=new_end_time
            )

            m = effective_remaining // 60
            s = effective_remaining % 60
            control_time = f"{m}:{s:02d}"

            cust_name_str = customer_name if customer_name else "-"

            if is_running:
                # If machine was running offline or in wash cycle
                run_state_to_show = "Running (Offline)" if ("Offline" in saved_run_state or "offline" in saved_run_state.lower()) else saved_run_state
                state = f"{entity_id}|Running|{run_state_to_show}|{control_time}|-|-|0|{cust_name_str}"
            else:
                # Booking state
                if is_lg_machine:
                    state = f"{entity_id}|Ready|Idle|{control_time}|-|-|0|{cust_name_str}"
                else:
                    siklus_label = f"{duration_minutes} Menit"
                    state = f"{entity_id}|Ready|{siklus_label}|{control_time}|-|-|0|{cust_name_str}"

            lg_manager.latest_state[entity_id] = state
            broadcast(state)

            _start_countdown_broadcast(entity_id, new_end_time, duration_minutes)
            resumed_count += 1
        else:
            # Timer has expired while system was off
            print(f"[Timer Recovery] Timer expired for {entity_id} while offline. Customer: {customer_name}")
            if is_running or duration_minutes > 5:
                if customer_phone and not wa_completion_sent and is_last_machine_for_customer(entity_id):
                    _dispatch_completion_wa(customer_phone, customer_name, entity_id, order_id=saved_order_id)
                _finalize_completed_session(entity_id, "Completed" if is_lg_machine else "Idle", is_completed=is_lg_machine)
            else:
                _expire_booking(entity_id)

    print(f"[Timer] Resumed {resumed_count} active timer(s) and restored customer allocations from database")


def start_machine_monitoring(entity_id, customer_name=None, customer_phone=None,
                              source='customer', duration_seconds=300, order_id=None):
    """Start monitoring a machine (v2), serialized per machine with idempotency and active-session lock."""
    with _machine_op_mutex(entity_id):
        resolved_oid_preview = order_id if order_id is not None else (
            get_active_order_for_customer(customer_phone, customer_name) if (customer_name or customer_phone) else None
        )
        conflict = _check_active_session_conflict(entity_id, resolved_oid_preview, customer_name)
        if conflict is not None:
            return conflict
        return _start_machine_monitoring_unlocked(
            entity_id,
            customer_name=customer_name,
            customer_phone=customer_phone,
            source=source,
            duration_seconds=duration_seconds,
            order_id=order_id,
        )


def _start_machine_monitoring_unlocked(entity_id, customer_name=None, customer_phone=None,
                                       source='customer', duration_seconds=300, order_id=None):
    """Internal monitoring start implementation assuming caller holds _machine_op_mutex."""
    if not order_id and (customer_name or customer_phone):
        order_id = get_active_order_for_customer(customer_phone, customer_name)

    print(f"[Monitor] Starting monitoring for {entity_id} (customer={customer_name}, phone={customer_phone}, order_id={order_id}, duration={duration_seconds}s)")

    config = lg_manager.load_lg_config()
    is_always_on = config.get("dryer_always_on", False)
    configured_dryer_dur = config.get("dryer_duration_minutes", 45)
    monitoring_mode = config.get("monitoring_mode", "hybrid")

    is_tuya = tuya_manager.resolve_tuya_device(entity_id) is not None
    is_dryer = is_tuya or 'pengering' in entity_id.lower() or 'dry' in entity_id.lower() or 'kering' in entity_id.lower()

    if is_dryer:
        if duration_seconds <= 300:
            if is_always_on:
                duration_minutes = 0
                duration_seconds = 86400  # 24h open timer
            else:
                duration_minutes = configured_dryer_dur
                duration_seconds = duration_minutes * 60
        else:
            duration_minutes = duration_seconds // 60

        tuya_res = tuya_manager.start_dryer(entity_id, duration_minutes=duration_minutes)
        if not tuya_res.get("success"):
            err_detail = tuya_res.get("error") or "Perangkat tidak merespon (LAN & Cloud gagal)"
            if is_tuya and monitoring_mode != "bypass":
                print(f"[Tuya] Abort monitoring for {entity_id}: failed to start physical smartplug ({err_detail}).")
                return f"Gagal menyalakan smartplug Tuya {entity_id}: {err_detail}", 502
            print(f"[Tuya] Warning: Failed to start physical smartplug {entity_id}: {err_detail}. Continuing software monitoring.")

    # Check monitoring mode
    monitoring_mode = config.get("monitoring_mode", "hybrid")

    # Log usage (all modes)
    database.log_usage(entity_id, "MONITOR_START", source=source)
    now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    broadcast(f"LOG|{now_str}|{entity_id}|MONITOR_START|{entity_id}|{source}")

    # Determine if machine is offline or manual fallback (washers only)
    is_lg_machine = entity_id in lg_manager.get_discovered_devices()
    existing_state = lg_manager.latest_state.get(entity_id, "")
    is_currently_offline = (
        not is_dryer and (
            not is_lg_machine or
            "OFFLINE" in existing_state or
            "Offline" in existing_state or
            lg_manager.thinq_degraded or
            monitoring_mode == "bypass"
        )
    )

    configured_washer_dur = max(15, int(config.get("washer_duration_minutes", 40) or 40))
    if is_dryer:
        # duration_minutes and duration_seconds were already calculated above (including is_always_on=0)
        pass
    elif is_currently_offline and (not duration_seconds or duration_seconds <= 300):
        duration_minutes = configured_washer_dur
        duration_seconds = duration_minutes * 60
    else:
        duration_minutes = duration_seconds // 60 if duration_seconds else 5
        if duration_minutes <= 0:
            duration_minutes = 5
            duration_seconds = 300
    end_time = datetime.now() + timedelta(seconds=duration_seconds)

    # Initialize state tracker for the new transaction
    is_running_now = (is_dryer and (is_always_on or duration_minutes > 5)) or (is_currently_offline and duration_minutes > 5)
    if is_dryer:
        run_state_init = "Relay ON" if is_always_on else f"{duration_minutes} Menit"
    elif is_running_now:
        run_state_init = "Running (Offline)"
    else:
        run_state_init = "Idle"

    with state_transitions_lock:
        state_transitions[entity_id] = {
            "last_state": run_state_init,
            "wa_start_sent": True if is_running_now else False,
            "wa_completion_sent": False,
            "cycle_completed": False,
            "saw_running": True if is_running_now else False,
        }

    with machine_status_lock:
        machine_status[entity_id] = end_time

    with customer_info_lock:
        last_release_reason.pop(entity_id, None)
    if customer_name or customer_phone or order_id:
        set_customer_info(entity_id, customer_name, customer_phone, order_id=order_id)

    # Save to database with full checkpoint
    database.save_active_timer(
        entity_id, end_time, source=source, duration_minutes=duration_minutes,
        customer_name=customer_name, customer_phone=customer_phone,
        last_remain_seconds=duration_seconds,
        is_running=1 if is_running_now else 0,
        run_state=run_state_init,
        wa_start_sent=1 if is_running_now else 0,
        wa_completion_sent=0,
        order_id=order_id
    )

    m = duration_seconds // 60
    s = duration_seconds % 60
    control_time = f"{m}:{s:02d}"

    cust_name_str = customer_name if customer_name else "-"

    if is_dryer:
        if is_always_on:
            state = f"{entity_id}|Ready|Relay ON|--:--|-|-|0|{cust_name_str}"
        else:
            state = f"{entity_id}|Running|{duration_minutes} Menit|{control_time}|-|-|0|{cust_name_str}"
    elif is_running_now:
        state = f"{entity_id}|Running|Running (Offline)|{control_time}|-|-|0|{cust_name_str}"
    else:
        if is_lg_machine:
            existing_parts = existing_state.split("|") if existing_state else []
            if len(existing_parts) >= 4 and existing_parts[1] in ("Running", "RUNNING", "Run"):
                curr_state = existing_parts[1]
                curr_run_st = existing_parts[2]
                curr_remain = existing_parts[3]
                state = f"{entity_id}|{curr_state}|{curr_run_st}|{curr_remain}|-|-|0|{cust_name_str}"
            else:
                state = f"{entity_id}|Ready|Idle|{control_time}|-|-|0|{cust_name_str}"
        else:
            siklus_label = f"{duration_minutes} Menit"
            state = f"{entity_id}|Ready|{siklus_label}|{control_time}|-|-|0|{cust_name_str}"

    lg_manager.latest_state[entity_id] = state
    broadcast(state)

    # Start countdown broadcast with periodic checkpointing
    _start_countdown_broadcast(entity_id, end_time, duration_minutes)

    # Set smart polling next time
    if is_lg_machine and not is_currently_offline:
        existing_parts = existing_state.split("|") if existing_state else []
        if len(existing_parts) >= 4 and existing_parts[1] in ("Running", "RUNNING", "Run"):
            poll_interval = 5  # Force instant poll within 5s to process live run state
        else:
            poll_interval = 60
    elif is_currently_offline:
        poll_interval = 30
    else:
        poll_interval = 180
    lg_manager.set_next_poll_time(entity_id, poll_interval)
    _started_session_meta[entity_id] = (order_id, customer_name, time.time())

    return "monitoring_started", 200


def stop_machine_monitoring(entity_id, source='admin'):
    """Manually stop monitoring a machine and release it (serialized per machine, release before Tuya OFF).

    Returns:
        tuple (message, status_code)
    """
    with _machine_op_mutex(entity_id):
        print(f"[Monitor] Stopping monitoring for {entity_id} (source={source})")

        database.log_usage(entity_id, "MONITOR_STOP", source=source)
        now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
        broadcast(f"LOG|{now_str}|{entity_id}|MONITOR_STOP|{entity_id}|{source}")

        # Release memory + SQLite active_timers FIRST so concurrent GET / polls never resurrect old customer
        # while Tuya stop_dryer talks to LAN/Cloud.
        _release_machine(entity_id)

        # If Tuya device, turn it off physically while still holding per-machine mutex
        if tuya_manager.resolve_tuya_device(entity_id) is not None:
            tuya_manager.stop_dryer(entity_id)

        return "monitoring_stopped", 200


def _send_custom_completion_wa(phone, message, entity_id, order_id=None):
    """Send a custom manual WA message and record deduplication logs cleanly."""
    res = wa_bridge.send_wa_message(
        phone,
        message,
        machine=entity_id,
        event_type="complete",
        order_id=order_id,
    )
    if res and res.get("success") and not res.get("skipped"):
        database.log_wa_sent(entity_id, "complete", phone)
        if order_id:
            database.mark_order_wa_completion_sent(order_id)
    return res


def finish_and_notify(entity_id, send_wa=True, wa_message=None, customer_phone=None, force_send_wa=False):
    """Manually stop monitoring and release a machine (Selesaikan), serialized per machine.

    Sends completion WA to customer if send_wa is True and phone number is available.
    Enforces anti-duplicate and last-machine checks unless force_send_wa=True.
    Releases customer_info & active_timers BEFORE Tuya stop_dryer so stale names never reappear.

    Returns:
        tuple (message, status_code)
    """
    with _machine_op_mutex(entity_id):
        info = get_customer_info(entity_id)
        customer_name = info.get("name", "Pelanggan")
        target_phone = customer_phone or info.get("phone")
        order_id = info.get("order_id")

        print(f"[Monitor] Finishing machine {entity_id} for {customer_name} (send_wa={send_wa}, phone={target_phone}, custom_msg={bool(wa_message)}, force={force_send_wa})")

        if send_wa and target_phone:
            already_sent = is_wa_completion_sent(entity_id)
            if already_sent and not force_send_wa:
                print(f"[Monitor] Skipping duplicate WA on finish for {entity_id} (order #{order_id} already received/queued completion WA).")
            elif force_send_wa:
                _dispatch_completion_wa(target_phone, customer_name, entity_id, order_id=order_id, wa_message=wa_message, force=True)
            else:
                is_last = is_last_machine_for_customer(entity_id)
                if is_last:
                    _dispatch_completion_wa(target_phone, customer_name, entity_id, order_id=order_id, wa_message=wa_message, force=False)
                else:
                    print(f"[Monitor] Skipping automated WA selesai for {entity_id} because order #{order_id} / {customer_name} still has other active/pending machines.")

        database.log_usage(entity_id, "MONITOR_STOP", source='kasir')
        now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
        broadcast(f"LOG|{now_str}|{entity_id}|MONITOR_STOP|{entity_id}|kasir")

        # Release customer + active_timers IMMEDIATELY BEFORE hardware stop_dryer
        _release_machine(entity_id, reason="completed")

        # Turn off Tuya smartplug when finishing a timed dryer (keep relay ON only in dryer_always_on mode)
        if tuya_manager.resolve_tuya_device(entity_id) is not None:
            try:
                cfg = lg_manager.load_lg_config()
                if not cfg.get("dryer_always_on", False):
                    tuya_manager.stop_dryer(entity_id)
            except Exception:
                pass

        return "monitoring_stopped", 200


def replace_customer(entity_id, new_customer_name, new_customer_phone=None,
                     send_wa_to_previous=False, wa_message=None,
                     previous_customer_phone=None, new_order_id=None,
                     force_send_wa=False, duration_seconds=300):
    """Replace the customer on an occupied/active machine (fully serialized per machine).

    Used when kasir wants to assign a new customer to a machine that still
    has a previous customer.
    """
    with _machine_op_mutex(entity_id):
        prev_info = get_customer_info(entity_id)
        prev_name = prev_info.get("name", "")
        prev_phone = previous_customer_phone or prev_info.get("phone", "")
        prev_order_id = prev_info.get("order_id")

        print(f"[Monitor] Replacing customer on {entity_id}: {prev_name} -> {new_customer_name} (send_wa_prev={send_wa_to_previous}, prev_phone={prev_phone}, new_order_id={new_order_id}, custom_msg={bool(wa_message)}, force={force_send_wa})")

        # Send WA to previous customer ONLY if requested and not already sent (unless explicitly forced)
        if send_wa_to_previous and prev_phone:
            already_sent = is_wa_completion_sent(entity_id)
            if already_sent and not force_send_wa:
                print(f"[Monitor] Skipping duplicate WA to previous customer {prev_name} on {entity_id} (order #{prev_order_id} already WA'd/queued).")
            elif force_send_wa:
                _dispatch_completion_wa(prev_phone, prev_name, entity_id, order_id=prev_order_id, wa_message=wa_message, force=True)
            else:
                is_last = is_last_machine_for_customer(entity_id)
                if is_last:
                    _dispatch_completion_wa(prev_phone, prev_name, entity_id, order_id=prev_order_id, wa_message=wa_message, force=False)
                else:
                    print(f"[Monitor] Skipping automated WA selesai for previous customer {prev_name} on {entity_id} because they still have other active/pending machines.")

        database.log_usage(entity_id, "CUSTOMER_REPLACE", source='kasir')
        now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
        broadcast(f"LOG|{now_str}|{entity_id}|CUSTOMER_REPLACE|{prev_name}->{new_customer_name}|kasir")

        # Detect if physical LG washer is still finishing a <=5m tail spin when kasir replaces customer
        existing_before = lg_manager.latest_state.get(entity_id, "")
        prev_parts = existing_before.split("|") if existing_before else []
        prev_was_running_tail = False
        if len(prev_parts) >= 4:
            prev_st_val = prev_parts[1].strip().upper()
            prev_run_val = prev_parts[2].strip()
            prev_rem_min = _parse_thinq_remain_minutes(prev_parts[3])
            if (prev_st_val in ("RUNNING", "RUN") or _is_active_run_state(prev_run_val)) and prev_rem_min is not None and prev_rem_min <= 5:
                prev_was_running_tail = True

        # Release old customer state
        _release_machine(entity_id, reason="replaced")

        # Start fresh monitoring for new customer with explicit order_id
        res, code = _start_machine_monitoring_unlocked(
            entity_id,
            customer_name=new_customer_name,
            customer_phone=new_customer_phone,
            source='kasir',
            duration_seconds=duration_seconds,
            order_id=new_order_id,
        )
        if code >= 400 and tuya_manager.resolve_tuya_device(entity_id) is not None:
            try:
                cfg = lg_manager.load_lg_config()
                if not cfg.get("dryer_always_on", False):
                    tuya_manager.stop_dryer(entity_id)
            except Exception:
                pass
        if prev_was_running_tail:
            with state_transitions_lock:
                if entity_id in state_transitions and not state_transitions[entity_id].get("saw_running"):
                    state_transitions[entity_id]["wait_prev_cycle_finish_until"] = datetime.now() + timedelta(minutes=5)
        return res, code


def resolve_entity(machine_name):
    """Resolve a machine name to an identifier in discovered devices (LG ThinQ + Tuya + Database + Manual).
    Handles underscores and case-insensitivity.
    """
    if not machine_name:
        return None

    clean_input = str(machine_name).replace(' ', '_').lower().strip()

    # 1. Kumpulkan semua kandidat mesin yang terdaftar
    candidates = []

    # Dari database machines
    try:
        db_machines = database.get_all_machines()
        for m in db_machines:
            name = m.get("name", "")
            url = m.get("url", "")
            if name:
                candidates.append(name)
            if url and url != "-":
                candidates.append(url)
    except Exception:
        pass

    # Dari Tuya/Bardi smartplugs
    try:
        cz_devs = tuya_manager.get_cz_devices()
        for d in cz_devs:
            d_name = d.get("name")
            if d_name:
                candidates.append(d_name)
    except Exception:
        pass

    # Dari LG manager
    try:
        candidates.extend(lg_manager.get_discovered_devices())
        candidates.extend(lg_manager.get_manual_dryers())
    except Exception:
        pass

    # Cocokkan nama mesin (case-insensitive & underscore-insensitive)
    for m in candidates:
        if m.replace(' ', '_').lower().strip() == clean_input:
            return m.replace(' ', '_')

    # Fallback
    return str(machine_name).replace(' ', '_')
