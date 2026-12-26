import 'dart:async';
import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:http/http.dart' as http;

class VideoCallService {
  static final FirebaseFirestore _db =
      FirebaseFirestore.instance;

  static const String _baseUrl = String.fromEnvironment(
    'TALKIEPAL_API_URL',
    defaultValue: 'http://10.0.2.2:8000',
  );

  static const List<String> _activeStatuses = [
    'booked',
    'confirmed',
  ];

  static String get _uid {
    final uid = FirebaseAuth.instance.currentUser?.uid;

    if (uid == null) {
      throw Exception('Please sign in first.');
    }

    return uid;
  }

  // ==========================================
  // VALIDATE APPOINTMENT
  // ==========================================

  static void _validateAppointment(
    Map<String, dynamic> data,
    String uid,
  ) {
    final parentId = data['parentId'];
    final therapistId = data['therapistId'];
    final childId = data['childId'];

    if (parentId is! String ||
        therapistId is! String ||
        childId is! String ||
        parentId.isEmpty ||
        therapistId.isEmpty ||
        childId.isEmpty ||
        parentId == therapistId) {
      throw Exception('Invalid appointment participants.');
    }

    if (!_activeStatuses.contains(data['status'])) {
      throw Exception('Appointment is not active.');
    }

    if (uid != parentId && uid != therapistId) {
      throw Exception(
        'You are not part of this appointment.',
      );
    }

    final startAt = data['startAt'];
    final endAt = data['endAt'];

    if (startAt is! Timestamp || endAt is! Timestamp) {
      throw Exception('Appointment time is missing.');
    }

    final start = startAt.toDate();
    final end = endAt.toDate();
    final now = DateTime.now();

    if (!end.isAfter(start)) {
      throw Exception('Invalid appointment time.');
    }

    if (now.isBefore(start) || !now.isBefore(end)) {
      throw Exception(
        'You can only call during the scheduled session.',
      );
    }
  }

  // ==========================================
  // START VIDEO CALL
  // ==========================================

  static Future<String> startCall({
    required String appointmentId,
  }) async {
    final uid = _uid;

    final appointmentRef = _db
        .collection('appointments')
        .doc(appointmentId);

    final callRef = _db.collection('video_calls').doc();

    return _db.runTransaction<String>((tx) async {
      final appointment = await tx.get(appointmentRef);

      if (!appointment.exists) {
        throw Exception('Appointment not found.');
      }

      final data = appointment.data()!;

      _validateAppointment(data, uid);

      final parentId = data['parentId'] as String;
      final therapistId = data['therapistId'] as String;
      final childId = data['childId'] as String;

      final activeCallId = data['activeCallId'];

      if (activeCallId is String &&
          activeCallId.isNotEmpty) {
        final activeCall = await tx.get(
          _db.collection('video_calls').doc(activeCallId),
        );

        if (activeCall.exists) {
          final activeStatus =
              activeCall.data()?['status'];

          if (activeStatus == 'ringing' ||
              activeStatus == 'accepted') {
            throw Exception(
              'A video call is already in progress.',
            );
          }
        }
      }

      final isParent = uid == parentId;

      final receiverId =
          isParent ? therapistId : parentId;

      tx.set(callRef, {
        'appointmentId': appointmentId,
        'parentId': parentId,
        'therapistId': therapistId,
        'childId': childId,
        'callerId': uid,
        'callerRole': isParent ? 'parent' : 'therapist',
        'receiverId': receiverId,
        'status': 'ringing',
        'createdAt': FieldValue.serverTimestamp(),
        'answeredAt': null,
        'endedAt': null,
      });

      tx.update(appointmentRef, {
        'activeCallId': callRef.id,
      });

      return callRef.id;
    });
  }

  // ==========================================
  // LISTEN FOR INCOMING CALLS
  // ==========================================

  static Stream<QuerySnapshot<Map<String, dynamic>>>
      incomingCalls() {
    return _db
        .collection('video_calls')
        .where('receiverId', isEqualTo: _uid)
        .where('status', isEqualTo: 'ringing')
        .snapshots();
  }

  // ==========================================
  // WATCH INDIVIDUAL CALL
  // ==========================================

