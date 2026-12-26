import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';

/// Direct Firestore booking, cancellation and rescheduling.
/// The Security Rules enforce the same transaction invariants on the server.
class AppointmentService {
  static final _db = FirebaseFirestore.instance;

  static String get _uid {
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid == null) throw StateError('Please sign in.');
    return uid;
  }

  static DateTime malaysiaToday() {
    final now = DateTime.now().toUtc().add(const Duration(hours: 8));
    return DateTime(now.year, now.month, now.day);
  }

  static DateTime startFor(DateTime day, int hour) =>
      DateTime.utc(day.year, day.month, day.day, hour)
          .subtract(const Duration(hours: 8));

  static String _dayKey(DateTime day) =>
      '${day.year.toString().padLeft(4, '0')}-'
      '${day.month.toString().padLeft(2, '0')}-'
      '${day.day.toString().padLeft(2, '0')}';

  static String slotId(String therapistId, DateTime day, int hour) =>
      '${therapistId}_${_dayKey(day).replaceAll('-', '')}_'
      '${hour.toString().padLeft(2, '0')}00';

  static DocumentReference<Map<String, dynamic>> _slot(
    String therapistId, String id,
  ) => _db.collection('therapists').doc(therapistId)
      .collection('availability_slots').doc(id);

  static DocumentReference<Map<String, dynamic>> _availability(
    String therapistId, String dayKey,
  ) => _db.collection('therapists').doc(therapistId)
      .collection('availability').doc(dayKey);

  static void _validateFuture(DateTime start) {
    if (!start.isAfter(DateTime.now())) {
      throw StateError('Please select a future time.');
    }
  }

  static void _validateExisting(Map<String, dynamic> data, String uid) {
    if (data['parentId'] != uid && data['therapistId'] != uid) {
      throw StateError('You are not a participant.');
    }
    final start = data['startAt'];
    if (!['booked', 'confirmed'].contains(data['status']) ||
        start is! Timestamp ||
        !start.toDate().isAfter(DateTime.now()) ||
        data['activeCallId'] != null) {
      throw StateError('Only future bookings without an active call can be changed.');
    }
  }

  static String _oldSlotId(String id, Map<String, dynamic> data) =>
      (data['slotId'] ?? id).toString();

  static void _checkReservation(
    DocumentSnapshot<Map<String, dynamic>> slot, String appointmentId,
  ) {
    final data = slot.data();
    if (data == null ||
        data['status'] != 'booked' ||
        (data['appointmentId'] ?? slot.id) != appointmentId) {
      throw StateError('Booking reservation is missing or has changed.');
    }
  }

  static void _checkAvailability(Map<String, dynamic> data, int hour) {
    final mode = data['mode'] ?? 'default';
    if (mode == 'default') return;
    final from = data['startHour'];
    final to = data['endHour'];
    if (mode != 'custom' || from is! int || to is! int ||
        hour < from || hour + 1 > to) {
      throw StateError('Therapist is unavailable at this time.');
    }
  }

  static Map<String, dynamic> _newBooking({
    required Map<String, dynamic> participants,
    required String therapistId,
    required DateTime day,
    required int hour,
    String? rescheduledFrom,
  }) {
    final start = startFor(day, hour);
    return {
      'parentId': participants['parentId'],
      'parentName': participants['parentName'] ?? 'Parent',
      'therapistId': therapistId,
      'therapistUid': therapistId,
      'therapistName': participants['therapistName'] ?? 'Therapist',
      'childId': participants['childId'],
      'childName': participants['childName'] ?? 'Child',
      'slotId': slotId(therapistId, day, hour),
      'dateKey': _dayKey(day),
      'startTime': '${hour.toString().padLeft(2, '0')}:00',
      'endTime': '${(hour + 1).toString().padLeft(2, '0')}:00',
      'startAt': Timestamp.fromDate(start),
      'endAt': Timestamp.fromDate(start.add(const Duration(hours: 1))),
      'durationMinutes': 60,
      'status': 'booked',
      'createdAt': FieldValue.serverTimestamp(),
      if (rescheduledFrom != null) 'rescheduledFrom': rescheduledFrom,
    };
  }

  static Map<String, dynamic> _reservation(
    String appointmentId, DateTime date, int hour,
  ) => {
    'appointmentId': appointmentId,
    'dateKey': _dayKey(date),
    'startHour': hour,
    'status': 'booked',
  };

  static Future<void> book({
    required String therapistId,
    required String therapistName,
    required String childId,
    required String childName,
    required DateTime day,
    required int hour,
  }) async {
    final user = FirebaseAuth.instance.currentUser;
    final uid = _uid;
    final start = startFor(day, hour);
    _validateFuture(start);
    final id = slotId(therapistId, day, hour);
    final slot = _slot(therapistId, id);
    final availability = _availability(therapistId, _dayKey(day));
    final appointment = _db.collection('appointments').doc();
    final child = _db.collection('users').doc(uid)
        .collection('children').doc(childId);

    await _db.runTransaction((tx) async {
      final childDoc = await tx.get(child);
      final schedule = await tx.get(availability);
      final reserved = await tx.get(slot);
      if (_uid != uid) throw StateError('Account changed.');
      if (!childDoc.exists) throw StateError('Child profile not found.');
      final data = childDoc.data()!;
      if ((data['primaryTherapistId'] ?? data['assignedTherapistId']) != therapistId) {
        throw StateError('Therapist is not assigned to this child.');
      }
      if (reserved.exists) throw StateError('This time is already reserved.');
      _checkAvailability(schedule.data() ?? {}, hour);
      _validateFuture(start);
      tx.set(appointment, _newBooking(
        participants: {
          'parentId': uid,
          'parentName': user?.displayName ?? 'Parent',
          'childId': childId,
          'childName': childName,
          'therapistName': therapistName,
        },
        therapistId: therapistId,
        day: day,
        hour: hour,
      ));
      tx.set(slot, _reservation(appointment.id, day, hour));
    });
  }

  static Future<void> cancel(String appointmentId) async {
    final uid = _uid;
    final appointment = _db.collection('appointments').doc(appointmentId);
    await _db.runTransaction((tx) async {
      final snapshot = await tx.get(appointment);
      if (!snapshot.exists) throw StateError('Appointment not found.');
      final data = snapshot.data()!;
      _validateExisting(data, uid);
      final slot = _slot(data['therapistId'] as String,
          _oldSlotId(appointmentId, data));
      final reserved = await tx.get(slot);
      _checkReservation(reserved, appointmentId);
      if (_uid != uid) throw StateError('Account changed.');
      _validateExisting(data, uid);
      tx.update(appointment, {
        'status': 'cancelled',
        'cancelledAt': FieldValue.serverTimestamp(),
        'cancelledBy': uid,
      });
      tx.delete(slot);
    });
  }

  static Future<void> reschedule({
    required String appointmentId,
    required DateTime day,
    required int hour,
  }) async {
    final uid = _uid;
    final start = startFor(day, hour);
    _validateFuture(start);
    final current = _db.collection('appointments').doc(appointmentId);
    final replacement = _db.collection('appointments').doc();

    await _db.runTransaction((tx) async {
      final snapshot = await tx.get(current);
      if (!snapshot.exists) throw StateError('Appointment not found.');
      final data = snapshot.data()!;
      _validateExisting(data, uid);
      final therapistId = data['therapistId'] as String;
      final oldId = _oldSlotId(appointmentId, data);
      final newId = slotId(therapistId, day, hour);
      if (oldId == newId) throw StateError('Select a different time.');
      final oldSlot = _slot(therapistId, oldId);
      final newSlot = _slot(therapistId, newId);
      final schedule = await tx.get(_availability(therapistId, _dayKey(day)));
      final oldReserved = await tx.get(oldSlot);
      final newReserved = await tx.get(newSlot);
      _checkReservation(oldReserved, appointmentId);
      if (newReserved.exists) throw StateError('This time is already reserved.');
      _checkAvailability(schedule.data() ?? {}, hour);
      _validateFuture(start);
      if (_uid != uid) throw StateError('Account changed.');
      _validateExisting(data, uid);
      tx.update(current, {
        'status': 'rescheduled',
        'rescheduledAt': FieldValue.serverTimestamp(),
        'rescheduledBy': uid,
        'rescheduledTo': replacement.id,
      });
      tx.delete(oldSlot);
      tx.set(replacement, _newBooking(
        participants: data,
        therapistId: therapistId,
        day: day,
        hour: hour,
        rescheduledFrom: appointmentId,
      ));
      tx.set(newSlot, _reservation(replacement.id, day, hour));
    });
  }
}
