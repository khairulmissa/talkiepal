import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';

import '../parent/parent_video_call_screen.dart';
import 'therapist_ui.dart';
import '../services/video_call_service.dart';
import '../shared/call_ringing_screen.dart';
import '../services/appointment_service.dart';
import '../shared/appointment_history_screen.dart';

/// Therapist schedule: appointments first, then date-specific availability.
/// Existing appointments are not changed when availability is saved.
class TherapistScheduleScreen extends StatefulWidget {
  const TherapistScheduleScreen({super.key});

  @override
  State<TherapistScheduleScreen> createState() =>
      _TherapistScheduleScreenState();
}

class _TherapistScheduleScreenState extends State<TherapistScheduleScreen> {
  static const purple = TherapistColors.purple;
  static const ink = TherapistColors.text;
  static const muted = TherapistColors.muted;
  DateTime _selected = AppointmentService.malaysiaToday();
  String _mode = 'default';
  int _startHour = 10;
  int _endHour = 22;
  String? _loadedKey;
  bool _saving = false;
  bool _joining = false;
  final ValueNotifier<DateTime> _clockNow = ValueNotifier(DateTime.now());
  late final Timer _clock;
  final DateTime _firstDate = AppointmentService.malaysiaToday();
  int _retryVersion = 0;
  String? _streamUid;
  String? _availabilityPath;
  Stream<QuerySnapshot<Map<String, dynamic>>>? _bookingStream;
  Stream<DocumentSnapshot<Map<String, dynamic>>>? _dayStream;

