/// Search by letters, shared by every search box: "dp" and "dz" both find
/// "DAMP ZM", because its letters hold them in that order.
library;

final RegExp _notLetter = RegExp(r'[^\p{L}\p{N}]', unicode: true);

/// Whether the letters of [query] are all in [text], in that order.
/// Spaces and signs in [query] are skipped.
bool lettersInOrder(String query, String text) {
  final wanted = query.toLowerCase().replaceAll(_notLetter, '');
  if (wanted.isEmpty) return false;
  final inside = text.toLowerCase();
  var from = 0;
  for (final letter in wanted.runes) {
    final at = inside.indexOf(String.fromCharCode(letter), from);
    if (at < 0) return false;
    from = at + 1;
  }
  return true;
}

/// How well a record matches [query], smaller is better: 0 when one of
/// [names] or [codes] contains it, 1 when the letters of a name hold it in
/// order and start with its first letter, 2 when they hold it elsewhere.
/// Null: no match. [codes] (barcodes, phone numbers, ids) are only ever
/// matched as typed: nearly any digits are in a long number somewhere.
int? searchRank(
  String query, {
  required Iterable<String?> names,
  Iterable<String?> codes = const [],
}) {
  final q = query.trim().toLowerCase();
  if (q.isEmpty) return 0;
  for (final text in names.followedBy(codes)) {
    if (text != null && text.toLowerCase().contains(q)) return 0;
  }
  int? rank;
  for (final name in names) {
    if (name == null || !lettersInOrder(q, name)) continue;
    if (name.toLowerCase().startsWith(q.substring(0, 1))) return 1;
    rank = 2;
  }
  return rank;
}

/// The [items] that match as typed, or, when none does, those whose
/// [names] hold the letters of [query] in order. For lists that are summed
/// or sorted by date, where a loose match must not mix with exact ones.
List<T> searchOrLetters<T>(
  Iterable<T> items,
  String query, {
  required bool Function(T item) exact,
  required Iterable<String?> Function(T item) names,
}) {
  if (query.trim().isEmpty) return items.toList();
  final found = items.where(exact).toList();
  if (found.isNotEmpty) return found;
  return [
    for (final item in items)
      if (names(item).any((n) => n != null && lettersInOrder(query, n))) item,
  ];
}
