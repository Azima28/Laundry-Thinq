import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'dart:async';
import '../../services/machine_status_service.dart';
import '../../transactions/order_repository.dart';
import '../../transactions/user_repository.dart';
import '../../utils/globals.dart';
import '../../database/models/order_model.dart';
import '../../database/models/database_helper.dart';
import '../../database/models/db_encryption_helper.dart';
import '../../database/models/machine_model.dart';
import '../../services/notification_service.dart';
import '../../utils/style_constants.dart';
import '../../utils/tub_note_helper.dart';
import '../../services/printer_service.dart';
import 'machine_label_dialog.dart';

class CuciScreen extends StatelessWidget {
  final int items;
  final String title;

  const CuciScreen({Key? key, this.items = 5, this.title = 'Status Mesin Cuci'})
    : super(key: key);

  @override
  Widget build(BuildContext context) {
    final canPop = Navigator.canPop(context);
    return Scaffold(
      backgroundColor: StyleConstants.backgroundColor,
      appBar: canPop
          ? AppBar(
              title: Text(title, style: const TextStyle(fontWeight: FontWeight.bold)),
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
            )
          : null,
      body: CuciContent(items: items, title: title),
    );
  }
}

class CuciContent extends StatefulWidget {
  final int items;
  final String title;

  const CuciContent({
    Key? key,
    this.items = 5,
    this.title = 'Status Mesin Cuci',
  }) : super(key: key);

  @override
  State<CuciContent> createState() => _CuciContentState();
}

class _CuciContentState extends State<CuciContent> {
  final OrderRepository _orderRepo = OrderRepository();
  final UserRepository _userRepo = UserRepository();
  final DatabaseHelper _db = DatabaseHelper.instance;
  List<Map<String, dynamic>> _activeOrders = [];
  List<MachineModel> _machines = [];
  bool _isLoading = true;

  // Selected order for assignment
  Map<String, dynamic>? _selectedOrderItem;

  // Guard against overlapping async checks for expired bookings
  bool _isCheckingExpiredBookings = false;
  // Guard against stacked dialogs when cashier spam-clicks machine cards
  bool _isOpeningDialog = false;
  // Monotonic sequence token to discard stale out-of-order _loadActiveOrders results
  int _loadOrdersGeneration = 0;

  static const Set<String> _nonRunningRunStates = {
    '',
    '-',
    'idle',
    'completed',
    'end',
    'finish',
    'finished',
    'ready',
    'standby',
    'initial',
    'unknown',
    'error',
    'offline',
    'offline (terputus)',
    'relay on',
    'power off',
    'power_off',
    'stop',
    'diagnosis',
    'fault',
  };

  bool _isRunStateActive(
    String stateUpper,
    String runState, {
    bool isPause = false,
    bool isCompleted = false,
  }) {
    if (isPause || isCompleted) return false;
    final st = stateUpper.trim().toUpperCase();
    final rs = runState.trim().toLowerCase();
    if (rs.contains('booking') || st.contains('BOOKING')) return false;
    if (rs.contains('error') || rs.contains('fault') || st == 'ERROR' || st == 'OFFLINE') return false;
    if (_nonRunningRunStates.contains(rs)) {
      return st == 'RUNNING' || st == 'RUN';
    }
    return st == 'RUNNING' || st == 'RUN' || rs.isNotEmpty;
  }

  dynamic _findMachineStateEntry(MachineStatusService service, String machineName) {
    final states = service.states;
    final underscore = machineName.replaceAll(' ', '_');
    dynamic entry = states[machineName] ??
        states[underscore] ??
        states['sensor.$machineName'] ??
        states['sensor.$underscore'];
    if (entry != null) return entry;
    final targetCanon = MachineStatusService.canonicalKey(machineName);
    for (final k in states.keys) {
      if (MachineStatusService.canonicalKey(k) == targetCanon) {
        return states[k];
      }
    }
    return null;
  }

  final Color primaryColor = const Color(0xFF4E80EE);
  final Color secondaryColor = const Color(0xFF7CA0F3);
  final Color backgroundColor = const Color(0xFFF8FAFC);

  @override
  void initState() {
    super.initState();
    _loadActiveOrders();
    _loadMachines();
    MachineStatusService.instance.updates.addListener(_onServiceUpdate);
  }

  @override
  void dispose() {
    MachineStatusService.instance.updates.removeListener(_onServiceUpdate);
    super.dispose();
  }

  void _onServiceUpdate() {
    if (!mounted) return;
    _checkExpiredBookings();
    setState(() {});
  }

  Future<void> _checkExpiredBookings() async {
    if (_isCheckingExpiredBookings) return;
    final service = MachineStatusService.instance;
    final activeBookings = service.activeBookings;
    if (activeBookings.isEmpty) return;

    _isCheckingExpiredBookings = true;
    try {
      final entries = Map<String, Map<String, dynamic>>.from(activeBookings);
      final Set<String> myMachineCanons = _machines
          .map((m) => MachineStatusService.canonicalKey(m.name))
          .where((k) => k.isNotEmpty)
          .toSet();

      for (final e in entries.entries) {
        final canonKey = e.key;
        if (myMachineCanons.isNotEmpty && !myMachineCanons.contains(canonKey)) {
          continue;
        }
        final booking = e.value;
        final machineName = (booking['machineName'] ?? canonKey).toString();
        final custName = (booking['customerName'] ?? '').toString();
        final int? bookingOrderId = (booking['orderId'] as num?)?.toInt();
        final int bookingMachineId = (booking['machineId'] as num?)?.toInt() ?? 0;

        final mEntry = _findMachineStateEntry(service, machineName);
        if (mEntry is Map) {
          final currentCust = (mEntry['customer_name'] ?? '').toString().trim();
          final runState = (mEntry['run_state'] ?? 'Idle').toString();
          final runLower = runState.trim().toLowerCase();
          final stateUpper = (mEntry['state'] ?? 'Ready').toString().toUpperCase();
          final isCompleted = mEntry['is_completed'] == true ||
              runLower == 'completed' ||
              runLower == 'end' ||
              runLower == 'finish' ||
              runLower == 'finished';
          final releaseReason = (mEntry['last_release_reason'] ?? '').toString().toLowerCase();
          final isPriority = service.isBookingPriorityActive(machineName);

          final bool isRunning = _isRunStateActive(
            stateUpper,
            runState,
            isCompleted: isCompleted,
          );

          if (isRunning) {
            service.clearActiveBooking(machineName);
            service.clearBookingPriority(machineName);
          } else if (isCompleted ||
              releaseReason == 'completed' ||
              releaseReason == 'stopped' ||
              releaseReason == 'replaced' ||
              (bookingOrderId != null &&
                  bookingOrderId > 0 &&
                  await _db.isOrderWaCompletionSent(bookingOrderId))) {
            // Machine completed/stopped/replaced (possibly while user was on another tab).
            // Clear booking tracking cleanly WITHOUT rolling back a completed wash!
            service.clearActiveBooking(machineName);
            service.clearBookingPriority(machineName);
          } else if (releaseReason == 'booking_expired') {
            // Backend explicitly expired booking AND already reverted the single usage row in SQLite.
            // Do NOT call cancelLatestUsageForMachine again (prevents double-cancelling a previous wash
            // of a 2x Cuci order on the same machine!). Simply refresh queue and notify kasir.
            service.clearActiveBooking(machineName);
            service.clearBookingPriority(machineName);
            await _loadActiveOrders(showLoading: false);
            Globals.showWarningSnackBar(
              'Booking mesin $machineName untuk $custName telah kedaluwarsa. Pesanan dikembalikan ke antrean.',
            );
          } else if (releaseReason.isEmpty &&
              !isPriority &&
              mEntry['is_starting'] != true &&
              _cleanCustomerName(currentCust).isEmpty) {
            final bool isOfflineOrError = stateUpper == 'OFFLINE' ||
                stateUpper == 'ERROR' ||
                mEntry['is_offline'] == true;
            final bool isCompletedEntry = mEntry['is_completed'] == true ||
                (mEntry['run_state'] ?? '').toString().trim().toLowerCase() == 'completed';
            final bool waAlreadySent = mEntry['wa_sent'] == true;
            final int createdAtMs = (booking['createdAt'] as num?)?.toInt() ?? 0;
            final int bookingAgeMs = createdAtMs > 0
                ? (DateTime.now().millisecondsSinceEpoch - createdAtMs)
                : 0;
            if (isCompletedEntry || waAlreadySent) {
              service.clearActiveBooking(machineName);
              service.clearBookingPriority(machineName);
            } else if (!isOfflineOrError && bookingAgeMs >= 60 * 1000) {
              service.clearActiveBooking(machineName);
              if (bookingAgeMs < 10 * 60 * 1000) {
                final machine = _machines.firstWhere(
                  (m) => MachineStatusService.canonicalKey(m.name) == canonKey,
                  orElse: () => MachineModel(
                    id: bookingMachineId > 0 ? bookingMachineId : null,
                    name: machineName,
                    url: '',
                    key: '',
                    createdAt: DateTime.now(),
                  ),
                );
                await _db.cancelLatestUsageForMachine(
                  machineId: machine.id ?? bookingMachineId,
                  customerName: custName,
                  orderId: bookingOrderId,
                );
                await _loadActiveOrders(showLoading: false);
                Globals.showWarningSnackBar(
                  'Booking mesin $machineName untuk $custName telah kedaluwarsa. Pesanan dikembalikan ke antrean.',
                );
              }
            }
          }
        }
      }
    } finally {
      _isCheckingExpiredBookings = false;
    }
  }

  Future<void> _loadMachines() async {
    try {
      final items = await _db.getAllMachines(type: 'cuci');
      final ordered = await _applySavedOrder(items);
      if (mounted) {
        setState(() => _machines = ordered);
        _checkExpiredBookings();
      }
    } catch (e) {
      if (mounted) setState(() => _machines = []);
    }
  }

  Future<List<MachineModel>> _applySavedOrder(List<MachineModel> items) async {
    try {
      // Single source of truth: if SQLite sort_order is explicitly configured, always use it.
      if (items.any((m) => m.sortOrder > 0)) return items;
      final prefs = await SharedPreferences.getInstance();
      final order = prefs.getStringList('machines_order_cuci') ?? [];
      if (order.isEmpty) return items;
      final Map<String, MachineModel> map = {for (var m in items) m.name: m};
      final List<MachineModel> ordered = [];
      for (var name in order) {
        if (map.containsKey(name)) ordered.add(map[name]!);
      }
      for (var m in items) {
        if (!ordered.any((om) => om.name == m.name)) ordered.add(m);
      }
      return ordered;
    } catch (_) {
      return items;
    }
  }

  Future<void> _loadActiveOrders({bool showLoading = true}) async {
    if (!mounted) return;
    final int loadGen = ++_loadOrdersGeneration;
    if (showLoading) {
      setState(() => _isLoading = true);
    }
    try {
      // Machine queue is physical and shop-wide (global) across all cashiers
      final orders = await _orderRepo.getAllOrders();

      final List<Order> washingOrders = orders.where((order) {
        final items = order.items;
        final st = order.status.toLowerCase();
        return items.any(DatabaseHelper.isWashOrderItem) &&
            st != 'completed' &&
            st != 'bypass clear' &&
            st != 'cancelled';
      }).toList();

      washingOrders.sort((a, b) {
        DateTime da = _parseOrderDate(a.orderDate);
        DateTime db = _parseOrderDate(b.orderDate);
        return da.compareTo(db);
      });

      final List<Map<String, dynamic>> expanded = [];
      final db = await _db.database;

      for (final order in washingOrders) {
        final washingItems = order.items.where(DatabaseHelper.isWashOrderItem).toList();

        if (washingItems.isEmpty) {
          expanded.add({
            'order': order,
            'key': 'order_${order.id}_0',
            'cycle_index': 0,
            'total_cycles': 1,
            'tub_note': '',
          });
        } else {
          final totalQty = washingItems.fold<int>(
            0,
            (s, it) => s + it.quantity,
          );
          final freshSendedCutoff = DateTime.now()
              .subtract(const Duration(minutes: 3))
              .toIso8601String();
          final usageResult = await db.rawQuery(
            '''
            SELECT COUNT(*) as cnt
            FROM machine_usage_history muh
            LEFT JOIN machines m ON muh.machine_id = m.id
            WHERE muh.order_id = ?
              AND (
                muh.status IN ('Success', 'Bypass Clear')
                OR (muh.status = 'Sended' AND muh.started_at >= ?)
              )
              AND (
                LOWER(COALESCE(m.machine_type, '')) = 'cuci'
                OR LOWER(COALESCE(m.key, '')) = 'cuci'
                OR (
                  (m.id IS NULL OR (COALESCE(m.machine_type, '') = '' AND COALESCE(m.key, '') = ''))
                  AND (
                    LOWER(muh.machine_name) LIKE '%bypass clear (cuci)%'
                    OR (
                      (LOWER(muh.machine_name) LIKE '%cuci%' OR LOWER(muh.machine_name) LIKE '%wash%')
                      AND LOWER(muh.machine_name) NOT LIKE '%pengering%'
                      AND LOWER(muh.machine_name) NOT LIKE '%dry%'
                    )
                  )
                )
              )
            ''',
            [order.id, freshSendedCutoff],
          );
          final usedQty = usageResult.isNotEmpty
              ? (usageResult[0]['cnt'] as int)
              : 0;
          final remainingQty = (totalQty - usedQty).clamp(0, 999999);

          // Extract per-tub notes using TubNoteHelper
          final allWashNotes = TubNoteHelper.getOrderTubNotes(order, machineType: 'cuci');

          for (int i = 0; i < remainingQty; i++) {
            final currentCycleIdx = usedQty + i;
            final tubNote = currentCycleIdx < allWashNotes.length ? allWashNotes[currentCycleIdx] : '';
            expanded.add({
              'order': order,
              'key': 'order_${order.id}_$currentCycleIdx',
              'cycle_index': currentCycleIdx,
              'total_cycles': totalQty,
              'tub_note': tubNote,
            });
          }
        }
      }

      if (mounted && loadGen == _loadOrdersGeneration) {
        setState(() {
          _activeOrders = expanded;
          // Clear selected order if it is no longer active
          if (_selectedOrderItem != null &&
              !expanded.any(
                (item) => item['key'] == _selectedOrderItem!['key'],
              )) {
            _selectedOrderItem = null;
          }
        });
      }
    } catch (e) {
      if (mounted && loadGen == _loadOrdersGeneration) {
        setState(() => _activeOrders = []);
      }
    } finally {
      if (mounted && loadGen == _loadOrdersGeneration && _isLoading) {
        setState(() => _isLoading = false);
      }
    }
  }

