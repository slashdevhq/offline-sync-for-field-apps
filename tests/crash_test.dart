import 'dart:convert';
import 'dart:io';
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
        same(store.damagedRecords, torn ? 1 : 0, 'cut at $cut');
        await store.append({'n': 'new'}); // must not join the torn line
        await store.close();
        store = await FileStore.open(path);
        same(store.records.length, complete + 1, 'cut at $cut, reopened');
        same(store.damagedRecords, 0);
        await store.close();
        same(await File('$path/damaged.txt').exists(), torn);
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
      });
    },
  );

  test('two copies of the app cannot open one queue', () async {
    await withFolder((folder) async {
      final store = await FileStore.open(folder.path);
      await throws<StateError>(() => FileStore.open(folder.path));
      Future<String> openElsewhere() async =>
          '${(await Process.run(Platform.resolvedExecutable, [_child, 'open', folder.path])).stdout}';
      same(await openElsewhere(), 'locked');
      await store.close();
      same(await openElsewhere(), 'opened');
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

final _child = Platform.script.resolve('crash_child.dart').toFilePath();
