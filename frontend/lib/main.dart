import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:sentry_flutter/sentry_flutter.dart';
import 'core/auth/windows_token.dart';
import 'core/functions/http_firebase_functions.dart';
import 'core/sentry_config.dart';
import 'core/tracing.dart';
import 'core/web_error_text.dart';
import 'firebase_options.dart';
import 'data/repositories/firestore_repository.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'data/local/preferences.dart';
import 'data/repositories/providers.dart';
import 'data/repositories/rejected_writes.dart';
import 'presentation/providers/auth_provider.dart';
import 'presentation/providers/live_games_provider.dart';
import 'presentation/widgets/auth_wrapper.dart';
import 'presentation/widgets/rejected_write_banner.dart';
import 'presentation/theme/app_theme.dart';
import 'presentation/theme/team_brand.dart';

// Empty by default so local dev/CI never needs an account: supply
// `--dart-define=SENTRY_DSN=<dsn>` (and optionally SENTRY_ENVIRONMENT) when
// building an alpha/release artifact you want error reports from. Sentry DSNs
// are write-only and meant to ship in client code, unlike the Firebase
// secrets above — no secret manager needed.
const _sentryDsn = String.fromEnvironment('SENTRY_DSN');

/// Also gives the connection to Firestore, if the app must open before it.
Future<(SharedPreferences, Future<void>?)> _initServices() async {
  Future<void>? lateConnection;
  await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform);
  HttpFirebaseFunctions.registerOnWindows();

  FirebaseFirestore.instance.settings = const Settings(
    persistenceEnabled: true,
    cacheSizeBytes: Settings.CACHE_SIZE_UNLIMITED,
    // Web only (ignored elsewhere): without a multi-tab manager the persistent
    // cache is owned by whichever tab claimed it first, and every other tab
    // fails with `failed-precondition`. Scouts on the web build open the app in
    // a second tab often enough that single-tab is a real outage.
    webPersistentTabManager: WebPersistentMultipleTabManager(),
  );
  if (!kIsWeb && defaultTargetPlatform == TargetPlatform.windows) {
    // Without a network, the app opens and this goes on in the background.
    final connection = connectWithNewToken(
      FirebaseAuth.instance,
      FirebaseFirestore.instance,
    );
    await connection.timeout(
      const Duration(seconds: 3),
      // Not `=>`: that returns the connection, and the app waits for it.
      onTimeout: () {
        lateConnection = connection;
      },
    );
  }
  return (await SharedPreferences.getInstance(), lateConnection);
}

Future<void> _startApp() async {
  WidgetsFlutterBinding.ensureInitialized();
  dropJavaScriptErrorText();
  final (prefs, lateConnection) = await traced(
    'app start',
    'app.start',
    _initServices,
  );

  final container = ProviderContainer(
    overrides: [
      sharedPreferencesProvider.overrideWithValue(prefs),
      activeTeamIdProvider.overrideWith(
        (ref) => ref.watch(currentTeamIdProvider),
      ),
      gameCatalogProvider.overrideWith(
        (ref) => ref.watch(liveGameCatalogProvider),
      ),
      firestoreRepositoryProvider.overrideWith((ref) {
        final teamId = ref.watch(activeTeamIdProvider);
        final rejectedWrites = ref.read(rejectedWritesProvider.notifier);
        return FirestoreRepository(
          FirebaseFirestore.instance,
          teamId: teamId,
          onWriteRejected: rejectedWrites.add,
          onMatchWrite: rejectedWrites.removeSuperseded,
        );
      }),
    ],
  );

  lateConnection?.then(
    (_) => container.read(authProvider.notifier).reloadProfile(),
  );

  runApp(
    UncontrolledProviderScope(
      container: container,
      child: const SushiScoutApp(),
    ),
  );
}

void main() async {
  if (_sentryDsn.isEmpty) {
    await _startApp();
    return;
  }

  await SentryFlutter.init((options) {
    options.dsn = _sentryDsn;
    configureSentry(
      options,
      environment: const String.fromEnvironment(
        'SENTRY_ENVIRONMENT',
        defaultValue: kReleaseMode ? 'production' : 'development',
      ),
    );
  }, appRunner: _startApp);
}

class SushiScoutApp extends ConsumerWidget {
  const SushiScoutApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(settingsProvider);
    final themeModeStr = settings[PrefKeys.themeMode] ?? 'system';
    final colorSeedStr = settings[PrefKeys.colorSeed] ?? 'salmon';

    final ThemeMode mode = switch (themeModeStr) {
      'light' => ThemeMode.light,
      'dark' => ThemeMode.dark,
      _ => ThemeMode.system,
    };

    final brand = AppTheme.brandFor(colorSeedStr);

    return MaterialApp(
      title: 'SushiScout',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.light(brand),
      darkTheme: AppTheme.dark(brand),
      themeMode: mode,
      home: const AuthWrapper(),
      builder: (context, child) => BrandScope(
        brand: brand,
        child: RejectedWriteBanner(child: child!),
      ),
    );
  }
}
