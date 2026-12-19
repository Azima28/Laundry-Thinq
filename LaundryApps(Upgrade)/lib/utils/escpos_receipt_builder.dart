import 'dart:typed_data';
import 'package:intl/intl.dart';
import '../database/models/order_model.dart';
import 'currency_format.dart';
import 'receipt_payment_helper.dart';
import 'tub_note_helper.dart';

/// Pure-Dart ESC/POS RAW byte generator optimized for:
/// - Impact Dot Matrix 76mm (Epson TM-U220A/B/D, Star SP700)
/// - Thermal 58mm & 80mm USB / Bluetooth printers
///
/// Uses strictly universal ESC/POS commands (`ESC @`, `ESC U`, `ESC M`, `ESC !`,
/// `ESC E`, `ESC a`, `ESC 2`, `ESC 3`, `ESC d`, `GS V`) so zero garbage bytes
/// are ever emitted on Epson TM-U220 or generic thermal printers.
class EscPosReceiptBuilder {
  static const String modeRawEscPos = 'escpos_raw';
  static const String modePdfGraphic = 'pdf_graphic';

  static const String speedTurbo = 'turbo';
  static const String speedFast = 'fast';
  static const String speedNormal = 'normal';

  /// Normalizes persisted mode strings to a known value.
  static String normalizePrintMode(String? raw) {
    final v = (raw ?? '').trim().toLowerCase();
    if (v == modePdfGraphic || v == 'pdf') return modePdfGraphic;
    return modeRawEscPos;
  }

  /// Normalizes persisted speed preset strings to a known value.
  static String normalizeSpeedPreset(String? raw) {
    final v = (raw ?? '').trim().toLowerCase();
    if (v == speedTurbo) return speedTurbo;
    if (v == speedNormal) return speedNormal;
    return speedFast;
  }

  static String speedLabel(String preset) {
    switch (normalizeSpeedPreset(preset)) {
      case speedTurbo:
        return 'Super Cepat (Turbo)';
      case speedNormal:
        return 'Tebal & Jelas (2-Ply)';
      default:
        return 'Cepat (Rekomendasi)';
    }
  }

  /// Detects virtual / document printers that do NOT accept RAW ESC/POS streams
  /// so they gracefully fall back to Windows PDF rendering.
  static bool isVirtualNonEscPosPrinter(String printerName) {
    final low = printerName.trim().toLowerCase();
    if (low.isEmpty) return false;
    const virtualKeywords = [
      'microsoft print to pdf',
      'onenote',
      'xps document',
      'microsoft xps',
      'fax',
      'adobe pdf',
      'pdfcreator',
      'cutepdf',
      'foxit',
      'bullzip',
      'dopdf',
      'nitro pdf',
      'rustdesk',
      'snagit',
      'send to',
      'anydesk',
    ];
    for (final kw in virtualKeywords) {
      if (low.contains(kw)) return true;
    }
    return false;
  }

  /// Detects impact dot-matrix POS printers (e.g. Epson TM-U220D / Star SP700).
  static bool isDotMatrixPrinter(String printerName, int receiptWidth) {
    if (receiptWidth == 76) return true;
    final low = printerName.trim().toLowerCase();
    const dotMatrixKeywords = [
      'tm-u220',
      'tmu220',
      'u220',
      'sp700',
      'dot matrix',
      'lx-300',
      'lx-310',
      'lq-310',
      'impact',
    ];
    for (final kw in dotMatrixKeywords) {
      if (low.contains(kw)) return true;
    }
    return false;
  }

  /// Printable character columns per line for the active paper width & speed preset.
  /// - Epson TM-U220 76mm: Font B (`fast`/`turbo`) = 40 cols (6.0 lps!), Font A (`normal`) = 33 cols (4.7 lps).
  /// - Thermal 58mm: Font A = 32 cols.
  /// - Thermal 80mm: Font A = 48 cols.
  static int columnsFor({
    required int receiptWidth,
    required String speedPreset,
    bool isDotMatrix = false,
  }) {
    final normSpeed = normalizeSpeedPreset(speedPreset);
    if (isDotMatrix || receiptWidth == 76) {
      return normSpeed == speedNormal ? 33 : 40;
    }
    if (receiptWidth == 80) {
      return 48;
    }
    return 32;
  }

