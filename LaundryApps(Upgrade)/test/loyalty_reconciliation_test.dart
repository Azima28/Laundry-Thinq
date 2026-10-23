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
          machine_type TEXT,
          note TEXT,
          earn_loyalty INTEGER DEFAULT 1,
          FOREIGN KEY (order_id) REFERENCES orders (id)
        )
      ''');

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

      // 2. Insert 4 past orders for this customer (each 1 wash item)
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
          'machine_type': 'cuci',
          'earn_loyalty': 1,
        });
      }

      // Verify customer in table initially has 0 stamps
      final initialCust = await db.query('customers', where: 'id = ?', whereArgs: [custId]);
      expect(initialCust.first['wash_count_active'], 0);
      expect(initialCust.first['wash_count_lifetime'], 0);

      // 3. Execute self-healing reconciliation logic
      final allCust = await db.query('customers');
      final matchedCust = DatabaseHelper.findCustomerInList(allCust, name: 'budi santoso', phone: '08123456789');
      expect(matchedCust, isNotNull);
      expect(matchedCust!['id'], custId);

      final rawCustPhone = matchedCust['phone']?.toString() ?? '';
      final rawCustName = matchedCust['name']?.toString() ?? '';
      final targetPhone = DatabaseHelper.normalizePhone(rawCustPhone.isNotEmpty ? DbEncryptionHelper.decrypt(rawCustPhone) : '');
      final targetName = rawCustName.isNotEmpty ? DbEncryptionHelper.decrypt(rawCustName).trim().toLowerCase() : '';

      final allOrders = await db.query('orders');
      int orderWash = 0;
      int totalSpent = 0;

      for (var o in allOrders) {
        final oPhone = DatabaseHelper.normalizePhone(DbEncryptionHelper.decrypt(o['customer_phone']?.toString() ?? ''));
        final oName = DbEncryptionHelper.decrypt(o['customer_name']?.toString() ?? '').trim().toLowerCase();

        bool isMatched = false;
        if (targetPhone.isNotEmpty && oPhone.isNotEmpty) {
          isMatched = (targetPhone == oPhone);
        } else if (targetName.isNotEmpty && targetName != 'pelanggan' && targetName != '-') {
          if (oName == targetName && (targetPhone.isEmpty || oPhone.isEmpty || targetPhone == oPhone)) {
            isMatched = true;
          }
        }

        if (isMatched) {
          totalSpent += (o['total_amount'] as int);
          final items = await db.query('order_items', where: 'order_id = ?', whereArgs: [o['id']]);
          for (var item in items) {
            final price = item['price'] as int;
            final earnLoyalty = (item['earn_loyalty'] as int) == 1;
            if (price > 0 && earnLoyalty) {
              orderWash += (item['quantity'] as int);
            }
          }
        }
      }

      // Write-back to SQLite
      await db.update('customers', {
        'wash_count_active': orderWash,
        'wash_count_lifetime': orderWash,
        'total_spent_lifetime': totalSpent,
      }, where: 'id = ?', whereArgs: [custId]);

      // 4. Assert customer is healed from 0 to 4 stamps in SQLite table
      final healedCust = await db.query('customers', where: 'id = ?', whereArgs: [custId]);
      expect(healedCust.first['wash_count_active'], 4);
      expect(healedCust.first['wash_count_lifetime'], 4);
      expect(healedCust.first['total_spent_lifetime'], 40000);

      await db.close();
    });

    test('Phone normalization rejects dummy values and normalizes valid numbers', () {
      // Valid phone numbers
      expect(DatabaseHelper.normalizePhone('08123456789'), '628123456789');
      expect(DatabaseHelper.normalizePhone('+628123456789'), '628123456789');
      expect(DatabaseHelper.normalizePhone('+62 812-3456-789'), '628123456789');
      expect(DatabaseHelper.normalizePhone('628123456789'), '628123456789');

      // Reject dummy / placeholder values (must return empty string)
      expect(DatabaseHelper.normalizePhone('0'), '');
      expect(DatabaseHelper.normalizePhone('62'), '');
      expect(DatabaseHelper.normalizePhone('+62'), '');
      expect(DatabaseHelper.normalizePhone('-'), '');
      expect(DatabaseHelper.normalizePhone(null), '');
      expect(DatabaseHelper.normalizePhone('   '), '');
    });

    test('Anti-collision: Two customers with identical names but different phones do not collide', () {
      final customers = [
        {
          'id': 1,
          'name': DbEncryptionHelper.encrypt('Agus'),
          'phone': DbEncryptionHelper.encrypt('081111111111'),
          'wash_count_active': 5,
        },
        {
          'id': 2,
          'name': DbEncryptionHelper.encrypt('Agus'),
          'phone': DbEncryptionHelper.encrypt('089999999999'),
          'wash_count_active': 2,
        },
      ];

      // Looking up Customer A by phone
      final matchA = DatabaseHelper.findCustomerInList(customers, name: 'Agus', phone: '081111111111');
      expect(matchA, isNotNull);
      expect(matchA!['id'], 1);

      // Looking up Customer B by phone
      final matchB = DatabaseHelper.findCustomerInList(customers, name: 'Agus', phone: '089999999999');
      expect(matchB, isNotNull);
      expect(matchB!['id'], 2);

      // Looking up a third customer named Agus with a NEW phone '087777777777'
      // MUST NOT return Customer 1 or Customer 2 because phones conflict!
      final matchNew = DatabaseHelper.findCustomerInList(customers, name: 'Agus', phone: '087777777777');
      expect(matchNew, isNull);
    });

    test('Null phone in customer row does not crash findCustomerInList or decrypt', () {
      final customers = [
        {
          'id': 1,
          'name': DbEncryptionHelper.encrypt('Walk-in Pelanggan'),
          'phone': null,
          'wash_count_active': 0,
        },
      ];

      // Should not throw TypeError on null phone
      expect(() {
        final res = DatabaseHelper.findCustomerInList(customers, name: 'Walk-in Pelanggan', phone: null);
        expect(res, isNotNull);
        expect(res!['id'], 1);
      }, returnsNormally);
    });
  });
}
