
import 'package:flutter/foundation.dart';

enum AppMode {
  none,
  parent,
  therapist,
  kid,
}

abstract final class AppModeService {
  static final ValueNotifier<AppMode> _mode =
      ValueNotifier<AppMode>(AppMode.none);

  static ValueListenable<AppMode> get modeListenable => _mode;

  static AppMode get currentMode => _mode.value;

  static bool get isParent =>
      currentMode == AppMode.parent;

  static bool get isTherapist =>
      currentMode == AppMode.therapist;

  static bool get isKid =>
      currentMode == AppMode.kid;

  static bool get isAdult =>
      isParent || isTherapist;

  static void setParentMode() {
    _mode.value = AppMode.parent;
  }

  static void setTherapistMode() {
    _mode.value = AppMode.therapist;
  }

  static void setKidMode() {
    _mode.value = AppMode.kid;
  }

  static void reset() {
    _mode.value = AppMode.none;
  }
}
