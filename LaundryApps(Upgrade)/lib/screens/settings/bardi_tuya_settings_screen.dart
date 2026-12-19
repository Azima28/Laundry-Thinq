import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'dart:convert';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:laundry_apps/database/models/database_helper.dart';
import 'package:laundry_apps/services/backend_services_manager.dart';
import 'package:laundry_apps/services/machine_status_service.dart';

class BardiTuyaSettingsScreen extends StatefulWidget {
  const BardiTuyaSettingsScreen({Key? key}) : super(key: key);

  @override
  State<BardiTuyaSettingsScreen> createState() => _BardiTuyaSettingsScreenState();
}

class _BardiTuyaSettingsScreenState extends State<BardiTuyaSettingsScreen> {
  final _accessIdCtrl = TextEditingController();
  final _accessSecretCtrl = TextEditingController();
  final _appUidCtrl = TextEditingController();
  final _endpointCtrl = TextEditingController(text: 'https://openapi.tuyaus.com');
  final _dryerDurationCtrl = TextEditingController(text: '45');

  bool _isLoading = false;
  bool _isConnected = false;
  String _apiBaseUrl = 'http://127.0.0.1:5001/';

  // Dryer runtime settings
  int _dryerDurationMinutes = 45;
  bool _dryerAlwaysOn = false;

  List<dynamic> _scannedPlugs = [];
  bool _isScanning = false;

  List<Map<String, dynamic>> _allMachinesList = [];
  List<Map<String, dynamic>> _dryerMachinesList = [];
  bool _isMachinesLoading = false;
  bool _isReordering = false;

  final Color primaryColor = const Color(0xFF4E80EE);
  final Color tuyaColor = const Color(0xFFFF5500); // Orange Tuya
  final Color backgroundColor = const Color(0xFFF8FAFC);

  @override
  void initState() {
    super.initState();
    _loadBaseUrlAndStatus();
  }

