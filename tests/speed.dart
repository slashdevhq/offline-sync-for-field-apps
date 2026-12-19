// How long a big queue takes. Not a test: the times depend on the computer.
//
//   dart tests/speed.dart

import 'phone.dart';

Future<void> main() async {
  for (final count in [1000, 10000]) {
    final phone = await Phone.withJobs();
    final watch = Stopwatch()..start();
    String lap() {
      final time = watch.elapsedMilliseconds / 1000;
      watch.reset();
      return '${time.toStringAsFixed(2)} s';
    }

    for (var i = 0; i < count; i++) {
      await phone.engine.addNote('DEMO-1', 'Note number $i');
    }
    final save = lap();
    await phone.restart();
    final open = lap();
    await phone.engine.sync();
    final left = phone.engine.waiting.length;
    print('$count notes: save $save, open $open, send ${lap()}, left $left');
    await phone.throwAway();
  }
}
