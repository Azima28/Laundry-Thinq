import 'dart:async';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:http/http.dart' as http;
import 'package:qr_flutter/qr_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../database/models/database_helper.dart';
import '../../database/models/order_model.dart';
import '../../database/models/machine_model.dart';
import '../../database/models/transaction_model.dart';
import '../../database/models/user_model.dart';
import '../../transactions/transaction_repository.dart';
import '../../transactions/order_repository.dart';
import '../../transactions/user_repository.dart';
import '../../services/machine_status_service.dart';
import '../../services/midtrans_service.dart';
import '../../services/qris_polling_service.dart';
import '../../utils/currency_format.dart';
import '../../utils/pdf_export_helper.dart';
import '../../utils/style_constants.dart';
import '../../utils/globals.dart';
import '../../utils/tub_note_helper.dart';
import '../../utils/revenue_lock_manager.dart';
import '../../utils/history_search_helper.dart';
import '../../utils/receipt_payment_helper.dart';
import '../orders/receipt_screen.dart';

class GlobalHistoryScreen extends StatefulWidget {
  final String initialCategoryTab; // 'buku_besar', 'order', 'cuci', 'pengering', 'gosok'
  final bool showAppBar;
  const GlobalHistoryScreen({
    super.key,
    this.initialCategoryTab = 'buku_besar',
    this.showAppBar = false,
  });

  @override
  State<GlobalHistoryScreen> createState() => _GlobalHistoryScreenState();
}

class _GlobalHistoryScreenState extends State<GlobalHistoryScreen> {
  final DatabaseHelper _db = DatabaseHelper.instance;
  final OrderRepository _orderRepo = OrderRepository();
  final UserRepository _userRepo = UserRepository();

  bool _isLoading = true;
  DateTime _selectedDate = DateTime.now();
  late String _mainCategory; // 'buku_besar', 'order', 'cuci', 'pengering', 'gosok'

  // --- Cashier / User Filter ---
  List<UserModel> _usersList = [];
  Map<int, String> _userNameMap = {};
  int? _selectedUserId; // null = Semua Kasir / All Users
  bool _hasInitializedUser = false;

  // --- Sub-filters for Buku Besar ---
  String _bukuBesarSubTab = 'semua'; // 'semua', 'cuci', 'pengering', 'toko', 'gosok', 'gratis', 'pengeluaran'

  // --- Search & Status Filters ---
  String _statusFilter = 'Semua'; // 'Semua', 'Pending', 'Proses', 'Selesai'
  String _paymentFilter = 'Semua'; // 'Semua', 'Lunas', 'Belum Lunas', 'Cicilan'
  final TextEditingController _searchCtrl = TextEditingController();
  Set<String> _selectedMachineFilter = {}; // Multi-select machine filter set

  // --- Data Containers ---
  int _totalPengeluaran = 0;
  _CategoryData _laundry = _CategoryData();
  _CategoryData _gosokData = _CategoryData();

  List<Map<String, dynamic>> _cuciLedgerList = [];
  List<Map<String, dynamic>> _keringLedgerList = [];
  List<Map<String, dynamic>> _tokoLedgerList = [];
  List<Map<String, dynamic>> _gosokList = [];
  List<Map<String, dynamic>> _gratisLedgerList = [];
  List<Map<String, dynamic>> _pengeluaranList = [];
  List<Map<String, dynamic>> _combinedLedgerEntries = [];
  List<Map<String, dynamic>> _stockLogsList = [];

  List<Order> _allOrders = [];
  List<Order> _ironOrders = [];

  List<MachineCycleRow> _cuciCycleRows = [];
  List<MachineCycleRow> _dryerCycleRows = [];

  List<MachineModel> _washerMachines = [];
  List<MachineModel> _dryerMachines = [];
  Map<int, String> _machineNameMap = {};
  Map<String, int> _washerUsageCountMap = {};
  Map<String, int> _dryerUsageCountMap = {};
  Map<int, List<Map<String, dynamic>>> _allUsagesByOrderId = {};
  List<Map<String, dynamic>> _washerUsageHistory = [];
  List<Map<String, dynamic>> _dryerUsageHistory = [];
  bool _isRegeneratingQris = false;
  bool _isSavingSettlement = false;

  @override
  void initState() {
    super.initState();
    _mainCategory = widget.initialCategoryTab;
    RevenueLockManager.instance.checkIsAdmin();
    RevenueLockManager.instance.isUnlockedNotifier.addListener(_onRevenueLockChanged);
    _searchCtrl.addListener(() => setState(() {}));
    QrisPollingService.instance.updates.addListener(_onQrisUpdate);
    _loadAllData();
  }

  @override
  void dispose() {
    RevenueLockManager.instance.isUnlockedNotifier.removeListener(_onRevenueLockChanged);
    _searchCtrl.dispose();
    QrisPollingService.instance.updates.removeListener(_onQrisUpdate);
    super.dispose();
  }

  void _onRevenueLockChanged() {
    if (mounted) setState(() {});
  }

  void _onQrisUpdate() {
    if (mounted) _loadAllData();
  }

  bool _isCuciItem(OrderItem it) {
    final mType = (it.machineType ?? '').toLowerCase();
    if (mType == 'cuci') return true;
    if (mType == 'pengering' || mType == 'gosok' || mType == 'toko') return false;
    final name = it.itemName.toLowerCase();
    return name.contains('cuci') ||
        name.contains('wash') ||
        name.contains('basah');
  }

  bool _isPengeringItem(OrderItem it) {
    final mType = (it.machineType ?? '').toLowerCase();
    if (mType == 'pengering') return true;
    if (mType == 'cuci' || mType == 'gosok' || mType == 'toko') return false;
    final name = it.itemName.toLowerCase();
    return name.contains('kering') ||
        name.contains('pengering') ||
        name.contains('dry') ||
        name.contains('jemur');
  }

  bool _isGosokItem(OrderItem it, Set<int?> ironItemIds) {
    final mType = (it.machineType ?? '').toLowerCase();
    if (mType == 'gosok' || mType == 'iron') return true;
    if (mType == 'cuci' || mType == 'pengering' || mType == 'toko') return false;
    final name = it.itemName.toLowerCase();
    return ironItemIds.contains(it.itemId) ||
        name.contains('gosok') ||
        name.contains('setrika') ||
        name.contains('iron') ||
        name.contains('uap') ||
        name.contains('rapi');
  }

