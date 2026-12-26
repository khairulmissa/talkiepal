import 'dart:convert';
import 'dart:typed_data';
import 'dart:math' as math;

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:printing/printing.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:talkiepal/parent/widgets/parent_ui.dart';
import 'package:talkiepal/services/parent_report.dart';
import 'package:talkiepal/services/progress_store.dart';
import 'package:talkiepal/services/report_period.dart';
import 'package:talkiepal/services/report_pdf_style.dart';

/// Parent-facing therapist feedback. The parent reads only their own child.
class TherapistProgressReport extends StatelessWidget {
  final String childId;
  const TherapistProgressReport({super.key, required this.childId});

  @override
  Widget build(BuildContext context) {
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid == null) return const SizedBox.shrink();
    final feedback = FirebaseFirestore.instance
        .collection('users').doc(uid).collection('children').doc(childId)
        .collection('therapistFeedback');
    return ParentCard(
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Row(children: [
          Icon(Icons.chat_bubble_outline_rounded, color: ParentColors.purple),
          SizedBox(width: 8),
          Text('Progress Report', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: ParentColors.ink)),
        ]),
        const SizedBox(height: 12),
        StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
          stream: feedback.snapshots(),
          builder: (context, snapshot) {
            if (snapshot.hasError) return const Text('Unable to load therapist comments.');
            if (!snapshot.hasData) return const Center(child: CircularProgressIndicator());
            final docs = snapshot.data!.docs.toList()
              ..sort((a, b) => _feedbackDate(b.data()).compareTo(_feedbackDate(a.data())));
            if (docs.isEmpty) return const Text('No therapist comments yet.', style: TextStyle(color: ParentColors.soft));
            final visible = docs.take(3).toList();
            return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              for (var i = 0; i < visible.length; i++) ...[
                _feedbackEntry(visible[i].data()),
                if (i < visible.length - 1) const Divider(),
              ],
              if (docs.length > 3)
                TextButton(
                  onPressed: () => showModalBottomSheet<void>(
                    context: context,
                    isScrollControlled: true,
                    builder: (_) => SafeArea(child: Padding(
                      padding: const EdgeInsets.all(20),
                      child: ListView(shrinkWrap: true, children: [
                        const Text('All Therapist Comments', style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold)),
                        const SizedBox(height: 16),
                        for (final doc in docs) ...[_feedbackEntry(doc.data()), const Divider()],
                      ]),
                    )),
                  ),
                  child: const Text('View all comments'),
                ),
            ]);
          },
        ),
      ]),
    );
  }

  Widget _feedbackEntry(Map<String, dynamic> data) {
    final date = _feedbackDate(data);
    final name = (data['therapistName'] ?? 'Therapist').toString();
    final observation = (data['observation'] ?? data['comment'] ?? '').toString();
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(name, style: const TextStyle(fontWeight: FontWeight.w800, color: ParentColors.ink)),
        if (date.year > 1970)
          Text('${date.day}/${date.month}/${date.year}', style: const TextStyle(fontSize: 11, color: ParentColors.soft)),
        if (observation.isNotEmpty)
          Padding(padding: const EdgeInsets.only(top: 6), child: Text(observation)),
      ]),
    );
  }
}

DateTime _feedbackDate(Map<String, dynamic> data) {
  final value = data['createdAt'];
  if (value is Timestamp) return value.toDate();
  if (value is DateTime) return value;
  return DateTime.fromMillisecondsSinceEpoch(0);
}

const _purple = PdfColor.fromInt(0xFF8154AA);
const _muted = PdfColor.fromInt(0xFF71687B);
const _pale = PdfColor.fromInt(0xFFF4EDF8);

String _datePdf(DateTime d) => ReportPeriod.formatInstant(d);
String _field(Map<String, dynamic> data, String name, [String fallback = 'Not recorded']) {
  final text = (data[name] ?? '').toString().trim();
  return text.isEmpty ? fallback : text;
}

Uint8List? _childPhotoBytes(Map<String, dynamic> childData) {
  final raw = childData['photoBase64'] ?? childData['base64Photo'];
  if (raw is! String || raw.trim().isEmpty) return null;
  try {
    final encoded = raw.contains(',') ? raw.split(',').last : raw;
    return base64Decode(encoded.replaceAll(RegExp(r'\s'), ''));
  } catch (_) {
    return null;
  }
}

