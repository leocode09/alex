import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:package_info_plus/package_info_plus.dart';
import '../../../models/account_state.dart';
import '../../../providers/language_provider.dart';
import '../../../providers/pin_unlock_provider.dart';
import '../../../providers/theme_mode_provider.dart';
import '../../../services/update_service.dart';
import '../../../services/local_data_wiper.dart';
import '../../../services/cloud/cloud_sync_service.dart';
import '../../../helpers/pin_protection.dart';
import '../../../providers/account_provider.dart';
import '../../../services/cloud/firestore_paths.dart';
import '../../../services/cloud/user_auth_service.dart';
import 'change_password_dialog.dart';
import '../../../services/pin_service.dart';
import '../../design_system/app_theme_extensions.dart';
import '../../design_system/widgets/app_page_scaffold.dart';
import '../../design_system/widgets/app_panel.dart';

class SettingsPage extends ConsumerWidget {
  const SettingsPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final themeMode = ref.watch(themeModeProvider);
    final language = ref.watch(languageProvider);
    final account = ref.watch(currentAccountStateProvider);
    return FutureBuilder<Map<String, bool>>(
      future: PinService().getPinPreferences(),
      builder: (context, snapshot) {
        final prefs = snapshot.data ?? const <String, bool>{};
        bool isVisible(String key) =>
            prefs[PinService.visiblePreferenceKey(key)] ?? true;

        return AppPageScaffold(
          title: 'Settings',
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              _buildSectionHeader(context, 'General'),
              if (isVisible('viewStores'))
                _buildSettingTile(
                  context,
                  'Store Profile',
                  'Manage store details and branding',
                  Icons.store_outlined,
                  onTap: () async {
                    if (await PinProtection.requirePinIfNeeded(
                      context,
                      isRequired: () =>
                          PinService().isPinRequiredForViewStores(),
                      title: 'Stores Access',
                      subtitle: 'Enter PIN to view stores',
                    )) {
                      if (!context.mounted) {
                        return;
                      }
                      context.push('/stores');
                    }
                  },
                ),
              if (isVisible('hardwareSetup'))
                _buildSettingTile(
                  context,
                  'Hardware Setup',
                  'Printers, scanners, and terminals',
                  Icons.devices_outlined,
                  onTap: () async {
                    if (await PinProtection.requirePinIfNeeded(
                      context,
                      isRequired: () =>
                          PinService().isPinRequiredForHardwareSetup(),
                      title: 'Hardware Setup',
                      subtitle: 'Enter PIN to configure hardware',
                    )) {
                      if (!context.mounted) {
                        return;
                      }
                      context.push('/hardware');
                    }
                  },
                ),
              if (isVisible('dataSync'))
                _buildSettingTile(
                  context,
                  'LAN Manager',
                  'Share data with nearby devices on the same Wi-Fi',
                  Icons.wifi_tethering,
                  onTap: () async {
                    if (await PinProtection.requirePinIfNeeded(
                      context,
                      isRequired: () => PinService().isPinRequiredForDataSync(),
                      title: 'LAN Manager',
                      subtitle: 'Enter PIN to manage LAN',
                    )) {
                      if (!context.mounted) {
                        return;
                      }
                      context.push('/lan');
                    }
                  },
                ),
              if (isVisible('dataSync'))
                _buildSettingTile(
                  context,
                  'Cloud Sync',
                  'Firestore backup and live two-way sync',
                  Icons.cloud_sync_outlined,
                  onTap: () async {
                    if (await PinProtection.requirePinIfNeeded(
                      context,
                      isRequired: () => PinService().isPinRequiredForDataSync(),
                      title: 'Cloud Sync',
                      subtitle: 'Enter PIN to manage cloud sync',
                    )) {
                      if (!context.mounted) {
                        return;
                      }
                      context.push('/cloud-sync');
                    }
                  },
                ),
              if (isVisible('managePromotions'))
                _buildSettingTile(
                  context,
                  'Promotions',
                  'Discounts and loyalty programs',
                  Icons.local_offer_outlined,
                  onTap: () async {
                    if (await PinProtection.requirePinIfNeeded(
                      context,
                      isRequired: () =>
                          PinService().isPinRequiredForManagePromotions(),
                      title: 'Promotions',
                      subtitle: 'Enter PIN to manage promotions',
                    )) {
                      if (!context.mounted) {
                        return;
                      }
                      context.push('/promotions');
                    }
                  },
                ),
              if (!account.isStaff)
                _buildSettingTile(
                  context,
                  'Customer Rewards',
                  'Configure the bonus rule for repeat customers',
                  Icons.card_giftcard_outlined,
                  onTap: () async {
                    if (await PinProtection.requirePinIfNeeded(
                      context,
                      isRequired: () =>
                          PinService().isPinRequiredForReceiptSettings(),
                      title: 'Customer Rewards',
                      subtitle: 'Enter PIN to update rewards settings',
                    )) {
                      if (!context.mounted) {
                        return;
                      }
                      context.push('/settings/bonus-rule');
                    }
                  },
                ),
              if (account.isStaff)
                AppPanel(
                  margin: const EdgeInsets.only(bottom: 8),
                  child: ListTile(
                    leading: Icon(
                      Icons.card_giftcard_outlined,
                      color: Theme.of(context).colorScheme.primary,
                      size: 22,
                    ),
                    title: Text(
                      'Customer Rewards',
                      style: Theme.of(context).textTheme.titleSmall?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                    ),
                    subtitle: Text(
                      'Bonus rules are managed by your shop owner',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                            color: context.appExtras.muted,
                            fontSize: 12,
                          ),
                    ),
                  ),
                ),
              _buildSettingTile(
                context,
                'Customer Management',
                'Track amount due, store credit, and bonuses',
                Icons.dashboard_outlined,
                onTap: () async {
                  if (await PinProtection.requirePinIfNeeded(
                    context,
                    isRequired: () =>
                        PinService().isPinRequiredForViewCustomers(),
                    title: 'Customer Management',
                    subtitle: 'Enter PIN to view customer management',
                  )) {
                    if (!context.mounted) {
                      return;
                    }
                    context.push('/customers/manage');
                  }
                },
              ),
              const SizedBox(height: 24),
              _buildSectionHeader(context, 'Account & Security'),
              if (account.isAwaitingOwnerApproval)
                _buildSettingTile(
                  context,
                  'Join request pending',
                  'Waiting for the owner of ${account.shopName ?? 'this business'}'
                      ' to approve you',
                  Icons.hourglass_top,
                  onTap: () => context.go('/pending-approval'),
                ),
              _buildSettingTile(
                context,
                'Team',
                'Approve staff join requests for this business',
                Icons.groups_outlined,
                onTap: () => context.push('/team'),
                badge: (account.isOwner &&
                        account.shopId != null &&
                        account.shopId!.isNotEmpty)
                    ? _PendingStaffBadge(shopId: account.shopId!)
                    : null,
              ),
              if (isVisible('viewEmployees'))
                _buildSettingTile(
                  context,
                  'Employees',
                  'Manage staff and permissions',
                  Icons.people_outline,
                  onTap: () async {
                    if (await PinProtection.requirePinIfNeeded(
                      context,
                      isRequired: () =>
                          PinService().isPinRequiredForViewEmployees(),
                      title: 'Employees',
                      subtitle: 'Enter PIN to view employees',
                    )) {
                      if (!context.mounted) {
                        return;
                      }
                      context.push('/employees');
                    }
                  },
                ),
              if (account.isStaff ||
                  isVisible('settings') ||
                  isVisible('changePin'))
                _buildSettingTile(
                  context,
                  'Security',
                  account.isStaff
                      ? 'Your password. The PIN is set by your shop owner'
                      : 'PIN and passwords',
                  Icons.lock_outline,
                  // Staff used to get an inert panel here: tapping it did
                  // nothing. They now get their own (smaller) options.
                  onTap: () => _showSecurityOptions(context, account),
                ),
              const SizedBox(height: 24),
              _buildSectionHeader(context, 'App Preferences'),
              _buildSettingTile(
                context,
                'Language',
                '${language.flag}  ${language.label}'
                    '${language.comingSoon ? ' · coming soon' : ''}',
                Icons.language,
                onTap: () => _showLanguageOptions(context, ref, language),
              ),
              _buildSettingTile(
                context,
                'Theme',
                _themeModeLabel(themeMode),
                Icons.brightness_6_outlined,
                onTap: () => _showThemeOptions(context, ref, themeMode),
              ),
              if (isVisible('viewNotifications'))
                _buildSettingTile(
                  context,
                  'Notifications',
                  'Manage alerts and sounds',
                  Icons.notifications_outlined,
                  onTap: () async {
                    if (await PinProtection.requirePinIfNeeded(
                      context,
                      isRequired: () =>
                          PinService().isPinRequiredForViewNotifications(),
                      title: 'Notifications',
                      subtitle: 'Enter PIN to view notifications',
                    )) {
                      if (!context.mounted) {
                        return;
                      }
                      context.push('/notifications');
                    }
                  },
                ),
              const SizedBox(height: 24),
              _buildSectionHeader(context, 'Support'),
              _buildSettingTile(
                context,
                'Help Center',
                'FAQ and support contact',
                Icons.help_outline,
                onTap: () => context.push('/help'),
              ),
              _buildSettingTile(
                context,
                'Share App',
                'QR code and link to download on another device',
                Icons.qr_code_2_rounded,
                onTap: () => context.push('/share-app'),
              ),
              _buildSettingTile(
                context,
                'Check for Updates',
                'Download the latest version of ALEX',
                Icons.system_update_alt_rounded,
                onTap: () => _checkForUpdates(context),
                onLongPress: () => _editManifestUrl(context),
              ),
              FutureBuilder<PackageInfo>(
                future: _loadPackageInfo(),
                builder: (context, infoSnapshot) {
                  final version = infoSnapshot.data?.version ?? '1.0.1';
                  final build = infoSnapshot.data?.buildNumber ?? '';
                  final subtitle = build.isEmpty
                      ? 'Version $version'
                      : 'Version $version ($build)';
                  return _buildSettingTile(
                    context,
                    'About',
                    subtitle,
                    Icons.info_outline,
                    onTap: () => context.push('/about'),
                    // Long-press is the hidden entry point to the admin
                    // panel. Only accounts listed in /admins can actually
                    // sign in on the login page that opens.
                    onLongPress: () => context.push('/admin-login'),
                  );
                },
              ),
              const SizedBox(height: 24),
              _buildSectionHeader(context, 'Data Management'),
              if (isVisible('clearAllData'))
                _buildSettingTile(
                  context,
                  'Clear All Data',
                  'Remove all products, sales, and settings',
                  Icons.delete_sweep_outlined,
                  onTap: () => _showClearDataDialog(context),
                ),
              const SizedBox(height: 32),
              OutlinedButton(
                onPressed: () => _logOut(context, ref),
                style: OutlinedButton.styleFrom(
                  foregroundColor: Colors.red,
                  side: const BorderSide(color: Colors.red),
                  padding: const EdgeInsets.symmetric(vertical: 16),
                ),
                child: const Text('Log Out'),
              ),
              const SizedBox(height: 32),
            ],
          ),
        );
      },
    );
  }

  Future<void> _logOut(BuildContext context, WidgetRef ref) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Log out?'),
        content: const Text(
          'This will sign this device out of your account and clear the '
          'PIN session. Log back in any time with your phone number and '
          'password — your shop and data are kept.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Log out'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;

    PinService().clearSessionVerified();
    ref.read(pinUnlockedProvider.notifier).state = false;
    final result = await ref.read(accountServiceProvider).logoutAccount();
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(result.message)),
    );
    context.go('/account-login');
  }

  Widget _buildSectionHeader(BuildContext context, String title) {
    final muted = context.appExtras.muted;
    return Padding(
      padding: const EdgeInsets.only(bottom: 12, left: 4),
      child: Text(
        title.toUpperCase(),
        style: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.bold,
          color: muted,
          letterSpacing: 1.0,
        ),
      ),
    );
  }

  Widget _buildSettingTile(
    BuildContext context,
    String title,
    String subtitle,
    IconData icon, {
    required VoidCallback onTap,
    VoidCallback? onLongPress,
    Widget? badge,
  }) {
    final theme = Theme.of(context);
    final extras = context.appExtras;
    return AppPanel(
      margin: const EdgeInsets.only(bottom: 8),
      // The panel's coloured box sits above the page's Material, so without
      // this layer the tap ripple is hidden and taps feel unresponsive.
      child: Material(
        type: MaterialType.transparency,
        child: ListTile(
          leading: Icon(icon, color: theme.colorScheme.primary, size: 22),
          title: Text(
            title,
            style: theme.textTheme.titleSmall?.copyWith(
              fontWeight: FontWeight.w700,
            ),
          ),
          subtitle: Text(
            subtitle,
            style: theme.textTheme.bodySmall?.copyWith(
              color: extras.muted,
              fontSize: 12,
            ),
          ),
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (badge != null) ...[
                badge,
                const SizedBox(width: 8),
              ],
              Icon(
                Icons.arrow_forward_ios,
                size: 14,
                color: extras.muted,
              ),
            ],
          ),
          onTap: onTap,
          onLongPress: onLongPress,
          contentPadding:
              const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
        ),
      ),
    );
  }

  String _themeModeLabel(ThemeMode mode) {
    switch (mode) {
      case ThemeMode.dark:
        return 'Dark Mode';
      case ThemeMode.system:
        return 'System Default';
      case ThemeMode.light:
        return 'Light Mode';
    }
  }

  Future<PackageInfo> _loadPackageInfo() async {
    try {
      return await PackageInfo.fromPlatform();
    } catch (_) {
      return PackageInfo(
        appName: 'ALEX',
        packageName: '',
        version: '1.0.1',
        buildNumber: '',
      );
    }
  }

  void _showLanguageOptions(
    BuildContext context,
    WidgetRef ref,
    AppLanguage currentLanguage,
  ) {
    final textTheme = Theme.of(context).textTheme;
    final extras = context.appExtras;
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) {
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                title: Text(
                  'Language',
                  style: textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w800,
                  ),
                ),
                subtitle: Text(
                  'More translations are on the way. Your pick is saved '
                  'and applied automatically when each language ships.',
                  style: textTheme.bodySmall?.copyWith(color: extras.muted),
                ),
              ),
              const Divider(height: 1),
              Flexible(
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    for (final option in AppLanguage.values)
                      _buildLanguageOption(
                        sheetContext: sheetContext,
                        ref: ref,
                        option: option,
                        current: currentLanguage,
                      ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildLanguageOption({
    required BuildContext sheetContext,
    required WidgetRef ref,
    required AppLanguage option,
    required AppLanguage current,
  }) {
    final selected = option == current;
    final primary = Theme.of(sheetContext).colorScheme.primary;
    final extras = sheetContext.appExtras;
    return ListTile(
      leading: Text(
        option.flag,
        style: const TextStyle(fontSize: 20),
      ),
      title: Text(
        option.label,
        style: TextStyle(
          fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
        ),
      ),
      subtitle: option.comingSoon
          ? Text(
              'Translation coming soon',
              style: TextStyle(color: extras.muted, fontSize: 12),
            )
          : null,
      trailing: selected ? Icon(Icons.check, color: primary) : null,
      onTap: () async {
        await ref.read(languageProvider.notifier).setLanguage(option);
        if (!sheetContext.mounted) {
          return;
        }
        Navigator.pop(sheetContext);
        if (option.comingSoon) {
          ScaffoldMessenger.of(sheetContext).showSnackBar(
            SnackBar(
              content: Text(
                '${option.label} is coming soon — the app will keep using '
                'English until then.',
              ),
            ),
          );
        }
      },
    );
  }

  void _showThemeOptions(
    BuildContext context,
    WidgetRef ref,
    ThemeMode currentMode,
  ) {
    final textTheme = Theme.of(context).textTheme;
    showModalBottomSheet<void>(
      context: context,
      builder: (sheetContext) {
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                title: Text(
                  'Choose Theme',
                  style: textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
              _buildThemeModeOption(
                context: sheetContext,
                ref: ref,
                value: ThemeMode.light,
                currentMode: currentMode,
                label: 'Light',
              ),
              _buildThemeModeOption(
                context: sheetContext,
                ref: ref,
                value: ThemeMode.dark,
                currentMode: currentMode,
                label: 'Dark',
              ),
              _buildThemeModeOption(
                context: sheetContext,
                ref: ref,
                value: ThemeMode.system,
                currentMode: currentMode,
                label: 'System default',
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildThemeModeOption({
    required BuildContext context,
    required WidgetRef ref,
    required ThemeMode value,
    required ThemeMode currentMode,
    required String label,
  }) {
    final selected = currentMode == value;
    return ListTile(
      title: Text(label),
      trailing: selected
          ? Icon(Icons.check, color: Theme.of(context).colorScheme.primary)
          : null,
      onTap: () async {
        await ref.read(themeModeProvider.notifier).setThemeMode(value);
        if (context.mounted) {
          Navigator.pop(context);
        }
      },
    );
  }

  void _showClearDataDialog(BuildContext context) {
    PinProtection.requirePinIfNeeded(
      context,
      isRequired: () => PinService().isPinRequiredForClearAllData(),
      title: 'Clear All Data',
      subtitle: 'Enter PIN to clear all data',
    ).then((verified) async {
      if (!verified || !context.mounted) return;
      // Captured from the page: the dialogs below have their own contexts,
      // which are gone by the time the wipe finishes.
      final navigator = Navigator.of(context);
      final messenger = ScaffoldMessenger.of(context);
      final router = GoRouter.of(context);
      final extras = context.appExtras;

      // Upload what is pending first, so the dialog can say exactly what
      // would be lost.
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => const _BusyDialog(message: 'Checking the backup…'),
      );
      WipeReadiness readiness;
      try {
        readiness = await const LocalDataWiper().prepare();
      } catch (e) {
        debugPrint('Clear All Data: backup check failed: $e');
        readiness =
            const WipeReadiness(cloudActive: false, unsyncedChanges: null);
      }
      navigator.pop(); // Close the progress dialog.
      if (!navigator.mounted) return;

      final unsynced = readiness.unsyncedChanges;
      final days = CloudSyncService.firstSyncWindow.inDays;
      final String recovery;
      if (unsynced == null) {
        recovery = 'This phone is not linked to a shop, so nothing is '
            'backed up in the cloud. Data that is not on another phone '
            'cannot be recovered.';
      } else if (unsynced > 0) {
        final many = unsynced != 1;
        recovery = '$unsynced change${many ? 's' : ''} on this phone '
            '(sales, stock, customers or deletions) '
            '${many ? 'have' : 'has'} not reached the cloud yet and will be '
            'lost, unless another phone of the shop already has '
            '${many ? 'them' : 'it'}. '
            '${readiness.cloudActive ? 'Connect to the internet, wait for '
                'the upload to finish, then try again.' : 'Cloud sync is '
                'not running on this phone.'}';
      } else {
        recovery = 'Everything on this phone is backed up in the cloud. '
            '${readiness.cloudActive ? 'After clearing' : 'When cloud sync '
                'runs again'}, products, customers and stock download '
            'again, with sales and stock history from the last $days days '
            'and every unpaid sale. Older paid sales stay in the cloud '
            'backup only.';
      }

      showDialog<void>(
        context: navigator.context,
        builder: (dialogContext) => AlertDialog(
          title: Row(
            children: [
              Icon(Icons.warning_amber_rounded, color: extras.danger),
              const SizedBox(width: 8),
              const Text('Clear All Data?'),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'This removes the shop data stored on this phone:\n\n'
                '- Products, stock history and categories\n'
                '- Sales and receipts\n'
                '- Customers, credit and expenses\n\n'
                'Your login, PIN and settings stay.',
                style: TextStyle(height: 1.5),
              ),
              const SizedBox(height: 12),
              Text(
                recovery,
                style: TextStyle(
                  height: 1.5,
                  color: unsynced == 0 ? null : extras.danger,
                  fontWeight: unsynced == 0 ? null : FontWeight.w600,
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('Cancel'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: extras.danger),
              onPressed: () async {
                Navigator.pop(dialogContext);
                showDialog<void>(
                  context: navigator.context,
                  barrierDismissible: false,
                  builder: (_) =>
                      const _BusyDialog(message: 'Clearing data…'),
                );
                try {
                  await const LocalDataWiper()
                      .wipe(acceptedUnsynced: unsynced);
                  navigator.pop(); // Close the progress dialog.
                  messenger.showSnackBar(
                    const SnackBar(content: Text('Data cleared on this phone')),
                  );
                  router.go('/');
                } on WipeAbortedException catch (e) {
                  navigator.pop(); // Close the progress dialog.
                  messenger.showSnackBar(
                    SnackBar(
                      content: Text(
                        'New changes arrived that are not backed up yet '
                        '(${e.unsyncedChanges}). Nothing was cleared.',
                      ),
                    ),
                  );
                } catch (e) {
                  navigator.pop(); // Close the progress dialog.
                  messenger.showSnackBar(
                    SnackBar(content: Text('Error clearing data: $e')),
                  );
                }
              },
              child: Text(unsynced == 0 ? 'Clear All Data' : 'Clear anyway'),
            ),
          ],
        ),
      );
    });
  }

  void _showSecurityOptions(BuildContext context, AccountState account) {
    final parentContext = context;
    final canChangePassword = UserAuthService().isSignedIn;
    showModalBottomSheet(
      context: parentContext,
      builder: (sheetContext) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (canChangePassword)
                ListTile(
                  leading: const Icon(Icons.password),
                  title: const Text('Change my password'),
                  subtitle: const Text('The password you sign in with'),
                  onTap: () {
                    Navigator.pop(sheetContext);
                    showChangePasswordDialog(parentContext);
                  },
                ),
              if (account.isStaff)
                const ListTile(
                  leading: Icon(Icons.info_outline),
                  title: Text('Shop PIN and team'),
                  subtitle: Text(
                    'Only the shop owner can change the PIN or other '
                    'members\' access.',
                  ),
                )
              else ...[
                ..._ownerPinOptions(parentContext, sheetContext),
              ],
            ],
          ),
        ),
      ),
    );
  }

  List<Widget> _ownerPinOptions(
    BuildContext parentContext,
    BuildContext sheetContext,
  ) {
    return [
      ListTile(
        leading: const Icon(Icons.security),
        title: const Text('PIN Preferences'),
        subtitle: const Text('Choose where PIN is required'),
        onTap: () {
          Navigator.pop(sheetContext);
          parentContext.push('/pin-preferences');
        },
      ),
      ListTile(
        leading: const Icon(Icons.pin),
        title: const Text('Change PIN'),
        subtitle: const Text('Update your 4-digit PIN'),
        onTap: () async {
          Navigator.pop(sheetContext);
          final verified = await PinProtection.requirePinIfNeeded(
            parentContext,
            isRequired: () => PinService().isPinRequiredForChangePin(),
            title: 'Change PIN',
            subtitle: 'Enter current PIN to change PIN',
          );
          if (verified && parentContext.mounted) {
            parentContext.push('/pin-setup?mode=change');
          }
        },
      ),
    ];
  }

  Future<void> _checkForUpdates(BuildContext context) async {
    final messenger = ScaffoldMessenger.of(context);
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const Center(child: CircularProgressIndicator()),
    );
    final result = await UpdateService.instance.checkForUpdate();
    if (!context.mounted) return;
    Navigator.of(context).pop();
    switch (result.status) {
      case UpdateCheckStatus.updateReady:
        messenger.showSnackBar(
          SnackBar(
            content: Text(
              result.version == null
                  ? 'Update ready — tap Install in the banner.'
                  : 'ALEX ${result.version} is ready — tap Install in the banner.',
            ),
          ),
        );
      case UpdateCheckStatus.upToDate:
        messenger.showSnackBar(
          const SnackBar(content: Text("You're on the latest version.")),
        );
      case UpdateCheckStatus.notConfigured:
        messenger.showSnackBar(
          const SnackBar(
            content: Text(
              'No update server configured. Long-press "Check for Updates" to set one.',
            ),
          ),
        );
      case UpdateCheckStatus.unsupported:
        messenger.showSnackBar(
          const SnackBar(
            content: Text('OTA updates are only supported on Android.'),
          ),
        );
      case UpdateCheckStatus.error:
        messenger.showSnackBar(
          SnackBar(
            content: Text(
              'Update check failed: ${result.errorMessage ?? "unknown error"}',
            ),
          ),
        );
    }
  }

  Future<void> _editManifestUrl(BuildContext context) async {
    final current = await UpdateService.instance.getManifestUrl() ?? '';
    if (!context.mounted) return;
    final controller = TextEditingController(text: current);
    final newUrl = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Update Server URL'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'URL of the JSON manifest describing the latest APK build. '
              'Leave the default to use the ALEX update server.',
              style: TextStyle(fontSize: 12),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: controller,
              autofocus: true,
              decoration: const InputDecoration(
                hintText: 'https://example.com/manifest.json',
                border: OutlineInputBorder(),
              ),
              keyboardType: TextInputType.url,
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () =>
                Navigator.of(dialogContext).pop(controller.text.trim()),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    if (newUrl == null || !context.mounted) return;
    await UpdateService.instance.setManifestUrl(newUrl);
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          newUrl.isEmpty ? 'Update server cleared.' : 'Update server saved.',
        ),
      ),
    );
  }
}

