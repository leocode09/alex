import 'dart:async';

import 'package:flutter/material.dart';

/// Search box with a built-in debounce.
///
/// [onChanged] receives the raw text once typing pauses for [debounce]
/// (so lists are not re-filtered on every keystroke), and immediately
/// when the clear button empties the field. Callers keep their simple
/// `onChanged: (q) => setState(...)` and need no timer of their own.
class AppSearchField extends StatefulWidget {
  final TextEditingController? controller;
  final String hintText;
  final ValueChanged<String>? onChanged;

  /// Pause after the last keystroke before [onChanged] fires.
  final Duration debounce;

  static const Duration defaultDebounce = Duration(milliseconds: 250);

  const AppSearchField({
    super.key,
    this.controller,
    this.hintText = 'Search...',
    this.onChanged,
    this.debounce = defaultDebounce,
  });

  @override
  State<AppSearchField> createState() => _AppSearchFieldState();
}

class _AppSearchFieldState extends State<AppSearchField> {
  TextEditingController? _ownController;
  Timer? _timer;

  TextEditingController get _controller =>
      widget.controller ?? (_ownController ??= TextEditingController());

  @override
  void dispose() {
    _timer?.cancel();
    _ownController?.dispose();
    super.dispose();
  }

  void _onChanged(String value) {
    _timer?.cancel();
    if (value.isEmpty || widget.debounce == Duration.zero) {
      widget.onChanged?.call(value);
      return;
    }
    _timer = Timer(widget.debounce, () {
      if (mounted) widget.onChanged?.call(value);
    });
  }

  void _clear() {
    _controller.clear();
    _onChanged('');
  }

  @override
  Widget build(BuildContext context) {
    return TextField(
      controller: _controller,
      onChanged: _onChanged,
      textInputAction: TextInputAction.search,
      decoration: InputDecoration(
        hintText: widget.hintText,
        prefixIcon: const Icon(Icons.search, size: 20),
        suffixIcon: ValueListenableBuilder<TextEditingValue>(
          valueListenable: _controller,
          builder: (context, value, _) => value.text.isEmpty
              ? const SizedBox.shrink()
              : IconButton(
                  tooltip: 'Clear search',
                  icon: const Icon(Icons.close, size: 18),
                  onPressed: _clear,
                ),
        ),
        contentPadding:
            const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      ),
    );
  }
}
