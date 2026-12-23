import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:repairfully_camera/theme/rf_colors.dart';
import 'package:repairfully_camera/widgets/rf_feedback.dart';

double _contrast(Color text, Color ground) {
  final a = Color.alphaBlend(text, ground).computeLuminance(), b = ground.computeLuminance();
  return (max(a, b) + 0.05) / (min(a, b) + 0.05);
}

/// WCAG 2.1 AA: 4.5 : 1 for text, 3 : 1 for icons and the edge of a control.
void main() {
  const greys = {'bg': RfColors.bg, 'card': RfColors.card, 'surface': RfColors.surface};

  test('text colours can be read on every grey they are used on', () {
    const texts = {
      'textPrimary': RfColors.textPrimary,
      'textSecondary': RfColors.textSecondary,
      'textMuted': RfColors.textMuted,
      'errorText': RfColors.errorText,
      'successLight': RfColors.successLight,
      'amber': RfColors.amber,
      'pkText': RfColors.pkText,
      'rtText': RfColors.rtText,
    };
    for (final text in texts.entries) {
      for (final grey in greys.entries) {
        expect(_contrast(text.value, grey.value), greaterThanOrEqualTo(4.5), reason: '${text.key} on ${grey.key}');
      }
    }
  });

  test('labels can be read on every button', () {
    const buttons = {
      'primary': (Colors.white, RfColors.actionFill),
      'strong': (RfColors.textPrimary, RfColors.ink),
      'secondary': (RfColors.textPrimary, RfColors.grey),
      'danger': (Colors.white, RfColors.dangerFill),
      'chosen chip': (RfColors.ink, RfColors.textPrimary),
    };
    for (final b in buttons.entries) {
      expect(_contrast(b.value.$1, b.value.$2), greaterThanOrEqualTo(4.5), reason: b.key);
    }
  });

  test('tinted tags and message boxes keep their text readable', () {
    // The colour itself on a tint of it, on a card.
    for (final c in [RfColors.pkText, RfColors.rtText, RfColors.amber, RfColors.successLight, RfColors.errorText]) {
      final tint = Color.alphaBlend(c.withValues(alpha: RfTag.tintAlpha), RfColors.card);
      expect(_contrast(c, tint), greaterThanOrEqualTo(4.5), reason: '$c');
    }
    for (final (text, box) in [
      (RfColors.errorText, RfColors.errorBg),
      (RfColors.amber, RfColors.warningBg),
      (RfColors.successLight, RfColors.successBg),
      (RfColors.textPrimary, RfColors.errorBg),
      (RfColors.textPrimary, RfColors.warningBg),
      (RfColors.textPrimary, RfColors.successBg),
    ]) {
      expect(_contrast(text, box), greaterThanOrEqualTo(4.5), reason: '$text on $box');
    }
  });

  test('mode colours stand out as icons', () {
    for (final c in [RfColors.pkAccent, RfColors.rtAccent, RfColors.action, RfColors.recording]) {
      expect(_contrast(c, RfColors.card), greaterThanOrEqualTo(3), reason: '$c');
    }
  });

  test('white controls over the camera stay readable on a bright scene', () {
    // Smoky disc on a pure white picture, the worst case there is.
    final disc = Color.alphaBlend(RfColors.smoke, Colors.white);
    expect(_contrast(Colors.white, disc), greaterThanOrEqualTo(3));
  });
}
