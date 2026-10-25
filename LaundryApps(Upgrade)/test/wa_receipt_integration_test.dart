import 'package:flutter_test/flutter_test.dart';
import 'package:laundry_apps/database/models/order_model.dart';
import 'package:laundry_apps/utils/wa_receipt_helper.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('WhatsApp Receipt End-to-End Formatting Validation', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
    });

    test('Full lifecycle: user customizes structure -> receipt generated respects all modifications', () async {
      final prefs = await SharedPreferences.getInstance();

      // Step 1: User saves a completely personalized minimalist template without '=' or '-' lines
      const userCustomTemplate =
          '✨ *NOTA DIGITAL - {toko}* ✨\n'
          'Kepada: Kak {name}\n'
          'No Nota: {nota}\n'
          'Tanggal: {tanggal}\n'
          '------------------------\n'
          'Rincian:\n'
          '{detail_layanan}\n'
          '------------------------\n'
          'Tagihan: {total_tagihan}\n'
          'Status: {status_bayar}\n'
          '{kupon_cuci}'
          'Terima kasih banyak!';

      await prefs.setString('wa_nota_digital_full_template', userCustomTemplate);

      // Step 2: System retrieves active template
      final activeTemplate = WaReceiptHelper.getActiveTemplate(prefs);
      expect(activeTemplate, userCustomTemplate);

      // Step 3: An order with DP payment, notes, and 5 loyalty stamps
      final items = [
        OrderItem(
          id: 1,
          itemId: 10,
          itemName: 'Cuci Kiloan Kilat',
          quantity: 5,
          price: 10000,
          note: 'Jangan campur baju hitam • Cuci 1: 5 kg',
        ),
        OrderItem(
          id: 2,
          itemId: 11,
          itemName: 'Parfum Grade A',
          quantity: 1,
          price: 5000,
          note: null,
        ),
      ];

      final generatedMessage = WaReceiptHelper.formatReceiptMessage(
        template: activeTemplate,
        storeName: 'Clean & Fresh Laundry',
        customerName: 'Dewi Lestari',
        orderId: 2045,
        orderDateFormatted: '23/10/2026',
        items: items,
        totalAmount: 55000,
        paidAmount: 20000, // DP 20.000, Sisa 35.000
        isPaid: false,
        customerKuponStr: '5 / 10 Kupon (5 lagi Gratis)',
      );

      // Verifications
      expect(generatedMessage, contains('✨ *NOTA DIGITAL - Clean & Fresh Laundry* ✨'));
      expect(generatedMessage, contains('Kepada: Kak Dewi Lestari'));
      expect(generatedMessage, contains('No Nota: #2045'));
      expect(generatedMessage, contains('Tanggal: 23/10/2026'));
      expect(generatedMessage, contains('- *Cuci Kiloan Kilat* -> *5 x Rp 10.000* = *Rp 50.000*'));
      expect(generatedMessage, contains('_Catatan: Jangan campur baju hitam_'));
      expect(generatedMessage, isNot(contains('Cuci 1: 5 kg'))); // Internal tub note stripped
      expect(generatedMessage, contains('- *Parfum Grade A* -> *Rp 5.000*'));
      expect(generatedMessage, contains('Tagihan: Rp 55.000'));
      expect(generatedMessage, contains('Status: BELUM LUNAS (DP: Rp 20.000, Sisa: Rp 35.000)'));
      expect(generatedMessage, contains('*Kupon Cuci:* *5 / 10 Kupon (5 lagi Gratis)*'));
      expect(generatedMessage, contains('Terima kasih banyak!'));
      expect(generatedMessage, isNot(contains('=========================')));
    });

    test('Null-safe and empty fallback: empty template falls back to default structure without crash', () {
      final items = [
        {'item_name': 'Cuci Satuan', 'price': 15000, 'quantity': 1},
      ];

      final message = WaReceiptHelper.formatReceiptMessage(
        template: '', // Empty template passed
        storeName: '',
        customerName: '',
        orderId: null,
        orderDateFormatted: '23/10/2026',
        items: items,
        totalAmount: 15000,
        paidAmount: 15000,
        isPaid: true,
      );

      expect(message, contains('*Smart Laundry*'));
      expect(message, contains('Halo Kak *Pelanggan*'));
      expect(message, contains('*Nota #0*'));
      expect(message, contains('*TOTAL TAGIHAN:* *Rp 15.000*'));
      expect(message, contains('*STATUS PEMBAYARAN:* *LUNAS*'));
    });
  });
}
