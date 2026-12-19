import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:laundry_apps/database/models/database_helper.dart';
import 'package:laundry_apps/database/models/db_encryption_helper.dart';
import 'package:laundry_apps/database/models/machine_model.dart';
import 'package:laundry_apps/database/models/order_model.dart';
import 'package:laundry_apps/database/models/transaction_model.dart';
import 'package:laundry_apps/services/machine_status_service.dart';

void main() {
  late Directory tempDir;
  late String testDbPath;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('laundry_wa_fixes_');
    testDbPath = '${tempDir.path}${Platform.pathSeparator}test_laundry.db';
    await DatabaseHelper.resetForTesting();
    DatabaseHelper.testDbPathOverride = testDbPath;
    MachineStatusService.instance.resetForTesting();
  });

  tearDown(() async {
    await DatabaseHelper.resetForTesting();
    DatabaseHelper.testDbPathOverride = null;
    MachineStatusService.instance.resetForTesting();
    if (await tempDir.exists()) {
      try {
        await tempDir.delete(recursive: true);
      } catch (_) {}
    }
  });

  group('DatabaseHelper machine & WA fixes', () {
    test('updateOrderMachineAssignment keeps previous paket_cuci_kering order Proses while dryer is still pending', () async {
      final dbHelper = DatabaseHelper.instance;
      final now = DateTime.now();

      // Seed machines
      final washerId = await dbHelper.insertMachine(MachineModel(
        name: 'Mesin Cuci 1',
        url: 'dev-w1',
        key: 'cuci',
        machineType: 'cuci',
        createdAt: now,
      ));
      await dbHelper.insertMachine(MachineModel(
        name: 'Pengering 1',
        url: 'dev-d1',
        key: 'pengering',
        machineType: 'pengering',
        createdAt: now,
      ));

      // Seed transactions
      final paketTxId = await dbHelper.insertTransaction(TransactionModel(
        nama: 'Paket Cuci Kering',
        harga: 18000,
        type: TransactionType.item,
        machineType: 'paket_cuci_kering',
        createdAt: now,
      ));
      final cuciOnlyTxId = await dbHelper.insertTransaction(TransactionModel(
        nama: 'Cuci Reguler',
        harga: 10000,
        type: TransactionType.item,
        machineType: 'cuci',
        createdAt: now,
      ));

      // Nota #1: Paket Cuci Kering (1 wash + 1 dry)
      final order1Id = await dbHelper.insertOrder(Order(
        customerName: 'Budi',
        customerPhone: '+6281234567890',
        orderDate: now,
        totalAmount: 18000,
        status: 'Proses',
        userId: 1,
        isPaid: true,
        paidAmount: 18000,
        paymentMethod: 'cash',
        items: [
          OrderItem(
            itemId: paketTxId,
            itemName: 'Paket Cuci Kering',
            quantity: 1,
            price: 18000,
            machineType: 'paket_cuci_kering',
          ),
        ],
      ));

      // Record wash usage & assign Washer 1 to Nota #1
      await dbHelper.recordMachineUsage(
        orderId: order1Id,
        machineId: washerId,
        machineName: 'Mesin Cuci 1',
        customerName: 'Budi',
        startedAt: now,
      );
      await dbHelper.updateOrderMachineAssignment(order1Id, washerId, now);

      // Nota #2: Cuci Reguler assigned to the SAME Washer 1 after Nota #1 finishes washing
      final order2Id = await dbHelper.insertOrder(Order(
        customerName: 'Siti',
        customerPhone: '+6281987654321',
        orderDate: now,
        totalAmount: 10000,
        status: 'Proses',
        userId: 1,
        isPaid: true,
        paidAmount: 10000,
        paymentMethod: 'cash',
        items: [
          OrderItem(
            itemId: cuciOnlyTxId,
            itemName: 'Cuci Reguler',
            quantity: 1,
            price: 10000,
            machineType: 'cuci',
          ),
        ],
      ));
      await dbHelper.recordMachineUsage(
        orderId: order2Id,
        machineId: washerId,
        machineName: 'Mesin Cuci 1',
        customerName: 'Siti',
        startedAt: now,
      );
      await dbHelper.updateOrderMachineAssignment(order2Id, washerId, now);

      // Nota #1 MUST still be 'Proses' (NOT 'Finished') because its dryer cycle is still pending!
      final reloadedOrder1 = await dbHelper.getOrder(order1Id);
      expect(reloadedOrder1?.status, 'Proses');

      // Now Nota #3 takes Washer 1 after Nota #2 (which ONLY had 1x Cuci and already ran it)
      final order3Id = await dbHelper.insertOrder(Order(
        customerName: 'Andi',
        customerPhone: '+6281111112222',
        orderDate: now,
        totalAmount: 10000,
        status: 'Proses',
        userId: 1,
        isPaid: true,
        paidAmount: 10000,
        paymentMethod: 'cash',
        items: [
          OrderItem(
            itemId: cuciOnlyTxId,
            itemName: 'Cuci Reguler',
            quantity: 1,
            price: 10000,
            machineType: 'cuci',
          ),
        ],
      ));
      await dbHelper.recordMachineUsage(
        orderId: order3Id,
        machineId: washerId,
        machineName: 'Mesin Cuci 1',
        customerName: 'Andi',
        startedAt: now,
      );
      await dbHelper.updateOrderMachineAssignment(order3Id, washerId, now);

      // Nota #2 had all cycles fulfilled -> CAN be marked 'Finished', while Nota #1 still stays 'Proses'
      final reloadedOrder2 = await dbHelper.getOrder(order2Id);
      expect(reloadedOrder2?.status, 'Finished');
      final reloadedOrder1Again = await dbHelper.getOrder(order1Id);
      expect(reloadedOrder1Again?.status, 'Proses');
    });

    test('cancelLatestUsageForMachine with explicit orderId only cancels the target nota when same customer has 2 notas', () async {
      final dbHelper = DatabaseHelper.instance;
      final now = DateTime.now();

      final washerId = await dbHelper.insertMachine(MachineModel(
        name: 'Mesin Cuci 1',
        url: 'dev-w1',
        key: 'cuci',
        machineType: 'cuci',
        createdAt: now,
      ));

      // Same customer 'Budi' has 2 separate notas used on Washer 1
      await dbHelper.recordMachineUsage(
        orderId: 101,
        machineId: washerId,
        machineName: 'Mesin Cuci 1',
        customerName: 'Budi',
        startedAt: now.subtract(const Duration(minutes: 45)),
        status: 'Success',
      );
      await dbHelper.recordMachineUsage(
        orderId: 102,
        machineId: washerId,
        machineName: 'Mesin Cuci 1',
        customerName: 'Budi',
        startedAt: now,
        status: 'Success',
      );

      // Cancel booking specifically for Nota #101 -> Nota #102 must remain 'Success'!
      final cancelled = await dbHelper.cancelLatestUsageForMachine(
        machineId: washerId,
        customerName: 'Budi',
        orderId: 101,
      );
      expect(cancelled, 1);

      final db = await dbHelper.database;
      final rows = await db.query('machine_usage_history', orderBy: 'order_id ASC');
      expect(rows.length, 2);
      expect(rows[0]['order_id'], 101);
      expect(rows[0]['status'], 'Cancelled');
      expect(rows[1]['order_id'], 102);
      expect(rows[1]['status'], 'Success');
    });

    test('updateOrderCustomerPhone formats safely, rejects invalid numbers, and encrypts in SQLite', () async {
      final dbHelper = DatabaseHelper.instance;
      final now = DateTime.now();
      final cuciTxId = await dbHelper.insertTransaction(TransactionModel(
        nama: 'Cuci Reguler',
        harga: 10000,
        type: TransactionType.item,
        machineType: 'cuci',
        createdAt: now,
      ));

      final orderId = await dbHelper.insertOrder(Order(
        customerName: 'Walkin',
        customerPhone: '',
        orderDate: now,
        totalAmount: 10000,
        status: 'Proses',
        userId: 1,
        isPaid: true,
        paidAmount: 10000,
        paymentMethod: 'cash',
        items: [
          OrderItem(
            itemId: cuciTxId,
            itemName: 'Cuci Reguler',
            quantity: 1,
            price: 10000,
            machineType: 'cuci',
          ),
        ],
      ));

      // Short/dummy input like '8' or '' must be rejected
      expect(await dbHelper.updateOrderCustomerPhone(orderId, '8'), '');
      expect(await dbHelper.updateOrderCustomerPhone(orderId, '   '), '');

      // Accidental leading '0' or '+620...' must collapse cleanly to '+628...'
      final saved = await dbHelper.updateOrderCustomerPhone(orderId, '+6208123456789');
      expect(saved, '+628123456789');

      // Verify raw column in SQLite is encrypted (NOT plaintext) and decrypts properly
      final db = await dbHelper.database;
      final rawRows = await db.query('orders', columns: ['customer_phone'], where: 'id = ?', whereArgs: [orderId]);
      final rawStored = rawRows.first['customer_phone'].toString();
      expect(rawStored, isNot('+628123456789'));
      expect(DbEncryptionHelper.decrypt(rawStored), '+628123456789');

      // Check isOrderWaCompletionSent helper
      expect(await dbHelper.isOrderWaCompletionSent(orderId), false);
      await db.update('orders', {'wa_completion_sent': 1}, where: 'id = ?', whereArgs: [orderId]);
      expect(await dbHelper.isOrderWaCompletionSent(orderId), true);
    });

    test('normalizePhone and formatPhoneForStorage collapse accidental 620 prefix', () {
      expect(DatabaseHelper.normalizePhone('+6208123456789'), '628123456789');
      expect(DatabaseHelper.normalizePhone('6208123456789'), '628123456789');
      expect(DatabaseHelper.normalizePhone('+628'), '');
      expect(DatabaseHelper.formatPhoneForStorage('+6208123456789'), '+628123456789');
      expect(DatabaseHelper.formatPhoneForStorage('08123456789'), '+628123456789');
    });
  });

  group('MachineStatusService concurrency & centralized booking fixes', () {
    test('activeBookings stores single canonical key across space/underscore/sensor variants', () {
      final svc = MachineStatusService.instance;
      svc.registerActiveBooking(
        machineName: 'Mesin Cuci 1',
        machineId: 10,
        customerName: 'Budi',
        orderId: 55,
      );
      expect(svc.activeBookings.length, 1);
      expect(svc.activeBookings.containsKey('mesin_cuci_1'), true);
      expect(svc.activeBookings['mesin_cuci_1']?['orderId'], 55);

      svc.clearActiveBooking('sensor.Mesin_Cuci_1');
      expect(svc.activeBookings.isEmpty, true);
    });

    test('optimistic mutation resets wa_sent/is_completed and blocks stale pre-mutation fetch', () {
      final svc = MachineStatusService.instance;

      // Initial state from backend: Pelanggan Lama completed & WA sent
      svc.applyFetchedDataForTesting({
        'sensor.Mesin_Cuci_1': {
          'name': 'Mesin Cuci 1',
          'status': 'ready',
          'state': 'Ready',
          'run_state': 'Completed',
          'customer_name': 'Pelanggan Lama',
          'customer_phone': '+628111111111',
          'order_id': 1,
          'wa_sent': true,
          'is_completed': true,
        },
      });
      expect(svc.states['Mesin_Cuci_1']['wa_sent'], true);

      // Simulate an in-flight GET starting right BEFORE user taps Replace Customer
      final staleEpoch = svc.currentMutationEpochForTesting;

      // User replaces customer -> optimistic update resets wa_sent & is_completed and sets order_id=2
      svc.updateMachineStatusOptimistic(
        'Mesin Cuci 1',
        status: 'unready',
        customerName: 'Pelanggan Baru',
        customerPhone: '+628222222222',
        state: 'Ready',
        runState: 'Idle',
        waSent: false,
        isCompleted: false,
        orderId: 2,
      );
      expect(svc.states['Mesin_Cuci_1']['customer_name'], 'Pelanggan Baru');
      expect(svc.states['Mesin_Cuci_1']['wa_sent'], false);
      expect(svc.states['Mesin_Cuci_1']['is_completed'], false);
      expect(svc.states['Mesin_Cuci_1']['order_id'], 2);

      // Stale GET returns with old customer -> MUST be discarded!
      svc.applyFetchedDataForTesting({
        'sensor.Mesin_Cuci_1': {
          'name': 'Mesin Cuci 1',
          'status': 'ready',
          'state': 'Ready',
          'run_state': 'Completed',
          'customer_name': 'Pelanggan Lama',
          'order_id': 1,
          'wa_sent': true,
        },
      }, fetchEpoch: staleEpoch);
      expect(svc.states['Mesin_Cuci_1']['customer_name'], 'Pelanggan Baru');
      expect(svc.states['Mesin_Cuci_1']['wa_sent'], false);

      // Even a GET started AFTER mutationEpoch but BEFORE HTTP POST finishes respects the optimistic guard!
      svc.applyFetchedDataForTesting({
        'sensor.Mesin_Cuci_1': {
          'name': 'Mesin Cuci 1',
          'status': 'ready',
          'state': 'Ready',
          'run_state': 'Completed',
          'customer_name': 'Pelanggan Lama',
          'order_id': 1,
          'wa_sent': true,
        },
        'sensor.Mesin_Cuci_2': {
          'name': 'Mesin Cuci 2',
          'status': 'ready',
          'state': 'Ready',
          'run_state': 'Idle',
          'customer_name': '',
        },
      }, fetchEpoch: svc.currentMutationEpochForTesting);
      // Mesin_Cuci_1 keeps guarded optimistic state while Mesin_Cuci_2 updates normally!
      expect(svc.states['Mesin_Cuci_1']['customer_name'], 'Pelanggan Baru');
      expect(svc.states['Mesin_Cuci_2']['run_state'], 'Idle');
    });

    test('completed machine with last_release_reason=completed is never mistaken for expired booking', () async {
      final dbHelper = DatabaseHelper.instance;
      final now = DateTime.now();

      final washerId = await dbHelper.insertMachine(MachineModel(
        name: 'Mesin Cuci 1',
        url: '',
        key: 'Mesin_Cuci_1',
        machineType: 'cuci',
        createdAt: now,
      ));
      final cuciTxId = await dbHelper.insertTransaction(TransactionModel(
        nama: 'Cuci Reguler',
        harga: 10000,
        type: TransactionType.item,
        machineType: 'cuci',
        createdAt: now,
      ));
      final orderId = await dbHelper.insertOrder(Order(
        customerName: 'Tono',
        customerPhone: '+6281355556666',
        orderDate: now,
        totalAmount: 10000,
        status: 'Proses',
        userId: 1,
        isPaid: true,
        paidAmount: 10000,
        paymentMethod: 'cash',
        items: [
          OrderItem(
            itemId: cuciTxId,
            itemName: 'Cuci Reguler',
            quantity: 1,
            price: 10000,
            machineType: 'cuci',
          ),
        ],
      ));
      await dbHelper.recordMachineUsage(
        orderId: orderId,
        machineId: washerId,
        machineName: 'Mesin Cuci 1',
        customerName: 'Tono',
        startedAt: now,
      );

      final svc = MachineStatusService.instance;
      svc.registerActiveBooking(
        machineName: 'Mesin Cuci 1',
        machineId: washerId,
        customerName: 'Tono',
        orderId: orderId,
      );

      // Simulate backend completing & auto-releasing Tono while user was on another tab
      svc.applyFetchedDataForTesting({
        'sensor.Mesin_Cuci_1': {
          'name': 'Mesin Cuci 1',
          'status': 'ready',
          'state': 'Ready',
          'run_state': 'Completed',
          'is_completed': true,
          'customer_name': '',
          'order_id': null,
          'last_release_reason': 'completed',
        },
      });

      final entry = svc.states['Mesin_Cuci_1'] as Map;
      final releaseReason = (entry['last_release_reason'] ?? '').toString().toLowerCase();
      final isCompleted = entry['is_completed'] == true ||
          entry['run_state'].toString().toLowerCase() == 'completed';

      // Guard condition from _checkExpiredBookings must see completion and NOT call cancelLatestUsageForMachine
      expect(isCompleted || releaseReason == 'completed', true);
      final db = await dbHelper.database;
      final rows = await db.query('machine_usage_history', where: 'order_id = ?', whereArgs: [orderId]);
      expect(rows.first['status'], 'Success');
    });

    test('singleton reconciliation clears activeBookings on running/completed polls even while screen unmounted, keeping genuine booking_expired', () {
      final svc = MachineStatusService.instance;

      svc.registerActiveBooking(machineName: 'Mesin Cuci 1', machineId: 1, customerName: 'A', orderId: 10);
      svc.registerActiveBooking(machineName: 'Mesin Cuci 2', machineId: 2, customerName: 'B', orderId: 11);
      svc.registerActiveBooking(machineName: 'Mesin Cuci 3', machineId: 3, customerName: 'C', orderId: 12);
      svc.setBookingPriority('Mesin Cuci 1', durationSeconds: 300);
      svc.setBookingPriority('Mesin Cuci 2', durationSeconds: 300);

      svc.applyFetchedDataForTesting({
        'sensor.Mesin_Cuci_1': {
          'name': 'Mesin Cuci 1',
          'state': 'Running',
          'run_state': 'Washing',
          'status': 'unready',
          'customer_name': 'A',
          'order_id': 10,
          'wa_sent': false,
          'is_completed': false,
        },
        'sensor.Mesin_Cuci_2': {
          'name': 'Mesin Cuci 2',
          'state': 'Ready',
          'run_state': 'Completed',
          'status': 'ready',
          'customer_name': '',
          'order_id': null,
          'wa_sent': false,
          'is_completed': true,
          'last_release_reason': 'completed',
        },
        'sensor.Mesin_Cuci_3': {
          'name': 'Mesin Cuci 3',
          'state': 'Ready',
          'run_state': 'Idle',
          'status': 'ready',
          'customer_name': '',
          'order_id': null,
          'wa_sent': false,
          'is_completed': false,
          'last_release_reason': 'booking_expired',
        },
      });

      expect(svc.activeBookings.containsKey('mesin_cuci_1'), false);
      expect(svc.isBookingPriorityActive('Mesin Cuci 1'), false);
      expect(svc.activeBookings.containsKey('mesin_cuci_2'), false);
      expect(svc.isBookingPriorityActive('Mesin Cuci 2'), false);
      expect(svc.activeBookings.containsKey('mesin_cuci_3'), true);

      expect(MachineStatusService.isEntryRunning({'state': 'Ready', 'run_state': 'Unknown'}), false);
      expect(MachineStatusService.isEntryRunning({'state': 'Ready', 'run_state': 'Completed'}), false);
      expect(MachineStatusService.isEntryRunning({'state': 'Running', 'run_state': 'Pause'}), false);
      expect(MachineStatusService.isEntryRunning({'state': 'Running', 'run_state': 'Washing'}), true);
      expect(MachineStatusService.isEntryRunning({'state': 'Ready', 'run_state': 'Detecting'}), true);
    });
  });
}
