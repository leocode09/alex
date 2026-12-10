import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';

import '../../../helpers/display_format.dart';
import '../../../helpers/license_gate.dart';
import '../../../models/account_state.dart';
import '../../../models/license_policy.dart';
import '../../../services/admin/admin_auth_service.dart';
import '../../../services/admin/admin_data_service.dart';
import '../../../services/pin_service.dart';
import '../../design_system/app_theme_extensions.dart';
import '../../design_system/app_tokens.dart';
import '../../design_system/widgets/app_badge.dart';
import '../../design_system/widgets/app_panel.dart';
import '../../design_system/widgets/app_section_header.dart';
import 'admin_devices_page.dart';
import 'admin_heuristics.dart';
import 'widgets/admin_status_badge.dart';

/// One shop: business approval, licence (enabled, expiry, feature flags,
/// forced PINs, notice), members, devices and last-7-days usage.
///
/// Everything is read with one-shot `get()`s on open and on pull-to-
/// refresh; after each admin write the shop doc is fetched again.
class AdminShopDetailPage extends StatefulWidget {
  final String shopId;

  const AdminShopDetailPage({super.key, required this.shopId});

  @override
  State<AdminShopDetailPage> createState() => _AdminShopDetailPageState();
}

class _AdminShopDetailPageState extends State<AdminShopDetailPage> {
  final _service = AdminDataService.instance;
  final _noticeController = TextEditingController();

  Map<String, dynamic>? _data;
  bool _loaded = false;
  String? _error;
  List<AdminDoc>? _members;
  List<AdminDoc>? _devices;
  AdminUsageTotals? _usage;
  final Map<String, String> _sectionErrors = {};
  bool _busy = false;
  String _lastNotice = '';

  String get _id => widget.shopId;

  @override
  void initState() {
    super.initState();
    final cached = _service.cachedShop(_id);
    if (cached != null) _setData(cached.data);
    if (AdminAuthService().isSignedIn) {
      _refreshAll();
    }
  }

  @override
  void dispose() {
    _noticeController.dispose();
    super.dispose();
  }

  void _setData(Map<String, dynamic>? data) {
    _data = data;
    final notice = AdminHeuristics.str(data?['notice']) ?? '';
    // Don't clobber an edit in progress.
    if (_noticeController.text.trim() == _lastNotice) {
      _noticeController.text = notice;
    }
    _lastNotice = notice;
  }

  Future<void> _refreshAll() async {
    await Future.wait([
      _loadShop(),
      _loadSection('members', () async {
        _members = await _service.fetchShopMembers(_id);
      }),
      _loadSection('devices', () async {
        _devices = await _service.fetchShopDevices(_id);
      }),
      _loadSection('usage', () async {
        _usage = await _service.fetchShopUsage(_id);
      }),
    ]);
  }

  Future<void> _loadShop() async {
    try {
      final doc = await _service.fetchShop(_id);
      if (!mounted) return;
      setState(() {
        _setData(doc?.data);
        _loaded = true;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loaded = true;
        _error = '$e';
      });
    }
  }

  Future<void> _loadSection(String key, Future<void> Function() load) async {
    try {
      await load();
      _sectionErrors.remove(key);
    } catch (e) {
      _sectionErrors[key] = '$e';
    }
    if (mounted) setState(() {});
  }

