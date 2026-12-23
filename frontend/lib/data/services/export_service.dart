import 'dart:convert';
import 'package:excel/excel.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:share_plus/share_plus.dart';
import '../models/match_report.dart';

class ExportService {
  /// Detects an FTC match with the same rule as [MatchReport.isFtc]:
  /// programType first, then the BIOBUZZ or legacy DECODE gameData keys.
  static bool _isFtc(MatchReport m) => m.isFtc;

  /// Label for a stored 'broke'/'strategic' defense_cause value, matching
  /// the wording sheets_service.py uses for the same field on the backend
  /// export. An unset or unrecognized cause renders as an empty string.
  static const Map<String, String> _defenseCauseLabels = {
    'broke': 'Robot Broke',
    'strategic': 'Strategic',
  };

  /// Formats a died_at_seconds value (seconds remaining on the match
  /// clock) as mm:ss, matching RobotDiedTimeAndReason.formatMmSs and the
  /// backend export's _format_died_at. Returns '' when the robot never
  /// died.
  static String _formatDiedAt(dynamic secondsRemaining) {
    if (secondsRemaining is! num) return '';
    final total = secondsRemaining.toInt();
    final minutes = total ~/ 60;
    final secs = (total % 60).toString().padLeft(2, '0');
    return '$minutes:$secs';
  }

  /// Returns column headers appropriate for the program type.
  static List<String> _headers(bool ftc) => ftc
      ? [
          'Match',
          'Team',
          'Alliance',
          'Scouter',
          'Leave',
          'Auto Hive Tips',
          'Teleop Hive Tips',
          'Flower Score',
          'Flower Descore',
          'Pollen Shooter',
          'Nectar Shooter',
          'Park',
          'Driver Quality',
          'Robot Died',
          'Defense Rating',
          'Drivetrain Speed',
          'Intake Speed',
          'Shooter Speed',
          'Defense Cause',
          'Died At',
          'Died Reason',
          'Comments',
        ]
      : [
          'Match',
          'Team',
          'Alliance',
          'Scouter',
          'Auto Fuel',
          'Auto Tower L1',
          'Teleop Fuel',
          'Teleop Tower',
          'Defense',
          'Driver Skill',
          'Robot Died',
          // Named as in FRC_HEADERS (functions/services/sheets_service.py).
          'Trench Traverse',
          'Bump Traverse',
          'Shooting Close',
          'Shooting Mid',
          'Shooting Far',
          'Drivetrain Speed',
          'Intake Speed',
          'Shooter Speed',
          'Defense Cause',
          'Died At',
          'Died Reason',
          'Comments',
        ];

  /// Extracts a row of values from a match report. Numbers and yes/no values
  /// keep their type for the Excel cells. The CSV and the PDF write them as text.
  static List<Object> _rowValues(MatchReport m, bool ftc) {
    final gd = m.gameData;
    if (ftc) {
      return [
        m.matchNumber,
        m.teamNumber,
        m.alliance,
        m.scouterName,
        gd['leave'] ?? false,
        m.hiveTipsAuto,
        m.hiveTipsTeleop,
        m.flowerScore,
        m.flowerDescore,
        m.pollenShooter,
        m.nectarShooter,
        m.park,
        gd['driver_quality'] ?? 0,
        gd['robot_died'] ?? false,
        gd['defense_rating'] ?? 0,
        gd['drivetrain_speed'] ?? 0,
        gd['intake_speed'] ?? 0,
        gd['shooter_speed'] ?? 0,
        _defenseCauseLabels[gd['defense_cause']] ?? '',
        _formatDiedAt(gd['died_at_seconds']),
        gd['died_reason'] ?? '',
        m.comments,
      ];
    }
    return [
      m.matchNumber,
      m.teamNumber,
      m.alliance,
      m.scouterName,
      gd['auto_fuel'] ?? 0,
      gd['auto_tower_l1'] ?? 0,
      gd['teleop_fuel'] ?? 0,
      gd['teleop_tower_level'] ?? 0,
      gd['defense_rating'] ?? 0,
      gd['driver_skill'] ?? 0,
      gd['robot_died'] ?? false,
      gd['trench_traverse'] ?? false,
      gd['bump_traverse'] ?? false,
      gd['shooting_range_close'] ?? false,
      gd['shooting_range_mid'] ?? false,
      gd['shooting_range_far'] ?? false,
      gd['drivetrain_speed'] ?? 0,
      gd['intake_speed'] ?? 0,
      gd['shooter_speed'] ?? 0,
      _defenseCauseLabels[gd['defense_cause']] ?? '',
      _formatDiedAt(gd['died_at_seconds']),
      gd['died_reason'] ?? '',
      m.comments,
    ];
  }

  /// The reports of each program (true for FTC), in the order of first
  /// appearance. The programs have different columns, so each one needs its
  /// own table.
  static Map<bool, List<MatchReport>> _byProgram(List<MatchReport> matches) {
    final programs = <bool, List<MatchReport>>{};
    for (final m in matches) {
      (programs[_isFtc(m)] ??= []).add(m);
    }
    return programs;
  }