  static Stream<DocumentSnapshot<Map<String, dynamic>>>
      watchCall(String callId) {
    return _db
        .collection('video_calls')
        .doc(callId)
        .snapshots(includeMetadataChanges: true);
  }

  // ==========================================
  // GET CALL DETAILS
  // ==========================================

  static Future<Map<String, dynamic>> getCall(
    String callId,
  ) async {
    final uid = _uid;

    final snapshot = await _db
        .collection('video_calls')
        .doc(callId)
        .get();

    if (!snapshot.exists) {
      throw Exception('Video call not found.');
    }

    final data = snapshot.data()!;

    if (uid != data['callerId'] &&
        uid != data['receiverId']) {
      throw Exception('Unauthorized video call.');
    }

    return data;
  }

  // ==========================================
  // UPDATE CALL STATUS
  // ==========================================

  static Future<void> _updateCallStatus({
    required String callId,
    required String newStatus,
  }) async {
    final uid = _uid;

    final callRef =
        _db.collection('video_calls').doc(callId);

    await _db.runTransaction((tx) async {
      final snapshot = await tx.get(callRef);

      if (!snapshot.exists) {
        throw Exception('Video call not found.');
      }

      final data = snapshot.data()!;

      final callerId = data['callerId'];
      final receiverId = data['receiverId'];
      final currentStatus = data['status'];

      if (uid != callerId && uid != receiverId) {
        throw Exception('Unauthorized call action.');
      }

      if (currentStatus == newStatus) {
        return;
      }

      final appointmentId = data['appointmentId'];

      if (appointmentId is! String ||
          appointmentId.isEmpty) {
        throw Exception('Invalid appointment ID.');
      }

      final appointmentRef = _db
          .collection('appointments')
          .doc(appointmentId);

      final appointment = await tx.get(appointmentRef);

      // Only receiver can accept or decline.
      if (newStatus == 'accepted' ||
          newStatus == 'declined') {
        if (uid != receiverId ||
            currentStatus != 'ringing') {
          throw Exception('Invalid call action.');
        }
      }

      // Only caller can cancel.
      if (newStatus == 'cancelled') {
        if (uid != callerId ||
            currentStatus != 'ringing') {
          throw Exception('Unable to cancel this call.');
        }
      }

      // Either participant can end an accepted call.
      if (newStatus == 'ended') {
        if (currentStatus != 'accepted') {
          throw Exception('Call is not active.');
        }
      }

      // Revalidate appointment before accepting.
      if (newStatus == 'accepted') {
        if (!appointment.exists) {
          throw Exception('Appointment not found.');
        }

        final appointmentData = appointment.data()!;

        _validateAppointment(appointmentData, uid);

        if (appointmentData['activeCallId'] != callId) {
          throw Exception('This is not the active call.');
        }

        if (appointmentData['parentId'] !=
                data['parentId'] ||
            appointmentData['therapistId'] !=
                data['therapistId'] ||
            appointmentData['childId'] !=
                data['childId']) {
          throw Exception(
            'Call does not match appointment.',
          );
        }
      }

      final isFinished = [
        'declined',
        'cancelled',
        'ended',
      ].contains(newStatus);

      tx.update(callRef, {
        'status': newStatus,

        if (newStatus == 'accepted')
          'answeredAt': FieldValue.serverTimestamp(),

        if (isFinished)
          'endedAt': FieldValue.serverTimestamp(),
      });

      // Release active call lock.
      if (isFinished &&
          appointment.exists &&
          appointment.data()?['activeCallId'] == callId) {
        tx.update(appointmentRef, {
          'activeCallId': FieldValue.delete(),
        });
      }
    });
  }

  // ==========================================
  // ACCEPT CALL
  // ==========================================

  static Future<void> acceptCall(String callId) {
    return _updateCallStatus(
      callId: callId,
      newStatus: 'accepted',
    );
  }

  // ==========================================
  // DECLINE CALL
  // ==========================================

  static Future<void> declineCall(String callId) {
    return _updateCallStatus(
      callId: callId,
      newStatus: 'declined',
    );
  }

  // ==========================================
  // CANCEL CALL
  // ==========================================

  static Future<void> cancelCall(String callId) {
    return _updateCallStatus(
      callId: callId,
      newStatus: 'cancelled',
    );
  }

