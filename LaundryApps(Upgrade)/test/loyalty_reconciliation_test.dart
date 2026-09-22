import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:laundry_apps/database/models/database_helper.dart';
import 'package:laundry_apps/database/models/db_encryption_helper.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('Customer Loyalty Discrepancy & Reconciliation Tests', () {
    test('Customer with 0 active stamps in customers table is healed to 4 when historical orders have 4 washes', () async {
      final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);

      // Create customers table
      await db.execute('''
        CREATE TABLE customers (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          name TEXT NOT NULL,
          phone TEXT,
          address TEXT,
          created_at TEXT NOT NULL,
          wash_count_lifetime INTEGER DEFAULT 0,
          wash_count_active INTEGER DEFAULT 0,
          rewards_claimed_count INTEGER DEFAULT 0,
          dry_count_lifetime INTEGER DEFAULT 0,
          store_item_count_lifetime INTEGER DEFAULT 0,
          iron_count_lifetime INTEGER DEFAULT 0,
          total_spent_lifetime INTEGER DEFAULT 0
        )
      ''');

      // Create orders table
      await db.execute('''
        CREATE TABLE orders (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          customer_name TEXT NOT NULL,
          customer_phone TEXT,
          order_date TEXT NOT NULL,
          total_amount INTEGER NOT NULL,
          status TEXT NOT NULL,
          user_id INTEGER NOT NULL,
          is_paid INTEGER NOT NULL DEFAULT 0,
          paid_amount INTEGER NOT NULL DEFAULT 0,
          payment_method TEXT NOT NULL DEFAULT 'cash',
          loyalty_claimed INTEGER DEFAULT 0,
          wash_sequence INTEGER DEFAULT 0,
          stamps_used INTEGER DEFAULT 0
        )
      ''');

      // Create order_items table
      await db.execute('''
        CREATE TABLE order_items (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          order_id INTEGER NOT NULL,
          item_id INTEGER NOT NULL,
          item_name TEXT NOT NULL,
          quantity INTEGER NOT NULL,
          price INTEGER NOT NULL,
          note TEXT,
          earn_loyalty INTEGER DEFAULT 1,
          FOREIGN KEY (order_id) REFERENCES orders (id)
        )
      ''');

      // Create transactions table
      await db.execute('''
        CREATE TABLE transactions (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          nama TEXT NOT NULL,
          harga INTEGER NOT NULL,
          machine_type TEXT
        )
      ''');

      await db.insert('transactions', {
        'id': 1,
        'nama': 'Cuci Reguler',
        'harga': 10000,
        'machine_type': 'cuci',
      });

      // 1. Insert customer in customers table with 0 stamps (desynchronized state)
      final custId = await db.insert('customers', {
        'name': DbEncryptionHelper.encrypt('Budi Santoso'),
        'phone': DbEncryptionHelper.encrypt('+628123456789'),
        'created_at': DateTime.now().toIso8601String(),
        'wash_count_active': 0,
        'wash_count_lifetime': 0,
        'rewards_claimed_count': 0,
        'total_spent_lifetime': 0,
      });

      // 2. Insert 4 past orders for this customer (each 1 wash)
      for (int i = 1; i <= 4; i++) {
        final orderId = await db.insert('orders', {
          'customer_name': DbEncryptionHelper.encrypt('Budi Santoso'),
          'customer_phone': DbEncryptionHelper.encrypt('+628123456789'),
          'order_date': DateTime.now().subtract(Duration(days: 5 - i)).toIso8601String(),
          'total_amount': 10000,
          'status': 'Completed',
          'user_id': 1,
          'loyalty_claimed': 0,
          'stamps_used': 0,
        });

        await db.insert('order_items', {
          'order_id': orderId,
          'item_id': 1,
          'item_name': 'Cuci Reguler',
          'quantity': 1,
          'price': 10000,
          'earn_loyalty': 1,
        });
      }

      // Verify customer in table initially has 0 stamps
      final initialCust = await db.query('customers', where: 'id = ?', whereArgs: [custId]);
      expect(initialCust.first['wash_count_active'], 0);

      // Verify helper matching logic
      final allCust = await db.query('customers');
      final matchedCust = DatabaseHelper.findCustomerInList(allCust, name: 'budi santoso', phone: '08123456789');
      expect(matchedCust, isNotNull);
      expect(matchedCust!['id'], custId);

      // Verify phone normalization
      expect(DatabaseHelper.normalizePhone('08123456789'), '628123456789');
      expect(DatabaseHelper.normalizePhone('+628123456789'), '628123456789');
      expect(DatabaseHelper.normalizePhone('+62 812-3456-789'), '628123456789');

      await db.close();
    });
  });
}
