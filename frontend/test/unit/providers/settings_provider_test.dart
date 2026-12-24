import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/data/local/preferences.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  /// The settings of an app that starts with [prefs] on the device.
  ProviderContainer startApp(SharedPreferences prefs) {
    final container = ProviderContainer(
      overrides: [sharedPreferencesProvider.overrideWithValue(prefs)],
    );
    addTearDown(container.dispose);
    return container;
  }

  Future<SharedPreferences> deviceWith(Map<String, Object> stored) {
    SharedPreferences.setMockInitialValues(stored);
    return SharedPreferences.getInstance();
  }

  test('a new install starts with the defaults', () async {
    final container = startApp(await deviceWith({}));

    expect(container.read(settingsProvider), {
      PrefKeys.scouterName: '',
      PrefKeys.eventCode: '2026TEST',
      PrefKeys.themeMode: 'system',
      PrefKeys.colorSeed: 'salmon',
      PrefKeys.fuelIncrement: '1',
      PrefKeys.programType: 'FRC',
    });
  });

  // These keys are on scouts' devices. Under a new key, an app update forgets
  // the scout's name and event.
  test('reads the keys that installed apps stored', () async {
    const stored = {
      'scouter_name': 'Zoë @ Red 1',
      'event_code': '2026casj',
      'theme_mode': 'dark',
      'color_seed': 'blue',
      'fuel_increment': '5',
      'program_type': 'FTC',
    };

    final container = startApp(await deviceWith(stored));

    expect(container.read(settingsProvider), stored);
  });

  final setters =
      <String, (Future<void> Function(SettingsNotifier, String), String)>{
        PrefKeys.scouterName: ((n, v) => n.setScouterName(v), 'Zoë'),
        PrefKeys.eventCode: ((n, v) => n.setEventCode(v), '2026casj'),
        PrefKeys.themeMode: ((n, v) => n.setThemeMode(v), 'dark'),
        PrefKeys.colorSeed: ((n, v) => n.setColorSeed(v), 'blue'),
        PrefKeys.fuelIncrement: ((n, v) => n.setFuelIncrement(v), '5'),
        PrefKeys.programType: ((n, v) => n.setProgramType(v), 'FTC'),
      };

  setters.forEach((key, setter) {
    final (set, value) = setter;

    test('a new $key applies at once and after a restart', () async {
      final prefs = await deviceWith({});
      final container = startApp(prefs);
      final expected = {...container.read(settingsProvider), key: value};

      await set(container.read(settingsProvider.notifier), value);

      expect(container.read(settingsProvider), expected);
      expect(startApp(prefs).read(settingsProvider), expected);
    });
  });
}
