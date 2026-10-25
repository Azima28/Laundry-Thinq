import 'package:flutter_test/flutter_test.dart';
import 'package:laundry_apps/database/models/order_model.dart';
import 'package:laundry_apps/utils/wa_receipt_helper.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('WaReceiptHelper Unit Tests', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
    });

    test('formatDetailLayanan formats items with and without notes correctly', () {
      final items = [
        OrderItem(
          id: 1,
          itemId: 1,
          itemName: 'Cuci Kiloan Reguler',
          quantity: 3,
          price: 8000,
          note: 'Wangi Floral, Jangan Dijemur Terik • Cuci 1: 8 kg',
        ),
        OrderItem(
          id: 2,
          itemId: 2,
          itemName: 'Kemeja Formal (Satuan)',
          quantity: 1,
          price: 15000,
          note: null,
        ),
        OrderItem(
          id: 3,
          itemId: 3,
          itemName: 'Diskon Kupon Promo',
          quantity: 1,
          price: 0,
        ),
      ];

      final detail = WaReceiptHelper.formatDetailLayanan(items);

      expect(detail, contains('- *Cuci Kiloan Reguler* -> *3 x Rp 8.000* = *Rp 24.000*'));
      // Verifies internal tub tag 'Cuci 1: 8 kg' was cleanly stripped for customer receipt
      expect(detail, contains('_Catatan: Wangi Floral, Jangan Dijemur Terik_'));
      expect(detail, isNot(contains('Cuci 1: 8 kg')));
      expect(detail, contains('- *Kemeja Formal (Satuan)* -> *Rp 15.000*'));
      expect(detail, contains('- *Diskon Kupon Promo* -> *Rp 0 (Gratis)*'));
    });

    test('formatStatusBayar returns correct status based on payment state', () {
      expect(
        WaReceiptHelper.formatStatusBayar(isPaid: true, totalAmount: 50000, paidAmount: 50000),
        'LUNAS',
      );
      expect(
        WaReceiptHelper.formatStatusBayar(isPaid: false, totalAmount: 50000, paidAmount: 50000),
        'LUNAS',
      );
      expect(
        WaReceiptHelper.formatStatusBayar(isPaid: false, totalAmount: 50000, paidAmount: 20000),
        'BELUM LUNAS (DP: Rp 20.000, Sisa: Rp 30.000)',
      );
      expect(
        WaReceiptHelper.formatStatusBayar(isPaid: false, totalAmount: 50000, paidAmount: 0),
        'BELUM LUNAS',
      );
    });

    test('formatReceiptMessage with default template produces standard structure', () {
      final items = [
        OrderItem(
          id: 1,
          itemId: 1,
          itemName: 'Cuci Kiloan',
          quantity: 2,
          price: 10000,
        ),
      ];

      final message = WaReceiptHelper.formatReceiptMessage(
        template: WaReceiptHelper.defaultFullTemplate,
        storeName: 'Berkah Laundry',
        customerName: 'Ahmad Fauzi',
        orderId: 1042,
        orderDateFormatted: '23/10/2026',
        items: items,
        totalAmount: 20000,
        paidAmount: 20000,
        isPaid: true,
        customerKuponStr: '4 / 10 Kupon',
      );

      expect(message, contains('*Berkah Laundry*'));
      expect(message, contains('Halo Kak *Ahmad Fauzi*'));
      expect(message, contains('*Nota #1042* - _(23/10/2026)_'));
      expect(message, contains('*TOTAL TAGIHAN:* *Rp 20.000*'));
      expect(message, contains('*STATUS PEMBAYARAN:* *LUNAS*'));
      expect(message, contains('*Kupon Cuci:* *4 / 10 Kupon*'));
    });

    test('formatReceiptMessage allows 100% custom structure: removing lines, emojis, reordering', () {
      // User completely removes === lines, changes emojis, places total on top
      const customTemplate =
          '🧾 *STRUK LAUNDRY: {toko}*\n'
          'Nama: {name}\n'
          'Nota: {nota} | {tanggal}\n'
          '💰 Total: {total_tagihan} ({status_bayar})\n'
          'Daftar Layanan:\n'
          '{detail_layanan}\n'
          'Terima kasih banyak sudah cuci di tempat kami! 🙏';

      final items = [
        {'item_name': 'Bedcover Super', 'price': 35000, 'quantity': 1},
      ];

      final message = WaReceiptHelper.formatReceiptMessage(
        template: customTemplate,
        storeName: 'Klin Laundry',
        customerName: 'Siti Aminah',
        orderId: 555,
        orderDateFormatted: '23/10/2026',
        items: items,
        totalAmount: 35000,
        paidAmount: 35000,
        isPaid: true,
      );

      // Verify custom layout
      expect(message, startsWith('🧾 *STRUK LAUNDRY: Klin Laundry*'));
      expect(message, contains('Nama: Siti Aminah'));
      expect(message, contains('Nota: #555 | 23/10/2026'));
      expect(message, contains('💰 Total: Rp 35.000 (LUNAS)'));
      expect(message, contains('- *Bedcover Super* -> *Rp 35.000*'));
      expect(message, endsWith('Terima kasih banyak sudah cuci di tempat kami! 🙏'));
      // Verify no separator lines were forced
      expect(message, isNot(contains('=========================')));
      expect(message, isNot(contains('---------------------------------')));
    });

    test('getActiveTemplate correctly prefers full template and falls back to legacy header/footer', () async {
      SharedPreferences.setMockInitialValues({
        'wa_nota_digital_header_template': 'Salam hangat dari kami, Kak {name}!',
        'wa_nota_digital_footer_template': 'Sampai jumpa kembali di {toko}!',
      });

      final prefs = await SharedPreferences.getInstance();
      final template = WaReceiptHelper.getActiveTemplate(prefs);

      expect(template, contains('Salam hangat dari kami, Kak {name}!'));
      expect(template, contains('Sampai jumpa kembali di {toko}!'));

      // Now set custom full template
      await prefs.setString(
        'wa_nota_digital_full_template',
        'CUSTOM TEMPLATE: {name} - {nota} - {total_tagihan}',
      );

      final fullTemplate = WaReceiptHelper.getActiveTemplate(prefs);
      expect(fullTemplate, 'CUSTOM TEMPLATE: {name} - {nota} - {total_tagihan}');
    });

    test('formatSampleReceipt renders realistic live canvas sample', () {
      final sample = WaReceiptHelper.formatSampleReceipt(
        template: WaReceiptHelper.defaultFullTemplate,
        storeName: 'Smart Laundry',
      );

      expect(sample, contains('*Smart Laundry*'));
      expect(sample, contains('Budi Santoso'));
      expect(sample, contains('#1042'));
      expect(sample, contains('Cuci Kiloan Reguler'));
      expect(sample, contains('Pengering Ekstra'));
      expect(sample, contains('Rp 38.000'));
      expect(sample, contains('3 / 10 Kupon'));
    });
  });
}