  /// Modal Dialog: Clear Antrean (Bypass Clear) dengan proteksi Password Admin & Multi-Select
  Future<void> _showClearQueueDialog() async {
    if (_activeOrders.isEmpty) return;

    final Set<String> selectedKeys = _activeOrders.map((e) => e['key'] as String).toSet();
    final passwordCtrl = TextEditingController();
    bool isObscure = true;
    String? errorMessage;
    bool isProcessing = false;

    await showDialog(
      context: context,
      barrierDismissible: false,
      builder: (dialogCtx) {
        return StatefulBuilder(
          builder: (context, setModalState) {
            final int totalItems = _activeOrders.length;
            final int selectedCount = selectedKeys.length;
            final bool isAllSelected = selectedCount == totalItems && totalItems > 0;

            return AlertDialog(
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
              backgroundColor: Colors.white,
              surfaceTintColor: Colors.transparent,
              titlePadding: const EdgeInsets.fromLTRB(24, 24, 24, 12),
              contentPadding: const EdgeInsets.symmetric(horizontal: 24),
              actionsPadding: const EdgeInsets.fromLTRB(24, 16, 24, 24),
              title: Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: const Color(0xFFFEE2E2),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: const Icon(Icons.cleaning_services_rounded, color: Color(0xFFDC2626), size: 24),
                  ),
                  const SizedBox(width: 14),
                  const Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Clear Antrean Cuci (Bypass Clear)',
                          style: TextStyle(fontWeight: FontWeight.w800, fontSize: 16.5, color: Color(0xFF0F172A)),
                        ),
                        SizedBox(height: 2),
                        Text(
                          'Pilih antrean yang ingin dibersihkan & masukkan password admin',
                          style: TextStyle(fontSize: 11.5, color: Color(0xFF64748B), fontWeight: FontWeight.w600),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    onPressed: isProcessing ? null : () => Navigator.pop(dialogCtx),
                    icon: const Icon(Icons.close_rounded, color: Color(0xFF64748B), size: 20),
                    tooltip: 'Tutup',
                  ),
                ],
              ),
              content: SizedBox(
                width: 540,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const Divider(height: 1, color: Color(0xFFE2E8F0)),
                    const SizedBox(height: 14),

                    // Toolbar: Counter & Select All / Unselect All
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                          decoration: BoxDecoration(
                            color: selectedCount > 0 ? const Color(0xFFEFF6FF) : const Color(0xFFF1F5F9),
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(color: selectedCount > 0 ? const Color(0xFFBFDBFE) : const Color(0xFFCBD5E1)),
                          ),
                          child: Text(
                            'Terpilih: $selectedCount dari $totalItems antrean',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.bold,
                              color: selectedCount > 0 ? const Color(0xFF1D4ED8) : const Color(0xFF64748B),
                            ),
                          ),
                        ),
                        TextButton.icon(
                          onPressed: isProcessing
                              ? null
                              : () {
                                  setModalState(() {
                                    if (isAllSelected) {
                                      selectedKeys.clear();
                                    } else {
                                      selectedKeys.addAll(_activeOrders.map((e) => e['key'] as String));
                                    }
                                  });
                                },
                          icon: Icon(
                            isAllSelected ? Icons.deselect_rounded : Icons.select_all_rounded,
                            size: 16,
                            color: const Color(0xFF4E80EE),
                          ),
                          label: Text(
                            isAllSelected ? 'Batal Pilih Semua' : 'Pilih Semua',
                            style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Color(0xFF4E80EE)),
                          ),
                          style: TextButton.styleFrom(
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                            minimumSize: Size.zero,
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),

                    // List of Queue Items with Checkboxes
                    Container(
                      constraints: const BoxConstraints(maxHeight: 220),
                      decoration: BoxDecoration(
                        color: const Color(0xFFF8FAFC),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: const Color(0xFFE2E8F0)),
                      ),
                      child: ListView.separated(
                        shrinkWrap: true,
                        padding: const EdgeInsets.all(8),
                        itemCount: _activeOrders.length,
                        separatorBuilder: (_, __) => const SizedBox(height: 6),
                        itemBuilder: (ctx, idx) {
                          final item = _activeOrders[idx];
                          final key = item['key'] as String;
                          final order = item['order'] as Order;
                          final cycleIdx = (item['cycle_index'] as int? ?? 0) + 1;
                          final totalCycles = item['total_cycles'] as int? ?? 1;
                          final isChecked = selectedKeys.contains(key);
                          final tubNote = item['tub_note'] as String? ?? '';

                          return InkWell(
                            onTap: isProcessing
                                ? null
                                : () {
                                    setModalState(() {
                                      if (isChecked) {
                                        selectedKeys.remove(key);
                                      } else {
                                        selectedKeys.add(key);
                                      }
                                    });
                                  },
                            borderRadius: BorderRadius.circular(10),
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                              decoration: BoxDecoration(
                                color: isChecked ? Colors.white : Colors.transparent,
                                borderRadius: BorderRadius.circular(10),
                                border: Border.all(
                                  color: isChecked ? const Color(0xFF93C5FD) : const Color(0xFFE2E8F0),
                                  width: isChecked ? 1.5 : 1,
                                ),
                              ),
                              child: Row(
                                children: [
                                  Checkbox(
                                    value: isChecked,
                                    onChanged: isProcessing
                                        ? null
                                        : (val) {
                                            setModalState(() {
                                              if (val == true) {
                                                selectedKeys.add(key);
                                              } else {
                                                selectedKeys.remove(key);
                                              }
                                            });
                                          },
                                    activeColor: const Color(0xFFDC2626),
                                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
                                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Row(
                                          children: [
                                            Text(
                                              order.customerName,
                                              style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: Color(0xFF0F172A)),
                                            ),
                                            const SizedBox(width: 8),
                                            Container(
                                              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                              decoration: BoxDecoration(
                                                color: const Color(0xFFEFF6FF),
                                                borderRadius: BorderRadius.circular(4),
                                              ),
                                              child: Text(
                                                'Nota #${order.id}',
                                                style: const TextStyle(fontSize: 10.5, fontWeight: FontWeight.bold, color: Color(0xFF2563EB)),
                                              ),
                                            ),
                                            if (totalCycles > 1) ...[
                                              const SizedBox(width: 4),
                                              Text(
                                                '• Siklus $cycleIdx/$totalCycles',
                                                style: const TextStyle(fontSize: 11, color: Color(0xFF64748B), fontWeight: FontWeight.w600),
                                              ),
                                            ],
                                          ],
                                        ),
                                        if (tubNote.isNotEmpty) ...[
                                          const SizedBox(height: 2),
                                          Text(
                                            'Catatan: $tubNote',
                                            style: const TextStyle(fontSize: 11, color: Color(0xFFD97706), fontStyle: FontStyle.italic),
                                          ),
                                        ],
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                    const SizedBox(height: 16),

                    // Admin Password Input
                    TextField(
                      controller: passwordCtrl,
                      obscureText: isObscure,
                      enabled: !isProcessing,
                      decoration: InputDecoration(
                        labelText: 'Password Admin untuk Konfirmasi',
                        hintText: 'Masukkan password admin...',
                        prefixIcon: const Icon(Icons.lock_outline_rounded, color: Color(0xFF64748B), size: 20),
                        suffixIcon: IconButton(
                          icon: Icon(
                            isObscure ? Icons.visibility_off_outlined : Icons.visibility_outlined,
                            color: const Color(0xFF64748B),
                            size: 20,
                          ),
                          onPressed: () => setModalState(() => isObscure = !isObscure),
                        ),
                        errorText: errorMessage,
                        filled: true,
                        fillColor: const Color(0xFFF8FAFC),
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: const BorderSide(color: Color(0xFFCBD5E1))),
                        enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: const BorderSide(color: Color(0xFFCBD5E1))),
                        focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: const BorderSide(color: Color(0xFFDC2626), width: 2)),
                        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                      ),
                    ),
                    const SizedBox(height: 8),
                    const Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(Icons.info_outline_rounded, size: 14, color: Color(0xFF64748B)),
                        SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            'Status antrean terpilih akan diubah menjadi Bypass Clear. Riwayat pesanan & data keuangan tetap aman.',
                            style: TextStyle(fontSize: 11, color: Color(0xFF64748B), height: 1.3),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              actions: [
                OutlinedButton(
                  onPressed: isProcessing ? null : () => Navigator.pop(dialogCtx),
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                  ),
                  child: const Text('Batal', style: TextStyle(color: Color(0xFF64748B), fontWeight: FontWeight.bold)),
                ),
                ElevatedButton.icon(
                  onPressed: isProcessing
                      ? null
                      : () async {
                          if (selectedKeys.isEmpty) {
                            setModalState(() {
                              errorMessage = 'Pilih minimal 1 antrean untuk dibersihkan';
                            });
                            return;
                          }

                          final pwd = passwordCtrl.text.trim();
                          if (pwd.isEmpty) {
                            setModalState(() {
                              errorMessage = 'Password admin tidak boleh kosong';
                            });
                            return;
                          }

                          setModalState(() {
                            isProcessing = true;
                            errorMessage = null;
                          });

                          final isVerified = await _userRepo.verifyAdminPassword(pwd);
                          if (!isVerified) {
                            setModalState(() {
                              isProcessing = false;
                              errorMessage = 'Password admin salah!';
                            });
                            return;
                          }

                          // Process Bypass Clear atomically inside a single SQLite transaction
                          try {
                            final db = await _db.database;
                            final now = DateTime.now().toIso8601String();
                            final selectedItems = _activeOrders.where((it) => selectedKeys.contains(it['key'])).toList();
                            final Set<int> affectedOrderIds = {};

                            await db.transaction((txn) async {
                              for (final item in selectedItems) {
                                final order = item['order'] as Order;
                                if (order.id != null) {
                                  affectedOrderIds.add(order.id!);
                                }

                                await txn.insert('machine_usage_history', {
                                  'order_id': order.id ?? 0,
                                  'machine_id': 0,
                                  'machine_name': 'Bypass Clear (Cuci)',
                                  'customer_name': order.customerName,
                                  'status': 'Bypass Clear',
                                  'error_message': 'Antrean dibersihkan secara manual oleh Admin (Bypass Clear)',
                                  'started_at': now,
                                  'created_at': now,
                                });
                              }

                              // Check all affected orders if all cycles are completed/bypassed
                              for (final orderId in affectedOrderIds) {
                                final orderRes = await txn.query('orders', where: 'id = ?', whereArgs: [orderId]);
                                if (orderRes.isNotEmpty) {
                                  final currentStatus = (orderRes.first['status'] as String? ?? '').toLowerCase();
                                  if (currentStatus != 'completed') {
                                    final q = await _db.computeOrderQuotaInTxn(txn, orderId);
                                    final totalCycles = q['washTotal']! + q['dryTotal']!;
                                    final totalResolved = q['washUsed']! + q['dryUsed']!;

                                    if (totalCycles > 0 && totalResolved >= totalCycles) {
                                      final successRes = await txn.rawQuery(
                                        "SELECT COUNT(*) as cnt FROM machine_usage_history WHERE order_id = ? AND status = 'Success'",
                                        [orderId],
                                      );
                                      final successCount = successRes.isNotEmpty
                                          ? ((successRes[0]['cnt'] as num?)?.toInt() ?? 0)
                                          : 0;
                                      final newStatus = successCount == 0 ? 'Bypass Clear' : 'Completed';

                                      await txn.update(
                                        'orders',
                                        {'status': newStatus},
                                        where: 'id = ?',
                                        whereArgs: [orderId],
                                      );
                                    }
                                  }
                                }
                              }
                            });

                            if (dialogCtx.mounted) {
                              Navigator.pop(dialogCtx);
                            }

                            await _loadActiveOrders();

                            if (mounted) {
                              Globals.showSuccessSnackBar('${selectedItems.length} antrean berhasil di-bypass clear!');
                            }
                          } catch (e) {
                            setModalState(() {
                              isProcessing = false;
                              errorMessage = 'Gagal memproses: $e';
                            });
                          }
                        },
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFFDC2626),
                    padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                    elevation: 0,
                  ),
                  icon: isProcessing
                      ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                      : const Icon(Icons.cleaning_services_rounded, color: Colors.white, size: 18),
                  label: Text(
                    isProcessing ? 'Memproses...' : 'Clear (${selectedKeys.length}) Antrean',
                    style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold),
                  ),
                ),
              ],
            );
          },
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 1. Left Panel: Active Orders List (Master: 340px width)
        Container(
          width: 340,
          decoration: const BoxDecoration(
            color: Colors.white,
            border: Border(right: BorderSide(color: Color(0xFFE2E8F0))),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.all(20),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Expanded(
                      child: Text(
                        'Antrian Cuci (${_activeOrders.length})',
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: 16,
                          color: Color(0xFF0F172A),
                        ),
                      ),
                    ),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (_activeOrders.isNotEmpty)
                          Tooltip(
                            message: 'Clear Antrean (Butuh Password Admin)',
                            child: InkWell(
                              onTap: _showClearQueueDialog,
                              borderRadius: BorderRadius.circular(8),
                              child: Container(
                                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
                                decoration: BoxDecoration(
                                  color: const Color(0xFFFEE2E2),
                                  borderRadius: BorderRadius.circular(8),
                                  border: Border.all(color: const Color(0xFFFECACA)),
                                ),
                                child: const Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(Icons.cleaning_services_rounded, size: 14, color: Color(0xFFDC2626)),
                                    SizedBox(width: 4),
                                    Text(
                                      'Clear',
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        fontWeight: FontWeight.bold,
                                        color: Color(0xFFDC2626),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        const SizedBox(width: 4),
                        IconButton(
                          icon: const Icon(Icons.refresh_rounded, size: 20),
                          tooltip: 'Muat Ulang Antrean & Mesin',
                          onPressed: () {
                            _loadActiveOrders();
                            _loadMachines();
                          },
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              const Divider(height: 1),
              Expanded(
                child: _isLoading
                    ? const Center(child: CircularProgressIndicator())
                    : _activeOrders.isEmpty
                    ? _buildEmptyOrdersState()
                    : ListView.separated(
                        padding: const EdgeInsets.all(16),
                        itemCount: _activeOrders.length,
                        separatorBuilder: (_, __) => const SizedBox(height: 12),
                        itemBuilder: (context, idx) {
                          final item = _activeOrders[idx];
                          final isSelected =
                              _selectedOrderItem?['key'] == item['key'];
                          return _buildOrderCard(item, isSelected);
                        },
                      ),
              ),
            ],
          ),
        ),

        // 2. Right Panel: Responsive Machine Grid (Detail: Expanded)
        Expanded(
          child: Padding(
            padding: const EdgeInsets.all(28.0),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(
                      Icons.grid_view_rounded,
                      color: Color(0xFF0F172A),
                      size: 22,
                    ),
                    const SizedBox(width: 10),
                    const Text(
                      'Daftar Mesin Cuci',
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.bold,
                        color: Color(0xFF0F172A),
                      ),
                    ),
                    const SizedBox(width: 16),
                    OutlinedButton.icon(
                      onPressed: () => MachineLabelDialog.show(
                        context,
                        machineName: 'Mesin Cuci 1',
                        serviceType: 'Cuci Saja',
                      ),
                      icon: const Icon(Icons.label_important_outline_rounded, size: 16),
                      label: const Text('Cetak Label Manual', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 12)),
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                      ),
                    ),
                    const Spacer(),
                    if (_selectedOrderItem != null)
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 6,
                        ),
                        decoration: BoxDecoration(
                          color: primaryColor.withValues(alpha: 0.1),
                          borderRadius: BorderRadius.circular(20),
                          border: Border.all(
                            color: primaryColor.withValues(alpha: 0.2),
                          ),
                        ),
                        child: Row(
                          children: [
                            Builder(
                              builder: (_) {
                                final int selCycleIdx = (_selectedOrderItem!['cycle_index'] as int?) ?? 0;
                                final int selTotalCycles = (_selectedOrderItem!['total_cycles'] as int?) ?? 1;
                                final String selTubNote = (_selectedOrderItem!['tub_note'] ?? '').toString();
                                final String cycleInfo = selTotalCycles > 1
                                    ? ' (Cuci ${selCycleIdx + 1}/$selTotalCycles${selTubNote.isNotEmpty ? " • ⚖️ $selTubNote" : ""})'
                                    : (selTubNote.isNotEmpty ? ' (⚖️ $selTubNote)' : '');

                                return Text(
                                  'Pilih mesin untuk: ${_selectedOrderItem!['order'].customerName}$cycleInfo',
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.bold,
                                    color: primaryColor,
                                  ),
                                );
                              },
                            ),
                            const SizedBox(width: 8),
                            InkWell(
                              onTap: () =>
                                  setState(() => _selectedOrderItem = null),
                              child: Icon(
                                Icons.close_rounded,
                                size: 14,
                                color: primaryColor,
                              ),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 24),
                Expanded(
                  child: ValueListenableBuilder<int>(
                    valueListenable: MachineStatusService.instance.updates,
                    builder: (context, _, __) {
                      return _buildMachineGrid();
                    },
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildEmptyOrdersState() {
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(
            Icons.check_circle_outline_rounded,
            size: 48,
            color: Colors.grey[300],
          ),
          const SizedBox(height: 12),
          const Text(
            'Antrian Bersih!',
            style: TextStyle(
              fontWeight: FontWeight.bold,
              color: Color(0xFF475569),
            ),
          ),
          const SizedBox(height: 4),
          const Text(
            'Tidak ada cucian yang menunggu.',
            style: TextStyle(fontSize: 12, color: Colors.grey),
          ),
        ],
      ),
    );
  }

  Widget _buildOrderCard(Map<String, dynamic> item, bool isSelected) {
    final Order order = item['order'];
    final String orderKey = item['key'];
    final int cycleIdx = (item['cycle_index'] as int?) ?? 0;
    final int totalCycles = (item['total_cycles'] as int?) ?? 1;
    final String tubNote = (item['tub_note'] ?? '').toString();
    final date = _parseOrderDate(order.orderDate);

    final bool isProcessing = MachineStatusService.instance.isOrderProcessing(
      orderKey,
    );
    final bool isFailed = MachineStatusService.instance.isOrderFailed(orderKey);

    Color borderCol = isSelected ? primaryColor : const Color(0xFFCBD5E1);
    Color bgCol = isSelected ? const Color(0xFFEFF6FF) : Colors.white;

    if (isProcessing) {
      bgCol = const Color(0xFFFEFCE8);
      borderCol = const Color(0xFFFACC15);
    } else if (isFailed) {
      bgCol = const Color(0xFFFEF2F2);
      borderCol = const Color(0xFFF87171);
    }

    return Container(
      decoration: BoxDecoration(
        color: bgCol,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: borderCol, width: isSelected ? 2 : 1.5),
        boxShadow: [
          BoxShadow(
            color: isSelected
                ? primaryColor.withValues(alpha: 0.15)
                : const Color(0xFF0F172A).withValues(alpha: 0.04),
            blurRadius: isSelected ? 10 : 6,
            offset: const Offset(0, 3),
          ),
        ],
      ),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: isProcessing
              ? null
              : () {
                  setState(() {
                    _selectedOrderItem = isSelected ? null : item;
                  });
                },
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    CircleAvatar(
                      radius: 16,
                      backgroundColor: isSelected
                          ? primaryColor
                          : const Color(0xFFF1F5F9),
                      child: Text(
                        order.customerName.isNotEmpty
                            ? order.customerName[0].toUpperCase()
                            : '?',
                        style: TextStyle(
                          color: isSelected ? Colors.white : primaryColor,
                          fontWeight: FontWeight.w900,
                          fontSize: 14,
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            order.customerName,
                            style: const TextStyle(
                              fontWeight: FontWeight.w800,
                              fontSize: 14.5,
                              color: Color(0xFF0F172A),
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          const SizedBox(height: 2),
                          Row(
                            children: [
                              Text(
                                totalCycles > 1
                                    ? 'Nota #${order.id} • Cuci ${cycleIdx + 1}/$totalCycles'
                                    : 'Nota #${order.id}',
                                style: const TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w700,
                                  color: Color(0xFF475569),
                                ),
                              ),
                              if (tubNote.isNotEmpty) ...[
                                const SizedBox(width: 6),
                                Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                                  decoration: BoxDecoration(
                                    color: const Color(0xFFEFF6FF),
                                    borderRadius: BorderRadius.circular(5),
                                    border: Border.all(color: const Color(0xFFBFDBFE)),
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      const Icon(Icons.scale_rounded, size: 11, color: Color(0xFF1D4ED8)),
                                      const SizedBox(width: 3),
                                      Text(
                                        tubNote,
                                        style: const TextStyle(
                                          fontSize: 10.5,
                                          fontWeight: FontWeight.w900,
                                          color: Color(0xFF1E40AF),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Text(
                  order.items
                      .map((e) => "${e.itemName} x${e.quantity}")
                      .join(', '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: Color(0xFF334155),
                  ),
                ),
                const SizedBox(height: 10),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      _formatDateTime(date),
                      style: const TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: Color(0xFF64748B),
                      ),
                    ),
                    if (isProcessing)
                      const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    else
                      Icon(
                        isSelected
                            ? Icons.check_circle_rounded
                            : Icons.arrow_forward_rounded,
                        size: 18,
                        color: isSelected ? primaryColor : const Color(0xFF94A3B8),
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

  Widget _buildMachineGrid() {
    if (_isLoading && _machines.isEmpty) {
      return const Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            CircularProgressIndicator(),
            SizedBox(height: 16),
            Text(
              'Sedang memuat data status mesin...',
              style: TextStyle(fontSize: 13, color: Color(0xFF64748B), fontWeight: FontWeight.bold),
            ),
          ],
        ),
      );
    }

    final List<MachineModel> displayMachines = _machines.isNotEmpty
        ? _machines
        : List.generate(
            widget.items,
            (index) => MachineModel(
              id: index + 1,
              name: 'Cuci 0${index + 1}',
              url: '',
              key: '',
              createdAt: DateTime.now(),
            ),
          );

    return GridView.builder(
      gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: 280,
        childAspectRatio: 1.1,
        crossAxisSpacing: 18,
        mainAxisSpacing: 18,
      ),
      itemCount: displayMachines.length,
      itemBuilder: (context, index) {
        final machine = displayMachines[index];
        String displayName = machine.name.isNotEmpty
            ? machine.name
            : machine.key;
        if (displayName.toLowerCase().startsWith('sensor.')) {
          displayName = displayName.substring(7);
        }
        return _buildMachineCard(machine, displayName);
      },
    );
  }

  Widget _buildMachineCard(MachineModel machine, String displayName) {
    final service = MachineStatusService.instance;
    final states = service.states;

    String normalize(String s) {
      String result = s.trim().toLowerCase().replaceAll(' ', '_');
      if (result.startsWith('sensor.')) {
        result = result.substring(7);
      }
      return result;
    }

    dynamic entry = service.getMachineStateEntry(machine.name) ??
        service.getMachineStateEntry(displayName);
    if (entry == null) {
      final normalizedName = normalize(machine.name);
      final normalizedDisplay = normalize(displayName);
      for (final key in states.keys) {
        final normalizedKey = normalize(key);
        if (normalizedKey == normalizedName ||
            normalizedKey == normalizedDisplay) {
          entry = states[key];
          break;
        }
      }
    }

    String state = 'READY';
    String runState = 'Idle';
    String machineStatus = 'ready';
    String remain = '';
    String customerName = '';

    if (entry != null) {
      state = (entry['state'] ?? 'Ready').toString().toUpperCase();
      runState = (entry['run_state'] ?? 'Idle').toString();
      machineStatus = (entry['status'] ?? 'ready').toString().toLowerCase();
      remain = (entry['remain_time'] ?? '').toString();
      customerName = _cleanCustomerName(entry['customer_name']);
    }

    final bool waSent = entry != null && entry['wa_sent'] == true;
    final bool isError = state == 'ERROR' || state == 'OFFLINE';

    Color iconColor;
    Color iconBg;
    IconData machineIcon = Icons.local_laundry_service_rounded;
    Color border;
    Gradient cardGradient;
    String badgeText;
    Color badgeBg;
    Color badgeTextColor;
    Color titleColor;
    Color subColor;
    bool canClick = false;

    final bool isPause = runState.toLowerCase().contains('pause') ||
        state.toLowerCase().contains('pause');
    final bool isCompletedEntry = entry != null && entry['is_completed'] == true;

    final bool isRunning = _isRunStateActive(
      state,
      runState,
      isPause: isPause,
      isCompleted: isCompletedEntry,
    );

    final bool isDetecting = runState.toLowerCase() == 'detecting';

    final bool isOfflineRunning = !isDetecting && isRunning && (
      runState.toLowerCase().contains('offline') ||
      (entry != null && entry['is_offline'] == true)
    );

    final bool isBooking = !isRunning &&
        !isDetecting &&
        !isPause &&
        customerName.isNotEmpty &&
        (machineStatus == 'unready' ||
            state.toUpperCase().contains('BOOKING') ||
            runState.toLowerCase().contains('booking'));

    if (isError) {
      // ERROR / OFFLINE (Red Full Gradient)
      cardGradient = const LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [Color(0xFFFEF2F2), Color(0xFFFEE2E2)],
      );
      border = const Color(0xFFFCA5A5);
      iconBg = const Color(0xFFEF4444);
      iconColor = Colors.white;
      machineIcon = (state == 'OFFLINE') ? Icons.cloud_off_rounded : Icons.error_outline_rounded;
      badgeBg = const Color(0xFFDC2626);
      badgeTextColor = Colors.white;
      titleColor = const Color(0xFF7F1D1D);
      subColor = const Color(0xFF991B1B);
      badgeText = (state == 'OFFLINE') ? "OFFLINE" : "ERROR";
      canClick = true;
    } else if (isOfflineRunning) {
      // OFFLINE RUNNING (Amber / Warm Orange Gradient with Cloud Off Icon)
      cardGradient = const LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [Color(0xFFFFF7ED), Color(0xFFFFEDD5)],
      );
      border = const Color(0xFFFDBA74);
      iconBg = const Color(0xFFEA580C);
      iconColor = Colors.white;
      machineIcon = Icons.cloud_off_rounded;
      badgeBg = const Color(0xFFC2410C);
      badgeTextColor = Colors.white;
      titleColor = const Color(0xFF7C2D12);
      subColor = const Color(0xFF9A3412);
      final String timeText = (remain.isNotEmpty && remain != '--:--') ? ' $remain' : '';
      badgeText = "OFFLINE$timeText";
      canClick = true;
    } else if (isPause) {
      // PAUSED STATE (Amber / Warning Yellow/Orange Full Gradient with Warning/Pause Icon)
      cardGradient = const LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [Color(0xFFFFFBEB), Color(0xFFFEF3C7)],
      );
      border = const Color(0xFFF59E0B);
      iconBg = const Color(0xFFD97706);
      iconColor = Colors.white;
      machineIcon = Icons.pause_circle_filled_rounded;
      badgeBg = const Color(0xFFD97706);
      badgeTextColor = Colors.white;
      titleColor = const Color(0xFF78350F);
      subColor = const Color(0xFFB45309);
      final String timeText = (remain.isNotEmpty && remain != '--:--') ? ' $remain' : '';
      badgeText = "PAUSE$timeText";
      canClick = true;
    } else if (isRunning) {
      // RUNNING ONLINE (Blue Electric Full Gradient from Real LG Cloud Sensor)
      cardGradient = const LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [Color(0xFFEFF6FF), Color(0xFFDBEAFE)],
      );
      border = const Color(0xFF93C5FD);
      iconBg = const Color(0xFF2563EB);
      iconColor = Colors.white;
      machineIcon = isDetecting ? Icons.scale_rounded : Icons.local_laundry_service_rounded;
      badgeBg = const Color(0xFF1D4ED8);
      badgeTextColor = Colors.white;
      titleColor = const Color(0xFF1E3A8A);
      subColor = const Color(0xFF1D4ED8);
      final String timeText = (remain.isNotEmpty && remain != '--:--') ? ' $remain' : '';
      badgeText = isDetecting ? "MENIMBANG" : "RUNNING$timeText";
      canClick = true;
    } else if (customerName.isEmpty) {
      final bool isStandby = runState.toLowerCase().contains('standby') ||
          runState.toLowerCase().contains('initial') ||
          state.contains('STANDBY');

      if (isStandby) {
        // STANDBY (Amber / Warm Orange Full Gradient)
        cardGradient = const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFFFFFBEB), Color(0xFFFEF3C7)],
        );
        border = const Color(0xFFF59E0B);
        iconBg = const Color(0xFFD97706);
        iconColor = Colors.white;
        machineIcon = Icons.power_rounded;
        badgeBg = const Color(0xFFD97706);
        badgeTextColor = Colors.white;
        titleColor = const Color(0xFF78350F);
        subColor = const Color(0xFFB45309);
        final String timeText = (remain.isNotEmpty && remain != '--:--') ? ' $remain' : '';
        badgeText = "STANDBY$timeText";
        canClick = true;
      } else {
        // READY (Green Emerald Full Gradient)
        cardGradient = const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFFF0FDF4), Color(0xFFDCFCE7)],
        );
        border = const Color(0xFF86EFAC);
        iconBg = const Color(0xFF10B981);
        iconColor = Colors.white;
        machineIcon = Icons.local_laundry_service_rounded;
        badgeBg = const Color(0xFF059669);
        badgeTextColor = Colors.white;
        titleColor = const Color(0xFF065F46);
        subColor = const Color(0xFF047857);
        badgeText = "READY";
        canClick = true;
      }
    } else {
      // We have a customer name but not running
      if (machineStatus == 'unready') {
        // BOOKING (Orange/Amber Full Gradient)
        cardGradient = const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFFFFFBEB), Color(0xFFFEF3C7)],
        );
        border = const Color(0xFFFDE68A);
        iconBg = const Color(0xFFF59E0B);
        iconColor = Colors.white;
        machineIcon = Icons.hourglass_top_rounded;
        badgeBg = const Color(0xFFD97706);
        badgeTextColor = Colors.white;
        titleColor = const Color(0xFF78350F);
        subColor = const Color(0xFFB45309);
        final String timeText = (remain.isNotEmpty && remain != '--:--') ? ' $remain' : ' 5:00';
        badgeText = "BOOKING$timeText";
        canClick = true;
      } else {
        if (waSent) {
          // WA TERKIRIM (Teal/Cyan Full Gradient)
          cardGradient = const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [Color(0xFFF0FDFA), Color(0xFFCCFBF1)],
          );
          border = const Color(0xFF99F6E4);
          iconBg = const Color(0xFF0D9488);
          iconColor = Colors.white;
          machineIcon = Icons.mark_chat_read_rounded;
          badgeBg = const Color(0xFF0F766E);
          badgeTextColor = Colors.white;
          titleColor = const Color(0xFF134E4A);
          subColor = const Color(0xFF0F766E);
          badgeText = "WA TERKIRIM";
          canClick = true;
        } else {
          // SELESAI / MENUNGGU (Yellow/Amber Full Gradient)
          cardGradient = const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [Color(0xFFFEFCE8), Color(0xFFFEF08A)],
          );
          border = const Color(0xFFFDE047);
          iconBg = const Color(0xFFEAB308);
          iconColor = Colors.white;
          machineIcon = Icons.check_circle_rounded;
          badgeBg = const Color(0xFFA16207);
          badgeTextColor = Colors.white;
          titleColor = const Color(0xFF713F12);
          subColor = const Color(0xFF854D0E);
          badgeText = "SELESAI";
          canClick = true;
        }
      }
    }

    if (customerName.isEmpty && !isRunning && !isPause && !isError && !isOfflineRunning) {
      canClick = _selectedOrderItem != null;
    }

    final bool isActivating = service.isActivating(machine.id ?? 0);

    return Container(
      decoration: BoxDecoration(
        gradient: cardGradient,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: border,
          width: 1.5,
        ),
        boxShadow: [
          BoxShadow(
            color: iconBg.withValues(alpha: 0.12),
            blurRadius: 10,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(18),
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            borderRadius: BorderRadius.circular(18),
            onTap: (isActivating || !canClick || _isLoading)
                ? null
                : () => _handleMachineTap(
                    machine,
                    displayName,
                    machineStatus,
                    state,
                    entry,
                  ),
            onDoubleTap: (isActivating || _isLoading)
                ? null
                : () => _confirmForceTurnOffMachine(
                    machine,
                    displayName,
                    entry,
                  ),
            child: Padding(
              padding: const EdgeInsets.all(18),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                // Top Row: Machine Icon + Status Chip
                Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: iconBg,
                        borderRadius: BorderRadius.circular(12),
                        boxShadow: [
                          BoxShadow(
                            color: iconBg.withValues(alpha: 0.3),
                            blurRadius: 6,
                            offset: const Offset(0, 2),
                          ),
                        ],
                      ),
                      child: isActivating
                          ? const SizedBox(
                              width: 20,
                              height: 20,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.white,
                              ),
                            )
                          : Icon(
                              machineIcon,
                              color: iconColor,
                              size: 22,
                            ),
                    ),
                    const Spacer(),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 5,
                      ),
                      decoration: BoxDecoration(
                        color: badgeBg,
                        borderRadius: BorderRadius.circular(20),
                        boxShadow: [
                          BoxShadow(
                            color: badgeBg.withValues(alpha: 0.25),
                            blurRadius: 4,
                            offset: const Offset(0, 1),
                          ),
                        ],
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (isPause) ...[
                            const Icon(
                              Icons.warning_amber_rounded,
                              size: 13,
                              color: Colors.white,
                            ),
                            const SizedBox(width: 4),
                          ],
                          Text(
                            badgeText,
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w900,
                              color: badgeTextColor,
                              letterSpacing: 0.4,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const Spacer(),

                // Name
                Text(
                  displayName,
                  style: TextStyle(
                    fontWeight: FontWeight.w900,
                    fontSize: 16,
                    color: titleColor,
                  ),
                ),
                const SizedBox(height: 4),

                // Subtitle/Remain
                Text(
                  isDetecting
                      ? 'Menimbang Beban (Detecting)...'
                      : (isError
                          ? (state == 'OFFLINE' ? 'Mesin Terputus (Offline)' : 'Gangguan Mesin (Error)')
                          : (isPause
                              ? (remain.isNotEmpty && remain != '--:--'
                                  ? '$remain (Dijeda / Pause)'
                                  : 'Mesin Dijeda (Pause)')
                              : (isBooking
                                  ? (remain.isNotEmpty && remain != '--:--'
                                      ? 'Booking ($remain tersisa)'
                                      : 'Booking (5:00)')
                                  : (isRunning
                                      ? (remain.isNotEmpty && remain != '--:--'
                                          ? '$remain ($runState)'
                                          : runState)
                                      : (customerName.isEmpty && (runState.toLowerCase().contains('standby') || runState.toLowerCase().contains('initial') || state.contains('STANDBY'))
                                          ? (remain.isNotEmpty && remain != '--:--'
                                              ? 'Mesin Menyala ($remain tersisa)'
                                              : 'Mesin Menyala (Standby LG)')
                                          : ((_nonRunningRunStates.contains(runState.trim().toLowerCase()))
                                              ? (customerName.isNotEmpty
                                                  ? (waSent ? 'Selesai (Sudah di-WA)' : 'Selesai (Menunggu Tindakan)')
                                                  : (isCompletedEntry
                                                      ? 'Siap Digunakan (Siklus Baru Selesai)'
                                                      : 'Siap Digunakan (Idle)'))
                                              : runState)))))),
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    color: subColor,
                  ),
                ),

                // Customer details if active
                if (customerName.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                    decoration: BoxDecoration(
                      color: Colors.white.withValues(alpha: 0.85),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: border),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.person_rounded,
                          size: 13,
                          color: iconBg,
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            customerName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w800,
                              color: titleColor,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    ),
  );
}

  String _cleanCustomerName(dynamic raw) {
    final s = (raw ?? '').toString().trim();
    if (s.isEmpty || s == '-' || s.toLowerCase() == 'null' || s.toLowerCase() == 'none') {
      return '';
    }
    return s;
  }

  Future<void> _confirmForceTurnOffMachine(
    MachineModel machine,
    String displayName,
    dynamic entry,
  ) async {
    if (_isOpeningDialog) return;
    _isOpeningDialog = true;
    try {
      final service = MachineStatusService.instance;
      final liveEntry = _findMachineStateEntry(service, machine.name) ?? entry;
      final String customerName = _cleanCustomerName(liveEntry?['customer_name']);
      final String state = (liveEntry?['state'] ?? 'Ready').toString().toUpperCase();
      final String runState = (liveEntry?['run_state'] ?? 'Idle').toString();
      final String machineStatus = (liveEntry?['status'] ?? 'ready').toString().toLowerCase();
      final String remain = (liveEntry?['remain_time'] ?? '').toString();
      final bool isCompletedEntry = liveEntry is Map && liveEntry['is_completed'] == true;
      final bool isRunningNow = _isRunStateActive(state, runState, isCompleted: isCompletedEntry);
      final bool isPriorityBooking = service.isBookingPriorityActive(machine.name) ||
          service.isBookingPriorityActive(displayName);
      final bool isUnstartedBooking = !isRunningNow &&
          !isCompletedEntry &&
          customerName.isNotEmpty &&
          (machineStatus == 'unready' || isPriorityBooking);
      final int? activeOrderId = (liveEntry is Map ? (liveEntry['order_id'] as num?)?.toInt() : null) ??
          (service.activeBookings[MachineStatusService.canonicalKey(machine.name)]?['orderId'] as num?)?.toInt();

      String statusDescription = 'Siap Digunakan (Ready)';
      if (isRunningNow) {
        statusDescription = 'Sedang Berjalan (${remain.isNotEmpty && remain != "--:--" ? remain : runState})';
      } else if (customerName.isNotEmpty) {
        statusDescription = 'Booking / Terisi ($customerName)';
      }

      bool turnOffPopped = false;
      final bool? confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) {
          return Dialog(
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
            elevation: 16,
            backgroundColor: Colors.white,
            child: Container(
              width: 440,
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: const Color(0xFFFEE2E2),
                          borderRadius: BorderRadius.circular(14),
                        ),
                        child: const Icon(
                          Icons.power_settings_new_rounded,
                          color: Color(0xFFDC2626),
                          size: 28,
                        ),
                      ),
                      const SizedBox(width: 14),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text(
                              'Matikan Mesin Cuci',
                              style: TextStyle(
                                fontSize: 18,
                                fontWeight: FontWeight.w900,
                                color: Color(0xFF0F172A),
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              displayName,
                              style: const TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w700,
                                color: Color(0xFFDC2626),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 18),
                  Container(
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: const Color(0xFFF8FAFC),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: const Color(0xFFE2E8F0)),
                    ),
                    child: Column(
                      children: [
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            const Text(
                              'Status Saat Ini:',
                              style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: Color(0xFF64748B)),
                            ),
                            Flexible(
                              child: Text(
                                statusDescription,
                                style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w800, color: Color(0xFF0F172A)),
                                textAlign: TextAlign.end,
                              ),
                            ),
                          ],
                        ),
                        if (customerName.isNotEmpty && customerName != '-') ...[
                          const SizedBox(height: 8),
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              const Text(
                                'Pelanggan:',
                                style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: Color(0xFF64748B)),
                              ),
                              Text(
                                customerName,
                                style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w800, color: Color(0xFF2563EB)),
                              ),
                            ],
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(height: 16),
                  Text(
                    isUnstartedBooking
                        ? 'Mesin masih dalam status Booking (belum berjalan fisik). Mematikan mesin ini akan membatalkan booking dan mengembalikan kuota cucian $customerName ke antrean.'
                        : 'Apakah Anda yakin ingin menghentikan siklus mesin ini secara paksa dan mengembalikannya ke status OFF / Ready?',
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w500,
                      color: Color(0xFF475569),
                      height: 1.45,
                    ),
                  ),
                  const SizedBox(height: 24),
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton(
                          onPressed: () {
                            if (turnOffPopped) return;
                            turnOffPopped = true;
                            Navigator.pop(ctx, false);
                          },
                          style: OutlinedButton.styleFrom(
                            padding: const EdgeInsets.symmetric(vertical: 14),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                            side: const BorderSide(color: Color(0xFFCBD5E1)),
                          ),
                          child: const Text(
                            'Batal',
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w700,
                              color: Color(0xFF64748B),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: ElevatedButton.icon(
                          onPressed: () {
                            if (turnOffPopped) return;
                            turnOffPopped = true;
                            Navigator.pop(ctx, true);
                          },
                          icon: const Icon(Icons.power_settings_new_rounded, size: 18),
                          label: const Text(
                            'Ya, Matikan (OFF)',
                            style: TextStyle(fontSize: 14, fontWeight: FontWeight.w800),
                          ),
                          style: ElevatedButton.styleFrom(
                            backgroundColor: const Color(0xFFDC2626),
                            foregroundColor: Colors.white,
                            padding: const EdgeInsets.symmetric(vertical: 14),
                            elevation: 0,
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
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

      if (confirmed == true) {
        final int machineId = machine.id ?? 0;
        if (!service.tryAcquireOperationLocks(machineId)) {
          Globals.showWarningSnackBar(
            'Mesin $displayName sedang diproses, mohon tunggu sebentar...',
          );
          return;
        }
        try {
          final String targetEntity = machine.name.isNotEmpty ? machine.name : displayName;
          final res = await service.stopMachineMonitoring(
            entityId: targetEntity,
            onlyIfBooking: isUnstartedBooking,
          );

          if (isUnstartedBooking && (res['already_running'] == true || res['status_code'] == 409)) {
            service.clearActiveBooking(machine.name);
            service.clearBookingPriority(machine.name);
            Globals.showWarningSnackBar(
              'Mesin $displayName sudah mulai berjalan secara fisik — gunakan Stop Paksa jika tetap ingin menghentikan.',
            );
            return;
          }

          if (res['success'] == true) {
            service.clearActiveBooking(machine.name);
            service.clearBookingPriority(machine.name);
            if (isUnstartedBooking) {
              await _db.cancelLatestUsageForMachine(
                machineId: machineId,
                customerName: customerName,
                orderId: activeOrderId,
              );
              Globals.showSuccessSnackBar(
                'Booking mesin $displayName dibatalkan & kuota $customerName dikembalikan ke antrean.',
              );
            } else {
              Globals.showSuccessSnackBar('Mesin $displayName berhasil dimatikan ke status OFF (Ready).');
            }
          } else {
            Globals.showWarningSnackBar('Gagal mematikan $displayName (${res['error'] ?? 'Lokal'}).');
          }

          await _loadActiveOrders(showLoading: false);
        } finally {
          service.releaseOperationLocks(machineId);
          if (mounted) setState(() {});
        }
      }
    } finally {
      _isOpeningDialog = false;
    }
  }

  Future<void> _handleMachineTap(
    MachineModel machine,
    String displayName,
    String machineStatus,
    String state,
    dynamic entry,
  ) async {
    if (_isLoading) {
      Globals.showWarningSnackBar('Sedang memuat data antrean dan status mesin, mohon tunggu sebentar...');
      return;
    }
    if (_isOpeningDialog) return;

    final service = MachineStatusService.instance;
    final int machineId = machine.id ?? 0;
    final dynamic liveEntry = _findMachineStateEntry(service, machine.name) ?? entry;
    if (service.isActivating(machineId) || (liveEntry is Map && liveEntry['is_starting'] == true)) {
      Globals.showWarningSnackBar(
        'Mesin $displayName sedang dalam proses aktivasi, mohon tunggu sebentar...',
      );
      return;
    }

    final String liveState = liveEntry is Map
        ? (liveEntry['state'] ?? state).toString().toUpperCase()
        : state;
    final String liveMachineStatus = liveEntry is Map
        ? (liveEntry['status'] ?? machineStatus).toString().toLowerCase()
        : machineStatus;
    final String customerName = _cleanCustomerName(liveEntry?['customer_name']);
    final String runState = (liveEntry?['run_state'] ?? 'Idle').toString();
    final bool isCompletedEntry = liveEntry is Map && liveEntry['is_completed'] == true;
    final bool isPause = runState.toLowerCase().contains('pause') ||
        liveState.toLowerCase().contains('pause');

    final bool isRunning = _isRunStateActive(
      liveState,
      runState,
      isPause: isPause,
      isCompleted: isCompletedEntry,
    );

    final bool isDetecting = runState.toLowerCase() == 'detecting';

    final bool isBooking = !isRunning &&
        !isDetecting &&
        !isPause &&
        customerName.isNotEmpty &&
        (liveMachineStatus == 'unready' ||
            liveState.toUpperCase().contains('BOOKING') ||
            runState.toLowerCase().contains('booking'));

    // 1. If machine is empty (no customer assigned)
    if (customerName.isEmpty) {
      if (_selectedOrderItem != null) {
        final String? selKey = _selectedOrderItem?['key']?.toString();
        if (selKey != null && service.isOrderProcessing(selKey)) {
          Globals.showWarningSnackBar(
            'Pesanan ini sedang diproses ke mesin lain, mohon tunggu...',
          );
          return;
        }
        await _confirmAndAssign(_selectedOrderItem!, machineId, displayName);
      }
      return;
    }

    // 2. If machine is in 5-minute BOOKING window / Priority Booking -> Interactive Cancel Option
    final bool isPriorityBooking = service.isBookingPriorityActive(machine.name) ||
        service.isBookingPriorityActive(displayName);

    if (!isRunning && !isDetecting && (isBooking || (isPriorityBooking && customerName.isNotEmpty))) {
      _isOpeningDialog = true;
      bool? cancelBooking;
      try {
        final remainStr = (liveEntry?['remain_time'] ?? '').toString();
        final String timeInfo = isPriorityBooking
            ? ' (${service.getBookingPriorityRemainingFormatted(machine.name)} tersisa)'
            : (remainStr.isNotEmpty && remainStr != '--:--' ? ' ($remainStr tersisa)' : '');
        bool bookingDialogPopped = false;

        cancelBooking = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
            title: Row(
              children: [
                const Icon(Icons.timer_outlined, color: Colors.amber, size: 24),
                const SizedBox(width: 10),
                Expanded(
                  child: Text('Mesin $displayName (Booking)', style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
                ),
              ],
            ),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Mesin sedang dibooking untuk $customerName$timeInfo.', style: const TextStyle(fontSize: 14)),
                const SizedBox(height: 8),
                const Text(
                  'Jika pakaian belum dimasukkan atau ingin mengganti ke pelanggan lain, batalkan booking ini dulu agar kuota pelanggan sebelumnya kembali utuh ke antrean, lalu pilih pelanggan baru.',
                  style: TextStyle(fontSize: 12.5, color: Color(0xFF64748B)),
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () {
                  if (bookingDialogPopped) return;
                  bookingDialogPopped = true;
                  Navigator.pop(ctx, false);
                },
                child: const Text('Tutup', style: TextStyle(color: Colors.grey)),
              ),
              ElevatedButton.icon(
                onPressed: () {
                  if (bookingDialogPopped) return;
                  bookingDialogPopped = true;
                  Navigator.pop(ctx, true);
                },
                icon: const Icon(Icons.cancel_outlined, size: 16),
                label: const Text('Batalkan Booking'),
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFFDC2626),
                  foregroundColor: Colors.white,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                ),
              ),
            ],
          ),
        );
      } finally {
        _isOpeningDialog = false;
      }

      if (cancelBooking == true) {
        final int? activeOrderId = (liveEntry?['order_id'] as num?)?.toInt();
        await _cancelBookingAndRestoreQueue(
          machine,
          displayName,
          customerName,
          orderId: activeOrderId,
        );
      }
      return;
    }

    // 3. Otherwise (Machine is RUNNING, DETECTING, COMPLETED, or OCCUPIED after 5 min) -> trigger action dialog
    await _showActionDialog(machine, displayName, liveMachineStatus, liveState, liveEntry);
  }

  Future<void> _cancelBookingAndRestoreQueue(
    MachineModel machine,
    String displayName,
    String customerName, {
    int? orderId,
  }) async {
    final service = MachineStatusService.instance;
    final int machineId = machine.id ?? 0;
    final canon = MachineStatusService.canonicalKey(
      machine.name.isNotEmpty ? machine.name : displayName,
    );
    final int? resolvedOrderId = orderId ??
        (service.activeBookings[canon]?['orderId'] as num?)?.toInt();

    if (!service.tryAcquireOperationLocks(machineId)) {
      Globals.showWarningSnackBar(
        'Mesin $displayName sedang diproses, mohon tunggu sebentar...',
      );
      return;
    }

    final String targetEntity = machine.name.isNotEmpty ? machine.name : displayName;
    try {
      final stopRes = await service.stopMachineMonitoring(
        entityId: targetEntity,
        onlyIfBooking: true,
      );
      if (stopRes['already_running'] == true || stopRes['status_code'] == 409) {
        service.clearActiveBooking(machine.name);
        service.clearActiveBooking(displayName);
        service.clearBookingPriority(machine.name);
        service.clearBookingPriority(displayName);
        Globals.showWarningSnackBar(
          'Mesin $displayName sudah mulai berjalan secara fisik — pembatalan dibatalkan agar siklus aktif tetap aman.',
        );
        return;
      }
      if (stopRes['success'] != true) {
        Globals.showErrorSnackBar(
          'Gagal membatalkan booking di server IoT (${stopRes['error'] ?? 'Koneksi error'}).',
        );
        return;
      }
      service.clearActiveBooking(machine.name);
      service.clearActiveBooking(displayName);
      service.clearBookingPriority(machine.name);
      service.clearBookingPriority(displayName);
      await _db.cancelLatestUsageForMachine(
        machineId: machineId,
        customerName: customerName,
        orderId: resolvedOrderId,
      );
      await _loadActiveOrders(showLoading: false);
      Globals.showSuccessSnackBar('Booking mesin $displayName berhasil dibatalkan. Pesanan $customerName telah dikembalikan ke antrean.');
    } catch (e) {
      Globals.showErrorSnackBar('Gagal membatalkan booking: $e');
    } finally {
      service.releaseOperationLocks(machineId);
      if (mounted) setState(() {});
    }
  }

  Future<void> _showActionDialog(
    MachineModel machine,
    String displayName,
    String machineStatus,
    String state,
    dynamic entry,
  ) async {
    if (_isOpeningDialog) return;
    _isOpeningDialog = true;
    try {
      await _showActionDialogInner(machine, displayName, machineStatus, state, entry);
    } finally {
      _isOpeningDialog = false;
    }
  }

  Future<void> _showActionDialogInner(
    MachineModel machine,
    String displayName,
    String machineStatus,
    String state,
    dynamic entry,
  ) async {
    final String customerName = _cleanCustomerName(entry?['customer_name']);
    String customerPhone = (entry?['customer_phone'] ?? '').toString().trim();
    final int? activeOrderId = (entry?['order_id'] as num?)?.toInt();

    bool orderWaAlreadySent = false;
    if (activeOrderId != null && activeOrderId > 0) {
      orderWaAlreadySent = await _db.isOrderWaCompletionSent(activeOrderId);
    }

    final String currentCanon = MachineStatusService.canonicalKey(
      machine.name.isNotEmpty ? machine.name : displayName,
    );
    final String normCustomerPhone = DatabaseHelper.normalizePhone(customerPhone);
    final Set<String> otherMachinesSet = {};
    final Set<String> seenOtherCanons = {};

    // 1. Cross-check ONLY actively running / occupied companion machines (same order_id when known)
    final allStatuses = MachineStatusService.instance.states;
    allStatuses.forEach((key, val) {
      if (val is Map) {
        final otherCanon = MachineStatusService.canonicalKey(
          (val['name'] ?? key).toString(),
        );
        if (otherCanon.isEmpty || otherCanon == currentCanon || seenOtherCanons.contains(otherCanon)) {
          return;
        }
        seenOtherCanons.add(otherCanon);

        final cName = (val['customer_name'] ?? '').toString().trim();
        if (cName.isEmpty || cName == '-' || cName == 'null') return;

        // Skip finished or already-notified machines so stuck/completed machines never block WA
        if (val['is_completed'] == true || val['wa_sent'] == true) return;
        final otherState = (val['state'] ?? 'Ready').toString().toUpperCase();
        final otherRunState = (val['run_state'] ?? 'Idle').toString();
        final otherStatus = (val['status'] ?? 'ready').toString().toLowerCase();
        final otherIsPause = otherRunState.toLowerCase().contains('pause') ||
            otherState.contains('PAUSE');
        final bool otherIsActive = _isRunStateActive(
              otherState,
              otherRunState,
              isPause: otherIsPause,
              isCompleted: false,
            ) ||
            otherIsPause ||
            otherStatus == 'unready';
        if (!otherIsActive) return;

        final int? otherOrderId = (val['order_id'] as num?)?.toInt();
        final cPhone = (val['customer_phone'] ?? '').toString().trim();
        final normOtherPhone = DatabaseHelper.normalizePhone(cPhone);

        bool isMatch = false;
        if (activeOrderId != null && activeOrderId > 0 && otherOrderId != null && otherOrderId > 0) {
          isMatch = (otherOrderId == activeOrderId);
        } else if (normCustomerPhone.isNotEmpty && normOtherPhone.isNotEmpty) {
          isMatch = (normCustomerPhone == normOtherPhone);
        } else if (customerName.isNotEmpty &&
            customerName != '-' &&
            customerName != 'null' &&
            cName.toLowerCase() == customerName.toLowerCase()) {
          if (normCustomerPhone.isEmpty || normOtherPhone.isEmpty || normCustomerPhone == normOtherPhone) {
            isMatch = true;
          }
        }

        if (isMatch) {
          final mDisp = (val['name'] ?? key)
              .toString()
              .replaceFirst(RegExp(r'^sensor\.', caseSensitive: false), '')
              .replaceAll('_', ' ')
              .trim();
          otherMachinesSet.add(mDisp);
        }
      }
    });

    // 2. Query active orders & pending cycles using decrypted OrderRepository (never plaintext SQL on encrypted columns!)
    int pendingOrderCycles = 0;
    final List<String> pendingBreakdowns = [];

    if ((activeOrderId != null && activeOrderId > 0) ||
        (customerName.isNotEmpty && customerName != '-' && customerName != 'null')) {
      try {
        final db = await _db.database;
        final cutoffDate = DateTime.now().subtract(const Duration(hours: 48));
        final allOrders = await _orderRepo.getAllOrders();

        final List<Order> matchedOrders;
        if (activeOrderId != null && activeOrderId > 0) {
          matchedOrders = allOrders.where((o) => o.id == activeOrderId).toList();
        } else {
          matchedOrders = allOrders.where((o) {
            final st = o.status.toLowerCase();
            if (st == 'completed' || st == 'bypass clear' || st == 'cancelled') {
              return false;
            }
            final oDate = _parseOrderDate(o.orderDate);
            if (oDate.isBefore(cutoffDate)) return false;
            return DatabaseHelper.doesLegacyOrderMatchCustomer(
              orderName: o.customerName,
              orderPhone: o.customerPhone,
              custName: customerName,
              custPhone: customerPhone,
            );
          }).toList();
        }

        for (final order in matchedOrders) {
          final orderId = order.id;
          if (orderId == null) continue;

          if (customerPhone.isEmpty &&
              order.customerPhone != null &&
              order.customerPhone!.trim().isNotEmpty) {
            customerPhone = order.customerPhone!.trim();
          }
          if (!orderWaAlreadySent) {
            orderWaAlreadySent = await _db.isOrderWaCompletionSent(orderId);
          }

          final q = await _db.computeOrderQuotaInTxn(
            db,
            orderId,
            countFreshSended: true,
          );
          final orderWashCount = q['washTotal']!;
          final orderDryCount = q['dryTotal']!;
          if ((orderWashCount + orderDryCount) == 0) continue;

          final usedWashCycles = q['washUsed']!;
          final usedDryCycles = q['dryUsed']!;
          final remainingWash = (orderWashCount - usedWashCycles).clamp(0, 999999);
          final remainingDry = (orderDryCount - usedDryCycles).clamp(0, 999999);
          final totalRemaining = remainingWash + remainingDry;

          if (totalRemaining > 0) {
            pendingOrderCycles += totalRemaining;
            if (remainingDry > 0) {
              pendingBreakdowns.add('$remainingDry Pengeringan');
            }
            if (remainingWash > 0) {
              pendingBreakdowns.add('$remainingWash Cuci');
            }
          }
        }
      } catch (e) {
        debugPrint('Error checking pending cycles: $e');
      }
    }

    final bool waSent = (entry?['wa_sent'] == true) || orderWaAlreadySent;
    final List<String> otherMachines = otherMachinesSet.toList();
    final bool isFinalCycle = otherMachines.isEmpty && pendingOrderCycles == 0;

    // If phone is still missing, look up from decrypted customers list
    if (customerPhone.isEmpty && customerName.isNotEmpty && customerName != '-' && customerName != 'null') {
      try {
        final allCustomers = await _db.getAllCustomers();
        final matchedCust = DatabaseHelper.findCustomerInList(
          allCustomers,
          name: customerName,
        );
        if (matchedCust != null) {
          final rawPhone = matchedCust['phone']?.toString() ?? '';
          if (rawPhone.isNotEmpty) {
            customerPhone = DbEncryptionHelper.decrypt(rawPhone).trim();
          }
        }
      } catch (_) {}
    }

    final Order? newOrder = _selectedOrderItem != null
        ? _selectedOrderItem!['order'] as Order
        : null;
    final bool isReplacing = newOrder != null;

    // Check if new customer needs phone number input
    final bool needsPhoneInput =
        isReplacing &&
        DatabaseHelper.normalizePhone(newOrder.customerPhone).isEmpty;

    // WA options: Default ON only when WA hasn't been sent yet AND this is the final cycle
    bool sendWa = !waSent && isFinalCycle;
    bool userToggledSendWa = false;
    bool isCustomMessage = false;

    final prefs = await SharedPreferences.getInstance();
    final bizName = prefs.getString('biz_name')?.trim();
    final displayBizName = (bizName != null && bizName.isNotEmpty) ? bizName : 'Smart Laundry';

    final String defaultTemplate =
        "Halo Kak $customerName, cucian Anda di $displayBizName sudah selesai dan siap diambil! Silakan mampir untuk pengambilan ya. Terima kasih! 😊";

    final TextEditingController activePhoneCtrl = TextEditingController(
      text: customerPhone.startsWith('+62')
          ? customerPhone.substring(3)
          : (customerPhone.startsWith('0') ? customerPhone.substring(1) : customerPhone),
    );
    final TextEditingController newPhoneCtrl = TextEditingController();
    final TextEditingController msgCtrl = TextEditingController(text: defaultTemplate);

    if (!mounted) return;
    final String? capturedSelectedKey = _selectedOrderItem?['key']?.toString();
    bool actionDialogDone = false;

    await showDialog(
      context: context,
      barrierDismissible: true,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (context, setModalState) {
            return Dialog(
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(22),
              ),
              elevation: 16,
              backgroundColor: Colors.white,
              child: Container(
                width: 580,
                constraints: const BoxConstraints(maxHeight: 700),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // 1. Desktop Header
                    Padding(
                      padding: const EdgeInsets.fromLTRB(24, 20, 20, 16),
                      child: Row(
                        children: [
                          Container(
                            padding: const EdgeInsets.all(10),
                            decoration: BoxDecoration(
                              color: isReplacing
                                  ? primaryColor.withValues(alpha: 0.1)
                                  : const Color(0xFF10B981).withValues(alpha: 0.1),
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: Icon(
                              isReplacing
                                  ? Icons.swap_horiz_rounded
                                  : Icons.tune_rounded,
                              color: isReplacing ? primaryColor : const Color(0xFF059669),
                              size: 22,
                            ),
                          ),
                          const SizedBox(width: 14),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  isReplacing
                                      ? 'Ganti Pelanggan ($displayName)'
                                      : 'Kelola Mesin: $displayName',
                                  style: const TextStyle(
                                    fontWeight: FontWeight.w900,
                                    fontSize: 17,
                                    color: Color(0xFF0F172A),
                                    letterSpacing: -0.2,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  isReplacing
                                      ? 'Selesaikan cucian aktif & alihkan ke pesanan antrian'
                                      : 'Selesaikan cucian & kirim notifikasi WhatsApp ke pelanggan',
                                  style: const TextStyle(
                                    fontSize: 12,
                                    color: Color(0xFF64748B),
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          IconButton(
                            icon: const Icon(Icons.close_rounded, size: 20, color: Color(0xFF94A3B8)),
                            splashRadius: 18,
                            onPressed: () {
                              if (actionDialogDone) return;
                              actionDialogDone = true;
                              Navigator.pop(ctx);
                            },
                          ),
                        ],
                      ),
                    ),
                    const Divider(height: 1, color: Color(0xFFE2E8F0)),

                    // 2. Scrollable Body Content
                    Flexible(
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.all(24),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            // Machine & Active Customer Info Tile
                            Container(
                              padding: const EdgeInsets.all(14),
                              decoration: BoxDecoration(
                                color: const Color(0xFFF8FAFC),
                                borderRadius: BorderRadius.circular(14),
                                border: Border.all(color: const Color(0xFFE2E8F0)),
                              ),
                              child: Row(
                                children: [
                                  CircleAvatar(
                                    radius: 18,
                                    backgroundColor: primaryColor.withValues(alpha: 0.12),
                                    child: Text(
                                      customerName.isNotEmpty ? customerName[0].toUpperCase() : '?',
                                      style: TextStyle(
                                        color: primaryColor,
                                        fontWeight: FontWeight.w900,
                                        fontSize: 15,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 12),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Row(
                                          children: [
                                            Text(
                                              customerName.isNotEmpty ? customerName : 'Tanpa Pelanggan',
                                              style: const TextStyle(
                                                fontWeight: FontWeight.w800,
                                                fontSize: 14.5,
                                                color: Color(0xFF0F172A),
                                              ),
                                            ),
                                            const SizedBox(width: 8),
                                            Container(
                                              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                                              decoration: BoxDecoration(
                                                color: const Color(0xFFE2E8F0),
                                                borderRadius: BorderRadius.circular(6),
                                              ),
                                              child: const Text(
                                                'Pelanggan Aktif',
                                                style: TextStyle(
                                                  fontSize: 10,
                                                  fontWeight: FontWeight.w700,
                                                  color: Color(0xFF475569),
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                        const SizedBox(height: 3),
                                        Text(
                                          customerPhone.isNotEmpty ? customerPhone : 'Nomor WA belum tercatat',
                                          style: TextStyle(
                                            fontSize: 12,
                                            fontWeight: FontWeight.w600,
                                            color: customerPhone.isNotEmpty ? const Color(0xFF059669) : const Color(0xFF94A3B8),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                                    decoration: BoxDecoration(
                                      color: waSent ? const Color(0xFFEDE9FE) : const Color(0xFFFEF3C7),
                                      borderRadius: BorderRadius.circular(20),
                                      border: Border.all(
                                        color: waSent ? const Color(0xFFDDD6FE) : const Color(0xFFFDE68A),
                                      ),
                                    ),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(
                                          waSent ? Icons.mark_chat_read_rounded : Icons.schedule_rounded,
                                          size: 13,
                                          color: waSent ? const Color(0xFF7C3AED) : const Color(0xFFD97706),
                                        ),
                                        const SizedBox(width: 4),
                                        Text(
                                          waSent ? 'Sudah di-WA' : 'Belum di-WA',
                                          style: TextStyle(
                                            fontSize: 11,
                                            fontWeight: FontWeight.w800,
                                            color: waSent ? const Color(0xFF6D28D9) : const Color(0xFFB45309),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(height: 16),

                            // Cycle Status Banner (Bukan Siklus Terakhir vs Siklus Terakhir)
                            if (customerName.isNotEmpty && customerName != '-' && customerName != 'null') ...[
                              if (!isFinalCycle) ...[
                                Container(
                                  padding: const EdgeInsets.all(14),
                                  decoration: BoxDecoration(
                                    color: const Color(0xFFFFFBEB),
                                    borderRadius: BorderRadius.circular(14),
                                    border: Border.all(color: const Color(0xFFFDE68A)),
                                  ),
                                  child: Row(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      const Icon(Icons.info_outline_rounded, color: Color(0xFFD97706), size: 20),
                                      const SizedBox(width: 10),
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment: CrossAxisAlignment.start,
                                          children: [
                                            Text(
                                              'Bukan Siklus Terakhir untuk $customerName',
                                              style: const TextStyle(
                                                fontWeight: FontWeight.w800,
                                                fontSize: 13,
                                                color: Color(0xFF92400E),
                                              ),
                                            ),
                                            const SizedBox(height: 3),
                                            Text(
                                              otherMachines.isNotEmpty && pendingOrderCycles > 0
                                                  ? '$customerName masih aktif di ${otherMachines.join(", ")} dan masih ada $pendingOrderCycles siklus antrian.'
                                                  : (otherMachines.isNotEmpty
                                                      ? '$customerName masih memiliki mesin aktif di: ${otherMachines.join(", ")}.'
                                                      : '$customerName masih memiliki $pendingOrderCycles siklus lanjutan (${pendingBreakdowns.join(", ")}) dalam antrian pesanan.'),
                                              style: const TextStyle(
                                                fontSize: 12,
                                                color: Color(0xFFB45309),
                                                height: 1.35,
                                                fontWeight: FontWeight.w500,
                                              ),
                                            ),
                                            const SizedBox(height: 5),
                                            const Text(
                                              '💡 Notifikasi WhatsApp akan mengabarkan bahwa cucian di mesin cuci ini telah selesai.',
                                              style: TextStyle(
                                                fontSize: 11,
                                                fontWeight: FontWeight.w700,
                                                color: Color(0xFF78350F),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                const SizedBox(height: 16),
                              ] else ...[
                                Container(
                                  padding: const EdgeInsets.all(14),
                                  decoration: BoxDecoration(
                                    color: const Color(0xFFF0FDF4),
                                    borderRadius: BorderRadius.circular(14),
                                    border: Border.all(color: const Color(0xFF86EFAC)),
                                  ),
                                  child: Row(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      const Icon(Icons.check_circle_outline_rounded, color: Color(0xFF16A34A), size: 20),
                                      const SizedBox(width: 10),
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment: CrossAxisAlignment.start,
                                          children: [
                                            Text(
                                              'Siklus Mesin Terakhir Selesai! 🎉',
                                              style: const TextStyle(
                                                fontWeight: FontWeight.w800,
                                                fontSize: 13,
                                                color: Color(0xFF166534),
                                              ),
                                            ),
                                            const SizedBox(height: 2),
                                            Text(
                                              'Semua proses cucian untuk $customerName telah tuntas. Notifikasi WhatsApp siap dikirimkan ke pelanggan.',
                                              style: const TextStyle(
                                                fontSize: 12,
                                                color: Color(0xFF15803D),
                                                height: 1.35,
                                                fontWeight: FontWeight.w500,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                const SizedBox(height: 16),
                              ],
                            ],

                            // WhatsApp Studio Card (Compact & Modern)
                            if (customerName.isNotEmpty && customerName != '-' && customerName != 'null') ...[
                              Container(
                                decoration: BoxDecoration(
                                  color: sendWa ? const Color(0xFFF0FDF4) : const Color(0xFFF8FAFC),
                                  borderRadius: BorderRadius.circular(16),
                                  border: Border.all(
                                    color: sendWa ? const Color(0xFF86EFAC) : const Color(0xFFE2E8F0),
                                    width: sendWa ? 1.5 : 1.0,
                                  ),
                                ),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    // Header Toggle Row
                                    InkWell(
                                      borderRadius: const BorderRadius.vertical(top: Radius.circular(15)),
                                      onTap: () => setModalState(() {
                                        sendWa = !sendWa;
                                        if (sendWa) userToggledSendWa = true;
                                      }),
                                      child: Padding(
                                        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                                        child: Row(
                                          children: [
                                            Container(
                                              padding: const EdgeInsets.all(8),
                                              decoration: BoxDecoration(
                                                color: sendWa ? const Color(0xFF22C55E) : const Color(0xFFCBD5E1),
                                                borderRadius: BorderRadius.circular(10),
                                              ),
                                              child: const Icon(Icons.chat_rounded, color: Colors.white, size: 16),
                                            ),
                                            const SizedBox(width: 12),
                                            Expanded(
                                              child: Column(
                                                crossAxisAlignment: CrossAxisAlignment.start,
                                                children: [
                                                  Text(
                                                    'Kirim WhatsApp Selesai ke $customerName',
                                                    style: const TextStyle(
                                                      fontWeight: FontWeight.w800,
                                                      fontSize: 13.5,
                                                      color: Color(0xFF0F172A),
                                                    ),
                                                  ),
                                                  Text(
                                                    sendWa
                                                        ? 'Otomatis kirim pesan konfirmasi cucian selesai'
                                                        : 'Matikan jika tidak ingin mengirim notifikasi',
                                                    style: TextStyle(
                                                      fontSize: 11.5,
                                                      color: sendWa ? const Color(0xFF15803D) : const Color(0xFF64748B),
                                                      fontWeight: FontWeight.w500,
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                            Switch.adaptive(
                                              value: sendWa,
                                              activeThumbColor: const Color(0xFF16A34A),
                                              activeTrackColor: const Color(0xFF86EFAC),
                                              onChanged: (v) => setModalState(() {
                                                sendWa = v;
                                                if (v) userToggledSendWa = true;
                                              }),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),

                                    if (sendWa) ...[
                                      const Divider(height: 1, color: Color(0xFFDCFCE7)),
                                      Padding(
                                        padding: const EdgeInsets.all(16),
                                        child: Column(
                                          crossAxisAlignment: CrossAxisAlignment.start,
                                          children: [
                                            // Manual Phone Input if missing
                                            if (customerPhone.isEmpty) ...[
                                              const Text(
                                                'Nomor WhatsApp belum tercatat. Masukkan nomor:',
                                                style: TextStyle(
                                                  fontSize: 11.5,
                                                  fontWeight: FontWeight.bold,
                                                  color: Color(0xFFD97706),
                                                ),
                                              ),
                                              const SizedBox(height: 6),
                                              TextField(
                                                controller: activePhoneCtrl,
                                                keyboardType: TextInputType.phone,
                                                decoration: InputDecoration(
                                                  labelText: 'Nomor WhatsApp $customerName',
                                                  prefixText: '+62 ',
                                                  prefixStyle: const TextStyle(fontWeight: FontWeight.bold, color: Colors.black),
                                                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                                                  contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                                                  filled: true,
                                                  fillColor: Colors.white,
                                                ),
                                              ),
                                              const SizedBox(height: 12),
                                            ],

                                            // Modern Segmented Option Buttons (Template vs Custom)
                                            Row(
                                              children: [
                                                Expanded(
                                                  child: InkWell(
                                                    onTap: () => setModalState(() {
                                                      isCustomMessage = false;
                                                      msgCtrl.text = defaultTemplate;
                                                    }),
                                                    borderRadius: BorderRadius.circular(10),
                                                    child: Container(
                                                      padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 12),
                                                      decoration: BoxDecoration(
                                                        color: !isCustomMessage ? Colors.white : Colors.transparent,
                                                        borderRadius: BorderRadius.circular(10),
                                                        border: Border.all(
                                                          color: !isCustomMessage ? const Color(0xFF16A34A) : const Color(0xFFCBD5E1),
                                                          width: !isCustomMessage ? 1.5 : 1.0,
                                                        ),
                                                        boxShadow: !isCustomMessage ? [
                                                          BoxShadow(
                                                            color: const Color(0xFF16A34A).withValues(alpha: 0.1),
                                                            blurRadius: 4,
                                                            offset: const Offset(0, 2),
                                                          ),
                                                        ] : null,
                                                      ),
                                                      child: Row(
                                                        mainAxisAlignment: MainAxisAlignment.center,
                                                        children: [
                                                          Icon(
                                                            !isCustomMessage ? Icons.radio_button_checked : Icons.radio_button_off,
                                                            size: 15,
                                                            color: !isCustomMessage ? const Color(0xFF16A34A) : const Color(0xFF94A3B8),
                                                          ),
                                                          const SizedBox(width: 6),
                                                          const Text(
                                                            'Template Standar',
                                                            style: TextStyle(
                                                              fontSize: 12,
                                                              fontWeight: FontWeight.w700,
                                                              color: Color(0xFF0F172A),
                                                            ),
                                                          ),
                                                        ],
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                                const SizedBox(width: 10),
                                                Expanded(
                                                  child: InkWell(
                                                    onTap: () => setModalState(() {
                                                      isCustomMessage = true;
                                                      if (msgCtrl.text == defaultTemplate) {
                                                        msgCtrl.clear();
                                                      }
                                                    }),
                                                    borderRadius: BorderRadius.circular(10),
                                                    child: Container(
                                                      padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 12),
                                                      decoration: BoxDecoration(
                                                        color: isCustomMessage ? Colors.white : Colors.transparent,
                                                        borderRadius: BorderRadius.circular(10),
                                                        border: Border.all(
                                                          color: isCustomMessage ? const Color(0xFF16A34A) : const Color(0xFFCBD5E1),
                                                          width: isCustomMessage ? 1.5 : 1.0,
                                                        ),
                                                        boxShadow: isCustomMessage ? [
                                                          BoxShadow(
                                                            color: const Color(0xFF16A34A).withValues(alpha: 0.1),
                                                            blurRadius: 4,
                                                            offset: const Offset(0, 2),
                                                          ),
                                                        ] : null,
                                                      ),
                                                      child: Row(
                                                        mainAxisAlignment: MainAxisAlignment.center,
                                                        children: [
                                                          Icon(
                                                            isCustomMessage ? Icons.radio_button_checked : Icons.radio_button_off,
                                                            size: 15,
                                                            color: isCustomMessage ? const Color(0xFF16A34A) : const Color(0xFF94A3B8),
                                                          ),
                                                          const SizedBox(width: 6),
                                                          const Text(
                                                            'Pesan Sendiri',
                                                            style: TextStyle(
                                                              fontSize: 12,
                                                              fontWeight: FontWeight.w700,
                                                              color: Color(0xFF0F172A),
                                                            ),
                                                          ),
                                                        ],
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                              ],
                                            ),
                                            const SizedBox(height: 12),

                                            // Always Visible & Directly Editable Message Textbox
                                            Row(
                                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                              children: [
                                                const Row(
                                                  children: [
                                                    Icon(Icons.edit_note_rounded, size: 16, color: Color(0xFF475569)),
                                                    SizedBox(width: 4),
                                                    Text(
                                                      'Teks Pesan (Dapat Diedit Langsung):',
                                                      style: TextStyle(
                                                        fontSize: 11.5,
                                                        fontWeight: FontWeight.w800,
                                                        color: Color(0xFF334155),
                                                      ),
                                                    ),
                                                  ],
                                                ),
                                                if (!isCustomMessage)
                                                  InkWell(
                                                    onTap: () {
                                                      setModalState(() {
                                                        msgCtrl.text = defaultTemplate;
                                                      });
                                                    },
                                                    child: const Padding(
                                                      padding: EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                                                      child: Text(
                                                        'Reset Template',
                                                        style: TextStyle(
                                                          fontSize: 11,
                                                          fontWeight: FontWeight.bold,
                                                          color: Color(0xFF16A34A),
                                                        ),
                                                      ),
                                                    ),
                                                  ),
                                              ],
                                            ),
                                            const SizedBox(height: 6),
                                            TextField(
                                              controller: msgCtrl,
                                              maxLines: 3,
                                              style: const TextStyle(
                                                fontSize: 12.5,
                                                height: 1.4,
                                                color: Color(0xFF0F172A),
                                              ),
                                              decoration: InputDecoration(
                                                hintText: isCustomMessage ? 'Tulis pesan WhatsApp khusus di sini...' : defaultTemplate,
                                                border: OutlineInputBorder(
                                                  borderRadius: BorderRadius.circular(10),
                                                  borderSide: const BorderSide(color: Color(0xFFCBD5E1)),
                                                ),
                                                enabledBorder: OutlineInputBorder(
                                                  borderRadius: BorderRadius.circular(10),
                                                  borderSide: const BorderSide(color: Color(0xFFCBD5E1)),
                                                ),
                                                focusedBorder: OutlineInputBorder(
                                                  borderRadius: BorderRadius.circular(10),
                                                  borderSide: const BorderSide(color: Color(0xFF16A34A), width: 1.5),
                                                ),
                                                filled: true,
                                                fillColor: Colors.white,
                                                contentPadding: const EdgeInsets.all(12),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                              const SizedBox(height: 16),
                            ],

                            // If Replacing with New Customer
                            if (isReplacing) ...[
                              Container(
                                padding: const EdgeInsets.all(14),
                                decoration: BoxDecoration(
                                  color: primaryColor.withValues(alpha: 0.05),
                                  borderRadius: BorderRadius.circular(14),
                                  border: Border.all(
                                    color: primaryColor.withValues(alpha: 0.25),
                                    width: 1.2,
                                  ),
                                ),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Row(
                                      children: [
                                        Icon(Icons.arrow_forward_rounded, size: 16, color: primaryColor),
                                        const SizedBox(width: 6),
                                        Text(
                                          'Alihkan Mesin ke Pelanggan Baru:',
                                          style: TextStyle(
                                            fontWeight: FontWeight.w800,
                                            color: primaryColor,
                                            fontSize: 12.5,
                                          ),
                                        ),
                                      ],
                                    ),
                                    const SizedBox(height: 8),
                                    Row(
                                      children: [
                                        CircleAvatar(
                                          radius: 16,
                                          backgroundColor: primaryColor,
                                          child: Text(
                                            newOrder.customerName.isNotEmpty ? newOrder.customerName[0].toUpperCase() : '?',
                                            style: const TextStyle(
                                              color: Colors.white,
                                              fontWeight: FontWeight.w900,
                                              fontSize: 13,
                                            ),
                                          ),
                                        ),
                                        const SizedBox(width: 10),
                                        Expanded(
                                          child: Column(
                                            crossAxisAlignment: CrossAxisAlignment.start,
                                            children: [
                                              Text(
                                                newOrder.customerName,
                                                style: const TextStyle(
                                                  fontWeight: FontWeight.w900,
                                                  fontSize: 14.5,
                                                  color: Color(0xFF0F172A),
                                                ),
                                              ),
                                              Text(
                                                'Nota #${newOrder.id} • ${newOrder.customerPhone ?? "Belum ada No. WA"}',
                                                style: const TextStyle(
                                                  fontSize: 12,
                                                  color: Color(0xFF64748B),
                                                  fontWeight: FontWeight.w600,
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ],
                                    ),
                                    if (needsPhoneInput) ...[
                                      const SizedBox(height: 12),
                                      const Text(
                                        'Pelanggan baru belum memiliki nomor WA. Masukkan nomor:',
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          fontWeight: FontWeight.bold,
                                          color: Color(0xFF64748B),
                                        ),
                                      ),
                                      const SizedBox(height: 6),
                                      TextField(
                                        controller: newPhoneCtrl,
                                        keyboardType: TextInputType.phone,
                                        decoration: InputDecoration(
                                          labelText: 'Nomor WhatsApp Baru',
                                          hintText: '81234567890',
                                          prefixText: '+62 ',
                                          prefixStyle: const TextStyle(fontWeight: FontWeight.bold, color: Colors.black),
                                          border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                                          contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                                          filled: true,
                                          fillColor: Colors.white,
                                        ),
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

                    // 3. Desktop Footer Action Bar
                    const Divider(height: 1, color: Color(0xFFE2E8F0)),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(24, 16, 24, 20),
                      child: Row(
                        children: [
                          OutlinedButton(
                            onPressed: () {
                              if (actionDialogDone) return;
                              actionDialogDone = true;
                              Navigator.pop(ctx);
                            },
                            style: OutlinedButton.styleFrom(
                              foregroundColor: const Color(0xFF64748B),
                              side: const BorderSide(color: Color(0xFFCBD5E1)),
                              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(12),
                              ),
                            ),
                            child: const Text(
                              'Batal',
                              style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13),
                            ),
                          ),
                          const Spacer(),
                          ElevatedButton(
                            onPressed: () async {
                              if (actionDialogDone) return;
                              final service = MachineStatusService.instance;
                              final int machineId = machine.id ?? 0;
                              final String? replaceOrderKey = isReplacing
                                  ? (capturedSelectedKey ??
                                      (newOrder.id != null
                                          ? '${newOrder.id}_replace'
                                          : null))
                                  : null;

                              if (!service.tryAcquireOperationLocks(
                                machineId,
                                orderKey: replaceOrderKey,
                              )) {
                                Globals.showWarningSnackBar(
                                  'Mesin ${machine.name} atau pesanan ini sedang diproses, mohon tunggu...',
                                );
                                return;
                              }

                              actionDialogDone = true;
                              if (isReplacing &&
                                  mounted &&
                                  capturedSelectedKey != null &&
                                  _selectedOrderItem?['key']?.toString() == capturedSelectedKey) {
                                setState(() {
                                  _selectedOrderItem = null;
                                });
                              }
                              Navigator.pop(ctx); // Close dialog

                              try {
                                String activePhone = customerPhone;
                                if (activePhoneCtrl.text.trim().isNotEmpty) {
                                  final formattedActive = DatabaseHelper.formatPhoneForStorage(
                                    activePhoneCtrl.text.trim(),
                                  );
                                  if (DatabaseHelper.normalizePhone(formattedActive).isNotEmpty) {
                                    activePhone = formattedActive;
                                  }
                                }

                                final String messageToSend = msgCtrl.text.trim();
                                final bool isEditedCustom = isCustomMessage ||
                                    (messageToSend.isNotEmpty && messageToSend != defaultTemplate.trim());
                                final String? customMsg = (sendWa && isEditedCustom && messageToSend.isNotEmpty)
                                    ? messageToSend
                                    : null;
                                final bool forceSendWa = sendWa && userToggledSendWa;

                                if (isReplacing) {
                                  Order orderToAssign = newOrder;
                                  String finalPhone = newOrder.customerPhone ?? '';
                                  if (needsPhoneInput && newPhoneCtrl.text.trim().isNotEmpty && newOrder.id != null) {
                                    final savedPhone = await _db.updateOrderCustomerPhone(
                                      newOrder.id!,
                                      newPhoneCtrl.text.trim(),
                                    );
                                    if (savedPhone.isNotEmpty) {
                                      finalPhone = savedPhone;
                                      orderToAssign = newOrder.copyWith(customerPhone: finalPhone);
                                    }
                                  }

                                  final liveBeforeReplace = _findMachineStateEntry(service, machine.name) ?? entry;
                                  final liveSnapMap = liveBeforeReplace is Map
                                      ? Map<String, dynamic>.from(liveBeforeReplace)
                                      : null;
                                  final bool wasAlreadyRunningLive =
                                      MachineStatusService.isSnapshotRunningLiveCycle(liveSnapMap);
                                  final bool isExplicitManual = (machine.url.trim() == '-' || machine.url.trim().isEmpty) &&
                                      (machine.externalId ?? '').trim().isEmpty &&
                                      !machine.provider.trim().toLowerCase().contains('thinq');
                                  final bool isOfflineOrManual = isExplicitManual ||
                                      machine.key.trim().toLowerCase() == 'manual' ||
                                      state == 'OFFLINE' ||
                                      service.isThinqKnownOffline ||
                                      (liveBeforeReplace is Map && liveBeforeReplace['is_offline'] == true);

                                  final res = await _executeWithQuotaReservation(
                                    machine: machine,
                                    order: orderToAssign,
                                    serviceCategory: 'cuci',
                                    backendAction: () => service.replaceCustomer(
                                      entityId: machine.name,
                                      newCustomerName: orderToAssign.customerName,
                                      newCustomerPhone: finalPhone.isNotEmpty ? finalPhone : null,
                                      newOrderId: orderToAssign.id,
                                      sendWaToPrevious: sendWa,
                                      waMessage: customMsg,
                                      previousCustomerPhone: activePhone.isNotEmpty ? activePhone : null,
                                      forceSendWa: forceSendWa,
                                      durationMinutes: isOfflineOrManual ? 0 : 5,
                                    ),
                                  );

                                  if (res['success'] == true) {
                                    if (!isOfflineOrManual && !wasAlreadyRunningLive) {
                                      service.registerActiveBooking(
                                        machineName: machine.name,
                                        machineId: machineId,
                                        customerName: orderToAssign.customerName,
                                        orderId: orderToAssign.id,
                                      );
                                      service.setBookingPriority(machine.name, durationSeconds: 300);
                                    }
                                    Globals.showSuccessSnackBar(
                                      'Mesin cuci ${machine.name} berhasil diganti ke ${orderToAssign.customerName}!',
                                    );
                                  } else if (res['quota_rejected'] == true) {
                                    Globals.showErrorSnackBar(
                                      res['error']?.toString() ??
                                          'Kuota cuci untuk ${orderToAssign.customerName} sudah habis.',
                                    );
                                  } else {
                                    Globals.showErrorSnackBar(
                                      'Gagal mengganti pelanggan di server IoT (${res['error']}). Pesanan dikembalikan ke antrean.',
                                    );
                                  }
                                } else {
                                  final res = await service.finishAndNotify(
                                    entityId: machine.name,
                                    sendWa: sendWa,
                                    waMessage: customMsg,
                                    customerPhone: activePhone.isNotEmpty ? activePhone : null,
                                    forceSendWa: forceSendWa,
                                  );
                                  if (res['success'] == true) {
                                    Globals.showSuccessSnackBar(
                                      'Mesin cuci ${machine.name} berhasil diselesaikan!',
                                    );
                                  } else {
                                    Globals.showErrorSnackBar('Info IoT: ${res['error']}');
                                  }
                                }
                              } catch (e) {
                                Globals.showErrorSnackBar('Error: $e');
                              } finally {
                                service.releaseOperationLocks(
                                  machineId,
                                  orderKey: replaceOrderKey,
                                );
                                if (mounted) setState(() {});
                              }
                            },
                            style: ElevatedButton.styleFrom(
                              backgroundColor: isReplacing
                                  ? primaryColor
                                  : (sendWa ? const Color(0xFF059669) : primaryColor),
                              foregroundColor: Colors.white,
                              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 14),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(12),
                              ),
                              elevation: 2,
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  isReplacing
                                      ? Icons.swap_horiz_rounded
                                      : (sendWa ? Icons.send_rounded : Icons.check_circle_rounded),
                                  size: 17,
                                  color: Colors.white,
                                ),
                                const SizedBox(width: 8),
                                Text(
                                  isReplacing
                                      ? (sendWa ? 'Ganti & Kirim WA' : 'Ganti Pelanggan')
                                      : (sendWa ? 'Selesaikan & Kirim WA' : 'Selesaikan Mesin'),
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontWeight: FontWeight.w800,
                                    fontSize: 13.5,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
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

  Future<void> _startMonitoring({
    required MachineModel machine,
    required String name,
    required String phone,
    Order? order,
    String? orderKey,
  }) async {
    final service = MachineStatusService.instance;
    final int machineId = machine.id ?? 0;
    final String effectiveOrderKey = (orderKey != null && orderKey.isNotEmpty)
        ? orderKey
        : (order?.id != null ? '${order!.id}_0' : '');

    if (!service.tryAcquireOperationLocks(
      machineId,
      orderKey: effectiveOrderKey,
    )) {
      Globals.showWarningSnackBar(
        'Mesin ${machine.name} atau pesanan ini sedang diproses, mohon tunggu...',
      );
      return;
    }

    try {
      final curEntry = _findMachineStateEntry(service, machine.name);
      final curSnapMap = curEntry is Map ? Map<String, dynamic>.from(curEntry) : null;
      final bool wasAlreadyRunningLive = MachineStatusService.isSnapshotRunningLiveCycle(curSnapMap);
      final curState = (curEntry is Map ? (curEntry['state'] ?? '') : '').toString().toUpperCase();
      final bool isExplicitManual = (machine.url.trim() == '-' || machine.url.trim().isEmpty) &&
          (machine.externalId ?? '').trim().isEmpty &&
          !machine.provider.trim().toLowerCase().contains('thinq');
      final bool isOfflineOrManual = isExplicitManual ||
          machine.key.trim().toLowerCase() == 'manual' ||
          curState == 'OFFLINE' ||
          service.isThinqKnownOffline ||
          (curEntry is Map && curEntry['is_offline'] == true);

      final custDisplayName = name.isNotEmpty ? name : 'Pelanggan';
      final res = await _executeWithQuotaReservation(
        machine: machine,
        order: order,
        serviceCategory: 'cuci',
        backendAction: () => service.startMachineMonitoring(
          entityId: machine.name,
          customerName: custDisplayName,
          customerPhone: phone.isNotEmpty ? phone : null,
          orderId: order?.id,
          durationMinutes: isOfflineOrManual ? 0 : 5,
        ),
      );

      if (res['success'] == true) {
        if (!isOfflineOrManual && !wasAlreadyRunningLive) {
          service.registerActiveBooking(
            machineName: machine.name,
            machineId: machineId,
            customerName: custDisplayName,
            orderId: order?.id,
          );
          service.setBookingPriority(machine.name, durationSeconds: 300);
        }
        Globals.showSuccessSnackBar(
          'Mesin ${machine.name} berhasil dinyalakan & dipantau!',
        );
        await NotificationService.instance.showNotification(
          title: 'Mesin ${machine.name}',
          body: 'Berhasil dinyalakan & dipantau',
        );
      } else if (res['quota_rejected'] == true) {
        Globals.showErrorSnackBar(
          res['error']?.toString() ??
              'Kuota cuci untuk pesanan ini sudah habis.',
        );
      } else {
        Globals.showErrorSnackBar(
          'Gagal menyalakan mesin di server IoT (${res['error']}). Pesanan dikembalikan ke antrean.',
        );
      }
    } catch (e) {
      Globals.showErrorSnackBar('Koneksi IoT error: $e');
    } finally {
      service.releaseOperationLocks(
        machineId,
        orderKey: effectiveOrderKey,
      );
      if (mounted) setState(() {});
    }
  }

  Future<void> _confirmAndAssign(
    Map<String, dynamic> item,
    int machineId,
    String machineName,
  ) async {
    if (_isOpeningDialog) return;
    _isOpeningDialog = true;
    try {
      await _confirmAndAssignInner(item, machineId, machineName);
    } finally {
      _isOpeningDialog = false;
    }
  }

  Future<void> _confirmAndAssignInner(
    Map<String, dynamic> item,
    int machineId,
    String machineName,
  ) async {
    if (_isLoading) {
      Globals.showWarningSnackBar('Sedang memuat data antrean dan status mesin, mohon tunggu sebentar...');
      return;
    }

    final Order order = item['order'];
    final machine = _machines.firstWhere(
      (m) => (m.id ?? 0) == machineId,
      orElse: () => MachineModel(
        id: machineId,
        name: machineName,
        url: '',
        key: '',
        createdAt: DateTime.now(),
      ),
    );

    final int selCycleIdx = (item['cycle_index'] as int?) ?? 0;
    final int selTotalCycles = (item['total_cycles'] as int?) ?? 1;
    final String selTubNote = (item['tub_note'] ?? '').toString();
    final String cycleInfo = selTotalCycles > 1
        ? ' (Tabung ${selCycleIdx + 1}/$selTotalCycles${selTubNote.isNotEmpty ? " • ⚖️ $selTubNote" : ""})'
        : (selTubNote.isNotEmpty ? ' (⚖️ $selTubNote)' : '');

    // Auto-detect service type from order
    bool hasCuci = false;
    bool hasKering = false;
    bool hasGosok = false;
    for (var it in order.items) {
      final name = it.itemName.toLowerCase();
      final mType = (it.machineType ?? '').toLowerCase();
      if (mType == 'paket_cuci_kering') {
        hasCuci = true;
        hasKering = true;
      }
      if (mType == 'cuci' || name.contains('cuci') || name.contains('wash')) hasCuci = true;
      if (mType == 'pengering' || name.contains('kering') || name.contains('dry')) hasKering = true;
      if (mType == 'gosok' || mType == 'iron' || name.contains('gosok') || name.contains('setrika') || name.contains('lipat')) hasGosok = true;
    }

    String defaultService = 'Cuci Kering';
    if (hasCuci && hasKering && hasGosok) {
      defaultService = 'Cuci Kering Lipat';
    } else if (hasCuci && hasKering) {
      defaultService = 'Cuci Kering';
    } else if (hasCuci) {
      defaultService = 'Cuci Saja';
    } else if (hasKering) {
      defaultService = 'Kering Saja';
    }

    bool printLabel = false;
    String selectedService = defaultService;
    final TextEditingController labelMachineCtrl = TextEditingController(text: machineName);
    final TextEditingController labelCustomerCtrl = TextEditingController(text: order.customerName);
    final TextEditingController labelNoteCtrl = TextEditingController(text: selTubNote);
    final TextEditingController customServiceCtrl = TextEditingController();

    final List<String> serviceOptions = [
      'Cuci Kering',
      'Cuci Saja',
      'Cuci Kering Lipat',
      'Kering Saja',
      'Setrika',
      'Lainnya (Ketik Custom)',
    ];
    if (!serviceOptions.contains(selectedService)) {
      selectedService = 'Lainnya (Ketik Custom)';
      customServiceCtrl.text = defaultService;
    }

    bool assignDialogPopped = false;
    final bool? confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (dialogCtx, setModalState) {
            final now = DateTime.now();
            final dateStr = '${now.day} ${['Jan','Feb','Mar','Apr','Mei','Jun','Jul','Agu','Sep','Okt','Nov','Des'][now.month - 1]}';
            final String effectiveService = selectedService == 'Lainnya (Ketik Custom)'
                ? (customServiceCtrl.text.trim().isNotEmpty ? customServiceCtrl.text.trim() : 'Cuci Kering')
                : selectedService;

            return Dialog(
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
              elevation: 20,
              backgroundColor: Colors.white,
              child: Container(
                width: printLabel ? 540 : 460,
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // Header
                    Row(
                      children: [
                        Container(
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(
                            color: primaryColor.withValues(alpha: 0.1),
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Icon(Icons.local_laundry_service_rounded, color: primaryColor, size: 24),
                        ),
                        const SizedBox(width: 14),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Text(
                                'Konfirmasi Pemakaian Mesin',
                                style: TextStyle(fontWeight: FontWeight.w900, fontSize: 17, color: Color(0xFF0F172A)),
                              ),
                              Text(
                                '$machineName • ${order.customerName}$cycleInfo',
                                style: const TextStyle(fontSize: 12.5, color: Color(0xFF64748B), fontWeight: FontWeight.w600),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    const Divider(height: 1, color: Color(0xFFE2E8F0)),
                    const SizedBox(height: 14),

                    // Label Print Toggle Switch Card
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                      decoration: BoxDecoration(
                        color: printLabel ? const Color(0xFFEFF6FF) : const Color(0xFFF8FAFC),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(
                          color: printLabel ? const Color(0xFF93C5FD) : const Color(0xFFE2E8F0),
                          width: printLabel ? 1.5 : 1.0,
                        ),
                      ),
                      child: Row(
                        children: [
                          Container(
                            padding: const EdgeInsets.all(7),
                            decoration: BoxDecoration(
                              color: printLabel ? StyleConstants.primaryColor : const Color(0xFFCBD5E1),
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: const Icon(Icons.label_important_rounded, size: 16, color: Colors.white),
                          ),
                          const SizedBox(width: 12),
                          const Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'Cetak Label Mesin)',
                                  style: TextStyle(fontWeight: FontWeight.w800, fontSize: 13, color: Color(0xFF0F172A)),
                                ),
                                Text(
                                  'Cetak tiket tempel pakaian saat mesin dinyalakan',
                                  style: TextStyle(fontSize: 11, color: Color(0xFF64748B)),
                                ),
                              ],
                            ),
                          ),
                          Switch.adaptive(
                            value: printLabel,
                            activeThumbColor: StyleConstants.primaryColor,
                            onChanged: (val) => setModalState(() => printLabel = val),
                          ),
                        ],
                      ),
                    ),

                    // Expanded Label Customizer & Visual Preview
                    if (printLabel) ...[
                      const SizedBox(height: 14),
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          // Left Form Inputs
                          Expanded(
                            flex: 52,
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text('JENIS LAYANAN:', style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w900, color: Color(0xFF475569))),
                                const SizedBox(height: 4),
                                Container(
                                  height: 36,
                                  decoration: BoxDecoration(
                                    color: const Color(0xFFF8FAFC),
                                    borderRadius: BorderRadius.circular(8),
                                    border: Border.all(color: const Color(0xFFCBD5E1)),
                                  ),
                                  padding: const EdgeInsets.symmetric(horizontal: 8),
                                  child: DropdownButtonHideUnderline(
                                    child: DropdownButton<String>(
                                      value: selectedService,
                                      isExpanded: true,
                                      style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: Color(0xFF0F172A)),
                                      items: serviceOptions.map((opt) => DropdownMenuItem(value: opt, child: Text(opt))).toList(),
                                      onChanged: (val) {
                                        if (val != null) setModalState(() => selectedService = val);
                                      },
                                    ),
                                  ),
                                ),
                                if (selectedService == 'Lainnya (Ketik Custom)') ...[
                                  const SizedBox(height: 6),
                                  Container(
                                    height: 34,
                                    decoration: BoxDecoration(
                                      color: Colors.white,
                                      borderRadius: BorderRadius.circular(8),
                                      border: Border.all(color: StyleConstants.primaryColor),
                                    ),
                                    padding: const EdgeInsets.symmetric(horizontal: 8),
                                    child: TextField(
                                      controller: customServiceCtrl,
                                      style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w800),
                                      decoration: const InputDecoration(border: InputBorder.none, isDense: true, contentPadding: EdgeInsets.symmetric(vertical: 8), hintText: 'Nama layanan custom...'),
                                      onChanged: (_) => setModalState(() {}),
                                    ),
                                  ),
                                ],
                                const SizedBox(height: 10),

                                const Text('NAMA MESIN:', style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w900, color: Color(0xFF475569))),
                                const SizedBox(height: 4),
                                Container(
                                  height: 36,
                                  decoration: BoxDecoration(
                                    color: const Color(0xFFF8FAFC),
                                    borderRadius: BorderRadius.circular(8),
                                    border: Border.all(color: const Color(0xFFCBD5E1)),
                                  ),
                                  padding: const EdgeInsets.symmetric(horizontal: 8),
                                  child: TextField(
                                    controller: labelMachineCtrl,
                                    style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w800),
                                    decoration: const InputDecoration(border: InputBorder.none, isDense: true, contentPadding: EdgeInsets.symmetric(vertical: 8)),
                                    onChanged: (_) => setModalState(() {}),
                                  ),
                                ),
                                const SizedBox(height: 10),

                                const Text('NAMA PELANGGAN:', style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w900, color: Color(0xFF475569))),
                                const SizedBox(height: 4),
                                Container(
                                  height: 36,
                                  decoration: BoxDecoration(
                                    color: const Color(0xFFF8FAFC),
                                    borderRadius: BorderRadius.circular(8),
                                    border: Border.all(color: const Color(0xFFCBD5E1)),
                                  ),
                                  padding: const EdgeInsets.symmetric(horizontal: 8),
                                  child: TextField(
                                    controller: labelCustomerCtrl,
                                    style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w800),
                                    decoration: const InputDecoration(border: InputBorder.none, isDense: true, contentPadding: EdgeInsets.symmetric(vertical: 8)),
                                    onChanged: (_) => setModalState(() {}),
                                  ),
                                ),
                                const SizedBox(height: 10),

                                const Text('CATATAN (OPSIONAL):', style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w900, color: Color(0xFF475569))),
                                const SizedBox(height: 4),
                                Container(
                                  height: 36,
                                  decoration: BoxDecoration(
                                    color: const Color(0xFFF8FAFC),
                                    borderRadius: BorderRadius.circular(8),
                                    border: Border.all(color: const Color(0xFFCBD5E1)),
                                  ),
                                  padding: const EdgeInsets.symmetric(horizontal: 8),
                                  child: TextField(
                                    controller: labelNoteCtrl,
                                    style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
                                    decoration: const InputDecoration(
                                      border: InputBorder.none,
                                      isDense: true,
                                      contentPadding: EdgeInsets.symmetric(vertical: 8),
                                      hintText: 'Misal: Pisah luntur / Jangan dicampur...',
                                    ),
                                    onChanged: (_) => setModalState(() {}),
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 14),

                          // Right Label Preview (Exact User Ticket Outline)
                          Expanded(
                            flex: 48,
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text('PREVIEW TIKET:', style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w900, color: StyleConstants.textMuted)),
                                const SizedBox(height: 4),
                                Container(
                                  width: double.infinity,
                                  padding: const EdgeInsets.all(10),
                                  decoration: BoxDecoration(
                                    color: Colors.white,
                                    borderRadius: BorderRadius.circular(8),
                                    border: Border.all(color: Colors.black, width: 2.5),
                                    boxShadow: [
                                      BoxShadow(color: Colors.black.withValues(alpha: 0.06), blurRadius: 6, offset: const Offset(0, 2)),
                                    ],
                                  ),
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.stretch,
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Text(
                                        labelMachineCtrl.text.isNotEmpty ? labelMachineCtrl.text : machineName,
                                        style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 11, color: Colors.black),
                                      ),
                                      const SizedBox(height: 12),
                                      Center(
                                        child: Text(
                                          labelCustomerCtrl.text.isNotEmpty ? labelCustomerCtrl.text.toUpperCase() : 'NAMA PELANGGAN',
                                          style: TextStyle(
                                            fontWeight: FontWeight.w900,
                                            fontSize: 16,
                                            color: labelCustomerCtrl.text.isNotEmpty ? Colors.black : Colors.grey[400],
                                            letterSpacing: 0.5,
                                          ),
                                          textAlign: TextAlign.center,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                      ),
                                      const SizedBox(height: 2),
                                      Center(
                                        child: Container(width: 110, height: 2.5, color: Colors.black),
                                      ),
                                      const SizedBox(height: 6),
                                      Center(
                                        child: Text(
                                          effectiveService,
                                          style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 13, color: Colors.black),
                                          textAlign: TextAlign.center,
                                        ),
                                      ),
                                      if (labelNoteCtrl.text.trim().isNotEmpty) ...[
                                        const SizedBox(height: 5),
                                        Center(
                                          child: Text(
                                            'Catatan: ${labelNoteCtrl.text.trim()}',
                                            style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 10.5, fontStyle: FontStyle.italic, color: Colors.black),
                                            textAlign: TextAlign.center,
                                            maxLines: 2,
                                            overflow: TextOverflow.ellipsis,
                                          ),
                                        ),
                                      ],
                                      const SizedBox(height: 14),
                                      Align(
                                        alignment: Alignment.bottomRight,
                                        child: Text(
                                          dateStr,
                                          style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 11, color: Colors.black),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ],
                    const SizedBox(height: 20),

                    // Actions
                    Row(
                      children: [
                        Expanded(
                          child: OutlinedButton(
                            onPressed: () {
                              if (assignDialogPopped) return;
                              assignDialogPopped = true;
                              Navigator.pop(ctx, false);
                            },
                            style: OutlinedButton.styleFrom(
                              padding: const EdgeInsets.symmetric(vertical: 12),
                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                              side: const BorderSide(color: Color(0xFFCBD5E1)),
                            ),
                            child: const Text('Batal', style: TextStyle(fontWeight: FontWeight.w700, color: Color(0xFF64748B))),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          flex: 2,
                          child: ElevatedButton.icon(
                            onPressed: () {
                              if (assignDialogPopped) return;
                              assignDialogPopped = true;
                              Navigator.pop(ctx, true);
                            },
                            icon: Icon(printLabel ? Icons.print_rounded : Icons.play_arrow_rounded, size: 18),
                            label: Text(
                              printLabel ? 'Mulai & Cetak Label' : 'Ya, Mulai Mesin',
                              style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 13),
                            ),
                            style: ElevatedButton.styleFrom(
                              backgroundColor: primaryColor,
                              foregroundColor: Colors.white,
                              padding: const EdgeInsets.symmetric(vertical: 12),
                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                              elevation: 1,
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

    if (confirm != true) return;

    final service = MachineStatusService.instance;
    final String orderKey = (item['key'] ?? '${order.id ?? 0}_0').toString();
    if (service.isActivating(machineId) || service.isOrderProcessing(orderKey)) {
      Globals.showWarningSnackBar(
        'Mesin atau pesanan ini sedang diproses, mohon tunggu...',
      );
      return;
    }

    // Clear selection immediately
    setState(() {
      _selectedOrderItem = null;
    });

    // If print label was requested, execute print job directly
    if (printLabel) {
      final String effectiveService = selectedService == 'Lainnya (Ketik Custom)'
          ? (customServiceCtrl.text.trim().isNotEmpty ? customServiceCtrl.text.trim() : 'Cuci Kering')
          : selectedService;
      PrinterService.printMachineLabel(
        machineName: labelMachineCtrl.text.trim().isNotEmpty ? labelMachineCtrl.text.trim() : machineName,
        customerName: labelCustomerCtrl.text.trim().isNotEmpty ? labelCustomerCtrl.text.trim() : order.customerName,
        serviceType: effectiveService,
        date: DateTime.now(),
        note: labelNoteCtrl.text.trim().isNotEmpty ? labelNoteCtrl.text.trim() : null,
      ).then((printed) {
        if (printed) {
          Globals.showSuccessSnackBar('Label mesin berhasil dicetak ke printer thermal.');
        } else {
          Globals.showWarningSnackBar('Label mesin gagal dicetak. Periksa koneksi printer thermal.');
        }
      }).catchError((err) {
        Globals.showWarningSnackBar('Label mesin gagal dicetak: $err');
      });
    }

    // Call start monitoring via Python API in the background
    _startMonitoring(
      machine: machine,
      name: order.customerName,
      phone: order.customerPhone ?? '',
      order: order,
      orderKey: orderKey,
    );
  }

  /// Atomically reserves washer quota before calling [backendAction], verifies
  /// server state after timeouts to avoid split-brain, and confirms or cancels
  /// the reserved usage by row ID.
  Future<Map<String, dynamic>> _executeWithQuotaReservation({
    required MachineModel machine,
    required Order? order,
    required String serviceCategory,
    required Future<Map<String, dynamic>> Function() backendAction,
  }) async {
    final service = MachineStatusService.instance;
    final int machineId = machine.id ?? 0;
    int? reservedHistoryId;
    int remainingAfter = 0;

    if (order?.id != null) {
      final reserveRes = await _db.reserveMachineUsageWithQuotaCheck(
        orderId: order!.id!,
        machineId: machineId,
        machineName: machine.name,
        customerName: order.customerName,
        serviceCategory: serviceCategory,
        startedAt: DateTime.now(),
      );
      if (reserveRes['ok'] != true) {
        if (mounted) await _loadActiveOrders(showLoading: false);
        return {
          'success': false,
          'quota_rejected': true,
          'error': reserveRes['error'] ?? 'Kuota mesin sudah habis.',
        };
      }
      reservedHistoryId = reserveRes['historyId'] as int;
      remainingAfter = (reserveRes['remainingAfter'] as int?) ?? 0;
    }

    Future<void> confirmIfReserved() async {
      if (reservedHistoryId != null && order?.id != null) {
        await _db.confirmReservedUsage(
          historyId: reservedHistoryId,
          orderId: order!.id!,
          machineId: machineId,
          startedAt: DateTime.now(),
          remainingAfter: remainingAfter,
        );
        if (mounted) await _loadActiveOrders(showLoading: false);
      }
    }

    Future<void> cancelIfReserved(String reason) async {
      if (reservedHistoryId != null) {
        await _db.cancelUsageById(
          historyId: reservedHistoryId,
          reason: reason,
        );
        if (mounted) await _loadActiveOrders(showLoading: false);
      }
    }

    try {
      final res = await backendAction();
      bool confirmed = res['success'] == true;
      final String msgLower = (res['message'] ?? '').toString().trim().toLowerCase();
      final bool isDuplicateIdempotent =
          confirmed && (msgLower == 'already_started' || msgLower == 'already_replaced');
      if (!confirmed && res['timed_out'] == true) {
        confirmed = await service.verifyMachineOrderActiveOnServer(
          machine.name,
          orderId: order?.id,
          customerName: order?.customerName,
        );
      }

      if (isDuplicateIdempotent) {
        // Backend confirmed the previous request already started/replaced this exact order —
        // cancel the redundant second 'Sended' reservation so quota is NEVER double-deducted!
        await cancelIfReserved('Duplikat retry ($msgLower) — kuota tidak dipotong ulang');
        return {'success': true, 'message': res['message'] ?? 'OK'};
      } else if (confirmed) {
        await confirmIfReserved();
        return {'success': true, 'message': res['message'] ?? 'OK'};
      } else {
        await cancelIfReserved(
          'Dibatalkan karena gagal IoT (${res['error'] ?? 'Unknown'})',
        );
        return {
          'success': false,
          'error': res['error'] ?? 'Gagal menghubungi server IoT',
        };
      }
    } catch (e) {
      if (MachineStatusService.isTimeoutOrTransportError(e)) {
        final activeOnServer = await service.verifyMachineOrderActiveOnServer(
          machine.name,
          orderId: order?.id,
          customerName: order?.customerName,
        );
        if (activeOnServer) {
          await confirmIfReserved();
          return {'success': true, 'message': 'Confirmed after timeout'};
        }
      }
      await cancelIfReserved('Dibatalkan karena error koneksi: $e');
      return {'success': false, 'error': e.toString()};
    }
  }

  DateTime _parseOrderDate(dynamic val) {
    if (val == null) return DateTime.fromMillisecondsSinceEpoch(0);
    if (val is DateTime) return val;
    if (val is String) {
      try {
        return DateTime.parse(val);
      } catch (_) {
        return DateTime.fromMillisecondsSinceEpoch(0);
      }
    }
    return DateTime.fromMillisecondsSinceEpoch(0);
  }

  String _formatDateTime(DateTime dateTime) {
    return '${dateTime.day.toString().padLeft(2, '0')}/${dateTime.month.toString().padLeft(2, '0')} • ${dateTime.hour.toString().padLeft(2, '0')}:${dateTime.minute.toString().padLeft(2, '0')}';
  }
}
