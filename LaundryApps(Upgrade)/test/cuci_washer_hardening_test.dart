import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:laundry_apps/database/models/database_helper.dart';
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
    tempDir = await Directory.systemTemp.createTemp('laundry_cuci_hardening_');
    DatabaseHelper.testDbPathOverride = p.join(tempDir.path, 'test_cuci.db');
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

  group('Washer Queue Item Classification & Quota Hardening', () {
    test('isWashOrderItem rejects toko/stok/gosok/sabun items containing "cuci"', () {
      expect(
        DatabaseHelper.isWashOrderItem(OrderItem(
          itemId: 1,
          itemName: 'Cuci Reguler 7kg',
          quantity: 1,
          price: 10000,
          machineType: 'cuci',
        )),
        isTrue,
      );
      expect(
        DatabaseHelper.isWashOrderItem(OrderItem(
          itemId: 2,
          itemName: 'Paket Komplit',
          quantity: 1,
          price: 20000,
          machineType: 'paket_cuci_kering',
        )),
        isTrue,
      );
      expect(
        DatabaseHelper.isWashOrderItem(OrderItem(
          itemId: 3,
          itemName: 'Sabun Cuci Piring',
          quantity: 1,
          price: 5000,
          machineType: 'toko',
        )),
        isFalse,
      );
      expect(
        DatabaseHelper.isWashOrderItem(OrderItem(
          itemId: 4,
          itemName: 'Deterjen Cuci Cair',
          quantity: 1,
          price: 8000,
          machineType: null,
        )),
        isFalse,
      );
      expect(
        DatabaseHelper.isWashOrderItem(OrderItem(
          itemId: 5,
          itemName: 'Gosok Saja (Cuci Sendiri)',
          quantity: 1,
          price: 7000,
          machineType: 'gosok',
        )),
        isFalse,
      );
      expect(
        DatabaseHelper.isWashOrderItem(OrderItem(
          itemId: 6,
          itemName: 'Cuci Basah Legacy',
          quantity: 1,
          price: 10000,
          machineType: null,
        )),
        isTrue,
      );
    });

    test('computeOrderQuotaInTxn handles REAL/double quantities and legacy machines.key="cuci"', () async {
      final db = DatabaseHelper.instance;
      final sqldb = await db.database;
      final now = DateTime.now().toIso8601String();

      final washTxnId = await sqldb.insert('transactions', {
        'nama': 'Cuci Express',
        'harga': 12000,
        'type': 0,
        'machine_type': 'cuci',
        'created_at': now,
      });
      final soapTxnId = await sqldb.insert('transactions', {
        'nama': 'Sabun Cuci Cair',
        'harga': 5000,
        'type': 0,
        'machine_type': 'toko',
        'created_at': now,
      });

      final orderId = await sqldb.insert('orders', {
        'customer_name': 'Budi',
        'customer_phone': '081234567890',
        'order_date': now,
        'total_amount': 29000,
        'status': 'Pending',
        'user_id': 1,
      });

      // Insert fractional REAL quantity (1.5 -> ceil 2) and retail item that MUST be ignored
      await sqldb.insert('order_items', {
        'order_id': orderId,
        'item_id': washTxnId,
        'item_name': 'Cuci Express',
        'quantity': 1.5,
        'price': 12000,
      });
      await sqldb.insert('order_items', {
        'order_id': orderId,
        'item_id': soapTxnId,
        'item_name': 'Sabun Cuci Cair',
        'quantity': 2.0,
        'price': 5000,
      });

      // Legacy machine row with empty machine_type but key='cuci' and custom name without 'cuci'
      final legacyMachineId = await sqldb.insert('machines', {
        'name': 'LG Front Load #1',
        'url': 'LG_Front_Load_1',
        'key': 'cuci',
        'machine_type': '',
        'created_at': now,
      });
      await sqldb.insert('machine_usage_history', {
        'order_id': orderId,
        'machine_id': legacyMachineId,
        'machine_name': 'LG Front Load #1',
        'customer_name': 'Budi',
        'status': 'Success',
        'started_at': now,
        'created_at': now,
      });

      final quota = await sqldb.transaction((txn) async {
        return await db.computeOrderQuotaInTxn(txn, orderId);
      });

      expect(quota['washTotal'], 2, reason: '1.5 REAL quantity ceils to 2; retail soap excluded');
      expect(quota['dryTotal'], 0);
      expect(quota['washUsed'], 1, reason: 'legacy key=cuci machine must be counted');
    });
  });

  group('MachineStatusService Connectivity & Booking-Only Stop Guard', () {
    test('isThinqKnownOffline is false before first check and reflects connectivity state afterwards', () {
      final svc = MachineStatusService.instance;
      expect(svc.hasConnectivityChecked, isFalse);
      expect(svc.isThinqKnownOffline, isFalse);

      svc.setConnectivityForTesting(checked: true, internetOk: false, thinqOk: false);
      expect(svc.isThinqKnownOffline, isTrue);

      svc.setConnectivityForTesting(checked: true, internetOk: true, thinqOk: true);
      expect(svc.isThinqKnownOffline, isFalse);
    });

    test('stopMachineMonitoring(onlyIfBooking: true) preserves running state on HTTP 409 and clears on HTTP 200', () async {
      final svc = MachineStatusService.instance;
      Map<String, dynamic>? lastPayload;
      int nextStatusCode = 409;

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async => await server.close(force: true));

      server.listen((HttpRequest req) async {
        if (req.uri.path == '/api/machine/stop') {
          final bodyStr = await utf8.decoder.bind(req).join();
          lastPayload = json.decode(bodyStr) as Map<String, dynamic>;
          req.response.statusCode = nextStatusCode;
          req.response.headers.contentType = ContentType.json;
          if (nextStatusCode == 409) {
            req.response.write(json.encode({
              'error': 'Mesin sudah mulai berjalan secara fisik',
              'already_running': true,
            }));
          } else {
            req.response.write(json.encode({'message': 'Stopped'}));
          }
          await req.response.close();
          return;
        }
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType.json;
        req.response.write(json.encode({}));
        await req.response.close();
      });

      svc.setUrlsForTesting('http://127.0.0.1:${server.port}');
      svc.updateMachineStatusOptimistic(
        'Mesin Cuci 1',
        status: 'unready',
        customerName: 'Budi',
        state: 'Running',
        runState: 'Washing',
        remainTime: '0:35',
        guardOptimistic: false,
      );
      svc.registerActiveBooking(
        machineName: 'Mesin Cuci 1',
        machineId: 1,
        customerName: 'Budi',
        orderId: 501,
      );

      // 1. Server rejects with HTTP 409 (physical wash already started)
      final res409 = await svc.stopMachineMonitoring(
        entityId: 'Mesin Cuci 1',
        onlyIfBooking: true,
      );
      expect(lastPayload?['only_if_booking'], isTrue);
      expect(res409['success'], isFalse);
      expect(res409['status_code'], 409);
      expect(res409['already_running'], isTrue);
      // Local state MUST NOT have been wiped to Ready/Idle!
      expect(svc.states['Mesin_Cuci_1']?['run_state'], 'Washing');
      expect(svc.states['Mesin_Cuci_1']?['customer_name'], 'Budi');

      // 2. Server approves HTTP 200 when genuinely still in booking window
      nextStatusCode = 200;
      final res200 = await svc.stopMachineMonitoring(
        entityId: 'Mesin Cuci 1',
        onlyIfBooking: true,
      );
      expect(res200['success'], isTrue);
      expect(svc.states['Mesin_Cuci_1']?['status'], 'ready');
      expect(svc.states['Mesin_Cuci_1']?['customer_name'], '');
      expect(svc.activeBookings, isEmpty);
    });

    test('replaceCustomer preserves previous booking & snapshot on HTTP 409, and supports already-running & offline optimistic states', () async {
      final svc = MachineStatusService.instance;
      int nextCode = 409;
      String nextMessage = 'OK';

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async => await server.close(force: true));

      server.listen((HttpRequest req) async {
        if (req.uri.path == '/api/machine/replace' || req.uri.path == '/api/machine/start') {
          await utf8.decoder.bind(req).join();
          req.response.statusCode = nextCode;
          req.response.headers.contentType = ContentType.json;
          if (nextCode == 200) {
            req.response.write(json.encode({'message': nextMessage}));
          } else {
            req.response.write(json.encode({'error': 'Duplicate rapid replace blocked'}));
          }
          await req.response.close();
          return;
        }
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType.json;
        req.response.write(json.encode({}));
        await req.response.close();
      });

      svc.setUrlsForTesting('http://127.0.0.1:${server.port}');
      // Machine ALREADY physically running (0:35) with Budi
      svc.updateMachineStatusOptimistic(
        'Mesin Cuci 1',
        status: 'unready',
        customerName: 'Budi',
        state: 'Running',
        runState: 'Washing',
        remainTime: '0:35',
        orderId: 701,
        guardOptimistic: false,
      );
      svc.registerActiveBooking(
        machineName: 'Mesin Cuci 1',
        machineId: 1,
        customerName: 'Budi',
        orderId: 701,
      );
      expect(
        MachineStatusService.isSnapshotRunningLiveCycle(
          Map<String, dynamic>.from(svc.states['Mesin_Cuci_1'] as Map),
        ),
        isTrue,
      );

      // 1. Server rejects with HTTP 409 -> Budi's state AND activeBooking MUST remain intact!
      final res409 = await svc.replaceCustomer(
        entityId: 'Mesin Cuci 1',
        newCustomerName: 'Yanto',
        newOrderId: 702,
        sendWaToPrevious: false,
        durationMinutes: 5,
      );
      expect(res409['success'], isFalse);
      expect(res409['status_code'], 409);
      expect(svc.states['Mesin_Cuci_1']?['customer_name'], 'Budi');
      expect(svc.states['Mesin_Cuci_1']?['run_state'], 'Washing');
      expect(svc.activeBookings['mesin_cuci_1']?['customerName'], 'Budi');

      // 2. Server approves HTTP 200 on already-running washer -> preserves Running/Washing 0:35 for Yanto (no BOOKING flash!)
      nextCode = 200;
      final res200 = await svc.replaceCustomer(
        entityId: 'Mesin Cuci 1',
        newCustomerName: 'Yanto',
        newOrderId: 702,
        sendWaToPrevious: false,
        durationMinutes: 5,
      );
      expect(res200['success'], isTrue);
      expect(svc.states['Mesin_Cuci_1']?['customer_name'], 'Yanto');
      expect(svc.states['Mesin_Cuci_1']?['state'], 'Running');
      expect(svc.states['Mesin_Cuci_1']?['run_state'], 'Washing');
      expect(svc.states['Mesin_Cuci_1']?['remain_time'], '0:35');
      expect(svc.activeBookings, isEmpty);

      // 3. Manual/offline start (durationMinutes: 0) optimistically shows Running (Offline), never Ready/Idle!
      final resManual = await svc.startMachineMonitoring(
        entityId: 'Mesin Cuci Manual',
        customerName: 'Siti',
        orderId: 703,
        durationMinutes: 0,
      );
      expect(resManual['success'], isTrue);
      expect(svc.states['Mesin_Cuci_Manual']?['state'], 'Running');
      expect(svc.states['Mesin_Cuci_Manual']?['run_state'], 'Running (Offline)');
    });
  });
}
