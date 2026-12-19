import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/intl.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:laundry_apps/database/models/database_helper.dart';
import 'package:laundry_apps/database/models/machine_model.dart';
import 'package:laundry_apps/database/models/order_model.dart';
import 'package:laundry_apps/database/models/transaction_model.dart';
import 'package:laundry_apps/screens/history/global_history_screen.dart';
import 'package:laundry_apps/utils/history_search_helper.dart';
import 'package:laundry_apps/utils/revenue_lock_manager.dart';

void main() {
  late Directory tempDir;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({
      'user_role': 'admin',
    });
    RevenueLockManager.instance.reset();
    tempDir = await Directory.systemTemp.createTemp('laundry_history_search_');
    DatabaseHelper.testDbPathOverride = p.join(tempDir.path, 'test_history_search.db');
    await DatabaseHelper.resetForTesting();
  });

  tearDown(() async {
    await DatabaseHelper.resetForTesting();
    DatabaseHelper.testDbPathOverride = null;
    if (await tempDir.exists()) {
      try {
        await tempDir.delete(recursive: true);
      } catch (_) {}
    }
  });

  Future<void> pumpRealAsync(WidgetTester tester, {int millis = 120}) async {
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

  group('HistorySearchHelper unit tests', () {
    test('matches Indonesian phone variants, #nota ID, machine names, and tub notes', () {
      final order = Order(
        id: 42,
        customerName: 'Ani Susanto',
        customerPhone: '+6281234567890',
        orderDate: DateTime(2026, 12, 12, 10, 0),
        totalAmount: 25000,
        status: 'Proses',
        userId: 1,
        isPaid: false,
        paidAmount: 10000,
        paymentMethod: 'QRIS',
        items: [
          OrderItem(
            itemId: 1,
            itemName: 'Cuci Reguler',
            quantity: 1,
            price: 25000,
            machineType: 'cuci',
            note: '8kg • Pisah baju putih',
          ),
        ],
      );

      expect(HistorySearchHelper.matchesOrder(order, 'ani'), isTrue);
      expect(HistorySearchHelper.matchesOrder(order, '0812345'), isTrue);
      expect(HistorySearchHelper.matchesOrder(order, '62812345'), isTrue);
      expect(HistorySearchHelper.matchesOrder(order, '#42'), isTrue);
      expect(HistorySearchHelper.matchesOrder(order, '42'), isTrue);
      expect(HistorySearchHelper.matchesOrder(order, 'cuci 3', machineNames: ['Cuci 3']), isTrue);
      expect(HistorySearchHelper.matchesOrder(order, 'baju putih'), isTrue);
      expect(HistorySearchHelper.matchesOrder(order, 'cicilan'), isTrue);
      expect(HistorySearchHelper.matchesOrder(order, 'budi'), isFalse);
    });

    test('matches ledger entries, machine cycles (including antrian), and stock logs', () {
      final order = Order(
        id: 7,
        customerName: 'Budi Santoso',
        customerPhone: '085200001111',
        orderDate: DateTime(2026, 12, 12, 11, 30),
        totalAmount: 15000,
        status: 'Pending',
        userId: 1,
        isPaid: true,
        paidAmount: 15000,
        paymentMethod: 'cash',
        items: [
          OrderItem(
            itemId: 2,
            itemName: 'Setrika Uap',
            quantity: 1,
            price: 15000,
            machineType: 'gosok',
          ),
        ],
      );

      final orderLedgerEntry = {
        'id': 7,
        'title': 'Budi Santoso',
        'category': 'Setrika / Gosok',
        'payment_method': 'CASH',
        'status': 'Lunas',
        'time': '11:30',
        'type': 'income',
        'order_obj': order,
      };
      expect(HistorySearchHelper.matchesLedgerEntry(orderLedgerEntry, 'setrika uap'), isTrue);
      expect(HistorySearchHelper.matchesLedgerEntry(orderLedgerEntry, '+628520000'), isTrue);
      expect(HistorySearchHelper.matchesLedgerEntry(orderLedgerEntry, '#7'), isTrue);

      final expenseEntry = {
        'id': 9,
        'title': 'Beli Deterjen Cair 5L',
        'category': 'Pengeluaran Kas',
        'payment_method': 'Tunai',
        'status': 'PENGELUARAN',
        'time': '12:00',
        'type': 'expense',
      };
      expect(HistorySearchHelper.matchesLedgerEntry(expenseEntry, 'deterjen'), isTrue);
      expect(HistorySearchHelper.matchesLedgerEntry(expenseEntry, 'parfum'), isFalse);

      expect(
        HistorySearchHelper.matchesMachineCycle(
          order: order,
          machineName: null,
          itemName: 'Cuci Reguler',
          tubWeight: '8 kg',
          generalNote: 'Jangan pakai pewangi',
          usageStatus: 'Antrian',
          isQueue: true,
          rawQuery: 'antrian',
        ),
        isTrue,
      );

      final stockLog = {
        'id': 3,
        'item_name': 'Pewangi Sakura',
        'user_name': 'Kasir Pagi',
        'notes': 'Restock gudang',
      };
      expect(HistorySearchHelper.matchesStockLog(stockLog, 'sakura'), isTrue);
      expect(HistorySearchHelper.matchesStockLog(stockLog, 'kasir pagi'), isTrue);
      expect(HistorySearchHelper.matchesStockLog(stockLog, '#3'), isTrue);
      expect(HistorySearchHelper.matchesStockLog(stockLog, 'deterjen'), isFalse);
    });
  });

  testWidgets('GlobalHistoryScreen search works on ALL selections and Buku Besar sub-tabs', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final dbHelper = DatabaseHelper.instance;
    final now = DateTime.now();
    final todayStr = DateFormat('yyyy-MM-dd').format(now);

    late int cuciTxId;
    late int keringTxId;
    late int gosokTxId;
    late int pewangiTxId;

    await tester.runAsync(() async {
      final washerId = await dbHelper.insertMachine(MachineModel(
        name: 'Cuci 1',
        url: 'dev-c1',
        key: 'cuci',
        machineType: 'cuci',
        createdAt: now,
      ));
      final dryerId = await dbHelper.insertMachine(MachineModel(
        name: 'Pengering 1',
        url: 'dev-p1',
        key: 'pengering',
        machineType: 'pengering',
        createdAt: now,
      ));

      cuciTxId = await dbHelper.insertTransaction(TransactionModel(
        nama: 'Cuci Reguler',
        harga: 12000,
        type: TransactionType.item,
        machineType: 'cuci',
        createdAt: now,
      ));
      keringTxId = await dbHelper.insertTransaction(TransactionModel(
        nama: 'Pengering Express',
        harga: 15000,
        type: TransactionType.item,
        machineType: 'pengering',
        createdAt: now,
      ));
      gosokTxId = await dbHelper.insertTransaction(TransactionModel(
        nama: 'Setrika Kiloan',
        harga: 20000,
        type: TransactionType.iron,
        machineType: 'gosok',
        createdAt: now,
      ));
      pewangiTxId = await dbHelper.insertTransaction(TransactionModel(
        nama: 'Pewangi Sakura',
        harga: 5000,
        type: TransactionType.item,
        machineType: 'toko',
        createdAt: now,
      ));

      // Order 1: Ani (Cuci + Pengering + Toko)
      await dbHelper.insertOrder(Order(
        customerName: 'Ani Susanto',
        customerPhone: '+6281234567890',
        orderDate: now,
        totalAmount: 32000,
        status: 'Proses',
        userId: 1,
        isPaid: true,
        paidAmount: 32000,
        paymentMethod: 'cash',
        items: [
          OrderItem(
            itemId: cuciTxId,
            itemName: 'Cuci Reguler',
            quantity: 1,
            price: 12000,
            machineType: 'cuci',
          ),
          OrderItem(
            itemId: keringTxId,
            itemName: 'Pengering Express',
            quantity: 1,
            price: 15000,
            machineType: 'pengering',
          ),
          OrderItem(
            itemId: pewangiTxId,
            itemName: 'Pewangi Sakura',
            quantity: 1,
            price: 5000,
            machineType: 'toko',
          ),
        ],
      ));

      // Order 2: Budi (Cuci + Pengering + Gosok)
      await dbHelper.insertOrder(Order(
        customerName: 'Budi Santoso',
        customerPhone: '+6289876543210',
        orderDate: now,
        totalAmount: 47000,
        status: 'Pending',
        userId: 1,
        isPaid: false,
        paidAmount: 0,
        paymentMethod: 'qris',
        items: [
          OrderItem(
            itemId: cuciTxId,
            itemName: 'Cuci Reguler',
            quantity: 1,
            price: 12000,
            machineType: 'cuci',
          ),
          OrderItem(
            itemId: keringTxId,
            itemName: 'Pengering Express',
            quantity: 1,
            price: 15000,
            machineType: 'pengering',
          ),
          OrderItem(
            itemId: gosokTxId,
            itemName: 'Setrika Kiloan',
            quantity: 1,
            price: 20000,
            machineType: 'gosok',
          ),
        ],
      ));

      await dbHelper.recordMachineUsage(
        orderId: 1,
        machineId: washerId,
        machineName: 'Cuci 1',
        customerName: 'Ani Susanto',
        startedAt: now,
      );
      await dbHelper.recordMachineUsage(
        orderId: 1,
        machineId: dryerId,
        machineName: 'Pengering 1',
        customerName: 'Ani Susanto',
        startedAt: now,
      );
      await dbHelper.recordMachineUsage(
        orderId: 2,
        machineId: washerId,
        machineName: 'Cuci 1',
        customerName: 'Budi Santoso',
        startedAt: now,
      );

      await dbHelper.insertExpense({
        'name': 'Beli Deterjen Liquid',
        'amount': 35000,
        'date': todayStr,
        'created_at': now.toIso8601String(),
      });
      await dbHelper.insertExpense({
        'name': 'Bayar Listrik Token',
        'amount': 100000,
        'date': todayStr,
        'created_at': now.toIso8601String(),
      });

      await dbHelper.insertStockLog({
        'item_id': pewangiTxId,
        'item_name': 'Pewangi Sakura',
        'previous_stock': 5,
        'added_amount': 10,
        'new_stock': 15,
        'user_id': 1,
        'user_name': 'Kasir Pagi',
        'type': 'restock',
        'notes': 'Kiriman supplier',
        'created_at': now.toIso8601String(),
      });
      await dbHelper.insertStockLog({
        'item_id': cuciTxId,
        'item_name': 'Sabun Cuci Pro',
        'previous_stock': 2,
        'added_amount': 6,
        'new_stock': 8,
        'user_id': 1,
        'user_name': 'Kasir Siang',
        'type': 'restock',
        'notes': 'Tambahan rak',
        'created_at': now.toIso8601String(),
      });
    });

    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: GlobalHistoryScreen(initialCategoryTab: 'buku_besar'),
        ),
      ),
    );

    await waitUntil(
      tester,
      () => find.text('Ani Susanto').evaluate().isNotEmpty,
    );

    Future<void> clearSearch() async {
      final clearBtn = find.byIcon(Icons.clear_rounded);
      if (clearBtn.evaluate().isNotEmpty) {
        await tester.tap(clearBtn.first);
        await tester.pump();
      } else {
        await tester.enterText(find.byType(TextField).first, '');
        await tester.pump();
      }
    }

    Future<void> tapTab(Finder finder) async {
      await tester.ensureVisible(finder);
      await tester.pump();
      await tester.tap(finder);
      await tester.pump();
    }

    // 1. Default selection: Buku Besar (Semua Mutasi)
    expect(find.byType(TextField), findsOneWidget);
    expect(find.text('Ani Susanto'), findsWidgets);
    expect(find.text('Budi Santoso'), findsWidgets);

    await tester.enterText(find.byType(TextField).first, 'Ani');
    await tester.pump();
    expect(find.text('Ani Susanto'), findsWidgets);
    expect(find.text('Budi Santoso'), findsNothing);
    expect(find.textContaining('hasil ditemukan'), findsOneWidget);

    // Search by #nota works inside Buku Besar too
    await clearSearch();
    await tester.enterText(find.byType(TextField).first, '#1');
    await tester.pump();
    expect(find.text('Ani Susanto'), findsWidgets);
    expect(find.text('Budi Santoso'), findsNothing);

    // Clear button restores all items
    await clearSearch();
    expect(find.text('Budi Santoso'), findsWidgets);

    // 1a. Buku Besar -> sub-tab Layanan Cuci
    await tapTab(find.textContaining('Layanan Cuci (').first);
    await tester.enterText(find.byType(TextField).first, '0812345');
    await tester.pump();
    expect(find.textContaining('Ani Susanto'), findsWidgets);
    expect(find.textContaining('Budi Santoso'), findsNothing);

    // 1b. Buku Besar -> sub-tab Pengeluaran Kas
    await clearSearch();
    await tapTab(find.textContaining('Pengeluaran Kas (').first);
    expect(find.text('Beli Deterjen Liquid'), findsOneWidget);
    expect(find.text('Bayar Listrik Token'), findsOneWidget);
    await tester.enterText(find.byType(TextField).first, 'deterjen');
    await tester.pump();
    expect(find.text('Beli Deterjen Liquid'), findsOneWidget);
    expect(find.text('Bayar Listrik Token'), findsNothing);

    // 1c. Buku Besar -> sub-tab Riwayat Restock
    await clearSearch();
    await tapTab(find.textContaining('Riwayat Restock (').first);
    expect(find.text('Pewangi Sakura'), findsOneWidget);
    expect(find.text('Sabun Cuci Pro'), findsOneWidget);
    await tester.enterText(find.byType(TextField).first, 'sakura');
    await tester.pump();
    expect(find.text('Pewangi Sakura'), findsOneWidget);
    expect(find.text('Sabun Cuci Pro'), findsNothing);
    await clearSearch();

    // 2. Selection: Semua Order
    await tapTab(find.text('Semua Order').first);
    expect(find.byType(TextField), findsOneWidget);
    expect(find.text('Ani Susanto'), findsOneWidget);
    expect(find.text('Budi Santoso'), findsOneWidget);
    await tester.enterText(find.byType(TextField).first, '0812345');
    await tester.pump();
    expect(find.text('Ani Susanto'), findsOneWidget);
    expect(find.text('Budi Santoso'), findsNothing);
    await clearSearch();

    // 3. Selection: Mesin Cuci
    await tapTab(find.text('Mesin Cuci').first);
    expect(find.byType(TextField), findsOneWidget);
    await tester.enterText(find.byType(TextField).first, 'Budi');
    await tester.pump();
    expect(find.text('Budi Santoso'), findsWidgets);
    expect(find.text('Ani Susanto'), findsNothing);
    await clearSearch();

    // 4. Selection: Mesin Pengering
    await tapTab(find.text('Mesin Pengering').first);
    expect(find.byType(TextField), findsOneWidget);
    await tester.enterText(find.byType(TextField).first, 'antrian');
    await tester.pump();
    expect(find.text('Budi Santoso'), findsWidgets);
    expect(find.text('Ani Susanto'), findsNothing);
    await clearSearch();

    // 5. Selection: Riwayat Gosok
    await tapTab(find.text('Riwayat Gosok').first);
    expect(find.byType(TextField), findsOneWidget);
    await tester.enterText(find.byType(TextField).first, 'Setrika');
    await tester.pump();
    expect(find.text('Budi Santoso'), findsWidgets);
    await clearSearch();

    // 6. Selection: Riwayat Stok
    await tapTab(find.text('Riwayat Stok').first);
    expect(find.byType(TextField), findsOneWidget);
    expect(find.text('Pewangi Sakura'), findsOneWidget);
    expect(find.text('Sabun Cuci Pro'), findsOneWidget);
    await tester.enterText(find.byType(TextField).first, 'Sabun');
    await tester.pump();
    expect(find.text('Sabun Cuci Pro'), findsOneWidget);
    expect(find.text('Pewangi Sakura'), findsNothing);
  });
}
