import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/presentation/widgets/brand_mascot.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // flutter_svg draws an empty box for a missing file, so nothing else fails.
  test('every mascot has a bundled SVG', () async {
    for (final name in Mascots.all) {
      final svg = await rootBundle.loadString(Mascots.assetPath(name));
      expect(svg, contains('<svg'), reason: name);
    }
  });
}
