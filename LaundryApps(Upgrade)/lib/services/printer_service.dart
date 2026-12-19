import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:intl/intl.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:print_bluetooth_thermal/print_bluetooth_thermal.dart';
import 'package:printing/printing.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:permission_handler/permission_handler.dart';

import '../database/models/order_model.dart';
import '../database/models/database_helper.dart';
import '../utils/currency_format.dart';
import '../utils/escpos_receipt_builder.dart';
import '../utils/tub_note_helper.dart';
import '../utils/receipt_payment_helper.dart';
import 'machine_status_service.dart';

class ReceiptLayoutConfig {
  final double pageWidthMm;
  final double marginLeftMm;
  final double marginRightMm;
  final double headerTitleSize;
  final double headerSubSize;
  final double sectionTitleSize;
  final double bodyTextSize;
  final double smallTextSize;
  final double totalTextSize;
  final double dividerThickness;
  final double spacing;

  const ReceiptLayoutConfig({
    required this.pageWidthMm,
    required this.marginLeftMm,
    required this.marginRightMm,
    required this.headerTitleSize,
    required this.headerSubSize,
    required this.sectionTitleSize,
    required this.bodyTextSize,
    required this.smallTextSize,
    required this.totalTextSize,
    required this.dividerThickness,
    required this.spacing,
  });

  factory ReceiptLayoutConfig.forWidth(int widthMm) {
    if (widthMm == 76) {
      // Epson TM-U220D: Paper Roll is 76mm.
      // Hardware left unprintable barrier is ~8.5mm to 9.5mm from the physical edge.
      // Setting marginLeftMm to 10.0mm prevents left clipping, and marginRightMm to 8.5mm guarantees zero right clipping!
      return const ReceiptLayoutConfig(
        pageWidthMm: 76.0,
        marginLeftMm: 10.0,
        marginRightMm: 8.5,
        headerTitleSize: 12.0,
        headerSubSize: 8.5,
        sectionTitleSize: 9.2,
        bodyTextSize: 8.8,
        smallTextSize: 7.8,
        totalTextSize: 10.8,
        dividerThickness: 0.8,
        spacing: 2.5,
      );
    } else if (widthMm == 80) {
      // 80mm Wide Thermal: Paper Roll 80mm
      return const ReceiptLayoutConfig(
        pageWidthMm: 80.0,
        marginLeftMm: 4.5,
        marginRightMm: 4.5,
        headerTitleSize: 13.5,
        headerSubSize: 9.5,
        sectionTitleSize: 11.0,
        bodyTextSize: 10.0,
        smallTextSize: 8.8,
        totalTextSize: 12.5,
        dividerThickness: 1.0,
        spacing: 3.5,
      );
    } else {
      // 58mm Standard Thermal: Paper Roll 58mm
      return const ReceiptLayoutConfig(
        pageWidthMm: 58.0,
        marginLeftMm: 3.5,
        marginRightMm: 3.5,
        headerTitleSize: 11.0,
        headerSubSize: 8.5,
        sectionTitleSize: 9.5,
        bodyTextSize: 8.5,
        smallTextSize: 7.5,
        totalTextSize: 10.5,
        dividerThickness: 0.8,
        spacing: 2.5,
      );
    }
  }
}

class _OrderReceiptMetadata {
  final String pickupDateStr;
  final List<Map<String, dynamic>> usageRows;
  final String customerKuponStr;

  const _OrderReceiptMetadata({
    required this.pickupDateStr,
    required this.usageRows,
    required this.customerKuponStr,
  });
}

class PrinterService {
  /// Optional test hook to intercept USB RAW ESC/POS transmissions without touching Windows Spooler.
  @visibleForTesting
  static Future<bool> Function(String printerName, Uint8List bytes, String docName)?
      rawUsbSenderForTesting;

  /// Request necessary permissions for Bluetooth printing on Android.
  static Future<bool> requestPermissions() async {
    if (Platform.isAndroid) {
      Map<Permission, PermissionStatus> modernStatuses = await [
        Permission.bluetoothScan,
        Permission.bluetoothConnect,
        Permission.bluetoothAdvertise,
      ].request();

      PermissionStatus locationStatus = await Permission.location.request();
      PermissionStatus legacyBtStatus = await Permission.bluetooth.request();

      bool modernGranted = modernStatuses[Permission.bluetoothScan]?.isGranted == true &&
          modernStatuses[Permission.bluetoothConnect]?.isGranted == true;

      bool legacyGranted = locationStatus.isGranted && legacyBtStatus.isGranted;

      return modernGranted || legacyGranted;
    }
    return true; // Desktop platforms (Windows, macOS, Linux)
  }

  /// Get list of installed Windows / OS system printers (USB, Network, Virtual)
  static Future<List<Printer>> getAvailableUsbPrinters() async {
    try {
      return await Printing.listPrinters();
    } catch (e) {
      debugPrint('[PrinterService] Error listing USB/System printers: $e');
      return [];
    }
  }

  /// Determines whether USB printing should use the fast native RAW ESC/POS path.
  static bool shouldUseRawEscPosUsb({
    required String printMode,
    required String printerName,
    bool? isWindowsOverride,
  }) {
    final isWin = isWindowsOverride ?? Platform.isWindows;
    if (!isWin) return false;
    if (EscPosReceiptBuilder.normalizePrintMode(printMode) !=
        EscPosReceiptBuilder.modeRawEscPos) {
      return false;
    }
    if (EscPosReceiptBuilder.isVirtualNonEscPosPrinter(printerName)) {
      return false;
    }
    return true;
  }

