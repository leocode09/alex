import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';

import '../../../helpers/pin_protection.dart';
import '../../../services/pin_layout.dart';
import '../../../services/pin_service.dart';
import '../../../services/shop_device_registry.dart';
import '../../design_system/app_theme_extensions.dart';
import '../../design_system/app_tokens.dart';
import '../../design_system/widgets/app_page_scaffold.dart';
import '../../design_system/widgets/app_panel.dart';
import 'widgets/pin_preferences_editor.dart';

/// Where the PIN is required, and which parts of the app are shown.
///
/// A shop owner chooses whose settings to edit: all staff phones (the
/// default), this phone, or one phone of the shop, which then keeps its
/// own settings. The owner's phone never follows the staff settings.
/// Without a cloud shop the page edits this phone only. The current PIN
/// is always asked first.
class PinPreferencesPage extends StatefulWidget {
  const PinPreferencesPage({super.key});

  @override
  State<PinPreferencesPage> createState() => _PinPreferencesPageState();
}

/// The "All staff phones" choice (every other choice is an install id).
const String _staffTarget = '@staff';

class _PinPreferencesPageState extends State<PinPreferencesPage> {
  final PinService _pinService = PinService();
  bool _ready = false;
  bool _saving = false;

  // Shop mode (owner of a cloud shop).
  String? _shopId;
  String _thisId = '';
  PinLayout _layout = const PinLayout();
  PinLayout _savedLayout = const PinLayout();
  String _target = _staffTarget;
  List<ShopDevice>? _devices;
  bool _devicesFailed = false;

  // This phone only (no cloud shop).
  Map<String, bool> _local = const {};
  Map<String, bool> _savedLocal = const {};

  bool get _shopMode => _shopId != null;

