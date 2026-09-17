import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import '../../utils/globals.dart';
import '../../services/machine_status_service.dart';

class DebugConsoleScreen extends StatefulWidget {
  const DebugConsoleScreen({super.key});

  @override
  State<DebugConsoleScreen> createState() => _DebugConsoleScreenState();
}

class _DebugConsoleScreenState extends State<DebugConsoleScreen> {
  final List<Map<String, dynamic>> _logs = [];
  final ScrollController _scrollController = ScrollController();
  final TextEditingController _searchController = TextEditingController();

  http.Client? _client;
  StreamSubscription? _streamSub;
  bool _isConnected = false;
  bool _autoScroll = true;
  String _selectedFilter = 'SEMUA';
  String _searchQuery = '';
  bool _isDiagnosticRunning = false;
  String _connectedUrl = '';

  List<String> get _candidateApiUrls {
    final urls = <String>[];
    String primary = MachineStatusService.instance.baseUrl.trim();
    if (primary.endsWith('/')) {
      primary = primary.substring(0, primary.length - 1);
    }
    if (primary.isNotEmpty) {
      urls.add(primary);
    }

    if (!urls.contains('http://127.0.0.1:5001')) {
      urls.add('http://127.0.0.1:5001');
    }
    if (!urls.contains('http://localhost:5001')) {
      urls.add('http://localhost:5001');
    }
    return urls;
  }

  Timer? _reconnectTimer;

  final List<String> _filterCategories = [
    'SEMUA',
    '[Tuya]',
    '[LG]',
    '[SSE]',
    '[WA]',
    '[DB]',
    '[SmartPoll]',
    '[Error]',
  ];

  @override
  void initState() {
    super.initState();
    _fetchHistoricalLogs();
    _startLiveStream();
    _searchController.addListener(() {
      setState(() {
        _searchQuery = _searchController.text.trim().toLowerCase();
      });
    });
  }

  @override
  void dispose() {
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _stopLiveStream();
    _scrollController.dispose();
    _searchController.dispose();
    super.dispose();
  }

  void _stopLiveStream() {
    _streamSub?.cancel();
    _streamSub = null;
    _client?.close();
    _client = null;
    _isConnected = false;
  }

  Future<void> _fetchHistoricalLogs() async {
    for (final baseUrl in _candidateApiUrls) {
      try {
        final res = await http.get(Uri.parse('$baseUrl/api/debug/logs')).timeout(const Duration(seconds: 3));
        if (res.statusCode == 200) {
          final data = json.decode(res.body);
          if (data['success'] == true && data['logs'] is List) {
            final fetched = List<Map<String, dynamic>>.from(data['logs']);
            if (mounted) {
              setState(() {
                _logs.clear();
                _logs.addAll(fetched);
                if (_logs.length > 1500) {
                  _logs.removeRange(0, _logs.length - 1500);
                }
              });
              if (_autoScroll) {
                _scrollToBottom();
              }
            }
            return;
          }
        }
      } catch (_) {}
    }
  }

  void _scheduleReconnect() {
    if (!mounted) return;
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(const Duration(seconds: 3), () {
      if (mounted && !_isConnected) {
        _startLiveStream();
      }
    });
  }

