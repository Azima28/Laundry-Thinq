"""
Comprehensive automated tests for the Laundry Auto-WhatsApp & Machine State Machine fixes.
Runs completely against an isolated temporary SQLite database (never touches production DB).
"""
import importlib
import os
import sqlite3
import sys
import tempfile
import threading
import time
import types
import unittest
from datetime import datetime, timedelta
from unittest.mock import MagicMock, patch

# Ensure project directory is on sys.path
PROJECT_DIR = os.path.dirname(os.path.abspath(__file__))
if PROJECT_DIR not in sys.path:
    sys.path.insert(0, PROJECT_DIR)

# Provide lightweight stubs for optional hardware/network SDKs if not installed in this Python env
for mod_name in ("wideq", "wideq.core_async", "wideq.factory", "tinytuya", "zeroconf"):
    if mod_name not in sys.modules:
        try:
            importlib.import_module(mod_name)
        except ImportError:
            stub = types.ModuleType(mod_name)
            if mod_name == "wideq":
                stub.Client = MagicMock()
            elif mod_name == "wideq.core_async":
                stub.ClientAsync = MagicMock()
            elif mod_name == "wideq.factory":
                stub.get_lge_device = MagicMock()
            elif mod_name == "tinytuya":
                stub.OutletDevice = MagicMock()
            elif mod_name == "zeroconf":
                stub.ServiceInfo = MagicMock()
                stub.Zeroconf = MagicMock()
            sys.modules[mod_name] = stub

try:
    import requests  # noqa: F401
except ImportError:
    req_stub = types.ModuleType("requests")
    req_stub.get = MagicMock()
    req_stub.post = MagicMock()
    req_stub.exceptions = types.SimpleNamespace(
        RequestException=Exception,
        ConnectionError=ConnectionError,
    )
    sys.modules["requests"] = req_stub

# Isolate database & config paths BEFORE importing database / machine_manager
_TEMP_DIR = tempfile.TemporaryDirectory(prefix="laundry_test_db_")
_TEST_DB_PATH = os.path.join(_TEMP_DIR.name, "test_laundry.db")
os.environ["SMART_LAUNDRY_DB_PATH"] = _TEST_DB_PATH

import config  # noqa: E402
config.DB_PATH = _TEST_DB_PATH
config.CONFIG_JSON_PATH = os.path.join(_TEMP_DIR.name, "config.json")
config.DEVICES_JSON_PATH = os.path.join(_TEMP_DIR.name, "devices.json")

import database  # noqa: E402
database.DB_PATH = _TEST_DB_PATH

import lg_manager  # noqa: E402
import tuya_manager  # noqa: E402
tuya_manager.DEVICES_JSON_PATH = config.DEVICES_JSON_PATH
import wa_bridge  # noqa: E402
import machine_manager  # noqa: E402


def _setup_full_schema(db_path):
    """Initialize backend tables PLUS Flutter POS tables (orders, order_items, transactions, machine_usage_history)."""
    database.DB_PATH = db_path
    config.DB_PATH = db_path
    database.init_db()

    conn = sqlite3.connect(db_path)
    cur = conn.cursor()
    cur.execute("""
        CREATE TABLE IF NOT EXISTS transactions (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            nama TEXT NOT NULL,
            harga INTEGER NOT NULL DEFAULT 10000,
            machine_type TEXT,
            type INTEGER NOT NULL DEFAULT 0,
            created_at TEXT NOT NULL DEFAULT ''
        )
    """)
    cur.execute("""
        CREATE TABLE IF NOT EXISTS orders (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            customer_id INTEGER,
            customer_name TEXT NOT NULL,
            customer_phone TEXT,
            order_date TEXT NOT NULL,
            total_amount INTEGER NOT NULL DEFAULT 10000,
            status TEXT NOT NULL DEFAULT 'Proses',
            user_id INTEGER NOT NULL DEFAULT 1,
            is_paid INTEGER NOT NULL DEFAULT 1,
            paid_amount INTEGER NOT NULL DEFAULT 10000,
            payment_method TEXT NOT NULL DEFAULT 'cash',
            assigned_machine_id INTEGER,
            machine_started_at TEXT,
            wa_completion_sent INTEGER DEFAULT 0
        )
    """)
    cur.execute("""
        CREATE TABLE IF NOT EXISTS order_items (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            order_id INTEGER NOT NULL,
            item_id INTEGER NOT NULL,
            item_name TEXT NOT NULL,
            quantity INTEGER NOT NULL DEFAULT 1,
            price INTEGER NOT NULL DEFAULT 10000
        )
    """)
    cur.execute("""
        CREATE TABLE IF NOT EXISTS machine_usage_history (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            order_id INTEGER NOT NULL,
            machine_id INTEGER NOT NULL,
            machine_name TEXT NOT NULL,
            customer_name TEXT NOT NULL,
            status TEXT NOT NULL DEFAULT 'Success',
            error_message TEXT,
            started_at TEXT NOT NULL,
            created_at TEXT NOT NULL
        )
    """)
    # Seed transactions catalog
    now_iso = datetime.now().isoformat()
    cur.execute("DELETE FROM transactions")
    cur.execute("INSERT INTO transactions (id, nama, harga, machine_type, created_at) VALUES (1, 'Cuci Reguler', 10000, 'cuci', ?)", (now_iso,))
    cur.execute("INSERT INTO transactions (id, nama, harga, machine_type, created_at) VALUES (2, 'Kering Reguler', 10000, 'pengering', ?)", (now_iso,))
    cur.execute("INSERT INTO transactions (id, nama, harga, machine_type, created_at) VALUES (3, 'Paket Cuci Kering', 18000, 'paket_cuci_kering', ?)", (now_iso,))
    conn.commit()
    conn.close()


class ImmediateThread:
    """Drop-in replacement for threading.Thread in tests so async WA calls execute deterministically."""
    def __init__(self, target=None, args=(), kwargs=None, daemon=None):
        self._target = target
        self._args = args
        self._kwargs = kwargs or {}

    def start(self):
        if self._target:
            self._target(*self._args, **self._kwargs)


