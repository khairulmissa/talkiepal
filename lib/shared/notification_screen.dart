
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';

import '../services/notification_service.dart';

class NotificationScreen extends StatefulWidget {
  const NotificationScreen({super.key});

  @override
  State<NotificationScreen> createState() =>
      _NotificationScreenState();
}

class _NotificationScreenState
    extends State<NotificationScreen> {
  static const Color cream = Color(0xFFFFFBF4);
  static const Color purple = Color(0xFF8B5E9E);
  static const Color darkPurple = Color(0xFF352440);
  static const Color yellow = Color(0xFFFFEFA8);
  static const Color muted = Color(0xFF756D7B);

  final NotificationService _service =
      NotificationService.instance;

  late final String? _userId;

  late final Stream<QuerySnapshot<Map<String, dynamic>>>
      _notificationStream;

  bool _unreadOnly = false;
  bool _markingAll = false;

  @override
  void initState() {
    super.initState();

    _userId = FirebaseAuth.instance.currentUser?.uid;
    _notificationStream = _service.getNotifications();
  }

  bool get _sameAccount =>
      _userId != null &&
      FirebaseAuth.instance.currentUser?.uid == _userId;

  // ============================================================
  // NOTIFICATION TYPE
  // ============================================================

  IconData _notificationIcon(String type) {
    switch (type) {
      case 'admin_announcement':
        return Icons.campaign_rounded;

      case 'appointment_booked':
      case 'appointment_confirmation':
        return Icons.event_available_rounded;

      case 'appointment_reminder':
        return Icons.alarm_rounded;

      case 'appointment_cancelled':
        return Icons.event_busy_rounded;

      case 'incoming_call':
        return Icons.video_call_rounded;

      case 'missed_call':
        return Icons.phone_missed_rounded;

      case 'new_message':
        return Icons.chat_bubble_rounded;

      case 'therapist_assigned':
        return Icons.medical_services_rounded;

      case 'homework_assigned':
        return Icons.assignment_rounded;

      case 'therapist_feedback':
        return Icons.rate_review_rounded;

      case 'practice_reminder':
        return Icons.record_voice_over_rounded;

      default:
        return Icons.notifications_rounded;
    }
  }

  Color _notificationColor(String type) {
    switch (type) {
      case 'admin_announcement':
        return const Color(0xFFB18425);

      case 'appointment_booked':
      case 'appointment_confirmation':
      case 'therapist_assigned':
        return const Color(0xFF368267);

      case 'appointment_reminder':
        return const Color(0xFFDD8A38);

      case 'appointment_cancelled':
      case 'missed_call':
        return const Color(0xFFD65B67);

      case 'incoming_call':
        return purple;

      case 'new_message':
        return const Color(0xFF5088C5);

      case 'homework_assigned':
        return const Color(0xFFB18425);

      default:
        return purple;
    }
  }

  String _notificationLabel(String type) {
    switch (type) {
      case 'admin_announcement':
        return 'Announcement';

      case 'appointment_booked':
      case 'appointment_confirmation':
      case 'appointment_reminder':
      case 'appointment_cancelled':
        return 'Appointment';

      case 'incoming_call':
      case 'missed_call':
        return 'Video Call';

      case 'new_message':
        return 'Message';

      case 'therapist_assigned':
        return 'Therapist';

      case 'homework_assigned':
        return 'Homework';

      case 'therapist_feedback':
        return 'Feedback';

      case 'practice_reminder':
        return 'Practice';

      default:
        return 'Notification';
    }
  }

  // ============================================================
  // DATE AND TIME
  // ============================================================

  DateTime? _notificationDate(dynamic value) {
    if (value is Timestamp) {
      return value.toDate().toLocal();
    }

    return null;
  }

  String _formatTime(dynamic value) {
    final date = _notificationDate(value);

    if (date == null) {
      return 'Just now';
    }

    final difference = DateTime.now().difference(date);

    if (difference.inSeconds < 60) {
      return 'Just now';
    }

    if (difference.inMinutes < 60) {
      return '${difference.inMinutes} min ago';
    }

    if (difference.inHours < 24) {
      return '${difference.inHours} hr ago';
    }

    if (difference.inDays < 7) {
      return '${difference.inDays} day(s) ago';
    }

    return '${date.day}/${date.month}/${date.year}';
  }

  String _dateGroup(dynamic value) {
    final date = _notificationDate(value);

    if (date == null) return 'Today';

    final now = DateTime.now();

    final today = DateTime(
      now.year,
      now.month,
      now.day,
    );

    final notificationDay = DateTime(
      date.year,
      date.month,
      date.day,
    );

    if (notificationDay == today) {
      return 'Today';
    }

    if (notificationDay ==
        DateTime(now.year, now.month, now.day - 1)) {
      return 'Yesterday';
    }

    return 'Earlier';
  }

  // ============================================================
  // MARK AS READ
  // ============================================================

  Future<void> _markAsRead(String notificationId) async {
    if (!_sameAccount) return;

    try {
      await _service.markAsRead(notificationId);
    } catch (_) {
      if (!mounted) return;

      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Unable to update notification.',
          ),
        ),
      );
    }
  }

  Future<void> _markAllAsRead(
    List<QueryDocumentSnapshot<Map<String, dynamic>>> docs,
  ) async {
    if (_markingAll || !_sameAccount) return;

    setState(() {
      _markingAll = true;
    });

    try {
      final unreadDocs = docs.where(
        (doc) => doc.data()['isRead'] != true,
      );

      for (final doc in unreadDocs) {
        if (!_sameAccount) break;

        await _service.markAsRead(doc.id);
      }

      if (!mounted || !_sameAccount) return;

      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'All notifications marked as read.',
          ),
        ),
      );
    } catch (_) {
      if (!mounted) return;

      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Unable to update all notifications.',
          ),
        ),
      );
    } finally {
      if (mounted) {
        setState(() {
          _markingAll = false;
        });
      }
    }
  }

  // ============================================================
  // NOTIFICATION DETAILS
  // ============================================================

  Future<void> _openNotification(
    QueryDocumentSnapshot<Map<String, dynamic>> doc,
  ) async {
    if (!_sameAccount) return;

    final data = doc.data();

    final title =
        (data['title'] ?? 'Notification').toString();

    final body = (data['body'] ?? '').toString();

    final type =
        (data['type'] ?? 'general').toString();

    final color = _notificationColor(type);

    if (data['isRead'] != true) {
      await _markAsRead(doc.id);
    }

    if (!mounted || !_sameAccount) return;

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: cream,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(
          top: Radius.circular(28),
        ),
      ),
      builder: (sheetContext) {
        return SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment:
                  CrossAxisAlignment.start,
              children: [
                Center(
                  child: Container(
                    width: 42,
                    height: 5,
                    decoration: BoxDecoration(
                      color: Colors.grey.shade300,
                      borderRadius:
                          BorderRadius.circular(10),
                    ),
                  ),
                ),

                const SizedBox(height: 24),

                Container(
                  width: 64,
                  height: 64,
                  decoration: BoxDecoration(
                    color: color.withValues(alpha: 0.13),
                    borderRadius:
                        BorderRadius.circular(20),
                  ),
                  child: Icon(
                    _notificationIcon(type),
                    color: color,
                    size: 32,
                  ),
                ),

                const SizedBox(height: 18),

                Text(
                  _notificationLabel(type).toUpperCase(),
                  style: TextStyle(
                    color: color,
                    fontSize: 11,
                    fontWeight: FontWeight.bold,
                    letterSpacing: 1.2,
                  ),
                ),

                const SizedBox(height: 8),

                Text(
                  title,
                  style: const TextStyle(
                    color: darkPurple,
                    fontSize: 24,
                    fontWeight: FontWeight.bold,
                  ),
                ),

                const SizedBox(height: 8),

                Text(
                  _formatTime(data['createdAt']),
                  style: const TextStyle(
                    color: muted,
                    fontSize: 12,
                  ),
                ),

                const SizedBox(height: 20),

                Text(
                  body.isEmpty
                      ? 'No additional details.'
                      : body,
                  style: const TextStyle(
                    color: darkPurple,
                    fontSize: 15,
                    height: 1.6,
                  ),
                ),

                const SizedBox(height: 28),

                SizedBox(
                  width: double.infinity,
                  child: FilledButton(
                    style: FilledButton.styleFrom(
                      backgroundColor: purple,
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(
                        vertical: 15,
                      ),
                    ),
                    onPressed: () {
                      Navigator.pop(sheetContext);
                    },
                    child: const Text('Close'),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  // ============================================================
  // FILTER BUTTON
  // ============================================================

  Widget _filterButton({
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return Material(
      color: selected
          ? Colors.white
          : Colors.white.withValues(alpha: 0.16),
      borderRadius: BorderRadius.circular(24),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(24),
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: 17,
            vertical: 11,
          ),
          child: Text(
            label,
            style: TextStyle(
              color: selected ? purple : Colors.white,
              fontWeight: FontWeight.w600,
              fontSize: 13,
            ),
          ),
        ),
      ),
    );
  }

  // ============================================================
  // HEADER
  // ============================================================

  Widget _buildHeader(
    int unreadCount,
    List<QueryDocumentSnapshot<Map<String, dynamic>>> docs,
  ) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(
        20,
        8,
        20,
        24,
      ),
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          colors: [
            Color(0xFFA77AB8),
            Color(0xFF79508F),
          ],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
        borderRadius: BorderRadius.vertical(
          bottom: Radius.circular(28),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              IconButton(
                tooltip: 'Back',
                onPressed: () {
                  Navigator.maybePop(context);
                },
                icon: const Icon(
                  Icons.arrow_back_rounded,
                  color: Colors.white,
                ),
              ),

              const Expanded(
                child: Text(
                  'Notifications',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 23,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),

              IconButton(
                tooltip: 'Mark all as read',
                onPressed: unreadCount == 0 || _markingAll
                    ? null
                    : () => _markAllAsRead(docs),
                icon: _markingAll
                    ? const SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.white,
                        ),
                      )
                    : Icon(
                        Icons.done_all_rounded,
                        color: unreadCount == 0
                            ? Colors.white54
                            : Colors.white,
                      ),
              ),
            ],
          ),

          const SizedBox(height: 12),

          const Text(
            'Stay connected and up to date.',
            style: TextStyle(
              color: Colors.white,
              fontSize: 15,
            ),
          ),

          const SizedBox(height: 6),

          Text(
            unreadCount == 0
                ? "You're all caught up!"
                : 'You have $unreadCount unread '
                    'notification(s).',
            style: const TextStyle(
              color: Colors.white70,
              fontSize: 13,
            ),
          ),

          const SizedBox(height: 20),

          Wrap(
            spacing: 10,
            runSpacing: 8,
            children: [
              _filterButton(
                label: 'All notifications',
                selected: !_unreadOnly,
                onTap: () {
                  setState(() {
                    _unreadOnly = false;
                  });
                },
              ),

              _filterButton(
                label: 'Unread ($unreadCount)',
                selected: _unreadOnly,
                onTap: () {
                  setState(() {
                    _unreadOnly = true;
                  });
                },
              ),
            ],
          ),
        ],
      ),
    );
  }

  // ============================================================
  // NOTIFICATION CARD
  // ============================================================

  Widget _notificationCard(
    QueryDocumentSnapshot<Map<String, dynamic>> doc,
  ) {
    final data = doc.data();

    final title =
        (data['title'] ?? 'Notification').toString();

    final body = (data['body'] ?? '').toString();

    final type =
        (data['type'] ?? 'general').toString();

    final isRead = data['isRead'] == true;
    final color = _notificationColor(type);

    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Material(
        color: isRead
            ? Colors.white
            : const Color(0xFFFCF7FF),
        borderRadius: BorderRadius.circular(20),
        child: InkWell(
          borderRadius: BorderRadius.circular(20),
          onTap: () => _openNotification(doc),
          child: Container(
            padding: const EdgeInsets.all(15),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(20),
              border: Border.all(
                color: isRead
                    ? const Color(0xFFF0EBF2)
                    : const Color(0xFFE3D1EC),
              ),
            ),
            child: Row(
              crossAxisAlignment:
                  CrossAxisAlignment.start,
              children: [
                Container(
                  width: 48,
                  height: 48,
                  decoration: BoxDecoration(
                    color: color.withValues(alpha: 0.13),
                    borderRadius:
                        BorderRadius.circular(15),
                  ),
                  child: Icon(
                    _notificationIcon(type),
                    color: color,
                    size: 25,
                  ),
                ),

                const SizedBox(width: 13),

                Expanded(
                  child: Column(
                    crossAxisAlignment:
                        CrossAxisAlignment.start,
                    children: [
                      Text(
                        _notificationLabel(type),
                        style: TextStyle(
                          color: color,
                          fontSize: 10,
                          fontWeight: FontWeight.bold,
                        ),
                      ),

                      const SizedBox(height: 5),

                      Text(
                        title,
                        style: TextStyle(
                          color: darkPurple,
                          fontSize: 15,
                          fontWeight: isRead
                              ? FontWeight.w600
                              : FontWeight.bold,
                        ),
                      ),

                      const SizedBox(height: 5),

                      Text(
                        body,
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: muted,
                          fontSize: 13,
                          height: 1.4,
                        ),
                      ),

                      const SizedBox(height: 10),

                      Text(
                        _formatTime(data['createdAt']),
                        style: const TextStyle(
                          color: muted,
                          fontSize: 11,
                        ),
                      ),
                    ],
                  ),
                ),

                const SizedBox(width: 8),

                if (!isRead)
                  Container(
                    margin: const EdgeInsets.only(top: 5),
                    width: 9,
                    height: 9,
                    decoration: const BoxDecoration(
                      color: purple,
                      shape: BoxShape.circle,
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  // ============================================================
  // EMPTY AND ERROR STATES
  // ============================================================

  Widget _emptyState() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(30),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Container(
              width: 100,
              height: 100,
              decoration: const BoxDecoration(
                color: yellow,
                shape: BoxShape.circle,
              ),
              child: Icon(
                _unreadOnly
                    ? Icons.done_all_rounded
                    : Icons.notifications_none_rounded,
                size: 48,
                color: purple,
              ),
            ),

            const SizedBox(height: 22),

            Text(
              _unreadOnly
                  ? "You're all caught up!"
                  : 'No notifications yet',
              textAlign: TextAlign.center,
              style: const TextStyle(
                color: darkPurple,
                fontSize: 20,
                fontWeight: FontWeight.bold,
              ),
            ),

            const SizedBox(height: 10),

            Text(
              _unreadOnly
                  ? 'You have read all your notifications.'
                  : 'Your announcements, appointments, '
                      'messages and updates will appear here.',
              textAlign: TextAlign.center,
              style: const TextStyle(
                color: muted,
                fontSize: 14,
                height: 1.5,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _errorState() {
    return const Center(
      child: Padding(
        padding: EdgeInsets.all(24),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              Icons.cloud_off_rounded,
              color: purple,
              size: 60,
            ),
            SizedBox(height: 16),
            Text(
              'Unable to load notifications',
              textAlign: TextAlign.center,
              style: TextStyle(
                color: darkPurple,
                fontWeight: FontWeight.bold,
                fontSize: 18,
              ),
            ),
            SizedBox(height: 8),
            Text(
              'Please check your internet connection '
              'or account permissions.',
              textAlign: TextAlign.center,
              style: TextStyle(color: muted),
            ),
          ],
        ),
      ),
    );
  }

  // ============================================================
  // NOTIFICATION LIST
  // ============================================================

  Widget _buildNotificationList(
    List<QueryDocumentSnapshot<Map<String, dynamic>>> docs,
  ) {
    if (docs.isEmpty) {
      return _emptyState();
    }

    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(
        18,
        20,
        18,
        24,
      ),
      itemCount: docs.length,
      itemBuilder: (context, index) {
        final doc = docs[index];

        final group = _dateGroup(
          doc.data()['createdAt'],
        );

        final previousGroup = index == 0
            ? null
            : _dateGroup(
                docs[index - 1].data()['createdAt'],
              );

        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (group != previousGroup)
              Padding(
                padding: EdgeInsets.only(
                  top: index == 0 ? 0 : 10,
                  bottom: 12,
                  left: 3,
                ),
                child: Text(
                  group,
                  style: const TextStyle(
                    color: muted,
                    fontWeight: FontWeight.bold,
                    fontSize: 13,
                  ),
                ),
              ),

            _notificationCard(doc),
          ],
        );
      },
    );
  }

  // ============================================================
  // MAIN SCREEN
  // ============================================================

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: cream,
      body: SafeArea(
        child: StreamBuilder<User?>(
          stream: FirebaseAuth.instance.authStateChanges(),
          builder: (context, authSnapshot) {
            if (!_sameAccount) {
              return Column(
                children: [
                  _buildHeader(0, []),
                  const Expanded(
                    child: Center(
                      child: Text(
                        'Please sign in to view notifications.',
                      ),
                    ),
                  ),
                ],
              );
            }

            return StreamBuilder<
                QuerySnapshot<Map<String, dynamic>>>(
              stream: _notificationStream,
              builder: (context, snapshot) {
                final docs = snapshot.data?.docs ?? [];

                final unreadCount = docs.where(
                  (doc) => doc.data()['isRead'] != true,
                ).length;

                final visibleDocs = _unreadOnly
                    ? docs.where(
                        (doc) =>
                            doc.data()['isRead'] != true,
                      ).toList()
                    : docs;

                return Column(
                  children: [
                    _buildHeader(unreadCount, docs),

                    Expanded(
                      child: snapshot.hasError
                          ? _errorState()
                          : snapshot.connectionState ==
                                      ConnectionState.waiting &&
                                  !snapshot.hasData
                              ? const Center(
                                  child:
                                      CircularProgressIndicator(
                                    color: purple,
                                  ),
                                )
                              : _buildNotificationList(
                                  visibleDocs,
                                ),
                    ),
                  ],
                );
              },
            );
          },
        ),
      ),
    );
  }
}
