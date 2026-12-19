import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:laundry_apps/database/models/database_helper.dart';
import 'package:laundry_apps/database/models/machine_model.dart';
import 'package:laundry_apps/services/machine_status_service.dart';

void main() {
  late Directory tempDir;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('laundry_machine_mapping_test_');
    DatabaseHelper.testDbPathOverride = p.join(tempDir.path, 'test_machine_mapping.db');
    await DatabaseHelper.resetForTesting();
  });

  tearDown(() async {
    await DatabaseHelper.resetForTesting();
    DatabaseHelper.testDbPathOverride = null;
    try {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    } catch (_) {
      // Best-effort temp cleanup on Windows when SQLite releases handle asynchronously.
    }
  });

  group('Machine Identity, Case-Insensitive Lookup & Sort Order Regression Tests', () {
    test('MachineStatusService.getMachineStateEntry matches mixed-case & sensor prefixes reliably', () {
      final svc = MachineStatusService.instance;
      svc.resetForTesting();

      svc.updateMachineStatusOptimistic(
        'MESIN_CUCI_1',
        status: 'unready',
        customerName: 'Budi',
        state: 'Running',
        runState: 'Washing',
        remainTime: '0:25',
      );

      final foundMixed = svc.getMachineStateEntry('Mesin cuci 1');
      expect(foundMixed, isNotNull);
      expect(foundMixed!['customer_name'], 'Budi');
      expect(foundMixed['run_state'], 'Washing');

      final foundSensor = svc.getMachineStateEntry('sensor.mesin_cuci_1');
      expect(foundSensor, isNotNull);
      expect(foundSensor!['customer_name'], 'Budi');

      // Priority booking clears cleanly regardless of spacing/casing/sensor prefix
      svc.setBookingPriority('  Mesin Cuci 1  ', durationSeconds: 300);
      expect(svc.isBookingPriorityActive('mesin_cuci_1'), isTrue);
      svc.clearBookingPriority('sensor.MESIN_CUCI_1');
      expect(svc.isBookingPriorityActive('Mesin Cuci 1'), isFalse);

      svc.resetForTesting();
    });

    test('DatabaseHelper insertMachine appends after global max sort_order and never flips explicit washers to pengering', () async {
      final db = await DatabaseHelper.instance.database;
      await db.delete('machines');

      final w1Id = await DatabaseHelper.instance.insertMachine(MachineModel(
        name: 'Mesin Cuci Kering 1',
        machineType: 'cuci',
        url: 'Mesin_Cuci_1',
        key: 'cuci',
        provider: 'lg_thinq',
        externalId: 'lg-washer-1',
        createdAt: DateTime.now(),
      ));
      final d1Id = await DatabaseHelper.instance.insertMachine(MachineModel(
        name: 'Pengering 1',
        machineType: 'pengering',
        url: 'Pengering_1',
        key: 'pengering',
        provider: 'tuya',
        externalId: 'tuya-dryer-1',
        createdAt: DateTime.now(),
      ));
      await DatabaseHelper.instance.reorderMachines([w1Id, d1Id]);

      // Inserting a new washer after reorder MUST get sort_order = 3 (> global max 2), NOT collide with Dryer 1!
      final w2Id = await DatabaseHelper.instance.insertMachine(MachineModel(
        name: 'Mesin Cuci 2',
        machineType: 'cuci',
        url: 'Mesin_Cuci_2',
        key: 'cuci',
        provider: 'lg_thinq',
        externalId: 'lg-washer-2',
        createdAt: DateTime.now(),
      ));

      final washers = await DatabaseHelper.instance.getAllMachines(type: 'cuci');
      final w2 = washers.firstWhere((m) => m.id == w2Id);
      expect(w2.sortOrder, 3, reason: 'new washer must append after global max sort_order=2');

      // Explicit washer whose name contains "Kering" MUST stay in type='cuci'!
      expect(washers.any((m) => m.id == w1Id && m.machineType == 'cuci'), isTrue);
    });

    test('MachineStatusService.normalizeLocalBackendUrl rewrites localhost/azima.local to IPv4 127.0.0.1', () {
      expect(
        MachineStatusService.normalizeLocalBackendUrl('http://localhost:5001/'),
        'http://127.0.0.1:5001/',
      );
      expect(
        MachineStatusService.normalizeLocalBackendUrl('http://LOCALHOST:5001'),
        'http://127.0.0.1:5001/',
      );
      expect(
        MachineStatusService.normalizeLocalBackendUrl('localhost:5001'),
        'http://127.0.0.1:5001/',
      );
      expect(
        MachineStatusService.normalizeLocalBackendUrl('azima.local:5001'),
        'http://127.0.0.1:5001/',
      );
      expect(
        MachineStatusService.normalizeLocalBackendUrl('127.0.0.1:5001'),
        'http://127.0.0.1:5001/',
      );
      expect(
        MachineStatusService.normalizeLocalBackendUrl('http://localhost:5001/api'),
        'http://127.0.0.1:5001/',
      );
      expect(
        MachineStatusService.normalizeLocalBackendUrl('http://azima.local:5001/'),
        'http://127.0.0.1:5001/',
      );
      expect(
        MachineStatusService.normalizeLocalBackendUrl('http://192.168.18.10:5001'),
        'http://192.168.18.10:5001/',
      );
      expect(
        MachineStatusService.normalizeLocalBackendUrl('http://192.168.18.10:5001/'),
        'http://192.168.18.10:5001/',
      );
      expect(
        MachineStatusService.normalizeLocalBackendUrl(''),
        'http://127.0.0.1:5001/',
      );
    });
  });
}
