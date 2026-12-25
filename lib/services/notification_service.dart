import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app_mode_service.dart';
import 'notification_navigation_service.dart';

@immutable
class ForegroundNotificationContent {
  const ForegroundNotificationContent({
    required this.id,
    required this.title,
    required this.body,
    required this.type,
  });

  final String id;
  final String title;
  final String body;
  final String type;
}

class NotificationService {
  NotificationService._();

  static final NotificationService instance = NotificationService._();

  final FirebaseMessaging _messaging = FirebaseMessaging.instance;

  final FirebaseFirestore _firestore = FirebaseFirestore.instance;

  final FirebaseAuth _auth = FirebaseAuth.instance;

  final SharedPreferencesAsync _preferences = SharedPreferencesAsync();

  static const String _deviceKey = 'talkiepal_notification_device';

  StreamSubscription<String>? _tokenSubscription;
  StreamSubscription<RemoteMessage>? _messageSubscription;
  StreamSubscription<RemoteMessage>? _openedMessageSubscription;
  String? _initialNotificationId;
  String? _initialNotificationUid;
  DateTime? _initialNotificationExpiresAt;

  final ValueNotifier<String?> _foregroundNotification = ValueNotifier<String?>(
    null,
  );
  ValueListenable<String?> get foregroundNotification =>
      _foregroundNotification;

  ForegroundNotificationContent? _foregroundContent;
  ForegroundNotificationContent? get foregroundContent => _foregroundContent;

  StreamSubscription<User?>? _foregroundAuthSubscription;
  final Set<String> _seenForeground = <String>{};
  final Set<String> _pendingForeground = <String>{};
  int _foregroundEpoch = 0;

  void clearForegroundNotification() {
    _foregroundEpoch++;
    _foregroundContent = null;
    _foregroundNotification.value = null;
  }

  bool _initialized = false;
  bool _loggingOut = false;

  String? _registeredUid;
  String? _registeredToken;

  int _sessionVersion = 0;

  Future<void> _pendingOperation = Future<void>.value();

  // ============================================================
  // SERIAL OPERATIONS
  // ============================================================

  Future<void> _runSerial(Future<void> Function() operation) {
    final next = _pendingOperation.then((_) => operation());

    _pendingOperation = next.then<void>(
      (_) {},
      onError: (Object error, StackTrace stackTrace) {
        debugPrint('Notification operation failed');
      },
    );

    return next;
  }

  bool _isCurrentSession(String uid, int version) {
    return !_loggingOut &&
        _sessionVersion == version &&
        _auth.currentUser?.uid == uid;
  }

  // ============================================================
  // PERSISTENT DEVICE TRACKING
  // ============================================================

  Future<void> _restoreDeviceInformation() async {
    final savedDevice = await _preferences.getStringList(_deviceKey);

    if (savedDevice == null ||
        savedDevice.length != 2 ||
        savedDevice[0].isEmpty ||
        savedDevice[1].isEmpty) {
      _registeredUid = null;
      _registeredToken = null;
      return;
    }

    _registeredUid = savedDevice[0];
    _registeredToken = savedDevice[1];

    debugPrint('Previous notification device restored');
  }

  Future<void> _persistDeviceInformation(String uid, String token) async {
    await _preferences.setStringList(_deviceKey, [uid, token]);

    _registeredUid = uid;
    _registeredToken = token;

    debugPrint('Notification device information saved');
  }

  Future<void> _clearDeviceInformation() async {
    await _preferences.remove(_deviceKey);

    _registeredUid = null;
    _registeredToken = null;

    debugPrint('Stored notification device cleared');
  }

  // ============================================================
  // INITIALIZATION
  // ============================================================

