import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';

import 'therapist_ai_chat_screen.dart';
import 'therapist_parent_chat_screen.dart';
import 'therapist_patients_screen.dart';
import 'therapist_profile_screen.dart';
import 'therapist_schedule_screen.dart';
import 'therapist_ui.dart';
import 'therapist_tasks_screen.dart';
import '../config/api_config.dart';
import '../shared/notification_screen.dart';
import '../services/notification_service.dart';
import '../services/video_call_service.dart';
import '../shared/call_ringing_screen.dart';
import '../services/call_ringtone_service.dart';
import '../parent/parent_video_call_screen.dart';

const String kTherapistDashboardApiBaseUrl = ApiConfig.baseUrl;

class _DashboardChildPhoto extends StatefulWidget {
  final String parentId;
  final String childId;
  const _DashboardChildPhoto({required this.parentId, required this.childId});

  @override
  State<_DashboardChildPhoto> createState() => _DashboardChildPhotoState();
}

class _DashboardChildPhotoState extends State<_DashboardChildPhoto> {
  late Future<String?> _url;

  @override
  void initState() {
    super.initState();
    _url = _load();
  }

  @override
  void didUpdateWidget(covariant _DashboardChildPhoto oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.parentId != widget.parentId ||
        oldWidget.childId != widget.childId) {
      _url = _load();
    }
  }

  Future<String?> _load() async {
    if (widget.parentId.isEmpty || widget.childId.isEmpty) return null;
    final token = await FirebaseAuth.instance.currentUser?.getIdToken();
    if (token == null) return null;
    final client = HttpClient();
    try {
      final uri = Uri.parse(
        '$kTherapistDashboardApiBaseUrl/therapist/parents/'
        '${Uri.encodeComponent(widget.parentId)}/children/'
        '${Uri.encodeComponent(widget.childId)}/photo',
      );
      final request = await client.getUrl(uri);
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      final response = await request.close();
      final body = await utf8.decoder.bind(response).join();
      if (response.statusCode != 200) {
        debugPrint('Dashboard child photo HTTP ${response.statusCode}: $body');
        return null;
      }
      final data = jsonDecode(body);
      final url = data is Map ? data['url'] : null;
      return url is String && url.startsWith('https://') ? url : null;
    } catch (error) {
      debugPrint('Dashboard child photo error: $error');
      return null;
    } finally {
      client.close();
    }
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<String?>(
      future: _url,
      builder: (context, snapshot) => CircleAvatar(
        radius: 22,
        backgroundColor: const Color(0xFFFFF1C9),
        backgroundImage: snapshot.data != null
            ? NetworkImage(snapshot.data!)
            : null,
        onBackgroundImageError: snapshot.data != null
            ? (error, stack) =>
                  debugPrint('Dashboard child image error: $error')
            : null,
        child: snapshot.data == null
            ? const Icon(
                Icons.child_care_rounded,
                color: TherapistColors.purple,
              )
            : null,
      ),
    );
  }
}

/// Therapist dashboard backed by the collections currently used in TalkiePal:
/// chats (therapistId) and appointments (therapistId).
/// A chat is a temporary patient-list source, NOT proof of clinical assignment.
class TherapistDashboard extends StatefulWidget {
  const TherapistDashboard({super.key});

  @override
  State<TherapistDashboard> createState() => _TherapistDashboardState();
}

class _TherapistDashboardState extends State<TherapistDashboard> {
  bool _initialNotificationHandled = false;

  String? _callUserId;
  StreamSubscription<QuerySnapshot<Map<String, dynamic>>>? _incomingSubscription;
  bool _callBusy = false;
  String? _streamUid;
  Stream<DocumentSnapshot<Map<String, dynamic>>>? _accountStream;
  Stream<DocumentSnapshot<Map<String, dynamic>>>? _profileStream;
  Route<dynamic>? _callRoute;
  Future<TherapistTaskReport>? _tasksFuture;
  String? _tasksUid;

  bool _canHandleCalls(String uid) =>
      mounted &&
      _callUserId == uid &&
      FirebaseAuth.instance.currentUser?.uid == uid;

