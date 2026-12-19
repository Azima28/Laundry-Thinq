import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:laundry_apps/database/models/customer_model.dart';
import 'package:laundry_apps/database/models/database_helper.dart';
import 'package:laundry_apps/database/models/order_model.dart';
import 'package:laundry_apps/screens/orders/pesan.dart';
import 'package:laundry_apps/screens/orders/pesan_gosok.dart';
import 'package:laundry_apps/screens/orders/receipt_screen.dart';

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
    tempDir = await Directory.systemTemp.createTemp('laundry_pos_widget_test_');
    DatabaseHelper.testDbPathOverride = p.join(tempDir.path, 'test_pos.db');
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
      // Best-effort cleanup on Windows when SQLite releases handles asynchronously.
    }
  });

  Future<void> pumpRealAsync(WidgetTester tester, {int millis = 150}) async {
    await tester.runAsync(() => Future.delayed(Duration(milliseconds: millis)));
    await tester.pump();
  }

  testWidgets('POS right panel Tab & Enter traverse tub fields to cash input, checkout shows cash & change on ReceiptScreen', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final dbHelper = DatabaseHelper.instance;
    late int budiId;

    await tester.runAsync(() async {
      final db = await dbHelper.database;
      await db.insert('transactions', {
        'nama': 'Cuci Kiloan',
        'harga': 35000,
        'stock': 100,
        'is_unlimited_stock': 1,
        'type': 0,
        'machine_type': 'cuci',
        'earn_loyalty': 1,
        'created_at': DateTime.now().toIso8601String(),
      });
      budiId = await dbHelper.insertCustomer(
        Customer(
          name: 'Budi',
          phone: '+628123456789',
          createdAt: DateTime.now(),
        ).toMap(),
      );
    });

    await tester.pumpWidget(
      const MaterialApp(
        home: PesanPage(),
      ),
    );
    await pumpRealAsync(tester, millis: 250);
    await tester.pumpAndSettle();

    // 1. Select customer Budi via Picker
    await tester.tap(find.text('Pilih (+)'));
    await pumpRealAsync(tester, millis: 150);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Budi').last);
    await pumpRealAsync(tester, millis: 200);
    await tester.pumpAndSettle();

    // 2. Add 2x Cuci Kiloan (Total Rp 70.000)
    await tester.tap(find.text('Cuci Kiloan').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cuci Kiloan').first);
    await tester.pumpAndSettle();

    expect(find.text('Cuci 1'), findsOneWidget);
    expect(find.text('Cuci 2'), findsOneWidget);

    final tubFields = find.byWidgetPredicate(
      (w) => w is TextField && w.decoration?.hintText == 'Misal: 8 kg...',
    );
    expect(tubFields, findsNWidgets(2));

    // 3. Focus first tub weight field, type '8 kg', press Tab -> must focus second tub weight field
    await tester.tap(tubFields.at(0));
    await tester.pumpAndSettle();
    await tester.enterText(tubFields.at(0), '8 kg');
    await tester.pump();

    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();

    final secondFieldEditable = tester.widget<EditableText>(
      find.descendant(of: tubFields.at(1), matching: find.byType(EditableText)),
    );
    expect(secondFieldEditable.focusNode.hasFocus, isTrue);

    // 4. Type '7 kg' in second tub field, press Tab -> must jump straight to cash input field
    await tester.enterText(tubFields.at(1), '7 kg');
    await tester.pump();

    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();

    final cashField = find.byWidgetPredicate(
      (w) => w is TextField && w.decoration?.hintText == '0',
    );
    expect(cashField, findsOneWidget);
    final cashEditable = tester.widget<EditableText>(
      find.descendant(of: cashField, matching: find.byType(EditableText)),
    );
    expect(cashEditable.focusNode.hasFocus, isTrue);

    // Also test Enter traversal from tub 1 -> tub 2 -> cash
    await tester.tap(tubFields.at(0));
    await tester.pumpAndSettle();
    await tester.testTextInput.receiveAction(TextInputAction.next);
    await tester.pumpAndSettle();
    expect(secondFieldEditable.focusNode.hasFocus, isTrue);

    await tester.testTextInput.receiveAction(TextInputAction.next);
    await tester.pumpAndSettle();
    expect(cashEditable.focusNode.hasFocus, isTrue);

    // 5. Enter 100000 cash received and press Enter (done) to submit checkout
    await tester.enterText(cashField, '100000');
    await tester.pumpAndSettle();
    expect(find.textContaining('30.000'), findsWidgets);

    await tester.testTextInput.receiveAction(TextInputAction.done);
    for (int i = 0; i < 30; i++) {
      await pumpRealAsync(tester, millis: 100);
      if (find.byType(ReceiptScreen).evaluate().isNotEmpty) break;
    }
    await pumpRealAsync(tester, millis: 200);
    await tester.pumpAndSettle();

    // 6. Verify navigation to ReceiptScreen with cash & change displayed
    expect(find.byType(ReceiptScreen), findsOneWidget);
    expect(find.text('Uang Bayar'), findsOneWidget);
    expect(find.text('Rp 100.000'), findsOneWidget);
    expect(find.text('Uang Kembalian'), findsOneWidget);
    expect(find.text('Rp 30.000'), findsOneWidget);

    // 7. Verify SQLite persisted cash_received, change_amount, and customer_id accurately
    late List<Order> orders;
    await tester.runAsync(() async {
      orders = await dbHelper.getAllOrders();
    });
    expect(orders.length, 1);
    expect(orders.first.customerId, budiId);
    expect(orders.first.totalAmount, 70000);
    expect(orders.first.paidAmount, 70000);
    expect(orders.first.cashReceived, 100000);
    expect(orders.first.changeAmount, 30000);
  });

  testWidgets('ReceiptScreen displays Uang Bayar and Uang Kembalian consistently for QRIS payments', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final qrisOrder = Order(
      id: 77,
      customerId: -1,
      customerName: 'Pelanggan QRIS',
      orderDate: DateTime(2026, 11, 20, 10, 0),
      totalAmount: 50000,
      paidAmount: 50000,
      isPaid: true,
      status: 'Proses',
      userId: 1,
      paymentMethod: 'QRIS Dinamis',
      cashReceived: 0,
      changeAmount: 0,
      items: [
        OrderItem(itemId: 1, itemName: 'Cuci Kiloan', quantity: 1, price: 50000),
      ],
    );

    await tester.pumpWidget(
      MaterialApp(
        home: ReceiptScreen(
          order: qrisOrder,
          isPaid: true,
          paymentMethod: 'QRIS Dinamis',
          paidAmount: 50000,
          autoPrint: false,
        ),
      ),
    );
    await pumpRealAsync(tester, millis: 150);
    await tester.pumpAndSettle();

    expect(find.text('Uang Bayar'), findsOneWidget);
    expect(find.text('Uang Kembalian'), findsOneWidget);
    expect(find.text('Rp 0'), findsWidgets);
    expect(find.text('LUNAS'), findsWidgets);

    // Allow ReceiptScreen initState async DB lookups to settle before tearDown deletes tempDir.
    await tester.pumpWidget(const SizedBox.shrink());
    await pumpRealAsync(tester, millis: 250);
  });

  testWidgets('PesanGosokPage at 1280x800 renders cleanly and saves cashReceived/changeAmount/customerId', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final dbHelper = DatabaseHelper.instance;
    late int sariId;
    await tester.runAsync(() async {
      final db = await dbHelper.database;
      await db.insert('transactions', {
        'nama': 'Setrika Uap Reguler',
        'harga': 6000,
        'stock': 100,
        'is_unlimited_stock': 1,
        'type': 0,
        'machine_type': 'gosok',
        'earn_loyalty': 0,
        'created_at': DateTime.now().toIso8601String(),
      });
      sariId = await dbHelper.insertCustomer(
        Customer(
          name: 'Sari',
          phone: '+6281333444555',
          createdAt: DateTime.now(),
        ).toMap(),
      );
    });

    await tester.pumpWidget(
      const MaterialApp(
        home: PesanGosokPage(),
      ),
    );
    for (int i = 0; i < 30; i++) {
      await pumpRealAsync(tester, millis: 100);
      if (find.byType(CircularProgressIndicator).evaluate().isEmpty &&
          find.text('Setrika Uap Reguler').evaluate().isNotEmpty) {
        break;
      }
    }
    await tester.pumpAndSettle();

    // Select Sari
    await tester.tap(find.text('Pilih (+)'));
    await pumpRealAsync(tester, millis: 150);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Sari').last);
    await pumpRealAsync(tester, millis: 200);
    await tester.pumpAndSettle();

    // Tap product card 4x => 2.0 Kg => Rp 12.000
    for (int i = 0; i < 4; i++) {
      await tester.tap(find.text('Setrika Uap Reguler').first);
      await tester.pump();
    }
    await tester.pumpAndSettle();

    // Enter Rp 20.000 cash -> change Rp 8.000, submit via Enter
    final cashField = find.byWidgetPredicate(
      (w) => w is TextField && w.decoration?.hintText == '0',
    );
    await tester.tap(cashField);
    await tester.pumpAndSettle();
    await tester.enterText(cashField, '20000');
    await tester.pumpAndSettle();
    await tester.testTextInput.receiveAction(TextInputAction.done);

    for (int i = 0; i < 30; i++) {
      await pumpRealAsync(tester, millis: 100);
      if (find.byType(ReceiptScreen).evaluate().isNotEmpty) break;
    }
    await pumpRealAsync(tester, millis: 200);
    await tester.pumpAndSettle();

    expect(find.byType(ReceiptScreen), findsOneWidget);
    expect(find.text('Uang Bayar'), findsOneWidget);
    expect(find.text('Rp 20.000'), findsOneWidget);
    expect(find.text('Uang Kembalian'), findsOneWidget);
    expect(find.text('Rp 8.000'), findsOneWidget);

    late List<Order> orders;
    await tester.runAsync(() async {
      orders = await dbHelper.getAllOrders();
    });
    expect(orders.length, 1);
    expect(orders.first.customerId, sariId);
    expect(orders.first.totalAmount, 12000);
    expect(orders.first.cashReceived, 20000);
    expect(orders.first.changeAmount, 8000);
  });
}