  /// Returns `true` when ESC/POS Font B (`ESC M 1`) should be used.
  static bool usesFontB({
    required int receiptWidth,
    required String speedPreset,
    bool isDotMatrix = false,
  }) {
    final normSpeed = normalizeSpeedPreset(speedPreset);
    return (isDotMatrix || receiptWidth == 76) && normSpeed != speedNormal;
  }

  /// Converts Unicode characters cleanly to safe printable 7-bit ASCII so
  /// ESC/POS printers never output UTF-8 mojibake (e.g., `•` -> `-`).
  static String sanitizeAscii(String input) {
    if (input.isEmpty) return '';
    final sb = StringBuffer();
    for (final rune in input.runes) {
      switch (rune) {
        case 0x0A: // LF
          sb.write('\n');
          break;
        case 0x0D: // CR (ignore, we emit \n explicitly)
          break;
        case 0x09: // TAB
          sb.write(' ');
          break;
        case 0x00A0: // NBSP
          sb.write(' ');
          break;
        case 0x2022: // • bullet
        case 0x2013: // – en-dash
        case 0x2014: // — em-dash
        case 0x2212: // − minus
          sb.write('-');
          break;
        case 0x2018: // ‘
        case 0x2019: // ’
          sb.write("'");
          break;
        case 0x201C: // “
        case 0x201D: // ”
          sb.write('"');
          break;
        case 0x00D7: // ×
          sb.write('x');
          break;
        default:
          if (rune >= 0x20 && rune <= 0x7E) {
            sb.writeCharCode(rune);
          } else {
            sb.write(' ');
          }
      }
    }
    return sb.toString();
  }

  /// Word-wraps sanitized text cleanly into lines of at most [width] columns.
  static List<String> wrapText(String text, int width) {
    final safe = sanitizeAscii(text).trim();
    if (safe.isEmpty || width <= 0) return const [];
    final List<String> out = [];
    for (final rawLine in safe.split('\n')) {
      final line = rawLine.trim();
      if (line.isEmpty) continue;
      if (line.length <= width) {
        out.add(line);
        continue;
      }
      final words = line.split(RegExp(r'\s+'));
      String current = '';
      for (final word in words) {
        if (word.isEmpty) continue;
        if (current.isEmpty) {
          if (word.length <= width) {
            current = word;
          } else {
            var remaining = word;
            while (remaining.length > width) {
              out.add(remaining.substring(0, width));
              remaining = remaining.substring(width);
            }
            current = remaining;
          }
        } else if (current.length + 1 + word.length <= width) {
          current = '$current $word';
        } else {
          out.add(current);
          if (word.length <= width) {
            current = word;
          } else {
            var remaining = word;
            while (remaining.length > width) {
              out.add(remaining.substring(0, width));
              remaining = remaining.substring(width);
            }
            current = remaining;
          }
        }
      }
      if (current.isNotEmpty) {
        out.add(current);
      }
    }
    return out;
  }

  /// Formats a two-column left/right row fitting exact [width] columns without overflow.
  static List<String> formatLeftRight(String left, String right, int width) {
    final l = sanitizeAscii(left).trim();
    final r = sanitizeAscii(right).trim();
    if (r.isEmpty) return wrapText(l, width);
    if (l.isEmpty) {
      final pad = width - r.length;
      return [pad > 0 ? '${' ' * pad}$r' : r];
    }
    if (l.length + 1 + r.length <= width) {
      final spaces = width - l.length - r.length;
      return ['$l${' ' * spaces}$r'];
    }
    // Wrap left text and align right text cleanly on the last line or its own flush-right line.
    final wrappedLeft = wrapText(l, width);
    if (wrappedLeft.isEmpty) {
      final pad = width - r.length;
      return [pad > 0 ? '${' ' * pad}$r' : r];
    }
    final last = wrappedLeft.last;
    if (last.length + 1 + r.length <= width) {
      final spaces = width - last.length - r.length;
      wrappedLeft[wrappedLeft.length - 1] = '$last${' ' * spaces}$r';
      return wrappedLeft;
    }
    final pad = width - r.length;
    wrappedLeft.add(pad > 0 ? '${' ' * pad}$r' : r);
    return wrappedLeft;
  }

  static void _writeLine(List<int> bytes, String text) {
    bytes.addAll(sanitizeAscii(text).codeUnits);
    bytes.add(0x0A);
  }