pw.Widget _section(String title) => ReportPdfStyle.section(title);
pw.Widget _metric(String label, String value) => ReportPdfStyle.metric(label, value);
pw.Widget _scoreBar(String label, int score, {String? detail}) =>
    ReportPdfStyle.scoreBar(label, score, detail: detail);
pw.Widget _trendChart(List<SessionRecord> ordered) =>
    ReportPdfStyle.trend(ordered.map((s) => s.score).toList());

/// Drop-in replacement for the existing report generator.
/// All metrics are calculated from the selected child's ParentReport.
Future<void> generateChildProgressPdf({
  required String childId,
  required String childName,
  required String? targetSound,
  required ParentReport report,
  ReportPeriod? period,
}) async {
  final uid = FirebaseAuth.instance.currentUser?.uid;
  if (uid == null) throw StateError('Please sign in first.');

  final childRef = FirebaseFirestore.instance
      .collection('users').doc(uid).collection('children').doc(childId);
  // A missing period preserves the original dashboard-report API.
  // The new picker always supplies a period, including All Time.
  final selectedPeriod = period ?? const ReportPeriod.all();
  final childDoc = await childRef.get();
  if (!childDoc.exists) throw StateError('Child profile not found.');
  final childData = childDoc.data() ?? <String, dynamic>{};
  final feedbackSnapshot = await selectedPeriod.apply(
    childRef.collection('therapistFeedback'), 'createdAt').get();
  final feedback = feedbackSnapshot.docs.toList()
    ..sort((a, b) => _feedbackDate(b.data()).compareTo(_feedbackDate(a.data())));

  final List<SessionRecord> sessions;
  if (period == null) {
    sessions = report.sessions.toList();
  } else {
    final practice = await selectedPeriod.apply(
      childRef.collection('practiceSessions'), 'finishedAt').get();
    sessions = practice.docs.map((d) => SessionRecord.fromMap(d.data())).toList();
  }
  sessions.sort((a, b) => a.finishedAt.compareTo(b.finishedAt));
  final periodLabel = period?.label ?? 'Available dashboard records';
  if (FirebaseAuth.instance.currentUser?.uid != uid) {
    throw StateError('Your sign-in changed. Please try again.');
  }
  final scores = sessions.map((s) => s.score).toList();
  final total = sessions.length;
  final average = total == 0 ? null : scores.reduce((a, b) => a + b) / total;
  final highest = total == 0 ? null : scores.reduce(math.max);
  final lowest = total == 0 ? null : scores.reduce(math.min);
  final practiceMinutes = sessions.fold(Duration.zero, (total, s) => total + s.time).inMinutes;
  final gameCount = sessions.where((s) => s.isGame).length;
  final speakingCount = total - gameCount;
  final target = ParentReport(sessions).targetSound(targetSound);
  final activeDays = sessions.map((s) => _datePdf(s.finishedAt)).toSet().length;
  final now = DateTime.now();

  // Compare the average of the earliest and latest 3 sessions only when
  // there are enough records. Avoid making clinical claims from small samples.
  double? trendDifference;
  if (total >= 6) {
    final first = sessions.take(3).map((s) => s.score).reduce((a, b) => a + b) / 3;
    final last = sessions.skip(total - 3).map((s) => s.score).reduce((a, b) => a + b) / 3;
    trendDifference = last - first;
  }

  final weakest = total == 0 ? null : (sessions.toList()..sort((a, b) => a.score.compareTo(b.score))).first;
  final strongest = total == 0 ? null : (sessions.toList()..sort((a, b) => b.score.compareTo(a.score))).first;
  // Prefer the latest private Supabase photo. Fall back to legacy Firestore Base64.
  Uint8List? photoBytes;
  final childPhotoPath = (childData['childPhotoPath'] ?? '').toString().trim();
  if (childPhotoPath.isNotEmpty) {
    try {
      // Supabase storage policies restrict this download to the signed-in parent.
      photoBytes = await Supabase.instance.client.storage
          .from('child-photos')
          .download(childPhotoPath);
    } catch (e) {
      debugPrint('[Progress PDF] Unable to download child photo: $e');
    }
  }
  photoBytes ??= _childPhotoBytes(childData);
  pw.MemoryImage? childPhoto;
  if (photoBytes != null) {
    try {
      childPhoto = pw.MemoryImage(photoBytes);
    } catch (e) {
      debugPrint('[Progress PDF] Unable to decode child photo: $e');
      childPhoto = null;
    }
  }
  final goalsRaw = childData['therapyGoals'];
  final goals = goalsRaw is List ? goalsRaw.map((e) => e.toString()).where((e) => e.trim().isNotEmpty).toList() : <String>[];

  final summary = total == 0
      ? 'No practice or game sessions recorded for this report period. An overall performance evaluation is not yet available.'
      : '$childName completed $total recorded practice sessions, with an average activity score of ${average!.toStringAsFixed(1)}/100. '
        'The highest score was $highest/100 and the lowest was $lowest/100. '
        '${total < 6 ? 'More sessions are needed to assess a reliable progress trend.' : 'The difference between the latest three and earliest three session averages is ${trendDifference! >= 0 ? '+' : ''}${trendDifference.toStringAsFixed(1)} points.'}';

  final followUp = total == 0
      ? 'Begin structured practice and record several sessions before reviewing progress.'
      : 'Review the lower-scoring activity (${weakest!.topic}, ${weakest.score}/100), repeat the target sound in different words, and observe consistency with and without prompts. '
        'Compare scores after further sessions and document direct clinical observations separately.';

  final logo = await ReportPdfStyle.loadLogo();
  final document = pw.Document();
  document.addPage(pw.MultiPage(
    pageFormat: PdfPageFormat.a4,
    margin: const pw.EdgeInsets.fromLTRB(38, 40, 38, 42),
    header: (_) => ReportPdfStyle.header('PARENT REPORT', logo: logo),
    footer: (context) => ReportPdfStyle.footer(context,
      'Confidential  |  Practice analytics, not a clinical diagnosis'),
    build: (_) => [
      ReportPdfStyle.hero(
        title: 'Child Progress Report',
        period: periodLabel,
        generated: '${_datePdf(now)} (MYT)',
      ),
      _section('01  Child Profile'),
      pw.Container(
        width: double.infinity,
        padding: const pw.EdgeInsets.all(13),
        decoration: pw.BoxDecoration(color: _pale, borderRadius: pw.BorderRadius.circular(9)),
        child: pw.Row(crossAxisAlignment: pw.CrossAxisAlignment.start, children: [
          if (childPhoto != null) ...[
            pw.Container(
              width: 78,
              height: 78,
              decoration: pw.BoxDecoration(
                color: PdfColors.white,
                borderRadius: pw.BorderRadius.circular(9),
              ),
              child: pw.ClipRRect(
                horizontalRadius: 9,
                verticalRadius: 9,
                child: pw.Image(childPhoto, fit: pw.BoxFit.cover),
              ),
            ),
            pw.SizedBox(width: 13),
          ],
          pw.Expanded(child: pw.Column(crossAxisAlignment: pw.CrossAxisAlignment.start, children: [
            pw.Text(childName, style: pw.TextStyle(fontSize: 15, fontWeight: pw.FontWeight.bold, color: _purple)),
            pw.SizedBox(height: 5),
            pw.Text('Age: ${_field(childData, 'age')}'),
            pw.Text('Gender: ${_field(childData, 'gender')}'),
            pw.Text('Target sound: ${targetSound == null || targetSound.trim().isEmpty ? 'Not specified' : targetSound}'),
            pw.Text('Speech concern: ${_field(childData, 'speechConcern')}'),
            if (goals.isNotEmpty) pw.Text('Therapy goals: ${goals.join('; ')}'),
          ])),
        ]),
      ),
      _section('02  Performance Overview'),
      pw.Row(children: [
        _metric('Completed sessions', '$total'),
        _metric('Average score', average == null ? 'N/A' : '${average.toStringAsFixed(1)}/100'),
        _metric('Practice time', '$practiceMinutes min'),
      ]),
      pw.SizedBox(height: 8),
      pw.Row(children: [
        _metric('Highest score', highest == null ? 'N/A' : '$highest/100'),
        _metric('Lowest score', lowest == null ? 'N/A' : '$lowest/100'),
        _metric('Games / other', '$gameCount / $speakingCount'),
      ]),
      _section('03  Overall Evaluation Summary'),
      ReportPdfStyle.callout('Progress summary', summary),
      pw.SizedBox(height: 8),
      pw.Text('Selected records: $total sessions, $practiceMinutes minutes, $activeDays active days.',
          style: const pw.TextStyle(fontSize: 10, color: _muted)),
      if (target != null) ...[
        _section('04  Target Sound Progress'),
        pw.Text('Target /${target.sound}/ - ${target.sessions} recorded sessions', style: const pw.TextStyle(fontSize: 10)),
        pw.SizedBox(height: 8),
        if (target.latest != null)
          _scoreBar('Latest target sound score', target.latest!)
        else
          pw.Text('No target-sound score recorded yet.'),
      ],
      _section('05  Practice Score Trend'),
      _trendChart(sessions),
      _section('06  Activity Performance Comparison'),
      if (sessions.isEmpty) pw.Text('No recorded activity scores.')
      else ...[
        pw.Text('Latest 8 activities (ordered by date)', style: const pw.TextStyle(fontSize: 9, color: _muted)),
        pw.SizedBox(height: 9),
        for (final s in sessions.reversed.take(8).toList().reversed)
          _scoreBar('${s.topic} - ${s.level}', s.score, detail: _datePdf(s.finishedAt)),
      ],
      _section('07  Strengths & Areas for Review'),
      if (strongest != null) ...[
        pw.Text('Highest recorded activity: ${strongest.topic} (${strongest.score}/100)', style: const pw.TextStyle(fontSize: 10)),
        pw.SizedBox(height: 5),
        pw.Text('Lowest recorded activity: ${weakest!.topic} (${weakest.score}/100)', style: const pw.TextStyle(fontSize: 10)),
      ] else pw.Text('Not enough practice data to identify strengths or focus areas.'),
      _section('08  Suggested Next Session Focus'),
      ReportPdfStyle.callout('Practice focus', followUp),
      _section('09  Recent Practice Records'),
      if (sessions.length > 20) pw.Text('Showing the latest 20 of $total selected sessions; totals include all selected sessions.'),
      if (sessions.isEmpty) pw.Text('No completed sessions in this report period.'),
      if (sessions.isNotEmpty)
        ReportPdfStyle.table(
          ['Date (MYT)', 'Activity', 'Score', 'Time'],
          [for (final s in sessions.reversed.take(20)) [
            _datePdf(s.finishedAt), '${s.level} - ${s.topic}',
            '${s.score}/100', '${s.time.inMinutes} min',
          ]],
        ),
      _section('10  Therapist Feedback'),
      if (feedback.isEmpty) pw.Text('No therapist comments in this report period.'),
      for (final doc in feedback) ...[
        pw.Container(
          width: double.infinity,
          padding: const pw.EdgeInsets.all(10),
          margin: const pw.EdgeInsets.only(bottom: 9),
          decoration: pw.BoxDecoration(color: _pale, borderRadius: pw.BorderRadius.circular(7)),
          child: pw.Column(crossAxisAlignment: pw.CrossAxisAlignment.start, children: [
            pw.Text('${_field(doc.data(), 'therapistName', 'Therapist')}  |  ${_feedbackDate(doc.data()).year > 1970 ? _datePdf(_feedbackDate(doc.data())) : 'Date unavailable'}',
                style: pw.TextStyle(fontSize: 10, fontWeight: pw.FontWeight.bold, color: _purple)),
            pw.SizedBox(height: 4),
            pw.Text((doc.data()['observation'] ?? doc.data()['comment'] ?? '').toString(), style: const pw.TextStyle(fontSize: 10)),
          ]),
        ),
      ],
      pw.SizedBox(height: 15),
      pw.Text('Interpretation note: Activity scores reflect app performance and may be affected by device, noise, attention, task difficulty and speech recognition. A qualified therapist must evaluate speech and language clinically.',
          style: const pw.TextStyle(fontSize: 8.5, color: _muted)),
    ],
  ));

  if (FirebaseAuth.instance.currentUser?.uid != uid) {
    throw StateError('Your sign-in changed. Please try again.');
  }
  await Printing.layoutPdf(
    onLayout: (_) async => document.save(),
    name: 'TalkiePal_${childName.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_')}_Parent_Progress_Report.pdf',
  );
}