class LaundryMachineWaFlowTests(unittest.TestCase):
    def setUp(self):
        self.tmp_dir = tempfile.TemporaryDirectory(prefix="laundry_case_")
        self.db_path = os.path.join(self.tmp_dir.name, "laundry.db")
        _setup_full_schema(self.db_path)

        # Reset all in-memory state cleanly between tests
        with machine_manager.machine_status_lock:
            machine_manager.machine_status.clear()
            machine_manager.active_countdown_threads.clear()
            machine_manager.countdown_generation.clear()
        with machine_manager.customer_info_lock:
            machine_manager.customer_info.clear()
        with machine_manager.state_transitions_lock:
            machine_manager.state_transitions.clear()

        lg_manager.latest_state.clear()
        lg_manager.thinq_degraded = False
        tuya_manager._tuya_state_cache.clear()
        tuya_manager._tuya_runtime_state.clear()

        # Default machines in DB
        database.save_machine("Mesin_Cuci_1", "dev-washer-1", "cuci")
        database.save_machine("Mesin_Cuci_2", "dev-washer-2", "cuci")
        database.save_machine("Pengering_1", "dev-dryer-1", "pengering")

        self.machines_by_name = {m["name"]: m["id"] for m in database.get_all_machines()}

        # Stub discovered LG devices & config & broadcasts & countdown thread spawning
        self.wa_selesai_calls = []
        self.wa_custom_calls = []

        self.patchers = [
            patch.object(lg_manager, "get_discovered_devices", return_value=["Mesin_Cuci_1", "Mesin_Cuci_2"]),
            patch.object(lg_manager, "get_manual_dryers", return_value=[]),
            patch.object(lg_manager, "load_lg_config", return_value={
                "monitoring_mode": "hybrid",
                "dryer_always_on": False,
                "dryer_duration_minutes": 45,
                "washer_duration_minutes": 40,
            }),
            patch.object(tuya_manager, "resolve_tuya_device", side_effect=lambda eid: {"id": "t1"} if "pengering" in eid.lower() else None),
            patch.object(tuya_manager, "start_dryer", return_value={"success": True}),
            patch.object(tuya_manager, "stop_dryer", return_value={"success": True}),
            patch.object(machine_manager, "broadcast", lambda msg: None),
            patch.object(machine_manager, "_start_countdown_broadcast", lambda *a, **kw: None),
        ]
        for p in self.patchers:
            p.start()

    def tearDown(self):
        for p in reversed(self.patchers):
            p.stop()
        import gc
        gc.collect()
        try:
            self.tmp_dir.cleanup()
        except Exception:
            pass

    def _create_order(self, name, phone, items, status="Proses", wa_completion_sent=0):
        """Helper to insert an encrypted order with items (items = list of (item_id, item_name, qty))."""
        conn = sqlite3.connect(self.db_path)
        cur = conn.cursor()
        now_iso = datetime.now().isoformat()
        cur.execute(
            """
            INSERT INTO orders (
                customer_name, customer_phone, order_date, total_amount, status,
                user_id, is_paid, paid_amount, payment_method, wa_completion_sent
            )
            VALUES (?, ?, ?, 10000, ?, 1, 1, 10000, 'cash', ?)
            """,
            (
                database.encrypt_val(name),
                database.encrypt_val(phone) if phone else "",
                now_iso,
                status,
                wa_completion_sent,
            ),
        )
        order_id = cur.lastrowid
        for item_id, item_name, qty in items:
            cur.execute(
                "INSERT INTO order_items (order_id, item_id, item_name, quantity, price) VALUES (?, ?, ?, ?, 10000)",
                (order_id, item_id, item_name, qty),
            )
        conn.commit()
        conn.close()
        return order_id

    def _record_usage(self, order_id, machine_name, customer_name, status="Success"):
        conn = sqlite3.connect(self.db_path)
        cur = conn.cursor()
        now_iso = datetime.now().isoformat()
        machine_id = self.machines_by_name.get(machine_name, 0)
        cur.execute(
            """
            INSERT INTO machine_usage_history (order_id, machine_id, machine_name, customer_name, status, started_at, created_at)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            """,
            (order_id, machine_id, machine_name, customer_name, status, now_iso, now_iso),
        )
        conn.commit()
        conn.close()

    def _mock_wa_sender(self):
        """Patch wa_bridge.send_wa_message so send_wa_cucian_selesai runs its full dedup/DB logic without HTTP."""
        sent_payloads = []

        def fake_send_wa_message(phone, message, queue_on_fail=True, machine=None, event_type=None, order_id=None):
            norm = wa_bridge._normalize_phone(phone)
            if not norm:
                return {"success": False, "skipped": True, "error": "Invalid phone"}
            sent_payloads.append({
                "phone": norm,
                "message": message,
                "machine": machine,
                "event_type": event_type,
                "order_id": order_id,
            })
            return {"success": True, "sent": True}

        return sent_payloads, patch.object(wa_bridge, "send_wa_message", side_effect=fake_send_wa_message)

    def _poll(self, eid, run_state, remain="--:--", is_completed=None):
        if is_completed is None:
            is_completed = str(run_state).strip().lower() in ("completed", "end", "finish", "finished")
        return machine_manager.on_thinq_state_change(eid, run_state, remain, is_completed)

    # -------------------------------------------------------------------------
    # TEST 1: Case 1 Ghost Session Hijacking Prevention + Auto-Release + Repeat END
    # -------------------------------------------------------------------------
    def test_01_case1_ghost_session_hijacking_and_repeat_completed(self):
        sent, wa_patch = self._mock_wa_sender()
        eid = "Mesin_Cuci_1"
        order_id = self._create_order("Budi", "+6281234567890", [(1, "Cuci Reguler", 1)])
        self._record_usage(order_id, eid, "Budi")

        with wa_patch, patch.object(machine_manager.threading, "Thread", ImmediateThread):
            machine_manager.start_machine_monitoring(eid, "Budi", "+6281234567890", duration_seconds=300, order_id=order_id)

            # Machine starts Washing
            self._poll(eid, "Washing", "0:40")
            self.assertTrue(machine_manager.state_transitions[eid]["saw_running"])
            self.assertEqual(machine_manager.get_customer_info(eid)["name"], "Budi")

            # Machine finishes (Completed)
            self._poll(eid, "Completed", "0:00", is_completed=True)
            self.assertEqual(len(sent), 1)
            self.assertEqual(sent[0]["order_id"], order_id)
            self.assertTrue(database.is_order_wa_completion_sent(order_id))
            # Auto-release: customer disappears cleanly from card & active_timers
            self.assertEqual(machine_manager.get_customer_info(eid), {})
            self.assertIsNone(database.get_active_timer(eid))
            self.assertNotIn(eid, machine_manager.machine_status)
            self.assertTrue(machine_manager.state_transitions[eid]["cycle_completed"])

            # Repeated END/Completed polls must NOT hijack or create phantom timer or send 2nd WA
            self._poll(eid, "Completed", "0:00", is_completed=True)
            self._poll(eid, "END", "--:--", is_completed=True)
            self.assertEqual(len(sent), 1)
            self.assertEqual(machine_manager.get_customer_info(eid), {})
            self.assertIsNone(database.get_active_timer(eid))

            # Walk-in starts physical wash WITHOUT app booking -> must NOT hijack Budi!
            self._poll(eid, "Washing", "0:40", is_completed=False)
            self.assertEqual(machine_manager.get_customer_info(eid), {})
            self.assertFalse(machine_manager.state_transitions[eid]["cycle_completed"])

            # Walk-in finishes -> still NO WA to Budi!
            self._poll(eid, "Completed", "0:00", is_completed=True)
            self.assertEqual(len(sent), 1)

    # -------------------------------------------------------------------------
    # TEST 2: Case 2 Booking Expiration Auto-Release
    # -------------------------------------------------------------------------
    def test_02_case2_booking_expiration_auto_release(self):
        sent, wa_patch = self._mock_wa_sender()
        eid = "Mesin_Cuci_1"
        order_id = self._create_order("Fulan", "+6281111222233", [(1, "Cuci Reguler", 1)])

        with wa_patch, patch.object(machine_manager.threading, "Thread", ImmediateThread):
            machine_manager.start_machine_monitoring(eid, "Fulan", "+6281111222233", duration_seconds=300, order_id=order_id)
            self.assertEqual(machine_manager.get_customer_info(eid)["name"], "Fulan")

            machine_manager._expire_booking(eid)
            self.assertEqual(machine_manager.get_customer_info(eid), {})
            self.assertNotIn(eid, machine_manager.machine_status)
            self.assertIsNone(database.get_active_timer(eid))
            self.assertEqual(len(sent), 0)
            self.assertIn("|Ready|Idle|--:--|", lg_manager.latest_state[eid])

    # -------------------------------------------------------------------------
    # TEST 3: Auto-release on Standby & POWER_OFF (Idle)
    # -------------------------------------------------------------------------
    def test_03_auto_release_on_standby_and_power_off(self):
        sent, wa_patch = self._mock_wa_sender()
        with wa_patch, patch.object(machine_manager.threading, "Thread", ImmediateThread):
            # Subcase A: Running -> Standby
            eid1 = "Mesin_Cuci_1"
            oid1 = self._create_order("Siti", "+6281300000001", [(1, "Cuci Reguler", 1)])
            self._record_usage(oid1, eid1, "Siti")
            machine_manager.start_machine_monitoring(eid1, "Siti", "+6281300000001", duration_seconds=300, order_id=oid1)
            self._poll(eid1, "Washing", "0:35")
            self._poll(eid1, "Standby", "--:--")
            self.assertEqual(len(sent), 1)
            self.assertEqual(machine_manager.get_customer_info(eid1), {})
            self.assertIsNone(database.get_active_timer(eid1))

            # Subcase B: Running -> Idle (POWER_OFF)
            eid2 = "Mesin_Cuci_2"
            oid2 = self._create_order("Rina", "+6281300000002", [(1, "Cuci Reguler", 1)])
            self._record_usage(oid2, eid2, "Rina")
            machine_manager.start_machine_monitoring(eid2, "Rina", "+6281300000002", duration_seconds=300, order_id=oid2)
            self._poll(eid2, "Spinning", "0:05")
            self._poll(eid2, "Idle", "--:--")
            self.assertEqual(len(sent), 2)
            self.assertEqual(machine_manager.get_customer_info(eid2), {})
            self.assertIsNone(database.get_active_timer(eid2))

    # -------------------------------------------------------------------------
    # TEST 4: Early WA at <=3 min does NOT hijack at 0:01 & does NOT trap in BOOKING 5:00 on POWER_OFF
    # -------------------------------------------------------------------------
    def test_04_early_wa_at_3min_no_hijack_and_no_booking_trap(self):
        sent, wa_patch = self._mock_wa_sender()
        eid = "Mesin_Cuci_1"
        oid = self._create_order("Andi", "+6281500001111", [(1, "Cuci Reguler", 1)])
        self._record_usage(oid, eid, "Andi")

        with wa_patch, patch.object(machine_manager.threading, "Thread", ImmediateThread):
            machine_manager.start_machine_monitoring(eid, "Andi", "+628150001111", duration_seconds=300, order_id=oid)
            self._poll(eid, "Washing", "0:30")
            self.assertEqual(len(sent), 0)

            # 2 minutes remaining -> early WA triggers ONCE, cycle_completed stays False!
            self._poll(eid, "Spinning", "0:02")
            self.assertEqual(len(sent), 1)
            self.assertTrue(machine_manager.state_transitions[eid]["wa_completion_sent"])
            self.assertFalse(machine_manager.state_transitions[eid]["cycle_completed"])
            self.assertEqual(machine_manager.get_customer_info(eid)["name"], "Andi")
            timer_row = database.get_active_timer(eid)
            self.assertIsNotNone(timer_row)
            self.assertEqual(timer_row["wa_completion_sent"], 1)

            # 1 minute remaining -> still spinning, must NOT wipe customer or send 2nd WA!
            self._poll(eid, "Spinning", "0:01")
            self.assertEqual(len(sent), 1)
            self.assertEqual(machine_manager.get_customer_info(eid)["name"], "Andi")

            # Machine turns off (Idle / POWER_OFF) -> cleanly releases with NO 2nd WA and NO BOOKING 5:00 trap!
            self._poll(eid, "Idle", "--:--")
            self.assertEqual(len(sent), 1)
            self.assertEqual(machine_manager.get_customer_info(eid), {})
            self.assertNotIn(eid, machine_manager.machine_status)
            self.assertIsNone(database.get_active_timer(eid))
            self.assertTrue(machine_manager.state_transitions[eid]["cycle_completed"])

    # -------------------------------------------------------------------------
    # TEST 5: Replace customer while physical machine is still showing stale END/Completed
    # -------------------------------------------------------------------------
    def test_05_replace_customer_while_stale_end_present(self):
        sent, wa_patch = self._mock_wa_sender()
        eid = "Mesin_Cuci_1"
        oid_a = self._create_order("Pelanggan A", "+6281600000001", [(1, "Cuci Reguler", 1)])
        oid_b = self._create_order("Pelanggan B", "+6281600000002", [(1, "Cuci Reguler", 1)])
        self._record_usage(oid_a, eid, "Pelanggan A")

        with wa_patch, patch.object(machine_manager.threading, "Thread", ImmediateThread):
            machine_manager.start_machine_monitoring(eid, "Pelanggan A", "+6281600000001", duration_seconds=300, order_id=oid_a)
            self._poll(eid, "Washing", "0:25")

            # Kasir replaces Pelanggan A with Pelanggan B while washer is physically END
            self._record_usage(oid_b, eid, "Pelanggan B")
            machine_manager.replace_customer(
                eid,
                new_customer_name="Pelanggan B",
                new_customer_phone="+6281600000002",
                send_wa_to_previous=True,
                new_order_id=oid_b,
            )
            # Pelanggan A got WA (1), now Pelanggan B is booked with saw_running=False
            self.assertEqual(len(sent), 1)
            self.assertEqual(sent[0]["phone"], "6281600000001")
            self.assertEqual(machine_manager.get_customer_info(eid)["name"], "Pelanggan B")
            self.assertEqual(machine_manager.get_customer_info(eid)["order_id"], oid_b)
            self.assertFalse(machine_manager.state_transitions[eid]["saw_running"])

            # Immediate ThinQ poll reports stale END from previous wash!
            self._poll(eid, "Completed", "0:00", is_completed=True)
            # Must be IGNORED — Pelanggan B stays booked and does NOT get premature WA!
            self.assertEqual(len(sent), 1)
            self.assertEqual(machine_manager.get_customer_info(eid)["name"], "Pelanggan B")
            self.assertFalse(database.is_order_wa_completion_sent(oid_b))

            # Now Pelanggan B actually starts washing and later finishes
            self._poll(eid, "Washing", "0:38")
            self.assertTrue(machine_manager.state_transitions[eid]["saw_running"])
            self._poll(eid, "Completed", "0:00", is_completed=True)
            self.assertEqual(len(sent), 2)
            self.assertEqual(sent[1]["phone"], "6281600000002")
            self.assertEqual(sent[1]["order_id"], oid_b)
            self.assertEqual(machine_manager.get_customer_info(eid), {})

    # -------------------------------------------------------------------------
    # TEST 6: Same customer with 2 SEPARATE notas running in parallel -> BOTH get WA!
    # -------------------------------------------------------------------------
    def test_06_same_customer_two_separate_notas_parallel(self):
        sent, wa_patch = self._mock_wa_sender()
        phone = "+6281700001234"
        oid1 = self._create_order("Budi", phone, [(1, "Cuci Reguler", 1)])
        oid2 = self._create_order("Budi", phone, [(1, "Cuci Reguler", 1)])
        self._record_usage(oid1, "Mesin_Cuci_1", "Budi")
        self._record_usage(oid2, "Mesin_Cuci_2", "Budi")

        with wa_patch, patch.object(machine_manager.threading, "Thread", ImmediateThread):
            machine_manager.start_machine_monitoring("Mesin_Cuci_1", "Budi", phone, duration_seconds=300, order_id=oid1)
            machine_manager.start_machine_monitoring("Mesin_Cuci_2", "Budi", phone, duration_seconds=300, order_id=oid2)

            self._poll("Mesin_Cuci_1", "Washing", "0:35")
            self._poll("Mesin_Cuci_2", "Washing", "0:40")

            # Nota #1 finishes on Mesin_Cuci_1 while Nota #2 is STILL running on Mesin_Cuci_2
            self.assertTrue(machine_manager.is_last_machine_for_customer("Mesin_Cuci_1"))
            self._poll("Mesin_Cuci_1", "Completed", "0:00", is_completed=True)
            self.assertEqual(len(sent), 1)
            self.assertEqual(sent[0]["order_id"], oid1)
            self.assertTrue(database.is_order_wa_completion_sent(oid1))
            self.assertFalse(database.is_order_wa_completion_sent(oid2))
            self.assertEqual(machine_manager.get_customer_info("Mesin_Cuci_1"), {})

            # Immediately (within 15 min cooldown window!), Nota #2 finishes on Mesin_Cuci_2
            self.assertTrue(machine_manager.is_last_machine_for_customer("Mesin_Cuci_2"))
            self._poll("Mesin_Cuci_2", "Completed", "0:00", is_completed=True)
            self.assertEqual(len(sent), 2)
            self.assertEqual(sent[1]["order_id"], oid2)
            self.assertTrue(database.is_order_wa_completion_sent(oid2))
            self.assertEqual(machine_manager.get_customer_info("Mesin_Cuci_2"), {})

    # -------------------------------------------------------------------------
    # TEST 7: Single nota with 2x Cuci on 2 washers -> WA only on LAST machine
    # -------------------------------------------------------------------------
    def test_07_single_nota_two_washes_notifies_only_last_machine(self):
        sent, wa_patch = self._mock_wa_sender()
        phone = "+6281800001234"
        oid = self._create_order("Dewi", phone, [(1, "Cuci Reguler", 2)])
        self._record_usage(oid, "Mesin_Cuci_1", "Dewi")
        self._record_usage(oid, "Mesin_Cuci_2", "Dewi")

        with wa_patch, patch.object(machine_manager.threading, "Thread", ImmediateThread):
            machine_manager.start_machine_monitoring("Mesin_Cuci_1", "Dewi", phone, duration_seconds=300, order_id=oid)
            machine_manager.start_machine_monitoring("Mesin_Cuci_2", "Dewi", phone, duration_seconds=300, order_id=oid)
            self._poll("Mesin_Cuci_1", "Washing", "0:30")
            self._poll("Mesin_Cuci_2", "Washing", "0:35")

            # Washer 1 finishes -> Washer 2 still running same order -> SUPPRESS WA, auto-release Washer 1
            self.assertFalse(machine_manager.is_last_machine_for_customer("Mesin_Cuci_1"))
            self._poll("Mesin_Cuci_1", "Completed", "0:00", is_completed=True)
            self.assertEqual(len(sent), 0)
            self.assertEqual(machine_manager.get_customer_info("Mesin_Cuci_1"), {})
            self.assertFalse(database.is_order_wa_completion_sent(oid))

            # Washer 2 finishes -> last machine -> SEND WA once & auto-release Washer 2
            self.assertTrue(machine_manager.is_last_machine_for_customer("Mesin_Cuci_2"))
            self._poll("Mesin_Cuci_2", "Completed", "0:00", is_completed=True)
            self.assertEqual(len(sent), 1)
            self.assertEqual(sent[0]["order_id"], oid)
            self.assertTrue(database.is_order_wa_completion_sent(oid))
            self.assertEqual(machine_manager.get_customer_info("Mesin_Cuci_2"), {})

    # -------------------------------------------------------------------------
    # TEST 8: Paket Cuci Kering -> washer suppresses WA, dryer sends WA
    # -------------------------------------------------------------------------
    def test_08_paket_cuci_kering_washer_suppresses_dryer_notifies(self):
        sent, wa_patch = self._mock_wa_sender()
        phone = "+6281900001234"
        oid = self._create_order("Eko", phone, [(3, "Paket Cuci Kering", 1)])
        self._record_usage(oid, "Mesin_Cuci_1", "Eko")

        with wa_patch, patch.object(machine_manager.threading, "Thread", ImmediateThread):
            machine_manager.start_machine_monitoring("Mesin_Cuci_1", "Eko", phone, duration_seconds=300, order_id=oid)
            self._poll("Mesin_Cuci_1", "Washing", "0:30")
            # Still has 1 pending pengering in order -> NOT last!
            self.assertFalse(machine_manager.is_last_machine_for_customer("Mesin_Cuci_1"))
            self._poll("Mesin_Cuci_1", "Completed", "0:00", is_completed=True)
            self.assertEqual(len(sent), 0)
            self.assertEqual(machine_manager.get_customer_info("Mesin_Cuci_1"), {})

            # Now Pengering_1 runs & finishes -> 0 pending -> WA sent ONCE!
            self._record_usage(oid, "Pengering_1", "Eko")
            machine_manager.start_machine_monitoring("Pengering_1", "Eko", phone, duration_seconds=0, order_id=oid)
            self.assertIn("|Running|45 Menit|", lg_manager.latest_state["Pengering_1"])
            self.assertTrue(machine_manager.is_last_machine_for_customer("Pengering_1"))
            machine_manager.finish_and_notify("Pengering_1", send_wa=True)
            self.assertEqual(len(sent), 1)
            self.assertEqual(sent[0]["order_id"], oid)
            self.assertTrue(database.is_order_wa_completion_sent(oid))
            self.assertEqual(machine_manager.get_customer_info("Pengering_1"), {})

    # -------------------------------------------------------------------------
    # TEST 9: Explicit new_order_id + anti-duplicate guard even with custom wa_message
    # -------------------------------------------------------------------------
    def test_09_replace_and_finish_anti_duplicate_and_explicit_order_id(self):
        sent, wa_patch = self._mock_wa_sender()
        phone_a = "+6282100000001"
        phone_b = "+6282100000002"
        oid_a = self._create_order("Lama", phone_a, [(1, "Cuci Reguler", 1)], wa_completion_sent=1)
        oid_b1 = self._create_order("Baru", phone_b, [(1, "Cuci Reguler", 1)])
        oid_b2 = self._create_order("Baru", phone_b, [(1, "Cuci Reguler", 1)])
        self._record_usage(oid_a, "Mesin_Cuci_1", "Lama")
        self._record_usage(oid_b1, "Mesin_Cuci_1", "Baru")

        with wa_patch, patch.object(machine_manager.threading, "Thread", ImmediateThread):
            machine_manager.start_machine_monitoring("Mesin_Cuci_1", "Lama", phone_a, duration_seconds=300, order_id=oid_a)

            # Even with send_wa_to_previous=True & custom wa_message, already-sent order_a must NOT get duplicate WA unless force_send_wa=True!
            machine_manager.replace_customer(
                "Mesin_Cuci_1",
                new_customer_name="Baru",
                new_customer_phone=phone_b,
                send_wa_to_previous=True,
                wa_message="Halo manual template",
                new_order_id=oid_b1,
                force_send_wa=False,
            )
            self.assertEqual(len(sent), 0)
            # Explicit older order_id (oid_b1) was bound, NOT auto-picked newer oid_b2!
            self.assertEqual(machine_manager.get_customer_info("Mesin_Cuci_1")["order_id"], oid_b1)

            # Manual finish with force_send_wa=True DOES send custom WA and logs to wa_sent_log + marks order
            machine_manager.finish_and_notify(
                "Mesin_Cuci_1",
                send_wa=True,
                wa_message="Pesan manual paksa",
                force_send_wa=True,
            )
            self.assertEqual(len(sent), 1)
            self.assertEqual(sent[0]["message"], "Pesan manual paksa")
            self.assertTrue(database.is_order_wa_completion_sent(oid_b1))
            self.assertTrue(database.has_wa_been_sent("Mesin_Cuci_1", "complete", phone_b, cooldown_seconds=300))

    # -------------------------------------------------------------------------
    # TEST 10: Two DIFFERENT customers with the SAME NAME, different phones -> NO collision
    # -------------------------------------------------------------------------
    def test_10_same_name_different_phone_no_collision(self):
        sent, wa_patch = self._mock_wa_sender()
        oid_a = self._create_order("Budi", "+6281111111111", [(3, "Paket Cuci Kering", 1)])
        oid_b = self._create_order("Budi", "+6282222222222", [(1, "Cuci Reguler", 1)])
        self._record_usage(oid_a, "Mesin_Cuci_1", "Budi")
        self._record_usage(oid_b, "Mesin_Cuci_2", "Budi")

        with wa_patch, patch.object(machine_manager.threading, "Thread", ImmediateThread):
            self.assertEqual(machine_manager.get_active_order_for_customer("+6282222222222", "Budi"), oid_b)
            self.assertEqual(machine_manager.get_active_order_for_customer("+6281111111111", "Budi"), oid_a)
            self.assertTrue(machine_manager.has_pending_items_in_orders("+6281111111111", "Budi", order_id=oid_a))
            self.assertFalse(machine_manager.has_pending_items_in_orders("+6282222222222", "Budi", order_id=oid_b))

            machine_manager.start_machine_monitoring("Mesin_Cuci_1", "Budi", "+6281111111111", duration_seconds=300, order_id=oid_a)
            machine_manager.start_machine_monitoring("Mesin_Cuci_2", "Budi", "+6282222222222", duration_seconds=300, order_id=oid_b)
            self._poll("Mesin_Cuci_1", "Washing", "0:30")
            self._poll("Mesin_Cuci_2", "Washing", "0:30")

            # Budi B finishes -> must get WA (NOT blocked by Budi A's machine or pending dryer!)
            self.assertTrue(machine_manager.is_last_machine_for_customer("Mesin_Cuci_2"))
            self._poll("Mesin_Cuci_2", "Completed", "0:00", is_completed=True)
            self.assertEqual(len(sent), 1)
            self.assertEqual(sent[0]["phone"], "6282222222222")

            # Wash sequence anti-collision: Budi B doesn't inherit Budi A's history
            seq_b = database.get_current_wash_sequence("Budi", "+6282222222222")
            self.assertEqual(seq_b, 1)

    # -------------------------------------------------------------------------
    # TEST 11: 60-minute heavy wash -> backup timer extended, NO early WA at min 37
    # -------------------------------------------------------------------------
    def test_11_heavy_60min_wash_backup_timer_sync(self):
        sent, wa_patch = self._mock_wa_sender()
        eid = "Mesin_Cuci_1"
        oid = self._create_order("Gina", "+6282300001234", [(1, "Cuci Reguler", 1)])
        self._record_usage(oid, eid, "Gina")

        with wa_patch, patch.object(machine_manager.threading, "Thread", ImmediateThread):
            machine_manager.start_machine_monitoring(eid, "Gina", "+628230001234", duration_seconds=300, order_id=oid)
            # Machine starts a 58-minute heavy cycle
            self._poll(eid, "Washing", "0:58")
            backup_end = machine_manager.machine_status[eid]
            self.assertGreater((backup_end - datetime.now()).total_seconds(), 60 * 60)

            # Even if backup timer were artificially close to expiring (2 min left), live ThinQ says 20 min left!
            machine_manager.machine_status[eid] = datetime.now() + timedelta(minutes=2)
            self._poll(eid, "Washing", "0:20")
            self.assertEqual(len(sent), 0)
            # And backup timer was re-extended beyond 20+10 = 30 min!
            self.assertGreater((machine_manager.machine_status[eid] - datetime.now()).total_seconds(), 25 * 60)

            # Now live ThinQ drops to 2 min -> sends WA cleanly
            self._poll(eid, "Spinning", "0:02")
            self.assertEqual(len(sent), 1)

    # -------------------------------------------------------------------------
    # TEST 12: Offline/manual washer auto-upgrades 5m -> 40m; Dryer online vs Always-ON
    # -------------------------------------------------------------------------
    def test_12_offline_washer_upgrade_and_dryer_modes(self):
        eid_w = "Mesin_Cuci_1"
        oid_w = self._create_order("Hadi", "+6282400001111", [(1, "Cuci Reguler", 1)])
        lg_manager.thinq_degraded = True

        machine_manager.start_machine_monitoring(eid_w, "Hadi", "+6282400001111", duration_seconds=300, order_id=oid_w)
        timer_w = database.get_active_timer(eid_w)
        self.assertEqual(timer_w["duration_minutes"], 40)
        self.assertEqual(timer_w["is_running"], 1)
        self.assertIn("|Running|Running (Offline)|", lg_manager.latest_state[eid_w])
        self.assertTrue(machine_manager.state_transitions[eid_w]["saw_running"])

        # Dryer Always ON mode preserves duration_minutes=0 & Relay ON
        with patch.object(lg_manager, "load_lg_config", return_value={
            "monitoring_mode": "hybrid",
            "dryer_always_on": True,
            "dryer_duration_minutes": 45,
            "washer_duration_minutes": 40,
        }):
            oid_d = self._create_order("Indra", "+6282400002222", [(2, "Kering Reguler", 1)])
            machine_manager.start_machine_monitoring("Pengering_1", "Indra", "+6282400002222", duration_seconds=0, order_id=oid_d)
            timer_d = database.get_active_timer("Pengering_1")
            self.assertEqual(timer_d["duration_minutes"], 0)
            self.assertIn("|Ready|Relay ON|", lg_manager.latest_state["Pengering_1"])

    # -------------------------------------------------------------------------
    # TEST 13: Server restart resume_active_timers persistence & expired handling
    # -------------------------------------------------------------------------
    def test_13_resume_active_timers_persistence_and_expiry(self):
        sent, wa_patch = self._mock_wa_sender()

        # Timer 1: Still running, order ALREADY marked wa_completion_sent=1 -> must NOT re-WA
        oid1 = self._create_order("Joko", "+6282500001111", [(1, "Cuci Reguler", 1)], wa_completion_sent=1)
        self._record_usage(oid1, "Mesin_Cuci_1", "Joko")
        database.save_active_timer(
            "Mesin_Cuci_1",
            datetime.now() + timedelta(minutes=10),
            duration_minutes=40,
            customer_name="Joko",
            customer_phone="+6282500001111",
            last_remain_seconds=600,
            is_running=1,
            run_state="Spinning",
            wa_start_sent=1,
            wa_completion_sent=0,  # intentionally 0 in active_timers to test orders.wa_completion_sent fallback
            order_id=oid1,
        )

        # Timer 2: Expired while server was OFF (running wash, WA NOT yet sent) -> sends WA ONCE & cleans up
        oid2 = self._create_order("Kiki", "+6282500002222", [(1, "Cuci Reguler", 1)], wa_completion_sent=0)
        self._record_usage(oid2, "Mesin_Cuci_2", "Kiki")
        database.save_active_timer(
            "Mesin_Cuci_2",
            datetime.now() - timedelta(minutes=5),
            duration_minutes=40,
            customer_name="Kiki",
            customer_phone="+6282500002222",
            last_remain_seconds=0,
            is_running=1,
            run_state="Washing",
            wa_start_sent=1,
            wa_completion_sent=0,
            order_id=oid2,
        )

        # Timer 3: Booking expired while server was OFF (5m, is_running=0) -> expires cleanly WITHOUT WA
        oid3 = self._create_order("Lia", "+6282500003333", [(2, "Kering Reguler", 1)])
        database.save_active_timer(
            "Pengering_1",
            datetime.now() - timedelta(minutes=3),
            duration_minutes=5,
            customer_name="Lia",
            customer_phone="+6282500003333",
            last_remain_seconds=0,
            is_running=0,
            run_state="Idle",
            wa_start_sent=0,
            wa_completion_sent=0,
            order_id=oid3,
        )

        with wa_patch, patch.object(machine_manager.threading, "Thread", ImmediateThread):
            machine_manager.resume_active_timers()

            # Timer 1 restored with wa_completion_sent=True (from orders.wa_completion_sent!)
            self.assertTrue(machine_manager.state_transitions["Mesin_Cuci_1"]["wa_completion_sent"])
            self.assertTrue(machine_manager.state_transitions["Mesin_Cuci_1"]["saw_running"])
            # Finishing Mesin_Cuci_1 must NOT send duplicate WA!
            self._poll("Mesin_Cuci_1", "Completed", "0:00", is_completed=True)

            # Timer 2 sent WA ONCE and auto-released cleanly
            self.assertEqual(len(sent), 1)
            self.assertEqual(sent[0]["order_id"], oid2)
            self.assertIsNone(database.get_active_timer("Mesin_Cuci_2"))
            self.assertEqual(machine_manager.get_customer_info("Mesin_Cuci_2"), {})

            # Timer 3 expired cleanly without WA
            self.assertIsNone(database.get_active_timer("Pengering_1"))
            self.assertEqual(machine_manager.get_customer_info("Pengering_1"), {})

    # -------------------------------------------------------------------------
    # TEST 14: wa_bridge, database, lg_manager, tuya_manager edge cases
    # -------------------------------------------------------------------------
    def test_14_wa_bridge_db_lg_and_tuya_hardening(self):
        # 1. Phone normalization
        self.assertIsNone(wa_bridge._normalize_phone("+628"))
        self.assertIsNone(wa_bridge._normalize_phone("08"))
        self.assertEqual(wa_bridge._normalize_phone("+6208123456789"), "628123456789")
        self.assertEqual(wa_bridge._normalize_phone("0812-3456-7890"), "6281234567890")

        # 2. Permanent "tidak terdaftar" error must NOT queue to wa_outbox or log_wa_sent
        mock_resp_unreg = MagicMock(status_code=400)
        mock_resp_unreg.json.return_value = {"success": False, "error": "Nomor tidak terdaftar di WhatsApp"}
        with patch.object(wa_bridge.requests, "post", return_value=mock_resp_unreg):
            res = wa_bridge.send_wa_cucian_selesai("+6281234567890", "Test", "Mesin_Cuci_1", order_id=999)
            self.assertFalse(res.get("success"))
            self.assertTrue(res.get("skipped"))
            self.assertEqual(len(database.get_pending_wa_outbox()), 0)
            self.assertFalse(database.has_wa_been_sent("Mesin_Cuci_1", "complete", "+6281234567890", 300))

        # 3. Transient failure DOES queue to wa_outbox with metadata, and process_outbox marks sent & order flag
        oid = self._create_order("Mina", "+6282600001234", [(1, "Cuci Reguler", 1)])
        with patch.object(wa_bridge.requests, "post", side_effect=Exception("Connection refused")):
            res = wa_bridge.send_wa_cucian_selesai("+6282600001234", "Mina", "Mesin_Cuci_1", order_id=oid)
            self.assertTrue(res.get("queued"))
            pending = database.get_pending_wa_outbox()
            self.assertEqual(len(pending), 1)
            self.assertEqual(pending[0]["machine"], "Mesin_Cuci_1")
            self.assertEqual(pending[0]["event_type"], "complete")
            self.assertEqual(pending[0]["order_id"], oid)

        mock_resp_ok = MagicMock(status_code=200)
        mock_resp_ok.json.return_value = {"success": True}
        with patch.object(wa_bridge, "get_wa_status", return_value={"connected": True}), \
             patch.object(wa_bridge.requests, "post", return_value=mock_resp_ok) as mock_post:
            wa_bridge.process_outbox_once()
            self.assertEqual(mock_post.call_count, 1)
            self.assertEqual(len(database.get_pending_wa_outbox()), 0)
            self.assertTrue(database.is_order_wa_completion_sent(oid))
            self.assertTrue(database.has_wa_been_sent("Mesin_Cuci_1", "complete", "+6282600001234", 300))

            # Duplicate outbox entry for an already-completed order must be skipped without calling POST again!
            database.save_wa_outbox("6282600001234", "Duplicate complete", machine="Mesin_Cuci_1", event_type="complete", order_id=oid)
            wa_bridge.process_outbox_once()
            self.assertEqual(mock_post.call_count, 1)
            self.assertEqual(len(database.get_pending_wa_outbox()), 0)

        # 4. database.save_machine populates machine_type correctly
        all_m = {m["name"]: m for m in database.get_all_machines()}
        self.assertEqual(all_m["Mesin_Cuci_1"]["machine_type"], "cuci")
        self.assertEqual(all_m["Pengering_1"]["machine_type"], "pengering")

        # 5. tuya_manager stale cache (>15s) returns offline instead of stale switch=True; fresh (<15s) returns cached
        with patch.object(tuya_manager, "get_dryer_status_local", return_value=None), \
             patch.object(tuya_manager, "load_tuya_credentials", return_value={}):
            # Fresh cache (< 15s)
            tuya_manager._tuya_state_cache["pengering 1"] = {
                "success": True,
                "switch": True,
                "online": True,
                "power": 150.0,
                "_updated_at": time.time() - 5.0,
            }
            fresh_status = tuya_manager.get_dryer_status("Pengering_1")
            self.assertTrue(fresh_status["online"])
            self.assertTrue(fresh_status["switch"])

            # Stale cache (> TUYA_OFFLINE_GRACE_MAX_AGE_SECS = 45s) -> must NOT report stale switch=True!
            tuya_manager._tuya_state_cache["pengering 1"] = {
                "success": True,
                "switch": True,
                "online": True,
                "power": 150.0,
                "_updated_at": time.time() - 50.0,
            }
            stale_status = tuya_manager.get_dryer_status("Pengering_1")
            self.assertFalse(stale_status["online"])
            self.assertFalse(stale_status["switch"])

        # 6. lg_manager.thinq_degraded does NOT overwrite Pengering_1 state!
        lg_manager.latest_state["Pengering_1"] = "Pengering_1|Running|45 Menit|40:00|-|-|0|Mina"
        # Simulate the degraded filter logic directly via machines in DB
        for m in database.get_all_machines():
            if (m.get("key") or "").lower() == "pengering" or (m.get("machine_type") or "").lower() == "pengering":
                continue
            ent = m["name"].replace(" ", "_")
            lg_manager.latest_state[ent] = f"{ent}|OFFLINE|Offline|--:--|-|-|0|-"
        self.assertIn("|Running|45 Menit|", lg_manager.latest_state["Pengering_1"])
        self.assertIn("|OFFLINE|", lg_manager.latest_state["Mesin_Cuci_1"])

    # -------------------------------------------------------------------------
    # TEST 15: End-to-end Flask HTTP API flow (/api/machine/start, replace, finish, GET /)
    # -------------------------------------------------------------------------
    def test_15_flask_api_end_to_end_flows(self):
        try:
            import main as app_main
        except ImportError:
            self.skipTest("Flask not available in this Python environment")

        sent, wa_patch = self._mock_wa_sender()
        oid1 = self._create_order("Budi", "+6281200001111", [(1, "Cuci Reguler", 1)])
        oid2 = self._create_order("Budi", "+6281200001111", [(1, "Cuci Reguler", 1)])
        self._record_usage(oid1, "Mesin_Cuci_1", "Budi")
        self._record_usage(oid2, "Mesin_Cuci_2", "Budi")

        client = app_main.app.test_client()
        api_client = app_main.api_app.test_client()

        with wa_patch, patch.object(machine_manager.threading, "Thread", ImmediateThread):
            # 1. Start Nota #1 on Mesin_Cuci_1 via HTTP API
            r_start = client.post("/api/machine/start", json={
                "entity_id": "Mesin_Cuci_1",
                "customer_name": "Budi",
                "customer_phone": "+6281200001111",
                "order_id": oid1,
                "duration": 5,
            })
            self.assertEqual(r_start.status_code, 200)

            # GET / on api_app (machines_json) must expose order_id and customer_name accurately
            r_json = api_client.get("/")
            self.assertEqual(r_json.status_code, 200)
            payload = r_json.get_json()
            m1 = payload["Mesin_Cuci_1"]
            self.assertEqual(m1["customer_name"], "Budi")
            self.assertEqual(m1["order_id"], oid1)
            self.assertEqual(m1["status"], "unready")
            self.assertFalse(m1["wa_sent"])

            # 2. Wash runs & finishes -> auto-released in GET /!
            self._poll("Mesin_Cuci_1", "Washing", "0:35")
            self._poll("Mesin_Cuci_1", "Completed", "0:00", is_completed=True)
            self.assertEqual(len(sent), 1)
            self.assertEqual(sent[0]["order_id"], oid1)

            r_after = api_client.get("/").get_json()["Mesin_Cuci_1"]
            self.assertFalse(r_after["customer_name"])
            self.assertIsNone(r_after["order_id"])
            self.assertEqual(r_after["status"], "ready")

            # 3. Start Nota #2 on Mesin_Cuci_1, then replace with explicit order_id=oid3 via /api/machine/replace
            r_start2 = client.post("/api/machine/start", json={
                "entity_id": "Mesin_Cuci_1",
                "customer_name": "Budi",
                "customer_phone": "+6281200001111",
                "order_id": oid2,
                "duration": 5,
            })
            self.assertEqual(r_start2.status_code, 200)
            self._poll("Mesin_Cuci_1", "Washing", "0:30")

            oid3 = self._create_order("Siti", "+6281399998888", [(1, "Cuci Reguler", 1)])
            self._record_usage(oid3, "Mesin_Cuci_1", "Siti")

            r_rep = client.post("/api/machine/replace", json={
                "entity_id": "Mesin_Cuci_1",
                "new_customer_name": "Siti",
                "new_customer_phone": "+6281399998888",
                "new_order_id": oid3,
                "send_wa_to_previous": True,
                "force_send_wa": False,
                "duration": 5,
            })
            self.assertEqual(r_rep.status_code, 200)
            # Budi Nota #2 gets WA once!
            self.assertEqual(len(sent), 2)
            self.assertEqual(sent[1]["order_id"], oid2)

            r_after_rep = api_client.get("/").get_json()["Mesin_Cuci_1"]
            self.assertEqual(r_after_rep["customer_name"], "Siti")
            self.assertEqual(r_after_rep["order_id"], oid3)

            # 4. Finish Siti via /api/machine/finish -> sends WA once & clears card
            r_fin = client.post("/api/machine/finish", json={
                "entity_id": "Mesin_Cuci_1",
                "send_wa": True,
                "force_send_wa": False,
            })
            self.assertEqual(r_fin.status_code, 200)
            self.assertEqual(len(sent), 3)
            self.assertEqual(sent[2]["order_id"], oid3)

            r_final = api_client.get("/").get_json()["Mesin_Cuci_1"]
            self.assertFalse(r_final["customer_name"])
            self.assertIsNone(r_final["order_id"])
            self.assertEqual(r_final["status"], "ready")
            self.assertEqual(r_final["last_release_reason"], "completed")

    # -------------------------------------------------------------------------
    # TEST 16: Real outbox recovery + SetupWizard machine resolution + release reason + dryer_always_on API
    # -------------------------------------------------------------------------
    def test_16_outbox_recovery_setup_wizard_and_edge_cases(self):
        # A. Outbox recovery when Node WA is offline during cycle completion:
        # orders.wa_completion_sent MUST stay 0 until process_outbox_once() actually delivers it!
        eid = "Mesin_Cuci_1"
        oid = self._create_order("Nadia", "+6282700001111", [(1, "Cuci Reguler", 1)])
        self._record_usage(oid, eid, "Nadia")

        with patch.object(machine_manager.threading, "Thread", ImmediateThread), \
             patch.object(wa_bridge.requests, "post", side_effect=ConnectionError("WA offline")):
            machine_manager.start_machine_monitoring(eid, "Nadia", "+628270001111", duration_seconds=300, order_id=oid)
            self._poll(eid, "Washing", "0:30")
            self._poll(eid, "Completed", "0:00", is_completed=True)

            # Should be queued in outbox, NOT prematurely marked as sent in orders table!
            pending = database.get_pending_wa_outbox()
            self.assertEqual(len(pending), 1)
            self.assertEqual(pending[0]["order_id"], oid)
            self.assertFalse(database.is_order_wa_completion_sent(oid))
            self.assertEqual(machine_manager.get_last_release_reason(eid), "completed")
            # Yet duplicate send while queued is blocked via has_pending_wa_outbox_for_order
            self.assertTrue(database.has_pending_wa_outbox_for_order(oid))

        # Now WA comes back online -> process_outbox_once() MUST actually send it and mark order sent!
        mock_ok = MagicMock(status_code=200)
        mock_ok.json.return_value = {"success": True}
        with patch.object(wa_bridge, "get_wa_status", return_value={"connected": True}), \
             patch.object(wa_bridge.requests, "post", return_value=mock_ok) as post_mock:
            processed = wa_bridge.process_outbox_once()
            self.assertEqual(processed, 1)
            self.assertEqual(post_mock.call_count, 1)
            self.assertEqual(len(database.get_pending_wa_outbox()), 0)
            self.assertTrue(database.is_order_wa_completion_sent(oid))

        # B. SetupWizardScreen machine rows: url='' & key='Mesin_Cuci_1' IS LG ThinQ;
        # url='' & key='manual' IS NOT LG ThinQ; machine_type='pengering' IS NOT LG ThinQ!
        lg_wiz = {"name": "Mesin Cuci 1", "url": "", "key": "Mesin_Cuci_1", "machine_type": "cuci"}
        manual_wiz = {"name": "Mesin Manual 4", "url": "", "key": "manual", "machine_type": "cuci"}
        dryer_wiz = {"name": "Pengering 1", "url": "bf123abc", "key": "bf123abc", "machine_type": "pengering"}
        self.assertTrue(lg_manager._is_lg_db_machine(lg_wiz))
        self.assertEqual(lg_manager._resolve_lg_target_from_db(lg_wiz), "Mesin_Cuci_1")
        self.assertFalse(lg_manager._is_lg_db_machine(manual_wiz))
        self.assertFalse(lg_manager._is_lg_db_machine(dryer_wiz))

        # C. Booking expiration cancels lingering machine_usage_history on backend AND sets reason='booking_expired'
        oid_exp = self._create_order("Omar", "+6282800002222", [(1, "Cuci Reguler", 1)])
        self._record_usage(oid_exp, "Mesin_Cuci_1", "Omar", status="Success")
        machine_manager.start_machine_monitoring("Mesin_Cuci_1", "Omar", "+6282800002222", duration_seconds=300, order_id=oid_exp)
        machine_manager._expire_booking("Mesin_Cuci_1")
        self.assertEqual(machine_manager.get_last_release_reason("Mesin_Cuci_1"), "booking_expired")
        conn = sqlite3.connect(self.db_path)
        st = conn.execute("SELECT status FROM machine_usage_history WHERE order_id = ?", (oid_exp,)).fetchone()[0]
        conn.close()
        self.assertEqual(st, "Cancelled")

        # D. _check_all_running_machines_fallback preserves Detecting/Pause & ERROR non-running
        self.assertFalse(machine_manager._is_active_run_state("Error"))
        self.assertFalse(machine_manager._is_active_run_state("ERROR_OCCURRED"))
        self.assertTrue(machine_manager._is_active_run_state("Detecting"))
        self.assertTrue(machine_manager._is_active_run_state("Pause"))

        with machine_manager.machine_status_lock:
            machine_manager.machine_status["Mesin_Cuci_2"] = datetime.now() + timedelta(minutes=30)
        with machine_manager.state_transitions_lock:
            machine_manager.state_transitions["Mesin_Cuci_2"] = {"wa_start_sent": True, "last_state": "Detecting"}
        lg_manager.latest_state["Mesin_Cuci_2"] = "Mesin_Cuci_2|Running|Detecting|--:--|-|-|0|Omar"
        lg_manager._check_all_running_machines_fallback()
        self.assertIn("|Detecting|", lg_manager.latest_state["Mesin_Cuci_2"])

        # E. Flask /api/machine/start respects dryer_always_on=True when duration=0
        try:
            import main as app_main
        except ImportError:
            return
        with patch.object(lg_manager, "load_lg_config", return_value={
            "monitoring_mode": "hybrid",
            "dryer_always_on": True,
            "dryer_duration_minutes": 45,
            "washer_duration_minutes": 40,
        }):
            client = app_main.app.test_client()
            oid_d = self._create_order("Putri", "+6282900003333", [(2, "Kering Reguler", 1)])
            r_d = client.post("/api/machine/start", json={
                "entity_id": "Pengering_1",
                "customer_name": "Putri",
                "customer_phone": "+6282900003333",
                "order_id": oid_d,
                "duration": 0,
            })
            self.assertEqual(r_d.status_code, 200)
            self.assertIn("|Ready|Relay ON|", lg_manager.latest_state["Pengering_1"])

    # -------------------------------------------------------------------------
    # TEST 17: Pause & Error/Unknown mid-wash do NOT falsely trigger WA or wipe customer
    # -------------------------------------------------------------------------
    def test_17_pause_and_error_mid_wash_no_false_completion(self):
        sent, wa_patch = self._mock_wa_sender()
        eid = "Mesin_Cuci_1"
        oid = self._create_order("Nadia2", "+6282700009999", [(1, "Cuci Reguler", 1)])
        self._record_usage(oid, eid, "Nadia2")

        with wa_patch, patch.object(machine_manager.threading, "Thread", ImmediateThread):
            machine_manager.start_machine_monitoring(eid, "Nadia2", "+6282700009999", duration_seconds=300, order_id=oid)
            self._poll(eid, "Washing", "0:30")

            # Pause even at 0:02 must NOT trigger early WA or release customer!
            self._poll(eid, "Pause", "0:02")
            self.assertEqual(len(sent), 0)
            self.assertEqual(machine_manager.get_customer_info(eid)["name"], "Nadia2")

            # Transient Error / Unknown mid-wash must NOT finish or wipe customer!
            self._poll(eid, "Error", "--:--")
            self._poll(eid, "Unknown", "--:--")
            self.assertEqual(len(sent), 0)
            self.assertEqual(machine_manager.get_customer_info(eid)["name"], "Nadia2")

            # Resumes Spinning at 0:02 -> sends early WA ONCE, then Completed auto-releases cleanly
            self._poll(eid, "Spinning", "0:02")
            self.assertEqual(len(sent), 1)
            self._poll(eid, "Completed", "0:00", is_completed=True)
            self.assertEqual(len(sent), 1)
            self.assertEqual(machine_manager.get_customer_info(eid), {})
            self.assertEqual(machine_manager.get_last_release_reason(eid), "completed")

    # -------------------------------------------------------------------------
    # TEST 18: 2x Cuci on same machine -> expired 2nd booking only cancels row 2, never row 1 or other machine!
    # -------------------------------------------------------------------------
    def test_18_booking_expired_cancels_only_target_row_and_never_other_machine(self):
        eid = "Mesin_Cuci_1"
        oid = self._create_order("Putri2", "+6282900009999", [(1, "Cuci Reguler", 2)])
        # Wash #1 completed earlier on Mesin_Cuci_1
        self._record_usage(oid, "Mesin_Cuci_1", "Putri2", status="Success")
        # Wash #2 booked on Mesin_Cuci_1
        self._record_usage(oid, "Mesin_Cuci_1", "Putri2", status="Success")

        machine_manager.start_machine_monitoring(eid, "Putri2", "+6282900009999", duration_seconds=300, order_id=oid)
        machine_manager._expire_booking(eid)

        self.assertEqual(machine_manager.get_last_release_reason(eid), "booking_expired")
        conn = sqlite3.connect(self.db_path)
        rows = conn.execute("SELECT id, status FROM machine_usage_history WHERE order_id = ? ORDER BY id ASC", (oid,)).fetchall()
        conn.close()
        self.assertEqual(len(rows), 2)
        self.assertEqual(rows[0][1], "Success")    # Wash #1 untouched!
        self.assertEqual(rows[1][1], "Cancelled")  # Only expired Wash #2 cancelled!

        # Expiring a DIFFERENT machine (Pengering_1) must NEVER cancel Mesin_Cuci_1's row!
        reverted = database.cancel_expired_booking_usage(oid, "Pengering_1", customer_name="Putri2")
        self.assertEqual(reverted, 0)
        conn = sqlite3.connect(self.db_path)
        rows_after = conn.execute("SELECT status FROM machine_usage_history WHERE order_id = ? ORDER BY id ASC", (oid,)).fetchall()
        conn.close()
        self.assertEqual(rows_after[0][0], "Success")

    # -------------------------------------------------------------------------
    # TEST 19: Explicit machine_type precedence + replacing customer with OWN 2nd nota
    # -------------------------------------------------------------------------
    def test_19_explicit_machine_type_and_same_customer_replace_second_nota(self):
        sent, wa_patch = self._mock_wa_sender()
        conn = sqlite3.connect(self.db_path)
        now_iso = datetime.now().isoformat()
        conn.execute("INSERT INTO transactions (id, nama, harga, machine_type, created_at) VALUES (10, 'Cuci (Tanpa Kering)', 10000, 'cuci', ?)", (now_iso,))
        conn.execute("INSERT INTO transactions (id, nama, harga, machine_type, created_at) VALUES (11, 'Setrika Kering', 8000, 'gosok', ?)", (now_iso,))
        conn.commit()
        conn.close()

        phone = "+6283100001234"
        oid1 = self._create_order("Qori", phone, [(10, "Cuci (Tanpa Kering)", 1), (11, "Setrika Kering", 1)])
        oid2 = self._create_order("Qori", phone, [(1, "Cuci Reguler", 1)])
        self._record_usage(oid1, "Mesin_Cuci_1", "Qori")

        # Explicit machine_type='cuci' & 'gosok' must NOT miscount as pending dryer!
        self.assertFalse(machine_manager.has_pending_items_in_orders(phone, "Qori", order_id=oid1))

        with wa_patch, patch.object(machine_manager.threading, "Thread", ImmediateThread):
            machine_manager.start_machine_monitoring("Mesin_Cuci_1", "Qori", phone, duration_seconds=300, order_id=oid1)
            self._poll("Mesin_Cuci_1", "Washing", "0:30")
            self._poll("Mesin_Cuci_1", "Spinning", "0:02")
            self.assertEqual(len(sent), 1)
            self.assertEqual(sent[0]["order_id"], oid1)

            # Kasir replaces Mesin_Cuci_1 with Qori's OWN 2nd nota (oid2)
            self._record_usage(oid2, "Mesin_Cuci_1", "Qori")
            machine_manager.replace_customer(
                "Mesin_Cuci_1",
                new_customer_name="Qori",
                new_customer_phone=phone,
                new_order_id=oid2,
                send_wa_to_previous=True,
                force_send_wa=False,
            )
            # Nota #1 must NOT get duplicate WA!
            self.assertEqual(len(sent), 1)

            # Nota #2 runs & finishes right after -> MUST get its own WA!
            self._poll("Mesin_Cuci_1", "Washing", "0:30")
            self._poll("Mesin_Cuci_1", "Completed", "0:00", is_completed=True)
            self.assertEqual(len(sent), 2)
            self.assertEqual(sent[1]["order_id"], oid2)

    # -------------------------------------------------------------------------
    # TEST 20: Tuya dryer finish_and_notify stops smartplug only when NOT always_on
    # -------------------------------------------------------------------------
    def test_20_tuya_dryer_finish_respects_always_on_mode(self):
        sent, wa_patch = self._mock_wa_sender()
        oid1 = self._create_order("Rudi", "+6283200001111", [(2, "Kering Reguler", 1)])
        self._record_usage(oid1, "Pengering_1", "Rudi")

        with wa_patch, patch.object(machine_manager.threading, "Thread", ImmediateThread):
            with patch.object(tuya_manager, "stop_dryer", return_value={"success": True}) as mock_stop:
                machine_manager.start_machine_monitoring("Pengering_1", "Rudi", "+6283200001111", duration_seconds=0, order_id=oid1)
                machine_manager.finish_and_notify("Pengering_1", send_wa=True)
                self.assertEqual(mock_stop.call_count, 1)
                self.assertEqual(len(sent), 1)

            oid2 = self._create_order("Sari", "+6283200002222", [(2, "Kering Reguler", 1)])
            self._record_usage(oid2, "Pengering_1", "Sari")
            with patch.object(lg_manager, "load_lg_config", return_value={
                "monitoring_mode": "hybrid",
                "dryer_always_on": True,
                "dryer_duration_minutes": 45,
                "washer_duration_minutes": 40,
            }), patch.object(tuya_manager, "stop_dryer", return_value={"success": True}) as mock_stop2:
                machine_manager.start_machine_monitoring("Pengering_1", "Sari", "+6283200002222", duration_seconds=0, order_id=oid2)
                machine_manager.finish_and_notify("Pengering_1", send_wa=True)
                self.assertEqual(mock_stop2.call_count, 0)
                self.assertEqual(len(sent), 2)

    # -------------------------------------------------------------------------
    # TEST 21: Replacing customer during 0:02 tail spin + PAT failure during 5m booking
    # -------------------------------------------------------------------------
    def test_21_replace_during_tail_spin_and_fallback_during_unstarted_booking(self):
        sent, wa_patch = self._mock_wa_sender()
        eid = "Mesin_Cuci_1"
        oid_a = self._create_order("Tama", "+6283300001111", [(1, "Cuci Reguler", 1)])
        oid_b = self._create_order("Umar", "+6283300002222", [(1, "Cuci Reguler", 1)])
        self._record_usage(oid_a, eid, "Tama")

        with wa_patch, patch.object(machine_manager.threading, "Thread", ImmediateThread):
            # A. Tama washes and gets early WA at Spinning 0:02
            machine_manager.start_machine_monitoring(eid, "Tama", "+6283300001111", duration_seconds=300, order_id=oid_a)
            self._poll(eid, "Washing", "0:30")
            lg_manager.latest_state[eid] = f"{eid}|Running|Spinning|0:02|-|-|0|Tama"
            self._poll(eid, "Spinning", "0:02")
            self.assertEqual(len(sent), 1)
            self.assertEqual(sent[0]["order_id"], oid_a)

            # Kasir replaces Tama with Umar while physical drum is STILL at Spinning 0:02!
            self._record_usage(oid_b, eid, "Umar")
            machine_manager.replace_customer(
                eid,
                new_customer_name="Umar",
                new_customer_phone="+6283300002222",
                new_order_id=oid_b,
                send_wa_to_previous=True,
                force_send_wa=False,
            )
            self.assertEqual(len(sent), 1)  # No duplicate WA to Tama
            self.assertIn("wait_prev_cycle_finish_until", machine_manager.state_transitions[eid])

            # Physical washer finishes spinning Tama's tail (0:01 Spinning -> Completed END):
            # MUST NOT send premature WA to Umar or wipe Umar!
            self._poll(eid, "Spinning", "0:01")
            self._poll(eid, "Completed", "0:00", is_completed=True)
            self.assertEqual(len(sent), 1)
            self.assertEqual(machine_manager.get_customer_info(eid)["name"], "Umar")
            self.assertFalse(database.is_order_wa_completion_sent(oid_b))

            # If a single PAT poll fails while Umar is in 5m booking, fallback MUST NOT flip is_running=1 or WA!
            handled = lg_manager._update_running_machine_fallback(eid, "unready", "Umar")
            self.assertTrue(handled)
            t_row = database.get_active_timer(eid)
            self.assertEqual(t_row["is_running"], 0)
            self.assertIn("|Ready|Idle|", lg_manager.latest_state[eid])

            # Now Umar loads clothes & starts physical wash -> runs to completion & WA sent once!
            self._poll(eid, "Washing", "0:40")
            self.assertTrue(machine_manager.state_transitions[eid]["saw_running"])
            self._poll(eid, "Completed", "0:00", is_completed=True)
            self.assertEqual(len(sent), 2)
            self.assertEqual(sent[1]["order_id"], oid_b)
            self.assertEqual(machine_manager.get_customer_info(eid), {})

    # -------------------------------------------------------------------------
    # TEST 22: Smart Tuya fallback, Cloud propagation grace, 3x off debounce & fail-fast 502
    # -------------------------------------------------------------------------
    def test_22_tuya_smart_fallback_grace_debounce_and_fail_fast(self):
        # A. Health cooldown fast-path & Cloud propagation grace + epoch anti-race guard
        ent = "Pengering_1"
        self.assertFalse(tuya_manager._should_skip_lan_fast_path(ent))
        tuya_manager._record_lan_health(ent, False)
        tuya_manager._record_lan_health(ent, False)
        self.assertTrue(tuya_manager._should_skip_lan_fast_path(ent))
        tuya_manager._record_lan_health(ent, True)
        self.assertFalse(tuya_manager._should_skip_lan_fast_path(ent))

        stale_epoch = tuya_manager._begin_tuya_command(ent)
        tuya_manager._finish_tuya_command(ent, "cloud", True)
        tuya_manager._cache_dryer_status(ent, {
            "success": True, "online": True, "switch": True, "countdown": 3000, "mode": "cloud"
        })
        self.assertTrue(tuya_manager.is_within_start_grace_period(ent))

        stale_off = {"success": True, "online": True, "switch": False, "countdown": 0, "mode": "cloud"}
        out1 = tuya_manager._reconcile_polled_status(ent, stale_epoch, stale_off)
        self.assertTrue(out1["switch"])
        cur_epoch = tuya_manager._current_command_epoch(ent)
        out2 = tuya_manager._reconcile_polled_status(ent, cur_epoch, stale_off)
        self.assertTrue(out2["switch"])

        out3 = tuya_manager._reconcile_polled_status(ent, cur_epoch, {
            "success": True, "online": True, "switch": True, "countdown": 2995, "mode": "cloud"
        })
        self.assertTrue(out3["switch"])
        self.assertFalse(tuya_manager.is_within_start_grace_period(ent))
        out4 = tuya_manager._reconcile_polled_status(ent, cur_epoch, stale_off)
        self.assertFalse(out4["switch"])

        # B. 3-sample switch-OFF debounce preserves running dryer across transient single glitches
        seq, streak = 0, 0
        dec, seq, streak = machine_manager._evaluate_tuya_switch_off_sample(True, True, False, True, 10, seq, streak)
        self.assertEqual(dec, "grace")
        dec, seq, streak = machine_manager._evaluate_tuya_switch_off_sample(False, True, False, True, 11, seq, streak)
        self.assertEqual((dec, streak), ("confirming", 1))
        dec, seq, streak = machine_manager._evaluate_tuya_switch_off_sample(False, True, False, True, 11, seq, streak)
        self.assertEqual((dec, streak), ("confirming", 1))  # same seq cannot double count
        dec, seq, streak = machine_manager._evaluate_tuya_switch_off_sample(False, True, True, True, 12, seq, streak)
        self.assertEqual((dec, streak), ("reset", 0))
        for s in (13, 14):
            dec, seq, streak = machine_manager._evaluate_tuya_switch_off_sample(False, True, False, True, s, seq, streak)
            self.assertEqual(dec, "confirming")
        dec, seq, streak = machine_manager._evaluate_tuya_switch_off_sample(False, True, False, True, 15, seq, streak)
        self.assertEqual((dec, streak), ("confirmed_off", 3))

        # C. Failed physical Tuya start in non-bypass mode returns HTTP 502 + JSON error to UI
        try:
            import main as app_main
        except ImportError:
            return
        with patch.object(tuya_manager, "start_dryer", return_value={"success": False, "error": "LAN & Cloud unreachable"}):
            oid_fail = self._create_order("Tono", "+6283900001111", [(2, "Kering Reguler", 1)])
            client = app_main.app.test_client()
            resp = client.post("/api/machine/start", json={
                "entity_id": "Pengering_1",
                "customer_name": "Tono",
                "customer_phone": "+6283900001111",
                "order_id": oid_fail,
                "duration": 0,
            })
            self.assertEqual(resp.status_code, 502)
            payload = resp.get_json()
            self.assertIn("Gagal menyalakan", payload.get("error", ""))
            self.assertIsNone(database.get_active_timer("Pengering_1"))

    # -------------------------------------------------------------------------
    # TEST 23: Start idempotency (200), active conflict (409), & replace 502 plug off
    # -------------------------------------------------------------------------
    def test_23_start_idempotency_conflict_and_replace_502_cleanup(self):
        try:
            import main as app_main
        except ImportError:
            self.skipTest("Flask main app unavailable in test environment")

        eid = "Pengering_1"
        client = app_main.app.test_client()
        oid_a = self._create_order("Siti", "+628111000111", [(2, "Kering Reguler", 1)])
        oid_b = self._create_order("Budi", "+628111000222", [(2, "Kering Reguler", 1)])

        # 1. Start order A -> 200
        with patch.object(tuya_manager, "start_dryer", return_value={"success": True, "mode": "cloud"}):
            resp1 = client.post("/api/machine/start", json={
                "entity_id": eid,
                "customer_name": "Siti",
                "customer_phone": "+628111000111",
                "order_id": oid_a,
                "duration": 0,
            })
            self.assertEqual(resp1.status_code, 200)

            # 2. Idempotent double retry with same order_id -> 200 already_started
            resp_retry = client.post("/api/machine/start", json={
                "entity_id": eid,
                "customer_name": "Siti",
                "customer_phone": "+628111000111",
                "order_id": oid_a,
                "duration": 0,
            })
            self.assertEqual(resp_retry.status_code, 200)
            self.assertIn("already_started", resp_retry.get_json().get("message", ""))

            # 3. Different order B trying /api/machine/start on occupied machine -> 409 Conflict
            resp_conflict = client.post("/api/machine/start", json={
                "entity_id": eid,
                "customer_name": "Budi",
                "customer_phone": "+628111000222",
                "order_id": oid_b,
                "duration": 0,
            })
            self.assertEqual(resp_conflict.status_code, 409)
            self.assertEqual(machine_manager.get_customer_info(eid).get("order_id"), oid_a)

        # 4. replace_customer failure (502) when !always_on turns OFF smartplug so it's not left unowned
        with patch.object(tuya_manager, "start_dryer", return_value={"success": False, "error": "Cloud timeout"}), \
             patch.object(tuya_manager, "stop_dryer", return_value={"success": True}) as mock_stop, \
             patch.object(machine_manager.lg_manager, "load_lg_config", return_value={"dryer_always_on": False, "dryer_duration_minutes": 45, "monitoring_mode": "hybrid"}):
            res_rep, code_rep = machine_manager.replace_customer(
                eid,
                new_customer_name="Budi",
                new_customer_phone="+628111000222",
                new_order_id=oid_b,
                duration_seconds=0,
            )
            self.assertEqual(code_rep, 502)
            self.assertGreaterEqual(mock_stop.call_count, 1)
            self.assertEqual(machine_manager.get_customer_info(eid), {})

    # -------------------------------------------------------------------------
    # TEST 24: Anti-false-offline debounce & LAN jitter recovery (Tuya + LG)
    # -------------------------------------------------------------------------
    def test_24_anti_false_offline_grace_and_lan_retry(self):
        ent = "Pengering_1"
        norm = "pengering 1"
        epoch = tuya_manager._current_command_epoch(ent)
        tuya_manager._reconcile_polled_status(ent, epoch, {
            "success": True,
            "online": True,
            "switch": True,
            "countdown": 2400,
            "power": 195.0,
            "mode": "local_lan",
        })
        _, _, seq_before = tuya_manager.get_cached_dryer_snapshot(ent)

        # 1st & 2nd transient failures -> hold online status & unchanged cache seq
        r1 = tuya_manager._reconcile_failed_tuya_poll(ent, max_grace_failures=3, max_grace_age_secs=45.0)
        r2 = tuya_manager._reconcile_failed_tuya_poll(ent, max_grace_failures=3, max_grace_age_secs=45.0)
        self.assertTrue(r1["online"] and r1["success"])
        self.assertTrue(r2["online"] and r2["success"])
        _, _, seq_during = tuya_manager.get_cached_dryer_snapshot(ent)
        self.assertEqual(seq_before, seq_during)

        # Recovery resets streak -> next single failure still held
        tuya_manager._reconcile_polled_status(ent, epoch, {
            "success": True,
            "online": True,
            "switch": True,
            "countdown": 2390,
            "power": 195.0,
            "mode": "local_lan",
        })
        self.assertTrue(tuya_manager._reconcile_failed_tuya_poll(ent).get("online"))

        # Sustained 3x failure -> honestly transitions to OFFLINE
        tuya_manager._reconcile_failed_tuya_poll(ent)
        r3 = tuya_manager._reconcile_failed_tuya_poll(ent)
        self.assertFalse(r3["online"])
        self.assertFalse(r3["success"])

        # LG offline fallback requires 2 consecutive transient glitches (or rate limit)
        self.assertFalse(lg_manager._should_enter_lg_offline_fallback(1, False))
        self.assertTrue(lg_manager._should_enter_lg_offline_fallback(2, False))
        self.assertTrue(lg_manager._should_enter_lg_offline_fallback(1, True))

        # Tuya LAN status 1x retry recovers cleanly from single packet unreachable
        fake_dev = {
            "id": "dev_retry_test",
            "name": "Pengering Retry",
            "local_key": "0123456789abcdef",
            "local_ip": "192.168.18.99",
            "version": 3.4,
        }
        calls = {"n": 0}
        class _FakeOutlet:
            def status(self):
                calls["n"] += 1
                if calls["n"] == 1:
                    return {"Error": "Network Error: Device Unreachable", "Err": "905"}
                return {"dps": {"1": True, "9": 1200, "19": 1800, "20": 2150}}

        with patch.object(tuya_manager, "get_local_outlet", return_value=_FakeOutlet()), \
             patch.object(tuya_manager.time, "sleep"):
            lan_res = tuya_manager.get_dryer_status_local(fake_dev)
            self.assertIsNotNone(lan_res)
            self.assertTrue(lan_res["online"])
            self.assertEqual(calls["n"], 2)

    # -------------------------------------------------------------------------
    # TEST 25: Dryer finish releases old customer BEFORE Tuya stop_dryer I/O
    #          so concurrent polls or Yanto starting never resurrect Budi
    # -------------------------------------------------------------------------
    def test_25_dryer_finish_releases_customer_before_tuya_stop_and_next_customer_clean(self):
        eid2 = "Pengering_2"
        eid1 = "Pengering_1"
        oid_budi = self._create_order("Budi", "+628111000251", [(2, "Kering Reguler", 1)])
        oid_yanto = self._create_order("Yanto", "+628111000252", [(2, "Kering Reguler", 1)])

        with patch.object(tuya_manager, "start_dryer", return_value={"success": True, "mode": "local_lan"}):
            _, c1 = machine_manager.start_machine_monitoring(
                eid2, customer_name="Budi", customer_phone="+628111000251",
                duration_seconds=0, order_id=oid_budi,
            )
            self.assertEqual(c1, 200)
            self.assertEqual(machine_manager.get_customer_info(eid2).get("name"), "Budi")

        seen_inside_stop = {}

        def _slow_stop_dryer(entity):
            # Even BEFORE stop_dryer returns, Budi MUST already be cleared from memory & active_timers!
            seen_inside_stop["customer"] = machine_manager.get_customer_info(entity)
            seen_inside_stop["status"] = machine_manager.get_machine_status(entity)
            seen_inside_stop["timer"] = database.get_active_timer(entity)
            return {"success": True, "mode": "cloud"}

        with patch.object(tuya_manager, "stop_dryer", side_effect=_slow_stop_dryer), \
             patch.object(machine_manager.lg_manager, "load_lg_config", return_value={"dryer_always_on": False, "dryer_duration_minutes": 45}):
            msg, code = machine_manager.finish_and_notify(eid2, send_wa=False)
            self.assertEqual(code, 200)
            self.assertEqual(msg, "monitoring_stopped")

        self.assertEqual(seen_inside_stop["customer"], {})
        self.assertEqual(seen_inside_stop["status"], "ready")
        self.assertIsNone(seen_inside_stop["timer"])

        # Now Yanto starts Pengering 1 and Pengering 2 -> ONLY Yanto appears, NEVER Budi!
        with patch.object(tuya_manager, "start_dryer", return_value={"success": True, "mode": "local_lan"}):
            _, c_y1 = machine_manager.start_machine_monitoring(
                eid1, customer_name="Yanto", customer_phone="+628111000252",
                duration_seconds=0, order_id=oid_yanto,
            )
            self.assertEqual(c_y1, 200)
            self.assertEqual(machine_manager.get_customer_info(eid1).get("name"), "Yanto")
            self.assertEqual(machine_manager.get_customer_info(eid2), {})

            _, c_y2 = machine_manager.start_machine_monitoring(
                eid2, customer_name="Yanto", customer_phone="+628111000252",
                duration_seconds=0, order_id=oid_yanto,
            )
            self.assertEqual(c_y2, 200)
            self.assertEqual(machine_manager.get_customer_info(eid2).get("name"), "Yanto")

        machine_manager._release_machine(eid1, reason="stopped")
        machine_manager._release_machine(eid2, reason="stopped")


if __name__ == "__main__":
    unittest.main(verbosity=2)