  static void _writeInitAndSpeed(
    List<int> bytes, {
    required int receiptWidth,
    required String speedPreset,
    required bool isDotMatrix,
  }) {
    final normSpeed = normalizeSpeedPreset(speedPreset);
    final useFontB = usesFontB(
      receiptWidth: receiptWidth,
      speedPreset: normSpeed,
      isDotMatrix: isDotMatrix,
    );

    // 1. ESC @ : Reset printer to clean baseline
    bytes.addAll([0x1B, 0x40]);

    // 2. ESC U 0 : Enable Bidirectional printing (critical 2x speed boost on Epson TM-U220!)
    bytes.addAll([0x1B, 0x55, 0x00]);

    // 3. ESC M n : Font A (0) or Font B (1 - 40 cols / 6.0 lps on TM-U220)
    bytes.addAll([0x1B, 0x4D, useFontB ? 0x01 : 0x00]);

    // 4. ESC ! n : Baseline character mode matching selected font (normal weight/size)
    bytes.addAll([0x1B, 0x21, useFontB ? 0x01 : 0x00]);

    // 5. Line spacing: compact in Turbo for shorter carriage/paper travel, default otherwise
    if (normSpeed == speedTurbo) {
      bytes.addAll([0x1B, 0x33, isDotMatrix ? 20 : 24]);
    } else {
      bytes.addAll([0x1B, 0x32]);
    }
  }

  static void _setAlign(List<int> bytes, int align) {
    // 0 = Left, 1 = Center, 2 = Right
    bytes.addAll([0x1B, 0x61, align]);
  }

  static void _setBold(List<int> bytes, bool enabled) {
    bytes.addAll([0x1B, 0x45, enabled ? 0x01 : 0x00]);
  }

  static void _setMode(
    List<int> bytes, {
    required bool useFontB,
    bool bold = false,
    bool doubleHeight = false,
    bool doubleWidth = false,
  }) {
    int mode = 0;
    if (useFontB) mode |= 0x01;
    if (bold) mode |= 0x08;
    if (doubleHeight) mode |= 0x10;
    if (doubleWidth) mode |= 0x20;
    bytes.addAll([0x1B, 0x21, mode]);
  }

  static void _finishAndCut(
    List<int> bytes, {
    required bool isDotMatrix,
    required bool autoCut,
    required String speedPreset,
  }) {
    final normSpeed = normalizeSpeedPreset(speedPreset);
    // Reset alignment & bold before feeding
    _setBold(bytes, false);
    _setAlign(bytes, 0);

    // Feed enough lines to clear tear bar / cutter cleanly
    final int feedLines = isDotMatrix
        ? (normSpeed == speedTurbo ? 5 : 6)
        : (normSpeed == speedTurbo ? 3 : 4);
    bytes.addAll([0x1B, 0x64, feedLines]);

    if (autoCut) {
      // GS V 66 0 : Partial cut (supported by TM-U220A/B & thermal cutters; safely ignored by TM-U220D tear-bar)
      bytes.addAll([0x1D, 0x56, 0x42, 0x00]);
    }
  }

