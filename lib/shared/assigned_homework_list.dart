import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import '../services/homework_catalog.dart';
import '../services/study_content_service.dart';
import 'homework_practice_host.dart';

class _Homework {
  _Homework(this.doc) : data = doc.data();
  final QueryDocumentSnapshot<Map<String, dynamic>> doc;
  final Map<String, dynamic> data;
  bool get modern => data['schemaVersion'] == 2;
  bool get oldLinked => doc.id ==
      "${data['therapistId']}_activity_${data['sound']}_${data['module']}" &&
      const [1, 2].contains(data['module']);
  String? get level => modern ? data['level']?.toString() : oldLinked ? 'special_sound' : null;
  String get topic => modern ? (data['topic'] ?? 'Practice').toString()
      : oldLinked ? "${data['module'] == 1 ? 'Sound' : 'Mini Challenge'} ${data['sound']}"
      : "${data['sound']} Sound · Module ${data['module']}";
  String get label => HomeworkCatalog.levels[level] ?? 'Legacy module';
  int get requiredSessions => (data['requiredSessions'] as num?)?.toInt().clamp(1, 50).toInt() ?? 1;
  int get targetScore => (data['targetScore'] as num?)?.toInt().clamp(0, 100).toInt() ?? 0;
  Timestamp? get assignedAt => data['assignedAt'] is Timestamp ? data['assignedAt'] as Timestamp : null;
  Timestamp? get dueAt => data['dueAt'] is Timestamp ? data['dueAt'] as Timestamp : null;
  String get instructions => (data['instructions'] ?? '').toString().trim();
}

int _millis(Object? value) => value is Timestamp ? value.millisecondsSinceEpoch : 0;

class _HomeworkProgress {
  _HomeworkProgress(this.homework, List<QueryDocumentSnapshot<Map<String, dynamic>>> sessions, this.ready) {
    final h = homework;
    if (!ready || h.level == null || h.assignedAt == null) return;
    attempts = sessions.map((s) => s.data()).where((s) =>
        HomeworkCatalog.matches(h.level!, h.topic, s) &&
        _millis(s['finishedAt']) >= _millis(h.assignedAt)).toList()
      ..sort((a, b) => _millis(a['finishedAt']).compareTo(_millis(b['finishedAt'])));
    qualifying = attempts.where((s) => s['score'] is num &&
        (s['score'] as num) >= h.targetScore).toList();
  }
  final _Homework homework;
  final bool ready;
  List<Map<String, dynamic>> attempts = [];
  List<Map<String, dynamic>> qualifying = [];
  bool get completed => qualifying.length >= homework.requiredSessions;
  String get status {
    if (homework.level == null) return 'Legacy assignment — not linked';
    if (homework.assignedAt == null) return 'Saving assignment';
    if (!ready) return 'Checking progress';
    final due = homework.dueAt;
    if (completed) {
      if (due != null &&
          _millis(qualifying[homework.requiredSessions - 1]['finishedAt']) >= _millis(due)) {
        return 'Completed late';
      }
      return 'Completed';
    }
    if (due != null && !DateTime.now().isBefore(due.toDate())) return 'Overdue';
    return attempts.isEmpty ? 'Assigned' : 'In progress';
  }
  String get latestScore => attempts.isEmpty || attempts.last['score'] is! num
      ? '—' : '${(attempts.last['score'] as num).toInt()}/100';
}

class AssignedHomeworkList extends StatelessWidget {
  const AssignedHomeworkList({
    super.key,
    required this.childRef,
    required this.therapistId,
    this.allowPractice = false,
  });

  final DocumentReference<Map<String, dynamic>> childRef;
  final String therapistId;
  final bool allowPractice;