  // ---------------------------------------------------------------------------
  // Sharing
  // ---------------------------------------------------------------------------

  /// Opens the share sheet for one in-memory file. The web build has no file
  /// system, so nothing here may write to disk on the web. A dismissed sheet
  /// returns normally.
  static Future<void> _shareFile(
    Uint8List bytes, {
    required String name,
    required String mimeType,
  }) async {
    var file = XFile.fromData(bytes, name: name, mimeType: mimeType);
    final onWindows =
        !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;
    if (onWindows) {
      // share_plus joins its temporary path with '/', and the Windows share
      // API cannot open a file by such a path.
      final path = '${(await getTemporaryDirectory()).path}\\$name';
      await file.saveTo(path);
      file = XFile(path, mimeType: mimeType);
    }

    await SharePlus.instance.share(
      ShareParams(
        files: [file],
        // Native platforms ignore XFile.name and would use a random one.
        fileNameOverrides: [name],
        // Windows shows no share window without a title.
        title: onWindows ? name : null,
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // CSV
  // ---------------------------------------------------------------------------

  /// Detects whether a match was scouted for FTC ([MatchReport.isFtc]).
  /// Exposed for tests.
  static bool isFtc(MatchReport m) => _isFtc(m);

  /// Returns the column headers used for the given program type.
  /// Exposed for tests.
  static List<String> headers({required bool ftc}) => _headers(ftc);

  /// Builds the full CSV string for the given matches (pure, no IO). With two
  /// programs, each has its own header row, and an empty line is between them.
  ///
  /// Throws [ArgumentError] if [matches] is empty.
  static String buildCsvString(List<MatchReport> matches) {
    if (matches.isEmpty) {
      throw ArgumentError('Cannot export an empty match list to CSV.');
    }
    final buffer = StringBuffer();
    _byProgram(matches).forEach((ftc, reports) {
      if (buffer.isNotEmpty) buffer.writeln();
      buffer.writeln(_headers(ftc).map(_escapeCsvField).join(','));
      for (final m in reports) {
        buffer.writeln(
          _rowValues(m, ftc).map((v) => _escapeCsvField('$v')).join(','),
        );
      }
    });
    return buffer.toString();
  }

  /// Exports match reports to a CSV file and opens the share dialog.
  ///
  /// Throws [ArgumentError] if [matches] is empty.
  /// Throws [Exception] on sharing errors.
  static Future<void> exportToCsv(List<MatchReport> matches) async {
    try {
      // The leading byte order mark tells Excel the file is UTF-8. Without
      // it, Excel shows an accented name such as "Zoë" as "ZoÃ«".
      final bytes = utf8.encode('\uFEFF${buildCsvString(matches)}');
      await _shareFile(
        bytes,
        name: 'sushiscout_export.csv',
        mimeType: 'text/csv',
      );
    } on ArgumentError {
      rethrow;
    } catch (e) {
      throw Exception('Failed to export CSV: $e');
    }
  }

  /// Wraps a CSV field in quotes if it contains commas, quotes, or newlines,
  /// and neutralizes leading characters that Excel/Sheets/LibreOffice treat
  /// as the start of a formula.
  ///
  /// Quoting alone does NOT stop formula evaluation — a spreadsheet still
  /// evaluates `=HYPERLINK(...)` inside a quoted field on open. Scout-supplied
  /// free text (comments, scouterName) reaches this sink, so a teammate
  /// opening an exported CSV would run whatever the scout typed.
  static String _escapeCsvField(String field) {
    final guarded = _neutralizeFormula(field);
    if (guarded.contains(RegExp(r'[,"\n\r]'))) {
      return '"${guarded.replaceAll('"', '""')}"';
    }
    return guarded;
  }

  /// Prefixes a single quote when a field starts with a formula trigger, so
  /// the spreadsheet renders it as literal text.
  static String _neutralizeFormula(String field) {
    if (field.isEmpty) return field;
    return RegExp(r'^[=+\-@\t\r]').hasMatch(field) ? "'$field" : field;
  }

  // ---------------------------------------------------------------------------
  // Excel
  // ---------------------------------------------------------------------------

  /// SUM and AVERAGE ignore a number that is stored as text, so numbers and
  /// yes/no values get typed cells. All text stays text, also if a scout typed
  /// something that looks like a number or a formula.
  static CellValue _excelCell(Object value) => switch (value) {
    bool() => BoolCellValue(value),
    // Excel has no NaN or infinity, and cannot open a file that holds one.
    num(isFinite: false) => TextCellValue('$value'),
    int() => IntCellValue(value),
    double() => DoubleCellValue(value),
    _ => TextCellValue('$value'),
  };

  /// Exports match reports to an Excel (.xlsx) file and opens the share dialog.
  /// With two programs, each has its own sheet.
  ///
  /// Throws [ArgumentError] if [matches] is empty.
  /// Throws [Exception] on sharing errors.
  static Future<void> exportToExcel(List<MatchReport> matches) async {
    if (matches.isEmpty) {
      throw ArgumentError('Cannot export an empty match list to Excel.');
    }

    try {
      final programs = _byProgram(matches);
      String sheetName(bool ftc) => programs.length == 1
          ? 'Matches'
          : (ftc ? 'FTC Matches' : 'FRC Matches');

      final excel = Excel.createExcel();
      // Rename the default sheet. Adding a second one left an empty sheet in
      // front, and a phone preview shows the first sheet.
      excel.rename(excel.getDefaultSheet()!, sheetName(programs.keys.first));

      programs.forEach((ftc, reports) {
        final Sheet sheet = excel[sheetName(ftc)];

        // Header
        sheet.appendRow(_headers(ftc).map((h) => TextCellValue(h)).toList());

        // Data rows
        for (final m in reports) {
          sheet.appendRow(_rowValues(m, ftc).map(_excelCell).toList());
        }
      });

      // Not save(): on the web that also downloads a "FlutterExcel.xlsx".
      final fileBytes = excel.encode();
      if (fileBytes == null) {
        throw Exception('Excel encoding returned null bytes.');
      }

      await _shareFile(
        Uint8List.fromList(fileBytes),
        name: 'sushiscout_export.xlsx',
        mimeType:
            'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
      );
    } on ArgumentError {
      rethrow;
    } catch (e) {
      throw Exception('Failed to export Excel: $e');
    }
  }

  // ---------------------------------------------------------------------------
  // PDF
  // ---------------------------------------------------------------------------

  /// Builds the PDF bytes for the given matches. With two programs, each has
  /// its own table.
  ///
  /// This function does no file or share IO. It loads the bundled Roboto font
  /// from the asset bundle, so a bundled file that is not a real TTF font
  /// makes this function throw. Exposed for tests.
  ///
  /// Throws [ArgumentError] if [matches] is empty.
  static Future<Uint8List> buildPdfBytes(List<MatchReport> matches) async {
    if (matches.isEmpty) {
      throw ArgumentError('Cannot export an empty match list to PDF.');
    }

    final programs = _byProgram(matches);

    final fontData = await rootBundle.load('assets/fonts/Roboto-Regular.ttf');
    final ttf = pw.Font.ttf(fontData);
    final pdf = pw.Document(theme: pw.ThemeData.withFont(base: ttf));

    pdf.addPage(
      pw.MultiPage(
        pageFormat: PdfPageFormat.a4.landscape,
        // About 20 columns fit on the page only with this margin and font.
        // With less room, a team number breaks over two or three lines.
        margin: const pw.EdgeInsets.all(24),
        // The default is 20, and an event can have more. A page holds at least
        // one report, so only a table that never ends can pass this limit.
        maxPages: matches.length + 2,
        build: (pw.Context context) {
          return [
            pw.Header(level: 0, child: pw.Text('SushiScout Match Reports')),
            for (final MapEntry(key: ftc, value: reports)
                in programs.entries) ...[
              if (programs.length > 1)
                pw.Header(level: 1, child: pw.Text(ftc ? 'FTC' : 'FRC')),
              _pdfTable(context, reports, ftc),
            ],
          ];
        },
      ),
    );

    return pdf.save();
  }

  static pw.Widget _pdfTable(
    pw.Context context,
    List<MatchReport> matches,
    bool ftc,
  ) {
    final headers = _headers(ftc);
    // The PDF table drops the free-text columns (Died Reason, Comments):
    // they are too wide for a fixed-width table row.
    const freeTextColumns = {'Died Reason', 'Comments'};
    final keepIdx = [
      for (var i = 0; i < headers.length; i++)
        if (!freeTextColumns.contains(headers[i])) i,
    ];
    final pdfHeaders = [for (final i in keepIdx) headers[i]];

    return pw.TableHelper.fromTextArray(
      context: context,
      cellPadding: const pw.EdgeInsets.all(3),
      cellStyle: const pw.TextStyle(fontSize: 8),
      headerStyle: pw.Theme.of(context).tableHeader.copyWith(fontSize: 8),
      // One word on each line, because the widest line of a column sets its
      // width.
      headerFormat: (_, header) => '$header'.replaceAll(' ', '\n'),
      data: <List<String>>[
        pdfHeaders,
        ...matches.map((m) {
          final row = _rowValues(m, ftc);
          // Keep only the columns that pdfHeaders kept.
          return [for (final i in keepIdx) '${row[i]}'];
        }),
      ],
    );
  }

  /// Exports match reports to a PDF file and opens the share dialog.
  ///
  /// Throws [ArgumentError] if [matches] is empty.
  /// Throws [Exception] on font-loading or sharing errors.
  static Future<void> exportToPdf(List<MatchReport> matches) async {
    if (matches.isEmpty) {
      throw ArgumentError('Cannot export an empty match list to PDF.');
    }

    try {
      await _shareFile(
        await buildPdfBytes(matches),
        name: 'sushiscout_export.pdf',
        mimeType: 'application/pdf',
      );
    } on ArgumentError {
      rethrow;
    } catch (e) {
      throw Exception('Failed to export PDF: $e');
    }
  }
}
