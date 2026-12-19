import '../database/models/database_helper.dart';
import '../database/models/transaction_model.dart';

class TransactionRepository {
  final DatabaseHelper _databaseHelper = DatabaseHelper.instance;

  Future<int?> getLatestTransactionId() async {
    try {
      final transactions = await getAllTransactions();
      if (transactions.isEmpty) return null;
      return transactions.first.id;
    } catch (e) {
      print('Error getting latest transaction id: $e');
      return null;
    }
  }

  Future<int> insertTransaction(TransactionModel transaction) async {
    try {
      return await _databaseHelper.insertTransaction(transaction);
    } catch (e) {
      print('Error inserting transaction: $e');
      return -1;
    }
  }

  Future<bool> addTransaction(
    String nama,
    int harga, {
    int? stock,
    bool isUnlimitedStock = false,
  }) async {
    try {
      final transaction = TransactionModel(
        nama: nama,
        harga: harga,
        stock: stock,
        isUnlimitedStock: isUnlimitedStock,
        type: TransactionType.item,
        createdAt: DateTime.now(),
      );
      
      final id = await _databaseHelper.insertTransaction(transaction);
      return id > 0;
    } catch (e) {
      print('Error adding transaction: $e');
      return false;
    }
  }

  Future<List<TransactionModel>> getAllTransactions() async {
    try {
      return await _databaseHelper.getAllTransactions();
    } catch (e) {
      print('Error getting transactions: $e');
      return [];
    }
  }

  Future<TransactionModel?> getTransaction(int id) async {
    try {
      return await _databaseHelper.getTransaction(id);
    } catch (e) {
      print('Error getting transaction: $e');
      return null;
    }
  }

  Future<bool> updateTransaction(TransactionModel transaction) async {
    try {
      final rowsAffected = await _databaseHelper.updateTransaction(transaction);
      return rowsAffected > 0;
    } catch (e) {
      print('Error updating transaction: $e');
      return false;
    }
  }

  Future<bool> deleteTransaction(int id) async {
    try {
      final rowsAffected = await _databaseHelper.deleteTransaction(id);
      return rowsAffected > 0;
    } catch (e) {
      print('Error deleting transaction: $e');
      return false;
    }
  }

  Future<bool> decreaseStock(int id, int quantity) async {
    if (quantity <= 0) return true;
    try {
      final db = await _databaseHelper.database;
      return await db.transaction((txn) async {
        final rows = await txn.query(
          'transactions',
          columns: ['stock', 'is_unlimited_stock'],
          where: 'id = ?',
          whereArgs: [id],
          limit: 1,
        );
        if (rows.isEmpty) return true;
        final isUnlimited = (rows.first['is_unlimited_stock'] as num?)?.toInt() == 1;
        if (isUnlimited) return true;

        final currentStock = (rows.first['stock'] as num?)?.toInt() ?? 0;
        if (currentStock < quantity) return false;

        final updated = await txn.rawUpdate(
          'UPDATE transactions SET stock = MAX(0, COALESCE(stock, 0) - ?) WHERE id = ?',
          [quantity, id],
        );
        return updated > 0;
      });
    } catch (e) {
      print('Error decreasing stock: $e');
      return false;
    }
  }

  Future<bool> increaseStock(
    int id,
    int quantity, {
    int? userId,
    String? userName,
    String? notes,
    String? type = 'restock',
  }) async {
    if (quantity <= 0) return false;
    try {
      final db = await _databaseHelper.database;
      return await db.transaction((txn) async {
        final rows = await txn.query(
          'transactions',
          columns: ['nama', 'stock'],
          where: 'id = ?',
          whereArgs: [id],
          limit: 1,
        );
        if (rows.isEmpty) return false;

        final int previousStock = (rows.first['stock'] as num?)?.toInt() ?? 0;
        final int newStock = previousStock + quantity;
        final String itemName = rows.first['nama']?.toString() ?? 'Barang #$id';

        final rowsAffected = await txn.rawUpdate(
          'UPDATE transactions SET stock = COALESCE(stock, 0) + ? WHERE id = ?',
          [quantity, id],
        );

        if (rowsAffected > 0) {
          final now = DateTime.now().toIso8601String();
          await txn.insert('stock_logs', {
            'item_id': id,
            'item_name': itemName,
            'previous_stock': previousStock,
            'added_amount': quantity,
            'new_stock': newStock,
            'user_id': userId,
            'user_name': userName ?? (userId != null ? 'Kasir #$userId' : 'Kasir / Staff'),
            'type': type ?? 'restock',
            'notes': notes ?? 'Restock Manual Inventaris',
            'created_at': now,
          });
          return true;
        }
        return false;
      });
    } catch (e) {
      print('Error increasing stock: $e');
      return false;
    }
  }

  Future<List<Map<String, dynamic>>> getStockLogsByDate(String dateStr, {int? userId}) async {
    try {
      return await _databaseHelper.getStockLogsByDate(dateStr, userId: userId);
    } catch (e) {
      print('Error getting stock logs: $e');
      return [];
    }
  }
}
