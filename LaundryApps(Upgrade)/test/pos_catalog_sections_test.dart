import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:laundry_apps/database/models/database_helper.dart';
import 'package:laundry_apps/screens/orders/pesan.dart';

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
      'pos_auto_print_receipt': false,
      'pos_auto_send_wa': false,
      'user_id': 1,
      'user_name': 'Kasir Test',
      'biz_name': 'Smart Laundry Test',
    });
    tempDir = await Directory.systemTemp.createTemp('laundry_pos_catalog_test_');
    DatabaseHelper.testDbPathOverride = p.join(tempDir.path, 'test_catalog.db');
    await DatabaseHelper.resetForTesting();
  });

  tearDown(() async {
    await DatabaseHelper.resetForTesting();
    DatabaseHelper.testDbPathOverride = null;
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  Future<void> pumpRealAsync(WidgetTester tester, {int millis = 150}) async {
    await tester.runAsync(() => Future.delayed(Duration(milliseconds: millis)));
    await tester.pump();
  }

  testWidgets('POS Semua tab groups Layanan Cuci, Layanan Kering, Paket Kombo, Layanan Setrika, and Produk with compact cards', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1366, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final dbHelper = DatabaseHelper.instance;
    final nowIso = DateTime.now().toIso8601String();

    await tester.runAsync(() async {
      final db = await dbHelper.database;
      await db.insert('transactions', {
        'nama': 'Cuci Kiloan',
        'harga': 70000,
        'stock': 100,
        'is_unlimited_stock': 1,
        'type': 0,
        'machine_type': 'cuci',
        'earn_loyalty': 1,
        'created_at': nowIso,
      });
      await db.insert('transactions', {
        'nama': 'kering',
        'harga': 15000,
        'stock': 100,
        'is_unlimited_stock': 1,
        'type': 0,
        'machine_type': 'pengering',
        'earn_loyalty': 0,
        'created_at': nowIso,
      });
      await db.insert('transactions', {
        'nama': 'Paket Cuci Lipat',
        'harga': 30000,
        'stock': 100,
        'is_unlimited_stock': 1,
        'type': 0,
        'machine_type': 'paket_cuci_kering',
        'earn_loyalty': 1,
        'created_at': nowIso,
      });
      await db.insert('transactions', {
        'nama': 'Setrika Uap',
        'harga': 8000,
        'stock': 100,
        'is_unlimited_stock': 1,
        'type': 0,
        'machine_type': 'gosok',
        'earn_loyalty': 0,
        'created_at': nowIso,
      });
      await db.insert('transactions', {
        'nama': 'sabun',
        'harga': 5000,
        'stock': 15,
        'is_unlimited_stock': 0,
        'type': 1,
        'machine_type': null,
        'earn_loyalty': 0,
        'created_at': nowIso,
      });
    });

    await tester.pumpWidget(
      const MaterialApp(
        home: PesanPage(),
      ),
    );
    await pumpRealAsync(tester, millis: 250);
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);

    // 1. All 5 sub-section headers render in clean vertical order on "Semua" tab
    final cuciHeader = find.text('Layanan Cuci');
    final keringHeader = find.text('Layanan Kering');
    final paketHeader = find.text('Paket Kombo');
    final setrikaHeader = find.text('Layanan Setrika');
    final produkHeader = find.text('Produk');

    expect(cuciHeader, findsOneWidget);
    expect(keringHeader, findsOneWidget);
    expect(paketHeader, findsOneWidget);
    expect(setrikaHeader, findsOneWidget);
    expect(produkHeader, findsOneWidget);

    final cuciY = tester.getTopLeft(cuciHeader).dy;
    final keringY = tester.getTopLeft(keringHeader).dy;
    final paketY = tester.getTopLeft(paketHeader).dy;
    final setrikaY = tester.getTopLeft(setrikaHeader).dy;
    final produkY = tester.getTopLeft(produkHeader).dy;

    expect(cuciY, lessThan(keringY));
    expect(keringY, lessThan(paketY));
    expect(paketY, lessThan(setrikaY));
    expect(setrikaY, lessThan(produkY));

    // 2. Compact card sizing check (<= 112px height, far smaller than old ~177px cards)
    final cuciCardInkWell = find.ancestor(
      of: find.text('Cuci Kiloan'),
      matching: find.byType(InkWell),
    ).first;
    final cardSize = tester.getSize(cuciCardInkWell);
    expect(cardSize.height, lessThanOrEqualTo(112));
    expect(find.text('15 unit'), findsOneWidget);

    // 3. Clicking cards still adds items cleanly to cart
    await tester.tap(find.text('Cuci Kiloan').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('kering').first);
    await tester.pumpAndSettle();
    expect(find.text('Rp 85.000'), findsWidgets);

    // 4. Switching to "Cuci (1)" filter hides grouped section headers & non-cuci items
    await tester.tap(find.text('Cuci (1)'));
    await tester.pumpAndSettle();
    expect(find.text('Layanan Cuci'), findsNothing);
    expect(find.text('Layanan Kering'), findsNothing);
    expect(find.text('Produk'), findsNothing);
    expect(find.text('Cuci Kiloan'), findsWidgets);

    // 5. Back to Semua + search "sabun" shows ONLY Produk section
    await tester.tap(find.text('Semua (5)'));
    await tester.pumpAndSettle();
    final searchField = find.byWidgetPredicate(
      (w) => w is TextField && (w.decoration?.hintText?.contains('Cari') ?? false),
    );
    await tester.enterText(searchField, 'sabun');
    await tester.pumpAndSettle();
    expect(find.text('Produk'), findsOneWidget);
    expect(find.text('Layanan Cuci'), findsNothing);
    expect(find.text('Layanan Kering'), findsNothing);
    expect(
      find.descendant(of: find.byType(CustomScrollView), matching: find.text('sabun')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await pumpRealAsync(tester, millis: 100);
  });
}
