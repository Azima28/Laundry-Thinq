import 'dart:async';
import 'package:flutter/material.dart';
import 'dart:convert';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import '../../services/machine_status_service.dart';
import '../../utils/wa_receipt_helper.dart';

class WaSettingsScreen extends StatefulWidget {
  const WaSettingsScreen({Key? key}) : super(key: key);

  @override
  State<WaSettingsScreen> createState() => _WaSettingsScreenState();
}

class _WaSettingsScreenState extends State<WaSettingsScreen> {
  final MachineStatusService _statusService = MachineStatusService.instance;
  
  bool _isLoading = true;
  bool _connected = false;
  bool _isLoggingOut = false;
  String? _phone;
  String? _pushname;
  String? _qrCodeBase64;
  String? _qrMessage;
  String _waState = 'idle';
  String? _waError;
  bool _needsRelogin = false;
  Timer? _qrRefreshTimer;

  // Default Template Constants (Selalu terisi & bisa diedit / reset)
  static const String defaultCucianMasuk =
      'Halo Kak {name}, cucian Anda sudah masuk ke antrian/mesin cuci di {toko}.';
  static const String defaultCucianMulai =
      'Halo Kak {name}, cucianmu di {mesin} sudah mulai diproses ya. Estimasi selesai sekitar {estimasi} (± jam {jam_selesai}). Kami akan kirim pesan lagi kalau sudah selesai!';
  static const String defaultCucianSelesai =
      'Halo Kak {name}, cucianmu di {mesin} sudah selesai! Silakan diambil di {toko} ya. Terima kasih!';

  static const String defaultPelangganDiambil =
      'Halo Kak {name},\n\nLaundry Anda{nota} sudah rapi, bersih, dan wangi! Silakan diambil di outlet {toko} pada jam operasional kami ya Kak.\n\nTerima kasih!';
  static const String defaultPelangganSelesai =
      'Halo Kak {name},\n\nPemberitahuan dari {toko}:\nCucian Anda{nota} telah *SELESAI* dan siap untuk diambil / diantarkan.\n\nTerima kasih telah mencuci di {toko}!';
  static const String defaultPelangganProses =
      'Halo Kak {name},\n\nPesanan Laundry Anda{nota} saat ini sedang kami proses dengan cermat dan higienis. Kami akan mengabari kembali saat cucian selesai.\n\nSalam hangat, {toko}.';

  static const String defaultNotaHeader =
      'Halo Kak *{name}*, berikut adalah rincian pesanan cuci Kakak di {toko}:';
  static const String defaultNotaFooter =
      '*INFORMASI:* Kakak akan menerima pesan WhatsApp otomatis ketika proses pencucian dimulai dan setelah selesai/siap diambil.\n=========================\nTerima kasih telah mempercayakan pakaian Kakak kepada kami.';

  // Live WhatsApp Canvas Preview States
  bool _showCanvasPreview = true;
  String _previewMode = 'cucian_masuk'; // 'cucian_masuk', 'cucian_mulai', 'cucian_selesai', 'pelanggan_diambil', 'pelanggan_selesai', 'pelanggan_proses', 'nota_digital', 'welcome_poll'
  String _bizName = 'Smart Laundry';
  int? _simulatedPollSelectedIndex;

  void _onTemplateChanged() {
    if (mounted) setState(() {});
  }

  // Global & Sub-Feature Switches
  bool _waMasterEnabled = true;
  bool _waMachineNotificationsEnabled = true;

  // Machine auto-notification controllers
  final TextEditingController _cucianMasukController = TextEditingController();
  final TextEditingController _cucianMulaiController = TextEditingController();
  final TextEditingController _cucianSelesaiController = TextEditingController();

  // Customer manual message controllers (Data Pelanggan & Hubungi Kasir)
  final TextEditingController _pelangganDiambilController = TextEditingController();
  final TextEditingController _pelangganSelesaiController = TextEditingController();
  final TextEditingController _pelangganProsesController = TextEditingController();

  // Digital Receipt / Nota Message Controllers (Full Structural Customization)
  final TextEditingController _notaFullController = TextEditingController();
  final TextEditingController _notaHeaderController = TextEditingController();
  final TextEditingController _notaFooterController = TextEditingController();

  // Chatbot controllers
  bool _chatbotEnabled = true;
  final TextEditingController _chatbotWelcomeController = TextEditingController();
  int _chatbotWelcomeCooldown = 0;
  int _chatbotStaffCooldown = 30;
  List<dynamic> _chatbotMenu = [];
  final TextEditingController _testPhoneCtrl = TextEditingController();

  final Color primaryColor = const Color(0xFF4E80EE);
  final Color backgroundColor = const Color(0xFFF8FAFC);

  String _pollStatus = 'Belum dikirim';
  String _voteResult = 'Belum ada vote';