  @override
  void initState() {
    super.initState();
    _clock = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) _clockNow.value = DateTime.now();
    });
  }

  @override
  void dispose() {
    _clock.cancel();
    _clockNow.dispose();
    super.dispose();
  }

  String _key(DateTime d) =>
      '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
  String _label(int h) => h == 24
      ? '12 AM next day'
      : '${h % 12 == 0 ? 12 : h % 12}:00 ${h >= 12 ? 'PM' : 'AM'}';
  String _dateLabel(DateTime d) =>
      '${['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'][d.weekday - 1]}, ${d.day} ${['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'][d.month - 1]} ${d.year}';
  DocumentReference<Map<String, dynamic>> _availability(String uid) =>
      FirebaseFirestore.instance
          .collection('therapists')
          .doc(uid)
          .collection('availability')
          .doc(_key(_selected));

  void _notice(String message) {
    if (mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(message)));
    }
  }

  void _load(Map<String, dynamic>? data, String key) {
    if (_loadedKey == key) return;
    _loadedKey = key;
    _mode = data?['mode'] == 'custom' || data?['mode'] == 'off'
        ? data!['mode'] as String
        : 'default';
    final a = data?['startHour'];
    final b = data?['endHour'];
    _startHour = a is int && a >= 0 && a <= 23 ? a : 10;
    _endHour = b is int && b >= 1 && b <= 24 ? b : 22;
  }

  // Use the stored timestamps as the source of truth. dateKey is retained
  // as a display fallback for older documents with missing timestamps.
  bool _isActiveBooking(Map<String, dynamic> data) =>
      data['status'] == 'booked' || data['status'] == 'confirmed';

  DateTime? _bookingStart(Map<String, dynamic> data) {
    final value = data['startAt'];
    return value is Timestamp ? value.toDate().toUtc() : null;
  }

  DateTime? _bookingEnd(Map<String, dynamic> data) {
    final start = _bookingStart(data);
    if (start == null) return null;
    final value = data['endAt'];
    final end = value is Timestamp ? value.toDate().toUtc() : null;
    // Legacy documents reserve one hour, but still cannot start a video
    // session until both valid timestamps are present.
    return end != null && end.isAfter(start)
        ? end
        : start.add(const Duration(hours: 1));
  }

  DateTime _atHour(DateTime date, int hour) =>
      AppointmentService.startFor(date, hour);

  bool _overlaps(Map<String, dynamic> data, DateTime start, DateTime end) {
    final bookingStart = _bookingStart(data);
    final bookingEnd = _bookingEnd(data);
    return bookingStart != null &&
        bookingEnd != null &&
        bookingStart.isBefore(end) &&
        bookingEnd.isAfter(start);
  }

  bool _onDate(Map<String, dynamic> data, DateTime date) {
    if (_bookingStart(data) == null) return data['dateKey'] == _key(date);
    return _overlaps(data, _atHour(date, 0), _atHour(date, 24));
  }

  Stream<QuerySnapshot<Map<String, dynamic>>> _appointmentsStream(String uid) {
    if (_streamUid != uid || _bookingStream == null) {
      _streamUid = uid;
      // Keep legacy appointments with missing dateKey or cross-day timestamps.
      // One listener feeds both schedule sections, and date filtering is local.
      _bookingStream = FirebaseFirestore.instance
          .collection('appointments')
          .where('therapistId', isEqualTo: uid)
          .snapshots(includeMetadataChanges: true);
    }
    return _bookingStream!;
  }

  Stream<DocumentSnapshot<Map<String, dynamic>>> _availabilityStream(
    String uid,
  ) {
    final ref = _availability(uid);
    final path = ref.path;
    if (_availabilityPath != path || _dayStream == null) {
      _availabilityPath = path;
      _dayStream = ref.snapshots(includeMetadataChanges: true);
    }
    return _dayStream!;
  }

  void _retry() {
    if (_saving) return;
    setState(() {
      _bookingStream = null;
      _dayStream = null;
      _retryVersion++;
    });
  }

  Widget _loadingCard(String message, {bool error = false}) => TherapistCard(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (!error) const LinearProgressIndicator(),
        const SizedBox(height: 8),
        Text(
          message,
          textAlign: TextAlign.center,
          style: const TextStyle(color: muted, fontSize: 12),
        ),
        TextButton.icon(
          onPressed: _saving ? null : _retry,
          icon: const Icon(Icons.refresh),
          label: const Text('Retry'),
        ),
      ],
    ),
  );

  bool _serverReady<T>(AsyncSnapshot<T> snapshot, SnapshotMetadata? metadata) =>
      !snapshot.hasError &&
      snapshot.hasData &&
      snapshot.connectionState == ConnectionState.active &&
      metadata != null &&
      !metadata.isFromCache &&
      !metadata.hasPendingWrites;

  Future<void> _save() async {
    if (_saving) return;
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid == null) {
      _notice('Please sign in.');
      return;
    }
    final date = DateUtils.dateOnly(_selected);
    final dayKey = _key(date);
    final mode = _mode;
    final startHour = _startHour;
    final endHour = _endHour;
    if (mode == 'custom' && endHour <= startHour) {
      _notice('End time must be later than start time.');
      return;
    }
    final db = FirebaseFirestore.instance;
    final availabilityRef = db
        .collection('therapists')
        .doc(uid)
        .collection('availability')
        .doc(dayKey);

    setState(() => _saving = true);
    try {
      // Obtain current server data rather than trusting an offline cache.
      final booked = await db
          .collection('appointments')
          .where('therapistId', isEqualTo: uid)
          .get(const GetOptions(source: Source.server));
      if (!mounted || FirebaseAuth.instance.currentUser?.uid != uid) return;
      for (final doc in booked.docs) {
        final data = doc.data();
        if (!_isActiveBooking(data) || !_onDate(data, date)) continue;
        final start = _bookingStart(data);
        final end = _bookingEnd(data);
        // Compare the part of a booking that overlaps the selected date.
        final dayStart = _atHour(date, 0);
        final dayEnd = _atHour(date, 24);
        final withinDayStart = start == null || start.isBefore(dayStart)
            ? dayStart
            : start;
        final withinDayEnd = end == null || end.isAfter(dayEnd) ? dayEnd : end;
        if (mode == 'off' ||
            (mode == 'custom' &&
                (start == null ||
                    end == null ||
                    withinDayStart.isBefore(_atHour(date, startHour)) ||
                    withinDayEnd.isAfter(_atHour(date, endHour))))) {
          _notice(
            'This change conflicts with an existing booking. Reschedule that session first.',
          );
          return;
        }
      }
      if (mode == 'default') {
        await availabilityRef.delete();
      } else {
        await availabilityRef.set({
          'dateKey': dayKey,
          'mode': mode,
          'startHour': mode == 'custom' ? startHour : 0,
          'endHour': mode == 'custom' ? endHour : 24,
          'updatedAt': FieldValue.serverTimestamp(),
        });
      }
      _notice('Availability saved successfully.');
    } catch (error) {
      _notice('Unable to save availability: $error');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _chat(Map<String, dynamic> appointment) async {
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid == null || appointment['therapistId'] != uid) {
      _notice('Please sign in as the assigned therapist.');
      return;
    }
    final parentId = (appointment['parentId'] ?? '').toString();
    final childId = (appointment['childId'] ?? '').toString();
    if (parentId.isEmpty || childId.isEmpty) {
      _notice('This booking is missing its parent or child ID.');
      return;
    }
    final chatId = '${parentId}_${childId}_$uid';
    final chatRef = FirebaseFirestore.instance.collection('chats').doc(chatId);
    try {
      // Existing chat rules allow the parent to create the conversation.
      if (!(await chatRef.get()).exists) {
        _notice(
          'No chat started yet. Ask the parent to send the first message.',
        );
        return;
      }
      if (!mounted) return;
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => _AppointmentChatScreen(
            chatId: chatId,
            childName: (appointment['childName'] ?? 'Child').toString(),
          ),
        ),
      );
    } catch (e) {
      _notice('Unable to open chat: $e');
    }
  }

  bool _canJoin(Map<String, dynamic> appointment, DateTime now) {
    final start = appointment['startAt'];
    final end = appointment['endAt'];
    return _isActiveBooking(appointment) &&
        start is Timestamp &&
        end is Timestamp &&
        end.toDate().isAfter(start.toDate()) &&
        !now.isBefore(start.toDate()) &&
        now.isBefore(end.toDate());
  }

  String _callLabel(Map<String, dynamic> appointment, DateTime now) {
    if (_joining) return 'Another call is being connected';
    if (!_isActiveBooking(appointment)) return 'Session is not active';
    final start = appointment['startAt'];
    final end = appointment['endAt'];
    if (start is! Timestamp ||
        end is! Timestamp ||
        !end.toDate().isAfter(start.toDate())) {
      return 'Invalid session time';
    }
    if (!now.isBefore(end.toDate())) return 'Session ended';
    if (now.isBefore(start.toDate())) return 'Available at session start';
    return 'Join video call';
  }

  Future<void> _video(
    String appointmentId,
    Map<String, dynamic> appointment,
  ) async {
    if (_joining) return;
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid == null ||
        appointment['therapistId'] != uid ||
        !_canJoin(appointment, DateTime.now())) {
      _notice('Video call is available only during the booked session.');
      return;
    }

    setState(() => _joining = true);
    String? callId;
    try {
      // Firebase creates the ringing call. The existing parent call
      // side must accept it before the backend can issue Agora tokens.
      callId = await VideoCallService.startCall(appointmentId: appointmentId);
      if (!mounted || FirebaseAuth.instance.currentUser?.uid != uid) return;

      await CallRingingScreen.waitForOutgoing(
        context: context,
        callId: callId,
        appointment: appointment,
        callingTherapist: false,
      );
      if (!mounted || FirebaseAuth.instance.currentUser?.uid != uid) return;

      final credentials = await VideoCallService.getAgoraToken(
        appointmentId: appointmentId,
        callId: callId,
      );
      if (!mounted || FirebaseAuth.instance.currentUser?.uid != uid) return;

      final navigator = Navigator.of(context, rootNavigator: true);
      final route = MaterialPageRoute<void>(
        builder: (_) => ParentVideoCallScreen(
          appId: credentials['appId'] as String,
          token: credentials['token'] as String,
          channelName: credentials['channelName'] as String,
          uid: credentials['uid'] as int,
          therapistName: (appointment['parentName'] ?? 'Parent').toString(),
          sessionEndAt: DateTime.fromMillisecondsSinceEpoch(
            (credentials['expiresAt'] as int) * 1000,
          ),
        ),
      );
      final result = navigator.push<void>(route);
      final subscription = VideoCallService.watchCall(callId).listen(
        (snapshot) {
          if (!snapshot.metadata.isFromCache &&
              (!snapshot.exists || snapshot.data()?['status'] != 'accepted') &&
              route.isActive &&
              navigator.mounted) {
            navigator.removeRoute(route);
          }
        },
        onError: (Object error) {
          debugPrint('Video call listener error: $error');
          if (route.isActive && navigator.mounted) {
            navigator.removeRoute(route);
          }
        },
      );
      try {
        await result;
      } finally {
        await subscription.cancel();
      }
    } on OutgoingCallCancelled {
      // The existing finally block releases the call reservation.
    } catch (error) {
      _notice('Cannot join video call: $error');
    } finally {
      if (callId != null && FirebaseAuth.instance.currentUser?.uid == uid) {
        try {
          final call = await VideoCallService.getCall(callId);
          if (call['status'] == 'accepted') {
            await VideoCallService.endCall(callId);
          } else if (call['status'] == 'ringing' && call['callerId'] == uid) {
            await VideoCallService.cancelCall(callId);
          }
        } catch (error) {
          debugPrint('Video call cleanup error: $error');
        }
      }
      if (mounted) setState(() => _joining = false);
    }
  }

  Widget _heading(String title, IconData icon, {String? subtitle}) => Padding(
    padding: const EdgeInsets.only(bottom: 11),
    child: Row(
      children: [
        Container(
          padding: const EdgeInsets.all(9),
          decoration: BoxDecoration(
            color: const Color(0xFFF0E5F8),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Icon(icon, color: purple, size: 19),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: const TextStyle(
                  fontWeight: FontWeight.w800,
                  fontSize: 16,
                  color: ink,
                ),
              ),
              if (subtitle != null)
                Text(
                  subtitle,
                  style: const TextStyle(color: muted, fontSize: 11),
                ),
            ],
          ),
        ),
      ],
    ),
  );

  Widget _appointments(
    AsyncSnapshot<QuerySnapshot<Map<String, dynamic>>> snapshot,
  ) {
    if (snapshot.hasError) {
      return _loadingCard(
        'Unable to load bookings: ${snapshot.error}',
        error: true,
      );
    }
    if (!snapshot.hasData) {
      return _loadingCard('Loading bookings from Firebase...');
    }
    final ready = _serverReady(snapshot, snapshot.data?.metadata);
    if (!ready && snapshot.data!.docs.isEmpty) {
      return _loadingCard('Waiting for bookings from Firebase...');
    }
    final bookings =
        snapshot.data!.docs.where((d) {
          final data = d.data();
          return _onDate(data, _selected) &&
              !['cancelled', 'rescheduled'].contains(data['status']);
        }).toList()..sort((a, b) {
          final x = a.data()['startAt'];
          final y = b.data()['startAt'];
          return x is Timestamp && y is Timestamp ? x.compareTo(y) : 0;
        });
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _heading(
          'Booked sessions',
          Icons.people_alt_outlined,
          subtitle:
              '${bookings.length} appointment${bookings.length == 1 ? '' : 's'} on ${_dateLabel(_selected)}',
        ),
        if (!ready)
          _loadingCard(
            'Showing cached bookings. Waiting for Firebase confirmation.',
          ),
        if (bookings.isEmpty && ready)
          const TherapistCard(
            child: Padding(
              padding: EdgeInsets.symmetric(vertical: 13),
              child: Center(
                child: Text(
                  'No appointments booked for this date yet.',
                  style: TextStyle(color: muted, fontSize: 12),
                ),
              ),
            ),
          )
        else
          for (final doc in bookings) ...[
            TherapistCard(
              child: Row(
                children: [
                  const CircleAvatar(
                    radius: 23,
                    backgroundColor: Color(0xFFFFEFA8),
                    child: Icon(Icons.child_care_rounded, color: purple),
                  ),
                  const SizedBox(width: 11),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          (doc.data()['parentName'] ?? 'Parent').toString(),
                          style: const TextStyle(
                            fontWeight: FontWeight.w800,
                            fontSize: 13,
                          ),
                        ),
                        Text(
                          'Child: ${doc.data()['childName'] ?? 'Unknown'}',
                          style: const TextStyle(color: muted, fontSize: 11),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          _sessionTime(doc.data()),
                          style: const TextStyle(
                            color: purple,
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: 3),
                        ValueListenableBuilder<DateTime>(
                          valueListenable: _clockNow,
                          builder: (context, now, _) => Text(
                            _bookingStatus(doc.data(), now),
                            style: const TextStyle(color: muted, fontSize: 11),
                          ),
                        ),
                      ],
                    ),
                  ),
                  _roundAction(
                    Icons.chat_bubble_outline_rounded,
                    'Parent chat',
                    () => _chat(doc.data()),
                  ),
                  const SizedBox(width: 5),
                  ValueListenableBuilder<DateTime>(
                    valueListenable: _clockNow,
                    builder: (context, now, _) => _roundAction(
                      Icons.videocam_outlined,
                      ready
                          ? _callLabel(doc.data(), now)
                          : 'Waiting for Firebase',
                      ready && !_joining && _canJoin(doc.data(), now)
                          ? () => _video(doc.id, doc.data())
                          : null,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 9),
          ],
      ],
    );
  }

  String _bookingStatus(Map<String, dynamic> data, DateTime now) {
    final status = (data['status'] ?? 'Unknown').toString();
    final end = data['endAt'];
    if (_canJoin(data, now)) {
      return 'In session • ${status == 'confirmed' ? 'Confirmed' : 'Booked'}';
    }
    if (_isActiveBooking(data) &&
        end is Timestamp &&
        !now.isBefore(end.toDate())) {
      return 'Session time ended';
    }
    return status.isEmpty
        ? 'Unknown'
        : '${status[0].toUpperCase()}${status.substring(1)}';
  }

  String _sessionTime(Map<String, dynamic> data) {
    final a = data['startAt'];
    final b = data['endAt'];
    if (a is Timestamp && b is Timestamp) {
      TimeOfDay malaysiaTime(Timestamp stamp) => TimeOfDay.fromDateTime(
        stamp.toDate().toUtc().add(const Duration(hours: 8)),
      );
      return '${malaysiaTime(a).format(context)} – ${malaysiaTime(b).format(context)} (MYT)';
    }
    return '${data['startTime'] ?? '--'} – ${data['endTime'] ?? '--'}';
  }

  Widget _roundAction(IconData icon, String tooltip, VoidCallback? onPressed) =>
      Material(
        color: const Color(0xFFF1E8F8),
        shape: const CircleBorder(),
        child: IconButton(
          tooltip: tooltip,
          onPressed: onPressed,
          icon: Icon(icon, size: 19),
          color: purple,
          disabledColor: muted,
          constraints: const BoxConstraints(minWidth: 39, minHeight: 39),
          padding: EdgeInsets.zero,
        ),
      );

  Widget _availabilityPanel(
    String uid,
    String dateKey,
    AsyncSnapshot<DocumentSnapshot<Map<String, dynamic>>> availabilitySnapshot,
    AsyncSnapshot<QuerySnapshot<Map<String, dynamic>>> appointmentSnapshot,
  ) {
    if (availabilitySnapshot.hasError) {
      return _loadingCard(
        'Cannot load availability: ${availabilitySnapshot.error}',
        error: true,
      );
    }
    final availabilityReady = _serverReady(
      availabilitySnapshot,
      availabilitySnapshot.data?.metadata,
    );
    final key = '$uid/$dateKey';
    if (availabilityReady) {
      _load(availabilitySnapshot.data!.data(), key);
    } else if (_loadedKey != key) {
      // A cached existing document can preview working hours; a missing
      // cached document cannot establish default whole-day availability.
      if (availabilitySnapshot.data?.exists != true) {
        return _loadingCard('Waiting for availability from Firebase...');
      }
      _load(availabilitySnapshot.data!.data(), 'cached/$key');
    }
    final appointmentsReady = _serverReady(
      appointmentSnapshot,
      appointmentSnapshot.data?.metadata,
    );
    final first = _mode == 'off'
        ? 0
        : _mode == 'custom'
        ? _startHour
        : 0;
    final last = _mode == 'off'
        ? 0
        : _mode == 'custom'
        ? _endHour
        : 24;
    final bookings = (appointmentSnapshot.data?.docs ?? [])
        .where(
          (d) => _onDate(d.data(), _selected) && _isActiveBooking(d.data()),
        )
        .toList();
    final occupied = <int>{};
    for (var hour = 0; hour < 24; hour++) {
      final start = _atHour(_selected, hour);
      final end = _atHour(_selected, hour + 1);
      if (bookings.any(
        (doc) =>
            _bookingStart(doc.data()) == null ||
            _overlaps(doc.data(), start, end),
      )) {
        occupied.add(hour);
      }
    }
    final hours = [for (var h = first; h < last; h++) h];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _heading(
          'Availability for this date',
          Icons.access_time_rounded,
          subtitle: _mode == 'off'
              ? 'Day off / Unavailable'
              : _mode == 'default'
              ? 'Whole day · Default schedule'
              : '${_label(_startHour)} – ${_label(_endHour)}',
        ),
        TherapistCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  _miniStat('${hours.length}', 'Total slots'),
                  _miniStat(
                    appointmentsReady && availabilityReady
                        ? '${hours.where(occupied.contains).length}'
                        : '—',
                    'Booked',
                  ),
                  _miniStat(
                    appointmentsReady && availabilityReady
                        ? '${hours.where((h) => !occupied.contains(h)).length}'
                        : '—',
                    'Free',
                  ),
                ],
              ),
              const Divider(height: 27),
              if (appointmentSnapshot.hasError)
                Text(
                  'Unable to check occupied times: ${appointmentSnapshot.error}',
                  style: const TextStyle(color: Colors.redAccent, fontSize: 12),
                )
              else if (!appointmentsReady || !availabilityReady)
                _loadingCard('Checking reserved slots...')
              else if (hours.isEmpty)
                const Text(
                  'You are unavailable on this date.',
                  style: TextStyle(color: muted),
                )
              else
                LayoutBuilder(
                  builder: (context, constraints) {
                    final width = (constraints.maxWidth - 16) / 3;
                    return Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        for (final hour in hours)
                          Container(
                            width: width,
                            padding: const EdgeInsets.symmetric(
                              vertical: 10,
                              horizontal: 3,
                            ),
                            decoration: BoxDecoration(
                              color: occupied.contains(hour)
                                  ? const Color(0xFFF0EDF2)
                                  : const Color(0xFFF8F2FC),
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(
                                color: occupied.contains(hour)
                                    ? const Color(0xFFE4DFE7)
                                    : const Color(0xFFD7BEEA),
                              ),
                            ),
                            child: Column(
                              children: [
                                Text(
                                  _label(hour),
                                  style: const TextStyle(
                                    fontSize: 10,
                                    fontWeight: FontWeight.w800,
                                  ),
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  occupied.contains(hour)
                                      ? 'Booked'
                                      : 'Available',
                                  style: TextStyle(
                                    fontSize: 10,
                                    color: occupied.contains(hour)
                                        ? muted
                                        : const Color(0xFF228363),
                                  ),
                                ),
                              ],
                            ),
                          ),
                      ],
                    );
                  },
                ),
            ],
          ),
        ),
        const SizedBox(height: 17),
        if (!availabilityReady)
          _loadingCard(
            'Showing previously loaded working hours. Reconnect before saving.',
          ),
        _heading('Manage working hours', Icons.edit_calendar_outlined),
        TherapistCard(
          color: const Color(0xFFFFF0B5),
          child: Column(
            children: [
              _option(
                'default',
                'Whole day (default)',
                '00:00 – 24:00 · 24 one-hour slots',
                enabled: availabilityReady,
              ),
              _option(
                'custom',
                'Custom working hours',
                'Choose the start and end time',
                enabled: availabilityReady,
              ),
              if (_mode == 'custom')
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
                  child: Row(
                    children: [
                      Expanded(
                        child: DropdownButtonFormField<int>(
                          key: ValueKey('$key/from/$_startHour'),
                          initialValue: _startHour,
                          isExpanded: true,
                          decoration: const InputDecoration(
                            labelText: 'From',
                            filled: true,
                            fillColor: Colors.white,
                            border: OutlineInputBorder(),
                          ),
                          items: [
                            for (var h = 0; h < 24; h++)
                              DropdownMenuItem(
                                value: h,
                                child: Text(
                                  _label(h),
                                  style: const TextStyle(fontSize: 12),
                                ),
                              ),
                          ],
                          onChanged: _saving || !availabilityReady
                              ? null
                              : (v) {
                                  if (v != null) setState(() => _startHour = v);
                                },
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: DropdownButtonFormField<int>(
                          key: ValueKey('$key/until/$_endHour'),
                          initialValue: _endHour,
                          isExpanded: true,
                          decoration: const InputDecoration(
                            labelText: 'Until',
                            filled: true,
                            fillColor: Colors.white,
                            border: OutlineInputBorder(),
                          ),
                          items: [
                            for (var h = 1; h <= 24; h++)
                              DropdownMenuItem(
                                value: h,
                                child: Text(
                                  _label(h),
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(fontSize: 12),
                                ),
                              ),
                          ],
                          onChanged: _saving || !availabilityReady
                              ? null
                              : (v) {
                                  if (v != null) setState(() => _endHour = v);
                                },
                        ),
                      ),
                    ],
                  ),
                ),
              _option(
                'off',
                'Day off / Not available',
                'Parents cannot book new sessions',
                enabled: availabilityReady,
              ),
              const SizedBox(height: 10),
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  onPressed: _saving || !availabilityReady || !appointmentsReady
                      ? null
                      : _save,
                  icon: const Icon(Icons.save_outlined, size: 18),
                  label: Text(_saving ? 'Saving...' : 'Save availability'),
                  style: FilledButton.styleFrom(
                    backgroundColor: purple,
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(25),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _miniStat(String number, String title) => Column(
    children: [
      Text(
        number,
        style: const TextStyle(
          fontWeight: FontWeight.w800,
          fontSize: 18,
          color: ink,
        ),
      ),
      Text(title, style: const TextStyle(fontSize: 10, color: muted)),
    ],
  );

  Widget _option(
    String mode,
    String title,
    String subtitle, {
    required bool enabled,
  }) => InkWell(
    onTap: _saving || !enabled ? null : () => setState(() => _mode = mode),
    child: Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        children: [
          Padding(
            padding: const EdgeInsets.all(12),
            child: Icon(
              _mode == mode
                  ? Icons.radio_button_checked
                  : Icons.radio_button_unchecked,
              color: purple,
            ),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: const TextStyle(
                    fontWeight: FontWeight.w700,
                    fontSize: 13,
                  ),
                ),
                Text(
                  subtitle,
                  style: const TextStyle(color: muted, fontSize: 10),
                ),
              ],
            ),
          ),
        ],
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid == null) {
      return const Scaffold(body: Center(child: Text('Please sign in.')));
    }
    final dateKey = _key(_selected);
    return Scaffold(
      backgroundColor: TherapistColors.background,
      appBar: AppBar(
        title: const Text(
          'Manage Availability',
          style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800),
        ),
        backgroundColor: TherapistColors.background,
        foregroundColor: ink,
        actions: [
          IconButton(
            tooltip: 'Appointment history',
            icon: const Icon(Icons.history),
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute(
                builder: (_) => const AppointmentHistoryScreen(therapist: true),
              ),
            ),
          ),
        ],
      ),
      body: StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
        key: ValueKey('bookings/$uid/$_retryVersion'),
        stream: _appointmentsStream(uid),
        builder: (context, appointmentSnapshot) =>
            StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
              key: ValueKey('availability/$uid/$dateKey/$_retryVersion'),
              stream: _availabilityStream(uid),
              builder: (context, availabilitySnapshot) => ListView(
                key: const PageStorageKey('therapist_schedule_scroll'),
                padding: const EdgeInsets.fromLTRB(16, 6, 16, 28),
                children: [
                  Container(
                    padding: const EdgeInsets.all(19),
                    decoration: BoxDecoration(
                      gradient: const LinearGradient(
                        colors: [Color(0xFF966ABB), Color(0xFF65408B)],
                      ),
                      borderRadius: BorderRadius.circular(23),
                    ),
                    child: const Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                'THERAPIST SCHEDULE',
                                style: TextStyle(
                                  color: Color(0xFFEFE2F8),
                                  fontSize: 10,
                                  letterSpacing: 1,
                                ),
                              ),
                              SizedBox(height: 7),
                              Text(
                                'Your appointments 💜',
                                style: TextStyle(
                                  color: Colors.white,
                                  fontSize: 20,
                                  fontWeight: FontWeight.w800,
                                ),
                              ),
                              SizedBox(height: 5),
                              Text(
                                'Manage bookings and working hours in one place.',
                                style: TextStyle(
                                  color: Color(0xFFF0E5F6),
                                  fontSize: 11,
                                ),
                              ),
                            ],
                          ),
                        ),
                        Icon(
                          Icons.calendar_month_rounded,
                          color: Colors.white,
                          size: 40,
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 19),
                  _appointments(appointmentSnapshot),
                  const SizedBox(height: 17),
                  _heading(
                    'Choose a date',
                    Icons.calendar_today_outlined,
                    subtitle: 'Tap a date to see its bookings and availability',
                  ),
                  TherapistCard(
                    padding: const EdgeInsets.all(7),
                    child: IgnorePointer(
                      ignoring: _saving,
                      child: CalendarDatePicker(
                        key: ValueKey('${_selected.year}-${_selected.month}'),
                        initialDate: _selected,
                        firstDate: _firstDate,
                        lastDate: DateTime(
                          AppointmentService.malaysiaToday().year + 2,
                        ),
                        onDateChanged: (day) => setState(() {
                          _selected = day;
                          _loadedKey = null;
                        }),
                      ),
                    ),
                  ),
                  const SizedBox(height: 18),
                  _availabilityPanel(
                    uid,
                    dateKey,
                    availabilitySnapshot,
                    appointmentSnapshot,
                  ),
                  const SizedBox(height: 12),
                  const Text(
                    'A date without saved hours uses whole-day availability. Booked sessions remain reserved.',
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 11, color: muted),
                  ),
                ],
              ),
            ),
      ),
    );
  }
}

