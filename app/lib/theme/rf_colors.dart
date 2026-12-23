import 'package:flutter/material.dart';

/// RepairFully Camera App — color tokens.
///
/// 2026-10-10 revamp (Sir): the app is forced dark and now follows the Claude
/// desktop app's dark look — warm neutral greys (not the old GitHub-dark
/// blue-black), warm off-white text and a terracotta accent. The camera
/// screens keep pure black behind the live preview; everything else sits on
/// these greys. The customer-facing website uses a separate light palette
/// (`06_pipeline/_governance/DESIGN_SYSTEM.txt`).
class RfColors {
  RfColors._();

  // ─── BRAND / ACCENT TOKENS ────────────────────────────────────────────

  /// Accent terracotta — cursor, focus ring, tab indicator, small icons.
  /// (The launcher icon and native splash keep the older brand orange; those
  /// are native assets and cannot change in an OTA patch.)
  static const action = Color(0xFFD97757);

  /// Fill of the ONE primary button on a screen. Deeper than [action] so white
  /// text on it passes 4.5:1 (4.75).
  static const actionFill = Color(0xFFB85636);

  /// Pressed / deeper terracotta.
  static const actionDeep = Color(0xFFC6613F);

  /// PK mode accent — packing flow. Icons, borders and tints; for TEXT on the
  /// grey surfaces use [pkText].
  static const pkAccent = Color(0xFF4C8BD0);

  /// RT mode accent — return flow. Red-coral: reads as the higher-stakes flow.
  /// For TEXT on the grey surfaces use [rtText].
  static const rtAccent = Color(0xFFD9534A);

  /// The mode colours as text: 4.5:1 or better on every grey, also on their
  /// own tint (see test/widgets/rf_colors_contrast_test.dart).
  static const pkText = Color(0xFF8AB8EB);
  static const rtText = Color(0xFFF39A91);

  // ─── BUTTON FILLS ─────────────────────────────────────────────────────

  /// Black button — a strong action that is not THE primary one.
  static const ink = Color(0xFF141413);

  /// Grey button — Cancel, Back, Skip, Close.
  static const grey = Color(0xFF454540);

  /// Red button — only a confirm that destroys something.
  static const dangerFill = Color(0xFFB63B33);

  // ─── DARK SURFACE TOKENS (warm greys — Claude desktop dark) ───────────

  /// App background.
  static const bg = Color(0xFF262624);

  /// Card / panel surface (one elevation above bg).
  static const card = Color(0xFF30302E);

  /// Elevated surface — dropdowns, menus, sheets, dialogs.
  static const surface = Color(0xFF3A3A37);

  /// Standard border for cards over `bg`.
  static const border = Color(0xFF454540);

  /// Subtle separator — for in-card section dividers.
  static const borderSubtle = Color(0xFF3A3A37);

  // ─── GLASS TOKENS (translucent UI) ────────────────────────────────────

  /// Default translucent panel over the grey background. White-based: a dark
  /// fill is invisible on a dark-grey canvas. Camera chrome that must DARKEN
  /// the video behind it uses an explicit black tint instead.
  static Color glassFill([double opacity = 0.14]) =>
      Colors.white.withValues(alpha: opacity * 0.45);

  /// Elevated glass (app bars, sheets, dialogs).
  static Color glassElevated([double opacity = 0.22]) =>
      surface.withValues(alpha: opacity);

  /// Glass border highlight.
  static Color glassBorder([double opacity = 0.28]) =>
      Colors.white.withValues(alpha: opacity);

  /// The 1 px line around cards, buttons, fields and sheets.
  static const hairline = Color(0x1FFFFFFF);

  /// Smoky disc / pill behind controls that float over the live camera.
  static const smoke = Color(0x8C000000);

  /// Over the whole camera picture while a photo is taken.
  static const dim = Color(0x59000000);

  // ─── TEXT TOKENS ──────────────────────────────────────────────────────

  /// Primary text on dark surfaces — warm off-white.
  static const textPrimary = Color(0xFFFAF9F5);

  /// Secondary text — supporting descriptions, metadata.
  static const textSecondary = Color(0xFFC2C0B6);

  /// Muted text — timestamps, hints, low-priority labels. Still 4.5:1 on
  /// [surface], the lightest grey it is used on.
  static const textMuted = Color(0xFFA9A69C);

