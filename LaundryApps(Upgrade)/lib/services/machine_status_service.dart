import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'backend_services_manager.dart';

class MachineStatusService {
  MachineStatusService._init();
  static final MachineStatusService instance = MachineStatusService._init();

  Timer? _timer;
  Timer? _tickerTimer;
  final Map<String, int> _targetEndEpochs = {};
  String _baseUrl = 'http://127.0.0.1:5001/';
  String _dashboardUrl = 'http://127.0.0.1:5001';
  final Map<String, dynamic> _states = {};
  final ValueNotifier<int> _notifier = ValueNotifier<int>(0);
  bool _hasFetchedOnce = false;
  bool _lastFetchFailed = false;
  int _consecutiveFetchFailures = 0;
  final Set<int> _activatingIds = {};
  final Set<String> _processingOrderKeys = {};
  final Set<String> _failedOrderKeys = {};
  final Map<String, int> _bookingPriorityEndEpochs = {};
  final Map<String, Map<String, dynamic>> _activeBookings = {};
  final Map<String, int> _optimisticGuardUntil = {};
  int _mutationEpoch = 0;
  String _lastLoggedActiveState = '';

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
    'error_occurred',
    'fault',
    'diagnosis',
    'stop',
    'offline',
    'offline (terputus)',
    'relay on',
    'power off',
    'power_off',
  };

  static bool isEntryRunning(Map entry) {
    if (entry['is_completed'] == true) return false;
    final st = (entry['state'] ?? 'Ready').toString().trim().toUpperCase();
    final rs = (entry['run_state'] ?? 'Idle').toString().trim().toLowerCase();
    if (rs.contains('pause') || st.contains('PAUSE')) return false;
    if (rs.contains('booking') || st.contains('BOOKING')) return false;
    if (_nonRunningRunStates.contains(rs)) {
      return st == 'RUNNING' || st == 'RUN';
    }
    return st == 'RUNNING' || st == 'RUN' || rs.isNotEmpty;
  }

  static String canonicalKey(String machineName) {
    return machineName
        .trim()
        .toLowerCase()
        .replaceFirst(RegExp(r'^sensor\.'), '')
        .replaceAll(' ', '_');
  }

  /// Rewrites `localhost` and legacy `azima.local` hosts to explicit IPv4 `127.0.0.1`,
  /// adds missing `http://` scheme, strips trailing `/api`, and ensures trailing `/`
  /// so Windows never wastes 1-2s per HTTP call attempting IPv6 `::1` first.
  static String normalizeLocalBackendUrl(String url) {
    var trimmed = url.trim();
    if (trimmed.isEmpty) return 'http://127.0.0.1:5001/';
    if (!RegExp(r'^https?://', caseSensitive: false).hasMatch(trimmed)) {
      trimmed = 'http://$trimmed';
    }
    try {
      var uri = Uri.parse(trimmed);
      final hostLow = uri.host.toLowerCase();
      if (hostLow == 'localhost' || hostLow == 'azima.local') {
        uri = uri.replace(host: '127.0.0.1');
      }
      var path = uri.path;
      if (RegExp(r'^/api/?$', caseSensitive: false).hasMatch(path)) {
        path = '/';
      } else if (!path.endsWith('/')) {
        path = '$path/';
      }
      return uri.replace(path: path).toString();
    } catch (_) {
      final replaced = trimmed
          .replaceAll(RegExp(r'localhost', caseSensitive: false), '127.0.0.1')
          .replaceAll(RegExp(r'azima\.local', caseSensitive: false), '127.0.0.1');
      return replaced.endsWith('/') ? replaced : '$replaced/';
    }
  }

  Map<String, Map<String, dynamic>> get activeBookings =>
      Map.unmodifiable(_activeBookings);

  void registerActiveBooking({
    required String machineName,
    required int machineId,
    required String customerName,
    int? orderId,
  }) {
    final key = canonicalKey(machineName);
    if (key.isEmpty) return;
    _activeBookings[key] = {
      'machineName': machineName,
      'machineId': machineId,
      'customerName': customerName,
      'orderId': orderId,
      'createdAt': DateTime.now().millisecondsSinceEpoch,
    };
  }

  void clearActiveBooking(String machineName) {
    final key = canonicalKey(machineName);
    if (key.isEmpty) return;
    _activeBookings.remove(key);
  }

  @visibleForTesting
  void resetForTesting() {
    _states.clear();
    _targetEndEpochs.clear();
    _bookingPriorityEndEpochs.clear();
    _activeBookings.clear();
    _optimisticGuardUntil.clear();
    _activatingIds.clear();
    _processingOrderKeys.clear();
    _failedOrderKeys.clear();
    _mutationEpoch = 0;
    _hasFetchedOnce = false;
    _lastFetchFailed = false;
    _consecutiveFetchFailures = 0;
    _hasConnectivityChecked = false;
    _consecutiveConnectivityFailures = 0;
    _internetOk = false;
    _thinqOk = false;
    _bardiOk = false;
    _waOk = false;
  }

  @visibleForTesting
  void setConnectivityForTesting({
    bool checked = true,
    bool internetOk = true,
    bool thinqOk = true,
    bool bardiOk = true,
    bool waOk = true,
  }) {
    _hasConnectivityChecked = checked;
    _internetOk = internetOk;
    _thinqOk = thinqOk;
    _bardiOk = bardiOk;
    _waOk = waOk;
  }

  @visibleForTesting
  int get currentMutationEpochForTesting => _mutationEpoch;

  @visibleForTesting
  void setUrlsForTesting(String url) {
    final trimmed = url.trim().replaceAll(RegExp(r'/+$'), '');
    _baseUrl = '$trimmed/';
    _dashboardUrl = trimmed;
  }

  @visibleForTesting
  void applyFetchedDataForTesting(Map<String, dynamic> data, {int? fetchEpoch}) {
    _applyFetchedData(data, fetchEpoch: fetchEpoch);
    _notifier.value++;
  }

  /// Unified case-insensitive & canonical lookup for a machine's latest state map.
  Map<String, dynamic>? getMachineStateEntry(String machineName) {
    final trimmed = machineName.trim();
    if (trimmed.isEmpty) return null;
    final canon = canonicalKey(trimmed);
    final rawName = trimmed.replaceFirst(RegExp(r'^sensor\.', caseSensitive: false), '');
    final underscoreName = rawName.replaceAll(' ', '_');
    final spaceName = rawName.replaceAll('_', ' ');
    final direct = _states[underscoreName] ??
        _states[spaceName] ??
        _states[trimmed] ??
        _states['sensor.$underscoreName'] ??
        _states[canon] ??
        _states['sensor.$canon'];
    if (direct is Map) {
      return Map<String, dynamic>.from(direct);
    }
    for (final entry in _states.entries) {
      if (canonicalKey(entry.key) == canon && entry.value is Map) {
        return Map<String, dynamic>.from(entry.value as Map);
      }
    }
    return null;
  }

  void setBookingPriority(String machineName, {int durationSeconds = 300}) {
    final canon = canonicalKey(machineName);
    if (canon.isEmpty) return;
    final space = canon.replaceAll('_', ' ');
    final end = DateTime.now().millisecondsSinceEpoch + (durationSeconds * 1000);
    _bookingPriorityEndEpochs[machineName.trim().toLowerCase()] = end;
    _bookingPriorityEndEpochs[canon] = end;
    _bookingPriorityEndEpochs[space] = end;
    _bookingPriorityEndEpochs['sensor.$canon'] = end;
  }

  void clearBookingPriority(String machineName) {
    final canon = canonicalKey(machineName);
    if (canon.isEmpty) return;
    _bookingPriorityEndEpochs.removeWhere((k, _) => canonicalKey(k) == canon);
  }

  bool isBookingPriorityActive(String machineName) {
    final canon = canonicalKey(machineName);
    final end = _bookingPriorityEndEpochs[canon] ??
        _bookingPriorityEndEpochs[machineName.trim().toLowerCase()];
    if (end == null) return false;
    final now = DateTime.now().millisecondsSinceEpoch;
    return now < end;
  }

  int getBookingPriorityRemainingSeconds(String machineName) {
    final canon = canonicalKey(machineName);
    final end = _bookingPriorityEndEpochs[canon] ??
        _bookingPriorityEndEpochs[machineName.trim().toLowerCase()];
    if (end == null) return 0;
    final now = DateTime.now().millisecondsSinceEpoch;
    final diff = (end - now + 999) ~/ 1000;
    return diff > 0 ? diff : 0;
  }

  String getBookingPriorityRemainingFormatted(String machineName) {
    final sec = getBookingPriorityRemainingSeconds(machineName);
    final m = sec ~/ 60;
    final s = sec % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  bool _isWasherKey(String key, [dynamic entry]) {
    final k = key.toLowerCase();
    if (k.contains('cuci') || k.contains('wash')) return true;
    final targetEntry = entry is Map ? entry : getMachineStateEntry(key);
    if (targetEntry is Map) {
      final mKey = (targetEntry['key'] ?? '').toString().toLowerCase();
      final mName = (targetEntry['name'] ?? '').toString().toLowerCase();
      final mProv = (targetEntry['provider'] ?? '').toString().toLowerCase();
      if (mKey == 'cuci' ||
          mProv == 'lg_thinq' ||
          mName.contains('cuci') ||
          mName.contains('wash')) {
        return true;
      }
    }
    return false;
  }

  int? _parseRemainSeconds(String remainStr) {
    if (remainStr.isEmpty || remainStr == '--:--' || !remainStr.contains(':')) return null;
    final parts = remainStr.split(':');
    if (parts.length == 2) {
      final m = int.tryParse(parts[0].trim());
      final s = int.tryParse(parts[1].trim());
      if (m != null && s != null) {
        return (m * 60) + s;
      }
    }
    return null;
  }

  void _syncTargetEndEpoch(String key, String remainStr) {
    if (_isWasherKey(key)) {
      _targetEndEpochs.remove(key);
      return;
    }
    final sec = _parseRemainSeconds(remainStr);
    if (sec != null && sec > 0) {
      final now = DateTime.now().millisecondsSinceEpoch;
      final existingEnd = _targetEndEpochs[key];
      if (existingEnd == null) {
        _targetEndEpochs[key] = now + (sec * 1000);
      } else {
        final currentRemain = (existingEnd - now) ~/ 1000;
        // Only resync if drift exceeds 3 seconds
        if ((currentRemain - sec).abs() > 3) {
          _targetEndEpochs[key] = now + (sec * 1000);
        }
      }
    } else {
      _targetEndEpochs.remove(key);
    }
  }

  void _startTicker() {
    _tickerTimer?.cancel();
    _tickerTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      final now = DateTime.now().millisecondsSinceEpoch;
      bool hasChanges = false;

      final keys = _targetEndEpochs.keys.toList();
      for (final key in keys) {
        final end = _targetEndEpochs[key];
        if (end == null) continue;

        final remainSec = (end - now + 999) ~/ 1000;
        if (remainSec <= 0) {
          _targetEndEpochs.remove(key);
          if (_states.containsKey(key)) {
            final entry = Map<String, dynamic>.from(_states[key] is Map ? _states[key] : {});
            entry['remain_time'] = '--:--';
            _states[key] = entry;
            hasChanges = true;
          }
        } else {
          final m = remainSec ~/ 60;
          final s = remainSec % 60;
          final timeStr = '$m:${s.toString().padLeft(2, '0')}';
          if (_states.containsKey(key)) {
            final entry = Map<String, dynamic>.from(_states[key] is Map ? _states[key] : {});
            if (entry['remain_time'] != timeStr) {
              entry['remain_time'] = timeStr;
              _states[key] = entry;
              hasChanges = true;
            }
          }
        }
      }

      if (hasChanges) {
        _notifier.value++;
      }
    });
  }

  // Safe JSON decoding helper to prevent FormatException on HTML error pages
  Map<String, dynamic> _safeJsonDecode(String body, {int statusCode = 200}) {
    try {
      final decoded = json.decode(body);
      if (decoded is Map<String, dynamic>) {
        return decoded;
      } else if (decoded is Map) {
        return Map<String, dynamic>.from(decoded);
      }
      return {'success': statusCode >= 200 && statusCode < 300, 'data': decoded};
    } catch (_) {
      return {
        'success': false,
        'error': 'Respon server tidak valid (HTTP $statusCode)'
      };
    }
  }

  String _formatFriendlyError(dynamic e) {
    final errStr = e.toString();
    if (errStr.contains('SocketException') ||
        errStr.contains('refused the network connection') ||
        errStr.contains('ClientException') ||
        errStr.contains('Connection refused') ||
        errStr.contains('errno = 1225')) {
      // Trigger background auto-recovery
      BackendServicesManager.instance.ensureServicesRunning();
      return 'Server background sedang bersiap/menghubungkan ulang. Mohon tunggu beberapa detik lalu coba lagi.';
    }
    if (errStr.contains('TimeoutException') || errStr.contains('timed out')) {
      return 'Waktu koneksi habis (Timeout). Mohon periksa status server.';
    }
    return errStr;
  }

  // v2: Connectivity status
  bool _hasConnectivityChecked = false;
  bool _internetOk = false;
  bool _thinqOk = false;
  bool _bardiOk = false;
  bool _waOk = false;
  int _thinqDeviceCount = 0;
  int _bardiDeviceCount = 0;

  ValueListenable<int> get updates => _notifier;

  Map<String, dynamic> get states => _states;
  bool get hasFetchedOnce => _hasFetchedOnce;
  bool get lastFetchFailed => _lastFetchFailed;
  int get consecutiveFetchFailures => _consecutiveFetchFailures;
  Set<int> get activatingIds => _activatingIds;
  Set<String> get processingOrderKeys => _processingOrderKeys;
  Set<String> get failedOrderKeys => _failedOrderKeys;

  // v2: Connectivity getters
  bool get hasConnectivityChecked => _hasConnectivityChecked;
  bool get isThinqKnownOffline => _hasConnectivityChecked && !_thinqOk;
  bool get internetOk => _internetOk;
  bool get thinqOk => _thinqOk;
  bool get bardiOk => _bardiOk;
  bool get waOk => _waOk;
  int get thinqDeviceCount => _thinqDeviceCount;
  int get bardiDeviceCount => _bardiDeviceCount;
  String get baseUrl => _baseUrl;
  String get dashboardUrl => _dashboardUrl;

  bool isActivating(int machineId) => _activatingIds.contains(machineId);
  bool isOrderProcessing(String orderKey) =>
      _processingOrderKeys.contains(orderKey);
  bool isOrderFailed(String orderKey) => _failedOrderKeys.contains(orderKey);

  void setActivating(int machineId, bool activating) {
    if (activating) {
      _activatingIds.add(machineId);
    } else {
      _activatingIds.remove(machineId);
    }
    _notifier.value++; // Trigger UI update
  }

  void setOrderProcessing(String orderKey, bool processing) {
    if (processing) {
      _processingOrderKeys.add(orderKey);
      _failedOrderKeys.remove(orderKey); // Clear failure if re-trying
    } else {
      _processingOrderKeys.remove(orderKey);
    }
    _notifier.value++;
  }

  void setOrderFailed(String orderKey, bool failed) {
    if (failed) {
      _failedOrderKeys.add(orderKey);
      _processingOrderKeys.remove(orderKey);
    } else {
      _failedOrderKeys.remove(orderKey);
    }
    _notifier.value++;
  }

  /// Atomically checks and acquires UI locks for both [machineId] and optional
  /// queue [orderKey]. Returns false if either is already locked.
  bool tryAcquireOperationLocks(int machineId, {String? orderKey}) {
    if (isActivating(machineId)) return false;
    if (orderKey != null &&
        orderKey.isNotEmpty &&
        isOrderProcessing(orderKey)) {
      return false;
    }
    setActivating(machineId, true);
    if (orderKey != null && orderKey.isNotEmpty) {
      setOrderProcessing(orderKey, true);
    }
    return true;
  }

  /// Releases UI locks previously acquired by [tryAcquireOperationLocks].
  void releaseOperationLocks(int machineId, {String? orderKey}) {
    setActivating(machineId, false);
    if (orderKey != null && orderKey.isNotEmpty) {
      setOrderProcessing(orderKey, false);
    }
  }

  static bool isTimeoutOrTransportError(dynamic e) =>
      e is TimeoutException || e is SocketException;

  /// Checks live server status after an HTTP timeout to prevent split-brain
  /// rollback when the backend finished starting/replacing the machine anyway.
  /// If backend reports `is_starting: true` for this order/customer, polls until
  /// the in-flight IoT command finishes so we never falsely confirm a failed start!
  Future<bool> verifyMachineOrderActiveOnServer(
    String entityId, {
    int? orderId,
    String? customerName,
    @visibleForTesting int maxStartingChecks = 12,
    @visibleForTesting Duration pollInterval = const Duration(milliseconds: 1200),
  }) async {
    final canon = canonicalKey(entityId);
    final int attempts = maxStartingChecks < 1 ? 1 : maxStartingChecks;

    for (int attempt = 0; attempt < attempts; attempt++) {
      try {
        final resp = await http
            .get(Uri.parse(_baseUrl))
            .timeout(const Duration(seconds: 6));
        if (resp.statusCode < 200 || resp.statusCode >= 300) {
          return false;
        }
        final data = _safeJsonDecode(resp.body, statusCode: resp.statusCode);
        Map<String, dynamic>? matched;
        for (final entry in data.entries) {
          if (entry.value is Map && canonicalKey(entry.key) == canon) {
            matched = Map<String, dynamic>.from(entry.value as Map);
            break;
          }
        }
        if (matched == null) return false;

        final serverCust = (matched['customer_name'] ?? '').toString().trim();
        final serverStatus = (matched['status'] ?? '').toString().toLowerCase();
        final bool isCommittedActive = serverCust.isNotEmpty &&
            matched['is_completed'] != true &&
            (serverStatus == 'unready' || isEntryRunning(matched));

        if (isCommittedActive) {
          if (orderId != null && matched['order_id'] != null) {
            final serverOrderId = int.tryParse(matched['order_id'].toString());
            if (serverOrderId != null) {
              if (serverOrderId == orderId) {
                _applyFetchedData(data);
                _notifier.value++;
                return true;
              }
              return false;
            }
          }
          if (customerName != null && customerName.trim().isNotEmpty) {
            if (serverCust.toLowerCase() == customerName.trim().toLowerCase()) {
              _applyFetchedData(data);
              _notifier.value++;
              return true;
            }
            return false;
          }
          return false;
        }

        if (matched['is_starting'] == true) {
          final stOid = matched['starting_order_id'] != null
              ? int.tryParse(matched['starting_order_id'].toString())
              : null;
          final stName = (matched['starting_customer_name'] ?? '').toString().trim();
          final bool matchesThisStart = (orderId != null && stOid != null && stOid == orderId) ||
              (customerName != null &&
                  customerName.trim().isNotEmpty &&
                  stName.toLowerCase() == customerName.trim().toLowerCase()) ||
              (orderId == null && (customerName == null || customerName.trim().isEmpty));
          if (matchesThisStart && attempt + 1 < attempts) {
            await Future.delayed(pollInterval);
            continue;
          }
          return false;
        }

        return false;
      } catch (_) {
        return false;
      }
    }
    return false;
  }

  void updateMachineStatus(String machineName, String status) {
    final entry = _states[machineName] ?? {};
    final newEntry = Map<String, dynamic>.from(entry is Map ? entry : {});
    newEntry['status'] = status;
    // Optimistically set state to 'on' if we are making it unready
    if (status.toLowerCase() == 'unready') {
      newEntry['state'] = 'on';
    }
    _states[machineName] = newEntry;
    _states['sensor.' + machineName] = newEntry;
    _notifier.value++;
  }

  void updateMachineStatusOptimistic(String machineName, {
    required String status,
    String? customerName,
    String? customerPhone,
    String? state,
    String? runState,
    bool? waSent,
    bool? isCompleted,
    int? orderId,
    bool clearOrderId = false,
    String? remainTime,
    bool guardOptimistic = true,
  }) {
    _mutationEpoch++;
    final canon = canonicalKey(machineName);
    if (guardOptimistic && canon.isNotEmpty) {
      // Cover full in-flight IoT HTTP timeout (up to 25s) so background polls cannot
      // resurrect pre-mutation customer names; callers remove this guard in `finally`.
      _optimisticGuardUntil[canon] = DateTime.now().millisecondsSinceEpoch + 30000;
    }

    final rawName = machineName.trim().replaceFirst(RegExp(r'^sensor\.', caseSensitive: false), '');
    final underscoreName = rawName.replaceAll(' ', '_');
    final spaceName = rawName.replaceAll('_', ' ');
    final entry = getMachineStateEntry(machineName) ?? <String, dynamic>{};
    final newEntry = Map<String, dynamic>.from(entry);
    newEntry['status'] = status;
    if (status.toLowerCase() == 'unready') {
      newEntry['last_release_reason'] = '';
    }
    if (customerName != null) newEntry['customer_name'] = customerName;
    if (customerPhone != null) newEntry['customer_phone'] = customerPhone;
    if (state != null) newEntry['state'] = state;
    if (runState != null) newEntry['run_state'] = runState;
    if (waSent != null) newEntry['wa_sent'] = waSent;
    if (isCompleted != null) newEntry['is_completed'] = isCompleted;
    if (clearOrderId) {
      newEntry['order_id'] = null;
    } else if (orderId != null) {
      newEntry['order_id'] = orderId;
    }
    if (remainTime != null) newEntry['remain_time'] = remainTime;

    _states[machineName] = newEntry;
    _states[underscoreName] = newEntry;
    _states[spaceName] = newEntry;
    _states[canon] = newEntry;
    _states['sensor.$rawName'] = newEntry;
    _states['sensor.$underscoreName'] = newEntry;
    _states['sensor.$spaceName'] = newEntry;
    _states['sensor.$canon'] = newEntry;

    if (newEntry['remain_time'] != null && !_isWasherKey(machineName, newEntry)) {
      final rem = newEntry['remain_time'].toString();
      _syncTargetEndEpoch(machineName, rem);
      _syncTargetEndEpoch(underscoreName, rem);
      _syncTargetEndEpoch(spaceName, rem);
      _syncTargetEndEpoch(canon, rem);
    }
    _notifier.value++;
  }

  Future<void> pollNow() async {
    await _fetch();
    await _fetchConnectivity();
  }

  Future<void> start() async {
    if (_timer != null) return;
    final prefs = await SharedPreferences.getInstance();
    final storedUrl = prefs.getString('machines_base_url') ?? _baseUrl;
    final normalized = normalizeLocalBackendUrl(storedUrl);
    _baseUrl = normalized;
    if (normalized != storedUrl) {
      await prefs.setString('machines_base_url', normalized);
    }

    try {
      final apiUri = Uri.parse(_baseUrl);
      final port = apiUri.hasPort ? apiUri.port : 5001;
      _dashboardUrl = '${apiUri.scheme}://${apiUri.host}:$port';
    } catch (_) {
      _dashboardUrl = 'http://127.0.0.1:5001';
    }

    _startTicker();
    await _fetch();
    _fetchConnectivity(); // Initial connectivity check
    _timer = Timer.periodic(const Duration(seconds: 10), (_) {
      _fetch();
      _fetchConnectivity();
    });
  }

  Future<void> stop() async {
    _timer?.cancel();
    _timer = null;
    _tickerTimer?.cancel();
    _tickerTimer = null;
    _targetEndEpochs.clear();
  }

  Future<void> setBaseUrl(String url) async {
    final normalized = normalizeLocalBackendUrl(url);
    _baseUrl = normalized;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('machines_base_url', normalized);

    try {
      final apiUri = Uri.parse(normalized);
      final port = apiUri.hasPort ? apiUri.port : 5001;
      _dashboardUrl = '${apiUri.scheme}://${apiUri.host}:$port';
    } catch (_) {
      _dashboardUrl = 'http://127.0.0.1:5001';
    }

    await _fetch();
    _fetchConnectivity();
  }

  void _applyFetchedData(Map<String, dynamic> data, {int? fetchEpoch}) {
    if (fetchEpoch != null && fetchEpoch != _mutationEpoch) {
      // Discard stale GET response that started before a newer local mutation.
      return;
    }

    final now = DateTime.now().millisecondsSinceEpoch;
    _optimisticGuardUntil.removeWhere((_, until) => until <= now);

    final Map<String, Map<String, dynamic>> guardedSnapshots = {};
    for (final canon in _optimisticGuardUntil.keys) {
      final existing = _states[canon] ??
          _states['sensor.$canon'] ??
          _states[canon.replaceAll('_', ' ')];
      if (existing is Map) {
        guardedSnapshots[canon] = Map<String, dynamic>.from(existing);
      }
    }

    _states.clear();
    data.forEach((k, v) {
      final canon = canonicalKey(k);
      final dynamic effectiveVal =
          guardedSnapshots.containsKey(canon) ? guardedSnapshots[canon] : v;
      _states[k] = effectiveVal;
      final bool isWasher = _isWasherKey(k, effectiveVal);
      if (isWasher) {
        _targetEndEpochs.remove(k);
      } else if (effectiveVal is Map && effectiveVal['remain_time'] != null) {
        _syncTargetEndEpoch(k, effectiveVal['remain_time'].toString());
      }
      if (k.startsWith('sensor.')) {
        final rawKey = k.replaceFirst('sensor.', '');
        _states[rawKey] = effectiveVal;
        if (isWasher) {
          _targetEndEpochs.remove(rawKey);
        } else if (effectiveVal is Map && effectiveVal['remain_time'] != null) {
          _syncTargetEndEpoch(rawKey, effectiveVal['remain_time'].toString());
        }
      }
    });

    guardedSnapshots.forEach((canon, snap) {
      if (!_states.containsKey(canon)) {
        final spaceName = canon.replaceAll('_', ' ');
        _states[canon] = snap;
        _states[spaceName] = snap;
        _states['sensor.$canon'] = snap;
        _states['sensor.$spaceName'] = snap;
      }
    });

    final Set<String> liveCanons = _states.keys.map(canonicalKey).toSet();
    _targetEndEpochs.removeWhere((k, _) => !liveCanons.contains(canonicalKey(k)));
    _reconcileActiveBookingsWithFetchedStates();
  }

  /// Singleton reconciliation that runs on EVERY poll (even when CuciScreen is unmounted
  /// after a tab switch) so a machine that started running or finished normally NEVER
  /// lingers in _activeBookings and NEVER triggers a false rollback later.
  void _reconcileActiveBookingsWithFetchedStates() {
    if (_activeBookings.isEmpty) return;
    final keys = _activeBookings.keys.toList();
    for (final canon in keys) {
      Map? entry;
      final direct = _states[canon] ??
          _states['sensor.$canon'] ??
          _states[canon.replaceAll('_', ' ')];
      if (direct is Map) {
        entry = direct;
      } else {
        for (final k in _states.keys) {
          if (canonicalKey(k) == canon && _states[k] is Map) {
            entry = _states[k] as Map;
            break;
          }
        }
      }
      if (entry == null) continue;

      final bool isRunning = isEntryRunning(entry);
      final bool isCompleted = entry['is_completed'] == true;
      final bool waSent = entry['wa_sent'] == true;
      final String releaseReason =
          (entry['last_release_reason'] ?? '').toString().trim().toLowerCase();

      if (isRunning ||
          isCompleted ||
          waSent ||
          releaseReason == 'completed' ||
          releaseReason == 'stopped' ||
          releaseReason == 'manual_stop' ||
          releaseReason == 'manual_finish' ||
          releaseReason == 'replaced') {
        _activeBookings.remove(canon);
        clearBookingPriority(canon);
      }
    }
  }

  Future<void> _fetch() async {
    final int fetchEpoch = _mutationEpoch;
    try {
      final uri = Uri.parse(_baseUrl);
      final resp = await http.get(uri).timeout(const Duration(seconds: 5));
      if (resp.statusCode >= 200 && resp.statusCode < 300) {
        final Map<String, dynamic> data = _safeJsonDecode(resp.body, statusCode: resp.statusCode);
        _applyFetchedData(data, fetchEpoch: fetchEpoch);
        _lastFetchFailed = false;
        _consecutiveFetchFailures = 0;
        _hasFetchedOnce = true;
        if (kDebugMode) {
          final active = data.entries
              .where((e) => (e.value is Map) && (e.value['state'] == 'Running' || (e.value['run_state'] != 'Idle' && e.value['run_state'] != 'Ready' && e.value['run_state'] != '-')))
              .map((e) => '${e.key}: ${e.value['run_state']} (${e.value['remain_time']})')
              .toList();
          if (active.isNotEmpty) {
            final activeStr = active.join(" | ");
            if (activeStr != _lastLoggedActiveState) {
              _lastLoggedActiveState = activeStr;
              debugPrint('[MachineStatusService] Live Update -> $activeStr');
            }
          } else {
            _lastLoggedActiveState = '';
          }
        }
      } else {
        _lastFetchFailed = true;
        _consecutiveFetchFailures++;
      }
    } catch (e, stack) {
      _lastFetchFailed = true;
      _consecutiveFetchFailures++;
      debugPrint('[MachineStatusService] _fetch error: $e\n$stack');
      BackendServicesManager.instance.ensureServicesRunning();
    } finally {
      _notifier.value++;
    }
  }

  /// v2: Open/Focus the live WhatsApp Web GUI window on desktop
  Future<Map<String, dynamic>> openWhatsAppWebGUI() async {
    try {
      // Ensure backend services are running before requesting
      await BackendServicesManager.instance.ensureServicesRunning();

      final cleanBase = _dashboardUrl.endsWith('/') ? _dashboardUrl.substring(0, _dashboardUrl.length - 1) : _dashboardUrl;
      final uri = Uri.parse('$cleanBase/api/wa/open-gui');
      final resp = await http.get(uri).timeout(const Duration(seconds: 15));
      final data = _safeJsonDecode(resp.body, statusCode: resp.statusCode);
      if (resp.statusCode == 200) {
        return {'success': true, 'message': data['message'] ?? 'Jendela WhatsApp Web telah dibuka.'};
      } else {
        final rawErr = (data['error'] ?? '').toString();
        if (rawErr.contains('port=3000') || rawErr.contains('actively refused') || rawErr.contains('belum siap')) {
          BackendServicesManager.instance.ensureServicesRunning();
          return {'success': false, 'message': 'Layanan WhatsApp sedang dinyalakan otomatis di latar belakang. Mohon tunggu 3-5 detik lalu klik kembali.'};
        }
        return {'success': false, 'message': data['error'] ?? 'Gagal membuka WA: HTTP ${resp.statusCode}'};
      }
    } catch (e) {
      BackendServicesManager.instance.ensureServicesRunning();
      return {'success': false, 'message': _formatFriendlyError(e)};
    }
  }

  /// v2: Logout and clear WhatsApp Web credentials
  Future<Map<String, dynamic>> logoutWhatsApp() async {
    try {
      final cleanBase = _dashboardUrl.endsWith('/') ? _dashboardUrl.substring(0, _dashboardUrl.length - 1) : _dashboardUrl;
      final uri = Uri.parse('$cleanBase/api/wa/logout');
      final resp = await http.post(uri).timeout(const Duration(seconds: 15));
      final data = _safeJsonDecode(resp.body, statusCode: resp.statusCode);
      if (resp.statusCode == 200 && data['success'] == true) {
        return {'success': true, 'message': data['message'] ?? 'Akun WhatsApp berhasil dikeluarkan dan sesi telah dibersihkan.'};
      } else {
        return {'success': false, 'message': data['error'] ?? 'Gagal logout: HTTP ${resp.statusCode}'};
      }
    } catch (e) {
      return {'success': false, 'message': _formatFriendlyError(e)};
    }
  }

  int _consecutiveConnectivityFailures = 0;

  /// v2: Fetch connectivity status from Python server
  Future<void> _fetchConnectivity() async {
    try {
      final uri = Uri.parse('$_dashboardUrl/api/connectivity');
      final resp = await http.get(uri).timeout(const Duration(seconds: 8));
      if (resp.statusCode == 200) {
        final data = _safeJsonDecode(resp.body, statusCode: resp.statusCode);
        _hasConnectivityChecked = true;
        _internetOk = data['internet'] == true;
        _thinqOk = data['thinq'] == true;
        _bardiOk = data['bardi'] == true;
        _waOk = data['whatsapp'] == true;
        _thinqDeviceCount = data['thinq_devices'] ?? 0;
        _bardiDeviceCount = data['bardi_devices'] ?? 0;
        _consecutiveConnectivityFailures = 0;
      } else {
        _consecutiveConnectivityFailures++;
        if (_consecutiveConnectivityFailures >= 3) {
          _hasConnectivityChecked = true;
          _internetOk = false;
          _thinqOk = false;
          _bardiOk = false;
          _waOk = false;
        }
      }
    } catch (e) {
      debugPrint('[MachineStatusService] _fetchConnectivity error: $e');
      _consecutiveConnectivityFailures++;
      // Only set to false and trigger service recovery after 3 consecutive failures (30 seconds)
      // This completely prevents status pills flickering between green and red on minor latency!
      if (_consecutiveConnectivityFailures >= 3) {
        _hasConnectivityChecked = true;
        _internetOk = false;
        _thinqOk = false;
        _bardiOk = false;
        _waOk = false;
        BackendServicesManager.instance.ensureServicesRunning();
      }
    }
    _notifier.value++;
  }

  Map<String, dynamic>? _snapshotStateEntry(String machineName) {
    return getMachineStateEntry(machineName);
  }

  void _restoreStateSnapshot(String machineName, Map<String, dynamic>? snap) {
    final canon = canonicalKey(machineName);
    final rawName = machineName.replaceFirst(RegExp(r'^sensor\.', caseSensitive: false), '');
    final underscoreName = rawName.replaceAll(' ', '_');
    final spaceName = rawName.replaceAll('_', ' ');
    final keys = [
      machineName,
      underscoreName,
      spaceName,
      canon,
      'sensor.$rawName',
      'sensor.$underscoreName',
      'sensor.$spaceName',
      'sensor.$canon',
    ];
    if (snap == null) {
      for (final k in keys) {
        _states.remove(k);
        _targetEndEpochs.remove(k);
      }
    } else {
      for (final k in keys) {
        _states[k] = Map<String, dynamic>.from(snap);
      }
      if (snap['remain_time'] != null && !_isWasherKey(machineName, snap)) {
        final rem = snap['remain_time'].toString();
        for (final k in [machineName, underscoreName, spaceName, canon]) {
          _syncTargetEndEpoch(k, rem);
        }
      }
    }
    _notifier.value++;
  }

  static bool isSnapshotRunningLiveCycle(Map<String, dynamic>? snap) {
    if (snap == null || !isEntryRunning(snap)) return false;
    final rs = (snap['run_state'] ?? '').toString().trim().toLowerCase();
    if (rs.contains('offline') || rs.contains('menit') || rs.contains('pause')) {
      return false;
    }
    if (rs == 'detecting') return true;
    final remStr = (snap['remain_time'] ?? '').toString().trim();
    if (remStr.isEmpty || remStr == '--:--') return true;
    final parts = remStr.split(':');
    int? mins;
    if (parts.length >= 2) {
      final h = int.tryParse(parts[0].trim());
      final m = int.tryParse(parts[1].trim());
      if (h != null && m != null) mins = h * 60 + m;
    } else {
      mins = int.tryParse(remStr);
    }
    return mins == null || mins > 5;
  }

  /// v2: Start machine monitoring (no relay, monitoring-only)
  /// Returns a map with 'success' bool and optional 'error' string
  Future<Map<String, dynamic>> startMachineMonitoring({
    required String entityId,
    String? customerName,
    String? customerPhone,
    int? orderId,
    int durationMinutes = 5,
    String source = 'customer',
    bool bypassCooldown = true,
  }) async {
    final canon = canonicalKey(entityId);
    final prevSnap = _snapshotStateEntry(entityId);
    bool definiteServerRejection = false;
    final bool isManualOrOffline = durationMinutes <= 0;
    final bool preserveLiveRun = !isManualOrOffline && isSnapshotRunningLiveCycle(prevSnap);
    // Optimistic Update!
    updateMachineStatusOptimistic(
      entityId,
      status: 'unready',
      customerName: customerName ?? 'Pelanggan',
      customerPhone: customerPhone,
      state: isManualOrOffline
          ? 'Running'
          : (preserveLiveRun ? (prevSnap?['state']?.toString() ?? 'Running') : 'Ready'),
      runState: isManualOrOffline
          ? 'Running (Offline)'
          : (preserveLiveRun ? (prevSnap?['run_state']?.toString() ?? 'Running') : 'Idle'),
      remainTime: preserveLiveRun ? (prevSnap?['remain_time']?.toString()) : null,
      waSent: false,
      isCompleted: false,
      orderId: orderId,
      clearOrderId: orderId == null,
    );
    try {
      final uri = Uri.parse('$_dashboardUrl/api/machine/start');
      final resp = await http
          .post(
            uri,
            headers: {'Content-Type': 'application/json'},
            body: json.encode({
              'entity_id': entityId,
              'customer_name': customerName,
              'customer_phone': customerPhone,
              'order_id': orderId,
              'duration': durationMinutes,
              'source': source,
              'bypass_cooldown': bypassCooldown,
            }),
          )
          .timeout(const Duration(seconds: 25));

      final data = _safeJsonDecode(resp.body, statusCode: resp.statusCode);

      if (resp.statusCode == 200) {
        return {'success': true, 'message': data['message']};
      } else {
        definiteServerRejection = true;
        return {
          'success': false,
          'status_code': resp.statusCode,
          'error': data['error'] ?? 'Unknown error',
        };
      }
    } catch (e) {
      final timedOut = isTimeoutOrTransportError(e);
      if (!timedOut) {
        definiteServerRejection = true;
      }
      return {
        'success': false,
        'error': _formatFriendlyError(e),
        'timed_out': timedOut,
      };
    } finally {
      _optimisticGuardUntil.remove(canon);
      if (definiteServerRejection) {
        _restoreStateSnapshot(entityId, prevSnap);
        if (_hasFetchedOnce || _timer != null) {
          try {
            await _fetch();
          } catch (_) {}
        }
      } else if (_hasFetchedOnce || _timer != null) {
        unawaited(_fetch());
      }
    }
  }

  /// v2: Stop machine monitoring
  /// When [onlyIfBooking] is true, the backend rejects with HTTP 409 if the physical
  /// washer already started running, and local optimistic clear is deferred until HTTP 200.
  Future<Map<String, dynamic>> stopMachineMonitoring({
    required String entityId,
    String source = 'admin',
    bool onlyIfBooking = false,
  }) async {
    final canon = canonicalKey(entityId);
    final prevSnap = _snapshotStateEntry(entityId);
    bool definiteServerRejection = false;
    if (!onlyIfBooking) {
      // Clear active booking tracking BEFORE clearing status so _checkExpiredBookings
      // never treats a deliberate stop as an expired booking!
      clearActiveBooking(entityId);
      clearBookingPriority(entityId);
      // Optimistic Update!
      updateMachineStatusOptimistic(
        entityId,
        status: 'ready',
        customerName: '',
        customerPhone: '',
        state: 'Ready',
        runState: 'Idle',
        waSent: false,
        isCompleted: false,
        clearOrderId: true,
        remainTime: '--:--',
      );
    }
    try {
      final uri = Uri.parse('$_dashboardUrl/api/machine/stop');
      final payload = <String, dynamic>{
        'entity_id': entityId,
        'source': source,
      };
      if (onlyIfBooking) {
        payload['only_if_booking'] = true;
      }
      final resp = await http
          .post(
            uri,
            headers: {'Content-Type': 'application/json'},
            body: json.encode(payload),
          )
          .timeout(const Duration(seconds: 20));

      final data = _safeJsonDecode(resp.body, statusCode: resp.statusCode);

      if (resp.statusCode == 200) {
        if (onlyIfBooking) {
          clearActiveBooking(entityId);
          clearBookingPriority(entityId);
          updateMachineStatusOptimistic(
            entityId,
            status: 'ready',
            customerName: '',
            customerPhone: '',
            state: 'Ready',
            runState: 'Idle',
            waSent: false,
            isCompleted: false,
            clearOrderId: true,
            remainTime: '--:--',
            guardOptimistic: false,
          );
        }
        return {'success': true, 'message': data['message']};
      } else {
        definiteServerRejection = true;
        return {
          'success': false,
          'status_code': resp.statusCode,
          'already_running': data['already_running'] == true,
          'error': data['error'] ?? 'Unknown error',
        };
      }
    } catch (e) {
      definiteServerRejection = true;
      return {'success': false, 'error': _formatFriendlyError(e)};
    } finally {
      _optimisticGuardUntil.remove(canon);
      if (definiteServerRejection) {
        if (!onlyIfBooking) {
          _restoreStateSnapshot(entityId, prevSnap);
        }
        if (_hasFetchedOnce || _timer != null) {
          try {
            await _fetch();
          } catch (_) {}
        }
      } else if (_hasFetchedOnce || _timer != null) {
        unawaited(_fetch());
      }
    }
  }

  /// v2: Get WhatsApp service status
  Future<Map<String, dynamic>> getWaStatus() async {
    try {
      final uri = Uri.parse('$_dashboardUrl/api/wa/status');
      final resp = await http.get(uri).timeout(const Duration(seconds: 5));
      if (resp.statusCode == 200) {
        return _safeJsonDecode(resp.body, statusCode: resp.statusCode);
      }
    } catch (_) {}
    return {'connected': false, 'error': 'Cannot reach WA service'};
  }

  /// v2: Send manual WhatsApp message
  Future<Map<String, dynamic>> sendWaMessage({
    required String phone,
    required String message,
  }) async {
    try {
      final uri = Uri.parse('$_dashboardUrl/api/wa/send');
      final resp = await http
          .post(
            uri,
            headers: {'Content-Type': 'application/json'},
            body: json.encode({'phone': phone, 'message': message}),
          )
          .timeout(const Duration(seconds: 15));

      return _safeJsonDecode(resp.body, statusCode: resp.statusCode);
    } catch (e) {
      return {'success': false, 'error': _formatFriendlyError(e)};
    }
  }

  /// Manually finish monitoring (Selesaikan)
  Future<Map<String, dynamic>> finishAndNotify({
    required String entityId,
    required bool sendWa,
    String? waMessage,
    String? customerPhone,
    bool forceSendWa = false,
  }) async {
    final canon = canonicalKey(entityId);
    final prevSnap = _snapshotStateEntry(entityId);
    bool definiteServerRejection = false;
    // Clear active booking tracking BEFORE clearing status so _checkExpiredBookings
    // never cancels usage history for a manually finished machine!
    clearActiveBooking(entityId);
    clearBookingPriority(entityId);
    // Optimistic Update!
    updateMachineStatusOptimistic(
      entityId,
      status: 'ready',
      customerName: '',
      customerPhone: '',
      state: 'Ready',
      runState: 'Idle',
      waSent: false,
      isCompleted: false,
      clearOrderId: true,
      remainTime: '--:--',
    );
    try {
      final uri = Uri.parse('$_dashboardUrl/api/machine/finish');
      final resp = await http
          .post(
            uri,
            headers: {'Content-Type': 'application/json'},
            body: json.encode({
              'entity_id': entityId,
              'send_wa': sendWa,
              'wa_message': waMessage,
              'customer_phone': customerPhone,
              'force_send_wa': forceSendWa,
            }),
          )
          .timeout(const Duration(seconds: 20));

      final data = _safeJsonDecode(resp.body, statusCode: resp.statusCode);
      if (resp.statusCode == 200) {
        return {'success': true, 'message': data['message']};
      } else {
        definiteServerRejection = true;
        return {'success': false, 'error': data['error'] ?? 'Unknown error'};
      }
    } catch (e) {
      definiteServerRejection = true;
      return {'success': false, 'error': _formatFriendlyError(e)};
    } finally {
      _optimisticGuardUntil.remove(canon);
      if (definiteServerRejection) {
        _restoreStateSnapshot(entityId, prevSnap);
        if (_hasFetchedOnce || _timer != null) {
          try {
            await _fetch();
          } catch (_) {}
        }
      } else if (_hasFetchedOnce || _timer != null) {
        unawaited(_fetch());
      }
    }
  }

  /// Replace customer on occupied machine
  Future<Map<String, dynamic>> replaceCustomer({
    required String entityId,
    required String newCustomerName,
    String? newCustomerPhone,
    int? newOrderId,
    required bool sendWaToPrevious,
    String? waMessage,
    String? previousCustomerPhone,
    bool forceSendWa = false,
    int? durationMinutes,
  }) async {
    final canon = canonicalKey(entityId);
    final prevSnap = _snapshotStateEntry(entityId);
    bool definiteServerRejection = false;
    final bool isManualOrOffline = durationMinutes != null && durationMinutes <= 0;
    final bool preserveLiveRun = !isManualOrOffline && isSnapshotRunningLiveCycle(prevSnap);
    // Keep existing activeBookings/priority intact until HTTP 200 confirms the replace
    // so a rejected/failed replace never destroys the previous customer's booking metadata.
    updateMachineStatusOptimistic(
      entityId,
      status: 'unready',
      customerName: newCustomerName,
      customerPhone: newCustomerPhone,
      state: isManualOrOffline
          ? 'Running'
          : (preserveLiveRun ? (prevSnap?['state']?.toString() ?? 'Running') : 'Ready'),
      runState: isManualOrOffline
          ? 'Running (Offline)'
          : (preserveLiveRun ? (prevSnap?['run_state']?.toString() ?? 'Running') : 'Idle'),
      waSent: false,
      isCompleted: false,
      orderId: newOrderId,
      clearOrderId: newOrderId == null,
      remainTime: preserveLiveRun ? (prevSnap?['remain_time']?.toString() ?? '--:--') : '--:--',
    );
    try {
      final uri = Uri.parse('$_dashboardUrl/api/machine/replace');
      final Map<String, dynamic> payload = {
        'entity_id': entityId,
        'new_customer_name': newCustomerName,
        'new_customer_phone': newCustomerPhone,
        'order_id': newOrderId,
        'new_order_id': newOrderId,
        'previous_customer_phone': previousCustomerPhone,
        'send_wa_to_previous': sendWaToPrevious,
        'wa_message': waMessage,
        'force_send_wa': forceSendWa,
      };
      if (durationMinutes != null) {
        payload['duration'] = durationMinutes;
      }
      final resp = await http
          .post(
            uri,
            headers: {'Content-Type': 'application/json'},
            body: json.encode(payload),
          )
          .timeout(const Duration(seconds: 25));

      final data = _safeJsonDecode(resp.body, statusCode: resp.statusCode);
      if (resp.statusCode == 200) {
        clearActiveBooking(entityId);
        clearBookingPriority(entityId);
        return {'success': true, 'message': data['message']};
      } else {
        definiteServerRejection = true;
        return {
          'success': false,
          'status_code': resp.statusCode,
          'error': data['error'] ?? 'Unknown error',
        };
      }
    } catch (e) {
      final timedOut = isTimeoutOrTransportError(e);
      if (!timedOut) {
        definiteServerRejection = true;
      }
      return {
        'success': false,
        'error': _formatFriendlyError(e),
        'timed_out': timedOut,
      };
    } finally {
      _optimisticGuardUntil.remove(canon);
      if (definiteServerRejection) {
        _restoreStateSnapshot(entityId, prevSnap);
        if (_hasFetchedOnce || _timer != null) {
          try {
            await _fetch();
          } catch (_) {}
        }
      } else if (_hasFetchedOnce || _timer != null) {
        unawaited(_fetch());
      }
    }
  }

  /// Send a custom WhatsApp message via /api/wa/send-custom
  Future<Map<String, dynamic>> sendCustomWa({
    required String phone,
    required String message,
  }) async {
    try {
      final uri = Uri.parse('$_dashboardUrl/api/wa/send-custom');
      final resp = await http
          .post(
            uri,
            headers: {'Content-Type': 'application/json'},
            body: json.encode({
              'phone': phone,
              'message': message,
            }),
          )
          .timeout(const Duration(seconds: 15));

      final decoded = _safeJsonDecode(resp.body, statusCode: resp.statusCode);
      decoded['reached_backend'] = true;
      return decoded;
    } catch (e) {
      return {
        'success': false,
        'reached_backend': false,
        'error': _formatFriendlyError(e),
      };
    }
  }

  /// Fetch all machines from DB
  Future<List<Map<String, dynamic>>> fetchMachines() async {
    try {
      final uri = Uri.parse('$_dashboardUrl/api/machines');
      final resp = await http.get(uri).timeout(const Duration(seconds: 10));
      if (resp.statusCode == 200) {
        final List<dynamic> data = json.decode(resp.body);
        return List<Map<String, dynamic>>.from(data);
      }
      return [];
    } catch (e) {
      print('Error fetching machines list: $e');
      return [];
    }
  }

  /// Save or update a machine in DB
  Future<bool> saveMachine(String name, String url, String key) async {
    try {
      final uri = Uri.parse('$_dashboardUrl/api/machines');
      final resp = await http
          .post(
            uri,
            headers: {'Content-Type': 'application/json'},
            body: json.encode({
              'name': name,
              'url': url,
              'key': key,
            }),
          )
          .timeout(const Duration(seconds: 10));
      return resp.statusCode == 200;
    } catch (e) {
      print('Error saving machine: $e');
      return false;
    }
  }

  /// Delete a machine from DB
  Future<bool> deleteMachine(int id) async {
    try {
      final uri = Uri.parse('$_dashboardUrl/api/machines/$id');
      final resp = await http.delete(uri).timeout(const Duration(seconds: 10));
      return resp.statusCode == 200;
    } catch (e) {
      print('Error deleting machine: $e');
      return false;
    }
  }

  /// Discover ThinQ devices on-demand
  Future<List<Map<String, dynamic>>> discoverThinqDevices() async {
    try {
      final uri = Uri.parse('$_dashboardUrl/api/thinq/discover');
      final resp = await http.get(uri).timeout(const Duration(seconds: 25));
      if (resp.statusCode == 200) {
        final List<dynamic> data = json.decode(resp.body);
        return List<Map<String, dynamic>>.from(data);
      }
      return [];
    } catch (e) {
      print('Error scanning ThinQ devices: $e');
      return [];
    }
  }

  // ==========================================
  // BACKEND-CENTRIC AUTH & SECURITY SERVICES
  // ==========================================

  /// Login via backend API with PBKDF2 verification
  Future<Map<String, dynamic>> loginBackend({
    required String username,
    required String password,
  }) async {
    try {
      final uri = Uri.parse('$_dashboardUrl/api/auth/login');
      final resp = await http
          .post(
            uri,
            headers: {'Content-Type': 'application/json'},
            body: json.encode({'username': username, 'password': password}),
          )
          .timeout(const Duration(seconds: 8));

      return _safeJsonDecode(resp.body, statusCode: resp.statusCode);
    } catch (e) {
      return {'success': false, 'error': _formatFriendlyError(e)};
    }
  }

  /// Check if admin exists in database via backend
  Future<bool> checkAdminExistsBackend() async {
    try {
      final uri = Uri.parse('$_dashboardUrl/api/auth/check-admin-exists');
      final resp = await http.get(uri).timeout(const Duration(seconds: 5));
      if (resp.statusCode == 200) {
        final data = _safeJsonDecode(resp.body, statusCode: resp.statusCode);
        return data['admin_exists'] == true;
      }
    } catch (e) {
      print('Error checking admin exists backend: $e');
    }
    return false;
  }

  /// Create initial admin via backend
  Future<Map<String, dynamic>> createInitialAdminBackend({
    required String username,
    required String password,
  }) async {
    try {
      final uri = Uri.parse('$_dashboardUrl/api/auth/create-initial-admin');
      final resp = await http
          .post(
            uri,
            headers: {'Content-Type': 'application/json'},
            body: json.encode({'username': username, 'password': password}),
          )
          .timeout(const Duration(seconds: 8));

      return _safeJsonDecode(resp.body, statusCode: resp.statusCode);
    } catch (e) {
      return {'success': false, 'error': _formatFriendlyError(e)};
    }
  }

  /// Verify admin password via backend
  Future<bool> verifyAdminPasswordBackend(String password) async {
    try {
      final uri = Uri.parse('$_dashboardUrl/api/auth/verify-admin');
      final resp = await http
          .post(
            uri,
            headers: {'Content-Type': 'application/json'},
            body: json.encode({'password': password}),
          )
          .timeout(const Duration(seconds: 6));

      if (resp.statusCode == 200) {
        final data = _safeJsonDecode(resp.body, statusCode: resp.statusCode);
        return data['valid'] == true;
      }
    } catch (e) {
      print('Error verifying admin password backend: $e');
    }
    return false;
  }

  /// Change user password via backend
  Future<Map<String, dynamic>> changePasswordBackend({
    required int userId,
    required String oldPassword,
    required String newPassword,
    bool isAdminOverride = false,
  }) async {
    try {
      final uri = Uri.parse('$_dashboardUrl/api/auth/change-password');
      final resp = await http
          .post(
            uri,
            headers: {'Content-Type': 'application/json'},
            body: json.encode({
              'user_id': userId,
              'old_password': oldPassword,
              'new_password': newPassword,
              'is_admin_override': isAdminOverride,
            }),
          )
          .timeout(const Duration(seconds: 8));

      final decoded = _safeJsonDecode(resp.body, statusCode: resp.statusCode);
      decoded['reached_backend'] = true;
      return decoded;
    } catch (e) {
      return {
        'success': false,
        'reached_backend': false,
        'error': _formatFriendlyError(e),
      };
    }
  }

  /// Transfer customer coupons securely via backend validation
  Future<Map<String, dynamic>> transferCustomerCouponsBackend({
    required int fromCustomerId,
    required int toCustomerId,
    required int amount,
    required String password,
  }) async {
    try {
      final uri = Uri.parse('$_dashboardUrl/api/coupons/transfer');
      final resp = await http
          .post(
            uri,
            headers: {'Content-Type': 'application/json'},
            body: json.encode({
              'from_customer_id': fromCustomerId,
              'to_customer_id': toCustomerId,
              'amount': amount,
              'password': password,
            }),
          )
          .timeout(const Duration(seconds: 8));

      final data = _safeJsonDecode(resp.body, statusCode: resp.statusCode);
      if (resp.statusCode == 200 && data['success'] == true) {
        return {
          'success': true,
          'message': data['message'] ?? 'Transfer kupon berhasil.',
          'data': data['data'],
        };
      }
      return {
        'success': false,
        'error': data['error'] ?? 'Gagal memproses transfer kupon (Kode: ${resp.statusCode}).',
      };
    } catch (e) {
      return {'success': false, 'error': _formatFriendlyError(e)};
    }
  }

  // ==========================================
  // BACKEND-CENTRIC ORDERS & PRICING SERVICES
  // ==========================================

  /// Calculate verified order totals on backend
  Future<Map<String, dynamic>?> calculateOrderTotalsBackend({
    required List<Map<String, dynamic>> items,
  }) async {
    try {
      final uri = Uri.parse('$_dashboardUrl/api/orders/calculate');
      final resp = await http
          .post(
            uri,
            headers: {'Content-Type': 'application/json'},
            body: json.encode({'items': items}),
          )
          .timeout(const Duration(seconds: 6));

      if (resp.statusCode == 200) {
        final data = _safeJsonDecode(resp.body, statusCode: resp.statusCode);
        return data['calculation'] as Map<String, dynamic>?;
      }
    } catch (e) {
      print('Error calculating order totals on backend: $e');
    }
    return null;
  }

  /// Atomically create order on backend
  Future<Map<String, dynamic>> createOrderBackend({
    required String customerName,
    String? customerPhone,
    required List<Map<String, dynamic>> items,
    required int userId,
    required String paymentMethod,
    int? paidAmount,
    bool? isPaid,
    int? assignedMachineId,
    int? cashReceived,
    int? changeAmount,
    int? customerId,
    String? clientOrderId,
    String? qrisId,
  }) async {
    try {
      final uri = Uri.parse('$_dashboardUrl/api/orders/create');
      final resp = await http
          .post(
            uri,
            headers: {'Content-Type': 'application/json'},
            body: json.encode({
              'customer_id': customerId,
              'customer_name': customerName,
              'customer_phone': customerPhone ?? '',
              'items': items,
              'user_id': userId,
              'payment_method': paymentMethod,
              'paid_amount': paidAmount,
              'is_paid': isPaid,
              'assigned_machine_id': assignedMachineId,
              'cash_received': cashReceived ?? 0,
              'change_amount': changeAmount ?? 0,
              if (clientOrderId != null && clientOrderId.isNotEmpty) 'client_order_id': clientOrderId,
              if (qrisId != null && qrisId.isNotEmpty) 'qris_id': qrisId,
            }),
          )
          .timeout(const Duration(seconds: 10));

      return _safeJsonDecode(resp.body, statusCode: resp.statusCode);
    } catch (e) {
      return {'success': false, 'error': _formatFriendlyError(e)};
    }
  }

  /// Update order payment on backend
  Future<Map<String, dynamic>> updateOrderPaymentBackend({
    required int orderId,
    required int paidAmount,
    required String paymentMethod,
    bool? isPaid,
  }) async {
    try {
      final uri = Uri.parse('$_dashboardUrl/api/orders/$orderId/payment');
      final resp = await http
          .post(
            uri,
            headers: {'Content-Type': 'application/json'},
            body: json.encode({
              'paid_amount': paidAmount,
              'payment_method': paymentMethod,
              'is_paid': isPaid,
            }),
          )
          .timeout(const Duration(seconds: 8));

      return _safeJsonDecode(resp.body, statusCode: resp.statusCode);
    } catch (e) {
      return {'success': false, 'error': _formatFriendlyError(e)};
    }
  }

  // ==========================================
  // BACKEND-CENTRIC FINANCE & LEDGER SERVICES
  // ==========================================

  /// Record expense via backend
  Future<Map<String, dynamic>> createExpenseBackend({
    required String name,
    required int amount,
    String? date,
    String? clientExpenseId,
  }) async {
    try {
      final uri = Uri.parse('$_dashboardUrl/api/expenses/create');
      final resp = await http
          .post(
            uri,
            headers: {'Content-Type': 'application/json'},
            body: json.encode({
              'name': name,
              'amount': amount,
              'date': date,
              if (clientExpenseId != null && clientExpenseId.isNotEmpty)
                'client_expense_id': clientExpenseId,
            }),
          )
          .timeout(const Duration(seconds: 8));

      final decoded = _safeJsonDecode(resp.body, statusCode: resp.statusCode);
      decoded['reached_backend'] = true;
      return decoded;
    } catch (e) {
      return {
        'success': false,
        'reached_backend': false,
        'error': _formatFriendlyError(e),
      };
    }
  }

  /// Get verified financial ledger summary from backend
  Future<Map<String, dynamic>?> getLedgerSummaryBackend({
    String? startDate,
    String? endDate,
    String? date,
  }) async {
    try {
      String query = '';
      if (startDate != null && endDate != null) {
        query = '?start_date=$startDate&end_date=$endDate';
      } else if (date != null) {
        query = '?date=$date';
      }
      final uri = Uri.parse('$_dashboardUrl/api/ledger/summary$query');
      final resp = await http.get(uri).timeout(const Duration(seconds: 8));
      if (resp.statusCode == 200) {
        final data = _safeJsonDecode(resp.body, statusCode: resp.statusCode);
        return data['summary'] as Map<String, dynamic>?;
      }
    } catch (e) {
      print('Error getting ledger summary from backend: $e');
    }
    return null;
  }
}
