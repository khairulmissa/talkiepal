import 'dart:async';
import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart' show Supabase;

import '../config/api_config.dart';
import '../services/call_ringtone_service.dart';
import '../services/video_call_service.dart';

class OutgoingCallCancelled implements Exception {
  const OutgoingCallCancelled();
  @override
  String toString() => 'Call cancelled';
}

/// Foreground call UI. Names come from the validated appointment; photos are
/// optional and never delay ringing or call acceptance.
class CallRingingScreen extends StatefulWidget {
  const CallRingingScreen({
    super.key,
    required this.incoming,
    required this.otherName,
    required this.otherId,
    required this.otherIsTherapist,
    required this.childName,
    required this.sound,
  });
  final bool incoming;
  final String otherName;
  final String otherId;
  final bool otherIsTherapist;
  final String childName;
  final CallRingtone sound;

  static String name(Object? value, String fallback) {
    final text = value?.toString().trim() ?? '';
    return text.isEmpty ? fallback : text;
  }

  /// Uses the existing waitForAcceptance timeout and transaction flow.
  /// The screen is dismissed by remote acceptance/decline, timeout or Cancel.
  /// The caller's existing finally block still owns call cleanup.
  static Future<void> waitForOutgoing({
    required BuildContext context,
    required String callId,
    required Map<String, dynamic> appointment,
    required bool callingTherapist,
    void Function(Route<dynamic>?)? onRoute,
  }) async {
    final navigator = Navigator.of(context, rootNavigator: true);
    final uid = FirebaseAuth.instance.currentUser?.uid;
    final sound = CallRingtone(incoming: false);
    final route = MaterialPageRoute<bool>(
      fullscreenDialog: true,
      builder: (_) => CallRingingScreen(
        incoming: false,
        otherName: name(appointment[callingTherapist ? 'therapistName' : 'parentName'],
          callingTherapist ? 'Therapist' : 'Parent'),
        otherId: name(appointment[callingTherapist ? 'therapistId' : 'parentId'], ''),
        otherIsTherapist: callingTherapist,
        childName: name(appointment['childName'], 'Child'),
        sound: sound,
      ),
    );
    onRoute?.call(route);
    StreamSubscription<User?>? auth;
    try {
      final screenResult = navigator.push<bool>(route);
      auth = FirebaseAuth.instance.authStateChanges().listen((user) {
        if (user?.uid != uid && route.isActive && navigator.mounted) {
          navigator.removeRoute(route);
        }
      });
      // Future.any consumes later completion/error too; the existing call
      // cleanup will cancel a still-ringing call if the caller taps Cancel.
      final accepted = await Future.any<bool>([
        VideoCallService.waitForAcceptance(callId).then((_) => true),
        screenResult.then((_) => false),
      ]);
      if (!accepted) throw const OutgoingCallCancelled();
    } finally {
      if (route.isActive && navigator.mounted) navigator.removeRoute(route);
      await sound.close();
      await auth?.cancel();
      onRoute?.call(null);
    }
  }

  @override
  State<CallRingingScreen> createState() => _CallRingingScreenState();
}

