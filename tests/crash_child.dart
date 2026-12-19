// The second program crash_test.dart runs. With "open" it only tries to open
// the queue. With "photo" it keeps saving
// one photo. With "notes" it saves and sends notes until it gets killed.

import 'dart:io';
import 'dart:typed_data';

import '../sync_core/lib/sync_core.dart';

const _size = 8 * 1024 * 1024;

Future<void> main(List<String> args) async {
  if (args.first == 'open') {
    try {
      await (await FileStore.open(args[1])).close();
      stdout.write('opened');
    } on AlreadyOpen {
      stdout.write('locked');
    }
    return;
  }
  if (args.first == 'photo') {
    // Saves one photo over and over, all 0s and then all 1s.
    final store = await FileStore.open(args[1]);
    for (var i = 0; ; i++) {
      await store.savePhoto(
        'same',
        Uint8List(_size)..fillRange(0, _size, i % 2),
      );
      if (i == 0) stdout.writeln('saved');
    }
  }
  final [_, folder, port, token] = args;
  final store = await FileStore.open(folder);
  final engine = SyncEngine(
    store,
    HttpOffice(Uri.parse('http://127.0.0.1:$port')),
    person: 'dana',
  );
  engine.signIn(Session('dana', token));
  if (engine.jobs.isEmpty) await engine.sync();
  while (true) {
    final text = '$pid-${DateTime.now().microsecondsSinceEpoch}';
    await engine.addNote('DEMO-1', text);
    stdout.writeln('saved $text'); // only after it's on disk
    await engine.sync();
  }
}
