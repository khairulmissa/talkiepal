import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';

import '../services/video_call_service.dart';
import '../shared/call_ringing_screen.dart';
import 'parent_video_call_screen.dart';

class ParentUpcomingAppointments extends StatefulWidget {
  final String? childId;
  final String? therapistId;
  final int limit;

  final Future<void> Function(
    BuildContext context,
    String appointmentId,
  )? onJoinCall;

  const ParentUpcomingAppointments({
    super.key,
    this.childId,
    this.therapistId,
    this.limit = 5,
    this.onJoinCall,
  });

  @override
  State<ParentUpcomingAppointments> createState() =>
      _ParentUpcomingAppointmentsState();
}

class _ParentUpcomingAppointmentsState
    extends State<ParentUpcomingAppointments> {
  static const Color purple = Color(0xFF8154AA);
  static const Color yellow = Color(0xFFFFEFA8);
  static const Color cream = Color(0xFFFFFBF4);

  Timer? _clock;

  DateTime _now = DateTime.now();

  String? _joiningId;
  String? _streamUid;

  Stream<QuerySnapshot<Map<String, dynamic>>>?
      _appointmentStream;

  @override
  void initState() {
    super.initState();

    _clock = Timer.periodic(
      const Duration(seconds: 1),
      (_) {
        if (mounted) {
          setState(() {
            _now = DateTime.now();
          });
        }
      },
    );
  }

  @override
  void dispose() {
    _clock?.cancel();
    super.dispose();
  }

  // ==========================================
  // FIREBASE APPOINTMENT STREAM
  // ==========================================

  Stream<QuerySnapshot<Map<String, dynamic>>>
      _getAppointmentStream(String uid) {
    if (_appointmentStream == null ||
        _streamUid != uid) {
      _streamUid = uid;

      _appointmentStream = FirebaseFirestore.instance
          .collection('appointments')
          .where('parentId', isEqualTo: uid)
          .snapshots();
    }

    return _appointmentStream!;
  }

  // ==========================================
  // DATE AND TIME FORMAT
  // ==========================================

  String _formatDate(DateTime date) {
    const months = [
      'Jan',
      'Feb',
      'Mar',
      'Apr',
      'May',
      'Jun',
      'Jul',
      'Aug',
      'Sep',
      'Oct',
      'Nov',
      'Dec',
    ];

    return '${date.day} '
        '${months[date.month - 1]} '
        '${date.year}';
  }

  String _formatTime(DateTime date) {
    final hour =
        date.hour % 12 == 0 ? 12 : date.hour % 12;

    final minute =
        date.minute.toString().padLeft(2, '0');

    final period = date.hour >= 12 ? 'PM' : 'AM';

    return '$hour:$minute $period';
  }

  // ==========================================
  // COUNTDOWN
  // ==========================================

  String _countdown(DateTime start) {
    final difference = start.difference(_now);

    if (difference.isNegative) {
      return 'Session available now';
    }

    if (difference.inDays > 0) {
      return 'Starts in ${difference.inDays}d '
          '${difference.inHours % 24}h';
    }

    if (difference.inHours > 0) {
      return 'Starts in ${difference.inHours}h '
          '${difference.inMinutes % 60}m';
    }

    if (difference.inMinutes > 0) {
      return 'Starts in ${difference.inMinutes} minutes';
    }

    return 'Starts in ${difference.inSeconds} seconds';
  }

  void _notice(String message) {
    if (!mounted) return;

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  // ==========================================
  // JOIN VIDEO CALL
  // ==========================================

  Future<void> _joinCall(
    QueryDocumentSnapshot<Map<String, dynamic>> doc,
  ) async {
    if (_joiningId != null) return;

    final appointmentId = doc.id;
    final data = doc.data();

    final startAt = data['startAt'];
    final endAt = data['endAt'];

    if (startAt is! Timestamp ||
        endAt is! Timestamp) {
      _notice('Invalid appointment time.');
      return;
    }

    final now = DateTime.now();

    if (now.isBefore(startAt.toDate()) ||
        !now.isBefore(endAt.toDate())) {
      _notice(
        'You can only join during the scheduled session.',
      );
      return;
    }

    setState(() {
      _joiningId = appointmentId;
    });

    String? callId;

    try {
      // Preserve existing dashboard callback.
      if (widget.onJoinCall != null) {
        await widget.onJoinCall!(
          context,
          appointmentId,
        );

        return;
      }

      // Create call directly in Firebase.
      callId = await VideoCallService.startCall(
        appointmentId: appointmentId,
      );

      if (!mounted) {
        await VideoCallService.cancelCall(callId);
        return;
      }

      await CallRingingScreen.waitForOutgoing(
        context: context,
        callId: callId,
        appointment: data,
        callingTherapist: true,
      );

      if (!mounted) return;

      // Request secure token from Agora backend.
      final credentials =
          await VideoCallService.getAgoraToken(
        appointmentId: appointmentId,
        callId: callId,
      );

      if (!mounted) return;

      final therapistName =
          (data['therapistName'] ?? 'Therapist')
              .toString();

      final expiresAt =
          credentials['expiresAt'] as int;

      final sessionEndAt =
          DateTime.fromMillisecondsSinceEpoch(
        expiresAt * 1000,
      );

      // Open existing video call screen.
      await Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => ParentVideoCallScreen(
            appId: credentials['appId'] as String,
            token: credentials['token'] as String,
            channelName:
                credentials['channelName'] as String,
            uid: credentials['uid'] as int,
            therapistName: therapistName,
            sessionEndAt: sessionEndAt,
          ),
        ),
      );
    } on OutgoingCallCancelled {
      // Existing cleanup cancels the ringing call or ends an accepted one.
    } catch (e) {
      _notice('Unable to join video call: $e');
    } finally {
      // Clean up the call when the screen closes
      // or the connection fails.
      if (callId != null) {
        try {
          final call =
              await VideoCallService.getCall(callId);

          final status = call['status'];

          if (status == 'ringing') {
            await VideoCallService.cancelCall(callId);
          } else if (status == 'accepted') {
            await VideoCallService.endCall(callId);
          }
        } catch (e) {
          debugPrint('CALL CLEANUP ERROR: $e');
        }
      }

      if (mounted) {
        setState(() {
          _joiningId = null;
        });
      }
    }
  }

  // ==========================================
  // BUILD APPOINTMENTS
  // ==========================================

  @override
  Widget build(BuildContext context) {
    final uid =
        FirebaseAuth.instance.currentUser?.uid;

    if (uid == null) {
      return const Text(
        'Please sign in to view sessions.',
      );
    }

    if (widget.childId == null ||
        widget.childId!.isEmpty) {
      return const Text(
        'Select a child to see their appointments.',
      );
    }

    return StreamBuilder<
        QuerySnapshot<Map<String, dynamic>>>(
      stream: _getAppointmentStream(uid),
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return Padding(
            padding: const EdgeInsets.all(12),
            child: Text(
              'Cannot load appointments: '
              '${snapshot.error}',
              style: const TextStyle(
                color: Colors.red,
                fontSize: 12,
              ),
            ),
          );
        }

        if (!snapshot.hasData) {
          return const Center(
            child: Padding(
              padding: EdgeInsets.all(16),
              child: CircularProgressIndicator(
                color: purple,
              ),
            ),
          );
        }

        final docs = snapshot.data!.docs
            .where((doc) {
          final data = doc.data();

          if (data['childId'] != widget.childId) {
            return false;
          }

          if (widget.therapistId != null &&
              data['therapistId'] !=
                  widget.therapistId) {
            return false;
          }

          final status = data['status'];

          if (status != 'booked' &&
              status != 'confirmed') {
            return false;
          }

          final start = data['startAt'];
          final end = data['endAt'];

          if (start is! Timestamp ||
              end is! Timestamp) {
            return false;
          }

          if (!end.toDate().isAfter(start.toDate())) {
            return false;
          }

          return end.toDate().isAfter(_now);
        }).toList()
          ..sort(
            (a, b) =>
                (a.data()['startAt'] as Timestamp)
                    .compareTo(
              b.data()['startAt'] as Timestamp,
            ),
          );

        if (docs.isEmpty) {
          return _emptyState();
        }

        return Column(
          children: [
            for (final doc in docs.take(widget.limit))
              _appointmentTile(doc),
          ],
        );
      },
    );
  }

  // ==========================================
  // EMPTY STATE
  // ==========================================

  Widget _emptyState() {
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(top: 12),
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: cream,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: const Color(0xFFE9E1EE),
        ),
      ),
      child: const Column(
        children: [
          Icon(
            Icons.calendar_month_outlined,
            color: purple,
            size: 36,
          ),
          SizedBox(height: 10),
          Text(
            'No upcoming appointments',
            style: TextStyle(
              fontWeight: FontWeight.bold,
              fontSize: 14,
            ),
          ),
          SizedBox(height: 5),
          Text(
            'Your booked therapy sessions '
            'will appear here.',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 12,
              color: Colors.black54,
            ),
          ),
        ],
      ),
    );
  }

  // ==========================================
  // APPOINTMENT CARD
  // ==========================================

  Widget _appointmentTile(
    QueryDocumentSnapshot<Map<String, dynamic>> doc,
  ) {
    final data = doc.data();

    final start =
        (data['startAt'] as Timestamp).toDate();

    final end =
        (data['endAt'] as Timestamp).toDate();

    final canJoin =
        !_now.isBefore(start) &&
        _now.isBefore(end);

    final joining = _joiningId == doc.id;

    final duration =
        end.difference(start).inMinutes;

    final therapistName =
        (data['therapistName'] ?? 'Therapist')
            .toString();

    final childName =
        (data['childName'] ?? 'Child').toString();

    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(top: 12),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: canJoin
              ? purple
              : const Color(0xFFE9E1EE),
        ),
        boxShadow: const [
          BoxShadow(
            color: Color(0x0D000000),
            blurRadius: 8,
            offset: Offset(0, 3),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 50,
                height: 50,
                decoration: BoxDecoration(
                  color: yellow,
                  borderRadius:
                      BorderRadius.circular(13),
                ),
                child: const Icon(
                  Icons.calendar_month_rounded,
                  color: purple,
                  size: 26,
                ),
              ),

              const SizedBox(width: 12),

              Expanded(
                child: Column(
                  crossAxisAlignment:
                      CrossAxisAlignment.start,
                  children: [
                    Text(
                      therapistName,
                      style: const TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 15,
                      ),
                    ),

                    const SizedBox(height: 4),

                    Text(
                      'Child: $childName',
                      style: const TextStyle(
                        fontSize: 12,
                        color: Colors.black54,
                      ),
                    ),
                  ],
                ),
              ),

              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 5,
                ),
                decoration: BoxDecoration(
                  color: canJoin
                      ? const Color(0xFFE3F3E7)
                      : const Color(0xFFF0E7F8),
                  borderRadius:
                      BorderRadius.circular(20),
                ),
                child: Text(
                  canJoin ? 'Live' : 'Booked',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.bold,
                    color: canJoin
                        ? Colors.green.shade700
                        : purple,
                  ),
                ),
              ),
            ],
          ),

          const SizedBox(height: 14),

          _infoRow(
            Icons.event_outlined,
            _formatDate(start),
          ),

          const SizedBox(height: 7),

          _infoRow(
            Icons.access_time_rounded,
            '${_formatTime(start)} – '
            '${_formatTime(end)}',
          ),

          const SizedBox(height: 7),

          _infoRow(
            Icons.timelapse_rounded,
            '$duration minutes',
          ),

          const SizedBox(height: 12),

          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: canJoin
                  ? const Color(0xFFE3F3E7)
                  : cream,
              borderRadius:
                  BorderRadius.circular(10),
            ),
            child: Text(
              canJoin
                  ? 'Your therapy session is available now.'
                  : _countdown(start),
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w500,
                color: canJoin
                    ? Colors.green.shade700
                    : purple,
              ),
            ),
          ),

          const SizedBox(height: 12),

          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              onPressed: canJoin &&
                      !joining &&
                      _joiningId == null
                  ? () => _joinCall(doc)
                  : null,
              icon: joining
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    )
                  : const Icon(
                      Icons.videocam_rounded,
                      size: 20,
                    ),
              label: Text(
                joining
                    ? 'Connecting...'
                    : canJoin
                        ? 'Join Video Call'
                        : 'Not Yet Available',
              ),
              style: FilledButton.styleFrom(
                backgroundColor: purple,
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(
                  vertical: 13,
                ),
                shape: RoundedRectangleBorder(
                  borderRadius:
                      BorderRadius.circular(12),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _infoRow(
    IconData icon,
    String text,
  ) {
    return Row(
      children: [
        Icon(
          icon,
          size: 17,
          color: purple,
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            text,
            style: const TextStyle(
              fontSize: 12,
              color: Colors.black87,
            ),
          ),
        ),
      ],
    );
  }
}
