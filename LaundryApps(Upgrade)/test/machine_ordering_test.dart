import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:laundry_apps/database/models/database_helper.dart';
import 'package:laundry_apps/database/models/machine_model.dart';
import 'package:laundry_apps/screens/machines/cuci_screen.dart';
import 'package:laundry_apps/screens/machines/pengering_screen.dart';
import 'package:laundry_apps/services/machine_status_service.dart';

void main() {
  late Directory tempDir;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    tempDir = await Directory.systemTemp.createTemp('laundry_machine_order_');
    DatabaseHelper.testDbPathOverride = p.join(tempDir.path, 'test_machine_order.db');
    await DatabaseHelper.resetForTesting();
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

  group('Machine ordering single source of truth (sort_order)', () {
    test('uninitialized sort_order=0 machines with out-of-order created_at sort naturally 1..N (not created_at DESC)', () async {
      final db = DatabaseHelper.instance;

      // Reproduce exact user DB timestamps (Mesin Cuci 6 added days later, Pengering 3 & 4 newer than 1 & 2)
      await db.insertMachine(MachineModel(
        name: 'Mesin Cuci 1',
        machineType: 'cuci',
        url: 'Mesin_Cuci_1',
        key: 'cuci',
        createdAt: DateTime.parse('2026-08-27T00:19:49.491378'),
      ));
      await db.insertMachine(MachineModel(
        name: 'Mesin Cuci 2',
        machineType: 'cuci',
        url: 'Mesin_Cuci_2',
        key: 'cuci',
        createdAt: DateTime.parse('2026-08-27T00:19:49.491378'),
      ));
      await db.insertMachine(MachineModel(
        name: 'Mesin Cuci 3',
        machineType: 'cuci',
        url: 'Mesin_Cuci_3',
        key: 'cuci',
        createdAt: DateTime.parse('2026-08-27T00:19:49.492380'),
      ));
      await db.insertMachine(MachineModel(
        name: 'Mesin Cuci 4',
        machineType: 'cuci',
        url: 'Mesin_Cuci_4',
        key: 'cuci',
        createdAt: DateTime.parse('2026-08-27T00:19:49.495886'),
      ));
      await db.insertMachine(MachineModel(
        name: 'Mesin Cuci 5',
        machineType: 'cuci',
        url: 'Mesin_Cuci_5',
        key: 'cuci',
        createdAt: DateTime.parse('2026-08-27T00:19:49.495886'),
      ));
      await db.insertMachine(MachineModel(
        name: 'Mesin Cuci 7',
        machineType: 'cuci',
        url: 'Mesin_Cuci_7',
        key: 'cuci',
        createdAt: DateTime.parse('2026-08-27T00:19:49.495886'),
      ));
      await db.insertMachine(MachineModel(
        name: 'Mesin Cuci 6',
        machineType: 'cuci',
        url: 'Mesin_Cuci_6',
        key: 'cuci',
        createdAt: DateTime.parse('2026-09-03T19:02:41.000000'),
      ));

      await db.insertMachine(MachineModel(
        name: 'Pengering 1',
        machineType: 'pengering',
        url: 'Pengering_1',
        key: 'pengering',
        createdAt: DateTime.parse('2026-08-27T00:19:49.500977'),
      ));
      await db.insertMachine(MachineModel(
        name: 'Pengering 2',
        machineType: 'pengering',
        url: 'Pengering_2',
        key: 'pengering',
        createdAt: DateTime.parse('2026-08-27T00:19:49.500977'),
      ));
      await db.insertMachine(MachineModel(
        name: 'Pengering 3',
        machineType: 'pengering',
        url: 'Pengering_3',
        key: 'pengering',
        createdAt: DateTime.parse('2026-08-27T00:19:49.501984'),
      ));
      await db.insertMachine(MachineModel(
        name: 'Pengering 4',
        machineType: 'pengering',
        url: 'Pengering_4',
        key: 'pengering',
        createdAt: DateTime.parse('2026-08-27T00:19:49.501984'),
      ));

      final washers = await db.getAllMachines(type: 'cuci');
      final dryers = await db.getAllMachines(type: 'pengering');

      expect(
        washers.map((m) => m.name).toList(),
        [
          'Mesin Cuci 1',
          'Mesin Cuci 2',
          'Mesin Cuci 3',
          'Mesin Cuci 4',
          'Mesin Cuci 5',
          'Mesin Cuci 6',
          'Mesin Cuci 7',
        ],
      );
      expect(
        dryers.map((m) => m.name).toList(),
        ['Pengering 1', 'Pengering 2', 'Pengering 3', 'Pengering 4'],
      );
    });

    test('custom reorderMachines strictly governs order and new machines append at end', () async {
      final db = DatabaseHelper.instance;
      final now = DateTime.now();

      final id1 = await db.insertMachine(MachineModel(name: 'Mesin Cuci 1', machineType: 'cuci', url: 'c1', key: 'cuci', createdAt: now));
      final id2 = await db.insertMachine(MachineModel(name: 'Mesin Cuci 2', machineType: 'cuci', url: 'c2', key: 'cuci', createdAt: now));
      final id3 = await db.insertMachine(MachineModel(name: 'Mesin Cuci 3', machineType: 'cuci', url: 'c3', key: 'cuci', createdAt: now));

      // Custom layout: 3, 1, 2
      await db.reorderMachines([id3, id1, id2]);
      var washers = await db.getAllMachines(type: 'cuci');
      expect(washers.map((m) => m.name).toList(), ['Mesin Cuci 3', 'Mesin Cuci 1', 'Mesin Cuci 2']);
      expect(washers.map((m) => m.sortOrder).toList(), [1, 2, 3]);

      // Adding a new machine appends at end (sortOrder=4), preserving custom 3, 1, 2 order
      await db.insertMachine(MachineModel(name: 'Mesin Cuci 4', machineType: 'cuci', url: 'c4', key: 'cuci', createdAt: now));
      washers = await db.getAllMachines(type: 'cuci');
      expect(washers.map((m) => m.name).toList(), ['Mesin Cuci 3', 'Mesin Cuci 1', 'Mesin Cuci 2', 'Mesin Cuci 4']);
      expect(washers.map((m) => m.sortOrder).toList(), [1, 2, 3, 4]);

      // Reorder by names (used by MesinCuciScreen/MesinPengeringScreen drag-and-drop)
      await db.reorderMachinesByNames('cuci', ['Mesin Cuci 2', 'Mesin Cuci 4', 'Mesin Cuci 1', 'Mesin Cuci 3']);
      washers = await db.getAllMachines(type: 'cuci');
      expect(washers.map((m) => m.name).toList(), ['Mesin Cuci 2', 'Mesin Cuci 4', 'Mesin Cuci 1', 'Mesin Cuci 3']);
    });
  });

  testWidgets('CuciContent and PengeringContent display cards in exact SQLite sort_order even if stale SharedPreferences exists', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    // Seed stale scrambled SharedPreferences that previously broke CuciContent ordering
    SharedPreferences.setMockInitialValues({
      'machines_order_cuci': ['Mesin Cuci 3', 'Mesin Cuci 1', 'Mesin Cuci 2'],
      'machines_order_pengering': ['Pengering 3', 'Pengering 1', 'Pengering 2'],
    });

    final db = DatabaseHelper.instance;
    final now = DateTime.now();

    await tester.runAsync(() async {
      final w1 = await db.insertMachine(MachineModel(name: 'Mesin Cuci 1', machineType: 'cuci', url: 'w1', key: 'cuci', createdAt: now));
      final w2 = await db.insertMachine(MachineModel(name: 'Mesin Cuci 2', machineType: 'cuci', url: 'w2', key: 'cuci', createdAt: now));
      final w3 = await db.insertMachine(MachineModel(name: 'Mesin Cuci 3', machineType: 'cuci', url: 'w3', key: 'cuci', createdAt: now));
      await db.reorderMachines([w1, w2, w3]);

      final d1 = await db.insertMachine(MachineModel(name: 'Pengering 1', machineType: 'pengering', url: 'd1', key: 'pengering', createdAt: now));
      final d2 = await db.insertMachine(MachineModel(name: 'Pengering 2', machineType: 'pengering', url: 'd2', key: 'pengering', createdAt: now));
      final d3 = await db.insertMachine(MachineModel(name: 'Pengering 3', machineType: 'pengering', url: 'd3', key: 'pengering', createdAt: now));
      await db.reorderMachines([d1, d2, d3]);
    });

    // 1. Verify CuciContent grid renders left-to-right: Mesin Cuci 1 < Mesin Cuci 2 < Mesin Cuci 3
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: CuciContent(items: 3, title: 'Mesin Cuci')),
      ),
    );
    for (int i = 0; i < 30; i++) {
      await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
      if (find.text('Mesin Cuci 1').evaluate().isNotEmpty &&
          find.text('Mesin Cuci 2').evaluate().isNotEmpty &&
          find.text('Mesin Cuci 3').evaluate().isNotEmpty) {
        break;
      }
    }

    final c1Pos = tester.getTopLeft(find.text('Mesin Cuci 1').first);
    final c2Pos = tester.getTopLeft(find.text('Mesin Cuci 2').first);
    final c3Pos = tester.getTopLeft(find.text('Mesin Cuci 3').first);
    expect(c1Pos.dx < c2Pos.dx, isTrue, reason: 'Mesin Cuci 1 must appear before Mesin Cuci 2');
    expect(c2Pos.dx < c3Pos.dx, isTrue, reason: 'Mesin Cuci 2 must appear before Mesin Cuci 3');

    // 2. Verify PengeringContent grid renders left-to-right: Pengering 1 < Pengering 2 < Pengering 3
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: PengeringContent(items: 3, title: 'Mesin Pengering')),
      ),
    );
    for (int i = 0; i < 30; i++) {
      await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
      if (find.text('Pengering 1').evaluate().isNotEmpty &&
          find.text('Pengering 2').evaluate().isNotEmpty &&
          find.text('Pengering 3').evaluate().isNotEmpty) {
        break;
      }
    }

    final d1Pos = tester.getTopLeft(find.text('Pengering 1').first);
    final d2Pos = tester.getTopLeft(find.text('Pengering 2').first);
    final d3Pos = tester.getTopLeft(find.text('Pengering 3').first);
    expect(d1Pos.dx < d2Pos.dx, isTrue, reason: 'Pengering 1 must appear before Pengering 2');
    expect(d2Pos.dx < d3Pos.dx, isTrue, reason: 'Pengering 2 must appear before Pengering 3');
  });
}
