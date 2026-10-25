import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('Booking Cancellation & Queue Rollback Tests (Case 2)', () {
    test('Cancelling an unstarted booking changes machine_usage_history to Cancelled and restores queue quantity', () async {
      final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);

      // Create machine_usage_history table
      await db.execute('''
        CREATE TABLE machine_usage_history (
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
      ''');

      // 1. Initial State: Order #100 has 2 cuci total.
      const int totalWashQty = 2;

      // When cashier assigns Washer 1 to Order #100 for Fulan:
      await db.insert('machine_usage_history', {
        'order_id': 100,
        'machine_id': 1,
        'machine_name': 'Mesin_Cuci_1',
        'customer_name': 'Fulan',
        'status': 'Success',
        'started_at': DateTime.now().toIso8601String(),
        'created_at': DateTime.now().toIso8601String(),
      });

      // Query active queue count before rollback:
      var usageResult = await db.rawQuery(
        "SELECT COUNT(*) as cnt FROM machine_usage_history WHERE order_id = ? AND (status = 'Success' OR status = 'Bypass Clear')",
        [100],
      );
      int usedQty = usageResult[0]['cnt'] as int;
      expect(usedQty, 1);
      int remainingQty = totalWashQty - usedQty;
      expect(remainingQty, 1); // 1 wash remains in queue while washer 1 is booked

      // 2. Case 2: Machine never started physically, booking is cancelled / expired.
      // Call cancel logic:
      final rows = await db.query(
        'machine_usage_history',
        where: 'machine_id = ? AND (status = "Success" OR status = "Sended") AND customer_name = ?',
        whereArgs: [1, 'Fulan'],
        orderBy: 'id DESC',
        limit: 1,
      );
      expect(rows.isNotEmpty, true);

      final historyId = rows.first['id'] as int;
      await db.update(
        'machine_usage_history',
        {'status': 'Cancelled', 'error_message': 'Booking expired atau dibatalkan kasir'},
        where: 'id = ?',
        whereArgs: [historyId],
      );

      // 3. Verify queue count after rollback:
      usageResult = await db.rawQuery(
        "SELECT COUNT(*) as cnt FROM machine_usage_history WHERE order_id = ? AND (status = 'Success' OR status = 'Bypass Clear')",
        [100],
      );
      usedQty = usageResult[0]['cnt'] as int;
      expect(usedQty, 0); // Usage dropped back to 0!
      remainingQty = totalWashQty - usedQty;
      expect(remainingQty, 2); // Both washes are back in the active cashier queue!

      await db.close();
    });
  });
}
