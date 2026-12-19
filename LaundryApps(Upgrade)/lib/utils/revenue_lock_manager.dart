import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../database/models/user_model.dart';
import '../transactions/user_repository.dart';
import 'currency_format.dart';
import 'style_constants.dart';

/// Subclass of [ValueNotifier] allowing [RevenueLockManager] to notify all
/// existing listeners when either the session unlock state OR the global
/// lock-enabled toggle changes.
class RevenueLockNotifier extends ValueNotifier<bool> {
  RevenueLockNotifier(super.value);

  void notifyStateChanged() => notifyListeners();
}

/// Centralized manager for hiding/locking aggregate revenue and financial totals
/// for non-admin roles (e.g. kasir/operator), requiring an admin password to reveal.
/// Can be globally enabled or disabled by Admin via [setLockEnabled].
class RevenueLockManager {
  RevenueLockManager._internal();
  static final RevenueLockManager instance = RevenueLockManager._internal();

  static const String prefKeyEnabled = 'revenue_lock_enabled';

  final UserRepository _userRepo = UserRepository();

  /// Reactive notifier for lock status. `true` means temporarily unlocked in session.
  /// Also fires whenever [isLockEnabledNotifier] changes so all screens rebuild live.
  final RevenueLockNotifier isUnlockedNotifier = RevenueLockNotifier(false);

  /// Reactive notifier for whether the revenue lock feature itself is enabled.
  /// Defaults to `true` (locked for kasir). When `false`, all totals are shown openly.
  final ValueNotifier<bool> isLockEnabledNotifier = ValueNotifier<bool>(true);

  bool get isUnlocked => isUnlockedNotifier.value;
  bool get isLockEnabled => isLockEnabledNotifier.value;

  bool _cachedIsAdmin = false;

  /// Synchronous startup initializer from already-loaded [SharedPreferences].
  void initFromPrefs(SharedPreferences prefs) {
    final enabled = prefs.getBool(prefKeyEnabled) ?? true;
    if (isLockEnabledNotifier.value != enabled) {
      isLockEnabledNotifier.value = enabled;
      if (!enabled) {
        isUnlockedNotifier.value = false;
      }
      isUnlockedNotifier.notifyStateChanged();
    }
  }

