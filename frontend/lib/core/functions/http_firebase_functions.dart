import 'dart:async';
import 'dart:convert';

import 'package:cloud_functions_platform_interface/cloud_functions_platform_interface.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

/// Gives the ID token of the signed-in person, or null.
typedef IdTokenGetter = Future<String?> Function(FirebaseApp? app);

/// Calls the Cloud Functions over HTTPS, with the callable protocol:
/// https://firebase.google.com/docs/functions/callable-reference
///
/// The `cloud_functions` plugin has no Windows version, so each call failed
/// there. The rest of the app still uses `FirebaseFunctions`.
class HttpFirebaseFunctions extends FirebaseFunctionsPlatform {
  HttpFirebaseFunctions({
    FirebaseApp? app,
    String region = 'us-central1',
    http.Client? client,
    IdTokenGetter? idToken,
  }) : _client = client ?? http.Client(),
       _idToken = idToken ?? _tokenOfCurrentUser,
       super(app, region);

  final http.Client _client;
  final IdTokenGetter _idToken;

  /// Call this after `Firebase.initializeApp` and before the first function
  /// call. It does nothing where the plugin works.
  static void registerOnWindows() {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.windows) return;
    FirebaseFunctionsPlatform.instance = HttpFirebaseFunctions();
  }

  static Future<String?> _tokenOfCurrentUser(FirebaseApp? app) async {
    final auth = app == null
        ? FirebaseAuth.instance
        : FirebaseAuth.instanceFor(app: app);
    return auth.currentUser?.getIdToken();
  }

  @override
  FirebaseFunctionsPlatform delegateFor({
    FirebaseApp? app,
    required String region,
  }) => HttpFirebaseFunctions(
    app: app,
    region: region,
    client: _client,
    idToken: _idToken,
  );

  @override
  HttpsCallablePlatform httpsCallable(
    String? origin,
    String name,
    HttpsCallableOptions options,
  ) => _HttpCallable(this, origin, name, options);
}

class _HttpCallable extends HttpsCallablePlatform {
  _HttpCallable(
    HttpFirebaseFunctions functions,
    String? origin,
    String name,
    HttpsCallableOptions options,
  ) : _functions = functions,
      super(functions, origin, name, options, null);

  final HttpFirebaseFunctions _functions;

  Uri get _url {
    final project = (_functions.app ?? Firebase.app()).options.projectId;
    final region = _functions.region;
    return Uri.parse(
      origin == null
          ? 'https://$region-$project.cloudfunctions.net/$name'
          : '$origin/$project/$region/$name', // the local emulator
    );
  }

  @override
  Future<dynamic> call([dynamic parameters]) async {
    final http.Response response;
    try {
      response = await _send(parameters).timeout(options.timeout);
    } on TimeoutException {
      throw _CallException('deadline-exceeded');
    } on Exception catch (_) {
      // No network, or no new token because of that.
      throw _CallException('unavailable');
    }
    return _resultOf(response);
  }

  Future<http.Response> _send(dynamic parameters) async {
    final token = await _functions._idToken(_functions.app);
    return _functions._client.post(
      _url,
      headers: {
        'Content-Type': 'application/json',
        if (token != null) 'Authorization': 'Bearer $token',
      },
      body: jsonEncode({'data': parameters}),
    );
  }

  static dynamic _resultOf(http.Response response) {
    final Object? body;
    try {
      body = jsonDecode(utf8.decode(response.bodyBytes));
    } on FormatException {
      // An error page of the platform, for example while a function deploys.
      throw _CallException('internal');
    }
    if (body case {'error': final Map error}) {
      final status = error['status'];
      throw _CallException(
        status is String
            ? status.toLowerCase().replaceAll('_', '-')
            : 'internal',
        message: error['message'],
        details: error['details'],
      );
    }
    if (body case {'result': final result}) return result;
    throw _CallException('internal');
  }
}

/// Only a subclass can use the constructor of the plugin's exception.
class _CallException extends FirebaseFunctionsException {
  /// With no [message], this sends the bare code, as the plugin does.
  /// `userMessageFor` turns that into a plain sentence.
  _CallException(String code, {Object? message, super.details})
    : super(
        code: code,
        message: message is String ? message : code.toUpperCase(),
      );
}