  // ─── STATUS TOKENS ────────────────────────────────────────────────────

  /// Success / connected / completed — sage green.
  static const success = Color(0xFF4F9979);

  /// Success light — checkmarks, success accents.
  static const successLight = Color(0xFF7CC4A1);

  /// Success tinted bg for confirmation cards.
  static const successBg = Color(0xFF22362D);

  /// Error / form failure / system error. For TEXT use [errorText].
  static const error = Color(0xFFE5675B);

  /// Error wording on the grey surfaces.
  static const errorText = Color(0xFFF2938A);

  /// Error tinted bg.
  static const errorBg = Color(0xFF402523);

  /// Warning / amber alerts (refund-pending day 3+).
  static const warning = Color(0xFFE0A24E);

  /// Warning tinted bg.
  static const warningBg = Color(0xFF3D3321);

  /// Information links / secondary actions.
  static const info = Color(0xFF6FA3DC);

  /// Amber highlight — drafts, pending states, soft attention accents.
  static const amber = Color(0xFFE6A55C);

  /// Recording indicator — the universal vivid "REC" red. Deliberately NOT
  /// the softer [error] token: while recording, the dot must be unmissable.
  static const recording = Color(0xFFFF3B30);
}

/// Border-radius tokens.
class RfRadius {
  RfRadius._();
  static const card = 12.0;
  static const chip = 8.0;
  /// Hero blocks / large modals.
  static const lg = 16.0;
  /// Bottom sheets and dialogs.
  static const sheet = 20.0;
  /// Fully-rounded pill/capsule — every button, chip and round control.
  static const pill = 999.0;
}

/// Standard touch-target heights. Mahika §IV "Minimum touch target:
/// 48x48dp (Material guideline)".
class RfButtonHeight {
  RfButtonHeight._();
  static const chip = 36.0;
  static const standard = 48.0;
  static const large = 56.0;
}

/// Animation timings. Mahika §V "200-300ms for micro-interactions".
class RfDuration {
  RfDuration._();
  static const press = Duration(milliseconds: 200);
  static const fade = Duration(milliseconds: 150);
  static const controlsFade = Duration(milliseconds: 250);
  static const slide = Duration(milliseconds: 300);
  static const pulse = Duration(milliseconds: 1000);

  /// Standard curves — enter decelerates, exit accelerates, press eases out.
  static const enter = Curves.easeOutCubic;
  static const exit = Curves.easeInCubic;
  static const pressCurve = Curves.easeOut;
}

/// Spacing scale — 4pt grid. Use these instead of ad-hoc EdgeInsets values
/// when writing NEW layout code; existing screens migrate opportunistically.
class RfSpace {
  RfSpace._();
  static const xs = 4.0;
  static const sm = 8.0;
  static const md = 12.0;
  static const lg = 16.0;
  static const xl = 20.0;
  static const xxl = 24.0;

  /// Side margin of every page and sheet.
  static const page = 16.0;
}

/// Type scale — sizes/weights the screens already converge on, named.
/// Wired into ThemeData.textTheme (rf_theme.dart) so unstyled Text inherits it.
class RfType {
  RfType._();
  static const title = TextStyle(color: RfColors.textPrimary, fontSize: 20, fontWeight: FontWeight.bold);
  static const heading = TextStyle(color: RfColors.textPrimary, fontSize: 17, fontWeight: FontWeight.bold);
  static const label = TextStyle(color: RfColors.textPrimary, fontSize: 14, fontWeight: FontWeight.w600);
  static const body = TextStyle(color: RfColors.textPrimary, fontSize: 14);
  static const caption = TextStyle(color: RfColors.textSecondary, fontSize: 12, height: 1.3);

  /// Smallest text in the app — tags and badges. Nothing goes below 11.
  static const tag = TextStyle(color: RfColors.textPrimary, fontSize: 11, fontWeight: FontWeight.w700, letterSpacing: 0.3, height: 1.2);

  /// Small heading above a group ("Photos", "Video").
  static const section = TextStyle(color: RfColors.textSecondary, fontSize: 13, fontWeight: FontWeight.w600);
  static const mono = TextStyle(color: RfColors.textPrimary, fontSize: 12, fontFamily: 'monospace');
}
