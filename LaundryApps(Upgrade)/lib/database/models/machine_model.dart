class MachineModel {
  final int? id;
  final String name;
  final String url;
  final String machineType;
  final String key;
  final int sortOrder;
  final String? externalId;
  final String provider;
  final bool isActive;
  final DateTime createdAt;

  MachineModel({
    this.id,
    required this.name,
    this.machineType = 'cuci',
    required this.url,
    required this.key,
    this.sortOrder = 0,
    this.externalId,
    this.provider = 'manual',
    this.isActive = true,
    required this.createdAt,
  });

  Map<String, dynamic> toMap() {
    return {
      'id': id,
      'machine_type': machineType,
      'name': name,
      'url': url,
      'key': key,
      'sort_order': sortOrder,
      'external_id': externalId,
      'provider': provider,
      'is_active': isActive ? 1 : 0,
      'created_at': createdAt.toIso8601String(),
    };
  }

  factory MachineModel.fromMap(Map<String, dynamic> map) {
    final rawSort = map['sort_order'];
    final parsedSort = rawSort is int ? rawSort : (int.tryParse('${rawSort ?? 0}') ?? 0);
    final rawActive = map['is_active'];
    final bool active = rawActive == null
        ? true
        : (rawActive is bool
            ? rawActive
            : (rawActive is num ? rawActive != 0 : rawActive.toString() != '0'));
    final rawExt = map['external_id']?.toString().trim();
    return MachineModel(
      id: map['id'],
      machineType: map['machine_type'] ?? 'cuci',
      name: map['name'] ?? '',
      url: map['url'] ?? '',
      key: map['key'] ?? '',
      sortOrder: parsedSort,
      externalId: (rawExt != null && rawExt.isNotEmpty) ? rawExt : null,
      provider: (map['provider']?.toString().trim().isNotEmpty == true)
          ? map['provider'].toString().trim()
          : 'manual',
      isActive: active,
      createdAt: map['created_at'] != null ? DateTime.parse(map['created_at']) : DateTime.now(),
    );
  }
}
