import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';

import '../parent/parent_book_appointment_screen.dart';
import '../services/appointment_service.dart';

/// Shared appointment management for parents and therapists.
class AppointmentHistoryScreen extends StatefulWidget {
  const AppointmentHistoryScreen({super.key, required this.therapist});

  final bool therapist;

  @override
  State<AppointmentHistoryScreen> createState() => _AppointmentHistoryScreenState();
}

class _AppointmentHistoryScreenState extends State<AppointmentHistoryScreen> {
  static const _purple = Color(0xFF8154AA);
  static const _background = Color(0xFFFFFBF4);
  String _filter = 'All';
  String? _busyId;
  String? _streamUid;
  Stream<QuerySnapshot<Map<String, dynamic>>>? _stream;
  late final Timer _clock;
  DateTime _now = DateTime.now();

  @override
  void initState() {
    super.initState();
    _clock = Timer.periodic(const Duration(seconds: 15), (_) {
      if (mounted) setState(() => _now = DateTime.now());
    });
  }

  @override
  void dispose() {
    _clock.cancel();
    super.dispose();
  }

  DateTime? _time(dynamic value) => value is Timestamp ? value.toDate() : null;

  bool _active(Map<String, dynamic> data) =>
      ['booked', 'confirmed'].contains(data['status']);

  bool _editable(Map<String, dynamic> data) {
    final start = _time(data['startAt']);
    return _active(data) && start != null &&
        start.isAfter(_now) && data['activeCallId'] == null;
  }

  String _status(Map<String, dynamic> data) {
    final status = data['status'];
    if (status == 'cancelled') return 'Cancelled';
    if (status == 'rescheduled') return 'Rescheduled';
    if (status == 'completed') return 'Completed';
    if (status == 'missed') return 'Missed';
    if (!_active(data)) return 'Unknown';
    final start = _time(data['startAt']);
    final end = _time(data['endAt']);
    if (start == null || end == null) return 'Time unavailable';
    if (!_now.isBefore(end)) return 'Session ended';
    if (!_now.isBefore(start)) return 'In session';
    return status == 'confirmed' ? 'Confirmed' : 'Booked';
  }

  bool _matches(Map<String, dynamic> data) {
    final status = _status(data);
    switch (_filter) {
      case 'Upcoming':
        return ['Booked', 'Confirmed', 'In session'].contains(status);
      case 'Past':
        return ['Session ended', 'Completed', 'Missed'].contains(status);
      case 'Cancelled':
        return status == 'Cancelled';
      case 'Rescheduled':
        return status == 'Rescheduled';
      default:
        return true;
    }
  }

  String _format(dynamic value) {
    final date = _time(value)?.toUtc().add(const Duration(hours: 8));
    if (date == null) return 'Date unavailable';
    final hour = date.hour % 12 == 0 ? 12 : date.hour % 12;
    return '${date.day}/${date.month}/${date.year} · '
        '$hour:${date.minute.toString().padLeft(2, '0')} '
        '${date.hour >= 12 ? 'PM' : 'AM'} MYT';
  }

