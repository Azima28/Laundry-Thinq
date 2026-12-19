import 'package:flutter/material.dart';
import '../../transactions/transaction_repository.dart';
import '../../database/models/transaction_model.dart';
import '../../utils/currency_format.dart';

class TambahItemScreen extends StatefulWidget {
  const TambahItemScreen({Key? key}) : super(key: key);

  @override
  _TambahItemScreenState createState() => _TambahItemScreenState();
}

class _TambahItemScreenState extends State<TambahItemScreen> {
  final TextEditingController _namaController = TextEditingController();
  final TextEditingController _hargaController = TextEditingController();
  final TextEditingController _stockController = TextEditingController();
  final TransactionRepository _repository = TransactionRepository();
  List<TransactionModel> _items = [];
  bool _isUnlimitedStock = false;
  bool _isStaffRestockable = false;
  bool _earnLoyalty = true;

  String? _machineType; // 'cuci' or 'pengering' or 'paket_cuci_kering' or null
  int? _machineId;

  final Color primaryColor = const Color(0xFF4E80EE);
  final Color backgroundColor = const Color(0xFFF8FAFC);

  @override
  void initState() {
    super.initState();
    _loadItems();
    _namaController.addListener(_autoDetectMachineType);
  }

  void _autoDetectMachineType() {
    final name = _namaController.text.toLowerCase();
    final bool hasCuci = name.contains('cuci') || name.contains('wash') || name.contains('basah');
    final bool hasKering = name.contains('kering') || name.contains('pengering') || name.contains('dry') || name.contains('jemur');
    final bool hasPaket = name.contains('paket') || name.contains('kombo') || name.contains('combo') || name.contains('lipat');

    if ((hasCuci && hasKering) || (hasPaket && (hasCuci || hasKering))) {
      if (_machineType != 'paket_cuci_kering') {
        setState(() {
          _machineType = 'paket_cuci_kering';
          _machineId = 3;
          _earnLoyalty = false; // Paket kombo default tanpa kupon stamp (dapat diubah)
        });
      }
    } else if (hasKering) {
      if (_machineType != 'pengering') {
        setState(() {
          _machineType = 'pengering';
          _machineId = 2;
          _earnLoyalty = false;
        });
      }
    } else if (hasCuci) {
      if (_machineType != 'cuci') {
        setState(() {
          _machineType = 'cuci';
          _machineId = 1;
          _earnLoyalty = true;
        });
      }
    }
  }

  @override
  void dispose() {
    _namaController.dispose();
    _hargaController.dispose();
    _stockController.dispose();
    super.dispose();
  }

  Future<void> _loadItems() async {
    final items = await _repository.getAllTransactions();
    setState(() {
      _items = items;
    });
  }

  bool _isSavingItem = false;

  Future<void> _tambahItem() async {
    if (_isSavingItem) return;
    final String nama = _namaController.text.trim();
    final String hargaText = _hargaController.text.trim();
    final String stockText = _stockController.text.trim();

    if (nama.isEmpty || hargaText.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Nama dan harga harus diisi.')),
      );
      return;
    }

