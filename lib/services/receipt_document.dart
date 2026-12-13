import 'package:intl/intl.dart';

import '../models/customer.dart';
import '../models/sale.dart';
import '../providers/receipt_provider.dart';
import '../utils/money_format.dart';

/// One line of a receipt. The receipt preview, the thermal printer and the
/// shared text all render the same [ReceiptDocument], so the three never
/// drift apart. Nothing here carries cost or profit: a receipt is what the
/// customer sees.
sealed class ReceiptLine {
  const ReceiptLine();
}

/// The shop name at the top.
class ReceiptTitle extends ReceiptLine {
  const ReceiptTitle(this.text);
  final String text;
}

/// A centred line: address, phone, section heading, reprint label, footer.
class ReceiptCentered extends ReceiptLine {
  const ReceiptCentered(this.text, {this.bold = false});
  final String text;
  final bool bold;
}

/// Plain left-aligned text (seller, customer, contact details).
class ReceiptText extends ReceiptLine {
  const ReceiptText(this.text, {this.indent = 0, this.muted = false});
  final String text;

  /// Indent level (contact details sit under the customer's name).
  final int indent;
  final bool muted;
}

/// Date and receipt reference on one row.
class ReceiptMeta extends ReceiptLine {
  const ReceiptMeta(this.date, this.reference);
  final String date;
  final String reference;
}

enum ReceiptEmphasis {
  normal,
  bold,

  /// The grand total (large).
  total,

  /// Money still owed.
  alert,
}

/// "Label ........ value".
class ReceiptPair extends ReceiptLine {
  const ReceiptPair(
    this.label,
    this.value, {
    this.emphasis = ReceiptEmphasis.normal,
  });
  final String label;
  final String value;
  final ReceiptEmphasis emphasis;
}

/// One sold line, numbered.
class ReceiptItemLine extends ReceiptLine {
  const ReceiptItemLine({
    required this.index,
    required this.name,
    required this.amount,
    this.detail,
  });

  /// Position in [Sale.items] (the preview edits that line on tap).
  final int index;

  /// "1. Rice (5 kg bag)".
  final String name;

  /// "2 x $3.00", or null when the line fits on one row (quantity 1, no
  /// discount).
  final String? detail;

  /// Line subtotal.
  final String amount;

  bool get singleLine => detail == null;
}

/// A section break (dashed rule).
class ReceiptDivider extends ReceiptLine {
  const ReceiptDivider();
}

/// The receipt for one sale as typed lines: [header] (shop, meta, parties),
/// [items], then [footer] (totals, payment, rewards, footer message).
class ReceiptDocument {
  const ReceiptDocument({
    required this.header,
    required this.items,
    required this.footer,
  });

  final List<ReceiptLine> header;
  final List<ReceiptItemLine> items;
  final List<ReceiptLine> footer;

  /// Every line in print order, with the section breaks around the items.
  List<ReceiptLine> get lines => [
        ...header,
        const ReceiptDivider(),
        ...items,
        const ReceiptDivider(),
        ...footer,
      ];

  static final DateFormat _date = DateFormat('d MMM y HH:mm');