  /// Builds full ESC/POS RAW bytes for a Laundry Order Receipt.
  static Uint8List buildOrderReceiptBytes({
    required Order order,
    required String businessName,
    required String businessAddress,
    required String businessPhone,
    required String footerNote,
    required int receiptWidth,
    String speedPreset = speedFast,
    String printerName = '',
    bool autoCut = true,
    String pickupDateStr = '',
    List<Map<String, dynamic>> usageRows = const [],
    String customerKuponStr = '',
  }) {
    final normSpeed = normalizeSpeedPreset(speedPreset);
    final isDotMatrix = isDotMatrixPrinter(printerName, receiptWidth);
    final useFontB = usesFontB(
      receiptWidth: receiptWidth,
      speedPreset: normSpeed,
      isDotMatrix: isDotMatrix,
    );
    final cols = columnsFor(
      receiptWidth: receiptWidth,
      speedPreset: normSpeed,
      isDotMatrix: isDotMatrix,
    );
    final bool boldBody = normSpeed == speedNormal;
    final bool boldKeyLines = normSpeed != speedTurbo || !isDotMatrix;

    final List<int> bytes = [];
    _writeInitAndSpeed(
      bytes,
      receiptWidth: receiptWidth,
      speedPreset: normSpeed,
      isDotMatrix: isDotMatrix,
    );

    final dashLine = '-' * cols;
    final eqLine = '=' * cols;

    // 1. Header Toko
    _setAlign(bytes, 1);
    _setMode(
      bytes,
      useFontB: useFontB,
      bold: boldKeyLines,
      doubleHeight: true,
      doubleWidth: false,
    );
    for (final line in wrapText(businessName.toUpperCase(), cols)) {
      _writeLine(bytes, line);
    }
    _setMode(bytes, useFontB: useFontB);
    if (businessAddress.trim().isNotEmpty) {
      for (final line in wrapText(businessAddress, cols)) {
        _writeLine(bytes, line);
      }
    }
    if (businessPhone.trim().isNotEmpty) {
      _writeLine(bytes, 'Tel: ${businessPhone.trim()}');
    }

    _setAlign(bytes, 0);
    _writeLine(bytes, eqLine);

    // 2. Info Nota & Pelanggan
    final dateStr = DateFormat('dd/MM/yy HH:mm').format(order.orderDate);
    if (boldBody) _setBold(bytes, true);
    for (final line in formatLeftRight('Nota: #${order.id}', dateStr, cols)) {
      _writeLine(bytes, line);
    }
    for (final line in wrapText('Pelanggan: ${order.customerName}', cols)) {
      _writeLine(bytes, line);
    }
    if (boldBody) _setBold(bytes, false);

    if (pickupDateStr.trim().isNotEmpty) {
      for (final line in wrapText('Estimasi: $pickupDateStr', cols)) {
        _writeLine(bytes, line);
      }
    }

    if (usageRows.isNotEmpty) {
      if (usageRows.length == 1) {
        final mName = (usageRows.first['machine_name'] ?? '').toString();
        String timeStr = '';
        try {
          final dt = DateTime.parse(usageRows.first['started_at'] as String).toLocal();
          timeStr = ' (${DateFormat('HH:mm').format(dt)})';
        } catch (_) {}
        for (final line in formatLeftRight('Mesin:', '$mName$timeStr', cols)) {
          _writeLine(bytes, line);
        }
      } else {
        _writeLine(bytes, 'Alokasi Mesin (${usageRows.length} Siklus):');
        for (final u in usageRows) {
          final mName = (u['machine_name'] ?? '').toString();
          String timeStr = '';
          try {
            final dt = DateTime.parse(u['started_at'] as String).toLocal();
            timeStr = ' - ${DateFormat('HH:mm').format(dt)}';
          } catch (_) {}
          for (final line in wrapText(' - $mName$timeStr', cols)) {
            _writeLine(bytes, line);
          }
        }
      }
    }

    _writeLine(bytes, dashLine);

    // 3. Daftar Item
    final bool isLegacyPreMultipliedGosok = Order.isPreMultipliedGosokOrder(order);
    for (final item in order.items) {
      final int lineSubtotal = isLegacyPreMultipliedGosok ? item.price : (item.price * item.quantity);
      final int displayQty = isLegacyPreMultipliedGosok ? 1 : item.quantity;
      final priceFormatted = formatRp(item.price);
      final subtotal = formatRp(lineSubtotal);
      if (boldBody) _setBold(bytes, true);
      for (final line in formatLeftRight(item.itemName, subtotal, cols)) {
        _writeLine(bytes, line);
      }
      if (boldBody) _setBold(bytes, false);
      if (!isLegacyPreMultipliedGosok) {
        _writeLine(bytes, '  $displayQty x $priceFormatted');
      } else {
        _writeLine(bytes, '  ${item.quantity} kg');
      }
      final cleanedNote = TubNoteHelper.cleanCustomerNote(item.note);
      if (cleanedNote.isNotEmpty) {
        for (final line in wrapText('  Catatan: $cleanedNote', cols)) {
          _writeLine(bytes, line);
        }
      }
    }

    _writeLine(bytes, dashLine);

    // 4. Ringkasan Pembayaran (Total, Metode, Uang Bayar, Uang Kembalian, Status)
    final paymentSummary = ReceiptPaymentHelper.fromOrder(order);
    final bool isLunas = paymentSummary.isLunas;
    final int sisaTagihan = paymentSummary.sisaTagihan;

    if (boldKeyLines) _setBold(bytes, true);
    for (final line in formatLeftRight('TOTAL TAGIHAN', formatRp(order.totalAmount), cols)) {
      _writeLine(bytes, line);
    }
    if (boldKeyLines) _setBold(bytes, false);

    if (order.paymentMethod.trim().isNotEmpty) {
      for (final line in formatLeftRight(
        'Metode Bayar',
        order.paymentMethod.trim().toUpperCase(),
        cols,
      )) {
        _writeLine(bytes, line);
      }
    }
    for (final line in formatLeftRight(
      ReceiptPaymentHelper.labelUangBayar,
      formatRp(paymentSummary.uangBayar),
      cols,
    )) {
      _writeLine(bytes, line);
    }
    for (final line in formatLeftRight(
      ReceiptPaymentHelper.labelUangKembalian,
      formatRp(paymentSummary.uangKembalian),
      cols,
    )) {
      _writeLine(bytes, line);
    }

    if (boldKeyLines) _setBold(bytes, true);
    if (isLunas) {
      for (final line in formatLeftRight('Status', 'LUNAS', cols)) {
        _writeLine(bytes, line);
      }
    } else if (order.paidAmount > 0) {
      for (final line in formatLeftRight('SISA TAGIHAN', formatRp(sisaTagihan), cols)) {
        _writeLine(bytes, line);
      }
    } else {
      for (final line in formatLeftRight('Status', 'BELUM BAYAR', cols)) {
        _writeLine(bytes, line);
      }
    }
    if (boldKeyLines) _setBold(bytes, false);

    _writeLine(bytes, dashLine);

    if (customerKuponStr.trim().isNotEmpty) {
      for (final line in formatLeftRight('Kupon Cuci', customerKuponStr.trim(), cols)) {
        _writeLine(bytes, line);
      }
      _writeLine(bytes, dashLine);
    }

    // 5. Footer
    _setAlign(bytes, 1);
    for (final line in wrapText(footerNote, cols)) {
      _writeLine(bytes, line);
    }

    _finishAndCut(
      bytes,
      isDotMatrix: isDotMatrix,
      autoCut: autoCut,
      speedPreset: normSpeed,
    );

    return Uint8List.fromList(bytes);
  }

