// main() talks to the Firebase singletons, so this test replaces the platform
// below them. The packages come with the Firebase packages of the app.
// ignore_for_file: depend_on_referenced_packages
import 'package:cloud_firestore_platform_interface/cloud_firestore_platform_interface.dart';
import 'package:firebase_auth_platform_interface/firebase_auth_platform_interface.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_core_platform_interface/test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/core/auth/auth_state.dart';
import 'package:frontend/data/repositories/providers.dart';
import 'package:frontend/main.dart' as app;
import 'package:frontend/presentation/providers/auth_provider.dart';
import 'package:frontend/presentation/screens/auth/login_screen.dart';
import 'package:frontend/presentation/widgets/auth_wrapper.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Core implements TestFirebaseCoreHostApi {
  @override
  Future<CoreInitializeResponse> initializeApp(
    String appName,
    CoreFirebaseOptions initializeAppRequest,
  ) async => CoreInitializeResponse(
    name: appName,
    options: initializeAppRequest,
    pluginConstants: {},
  );

  @override
  Future<List<CoreInitializeResponse>> initializeCore() async => [];

  @override
  Future<CoreFirebaseOptions> optionsFromResource() =>
      throw UnimplementedError();
}

class _Firestore extends FirebaseFirestorePlatform {
  @override
  Settings settings = const Settings();

  @override
  FirebaseFirestorePlatform delegateFor({
    required FirebaseApp app,
    required String databaseId,
  }) => this;
}

/// A device with nobody signed in.
class _Auth extends FirebaseAuthPlatform {
  @override
  FirebaseAuthPlatform delegateFor({required FirebaseApp app}) => this;

  @override
  FirebaseAuthPlatform setInitialValues({
    InternalUserDetails? currentUser,
    String? languageCode,
  }) => this;

  @override
  UserPlatform? get currentUser => null;

  @override
  Stream<UserPlatform?> authStateChanges() => Stream.value(null);
}

void main() {
  testWidgets('the app starts with offline storage and one team at a time', (
    tester,
  ) async {
    TestFirebaseCoreHostApi.setUp(_Core());
    final firestore = _Firestore();
    FirebaseFirestorePlatform.instance = firestore;
    FirebaseAuthPlatform.instance = _Auth();
    SharedPreferences.setMockInitialValues({});

    app.main();
    await tester.pumpAndSettle();
    expect(find.byType(LoginScreen), findsOneWidget);

    // Firestore's cache is the only offline store. With a limit, it can drop
    // matches that a scout needs without a network.
    expect(firestore.settings.persistenceEnabled, isTrue);
    expect(firestore.settings.cacheSizeBytes, Settings.CACHE_SIZE_UNLIMITED);
    // On web, every tab but the first fails without this.
    expect(
      firestore.settings.webPersistentTabManager,
      isA<WebPersistentMultipleTabManager>(),
    );

    // Each query and each write of the repository uses its team id, so it must
    // follow the active team.
    final container = ProviderScope.containerOf(
      tester.element(find.byType(AuthWrapper)),
    );
    for (final teamId in ['teamA', 'teamB', null]) {
      container.read(authProvider.notifier).state = AuthState(
        status: AuthStatus.unauthenticated,
        currentTeamId: teamId,
      );
      expect(container.read(firestoreRepositoryProvider).teamId, teamId);
    }
  });
}
