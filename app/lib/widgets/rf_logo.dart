import 'package:flutter/material.dart';

import '../theme/rf_colors.dart';

/// The RF Logger mark on a light tile: its black lines cannot be seen on the
/// dark grey of the app.
class RfLogo extends StatelessWidget {
  final double size;

  const RfLogo({super.key, this.size = 48});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: RfColors.textPrimary,
        borderRadius: BorderRadius.circular(size * 0.22),
      ),
      child: Image.asset(
        'assets/branding/rf_logo.png',
        fit: BoxFit.cover,
        // 1024 px in the file: decode no more than is shown.
        cacheWidth: (size * MediaQuery.devicePixelRatioOf(context)).round(),
        excludeFromSemantics: true,
        errorBuilder: (_, __, ___) => Icon(Icons.camera_outlined, color: RfColors.ink, size: size * 0.55),
      ),
    );
  }
}
