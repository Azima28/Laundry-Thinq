import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../database/models/user_model.dart';
import '../transactions/user_repository.dart';
import 'currency_format.dart';
import 'style_constants.dart';

/// Centralized manager for hiding/locking aggregate revenue and financial totals
/// for non-admin roles (e.g. kasir/operator), requiring an admin password to reveal.
class RevenueLockManager {
  RevenueLockManager._internal();
  static final RevenueLockManager instance = RevenueLockManager._internal();

  final UserRepository _userRepo = UserRepository();

  /// Reactive notifier for lock status. `true` means temporarily unlocked in session.
  final ValueNotifier<bool> isUnlockedNotifier = ValueNotifier<bool>(false);

  bool get isUnlocked => isUnlockedNotifier.value;

  bool _cachedIsAdmin = false;

  /// Check and cache if current session user is an admin
  Future<bool> checkIsAdmin({UserModel? user}) async {
    if (user != null) {
      _cachedIsAdmin = user.role.toLowerCase() == 'admin';
      return _cachedIsAdmin;
    }

    try {
      final prefs = await SharedPreferences.getInstance();
      final userId = prefs.getInt('user_id');
      if (userId != null) {
        final fetchedUser = await _userRepo.getUserById(userId);
        _cachedIsAdmin = fetchedUser?.role.toLowerCase() == 'admin';
        return _cachedIsAdmin;
      }
    } catch (_) {}

    _cachedIsAdmin = false;
    return false;
  }

  /// Sets admin status directly from known user model
  void setAdminStatus(bool isAdmin) {
    _cachedIsAdmin = isAdmin;
  }

  /// Synchronous fast check whether revenue is currently visible.
  /// Admin always sees revenue. Non-admin only sees if unlocked.
  bool isRevenueVisible([UserModel? user]) {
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

  /// Lock revenue visibility again
  void lock() {
    isUnlockedNotifier.value = false;
  }

  /// Reset all session state (e.g. on logout)
  void reset() {
    _cachedIsAdmin = false;
    isUnlockedNotifier.value = false;
  }
}
