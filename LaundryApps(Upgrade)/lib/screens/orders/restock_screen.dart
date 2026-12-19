import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../transactions/transaction_repository.dart';
import '../../transactions/user_repository.dart';
import '../../database/models/transaction_model.dart';
import '../../utils/currency_format.dart';

class RestockScreen extends StatefulWidget {
  final bool showAppBar;
  const RestockScreen({Key? key, this.showAppBar = true}) : super(key: key);

  @override
  State<RestockScreen> createState() => _RestockScreenState();
}

class _RestockScreenState extends State<RestockScreen> {
  final TransactionRepository _repository = TransactionRepository();
  List<TransactionModel> _items = [];
  bool _isLoading = true;
  bool _isAdmin = false;
  int? _currentUserId;
  String? _currentUserName;

  final Color primaryColor = const Color(0xFF2563EB); // Vibrant Primary Blue
  final Color backgroundColor = const Color(0xFFF1F5F9); // Crisp Slate 100

  @override
  void initState() {
    super.initState();
    _loadItems();
  }

  Future<void> _loadItems() async {
    setState(() => _isLoading = true);
    try {
      final prefs = await SharedPreferences.getInstance();
      final userId = prefs.getInt('user_id');
      bool adminFlag = false;
      String? userName;
      if (userId != null) {
        final user = await UserRepository().getUserById(userId);
        adminFlag = (user?.role == 'admin');
        userName = user?.username;
      }

      final items = await _repository.getAllTransactions();
      setState(() {
        _isAdmin = adminFlag;
        _currentUserId = userId;
        _currentUserName = userName;
        _items = items
            .where((item) =>
                item.type == TransactionType.item &&
                !item.isUnlimitedStock &&
                (adminFlag || item.isStaffRestockable))
            .toList();
        _isLoading = false;
      });
    } catch (e) {
      setState(() => _isLoading = false);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Gagal memuat barang: $e'), backgroundColor: const Color(0xFFDC2626)),
        );
      }
    }
  }

  Future<void> _showRestockDialog(TransactionModel item) async {
    final TextEditingController quantityController = TextEditingController(text: '10');
    int addedAmount = 10;
    bool isSaving = false;
    final int currentStock = item.stock ?? 0;

    Color stockBadgeBg;
    Color stockBadgeBorder;
    Color stockBadgeText;
    if (currentStock <= 0) {
      stockBadgeBg = const Color(0xFFFEE2E2);
      stockBadgeBorder = const Color(0xFFFCA5A5);
      stockBadgeText = const Color(0xFFB91C1C);
    } else if (currentStock <= 5) {
      stockBadgeBg = const Color(0xFFFEF3C7);
      stockBadgeBorder = const Color(0xFFFDE68A);
      stockBadgeText = const Color(0xFFB45309);
    } else {
      stockBadgeBg = const Color(0xFFDCFCE7);
      stockBadgeBorder = const Color(0xFF86EFAC);
      stockBadgeText = const Color(0xFF15803D);
    }

    return showDialog(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) {
          return AlertDialog(
            backgroundColor: Colors.white,
            surfaceTintColor: Colors.transparent,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
            titlePadding: const EdgeInsets.fromLTRB(24, 20, 20, 0),
            contentPadding: const EdgeInsets.fromLTRB(24, 16, 24, 16),
            actionsPadding: const EdgeInsets.fromLTRB(24, 0, 24, 20),
            title: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: const Color(0xFFEFF6FF),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: const Color(0xFFBFDBFE)),
                  ),
                  child: Icon(Icons.add_shopping_cart_rounded, color: primaryColor, size: 22),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'Restock Barang',
                        style: TextStyle(fontSize: 12, color: Color(0xFF64748B), fontWeight: FontWeight.w700),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        item.nama,
                        style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w900, color: Color(0xFF0F172A)),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  onPressed: () => Navigator.pop(context),
                  icon: const Icon(Icons.close_rounded, color: Color(0xFF64748B), size: 20),
                  tooltip: 'Tutup',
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
                    const Divider(height: 1, color: Color(0xFFE2E8F0)),
                    const SizedBox(height: 16),

                    // Stock Info Banner
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                      decoration: BoxDecoration(
                        color: const Color(0xFFF8FAFC),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: const Color(0xFFCBD5E1)),
                      ),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          const Row(
                            children: [
                              Icon(Icons.inventory_2_outlined, size: 16, color: Color(0xFF64748B)),
                              SizedBox(width: 8),
                              Text('Stok Saat Ini:', style: TextStyle(color: Color(0xFF475569), fontSize: 13, fontWeight: FontWeight.w600)),
                            ],
                          ),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                            decoration: BoxDecoration(
                              color: stockBadgeBg,
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(color: stockBadgeBorder),
                            ),
                            child: Text(
                              '$currentStock pcs',
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w900,
                                color: stockBadgeText,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 18),

                    // Amount Input Field
                    TextField(
                      controller: quantityController,
                      keyboardType: TextInputType.number,
                      autofocus: true,
                      style: TextStyle(fontSize: 22, fontWeight: FontWeight.w900, color: primaryColor),
                      textAlign: TextAlign.center,
                      decoration: InputDecoration(
                        labelText: 'Jumlah Tambahan Stok',
                        labelStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: Color(0xFF475569)),
                        suffixText: 'pcs',
                        suffixStyle: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: Color(0xFF64748B)),
                        prefixIcon: Icon(Icons.add_box_rounded, color: primaryColor),
                        filled: true,
                        fillColor: const Color(0xFFF8FAFC),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                          borderSide: const BorderSide(color: Color(0xFF94A3B8), width: 1.5),
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                          borderSide: BorderSide(color: primaryColor, width: 2),
                        ),
                      ),
                      onChanged: (val) {
                        setDialogState(() {
                          addedAmount = int.tryParse(val) ?? 0;
                        });
                      },
                    ),
                    const SizedBox(height: 16),

                    // Quick Selection Chips
                    const Text(
                      'Pilihan Cepat:',
                      style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: Color(0xFF64748B)),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [5, 10, 20, 50, 100].map((amount) {
                        final isSelected = addedAmount == amount;
                        return InkWell(
                          onTap: () {
                            setDialogState(() {
                              addedAmount = amount;
                              quantityController.text = amount.toString();
                              quantityController.selection = TextSelection.fromPosition(
                                TextPosition(offset: quantityController.text.length),
                              );
                            });
                          },
                          borderRadius: BorderRadius.circular(8),
                          child: AnimatedContainer(
                            duration: const Duration(milliseconds: 150),
                            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                            decoration: BoxDecoration(
                              color: isSelected ? primaryColor : const Color(0xFFF1F5F9),
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(
                                color: isSelected ? const Color(0xFF1D4ED8) : const Color(0xFFCBD5E1),
                                width: isSelected ? 1.5 : 1,
                              ),
                              boxShadow: isSelected
                                  ? [BoxShadow(color: primaryColor.withValues(alpha: 0.3), blurRadius: 4, offset: const Offset(0, 2))]
                                  : null,
                            ),
                            child: Text(
                              '+$amount',
                              style: TextStyle(
                                color: isSelected ? Colors.white : const Color(0xFF1E293B),
                                fontWeight: FontWeight.w800,
                                fontSize: 13,
                              ),
                            ),
                          ),
                        );
                      }).toList(),
                    ),
                  ],
                ),
              ),
            ),
            actions: [
              OutlinedButton(
                onPressed: () => Navigator.pop(context),
                style: OutlinedButton.styleFrom(
                  foregroundColor: const Color(0xFF64748B),
                  side: const BorderSide(color: Color(0xFFCBD5E1)),
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                ),
                child: const Text('Batal', style: TextStyle(fontWeight: FontWeight.w700)),
              ),
              ElevatedButton.icon(
                onPressed: (addedAmount <= 0 || isSaving)
                    ? null
                    : () async {
                        isSaving = true;
                        setDialogState(() {});
                        try {
                          final success = await _repository.increaseStock(
                            item.id!,
                            addedAmount,
                            userId: _currentUserId,
                            userName: _currentUserName,
                            notes: 'Restock Manual Inventaris',
                          );
                          if (context.mounted) {
                            Navigator.pop(context);
                            if (success) {
                              _loadItems();
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(
                                  backgroundColor: const Color(0xFF15803D),
                                  content: Text('Stok "${item.nama}" berhasil ditambah +$addedAmount pcs.'),
                                ),
                              );
                            } else {
                              ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(backgroundColor: Color(0xFFDC2626), content: Text('Gagal memperbarui stok.')),
                              );
                            }
                          }
                        } finally {
                          isSaving = false;
                        }
                      },
                style: ElevatedButton.styleFrom(
                  backgroundColor: primaryColor,
                  foregroundColor: Colors.white,
                  disabledBackgroundColor: const Color(0xFFCBD5E1),
                  disabledForegroundColor: const Color(0xFF94A3B8),
                  padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                  elevation: 1,
                ),
                icon: const Icon(Icons.check_rounded, size: 18, color: Colors.white),
                label: Text(
                  addedAmount > 0 ? 'Simpan (+$addedAmount pcs)' : 'Simpan',
                  style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w900),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // Calculate stats
    final totalProducts = _items.length;
    final outOfStockCount = _items.where((it) => (it.stock ?? 0) <= 0).length;
    final criticalStockCount = _items.where((it) => (it.stock ?? 0) > 0 && (it.stock ?? 0) <= 5).length;

    return Scaffold(
      backgroundColor: backgroundColor,
      appBar: widget.showAppBar
          ? AppBar(
              title: const Text('Restock Inventaris', style: TextStyle(fontWeight: FontWeight.bold)),
              backgroundColor: Colors.white,
              foregroundColor: const Color(0xFF0F172A),
              elevation: 0,
              leading: IconButton(
                icon: const Icon(Icons.arrow_back_ios_new_rounded),
                onPressed: () => Navigator.pop(context),
              ),
            )
          : null,
      body: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 1. Left Panel: Quick stats & overview (330px)
          Container(
            width: 330,
            decoration: const BoxDecoration(
              color: Colors.white,
              border: Border(right: BorderSide(color: Color(0xFFCBD5E1), width: 1.5)),
            ),
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Row(
                    children: [
                      Icon(Icons.analytics_rounded, color: Color(0xFF0F172A), size: 20),
                      SizedBox(width: 8),
                      Text(
                        'Informasi Inventaris',
                        style: TextStyle(fontSize: 16, fontWeight: FontWeight.w900, color: Color(0xFF0F172A)),
                      ),
                    ],
                  ),
                  const SizedBox(height: 18),

                  // Total Card
                  _buildStatTile(
                    label: 'Total Produk Fisik',
                    value: '$totalProducts item',
                    bgColor: const Color(0xFFEFF6FF),
                    borderColor: const Color(0xFFBFDBFE),
                    textColor: const Color(0xFF1D4ED8),
                    iconBgColor: primaryColor,
                    icon: Icons.inventory_2_rounded,
                  ),
                  const SizedBox(height: 14),

                  // Critical Stock Card
                  _buildStatTile(
                    label: 'Stok Kritis (<= 5)',
                    value: '$criticalStockCount item',
                    bgColor: const Color(0xFFFFFBEB),
                    borderColor: const Color(0xFFFDE68A),
                    textColor: const Color(0xFFB45309),
                    iconBgColor: const Color(0xFFD97706),
                    icon: Icons.warning_amber_rounded,
                  ),
                  const SizedBox(height: 14),

                  // Out of Stock Card
                  _buildStatTile(
                    label: 'Stok Habis',
                    value: '$outOfStockCount item',
                    bgColor: const Color(0xFFFEF2F2),
                    borderColor: const Color(0xFFFECACA),
                    textColor: const Color(0xFFB91C1C),
                    iconBgColor: const Color(0xFFDC2626),
                    icon: Icons.error_outline_rounded,
                  ),

                  const SizedBox(height: 24),
                  const Divider(height: 1, color: Color(0xFFE2E8F0)),
                  const SizedBox(height: 20),

                  // Rules card
                  Container(
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(
                      color: const Color(0xFFF8FAFC),
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(color: const Color(0xFFCBD5E1), width: 1.5),
                    ),
                    child: const Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(Icons.lightbulb_outline_rounded, size: 18, color: Color(0xFF2563EB)),
                            SizedBox(width: 8),
                            Text('Panduan Restock', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 13, color: Color(0xFF1E293B))),
                          ],
                        ),
                        SizedBox(height: 8),
                        Text(
                          'Kasir atau staff hanya diperbolehkan menambah jumlah stok barang fisik yang mendapat izin restock oleh pemilik laundry.',
                          style: TextStyle(fontSize: 11.5, color: Color(0xFF475569), height: 1.45, fontWeight: FontWeight.w500),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),

          // 2. Right Panel: Product Grid List (Expanded)
          Expanded(
            child: Padding(
              padding: const EdgeInsets.all(24.0),
              child: _isLoading
                  ? const Center(child: CircularProgressIndicator())
                  : _items.isEmpty
                      ? _buildEmptyPlaceholder()
                      : Container(
                          padding: const EdgeInsets.all(22),
                          decoration: BoxDecoration(
                            color: Colors.white,
                            borderRadius: BorderRadius.circular(20),
                            border: Border.all(color: const Color(0xFFCBD5E1), width: 1.5),
                            boxShadow: [
                              BoxShadow(
                                color: const Color(0xFF0F172A).withValues(alpha: 0.04),
                                blurRadius: 10,
                                offset: const Offset(0, 3),
                              ),
                            ],
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Row(
                                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                children: [
                                  const Row(
                                    children: [
                                      Icon(Icons.grid_view_rounded, color: Color(0xFF0F172A), size: 20),
                                      SizedBox(width: 10),
                                      Text(
                                        'Pilih Barang Untuk Ditambah',
                                        style: TextStyle(fontSize: 17, fontWeight: FontWeight.w900, color: Color(0xFF0F172A)),
                                      ),
                                    ],
                                  ),
                                  OutlinedButton.icon(
                                    icon: const Icon(Icons.refresh_rounded, size: 16),
                                    label: const Text('Refresh', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700)),
                                    onPressed: _loadItems,
                                    style: OutlinedButton.styleFrom(
                                      foregroundColor: const Color(0xFF475569),
                                      side: const BorderSide(color: Color(0xFFCBD5E1)),
                                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 16),
                              const Divider(height: 1, color: Color(0xFFE2E8F0)),
                              const SizedBox(height: 16),
                              Expanded(
                                child: GridView.builder(
                                  gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                                    maxCrossAxisExtent: 300,
                                    mainAxisSpacing: 16,
                                    crossAxisSpacing: 16,
                                    childAspectRatio: 1.35,
                                  ),
                                  itemCount: _items.length,
                                  itemBuilder: (context, index) {
                                    final item = _items[index];
                                    final currentStock = item.stock ?? 0;

                                    Color stockBadgeBg;
                                    Color stockBadgeBorder;
                                    Color stockBadgeText;
                                    IconData stockIcon;
                                    String statusText;

                                    if (currentStock <= 0) {
                                      stockBadgeBg = const Color(0xFFFEE2E2);
                                      stockBadgeBorder = const Color(0xFFFCA5A5);
                                      stockBadgeText = const Color(0xFF991B1B);
                                      stockIcon = Icons.error_outline_rounded;
                                      statusText = 'Habis';
                                    } else if (currentStock <= 5) {
                                      stockBadgeBg = const Color(0xFFFEF3C7);
                                      stockBadgeBorder = const Color(0xFFFDE68A);
                                      stockBadgeText = const Color(0xFF92400E);
                                      stockIcon = Icons.warning_amber_rounded;
                                      statusText = 'Kritis';
                                    } else {
                                      stockBadgeBg = const Color(0xFFDCFCE7);
                                      stockBadgeBorder = const Color(0xFF86EFAC);
                                      stockBadgeText = const Color(0xFF166534);
                                      stockIcon = Icons.check_circle_outline_rounded;
                                      statusText = 'Aman';
                                    }

                                    return Container(
                                      padding: const EdgeInsets.all(16),
                                      decoration: BoxDecoration(
                                        color: const Color(0xFFF8FAFC),
                                        borderRadius: BorderRadius.circular(16),
                                        border: Border.all(color: const Color(0xFFCBD5E1), width: 1.5),
                                        boxShadow: [
                                          BoxShadow(
                                            color: const Color(0xFF0F172A).withValues(alpha: 0.03),
                                            blurRadius: 6,
                                            offset: const Offset(0, 2),
                                          ),
                                        ],
                                      ),
                                      child: Column(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        children: [
                                          Row(
                                            children: [
                                              CircleAvatar(
                                                radius: 14,
                                                backgroundColor: const Color(0xFFEFF6FF),
                                                child: Icon(Icons.inventory_2_rounded, size: 16, color: primaryColor),
                                              ),
                                              const SizedBox(width: 8),
                                              Expanded(
                                                child: Text(
                                                  item.nama,
                                                  style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 14.5, color: Color(0xFF0F172A)),
                                                  maxLines: 1,
                                                  overflow: TextOverflow.ellipsis,
                                                ),
                                              ),
                                            ],
                                          ),
                                          const SizedBox(height: 6),
                                          Text(
                                            formatRp(item.harga),
                                            style: const TextStyle(color: Color(0xFF2563EB), fontSize: 13, fontWeight: FontWeight.w800),
                                          ),
                                          const Spacer(),
                                          Row(
                                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                            children: [
                                              Container(
                                                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                                                decoration: BoxDecoration(
                                                  color: stockBadgeBg,
                                                  borderRadius: BorderRadius.circular(8),
                                                  border: Border.all(color: stockBadgeBorder),
                                                ),
                                                child: Row(
                                                  mainAxisSize: MainAxisSize.min,
                                                  children: [
                                                    Icon(stockIcon, size: 12, color: stockBadgeText),
                                                    const SizedBox(width: 4),
                                                    Text(
                                                      '$statusText: $currentStock pcs',
                                                      style: TextStyle(
                                                        fontSize: 11,
                                                        fontWeight: FontWeight.w800,
                                                        color: stockBadgeText,
                                                      ),
                                                    ),
                                                  ],
                                                ),
                                              ),
                                              ElevatedButton.icon(
                                                onPressed: () => _showRestockDialog(item),
                                                style: ElevatedButton.styleFrom(
                                                  backgroundColor: primaryColor,
                                                  foregroundColor: Colors.white,
                                                  elevation: 1,
                                                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                                                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                                                ),
                                                icon: const Icon(Icons.add_rounded, size: 16, color: Colors.white),
                                                label: const Text(
                                                  'Restock',
                                                  style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w800, color: Colors.white),
                                                ),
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

  Widget _buildStatTile({
    required String label,
    required String value,
    required Color bgColor,
    required Color borderColor,
    required Color textColor,
    required Color iconBgColor,
    required IconData icon,
  }) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: borderColor, width: 1.5),
        boxShadow: [
          BoxShadow(
            color: iconBgColor.withValues(alpha: 0.06),
            blurRadius: 6,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: iconBgColor,
              borderRadius: BorderRadius.circular(10),
              boxShadow: [
                BoxShadow(
                  color: iconBgColor.withValues(alpha: 0.25),
                  blurRadius: 4,
                  offset: const Offset(0, 1),
                ),
              ],
            ),
            child: Icon(icon, color: Colors.white, size: 20),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(label, style: const TextStyle(fontSize: 11.5, color: Color(0xFF475569), fontWeight: FontWeight.w700)),
                const SizedBox(height: 2),
                Text(value, style: TextStyle(fontSize: 16, fontWeight: FontWeight.w900, color: textColor)),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildEmptyPlaceholder() {
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(Icons.inventory_2_rounded, size: 64, color: Colors.grey[400]),
          const SizedBox(height: 16),
          const Text(
            'Tidak ada barang fisik restockable',
            style: TextStyle(fontWeight: FontWeight.w800, color: Color(0xFF475569), fontSize: 15),
          ),
        ],
      ),
    );
  }
}