  Future<void> initialize() async {
    if (_initialized || kIsWeb) return;

    try {
      await _restoreDeviceInformation();

      // Prevent automatic token generation before
      // the current account has been validated.
      await _messaging.setAutoInitEnabled(false);

      _tokenSubscription = _messaging.onTokenRefresh.listen((token) {
        final uid = _registeredUid;
        final version = _sessionVersion;

        if (uid == null || !_isCurrentSession(uid, version)) {
          return;
        }

        unawaited(_handleTokenRefresh(uid, token, version));
      });

      AppModeService.modeListenable.addListener(_handleNotificationModeChanged);
      _foregroundAuthSubscription = _auth.authStateChanges().listen((_) {
        clearForegroundNotification();
        _seenForeground.clear();
      });
      _messageSubscription = FirebaseMessaging.onMessage.listen((message) {
        unawaited(_handleForegroundMessage(message));
      });

      _openedMessageSubscription = FirebaseMessaging.onMessageOpenedApp.listen((
        message,
      ) {
        final notificationId = message.data['notificationId'];

        if (notificationId is! String) return;

        unawaited(
          NotificationNavigationService.instance.openBackgroundNotification(
            notificationId,
          ),
        );
      });
      await _captureInitialNotification();

      _initialized = true;

      debugPrint('Notification service initialized');
    } catch (_) {
      debugPrint('Notification initialization failed');
    }
  }

  // ============================================================
  // TERMINATED NOTIFICATION HANDLING
  // ============================================================
  void _handleNotificationModeChanged() {
    clearForegroundNotification();

    if (AppModeService.isKid) {
      clearInitialNotification();
    }
  }

  void clearInitialNotification() {
    _initialNotificationId = null;
    _initialNotificationUid = null;
    _initialNotificationExpiresAt = null;
  }

  Future<void> _captureInitialNotification() async {
    try {
      final message = await _messaging.getInitialMessage();

      if (message == null || _loggingOut) return;

      final notificationId = message.data['notificationId'];
      final uid = _registeredUid;

      if (uid == null ||
          notificationId is! String ||
          notificationId.trim().isEmpty ||
          notificationId.contains('/') ||
          notificationId == '.' ||
          notificationId == '..' ||
          notificationId.length > 1500) {
        return;
      }

      final currentUid = _auth.currentUser?.uid;

      if (currentUid != null && currentUid != uid) {
        return;
      }

      _initialNotificationId = notificationId;
      _initialNotificationUid = uid;
      _initialNotificationExpiresAt = DateTime.now().add(
        const Duration(minutes: 5),
      );

      debugPrint('[Terminated] Initial notification captured');
    } catch (_) {
      debugPrint('[Terminated] Initial notification capture failed');
    }
  }

  Future<void> openPendingInitialNotification() async {
    final notificationId = _initialNotificationId;
    final expectedUid = _initialNotificationUid;
    final expiresAt = _initialNotificationExpiresAt;

    if (notificationId == null || expectedUid == null || expiresAt == null) {
      return;
    }

    if (DateTime.now().isAfter(expiresAt)) {
      clearInitialNotification();
      return;
    }

    final currentUid = _auth.currentUser?.uid;

    if (currentUid == null) return;

    if (currentUid != expectedUid ||
        _registeredUid != expectedUid ||
        _loggingOut ||
        AppModeService.isKid) {
      clearInitialNotification();
      return;
    }

    if (!AppModeService.isAdult) return;

    // Consume the pending notification only once.
    clearInitialNotification();

    await NotificationNavigationService.instance.openBackgroundNotification(
      notificationId,
    );
  }

  // ============================================================
  // FOREGROUND NOTIFICATION VALIDATION
  // ============================================================

  Future<void> _handleForegroundMessage(RemoteMessage message) async {
    final uid = _auth.currentUser?.uid;
    final id = message.data['notificationId'];
    final mode = AppModeService.currentMode;
    final version = _sessionVersion;
    final epoch = _foregroundEpoch;

    if (uid == null ||
        id is! String ||
        id.trim().isEmpty ||
        id.contains('/') ||
        id == '.' ||
        id == '..' ||
        id.length > 1500 ||
        !AppModeService.isAdult ||
        _registeredUid != uid ||
        !_isCurrentSession(uid, version)) {
      return;
    }

    final key = '$uid:$id';
    final pendingKey = '$epoch:$key';
    if (_seenForeground.contains(key) || !_pendingForeground.add(pendingKey)) {
      return;
    }

    bool stillValid() =>
        _isCurrentSession(uid, version) &&
        _registeredUid == uid &&
        _foregroundEpoch == epoch &&
        AppModeService.currentMode == mode;

    try {
      final userRef = _firestore.collection('users').doc(uid);
      final notification = await userRef
          .collection('notifications')
          .doc(id)
          .get(const GetOptions(source: Source.server))
          .timeout(const Duration(seconds: 8));
      if (!stillValid() ||
          !notification.exists ||
          notification.data()?['isRead'] != false) {
        return;
      }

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
              data['verificationStatus'] != 'verified') ||
          (data.containsKey('pushNotificationsEnabled') &&
              data['pushNotificationsEnabled'] != true)) {
        return;
      }

