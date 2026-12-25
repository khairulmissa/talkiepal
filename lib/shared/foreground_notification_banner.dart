import 'dart:async';

import 'package:flutter/material.dart';
import '../services/notification_service.dart';
import '../services/notification_navigation_service.dart';

class ForegroundNotificationBanner extends StatefulWidget {
  const ForegroundNotificationBanner({super.key, required this.child});

  final Widget child;

  @override
  State<ForegroundNotificationBanner> createState() =>
      _ForegroundNotificationBannerState();
}

class _ForegroundNotificationBannerState
    extends State<ForegroundNotificationBanner> {
  static const Color background = Color(0xFFFFFFFF);
  static const Color titleColor = Color(0xFF29232E);
  static const Color descriptionColor = Color(0xFF756D7B);
  static const Color mutedColor = Color(0xFF96909B);
  static const Color borderColor = Color(0xFFE5E0E9);

  final NotificationService _service = NotificationService.instance;

  Timer? _dismissTimer;
  ForegroundNotificationContent? _content;

  @override
  void initState() {
    super.initState();

    _service.foregroundNotification.addListener(_onNotificationChanged);

    _onNotificationChanged();
  }

  // ============================================================
  // NOTIFICATION LISTENER
  // ============================================================

  void _onNotificationChanged() {
    if (!mounted) return;

    _dismissTimer?.cancel();

    final id = _service.foregroundNotification.value;
    final content = _service.foregroundContent;

    setState(() {
      _content = id != null && content?.id == id ? content : null;
    });

    if (_content == null) return;

    _dismissTimer = Timer(const Duration(seconds: 5), () {
      if (!mounted) return;

      if (_service.foregroundNotification.value == id) {
        _service.clearForegroundNotification();
      }
    });
  }

  void _dismiss() {
    _dismissTimer?.cancel();
    _service.clearForegroundNotification();
  }

  Future<void> _openNotification() async {
    final content = _content;

    if (content == null) return;

    await NotificationNavigationService.instance.openNotification(content.id);
  }
  // ============================================================
  // DYNAMIC NOTIFICATION ICON
  // ============================================================

  IconData _notificationIcon(String type) {
    switch (type) {
      case 'admin_announcement':
        return Icons.campaign_rounded;

      case 'new_message':
        return Icons.chat_bubble_rounded;

      case 'appointment_booked':
      case 'appointment_confirmation':
      case 'appointment_reminder':
        return Icons.calendar_month_rounded;

      case 'appointment_cancelled':
        return Icons.event_busy_rounded;

      case 'incoming_call':
        return Icons.videocam_rounded;

      case 'missed_call':
        return Icons.call_missed_rounded;

      case 'homework_assigned':
        return Icons.menu_book_rounded;

      case 'therapist_feedback':
        return Icons.rate_review_rounded;

      case 'therapist_assigned':
        return Icons.medical_services_rounded;

      case 'practice_reminder':
        return Icons.record_voice_over_rounded;

      default:
        return Icons.notifications_active_rounded;
    }
  }

  // ============================================================
  // DYNAMIC ICON COLOUR
  // ============================================================

  Color _iconColor(String type) {
    switch (type) {
      case 'new_message':
        return const Color(0xFF4979AF);

      case 'appointment_booked':
      case 'appointment_confirmation':
      case 'appointment_reminder':
      case 'incoming_call':
        return const Color(0xFF408C65);

      case 'appointment_cancelled':
      case 'missed_call':
        return const Color(0xFFD65C65);

      case 'homework_assigned':
      case 'practice_reminder':
        return const Color(0xFFB28A28);

      default:
        return const Color(0xFF8B5E9E);
    }
  }

  Color _iconBackground(String type) {
    switch (type) {
      case 'new_message':
        return const Color(0xFFE3EFFB);

      case 'appointment_booked':
      case 'appointment_confirmation':
      case 'appointment_reminder':
      case 'incoming_call':
        return const Color(0xFFDFF2E7);

      case 'appointment_cancelled':
      case 'missed_call':
        return const Color(0xFFFCE3E5);

      case 'homework_assigned':
      case 'practice_reminder':
        return const Color(0xFFFFF2C6);

      default:
        return const Color(0xFFF1E8F7);
    }
  }

  @override
  void dispose() {
    _dismissTimer?.cancel();

    _service.foregroundNotification.removeListener(_onNotificationChanged);

    super.dispose();
  }

  // ============================================================
  // GLOBAL BANNER LAYOUT
  // ============================================================

  @override
  Widget build(BuildContext context) {
    final content = _content;

    return Stack(
      fit: StackFit.expand,
      children: [
        widget.child,

        if (content != null)
          Positioned(
            top: 0,
            left: 12,
            right: 12,
            child: SafeArea(
              bottom: false,
              child: Padding(
                padding: const EdgeInsets.only(top: 8),
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: _openNotification,
                  child: _buildBanner(content),
                ),
              ),
            ),
          ),
      ],
    );
  }

  // ============================================================
  // WHITE IPHONE-STYLE BANNER
  // ============================================================

  Widget _buildBanner(ForegroundNotificationContent content) {
    return Material(
      color: background,
      elevation: 10,
      shadowColor: const Color(0x33000000),
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(24),
        side: const BorderSide(color: borderColor, width: 0.8),
      ),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 14, 8, 14),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            // Dynamic notification icon
            Container(
              width: 46,
              height: 46,
              decoration: BoxDecoration(
                color: _iconBackground(content.type),
                borderRadius: BorderRadius.circular(14),
              ),
              child: Icon(
                _notificationIcon(content.type),
                color: _iconColor(content.type),
                size: 25,
              ),
            ),

            const SizedBox(width: 12),

            // Actual notification content
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Row(
                    children: [
                      Expanded(
                        child: Text(
                          'TalkiePal',
                          style: TextStyle(
                            color: titleColor,
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),

                      SizedBox(width: 6),

                      Text(
                        'Just now',
                        style: TextStyle(color: mutedColor, fontSize: 10),
                      ),
                    ],
                  ),

                  const SizedBox(height: 5),

                  // Actual title
                  Text(
                    content.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: titleColor,
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                    ),
                  ),

                  const SizedBox(height: 3),

                  // Actual message
                  Text(
                    content.body,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: descriptionColor,
                      fontSize: 12,
                      fontWeight: FontWeight.w400,
                      height: 1.4,
                    ),
                  ),
                ],
              ),
            ),

            const SizedBox(width: 4),

            // Close button without Tooltip
            Semantics(
              label: 'Dismiss notification',
              button: true,
              child: InkWell(
                onTap: _dismiss,
                borderRadius: BorderRadius.circular(24),
                child: const SizedBox(
                  width: 48,
                  height: 48,
                  child: Icon(Icons.close_rounded, color: mutedColor, size: 20),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
