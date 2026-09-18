import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:laundry_apps/database/models/order_model.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('Loyalty Claim & Paid Wash in Same Nota Calculation Tests', () {
    test('Claim 1x free wash (Rp 0) and order 1x paid wash (Rp 10k) in 1 nota yields 1 active stamp, not 0', () async {
      // Setup in-memory SQLite database
      final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);

      // Create test tables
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
          payment_method TEXT NOT NULL DEFAULT 'Tunai / Cash',
          qris_url TEXT,
          qris_id TEXT,
          qris_created_at TEXT,
          qris_status TEXT DEFAULT 'pending',
          payment_timestamp TEXT,
          assigned_machine_id INTEGER,
          machine_started_at TEXT,
          loyalty_claimed INTEGER DEFAULT 0,
          wash_sequence INTEGER DEFAULT 0,
          stamps_used INTEGER DEFAULT 0
        )
      ''');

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

      // 1. Customer initial state: Has 5 active stamps (eligible for 1 free wash)
      await db.insert('customers', {
        'name': 'Budi',
        'phone': '08123456789',
        'created_at': DateTime.now().toIso8601String(),
        'wash_count_lifetime': 5,
        'wash_count_active': 5,
        'rewards_claimed_count': 0,
        'total_spent_lifetime': 50000,
      });

      // 2. Order containing:
      // - 1x Cuci Gratis (Price Rp 0, earnLoyalty: false)
      // - 1x Cuci Reguler (Price Rp 10.000, earnLoyalty: true)
      final order = Order(
        customerName: 'Budi',
        customerPhone: '08123456789',
        orderDate: DateTime.now(),
        totalAmount: 10000,
        paidAmount: 10000,
        isPaid: true,
        status: 'Proses',
        userId: 1,
        loyaltyClaimed: true,
        stampsUsed: 5,
        items: [
          OrderItem(
            itemId: 1,
            itemName: 'Cuci Kiloan (Gratis)',
            quantity: 1,
            price: 0,
            machineType: 'cuci',
            earnLoyalty: false,
          ),
          OrderItem(
            itemId: 1,
            itemName: 'Cuci Kiloan',
            quantity: 1,
            price: 10000,
            machineType: 'cuci',
            earnLoyalty: true,
          ),
        ],
      );

      // 3. Execute order insertion logic inside transaction
      await db.transaction((txn) async {
        final orderId = await txn.insert('orders', {
          'customer_name': order.customerName,
          'customer_phone': order.customerPhone,
          'order_date': order.orderDate.toIso8601String(),
          'total_amount': order.totalAmount,
          'status': order.status,
          'user_id': order.userId,
          'is_paid': order.isPaid ? 1 : 0,
          'paid_amount': order.paidAmount,
          'payment_method': order.paymentMethod,
          'loyalty_claimed': order.loyaltyClaimed ? 1 : 0,
          'stamps_used': order.stampsUsed,
        });

        int washQty = 0;

        for (var item in order.items) {
          await txn.insert('order_items', {
            'order_id': orderId,
            'item_id': item.itemId,
            'item_name': item.itemName,
            'quantity': item.quantity,
            'price': item.price,
            'earn_loyalty': item.earnLoyalty ? 1 : 0,
          });

          final mType = (item.machineType ?? '').toLowerCase();
          final nameLower = item.itemName.toLowerCase();
          final bool isWash = (mType == 'cuci' || nameLower.contains('cuci'));

          if (isWash) {
            // Must check item.earnLoyalty && item.price > 0
            if (item.earnLoyalty && item.price > 0) {
              washQty += item.quantity;
            }
          }
        }

        final existingCust = await txn.query('customers', where: 'name = ?', whereArgs: [order.customerName]);
        expect(existingCust.isNotEmpty, true);

        final custMap = existingCust.first;
        final custId = custMap['id'] as int;

        int activeStamps = (custMap['wash_count_active'] as num?)?.toInt() ?? 0;
        int lifetimeWash = (custMap['wash_count_lifetime'] as num?)?.toInt() ?? 0;
        int rewardsClaimed = (custMap['rewards_claimed_count'] as num?)?.toInt() ?? 0;

        final int paidWashQty = washQty;

        if (order.loyaltyClaimed) {
          activeStamps = (activeStamps - order.stampsUsed).clamp(0, 999999);
          rewardsClaimed += 1;
        }

        activeStamps += paidWashQty;
        lifetimeWash += paidWashQty;

        await txn.update(
          'customers',
          {
            'wash_count_active': activeStamps,
            'wash_count_lifetime': lifetimeWash,
            'rewards_claimed_count': rewardsClaimed,
          },
          where: 'id = ?',
          whereArgs: [custId],
        );
      });

      // 4. Verify customer's updated state
      final updatedRows = await db.query('customers', where: 'name = ?', whereArgs: ['Budi']);
      final updatedCust = updatedRows.first;

      // Active stamps MUST be 1 (5 - 5 used + 1 paid wash = 1), NEVER 0!
      expect(updatedCust['wash_count_active'], 1);
      // Lifetime wash count MUST be 6 (5 initial + 1 paid wash = 6)
      expect(updatedCust['wash_count_lifetime'], 6);
      // Rewards claimed count MUST be 1
      expect(updatedCust['rewards_claimed_count'], 1);

      await db.close();
    });

    test('Claim 1x free wash (Rp 0) only without any paid wash in 1 nota yields 0 active stamps', () async {
      final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);

      await db.execute('''
        CREATE TABLE customers (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          name TEXT NOT NULL,
          phone TEXT,
          created_at TEXT NOT NULL,
          wash_count_lifetime INTEGER DEFAULT 0,
          wash_count_active INTEGER DEFAULT 0,
          rewards_claimed_count INTEGER DEFAULT 0
        )
      ''');

      await db.execute('''
        CREATE TABLE orders (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          customer_name TEXT NOT NULL,
          total_amount INTEGER NOT NULL,
          loyalty_claimed INTEGER DEFAULT 0,
          stamps_used INTEGER DEFAULT 0
        )
      ''');

      await db.execute('''
        CREATE TABLE order_items (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          order_id INTEGER NOT NULL,
          item_name TEXT NOT NULL,
          quantity INTEGER NOT NULL,
          price INTEGER NOT NULL,
          earn_loyalty INTEGER DEFAULT 1
        )
      ''');

      // Customer has 5 active stamps
      await db.insert('customers', {
        'name': 'Siti',
        'phone': '08987654321',
        'created_at': DateTime.now().toIso8601String(),
        'wash_count_lifetime': 5,
        'wash_count_active': 5,
        'rewards_claimed_count': 0,
      });

      // Order with ONLY 1x Free Wash (totalAmount: 0)
      final order = Order(
        customerName: 'Siti',
        orderDate: DateTime.now(),
        totalAmount: 0,
        paidAmount: 0,
        isPaid: true,
        status: 'Proses',
        userId: 1,
        loyaltyClaimed: true,
        stampsUsed: 5,
        items: [
          OrderItem(
            itemId: 1,
            itemName: 'Cuci Kiloan (Gratis)',
            quantity: 1,
            price: 0,
            machineType: 'cuci',
            earnLoyalty: false,
          ),
        ],
      );

      await db.transaction((txn) async {
        final orderId = await txn.insert('orders', {
          'customer_name': order.customerName,
          'total_amount': order.totalAmount,
          'loyalty_claimed': 1,
          'stamps_used': 5,
        });

        int washQty = 0;
        for (var item in order.items) {
          await txn.insert('order_items', {
            'order_id': orderId,
            'item_name': item.itemName,
            'quantity': item.quantity,
            'price': item.price,
            'earn_loyalty': item.earnLoyalty ? 1 : 0,
          });

          final mType = (item.machineType ?? '').toLowerCase();
          final nameLower = item.itemName.toLowerCase();
          final bool isWash = (mType == 'cuci' || nameLower.contains('cuci'));

          if (isWash) {
            if (item.earnLoyalty && item.price > 0) {
              washQty += item.quantity;
            }
          }
        }

        final existingCust = await txn.query('customers', where: 'name = ?', whereArgs: [order.customerName]);
        final custMap = existingCust.first;
        final custId = custMap['id'] as int;

        int activeStamps = (custMap['wash_count_active'] as num?)?.toInt() ?? 0;
        int lifetimeWash = (custMap['wash_count_lifetime'] as num?)?.toInt() ?? 0;
        int rewardsClaimed = (custMap['rewards_claimed_count'] as num?)?.toInt() ?? 0;

        final int paidWashQty = washQty; // 0

        if (order.loyaltyClaimed) {
          activeStamps = (activeStamps - order.stampsUsed).clamp(0, 999999);
          rewardsClaimed += 1;
        }

        activeStamps += paidWashQty;
        lifetimeWash += paidWashQty;

        await txn.update(
          'customers',
          {
            'wash_count_active': activeStamps,
            'wash_count_lifetime': lifetimeWash,
            'rewards_claimed_count': rewardsClaimed,
          },
          where: 'id = ?',
          whereArgs: [custId],
        );
      });

      final updatedRows = await db.query('customers', where: 'name = ?', whereArgs: ['Siti']);
      final updatedCust = updatedRows.first;

      // Active stamps MUST be 0 (5 - 5 used = 0)
      expect(updatedCust['wash_count_active'], 0);
      expect(updatedCust['rewards_claimed_count'], 1);

      await db.close();
    });

    test('Same-transaction claim: 0 initial stamps + 6 washes in cart (1 free, 5 paid) yields 0 active stamps and 5 lifetime', () async {
      final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);

      await db.execute('''
        CREATE TABLE customers (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          name TEXT NOT NULL,
          phone TEXT,
          created_at TEXT NOT NULL,
          wash_count_lifetime INTEGER DEFAULT 0,
          wash_count_active INTEGER DEFAULT 0,
          rewards_claimed_count INTEGER DEFAULT 0
        )
      ''');

      await db.execute('''
        CREATE TABLE orders (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          customer_name TEXT NOT NULL,
          total_amount INTEGER NOT NULL,
          loyalty_claimed INTEGER DEFAULT 0,
          stamps_used INTEGER DEFAULT 0
        )
      ''');

      await db.execute('''
        CREATE TABLE order_items (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          order_id INTEGER NOT NULL,
          item_name TEXT NOT NULL,
          quantity INTEGER NOT NULL,
          price INTEGER NOT NULL,
          machine_type TEXT,
          earn_loyalty INTEGER DEFAULT 1
        )
      ''');

      // Customer starts with 0 active stamps
      await db.insert('customers', {
        'name': 'Andi',
        'phone': '081122334455',
        'created_at': DateTime.now().toIso8601String(),
        'wash_count_lifetime': 0,
        'wash_count_active': 0,
        'rewards_claimed_count': 0,
      });

      // Order with 1x Free Wash (Rp 0) + 5x Paid Wash (Rp 10.000 each = Rp 50.000)
      final order = Order(
        customerName: 'Andi',
        orderDate: DateTime.now(),
        totalAmount: 50000,
        paidAmount: 50000,
        isPaid: true,
        status: 'Proses',
        userId: 1,
        loyaltyClaimed: true,
        stampsUsed: 5,
        items: [
          OrderItem(
            itemId: 1,
            itemName: 'Cuci Kiloan (Gratis)',
            quantity: 1,
            price: 0,
            machineType: 'cuci',
            earnLoyalty: false,
          ),
          OrderItem(
            itemId: 1,
            itemName: 'Cuci Kiloan',
            quantity: 5,
            price: 10000,
            machineType: 'cuci',
            earnLoyalty: true,
          ),
        ],
      );

      await db.transaction((txn) async {
        final orderId = await txn.insert('orders', {
          'customer_name': order.customerName,
          'total_amount': order.totalAmount,
          'loyalty_claimed': 1,
          'stamps_used': 5,
        });

        int washQty = 0;
        for (var item in order.items) {
          await txn.insert('order_items', {
            'order_id': orderId,
            'item_name': item.itemName,
            'quantity': item.quantity,
            'price': item.price,
            'machine_type': item.machineType,
            'earn_loyalty': item.earnLoyalty ? 1 : 0,
          });

          final mType = (item.machineType ?? '').toLowerCase();
          final nameLower = item.itemName.toLowerCase();
          final bool isWash = (mType == 'cuci' || nameLower.contains('cuci'));

          if (isWash && item.earnLoyalty && item.price > 0) {
            washQty += item.quantity;
          }
        }

        final existingCust = await txn.query('customers', where: 'name = ?', whereArgs: [order.customerName]);
        final custMap = existingCust.first;
        final custId = custMap['id'] as int;

        int activeStamps = (custMap['wash_count_active'] as num?)?.toInt() ?? 0;
        int lifetimeWash = (custMap['wash_count_lifetime'] as num?)?.toInt() ?? 0;
        int rewardsClaimed = (custMap['rewards_claimed_count'] as num?)?.toInt() ?? 0;

        final int paidWashQty = washQty; // 5

        // Correct formula: Add earned stamps from paid items first, then deduct redeemed stamps
        int totalActiveStamps = activeStamps + paidWashQty;
        if (order.loyaltyClaimed) {
          totalActiveStamps = (totalActiveStamps - order.stampsUsed).clamp(0, 999999);
          rewardsClaimed += 1;
        }
        activeStamps = totalActiveStamps;
        lifetimeWash += paidWashQty;

        await txn.update(
          'customers',
          {
            'wash_count_active': activeStamps,
            'wash_count_lifetime': lifetimeWash,
            'rewards_claimed_count': rewardsClaimed,
          },
          where: 'id = ?',
          whereArgs: [custId],
        );
      });

      final updatedRows = await db.query('customers', where: 'name = ?', whereArgs: ['Andi']);
      final updatedCust = updatedRows.first;

      // 0 initial + 5 paid = 5 earned. 5 earned - 5 used = 0 remaining active stamps
      expect(updatedCust['wash_count_active'], 0);
      expect(updatedCust['wash_count_lifetime'], 5);
      expect(updatedCust['rewards_claimed_count'], 1);

      await db.close();
    });

    test('Same-transaction claim: 4 initial stamps + 2 washes in cart (1 free, 1 paid) yields 0 active stamps and 5 lifetime', () async {
      final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);

      await db.execute('''
        CREATE TABLE customers (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          name TEXT NOT NULL,
          phone TEXT,
          created_at TEXT NOT NULL,
          wash_count_lifetime INTEGER DEFAULT 0,
          wash_count_active INTEGER DEFAULT 0,
          rewards_claimed_count INTEGER DEFAULT 0
        )
      ''');

      await db.execute('''
        CREATE TABLE orders (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          customer_name TEXT NOT NULL,
          total_amount INTEGER NOT NULL,
          loyalty_claimed INTEGER DEFAULT 0,
          stamps_used INTEGER DEFAULT 0
        )
      ''');

      await db.execute('''
        CREATE TABLE order_items (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          order_id INTEGER NOT NULL,
          item_name TEXT NOT NULL,
          quantity INTEGER NOT NULL,
          price INTEGER NOT NULL,
          machine_type TEXT,
          earn_loyalty INTEGER DEFAULT 1
        )
      ''');

      // Customer starts with 4 active stamps
      await db.insert('customers', {
        'name': 'Dewi',
        'phone': '082233445566',
        'created_at': DateTime.now().toIso8601String(),
        'wash_count_lifetime': 4,
        'wash_count_active': 4,
        'rewards_claimed_count': 0,
      });

      // Order with 1x Free Wash (Rp 0) + 1x Paid Wash (Rp 10.000)
      final order = Order(
        customerName: 'Dewi',
        orderDate: DateTime.now(),
        totalAmount: 10000,
        paidAmount: 10000,
        isPaid: true,
        status: 'Proses',
        userId: 1,
        loyaltyClaimed: true,
        stampsUsed: 5,
        items: [
          OrderItem(
            itemId: 1,
            itemName: 'Cuci Kiloan (Gratis)',
            quantity: 1,
            price: 0,
            machineType: 'cuci',
            earnLoyalty: false,
          ),
          OrderItem(
            itemId: 1,
            itemName: 'Cuci Kiloan',
            quantity: 1,
            price: 10000,
            machineType: 'cuci',
            earnLoyalty: true,
          ),
        ],
      );

      await db.transaction((txn) async {
        final orderId = await txn.insert('orders', {
          'customer_name': order.customerName,
          'total_amount': order.totalAmount,
          'loyalty_claimed': 1,
          'stamps_used': 5,
        });

        int washQty = 0;
        for (var item in order.items) {
          await txn.insert('order_items', {
            'order_id': orderId,
            'item_name': item.itemName,
            'quantity': item.quantity,
            'price': item.price,
            'machine_type': item.machineType,
            'earn_loyalty': item.earnLoyalty ? 1 : 0,
          });

          final mType = (item.machineType ?? '').toLowerCase();
          final nameLower = item.itemName.toLowerCase();
          final bool isWash = (mType == 'cuci' || nameLower.contains('cuci'));

          if (isWash && item.earnLoyalty && item.price > 0) {
            washQty += item.quantity;
          }
        }

        final existingCust = await txn.query('customers', where: 'name = ?', whereArgs: [order.customerName]);
        final custMap = existingCust.first;
        final custId = custMap['id'] as int;

        int activeStamps = (custMap['wash_count_active'] as num?)?.toInt() ?? 0;
        int lifetimeWash = (custMap['wash_count_lifetime'] as num?)?.toInt() ?? 0;
        int rewardsClaimed = (custMap['rewards_claimed_count'] as num?)?.toInt() ?? 0;

        final int paidWashQty = washQty; // 1

        // 4 initial + 1 paid = 5. 5 - 5 used = 0 remaining
        int totalActiveStamps = activeStamps + paidWashQty;
        if (order.loyaltyClaimed) {
          totalActiveStamps = (totalActiveStamps - order.stampsUsed).clamp(0, 999999);
          rewardsClaimed += 1;
        }
        activeStamps = totalActiveStamps;
        lifetimeWash += paidWashQty;

        await txn.update(
          'customers',
          {
            'wash_count_active': activeStamps,
            'wash_count_lifetime': lifetimeWash,
            'rewards_claimed_count': rewardsClaimed,
          },
          where: 'id = ?',
          whereArgs: [custId],
        );
      });

      final updatedRows = await db.query('customers', where: 'name = ?', whereArgs: ['Dewi']);
      final updatedCust = updatedRows.first;

      // 4 initial + 1 paid = 5. 5 - 5 used = 0 remaining active stamps
      expect(updatedCust['wash_count_active'], 0);
      expect(updatedCust['wash_count_lifetime'], 5);
      expect(updatedCust['rewards_claimed_count'], 1);

      await db.close();
    });

    test('Same-transaction claim: 4 initial stamps + 3 washes in cart (1 free, 2 paid) yields 1 active stamp and 6 lifetime', () async {
      final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);

      await db.execute('''
        CREATE TABLE customers (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          name TEXT NOT NULL,
          phone TEXT,
          created_at TEXT NOT NULL,
          wash_count_lifetime INTEGER DEFAULT 0,
          wash_count_active INTEGER DEFAULT 0,
          rewards_claimed_count INTEGER DEFAULT 0
        )
      ''');

      await db.execute('''
        CREATE TABLE orders (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          customer_name TEXT NOT NULL,
          total_amount INTEGER NOT NULL,
          loyalty_claimed INTEGER DEFAULT 0,
          stamps_used INTEGER DEFAULT 0
        )
      ''');

      await db.execute('''
        CREATE TABLE order_items (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          order_id INTEGER NOT NULL,
          item_name TEXT NOT NULL,
          quantity INTEGER NOT NULL,
          price INTEGER NOT NULL,
          machine_type TEXT,
          earn_loyalty INTEGER DEFAULT 1
        )
      ''');

      // Customer starts with 4 active stamps
      await db.insert('customers', {
        'name': 'Rudi',
        'phone': '083344556677',
        'created_at': DateTime.now().toIso8601String(),
        'wash_count_lifetime': 4,
        'wash_count_active': 4,
        'rewards_claimed_count': 0,
      });

      // Order with 1x Free Wash (Rp 0) + 2x Paid Wash (Rp 20.000)
      final order = Order(
        customerName: 'Rudi',
        orderDate: DateTime.now(),
        totalAmount: 20000,
        paidAmount: 20000,
        isPaid: true,
        status: 'Proses',
        userId: 1,
        loyaltyClaimed: true,
        stampsUsed: 5,
        items: [
          OrderItem(
            itemId: 1,
            itemName: 'Cuci Kiloan (Gratis)',
            quantity: 1,
            price: 0,
            machineType: 'cuci',
            earnLoyalty: false,
          ),
          OrderItem(
            itemId: 1,
            itemName: 'Cuci Kiloan',
            quantity: 2,
            price: 10000,
            machineType: 'cuci',
            earnLoyalty: true,
          ),
        ],
      );

      await db.transaction((txn) async {
        final orderId = await txn.insert('orders', {
          'customer_name': order.customerName,
          'total_amount': order.totalAmount,
          'loyalty_claimed': 1,
          'stamps_used': 5,
        });

        int washQty = 0;
        for (var item in order.items) {
          await txn.insert('order_items', {
            'order_id': orderId,
            'item_name': item.itemName,
            'quantity': item.quantity,
            'price': item.price,
            'machine_type': item.machineType,
            'earn_loyalty': item.earnLoyalty ? 1 : 0,
          });

          final mType = (item.machineType ?? '').toLowerCase();
          final nameLower = item.itemName.toLowerCase();
          final bool isWash = (mType == 'cuci' || nameLower.contains('cuci'));

          if (isWash && item.earnLoyalty && item.price > 0) {
            washQty += item.quantity;
          }
        }

        final existingCust = await txn.query('customers', where: 'name = ?', whereArgs: [order.customerName]);
        final custMap = existingCust.first;
        final custId = custMap['id'] as int;

        int activeStamps = (custMap['wash_count_active'] as num?)?.toInt() ?? 0;
        int lifetimeWash = (custMap['wash_count_lifetime'] as num?)?.toInt() ?? 0;
        int rewardsClaimed = (custMap['rewards_claimed_count'] as num?)?.toInt() ?? 0;

        final int paidWashQty = washQty; // 2

        // 4 initial + 2 paid = 6. 6 - 5 used = 1 remaining active stamp!
        int totalActiveStamps = activeStamps + paidWashQty;
        if (order.loyaltyClaimed) {
          totalActiveStamps = (totalActiveStamps - order.stampsUsed).clamp(0, 999999);
          rewardsClaimed += 1;
        }
        activeStamps = totalActiveStamps;
        lifetimeWash += paidWashQty;

        await txn.update(
          'customers',
          {
            'wash_count_active': activeStamps,
            'wash_count_lifetime': lifetimeWash,
            'rewards_claimed_count': rewardsClaimed,
          },
          where: 'id = ?',
          whereArgs: [custId],
        );
      });

      final updatedRows = await db.query('customers', where: 'name = ?', whereArgs: ['Rudi']);
      final updatedCust = updatedRows.first;

      // 4 initial + 2 paid = 6. 6 - 5 used = 1 remaining active stamp
      expect(updatedCust['wash_count_active'], 1);
      expect(updatedCust['wash_count_lifetime'], 6);
      expect(updatedCust['rewards_claimed_count'], 1);

      await db.close();
    });
  });
}