  static bool _lastRawUsbTimedOut = false;

  /// Sends raw ESC/POS bytes directly to a Windows USB printer via local Rust backend (`winspool.drv`).
  static Future<bool> sendRawEscPosUsb({
    required String printerName,
    required Uint8List bytes,
    String docName = 'SmartLaundry ESC/POS',
  }) async {
    _lastRawUsbTimedOut = false;
    if (printerName.trim().isEmpty || bytes.isEmpty) return false;
    final hook = rawUsbSenderForTesting;
    if (hook != null) {
      return await hook(printerName, bytes, docName);
    }
    try {
      final base = MachineStatusService.instance.dashboardUrl;
      final cleanBase = base.endsWith('/') ? base.substring(0, base.length - 1) : base;
      final uri = Uri.parse('$cleanBase/api/printer/raw-usb');
      final resp = await http
          .post(
            uri,
            headers: {'Content-Type': 'application/json'},
            body: json.encode({
              'printer_name': printerName,
              'doc_name': docName,
              'data_base64': base64Encode(bytes),
            }),
          )
          .timeout(const Duration(seconds: 8));

      if (resp.statusCode == 200) {
        final decoded = json.decode(resp.body);
        if (decoded is Map && decoded['success'] == true) {
          debugPrint(
            '[PrinterService] RAW ESC/POS sent (${decoded['bytes_written']} bytes) -> $printerName',
          );
          return true;
        }
      }
      debugPrint(
        '[PrinterService] RAW USB HTTP ${resp.statusCode}: ${resp.body}',
      );
      return false;
    } catch (e) {
      if (e.toString().contains('TimeoutException')) {
        // Spooler may have already accepted the RAW ESC/POS job; mark timed out to prevent duplicate PDF print.
        _lastRawUsbTimedOut = true;
        debugPrint('[PrinterService] RAW USB send timed out (skipping PDF fallback to avoid double print): $e');
      } else {
        debugPrint('[PrinterService] RAW USB send failed (will fallback to PDF): $e');
      }
      return false;
    }
  }

  /// Clears stuck print jobs and restarts Windows Print Spooler service
  static Future<Map<String, dynamic>> clearPrintSpooler() async {
    if (!Platform.isWindows) {
      return {
        'success': true,
        'message': 'Fitur Clear Spooler khusus sistem operasi Windows.'
      };
    }

    try {
      // 1. Remove all active print jobs across printers
      await Process.run('powershell', [
        '-NoProfile',
        '-Command',
        r'''
        try {
            $printers = Get-Printer -ErrorAction SilentlyContinue
            foreach ($p in $printers) {
                Get-PrintJob -PrinterName $p.Name -ErrorAction SilentlyContinue | Remove-PrintJob -ErrorAction SilentlyContinue
            }
        } catch {}
        '''
      ]);

      // 2. Restart Print Spooler service and purge stuck spool files
      await Process.run('powershell', [
        '-NoProfile',
        '-Command',
        r'''
        try {
            Stop-Service -Name Spooler -Force -ErrorAction SilentlyContinue
            Start-Sleep -Milliseconds 400
            $spoolDir = "$env:SystemRoot\System32\spool\PRINTERS"
            if (Test-Path $spoolDir) {
                Get-ChildItem -Path "$spoolDir\*" -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
            }
            Start-Service -Name Spooler -ErrorAction SilentlyContinue
        } catch {}
        '''
      ]);

      return {
        'success': true,
        'message': 'Antrean Print Spooler Windows berhasil dibersihkan & di-restart.'
      };
    } catch (e) {
      debugPrint('[PrinterService] Error clearing print spooler: $e');
      return {
        'success': false,
        'message': 'Gagal membersihkan spooler: $e'
      };
    }
  }

