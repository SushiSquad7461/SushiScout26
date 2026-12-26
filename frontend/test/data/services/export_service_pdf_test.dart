import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/data/games/game.dart';
import 'package:frontend/data/models/match_report.dart';
import 'package:frontend/data/services/export_service.dart';

const _fontAsset = 'assets/fonts/Roboto-Regular.ttf';

MatchReport _frcMatch({int matchNumber = 5, String scouter = 'Alice'}) {
  return MatchReport(
    id: 'frc-$matchNumber',
    matchId: 'qm$matchNumber',
    matchNumber: matchNumber,
    teamNumber: 7461,
    alliance: 'Red',
    scouterName: scouter,
    gameData: const {
      'auto_fuel': 3,
      'auto_tower_l1': true,
      'teleop_fuel': 12,
      'teleop_tower_level': 2,
      'defense_rating': 4,
      'driver_skill': 5,
      'robot_died': true,
      'drivetrain_speed': 3,
      'intake_speed': 2,
      'shooter_speed': 4,
      'defense_cause': 'broke',
      'died_at_seconds': 95,
      'died_reason': 'battery died',
    },
    comments: 'fast cycles',
    createdAt: DateTime(2026, 1, 1),
  );
}

MatchReport _ftcMatch({int matchNumber = 1}) {
  return MatchReport(
    id: 'ftc-$matchNumber',
    matchId: 'qm$matchNumber',
    matchNumber: matchNumber,
    teamNumber: 12345,
    alliance: 'Blue',
    scouterName: 'Bob',
    programType: 'FTC',
    gameData: const {
      'leave': true,
      'hive_tips_auto': 2,
      'hive_tips_teleop': 5,
      'flower_score': true,
      'flower_descore': false,
      'pollen_shooter': true,
      'nectar_shooter': true,
      'park': true,
      'driver_quality': 4.0,
      'robot_died': false,
      'defense_rating': 3,
      'drivetrain_speed': 1,
      'intake_speed': 5,
      'shooter_speed': 2,
      'defense_cause': 'strategic',
      'died_at_seconds': 42,
      'died_reason': 'tipped over',
    },
    comments: '',
    createdAt: DateTime(2026, 1, 1),
  );
}

bool _startsWithPdfMagic(Uint8List bytes) =>
    bytes.length > 5 && ascii.decode(bytes.sublist(0, 5)) == '%PDF-';

int _pageCount(Uint8List bytes) =>
    RegExp(r'/Type\s*/Page\b').allMatches(latin1.decode(bytes)).length;

/// The words of the column headers. Only they use a built-in font, which the
/// file stores as plain text. The rest is glyph numbers.
Set<String> _headerWords(Uint8List bytes) => {
  for (final match in RegExp(
    r'stream\r?\n(.*?)\r?\nendstream',
    dotAll: true,
  ).allMatches(latin1.decode(bytes)))
    for (final word in RegExp(
      r'\((\w+)\)',
    ).allMatches(_inflate(latin1.encode(match[1]!))))
      word[1]!,
};

String _inflate(List<int> stream) {
  try {
    return latin1.decode(zlib.decode(stream));
  } on FormatException {
    return ''; // not compressed
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('bundled PDF font asset', () {
    test('is a TrueType font, not an HTML page or other file', () async {
      final data = await rootBundle.load(_fontAsset);
      final bytes = data.buffer.asUint8List(
        data.offsetInBytes,
        data.lengthInBytes,
      );

      // A TrueType font starts with the sfnt version 0x00010000, or the tag
      // 'true'. An OpenType font with CFF outlines starts with 'OTTO'.
      final tag = ascii.decode(bytes.sublist(0, 4), allowInvalid: true);
      final isTrueType =
          (bytes[0] == 0 && bytes[1] == 1 && bytes[2] == 0 && bytes[3] == 0) ||
          tag == 'true' ||
          tag == 'OTTO';
      expect(
        isTrueType,
        isTrue,
        reason: 'Roboto-Regular.ttf must be a real font. First bytes: $tag',
      );
      expect(bytes.length, greaterThan(50 * 1024));
    });
  });

  group('ExportService.buildPdfBytes', () {
    test('builds a PDF for FRC matches with the bundled font', () async {
      final bytes = await ExportService.buildPdfBytes([
        _frcMatch(matchNumber: 1),
        _frcMatch(matchNumber: 2),
      ], GameCatalog.bundled);

      expect(_startsWithPdfMagic(bytes), isTrue);
    });

    test('builds a PDF for FTC matches with the bundled font', () async {
      final bytes = await ExportService.buildPdfBytes([
        _ftcMatch(),
      ], GameCatalog.bundled);

      expect(_startsWithPdfMagic(bytes), isTrue);
    });

    test('builds a PDF when a scouter name has non-ASCII characters', () async {
      final bytes = await ExportService.buildPdfBytes([
        _frcMatch(scouter: 'José Ñandú'),
      ], GameCatalog.bundled);

      expect(_startsWithPdfMagic(bytes), isTrue);
    });

    // The text in the file is compressed, so the page count is what shows that
    // no match was left out.
    test('adds pages as the match list grows', () async {
      Future<int> pagesFor(int matches) async => _pageCount(
        await ExportService.buildPdfBytes([
          for (var i = 1; i <= matches; i++) _frcMatch(matchNumber: i),
        ], GameCatalog.bundled),
      );

      final short = await pagesFor(1);
      final long = await pagesFor(40);
      expect(short, 1);
      expect(long, greaterThan(short));
      expect(await pagesFor(80), greaterThan(long));
    });

    // With too little room, a team number breaks over three lines and only 9
    // reports fit on a page.
    test('each report takes one line of the page', () async {
      for (final match in [_frcMatch(), _ftcMatch()]) {
        final bytes = await ExportService.buildPdfBytes(
          List.filled(25, match.copyWith(teamNumber: 10021)),
          GameCatalog.bundled,
        );
        expect(_pageCount(bytes), 1, reason: match.programType);
      }
    });

    test('each program has its own table', () async {
      const frcOnly = 'Trench';
      const ftcOnly = 'Nectar';
      for (final (matches, words, others) in [
        ([_frcMatch()], [frcOnly], [ftcOnly]),
        ([_ftcMatch()], [ftcOnly], [frcOnly]),
        ([_frcMatch(), _ftcMatch()], [frcOnly, ftcOnly], <String>[]),
      ]) {
        final headers = _headerWords(
          await ExportService.buildPdfBytes(matches, GameCatalog.bundled),
        );
        expect(headers, containsAll(words));
        expect(headers.intersection(others.toSet()), isEmpty);
      }
    });

    // The pdf package stops at 20 pages in debug mode. A large event has about
    // 750 robots to scout.
    test('has no page limit that an event can reach', () async {
      final bytes = await ExportService.buildPdfBytes([
        for (var i = 1; i <= 800; i++) _frcMatch(matchNumber: i),
      ], GameCatalog.bundled);

      expect(_pageCount(bytes), greaterThan(21));
    });

    test('throws ArgumentError for an empty match list', () async {
      await expectLater(
        ExportService.buildPdfBytes(const [], GameCatalog.bundled),
        throwsArgumentError,
      );
    });
  });
}
