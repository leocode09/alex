import 'dart:math';

import 'package:flutter/material.dart';

import '../app_theme_extensions.dart';
import '../app_tokens.dart';

/// The four PIN dots.
class PinDots extends StatelessWidget {
  const PinDots({super.key, required this.filled, this.error = false});

  final int filled;
  final bool error;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final extras = context.appExtras;
    final on = error ? extras.danger : scheme.primary;
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        for (var i = 0; i < 4; i++)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppTokens.space2),
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 120),
              width: 16,
              height: 16,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: i < filled ? on : Colors.transparent,
                border: Border.all(
                  color: i < filled ? on : extras.borderStrong,
                  width: 1.5,
                ),
              ),
            ),
          ),
      ],
    );
  }
}

/// A shuffled numeric keypad (digits change place after each wrong PIN
/// so fingerprints on the screen do not give the PIN away).
class PinKeypad extends StatelessWidget {
  const PinKeypad({
    super.key,
    required this.digits,
    required this.onDigit,
    required this.onDelete,
    this.enabled = true,
  });

  /// The ten digits in keypad order; see [shuffledDigits].
  final List<String> digits;
  final ValueChanged<String> onDigit;
  final VoidCallback onDelete;
  final bool enabled;

  static List<String> shuffledDigits() =>
      List.generate(10, (i) => '$i')..shuffle(Random());

  @override
  Widget build(BuildContext context) {
    Widget row(List<Widget> keys) => Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: keys,
        );
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var r = 0; r < 3; r++)
          row([for (var c = 0; c < 3; c++) _digit(digits[r * 3 + c])]),
        row([
          const SizedBox(width: _size + 2 * _gap, height: _size + 2 * _gap),
          _digit(digits[9]),
          Padding(
            padding: const EdgeInsets.all(_gap),
            child: SizedBox.square(
              dimension: _size,
              child: IconButton(
                tooltip: 'Delete',
                onPressed: enabled ? onDelete : null,
                icon: const Icon(Icons.backspace_outlined),
              ),
            ),
          ),
        ]),
      ],
    );
  }

  static const double _size = 64;
  static const double _gap = AppTokens.space2;

  Widget _digit(String d) {
    return Padding(
      padding: const EdgeInsets.all(_gap),
      child: SizedBox.square(
        dimension: _size,
        child: FilledButton.tonal(
          onPressed: enabled ? () => onDigit(d) : null,
          style: FilledButton.styleFrom(
            shape: const CircleBorder(),
            padding: EdgeInsets.zero,
            textStyle: const TextStyle(
              fontSize: 24,
              fontWeight: FontWeight.w500,
            ),
          ),
          child: Text(d),
        ),
      ),
    );
  }
}
