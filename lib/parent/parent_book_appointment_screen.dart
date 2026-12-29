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

class _ParentBookAppointmentScreenState
    extends State<ParentBookAppointmentScreen> {
  static const purple = Color(0xFF8154AA);
  static const cream = Color(0xFFFFFBF4);
  static const yellow = Color(0xFFFFEFA8);
  final FirebaseFirestore _db = FirebaseFirestore.instance;
  DateTime _day = AppointmentService.malaysiaToday();
  final DateTime _firstDate = AppointmentService.malaysiaToday();
  bool _booking = false;
  String? _streamKey;
  int _retryVersion = 0;
  late Stream<DocumentSnapshot<Map<String, dynamic>>> _availabilityStream;
  late Stream<QuerySnapshot<Map<String, dynamic>>> _slotsStream;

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

  // The reservation ID is the same as the one used in AppointmentService.
  // Query the exact daily ID range, not dateKey: older reservations may lack
  // that field. An existing document still reserves the matching hour.
  void _ensureStreams() {
    final key =
        '${FirebaseAuth.instance.currentUser?.uid}/${widget.therapistId}/$_dateKey/$_retryVersion';
    if (_streamKey == key) return;
    _streamKey = key;
    _availabilityStream = _availability.snapshots(includeMetadataChanges: true);
    _slotsStream = _db
        .collection('therapists')
        .doc(widget.therapistId)
        .collection('availability_slots')
        .orderBy(FieldPath.documentId)
        .startAt([_slotId(0)])
        .endAt([_slotId(23)])
        .snapshots(includeMetadataChanges: true);
  }

  void _retry() {
    if (!_booking) setState(() => _retryVersion++);
  }

  Widget _loading(String message, {bool error = false}) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      if (!error) const LinearProgressIndicator(),
      const SizedBox(height: 8),
      Text(message, textAlign: TextAlign.center),
      TextButton.icon(
        onPressed: _booking ? null : _retry,
        icon: const Icon(Icons.refresh),
        label: const Text('Retry'),
      ),
    ],
  );

  bool _serverReady<T>(AsyncSnapshot<T> snapshot, SnapshotMetadata? metadata) =>
      !snapshot.hasError &&
      snapshot.hasData &&
      snapshot.connectionState == ConnectionState.active &&
      metadata != null &&
      !metadata.isFromCache &&
      !metadata.hasPendingWrites;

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
          title: Text(
            rescheduleId == null
                ? 'Confirm appointment?'
                : 'Reschedule appointment?',
          ),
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
      _notice(
        rescheduleId == null
            ? 'Appointment booked successfully! Check Notifications for confirmation.'
            : 'Appointment rescheduled successfully! Check Notifications for confirmation.',
      );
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

  Widget _hourTile(int hour, Set<String> bookedIds, bool ready) {
    final booked = bookedIds.contains(_slotId(hour));
    final canBook =
        ready &&
        !booked &&
        !_booking &&
        AppointmentService.startFor(_day, hour).isAfter(DateTime.now());
    return Card(
      color: booked ? const Color(0xFFF1EEF3) : Colors.white,
      child: ListTile(
        leading: Icon(
          booked ? Icons.lock_outline : Icons.access_time,
          color: purple,
        ),
        title: Text('${_label(hour)} – ${_label(hour + 1)}'),
        subtitle: Text(
          !ready
              ? (booked ? 'Reserved · checking...' : 'Checking...')
              : booked
              ? 'Already booked'
              : 'Available · 60 minutes',
        ),
        trailing: FilledButton(
          onPressed: canBook ? () => _book(hour) : null,
          style: FilledButton.styleFrom(backgroundColor: purple),
          child: Text(
            booked
                ? 'Booked'
                : widget.rescheduleAppointmentId == null
                ? 'Book'
                : 'Select',
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    _ensureStreams();
    return Scaffold(
      backgroundColor: cream,
      appBar: AppBar(
        title: Text(
          widget.rescheduleAppointmentId == null
              ? 'Book Appointment'
              : 'Reschedule Appointment',
        ),
        backgroundColor: purple,
        foregroundColor: Colors.white,
      ),
      body: StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
        key: ValueKey('availability/$_streamKey'),
        stream: _availabilityStream,
        builder: (context, availabilitySnapshot) =>
            StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
              key: ValueKey('slots/$_streamKey'),
              stream: _slotsStream,
              builder: (context, slotsSnapshot) => ListView(
                key: const PageStorageKey('parent_booking_scroll'),
                padding: const EdgeInsets.all(16),
                children: [
                  Card(
                    color: yellow,
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            widget.therapistName,
                            style: const TextStyle(
                              fontSize: 18,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                          Text('Child: ${widget.childName}'),
                          const SizedBox(height: 6),
                          const Text(
                            'Each appointment lasts exactly 60 minutes. All times are MYT.',
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 14),
                  AbsorbPointer(
                    absorbing: _booking,
                    child: CalendarDatePicker(
                      key: ValueKey('${_day.year}-${_day.month}'),
                      initialDate: _day.isBefore(_firstDate)
                          ? _firstDate
                          : _day,
                      firstDate: _firstDate,
                      lastDate: _firstDate.add(const Duration(days: 90)),
                      onDateChanged: (value) {
                        if (!_booking) setState(() => _day = value);
                      },
                    ),
                  ),
                  const SizedBox(height: 18),
                  const Text(
                    'Available 1-hour slots',
                    style: TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.bold,
                      color: purple,
                    ),
                  ),
                  const SizedBox(height: 12),
                  _dailySlots(availabilitySnapshot, slotsSnapshot),
                ],
              ),
            ),
      ),
    );
  }

  Widget _dailySlots(
    AsyncSnapshot<DocumentSnapshot<Map<String, dynamic>>> snapshot,
    AsyncSnapshot<QuerySnapshot<Map<String, dynamic>>> slotsSnapshot,
  ) {
    if (snapshot.hasError) {
      return _loading(
        'Cannot load therapist availability: ${snapshot.error}',
        error: true,
      );
    }
    if (slotsSnapshot.hasError) {
      return _loading(
        'Cannot check reserved slots: ${slotsSnapshot.error}',
        error: true,
      );
    }
    final availabilityReady = _serverReady(snapshot, snapshot.data?.metadata);
    final slotsReady = _serverReady(
      slotsSnapshot,
      slotsSnapshot.data?.metadata,
    );
    // A nonexistent cached document might simply not have been
    // fetched yet; never assume whole-day availability from it.
    if (!snapshot.hasData || (!availabilityReady && !snapshot.data!.exists)) {
      return _loading('Checking therapist availability...');
    }
    final schedule = snapshot.data!.data() ?? {};
    final mode = schedule['mode'] ?? 'default';
    if (mode == 'off') {
      return availabilityReady
          ? const Text('Therapist is unavailable on this date.')
          : _loading('Checking therapist availability...');
    }
    if (mode != 'default' && mode != 'custom') {
      return availabilityReady
          ? const Text('Invalid therapist availability.')
          : _loading('Checking therapist availability...');
    }
    final first = schedule['startHour'];
    final last = schedule['endHour'];
    if (mode == 'custom' &&
        (first is! int ||
            last is! int ||
            first < 0 ||
            last > 24 ||
            first >= last)) {
      return availabilityReady
          ? const Text('Invalid therapist working hours.')
          : _loading('Checking therapist availability...');
    }
    final from = mode == 'custom' ? first as int : 0;
    final until = mode == 'custom' ? last as int : 24;
    final hours = [
      for (var hour = from; hour < until; hour++)
        if (hour >= 0 &&
            hour < 24 &&
            AppointmentService.startFor(_day, hour).isAfter(DateTime.now()))
          hour,
    ];
    if (hours.isEmpty) {
      return availabilityReady
          ? const Text('No future slots on this date.')
          : _loading('Checking therapist availability...');
    }
    final bookedIds = (slotsSnapshot.data?.docs ?? [])
        .map((doc) => doc.id)
        .toSet();
    final ready = availabilityReady && slotsReady;
    return Column(
      children: [
        if (!ready) _loading('Checking current reservations from Firebase...'),
        for (final hour in hours) _hourTile(hour, bookedIds, ready),
      ],
    );
  }
}
