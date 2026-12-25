import 'package:flutter/material.dart';
import '../services/homework_catalog.dart';

class HomeworkDraft {
  const HomeworkDraft({
    required this.activity,
    required this.instructions,
    required this.dueAt,
    required this.requiredSessions,
    required this.targetScore,
  });
  final HomeworkActivity activity;
  final String instructions;
  final DateTime dueAt;
  final int requiredSessions;
  final int targetScore;
}

class HomeworkAssignmentDialog extends StatefulWidget {
  const HomeworkAssignmentDialog({super.key, required this.activities});
  final List<HomeworkActivity> activities;

  @override
  State<HomeworkAssignmentDialog> createState() => _HomeworkAssignmentDialogState();
}

class _HomeworkAssignmentDialogState extends State<HomeworkAssignmentDialog> {
  final _form = GlobalKey<FormState>();
  final _instructions = TextEditingController();
  final _sessions = TextEditingController(text: '3');
  final _score = TextEditingController(text: '80');
  String _level = 'beginner';
  HomeworkActivity? _activity;
  late DateTime _due = HomeworkCatalog.today().add(const Duration(days: 7));

  @override
  void dispose() {
    _instructions.dispose();
    _sessions.dispose();
    _score.dispose();
    super.dispose();
  }

  String? _validateNumber(String? text, int min, int max) {
    final n = int.tryParse(text ?? '');
    return n == null || n < min || n > max ? 'Enter a number from $min to $max.' : null;
  }

  Future<void> _chooseDate() async {
    final today = HomeworkCatalog.today();
    final date = await showDatePicker(
      context: context,
      initialDate: _due.isBefore(today) ? today : _due,
      firstDate: today,
      lastDate: DateTime(today.year + 1, today.month, today.day),
      helpText: 'Homework due date (MYT)',
    );
    if (mounted && date != null) setState(() => _due = date);
  }

  @override
  Widget build(BuildContext context) {
    final activities = widget.activities.where((a) => a.level == _level).toList();
    return AlertDialog(
      title: const Text('Assign Homework'),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Form(
            key: _form,
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              DropdownButtonFormField<String>(
                initialValue: _level,
                isExpanded: true,
                decoration: const InputDecoration(labelText: 'Learning level'),
                items: [
                  for (final e in HomeworkCatalog.levels.entries)
                    DropdownMenuItem(value: e.key, child: Text(e.value)),
                ],
                onChanged: (v) {
                  if (v == null) return;
                  setState(() {
                    _level = v;
                    _activity = null;
                  });
                },
              ),
              const SizedBox(height: 12),
              DropdownButtonFormField<HomeworkActivity>(
                key: ValueKey(_level),
                initialValue: _activity,
                isExpanded: true,
                decoration: const InputDecoration(labelText: 'Topic or game'),
                items: [
                  for (final a in activities)
                    DropdownMenuItem(value: a, child: Text(a.topic, overflow: TextOverflow.ellipsis)),
                ],
                onChanged: (v) => setState(() => _activity = v),
                validator: (v) => v == null ? 'Choose an activity.' : null,
              ),
              const SizedBox(height: 12),
              TextFormField(
                controller: _instructions,
                maxLength: 2000,
                maxLines: 3,
                decoration: const InputDecoration(labelText: 'Instructions (optional)'),
              ),
              OutlinedButton.icon(
                onPressed: _chooseDate,
                icon: const Icon(Icons.calendar_month),
                label: Text('Due: ${HomeworkCatalog.formatDue(HomeworkCatalog.dueBoundary(_due))} (MYT)'),
              ),
              const SizedBox(height: 12),
              TextFormField(
                controller: _sessions,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(labelText: 'Required qualifying sessions (1–50)'),
                validator: (v) => _validateNumber(v, 1, 50),
              ),
              const SizedBox(height: 12),
              TextFormField(
                controller: _score,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(labelText: 'Minimum score per session (0–100)'),
                validator: (v) => _validateNumber(v, 0, 100),
              ),
              const SizedBox(height: 8),
              const Text('Reassigning the same activity starts a new tracking period.'),
            ]),
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        FilledButton(
          onPressed: () {
            if (!_form.currentState!.validate() || _activity == null) return;
            Navigator.pop(context, HomeworkDraft(
              activity: _activity!,
              instructions: _instructions.text.trim(),
              dueAt: HomeworkCatalog.dueBoundary(_due),
              requiredSessions: int.parse(_sessions.text),
              targetScore: int.parse(_score.text),
            ));
          },
          child: const Text('Assign'),
        ),
      ],
    );
  }
}