  void _notice(String message) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
    }
  }

  Future<void> _cancel(String id) async {
    if (_busyId != null) return;
    setState(() => _busyId = id);
    try {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('Cancel appointment?'),
          content: const Text('The session will be cancelled and the reserved time made available again. Both participants will be notified.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('Keep booking')),
            FilledButton(onPressed: () => Navigator.pop(dialogContext, true), child: const Text('Cancel appointment')),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
      await AppointmentService.cancel(id);
      _notice('Appointment cancelled.');
    } catch (error) {
      _notice('Unable to cancel: $error');
    } finally {
      if (mounted) setState(() => _busyId = null);
    }
  }

  Future<void> _reschedule(String id, Map<String, dynamic> data) async {
    if (_busyId != null) return;
    setState(() => _busyId = id);
    try {
      await Navigator.of(context).push<bool>(MaterialPageRoute(
        builder: (_) => ParentBookAppointmentScreen(
          therapistId: data['therapistId'] as String,
          therapistName: (data['therapistName'] ?? 'Therapist').toString(),
          childId: data['childId'] as String,
          childName: (data['childName'] ?? 'Child').toString(),
          rescheduleAppointmentId: id,
        ),
      ));
    } catch (error) {
      _notice('Unable to open appointment: $error');
    } finally {
      if (mounted) setState(() => _busyId = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid == null) {
      return const Scaffold(body: Center(child: Text('Please sign in.')));
    }
    if (_streamUid != uid || _stream == null) {
      _streamUid = uid;
      _stream = FirebaseFirestore.instance.collection('appointments')
          .where(widget.therapist ? 'therapistId' : 'parentId', isEqualTo: uid)
          .snapshots();
    }
    return Scaffold(
      backgroundColor: _background,
      appBar: AppBar(
        title: const Text('Appointment History'),
        backgroundColor: _purple,
        foregroundColor: Colors.white,
      ),
      body: Column(
        children: [
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.all(12),
            child: Row(
              children: [
                for (final filter in ['All', 'Upcoming', 'Past', 'Cancelled', 'Rescheduled'])
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: ChoiceChip(
                      label: Text(filter),
                      selected: _filter == filter,
                      onSelected: (_) => setState(() => _filter = filter),
                    ),
                  ),
              ],
            ),
          ),
          Expanded(
            child: StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
              key: ValueKey(uid),
              stream: _stream,
              builder: (context, snapshot) {
                if (snapshot.hasError) {
                  return Center(child: Text('Cannot load appointments: ${snapshot.error}'));
                }
                if (!snapshot.hasData) {
                  return const Center(child: CircularProgressIndicator());
                }
                final docs = snapshot.data!.docs.where((doc) => _matches(doc.data())).toList()
                  ..sort((a, b) {
                    final x = _time(a.data()['startAt']);
                    final y = _time(b.data()['startAt']);
                    return (y ?? DateTime(1970)).compareTo(x ?? DateTime(1970));
                  });
                if (docs.isEmpty) {
                  return const Center(child: Text('No appointments in this category.'));
                }
                return ListView.builder(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                  itemCount: docs.length,
                  itemBuilder: (context, index) {
                    final doc = docs[index];
                    final data = doc.data();
                    final editable = _editable(data);
                    return Card(
                      key: ValueKey(doc.id),
                      color: Colors.white,
                      child: Padding(
                        padding: const EdgeInsets.all(14),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                const Icon(Icons.event_available, color: _purple),
                                const SizedBox(width: 8),
                                Expanded(child: Text(_format(data['startAt']),
                                  style: const TextStyle(fontWeight: FontWeight.bold))),
                                Text(_status(data),
                                  style: const TextStyle(color: _purple, fontSize: 12)),
                              ],
                            ),
                            const SizedBox(height: 8),
                            Text('Child: ${data['childName'] ?? 'Child'}'),
                            Text(widget.therapist
                                ? 'Parent: ${data['parentName'] ?? 'Parent'}'
                                : 'Therapist: ${data['therapistName'] ?? 'Therapist'}'),
                            if (editable) ...[
                              const SizedBox(height: 10),
                              Wrap(
                                spacing: 8,
                                children: [
                                  OutlinedButton.icon(
                                    onPressed: _busyId == null ? () => _reschedule(doc.id, data) : null,
                                    icon: const Icon(Icons.edit_calendar, size: 17),
                                    label: const Text('Reschedule'),
                                  ),
                                  TextButton.icon(
                                    onPressed: _busyId == null ? () => _cancel(doc.id) : null,
                                    style: TextButton.styleFrom(foregroundColor: Colors.red.shade700),
                                    icon: const Icon(Icons.cancel_outlined, size: 17),
                                    label: const Text('Cancel'),
                                  ),
                                ],
                              ),
                            ],
                          ],
                        ),
                      ),
                    );
                  },
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
