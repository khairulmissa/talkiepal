import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';

import '../services/video_call_service.dart';
import 'parent_video_call_screen.dart';

/// Mount once on the parent Home route, not separately on every tab.
/// Home remains mounted while other parent pages are pushed above it.
class ParentIncomingCallListener extends StatefulWidget {
  const ParentIncomingCallListener({
    super.key,
    required this.child,
  });

  final Widget child;

  @override
  State<ParentIncomingCallListener> createState() =>
      _ParentIncomingCallListenerState();
}

class _ParentIncomingCallListenerState
    extends State<ParentIncomingCallListener> with WidgetsBindingObserver {
  static const _purple = Color(0xFF8154AA);
  static const _ringingLimit = Duration(seconds: 65);

  // An extra safeguard if two parent Home routes are accidentally mounted.
  static final Set<String> _handlingUsers = <String>{};

  StreamSubscription<User?>? _authSubscription;
  StreamSubscription<QuerySnapshot<Map<String, dynamic>>>? _incomingSubscription;
  List<QueryDocumentSnapshot<Map<String, dynamic>>> _pending = [];
  final Set<String> _handled = <String>{};

  String? _uid;
  bool _busy = false;
  bool _foreground = true;
  Route<dynamic>? _ownedRoute;

  bool _sameUser(String uid) =>
      mounted && _uid == uid && FirebaseAuth.instance.currentUser?.uid == uid;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    _foreground = lifecycle == null || lifecycle == AppLifecycleState.resumed;

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _authSubscription = FirebaseAuth.instance.authStateChanges().listen(
        _bindUser,
        onError: (Object error) {
          debugPrint('Parent call authentication listener error: $error');
        },
      );
    });
  }

  void _bindUser(User? user) {
    final uid = user?.uid;
    if (_uid == uid) return;

    _uid = uid;
    _pending = [];
    _handled.clear();
    final previous = _incomingSubscription;
    _incomingSubscription = null;
    if (previous != null) unawaited(previous.cancel());
    _closeOwnedRoute();

    if (uid == null || !mounted) return;
    _incomingSubscription = VideoCallService.incomingCalls().listen(
      (snapshot) {
        if (!_sameUser(uid)) return;
        _pending = snapshot.docs.where((doc) {
          final data = doc.data();
          return data['receiverId'] == uid &&
              data['parentId'] == uid &&
              data['callerRole'] == 'therapist' &&
              data['status'] == 'ringing' &&
              !doc.metadata.hasPendingWrites;
        }).toList();

        _handled.retainAll(_pending.map((doc) => doc.id));
        _pending.sort((a, b) {
          final x = a.data()['createdAt'];
          final y = b.data()['createdAt'];
          if (x is Timestamp && y is Timestamp) return x.compareTo(y);
          return a.id.compareTo(b.id);
        });
        _drain();
      },
      onError: (Object error) {
        debugPrint('Parent incoming call listener error: $error');
        if (mounted && _sameUser(uid)) {
          _notice('Unable to receive video calls. Check Firebase access.');
        }
      },
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    if (_foreground) _drain();
  }

  void _drain() {
    final uid = _uid;
    if (uid == null || !_sameUser(uid) || !_foreground || _busy) return;
    if (_handlingUsers.contains(uid)) return;

    for (final doc in _pending) {
      if (_handled.contains(doc.id)) continue;
      _handled.add(doc.id);
      _busy = true;
      _handlingUsers.add(uid);
      unawaited(_receive(uid, doc.id));
      break;
    }
  }

  Future<void> _receive(String uid, String callId) async {
    var accepted = false;
    try {
      // Do not trust an old offline ringing snapshot.
      final db = FirebaseFirestore.instance;
      final callDoc = await db.collection('video_calls').doc(callId)
          .get(const GetOptions(source: Source.server))
          .timeout(const Duration(seconds: 12));
      if (!_sameUser(uid)) return;

      final call = callDoc.data();
      if (call == null ||
          call['status'] != 'ringing' ||
          call['receiverId'] != uid ||
          call['parentId'] != uid ||
          call['callerRole'] != 'therapist') {
        return;
      }

      final appointmentId = call['appointmentId'];
      if (appointmentId is! String || appointmentId.isEmpty) return;
      final appointmentDoc = await db.collection('appointments')
          .doc(appointmentId).get(const GetOptions(source: Source.server))
          .timeout(const Duration(seconds: 12));
      if (!_sameUser(uid)) return;

      final appointment = appointmentDoc.data();
      if (appointment == null ||
          appointment['parentId'] != uid ||
          appointment['therapistId'] != call['therapistId'] ||
          appointment['therapistId'] != call['callerId'] ||
          appointment['childId'] != call['childId'] ||
          appointment['activeCallId'] != callId) {
        return;
      }

      final start = appointment['startAt'];
      final end = appointment['endAt'];
      final created = call['createdAt'];
      final now = DateTime.now();
      if (start is! Timestamp ||
          end is! Timestamp ||
          created is! Timestamp ||
          !end.toDate().isAfter(start.toDate()) ||
          now.isBefore(start.toDate()) ||
          !now.isBefore(end.toDate()) ||
          !['booked', 'confirmed'].contains(appointment['status'])) {
        await _declineIfRinging(uid, callId);
        return;
      }

      final ringingEnd = created.toDate().add(_ringingLimit);
      final deadline = ringingEnd.isBefore(end.toDate())
          ? ringingEnd : end.toDate();
      final wait = deadline.difference(now);
      if (wait <= Duration.zero) {
        await _declineIfRinging(uid, callId);
        return;
      }

      // If the app goes into the background during the server reads,
      // defer the prompt instead of displaying a dialog over another app.
      if (!_foreground) {
        _handled.remove(callId);
        return;
      }
      if (!mounted || !_sameUser(uid)) return;

      final therapistName = _displayName(appointment['therapistName'], 'Therapist');
      final childName = _displayName(appointment['childName'], 'Your child');

      final answer = await _askToAccept(
        callId: callId,
        therapistName: therapistName,
        childName: childName,
        wait: wait,
      );
      if (!_sameUser(uid)) return;

      if (answer != true) {
        await _declineIfRinging(uid, callId);
        return;
      }

      // Only a receiver may accept, and the service revalidates the
      // appointment and activeCallId in a Firestore transaction.
      await VideoCallService.acceptCall(callId);
      accepted = true;
      if (!_sameUser(uid)) return;

      final credentials = await VideoCallService.getAgoraToken(
        appointmentId: appointmentId,
        callId: callId,
      );
      if (!mounted || !_sameUser(uid)) return;

      if (!_foreground) {
        throw StateError('App is not active. Please try the call again.');
      }

      await _openVideo(callId, therapistName, credentials);
    } catch (error) {
      debugPrint('Parent incoming call error: $error');
      if (_sameUser(uid)) {
        _notice('Unable to connect to the therapy video call.');
      }
    } finally {
      // A failed token request, session exit, or remote hangup must not
      // leave an accepted call occupying the appointment lock.
      if (accepted && FirebaseAuth.instance.currentUser?.uid == uid) {
        try {
          final call = await VideoCallService.getCall(callId);
          if (call['status'] == 'accepted') {
            await VideoCallService.endCall(callId);
          }
        } catch (error) {
          debugPrint('Parent call cleanup error: $error');
        }
      }

      _handlingUsers.remove(uid);
      _busy = false;
      if (mounted) _drain();
    }
  }

  String _displayName(dynamic value, String fallback) {
    if (value is! String || value.trim().isEmpty) return fallback;
    return value.trim();
  }

  Future<void> _declineIfRinging(String uid, String callId) async {
    if (!_sameUser(uid)) return;
    try {
      final call = await VideoCallService.getCall(callId);
      if (_sameUser(uid) &&
          call['receiverId'] == uid &&
          call['status'] == 'ringing') {
        await VideoCallService.declineCall(callId);
      }
    } catch (error) {
      // It is normal for the caller to cancel at the same moment.
      debugPrint('Parent call decline/timeout: $error');
    }
  }

  Future<bool?> _askToAccept({
    required String callId,
    required String therapistName,
    required String childName,
    required Duration wait,
  }) async {
    final navigator = Navigator.of(context, rootNavigator: true);
    final route = DialogRoute<bool>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => AlertDialog(
        icon: const Icon(Icons.video_call_rounded, color: _purple, size: 42),
        title: const Text('Incoming therapy call'),
        content: Text(
          '$therapistName is calling for $childName.',
          textAlign: TextAlign.center,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Decline'),
          ),
          FilledButton.icon(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            style: FilledButton.styleFrom(backgroundColor: _purple),
            icon: const Icon(Icons.videocam_rounded),
            label: const Text('Accept'),
          ),
        ],
      ),
    );
    _ownedRoute = route;
    final result = navigator.push<bool>(route);

    // Close this exact dialog when the caller cancels, not the page below.
    final subscription = _watchRoute(callId, route, 'ringing');
    final timer = Timer(wait, () => _removeRoute(route));

    try {
      return await result;
    } finally {
      timer.cancel();
      await subscription.cancel();
      if (identical(_ownedRoute, route)) _ownedRoute = null;
    }
  }

  Future<void> _openVideo(
    String callId,
    String therapistName,
    Map<String, dynamic> credentials,
  ) async {
    final navigator = Navigator.of(context, rootNavigator: true);
    final route = MaterialPageRoute<void>(
      builder: (_) => ParentVideoCallScreen(
        appId: credentials['appId'] as String,
        token: credentials['token'] as String,
        channelName: credentials['channelName'] as String,
        uid: credentials['uid'] as int,
        therapistName: therapistName,
        sessionEndAt: DateTime.fromMillisecondsSinceEpoch(
          (credentials['expiresAt'] as int) * 1000,
        ),
      ),
    );

    _ownedRoute = route;
    final result = navigator.push<void>(route);
    final subscription = _watchRoute(callId, route, 'accepted');

    try {
      await result;
    } finally {
      await subscription.cancel();
      if (identical(_ownedRoute, route)) _ownedRoute = null;
    }
  }

  StreamSubscription<DocumentSnapshot<Map<String, dynamic>>> _watchRoute(
    String callId,
    Route<dynamic> route,
    String expectedStatus,
  ) {
    return VideoCallService.watchCall(callId).listen(
      (snapshot) {
        if (snapshot.metadata.isFromCache ||
            snapshot.metadata.hasPendingWrites) {
          return;
        }
        if (!snapshot.exists || snapshot.data()?['status'] != expectedStatus) {
          _removeRoute(route);
        }
      },
      onError: (Object error) {
        debugPrint('Parent call status listener error: $error');
        _removeRoute(route);
      },
    );
  }

  void _removeRoute(Route<dynamic> route) {
    final navigator = route.navigator;
    if (route.isActive && navigator != null && navigator.mounted) {
      navigator.removeRoute(route);
    }
  }

  void _closeOwnedRoute() {
    final route = _ownedRoute;
    if (route != null) {
      // Avoid mutating a Navigator while it is rebuilding or disposing.
      WidgetsBinding.instance.addPostFrameCallback((_) => _removeRoute(route));
      WidgetsBinding.instance.ensureVisualUpdate();
    }
  }

  void _notice(String message) {
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _uid = null;
    final auth = _authSubscription;
    final incoming = _incomingSubscription;
    if (auth != null) unawaited(auth.cancel());
    if (incoming != null) unawaited(incoming.cancel());
    _closeOwnedRoute();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
