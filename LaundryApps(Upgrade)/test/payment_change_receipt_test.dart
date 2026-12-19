import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:laundry_apps/database/models/order_model.dart';
import 'package:laundry_apps/utils/wa_receipt_helper.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('Payment Change & Order Integrity Tests', () {
    test('Order model correctly serializes and deserializes cashReceived and changeAmount', () {
      final order = Order(
        id: 101,
        customerName: 'Budi Santoso',
        customerPhone: '08123456789',
        orderDate: DateTime(2026, 10, 27, 10, 0),
        status: 'Proses',
        isPaid: true,
        totalAmount: 70000,
        paidAmount: 70000,
        paymentMethod: 'Tunai / Cash',
        cashReceived: 100000,
        changeAmount: 30000,
        items: [
          OrderItem(
            itemId: 1,
            itemName: 'Cuci Kiloan',
            quantity: 1,
            price: 70000,
            machineType: 'cuci',
          ),
        ],
        userId: 1,
      );

      final map = order.toMap();
      expect(map['cash_received'], 100000);
      expect(map['change_amount'], 30000);

      final deserialized = Order.fromMap(map, order.items);
      expect(deserialized.id, 101);
      expect(deserialized.customerName, 'Budi Santoso');
      expect(deserialized.totalAmount, 70000);
      expect(deserialized.paidAmount, 70000);
      expect(deserialized.cashReceived, 100000);
      expect(deserialized.changeAmount, 30000);
      expect(deserialized.isPaid, true);

      final copied = deserialized.copyWith(cashReceived: 80000, changeAmount: 10000);
      expect(copied.cashReceived, 80000);
      expect(copied.changeAmount, 10000);
      expect(copied.totalAmount, 70000);
    });

    test('Order model handles legacy records without cash_received or change_amount gracefully', () {
      final legacyMap = {
        'id': 50,
        'customer_name': 'Pak Joko',
        'customer_phone': '089999999',
        'order_date': DateTime.now().toIso8601String(),
        'total_amount': 50000,
        'paid_amount': 50000,
        'status': 'Selesai',
        'user_id': 1,
        'is_paid': 1,
        'payment_method': 'Tunai',
        // cash_received and change_amount are intentionally missing
      };

      final order = Order.fromMap(legacyMap, []);
      expect(order.cashReceived, 0);
      expect(order.changeAmount, 0);
      expect(order.totalAmount, 50000);
    });

    test('SQLite orders table schema migration and persistence of cash_received and change_amount', () async {
      final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);

      // Create legacy table without cash_received and change_amount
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
          paid_amount INTEGER DEFAULT 0,
          payment_method TEXT NOT NULL
        )
      ''');

      // Check PRAGMA before migration
      List<Map<String, dynamic>> info = await db.rawQuery("PRAGMA table_info(orders)");
      var existing = info.map((r) => r['name'] as String).toSet();
      expect(existing.contains('cash_received'), false);
      expect(existing.contains('change_amount'), false);

      // Execute migration logic identical to _ensurePaymentChangeColumns
      if (!existing.contains('cash_received')) {
        await db.execute("ALTER TABLE orders ADD COLUMN cash_received INTEGER NOT NULL DEFAULT 0");
      }
      if (!existing.contains('change_amount')) {
        await db.execute("ALTER TABLE orders ADD COLUMN change_amount INTEGER NOT NULL DEFAULT 0");
      }

      // Verify PRAGMA after migration
      info = await db.rawQuery("PRAGMA table_info(orders)");
      existing = info.map((r) => r['name'] as String).toSet();
      expect(existing.contains('cash_received'), true);
      expect(existing.contains('change_amount'), true);

      // Insert order with payment change details
      final orderId = await db.insert('orders', {
        'customer_name': 'Siti Rahma',
        'customer_phone': '08123444555',
        'order_date': DateTime.now().toIso8601String(),
        'total_amount': 70000,
        'status': 'Proses',
        'user_id': 1,
        'is_paid': 1,
        'paid_amount': 70000,
        'payment_method': 'Tunai / Cash',
        'cash_received': 100000,
        'change_amount': 30000,
      });

      expect(orderId, isPositive);

      final rows = await db.query('orders', where: 'id = ?', whereArgs: [orderId]);
      expect(rows.length, 1);
      expect(rows.first['total_amount'], 70000);
      expect(rows.first['paid_amount'], 70000);
      expect(rows.first['cash_received'], 100000);
      expect(rows.first['change_amount'], 30000);

      // Update payment
      await db.update(
        'orders',
        {
          'paid_amount': 70000,
          'is_paid': 1,
          'payment_method': 'Tunai / Cash',
          'cash_received': 70000,
          'change_amount': 0,
        },
        where: 'id = ?',
        whereArgs: [orderId],
      );

      final updatedRows = await db.query('orders', where: 'id = ?', whereArgs: [orderId]);
      expect(updatedRows.first['cash_received'], 70000);
      expect(updatedRows.first['change_amount'], 0);

      await db.close();
    });
  });

  group('WaReceiptHelper Formatting Tests', () {
    test('formatStatusBayar includes cash received and change when applicable', () {
      final statusWithChange = WaReceiptHelper.formatStatusBayar(
        isPaid: true,
        totalAmount: 70000,
        paidAmount: 70000,
        cashReceived: 100000,
        changeAmount: 30000,
      );
      expect(statusWithChange, 'LUNAS (Tunai: Rp 100.000, Kembali: Rp 30.000)');

      final statusExactCash = WaReceiptHelper.formatStatusBayar(
        isPaid: true,
        totalAmount: 70000,
        paidAmount: 70000,
        cashReceived: 70000,
        changeAmount: 0,
      );
      expect(statusExactCash, 'LUNAS');

      final statusDp = WaReceiptHelper.formatStatusBayar(
        isPaid: false,
        totalAmount: 100000,
        paidAmount: 40000,
        cashReceived: 40000,
        changeAmount: 0,
      );
      expect(statusDp, 'BELUM LUNAS (DP: Rp 40.000, Sisa: Rp 60.000)');

      final statusUnpaid = WaReceiptHelper.formatStatusBayar(
        isPaid: false,
        totalAmount: 100000,
        paidAmount: 0,
        cashReceived: 0,
        changeAmount: 0,
      );
      expect(statusUnpaid, 'BELUM LUNAS');
    });

    test('formatReceiptMessage replaces {bayar}, {tunai}, {kembali}, {kembalian} correctly', () {
      const template =
          'Total: {total}\n'
          'Bayar: {bayar}\n'
          'Kembalian: {kembalian}\n'
          'Status: {status}';

      final message = WaReceiptHelper.formatReceiptMessage(
        template: template,
        storeName: 'Smart Laundry',
        customerName: 'Ahmad',
        orderId: 999,
        orderDateFormatted: '27/10/2026',
        items: [
          {'item_name': 'Cuci Selimut', 'price': 70000, 'quantity': 1},
        ],
        totalAmount: 70000,
        paidAmount: 70000,
        isPaid: true,
        cashReceived: 100000,
        changeAmount: 30000,
      );

      expect(message, contains('Total: Rp 70.000'));
      expect(message, contains('Bayar: Rp 100.000'));
      expect(message, contains('Kembalian: Rp 30.000'));
      expect(message, contains('Status: LUNAS (Tunai: Rp 100.000, Kembali: Rp 30.000)'));
    });
  });
}
