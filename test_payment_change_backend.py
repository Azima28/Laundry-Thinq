import unittest
import sqlite3
import database

class TestPaymentChangeBackend(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        database.init_db()
        conn = database.get_db_connection(row_factory=True)
        cursor = conn.cursor()
        cursor.execute('''
            INSERT INTO transactions (nama, harga, stock, is_unlimited_stock, type, machine_type, created_at)
            VALUES (?, ?, ?, ?, ?, ?, datetime('now'))
        ''', ("Cuci Kiloan", 70000, 100, 1, 0, "cuci"))
        cls.item_id = cursor.lastrowid
        conn.commit()
        conn.close()

    def test_create_order_with_cash_and_change(self):
        # 1. Create order with cash_received 100000, change_amount 30000
        items = [
            {"item_id": self.item_id, "quantity": 1}
        ]
        order, err = database.create_order(
            customer_name="Ahmad Test",
            customer_phone="0812333444",
            items=items,
            user_id=1,
            payment_method="Tunai / Cash",
            paid_amount=70000,
            is_paid=True,
            cash_received=100000,
            change_amount=30000
        )
        self.assertIsNone(err)
        self.assertIsNotNone(order)
        order_id = order["id"]
        self.assertEqual(order["total_amount"], 70000)
        self.assertEqual(order["paid_amount"], 70000)
        self.assertEqual(order["cash_received"], 100000)
        self.assertEqual(order["change_amount"], 30000)

        # 2. Verify stored in SQLite directly
        conn = database.get_db_connection(row_factory=True)
        cursor = conn.cursor()
        cursor.execute("SELECT * FROM orders WHERE id = ?", (order_id,))
        row = cursor.fetchone()
        self.assertIsNotNone(row)
        self.assertEqual(row["total_amount"], 70000)
        self.assertEqual(row["paid_amount"], 70000)
        self.assertEqual(row["cash_received"], 100000)
        self.assertEqual(row["change_amount"], 30000)
        conn.close()

    def test_update_order_payment_with_cash_and_change(self):
        # 1. Create pending order
        items = [
            {"item_id": self.item_id, "quantity": 1}
        ]
        order, err = database.create_order(
            customer_name="Budi Test",
            customer_phone="0855566677",
            items=items,
            user_id=1,
            payment_method="Belum Lunas",
            paid_amount=0,
            is_paid=False,
            cash_received=0,
            change_amount=0
        )
        self.assertIsNone(err)
        order_id = order["id"]

        # 2. Update payment to Lunas with cash 100000 and change 30000
        res, err = database.update_order_payment(
            order_id=order_id,
            paid_amount=70000,
            payment_method="Tunai / Cash",
            is_paid=True,
            cash_received=100000,
            change_amount=30000
        )
        self.assertIsNone(err)
        self.assertTrue(res["is_paid"])
        self.assertEqual(res["paid_amount"], 70000)
        self.assertEqual(res["cash_received"], 100000)
        self.assertEqual(res["change_amount"], 30000)

        # 3. Verify in database
        conn = database.get_db_connection(row_factory=True)
        cursor = conn.cursor()
        cursor.execute("SELECT * FROM orders WHERE id = ?", (order_id,))
        row = cursor.fetchone()
        self.assertEqual(row["paid_amount"], 70000)
        self.assertEqual(row["is_paid"], 1)
        self.assertEqual(row["cash_received"], 100000)
        self.assertEqual(row["change_amount"], 30000)
        conn.close()

if __name__ == '__main__':
    unittest.main()