  // ==========================================
  // END CALL
  // ==========================================

  static Future<void> endCall(String callId) {
    return _updateCallStatus(
      callId: callId,
      newStatus: 'ended',
    );
  }

  // ==========================================
  // WAIT FOR CALL ACCEPTANCE
  // ==========================================

  static Future<void> waitForAcceptance(
    String callId, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    final completer = Completer<void>();

    final subscription = watchCall(callId).listen(
      (snapshot) {
        if (completer.isCompleted) return;

        if (snapshot.metadata.hasPendingWrites ||
            snapshot.metadata.isFromCache) {
          return;
        }

        if (!snapshot.exists) {
          completer.completeError(
            Exception('Video call not found.'),
          );
          return;
        }

        final status = snapshot.data()?['status'];

        if (status == 'ringing') return;

        if (status == 'accepted') {
          completer.complete();
          return;
        }

        if (status == 'declined') {
          completer.completeError(
            Exception('The receiver declined the call.'),
          );
          return;
        }

        if (status == 'cancelled') {
          completer.completeError(
            Exception('The call was cancelled.'),
          );
          return;
        }

        completer.completeError(
          Exception('The call is no longer active.'),
        );
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!completer.isCompleted) {
          completer.completeError(error, stackTrace);
        }
      },
    );

    try {
      await completer.future.timeout(timeout);
    } on TimeoutException {
      try {
        await cancelCall(callId);
      } catch (_) {
        final call = await getCall(callId);

        if (call['status'] == 'accepted') {
          return;
        }

        if (call['status'] == 'ringing') {
          rethrow;
        }
      }

      throw Exception('No answer. Please try again.');
    } finally {
      await subscription.cancel();
    }
  }

  // ==========================================
  // REQUEST SECURE AGORA TOKEN
  // ==========================================

  static Future<Map<String, dynamic>> getAgoraToken({
    required String appointmentId,
    required String callId,
  }) async {
    final user = FirebaseAuth.instance.currentUser;

    if (user == null) {
      throw Exception('Please sign in first.');
    }

    final firebaseToken = await user.getIdToken();

    if (firebaseToken == null ||
        firebaseToken.isEmpty) {
      throw Exception('Unable to authenticate user.');
    }

    final url = Uri.parse(
      '$_baseUrl/agora/token/'
      '${Uri.encodeComponent(appointmentId)}',
    ).replace(
      queryParameters: {
        'callId': callId,
      },
    );

    final response = await http.get(
      url,
      headers: {
        'Authorization': 'Bearer $firebaseToken',
        'Accept': 'application/json',
      },
    ).timeout(const Duration(seconds: 20));

    if (response.statusCode != 200) {
      String message =
          'Unable to connect to video session.';

      try {
        final error = jsonDecode(response.body);

        if (error is Map &&
            error['detail'] is String) {
          message = error['detail'] as String;
        }
      } catch (_) {
        // Keep default error message.
      }

      throw Exception(
        '$message (${response.statusCode})',
      );
    }

    final data = jsonDecode(response.body);

    if (data is! Map<String, dynamic> ||
        data['appId'] is! String ||
        data['token'] is! String ||
        data['channelName'] is! String ||
        data['uid'] is! int ||
        data['expiresAt'] is! int ||
        data['appointmentId'] != appointmentId ||
        data['callId'] != callId) {
      throw Exception('Invalid Agora credentials.');
    }

    return data;
  }

  // ==========================================
  // START CALL AND WAIT FOR ACCEPTANCE
  // ==========================================

  static Future<Map<String, dynamic>>
      startVideoCallAndWait({
    required String appointmentId,
  }) async {
    final callId = await startCall(
      appointmentId: appointmentId,
    );

    try {
      await waitForAcceptance(callId);

      return await getAgoraToken(
        appointmentId: appointmentId,
        callId: callId,
      );
    } catch (_) {
      try {
        final call = await getCall(callId);

        if (call['status'] == 'ringing') {
          await cancelCall(callId);
        } else if (call['status'] == 'accepted') {
          await endCall(callId);
        }
      } catch (_) {
        // Preserve original error.
      }

      rethrow;
    }
  }
}