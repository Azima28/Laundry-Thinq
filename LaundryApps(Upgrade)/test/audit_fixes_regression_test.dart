import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:laundry_apps/database/models/database_helper.dart';
import 'package:laundry_apps/database/models/db_encryption_helper.dart';
import 'package:laundry_apps/database/models/order_model.dart';
import 'package:laundry_apps/transactions/transaction_repository.dart';
import 'package:laundry_apps/transactions/user_repository.dart';
import 'package:laundry_apps/services/machine_status_service.dart';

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
    tempDir = await Directory.systemTemp.createTemp('laundry_audit_test_');
    await DatabaseHelper.resetForTesting();
    DatabaseHelper.testDbPathOverride = p.join(tempDir.path, 'test_laundry.db');
  });

  tearDown(() async {
    await DatabaseHelper.resetForTesting();
    MachineStatusService.instance.resetForTesting();
    DatabaseHelper.testDbPathOverride = null;
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  test('Coupon transfer does NOT bounce back or duplicate, and self-heals previously corrupted DB', () async {
    final dbHelper = DatabaseHelper.instance;
    final db = await dbHelper.database;

    final custA = await db.insert('customers', {
      'name': DbEncryptionHelper.encrypt('Andi'),
      'phone': DbEncryptionHelper.encrypt('+6281200000001'),
      'created_at': DateTime.now().toIso8601String(),
      'wash_count_active': 0,
      'wash_count_lifetime': 0,
    });
    final custB = await db.insert('customers', {
      'name': DbEncryptionHelper.encrypt('Budi'),
      'phone': DbEncryptionHelper.encrypt('+6281200000002'),
      'created_at': DateTime.now().toIso8601String(),
      'wash_count_active': 0,
      'wash_count_lifetime': 0,
    });

    // Andi earns 5 paid washes
    await dbHelper.insertOrder(Order(
      customerId: custA,
      customerName: 'Andi',
      customerPhone: '+6281200000001',
      orderDate: DateTime.now(),
      totalAmount: 50000,
      status: 'Completed',
      userId: 1,
      isPaid: true,
      paidAmount: 50000,
      items: [
        OrderItem(itemId: 1, itemName: 'Cuci Reguler', quantity: 5, price: 10000, machineType: 'cuci', earnLoyalty: true),
      ],
    ));

    var statsA = await dbHelper.getCustomerFullStats(customerId: custA);
    expect(statsA['wash_count_active'], 5);

    // Transfer 5 coupons from Andi -> Budi
    final res = await dbHelper.transferCustomerCoupons(
      fromCustomerId: custA,
      toCustomerId: custB,
      amount: 5,
    );
    expect(res['success'], isTrue);

    // Re-reading stats immediately & reconciling must keep Andi=0, Budi=5 (NO bounce-back!)
    statsA = await dbHelper.getCustomerFullStats(customerId: custA);
    var statsB = await dbHelper.getCustomerFullStats(customerId: custB);
    expect(statsA['wash_count_active'], 0);
    expect(statsB['wash_count_active'], 5);

    await dbHelper.reconcileAllCustomersLoyalty();
    statsA = await dbHelper.getCustomerFullStats(customerId: custA);
    statsB = await dbHelper.getCustomerFullStats(customerId: custB);
    expect(statsA['wash_count_active'], 0);
    expect(statsB['wash_count_active'], 5);

    // Simulate previously corrupted production DB where old bug bounced Andi back to 5
    await db.update('customers', {'wash_count_active': 5}, where: 'id = ?', whereArgs: [custA]);
    statsA = await dbHelper.getCustomerFullStats(customerId: custA);
    expect(statsA['wash_count_active'], 0, reason: 'must self-heal duplicated sender balance using coupon_transfer_logs');

    // Budi claims 1 free wash using the 5 transferred coupons -> Budi=0, Andi stays 0
    await dbHelper.insertOrder(Order(
      customerId: custB,
      customerName: 'Budi',
      customerPhone: '+6281200000002',
      orderDate: DateTime.now(),
      totalAmount: 0,
      status: 'Completed',
      userId: 1,
      isPaid: true,
      paidAmount: 0,
      loyaltyClaimed: true,
      stampsUsed: 5,
      items: [
        OrderItem(itemId: 1, itemName: 'Cuci Reguler (Gratis)', quantity: 1, price: 0, machineType: 'cuci', earnLoyalty: false),
      ],
    ));
    statsB = await dbHelper.getCustomerFullStats(customerId: custB);
    expect(statsB['wash_count_active'], 0);

    // Andi pays 1 new wash -> Andi becomes 1 (NOT 6!)
    await dbHelper.insertOrder(Order(
      customerId: custA,
      customerName: 'Andi',
      customerPhone: '+6281200000001',
      orderDate: DateTime.now(),
      totalAmount: 10000,
      status: 'Completed',
      userId: 1,
      isPaid: true,
      paidAmount: 10000,
      items: [
        OrderItem(itemId: 1, itemName: 'Cuci Reguler', quantity: 1, price: 10000, machineType: 'cuci', earnLoyalty: true),
      ],
    ));
    statsA = await dbHelper.getCustomerFullStats(customerId: custA);
    expect(statsA['wash_count_active'], 1);
  });

  test('insertOrder & insertExpense idempotency prevents duplicate orders, QRIS race double-orders, and double stock deduction', () async {
    final dbHelper = DatabaseHelper.instance;
    final db = await dbHelper.database;

    final itemId = await db.insert('transactions', {
      'nama': 'Sabun Sachet',
      'harga': 5000,
      'stock': 10,
      'is_unlimited_stock': 0,
      'machine_type': 'toko',
      'created_at': DateTime.now().toIso8601String(),
    });

    final order = Order(
      customerName: 'Siti',
      orderDate: DateTime.now(),
      totalAmount: 10000,
      status: 'Proses',
      userId: 1,
      isPaid: true,
      paidAmount: 10000,
      clientOrderId: 'pos-idemp-1',
      items: [
        OrderItem(itemId: itemId, itemName: 'Sabun Sachet', quantity: 2, price: 5000, machineType: 'toko'),
      ],
    );

    final id1 = await dbHelper.insertOrder(order, deductStock: true);
    final id2 = await dbHelper.insertOrder(order, deductStock: true);
    expect(id2, id1);

    final orderRows = await db.query('orders', where: 'client_order_id = ?', whereArgs: ['pos-idemp-1']);
    expect(orderRows.length, 1);

    final stockRow = await db.query('transactions', where: 'id = ?', whereArgs: [itemId]);
    expect(stockRow.first['stock'], 8, reason: 'stock must only be deducted once');

    // QRIS race: Tunda Bayar inserts unpaid QRIS, then concurrent settlement insert with same qrisId upgrades in-place!
    final qrisDeferredId = await dbHelper.insertOrder(Order(
      customerName: 'Siti',
      orderDate: DateTime.now(),
      totalAmount: 15000,
      status: 'Proses',
      userId: 1,
      isPaid: false,
      paidAmount: 0,
      paymentMethod: 'QRIS Dinamis (Tertunda)',
      qrisId: 'QRIS-RACE-99',
      qrisStatus: 'pending',
      items: [OrderItem(itemId: itemId, itemName: 'Sabun Sachet', quantity: 3, price: 5000, machineType: 'toko')],
    ));
    final qrisPaidId = await dbHelper.insertOrder(Order(
      customerName: 'Siti',
      orderDate: DateTime.now(),
      totalAmount: 15000,
      status: 'Proses',
      userId: 1,
      isPaid: true,
      paidAmount: 15000,
      paymentMethod: 'QRIS Dinamis',
      qrisId: 'QRIS-RACE-99',
      qrisStatus: 'settlement',
      items: [OrderItem(itemId: itemId, itemName: 'Sabun Sachet', quantity: 3, price: 5000, machineType: 'toko')],
    ));
    expect(qrisPaidId, qrisDeferredId);
    final qrisRows = await db.query('orders', where: 'qris_id = ?', whereArgs: ['QRIS-RACE-99']);
    expect(qrisRows.length, 1);
    expect(qrisRows.first['is_paid'], 1);

    // Expense idempotency
    final e1 = await dbHelper.insertExpense({
      'name': 'Token Listrik',
      'amount': 100000,
      'date': '2026-12-16',
      'created_at': DateTime.now().toIso8601String(),
      'client_expense_id': 'exp-idemp-1',
    });
    final e2 = await dbHelper.insertExpense({
      'name': 'Token Listrik',
      'amount': 100000,
      'date': '2026-12-16',
      'created_at': DateTime.now().toIso8601String(),
      'client_expense_id': 'exp-idemp-1',
    });
    expect(e2, e1);
  });

  test('Retail items containing cuci & expired unpaid QRIS do not earn wash stamps; getPendingQrisOrders skips expired', () async {
    final dbHelper = DatabaseHelper.instance;
    final db = await dbHelper.database;

    final custId = await db.insert('customers', {
      'name': DbEncryptionHelper.encrypt('Dewi'),
      'phone': DbEncryptionHelper.encrypt('+6281200000099'),
      'created_at': DateTime.now().toIso8601String(),
    });

    await dbHelper.insertOrder(Order(
      customerId: custId,
      customerName: 'Dewi',
      customerPhone: '+6281200000099',
      orderDate: DateTime.now(),
      totalAmount: 12000,
      status: 'Completed',
      userId: 1,
      isPaid: true,
      paidAmount: 12000,
      items: [
        OrderItem(itemId: 10, itemName: 'Sabun Cuci Piring', quantity: 2, price: 6000, machineType: 'toko', earnLoyalty: true),
      ],
    ));

    await dbHelper.insertOrder(Order(
      customerId: custId,
      customerName: 'Dewi',
      customerPhone: '+6281200000099',
      orderDate: DateTime.now(),
      totalAmount: 10000,
      status: 'Proses',
      userId: 1,
      isPaid: false,
      paidAmount: 0,
      paymentMethod: 'QRIS Dinamis (Tertunda)',
      qrisId: 'QRIS-EXPIRED-1',
      qrisStatus: 'expire',
      items: [
        OrderItem(itemId: 1, itemName: 'Cuci Reguler', quantity: 1, price: 10000, machineType: 'cuci', earnLoyalty: true),
      ],
    ));

    final stats = await dbHelper.getCustomerFullStats(customerId: custId);
    expect(stats['wash_count_active'], 0);
    expect(stats['store_item_count_lifetime'], 2);

    final pendingQris = await dbHelper.getPendingQrisOrders();
    expect(pendingQris, isEmpty);
  });

  test('Gosok subtotal helper avoids double-multiplying legacy orders; NULL stock restock produces numeric stock', () async {
    final legacyGosok = Order(
      customerName: 'Rina',
      orderDate: DateTime.now(),
      totalAmount: 15000,
      status: 'Proses',
      userId: 1,
      items: [OrderItem(itemId: 2, itemName: 'Gosok Reguler', quantity: 3, price: 15000, machineType: 'gosok')],
    );
    expect(Order.isPreMultipliedGosokOrder(legacyGosok), isTrue);
    expect(legacyGosok.effectiveItemSubtotal(legacyGosok.items.first), 15000);

    final newGosok = Order(
      customerName: 'Rina',
      orderDate: DateTime.now(),
      totalAmount: 15000,
      status: 'Proses',
      userId: 1,
      items: [OrderItem(itemId: 2, itemName: 'Gosok Reguler (3 kg)', quantity: 1, price: 15000, machineType: 'gosok')],
    );
    expect(Order.isPreMultipliedGosokOrder(newGosok), isFalse);
    expect(newGosok.effectiveItemSubtotal(newGosok.items.first), 15000);

    // NULL stock restock
    final db = await DatabaseHelper.instance.database;
    final itemId = await db.insert('transactions', {
      'nama': 'Plastik Packing',
      'harga': 2000,
      'stock': null,
      'is_unlimited_stock': 0,
      'created_at': DateTime.now().toIso8601String(),
    });
    final ok = await TransactionRepository().increaseStock(itemId, 5);
    expect(ok, isTrue);
    final updated = await db.query('transactions', where: 'id = ?', whereArgs: [itemId]);
    expect(updated.first['stock'], 5);

    // Decrypted customer sorting
    for (final name in ['Zara', 'Andi', 'Budi']) {
      await db.insert('customers', {
        'name': DbEncryptionHelper.encrypt(name),
        'phone': '',
        'created_at': DateTime.now().toIso8601String(),
      });
    }
    final allCust = await DatabaseHelper.instance.getAllCustomers();
    final names = allCust.map((r) => DbEncryptionHelper.decrypt(r['name'].toString())).toList();
    expect(names, ['Andi', 'Budi', 'Zara']);

    // Safe malformed date parsing
    final parsed = Order.fromMap({
      'id': 1,
      'customer_name': DbEncryptionHelper.encrypt('Test'),
      'order_date': 'not-a-date',
      'payment_timestamp': 'bad-ts',
      'machine_started_at': 'bad-start',
      'total_amount': 1000,
      'status': 'Pending',
      'user_id': 1,
    }, const []);
    expect(parsed.paymentTimestamp, isNull);
    expect(parsed.machineStartedAt, isNull);
  });

  test('UserRepository.changePassword refuses wrong oldPassword and PBKDF2 offline bypass', () async {
    // Point backend URL to unreachable port so offline fallback branch is deterministically tested
    MachineStatusService.instance.setUrlsForTesting('http://127.0.0.1:9');
    final db = await DatabaseHelper.instance.database;

    final plainUid = await db.insert('users', {
      'username': 'kasir_test',
      'password': 'correct_password',
      'role': 'user',
      'is_active': 1,
    });
    final hashUid = await db.insert('users', {
      'username': 'admin_hash',
      'password': 'pbkdf2:sha256:100000\$deadbeef\$cafebabe',
      'role': 'admin',
      'is_active': 1,
    });

    final repo = UserRepository();
    expect(await repo.changePassword(plainUid, 'hacked', oldPassword: 'wrong_password'), isFalse);
    expect(await repo.changePassword(hashUid, 'hacked', oldPassword: 'anything'), isFalse);

    final row = (await db.query('users', where: 'id = ?', whereArgs: [plainUid])).first;
    expect(row['password'], 'correct_password');
  });
}
