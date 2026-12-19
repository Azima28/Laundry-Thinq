import '../database/models/order_model.dart';
import 'tub_note_helper.dart';

/// Helper pencarian terpadu untuk seluruh selection pada Pusat Riwayat & Buku Besar.
class HistorySearchHelper {
  const HistorySearchHelper._();

  static bool matchesText(String? candidate, String normalizedQuery) {
    if (normalizedQuery.isEmpty) return true;
    if (candidate == null || candidate.isEmpty) return false;
    return candidate.toLowerCase().contains(normalizedQuery);
  }

  static bool matchesOrderId(int? orderId, String normalizedQuery) {
    if (normalizedQuery.isEmpty) return true;
    if (orderId == null) return false;
    final idText = '$orderId';
    final hashIdText = '#$orderId';
    return idText.contains(normalizedQuery) || hashIdText.contains(normalizedQuery);
  }

  static bool matchesPhone(String? phone, String normalizedQuery) {
    if (normalizedQuery.isEmpty) return true;
    if (phone == null || phone.isEmpty) return false;

    // Query seperti #nota (#1), huruf, atau simbol non-telepon tidak boleh men-trigger pencocokan digit HP.
    if (RegExp(r'[^0-9+\s\-()]').hasMatch(normalizedQuery)) return false;

    if (phone.toLowerCase().contains(normalizedQuery)) return true;

    final phoneDigits = phone.replaceAll(RegExp(r'[^0-9]'), '');
    final queryDigits = normalizedQuery.replaceAll(RegExp(r'[^0-9]'), '');
    if (queryDigits.isEmpty || phoneDigits.isEmpty) return false;

    if (phoneDigits.contains(queryDigits)) return true;

    if (queryDigits.startsWith('0') && queryDigits.length > 1) {
      final intlQuery = '62${queryDigits.substring(1)}';
      if (phoneDigits.contains(intlQuery)) return true;
    } else if (queryDigits.startsWith('62') && queryDigits.length > 2) {
      final localQuery = '0${queryDigits.substring(2)}';
      if (phoneDigits.contains(localQuery)) return true;
    }
    return false;
  }

  static bool matchesOrder(
    Order order,
    String rawQuery, {
    Iterable<String> machineNames = const [],
  }) {
    final query = rawQuery.toLowerCase().trim();
    if (query.isEmpty) return true;

    if (matchesText(order.customerName, query) ||
        matchesPhone(order.customerPhone, query) ||
        matchesOrderId(order.id, query) ||
        matchesText(order.paymentMethod, query) ||
        matchesText(order.status, query)) {
      return true;
    }

    final paymentLabel = order.isPaid
        ? 'lunas'
        : (order.paidAmount > 0 ? 'cicilan' : 'belum bayar belum lunas');
    if (paymentLabel.contains(query)) return true;

    for (final m in machineNames) {
      if (matchesText(m, query)) return true;
    }

    for (final it in order.items) {
      if (matchesText(it.itemName, query) || matchesText(it.note, query)) {
        return true;
      }
      final formattedNote = TubNoteHelper.formatForDisplay(
        it.note,
        itemName: it.itemName,
        machineType: it.machineType,
      );
      if (matchesText(formattedNote, query)) {
        return true;
      }
    }

    return false;
  }

  static bool matchesMachineCycle({
    required Order order,
    required String? machineName,
    required String itemName,
    required String tubWeight,
    required String generalNote,
    required String? usageStatus,
    required bool isQueue,
    required String rawQuery,
  }) {
    final query = rawQuery.toLowerCase().trim();
    if (query.isEmpty) return true;

    if (matchesText(machineName, query) ||
        (isQueue && 'antrian'.contains(query)) ||
        matchesText(usageStatus, query) ||
        matchesText(itemName, query) ||
        matchesText(tubWeight, query) ||
        matchesText(generalNote, query)) {
      return true;
    }

    return matchesOrder(
      order,
      query,
      machineNames: machineName != null && machineName.isNotEmpty
          ? [machineName]
          : const [],
    );
  }

  static bool matchesLedgerEntry(
    Map<String, dynamic> entry,
    String rawQuery, {
    Iterable<String> machineNames = const [],
  }) {
    final query = rawQuery.toLowerCase().trim();
    if (query.isEmpty) return true;

    final rawId = entry['id'];
    final int? parsedId = rawId is int ? rawId : int.tryParse('${rawId ?? ''}');

    if (matchesOrderId(parsedId, query) ||
        matchesText(entry['title']?.toString(), query) ||
        matchesText(entry['category']?.toString(), query) ||
        matchesText(entry['payment_method']?.toString(), query) ||
        matchesText(entry['status']?.toString(), query) ||
        matchesText(entry['time']?.toString(), query)) {
      return true;
    }

    final orderObj = entry['order_obj'];
    if (orderObj is Order) {
      return matchesOrder(orderObj, query, machineNames: machineNames);
    }

    return false;
  }

  static bool matchesStockLog(Map<String, dynamic> log, String rawQuery) {
    final query = rawQuery.toLowerCase().trim();
    if (query.isEmpty) return true;

    final rawId = log['id'];
    final int? parsedId = rawId is int ? rawId : int.tryParse('${rawId ?? ''}');

    return matchesOrderId(parsedId, query) ||
        matchesText(log['item_name']?.toString(), query) ||
        matchesText(log['user_name']?.toString(), query) ||
        matchesText(log['notes']?.toString(), query);
  }
}