  Future<void> _startLiveStream() async {
    _stopLiveStream();
    _reconnectTimer?.cancel();

    for (final baseUrl in _candidateApiUrls) {
      try {
        final client = http.Client();
        final request = http.Request('GET', Uri.parse('$baseUrl/api/debug/stream'));
        request.headers['Accept'] = 'text/event-stream';
        request.headers['Cache-Control'] = 'no-cache';

        final response = await client.send(request);
        if (response.statusCode == 200) {
          _client = client;
          if (mounted) {
            setState(() {
              _isConnected = true;
              _connectedUrl = baseUrl;
            });
          }

          _streamSub = response.stream
              .transform(utf8.decoder)
              .transform(const LineSplitter())
              .listen(
            (line) {
              if (line.startsWith('data: ')) {
                final jsonStr = line.substring(6).trim();
                if (jsonStr.isNotEmpty) {
                  try {
                    final logData = json.decode(jsonStr) as Map<String, dynamic>;
                    if (mounted) {
                      setState(() {
                        _logs.add(logData);
                        if (_logs.length > 1500) {
                          _logs.removeAt(0);
                        }
                      });
                      if (_autoScroll) {
                        _scrollToBottom();
                      }
                    }
                  } catch (_) {}
                }
              }
            },
            onError: (e) {
              if (mounted) {
                setState(() => _isConnected = false);
                _scheduleReconnect();
              }
            },
            onDone: () {
              if (mounted) {
                setState(() => _isConnected = false);
                _scheduleReconnect();
              }
            },
            cancelOnError: false,
          );
          return;
        } else {
          client.close();
        }
      } catch (_) {}
    }

    if (mounted) {
      setState(() => _isConnected = false);
      _scheduleReconnect();
    }
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scrollController.hasClients) {
        _scrollController.animateTo(
          _scrollController.position.maxScrollExtent,
          duration: const Duration(milliseconds: 100),
          curve: Curves.easeOut,
        );
      }
    });
  }

  Future<void> _clearLogs() async {
    setState(() => _logs.clear());
    final targetUrl = _connectedUrl.isNotEmpty ? _connectedUrl : _candidateApiUrls.first;
    try {
      await http.post(Uri.parse('$targetUrl/api/debug/clear')).timeout(const Duration(seconds: 3));
      Globals.showSuccessSnackBar('Buffer log berhasil dibersihkan.');
    } catch (_) {}
  }

  Future<void> _runDiagnostics() async {
    setState(() => _isDiagnosticRunning = true);
    final targetUrl = _connectedUrl.isNotEmpty ? _connectedUrl : _candidateApiUrls.first;
    try {
      await http.post(Uri.parse('$targetUrl/api/debug/run-diagnostics')).timeout(const Duration(seconds: 4));
      Globals.showSuccessSnackBar('Audit diagnostik hardware & LAN dimulai. Pantau log terminal di bawah...');
    } catch (e) {
      Globals.showWarningSnackBar('Gagal menjalankan diagnostik: $e');
    } finally {
      if (mounted) setState(() => _isDiagnosticRunning = false);
    }
  }

  void _copyAllLogs(List<Map<String, dynamic>> filtered) {
    if (filtered.isEmpty) return;
    final text = filtered.map((e) => "[${e['time']}] ${e['msg']}").join("\n");
    Clipboard.setData(ClipboardData(text: text));
    Globals.showSuccessSnackBar('Berhasil menyalin ${filtered.length} baris log ke Clipboard.');
  }

  List<Map<String, dynamic>> _getFilteredLogs() {
    return _logs.where((entry) {
      final msg = (entry['msg'] ?? '').toString();
      final msgLower = msg.toLowerCase();

      // 1. Tag category filter
      if (_selectedFilter != 'SEMUA') {
        if (_selectedFilter == '[Error]') {
          if (!msgLower.contains('error') && !msgLower.contains('exception') && !msgLower.contains('failed') && entry['type'] != 'stderr') {
            return false;
          }
        } else {
          final tag = _selectedFilter.replaceAll('[', '').replaceAll(']', '').toLowerCase();
          if (!msgLower.contains(tag)) {
            return false;
          }
        }
      }

      // 2. Search query filter
      if (_searchQuery.isNotEmpty) {
        return msgLower.contains(_searchQuery);
      }

      return true;
    }).toList();
  }

  Color _getLogColor(String msg, String streamType) {
    final lower = msg.toLowerCase();
    if (streamType == 'stderr' || lower.contains('error') || lower.contains('failed') || lower.contains('exception')) {
      return const Color(0xFFF87171); // Red 400
    }
    if (lower.contains('warning') || lower.contains('rate limit') || lower.contains('cooldown') || lower.contains('offline')) {
      return const Color(0xFFFBBF24); // Amber 400
    }
    if (lower.contains('success') || lower.contains('found') || lower.contains('connected') || lower.contains('probe')) {
      return const Color(0xFF34D399); // Emerald 400
    }
    if (lower.contains('[tuya') || lower.contains('[bardi')) {
      return const Color(0xFF38BDF8); // Sky 400
    }
    if (lower.contains('[lg') || lower.contains('[smartpoll')) {
      return const Color(0xFFA78BFA); // Violet 400
    }
    if (lower.contains('[sse') || lower.contains('[wa')) {
      return const Color(0xFFF472B6); // Pink 400
    }
    return const Color(0xFFE2E8F0); // Slate 200
  }

  @override
  Widget build(BuildContext context) {
    final filteredLogs = _getFilteredLogs();

    return Scaffold(
      backgroundColor: const Color(0xFF090D16), // Dark terminal background
      appBar: AppBar(
        backgroundColor: const Color(0xFF0F172A),
        elevation: 0,
        leading: IconButton(
          icon: const Icon(Icons.arrow_back_rounded, color: Colors.white, size: 22),
          onPressed: () => Navigator.pop(context),
          tooltip: 'Kembali (Esc)',
        ),
        title: Row(
          children: [
            Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: const Color(0xFF1E293B),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: const Color(0xFF334155)),
              ),
              child: const Icon(Icons.terminal_rounded, color: Color(0xFF38BDF8), size: 20),
            ),
            const SizedBox(width: 12),
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'TERMINAL DEBUG & LOG SISTEM REAL-TIME',
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w900, color: Colors.white, letterSpacing: -0.2),
                ),
                const SizedBox(height: 1),
                Row(
                  children: [
                    Container(
                      width: 8,
                      height: 8,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: _isConnected ? const Color(0xFF10B981) : const Color(0xFFEF4444),
                        boxShadow: [
                          BoxShadow(
                            color: (_isConnected ? const Color(0xFF10B981) : const Color(0xFFEF4444)).withValues(alpha: 0.6),
                            blurRadius: 6,
                          )
                        ],
                      ),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      _isConnected
                          ? 'LIVE STREAM AKTIF (${_connectedUrl.replaceAll('http://', '')})'
                          : 'TERPUTUS / RECONNECTING... (${_candidateApiUrls.first.replaceAll('http://', '')})',
                      style: TextStyle(
                        fontSize: 11,
                        color: _isConnected ? const Color(0xFF34D399) : const Color(0xFFF87171),
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ],
        ),
        actions: [
          // Diagnostics Button
          ElevatedButton.icon(
            onPressed: _isDiagnosticRunning ? null : _runDiagnostics,
            icon: _isDiagnosticRunning
                ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                : const Icon(Icons.troubleshoot_rounded, size: 16, color: Colors.white),
            label: const Text('Test Audit Hardware (Probe)', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.bold)),
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFF2563EB),
              foregroundColor: Colors.white,
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
            ),
          ),
          const SizedBox(width: 10),

          // Reconnect Button if disconnected
          // Reconnect / Refresh Button
          IconButton(
            icon: const Icon(Icons.refresh_rounded, color: Color(0xFF38BDF8), size: 20),
            tooltip: 'Sambungkan Ulang Stream & Muat Ulang Log',
            onPressed: () {
              _fetchHistoricalLogs();
              _startLiveStream();
            },
          ),

          // Copy Button
          IconButton(
            icon: const Icon(Icons.copy_rounded, color: Color(0xFF94A3B8), size: 20),
            tooltip: 'Salin Semua Log',
            onPressed: () => _copyAllLogs(filteredLogs),
          ),

          // Clear Button
          IconButton(
            icon: const Icon(Icons.delete_sweep_rounded, color: Color(0xFFF87171), size: 20),
            tooltip: 'Bersihkan Layar Log',
            onPressed: _clearLogs,
          ),
          const SizedBox(width: 12),
        ],
      ),
      body: Column(
        children: [
          // 1. TOOLBAR: FILTERS, SEARCH, AUTO-SCROLL
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            decoration: const BoxDecoration(
              color: Color(0xFF0F172A),
              border: Border(bottom: BorderSide(color: Color(0xFF1E293B))),
            ),
            child: Row(
              children: [
                // Filter Categories Chips
                Expanded(
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: _filterCategories.map((cat) {
                        final isSelected = _selectedFilter == cat;
                        return Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: InkWell(
                            onTap: () => setState(() => _selectedFilter = cat),
                            borderRadius: BorderRadius.circular(6),
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                              decoration: BoxDecoration(
                                color: isSelected ? const Color(0xFF2563EB) : const Color(0xFF1E293B),
                                borderRadius: BorderRadius.circular(6),
                                border: Border.all(
                                  color: isSelected ? const Color(0xFF3B82F6) : const Color(0xFF334155),
                                ),
                              ),
                              child: Text(
                                cat,
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w800,
                                  color: isSelected ? Colors.white : const Color(0xFF94A3B8),
                                ),
                              ),
                            ),
                          ),
                        );
                      }).toList(),
                    ),
                  ),
                ),
                const SizedBox(width: 12),

                // Search Input Box
                SizedBox(
                  width: 240,
                  height: 36,
                  child: TextField(
                    controller: _searchController,
                    style: const TextStyle(fontSize: 12, color: Colors.white, fontFamily: 'monospace'),
                    decoration: InputDecoration(
                      hintText: 'Cari keyword log...',
                      hintStyle: const TextStyle(fontSize: 11.5, color: Color(0xFF64748B)),
                      prefixIcon: const Icon(Icons.search_rounded, size: 16, color: Color(0xFF64748B)),
                      suffixIcon: _searchController.text.isNotEmpty
                          ? IconButton(
                              icon: const Icon(Icons.clear_rounded, size: 14, color: Color(0xFF64748B)),
                              onPressed: () => _searchController.clear(),
                            )
                          : null,
                      filled: true,
                      fillColor: const Color(0xFF1E293B),
                      contentPadding: const EdgeInsets.symmetric(vertical: 6),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(6),
                        borderSide: const BorderSide(color: Color(0xFF334155)),
                      ),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(6),
                        borderSide: const BorderSide(color: Color(0xFF334155)),
                      ),
                      focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(6),
                        borderSide: const BorderSide(color: Color(0xFF38BDF8)),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 10),

                // Auto-Scroll Toggle Button
                InkWell(
                  onTap: () {
                    setState(() => _autoScroll = !_autoScroll);
                    if (_autoScroll) _scrollToBottom();
                  },
                  borderRadius: BorderRadius.circular(6),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                    decoration: BoxDecoration(
                      color: _autoScroll ? const Color(0xFF065F46) : const Color(0xFF1E293B),
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(
                        color: _autoScroll ? const Color(0xFF10B981) : const Color(0xFF334155),
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          _autoScroll ? Icons.lock_clock_rounded : Icons.pause_circle_outline_rounded,
                          size: 14,
                          color: _autoScroll ? const Color(0xFF34D399) : const Color(0xFF94A3B8),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          _autoScroll ? 'Auto-Scroll: ON' : 'Auto-Scroll: OFF',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.bold,
                            color: _autoScroll ? Colors.white : const Color(0xFF94A3B8),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 8),

                // Line Counter Badge
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
                  decoration: BoxDecoration(
                    color: const Color(0xFF1E293B),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    '${filteredLogs.length} Baris',
                    style: const TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: Color(0xFF94A3B8)),
                  ),
                ),
              ],
            ),
          ),

          // 2. TERMINAL LOG VIEWPORT
          Expanded(
            child: Container(
              color: const Color(0xFF090D16),
              child: filteredLogs.isEmpty
                  ? Center(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(Icons.terminal_rounded, size: 48, color: Colors.grey[800]),
                          const SizedBox(height: 12),
                          const Text(
                            'Belum ada log tercatat atau filter tidak cocok.',
                            style: TextStyle(fontSize: 13, color: Color(0xFF64748B), fontFamily: 'monospace'),
                          ),
                          const SizedBox(height: 4),
                          const Text(
                            'Log Python stdout/stderr akan otomatis mengalir saat ada aktivitas server.',
                            style: TextStyle(fontSize: 11.5, color: Color(0xFF475569)),
                          ),
                        ],
                      ),
                    )
                  : SelectionArea(
                      child: ListView.builder(
                        controller: _scrollController,
                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                        itemCount: filteredLogs.length,
                        itemBuilder: (context, index) {
                          final log = filteredLogs[index];
                          final timeStr = log['time'] ?? '--:--:--';
                          final msg = log['msg'] ?? '';
                          final streamType = log['type'] ?? 'stdout';
                          final color = _getLogColor(msg, streamType);

                          return Padding(
                            padding: const EdgeInsets.symmetric(vertical: 2.0),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                // Line Number / Timestamp
                                SizedBox(
                                  width: 65,
                                  child: Text(
                                    timeStr,
                                    style: const TextStyle(
                                      fontFamily: 'monospace',
                                      fontSize: 11.5,
                                      color: Color(0xFF475569),
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 8),

                                // Log Message Body
                                Expanded(
                                  child: Text(
                                    msg,
                                    style: TextStyle(
                                      fontFamily: 'monospace',
                                      fontSize: 12.5,
                                      color: color,
                                      height: 1.35,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          );
                        },
                      ),
                    ),
            ),
          ),
        ],
      ),
    );
  }
}
