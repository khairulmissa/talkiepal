import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';

import '../services/homework_catalog.dart';
import 'therapist_patients_screen.dart';
import 'therapist_ui.dart';

enum _TaskStatus { assigned, inProgress, overdue, completed, completedLate, review }

class _TherapistTask {
  _TherapistTask(this.doc, this.childName, this.parentName, this.sessions,
      this.progressReady);
  final QueryDocumentSnapshot<Map<String, dynamic>> doc;
  final String childName;
  final String parentName;
  final List<QueryDocumentSnapshot<Map<String, dynamic>>> sessions;
  final bool progressReady;

  Map<String, dynamic> get data => doc.data();
  bool get modern => data['schemaVersion'] == 2;
  bool get oldLinked => doc.id ==
      "${data['therapistId']}_activity_${data['sound']}_${data['module']}" &&
      const [1, 2].contains(data['module']);
  String? get level => modern ? data['level']?.toString() :
      oldLinked ? 'special_sound' : null;
  String get topic => modern ? (data['topic'] ?? 'Practice').toString() :
      oldLinked ? "${data['module'] == 1 ? 'Sound' : 'Mini Challenge'} ${data['sound']}" :
      "${data['sound'] ?? 'Speech'} Sound · Module ${data['module'] ?? '—'}";
  String get label => HomeworkCatalog.levels[level] ?? 'Legacy module';
  String get instructions => (data['instructions'] ?? '').toString().trim();
  int get required => data['requiredSessions'] is num
      ? (data['requiredSessions'] as num).toInt().clamp(1, 50).toInt() : 1;
  int get score => data['targetScore'] is num
      ? (data['targetScore'] as num).toInt().clamp(0, 100).toInt() : 0;
  Timestamp? get assigned => data['assignedAt'] is Timestamp
      ? data['assignedAt'] as Timestamp : null;
  Timestamp? get due => data['dueAt'] is Timestamp ? data['dueAt'] as Timestamp : null;

  late final List<Map<String, dynamic>> attempts = _attempts();

  List<Map<String, dynamic>> _attempts() {
    final start = assigned;
    final targetLevel = level;
    if (!progressReady || start == null || targetLevel == null) return [];
    return sessions.map((s) => s.data()).where((s) {
      final finished = s['finishedAt'];
      return finished is Timestamp && finished.compareTo(start) >= 0 &&
          HomeworkCatalog.matches(targetLevel, topic, s);
    }).toList()..sort((a, b) =>
        (a['finishedAt'] as Timestamp).compareTo(b['finishedAt'] as Timestamp));
  }

  late final List<Map<String, dynamic>> qualifying = attempts.where((s) =>
      s['score'] is num && (s['score'] as num) >= score).toList();

  _TaskStatus status(DateTime now) {
    if (!progressReady || level == null || assigned == null) return _TaskStatus.review;
    final passed = qualifying;
    if (passed.length >= required) {
      final finished = passed[required - 1]['finishedAt'] as Timestamp;
      return due != null && finished.compareTo(due!) >= 0
          ? _TaskStatus.completedLate : _TaskStatus.completed;
    }
    if (due != null && !now.isBefore(due!.toDate())) return _TaskStatus.overdue;
    return attempts.isEmpty ? _TaskStatus.assigned : _TaskStatus.inProgress;
  }

  bool pending(DateTime now) => const {
    _TaskStatus.assigned, _TaskStatus.inProgress, _TaskStatus.overdue,
  }.contains(status(now));
}

class TherapistTaskReport {
  TherapistTaskReport._(this._tasks, this.incomplete);
  final List<_TherapistTask> _tasks;
  final bool incomplete;
  int get pendingCount {
    final now = DateTime.now();
    return _tasks.where((t) => t.pending(now)).length;
  }
  bool get hasUnverified => incomplete ||
      _tasks.any((t) => t.status(DateTime.now()) == _TaskStatus.review);
}

class _PatientTasks {
  const _PatientTasks(this.tasks, this.incomplete);
  final List<_TherapistTask> tasks;
  final bool incomplete;
}