/// Conversation for the specific parent/child attached to a booking.
class _AppointmentChatScreen extends StatefulWidget {
  final String chatId;
  final String childName;
  const _AppointmentChatScreen({required this.chatId, required this.childName});
  @override
  State<_AppointmentChatScreen> createState() => _AppointmentChatScreenState();
}

class _AppointmentChatScreenState extends State<_AppointmentChatScreen> {
  final _controller = TextEditingController();
  bool _sending = false;
  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    final text = _controller.text.trim();
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (text.isEmpty || uid == null || _sending || text.length > 2000) return;
    setState(() => _sending = true);
    try {
      final chat = FirebaseFirestore.instance
          .collection('chats')
          .doc(widget.chatId);
      final batch = FirebaseFirestore.instance.batch();
      batch.set(chat.collection('messages').doc(), {
        'senderId': uid,
        'text': text,
        'createdAt': FieldValue.serverTimestamp(),
      });
      batch.update(chat, {
        'lastMessage': text,
        'updatedAt': FieldValue.serverTimestamp(),
      });
      await batch.commit();
      if (mounted) _controller.clear();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('Cannot send message: $e')));
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: TherapistColors.background,
    appBar: AppBar(
      title: Text('Parent Chat · ${widget.childName}'),
      backgroundColor: TherapistColors.background,
    ),
    body: Column(
      children: [
        Expanded(
          child: StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
            stream: FirebaseFirestore.instance
                .collection('chats')
                .doc(widget.chatId)
                .collection('messages')
                .orderBy('createdAt')
                .snapshots(),
            builder: (context, snap) {
              if (snap.hasError) {
                return Center(
                  child: Text('Unable to load messages: ${snap.error}'),
                );
              }
              if (!snap.hasData) {
                return const Center(child: CircularProgressIndicator());
              }
              final messages = snap.data!.docs;
              if (messages.isEmpty) {
                return const Center(child: Text('No messages yet.'));
              }
              final uid = FirebaseAuth.instance.currentUser?.uid;
              return ListView.builder(
                padding: const EdgeInsets.all(14),
                itemCount: messages.length,
                itemBuilder: (context, index) {
                  final data = messages[index].data();
                  final mine = data['senderId'] == uid;
                  return Align(
                    alignment: mine
                        ? Alignment.centerRight
                        : Alignment.centerLeft,
                    child: Container(
                      margin: const EdgeInsets.only(bottom: 9),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 13,
                        vertical: 10,
                      ),
                      constraints: BoxConstraints(
                        maxWidth: MediaQuery.of(context).size.width * .77,
                      ),
                      decoration: BoxDecoration(
                        color: mine ? const Color(0xFFEAD9F7) : Colors.white,
                        borderRadius: BorderRadius.circular(16),
                      ),
                      child: Text((data['text'] ?? '').toString()),
                    ),
                  );
                },
              );
            },
          ),
        ),
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.all(10),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _controller,
                    maxLines: 3,
                    minLines: 1,
                    decoration: InputDecoration(
                      hintText: 'Message parent...',
                      filled: true,
                      fillColor: Colors.white,
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(24),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                IconButton.filled(
                  onPressed: _sending ? null : _send,
                  style: IconButton.styleFrom(
                    backgroundColor: TherapistColors.purple,
                  ),
                  icon: const Icon(Icons.send_rounded),
                ),
              ],
            ),
          ),
        ),
      ],
    ),
  );
}
