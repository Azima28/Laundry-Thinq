import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../database/models/transaction_model.dart';
import '../../transactions/transaction_repository.dart';
import '../../database/models/order_model.dart';
import '../../database/models/customer_model.dart';
import '../../database/models/database_helper.dart';
import '../../services/midtrans_service.dart';
import '../../services/machine_status_service.dart';
import '../../utils/currency_format.dart';
import '../../utils/style_constants.dart';
import '../../utils/tub_note_helper.dart';
import '../../utils/globals.dart';
import '../../utils/wa_receipt_helper.dart';
import 'receipt_screen.dart';
import 'restock_screen.dart';

class PesanPage extends StatefulWidget {
  const PesanPage({super.key});

  @override
  State<PesanPage> createState() => _PesanPageState();
}

class _PesanPageState extends State<PesanPage> {
  final TransactionRepository _repository = TransactionRepository();
  late DatabaseHelper _databaseHelper;

  // Catalog & Cart State
  List<TransactionModel> _allItems = [];
  List<TransactionModel> _filteredItems = [];
  Map<int, int> _quantities = {};
  final List<int> _cartItemOrder = []; // Maintains chronological addition order in cart
  final Map<int, String> _notes = {};
  final Map<String, String> _tubNotes = {}; // Key: "${itemId}_$cycleIndex" -> weight note (e.g. "8kg")
  String _selectedCategory = 'semua'; // 'semua', 'cuci', 'pengering', 'toko', 'gosok'
  bool _isLoading = true;
  bool _isSubmitting = false;

  // Draft Pesanan State & Cashier Profile
  int _draftCount = 0;
  int? _currentUserId;
  String? _currentUserName;

  String _getTubNote(int itemId, int cycleIndex) {
    return _tubNotes['${itemId}_$cycleIndex'] ?? '';
  }

  String _classifyCatalogItem(TransactionModel item) {
    final mType = (item.machineType ?? '').toLowerCase();
    final name = item.nama.toLowerCase();
    if (mType == 'paket_cuci_kering') return 'paket';
    if (mType == 'cuci') return 'cuci';
    if (mType == 'pengering') return 'pengering';
    if (mType == 'gosok' || mType == 'iron') return 'gosok';
    if (name.contains('cuci') || name.contains('wash')) return 'cuci';
    if (name.contains('kering') || name.contains('dry')) return 'pengering';
    if (name.contains('gosok') || name.contains('setrika')) return 'gosok';
    return 'toko';
  }

  int get _paketCount => _allItems.where((it) => _classifyCatalogItem(it) == 'paket').length;

  int get _cuciCount => _allItems.where((it) => _classifyCatalogItem(it) == 'cuci').length;

  int get _pengeringCount => _allItems.where((it) => _classifyCatalogItem(it) == 'pengering').length;

  int get _gosokCount => _allItems.where((it) => _classifyCatalogItem(it) == 'gosok').length;

  int get _tokoCount => _allItems.where((it) => _classifyCatalogItem(it) == 'toko').length;

  // Customer Management
  final TextEditingController _customerNameController = TextEditingController();
  final TextEditingController _customerPhoneController = TextEditingController();
  final TextEditingController _searchProductController = TextEditingController();
  List<Customer> _allCustomers = [];
  int? _selectedCustomerId;

  // Loyalty Kupon State
  Map<String, dynamic>? _selectedCustomerLoyalty;
  bool _claimFreeWash = false;
  int _loyaltyThreshold = 5;
  bool _loyaltyEnabled = true;

  // Payment Studio State
  String _selectedPaymentTab = 'cash'; // 'cash', 'qris', 'tempo'
  String _tempoSubMode = 'piutang'; // 'piutang', 'dp'
  final TextEditingController _cashController = TextEditingController();
  final TextEditingController _dpController = TextEditingController();
  final FocusNode _cashFocusNode = FocusNode();
  final FocusNode _dpFocusNode = FocusNode();
  final Map<String, FocusNode> _tubFocusNodes = {};
  final Map<String, TextEditingController> _tubControllers = {};
  int _cashReceived = 0;
  int _dpAmount = 0;

  // Midtrans QRIS Live State & Anti-Duplication Mutexes
  String? _qrisUrl;
  String? _qrisId;
  String? _lastQrisStatus;
  String? _qrisError;
  bool _isGeneratingQris = false;
  bool _isPollingQrisInFlight = false;
  bool _qrisCheckoutHandled = false;
  bool _isManualCheckingQris = false;
  bool _isSavingDraft = false;
  bool _hasCompletedCheckout = false;
  String? _activeClientOrderId;
  Timer? _qrisTimer;
  String _midtransServerKey = '';

  // Print & WhatsApp Receipt Preference Options
  bool _shouldPrintReceipt = true;
  bool _shouldSendWa = true;

  @override
  void initState() {
    super.initState();
    _databaseHelper = DatabaseHelper.instance;
    _loadItems();
    _loadCustomers();
    _loadPaymentCredentials();
    _loadLoyaltySettings();
    _loadCurrentUser();
    _loadDraftCount();
    _loadDistributionPreferences();

    _searchProductController.addListener(_filterProducts);

    _cashController.addListener(() {
      final text = _cashController.text.replaceAll('.', '').replaceAll(',', '');
      final parsed = int.tryParse(text) ?? 0;
      setState(() => _cashReceived = parsed);
    });

    _dpController.addListener(() {
      final text = _dpController.text.replaceAll('.', '').replaceAll(',', '');
      final parsed = int.tryParse(text) ?? 0;
      setState(() => _dpAmount = parsed);
    });
  }