  bool get _dirty =>
      _ready &&
      (_shopMode ? _layout != _savedLayout : !mapEquals(_local, _savedLocal));

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _open());
  }

  Future<void> _open() async {
    if (!await _pinService.canManagePinSettings()) {
      if (mounted) context.go('/settings');
      return;
    }
    if (!mounted) return;
    if (await _pinService.isPinSet()) {
      if (!mounted) return;
      final ok = await PinProtection.requirePin(
        context,
        title: 'PIN Preferences',
        subtitle: 'Enter your PIN to change PIN settings',
      );
      if (!mounted) return;
      if (!ok) {
        _leave();
        return;
      }
    }
    final shopId = _pinService.layoutShopId;
    if (shopId != null) {
      final thisId = await _pinService.thisDeviceId();
      if (!mounted) return;
      setState(() {
        _shopId = shopId;
        _thisId = thisId;
        _layout = _pinService.layout;
        _savedLayout = _layout;
        _ready = true;
      });
      await _loadDevices();
      return;
    }
    final prefs = await _pinService.getPinPreferences();
    if (!mounted) return;
    setState(() {
      _local = prefs;
      _savedLocal = prefs;
      _ready = true;
    });
  }

  Future<void> _loadDevices() async {
    final shopId = _shopId;
    if (shopId == null) return;
    setState(() {
      _devices = null;
      _devicesFailed = false;
    });
    try {
      final devices = await ShopDeviceRegistry.load(shopId);
      if (!mounted) return;
      setState(() => _devices = devices);
    } catch (e) {
      if (kDebugMode) debugPrint('PinPreferencesPage devices: $e');
      if (!mounted) return;
      setState(() {
        _devices = const [];
        _devicesFailed = true;
      });
    }
  }

  void _leave() {
    if (context.canPop()) {
      context.pop();
    } else {
      context.go('/settings');
    }
  }

  Future<void> _save() async {
    if (!_dirty || _saving) return;
    setState(() => _saving = true);
    final ok = _shopMode
        ? await _pinService.updatePinLayout(_layout)
        : await _pinService.updatePinPreferences(_local);
    if (!mounted) return;
    setState(() {
      _saving = false;
      if (ok) {
        _savedLayout = _layout;
        _savedLocal = _local;
      }
    });
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(ok
          ? 'PIN preferences saved.'
          : 'Only the shop owner can change PIN settings.'),
    ));
  }

  Future<bool> _confirmDiscard() async {
    final discard = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Leave without saving?'),
        content: const Text('Your changes to the PIN preferences are lost.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Keep editing'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Leave'),
          ),
        ],
      ),
    );
    return discard ?? false;
  }

  // ---------------------------------------------------------------------
  // Choices
  // ---------------------------------------------------------------------

  ShopDevice? _device(String id) {
    for (final d in _devices ?? const <ShopDevice>[]) {
      if (d.id == id) return d;
    }
    return null;
  }

  /// Owner phones without their own settings get full access, not the
  /// staff settings.
  bool _isOwnerPhone(String id) =>
      id == _thisId || (_device(id)?.owner ?? false);

  String _nameOf(String id) {
    if (id == _staffTarget) return 'All staff phones';
    if (id == _thisId) return 'This phone';
    return _device(id)?.title ?? _layout.devices[id]?.name ?? 'Unnamed device';
  }

  /// Other phones to choose from: those listed in the shop (current
  /// members) and any that still have their own settings.
  List<String> get _otherPhones {
    final ids = <String>[
      for (final d in _devices ?? const <ShopDevice>[])
        if (d.id != _thisId && (d.member || _layout.hasOwn(d.id))) d.id,
    ];
    for (final id in _layout.devices.keys) {
      if (id != _thisId && !ids.contains(id)) ids.add(id);
    }
    return ids;
  }

  String _statusOf(String id) {
    if (_layout.hasOwn(id)) return 'Own settings';
    return _isOwnerPhone(id) ? 'Full access' : 'Follows the staff settings';
  }

  String _describe(String id) {
    if (id == _staffTarget) {
      final following = _otherPhones
          .where((p) => !_layout.hasOwn(p) && !_isOwnerPhone(p))
          .length;
      return following == 0
          ? 'Staff phones without their own settings'
          : 'Staff phones without their own settings ($following here)';
    }
    if (id == _thisId) {
      return 'Your phone. The staff settings never change it.';
    }
    final d = _device(id);
    return [
      if (d != null) d.owner ? 'Owner' : 'Staff',
      if (d?.model != null) d!.model!,
      if (d?.lastSeenAt != null) _seen(d!.lastSeenAt!),
      if (d != null && !d.member) 'No longer in the team',
      if (d == null) 'Not listed in the shop',
    ].join(' · ');
  }

  static String _seen(DateTime at) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final day = DateTime(at.year, at.month, at.day);
    final days = today.difference(day).inDays;
    if (days <= 0) return 'Seen today';
    if (days == 1) return 'Seen yesterday';
    return 'Seen $days days ago';
  }

  IconData _iconOf(String id) {
    if (id == _staffTarget) return Icons.groups_outlined;
    if (id == _thisId) return Icons.smartphone;
    final model = _device(id)?.model?.toLowerCase() ?? '';
    final computer = model.contains('windows') ||
        model.contains('mac') ||
        model.contains('linux');
    return computer ? Icons.computer_outlined : Icons.phone_android_outlined;
  }

  Map<String, bool> _valuesOf(String id) {
    if (id == _staffTarget) return completePinPreferences(_layout.staffDefault);
    return _layout.effectiveFor(id, owner: _isOwnerPhone(id));
  }

  void _edit(Map<String, bool> next) {
    setState(() {
      if (_target == _staffTarget) {
        _layout = _layout.withStaffDefault(next);
      } else {
        _layout = _layout.withDevice(
          _target,
          DevicePinSettings(name: _labelOf(_target), preferences: next),
        );
      }
    });
  }

  String? _labelOf(String id) {
    final listed = _device(id)?.label;
    if (listed != null && listed.isNotEmpty) return listed;
    return _layout.devices[id]?.name;
  }

  void _setOwn(bool own) {
    final id = _target;
    setState(() {
      _layout = _layout.withDevice(
        id,
        own
            ? DevicePinSettings(
                name: _labelOf(id),
                preferences: _layout.defaultFor(owner: _isOwnerPhone(id)),
              )
            : null,
      );
    });
  }

  Future<void> _pickTarget() async {
    final picked = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) => _TargetSheet(
        selected: _target,
        choices: [_staffTarget, _thisId],
        others: _otherPhones,
        loading: _devices == null,
        failed: _devicesFailed,
        onRetry: () {
          Navigator.pop(ctx);
          _loadDevices();
        },
        nameOf: _nameOf,
        describe: _sheetLine,
        iconOf: _iconOf,
      ),
    );
    if (picked != null && mounted) setState(() => _target = picked);
  }

  /// A choice's subtitle in the picker.
  String _sheetLine(String id) {
    if (id == _staffTarget) return _describe(id);
    if (id == _thisId) return 'Your phone \u00B7 ${_statusOf(id)}';
    return '${_describe(id)}\n${_statusOf(id)}';
  }

  // ---------------------------------------------------------------------
  // Build
  // ---------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final dirty = _dirty;
    return PopScope(
      canPop: !dirty,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        if (await _confirmDiscard() && mounted) {
          setState(() {
            _layout = _savedLayout;
            _local = _savedLocal;
          });
          // Leave once the page no longer blocks the pop.
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _leave();
          });
        }
      },
      child: AppPageScaffold(
        title: 'PIN Preferences',
        padding: EdgeInsets.zero,
        bottomNavigationBar: !_ready
            ? null
            : SafeArea(
                child: Padding(
                  padding: const EdgeInsets.all(AppTokens.space3),
                  child: FilledButton(
                    onPressed: dirty && !_saving ? _save : null,
                    child: Text(_saving ? 'Saving…' : 'Save'),
                  ),
                ),
              ),
        child: !_ready
            ? const Center(child: CircularProgressIndicator())
            : _shopMode
                ? _buildShop(context)
                : _buildLocal(context),
      ),
    );
  }

  Widget _buildLocal(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.all(AppTokens.space3),
      children: [
        _intro(
            context,
            'Choose where this phone asks for the PIN and what '
            'it shows.'),
        PinPreferencesEditor(
          values: _local,
          onChanged: (next) => setState(() => _local = next),
        ),
      ],
    );
  }

  Widget _buildShop(BuildContext context) {
    final theme = Theme.of(context);
    final extras = context.appExtras;
    final target = _target;
    final isDevice = target != _staffTarget;
    final own = isDevice && _layout.hasOwn(target);
    final ownerPhone = isDevice && _isOwnerPhone(target);
    return ListView(
      padding: const EdgeInsets.all(AppTokens.space3),
      children: [
        _intro(
          context,
          'Choose a phone, then where it asks for the PIN and what it '
          'shows. A phone with its own settings ignores the staff settings. '
          'Your own phone never follows them.',
        ),
        const SizedBox(height: AppTokens.space3),
        Padding(
          padding: const EdgeInsets.only(
            left: AppTokens.space1,
            bottom: AppTokens.space1,
          ),
          child: Text(
            'Settings for',
            style: theme.textTheme.labelLarge?.copyWith(color: extras.muted),
          ),
        ),
        AppPanel(
          padding: EdgeInsets.zero,
          child: ListTile(
            key: const ValueKey('pin-target'),
            leading: Icon(_iconOf(target), color: theme.colorScheme.primary),
            title: Text(
              _nameOf(target),
              style: const TextStyle(fontWeight: FontWeight.w700),
            ),
            subtitle: Text(
              _describe(target),
              style: TextStyle(color: extras.muted),
            ),
            trailing: const Icon(Icons.unfold_more),
            onTap: _pickTarget,
          ),
        ),
        if (isDevice) ...[
          const SizedBox(height: AppTokens.space2),
          AppPanel(
            padding: EdgeInsets.zero,
            child: SwitchListTile(
              key: const ValueKey('pin-own-settings'),
              title: const Text('Own settings'),
              subtitle: Text(
                own
                    ? 'Only this phone uses the settings below'
                    : ownerPhone
                        ? 'Off: full access. Everything is shown and the PIN '
                            'is asked only to open the app, change the PIN '
                            'and clear data.'
                        : 'Off: follows the staff settings',
                style: TextStyle(color: extras.muted),
              ),
              value: own,
              onChanged: _setOwn,
            ),
          ),
        ],
        PinPreferencesEditor(
          values: _valuesOf(target),
          enabled: !isDevice || own,
          onChanged: _edit,
        ),
      ],
    );
  }

  Widget _intro(BuildContext context, String text) => Text(
        text,
        style: Theme.of(context)
            .textTheme
            .bodyMedium
            ?.copyWith(color: context.appExtras.muted),
      );
}

