import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hugeicons/hugeicons.dart';
import 'package:odoo_delivery_app/NavBars/Home/widgets/stat_tile.dart';
import 'package:odoo_delivery_app/shared/theme/mobo_home_theme.dart';

/// A stat tile in the grid cell a 360dp-wide phone gives it (Mi A3).
Widget _tile({double textScale = 1.0}) => MaterialApp(
  theme: ThemeData(extensions: [MoboHomeTheme.light]),
  home: MediaQuery(
    data: MediaQueryData(textScaler: TextScaler.linear(textScale)),
    child: Scaffold(
      body: Center(
        child: SizedBox(
          width: 156,
          height: 135.7,
          child: StatTile(
            icon: HugeIcons.strokeRoundedPackage,
            value: 12,
            label: 'Ready to ship',
            subtitle: 'Orders ready for pickup',
            accentFg: Colors.blue,
            accentBg: Colors.blue.shade50,
          ),
        ),
      ),
    ),
  ),
);

void main() {
  testWidgets('a stat tile fits a small phone grid cell', (tester) async {
    await tester.pumpWidget(_tile());
    expect(tester.takeException(), isNull);
  });

  testWidgets('a stat tile fits with large system text', (tester) async {
    await tester.pumpWidget(_tile(textScale: 1.3));
    expect(tester.takeException(), isNull);
  });
}