    final int? harga = int.tryParse(hargaText);
    if (harga == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Harga harus berupa angka.')),
      );
      return;
    }

    int? stock;
    if (!_isUnlimitedStock) {
      stock = int.tryParse(stockText);
      if (stock == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Stok harus berupa angka.')),
        );
        return;
      }
    }

    _isSavingItem = true;
    try {
      final item = TransactionModel(
        nama: nama,
        harga: harga,
        stock: stock,
        isUnlimitedStock: _isUnlimitedStock,
        isStaffRestockable: _isStaffRestockable,
        machineType: _machineType,
        machineId: _machineId,
        earnLoyalty: _earnLoyalty,
        type: TransactionType.item,
        createdAt: DateTime.now(),
      );

      final success = await _repository.insertTransaction(item) > 0;
      if (success) {
        _namaController.clear();
        _hargaController.clear();
        _stockController.clear();
        if (mounted) {
          setState(() {
            _isUnlimitedStock = false;
            _isStaffRestockable = false;
            _earnLoyalty = true;
            _machineType = null;
            _machineId = null;
          });
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Item berhasil ditambahkan.'), backgroundColor: Colors.green),
          );
        }
        await _loadItems();
      } else if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Gagal menambahkan item.')),
        );
      }
    } finally {
      _isSavingItem = false;
    }
  }

  Future<void> _toggleStaffRestockable(TransactionModel item) async {
    final updated = item.copyWith(isStaffRestockable: !item.isStaffRestockable);
    final success = await _repository.updateTransaction(updated);
    if (success) _loadItems();
  }

  Future<void> _toggleEarnLoyalty(TransactionModel item) async {
    final updated = item.copyWith(earnLoyalty: !item.earnLoyalty);
    final success = await _repository.updateTransaction(updated);
    if (success) {
      _loadItems();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            updated.earnLoyalty
                ? '${item.nama}: Diatur DAPAT Kupon (+1 Stamp per order)'
                : '${item.nama}: Diatur TANPA Kupon (Tidak menambah stamp)',
          ),
          duration: const Duration(seconds: 2),
        ),
      );
    }
  }

  Future<void> _showEditItemDialog(TransactionModel item) async {
    final nameCtrl = TextEditingController(text: item.nama);
    final priceCtrl = TextEditingController(text: item.harga.toString());
    String? editMachineType = item.machineType;
    int? editMachineId = item.machineId;
    bool editEarnLoyalty = item.earnLoyalty;

    await showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          title: Row(
            children: [
              const Icon(Icons.edit_note_rounded, color: Color(0xFF4E80EE)),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Edit Item: ${item.nama}',
                  style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
          content: SizedBox(
            width: 420,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  TextField(
                    controller: nameCtrl,
                    decoration: const InputDecoration(labelText: 'Nama Item / Layanan', border: OutlineInputBorder()),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: priceCtrl,
                    keyboardType: TextInputType.number,
                    decoration: const InputDecoration(labelText: 'Harga (Rp)', border: OutlineInputBorder()),
                  ),
                  const SizedBox(height: 12),
                  DropdownButtonFormField<String>(
                    value: editMachineType,
                    decoration: const InputDecoration(labelText: 'Alur Antrean Mesin', border: OutlineInputBorder()),
                    items: const [
                      DropdownMenuItem(value: null, child: Text('Bukan Mesin (Produk Toko)')),
                      DropdownMenuItem(value: 'cuci', child: Text('Mesin Cuci Saja (Washing)')),
                      DropdownMenuItem(value: 'pengering', child: Text('Mesin Pengering Saja (Drying)')),
                      DropdownMenuItem(value: 'paket_cuci_kering', child: Text('Paket Kombo (Cuci + Pengering)')),
                    ],
                    onChanged: (val) {
                      setDialogState(() {
                        editMachineType = val;
                        if (val == 'cuci') {
                          editMachineId = 1;
                        } else if (val == 'pengering') {
                          editMachineId = 2;
                        } else if (val == 'paket_cuci_kering') {
                          editMachineId = 3;
                        } else {
                          editMachineId = null;
                        }
                      });
                    },
                  ),
                  const SizedBox(height: 12),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    decoration: BoxDecoration(
                      color: editEarnLoyalty ? const Color(0xFFF0FDF4) : const Color(0xFFF8FAFC),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: editEarnLoyalty ? const Color(0xFF86EFAC) : const Color(0xFFE2E8F0)),
                    ),
                    child: SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Dapat Kupon / Loyalty Stamp', style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold)),
                      subtitle: Text(
                        editEarnLoyalty
                            ? 'Pelanggan dapat +1 stamp kupon untuk item ini'
                            : 'Tidak menambah stamp kupon (Paket Kombo / Toko)',
                        style: TextStyle(fontSize: 11, color: editEarnLoyalty ? const Color(0xFF15803D) : const Color(0xFF64748B)),
                      ),
                      value: editEarnLoyalty,
                      activeColor: const Color(0xFF16A34A),
                      onChanged: (val) => setDialogState(() => editEarnLoyalty = val),
                    ),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Batal')),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF4E80EE),
                foregroundColor: Colors.white,
              ),
              onPressed: () async {
                final newName = nameCtrl.text.trim();
                final newPrice = int.tryParse(priceCtrl.text.trim());
                if (newName.isEmpty || newPrice == null) return;

                final updated = item.copyWith(
                  nama: newName,
                  harga: newPrice,
                  machineType: editMachineType,
                  machineId: editMachineId,
                  earnLoyalty: editEarnLoyalty,
                );
                await _repository.updateTransaction(updated);
                Navigator.pop(ctx);
                _loadItems();
              },
              child: const Text('Simpan Perubahan'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _updateStock(TransactionModel item) async {
    final controller = TextEditingController(text: item.stock?.toString() ?? '0');
    await showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Edit Stok: ${item.nama}'),
        content: TextField(
          controller: controller,
          keyboardType: TextInputType.number,
          decoration: const InputDecoration(labelText: 'Jumlah Stok Baru', border: OutlineInputBorder()),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Batal')),
          ElevatedButton(
            onPressed: () async {
              final newStock = int.tryParse(controller.text) ?? 0;
              final updated = TransactionModel(
                id: item.id,
                nama: item.nama,
                harga: item.harga,
                stock: newStock,
                isUnlimitedStock: item.isUnlimitedStock,
                isStaffRestockable: item.isStaffRestockable,
                machineType: item.machineType,
                machineId: item.machineId,
                type: item.type,
                createdAt: item.createdAt,
              );
              await _repository.updateTransaction(updated);
              Navigator.pop(ctx);
              _loadItems();
            },
            child: const Text('Simpan'),
          ),
        ],
      ),
    );
  }

  InputDecoration _inputDecoration(String label, String hint, IconData icon, {String? prefixText}) {
    return InputDecoration(
      labelText: label,
      hintText: hint,
      prefixText: prefixText,
      labelStyle: const TextStyle(color: Color(0xFF64748B), fontSize: 13),
      hintStyle: const TextStyle(color: Color(0xFF94A3B8), fontSize: 13),
      floatingLabelStyle: const TextStyle(color: Color(0xFF4E80EE), fontWeight: FontWeight.bold),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: const BorderSide(color: Color(0xFFE2E8F0)),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: const BorderSide(color: Color(0xFFE2E8F0)),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: const BorderSide(color: Color(0xFF4E80EE), width: 2),
      ),
      prefixIcon: Icon(icon, color: const Color(0xFF64748B), size: 20),
      filled: true,
      fillColor: const Color(0xFFF8FAFC),
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
    );
  }

  @override
  Widget build(BuildContext context) {
    final visibleItems = _items.where((item) => item.type == TransactionType.item).toList();

    return Scaffold(
      backgroundColor: backgroundColor,
      appBar: AppBar(
        title: const Text('Kelola Paket & Item Laundry', style: TextStyle(fontWeight: FontWeight.bold, letterSpacing: 0.5)),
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
      body: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 1. Left Panel: Add Item Form (360px)
          Container(
            width: 360,
            decoration: const BoxDecoration(
              color: Colors.white,
              border: Border(right: BorderSide(color: Color(0xFFE2E8F0))),
            ),
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text(
                    'Tambah Item Baru',
                    style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold, color: Color(0xFF475569), letterSpacing: 0.5),
                  ),
                  const SizedBox(height: 16),
                  
                  TextField(
                    controller: _namaController,
                    decoration: _inputDecoration(
                      'Nama Item / Paket',
                      'Cth: Cuci Setrika Wangi',
                      Icons.label_rounded,
                    ),
                  ),
                  const SizedBox(height: 14),
                  
                  TextField(
                    controller: _hargaController,
                    keyboardType: TextInputType.number,
                    decoration: _inputDecoration(
                      'Harga (Rp)',
                      'Masukkan harga item',
                      Icons.payments_rounded,
                      prefixText: 'Rp ',
                    ),
                  ),
                  const SizedBox(height: 14),

                  // Unlimited Switch
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text('Stok Unlimited', style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold, color: Color(0xFF334155))),
                      Switch(
                        value: _isUnlimitedStock,
                        onChanged: (val) {
                          setState(() {
                            _isUnlimitedStock = val;
                            if (val) {
                              _stockController.clear();
                              _isStaffRestockable = false;
                            }
                          });
                        },
                        activeColor: primaryColor,
                        activeTrackColor: primaryColor.withOpacity(0.15),
                      ),
                    ],
                  ),
                  
                  if (!_isUnlimitedStock) ...[
                    const SizedBox(height: 12),
                    TextField(
                      controller: _stockController,
                      keyboardType: TextInputType.number,
                      decoration: _inputDecoration(
                        'Jumlah Stok Awal',
                        'Masukkan stok awal',
                        Icons.inventory_rounded,
                      ),
                    ),
                    const SizedBox(height: 12),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Text('Kasir Boleh Restock', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w500, color: Color(0xFF475569))),
                        Checkbox(
                          value: _isStaffRestockable,
                          onChanged: (val) => setState(() => _isStaffRestockable = val ?? false),
                          activeColor: primaryColor,
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
                        ),
                      ],
                    ),
                  ],

                  const SizedBox(height: 16),
                  const Divider(color: Color(0xFFF1F5F9)),
                  const SizedBox(height: 16),

                  // Machine mapping
                  const Text('Trigger Pemantauan Mesin', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Color(0xFF64748B), letterSpacing: 0.5)),
                  const SizedBox(height: 12),
                  DropdownButtonFormField<String>(
                    value: _machineType,
                    dropdownColor: Colors.white,
                    style: const TextStyle(color: Color(0xFF0F172A), fontSize: 13.5),
                    decoration: _inputDecoration(
                      'Alur Antrean Mesin',
                      '',
                      Icons.tune_rounded,
                    ),
                    items: const [
                      DropdownMenuItem(value: null, child: Text('Bukan Mesin (Item Toko)')),
                      DropdownMenuItem(value: 'cuci', child: Text('Mesin Cuci Saja (Washing)')),
                      DropdownMenuItem(value: 'pengering', child: Text('Mesin Pengering Saja (Drying)')),
                      DropdownMenuItem(value: 'paket_cuci_kering', child: Text('Paket Kombo (Cuci + Pengering)')),
                    ],
                    onChanged: (val) {
                      setState(() {
                        _machineType = val;
                        if (val == 'cuci') {
                          _machineId = 1;
                          _earnLoyalty = true;
                        } else if (val == 'pengering') {
                          _machineId = 2;
                          _earnLoyalty = false;
                        } else if (val == 'paket_cuci_kering') {
                          _machineId = 3;
                          _earnLoyalty = false; // Paket kombo default tanpa kupon stamp
                        } else {
                          _machineId = null;
                          _earnLoyalty = false;
                        }
                      });
                    },
                  ),

                  const SizedBox(height: 14),
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: _earnLoyalty ? const Color(0xFFF0FDF4) : const Color(0xFFF8FAFC),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: _earnLoyalty ? const Color(0xFFBBF7D0) : const Color(0xFFE2E8F0),
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Row(
                              children: [
                                Icon(
                                  Icons.card_giftcard_rounded,
                                  size: 18,
                                  color: _earnLoyalty ? const Color(0xFF16A34A) : const Color(0xFF64748B),
                                ),
                                const SizedBox(width: 8),
                                const Text(
                                  'Dapat Kupon Cuci',
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.bold,
                                    color: Color(0xFF1E293B),
                                  ),
                                ),
                              ],
                            ),
                            Switch(
                              value: _earnLoyalty,
                              onChanged: (val) => setState(() => _earnLoyalty = val),
                              activeColor: const Color(0xFF16A34A),
                              activeTrackColor: const Color(0xFFDCFCE7),
                            ),
                          ],
                        ),
                        const SizedBox(height: 4),
                        Text(
                          _earnLoyalty
                              ? 'Item ini menambah 1 stamp kupon loyalty pelanggan (cth: cuci 10x gratis 1x).'
                              : 'Item ini TIDAK menambah stamp kupon (cocok untuk Paket Kombo promo & produk toko).',
                          style: TextStyle(
                            fontSize: 11,
                            color: _earnLoyalty ? const Color(0xFF15803D) : const Color(0xFF64748B),
                          ),
                        ),
                      ],
                    ),
                  ),

                  const SizedBox(height: 24),
                  ElevatedButton.icon(
                    onPressed: _tambahItem,
                    icon: const Icon(Icons.add_rounded, color: Colors.white, size: 18),
                    label: const Text('Simpan Item', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: primaryColor,
                      foregroundColor: Colors.white,
                      elevation: 0,
                      shadowColor: Colors.transparent,
                      padding: const EdgeInsets.symmetric(vertical: 16),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                    ),
                  ),
                ],
              ),
            ),
          ),

          // 2. Right Panel: Items List (Expanded)
          Expanded(
            child: Padding(
              padding: const EdgeInsets.all(32.0),
              child: Container(
                padding: const EdgeInsets.all(28),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(24),
                  border: Border.all(color: const Color(0xFFE2E8F0)),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withOpacity(0.02),
                      blurRadius: 16,
                      offset: const Offset(0, 8),
                    )
                  ],
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Daftar Item & Paket Aktif',
                              style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Color(0xFF0F172A)),
                            ),
                            SizedBox(height: 4),
                            Text(
                              'Kelola katalog paket kiloan/satuan dan produk penunjang laundry',
                              style: TextStyle(fontSize: 12.5, color: Color(0xFF64748B)),
                            ),
                          ],
                        ),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                          decoration: BoxDecoration(
                            color: const Color(0xFFF1F5F9),
                            borderRadius: BorderRadius.circular(20),
                          ),
                          child: Text(
                            '${visibleItems.length} Item',
                            style: const TextStyle(fontSize: 11.5, color: Color(0xFF475569), fontWeight: FontWeight.bold),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 20),
                    const Divider(color: Color(0xFFF1F5F9)),
                    const SizedBox(height: 20),

                    Expanded(
                      child: visibleItems.isEmpty
                          ? const Center(child: Text('Belum ada item ditambahkan.', style: TextStyle(color: Color(0xFF64748B))))
                          : ListView.builder(
                              itemCount: visibleItems.length,
                              itemBuilder: (context, index) {
                                final item = visibleItems[index];

                                return Container(
                                  margin: const EdgeInsets.only(bottom: 8),
                                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                                  decoration: BoxDecoration(
                                    color: Colors.white,
                                    borderRadius: BorderRadius.circular(16),
                                    border: Border.all(color: const Color(0xFFE2E8F0)),
                                  ),
                                  child: Row(
                                    children: [
                                      CircleAvatar(
                                        radius: 20,
                                        backgroundColor: item.machineType == 'paket_cuci_kering'
                                            ? const Color(0xFFEEF2FF)
                                            : (item.machineType != null ? primaryColor.withValues(alpha: 0.08) : const Color(0xFFF1F5F9)),
                                        child: Icon(
                                          item.machineType == 'paket_cuci_kering'
                                              ? Icons.auto_awesome_rounded
                                              : (item.machineType == 'cuci'
                                                  ? Icons.local_laundry_service_rounded
                                                  : (item.machineType == 'pengering'
                                                      ? Icons.wb_sunny_rounded
                                                      : Icons.shopping_bag_rounded)),
                                          color: item.machineType == 'paket_cuci_kering'
                                              ? const Color(0xFF4F46E5)
                                              : (item.machineType != null ? primaryColor : const Color(0xFF64748B)),
                                          size: 20,
                                        ),
                                      ),
                                      const SizedBox(width: 16),

                                      Expanded(
                                        flex: 4,
                                        child: Column(
                                          crossAxisAlignment: CrossAxisAlignment.start,
                                          children: [
                                            Row(
                                              children: [
                                                Flexible(
                                                  child: Text(
                                                    item.nama,
                                                    style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 14, color: Color(0xFF0F172A)),
                                                    maxLines: 1,
                                                    overflow: TextOverflow.ellipsis,
                                                  ),
                                                ),
                                                const SizedBox(width: 8),
                                                InkWell(
                                                  onTap: () => _toggleEarnLoyalty(item),
                                                  borderRadius: BorderRadius.circular(6),
                                                  child: Container(
                                                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                                    decoration: BoxDecoration(
                                                      color: item.earnLoyalty ? const Color(0xFFDCFCE7) : const Color(0xFFF1F5F9),
                                                      borderRadius: BorderRadius.circular(6),
                                                      border: Border.all(
                                                        color: item.earnLoyalty ? const Color(0xFF86EFAC) : const Color(0xFFE2E8F0),
                                                      ),
                                                    ),
                                                    child: Row(
                                                      mainAxisSize: MainAxisSize.min,
                                                      children: [
                                                        Icon(
                                                          item.earnLoyalty ? Icons.card_giftcard_rounded : Icons.money_off_csred_rounded,
                                                          size: 11,
                                                          color: item.earnLoyalty ? const Color(0xFF15803D) : const Color(0xFF64748B),
                                                        ),
                                                        const SizedBox(width: 4),
                                                        Text(
                                                          item.earnLoyalty ? 'Dapat Kupon' : 'Tanpa Kupon',
                                                          style: TextStyle(
                                                            fontSize: 10,
                                                            fontWeight: FontWeight.bold,
                                                            color: item.earnLoyalty ? const Color(0xFF15803D) : const Color(0xFF64748B),
                                                          ),
                                                        ),
                                                      ],
                                                    ),
                                                  ),
                                                ),
                                              ],
                                            ),
                                            const SizedBox(height: 4),
                                            Text(
                                              item.machineType == 'paket_cuci_kering'
                                                  ? 'Jenis: Paket Kombo (Cuci + Pengering)'
                                                  : (item.machineType == 'cuci'
                                                      ? 'Jenis: Otomatis Mesin Cuci'
                                                      : (item.machineType == 'pengering'
                                                          ? 'Jenis: Otomatis Mesin Pengering'
                                                          : 'Jenis: Layanan Toko')),
                                              style: TextStyle(
                                                fontSize: 11.5,
                                                color: item.machineType == 'paket_cuci_kering' ? const Color(0xFF4F46E5) : const Color(0xFF64748B),
                                                fontWeight: item.machineType == 'paket_cuci_kering' ? FontWeight.bold : FontWeight.normal,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),

                                      Expanded(
                                        flex: 2,
                                        child: Text(
                                          formatRp(item.harga),
                                          style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13.5, color: Color(0xFF0F172A)),
                                        ),
                                      ),

                                      Expanded(
                                        flex: 2,
                                        child: Row(
                                          children: [
                                            Container(
                                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                                              decoration: BoxDecoration(
                                                color: item.isUnlimitedStock || (item.stock ?? 0) > 0 ? const Color(0xFFECFDF5) : const Color(0xFFFEF2F2),
                                                borderRadius: BorderRadius.circular(20),
                                              ),
                                              child: Text(
                                                item.isUnlimitedStock ? 'Unlimited' : '${item.stock ?? 0} unit',
                                                style: TextStyle(
                                                  fontSize: 10.5,
                                                  fontWeight: FontWeight.bold,
                                                  color: item.isUnlimitedStock || (item.stock ?? 0) > 0 ? const Color(0xFF047857) : const Color(0xFFB91C1C),
                                                ),
                                              ),
                                            ),
                                            if (!item.isUnlimitedStock && item.isStaffRestockable) ...[
                                              const SizedBox(width: 6),
                                              const Icon(Icons.verified_user_rounded, color: Colors.orange, size: 14),
                                            ],
                                          ],
                                        ),
                                      ),

                                      Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          IconButton(
                                            icon: const Icon(Icons.edit_note_rounded, color: Color(0xFF4E80EE), size: 20),
                                            tooltip: 'Edit Item',
                                            style: IconButton.styleFrom(hoverColor: const Color(0xFFEEF2FF)),
                                            onPressed: () => _showEditItemDialog(item),
                                          ),
                                          if (!item.isUnlimitedStock) ...[
                                            IconButton(
                                              icon: Icon(
                                                item.isStaffRestockable ? Icons.verified_user_rounded : Icons.gpp_maybe_rounded,
                                                color: item.isStaffRestockable ? Colors.orange : const Color(0xFF94A3B8),
                                                size: 18,
                                              ),
                                              tooltip: item.isStaffRestockable ? 'Larang Restock Kasir' : 'Izinkan Restock Kasir',
                                              style: IconButton.styleFrom(hoverColor: const Color(0xFFF1F5F9)),
                                              onPressed: () => _toggleStaffRestockable(item),
                                            ),
                                            IconButton(
                                              icon: const Icon(Icons.inventory_rounded, color: Color(0xFF64748B), size: 18),
                                              tooltip: 'Ubah Stok',
                                              style: IconButton.styleFrom(hoverColor: const Color(0xFFF1F5F9)),
                                              onPressed: () => _updateStock(item),
                                            ),
                                          ],
                                          IconButton(
                                            icon: const Icon(Icons.delete_outline_rounded, color: Colors.redAccent, size: 18),
                                            tooltip: 'Hapus Item',
                                            style: IconButton.styleFrom(hoverColor: Colors.red.withValues(alpha: 0.05)),
                                            onPressed: () async {
                                              final confirm = await showDialog<bool>(
                                                context: context,
                                                builder: (context) => AlertDialog(
                                                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                                                  backgroundColor: Colors.white,
                                                  title: const Text('Hapus Item', style: TextStyle(fontWeight: FontWeight.bold)),
                                                  content: Text('Apakah Anda yakin ingin menghapus "${item.nama}"?'),
                                                  actions: [
                                                    TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Batal', style: TextStyle(color: Color(0xFF64748B)))),
                                                    ElevatedButton(
                                                      style: ElevatedButton.styleFrom(backgroundColor: Colors.red, foregroundColor: Colors.white),
                                                      onPressed: () => Navigator.pop(context, true),
                                                      child: const Text('Hapus'),
                                                    ),
                                                  ],
                                                ),
                                              );
                                              if (confirm == true) {
                                                await _repository.deleteTransaction(item.id!);
                                                _loadItems();
                                              }
                                            },
                                          ),
                                        ],
                                      ),
                                    ],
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
        ],
      ),
    );
  }
}
