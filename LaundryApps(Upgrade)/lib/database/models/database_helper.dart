import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:intl/intl.dart';
import 'package:path/path.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';
import 'transaction_model.dart';
import 'order_model.dart';
import 'machine_model.dart';
import 'db_encryption_helper.dart';

class DatabaseHelper {
  static final DatabaseHelper instance = DatabaseHelper._init();
  static Database? _database;
  static Future<Database>? _initializingDb;
  static const int _databaseVersion =
      18; // bumped: added duration_days to transactions

  @visibleForTesting
  static String? testDbPathOverride;

  @visibleForTesting
  static Future<void> resetForTesting() async {
    _initializingDb = null;
    if (_database != null) {
      await _database!.close();
      _database = null;
    }
  }

  DatabaseHelper._init();

  Future<void> deleteDatabase() async {
    await close();
    final path = await getDatabasePath();
    await _removeWalSidecars(path);
    await databaseFactory.deleteDatabase(path);
  }

  Future<void> _removeWalSidecars(String dbFilePath) async {
    for (final suffix in const ['-wal', '-shm', '-journal']) {
      try {
        final f = File('$dbFilePath$suffix');
        if (await f.exists()) {
          await f.delete();
        }
      } catch (_) {}
    }
  }

  Future<String> getDatabasePath() async {
    if (testDbPathOverride != null) {
      return testDbPathOverride!;
    }
    if (Platform.isWindows) {
      try {
        final appData = Platform.environment['APPDATA'];
        if (appData != null && appData.isNotEmpty) {
          final dbDir = Directory(join(appData, 'SmartLaundry'));
          if (!await dbDir.exists()) {
            await dbDir.create(recursive: true);
          }
          return join(dbDir.path, 'laundry.db');
        }
        final docDir = await getApplicationDocumentsDirectory();
        final dbDir = Directory(join(docDir.path, 'SmartLaundry'));
        if (!await dbDir.exists()) {
          await dbDir.create(recursive: true);
        }
        return join(dbDir.path, 'laundry.db');
      } catch (_) {
        final docDir = await getApplicationDocumentsDirectory();
        return join(docDir.path, 'laundry.db');
      }
    }
    final dbPath = await getDatabasesPath();
    return join(dbPath, 'laundry.db');
  }

  Future<String> getBackupDirectoryPath() async {
    try {
      final docDir = await getApplicationDocumentsDirectory();
      final backupDir = Directory(join(docDir.path, 'SmartLaundry_Backups'));
      if (!await backupDir.exists()) {
        await backupDir.create(recursive: true);
      }
      return backupDir.path;
    } catch (_) {
      final currentDir = Directory.current;
      final backupDir = Directory(join(currentDir.path, 'backups'));
      if (!await backupDir.exists()) {
        await backupDir.create(recursive: true);
      }
      return backupDir.path;
    }
  }

  Future<Map<String, dynamic>> getDatabaseStatistics() async {
    final db = await database;
    final path = await getDatabasePath();
    final file = File(path);

    int fileSizeBytes = 0;
    DateTime lastModified = DateTime.now();
    if (await file.exists()) {
      fileSizeBytes = await file.length();
      lastModified = await file.lastModified();
    }

    final orderCount = Sqflite.firstIntValue(await db.rawQuery('SELECT COUNT(*) FROM orders')) ?? 0;
    final customerCount = Sqflite.firstIntValue(await db.rawQuery('SELECT COUNT(*) FROM customers')) ?? 0;
    final expenseCount = Sqflite.firstIntValue(await db.rawQuery('SELECT COUNT(*) FROM expenses')) ?? 0;
    final serviceCount = Sqflite.firstIntValue(await db.rawQuery('SELECT COUNT(*) FROM transactions')) ?? 0;
    final userCount = Sqflite.firstIntValue(await db.rawQuery('SELECT COUNT(*) FROM users')) ?? 0;

    String formatSize(int bytes) {
      if (bytes <= 0) return '0 B';
      if (bytes < 1024) return '$bytes B';
      if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
      return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
    }

    return {
      'path': path,
      'fileSize': formatSize(fileSizeBytes),
      'fileSizeBytes': fileSizeBytes,
      'lastModified': lastModified,
      'orderCount': orderCount,
      'customerCount': customerCount,
      'expenseCount': expenseCount,
      'serviceCount': serviceCount,
      'userCount': userCount,
    };
  }

  Future<String> createBackup({String label = 'manual'}) async {
    final db = await database;
    // Checkpoint SQLite WAL to make sure all data is flushed to main disk file
    try {
      await db.rawQuery('PRAGMA wal_checkpoint(FULL);');
    } catch (_) {}

    final dbPath = await getDatabasePath();
    final sourceFile = File(dbPath);
    if (!await sourceFile.exists()) {
      throw Exception('File database tidak ditemukan di: $dbPath');
    }

    final backupDirPath = await getBackupDirectoryPath();
    final timestamp = DateFormat('yyyy-MM-dd_HHmmss').format(DateTime.now());

    String prefix = 'laundry_backup';
    if (label == 'pre_restore') {
      prefix = 'laundry_snapshot_sebelum_restore';
    } else if (label.isNotEmpty && label != 'manual') {
      final sanitizedLabel = label.replaceAll(RegExp(r'[^a-zA-Z0-9_\-]'), '_');
      prefix = 'laundry_backup_$sanitizedLabel';
    }

    final backupFileName = '${prefix}_$timestamp.db';
    final targetPath = join(backupDirPath, backupFileName);

    await sourceFile.copy(targetPath);

    // Also sync copy to root laundry.db if running in project root
    try {
      final rootDbFile = File(join(Directory.current.path, 'laundry.db'));
      await sourceFile.copy(rootDbFile.path);
    } catch (_) {}

    return targetPath;
  }

  Future<List<File>> getAvailableBackups() async {
    final backupDirPath = await getBackupDirectoryPath();
    final dir = Directory(backupDirPath);
    if (!await dir.exists()) return [];

    final list = dir.listSync().whereType<File>().where((f) => f.path.endsWith('.db')).toList();
    list.sort((a, b) => b.lastModifiedSync().compareTo(a.lastModifiedSync()));
    return list;
  }

  Future<Map<String, String>> restoreDatabaseWithSnapshot(String backupFilePath) async {
    final backupFile = File(backupFilePath);
    if (!await backupFile.exists()) {
      throw Exception('File backup tidak ditemukan: $backupFilePath');
    }

    // 1. Auto-Snapshot: Create safety backup of current data before replacing
    final snapshotPath = await createBackup(label: 'pre_restore');

    // 2. Checkpoint & close current database cleanly
    if (_database != null && _database!.isOpen) {
      try {
        await _database!.rawQuery('PRAGMA wal_checkpoint(TRUNCATE);');
      } catch (_) {}
      await _database!.close();
      _database = null;
      _initializingDb = null;
    }

    // 3. Remove stale WAL/SHM sidecars before overwriting so old WAL frames never corrupt restored DB
    final dbPath = await getDatabasePath();
    await _removeWalSidecars(dbPath);
    await backupFile.copy(dbPath);

    // 4. Overwrite root database if present (also clearing sidecars)
    try {
      final rootDbFile = File(join(Directory.current.path, 'laundry.db'));
      if (await rootDbFile.exists()) {
        await _removeWalSidecars(rootDbFile.path);
        await backupFile.copy(rootDbFile.path);
      }
    } catch (_) {}

    // 5. Reopen database and verify
    _database = await _initDB('laundry.db');

    return {
      'restoredFile': backupFilePath,
      'snapshotFile': snapshotPath,
    };
  }

  Future<bool> restoreDatabase(String backupFilePath) async {
    await restoreDatabaseWithSnapshot(backupFilePath);
    return true;
  }

  Future<Database> get database async {
    if (_database != null && _database!.isOpen) return _database!;
    _initializingDb ??= _initDB('laundry.db').then((db) {
      _database = db;
      return db;
    }).whenComplete(() {
      _initializingDb = null;
    });
    return _initializingDb!;
  }

  Future<Database> _initDB(String filePath) async {
    final path = await getDatabasePath();

    int retries = 5;
    while (retries > 0) {
      try {
        return await openDatabase(
          path,
          version: _databaseVersion,
          onConfigure: (db) async {
            try {
              await db.execute('PRAGMA busy_timeout = 30000;');
              await db.execute('PRAGMA journal_mode = WAL;');
              await db.execute('PRAGMA synchronous = NORMAL;');
            } catch (_) {}
          },
          onCreate: _createDB,
          onUpgrade: _onUpgrade,
          onOpen: (db) async {
            await _ensureMachineColumns(db);
            await _ensureMachinesColumns(db);
            await _ensureOrderAssignmentColumns(db);
            await _ensureOrderLoyaltyColumns(db);
            await _ensureMachineUsageHistoryTable(db);
            await _ensurePendingNotificationsTable(db);
            await _ensurePaidAmountColumn(db);
            await _ensureCustomerPhoneColumn(db);
            await _ensurePaymentChangeColumns(db);
            await _ensureCustomersTable(db);
            await _ensureCustomerLoyaltyColumns(db);
            await _ensureCouponTransferLogsTable(db);
            await _ensureWaOutboxTable(db);
            await _ensureQrisColumns(db);
            await _ensureExpensesTable(db);
            await _ensureStockLogsTable(db);
            await _ensureOrderDraftsTable(db);
            await _ensureDurationDaysColumn(db);
            await _ensureStaffRestockableColumn(db);
            await _ensureEarnLoyaltyColumns(db);
            await _ensureOrderCustomerIdColumn(db);
            await _ensureIdempotencyColumns(db);
            await _migrateExistingItems(db);
            await _ensureIndexes(db);
          },
        );
      } catch (e) {
        retries--;
        if (retries <= 0) rethrow;
        await Future.delayed(const Duration(milliseconds: 300));
      }
    }
    throw Exception('Failed to open database after retries');
  }

  Future<void> _migrateExistingItems(Database db) async {
    try {
      // Set 'cuci' only for untyped non-retail, non-iron service items mentioning cuci/wash
      await db.execute('''
        UPDATE transactions 
        SET machine_type = 'cuci', machine_id = 1 
        WHERE (LOWER(nama) LIKE '%cuci%' OR LOWER(nama) LIKE '%wash%')
          AND machine_type IS NULL
          AND COALESCE(type, 0) != 2
          AND LOWER(nama) NOT LIKE '%sabun%'
          AND LOWER(nama) NOT LIKE '%deterjen%'
          AND LOWER(nama) NOT LIKE '%detergen%'
          AND LOWER(nama) NOT LIKE '%pewangi%'
          AND LOWER(nama) NOT LIKE '%softener%'
          AND LOWER(nama) NOT LIKE '%plastik%'
          AND LOWER(nama) NOT LIKE '%tisu%'
          AND LOWER(nama) NOT LIKE '%gosok%'
          AND LOWER(nama) NOT LIKE '%setrika%'
      ''');
      // Set 'pengering' only for untyped non-retail service items mentioning kering/pengering/dry
      await db.execute('''
        UPDATE transactions 
        SET machine_type = 'pengering', machine_id = 2 
        WHERE (LOWER(nama) LIKE '%kering%' OR LOWER(nama) LIKE '%pengering%' OR LOWER(nama) LIKE '%dry%')
          AND machine_type IS NULL
          AND COALESCE(type, 0) != 2
          AND LOWER(nama) NOT LIKE '%sabun%'
          AND LOWER(nama) NOT LIKE '%deterjen%'
          AND LOWER(nama) NOT LIKE '%pewangi%'
          AND LOWER(nama) NOT LIKE '%plastik%'
          AND LOWER(nama) NOT LIKE '%tisu%'
      ''');
      // Fix machine_type for legacy pengering machines that got 'cuci' by default,
      // while NEVER flipping explicit washers (`key = 'cuci'` or `provider = 'lg_thinq'`) whose custom name happens to contain 'kering'!
      await db.execute('''
        UPDATE machines 
        SET machine_type = 'pengering' 
        WHERE LOWER(COALESCE(machine_type, 'cuci')) = 'cuci'
          AND (
            LOWER(COALESCE(key, '')) IN ('pengering', 'kering', 'dry')
            OR (
              LOWER(COALESCE(key, '')) != 'cuci'
              AND LOWER(COALESCE(provider, '')) != 'lg_thinq'
              AND (LOWER(name) LIKE '%kering%' OR LOWER(name) LIKE '%pengering%' OR LOWER(name) LIKE '%dry%')
            )
          )
      ''');
      // NOTE: Never wipe explicit user-configured machine_type values on restart (e.g. "Laundry Express 5kg").
    } catch (e) {
      print('Error migrating items: $e');
    }
  }

  Future<void> _ensureIndexes(Database db) async {
    try {
      await db.execute('CREATE INDEX IF NOT EXISTS idx_orders_date ON orders(order_date);');
      await db.execute('CREATE INDEX IF NOT EXISTS idx_orders_user ON orders(user_id);');
      await db.execute('CREATE INDEX IF NOT EXISTS idx_orders_customer_id ON orders(customer_id);');
      await db.execute('CREATE INDEX IF NOT EXISTS idx_order_items_order ON order_items(order_id);');
      await db.execute('CREATE INDEX IF NOT EXISTS idx_transactions_type ON transactions(type);');
      await db.execute('CREATE INDEX IF NOT EXISTS idx_transactions_mtype ON transactions(machine_type);');
      await db.execute('CREATE INDEX IF NOT EXISTS idx_usage_order ON machine_usage_history(order_id);');
      await db.execute('CREATE INDEX IF NOT EXISTS idx_usage_started ON machine_usage_history(started_at);');
    } catch (e) {
      print('Error ensuring indexes: $e');
    }
  }

  Future<void> _ensurePendingNotificationsTable(Database db) async {
    try {
      final List<Map<String, dynamic>> info = await db.rawQuery(
        "PRAGMA table_info(pending_notifications)",
      );
      final existing = info.map((r) => r['name'] as String).toSet();

      if (existing.isEmpty) {
        await db.execute('''
          CREATE TABLE pending_notifications (
            id INTEGER PRIMARY KEY,
            title TEXT NOT NULL,
            body TEXT NOT NULL,
            created_at TEXT NOT NULL
          )
        ''');
      }
    } catch (e) {
      print('Error ensuring pending_notifications table: $e');
    }
  }

  Future<void> _ensureMachineColumns(Database db) async {
    try {
      final List<Map<String, dynamic>> info = await db.rawQuery(
        "PRAGMA table_info(transactions)",
      );
      final existing = info.map((r) => r['name'] as String).toSet();

      if (!existing.contains('machine_type')) {
        await db.execute(
          "ALTER TABLE transactions ADD COLUMN machine_type TEXT",
        );
      }

      if (!existing.contains('machine_id')) {
        await db.execute(
          "ALTER TABLE transactions ADD COLUMN machine_id INTEGER",
        );
      }
    } catch (e) {
      print('Error ensuring machine columns: $e');
    }
  }

