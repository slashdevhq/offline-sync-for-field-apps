import 'dart:async';

import 'store.dart';
import 'sync_engine.dart';

/// Calls `sync` at the right moments and sets the timer for the next try.
class SyncLoop {
  SyncLoop(this._app, {required this.onNotSaved, this.onDone});

  final SyncEngine _app;

  /// The phone is full. Say so on the screen. The loop tries again by itself.
  final void Function(NotSaved) onNotSaved;

  /// After every round: draw the screen again.
  final void Function()? onDone;

  Timer? _timer;
  bool _stopped = false;

  /// When the app opens, after a login, when the signal comes back and when
  /// somebody taps "Sync". It tries now, whatever the timer says.
  Future<void> wake() => _sync(now: true);

  /// After each new piece of work.
  Future<void> workAdded() => _sync(now: false);

  Future<void> _sync({required bool now}) async {
    if (_stopped) return;
    try {
      await _app.sync(now: now);
    } on NotSaved catch (problem) {
      onNotSaved(problem);
    }
    _timer?.cancel();
    if (_stopped) return;
    onDone?.call();
    final wait = _app.nextTryIn;
    if (wait != null) _timer = Timer(wait, workAdded);
  }

  /// Call this before closing the store.
  void stop() {
    _stopped = true;
    _timer?.cancel();
  }
}