/// Uses the existing authorized per-child collections, not a collection-group
/// query or a new database. One homework read and one bounded session read
/// per assigned child; no request per individual homework item.
abstract final class TherapistTasksRepository {
  static Future<TherapistTaskReport> load(String uid) async {
    final db = FirebaseFirestore.instance;
    const server = GetOptions(source: Source.server);
    if (FirebaseAuth.instance.currentUser?.uid != uid) {
      throw StateError('Please sign in again.');
    }
    final account = (await db.collection('users').doc(uid).get(server)).data();
    if (account == null || account['role'] != 'therapist' ||
        account['isActive'] != true || account['verificationStatus'] != 'verified' ||
        account['accountStatus'] == 'suspended') {
      throw StateError('A verified therapist account is required.');
    }
    final assignments = await db.collection('therapist_assignments')
        .where('therapistUid', isEqualTo: uid).get(server);
    final patients = <String, Map<String, dynamic>>{};
    for (final doc in assignments.docs) {
      final data = doc.data();
      final parent = data['parentUid'];
      final child = data['childId'];
      if (data['status'] != 'active' || parent is! String || child is! String ||
          parent.isEmpty || child.isEmpty || parent.contains('/') || child.contains('/')) continue;
      patients['$parent/$child'] = data;
    }
    final values = patients.values.toList();
    final tasks = <_TherapistTask>[];
    var incomplete = false;
    // Bound concurrent reads to avoid a burst for large patient lists.
    for (var i = 0; i < values.length; i += 5) {
      final batch = await Future.wait(values.skip(i).take(5).map((patient) =>
          _loadPatient(db, uid, patient)));
      for (final result in batch) {
        tasks.addAll(result.tasks);
        incomplete = incomplete || result.incomplete;
      }
      if (FirebaseAuth.instance.currentUser?.uid != uid) {
        throw StateError('Account changed. Please sign in again.');
      }
    }
    if (FirebaseAuth.instance.currentUser?.uid != uid) {
      throw StateError('Account changed. Please sign in again.');
    }
    tasks.sort((a, b) {
      final x = a.due;
      final y = b.due;
      if (x != null && y != null) return x.compareTo(y);
      if (x != null) return -1;
      if (y != null) return 1;
      return a.topic.compareTo(b.topic);
    });
    return TherapistTaskReport._(tasks, incomplete);
  }

  static Future<_PatientTasks> _loadPatient(
    FirebaseFirestore db, String uid, Map<String, dynamic> patient,
  ) async {
    const server = GetOptions(source: Source.server);
    final ref = db.collection('users').doc(patient['parentUid'] as String)
        .collection('children').doc(patient['childId'] as String);
    try {
      final child = (await ref.get(server)).data();
      if (child == null || (child['primaryTherapistId'] != uid &&
          child['assignedTherapistId'] != uid)) {
        return const _PatientTasks([], true);
      }
      final assignments = await ref.collection('moduleAssignments')
          .where('therapistId', isEqualTo: uid).get(server);
      final docs = assignments.docs.where((d) => d.data()['status'] == 'assigned').toList();
      if (docs.isEmpty) return const _PatientTasks([], false);
      final name = (child['name'] ?? patient['childName'] ?? 'Child').toString();
      final parentName = (patient['parentName'] ?? 'Parent').toString();
      Timestamp? earliest;
      for (final doc in docs) {
        final value = doc.data()['assignedAt'];
        if (value is Timestamp && (earliest == null || value.compareTo(earliest) < 0)) {
          earliest = value;
        }
      }
      List<QueryDocumentSnapshot<Map<String, dynamic>>> sessions = [];
      var ready = earliest != null;
      if (earliest != null) {
        try {
          sessions = (await ref.collection('practiceSessions')
              .where('finishedAt', isGreaterThanOrEqualTo: earliest).get(server)).docs;
        } on FirebaseException {
          ready = false;
        }
      }
      return _PatientTasks([
        for (final doc in docs) _TherapistTask(doc, name, parentName, sessions, ready),
      ], !ready);
    } on FirebaseException {
      return const _PatientTasks([], true);
    }
  }
}

class TherapistTasksScreen extends StatefulWidget {
  const TherapistTasksScreen({super.key});
  @override
  State<TherapistTasksScreen> createState() => _TherapistTasksScreenState();
}

class _TherapistTasksScreenState extends State<TherapistTasksScreen> {
  late Future<TherapistTaskReport> _report;
  final _search = TextEditingController();
  String _filter = 'Upcoming';
  String? _uid;

  @override
  void initState() {
    super.initState();
    _uid = FirebaseAuth.instance.currentUser?.uid;
    _report = _load();
  }

  Future<TherapistTaskReport> _load() async {
    final uid = _uid;
    if (uid == null || FirebaseAuth.instance.currentUser?.uid != uid) {
      throw StateError('Please sign in again.');
    }
    return TherapistTasksRepository.load(uid);
  }