  Future<void> _ensurePaidAmountColumn(Database db) async {
    try {
      final List<Map<String, dynamic>> info = await db.rawQuery(
        "PRAGMA table_info(orders)",
      );
      final existing = info.map((r) => r['name'] as String).toSet();

      if (!existing.contains('paid_amount')) {
        await db.execute(
          "ALTER TABLE orders ADD COLUMN paid_amount INTEGER NOT NULL DEFAULT 0",
        );
      }
    } catch (e) {
      print('Error ensuring paid_amount column: $e');
    }
  }

  Future<void> _ensureCustomerPhoneColumn(Database db) async {
    try {
      final List<Map<String, dynamic>> info = await db.rawQuery(
        "PRAGMA table_info(orders)",
      );
      final existing = info.map((r) => r['name'] as String).toSet();

      if (!existing.contains('customer_phone')) {
        await db.execute(
          "ALTER TABLE orders ADD COLUMN customer_phone TEXT",
        );
      }
    } catch (e) {
      print('Error ensuring customer_phone column: $e');
    }
  }

  Future<void> _ensurePaymentChangeColumns(Database db) async {
    try {
      final List<Map<String, dynamic>> info = await db.rawQuery(
        "PRAGMA table_info(orders)",
      );
      final existing = info.map((r) => r['name'] as String).toSet();

      if (!existing.contains('cash_received')) {
        await db.execute(
          "ALTER TABLE orders ADD COLUMN cash_received INTEGER NOT NULL DEFAULT 0",
        );
      }
      if (!existing.contains('change_amount')) {
        await db.execute(
          "ALTER TABLE orders ADD COLUMN change_amount INTEGER NOT NULL DEFAULT 0",
        );
      }
    } catch (e) {
      debugPrint('Error ensuring payment change columns: $e');
    }
  }

  Future<void> _ensureOrderCustomerIdColumn(Database db) async {
    try {
      final List<Map<String, dynamic>> info = await db.rawQuery(
        "PRAGMA table_info(orders)",
      );
      final existing = info.map((r) => r['name'] as String).toSet();

      if (!existing.contains('customer_id')) {
        await db.execute(
          "ALTER TABLE orders ADD COLUMN customer_id INTEGER",
        );
      }

      await db.execute('''
        CREATE TABLE IF NOT EXISTS schema_migrations (
          name TEXT PRIMARY KEY,
          applied_at TEXT NOT NULL
        )
      ''');

      final applied = await db.query(
        'schema_migrations',
        where: 'name = ?',
        whereArgs: ['order_customer_id_backfill_v1'],
      );

      if (applied.isEmpty) {
        await db.transaction((txn) async {
          final allCustomers = await txn.query('customers');
          final unlinkedOrders = await txn.query('orders', where: 'customer_id IS NULL');

          for (final oMap in unlinkedOrders) {
            final rawName = oMap['customer_name']?.toString() ?? '';
            final rawPhone = oMap['customer_phone']?.toString() ?? '';
            final decName = rawName.isNotEmpty ? DbEncryptionHelper.decrypt(rawName).trim() : '';
            final decPhone = rawPhone.isNotEmpty ? DbEncryptionHelper.decrypt(rawPhone).trim() : '';

            final matchedCust = findCustomerInList(allCustomers, name: decName, phone: decPhone);
            final int targetId = matchedCust != null ? (matchedCust['id'] as int) : -1;

            await txn.update(
              'orders',
              {'customer_id': targetId},
              where: 'id = ?',
              whereArgs: [oMap['id']],
            );
          }

          await txn.insert(
            'schema_migrations',
            {
              'name': 'order_customer_id_backfill_v1',
              'applied_at': DateTime.now().toIso8601String(),
            },
            conflictAlgorithm: ConflictAlgorithm.ignore,
          );
        });
      }
    } catch (e) {
      debugPrint('Error ensuring order customer_id column: $e');
    }
  }

  Future<void> _ensureCustomersTable(Database db) async {
    try {
      await db.execute('''
        CREATE TABLE IF NOT EXISTS customers (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          name TEXT NOT NULL,
          phone TEXT NOT NULL,
          address TEXT,
          created_at TEXT NOT NULL,
          wash_count_lifetime INTEGER DEFAULT 0,
          wash_count_active INTEGER DEFAULT 0,
          rewards_claimed_count INTEGER DEFAULT 0,
          dry_count_lifetime INTEGER DEFAULT 0,
          store_item_count_lifetime INTEGER DEFAULT 0,
          iron_count_lifetime INTEGER DEFAULT 0,
          total_spent_lifetime INTEGER DEFAULT 0
        )
      ''');
    } catch (e) {
      print('Error ensuring customers table: $e');
    }
  }

  Future<void> _ensureCustomerLoyaltyColumns(Database db) async {
    try {
      final List<Map<String, dynamic>> info = await db.rawQuery(
        "PRAGMA table_info(customers)",
      );
      final existing = info.map((r) => r['name'] as String).toSet();

      final columns = {
        'wash_count_lifetime': 'INTEGER DEFAULT 0',
        'wash_count_active': 'INTEGER DEFAULT 0',
        'rewards_claimed_count': 'INTEGER DEFAULT 0',
        'dry_count_lifetime': 'INTEGER DEFAULT 0',
        'store_item_count_lifetime': 'INTEGER DEFAULT 0',
        'iron_count_lifetime': 'INTEGER DEFAULT 0',
        'total_spent_lifetime': 'INTEGER DEFAULT 0',
      };

      for (var entry in columns.entries) {
        if (!existing.contains(entry.key)) {
          await db.execute("ALTER TABLE customers ADD COLUMN ${entry.key} ${entry.value}");
        }
      }
    } catch (e) {
      print('Error ensuring customer loyalty columns: $e');
    }
  }

  Future<void> _ensureOrderLoyaltyColumns(Database db) async {
    try {
      final List<Map<String, dynamic>> info = await db.rawQuery(
        "PRAGMA table_info(orders)",
      );
      final existing = info.map((r) => r['name'] as String).toSet();

      final columns = {
        'loyalty_claimed': 'INTEGER DEFAULT 0',
        'wash_sequence': 'INTEGER DEFAULT 0',
        'stamps_used': 'INTEGER DEFAULT 0',
      };

      for (var entry in columns.entries) {
        if (!existing.contains(entry.key)) {
          await db.execute("ALTER TABLE orders ADD COLUMN ${entry.key} ${entry.value}");
        }
      }
    } catch (e) {
      print('Error ensuring order loyalty columns: $e');
    }
  }

  Future<void> _ensureQrisColumns(Database db) async {
    try {
      final List<Map<String, dynamic>> info = await db.rawQuery(
        "PRAGMA table_info(orders)",
      );
      final existing = info.map((r) => r['name'] as String).toSet();

      final columns = {
        'qris_created_at': 'TEXT',
        'qris_status': "TEXT DEFAULT 'pending'",
        'wa_completion_sent': 'INTEGER DEFAULT 0',
      };

      for (var entry in columns.entries) {
        if (!existing.contains(entry.key)) {
          await db.execute("ALTER TABLE orders ADD COLUMN ${entry.key} ${entry.value}");
        }
      }
    } catch (e) {
      print('Error ensuring QRIS columns: $e');
    }
  }

  Future<void> _ensureExpensesTable(Database db) async {
    try {
      await db.execute('''
        CREATE TABLE IF NOT EXISTS expenses (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          name TEXT NOT NULL,
          amount INTEGER NOT NULL,
          date TEXT NOT NULL,
          created_at TEXT NOT NULL
        )
      ''');
    } catch (e) {
      print('Error ensuring expenses table: $e');
    }
  }

  Future<void> _ensureStockLogsTable(Database db) async {
    try {
      await db.execute('''
        CREATE TABLE IF NOT EXISTS stock_logs (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          item_id INTEGER NOT NULL,
          item_name TEXT NOT NULL,
          previous_stock INTEGER NOT NULL DEFAULT 0,
          added_amount INTEGER NOT NULL DEFAULT 0,
          new_stock INTEGER NOT NULL DEFAULT 0,
          user_id INTEGER,
          user_name TEXT,
          type TEXT NOT NULL DEFAULT 'restock',
          notes TEXT,
          created_at TEXT NOT NULL,
          FOREIGN KEY (item_id) REFERENCES transactions (id)
        )
      ''');
    } catch (e) {
      print('Error ensuring stock_logs table: $e');
    }
  }

  Future<void> _ensureOrderDraftsTable(Database db) async {
    try {
      await db.execute('''
        CREATE TABLE IF NOT EXISTS order_drafts (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          customer_name TEXT NOT NULL,
          customer_phone TEXT,
          total_amount INTEGER NOT NULL DEFAULT 0,
          items_count INTEGER NOT NULL DEFAULT 0,
          quantities_json TEXT NOT NULL,
          cart_order_json TEXT NOT NULL,
          notes_json TEXT NOT NULL,
          tub_notes_json TEXT NOT NULL,
          user_id INTEGER,
          user_name TEXT,
          created_at TEXT NOT NULL
        )
      ''');
    } catch (e) {
      print('Error ensuring order_drafts table: $e');
    }
  }