  /// Builds fast ESC/POS RAW bytes for a Laundry Machine Label.
  static Uint8List buildMachineLabelBytes({
    required String machineName,
    required String customerName,
    required String serviceType,
    required DateTime date,
    String? note,
    required int receiptWidth,
    String speedPreset = speedFast,
    String printerName = '',
    bool autoCut = true,
  }) {
    final normSpeed = normalizeSpeedPreset(speedPreset);
    final isDotMatrix = isDotMatrixPrinter(printerName, receiptWidth);
    final useFontB = usesFontB(
      receiptWidth: receiptWidth,
      speedPreset: normSpeed,
      isDotMatrix: isDotMatrix,
    );
    final cols = columnsFor(
      receiptWidth: receiptWidth,
      speedPreset: normSpeed,
      isDotMatrix: isDotMatrix,
    );
    final dateStr = DateFormat('dd MMM').format(date);

    final List<int> bytes = [];
    _writeInitAndSpeed(
      bytes,
      receiptWidth: receiptWidth,
      speedPreset: normSpeed,
      isDotMatrix: isDotMatrix,
    );

    final eqLine = '=' * cols;
    final subDash = '-' * (cols >= 40 ? 20 : 16);

    _setAlign(bytes, 1);
    _writeLine(bytes, eqLine);

    // Top row: Machine Name left + Date right (saves vertical travel!)
    _setAlign(bytes, 0);
    if (normSpeed != speedTurbo || !isDotMatrix) _setBold(bytes, true);
    for (final line in formatLeftRight(machineName, dateStr, cols)) {
      _writeLine(bytes, line);
    }
    _setBold(bytes, false);

    // Center: Customer Name LARGE (ESC ! double height + double width — universal on TM-U220 & thermal!)
    _setAlign(bytes, 1);
    final int doubleWidthCols = (cols ~/ 2).clamp(12, cols);
    _setMode(
      bytes,
      useFontB: useFontB,
      bold: normSpeed != speedTurbo || !isDotMatrix,
      doubleHeight: true,
      doubleWidth: true,
    );
    for (final line in wrapText(customerName.toUpperCase(), doubleWidthCols)) {
      _writeLine(bytes, line);
    }
    _setMode(bytes, useFontB: useFontB);
    _writeLine(bytes, subDash);

    // Center: Service Type
    if (normSpeed != speedTurbo || !isDotMatrix) _setBold(bytes, true);
    for (final line in wrapText(serviceType, cols)) {
      _writeLine(bytes, line);
    }
    _setBold(bytes, false);

    if (note != null && note.trim().isNotEmpty) {
      for (final line in wrapText('Catatan: ${note.trim()}', cols)) {
        _writeLine(bytes, line);
      }
    }

    _writeLine(bytes, eqLine);

    _finishAndCut(
      bytes,
      isDotMatrix: isDotMatrix,
      autoCut: autoCut,
      speedPreset: normSpeed,
    );

    return Uint8List.fromList(bytes);
  }

