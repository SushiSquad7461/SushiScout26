import 'dart:convert';
import 'dart:io';

import 'package:excel/excel.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/data/games/game.dart';
import 'package:frontend/data/models/match_report.dart';
import 'package:frontend/data/services/export_service.dart';

/// Runs the real export functions down to the share plugin's channel, so the
/// file name, type and bytes checked here are the ones the phone receives.
/// The browser path cannot run on the VM.
const _shareChannel = MethodChannel('dev.fluttercommunity.plus/share');
const _pathChannel = MethodChannel('plugins.flutter.io/path_provider');

MatchReport _match({
  String scouter = 'Zoë Nuñez',
  String comments = 'ok',
  Map<String, dynamic> gameData = const {'auto_fuel': 3},
}) {
  return MatchReport(
    id: 'id-1',
    matchId: 'qm1',
    matchNumber: 1,
    teamNumber: 7461,
    alliance: 'Red',
    scouterName: scouter,
    gameData: gameData,
    comments: comments,
    createdAt: DateTime(2026, 1, 1),
  );
}

/// The CSV and the Excel file have the same columns.
List<String> _csvHeaders({required bool ftc}) => ExportService.buildCsvString([
  _match(gameData: {ftc ? 'hive_tips_auto' : 'auto_fuel': 1}),
], GameCatalog.bundled).split('\n').first.split(',');

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = binding.defaultBinaryMessenger;
  late Directory temp;
  late List<Map<Object?, Object?>> shares;
  Object? shareReply;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('export_test');
    shares = [];
    shareReply = 'some.app';
    messenger.setMockMethodCallHandler(_pathChannel, (_) async => temp.path);
    messenger.setMockMethodCallHandler(_shareChannel, (call) async {
      shares.add(call.arguments as Map<Object?, Object?>);
      final reply = shareReply;
      if (reply is Exception) throw reply;
      return reply;
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(_pathChannel, null);
    messenger.setMockMethodCallHandler(_shareChannel, null);
    temp.deleteSync(recursive: true);
  });

  String sharedPath() => (shares.single['paths'] as List).single as String;
  Uint8List sharedBytes() => File(sharedPath()).readAsBytesSync();

  final exports =
      <String, (Future<void> Function(List<MatchReport>), String, List<int>)>{
        'csv': (
          (m) => ExportService.exportToCsv(m, GameCatalog.bundled),
          'text/csv',
          [0xEF, 0xBB, 0xBF], // UTF-8 byte order mark
        ),
        'xlsx': (
          (m) => ExportService.exportToExcel(m, GameCatalog.bundled),
          'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
          ascii.encode('PK'),
        ),
        'pdf': (
          (m) => ExportService.exportToPdf(m, GameCatalog.bundled),
          'application/pdf',
          ascii.encode('%PDF'),
        ),
      };

  exports.forEach((extension, export) {
    final (run, mimeType, signature) = export;

    test('$extension: shares one named, typed, non-empty file', () async {
      await run([_match()]);

      expect(
        sharedPath().split(RegExp(r'[/\\]')).last,
        'sushiscout_export.$extension',
      );
      expect(shares.single['mimeTypes'], [mimeType]);
      expect(sharedBytes().take(signature.length), signature);
      expect(sharedBytes().length, greaterThan(100));
    });

    test('$extension: a cancelled share is not an error', () async {
      shareReply = ''; // what the plugin returns for a dismissed sheet
      await expectLater(run([_match()]), completes);
    });

    test('$extension: a share that fails is an error', () async {
      shareReply = PlatformException(code: 'boom');
      await expectLater(run([_match()]), throwsException);
    });

    test('$extension: an empty list is an ArgumentError', () async {
      await expectLater(run(const []), throwsArgumentError);
      expect(shares, isEmpty);
    });

    test('$extension: Windows gets a path and a title it can use', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      await run([_match()]);

      // The Windows share API opens no path with a forward slash, and shows
      // no share window without a title.
      expect(sharedPath(), '${temp.path}\\sushiscout_export.$extension');
      expect(shares.single['title'], 'sushiscout_export.$extension');
      expect(sharedBytes().take(signature.length), signature);
      File(sharedPath()).deleteSync();
    });
  });

  test(
    'csv: is UTF-8 with one byte order mark, so Excel keeps accents',
    () async {
      final matches = [_match(comments: 'café, "fast"')];
      await ExportService.exportToCsv(matches, GameCatalog.bundled);

      final bytes = sharedBytes();
      expect(
        utf8.decode(bytes.sublist(3)),
        ExportService.buildCsvString(matches, GameCatalog.bundled),
      );
      expect(utf8.decode(bytes.sublist(3)), contains('Zoë Nuñez'));
      expect(bytes[3], ascii.encode('M').single, reason: 'only one mark');
    },
  );

  test('csv: the shared file still neutralizes formulas', () async {
    await ExportService.exportToCsv([
      _match(scouter: '@SUM(A1)', comments: '=1+1'),
    ], GameCatalog.bundled);
    final text = utf8.decode(sharedBytes().sublist(3));
    expect(text, contains("'@SUM(A1)"));
    expect(text, contains("'=1+1"));
  });

  test('xlsx: the shared file opens and holds the match', () async {
    await ExportService.exportToExcel([_match()], GameCatalog.bundled);
    final file = Excel.decodeBytes(sharedBytes());
    // An empty first sheet makes the whole export look empty in a preview.
    expect(file.tables.keys, ['Matches']);
    final [headers, row] = [
      for (final cells in file['Matches'].rows)
        [for (final cell in cells) cell?.value?.toString() ?? ''],
    ];
    expect(headers, _csvHeaders(ftc: false));
    final values = Map.fromIterables(headers, row);
    expect(values['Match'], '1');
    expect(values['Team'], '7461');
    expect(values['Scouter'], 'Zoë Nuñez');
    expect(values['Auto Fuel'], '3');
    expect(values['Comments'], 'ok');
  });

  test('xlsx: each program has its own sheet', () async {
    await ExportService.exportToExcel([
      _match(gameData: const {'hive_tips_auto': 7}),
      _match(),
      _match(gameData: const {'hive_tips_auto': 9}),
    ], GameCatalog.bundled);
    final file = Excel.decodeBytes(sharedBytes());

    expect(file.tables.keys, ['FTC Matches', 'FRC Matches']);
    for (final (sheet, ftc, header, values) in [
      ('FTC Matches', true, 'Auto Hive Tips', ['7', '9']),
      ('FRC Matches', false, 'Auto Fuel', ['3']),
    ]) {
      final [headers, ...rows] = [
        for (final cells in file[sheet].rows)
          [for (final cell in cells) cell?.value?.toString() ?? ''],
      ];
      expect(headers, _csvHeaders(ftc: ftc));
      final column = headers.indexOf(header);
      expect([for (final row in rows) row[column]], values);
    }
  });

  // SUM and AVERAGE ignore a number that is stored as text.
  test('xlsx: numbers and yes/no values are not text', () async {
    Future<Map<String, CellValue?>> cellsOf(MatchReport match) async {
      shares.clear();
      await ExportService.exportToExcel([match], GameCatalog.bundled);
      final [headers, row] = Excel.decodeBytes(sharedBytes())['Matches'].rows;
      return {
        for (final (i, header) in headers.indexed)
          header!.value.toString(): row[i]?.value,
      };
    }

    final frc = await cellsOf(
      _match(
        // A name that looks like a number is still a name.
        scouter: '0254',
        comments: '12',
        gameData: const {
          'auto_fuel': 3,
          'auto_tower_l1': true,
          'intake_speed': double.nan, // no spreadsheet cell can hold it
          'died_at_seconds': 95,
        },
      ),
    );
    expect(frc['Match'], const IntCellValue(1));
    expect(frc['Team'], const IntCellValue(7461));
    expect(frc['Auto Fuel'], const IntCellValue(3));
    expect(frc['Teleop Fuel'], const IntCellValue(0));
    expect(frc['Auto L1 Hang'], const BoolCellValue(true));
    expect(frc['Robot Died'], const BoolCellValue(false));
    expect(frc['Intake Speed'], const IntCellValue(0));
    for (final (header, text) in [
      ('Alliance', 'Red'),
      ('Scouter', '0254'),
      ('Died At', '1:35'),
      ('Comments', '12'),
    ]) {
      expect(frc[header], isA<TextCellValue>(), reason: header);
      expect(frc[header].toString(), text);
    }

    final ftc = await cellsOf(
      _match(gameData: const {'hive_tips_auto': 7, 'driver_quality': 4.5}),
    );
    expect(ftc['Auto Hive Tips'], const IntCellValue(7));
    expect(ftc['Driver Quality'], const DoubleCellValue(4.5));
    expect(ftc['Leave'], const BoolCellValue(false));
  });

  // Unlike the CSV, this file holds typed cells, so the text needs no guard.
  test('xlsx: a formula that a scout types stays text', () async {
    await ExportService.exportToExcel([
      _match(comments: '=1+1'),
    ], GameCatalog.bundled);
    final row = Excel.decodeBytes(sharedBytes())['Matches'].rows[1];

    expect(row.last?.value, isA<TextCellValue>());
    expect(row.last?.value.toString(), '=1+1');
  });
}