  Future<void> _ensureCouponTransferLogsTable(Database db) async {
    try {
      await db.execute('''
        CREATE TABLE IF NOT EXISTS coupon_transfer_logs (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          from_customer_id INTEGER NOT NULL,
          from_customer_name TEXT NOT NULL,
          to_customer_id INTEGER NOT NULL,
          to_customer_name TEXT NOT NULL,
          amount INTEGER NOT NULL,
          admin_username TEXT,
          ip_address TEXT,
          created_at DATETIME DEFAULT CURRENT_TIMESTAMP
        )
      ''');
      await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_coupon_transfer_from ON coupon_transfer_logs(from_customer_id)',
      );
      await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_coupon_transfer_to ON coupon_transfer_logs(to_customer_id)',
      );
    } catch (e) {
      print('Error ensuring coupon_transfer_logs table: $e');
    }
  }

  Future<void> _ensureWaOutboxTable(Database db) async {
    try {
      await db.execute('''
        CREATE TABLE IF NOT EXISTS wa_outbox (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          phone TEXT NOT NULL,
          message TEXT NOT NULL,
          status TEXT DEFAULT 'pending',
          retry_count INTEGER DEFAULT 0,
          created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
          sent_at DATETIME,
          machine TEXT,
          event_type TEXT,
          order_id INTEGER
        )
      ''');
    } catch (e) {
      print('Error ensuring wa_outbox table: $e');
    }
  }

  Future<void> _ensureIdempotencyColumns(Database db) async {
    try {
      final orderCols = await db.rawQuery('PRAGMA table_info(orders)');
      if (!orderCols.any((c) => c['name'] == 'client_order_id')) {
        await db.execute('ALTER TABLE orders ADD COLUMN client_order_id TEXT');
      }
      await db.execute('''
        CREATE UNIQUE INDEX IF NOT EXISTS idx_orders_client_order_id
        ON orders(client_order_id)
        WHERE client_order_id IS NOT NULL AND TRIM(client_order_id) <> ''
      ''');

      final expCols = await db.rawQuery('PRAGMA table_info(expenses)');
      if (!expCols.any((c) => c['name'] == 'client_expense_id')) {
        await db.execute('ALTER TABLE expenses ADD COLUMN client_expense_id TEXT');
      }
      await db.execute('''
        CREATE UNIQUE INDEX IF NOT EXISTS idx_expenses_client_expense_id
        ON expenses(client_expense_id)
        WHERE client_expense_id IS NOT NULL AND TRIM(client_expense_id) <> ''
      ''');
    } catch (e) {
      print('Error ensuring idempotency columns: $e');
    }
  }

  Future<void> _createDB(Database db, int version) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS transactions (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        nama TEXT NOT NULL,
        harga INTEGER NOT NULL,
        stock INTEGER,
        is_unlimited_stock INTEGER NOT NULL DEFAULT 0,
        is_staff_restockable INTEGER NOT NULL DEFAULT 0,
        type INTEGER NOT NULL DEFAULT 0,
        machine_type TEXT,
        machine_id INTEGER,
        parent_id INTEGER,
        is_used INTEGER NOT NULL DEFAULT 0,
        duration_days INTEGER,
        earn_loyalty INTEGER NOT NULL DEFAULT 1,
        created_at TEXT NOT NULL,
        FOREIGN KEY (parent_id) REFERENCES transactions (id)
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS orders (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        customer_id INTEGER,
        customer_name TEXT NOT NULL,
        customer_phone TEXT,
        order_date TEXT NOT NULL,
        total_amount INTEGER NOT NULL,
        status TEXT NOT NULL,
        user_id INTEGER NOT NULL,
        is_paid INTEGER NOT NULL DEFAULT 0,
        paid_amount INTEGER NOT NULL DEFAULT 0,
        payment_method TEXT NOT NULL DEFAULT 'cash',
        qris_url TEXT,
        qris_id TEXT,
        qris_created_at TEXT,
        qris_status TEXT DEFAULT 'pending',
        payment_timestamp TEXT,
        assigned_machine_id INTEGER,
        machine_started_at TEXT,
        loyalty_claimed INTEGER DEFAULT 0,
        wash_sequence INTEGER DEFAULT 0,
        stamps_used INTEGER DEFAULT 0,
        wa_completion_sent INTEGER DEFAULT 0,
        cash_received INTEGER NOT NULL DEFAULT 0,
        change_amount INTEGER NOT NULL DEFAULT 0,
        FOREIGN KEY (user_id) REFERENCES users (id)
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS order_items (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        order_id INTEGER NOT NULL,
        item_id INTEGER NOT NULL,
        item_name TEXT NOT NULL,
        quantity INTEGER NOT NULL,
        price INTEGER NOT NULL,
        note TEXT,
        earn_loyalty INTEGER NOT NULL DEFAULT 1,
        FOREIGN KEY (order_id) REFERENCES orders (id),
        FOREIGN KEY (item_id) REFERENCES transactions (id)
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS users (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        username TEXT NOT NULL UNIQUE,
        password TEXT NOT NULL,
        role TEXT NOT NULL,
        is_active INTEGER NOT NULL DEFAULT 1,
        created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
      )
    ''');

    // Machines table: stores machine definitions for cuci/pengering etc.
    await db.execute('''
      CREATE TABLE IF NOT EXISTS machines (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        machine_type TEXT NOT NULL DEFAULT 'cuci',
        name TEXT NOT NULL,
        url TEXT NOT NULL,
        key TEXT NOT NULL,
        sort_order INTEGER NOT NULL DEFAULT 0,
        external_id TEXT,
        provider TEXT DEFAULT 'manual',
        is_active INTEGER NOT NULL DEFAULT 1,
        created_at TEXT NOT NULL
      )
    ''');

    // Machine usage history: tracks each individual machine run
    await db.execute('''
      CREATE TABLE IF NOT EXISTS machine_usage_history (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        order_id INTEGER NOT NULL,
        machine_id INTEGER NOT NULL,
        machine_name TEXT NOT NULL,
        customer_name TEXT NOT NULL,
        status TEXT NOT NULL DEFAULT 'Success',
        error_message TEXT,
        started_at TEXT NOT NULL,
        created_at TEXT NOT NULL,
        FOREIGN KEY (order_id) REFERENCES orders (id),
        FOREIGN KEY (machine_id) REFERENCES machines (id)
      )
    ''');

    // Pending notifications: stores notifications to display when app is foreground
    await db.execute('''
      CREATE TABLE IF NOT EXISTS pending_notifications (
        id INTEGER PRIMARY KEY,
        title TEXT NOT NULL,
        body TEXT NOT NULL,
        created_at TEXT NOT NULL
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS customers (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL,
        phone TEXT NOT NULL,
        address TEXT,
        created_at TEXT NOT NULL,
        wash_count_lifetime INTEGER DEFAULT 0,
        wash_count_active INTEGER DEFAULT 0,
        rewards_claimed_count INTEGER DEFAULT 0,
        dry_count_lifetime INTEGER DEFAULT 0,
        store_item_count_lifetime INTEGER DEFAULT 0,
        iron_count_lifetime INTEGER DEFAULT 0,
        total_spent_lifetime INTEGER DEFAULT 0
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS expenses (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL,
        amount INTEGER NOT NULL,
        date TEXT NOT NULL,
        created_at TEXT NOT NULL
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS stock_logs (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        item_id INTEGER NOT NULL,
        item_name TEXT NOT NULL,
        previous_stock INTEGER NOT NULL DEFAULT 0,
        added_amount INTEGER NOT NULL DEFAULT 0,
        new_stock INTEGER NOT NULL DEFAULT 0,
        user_id INTEGER,
        user_name TEXT,
        type TEXT NOT NULL DEFAULT 'restock',
        notes TEXT,
        created_at TEXT NOT NULL,
        FOREIGN KEY (item_id) REFERENCES transactions (id)
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS order_drafts (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        customer_name TEXT NOT NULL,
        customer_phone TEXT,
        total_amount INTEGER NOT NULL DEFAULT 0,
        items_count INTEGER NOT NULL DEFAULT 0,
        quantities_json TEXT NOT NULL,
        cart_order_json TEXT NOT NULL,
        notes_json TEXT NOT NULL,
        tub_notes_json TEXT NOT NULL,
        user_id INTEGER,
        user_name TEXT,
        created_at TEXT NOT NULL
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS schema_migrations (
        name TEXT PRIMARY KEY,
        applied_at TEXT NOT NULL
      )
    ''');
    await db.insert(
      'schema_migrations',
      {
        'name': 'order_customer_id_backfill_v1',
        'applied_at': DateTime.now().toIso8601String(),
      },
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
  }

  Future<void> _ensureMachinesColumns(Database db) async {
    try {
      final List<Map<String, dynamic>> info = await db.rawQuery(
        "PRAGMA table_info(machines)",
      );
      final existing = info.map((r) => r['name'] as String).toSet();

      if (!existing.contains('machine_type')) {
        await db.execute(
          "ALTER TABLE machines ADD COLUMN machine_type TEXT DEFAULT 'cuci'",
        );
      }
      if (!existing.contains('sort_order')) {
        await db.execute(
          "ALTER TABLE machines ADD COLUMN sort_order INTEGER DEFAULT 0",
        );
      }
      if (!existing.contains('external_id')) {
        await db.execute(
          "ALTER TABLE machines ADD COLUMN external_id TEXT",
        );
      }
      if (!existing.contains('provider')) {
        await db.execute(
          "ALTER TABLE machines ADD COLUMN provider TEXT DEFAULT 'manual'",
        );
      }
      if (!existing.contains('is_active')) {
        await db.execute(
          "ALTER TABLE machines ADD COLUMN is_active INTEGER DEFAULT 1",
        );
      }
    } catch (e) {
      print('Error ensuring machines columns: $e');
    }
  }

  Future<void> _ensureOrderAssignmentColumns(Database db) async {
    try {
      final List<Map<String, dynamic>> info = await db.rawQuery(
        "PRAGMA table_info(orders)",
      );
      final existing = info.map((r) => r['name'] as String).toSet();

      if (!existing.contains('assigned_machine_id')) {
        await db.execute(
          "ALTER TABLE orders ADD COLUMN assigned_machine_id INTEGER",
        );
      }
      if (!existing.contains('machine_started_at')) {
        await db.execute(
          "ALTER TABLE orders ADD COLUMN machine_started_at TEXT",
        );
      }
    } catch (e) {
      print('Error ensuring order assignment columns: $e');
    }
  }

  Future<void> _ensureMachineUsageHistoryTable(Database db) async {
    try {
      final List<Map<String, dynamic>> tables = await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='table' AND name='machine_usage_history'",
      );
      if (tables.isEmpty) {
        await db.execute('''
          CREATE TABLE machine_usage_history (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            order_id INTEGER NOT NULL,
            machine_id INTEGER NOT NULL,
            machine_name TEXT NOT NULL,
            customer_name TEXT NOT NULL,
            status TEXT NOT NULL DEFAULT 'Success',
            error_message TEXT,
            started_at TEXT NOT NULL,
            created_at TEXT NOT NULL,
            FOREIGN KEY (order_id) REFERENCES orders (id),
            FOREIGN KEY (machine_id) REFERENCES machines (id)
          )
        ''');
      } else {
        final List<Map<String, dynamic>> info = await db.rawQuery(
          "PRAGMA table_info(machine_usage_history)",
        );
        final existing = info.map((r) => r['name'] as String).toSet();
        if (!existing.contains('status')) {
          await db.execute(
            "ALTER TABLE machine_usage_history ADD COLUMN status TEXT NOT NULL DEFAULT 'Success'",
          );
        }
        if (!existing.contains('error_message')) {
          await db.execute(
            "ALTER TABLE machine_usage_history ADD COLUMN error_message TEXT",
          );
        }
      }
    } catch (e) {
      print('Error ensuring machine_usage_history table: $e');
    }
  }

  static String normalizePhone(String? p) {
    if (p == null) return '';
    String clean = p.replaceAll(RegExp(r'[^0-9]'), '');
    if (clean.isEmpty) return '';
    if (clean.startsWith('620')) {
      clean = '62${clean.substring(3)}';
    } else if (clean.startsWith('0')) {
      clean = '62${clean.substring(1)}';
    } else if (!clean.startsWith('62')) {
      clean = '62$clean';
    }
    // Reject dummy/short numbers (e.g. '0', '62', '+62', '+628', '-'). Valid Indonesian numbers have >= 9 digits
    if (clean.length < 9 || clean == '62') return '';
    return clean;
  }

  /// Normalizes user-entered Indonesian phone number for storage as "+628..." without double prefixing.
  static String formatPhoneForStorage(String? raw) {
    final trimmed = raw?.trim() ?? '';
    if (trimmed.isEmpty) return '';
    String digitsOnly = trimmed.replaceAll(RegExp(r'[^0-9]'), '');
    if (digitsOnly.isEmpty) return '';
    if (digitsOnly.startsWith('620') && digitsOnly.length >= 11) {
      digitsOnly = '62${digitsOnly.substring(3)}';
    }
    if (digitsOnly.startsWith('62') && digitsOnly.length >= 10) {
      return '+$digitsOnly';
    } else if (digitsOnly.startsWith('0')) {
      return '+62${digitsOnly.substring(1)}';
    } else {
      return '+62$digitsOnly';
    }
  }

  /// Safe anti-collision matcher for legacy orders where customer_id is null.
  static bool doesLegacyOrderMatchCustomer({
    required String? orderName,
    required String? orderPhone,
    required String custName,
    required String custPhone,
  }) {
    final cleanOrderPhone = normalizePhone(orderPhone);
    final cleanCustPhone = normalizePhone(custPhone);
    final cleanOrderName = (orderName ?? '').trim().toLowerCase();
    final cleanCustName = custName.trim().toLowerCase();

    if (cleanCustPhone.isNotEmpty && cleanOrderPhone.isNotEmpty) {
      return cleanOrderPhone == cleanCustPhone;
    }
    if (cleanCustName.isNotEmpty && cleanCustName != 'pelanggan' && cleanCustName != '-') {
      if (cleanOrderName == cleanCustName) {
        if (cleanCustPhone.isNotEmpty && cleanOrderPhone.isNotEmpty && cleanCustPhone != cleanOrderPhone) {
          return false;
        }
        return true;
      }
    }
    return false;
  }

  static Map<String, dynamic>? findCustomerInList(List<Map<String, dynamic>> customers, {String? name, String? phone}) {
    final cleanName = name?.trim().toLowerCase() ?? '';
    final cleanPhone = normalizePhone(phone);

    // 1. Prioritize normalized phone match (most unique identifier)
    if (cleanPhone.isNotEmpty) {
      for (var row in customers) {
        final rawPhone = row['phone']?.toString() ?? '';
        final decPhone = normalizePhone(rawPhone.isNotEmpty ? DbEncryptionHelper.decrypt(rawPhone) : '');
        if (decPhone.isNotEmpty && decPhone == cleanPhone) {
          return row;
        }
      }
    }

    // 2. Case-insensitive, trimmed name match (safe against phone collision)
    if (cleanName.isNotEmpty && cleanName != 'pelanggan' && cleanName != '-') {
      for (var row in customers) {
        final rawPhone = row['phone']?.toString() ?? '';
        final decPhone = normalizePhone(rawPhone.isNotEmpty ? DbEncryptionHelper.decrypt(rawPhone) : '');
        // If both have phones and they don't match, this is a different person with the same name!
        if (cleanPhone.isNotEmpty && decPhone.isNotEmpty && cleanPhone != decPhone) {
          continue;
        }
        final rawName = row['name']?.toString() ?? '';
        final decName = rawName.isNotEmpty ? DbEncryptionHelper.decrypt(rawName).trim().toLowerCase() : '';
        if (decName == cleanName) {
          return row;
        }
      }
    }

    return null;
  }

  /// Returns true when an order is eligible to count toward loyalty/lifetime stats
  /// (excludes cancelled orders and unpaid expired/cancelled/denied QRIS orders).
  static bool isOrderEligibleForLoyalty(Order order) {
    final st = order.status.trim().toLowerCase();
    if (st == 'cancelled' || st == 'canceled' || st == 'batal') return false;
    final qs = (order.qrisStatus ?? '').trim().toLowerCase();
    if (!order.isPaid &&
        (qs == 'expire' || qs == 'expired' || qs == 'cancel' || qs == 'cancelled' || qs == 'deny')) {
      return false;
    }
    return true;
  }

  /// Queries total coupons transferred IN and OUT for [customerId] from `coupon_transfer_logs`.
  Future<Map<String, int>> _getCouponTransferTotals(DatabaseExecutor db, int customerId) async {
    try {
      final rows = await db.rawQuery('''
        SELECT
          COALESCE(SUM(CASE WHEN to_customer_id = ? THEN amount ELSE 0 END), 0) AS total_in,
          COALESCE(SUM(CASE WHEN from_customer_id = ? THEN amount ELSE 0 END), 0) AS total_out
        FROM coupon_transfer_logs
        WHERE to_customer_id = ? OR from_customer_id = ?
      ''', [customerId, customerId, customerId, customerId]);
      if (rows.isNotEmpty) {
        final tIn = (rows.first['total_in'] as num?)?.toInt() ?? 0;
        final tOut = (rows.first['total_out'] as num?)?.toInt() ?? 0;
        return {'in': tIn, 'out': tOut, 'net': tIn - tOut};
      }
    } catch (_) {}
    return {'in': 0, 'out': 0, 'net': 0};
  }

  // Order-related methods
  Future<int> insertOrder(Order order, {bool deductStock = false}) async {
    final db = await database;
    int loyaltyThreshold = 5;
    if (order.loyaltyClaimed && order.stampsUsed <= 0) {
      try {
        final prefs = await SharedPreferences.getInstance();
        loyaltyThreshold = prefs.getInt('loyalty_wash_threshold') ?? 5;
      } catch (_) {}
    }
    int orderId = 0;

    final String? cleanClientOrderId =
        (order.clientOrderId != null && order.clientOrderId!.trim().isNotEmpty)
            ? order.clientOrderId!.trim()
            : null;
    final String? cleanQrisId =
        (order.qrisId != null && order.qrisId!.trim().isNotEmpty)
            ? order.qrisId!.trim()
            : null;

    await db.transaction((txn) async {
      // 0. Atomic idempotency guard: prevent duplicate orders from double-tap, QRIS race, or retry.
      if (cleanClientOrderId != null) {
        final existingByCid = await txn.query(
          'orders',
          columns: ['id', 'is_paid'],
          where: 'client_order_id = ?',
          whereArgs: [cleanClientOrderId],
          limit: 1,
        );
        if (existingByCid.isNotEmpty) {
          final dupId = (existingByCid.first['id'] as num).toInt();
          final wasPaid = (existingByCid.first['is_paid'] as num?)?.toInt() == 1;
          if (!wasPaid && order.isPaid) {
            await txn.update(
              'orders',
              {
                'is_paid': 1,
                'paid_amount': order.paidAmount > 0 ? order.paidAmount : order.totalAmount,
                'payment_method': order.paymentMethod,
                'payment_timestamp': (order.paymentTimestamp ?? DateTime.now()).toIso8601String(),
                'qris_status': order.qrisStatus ?? 'settlement',
              },
              where: 'id = ?',
              whereArgs: [dupId],
            );
          }
          orderId = dupId;
          return;
        }
      }
      if (cleanQrisId != null) {
        final existingByQris = await txn.query(
          'orders',
          columns: ['id', 'is_paid'],
          where: 'qris_id = ?',
          whereArgs: [cleanQrisId],
          limit: 1,
        );
        if (existingByQris.isNotEmpty) {
          final dupId = (existingByQris.first['id'] as num).toInt();
          final wasPaid = (existingByQris.first['is_paid'] as num?)?.toInt() == 1;
          if (!wasPaid && order.isPaid) {
            await txn.update(
              'orders',
              {
                'is_paid': 1,
                'paid_amount': order.paidAmount > 0 ? order.paidAmount : order.totalAmount,
                'payment_method': order.paymentMethod,
                'payment_timestamp': (order.paymentTimestamp ?? DateTime.now()).toIso8601String(),
                'qris_status': order.qrisStatus ?? 'settlement',
              },
              where: 'id = ?',
              whereArgs: [dupId],
            );
          }
          orderId = dupId;
          return;
        }
      }

      // 1. Pre-calculate loyalty item counts using strict machineType classification
      int washQty = 0;
      int dryQty = 0;
      int ironQty = 0;
      int storeQty = 0;

      final bool eligibleForLoyalty = isOrderEligibleForLoyalty(order);
      if (eligibleForLoyalty) {
        for (var item in order.items) {
          final nameLower = item.itemName.toLowerCase();
          final mType = (item.machineType ?? '').toLowerCase().trim();
          final bool isPaket = mType == 'paket_cuci_kering';
          final bool isWash = isWashOrderItem(item);
          final bool isDry = isDryOrderItem(item);
          final bool isIron = !isWash && !isDry && (mType == 'gosok' || mType == 'iron' ||
              (mType.isEmpty && (nameLower.contains('gosok') || nameLower.contains('setrika') || nameLower.contains('iron') || nameLower.contains('lipat'))));

          if (isPaket) {
            if (item.earnLoyalty && item.price > 0) {
              washQty += item.quantity;
            }
            dryQty += item.quantity;
          } else if (isWash) {
            if (item.earnLoyalty && item.price > 0) {
              washQty += item.quantity;
            }
          } else if (isDry) {
            dryQty += item.quantity;
          } else if (isIron) {
            ironQty += item.quantity;
          } else {
            storeQty += item.quantity;
          }
        }
      }

      final int effectiveStampsUsed = order.loyaltyClaimed
          ? (order.stampsUsed > 0 ? order.stampsUsed : loyaltyThreshold)
          : 0;

      // 2. Atomically resolve/update/insert customer FIRST so order gets an exact customer_id
      final customerNameClean = order.customerName.trim();
      final customerPhoneClean = order.customerPhone?.trim();
      final isGenericName = customerNameClean.isEmpty || customerNameClean.toLowerCase() == 'pelanggan' || customerNameClean == '-';
      final hasValidPhone = normalizePhone(customerPhoneClean).isNotEmpty;

      int resolvedCustomerId = -1;

      if (customerNameClean.isNotEmpty && (!isGenericName || hasValidPhone)) {
        final allExisting = await txn.query('customers');
        Map<String, dynamic>? custMap;

        if (order.customerId != null && order.customerId! > 0) {
          for (final row in allExisting) {
            if (row['id'] == order.customerId) {
              custMap = row;
              break;
            }
          }
        }
        custMap ??= findCustomerInList(allExisting, name: customerNameClean, phone: customerPhoneClean);

        if (custMap != null) {
          final custId = custMap['id'] as int;
          resolvedCustomerId = custId;

          int activeStamps = (custMap['wash_count_active'] as num?)?.toInt() ?? 0;
          int lifetimeWash = (custMap['wash_count_lifetime'] as num?)?.toInt() ?? 0;
          int rewardsClaimed = (custMap['rewards_claimed_count'] as num?)?.toInt() ?? 0;
          int lifetimeDry = (custMap['dry_count_lifetime'] as num?)?.toInt() ?? 0;
          int lifetimeStore = (custMap['store_item_count_lifetime'] as num?)?.toInt() ?? 0;
          int lifetimeIron = (custMap['iron_count_lifetime'] as num?)?.toInt() ?? 0;
          int lifetimeSpent = (custMap['total_spent_lifetime'] as num?)?.toInt() ?? 0;

          final int paidWashQty = washQty;

          int totalActiveStamps = activeStamps + paidWashQty;
          if (order.loyaltyClaimed && eligibleForLoyalty) {
            totalActiveStamps = (totalActiveStamps - effectiveStampsUsed).clamp(0, 999999);
            rewardsClaimed += 1;
          }

          activeStamps = totalActiveStamps;
          lifetimeWash += paidWashQty;
          lifetimeDry += dryQty;
          lifetimeStore += storeQty;
          lifetimeIron += ironQty;
          if (eligibleForLoyalty) {
            lifetimeSpent += order.totalAmount;
          }

          final Map<String, dynamic> updateData = {
            'wash_count_active': activeStamps,
            'wash_count_lifetime': lifetimeWash,
            'rewards_claimed_count': rewardsClaimed,
            'dry_count_lifetime': lifetimeDry,
            'store_item_count_lifetime': lifetimeStore,
            'iron_count_lifetime': lifetimeIron,
            'total_spent_lifetime': lifetimeSpent,
          };
          final existingPhone = DbEncryptionHelper.decrypt(custMap['phone']?.toString() ?? '');
          if (existingPhone.isEmpty && hasValidPhone && customerPhoneClean != null) {
            final formattedPhone = formatPhoneForStorage(customerPhoneClean);
            final normNew = normalizePhone(formattedPhone);
            final phoneTaken = allExisting.any((row) {
              if (row['id'] == custId) return false;
              final rp = DbEncryptionHelper.decrypt(row['phone']?.toString() ?? '');
              return normalizePhone(rp) == normNew;
            });
            if (!phoneTaken && formattedPhone.isNotEmpty) {
              updateData['phone'] = DbEncryptionHelper.encrypt(formattedPhone);
            }
          }

          await txn.update(
            'customers',
            updateData,
            where: 'id = ?',
            whereArgs: [custId],
          );
        } else {
          final int paidWashQty = washQty;
          int activeStamps = paidWashQty;
          int rewardsClaimed = 0;
          if (order.loyaltyClaimed && eligibleForLoyalty) {
            activeStamps = (activeStamps - effectiveStampsUsed).clamp(0, 999999);
            rewardsClaimed = 1;
          }

          final storedPhone = (hasValidPhone && customerPhoneClean != null)
              ? formatPhoneForStorage(customerPhoneClean)
              : '';
          resolvedCustomerId = await txn.insert('customers', {
            'name': DbEncryptionHelper.encrypt(customerNameClean),
            'phone': storedPhone.isNotEmpty ? DbEncryptionHelper.encrypt(storedPhone) : '',
            'address': null,
            'created_at': DateTime.now().toIso8601String(),
            'wash_count_active': activeStamps,
            'wash_count_lifetime': paidWashQty,
            'rewards_claimed_count': rewardsClaimed,
            'dry_count_lifetime': dryQty,
            'store_item_count_lifetime': storeQty,
            'iron_count_lifetime': ironQty,
            'total_spent_lifetime': eligibleForLoyalty ? order.totalAmount : 0,
          });
        }
      }

      // 3. Insert the order bound to resolvedCustomerId
      orderId = await txn.insert('orders', {
        'customer_id': resolvedCustomerId,
        'customer_name': DbEncryptionHelper.encrypt(order.customerName),
        'customer_phone': order.customerPhone != null ? DbEncryptionHelper.encrypt(order.customerPhone!) : null,
        'order_date': order.orderDate.toIso8601String(),
        'total_amount': order.totalAmount,
        'status': order.status,
        'user_id': order.userId,
        'is_paid': order.isPaid ? 1 : 0,
        'paid_amount': order.paidAmount,
        'payment_method': order.paymentMethod,
        'qris_url': order.qrisUrl,
        'qris_id': cleanQrisId,
        'qris_created_at': order.qrisCreatedAt?.toIso8601String(),
        'qris_status': order.qrisStatus ?? 'pending',
        'payment_timestamp': order.paymentTimestamp?.toIso8601String(),
        'assigned_machine_id': order.assignedMachineId,
        'machine_started_at': order.machineStartedAt?.toIso8601String(),
        'loyalty_claimed': order.loyaltyClaimed ? 1 : 0,
        'wash_sequence': order.washSequence,
        'stamps_used': effectiveStampsUsed > 0 ? effectiveStampsUsed : order.stampsUsed,
        'cash_received': order.cashReceived,
        'change_amount': order.changeAmount,
        'client_order_id': cleanClientOrderId,
      });

      // 4. Insert all order items (and atomically decrement stock if requested)
      for (var item in order.items) {
        await txn.insert('order_items', {
          'order_id': orderId,
          'item_id': item.itemId,
          'item_name': item.itemName,
          'quantity': item.quantity,
          'price': item.price,
          'note': item.note != null ? DbEncryptionHelper.encrypt(item.note!) : null,
          'earn_loyalty': item.earnLoyalty ? 1 : 0,
        });
        if (deductStock && item.itemId > 0 && item.quantity > 0) {
          await txn.rawUpdate(
            'UPDATE transactions SET stock = MAX(0, COALESCE(stock, 0) - ?) WHERE id = ? AND is_unlimited_stock = 0 AND stock IS NOT NULL',
            [item.quantity, item.itemId],
          );
        }
      }
    });

    return orderId;
  }

  Future<List<Order>> getAllOrders({int? userId}) async {
    final db = await database;
    final List<Map<String, dynamic>> orderMaps = await db.query(
      'orders',
      where: userId != null ? 'user_id = ?' : null,
      whereArgs: userId != null ? [userId] : null,
      orderBy: 'order_date DESC',
    );

    return Future.wait(
      orderMaps.map((orderMap) async {
        final List<Map<String, dynamic>> itemMaps = await db.rawQuery('''
          SELECT oi.*, t.machine_type, t.earn_loyalty as item_earn_loyalty
          FROM order_items oi
          LEFT JOIN transactions t ON oi.item_id = t.id
          WHERE oi.order_id = ?
        ''', [orderMap['id']]);

        final items = itemMaps.map((item) => OrderItem.fromMap(item)).toList();
        return Order.fromMap(orderMap, items);
      }),
    );
  }

  Future<List<Order>> getOrdersByDate(String date) async {
    final db = await database;
    final List<Map<String, dynamic>> orderMaps = await db.query(
      'orders',
      where: "order_date LIKE ?",
      whereArgs: ['$date%'],
      orderBy: 'order_date DESC',
    );

    return Future.wait(
      orderMaps.map((orderMap) async {
        final List<Map<String, dynamic>> itemMaps = await db.rawQuery('''
          SELECT oi.*, t.machine_type, t.earn_loyalty as item_earn_loyalty
          FROM order_items oi
          LEFT JOIN transactions t ON oi.item_id = t.id
          WHERE oi.order_id = ?
        ''', [orderMap['id']]);

        final items = itemMaps.map((item) => OrderItem.fromMap(item)).toList();
        return Order.fromMap(orderMap, items);
      }),
    );
  }

  Future<Order?> getOrder(int id) async {
    final db = await database;
    final List<Map<String, dynamic>> orderMaps = await db.query(
      'orders',
      where: 'id = ?',
      whereArgs: [id],
    );

    if (orderMaps.isEmpty) return null;

    final List<Map<String, dynamic>> itemMaps = await db.rawQuery('''
      SELECT oi.*, t.machine_type, t.earn_loyalty as item_earn_loyalty
      FROM order_items oi
      LEFT JOIN transactions t ON oi.item_id = t.id
      WHERE oi.order_id = ?
    ''', [id]);

    final items = itemMaps.map((item) => OrderItem.fromMap(item)).toList();
    return Order.fromMap(orderMaps.first, items);
  }

  Future<int> updateOrderStatus(int id, String status) async {
    final db = await database;
    return await db.update(
      'orders',
      {'status': status},
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  Future<int> updateOrder(Order order) async {
    if (order.id == null) return 0;

    final db = await database;
    int result = 0;

    await db.transaction((txn) async {
      // Update the order
      result = await txn.update(
        'orders',
        {
          'customer_name': DbEncryptionHelper.encrypt(order.customerName),
          'customer_phone': order.customerPhone != null ? DbEncryptionHelper.encrypt(order.customerPhone!) : null,
          'order_date': order.orderDate.toIso8601String(),
          'total_amount': order.totalAmount,
          'status': order.status,
          'user_id': order.userId,
          'is_paid': order.isPaid ? 1 : 0,
          'paid_amount': order.paidAmount,
          'payment_method': order.paymentMethod,
          'qris_url': order.qrisUrl,
          'qris_id': order.qrisId,
          'qris_created_at': order.qrisCreatedAt?.toIso8601String(),
          'qris_status': order.qrisStatus ?? 'pending',
          'payment_timestamp': order.paymentTimestamp?.toIso8601String(),
          'assigned_machine_id': order.assignedMachineId,
          'machine_started_at': order.machineStartedAt?.toIso8601String(),
          'loyalty_claimed': order.loyaltyClaimed ? 1 : 0,
          'wash_sequence': order.washSequence,
          'stamps_used': order.stampsUsed,
          'cash_received': order.cashReceived,
          'change_amount': order.changeAmount,
        },
        where: 'id = ?',
        whereArgs: [order.id],
      );

      // Delete all existing order items
      await txn.delete(
        'order_items',
        where: 'order_id = ?',
        whereArgs: [order.id],
      );

      // Insert new order items
      for (var item in order.items) {
        await txn.insert('order_items', {
          'order_id': order.id,
          'item_id': item.itemId,
          'item_name': item.itemName,
          'quantity': item.quantity,
          'price': item.price,
          'note': item.note != null ? DbEncryptionHelper.encrypt(item.note!) : null,
          'earn_loyalty': item.earnLoyalty ? 1 : 0,
        });
      }
    });

    return result;
  }

  Future<int> updateOrderPaymentStatus(int id, bool isPaid) async {
    final db = await database;
    return await db.update(
      'orders',
      {'is_paid': isPaid ? 1 : 0},
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  /// Get pending QRIS orders that need automated status check (only within last 24h)
  Future<List<Order>> getPendingQrisOrders() async {
    final db = await database;
    final List<Map<String, dynamic>> orderMaps = await db.rawQuery('''
      SELECT * FROM orders
      WHERE is_paid = 0
        AND qris_id IS NOT NULL
        AND qris_id != ''
        AND LOWER(COALESCE(qris_status, 'pending')) NOT IN ('expire', 'expired', 'cancel', 'cancelled', 'deny')
        AND (payment_method LIKE '%QRIS%' OR payment_method LIKE '%qris%')
      ORDER BY id DESC
    ''');

    final List<Order> orders = [];
    for (var orderMap in orderMaps) {
      final List<Map<String, dynamic>> itemMaps = await db.rawQuery('''
        SELECT oi.*, t.machine_type, t.earn_loyalty as item_earn_loyalty
        FROM order_items oi
        LEFT JOIN transactions t ON oi.item_id = t.id
        WHERE oi.order_id = ?
      ''', [orderMap['id']]);

      final items = itemMaps.map((item) => OrderItem.fromMap(item)).toList();
      orders.add(Order.fromMap(orderMap, items));
    }
    return orders;
  }

  /// Mark pending QRIS order as successfully paid (Settlement / Lunas Otomatis)
  Future<void> updateOrderQrisPaymentSuccess(int orderId, {String? paymentTimestamp, String? qrisStatus}) async {
    final db = await database;
    final nowStr = paymentTimestamp ?? DateTime.now().toIso8601String();
    await db.rawUpdate('''
      UPDATE orders
      SET is_paid = 1,
          paid_amount = total_amount,
          payment_method = 'QRIS Dinamis (Lunas Otomatis)',
          payment_timestamp = ?,
          qris_status = ?
      WHERE id = ?
    ''', [nowStr, qrisStatus ?? 'settlement', orderId]);
  }

  /// Update / re-generate QRIS data for an existing order with a fresh 24h validity window
  Future<void> updateOrderQrisDetails(
    int orderId, {
    required String qrisId,
    required String qrisUrl,
    required DateTime qrisCreatedAt,
    String qrisStatus = 'pending',
  }) async {
    final db = await database;
    await db.rawUpdate('''
      UPDATE orders
      SET qris_id = ?,
          qris_url = ?,
          qris_created_at = ?,
          qris_status = ?,
          payment_method = 'QRIS Dinamis (Tertunda)'
      WHERE id = ?
    ''', [qrisId, qrisUrl, qrisCreatedAt.toIso8601String(), qrisStatus, orderId]);
  }

  /// Update QRIS status flag (e.g. 'expire', 'cancel', 'pending')
  Future<void> updateOrderQrisStatus(int orderId, String qrisStatus) async {
    final db = await database;
    await db.rawUpdate('''
      UPDATE orders
      SET qris_status = ?
      WHERE id = ?
    ''', [qrisStatus, orderId]);
  }

  Future<int> insertTransaction(TransactionModel transaction) async {
    final db = await database;
    return await db.insert('transactions', transaction.toMap());
  }

  Future<List<TransactionModel>> getAllTransactions() async {
    final db = await database;
    final List<Map<String, dynamic>> maps = await db.query(
      'transactions',
      orderBy: 'created_at DESC',
    );

    return List.generate(maps.length, (i) {
      return TransactionModel.fromMap(maps[i]);
    });
  }

  Future<TransactionModel?> getTransaction(int id) async {
    final db = await database;
    final List<Map<String, dynamic>> maps = await db.query(
      'transactions',
      where: 'id = ?',
      whereArgs: [id],
    );

    if (maps.isEmpty) return null;
    return TransactionModel.fromMap(maps.first);
  }

  Future<int> updateTransaction(TransactionModel transaction) async {
    final db = await database;
    return await db.update(
      'transactions',
      transaction.toMap(),
      where: 'id = ?',
      whereArgs: [transaction.id],
    );
  }

  Future<int> deleteTransaction(int id) async {
    final db = await database;
    return await db.delete('transactions', where: 'id = ?', whereArgs: [id]);
  }

  Future<int> assignMachineToOrder(
    int orderId,
    int machineId,
    DateTime startedAt,
  ) async {
    return await updateOrderMachineAssignment(orderId, machineId, startedAt);
  }

  /// Returns true when an [OrderItem] requires a washing machine cycle.
  /// Respects explicit `machineType` first so retail/toko/stok/gosok items (e.g. "Sabun Cuci Piring")
  /// never leak into the washing queue.
  static bool isWashOrderItem(OrderItem item) {
    final mType = (item.machineType ?? '').toLowerCase().trim();
    if (mType == 'cuci' || mType == 'paket_cuci_kering') return true;
    if (mType.isNotEmpty) return false;
    final name = item.itemName.toLowerCase();
    final isExcluded = name.contains('gosok') ||
        name.contains('setrika') ||
        name.contains('iron') ||
        name.contains('lipat') ||
        name.contains('sabun') ||
        name.contains('deterjen') ||
        name.contains('detergen') ||
        name.contains('pewangi') ||
        name.contains('softener') ||
        name.contains('plastik');
    if (isExcluded) return false;
    return name.contains('cuci') || name.contains('wash') || name.contains('basah');
  }

  /// Returns true when an [OrderItem] requires a dryer cycle.
  static bool isDryOrderItem(OrderItem item) {
    final mType = (item.machineType ?? '').toLowerCase().trim();
    if (mType == 'pengering' || mType == 'paket_cuci_kering') return true;
    if (mType.isNotEmpty) return false;
    final name = item.itemName.toLowerCase();
    final isExcluded = name.contains('gosok') ||
        name.contains('setrika') ||
        name.contains('iron') ||
        name.contains('lipat') ||
        name.contains('sabun') ||
        name.contains('deterjen') ||
        name.contains('detergen') ||
        name.contains('pewangi') ||
        name.contains('softener') ||
        name.contains('plastik');
    if (isExcluded) return false;
    return name.contains('kering') || name.contains('pengering') || name.contains('dry');
  }

  Future<Map<String, int>> computeOrderQuotaInTxn(
    DatabaseExecutor txn,
    int orderId, {
    bool countFreshSended = false,
  }) async {
    final itemRows = await txn.rawQuery('''
      SELECT oi.item_name, oi.quantity, t.machine_type
      FROM order_items oi
      LEFT JOIN transactions t ON oi.item_id = t.id
      WHERE oi.order_id = ?
    ''', [orderId]);

    int washTotal = 0;
    int dryTotal = 0;
    for (final it in itemRows) {
      final rawQty = it['quantity'];
      final int qty = rawQty is num
          ? rawQty.ceil()
          : (double.tryParse(rawQty?.toString() ?? '')?.ceil() ?? 0);
      final mType = (it['machine_type']?.toString() ?? '').toLowerCase().trim();
      final nameLower = (it['item_name']?.toString() ?? '').toLowerCase();

      if (mType == 'paket_cuci_kering') {
        washTotal += qty;
        dryTotal += qty;
      } else if (mType == 'cuci') {
        washTotal += qty;
      } else if (mType == 'pengering') {
        dryTotal += qty;
      } else if (mType.isEmpty) {
        final isExcluded = nameLower.contains('gosok') ||
            nameLower.contains('setrika') ||
            nameLower.contains('iron') ||
            nameLower.contains('lipat') ||
            nameLower.contains('sabun') ||
            nameLower.contains('deterjen') ||
            nameLower.contains('detergen') ||
            nameLower.contains('pewangi') ||
            nameLower.contains('softener') ||
            nameLower.contains('plastik');
        if (!isExcluded) {
          final hasWash = nameLower.contains('cuci') ||
              nameLower.contains('wash') ||
              nameLower.contains('basah');
          final hasDry = nameLower.contains('kering') ||
              nameLower.contains('pengering') ||
              nameLower.contains('dry');
          if (hasWash && hasDry) {
            washTotal += qty;
            dryTotal += qty;
          } else if (hasDry) {
            dryTotal += qty;
          } else if (hasWash) {
            washTotal += qty;
          }
        }
      }
    }

    final usageRows = await txn.rawQuery('''
      SELECT h.status, h.started_at, h.machine_name, m.machine_type, m.key AS machine_key
      FROM machine_usage_history h
      LEFT JOIN machines m ON h.machine_id = m.id
      WHERE h.order_id = ? AND h.status IN ('Success', 'Bypass Clear', 'Sended')
    ''', [orderId]);

    final cutoff = DateTime.now().subtract(const Duration(minutes: 3));
    int washUsed = 0;
    int dryUsed = 0;
    for (final u in usageRows) {
      final status = (u['status']?.toString() ?? '').trim();
      if (status == 'Sended') {
        if (!countFreshSended) continue;
        final startedStr = (u['started_at']?.toString() ?? '').trim();
        final startedDt = DateTime.tryParse(startedStr);
        if (startedDt == null || startedDt.isBefore(cutoff)) continue;
      }
      final mType = (u['machine_type']?.toString() ?? '').toLowerCase().trim();
      final mKey = (u['machine_key']?.toString() ?? '').toLowerCase().trim();
      final mName = (u['machine_name']?.toString() ?? '').toLowerCase();
      if (mType == 'pengering' || mKey == 'pengering') {
        dryUsed++;
      } else if (mType == 'cuci' || mKey == 'cuci') {
        washUsed++;
      } else if (mName.contains('bypass clear (pengering)') ||
          mName.contains('pengering') ||
          mName.contains('kering') ||
          mName.contains('dry')) {
        dryUsed++;
      } else if (mName.contains('bypass clear (cuci)') ||
          mName.contains('cuci') ||
          mName.contains('wash')) {
        washUsed++;
      }
    }

    return {
      'washTotal': washTotal,
      'dryTotal': dryTotal,
      'washUsed': washUsed,
      'dryUsed': dryUsed,
    };
  }

  Future<Map<String, int>> _computeOrderQuotaInTxn(
    DatabaseExecutor txn,
    int orderId, {
    bool countFreshSended = false,
  }) =>
      computeOrderQuotaInTxn(txn, orderId, countFreshSended: countFreshSended);

  Future<void> _assignOrderToMachineInTxn(
    DatabaseExecutor txn,
    int orderId,
    int machineId,
    DateTime startedAt,
  ) async {
    final prevOrders = await txn.query(
      'orders',
      columns: ['id'],
      where: "assigned_machine_id = ? AND LOWER(status) NOT IN ('completed', 'finished') AND id != ?",
      whereArgs: [machineId, orderId],
    );

    for (final prev in prevOrders) {
      final prevId = prev['id'] as int;
      final q = await _computeOrderQuotaInTxn(txn, prevId);
      final remainingWash = (q['washTotal']! - q['washUsed']!).clamp(0, 999999);
      final remainingDry = (q['dryTotal']! - q['dryUsed']!).clamp(0, 999999);

      if (remainingWash == 0 && remainingDry == 0) {
        await txn.update(
          'orders',
          {'status': 'Finished'},
          where: 'id = ?',
          whereArgs: [prevId],
        );
      }
    }

    await txn.update(
      'orders',
      {
        'assigned_machine_id': machineId,
        'machine_started_at': startedAt.toIso8601String(),
        'status': 'Proses',
      },
      where: 'id = ?',
      whereArgs: [orderId],
    );
  }

  // New simplified method: hanya update machine assignment dan status
  Future<int> updateOrderMachineAssignment(
    int orderId,
    int machineId,
    DateTime startedAt,
  ) async {
    final db = await database;
    await db.transaction((txn) async {
      await _assignOrderToMachineInTxn(txn, orderId, machineId, startedAt);
    });
    return 1;
  }

  /// Atomically checks remaining quota for [serviceCategory] ('cuci' or 'pengering')
  /// and reserves one `'Sended'` row in `machine_usage_history` inside a single DB transaction.
  Future<Map<String, dynamic>> reserveMachineUsageWithQuotaCheck({
    required int orderId,
    required int machineId,
    required String machineName,
    required String customerName,
    required String serviceCategory,
    required DateTime startedAt,
  }) async {
    final db = await database;
    return await db.transaction((txn) async {
      final q = await _computeOrderQuotaInTxn(txn, orderId, countFreshSended: true);
      final bool isDry = serviceCategory.toLowerCase() == 'pengering';
      final int total = isDry ? q['dryTotal']! : q['washTotal']!;
      final int used = isDry ? q['dryUsed']! : q['washUsed']!;

      if (total <= 0 || used >= total) {
        return {
          'ok': false,
          'used': used,
          'total': total,
          'error':
              'Kuota ${isDry ? 'pengering' : 'mesin cuci'} untuk nota #$orderId sudah terpakai penuh ($used/$total).',
        };
      }

      final historyId = await txn.insert('machine_usage_history', {
        'order_id': orderId,
        'machine_id': machineId,
        'machine_name': machineName,
        'customer_name': customerName,
        'status': 'Sended',
        'error_message': null,
        'started_at': startedAt.toIso8601String(),
        'created_at': DateTime.now().toIso8601String(),
      });

      return {
        'ok': true,
        'historyId': historyId,
        'remainingAfter': total - used - 1,
      };
    });
  }

  /// Upgrades a reserved `'Sended'` usage record to `'Success'` after server confirmation
  /// and marks order assignment if quota is now fulfilled.
  Future<void> confirmReservedUsage({
    required int historyId,
    required int orderId,
    required int machineId,
    required DateTime startedAt,
    required int remainingAfter,
  }) async {
    final db = await database;
    await db.transaction((txn) async {
      await txn.update(
        'machine_usage_history',
        {'status': 'Success', 'error_message': null},
        where: "id = ? AND status IN ('Sended', 'Success')",
        whereArgs: [historyId],
      );
      if (remainingAfter <= 0) {
        await _assignOrderToMachineInTxn(txn, orderId, machineId, startedAt);
      }
    });
  }

  /// Cancels an exact reserved/recorded usage row by ID without affecting earlier runs on the same nota.
  Future<int> cancelUsageById({
    required int historyId,
    String reason = 'Dibatalkan karena gagal menyalakan mesin',
  }) async {
    final db = await database;
    return await db.update(
      'machine_usage_history',
      {'status': 'Cancelled', 'error_message': reason},
      where: "id = ? AND status IN ('Sended', 'Success')",
      whereArgs: [historyId],
    );
  }

  // Decrease quantity for an order_items row by `amount`.
  // If resulting quantity <= 0, the order_items row is deleted.
  Future<int> decreaseOrderItemQuantityById(int orderItemId, int amount) async {
    final db = await database;
    final List<Map<String, dynamic>> maps = await db.query(
      'order_items',
      where: 'id = ?',
      whereArgs: [orderItemId],
    );

    if (maps.isEmpty) return 0;

    final currentQty = maps.first['quantity'] as int? ?? 0;
    final newQty = currentQty - amount;

    if (newQty > 0) {
      return await db.update(
        'order_items',
        {'quantity': newQty},
        where: 'id = ?',
        whereArgs: [orderItemId],
      );
    } else {
      return await db.delete(
        'order_items',
        where: 'id = ?',
        whereArgs: [orderItemId],
      );
    }
  }

  // Record machine usage in history (each individual machine run)
  Future<int> recordMachineUsage({
    required int orderId,
    required int machineId,
    required String machineName,
    required String customerName,
    required DateTime startedAt,
    String status = 'Success',
    String? errorMessage,
  }) async {
    final db = await database;
    return await db.insert('machine_usage_history', {
      'order_id': orderId,
      'machine_id': machineId,
      'machine_name': machineName,
      'customer_name': customerName,
      'status': status,
      'error_message': errorMessage,
      'started_at': startedAt.toIso8601String(),
      'created_at': DateTime.now().toIso8601String(),
    });
  }

  Future<int> updateMachineUsageStatus({
    required int historyId,
    required String status,
    String? errorMessage,
  }) async {
    final db = await database;
    return await db.update(
      'machine_usage_history',
      {
        'status': status,
        if (errorMessage != null) 'error_message': errorMessage,
      },
      where: 'id = ?',
      whereArgs: [historyId],
    );
  }

  /// Marks stale `'Sended'` reservations older than 5 minutes as `'Failed'`
  Future<int> cleanupStuckUsageRecords() async {
    final db = await database;
    final fiveMinutesAgo = DateTime.now().subtract(
      const Duration(minutes: 5),
    );

    return await db.update(
      'machine_usage_history',
      {'status': 'Failed', 'error_message': 'Terhenti (App ditutup/Crash)'},
      where: "status = 'Sended' AND started_at < ?",
      whereArgs: [fiveMinutesAgo.toIso8601String()],
    );
  }

  /// Cancel latest uncompleted usage record for a machine (used when booking expires or is cancelled)
  Future<int> cancelLatestUsageForMachine({
    required int machineId,
    String? customerName,
    int? orderId,
  }) async {
    final db = await database;
    try {
      final String whereClause;
      final List<dynamic> whereArgs;
      if (orderId != null && orderId > 0) {
        whereClause = "machine_id = ? AND order_id = ? AND (status = 'Success' OR status = 'Sended')";
        whereArgs = [machineId, orderId];
      } else if (customerName != null && customerName.isNotEmpty && customerName != '-') {
        whereClause = "machine_id = ? AND (status = 'Success' OR status = 'Sended') AND customer_name = ?";
        whereArgs = [machineId, customerName];
      } else {
        whereClause = "machine_id = ? AND (status = 'Success' OR status = 'Sended')";
        whereArgs = [machineId];
      }

      final rows = await db.query(
        'machine_usage_history',
        where: whereClause,
        whereArgs: whereArgs,
        orderBy: 'id DESC',
        limit: 1,
      );

      if (rows.isNotEmpty) {
        final id = rows.first['id'] as int;
        final res = await db.update(
          'machine_usage_history',
          {
            'status': 'Cancelled',
            'error_message': 'Booking expired atau dibatalkan kasir',
          },
          where: 'id = ?',
          whereArgs: [id],
        );
        debugPrint('[DB] Reverted machine_usage_history record id=$id (orderId=${rows.first['order_id']}) for machineId=$machineId to Cancelled');
        return res;
      }
    } catch (e) {
      debugPrint('[DB] Error cancelling latest usage for machine $machineId: $e');
    }
    return 0;
  }

  /// Checks whether completion WA has already been sent for a specific order.
  Future<bool> isOrderWaCompletionSent(int orderId) async {
    if (orderId <= 0) return false;
    final db = await database;
    try {
      final rows = await db.query(
        'orders',
        columns: ['wa_completion_sent'],
        where: 'id = ?',
        whereArgs: [orderId],
        limit: 1,
      );
      if (rows.isNotEmpty) {
        return ((rows.first['wa_completion_sent'] as num?)?.toInt() ?? 0) == 1;
      }
    } catch (e) {
      debugPrint('[DB] Error reading wa_completion_sent for order $orderId: $e');
    }
    return false;
  }

  /// Updates an order's customer_phone securely (formatted & encrypted).
  /// Returns formatted phone if updated, or empty string if input phone is invalid.
  Future<String> updateOrderCustomerPhone(int orderId, String rawPhone) async {
    if (orderId <= 0) return '';
    final formatted = formatPhoneForStorage(rawPhone);
    if (normalizePhone(formatted).isEmpty) return '';
    final db = await database;
    final encrypted = DbEncryptionHelper.encrypt(formatted);
    await db.update(
      'orders',
      {'customer_phone': encrypted},
      where: 'id = ?',
      whereArgs: [orderId],
    );
    return formatted;
  }

  // Get machine usage history with optional type filter
  Future<List<Map<String, dynamic>>> getMachineUsageHistory({String? type}) async {
    final db = await database;
    if (type != null) {
      return await db.rawQuery('''
        SELECT h.*, COALESCE(m.machine_type, CASE WHEN LOWER(h.machine_name) LIKE '%cuci%' OR LOWER(h.machine_name) LIKE '%wash%' THEN 'cuci' ELSE 'pengering' END) as machine_type
        FROM machine_usage_history h
        LEFT JOIN machines m ON h.machine_id = m.id
        WHERE (
          LOWER(COALESCE(m.machine_type, '')) = LOWER(?)
          OR (
            (m.id IS NULL OR h.machine_id = 0)
            AND (
              (LOWER(?) = 'cuci' AND (LOWER(h.machine_name) LIKE '%cuci%' OR LOWER(h.machine_name) LIKE '%wash%'))
              OR (LOWER(?) = 'pengering' AND (LOWER(h.machine_name) LIKE '%pengering%' OR LOWER(h.machine_name) LIKE '%kering%' OR LOWER(h.machine_name) LIKE '%dry%'))
            )
          )
        )
        ORDER BY h.started_at DESC
      ''', [type, type, type]);
    }
    return await db.query('machine_usage_history', orderBy: 'started_at DESC');
  }

  // --- Stock Update & Restock Logs ---
  Future<int> insertStockLog(Map<String, dynamic> log) async {
    final db = await database;
    return await db.insert('stock_logs', log);
  }

  Future<List<Map<String, dynamic>>> getStockLogsByDate(String dateStr, {int? userId}) async {
    final db = await database;
    if (userId != null) {
      return await db.query(
        'stock_logs',
        where: "substr(created_at, 1, 10) = ? AND user_id = ?",
        whereArgs: [dateStr, userId],
        orderBy: 'created_at DESC',
      );
    }
    return await db.query(
      'stock_logs',
      where: "substr(created_at, 1, 10) = ?",
      whereArgs: [dateStr],
      orderBy: 'created_at DESC',
    );
  }

  Future<List<Map<String, dynamic>>> getAllStockLogs({int? userId}) async {
    final db = await database;
    if (userId != null) {
      return await db.query(
        'stock_logs',
        where: "user_id = ?",
        whereArgs: [userId],
        orderBy: 'created_at DESC',
      );
    }
    return await db.query('stock_logs', orderBy: 'created_at DESC');
  }

  // --- Order Drafts Management ---
  Future<int> insertOrderDraft(Map<String, dynamic> draft) async {
    final db = await database;
    return await db.insert('order_drafts', draft);
  }

  Future<List<Map<String, dynamic>>> getAllOrderDrafts() async {
    final db = await database;
    return await db.query('order_drafts', orderBy: 'created_at DESC');
  }

  Future<int> deleteOrderDraft(int id) async {
    final db = await database;
    return await db.delete('order_drafts', where: 'id = ?', whereArgs: [id]);
  }

  Future<int> deleteMultipleOrderDrafts(List<int> ids) async {
    if (ids.isEmpty) return 0;
    final db = await database;
    final placeholders = List.filled(ids.length, '?').join(',');
    return await db.delete('order_drafts', where: 'id IN ($placeholders)', whereArgs: ids);
  }

  Future<int> deleteAllOrderDrafts() async {
    final db = await database;
    return await db.delete('order_drafts');
  }

  Future<void> close() async {
    _initializingDb = null;
    if (_database != null && _database!.isOpen) {
      await _database!.close();
    }
    _database = null;
  }

  Future<void> _ensureDurationDaysColumn(Database db) async {
    try {
      final List<Map<String, dynamic>> columns =
          await db.rawQuery('PRAGMA table_info(transactions)');
      final bool hasDuration =
          columns.any((column) => column['name'] == 'duration_days');

      if (!hasDuration) {
        await db.execute('ALTER TABLE transactions ADD COLUMN duration_days INTEGER');
      }
    } catch (e) {
      print('Error ensuring duration_days column: $e');
    }
  }

  Future<void> _ensureStaffRestockableColumn(Database db) async {
    try {
      final List<Map<String, dynamic>> columns =
          await db.rawQuery('PRAGMA table_info(transactions)');
      final bool hasCol =
          columns.any((column) => column['name'] == 'is_staff_restockable');

      if (!hasCol) {
        await db.execute('ALTER TABLE transactions ADD COLUMN is_staff_restockable INTEGER NOT NULL DEFAULT 0');
      }
    } catch (e) {
      print('Error ensuring is_staff_restockable column: $e');
    }
  }

  Future<void> _ensureEarnLoyaltyColumns(Database db) async {
    try {
      final List<Map<String, dynamic>> transColumns =
          await db.rawQuery('PRAGMA table_info(transactions)');
      final bool hasTransCol =
          transColumns.any((column) => column['name'] == 'earn_loyalty');

      if (!hasTransCol) {
        await db.execute('ALTER TABLE transactions ADD COLUMN earn_loyalty INTEGER NOT NULL DEFAULT 1');
      }

      final List<Map<String, dynamic>> itemColumns =
          await db.rawQuery('PRAGMA table_info(order_items)');
      final bool hasItemCol =
          itemColumns.any((column) => column['name'] == 'earn_loyalty');

      if (!hasItemCol) {
        await db.execute('ALTER TABLE order_items ADD COLUMN earn_loyalty INTEGER NOT NULL DEFAULT 1');
      }
    } catch (e) {
      print('Error ensuring earn_loyalty column: $e');
    }
  }

  Future<void> _onUpgrade(Database db, int oldVersion, int newVersion) async {
    if (oldVersion < 8) {
      // Previous upgrade logic for version 8 (must run before v10 ALTER TABLE transactions)
      await db.execute('DROP TABLE IF EXISTS transactions');
      await db.execute('''
        CREATE TABLE transactions (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          nama TEXT NOT NULL,
          harga INTEGER NOT NULL,
          stock INTEGER,
          is_unlimited_stock INTEGER NOT NULL DEFAULT 0,
          type INTEGER NOT NULL DEFAULT 0,
          parent_id INTEGER,
          is_used INTEGER NOT NULL DEFAULT 0,
          created_at TEXT NOT NULL,
          FOREIGN KEY (parent_id) REFERENCES transactions (id)
        )
      ''');
    }

    if (oldVersion < 9) {
      // Add payment-related columns to orders table if they don't exist
      try {
        await db.execute('''
          ALTER TABLE orders ADD COLUMN payment_method TEXT NOT NULL DEFAULT 'cash'
        ''');
        await db.execute('''
          ALTER TABLE orders ADD COLUMN qris_url TEXT
        ''');
        await db.execute('''
          ALTER TABLE orders ADD COLUMN qris_id TEXT
        ''');
        await db.execute('''
          ALTER TABLE orders ADD COLUMN payment_timestamp TEXT
        ''');
      } catch (e) {
        print('Error upgrading database: $e');
      }
    }

    if (oldVersion < 10) {
      // add machine_type and machine_id to transactions
      try {
        await db.execute(
          "ALTER TABLE transactions ADD COLUMN machine_type TEXT",
        );
        await db.execute(
          "ALTER TABLE transactions ADD COLUMN machine_id INTEGER",
        );
      } catch (e) {
        print('Error adding machine columns: $e');
      }
    }

    if (oldVersion < 12) {
      // create machines table if upgrading from older version (must run before v13 ALTER TABLE machines)
      try {
        await db.execute('''
          CREATE TABLE IF NOT EXISTS machines (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            name TEXT NOT NULL,
            url TEXT NOT NULL,
            key TEXT NOT NULL,
            created_at TEXT NOT NULL
          )
        ''');
      } catch (e) {
        print('Error creating machines table: $e');
      }
    }

    if (oldVersion < 13) {
      // add machine_type to machines table if missing
      try {
        await db.execute(
          "ALTER TABLE machines ADD COLUMN machine_type TEXT DEFAULT 'cuci'",
        );
      } catch (e) {
        print('Error adding machine_type to machines: $e');
      }
    }

    if (oldVersion < 14) {
      // add assigned_machine_id and machine_started_at to orders
      try {
        await db.execute(
          "ALTER TABLE orders ADD COLUMN assigned_machine_id INTEGER",
        );
        await db.execute(
          "ALTER TABLE orders ADD COLUMN machine_started_at TEXT",
        );
      } catch (e) {
        print('Error adding order assignment columns: $e');
      }
    }
  }

  // Check if item has enough stock
  Future<bool> checkStock(int itemId, int quantity) async {
    final db = await database;
    final List<Map<String, dynamic>> maps = await db.query(
      'transactions',
      where: 'id = ?',
      whereArgs: [itemId],
    );

    if (maps.isEmpty) return false;

    final item = TransactionModel.fromMap(maps.first);
    return item.isUnlimitedStock || (item.stock ?? 0) >= quantity;
  }

  // Update stock after order
  Future<bool> updateStockAfterOrder(int itemId, int quantity) async {
    final db = await database;
    final List<Map<String, dynamic>> maps = await db.query(
      'transactions',
      where: 'id = ?',
      whereArgs: [itemId],
    );

    if (maps.isEmpty) return false;

    final item = TransactionModel.fromMap(maps.first);
    if (item.isUnlimitedStock) return true;

    final newStock = (item.stock ?? 0) - quantity;
    if (newStock < 0) return false;

    final rowsAffected = await db.update(
      'transactions',
      {'stock': newStock},
      where: 'id = ?',
      whereArgs: [itemId],
    );

    return rowsAffected > 0;
  }

  // --- Machines CRUD ---
  static int extractMachineSortNumber(String name) {
    final matches = RegExp(r'\d+').allMatches(name).toList();
    if (matches.isEmpty) return 999999;
    return int.tryParse(matches.last.group(0) ?? '') ?? 999999;
  }

  static int compareMachines(MachineModel a, MachineModel b) {
    final sortCmp = a.sortOrder.compareTo(b.sortOrder);
    if (sortCmp != 0) return sortCmp;

    final numA = extractMachineSortNumber(a.name);
    final numB = extractMachineSortNumber(b.name);
    if (numA != numB) return numA.compareTo(numB);

    final nameCmp = a.name.toLowerCase().compareTo(b.name.toLowerCase());
    if (nameCmp != 0) return nameCmp;

    return (a.id ?? 0).compareTo(b.id ?? 0);
  }

  Future<int> insertMachine(MachineModel machine) async {
    final db = await database;
    final map = machine.toMap();
    if (machine.sortOrder <= 0) {
      final res = await db.rawQuery(
        'SELECT COALESCE(MAX(sort_order), 0) AS max_sort FROM machines WHERE COALESCE(is_active, 1) != 0',
      );
      final rawMax = res.isNotEmpty ? res.first['max_sort'] : 0;
      final maxSort = rawMax is int ? rawMax : (int.tryParse('${rawMax ?? 0}') ?? 0);
      map['sort_order'] = maxSort > 0 ? maxSort + 1 : 0;
    }
    return await db.insert('machines', map);
  }

  Future<List<MachineModel>> getAllMachines({String? type}) async {
    final db = await database;
    List<Map<String, dynamic>> maps;
    if (type != null && type.isNotEmpty) {
      maps = await db.query(
        'machines',
        where: 'machine_type = ? AND COALESCE(is_active, 1) != 0',
        whereArgs: [type],
        orderBy: 'sort_order ASC, id ASC',
      );
    } else {
      maps = await db.query(
        'machines',
        where: 'COALESCE(is_active, 1) != 0',
        orderBy: 'sort_order ASC, id ASC',
      );
    }
    final list = maps.map((m) => MachineModel.fromMap(m)).toList();
    list.sort(compareMachines);
    return list;
  }

  Future<void> reorderMachines(List<int> orderedIds) async {
    if (orderedIds.isEmpty) return;
    final db = await database;
    await db.transaction((txn) async {
      for (int i = 0; i < orderedIds.length; i++) {
        await txn.update(
          'machines',
          {'sort_order': i + 1},
          where: 'id = ?',
          whereArgs: [orderedIds[i]],
        );
      }
    });
  }

  Future<void> reorderMachinesByNames(String type, List<String> orderedNames) async {
    final existing = await getAllMachines(type: type);
    if (existing.isEmpty) return;
    final Map<String, MachineModel> byName = {for (var m in existing) m.name: m};
    final List<int> orderedIds = [];
    for (final name in orderedNames) {
      final m = byName[name];
      if (m != null && m.id != null && !orderedIds.contains(m.id!)) {
        orderedIds.add(m.id!);
      }
    }
    for (final m in existing) {
      if (m.id != null && !orderedIds.contains(m.id!)) {
        orderedIds.add(m.id!);
      }
    }
    await reorderMachines(orderedIds);
  }

  Future<MachineModel?> getMachine(int id) async {
    final db = await database;
    final List<Map<String, dynamic>> maps = await db.query(
      'machines',
      where: 'id = ?',
      whereArgs: [id],
    );
    if (maps.isEmpty) return null;
    return MachineModel.fromMap(maps.first);
  }

  Future<int> updateMachine(MachineModel machine) async {
    final db = await database;
    return await db.update(
      'machines',
      machine.toMap(),
      where: 'id = ?',
      whereArgs: [machine.id],
    );
  }

  Future<int> deleteMachine(int id) async {
    final db = await database;
    return await db.delete('machines', where: 'id = ?', whereArgs: [id]);
  }

  // --- Customer Methods ---
  Future<int> insertCustomer(Map<String, dynamic> customer) async {
    final db = await database;
    final id = await db.insert('customers', customer);
    // After inserting, auto-reconcile with historical orders if customer already had past orders
    try {
      final name = DbEncryptionHelper.decrypt(customer['name']?.toString() ?? '');
      final phone = DbEncryptionHelper.decrypt(customer['phone']?.toString() ?? '');
      if (name.isNotEmpty || phone.isNotEmpty) {
        await getCustomerFullStats(customerId: id, name: name, phone: phone);
      }
    } catch (_) {}
    return id;
  }

  /// Reconciles loyalty stamps for all customers against actual order history in SQLite.
  /// Self-heals any desynchronized records where order history has more stamps than customer record.
  Future<void> reconcileAllCustomersLoyalty() async {
    try {
      final db = await database;
      final customers = await db.query('customers');
      if (customers.isEmpty) return;

      final allOrders = await getAllOrders();
      final prefs = await SharedPreferences.getInstance();
      final int loyaltyThreshold = prefs.getInt('loyalty_wash_threshold') ?? 5;

      for (var cust in customers) {
        final custId = cust['id'] as int;
        final rawName = cust['name']?.toString() ?? '';
        final rawPhone = cust['phone']?.toString() ?? '';
        final cleanName = DbEncryptionHelper.decrypt(rawName).trim().toLowerCase();
        final cleanPhone = normalizePhone(DbEncryptionHelper.decrypt(rawPhone));

        if (cleanName.isEmpty && cleanPhone.isEmpty) continue;

        final matchedOrders = allOrders.where((o) {
          if (!isOrderEligibleForLoyalty(o)) return false;
          // 1. Detached / deleted customer or walk-in order must NEVER attach to any customer
          if (o.customerId == -1) return false;
          // 2. Explicitly bound order only matches its owning customer_id
          if (o.customerId != null) {
            return o.customerId == custId;
          }
          // 3. Unlinked legacy order: match safely with anti-collision
          return doesLegacyOrderMatchCustomer(
            orderName: o.customerName,
            orderPhone: o.customerPhone,
            custName: cleanName,
            custPhone: cleanPhone,
          );
        }).toList();

        final transferTotals = await _getCouponTransferTotals(db, custId);
        final int transfersIn = transferTotals['in'] ?? 0;
        final int transfersOut = transferTotals['out'] ?? 0;
        final int netTransferDelta = transferTotals['net'] ?? 0;

        if (matchedOrders.isEmpty && transfersIn == 0 && transfersOut == 0) continue;

        int orderWash = 0;
        int orderDry = 0;
        int orderIron = 0;
        int orderStore = 0;
        int orderSpent = 0;
        int orderClaimed = 0;
        int totalStampsUsedInOrders = 0;

        for (var o in matchedOrders) {
          orderSpent += o.totalAmount;
          if (o.loyaltyClaimed) {
            orderClaimed += 1;
            totalStampsUsedInOrders += (o.stampsUsed > 0 ? o.stampsUsed : loyaltyThreshold);
          }
          for (var it in o.items) {
            final n = it.itemName.toLowerCase();
            final m = (it.machineType ?? '').toLowerCase().trim();
            final bool isPaket = m == 'paket_cuci_kering';
            final bool isWash = isWashOrderItem(it);
            final bool isDry = isDryOrderItem(it);
            final bool isIron = !isWash && !isDry && (m == 'gosok' || m == 'iron' ||
                (m.isEmpty && (n.contains('gosok') || n.contains('setrika') || n.contains('iron') || n.contains('lipat'))));

            if (isPaket) {
              if (it.earnLoyalty && it.price > 0) {
                orderWash += it.quantity;
              }
              orderDry += it.quantity;
            } else if (isWash) {
              if (it.earnLoyalty && it.price > 0) {
                orderWash += it.quantity;
              }
            } else if (isDry) {
              orderDry += it.quantity;
            } else if (isIron) {
              orderIron += it.quantity;
            } else {
              orderStore += it.quantity;
            }
          }
        }

        final int rawOrderActive = (orderWash - totalStampsUsedInOrders).clamp(0, 999999);
        final int calculatedActive = (orderWash - totalStampsUsedInOrders + netTransferDelta).clamp(0, 999999);
        final int currentActive = (cust['wash_count_active'] as num?)?.toInt() ?? 0;
        final int currentLifetime = (cust['wash_count_lifetime'] as num?)?.toInt() ?? 0;
        final int currentClaimed = (cust['rewards_claimed_count'] as num?)?.toInt() ?? 0;
        final int currentDry = (cust['dry_count_lifetime'] as num?)?.toInt() ?? 0;
        final int currentStore = (cust['store_item_count_lifetime'] as num?)?.toInt() ?? 0;
        final int currentIron = (cust['iron_count_lifetime'] as num?)?.toInt() ?? 0;
        final int currentSpent = (cust['total_spent_lifetime'] as num?)?.toInt() ?? 0;

        int nextActive = currentActive;
        if (calculatedActive > currentActive) {
          nextActive = calculatedActive;
        } else if (transfersOut > 0 && rawOrderActive > 0 && currentActive > calculatedActive) {
          // Self-heal historical records where the old reconciliation bounced sender coupons back up.
          nextActive = calculatedActive;
        }
        final int nextClaimed = orderClaimed > currentClaimed ? orderClaimed : currentClaimed;
        final int nextLifetime = orderWash > currentLifetime ? orderWash : currentLifetime;

        if (nextActive != currentActive ||
            nextLifetime != currentLifetime ||
            nextClaimed != currentClaimed ||
            orderDry != currentDry ||
            orderStore != currentStore ||
            orderIron != currentIron ||
            orderSpent != currentSpent) {
          await db.update(
            'customers',
            {
              'wash_count_active': nextActive,
              'wash_count_lifetime': nextLifetime,
              'rewards_claimed_count': nextClaimed,
              'dry_count_lifetime': orderDry,
              'store_item_count_lifetime': orderStore,
              'iron_count_lifetime': orderIron,
              'total_spent_lifetime': orderSpent,
            },
            where: 'id = ?',
            whereArgs: [custId],
          );
        }
      }
    } catch (e) {
      print('[LoyaltyReconcile] Error reconciling customer loyalty: $e');
    }
  }

  Future<List<Map<String, dynamic>>> getAllCustomers() async {
    final db = await database;
    final rows = List<Map<String, dynamic>>.from(await db.query('customers'));
    // Sort by decrypted name (not Base64 ciphertext!)
    rows.sort((a, b) {
      final aName = DbEncryptionHelper.decrypt(a['name']?.toString() ?? '').trim().toLowerCase();
      final bName = DbEncryptionHelper.decrypt(b['name']?.toString() ?? '').trim().toLowerCase();
      return aName.compareTo(bName);
    });
    return rows;
  }

  Future<int> updateCustomer(Map<String, dynamic> customer) async {
    final db = await database;
    final int? custId = customer['id'] as int?;
    if (custId == null) return 0;

    return await db.transaction((txn) async {
      // 1. Fetch existing customer before overwriting so any legacy unlinked orders (customer_id IS NULL)
      // belonging to the old name/phone are anchored to custId first.
      final oldRows = await txn.query('customers', where: 'id = ?', whereArgs: [custId]);
      if (oldRows.isNotEmpty) {
        final oldCust = oldRows.first;
        final oldName = DbEncryptionHelper.decrypt(oldCust['name']?.toString() ?? '');
        final oldPhone = DbEncryptionHelper.decrypt(oldCust['phone']?.toString() ?? '');

        final unlinkedOrders = await txn.query('orders', where: 'customer_id IS NULL');
        for (final oMap in unlinkedOrders) {
          final oName = DbEncryptionHelper.decrypt(oMap['customer_name']?.toString() ?? '');
          final oPhone = oMap['customer_phone'] != null
              ? DbEncryptionHelper.decrypt(oMap['customer_phone'].toString())
              : '';
          if (doesLegacyOrderMatchCustomer(
            orderName: oName,
            orderPhone: oPhone,
            custName: oldName,
            custPhone: oldPhone,
          )) {
            await txn.update(
              'orders',
              {'customer_id': custId},
              where: 'id = ?',
              whereArgs: [oMap['id']],
            );
          }
        }
      }

      // 2. Update customer profile row
      final int updated = await txn.update(
        'customers',
        customer,
        where: 'id = ?',
        whereArgs: [custId],
      );

      // 3. Synchronize customer_name / customer_phone on all orders bound to custId
      // so stale/old phone numbers never linger on active orders or history.
      final Map<String, dynamic> orderContactSync = {};
      if (customer.containsKey('name') && customer['name'] != null) {
        orderContactSync['customer_name'] = customer['name'];
      }
      if (customer.containsKey('phone')) {
        orderContactSync['customer_phone'] = customer['phone'] ?? '';
      }
      if (orderContactSync.isNotEmpty) {
        await txn.update(
          'orders',
          orderContactSync,
          where: 'customer_id = ?',
          whereArgs: [custId],
        );
      }

      return updated;
    });
  }

  Future<int> deleteCustomer(int id) async {
    final db = await database;
    return await db.transaction((txn) async {
      // 1. Detach all orders owned by this customer (customer_id = -1)
      // Financial history stays intact, but loyalty/orders will NEVER re-attach
      // if the same phone number or name is re-added later.
      final oldRows = await txn.query('customers', where: 'id = ?', whereArgs: [id]);
      await txn.update(
        'orders',
        {'customer_id': -1},
        where: 'customer_id = ?',
        whereArgs: [id],
      );

      if (oldRows.isNotEmpty) {
        final oldCust = oldRows.first;
        final oldName = DbEncryptionHelper.decrypt(oldCust['name']?.toString() ?? '');
        final oldPhone = DbEncryptionHelper.decrypt(oldCust['phone']?.toString() ?? '');

        final unlinkedOrders = await txn.query('orders', where: 'customer_id IS NULL');
        for (final oMap in unlinkedOrders) {
          final oName = DbEncryptionHelper.decrypt(oMap['customer_name']?.toString() ?? '');
          final oPhone = oMap['customer_phone'] != null
              ? DbEncryptionHelper.decrypt(oMap['customer_phone'].toString())
              : '';
          if (doesLegacyOrderMatchCustomer(
            orderName: oName,
            orderPhone: oPhone,
            custName: oldName,
            custPhone: oldPhone,
          )) {
            await txn.update(
              'orders',
              {'customer_id': -1},
              where: 'id = ?',
              whereArgs: [oMap['id']],
            );
          }
        }
      }

      // 2. Delete the customer profile
      return await txn.delete('customers', where: 'id = ?', whereArgs: [id]);
    });
  }

  Future<Map<String, dynamic>?> getCustomer(int id) async {
    final db = await database;
    final List<Map<String, dynamic>> maps = await db.query(
      'customers',
      where: 'id = ?',
      whereArgs: [id],
    );
    if (maps.isEmpty) return null;
    return maps.first;
  }

  /// Mentransfer kupon cuci aktif antar pelanggan (dari [fromCustomerId] ke [toCustomerId]).
  /// Berjalan dalam transaksi SQLite atomik agar integritas data terjamin.
  Future<Map<String, dynamic>> transferCustomerCoupons({
    required int fromCustomerId,
    required int toCustomerId,
    required int amount,
  }) async {
    if (fromCustomerId == toCustomerId) {
      return {'success': false, 'error': 'Pelanggan sumber dan tujuan tidak boleh sama.'};
    }
    if (amount <= 0) {
      return {'success': false, 'error': 'Jumlah kupon yang ditransfer harus minimal 1.'};
    }

    final db = await database;
    return await db.transaction((txn) async {
      final fromRows = await txn.query('customers', where: 'id = ?', whereArgs: [fromCustomerId]);
      if (fromRows.isEmpty) {
        return {'success': false, 'error': 'Data pelanggan sumber tidak ditemukan.'};
      }
      final toRows = await txn.query('customers', where: 'id = ?', whereArgs: [toCustomerId]);
      if (toRows.isEmpty) {
        return {'success': false, 'error': 'Data pelanggan tujuan tidak ditemukan.'};
      }

      final fromCust = fromRows.first;
      final toCust = toRows.first;

      final int fromActive = (fromCust['wash_count_active'] as num?)?.toInt() ?? 0;
      final int toActive = (toCust['wash_count_active'] as num?)?.toInt() ?? 0;

      final fromNameDecrypted = DbEncryptionHelper.decrypt(fromCust['name']?.toString() ?? '');
      final toNameDecrypted = DbEncryptionHelper.decrypt(toCust['name']?.toString() ?? '');

      if (fromActive < amount) {
        return {
          'success': false,
          'error': 'Kupon $fromNameDecrypted tidak mencukupi. Tersedia: $fromActive kupon, ingin transfer: $amount kupon.',
        };
      }

      final newFromActive = fromActive - amount;
      final newToActive = toActive + amount;

      await txn.update(
        'customers',
        {'wash_count_active': newFromActive},
        where: 'id = ?',
        whereArgs: [fromCustomerId],
      );

      await txn.update(
        'customers',
        {'wash_count_active': newToActive},
        where: 'id = ?',
        whereArgs: [toCustomerId],
      );

      // Record transfer audit entry so getCustomerFullStats & reconcileAllCustomersLoyalty honor it.
      await txn.insert('coupon_transfer_logs', {
        'from_customer_id': fromCustomerId,
        'from_customer_name': fromNameDecrypted,
        'to_customer_id': toCustomerId,
        'to_customer_name': toNameDecrypted,
        'amount': amount,
        'created_at': DateTime.now().toIso8601String(),
      });

      return {
        'success': true,
        'from_id': fromCustomerId,
        'to_id': toCustomerId,
        'from_name': fromNameDecrypted,
        'to_name': toNameDecrypted,
        'amount': amount,
        'from_remaining': newFromActive,
        'to_new_balance': newToActive,
      };
    });
  }

  /// Mencari data pelanggan berdasarkan nomor HP ternormalisasi.
  /// [excludeId] opsional untuk mengecualikan ID tertentu saat proses update.
  Future<Map<String, dynamic>?> getCustomerByPhone(String phone, {int? excludeId}) async {
    final normTarget = normalizePhone(phone);
    if (normTarget.isEmpty) return null;
    final all = await getAllCustomers();
    for (final row in all) {
      final rowId = row['id'] as int?;
      if (excludeId != null && rowId == excludeId) {
        continue;
      }
      final rawPhone = row['phone']?.toString() ?? '';
      final decryptedPhone = rawPhone.isNotEmpty ? DbEncryptionHelper.decrypt(rawPhone) : '';
      if (normalizePhone(decryptedPhone) == normTarget) {
        return row;
      }
    }
    return null;
  }

  /// Memeriksa apakah nomor HP pelanggan sudah terdaftar (ternormalisasi: 08/+62/62).
  /// [excludeId] opsional untuk mengecualikan ID tertentu saat proses update.
  Future<bool> checkIfCustomerPhoneExists(String phone, {int? excludeId}) async {
    final existing = await getCustomerByPhone(phone, excludeId: excludeId);
    return existing != null;
  }

  /// Memeriksa apakah nama pelanggan sudah terdaftar (case-insensitive & trimmed).
  /// [excludeId] opsional untuk mengecualikan ID tertentu saat proses update.
  Future<bool> checkIfCustomerNameExists(String name, {int? excludeId}) async {
    final cleanName = name.trim().toLowerCase();
    if (cleanName.isEmpty) return false;
    final all = await getAllCustomers();
    for (final row in all) {
      final rowId = row['id'] as int?;
      if (excludeId != null && rowId == excludeId) {
        continue;
      }
      final rawName = row['name']?.toString() ?? '';
      final decryptedName = DbEncryptionHelper.decrypt(rawName).trim().toLowerCase();
      if (decryptedName == cleanName) {
        return true;
      }
    }
    return false;
  }

  /// Mencari data pelanggan berdasarkan nama (case-insensitive & trimmed).
  Future<Map<String, dynamic>?> getCustomerByName(String name, {int? excludeId}) async {
    final cleanName = name.trim().toLowerCase();
    if (cleanName.isEmpty) return null;
    final all = await getAllCustomers();
    for (final row in all) {
      final rowId = row['id'] as int?;
      if (excludeId != null && rowId == excludeId) {
        continue;
      }
      final rawName = row['name']?.toString() ?? '';
      final decryptedName = DbEncryptionHelper.decrypt(rawName).trim().toLowerCase();
      if (decryptedName == cleanName) {
        return row;
      }
    }
    return null;
  }

  /// Mengidentifikasi nama-nama pelanggan yang terlanjur terdaftar ganda di database.
  Future<Set<String>> getDuplicateCustomerNames() async {
    final all = await getAllCustomers();
    final Map<String, int> counts = {};
    for (final row in all) {
      final rawName = row['name']?.toString() ?? '';
      final decryptedName = DbEncryptionHelper.decrypt(rawName).trim().toLowerCase();
      if (decryptedName.isNotEmpty && decryptedName != '-' && decryptedName != 'pelanggan') {
        counts[decryptedName] = (counts[decryptedName] ?? 0) + 1;
      }
    }
    final Set<String> duplicates = {};
    counts.forEach((name, count) {
      if (count > 1) {
        duplicates.add(name);
      }
    });
    return duplicates;
  }

  // --- Expenses Methods ---
  Future<int> insertExpense(Map<String, dynamic> expense) async {
    final db = await database;
    final cleanCeid = expense['client_expense_id']?.toString().trim() ?? '';
    if (cleanCeid.isNotEmpty) {
      final existing = await db.query(
        'expenses',
        columns: ['id'],
        where: 'client_expense_id = ?',
        whereArgs: [cleanCeid],
        limit: 1,
      );
      if (existing.isNotEmpty) {
        return (existing.first['id'] as num).toInt();
      }
    }
    return await db.insert('expenses', expense);
  }

  Future<List<Map<String, dynamic>>> getExpensesByDate(String date) async {
    final db = await database;
    return await db.query(
      'expenses',
      where: 'date = ?',
      whereArgs: [date],
      orderBy: 'id DESC'
    );
  }

  Future<int> deleteExpense(int id) async {
    final db = await database;
    return await db.delete('expenses', where: 'id = ?', whereArgs: [id]);
  }

  Future<List<Map<String, dynamic>>> getExpensesByDateRange(String start, String end) async {
    final db = await database;
    return await db.query(
      'expenses',
      where: 'date >= ? AND date <= ?',
      whereArgs: [start, end],
      orderBy: 'date DESC, id DESC'
    );
  }

  Future<List<Order>> getOrdersByDateRange(String start, String end) async {
    final db = await database;
    final List<Map<String, dynamic>> orderMaps = await db.query(
      'orders',
      where: "date(order_date) >= ? AND date(order_date) <= ?",
      whereArgs: [start, end],
      orderBy: 'order_date DESC',
    );

    return Future.wait(
      orderMaps.map((orderMap) async {
        final List<Map<String, dynamic>> itemMaps = await db.rawQuery('''
          SELECT oi.*, t.machine_type, t.earn_loyalty as item_earn_loyalty
          FROM order_items oi
          LEFT JOIN transactions t ON oi.item_id = t.id
          WHERE oi.order_id = ?
        ''', [orderMap['id']]);

        final items = itemMaps.map((item) => OrderItem.fromMap(item)).toList();
        return Order.fromMap(orderMap, items);
      }),
    );
  }

  /// Get comprehensive customer statistics & loyalty points
  Future<Map<String, dynamic>> getCustomerFullStats({
    int? customerId,
    String? name,
    String? phone,
  }) async {
    final db = await database;
    final prefs = await SharedPreferences.getInstance();
    final bool loyaltyEnabled = prefs.getBool('loyalty_program_enabled') ?? true;
    final int loyaltyThreshold = prefs.getInt('loyalty_wash_threshold') ?? 5;

    if (customerId == -1) {
      return {
        'customer_id': null,
        'name': name?.trim() ?? '',
        'phone': phone?.trim() ?? '',
        'wash_count_lifetime': 0,
        'wash_count_active': 0,
        'rewards_claimed_count': 0,
        'dry_count_lifetime': 0,
        'store_item_count_lifetime': 0,
        'iron_count_lifetime': 0,
        'total_spent_lifetime': 0,
        'loyalty_enabled': loyaltyEnabled,
        'loyalty_threshold': loyaltyThreshold,
        'can_claim_reward': false,
        'available_rewards': 0,
      };
    }

    Map<String, dynamic>? cust;

    if (customerId != null) {
      final res = await db.query('customers', where: 'id = ?', whereArgs: [customerId]);
      if (res.isNotEmpty) {
        cust = res.first;
      } else {
        // Explicit customerId no longer exists (e.g. deleted customer): do not fall back to phone/name
        return {
          'customer_id': null,
          'name': name?.trim() ?? '',
          'phone': phone?.trim() ?? '',
          'wash_count_lifetime': 0,
          'wash_count_active': 0,
          'rewards_claimed_count': 0,
          'dry_count_lifetime': 0,
          'store_item_count_lifetime': 0,
          'iron_count_lifetime': 0,
          'total_spent_lifetime': 0,
          'loyalty_enabled': loyaltyEnabled,
          'loyalty_threshold': loyaltyThreshold,
          'can_claim_reward': false,
          'available_rewards': 0,
        };
      }
    }

    // If customerId was not provided, search robustly using normalized phone and case-insensitive name
    if (cust == null && customerId == null && ((phone != null && phone.trim().isNotEmpty) || (name != null && name.trim().isNotEmpty))) {
      final allCust = await db.query('customers');
      cust = findCustomerInList(allCust, name: name, phone: phone);
    }

    int activeStamps = (cust?['wash_count_active'] as num?)?.toInt() ?? 0;
    int lifetimeWash = (cust?['wash_count_lifetime'] as num?)?.toInt() ?? 0;
    int rewardsClaimed = (cust?['rewards_claimed_count'] as num?)?.toInt() ?? 0;
    int lifetimeDry = (cust?['dry_count_lifetime'] as num?)?.toInt() ?? 0;
    int lifetimeStore = (cust?['store_item_count_lifetime'] as num?)?.toInt() ?? 0;
    int lifetimeIron = (cust?['iron_count_lifetime'] as num?)?.toInt() ?? 0;
    int lifetimeSpent = (cust?['total_spent_lifetime'] as num?)?.toInt() ?? 0;

    // Also calculate from actual historical orders for backfilling accuracy and 100% data consistency
    final rawCustName = cust?['name']?.toString() ?? '';
    final rawCustPhone = cust?['phone']?.toString() ?? '';

    final customerCleanName = rawCustName.isNotEmpty
        ? DbEncryptionHelper.decrypt(rawCustName).trim()
        : (name?.trim() ?? '');
    final customerCleanPhone = rawCustPhone.isNotEmpty
        ? DbEncryptionHelper.decrypt(rawCustPhone).trim()
        : (phone?.trim() ?? '');

    if (cust != null && (customerCleanName.isNotEmpty || customerCleanPhone.isNotEmpty)) {
      try {
        final int targetCustId = cust['id'] as int;
        final allOrders = await getAllOrders();
        final normCleanPhone = normalizePhone(customerCleanPhone);
        final lowerCleanName = customerCleanName.toLowerCase();

        final matchedOrders = allOrders.where((o) {
          // Detached / deleted-owner order never attaches to any customer
          if (o.customerId == -1) return false;
          // Explicitly bound order only matches its own customerId
          if (o.customerId != null) {
            return o.customerId == targetCustId;
          }
          // Legacy order (customerId == null): match safely with anti-collision
          return doesLegacyOrderMatchCustomer(
            orderName: o.customerName,
            orderPhone: o.customerPhone,
            custName: lowerCleanName,
            custPhone: normCleanPhone,
          );
        }).toList();

        // Bind any newly discovered legacy orders (customer_id IS NULL) to this customer_id
        for (final o in matchedOrders) {
          if (o.customerId == null && o.id != null) {
            await db.update(
              'orders',
              {'customer_id': targetCustId},
              where: 'id = ? AND customer_id IS NULL',
              whereArgs: [o.id],
            );
          }
        }

        int orderWash = 0;
        int orderDry = 0;
        int orderIron = 0;
        int orderStore = 0;
        int orderSpent = 0;
        int orderClaimed = 0;
        int totalStampsUsedInOrders = 0;

        for (var o in matchedOrders) {
          if (!isOrderEligibleForLoyalty(o)) continue;
          orderSpent += o.totalAmount;
          if (o.loyaltyClaimed) {
            orderClaimed += 1;
            totalStampsUsedInOrders += (o.stampsUsed > 0 ? o.stampsUsed : loyaltyThreshold);
          }
          for (var it in o.items) {
            final n = it.itemName.toLowerCase();
            final m = (it.machineType ?? '').toLowerCase().trim();
            final bool isPaket = m == 'paket_cuci_kering';
            final bool isWash = isWashOrderItem(it);
            final bool isDry = isDryOrderItem(it);
            final bool isIron = !isWash && !isDry && (m == 'gosok' || m == 'iron' ||
                (m.isEmpty && (n.contains('gosok') || n.contains('setrika') || n.contains('iron') || n.contains('lipat'))));

            if (isPaket) {
              if (it.earnLoyalty && it.price > 0) {
                orderWash += it.quantity;
              }
              orderDry += it.quantity;
            } else if (isWash) {
              if (it.earnLoyalty && it.price > 0) {
                orderWash += it.quantity;
              }
            } else if (isDry) {
              orderDry += it.quantity;
            } else if (isIron) {
              orderIron += it.quantity;
            } else {
              orderStore += it.quantity;
            }
          }
        }

        if (orderWash > lifetimeWash) lifetimeWash = orderWash;
        if (orderDry > lifetimeDry) lifetimeDry = orderDry;
        if (orderIron > lifetimeIron) lifetimeIron = orderIron;
        if (orderStore > lifetimeStore) lifetimeStore = orderStore;
        if (orderSpent > lifetimeSpent) lifetimeSpent = orderSpent;
        if (orderClaimed > rewardsClaimed) rewardsClaimed = orderClaimed;

        // Account for coupon transfers (IN - OUT) from coupon_transfer_logs so transferring
        // coupons from A -> B NEVER reverts A back up or duplicates coupons!
        final transferTotals = await _getCouponTransferTotals(db, targetCustId);
        final int transfersOut = transferTotals['out'] ?? 0;
        final int netTransferDelta = transferTotals['net'] ?? 0;
        final int rawOrderActive = (orderWash - totalStampsUsedInOrders).clamp(0, 999999);
        final int calculatedOrderActiveStamps =
            (orderWash - totalStampsUsedInOrders + netTransferDelta).clamp(0, 999999);

        if (calculatedOrderActiveStamps > activeStamps) {
          activeStamps = calculatedOrderActiveStamps;
        } else if (transfersOut > 0 && rawOrderActive > 0 && activeStamps > calculatedOrderActiveStamps) {
          // Self-heal historical DBs already duplicated by the old upward-only reconciliation.
          activeStamps = calculatedOrderActiveStamps;
        }

        // Automatic self-healing sync in SQLite customer table
        final int dbActive = (cust['wash_count_active'] as num?)?.toInt() ?? 0;
        final int dbLifetime = (cust['wash_count_lifetime'] as num?)?.toInt() ?? 0;
        final int dbClaimed = (cust['rewards_claimed_count'] as num?)?.toInt() ?? 0;
        final int dbSpent = (cust['total_spent_lifetime'] as num?)?.toInt() ?? 0;
        final int dbDry = (cust['dry_count_lifetime'] as num?)?.toInt() ?? 0;
        final int dbIron = (cust['iron_count_lifetime'] as num?)?.toInt() ?? 0;
        final int dbStore = (cust['store_item_count_lifetime'] as num?)?.toInt() ?? 0;

        if (activeStamps != dbActive ||
            lifetimeWash != dbLifetime ||
            rewardsClaimed != dbClaimed ||
            lifetimeSpent != dbSpent ||
            lifetimeDry != dbDry ||
            lifetimeIron != dbIron ||
            lifetimeStore != dbStore) {
          await db.update('customers', {
            'wash_count_active': activeStamps,
            'wash_count_lifetime': lifetimeWash,
            'rewards_claimed_count': rewardsClaimed,
            'dry_count_lifetime': lifetimeDry,
            'store_item_count_lifetime': lifetimeStore,
            'iron_count_lifetime': lifetimeIron,
            'total_spent_lifetime': lifetimeSpent,
          }, where: 'id = ?', whereArgs: [targetCustId]);
        }
      } catch (_) {}
    }

    return {
      'customer_id': cust?['id'],
      'name': customerCleanName,
      'phone': customerCleanPhone,
      'wash_count_lifetime': lifetimeWash,
      'wash_count_active': activeStamps,
      'rewards_claimed_count': rewardsClaimed,
      'dry_count_lifetime': lifetimeDry,
      'store_item_count_lifetime': lifetimeStore,
      'iron_count_lifetime': lifetimeIron,
      'total_spent_lifetime': lifetimeSpent,
      'loyalty_enabled': loyaltyEnabled,
      'loyalty_threshold': loyaltyThreshold,
      'can_claim_reward': loyaltyEnabled && activeStamps >= loyaltyThreshold && loyaltyThreshold > 0,
      'available_rewards': loyaltyThreshold > 0 ? (activeStamps ~/ loyaltyThreshold) : 0,
    };
  }
}