  /// Builds the receipt for [sale].
  ///
  /// [customer] is the saved customer the sale points at, when this phone
  /// has it: its name, phone and email are printed. Otherwise the name
  /// saved on the sale is used, and for very old sales whose customer id
  /// was typed text, that text. [fallbackShopName] replaces a blank header
  /// name (see [ReceiptSettings.headerName]). [money] formats amounts
  /// (printers pass [MoneyFormat.printable]). [printNumber] above 1 adds a
  /// reprint label.
  static ReceiptDocument build(
    Sale sale,
    ReceiptSettings settings, {
    Customer? customer,
    bool bonusRuleEnabled = false,
    MoneyFormat? money,
    String? fallbackShopName,
    int printNumber = 1,
  }) {
    final fmt = money ?? MoneyFormat.current;
    String m(num v) => fmt.format(v);

    // ===== HEADER =====
    final header = <ReceiptLine>[];
    final name = settings.headerName(fallbackShopName);
    if (name.isNotEmpty) header.add(ReceiptTitle(name.toUpperCase()));
    final address = [
      if (settings.addressLine1.trim().isNotEmpty) settings.addressLine1.trim(),
      if (settings.addressLine2.trim().isNotEmpty) settings.addressLine2.trim(),
    ];
    if (address.isNotEmpty) header.add(ReceiptCentered(address.join(' · ')));
    if (settings.phone.trim().isNotEmpty) {
      header.add(ReceiptCentered(settings.phone.trim()));
    }
    if (header.isNotEmpty) header.add(const ReceiptDivider());
    header.add(
        ReceiptMeta(_date.format(sale.createdAt), '#${shortRef(sale.id)}'));
    if (printNumber > 1) {
      header.add(ReceiptCentered('REPRINT #$printNumber', bold: true));
    }

    final seller = sale.employeeId.trim();
    final hasSeller = seller.isNotEmpty && seller != 'default-employee';
    final snapshot = (sale.customerNameSnapshot ?? '').trim();
    final customerName = customer?.name ??
        (snapshot.isNotEmpty ? snapshot : sale.customerId);
    if (hasSeller || customerName != null) {
      header.add(const ReceiptDivider());
      if (hasSeller) header.add(ReceiptText('Seller: $seller'));
      if (customerName != null) {
        header.add(ReceiptText('Customer: $customerName'));
        final phone = customer?.phone?.trim() ?? '';
        final email = customer?.email?.trim() ?? '';
        if (phone.isNotEmpty) {
          header.add(ReceiptText(phone, indent: 1, muted: true));
        }
        if (email.isNotEmpty) {
          header.add(ReceiptText(email, indent: 1, muted: true));
        }
      }
    }

    // ===== ITEMS =====
    final items = <ReceiptItemLine>[];
    for (var i = 0; i < sale.items.length; i++) {
      final item = sale.items[i];
      final oneRow = item.quantity == 1 && (item.discount ?? 0) == 0;
      items.add(ReceiptItemLine(
        index: i,
        name: '${i + 1}. ${item.productName}',
        detail: oneRow ? null : '${item.quantity} x ${m(item.price)}',
        amount: m(item.subtotal),
      ));
    }

    // ===== TOTALS & PAYMENT =====
    final footer = <ReceiptLine>[];
    if (sale.creditApplied > 0) {
      footer
        ..add(ReceiptPair('Subtotal', m(sale.total + sale.creditApplied)))
        ..add(ReceiptPair('Credit applied', '-${m(sale.creditApplied)}'));
    }
    footer.add(ReceiptPair('TOTAL', m(sale.total),
        emphasis: ReceiptEmphasis.total));

    final cashLine =
        sale.paymentMethod == kPaymentCash && sale.cashReceived != null;
    if (cashLine) {
      footer.add(ReceiptPair('Cash Received', m(sale.cashReceived!)));
      if ((sale.change ?? 0) > 0) {
        footer.add(ReceiptPair('Change Due', m(sale.change!),
            emphasis: ReceiptEmphasis.bold));
      }
    } else {
      footer.add(ReceiptPair(sale.paymentMethod, m(sale.amountPaid)));
    }
    if (!sale.isPaidInFull) {
      if (!cashLine) footer.add(ReceiptPair('Paid', m(sale.amountPaid)));
      footer.add(ReceiptPair('Amount Due', m(sale.amountDue),
          emphasis: ReceiptEmphasis.alert));
    }

    // ===== REWARDS =====
    if (bonusRuleEnabled &&
        sale.customerId != null &&
        (sale.bonusEarned > 0 ||
            sale.customerCreditBalanceAfter > 0 ||
            sale.customerTotalSpentAfter > 0)) {
      footer
        ..add(const ReceiptDivider())
        ..add(const ReceiptCentered('REWARDS', bold: true));
      if (sale.bonusEarned > 0) {
        footer.add(ReceiptPair('Bonus earned', '+${m(sale.bonusEarned)}',
            emphasis: ReceiptEmphasis.bold));
      }
      if (sale.customerCreditBalanceAfter > 0 ||
          sale.bonusEarned > 0 ||
          sale.creditApplied > 0) {
        footer.add(
            ReceiptPair('Credit balance', m(sale.customerCreditBalanceAfter)));
      }
      if (sale.customerTotalSpentAfter > 0) {
        footer.add(
            ReceiptPair('Lifetime spent', m(sale.customerTotalSpentAfter)));
      }
    }

    // ===== FOOTER =====
    final message = settings.footerMessage.trim();
    if (message.isNotEmpty) {
      footer
        ..add(const ReceiptDivider())
        ..add(ReceiptCentered(message, bold: true));
    }

    return ReceiptDocument(header: header, items: items, footer: footer);
  }

  /// First six characters of the sale id, upper-cased ("3F9A1C").
  static String shortRef(String saleId) =>
      (saleId.length <= 6 ? saleId : saleId.substring(0, 6)).toUpperCase();

  /// The receipt as plain text, for sharing (WhatsApp, SMS, email).
  String toPlainText() {
    final out = <String>[];
    for (final line in lines) {
      switch (line) {
        case ReceiptTitle(:final text):
          out.add(text);
        case ReceiptCentered(:final text):
          out.add(text);
        case ReceiptText(:final text, :final indent):
          out.add('${'  ' * indent}$text');
        case ReceiptMeta(:final date, :final reference):
          out.add('$date  $reference');
        case ReceiptPair(:final label, :final value):
          out.add('$label: $value');
        case ReceiptItemLine(:final name, :final detail, :final amount):
          out.add(
              detail == null ? '$name  $amount' : '$name  $detail = $amount');
        case ReceiptDivider():
          if (out.isNotEmpty && out.last.isNotEmpty) out.add('');
      }
    }
    while (out.isNotEmpty && out.last.isEmpty) {
      out.removeLast();
    }
    return out.join('\n');
  }
}
