import 'db_encryption_helper.dart';

class OrderItem {
  final int? id;
  final int itemId;
  final String itemName;
  final int quantity;
  final int price;
  final String? note;
  final String? machineType;
  final bool earnLoyalty;

  OrderItem({
    this.id,
    required this.itemId,
    required this.itemName,
    required this.quantity,
    required this.price,
    this.note,
    this.machineType,
    this.earnLoyalty = true,
  });

  Map<String, dynamic> toMap() {
    return {
      'id': id,
      'item_id': itemId,
      'item_name': itemName,
      'quantity': quantity,
      'price': price,
      'note': note != null ? DbEncryptionHelper.encrypt(note!) : null,
      'earn_loyalty': earnLoyalty ? 1 : 0,
    };
  }

  factory OrderItem.fromMap(Map<String, dynamic> map) {
    return OrderItem(
      id: map['id'],
      itemId: map['item_id'],
      itemName: map['item_name'],
      quantity: map['quantity'],
      price: map['price'],
      note: map['note'] != null ? DbEncryptionHelper.decrypt(map['note']) : null,
      machineType: map['machine_type'],
      earnLoyalty: map['earn_loyalty'] != null
          ? (map['earn_loyalty'] == 1 || map['earn_loyalty'] == true)
          : (map['item_earn_loyalty'] == null ? true : (map['item_earn_loyalty'] == 1 || map['item_earn_loyalty'] == true)),
    );
  }

  OrderItem copyWith({
    int? id,
    int? itemId,
    String? itemName,
    int? quantity,
    int? price,
    String? note,
    String? machineType,
    bool? earnLoyalty,
  }) {
    return OrderItem(
      id: id ?? this.id,
      itemId: itemId ?? this.itemId,
      itemName: itemName ?? this.itemName,
      quantity: quantity ?? this.quantity,
      price: price ?? this.price,
      note: note ?? this.note,
      machineType: machineType ?? this.machineType,
      earnLoyalty: earnLoyalty ?? this.earnLoyalty,
    );
  }
}

class Order {
  final int? id;
  final int? customerId;
  final String customerName;
  final String? customerPhone;
  final DateTime orderDate;
  final int totalAmount;
  final List<OrderItem> items;
  final String status;
  final int userId;
  final bool isPaid;
  final int paidAmount;
  final String paymentMethod;
  final String? qrisUrl;
  final String? qrisId;
  final DateTime? qrisCreatedAt;
  final String? qrisStatus;
  final DateTime? paymentTimestamp;
  final int? assignedMachineId;
  final DateTime? machineStartedAt;
  final bool loyaltyClaimed;
  final int washSequence;
  final int stampsUsed;
  final int cashReceived;
  final int changeAmount;
  final String? clientOrderId;

  Order({
    this.id,
    this.customerId,
    required this.customerName,
    this.customerPhone,
    required this.orderDate,
    required this.totalAmount,
    required this.items,
    required this.status,
    required this.userId,
    this.isPaid = false,
    this.paidAmount = 0,
    this.paymentMethod = 'cash',
    this.qrisUrl,
    this.qrisId,
    this.qrisCreatedAt,
    this.qrisStatus = 'pending',
    this.paymentTimestamp,
    this.assignedMachineId,
    this.machineStartedAt,
    this.loyaltyClaimed = false,
    this.washSequence = 0,
    this.stampsUsed = 0,
    this.cashReceived = 0,
    this.changeAmount = 0,
    this.clientOrderId,
  });

  Map<String, dynamic> toMap() {
    return {
      'id': id,
      'customer_id': customerId,
      'customer_name': DbEncryptionHelper.encrypt(customerName),
      'customer_phone': customerPhone != null ? DbEncryptionHelper.encrypt(customerPhone!) : null,
      'order_date': orderDate.toIso8601String(),
      'total_amount': totalAmount,
      'status': status,
      'user_id': userId,
      'is_paid': isPaid ? 1 : 0,
      'paid_amount': paidAmount,
      'payment_method': paymentMethod,
      'qris_url': qrisUrl,
      'qris_id': qrisId,
      'qris_created_at': qrisCreatedAt?.toIso8601String(),
      'qris_status': qrisStatus,
      'payment_timestamp': paymentTimestamp?.toIso8601String(),
      'assigned_machine_id': assignedMachineId,
      'machine_started_at': machineStartedAt?.toIso8601String(),
      'loyalty_claimed': loyaltyClaimed ? 1 : 0,
      'wash_sequence': washSequence,
      'stamps_used': stampsUsed,
      'cash_received': cashReceived,
      'change_amount': changeAmount,
      if (clientOrderId != null) 'client_order_id': clientOrderId,
    };
  }

