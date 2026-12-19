import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:laundry_apps/database/models/database_helper.dart';
import 'package:laundry_apps/database/models/machine_model.dart';
import 'package:laundry_apps/database/models/order_model.dart';
import 'package:laundry_apps/services/machine_status_service.dart';

void main() {
  late Directory tempDir;
  HttpOverrides? previousOverrides;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    previousOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues({});
    tempDir = await Directory.systemTemp.createTemp('laundry_zero_double_');
    DatabaseHelper.testDbPathOverride = p.join(tempDir.path, 'test_zd.db');
    await DatabaseHelper.resetForTesting();
    MachineStatusService.instance.resetForTesting();
  });

  tearDown(() async {
    await DatabaseHelper.resetForTesting();
    DatabaseHelper.testDbPathOverride = null;
    MachineStatusService.instance.resetForTesting();
    HttpOverrides.global = previousOverrides;
    if (await tempDir.exists()) {
      try {
        await tempDir.delete(recursive: true);
      } catch (_) {}
    }
  });

  Future<int> _insertTestOrder(DatabaseHelper db, {required int qty, String itemName = 'Kering Reguler', String mType = 'pengering'}) async {
    final sqldb = await db.database;
    final txnItemId = await sqldb.insert('transactions', {
      'nama': itemName,
      'harga': 15000,
      'type': 0,
      'machine_type': mType,
      'created_at': DateTime.now().toIso8601String(),
    });
    return await db.insertOrder(
      Order(
        customerName: 'Pelanggan Uji',
        customerPhone: '+628123456789',
        orderDate: DateTime.now(),
        totalAmount: 15000 * qty,
        items: [
          OrderItem(
            itemId: txnItemId,
            itemName: itemName,
            quantity: qty,
            price: 15000,
            machineType: mType,
          ),
        ],
        status: 'Pending',
        userId: 1,
      ),
    );
  }

  group('Zero-Double DB Quota Reservation Tests', () {
    test('Blocks concurrent double start with Sended reservation, restores on cancel, and blocks after confirm', () async {
      final db = DatabaseHelper.instance;
      final m1Id = await db.insertMachine(MachineModel(
        name: 'Pengering 1',
        machineType: 'pengering',
        url: 'Pengering_1',
        key: 'tuya_1',
        createdAt: DateTime.now(),
      ));
      final m2Id = await db.insertMachine(MachineModel(
        name: 'Pengering 2',
        machineType: 'pengering',
        url: 'Pengering_2',
        key: 'tuya_2',
        createdAt: DateTime.now(),
      ));

      final orderId = await _insertTestOrder(db, qty: 1);

      // 1. First reservation acquires quota atomically in 'Sended' state
      final res1 = await db.reserveMachineUsageWithQuotaCheck(
        orderId: orderId,
        machineId: m1Id,
        machineName: 'Pengering 1',
        customerName: 'Pelanggan Uji',
        serviceCategory: 'pengering',
        startedAt: DateTime.now(),
      );
      expect(res1['ok'], isTrue);
      expect(res1['remainingAfter'], 0);
      final int historyId = res1['historyId'] as int;

      // Order must NOT be assigned yet before backend confirms
      final orderBeforeConfirm = await db.getOrder(orderId);
      expect(orderBeforeConfirm?.assignedMachineId, isNull);

      // 2. Concurrent 2nd attempt while #1 is 'Sended' must be rejected
      final resDup = await db.reserveMachineUsageWithQuotaCheck(
        orderId: orderId,
        machineId: m2Id,
        machineName: 'Pengering 2',
        customerName: 'Pelanggan Uji',
        serviceCategory: 'pengering',
        startedAt: DateTime.now(),
      );
      expect(resDup['ok'], isFalse);
      expect(resDup['used'], 1);
      expect(resDup['total'], 1);

      // 3. Backend failure -> cancelUsageById restores quota cleanly
      await db.cancelUsageById(historyId: historyId, reason: 'HTTP 502 Test');
      final resRetry = await db.reserveMachineUsageWithQuotaCheck(
        orderId: orderId,
        machineId: m2Id,
        machineName: 'Pengering 2',
        customerName: 'Pelanggan Uji',
        serviceCategory: 'pengering',
        startedAt: DateTime.now(),
      );
      expect(resRetry['ok'], isTrue);
      final int retryHistoryId = resRetry['historyId'] as int;

      // 4. Confirm usage -> upgrades 'Sended' to 'Success' & assigns machine
      await db.confirmReservedUsage(
        historyId: retryHistoryId,
        orderId: orderId,
        machineId: m2Id,
        startedAt: DateTime.now(),
        remainingAfter: resRetry['remainingAfter'] as int,
      );
      final orderAfterConfirm = await db.getOrder(orderId);
      expect(orderAfterConfirm?.assignedMachineId, m2Id);

      // 5. Attempting extra start after quota full must ALWAYS be blocked
      final resExtra = await db.reserveMachineUsageWithQuotaCheck(
        orderId: orderId,
        machineId: m1Id,
        machineName: 'Pengering 1',
        customerName: 'Pelanggan Uji',
        serviceCategory: 'pengering',
        startedAt: DateTime.now(),
      );
      expect(resExtra['ok'], isFalse);
    });
  });

  group('Zero-Double Service Locks & Split-Brain Recovery Tests', () {
    test('tryAcquireOperationLocks prevents duplicate machine and order processing locks', () {
      final svc = MachineStatusService.instance;
      expect(svc.tryAcquireOperationLocks(1, orderKey: '55_0'), isTrue);
      expect(svc.isActivating(1), isTrue);
      expect(svc.isOrderProcessing('55_0'), isTrue);

      // Duplicate tap on same machine OR same order on machine 2 must fail
      expect(svc.tryAcquireOperationLocks(1, orderKey: '56_0'), isFalse);
      expect(svc.tryAcquireOperationLocks(2, orderKey: '55_0'), isFalse);

      // Different machine + different order succeeds
      expect(svc.tryAcquireOperationLocks(2, orderKey: '56_0'), isTrue);

      svc.releaseOperationLocks(1, orderKey: '55_0');
      svc.releaseOperationLocks(2, orderKey: '56_0');
      expect(svc.tryAcquireOperationLocks(1, orderKey: '55_0'), isTrue);
    });

    test('startMachineMonitoring reports 409 conflict, SocketException timed_out, and verifyMachineOrderActiveOnServer confirms/rejects', () async {
      final svc = MachineStatusService.instance;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async => await server.close(force: true));

      Map<String, dynamic> serverStatusPayload = {
        'Pengering_1': {
          'status': 'unready',
          'customer_name': 'Siti',
          'order_id': 9001,
          'state': 'Ready',
          'run_state': 'Idle',
          'is_completed': false,
        }
      };

      server.listen((req) async {
        if (req.uri.path == '/api/machine/start' && req.method == 'POST') {
          req.response.statusCode = 409;
          req.response.headers.contentType = ContentType.json;
          req.response.write(json.encode({'error': 'Mesin dipakai Siti'}));
        } else {
          req.response.statusCode = 200;
          req.response.headers.contentType = ContentType.json;
          req.response.write(json.encode(serverStatusPayload));
        }
        await req.response.close();
      });

      svc.setUrlsForTesting('http://127.0.0.1:${server.port}');

      // 409 Conflict must return success: false (never consume quota)
      final conflictRes = await svc.startMachineMonitoring(
        entityId: 'Pengering_1',
        customerName: 'Budi',
        orderId: 9002,
      );
      expect(conflictRes['success'], isFalse);
      expect(conflictRes['status_code'], 409);

      // Split-brain verify: matching orderId active on server returns true; different orderId returns false
      expect(
        await svc.verifyMachineOrderActiveOnServer(
          'Pengering_1',
          orderId: 9001,
          customerName: 'Siti',
        ),
        isTrue,
      );
      expect(
        await svc.verifyMachineOrderActiveOnServer(
          'Pengering_1',
          orderId: 9002,
          customerName: 'Budi',
        ),
        isFalse,
      );

      // Completed session with matching order_id must NOT count as active start
      serverStatusPayload['Pengering_1']['is_completed'] = true;
      expect(
        await svc.verifyMachineOrderActiveOnServer(
          'Pengering_1',
          orderId: 9001,
          customerName: 'Siti',
        ),
        isFalse,
      );

      // Closed port triggers SocketException -> timed_out: true
      await server.close(force: true);
      final netErrRes = await svc.startMachineMonitoring(
        entityId: 'Pengering_1',
        customerName: 'Siti',
        orderId: 9001,
      );
      expect(netErrRes['success'], isFalse);
      expect(netErrRes['timed_out'], isTrue);
    });

    test('Optimistic finish keeps Budi cleared while another dryer starts Yanto, and clears stale release reason on new start', () {
      final svc = MachineStatusService.instance;

      // Initial server state: Budi finished/occupied on Pengering 2
      svc.applyFetchedDataForTesting({
        'Pengering_1': {
          'name': 'Pengering 1',
          'status': 'ready',
          'customer_name': null,
          'state': 'READY',
          'run_state': 'Idle',
          'last_release_reason': 'completed',
        },
        'Pengering_2': {
          'name': 'Pengering 2',
          'status': 'unready',
          'customer_name': 'Budi',
          'order_id': 101,
          'state': 'Running',
          'run_state': '45 Menit',
          'last_release_reason': '',
        },
      });

      // 1. Cashier finishes Budi on Pengering 2 (optimistic clear + 25s guard)
      svc.updateMachineStatusOptimistic(
        'Pengering 2',
        status: 'ready',
        customerName: '',
        customerPhone: '',
        state: 'Ready',
        runState: 'Idle',
        clearOrderId: true,
        remainTime: '--:--',
      );

      // 2. Cashier starts Yanto on Pengering 1 (clears stale last_release_reason too)
      svc.updateMachineStatusOptimistic(
        'Pengering 1',
        status: 'unready',
        customerName: 'Yanto',
        orderId: 102,
        state: 'Ready',
        runState: 'Idle',
      );
      expect(svc.states['Pengering_1']['customer_name'], 'Yanto');
      expect(svc.states['Pengering_1']['last_release_reason'], '');

      // 3. Even if a background GET / arrives before Pengering 2 finish completes,
      //    guarded snapshot MUST NOT resurrect Budi onto Pengering 2!
      svc.applyFetchedDataForTesting({
        'Pengering_1': {
          'name': 'Pengering 1',
          'status': 'unready',
          'customer_name': 'Yanto',
          'order_id': 102,
          'state': 'Running',
          'run_state': '45 Menit',
        },
        'Pengering_2': {
          'name': 'Pengering 2',
          'status': 'unready',
          'customer_name': 'Budi',
          'order_id': 101,
          'state': 'Running',
          'run_state': '1 Menit',
        },
      });

      expect(svc.states['Pengering_2']['customer_name'], '');
      expect(svc.states['Pengering_1']['customer_name'], 'Yanto');
    });

    test('verifyMachineOrderActiveOnServer waits for is_starting to settle and never confirms a failed start', () async {
      final svc = MachineStatusService.instance;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async => await server.close(force: true));

      int pollCount = 0;
      bool succeedOnSettle = false;

      server.listen((req) async {
        pollCount++;
        final Map<String, dynamic> payload;
        if (pollCount <= 2) {
          payload = {
            'Pengering_1': {
              'status': 'ready',
              'customer_name': null,
              'is_starting': true,
              'starting_order_id': 8801,
              'starting_customer_name': 'Monik',
              'state': 'READY',
              'run_state': 'Idle',
              'is_completed': false,
            }
          };
        } else if (succeedOnSettle) {
          payload = {
            'Pengering_1': {
              'status': 'unready',
              'customer_name': 'Monik',
              'order_id': 8801,
              'is_starting': false,
              'state': 'Running',
              'run_state': '45 Menit',
              'is_completed': false,
            }
          };
        } else {
          payload = {
            'Pengering_1': {
              'status': 'ready',
              'customer_name': null,
              'is_starting': false,
              'state': 'READY',
              'run_state': 'Idle',
              'is_completed': false,
            }
          };
        }
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType.json;
        req.response.write(json.encode(payload));
        await req.response.close();
      });

      svc.setUrlsForTesting('http://127.0.0.1:${server.port}');

      // Case 1: in-flight start fails on backend -> MUST return false (no phantom quota consumption!)
      pollCount = 0;
      succeedOnSettle = false;
      final failedRes = await svc.verifyMachineOrderActiveOnServer(
        'Pengering_1',
        orderId: 8801,
        customerName: 'Monik',
        maxStartingChecks: 5,
        pollInterval: const Duration(milliseconds: 15),
      );
      expect(failedRes, isFalse);
      expect(pollCount, 3);

      // Case 2: in-flight start succeeds on backend -> waits and returns true!
      pollCount = 0;
      succeedOnSettle = true;
      final okRes = await svc.verifyMachineOrderActiveOnServer(
        'Pengering_1',
        orderId: 8801,
        customerName: 'Monik',
        maxStartingChecks: 5,
        pollInterval: const Duration(milliseconds: 15),
      );
      expect(okRes, isTrue);
      expect(pollCount, 3);
    });

    test('replaceCustomer restores previous customer immediately on HTTP 502 (zero phantom UI name)', () async {
      final svc = MachineStatusService.instance;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async => await server.close(force: true));

      server.listen((req) async {
        if (req.uri.path == '/api/machine/replace' && req.method == 'POST') {
          req.response.statusCode = 502;
          req.response.headers.contentType = ContentType.json;
          req.response.write(json.encode({'error': 'Gagal menyalakan smartplug Tuya'}));
        } else {
          req.response.statusCode = 200;
          req.response.headers.contentType = ContentType.json;
          req.response.write(json.encode({
            'Pengering_1': {
              'status': 'unready',
              'customer_name': 'Budi',
              'order_id': 701,
              'state': 'Running',
              'run_state': '30 Menit',
              'is_completed': false,
            }
          }));
        }
        await req.response.close();
      });

      svc.setUrlsForTesting('http://127.0.0.1:${server.port}');
      svc.applyFetchedDataForTesting({
        'Pengering_1': {
          'status': 'unready',
          'customer_name': 'Budi',
          'order_id': 701,
          'state': 'Running',
          'run_state': '30 Menit',
          'is_completed': false,
        }
      });

      final res = await svc.replaceCustomer(
        entityId: 'Pengering_1',
        newCustomerName: 'Siti',
        newOrderId: 702,
        sendWaToPrevious: true,
      );
      expect(res['success'], isFalse);
      expect(res['status_code'], 502);
      expect(
        svc.states['Pengering_1']['customer_name'],
        'Budi',
        reason: 'Failed replace MUST immediately restore previous customer instead of showing phantom Siti',
      );
    });
  });
}
