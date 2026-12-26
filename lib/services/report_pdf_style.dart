import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

/// Shared visual language for the Parent, Therapist and Admin reports.
class ReportPdfStyle {
  static const purple = PdfColor.fromInt(0xFF8154AA);
  static const dark = PdfColor.fromInt(0xFF30243D);
  static const muted = PdfColor.fromInt(0xFF71687B);
  static const pale = PdfColor.fromInt(0xFFF4EDF8);
  static const line = PdfColor.fromInt(0xFFE8DDED);
  static const green = PdfColor.fromInt(0xFF2F8A66);
  static const amber = PdfColor.fromInt(0xFFAD6A18);
  static const yellow = PdfColor.fromInt(0xFFFFEFA8);

  // Reuse an existing TalkiePal logo if it is bundled. No new asset required.
  static Future<pw.MemoryImage?> loadLogo() async {
    for (final path in ['lib/assets/images/mylogo.png', 'assets/images/mylogo.png', 'images/mylogo.png']) {
      try {
        final bytes = await rootBundle.load(path);
        return pw.MemoryImage(bytes.buffer.asUint8List(
          bytes.offsetInBytes, bytes.lengthInBytes));
      } catch (_) {
        // The text wordmark is always available.
      }
    }
    return null;
  }

  static pw.Widget header(String category, {pw.MemoryImage? logo}) =>
      pw.Container(
        padding: const pw.EdgeInsets.only(bottom: 10),
        decoration: const pw.BoxDecoration(
          border: pw.Border(bottom: pw.BorderSide(color: purple, width: 1.4))),
        child: pw.Row(
          mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
          children: [
            pw.Row(children: [
              if (logo != null) ...[
                pw.Image(logo, width: 29, height: 29, fit: pw.BoxFit.contain),
                pw.SizedBox(width: 8),
              ],
              pw.Text('TalkiePal', style: pw.TextStyle(
                fontSize: 20, fontWeight: pw.FontWeight.bold, color: purple)),
            ]),
            pw.Text(category, style: pw.TextStyle(
              fontSize: 9, fontWeight: pw.FontWeight.bold, color: muted)),
          ],
        ),
      );

  static pw.Widget footer(pw.Context context, String note) => pw.Container(
    padding: const pw.EdgeInsets.only(top: 8),
    decoration: const pw.BoxDecoration(
      border: pw.Border(top: pw.BorderSide(color: line))),
    child: pw.Row(mainAxisAlignment: pw.MainAxisAlignment.spaceBetween, children: [
      pw.Expanded(child: pw.Text(note,
        style: const pw.TextStyle(fontSize: 8, color: muted))),
      pw.SizedBox(width: 8),
      pw.Text('Page ${context.pageNumber} of ${context.pagesCount}',
        style: const pw.TextStyle(fontSize: 8, color: muted)),
    ]),
  );

  static pw.Widget hero({
    required String title,
    required String period,
    required String generated,
  }) => pw.Container(
    width: double.infinity,
    margin: const pw.EdgeInsets.only(top: 13, bottom: 5),
    padding: const pw.EdgeInsets.all(16),
    decoration: pw.BoxDecoration(
      color: dark, borderRadius: pw.BorderRadius.circular(11)),
    child: pw.Column(crossAxisAlignment: pw.CrossAxisAlignment.start, children: [
      pw.Container(
        width: 36, height: 4,
        decoration: pw.BoxDecoration(color: yellow,
          borderRadius: pw.BorderRadius.circular(2))),
      pw.SizedBox(height: 10),
      pw.Text(title, style: pw.TextStyle(
        color: PdfColors.white, fontSize: 23, fontWeight: pw.FontWeight.bold)),
      pw.SizedBox(height: 9),
      pw.Text('Report period: $period',
        style: pw.TextStyle(color: yellow, fontSize: 11,
          fontWeight: pw.FontWeight.bold)),
      pw.SizedBox(height: 4),
      pw.Text('Generated: $generated', style: const pw.TextStyle(
        color: PdfColors.white, fontSize: 9)),
    ]),
  );

  static pw.Widget section(String title) => pw.Container(
    margin: const pw.EdgeInsets.only(top: 15, bottom: 8),
    padding: const pw.EdgeInsets.only(bottom: 6),
    decoration: const pw.BoxDecoration(
      border: pw.Border(bottom: pw.BorderSide(color: line))),
    child: pw.Row(children: [
      pw.Container(width: 4, height: 16, color: purple),
      pw.SizedBox(width: 7),
      pw.Expanded(child: pw.Text(title, style: pw.TextStyle(
        fontSize: 13, color: dark, fontWeight: pw.FontWeight.bold))),
    ]),
  );

  static pw.Widget metric(String label, String value) => pw.Expanded(
    child: pw.Container(
      margin: const pw.EdgeInsets.only(right: 6),
      padding: const pw.EdgeInsets.all(10),
      decoration: pw.BoxDecoration(
        color: pale,
        border: pw.Border.all(color: line),
        borderRadius: pw.BorderRadius.circular(8)),
      child: pw.Column(crossAxisAlignment: pw.CrossAxisAlignment.start, children: [
        pw.Text(label, style: const pw.TextStyle(fontSize: 9, color: muted)),
        pw.SizedBox(height: 6),
        pw.Text(value, style: pw.TextStyle(
          fontSize: 17, fontWeight: pw.FontWeight.bold, color: purple)),
      ]),
    ),
  );

  static PdfColor scoreColor(num score) =>
      score >= 85 ? green : (score < 70 ? amber : purple);