  Future<void> _loadCurrentUser() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (mounted) {
        setState(() {
          _currentUserId = prefs.getInt('user_id') ?? 1;
          _currentUserName = prefs.getString('user_name') ?? 'Kasir';
        });
      }
    } catch (_) {}
  }

  Future<void> _loadDraftCount() async {
    try {
      final drafts = await _databaseHelper.getAllOrderDrafts();
      if (mounted) {
        setState(() {
          _draftCount = drafts.length;
        });
      }
    } catch (_) {}
  }

  Future<void> _loadLoyaltySettings() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (mounted) {
        setState(() {
          _loyaltyEnabled = prefs.getBool('loyalty_program_enabled') ?? true;
          _loyaltyThreshold = prefs.getInt('loyalty_wash_threshold') ?? 5;
        });
      }
    } catch (_) {}
  }

  void _cleanupTubForItem(int itemId, {int keepUpTo = 0}) {
    final prefix = '${itemId}_';
    final keysToRemove = <String>[];
    for (final key in {..._tubControllers.keys, ..._tubFocusNodes.keys, ..._tubNotes.keys}) {
      if (key.startsWith(prefix)) {
        final idxStr = key.substring(prefix.length);
        final idx = int.tryParse(idxStr);
        if (idx == null || idx >= keepUpTo) {
          keysToRemove.add(key);
        }
      }
    }
    for (final key in keysToRemove) {
      _tubControllers.remove(key)?.dispose();
      _tubFocusNodes.remove(key)?.dispose();
      _tubNotes.remove(key);
    }
  }

  void _cleanupTubNodesAndControllers() {
    for (final c in _tubControllers.values) {
      c.dispose();
    }
    _tubControllers.clear();
    for (final node in _tubFocusNodes.values) {
      node.dispose();
    }
    _tubFocusNodes.clear();
  }

  @override
  void dispose() {
    _qrisTimer?.cancel();
    _searchProductController.dispose();
    _customerNameController.dispose();
    _customerPhoneController.dispose();
    _cashController.dispose();
    _dpController.dispose();
    _cashFocusNode.dispose();
    _dpFocusNode.dispose();
    _cleanupTubNodesAndControllers();
    super.dispose();
  }

  Future<void> _loadPaymentCredentials() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (mounted) {
        setState(() {
          _midtransServerKey = prefs.getString('midtrans_server_key') ?? '';
        });
      }
    } catch (_) {}
  }

  Future<void> _loadDistributionPreferences() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (mounted) {
        setState(() {
          _shouldPrintReceipt = prefs.getBool('pos_auto_print_receipt') ?? true;
          _shouldSendWa = prefs.getBool('pos_auto_send_wa') ?? true;
        });
      }
    } catch (_) {}
  }

  Future<void> _savePrintPreference(bool value) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('pos_auto_print_receipt', value);
    } catch (_) {}
  }

  Future<void> _saveWaPreference(bool value) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('pos_auto_send_wa', value);
    } catch (_) {}
  }

  Future<void> _loadCustomers() async {
    final data = await _databaseHelper.getAllCustomers();
    if (mounted) {
      setState(() {
        _allCustomers = data.map((e) => Customer.fromMap(e)).toList();
      });
    }
  }

  Future<void> _loadItems() async {
    try {
      final items = await _repository.getAllTransactions();
      if (mounted) {
        setState(() {
          _allItems = items;
          _quantities = {for (var item in _allItems) item.id ?? 0: 0};
          _isLoading = false;
        });
        _filterProducts();
      }
    } catch (_) {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  void _filterProducts() {
    final query = _searchProductController.text.toLowerCase().trim();
    setState(() {
      _filteredItems = _allItems.where((item) {
        if (_selectedCategory != 'semua' && _classifyCatalogItem(item) != _selectedCategory) {
          return false;
        }
        if (query.isEmpty) return true;
        return item.nama.toLowerCase().contains(query);
      }).toList();
    });
  }

  bool _isWashCatalogItem(TransactionModel it, {bool includePaket = false}) {
    final m = (it.machineType ?? '').toLowerCase().trim();
    if (m == 'paket_cuci_kering') return includePaket;
    if (m == 'cuci') return true;
    if (m.isNotEmpty) return false;
    final n = it.nama.toLowerCase();
    final isExcluded = n.contains('gosok') ||
        n.contains('setrika') ||
        n.contains('iron') ||
        n.contains('lipat') ||
        n.contains('kering saja') ||
        n.contains('sabun') ||
        n.contains('deterjen') ||
        n.contains('detergen') ||
        n.contains('pewangi') ||
        n.contains('softener') ||
        n.contains('plastik') ||
        n.contains('tisu');
    if (isExcluded) return false;
    return n.contains('cuci') || n.contains('wash') || n.contains('basah');
  }

  bool get _cartHasWashItem {
    for (var it in _allItems) {
      if ((_quantities[it.id ?? 0] ?? 0) > 0 && _isWashCatalogItem(it, includePaket: false)) {
        return true;
      }
    }
    return false;
  }

  TransactionModel? get _firstWashItemInCart {
    for (var it in _allItems) {
      if ((_quantities[it.id ?? 0] ?? 0) > 0 && _isWashCatalogItem(it, includePaket: false)) {
        return it;
      }
    }
    return null;
  }

  /// Total count of loyalty-earning wash units in the cart (regular wash + paket cuci kering with earnLoyalty=true)
  int get _cartWashQuantity {
    int total = 0;
    for (var it in _allItems) {
      final qty = _quantities[it.id ?? 0] ?? 0;
      if (qty > 0 && it.earnLoyalty && _isWashCatalogItem(it, includePaket: true)) {
        total += qty;
      }
    }
    return total;
  }

  /// Eligibility to claim 1x free wash in this transaction:
  /// Either existing stamps >= threshold, OR (existing stamps + qualifying paid washes in cart >= threshold)
  bool get _canClaimCuciGratis {
    if (!_loyaltyEnabled || _loyaltyThreshold <= 0 || !_cartHasWashItem) return false;
    final existingStamps = (_selectedCustomerLoyalty?['wash_count_active'] as num?)?.toInt() ?? 0;
    final cartWashQty = _cartWashQuantity;
    // If 1 wash is redeemed for free, the remaining (cartWashQty - 1) washes will be paid and generate stamps
    final potentialStamps = existingStamps + (cartWashQty > 0 ? (cartWashQty - 1) : 0);
    return potentialStamps >= _loyaltyThreshold;
  }

  /// Tamper-proof sync: if conditions are no longer met (e.g. cashier reduced cart quantity),
  /// immediately revoke the free wash claim so it NEVER gets stuck!
  void _syncLoyaltyClaimState() {
    if (!_canClaimCuciGratis || !_cartHasWashItem) {
      _claimFreeWash = false;
    }
  }

  Future<void> _onCustomerSelected(Customer customer) async {
    setState(() {
      _selectedCustomerId = customer.id;
      _customerNameController.text = customer.name;
      _customerPhoneController.text = customer.phone;
      _claimFreeWash = false;
    });

    try {
      final stats = await _databaseHelper.getCustomerFullStats(
        customerId: customer.id,
        name: customer.name,
        phone: customer.phone,
      );
      if (mounted) {
        setState(() {
          _selectedCustomerLoyalty = stats;
          _loyaltyThreshold = stats['loyalty_threshold'] ?? 5;
          _loyaltyEnabled = stats['loyalty_enabled'] ?? true;
          _syncLoyaltyClaimState();
        });
      }
    } catch (_) {}
  }

  void _clearCustomer() {
    setState(() {
      _selectedCustomerId = null;
      _customerNameController.clear();
      _customerPhoneController.clear();
      _selectedCustomerLoyalty = null;
      _claimFreeWash = false;
    });
  }

  void _updateQuantity(int? id, bool increment) {
    if (id == null) return;
    final item = _allItems.firstWhere((it) => it.id == id, orElse: () => _allItems.first);
    setState(() {
      int current = _quantities[id] ?? 0;
      if (increment) {
        if (!item.isUnlimitedStock && item.stock != null && current >= item.stock!) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('Stok ${item.nama} tidak mencukupi (sisa: ${item.stock})!'),
              backgroundColor: StyleConstants.warningColor,
              duration: const Duration(seconds: 2),
            ),
          );
          return;
        }
        if (current == 0 && !_cartItemOrder.contains(id)) {
          _cartItemOrder.add(id);
        }
        _quantities[id] = current + 1;
      } else {
        if (current > 1) {
          _quantities[id] = current - 1;
          _cleanupTubForItem(id, keepUpTo: current - 1);
        } else if (current == 1) {
          _quantities[id] = 0;
          _cartItemOrder.remove(id);
          _cleanupTubForItem(id, keepUpTo: 0);
        }
      }
      // Anti-exploit protection: automatically sync/revoke if reduced below threshold
      _syncLoyaltyClaimState();
    });
  }

  void _clearCart() {
    _cleanupTubNodesAndControllers();
    setState(() {
      _quantities = {for (var item in _allItems) item.id ?? 0: 0};
      _cartItemOrder.clear();
      _notes.clear();
      _tubNotes.clear();
      _cashController.clear();
      _dpController.clear();
      _qrisUrl = null;
      _qrisId = null;
      _claimFreeWash = false;
    });
  }

  Future<void> _saveCurrentCartAsDraft({bool silent = false}) async {
    if (_isSavingDraft || _isSubmitting || _hasCompletedCheckout) return;
    final totalItems = _calculateTotalItems();
    if (totalItems <= 0) {
      if (!silent && mounted) {
        Globals.showWarningSnackBar('Keranjang nota masih kosong! Tambahkan item sebelum menyimpan draft.');
      }
      return;
    }

    _isSavingDraft = true;

    final custName = _customerNameController.text.trim().isNotEmpty
        ? _customerNameController.text.trim()
        : 'Pelanggan Walk-In';
    final custPhone = _customerPhoneController.text.trim();
    final totalAmount = _calculateTotal();

    final draftData = {
      'customer_name': custName,
      'customer_phone': custPhone,
      'total_amount': totalAmount,
      'items_count': totalItems,
      'quantities_json': jsonEncode(_quantities.map((k, v) => MapEntry(k.toString(), v))),
      'cart_order_json': jsonEncode(_cartItemOrder),
      'notes_json': jsonEncode(_notes.map((k, v) => MapEntry(k.toString(), v))),
      'tub_notes_json': jsonEncode(_tubNotes),
      'user_id': _currentUserId,
      'user_name': _currentUserName,
      'created_at': DateTime.now().toIso8601String(),
    };

    try {
      await _databaseHelper.insertOrderDraft(draftData);
      await _loadDraftCount();

      if (!silent) {
        _clearCart();
        _clearCustomer();
        if (mounted) {
          Globals.showSuccessSnackBar('Pesanan "$custName" berhasil disimpan ke Draft Pesanan!');
        }
      }
    } catch (e) {
      if (mounted) {
        Globals.showWarningSnackBar('Gagal menyimpan draft: $e');
      }
    } finally {
      _isSavingDraft = false;
    }
  }

  Future<void> _confirmResetCart() async {
    final totalItems = _calculateTotalItems();
    if (totalItems <= 0) {
      _clearCart();
      _clearCustomer();
      return;
    }

    final custName = _customerNameController.text.trim().isNotEmpty
        ? _customerNameController.text.trim()
        : 'Pelanggan';

    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: const Row(
          children: [
            Icon(Icons.warning_amber_rounded, color: StyleConstants.warningColor, size: 24),
            SizedBox(width: 10),
            Text('Reset Nota Kasir', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w900)),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Nota kasir saat ini memiliki $totalItems item (${formatRp(_calculateTotal())}) untuk $custName.',
              style: const TextStyle(fontSize: 13.5, color: StyleConstants.textBody),
            ),
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: const Color(0xFFEFF6FF),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: const Color(0xFFBFDBFE)),
              ),
              child: const Row(
                children: [
                  Icon(Icons.info_outline_rounded, size: 20, color: Color(0xFF2563EB)),
                  SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      'Anda dapat menyimpan pesanan ini sebagai Draft agar dapat dilanjutkan nanti, atau mengosongkan nota secara permanen.',
                      style: TextStyle(fontSize: 12, color: Color(0xFF1E40AF)),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'cancel'),
            child: const Text('Batal', style: TextStyle(fontWeight: FontWeight.bold, color: StyleConstants.textMuted)),
          ),
          OutlinedButton(
            onPressed: () => Navigator.pop(ctx, 'clear_permanent'),
            style: OutlinedButton.styleFrom(
              foregroundColor: StyleConstants.dangerColor,
              side: const BorderSide(color: StyleConstants.dangerColor),
            ),
            child: const Text('Kosongkan Tanpa Simpan', style: TextStyle(fontWeight: FontWeight.bold)),
          ),
          ElevatedButton.icon(
            onPressed: () => Navigator.pop(ctx, 'save_draft'),
            icon: const Icon(Icons.bookmark_add_rounded, size: 16),
            label: const Text('Simpan ke Draft & Reset', style: TextStyle(fontWeight: FontWeight.bold)),
            style: ElevatedButton.styleFrom(
              backgroundColor: StyleConstants.primaryColor,
              foregroundColor: Colors.white,
            ),
          ),
        ],
      ),
    );

    if (result == 'clear_permanent') {
      _clearCart();
      _clearCustomer();
      if (mounted) {
        Globals.showSuccessSnackBar('Nota kasir berhasil dikosongkan.');
      }
    } else if (result == 'save_draft') {
      await _saveCurrentCartAsDraft();
    }
  }

  Future<void> _resumeDraft(Map<String, dynamic> draft) async {
    final currentItemsCount = _calculateTotalItems();
    if (currentItemsCount > 0) {
      final action = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          title: const Row(
            children: [
              Icon(Icons.help_outline_rounded, color: Color(0xFFF59E0B), size: 24),
              SizedBox(width: 10),
              Text('Keranjang Masih Berisi Item', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w900)),
            ],
          ),
          content: Text(
            'Keranjang kasir saat ini memiliki $currentItemsCount item. Apakah ingin menyimpan pesanan saat ini ke Draft terlebih dahulu sebelum memuat draft "${draft['customer_name']}"?',
            style: const TextStyle(fontSize: 13.5, color: StyleConstants.textBody, height: 1.4),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, 'cancel'),
              child: const Text('Batal', style: TextStyle(fontWeight: FontWeight.bold, color: StyleConstants.textMuted)),
            ),
            OutlinedButton(
              onPressed: () => Navigator.pop(ctx, 'overwrite'),
              style: OutlinedButton.styleFrom(
                foregroundColor: StyleConstants.dangerColor,
                side: const BorderSide(color: StyleConstants.dangerColor),
              ),
              child: const Text('Timpa (Hapus)', style: TextStyle(fontWeight: FontWeight.bold)),
            ),
            ElevatedButton(
              onPressed: () => Navigator.pop(ctx, 'save_and_resume'),
              style: ElevatedButton.styleFrom(
                backgroundColor: StyleConstants.primaryColor,
                foregroundColor: Colors.white,
              ),
              child: const Text('Simpan ke Draft & Muat', style: TextStyle(fontWeight: FontWeight.bold)),
            ),
          ],
        ),
      );

      if (action == null || action == 'cancel') return;
      if (action == 'save_and_resume') {
        await _saveCurrentCartAsDraft(silent: true);
      }
    }

    try {
      final Map<String, dynamic> rawQuantities = jsonDecode(draft['quantities_json'] as String? ?? '{}');
      final List<dynamic> rawCartOrder = jsonDecode(draft['cart_order_json'] as String? ?? '[]');
      final Map<String, dynamic> rawNotes = jsonDecode(draft['notes_json'] as String? ?? '{}');
      final Map<String, dynamic> rawTubNotes = jsonDecode(draft['tub_notes_json'] as String? ?? '{}');

      final Map<int, int> restoredQuantities = {for (var item in _allItems) item.id ?? 0: 0};
      rawQuantities.forEach((key, val) {
        final intId = int.tryParse(key.toString());
        if (intId != null) {
          restoredQuantities[intId] = (val as num).toInt();
        }
      });

      final List<int> restoredCartOrder = rawCartOrder
          .map((e) => int.tryParse(e.toString()))
          .where((e) => e != null)
          .cast<int>()
          .toList();

      final Map<int, String> restoredNotes = {};
      rawNotes.forEach((key, val) {
        final intId = int.tryParse(key.toString());
        if (intId != null && val != null && val.toString().isNotEmpty) {
          restoredNotes[intId] = val.toString();
        }
      });

      final Map<String, String> restoredTubNotes = {};
      rawTubNotes.forEach((key, val) {
        if (val != null && val.toString().isNotEmpty) {
          restoredTubNotes[key.toString()] = val.toString();
        }
      });

      _cleanupTubNodesAndControllers();
      setState(() {
        _selectedCustomerId = null;
        _selectedCustomerLoyalty = null;
        _customerNameController.text = draft['customer_name'] == 'Pelanggan Walk-In' ? '' : (draft['customer_name'] ?? '');
        _customerPhoneController.text = draft['customer_phone'] ?? '';
        _quantities = restoredQuantities;
        _cartItemOrder.clear();
        _cartItemOrder.addAll(restoredCartOrder);
        _notes.clear();
        _notes.addAll(restoredNotes);
        _tubNotes.clear();
        _tubNotes.addAll(restoredTubNotes);
        _cashController.clear();
        _dpController.clear();
        _qrisUrl = null;
        _qrisId = null;
        _claimFreeWash = false;
      });

      if (_customerPhoneController.text.trim().isNotEmpty || _customerNameController.text.trim().isNotEmpty) {
        await _loadCustomers();
        final allCustRows = await _databaseHelper.getAllCustomers();
        if (!mounted) return;
        final foundRow = DatabaseHelper.findCustomerInList(
          allCustRows,
          name: _customerNameController.text.trim(),
          phone: _customerPhoneController.text.trim(),
        );
        if (foundRow != null) {
          _onCustomerSelected(Customer.fromMap(foundRow));
        } else {
          setState(() {
            _selectedCustomerId = null;
            _selectedCustomerLoyalty = null;
            _claimFreeWash = false;
          });
        }
      }

      if (draft['id'] != null) {
        await _databaseHelper.deleteOrderDraft(draft['id'] as int);
      }
      await _loadDraftCount();

      if (mounted) {
        Globals.showSuccessSnackBar('Draft pesanan "${draft['customer_name']}" berhasil dimuat ke kasir!');
      }
    } catch (e) {
      if (mounted) {
        Globals.showWarningSnackBar('Gagal memuat draft: $e');
      }
    }
  }

  Future<void> _showDraftsDialog() async {
    await showDialog(
      context: context,
      barrierDismissible: true,
      builder: (ctx) => _DraftsManagementDialog(
        databaseHelper: _databaseHelper,
        allItems: _allItems,
        onResumeDraft: (draft) {
          Navigator.pop(ctx);
          _resumeDraft(draft);
        },
        onDraftsChanged: _loadDraftCount,
      ),
    );
    _loadDraftCount();
  }

  int _calculateTotal() {
    int total = 0;
    for (var item in _allItems) {
      int qty = _quantities[item.id ?? 0] ?? 0;
      total += qty * item.harga;
    }
    if (_claimFreeWash && _cartHasWashItem) {
      final firstWash = _firstWashItemInCart;
      if (firstWash != null) {
        total -= firstWash.harga;
      }
    }
    return max(0, total);
  }

  int _calculateTotalItems() {
    int total = 0;
    for (var qty in _quantities.values) {
      total += qty;
    }
    return total;
  }

  void _setQuickCash(int amount) {
    if (amount <= 0) {
      _cashController.clear();
    } else {
      final formatted = ThousandsSeparatorInputFormatter.format(amount.toString());
      _cashController.value = TextEditingValue(
        text: formatted,
        selection: TextSelection.collapsed(offset: formatted.length),
      );
    }
  }

  // --- CUSTOMER PICKER MODAL ---
  Future<void> _showCustomerPicker() async {
    await _loadCustomers();
    if (!mounted) return;
    final searchController = TextEditingController();
    List<Customer> filtered = _allCustomers;

    await showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (context, setModalState) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          backgroundColor: Colors.white,
          title: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Row(
                children: [
                  Icon(Icons.people_alt_rounded, color: StyleConstants.primaryColor, size: 22),
                  SizedBox(width: 10),
                  Text('Pilih Pelanggan Laundry', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 16)),
                ],
              ),
              ElevatedButton.icon(
                onPressed: () async {
                  final added = await _quickAddCustomer();
                  if (added != null) {
                    await _loadCustomers();
                    _onCustomerSelected(added);
                    if (ctx.mounted) Navigator.pop(ctx);
                  }
                },
                icon: const Icon(Icons.person_add_rounded, size: 16),
                label: const Text('Tambah Baru', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12)),
                style: ElevatedButton.styleFrom(
                  backgroundColor: StyleConstants.primaryColor,
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                  elevation: 0,
                ),
              ),
            ],
          ),
          content: SizedBox(
            width: 520,
            height: 420,
            child: Column(
              children: [
                TextField(
                  controller: searchController,
                  autofocus: true,
                  decoration: StyleConstants.inputDecoration('Cari Nama Pelanggan atau No. WA...', Icons.search_rounded),
                  onChanged: (val) {
                    setModalState(() {
                      filtered = _allCustomers.where((c) =>
                        c.name.toLowerCase().contains(val.toLowerCase()) ||
                        c.phone.contains(val)).toList();
                    });
                  },
                ),
                const SizedBox(height: 12),
                Expanded(
                  child: filtered.isEmpty
                      ? const Center(
                          child: Text(
                            'Pelanggan tidak ditemukan.',
                            style: TextStyle(color: StyleConstants.textMuted),
                          ),
                        )
                      : ListView.separated(
                          itemCount: filtered.length,
                          separatorBuilder: (_, __) => const Divider(height: 1, color: StyleConstants.borderLight),
                          itemBuilder: (context, index) {
                            final customer = filtered[index];
                            return ListTile(
                              leading: CircleAvatar(
                                backgroundColor: StyleConstants.primaryColor.withValues(alpha: 0.1),
                                child: Text(
                                  customer.name.isNotEmpty ? customer.name[0].toUpperCase() : '?',
                                  style: const TextStyle(color: StyleConstants.primaryColor, fontWeight: FontWeight.bold),
                                ),
                              ),
                              title: Text(customer.name, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13.5)),
                              subtitle: Text(customer.phone, style: const TextStyle(fontSize: 12, color: StyleConstants.textMuted)),
                              trailing: const Icon(Icons.check_circle_outline_rounded, color: StyleConstants.primaryColor, size: 20),
                              onTap: () {
                                _onCustomerSelected(customer);
                                Navigator.pop(ctx);
                              },
                            );
                          },
                        ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Batal', style: TextStyle(color: StyleConstants.textMuted, fontWeight: FontWeight.bold)),
            ),
          ],
        ),
      ),
    );
  }

  Future<Customer?> _quickAddCustomer() async {
    final nameCtrl = TextEditingController();
    final phoneCtrl = TextEditingController();
    List<Customer> liveSuggestions = [];
    bool isExactDuplicate = false;
    String duplicateNameFound = '';
    bool isPhoneDuplicate = false;
    String duplicatePhoneOwner = '';
    Customer? duplicatePhoneCustomer;
    bool isSaving = false;

    final result = await showDialog<dynamic>(
      context: context,
      builder: (dialogCtx) => StatefulBuilder(
        builder: (ctx, setQuickState) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          backgroundColor: Colors.white,
          title: const Row(
            children: [
              Icon(Icons.person_add_rounded, color: StyleConstants.primaryColor, size: 22),
              SizedBox(width: 8),
              Text('Tambah Pelanggan Cepat', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 16)),
            ],
          ),
          content: SizedBox(
            width: 440,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  TextField(
                    controller: nameCtrl,
                    autofocus: true,
                    decoration: StyleConstants.inputDecoration('Nama Pelanggan *', Icons.person_outline_rounded).copyWith(
                      errorText: isExactDuplicate ? 'Nama "$duplicateNameFound" sudah terdaftar!' : null,
                    ),
                    onChanged: (query) {
                      final q = query.trim().toLowerCase();
                      setQuickState(() {
                        if (q.isEmpty) {
                          liveSuggestions = [];
                          isExactDuplicate = false;
                          duplicateNameFound = '';
                        } else {
                          liveSuggestions = _allCustomers.where((c) {
                            final nameMatch = c.name.toLowerCase().contains(q);
                            final phoneMatch = c.phone.contains(q);
                            return nameMatch || phoneMatch;
                          }).take(4).toList();

                          final exact = _allCustomers.firstWhere(
                            (c) => c.name.trim().toLowerCase() == q,
                            orElse: () => Customer(name: '', phone: '', address: '', createdAt: DateTime.now()),
                          );
                          isExactDuplicate = exact.name.isNotEmpty;
                          duplicateNameFound = exact.name;
                        }
                      });
                    },
                  ),
                  // Dropdown / Preview Nama yang Mirip
                  if (liveSuggestions.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    Container(
                      decoration: BoxDecoration(
                        color: const Color(0xFFF8FAFC),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: const Color(0xFFCBD5E1)),
                      ),
                      padding: const EdgeInsets.all(10),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Row(
                            children: [
                              Icon(Icons.search_rounded, size: 14, color: Color(0xFF64748B)),
                              SizedBox(width: 5),
                              Text(
                                'Pelanggan terdaftar yang mirip (klik untuk memilih):',
                                style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: Color(0xFF475569)),
                              ),
                            ],
                          ),
                          const SizedBox(height: 6),
                          ...liveSuggestions.map((existingCust) {
                            final isExact = existingCust.name.trim().toLowerCase() == nameCtrl.text.trim().toLowerCase();
                            return InkWell(
                              onTap: () {
                                Navigator.pop(dialogCtx, existingCust);
                              },
                              borderRadius: BorderRadius.circular(6),
                              child: Container(
                                margin: const EdgeInsets.only(bottom: 4),
                                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                                decoration: BoxDecoration(
                                  color: isExact ? const Color(0xFFEFF6FF) : Colors.white,
                                  borderRadius: BorderRadius.circular(6),
                                  border: Border.all(
                                    color: isExact ? const Color(0xFF3B82F6) : const Color(0xFFE2E8F0),
                                  ),
                                ),
                                child: Row(
                                  children: [
                                    CircleAvatar(
                                      radius: 12,
                                      backgroundColor: isExact ? const Color(0xFF3B82F6) : const Color(0xFFE2E8F0),
                                      child: Icon(
                                        Icons.person,
                                        size: 14,
                                        color: isExact ? Colors.white : const Color(0xFF64748B),
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            existingCust.name,
                                            style: TextStyle(
                                              fontSize: 12.5,
                                              fontWeight: FontWeight.bold,
                                              color: isExact ? const Color(0xFF1D4ED8) : const Color(0xFF0F172A),
                                            ),
                                          ),
                                          Text(
                                            existingCust.phone.isNotEmpty ? existingCust.phone : 'Tanpa No. WhatsApp',
                                            style: const TextStyle(fontSize: 11, color: Color(0xFF64748B)),
                                          ),
                                        ],
                                      ),
                                    ),
                                    Container(
                                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                                      decoration: BoxDecoration(
                                        color: const Color(0xFF2563EB),
                                        borderRadius: BorderRadius.circular(6),
                                      ),
                                      child: const Text(
                                        'Pilih',
                                        style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: Colors.white),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            );
                          }),
                        ],
                      ),
                    ),
                  ],
                  // Inline Duplicate Warning (Tampil di depan, TIDAK KETUTUPAN popup!)
                  if (isExactDuplicate) ...[
                    const SizedBox(height: 8),
                    Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: const Color(0xFFFEF2F2),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: const Color(0xFFFECACA)),
                      ),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Icon(Icons.warning_amber_rounded, color: Color(0xFFDC2626), size: 18),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              'Nama "$duplicateNameFound" sudah ada di database. Klik tombol "Pilih" di atas jika orang yang sama, atau beri nama pembeda (contoh: "$duplicateNameFound 2").',
                              style: const TextStyle(fontSize: 11.5, color: Color(0xFF991B1B), height: 1.35),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                  const SizedBox(height: 12),
                  TextField(
                    controller: phoneCtrl,
                    keyboardType: TextInputType.phone,
                    decoration: StyleConstants.inputDecoration('Nomor WhatsApp *', Icons.phone_rounded, prefixText: '+62 ').copyWith(
                      errorText: isPhoneDuplicate ? 'Nomor ini sudah terdaftar atas nama "$duplicatePhoneOwner"!' : null,
                    ),
                    onChanged: (val) {
                      final formatted = DatabaseHelper.formatPhoneForStorage(val);
                      final norm = DatabaseHelper.normalizePhone(formatted);
                      setQuickState(() {
                        if (norm.isEmpty) {
                          isPhoneDuplicate = false;
                          duplicatePhoneOwner = '';
                          duplicatePhoneCustomer = null;
                        } else {
                          final matched = _allCustomers.where((c) => DatabaseHelper.normalizePhone(c.phone) == norm).toList();
                          if (matched.isNotEmpty) {
                            isPhoneDuplicate = true;
                            duplicatePhoneOwner = matched.first.name;
                            duplicatePhoneCustomer = matched.first;
                          } else {
                            isPhoneDuplicate = false;
                            duplicatePhoneOwner = '';
                            duplicatePhoneCustomer = null;
                          }
                        }
                      });
                    },
                  ),
                  if (isPhoneDuplicate) ...[
                    const SizedBox(height: 8),
                    Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: const Color(0xFFFEF2F2),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: const Color(0xFFFECACA)),
                      ),
                      child: Row(
                        children: [
                          const Icon(Icons.phone_locked_rounded, color: Color(0xFFDC2626), size: 18),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              'Nomor WhatsApp sudah dipakai "$duplicatePhoneOwner". Pilih profil tersebut jika pelanggan yang sama.',
                              style: const TextStyle(fontSize: 11.5, color: Color(0xFF991B1B), height: 1.35),
                            ),
                          ),
                          if (duplicatePhoneCustomer != null) ...[
                            const SizedBox(width: 8),
                            TextButton(
                              onPressed: () => Navigator.pop(dialogCtx, duplicatePhoneCustomer),
                              style: TextButton.styleFrom(
                                backgroundColor: const Color(0xFF2563EB),
                                foregroundColor: Colors.white,
                                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                                minimumSize: Size.zero,
                              ),
                              child: const Text('Pilih', style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold)),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: isSaving ? null : () => Navigator.pop(dialogCtx, null),
              child: const Text('Batal', style: TextStyle(color: StyleConstants.textMuted)),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: StyleConstants.primaryColor,
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                elevation: 0,
              ),
              onPressed: isSaving
                  ? null
                  : () async {
                      final trimmedName = nameCtrl.text.trim();
                      if (trimmedName.isEmpty) {
                        return;
                      }

                      setQuickState(() => isSaving = true);

                      // Cek duplikasi nama pelanggan (case-insensitive)
                      final isDuplicate = await _databaseHelper.checkIfCustomerNameExists(trimmedName);
                      if (!ctx.mounted) return;
                      if (isDuplicate) {
                        setQuickState(() {
                          isSaving = false;
                          isExactDuplicate = true;
                          duplicateNameFound = trimmedName;
                        });
                        return;
                      }

                      // Cek duplikasi nomor HP pelanggan (anti-collision)
                      final candidatePhone = DatabaseHelper.formatPhoneForStorage(phoneCtrl.text);
                      if (DatabaseHelper.normalizePhone(candidatePhone).isNotEmpty) {
                        final existingOwner = await _databaseHelper.getCustomerByPhone(candidatePhone);
                        if (!ctx.mounted) return;
                        if (existingOwner != null) {
                          final ownerCust = Customer.fromMap(existingOwner);
                          setQuickState(() {
                            isSaving = false;
                            isPhoneDuplicate = true;
                            duplicatePhoneOwner = ownerCust.name;
                            duplicatePhoneCustomer = ownerCust;
                          });
                          return;
                        }
                      }

                      if (dialogCtx.mounted) {
                        Navigator.pop(dialogCtx, true);
                      }
                    },
              child: const Text('Simpan Data Baru', style: TextStyle(fontWeight: FontWeight.bold)),
            ),
          ],
        ),
      ),
    );

    // If an existing customer was selected from the live preview:
    if (result is Customer) {
      return result;
    }

    if (result == true) {
      final phone = DatabaseHelper.formatPhoneForStorage(phoneCtrl.text);
      final newCust = Customer(
        name: nameCtrl.text.trim(),
        phone: phone,
        address: '',
        createdAt: DateTime.now(),
      );
      final id = await _databaseHelper.insertCustomer(newCust.toMap());
      return newCust.copyWith(id: id);
    }
    return null;
  }

  void _showNoteDialog(int itemId, String itemName) {
    final controller = TextEditingController(text: _notes[itemId] ?? '');
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        backgroundColor: Colors.white,
        title: Text('Catatan Khusus: $itemName', style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 15)),
        content: SizedBox(
          width: 380,
          child: TextField(
            controller: controller,
            decoration: StyleConstants.inputDecoration(
              'Instruksi Khusus',
              Icons.note_alt_outlined,
              hintText: 'Misal: Pisahkan pakaian putih, parfum ekstra...',
            ),
            maxLines: 3,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Batal', style: TextStyle(color: StyleConstants.textMuted)),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: StyleConstants.primaryColor,
              foregroundColor: Colors.white,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
            ),
            onPressed: () {
              setState(() {
                _notes[itemId] = controller.text.trim();
              });
              Navigator.pop(ctx);
            },
            child: const Text('Simpan Catatan', style: TextStyle(fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    );
  }

  // =========================================================
  // INTEGRATED DIRECT CHECKOUT & PAYMENT ENGINE
  // =========================================================
  Future<void> _processAllInOneCheckout() async {
    if (_isSubmitting || _hasCompletedCheckout) return;
    // Anti-exploit guard: enforce loyalty validity immediately before checkout calculation
    _syncLoyaltyClaimState();

    final total = _calculateTotal();
    final totalItems = _calculateTotalItems();

    if (totalItems <= 0 || total < 0) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Pilih minimal 1 paket layanan cucian terlebih dahulu!'), backgroundColor: StyleConstants.warningColor),
      );
      return;
    }

    if (_customerNameController.text.trim().isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Harap pilih atau isi nama pelanggan terlebih dahulu!'), backgroundColor: StyleConstants.warningColor),
      );
      return;
    }

    bool isPaidFlag = false;
    int paidAmount = 0;
    String paymentMethodName = 'Tunai';

    if (_selectedPaymentTab == 'cash') {
      if (total > 0 && _cashReceived < total) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Uang tunai yang diterima kurang dari total tagihan!'), backgroundColor: StyleConstants.warningColor),
        );
        return;
      }
      isPaidFlag = true;
      paidAmount = total;
      paymentMethodName = total == 0 ? 'Gratis (Klaim Kupon)' : 'Tunai / Cash';
    } else if (_selectedPaymentTab == 'tempo') {
      if (_tempoSubMode == 'dp') {
        if (_dpAmount <= 0 || _dpAmount >= total) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Jumlah DP harus lebih dari Rp 0 dan kurang dari total tagihan!'), backgroundColor: StyleConstants.warningColor),
          );
          return;
        }
        isPaidFlag = false;
        paidAmount = _dpAmount;
        paymentMethodName = 'Tunai (DP)';
      } else {
        isPaidFlag = false;
        paidAmount = 0;
        paymentMethodName = 'Belum Lunas';
      }
    } else if (_selectedPaymentTab == 'qris') {
      isPaidFlag = true;
      paidAmount = total;
      paymentMethodName = 'QRIS Dinamis';
    }

    _qrisTimer?.cancel();
    _isSubmitting = true;
    setState(() => _isSubmitting = true);

    try {
      final prefs = await SharedPreferences.getInstance();
      final userId = prefs.getInt('user_id');

      bool freeApplied = false;
      final List<OrderItem> orderItems = [];

      final cartItemsList = _cartItemOrder
          .map((id) => _allItems.firstWhere((it) => it.id == id, orElse: () => _allItems.first))
          .where((it) => (_quantities[it.id ?? 0] ?? 0) > 0)
          .toList();

      for (var it in cartItemsList) {
        final qty = _quantities[it.id ?? 0] ?? 0;
        if (qty <= 0) continue;

        final m = (it.machineType ?? '').toLowerCase();
        final n = it.nama.toLowerCase();
        final bool isPaket = m == 'paket_cuci_kering';
        final isIron = m == 'gosok' || m == 'iron' || n.contains('gosok') || n.contains('setrika') || n.contains('iron') || n.contains('lipat') || it.type == TransactionType.iron;
        final isDry = m == 'pengering' || n.contains('kering') || n.contains('dry') || n.contains('pengering');
        final isWash = (m == 'cuci' || n.contains('cuci') || n.contains('wash') || n.contains('basah')) && !n.contains('kering saja') && !isIron && !isPaket;
        final isMachine = isWash || isDry || isPaket;

        // Collect per-tub notes for this item
        final List<String> itemTubNotes = [];
        for (int i = 0; i < qty; i++) {
          itemTubNotes.add(_getTubNote(it.id ?? 0, i));
        }

        if (_claimFreeWash && isWash && !freeApplied) {
          freeApplied = true;
          // Item pertama cuci digratiskan (Rp 0)
          final firstTubWeight = itemTubNotes.isNotEmpty ? itemTubNotes[0] : '';
          final freeNote = TubNoteHelper.formatTubNotes(
            weights: [firstTubWeight],
            startIndex: 1,
            generalNote: _notes[it.id ?? 0]?.isNotEmpty == true
                ? 'Cuci Gratis (Kupon) • ${_notes[it.id ?? 0]}'
                : 'Cuci Gratis (Kupon)',
            prefix: 'Cuci',
          );

          orderItems.add(OrderItem(
            itemName: '${it.nama} (Gratis)',
            quantity: 1,
            price: 0,
            note: freeNote,
            machineType: 'cuci',
            itemId: it.id ?? 1,
            earnLoyalty: false,
          ));

          if (qty > 1) {
            final remainingWeights = itemTubNotes.sublist(1);
            final remainingNote = TubNoteHelper.formatTubNotes(
              weights: remainingWeights,
              startIndex: 2,
              generalNote: _notes[it.id ?? 0],
              prefix: 'Cuci',
            );

            orderItems.add(OrderItem(
              itemName: it.nama,
              quantity: qty - 1,
              price: it.harga,
              note: remainingNote,
              machineType: it.machineType ?? (isWash ? 'cuci' : (isDry ? 'pengering' : (isIron ? 'gosok' : 'toko'))),
              itemId: it.id ?? 1,
              earnLoyalty: it.earnLoyalty,
            ));
          }
        } else {
          final String prefix = (isWash || isPaket) ? 'Cuci' : (isDry ? 'Kering' : 'Item');
          final itemNote = isMachine
              ? TubNoteHelper.formatTubNotes(
                  weights: itemTubNotes,
                  startIndex: 1,
                  generalNote: _notes[it.id ?? 0],
                  prefix: prefix,
                )
              : (_notes[it.id ?? 0] ?? '');

          orderItems.add(OrderItem(
            itemName: it.nama,
            quantity: qty,
            price: it.harga,
            note: itemNote,
            machineType: it.machineType ?? (isWash ? 'cuci' : (isDry ? 'pengering' : (isIron ? 'gosok' : 'toko'))),
            itemId: it.id ?? 1,
            earnLoyalty: it.earnLoyalty,
          ));
        }
      }

      final int lifetimeWashCount = (_selectedCustomerLoyalty?['wash_count_lifetime'] as num?)?.toInt() ?? 0;
      final int effectiveCashReceived = _selectedPaymentTab == 'cash'
          ? _cashReceived
          : (_selectedPaymentTab == 'tempo' && _tempoSubMode == 'dp' ? _dpAmount : 0);
      final int effectiveChange = (_selectedPaymentTab == 'cash' && _cashReceived >= total)
          ? (_cashReceived - total)
          : 0;

      final order = Order(
        customerId: _selectedCustomerId,
        customerName: _customerNameController.text.trim(),
        customerPhone: _customerPhoneController.text.trim(),
        orderDate: DateTime.now(),
        status: 'Proses',
        isPaid: isPaidFlag,
        totalAmount: total,
        paidAmount: paidAmount,
        paymentMethod: paymentMethodName,
        cashReceived: effectiveCashReceived,
        changeAmount: effectiveChange,
        items: orderItems,
        userId: userId ?? 1,
        qrisUrl: _selectedPaymentTab == 'qris' ? _qrisUrl : null,
        qrisId: _selectedPaymentTab == 'qris' ? _qrisId : null,
        qrisStatus: _selectedPaymentTab == 'qris' ? 'settlement' : 'pending',
        paymentTimestamp: DateTime.now(),
        loyaltyClaimed: _claimFreeWash,
        stampsUsed: _claimFreeWash ? _loyaltyThreshold : 0,
        washSequence: lifetimeWashCount + 1,
        clientOrderId: _activeClientOrderId ??=
            'pos-${DateTime.now().microsecondsSinceEpoch}-${userId ?? 1}-$total',
      );

      final orderId = await _databaseHelper.insertOrder(order, deductStock: true);
      _hasCompletedCheckout = true;
      _qrisCheckoutHandled = true;
      _qrisTimer?.cancel();
      final finalOrder = (await _databaseHelper.getOrder(orderId)) ?? order.copyWith(id: orderId);

      // Send WhatsApp Receipt if option enabled
      if (_shouldSendWa) {
        _sendWaReceipt(finalOrder, paymentMethodName, paidAmount);
      }

      if (mounted) {
        Navigator.of(context).pushReplacement(
          MaterialPageRoute(
            builder: (context) => ReceiptScreen(
              order: finalOrder,
              isPaid: isPaidFlag,
              paymentMethod: paymentMethodName,
              paidAmount: paidAmount,
              autoPrint: _shouldPrintReceipt,
            ),
          ),
        );
      }
    } catch (e) {
      if (!_hasCompletedCheckout && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Gagal memproses transaksi: $e'), backgroundColor: StyleConstants.dangerColor),
        );
      }
    } finally {
      if (!_hasCompletedCheckout) {
        _isSubmitting = false;
        if (mounted) setState(() => _isSubmitting = false);
      }
    }
  }

  // --- QRIS LIVE GENERATOR ---
  Future<void> _generateQrisBarcode() async {
    if (_isGeneratingQris || _isSubmitting || _hasCompletedCheckout) return;
    final total = _calculateTotal();
    if (total <= 0) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Tambahkan item cucian terlebih dahulu!'), backgroundColor: StyleConstants.warningColor),
      );
      return;
    }

    setState(() {
      _isGeneratingQris = true;
      _qrisError = null;
    });

    try {
      final timestamp = DateTime.now().millisecondsSinceEpoch;
      final orderId = 'QRIS-POS-$timestamp';

      final response = await MidtransService.createQRISTransaction(
        orderId: orderId,
        amount: total.toDouble(),
        customerName: _customerNameController.text.isNotEmpty ? _customerNameController.text : 'Pelanggan Laundry',
        overrideServerKey: _midtransServerKey,
      );

      if (response['success'] != true) {
        setState(() {
          _qrisError = response['message']?.toString() ?? 'Gagal membuat QRIS';
          _isGeneratingQris = false;
        });
        return;
      }

      final qrisData = response['qris_url'] ?? response['qr_code_url'];
      if (qrisData == null || qrisData.toString().isEmpty) {
        setState(() {
          _qrisError = 'QR Code tidak ditemukan dalam respon';
          _isGeneratingQris = false;
        });
        return;
      }

      _qrisCheckoutHandled = false;
      _isPollingQrisInFlight = false;
      setState(() {
        _qrisUrl = qrisData.toString();
        _qrisId = orderId;
        _lastQrisStatus = response['transaction_status'];
        _isGeneratingQris = false;
      });

      _startQrisPolling(orderId);

      // Automatically display large high-impact QRIS modal
      if (mounted) {
        _showLargeQrisModal(orderId, qrisData.toString(), total);
      }
    } catch (e) {
      setState(() {
        _qrisError = e.toString();
        _isGeneratingQris = false;
      });
    }
  }

  Future<void> _saveOrderAsDeferredQris() async {
    if (_isSubmitting || _hasCompletedCheckout || _qrisCheckoutHandled) return;
    final total = _calculateTotal();
    final totalItems = _calculateTotalItems();

    if (totalItems <= 0 || total <= 0) return;

    if (_customerNameController.text.trim().isEmpty) {
      Globals.showWarningSnackBar('Harap pilih atau isi nama pelanggan terlebih dahulu!');
      return;
    }

    _qrisTimer?.cancel();
    _qrisCheckoutHandled = true;
    _isSubmitting = true;
    setState(() => _isSubmitting = true);

    try {
      final prefs = await SharedPreferences.getInstance();
      final userId = prefs.getInt('user_id');

      bool freeApplied = false;
      final List<OrderItem> orderItems = [];

      final cartItemsList = _cartItemOrder
          .map((id) => _allItems.firstWhere((it) => it.id == id, orElse: () => _allItems.first))
          .where((it) => (_quantities[it.id ?? 0] ?? 0) > 0)
          .toList();

      for (var it in cartItemsList) {
        final qty = _quantities[it.id ?? 0] ?? 0;
        if (qty <= 0) continue;

        final m = (it.machineType ?? '').toLowerCase();
        final n = it.nama.toLowerCase();
        final bool isPaket = m == 'paket_cuci_kering';
        final isWash = _isWashCatalogItem(it, includePaket: false);
        final isDry = m == 'pengering' || (m.isEmpty && (n.contains('kering') || n.contains('dry')));
        final isMachine = isWash || isDry || isPaket;

        // Collect per-tub notes for this item
        final List<String> itemTubNotes = [];
        for (int i = 0; i < qty; i++) {
          itemTubNotes.add(_getTubNote(it.id ?? 0, i));
        }

        if (_claimFreeWash && isWash && !freeApplied) {
          freeApplied = true;
          final firstTubWeight = itemTubNotes.isNotEmpty ? itemTubNotes[0] : '';
          final freeNote = TubNoteHelper.formatTubNotes(
            weights: [firstTubWeight],
            startIndex: 1,
            generalNote: _notes[it.id ?? 0],
            prefix: 'Cuci',
          );
          orderItems.add(OrderItem(
            itemName: '${it.nama} (Gratis)',
            quantity: 1,
            price: 0,
            note: freeNote,
            machineType: 'cuci',
            itemId: it.id ?? 1,
            earnLoyalty: false,
          ));

          final remainingQty = qty - 1;
          if (remainingQty > 0) {
            final remainingWeights = itemTubNotes.length > 1 ? itemTubNotes.sublist(1) : <String>[];
            final normalNote = TubNoteHelper.formatTubNotes(
              weights: remainingWeights,
              startIndex: 2,
              generalNote: _notes[it.id ?? 0],
              prefix: 'Cuci',
            );
            orderItems.add(OrderItem(
              itemName: it.nama,
              quantity: remainingQty,
              price: it.harga,
              note: normalNote,
              machineType: 'cuci',
              itemId: it.id ?? 1,
              earnLoyalty: it.earnLoyalty,
            ));
          }
        } else {
          final prefix = (isWash || isPaket) ? 'Cuci' : (isDry ? 'Kering' : 'Item');
          final String itemNote = isMachine
              ? TubNoteHelper.formatTubNotes(
                  weights: itemTubNotes,
                  startIndex: 1,
                  generalNote: _notes[it.id ?? 0],
                  prefix: prefix,
                )
              : (_notes[it.id ?? 0] ?? '');

          orderItems.add(OrderItem(
            itemName: it.nama,
            quantity: qty,
            price: it.harga,
            note: itemNote,
            machineType: it.machineType ?? (isWash ? 'cuci' : (isDry ? 'pengering' : 'toko')),
            itemId: it.id ?? 1,
            earnLoyalty: it.earnLoyalty,
          ));
        }
      }

      final int lifetimeWashCount = (_selectedCustomerLoyalty?['wash_count_lifetime'] as num?)?.toInt() ?? 0;
      final now = DateTime.now();

      final order = Order(
        customerId: _selectedCustomerId,
        customerName: _customerNameController.text.trim(),
        customerPhone: _customerPhoneController.text.trim(),
        orderDate: now,
        totalAmount: total,
        status: 'Proses',
        isPaid: false,
        paidAmount: 0,
        paymentMethod: 'QRIS Dinamis (Tertunda)',
        items: orderItems,
        userId: userId ?? 1,
        qrisUrl: _qrisUrl,
        qrisId: _qrisId,
        qrisCreatedAt: now,
        qrisStatus: 'pending',
        paymentTimestamp: null,
        loyaltyClaimed: _claimFreeWash,
        stampsUsed: _claimFreeWash ? _loyaltyThreshold : 0,
        washSequence: lifetimeWashCount + 1,
        clientOrderId: _activeClientOrderId ??=
            'pos-def-${DateTime.now().microsecondsSinceEpoch}-${userId ?? 1}-$total',
      );

      final orderId = await _databaseHelper.insertOrder(order, deductStock: true);
      final finalOrder = (await _databaseHelper.getOrder(orderId)) ?? order.copyWith(id: orderId);

      // Send WhatsApp Receipt indicating pending QRIS
      _sendWaReceipt(finalOrder, 'QRIS Dinamis (Tertunda)', 0);

      Globals.showSuccessSnackBar(
        'Transaksi #${finalOrder.id} (${finalOrder.customerName}) disimpan sebagai QRIS Tertunda. Sistem akan otomatis memverifikasi status pembayaran di latar belakang.',
      );

      _qrisUrl = null;
      _qrisId = null;
      _activeClientOrderId = null;
      _qrisCheckoutHandled = false;
      _clearCart();
    } catch (e) {
      _qrisCheckoutHandled = false;
      Globals.showWarningSnackBar('Gagal menyimpan transaksi: $e');
    } finally {
      _isSubmitting = false;
      if (mounted) setState(() => _isSubmitting = false);
    }
  }

  Future<void> _showLargeQrisModal(String orderId, String qrisData, int total) async {
    final DateTime createdAt = DateTime.now();
    final DateTime expireAt = createdAt.add(const Duration(hours: 24));
    Timer? localTicker;

    await showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (dialogContext, setDialogState) {
            localTicker ??= Timer.periodic(const Duration(seconds: 1), (_) {
              if (dialogContext.mounted) setDialogState(() {});
            });

            final now = DateTime.now();
            final remaining = expireAt.difference(now);
            final hours = remaining.inHours.clamp(0, 24);
            final minutes = (remaining.inMinutes % 60).clamp(0, 59);
            final seconds = (remaining.inSeconds % 60).clamp(0, 59);
            final countdownStr = '${hours.toString().padLeft(2, "0")}:${minutes.toString().padLeft(2, "0")}:${seconds.toString().padLeft(2, "0")}';

            return Dialog(
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
              elevation: 20,
              backgroundColor: Colors.white,
              child: Container(
                width: 480,
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    // Top Ribbon
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Row(
                          children: [
                            Container(
                              padding: const EdgeInsets.all(8),
                              decoration: BoxDecoration(
                                color: StyleConstants.primaryColor.withValues(alpha: 0.1),
                                borderRadius: BorderRadius.circular(10),
                              ),
                              child: const Icon(Icons.qr_code_2_rounded, color: StyleConstants.primaryColor, size: 22),
                            ),
                            const SizedBox(width: 10),
                            const Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'QRIS Dinamis Otomatis',
                                  style: TextStyle(fontWeight: FontWeight.w900, fontSize: 16, color: StyleConstants.textHeading),
                                ),
                                Text(
                                  'BCA, Mandiri, GoPay, OVO, Dana, ShopeePay',
                                  style: TextStyle(fontSize: 11, color: StyleConstants.textMuted),
                                ),
                              ],
                            ),
                          ],
                        ),
                        IconButton(
                          icon: const Icon(Icons.close_rounded, color: StyleConstants.textMuted),
                          onPressed: () {
                            _qrisTimer?.cancel();
                            localTicker?.cancel();
                            setState(() {
                              _qrisId = null;
                              _qrisUrl = null;
                              _lastQrisStatus = null;
                            });
                            Navigator.pop(ctx);
                          },
                        ),
                      ],
                    ),
                    const SizedBox(height: 16),

                    // Customer & Total Summary Pill
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                      decoration: BoxDecoration(
                        color: const Color(0xFFF8FAFC),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: StyleConstants.borderLight),
                      ),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Text('Pelanggan:', style: TextStyle(fontSize: 11, color: StyleConstants.textMuted)),
                              Text(
                                _customerNameController.text.isNotEmpty ? _customerNameController.text : 'Pelanggan',
                                style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 13.5, color: StyleConstants.textHeading),
                              ),
                            ],
                          ),
                          Column(
                            crossAxisAlignment: CrossAxisAlignment.end,
                            children: [
                              const Text('Total Tagihan:', style: TextStyle(fontSize: 11, color: StyleConstants.textMuted)),
                              Text(
                                formatRp(total),
                                style: StyleConstants.tabularNumbers(
                                  fontSize: 18,
                                  fontWeight: FontWeight.w900,
                                  color: StyleConstants.primaryColor,
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 18),

                    // LARGE QRIS CODE CONTAINER (240x240)
                    Container(
                      padding: const EdgeInsets.all(16),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(color: StyleConstants.borderLight, width: 2),
                        boxShadow: [
                          BoxShadow(
                            color: const Color(0xFF0F172A).withValues(alpha: 0.06),
                            blurRadius: 16,
                            offset: const Offset(0, 6),
                          ),
                        ],
                      ),
                      child: QrImageView(
                        data: qrisData,
                        version: QrVersions.auto,
                        size: 240,
                        backgroundColor: Colors.white,
                      ),
                    ),
                    const SizedBox(height: 14),

                    // 24H Countdown & Live Status Indicator
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                      decoration: BoxDecoration(
                        color: const Color(0xFFEFF6FF),
                        borderRadius: BorderRadius.circular(20),
                        border: Border.all(color: const Color(0xFFBFDBFE)),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(Icons.timer_outlined, size: 14, color: Color(0xFF1D4ED8)),
                          const SizedBox(width: 6),
                          Text(
                            'Berlaku 24 Jam: sisa $countdownStr',
                            style: const TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w800,
                              color: Color(0xFF1D4ED8),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        const SizedBox(
                          width: 10,
                          height: 10,
                          child: CircularProgressIndicator(strokeWidth: 2, color: StyleConstants.warningColor),
                        ),
                        const SizedBox(width: 8),
                        Text(
                          'Status: ${_lastQrisStatus ?? "Menunggu Pembayaran (Auto-check 3s)..."}',
                          style: const TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                            color: Color(0xFFB45309),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 20),

                    // Action Buttons
                    Row(
                      children: [
                        // Button: Tunda / Lewati (Simpan Belum Bayar)
                        Expanded(
                          child: ElevatedButton.icon(
                            onPressed: (_isSubmitting || _qrisCheckoutHandled || _isManualCheckingQris)
                                ? null
                                : () async {
                                    _qrisTimer?.cancel();
                                    localTicker?.cancel();
                                    Navigator.pop(ctx);
                                    await _saveOrderAsDeferredQris();
                                  },
                            icon: const Icon(Icons.schedule_send_rounded, size: 16),
                            label: const Text(
                              'Tunda Bayar (Lewati)',
                              style: TextStyle(fontWeight: FontWeight.w800, fontSize: 12.5),
                            ),
                            style: ElevatedButton.styleFrom(
                              backgroundColor: const Color(0xFFD97706), // Amber
                              foregroundColor: Colors.white,
                              padding: const EdgeInsets.symmetric(vertical: 13),
                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                              elevation: 0,
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),

                        // Button: Cek Status Sekarang
                        Expanded(
                          child: OutlinedButton.icon(
                            onPressed: (_isManualCheckingQris || _isSubmitting || _qrisCheckoutHandled)
                                ? null
                                : () async {
                                    _isManualCheckingQris = true;
                                    if (dialogContext.mounted) {
                                      setDialogState(() => _lastQrisStatus = 'Memeriksa...');
                                    }
                                    try {
                                      final status = await MidtransService.checkTransactionStatus(
                                        orderId,
                                        overrideServerKey: _midtransServerKey,
                                      );
                                      if (!mounted || !dialogContext.mounted || _qrisCheckoutHandled || _qrisId != orderId) {
                                        return;
                                      }
                                      final st = status['transaction_status']?.toString();
                                      setDialogState(() => _lastQrisStatus = st);

                                      if (st == 'settlement' || st == 'capture') {
                                        _qrisCheckoutHandled = true;
                                        _qrisTimer?.cancel();
                                        localTicker?.cancel();
                                        Navigator.pop(ctx);
                                        _processAllInOneCheckout();
                                      } else {
                                        Globals.showWarningSnackBar('Status transaksi: ${st ?? "Belum ada pembayaran"}');
                                      }
                                    } catch (e) {
                                      Globals.showWarningSnackBar('Gagal memeriksa status: $e');
                                    } finally {
                                      _isManualCheckingQris = false;
                                      if (dialogContext.mounted) setDialogState(() {});
                                    }
                                  },
                            icon: const Icon(Icons.refresh_rounded, size: 16, color: StyleConstants.primaryColor),
                            label: const Text(
                              'Cek Status',
                              style: TextStyle(fontWeight: FontWeight.w800, fontSize: 12.5, color: StyleConstants.primaryColor),
                            ),
                            style: OutlinedButton.styleFrom(
                              side: const BorderSide(color: StyleConstants.primaryColor),
                              padding: const EdgeInsets.symmetric(vertical: 13),
                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );

    localTicker?.cancel();
  }

  void _startQrisPolling(String orderId) {
    _qrisTimer?.cancel();
    _qrisTimer = Timer.periodic(const Duration(seconds: 3), (timer) async {
      if (!timer.isActive ||
          _isPollingQrisInFlight ||
          _isManualCheckingQris ||
          _qrisCheckoutHandled ||
          _isSubmitting ||
          _hasCompletedCheckout ||
          _selectedPaymentTab != 'qris' ||
          _qrisId != orderId) {
        return;
      }
      _isPollingQrisInFlight = true;
      try {
        final status = await MidtransService.checkTransactionStatus(
          orderId,
          overrideServerKey: _midtransServerKey,
        );

        if (!mounted ||
            !timer.isActive ||
            _qrisCheckoutHandled ||
            _isSubmitting ||
            _hasCompletedCheckout ||
            _selectedPaymentTab != 'qris' ||
            _qrisId != orderId) {
          return;
        }

        final st = status['transaction_status']?.toString();
        setState(() => _lastQrisStatus = st);

        if (st == 'settlement' || st == 'capture') {
          _qrisCheckoutHandled = true;
          _qrisTimer?.cancel();
          if (Navigator.canPop(context)) {
            Navigator.pop(context); // Close QRIS modal if open
          }
          _processAllInOneCheckout();
        }
      } catch (_) {
      } finally {
        _isPollingQrisInFlight = false;
      }
    });
  }

  // --- WHATSAPP RECEIPT DISPATCH ENGINE ---
  Future<void> _sendWaReceipt(Order finalOrder, String mode, int paidAmount) async {
    if (finalOrder.customerPhone == null || finalOrder.customerPhone!.trim().isEmpty) return;

    final phone = finalOrder.customerPhone!.trim();
    final name = finalOrder.customerName;
    final orderId = finalOrder.id;
    final d = finalOrder.orderDate;
    final dateStr = '${d.day.toString().padLeft(2, '0')}/${d.month.toString().padLeft(2, '0')}/${d.year}';

    final prefs = await SharedPreferences.getInstance();
    final bizName = prefs.getString('biz_name')?.trim();
    final displayBizName = (bizName != null && bizName.isNotEmpty) ? bizName : 'Smart Laundry';

    String? customerKuponStr;
    if (_loyaltyEnabled) {
      int activeKuponCalc = 0;
      int threshold = _loyaltyThreshold;
      try {
        final stats = await _databaseHelper.getCustomerFullStats(
          customerId: finalOrder.customerId,
          name: finalOrder.customerName,
          phone: finalOrder.customerPhone,
        );
        activeKuponCalc = (stats['wash_count_active'] as num?)?.toInt() ?? 0;
        threshold = (stats['loyalty_threshold'] as num?)?.toInt() ?? _loyaltyThreshold;
      } catch (_) {
        activeKuponCalc = (_selectedCustomerLoyalty?['wash_count_active'] as num?)?.toInt() ?? 0;
      }

      final bool canClaimLoyalty = activeKuponCalc >= threshold && threshold > 0;
      customerKuponStr = canClaimLoyalty
          ? '$activeKuponCalc / $threshold (Kamu bisa claim gratis cuci)'
          : '$activeKuponCalc / $threshold';
    }

    final template = WaReceiptHelper.getActiveTemplate(prefs);
    final message = WaReceiptHelper.formatReceiptMessage(
      template: template,
      storeName: displayBizName,
      customerName: name,
      orderId: orderId,
      orderDateFormatted: dateStr,
      items: finalOrder.items,
      totalAmount: finalOrder.totalAmount,
      paidAmount: paidAmount,
      isPaid: finalOrder.isPaid,
      customerKuponStr: customerKuponStr,
      cashReceived: finalOrder.cashReceived,
      changeAmount: finalOrder.changeAmount,
    );

    try {
      await MachineStatusService.instance.sendCustomWa(
        phone: phone,
        message: message,
      );
    } catch (_) {}
  }

  // =========================================================
  // MAIN VIEW: INTEGRATED SPLIT WORKSTATION (58% : 42%)
  // =========================================================
  @override
  Widget build(BuildContext context) {
    final total = _calculateTotal();
    final totalItems = _calculateTotalItems();

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () => Navigator.pop(context),
      },
      child: Focus(
        autofocus: true,
        child: Scaffold(
          backgroundColor: const Color(0xFFF1F5F9), // Slate 100 Workbench Ground
          body: _isLoading
              ? const Center(child: CircularProgressIndicator())
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // Top Universal Header Bar
                    _buildPosHeader(),

                    // Main 2-Container Workspace (58% : 42%)
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.all(14.0),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            // =========================================================
                            // CONTAINER KIRI: KATALOG PRODUK BERAKSEN WARNA (58%)
                            // =========================================================
                            Expanded(
                              flex: 58,
                              child: Container(
                                decoration: BoxDecoration(
                                  color: Colors.white,
                                  borderRadius: BorderRadius.circular(16),
                                  border: Border.all(color: StyleConstants.borderLight),
                                  boxShadow: [
                                    BoxShadow(
                                      color: const Color(0xFF0F172A).withValues(alpha: 0.04),
                                      blurRadius: 12,
                                      offset: const Offset(0, 4),
                                    ),
                                  ],
                                ),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.stretch,
                                  children: [
                                    // Catalog Header Ribbon
                                    Container(
                                      padding: const EdgeInsets.fromLTRB(20, 16, 20, 14),
                                      decoration: const BoxDecoration(
                                        color: Color(0xFFF8FAFC),
                                        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
                                        border: Border(bottom: BorderSide(color: StyleConstants.borderLight)),
                                      ),
                                      child: Column(
                                        crossAxisAlignment: CrossAxisAlignment.stretch,
                                        children: [
                                          Row(
                                            children: [
                                              Container(
                                                padding: const EdgeInsets.all(8),
                                                decoration: BoxDecoration(
                                                  color: StyleConstants.primaryColor.withValues(alpha: 0.1),
                                                  borderRadius: BorderRadius.circular(10),
                                                ),
                                                child: const Icon(Icons.grid_view_rounded, size: 20, color: StyleConstants.primaryColor),
                                              ),
                                              const SizedBox(width: 12),
                                              const Expanded(
                                                child: Column(
                                                  crossAxisAlignment: CrossAxisAlignment.start,
                                                  children: [
                                                    Text(
                                                      'Katalog Layanan & Produk Laundry',
                                                      style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w900, color: StyleConstants.textHeading),
                                                      overflow: TextOverflow.ellipsis,
                                                    ),
                                                    SizedBox(height: 2),
                                                    Text(
                                                      'Pilih paket cuci, pengering, dan produk toko untuk nota transaksi',
                                                      style: TextStyle(fontSize: 12, color: StyleConstants.textMuted),
                                                      overflow: TextOverflow.ellipsis,
                                                    ),
                                                  ],
                                                ),
                                              ),
                                              const SizedBox(width: 8),
                                              Container(
                                                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                                                decoration: BoxDecoration(
                                                  color: const Color(0xFFE2E8F0),
                                                  borderRadius: BorderRadius.circular(20),
                                                ),
                                                child: Text(
                                                  '${_filteredItems.length} Item',
                                                  style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w900, color: StyleConstants.textHeading),
                                                ),
                                              ),
                                            ],
                                          ),
                                          const SizedBox(height: 14),
                                          // Segment Filter Chips
                                          SingleChildScrollView(
                                            scrollDirection: Axis.horizontal,
                                            child: Row(
                                              children: [
                                                _buildCategoryChip('semua', 'Semua (${_allItems.length})', Icons.dashboard_outlined),
                                                if (_paketCount > 0) ...[
                                                  const SizedBox(width: 8),
                                                  _buildCategoryChip('paket', 'Paket ($_paketCount)', Icons.auto_awesome_outlined),
                                                ],
                                                const SizedBox(width: 8),
                                                _buildCategoryChip('cuci', 'Cuci ($_cuciCount)', Icons.local_laundry_service_outlined),
                                                const SizedBox(width: 8),
                                                _buildCategoryChip('pengering', 'Pengering ($_pengeringCount)', Icons.wb_sunny_outlined),
                                                const SizedBox(width: 8),
                                                _buildCategoryChip('toko', 'Produk Toko ($_tokoCount)', Icons.shopping_bag_outlined),
                                                if (_gosokCount > 0) ...[
                                                  const SizedBox(width: 8),
                                                  _buildCategoryChip('gosok', 'Setrika ($_gosokCount)', Icons.iron_outlined),
                                                ],
                                              ],
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),

                                    // Catalog Grid (grouped by sub-sections on "Semua" tab)
                                    Expanded(
                                      child: _filteredItems.isEmpty
                                          ? Center(
                                              child: Column(
                                                mainAxisAlignment: MainAxisAlignment.center,
                                                children: [
                                                  Container(
                                                    padding: const EdgeInsets.all(16),
                                                    decoration: const BoxDecoration(
                                                      color: Color(0xFFF8FAFC),
                                                      shape: BoxShape.circle,
                                                    ),
                                                    child: Icon(Icons.inventory_2_outlined, size: 40, color: Colors.grey[300]),
                                                  ),
                                                  const SizedBox(height: 12),
                                                  const Text(
                                                    'Tidak ada layanan yang sesuai pencarian.',
                                                    style: TextStyle(color: StyleConstants.textMuted, fontSize: 13, fontWeight: FontWeight.w700),
                                                  ),
                                                ],
                                              ),
                                            )
                                          : _buildCatalogContent(),
                                    ),
                                  ],
                                ),
                              ),
                            ),

                            const SizedBox(width: 14),

                            // =========================================================
                            // CONTAINER KANAN: NOTA STRUK & STUDIO BAYAR TERPADU (42%)
                            // =========================================================
                            Expanded(
                              flex: 42,
                              child: Container(
                                decoration: BoxDecoration(
                                  color: Colors.white,
                                  borderRadius: BorderRadius.circular(16),
                                  border: Border.all(color: StyleConstants.borderLight),
                                  boxShadow: [
                                    BoxShadow(
                                      color: const Color(0xFF0F172A).withValues(alpha: 0.05),
                                      blurRadius: 14,
                                      offset: const Offset(0, 4),
                                    ),
                                  ],
                                ),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.stretch,
                                  children: [
                                    // 1. Digital Slip Receipt Header & Customer Card
                                    _buildCustomerTicketSection(),

                                    const Divider(height: 1, color: StyleConstants.borderLight),

                                    // 2. Scrollable Cart Items Slip
                                    Expanded(
                                      child: _buildCartItemsList(),
                                    ),

                                    // 3. Integrated Payment & High-Contrast Total Banner
                                    _buildIntegratedPaymentSection(total, totalItems),
                                  ],
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
        ),
      ),
    );
  }

  // --- TOP POS HEADER BAR ---
  Widget _buildPosHeader() {
    return Container(
      height: StyleConstants.topBarHeight + 6,
      padding: const EdgeInsets.symmetric(horizontal: 20),
      decoration: const BoxDecoration(
        color: Colors.white,
        border: Border(bottom: BorderSide(color: StyleConstants.borderLight)),
      ),
      child: Row(
        children: [
          IconButton(
            icon: const Icon(Icons.arrow_back_rounded, color: StyleConstants.textHeading, size: 22),
            tooltip: 'Kembali ke Dashboard (Esc)',
            onPressed: () => Navigator.pop(context),
          ),
          const SizedBox(width: 10),
          const Flexible(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'KASIR POS: PESAN LAUNDRY & PEMBAYARAN',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w900,
                    color: StyleConstants.textHeading,
                    letterSpacing: -0.3,
                  ),
                  overflow: TextOverflow.ellipsis,
                ),
                SizedBox(height: 1),
                Text(
                  'Workstation Kasir Terpadu (Katalog, Nota Tiket & Pelunasan Kasir)',
                  style: TextStyle(fontSize: 11.5, color: StyleConstants.textMuted),
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          ),
          const SizedBox(width: 16),

          // Search Field
          Expanded(
            child: Container(
              height: 42,
              decoration: BoxDecoration(
                color: const Color(0xFFF1F5F9),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: StyleConstants.borderLight),
              ),
              child: TextField(
                controller: _searchProductController,
                style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: StyleConstants.textHeading),
                decoration: InputDecoration(
                  hintText: 'Cari nama paket cucian...',
                  hintStyle: const TextStyle(fontSize: 13, color: StyleConstants.textMuted),
                  prefixIcon: const Icon(Icons.search_rounded, size: 20, color: StyleConstants.textMuted),
                  suffixIcon: _searchProductController.text.isNotEmpty
                      ? IconButton(
                          icon: const Icon(Icons.clear_rounded, size: 18),
                          onPressed: () => _searchProductController.clear(),
                        )
                      : null,
                  border: InputBorder.none,
                  contentPadding: const EdgeInsets.symmetric(vertical: 10),
                ),
              ),
            ),
          ),
          const SizedBox(width: 16),

          // Draft Pesanan Modal Trigger Button
          OutlinedButton.icon(
            onPressed: _showDraftsDialog,
            icon: Icon(
              Icons.inventory_2_rounded,
              size: 16,
              color: _draftCount > 0 ? const Color(0xFFD97706) : const Color(0xFF475569),
            ),
            label: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  'Draft Pesanan',
                  style: TextStyle(
                    color: _draftCount > 0 ? const Color(0xFFB45309) : const Color(0xFF334155),
                    fontSize: 13,
                    fontWeight: FontWeight.w800,
                  ),
                ),
                if (_draftCount > 0) ...[
                  const SizedBox(width: 6),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                    decoration: BoxDecoration(
                      color: const Color(0xFFF59E0B),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      '$_draftCount',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 11,
                        fontWeight: FontWeight.w900,
                      ),
                    ),
                  ),
                ],
              ],
            ),
            style: OutlinedButton.styleFrom(
              backgroundColor: _draftCount > 0 ? const Color(0xFFFFFBEB) : Colors.white,
              side: BorderSide(
                color: _draftCount > 0 ? const Color(0xFFF59E0B) : const Color(0xFFCBD5E1),
                width: _draftCount > 0 ? 1.5 : 1.0,
              ),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            ),
          ),
          const SizedBox(width: 8),

          // Simpan Draft Button (Enabled when cart has items)
          if (_calculateTotalItems() > 0) ...[
            ElevatedButton.icon(
              onPressed: () => _saveCurrentCartAsDraft(),
              icon: const Icon(Icons.bookmark_add_rounded, size: 16, color: Colors.white),
              label: const Text(
                'Simpan Draft',
                style: TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.w800),
              ),
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF0D9488), // Teal 600
                foregroundColor: Colors.white,
                elevation: 0,
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
              ),
            ),
            const SizedBox(width: 8),
          ],

          // Restock Stok Button for Cashier/Staff
          OutlinedButton.icon(
            onPressed: () async {
              await Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => const RestockScreen()),
              );
              _loadItems();
            },
            icon: const Icon(Icons.inventory_2_rounded, size: 16, color: Color(0xFF6366F1)),
            label: const Text('Restock Stok', style: TextStyle(color: Color(0xFF6366F1), fontSize: 13, fontWeight: FontWeight.w800)),
            style: OutlinedButton.styleFrom(
              side: BorderSide(color: const Color(0xFF6366F1).withValues(alpha: 0.3)),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            ),
          ),
          const SizedBox(width: 8),

          // Clear cart button (Smart reset with draft option)
          if (_calculateTotalItems() > 0)
            OutlinedButton.icon(
              onPressed: _confirmResetCart,
              icon: const Icon(Icons.delete_sweep_rounded, size: 18, color: StyleConstants.dangerColor),
              label: const Text('Reset Nota', style: TextStyle(color: StyleConstants.dangerColor, fontSize: 13, fontWeight: FontWeight.w800)),
              style: OutlinedButton.styleFrom(
                side: BorderSide(color: StyleConstants.dangerColor.withValues(alpha: 0.3)),
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildCategoryChip(String categoryKey, String label, IconData icon) {
    final bool isSelected = _selectedCategory == categoryKey;
    return InkWell(
      onTap: () {
        setState(() {
          _selectedCategory = categoryKey;
        });
        _filterProducts();
      },
      borderRadius: BorderRadius.circular(12),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        decoration: BoxDecoration(
          color: isSelected ? StyleConstants.primaryColor : Colors.white,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: isSelected ? StyleConstants.primaryColor : StyleConstants.borderLight,
            width: isSelected ? 1.5 : 1.0,
          ),
          boxShadow: isSelected
              ? [
                  BoxShadow(
                    color: StyleConstants.primaryColor.withValues(alpha: 0.25),
                    blurRadius: 6,
                    offset: const Offset(0, 2),
                  )
                ]
              : null,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              size: 16,
              color: isSelected ? Colors.white : StyleConstants.textMuted,
            ),
            const SizedBox(width: 7),
            Text(
              label,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: isSelected ? FontWeight.w900 : FontWeight.w700,
                color: isSelected ? Colors.white : StyleConstants.textHeading,
              ),
            ),
          ],
        ),
      ),
    );
  }

  static const SliverGridDelegateWithMaxCrossAxisExtent _catalogGridDelegate =
      SliverGridDelegateWithMaxCrossAxisExtent(
    maxCrossAxisExtent: 235,
    crossAxisSpacing: 10,
    mainAxisSpacing: 10,
    mainAxisExtent: 106,
  );

  Widget _buildCatalogContent() {
    if (_selectedCategory != 'semua') {
      return GridView.builder(
        padding: const EdgeInsets.all(14),
        gridDelegate: _catalogGridDelegate,
        itemCount: _filteredItems.length,
        itemBuilder: (context, index) {
          final item = _filteredItems[index];
          final quantity = _quantities[item.id ?? 0] ?? 0;
          return _buildProductCard(item, quantity, showCategoryBadge: false);
        },
      );
    }

    final List<({String key, String title, IconData icon, Color accent, List<TransactionModel> items})> sections = [
      (
        key: 'cuci',
        title: 'Layanan Cuci',
        icon: Icons.local_laundry_service_rounded,
        accent: StyleConstants.primaryColor,
        items: _filteredItems.where((it) => _classifyCatalogItem(it) == 'cuci').toList(),
      ),
      (
        key: 'pengering',
        title: 'Layanan Kering',
        icon: Icons.wb_sunny_rounded,
        accent: const Color(0xFFD97706),
        items: _filteredItems.where((it) => _classifyCatalogItem(it) == 'pengering').toList(),
      ),
      (
        key: 'paket',
        title: 'Paket Kombo',
        icon: Icons.auto_awesome_rounded,
        accent: const Color(0xFF4F46E5),
        items: _filteredItems.where((it) => _classifyCatalogItem(it) == 'paket').toList(),
      ),
      (
        key: 'gosok',
        title: 'Layanan Setrika',
        icon: Icons.iron_rounded,
        accent: const Color(0xFF7C3AED),
        items: _filteredItems.where((it) => _classifyCatalogItem(it) == 'gosok').toList(),
      ),
      (
        key: 'toko',
        title: 'Produk',
        icon: Icons.shopping_bag_outlined,
        accent: const Color(0xFF059669),
        items: _filteredItems.where((it) => _classifyCatalogItem(it) == 'toko').toList(),
      ),
    ].where((s) => s.items.isNotEmpty).toList();

    final slivers = <Widget>[];
    for (int sIdx = 0; sIdx < sections.length; sIdx++) {
      final section = sections[sIdx];
      final bool isFirst = sIdx == 0;
      final bool isLast = sIdx == sections.length - 1;

      slivers.add(
        SliverPadding(
          padding: EdgeInsets.fromLTRB(14, isFirst ? 12 : 16, 14, 8),
          sliver: SliverToBoxAdapter(
            child: _buildCatalogSectionHeader(
              title: section.title,
              count: section.items.length,
              icon: section.icon,
              accent: section.accent,
            ),
          ),
        ),
      );

      slivers.add(
        SliverPadding(
          padding: EdgeInsets.fromLTRB(14, 0, 14, isLast ? 14 : 2),
          sliver: SliverGrid(
            gridDelegate: _catalogGridDelegate,
            delegate: SliverChildBuilderDelegate(
              (context, index) {
                final item = section.items[index];
                final quantity = _quantities[item.id ?? 0] ?? 0;
                return _buildProductCard(item, quantity, showCategoryBadge: false);
              },
              childCount: section.items.length,
            ),
          ),
        ),
      );
    }

    return CustomScrollView(slivers: slivers);
  }

  Widget _buildCatalogSectionHeader({
    required String title,
    required int count,
    required IconData icon,
    required Color accent,
  }) {
    return Row(
      children: [
        Container(
          width: 22,
          height: 22,
          decoration: BoxDecoration(
            color: accent.withValues(alpha: 0.11),
            borderRadius: BorderRadius.circular(6),
          ),
          child: Icon(icon, size: 13, color: accent),
        ),
        const SizedBox(width: 8),
        Text(
          title,
          style: const TextStyle(
            fontSize: 12.5,
            fontWeight: FontWeight.w800,
            color: StyleConstants.textHeading,
            letterSpacing: 0.1,
          ),
        ),
        const SizedBox(width: 6),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 1.5),
          decoration: BoxDecoration(
            color: const Color(0xFFF1F5F9),
            borderRadius: BorderRadius.circular(999),
          ),
          child: Text(
            '$count',
            style: const TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w800,
              color: StyleConstants.textMuted,
            ),
          ),
        ),
        const SizedBox(width: 10),
        const Expanded(
          child: Divider(
            height: 1,
            thickness: 1,
            color: StyleConstants.borderLight,
          ),
        ),
      ],
    );
  }

  // --- SUB-WIDGET: COMPACT PRODUCT CARD ---
  Widget _buildProductCard(TransactionModel item, int quantity, {bool showCategoryBadge = false}) {
    final isSelected = quantity > 0;
    final nameLower = item.nama.toLowerCase();
    final categoryKey = _classifyCatalogItem(item);

    final bool isPaket = categoryKey == 'paket';
    final bool isCuci = categoryKey == 'cuci';
    final bool isPengering = categoryKey == 'pengering';
    final bool isGosok = categoryKey == 'gosok';
    final bool isKiloan = nameLower.contains('kg') || nameLower.contains('kilo');
    final bool isExpress = nameLower.contains('exp') || nameLower.contains('kilat');
    final bool isBedcover = nameLower.contains('bed') || nameLower.contains('selimut') || nameLower.contains('sepatu');

    final Color accentColor = isExpress
        ? StyleConstants.warningColor
        : (isPaket
            ? const Color(0xFF4F46E5)
            : (isPengering
                ? const Color(0xFFD97706)
                : (isCuci
                    ? StyleConstants.primaryColor
                    : (isGosok
                        ? const Color(0xFF7C3AED)
                        : (isKiloan
                            ? StyleConstants.successColor
                            : (isBedcover ? StyleConstants.secondaryColor : const Color(0xFF059669)))))));

    final IconData categoryIcon = isExpress
        ? Icons.bolt_rounded
        : (isPaket
            ? Icons.auto_awesome_rounded
            : (isPengering
                ? Icons.wb_sunny_rounded
                : (isCuci
                    ? Icons.local_laundry_service_rounded
                    : (isGosok
                        ? Icons.iron_rounded
                        : (isKiloan
                            ? Icons.scale_rounded
                            : (isBedcover ? Icons.inventory_2_rounded : Icons.shopping_bag_outlined))))));

    final String categoryBadge = isExpress
        ? 'EXPRESS'
        : (isPaket
            ? 'PAKET KOMBO'
            : (isPengering
                ? 'KERING'
                : (isCuci
                    ? 'CUCI'
                    : (isGosok
                        ? 'SETRIKA'
                        : (isKiloan ? 'KILOAN' : (isBedcover ? 'SATUAN' : 'PRODUK'))))));

    final bool hasStockLimit = !item.isUnlimitedStock && item.stock != null;
    final bool isOutOfStock = hasStockLimit && (item.stock ?? 0) <= 0;
    final bool showTopTagRow = showCategoryBadge || isExpress || hasStockLimit;

    return Container(
      decoration: BoxDecoration(
        color: isOutOfStock
            ? Colors.grey[100]
            : (isSelected ? accentColor.withValues(alpha: 0.05) : Colors.white),
        borderRadius: BorderRadius.circular(11),
        border: Border.all(
          color: isOutOfStock
              ? Colors.grey[300]!
              : (isSelected ? accentColor : StyleConstants.borderLight),
          width: isSelected ? 1.5 : 1,
        ),
        boxShadow: isSelected
            ? [
                BoxShadow(
                  color: accentColor.withValues(alpha: 0.12),
                  blurRadius: 6,
                  offset: const Offset(0, 2),
                ),
              ]
            : null,
      ),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: isOutOfStock ? null : () => _updateQuantity(item.id, true),
          borderRadius: BorderRadius.circular(11),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                // Top: Compact Icon, Title & Note Action
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      width: 28,
                      height: 28,
                      decoration: BoxDecoration(
                        color: isOutOfStock
                            ? Colors.grey[300]
                            : (isSelected
                                ? accentColor
                                : accentColor.withValues(alpha: 0.11)),
                        borderRadius: BorderRadius.circular(7),
                      ),
                      child: Icon(
                        categoryIcon,
                        color: isOutOfStock ? Colors.grey[600] : (isSelected ? Colors.white : accentColor),
                        size: 16,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (showTopTagRow) ...[
                            Row(
                              children: [
                                if (isExpress || showCategoryBadge)
                                  Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                                    decoration: BoxDecoration(
                                      color: accentColor.withValues(alpha: 0.12),
                                      borderRadius: BorderRadius.circular(4),
                                    ),
                                    child: Text(
                                      categoryBadge,
                                      style: TextStyle(
                                        fontSize: 8.5,
                                        fontWeight: FontWeight.w800,
                                        color: accentColor,
                                        letterSpacing: 0.3,
                                      ),
                                    ),
                                  ),
                                if ((isExpress || showCategoryBadge) && hasStockLimit)
                                  const SizedBox(width: 4),
                                if (hasStockLimit)
                                  Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                                    decoration: BoxDecoration(
                                      color: isOutOfStock
                                          ? StyleConstants.dangerColor.withValues(alpha: 0.1)
                                          : StyleConstants.successColor.withValues(alpha: 0.1),
                                      borderRadius: BorderRadius.circular(4),
                                    ),
                                    child: Text(
                                      isOutOfStock ? 'Habis' : '${item.stock} unit',
                                      style: TextStyle(
                                        fontSize: 8.5,
                                        fontWeight: FontWeight.w800,
                                        color: isOutOfStock ? StyleConstants.dangerColor : StyleConstants.successColor,
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                            const SizedBox(height: 2),
                          ],
                          Text(
                            item.nama,
                            style: TextStyle(
                              fontWeight: FontWeight.w800,
                              fontSize: 13,
                              color: isOutOfStock ? StyleConstants.textMuted : StyleConstants.textHeading,
                              letterSpacing: -0.15,
                              height: 1.15,
                            ),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ],
                      ),
                    ),
                    Tooltip(
                      message: 'Catatan item',
                      child: InkWell(
                        onTap: () => _showNoteDialog(item.id ?? 0, item.nama),
                        borderRadius: BorderRadius.circular(6),
                        child: Padding(
                          padding: const EdgeInsets.all(3),
                          child: Icon(
                            _notes[item.id]?.isNotEmpty == true ? Icons.sticky_note_2_rounded : Icons.note_add_outlined,
                            size: 15,
                            color: _notes[item.id]?.isNotEmpty == true ? StyleConstants.warningColor : StyleConstants.textMuted,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),

                // Bottom: Price & Compact Counter Stepper (- Qty +)
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Flexible(
                      child: Text(
                        formatRp(item.harga),
                        overflow: TextOverflow.ellipsis,
                        style: StyleConstants.tabularNumbers(
                          fontSize: 14,
                          fontWeight: FontWeight.w900,
                          color: isOutOfStock
                              ? StyleConstants.textMuted
                              : (isSelected ? accentColor : StyleConstants.textHeading),
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Container(
                      decoration: BoxDecoration(
                        color: const Color(0xFFF8FAFC),
                        borderRadius: BorderRadius.circular(7),
                        border: Border.all(color: StyleConstants.borderLight),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(
                            icon: const Icon(Icons.remove_rounded, size: 14),
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints(minWidth: 24, minHeight: 24),
                            style: const ButtonStyle(
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            ),
                            color: quantity > 0 ? StyleConstants.dangerColor : Colors.grey[400],
                            onPressed: quantity > 0 ? () => _updateQuantity(item.id, false) : null,
                            tooltip: 'Kurangi',
                          ),
                          Container(
                            constraints: const BoxConstraints(minWidth: 20),
                            alignment: Alignment.center,
                            child: Text(
                              '$quantity',
                              style: StyleConstants.tabularNumbers(
                                fontWeight: FontWeight.w900,
                                fontSize: 12.5,
                                color: isSelected ? accentColor : StyleConstants.textHeading,
                              ),
                            ),
                          ),
                          IconButton(
                            icon: const Icon(Icons.add_rounded, size: 14),
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints(minWidth: 24, minHeight: 24),
                            style: const ButtonStyle(
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            ),
                            color: (isOutOfStock || (hasStockLimit && quantity >= (item.stock ?? 0))) ? Colors.grey[400] : accentColor,
                            onPressed: (isOutOfStock || (hasStockLimit && quantity >= (item.stock ?? 0)))
                                ? null
                                : () => _updateQuantity(item.id, true),
                            tooltip: isOutOfStock ? 'Stok Habis' : 'Tambah',
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  // --- CUSTOMER VIP HEADER SECTION ---
  Widget _buildCustomerTicketSection() {
    final int activeStamps = (_selectedCustomerLoyalty?['wash_count_active'] as num?)?.toInt() ?? 0;
    final bool hasLoyaltyBadge = _customerNameController.text.isNotEmpty && _loyaltyEnabled;

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: const BoxDecoration(
        color: Color(0xFFF8FAFC),
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  gradient: StyleConstants.primaryGradient,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: const Icon(Icons.person_rounded, size: 20, color: Colors.white),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Text(
                          'PELANGGAN: ',
                          style: TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: StyleConstants.textMuted, letterSpacing: 0.5),
                        ),
                        if (_customerNameController.text.isNotEmpty) ...[
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                            decoration: BoxDecoration(
                              color: StyleConstants.successColor.withValues(alpha: 0.15),
                              borderRadius: BorderRadius.circular(5),
                            ),
                            child: const Text(
                              'TERDAFTAR',
                              style: TextStyle(fontSize: 10, fontWeight: FontWeight.w900, color: StyleConstants.successColor),
                            ),
                          ),
                          if (hasLoyaltyBadge) ...[
                            const SizedBox(width: 5),
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                              decoration: BoxDecoration(
                                color: _canClaimCuciGratis
                                    ? const Color(0xFFD97706).withValues(alpha: 0.15)
                                    : const Color(0xFF0284C7).withValues(alpha: 0.12),
                                borderRadius: BorderRadius.circular(5),
                              ),
                              child: Text(
                                'Kupon: $activeStamps/$_loyaltyThreshold',
                                style: TextStyle(
                                  fontSize: 10,
                                  fontWeight: FontWeight.w900,
                                  color: _canClaimCuciGratis ? const Color(0xFFD97706) : const Color(0xFF0284C7),
                                ),
                              ),
                            ),
                          ],
                        ],
                      ],
                    ),
                    const SizedBox(height: 3),
                    Text(
                      _customerNameController.text.isEmpty
                          ? 'Pilih Data Pelanggan...'
                          : _customerNameController.text,
                      style: TextStyle(
                        fontWeight: FontWeight.w900,
                        fontSize: 15,
                        color: _customerNameController.text.isEmpty ? StyleConstants.textMuted : StyleConstants.textHeading,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                    if (_customerPhoneController.text.isNotEmpty)
                      Text(
                        _customerPhoneController.text,
                        style: const TextStyle(fontSize: 12, color: StyleConstants.textMuted, fontWeight: FontWeight.w600),
                      ),
                  ],
                ),
              ),
              if (_customerNameController.text.isNotEmpty) ...[
                IconButton(
                  icon: const Icon(Icons.close_rounded, size: 18, color: StyleConstants.dangerColor),
                  onPressed: _clearCustomer,
                  tooltip: 'Hapus Pelanggan',
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(),
                ),
                const SizedBox(width: 8),
              ],
              ElevatedButton(
                onPressed: _showCustomerPicker,
                style: ElevatedButton.styleFrom(
                  backgroundColor: StyleConstants.primaryColor,
                  foregroundColor: Colors.white,
                  elevation: 0,
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                ),
                child: Text(
                  _customerNameController.text.isEmpty ? 'Pilih (+)' : 'Ganti',
                  style: const TextStyle(fontSize: 13, fontWeight: FontWeight.bold),
                ),
              ),
            ],
          ),

          // Loyalty Claim Option Card (Super clean & prominent when eligible)
          if (_customerNameController.text.isNotEmpty && _canClaimCuciGratis) ...[
            Builder(
              builder: (context) {
                final isSameTransactionEarned = activeStamps < _loyaltyThreshold;
                final cartWashes = _cartWashQuantity;
                final bannerText = _cartHasWashItem
                    ? (isSameTransactionEarned
                        ? 'Klaim 1x Cuci Gratis Langsung! ($cartWashes cucian mencukupi target $_loyaltyThreshold kupon)'
                        : 'Pakai 1x Cuci Gratis (Tersedia Kupon $activeStamps/$_loyaltyThreshold)')
                    : 'Tersedia 1x Cuci Gratis ($activeStamps/$_loyaltyThreshold) — Tambah paket cuci untuk klaim!';
                return Container(
                  margin: const EdgeInsets.only(top: 10),
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  decoration: BoxDecoration(
                    color: _claimFreeWash ? const Color(0xFFFFFBEB) : Colors.white,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: _claimFreeWash ? const Color(0xFFF59E0B) : const Color(0xFFCBD5E1),
                      width: _claimFreeWash ? 1.5 : 1,
                    ),
                  ),
                  child: Row(
                    children: [
                      const Icon(Icons.card_giftcard_rounded, size: 18, color: Color(0xFFD97706)),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          bannerText,
                          style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: Color(0xFF78350F)),
                        ),
                      ),
                      if (_cartHasWashItem)
                        Checkbox(
                          value: _claimFreeWash,
                          activeColor: const Color(0xFFD97706),
                          onChanged: (val) {
                            setState(() => _claimFreeWash = val ?? false);
                          },
                        ),
                    ],
                  ),
                );
              },
            ),
          ],
        ],
      ),
    );
  }

  // --- CART ITEMS SLIP LIST ---
  Widget _buildCartItemsList() {
    final List<TransactionModel> cartItems = [];
    if (_allItems.isNotEmpty) {
      for (final id in _cartItemOrder) {
        final idx = _allItems.indexWhere((it) => it.id == id);
        if (idx != -1 && (_quantities[id] ?? 0) > 0) {
          cartItems.add(_allItems[idx]);
        }
      }
    }

    if (cartItems.isEmpty) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Container(
              padding: const EdgeInsets.all(20),
              decoration: const BoxDecoration(
                color: Color(0xFFF8FAFC),
                shape: BoxShape.circle,
              ),
              child: Icon(Icons.receipt_long_rounded, size: 48, color: Colors.grey[300]),
            ),
            const SizedBox(height: 12),
            const Text(
              'Nota Pesanan Masih Kosong',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w900, color: StyleConstants.textHeading),
            ),
            const SizedBox(height: 4),
            const Text(
              'Klik kartu paket di sebelah kiri untuk menambahkan.',
              style: TextStyle(fontSize: 12.5, color: StyleConstants.textMuted),
            ),
          ],
        ),
      );
    }

    final firstWash = _firstWashItemInCart;
    bool freeRendered = false;

    return ListView.separated(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      itemCount: cartItems.length,
      separatorBuilder: (_, __) => const Divider(height: 14, color: StyleConstants.borderLight),
      itemBuilder: (context, index) {
        final item = cartItems[index];
        final qty = _quantities[item.id ?? 0] ?? 0;
        final note = _notes[item.id];

        final m = (item.machineType ?? '').toLowerCase();
        final n = item.nama.toLowerCase();
        final bool isPaket = m == 'paket_cuci_kering';
        final isWash = !isPaket && (m == 'cuci' || n.contains('cuci') || n.contains('wash') || n.contains('basah'));
        final isDry = !isPaket && (m == 'pengering' || n.contains('kering') || n.contains('dry'));
        final isMachine = isPaket || isWash || isDry;

        if (_claimFreeWash && isWash && item.id == firstWash?.id && !freeRendered) {
          freeRendered = true;
          final int normalQty = qty - 1;
          final int subtotalNormal = normalQty * item.harga;

          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // 1. Free Line Item
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    decoration: BoxDecoration(
                      color: const Color(0xFFD97706),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: const Text(
                      '1x',
                      style: TextStyle(fontWeight: FontWeight.w900, color: Colors.white, fontSize: 12.5),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '${item.nama} (Gratis)',
                          style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 13.5, color: Color(0xFFD97706)),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        const Text(
                          '@ Rp 0 (Klaim Kupon)',
                          style: TextStyle(fontSize: 11.5, color: Color(0xFFD97706), fontWeight: FontWeight.bold),
                        ),
                      ],
                    ),
                  ),
                  const Text(
                    'Rp 0',
                    style: TextStyle(fontSize: 14, fontWeight: FontWeight.w900, color: Color(0xFFD97706)),
                  ),
                  const SizedBox(width: 8),
                  InkWell(
                    onTap: () => setState(() {
                      final itemId = item.id ?? 0;
                      _quantities[itemId] = 0;
                      _cartItemOrder.remove(item.id);
                      _cleanupTubForItem(itemId, keepUpTo: 0);
                      _syncLoyaltyClaimState();
                    }),
                    child: const Icon(Icons.close_rounded, size: 18, color: StyleConstants.dangerColor),
                  ),
                ],
              ),
              // Tub note for Free wash (Tabung 1)
              _buildTubWeightRow(
                itemId: item.id ?? 0,
                cycleIndex: 0,
                cycleLabel: 'Cuci 1 (Gratis)',
                isFree: true,
              ),

              // 2. Extra normal items if qty > 1
              if (normalQty > 0) ...[
                const SizedBox(height: 10),
                Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                      decoration: BoxDecoration(
                        color: StyleConstants.primaryColor,
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        '${normalQty}x',
                        style: const TextStyle(fontWeight: FontWeight.w900, color: Colors.white, fontSize: 12.5),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            item.nama,
                            style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 13.5, color: StyleConstants.textHeading),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          Text(
                            '@ ${formatRp(item.harga)}',
                            style: const TextStyle(fontSize: 11.5, color: StyleConstants.textMuted),
                          ),
                        ],
                      ),
                    ),
                    Text(
                      formatRp(subtotalNormal),
                      style: StyleConstants.tabularNumbers(fontSize: 14.5, fontWeight: FontWeight.w900, color: StyleConstants.textHeading),
                    ),
                    const SizedBox(width: 26),
                  ],
                ),
                for (int i = 1; i < qty; i++)
                  _buildTubWeightRow(
                    itemId: item.id ?? 0,
                    cycleIndex: i,
                    cycleLabel: 'Cuci ${i + 1}',
                  ),
              ],
            ],
          );
        }

        final subtotal = item.harga * qty;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  decoration: BoxDecoration(
                    color: isPaket ? const Color(0xFF4F46E5) : StyleConstants.primaryColor,
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    '${qty}x',
                    style: const TextStyle(fontWeight: FontWeight.w900, color: Colors.white, fontSize: 12.5),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        item.nama,
                        style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 13.5, color: StyleConstants.textHeading),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      Text(
                        '@ ${formatRp(item.harga)}',
                        style: const TextStyle(fontSize: 11.5, color: StyleConstants.textMuted),
                      ),
                      if (isPaket)
                        Container(
                          margin: const EdgeInsets.only(top: 2),
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                          decoration: BoxDecoration(
                            color: const Color(0xFFEEF2FF),
                            borderRadius: BorderRadius.circular(4),
                            border: Border.all(color: const Color(0xFFC7D2FE)),
                          ),
                          child: const Text(
                            'Paket Kombo (Cuci + Kering)',
                            style: TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: Color(0xFF4338CA)),
                          ),
                        ),
                      if (note != null && note.trim().isNotEmpty)
                        Text(
                          'Catatan: $note',
                          style: const TextStyle(fontSize: 11, fontStyle: FontStyle.italic, color: StyleConstants.primaryColor),
                        ),
                    ],
                  ),
                ),
                Text(
                  formatRp(subtotal),
                  style: StyleConstants.tabularNumbers(fontSize: 14.5, fontWeight: FontWeight.w900, color: StyleConstants.textHeading),
                ),
                const SizedBox(width: 8),
                InkWell(
                  onTap: () => setState(() {
                    final itemId = item.id ?? 0;
                    _quantities[itemId] = 0;
                    _cartItemOrder.remove(item.id);
                    _cleanupTubForItem(itemId, keepUpTo: 0);
                    _syncLoyaltyClaimState();
                  }),
                  child: const Icon(Icons.close_rounded, size: 18, color: StyleConstants.dangerColor),
                ),
              ],
            ),
            if (isMachine)
              for (int i = 0; i < qty; i++)
                _buildTubWeightRow(
                  itemId: item.id ?? 0,
                  cycleIndex: i,
                  cycleLabel: '${isPaket ? "Tabung" : (isWash ? "Cuci" : "Kering")} ${i + 1}',
                ),
          ],
        );
      },
    );
  }

  List<String> _getAllActiveTubKeys() {
    final List<String> keys = [];
    if (_allItems.isEmpty) return keys;
    final List<TransactionModel> cartItems = [];
    for (final id in _cartItemOrder) {
      final idx = _allItems.indexWhere((it) => it.id == id);
      if (idx != -1 && (_quantities[id] ?? 0) > 0) {
        cartItems.add(_allItems[idx]);
      }
    }

    for (final item in cartItems) {
      final m = (item.machineType ?? '').toLowerCase();
      final n = item.nama.toLowerCase();
      final bool isPaket = m == 'paket_cuci_kering';
      final isWash = !isPaket && (m == 'cuci' || n.contains('cuci') || n.contains('wash') || n.contains('basah'));
      final isDry = !isPaket && (m == 'pengering' || n.contains('kering') || n.contains('dry'));
      final isMachine = isPaket || isWash || isDry;

      if (isMachine) {
        final qty = _quantities[item.id ?? 0] ?? 0;
        for (int i = 0; i < qty; i++) {
          keys.add('${item.id}_$i');
        }
      }
    }
    return keys;
  }

  void _focusNextTubOrCash(String currentTubKey) {
    final allKeys = _getAllActiveTubKeys();
    final currentIndex = allKeys.indexOf(currentTubKey);
    if (currentIndex >= 0 && currentIndex < allKeys.length - 1) {
      final nextKey = allKeys[currentIndex + 1];
      final nextNode = _tubFocusNodes[nextKey];
      if (nextNode != null && nextNode.canRequestFocus) {
        nextNode.requestFocus();
        return;
      }
    }
    if (_selectedPaymentTab == 'cash') {
      _cashFocusNode.requestFocus();
    } else if (_selectedPaymentTab == 'tempo' && _tempoSubMode == 'dp') {
      _dpFocusNode.requestFocus();
    }
  }

  Widget _buildTubWeightRow({
    required int itemId,
    required int cycleIndex,
    required String cycleLabel,
    bool isFree = false,
  }) {
    final tubKey = '${itemId}_$cycleIndex';
    final currentNote = _getTubNote(itemId, cycleIndex);
    final focusNode = _tubFocusNodes.putIfAbsent(
      tubKey,
      () => FocusNode(
        onKeyEvent: (node, event) {
          if (event is KeyDownEvent &&
              event.logicalKey == LogicalKeyboardKey.tab &&
              !HardwareKeyboard.instance.isShiftPressed) {
            _focusNextTubOrCash(tubKey);
            return KeyEventResult.handled;
          }
          return KeyEventResult.ignored;
        },
      ),
    );
    final controller = _tubControllers.putIfAbsent(tubKey, () => TextEditingController(text: currentNote));

    return Padding(
      padding: const EdgeInsets.only(left: 8, top: 5, bottom: 2),
      child: Row(
        children: [
          Icon(
            Icons.scale_rounded,
            size: 14,
            color: isFree ? const Color(0xFFD97706) : StyleConstants.primaryColor,
          ),
          const SizedBox(width: 6),
          SizedBox(
            width: 85,
            child: Text(
              cycleLabel,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w800,
                color: isFree ? const Color(0xFFB45309) : const Color(0xFF334155),
              ),
              overflow: TextOverflow.ellipsis,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Container(
              height: 32,
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: StyleConstants.borderLight),
              ),
              padding: const EdgeInsets.symmetric(horizontal: 10),
              child: TextFormField(
                key: ValueKey('tub_${itemId}_$cycleIndex'),
                controller: controller,
                focusNode: focusNode,
                textInputAction: TextInputAction.next,
                onFieldSubmitted: (_) => _focusNextTubOrCash(tubKey),
                style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: StyleConstants.textHeading),
                decoration: const InputDecoration(
                  hintText: 'Misal: 8 kg...',
                  hintStyle: TextStyle(fontSize: 11, color: StyleConstants.textMuted),
                  border: InputBorder.none,
                  isDense: true,
                  contentPadding: EdgeInsets.symmetric(vertical: 7),
                ),
                onChanged: (val) {
                  _tubNotes[tubKey] = val.trim();
                },
              ),
            ),
          ),
        ],
      ),
    );
  }

  // --- INTEGRATED PAYMENT & HIGH-CONTRAST TOTAL SECTION ---
  Widget _buildIntegratedPaymentSection(int total, int totalItems) {
    final change = _cashReceived - total;
    final isCashValid = (total == 0 && totalItems > 0) || (total > 0 && _cashReceived >= total);
    final isDpValid = total > 0 && _dpAmount > 0 && _dpAmount < total;

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: const BoxDecoration(
        color: Color(0xFFF8FAFC),
        borderRadius: BorderRadius.vertical(bottom: Radius.circular(16)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 1. High-Contrast Grand Total Banner (Slate 900 ground with bright Emerald text)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            decoration: BoxDecoration(
              color: StyleConstants.sidebarBackground, // Slate 900
              borderRadius: BorderRadius.circular(12),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Row(
                  children: [
                    const Icon(Icons.account_balance_wallet_rounded, color: StyleConstants.accentCyan, size: 22),
                    const SizedBox(width: 10),
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          'TOTAL TAGIHAN',
                          style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900, color: StyleConstants.accentCyan, letterSpacing: 0.8),
                        ),
                        Text('$totalItems Layanan Terpilih', style: const TextStyle(fontSize: 11.5, color: Color(0xFF94A3B8))),
                      ],
                    ),
                  ],
                ),
                Text(
                  formatRp(total),
                  style: StyleConstants.tabularNumbers(
                    fontSize: 26,
                    fontWeight: FontWeight.w900,
                    color: StyleConstants.successColor, // Emerald 500 Bright
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),

          // 2. Payment Method Selector (3-Pills)
          Row(
            children: [
              Expanded(
                child: _methodTab(key: 'cash', label: 'Tunai', icon: Icons.payments_rounded, color: StyleConstants.successColor),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _methodTab(key: 'qris', label: 'QRIS', icon: Icons.qr_code_scanner_rounded, color: StyleConstants.primaryColor),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _methodTab(key: 'tempo', label: 'Tempo/DP', icon: Icons.schedule_rounded, color: StyleConstants.warningColor),
              ),
            ],
          ),
          const SizedBox(height: 10),

          // Checklist Opsi Cetak Struk
          _buildPrintReceiptToggle(),
          const SizedBox(height: 12),

          // --- CASH WORKBENCH ---
          if (_selectedPaymentTab == 'cash') ...[
            Container(
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: isCashValid ? StyleConstants.successColor : StyleConstants.borderFocus, width: 1.5),
              ),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
              child: Row(
                children: [
                  const Text('Rp', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w900, color: StyleConstants.textMuted)),
                  const SizedBox(width: 10),
                  Expanded(
                    child: TextField(
                      controller: _cashController,
                      focusNode: _cashFocusNode,
                      keyboardType: TextInputType.number,
                      textInputAction: TextInputAction.done,
                      inputFormatters: [ThousandsSeparatorInputFormatter()],
                      style: StyleConstants.tabularNumbers(fontSize: 22, fontWeight: FontWeight.w900, color: StyleConstants.textHeading),
                      decoration: const InputDecoration(hintText: '0', border: InputBorder.none),
                      onSubmitted: (_) {
                        if (isCashValid && !_isSubmitting) _processAllInOneCheckout();
                      },
                    ),
                  ),
                  if (_cashReceived > 0)
                    InkWell(
                      onTap: () => _cashController.clear(),
                      child: const Icon(Icons.clear_rounded, size: 18, color: StyleConstants.textMuted),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 10),

            // Quick Cash Denomination Chips
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                _quickCashChip(total, total == 0 ? 'Rp 0 (Pas)' : 'Uang Pas', isExact: true),
                _quickCashChip(10000, '10k'),
                _quickCashChip(20000, '20k'),
                _quickCashChip(50000, '50k'),
                _quickCashChip(100000, '100k'),
                _quickCashChip(200000, '200k'),
              ],
            ),
            const SizedBox(height: 12),

            // Ringkasan Uang Bayar & Uang Kembalian Banner
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: BoxDecoration(
                color: (change >= 0) ? const Color(0xFFECFDF5) : const Color(0xFFFFFBEB),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: (change >= 0) ? const Color(0xFFA7F3D0) : const Color(0xFFFDE68A)),
              ),
              child: Column(
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text(
                        'UANG BAYAR:',
                        style: TextStyle(fontWeight: FontWeight.w700, fontSize: 11.5, color: Color(0xFF475569)),
                      ),
                      Text(
                        formatRp(_cashReceived),
                        style: StyleConstants.tabularNumbers(
                          fontSize: 14,
                          fontWeight: FontWeight.w800,
                          color: StyleConstants.textHeading,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Row(
                        children: [
                          Icon(
                            (change >= 0) ? Icons.price_check_rounded : Icons.warning_amber_rounded,
                            size: 20,
                            color: (change >= 0) ? StyleConstants.successColor : StyleConstants.warningColor,
                          ),
                          const SizedBox(width: 8),
                          Text(
                            (change >= 0) ? 'UANG KEMBALIAN:' : 'UANG KURANG:',
                            style: TextStyle(
                              fontWeight: FontWeight.w900,
                              fontSize: 12,
                              color: (change >= 0) ? const Color(0xFF047857) : const Color(0xFFB45309),
                            ),
                          ),
                        ],
                      ),
                      Text(
                        formatRp((change >= 0) ? change : change.abs()),
                        style: StyleConstants.tabularNumbers(
                          fontSize: 18,
                          fontWeight: FontWeight.w900,
                          color: (change >= 0) ? const Color(0xFF047857) : const Color(0xFFB45309),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(height: 14),

            ElevatedButton(
              onPressed: (isCashValid && !_isSubmitting) ? _processAllInOneCheckout : null,
              style: ElevatedButton.styleFrom(
                backgroundColor: StyleConstants.successColor,
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(vertical: 16),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                elevation: 0,
              ),
              child: _isSubmitting
                  ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                  : Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        const Icon(Icons.check_circle_rounded, size: 20),
                        const SizedBox(width: 8),
                        Flexible(
                          child: Text(
                            total == 0
                                ? 'SELESAIKAN ORDER (RP 0)'
                                : (_shouldPrintReceipt
                                    ? 'BAYAR LUNAS & CETAK STRUK (ENTER)'
                                    : (_shouldSendWa
                                        ? 'BAYAR LUNAS & KIRIM WA (ENTER)'
                                        : 'BAYAR LUNAS & SELESAIKAN (ENTER)')),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 14.5, letterSpacing: 0.3),
                          ),
                        ),
                      ],
                    ),
            ),
          ],

          // --- QRIS WORKBENCH ---
          if (_selectedPaymentTab == 'qris') ...[
            if (_qrisUrl == null) ...[
              if (_qrisError != null) ...[
                Text('Error: $_qrisError', style: const TextStyle(color: StyleConstants.dangerColor, fontSize: 11.5, fontWeight: FontWeight.bold)),
                const SizedBox(height: 8),
              ],
              ElevatedButton.icon(
                onPressed: _isGeneratingQris ? null : _generateQrisBarcode,
                icon: _isGeneratingQris
                    ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                    : const Icon(Icons.qr_code_scanner_rounded, size: 18),
                label: const Text('BUAT QRIS MIDTRANS', style: TextStyle(fontWeight: FontWeight.w900, fontSize: 13.5)),
                style: ElevatedButton.styleFrom(
                  backgroundColor: StyleConstants.primaryColor,
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(vertical: 16),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                ),
              ),
            ] else ...[
              Row(
                children: [
                  QrImageView(data: _qrisUrl!, version: QrVersions.auto, size: 90),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text('Scan QRIS Pelanggan', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12)),
                        Text('Status: ${_lastQrisStatus ?? "Menunggu"}', style: const TextStyle(fontSize: 11, color: StyleConstants.warningColor, fontWeight: FontWeight.bold)),
                        const SizedBox(height: 6),
                        OutlinedButton(
                          onPressed: () {
                            _qrisTimer?.cancel();
                            setState(() {
                              _qrisUrl = null;
                              _qrisId = null;
                            });
                          },
                          child: const Text('Batal QRIS', style: TextStyle(fontSize: 11, color: StyleConstants.dangerColor)),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ],
          ],

          // --- TEMPO / DP WORKBENCH ---
          if (_selectedPaymentTab == 'tempo') ...[
            Row(
              children: [
                Expanded(
                  child: InkWell(
                    onTap: () => setState(() => _tempoSubMode = 'piutang'),
                    child: Container(
                      padding: const EdgeInsets.symmetric(vertical: 10),
                      decoration: BoxDecoration(
                        color: _tempoSubMode == 'piutang' ? const Color(0xFFFEF2F2) : Colors.white,
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: _tempoSubMode == 'piutang' ? StyleConstants.dangerColor : StyleConstants.borderLight),
                      ),
                      child: Center(
                        child: Text(
                          '100% Piutang (Tempo)',
                          style: TextStyle(fontSize: 12, fontWeight: FontWeight.w900, color: _tempoSubMode == 'piutang' ? StyleConstants.dangerColor : StyleConstants.textMuted),
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: InkWell(
                    onTap: () => setState(() => _tempoSubMode = 'dp'),
                    child: Container(
                      padding: const EdgeInsets.symmetric(vertical: 10),
                      decoration: BoxDecoration(
                        color: _tempoSubMode == 'dp' ? const Color(0xFFFFFBEB) : Colors.white,
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: _tempoSubMode == 'dp' ? StyleConstants.warningColor : StyleConstants.borderLight),
                      ),
                      child: Center(
                        child: Text(
                          'Bayar DP Sebagian',
                          style: TextStyle(fontSize: 12, fontWeight: FontWeight.w900, color: _tempoSubMode == 'dp' ? StyleConstants.warningColor : StyleConstants.textMuted),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),

            if (_tempoSubMode == 'dp') ...[
              Container(
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: StyleConstants.warningColor),
                ),
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                child: TextField(
                  controller: _dpController,
                  focusNode: _dpFocusNode,
                  keyboardType: TextInputType.number,
                  textInputAction: TextInputAction.done,
                  inputFormatters: [ThousandsSeparatorInputFormatter()],
                  style: StyleConstants.tabularNumbers(fontSize: 18, fontWeight: FontWeight.w900),
                  decoration: const InputDecoration(hintText: 'Nominal DP...', border: InputBorder.none),
                  onSubmitted: (_) {
                    if (isDpValid && !_isSubmitting) _processAllInOneCheckout();
                  },
                ),
              ),
              const SizedBox(height: 12),
              ElevatedButton(
                onPressed: (isDpValid && !_isSubmitting) ? _processAllInOneCheckout : null,
                style: ElevatedButton.styleFrom(
                  backgroundColor: StyleConstants.warningColor,
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(vertical: 14),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                ),
                child: Text(
                  _shouldPrintReceipt
                      ? 'KONFIRMASI BAYAR DP & CETAK'
                      : (_shouldSendWa ? 'KONFIRMASI BAYAR DP & WA' : 'KONFIRMASI BAYAR DP'),
                  style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 13.5),
                ),
              ),
            ] else ...[
              ElevatedButton(
                onPressed: (total > 0 && !_isSubmitting) ? _processAllInOneCheckout : null,
                style: ElevatedButton.styleFrom(
                  backgroundColor: StyleConstants.dangerColor,
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(vertical: 14),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                ),
                child: Text(
                  _shouldPrintReceipt
                      ? 'SIMPAN NOTA PIUTANG & CETAK'
                      : (_shouldSendWa ? 'SIMPAN NOTA PIUTANG & WA' : 'SIMPAN NOTA PIUTANG (TEMPO)'),
                  style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 13.5),
                ),
              ),
            ],
          ],
        ],
      ),
    );
  }

  Widget _buildPrintReceiptToggle() {
    return Row(
      children: [
        // Tile 1: Cetak Struk Fisik
        Expanded(
          child: Container(
            decoration: BoxDecoration(
              color: _shouldPrintReceipt ? const Color(0xFFF0FDF4) : Colors.white,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: _shouldPrintReceipt ? const Color(0xFF86EFAC) : StyleConstants.borderLight,
                width: 1.2,
              ),
            ),
            child: Material(
              color: Colors.transparent,
              child: InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: () {
                  final newVal = !_shouldPrintReceipt;
                  setState(() => _shouldPrintReceipt = newVal);
                  _savePrintPreference(newVal);
                },
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  child: Row(
                    children: [
                      SizedBox(
                        width: 20,
                        height: 20,
                        child: Checkbox(
                          value: _shouldPrintReceipt,
                          activeColor: StyleConstants.successColor,
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
                          materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          visualDensity: VisualDensity.compact,
                          onChanged: (val) {
                            final newVal = val ?? true;
                            setState(() => _shouldPrintReceipt = newVal);
                            _savePrintPreference(newVal);
                          },
                        ),
                      ),
                      const SizedBox(width: 8),
                      Icon(
                        _shouldPrintReceipt ? Icons.print_rounded : Icons.print_disabled_rounded,
                        size: 18,
                        color: _shouldPrintReceipt ? StyleConstants.successColor : StyleConstants.textMuted,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Row(
                              children: [
                                const Flexible(
                                  child: Text(
                                    'Cetak Struk',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w800,
                                      color: StyleConstants.textHeading,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 4),
                                Text(
                                  _shouldPrintReceipt ? 'ON' : 'OFF',
                                  style: TextStyle(
                                    fontSize: 9,
                                    fontWeight: FontWeight.w900,
                                    color: _shouldPrintReceipt ? const Color(0xFF15803D) : StyleConstants.textMuted,
                                  ),
                                ),
                              ],
                            ),
                            Text(
                              _shouldPrintReceipt ? 'Printer Thermal' : 'Lewati cetak',
                              style: TextStyle(
                                fontSize: 10,
                                color: _shouldPrintReceipt ? const Color(0xFF166534) : StyleConstants.textMuted,
                              ),
                              overflow: TextOverflow.ellipsis,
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

        const SizedBox(width: 8),

        // Tile 2: Kirim WhatsApp Nota
        Expanded(
          child: Container(
            decoration: BoxDecoration(
              color: _shouldSendWa ? const Color(0xFFF0FDF4) : Colors.white,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: _shouldSendWa ? const Color(0xFF86EFAC) : StyleConstants.borderLight,
                width: 1.2,
              ),
            ),
            child: Material(
              color: Colors.transparent,
              child: InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: () {
                  final newVal = !_shouldSendWa;
                  setState(() => _shouldSendWa = newVal);
                  _saveWaPreference(newVal);
                },
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  child: Row(
                    children: [
                      SizedBox(
                        width: 20,
                        height: 20,
                        child: Checkbox(
                          value: _shouldSendWa,
                          activeColor: const Color(0xFF25D366),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
                          materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          visualDensity: VisualDensity.compact,
                          onChanged: (val) {
                            final newVal = val ?? true;
                            setState(() => _shouldSendWa = newVal);
                            _saveWaPreference(newVal);
                          },
                        ),
                      ),
                      const SizedBox(width: 8),
                      Icon(
                        _shouldSendWa ? Icons.phone_android_rounded : Icons.phonelink_erase_rounded,
                        size: 18,
                        color: _shouldSendWa ? const Color(0xFF16A34A) : StyleConstants.textMuted,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Row(
                              children: [
                                const Flexible(
                                  child: Text(
                                    'Kirim WA',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w800,
                                      color: StyleConstants.textHeading,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 4),
                                Text(
                                  _shouldSendWa ? 'ON' : 'OFF',
                                  style: TextStyle(
                                    fontSize: 9,
                                    fontWeight: FontWeight.w900,
                                    color: _shouldSendWa ? const Color(0xFF15803D) : StyleConstants.textMuted,
                                  ),
                                ),
                              ],
                            ),
                            Text(
                              _shouldSendWa ? 'Kirim ke HP' : 'Lewati kirim WA',
                              style: TextStyle(
                                fontSize: 10,
                                color: _shouldSendWa ? const Color(0xFF166534) : StyleConstants.textMuted,
                              ),
                              overflow: TextOverflow.ellipsis,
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
      ],
    );
  }

  Widget _methodTab({required String key, required String label, required IconData icon, required Color color}) {
    final isSelected = _selectedPaymentTab == key;
    return InkWell(
      onTap: () {
        if (_selectedPaymentTab == 'qris' && key != 'qris') {
          _qrisTimer?.cancel();
          _qrisId = null;
          _qrisUrl = null;
          _lastQrisStatus = null;
          _qrisCheckoutHandled = false;
        }
        setState(() => _selectedPaymentTab = key);
      },
      borderRadius: BorderRadius.circular(10),
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 10),
        decoration: BoxDecoration(
          color: isSelected ? color : Colors.white,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: isSelected ? color : StyleConstants.borderLight),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, size: 16, color: isSelected ? Colors.white : color),
            const SizedBox(width: 6),
            Text(
              label,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w900,
                color: isSelected ? Colors.white : StyleConstants.textHeading,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _quickCashChip(int amount, String label, {bool isExact = false}) {
    final isSelected = _cashReceived == amount;
    return InkWell(
      onTap: () => _setQuickCash(amount),
      borderRadius: BorderRadius.circular(8),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        decoration: BoxDecoration(
          color: isExact
              ? (isSelected ? StyleConstants.primaryColor : StyleConstants.primaryColor.withValues(alpha: 0.12))
              : (isSelected ? StyleConstants.textHeading : Colors.white),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: isExact
                ? StyleConstants.primaryColor
                : (isSelected ? StyleConstants.textHeading : StyleConstants.borderLight),
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 12.5,
            fontWeight: FontWeight.w900,
            color: isExact
                ? (isSelected ? Colors.white : StyleConstants.primaryColor)
                : (isSelected ? Colors.white : StyleConstants.textHeading),
          ),
        ),
      ),
    );
  }
}

// ============================================================================
// DRAFTS MANAGEMENT DIALOG (HOLD & DRAFT SYSTEM WITH MULTI-SELECT DELETION)
// ============================================================================
class _DraftsManagementDialog extends StatefulWidget {
  final DatabaseHelper databaseHelper;
  final List<TransactionModel> allItems;
  final Function(Map<String, dynamic> draft) onResumeDraft;
  final VoidCallback onDraftsChanged;

  const _DraftsManagementDialog({
    required this.databaseHelper,
    required this.allItems,
    required this.onResumeDraft,
    required this.onDraftsChanged,
  });

  @override
  State<_DraftsManagementDialog> createState() => _DraftsManagementDialogState();
}

class _DraftsManagementDialogState extends State<_DraftsManagementDialog> {
  List<Map<String, dynamic>> _drafts = [];
  final Set<int> _selectedIds = {};
  bool _isLoading = true;
  final TextEditingController _searchController = TextEditingController();
  String _searchQuery = '';

  @override
  void initState() {
    super.initState();
    _loadDrafts();
    _searchController.addListener(() {
      setState(() {
        _searchQuery = _searchController.text.trim().toLowerCase();
      });
    });
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _loadDrafts() async {
    setState(() => _isLoading = true);
    try {
      final data = await widget.databaseHelper.getAllOrderDrafts();
      if (mounted) {
        setState(() {
          _drafts = data;
          _selectedIds.removeWhere((id) => !_drafts.any((d) => (d['id'] as int?) == id));
          _isLoading = false;
        });
        widget.onDraftsChanged();
      }
    } catch (_) {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  List<Map<String, dynamic>> _getFilteredDrafts() {
    if (_searchQuery.isEmpty) return _drafts;
    return _drafts.where((draft) {
      final name = (draft['customer_name'] ?? '').toString().toLowerCase();
      final phone = (draft['customer_phone'] ?? '').toString().toLowerCase();
      final cashier = (draft['user_name'] ?? '').toString().toLowerCase();
      return name.contains(_searchQuery) || phone.contains(_searchQuery) || cashier.contains(_searchQuery);
    }).toList();
  }

  void _toggleSelectAll() {
    final filtered = _getFilteredDrafts();
    final filteredIds = filtered.map((d) => d['id'] as int).toSet();
    final isAllSelected = filteredIds.isNotEmpty && _selectedIds.containsAll(filteredIds);

    setState(() {
      if (isAllSelected) {
        _selectedIds.removeAll(filteredIds);
      } else {
        _selectedIds.addAll(filteredIds);
      }
    });
  }

  Future<void> _deleteSingleDraft(Map<String, dynamic> draft) async {
    final id = draft['id'] as int;
    final custName = draft['customer_name'] ?? 'Pelanggan';

    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: const Row(
          children: [
            Icon(Icons.delete_outline_rounded, color: StyleConstants.dangerColor, size: 24),
            SizedBox(width: 10),
            Text('Hapus Draft Pesanan', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w900)),
          ],
        ),
        content: Text(
          'Apakah Anda yakin ingin menghapus draft pesanan "$custName" (${formatRp(draft['total_amount'] ?? 0)}) secara permanen?',
          style: const TextStyle(fontSize: 13.5, color: StyleConstants.textBody),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Batal', style: TextStyle(fontWeight: FontWeight.bold, color: StyleConstants.textMuted)),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: ElevatedButton.styleFrom(
              backgroundColor: StyleConstants.dangerColor,
              foregroundColor: Colors.white,
            ),
            child: const Text('Hapus Draft', style: TextStyle(fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    );

    if (confirm == true) {
      await widget.databaseHelper.deleteOrderDraft(id);
      _selectedIds.remove(id);
      await _loadDrafts();
      Globals.showSuccessSnackBar('Draft pesanan "$custName" berhasil dihapus.');
    }
  }

  Future<void> _deleteSelectedDrafts() async {
    if (_selectedIds.isEmpty) return;

    final count = _selectedIds.length;
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: const Row(
          children: [
            Icon(Icons.delete_sweep_rounded, color: StyleConstants.dangerColor, size: 24),
            SizedBox(width: 10),
            Text('Hapus Masal Draft', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w900)),
          ],
        ),
        content: Text(
          'Apakah Anda yakin ingin menghapus $count draft pesanan yang dipilih secara permanen?',
          style: const TextStyle(fontSize: 13.5, color: StyleConstants.textBody),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Batal', style: TextStyle(fontWeight: FontWeight.bold, color: StyleConstants.textMuted)),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: ElevatedButton.styleFrom(
              backgroundColor: StyleConstants.dangerColor,
              foregroundColor: Colors.white,
            ),
            child: Text('Hapus $count Draft', style: const TextStyle(fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    );

    if (confirm == true) {
      await widget.databaseHelper.deleteMultipleOrderDrafts(_selectedIds.toList());
      _selectedIds.clear();
      await _loadDrafts();
      Globals.showSuccessSnackBar('$count draft pesanan berhasil dihapus.');
    }
  }

  Future<void> _deleteAllDrafts() async {
    if (_drafts.isEmpty) return;

    final count = _drafts.length;
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: const Row(
          children: [
            Icon(Icons.warning_rounded, color: StyleConstants.dangerColor, size: 24),
            SizedBox(width: 10),
            Text('Hapus SEMUA Draft', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w900)),
          ],
        ),
        content: Text(
          'PERINGATAN: Semua ($count) draft pesanan pelanggan akan dihapus secara permanen dari sistem. Tindakan ini tidak dapat dibatalkan.',
          style: const TextStyle(fontSize: 13.5, color: StyleConstants.textBody),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Batal', style: TextStyle(fontWeight: FontWeight.bold, color: StyleConstants.textMuted)),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: ElevatedButton.styleFrom(
              backgroundColor: StyleConstants.dangerColor,
              foregroundColor: Colors.white,
            ),
            child: const Text('Ya, Hapus Semua', style: TextStyle(fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    );

    if (confirm == true) {
      await widget.databaseHelper.deleteAllOrderDrafts();
      _selectedIds.clear();
      await _loadDrafts();
      Globals.showSuccessSnackBar('Semua draft pesanan berhasil dibersihkan.');
    }
  }

  List<Widget> _buildDraftItemsPreview(Map<String, dynamic> draft) {
    try {
      final Map<String, dynamic> quantities = jsonDecode(draft['quantities_json'] as String? ?? '{}');
      final Map<String, dynamic> tubNotes = jsonDecode(draft['tub_notes_json'] as String? ?? '{}');
      final List<Widget> chips = [];

      quantities.forEach((key, val) {
        final itemId = int.tryParse(key.toString());
        final qty = (val as num?)?.toInt() ?? 0;
        if (itemId != null && qty > 0) {
          final item = widget.allItems.firstWhere(
            (it) => it.id == itemId,
            orElse: () => TransactionModel(
              id: itemId,
              nama: 'Paket #$itemId',
              harga: 0,
              createdAt: DateTime.now(),
            ),
          );

          final List<String> tubWeights = [];
          for (int i = 0; i < qty; i++) {
            final tw = tubNotes['${itemId}_$i']?.toString().trim();
            if (tw != null && tw.isNotEmpty) {
              tubWeights.add(tw);
            }
          }

          final String tubSummary = tubWeights.isNotEmpty ? ' (${tubWeights.join(', ')})' : '';

          chips.add(
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3.5),
              decoration: BoxDecoration(
                color: const Color(0xFFF1F5F9),
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: const Color(0xFFCBD5E1)),
              ),
              child: Text(
                '${item.nama} ×$qty$tubSummary',
                style: const TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w700,
                  color: Color(0xFF334155),
                ),
              ),
            ),
          );
        }
      });

      if (chips.isEmpty) {
        return [
          const Text('Tidak ada rincian item', style: TextStyle(fontSize: 11.5, color: StyleConstants.textMuted)),
        ];
      }

      return chips;
    } catch (_) {
      return [
        Text('${draft['items_count'] ?? 0} item tersimpan', style: const TextStyle(fontSize: 11.5, color: StyleConstants.textMuted)),
      ];
    }
  }

  @override
  Widget build(BuildContext context) {
    final filteredDrafts = _getFilteredDrafts();
    final filteredIds = filteredDrafts.map((d) => d['id'] as int).toSet();
    final isAllSelected = filteredIds.isNotEmpty && _selectedIds.containsAll(filteredIds);

    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.symmetric(horizontal: 32, vertical: 24),
      child: Container(
        width: 960,
        height: 680,
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(20),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.15),
              blurRadius: 24,
              offset: const Offset(0, 8),
            ),
          ],
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(20),
          child: Scaffold(
            backgroundColor: const Color(0xFFF8FAFC),
            body: Column(
              children: [
                // 1. DIALOG TOP HEADER BAR
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
                  decoration: const BoxDecoration(
                    color: Colors.white,
                    border: Border(bottom: BorderSide(color: StyleConstants.borderLight)),
                  ),
                  child: Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: StyleConstants.primaryColor,
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: const Icon(Icons.inventory_2_rounded, color: Colors.white, size: 22),
                      ),
                      const SizedBox(width: 14),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                const Text(
                                  'DRAFT PESANAN PELANGGAN',
                                  style: TextStyle(
                                    fontSize: 16,
                                    fontWeight: FontWeight.w900,
                                    color: StyleConstants.textHeading,
                                    letterSpacing: -0.3,
                                  ),
                                ),
                                const SizedBox(width: 10),
                                Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
                                  decoration: BoxDecoration(
                                    color: const Color(0xFFEFF6FF),
                                    borderRadius: BorderRadius.circular(8),
                                    border: Border.all(color: const Color(0xFFBFDBFE)),
                                  ),
                                  child: Text(
                                    '${_drafts.length} Tersimpan',
                                    style: const TextStyle(
                                      color: Color(0xFF1D4ED8),
                                      fontWeight: FontWeight.w800,
                                      fontSize: 11.5,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 2),
                            const Text(
                              'Kelola antrean transaksi yang ditunda, lanjutkan pesanan ke kasir, atau hapus draft yang dibatalkan.',
                              style: TextStyle(fontSize: 12, color: StyleConstants.textMuted),
                            ),
                          ],
                        ),
                      ),
                      IconButton(
                        icon: const Icon(Icons.close_rounded, color: StyleConstants.textMuted, size: 22),
                        tooltip: 'Tutup Dialog (Esc)',
                        onPressed: () => Navigator.pop(context),
                      ),
                    ],
                  ),
                ),

                // 2. ACTION & FILTER TOOLBAR
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
                  decoration: const BoxDecoration(
                    color: Colors.white,
                    border: Border(bottom: BorderSide(color: StyleConstants.borderLight)),
                  ),
                  child: Row(
                    children: [
                      // Select All Checkbox
                      InkWell(
                        onTap: filteredDrafts.isNotEmpty ? _toggleSelectAll : null,
                        borderRadius: BorderRadius.circular(8),
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                          decoration: BoxDecoration(
                            color: isAllSelected ? const Color(0xFFEFF6FF) : Colors.transparent,
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(
                              color: isAllSelected ? StyleConstants.primaryColor : StyleConstants.borderLight,
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              SizedBox(
                                width: 20,
                                height: 20,
                                child: Checkbox(
                                  value: isAllSelected,
                                  tristate: _selectedIds.isNotEmpty && !isAllSelected,
                                  onChanged: filteredDrafts.isNotEmpty ? (_) => _toggleSelectAll() : null,
                                  activeColor: StyleConstants.primaryColor,
                                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
                                ),
                              ),
                              const SizedBox(width: 8),
                              Text(
                                isAllSelected ? 'Batalkan Semua' : 'Pilih Semua',
                                style: TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w800,
                                  color: isAllSelected ? StyleConstants.primaryColor : StyleConstants.textBody,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(width: 12),

                      // Selected Counter Badge
                      if (_selectedIds.isNotEmpty) ...[
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                          decoration: BoxDecoration(
                            color: const Color(0xFFFEF2F2),
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(color: const Color(0xFFFECACA)),
                          ),
                          child: Text(
                            '${_selectedIds.length} Terpilih',
                            style: const TextStyle(
                              color: Color(0xFFB91C1C),
                              fontWeight: FontWeight.w900,
                              fontSize: 12,
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),

                        // Delete Selected Button
                        ElevatedButton.icon(
                          onPressed: _deleteSelectedDrafts,
                          icon: const Icon(Icons.delete_sweep_rounded, size: 16, color: Colors.white),
                          label: Text(
                            'Hapus Terpilih (${_selectedIds.length})',
                            style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w800),
                          ),
                          style: ElevatedButton.styleFrom(
                            backgroundColor: StyleConstants.dangerColor,
                            foregroundColor: Colors.white,
                            elevation: 0,
                            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                          ),
                        ),
                        const SizedBox(width: 10),
                      ],

                      const Spacer(),

                      // Search Input
                      SizedBox(
                        width: 260,
                        height: 38,
                        child: TextField(
                          controller: _searchController,
                          style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: StyleConstants.textHeading),
                          decoration: InputDecoration(
                            hintText: 'Cari nama / no. HP...',
                            hintStyle: const TextStyle(fontSize: 12, color: StyleConstants.textMuted),
                            prefixIcon: const Icon(Icons.search_rounded, size: 18, color: StyleConstants.textMuted),
                            suffixIcon: _searchController.text.isNotEmpty
                                ? IconButton(
                                    icon: const Icon(Icons.clear_rounded, size: 16),
                                    onPressed: () => _searchController.clear(),
                                  )
                                : null,
                            filled: true,
                            fillColor: const Color(0xFFF1F5F9),
                            contentPadding: const EdgeInsets.symmetric(vertical: 8),
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(8),
                              borderSide: const BorderSide(color: StyleConstants.borderLight),
                            ),
                            enabledBorder: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(8),
                              borderSide: const BorderSide(color: StyleConstants.borderLight),
                            ),
                            focusedBorder: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(8),
                              borderSide: const BorderSide(color: StyleConstants.primaryColor),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),

                      // Purge All Drafts (Danger Outlined)
                      if (_drafts.isNotEmpty)
                        OutlinedButton.icon(
                          onPressed: _deleteAllDrafts,
                          icon: const Icon(Icons.delete_forever_rounded, size: 16, color: StyleConstants.dangerColor),
                          label: const Text('Hapus Semua', style: TextStyle(color: StyleConstants.dangerColor, fontSize: 12, fontWeight: FontWeight.w800)),
                          style: OutlinedButton.styleFrom(
                            side: BorderSide(color: StyleConstants.dangerColor.withValues(alpha: 0.4)),
                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                          ),
                        ),
                    ],
                  ),
                ),

                // 3. DRAFTS LIST OR EMPTY STATE
                Expanded(
                  child: _isLoading
                      ? const Center(
                          child: CircularProgressIndicator(color: StyleConstants.primaryColor),
                        )
                      : filteredDrafts.isEmpty
                          ? Center(
                              child: Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  Container(
                                    padding: const EdgeInsets.all(24),
                                    decoration: const BoxDecoration(
                                      color: Colors.white,
                                      shape: BoxShape.circle,
                                    ),
                                    child: Icon(
                                      _searchQuery.isNotEmpty ? Icons.search_off_rounded : Icons.inventory_2_outlined,
                                      size: 56,
                                      color: const Color(0xFF94A3B8),
                                    ),
                                  ),
                                  const SizedBox(height: 16),
                                  Text(
                                    _searchQuery.isNotEmpty
                                        ? 'Tidak Ditemukan Draft yang Cocok'
                                        : 'Belum Ada Draft Pesanan Tersimpan',
                                    style: const TextStyle(
                                      fontSize: 16,
                                      fontWeight: FontWeight.w900,
                                      color: StyleConstants.textHeading,
                                    ),
                                  ),
                                  const SizedBox(height: 6),
                                  Text(
                                    _searchQuery.isNotEmpty
                                        ? 'Coba kata kunci pencarian nama atau nomor HP lainnya.'
                                        : 'Saat kasir ingin menunda transaksi pelanggan, klik "Simpan Draft" di bilah atas.',
                                    style: const TextStyle(fontSize: 13, color: StyleConstants.textMuted),
                                  ),
                                ],
                              ),
                            )
                          : ListView.separated(
                              padding: const EdgeInsets.all(20),
                              itemCount: filteredDrafts.length,
                              separatorBuilder: (_, __) => const SizedBox(height: 12),
                              itemBuilder: (context, index) {
                                final draft = filteredDrafts[index];
                                final id = draft['id'] as int;
                                final isSelected = _selectedIds.contains(id);
                                final custName = draft['customer_name'] ?? 'Pelanggan Walk-In';
                                final custPhone = draft['customer_phone'] ?? '';
                                final totalAmount = draft['total_amount'] ?? 0;
                                final itemsCount = draft['items_count'] ?? 0;
                                final cashier = draft['user_name'] ?? 'Kasir';
                                final createdAtStr = draft['created_at'] ?? '';
                                final dt = DateTime.tryParse(createdAtStr) ?? DateTime.now();
                                final formattedDate = DateFormat('dd MMM yyyy, HH:mm').format(dt);

                                return AnimatedContainer(
                                  duration: const Duration(milliseconds: 150),
                                  decoration: BoxDecoration(
                                    color: Colors.white,
                                    borderRadius: BorderRadius.circular(14),
                                    border: Border.all(
                                      color: isSelected ? StyleConstants.primaryColor : StyleConstants.borderLight,
                                      width: isSelected ? 1.8 : 1.0,
                                    ),
                                    boxShadow: isSelected
                                        ? [
                                            BoxShadow(
                                              color: StyleConstants.primaryColor.withValues(alpha: 0.12),
                                              blurRadius: 8,
                                              offset: const Offset(0, 3),
                                            ),
                                          ]
                                        : [
                                            BoxShadow(
                                              color: Colors.black.withValues(alpha: 0.02),
                                              blurRadius: 4,
                                              offset: const Offset(0, 2),
                                            ),
                                          ],
                                  ),
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                                    child: Row(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        // Checkbox for selection
                                        Padding(
                                          padding: const EdgeInsets.only(top: 2),
                                          child: SizedBox(
                                            width: 22,
                                            height: 22,
                                            child: Checkbox(
                                              value: isSelected,
                                              onChanged: (val) {
                                                setState(() {
                                                  if (val == true) {
                                                    _selectedIds.add(id);
                                                  } else {
                                                    _selectedIds.remove(id);
                                                  }
                                                });
                                              },
                                              activeColor: StyleConstants.primaryColor,
                                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
                                            ),
                                          ),
                                        ),
                                        const SizedBox(width: 14),

                                        // Customer Avatar
                                        Container(
                                          width: 44,
                                          height: 44,
                                          decoration: BoxDecoration(
                                            color: const Color(0xFFEFF6FF),
                                            borderRadius: BorderRadius.circular(12),
                                            border: Border.all(color: const Color(0xFFBFDBFE)),
                                          ),
                                          child: Center(
                                            child: Text(
                                              custName.isNotEmpty ? custName[0].toUpperCase() : 'P',
                                              style: const TextStyle(
                                                fontSize: 18,
                                                fontWeight: FontWeight.w900,
                                                color: StyleConstants.primaryColor,
                                              ),
                                            ),
                                          ),
                                        ),
                                        const SizedBox(width: 14),

                                        // Main Information Column
                                        Expanded(
                                          child: Column(
                                            crossAxisAlignment: CrossAxisAlignment.start,
                                            children: [
                                              // Customer Name + Badges Row
                                              Row(
                                                children: [
                                                  Text(
                                                    custName,
                                                    style: const TextStyle(
                                                      fontSize: 15,
                                                      fontWeight: FontWeight.w900,
                                                      color: StyleConstants.textHeading,
                                                    ),
                                                  ),
                                                  if (custPhone.isNotEmpty) ...[
                                                    const SizedBox(width: 8),
                                                    Container(
                                                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                                                      decoration: BoxDecoration(
                                                        color: const Color(0xFFF0FDF4),
                                                        borderRadius: BorderRadius.circular(6),
                                                        border: Border.all(color: const Color(0xFFBBF7D0)),
                                                      ),
                                                      child: Row(
                                                        mainAxisSize: MainAxisSize.min,
                                                        children: [
                                                          const Icon(Icons.phone_rounded, size: 11, color: Color(0xFF15803D)),
                                                          const SizedBox(width: 4),
                                                          Text(
                                                            custPhone,
                                                            style: const TextStyle(
                                                              fontSize: 11,
                                                              fontWeight: FontWeight.w800,
                                                              color: Color(0xFF15803D),
                                                            ),
                                                          ),
                                                        ],
                                                      ),
                                                    ),
                                                  ],
                                                  const SizedBox(width: 8),
                                                  Container(
                                                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                                                    decoration: BoxDecoration(
                                                      color: const Color(0xFFF1F5F9),
                                                      borderRadius: BorderRadius.circular(6),
                                                    ),
                                                    child: Row(
                                                      mainAxisSize: MainAxisSize.min,
                                                      children: [
                                                        const Icon(Icons.schedule_rounded, size: 11, color: StyleConstants.textMuted),
                                                        const SizedBox(width: 4),
                                                        Text(
                                                          formattedDate,
                                                          style: const TextStyle(
                                                            fontSize: 11,
                                                            fontWeight: FontWeight.w700,
                                                            color: StyleConstants.textMuted,
                                                          ),
                                                        ),
                                                      ],
                                                    ),
                                                  ),
                                                  const SizedBox(width: 8),
                                                  Container(
                                                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                                                    decoration: BoxDecoration(
                                                      color: const Color(0xFFF1F5F9),
                                                      borderRadius: BorderRadius.circular(6),
                                                    ),
                                                    child: Row(
                                                      mainAxisSize: MainAxisSize.min,
                                                      children: [
                                                        const Icon(Icons.badge_rounded, size: 11, color: StyleConstants.textMuted),
                                                        const SizedBox(width: 4),
                                                        Text(
                                                          cashier,
                                                          style: const TextStyle(
                                                            fontSize: 11,
                                                            fontWeight: FontWeight.w700,
                                                            color: StyleConstants.textMuted,
                                                          ),
                                                        ),
                                                      ],
                                                    ),
                                                  ),
                                                ],
                                              ),
                                              const SizedBox(height: 8),

                                              // Summary Pricing & Items Count
                                              Row(
                                                children: [
                                                  Text(
                                                    formatRp(totalAmount),
                                                    style: StyleConstants.tabularNumbers(
                                                      fontSize: 16.5,
                                                      fontWeight: FontWeight.w900,
                                                      color: const Color(0xFF059669), // Emerald 600
                                                    ),
                                                  ),
                                                  const SizedBox(width: 10),
                                                  Container(
                                                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                                                    decoration: BoxDecoration(
                                                      color: const Color(0xFFF8FAFC),
                                                      borderRadius: BorderRadius.circular(6),
                                                      border: Border.all(color: StyleConstants.borderLight),
                                                    ),
                                                    child: Text(
                                                      '$itemsCount Item Cucian',
                                                      style: const TextStyle(
                                                        fontSize: 11.5,
                                                        fontWeight: FontWeight.w800,
                                                        color: Color(0xFF475569),
                                                      ),
                                                    ),
                                                  ),
                                                ],
                                              ),
                                              const SizedBox(height: 8),

                                              // Breakdown Chips of Items
                                              Wrap(
                                                spacing: 6,
                                                runSpacing: 6,
                                                children: _buildDraftItemsPreview(draft),
                                              ),
                                            ],
                                          ),
                                        ),
                                        const SizedBox(width: 16),

                                        // Right Actions: Resume Order & Delete Button
                                        Column(
                                          crossAxisAlignment: CrossAxisAlignment.end,
                                          children: [
                                            ElevatedButton.icon(
                                              onPressed: () => widget.onResumeDraft(draft),
                                              icon: const Icon(Icons.shopping_cart_checkout_rounded, size: 16, color: Colors.white),
                                              label: const Text(
                                                'Muat ke Kasir',
                                                style: TextStyle(fontWeight: FontWeight.w900, fontSize: 13),
                                              ),
                                              style: ElevatedButton.styleFrom(
                                                backgroundColor: StyleConstants.primaryColor,
                                                foregroundColor: Colors.white,
                                                elevation: 0,
                                                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                                                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                                              ),
                                            ),
                                            const SizedBox(height: 8),
                                            OutlinedButton.icon(
                                              onPressed: () => _deleteSingleDraft(draft),
                                              icon: const Icon(Icons.delete_outline_rounded, size: 15, color: StyleConstants.dangerColor),
                                              label: const Text(
                                                'Hapus Draft',
                                                style: TextStyle(
                                                  color: StyleConstants.dangerColor,
                                                  fontWeight: FontWeight.w800,
                                                  fontSize: 12,
                                                ),
                                              ),
                                              style: OutlinedButton.styleFrom(
                                                side: BorderSide(color: StyleConstants.dangerColor.withValues(alpha: 0.35)),
                                                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                                                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ],
                                    ),
                                  ),
                                );
                              },
                            ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
