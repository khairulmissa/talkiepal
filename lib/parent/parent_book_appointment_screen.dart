import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import '../services/appointment_service.dart';

class ParentBookAppointmentScreen extends StatefulWidget {
  final String therapistId;
  final String therapistName;
  final String childId;
  final String childName;
  final String? rescheduleAppointmentId;

  const ParentBookAppointmentScreen({
    super.key,
    required this.therapistId,
    required this.therapistName,
    required this.childId,
    required this.childName,
    this.rescheduleAppointmentId,
  });

  @override
  State<ParentBookAppointmentScreen> createState() =>
      _ParentBookAppointmentScreenState();
}

class _ParentBookAppointmentScreenState extends State<ParentBookAppointmentScreen> {
  static const purple = Color(0xFF8154AA);
  static const cream = Color(0xFFFFFBF4);
  static const yellow = Color(0xFFFFEFA8);
  final FirebaseFirestore _db = FirebaseFirestore.instance;
  DateTime _day = AppointmentService.malaysiaToday();
  final DateTime _firstDate = AppointmentService.malaysiaToday();
  bool _booking = false;

  String get _dateKey =>
      '${_day.year.toString().padLeft(4, '0')}-${_day.month.toString().padLeft(2, '0')}-${_day.day.toString().padLeft(2, '0')}';

  String _label(int hour) => hour == 24
      ? '12:00 AM next day'
      : '${hour % 12 == 0 ? 12 : hour % 12}:00 ${hour >= 12 ? 'PM' : 'AM'}';

  String _slotId(int hour) =>
      AppointmentService.slotId(widget.therapistId, _day, hour);

  DocumentReference<Map<String, dynamic>> get _availability => _db
      .collection('therapists')
      .doc(widget.therapistId)
      .collection('availability')
      .doc(_dateKey);

  DocumentReference<Map<String, dynamic>> _slot(int hour) => _db
      .collection('therapists')
      .doc(widget.therapistId)
      .collection('availability_slots')
      .doc(_slotId(hour));