  static pw.Widget scoreBar(String title, num score, {String? detail}) {
    final safe = score.toDouble().clamp(0.0, 100.0).toDouble();
    final color = scoreColor(safe);
    // Fixed width is within A4's printable area with the shared margins.
    return pw.Padding(
      padding: const pw.EdgeInsets.only(bottom: 9),
      child: pw.Column(crossAxisAlignment: pw.CrossAxisAlignment.start, children: [
        pw.Row(children: [
          pw.Expanded(child: pw.Text(title,
            style: const pw.TextStyle(fontSize: 10, color: dark))),
          pw.SizedBox(width: 8),
          pw.Text('${safe.toStringAsFixed(0)}/100', style: pw.TextStyle(
            color: color, fontSize: 10, fontWeight: pw.FontWeight.bold)),
        ]),
        pw.SizedBox(height: 4),
        pw.Stack(children: [
          pw.Container(width: 440, height: 7,
            decoration: pw.BoxDecoration(color: line,
              borderRadius: pw.BorderRadius.circular(4))),
          pw.Container(width: 440 * safe / 100, height: 7,
            decoration: pw.BoxDecoration(color: color,
              borderRadius: pw.BorderRadius.circular(4))),
        ]),
        if (detail != null) ...[
          pw.SizedBox(height: 3),
          pw.Text(detail, style: const pw.TextStyle(fontSize: 8, color: muted)),
        ],
      ]),
    );
  }

  /// Chronological score chart; bars share a 0–100 scale.
  static pw.Widget trend(List<num> selectedScores) {
    if (selectedScores.length < 2) {
      return callout('Not enough data', 'At least two scored sessions are needed for a trend.');
    }
    final points = selectedScores.reversed.take(12).toList().reversed.toList();
    const graphHeight = 92.0;
    return pw.Container(
      padding: const pw.EdgeInsets.all(12),
      decoration: pw.BoxDecoration(
        border: pw.Border.all(color: line),
        borderRadius: pw.BorderRadius.circular(8)),
      child: pw.Column(crossAxisAlignment: pw.CrossAxisAlignment.start, children: [
        pw.Text('Latest ${points.length} scored activities', style: pw.TextStyle(
          fontSize: 10, fontWeight: pw.FontWeight.bold, color: dark)),
        pw.SizedBox(height: 4),
        pw.Text('Oldest to newest  |  Score out of 100',
          style: const pw.TextStyle(fontSize: 8, color: muted)),
        pw.SizedBox(height: 8),
        pw.SizedBox(height: graphHeight + 25, child: pw.Row(
          crossAxisAlignment: pw.CrossAxisAlignment.end,
          children: [
            for (var i = 0; i < points.length; i++)
              pw.Expanded(child: pw.Column(
                mainAxisAlignment: pw.MainAxisAlignment.end, children: [
                pw.Text(points[i].toStringAsFixed(0),
                  style: const pw.TextStyle(fontSize: 8, color: dark)),
                pw.SizedBox(height: 3),
                pw.Container(
                  width: 19,
                  height: math.max(0.0, graphHeight * points[i].clamp(0, 100) / 100),
                  decoration: pw.BoxDecoration(
                    color: scoreColor(points[i]),
                    borderRadius: pw.BorderRadius.circular(3))),
                pw.SizedBox(height: 3),
                pw.Text('${i + 1}', style: const pw.TextStyle(fontSize: 8, color: muted)),
              ])),
          ],
        )),
        pw.SizedBox(height: 8),
        pw.Text('Score bands: 85+ high  |  70–84 mid  |  below 70 low',
          style: const pw.TextStyle(fontSize: 8, color: muted)),
      ]),
    );
  }

  static pw.Widget callout(String title, String body) => pw.Container(
    width: double.infinity,
    padding: const pw.EdgeInsets.all(11),
    margin: const pw.EdgeInsets.only(bottom: 5),
    decoration: pw.BoxDecoration(color: pale, borderRadius: pw.BorderRadius.circular(7)),
    child: pw.Column(crossAxisAlignment: pw.CrossAxisAlignment.start, children: [
      pw.Text(title, style: pw.TextStyle(
        fontSize: 10, color: purple, fontWeight: pw.FontWeight.bold)),
      pw.SizedBox(height: 4),
      pw.Text(body, style: const pw.TextStyle(fontSize: 10, color: dark, lineSpacing: 2)),
    ]),
  );

  /// A spanning table so long record lists can flow across pages.
  static pw.Widget table(List<String> headers, List<List<String>> rows) {
    return pw.TableHelper.fromTextArray(
      headers: headers,
      data: rows,
      columnWidths: headers.length == 2
          ? const {0: pw.FlexColumnWidth(4), 1: pw.FlexColumnWidth(1)}
          : {
              for (var i = 0; i < headers.length; i++)
                i: pw.FlexColumnWidth(i == 1 ? 3.0 : 1.0),
            },
      headerAlignment: pw.Alignment.centerLeft,
      headerDecoration: const pw.BoxDecoration(color: purple),
      headerStyle: pw.TextStyle(
        fontWeight: pw.FontWeight.bold, color: PdfColors.white, fontSize: 10),
      cellStyle: const pw.TextStyle(fontSize: 9, color: dark),
      cellPadding: const pw.EdgeInsets.symmetric(horizontal: 7, vertical: 6),
      oddRowDecoration: const pw.BoxDecoration(color: pale),
      border: pw.TableBorder.all(color: line, width: .5),
    );
  }
}
