import 'dart:async';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import '../services/current_kid.dart';
import '../services/homework_catalog.dart';

/// Keep the selected child in scope through result pages and retry routes.
/// A nested Navigator prevents the game result's pushReplacement from ending
/// the outer homework route early.
class HomeworkPracticeHost extends StatefulWidget {
  const HomeworkPracticeHost({
    super.key,
    required this.activity,
    required this.parentUid,
    required this.childId,
    required this.childName,
  });
  final HomeworkActivity activity;
  final String parentUid;
  final String childId;
  final String childName;

  @override
  State<HomeworkPracticeHost> createState() => _HomeworkPracticeHostState();
}

class _HomeworkPracticeHostState extends State<HomeworkPracticeHost> {
  final _navigator = GlobalKey<NavigatorState>();
  final _oldId = CurrentKid.id;
  final _oldName = CurrentKid.name;
  final _oldPhoto = CurrentKid.photo;
  StreamSubscription<User?>? _authChanges;
  bool _exiting = false;

  @override
  void initState() {
    super.initState();
    CurrentKid.select(name: widget.childName, id: widget.childId,
        photo: _oldId == widget.childId ? _oldPhoto : null);
    _authChanges = FirebaseAuth.instance.authStateChanges().listen((user) {
      if (user?.uid != widget.parentUid) _exit();
    });
  }

  @override
  void dispose() {
    _authChanges?.cancel();
    if (CurrentKid.id == widget.childId) {
      final sameAccount = FirebaseAuth.instance.currentUser?.uid == widget.parentUid;
      CurrentKid.id = sameAccount ? _oldId : null;
      CurrentKid.name = sameAccount ? _oldName : null;
      CurrentKid.photo = sameAccount ? _oldPhoto : null;
    }
    super.dispose();
  }

  void _exit() {
    if (!mounted || _exiting || ModalRoute.of(context)?.isCurrent != true) return;
    _exiting = true;
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    return NavigatorPopHandler<Object?>(
      onPopWithResult: (result) {
        _navigator.currentState?.pop(result);
      },
      child: Navigator(
        key: _navigator,
        onGenerateInitialRoutes: (navigator, initialRoute) => [
          MaterialPageRoute<void>(builder: (_) => _ReturnToHomework(onReturn: _exit)),
          MaterialPageRoute<void>(builder: (_) => widget.activity.open()),
        ],
        onGenerateRoute: (_) => MaterialPageRoute<void>(
          builder: (_) => _ReturnToHomework(onReturn: _exit),
        ),
      ),
    );
  }
}

class _ReturnToHomework extends StatelessWidget {
  const _ReturnToHomework({required this.onReturn});
  final VoidCallback onReturn;

  @override
  Widget build(BuildContext context) {
    if (ModalRoute.of(context)?.isCurrent == true) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (context.mounted && ModalRoute.of(context)?.isCurrent == true) {
          onReturn();
        }
      });
    }
    return Scaffold(
      body: Center(child: FilledButton(
        onPressed: onReturn,
        child: const Text('Return to Homework'),
      )),
    );
  }
}