/// The list of choices: all staff phones, this phone, then the shop's
/// other phones.
class _TargetSheet extends StatelessWidget {
  const _TargetSheet({
    required this.selected,
    required this.choices,
    required this.others,
    required this.loading,
    required this.failed,
    required this.onRetry,
    required this.nameOf,
    required this.describe,
    required this.iconOf,
  });

  final String selected;
  final List<String> choices;
  final List<String> others;
  final bool loading;
  final bool failed;
  final VoidCallback onRetry;
  final String Function(String id) nameOf;
  final String Function(String id) describe;
  final IconData Function(String id) iconOf;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final extras = context.appExtras;

    Widget option(String id) {
      final isSelected = id == selected;
      return ListTile(
        key: ValueKey('pin-target-$id'),
        leading: Icon(iconOf(id),
            color: isSelected ? theme.colorScheme.primary : extras.muted),
        title: Text(
          nameOf(id),
          style: TextStyle(
            fontWeight: isSelected ? FontWeight.w700 : FontWeight.w500,
          ),
        ),
        subtitle: Text(describe(id), style: TextStyle(color: extras.muted)),
        isThreeLine: describe(id).contains('\n'),
        trailing: isSelected
            ? Icon(Icons.check, color: theme.colorScheme.primary)
            : null,
        onTap: () => Navigator.pop(context, id),
      );
    }

    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.8,
        ),
        child: ListView(
          shrinkWrap: true,
          children: [
            for (final id in choices) option(id),
            Divider(height: AppTokens.space3, color: extras.border),
            Padding(
              padding: const EdgeInsets.fromLTRB(
                AppTokens.space3,
                AppTokens.space1,
                AppTokens.space3,
                AppTokens.space1,
              ),
              child: Text(
                'Phones in this shop',
                style:
                    theme.textTheme.labelLarge?.copyWith(color: extras.muted),
              ),
            ),
            if (loading)
              const ListTile(
                leading: SizedBox(
                  width: 24,
                  height: 24,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                title: Text('Loading the shop\'s phones…'),
              ),
            for (final id in others) option(id),
            if (failed)
              ListTile(
                leading: Icon(Icons.cloud_off_outlined, color: extras.muted),
                title: const Text('Could not load the shop\'s phones'),
                subtitle: Text(
                  'Check the connection and try again.',
                  style: TextStyle(color: extras.muted),
                ),
                trailing: TextButton(
                  onPressed: onRetry,
                  child: const Text('Retry'),
                ),
              )
            else if (!loading && others.isEmpty)
              ListTile(
                leading: Icon(Icons.info_outline, color: extras.muted),
                title: const Text('No other phones yet'),
                subtitle: Text(
                  'A phone appears here once it opens ALEX 1.0.32 or newer '
                  'while signed in to this shop.',
                  style: TextStyle(color: extras.muted),
                ),
              ),
            const SizedBox(height: AppTokens.space2),
          ],
        ),
      ),
    );
  }
}