  @override
  void initState() {
    super.initState();
    _testPhoneCtrl.text = '6289522584477'; // default

    // POSISI SUDAH DIKETIK / PRE-POPULATED (bukan teks kosong ber-placeholder bg)
    _cucianMasukController.text = defaultCucianMasuk;
    _cucianMulaiController.text = defaultCucianMulai;
    _cucianSelesaiController.text = defaultCucianSelesai;
    _pelangganDiambilController.text = defaultPelangganDiambil;
    _pelangganSelesaiController.text = defaultPelangganSelesai;
    _pelangganProsesController.text = defaultPelangganProses;
    _notaFullController.text = WaReceiptHelper.defaultFullTemplate;
    _notaHeaderController.text = defaultNotaHeader;
    _notaFooterController.text = defaultNotaFooter;

    _cucianMasukController.addListener(_onTemplateChanged);
    _cucianMulaiController.addListener(_onTemplateChanged);
    _cucianSelesaiController.addListener(_onTemplateChanged);
    _pelangganDiambilController.addListener(_onTemplateChanged);
    _pelangganSelesaiController.addListener(_onTemplateChanged);
    _pelangganProsesController.addListener(_onTemplateChanged);
    _notaFullController.addListener(_onTemplateChanged);
    _notaHeaderController.addListener(_onTemplateChanged);
    _notaFooterController.addListener(_onTemplateChanged);
    _chatbotWelcomeController.addListener(_onTemplateChanged);

    _loadWaStatus();
    _loadTemplates();
    // Only poll WA QR/connection status while on this settings screen and waiting for scan
    _qrRefreshTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      if (!_connected) {
        _loadWaStatus();
      }
    });
  }

  Future<void> _sendTestPoll() async {
    final phone = _testPhoneCtrl.text.trim();
    if (phone.isEmpty) {
      if (mounted) {
        setState(() {
          _pollStatus = 'Error: Nomor tes kosong';
        });
      }
      return;
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('wa_test_phone', phone);
    } catch (_) {}

    if (mounted) {
      setState(() {
        _pollStatus = 'Mengirim...';
      });
    }
    try {
      final uri = Uri.parse('${_statusService.dashboardUrl}/api/wa/test-poll?phone=$phone');
      final resp = await http.get(uri).timeout(const Duration(seconds: 10));
      if (resp.statusCode == 200) {
        final data = json.decode(utf8.decode(resp.bodyBytes)) as Map<String, dynamic>;
        if (mounted) {
          setState(() {
            _pollStatus = data['message'] ?? 'Berhasil terkirim!';
          });
        }
      } else {
        if (mounted) {
          setState(() {
            _pollStatus = 'Gagal: HTTP ${resp.statusCode}';
          });
        }
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _pollStatus = 'Error: $e';
        });
      }
    }
  }

  Future<void> _checkVoteResult() async {
    try {
      final uri = Uri.parse('${_statusService.dashboardUrl}/api/wa/test-poll-result');
      final resp = await http.get(uri).timeout(const Duration(seconds: 5));
      if (resp.statusCode == 200) {
        final data = json.decode(utf8.decode(resp.bodyBytes)) as Map<String, dynamic>;
        final sender = data['sender'];
        final selected = data['selected'];
        if (sender != null && selected != null && mounted) {
          setState(() {
            _voteResult = 'Pengirim: $sender\nPilihan: $selected';
          });
        }
      }
    } catch (_) {}
  }

  @override
  void dispose() {
    _cucianMasukController.removeListener(_onTemplateChanged);
    _cucianMulaiController.removeListener(_onTemplateChanged);
    _cucianSelesaiController.removeListener(_onTemplateChanged);
    _pelangganDiambilController.removeListener(_onTemplateChanged);
    _pelangganSelesaiController.removeListener(_onTemplateChanged);
    _pelangganProsesController.removeListener(_onTemplateChanged);
    _notaFullController.removeListener(_onTemplateChanged);
    _notaHeaderController.removeListener(_onTemplateChanged);
    _notaFooterController.removeListener(_onTemplateChanged);
    _chatbotWelcomeController.removeListener(_onTemplateChanged);

    _qrRefreshTimer?.cancel();

    _cucianMasukController.dispose();
    _cucianMulaiController.dispose();
    _cucianSelesaiController.dispose();
    _pelangganDiambilController.dispose();
    _pelangganSelesaiController.dispose();
    _pelangganProsesController.dispose();
    _notaFullController.dispose();
    _notaHeaderController.dispose();
    _notaFooterController.dispose();
    _chatbotWelcomeController.dispose();
    _testPhoneCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadWaStatus() async {
    try {
      final status = await _statusService.getWaStatus();
      bool isNowConnected = status['connected'] == true;
      if (mounted) {
        setState(() {
          _connected = isNowConnected;
          _phone = status['phone'];
          _pushname = status['pushname'];
          _waState = (status['state'] ?? (isNowConnected ? 'ready' : 'idle')).toString();
          _waError = status['error']?.toString();
          _needsRelogin = status['needs_relogin'] == true;
          _isLoading = false;
        });
      }

      if (!_connected) {
        // Load QR Code if not connected
        final uri = Uri.parse('${_statusService.dashboardUrl}/api/wa/qr');
        final resp = await http.get(uri).timeout(const Duration(seconds: 4));
        if (resp.statusCode == 200 && mounted) {
          final data = json.decode(utf8.decode(resp.bodyBytes)) as Map<String, dynamic>;
          setState(() {
            final qrData = data['qr'] as String?;
            if (qrData != null && qrData.startsWith('data:image/png;base64,')) {
              _qrCodeBase64 = qrData.split(',')[1];
            } else {
              _qrCodeBase64 = null;
            }
            _qrMessage = data['message'];
            if (data['state'] != null) {
              _waState = data['state'].toString();
            }
            if (data['needs_relogin'] != null) {
              _needsRelogin = data['needs_relogin'] == true;
            }
            if (data['error'] != null) {
              _waError = data['error'].toString();
            }
          });
        }
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _isLoading = false;
          _connected = false;
        });
      }
    }
  }

  Future<void> _openWhatsAppWeb() async {
    if (mounted) {
      setState(() {
        _waState = 'initializing';
        _waError = null;
        _qrMessage = 'Membuka jendela QR WhatsApp Web...';
      });
    }
    final res = await _statusService.openWhatsAppWebGUI();
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(res['message'] ?? 'Membuka jendela WhatsApp Web...'),
          backgroundColor: res['success'] == true ? const Color(0xFF10B981) : Colors.red,
        ),
      );
      Future.delayed(const Duration(seconds: 2), () {
        if (mounted && !_connected) {
          _loadWaStatus();
        }
      });
    }
  }

  Future<void> _handleLogoutWa() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: Row(
          children: [
            Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: const Color(0xFFFEF2F2),
                borderRadius: BorderRadius.circular(10),
              ),
              child: const Icon(Icons.logout_rounded, color: Color(0xFFEF4444), size: 24),
            ),
            const SizedBox(width: 12),
            const Text(
              'Putuskan Akun WhatsApp?',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
            ),
          ],
        ),
        content: Text(
          _connected
              ? 'Apakah Anda yakin ingin mengeluarkan akun WhatsApp ini dari sistem? Sesi login lama akan dibersihkan dan Anda dapat memindai (scan) QR code nomor baru.'
              : 'Sistem akan membersihkan semua data sesi kadaluarsa di komputer dan mereset WhatsApp client agar siap scan QR code baru.',
          style: const TextStyle(fontSize: 13, color: Color(0xFF475569), height: 1.4),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Batal', style: TextStyle(color: Color(0xFF64748B), fontWeight: FontWeight.w600)),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFFEF4444),
              foregroundColor: Colors.white,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
            ),
            child: const Text('Ya, Putuskan & Bersihkan', style: TextStyle(fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    );

    if (confirmed != true || !mounted) return;

    setState(() => _isLoggingOut = true);
    try {
      final res = await _statusService.logoutWhatsApp();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(res['message'] ?? 'Sesi WhatsApp berhasil dibersihkan.'),
            backgroundColor: res['success'] == true ? const Color(0xFF10B981) : Colors.red,
          ),
        );
        setState(() {
          _connected = false;
          _phone = null;
          _pushname = null;
          _qrCodeBase64 = null;
          _qrMessage = 'Memuat QR Code baru...';
        });
        await _loadWaStatus();
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Error: $e'), backgroundColor: Colors.red),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _isLoggingOut = false);
      }
    }
  }

  Future<void> _loadTemplates() async {
    String getVal(String? val, String def) {
      if (val != null && val.trim().isNotEmpty) return val;
      return def;
    }

    try {
      final prefs = await SharedPreferences.getInstance();
      final bizName = prefs.getString('biz_name')?.trim() ?? 'Smart Laundry';

      // 1. Initial load from local SharedPreferences if already saved
      _cucianMasukController.text = getVal(prefs.getString('wa_cucian_masuk_template'), defaultCucianMasuk);
      _cucianMulaiController.text = getVal(prefs.getString('wa_cucian_mulai_template'), defaultCucianMulai);
      _cucianSelesaiController.text = getVal(prefs.getString('wa_cucian_selesai_template'), defaultCucianSelesai);
      _pelangganDiambilController.text = getVal(prefs.getString('wa_pelanggan_diambil_template'), defaultPelangganDiambil);
      _pelangganSelesaiController.text = getVal(prefs.getString('wa_pelanggan_selesai_template'), defaultPelangganSelesai);
      _pelangganProsesController.text = getVal(prefs.getString('wa_pelanggan_proses_template'), defaultPelangganProses);
      _notaFullController.text = getVal(prefs.getString('wa_nota_digital_full_template'), WaReceiptHelper.getActiveTemplate(prefs));
      _notaHeaderController.text = getVal(prefs.getString('wa_nota_digital_header_template'), defaultNotaHeader);
      _notaFooterController.text = getVal(prefs.getString('wa_nota_digital_footer_template'), defaultNotaFooter);

      // 2. Fetch latest server configuration from /api/config
      final uri = Uri.parse('${_statusService.dashboardUrl}/api/config');
      final resp = await http.get(uri).timeout(const Duration(seconds: 5));
      if (resp.statusCode == 200) {
        final data = json.decode(utf8.decode(resp.bodyBytes)) as Map<String, dynamic>;
        final templates = data['wa_templates'] as Map<String, dynamic>?;
        if (templates != null) {
          _cucianMasukController.text = getVal(templates['cucian_masuk'], _cucianMasukController.text);
          _cucianMulaiController.text = getVal(templates['cucian_mulai'], _cucianMulaiController.text);
          _cucianSelesaiController.text = getVal(templates['cucian_selesai'], _cucianSelesaiController.text);
          _pelangganDiambilController.text = getVal(templates['pelanggan_diambil'], _pelangganDiambilController.text);
          _pelangganSelesaiController.text = getVal(templates['pelanggan_selesai'], _pelangganSelesaiController.text);
          _pelangganProsesController.text = getVal(templates['pelanggan_proses'], _pelangganProsesController.text);
          _notaFullController.text = getVal(templates['nota_digital_full'], _notaFullController.text);
          _notaHeaderController.text = getVal(templates['nota_digital_header'], _notaHeaderController.text);
          _notaFooterController.text = getVal(templates['nota_digital_footer'], _notaFooterController.text);
        }
        if (mounted) {
          setState(() {
            _bizName = bizName;
            _testPhoneCtrl.text = prefs.getString('wa_test_phone') ?? '6289522584477';
            _waMasterEnabled = data['wa_master_enabled'] ?? true;
            _waMachineNotificationsEnabled = data['wa_machine_notifications_enabled'] ?? true;
            _chatbotEnabled = data['chatbot_enabled'] ?? true;
            _chatbotWelcomeController.text = data['chatbot_welcome_message'] ?? 'Halo! Selamat datang di $bizName. Ada yang bisa kami bantu?';
            _chatbotWelcomeCooldown = data['chatbot_welcome_cooldown'] ?? 0;
            _chatbotStaffCooldown = data['chatbot_staff_cooldown'] ?? 30;
            _chatbotMenu = List<dynamic>.from(data['chatbot_menu'] ?? []);
          });
        }
      }
    } catch (_) {}
  }

  Future<void> _saveTemplates() async {
    try {
      final uri = Uri.parse('${_statusService.dashboardUrl}/api/config');
      final resp = await http.post(
        uri,
        headers: {'Content-Type': 'application/json'},
        body: json.encode({
          'wa_master_enabled': _waMasterEnabled,
          'wa_machine_notifications_enabled': _waMachineNotificationsEnabled,
          'wa_templates': {
            'cucian_masuk': _cucianMasukController.text,
            'cucian_mulai': _cucianMulaiController.text,
            'cucian_selesai': _cucianSelesaiController.text,
            'pelanggan_diambil': _pelangganDiambilController.text,
            'pelanggan_selesai': _pelangganSelesaiController.text,
            'pelanggan_proses': _pelangganProsesController.text,
            'nota_digital_full': _notaFullController.text,
            'nota_digital_header': _notaHeaderController.text,
            'nota_digital_footer': _notaFooterController.text,
          },
          'chatbot_enabled': _chatbotEnabled,
          'chatbot_welcome_message': _chatbotWelcomeController.text,
          'chatbot_welcome_cooldown': _chatbotWelcomeCooldown,
          'chatbot_staff_cooldown': _chatbotStaffCooldown,
          'chatbot_menu': _chatbotMenu,
        }),
      ).timeout(const Duration(seconds: 5));

      if (resp.statusCode == 200) {
        // Save locally to SharedPrefs too
        final prefs = await SharedPreferences.getInstance();
        await prefs.setBool('wa_master_enabled', _waMasterEnabled);
        await prefs.setBool('wa_machine_notifications_enabled', _waMachineNotificationsEnabled);
        await prefs.setString('wa_cucian_masuk_template', _cucianMasukController.text);
        await prefs.setString('wa_cucian_mulai_template', _cucianMulaiController.text);
        await prefs.setString('wa_cucian_selesai_template', _cucianSelesaiController.text);
        await prefs.setString('wa_pelanggan_diambil_template', _pelangganDiambilController.text);
        await prefs.setString('wa_pelanggan_selesai_template', _pelangganSelesaiController.text);
        await prefs.setString('wa_pelanggan_proses_template', _pelangganProsesController.text);
        await prefs.setString('wa_nota_digital_full_template', _notaFullController.text);
        await prefs.setString('wa_nota_digital_header_template', _notaHeaderController.text);
        await prefs.setString('wa_nota_digital_footer_template', _notaFooterController.text);
        await prefs.setBool('wa_chatbot_enabled', _chatbotEnabled);
        await prefs.setString('wa_chatbot_welcome_message', _chatbotWelcomeController.text);
        await prefs.setInt('wa_chatbot_welcome_cooldown', _chatbotWelcomeCooldown);
        await prefs.setInt('wa_chatbot_staff_cooldown', _chatbotStaffCooldown);
        await prefs.setString('wa_chatbot_menu', json.encode(_chatbotMenu));

        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Semua template & pengaturan WhatsApp berhasil disimpan.'), backgroundColor: Colors.green),
          );
        }
      } else {
        throw Exception('Server returned status ${resp.statusCode}');
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Gagal menyimpan: $e'), backgroundColor: Colors.red),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: backgroundColor,
      appBar: AppBar(
        title: const Text('Pengaturan WhatsApp', style: TextStyle(fontWeight: FontWeight.bold, letterSpacing: 0.5)),
        backgroundColor: Colors.white,
        foregroundColor: const Color(0xFF0F172A),
        elevation: 0,
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(1),
          child: Container(color: const Color(0xFFE2E8F0), height: 1),
        ),
        leading: IconButton(
          icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 20),
          onPressed: () => Navigator.pop(context),
        ),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 16),
            child: Center(
              child: OutlinedButton.icon(
                onPressed: () => setState(() => _showCanvasPreview = !_showCanvasPreview),
                icon: Icon(
                  _showCanvasPreview ? Icons.smartphone_rounded : Icons.phone_android_outlined,
                  size: 16,
                  color: _showCanvasPreview ? const Color(0xFF10B981) : const Color(0xFF64748B),
                ),
                label: Text(
                  _showCanvasPreview ? 'Sembunyikan Kanvas' : 'Buka Kanvas Preview',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.bold,
                    color: _showCanvasPreview ? const Color(0xFF047857) : const Color(0xFF475569),
                  ),
                ),
                style: OutlinedButton.styleFrom(
                  side: BorderSide(
                    color: _showCanvasPreview ? const Color(0xFFA7F3D0) : const Color(0xFFCBD5E1),
                    width: 1.2,
                  ),
                  backgroundColor: _showCanvasPreview ? const Color(0xFFECFDF5) : Colors.white,
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                ),
              ),
            ),
          ),
        ],
      ),
      body: _isLoading
          ? const Center(child: CircularProgressIndicator())
          : Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // Left Panel: Connection Manager (QR scanner)
                Expanded(
                  flex: _showCanvasPreview ? 24 : 2,
                  child: _buildConnectionPanel(),
                ),

                // Middle Panel: WA Message Templates & Chatbot Editor
                Expanded(
                  flex: _showCanvasPreview ? 46 : 3,
                  child: _buildEditorPanel(),
                ),

                // Right Panel: Live WhatsApp Chat Canvas Preview
                if (_showCanvasPreview)
                  Expanded(
                    flex: 30,
                    child: _buildWaCanvasPreviewPanel(),
                  ),
              ],
            ),
    );
  }

  Widget _buildConnectionPanel() {
    return Container(
      padding: const EdgeInsets.all(32),
      decoration: const BoxDecoration(
        color: Colors.white,
        border: Border(right: BorderSide(color: Color(0xFFE2E8F0))),
      ),
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
                        const Row(
                          children: [
                            Icon(Icons.qr_code_scanner_rounded, size: 24, color: Color(0xFF0F172A)),
                            SizedBox(width: 12),
                            Text(
                              'Koneksi WhatsApp',
                              style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: Color(0xFF0F172A)),
                            ),
                          ],
                        ),
                        const SizedBox(height: 24),
                        
                        // Status Card
                        Container(
                          padding: const EdgeInsets.all(20),
                          decoration: BoxDecoration(
                            color: _connected ? const Color(0xFFECFDF5) : const Color(0xFFFEF2F2),
                            borderRadius: BorderRadius.circular(16),
                            border: Border.all(color: _connected ? const Color(0xFFA7F3D0) : const Color(0xFFFCA5A5)),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Icon(
                                    _connected ? Icons.check_circle_rounded : Icons.cancel_rounded,
                                    color: _connected ? const Color(0xFF10B981) : const Color(0xFFEF4444),
                                    size: 28,
                                  ),
                                  const SizedBox(width: 14),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          _connected ? 'Terhubung' : 'Terputus',
                                          style: TextStyle(
                                            fontWeight: FontWeight.bold,
                                            fontSize: 15,
                                            color: _connected ? const Color(0xFF065F46) : const Color(0xFF991B1B),
                                          ),
                                        ),
                                        const SizedBox(height: 4),
                                        Text(
                                          _connected
                                              ? 'HP: $_phone (${_pushname ?? 'Kasir'})'
                                              : 'WhatsApp belum tersambung ke komputer.',
                                          style: TextStyle(
                                            fontSize: 12,
                                            color: _connected ? const Color(0xFF047857) : const Color(0xFFB91C1C),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 14),
                              Row(
                                children: [
                                  Expanded(
                                    child: ElevatedButton.icon(
                                      onPressed: _openWhatsAppWeb,
                                      icon: const Icon(Icons.open_in_new_rounded, color: Colors.white, size: 15),
                                      label: const Text('Buka WhatsApp Web', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 12)),
                                      style: ElevatedButton.styleFrom(
                                        backgroundColor: const Color(0xFF10B981),
                                        minimumSize: const Size.fromHeight(38),
                                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                                        elevation: 0,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: OutlinedButton.icon(
                                      onPressed: _isLoggingOut ? null : _handleLogoutWa,
                                      icon: _isLoggingOut
                                          ? const SizedBox(width: 13, height: 13, child: CircularProgressIndicator(strokeWidth: 2, color: Color(0xFFEF4444)))
                                          : const Icon(Icons.logout_rounded, color: Color(0xFFEF4444), size: 15),
                                      label: Text(
                                        _isLoggingOut
                                            ? 'Memproses...'
                                            : (_connected ? 'Putuskan (Logout)' : 'Bersihkan Sesi'),
                                        style: const TextStyle(color: Color(0xFFEF4444), fontWeight: FontWeight.bold, fontSize: 12),
                                      ),
                                      style: OutlinedButton.styleFrom(
                                        side: const BorderSide(color: Color(0xFFFCA5A5)),
                                        backgroundColor: Colors.white,
                                        minimumSize: const Size.fromHeight(38),
                                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 32),

                        // QR Code display section
                        if (!_connected) ...[
                          const Text(
                            'Pindai QR Code',
                            style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: Color(0xFF475569)),
                          ),
                          const SizedBox(height: 8),
                          Text(
                            _qrMessage ?? 'Menunggu QR Code dari server...',
                            style: const TextStyle(fontSize: 12, color: Color(0xFF64748B)),
                          ),
                          const SizedBox(height: 24),
                          Expanded(
                            child: Center(
                              child: _qrCodeBase64 != null
                                  ? Container(
                                      padding: const EdgeInsets.all(16),
                                      decoration: BoxDecoration(
                                        color: Colors.white,
                                        borderRadius: BorderRadius.circular(16),
                                        boxShadow: [
                                          BoxShadow(
                                            color: Colors.black.withOpacity(0.02),
                                            blurRadius: 20,
                                            offset: const Offset(0, 8),
                                          )
                                        ],
                                        border: Border.all(color: const Color(0xFFE2E8F0)),
                                      ),
                                      child: Image.memory(
                                        base64Decode(_qrCodeBase64!),
                                        width: 240,
                                        height: 240,
                                      ),
                                    )
                                  : (_waState == 'initializing'
                                      ? const Column(
                                          mainAxisAlignment: MainAxisAlignment.center,
                                          children: [
                                            CircularProgressIndicator(),
                                            SizedBox(height: 16),
                                            Text('Menyiapkan QR code WhatsApp Web...', style: TextStyle(fontSize: 12, color: Colors.grey)),
                                          ],
                                        )
                                      : Column(
                                          mainAxisAlignment: MainAxisAlignment.center,
                                          children: [
                                            Icon(
                                              _waState == 'error' ? Icons.error_outline_rounded : Icons.qr_code_2_rounded,
                                              size: 48,
                                              color: _waState == 'error' ? const Color(0xFFEF4444) : const Color(0xFF64748B),
                                            ),
                                            const SizedBox(height: 12),
                                            Text(
                                              _waState == 'error'
                                                  ? 'Gagal memuat sesi WhatsApp lama'
                                                  : (_needsRelogin ? 'Sesi WhatsApp perlu login ulang' : 'QR belum dibuka'),
                                              textAlign: TextAlign.center,
                                              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.bold, color: Color(0xFF334155)),
                                            ),
                                            if (_waError != null && _waError!.trim().isNotEmpty) ...[
                                              const SizedBox(height: 6),
                                              Text(
                                                _waError!,
                                                textAlign: TextAlign.center,
                                                style: const TextStyle(fontSize: 11, color: Color(0xFF991B1B)),
                                              ),
                                            ],
                                            const SizedBox(height: 14),
                                            ElevatedButton.icon(
                                              onPressed: _openWhatsAppWeb,
                                              icon: const Icon(Icons.qr_code_scanner_rounded, size: 16, color: Colors.white),
                                              label: const Text('Buka QR & Login', style: TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.bold)),
                                              style: ElevatedButton.styleFrom(
                                                backgroundColor: const Color(0xFF10B981),
                                                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                                                elevation: 0,
                                              ),
                                            ),
                                          ],
                                        )),
                            ),
                          ),
                        ] else ...[
                          Expanded(
                            child: SingleChildScrollView(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  const SizedBox(height: 16),
                                  const Center(
                                    child: Column(
                                      children: [
                                        Icon(Icons.celebration_rounded, size: 48, color: Color(0xFF10B981)),
                                        SizedBox(height: 12),
                                        Text(
                                          'Sistem WhatsApp Siap!',
                                          style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: Color(0xFF0F172A)),
                                        ),
                                      ],
                                    ),
                                  ),
                                  const SizedBox(height: 32),
                                  Container(
                                    padding: const EdgeInsets.all(20),
                                    decoration: BoxDecoration(
                                      color: const Color(0xFFF1F5F9),
                                      borderRadius: BorderRadius.circular(16),
                                      border: Border.all(color: const Color(0xFFCBD5E1)),
                                    ),
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.stretch,
                                      children: [
                                        const Row(
                                          children: [
                                            Icon(Icons.bar_chart_rounded, size: 20, color: Color(0xFF334155)),
                                            SizedBox(width: 8),
                                            Text(
                                              'UJI COBA WA POLL',
                                              style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold, color: Color(0xFF334155), letterSpacing: 0.5),
                                            ),
                                          ],
                                        ),
                                        const SizedBox(height: 16),
                                        const Text(
                                          'Nomor HP Uji Coba:',
                                          style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12, color: Color(0xFF475569)),
                                        ),
                                        const SizedBox(height: 6),
                                        TextField(
                                          controller: _testPhoneCtrl,
                                          style: const TextStyle(fontSize: 13, fontWeight: FontWeight.bold),
                                          decoration: InputDecoration(
                                            hintText: 'Contoh: 6289522584477',
                                            filled: true,
                                            fillColor: Colors.white,
                                            contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                                            border: OutlineInputBorder(
                                              borderRadius: BorderRadius.circular(8),
                                              borderSide: const BorderSide(color: Color(0xFFCBD5E1)),
                                            ),
                                            enabledBorder: OutlineInputBorder(
                                              borderRadius: BorderRadius.circular(8),
                                              borderSide: const BorderSide(color: Color(0xFFCBD5E1)),
                                            ),
                                          ),
                                        ),
                                        const SizedBox(height: 12),
                                        Text(
                                          'Status Kirim: $_pollStatus',
                                          style: const TextStyle(fontSize: 12, color: Color(0xFF475569), fontWeight: FontWeight.w600),
                                        ),
                                        const SizedBox(height: 12),
                                        ElevatedButton.icon(
                                          onPressed: _sendTestPoll,
                                          icon: const Icon(Icons.send_rounded, size: 14, color: Colors.white),
                                          label: const Text('Kirim Uji Coba Poll', style: TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.bold)),
                                          style: ElevatedButton.styleFrom(
                                            backgroundColor: const Color(0xFF3B82F6),
                                            foregroundColor: Colors.white,
                                            padding: const EdgeInsets.symmetric(vertical: 12),
                                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                                          ),
                                        ),
                                        const SizedBox(height: 20),
                                        const Divider(color: Color(0xFFCBD5E1)),
                                        const SizedBox(height: 12),
                                        const Text(
                                          'HASIL VOTE TERBARU (Real-time):',
                                          style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: Color(0xFF64748B)),
                                        ),
                                        const SizedBox(height: 8),
                                        Container(
                                          padding: const EdgeInsets.all(12),
                                          decoration: BoxDecoration(
                                            color: Colors.white,
                                            borderRadius: BorderRadius.circular(8),
                                            border: Border.all(color: const Color(0xFFE2E8F0)),
                                          ),
                                          child: Text(
                                            _voteResult,
                                            style: const TextStyle(
                                              fontSize: 12,
                                              color: Color(0xFF0F172A),
                                              fontFamily: 'monospace',
                                              fontWeight: FontWeight.bold,
                                              height: 1.4,
                                            ),
                                          ),
                                        ),
                                        const SizedBox(height: 12),
                                        TextButton.icon(
                                          onPressed: _checkVoteResult,
                                          icon: const Icon(Icons.refresh_rounded, size: 14, color: Color(0xFF475569)),
                                          label: const Text('Refresh Vote', style: TextStyle(color: Color(0xFF475569), fontSize: 11, fontWeight: FontWeight.bold)),
                                          style: TextButton.styleFrom(
                                            padding: EdgeInsets.zero,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
    );
  }

  Widget _buildEditorPanel() {
    return DefaultTabController(
      length: 3,
      child: Container(
        color: backgroundColor,
        child: Padding(
          padding: const EdgeInsets.all(28),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Master Switch Banner
              Container(
                margin: const EdgeInsets.only(bottom: 16),
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                decoration: BoxDecoration(
                  color: _waMasterEnabled ? const Color(0xFFECFDF5) : const Color(0xFFFEF2F2),
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: _waMasterEnabled ? const Color(0xFFA7F3D0) : const Color(0xFFFECACA)),
                ),
                child: Row(
                  children: [
                    Icon(
                      _waMasterEnabled ? Icons.chat_rounded : Icons.block_rounded,
                      color: _waMasterEnabled ? const Color(0xFF059669) : const Color(0xFFDC2626),
                      size: 26,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Master Switch: Semua Fitur WhatsApp',
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 13.5,
                              color: _waMasterEnabled ? const Color(0xFF065F46) : const Color(0xFF991B1B),
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            _waMasterEnabled
                                ? 'Fitur WhatsApp aktif (notifikasi mesin, pesan pelanggan & chatbot beroperasi).'
                                : 'Seluruh fitur WhatsApp dinonaktifkan total (tidak ada pesan keluar & bot mati).',
                            style: TextStyle(
                              fontSize: 11.5,
                              color: _waMasterEnabled ? const Color(0xFF047857) : const Color(0xFFB91C1C),
                            ),
                          ),
                        ],
                      ),
                    ),
                    Switch(
                      value: _waMasterEnabled,
                      activeColor: const Color(0xFF10B981),
                      onChanged: (val) {
                        setState(() {
                          _waMasterEnabled = val;
                        });
                      },
                    ),
                  ],
                ),
              ),
              Container(
                decoration: const BoxDecoration(
                  border: Border(bottom: BorderSide(color: Color(0xFFE2E8F0))),
                ),
                child: const TabBar(
                  labelColor: Color(0xFF4E80EE),
                  unselectedLabelColor: Color(0xFF64748B),
                  indicatorColor: Color(0xFF4E80EE),
                  indicatorWeight: 3,
                  labelStyle: TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
                  tabs: [
                    Tab(
                      icon: Icon(Icons.precision_manufacturing_rounded, size: 18),
                      text: 'Notifikasi Mesin',
                    ),
                    Tab(
                      icon: Icon(Icons.people_alt_rounded, size: 18),
                      text: 'Data Pelanggan & Struk',
                    ),
                    Tab(
                      icon: Icon(Icons.smart_toy_rounded, size: 18),
                      text: 'Chatbot Auto-Reply',
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 20),
              Expanded(
                child: TabBarView(
                  children: [
                    // TAB 1: Notifikasi Otomatis Mesin
                    SingleChildScrollView(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Container(
                            margin: const EdgeInsets.only(bottom: 20),
                            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                            decoration: BoxDecoration(
                              color: _waMachineNotificationsEnabled ? const Color(0xFFF8FAFC) : const Color(0xFFFFFBEB),
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(
                                color: _waMachineNotificationsEnabled ? const Color(0xFFE2E8F0) : const Color(0xFFFDE68A),
                              ),
                            ),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        'Aktifkan Notifikasi Mesin Otomatis',
                                        style: TextStyle(
                                          fontWeight: FontWeight.bold,
                                          fontSize: 13.5,
                                          color: _waMachineNotificationsEnabled ? const Color(0xFF0F172A) : const Color(0xFF92400E),
                                        ),
                                      ),
                                      const SizedBox(height: 2),
                                      Text(
                                        _waMachineNotificationsEnabled
                                            ? 'Kirim pesan otomatis saat cucian masuk, mulai berputar, atau selesai.'
                                            : 'Notifikasi mesin dinonaktifkan (pesan otomatis mesin tidak akan dikirim).',
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          color: _waMachineNotificationsEnabled ? const Color(0xFF64748B) : const Color(0xFFB45309),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                Switch(
                                  value: _waMachineNotificationsEnabled,
                                  onChanged: _waMasterEnabled
                                      ? (val) {
                                          setState(() {
                                            _waMachineNotificationsEnabled = val;
                                          });
                                        }
                                      : null,
                                  activeColor: primaryColor,
                                ),
                              ],
                            ),
                          ),
                          if (_waMachineNotificationsEnabled) ...[
                            const Text(
                              'Template Pesan Otomatis Mesin',
                              style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: Color(0xFF0F172A)),
                            ),
                            const SizedBox(height: 6),
                            const Text(
                              'Teks sudah otomatis terisi dan siap diedit langsung di bawah. Klik tombol tag untuk menyisipkan variabel dinamis.',
                              style: TextStyle(fontSize: 12.5, color: Color(0xFF64748B), height: 1.45),
                            ),
                            const SizedBox(height: 20),
                            _templateField(
                              label: '1. Pesan Saat Cucian Masuk (Sebelum Mulai Antrian)',
                              controller: _cucianMasukController,
                              defaultVal: defaultCucianMasuk,
                              previewMode: 'cucian_masuk',
                              subtitle: 'Dikirim saat pesanan/antrian cucian pertama kali didaftarkan ke mesin.',
                              tags: const ['{name}', '{mesin}', '{toko}', '{nota}'],
                            ),
                            _templateField(
                              label: '2. Pesan Saat Cucian Mulai Berputar (Running)',
                              controller: _cucianMulaiController,
                              defaultVal: defaultCucianMulai,
                              previewMode: 'cucian_mulai',
                              subtitle: 'Dikirim saat mesin mulai berjalan dengan estimasi waktu & jam selesai.',
                              tags: const ['{name}', '{mesin}', '{estimasi}', '{jam_selesai}', '{toko}'],
                            ),
                            _templateField(
                              label: '3. Pesan Saat Cucian Selesai Diproses',
                              controller: _cucianSelesaiController,
                              defaultVal: defaultCucianSelesai,
                              previewMode: 'cucian_selesai',
                              subtitle: 'Dikirim otomatis saat mesin selesai atau waktu tinggal <= 3 menit.',
                              tags: const ['{name}', '{mesin}', '{toko}', '{nota}'],
                            ),
                          ],
                        ],
                      ),
                    ),

                    // TAB 2: Data Pelanggan & Struk Nota Digital
                    SingleChildScrollView(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          // Seksi 1: Data Pelanggan Manual Preset
                          Container(
                            padding: const EdgeInsets.all(16),
                            margin: const EdgeInsets.only(bottom: 20),
                            decoration: BoxDecoration(
                              color: const Color(0xFFF8FAFC),
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(color: const Color(0xFFE2E8F0)),
                            ),
                            child: const Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Icon(Icons.mark_chat_unread_rounded, size: 20, color: Color(0xFF10B981)),
                                    SizedBox(width: 8),
                                    Text(
                                      'Preset Pesan Menu Data Pelanggan',
                                      style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.bold, color: Color(0xFF0F172A)),
                                    ),
                                  ],
                                ),
                                SizedBox(height: 4),
                                Text(
                                  'Pesan di bawah otomatis digunakan sebagai pilihan preset tombol di dialog "Kirim WA" pada Data Pelanggan & Hubungi Pelanggan.',
                                  style: TextStyle(fontSize: 12, color: Color(0xFF64748B), height: 1.4),
                                ),
                              ],
                            ),
                          ),
                          _templateField(
                            label: '1. Preset Template "Siap Diambil"',
                            controller: _pelangganDiambilController,
                            defaultVal: defaultPelangganDiambil,
                            previewMode: 'pelanggan_diambil',
                            subtitle: 'Preset untuk memberi tahu bahwa pakaian sudah rapi, wangi, dan siap diambil.',
                            tags: const ['{name}', '{nota}', '{toko}'],
                          ),
                          _templateField(
                            label: '2. Preset Template "Cucian Selesai"',
                            controller: _pelangganSelesaiController,
                            defaultVal: defaultPelangganSelesai,
                            previewMode: 'pelanggan_selesai',
                            subtitle: 'Preset pemberitahuan resmi bahwa pakaian telah selesai dicuci.',
                            tags: const ['{name}', '{nota}', '{toko}'],
                          ),
                          _templateField(
                            label: '3. Preset Template "Dalam Proses"',
                            controller: _pelangganProsesController,
                            defaultVal: defaultPelangganProses,
                            previewMode: 'pelanggan_proses',
                            subtitle: 'Preset ramah untuk mengabarkan bahwa pakaian sedang diproses higienis.',
                            tags: const ['{name}', '{nota}', '{toko}'],
                          ),
                          const SizedBox(height: 8),

                          // Seksi 2: Struk & Nota Digital WA (Full Structure Customization)
                          Container(
                            padding: const EdgeInsets.all(16),
                            margin: const EdgeInsets.only(bottom: 20, top: 8),
                            decoration: BoxDecoration(
                              color: const Color(0xFFF8FAFC),
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(color: const Color(0xFFE2E8F0)),
                            ),
                            child: const Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Icon(Icons.receipt_long_rounded, size: 20, color: Color(0xFF4E80EE)),
                                    SizedBox(width: 8),
                                    Text(
                                      'Format Struktur Nota Digital WhatsApp (Full Custom)',
                                      style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.bold, color: Color(0xFF0F172A)),
                                    ),
                                  ],
                                ),
                                SizedBox(height: 4),
                                Text(
                                  'Atur keseluruhan susunan nota sesuka Anda: garis pembatas (= atau -), emoji, urutan, atau hapus garis jika tidak diperlukan. Klik tag untuk menyisipkan variabel dinamis.',
                                  style: TextStyle(fontSize: 12, color: Color(0xFF64748B), height: 1.4),
                                ),
                              ],
                            ),
                          ),
                          _templateField(
                            label: '4. Format Keseluruhan Nota / Struk WA',
                            controller: _notaFullController,
                            defaultVal: WaReceiptHelper.defaultFullTemplate,
                            previewMode: 'nota_digital',
                            maxLines: 15,
                            subtitle: 'Ubah teks, tata letak, emoji, atau garis pembatas sesuai keinginan. Tag seperti {detail_layanan} dan {total_tagihan} akan otomatis terisi data transaksi asli.',
                            tags: const [
                              '{toko}',
                              '{name}',
                              '{nota}',
                              '{tanggal}',
                              '{detail_layanan}',
                              '{total_tagihan}',
                              '{uang_bayar}',
                              '{uang_kembalian}',
                              '{status_bayar}',
                              '{kupon_cuci}',
                            ],
                          ),
                          const SizedBox(height: 12),
                        ],
                      ),
                    ),

                    // TAB 3: Chatbot Auto-Reply
                    SingleChildScrollView(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Container(
                            margin: const EdgeInsets.only(bottom: 20),
                            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                            decoration: BoxDecoration(
                              color: _chatbotEnabled ? const Color(0xFFF8FAFC) : const Color(0xFFFFFBEB),
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(
                                color: _chatbotEnabled ? const Color(0xFFE2E8F0) : const Color(0xFFFDE68A),
                              ),
                            ),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        'Aktifkan Chatbot Auto-Reply',
                                        style: TextStyle(
                                          fontWeight: FontWeight.bold,
                                          fontSize: 13.5,
                                          color: _chatbotEnabled ? const Color(0xFF0F172A) : const Color(0xFF92400E),
                                        ),
                                      ),
                                      const SizedBox(height: 2),
                                      Text(
                                        _chatbotEnabled
                                            ? 'Bot otomatis membalas chat masuk pelanggan dengan polling menu.'
                                            : 'Chatbot dinonaktifkan (kasir dapat chat manual tanpa gangguan balasan bot).',
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          color: _chatbotEnabled ? const Color(0xFF64748B) : const Color(0xFFB45309),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                Switch(
                                  value: _chatbotEnabled,
                                  onChanged: _waMasterEnabled
                                      ? (val) {
                                          setState(() {
                                            _chatbotEnabled = val;
                                          });
                                        }
                                      : null,
                                  activeColor: primaryColor,
                                ),
                              ],
                            ),
                          ),
                          if (_chatbotEnabled) ...[
                            _templateField(
                              label: 'Pesan Sambutan (Judul Welcome Poll):',
                              controller: _chatbotWelcomeController,
                              defaultVal: 'Halo! Selamat datang di ${_bizName.isNotEmpty ? _bizName : 'Smart Laundry'}. Ada yang bisa kami bantu?',
                              previewMode: 'welcome_poll',
                              subtitle: 'Salam pembuka atau pertanyaan polling yang pertama kali dikirim oleh bot.',
                              tags: const ['{name}', '{toko}'],
                            ),
                            const SizedBox(height: 10),
                            Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Expanded(
                                  child: _cooldownField(
                                    label: 'Jeda Sambutan:',
                                    value: _chatbotWelcomeCooldown,
                                    helperText: 'Jeda waktu sebelum bot mengirim kembali menu utama ke pelanggan yang sama.',
                                    onChanged: (val) {
                                      setState(() {
                                        _chatbotWelcomeCooldown = val;
                                      });
                                    },
                                  ),
                                ),
                                const SizedBox(width: 16),
                                Expanded(
                                  child: _cooldownField(
                                    label: 'Jeda saat Chat Manual:',
                                    value: _chatbotStaffCooldown,
                                    helperText: 'Chatbot dinonaktifkan sementara ketika kasir membalas chat secara manual.',
                                    onChanged: (val) {
                                      setState(() {
                                        _chatbotStaffCooldown = val;
                                      });
                                    },
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 24),
                            _buildChatbotMenuEditor(),
                            const SizedBox(height: 20),
                          ],
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),
              ElevatedButton.icon(
                onPressed: _saveTemplates,
                icon: const Icon(Icons.save_rounded, size: 18, color: Colors.white),
                label: const Text('Simpan Pengaturan WhatsApp', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
                style: ElevatedButton.styleFrom(
                  backgroundColor: primaryColor,
                  foregroundColor: Colors.white,
                  elevation: 0,
                  shadowColor: Colors.transparent,
                  padding: const EdgeInsets.symmetric(vertical: 18),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildWaCanvasPreviewPanel() {
    return Container(
      decoration: const BoxDecoration(
        color: Color(0xFFF1F5F9),
        border: Border(left: BorderSide(color: Color(0xFFE2E8F0))),
      ),
      child: Column(
        children: [
          // Header / Control bar
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            color: Colors.white,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(Icons.smartphone_rounded, size: 18, color: Color(0xFF0F172A)),
                    const SizedBox(width: 8),
                    const Text(
                      'Live WhatsApp Canvas',
                      style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13.5, color: Color(0xFF0F172A)),
                    ),
                    const Spacer(),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(
                        color: const Color(0xFFECFDF5),
                        borderRadius: BorderRadius.circular(20),
                        border: Border.all(color: const Color(0xFFA7F3D0)),
                      ),
                      child: const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.circle, size: 6, color: Color(0xFF10B981)),
                          SizedBox(width: 5),
                          Text('Real-time', style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.bold, color: Color(0xFF065F46))),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                // Template Selector Chips
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      _previewModeChip('cucian_masuk', 'Masuk Mesin', Icons.receipt_long_rounded),
                      const SizedBox(width: 6),
                      _previewModeChip('cucian_mulai', 'Mulai Cuci', Icons.local_laundry_service_rounded),
                      const SizedBox(width: 6),
                      _previewModeChip('cucian_selesai', 'Selesai Cuci', Icons.check_circle_outline_rounded),
                      const SizedBox(width: 6),
                      _previewModeChip('pelanggan_diambil', 'Siap Diambil', Icons.storefront_rounded),
                      const SizedBox(width: 6),
                      _previewModeChip('pelanggan_selesai', 'Cucian Selesai (Manual)', Icons.done_all_rounded),
                      const SizedBox(width: 6),
                      _previewModeChip('pelanggan_proses', 'Dalam Proses', Icons.hourglass_top_rounded),
                      const SizedBox(width: 6),
                      _previewModeChip('nota_digital', 'Struk Nota WA', Icons.receipt_rounded),
                      const SizedBox(width: 6),
                      _previewModeChip('welcome_poll', 'Poll Chatbot', Icons.poll_rounded),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const Divider(height: 1, color: Color(0xFFE2E8F0)),

          // Smartphone Mockup Canvas Area
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
              child: Center(
                child: Container(
                  width: 330,
                  constraints: const BoxConstraints(minHeight: 520),
                  decoration: BoxDecoration(
                    color: const Color(0xFFEFEAE2),
                    borderRadius: BorderRadius.circular(32),
                    border: Border.all(color: const Color(0xFF1E293B), width: 8),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withOpacity(0.18),
                        blurRadius: 24,
                        offset: const Offset(0, 10),
                      ),
                    ],
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        // Phone Speaker & Camera Notch
                        Container(
                          height: 18,
                          color: const Color(0xFF075E54),
                          child: Center(
                            child: Container(
                              width: 50,
                              height: 4,
                              decoration: BoxDecoration(
                                color: Colors.white.withOpacity(0.25),
                                borderRadius: BorderRadius.circular(10),
                              ),
                            ),
                          ),
                        ),

                        // WhatsApp Chat Header
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                          color: const Color(0xFF075E54),
                          child: Row(
                            children: [
                              const Icon(Icons.arrow_back_rounded, size: 18, color: Colors.white),
                              const SizedBox(width: 4),
                              const CircleAvatar(
                                radius: 16,
                                backgroundColor: Color(0xFF25D366),
                                child: Icon(Icons.store_rounded, size: 18, color: Colors.white),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Row(
                                      children: [
                                        Flexible(
                                          child: Text(
                                            _bizName.isNotEmpty ? _bizName : 'Smart Laundry',
                                            style: const TextStyle(
                                              color: Colors.white,
                                              fontSize: 13,
                                              fontWeight: FontWeight.bold,
                                            ),
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                          ),
                                        ),
                                        const SizedBox(width: 3),
                                        const Icon(Icons.verified_rounded, size: 12, color: Color(0xFF25D366)),
                                      ],
                                    ),
                                    const Text(
                                      'Akun Bisnis Resmi • Online',
                                      style: TextStyle(color: Color(0xFFD1FAE5), fontSize: 9.5),
                                    ),
                                  ],
                                ),
                              ),
                              const Icon(Icons.videocam_rounded, size: 18, color: Colors.white),
                              const SizedBox(width: 10),
                              const Icon(Icons.call_rounded, size: 16, color: Colors.white),
                              const SizedBox(width: 8),
                              const Icon(Icons.more_vert_rounded, size: 16, color: Colors.white),
                            ],
                          ),
                        ),

                        // Chat Messages Body
                        Container(
                          padding: const EdgeInsets.all(12),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              // Date Pill
                              Center(
                                child: Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                                  decoration: BoxDecoration(
                                    color: Colors.white.withOpacity(0.9),
                                    borderRadius: BorderRadius.circular(10),
                                    boxShadow: [
                                      BoxShadow(color: Colors.black.withOpacity(0.04), blurRadius: 4, offset: const Offset(0, 1)),
                                    ],
                                  ),
                                  child: const Text(
                                    'HARI INI',
                                    style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.bold, color: Color(0xFF54656F)),
                                  ),
                                ),
                              ),
                              const SizedBox(height: 8),

                              // Security Notice Card
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                                decoration: BoxDecoration(
                                  color: const Color(0xFFFFF9C4),
                                  borderRadius: BorderRadius.circular(8),
                                  boxShadow: [
                                    BoxShadow(color: Colors.black.withOpacity(0.03), blurRadius: 3),
                                  ],
                                ),
                                child: const Row(
                                  children: [
                                    Icon(Icons.lock_rounded, size: 11, color: Color(0xFF854D0E)),
                                    SizedBox(width: 6),
                                    Expanded(
                                      child: Text(
                                        'Pesan dan panggilan dienkripsi secara end-to-end.',
                                        style: TextStyle(fontSize: 8.5, color: Color(0xFF854D0E), height: 1.2),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(height: 12),

                              // Dynamic Content based on _previewMode
                              if (_previewMode == 'welcome_poll')
                                _buildChatbotPollCanvas()
                              else if (_previewMode == 'nota_digital')
                                _buildNotaDigitalCanvas()
                              else
                                _buildTemplateMessageBubble(_getActiveTemplateText()),
                            ],
                          ),
                        ),

                        // Simulated WhatsApp Keyboard/Input Bar
                        Container(
                          margin: const EdgeInsets.only(top: 8, bottom: 8, left: 8, right: 8),
                          child: Row(
                            children: [
                              Expanded(
                                child: Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                                  decoration: BoxDecoration(
                                    color: Colors.white,
                                    borderRadius: BorderRadius.circular(24),
                                    boxShadow: [
                                      BoxShadow(color: Colors.black.withOpacity(0.05), blurRadius: 4),
                                    ],
                                  ),
                                  child: const Row(
                                    children: [
                                      Icon(Icons.sentiment_satisfied_alt_rounded, size: 16, color: Color(0xFF8696A0)),
                                      SizedBox(width: 6),
                                      Text('Ketik pesan...', style: TextStyle(fontSize: 11.5, color: Color(0xFF8696A0))),
                                      Spacer(),
                                      Icon(Icons.attach_file_rounded, size: 16, color: Color(0xFF8696A0)),
                                      SizedBox(width: 8),
                                      Icon(Icons.camera_alt_rounded, size: 16, color: Color(0xFF8696A0)),
                                    ],
                                  ),
                                ),
                              ),
                              const SizedBox(width: 6),
                              Container(
                                width: 34,
                                height: 34,
                                decoration: const BoxDecoration(
                                  color: Color(0xFF00A884),
                                  shape: BoxShape.circle,
                                ),
                                child: const Icon(Icons.mic_rounded, size: 18, color: Colors.white),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),

          // Footnote Helper
          Container(
            padding: const EdgeInsets.all(12),
            color: Colors.white,
            child: Row(
              children: [
                const Icon(Icons.info_outline_rounded, size: 14, color: Color(0xFF64748B)),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Kanvas ini mensimulasikan format pesan, tag pengganti, dan interaksi menu WhatsApp secara langsung.',
                    style: TextStyle(fontSize: 11, color: Colors.blueGrey[700]),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _previewModeChip(String mode, String label, IconData icon) {
    final bool isSelected = _previewMode == mode;
    return InkWell(
      onTap: () {
        setState(() {
          _previewMode = mode;
          _simulatedPollSelectedIndex = null;
        });
      },
      borderRadius: BorderRadius.circular(8),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: isSelected ? const Color(0xFF075E54) : const Color(0xFFF1F5F9),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: isSelected ? const Color(0xFF075E54) : const Color(0xFFCBD5E1)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 13, color: isSelected ? Colors.white : const Color(0xFF475569)),
            const SizedBox(width: 5),
            Text(
              label,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.bold,
                color: isSelected ? Colors.white : const Color(0xFF475569),
              ),
            ),
          ],
        ),
      ),
    );
  }

  String _getActiveTemplateText() {
    switch (_previewMode) {
      case 'cucian_masuk':
        return _cucianMasukController.text.isNotEmpty
            ? _cucianMasukController.text
            : defaultCucianMasuk;
      case 'cucian_mulai':
        return _cucianMulaiController.text.isNotEmpty
            ? _cucianMulaiController.text
            : defaultCucianMulai;
      case 'cucian_selesai':
        return _cucianSelesaiController.text.isNotEmpty
            ? _cucianSelesaiController.text
            : defaultCucianSelesai;
      case 'pelanggan_diambil':
        return _pelangganDiambilController.text.isNotEmpty
            ? _pelangganDiambilController.text
            : defaultPelangganDiambil;
      case 'pelanggan_selesai':
        return _pelangganSelesaiController.text.isNotEmpty
            ? _pelangganSelesaiController.text
            : defaultPelangganSelesai;
      case 'pelanggan_proses':
        return _pelangganProsesController.text.isNotEmpty
            ? _pelangganProsesController.text
            : defaultPelangganProses;
      default:
        return '';
    }
  }

  String _replaceTags(String template) {
    final store = _bizName.isNotEmpty ? _bizName : 'Smart Laundry';
    return template
        .replaceAll('{name}', 'Budi Santoso')
        .replaceAll('{nama}', 'Budi Santoso')
        .replaceAll('{no_hp}', '0812-3456-7890')
        .replaceAll('{phone}', '0812-3456-7890')
        .replaceAll('{nota}', ' (Nota #1042)')
        .replaceAll('{order_id}', '#1042')
        .replaceAll('{mesin}', 'Washer #02 (Cepat)')
        .replaceAll('{estimasi}', '45 Menit')
        .replaceAll('{jam_selesai}', '15:30')
        .replaceAll('{layanan}', 'Cuci Kiloan Reguler (4 Kg)')
        .replaceAll('{total}', 'Rp 38.000')
        .replaceAll('{uang_bayar}', 'Rp 50.000')
        .replaceAll('{uang_kembalian}', 'Rp 12.000')
        .replaceAll('{status}', 'Selesai & Bersih')
        .replaceAll('{toko}', store)
        .replaceAll('{laundry}', store)
        .replaceAll('{store_name}', store)
        .replaceAll('{nama_laundry}', store);
  }

  Widget _buildNotaDigitalCanvas() {
    final store = _bizName.isNotEmpty ? _bizName : 'Smart Laundry';
    final template = _notaFullController.text.isNotEmpty
        ? _notaFullController.text
        : WaReceiptHelper.defaultFullTemplate;
    final message = WaReceiptHelper.formatSampleReceipt(
      template: template,
      storeName: store,
    );

    return _buildTemplateMessageBubble(message);
  }

  Widget _buildTemplateMessageBubble(String templateText) {
    final String content = _replaceTags(templateText);
    return Align(
      alignment: Alignment.centerRight,
      child: Container(
        constraints: const BoxConstraints(maxWidth: 260),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: const BoxDecoration(
          color: Color(0xFFD9FDD3),
          borderRadius: BorderRadius.only(
            topLeft: Radius.circular(12),
            topRight: Radius.circular(3),
            bottomLeft: Radius.circular(12),
            bottomRight: Radius.circular(12),
          ),
          boxShadow: [
            BoxShadow(color: Color(0x1A000000), blurRadius: 2, offset: Offset(0, 1)),
          ],
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              content,
              style: const TextStyle(
                fontSize: 11.5,
                color: Color(0xFF111B21),
                height: 1.35,
              ),
            ),
            const SizedBox(height: 4),
            const Row(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                Spacer(),
                Text(
                  '14:25',
                  style: TextStyle(fontSize: 9, color: Color(0xFF667781)),
                ),
                SizedBox(width: 3),
                Icon(Icons.done_all_rounded, size: 13, color: Color(0xFF53BDEB)),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildChatbotPollCanvas() {
    final welcomeText = _chatbotWelcomeController.text.isNotEmpty
        ? _replaceTags(_chatbotWelcomeController.text)
        : 'Halo Kak Budi Santoso! Selamat datang di ${_bizName.isNotEmpty ? _bizName : 'Smart Laundry'}. Ada yang bisa kami bantu?';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Welcome Text Bubble
        _buildTemplateMessageBubble(welcomeText),
        const SizedBox(height: 8),

        // WhatsApp Interactive Poll Card
        Align(
          alignment: Alignment.centerRight,
          child: Container(
            constraints: const BoxConstraints(maxWidth: 270),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: const Color(0xFFE2E8F0)),
              boxShadow: const [
                BoxShadow(color: Color(0x15000000), blurRadius: 4, offset: Offset(0, 1)),
              ],
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.all(5),
                      decoration: const BoxDecoration(
                        color: Color(0xFF00A884),
                        shape: BoxShape.circle,
                      ),
                      child: const Icon(Icons.poll_rounded, size: 14, color: Colors.white),
                    ),
                    const SizedBox(width: 8),
                    const Expanded(
                      child: Text(
                        'Pilihan Menu Layanan',
                        style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.bold, color: Color(0xFF111B21)),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                const Text(
                  'Pilih salah satu opsi di bawah (Simulasi interaktif):',
                  style: TextStyle(fontSize: 10, color: Color(0xFF667781)),
                ),
                const SizedBox(height: 10),
                const Divider(height: 1, color: Color(0xFFE2E8F0)),
                const SizedBox(height: 8),

                // Poll Options List
                if (_chatbotMenu.isEmpty)
                  _buildSamplePollOptions()
                else
                  ...List.generate(_chatbotMenu.length, (index) {
                    final item = _chatbotMenu[index] as Map<String, dynamic>;
                    final label = item['label'] ?? 'Menu Item';
                    final bool isSelected = _simulatedPollSelectedIndex == index;
                    return InkWell(
                      onTap: () {
                        setState(() {
                          _simulatedPollSelectedIndex = index;
                        });
                      },
                      child: Container(
                        margin: const EdgeInsets.only(bottom: 6),
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
                        decoration: BoxDecoration(
                          color: isSelected ? const Color(0xFFE8F5E9) : const Color(0xFFF8FAFC),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: isSelected ? const Color(0xFF25D366) : const Color(0xFFE2E8F0),
                            width: isSelected ? 1.5 : 1,
                          ),
                        ),
                        child: Row(
                          children: [
                            Icon(
                              isSelected ? Icons.check_circle_rounded : Icons.radio_button_unchecked_rounded,
                              size: 16,
                              color: isSelected ? const Color(0xFF25D366) : const Color(0xFF94A3B8),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                label,
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: isSelected ? FontWeight.bold : FontWeight.w500,
                                  color: isSelected ? const Color(0xFF0F172A) : const Color(0xFF334155),
                                ),
                              ),
                            ),
                            if (isSelected)
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                                decoration: BoxDecoration(
                                  color: const Color(0xFF25D366),
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                child: const Text(
                                  '1 vote',
                                  style: TextStyle(fontSize: 8.5, color: Colors.white, fontWeight: FontWeight.bold),
                                ),
                              ),
                          ],
                        ),
                      ),
                    );
                  }),

                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    Text(
                      _simulatedPollSelectedIndex != null ? '1 respon • 14:26' : '0 respon • 14:25',
                      style: const TextStyle(fontSize: 9, color: Color(0xFF667781)),
                    ),
                    const SizedBox(width: 3),
                    const Icon(Icons.done_all_rounded, size: 12, color: Color(0xFF53BDEB)),
                  ],
                ),
              ],
            ),
          ),
        ),

        // Simulated Customer Response & Bot Auto-Reply
        if (_simulatedPollSelectedIndex != null) ...[
          const SizedBox(height: 8),
          // Incoming bubble from customer
          Align(
            alignment: Alignment.centerLeft,
            child: Container(
              constraints: const BoxConstraints(maxWidth: 240),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              decoration: const BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.only(
                  topLeft: Radius.circular(3),
                  topRight: Radius.circular(12),
                  bottomLeft: Radius.circular(12),
                  bottomRight: Radius.circular(12),
                ),
                boxShadow: [
                  BoxShadow(color: Color(0x15000000), blurRadius: 2, offset: Offset(0, 1)),
                ],
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Anda memilih: ${_getSelectedOptionLabel()}',
                    style: const TextStyle(fontSize: 11, fontStyle: FontStyle.italic, color: Color(0xFF1E293B)),
                  ),
                  const SizedBox(height: 2),
                  const Align(
                    alignment: Alignment.bottomRight,
                    child: Text('14:26', style: TextStyle(fontSize: 8.5, color: Color(0xFF667781))),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 6),

          // Bot Outgoing Answer Bubble
          Align(
            alignment: Alignment.centerRight,
            child: Container(
              constraints: const BoxConstraints(maxWidth: 250),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: const BoxDecoration(
                color: Color(0xFFD9FDD3),
                borderRadius: BorderRadius.only(
                  topLeft: Radius.circular(12),
                  topRight: Radius.circular(3),
                  bottomLeft: Radius.circular(12),
                  bottomRight: Radius.circular(12),
                ),
                boxShadow: [
                  BoxShadow(color: Color(0x1A000000), blurRadius: 2, offset: Offset(0, 1)),
                ],
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    _getBotSimulatedReply(),
                    style: const TextStyle(fontSize: 11, color: Color(0xFF111B21), height: 1.35),
                  ),
                  const SizedBox(height: 3),
                  const Row(
                    mainAxisSize: MainAxisSize.min,
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      Spacer(),
                      Text('14:26', style: TextStyle(fontSize: 8.5, color: Color(0xFF667781))),
                      SizedBox(width: 3),
                      Icon(Icons.done_all_rounded, size: 12, color: Color(0xFF53BDEB)),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildSamplePollOptions() {
    final sampleOptions = [
      'Cek Status Cucian',
      'Daftar Harga Layanan',
      'Hubungi Kasir / Staff',
    ];
    return Column(
      children: List.generate(sampleOptions.length, (index) {
        final label = sampleOptions[index];
        final bool isSelected = _simulatedPollSelectedIndex == index;
        return InkWell(
          onTap: () {
            setState(() {
              _simulatedPollSelectedIndex = index;
            });
          },
          child: Container(
            margin: const EdgeInsets.only(bottom: 6),
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
            decoration: BoxDecoration(
              color: isSelected ? const Color(0xFFE8F5E9) : const Color(0xFFF8FAFC),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(
                color: isSelected ? const Color(0xFF25D366) : const Color(0xFFE2E8F0),
                width: isSelected ? 1.5 : 1,
              ),
            ),
            child: Row(
              children: [
                Icon(
                  isSelected ? Icons.check_circle_rounded : Icons.radio_button_unchecked_rounded,
                  size: 16,
                  color: isSelected ? const Color(0xFF25D366) : const Color(0xFF94A3B8),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    label,
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: isSelected ? FontWeight.bold : FontWeight.w500,
                      color: isSelected ? const Color(0xFF0F172A) : const Color(0xFF334155),
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      }),
    );
  }

  String _getSelectedOptionLabel() {
    if (_chatbotMenu.isEmpty) {
      const sample = ['Cek Status Cucian', 'Daftar Harga Layanan', 'Hubungi Kasir / Staff'];
      if (_simulatedPollSelectedIndex != null && _simulatedPollSelectedIndex! < sample.length) {
        return sample[_simulatedPollSelectedIndex!];
      }
      return 'Menu Opsi';
    }
    if (_simulatedPollSelectedIndex != null && _simulatedPollSelectedIndex! < _chatbotMenu.length) {
      final item = _chatbotMenu[_simulatedPollSelectedIndex!] as Map<String, dynamic>;
      return item['label'] ?? 'Menu Opsi';
    }
    return 'Menu Opsi';
  }

  String _getBotSimulatedReply() {
    if (_chatbotMenu.isEmpty) {
      if (_simulatedPollSelectedIndex == 0) {
        return '[Bot Otomatis] Cucian Anda atas nama Budi Santoso (#NOTA-8821) saat ini status: Sedang Dicuci di Washer 02.';
      } else if (_simulatedPollSelectedIndex == 1) {
        return '📋 Daftar Harga ${_bizName.isNotEmpty ? _bizName : 'Smart Laundry'}:\n• Cuci Kiloan: Rp 7.000/Kg\n• Cuci Kering Setrika: Rp 10.000/Kg\n• Bedcover: Rp 25.000/Pcs';
      } else {
        return 'Mohon tunggu sebentar ya Kak Budi, staf kasir kami akan segera merespon pesan Kakak secara manual. Terima kasih!';
      }
    }

    if (_simulatedPollSelectedIndex != null && _simulatedPollSelectedIndex! < _chatbotMenu.length) {
      final item = _chatbotMenu[_simulatedPollSelectedIndex!] as Map<String, dynamic>;
      final type = item['type'] ?? 'text';
      if (type == 'api') {
        return '[Bot Otomatis] Cucian Anda atas nama Budi Santoso (#NOTA-8821) saat ini: Sedang Dicuci di Washer 02.';
      } else if (type == 'staff') {
        return item['response']?.toString().isNotEmpty == true
            ? item['response']
            : 'Mohon tunggu sebentar, staf kasir kami akan segera merespon pesan Anda secara langsung.';
      } else if (type == 'poll') {
        return 'Silakan pilih sub-menu lanjutan: ${item['poll_title'] ?? 'Pilih opsi'}';
      } else {
        return item['response']?.toString().isNotEmpty == true
            ? item['response']
            : 'Terima kasih atas pertanyaan Anda. Kami siap melayani kebutuhan laundry Anda.';
      }
    }
    return 'Terima kasih.';
  }

  Widget _templateField({
    required String label,
    required TextEditingController controller,
    required String defaultVal,
    required String previewMode,
    List<String> tags = const ['{name}', '{mesin}', '{estimasi}', '{toko}'],
    String? subtitle,
    int maxLines = 4,
  }) {
    return Container(
      margin: const EdgeInsets.only(bottom: 20),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0xFFE2E8F0)),
        boxShadow: [
          BoxShadow(color: Colors.black.withOpacity(0.02), blurRadius: 6, offset: const Offset(0, 2)),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  label,
                  style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13.5, color: Color(0xFF0F172A)),
                ),
              ),
              InkWell(
                onTap: () {
                  setState(() {
                    _previewMode = previewMode;
                    _simulatedPollSelectedIndex = null;
                  });
                },
                borderRadius: BorderRadius.circular(6),
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  decoration: BoxDecoration(
                    color: _previewMode == previewMode ? const Color(0xFFECFDF5) : const Color(0xFFF1F5F9),
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(
                      color: _previewMode == previewMode ? const Color(0xFFA7F3D0) : const Color(0xFFCBD5E1),
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.visibility_rounded, size: 13, color: _previewMode == previewMode ? const Color(0xFF059669) : const Color(0xFF64748B)),
                      const SizedBox(width: 4),
                      Text(
                        'Lihat di Kanvas',
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.bold,
                          color: _previewMode == previewMode ? const Color(0xFF059669) : const Color(0xFF475569),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Tooltip(
                message: 'Kembalikan ke teks template bawaan (default)',
                child: InkWell(
                  onTap: () {
                    setState(() {
                      controller.text = defaultVal;
                      _previewMode = previewMode;
                    });
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text('Template telah dikembalikan ke teks bawaan pabrik.'),
                        duration: Duration(seconds: 1),
                        backgroundColor: Color(0xFF4E80EE),
                      ),
                    );
                  },
                  borderRadius: BorderRadius.circular(6),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    decoration: BoxDecoration(
                      color: const Color(0xFFFFFBEB),
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(color: const Color(0xFFFDE68A)),
                    ),
                    child: const Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.restore_rounded, size: 13, color: Color(0xFFD97706)),
                        SizedBox(width: 4),
                        Text(
                          'Reset Default',
                          style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.bold, color: Color(0xFFB45309)),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
          if (subtitle != null) ...[
            const SizedBox(height: 4),
            Text(subtitle, style: const TextStyle(fontSize: 11.5, color: Color(0xFF64748B))),
          ],
          const SizedBox(height: 10),
          // Tag Helper Chips
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: tags.map((t) {
              return InkWell(
                onTap: () {
                  final text = controller.text;
                  final sel = controller.selection;
                  if (sel.isValid && sel.start >= 0 && sel.end >= 0) {
                    final newText = text.replaceRange(sel.start, sel.end, t);
                    controller.value = TextEditingValue(
                      text: newText,
                      selection: TextSelection.collapsed(offset: sel.start + t.length),
                    );
                  } else {
                    controller.text = text + t;
                    controller.selection = TextSelection.collapsed(offset: controller.text.length);
                  }
                  setState(() {
                    _previewMode = previewMode;
                  });
                },
                borderRadius: BorderRadius.circular(6),
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                  decoration: BoxDecoration(
                    color: const Color(0xFFF1F5F9),
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(color: const Color(0xFFE2E8F0)),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.add_circle_outline_rounded, size: 11, color: Color(0xFF4E80EE)),
                      const SizedBox(width: 4),
                      Text(
                        t,
                        style: const TextStyle(fontSize: 10.5, fontFamily: 'monospace', fontWeight: FontWeight.bold, color: Color(0xFF334155)),
                      ),
                    ],
                  ),
                ),
              );
            }).toList(),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: controller,
            maxLines: maxLines,
            onTap: () {
              if (_previewMode != previewMode) {
                setState(() {
                  _previewMode = previewMode;
                  _simulatedPollSelectedIndex = null;
                });
              }
            },
            style: const TextStyle(fontSize: 13, color: Color(0xFF0F172A), height: 1.45),
            decoration: InputDecoration(
              filled: true,
              fillColor: const Color(0xFFF8FAFC),
              contentPadding: const EdgeInsets.all(14),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
                borderSide: const BorderSide(color: Color(0xFFE2E8F0)),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
                borderSide: const BorderSide(color: Color(0xFFE2E8F0)),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
                borderSide: const BorderSide(color: Color(0xFF4E80EE), width: 1.5),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _cooldownField({
    required String label,
    required int value,
    required ValueChanged<int> onChanged,
    String? helperText,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          label,
          style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: Color(0xFF475569)),
        ),
        const SizedBox(height: 6),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(
            border: Border.all(color: const Color(0xFFCBD5E1)),
            borderRadius: BorderRadius.circular(10),
            color: Colors.white,
          ),
          child: DropdownButtonHideUnderline(
            child: DropdownButton<int>(
              value: value,
              isExpanded: true,
              items: [0, 5, 10, 15, 30, 60, 120].map((int val) {
                return DropdownMenuItem<int>(
                  value: val,
                  child: Text(val == 0 ? '0 menit (Selalu Kirim)' : '$val menit'),
                );
              }).toList(),
              onChanged: (val) {
                if (val != null) onChanged(val);
              },
            ),
          ),
        ),
        if (helperText != null) ...[
          const SizedBox(height: 4),
          Text(
            helperText,
            style: const TextStyle(fontSize: 10.5, color: Color(0xFF64748B), height: 1.3),
          ),
        ],
      ],
    );
  }

  Widget _buildChatbotMenuEditor() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            const Text(
              'Struktur Menu Poll Chatbot',
              style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: Color(0xFF475569)),
            ),
            TextButton.icon(
              onPressed: () => _openMenuItemDialog(null, null),
              icon: const Icon(Icons.add_circle_outline_rounded, size: 16),
              label: const Text('Tambah Menu Utama', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12.5)),
              style: TextButton.styleFrom(
                foregroundColor: primaryColor,
                padding: EdgeInsets.zero,
                minimumSize: Size.zero,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        if (_chatbotMenu.isEmpty)
          Container(
            padding: const EdgeInsets.symmetric(vertical: 24),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: const Color(0xFFE2E8F0)),
            ),
            child: const Center(
              child: Text(
                'Belum ada menu chatbot. Klik Tambah Menu Utama.',
                style: TextStyle(color: Color(0xFF64748B), fontSize: 13),
              ),
            ),
          )
        else
          ListView.builder(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            itemCount: _chatbotMenu.length,
            itemBuilder: (context, index) {
              final item = _chatbotMenu[index] as Map<String, dynamic>;
              return _buildMenuItemCard(item, index, null);
            },
          ),
      ],
    );
  }

  Widget _buildMenuItemCard(Map<String, dynamic> item, int index, int? parentIndex) {
    final bool isSubMenu = parentIndex != null;
    final String type = item['type'] ?? 'text';
    final String label = item['label'] ?? '';
    
    // Type description and color-code
    String typeLabel = 'Teks';
    Color typeColor = const Color(0xFF4F46E5); // Indigo
    IconData typeIcon = Icons.chat_bubble_outline_rounded;
    
    if (type == 'api') {
      typeLabel = 'Otomatis Sistem';
      typeColor = const Color(0xFF0D9488); // Teal
      typeIcon = Icons.settings_suggest_rounded;
    } else if (type == 'poll') {
      typeLabel = 'Sub-Menu Pilihan';
      typeColor = const Color(0xFFD97706); // Amber
      typeIcon = Icons.rule_rounded;
    } else if (type == 'staff') {
      typeLabel = 'Chat Manual Staff';
      typeColor = const Color(0xFFDC2626); // Red
      typeIcon = Icons.support_agent_rounded;
    } else if (type == 'back') {
      typeLabel = 'Kembali';
      typeColor = const Color(0xFF64748B);
      typeIcon = Icons.keyboard_return_rounded;
    }

    return Container(
      margin: EdgeInsets.only(
        bottom: 12,
        left: isSubMenu ? 24.0 : 0.0,
      ),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: isSubMenu ? const Color(0xFFE2E8F0) : const Color(0xFFCBD5E1),
          width: isSubMenu ? 1 : 1.5,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ListTile(
            contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            leading: CircleAvatar(
              backgroundColor: typeColor.withOpacity(0.1),
              foregroundColor: typeColor,
              radius: 18,
              child: Icon(typeIcon, size: 18),
            ),
            title: Text(
              label,
              style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 14, color: Color(0xFF0F172A)),
            ),
            subtitle: Padding(
              padding: const EdgeInsets.only(top: 4.0),
              child: Row(
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                    decoration: BoxDecoration(
                      color: typeColor.withOpacity(0.15),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      typeLabel,
                      style: TextStyle(color: typeColor, fontSize: 10, fontWeight: FontWeight.bold),
                    ),
                  ),
                  const SizedBox(width: 8),
                  if (item['mark_read'] == false)
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                      decoration: BoxDecoration(
                        color: Colors.orange.withOpacity(0.15),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: const Text(
                        'Pesan Unread',
                        style: TextStyle(color: Colors.orange, fontSize: 10, fontWeight: FontWeight.bold),
                      ),
                    ),
                ],
              ),
            ),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                // Move Up
                IconButton(
                  icon: const Icon(Icons.arrow_upward_rounded, size: 18),
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(),
                  onPressed: index > 0 ? () => _moveMenuItem(index, parentIndex, true) : null,
                ),
                const SizedBox(width: 4),
                // Move Down
                IconButton(
                  icon: const Icon(Icons.arrow_downward_rounded, size: 18),
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(),
                  onPressed: () {
                    final int maxIdx = isSubMenu
                        ? (_chatbotMenu[parentIndex]['children'] as List).length - 1
                        : _chatbotMenu.length - 1;
                    if (index < maxIdx) {
                      _moveMenuItem(index, parentIndex, false);
                    }
                  },
                ),
                const SizedBox(width: 12),
                // Edit button
                IconButton(
                  icon: const Icon(Icons.edit_outlined, size: 18, color: Color(0xFF64748B)),
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(),
                  onPressed: () => _openMenuItemDialog(index, parentIndex),
                ),
                const SizedBox(width: 8),
                // Delete button
                IconButton(
                  icon: const Icon(Icons.delete_outline_rounded, size: 18, color: Colors.red),
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(),
                  onPressed: () => _deleteMenuItem(index, parentIndex),
                ),
              ],
            ),
          ),
          // If type is poll and it's root menu, build the sub-menu section
          if (type == 'poll' && !isSubMenu) ...[
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              color: const Color(0xFFF8FAFC),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  const Text(
                    'Pilihan Sub-Menu:',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Color(0xFF64748B)),
                  ),
                  TextButton.icon(
                    onPressed: () => _openMenuItemDialog(null, index),
                    icon: const Icon(Icons.add_rounded, size: 16),
                    label: const Text('Tambah Sub-Menu', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
                    style: TextButton.styleFrom(
                      foregroundColor: primaryColor,
                      padding: EdgeInsets.zero,
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                  ),
                ],
              ),
            ),
            const Divider(height: 1, color: Color(0xFFE2E8F0)),
            Padding(
              padding: const EdgeInsets.all(12.0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (item['children'] == null || (item['children'] as List).isEmpty)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 8),
                      child: Center(
                        child: Text(
                          'Belum ada sub-menu.',
                          style: TextStyle(color: Color(0xFF94A3B8), fontSize: 11),
                        ),
                      ),
                    )
                  else
                    ...List.generate((item['children'] as List).length, (childIdx) {
                      final child = item['children'][childIdx] as Map<String, dynamic>;
                      return _buildMenuItemCard(child, childIdx, index);
                    }),
                ],
              ),
            ),
          ]
        ],
      ),
    );
  }

  void _moveMenuItem(int index, int? parentIndex, bool moveUp) {
    setState(() {
      final targetIndex = moveUp ? index - 1 : index + 1;
      if (parentIndex == null) {
        final item = _chatbotMenu.removeAt(index);
        _chatbotMenu.insert(targetIndex, item);
      } else {
        final parent = _chatbotMenu[parentIndex] as Map<String, dynamic>;
        final children = List<dynamic>.from(parent['children']);
        final item = children.removeAt(index);
        children.insert(targetIndex, item);
        parent['children'] = children;
      }
    });
  }

  void _deleteMenuItem(int index, int? parentIndex) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Hapus Menu?', style: TextStyle(fontWeight: FontWeight.bold)),
        content: const Text('Apakah Anda yakin ingin menghapus opsi menu ini?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Batal'),
          ),
          ElevatedButton(
            onPressed: () {
              setState(() {
                if (parentIndex == null) {
                  _chatbotMenu.removeAt(index);
                } else {
                  final parent = _chatbotMenu[parentIndex] as Map<String, dynamic>;
                  final children = List<dynamic>.from(parent['children']);
                  children.removeAt(index);
                  parent['children'] = children;
                }
              });
              Navigator.pop(ctx);
            },
            style: ElevatedButton.styleFrom(backgroundColor: Colors.red),
            child: const Text('Hapus', style: TextStyle(color: Colors.white)),
          ),
        ],
      ),
    );
  }

  void _openMenuItemDialog(int? index, int? parentIndex) {
    Map<String, dynamic>? editingItem;
    
    if (index != null) {
      if (parentIndex == null) {
        editingItem = _chatbotMenu[index] as Map<String, dynamic>;
      } else {
        final parent = _chatbotMenu[parentIndex] as Map<String, dynamic>;
        editingItem = parent['children'][index] as Map<String, dynamic>;
      }
    }

    final TextEditingController labelController = TextEditingController(text: editingItem?['label'] ?? '');
    final TextEditingController responseController = TextEditingController(text: editingItem?['response'] ?? '');
    final TextEditingController pollTitleController = TextEditingController(text: editingItem?['poll_title'] ?? '');
    
    String currentType = editingItem?['type'] ?? 'text';
    final bool isSubMenuItem = parentIndex != null;
    
    bool markRead = editingItem?['mark_read'] ?? true;
    
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (sheetContext, setSheetState) {
            return Container(
              decoration: const BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
              ),
              padding: EdgeInsets.only(
                top: 24,
                left: 24,
                right: 24,
                bottom: MediaQuery.of(ctx).viewInsets.bottom + 24,
              ),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          editingItem == null ? 'Tambah Menu Baru' : 'Edit Menu Item',
                          style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16, color: Color(0xFF0F172A)),
                        ),
                        IconButton(
                          icon: const Icon(Icons.close_rounded),
                          onPressed: () => Navigator.pop(sheetContext),
                        )
                      ],
                    ),
                    const SizedBox(height: 16),
                    
                    // Label field
                    const Text('Nama Tombol (di layar WhatsApp):', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: Color(0xFF475569))),
                    const SizedBox(height: 6),
                    TextField(
                      controller: labelController,
                      maxLength: 30,
                      decoration: InputDecoration(
                        hintText: 'Misal: Daftar Harga Layanan',
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                        contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                        counterText: '',
                      ),
                    ),
                    const SizedBox(height: 16),
                    
                    // Action Type dropdown
                    const Text('Aksi Bot saat Tombol Ditekan:', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: Color(0xFF475569))),
                    const SizedBox(height: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      decoration: BoxDecoration(
                        border: Border.all(color: const Color(0xFFCBD5E1)),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: DropdownButtonHideUnderline(
                        child: DropdownButton<String>(
                          value: currentType,
                          isExpanded: true,
                          items: [
                            const DropdownMenuItem(value: 'text', child: Text('Kirim Pesan Teks')),
                            if (!isSubMenuItem)
                              const DropdownMenuItem(value: 'poll', child: Text('Tampilkan Pilihan Baru (Sub-Menu)')),
                            const DropdownMenuItem(value: 'api', child: Text('Cek Status Cucian Otomatis')),
                            const DropdownMenuItem(value: 'staff', child: Text('Hubungi Kasir (Manual)')),
                          ],
                          onChanged: (val) {
                            if (val != null) {
                              setSheetState(() {
                                currentType = val;
                                if (val == 'staff') {
                                  markRead = false;
                                } else {
                                  markRead = true;
                                }
                              });
                            }
                          },
                        ),
                      ),
                    ),
                    const SizedBox(height: 16),
                    
                    // Mark as read checkbox
                    Row(
                      children: [
                        Checkbox(
                          value: markRead,
                          activeColor: primaryColor,
                          onChanged: (val) {
                            if (val != null) {
                              setSheetState(() {
                                markRead = val;
                              });
                            }
                          },
                        ),
                        const Expanded(
                          child: Text(
                            'Tandai sudah dibaca (Read) di HP Admin agar tidak muncul notifikasi',
                            style: TextStyle(fontSize: 12.5, color: Color(0xFF475569)),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 16),

                    // Additional fields based on type
                    if (currentType == 'text') ...[
                      const Text('Teks Balasan Bot:', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: Color(0xFF475569))),
                      const SizedBox(height: 6),
                      TextField(
                        controller: responseController,
                        maxLines: 4,
                        decoration: InputDecoration(
                          hintText: 'Tuliskan informasi lengkap di sini...',
                          border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                          contentPadding: const EdgeInsets.all(12),
                        ),
                      ),
                      const SizedBox(height: 20),
                    ] else if (currentType == 'poll') ...[
                      const Text('Judul Polling Lanjutan (Pertanyaan):', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: Color(0xFF475569))),
                      const SizedBox(height: 6),
                      TextField(
                        controller: pollTitleController,
                        decoration: InputDecoration(
                          hintText: 'Pilih jenis layanan yang ingin dilihat harganya:',
                          border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                          contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                        ),
                      ),
                      const SizedBox(height: 20),
                    ] else if (currentType == 'staff') ...[
                      const Text('Teks Balasan saat Staff Dihubungi:', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: Color(0xFF475569))),
                      const SizedBox(height: 6),
                      TextField(
                        controller: responseController,
                        maxLines: 2,
                        decoration: InputDecoration(
                          hintText: 'Mohon tunggu sebentar, staf kasir kami akan segera membalas chat Anda...',
                          border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                          contentPadding: const EdgeInsets.all(12),
                        ),
                      ),
                      const SizedBox(height: 20),
                    ],

                    ElevatedButton(
                      onPressed: () {
                        if (labelController.text.trim().isEmpty) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(content: Text('Nama tombol tidak boleh kosong!'), backgroundColor: Colors.orange),
                          );
                          return;
                        }
                        
                        final Map<String, dynamic> itemData = {
                          'id': editingItem?['id'] ?? 'item_${DateTime.now().millisecondsSinceEpoch}',
                          'label': labelController.text.trim(),
                          'type': currentType,
                          'mark_read': markRead,
                        };
                        
                        if (currentType == 'text') {
                          itemData['response'] = responseController.text.trim();
                        } else if (currentType == 'staff') {
                          itemData['response'] = responseController.text.trim();
                        } else if (currentType == 'poll') {
                          itemData['poll_title'] = pollTitleController.text.trim();
                          itemData['children'] = editingItem?['children'] ?? [];
                        } else if (currentType == 'api') {
                          itemData['action'] = 'status_cucian';
                        }
                        
                        setState(() {
                          if (index == null) {
                            if (parentIndex == null) {
                              _chatbotMenu.add(itemData);
                            } else {
                              final parent = _chatbotMenu[parentIndex] as Map<String, dynamic>;
                              final children = List<dynamic>.from(parent['children'] ?? []);
                              children.add(itemData);
                              parent['children'] = children;
                            }
                          } else {
                            if (parentIndex == null) {
                              _chatbotMenu[index] = itemData;
                            } else {
                              final parent = _chatbotMenu[parentIndex] as Map<String, dynamic>;
                              final children = List<dynamic>.from(parent['children'] ?? []);
                              children[index] = itemData;
                              parent['children'] = children;
                            }
                          }
                        });
                        
                        Navigator.pop(sheetContext);
                      },
                      style: ElevatedButton.styleFrom(
                        backgroundColor: primaryColor,
                        padding: const EdgeInsets.symmetric(vertical: 16),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                      ),
                      child: const Text('Simpan Opsi Menu', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }
}
