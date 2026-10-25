import 'package:shared_preferences/shared_preferences.dart';
import '../database/models/order_model.dart';
import 'currency_format.dart';
import 'tub_note_helper.dart';

/// Helper to format and generate 100% customizable WhatsApp digital receipt messages.
class WaReceiptHelper {
  /// Default structural layout for Digital WhatsApp Receipt
  static const String defaultFullTemplate =
      '=========================\n'
      '   *{toko}*\n'
      '=========================\n'
      'Halo Kak *{name}*, berikut adalah rincian pesanan cuci Kakak di {toko}:\n'
      '*Nota {nota}* - _({tanggal})_\n'
      '---------------------------------\n'
      '*DETAIL LAYANAN:*\n'
      '{detail_layanan}\n'
      '---------------------------------\n'
      '*TOTAL TAGIHAN:* *{total_tagihan}*\n'
      '*STATUS PEMBAYARAN:* *{status_bayar}*\n'
      '{kupon_cuci}'
      '---------------------------------\n'
      '*INFORMASI:* Kakak akan menerima pesan WhatsApp otomatis ketika proses pencucian dimulai dan setelah selesai/siap diambil.\n'
      '=========================\n'
      'Terima kasih telah mempercayakan pakaian Kakak kepada kami.';

  /// Retrieves the active full template from SharedPreferences with smart fallback
  static String getActiveTemplate(SharedPreferences prefs) {
    final customFull = prefs.getString('wa_nota_digital_full_template');
    if (customFull != null && customFull.trim().isNotEmpty) {
      return customFull;
    }

    // Backward compatibility fallback if header/footer were previously customized
    final oldHeader = prefs.getString('wa_nota_digital_header_template');
    final oldFooter = prefs.getString('wa_nota_digital_footer_template');
    if ((oldHeader != null && oldHeader.trim().isNotEmpty) ||
        (oldFooter != null && oldFooter.trim().isNotEmpty)) {
      final header = (oldHeader != null && oldHeader.trim().isNotEmpty)
          ? oldHeader.trim()
          : 'Halo Kak *{name}*, berikut adalah rincian pesanan cuci Kakak di {toko}:';
      final footer = (oldFooter != null && oldFooter.trim().isNotEmpty)
          ? oldFooter.trim()
          : '*INFORMASI:* Kakak akan menerima pesan WhatsApp otomatis ketika proses pencucian dimulai dan setelah selesai/siap diambil.\n=========================\nTerima kasih telah mempercayakan pakaian Kakak kepada kami.';

      return '=========================\n'
          '   *{toko}*\n'
          '=========================\n'
          '$header\n'
          '*Nota {nota}* - _({tanggal})_\n'
          '---------------------------------\n'
          '*DETAIL LAYANAN:*\n'
          '{detail_layanan}\n'
          '---------------------------------\n'
          '*TOTAL TAGIHAN:* *{total_tagihan}*\n'
          '*STATUS PEMBAYARAN:* *{status_bayar}*\n'
          '{kupon_cuci}'
          '---------------------------------\n'
          '$footer';
    }

    return defaultFullTemplate;
  }

  /// Formats the order items list into a multi-line string
  static String formatDetailLayanan(List<dynamic> items) {
    final buffer = StringBuffer();
    for (int i = 0; i < items.length; i++) {
      final item = items[i];
      final String itemName = item is OrderItem ? item.itemName : (item['item_name'] ?? '');
      final int price = item is OrderItem ? item.price : (item['price'] as num?)?.toInt() ?? 0;
      final int quantity = item is OrderItem ? item.quantity : (item['quantity'] as num?)?.toInt() ?? 1;
      final String? note = item is OrderItem ? item.note : item['note']?.toString();

      if (price == 0) {
        buffer.write('- *$itemName* -> *Rp 0 (Gratis)*');
      } else if (quantity == 1) {
        buffer.write('- *$itemName* -> *${formatRp(price)}*');
      } else {
        buffer.write('- *$itemName* -> *$quantity x ${formatRp(price)}* = *${formatRp(price * quantity)}*');
      }

      final cleanNote = TubNoteHelper.cleanCustomerNote(note);
      if (cleanNote.isNotEmpty) {
        buffer.write('\n  _Catatan: ${cleanNote}_');
      }

      if (i < items.length - 1) {
        buffer.writeln();
      }
    }
    return buffer.toString();
  }

