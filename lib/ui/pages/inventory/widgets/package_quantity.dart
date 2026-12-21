import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../../models/product.dart';
import '../../../design_system/app_theme_extensions.dart';
import '../../../design_system/app_tokens.dart';

/// Packages of [product] that can be counted whole (each holds units).
List<ProductPackage> countablePackages(Product product) => [
      for (final pkg in product.packages)
        if (pkg.id != productPackageSingleItemId && pkg.unitsPerPackage > 0)
          pkg,
    ];

/// A stock quantity typed as whole packages plus single units.
@immutable
class PackageQuantity {
  const PackageQuantity({
    required this.units,
    this.packages = const {},
    this.singles = 0,
  });

  /// Everything in units (packages counted as their units).
  final int units;

  /// Whole packages typed, by package id (only those above zero).
  final Map<String, int> packages;

  /// Units typed outside packages.
  final int singles;

  /// "3 Crate, 5 singles (77 units)", or "5 units" without packages.
  String describe(Product product) {
    if (packages.isEmpty) return '$units units';
    final parts = [
      for (final pkg in countablePackages(product))
        if ((packages[pkg.id] ?? 0) > 0) '${packages[pkg.id]} ${pkg.name}',
      if (singles > 0) '$singles single${singles == 1 ? '' : 's'}',
    ];
    return '${parts.join(', ')} ($units units)';
  }
}

/// The boxes behind [PackageQuantityFields]: one per package of [product]
/// plus single units. Listen to it for the live total.
class PackageQuantityController extends ChangeNotifier {
  PackageQuantityController(this.product, {String initialSingles = ''})
      : packages = countablePackages(product),
        singles = TextEditingController(text: initialSingles) {
    for (final pkg in packages) {
      _boxes[pkg.id] = TextEditingController()..addListener(notifyListeners);
    }
    singles.addListener(_onSingles);
    _onSingles();
  }

  final Product product;
  final List<ProductPackage> packages;
  final TextEditingController singles;
  final Map<String, TextEditingController> _boxes = {};

  bool get hasPackages => packages.isNotEmpty;

  bool _singlesShown = false;
  bool _singlesAsked = false;

  /// Packages come first: the single units box of a product with
  /// packages shows once it holds units or [showSingles] was called.
  bool get singlesShown => !hasPackages || _singlesShown;

  /// The single units box was opened by hand (it takes the focus).
  bool get singlesAsked => _singlesAsked;

  void showSingles() {
    if (_singlesShown) return;
    _singlesShown = _singlesAsked = true;
    notifyListeners();
  }

  void _onSingles() {
    if (!_singlesShown && _read(singles) > 0) _singlesShown = true;
    notifyListeners();
  }

  TextEditingController boxFor(ProductPackage pkg) => _boxes[pkg.id]!;

  static int _read(TextEditingController c) => int.tryParse(c.text.trim()) ?? 0;

  int get total {
    var total = _read(singles);
    for (final pkg in packages) {
      total += _read(_boxes[pkg.id]!) * pkg.unitsPerPackage;
    }
    return total;
  }

  bool get typedAnything =>
      singles.text.trim().isNotEmpty ||
      _boxes.values.any((c) => c.text.trim().isNotEmpty);

  PackageQuantity get value => PackageQuantity(
        units: total,
        singles: _read(singles),
        packages: {
          for (final pkg in packages)
            if (_read(_boxes[pkg.id]!) > 0) pkg.id: _read(_boxes[pkg.id]!),
        },
      );

  /// Empties every box, then puts [singlesText] in the single units box.
  void reset([String singlesText = '']) {
    for (final c in _boxes.values) {
      c.clear();
    }
    singles.text = singlesText;
    _singlesShown = _singlesAsked = false;
    _onSingles();
  }

  @override
  void dispose() {
    for (final c in _boxes.values) {
      c.dispose();
    }
    singles.dispose();
    super.dispose();
  }
}

/// One number box per package ("Crate (24 each)") and one for single
/// units, with the total in units under them, so nobody multiplies by
/// hand. A product without packages gets the single box only, labelled
/// [unitsLabel]. Keys: `<keyPrefix>-pkg-<packageId>` and
/// `<keyPrefix>-value`.
class PackageQuantityFields extends StatelessWidget {
  const PackageQuantityFields({
    super.key,
    required this.controller,
    required this.unitsLabel,
    required this.totalText,
    this.keyPrefix = 'qty',
    this.autofocus = true,
    this.onSubmitted,
    this.dense = false,
  });

  final PackageQuantityController controller;

  /// Label of the single box when the product has no packages.
  final String unitsLabel;

  /// The line under the boxes for a total in units (packages only).
  final String Function(int total) totalText;
  final String keyPrefix;
  final bool autofocus;
  final VoidCallback? onSubmitted;

  /// Smaller boxes side by side (lists of several products).
  final bool dense;

