import 'package:flutter/foundation.dart';
import 'package:flutter_ringtone_player/flutter_ringtone_player.dart';

class CallRingtone {
  CallRingtone({required this.incoming});

  final bool incoming;

  static final _player = FlutterRingtonePlayer();
  static Future<void> _queue = Future.value();
  static CallRingtone? _owner;

  bool _closed = false;

  bool get _supported =>
      !kIsWeb &&
      defaultTargetPlatform == TargetPlatform.android;

  Future<void> _enqueue(Future<void> Function() action) {
    return _queue = _queue.then((_) async {
      try {
        await action();
      } catch (e) {
        debugPrint('Ringtone error: $e');
      }
    });
  }

  Future<void> start() => _enqueue(() async {
    if (!_supported || !incoming || _closed) return;
    if (identical(_owner, this)) return;

    if (_owner != null) {
      await _player.stop();
    }

    _owner = this;

    await _player.playRingtone(
      looping: true,
      asAlarm: false,
    );
  });

  Future<void> pause() => _enqueue(() async {
    if (!identical(_owner, this)) return;

    await _player.stop();
    _owner = null;
  });

  Future<void> close() {
    _closed = true;
    return pause();
  }
}