  /// Formats payment status text
  static String formatStatusBayar({
    required bool isPaid,
    required int totalAmount,
    required int paidAmount,
  }) {
    if (isPaid || paidAmount >= totalAmount) {
      return 'LUNAS';
    } else if (paidAmount > 0) {
      return 'BELUM LUNAS (DP: ${formatRp(paidAmount)}, Sisa: ${formatRp(totalAmount - paidAmount)})';
    } else {
      return 'BELUM LUNAS';
    }
  }

  /// Builds the complete customized receipt WhatsApp message
  static String formatReceiptMessage({
    required String template,
    required String storeName,
    required String customerName,
    required dynamic orderId,
    required String orderDateFormatted,
    required List<dynamic> items,
    required int totalAmount,
    required int paidAmount,
    required bool isPaid,
    String? customerKuponStr,
  }) {
    final activeTemplate = template.trim().isNotEmpty ? template : defaultFullTemplate;
    final store = storeName.trim().isNotEmpty ? storeName.trim() : 'Smart Laundry';
    final custName = customerName.trim().isNotEmpty ? customerName.trim() : 'Pelanggan';
    final notaStr = orderId != null ? orderId.toString().replaceAll('#', '') : '0';
    final statusBayar = formatStatusBayar(
      isPaid: isPaid,
      totalAmount: totalAmount,
      paidAmount: paidAmount,
    );
    final detailLayanan = formatDetailLayanan(items);

    // Kupon line
    String kuponBlock = '';
    if (customerKuponStr != null && customerKuponStr.trim().isNotEmpty) {
      kuponBlock = '---------------------------------\n*Kupon Cuci:* *${customerKuponStr.trim()}*\n';
    }

    String result = activeTemplate
        .replaceAll('{toko}', store)
        .replaceAll('{store_name}', store)
        .replaceAll('{laundry}', store)
        .replaceAll('{nama_laundry}', store)
        .replaceAll('{name}', custName)
        .replaceAll('{nama}', custName)
        .replaceAll('#{nota}', '#$notaStr')
        .replaceAll('{nota}', '#$notaStr')
        .replaceAll('#{order_id}', '#$notaStr')
        .replaceAll('{order_id}', '#$notaStr')
        .replaceAll('#{nomor_nota}', '#$notaStr')
        .replaceAll('{nomor_nota}', '#$notaStr')
        .replaceAll('{tanggal}', orderDateFormatted)
        .replaceAll('{date}', orderDateFormatted)
        .replaceAll('{detail_layanan}', detailLayanan)
        .replaceAll('{items}', detailLayanan)
        .replaceAll('{rincian_layanan}', detailLayanan)
        .replaceAll('{total_tagihan}', formatRp(totalAmount))
        .replaceAll('{total}', formatRp(totalAmount))
        .replaceAll('{status_bayar}', statusBayar)
        .replaceAll('{status_pembayaran}', statusBayar)
        .replaceAll('{status}', statusBayar)
        .replaceAll('{kupon_cuci}', kuponBlock)
        .replaceAll('{kupon}', kuponBlock);

    return result;
  }

  /// Produces a realistic sample receipt for real-time live canvas preview
  static String formatSampleReceipt({
    required String template,
    required String storeName,
  }) {
    final sampleItems = [
      {'item_name': 'Cuci Kiloan Reguler', 'price': 7000, 'quantity': 4, 'note': 'Wangi Lavender, Pisah Putih'},
      {'item_name': 'Pengering Ekstra', 'price': 10000, 'quantity': 1, 'note': null},
    ];

    return formatReceiptMessage(
      template: template,
      storeName: storeName,
      customerName: 'Budi Santoso',
      orderId: 1042,
      orderDateFormatted: '18/09/2026',
      items: sampleItems,
      totalAmount: 38000,
      paidAmount: 38000,
      isPaid: true,
      customerKuponStr: '3 / 10 Kupon (7 lagi Gratis)',
    );
  }
}
