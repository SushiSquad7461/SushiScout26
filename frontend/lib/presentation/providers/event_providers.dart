import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/logger.dart';
import '../../core/validation/form_validators.dart';
import '../../data/models/event.dart';
import '../../data/local/preferences.dart';
import '../../data/repositories/providers.dart';
import 'auth_provider.dart';

/// Composes the team-scoped event id used for `events` and `matches`.
///
/// Returns `"${teamId}_$eventCode"`. When no active team is known (pre-team
/// selection) it returns the bare code — no team-scoped write happens in
/// that state, so there is no cross-team leak.
String composeEventId(String? teamId, String eventCode) {
  if (teamId == null || teamId.isEmpty) return eventCode;
  return '${teamId}_$eventCode';
}

/// The event code to store for what a scout typed: trimmed and lower case, so
/// that "2026CASJ" and "2026casj " do not split one event into two.
///
/// If one of [existingCodes] differs only in case or outer spaces, that exact
/// spelling wins, because the event's reports are stored under it. Older
/// builds could create several spellings. Then the typed one comes first, and
/// the lower-case one second.
String normalizeEventCode(
  String typed, {
  Iterable<String> existingCodes = const [],
}) {
  final trimmed = typed.trim();
  final normalized = trimmed.toLowerCase();
  final spellings = [
    for (final code in existingCodes)
      if (code.trim().toLowerCase() == normalized) code,
  ];
  if (spellings.contains(trimmed)) return trimmed;
  if (spellings.isEmpty || spellings.contains(normalized)) return normalized;
  return spellings.first;
}

/// Stores the event code that a scout typed.
///
/// This is not part of the settings screen, so a save still completes after
/// that screen closes.
class EventCodeSaver {
  EventCodeSaver(this._ref);

  final Ref _ref;
  Future<void> _pending = Future.value();
  int _latest = 0;

  /// Completes when no save is running. Await this before you read the event
  /// code for a write, or a code typed just before is missed. Never fails: if
  /// the device cannot store the code, it still applies until the app closes.
  Future<void> get pending => _pending;

  /// Stores [typed] in its normalized form. An invalid code changes nothing.
  Future<void> save(String typed) {
    if (FormValidators.eventCode(typed) != null) return Future.value();
    return _pending = _save(typed);
  }

  Future<void> _save(String typed) async {
    final ticket = ++_latest;
    final stored = _ref.read(currentEventCodeProvider);
    // Not edited. Never rewrite a code that is already on the device.
    if (typed == stored) return;

    final code = normalizeEventCode(
      typed,
      // With no list, the stored spelling is the only one known to be in use.
      existingCodes: await _teamEventCodes() ?? [stored],
    );
    if (!_ref.mounted || ticket != _latest || code == stored) return;
    try {
      await _ref.read(settingsProvider.notifier).setEventCode(code);
    } catch (e, stackTrace) {
      // The web build throws here when the browser's storage is full or blocked.
      Loggers.ui.e(
        'Could not store the event code',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  /// The raw codes of the active team's events, or null if the read fails.
  /// Offline, Firestore answers from its cache.
  Future<List<String>?> _teamEventCodes() async {
    try {
      final teamId = _ref.read(currentTeamIdProvider);
      final events = await _ref
          .read(firestoreRepositoryProvider)
          .getEvents()
          .timeout(const Duration(seconds: 3));
      return [
        for (final event in events)
          if (event.id.startsWith('${teamId}_'))
            Event.rawCodeFromComposite(event.id, teamId),
      ];
    } catch (_) {
      return null;
    }
  }
}

final eventCodeSaverProvider = Provider<EventCodeSaver>(EventCodeSaver.new);

/// The raw event code the user entered. Use this for the PUBLIC schedule
/// and TBA/FTC lookups — those collections are keyed by raw code, not the
/// team-scoped composite.
final currentEventCodeProvider = Provider<String>((ref) {
  final settings = ref.watch(settingsProvider);
  return settings[PrefKeys.eventCode] ?? '2026TEST';
});

/// The team-scoped composite event id. Use this for all `events`/`matches`
/// repository operations.
final currentEventIdProvider = Provider<String>((ref) {
  final teamId = ref.watch(currentTeamIdProvider);
  final eventCode = ref.watch(currentEventCodeProvider);
  return composeEventId(teamId, eventCode);
});

/// The event document for the current event id, or `null` when none exists yet.
///
/// `programType` is a property of the event, not of the scout: `dashboard.dart`
/// reads this document on every Scout Match tap and, when it exists, overwrites
/// the scout's `programType` with the event's. Settings watches this so it can
/// state that fact rather than offer a control that silently reverts.
///
/// This is a live read: another scout's first report can create the event while
/// this app is open. It listens only while a screen watches it, so a new visit
/// to Settings also tries again after a failure.
///
/// Failures resolve to `null` rather than propagating. Offline or
/// permission-denied means "no event document known", which leaves the control
/// editable — the safe direction, since a wrong lock would strand a scout with
/// no way to pick their program.
final currentEventProvider = StreamProvider.autoDispose<Event?>((ref) {
  final eventId = ref.watch(currentEventIdProvider);
  return ref
      .watch(firestoreRepositoryProvider)
      .watchEvent(eventId)
      .transform(
        StreamTransformer.fromHandlers(
          handleError: (_, _, sink) => sink.add(null),
        ),
      );
});
