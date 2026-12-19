// The second program crash_test.dart runs. With "open" it only tries to open
// the queue. With "notes" it saves and sends notes until it gets killed.

import 'dart:io';

import '../sync_core/lib/sync_core.dart';

Future<void> main(List<String> args) async {
  if (args.first == 'open') {
    try {
      await (await FileStore.open(args[1])).close();
      stdout.write('opened');
    } on FileSystemException {
      stdout.write('locked');
    }
    return;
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