  void _notice(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _book(int hour) async {
    if (_booking) return;
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      _notice('Please sign in first.');
      return;
    }

    final selectedDay = _day;
    final dateKey = _dateKey;
    final start = AppointmentService.startFor(selectedDay, hour);
    final rescheduleId = widget.rescheduleAppointmentId;
    if (!start.isAfter(DateTime.now())) {
      _notice('Please select a future time.');
      return;
    }

    setState(() => _booking = true);
    try {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(rescheduleId == null
              ? 'Confirm appointment?'
              : 'Reschedule appointment?'),
          content: Text(
            '${widget.therapistName}\nChild: ${widget.childName}\n'
            '$dateKey\n${_label(hour)} – ${_label(hour + 1)} (MYT)\n'
            'Duration: 60 minutes',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Confirm'),
            ),
          ],
        ),
      );

      if (confirmed != true || !mounted) return;
      if (FirebaseAuth.instance.currentUser?.uid != user.uid) {
        throw StateError('Your sign-in changed. Please try again.');
      }

      if (rescheduleId == null) {
        await AppointmentService.book(
          therapistId: widget.therapistId,
          therapistName: widget.therapistName,
          childId: widget.childId,
          childName: widget.childName,
          day: selectedDay,
          hour: hour,
        );
      } else {
        await AppointmentService.reschedule(
          appointmentId: rescheduleId,
          day: selectedDay,
          hour: hour,
        );
      }

      if (!mounted) return;
      _notice(rescheduleId == null
          ? 'Appointment booked successfully! Check Notifications for confirmation.'
          : 'Appointment rescheduled successfully! Check Notifications for confirmation.');
      Navigator.pop(context, true);
    } on FirebaseException catch (e) {
      debugPrint('BOOKING FIRESTORE ERROR: ${e.code}: ${e.message}');
      _notice('Booking failed: ${e.message ?? e.code}');
    } catch (e) {
      debugPrint('BOOKING ERROR: $e');
      _notice('Booking failed: $e');
    } finally {
      if (mounted) setState(() => _booking = false);
    }
  }

  Widget _hourTile(int hour) => StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
        key: ValueKey(_slotId(hour)),
        stream: _slot(hour).snapshots(),
        builder: (context, snapshot) {
          if (snapshot.hasError) {
            debugPrint('SLOT READ ERROR: ${snapshot.error}');
          }
          final error = snapshot.hasError;
          final loading = !snapshot.hasData && !error;
          // Any existing slot document reserves the hour.
          final booked = snapshot.data?.exists == true;
          final canBook = !error && !loading && !booked && !_booking &&
              AppointmentService.startFor(_day, hour).isAfter(DateTime.now());
          return Card(
            color: booked ? const Color(0xFFF1EEF3) : Colors.white,
            child: ListTile(
              leading: Icon(booked ? Icons.lock_outline : Icons.access_time, color: purple),
              title: Text('${_label(hour)} – ${_label(hour + 1)}'),
              subtitle: Text(error
                  ? 'Cannot check slot permissions'
                  : loading
                      ? 'Checking...'
                      : booked
                          ? 'Already booked'
                          : 'Available · 60 minutes'),
              trailing: FilledButton(
                onPressed: canBook ? () => _book(hour) : null,
                style: FilledButton.styleFrom(backgroundColor: purple),
                child: Text(booked
                    ? 'Booked'
                    : widget.rescheduleAppointmentId == null
                        ? 'Book'
                        : 'Select'),
              ),
            ),
          );
        },
      );

  @override
  Widget build(BuildContext context) => Scaffold(
        backgroundColor: cream,
        appBar: AppBar(
          title: Text(widget.rescheduleAppointmentId == null
              ? 'Book Appointment'
              : 'Reschedule Appointment'),
          backgroundColor: purple,
          foregroundColor: Colors.white,
        ),
        body: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Card(
              color: yellow,
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(widget.therapistName,
                        style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
                    Text('Child: ${widget.childName}'),
                    const SizedBox(height: 6),
                    const Text('Each appointment lasts exactly 60 minutes. All times are MYT.'),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 14),
            AbsorbPointer(
              absorbing: _booking,
              child: CalendarDatePicker(
              key: ValueKey('${_day.year}-${_day.month}'),
              initialDate: _day.isBefore(_firstDate) ? _firstDate : _day,
              firstDate: _firstDate,
              lastDate: _firstDate.add(const Duration(days: 90)),
              onDateChanged: (value) {
                if (!_booking) setState(() => _day = value);
              },
            ),
            ),
            const SizedBox(height: 18),
            const Text('Available 1-hour slots',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: purple)),
            const SizedBox(height: 12),
            StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
              key: ValueKey('availability_$_dateKey'),
              stream: _availability.snapshots(),
              builder: (context, snapshot) {
                if (snapshot.hasError) {
                  return Text('Cannot load therapist availability: ${snapshot.error}');
                }
                if (!snapshot.hasData) {
                  return const Center(child: CircularProgressIndicator());
                }
                final schedule = snapshot.data!.data() ?? {};
                final mode = schedule['mode'] ?? 'default';
                if (mode == 'off') return const Text('Therapist is unavailable on this date.');
                if (mode != 'default' && mode != 'custom') {
                  return const Text('Invalid therapist availability.');
                }
                final first = schedule['startHour'];
                final last = schedule['endHour'];
                if (mode == 'custom' &&
                    (first is! int || last is! int || first < 0 ||
                      last > 24 || first >= last)) {
                  return const Text('Invalid therapist working hours.');
                }
                final from = mode == 'custom' ? first as int : 0;
                final until = mode == 'custom' ? last as int : 24;
                final hours = [
                  for (var hour = from; hour < until; hour++)
                    if (hour >= 0 && hour < 24 &&
                        AppointmentService.startFor(_day, hour)
                            .isAfter(DateTime.now()))
                      hour,
                ];
                if (hours.isEmpty) return const Text('No future slots on this date.');
                return Column(children: [for (final hour in hours) _hourTile(hour)]);
              },
            ),
          ],
        ),
      );
}
