import 'package:flutter/material.dart';

import '../../services/receipt_document.dart';
import '../design_system/app_tokens.dart';

/// Monospace text on receipt paper.
const TextStyle receiptMono = TextStyle(
  fontFamily: AppTokens.fontMono,
  fontSize: 12,
  height: 1.35,
  color: AppTokens.ink,
);

/// A [ReceiptDocument] on a 320 px strip of thermal paper, read-only.
class ReceiptPaper extends StatelessWidget {
  const ReceiptPaper({super.key, required this.document});

  final ReceiptDocument document;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 320,
      padding: const EdgeInsets.fromLTRB(20, 22, 20, 22),
      decoration: BoxDecoration(
        // Paper on purpose, in both themes: it previews thermal paper.
        color: AppTokens.paper,
        border: Border.all(
          color: Theme.of(context).colorScheme.outlineVariant,
          width: AppTokens.border,
        ),
      ),
      child: DefaultTextStyle(
        style: receiptMono,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final line in document.lines)
              line is ReceiptItemLine
                  ? ReceiptItemView(line: line)
                  : ReceiptLineView(line: line),
          ],
        ),
      ),
    );
  }
}

/// One sold line: name, then quantity x price and the amount.
class ReceiptItemView extends StatelessWidget {
  const ReceiptItemView({super.key, required this.line});

  final ReceiptItemLine line;

  @override
  Widget build(BuildContext context) {
    final bold = receiptMono.copyWith(fontWeight: FontWeight.w600);
    final amount = Text(line.amount,
        style: receiptMono.copyWith(fontWeight: FontWeight.w700));
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: line.singleLine
          ? Row(
              children: [
                Expanded(child: Text(line.name, style: bold)),
                amount,
              ],
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(line.name, style: bold),
                Padding(
                  padding: const EdgeInsets.only(left: 12, top: 1),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Flexible(
                        child: Text(line.detail!,
                            style: receiptMono.copyWith(
                                color: AppTokens.mutedText)),
                      ),
                      amount,
                    ],
                  ),
                ),
              ],
            ),
    );
  }
}

/// Any receipt line other than a sold item.
class ReceiptLineView extends StatelessWidget {
  const ReceiptLineView({super.key, required this.line});

  final ReceiptLine line;

  @override
  Widget build(BuildContext context) {
    const mono = receiptMono;
    switch (line) {
      case ReceiptTitle(:final text):
        return Text(
          text,
          textAlign: TextAlign.center,
          style: mono.copyWith(
              fontSize: 16, fontWeight: FontWeight.w700, letterSpacing: 1.2),
        );
      case ReceiptCentered(:final text, :final bold):
        return Padding(
          padding: EdgeInsets.only(top: bold ? 2 : 0),
          child: Text(
            text,
            textAlign: TextAlign.center,
            style: bold
                ? mono.copyWith(fontWeight: FontWeight.w700, letterSpacing: 0.6)
                : null,
          ),
        );
      case ReceiptText(:final text, :final indent, :final muted):
        return Padding(
          padding: EdgeInsets.only(left: 12.0 * indent),
          child: Text(
            text,
            style: muted
                ? mono.copyWith(fontSize: 11, color: AppTokens.mutedText)
                : null,
          ),
        );
      case ReceiptMeta(:final date, :final reference):
        return Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Flexible(child: Text(date)),
            Text(reference, style: mono.copyWith(fontWeight: FontWeight.w600)),
          ],
        );
      case ReceiptPair(:final label, :final value, :final emphasis):
        final style = switch (emphasis) {
          ReceiptEmphasis.normal => mono,
          ReceiptEmphasis.bold => mono.copyWith(fontWeight: FontWeight.w700),
          ReceiptEmphasis.total => mono.copyWith(
              fontSize: 18, fontWeight: FontWeight.w700, letterSpacing: 0.8),
          ReceiptEmphasis.alert => mono.copyWith(
              fontSize: 13,
              fontWeight: FontWeight.w700,
              color: AppTokens.danger),
        };
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 1),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Flexible(child: Text(label, style: style)),
              Text(value, style: style),
            ],
          ),
        );
      case ReceiptItemLine():
        return ReceiptItemView(line: line as ReceiptItemLine);
      case ReceiptDivider():
        return const ReceiptDashedRule();
    }
  }
}

/// Thin dashed rule between sections of a receipt, like the dashes a
/// thermal printer draws.
class ReceiptDashedRule extends StatelessWidget {
  const ReceiptDashedRule({super.key});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: LayoutBuilder(
        builder: (context, constraints) {
          const dashWidth = 4.0;
          const dashSpace = 3.0;
          final count =
              (constraints.maxWidth / (dashWidth + dashSpace)).floor();
          return Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: List.generate(
              count,
              (_) => const SizedBox(
                width: dashWidth,
                height: 1,
                child: DecoratedBox(
                  decoration: BoxDecoration(color: AppTokens.mutedText),
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}