class _CallRingingScreenState extends State<CallRingingScreen>
    with WidgetsBindingObserver {
  static const purple = Color(0xFF8154AA);
  late final Future<String?> _photo;
  bool _finished = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _photo = _loadPhoto();
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (lifecycle == null || lifecycle == AppLifecycleState.resumed) {
      unawaited(widget.sound.start());
      if (widget.incoming) {
        unawaited(HapticFeedback.vibrate().catchError((Object _) {}));
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_finished) return;
    if (state == AppLifecycleState.resumed) {
      unawaited(widget.sound.start());
    } else {
      unawaited(widget.sound.pause());
    }
  }

  Future<String?> _loadPhoto() async {
    final user = FirebaseAuth.instance.currentUser;
    final id = widget.otherId;
    if (user == null || id.isEmpty || id.contains('/')) return null;
    try {
      if (widget.otherIsTherapist) {
        final data = (await FirebaseFirestore.instance.collection('therapists')
            .doc(id).get().timeout(const Duration(seconds: 5))).data();
        if (FirebaseAuth.instance.currentUser?.uid != user.uid) return null;
        final path = (data?['profileImagePath'] ?? data?['photoUrl'] ?? '').toString().trim();
        if (path.isEmpty) return null;
        if (path.startsWith('https://')) return path;
        if (path.contains('://')) return null;
        // Same existing public therapist photo bucket used in parent profile.
        return Supabase.instance.client.storage.from('therapist-photos').getPublicUrl(path);
      }
      // Parent photos are private. Reuse the authenticated backend endpoint,
      // rather than reading another user's Firestore profile directly.
      final token = await user.getIdToken();
      if (token == null || FirebaseAuth.instance.currentUser?.uid != user.uid) return null;
      final response = await http.get(
        Uri.parse('${ApiConfig.baseUrl}/therapist/parents/${Uri.encodeComponent(id)}/photo'),
        headers: {'Authorization': 'Bearer $token', 'Accept': 'application/json'},
      ).timeout(const Duration(seconds: 5));
      if (response.statusCode != 200 || FirebaseAuth.instance.currentUser?.uid != user.uid) return null;
      final data = jsonDecode(response.body);
      final url = data is Map ? data['url'] : null;
      return url is String && url.startsWith('https://') ? url : null;
    } catch (_) {
      return null; // initials/photo icon are always available
    }
  }

  void _finish(bool answer) {
    if (_finished) return;
    _finished = true;
    // The route owner also awaits close before joining Agora.
    unawaited(widget.sound.close());
    Navigator.of(context).pop(answer);
  }

  @override
  void dispose() {
    _finished = true;
    WidgetsBinding.instance.removeObserver(this);
    unawaited(widget.sound.close());
    super.dispose();
  }

  Widget get _fallback => CircleAvatar(
    radius: 58,
    backgroundColor: const Color(0xFFE9DBF5),
    child: Text(widget.otherName.trim().isEmpty ? '?' :
      widget.otherName.trim().characters.first.toUpperCase(),
      style: const TextStyle(fontSize: 48, fontWeight: FontWeight.w700, color: purple)),
  );

  Widget _button(String label, IconData icon, Color color, bool answer) =>
    Column(mainAxisSize: MainAxisSize.min, children: [
      Semantics(button: true, label: label, child: Material(
        color: color, shape: const CircleBorder(), child: InkWell(
          customBorder: const CircleBorder(), onTap: () => _finish(answer),
          child: SizedBox(width: 70, height: 70, child: Icon(icon, color: Colors.white, size: 32)),
        ),
      )),
      const SizedBox(height: 10),
      Text(label, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w700)),
    ]);

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: false,
    child: Scaffold(
      backgroundColor: const Color(0xFF65408B),
      body: SafeArea(child: LayoutBuilder(builder: (context, constraints) =>
        SingleChildScrollView(
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: constraints.maxHeight),
            child: Padding(padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 28),
              child: Column(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
                const Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                  Icon(Icons.videocam_outlined, color: Color(0xFFFFEFA8)),
                  SizedBox(width: 9),
                  Text('TalkiePal video call', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w700)),
                ]),
                const SizedBox(height: 32),
                Column(children: [
                  FutureBuilder<String?>(future: _photo, builder: (context, snapshot) {
                    final url = snapshot.data;
                    if (url == null) return _fallback;
                    return ClipOval(child: Image.network(url, width: 116, height: 116,
                      fit: BoxFit.cover, errorBuilder: (_, _, _) => _fallback));
                  }),
                  const SizedBox(height: 22),
                  Text(widget.otherName, textAlign: TextAlign.center,
                    style: const TextStyle(color: Colors.white, fontSize: 30, fontWeight: FontWeight.w800)),
                  const SizedBox(height: 8),
                  Text(widget.otherIsTherapist ? 'Speech therapist' : 'Parent',
                    style: const TextStyle(color: Color(0xFFE9DBF5), fontSize: 16)),
                  const SizedBox(height: 20),
                  Text(widget.incoming ? 'Incoming video call…' : 'Ringing…',
                    style: const TextStyle(color: Colors.white, fontSize: 17)),
                  const SizedBox(height: 8),
                  Text('Therapy session for ${widget.childName}', textAlign: TextAlign.center,
                    style: const TextStyle(color: Color(0xFFE9DBF5))),
                ]),
                const SizedBox(height: 40),
                Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
                  _button(widget.incoming ? 'Decline' : 'Cancel', Icons.call_end_rounded,
                    const Color(0xFFD74A4A), false),
                  if (widget.incoming)
                    _button('Accept', Icons.videocam_rounded, const Color(0xFF279B60), true),
                ]),
              ]),
            ),
          ),
        ),
      )),
    ),
  );
}