/// Small live counter that tells a business owner how many staff join
/// requests are waiting for them, shown on the Settings → Team tile so
/// they don't have to open the page to discover there is work to do.
class _PendingStaffBadge extends StatefulWidget {
  final String shopId;
  const _PendingStaffBadge({required this.shopId});

  @override
  State<_PendingStaffBadge> createState() => _PendingStaffBadgeState();
}

class _PendingStaffBadgeState extends State<_PendingStaffBadge> {
  // Created once per shop (not in build) so Settings rebuilds don't
  // re-subscribe; only pending requests are read.
  late Stream<QuerySnapshot<Map<String, dynamic>>> _pending =
      _query(widget.shopId);

  static Stream<QuerySnapshot<Map<String, dynamic>>> _query(String shopId) =>
      FirebaseFirestore.instance
          .collection(FirestorePaths.shopsCollection)
          .doc(shopId)
          .collection(FirestorePaths.membersSubcollection)
          .where(AccountApproval.fieldStatus,
              isEqualTo: AccountApproval.statusPendingOwner)
          .snapshots();

  @override
  void didUpdateWidget(covariant _PendingStaffBadge oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.shopId != widget.shopId) {
      _pending = _query(widget.shopId);
    }
  }

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
      stream: _pending,
      builder: (context, snap) {
        final pending = snap.data?.docs.length ?? 0;
        if (pending == 0) return const SizedBox.shrink();

        final scheme = Theme.of(context).colorScheme;
        return Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
          decoration: BoxDecoration(
            color: scheme.error,
            borderRadius: BorderRadius.circular(999),
          ),
          child: Text(
            pending > 99 ? '99+' : '$pending',
            style: TextStyle(
              color: scheme.onError,
              fontSize: 12,
              fontWeight: FontWeight.w800,
            ),
          ),
        );
      },
    );
  }
}

/// Non-dismissible progress dialog with a short status line.
class _BusyDialog extends StatelessWidget {
  const _BusyDialog({required this.message});

  final String message;

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      child: AlertDialog(
        content: Row(
          children: [
            const SizedBox(
              width: 24,
              height: 24,
              child: CircularProgressIndicator(strokeWidth: 2.5),
            ),
            const SizedBox(width: 16),
            Expanded(child: Text(message)),
          ],
        ),
      ),
    );
  }
}
