import 'package:flutter/material.dart';
import 'app_mode_service.dart';

class AppModeObserver extends NavigatorObserver {
  final List<Route<dynamic>> _routes = [];

  // Track navigation changes.
  static int _routeVersion = 0;

  static int get routeVersion => _routeVersion;

  void _updateMode() {
    _routeVersion++;
    debugPrint(
      '[AppMode] Route stack: '
      '${_routes.map((route) => route.settings.name ?? "unnamed").toList()}',
    );

    AppMode mode = AppMode.none;

    for (final route in _routes.reversed) {
      final name = route.settings.name;

      switch (name) {
        case 'parent_home':
          mode = AppMode.parent;
          break;

        case 'therapist_home':
          mode = AppMode.therapist;
          break;

        case 'kids_home':
          mode = AppMode.kid;
          break;

        case '/':
        case 'login':
        case 'register':
        case 'choose_role':
        case 'admin_login':
        case 'admin_home':
        case 'kids_profile_selection':
          AppModeService.reset();

          debugPrint(
            '[AppMode] Current mode: '
            '${AppModeService.currentMode.name}',
          );

          return;
      }

      if (mode != AppMode.none) {
        break;
      }
    }

    switch (mode) {
      case AppMode.parent:
        AppModeService.setParentMode();
        break;

      case AppMode.therapist:
        AppModeService.setTherapistMode();
        break;

      case AppMode.kid:
        AppModeService.setKidMode();
        break;

      case AppMode.none:
        AppModeService.reset();
        break;
    }

    debugPrint(
      '[AppMode] Current mode: '
      '${AppModeService.currentMode.name}',
    );
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didPush(route, previousRoute);

    _routes.add(route);
    _updateMode();
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didPop(route, previousRoute);

    _routes.remove(route);
    _updateMode();
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didRemove(route, previousRoute);

    _routes.remove(route);
    _updateMode();
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    super.didReplace(newRoute: newRoute, oldRoute: oldRoute);

    final index = oldRoute == null ? -1 : _routes.indexOf(oldRoute);

    if (index >= 0) {
      if (newRoute != null) {
        _routes[index] = newRoute;
      } else {
        _routes.removeAt(index);
      }
    } else if (newRoute != null) {
      _routes.add(newRoute);
    }

    _updateMode();
  }
}
