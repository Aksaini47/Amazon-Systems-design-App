/// Lightweight near-match check for RT Order IDs against known PK Order IDs.
///
/// Return-shipment labels are often faded/misprinted (usually 2-3 digits).
/// PK saves are reliable (rarely wrong) — used here as ground truth. Order
/// IDs are always the same fixed-length 3-7-7 digit shape once regex-valid,
/// and print/OCR misreads are digit *substitutions*, not insertions or
/// deletions — so a plain Hamming distance (position-by-position digit
/// comparison) is both correct for this failure mode and far cheaper than
/// Levenshtein edit-distance DP.
library;

/// Every real Amazon order ID starts with one of these. Kept here rather
/// than in any one screen because both the save popup and the OCR fallback
/// gate on it — OCR in particular used to return any 3-7-7-shaped run it
/// found, so a tracking or reference number on the same label could land in
/// the Order ID field.
const validOrderIdPrefixes = {
  '171', '402', '403', '404', '405', '406', '407', '408', '409',
};

final _amazonShape = RegExp(r'^\d{3}-\d{7}-\d{7}$');
final _websiteShape = RegExp(r'^RF-(\d{2})(\d{2})(\d{2})-\d{4}$');

/// True when [orderId] is exactly 3-7-7 digits AND carries a real Amazon
/// prefix. Shape alone is not enough — that was the old bug.
bool isPlausibleOrderId(String orderId) {
  final t = orderId.trim();
  if (!_amazonShape.hasMatch(t)) return false;
  return validOrderIdPrefixes.contains(t.substring(0, 3));
}

/// The website's own order ID: `RF-YYMMDD-NNNN` (Sir, 2026-11-04, e.g.
/// `RF-261104-0004` = 4 Nov 2026, serial 0004). The date part must be a real
/// calendar date. It starts with letters, so it can never be mistaken for an
/// Amazon 3-7-7 id, a tracking number or a PK/RT near-match candidate.
bool isWebsiteOrderId(String orderId) {
  final m = _websiteShape.firstMatch(orderId.trim());
  if (m == null) return false;
  final year = 2000 + int.parse(m[1]!);
  final month = int.parse(m[2]!);
  final day = int.parse(m[3]!);
  if (month < 1 || month > 12 || day < 1) return false;
  return day <= DateTime(year, month + 1, 0).day;
}

/// Shape of EITHER accepted order id (Amazon 3-7-7 or website RF-YYMMDD-NNNN) -
/// no prefix gate; see [isValidOrderId] for the full rule.
bool isOrderIdShape(String orderId) {
  final t = orderId.trim();
  return _amazonShape.hasMatch(t) || isWebsiteOrderId(t);
}

// The RF id as a barcode/QR can come out in a slightly different dress than the
// printed one: lower case, no hyphens ("RF2611040004"), spaces, or inside a
// longer payload (a QR holding a link or "Order: RF-...").
final _websiteScan = RegExp(r'(?<![A-Z0-9])RF[-_ /.]?(\d{6})[-_ /.]?(\d{4})(?!\d)');

/// The Order ID carried by one scanned barcode/QR value, in canonical form, or
/// null when it carries none (so it may be an AWB).
///
/// An Amazon id must already be an exact 3-7-7 (no guessing). A website id
/// (RF-YYMMDD-NNNN) is also recognised when lower-cased, without hyphens,
/// spaced, or embedded in a longer payload - always rebuilt as `RF-YYMMDD-NNNN`
/// and only if the date is a real calendar date, so the literal `RF` plus the
/// date check keep an unrelated code from passing.
String? scannedOrderId(String raw) {
  final t = raw.trim().toUpperCase();
  if (t.isEmpty) return null;
  if (isOrderIdShape(t)) return t;
  final m = _websiteScan.firstMatch(t);
  if (m == null) return null;
  final id = 'RF-${m[1]}-${m[2]}';
  return isWebsiteOrderId(id) ? id : null;
}

/// Complete Order ID rule: a website id, or an Amazon id with a real prefix.
bool isValidOrderId(String orderId) => isWebsiteOrderId(orderId) || isPlausibleOrderId(orderId);

/// A candidate PK Order ID close to the one just entered/scanned in RT mode.
class OrderIdMatch {
  final String candidate; // full hyphenated PK order id
  final int distance;
  const OrderIdMatch(this.candidate, this.distance);
}

String? _bareDigits(String orderId) {
  final digits = orderId.replaceAll('-', '');
  return digits.length == 17 ? digits : null;
}

/// Number of digit positions that differ. Both strings must be the same
/// length (callers only compare same-length 17-digit Order IDs).
int hammingDistance(String a, String b) {
  var distance = 0;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) distance++;
  }
  return distance;
}

/// Closest PK Order ID within the "misprint band" (1-3 differing digits).
///
/// Returns null when [rtOrderId] exactly matches a known PK id (nothing to
/// flag), or when nothing is within the band (the normal/majority case —
/// most RT orders simply aren't in the PK set, or are genuinely different
/// orders, and must never be interrupted).
OrderIdMatch? findNearMatch(String rtOrderId, Set<String> pkOrderIds) {
  final rtDigits = _bareDigits(rtOrderId);
  if (rtDigits == null) return null;

  OrderIdMatch? best;
  for (final pk in pkOrderIds) {
    final pkDigits = _bareDigits(pk);
    if (pkDigits == null) continue;
    if (pkDigits == rtDigits) return null;
    final distance = hammingDistance(rtDigits, pkDigits);
    if (distance >= 1 && distance <= 3 && (best == null || distance < best.distance)) {
      best = OrderIdMatch(pk, distance);
    }
  }
  return best;
}