  factory Order.fromMap(Map<String, dynamic> map, List<OrderItem> orderItems) {
    return Order(
      id: map['id'],
      customerId: (map['customer_id'] as num?)?.toInt(),
      customerName: DbEncryptionHelper.decrypt(map['customer_name'] ?? ''),
      customerPhone: map['customer_phone'] != null ? DbEncryptionHelper.decrypt(map['customer_phone']) : null,
      orderDate: DateTime.tryParse(map['order_date']?.toString() ?? '') ?? DateTime.now(),
      totalAmount: (map['total_amount'] as num?)?.toInt() ?? 0,
      status: map['status']?.toString() ?? 'Pending',
      items: orderItems,
      isPaid: map['is_paid'] == 1,
      paidAmount: (map['paid_amount'] as num?)?.toInt() ?? 0,
      userId: (map['user_id'] as num?)?.toInt() ?? 1,
      paymentMethod: map['payment_method']?.toString() ?? 'cash',
      qrisUrl: map['qris_url']?.toString(),
      qrisId: map['qris_id']?.toString(),
      qrisCreatedAt: map['qris_created_at'] != null ? DateTime.tryParse(map['qris_created_at'].toString()) : null,
      qrisStatus: map['qris_status']?.toString() ?? 'pending',
      paymentTimestamp: map['payment_timestamp'] != null
          ? DateTime.tryParse(map['payment_timestamp'].toString())
          : null,
      assignedMachineId: (map['assigned_machine_id'] as num?)?.toInt(),
      machineStartedAt: map['machine_started_at'] != null
          ? DateTime.tryParse(map['machine_started_at'].toString())
          : null,
      loyaltyClaimed: (map['loyalty_claimed'] == 1 || map['loyalty_claimed'] == true),
      washSequence: (map['wash_sequence'] as num?)?.toInt() ?? 0,
      stampsUsed: (map['stamps_used'] as num?)?.toInt() ?? 0,
      cashReceived: (map['cash_received'] as num?)?.toInt() ?? 0,
      changeAmount: (map['change_amount'] as num?)?.toInt() ?? 0,
      clientOrderId: map['client_order_id']?.toString(),
    );
  }

  /// Detects legacy gosok orders where `price` already stored `(unitPrice * weight)` while
  /// `quantity` stored `ceil(weight)` (so multiplying `price * quantity` would overstate the total).
  static bool isPreMultipliedGosokOrder(Order order) {
    if (order.items.isEmpty || order.totalAmount <= 0) return false;
    final allGosok = order.items.every((it) => (it.machineType ?? '').toLowerCase() == 'gosok');
    if (!allGosok) return false;
    final hasMultiQty = order.items.any((it) => it.quantity > 1);
    if (!hasMultiQty) return false;
    final sumPrice = order.items.fold<int>(0, (s, it) => s + it.price);
    final sumProduct = order.items.fold<int>(0, (s, it) => s + (it.price * it.quantity));
    return sumPrice == order.totalAmount && sumProduct > order.totalAmount;
  }

  /// Returns the accurate line subtotal for [item], preventing double-multiplication on legacy gosok orders.
  int effectiveItemSubtotal(OrderItem item) {
    if (isPreMultipliedGosokOrder(this)) return item.price;
    return item.price * item.quantity;
  }

  Order copyWith({
    int? id,
    int? customerId,
    String? customerName,
    String? customerPhone,
    DateTime? orderDate,
    int? totalAmount,
    List<OrderItem>? items,
    String? status,
    int? userId,
    bool? isPaid,
    int? paidAmount,
    String? paymentMethod,
    String? qrisUrl,
    String? qrisId,
    DateTime? qrisCreatedAt,
    String? qrisStatus,
    DateTime? paymentTimestamp,
    int? assignedMachineId,
    DateTime? machineStartedAt,
    bool? loyaltyClaimed,
    int? washSequence,
    int? stampsUsed,
    int? cashReceived,
    int? changeAmount,
    String? clientOrderId,
  }) {
    return Order(
      id: id ?? this.id,
      customerId: customerId ?? this.customerId,
      customerName: customerName ?? this.customerName,
      customerPhone: customerPhone ?? this.customerPhone,
      orderDate: orderDate ?? this.orderDate,
      totalAmount: totalAmount ?? this.totalAmount,
      items: items ?? this.items,
      status: status ?? this.status,
      userId: userId ?? this.userId,
      isPaid: isPaid ?? this.isPaid,
      paidAmount: paidAmount ?? this.paidAmount,
      paymentMethod: paymentMethod ?? this.paymentMethod,
      qrisUrl: qrisUrl ?? this.qrisUrl,
      qrisId: qrisId ?? this.qrisId,
      qrisCreatedAt: qrisCreatedAt ?? this.qrisCreatedAt,
      qrisStatus: qrisStatus ?? this.qrisStatus,
      paymentTimestamp: paymentTimestamp ?? this.paymentTimestamp,
      assignedMachineId: assignedMachineId ?? this.assignedMachineId,
      machineStartedAt: machineStartedAt ?? this.machineStartedAt,
      loyaltyClaimed: loyaltyClaimed ?? this.loyaltyClaimed,
      washSequence: washSequence ?? this.washSequence,
      stampsUsed: stampsUsed ?? this.stampsUsed,
      cashReceived: cashReceived ?? this.cashReceived,
      changeAmount: changeAmount ?? this.changeAmount,
      clientOrderId: clientOrderId ?? this.clientOrderId,
    );
  }
}