  Widget _box({
    required Key key,
    required TextEditingController text,
    required String label,
    required bool focus,
  }) {
    return TextField(
      key: key,
      controller: text,
      autofocus: focus,
      keyboardType: TextInputType.number,
      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
      textInputAction: TextInputAction.next,
      onSubmitted: onSubmitted == null ? null : (_) => onSubmitted!(),
      decoration: InputDecoration(labelText: label, isDense: dense),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = controller;
    return ListenableBuilder(
      listenable: c,
      builder: (context, _) {
        final boxes = <Widget>[
          for (final (i, pkg) in c.packages.indexed)
            _box(
              key: ValueKey('$keyPrefix-pkg-${pkg.id}'),
              text: c.boxFor(pkg),
              label: '${pkg.name} (${pkg.unitsPerPackage} each)',
              focus: autofocus && i == 0,
            ),
          if (c.singlesShown)
            _box(
              key: ValueKey('$keyPrefix-value'),
              text: c.singles,
              label: c.hasPackages ? 'Single units' : unitsLabel,
              focus: c.hasPackages ? c.singlesAsked : autofocus,
            )
          else
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                key: ValueKey('$keyPrefix-add-singles'),
                onPressed: c.showSingles,
                icon: const Icon(Icons.add, size: 18),
                label: const Text('Single units'),
              ),
            ),
        ];
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (dense)
              Wrap(
                spacing: AppTokens.space2,
                runSpacing: AppTokens.space2,
                children: [
                  for (final b in boxes) SizedBox(width: 132, child: b),
                ],
              )
            else
              for (final b in boxes)
                Padding(
                  padding: const EdgeInsets.only(bottom: AppTokens.space2),
                  child: b,
                ),
            if (c.hasPackages)
              Padding(
                padding: EdgeInsets.only(top: dense ? AppTokens.space1 : 0),
                child: Text(
                  totalText(c.total),
                  key: ValueKey('$keyPrefix-total'),
                  style: TextStyle(
                    fontWeight: FontWeight.w600,
                    fontSize: dense ? 12 : 14,
                    color: dense ? context.appExtras.muted : null,
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}

/// A dialog asking for a quantity of [product] in packages and units.
/// Resolves to null when cancelled. [allowZero] accepts a total of 0
/// (counts); otherwise at least one unit is required.
Future<PackageQuantity?> showPackageQuantityDialog(
  BuildContext context, {
  required Product product,
  required String title,
  String? message,
  required String unitsLabel,
  required String Function(int total) totalText,
  required String confirmLabel,
  String initialSingles = '',
  bool allowZero = false,
}) {
  return showDialog<PackageQuantity>(
    context: context,
    builder: (_) => _PackageQuantityDialog(
      product: product,
      title: title,
      message: message,
      unitsLabel: unitsLabel,
      totalText: totalText,
      confirmLabel: confirmLabel,
      initialSingles: initialSingles,
      allowZero: allowZero,
    ),
  );
}

class _PackageQuantityDialog extends StatefulWidget {
  const _PackageQuantityDialog({
    required this.product,
    required this.title,
    required this.message,
    required this.unitsLabel,
    required this.totalText,
    required this.confirmLabel,
    required this.initialSingles,
    required this.allowZero,
  });

  final Product product;
  final String title;
  final String? message;
  final String unitsLabel;
  final String Function(int total) totalText;
  final String confirmLabel;
  final String initialSingles;
  final bool allowZero;

  @override
  State<_PackageQuantityDialog> createState() => _PackageQuantityDialogState();
}

class _PackageQuantityDialogState extends State<_PackageQuantityDialog> {
  late final PackageQuantityController _qty = PackageQuantityController(
    widget.product,
    initialSingles: widget.initialSingles,
  );
  String? _error;

  @override
  void dispose() {
    _qty.dispose();
    super.dispose();
  }

  void _save() {
    final total = _qty.total;
    if (!_qty.typedAnything || (!widget.allowZero && total <= 0)) {
      setState(() => _error = _qty.hasPackages
          ? 'Enter the packages or units'
          : 'Enter a quantity');
      return;
    }
    Navigator.of(context).pop(_qty.value);
  }

  @override
  Widget build(BuildContext context) {
    final extras = context.appExtras;
    return AlertDialog(
      title: Text(widget.title),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (widget.message != null) ...[
              Text(
                widget.message!,
                style: TextStyle(color: extras.muted, fontSize: 13),
              ),
              const SizedBox(height: AppTokens.space3),
            ],
            PackageQuantityFields(
              controller: _qty,
              keyPrefix: 'package-qty',
              unitsLabel: widget.unitsLabel,
              totalText: widget.totalText,
              onSubmitted: _save,
            ),
            if (_error != null) ...[
              const SizedBox(height: AppTokens.space2),
              Text(_error!, style: TextStyle(color: extras.danger)),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(onPressed: _save, child: Text(widget.confirmLabel)),
      ],
    );
  }
}
