// These two packages come with cloud_firestore and firebase_core. The app reads
// FirebaseFirestore.instance here, so only the platform below it can be faked.
// ignore_for_file: depend_on_referenced_packages
import 'dart:async';

import 'package:cloud_firestore_platform_interface/cloud_firestore_platform_interface.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_core_platform_interface/test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/core/auth/auth_state.dart';
import 'package:frontend/core/sync_version.dart';
import 'package:frontend/presentation/providers/auth_provider.dart';
import 'package:frontend/presentation/providers/update_required_provider.dart';

class _Auth extends AuthNotifier {
  @override
  AuthState build() => const AuthState(status: AuthStatus.unauthenticated);

  void signIn() => state = const AuthState(
    status: AuthStatus.authenticated,
    userId: 'alice',
    currentTeamId: 'teamA',
  );
}

class _Firestore extends FirebaseFirestorePlatform {
  final documents = <String, Map<String, Object?>>{};
  final read = <String>[];

  @override
  FirebaseFirestorePlatform delegateFor({
    required FirebaseApp app,
    required String databaseId,
  }) => this;

  @override
  DocumentReferencePlatform doc(String path) => _Document(this, path);
}

class _Document extends DocumentReferencePlatform {
  _Document(_Firestore super.firestore, super.path);

  @override
  Stream<DocumentSnapshotPlatform> snapshots({
    bool includeMetadataChanges = false,
    required ListenSource listenSource,
  }) {
    final store = firestore as _Firestore;
    store.read.add(path);
    return Stream.value(
      DocumentSnapshotPlatform(
        store,
        path,
        store.documents[path],
        InternalSnapshotMetadata(hasPendingWrites: false, isFromCache: false),
      ),
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final firestore = _Firestore();
  late ProviderContainer container;
  late _Auth auth;

  setUpAll(() async {
    setupFirebaseCoreMocks();
    await Firebase.initializeApp();
    FirebaseFirestorePlatform.instance = firestore;
  });

  setUp(() {
    firestore.documents.clear();
    firestore.read.clear();
    auth = _Auth();
    container = ProviderContainer(
      overrides: [authProvider.overrideWith(() => auth)],
    );
    addTearDown(container.dispose);
    container.listen(updateRequiredProvider, (_, _) {});
  });

  test('follows minSyncVersion in config/app after the sign-in', () async {
    firestore.documents['config/app'] = {'minSyncVersion': syncVersion + 1};
    await pumpEventQueue();
    // The rules refuse this read to a person who is not signed in.
    expect(firestore.read, isEmpty);
    expect(container.read(updateRequiredProvider), isFalse);

    auth.signIn();
    await pumpEventQueue();
    expect(firestore.read, ['config/app']);
    expect(container.read(updateRequiredProvider), isTrue);
  });

  test('needs no update if config/app does not exist', () async {
    auth.signIn();
    await pumpEventQueue();
    expect(firestore.read, ['config/app']);
    expect(container.read(updateRequiredProvider), isFalse);
  });
}