  /// Loads persisted lock-enabled flag from [SharedPreferences].
  Future<bool> loadLockSetting() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      initFromPrefs(prefs);
    } catch (_) {}
    return isLockEnabledNotifier.value;
  }

  /// Persists and applies the global revenue lock toggle (Admin setting).
  Future<void> setLockEnabled(bool enabled) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(prefKeyEnabled, enabled);
    } catch (_) {}
    isLockEnabledNotifier.value = enabled;
    // Reset temporary session unlock whenever policy changes so tooltips/state stay clean.
    isUnlockedNotifier.value = false;
    isUnlockedNotifier.notifyStateChanged();
  }

  /// Check and cache if current session user is an admin (and sync persisted lock toggle).
  Future<bool> checkIsAdmin({UserModel? user}) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      initFromPrefs(prefs);
      if (user != null) {
        _cachedIsAdmin = user.role.toLowerCase() == 'admin';
        return _cachedIsAdmin;
      }
      final userId = prefs.getInt('user_id');
      if (userId != null) {
        final fetchedUser = await _userRepo.getUserById(userId);
        _cachedIsAdmin = fetchedUser?.role.toLowerCase() == 'admin';
        return _cachedIsAdmin;
      }
    } catch (_) {
      if (user != null) {
        _cachedIsAdmin = user.role.toLowerCase() == 'admin';
        return _cachedIsAdmin;
      }
    }

    _cachedIsAdmin = false;
    return false;
  }

  /// Sets admin status directly from known user model
  void setAdminStatus(bool isAdmin) {
    _cachedIsAdmin = isAdmin;
  }

  /// Synchronous fast check whether revenue is currently visible.
  /// When lock feature is disabled -> always visible for all roles.
  /// Admin always sees revenue. Non-admin only sees if unlocked.
  bool isRevenueVisible([UserModel? user]) {
    if (!isLockEnabledNotifier.value) {
      return true;
    }
    if (user != null && user.role.toLowerCase() == 'admin') {
      return true;
    }
    if (_cachedIsAdmin) {
      return true;
    }
    return isUnlockedNotifier.value;
  }

  /// Formats currency, masking with `Rp •••••• 🔒` if locked
  String formatRevenue(int amount, {UserModel? user, String placeholder = 'Rp ••••••'}) {
    if (isRevenueVisible(user)) {
      return formatRp(amount);
    }
    return '$placeholder 🔒';
  }

  /// Formats order count with omzet, masking the omzet if locked
  String formatOrderCountWithOmzet(int count, int omzet, {UserModel? user}) {
    if (isRevenueVisible(user)) {
      return '$count Nota (${formatRp(omzet)})';
    }
    return '$count Nota (Rp •••••• 🔒)';
  }

  /// Formats custom text with money amount
  String formatWithLabel(String prefix, int amount, {UserModel? user, String suffix = ''}) {
    if (isRevenueVisible(user)) {
      return '$prefix${formatRp(amount)}$suffix';
    }
    return '$prefix(Rp •••••• 🔒)$suffix';
  }

  /// Prompts for admin password if locked, or offers to re-lock if already unlocked
  Future<bool> promptUnlock(BuildContext context, {UserModel? user}) async {
    // If lock feature is globally disabled, always visible without any prompt
    if (!isLockEnabledNotifier.value) {
      return true;
    }
    // If logged in as admin, always visible
    if (user != null && user.role.toLowerCase() == 'admin') {
      return true;
    }
    if (_cachedIsAdmin) {
      return true;
    }

    // If already unlocked, offer option to re-lock immediately
    if (isUnlockedNotifier.value) {
      final shouldRelock = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          title: const Row(
            children: [
              Icon(Icons.lock_open_rounded, color: StyleConstants.successColor, size: 22),
              SizedBox(width: 10),
              Text('Total Pendapatan Terbuka', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 16)),
            ],
          ),
          content: const Text(
            'Nominal total pendapatan saat ini sedang ditampilkan.\n\nApakah Anda ingin menguncinya kembali sekarang?',
            style: TextStyle(fontSize: 13.5, height: 1.4),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Tetap Buka', style: TextStyle(color: StyleConstants.textMuted, fontWeight: FontWeight.bold)),
            ),
            ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                backgroundColor: StyleConstants.sidebarBackground,
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
              ),
              onPressed: () => Navigator.pop(ctx, true),
              icon: const Icon(Icons.lock_rounded, size: 16),
              label: const Text('Kunci Kembali', style: TextStyle(fontWeight: FontWeight.bold)),
            ),
          ],
        ),
      );

      if (shouldRelock == true) {
        lock();
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Row(
                children: [
                  Icon(Icons.lock_rounded, color: Colors.white, size: 18),
                  SizedBox(width: 8),
                  Text('Total pendapatan berhasil dikunci kembali.'),
                ],
              ),
              backgroundColor: StyleConstants.sidebarBackground,
              behavior: SnackBarBehavior.floating,
              duration: Duration(seconds: 2),
            ),
          );
        }
        return false;
      }
      return true;
    }

    // Show Password Input Dialog
    final passwordController = TextEditingController();
    bool isObscured = true;
    bool isVerifying = false;
    String? errorMessage;

    final result = await showDialog<bool>(
      context: context,
      barrierDismissible: true,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (dialogCtx, setModalState) {
            Future<void> submit() async {
              final pwd = passwordController.text.trim();
              if (pwd.isEmpty) {
                setModalState(() {
                  errorMessage = 'Password admin tidak boleh kosong';
                });
                return;
              }

              setModalState(() {
                isVerifying = true;
                errorMessage = null;
              });

              try {
                final isVerified = await _userRepo.verifyAdminPassword(pwd);
                if (isVerified) {
                  isUnlockedNotifier.value = true;
                  if (dialogCtx.mounted) {
                    Navigator.pop(dialogCtx, true);
                  }
                } else {
                  setModalState(() {
                    isVerifying = false;
                    errorMessage = 'Password admin salah! Silakan coba lagi.';
                  });
                }
              } catch (e) {
                setModalState(() {
                  isVerifying = false;
                  errorMessage = 'Gagal memverifikasi: $e';
                });
              }
            }

            return AlertDialog(
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
              titlePadding: const EdgeInsets.fromLTRB(20, 20, 20, 10),
              contentPadding: const EdgeInsets.fromLTRB(20, 10, 20, 16),
              actionsPadding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
              title: Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: StyleConstants.primaryColor.withValues(alpha: 0.1),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: const Icon(Icons.lock_outline_rounded, color: StyleConstants.primaryColor, size: 22),
                  ),
                  const SizedBox(width: 12),
                  const Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Buka Kunci Total',
                          style: TextStyle(fontWeight: FontWeight.w800, fontSize: 16, color: StyleConstants.textHeading),
                        ),
                        SizedBox(height: 2),
                        Text(
                          'Verifikasi Otoritas Admin',
                          style: TextStyle(fontSize: 11.5, color: StyleConstants.textMuted, fontWeight: FontWeight.w600),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              content: SizedBox(
                width: 380,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Nominal total pendapatan & omzet dikunci untuk peran kasir. Masukkan kata sandi salah satu akun Admin untuk membukanya:',
                      style: TextStyle(fontSize: 13, color: StyleConstants.textBody, height: 1.4),
                    ),
                    const SizedBox(height: 16),
                    TextField(
                      controller: passwordController,
                      autofocus: true,
                      obscureText: isObscured,
                      enabled: !isVerifying,
                      onSubmitted: (_) => submit(),
                      decoration: InputDecoration(
                        labelText: 'Kata Sandi Admin',
                        hintText: 'Masukkan password admin',
                        prefixIcon: const Icon(Icons.vpn_key_rounded, size: 18),
                        suffixIcon: IconButton(
                          icon: Icon(
                            isObscured ? Icons.visibility_off_rounded : Icons.visibility_rounded,
                            size: 18,
                            color: StyleConstants.textMuted,
                          ),
                          onPressed: () => setModalState(() => isObscured = !isObscured),
                        ),
                        errorText: errorMessage,
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                        contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                      ),
                    ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: isVerifying ? null : () => Navigator.pop(dialogCtx, false),
                  child: const Text('Batal', style: TextStyle(color: StyleConstants.textMuted, fontWeight: FontWeight.bold)),
                ),
                ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: StyleConstants.primaryColor,
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                  ),
                  onPressed: isVerifying ? null : submit,
                  child: isVerifying
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                        )
                      : const Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.lock_open_rounded, size: 16),
                            SizedBox(width: 6),
                            Text('Buka Kunci', style: TextStyle(fontWeight: FontWeight.bold)),
                          ],
                        ),
                ),
              ],
            );
          },
        );
      },
    );

    if (result == true && context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Row(
            children: [
              Icon(Icons.lock_open_rounded, color: Colors.white, size: 18),
              SizedBox(width: 8),
              Text('Total pendapatan berhasil dibuka.'),
            ],
          ),
          backgroundColor: StyleConstants.successColor,
          behavior: SnackBarBehavior.floating,
          duration: Duration(seconds: 2),
        ),
      );
      return true;
    }

    return false;
  }

  /// Prompts for admin password to authorize changing sensitive settings (e.g. toggling revenue lock
  /// while a kasir account is logged in). Does NOT alter [isUnlockedNotifier].
  Future<bool> verifyAdminForSetting(
    BuildContext context, {
    String title = 'Verifikasi Otoritas Admin',
    String description =
        'Masukkan kata sandi akun Admin untuk mengubah pengaturan kunci total nominal:',
  }) async {
    final passwordController = TextEditingController();
    bool isObscured = true;
    bool isVerifying = false;
    String? errorMessage;

    final verified = await showDialog<bool>(
      context: context,
      barrierDismissible: true,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (dialogCtx, setModalState) {
            Future<void> submit() async {
              final pwd = passwordController.text.trim();
              if (pwd.isEmpty) {
                setModalState(() {
                  errorMessage = 'Password admin tidak boleh kosong';
                });
                return;
              }
              setModalState(() {
                isVerifying = true;
                errorMessage = null;
              });
              try {
                final ok = await _userRepo.verifyAdminPassword(pwd);
                if (ok) {
                  if (dialogCtx.mounted) Navigator.pop(dialogCtx, true);
                } else {
                  setModalState(() {
                    isVerifying = false;
                    errorMessage = 'Password admin salah! Silakan coba lagi.';
                  });
                }
              } catch (e) {
                setModalState(() {
                  isVerifying = false;
                  errorMessage = 'Gagal memverifikasi: $e';
                });
              }
            }

            return AlertDialog(
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
              title: Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: StyleConstants.primaryColor.withValues(alpha: 0.1),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: const Icon(Icons.admin_panel_settings_rounded, color: StyleConstants.primaryColor, size: 22),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      title,
                      style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 16, color: StyleConstants.textHeading),
                    ),
                  ),
                ],
              ),
              content: SizedBox(
                width: 380,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      description,
                      style: const TextStyle(fontSize: 13, color: StyleConstants.textBody, height: 1.4),
                    ),
                    const SizedBox(height: 14),
                    TextField(
                      controller: passwordController,
                      autofocus: true,
                      obscureText: isObscured,
                      enabled: !isVerifying,
                      onSubmitted: (_) => submit(),
                      decoration: InputDecoration(
                        labelText: 'Kata Sandi Admin',
                        hintText: 'Masukkan password admin',
                        prefixIcon: const Icon(Icons.vpn_key_rounded, size: 18),
                        suffixIcon: IconButton(
                          icon: Icon(
                            isObscured ? Icons.visibility_off_rounded : Icons.visibility_rounded,
                            size: 18,
                            color: StyleConstants.textMuted,
                          ),
                          onPressed: () => setModalState(() => isObscured = !isObscured),
                        ),
                        errorText: errorMessage,
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                        contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                      ),
                    ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: isVerifying ? null : () => Navigator.pop(dialogCtx, false),
                  child: const Text('Batal', style: TextStyle(color: StyleConstants.textMuted, fontWeight: FontWeight.bold)),
                ),
                ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: StyleConstants.primaryColor,
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                  ),
                  onPressed: isVerifying ? null : submit,
                  child: isVerifying
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                        )
                      : const Text('Verifikasi', style: TextStyle(fontWeight: FontWeight.bold)),
                ),
              ],
            );
          },
        );
      },
    );

    return verified == true;
  }

  /// Lock revenue visibility again
  void lock() {
    isUnlockedNotifier.value = false;
  }

  /// Reset session state (e.g. on logout). Preserves the admin-configured [isLockEnabled] setting.
  void reset() {
    _cachedIsAdmin = false;
    isUnlockedNotifier.value = false;
  }

  /// Full reset including [isLockEnabledNotifier] (for unit tests).
  @visibleForTesting
  void resetForTesting() {
    _cachedIsAdmin = false;
    isLockEnabledNotifier.value = true;
    isUnlockedNotifier.value = false;
  }
}
