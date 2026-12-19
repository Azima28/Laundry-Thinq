import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:laundry_apps/database/models/customer_model.dart';
import 'package:laundry_apps/database/models/database_helper.dart';
import 'package:laundry_apps/database/models/db_encryption_helper.dart';
import 'package:laundry_apps/database/models/order_model.dart';

void main() {
  late Directory tempDir;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({
      'loyalty_program_enabled': true,
      'loyalty_wash_threshold': 5,
    });
    tempDir = await Directory.systemTemp.createTemp('laundry_cust_iso_test_');
    DatabaseHelper.testDbPathOverride = p.join(tempDir.path, 'test_laundry.db');
    await DatabaseHelper.resetForTesting();
  });

  tearDown(() async {
    await DatabaseHelper.resetForTesting();
    DatabaseHelper.testDbPathOverride = null;
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  Order makeWashOrder({
    int? customerId,
    required String name,
    required String phone,
    int washQty = 1,
    int pricePerWash = 10000,
  }) {
    return Order(
      customerId: customerId,
      customerName: name,
      customerPhone: phone,
      orderDate: DateTime.now(),
      totalAmount: washQty * pricePerWash,
      paidAmount: washQty * pricePerWash,
      isPaid: true,
      status: 'Proses',
      userId: 1,
      items: [
        OrderItem(
          itemId: 1,
          itemName: 'Cuci Kiloan',
          quantity: washQty,
          price: pricePerWash,
          machineType: 'cuci',
          earnLoyalty: true,
        ),
      ],
    );
  }

  group('Customer Phone Re-Add, Edit, Delete & Loyalty Isolation', () {
    test('Deleting a customer with coupons then re-adding same phone starts clean with 0 coupons and 0 orders', () async {
      final dbHelper = DatabaseHelper.instance;

      // 1. Add Customer A with phone +628123456789
      final custAId = await dbHelper.insertCustomer(
        Customer(
          name: 'Andi',
          phone: '+628123456789',
          createdAt: DateTime.now(),
        ).toMap(),
      );

      // 2. Customer A places 4 wash orders (4 coupons)
      for (int i = 0; i < 4; i++) {
        await dbHelper.insertOrder(
          makeWashOrder(customerId: custAId, name: 'Andi', phone: '+628123456789'),
        );
      }

      final statsBeforeDelete = await dbHelper.getCustomerFullStats(customerId: custAId);
      expect(statsBeforeDelete['wash_count_active'], 4);
      expect(statsBeforeDelete['wash_count_lifetime'], 4);
      expect(statsBeforeDelete['total_spent_lifetime'], 40000);

      // 3. Delete Customer A
      await dbHelper.deleteCustomer(custAId);
      final afterDeleteRow = await dbHelper.getCustomer(custAId);
      expect(afterDeleteRow, isNull);

      // Verify financial orders remain intact in orders table, tagged with customer_id = -1
      final allOrders = await dbHelper.getAllOrders();
      expect(allOrders.length, 4);
      expect(allOrders.every((o) => o.customerId == -1), isTrue);

      // Reprinting/checking stats for deleted customer's old order MUST return 0 and MUST NOT resurrect row
      final deletedOrderStats = await dbHelper.getCustomerFullStats(
        customerId: allOrders.first.customerId,
        name: allOrders.first.customerName,
        phone: allOrders.first.customerPhone,
      );
      expect(deletedOrderStats['wash_count_active'], 0);
      expect((await dbHelper.getAllCustomers()).isEmpty, isTrue);

      // 4. Re-add customer with SAME phone (+628123456789), even with same or different name
      final custBId = await dbHelper.insertCustomer(
        Customer(
          name: 'Andi',
          phone: '+628123456789',
          createdAt: DateTime.now(),
        ).toMap(),
      );

      // 5. Verify new profile starts completely clean (0 coupons, 0 lifetime, 0 spent)
      final statsNew = await dbHelper.getCustomerFullStats(
        customerId: custBId,
        name: 'Andi',
        phone: '+628123456789',
      );
      expect(statsNew['wash_count_active'], 0);
      expect(statsNew['wash_count_lifetime'], 0);
      expect(statsNew['total_spent_lifetime'], 0);

      // Also run full reconciliation to make sure it does NOT pull deleted customer's orders back
      await dbHelper.reconcileAllCustomersLoyalty();
      final rowAfterReconcile = await dbHelper.getCustomer(custBId);
      expect(rowAfterReconcile!['wash_count_active'], 0);
      expect(rowAfterReconcile['wash_count_lifetime'], 0);
      expect(rowAfterReconcile['total_spent_lifetime'], 0);
    });

    test('Editing a customer phone then adding a new customer with the old phone keeps coupons strictly isolated', () async {
      final dbHelper = DatabaseHelper.instance;

      // 1. Add Customer A (+628111111111) with 3 wash orders
      final custAId = await dbHelper.insertCustomer(
        Customer(
          name: 'Andi',
          phone: '+628111111111',
          createdAt: DateTime.now(),
        ).toMap(),
      );
      for (int i = 0; i < 3; i++) {
        await dbHelper.insertOrder(
          makeWashOrder(customerId: custAId, name: 'Andi', phone: '+628111111111'),
        );
      }

      // 2. Edit Customer A's phone to +628999999999
      final custARow = await dbHelper.getCustomer(custAId);
      final custA = Customer.fromMap(custARow!);
      await dbHelper.updateCustomer(
        custA.copyWith(phone: '+628999999999').toMap(),
      );

      // 3. Add Customer B with the OLD phone +628111111111
      final custBId = await dbHelper.insertCustomer(
        Customer(
          name: 'Budi',
          phone: '+628111111111',
          createdAt: DateTime.now(),
        ).toMap(),
      );

      // 4. Verify Customer B has 0 coupons & 0 orders, while Customer A keeps all 3 coupons
      final statsA = await dbHelper.getCustomerFullStats(customerId: custAId);
      final statsB = await dbHelper.getCustomerFullStats(customerId: custBId);
      expect(statsA['wash_count_active'], 3);
      expect(statsA['wash_count_lifetime'], 3);
      expect(statsB['wash_count_active'], 0);
      expect(statsB['wash_count_lifetime'], 0);

      // Verify orders owned by A were synced to A's new phone and bound to custAId
      final allOrders = await dbHelper.getAllOrders();
      expect(allOrders.length, 3);
      expect(allOrders.every((o) => o.customerId == custAId && o.customerPhone == '+628999999999'), isTrue);

      // Reconcile all must preserve isolation
      await dbHelper.reconcileAllCustomersLoyalty();
      final rowB = await dbHelper.getCustomer(custBId);
      expect(rowB!['wash_count_active'], 0);
    });

    test('Phone uniqueness check and storage formatting normalize all Indonesian phone variants', () async {
      final dbHelper = DatabaseHelper.instance;

      expect(DatabaseHelper.formatPhoneForStorage('08123456789'), '+628123456789');
      expect(DatabaseHelper.formatPhoneForStorage('8123456789'), '+628123456789');
      expect(DatabaseHelper.formatPhoneForStorage('+628123456789'), '+628123456789');
      expect(DatabaseHelper.formatPhoneForStorage('628123456789'), '+628123456789');
      expect(DatabaseHelper.formatPhoneForStorage('+62 812-3456-789'), '+628123456789');
      expect(DatabaseHelper.formatPhoneForStorage('   '), '');

      final custId = await dbHelper.insertCustomer(
        Customer(
          name: 'Citra',
          phone: '+628123456789',
          createdAt: DateTime.now(),
        ).toMap(),
      );

      // Different format variants must detect collision
      expect(await dbHelper.checkIfCustomerPhoneExists('08123456789'), isTrue);
      expect(await dbHelper.checkIfCustomerPhoneExists('628123456789'), isTrue);
      expect(await dbHelper.checkIfCustomerPhoneExists('+62 812-3456-789'), isTrue);

      // Excluding self during edit must be allowed
      expect(await dbHelper.checkIfCustomerPhoneExists('08123456789', excludeId: custId), isFalse);

      // Different phone must return false
      expect(await dbHelper.checkIfCustomerPhoneExists('08555555555'), isFalse);
    });

    test('Legacy database upgrade migrates active customers and marks pre-upgrade deleted-customer orders as -1', () async {
      // Create a legacy DB file WITHOUT customer_id column on orders
      final legacyPath = p.join(tempDir.path, 'legacy_laundry.db');
      final rawDb = await databaseFactoryFfi.openDatabase(legacyPath);

      await rawDb.execute('''
        CREATE TABLE transactions (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          nama TEXT NOT NULL,
          harga INTEGER NOT NULL,
          stock INTEGER,
          is_unlimited_stock INTEGER NOT NULL DEFAULT 0,
          is_staff_restockable INTEGER NOT NULL DEFAULT 0,
          type INTEGER NOT NULL DEFAULT 0,
          machine_type TEXT,
          machine_id INTEGER,
          parent_id INTEGER,
          is_used INTEGER NOT NULL DEFAULT 0,
          duration_days INTEGER,
          earn_loyalty INTEGER NOT NULL DEFAULT 1,
          created_at TEXT NOT NULL
        )
      ''');
      await rawDb.execute('''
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
          qris_url TEXT,
          qris_id TEXT,
          qris_created_at TEXT,
          qris_status TEXT DEFAULT 'pending',
          payment_timestamp TEXT,
          assigned_machine_id INTEGER,
          machine_started_at TEXT,
          loyalty_claimed INTEGER DEFAULT 0,
          wash_sequence INTEGER DEFAULT 0,
          stamps_used INTEGER DEFAULT 0,
          cash_received INTEGER NOT NULL DEFAULT 0,
          change_amount INTEGER NOT NULL DEFAULT 0
        )
      ''');
      await rawDb.execute('''
        CREATE TABLE order_items (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          order_id INTEGER NOT NULL,
          item_id INTEGER NOT NULL,
          item_name TEXT NOT NULL,
          quantity INTEGER NOT NULL,
          price INTEGER NOT NULL,
          note TEXT,
          earn_loyalty INTEGER NOT NULL DEFAULT 1
        )
      ''');
      await rawDb.execute('''
        CREATE TABLE users (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          username TEXT NOT NULL UNIQUE,
          password TEXT NOT NULL,
          role TEXT NOT NULL,
          is_active INTEGER NOT NULL DEFAULT 1,
          created_at TEXT NOT NULL
        )
      ''');
      await rawDb.execute('''
        CREATE TABLE machines (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          machine_type TEXT NOT NULL DEFAULT 'cuci',
          name TEXT NOT NULL,
          url TEXT NOT NULL,
          key TEXT NOT NULL,
          created_at TEXT NOT NULL
        )
      ''');
      await rawDb.execute('''
        CREATE TABLE customers (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          name TEXT NOT NULL,
          phone TEXT NOT NULL,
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

      // Insert active customer Siti (+628555555555)
      final sitiId = await rawDb.insert('customers', {
        'name': DbEncryptionHelper.encrypt('Siti'),
        'phone': DbEncryptionHelper.encrypt('+628555555555'),
        'created_at': DateTime.now().toIso8601String(),
        'wash_count_active': 2,
        'wash_count_lifetime': 2,
      });
      final sitiOrderId = await rawDb.insert('orders', {
        'customer_name': DbEncryptionHelper.encrypt('Siti'),
        'customer_phone': DbEncryptionHelper.encrypt('+628555555555'),
        'order_date': DateTime.now().toIso8601String(),
        'total_amount': 20000,
        'status': 'Proses',
        'user_id': 1,
      });
      await rawDb.insert('order_items', {
        'order_id': sitiOrderId,
        'item_id': 1,
        'item_name': 'Cuci Kiloan',
        'quantity': 2,
        'price': 10000,
        'earn_loyalty': 1,
      });

      // Insert orphaned order belonging to a customer ALREADY DELETED before upgrade (+628666666666)
      final ghostOrderId = await rawDb.insert('orders', {
        'customer_name': DbEncryptionHelper.encrypt('DeletedUser'),
        'customer_phone': DbEncryptionHelper.encrypt('+628666666666'),
        'order_date': DateTime.now().toIso8601String(),
        'total_amount': 40000,
        'status': 'Selesai',
        'user_id': 1,
      });
      await rawDb.insert('order_items', {
        'order_id': ghostOrderId,
        'item_id': 1,
        'item_name': 'Cuci Kiloan',
        'quantity': 4,
        'price': 10000,
        'earn_loyalty': 1,
      });

      await rawDb.setVersion(18);
      await rawDb.close();

      // Open via DatabaseHelper.instance to trigger onOpen migration
      DatabaseHelper.testDbPathOverride = legacyPath;
      final dbHelper = DatabaseHelper.instance;
      final migratedOrders = await dbHelper.getAllOrders();

      final sitiOrder = migratedOrders.firstWhere((o) => o.id == sitiOrderId);
      final ghostOrder = migratedOrders.firstWhere((o) => o.id == ghostOrderId);

      expect(sitiOrder.customerId, sitiId);
      expect(ghostOrder.customerId, -1);

      // Re-adding +628666666666 after upgrade must start with 0 coupons
      final newOwnerId = await dbHelper.insertCustomer(
        Customer(
          name: 'Pelanggan Baru',
          phone: '+628666666666',
          createdAt: DateTime.now(),
        ).toMap(),
      );
      final newOwnerStats = await dbHelper.getCustomerFullStats(customerId: newOwnerId);
      expect(newOwnerStats['wash_count_active'], 0);
      expect(newOwnerStats['wash_count_lifetime'], 0);
    });

    test('Profile-only update preserves live loyalty counts and blocks cross-customer phone reuse', () async {
      final dbHelper = DatabaseHelper.instance;

      final custId = await dbHelper.insertCustomer(
        Customer(
          name: 'Dewi',
          phone: '+628777777777',
          createdAt: DateTime.now(),
        ).toMap(),
      );

      // Earn 2 washes
      await dbHelper.insertOrder(
        makeWashOrder(customerId: custId, name: 'Dewi', phone: '+628777777777', washQty: 2),
      );

      // Update only profile columns (as CustomerScreen does)
      await dbHelper.updateCustomer({
        'id': custId,
        'name': DbEncryptionHelper.encrypt('Dewi Lestari'),
        'phone': DbEncryptionHelper.encrypt('+628888888888'),
        'address': DbEncryptionHelper.encrypt('Jl. Merdeka 10'),
      });

      final updatedRow = await dbHelper.getCustomer(custId);
      final updatedCust = Customer.fromMap(updatedRow!);
      expect(updatedCust.name, 'Dewi Lestari');
      expect(updatedCust.phone, '+628888888888');
      expect(updatedCust.washCountActive, 2);
      expect(updatedCust.washCountLifetime, 2);

      // Re-adding old phone +628777777777 must start completely clean
      final newId = await dbHelper.insertCustomer(
        Customer(
          name: 'Rina',
          phone: '+628777777777',
          createdAt: DateTime.now(),
        ).toMap(),
      );
      final newStats = await dbHelper.getCustomerFullStats(customerId: newId);
      expect(newStats['wash_count_active'], 0);
      expect(newStats['total_spent_lifetime'], 0);
    });
  });
}
