import 'dart:async';

import 'package:flutter/material.dart';

import '../../../services/pin_service.dart';
import '../../design_system/app_theme_extensions.dart';
import '../../design_system/app_tokens.dart';
import '../../design_system/widgets/pin_keypad.dart';

class PinEntryPage extends StatefulWidget {
  final String title;
  final String subtitle;
  final bool canGoBack;
  final Future<void> Function()? onSuccess;
  final bool popOnSuccess;

  const PinEntryPage({
    super.key,
    this.title = 'Enter PIN',
    this.subtitle = 'Enter your 4-digit PIN',
    this.canGoBack = true,
    this.onSuccess,
    this.popOnSuccess = true,
  });

  @override
  State<PinEntryPage> createState() => _PinEntryPageState();
}

class _PinEntryPageState extends State<PinEntryPage> {
  final PinService _pinService = PinService();
  String _pin = '';
  List<String> _digits = PinKeypad.shuffledDigits();
  bool _isError = false;
  bool _checking = false;
  Duration _locked = Duration.zero;
  Timer? _lockTimer;

  @override
  void initState() {
    super.initState();
    _pinService.load().then((_) {
      if (mounted) _updateLock();
    });
  }

  @override
  void dispose() {
    _lockTimer?.cancel();
    super.dispose();
  }

  void _updateLock() {
    final left = _pinService.lockedFor();
    setState(() => _locked = left);
    _lockTimer?.cancel();
    if (left > Duration.zero) {
      _lockTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        if (!mounted) return;
        final now = _pinService.lockedFor();
        setState(() => _locked = now);
        if (now == Duration.zero) _lockTimer?.cancel();
      });
    }
  }

  void _onDigit(String digit) {
    if (_pin.length >= 4 || _checking || _locked > Duration.zero) return;
    setState(() {
      _pin += digit;
      _isError = false;
    });
    if (_pin.length == 4) {
      _verifyPin();
    }
  }

  void _onDelete() {
    if (_pin.isEmpty || _checking) return;
    setState(() {
      _pin = _pin.substring(0, _pin.length - 1);
      _isError = false;
    });
  }

  Future<void> _verifyPin() async {
    setState(() => _checking = true);
    final isValid = await _pinService.verifyPin(_pin);
    if (!mounted) return;
    if (isValid) {
      if (widget.onSuccess != null) {
        await widget.onSuccess!();
      }
      if (!mounted) return;
      setState(() => _checking = false);
      if (widget.popOnSuccess) {
        Navigator.of(context).pop(true);
      }
      return;
    }
    setState(() {
      _checking = false;
      _isError = true;
      _pin = '';
      _digits = PinKeypad.shuffledDigits();
    });
    _updateLock();
  }

  String _formatWait(Duration d) {
    final s = d.inSeconds + (d.inMilliseconds % 1000 > 0 ? 1 : 0);
    if (s < 60) return '$s s';
    final m = s ~/ 60;
    final rest = s % 60;
    return rest == 0 ? '$m min' : '$m min $rest s';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final extras = context.appExtras;
    final locked = _locked > Duration.zero;
    final message = locked
        ? 'Too many wrong PINs. Try again in ${_formatWait(_locked)}.'
        : _isError
            ? 'Incorrect PIN. Try again.'
            : widget.subtitle;
    return PopScope(
      canPop: widget.canGoBack,
      child: Scaffold(
        appBar: widget.canGoBack ? AppBar() : null,
        body: SafeArea(
          child: LayoutBuilder(
            builder: (context, constraints) => SingleChildScrollView(
              child: ConstrainedBox(
                constraints: BoxConstraints(minHeight: constraints.maxHeight),
                child: Padding(
                  padding: const EdgeInsets.all(AppTokens.space4),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(
                        locked ? Icons.lock_clock : Icons.lock_outline,
                        size: 64,
                        color: _isError || locked
                            ? extras.danger
                            : theme.colorScheme.primary,
                      ),
                      const SizedBox(height: AppTokens.space3),
                      Text(
                        widget.title,
                        style: theme.textTheme.headlineSmall?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                        textAlign: TextAlign.center,
                      ),
                      const SizedBox(height: AppTokens.space2),
                      Text(
                        message,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: _isError || locked
                              ? extras.danger
                              : extras.muted,
                        ),
                        textAlign: TextAlign.center,
                      ),
                      const SizedBox(height: AppTokens.space5),
                      PinDots(filled: _pin.length, error: _isError),
                      const SizedBox(height: AppTokens.space5),
                      PinKeypad(
                        digits: _digits,
                        onDigit: _onDigit,
                        onDelete: _onDelete,
                        enabled: !locked && !_checking,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
