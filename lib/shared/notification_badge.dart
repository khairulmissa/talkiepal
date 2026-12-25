
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';

import '../services/notification_service.dart';

class NotificationBadge extends StatefulWidget {
  final Widget child;

  const NotificationBadge({
    super.key,
    required this.child,
  });

  @override
  State<NotificationBadge> createState() =>
      _NotificationBadgeState();
}

class _NotificationBadgeState
    extends State<NotificationBadge> {
  final NotificationService _service =
      NotificationService.instance;

  late final Stream<User?> _authStream;

  Stream<int>? _unreadStream;
  String? _userId;

  @override
  void initState() {
    super.initState();

    _authStream =
        FirebaseAuth.instance.authStateChanges();
  }

  Stream<int>? _getUnreadStream(String? uid) {
    if (_userId != uid) {
      _userId = uid;

      _unreadStream = uid == null
          ? null
          : _service.unreadCount();
    }

    return _unreadStream;
  }

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<User?>(
      stream: _authStream,
      builder: (context, authSnapshot) {
        final uid = authSnapshot.data?.uid;

        if (uid == null ||
            FirebaseAuth.instance.currentUser?.uid != uid) {
          _getUnreadStream(null);

          return widget.child;
        }

        return StreamBuilder<int>(
          key: ValueKey(uid),
          stream: _getUnreadStream(uid),
          builder: (context, snapshot) {
            final count = snapshot.hasError
                ? 0
                : snapshot.data ?? 0;

            if (count <= 0) {
              return widget.child;
            }

            return Badge(
              backgroundColor:
                  const Color(0xFFE84D5B),
              textColor: Colors.white,
              alignment: Alignment.topRight,
              offset: const Offset(3, -3),
              largeSize: 18,
              padding: const EdgeInsets.symmetric(
                horizontal: 5,
              ),
              textStyle: const TextStyle(
                fontSize: 10,
                fontWeight: FontWeight.bold,
              ),
              label: Text(
                count > 99 ? '99+' : '$count',
                semanticsLabel:
                    '$count unread notifications',
              ),
              child: widget.child,
            );
          },
        );
      },
    );
  }
}