  // Listen only for a signed-in, verified, active therapist.
  void _syncCallListener(String? uid) {
    if (_callUserId == uid) return;
    _callUserId = uid;
    final old = _incomingSubscription;
    _incomingSubscription = null;
    if (old != null) unawaited(old.cancel());

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _callUserId != uid) return;
      final route = _callRoute;
      if (route != null && route.isActive) {
        route.navigator?.removeRoute(route);
      }
      if (uid == null || _incomingSubscription != null ||
          !_canHandleCalls(uid)) {
        return;
      }
      _incomingSubscription = VideoCallService.incomingCalls().listen(
        (snapshot) {
          if (!_canHandleCalls(uid) || _callBusy) return;
          for (final doc in snapshot.docs) {
            final data = doc.data();
            if (data['receiverId'] == uid &&
                data['status'] == 'ringing') {
              unawaited(_handleIncomingCall(uid, doc.id, data));
              break;
            }
          }
        },
        onError: (Object error) {
          if (mounted && _canHandleCalls(uid)) {
            _toast(context, 'Unable to receive calls. Check Firestore access.');
          }
          debugPrint('Incoming call listener error: $error');
        },
      );
    });
  }

  @override
  void dispose() {
    final subscription = _incomingSubscription;
    if (subscription != null) unawaited(subscription.cancel());
    _callUserId = null;
    final route = _callRoute;
    if (route != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (route.isActive) route.navigator?.removeRoute(route);
      });
    }
    super.dispose();
  }

  Future<Map<String, dynamic>> _loadSession(
    String uid,
    String appointmentId,
  ) async {
    final doc = await FirebaseFirestore.instance
        .collection('appointments')
        .doc(appointmentId)
        .get(const GetOptions(source: Source.server));
    final data = doc.data();
    if (data == null || data['therapistId'] != uid ||
        !_activeAppointment(data) || !_sessionIsOpen(data, DateTime.now())) {
      throw StateError('This appointment is not currently available.');
    }
    return data;
  }

  Future<void> _joinAppointment(
    String uid,
    String appointmentId,
  ) async {
    if (!_canHandleCalls(uid) || _callBusy) return;
    setState(() => _callBusy = true);
    String? callId;
    try {
      final appointment = await _loadSession(uid, appointmentId);
      if (!_canHandleCalls(uid)) return;
      callId = await VideoCallService.startCall(
        appointmentId: appointmentId,
      );
      if (!_canHandleCalls(uid)) return;
      if (!mounted) return;
      await CallRingingScreen.waitForOutgoing(
        context: context,
        callId: callId,
        appointment: appointment,
        callingTherapist: false,
        onRoute: (route) => _callRoute = route,
      );
      if (!_canHandleCalls(uid)) return;
      await _openAcceptedCall(uid, appointmentId, callId, appointment);
    } on OutgoingCallCancelled {
      // The existing finally block cancels or ends the call.
    } catch (error) {
      if (mounted && _canHandleCalls(uid)) {
        _toast(context, 'Unable to join video call: $error');
      }
    } finally {
      if (callId != null) await _finishCall(uid, callId);
      if (mounted) setState(() => _callBusy = false);
    }
  }

  Future<void> _handleIncomingCall(
    String uid,
    String callId,
    Map<String, dynamic> call,
  ) async {
    if (!_canHandleCalls(uid) || _callBusy) return;
    setState(() => _callBusy = true);
    var accepted = false;
    try {
      final appointmentId = call['appointmentId'];
      if (appointmentId is! String || appointmentId.isEmpty) return;
      final appointment = await _loadSession(uid, appointmentId);
      if (!_canHandleCalls(uid)) return;
      if (call['callerId'] != appointment['parentId'] ||
          call['parentId'] != appointment['parentId'] ||
          call['therapistId'] != uid ||
          call['childId'] != appointment['childId']) {
        return;
      }
      final callSnapshot = await FirebaseFirestore.instance.collection('video_calls')
          .doc(callId).get(const GetOptions(source: Source.server));
      final current = callSnapshot.data();
      if (current == null || current['status'] != 'ringing' ||
          current['receiverId'] != uid || current['callerRole'] != 'parent' ||
          current['callerId'] != appointment['parentId'] ||
          appointment['activeCallId'] != callId ||
          !_canHandleCalls(uid) || !mounted) {
        return;
      }
      final created = current['createdAt'];
      final end = appointment['endAt'];
      if (created is! Timestamp || end is! Timestamp) return;
      final ringingEnd = created.toDate().add(const Duration(seconds: 65));
      final deadline = ringingEnd.isBefore(end.toDate()) ? ringingEnd : end.toDate();
      final wait = deadline.difference(DateTime.now());
      if (wait <= Duration.zero) {
        await VideoCallService.declineCall(callId);
        return;
      }

      final answer = await _askToAccept(callId, appointment, wait);
      if (!_canHandleCalls(uid)) return;
      if (answer == true) {
        await VideoCallService.acceptCall(callId);
        accepted = true;
        if (!_canHandleCalls(uid)) return;
        await _openAcceptedCall(uid, appointmentId, callId, appointment);
      } else if (answer == false) {
        await VideoCallService.declineCall(callId);
      }
    } catch (error) {
      debugPrint('Incoming call error: $error');
      if (mounted && _canHandleCalls(uid)) {
        _toast(context, 'Unable to receive video call: $error');
      }
    } finally {
      if (accepted) await _finishCall(uid, callId);
      if (mounted) setState(() => _callBusy = false);
    }
  }

  Future<bool?> _askToAccept(
    String callId,
    Map<String, dynamic> appointment,
    Duration wait,
  ) async {
    final navigator = Navigator.of(context, rootNavigator: true);
    final parentName = (appointment['parentName'] ?? 'Parent').toString();
    final childName = (appointment['childName'] ?? 'Child').toString();
    final sound = CallRingtone(incoming: true);
    final route = MaterialPageRoute<bool>(
      fullscreenDialog: true,
      builder: (_) => CallRingingScreen(
        incoming: true,
        otherName: parentName,
        otherId: (appointment['parentId'] ?? '').toString(),
        otherIsTherapist: false,
        childName: childName,
        sound: sound,
      ),
    );
    _callRoute = route;
    final result = navigator.push<bool>(route);
    // Close only this call dialog if the caller cancels or the call expires.
    final subscription = VideoCallService.watchCall(callId).listen(
      (snapshot) {
        if (!snapshot.metadata.isFromCache && !snapshot.metadata.hasPendingWrites &&
            (!snapshot.exists || snapshot.data()?['status'] != 'ringing') &&
            route.isActive && navigator.mounted) {
          navigator.removeRoute(route);
        }
      },
      onError: (Object error) {
        debugPrint('Call dialog listener error: $error');
        if (route.isActive && navigator.mounted) {
          navigator.removeRoute(route);
        }
      },
    );
    final timer = Timer(wait, () {
      if (route.isActive && navigator.mounted) {
        navigator.removeRoute(route);
      }
    });
    try {
      return await result;
    } finally {
      timer.cancel();
      await sound.close();
      await subscription.cancel();
      if (identical(_callRoute, route)) _callRoute = null;
    }
  }

  Future<void> _openAcceptedCall(
    String uid,
    String appointmentId,
    String callId,
    Map<String, dynamic> appointment,
  ) async {
    final credentials = await VideoCallService.getAgoraToken(
      appointmentId: appointmentId,
      callId: callId,
    );
    if (!_canHandleCalls(uid) || !mounted) return;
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
    _callRoute = route;
    final result = navigator.push<void>(route);
    final subscription = VideoCallService.watchCall(callId).listen(
      (snapshot) {
        if (!snapshot.metadata.isFromCache &&
            (!snapshot.exists || snapshot.data()?['status'] != 'accepted') &&
            route.isActive && navigator.mounted) {
          navigator.removeRoute(route);
        }
      },
      onError: (Object error) {
        debugPrint('Active call listener error: $error');
        if (route.isActive && navigator.mounted) {
          navigator.removeRoute(route);
        }
      },
    );
    try {
      await result;
    } finally {
      await subscription.cancel();
      if (identical(_callRoute, route)) _callRoute = null;
    }
  }

  Future<void> _finishCall(String uid, String callId) async {
    if (FirebaseAuth.instance.currentUser?.uid != uid) return;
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


  void _handleInitialNotification() {
    if (_initialNotificationHandled) return;

    _initialNotificationHandled = true;

    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;

      if (ModalRoute.of(context)?.isCurrent != true) {
        return;
      }

      await NotificationService.instance.openPendingInitialNotification();
    });
  }

  @override
  Widget build(BuildContext context) {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      _syncCallListener(null);
      return const Scaffold(body: Center(child: Text('Please sign in first.')));
    }
    final uid = user.uid;
    final db = FirebaseFirestore.instance;
    if (_streamUid != uid) {
      _syncCallListener(null);
      _streamUid = uid;
      _accountStream = db.collection('users').doc(uid).snapshots();
      _profileStream = db.collection('therapists').doc(uid).snapshots();
    }
    _handleInitialNotification();
    return StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
      key: ValueKey(uid),
      stream: _accountStream,
      builder: (context, accountSnapshot) {
        if (accountSnapshot.hasError) {
          _syncCallListener(null);
          return _notice(
            'Unable to load therapist account. Check Firestore permissions.',
          );
        }
        if (!accountSnapshot.hasData) {
          _syncCallListener(null);
          return const Scaffold(
            body: Center(child: CircularProgressIndicator()),
          );
        }
        final account = accountSnapshot.data!.data();
        final role = (account?['role'] ?? '').toString().trim().toLowerCase();
        final status = (account?['verificationStatus'] ?? 'pending')
            .toString()
            .trim()
            .toLowerCase();
        final isActive = account?['isActive'] == true;
        final accountStatus = (account?['accountStatus'] ?? 'active')
            .toString()
            .trim()
            .toLowerCase();

        if (role != 'therapist') {
          _syncCallListener(null);
          NotificationService.instance.clearInitialNotification();
          return _notice('This account is not registered as a therapist.');
        }
        if (!isActive || accountStatus == 'suspended') {
          _syncCallListener(null);
          NotificationService.instance.clearInitialNotification();
          return _notice('Therapist account is inactive or suspended.');
        }
        if (status != 'pending' && status != 'verified') {
          _syncCallListener(null);
          NotificationService.instance.clearInitialNotification();
          return _notice('Therapist account status is unavailable.');
        }
        if (status == 'pending') {
          _syncCallListener(null);
          NotificationService.instance.clearInitialNotification();
          return Scaffold(
            backgroundColor: TherapistColors.background,
            appBar: AppBar(
              title: const Text('Therapist Verification'),
              backgroundColor: TherapistColors.background,
            ),
            body: Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(
                      Icons.verified_user_outlined,
                      size: 58,
                      color: TherapistColors.purple,
                    ),
                    const SizedBox(height: 16),
                    const Text(
                      'Your account is awaiting approval',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 20,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(height: 10),
                    const Text(
                      'You can complete your professional profile and upload your certificate while Admin reviews your account.',
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 20),
                    FilledButton.icon(
                      onPressed: () =>
                          _open(context, const TherapistProfileScreen()),
                      icon: const Icon(Icons.edit_outlined),
                      label: const Text('View / Edit Profile'),
                    ),
                  ],
                ),
              ),
            ),
          );
        }
        _syncCallListener(uid);
        if (_tasksUid != uid || _tasksFuture == null) {
          _tasksUid = uid;
          _tasksFuture = _loadTaskReport(uid);
        }
        return StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
          stream: _profileStream,
          builder: (context, profileSnapshot) {
            final profileName =
                (profileSnapshot.data?.data()?['fullName'] ?? '')
                    .toString()
                    .trim();
            final accountName = (account?['username'] ?? account?['name'] ?? '')
                .toString()
                .trim();
            final authName = user.displayName?.trim() ?? '';
            final name = profileName.isNotEmpty
                ? profileName
                : accountName.isNotEmpty
                ? accountName
                : authName.isNotEmpty
                ? authName
                : (user.email?.split('@').first ?? 'Therapist');
            return Scaffold(
              backgroundColor: TherapistColors.background,
              body: ListView(
                padding: EdgeInsets.zero,
                children: [
                  TherapistHeader(
                    name: name,
                    onProfile: () =>
                        _open(context, const TherapistProfileScreen()),
                    onNotification: () =>
                        _open(context, const NotificationScreen()),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _aiCard(context),
                        const SizedBox(height: 13),
                        _overview(uid),
                        const SizedBox(height: 16),
                        const TherapistSectionTitle(title: 'Quick access'),
                        const SizedBox(height: 10),
                        GridView(
                          shrinkWrap: true,
                          physics: const NeverScrollableScrollPhysics(),
                          gridDelegate:
                              const SliverGridDelegateWithFixedCrossAxisCount(
                                crossAxisCount: 2,
                                mainAxisSpacing: 10,
                                crossAxisSpacing: 10,
                                mainAxisExtent: 112,
                              ),
                          children: [
                            TherapistShortcut(
                              title: 'Schedule',
                              subtitle: 'Manage availability',
                              icon: Icons.calendar_month_outlined,
                              iconBackground: const Color(0xFFF2E7FA),
                              onTap: () => _open(
                                context,
                                const TherapistScheduleScreen(),
                              ),
                            ),
                            TherapistShortcut(
                              title: 'Patients',
                              subtitle: 'View assigned children',
                              icon: Icons.child_care_rounded,
                              iconBackground: const Color(0xFFE3F2FF),
                              onTap: () => _open(
                                context,
                                const TherapistPatientsScreen(),
                              ),
                            ),
                            TherapistShortcut(
                              title: 'Tasks',
                              subtitle: 'Homework & activities',
                              icon: Icons.assignment_outlined,
                              iconBackground: const Color(0xFFE1F5EE),
                              onTap: () => _open(
                                context,
                                const TherapistTasksScreen(),
                              ),
                            ),
                            TherapistShortcut(
                              title: 'Profile',
                              subtitle: 'Edit your information',
                              icon: Icons.person_outline_rounded,
                              iconBackground: const Color(0xFFFFEEDD),
                              onTap: () => _open(
                                context,
                                const TherapistProfileScreen(),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 20),
                        const TherapistSectionTitle(title: 'Upcoming sessions'),
                        const SizedBox(height: 9),
                        _TherapistUpcomingAppointments(
                          key: ValueKey(uid),
                          uid: uid,
                          busy: _callBusy,
                          onJoin: (appointmentId) => _joinAppointment(uid, appointmentId),
                        ),
                        const SizedBox(height: 20),
                        TherapistSectionTitle(
                          title: 'My patients',
                          onSeeAll: () =>
                              _open(context, const TherapistPatientsScreen()),
                        ),
                        const SizedBox(height: 9),
                        _patients(uid),
                        const SizedBox(height: 15),
                      ],
                    ),
                  ),
                ],
              ),
              bottomNavigationBar: TherapistBottomNav(
                selectedIndex: 0,
                onSelect: (index) {
                  if (index == 1) {
                    _open(context, const TherapistParentChatScreen());
                  }
                  if (index == 2) {
                    _open(context, const TherapistPatientsScreen());
                  }
                  if (index == 3) {
                    _open(context, const TherapistProfileScreen());
                  }
                },
              ),
            );
          },
        );
      },
    );
  }

  Widget _notice(String message) => Scaffold(
    backgroundColor: TherapistColors.background,
    body: Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Text(message, textAlign: TextAlign.center),
      ),
    ),
  );

  Future<TherapistTaskReport> _loadTaskReport(String uid) {
    final future = TherapistTasksRepository.load(uid);
    unawaited(future.then<void>((_) {}, onError: (Object _, StackTrace __) {}));
    return future;
  }

  void _open(BuildContext context, Widget page) {
    Navigator.push<void>(context, MaterialPageRoute<void>(builder: (_) => page))
        .then((_) {
      if (!mounted || (page is! TherapistPatientsScreen && page is! TherapistTasksScreen)) return;
      final uid = FirebaseAuth.instance.currentUser?.uid;
      if (uid != null && uid == _tasksUid) {
        setState(() => _tasksFuture = _loadTaskReport(uid));
      }
    });
  }

  void _toast(BuildContext context, String message) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  Widget _aiCard(BuildContext context) => TherapistCard(
    color: TherapistColors.yellow,
    child: Row(
      children: [
        const CircleAvatar(
          radius: 29,
          backgroundColor: Colors.white,
          child: Icon(
            Icons.smart_toy_outlined,
            color: TherapistColors.purple,
            size: 31,
          ),
        ),
        const SizedBox(width: 13),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Free Talk (AI)',
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w800,
                  color: TherapistColors.text,
                ),
              ),
              const SizedBox(height: 3),
              const Text(
                'Ask about speech activities and therapy suggestions.',
                style: TextStyle(fontSize: 11, color: TherapistColors.text),
              ),
              const SizedBox(height: 9),
              FilledButton.icon(
                onPressed: () => _open(context, const TherapistAiChatScreen()),
                style: FilledButton.styleFrom(
                  backgroundColor: TherapistColors.text,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 15,
                    vertical: 8,
                  ),
                  minimumSize: const Size(0, 32),
                ),
                icon: const Icon(Icons.chat_bubble, size: 14),
                label: const Text('Start chat', style: TextStyle(fontSize: 11)),
              ),
            ],
          ),
        ),
      ],
    ),
  );

  /// Chat-linked children are used until a dedicated trusted assignment index exists.
  /// Appointment and chat reads are isolated so one failing stream cannot hide everything.
  Widget _overview(String uid) {
    final db = FirebaseFirestore.instance;
    return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
      stream: db
          .collection('chats')
          .where('therapistId', isEqualTo: uid)
          .snapshots(),
      builder: (context, chatsSnapshot) {
        return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
          stream: db
              .collection('appointments')
              .where('therapistId', isEqualTo: uid)
              .snapshots(),
          builder: (context, appointmentsSnapshot) {
            final chatError = chatsSnapshot.hasError;
            final appointmentError = appointmentsSnapshot.hasError;
            if (!chatError &&
                !appointmentError &&
                (!chatsSnapshot.hasData || !appointmentsSnapshot.hasData)) {
              return const TherapistCard(
                child: Center(child: CircularProgressIndicator()),
              );
            }
            final patientKeys = <String>{};
            if (chatsSnapshot.hasData) {
              for (final doc in chatsSnapshot.data!.docs) {
                final d = doc.data();
                final parent = (d['parentId'] ?? '').toString();
                final child = (d['childId'] ?? '').toString();
                if (parent.isNotEmpty && child.isNotEmpty) {
                  patientKeys.add('$parent/$child');
                }
              }
            }
            final now = DateTime.now();
            var today = 0;
            if (appointmentsSnapshot.hasData) {
              for (final doc in appointmentsSnapshot.data!.docs) {
                final d = doc.data();
                final timestamp = d['startAt'];
                if (timestamp is! Timestamp ||
                    ['cancelled', 'rescheduled'].contains(d['status'])) {
                  continue;
                }
                final date = timestamp.toDate().toLocal();
                if (date.year == now.year &&
                    date.month == now.month &&
                    date.day == now.day) {
                  today++;
                }
              }
            }
            return TherapistCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Practice overview',
                    style: TextStyle(fontWeight: FontWeight.w800, fontSize: 15),
                  ),
                  const SizedBox(height: 14),
                  Row(
                    children: [
                      _metric(
                        chatError ? '—' : '${patientKeys.length}',
                        'patients',
                      ),
                      _metric(
                        appointmentError ? '—' : '$today',
                        'sessions today',
                      ),
                      FutureBuilder<TherapistTaskReport>(
                        future: _tasksFuture,
                        builder: (context, snapshot) {
                          final report = snapshot.connectionState == ConnectionState.done &&
                                  !snapshot.hasError ? snapshot.data : null;
                          return _metric(
                            report == null ? '—' :
                              '${report.pendingCount}${report.hasUnverified ? '+' : ''}',
                            'pending tasks',
                          );
                        },
                      ),
                      _metric('—', 'avg. progress'),
                    ],
                  ),
                  if (chatError || appointmentError) ...[
                    const SizedBox(height: 12),
                    Text(
                      'Some statistics are unavailable. Check Firestore permissions.',
                      style: TextStyle(
                        fontSize: 11,
                        color: Colors.red.shade700,
                      ),
                    ),
                  ],
                ],
              ),
            );
          },
        );
      },
    );
  }

  Widget _metric(String value, String label) => Expanded(
    child: Column(
      children: [
        Text(
          value,
          style: const TextStyle(
            fontSize: 18,
            fontWeight: FontWeight.w800,
            color: TherapistColors.text,
          ),
        ),
        const SizedBox(height: 5),
        Text(
          label,
          textAlign: TextAlign.center,
          style: const TextStyle(fontSize: 10, color: TherapistColors.muted),
        ),
      ],
    ),
  );

  Widget _patients(
    String uid,
  ) => StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
    stream: FirebaseFirestore.instance
        .collection('chats')
        .where('therapistId', isEqualTo: uid)
        .snapshots(),
    builder: (context, snapshot) {
      if (snapshot.hasError) {
        return _empty('Unable to load patients. Check chat permissions.');
      }
      if (!snapshot.hasData) {
        return const TherapistCard(
          child: Center(child: CircularProgressIndicator()),
        );
      }
      final seen = <String>{};
      final patients = <Map<String, dynamic>>[];
      for (final doc in snapshot.data!.docs) {
        final d = doc.data();
        final parent = (d['parentId'] ?? '').toString();
        final child = (d['childId'] ?? '').toString();
        if (parent.isEmpty || child.isEmpty || !seen.add('$parent/$child')) {
          continue;
        }
        patients.add(d);
      }
      if (patients.isEmpty) return _empty('No chat-linked patients yet.');
      return TherapistCard(
        child: Column(
          children: [
            for (final d in patients.take(5))
              InkWell(
                onTap: () => _showPatients(context),
                borderRadius: BorderRadius.circular(12),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Row(
                    children: [
                      _DashboardChildPhoto(
                        parentId: (d['parentId'] ?? '').toString(),
                        childId: (d['childId'] ?? '').toString(),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              (d['childName'] ?? 'Child').toString(),
                              style: const TextStyle(
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                            Text(
                              'Parent: ${(d['parentName'] ?? 'Not specified')}',
                              style: const TextStyle(
                                fontSize: 11,
                                color: TherapistColors.muted,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const Icon(
                        Icons.chevron_right,
                        color: TherapistColors.purple,
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      );
    },
  );

  Widget _empty(String message) => TherapistCard(
    child: Padding(
      padding: const EdgeInsets.symmetric(vertical: 9),
      child: Text(
        message,
        textAlign: TextAlign.center,
        style: const TextStyle(fontSize: 12, color: TherapistColors.muted),
      ),
    ),
  );

  void _showPatients(BuildContext context) =>
      _open(context, const TherapistPatientsScreen());
}

// Match the appointment and Agora backend schema. Both timestamps are required.
bool _activeAppointment(Map<String, dynamic> data) {
  final start = data['startAt'];
  final end = data['endAt'];
  return (data['status'] == 'booked' || data['status'] == 'confirmed') &&
      start is Timestamp && end is Timestamp &&
      end.toDate().isAfter(start.toDate());
}

bool _sessionIsOpen(Map<String, dynamic> data, DateTime now) {
  if (!_activeAppointment(data)) return false;
  final start = (data['startAt'] as Timestamp).toDate();
  final end = (data['endAt'] as Timestamp).toDate();
  return !now.isBefore(start) && now.isBefore(end);
}

class _TherapistUpcomingAppointments extends StatefulWidget {
  const _TherapistUpcomingAppointments({
    super.key,
    required this.uid,
    required this.busy,
    required this.onJoin,
  });

  final String uid;
  final bool busy;
  final Future<void> Function(String appointmentId) onJoin;

  @override
  State<_TherapistUpcomingAppointments> createState() =>
      _TherapistUpcomingAppointmentsState();
}

class _TherapistUpcomingAppointmentsState
    extends State<_TherapistUpcomingAppointments> {
  late Stream<QuerySnapshot<Map<String, dynamic>>> _stream;
  late final Timer _clock;
  DateTime _now = DateTime.now();

  Stream<QuerySnapshot<Map<String, dynamic>>> _appointments() =>
      FirebaseFirestore.instance
          .collection('appointments')
          .where('therapistId', isEqualTo: widget.uid)
          .snapshots();

  @override
  void initState() {
    super.initState();
    _stream = _appointments();
    _clock = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() => _now = DateTime.now());
    });
  }

  @override
  void didUpdateWidget(covariant _TherapistUpcomingAppointments oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.uid != widget.uid) {
      _stream = _appointments();
    }
  }

  @override
  void dispose() {
    _clock.cancel();
    super.dispose();
  }

  String _countdown(DateTime start) {
    final remaining = start.difference(_now);
    if (remaining.inDays > 0) return 'Starts in ${remaining.inDays}d ${remaining.inHours % 24}h';
    if (remaining.inHours > 0) return 'Starts in ${remaining.inHours}h ${remaining.inMinutes % 60}m';
    if (remaining.inMinutes > 0) return 'Starts in ${remaining.inMinutes}m';
    return 'Starts in ${remaining.inSeconds.clamp(0, 59)}s';
  }

  Widget _message(String message) => TherapistCard(
    child: Padding(
      padding: const EdgeInsets.symmetric(vertical: 9),
      child: Text(
        message,
        textAlign: TextAlign.center,
        style: const TextStyle(fontSize: 12, color: TherapistColors.muted),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
      stream: _stream,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return _message(
            'Unable to load appointments. Check Firestore rules and therapistId.',
          );
        }
        if (!snapshot.hasData) {
          return const TherapistCard(
            child: Center(child: CircularProgressIndicator()),
          );
        }

        final upcoming = snapshot.data!.docs.where((doc) {
          final data = doc.data();
          return _activeAppointment(data) &&
              (data['endAt'] as Timestamp).toDate().isAfter(_now);
        }).toList()
          ..sort((a, b) => (a.data()['startAt'] as Timestamp)
              .compareTo(b.data()['startAt'] as Timestamp));

        if (upcoming.isEmpty) {
          return _message('No upcoming appointments yet.');
        }

        return TherapistCard(
          child: Column(
            children: [
              for (final doc in upcoming.take(3))
                _tile(context, doc),
            ],
          ),
        );
      },
    );
  }

  Widget _tile(
    BuildContext context,
    QueryDocumentSnapshot<Map<String, dynamic>> doc,
  ) {
    final data = doc.data();
    final start = (data['startAt'] as Timestamp).toDate().toLocal();
    final available = _sessionIsOpen(data, _now);
    final status = data['status'] == 'confirmed' ? 'Confirmed' : 'Booked';

    return Padding(
      key: ValueKey(doc.id),
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        children: [
          _DashboardChildPhoto(
            parentId: (data['parentId'] ?? '').toString(),
            childId: (data['childId'] ?? '').toString(),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  (data['childName'] ?? 'Therapy Session').toString(),
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
                Text(
                  '${start.day}/${start.month}/${start.year} • '
                  '${TimeOfDay.fromDateTime(start).format(context)}',
                  style: const TextStyle(
                    fontSize: 12,
                    color: TherapistColors.muted,
                  ),
                ),
                Text(
                  'Parent: ${data['parentName'] ?? 'Parent'}',
                  style: const TextStyle(fontSize: 11, color: TherapistColors.muted),
                ),
                Text(
                  available ? '$status • In session' : '$status • ${_countdown(start)}',
                  style: const TextStyle(fontSize: 11, color: TherapistColors.purple),
                ),
              ],
            ),
          ),
          const SizedBox(width: 6),
          FilledButton.icon(
            onPressed: available && !widget.busy
                ? () => widget.onJoin(doc.id)
                : null,
            style: FilledButton.styleFrom(
              backgroundColor: TherapistColors.purple,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
            ),
            icon: const Icon(Icons.videocam_rounded, size: 17),
            label: Text(widget.busy ? 'Busy' : available ? 'Join' : 'Not yet',
                style: const TextStyle(fontSize: 11)),
          ),
        ],
      ),
    );
  }
}