  @override
  void dispose() {
    _accessIdCtrl.dispose();
    _accessSecretCtrl.dispose();
    _appUidCtrl.dispose();
    _endpointCtrl.dispose();
    _dryerDurationCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadBaseUrlAndStatus() async {
    final baseUrl = MachineStatusService.instance.baseUrl;
    setState(() {
      _apiBaseUrl = baseUrl.endsWith('/') ? baseUrl : '$baseUrl/';
    });
    await _fetchCredentialsAndStatus();
    await _loadSavedPlugs();
    await _loadDryerMachines();
  }

  Future<void> _loadSavedPlugs() async {
    try {
      final response = await http
          .get(Uri.parse('${_apiBaseUrl}api/tuya/devices'))
          .timeout(const Duration(seconds: 5));
      if (response.statusCode == 200) {
        final data = json.decode(response.body);
        final List<dynamic> devices = (data is Map && data['devices'] is List)
            ? List<dynamic>.from(data['devices'] as List)
            : [];
        if (mounted && devices.isNotEmpty) {
          setState(() {
            _scannedPlugs = devices;
          });
        }
      }
    } catch (e) {
      debugPrint('[BardiTuyaSettings] Error loading saved plugs: $e');
    }
  }

  Future<void> _fetchCredentialsAndStatus() async {
    setState(() => _isLoading = true);
    try {
      await BackendServicesManager.instance.isBackendReady(timeout: const Duration(seconds: 4));
      final response = await http.get(Uri.parse('${_apiBaseUrl}api/tuya/settings')).timeout(const Duration(seconds: 5));
      if (response.statusCode == 200) {
        final data = json.decode(response.body);
        if (data['success'] == true) {
          setState(() {
            _accessIdCtrl.text = data['access_id'] ?? '';
            _accessSecretCtrl.text = data['access_secret'] ?? '';
            _appUidCtrl.text = data['app_uid'] ?? '';
            _endpointCtrl.text = data['endpoint'] ?? 'https://openapi.tuyaus.com';
            _dryerDurationMinutes = data['dryer_duration_minutes'] ?? 45;
            _dryerAlwaysOn = data['dryer_always_on'] ?? false;
            _dryerDurationCtrl.text = _dryerDurationMinutes.toString();

            _isConnected = _accessIdCtrl.text.isNotEmpty && _accessSecretCtrl.text.isNotEmpty && _appUidCtrl.text.isNotEmpty;
          });
        }
      }
    } catch (e) {
      debugPrint('[BardiTuyaSettings] Error fetching credentials: $e');
    } finally {
      setState(() => _isLoading = false);
    }
  }

  Future<void> _saveDryerOperationalSettings() async {
    final int parsed = int.tryParse(_dryerDurationCtrl.text.trim()) ?? 45;
    setState(() {
      _dryerDurationMinutes = parsed > 0 ? parsed : 45;
    });
    try {
      // Only send operational dryer fields so backend preserves existing Cloud credentials & regional endpoint.
      final payload = <String, dynamic>{
        'dryer_duration_minutes': _dryerDurationMinutes,
        'dryer_always_on': _dryerAlwaysOn,
      };
      final response = await http.post(
        Uri.parse('${_apiBaseUrl}api/tuya/settings'),
        headers: {'Content-Type': 'application/json'},
        body: json.encode(payload),
      ).timeout(const Duration(seconds: 5));

      if (response.statusCode == 200) {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setInt('dryer_duration_minutes', _dryerDurationMinutes);
        await prefs.setBool('dryer_always_on', _dryerAlwaysOn);
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Pengaturan durasi pengering berhasil disimpan.'), backgroundColor: Colors.green),
          );
        }
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Gagal menyimpan durasi: $e'), backgroundColor: Colors.red),
        );
      }
    }
  }

  bool _isDryerMachine(Map<String, dynamic> m) {
    final prov = (m['provider'] ?? '').toString().toLowerCase().trim();
    if (prov == 'lg_thinq') return false;
    final mType = (m['machine_type'] ?? '').toString().toLowerCase();
    final key = (m['key'] ?? '').toString().toLowerCase();
    return mType == 'pengering' || key == 'pengering';
  }

  Future<void> _loadDryerMachines() async {
    setState(() => _isMachinesLoading = true);
    try {
      bool loadedFromApi = false;
      try {
        final response = await http.get(Uri.parse('${_apiBaseUrl}api/machines')).timeout(const Duration(seconds: 10));
        if (response.statusCode == 200) {
          final List<dynamic> data = json.decode(response.body);
          if (mounted) {
            final all = List<Map<String, dynamic>>.from(data);
            setState(() {
              _allMachinesList = all;
              _dryerMachinesList = all.where(_isDryerMachine).toList();
            });
          }
          loadedFromApi = true;
        }
      } catch (e) {
        debugPrint('[BardiTuyaSettings] Error loading dryer machines from API, fallback ke DB lokal: $e');
      }

      if (!loadedFromApi) {
        final localAll = await DatabaseHelper.instance.getAllMachines();
        if (mounted) {
          final allMaps = localAll.map((m) => m.toMap()).toList();
          setState(() {
            _allMachinesList = allMaps;
            _dryerMachinesList = allMaps.where(_isDryerMachine).toList();
          });
        }
      }
    } catch (e) {
      debugPrint('[BardiTuyaSettings] Error loading dryer machines from local DB: $e');
    } finally {
      if (mounted) setState(() => _isMachinesLoading = false);
    }
  }

  Future<void> _saveCredentials() async {
    final accessId = _accessIdCtrl.text.trim();
    final accessSecret = _accessSecretCtrl.text.trim();
    final appUid = _appUidCtrl.text.trim();
    final endpoint = _endpointCtrl.text.trim();

    if (accessId.isEmpty || accessSecret.isEmpty || appUid.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Harap lengkapi semua kolom kredensial!'),
          backgroundColor: Colors.redAccent,
        ),
      );
      return;
    }

    setState(() => _isLoading = true);
    try {
      final response = await http
          .post(
            Uri.parse('${_apiBaseUrl}api/tuya/settings'),
            headers: {'Content-Type': 'application/json'},
            body: json.encode({
              'access_id': accessId,
              'access_secret': accessSecret,
              'app_uid': appUid,
              'endpoint': endpoint,
            }),
          )
          .timeout(const Duration(seconds: 5));

      if (response.statusCode == 200) {
        final data = json.decode(response.body);
        if (data['success'] == true) {
          setState(() => _isConnected = true);
          MachineStatusService.instance.pollNow();
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Kredensial Tuya Bardi berhasil disimpan.'),
              backgroundColor: Colors.green,
            ),
          );
        } else {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('Gagal menyimpan: ${data['error']}'),
              backgroundColor: Colors.redAccent,
            ),
          );
        }
      }
    } catch (e) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Koneksi server error: $e'),
          backgroundColor: Colors.redAccent,
        ),
      );
    } finally {
      setState(() => _isLoading = false);
    }
  }

  Future<void> _syncAndScanDevices() async {
    final accessId = _accessIdCtrl.text.trim();
    final accessSecret = _accessSecretCtrl.text.trim();
    final appUid = _appUidCtrl.text.trim();
    final endpoint = _endpointCtrl.text.trim();

    if (accessId.isEmpty || accessSecret.isEmpty || appUid.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Harap simpan kredensial terlebih dahulu sebelum men-scan!'),
          backgroundColor: Colors.redAccent,
        ),
      );
      return;
    }

    setState(() => _isScanning = true);
    try {
      final response = await http
          .post(
            Uri.parse('${_apiBaseUrl}api/tuya/sync-keys'),
            headers: {'Content-Type': 'application/json'},
            body: json.encode({
              'access_id': accessId,
              'access_secret': accessSecret,
              'app_uid': appUid,
              'endpoint': endpoint,
            }),
          )
          .timeout(const Duration(seconds: 15));

      dynamic data;
      try {
        data = json.decode(response.body);
      } catch (_) {}

      if (response.statusCode == 200 && data != null && data['success'] == true) {
        final List<dynamic> devices = data['devices'] ?? [];
        if (mounted) {
          setState(() {
            _scannedPlugs = devices;
            _isConnected = true;
          });
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('Berhasil mensinkronkan ${devices.length} stopkontak Bardi (kategori cz).'),
              backgroundColor: Colors.green,
            ),
          );
        }
        await _loadDryerMachines();
        MachineStatusService.instance.pollNow();
      } else {
        final errorMsg = (data is Map && data['error'] != null)
            ? data['error']
            : 'Server Error: HTTP ${response.statusCode}';
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Sinkronisasi gagal: $errorMsg'),
            backgroundColor: Colors.redAccent,
          ),
        );
      }
    } catch (e) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Error sinkronisasi: $e'),
          backgroundColor: Colors.redAccent,
        ),
      );
    } finally {
      setState(() => _isScanning = false);
    }
  }

  Future<void> _saveMachine(
    String name,
    String url,
    String key, {
    int? id,
    String? provider,
    String? externalId,
  }) async {
    setState(() => _isMachinesLoading = true);
    try {
      final response = await http.post(
        Uri.parse('${_apiBaseUrl}api/machines'),
        headers: {'Content-Type': 'application/json'},
        body: json.encode({
          'name': name,
          'url': url,
          'key': key,
          if (id != null) 'id': id,
          if (provider != null) 'provider': provider,
          if (externalId != null) 'external_id': externalId,
        }),
      ).timeout(const Duration(seconds: 10));

      if (response.statusCode == 200) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Mesin pengering berhasil disimpan.'), backgroundColor: Colors.green),
          );
        }
        await _loadDryerMachines();
        MachineStatusService.instance.pollNow();
      } else {
        String err = 'Gagal menyimpan (HTTP ${response.statusCode})';
        try {
          final parsed = json.decode(response.body);
          if (parsed is Map && parsed['error'] != null) {
            err = parsed['error'].toString();
          }
        } catch (_) {}
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Error: $err'), backgroundColor: Colors.red),
          );
        }
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Error: $e'), backgroundColor: Colors.red),
        );
      }
    } finally {
      if (mounted) setState(() => _isMachinesLoading = false);
    }
  }

  Future<void> _deleteMachine(int id) async {
    setState(() => _isMachinesLoading = true);
    try {
      final response = await http.delete(
        Uri.parse('${_apiBaseUrl}api/machines/$id'),
      ).timeout(const Duration(seconds: 10));

      if (response.statusCode == 200) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Mesin pengering berhasil dihapus.'), backgroundColor: Colors.green),
          );
        }
        await _loadDryerMachines();
        MachineStatusService.instance.pollNow();
      } else {
        String err = 'Gagal menghapus mesin pengering (HTTP ${response.statusCode}).';
        try {
          final parsed = json.decode(response.body);
          if (parsed is Map && parsed['error'] != null) {
            err = parsed['error'].toString();
          }
        } catch (_) {}
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(err), backgroundColor: Colors.red),
          );
        }
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Error: $e'), backgroundColor: Colors.red),
        );
      }
    } finally {
      if (mounted) setState(() => _isMachinesLoading = false);
    }
  }

  Future<void> _moveMachine(int oldIndex, int newIndex) async {
    if (_isReordering ||
        oldIndex < 0 ||
        newIndex < 0 ||
        oldIndex >= _dryerMachinesList.length ||
        newIndex >= _dryerMachinesList.length ||
        oldIndex == newIndex) {
      return;
    }
    _isReordering = true;
    try {
      setState(() {
        final item = _dryerMachinesList.removeAt(oldIndex);
        _dryerMachinesList.insert(newIndex, item);
      });

      final List<int> idsList = [];
      try {
        // Pertahankan urutan semua mesin non-Tuya/non-pengering-Bardi (mesin cuci + pengering LG ThinQ)
        final allLocal = await DatabaseHelper.instance.getAllMachines();
        for (final m in allLocal) {
          if (!_isDryerMachine(m.toMap()) && m.id != null) {
            idsList.add(m.id!);
          }
        }
        idsList.addAll(_dryerMachinesList.map((m) => m['id']).whereType<int>());

        await DatabaseHelper.instance.reorderMachines(idsList);
        final prefs = await SharedPreferences.getInstance();
        await prefs.remove('machines_order_cuci');
        await prefs.remove('machines_order_pengering');
      } catch (e) {
        debugPrint('[BardiTuyaSettings] Error menyimpan susunan urutan ke SQLite: $e');
      }

      if (idsList.isEmpty) return;
      try {
        final reorderResponse = await http.post(
          Uri.parse('${_apiBaseUrl}api/machines/reorder'),
          headers: {'Content-Type': 'application/json'},
          body: json.encode({'ids': idsList}),
        ).timeout(const Duration(seconds: 5));

        if (reorderResponse.statusCode != 200) {
          debugPrint('[BardiTuyaSettings] Gagal menyinkronkan susunan urutan mesin ke API.');
        }
      } catch (e) {
        debugPrint('[BardiTuyaSettings] Error menyinkronkan susunan urutan ke API: $e');
      }
    } finally {
      _isReordering = false;
    }
  }

  String _plugIdOf(dynamic d) =>
      (d is Map ? (d['id'] ?? d['device_id'] ?? '') : '').toString().trim();

  String _plugTail4(String id) =>
      id.length > 4 ? id.substring(id.length - 4) : id;

  String _shortPlugId(String id) => id.length > 10
      ? '${id.substring(0, 6)}...${id.substring(id.length - 4)}'
      : id;

  bool _isDryerManual(Map<String, dynamic> m) {
    final prov = (m['provider'] ?? '').toString().toLowerCase().trim();
    final extId = (m['external_id'] ?? '').toString().trim();
    final url = (m['url'] ?? '-').toString().trim();
    return prov != 'tuya' && extId.isEmpty && (url.isEmpty || url == '-');
  }

  Set<String> _duplicatePlugNames() {
    final counts = <String, int>{};
    for (final d in _scannedPlugs) {
      final key = ((d['name'] ?? '').toString().trim().toLowerCase());
      if (key.isEmpty) continue;
      counts[key] = (counts[key] ?? 0) + 1;
    }
    return counts.entries.where((e) => e.value > 1).map((e) => e.key).toSet();
  }

  String _plugKeyForDropdown(dynamic d) {
    final id = _plugIdOf(d);
    if (id.isNotEmpty) return id;
    return (d['name'] ?? '').toString().replaceAll(' ', '_');
  }

  String _plugDropdownLabel(dynamic d, Set<String> dupNames) {
    final name = (d['name'] ?? 'Bardi Smartplug').toString();
    final id = _plugIdOf(d);
    if (id.isEmpty) return name;
    final isDup = dupNames.contains(name.trim().toLowerCase());
    return isDup
        ? '$name (ID: ...${_plugTail4(id)}) [DUPLIKAT]'
        : '$name (ID: ...${_plugTail4(id)})';
  }

  void _showAddMachineDialog() {
    final nameCtrl = TextEditingController();
    String source = 'manual';
    String? selectedPlugKey;
    final dupNames = _duplicatePlugNames();

    final usedExtIds = _dryerMachinesList
        .map((m) => (m['external_id'] ?? '').toString().trim())
        .where((s) => s.isNotEmpty)
        .toSet();
    final usedLegacyUrls = _dryerMachinesList
        .where((m) => (m['external_id'] ?? '').toString().trim().isEmpty)
        .map((m) => (m['url'] ?? '').toString().replaceAll(' ', '_').toLowerCase())
        .where((s) => s.isNotEmpty && s != '-')
        .toSet();

    final seenAddKeys = <String>{};
    final availablePlugs = _scannedPlugs.where((d) {
      final id = _plugIdOf(d);
      final rawUrlNorm = (d['name'] ?? '').toString().replaceAll(' ', '_').toLowerCase();
      if (id.isNotEmpty && usedExtIds.contains(id)) return false;
      if (id.isEmpty && usedLegacyUrls.contains(rawUrlNorm)) return false;
      if (id.isNotEmpty &&
          usedLegacyUrls.contains(rawUrlNorm) &&
          !dupNames.contains((d['name'] ?? '').toString().trim().toLowerCase())) {
        return false;
      }
      return seenAddKeys.add(_plugKeyForDropdown(d));
    }).toList();

    String? autoFilledName;
    bool submitting = false;
    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (context, setModalState) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          title: const Text('Tambah Pengering Baru', style: TextStyle(fontWeight: FontWeight.bold)),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TextField(
                  controller: nameCtrl,
                  decoration: InputDecoration(
                    labelText: 'Nama Pengering (Kasir UI)',
                    hintText: source == 'manual'
                        ? 'e.g. Pengering A'
                        : 'Kosongkan untuk pakai nama stopkontak',
                    border: const OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 16),
                const Text('Sumber Integrasi:', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: Color(0xFF475569))),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: RadioListTile<String>(
                        title: const Text('Manual', style: TextStyle(fontSize: 12)),
                        value: 'manual',
                        groupValue: source,
                        contentPadding: EdgeInsets.zero,
                        onChanged: (val) {
                          if (val != null) {
                            setModalState(() => source = val);
                          }
                        },
                      ),
                    ),
                    Expanded(
                      child: RadioListTile<String>(
                        title: const Text('Bardi Tuya', style: TextStyle(fontSize: 12)),
                        value: 'tuya',
                        groupValue: source,
                        contentPadding: EdgeInsets.zero,
                        onChanged: (val) {
                          if (val != null) {
                            setModalState(() => source = val);
                          }
                        },
                      ),
                    ),
                  ],
                ),
                if (source == 'tuya') ...[
                  const SizedBox(height: 12),
                  availablePlugs.isEmpty
                      ? const Text(
                          'Belum ada stopkontak Bardi baru yang tersedia. Klik tombol Scan di atas jika belum sinkronisasi.',
                          style: TextStyle(fontSize: 11, color: Colors.orange, fontStyle: FontStyle.italic),
                        )
                      : DropdownButtonFormField<String>(
                          value: selectedPlugKey,
                          isExpanded: true,
                          decoration: const InputDecoration(
                            labelText: 'Pilih Stopkontak Bardi',
                            border: OutlineInputBorder(),
                          ),
                          items: availablePlugs.map((d) {
                            return DropdownMenuItem<String>(
                              value: _plugKeyForDropdown(d),
                              child: Text(
                                _plugDropdownLabel(d, dupNames),
                                style: const TextStyle(fontSize: 12),
                                overflow: TextOverflow.ellipsis,
                              ),
                            );
                          }).toList(),
                          onChanged: (val) {
                            if (val != null) {
                              setModalState(() {
                                selectedPlugKey = val;
                                for (final d in availablePlugs) {
                                  if (_plugKeyForDropdown(d) == val) {
                                    final pName = (d['name'] ?? '').toString().trim();
                                    final extId = _plugIdOf(d);
                                    final isDup = dupNames.contains(pName.toLowerCase());
                                    final suggested = (isDup && extId.isNotEmpty)
                                        ? '$pName (${_plugTail4(extId)})'
                                        : pName;
                                    final curText = nameCtrl.text.trim();
                                    if (curText.isEmpty || curText == autoFilledName) {
                                      nameCtrl.text = suggested;
                                      autoFilledName = suggested;
                                    }
                                    break;
                                  }
                                }
                              });
                            }
                          },
                        ),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Batal'),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(backgroundColor: primaryColor),
              onPressed: () {
                if (submitting) return;
                if (source == 'manual') {
                  final name = nameCtrl.text.trim();
                  if (name.isEmpty) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('Nama pengering wajib diisi')),
                    );
                    return;
                  }
                  final duplicatePool = _allMachinesList.isNotEmpty ? _allMachinesList : _dryerMachinesList;
                  final duplicate = duplicatePool.any(
                    (m) =>
                        MachineStatusService.canonicalKey((m['name'] ?? '').toString()) ==
                        MachineStatusService.canonicalKey(name),
                  );
                  if (duplicate) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(content: Text('Nama "$name" sudah digunakan oleh mesin lain')),
                    );
                    return;
                  }
                  submitting = true;
                  _saveMachine(name, '-', 'pengering', provider: 'manual', externalId: '');
                } else {
                  if (selectedPlugKey == null) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('Harap pilih stopkontak Bardi')),
                    );
                    return;
                  }
                  dynamic matchingPlug;
                  for (final d in availablePlugs) {
                    if (_plugKeyForDropdown(d) == selectedPlugKey) {
                      matchingPlug = d;
                      break;
                    }
                  }
                  final plugName = (matchingPlug?['name'] ?? selectedPlugKey!).toString();
                  final extId = _plugIdOf(matchingPlug);
                  final isDup = dupNames.contains(plugName.trim().toLowerCase());
                  final typedName = nameCtrl.text.trim();
                  final finalName = typedName.isNotEmpty
                      ? typedName
                      : (isDup && extId.isNotEmpty
                          ? '$plugName (${_plugTail4(extId)})'
                          : plugName);
                  final duplicatePool = _allMachinesList.isNotEmpty ? _allMachinesList : _dryerMachinesList;
                  final duplicate = duplicatePool.any(
                    (m) =>
                        MachineStatusService.canonicalKey((m['name'] ?? '').toString()) ==
                        MachineStatusService.canonicalKey(finalName),
                  );
                  if (duplicate) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(content: Text('Nama "$finalName" sudah digunakan oleh mesin lain')),
                    );
                    return;
                  }
                  final baseUrl = plugName.replaceAll(' ', '_');
                  final finalUrl = (isDup && extId.isNotEmpty)
                      ? '${baseUrl}_${_plugTail4(extId)}'
                      : baseUrl;
                  submitting = true;
                  _saveMachine(
                    finalName,
                    finalUrl,
                    'pengering',
                    provider: 'tuya',
                    externalId: extId.isNotEmpty ? extId : null,
                  );
                }
                Navigator.pop(ctx);
              },
              child: const Text('Simpan', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
            ),
          ],
        ),
      ),
    );
  }

  void _showEditMachineDialog(Map<String, dynamic> machine) {
    final nameCtrl = TextEditingController(text: (machine['name'] ?? '').toString());
    final int id = machine['id'] as int;
    final initialUrl = (machine['url'] ?? '-').toString();
    final initialExtId = (machine['external_id'] ?? '').toString().trim();
    final bool initiallyTuya = !_isDryerManual(machine);
    String source = initiallyTuya ? 'tuya' : 'manual';
    final dupNames = _duplicatePlugNames();

    final usedExtIds = _dryerMachinesList
        .where((m) => m['id'] != id)
        .map((m) => (m['external_id'] ?? '').toString().trim())
        .where((s) => s.isNotEmpty)
        .toSet();
    final usedLegacyUrls = _dryerMachinesList
        .where((m) => m['id'] != id && (m['external_id'] ?? '').toString().trim().isEmpty)
        .map((m) => (m['url'] ?? '').toString().replaceAll(' ', '_').toLowerCase())
        .where((s) => s.isNotEmpty && s != '-')
        .toSet();
    final initialUrlNorm = initialUrl.replaceAll(' ', '_').toLowerCase();

    final seenEditKeys = <String>{};
    final availablePlugs = _scannedPlugs.where((d) {
      final dId = _plugIdOf(d);
      final rawUrlNorm = (d['name'] ?? '').toString().replaceAll(' ', '_').toLowerCase();
      final isCurrentByExt = initialExtId.isNotEmpty && dId == initialExtId;
      if (isCurrentByExt) return seenEditKeys.add(_plugKeyForDropdown(d));
      // NEVER allow a legacy row to steal a device_id already owned by another dryer!
      if (dId.isNotEmpty && usedExtIds.contains(dId)) return false;
      final isCurrentLegacy = initialExtId.isEmpty && initialUrl != '-' && rawUrlNorm == initialUrlNorm;
      if (isCurrentLegacy) return seenEditKeys.add(_plugKeyForDropdown(d));
      if (dId.isEmpty && usedLegacyUrls.contains(rawUrlNorm)) return false;
      if (dId.isNotEmpty &&
          usedLegacyUrls.contains(rawUrlNorm) &&
          !dupNames.contains((d['name'] ?? '').toString().trim().toLowerCase())) {
        return false;
      }
      return seenEditKeys.add(_plugKeyForDropdown(d));
    }).toList();

    final List<DropdownMenuItem<String>> dropdownItems = availablePlugs.map((d) {
      return DropdownMenuItem<String>(
        value: _plugKeyForDropdown(d),
        child: Text(
          _plugDropdownLabel(d, dupNames),
          style: const TextStyle(fontSize: 12),
          overflow: TextOverflow.ellipsis,
        ),
      );
    }).toList();

    // Always keep the machine's current Tuya mapping selectable even before scanning
    // or when the device was renamed in Tuya Cloud.
    String? initialSelectedKey;
    if (initiallyTuya) {
      for (final d in availablePlugs) {
        final dId = _plugIdOf(d);
        final rawUrlNorm = (d['name'] ?? '').toString().replaceAll(' ', '_').toLowerCase();
        if ((initialExtId.isNotEmpty && dId == initialExtId) ||
            (initialExtId.isEmpty && rawUrlNorm == initialUrlNorm)) {
          initialSelectedKey = _plugKeyForDropdown(d);
          break;
        }
      }
      if (initialSelectedKey == null) {
        initialSelectedKey = initialExtId.isNotEmpty ? initialExtId : initialUrl;
        final currentLabel = initialExtId.isNotEmpty
            ? '$initialUrl (ID: ...${_plugTail4(initialExtId)} • Aktif)'
            : '$initialUrl (Pemetaan aktif saat ini)';
        dropdownItems.insert(
          0,
          DropdownMenuItem<String>(
            value: initialSelectedKey,
            child: Text(
              currentLabel,
              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
              overflow: TextOverflow.ellipsis,
            ),
          ),
        );
      }
    }
    String? selectedPlugKey = initialSelectedKey;

    bool submitting = false;
    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (context, setModalState) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          title: const Text('Edit Pengering', style: TextStyle(fontWeight: FontWeight.bold)),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TextField(
                  controller: nameCtrl,
                  decoration: const InputDecoration(
                    labelText: 'Nama Pengering (Kasir UI)',
                    helperText: 'Mengubah nama tidak mengubah koneksi Bardi Tuya.',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 16),
                const Text('Sumber Integrasi:', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: Color(0xFF475569))),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: RadioListTile<String>(
                        title: const Text('Manual', style: TextStyle(fontSize: 12)),
                        value: 'manual',
                        groupValue: source,
                        contentPadding: EdgeInsets.zero,
                        onChanged: (val) {
                          if (val != null) {
                            setModalState(() => source = val);
                          }
                        },
                      ),
                    ),
                    Expanded(
                      child: RadioListTile<String>(
                        title: const Text('Bardi Tuya', style: TextStyle(fontSize: 12)),
                        value: 'tuya',
                        groupValue: source,
                        contentPadding: EdgeInsets.zero,
                        onChanged: (val) {
                          if (val != null) {
                            setModalState(() => source = val);
                          }
                        },
                      ),
                    ),
                  ],
                ),
                if (source == 'tuya') ...[
                  const SizedBox(height: 12),
                  dropdownItems.isEmpty
                      ? const Text(
                          'Belum ada stopkontak Bardi tersedia. Klik tombol Scan di atas untuk memilih perangkat.',
                          style: TextStyle(fontSize: 11, color: Colors.orange, fontStyle: FontStyle.italic),
                        )
                      : DropdownButtonFormField<String>(
                          value: dropdownItems.any((it) => it.value == selectedPlugKey)
                              ? selectedPlugKey
                              : null,
                          isExpanded: true,
                          decoration: const InputDecoration(
                            labelText: 'Stopkontak Bardi Terhubung',
                            border: OutlineInputBorder(),
                          ),
                          items: dropdownItems,
                          onChanged: (val) {
                            if (val != null) {
                              setModalState(() => selectedPlugKey = val);
                            }
                          },
                        ),
                  if (initiallyTuya && _scannedPlugs.isEmpty) ...[
                    const SizedBox(height: 8),
                    const Text(
                      'Pemetaan saat ini dipertahankan. Anda bisa langsung mengubah nama pengering, atau klik Scan di atas jika ingin mengganti stopkontak.',
                      style: TextStyle(fontSize: 11, color: Color(0xFF64748B)),
                    ),
                  ],
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Batal'),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(backgroundColor: primaryColor),
              onPressed: () {
                if (submitting) return;
                final name = nameCtrl.text.trim();
                if (name.isEmpty) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('Nama pengering wajib diisi')),
                  );
                  return;
                }
                final duplicatePool = _allMachinesList.isNotEmpty ? _allMachinesList : _dryerMachinesList;
                final duplicate = duplicatePool.any(
                  (m) =>
                      m['id'] != id &&
                      MachineStatusService.canonicalKey((m['name'] ?? '').toString()) ==
                          MachineStatusService.canonicalKey(name),
                );
                if (duplicate) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text('Nama "$name" sudah digunakan oleh mesin lain')),
                  );
                  return;
                }
                if (source == 'manual') {
                  submitting = true;
                  _saveMachine(
                    name,
                    '-',
                    'pengering',
                    id: id,
                    provider: 'manual',
                    externalId: '',
                  );
                } else {
                  if (selectedPlugKey == null || selectedPlugKey!.isEmpty) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('Harap pilih stopkontak Bardi')),
                    );
                    return;
                  }
                  submitting = true;
                  dynamic matchingPlug;
                  for (final d in availablePlugs) {
                    if (_plugKeyForDropdown(d) == selectedPlugKey) {
                      matchingPlug = d;
                      break;
                    }
                  }
                  if (matchingPlug != null) {
                    final plugName = (matchingPlug['name'] ?? '').toString();
                    final extId = _plugIdOf(matchingPlug);
                    final keepingSamePlug =
                        (initialExtId.isNotEmpty && extId == initialExtId) ||
                            (initialExtId.isEmpty && selectedPlugKey == initialUrl);
                    final finalUrl = keepingSamePlug
                        ? initialUrl
                        : ((dupNames.contains(plugName.trim().toLowerCase()) && extId.isNotEmpty)
                            ? '${plugName.replaceAll(' ', '_')}_${_plugTail4(extId)}'
                            : plugName.replaceAll(' ', '_'));
                    _saveMachine(
                      name,
                      finalUrl,
                      'pengering',
                      id: id,
                      provider: 'tuya',
                      externalId: extId.isNotEmpty
                          ? extId
                          : (initialExtId.isNotEmpty ? initialExtId : null),
                    );
                  } else {
                    // Rename-only edit keeping existing active Tuya mapping verbatim.
                    _saveMachine(
                      name,
                      initialUrl,
                      'pengering',
                      id: id,
                      provider: 'tuya',
                      externalId: initialExtId.isNotEmpty ? initialExtId : null,
                    );
                  }
                }
                Navigator.pop(ctx);
              },
              child: const Text('Simpan', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: backgroundColor,
      appBar: AppBar(
        title: const Text('Bardi Tuya Integration', style: TextStyle(fontWeight: FontWeight.bold, letterSpacing: 0.5)),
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
      ),
      body: _isLoading
          ? const Center(child: CircularProgressIndicator())
          : SingleChildScrollView(
              padding: const EdgeInsets.all(28.0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _buildStatusCard(),
                  const SizedBox(height: 24),
                  _buildDryerOperationalSettingsCard(),
                  const SizedBox(height: 24),
                  _buildCredentialsForm(),
                  const SizedBox(height: 24),
                  _buildDevicesListCard(),
                  const SizedBox(height: 24),
                  _buildDryersMappingCard(),
                ],
              ),
            ),
    );
  }

  Widget _buildDryerOperationalSettingsCard() {
    return Container(
      padding: const EdgeInsets.all(24),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: const Color(0xFFE2E8F0)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: const Color(0xFFD97706).withValues(alpha: 0.1),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: const Icon(Icons.timer_outlined, color: Color(0xFFD97706), size: 22),
              ),
              const SizedBox(width: 12),
              const Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Waktu & Mode Operasional Mesin Pengering',
                      style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.bold, color: Color(0xFF0F172A)),
                    ),
                    SizedBox(height: 2),
                    Text(
                      'Atur durasi menyala stopkontak relay Bardi saat mesin pengering diaktifkan.',
                      style: TextStyle(fontSize: 12, color: Color(0xFF64748B)),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 20),
          const Divider(height: 1, color: Color(0xFFE2E8F0)),
          const SizedBox(height: 20),

          // Switch Always ON
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: _dryerAlwaysOn ? const Color(0xFFFFFBEB) : const Color(0xFFF8FAFC),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(
                color: _dryerAlwaysOn ? const Color(0xFFFDE68A) : const Color(0xFFE2E8F0),
                width: 1.5,
              ),
            ),
            child: Row(
              children: [
                Icon(
                  _dryerAlwaysOn ? Icons.flash_on_rounded : Icons.timer_outlined,
                  color: _dryerAlwaysOn ? const Color(0xFFD97706) : const Color(0xFF64748B),
                  size: 26,
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Mode Selalu Hidup (Always ON / Tanpa Timer Countdown)',
                        style: TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: 13.5,
                          color: _dryerAlwaysOn ? const Color(0xFF92400E) : const Color(0xFF0F172A),
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        _dryerAlwaysOn
                            ? 'Stopkontak pengering akan menyala terus menerus tanpa batas timer otomatis. Baru mati saat dimatikan manual oleh kasir via double-tap / Selesaikan.'
                            : 'Stopkontak pengering akan otomatis mati saat durasi menit di bawah tercapai.',
                        style: TextStyle(
                          fontSize: 11.5,
                          color: _dryerAlwaysOn ? const Color(0xFFB45309) : const Color(0xFF64748B),
                        ),
                      ),
                    ],
                  ),
                ),
                Switch(
                  value: _dryerAlwaysOn,
                  activeColor: const Color(0xFFD97706),
                  onChanged: (val) {
                    setState(() {
                      _dryerAlwaysOn = val;
                    });
                  },
                ),
              ],
            ),
          ),
          const SizedBox(height: 20),

          if (!_dryerAlwaysOn) ...[
            const Text(
              'Durasi Menyala Pengering (Menit):',
              style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: Color(0xFF475569)),
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [30, 40, 45, 60, 90].map((dur) {
                final isSelected = _dryerDurationMinutes == dur;
                return ChoiceChip(
                  label: Text(dur == 45 ? '$dur Menit (Standar)' : '$dur Menit'),
                  selected: isSelected,
                  selectedColor: const Color(0xFFD97706),
                  labelStyle: TextStyle(
                    color: isSelected ? Colors.white : const Color(0xFF334155),
                    fontWeight: FontWeight.bold,
                    fontSize: 12.5,
                  ),
                  onSelected: (selected) {
                    if (selected) {
                      setState(() {
                        _dryerDurationMinutes = dur;
                        _dryerDurationCtrl.text = dur.toString();
                      });
                    }
                  },
                );
              }).toList(),
            ),
            const SizedBox(height: 14),
            Row(
              children: [
                SizedBox(
                  width: 150,
                  child: TextField(
                    controller: _dryerDurationCtrl,
                    keyboardType: TextInputType.number,
                    style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 14),
                    decoration: InputDecoration(
                      labelText: 'Custom Menit',
                      suffixText: 'Menit',
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                    ),
                    onChanged: (val) {
                      final p = int.tryParse(val.trim());
                      if (p != null && p > 0) {
                        setState(() {
                          _dryerDurationMinutes = p;
                        });
                      }
                    },
                  ),
                ),
                const SizedBox(width: 14),
                const Expanded(
                  child: Text(
                    'Durasi ini mengatur timer hardware stopkontak Bardi dan batas siklus pengering.',
                    style: TextStyle(fontSize: 11.5, color: Color(0xFF64748B)),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 20),
          ],

          Align(
            alignment: Alignment.centerRight,
            child: ElevatedButton.icon(
              onPressed: _saveDryerOperationalSettings,
              icon: const Icon(Icons.save_rounded, size: 18),
              label: const Text('Simpan Pengaturan Durasi Pengering', style: TextStyle(fontWeight: FontWeight.bold)),
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFFD97706),
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                elevation: 0,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildStatusCard() {
    final bool hasSavedOrLivePlugs =
        _scannedPlugs.isNotEmpty || MachineStatusService.instance.bardiOk;
    final Color statusColor = _isConnected
        ? Colors.green
        : (hasSavedOrLivePlugs ? Colors.orange : Colors.redAccent);
    final IconData statusIcon = _isConnected
        ? Icons.check_circle_rounded
        : (hasSavedOrLivePlugs ? Icons.lan_rounded : Icons.cancel_rounded);
    final String statusTitle = _isConnected
        ? 'Terhubung (Kredensial Aktif)'
        : (hasSavedOrLivePlugs
            ? 'Aktif via LAN Lokal (Kredensial Cloud Belum Lengkap)'
            : 'Kredensial Belum Terisi Lengkap');
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: const Color(0xFFE2E8F0)),
      ),
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: statusColor.withOpacity(0.08),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Icon(
              statusIcon,
              color: statusColor,
              size: 28,
            ),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Status Hubungan Tuya Cloud',
                  style: TextStyle(fontSize: 14, color: Color(0xFF64748B)),
                ),
                const SizedBox(height: 4),
                Text(
                  statusTitle,
                  style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: Color(0xFF0F172A)),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCredentialsForm() {
    return Container(
      padding: const EdgeInsets.all(24),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: const Color(0xFFE2E8F0)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.vpn_key_rounded, color: tuyaColor, size: 20),
              const SizedBox(width: 10),
              const Text(
                'Kredensial Pengembang Tuya',
                style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.bold, color: Color(0xFF0F172A)),
              ),
            ],
          ),
          const SizedBox(height: 18),
          _buildTextField('Access ID / Client ID', _accessIdCtrl, 'Masukkan Access ID dari Tuya Portal'),
          const SizedBox(height: 14),
          _buildTextField('Access Secret / Client Secret', _accessSecretCtrl, 'Masukkan Access Secret', obscureText: true),
          const SizedBox(height: 14),
          _buildTextField('App Account UID', _appUidCtrl, 'Masukkan UID Akun Smart Life/Bardi Anda'),
          const SizedBox(height: 14),
          _buildTextField('Endpoint Region URL', _endpointCtrl, 'https://openapi-sg.iotbing.com'),
          const SizedBox(height: 6),
          const Text(
            'Singapore (Indonesia / Smart Life): https://openapi-sg.iotbing.com  •  Western America: https://openapi.tuyaus.com',
            style: TextStyle(fontSize: 11, color: Color(0xFF64748B)),
          ),
          const SizedBox(height: 24),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              ElevatedButton.icon(
                onPressed: _saveCredentials,
                icon: const Icon(Icons.save_rounded, size: 18),
                label: const Text('Simpan Kredensial', style: TextStyle(fontWeight: FontWeight.bold)),
                style: ElevatedButton.styleFrom(
                  backgroundColor: primaryColor,
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 15),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                  elevation: 0,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildTextField(String label, TextEditingController ctrl, String hint, {bool obscureText = false}) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: Color(0xFF475569)),
        ),
        const SizedBox(height: 8),
        TextField(
          controller: ctrl,
          obscureText: obscureText,
          decoration: InputDecoration(
            hintText: hint,
            hintStyle: const TextStyle(color: Color(0xFF94A3B8), fontSize: 13),
            contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: const BorderSide(color: Color(0xFFCBD5E1))),
            enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: const BorderSide(color: Color(0xFFE2E8F0))),
            focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: BorderSide(color: primaryColor, width: 1.5)),
            filled: true,
            fillColor: const Color(0xFFF8FAFC),
          ),
        ),
      ],
    );
  }

  Widget _buildDevicesListCard() {
    return Container(
      padding: const EdgeInsets.all(24),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: const Color(0xFFE2E8F0)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(Icons.power_rounded, color: primaryColor, size: 22),
              const SizedBox(width: 10),
              const Text(
                'Daftar Perangkat Bardi Terdeteksi (Kategori CZ)',
                style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.bold, color: Color(0xFF0F172A)),
              ),
              const Spacer(),
              if (_isScanning)
                const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
              else
                IconButton(
                  onPressed: _syncAndScanDevices,
                  icon: const Icon(Icons.sync_rounded),
                  tooltip: 'Sinkronisasi & Scan Perangkat',
                  color: primaryColor,
                ),
            ],
          ),
          const SizedBox(height: 8),
          const Text(
            'Hanya stopkontak pintar (tipe colokan/kategori "cz") yang akan dimunculkan dan didaftarkan otomatis ke mesin pengering.',
            style: TextStyle(fontSize: 12, color: Color(0xFF64748B), height: 1.4),
          ),
          const SizedBox(height: 20),
          _scannedPlugs.isEmpty
              ? Container(
                  padding: const EdgeInsets.symmetric(vertical: 36),
                  decoration: BoxDecoration(
                    color: const Color(0xFFF8FAFC),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: const Color(0xFFF1F5F9)),
                  ),
                  child: const Center(
                    child: Column(
                      children: [
                        Icon(Icons.power_off_rounded, size: 36, color: Color(0xFF94A3B8)),
                        SizedBox(height: 12),
                        Text(
                          'Belum ada stopkontak tersinkronisasi.\nSilakan klik tombol scan di atas.',
                          textAlign: TextAlign.center,
                          style: TextStyle(color: Color(0xFF64748B), fontSize: 13, height: 1.45),
                        ),
                      ],
                    ),
                  ),
                )
              : ListView.separated(
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  itemCount: _scannedPlugs.length,
                  separatorBuilder: (context, index) => const Divider(height: 1, color: Color(0xFFF1F5F9)),
                  itemBuilder: (context, index) {
                    final dev = _scannedPlugs[index];
                    final String name = dev['name'] ?? 'Bardi Smartplug';
                    final String devId = _plugIdOf(dev).isNotEmpty ? _plugIdOf(dev) : '-';
                    final bool isDupName = _duplicatePlugNames().contains(name.trim().toLowerCase());
                    final bool isOnline = dev['online'] == true;
                    
                    return Padding(
                      padding: const EdgeInsets.symmetric(vertical: 14.0),
                      child: Row(
                        children: [
                          Icon(Icons.outlet_rounded, color: primaryColor, size: 24),
                          const SizedBox(width: 14),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Flexible(
                                      child: Text(
                                        name,
                                        style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 14, color: Color(0xFF0F172A)),
                                      ),
                                    ),
                                    if (isDupName) ...[
                                      const SizedBox(width: 8),
                                      Container(
                                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                        decoration: BoxDecoration(
                                          color: Colors.orange.withOpacity(0.12),
                                          borderRadius: BorderRadius.circular(6),
                                          border: Border.all(color: Colors.orange.withOpacity(0.4)),
                                        ),
                                        child: const Text(
                                          'DUPLIKAT NAMA',
                                          style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.bold, color: Colors.deepOrange),
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  'ID: ${_shortPlugId(devId)} | Kategori: cz',
                                  style: const TextStyle(fontSize: 12, color: Color(0xFF64748B)),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 8),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                            decoration: BoxDecoration(
                              color: isOnline ? Colors.green.withOpacity(0.08) : Colors.redAccent.withOpacity(0.08),
                              borderRadius: BorderRadius.circular(20),
                            ),
                            child: Text(
                              isOnline ? 'ONLINE' : 'OFFLINE',
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.bold,
                                color: isOnline ? Colors.green : Colors.redAccent,
                              ),
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                ),
        ],
      ),
    );
  }

  Widget _buildDryersMappingCard() {
    return Container(
      padding: const EdgeInsets.all(24),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: const Color(0xFFE2E8F0)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Daftar & Pemetaan Mesin Pengering',
                    style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.bold, color: Color(0xFF0F172A)),
                  ),
                  SizedBox(height: 6),
                  Text(
                    'Gunakan tombol panah (up/down) untuk menyusun posisi urutan di Dashboard.',
                    style: TextStyle(fontSize: 11.5, color: Color(0xFF64748B)),
                  ),
                ],
              ),
              Row(
                children: [
                  IconButton(
                    icon: const Icon(Icons.refresh_rounded, color: Color(0xFF64748B)),
                    onPressed: _loadDryerMachines,
                    tooltip: 'Segarkan data',
                  ),
                  const SizedBox(width: 8),
                  ElevatedButton.icon(
                    onPressed: _showAddMachineDialog,
                    icon: const Icon(Icons.add_rounded, color: Colors.white, size: 18),
                    label: const Text('Tambah Pengering', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: primaryColor,
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                      elevation: 0,
                    ),
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 18),
          const Divider(height: 1),
          const SizedBox(height: 12),

          Container(
            color: const Color(0xFFF8FAFC),
            padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 16),
            child: const Row(
              children: [
                SizedBox(width: 56), 
                Expanded(flex: 5, child: Text('NAMA PENGERING', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 11, color: Color(0xFF64748B)))),
                Expanded(flex: 4, child: Text('INTEGRASI', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 11, color: Color(0xFF64748B)))),
                Expanded(flex: 6, child: Text('STOPKONTAK ALIAS', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 11, color: Color(0xFF64748B)))),
                Expanded(flex: 2, child: Align(alignment: Alignment.centerRight, child: Text('AKSI', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 11, color: Color(0xFF64748B))))),
              ],
            ),
          ),
          const SizedBox(height: 8),

          _isMachinesLoading
              ? const Padding(
                  padding: EdgeInsets.symmetric(vertical: 36.0),
                  child: Center(child: CircularProgressIndicator()),
                )
              : _dryerMachinesList.isEmpty
                  ? Container(
                      padding: const EdgeInsets.symmetric(vertical: 36),
                      decoration: BoxDecoration(
                        color: const Color(0xFFF8FAFC),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: const Color(0xFFF1F5F9)),
                      ),
                      child: const Center(
                        child: Column(
                          children: [
                            Icon(Icons.wb_sunny_outlined, size: 36, color: Color(0xFF94A3B8)),
                            SizedBox(height: 12),
                            Text(
                              'Belum ada mesin pengering terdaftar.\nKlik "Tambah Pengering" atau "Sinkronisasi" di atas.',
                              textAlign: TextAlign.center,
                              style: TextStyle(color: Color(0xFF64748B), fontSize: 13, height: 1.45),
                            ),
                          ],
                        ),
                      ),
                    )
                  : ListView.separated(
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      itemCount: _dryerMachinesList.length,
                      separatorBuilder: (context, index) => const Divider(height: 1, color: Color(0xFFF1F5F9)),
                      itemBuilder: (context, index) {
                        final m = _dryerMachinesList[index];
                        final id = m['id'] as int;
                        final name = m['name'].toString();
                        final url = m['url'].toString();
                        final extId = (m['external_id'] ?? '').toString().trim();
                        final isManual = _isDryerManual(m);

                        return Container(
                          padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 16),
                          child: Row(
                            children: [
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  IconButton(
                                    icon: const Icon(Icons.arrow_upward_rounded, size: 16, color: Colors.blueGrey),
                                    padding: EdgeInsets.zero,
                                    constraints: const BoxConstraints(),
                                    onPressed: index > 0 ? () => _moveMachine(index, index - 1) : null,
                                    tooltip: 'Pindahkan ke atas',
                                  ),
                                  const SizedBox(width: 8),
                                  IconButton(
                                    icon: const Icon(Icons.arrow_downward_rounded, size: 16, color: Colors.blueGrey),
                                    padding: EdgeInsets.zero,
                                    constraints: const BoxConstraints(),
                                    onPressed: index < _dryerMachinesList.length - 1 ? () => _moveMachine(index, index + 1) : null,
                                    tooltip: 'Pindahkan ke bawah',
                                  ),
                                ],
                              ),
                              const SizedBox(width: 16),

                              Expanded(
                                flex: 5,
                                child: Text(
                                  name,
                                  style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: Color(0xFF1E293B)),
                                ),
                              ),

                              Expanded(
                                flex: 4,
                                child: Align(
                                  alignment: Alignment.centerLeft,
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                                    decoration: BoxDecoration(
                                      color: isManual ? Colors.grey[100] : tuyaColor.withOpacity(0.06),
                                      borderRadius: BorderRadius.circular(12),
                                      border: Border.all(color: isManual ? Colors.grey[300]! : tuyaColor.withOpacity(0.2)),
                                    ),
                                    child: Text(
                                      isManual ? 'MANUAL' : 'BARDI TUYA',
                                      style: TextStyle(
                                        fontSize: 10,
                                        fontWeight: FontWeight.bold,
                                        color: isManual ? Colors.grey[700] : tuyaColor,
                                      ),
                                    ),
                                  ),
                                ),
                              ),

                              Expanded(
                                flex: 6,
                                child: Text(
                                  isManual
                                      ? '-'
                                      : (extId.isNotEmpty
                                          ? '$url  •  ID: ...${_plugTail4(extId)}'
                                          : url),
                                  style: const TextStyle(fontSize: 12, color: Color(0xFF475569), fontStyle: FontStyle.italic),
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),

                              Expanded(
                                flex: 2,
                                child: Row(
                                  mainAxisAlignment: MainAxisAlignment.end,
                                  children: [
                                    IconButton(
                                      icon: const Icon(Icons.edit_rounded, size: 18, color: Colors.blueAccent),
                                      onPressed: () => _showEditMachineDialog(m),
                                      padding: EdgeInsets.zero,
                                      constraints: const BoxConstraints(),
                                      tooltip: 'Ubah Nama/Sumber',
                                    ),
                                    const SizedBox(width: 12),
                                    IconButton(
                                      icon: const Icon(Icons.delete_rounded, size: 18, color: Colors.redAccent),
                                      onPressed: () {
                                        showDialog(
                                          context: context,
                                          builder: (ctx) => AlertDialog(
                                            title: const Text('Hapus Pengering'),
                                            content: Text('Apakah Anda yakin ingin menghapus "$name"?'),
                                            actions: [
                                              TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Batal')),
                                              ElevatedButton(
                                                style: ElevatedButton.styleFrom(backgroundColor: Colors.red),
                                                onPressed: () {
                                                  _deleteMachine(id);
                                                  Navigator.pop(ctx);
                                                },
                                                child: const Text('Hapus', style: TextStyle(color: Colors.white)),
                                              ),
                                            ],
                                          ),
                                        );
                                      },
                                      padding: EdgeInsets.zero,
                                      constraints: const BoxConstraints(),
                                      tooltip: 'Hapus Pengering',
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        );
                      },
                    ),
        ],
      ),
    );
  }
}