  /// Builds fast ESC/POS RAW bytes for a Printer Test Page.
  static Uint8List buildTestPageBytes({
    required String businessName,
    required String businessAddress,
    required String businessPhone,
    required String printerName,
    required int receiptWidth,
    required String speedPreset,
    required String connectionLabel,
    bool autoCut = true,
    DateTime? now,
  }) {
    final normSpeed = normalizeSpeedPreset(speedPreset);
    final isDotMatrix = isDotMatrixPrinter(printerName, receiptWidth);
    final useFontB = usesFontB(
      receiptWidth: receiptWidth,
      speedPreset: normSpeed,
      isDotMatrix: isDotMatrix,
    );
    final cols = columnsFor(
      receiptWidth: receiptWidth,
      speedPreset: normSpeed,
      isDotMatrix: isDotMatrix,
    );
    final eqLine = '=' * cols;
    final dashLine = '-' * cols;
    final ts = DateFormat('dd/MM/yyyy HH:mm:ss').format(now ?? DateTime.now());

    final List<int> bytes = [];
    _writeInitAndSpeed(
      bytes,
      receiptWidth: receiptWidth,
      speedPreset: normSpeed,
      isDotMatrix: isDotMatrix,
    );

    _setAlign(bytes, 1);
    _setMode(
      bytes,
      useFontB: useFontB,
      bold: normSpeed != speedTurbo || !isDotMatrix,
      doubleHeight: true,
    );
    for (final line in wrapText(businessName.toUpperCase(), cols)) {
      _writeLine(bytes, line);
    }
    _setMode(bytes, useFontB: useFontB);
    if (businessAddress.trim().isNotEmpty) {
      for (final line in wrapText(businessAddress, cols)) {
        _writeLine(bytes, line);
      }
    }
    if (businessPhone.trim().isNotEmpty) {
      _writeLine(bytes, 'Tel: ${businessPhone.trim()}');
    }

    _setAlign(bytes, 0);
    _writeLine(bytes, eqLine);
    _setAlign(bytes, 1);
    if (normSpeed != speedTurbo || !isDotMatrix) _setBold(bytes, true);
    _writeLine(bytes, 'PENGUJIAN PRINTER CEPAT (RAW)');
    _setBold(bytes, false);
    _setAlign(bytes, 0);
    _writeLine(bytes, dashLine);

    for (final line in formatLeftRight('Koneksi', connectionLabel, cols)) {
      _writeLine(bytes, line);
    }
    for (final line in wrapText('Printer: $printerName', cols)) {
      _writeLine(bytes, line);
    }
    for (final line in formatLeftRight(
      'Kertas',
      '$receiptWidth mm ($cols kolom)',
      cols,
    )) {
      _writeLine(bytes, line);
    }
    for (final line in formatLeftRight(
      'Kecepatan',
      speedLabel(normSpeed),
      cols,
    )) {
      _writeLine(bytes, line);
    }
    for (final line in formatLeftRight(
      'Mode Head',
      useFontB ? 'Bidirectional Font B' : 'Bidirectional Font A',
      cols,
    )) {
      _writeLine(bytes, line);
    }
    for (final line in formatLeftRight('Waktu', ts, cols)) {
      _writeLine(bytes, line);
    }

    _writeLine(bytes, dashLine);
    _setAlign(bytes, 1);
    if (normSpeed != speedTurbo || !isDotMatrix) _setBold(bytes, true);
    _writeLine(bytes, 'STATUS: PRINTER SIAP & NGEBUT!');
    _setBold(bytes, false);

    _finishAndCut(
      bytes,
      isDotMatrix: isDotMatrix,
      autoCut: autoCut,
      speedPreset: normSpeed,
    );

    return Uint8List.fromList(bytes);
  }
}