  /// Get the active connection type ('usb' or 'bluetooth')
  static Future<String> getConnectionType() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString('printer_connection_type') ?? 'usb';
  }

  /// Get active USB print mode (`escpos_raw` or `pdf_graphic`)
  static Future<String> getUsbPrintMode() async {
    final prefs = await SharedPreferences.getInstance();
    return EscPosReceiptBuilder.normalizePrintMode(
      prefs.getString('printer_usb_mode'),
    );
  }

  /// Get active speed preset (`turbo`, `fast`, or `normal`)
  static Future<String> getSpeedPreset() async {
    final prefs = await SharedPreferences.getInstance();
    return EscPosReceiptBuilder.normalizeSpeedPreset(
      prefs.getString('printer_speed_preset'),
    );
  }

  /// Main Print Order Method: Dispatches to USB or Bluetooth based on settings
  static Future<bool> printOrder(Order order) async {
    final prefs = await SharedPreferences.getInstance();
    final connectionType = prefs.getString('printer_connection_type') ?? 'usb';

    if (connectionType == 'usb') {
      return await _printOrderUsb(order);
    } else {
      return await _printOrderBluetooth(order);
    }
  }

  /// Main Print Machine Label Method: Dispatches to USB or Bluetooth based on settings
  static Future<bool> printMachineLabel({
    required String machineName,
    required String customerName,
    required String serviceType,
    DateTime? date,
    String? note,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final connectionType = prefs.getString('printer_connection_type') ?? 'usb';

    if (connectionType == 'usb') {
      return await _printMachineLabelUsb(
        machineName: machineName,
        customerName: customerName,
        serviceType: serviceType,
        date: date ?? DateTime.now(),
        note: note,
      );
    } else {
      return await _printMachineLabelBluetooth(
        machineName: machineName,
        customerName: customerName,
        serviceType: serviceType,
        date: date ?? DateTime.now(),
        note: note,
      );
    }
  }

  static Future<Printer?> _resolveUsbPrinter(String targetPrinterName) async {
    final printers = await Printing.listPrinters();
    if (printers.isEmpty) {
      debugPrint('[PrinterService] Tidak ada printer terdeteksi di Windows.');
      return null;
    }

    if (targetPrinterName.isNotEmpty) {
      try {
        return printers.firstWhere((p) => p.name == targetPrinterName);
      } catch (_) {}
    }

    return printers.firstWhere((p) => p.isDefault, orElse: () => printers.first);
  }

  static Future<_OrderReceiptMetadata> _collectOrderReceiptMetadata(Order order) async {
    int maxDays = 0;
    final db = DatabaseHelper.instance;
    for (var item in order.items) {
      final trans = await db.getTransaction(item.itemId);
      if (trans != null && trans.durationDays != null && trans.durationDays! > maxDays) {
        maxDays = trans.durationDays!;
      }
    }

    String pickupDateStr = '';
    if (maxDays > 0) {
      final pickup = order.orderDate.add(Duration(days: maxDays));
      pickupDateStr = DateFormat('dd/MM/yyyy HH:mm').format(pickup);
    }

    List<Map<String, dynamic>> usageRows = const [];
    try {
      final sqlDb = await db.database;
      usageRows = await sqlDb.query(
        'machine_usage_history',
        where: 'order_id = ?',
        whereArgs: [order.id],
        orderBy: 'started_at ASC',
      );
    } catch (_) {}

    String customerKuponStr = '';
    try {
      final stats = await db.getCustomerFullStats(
        customerId: order.customerId,
        name: order.customerName,
        phone: order.customerPhone,
      );
      if (stats['loyalty_enabled'] == true && order.customerName.isNotEmpty) {
        final activeKupon = stats['wash_count_active'] ?? 0;
        final threshold = stats['loyalty_threshold'] ?? 5;
        final canClaim = activeKupon >= threshold && threshold > 0;
        customerKuponStr = canClaim
            ? '$activeKupon / $threshold (Kamu bisa claim gratis cuci)'
            : '$activeKupon / $threshold';
      }
    } catch (_) {}

    return _OrderReceiptMetadata(
      pickupDateStr: pickupDateStr,
      usageRows: usageRows,
      customerKuponStr: customerKuponStr,
    );
  }

  /// Prints a laundry machine label to USB / Windows System Printer directly
  static Future<bool> _printMachineLabelUsb({
    required String machineName,
    required String customerName,
    required String serviceType,
    required DateTime date,
    String? note,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final targetPrinterName = prefs.getString('printer_usb_name') ?? '';
      final receiptWidth = prefs.getInt('receipt_width') ?? 58;
      final printMode = EscPosReceiptBuilder.normalizePrintMode(
        prefs.getString('printer_usb_mode'),
      );
      final speedPreset = EscPosReceiptBuilder.normalizeSpeedPreset(
        prefs.getString('printer_speed_preset'),
      );
      final autoCut = prefs.getBool('printer_auto_cut') ?? true;

      final selectedPrinter = await _resolveUsbPrinter(targetPrinterName);
      if (selectedPrinter == null) return false;

      if (shouldUseRawEscPosUsb(
        printMode: printMode,
        printerName: selectedPrinter.name,
      )) {
        final rawBytes = EscPosReceiptBuilder.buildMachineLabelBytes(
          machineName: machineName,
          customerName: customerName,
          serviceType: serviceType,
          date: date,
          note: note,
          receiptWidth: receiptWidth,
          speedPreset: speedPreset,
          printerName: selectedPrinter.name,
          autoCut: autoCut,
        );
        final sent = await sendRawEscPosUsb(
          printerName: selectedPrinter.name,
          bytes: rawBytes,
          docName: 'Label_${machineName}_$customerName',
        );
        if (sent) return true;
      }

      final config = ReceiptLayoutConfig.forWidth(receiptWidth);
      final pageFormat = PdfPageFormat(
        config.pageWidthMm * PdfPageFormat.mm,
        double.infinity,
        marginLeft: config.marginLeftMm * PdfPageFormat.mm,
        marginRight: config.marginRightMm * PdfPageFormat.mm,
        marginTop: 2 * PdfPageFormat.mm,
        marginBottom: 4 * PdfPageFormat.mm,
      );

      final pdfBytes = await _generateMachineLabelPdf(
        machineName: machineName,
        customerName: customerName,
        serviceType: serviceType,
        date: date,
        note: note,
        config: config,
        pageFormat: pageFormat,
      );

      return await Printing.directPrintPdf(
        printer: selectedPrinter,
        onLayout: (format) => pdfBytes,
        name: 'Label_${machineName}_$customerName',
        format: pageFormat,
      );
    } catch (e) {
      debugPrint('[PrinterService] Error printing machine label via USB: $e');
      return false;
    }
  }

  /// Generates crisp, framed PDF bytes for Machine Label matching the requested thermal box format
  static Future<Uint8List> _generateMachineLabelPdf({
    required String machineName,
    required String customerName,
    required String serviceType,
    required DateTime date,
    String? note,
    required ReceiptLayoutConfig config,
    required PdfPageFormat pageFormat,
  }) async {
    final doc = pw.Document();
    final dateStr = DateFormat('dd MMM').format(date);

    doc.addPage(
      pw.Page(
        pageFormat: pageFormat,
        build: (pw.Context ctx) {
          return pw.Container(
            padding: const pw.EdgeInsets.all(6),
            decoration: pw.BoxDecoration(
              border: pw.Border.all(color: PdfColors.black, width: 1.8),
              borderRadius: const pw.BorderRadius.all(pw.Radius.circular(4)),
            ),
            child: pw.Column(
              crossAxisAlignment: pw.CrossAxisAlignment.stretch,
              mainAxisSize: pw.MainAxisSize.min,
              children: [
                // Top Left: Machine Name
                pw.Row(
                  mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                  children: [
                    pw.Text(
                      machineName,
                      style: pw.TextStyle(
                        fontWeight: pw.FontWeight.bold,
                        fontSize: config.bodyTextSize + 1.5,
                      ),
                    ),
                  ],
                ),
                pw.SizedBox(height: 8),

                // Center: Customer Name (LARGE BOLD)
                pw.Center(
                  child: pw.Text(
                    customerName.toUpperCase(),
                    style: pw.TextStyle(
                      fontWeight: pw.FontWeight.bold,
                      fontSize: config.headerTitleSize + 4.5,
                    ),
                    textAlign: pw.TextAlign.center,
                  ),
                ),
                pw.SizedBox(height: 3),

                // Center: Solid Horizontal Separator Bar
                pw.Center(
                  child: pw.Container(
                    width: 120,
                    height: 2.2,
                    color: PdfColors.black,
                  ),
                ),
                pw.SizedBox(height: 5),

                // Center: Service Type
                pw.Center(
                  child: pw.Text(
                    serviceType,
                    style: pw.TextStyle(
                      fontWeight: pw.FontWeight.bold,
                      fontSize: config.headerTitleSize + 0.5,
                    ),
                    textAlign: pw.TextAlign.center,
                  ),
                ),
                if (note != null && note.trim().isNotEmpty) ...[
                  pw.SizedBox(height: 3),
                  pw.Center(
                    child: pw.Text(
                      'Catatan: ${note.trim()}',
                      style: pw.TextStyle(
                        fontWeight: pw.FontWeight.bold,
                        fontStyle: pw.FontStyle.italic,
                        fontSize: config.smallTextSize + 0.5,
                      ),
                      textAlign: pw.TextAlign.center,
                    ),
                  ),
                ],
                pw.SizedBox(height: 10),

                // Bottom Right: Date
                pw.Row(
                  mainAxisAlignment: pw.MainAxisAlignment.end,
                  children: [
                    pw.Text(
                      dateStr,
                      style: pw.TextStyle(
                        fontWeight: pw.FontWeight.bold,
                        fontSize: config.smallTextSize + 1.5,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          );
        },
      ),
    );

    return await doc.save();
  }

  /// Prints a machine label via Bluetooth thermal printer
  static Future<bool> _printMachineLabelBluetooth({
    required String machineName,
    required String customerName,
    required String serviceType,
    required DateTime date,
    String? note,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final address = prefs.getString('printer_mac') ?? prefs.getString('printer_bt_address') ?? '';
    final btName = prefs.getString('printer_name') ?? '';
    final receiptWidth = prefs.getInt('receipt_width') ?? 58;
    final speedPreset = EscPosReceiptBuilder.normalizeSpeedPreset(
      prefs.getString('printer_speed_preset'),
    );
    final autoCut = prefs.getBool('printer_auto_cut') ?? true;
    if (address.isEmpty) return false;

    bool connected = await PrintBluetoothThermal.connectionStatus;
    if (!connected) {
      connected = await PrintBluetoothThermal.connect(macPrinterAddress: address);
      if (!connected) return false;
    }

    try {
      final bytes = EscPosReceiptBuilder.buildMachineLabelBytes(
        machineName: machineName,
        customerName: customerName,
        serviceType: serviceType,
        date: date,
        note: note,
        receiptWidth: receiptWidth,
        speedPreset: speedPreset,
        printerName: btName,
        autoCut: autoCut,
      );
      return await PrintBluetoothThermal.writeBytes(bytes);
    } catch (e) {
      debugPrint('[PrinterService] Bluetooth Label Exception: $e');
      return false;
    }
  }

  /// Prints an order receipt to USB / Windows System Printer directly
  static Future<bool> _printOrderUsb(Order order) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final targetPrinterName = prefs.getString('printer_usb_name') ?? '';
      final receiptWidth = prefs.getInt('receipt_width') ?? 58;
      final printMode = EscPosReceiptBuilder.normalizePrintMode(
        prefs.getString('printer_usb_mode'),
      );
      final speedPreset = EscPosReceiptBuilder.normalizeSpeedPreset(
        prefs.getString('printer_speed_preset'),
      );
      final autoCut = prefs.getBool('printer_auto_cut') ?? true;
      final businessName = prefs.getString('biz_name') ?? 'Smart Laundry';
      final businessAddress = prefs.getString('biz_address') ?? 'Jl. Raya Utama No. 8';
      final businessPhone = prefs.getString('biz_phone') ?? '08123456789';
      final footerNote = prefs.getString('biz_footer') ?? 'Terima kasih telah mencuci di Smart Laundry!';

      final selectedPrinter = await _resolveUsbPrinter(targetPrinterName);
      if (selectedPrinter == null) return false;

      final meta = await _collectOrderReceiptMetadata(order);

      if (shouldUseRawEscPosUsb(
        printMode: printMode,
        printerName: selectedPrinter.name,
      )) {
        final rawBytes = EscPosReceiptBuilder.buildOrderReceiptBytes(
          order: order,
          businessName: businessName,
          businessAddress: businessAddress,
          businessPhone: businessPhone,
          footerNote: footerNote,
          receiptWidth: receiptWidth,
          speedPreset: speedPreset,
          printerName: selectedPrinter.name,
          autoCut: autoCut,
          pickupDateStr: meta.pickupDateStr,
          usageRows: meta.usageRows,
          customerKuponStr: meta.customerKuponStr,
        );
        final sent = await sendRawEscPosUsb(
          printerName: selectedPrinter.name,
          bytes: rawBytes,
          docName: 'Nota_Laundry_${order.id}',
        );
        if (sent || _lastRawUsbTimedOut) return true;
      }

      final config = ReceiptLayoutConfig.forWidth(receiptWidth);
      final pageFormat = PdfPageFormat(
        config.pageWidthMm * PdfPageFormat.mm,
        double.infinity,
        marginLeft: config.marginLeftMm * PdfPageFormat.mm,
        marginRight: config.marginRightMm * PdfPageFormat.mm,
        marginTop: 2 * PdfPageFormat.mm,
        marginBottom: 4 * PdfPageFormat.mm,
      );

      final pdfBytes = await _generateReceiptPdf(
        order: order,
        businessName: businessName,
        businessAddress: businessAddress,
        businessPhone: businessPhone,
        footerNote: footerNote,
        config: config,
        pageFormat: pageFormat,
        meta: meta,
      );

      return await Printing.directPrintPdf(
        printer: selectedPrinter,
        onLayout: (format) => pdfBytes,
        name: 'Nota_Laundry_${order.id}',
        format: pageFormat,
      );
    } catch (e) {
      debugPrint('[PrinterService] Error printing via USB: $e');
      return false;
    }
  }

  /// Generates clean, crisp PDF bytes for Receipt Print matching standard POS thermal & Epson TM-U220 dot matrix styling
  static Future<Uint8List> _generateReceiptPdf({
    required Order order,
    required String businessName,
    required String businessAddress,
    required String businessPhone,
    required String footerNote,
    required ReceiptLayoutConfig config,
    required PdfPageFormat pageFormat,
    required _OrderReceiptMetadata meta,
  }) async {
    final doc = pw.Document();

    final d = order.orderDate;
    final dateStr = DateFormat('dd/MM/yyyy HH:mm').format(d);
    final pickupDateStr = meta.pickupDateStr;
    final usageRows = meta.usageRows;
    final customerKuponStr = meta.customerKuponStr;

    final paymentSummary = ReceiptPaymentHelper.fromOrder(order);
    final bool isLunas = paymentSummary.isLunas;
    final int sisaTagihan = paymentSummary.sisaTagihan;

    doc.addPage(
      pw.Page(
        pageFormat: pageFormat,
        build: (pw.Context ctx) {
          return pw.Column(
            crossAxisAlignment: pw.CrossAxisAlignment.stretch,
            children: [
              // 1. Header Toko
              pw.Center(
                child: pw.Text(
                  businessName.toUpperCase(),
                  style: pw.TextStyle(fontWeight: pw.FontWeight.bold, fontSize: config.headerTitleSize),
                  textAlign: pw.TextAlign.center,
                ),
              ),
              if (businessAddress.isNotEmpty) ...[
                pw.SizedBox(height: 1.5),
                pw.Center(
                  child: pw.Text(
                    businessAddress,
                    style: pw.TextStyle(fontSize: config.headerSubSize),
                    textAlign: pw.TextAlign.center,
                  ),
                ),
              ],
              if (businessPhone.isNotEmpty) ...[
                pw.SizedBox(height: 1.5),
                pw.Center(
                  child: pw.Text(
                    'Tel: $businessPhone',
                    style: pw.TextStyle(fontSize: config.headerSubSize),
                    textAlign: pw.TextAlign.center,
                  ),
                ),
              ],
              pw.SizedBox(height: config.spacing),
              pw.Divider(thickness: config.dividerThickness, height: 6),
              pw.SizedBox(height: 2),

              // 2. Info Nota & Pelanggan
              pw.Row(
                mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                children: [
                  pw.Text('Nota: #${order.id}', style: pw.TextStyle(fontWeight: pw.FontWeight.bold, fontSize: config.sectionTitleSize)),
                  pw.Text(dateStr, style: pw.TextStyle(fontSize: config.smallTextSize)),
                ],
              ),
              pw.SizedBox(height: 2),
              pw.Text('Pelanggan: ${order.customerName}', style: pw.TextStyle(fontWeight: pw.FontWeight.bold, fontSize: config.sectionTitleSize)),
              if (pickupDateStr.isNotEmpty) ...[
                pw.SizedBox(height: 2),
                pw.Text('Estimasi Selesai: $pickupDateStr', style: pw.TextStyle(fontWeight: pw.FontWeight.bold, fontSize: config.smallTextSize)),
              ],
              if (usageRows.isNotEmpty) ...[
                pw.SizedBox(height: 2),
                if (usageRows.length == 1) ...[
                  pw.Row(
                    mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                    children: [
                      pw.Text('Mesin:', style: pw.TextStyle(fontSize: config.smallTextSize, fontWeight: pw.FontWeight.bold)),
                      pw.Text(
                        '${usageRows.first['machine_name']} (${DateFormat('HH:mm').format(DateTime.parse(usageRows.first['started_at'] as String).toLocal())})',
                        style: pw.TextStyle(fontSize: config.smallTextSize, fontWeight: pw.FontWeight.bold),
                      ),
                    ],
                  ),
                ] else ...[
                  pw.Text('Alokasi Mesin (${usageRows.length} Siklus):', style: pw.TextStyle(fontSize: config.smallTextSize, fontWeight: pw.FontWeight.bold)),
                  ...usageRows.map((u) {
                    final startedAt = DateTime.parse(u['started_at'] as String).toLocal();
                    return pw.Padding(
                      padding: const pw.EdgeInsets.only(left: 4, top: 1),
                      child: pw.Text('• ${u['machine_name']} - ${DateFormat('HH:mm').format(startedAt)}', style: pw.TextStyle(fontSize: config.smallTextSize - 0.5)),
                    );
                  }),
                ],
              ],
              pw.SizedBox(height: config.spacing),
              pw.Divider(thickness: config.dividerThickness, height: 6),
              pw.SizedBox(height: 2),

              // 3. Daftar Item
              ...order.items.map((item) {
                final bool isLegacyGosok = Order.isPreMultipliedGosokOrder(order);
                final priceFormatted = formatRp(item.price);
                final subtotal = formatRp(order.effectiveItemSubtotal(item));
                return pw.Padding(
                  padding: const pw.EdgeInsets.symmetric(vertical: 2.0),
                  child: pw.Column(
                    crossAxisAlignment: pw.CrossAxisAlignment.start,
                    children: [
                      pw.Row(
                        mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                        children: [
                          pw.Expanded(
                            child: pw.Text(
                              item.itemName,
                              style: pw.TextStyle(fontWeight: pw.FontWeight.bold, fontSize: config.bodyTextSize),
                            ),
                          ),
                          pw.Text(
                            subtotal,
                            style: pw.TextStyle(fontWeight: pw.FontWeight.bold, fontSize: config.bodyTextSize),
                          ),
                        ],
                      ),
                      pw.Text(
                        isLegacyGosok ? '${item.quantity} kg' : '${item.quantity} x $priceFormatted',
                        style: pw.TextStyle(fontSize: config.smallTextSize, color: PdfColors.grey800),
                      ),
                      if (TubNoteHelper.cleanCustomerNote(item.note).isNotEmpty)
                        pw.Text(
                          'Catatan: ${TubNoteHelper.cleanCustomerNote(item.note)}',
                          style: pw.TextStyle(fontSize: config.smallTextSize - 0.5, color: PdfColors.grey700),
                        ),
                    ],
                  ),
                );
              }),
              pw.SizedBox(height: config.spacing),
              pw.Divider(thickness: config.dividerThickness, height: 6),
              pw.SizedBox(height: 2),

              // 4. Financial Total & Payment Status
              pw.Row(
                mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                children: [
                  pw.Text('TOTAL TAGIHAN:', style: pw.TextStyle(fontWeight: pw.FontWeight.bold, fontSize: config.totalTextSize)),
                  pw.Text(formatRp(order.totalAmount), style: pw.TextStyle(fontWeight: pw.FontWeight.bold, fontSize: config.totalTextSize)),
                ],
              ),
              pw.SizedBox(height: 3),
              if (order.paymentMethod.isNotEmpty) ...[
                pw.Row(
                  mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                  children: [
                    pw.Text('Metode Bayar:', style: pw.TextStyle(fontSize: config.smallTextSize)),
                    pw.Text(order.paymentMethod.toUpperCase(), style: pw.TextStyle(fontSize: config.smallTextSize, fontWeight: pw.FontWeight.bold)),
                  ],
                ),
                pw.SizedBox(height: 2),
              ],
              pw.Row(
                mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                children: [
                  pw.Text('${ReceiptPaymentHelper.labelUangBayar}:', style: pw.TextStyle(fontSize: config.smallTextSize)),
                  pw.Text(
                    formatRp(paymentSummary.uangBayar),
                    style: pw.TextStyle(fontSize: config.smallTextSize, fontWeight: pw.FontWeight.bold),
                  ),
                ],
              ),
              pw.SizedBox(height: 2),
              pw.Row(
                mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                children: [
                  pw.Text('${ReceiptPaymentHelper.labelUangKembalian}:', style: pw.TextStyle(fontSize: config.smallTextSize, fontWeight: pw.FontWeight.bold)),
                  pw.Text(
                    formatRp(paymentSummary.uangKembalian),
                    style: pw.TextStyle(fontSize: config.smallTextSize, fontWeight: pw.FontWeight.bold),
                  ),
                ],
              ),
              pw.SizedBox(height: 2),
              if (isLunas) ...[
                pw.Row(
                  mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                  children: [
                    pw.Text('Status:', style: pw.TextStyle(fontSize: config.smallTextSize)),
                    pw.Text('LUNAS', style: pw.TextStyle(fontWeight: pw.FontWeight.bold, fontSize: config.sectionTitleSize, color: PdfColors.green900)),
                  ],
                ),
              ] else if (order.paidAmount > 0) ...[
                pw.Row(
                  mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                  children: [
                    pw.Text('SISA TAGIHAN:', style: pw.TextStyle(fontWeight: pw.FontWeight.bold, fontSize: config.sectionTitleSize)),
                    pw.Text(formatRp(sisaTagihan), style: pw.TextStyle(fontWeight: pw.FontWeight.bold, fontSize: config.sectionTitleSize)),
                  ],
                ),
              ] else ...[
                pw.Row(
                  mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                  children: [
                    pw.Text('STATUS:', style: pw.TextStyle(fontSize: config.smallTextSize)),
                    pw.Text('BELUM BAYAR', style: pw.TextStyle(fontWeight: pw.FontWeight.bold, fontSize: config.sectionTitleSize)),
                  ],
                ),
              ],
              pw.SizedBox(height: config.spacing),
              pw.Divider(thickness: config.dividerThickness, height: 6),
              if (customerKuponStr.isNotEmpty) ...[
                pw.SizedBox(height: 2),
                pw.Row(
                  mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                  children: [
                    pw.Text('Kupon Cuci:', style: pw.TextStyle(fontWeight: pw.FontWeight.bold, fontSize: config.smallTextSize)),
                    pw.Text(customerKuponStr, style: pw.TextStyle(fontWeight: pw.FontWeight.bold, fontSize: config.smallTextSize)),
                  ],
                ),
                pw.SizedBox(height: 2),
                pw.Divider(thickness: config.dividerThickness, height: 6),
              ],
              pw.SizedBox(height: 4),

              // 5. Footer Message
              pw.Center(
                child: pw.Text(
                  footerNote,
                  style: pw.TextStyle(fontSize: config.smallTextSize),
                  textAlign: pw.TextAlign.center,
                ),
              ),
              pw.SizedBox(height: 18),
            ],
          );
        },
      ),
    );

    return await doc.save();
  }

  /// Prints an order receipt via Bluetooth thermal printer.
  static Future<bool> _printOrderBluetooth(Order order) async {
    final prefs = await SharedPreferences.getInstance();
    final address = prefs.getString('printer_mac') ?? prefs.getString('printer_bt_address') ?? '';
    final btName = prefs.getString('printer_name') ?? '';
    final receiptWidth = prefs.getInt('receipt_width') ?? 58;
    final speedPreset = EscPosReceiptBuilder.normalizeSpeedPreset(
      prefs.getString('printer_speed_preset'),
    );
    final autoCut = prefs.getBool('printer_auto_cut') ?? true;
    final businessName = prefs.getString('biz_name') ?? prefs.getString('business_name') ?? 'Smart Laundry';
    final businessAddress = prefs.getString('biz_address') ?? prefs.getString('business_address') ?? '';
    final businessPhone = prefs.getString('biz_phone') ?? prefs.getString('business_phone') ?? '';
    final footerNote = prefs.getString('biz_footer') ?? 'Terima kasih telah mencuci di Smart Laundry!';

    if (address.isEmpty) return false;

    // Ensure connected
    bool connected = await PrintBluetoothThermal.connectionStatus;
    if (!connected) {
      connected = await PrintBluetoothThermal.connect(macPrinterAddress: address);
      if (!connected) return false;
    }

    try {
      final meta = await _collectOrderReceiptMetadata(order);
      final bytes = EscPosReceiptBuilder.buildOrderReceiptBytes(
        order: order,
        businessName: businessName,
        businessAddress: businessAddress,
        businessPhone: businessPhone,
        footerNote: footerNote,
        receiptWidth: receiptWidth,
        speedPreset: speedPreset,
        printerName: btName,
        autoCut: autoCut,
        pickupDateStr: meta.pickupDateStr,
        usageRows: meta.usageRows,
        customerKuponStr: meta.customerKuponStr,
      );
      return await PrintBluetoothThermal.writeBytes(bytes);
    } catch (e) {
      debugPrint('[PrinterService] Bluetooth Exception: $e');
      return false;
    }
  }

  /// Print Test Page on the configured active printer (USB or Bluetooth)
  static Future<bool> printTestPage() async {
    final prefs = await SharedPreferences.getInstance();
    final connectionType = prefs.getString('printer_connection_type') ?? 'usb';
    final businessName = prefs.getString('biz_name') ?? 'Smart Laundry';
    final businessAddress = prefs.getString('biz_address') ?? 'Jl. Raya Utama No. 8';
    final businessPhone = prefs.getString('biz_phone') ?? '08123456789';
    final receiptWidth = prefs.getInt('receipt_width') ?? 58;
    final printMode = EscPosReceiptBuilder.normalizePrintMode(
      prefs.getString('printer_usb_mode'),
    );
    final speedPreset = EscPosReceiptBuilder.normalizeSpeedPreset(
      prefs.getString('printer_speed_preset'),
    );
    final autoCut = prefs.getBool('printer_auto_cut') ?? true;

    if (connectionType == 'usb') {
      try {
        final targetPrinterName = prefs.getString('printer_usb_name') ?? '';
        final selectedPrinter = await _resolveUsbPrinter(targetPrinterName);
        if (selectedPrinter == null) return false;

        if (shouldUseRawEscPosUsb(
          printMode: printMode,
          printerName: selectedPrinter.name,
        )) {
          final rawBytes = EscPosReceiptBuilder.buildTestPageBytes(
            businessName: businessName,
            businessAddress: businessAddress,
            businessPhone: businessPhone,
            printerName: selectedPrinter.name,
            receiptWidth: receiptWidth,
            speedPreset: speedPreset,
            connectionLabel: 'USB RAW ESC/POS',
            autoCut: autoCut,
          );
          final sent = await sendRawEscPosUsb(
            printerName: selectedPrinter.name,
            bytes: rawBytes,
            docName: 'Test_Print_POS',
          );
          if (sent) return true;
        }

        final config = ReceiptLayoutConfig.forWidth(receiptWidth);
        final pageFormat = PdfPageFormat(
          config.pageWidthMm * PdfPageFormat.mm,
          double.infinity,
          marginLeft: config.marginLeftMm * PdfPageFormat.mm,
          marginRight: config.marginRightMm * PdfPageFormat.mm,
          marginTop: 2 * PdfPageFormat.mm,
          marginBottom: 4 * PdfPageFormat.mm,
        );

        final doc = pw.Document();
        doc.addPage(
          pw.Page(
            pageFormat: pageFormat,
            build: (ctx) => pw.Column(
              crossAxisAlignment: pw.CrossAxisAlignment.stretch,
              children: [
                pw.Center(
                  child: pw.Text(
                    businessName.toUpperCase(),
                    style: pw.TextStyle(fontWeight: pw.FontWeight.bold, fontSize: config.headerTitleSize),
                    textAlign: pw.TextAlign.center,
                  ),
                ),
                if (businessAddress.isNotEmpty) ...[
                  pw.SizedBox(height: 1.5),
                  pw.Center(
                    child: pw.Text(
                      businessAddress,
                      style: pw.TextStyle(fontSize: config.headerSubSize),
                      textAlign: pw.TextAlign.center,
                    ),
                  ),
                ],
                if (businessPhone.isNotEmpty) ...[
                  pw.SizedBox(height: 1.5),
                  pw.Center(
                    child: pw.Text(
                      'Tel: $businessPhone',
                      style: pw.TextStyle(fontSize: config.headerSubSize),
                      textAlign: pw.TextAlign.center,
                    ),
                  ),
                ],
                pw.SizedBox(height: config.spacing),
                pw.Divider(thickness: config.dividerThickness, height: 6),
                pw.Center(
                  child: pw.Text(
                    'PENGUJIAN PRINTER KASIR',
                    style: pw.TextStyle(fontWeight: pw.FontWeight.bold, fontSize: config.sectionTitleSize),
                  ),
                ),
                pw.Divider(thickness: config.dividerThickness, height: 6),
                pw.Text('Koneksi: KABEL USB / PDF GRAFIS', style: pw.TextStyle(fontSize: config.smallTextSize)),
                pw.Text('Printer: ${selectedPrinter.name}', style: pw.TextStyle(fontWeight: pw.FontWeight.bold, fontSize: config.bodyTextSize)),
                pw.Text('Format Kertas: $receiptWidth mm ${receiptWidth == 76 ? "(Epson TM-U220D Dot Matrix)" : ""}', style: pw.TextStyle(fontWeight: pw.FontWeight.bold, fontSize: config.smallTextSize)),
                pw.Text('Waktu: ${DateFormat("dd/MM/yyyy HH:mm:ss").format(DateTime.now())}', style: pw.TextStyle(fontSize: config.smallTextSize)),
                pw.SizedBox(height: config.spacing),
                pw.Divider(thickness: config.dividerThickness, height: 6),
                pw.Center(
                  child: pw.Text(
                    'STATUS: PRINTER BERFUNGSI DENGAN BAIK!',
                    style: pw.TextStyle(fontWeight: pw.FontWeight.bold, fontSize: config.bodyTextSize),
                  ),
                ),
                pw.SizedBox(height: 18),
              ],
            ),
          ),
        );

        return await Printing.directPrintPdf(
          printer: selectedPrinter,
          onLayout: (f) => doc.save(),
          name: 'Test_Print_POS',
          format: pageFormat,
        );
      } catch (e) {
        debugPrint('[PrinterService] USB Test print error: $e');
        return false;
      }
    } else {
      final address = prefs.getString('printer_mac') ?? '';
      final btName = prefs.getString('printer_name') ?? address;
      if (address.isEmpty) return false;

      bool connected = await PrintBluetoothThermal.connectionStatus;
      if (!connected) {
        connected = await PrintBluetoothThermal.connect(macPrinterAddress: address);
        if (!connected) return false;
      }

      try {
        final bytes = EscPosReceiptBuilder.buildTestPageBytes(
          businessName: businessName,
          businessAddress: businessAddress,
          businessPhone: businessPhone,
          printerName: btName,
          receiptWidth: receiptWidth,
          speedPreset: speedPreset,
          connectionLabel: 'BLUETOOTH ESC/POS',
          autoCut: autoCut,
        );
        return await PrintBluetoothThermal.writeBytes(bytes);
      } catch (e) {
        debugPrint('[PrinterService] Bluetooth Test Page Exception: $e');
        return false;
      }
    }
  }
}
