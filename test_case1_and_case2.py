import os
import sys
import unittest
from datetime import datetime, timedelta

# Ensure root directory in path
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import database
import machine_manager
import lg_manager

class TestCase1AndCase2(unittest.TestCase):
    def setUp(self):
        database.init_db()

    def test_case_2_booking_expiration_clean_release(self):
        """Case 2: Customer Fulan books machine from app, but hardware washer remains idle (never turned on).
        When booking expires (5 minutes), machine must be cleanly auto-released."""
        entity_id = "Mesin_Cuci_99"

        # 1. Start monitoring/booking for Fulan
        res, code = machine_manager.start_machine_monitoring(
            entity_id,
            customer_name="Fulan",
            customer_phone="08123456789",
            source="customer",
            duration_seconds=300,
            order_id=888
        )
        self.assertEqual(code, 200)

        # Check in-memory & DB state during booking
        info = machine_manager.get_customer_info(entity_id)
        self.assertEqual(info.get("name"), "Fulan")
        self.assertEqual(info.get("phone"), "08123456789")
        db_timer = database.get_active_timer(entity_id)
        self.assertIsNotNone(db_timer)
        self.assertEqual(db_timer.get("customer_name"), "Fulan")

        # 2. Simulate 5 minutes expiring without physical machine starting
        machine_manager._expire_booking(entity_id)

        # 3. Verify clean auto-release
        # Customer info must be empty (Fulan cleared)
        info_after = machine_manager.get_customer_info(entity_id)
        self.assertEqual(info_after, {})

        # Database active timer must be removed
        db_timer_after = database.get_active_timer(entity_id)
        self.assertIsNone(db_timer_after)

        # State transitions must be cleared
        with machine_manager.state_transitions_lock:
            self.assertNotIn(entity_id, machine_manager.state_transitions)

        # Broadcast state must be clean Ready/Idle with '-'
        latest = lg_manager.latest_state.get(entity_id, "")
        self.assertIn("Ready|Idle|--:--|-|-|0|-", latest)
        print("\n[TEST PASS] Case 2: Booking expired -> Auto-released cleanly with customer removed.")

    def test_case_1_hardware_start_after_completion_auto_releases_previous_customer(self):
        """Case 1: Fulan's wash completes physically, but cashier didn't clear it in POS.
        Then someone turns on the physical machine directly from hardware.
        Must NOT hijack Fulan's name, must auto-release Fulan and track as unassigned."""
        entity_id = "Mesin_Cuci_98"

        # 1. Machine was booked and run for Fulan
        machine_manager.start_machine_monitoring(
            entity_id,
            customer_name="Fulan",
            customer_phone="08123456789",
            source="customer",
            duration_seconds=300,
            order_id=777
        )

        # 2. Physical washer starts running
        machine_manager.on_thinq_state_change(entity_id, "Washing", "38:00", False)
        info = machine_manager.get_customer_info(entity_id)
        self.assertEqual(info.get("name"), "Fulan")

        # 3. Washer completes physically
        machine_manager.on_thinq_state_change(entity_id, "Completed", "0:00", True)

        with machine_manager.state_transitions_lock:
            tracker = machine_manager.state_transitions.get(entity_id, {})
            self.assertTrue(tracker.get("cycle_completed"))
            self.assertEqual(tracker.get("last_state"), "Completed")

        # 4. Cashier did NOT click Selesaikan. Physical washer is started again from HARDWARE.
        # This is a new physical cycle started by someone else.
        machine_manager.on_thinq_state_change(entity_id, "Washing", "38:00", False)

        # 5. Verify Ghost Session Hijacking Prevention:
        # a) Fulan must be auto-released from customer_info
        info_new = machine_manager.get_customer_info(entity_id)
        self.assertEqual(info_new, {})

        # b) Latest state must display unassigned running ('-')
        latest = lg_manager.latest_state.get(entity_id, "")
        self.assertIn("Running|Washing|38:00|-|-|0|-", latest)

        # c) Active backup timer must be registered in memory and DB
        with machine_manager.machine_status_lock:
            self.assertIn(entity_id, machine_manager.machine_status)

        db_timer = database.get_active_timer(entity_id)
        self.assertIsNotNone(db_timer)
        self.assertIsNone(db_timer.get("customer_name"))
        self.assertEqual(db_timer.get("source"), "hardware")
        print("\n[TEST PASS] Case 1: Ghost session hijacking prevented -> Previous customer auto-released, new cycle tracked as unassigned.")

    def tearDown(self):
        machine_manager._release_machine("Mesin_Cuci_98")
        machine_manager._release_machine("Mesin_Cuci_99")

if __name__ == "__main__":
    unittest.main()
