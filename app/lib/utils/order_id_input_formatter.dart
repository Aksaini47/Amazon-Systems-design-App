/// Canonical shapes of the Order ID and AWB fields.
///
/// These are NOT keystroke formatters on purpose. Android restarts the keyboard
/// whenever the app changes the text the keyboard just sent (the hyphens, the
/// capitals, the dropped spaces), and a restart switches Gboard's voice typing
/// off - so after 3-4 spoken digits the mic stopped (Sir, 2026-12-12). The
/// fields now keep exactly what the keyboard typed; every reader asks for the
/// canonical form here, and the field text itself is tidied once the person
/// has left the field, saved, or finished the Order ID.
library;

/// Order ID: two shapes, picked by the first character, so they never clash.
///
///  * Amazon `407-1234567-1234567` - digits only, hyphens after the 3rd and
///    10th digit, 17 digits at most.
///  * Website `RF-261104-0004` (RF + YYMMDD + 4-digit serial; Sir, 2026-11-04)
///    - starts with R or F (any case), `RF-` prefix, a hyphen after the 6th
///    digit, 10 digits at most.
abstract final class OrderIdFormat {
  static String canonical(String raw) {
    final upper = raw.trim().toUpperCase();
    return _isWebsite(upper) ? _website(upper) : _amazon(upper);
  }

  /// How many digits [raw] holds, and how many a full id of its kind has.
  static ({int has, int full}) digitCount(String raw) => (
        has: _digitsOf(raw).length,
        full: _isWebsite(raw.trim().toUpperCase()) ? 10 : 17,
      );

  /// More digits than an id has: one was typed or heard twice. [canonical]
  /// drops the last ones, which can leave a wrong id that looks right - so a
  /// field that holds such a text must say so instead of tidying it.
  static bool tooLong(String raw) {
    final d = digitCount(raw);
    return d.has > d.full;
  }

  /// An Order ID as it is STORED (folder, file names, meta.json): a typed or
  /// dictated one with spaces / dots / underscores between its digits
  /// ("17142 0735 806 19420") is put into its real shape
  /// (`171-4207358-0619420`). Anything else - an AWB used as the order name,
  /// an unusual id - is returned as typed (trimmed), so nothing is guessed.
  ///
  /// Without this a spoken id was stored with underscores
  /// (`17142_0735_806_19420-RT`), no system could match the folder to its
  /// order, and the claim was missed (2026-12-21).
  static String clean(String raw) {
    final t = raw.trim();
    final digits = _digitsOf(t);
    if (RegExp(r'^[0-9\s_.,/\-]+$').hasMatch(t) && digits.length == 17) {
      return _amazon(digits);
    }
    final website = RegExp(r'^[Rr][Ff][\s_.\-]*([0-9\s_.\-]+)$').firstMatch(t);
    if (website != null && _digitsOf(website.group(1)!).length == 10) return _website(t.toUpperCase());
    return t;
  }

  static bool _isWebsite(String upper) => upper.startsWith('R') || upper.startsWith('F');

  static String _website(String upper) {
    final digits = _digitsOf(upper);
    final capped = digits.length > 10 ? digits.substring(0, 10) : digits;
    if (capped.isEmpty) return 'RF-';
    if (capped.length <= 6) return 'RF-$capped';
    return 'RF-${capped.substring(0, 6)}-${capped.substring(6)}';
  }

  static String _amazon(String text) {
    final digits = _digitsOf(text);
    final capped = digits.length > 17 ? digits.substring(0, 17) : digits;
    final buf = StringBuffer();
    for (var i = 0; i < capped.length; i++) {
      buf.write(capped[i]);
      if ((i == 2 || i == 9) && i != capped.length - 1) buf.write('-');
    }
    return buf.toString();
  }

  static String _digitsOf(String s) => s.replaceAll(RegExp(r'[^0-9]'), '');
}

/// AWB / tracking: CAPITALS, letters and digits only (spaces, hyphens and
/// anything else dropped), 30 characters at most. Courier AWBs never contain
/// other characters, and typed letters are safe here - unlike OCR, the person
/// typing reads the label themselves. Spoken digits arrive with spaces
/// ("1234 5678 9012") and lower case; this is where they are cleaned.
abstract final class AwbFormat {
  static String canonical(String raw) {
    final clean = raw.toUpperCase().replaceAll(RegExp(r'[^A-Z0-9]'), '');
    return clean.length > 30 ? clean.substring(0, 30) : clean;
  }
}