      if (!_seenForeground.add(key)) return;
      if (_seenForeground.length > 200) {
        _seenForeground.remove(_seenForeground.first);
      }
      final content = notification.data()!;
      String safeText(Object? value, String fallback, int limit) {
        if (value is! String || value.trim().isEmpty) return fallback;
        final text = value.trim();
        return String.fromCharCodes(text.runes.take(limit));
      }

      _foregroundContent = ForegroundNotificationContent(
        id: id,
        title: safeText(content['title'], 'New Notification', 100),
        body: safeText(content['body'], 'You have a new notification.', 1000),
        type: safeText(content['type'], 'general', 64),
      );
      _foregroundNotification.value = id;
      debugPrint('[Foreground] Notification validated');
    } catch (_) {
      debugPrint('[Foreground] Notification validation failed');
    } finally {
      _pendingForeground.remove(pendingKey);
    }
  }

  // ============================================================
  // NOTIFICATION PERMISSION
  // ============================================================

  Future<bool> requestPermission() async {
    if (kIsWeb) return false;

    final settings = await _messaging.requestPermission(
      alert: true,
      badge: true,
      sound: true,
    );

    return settings.authorizationStatus == AuthorizationStatus.authorized ||
        settings.authorizationStatus == AuthorizationStatus.provisional;
  }

  // ============================================================
  // ACCOUNT VALIDATION
  // ============================================================

  Future<bool> _isEligibleUser(String uid) async {
    if (_auth.currentUser?.uid != uid) return false;

    final snapshot = await _firestore
        .collection('users')
        .doc(uid)
        .get(const GetOptions(source: Source.server));

    if (!snapshot.exists) return false;

    final data = snapshot.data()!;

    final role = (data['role'] ?? '').toString().toLowerCase().trim();

    final accountStatus = (data['accountStatus'] ?? 'active')
        .toString()
        .toLowerCase()
        .trim();

    return (role == 'parent' || role == 'therapist') &&
        data['isActive'] == true &&
        accountStatus != 'suspended';
  }

  // ============================================================
  // REGISTER DEVICE
  // ============================================================

  Future<void> registerDevice() async {
    if (kIsWeb) return;

    final uid = _auth.currentUser?.uid;

    if (uid == null) return;

    // Discard pending notifications from another account.
    if (_initialNotificationUid != null && _initialNotificationUid != uid) {
      clearInitialNotification();
    }

    clearForegroundNotification();
    final version = ++_sessionVersion;

    _loggingOut = false;

    try {
      await _runSerial(() async {
        if (!_isCurrentSession(uid, version)) return;

        await initialize();

        if (!_initialized) return;

        if (!_isCurrentSession(uid, version)) return;

        final eligible = await _isEligibleUser(uid);

        if (!eligible) {
          debugPrint('Account is not eligible for notifications');
          return;
        }

        // If a different account previously registered
        // this device, invalidate its old FCM token.
        if (_registeredUid != null && _registeredUid != uid) {
          debugPrint('Previous account detected');

          await _messaging.setAutoInitEnabled(false);

          await _messaging.deleteToken().timeout(const Duration(seconds: 10));

          await _clearDeviceInformation();
        }

        if (!_isCurrentSession(uid, version)) return;

        final allowed = await requestPermission();

        if (!allowed) {
          debugPrint('Notification permission denied');
          return;
        }

        if (!_isCurrentSession(uid, version)) return;

        await _messaging.setAutoInitEnabled(true);

        final token = await _messaging.getToken();

        if (token == null || token.trim().isEmpty) {
          debugPrint('FCM token unavailable');
          return;
        }

        if (!_isCurrentSession(uid, version)) return;

        await _saveToken(uid, token, version);
      });
    } catch (_) {
      debugPrint('Device registration failed');
    }
  }

  // ============================================================
  // SAVE DEVICE TOKEN
  // ============================================================

  Future<void> _saveToken(String uid, String token, int version) async {
    if (!_isCurrentSession(uid, version) || token.trim().isEmpty) {
      return;
    }

    final eligible = await _isEligibleUser(uid);

    if (!eligible || !_isCurrentSession(uid, version)) {
      return;
    }

    final ref = _firestore.collection('users').doc(uid);

    final oldToken = _registeredUid == uid ? _registeredToken : null;

    await _firestore.runTransaction((transaction) async {
      final snapshot = await transaction.get(ref);

      if (!snapshot.exists) {
        throw StateError('User profile not found');
      }

      final data = snapshot.data()!;

      final tokens = <String>{
        if (data['fcmTokens'] is List)
          ...(data['fcmTokens'] as List).whereType<String>(),
      };

      if (oldToken != null && oldToken != token) {
        tokens.remove(oldToken);
      }

      tokens.add(token);

      if (!_isCurrentSession(uid, version)) {
        throw StateError('Account session changed');
      }

      transaction.update(ref, {'fcmTokens': tokens.toList()});
    });

    // Retain tracking information for logout cleanup,
    // including when logout starts during the transaction.
    _registeredUid = uid;
    _registeredToken = token;

    await _persistDeviceInformation(uid, token);

    debugPrint('FCM device token saved successfully');
  }

  // ============================================================
  // TOKEN REFRESH
  // ============================================================

  Future<void> _handleTokenRefresh(
    String uid,
    String token,
    int version,
  ) async {
    try {
      await _runSerial(() async {
        if (!_isCurrentSession(uid, version) || _registeredUid != uid) {
          return;
        }

        await _saveToken(uid, token, version);
      });
    } catch (_) {
      debugPrint('FCM token refresh failed');
    }
  }

  // ============================================================
  // LOGOUT AND TOKEN CLEANUP
  // ============================================================

  Future<void> removeDeviceToken({
    bool preserveInitialNotification = false,
  }) async {
    if (kIsWeb) return;

    final currentUid = _auth.currentUser?.uid;

    final canPreserveInitialNotification =
        preserveInitialNotification &&
        currentUid != null &&
        _initialNotificationUid == currentUid &&
        _initialNotificationId != null &&
        _initialNotificationExpiresAt != null &&
        DateTime.now().isBefore(_initialNotificationExpiresAt!) &&
        AppModeService.currentMode == AppMode.none;

    _loggingOut = true;
    _sessionVersion++;

    if (!canPreserveInitialNotification) {
      clearInitialNotification();
    }

    clearForegroundNotification();
    _seenForeground.clear();

    final uid = _auth.currentUser?.uid;

    try {
      await _runSerial(() async {
        if (!_initialized) {
          await initialize();
        }

        String? currentToken;

        try {
          await _messaging.setAutoInitEnabled(false);
        } catch (_) {
          debugPrint('Unable to disable FCM auto initialization');
        }

        try {
          currentToken = await _messaging.getToken().timeout(
            const Duration(seconds: 8),
          );
        } catch (_) {
          debugPrint('Unable to retrieve current FCM token');
        }

        final tokensToRemove = <String>{
          if (_registeredUid == null || _registeredUid == uid) ?currentToken,
          if (_registeredUid == uid) ?_registeredToken,
        };

        // Remove only this device's tokens.
        // Other devices belonging to the same account
        // remain registered.
        if (uid != null &&
            _auth.currentUser?.uid == uid &&
            tokensToRemove.isNotEmpty) {
          try {
            await _firestore
                .collection('users')
                .doc(uid)
                .update({
                  'fcmTokens': FieldValue.arrayRemove(tokensToRemove.toList()),
                })
                .timeout(const Duration(seconds: 8));

            debugPrint('FCM token removed from Firestore');
          } catch (_) {
            debugPrint('Firestore token cleanup failed');
          }
        }

        // Invalidate the local FCM token even when
        // Firestore cleanup fails.
        try {
          await _messaging.deleteToken().timeout(const Duration(seconds: 8));

          await _clearDeviceInformation();

          debugPrint('Local FCM token deleted');
        } catch (_) {
          // Preserve tracking information so cleanup
          // can be attempted during a later login.
          debugPrint('Token cleanup incomplete; tracking retained');
        }
      });
    } catch (_) {
      debugPrint('Notification logout cleanup failed');
    }
  }

  // ============================================================
  // NOTIFICATION HISTORY
  // ============================================================

  Stream<QuerySnapshot<Map<String, dynamic>>> getNotifications() {
    final user = _auth.currentUser;

    if (user == null) {
      return const Stream.empty();
    }

    return _firestore
        .collection('users')
        .doc(user.uid)
        .collection('notifications')
        .orderBy('createdAt', descending: true)
        .snapshots();
  }

  // ============================================================
  // PUSH NOTIFICATION PREFERENCE
  // ============================================================

  Future<bool> getPushNotificationPreference() async {
    final user = _auth.currentUser;

    if (user == null) {
      throw StateError('User is not signed in.');
    }

    final snapshot = await _firestore
        .collection('users')
        .doc(user.uid)
        .get(const GetOptions(source: Source.server));

    if (_auth.currentUser?.uid != user.uid) {
      throw StateError('Account session changed.');
    }

    if (!snapshot.exists) {
      throw StateError('User profile not found.');
    }

    final data = snapshot.data()!;

    // Existing accounts without a preference
    // have push notifications enabled by default.
    if (!data.containsKey('pushNotificationsEnabled')) {
      return true;
    }

    return data['pushNotificationsEnabled'] == true;
  }

  Future<void> setPushNotificationPreference(bool enabled) async {
    if (!enabled) clearForegroundNotification();
    final user = _auth.currentUser;

    if (user == null) {
      throw StateError('User is not signed in.');
    }

    await _firestore.collection('users').doc(user.uid).update({
      'pushNotificationsEnabled': enabled,
    });

    if (_auth.currentUser?.uid != user.uid) {
      throw StateError('Account session changed.');
    }
  }

  // ============================================================
  // MARK AS READ
  // ============================================================

  Future<void> markAsRead(String notificationId) async {
    final user = _auth.currentUser;

    if (user == null) return;

    await _firestore
        .collection('users')
        .doc(user.uid)
        .collection('notifications')
        .doc(notificationId)
        .update({'isRead': true});
  }

  // ============================================================
  // UNREAD NOTIFICATION COUNT
  // ============================================================

  Stream<int> unreadCount() {
    final user = _auth.currentUser;

    if (user == null) {
      return Stream.value(0);
    }

    return _firestore
        .collection('users')
        .doc(user.uid)
        .collection('notifications')
        .where('isRead', isEqualTo: false)
        .snapshots()
        .map((snapshot) => snapshot.docs.length);
  }

  // ============================================================
  // DISPOSE
  // ============================================================

  Future<void> dispose() async {
    _loggingOut = true;
    _sessionVersion++;

    clearForegroundNotification();
    _seenForeground.clear();
    AppModeService.modeListenable.removeListener(
      _handleNotificationModeChanged,
    );
    await _foregroundAuthSubscription?.cancel();
    _foregroundAuthSubscription = null;

    await _tokenSubscription?.cancel();
    await _messageSubscription?.cancel();
    await _openedMessageSubscription?.cancel();
    _openedMessageSubscription = null;

    _tokenSubscription = null;
    _messageSubscription = null;

    _registeredUid = null;
    _registeredToken = null;

    // Do not remove persistent information here.
    // Closing the service is not the same as logout.
    _initialized = false;
  }
}
