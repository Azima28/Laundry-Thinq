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
    """Find the most recent active order ID for this customer."""
    try:
        import wa_bridge
        conn = database.get_db_connection()
        cursor = conn.cursor()
        normalized_phone = wa_bridge._normalize_phone(phone) if phone else None

        cutoff = (datetime.now() - timedelta(hours=48)).isoformat()
        cursor.execute("SELECT id, customer_phone, customer_name FROM orders WHERE LOWER(status) NOT IN ('completed', 'finished', 'bypass clear', 'cancelled') AND order_date >= ? ORDER BY id DESC", (cutoff,))
        orders = cursor.fetchall()

        for oid, ophone, oname in orders:
            dec_ophone = database.decrypt_val(ophone)
            dec_oname = database.decrypt_val(oname)
            matched = False
            if dec_ophone and normalized_phone:
                if wa_bridge._normalize_phone(dec_ophone) == normalized_phone:
                    matched = True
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
    """Check if the customer has any pending/unstarted laundry/drying runs in active orders."""
    try:
        import wa_bridge
        conn = database.get_db_connection()
        cursor = conn.cursor()

        # Normalize phone
        normalized_phone = wa_bridge._normalize_phone(phone) if phone else None

        matching_order_ids = []
        if order_id:
            cursor.execute("SELECT id FROM orders WHERE id = ? AND LOWER(status) NOT IN ('completed', 'finished', 'bypass clear', 'cancelled')", (int(order_id),))
            if cursor.fetchone():
                matching_order_ids.append(int(order_id))

        if not matching_order_ids:
            # Get active orders within the last 48 hours that are not completed, not finished, not bypassed, and not cancelled
            cutoff = (datetime.now() - timedelta(hours=48)).isoformat()
            cursor.execute("SELECT id, customer_phone, customer_name FROM orders WHERE LOWER(status) NOT IN ('completed', 'finished', 'bypass clear', 'cancelled') AND order_date >= ? ORDER BY id DESC", (cutoff,))
            orders = cursor.fetchall()

            for oid, ophone, oname in orders:
                dec_ophone = database.decrypt_val(ophone)
                dec_oname = database.decrypt_val(oname)
                matched = False
                # Match by phone if phone is provided
                if dec_ophone and normalized_phone:
                    if wa_bridge._normalize_phone(dec_ophone) == normalized_phone:
                        matched = True
                # Match by name if phone is not matched or unavailable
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
                m_type = str(machine_type or '').lower()
                n = str(item_name or '').lower()
                qty = int(quantity or 1)
                is_paket = (m_type == 'paket_cuci_kering')
                is_wash = is_paket or m_type == 'cuci' or 'cuci' in n or 'wash' in n
                is_dry = is_paket or m_type == 'pengering' or 'kering' in n or 'pengering' in n or 'dry' in n
                if is_wash:
                    total_wash += qty
                if is_dry:
                    total_dry += qty

            if (total_wash + total_dry) == 0:
                continue

            # Count resolved usages in history separated by cuci and dry (including Bypass Clear)
            cursor.execute("""
                SELECT COUNT(*) FROM machine_usage_history muh
                LEFT JOIN machines m ON muh.machine_id = m.id
                WHERE muh.order_id = ? AND muh.status IN ('Success', 'Bypass Clear')
                AND (m.machine_type = 'cuci' OR muh.machine_name LIKE '%cuci%' OR muh.machine_name LIKE '%wash%' OR muh.machine_name LIKE '%Bypass Clear (Cuci)%')
            """, (oid,))
            used_wash = cursor.fetchone()[0] or 0

            cursor.execute("""
                SELECT COUNT(*) FROM machine_usage_history muh
                LEFT JOIN machines m ON muh.machine_id = m.id
                WHERE muh.order_id = ? AND muh.status IN ('Success', 'Bypass Clear')
                AND (m.machine_type = 'pengering' OR muh.machine_name LIKE '%kering%' OR muh.machine_name LIKE '%pengering%' OR muh.machine_name LIKE '%dry%' OR muh.machine_name LIKE '%Bypass Clear (Pengering)%')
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
        # Check LG ThinQ state
        import lg_manager
        st = lg_manager.latest_state.get(eid, "")
        if st:
            parts = st.split("|")
            if len(parts) >= 3:
                state_val = parts[1].strip().upper()
                run_st_val = parts[2].strip().lower()
                is_comp = parts[6].strip() if len(parts) > 6 else "0"
                if is_comp == "1" or run_st_val in ("completed", "end", "idle", "-", "unknown"):
                    return False
                with state_transitions_lock:
                    tracker = state_transitions.get(eid, {})
                    if tracker.get("wa_completion_sent", False):
                        return False
                if state_val in ("RUNNING", "RUN") or run_st_val in ("washing", "rinsing", "spinning", "drying", "running", "pause", "detecting"):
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

        # Check countdown / timer for Tuya or manual offline machine
        rem_sec = get_remaining_seconds(eid)
        with state_transitions_lock:
            tracker = state_transitions.get(eid, {})
            wa_done = tracker.get("wa_completion_sent", False)
            last_st = tracker.get("last_state", "")
        if rem_sec > 10 and not wa_done:
            if "Running" in last_st or "Offline" in last_st or "Menit" in last_st:
                return True
    except Exception as e:
        print(f"[Monitor] Error checking active running state for {eid}: {e}")
    return False


def is_last_machine_for_customer(entity_id):
    """Check if this is the last active machine for the customer/order.

    Returns True if:
    1. Completion WA has NOT already been sent for this order / customer (cukup sekali dalam 1 nota).
    2. There are no pending/unstarted laundry/drying runs in active orders.
    3. There are no OTHER machines for this customer that are currently actively running.
    """
    info = get_customer_info(entity_id)
    if not info:
        return True

    name = (info.get("name") or "").strip().lower()
    phone = info.get("phone")
    order_id = info.get("order_id")

    # Anti-duplicate rule: CUKUP SEKALI DALAM 1 NOTA
    if order_id and database.is_order_wa_completion_sent(order_id):
        print(f"[WA] Completion WA already sent for order #{order_id} on customer {name}. Skipping.")
        return False

    normalized_phone = wa_bridge._normalize_phone(phone) if phone else None
    if normalized_phone and database.has_phone_received_event_recently(normalized_phone, "complete", cooldown_seconds=900):
        print(f"[WA] Phone {normalized_phone} received complete WA in last 15 min. Skipping duplicate for {entity_id}.")
        return False

    # If customer still has pending laundry items in queue/active orders (e.g. dryer not started yet, or second wash not started yet),
    # this machine is NOT the last machine.
    if has_pending_items_in_orders(phone, name, order_id=order_id):
        print(f"[WA] Machine {entity_id} is not last: customer {name} still has pending unstarted items in orders.")
        return False

    with customer_info_lock:
        for eid, cinfo in customer_info.items():
            if eid != entity_id:
                match = False
                # If both machines have same order_id, they belong to the same nota
                other_order_id = cinfo.get("order_id")
                if order_id and other_order_id and order_id == other_order_id:
                    match = True
                else:
                    p = cinfo.get("phone")
                    if p and normalized_phone:
                        if wa_bridge._normalize_phone(p) == normalized_phone:
                            match = True
                    else:
                        n = (cinfo.get("name") or "").strip().lower()
                        if n and name and n == name and name not in ("pelanggan", "guest", "", "-", "unknown"):
                            match = True

                if match:
                    # Check if this other machine is STILL ACTIVELY RUNNING
                    if is_machine_actively_running(eid):
                        print(f"[WA] Machine {entity_id} is not last: companion machine {eid} is still actively running.")
                        return False
    return True


def get_other_active_machines(entity_id):
    """Return a list of display names of other machines currently occupied/active for this customer."""
    info = get_customer_info(entity_id)
    if not info:
        return []

    name = (info.get("name") or "").strip().lower()
    phone = info.get("phone")

    normalized_phone = wa_bridge._normalize_phone(phone) if phone else None

    other_machines = []
    with customer_info_lock:
        for eid, cinfo in customer_info.items():
            if eid != entity_id:
                match = False
                p = cinfo.get("phone")
                if p and normalized_phone:
                    if wa_bridge._normalize_phone(p) == normalized_phone:
                        match = True
                else:
                    n = (cinfo.get("name") or "").strip().lower()
                    if n and name and n == name and name not in ("pelanggan", "guest", "", "-"):
                        match = True

                if match:
                    display_name = eid.replace("_", " ")
                    other_machines.append(display_name)

    return other_machines


def is_wa_completion_sent(entity_id):
    """Check if WA completion notification was already sent for this machine."""
    with state_transitions_lock:
        tracker = state_transitions.get(entity_id, {})
        return tracker.get("wa_completion_sent", False)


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
        customer_info[entity_id] = {
            "name": name,
            "phone": phone,
            "order_id": int(order_id) if order_id else None
        }


def clear_customer_info(entity_id):
    """Clear customer info when machine becomes ready."""
    with customer_info_lock:
        if entity_id in customer_info:
            del customer_info[entity_id]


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
            "cycle_completed": False
        }

    # Start countdown broadcast
    _start_countdown_broadcast(entity_id, end_time, duration_minutes)


def _expire_booking(entity_id):
    """Handle expiration of booking window without starting (auto-release machine cleanly)."""
    print(f"[Timer] Booking window expired for {entity_id}. Auto-releasing machine cleanly.")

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
    clear_customer_info(entity_id)
    with state_transitions_lock:
        if entity_id in state_transitions:
            del state_transitions[entity_id]

    # 5. Broadcast clean Ready/Idle state
    off_state = f"{entity_id}|Ready|Idle|--:--|-|-|0|-"
    lg_manager.latest_state[entity_id] = off_state
    broadcast(off_state)


def _release_machine(entity_id):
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
    clear_customer_info(entity_id)
    with state_transitions_lock:
        if entity_id in state_transitions:
            del state_transitions[entity_id]


def on_thinq_state_change(entity_id, new_run_state, remain_time_str, is_completed):
    """Called by lg_manager when ThinQ polling detects a state change.
    
    This is the core v2 logic for triggering WA notifications:
    - Idle -> Running: Send "cucian mulai" WA
    - remain ≤ 3 min OR is_completed: Send "cucian selesai" WA, mark as WA_SENT

    After WA completion is sent, machine stays in WA_SENT state (not auto-released).
    Kasir must manually replace/release via the UI.
    
    Args:
        entity_id: Machine name (e.g. "Mesin_Cuci_2")
        new_run_state: Current run state from ThinQ (e.g. "Idle", "Washing", "Rinsing")
        remain_time_str: Remaining time string (e.g. "1:15")
        is_completed: Whether the washing cycle is complete
    """
    with state_transitions_lock:
        tracker = state_transitions.get(entity_id, {})
        last_state = tracker.get("last_state", "Idle")
        wa_start_sent = tracker.get("wa_start_sent", False)
        wa_completion_sent = tracker.get("wa_completion_sent", False)
        cycle_completed = tracker.get("cycle_completed", False)

    # Get customer info for this machine
    info = get_customer_info(entity_id)
    customer_name = info.get("name")
    customer_phone = info.get("phone")

    # Transition: Idle -> Running (machine started washing)
    is_running = new_run_state not in ("Idle", "-", "", "Ready", "Standby")

    with machine_status_lock:
        has_active_countdown = active_countdown_threads.get(entity_id, False)

    # CASE 1 FIX: Ghost Session Hijacking Prevention
    # If the previous cycle was already completed (last_state == "Completed" or cycle_completed is True)
    # and the machine physically starts running AGAIN without an active booking countdown from POS:
    # the previous customer's session has finished! Auto-release previous customer and start clean unassigned run.
    if is_running and (last_state == "Completed" or cycle_completed) and not has_active_countdown:
        prev_name = customer_name or "Pelanggan"
        print(f"[LG] Physical cycle started on {entity_id} after previous cycle for {prev_name} completed.")
        print(f"[LG] Auto-releasing {prev_name} to prevent ghost session hijacking.")

        # 1. Clear previous customer info
        clear_customer_info(entity_id)
        customer_name = None
        customer_phone = None
        info = {}

        # 2. Reset state transitions for this new unassigned cycle
        with state_transitions_lock:
            state_transitions[entity_id] = {
                "last_state": new_run_state,
                "wa_start_sent": True,  # Hardware-only unassigned cycle: suppress WA start
                "wa_completion_sent": False,
                "cycle_completed": False
            }
            wa_start_sent = True
            wa_completion_sent = False
            cycle_completed = False

        # 3. Create 40-minute backup timer in memory and DB
        end_time = datetime.now() + timedelta(minutes=40)
        with machine_status_lock:
            machine_status[entity_id] = end_time

        database.save_active_timer(
            entity_id, end_time, source='hardware', duration_minutes=40,
            customer_name=None, customer_phone=None,
            is_running=1, run_state=new_run_state
        )

        # 4. Broadcast state as unassigned running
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

    if is_running and not wa_start_sent:
        with state_transitions_lock:
            if entity_id in state_transitions:
                state_transitions[entity_id]["wa_start_sent"] = True
                state_transitions[entity_id]["last_state"] = new_run_state
                state_transitions[entity_id]["cycle_completed"] = False

        # Set target end time to 40 minutes from now as a backup run timer
        end_time = datetime.now() + timedelta(minutes=40)
        with machine_status_lock:
            machine_status[entity_id] = end_time

        # Also persist the 40-minute backup timer to database
        try:
            db_timer = database.get_active_timer(entity_id)
            source = db_timer['source'] if db_timer and 'source' in db_timer else 'customer'
        except Exception:
            db_timer = None
            source = 'customer'

        timer_order_id = info.get("order_id") or (db_timer.get("order_id") if db_timer else None)

        database.save_active_timer(
            entity_id, end_time, source=source, duration_minutes=40,
            customer_name=customer_name, customer_phone=customer_phone,
            is_running=1, run_state=new_run_state,
            order_id=timer_order_id
        )
    
    # Check remaining time for early WA trigger (≤3 minutes)
    remain_minutes = 999
    try:
        parts = remain_time_str.split(":")
        if len(parts) == 1:
            remain_minutes = int(parts[0].strip())
        elif len(parts) >= 2:
            p0 = int(parts[0].strip())
            p1 = int(parts[1].strip())
            if p0 == 0:
                remain_minutes = p1
            else:
                remain_minutes = p0 * 60 + p1
    except:
        pass

    rem_sec = get_remaining_seconds(entity_id)
    if rem_sec > 0 and rem_sec <= 180:
        remain_minutes = min(remain_minutes, (rem_sec + 59) // 60)

    should_send_completion = False
    if not wa_completion_sent:
        was_running = False
        with state_transitions_lock:
            tr = state_transitions.get(entity_id, {})
            was_running = tr.get("wa_start_sent", False) or (tr.get("last_state") not in ("Idle", "-", "", "Ready", "Standby"))

        # Cycle ended triggers:
        # 1. ThinQ reports is_completed = True
        # 2. Machine is actively running and remain_minutes <= 3 (early completion notice, including 0 min)
        # 3. Machine was running and now turned off (new_run_state in Idle, Ready, Completed, -)
        cycle_ended = (
            is_completed or
            (is_running and new_run_state.lower() != "pause" and remain_minutes <= 3) or
            (was_running and new_run_state in ("Idle", "Ready", "Completed", "-") and not is_running)
        )

        if cycle_ended:
            is_last = is_last_machine_for_customer(entity_id)
            if is_last:
                should_send_completion = True
                print(f"[WA] Machine {entity_id} cycle ended (is_comp={is_completed}, rem={remain_minutes}m, state={new_run_state}), sending completion WA (LAST machine)")
            else:
                print(f"[WA] Machine {entity_id} cycle ended, but NOT last machine for customer {customer_name}. Suppressing WA.")

    if should_send_completion and customer_phone:
        print(f"[WA] Sending completion WA for {entity_id} to {customer_phone}")

        # Send WA "cucian selesai" in background thread
        threading.Thread(
            target=wa_bridge.send_wa_cucian_selesai,
            args=(customer_phone, customer_name or "Pelanggan", entity_id),
            daemon=True
        ).start()

        # Mark as WA sent — do NOT release machine
        # Machine stays with customer name + "wa_sent" badge until kasir replaces or completes
        with state_transitions_lock:
            if entity_id in state_transitions:
                state_transitions[entity_id]["wa_completion_sent"] = True
                state_transitions[entity_id]["cycle_completed"] = True

        order_id = info.get("order_id")
        if order_id:
            database.mark_order_wa_completion_sent(order_id)

    # Update SSE display state if ThinQ completed
    if is_completed:
        # Clear the active timer from memory so status becomes 'ready' for next cycle
        with machine_status_lock:
            if entity_id in machine_status:
                del machine_status[entity_id]
        database.remove_active_timer(entity_id)

        with state_transitions_lock:
            if entity_id in state_transitions:
                state_transitions[entity_id]["cycle_completed"] = True
                state_transitions[entity_id]["last_state"] = "Completed"

        # Retain customer name and mark completed flag as 1 so Flutter cards show "Selesai (WA Terkirim)"
        cust_name_str = customer_name if customer_name else "-"
        output = f"{entity_id}|Ready|Completed|0:00|-|-|1|{cust_name_str}"
        lg_manager.latest_state[entity_id] = output
        broadcast(output)

    # Update last state
    with state_transitions_lock:
        if entity_id in state_transitions:
            state_transitions[entity_id]["last_state"] = new_run_state
            if new_run_state in ("Completed", "End", "Finish"):
                state_transitions[entity_id]["cycle_completed"] = True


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
                        status = tuya_manager.get_cached_dryer_status(ent)
                        if not status or not status.get("success"):
                            status = tuya_manager.get_dryer_status(ent)
                        if status and status.get("success"):
                            if not status.get("switch", False) and (is_running_flag or dur_min > 5):
                                print(f"[Tuya] Active dryer {ent} switch turned OFF. Stopping countdown.")
                                break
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
                        run_st_val in ("Rinsing", "Washing", "Spinning", "Drying", "Running", "Completed") and
                        "Offline" not in run_st_val and
                        "Menit" not in run_st_val
                    )

                    if is_live_cloud_sensor:
                        # Machine is online and actively running cycle monitored by LG Cloud API!
                        # Do NOT overwrite with fallback - let LG polling broadcast live sensor data!
                        while len(existing_parts) < 7:
                            existing_parts.append("-")
                        if len(existing_parts) == 7:
                            existing_parts.append(control_time)
                        else:
                            existing_parts[7] = control_time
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
                    if is_always_on and (is_tuya or 'pengering' in ent.lower() or 'dry' in ent.lower()):
                        state = f"{ent}|Ready|Relay ON|--:--|-|-|0|{cust_name_str}"
                    elif is_running_flag or dur_min > 5:
                        siklus_label = f"{dur_min} Menit"
                        state = f"{ent}|Ready|{siklus_label}|{control_time}|-|-|0|{cust_name_str}"
                    else:
                        state = f"{ent}|Ready|Idle|{control_time}|-|-|0|{cust_name_str}"
                    lg_manager.latest_state[ent] = state
                    broadcast(state)

                time.sleep(1)  # Smooth 1-second countdown tick
                loop_tick += 1

            if cancelled or countdown_generation.get(ent) != my_gen:
                print(f"[Countdown] Thread for {ent} (gen={my_gen}) exiting silently (cancelled/superseded).")
                return

            # Final OFF state - clear control time but preserve customer name
            cust_info = get_customer_info(ent)
            cust_name = cust_info.get("name") if cust_info else None
            cust_name_str = cust_name if cust_name else "-"

            if is_lg:
                existing_state = lg_manager.latest_state.get(ent, "")
                existing_parts = existing_state.split("|") if existing_state else []
                if len(existing_parts) > 7:
                    existing_parts[7] = cust_name_str
                    state = "|".join(existing_parts)
                else:
                    state = f"{ent}|Ready|Idle|--:--|-|-|0|{cust_name_str}"
            else:
                state = f"{ent}|Ready|Idle|--:--|-|-|0|{cust_name_str}"

            lg_manager.latest_state[ent] = state
            broadcast(state)

            if is_tuya or 'pengering' in ent.lower() or 'dry' in ent.lower():
                # Check if this was an actual drying run (dur_min > 5 or is_running_flag)
                if is_running_flag or dur_min > 5:
                    print(f"[Tuya] Completed drying cycle for {ent}. Triggering notifications.")
                    finish_and_notify(ent, send_wa=True)
                else:
                    print(f"[Tuya] Booking window expired for {ent}. Setting Ready without WA selesai.")
                    _expire_booking(ent)
            elif is_lg:
                # If it was an OFFLINE washer cycle (dur_min > 5 or is_running_flag), set to Completed (Selesai) for cashier to take action:
                if is_running_flag or dur_min > 5:
                    print(f"[LG Offline] Offline wash cycle countdown ended for {ent}. Setting status to Completed (Menunggu Tindakan).")
                    with machine_status_lock:
                        if ent in machine_status:
                            del machine_status[ent]
                    state = f"{ent}|Ready|Completed|--:--|-|-|1|{cust_name_str}"
                    lg_manager.latest_state[ent] = state
                    broadcast(state)

                    # Trigger WA completion notification for the finished offline wash cycle
                    cust_phone = cust_info.get("phone") if cust_info else None
                    if cust_phone:
                        is_last = is_last_machine_for_customer(ent)
                        if is_last:
                            threading.Thread(
                                target=wa_bridge.send_wa_cucian_selesai,
                                args=(cust_phone, cust_name or "Pelanggan", ent),
                                daemon=True
                            ).start()
                            order_id = cust_info.get("order_id")
                            if order_id:
                                database.mark_order_wa_completion_sent(order_id)
                            with state_transitions_lock:
                                if ent in state_transitions:
                                    state_transitions[ent]["wa_completion_sent"] = True
                        else:
                            print(f"[LG Offline] Machine {ent} completed, but NOT last machine for customer {cust_name}. Suppressing WA.")
                else:
                    print(f"[LG] Booking window expired for {ent}. Setting Ready without WA selesai.")
                    _expire_booking(ent)
            else:
                # Clean up memory status for manual machines
                if is_running_flag or dur_min > 5:
                    with machine_status_lock:
                        if ent in machine_status:
                            del machine_status[ent]
                    state = f"{ent}|Ready|Completed|--:--|-|-|1|{cust_name_str}"
                    lg_manager.latest_state[ent] = state
                    broadcast(state)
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

        # Restore customer info (always, even if timer expired, since machine is not released!)
        if customer_name or customer_phone or timer.get('order_id'):
            saved_order_id = timer.get('order_id')
            if not saved_order_id and customer_phone:
                saved_order_id = get_active_order_for_customer(customer_phone, customer_name)
            set_customer_info(entity_id, customer_name, customer_phone, order_id=saved_order_id)

        # Determine if WA completion or start has been sent previously
        if not wa_completion_sent and customer_phone:
            wa_completion_sent = database.has_wa_been_sent(entity_id, "complete", customer_phone)
        if not wa_start_sent and customer_phone:
            wa_start_sent = database.has_wa_been_sent(entity_id, "start", customer_phone)

        with state_transitions_lock:
            state_transitions[entity_id] = {
                "last_state": saved_run_state,
                "wa_start_sent": wa_start_sent or is_running,
                "wa_completion_sent": wa_completion_sent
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
            completed_flag = "1" if wa_completion_sent else "0"
            run_state = "Completed" if is_lg_machine else "Idle"

            cust_name_str = customer_name if customer_name else "-"
            state = f"{entity_id}|Ready|{run_state}|0:00|-|-|{completed_flag}|{cust_name_str}"

            lg_manager.latest_state[entity_id] = state
            broadcast(state)

    print(f"[Timer] Resumed {resumed_count} active timer(s) and restored customer allocations from database")


def start_machine_monitoring(entity_id, customer_name=None, customer_phone=None,
                              source='customer', duration_seconds=300, order_id=None):
    """Start monitoring a machine (v2 monitoring-only, no relay).

    Mode-aware behavior:
    - Bypass mode: Instantly set to OCCUPIED (no timer, no countdown)
    - PAT/WideQ/Hybrid: Traditional booking window with countdown and offline fallback
    """
    if not order_id and (customer_name or customer_phone):
        order_id = get_active_order_for_customer(customer_phone, customer_name)

    print(f"[Monitor] Starting monitoring for {entity_id} (customer={customer_name}, phone={customer_phone}, order_id={order_id}, duration={duration_seconds}s)")

    config = lg_manager.load_lg_config()
    is_always_on = config.get("dryer_always_on", False)
    configured_dryer_dur = config.get("dryer_duration_minutes", 45)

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
            print(f"[Tuya] Warning: Failed to start physical smartplug {entity_id}: {tuya_res.get('error')}. Continuing software monitoring.")

    # Check monitoring mode
    monitoring_mode = config.get("monitoring_mode", "hybrid")

    # Log usage (all modes)
    database.log_usage(entity_id, "MONITOR_START", source=source)
    now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    broadcast(f"LOG|{now_str}|{entity_id}|MONITOR_START|{entity_id}|{source}")

    # Determine if machine is offline or manual fallback
    is_lg_machine = entity_id in lg_manager.get_discovered_devices()
    existing_state = lg_manager.latest_state.get(entity_id, "")
    is_currently_offline = (
        not is_lg_machine or
        "OFFLINE" in existing_state or
        "Offline" in existing_state or
        lg_manager.thinq_degraded
    )

    duration_minutes = duration_seconds // 60 if duration_seconds else 5
    if duration_minutes <= 0:
        duration_minutes = 5
        duration_seconds = 300
    end_time = datetime.now() + timedelta(seconds=duration_seconds)

    # Initialize state tracker for the new transaction
    is_running_now = (is_currently_offline or is_dryer) and duration_minutes > 5
    run_state_init = "Running (Offline)" if is_running_now else "Idle"

    with state_transitions_lock:
        state_transitions[entity_id] = {
            "last_state": run_state_init,
            "wa_start_sent": True if is_running_now else False,
            "wa_completion_sent": False,
            "cycle_completed": False
        }

    with machine_status_lock:
        machine_status[entity_id] = end_time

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

    if is_running_now:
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

    return "monitoring_started", 200


def stop_machine_monitoring(entity_id, source='admin'):
    """Manually stop monitoring a machine and release it.

    Returns:
        tuple (message, status_code)
    """
    print(f"[Monitor] Stopping monitoring for {entity_id} (source={source})")

    # If Tuya device, turn it off physically
    if tuya_manager.resolve_tuya_device(entity_id) is not None:
        tuya_manager.stop_dryer(entity_id)

    database.log_usage(entity_id, "MONITOR_STOP", source=source)
    now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    broadcast(f"LOG|{now_str}|{entity_id}|MONITOR_STOP|{entity_id}|{source}")

    _release_machine(entity_id)

    return "monitoring_stopped", 200


def finish_and_notify(entity_id, send_wa=True, wa_message=None, customer_phone=None):
    """Manually stop monitoring and release a machine (Selesaikan).

    Sends completion WA to customer if send_wa is True and phone number is available.

    Returns:
        tuple (message, status_code)
    """
    info = get_customer_info(entity_id)
    customer_name = info.get("name", "Pelanggan")
    target_phone = customer_phone or info.get("phone")
    order_id = info.get("order_id")

    print(f"[Monitor] Finishing machine {entity_id} for {customer_name} (send_wa={send_wa}, phone={target_phone}, custom_msg={bool(wa_message)})")

    if send_wa and target_phone:
        if wa_message:
            threading.Thread(
                target=wa_bridge.send_wa_message,
                args=(target_phone, wa_message),
                daemon=True
            ).start()
            if order_id:
                database.mark_order_wa_completion_sent(order_id)
        else:
            is_last = is_last_machine_for_customer(entity_id)
            if is_last:
                threading.Thread(
                    target=wa_bridge.send_wa_cucian_selesai,
                    args=(target_phone, customer_name, entity_id),
                    daemon=True
                ).start()
                if order_id:
                    database.mark_order_wa_completion_sent(order_id)
            else:
                print(f"[Monitor] Skipping automated WA selesai for {entity_id} because customer {customer_name} still has other active/pending machines.")

    database.log_usage(entity_id, "MONITOR_STOP", source='kasir')
    now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    broadcast(f"LOG|{now_str}|{entity_id}|MONITOR_STOP|{entity_id}|kasir")

    _release_machine(entity_id)
    return "monitoring_stopped", 200


def replace_customer(entity_id, new_customer_name, new_customer_phone=None,
                     send_wa_to_previous=False, wa_message=None,
                     previous_customer_phone=None):
    """Replace the customer on an occupied/active machine.

    Used when kasir wants to assign a new customer to a machine that still
    has a previous customer.

    Args:
        entity_id: Machine identifier
        new_customer_name: New customer's name
        new_customer_phone: New customer's phone (optional)
        send_wa_to_previous: Whether to send WA to previous customer
        wa_message: Custom WA message (None = use template)
        previous_customer_phone: Previous customer's phone if known by frontend

    Returns:
        tuple (message, status_code)
    """
    prev_info = get_customer_info(entity_id)
    prev_name = prev_info.get("name", "")
    prev_phone = previous_customer_phone or prev_info.get("phone", "")
    prev_order_id = prev_info.get("order_id")

    print(f"[Monitor] Replacing customer on {entity_id}: {prev_name} -> {new_customer_name} (send_wa_prev={send_wa_to_previous}, prev_phone={prev_phone}, custom_msg={bool(wa_message)})")

    # Send WA to previous customer if requested
    if send_wa_to_previous and prev_phone:
        if wa_message:
            threading.Thread(
                target=wa_bridge.send_wa_message,
                args=(prev_phone, wa_message),
                daemon=True
            ).start()
            if prev_order_id:
                database.mark_order_wa_completion_sent(prev_order_id)
        else:
            is_last = is_last_machine_for_customer(entity_id)
            if is_last:
                threading.Thread(
                    target=wa_bridge.send_wa_cucian_selesai,
                    args=(prev_phone, prev_name or "Pelanggan", entity_id),
                    daemon=True
                ).start()
                if prev_order_id:
                    database.mark_order_wa_completion_sent(prev_order_id)
            else:
                print(f"[Monitor] Skipping automated WA selesai for previous customer {prev_name} on {entity_id} because they still have other active/pending machines.")

    database.log_usage(entity_id, "CUSTOMER_REPLACE", source='kasir')
    now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    broadcast(f"LOG|{now_str}|{entity_id}|CUSTOMER_REPLACE|{prev_name}->{new_customer_name}|kasir")

    # Release old customer state
    _release_machine(entity_id)

    # Start fresh monitoring for new customer
    return start_machine_monitoring(
        entity_id,
        customer_name=new_customer_name,
        customer_phone=new_customer_phone,
        source='kasir'
    )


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
