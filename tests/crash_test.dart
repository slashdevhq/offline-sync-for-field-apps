import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import '../server/mock_server.dart';
import '../sync_core/lib/sync_core.dart';
import 'check.dart';

Future<T> withFolder<T>(Future<T> Function(Directory) body) async {
  final folder = await Directory.systemTemp.createTemp('field-app-crash-');
  try {
    return await body(folder);
  } finally {
    await folder.delete(recursive: true);
  }
}

void main() {
  test('killed mid-write: file cut at every possible byte', () async {
    await withFolder((folder) async {
      var store = await FileStore.open('${folder.path}/whole');
      for (var i = 0; i < 4; i++) {
        await store.append({'n': i, 'text': 'nöte $i'});
      }
      await store.close();
      final bytes = await File('${folder.path}/whole/journal.txt')
          .readAsBytes();
      for (var cut = 0; cut <= bytes.length; cut++) {
        final path = '${folder.path}/cut$cut';
        await Directory(path).create();
        await File('$path/journal.txt').writeAsBytes(bytes.sublist(0, cut));
        final complete = bytes.take(cut).where((b) => b == 10).length;
        final torn = cut > 0 && bytes[cut - 1] != 10;
        store = await FileStore.open(path);
        same(store.records.length, complete, 'cut at $cut');
        same(store.unfinishedLine, torn, 'cut at $cut');
        same(store.damagedRecords, 0, 'an unfinished line is no loss');
        await store.append({'n': 'new'}); // must not join the torn line
        await store.close();
        store = await FileStore.open(path);
        same(store.records.length, complete + 1, 'cut at $cut, reopened');
        same(store.unfinishedLine, false);
        await store.close();
      }
    });
  });

  test(
    'a damaged line in the middle is counted, the rest still works',
    () async {
      await withFolder((folder) async {
        var store = await FileStore.open(folder.path);
        final note = {
          'id': 'a', 'number': 1, 'job': 'J', 'person': 'dana', //
          'kind': 'note', 'phoneTime': '', 'text': 'first',
        };
        await store.append({'what': 'added', 'change': note});
        await store.append({'what': 'sent', 'id': 'a', 'version': null});
        await store.append({
          'what': 'added',
          'change': {...note, 'id': 'b', 'number': 2, 'text': 'second'},
        });
        await store.close();
        final file = File('${folder.path}/journal.txt');
        final bytes = await file.readAsBytes();
        bytes[40] ^= 1;
        await file.writeAsBytes(bytes);
        store = await FileStore.open(folder.path);
        same(store.damagedRecords, 1);
        final engine = SyncEngine(
          store,
          HttpOffice(Uri.parse('http://localhost:1')),
          person: 'dana',
        );
        same(engine.waiting.map((c) => c.text), ['second']);
        await store.close();

        // It keeps saying so until somebody has seen it.
        store = await FileStore.open(folder.path);
        same(store.damagedRecords, 1, 'after a restart');
        // As if it was killed between putting it aside and cleaning the file.
        await store.close();
        await file.writeAsBytes(bytes);
        store = await FileStore.open(folder.path);
        same(store.damagedRecords, 1, 'not counted twice');
        await store.acknowledgeDamage();
        same(store.damagedRecords, 0);
        await store.close();
        store = await FileStore.open(folder.path);
        same(store.damagedRecords, 0);
        same(store.records.length, 2);
        await store.close();
        final kept = await File('${folder.path}/damaged-seen.txt')
            .readAsString();
        same(kept.contains('"text"'), true, 'the bytes are still there');
      });
    },
  );

  test('two copies of the app cannot open one queue', () async {
    await withFolder((folder) async {
      final store = await FileStore.open(folder.path);
      await throws<AlreadyOpen>(() => FileStore.open(folder.path));
      Future<String> openElsewhere() async =>
          '${(await Process.run(Platform.resolvedExecutable, [_child, 'open', folder.path])).stdout}';
      same(await openElsewhere(), 'locked');
      await store.close();
      same(await openElsewhere(), 'opened');
    });
  });

  test('two isolates cannot open one queue, and no work is lost', () async {
    await withFolder((folder) async {
      final path = folder.path;
      // Eight at once: whoever gets in saves 30 records.
      final saved = await Future.wait([
        for (var i = 0; i < 8; i++) Isolate.run(() => _save30(path, '$i')),
      ]);
      final confirmed = saved.fold(0, (a, b) => a + b);
      var store = await FileStore.open(path);
      same(confirmed >= 30, true);
      same(store.records.length, confirmed);

      // This one is open, so another isolate is refused, twice in a row.
      same(await Isolate.run(() => _save30(path, 'x')), 0);
      same(await Isolate.run(() => _save30(path, 'y')), 0);
      await store.append({'still': 'working'});
      await store.close();

      // An isolate that ends or is killed without closing lets go as well.
      await Isolate.run(() => _openAndForget(path));
      await _waitUntilFree(path);
      final news = ReceivePort();
      final isolate = await Isolate.spawn(_openAndStay, (path, news.sendPort));
      await news.first;
      await throws<AlreadyOpen>(() => FileStore.open(path));
      isolate.kill(priority: Isolate.immediate);
      await _waitUntilFree(path);
      store = await FileStore.open(path);
      same(store.records.length, confirmed + 1);
      same(store.damagedRecords, 0);
      await store.close();
    });
  });

  test('a photo is saved completely or not at all, also when killed', () async {
    await withFolder((folder) async {
      final random = Random(3);
      for (var round = 0; round < 8; round++) {
        final child = await Process.start(Platform.resolvedExecutable, [
          _child,
          'photo',
          folder.path,
        ]);
        await child.stdout.first;
        await Future<void>.delayed(Duration(milliseconds: random.nextInt(40)));
        child.kill(ProcessSignal.sigkill);
        await child.exitCode;
        final store = await FileStore.open(folder.path);
        final photo = (await store.readPhoto('same'))!;
        same(photo.length, 8 * 1024 * 1024);
        same(photo.toSet().length, 1, 'half old, half new');
        await store.close();
      }
    });
  });

  test('killed for real, 25 times, while saving and sending', () async {
    final office = MockServer();
    final port = await office.start();
    office.trouble.slow = const Duration(milliseconds: 2);
    final random = Random(7);
    final confirmed = <String>{};
    var killed = 0;
    await withFolder((folder) async {
      for (var round = 0; round < 25; round++) {
        final child = await Process.start(Platform.resolvedExecutable, [
          _child,
          'notes',
          folder.path,
          '$port',
          office.logIn('dana'),
        ]);
        final lines = child.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .listen((line) {
              if (line.startsWith('saved ')) confirmed.add(line.substring(6));
            });
        final ended = lines.asFuture<void>();
        // Wait until it's working, then pull the plug at a random moment.
        final enough = confirmed.length + 1 + random.nextInt(8);
        while (confirmed.length < enough) {
          await Future<void>.delayed(const Duration(milliseconds: 1));
        }
        await Future<void>.delayed(
          Duration(microseconds: random.nextInt(4000)),
        );
        child.kill(ProcessSignal.sigkill);
        if (await child.exitCode == -9) killed++;
        await ended;
      }
      same(killed, 25);

      office.trouble.slow = Duration.zero;
      final store = await FileStore.open(folder.path);
      final http = HttpOffice(Uri.parse('http://127.0.0.1:$port'));
      final engine = SyncEngine(store, http, person: 'dana')
        ..signIn(Session('dana', office.logIn('dana')));
      await engine.sync(now: true);
      same(engine.waiting.length, 0);
      http.close();
      await store.close();
    });
    final arrived = [
      for (final n in office.jobs['DEMO-1']!.notes) '${n['text']}',
    ];
    same(confirmed.length >= 25, true);
    same(arrived.toSet().length, arrived.length, 'duplicates');
    same(confirmed.difference(arrived.toSet()), <String>{}, 'lost');
    print(
      '      (${confirmed.length} notes confirmed, ${arrived.length} '
      'arrived, ${office.repeatsIgnored} repeats ignored)',
    );
    await office.stop();
  });
}

Future<int> _save30(String path, String who) async {
  final FileStore store;
  try {
    store = await FileStore.open(path);
  } on AlreadyOpen {
    return 0;
  }
  for (var i = 0; i < 30; i++) {
    await store.append({'n': '$who-$i'});
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
  await store.close();
  return 30;
}

Future<void> _openAndForget(String path) async {
  await FileStore.open(path);
}

Future<void> _openAndStay((String, SendPort) args) async {
  final store = await FileStore.open(args.$1);
  args.$2.send('open');
  await Future<void>.delayed(const Duration(hours: 1));
  await store.close();
}

/// The system closes the files of a dead isolate, but not in the same moment.
Future<void> _waitUntilFree(String path) async {
  for (var i = 0; ; i++) {
    try {
      return await (await FileStore.open(path)).close();
    } on AlreadyOpen {
      if (i == 100) rethrow;
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }
}

final _child = Platform.script.resolve('crash_child.dart').toFilePath();
