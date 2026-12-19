import '../database/models/order_model.dart';

/// Ringkasan nilai pembayaran nota yang dipakai seragam di preview layar,
/// hasil cetak nota kasir, rincian riwayat, dan nota digital WhatsApp.
class ReceiptPaymentSummary {
  final int totalTagihan;
  final int paidAmount;
  final int uangBayar;
  final int uangKembalian;
  final int sisaTagihan;
  final bool isLunas;

  const ReceiptPaymentSummary({
    required this.totalTagihan,
    required this.paidAmount,
    required this.uangBayar,
    required this.uangKembalian,
    required this.sisaTagihan,
    required this.isLunas,
  });
}

class ReceiptPaymentHelper {
  static const String labelTotalTagihan = 'Total Tagihan';
  static const String labelUangBayar = 'Uang Bayar';
  static const String labelUangKembalian = 'Uang Kembalian';
  static const String labelSisaTagihan = 'Sisa Tagihan';

  static ReceiptPaymentSummary summarize({
    required int totalAmount,
    required int paidAmount,
    required bool isPaid,
    int cashReceived = 0,
    int changeAmount = 0,
  }) {
    final bool lunas = isPaid || paidAmount >= totalAmount;
    final int safePaid = lunas
        ? (paidAmount >= totalAmount ? paidAmount : totalAmount)
        : paidAmount.clamp(0, totalAmount);
    final int uangBayar = cashReceived > 0 ? cashReceived : safePaid;
    final int computedChange = changeAmount > 0
        ? changeAmount
        : ((lunas && uangBayar > totalAmount) ? (uangBayar - totalAmount) : 0);
    final int sisa = (totalAmount - safePaid).clamp(0, totalAmount);

    return ReceiptPaymentSummary(
      totalTagihan: totalAmount,
      paidAmount: safePaid,
      uangBayar: uangBayar,
      uangKembalian: computedChange > 0 ? computedChange : 0,
      sisaTagihan: sisa,
      isLunas: lunas,
    );
  }

  static ReceiptPaymentSummary fromOrder(
    Order order, {
    int? paidAmountOverride,
    bool? isPaidOverride,
  }) {
    return summarize(
      totalAmount: order.totalAmount,
      paidAmount: paidAmountOverride ?? order.paidAmount,
      isPaid: isPaidOverride ?? order.isPaid,
      cashReceived: order.cashReceived,
      changeAmount: order.changeAmount,
    );
  }

  /// Menghitung nilai pelunasan nota termasuk total uang bayar dan uang kembalian.
  static Order resolveSettlementOrder({
    required Order order,
    required int inputAmount,
    required String selectedMethod,
    DateTime? timestamp,
  }) {
    final int sisaSebelumnya = (order.totalAmount - order.paidAmount).clamp(0, order.totalAmount);
    final int totalNewPaid = order.paidAmount + inputAmount;
    final bool isFullyPaid = totalNewPaid >= order.totalAmount;

    final int prevCash = order.cashReceived > 0 ? order.cashReceived : order.paidAmount;
    final int additionalCash = selectedMethod == 'cash'
        ? inputAmount
        : inputAmount.clamp(0, sisaSebelumnya);
    final int additionalChange = (selectedMethod == 'cash' && inputAmount > sisaSebelumnya)
        ? (inputAmount - sisaSebelumnya)
        : 0;

    return order.copyWith(
      isPaid: isFullyPaid,
      paidAmount: isFullyPaid ? order.totalAmount : totalNewPaid,
      paymentMethod: selectedMethod,
      cashReceived: prevCash + additionalCash,
      changeAmount: order.changeAmount + additionalChange,
      paymentTimestamp: timestamp ?? DateTime.now(),
    );
  }
}