  Future<void> _refresh() async {
    final next = _load();
    setState(() => _report = next);
    try { await next; } catch (_) { /* FutureBuilder shows the error. */ }
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  String _statusLabel(_TaskStatus status) => switch (status) {
    _TaskStatus.assigned => 'Assigned',
    _TaskStatus.inProgress => 'In progress',
    _TaskStatus.overdue => 'Overdue',
    _TaskStatus.completed => 'Completed',
    _TaskStatus.completedLate => 'Completed late',
    _TaskStatus.review => 'Needs review',
  };

  Color _statusColor(_TaskStatus status) => switch (status) {
    _TaskStatus.overdue => const Color(0xFFB44444),
    _TaskStatus.completed || _TaskStatus.completedLate => const Color(0xFF228363),
    _TaskStatus.review => const Color(0xFF9A641F),
    _ => TherapistColors.purple,
  };

  bool _matches(_TherapistTask task, DateTime now) {
    final status = task.status(now);
    final filterMatches = switch (_filter) {
      'Upcoming' => status == _TaskStatus.assigned || status == _TaskStatus.inProgress,
      'Overdue' => status == _TaskStatus.overdue,
      'Completed' => status == _TaskStatus.completed || status == _TaskStatus.completedLate,
      'Review' => status == _TaskStatus.review,
      _ => true,
    };
    final q = _search.text.trim().toLowerCase();
    return filterMatches && '${task.childName} ${task.parentName} ${task.topic} ${task.label}'
        .toLowerCase().contains(q);
  }

  String _due(_TherapistTask task) => task.due == null
      ? 'No due date' : 'Due ${HomeworkCatalog.formatDue(task.due!.toDate())} (MYT)';

  Future<void> _details(_TherapistTask task) async {
    await showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(task.topic),
      content: SingleChildScrollView(child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text('Child: ${task.childName}'),
          Text('Parent: ${task.parentName}'),
          Text('Level: ${task.label}'),
          Text('Status: ${_statusLabel(task.status(DateTime.now()))}'),
          Text(_due(task)),
          const SizedBox(height: 10),
          Text('Target: ${task.required} sessions · ${task.score}% minimum'),
          if (task.status(DateTime.now()) != _TaskStatus.review)
            Text('Qualifying sessions: ${task.qualifying.length}/${task.required}')
          else const Text('Completion cannot be verified for this assignment.'),
          const SizedBox(height: 12),
          const Text('Instructions', style: TextStyle(fontWeight: FontWeight.bold)),
          Text(task.instructions.isEmpty ? 'Complete the assigned activity.' : task.instructions),
        ],
      )),
      actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Close'))],
    ),
    );
  }

  Widget _tile(_TherapistTask task, DateTime now) {
    final status = task.status(now);
    final color = _statusColor(status);
    final review = status == _TaskStatus.review;
    return Card(
      elevation: 0, color: Colors.white, margin: const EdgeInsets.only(bottom: 12),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
      child: InkWell(
        borderRadius: BorderRadius.circular(18),
        onTap: () => _details(task),
        child: Padding(
          padding: const EdgeInsets.all(15),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              CircleAvatar(backgroundColor: const Color(0xFFF2E7FA),
                child: Icon(Icons.assignment_outlined, color: color)),
              const SizedBox(width: 11),
              Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(task.topic, style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 15)),
                Text('${task.childName} · ${task.label}', style: const TextStyle(color: TherapistColors.muted)),
                Text('Parent: ${task.parentName}', style: const TextStyle(color: TherapistColors.muted, fontSize: 12)),
              ])),
              const Icon(Icons.chevron_right, color: TherapistColors.purple),
            ]),
            const SizedBox(height: 10),
            Wrap(spacing: 8, runSpacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: [
              Container(padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                decoration: BoxDecoration(color: color.withAlpha(22), borderRadius: BorderRadius.circular(20)),
                child: Text(_statusLabel(status), style: TextStyle(color: color, fontWeight: FontWeight.w700, fontSize: 12))),
              Text(_due(task), style: const TextStyle(fontSize: 12, color: TherapistColors.muted)),
            ]),
            if (!review) ...[
              const SizedBox(height: 12),
              LinearProgressIndicator(value: (task.qualifying.length / task.required).clamp(0.0, 1.0).toDouble(),
                color: color, backgroundColor: const Color(0xFFF1E8F8)),
              const SizedBox(height: 6),
              Text('${task.qualifying.length}/${task.required} qualifying sessions · Target ${task.score}%',
                style: const TextStyle(fontSize: 12)),
            ],
          ]),
        ),
      ),
    );
  }

  Widget _stat(String number, String label, Color color) => Expanded(child: Column(children: [
    Text(number, style: TextStyle(color: color, fontSize: 21, fontWeight: FontWeight.w800)),
    Text(label, style: const TextStyle(fontSize: 11, color: TherapistColors.muted)),
  ]));

  @override
  Widget build(BuildContext context) {
    if (_uid == null || FirebaseAuth.instance.currentUser?.uid != _uid) {
      return const Scaffold(body: Center(child: Text('Please sign in again.')));
    }
    return Scaffold(
      backgroundColor: TherapistColors.background,
      appBar: AppBar(backgroundColor: TherapistColors.background,
        title: const Text('My Tasks', style: TextStyle(fontWeight: FontWeight.w800)),
        actions: [IconButton(onPressed: _refresh, tooltip: 'Refresh tasks', icon: const Icon(Icons.refresh))]),
      body: FutureBuilder<TherapistTaskReport>(
        future: _report,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return const Center(child: CircularProgressIndicator());
          }
          if (snapshot.hasError || !snapshot.hasData) {
            return Center(child: Padding(padding: const EdgeInsets.all(24),
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                const Text('Unable to load tasks. Check your connection and try again.'),
                TextButton.icon(onPressed: _refresh, icon: const Icon(Icons.refresh), label: const Text('Retry')),
              ])));
          }
          final report = snapshot.data!;
          final now = DateTime.now();
          final all = report._tasks;
          final visible = all.where((t) => _matches(t, now)).toList();
          final overdue = all.where((t) => t.status(now) == _TaskStatus.overdue).length;
          final complete = all.where((t) => const {_TaskStatus.completed, _TaskStatus.completedLate}.contains(t.status(now))).length;
          final suffix = report.incomplete ? '+' : '';
          return RefreshIndicator(onRefresh: _refresh, child: ListView(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
            children: [
              Container(padding: const EdgeInsets.all(18),
                decoration: BoxDecoration(color: const Color(0xFFF2E7FA), borderRadius: BorderRadius.circular(20)),
                child: const Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('Assigned homework', style: TextStyle(fontSize: 22, fontWeight: FontWeight.w800, color: TherapistColors.text)),
                  SizedBox(height: 6),
                  Text('Track practice goals and due dates for your patients.'),
                ])),
              const SizedBox(height: 12),
              TherapistCard(child: Row(children: [
                _stat('${report.pendingCount - overdue}$suffix', 'Upcoming', TherapistColors.purple),
                _stat('$overdue$suffix', 'Overdue', const Color(0xFFB44444)),
                _stat('$complete$suffix', 'Completed', const Color(0xFF228363)),
              ])),
              if (report.hasUnverified) const Padding(padding: EdgeInsets.only(top: 10),
                child: Text('Some assignments or progress could not be verified. Check Review or refresh.',
                  style: TextStyle(color: Color(0xFF9A641F), fontSize: 12))),
              const SizedBox(height: 16),
              TextField(controller: _search, onChanged: (_) => setState(() {}),
                decoration: InputDecoration(prefixIcon: const Icon(Icons.search), hintText: 'Search child or activity',
                  filled: true, fillColor: Colors.white,
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(16), borderSide: BorderSide.none))),
              const SizedBox(height: 10),
              Wrap(spacing: 7, runSpacing: 5, children: [
                for (final f in ['Upcoming', 'Overdue', 'Completed', 'Review', 'All'])
                  ChoiceChip(label: Text(f), selected: _filter == f, onSelected: (_) => setState(() => _filter = f)),
              ]),
              const SizedBox(height: 12),
              Text('${visible.length} ${visible.length == 1 ? 'task' : 'tasks'}',
                style: const TextStyle(fontWeight: FontWeight.w800)),
              const SizedBox(height: 10),
              if (visible.isEmpty) TherapistCard(child: Padding(padding: const EdgeInsets.all(14),
                child: Center(child: Text(all.isEmpty ? 'No homework assigned yet.' : 'No matching tasks.'))))
              else for (final task in visible) _tile(task, now),
            ],
          ));
        },
      ),
      bottomNavigationBar: SafeArea(child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 10),
        child: FilledButton.icon(
          style: FilledButton.styleFrom(backgroundColor: TherapistColors.purple, padding: const EdgeInsets.all(14)),
          onPressed: () async {
            await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const TherapistPatientsScreen()));
            if (mounted) await _refresh();
          },
          icon: const Icon(Icons.add),
          label: const Text('Assign homework · My patients'),
        ),
      )),
    );
  }
}