  Future<void> _launch(BuildContext context, _Homework h) async {
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (!allowPractice || uid == null || childRef.parent.parent?.id != uid || h.level == null) return;
    try {
      final child = await childRef.get();
      if (!child.exists) throw StateError('Child profile not found.');
      final latest = await h.doc.reference.get();
      if (!latest.exists || latest.data()?['status'] != 'assigned') {
        throw StateError('This assignment is no longer available.');
      }
      await StudyContentService.refreshMenus();
      final activity = HomeworkCatalog.find(h.level!, h.topic);
      if (activity == null) throw StateError('This topic is no longer in the learning menu.');
      if (!context.mounted || FirebaseAuth.instance.currentUser?.uid != uid) return;
      await Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (_) => HomeworkPracticeHost(
          parentUid: uid,
          childId: childRef.id,
          childName: (child.data()?['name'] ?? 'Child').toString(),
          activity: activity,
        ),
      ));
    } catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Unable to open homework: $e')));
    }
  }

  Future<void> _details(BuildContext context, _HomeworkProgress p) async {
    final h = p.homework;
    final due = h.dueAt;
    final canStart = allowPractice && h.level != null &&
        h.data['status'] == 'assigned' &&
        FirebaseAuth.instance.currentUser?.uid != null &&
        FirebaseAuth.instance.currentUser?.uid == childRef.parent.parent?.id;
    final start = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(h.topic),
        content: SingleChildScrollView(child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(h.label, style: const TextStyle(fontWeight: FontWeight.bold)),
            const SizedBox(height: 12),
            Text('Status: ${p.status}'),
            if (due != null) Text('Due: ${HomeworkCatalog.formatDue(due.toDate())} (MYT)'),
            Text('Required sessions: ${h.requiredSessions}'),
            Text('Minimum score: ${h.targetScore}/100 per session'),
            Text('Qualifying sessions: ${p.qualifying.length}/${h.requiredSessions}'),
            Text('Attempts: ${p.attempts.length}'),
            Text('Latest score: ${p.latestScore}'),
            const SizedBox(height: 12),
            const Text('Instructions', style: TextStyle(fontWeight: FontWeight.bold)),
            Text(h.instructions.isEmpty ? 'Complete the assigned activity.' : h.instructions),
          ],
        )),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('Close')),
          if (canStart)
            FilledButton.icon(
              onPressed: () => Navigator.pop(dialogContext, true),
              icon: const Icon(Icons.play_arrow),
              label: const Text('Start Practice'),
            ),
        ],
      ),
    );
    if (start == true && context.mounted) await _launch(context, h);
  }

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
      stream: childRef.collection('moduleAssignments')
          .where('therapistId', isEqualTo: therapistId).snapshots(),
      builder: (context, snapshot) {
        if (snapshot.hasError) return Text('Unable to load homework: ${snapshot.error}');
        if (!snapshot.hasData) return const Center(child: CircularProgressIndicator());
        final docs = snapshot.data!.docs.map(_Homework.new).toList()
          ..sort((a, b) => _millis(b.assignedAt).compareTo(_millis(a.assignedAt)));
        if (docs.isEmpty) return const Text('No homework assigned yet.');
        final timed = docs.where((h) => h.level != null && h.assignedAt != null).toList();
        if (timed.isEmpty) return _rows(docs, const [], false);
        return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
          stream: childRef.collection('practiceSessions')
              .where('finishedAt', isGreaterThanOrEqualTo: timed.last.assignedAt!).snapshots(),
          builder: (context, sessions) {
            if (sessions.hasError) {
              return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                const Text('Unable to verify practice completion.'),
                _rows(docs, const [], false),
              ]);
            }
            return _rows(docs, sessions.data?.docs ?? const [], sessions.hasData);
          },
        );
      },
    );
  }

  Widget _rows(
    List<_Homework> docs,
    List<QueryDocumentSnapshot<Map<String, dynamic>>> sessions,
    bool loaded,
  ) => Column(children: [
    for (final h in docs)
      Builder(builder: (context) {
        final p = _HomeworkProgress(h, sessions, loaded);
        final due = h.dueAt;
        return Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: Card(
            elevation: 0,
            color: const Color(0xFFF6F0FA),
            child: ListTile(
              leading: Icon(p.completed ? Icons.check_circle_outline : Icons.menu_book_outlined,
                  color: const Color(0xFF8154AA)),
              title: Text(h.topic, style: const TextStyle(fontWeight: FontWeight.bold)),
              subtitle: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('${h.label} · ${p.status}'),
                if (due != null) Text('Due: ${HomeworkCatalog.formatDue(due.toDate())}'),
                if (h.level != null && loaded) ...[
                  const SizedBox(height: 6),
                  LinearProgressIndicator(value: (p.qualifying.length / h.requiredSessions).clamp(0.0, 1.0).toDouble()),
                  const SizedBox(height: 4),
                  Text('${p.qualifying.length}/${h.requiredSessions} qualifying sessions · Target ${h.targetScore}%'),
                ],
              ]),
              trailing: Icon(allowPractice && h.level != null ? Icons.play_circle_outline : Icons.chevron_right),
              onTap: () => _details(context, p),
            ),
          ),
        );
      }),
  ]);
}
