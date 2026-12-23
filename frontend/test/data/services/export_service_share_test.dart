import 'dart:convert';
import 'dart:io';

import 'package:excel/excel.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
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
          ExportService.exportToCsv,
          'text/csv',
          [0xEF, 0xBB, 0xBF], // UTF-8 byte order mark
        ),
        'xlsx': (
          ExportService.exportToExcel,
          'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
          ascii.encode('PK'),
        ),
        'pdf': (
          ExportService.exportToPdf,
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
      await ExportService.exportToCsv(matches);

      final bytes = sharedBytes();
      expect(
        utf8.decode(bytes.sublist(3)),
        ExportService.buildCsvString(matches),
      );
      expect(utf8.decode(bytes.sublist(3)), contains('Zoë Nuñez'));
      expect(bytes[3], ascii.encode('M').single, reason: 'only one mark');
    },
  );

  test('csv: the shared file still neutralizes formulas', () async {
    await ExportService.exportToCsv([
      _match(scouter: '@SUM(A1)', comments: '=1+1'),
    ]);
    final text = utf8.decode(sharedBytes().sublist(3));
    expect(text, contains("'@SUM(A1)"));
    expect(text, contains("'=1+1"));
  });

  test('xlsx: the shared file opens and holds the match', () async {
    await ExportService.exportToExcel([_match()]);
    final file = Excel.decodeBytes(sharedBytes());
    // An empty first sheet makes the whole export look empty in a preview.
    expect(file.tables.keys, ['Matches']);
    final [headers, row] = [
      for (final cells in file['Matches'].rows)
        [for (final cell in cells) cell?.value?.toString() ?? ''],
    ];
    expect(headers, ExportService.headers(ftc: false));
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
    ]);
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
      expect(headers, ExportService.headers(ftc: ftc));
      final column = headers.indexOf(header);
      expect([for (final row in rows) row[column]], values);
    }
  });

  // Unlike the CSV, this file holds typed cells, so the text needs no guard.
  test('xlsx: a formula that a scout types stays text', () async {
    await ExportService.exportToExcel([_match(comments: '=1+1')]);
    final row = Excel.decodeBytes(sharedBytes())['Matches'].rows[1];

    expect(row.last?.value, isA<TextCellValue>());
    expect(row.last?.value.toString(), '=1+1');
  });
}
