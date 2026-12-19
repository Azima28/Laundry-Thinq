import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:laundry_apps/database/models/order_model.dart';
import 'package:laundry_apps/services/machine_status_service.dart';
import 'package:laundry_apps/services/printer_service.dart';
import 'package:laundry_apps/utils/escpos_receipt_builder.dart';

bool _containsBytes(List<int> haystack, List<int> needle) {
  if (needle.isEmpty || needle.length > haystack.length) return false;
  for (int i = 0; i <= haystack.length - needle.length; i++) {
    bool match = true;
    for (int j = 0; j < needle.length; j++) {
      if (haystack[i + j] != needle[j]) {
        match = false;
        break;
      }
    }
    if (match) return true;
  }
  return false;
}

void main() {
  Order sampleOrder() => Order(
        id: 2048,
        userId: 1,
        customerId: 7,
        customerName: 'Budi Santoso',
        customerPhone: '081234567890',
        orderDate: DateTime(2026, 12, 15, 9, 30),
        status: 'Selesai',
        totalAmount: 38000,
        paidAmount: 50000,
        isPaid: true,
        paymentMethod: 'Tunai',
        items: [
          OrderItem(
            itemId: 1,
            itemName: 'Cuci Kiloan Reguler • Express',
            quantity: 4,
            price: 7000,
            note: 'Jangan pakai pewangi — sensitif',
          ),
          OrderItem(
            itemId: 2,
            itemName: 'Pengering Ekstra',
            quantity: 1,
            price: 10000,
          ),
        ],
      );

  group('EscPosReceiptBuilder — TM-U220 & Thermal Speed Optimization', () {
    test('detects virtual printers vs POS hardware & dot-matrix models accurately', () {
      expect(EscPosReceiptBuilder.isVirtualNonEscPosPrinter('Microsoft Print to PDF'), isTrue);
      expect(EscPosReceiptBuilder.isVirtualNonEscPosPrinter('OneNote (Desktop)'), isTrue);
      expect(EscPosReceiptBuilder.isVirtualNonEscPosPrinter('RustDesk Printer'), isTrue);
      expect(EscPosReceiptBuilder.isVirtualNonEscPosPrinter('Fax'), isTrue);

      expect(EscPosReceiptBuilder.isVirtualNonEscPosPrinter('EPSON TM-U220 Receipt'), isFalse);
      expect(EscPosReceiptBuilder.isVirtualNonEscPosPrinter('POS-58'), isFalse);
      expect(EscPosReceiptBuilder.isVirtualNonEscPosPrinter('XP-80C'), isFalse);

      expect(EscPosReceiptBuilder.isDotMatrixPrinter('EPSON TM-U220 Receipt', 58), isTrue);
      expect(EscPosReceiptBuilder.isDotMatrixPrinter('Generic USB', 76), isTrue);
      expect(EscPosReceiptBuilder.isDotMatrixPrinter('XP-80C', 80), isFalse);
    });

    test('Epson TM-U220 76mm uses Bidirectional + Font B (40 cols) in fast/turbo and Font A (33 cols) in normal', () {
      expect(
        EscPosReceiptBuilder.columnsFor(
          receiptWidth: 76,
          speedPreset: EscPosReceiptBuilder.speedTurbo,
          isDotMatrix: true,
        ),
        40,
      );
      expect(
        EscPosReceiptBuilder.columnsFor(
          receiptWidth: 76,
          speedPreset: EscPosReceiptBuilder.speedFast,
          isDotMatrix: true,
        ),
        40,
      );
      expect(
        EscPosReceiptBuilder.columnsFor(
          receiptWidth: 76,
          speedPreset: EscPosReceiptBuilder.speedNormal,
          isDotMatrix: true,
        ),
        33,
      );

      final turboBytes = EscPosReceiptBuilder.buildOrderReceiptBytes(
        order: sampleOrder(),
        businessName: 'Putih Biru Laundry',
        businessAddress: 'Jl. Raya Utama No. 8',
        businessPhone: '08123456789',
        footerNote: 'Terima kasih telah mencuci!',
        receiptWidth: 76,
        speedPreset: EscPosReceiptBuilder.speedTurbo,
        printerName: 'EPSON TM-U220 Receipt',
        autoCut: true,
        customerKuponStr: '3 / 5',
      );

      // ESC @ (init), ESC U 0 (Bidirectional ON), ESC M 1 (Font B 6.0 lps), ESC 3 20 (compact pitch)
      expect(_containsBytes(turboBytes, [0x1B, 0x40]), isTrue);
      expect(_containsBytes(turboBytes, [0x1B, 0x55, 0x00]), isTrue);
      expect(_containsBytes(turboBytes, [0x1B, 0x4D, 0x01]), isTrue);
      expect(_containsBytes(turboBytes, [0x1B, 0x33, 20]), isTrue);

      // TM-U220 Turbo must emit ZERO slow double-strike ESC E 1 passes & ZERO unsupported GS ! bytes
      expect(_containsBytes(turboBytes, [0x1B, 0x45, 0x01]), isFalse);
      expect(_containsBytes(turboBytes, [0x1D, 0x21]), isFalse);

      // Partial cut GS V 66 0 present when autoCut=true
      expect(_containsBytes(turboBytes, [0x1D, 0x56, 0x42, 0x00]), isTrue);

      // Verify clean ASCII content (no UTF-8 mojibake bytes > 0x7E) and payment fields present
      expect(turboBytes.where((b) => b > 0x7E), isEmpty);
      final ascii = String.fromCharCodes(turboBytes.where((b) => b == 0x0A || (b >= 0x20 && b <= 0x7E)));
      expect(ascii, contains('PUTIH BIRU LAUNDRY'));
      expect(ascii, contains('Nota: #2048'));
      expect(ascii, contains('TOTAL TAGIHAN'));
      expect(ascii, contains('Uang Bayar'));
      expect(ascii, contains('Rp 50.000'));
      expect(ascii, contains('Uang Kembalian'));
      expect(ascii, contains('Rp 12.000'));
      expect(ascii, contains('LUNAS'));
      expect(ascii, contains('Kupon Cuci'));
      expect(ascii, contains('3 / 5'));
      expect(ascii, contains('Cuci Kiloan Reguler - Express'));
      expect(ascii, contains('Catatan: Jangan pakai pewangi - sensitif'));
    });

    test('Normal 2-ply preset uses Font A (33 cols) + ESC E 1 bold and autoCut=false omits GS V', () {
      final normalBytes = EscPosReceiptBuilder.buildOrderReceiptBytes(
        order: sampleOrder(),
        businessName: 'Putih Biru Laundry',
        businessAddress: 'Jl. Raya',
        businessPhone: '08123',
        footerNote: 'Terima kasih',
        receiptWidth: 76,
        speedPreset: EscPosReceiptBuilder.speedNormal,
        printerName: 'EPSON TM-U220 Receipt',
        autoCut: false,
      );

      expect(_containsBytes(normalBytes, [0x1B, 0x55, 0x00]), isTrue); // Bidirectional ON
      expect(_containsBytes(normalBytes, [0x1B, 0x4D, 0x00]), isTrue); // Font A
      expect(_containsBytes(normalBytes, [0x1B, 0x32]), isTrue); // Standard line spacing
      expect(_containsBytes(normalBytes, [0x1B, 0x45, 0x01]), isTrue); // Bold ON
      expect(_containsBytes(normalBytes, [0x1D, 0x56]), isFalse); // No cut
    });

    test('Machine Label & Test Page use TM-U220-safe ESC ! double-size (never GS !)', () {
      final labelBytes = EscPosReceiptBuilder.buildMachineLabelBytes(
        machineName: 'Mesin Cuci 3',
        customerName: 'Budi Santoso',
        serviceType: 'Cuci + Kering',
        date: DateTime(2026, 12, 15),
        note: 'Pisahkan putih',
        receiptWidth: 76,
        speedPreset: EscPosReceiptBuilder.speedFast,
        printerName: 'EPSON TM-U220 Receipt',
      );
      expect(_containsBytes(labelBytes, [0x1D, 0x21]), isFalse);
      expect(_containsBytes(labelBytes, [0x1B, 0x55, 0x00]), isTrue);
      final labelText = String.fromCharCodes(labelBytes.where((b) => b == 0x0A || (b >= 0x20 && b <= 0x7E)));
      expect(labelText, contains('Mesin Cuci 3'));
      expect(labelText, contains('BUDI SANTOSO'));
      expect(labelText, contains('Cuci + Kering'));
      expect(labelText, contains('Catatan: Pisahkan putih'));

      final testBytes = EscPosReceiptBuilder.buildTestPageBytes(
        businessName: 'Putih Biru Laundry',
        businessAddress: 'Jl. Merdeka',
        businessPhone: '08123456',
        printerName: 'EPSON TM-U220 Receipt',
        receiptWidth: 76,
        speedPreset: EscPosReceiptBuilder.speedTurbo,
        connectionLabel: 'USB RAW ESC/POS',
        now: DateTime(2026, 12, 15, 0, 10, 0),
      );
      final testText = String.fromCharCodes(testBytes.where((b) => b == 0x0A || (b >= 0x20 && b <= 0x7E)));
      expect(testText, contains('PENGUJIAN PRINTER CEPAT (RAW)'));
      expect(testText, contains('EPSON TM-U220 Receipt'));
      expect(testText, contains('76 mm (40 kolom)'));
      expect(testText, contains('Bidirectional Font B'));
    });

    test('PrinterService USB RAW dispatch & HTTP /api/printer/raw-usb roundtrip', () async {
      expect(
        PrinterService.shouldUseRawEscPosUsb(
          printMode: EscPosReceiptBuilder.modeRawEscPos,
          printerName: 'EPSON TM-U220 Receipt',
          isWindowsOverride: true,
        ),
        isTrue,
      );
      expect(
        PrinterService.shouldUseRawEscPosUsb(
          printMode: EscPosReceiptBuilder.modeRawEscPos,
          printerName: 'Microsoft Print to PDF',
          isWindowsOverride: true,
        ),
        isFalse,
      );
      expect(
        PrinterService.shouldUseRawEscPosUsb(
          printMode: EscPosReceiptBuilder.modePdfGraphic,
          printerName: 'EPSON TM-U220 Receipt',
          isWindowsOverride: true,
        ),
        isFalse,
      );
      expect(
        PrinterService.shouldUseRawEscPosUsb(
          printMode: EscPosReceiptBuilder.modeRawEscPos,
          printerName: 'EPSON TM-U220 Receipt',
          isWindowsOverride: false,
        ),
        isFalse,
      );

      // End-to-end HTTP loopback verification against mock /api/printer/raw-usb
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      Map<String, dynamic>? capturedBody;
      server.listen((req) async {
        final raw = await utf8.decoder.bind(req).join();
        capturedBody = json.decode(raw) as Map<String, dynamic>;
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(json.encode({'success': true, 'bytes_written': 42}));
        await req.response.close();
      });

      try {
        MachineStatusService.instance.setUrlsForTesting('http://127.0.0.1:${server.port}');
        final payload = Uint8List.fromList([0x1B, 0x40, 0x1B, 0x55, 0x00, 0x4F, 0x4B, 0x0A]);
        final ok = await PrinterService.sendRawEscPosUsb(
          printerName: 'EPSON TM-U220 Receipt',
          bytes: payload,
          docName: 'Test_Print_POS',
        );
        expect(ok, isTrue);
        expect(capturedBody, isNotNull);
        expect(capturedBody!['printer_name'], 'EPSON TM-U220 Receipt');
        expect(capturedBody!['doc_name'], 'Test_Print_POS');
        expect(base64Decode(capturedBody!['data_base64'] as String), payload);
      } finally {
        await server.close(force: true);
        MachineStatusService.instance.resetForTesting();
      }
    });
  });
}