  Future<void> _loadAllData() async {
    setState(() => _isLoading = true);
    final dateStr = DateFormat('yyyy-MM-dd').format(_selectedDate);

    try {
      // 0. Load Registered Users / Cashiers
      final users = await _userRepo.getAllUsers();
      final Map<int, String> userNameMap = {
        for (var u in users)
          if (u.id != null) u.id!: u.username
      };

      // Set default selected cashier to currently logged in user on first load
      if (!_hasInitializedUser) {
        final prefs = await SharedPreferences.getInstance();
        final loggedInUserId = prefs.getInt('user_id');
        if (loggedInUserId != null && userNameMap.containsKey(loggedInUserId)) {
          _selectedUserId = loggedInUserId;
        }
        _hasInitializedUser = true;
      }

      // 1. Load All Registered Machines
      final machines = await _db.getAllMachines();
      final Map<int, String> machineNameMap = {
        for (var m in machines)
          if (m.id != null) m.id!: m.name
      };

      final washerMachines = machines.where((m) => m.machineType.toLowerCase() == 'cuci').toList();
      final dryerMachines = machines.where((m) => m.machineType.toLowerCase() == 'pengering').toList();

      // 2. Load Pengeluaran
      final expenses = await _db.getExpensesByDate(dateStr);
      int totalPengeluaran = 0;
      List<Map<String, dynamic>> pengeluaranList = [];
      for (var exp in expenses) {
        totalPengeluaran += (exp['amount'] as int);
        pengeluaranList.add({
          'id': exp['id'],
          'title': exp['name'],
          'category': 'Pengeluaran Kas',
          'amount': exp['amount'],
          'type': 'expense',
          'status': 'PENGELUARAN',
          'payment_method': 'Tunai',
          'time': DateFormat('HH:mm').format(DateTime.parse(exp['created_at'])),
          'timestamp': DateTime.parse(exp['created_at']),
        });
      }

      // 3. Load Machine Usage History (for mapping assigned machine logs)
      final allWasherUsages = await _db.getMachineUsageHistory(type: 'cuci');
      final dayWasherUsages = allWasherUsages.where((record) {
        final startedAt = DateTime.parse(record['started_at'] as String).toLocal();
        return startedAt.year == _selectedDate.year &&
            startedAt.month == _selectedDate.month &&
            startedAt.day == _selectedDate.day;
      }).toList();

      final allDryerUsages = await _db.getMachineUsageHistory(type: 'pengering');
      final dayDryerUsages = allDryerUsages.where((record) {
        final startedAt = DateTime.parse(record['started_at'] as String).toLocal();
        return startedAt.year == _selectedDate.year &&
            startedAt.month == _selectedDate.month &&
            startedAt.day == _selectedDate.day;
      }).toList();

      // Count successful/active activations per machine on selected date (exclude Cancelled/Failed)
      final Map<String, int> washerUsageCountMap = {
        for (var m in washerMachines) m.name: 0
      };
      for (var u in dayWasherUsages) {
        final st = (u['status']?.toString() ?? '').trim().toLowerCase();
        if (st == 'cancelled' || st == 'canceled' || st == 'failed') continue;
        final mName = u['machine_name']?.toString() ?? '';
        washerUsageCountMap[mName] = (washerUsageCountMap[mName] ?? 0) + 1;
      }

      final Map<String, int> dryerUsageCountMap = {
        for (var m in dryerMachines) m.name: 0
      };
      for (var u in dayDryerUsages) {
        final st = (u['status']?.toString() ?? '').trim().toLowerCase();
        if (st == 'cancelled' || st == 'canceled' || st == 'failed') continue;
        final mName = u['machine_name']?.toString() ?? '';
        dryerUsageCountMap[mName] = (dryerUsageCountMap[mName] ?? 0) + 1;
      }

      final allUsages = await _db.getMachineUsageHistory();
      final Map<int, List<Map<String, dynamic>>> allUsagesByOrderId = {};
      for (var u in allUsages) {
        final orderId = u['order_id'] as int?;
        if (orderId != null) {
          allUsagesByOrderId.putIfAbsent(orderId, () => []).add(u);
        }
      }

      // 4. Load Orders for the day (filtered by cashier/user if selected)
      var orders = await _db.getOrdersByDate(dateStr);
      if (_selectedUserId != null) {
        orders = orders.where((o) => o.userId == _selectedUserId).toList();
      }
      final allTransactions = await TransactionRepository().getAllTransactions();
      final ironItemIds = allTransactions
          .where((t) => t.type == TransactionType.iron)
          .map((t) => t.id)
          .toSet();

      _CategoryData laundry = _CategoryData();
      _CategoryData gosok = _CategoryData();
      List<Map<String, dynamic>> cuciLedgerList = [];
      List<Map<String, dynamic>> keringLedgerList = [];
      List<Map<String, dynamic>> tokoLedgerList = [];
      List<Map<String, dynamic>> gosokList = [];
      List<Map<String, dynamic>> gratisLedgerList = [];
      List<Map<String, dynamic>> allOrdersList = [];

      List<Order> ironOrders = [];

      for (var order in orders) {
        final bool hasCuci = order.items.any((it) => _isCuciItem(it));
        final bool hasPengering = order.items.any((it) => _isPengeringItem(it));
        final bool hasGosok = order.items.any((it) => _isGosokItem(it, ironItemIds));

        if (hasGosok) ironOrders.add(order);

        bool isPureGosok = order.items.isNotEmpty &&
            order.items.every((item) => ironItemIds.contains(item.itemId));

        int unpaid = (order.totalAmount - order.paidAmount).clamp(0, order.totalAmount);

        final bool isFreeOrFullyPaid = order.totalAmount <= 0 || order.isPaid || unpaid == 0;
        String paymentStatus = 'Lunas';
        if (isFreeOrFullyPaid) {
          paymentStatus = order.totalAmount <= 0 ? 'Gratis / Lunas' : 'Lunas';
        } else if (order.paidAmount == 0) {
          paymentStatus = 'Belum Bayar';
        } else if (unpaid > 0) {
          paymentStatus = 'Cicilan (Sisa ${formatRp(unpaid)})';
        }

        _CategoryData target = isPureGosok ? gosok : laundry;
        target.totalPendapatan += order.totalAmount;
        target.totalDiterima += order.paidAmount;
        if (unpaid > 0) {
          target.totalPiutang += unpaid;
        }

        if (isFreeOrFullyPaid) {
          target.countLunas++;
        } else if (order.paidAmount == 0) {
          target.countBelum++;
        } else {
          target.countCicilan++;
        }

        if (order.paidAmount > 0) {
          final pmLower = order.paymentMethod.toLowerCase();
          if (pmLower.contains('qris') || pmLower.contains('transfer')) {
            target.totalQRIS += order.paidAmount;
          } else {
            // Cash / Tunai / Bayar Setengah (DP Tunai) -> Cash ledger (matches Rust backend!)
            target.totalCash += order.paidAmount;
          }
        }

        String categoryName = 'Layanan Cuci';
        if (hasCuci && hasPengering) {
          categoryName = 'Cuci & Pengering';
        } else if (hasCuci) {
          categoryName = 'Layanan Cuci';
        } else if (hasPengering) {
          categoryName = 'Layanan Pengering';
        } else if (isPureGosok || hasGosok) {
          categoryName = 'Setrika / Gosok';
        } else {
          categoryName = 'Produk Toko';
        }

        final orderSummaryData = {
          'id': order.id,
          'title': order.customerName,
          'category': categoryName,
          'status': paymentStatus,
          'payment_method': order.paymentMethod.toUpperCase(),
          'income_amount': order.paidAmount,
          'total_order': order.totalAmount,
          'type': 'income',
          'time': DateFormat('HH:mm').format(order.orderDate),
          'timestamp': order.orderDate,
          'items_count': order.items.fold<int>(0, (s, it) => s + it.quantity),
          'order_obj': order,
        };

        // All Orders list holds 1 row per transaction slip
        allOrdersList.add(orderSummaryData);

        if (order.items.isEmpty) {
          cuciLedgerList.add(orderSummaryData);
        } else {
          for (var item in order.items) {
            final bool isGratis = item.price == 0 || item.itemName.toLowerCase().contains('gratis');
            final bool isCuci = !isGratis && _isCuciItem(item);
            final bool isPengering = _isPengeringItem(item);
            final bool isGosok = _isGosokItem(item, ironItemIds);
            final bool isToko = !isGratis && !isCuci && !isPengering && !isGosok;

            String catName = 'Layanan Cuci';
            if (isGratis) {
              catName = 'Cuci Gratis';
            } else if (isCuci) {
              catName = 'Layanan Cuci';
            } else if (isPengering) {
              catName = 'Layanan Pengering';
            } else if (isGosok) {
              catName = 'Setrika / Gosok';
            } else {
              catName = 'Produk Toko';
            }

            final int itemSubtotal = order.effectiveItemSubtotal(item);
            int itemPaid = 0;
            if (order.totalAmount > 0 && itemSubtotal > 0) {
              itemPaid = ((itemSubtotal / order.totalAmount) * order.paidAmount).round();
            }

            final String rawNote = TubNoteHelper.formatForDisplay(
              item.note,
              itemName: item.itemName,
              machineType: item.machineType,
            );
            final itemData = {
              'id': order.id,
              'title': rawNote.isNotEmpty
                  ? '${order.customerName} • ${item.quantity}x ${item.itemName} ($rawNote)'
                  : '${order.customerName} • ${item.quantity}x ${item.itemName}',
              'category': catName,
              'status': isGratis ? 'Gratis' : paymentStatus,
              'payment_method': order.paymentMethod.toUpperCase(),
              'income_amount': itemPaid,
              'total_order': itemSubtotal,
              'type': 'income',
              'time': DateFormat('HH:mm').format(order.orderDate),
              'timestamp': order.orderDate,
              'items_count': item.quantity,
              'order_obj': order,
            };

            if (isGratis) gratisLedgerList.add(itemData);
            if (isCuci) cuciLedgerList.add(itemData);
            if (isPengering) keringLedgerList.add(itemData);
            if (isGosok) gosokList.add(itemData);
            if (isToko) tokoLedgerList.add(itemData);
          }
        }
      }

      // Combine and sort ledger entries by timestamp ascending (earliest first so earliest order gets index #1)
      final combined = <Map<String, dynamic>>[
        ...allOrdersList,
        ...pengeluaranList,
      ];
      combined.sort((a, b) => (a['timestamp'] as DateTime).compareTo(b['timestamp'] as DateTime));
      cuciLedgerList.sort((a, b) => (a['timestamp'] as DateTime).compareTo(b['timestamp'] as DateTime));
      keringLedgerList.sort((a, b) => (a['timestamp'] as DateTime).compareTo(b['timestamp'] as DateTime));
      tokoLedgerList.sort((a, b) => (a['timestamp'] as DateTime).compareTo(b['timestamp'] as DateTime));
      gosokList.sort((a, b) => (a['timestamp'] as DateTime).compareTo(b['timestamp'] as DateTime));
      gratisLedgerList.sort((a, b) => (a['timestamp'] as DateTime).compareTo(b['timestamp'] as DateTime));
      pengeluaranList.sort((a, b) => (a['timestamp'] as DateTime).compareTo(b['timestamp'] as DateTime));

      orders.sort((a, b) => a.orderDate.compareTo(b.orderDate));
      ironOrders.sort((a, b) => a.orderDate.compareTo(b.orderDate));

      // 5. Load Stock Update / Restock Logs for the day (filtered by cashier/user if selected)
      final stockLogs = await _db.getStockLogsByDate(dateStr, userId: _selectedUserId);

      // Find cross-day orders for usages that ran on _selectedDate but whose orders were created on previous dates
      final existingOrderIds = orders.map((o) => o.id).toSet();
      final missingOrderIds = <int>{};
      for (var u in dayWasherUsages) {
        final oid = u['order_id'] as int?;
        if (oid != null && !existingOrderIds.contains(oid)) {
          missingOrderIds.add(oid);
        }
      }
      for (var u in dayDryerUsages) {
        final oid = u['order_id'] as int?;
        if (oid != null && !existingOrderIds.contains(oid)) {
          missingOrderIds.add(oid);
        }
      }

      final Map<int, Order> crossDayOrders = {};
      for (var oid in missingOrderIds) {
        final o = await _db.getOrder(oid);
        if (o != null) {
          if (_selectedUserId == null || o.userId == _selectedUserId) {
            crossDayOrders[oid] = o;
          }
        }
      }

      final cuciCycleRows = _generateMachineCycleRows(
        dayOrders: orders,
        crossDayOrders: crossDayOrders,
        dayMachineUsages: dayWasherUsages,
        allUsagesByOrderId: allUsagesByOrderId,
        machineType: 'cuci',
      );

      final dryerCycleRows = _generateMachineCycleRows(
        dayOrders: orders,
        crossDayOrders: crossDayOrders,
        dayMachineUsages: dayDryerUsages,
        allUsagesByOrderId: allUsagesByOrderId,
        machineType: 'pengering',
      );

      if (mounted) {
        setState(() {
          _totalPengeluaran = totalPengeluaran;
          _laundry = laundry;
          _gosokData = gosok;
          _pengeluaranList = pengeluaranList;
          _cuciLedgerList = cuciLedgerList;
          _keringLedgerList = keringLedgerList;
          _tokoLedgerList = tokoLedgerList;
          _gosokList = gosokList;
          _gratisLedgerList = gratisLedgerList;
          _combinedLedgerEntries = combined;
          _stockLogsList = stockLogs;

          _allOrders = orders;
          _ironOrders = ironOrders;

          _cuciCycleRows = cuciCycleRows;
          _dryerCycleRows = dryerCycleRows;

          _usersList = users;
          _userNameMap = userNameMap;

          _washerMachines = washerMachines;
          _dryerMachines = dryerMachines;
          _machineNameMap = machineNameMap;
          _washerUsageCountMap = washerUsageCountMap;
          _dryerUsageCountMap = dryerUsageCountMap;
          _allUsagesByOrderId = allUsagesByOrderId;

          _washerUsageHistory = dayWasherUsages;
          _dryerUsageHistory = dayDryerUsages;

          _isLoading = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() => _isLoading = false);
      }
    }
  }

  String _getMachineInfoForOrder(Order order, {String defaultCategory = 'cuci'}) {
    final usages = _allUsagesByOrderId[order.id] ?? [];

    // Count how many items of this category are in the order
    int totalTargetQty = 0;
    for (var it in order.items) {
      if (defaultCategory == 'cuci' && _isCuciItem(it)) {
        totalTargetQty += it.quantity;
      } else if (defaultCategory == 'pengering' && _isPengeringItem(it)) {
        totalTargetQty += it.quantity;
      }
    }
    if (totalTargetQty == 0) totalTargetQty = 1;

    if (usages.isNotEmpty) {
      final machineNames = usages.map((u) => u['machine_name']?.toString() ?? 'Mesin').toSet().join(', ');
      final int runsCount = usages.length;

      if (runsCount >= totalTargetQty) {
        return '$machineNames ($runsCount/$totalTargetQty Siklus)';
      } else {
        return '$machineNames ($runsCount/$totalTargetQty Dihidupkan)';
      }
    }

    // Check assignedMachineId in order
    if (order.assignedMachineId != null && _machineNameMap.containsKey(order.assignedMachineId)) {
      return '${_machineNameMap[order.assignedMachineId]!} (1x Dihidupkan)';
    }

    // Fallback queue status
    final s = order.status.toLowerCase();
    if (s == 'completed' || s == 'selesai' || s == 'siap diambil') {
      return 'Selesai / Sukses';
    } else if (s == 'proses' || s == 'processing') {
      return 'Sedang Dikerjakan';
    } else {
      return defaultCategory == 'pengering' ? 'Antrian Pengering (Belum Dihidupkan)' : 'Antrian Cuci (Belum Dihidupkan)';
    }
  }

  bool _isUsageForType(Map<String, dynamic> u, String machineType) {
    final mId = u['machine_id'] as int?;
    final mName = (u['machine_name']?.toString() ?? '').toLowerCase();
    if (machineType == 'cuci') {
      if (mId != null && mId != 0) {
        if (_washerMachines.any((m) => m.id == mId)) return true;
        if (_dryerMachines.any((m) => m.id == mId)) return false;
      }
      return mName.contains('cuci') || mName.contains('wash');
    } else {
      if (mId != null && mId != 0) {
        if (_dryerMachines.any((m) => m.id == mId)) return true;
        if (_washerMachines.any((m) => m.id == mId)) return false;
      }
      return mName.contains('kering') || mName.contains('pengering') || mName.contains('dry');
    }
  }

  List<MachineCycleRow> _generateMachineCycleRows({
    required List<Order> dayOrders,
    required Map<int, Order> crossDayOrders,
    required List<Map<String, dynamic>> dayMachineUsages,
    required Map<int, List<Map<String, dynamic>>> allUsagesByOrderId,
    required String machineType,
  }) {
    final List<MachineCycleRow> rows = [];
    final bool isCuci = machineType == 'cuci';

    // 1. Process orders created on _selectedDate
    for (var order in dayOrders) {
      final matchingItems = order.items.where((it) {
        return isCuci ? _isCuciItem(it) : _isPengeringItem(it);
      }).toList();

      if (matchingItems.isEmpty) continue;

      final int targetCycles = matchingItems.fold<int>(0, (s, it) => s + it.quantity);
      if (targetCycles <= 0) continue;

      final tubNotes = TubNoteHelper.getOrderTubNotes(order, machineType: machineType);
      final generalNotes = matchingItems
          .map((it) => TubNoteHelper.cleanCustomerNote(it.note))
          .where((n) => n.isNotEmpty)
          .toSet()
          .join(' • ');
      final String primaryItemName = matchingItems.map((it) => it.itemName).toSet().join(', ');

      final int categoryTotalAmount = matchingItems.fold<int>(0, (s, it) => s + (it.price * it.quantity));
      final int cycleShare = (categoryTotalAmount / targetCycles).round();

      final usages = (allUsagesByOrderId[order.id] ?? [])
          .where((u) {
            final st = (u['status']?.toString() ?? '').trim().toLowerCase();
            if (st == 'cancelled' || st == 'canceled' || st == 'failed') return false;
            return _isUsageForType(u, machineType);
          })
          .toList();
      usages.sort((a, b) => (a['started_at'] as String).compareTo(b['started_at'] as String));

      final int executedCount = usages.length;

      // Add executed cycle rows
      for (int i = 0; i < executedCount; i++) {
        final u = usages[i];
        final dt = DateTime.parse(u['started_at'] as String).toLocal();
        final cycleNum = i + 1;
        final bool isExtra = cycleNum > targetCycles;
        final String tub = (i < tubNotes.length && tubNotes[i].isNotEmpty) ? tubNotes[i] : '';

        rows.add(MachineCycleRow(
          order: order,
          cycleIndex: cycleNum,
          totalCycles: targetCycles,
          isExtraCycle: isExtra,
          usageHistoryId: u['id'] as int?,
          machineId: u['machine_id'] as int?,
          machineName: u['machine_name']?.toString(),
          startedAt: dt,
          usageStatus: u['status']?.toString() ?? 'Success',
          tubWeight: tub,
          generalNote: generalNotes,
          itemName: primaryItemName,
          cycleShareAmount: cycleShare,
          orderTotalAmount: order.totalAmount,
        ));
      }

      // Add remaining unexecuted cycle rows as Queue
      if (executedCount < targetCycles) {
        for (int c = executedCount + 1; c <= targetCycles; c++) {
          final String tub = ((c - 1) < tubNotes.length && tubNotes[c - 1].isNotEmpty) ? tubNotes[c - 1] : '';
          rows.add(MachineCycleRow(
            order: order,
            cycleIndex: c,
            totalCycles: targetCycles,
            isExtraCycle: false,
            usageHistoryId: null,
            machineId: null,
            machineName: null, // Antrian!
            startedAt: null,
            usageStatus: 'Antrian',
            tubWeight: tub,
            generalNote: generalNotes,
            itemName: primaryItemName,
            cycleShareAmount: cycleShare,
            orderTotalAmount: order.totalAmount,
          ));
        }
      }
    }

    // 2. Cross-day orders: Check usages that started on _selectedDate whose orders were placed on a different date
    final existingOrderIds = dayOrders.map((o) => o.id).toSet();
    final processedCrossDayUsageIds = <int>{};

    for (var u in dayMachineUsages) {
      final oid = u['order_id'] as int?;
      final uId = u['id'] as int?;
      if (oid == null || existingOrderIds.contains(oid)) continue;
      if (uId != null && processedCrossDayUsageIds.contains(uId)) continue;
      if (!_isUsageForType(u, machineType)) continue;

      final order = crossDayOrders[oid];
      if (order == null) continue;

      final matchingItems = order.items.where((it) {
        return isCuci ? _isCuciItem(it) : _isPengeringItem(it);
      }).toList();
      final int targetCycles = matchingItems.isNotEmpty
          ? matchingItems.fold<int>(0, (s, it) => s + it.quantity)
          : 1;

      final tubNotes = TubNoteHelper.getOrderTubNotes(order, machineType: machineType);
      final generalNotes = matchingItems
          .map((it) => TubNoteHelper.cleanCustomerNote(it.note))
          .where((n) => n.isNotEmpty)
          .toSet()
          .join(' • ');
      final String primaryItemName = matchingItems.isNotEmpty
          ? matchingItems.map((it) => it.itemName).toSet().join(', ')
          : (isCuci ? 'Layanan Cuci' : 'Layanan Pengering');

      final int categoryTotalAmount = matchingItems.fold<int>(0, (s, it) => s + (it.price * it.quantity));
      final int cycleShare = targetCycles > 0 ? (categoryTotalAmount / targetCycles).round() : order.totalAmount;

      final allOrderUsages = (allUsagesByOrderId[oid] ?? [])
          .where((usage) => _isUsageForType(usage, machineType))
          .toList();
      allOrderUsages.sort((a, b) => (a['started_at'] as String).compareTo(b['started_at'] as String));

      final usageIdx = allOrderUsages.indexWhere((usage) => usage['id'] == u['id']);
      final cycleNum = (usageIdx >= 0) ? (usageIdx + 1) : 1;
      final bool isExtra = cycleNum > targetCycles;
      final String tub = ((cycleNum - 1) < tubNotes.length && tubNotes[cycleNum - 1].isNotEmpty) ? tubNotes[cycleNum - 1] : '';

      rows.add(MachineCycleRow(
        order: order,
        cycleIndex: cycleNum,
        totalCycles: targetCycles,
        isExtraCycle: isExtra,
        usageHistoryId: u['id'] as int?,
        machineId: u['machine_id'] as int?,
        machineName: u['machine_name']?.toString(),
        startedAt: DateTime.parse(u['started_at'] as String).toLocal(),
        usageStatus: u['status']?.toString() ?? 'Success',
        tubWeight: tub,
        generalNote: generalNotes,
        itemName: primaryItemName,
        cycleShareAmount: cycleShare,
        orderTotalAmount: order.totalAmount,
      ));

      if (uId != null) processedCrossDayUsageIds.add(uId);
    }

    // 3. Sort chronologically
    rows.sort((a, b) => a.displayTime.compareTo(b.displayTime));
    return rows;
  }

  Future<void> _selectDate() async {
    final DateTime? picked = await showDatePicker(
      context: context,
      initialDate: _selectedDate,
      firstDate: DateTime(2020),
      lastDate: DateTime.now().add(const Duration(days: 365)),
    );
    if (picked != null && picked != _selectedDate) {
      setState(() => _selectedDate = picked);
      _loadAllData();
    }
  }

  void _changeDateBy(int days) {
    setState(() {
      _selectedDate = _selectedDate.add(Duration(days: days));
    });
    _loadAllData();
  }

  // ==========================================
  // EXPORT PDF MODAL DIALOG
  // ==========================================
  Future<void> _showExportPdfDialog() async {
    final bool canSeeRevenue = RevenueLockManager.instance.isRevenueVisible();
    if (!canSeeRevenue) {
      final unlocked = await RevenueLockManager.instance.promptUnlock(context);
      if (!unlocked) return;
    }

    if (!mounted) return;
    showDialog(
      context: context,
      builder: (context) {
        return AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          backgroundColor: Colors.white,
          surfaceTintColor: Colors.white,
          title: const Row(
            children: [
              Icon(Icons.picture_as_pdf_rounded, color: StyleConstants.dangerColor, size: 22),
              SizedBox(width: 10),
              Text('Ekspor Buku Besar (PDF)', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 16)),
            ],
          ),
          content: SizedBox(
            width: 420,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Pilih format rentang waktu pembukuan yang ingin diekspor:',
                  style: TextStyle(fontSize: 13, color: StyleConstants.textBody),
                ),
                const SizedBox(height: 16),
                ListTile(
                  contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                  tileColor: const Color(0xFFF8FAFC),
                  leading: const Icon(Icons.today_rounded, color: StyleConstants.primaryColor),
                  title: const Text('Laporan Harian (Hari Ini)', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13.5)),
                  subtitle: Text(DateFormat('dd MMMM yyyy').format(_selectedDate), style: const TextStyle(fontSize: 12)),
                  trailing: const Icon(Icons.arrow_forward_ios_rounded, size: 14),
                  onTap: () {
                    Navigator.pop(context);
                    PdfExportHelper.exportLedgerToPdf(
                      context: context,
                      startDate: _selectedDate,
                      endDate: _selectedDate,
                    );
                  },
                ),
                const SizedBox(height: 8),
                ListTile(
                  contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                  tileColor: const Color(0xFFF8FAFC),
                  leading: const Icon(Icons.date_range_rounded, color: StyleConstants.secondaryColor),
                  title: const Text('Laporan Mingguan (7 Hari Terakhir)', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13.5)),
                  subtitle: Text(
                    '${DateFormat('dd MMM').format(_selectedDate.subtract(const Duration(days: 6)))} - ${DateFormat('dd MMM yyyy').format(_selectedDate)}',
                    style: const TextStyle(fontSize: 12),
                  ),
                  trailing: const Icon(Icons.arrow_forward_ios_rounded, size: 14),
                  onTap: () {
                    Navigator.pop(context);
                    PdfExportHelper.exportLedgerToPdf(
                      context: context,
                      startDate: _selectedDate.subtract(const Duration(days: 6)),
                      endDate: _selectedDate,
                    );
                  },
                ),
                const SizedBox(height: 8),
                ListTile(
                  contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                  tileColor: const Color(0xFFF8FAFC),
                  leading: const Icon(Icons.calendar_month_rounded, color: StyleConstants.successColor),
                  title: const Text('Laporan Bulanan Penuh', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13.5)),
                  subtitle: Text(DateFormat('MMMM yyyy').format(_selectedDate), style: const TextStyle(fontSize: 12)),
                  trailing: const Icon(Icons.arrow_forward_ios_rounded, size: 14),
                  onTap: () {
                    Navigator.pop(context);
                    final firstDay = DateTime(_selectedDate.year, _selectedDate.month, 1);
                    final lastDay = DateTime(_selectedDate.year, _selectedDate.month + 1, 0);
                    PdfExportHelper.exportLedgerToPdf(
                      context: context,
                      startDate: firstDay,
                      endDate: lastDay,
                    );
                  },
                ),
                const SizedBox(height: 8),
                ListTile(
                  contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                  tileColor: const Color(0xFFF8FAFC),
                  leading: const Icon(Icons.tune_rounded, color: Color(0xFFE11D48)),
                  title: const Text('Pilih Rentang Tanggal Bebas...', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13.5)),
                  trailing: const Icon(Icons.arrow_forward_ios_rounded, size: 14),
                  onTap: () async {
                    Navigator.pop(context);
                    final pickedRange = await showDateRangePicker(
                      context: context,
                      firstDate: DateTime(2020),
                      lastDate: DateTime.now().add(const Duration(days: 365)),
                      initialDateRange: DateTimeRange(
                        start: _selectedDate.subtract(const Duration(days: 7)),
                        end: _selectedDate,
                      ),
                    );
                    if (pickedRange != null && context.mounted) {
                      PdfExportHelper.exportLedgerToPdf(
                        context: context,
                        startDate: pickedRange.start,
                        endDate: pickedRange.end,
                      );
                    }
                  },
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Batal', style: TextStyle(color: StyleConstants.textMuted)),
            ),
          ],
        );
      },
    );
  }

  // ==========================================
  // IOT ACTIVATION LOGS & STATISTICS MODAL
  // ==========================================
  void _showMachineIoTAndStatsModal(String machineType) {
    final isWasher = machineType == 'cuci';
    final usageList = isWasher ? _washerUsageHistory : _dryerUsageHistory;
    final title = isWasher ? 'Log Aktivasi & Statistik Mesin Cuci' : 'Log Aktivasi & Statistik Mesin Pengering';
    final icon = isWasher ? Icons.local_laundry_service_rounded : Icons.wb_sunny_rounded;
    final color = isWasher ? StyleConstants.primaryColor : const Color(0xFFF59E0B);

    int totalUsage = usageList.length;
    int countSuccess = 0;
    int countFailed = 0;
    int countSended = 0;
    Map<String, int> machineCount = {};

    for (var record in usageList) {
      final status = record['status'] as String? ?? 'Success';
      if (status == 'Success') {
        countSuccess++;
      } else if (status == 'Failed') {
        countFailed++;
      } else {
        countSended++;
      }

      final name = record['machine_name'] as String? ?? 'Mesin Tak Dikenal';
      machineCount[name] = (machineCount[name] ?? 0) + 1;
    }

    final successRate = totalUsage > 0 ? ((countSuccess / totalUsage) * 100).toStringAsFixed(1) : '0';

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => DraggableScrollableSheet(
        initialChildSize: 0.85,
        minChildSize: 0.5,
        maxChildSize: 0.95,
        builder: (_, scrollController) => Container(
          decoration: const BoxDecoration(
            color: Color(0xFFF8FAFC),
            borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
          ),
          child: Column(
            children: [
              Container(
                margin: const EdgeInsets.only(top: 12, bottom: 8),
                width: 40,
                height: 4,
                decoration: BoxDecoration(color: Colors.grey[300], borderRadius: BorderRadius.circular(2)),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                child: Row(
                  children: [
                    Icon(icon, color: color, size: 24),
                    const SizedBox(width: 10),
                    Text(title, style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w900, color: StyleConstants.textHeading)),
                    const Spacer(),
                    IconButton(icon: const Icon(Icons.close_rounded), onPressed: () => Navigator.pop(ctx)),
                  ],
                ),
              ),
              const Divider(height: 1),
              Expanded(
                child: ListView(
                  controller: scrollController,
                  padding: const EdgeInsets.all(20),
                  children: [
                    // Summary KPI Cards
                    Row(
                      children: [
                        Expanded(child: _mStatCard('Total\nAktivasi IoT', '$totalUsage kali', color, Icons.repeat_rounded)),
                        const SizedBox(width: 10),
                        Expanded(child: _mStatCard('Tingkat\nSukses Sinyal', '$successRate%', StyleConstants.successColor, Icons.check_circle_rounded)),
                        const SizedBox(width: 10),
                        Expanded(child: _mStatCard('Unit\nAktif', '${machineCount.length} Mesin', StyleConstants.secondaryColor, Icons.precision_manufacturing_rounded)),
                      ],
                    ),
                    const SizedBox(height: 16),

                    // Activation Breakdown
                    Container(
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: StyleConstants.borderLight),
                      ),
                      child: Column(
                        children: [
                          _mStatusBar(Icons.check_circle_rounded, 'Aktivasi Berhasil', countSuccess, StyleConstants.successColor, totalUsage),
                          const SizedBox(height: 8),
                          _mStatusBar(Icons.send_rounded, 'Sinyal Terkirim', countSended, StyleConstants.infoColor, totalUsage),
                          const SizedBox(height: 8),
                          _mStatusBar(Icons.cancel_rounded, 'Aktivasi Gagal', countFailed, StyleConstants.dangerColor, totalUsage),
                        ],
                      ),
                    ),
                    const SizedBox(height: 20),

                    // Log Details List
                    _mSectionTitle('RIWAYAT EKSEKUSI TELEMETRI IOT HARI INI', color),
                    const SizedBox(height: 10),
                    if (usageList.isEmpty)
                      Container(
                        padding: const EdgeInsets.all(24),
                        decoration: BoxDecoration(
                          color: Colors.white,
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: StyleConstants.borderLight),
                        ),
                        child: const Center(
                          child: Text('Belum ada sinyal aktivasi mesin fisik yang dikirim pada tanggal ini.', style: TextStyle(color: StyleConstants.textMuted)),
                        ),
                      )
                    else
                      ...usageList.map((record) {
                        final status = record['status'] as String? ?? 'Success';
                        final isSuccess = status == 'Success';
                        final isFailed = status == 'Failed';
                        final startedAt = DateTime.parse(record['started_at'] as String).toLocal();

                        return Container(
                          margin: const EdgeInsets.only(bottom: 8),
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: Colors.white,
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(color: StyleConstants.borderLight),
                          ),
                          child: Row(
                            children: [
                              Text(
                                DateFormat('HH:mm:ss').format(startedAt),
                                style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 12, color: StyleConstants.textMuted),
                              ),
                              const SizedBox(width: 12),
                              Icon(icon, size: 16, color: color),
                              const SizedBox(width: 6),
                              Expanded(
                                flex: 3,
                                child: Text(
                                  record['machine_name'] ?? '-',
                                  style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 13, color: StyleConstants.textHeading),
                                ),
                              ),
                              Expanded(
                                flex: 3,
                                child: Text(
                                  '${record['customer_name'] ?? 'Pelanggan'} • #${record['order_id'] ?? ''}',
                                  style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 12.5),
                                ),
                              ),
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                                decoration: BoxDecoration(
                                  color: isSuccess ? StyleConstants.statusSuccessBg : (isFailed ? StyleConstants.statusDangerBg : StyleConstants.statusInfoBg),
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                child: Text(
                                  status.toUpperCase(),
                                  style: TextStyle(
                                    fontSize: 10,
                                    fontWeight: FontWeight.w900,
                                    color: isSuccess ? StyleConstants.statusSuccessText : (isFailed ? StyleConstants.statusDangerText : StyleConstants.statusInfoText),
                                  ),
                                ),
                              ),
                              if (isFailed) ...[
                                const SizedBox(width: 8),
                                ElevatedButton(
                                  onPressed: () {
                                    Navigator.pop(ctx);
                                    _retryMachineActivation(record);
                                  },
                                  style: ElevatedButton.styleFrom(
                                    backgroundColor: StyleConstants.dangerColor,
                                    foregroundColor: Colors.white,
                                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                                    minimumSize: Size.zero,
                                  ),
                                  child: const Text('Retry', style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold)),
                                ),
                              ],
                            ],
                          ),
                        );
                      }),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _mStatCard(String label, String value, Color color, IconData icon) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: StyleConstants.borderLight),
      ),
      child: Column(
        children: [
          Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(color: color.withValues(alpha: 0.1), shape: BoxShape.circle),
            child: Icon(icon, color: color, size: 18),
          ),
          const SizedBox(height: 8),
          Text(value, style: TextStyle(fontWeight: FontWeight.w900, fontSize: 15, color: color), textAlign: TextAlign.center),
          const SizedBox(height: 4),
          Text(label, style: const TextStyle(fontSize: 11, color: StyleConstants.textMuted, fontWeight: FontWeight.w600), textAlign: TextAlign.center),
        ],
      ),
    );
  }

  Widget _mSectionTitle(String t, Color color) => Container(
        padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 10),
        decoration: BoxDecoration(color: color.withValues(alpha: 0.08), borderRadius: BorderRadius.circular(8)),
        child: Text(t, style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w800, color: color, letterSpacing: 0.5)),
      );

  Widget _mStatusBar(IconData icon, String label, int count, Color color, int total) {
    final pct = total > 0 ? (count / total) : 0.0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(icon, size: 15, color: color),
            const SizedBox(width: 8),
            Expanded(child: Text(label, style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 12.5, color: StyleConstants.textHeading))),
            Text('$count kali', style: const TextStyle(color: StyleConstants.textBody, fontSize: 12, fontWeight: FontWeight.w600)),
          ],
        ),
        const SizedBox(height: 5),
        Row(
          children: [
            Expanded(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: LinearProgressIndicator(
                  value: pct,
                  backgroundColor: const Color(0xFFE2E8F0),
                  valueColor: AlwaysStoppedAnimation(color),
                  minHeight: 5,
                ),
              ),
            ),
            const SizedBox(width: 10),
            Text('${(pct * 100).toStringAsFixed(0)}%', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 11, color: color)),
          ],
        ),
      ],
    );
  }

  // ==========================================
  // RETRY ACTIVATION ACTION
  // ==========================================
  Future<void> _retryMachineActivation(Map<String, dynamic> record) async {
    final int? machineId = record['machine_id'] as int?;
    final int? orderId = record['order_id'] as int?;
    if (machineId == null || orderId == null) return;

    final machine = await _db.getMachine(machineId);
    final order = await _db.getOrder(orderId);
    if (machine == null || order == null) {
      Globals.showErrorSnackBar('Data mesin atau pesanan tidak ditemukan');
      return;
    }

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: Colors.white,
        surfaceTintColor: Colors.white,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: const Text('Konfirmasi Nyalakan Ulang', style: TextStyle(fontWeight: FontWeight.w800)),
        content: Text('Coba kirim sinyal aktivasi kembali ke ${machine.name} untuk pelanggan ${order.customerName}?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Batal', style: TextStyle(color: StyleConstants.textMuted)),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: StyleConstants.primaryColor, foregroundColor: Colors.white),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Coba Nyalakan'),
          ),
        ],
      ),
    );

    if (confirmed != true) return;

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => const Center(child: CircularProgressIndicator()),
    );

    try {
      String endpoint = '';
      final states = MachineStatusService.instance.states;
      final entry = states[machine.name] ?? states[machine.key];
      if (entry != null && entry['url'] != null && entry['url'].toString().isNotEmpty) {
        endpoint = entry['url'].toString();
      } else {
        endpoint = machine.url;
      }

      final String sanitizedName = order.customerName.replaceAll(RegExp(r'[^a-zA-Z0-9]'), '_').toLowerCase();
      String fullUrl = endpoint;
      if (fullUrl.endsWith('/on')) {
        fullUrl = '$fullUrl/$sanitizedName';
      } else if (!fullUrl.contains('/on')) {
        fullUrl = fullUrl.endsWith('/') ? '${fullUrl}on/$sanitizedName' : '$fullUrl/on/$sanitizedName';
      }

      final resp = await http.get(Uri.parse(fullUrl)).timeout(const Duration(seconds: 15));
      if (mounted) Navigator.pop(context);

      if (resp.statusCode >= 200 && resp.statusCode < 300) {
        await _db.updateMachineUsageStatus(
          historyId: record['id'] as int,
          status: 'Success',
          errorMessage: null,
        );
        Globals.showSuccessSnackBar('Mesin ${machine.name} berhasil dinyalakan ulang!');
        _loadAllData();
      } else {
        await _db.updateMachineUsageStatus(
          historyId: record['id'] as int,
          status: 'Failed',
          errorMessage: 'Retry Failed: HTTP ${resp.statusCode}',
        );
        Globals.showErrorSnackBar('Aktivasi gagal: HTTP ${resp.statusCode}');
      }
    } catch (e) {
      if (mounted) Navigator.pop(context);
      await _db.updateMachineUsageStatus(
        historyId: record['id'] as int,
        status: 'Failed',
        errorMessage: 'Retry Error: $e',
      );
      Globals.showErrorSnackBar('Gagal menghubungi mesin: $e');
    }
  }

  // ==========================================
  // ORDER PAYMENT SETTLEMENT DIALOG
  // ==========================================
  void _showOrderPaymentDialog(Order order) {
    final sisaTagihan = order.totalAmount - order.paidAmount;
    final controller = TextEditingController(text: sisaTagihan.toString());
    String selectedMethod = 'cash';

    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (context, setStateDialog) => AlertDialog(
          backgroundColor: Colors.white,
          surfaceTintColor: Colors.white,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          title: const Text('Pelunasan Pembayaran', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 16)),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Pelanggan: ${order.customerName}', style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 14)),
              const SizedBox(height: 6),
              Text('Total Nota: ${formatRp(order.totalAmount)}'),
              Text('Sudah Dibayar: ${formatRp(order.paidAmount)}'),
              Text('Sisa Tagihan: ${formatRp(sisaTagihan)}', style: const TextStyle(fontWeight: FontWeight.bold, color: StyleConstants.dangerColor)),
              const SizedBox(height: 12),
              const Divider(height: 1),
              const SizedBox(height: 12),
              TextField(
                controller: controller,
                keyboardType: TextInputType.number,
                onChanged: (_) => setStateDialog(() {}),
                decoration: const InputDecoration(
                  labelText: 'Nominal Bayar Pelunasan (Rp)',
                  border: OutlineInputBorder(),
                  prefixText: 'Rp ',
                ),
              ),
              if (selectedMethod == 'cash') ...[
                const SizedBox(height: 8),
                Builder(
                  builder: (_) {
                    final inputAmount = int.tryParse(controller.text) ?? 0;
                    final kembalian = inputAmount > sisaTagihan ? (inputAmount - sisaTagihan) : 0;
                    return Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                      decoration: BoxDecoration(
                        color: const Color(0xFFECFDF5),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: const Color(0xFFA7F3D0)),
                      ),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          const Text('Uang Kembalian:', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: Color(0xFF047857))),
                          Text(formatRp(kembalian), style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w900, color: Color(0xFF047857))),
                        ],
                      ),
                    );
                  },
                ),
              ],
              const SizedBox(height: 12),
              const Text('Metode Pembayaran:', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12)),
              Row(
                children: [
                  Radio<String>(
                    value: 'cash',
                    groupValue: selectedMethod,
                    onChanged: (val) => setStateDialog(() => selectedMethod = val!),
                  ),
                  const Text('Tunai'),
                  const SizedBox(width: 16),
                  Radio<String>(
                    value: 'qris',
                    groupValue: selectedMethod,
                    onChanged: (val) => setStateDialog(() => selectedMethod = val!),
                  ),
                  const Text('QRIS'),
                ],
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Batal', style: TextStyle(color: StyleConstants.textMuted)),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(backgroundColor: StyleConstants.primaryColor, foregroundColor: Colors.white),
              onPressed: _isSavingSettlement
                  ? null
                  : () async {
                      final inputAmount = int.tryParse(controller.text) ?? 0;
                      if (inputAmount <= 0) {
                        Globals.showErrorSnackBar('Nominal bayar tidak valid.');
                        return;
                      }
                      _isSavingSettlement = true;
                      setStateDialog(() {});
                      try {
                        final updated = ReceiptPaymentHelper.resolveSettlementOrder(
                          order: order,
                          inputAmount: inputAmount,
                          selectedMethod: selectedMethod,
                        );
                        final isFullyPaid = updated.isPaid;

                        await _db.updateOrder(updated);
                        if (ctx.mounted) Navigator.pop(ctx);
                        _loadAllData();
                        Globals.showSuccessSnackBar(isFullyPaid ? 'Pembayaran Lunas berhasil dicatat.' : 'Cicilan masuk berhasil dicatat.');
                      } finally {
                        _isSavingSettlement = false;
                      }
                    },
              child: const Text('Simpan Pembayaran'),
            ),
          ],
        ),
      ),
    );
  }

  // ==========================================
  // ORDER DETAILS DIALOG
  // ==========================================
  Future<void> _showOrderDetailsDialog(Order order) async {
    final db = await _db.database;
    final List<Map<String, dynamic>> usages = await db.query(
      'machine_usage_history',
      where: 'order_id = ?',
      whereArgs: [order.id],
      orderBy: 'started_at ASC',
    );

    final isDone = order.status.toLowerCase() == 'completed' ||
        order.status.toLowerCase() == 'selesai' ||
        order.status.toLowerCase() == 'siap diambil';
    final isProcessing =
        order.status.toLowerCase() == 'proses' || order.status.toLowerCase() == 'processing';

    if (!mounted) return;

    showDialog(
      context: context,
      builder: (ctx) => Dialog(
        backgroundColor: Colors.white,
        surfaceTintColor: Colors.white,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
        elevation: 16,
        child: Container(
          width: 540,
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(22),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Header
              Padding(
                padding: const EdgeInsets.fromLTRB(22, 18, 16, 14),
                child: Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        color: StyleConstants.primaryColor.withValues(alpha: 0.1),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: const Icon(Icons.receipt_long_rounded, color: StyleConstants.primaryColor, size: 20),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        'Rincian Lengkap Nota #${order.id}',
                        style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 16.5, color: StyleConstants.textHeading),
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.close_rounded, size: 20, color: StyleConstants.textMuted),
                      onPressed: () => Navigator.pop(ctx),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1, color: StyleConstants.borderLight),

              // Scrollable Body
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(22),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      // 1. Customer & Order Identity Card
                      Container(
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: const Color(0xFFF8FAFC),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: StyleConstants.borderLight),
                        ),
                        child: Row(
                          children: [
                            CircleAvatar(
                              radius: 18,
                              backgroundColor: StyleConstants.primaryColor.withValues(alpha: 0.12),
                              child: Text(
                                order.customerName.isNotEmpty ? order.customerName[0].toUpperCase() : '?',
                                style: const TextStyle(fontWeight: FontWeight.w900, color: StyleConstants.primaryColor, fontSize: 15),
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    order.customerName,
                                    style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 14.5, color: StyleConstants.textHeading),
                                  ),
                                  Text(
                                    order.customerPhone?.isNotEmpty == true ? order.customerPhone! : 'Belum Ada No. WA',
                                    style: const TextStyle(fontSize: 12, color: StyleConstants.textMuted, fontWeight: FontWeight.w500),
                                  ),
                                  const SizedBox(height: 3),
                                  Text(
                                    'Kasir / Operator: ${_userNameMap[order.userId] ?? "Kasir #${order.userId}"}',
                                    style: const TextStyle(fontSize: 11.5, color: StyleConstants.primaryColor, fontWeight: FontWeight.w800),
                                  ),
                                ],
                              ),
                            ),
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.end,
                              children: [
                                Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                                  decoration: BoxDecoration(
                                    color: isDone ? StyleConstants.statusSuccessBg : (isProcessing ? StyleConstants.statusInfoBg : StyleConstants.statusWarningBg),
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                  child: Text(
                                    isDone ? 'SELESAI' : (isProcessing ? 'SEDANG PROSES' : 'PENDING'),
                                    style: TextStyle(
                                      fontSize: 10,
                                      fontWeight: FontWeight.w900,
                                      color: isDone ? StyleConstants.statusSuccessText : (isProcessing ? StyleConstants.statusInfoText : StyleConstants.statusWarningText),
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 3),
                                Text(
                                  order.isPaid ? 'LUNAS' : (order.paidAmount > 0 ? 'CICILAN' : 'BELUM BAYAR'),
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w900,
                                    color: order.isPaid ? StyleConstants.statusSuccessText : StyleConstants.statusDangerText,
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 14),

                      // 2. Comprehensive Timestamps & Machine Tracking Card
                      Container(
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: const Color(0xFFF8FAFC),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: StyleConstants.borderLight),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Row(
                              children: [
                                Icon(Icons.schedule_rounded, size: 16, color: StyleConstants.primaryColor),
                                SizedBox(width: 6),
                                Text(
                                  'PELACAKAN WAKTU & SIKLUS MESIN',
                                  style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900, color: StyleConstants.textMuted, letterSpacing: 0.5),
                                ),
                              ],
                            ),
                            const SizedBox(height: 10),
                            _detailTimelineRow(
                              icon: Icons.add_shopping_cart_rounded,
                              label: 'Waktu Order Dibuat',
                              value: DateFormat('dd MMM yyyy, HH:mm:ss').format(order.orderDate),
                              color: StyleConstants.primaryColor,
                            ),
                            const SizedBox(height: 6),
                            _detailTimelineRow(
                              icon: Icons.hourglass_top_rounded,
                              label: 'Waktu Masuk Antrian',
                              value: DateFormat('dd MMM yyyy, HH:mm:ss').format(order.orderDate),
                              color: StyleConstants.warningColor,
                            ),
                            const SizedBox(height: 6),

                            // Machine Execution Time & Cycle Allocation
                            if (usages.isNotEmpty) ...[
                              if (usages.length == 1) ...[
                                _detailTimelineRow(
                                  icon: Icons.power_rounded,
                                  label: 'Waktu Mesin Dihidupkan',
                                  value: DateFormat('dd MMM yyyy, HH:mm:ss').format(
                                    DateTime.parse(usages.first['started_at'] as String).toLocal(),
                                  ),
                                  color: StyleConstants.successColor,
                                ),
                                const SizedBox(height: 6),
                                _detailTimelineRow(
                                  icon: Icons.local_laundry_service_rounded,
                                  label: 'Mesin Fisik Digunakan',
                                  value: '${usages.first['machine_name']} (${usages.first['status']})',
                                  color: StyleConstants.secondaryColor,
                                  isBold: true,
                                ),
                              ] else ...[
                                _detailTimelineRow(
                                  icon: Icons.repeat_rounded,
                                  label: 'Total Siklus Mesin',
                                  value: '${usages.length} Siklus / Unit Mesin',
                                  color: StyleConstants.secondaryColor,
                                  isBold: true,
                                ),
                                const SizedBox(height: 8),
                                Container(
                                  padding: const EdgeInsets.all(10),
                                  decoration: BoxDecoration(
                                    color: Colors.white,
                                    borderRadius: BorderRadius.circular(8),
                                    border: Border.all(color: StyleConstants.borderLight),
                                  ),
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      for (int i = 0; i < usages.length; i++)
                                        Padding(
                                          padding: const EdgeInsets.symmetric(vertical: 3),
                                          child: Row(
                                            children: [
                                              Text(
                                                '• Siklus #${i + 1}: ',
                                                style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 12, color: StyleConstants.primaryColor),
                                              ),
                                              Text(
                                                '${usages[i]['machine_name']} ',
                                                style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 12),
                                              ),
                                              Text(
                                                '(Dihidupkan: ${DateFormat('HH:mm:ss').format(DateTime.parse(usages[i]['started_at'] as String).toLocal())})',
                                                style: const TextStyle(fontSize: 11.5, color: StyleConstants.textMuted),
                                              ),
                                              const Spacer(),
                                              Container(
                                                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                                                decoration: BoxDecoration(
                                                  color: usages[i]['status'] == 'Success' ? StyleConstants.statusSuccessBg : StyleConstants.statusDangerBg,
                                                  borderRadius: BorderRadius.circular(4),
                                                ),
                                                child: Text(
                                                  usages[i]['status'] ?? 'Success',
                                                  style: TextStyle(
                                                    fontSize: 9.5,
                                                    fontWeight: FontWeight.w800,
                                                    color: usages[i]['status'] == 'Success' ? StyleConstants.statusSuccessText : StyleConstants.statusDangerText,
                                                  ),
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                    ],
                                  ),
                                ),
                              ],
                            ] else if (order.assignedMachineId != null && _machineNameMap.containsKey(order.assignedMachineId)) ...[
                              _detailTimelineRow(
                                icon: Icons.power_rounded,
                                label: 'Waktu Mesin Dihidupkan',
                                value: order.machineStartedAt != null
                                    ? DateFormat('dd MMM yyyy, HH:mm:ss').format(order.machineStartedAt!)
                                    : '-',
                                color: StyleConstants.successColor,
                              ),
                              const SizedBox(height: 6),
                              _detailTimelineRow(
                                icon: Icons.local_laundry_service_rounded,
                                label: 'Mesin Fisik Digunakan',
                                value: _machineNameMap[order.assignedMachineId]!,
                                color: StyleConstants.secondaryColor,
                                isBold: true,
                              ),
                            ] else ...[
                              _detailTimelineRow(
                                icon: Icons.power_off_rounded,
                                label: 'Status Mesin Fisik',
                                value: 'Belum Dinyalakan (Menunggu di Antrian)',
                                color: StyleConstants.warningColor,
                              ),
                            ],
                          ],
                        ),
                      ),
                      const SizedBox(height: 14),

                      // 3. Itemized Order Details Card
                      Container(
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: const Color(0xFFF8FAFC),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: StyleConstants.borderLight),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text(
                              'RINCIAN LAYANAN & ITEM:',
                              style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900, color: StyleConstants.textMuted, letterSpacing: 0.5),
                            ),
                            const SizedBox(height: 8),
                            ...order.items.map((item) {
                              final rawNote = TubNoteHelper.formatForDisplay(
                                item.note,
                                itemName: item.itemName,
                                machineType: item.machineType,
                              );
                              return Padding(
                                padding: const EdgeInsets.symmetric(vertical: 5),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Row(
                                      children: [
                                        Container(
                                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                          decoration: BoxDecoration(
                                            color: StyleConstants.primaryColor.withValues(alpha: 0.1),
                                            borderRadius: BorderRadius.circular(6),
                                          ),
                                          child: Text(
                                            '${item.quantity}x',
                                            style: const TextStyle(fontWeight: FontWeight.w900, color: StyleConstants.primaryColor, fontSize: 12),
                                          ),
                                        ),
                                        const SizedBox(width: 8),
                                        Expanded(
                                          child: Column(
                                            crossAxisAlignment: CrossAxisAlignment.start,
                                            children: [
                                              Text(
                                                item.itemName,
                                                style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 13, color: StyleConstants.textHeading),
                                              ),
                                              Text(
                                                '@ ${formatRp(item.price)}',
                                                style: const TextStyle(fontSize: 11, color: StyleConstants.textMuted),
                                              ),
                                            ],
                                          ),
                                        ),
                                        Text(
                                          formatRp(item.price * item.quantity),
                                          style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 13.5, color: StyleConstants.textHeading),
                                        ),
                                      ],
                                    ),
                                    if (rawNote.isNotEmpty) ...[
                                      const SizedBox(height: 4),
                                      Container(
                                        margin: const EdgeInsets.only(left: 28),
                                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3.5),
                                        decoration: BoxDecoration(
                                          color: const Color(0xFFF1F5F9),
                                          borderRadius: BorderRadius.circular(6),
                                          border: Border.all(color: const Color(0xFFE2E8F0)),
                                        ),
                                        child: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            const Icon(Icons.scale_rounded, size: 12, color: Color(0xFF475569)),
                                            const SizedBox(width: 5),
                                            Flexible(
                                              child: Text(
                                                rawNote,
                                                style: const TextStyle(
                                                  fontSize: 11,
                                                  fontWeight: FontWeight.w700,
                                                  color: Color(0xFF334155),
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                              );
                            }),
                            const SizedBox(height: 10),
                            const Divider(height: 1, color: StyleConstants.borderLight),
                            const SizedBox(height: 10),

                            // 4. Financial Summary Rows
                            Builder(
                              builder: (_) {
                                final paymentSummary = ReceiptPaymentHelper.fromOrder(order);
                                return Column(
                                  crossAxisAlignment: CrossAxisAlignment.stretch,
                                  children: [
                                    Row(
                                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                      children: [
                                        const Text('${ReceiptPaymentHelper.labelTotalTagihan}:', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 13.5)),
                                        Text(formatRp(paymentSummary.totalTagihan), style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 15, color: StyleConstants.primaryColor)),
                                      ],
                                    ),
                                    const SizedBox(height: 4),
                                    Row(
                                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                      children: [
                                        const Text('${ReceiptPaymentHelper.labelUangBayar}:', style: TextStyle(fontSize: 12.5, color: StyleConstants.textMuted, fontWeight: FontWeight.w700)),
                                        Text(
                                          formatRp(paymentSummary.uangBayar),
                                          style: TextStyle(
                                            fontWeight: FontWeight.w800,
                                            fontSize: 13,
                                            color: paymentSummary.uangBayar > 0 ? StyleConstants.successColor : StyleConstants.textMuted,
                                          ),
                                        ),
                                      ],
                                    ),
                                    const SizedBox(height: 4),
                                    Row(
                                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                      children: [
                                        const Text('${ReceiptPaymentHelper.labelUangKembalian}:', style: TextStyle(fontSize: 12.5, color: StyleConstants.textMuted, fontWeight: FontWeight.w700)),
                                        Text(
                                          formatRp(paymentSummary.uangKembalian),
                                          style: TextStyle(
                                            fontWeight: FontWeight.w800,
                                            fontSize: 13,
                                            color: paymentSummary.uangKembalian > 0 ? const Color(0xFFD97706) : StyleConstants.textMuted,
                                          ),
                                        ),
                                      ],
                                    ),
                                    if (paymentSummary.sisaTagihan > 0) ...[
                                      const SizedBox(height: 4),
                                      Row(
                                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                        children: [
                                          const Text('Sisa Tagihan (Piutang):', style: TextStyle(fontSize: 12.5, color: StyleConstants.dangerColor, fontWeight: FontWeight.bold)),
                                          Text(formatRp(paymentSummary.sisaTagihan), style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 13.5, color: StyleConstants.dangerColor)),
                                        ],
                                      ),
                                    ],
                                  ],
                                );
                              },
                            ),
                          ],
                        ),
                      ),
                      if (!order.isPaid) ...[
                        const SizedBox(height: 14),
                        // 5. Dynamic QRIS Status & Actions Section
                        Builder(
                          builder: (context) {
                            final createdAt = order.qrisCreatedAt ?? order.orderDate;
                            final elapsedHours = DateTime.now().difference(createdAt).inHours;
                            final isExpired = elapsedHours >= 24;
                            final hasQris = order.qrisUrl != null && order.qrisUrl!.isNotEmpty;

                            return Container(
                              padding: const EdgeInsets.all(14),
                              decoration: BoxDecoration(
                                color: const Color(0xFFEFF6FF), // Slate/Blue 50
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(color: const Color(0xFFBFDBFE)),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      const Icon(Icons.qr_code_2_rounded, size: 20, color: Color(0xFF1D4ED8)),
                                      const SizedBox(width: 8),
                                      const Text(
                                        'PEMBAYARAN QRIS DINAMIS:',
                                        style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w900, color: Color(0xFF1E3A8A), letterSpacing: 0.5),
                                      ),
                                      const Spacer(),
                                      if (hasQris)
                                        Container(
                                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                                          decoration: BoxDecoration(
                                            color: isExpired ? const Color(0xFFFEE2E2) : const Color(0xFFDCFCE7),
                                            borderRadius: BorderRadius.circular(6),
                                            border: Border.all(color: isExpired ? const Color(0xFFFCA5A5) : const Color(0xFF86EFAC)),
                                          ),
                                          child: Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              Icon(
                                                isExpired ? Icons.timer_off_rounded : Icons.timer_outlined,
                                                size: 11,
                                                color: isExpired ? const Color(0xFFDC2626) : const Color(0xFF059669),
                                              ),
                                              const SizedBox(width: 4),
                                              Text(
                                                isExpired ? 'Kadaluarsa (> 24j)' : 'Aktif (24 Jam)',
                                                style: TextStyle(
                                                  fontSize: 10,
                                                  fontWeight: FontWeight.w900,
                                                  color: isExpired ? const Color(0xFFB91C1C) : const Color(0xFF047857),
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                    ],
                                  ),
                                  const SizedBox(height: 10),
                                  if (hasQris && !isExpired) ...[
                                    Row(
                                      children: [
                                        Expanded(
                                          child: ElevatedButton.icon(
                                            onPressed: () {
                                              Navigator.pop(ctx);
                                              _showLargeQrisModalForOrder(order);
                                            },
                                            icon: const Icon(Icons.qr_code_rounded, size: 16),
                                            label: const Text('Lihat QRIS Besar', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 12)),
                                            style: ElevatedButton.styleFrom(
                                              backgroundColor: StyleConstants.primaryColor,
                                              foregroundColor: Colors.white,
                                              padding: const EdgeInsets.symmetric(vertical: 10),
                                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                                              elevation: 0,
                                            ),
                                          ),
                                        ),
                                        const SizedBox(width: 8),
                                        Expanded(
                                          child: OutlinedButton.icon(
                                            onPressed: () async {
                                              final res = await QrisPollingService.instance.checkSpecificOrder(order.id!);
                                              if (res['is_paid'] == true) {
                                                Navigator.pop(ctx);
                                                _loadAllData();
                                                Globals.showSuccessSnackBar('✅ Pembayaran Nota #${order.id} LUNAS terverifikasi!');
                                              } else {
                                                Globals.showWarningSnackBar(res['message'] ?? 'Belum ada pembayaran.');
                                              }
                                            },
                                            icon: const Icon(Icons.check_circle_outline_rounded, size: 16),
                                            label: const Text('Cek Status Bayar', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 12)),
                                            style: OutlinedButton.styleFrom(
                                              padding: const EdgeInsets.symmetric(vertical: 10),
                                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ] else ...[
                                    SizedBox(
                                      width: double.infinity,
                                      child: ElevatedButton.icon(
                                        onPressed: () {
                                          Navigator.pop(ctx);
                                          _regenerateQrisForOrder(order);
                                        },
                                        icon: const Icon(Icons.refresh_rounded, size: 16),
                                        label: Text(
                                          hasQris ? 'Generate Ulang QRIS Baru (24 Jam)' : 'Buat Tagihan QRIS Dinamis (24 Jam)',
                                          style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 12.5),
                                        ),
                                        style: ElevatedButton.styleFrom(
                                          backgroundColor: const Color(0xFF1D4ED8),
                                          foregroundColor: Colors.white,
                                          padding: const EdgeInsets.symmetric(vertical: 11),
                                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                                          elevation: 0,
                                        ),
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            );
                          },
                        ),
                      ],
                    ],
                  ),
                ),
              ),

              // Footer
              const Divider(height: 1, color: StyleConstants.borderLight),
              Padding(
                padding: const EdgeInsets.fromLTRB(22, 12, 22, 16),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    OutlinedButton.icon(
                      onPressed: () {
                        Navigator.pop(ctx);
                        Navigator.of(context).push(
                          MaterialPageRoute(
                            builder: (_) => ReceiptScreen(
                              order: order,
                              isPaid: order.isPaid,
                              paymentMethod: order.paymentMethod,
                              paidAmount: order.paidAmount,
                              autoPrint: false,
                            ),
                          ),
                        );
                      },
                      icon: const Icon(Icons.receipt_long_rounded, size: 17),
                      label: const Text('Buka & Cetak Nota', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 13)),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: StyleConstants.primaryColor,
                        side: const BorderSide(color: StyleConstants.primaryColor),
                        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                      ),
                    ),
                    const SizedBox(width: 10),
                    ElevatedButton(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: StyleConstants.sidebarBackground,
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                        elevation: 0,
                      ),
                      onPressed: () => Navigator.pop(ctx),
                      child: const Text('Tutup', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 13)),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _regenerateQrisForOrder(Order order) async {
    if (_isRegeneratingQris) return;
    final remainingAmount = order.totalAmount - order.paidAmount;
    if (remainingAmount <= 0) {
      Globals.showWarningSnackBar('Tagihan nota ini sudah lunas.');
      return;
    }

    _isRegeneratingQris = true;
    Globals.showSuccessSnackBar('Membuat kode QRIS baru untuk Nota #${order.id}...');

    try {
      final prefs = await SharedPreferences.getInstance();
      final serverKey = prefs.getString('midtrans_server_key') ?? '';
      final timestamp = DateTime.now().millisecondsSinceEpoch;
      final newOrderId = 'QRIS-ORD-${order.id}-$timestamp';

      final res = await MidtransService.createQRISTransaction(
        orderId: newOrderId,
        amount: remainingAmount.toDouble(),
        customerName: order.customerName,
        overrideServerKey: serverKey,
      );

      if (res['success'] != true) {
        Globals.showErrorSnackBar('Gagal membuat QRIS: ${res['message']}');
        return;
      }

      final qrisData = res['qris_url'] ?? res['qr_code_url'];
      if (qrisData == null || qrisData.toString().isEmpty) {
        Globals.showErrorSnackBar('QR Code tidak ditemukan dalam respon gateway.');
        return;
      }

      final now = DateTime.now();
      await _db.updateOrderQrisDetails(
        order.id!,
        qrisId: newOrderId,
        qrisUrl: qrisData.toString(),
        qrisCreatedAt: now,
        qrisStatus: 'pending',
      );

      _loadAllData();
      Globals.showSuccessSnackBar('QRIS baru untuk Nota #${order.id} berhasil dibuat (Berlaku 24 Jam).');

      // Open the modal immediately
      final updatedOrder = order.copyWith(
        qrisId: newOrderId,
        qrisUrl: qrisData.toString(),
        qrisCreatedAt: now,
        qrisStatus: 'pending',
        paymentMethod: 'QRIS Dinamis (Tertunda)',
      );
      if (mounted) {
        _showLargeQrisModalForOrder(updatedOrder);
      }
    } catch (e) {
      Globals.showErrorSnackBar('Error membuat QRIS: $e');
    } finally {
      _isRegeneratingQris = false;
    }
  }

  Future<void> _showLargeQrisModalForOrder(Order order) async {
    final createdAt = order.qrisCreatedAt ?? order.orderDate;
    final expireAt = createdAt.add(const Duration(hours: 24));
    final qrisData = order.qrisUrl ?? '';
    final remainingBalance = order.totalAmount - order.paidAmount;
    Timer? localTicker;

    await showDialog(
      context: context,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (dialogContext, setDialogState) {
            localTicker ??= Timer.periodic(const Duration(seconds: 1), (_) {
              if (dialogContext.mounted) setDialogState(() {});
            });

            final now = DateTime.now();
            final remaining = expireAt.difference(now);
            final isExpired = remaining.isNegative;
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
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'QRIS Nota #${order.id}',
                                  style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 16, color: StyleConstants.textHeading),
                                ),
                                const Text(
                                  'BCA, Mandiri, GoPay, OVO, Dana, ShopeePay',
                                  style: TextStyle(fontSize: 11, color: StyleConstants.textMuted),
                                ),
                              ],
                            ),
                          ],
                        ),
                        IconButton(
                          icon: const Icon(Icons.close_rounded, color: StyleConstants.textMuted),
                          onPressed: () => Navigator.pop(ctx),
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
                                order.customerName,
                                style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 13.5, color: StyleConstants.textHeading),
                              ),
                            ],
                          ),
                          Column(
                            crossAxisAlignment: CrossAxisAlignment.end,
                            children: [
                              const Text('Sisa Tagihan:', style: TextStyle(fontSize: 11, color: StyleConstants.textMuted)),
                              Text(
                                formatRp(remainingBalance),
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

                    if (isExpired) ...[
                      Container(
                        padding: const EdgeInsets.all(20),
                        decoration: BoxDecoration(
                          color: const Color(0xFFFEF2F2),
                          borderRadius: BorderRadius.circular(16),
                          border: Border.all(color: const Color(0xFFFECACA)),
                        ),
                        child: Column(
                          children: [
                            const Icon(Icons.warning_amber_rounded, size: 48, color: Color(0xFFDC2626)),
                            const SizedBox(height: 10),
                            const Text(
                              'QRIS Telah Kadaluarsa (> 24 Jam)',
                              style: TextStyle(fontWeight: FontWeight.w900, fontSize: 15, color: Color(0xFF991B1B)),
                            ),
                            const SizedBox(height: 4),
                            const Text(
                              'Silakan klik tombol di bawah untuk membuat ulang kode QRIS baru yang berlaku 24 jam ke depan.',
                              style: TextStyle(fontSize: 12, color: Color(0xFF7F1D1D)),
                              textAlign: TextAlign.center,
                            ),
                            const SizedBox(height: 14),
                            ElevatedButton.icon(
                              onPressed: () {
                                Navigator.pop(ctx);
                                _regenerateQrisForOrder(order);
                              },
                              icon: const Icon(Icons.refresh_rounded, size: 18),
                              label: const Text('Buat Ulang QRIS Baru (24 Jam)', style: TextStyle(fontWeight: FontWeight.w800)),
                              style: ElevatedButton.styleFrom(
                                backgroundColor: StyleConstants.primaryColor,
                                foregroundColor: Colors.white,
                                padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ] else ...[
                      // LARGE QR CODE (240x240)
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

                      // Countdown Pill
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
                      const SizedBox(height: 18),

                      Row(
                        children: [
                          Expanded(
                            child: OutlinedButton.icon(
                              onPressed: () {
                                Navigator.pop(ctx);
                                _regenerateQrisForOrder(order);
                              },
                              icon: const Icon(Icons.refresh_rounded, size: 16),
                              label: const Text('Buat Ulang QRIS', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 12)),
                              style: OutlinedButton.styleFrom(
                                padding: const EdgeInsets.symmetric(vertical: 12),
                                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                              ),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: ElevatedButton.icon(
                              onPressed: () async {
                                final res = await QrisPollingService.instance.checkSpecificOrder(order.id!);
                                if (res['is_paid'] == true) {
                                  Navigator.pop(ctx);
                                  _loadAllData();
                                  Globals.showSuccessSnackBar('✅ Pembayaran Nota #${order.id} LUNAS terverifikasi!');
                                } else {
                                  Globals.showWarningSnackBar(res['message'] ?? 'Belum ada pembayaran.');
                                }
                              },
                              icon: const Icon(Icons.check_circle_outline_rounded, size: 16),
                              label: const Text('Cek Status Bayar', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 12)),
                              style: ElevatedButton.styleFrom(
                                backgroundColor: StyleConstants.primaryColor,
                                foregroundColor: Colors.white,
                                padding: const EdgeInsets.symmetric(vertical: 12),
                                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                                elevation: 0,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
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

  Widget _detailTimelineRow({
    required IconData icon,
    required String label,
    required String value,
    required Color color,
    bool isBold = false,
  }) {
    return Row(
      children: [
        Icon(icon, size: 14, color: color),
        const SizedBox(width: 8),
        SizedBox(
          width: 160,
          child: Text(label, style: const TextStyle(fontSize: 12, color: StyleConstants.textMuted, fontWeight: FontWeight.w500)),
        ),
        Expanded(
          child: Text(
            value,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: isBold ? FontWeight.w900 : FontWeight.w700,
              color: isBold ? color : StyleConstants.textHeading,
            ),
          ),
        ),
      ],
    );
  }

  // ==========================================
  // MAIN BUILD METHOD
  // ==========================================
  @override
  Widget build(BuildContext context) {
    final Widget content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 1. Universal Top Control Bar (Date Selector + Master Tabs + Action Buttons)
        _buildMasterHeaderBar(),
        const SizedBox(height: 12),

        // 2. Active View Body
        Expanded(
          child: _isLoading
              ? const Center(child: CircularProgressIndicator())
              : _buildActiveCategoryView(),
        ),
      ],
    );

    if (widget.showAppBar) {
      return Scaffold(
        backgroundColor: StyleConstants.backgroundColor,
        appBar: AppBar(
          title: const Text('Pusat Riwayat & Buku Besar', style: TextStyle(fontWeight: FontWeight.w900, fontSize: 16)),
          backgroundColor: Colors.white,
          foregroundColor: StyleConstants.textHeading,
          elevation: 0,
          leading: IconButton(
            icon: const Icon(Icons.arrow_back_rounded, color: StyleConstants.textHeading),
            tooltip: 'Kembali',
            onPressed: () => Navigator.pop(context),
          ),
          bottom: PreferredSize(
            preferredSize: const Size.fromHeight(1),
            child: Container(color: StyleConstants.borderLight, height: 1),
          ),
        ),
        body: Padding(
          padding: const EdgeInsets.all(StyleConstants.densePadding),
          child: content,
        ),
      );
    }

    return content;
  }

  // ==========================================
  // 1. MASTER TOP CONTROL BAR
  // ==========================================
  Widget _buildMasterHeaderBar() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: StyleConstants.cardDecoration(),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              // Date Selector Pill
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                decoration: BoxDecoration(
                  color: const Color(0xFFF1F5F9),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: StyleConstants.borderLight),
                ),
                child: Row(
                  children: [
                    IconButton(
                      icon: const Icon(Icons.chevron_left_rounded, size: 18),
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(),
                      tooltip: 'Hari Sebelumnya',
                      onPressed: () => _changeDateBy(-1),
                    ),
                    const SizedBox(width: 8),
                    InkWell(
                      onTap: _selectDate,
                      child: Row(
                        children: [
                          const Icon(Icons.calendar_today_rounded, size: 14, color: StyleConstants.primaryColor),
                          const SizedBox(width: 8),
                          Text(
                            DateFormat('EEEE, dd MMMM yyyy').format(_selectedDate),
                            style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 13, color: StyleConstants.textHeading),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    IconButton(
                      icon: const Icon(Icons.chevron_right_rounded, size: 18),
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(),
                      tooltip: 'Hari Berikutnya',
                      onPressed: () => _changeDateBy(1),
                    ),
                  ],
                ),
              ),

              const SizedBox(width: 8),

              // Cashier / User Filter Dropdown
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: _selectedUserId != null ? StyleConstants.primaryColor.withValues(alpha: 0.08) : const Color(0xFFF1F5F9),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: _selectedUserId != null ? StyleConstants.primaryColor : StyleConstants.borderLight,
                    width: _selectedUserId != null ? 1.5 : 1,
                  ),
                ),
                child: DropdownButtonHideUnderline(
                  child: DropdownButton<int?>(
                    value: _selectedUserId,
                    isDense: true,
                    icon: const Icon(Icons.arrow_drop_down_rounded, size: 20, color: StyleConstants.textHeading),
                    style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 12.5, color: StyleConstants.textHeading),
                    borderRadius: BorderRadius.circular(10),
                    dropdownColor: Colors.white,
                    items: [
                      const DropdownMenuItem<int?>(
                        value: null,
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.people_alt_rounded, size: 14, color: StyleConstants.primaryColor),
                            SizedBox(width: 6),
                            Text('Semua Kasir'),
                          ],
                        ),
                      ),
                      ..._usersList.map((u) {
                        final isAdm = u.role.toLowerCase() == 'admin';
                        return DropdownMenuItem<int?>(
                          value: u.id,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                isAdm ? Icons.admin_panel_settings_rounded : Icons.person_rounded,
                                size: 14,
                                color: isAdm ? StyleConstants.secondaryColor : StyleConstants.successColor,
                              ),
                              const SizedBox(width: 6),
                              Text('Kasir: ${u.username}'),
                            ],
                          ),
                        );
                      }),
                    ],
                    onChanged: (val) {
                      setState(() {
                        _selectedUserId = val;
                      });
                      _loadAllData();
                    },
                  ),
                ),
              ),

              const SizedBox(width: 10),

              // Master Category Selector Ribbon
              Expanded(
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      _categoryTabButton('buku_besar', 'Buku Besar', Icons.account_balance_wallet_rounded, null),
                      const SizedBox(width: 6),
                      _categoryTabButton('order', 'Semua Order', Icons.receipt_long_rounded, '${_allOrders.length}'),
                      const SizedBox(width: 6),
                      _categoryTabButton('cuci', 'Mesin Cuci', Icons.local_laundry_service_rounded, '${_cuciCycleRows.length}'),
                      const SizedBox(width: 6),
                      _categoryTabButton('pengering', 'Mesin Pengering', Icons.wb_sunny_rounded, '${_dryerCycleRows.length}'),
                      const SizedBox(width: 6),
                      _categoryTabButton('gosok', 'Riwayat Gosok', Icons.iron_rounded, '${_ironOrders.length}'),
                      const SizedBox(width: 6),
                      _categoryTabButton('stok', 'Riwayat Stok', Icons.inventory_2_rounded, '${_stockLogsList.length}'),
                    ],
                  ),
                ),
              ),

              const SizedBox(width: 12),

              // Action Buttons Based on Active Tab
              if (_mainCategory == 'buku_besar')
                ElevatedButton.icon(
                  onPressed: _showExportPdfDialog,
                  icon: const Icon(Icons.picture_as_pdf_rounded, size: 15),
                  label: const Text('Ekspor PDF', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 12)),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: StyleConstants.primaryColor,
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                    elevation: 0,
                  ),
                )
              else if (_mainCategory == 'cuci' || _mainCategory == 'pengering')
                ElevatedButton.icon(
                  onPressed: () => _showMachineIoTAndStatsModal(_mainCategory),
                  icon: const Icon(Icons.analytics_rounded, size: 15),
                  label: const Text('Log Sinyal & Statistik', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 12)),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: _mainCategory == 'cuci' ? StyleConstants.primaryColor : const Color(0xFFF59E0B),
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                    elevation: 0,
                  ),
                ),

              const SizedBox(width: 8),
              IconButton(
                icon: const Icon(Icons.refresh_rounded, size: 19, color: StyleConstants.textMuted),
                tooltip: 'Perbarui Data',
                onPressed: _loadAllData,
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _categoryTabButton(String key, String label, IconData icon, String? badge) {
    final isSelected = _mainCategory == key;
    return InkWell(
      onTap: () {
        setState(() {
          _mainCategory = key;
          _selectedMachineFilter.clear(); // Reset machine filter when switching main tabs
        });
      },
      borderRadius: BorderRadius.circular(8),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        decoration: BoxDecoration(
          color: isSelected ? StyleConstants.sidebarBackground : const Color(0xFFF8FAFC),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: isSelected ? StyleConstants.sidebarBackground : StyleConstants.borderLight,
            width: 1,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              size: 15,
              color: isSelected ? StyleConstants.accentCyan : StyleConstants.textMuted,
            ),
            const SizedBox(width: 6),
            Text(
              label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: isSelected ? FontWeight.w800 : FontWeight.w600,
                color: isSelected ? Colors.white : StyleConstants.textBody,
              ),
            ),
            if (badge != null) ...[
              const SizedBox(width: 6),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
                decoration: BoxDecoration(
                  color: isSelected ? StyleConstants.accentCyan.withValues(alpha: 0.25) : const Color(0xFFE2E8F0),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Text(
                  badge,
                  style: TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.w800,
                    color: isSelected ? StyleConstants.accentCyan : StyleConstants.textMuted,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  // ==========================================
  // 2. DISPATCH ACTIVE CATEGORY VIEW
  // ==========================================
  Widget _buildActiveCategoryView() {
    switch (_mainCategory) {
      case 'buku_besar':
        return _buildBukuBesarView();
      case 'order':
        return _buildCategoryOrdersWorkstation(
          categoryKey: 'order',
          title: 'Semua Transaksi & Pesanan',
          ordersList: _allOrders,
          accentColor: StyleConstants.primaryColor,
          icon: Icons.receipt_long_rounded,
        );
      case 'cuci':
        return _buildMachineCyclesWorkstation(
          categoryKey: 'cuci',
          title: 'Riwayat Layanan Mesin Cuci',
          rowsList: _cuciCycleRows,
          accentColor: StyleConstants.primaryColor,
          icon: Icons.local_laundry_service_rounded,
        );
      case 'pengering':
        return _buildMachineCyclesWorkstation(
          categoryKey: 'pengering',
          title: 'Riwayat Layanan Mesin Pengering',
          rowsList: _dryerCycleRows,
          accentColor: const Color(0xFFF59E0B),
          icon: Icons.wb_sunny_rounded,
        );
      case 'gosok':
        return _buildCategoryOrdersWorkstation(
          categoryKey: 'gosok',
          title: 'Riwayat Pesanan Gosok / Setrika',
          ordersList: _ironOrders,
          accentColor: const Color(0xFFF97316),
          icon: Icons.iron_rounded,
        );
      case 'stok':
        return _buildStockHistoryWorkstation();
      default:
        return _buildBukuBesarView();
    }
  }

  Set<String> _getOrderMachineNames(Order order) {
    final usages = _allUsagesByOrderId[order.id] ?? [];
    final assignedName = _machineNameMap[order.assignedMachineId];
    final names = usages
        .map((u) => u['machine_name']?.toString() ?? '')
        .where((name) => name.isNotEmpty)
        .toSet();
    if (assignedName != null && assignedName.isNotEmpty) {
      names.add(assignedName);
    }
    return names;
  }

  List<Map<String, dynamic>> _filterLedgerList(
    List<Map<String, dynamic>> entries,
    String query,
  ) {
    if (query.trim().isEmpty) return entries;
    return entries.where((entry) {
      final orderObj = entry['order_obj'];
      final machineNames =
          orderObj is Order ? _getOrderMachineNames(orderObj) : const <String>[];
      return HistorySearchHelper.matchesLedgerEntry(
        entry,
        query,
        machineNames: machineNames,
      );
    }).toList();
  }

  Widget _buildSearchField({
    required String hintText,
    required Color accentColor,
  }) {
    return SizedBox(
      height: 38,
      child: TextField(
        controller: _searchCtrl,
        style: const TextStyle(fontSize: 12.5),
        decoration: InputDecoration(
          prefixIcon: Icon(Icons.search_rounded, size: 18, color: accentColor),
          suffixIcon: _searchCtrl.text.isNotEmpty
              ? IconButton(
                  icon: const Icon(Icons.clear_rounded, size: 16, color: StyleConstants.textMuted),
                  tooltip: 'Hapus pencarian',
                  onPressed: () => _searchCtrl.clear(),
                )
              : null,
          hintText: hintText,
          hintStyle: const TextStyle(fontSize: 12, color: StyleConstants.textMuted),
          contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 0),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(8),
            borderSide: const BorderSide(color: StyleConstants.borderLight),
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(8),
            borderSide: const BorderSide(color: StyleConstants.borderLight),
          ),
          filled: true,
          fillColor: Colors.white,
        ),
      ),
    );
  }

  // ==========================================
  // VIEW 1: BUKU BESAR & KAS GLOBAL
  // ==========================================
  Widget _buildBukuBesarView() {
    final int totalOmzet = _laundry.totalPendapatan + _gosokData.totalPendapatan;
    final int totalKasMasuk = _laundry.totalDiterima + _gosokData.totalDiterima;
    final int totalPiutang = _laundry.totalPiutang + _gosokData.totalPiutang;
    final int netProfit = totalKasMasuk - _totalPengeluaran;
    final String query = _searchCtrl.text.trim();

    final filteredCombined = _filterLedgerList(_combinedLedgerEntries, query);
    final filteredCuci = _filterLedgerList(_cuciLedgerList, query);
    final filteredKering = _filterLedgerList(_keringLedgerList, query);
    final filteredGratis = _filterLedgerList(_gratisLedgerList, query);
    final filteredToko = _filterLedgerList(_tokoLedgerList, query);
    final filteredGosok = _filterLedgerList(_gosokList, query);
    final filteredPengeluaran = _filterLedgerList(_pengeluaranList, query);
    final filteredStockLogs = _stockLogsList
        .where((log) => HistorySearchHelper.matchesStockLog(log, query))
        .toList();

    List<Map<String, dynamic>> filteredList = [];
    switch (_bukuBesarSubTab) {
      case 'cuci':
        filteredList = filteredCuci;
        break;
      case 'pengering':
        filteredList = filteredKering;
        break;
      case 'gratis':
        filteredList = filteredGratis;
        break;
      case 'toko':
        filteredList = filteredToko;
        break;
      case 'gosok':
        filteredList = filteredGosok;
        break;
      case 'pengeluaran':
        filteredList = filteredPengeluaran;
        break;
      case 'semua':
      default:
        filteredList = filteredCombined;
    }

    final int activeResultCount =
        _bukuBesarSubTab == 'stok' ? filteredStockLogs.length : filteredList.length;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 4-in-1 Financial KPI Ribbon
        _buildFinancialKpiRibbon(
          totalOmzet: totalOmzet,
          totalKasMasuk: totalKasMasuk,
          totalPiutang: totalPiutang,
          totalPengeluaran: _totalPengeluaran,
          netProfit: netProfit,
        ),
        const SizedBox(height: 12),

        // Search Bar for Buku Besar (applies to all Buku Besar sub-tabs)
        Row(
          children: [
            Expanded(
              child: _buildSearchField(
                hintText: 'Cari nama pelanggan, no. WhatsApp, nota (#ID), layanan, metode bayar, pengeluaran, atau stok...',
                accentColor: StyleConstants.primaryColor,
              ),
            ),
            if (query.isNotEmpty) ...[
              const SizedBox(width: 10),
              Container(
                height: 38,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                decoration: BoxDecoration(
                  color: const Color(0xFFEFF6FF),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: const Color(0xFFBFDBFE)),
                ),
                alignment: Alignment.center,
                child: Text(
                  '$activeResultCount hasil ditemukan',
                  style: const TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w800,
                    color: Color(0xFF1D4ED8),
                  ),
                ),
              ),
            ],
          ],
        ),
        const SizedBox(height: 10),

        // Sub-filter Tabs for Buku Besar
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: [
              _ledgerSubTab('semua', 'Semua Mutasi (${filteredCombined.length})'),
              const SizedBox(width: 8),
              _ledgerSubTab('cuci', 'Layanan Cuci (${filteredCuci.length})'),
              const SizedBox(width: 8),
              _ledgerSubTab('pengering', 'Layanan Pengering (${filteredKering.length})'),
              if (_gratisLedgerList.isNotEmpty) ...[
                const SizedBox(width: 8),
                _ledgerSubTab('gratis', 'Cuci Gratis (${filteredGratis.length})'),
              ],
              if (_tokoLedgerList.isNotEmpty) ...[
                const SizedBox(width: 8),
                _ledgerSubTab('toko', 'Produk Toko (${filteredToko.length})'),
              ],
              const SizedBox(width: 8),
              _ledgerSubTab('gosok', 'Setrika (${filteredGosok.length})'),
              const SizedBox(width: 8),
              _ledgerSubTab('pengeluaran', 'Pengeluaran Kas (${filteredPengeluaran.length})'),
              if (_stockLogsList.isNotEmpty) ...[
                const SizedBox(width: 8),
                _ledgerSubTab('stok', 'Riwayat Restock (${filteredStockLogs.length})'),
              ],
            ],
          ),
        ),
        const SizedBox(height: 10),

        // Data Table
        Expanded(
          child: _bukuBesarSubTab == 'stok'
              ? (filteredStockLogs.isEmpty
                  ? _buildEmptyState(
                      query.isNotEmpty
                          ? 'Tidak ada riwayat update stok yang sesuai dengan pencarian "$query".'
                          : 'Belum ada riwayat update stok pada tanggal ini.',
                    )
                  : _buildStockLogsTable(filteredStockLogs))
              : (filteredList.isEmpty
                  ? _buildEmptyState(
                      query.isNotEmpty
                          ? 'Tidak ada data pembukuan yang sesuai dengan pencarian "$query".'
                          : 'Belum ada transaksi atau pengeluaran pada tanggal ini.',
                    )
                  : _buildLedgerTable(filteredList, totalKasMasuk, _totalPengeluaran)),
        ),
      ],
    );
  }

  Widget _ledgerSubTab(String key, String label) {
    final isSelected = _bukuBesarSubTab == key;
    return InkWell(
      onTap: () => setState(() => _bukuBesarSubTab = key),
      borderRadius: BorderRadius.circular(6),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
        decoration: BoxDecoration(
          color: isSelected ? StyleConstants.sidebarBackground : Colors.white,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: isSelected ? StyleConstants.sidebarBackground : StyleConstants.borderLight),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w700,
            color: isSelected ? Colors.white : StyleConstants.textBody,
          ),
        ),
      ),
    );
  }

  Widget _buildFinancialKpiRibbon({
    required int totalOmzet,
    required int totalKasMasuk,
    required int totalPiutang,
    required int totalPengeluaran,
    required int netProfit,
  }) {
    final bool canSeeRevenue = RevenueLockManager.instance.isRevenueVisible();

    return Row(
      children: [
        Expanded(
          child: _buildFinancialKpiCard(
            title: 'TOTAL OMZET KOTOR',
            value: canSeeRevenue ? formatRp(totalOmzet) : 'Rp •••••• 🔒',
            icon: canSeeRevenue ? Icons.storefront_rounded : Icons.lock_outline_rounded,
            color: StyleConstants.primaryColor,
            onTap: () => RevenueLockManager.instance.promptUnlock(context),
            tooltip: !canSeeRevenue
                ? 'Terkunci untuk kasir. Klik untuk membuka dengan password admin.'
                : (RevenueLockManager.instance.isUnlocked ? 'Total omzet terbuka. Klik jika ingin mengunci kembali.' : null),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: _buildFinancialKpiCard(
            title: 'KAS MASUK (TUNAI/QRIS)',
            value: canSeeRevenue ? formatRp(totalKasMasuk) : 'Rp •••••• 🔒',
            icon: canSeeRevenue ? Icons.arrow_downward_rounded : Icons.lock_outline_rounded,
            color: StyleConstants.successColor,
            onTap: () => RevenueLockManager.instance.promptUnlock(context),
            tooltip: !canSeeRevenue
                ? 'Terkunci untuk kasir. Klik untuk membuka dengan password admin.'
                : (RevenueLockManager.instance.isUnlocked ? 'Total kas masuk terbuka. Klik jika ingin mengunci kembali.' : null),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: _buildFinancialKpiCard(
            title: 'PENGELUARAN KAS',
            value: canSeeRevenue ? formatRp(totalPengeluaran) : 'Rp •••••• 🔒',
            icon: canSeeRevenue ? Icons.arrow_upward_rounded : Icons.lock_outline_rounded,
            color: StyleConstants.dangerColor,
            onTap: () => RevenueLockManager.instance.promptUnlock(context),
            tooltip: !canSeeRevenue
                ? 'Terkunci untuk kasir. Klik untuk membuka dengan password admin.'
                : (RevenueLockManager.instance.isUnlocked ? 'Total pengeluaran terbuka. Klik jika ingin mengunci kembali.' : null),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: _buildFinancialKpiCard(
            title: 'LABA BERSIH HARIAN',
            value: canSeeRevenue ? formatRp(netProfit) : 'Rp •••••• 🔒',
            icon: canSeeRevenue ? Icons.account_balance_rounded : Icons.lock_outline_rounded,
            color: netProfit >= 0 ? StyleConstants.successColor : StyleConstants.dangerColor,
            isHighlight: true,
            onTap: () => RevenueLockManager.instance.promptUnlock(context),
            tooltip: !canSeeRevenue
                ? 'Terkunci untuk kasir. Klik untuk membuka dengan password admin.'
                : (RevenueLockManager.instance.isUnlocked ? 'Laba bersih terbuka. Klik jika ingin mengunci kembali.' : null),
          ),
        ),
      ],
    );
  }

  Widget _buildFinancialKpiCard({
    required String title,
    required String value,
    required IconData icon,
    required Color color,
    bool isHighlight = false,
    VoidCallback? onTap,
    String? tooltip,
  }) {
    Widget card = Container(
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: isHighlight ? color.withValues(alpha: 0.4) : StyleConstants.borderLight, width: isHighlight ? 1.5 : 1),
        boxShadow: [
          BoxShadow(
            color: color.withValues(alpha: isHighlight ? 0.12 : 0.04),
            blurRadius: 8,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: Container(
          decoration: BoxDecoration(
            border: Border(top: BorderSide(color: color, width: 3)),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          child: Row(
            children: [
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: color.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Icon(icon, color: color, size: 18),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: const TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w800,
                        color: StyleConstants.textMuted,
                        letterSpacing: 0.4,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      value,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w900,
                        color: isHighlight ? color : StyleConstants.textHeading,
                        letterSpacing: -0.3,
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
    );

    if (onTap != null) {
      card = Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(12),
          child: card,
        ),
      );
    }

    if (tooltip != null && tooltip.isNotEmpty) {
      card = Tooltip(
        message: tooltip,
        preferBelow: false,
        child: card,
      );
    }

    return card;
  }

  Widget _vDivider() {
    return Container(
      width: 1,
      height: 22,
      margin: const EdgeInsets.symmetric(horizontal: 8),
      color: const Color(0xFFE2E8F0),
    );
  }

  Color _getLedgerCategoryColor(String category) {
    final c = category.toLowerCase();
    if (c.contains('pengeluaran')) return StyleConstants.dangerColor;
    if (c.contains('gratis') || c.contains('kupon') || c.contains('reward')) return const Color(0xFFD97706); // Gold for Cuci Gratis
    if (c.contains('pengering') && !c.contains('cuci')) return const Color(0xFFD97706); // Amber for Dryer
    if (c.contains('cuci') && !c.contains('pengering')) return const Color(0xFF2563EB); // Blue for Washer
    if (c.contains('cuci') && c.contains('pengering')) return const Color(0xFF0284C7); // Cyan / Combo
    if (c.contains('setrika') || c.contains('gosok')) return const Color(0xFF7C3AED); // Purple
    if (c.contains('toko') || c.contains('sabun') || c.contains('produk')) return const Color(0xFF059669); // Emerald
    return StyleConstants.primaryColor;
  }

  Widget _buildLedgerTable(List<Map<String, dynamic>> items, int totalIn, int totalOut) {
    final int itemsIn = items.where((it) => it['type'] != 'expense').fold<int>(0, (sum, it) => sum + ((it['income_amount'] as int?) ?? 0));
    final int itemsOut = items.where((it) => it['type'] == 'expense').fold<int>(0, (sum, it) => sum + ((it['amount'] as int?) ?? 0));

    return Container(
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0xFFE2E8F0), width: 1.2),
        boxShadow: [
          BoxShadow(
            color: const Color(0xFF0F172A).withValues(alpha: 0.03),
            blurRadius: 6,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Table Header
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
            decoration: const BoxDecoration(
              color: Color(0xFFF8FAFC),
              border: Border(bottom: BorderSide(color: Color(0xFFCBD5E1), width: 1.5)),
            ),
            child: Row(
              children: [
                const SizedBox(width: 40, child: Text('NO', textAlign: TextAlign.center, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900, color: StyleConstants.textMuted))),
                _vDivider(),
                const Expanded(flex: 3, child: Text('DESKRIPSI / PELANGGAN', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900, color: StyleConstants.textMuted))),
                _vDivider(),
                const Expanded(flex: 2, child: Text('KATEGORI', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900, color: StyleConstants.textMuted))),
                _vDivider(),
                const SizedBox(width: 90, child: Text('METODE', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900, color: StyleConstants.textMuted))),
                _vDivider(),
                const SizedBox(width: 110, child: Text('STATUS', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900, color: StyleConstants.textMuted))),
                _vDivider(),
                const SizedBox(width: 120, child: Text('KAS MASUK', textAlign: TextAlign.right, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900, color: StyleConstants.successColor))),
                _vDivider(),
                const SizedBox(width: 120, child: Text('KAS KELUAR', textAlign: TextAlign.right, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900, color: StyleConstants.dangerColor))),
                _vDivider(),
                const SizedBox(width: 65, child: Text('WAKTU', textAlign: TextAlign.center, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900, color: StyleConstants.textMuted))),
              ],
            ),
          ),

          // Scrollable Rows
          Expanded(
            child: ListView.separated(
              itemCount: items.length,
              separatorBuilder: (ctx, i) => const Divider(height: 1, thickness: 1, color: Color(0xFFE2E8F0)),
              itemBuilder: (ctx, i) {
                final item = items[i];
                final bool isExpense = item['type'] == 'expense';
                final isEven = i % 2 == 0;

                return Material(
                  color: isEven ? Colors.white : const Color(0xFFF8FAFC),
                  child: InkWell(
                    onTap: item['order_obj'] != null ? () => _showOrderDetailsDialog(item['order_obj'] as Order) : null,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                      child: Row(
                        children: [
                          SizedBox(
                            width: 40,
                            child: Text(
                              '${i + 1}.',
                              textAlign: TextAlign.center,
                              style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 12, color: StyleConstants.textMuted),
                            ),
                          ),
                          _vDivider(),
                          Expanded(
                            flex: 3,
                            child: Text(
                              item['title'] ?? '-',
                              style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 13, color: StyleConstants.textHeading),
                            ),
                          ),
                          _vDivider(),
                          Expanded(
                            flex: 2,
                            child: Text(
                              item['category'] ?? '-',
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                color: isExpense ? StyleConstants.dangerColor : _getLedgerCategoryColor(item['category'] ?? ''),
                              ),
                            ),
                          ),
                          _vDivider(),
                          SizedBox(
                            width: 90,
                            child: Text(
                              item['payment_method'] ?? 'TUNAI',
                              style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: StyleConstants.textBody),
                            ),
                          ),
                          _vDivider(),
                          SizedBox(
                            width: 110,
                            child: Text(
                              item['status'] ?? '-',
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w700,
                                color: isExpense ? StyleConstants.dangerColor : StyleConstants.successColor,
                              ),
                            ),
                          ),
                          _vDivider(),
                          SizedBox(
                            width: 120,
                            child: Text(
                              isExpense ? '-' : formatRp(item['income_amount'] ?? 0),
                              textAlign: TextAlign.right,
                              style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 13, color: StyleConstants.successColor),
                            ),
                          ),
                          _vDivider(),
                          SizedBox(
                            width: 120,
                            child: Text(
                              isExpense ? formatRp(item['amount'] ?? 0) : '-',
                              textAlign: TextAlign.right,
                              style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 13, color: StyleConstants.dangerColor),
                            ),
                          ),
                          _vDivider(),
                          SizedBox(
                            width: 65,
                            child: Text(
                              item['time'] ?? '--:--',
                              textAlign: TextAlign.center,
                              style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 12, color: StyleConstants.textMuted),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          ),

          // Table Footer Summary with Border
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            decoration: const BoxDecoration(
              color: Color(0xFFF8FAFC),
              border: Border(top: BorderSide(color: Color(0xFFCBD5E1), width: 1.5)),
            ),
            child: Row(
              children: [
                Text(
                  'Total ${items.length} Baris Pembukuan',
                  style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 12, color: StyleConstants.textMuted),
                ),
                const Spacer(),
                InkWell(
                  onTap: () => RevenueLockManager.instance.promptUnlock(context),
                  borderRadius: BorderRadius.circular(4),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                    child: Text(
                      'Kas Masuk: ${RevenueLockManager.instance.formatRevenue(itemsIn)}',
                      style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 12.5, color: StyleConstants.successColor),
                    ),
                  ),
                ),
                const SizedBox(width: 20),
                InkWell(
                  onTap: () => RevenueLockManager.instance.promptUnlock(context),
                  borderRadius: BorderRadius.circular(4),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                    child: Text(
                      'Kas Keluar: ${RevenueLockManager.instance.formatRevenue(itemsOut)}',
                      style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 12.5, color: StyleConstants.dangerColor),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // ==========================================
  // VIEW 2: UNIFIED CATEGORY ORDERS WORKSTATION
  // ==========================================
  Widget _buildCategoryOrdersWorkstation({
    required String categoryKey,
    required String title,
    required List<Order> ordersList,
    required Color accentColor,
    required IconData icon,
  }) {
    final query = _searchCtrl.text.trim();

    final filtered = ordersList.where((order) {
      final orderMachines = _getOrderMachineNames(order);
      final matchesQuery = HistorySearchHelper.matchesOrder(
        order,
        query,
        machineNames: orderMachines,
      );

      bool matchesStatus = true;
      if (_statusFilter != 'Semua') {
        final s = order.status.toLowerCase();
        if (_statusFilter == 'Pending') matchesStatus = (s == 'pending');
        if (_statusFilter == 'Proses') matchesStatus = (s == 'proses' || s == 'processing');
        if (_statusFilter == 'Selesai') matchesStatus = (s == 'completed' || s == 'selesai' || s == 'siap diambil');
      }

      bool matchesPayment = true;
      if (_paymentFilter != 'Semua') {
        if (_paymentFilter == 'Lunas') matchesPayment = order.isPaid;
        if (_paymentFilter == 'Belum Lunas') matchesPayment = (!order.isPaid && order.paidAmount == 0);
        if (_paymentFilter == 'Cicilan') matchesPayment = (!order.isPaid && order.paidAmount > 0);
      }

      bool matchesMachine = true;
      if (_selectedMachineFilter.isNotEmpty && (categoryKey == 'cuci' || categoryKey == 'pengering' || categoryKey == 'order')) {
        matchesMachine = orderMachines.any((m) => _selectedMachineFilter.contains(m));
      }

      return matchesQuery && matchesStatus && matchesPayment && matchesMachine;
    }).toList();

    int countSelesai = 0;
    int countProses = 0;
    int countPending = 0;
    int totalNilai = 0;
    int totalTargetQty = 0;

    for (var o in filtered) {
      totalNilai += o.totalAmount;
      final s = o.status.toLowerCase();
      if (s == 'completed' || s == 'selesai' || s == 'siap diambil') {
        countSelesai++;
      } else if (s == 'proses' || s == 'processing') {
        countProses++;
      } else {
        countPending++;
      }

      for (var it in o.items) {
        if (categoryKey == 'cuci' && _isCuciItem(it)) {
          totalTargetQty += it.quantity;
        } else if (categoryKey == 'pengering' && _isPengeringItem(it)) {
          totalTargetQty += it.quantity;
        } else if (categoryKey == 'gosok') {
          totalTargetQty += it.quantity;
        } else if (categoryKey == 'order') {
          totalTargetQty += it.quantity;
        }
      }
    }

    final int totalActivations = categoryKey == 'cuci'
        ? _washerUsageHistory.length
        : (categoryKey == 'pengering' ? _dryerUsageHistory.length : 0);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 1. 4-in-1 KPI Ribbon (Lifecycle Status)
        Row(
          children: [
            Expanded(
              child: _buildFinancialKpiCard(
                title: 'TOTAL PESANAN',
                value: RevenueLockManager.instance.formatOrderCountWithOmzet(filtered.length, totalNilai),
                icon: icon,
                color: accentColor,
                onTap: () => RevenueLockManager.instance.promptUnlock(context),
                tooltip: !RevenueLockManager.instance.isRevenueVisible()
                    ? 'Terkunci untuk kasir. Klik untuk membuka dengan password admin.'
                    : (RevenueLockManager.instance.isUnlocked ? 'Total pesanan terbuka. Klik jika ingin mengunci kembali.' : null),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: _buildFinancialKpiCard(
                title: categoryKey == 'cuci'
                    ? 'TOTAL SIKLUS DIPESAN'
                    : (categoryKey == 'pengering' ? 'TOTAL SIKLUS PENGERING' : 'TOTAL ITEM LAYANAN'),
                value: '$totalTargetQty Siklus / Item',
                icon: Icons.repeat_rounded,
                color: StyleConstants.secondaryColor,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: _buildFinancialKpiCard(
                title: (categoryKey == 'cuci' || categoryKey == 'pengering')
                    ? 'TOTAL MESIN DIHIDUPKAN'
                    : 'STATUS LUNAS',
                value: (categoryKey == 'cuci' || categoryKey == 'pengering')
                    ? '$totalActivations Kali Dihidupkan'
                    : '$countSelesai Lunas',
                icon: (categoryKey == 'cuci' || categoryKey == 'pengering')
                    ? Icons.power_rounded
                    : Icons.check_circle_rounded,
                color: StyleConstants.successColor,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: _buildFinancialKpiCard(
                title: 'STATUS PENGERJAAN',
                value: '$countSelesai Selesai • $countProses Proses',
                icon: Icons.hourglass_top_rounded,
                color: countPending > 0 ? StyleConstants.warningColor : StyleConstants.infoColor,
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),

        // 2. Search Bar & Filter Chips (Includes Dropdown Filter Mesin)
        Row(
          children: [
            Expanded(
              child: _buildSearchField(
                hintText: 'Cari nama pelanggan, nomor WhatsApp, nomor nota, mesin, atau item...',
                accentColor: accentColor,
              ),
            ),
            const SizedBox(width: 10),

            // Dropdown Filter Mesin (Multi-Select with Badge Runs)
            if (categoryKey == 'cuci' || categoryKey == 'pengering' || categoryKey == 'order') ...[
              _buildMachineFilterDropdown(categoryKey, accentColor),
              const SizedBox(width: 8),
            ],

            // Status Filter Chips
            _filterChipGroup(
              label: 'Status:',
              currentVal: _statusFilter,
              options: ['Semua', 'Pending', 'Proses', 'Selesai'],
              onSelected: (val) => setState(() => _statusFilter = val),
            ),
            const SizedBox(width: 8),

            // Payment Filter Chips
            _filterChipGroup(
              label: 'Bayar:',
              currentVal: _paymentFilter,
              options: ['Semua', 'Lunas', 'Belum Lunas', 'Cicilan'],
              onSelected: (val) => setState(() => _paymentFilter = val),
            ),
          ],
        ),
        const SizedBox(height: 10),

        // 3. Data Table
        Expanded(
          child: filtered.isEmpty
              ? _buildEmptyState('Tidak ada pesanan $title yang sesuai dengan filter tanggal, mesin, atau pencarian.')
              : _buildCategoryOrdersTable(filtered, categoryKey, accentColor),
        ),
      ],
    );
  }

  // ==========================================
  // DROPDOWN FILTER MESIN (MULTI-SELECT)
  // ==========================================
  Widget _buildMachineFilterDropdown(String categoryKey, Color accentColor) {
    final isWasher = categoryKey == 'cuci';
    final isDryer = categoryKey == 'pengering';
    final List<MachineModel> targetMachines = isWasher
        ? _washerMachines
        : (isDryer ? _dryerMachines : [..._washerMachines, ..._dryerMachines]);
    final Map<String, int> usageMap = isWasher
        ? _washerUsageCountMap
        : (isDryer ? _dryerUsageCountMap : {..._washerUsageCountMap, ..._dryerUsageCountMap});

    final bool hasSelection = _selectedMachineFilter.isNotEmpty;
    final int selectedCount = _selectedMachineFilter.length;

    String label = 'Filter Mesin';
    if (selectedCount == 1) {
      final mName = _selectedMachineFilter.first;
      if (mName == 'Antrian (Belum Dihidupkan)') {
        final qCount = (isWasher ? _cuciCycleRows : _dryerCycleRows).where((r) => r.isQueue).length;
        label = 'Antrian ($qCount Siklus)';
      } else {
        final runs = usageMap[mName] ?? 0;
        label = '$mName ($runs Kali)';
      }
    } else if (selectedCount > 1) {
      label = '$selectedCount Filter Dipilih';
    }

    return InkWell(
      onTap: () => _openMachineFilterModal(targetMachines, usageMap, accentColor, categoryKey),
      borderRadius: BorderRadius.circular(8),
      child: Container(
        height: 38,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: BoxDecoration(
          color: hasSelection ? accentColor.withValues(alpha: 0.1) : Colors.white,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: hasSelection ? accentColor : StyleConstants.borderLight,
            width: hasSelection ? 1.5 : 1.0,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              isDryer ? Icons.wb_sunny_rounded : Icons.local_laundry_service_rounded,
              size: 16,
              color: hasSelection ? accentColor : StyleConstants.textMuted,
            ),
            const SizedBox(width: 6),
            Text(
              label,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: hasSelection ? FontWeight.w800 : FontWeight.w600,
                color: hasSelection ? accentColor : StyleConstants.textBody,
              ),
            ),
            if (hasSelection) ...[
              const SizedBox(width: 6),
              InkWell(
                onTap: () => setState(() => _selectedMachineFilter.clear()),
                child: Icon(Icons.cancel_rounded, size: 15, color: accentColor),
              ),
            ] else ...[
              const SizedBox(width: 4),
              const Icon(Icons.arrow_drop_down_rounded, size: 18, color: StyleConstants.textMuted),
            ],
          ],
        ),
      ),
    );
  }

  void _openMachineFilterModal(
    List<MachineModel> machines,
    Map<String, int> usageMap,
    Color accentColor,
    String categoryKey,
  ) {
    final Set<String> tempSelected = Set<String>.from(_selectedMachineFilter);
    final icon = categoryKey == 'pengering' ? Icons.wb_sunny_rounded : Icons.local_laundry_service_rounded;
    final int queueCount = (categoryKey == 'cuci'
        ? _cuciCycleRows
        : (categoryKey == 'pengering' ? _dryerCycleRows : <MachineCycleRow>[]))
        .where((r) => r.isQueue)
        .length;
    const String queueFilterKey = 'Antrian (Belum Dihidupkan)';

    showDialog(
      context: context,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (context, setDialogState) {
            return Dialog(
              backgroundColor: Colors.white,
              surfaceTintColor: Colors.white,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
              elevation: 16,
              child: Container(
                width: 420,
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(22),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // Header
                    Padding(
                      padding: const EdgeInsets.fromLTRB(20, 18, 16, 14),
                      child: Row(
                        children: [
                          Container(
                            padding: const EdgeInsets.all(8),
                            decoration: BoxDecoration(
                              color: accentColor.withValues(alpha: 0.1),
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: Icon(icon, size: 18, color: accentColor),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  categoryKey == 'pengering'
                                      ? 'Filter Mesin Pengering'
                                      : 'Filter Unit Mesin Cuci',
                                  style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 15.5, color: StyleConstants.textHeading),
                                ),
                                const Text(
                                  'Pilih satu atau beberapa mesin untuk difilter',
                                  style: TextStyle(fontSize: 11.5, color: StyleConstants.textMuted),
                                ),
                              ],
                            ),
                          ),
                          IconButton(
                            icon: const Icon(Icons.close_rounded, size: 20, color: StyleConstants.textMuted),
                            onPressed: () => Navigator.pop(ctx),
                          ),
                        ],
                      ),
                    ),
                    const Divider(height: 1, color: StyleConstants.borderLight),

                    // Quick Actions Row
                    Padding(
                      padding: const EdgeInsets.fromLTRB(20, 8, 20, 4),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          TextButton.icon(
                            onPressed: () {
                              setDialogState(() {
                                tempSelected.clear();
                                for (var m in machines) {
                                  tempSelected.add(m.name);
                                }
                                if (queueCount > 0) {
                                  tempSelected.add(queueFilterKey);
                                }
                              });
                            },
                            icon: const Icon(Icons.select_all_rounded, size: 16),
                            label: const Text('Pilih Semua', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
                            style: TextButton.styleFrom(foregroundColor: accentColor),
                          ),
                          TextButton.icon(
                            onPressed: () {
                              setDialogState(() {
                                tempSelected.clear();
                              });
                            },
                            icon: const Icon(Icons.clear_all_rounded, size: 16),
                            label: const Text('Reset (Semua)', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
                            style: TextButton.styleFrom(foregroundColor: StyleConstants.textMuted),
                          ),
                        ],
                      ),
                    ),

                    // Machine List with Checkbox & Run Badges + Antrian Option
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 280),
                      child: ListView.separated(
                        shrinkWrap: true,
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        itemCount: machines.length + (queueCount > 0 ? 1 : 0),
                        separatorBuilder: (c, i) => const Divider(height: 1, thickness: 1, color: Color(0xFFE2E8F0)),
                        itemBuilder: (c, i) {
                          if (queueCount > 0 && i == 0) {
                            final isChecked = tempSelected.contains(queueFilterKey);
                            return InkWell(
                              onTap: () {
                                setDialogState(() {
                                  if (isChecked) {
                                    tempSelected.remove(queueFilterKey);
                                  } else {
                                    tempSelected.add(queueFilterKey);
                                  }
                                });
                              },
                              borderRadius: BorderRadius.circular(8),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
                                child: Row(
                                  children: [
                                    Checkbox(
                                      value: isChecked,
                                      activeColor: StyleConstants.warningColor,
                                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
                                      onChanged: (v) {
                                        setDialogState(() {
                                          if (v == true) {
                                            tempSelected.add(queueFilterKey);
                                          } else {
                                            tempSelected.remove(queueFilterKey);
                                          }
                                        });
                                      },
                                    ),
                                    const Icon(Icons.hourglass_top_rounded, size: 16, color: StyleConstants.warningColor),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        'Antrian (Belum Dihidupkan)',
                                        style: TextStyle(
                                          fontSize: 13,
                                          fontWeight: isChecked ? FontWeight.w800 : FontWeight.w600,
                                          color: isChecked ? StyleConstants.textHeading : StyleConstants.textBody,
                                        ),
                                      ),
                                    ),
                                    Container(
                                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2.5),
                                      decoration: BoxDecoration(
                                        color: StyleConstants.warningColor.withValues(alpha: 0.12),
                                        borderRadius: BorderRadius.circular(8),
                                        border: Border.all(
                                          color: StyleConstants.warningColor.withValues(alpha: 0.3),
                                        ),
                                      ),
                                      child: Text(
                                        '$queueCount Siklus',
                                        style: const TextStyle(
                                          fontSize: 11,
                                          fontWeight: FontWeight.w800,
                                          color: StyleConstants.warningColor,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            );
                          }

                          final mIndex = queueCount > 0 ? (i - 1) : i;
                          final m = machines[mIndex];
                          final count = usageMap[m.name] ?? 0;
                          final isChecked = tempSelected.contains(m.name);

                          return InkWell(
                            onTap: () {
                              setDialogState(() {
                                if (isChecked) {
                                  tempSelected.remove(m.name);
                                } else {
                                  tempSelected.add(m.name);
                                }
                              });
                            },
                            borderRadius: BorderRadius.circular(8),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
                              child: Row(
                                children: [
                                  Checkbox(
                                    value: isChecked,
                                    activeColor: accentColor,
                                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
                                    onChanged: (v) {
                                      setDialogState(() {
                                        if (v == true) {
                                          tempSelected.add(m.name);
                                        } else {
                                          tempSelected.remove(m.name);
                                        }
                                      });
                                    },
                                  ),
                                  Icon(icon, size: 16, color: count > 0 ? accentColor : StyleConstants.textMuted),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Text(
                                      m.name,
                                      style: TextStyle(
                                        fontSize: 13,
                                        fontWeight: isChecked ? FontWeight.w800 : FontWeight.w600,
                                        color: isChecked ? StyleConstants.textHeading : StyleConstants.textBody,
                                      ),
                                    ),
                                  ),
                                  Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2.5),
                                    decoration: BoxDecoration(
                                      color: count > 0 ? accentColor.withValues(alpha: 0.12) : const Color(0xFFF1F5F9),
                                      borderRadius: BorderRadius.circular(8),
                                      border: Border.all(
                                        color: count > 0 ? accentColor.withValues(alpha: 0.3) : StyleConstants.borderLight,
                                      ),
                                    ),
                                    child: Text(
                                      '$count Kali Berjalan',
                                      style: TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w800,
                                        color: count > 0 ? accentColor : StyleConstants.textMuted,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                    const SizedBox(height: 10),
                    const Divider(height: 1, color: StyleConstants.borderLight),

                    // Apply Button
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
                      child: ElevatedButton(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: accentColor,
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(vertical: 13),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                          elevation: 0,
                        ),
                        onPressed: () {
                          setState(() {
                            _selectedMachineFilter = tempSelected;
                          });
                          Navigator.pop(ctx);
                        },
                        child: Text(
                          tempSelected.isEmpty
                              ? 'Terapkan (Tampilkan Semua Mesin)'
                              : 'Terapkan Filter (${tempSelected.length} Mesin Dipilih)',
                          style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 13),
                        ),
                      ),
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

  Widget _filterChipGroup({
    required String label,
    required String currentVal,
    required List<String> options,
    required ValueChanged<String> onSelected,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: StyleConstants.borderLight),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(label, style: const TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: StyleConstants.textMuted)),
          const SizedBox(width: 4),
          ...options.map((opt) {
            final isSel = currentVal == opt;
            return InkWell(
              onTap: () => onSelected(opt),
              borderRadius: BorderRadius.circular(6),
              child: Container(
                margin: const EdgeInsets.symmetric(horizontal: 2),
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: isSel ? StyleConstants.sidebarBackground : Colors.transparent,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  opt,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: isSel ? FontWeight.w800 : FontWeight.w600,
                    color: isSel ? Colors.white : StyleConstants.textBody,
                  ),
                ),
              ),
            );
          }),
        ],
      ),
    );
  }

  Widget _buildCategoryOrdersTable(List<Order> orders, String categoryKey, Color accentColor) {
    return Container(
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0xFFE2E8F0), width: 1.2),
        boxShadow: [
          BoxShadow(
            color: const Color(0xFF0F172A).withValues(alpha: 0.03),
            blurRadius: 6,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Table Header
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
            decoration: const BoxDecoration(
              color: Color(0xFFF8FAFC),
              border: Border(bottom: BorderSide(color: Color(0xFFCBD5E1), width: 1.5)),
            ),
            child: Row(
              children: [
                const SizedBox(width: 40, child: Text('NO', textAlign: TextAlign.center, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900, color: StyleConstants.textMuted))),
                _vDivider(),
                const SizedBox(width: 55, child: Text('WAKTU', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900, color: StyleConstants.textMuted))),
                if (categoryKey == 'cuci' || categoryKey == 'pengering') ...[
                  _vDivider(),
                  const Expanded(flex: 3, child: Text('MESIN DIGUNAKAN', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900, color: StyleConstants.textMuted))),
                ],
                _vDivider(),
                const Expanded(flex: 3, child: Text('PELANGGAN', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900, color: StyleConstants.textMuted))),
                _vDivider(),
                const Expanded(flex: 3, child: Text('RINCIAN ITEM', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900, color: StyleConstants.textMuted))),
                _vDivider(),
                const SizedBox(width: 115, child: Center(child: Text('STATUS', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900, color: StyleConstants.textMuted)))),
                _vDivider(),
                const SizedBox(width: 105, child: Center(child: Text('PEMBAYARAN', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900, color: StyleConstants.textMuted)))),
                _vDivider(),
                const SizedBox(width: 105, child: Align(alignment: Alignment.centerRight, child: Text('TOTAL', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900, color: StyleConstants.textMuted)))),
                _vDivider(),
                const SizedBox(width: 65, child: Center(child: Text('NOTA', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900, color: StyleConstants.textMuted)))),
                _vDivider(),
                const SizedBox(width: 112, child: Center(child: Text('AKSI', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900, color: StyleConstants.textMuted)))),
              ],
            ),
          ),

          // Scrollable Orders List
          Expanded(
            child: ListView.separated(
              itemCount: orders.length,
              separatorBuilder: (ctx, i) => const Divider(height: 1, thickness: 1, color: Color(0xFFE2E8F0)),
              itemBuilder: (ctx, i) {
                final order = orders[i];
                final isDone = order.status.toLowerCase() == 'completed' || order.status.toLowerCase() == 'selesai' || order.status.toLowerCase() == 'siap diambil';
                final isProcessing = order.status.toLowerCase() == 'proses' || order.status.toLowerCase() == 'processing';
                final machineInfo = _getMachineInfoForOrder(order, defaultCategory: categoryKey);
                final isEven = i % 2 == 0;

                return Material(
                  color: isEven ? Colors.white : const Color(0xFFF8FAFC),
                  child: InkWell(
                    onTap: () => _showOrderDetailsDialog(order),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                      child: Row(
                        children: [
                          SizedBox(
                            width: 40,
                            child: Text(
                              '${i + 1}.',
                              textAlign: TextAlign.center,
                              style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 12, color: StyleConstants.textMuted),
                            ),
                          ),
                          _vDivider(),
                          SizedBox(
                            width: 55,
                            child: Text(
                              DateFormat('HH:mm').format(order.orderDate),
                              style: const TextStyle(fontSize: 12, color: StyleConstants.textMuted, fontWeight: FontWeight.w600),
                            ),
                          ),
                          if (categoryKey == 'cuci' || categoryKey == 'pengering') ...[
                            _vDivider(),
                            Expanded(
                              flex: 3,
                              child: Row(
                                children: [
                                  Icon(
                                    categoryKey == 'cuci' ? Icons.local_laundry_service_rounded : Icons.wb_sunny_rounded,
                                    size: 15,
                                    color: accentColor,
                                  ),
                                  const SizedBox(width: 6),
                                  Expanded(
                                    child: Text(
                                      machineInfo,
                                      style: TextStyle(
                                        fontWeight: FontWeight.w800,
                                        fontSize: 12.5,
                                        color: machineInfo.contains('Antrian') ? StyleConstants.warningColor : StyleConstants.textHeading,
                                      ),
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                          _vDivider(),
                          Expanded(
                            flex: 3,
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Text(order.customerName, style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 13, color: StyleConstants.textHeading)),
                                if (order.customerPhone != null && order.customerPhone!.isNotEmpty)
                                  Text(order.customerPhone!, style: const TextStyle(fontSize: 11, color: StyleConstants.textMuted)),
                              ],
                            ),
                          ),
                          _vDivider(),
                          Expanded(
                            flex: 3,
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Text(
                                  order.items.map((it) => '${it.quantity}x ${it.itemName}').join(', '),
                                  style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: StyleConstants.textBody),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                Builder(
                                  builder: (_) {
                                    final notes = order.items
                                        .map((it) => TubNoteHelper.formatForDisplay(
                                              it.note,
                                              itemName: it.itemName,
                                              machineType: it.machineType,
                                            ))
                                        .where((n) => n.isNotEmpty)
                                        .join(' • ');
                                    if (notes.isEmpty) return const SizedBox.shrink();
                                    return Padding(
                                      padding: const EdgeInsets.only(top: 2),
                                      child: Row(
                                        children: [
                                          const Icon(Icons.scale_rounded, size: 11, color: StyleConstants.primaryColor),
                                          const SizedBox(width: 4),
                                          Expanded(
                                            child: Text(
                                              notes,
                                              style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: StyleConstants.primaryColor),
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                            ),
                                          ),
                                        ],
                                      ),
                                    );
                                  },
                                ),
                              ],
                            ),
                          ),
                          _vDivider(),
                          SizedBox(
                            width: 115,
                            child: Center(
                              child: Container(
                                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3.5),
                                decoration: BoxDecoration(
                                  color: isDone ? StyleConstants.statusSuccessBg : (isProcessing ? StyleConstants.statusInfoBg : StyleConstants.statusWarningBg),
                                  borderRadius: BorderRadius.circular(12),
                                ),
                                child: Text(
                                  isDone ? 'SELESAI / SUKSES' : (isProcessing ? 'SEDANG PROSES' : 'PENDING'),
                                  style: TextStyle(
                                    fontSize: 10,
                                    fontWeight: FontWeight.w900,
                                    color: isDone ? StyleConstants.statusSuccessText : (isProcessing ? StyleConstants.statusInfoText : StyleConstants.statusWarningText),
                                  ),
                                  textAlign: TextAlign.center,
                                ),
                              ),
                            ),
                          ),
                          _vDivider(),
                          SizedBox(
                            width: 105,
                            child: Center(
                              child: Container(
                                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3.5),
                                decoration: BoxDecoration(
                                  color: order.isPaid ? StyleConstants.statusSuccessBg : StyleConstants.statusDangerBg,
                                  borderRadius: BorderRadius.circular(12),
                                ),
                                child: Text(
                                  order.isPaid ? 'LUNAS' : (order.paidAmount > 0 ? 'CICILAN' : 'BELUM BAYAR'),
                                  style: TextStyle(
                                    fontSize: 10,
                                    fontWeight: FontWeight.w900,
                                    color: order.isPaid ? StyleConstants.statusSuccessText : StyleConstants.statusDangerText,
                                  ),
                                  textAlign: TextAlign.center,
                                ),
                              ),
                            ),
                          ),
                          _vDivider(),
                          SizedBox(
                            width: 105,
                            child: Align(
                              alignment: Alignment.centerRight,
                              child: Text(
                                formatRp(order.totalAmount),
                                textAlign: TextAlign.right,
                                style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 13, color: StyleConstants.textHeading),
                              ),
                            ),
                          ),
                          _vDivider(),
                          SizedBox(
                            width: 65,
                            child: Center(
                              child: Text(
                                '#${order.id}',
                                style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 12.5, color: StyleConstants.primaryColor),
                              ),
                            ),
                          ),
                          _vDivider(),
                          SizedBox(
                            width: 112,
                            child: Theme(
                              data: Theme.of(ctx).copyWith(
                                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                visualDensity: VisualDensity.compact,
                              ),
                              child: Row(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  IconButton(
                                    icon: const Icon(Icons.receipt_rounded, size: 17, color: StyleConstants.primaryColor),
                                    tooltip: 'Rincian Nota',
                                    constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                                    padding: const EdgeInsets.all(5),
                                    style: IconButton.styleFrom(
                                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                      minimumSize: const Size(28, 28),
                                      padding: const EdgeInsets.all(5),
                                    ),
                                    onPressed: () => _showOrderDetailsDialog(order),
                                  ),
                                  if (!order.isPaid) ...[
                                    const SizedBox(width: 4),
                                    IconButton(
                                      icon: const Icon(Icons.payments_rounded, size: 17, color: StyleConstants.successColor),
                                      tooltip: 'Pelunasan',
                                      constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                                      padding: const EdgeInsets.all(5),
                                      style: IconButton.styleFrom(
                                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                        minimumSize: const Size(28, 28),
                                        padding: const EdgeInsets.all(5),
                                      ),
                                      onPressed: () => _showOrderPaymentDialog(order),
                                    ),
                                  ],
                                  const SizedBox(width: 4),
                                  PopupMenuButton<String>(
                                    icon: const Icon(Icons.more_vert_rounded, size: 16, color: StyleConstants.textMuted),
                                    padding: EdgeInsets.zero,
                                    constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                                    tooltip: 'Ubah Status',
                                    onSelected: (newStatus) async {
                                      await _orderRepo.updateOrderStatus(order.id!, newStatus);
                                      _loadAllData();
                                      Globals.showSuccessSnackBar('Status pengerjaan diperbarui menjadi $newStatus');
                                    },
                                    itemBuilder: (ctx) => [
                                      const PopupMenuItem(value: 'Pending', child: Text('Set: Pending')),
                                      const PopupMenuItem(value: 'Proses', child: Text('Set: Proses')),
                                      const PopupMenuItem(value: 'Selesai', child: Text('Set: Selesai')),
                                    ],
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
              },
            ),
          ),
        ],
      ),
    );
  }

  // ==========================================
  // VIEW 2B: WORKSTATION SIKLUS UNIT MESIN (CUCI & PENGERING - OPSI B)
  // ==========================================
  Widget _buildMachineCyclesWorkstation({
    required String categoryKey,
    required String title,
    required List<MachineCycleRow> rowsList,
    required Color accentColor,
    required IconData icon,
  }) {
    final query = _searchCtrl.text.trim();

    final filtered = rowsList.where((row) {
      final matchesQuery = HistorySearchHelper.matchesMachineCycle(
        order: row.order,
        machineName: row.machineName,
        itemName: row.itemName,
        tubWeight: row.tubWeight,
        generalNote: row.generalNote,
        usageStatus: row.usageStatus,
        isQueue: row.isQueue,
        rawQuery: query,
      );

      bool matchesStatus = true;
      if (_statusFilter != 'Semua') {
        final s = row.order.status.toLowerCase();
        if (_statusFilter == 'Pending') {
          matchesStatus = row.isQueue || s == 'pending';
        } else if (_statusFilter == 'Proses') {
          matchesStatus = row.isExecuted && (s == 'proses' || s == 'processing');
        } else if (_statusFilter == 'Selesai') {
          matchesStatus = s == 'completed' || s == 'selesai' || s == 'siap diambil';
        }
      }

      bool matchesPayment = true;
      if (_paymentFilter != 'Semua') {
        if (_paymentFilter == 'Lunas') matchesPayment = row.order.isPaid;
        if (_paymentFilter == 'Belum Lunas') matchesPayment = (!row.order.isPaid && row.order.paidAmount == 0);
        if (_paymentFilter == 'Cicilan') matchesPayment = (!row.order.isPaid && row.order.paidAmount > 0);
      }

      bool matchesMachine = true;
      if (_selectedMachineFilter.isNotEmpty) {
        final matchesQueueFilter = _selectedMachineFilter.contains('Antrian (Belum Dihidupkan)');
        if (row.isQueue) {
          matchesMachine = matchesQueueFilter;
        } else {
          matchesMachine = row.machineName != null && _selectedMachineFilter.contains(row.machineName);
        }
      }

      return matchesQuery && matchesStatus && matchesPayment && matchesMachine;
    }).toList();

    int countSelesai = 0;
    int countProses = 0;
    int countQueue = 0;
    int executedCount = 0;
    final Set<int> uniqueOrderIds = {};
    int totalUniqueOmzet = 0;

    for (var r in filtered) {
      if (!uniqueOrderIds.contains(r.order.id)) {
        uniqueOrderIds.add(r.order.id!);
        totalUniqueOmzet += r.order.totalAmount;
      }
      if (r.isExecuted) {
        executedCount++;
      } else {
        countQueue++;
      }

      final s = r.order.status.toLowerCase();
      if (s == 'completed' || s == 'selesai' || s == 'siap diambil') {
        countSelesai++;
      } else if (s == 'proses' || s == 'processing') {
        countProses++;
      }
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 1. 4-in-1 KPI Ribbon (Unit Cycles)
        Row(
          children: [
            Expanded(
              child: _buildFinancialKpiCard(
                title: 'TOTAL PESANAN',
                value: RevenueLockManager.instance.formatOrderCountWithOmzet(uniqueOrderIds.length, totalUniqueOmzet),
                icon: icon,
                color: accentColor,
                onTap: () => RevenueLockManager.instance.promptUnlock(context),
                tooltip: !RevenueLockManager.instance.isRevenueVisible()
                    ? 'Terkunci untuk kasir. Klik untuk membuka dengan password admin.'
                    : (RevenueLockManager.instance.isUnlocked ? 'Total pesanan terbuka. Klik jika ingin mengunci kembali.' : null),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: _buildFinancialKpiCard(
                title: categoryKey == 'cuci' ? 'TOTAL SIKLUS CUCI' : 'TOTAL SIKLUS PENGERING',
                value: '${filtered.length} Siklus ($executedCount Berjalan • $countQueue Antrian)',
                icon: Icons.repeat_rounded,
                color: StyleConstants.secondaryColor,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: _buildFinancialKpiCard(
                title: 'TOTAL MESIN DIHIDUPKAN',
                value: '$executedCount Kali Dihidupkan',
                icon: Icons.power_rounded,
                color: StyleConstants.successColor,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: _buildFinancialKpiCard(
                title: 'STATUS PENGERJAAN',
                value: '$countSelesai Selesai • $countProses Proses • $countQueue Antrian',
                icon: Icons.hourglass_top_rounded,
                color: countQueue > 0 ? StyleConstants.warningColor : StyleConstants.infoColor,
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),

        // 2. Search Bar & Filter Chips (Includes Dropdown Filter Mesin)
        Row(
          children: [
            Expanded(
              child: _buildSearchField(
                hintText: 'Cari pelanggan, nota, mesin (${categoryKey == 'cuci' ? 'Cuci 1' : 'Pengering 1'}), tabung, atau catatan...',
                accentColor: accentColor,
              ),
            ),
            const SizedBox(width: 10),

            // Dropdown Filter Mesin
            _buildMachineFilterDropdown(categoryKey, accentColor),
            const SizedBox(width: 8),

            // Status Filter Chips
            _filterChipGroup(
              label: 'Status:',
              currentVal: _statusFilter,
              options: ['Semua', 'Pending', 'Proses', 'Selesai'],
              onSelected: (val) => setState(() => _statusFilter = val),
            ),
            const SizedBox(width: 8),

            // Payment Filter Chips
            _filterChipGroup(
              label: 'Bayar:',
              currentVal: _paymentFilter,
              options: ['Semua', 'Lunas', 'Belum Lunas', 'Cicilan'],
              onSelected: (val) => setState(() => _paymentFilter = val),
            ),
          ],
        ),
        const SizedBox(height: 10),

        // 3. Data Table
        Expanded(
          child: filtered.isEmpty
              ? _buildEmptyState('Tidak ada riwayat siklus $title yang sesuai dengan filter tanggal, mesin, atau pencarian.')
              : _buildMachineCyclesTable(filtered, categoryKey, accentColor),
        ),
      ],
    );
  }

  Widget _buildMachineCyclesTable(List<MachineCycleRow> rows, String categoryKey, Color accentColor) {
    return Container(
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0xFFE2E8F0), width: 1.2),
        boxShadow: [
          BoxShadow(
            color: const Color(0xFF0F172A).withValues(alpha: 0.03),
            blurRadius: 6,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Table Header
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
            decoration: const BoxDecoration(
              color: Color(0xFFF8FAFC),
              border: Border(bottom: BorderSide(color: Color(0xFFCBD5E1), width: 1.5)),
            ),
            child: Row(
              children: [
                const SizedBox(width: 40, child: Text('NO', textAlign: TextAlign.center, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900, color: StyleConstants.textMuted))),
                _vDivider(),
                const SizedBox(width: 65, child: Text('WAKTU', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900, color: StyleConstants.textMuted))),
                _vDivider(),
                const Expanded(flex: 3, child: Text('MESIN DIGUNAKAN', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900, color: StyleConstants.textMuted))),
                _vDivider(),
                const Expanded(flex: 3, child: Text('PELANGGAN', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900, color: StyleConstants.textMuted))),
                _vDivider(),
                const Expanded(flex: 4, child: Text('RINCIAN & KERANJANG', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900, color: StyleConstants.textMuted))),
                _vDivider(),
                const SizedBox(width: 115, child: Center(child: Text('STATUS', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900, color: StyleConstants.textMuted)))),
                _vDivider(),
                const SizedBox(width: 105, child: Center(child: Text('PEMBAYARAN', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900, color: StyleConstants.textMuted)))),
                _vDivider(),
                const SizedBox(width: 105, child: Align(alignment: Alignment.centerRight, child: Text('TOTAL', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900, color: StyleConstants.textMuted)))),
                _vDivider(),
                const SizedBox(width: 65, child: Center(child: Text('NOTA', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900, color: StyleConstants.textMuted)))),
                _vDivider(),
                const SizedBox(width: 112, child: Center(child: Text('AKSI', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900, color: StyleConstants.textMuted)))),
              ],
            ),
          ),

          // Scrollable Cycles List
          Expanded(
            child: ListView.separated(
              itemCount: rows.length,
              separatorBuilder: (ctx, i) => const Divider(height: 1, thickness: 1, color: Color(0xFFE2E8F0)),
              itemBuilder: (ctx, i) {
                final row = rows[i];
                final order = row.order;
                final isDone = order.status.toLowerCase() == 'completed' || order.status.toLowerCase() == 'selesai' || order.status.toLowerCase() == 'siap diambil';
                final isProcessing = order.status.toLowerCase() == 'proses' || order.status.toLowerCase() == 'processing';
                final isEven = i % 2 == 0;

                return Material(
                  color: isEven ? Colors.white : const Color(0xFFF8FAFC),
                  child: InkWell(
                    onTap: () => _showOrderDetailsDialog(order),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                      child: Row(
                        children: [
                          // 1. NO
                          SizedBox(
                            width: 40,
                            child: Text(
                              '${i + 1}.',
                              textAlign: TextAlign.center,
                              style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 12, color: StyleConstants.textMuted),
                            ),
                          ),
                          _vDivider(),

                          // 2. WAKTU
                          SizedBox(
                            width: 65,
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Text(
                                  DateFormat('HH:mm').format(row.displayTime),
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: row.isExecuted ? StyleConstants.textHeading : StyleConstants.textMuted,
                                    fontWeight: row.isExecuted ? FontWeight.w800 : FontWeight.w600,
                                  ),
                                ),
                                if (row.isQueue)
                                  const Text(
                                    '(Antrian)',
                                    style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w700, color: StyleConstants.warningColor),
                                  ),
                              ],
                            ),
                          ),
                          _vDivider(),

                          // 3. MESIN DIGUNAKAN
                          Expanded(
                            flex: 3,
                            child: Row(
                              children: [
                                Icon(
                                  row.isExecuted
                                      ? (categoryKey == 'cuci' ? Icons.local_laundry_service_rounded : Icons.wb_sunny_rounded)
                                      : Icons.hourglass_top_rounded,
                                  size: 16,
                                  color: row.isExecuted ? accentColor : StyleConstants.warningColor,
                                ),
                                const SizedBox(width: 6),
                                Expanded(
                                  child: Row(
                                    children: [
                                      Flexible(
                                        child: Text(
                                          row.isExecuted
                                              ? row.machineName!
                                              : 'Antrian ${categoryKey == 'cuci' ? 'Cuci' : 'Pengering'}',
                                          style: TextStyle(
                                            fontWeight: FontWeight.w900,
                                            fontSize: 12.5,
                                            color: row.isExecuted ? StyleConstants.textHeading : StyleConstants.warningColor,
                                          ),
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                      ),
                                      const SizedBox(width: 6),
                                      Container(
                                        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
                                        decoration: BoxDecoration(
                                          color: row.isExecuted
                                              ? accentColor.withValues(alpha: 0.1)
                                              : StyleConstants.warningColor.withValues(alpha: 0.12),
                                          borderRadius: BorderRadius.circular(5),
                                        ),
                                        child: Text(
                                          row.isExtraCycle
                                              ? 'Tambahan'
                                              : 'Siklus ${row.cycleIndex}/${row.totalCycles}',
                                          style: TextStyle(
                                            fontSize: 9.5,
                                            fontWeight: FontWeight.w800,
                                            color: row.isExecuted ? accentColor : StyleConstants.warningColor,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                          _vDivider(),

                          // 4. PELANGGAN
                          Expanded(
                            flex: 3,
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Text(order.customerName, style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 13, color: StyleConstants.textHeading)),
                                if (order.customerPhone != null && order.customerPhone!.isNotEmpty)
                                  Text(order.customerPhone!, style: const TextStyle(fontSize: 11, color: StyleConstants.textMuted)),
                              ],
                            ),
                          ),
                          _vDivider(),

                          // 5. RINCIAN & KERANJANG
                          Expanded(
                            flex: 4,
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Text(
                                  row.itemName,
                                  style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: StyleConstants.textBody),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                if (row.tubWeight.isNotEmpty)
                                  Padding(
                                    padding: const EdgeInsets.only(top: 2),
                                    child: Row(
                                      children: [
                                        Icon(Icons.scale_rounded, size: 11.5, color: accentColor),
                                        const SizedBox(width: 4),
                                        Container(
                                          padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                                          decoration: BoxDecoration(
                                            color: accentColor.withValues(alpha: 0.08),
                                            borderRadius: BorderRadius.circular(4),
                                          ),
                                          child: Text(
                                            'Tabung ${row.cycleIndex}: ${row.tubWeight}',
                                            style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w800, color: accentColor),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                if (row.generalNote.isNotEmpty)
                                  Padding(
                                    padding: const EdgeInsets.only(top: 1.5),
                                    child: Row(
                                      children: [
                                        const Icon(Icons.notes_rounded, size: 11, color: StyleConstants.textMuted),
                                        const SizedBox(width: 4),
                                        Expanded(
                                          child: Text(
                                            row.generalNote,
                                            style: const TextStyle(fontSize: 10.5, color: StyleConstants.textMuted),
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                              ],
                            ),
                          ),
                          _vDivider(),

                          // 6. STATUS
                          SizedBox(
                            width: 115,
                            child: Center(
                              child: Builder(
                                builder: (_) {
                                  String badgeText = 'SELESAI / SUKSES';
                                  Color badgeBg = StyleConstants.statusSuccessBg;
                                  Color badgeFg = StyleConstants.statusSuccessText;

                                  if (row.isQueue) {
                                    badgeText = 'ANTRIAN';
                                    badgeBg = StyleConstants.statusWarningBg;
                                    badgeFg = StyleConstants.statusWarningText;
                                  } else if (row.usageStatus?.toLowerCase() == 'bypass clear') {
                                    badgeText = 'BYPASS CLEAR';
                                    badgeBg = const Color(0xFFEEF2FF);
                                    badgeFg = const Color(0xFF4F46E5);
                                  } else if (row.usageStatus?.toLowerCase() == 'failed') {
                                    badgeText = 'GAGAL';
                                    badgeBg = StyleConstants.statusDangerBg;
                                    badgeFg = StyleConstants.statusDangerText;
                                  } else if (isProcessing) {
                                    badgeText = 'SEDANG PROSES';
                                    badgeBg = StyleConstants.statusInfoBg;
                                    badgeFg = StyleConstants.statusInfoText;
                                  } else if (!isDone) {
                                    badgeText = 'PENDING';
                                    badgeBg = StyleConstants.statusWarningBg;
                                    badgeFg = StyleConstants.statusWarningText;
                                  }

                                  return Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3.5),
                                    decoration: BoxDecoration(
                                      color: badgeBg,
                                      borderRadius: BorderRadius.circular(12),
                                    ),
                                    child: Text(
                                      badgeText,
                                      style: TextStyle(
                                        fontSize: 10,
                                        fontWeight: FontWeight.w900,
                                        color: badgeFg,
                                        letterSpacing: 0.3,
                                      ),
                                      textAlign: TextAlign.center,
                                    ),
                                  );
                                },
                              ),
                            ),
                          ),
                          _vDivider(),

                          // 7. PEMBAYARAN
                          SizedBox(
                            width: 105,
                            child: Center(
                              child: Container(
                                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3.5),
                                decoration: BoxDecoration(
                                  color: order.isPaid
                                      ? StyleConstants.statusSuccessBg
                                      : (order.paidAmount > 0 ? StyleConstants.statusWarningBg : StyleConstants.statusDangerBg),
                                  borderRadius: BorderRadius.circular(12),
                                ),
                                child: Text(
                                  order.isPaid ? 'LUNAS' : (order.paidAmount > 0 ? 'CICILAN' : 'BELUM BAYAR'),
                                  style: TextStyle(
                                    fontSize: 10,
                                    fontWeight: FontWeight.w900,
                                    color: order.isPaid ? StyleConstants.statusSuccessText : StyleConstants.statusDangerText,
                                  ),
                                  textAlign: TextAlign.center,
                                ),
                              ),
                            ),
                          ),
                          _vDivider(),

                          // 8. TOTAL
                          SizedBox(
                            width: 105,
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.end,
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Text(
                                  formatRp(order.totalAmount),
                                  textAlign: TextAlign.right,
                                  style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 13, color: StyleConstants.textHeading),
                                ),
                                if (row.totalCycles > 1)
                                  Text(
                                    '${formatRp(row.cycleShareAmount)} / siklus',
                                    textAlign: TextAlign.right,
                                    style: const TextStyle(fontSize: 9.5, fontWeight: FontWeight.w700, color: StyleConstants.textMuted),
                                  ),
                              ],
                            ),
                          ),
                          _vDivider(),

                          // 9. NOTA
                          SizedBox(
                            width: 65,
                            child: Center(
                              child: Text(
                                '#${order.id}',
                                style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 12.5, color: StyleConstants.primaryColor),
                              ),
                            ),
                          ),
                          _vDivider(),

                          // 10. AKSI
                          SizedBox(
                            width: 112,
                            child: Theme(
                              data: Theme.of(ctx).copyWith(
                                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                visualDensity: VisualDensity.compact,
                              ),
                              child: Row(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  IconButton(
                                    icon: const Icon(Icons.receipt_rounded, size: 17, color: StyleConstants.primaryColor),
                                    tooltip: 'Rincian Nota',
                                    constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                                    padding: const EdgeInsets.all(5),
                                    style: IconButton.styleFrom(
                                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                      minimumSize: const Size(28, 28),
                                      padding: const EdgeInsets.all(5),
                                    ),
                                    onPressed: () => _showOrderDetailsDialog(order),
                                  ),
                                  if (!order.isPaid) ...[
                                    const SizedBox(width: 4),
                                    IconButton(
                                      icon: const Icon(Icons.payments_rounded, size: 17, color: StyleConstants.successColor),
                                      tooltip: 'Pelunasan',
                                      constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                                      padding: const EdgeInsets.all(5),
                                      style: IconButton.styleFrom(
                                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                        minimumSize: const Size(28, 28),
                                        padding: const EdgeInsets.all(5),
                                      ),
                                      onPressed: () => _showOrderPaymentDialog(order),
                                    ),
                                  ],
                                  const SizedBox(width: 4),
                                  PopupMenuButton<String>(
                                    icon: const Icon(Icons.more_vert_rounded, size: 16, color: StyleConstants.textMuted),
                                    padding: EdgeInsets.zero,
                                    constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                                    tooltip: 'Ubah Status',
                                    onSelected: (newStatus) async {
                                      await _orderRepo.updateOrderStatus(order.id!, newStatus);
                                      _loadAllData();
                                      Globals.showSuccessSnackBar('Status pengerjaan diperbarui menjadi $newStatus');
                                    },
                                    itemBuilder: (ctx) => [
                                      const PopupMenuItem(value: 'Pending', child: Text('Set: Pending')),
                                      const PopupMenuItem(value: 'Proses', child: Text('Set: Proses')),
                                      const PopupMenuItem(value: 'Selesai', child: Text('Set: Selesai')),
                                    ],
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
              },
            ),
          ),
        ],
      ),
    );
  }

  // ==========================================
  // VIEW 3: STOCK UPDATE & RESTOCK WORKSTATION
  // ==========================================
  Widget _buildStockHistoryWorkstation() {
    final query = _searchCtrl.text.trim();

    final filtered = _stockLogsList
        .where((log) => HistorySearchHelper.matchesStockLog(log, query))
        .toList();

    int totalAddedPcs = 0;
    final Set<String> distinctProducts = {};
    final Set<String> distinctUsers = {};

    for (var l in filtered) {
      totalAddedPcs += (l['added_amount'] as int? ?? 0);
      distinctProducts.add((l['item_name'] ?? '').toString());
      distinctUsers.add((l['user_name'] ?? '').toString());
    }

    final String selectedCashierName = _selectedUserId != null
        ? (_userNameMap[_selectedUserId] ?? 'Kasir #$_selectedUserId')
        : 'Semua Kasir & User';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 1. KPI Ribbon
        Row(
          children: [
            Expanded(
              child: _buildFinancialKpiCard(
                title: 'TOTAL RESTOCK',
                value: '${filtered.length} Transaksi',
                icon: Icons.history_toggle_off_rounded,
                color: StyleConstants.primaryColor,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: _buildFinancialKpiCard(
                title: 'TOTAL BARANG MASUK',
                value: '+$totalAddedPcs pcs',
                icon: Icons.add_shopping_cart_rounded,
                color: StyleConstants.successColor,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: _buildFinancialKpiCard(
                title: 'PRODUK DI-RESTOCK',
                value: '${distinctProducts.length} Macam Barang',
                icon: Icons.category_rounded,
                color: const Color(0xFFD97706),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: _buildFinancialKpiCard(
                title: 'OPERATOR / KASIR',
                value: selectedCashierName,
                icon: Icons.badge_rounded,
                color: const Color(0xFF7C3AED),
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),

        // 2. Search Bar & Status Pill
        Row(
          children: [
            Expanded(
              child: _buildSearchField(
                hintText: 'Cari nama barang, kasir, atau keterangan restock...',
                accentColor: const Color(0xFF7C3AED),
              ),
            ),
            const SizedBox(width: 10),

            // Cashier indicator pill
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              decoration: BoxDecoration(
                color: _selectedUserId != null ? const Color(0xFFEFF6FF) : const Color(0xFFF8FAFC),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: _selectedUserId != null ? const Color(0xFFBFDBFE) : StyleConstants.borderLight,
                ),
              ),
              child: Row(
                children: [
                  Icon(
                    Icons.person_rounded,
                    size: 15,
                    color: _selectedUserId != null ? const Color(0xFF1D4ED8) : StyleConstants.textMuted,
                  ),
                  const SizedBox(width: 6),
                  Text(
                    'Filter: $selectedCashierName',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w800,
                      color: _selectedUserId != null ? const Color(0xFF1D4ED8) : StyleConstants.textBody,
                    ),
                  ),
                  if (_selectedUserId != null) ...[
                    const SizedBox(width: 6),
                    InkWell(
                      onTap: () {
                        setState(() => _selectedUserId = null);
                        _loadAllData();
                      },
                      child: const Icon(Icons.close_rounded, size: 14, color: Color(0xFF1D4ED8)),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),

        // 3. Stock Logs Table
        Expanded(
          child: filtered.isEmpty
              ? _buildEmptyState(
                  query.isNotEmpty
                      ? 'Tidak ada riwayat restock yang sesuai dengan pencarian "$query".'
                      : (_selectedUserId != null
                          ? 'Tidak ada riwayat restock oleh ${_userNameMap[_selectedUserId]} pada tanggal ini.'
                          : 'Belum ada riwayat update / restock stok pada tanggal ini.'),
                )
              : _buildStockLogsTable(filtered),
        ),
      ],
    );
  }

  Widget _buildStockLogsTable(List<Map<String, dynamic>> logs) {
    return Container(
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0xFFE2E8F0), width: 1.2),
        boxShadow: [
          BoxShadow(
            color: const Color(0xFF0F172A).withValues(alpha: 0.03),
            blurRadius: 6,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Table Header
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
            decoration: const BoxDecoration(
              color: Color(0xFFF8FAFC),
              border: Border(bottom: BorderSide(color: Color(0xFFCBD5E1), width: 1.5)),
            ),
            child: Row(
              children: [
                const SizedBox(width: 40, child: Text('NO', textAlign: TextAlign.center, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900, color: StyleConstants.textMuted))),
                _vDivider(),
                const SizedBox(width: 75, child: Text('WAKTU', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900, color: StyleConstants.textMuted))),
                _vDivider(),
                const Expanded(flex: 3, child: Text('NAMA BARANG / PRODUK', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900, color: StyleConstants.textMuted))),
                _vDivider(),
                const Expanded(flex: 2, child: Text('JUMLAH RESTOCK', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900, color: StyleConstants.textMuted))),
                _vDivider(),
                const Expanded(flex: 2, child: Text('PERUBAHAN STOK', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900, color: StyleConstants.textMuted))),
                _vDivider(),
                const Expanded(flex: 2, child: Text('KASIR / OPERATOR', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900, color: StyleConstants.textMuted))),
                _vDivider(),
                const Expanded(flex: 2, child: Text('KETERANGAN', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900, color: StyleConstants.textMuted))),
              ],
            ),
          ),

          // Table Rows
          Expanded(
            child: ListView.separated(
              itemCount: logs.length,
              separatorBuilder: (c, i) => const Divider(height: 1, thickness: 1, color: Color(0xFFF1F5F9)),
              itemBuilder: (context, index) {
                final log = logs[index];
                final prevStock = log['previous_stock'] as int? ?? 0;
                final addedAmount = log['added_amount'] as int? ?? 0;
                final newStock = log['new_stock'] as int? ?? (prevStock + addedAmount);
                final userName = log['user_name']?.toString() ?? 'Kasir / Staff';
                final notes = log['notes']?.toString() ?? 'Restock Manual';
                final createdAtStr = log['created_at']?.toString() ?? '';
                DateTime? dt;
                try {
                  dt = DateTime.parse(createdAtStr).toLocal();
                } catch (_) {}
                final timeStr = dt != null ? DateFormat('HH:mm:ss').format(dt) : '-';

                return Container(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                  color: index % 2 == 1 ? const Color(0xFFF8FAFC).withValues(alpha: 0.5) : Colors.white,
                  child: Row(
                    children: [
                      SizedBox(
                        width: 40,
                        child: Text(
                          '${index + 1}.',
                          textAlign: TextAlign.center,
                          style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 12, color: StyleConstants.textHeading),
                        ),
                      ),
                      _vDivider(),
                      SizedBox(
                        width: 75,
                        child: Text(
                          timeStr,
                          style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: StyleConstants.textMuted),
                        ),
                      ),
                      _vDivider(),
                      // Product Name
                      Expanded(
                        flex: 3,
                        child: Row(
                          children: [
                            Container(
                              padding: const EdgeInsets.all(6),
                              decoration: BoxDecoration(
                                color: const Color(0xFFEFF6FF),
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: const Icon(Icons.inventory_2_rounded, size: 14, color: StyleConstants.primaryColor),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                log['item_name']?.toString() ?? '-',
                                style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 13, color: StyleConstants.textHeading),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ],
                        ),
                      ),
                      _vDivider(),
                      // Added Amount
                      Expanded(
                        flex: 2,
                        child: Row(
                          children: [
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3.5),
                              decoration: BoxDecoration(
                                color: const Color(0xFFDCFCE7),
                                borderRadius: BorderRadius.circular(8),
                                border: Border.all(color: const Color(0xFF86EFAC)),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const Icon(Icons.add_rounded, size: 13, color: Color(0xFF15803D)),
                                  Text(
                                    '$addedAmount pcs',
                                    style: const TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w900,
                                      color: Color(0xFF15803D),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                      _vDivider(),
                      // Previous -> New Stock
                      Expanded(
                        flex: 2,
                        child: Row(
                          children: [
                            Text('$prevStock pcs', style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 12, color: StyleConstants.textMuted)),
                            const SizedBox(width: 4),
                            const Icon(Icons.arrow_forward_rounded, size: 12, color: Color(0xFF94A3B8)),
                            const SizedBox(width: 4),
                            Text(
                              '$newStock pcs',
                              style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 12.5, color: Color(0xFF0F172A)),
                            ),
                          ],
                        ),
                      ),
                      _vDivider(),
                      // User / Cashier
                      Expanded(
                        flex: 2,
                        child: Row(
                          children: [
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3.5),
                              decoration: BoxDecoration(
                                color: const Color(0xFFF1F5F9),
                                borderRadius: BorderRadius.circular(6),
                                border: Border.all(color: const Color(0xFFCBD5E1)),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const Icon(Icons.person_rounded, size: 12, color: Color(0xFF475569)),
                                  const SizedBox(width: 4),
                                  Flexible(
                                    child: Text(
                                      userName,
                                      style: const TextStyle(
                                        fontSize: 11.5,
                                        fontWeight: FontWeight.w800,
                                        color: Color(0xFF1E293B),
                                      ),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                      _vDivider(),
                      // Notes
                      Expanded(
                        flex: 2,
                        child: Text(
                          notes,
                          style: const TextStyle(fontSize: 11.5, color: Color(0xFF64748B), fontWeight: FontWeight.w600),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),

          // Table Footer
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 9),
            decoration: const BoxDecoration(
              color: Color(0xFFF8FAFC),
              border: Border(top: BorderSide(color: Color(0xFFCBD5E1), width: 1.5)),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  'Total ${logs.length} Baris Riwayat Restock',
                  style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: StyleConstants.textMuted),
                ),
                Text(
                  'Total Penambahan: +${logs.fold<int>(0, (s, l) => s + (l['added_amount'] as int? ?? 0))} pcs',
                  style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w900, color: Color(0xFF15803D)),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // ==========================================
  // EMPTY STATE HELPER
  // ==========================================
  Widget _buildEmptyState(String message) {
    return Center(
      child: Container(
        padding: const EdgeInsets.all(32),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: StyleConstants.borderLight),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              padding: const EdgeInsets.all(16),
              decoration: const BoxDecoration(
                color: Color(0xFFF1F5F9),
                shape: BoxShape.circle,
              ),
              child: const Icon(Icons.inbox_rounded, size: 36, color: StyleConstants.textMuted),
            ),
            const SizedBox(height: 14),
            Text(
              message,
              style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 13.5, color: StyleConstants.textMuted),
              textAlign: TextAlign.center,
            ),
          ],
        ),
      ),
    );
  }
}

// ----------------------------------------------------
// HELPER DATA CLASS FOR REVENUE ACCUMULATION
// ----------------------------------------------------
class _CategoryData {
  int totalPendapatan = 0;
  int totalDiterima = 0;
  int totalPiutang = 0;
  int totalCash = 0;
  int totalQRIS = 0;
  int countLunas = 0;
  int countCicilan = 0;
  int countBelum = 0;
}

// ----------------------------------------------------
// WORKSTATION UNIT ROW MODEL (1 ROW PER MACHINE CYCLE)
// ----------------------------------------------------
class MachineCycleRow {
  final Order order;
  final int cycleIndex; // 1-based (misal: 1, 2)
  final int totalCycles; // total kuota siklus untuk order ini (misal: 2)
  final bool isExtraCycle; // true jika siklus tambahan / re-wash

  // Data Aktivasi Mesin (null jika masih antrian / belum dinyalakan)
  final int? usageHistoryId;
  final int? machineId;
  final String? machineName; // misal: "Cuci 1", "Pengering 2", atau null
  final DateTime? startedAt; // Waktu mesin dinyalakan
  final String? usageStatus; // 'Success', 'Bypass Clear', 'Failed', dll

  // Info Keranjang & Tabung Per Siklus (dari TubNoteHelper)
  final String tubWeight; // misal: "8 kg"
  final String generalNote; // instruksi umum pelanggan
  final String itemName; // misal: "Cuci Reguler"

  // Nilai Finansial
  final int cycleShareAmount; // Pembagian nilai per siklus
  final int orderTotalAmount; // Total nota keseluruhan

  MachineCycleRow({
    required this.order,
    required this.cycleIndex,
    required this.totalCycles,
    this.isExtraCycle = false,
    this.usageHistoryId,
    this.machineId,
    this.machineName,
    this.startedAt,
    this.usageStatus,
    this.tubWeight = '',
    this.generalNote = '',
    required this.itemName,
    required this.cycleShareAmount,
    required this.orderTotalAmount,
  });

  bool get isExecuted => machineName != null && machineName!.isNotEmpty;
  bool get isQueue => !isExecuted;
  DateTime get displayTime => startedAt ?? order.orderDate;
}
