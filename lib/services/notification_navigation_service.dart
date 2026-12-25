import 'package:flutter/material.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:cloud_firestore/cloud_firestore.dart';

import 'app_mode_service.dart';
import 'notification_service.dart';
import '../shared/notification_screen.dart';
import 'app_mode_observer.dart';

class NotificationNavigationService {
  NotificationNavigationService._();

  static final NotificationNavigationService instance =
      NotificationNavigationService._();

  final GlobalKey<NavigatorState> navigatorKey = GlobalKey<NavigatorState>();

  bool _isOpening = false;

  // ============================================================
  // NOTIFICATION ID VALIDATION
  // ============================================================

  bool _isValidNotificationId(String id) {
    return id.trim().isNotEmpty &&
        !id.contains('/') &&
        id != '.' &&
        id != '..' &&
        id.length <= 1500;
  }

  // ============================================================
  // FOREGROUND NOTIFICATION NAVIGATION
  // ============================================================

  Future<void> openNotification(String notificationId) async {
    final service = NotificationService.instance;
    final content = service.foregroundContent;

    // Only open the currently validated banner.
    if (content == null ||
        content.id != notificationId ||
        service.foregroundNotification.value != notificationId) {
      return;
    }

    await _openValidatedNotification(
      notificationId,
      foregroundStillValid: () =>
          identical(service.foregroundContent, content) &&
          service.foregroundNotification.value == notificationId,
    );
  }

  // ============================================================
  // BACKGROUND NOTIFICATION NAVIGATION
  // ============================================================

  Future<void> openBackgroundNotification(String notificationId) async {
    await _openValidatedNotification(notificationId);
  }

  // ============================================================
  // SHARED SECURE NAVIGATION
  // ============================================================

  Future<void> _openValidatedNotification(
    String notificationId, {
    bool Function()? foregroundStillValid,
  }) async {
    if (_isOpening) return;

    final auth = FirebaseAuth.instance;
    final user = auth.currentUser;
    final mode = AppModeService.currentMode;

    // Only Parent and Therapist modes are allowed.
    if (user == null || !AppModeService.isAdult) {
      return;
    }

    if (!_isValidNotificationId(notificationId)) {
      return;
    }

    final uid = user.uid;
    final service = NotificationService.instance;

    // Capture the current navigation state.
    final initialRouteVersion = AppModeObserver.routeVersion;

    bool sessionChanged = false;

    void onModeChanged() {
      sessionChanged = true;
    }

    _isOpening = true;

    AppModeService.modeListenable.addListener(onModeChanged);

    final authSubscription = auth.authStateChanges().listen((currentUser) {
      if (currentUser?.uid != uid) {
        sessionChanged = true;
      }
    });

    bool stillValid() {
      return !sessionChanged &&
          auth.currentUser?.uid == uid &&
          AppModeService.currentMode == mode &&
          AppModeService.isAdult &&
          AppModeObserver.routeVersion == initialRouteVersion &&
          (foregroundStillValid?.call() ?? true);
    }

    try {
      final userRef = FirebaseFirestore.instance.collection('users').doc(uid);

      // Verify notification ownership using Firestore.
      final notification = await userRef
          .collection('notifications')
          .doc(notificationId)
          .get(const GetOptions(source: Source.server))
          .timeout(const Duration(seconds: 8));

      if (!stillValid() || !notification.exists) {
        return;
      }

      // Verify the current account.
      final profile = await userRef
          .get(const GetOptions(source: Source.server))
          .timeout(const Duration(seconds: 8));

      final data = profile.data();

      if (!stillValid() ||
          data == null ||
          data['isActive'] != true ||
          data['accountStatus'] == 'suspended' ||
          data['role'] != mode.name ||
          (mode == AppMode.therapist &&
              data['verificationStatus'] != 'verified')) {
        return;
      }

      // Verify that push notifications remain enabled.
      if (data.containsKey('pushNotificationsEnabled') &&
          data['pushNotificationsEnabled'] != true) {
        return;
      }

      final navigator = navigatorKey.currentState;

      if (navigator == null || !navigator.mounted) {
        return;
      }

      if (!stillValid()) return;

      // Dismiss any existing foreground banner.
      service.clearForegroundNotification();

      // Open the current account's Notification History.
      await navigator.push<void>(
        MaterialPageRoute<void>(
          settings: const RouteSettings(name: 'notification_history'),
          builder: (_) => const NotificationScreen(),
        ),
      );
    } catch (_) {
      debugPrint('[NotificationNavigation] Unable to open notification');
    } finally {
      AppModeService.modeListenable.removeListener(onModeChanged);

      await authSubscription.cancel();

      _isOpening = false;
    }
  }
}