  /// Runs one admin write, then re-reads the shop doc.
  Future<void> _write(
    String doneMessage,
    Future<void> Function() action, {
    bool queuesOffline = true,
  }) async {
    if (_busy) return;
    setState(() => _busy = true);
    var message = doneMessage;
    try {
      await action();
    } on TimeoutException {
      message = queuesOffline
          ? 'Saved on this device; the server has not confirmed yet.'
          : 'No connection to the server. Try again.';
    } on FirebaseException catch (e) {
      message = 'Failed: ${e.message ?? e.code}';
    } catch (e) {
      message = 'Failed: $e';
    }
    await _loadShop();
    if (!mounted) return;
    setState(() => _busy = false);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  Future<bool> _confirm(String title, String message, String action) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(action),
          ),
        ],
      ),
    );
    return ok ?? false;
  }

  // ---------- actions ----------

  Future<void> _approve() => _write(
        'Business approved',
        () => _service.approveShop(_id),
      );

  Future<void> _reject() async {
    final controller = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Reject this business?'),
        content: TextField(
          controller: controller,
          maxLines: 2,
          decoration: const InputDecoration(
            labelText: 'Reason shown to the owner (optional)',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Reject'),
          ),
        ],
      ),
    );
    // Not disposed here: the dialog's TextField may still be animating
    // out. The controller is garbage collected with the closure.
    final reason = controller.text;
    if (ok != true) return;
    await _write(
      'Business rejected',
      () => _service.rejectShop(_id, reason: reason),
    );
  }

  Future<void> _setEnabled(bool enabled) async {
    if (!enabled &&
        !await _confirm(
          'Disable this shop?',
          'Every device of this shop is locked until you enable it again.',
          'Disable',
        )) {
      return;
    }
    await _write(
      enabled ? 'Shop enabled' : 'Shop disabled',
      () => _service.updateShop(_id, {'enabled': enabled}),
    );
  }

  Future<void> _extend(int days) => _write(
        'License extended by $days days',
        () => _service.extendShopLicense(_id, days: days),
        queuesOffline: false,
      );

  Future<void> _pickExpiry(DateTime? current) async {
    final now = DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: current ?? now.add(const Duration(days: 30)),
      firstDate: DateTime(now.year - 1),
      lastDate: DateTime(now.year + 10),
    );
    if (picked == null) return;
    await _write(
      'Expiry set to ${AdminHeuristics.fmtDate(picked)}',
      () => _service.setShopLicenseExpiry(_id, picked),
    );
  }

  Future<void> _clearExpiry(DateTime current) async {
    if (current.isAfter(DateTime.now()) &&
        !await _confirm(
          'Remove the expiry?',
          'The shop is licensed until ${AdminHeuristics.fmtDate(current)}. '
              'Removing the expiry grants unlimited access.',
          'Remove',
        )) {
      return;
    }
    await _write(
      'Expiry removed',
      () => _service.setShopLicenseExpiry(_id, null),
    );
  }

  Future<void> _saveNotice() {
    final text = _noticeController.text.trim();
    return _write(
      text.isEmpty ? 'Notice cleared' : 'Notice saved',
      () => _service.updateShop(
        _id,
        {'notice': text.isEmpty ? FieldValue.delete() : text},
      ),
    );
  }

  // ---------- build ----------

  @override
  Widget build(BuildContext context) {
    if (!AdminAuthService().isSignedIn) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) context.go('/admin-login');
      });
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    final data = _data;
    Widget body;
    if (data == null) {
      if (!_loaded) {
        body = const Center(child: CircularProgressIndicator());
      } else {
        body = Center(
          child: Padding(
            padding: const EdgeInsets.all(AppTokens.space4),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(_error == null ? 'Shop not found.' : 'Error: $_error'),
                const SizedBox(height: AppTokens.space2),
                FilledButton.tonal(
                  onPressed: _refreshAll,
                  child: const Text('Retry'),
                ),
              ],
            ),
          ),
        );
      }
    } else {
      body = RefreshIndicator(
        onRefresh: _refreshAll,
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.all(AppTokens.space3),
          children: [
            _header(data),
            if (AdminHeuristics.shopApproval(data) != ShopApproval.approved)
              ..._approvalSection(data),
            const SizedBox(height: AppTokens.space3),
            const AppSectionHeader(title: 'Owner'),
            _ownerPanel(data),
            const SizedBox(height: AppTokens.space3),
            const AppSectionHeader(title: 'License'),
            _licencePanel(data),
            const SizedBox(height: AppTokens.space3),
            const AppSectionHeader(title: 'Features'),
            _featuresPanel(data),
            const SizedBox(height: AppTokens.space3),
            const AppSectionHeader(title: 'Notice on the lock screen'),
            _noticePanel(),
            const SizedBox(height: AppTokens.space3),
            const AppSectionHeader(title: 'Usage, last 7 days'),
            _usagePanel(),
            const SizedBox(height: AppTokens.space3),
            AppSectionHeader(
              title:
                  'Members${_members == null ? '' : ' (${_members!.length})'}',
            ),
            _membersPanel(),
            const SizedBox(height: AppTokens.space3),
            AppSectionHeader(
              title:
                  'Devices${_devices == null ? '' : ' (${_devices!.length})'}',
            ),
            _devicesPanel(),
            const SizedBox(height: AppTokens.space4),
          ],
        ),
      );
    }

    return Scaffold(
      appBar: AppBar(
        title: Text(AdminHeuristics.str(data?['name']) ?? 'Shop'),
        bottom: _busy
            ? const PreferredSize(
                preferredSize: Size.fromHeight(2),
                child: LinearProgressIndicator(minHeight: 2),
              )
            : null,
      ),
      body: AbsorbPointer(absorbing: _busy, child: body),
    );
  }

  Widget _header(Map<String, dynamic> data) {
    final theme = Theme.of(context);
    final extras = context.appExtras;
    final code = AdminHeuristics.str(data['code']);
    return AppPanel(
      emphasized: true,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  AdminHeuristics.str(data['name']) ?? 'Unnamed shop',
                  style: theme.textTheme.titleLarge
                      ?.copyWith(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 4),
                SelectableText(
                  [if (code != null) 'Code $code', 'id $_id'].join('  ·  '),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: extras.muted,
                    fontFamily: AppTokens.fontMono,
                  ),
                ),
              ],
            ),
          ),
          AdminStatusBadge(data: data),
        ],
      ),
    );
  }

  List<Widget> _approvalSection(Map<String, dynamic> data) {
    final rejected =
        AdminHeuristics.shopApproval(data) == ShopApproval.rejected;
    final reason =
        AdminHeuristics.str(data[AccountApproval.fieldRejectionReason]);
    return [
      const SizedBox(height: AppTokens.space3),
      AppPanel(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              rejected
                  ? 'This business was rejected.'
                  : 'This business is waiting for your review.',
              style: Theme.of(context).textTheme.titleSmall,
            ),
            if (rejected && reason != null) ...[
              const SizedBox(height: 4),
              Text('Reason: $reason'),
            ],
            const SizedBox(height: AppTokens.space2),
            Wrap(
              spacing: AppTokens.space2,
              runSpacing: AppTokens.space1,
              children: [
                FilledButton.icon(
                  onPressed: _approve,
                  icon: const Icon(Icons.check),
                  label: const Text('Approve'),
                ),
                if (!rejected)
                  OutlinedButton.icon(
                    onPressed: _reject,
                    icon: const Icon(Icons.close),
                    label: const Text('Reject'),
                  ),
              ],
            ),
          ],
        ),
      ),
    ];
  }

  Widget _ownerPanel(Map<String, dynamic> data) {
    final ownerPhone = AdminHeuristics.str(data['ownerPhone']);
    final businessPhone = AdminHeuristics.str(data['businessPhone']);
    final requested = AdminHeuristics.parseTs(
          data[AccountApproval.fieldRequestedAt],
        ) ??
        AdminHeuristics.parseTs(data['createdAt']);
    final approved =
        AdminHeuristics.parseTs(data[AccountApproval.fieldApprovedAt]);
    return AppPanel(
      child: Column(
        children: [
          _InfoRow('Name', AdminHeuristics.str(data['ownerName']) ?? '—'),
          _InfoRow(
            'Phone',
            ownerPhone == null
                ? '—'
                : DisplayFormat.phone(ownerPhone),
          ),
          if (businessPhone != null && businessPhone != ownerPhone)
            _InfoRow(
              'Business phone',
              DisplayFormat.phone(businessPhone),
            ),
          if (AdminHeuristics.str(data['address']) case final address?)
            _InfoRow('Address', address),
          if (requested != null)
            _InfoRow('Requested', AdminHeuristics.fmtDate(requested)),
          if (approved != null)
            _InfoRow('Approved', AdminHeuristics.fmtDate(approved)),
          _InfoRow('Owner uid', AdminHeuristics.str(data['ownerUid']) ?? '—',
              mono: true),
        ],
      ),
    );
  }

  Widget _licencePanel(Map<String, dynamic> data) {
    final extras = context.appExtras;
    final enabled = data['enabled'] != false;
    final expiry = AdminHeuristics.parseTs(data['licenseExpiresAt']);
    final now = DateTime.now();
    String expiryText;
    if (expiry == null) {
      expiryText = 'No expiry set';
    } else if (expiry.isBefore(now)) {
      expiryText = 'Expired ${AdminHeuristics.fmtDate(expiry)}';
    } else {
      expiryText = 'Expires ${AdminHeuristics.fmtDate(expiry)} '
          '(in ${expiry.difference(now).inDays} d)';
    }
    return AppPanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Shop enabled'),
            subtitle: const Text('When off, every device of this shop is '
                'locked.'),
            value: enabled,
            onChanged: _setEnabled,
          ),
          Divider(height: AppTokens.space3, color: extras.border),
          Text(expiryText, style: Theme.of(context).textTheme.titleSmall),
          const SizedBox(height: 2),
          Text(
            'Extensions add to the current expiry while it is in the future, '
            'otherwise they start today.',
            style: Theme.of(context)
                .textTheme
                .bodySmall
                ?.copyWith(color: extras.muted),
          ),
          const SizedBox(height: AppTokens.space2),
          Wrap(
            spacing: AppTokens.space1,
            runSpacing: AppTokens.space1,
            children: [
              OutlinedButton(
                onPressed: () => _extend(30),
                child: const Text('+30 days'),
              ),
              OutlinedButton(
                onPressed: () => _extend(90),
                child: const Text('+90 days'),
              ),
              OutlinedButton(
                onPressed: () => _extend(365),
                child: const Text('+1 year'),
              ),
              TextButton.icon(
                onPressed: () => _pickExpiry(expiry),
                icon: const Icon(Icons.edit_calendar_outlined),
                label: const Text('Set date'),
              ),
              if (expiry != null)
                TextButton.icon(
                  onPressed: () => _clearExpiry(expiry),
                  icon: const Icon(Icons.clear),
                  label: const Text('Remove'),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _featuresPanel(Map<String, dynamic> data) {
    final policy = LicensePolicy.fromDocs(shop: data);
    final extras = context.appExtras;
    final muted =
        Theme.of(context).textTheme.labelSmall?.copyWith(color: extras.muted);
    return AppPanel(
      child: Column(
        children: [
          Row(
            children: [
              const Expanded(child: SizedBox()),
              SizedBox(
                width: 72,
                child: Text('Force PIN',
                    style: muted, textAlign: TextAlign.center),
              ),
              SizedBox(
                width: 64,
                child:
                    Text('Enabled', style: muted, textAlign: TextAlign.center),
              ),
            ],
          ),
          for (final f in FeatureKey.values)
            Row(
              children: [
                Expanded(child: Text(LicenseGate.featureLabel(f))),
                SizedBox(
                  width: 72,
                  // Only features with PIN-guarded actions can be forced.
                  child: !PinService.forceableFeatures.contains(f)
                      ? null
                      : Checkbox(
                    value: policy.isPinForced(f),
                    onChanged: (v) => _write(
                      v == true
                          ? 'PIN required for ${LicenseGate.featureLabel(f)}'
                          : 'PIN no longer forced',
                      () => _service.updateShop(
                        _id,
                        {'pinForcedFlags.${f.key}': v == true},
                      ),
                    ),
                  ),
                ),
                SizedBox(
                  width: 64,
                  child: Switch(
                    value: policy.shopFlags[f] ?? true,
                    onChanged: (v) => _write(
                      '${LicenseGate.featureLabel(f)} '
                      '${v ? 'enabled' : 'disabled'}',
                      () => _service.updateShop(
                        _id,
                        {'featureFlags.${f.key}': v},
                      ),
                    ),
                  ),
                ),
              ],
            ),
        ],
      ),
    );
  }

  Widget _noticePanel() {
    return AppPanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          TextField(
            controller: _noticeController,
            maxLines: 3,
            maxLength: 500,
            decoration: const InputDecoration(
              hintText: 'Message shown to this shop when it is locked',
            ),
          ),
          FilledButton.tonal(
            onPressed: _saveNotice,
            child: const Text('Save notice'),
          ),
        ],
      ),
    );
  }

  Widget _usagePanel() {
    final error = _sectionErrors['usage'];
    final usage = _usage;
    if (usage == null) {
      return _placeholder(error);
    }
    return AppPanel(
      child: Wrap(
        spacing: AppTokens.space4,
        runSpacing: AppTokens.space2,
        children: [
          _Stat('Sales', '${usage.salesCount}'),
          _Stat(
            'Revenue',
            AdminHeuristics.fmtMoneyFromCents(usage.salesAmountCents),
          ),
          _Stat('Receipts printed', '${usage.receiptsPrinted}'),
          _Stat('Products edited', '${usage.productsEdited}'),
          _Stat('App opens', '${usage.appOpens}'),
        ],
      ),
    );
  }

  Widget _membersPanel() {
    final members = _members;
    if (members == null) return _placeholder(_sectionErrors['members']);
    if (members.isEmpty) return _placeholder(null, empty: 'No members.');
    final sorted = [...members]..sort((a, b) {
        final ar = _memberRank(a.data);
        final br = _memberRank(b.data);
        if (ar != br) return ar.compareTo(br);
        return DisplayFormat.memberName(a.data, uid: a.id)
            .toLowerCase()
            .compareTo(DisplayFormat.memberName(b.data, uid: b.id)
                .toLowerCase());
      });
    final extras = context.appExtras;
    return AppPanel(
      padding: const EdgeInsets.symmetric(vertical: AppTokens.space1),
      child: Column(
        children: [
          for (final m in sorted)
            ListTile(
              dense: true,
              title: Text(DisplayFormat.memberName(m.data, uid: m.id)),
              subtitle: Text(
                [
                  m.data['role'] == AccountApproval.roleOwner
                      ? 'Owner'
                      : 'Staff',
                  if (AdminHeuristics.str(m.data['phone']) case final phone?)
                    DisplayFormat.phone(phone),
                ].join('  ·  '),
                style: TextStyle(color: extras.muted),
              ),
              trailing: _memberBadge(m.data),
            ),
        ],
      ),
    );
  }

  static int _memberRank(Map<String, dynamic> data) {
    if (data['role'] == AccountApproval.roleOwner) return 0;
    switch (data[AccountApproval.fieldStatus]) {
      case AccountApproval.statusPendingOwner:
        return 1;
      case AccountApproval.statusRejected:
        return 3;
      default:
        return 2;
    }
  }

  static Widget _memberBadge(Map<String, dynamic> data) {
    switch (data[AccountApproval.fieldStatus]) {
      case AccountApproval.statusPendingOwner:
        return const AppBadge(
          label: 'Waiting for owner',
          tone: AppBadgeTone.warning,
        );
      case AccountApproval.statusRejected:
        return const AppBadge(label: 'Rejected', tone: AppBadgeTone.danger);
      default:
        return const AppBadge(label: 'Approved', tone: AppBadgeTone.success);
    }
  }

  Widget _devicesPanel() {
    final devices = _devices;
    if (devices == null) return _placeholder(_sectionErrors['devices']);
    if (devices.isEmpty) {
      return _placeholder(null, empty: 'No device has reported this shop.');
    }
    final sorted = [...devices]
      ..sort((a, b) => AdminHeuristics.compareLastSeenDesc(a.data, b.data));
    return Column(
      children: [
        for (final d in sorted)
          Padding(
            padding: const EdgeInsets.only(bottom: AppTokens.space1),
            child: AdminDeviceTile(doc: d, showShop: false),
          ),
      ],
    );
  }

  Widget _placeholder(String? error, {String? empty}) {
    final extras = context.appExtras;
    return AppPanel(
      child: error != null
          ? Text('Could not load: $error',
              style: TextStyle(color: extras.danger))
          : empty != null
              ? Text(empty, style: TextStyle(color: extras.muted))
              : const Center(
                  child: SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                ),
    );
  }
}

class _InfoRow extends StatelessWidget {
  final String label;
  final String value;
  final bool mono;

  const _InfoRow(this.label, this.value, {this.mono = false});

  @override
  Widget build(BuildContext context) {
    final extras = context.appExtras;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 120,
            child: Text(label, style: TextStyle(color: extras.muted)),
          ),
          Expanded(
            child: SelectableText(
              value,
              style:
                  mono ? const TextStyle(fontFamily: AppTokens.fontMono) : null,
            ),
          ),
        ],
      ),
    );
  }
}

class _Stat extends StatelessWidget {
  final String label;
  final String value;

  const _Stat(this.label, this.value);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          label,
          style: theme.textTheme.labelSmall
              ?.copyWith(color: context.appExtras.muted),
        ),
        Text(
          value,
          style: theme.textTheme.titleMedium?.copyWith(
            fontFamily: AppTokens.fontMono,
            fontWeight: FontWeight.w700,
          ),
        ),
      ],
    );
  }
}
