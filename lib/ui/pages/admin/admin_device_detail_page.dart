import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';

import '../../../services/admin/admin_auth_service.dart';
import '../../../services/admin/admin_data_service.dart';
import '../../design_system/app_theme_extensions.dart';
import '../../design_system/app_tokens.dart';
import '../../design_system/widgets/app_panel.dart';
import 'admin_heuristics.dart';
import 'widgets/admin_status_badge.dart';

/// One install: what it last reported (user, shop, model, app version,
/// last seen) and the block switch. One-shot `get()` on open / refresh.
class AdminDeviceDetailPage extends StatefulWidget {
  final String installId;

  const AdminDeviceDetailPage({super.key, required this.installId});

  @override
  State<AdminDeviceDetailPage> createState() => _AdminDeviceDetailPageState();
}

class _AdminDeviceDetailPageState extends State<AdminDeviceDetailPage> {
  final _service = AdminDataService.instance;
  Map<String, dynamic>? _data;
  bool _loaded = false;
  String? _error;
  bool _busy = false;

  String get _id => widget.installId;

  @override
  void initState() {
    super.initState();
    _data = _service.cachedDevice(_id)?.data;
    if (AdminAuthService().isSignedIn) {
      _load();
    }
  }

  Future<void> _load() async {
    try {
      final doc = await _service.fetchDevice(_id);
      if (!mounted) return;
      setState(() {
        _data = doc?.data;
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

  Future<void> _setBlocked(bool blocked) async {
    if (blocked) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Block this device?'),
          content: const Text(
            'The app on this device locks as soon as it is online and stays '
            'locked until you unblock it.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Block'),
            ),
          ],
        ),
      );
      if (ok != true) return;
    }
    setState(() => _busy = true);
    var message = blocked ? 'Device blocked' : 'Device unblocked';
    try {
      await _service.setDeviceBlocked(_id, blocked);
    } on TimeoutException {
      message = 'Saved on this device; the server has not confirmed yet.';
    } on FirebaseException catch (e) {
      message = 'Failed: ${e.message ?? e.code}';
    } catch (e) {
      message = 'Failed: $e';
    }
    await _load();
    if (!mounted) return;
    setState(() => _busy = false);
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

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
      body = !_loaded
          ? const Center(child: CircularProgressIndicator())
          : Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(_error == null ? 'Device not found.' : 'Error: $_error'),
                  const SizedBox(height: AppTokens.space2),
                  FilledButton.tonal(
                    onPressed: _load,
                    child: const Text('Retry'),
                  ),
                ],
              ),
            );
    } else {
      body = RefreshIndicator(
        onRefresh: _load,
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.all(AppTokens.space3),
          children: [
            _header(data),
            const SizedBox(height: AppTokens.space3),
            _details(data),
            const SizedBox(height: AppTokens.space3),
            _blockPanel(data),
          ],
        ),
      );
    }
    return Scaffold(
      appBar: AppBar(
        title: Text(data == null ? 'Device' : AdminHeuristics.deviceName(data)),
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
                  AdminHeuristics.deviceName(data),
                  style: theme.textTheme.titleLarge
                      ?.copyWith(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 4),
                SelectableText(
                  _id,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: context.appExtras.muted,
                    fontFamily: AppTokens.fontMono,
                  ),
                ),
              ],
            ),
          ),
          AdminStatusBadge(data: data, isDevice: true),
        ],
      ),
    );
  }

  Widget _details(Map<String, dynamic> data) {
    final lastSeen = AdminHeuristics.lastSeen(data);
    final firstSeen = AdminHeuristics.parseTs(data['firstSeenAt']);
    final shopId = AdminHeuristics.str(data['shopId']);
    final shopName = AdminHeuristics.str(data['shopName']);
    final uid = AdminHeuristics.str(data['uid']) ??
        AdminHeuristics.str(data['ownerUid']);
    return AppPanel(
      child: Column(
        children: [
          _Row(
            'Last seen',
            lastSeen == null
                ? 'never'
                : '${AdminHeuristics.fmtDateTime(lastSeen)} '
                    '(${AdminHeuristics.relative(lastSeen)})',
          ),
          if (firstSeen != null)
            _Row('First seen', AdminHeuristics.fmtDateTime(firstSeen)),
          _Row('App version', AdminHeuristics.str(data['appVersion']) ?? '—'),
          _Row('Platform', AdminHeuristics.str(data['platform']) ?? '—'),
          _Row('Model', AdminHeuristics.str(data['model']) ?? '—'),
          _Row('User uid', uid ?? '—', mono: true),
          if (shopId == null)
            const _Row('Shop', 'No shop')
          else
            _Row(
              'Shop',
              shopName ?? shopId,
              onTap: () => context.push('/admin/shops/$shopId'),
            ),
        ],
      ),
    );
  }

  Widget _blockPanel(Map<String, dynamic> data) {
    final blocked = data['blocked'] == true;
    final extras = context.appExtras;
    return AppPanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            blocked
                ? 'This device is blocked. The app on it is locked.'
                : 'Blocking locks the app on this device only, whatever its '
                    'shop or account.',
            style: TextStyle(color: blocked ? extras.danger : extras.muted),
          ),
          const SizedBox(height: AppTokens.space2),
          blocked
              ? FilledButton.icon(
                  onPressed: () => _setBlocked(false),
                  icon: const Icon(Icons.lock_open),
                  label: const Text('Unblock device'),
                )
              : OutlinedButton.icon(
                  onPressed: () => _setBlocked(true),
                  icon: Icon(Icons.block, color: extras.danger),
                  label: Text(
                    'Block device',
                    style: TextStyle(color: extras.danger),
                  ),
                ),
        ],
      ),
    );
  }
}

class _Row extends StatelessWidget {
  final String label;
  final String value;
  final bool mono;
  final VoidCallback? onTap;

  const _Row(this.label, this.value, {this.mono = false, this.onTap});

  @override
  Widget build(BuildContext context) {
    final extras = context.appExtras;
    final valueStyle = TextStyle(
      fontFamily: mono ? AppTokens.fontMono : null,
      color: onTap != null ? Theme.of(context).colorScheme.primary : null,
      fontWeight: onTap != null ? FontWeight.w600 : null,
    );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 110,
            child: Text(label, style: TextStyle(color: extras.muted)),
          ),
          Expanded(
            child: onTap != null
                ? InkWell(onTap: onTap, child: Text(value, style: valueStyle))
                : SelectableText(value, style: valueStyle),
          ),
        ],
      ),
    );
  }
}
