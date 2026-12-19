import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:laundry_apps/database/models/customer_model.dart';
import 'package:laundry_apps/database/models/database_helper.dart';
import 'package:laundry_apps/database/models/order_model.dart';
import 'package:laundry_apps/screens/customers/customer_screen.dart';
import 'package:laundry_apps/utils/revenue_lock_manager.dart';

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
      'user_id': 1,
    });
    RevenueLockManager.instance.reset();
    tempDir = await Directory.systemTemp.createTemp('laundry_cust_ui_test_');
    DatabaseHelper.testDbPathOverride = p.join(tempDir.path, 'test_cust_ui.db');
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

  Future<void> waitUntil(
    WidgetTester tester,
    bool Function() condition, {
    int maxSteps = 50,
  }) async {
    for (int i = 0; i < maxSteps; i++) {
      await pumpRealAsync(tester, millis: 100);
      if (condition()) break;
    }
    await tester.pumpAndSettle();
  }

  testWidgets('CustomerScreen: delete customer with coupons -> re-add same phone starts with 0 coupons, edit phone isolation & blocks duplicate phone', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final dbHelper = DatabaseHelper.instance;
    await tester.runAsync(() async {
      final custId = await dbHelper.insertCustomer(
        Customer(
          name: 'Andi',
          phone: '+628123456789',
          createdAt: DateTime.now(),
        ).toMap(),
      );
      for (int i = 0; i < 4; i++) {
        await dbHelper.insertOrder(
          Order(
            customerId: custId,
            customerName: 'Andi',
            customerPhone: '+628123456789',
            orderDate: DateTime.now(),
            totalAmount: 10000,
            paidAmount: 10000,
            isPaid: true,
            status: 'Proses',
            userId: 1,
            items: [
              OrderItem(
                itemId: 1,
                itemName: 'Cuci Kiloan',
                quantity: 1,
                price: 10000,
                machineType: 'cuci',
                earnLoyalty: true,
              ),
            ],
          ),
        );
      }
    });

    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: CustomerScreen()),
      ),
    );
    await waitUntil(
      tester,
      () =>
          find.byType(CircularProgressIndicator).evaluate().isEmpty &&
          find.text('Andi').evaluate().isNotEmpty,
    );

    // 1. Select Andi -> verify 4/5 Kupon & 4 Nota Terdata
    await tester.tap(find.text('Andi').first);
    await waitUntil(tester, () => find.text('4 / 5 Kupon').evaluate().isNotEmpty);

    expect(find.text('4 / 5 Kupon'), findsOneWidget);
    expect(find.text('4 Nota Terdata'), findsOneWidget);

    // 2. Delete Andi
    final deleteBtn = find.text('Hapus Pelanggan');
    await tester.ensureVisible(deleteBtn);
    await tester.tap(deleteBtn);
    await tester.pumpAndSettle();

    await tester.tap(find.text('Hapus Sekarang'));
    await waitUntil(
      tester,
      () =>
          find.byType(CircularProgressIndicator).evaluate().isEmpty &&
          find.text('Andi').evaluate().isEmpty,
    );

    expect(find.text('Andi'), findsNothing);

    // 3. Re-add customer Budi with SAME phone 08123456789
    await tester.tap(find.text('Pelanggan Baru'));
    await tester.pumpAndSettle();

    final nameField = find.byWidgetPredicate(
      (w) => w is TextField && w.decoration?.hintText == 'Misal: Anton Rahardjo',
    );
    final phoneField = find.byWidgetPredicate(
      (w) => w is TextField && w.decoration?.hintText == '81234567890',
    );
    await tester.enterText(nameField, 'Budi');
    await tester.enterText(phoneField, '08123456789');
    await tester.pumpAndSettle();

    await tester.tap(find.text('Simpan Pelanggan'));
    await waitUntil(
      tester,
      () =>
          find.text('Tambah Pelanggan Baru').evaluate().isEmpty &&
          find.byType(CircularProgressIndicator).evaluate().isEmpty &&
          find.text('Budi').evaluate().isNotEmpty,
    );

    // 4. Select Budi -> must have 0 / 5 Kupon and 0 Nota Terdata!
    await tester.tap(find.text('Budi').first);
    await waitUntil(tester, () => find.text('0 / 5 Kupon').evaluate().isNotEmpty);

    expect(find.text('0 / 5 Kupon'), findsOneWidget);
    expect(find.text('0 Nota Terdata'), findsOneWidget);
    expect(find.text('Belum Ada Riwayat Transaksi'), findsOneWidget);

    // 5. Try adding Cici with the same active phone 08123456789 -> must block duplicate!
    await tester.tap(find.text('Pelanggan Baru'));
    await tester.pumpAndSettle();

    await tester.enterText(nameField, 'Cici');
    await tester.enterText(phoneField, '08123456789');
    await pumpRealAsync(tester, millis: 200);
    await tester.pumpAndSettle();

    expect(find.text('Nomor ini sudah dipakai "Budi"!'), findsOneWidget);

    await tester.tap(find.text('Simpan Pelanggan'));
    await waitUntil(tester, () {
      final btn = tester.widget<ElevatedButton>(
        find.widgetWithText(ElevatedButton, 'Simpan Pelanggan'),
      );
      return btn.onPressed != null;
    });

    // Dialog must remain open (blocked)
    expect(find.text('Tambah Pelanggan Baru'), findsOneWidget);
    expect(find.text('Nomor ini sudah dipakai "Budi"!'), findsOneWidget);
    await tester.tap(find.text('Batal'));
    await tester.pumpAndSettle();
    expect(find.text('Cici'), findsNothing);

    // 6. Edit Budi's phone to +628999999999, then add Doni with old phone 08123456789
    final editBtn = find.text('Ubah Profil');
    await tester.ensureVisible(editBtn);
    await tester.tap(editBtn);
    await tester.pumpAndSettle();

    await tester.enterText(phoneField, '08999999999');
    await tester.pumpAndSettle();

    await tester.tap(find.text('Simpan Pelanggan'));
    await waitUntil(
      tester,
      () =>
          find.text('Edit Profil Pelanggan').evaluate().isEmpty &&
          find.byType(CircularProgressIndicator).evaluate().isEmpty &&
          find.text('+628999999999').evaluate().isNotEmpty,
    );

    // Now old phone 08123456789 is free -> add Doni with 08123456789
    await tester.tap(find.text('Pelanggan Baru'));
    await tester.pumpAndSettle();

    await tester.enterText(nameField, 'Doni');
    await tester.enterText(phoneField, '08123456789');
    await tester.pumpAndSettle();

    await tester.tap(find.text('Simpan Pelanggan'));
    await waitUntil(
      tester,
      () =>
          find.text('Tambah Pelanggan Baru').evaluate().isEmpty &&
          find.byType(CircularProgressIndicator).evaluate().isEmpty &&
          find.text('Doni').evaluate().isNotEmpty,
    );

    await tester.tap(find.text('Doni').first);
    await waitUntil(tester, () => find.text('0 / 5 Kupon').evaluate().isNotEmpty);
    expect(find.text('0 / 5 Kupon'), findsOneWidget);
    expect(find.text('0 Nota Terdata'), findsOneWidget);
  });
}
