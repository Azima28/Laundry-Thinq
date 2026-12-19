import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:laundry_apps/database/models/database_helper.dart';
import 'package:laundry_apps/database/models/order_model.dart';
import 'package:laundry_apps/screens/admin/printer_settings_screen.dart';
import 'package:laundry_apps/screens/orders/receipt_screen.dart';
import 'package:laundry_apps/utils/receipt_payment_helper.dart';
import 'package:laundry_apps/utils/wa_receipt_helper.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  late Directory tempDir;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({
      'biz_name': 'Azima Laundry',
      'biz_address': 'Jl. Raya Utama No. 8',
      'biz_phone': '08123456789',
      'biz_footer': 'Terima kasih!',
    });
    tempDir = await Directory.systemTemp.createTemp('laundry_nota_disp_test_');
    DatabaseHelper.testDbPathOverride = p.join(tempDir.path, 'test_nota.db');
    await DatabaseHelper.resetForTesting();
    await DatabaseHelper.instance.database;
  });

  tearDown(() async {
    await DatabaseHelper.resetForTesting();
    DatabaseHelper.testDbPathOverride = null;
    if (await tempDir.exists()) {
      try {
        await tempDir.delete(recursive: true);
      } on FileSystemException {
        // Windows sqflite_common_ffi isolate may hold the temp file handle briefly
      }
    }
  });

  group('ReceiptPaymentHelper & Nota Display Tests', () {
    test('summarizes Tunai+Change, Tunai Exact, QRIS, DP, and Belum Bayar accurately', () {
      final tunaiChange = ReceiptPaymentHelper.summarize(
        totalAmount: 38000,
        paidAmount: 38000,
        isPaid: true,
        cashReceived: 50000,
        changeAmount: 12000,
      );
      expect(tunaiChange.uangBayar, 50000);
      expect(tunaiChange.uangKembalian, 12000);
      expect(tunaiChange.sisaTagihan, 0);

      final tunaiExact = ReceiptPaymentHelper.summarize(
        totalAmount: 38000,
        paidAmount: 38000,
        isPaid: true,
        cashReceived: 38000,
        changeAmount: 0,
      );
      expect(tunaiExact.uangBayar, 38000);
      expect(tunaiExact.uangKembalian, 0);

      final qris = ReceiptPaymentHelper.summarize(
        totalAmount: 45000,
        paidAmount: 45000,
        isPaid: true,
      );
      expect(qris.uangBayar, 45000);
      expect(qris.uangKembalian, 0);

      final dpOrder = ReceiptPaymentHelper.summarize(
        totalAmount: 50000,
        paidAmount: 20000,
        isPaid: false,
        cashReceived: 20000,
      );
      expect(dpOrder.uangBayar, 20000);
      expect(dpOrder.uangKembalian, 0);
      expect(dpOrder.sisaTagihan, 30000);
    });

    test('resolveSettlementOrder preserves DP + settlement cash & calculates change', () {
      final dpOrder = Order(
        id: 10,
        customerName: 'Dewi',
        orderDate: DateTime(2026, 12, 13),
        totalAmount: 50000,
        paidAmount: 20000,
        cashReceived: 20000,
        changeAmount: 0,
        isPaid: false,
        status: 'Proses',
        paymentMethod: 'Bayar Setengah',
        items: const [],
        userId: 1,
      );

      final settled = ReceiptPaymentHelper.resolveSettlementOrder(
        order: dpOrder,
        inputAmount: 50000,
        selectedMethod: 'cash',
      );

      expect(settled.isPaid, true);
      expect(settled.paidAmount, 50000);
      expect(settled.cashReceived, 70000);
      expect(settled.changeAmount, 20000);
    });

    test('WaReceiptHelper defaultFullTemplate and sample preview include Uang Bayar and Uang Kembalian', () {
      final sample = WaReceiptHelper.formatSampleReceipt(
        template: WaReceiptHelper.defaultFullTemplate,
        storeName: 'Azima Laundry',
      );
      expect(sample, contains('*TOTAL TAGIHAN:* *Rp 38.000*'));
      expect(sample, contains('*UANG BAYAR:* *Rp 50.000*'));
      expect(sample, contains('*UANG KEMBALIAN:* *Rp 12.000*'));
      expect(sample, contains('*STATUS PEMBAYARAN:* *LUNAS*'));
    });

    testWidgets('ReceiptScreen always shows Uang Bayar & Uang Kembalian for exact cash', (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final order = Order(
        id: 88,
        customerName: 'Rina',
        orderDate: DateTime(2026, 12, 13, 10, 0),
        totalAmount: 38000,
        paidAmount: 38000,
        cashReceived: 38000,
        changeAmount: 0,
        isPaid: true,
        status: 'Proses',
        paymentMethod: 'cash',
        items: [
          OrderItem(itemId: 1, itemName: 'Cuci Kiloan', quantity: 1, price: 38000),
        ],
        userId: 1,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: ReceiptScreen(
            order: order,
            isPaid: true,
            paymentMethod: 'cash',
            paidAmount: 38000,
            autoPrint: false,
          ),
        ),
      );
      await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 200)));
      await tester.pumpAndSettle();

      expect(find.text('Uang Bayar'), findsOneWidget);
      expect(find.text('Uang Kembalian'), findsOneWidget);
      expect(find.text('Rp 38.000'), findsWidgets);
      expect(find.text('Rp 0'), findsWidgets);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 200)));
    });

    testWidgets('PrinterSettingsScreen displays live nota preview with Uang Bayar & Uang Kembalian', (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: PrinterSettingsScreen(),
          ),
        ),
      );
      await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 120)));
      await tester.pumpAndSettle();

      expect(find.text('Preview Hasil Nota Kasir (58 mm)'), findsOneWidget);
      expect(find.text('Uang Bayar:'), findsOneWidget);
      expect(find.text('Rp 50.000'), findsOneWidget);
      expect(find.text('Uang Kembalian:'), findsOneWidget);
      expect(find.text('Rp 12.000'), findsOneWidget);
    });
  });
}
