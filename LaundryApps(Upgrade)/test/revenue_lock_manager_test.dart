import 'package:flutter_test/flutter_test.dart';
import 'package:laundry_apps/database/models/user_model.dart';
import 'package:laundry_apps/utils/revenue_lock_manager.dart';

void main() {
  group('RevenueLockManager Unit Tests', () {
    late RevenueLockManager manager;

    setUp(() {
      manager = RevenueLockManager.instance;
      manager.reset();
    });

    tearDown(() {
      manager.reset();
    });

    test('Admin user always sees revenue without unlocking', () {
      final adminUser = UserModel(
        id: 1,
        username: 'admin_boss',
        password: 'password123',
        role: 'admin',
      );

      expect(manager.isRevenueVisible(adminUser), isTrue);
      expect(manager.formatRevenue(50000, user: adminUser), 'Rp 50.000');
      expect(
        manager.formatOrderCountWithOmzet(4, 120000, user: adminUser),
        '4 Nota (Rp 120.000)',
      );
    });

    test('Non-admin user (kasir/operator) has revenue masked and locked by default', () {
      final cashierUser = UserModel(
        id: 2,
        username: 'kasir_siti',
        password: 'password123',
        role: 'user',
      );

      expect(manager.isRevenueVisible(cashierUser), isFalse);
      expect(manager.formatRevenue(50000, user: cashierUser), 'Rp •••••• 🔒');
      expect(
        manager.formatOrderCountWithOmzet(4, 120000, user: cashierUser),
        '4 Nota (Rp •••••• 🔒)',
      );
    });

    test('Unlocking in session reveals revenue for non-admin, and locking hides it again', () {
      final cashierUser = UserModel(
        id: 3,
        username: 'kasir_budi',
        password: 'password123',
        role: 'user',
      );

      // Initially locked
      expect(manager.isRevenueVisible(cashierUser), isFalse);
      expect(manager.formatRevenue(75000, user: cashierUser), 'Rp •••••• 🔒');

      // Admin unlocks session
      manager.isUnlockedNotifier.value = true;
      expect(manager.isRevenueVisible(cashierUser), isTrue);
      expect(manager.formatRevenue(75000, user: cashierUser), 'Rp 75.000');
      expect(
        manager.formatOrderCountWithOmzet(3, 75000, user: cashierUser),
        '3 Nota (Rp 75.000)',
      );

      // Re-locking locks it again
      manager.lock();
      expect(manager.isRevenueVisible(cashierUser), isFalse);
      expect(manager.formatRevenue(75000, user: cashierUser), 'Rp •••••• 🔒');
    });

    test('Reset clears unlocked status and cached admin state', () {
      manager.setAdminStatus(true);
      manager.isUnlockedNotifier.value = true;
      expect(manager.isRevenueVisible(), isTrue);

      manager.reset();
      expect(manager.isUnlocked, isFalse);
      expect(manager.isRevenueVisible(), isFalse);
    });

    test('formatWithLabel masks properly when locked and shows when unlocked', () {
      final cashierUser = UserModel(
        id: 4,
        username: 'kasir_ani',
        password: 'password123',
        role: 'user',
      );

      expect(
        manager.formatWithLabel('Kas Masuk: ', 100000, user: cashierUser),
        'Kas Masuk: (Rp •••••• 🔒)',
      );

      manager.isUnlockedNotifier.value = true;
      expect(
        manager.formatWithLabel('Kas Masuk: ', 100000, user: cashierUser),
        'Kas Masuk: Rp 100.000',
      );
    });
  });
}
