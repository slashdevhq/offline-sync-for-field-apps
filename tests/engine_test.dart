// The queue's finer points: open screens, jobs taken away, waits and answers
// the pretend office would never give.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../sync_core/lib/sync_core.dart';
import 'check.dart';
import 'phone.dart';
import 'sync_test.dart' show notes, phoneTest, photo;

/// An office that answers whatever a test tells it to.
class ScriptedOffice implements Office {
  ScriptedOffice(this._real);
  final Office _real;
  FutureOr<Answer> Function(Session, Change)? onSend;
  Answer Function(int from)? onPhoto;
  (Answer, List<Job>?) Function()? onJobs;
  int calls = 0;

  @override
  Future<Answer> send(Session session, Change change) async {
    calls++;
    return onSend?.call(session, change) ?? await _real.send(session, change);
  }

  @override
  Future<Answer> startPhoto(Session session, Change change) async {
    calls++;
    return onPhoto?.call(0) ?? await _real.startPhoto(session, change);
  }

  @override
  Future<Answer> sendPhotoPart(
    Session session,
    Change change,
    int from,
    List<int> bytes,
  ) async {
    calls++;
    return onPhoto?.call(from) ??
        await _real.sendPhotoPart(session, change, from, bytes);
  }

  @override
  Future<(Answer, List<Job>?)> jobs(Session session) async =>
      onJobs?.call() ?? await _real.jobs(session);
}

/// A phone that talks to a [ScriptedOffice].
ScriptedOffice script(Phone p) {
  final office = ScriptedOffice(p.http);
  p.engine = SyncEngine(p.store, office, person: 'dana', timer: () => p.timer);
  p.logIn('dana');
  return office;
}

/// Answers every request the same way, and remembers what was asked.
Future<(HttpServer, List<String>)> answering(
  int code,
  String Function(HttpRequest) body, {
  Map<String, String> headers = const {},
}) async {
  final asked = <String>[];
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((request) async {
    await request.drain<void>();
    asked.add('${request.method} ${request.uri.path}');
    request.response.statusCode = code;
    headers.forEach(request.response.headers.set);
    request.response.write(body(request));
    await request.response.close();
  });
  return (server, asked);
}

HttpOffice at(HttpServer server) =>
    HttpOffice(Uri.parse('http://127.0.0.1:${server.port}'));

void main() {
  // ------------------------------------------------------------ open screens

  phoneTest('a job page that was open when the office changed the job', (
    p,
  ) async {
    final onScreen = p.engine.statusOf('DEMO-1')!;
    p.office.someoneChanges('DEMO-1', 'cancelled');
    await p.engine.sync(); // the phone knows, but the page is still the old one
    await p.engine.setStatus('DEMO-1', 'done', seen: onScreen);
    await p.untilQuiet();
    same(p.office.jobs['DEMO-1']!.status, 'cancelled', 'not overwritten');
    same(p.engine.needsYou.single.office!.status, 'cancelled');
  });

  phoneTest(
    'a page showing your own choice, sent in the meantime: no question',
    (p) async {
      await p.tap('DEMO-1', 'on site');
      final onScreen = p.engine.statusOf('DEMO-1')!;
      await p.untilQuiet();
      await p.restart();
      await p.engine.setStatus('DEMO-1', 'done', seen: onScreen);
      await p.untilQuiet();
      same(p.engine.needsYou.length, 0);
      same(p.office.jobs['DEMO-1']!.status, 'done');
    },
  );

  phoneTest('the same page, but the office changed it after that: asks', (
    p,
  ) async {
    await p.tap('DEMO-1', 'on site');
    final onScreen = p.engine.statusOf('DEMO-1')!;
    await p.untilQuiet();
    p.office.someoneChanges('DEMO-1', 'cancelled');
    await p.engine.sync();
    await p.engine.setStatus('DEMO-1', 'done', seen: onScreen);
    await p.untilQuiet();
    same(p.office.jobs['DEMO-1']!.status, 'cancelled');
    same(p.engine.needsYou.length, 1);
  });

  phoneTest('a job taken away while typing: saved, and refused in the open', (
    p,
  ) async {
    final onScreen = p.engine.statusOf('DEMO-1')!;
    p.office.jobs['DEMO-1']!.crew.remove('dana');
    await p.engine.sync();
    same(p.engine.jobs.map((j) => j.id), ['DEMO-2', 'DEMO-4']);
    await p.restart();
    await p.engine.addNote('DEMO-1', 'typed for five minutes');
    await p.engine.setStatus('DEMO-1', 'done', seen: onScreen);
    await p.engine.addPhoto('DEMO-1', photo(10));
    same(p.engine.statusOf('DEMO-1')!.status, 'done');
    same(p.engine.jobs.map((j) => j.id), ['DEMO-2', 'DEMO-4', 'DEMO-1']);
    await p.untilQuiet();
    same(p.engine.needsYou.map((c) => c.problem).toSet(), [
      'You are not on this job',
    ]);
    same(p.engine.needsYou.first.text, 'typed for five minutes');
    for (final c in p.engine.needsYou) {
      await p.engine.letGo(c.id);
    }
    same(p.engine.statusOf('DEMO-1')!.status, 'assigned', 'still no error');
    same(p.engine.jobs.map((j) => j.id), ['DEMO-2', 'DEMO-4']);
    same(p.engine.statusOf('NEVER-HAD'), null);
  });

  // ------------------------------------------------------------------- waits

  phoneTest('signal back after hours: "now" sends at once, plain sync waits', (
    p,
  ) async {
    final office = script(p);
    office.onSend = (_, __) => TryLater('no signal', stopAll: true);
    await p.engine.addNote('DEMO-1', 'x');
    for (var i = 0; i < 12; i++) {
      await p.engine.sync();
      p.timer += p.engine.nextTryIn!;
    }
    await p.engine.sync();
    same(p.engine.nextTryIn! > const Duration(minutes: 2), true);
    office.onSend = null;
    await p.engine.sync();
    same(p.engine.waiting.length, 1);
    await p.engine.sync(now: true);
    same(p.engine.waiting.length, 0);
  });

  phoneTest('"now" during a sync that is about to fail still counts', (
    p,
  ) async {
    final office = script(p);
    final answer = Completer<Answer>();
    office.onSend = (_, __) => answer.future;
    await p.engine.addNote('DEMO-1', 'x');
    final running = p.engine.sync();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    final tapped = p.engine.sync(now: true);
    office.onSend = null; // the signal is back
    answer.complete(TryLater('old connection', stopAll: true));
    await running;
    await tapped;
    same(p.engine.waiting.length, 0);
  });

  phoneTest('the loop retries by itself, and stops when told', (p) async {
    p.engine = SyncEngine(p.store, p.http, person: 'dana');
    p.logIn('dana');
    var rounds = 0;
    final full = <NotSaved>[];
    final loop = SyncLoop(
      p.engine,
      onNotSaved: full.add,
      onDone: () => rounds++,
    );
    p.office.trouble.errors = 1;
    await p.engine.addNote('DEMO-1', 'by itself');
    await loop.workAdded();
    same(p.engine.waiting.length, 1);
    await Future<void>.delayed(const Duration(milliseconds: 2500));
    same(p.engine.waiting.length, 0);
    same(rounds, 2);

    // The phone is full when the answer has to be written down.
    final normal = p.store.writeBytes;
    await p.engine.addNote('DEMO-1', 'full');
    p.store.writeBytes = (_, __) => throw const FileSystemException('full');
    await loop.wake();
    same(full.length, 1, 'the person hears about it');
    p.store.writeBytes = normal;
    await Future<void>.delayed(const Duration(milliseconds: 2500));
    same(p.engine.waiting.length, 0, 'and it recovers');

    p.office.trouble.errors = 1;
    await p.engine.addNote('DEMO-1', 'stopped');
    await loop.workAdded();
    loop.stop();
    await Future<void>.delayed(const Duration(milliseconds: 2500));
    same(p.engine.waiting.length, 1);
    same(notes(p.office), ['by itself', 'full']);
  });

  for (final full in [true, false]) {
    final which = full ? 'onNotSaved' : 'onDone';
    phoneTest('an error in $which does not stop the retries', (p) async {
      p.engine = SyncEngine(p.store, p.http, person: 'dana');
      p.logIn('dana');
      var drawn = 0;
      final errors = <Object>[];
      late SyncLoop loop;
      final normal = p.store.writeBytes;
      await p.engine.addNote('DEMO-1', 'x');
      if (full) {
        p.store.writeBytes = (_, __) => throw const FileSystemException('full');
      } else {
        p.office.trouble.errors = 1;
      }
      // An app has one place for errors nobody caught. This is the test's.
      runZonedGuarded(() {
        loop = SyncLoop(
          p.engine,
          onNotSaved: (_) => throw StateError('the warning is broken'),
          onDone: () {
            drawn++;
            if (!full) throw StateError('the page is broken');
          },
        );
        unawaited(loop.wake());
      }, (error, _) => errors.add(error));
      await Future<void>.delayed(const Duration(milliseconds: 500));
      same(p.engine.waiting.length, 1);
      same([drawn, errors.single is StateError], [1, true]);
      p.store.writeBytes = normal;
      await Future<void>.delayed(const Duration(milliseconds: 2000));
      same(p.engine.waiting.length, 0, 'the timer tried again');
      same(notes(p.office), ['x']);
      loop.stop();
    });
  }

  phoneTest('after stop, nothing is called any more', (p) async {
    final office = script(p);
    for (final full in [true, false]) {
      final called = <String>[];
      final loop = SyncLoop(
        p.engine,
        onNotSaved: (_) => called.add('onNotSaved'),
        onDone: () => called.add('onDone'),
      );
      final answer = Completer<Answer>();
      office.onSend = (_, __) => answer.future;
      await p.engine.addNote('DEMO-1', 'x');
      final running = loop.wake();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      loop.stop(); // while the office is still thinking
      final normal = p.store.writeBytes;
      if (full) {
        p.store.writeBytes = (_, __) => throw const FileSystemException('full');
      }
      answer.complete(Saved());
      await running;
      await loop.wake();
      same(called, []);
      p.store.writeBytes = normal;
      p.timer += const Duration(minutes: 5);
    }
  });

  phoneTest('signed out: nothing goes out and no new work comes in', (p) async {
    await p.engine.addNote('DEMO-1', 'from Dana');
    final long = 'x' * 2001;
    final stuck = await p.engine.addNote('DEMO-1', long);
    await p.engine.sync();
    await p.engine.addNote('DEMO-1', 'also from Dana');
    final page = p.engine.statusOf('DEMO-1')!; // left open on the screen
    p.engine.signOut();
    for (final work in [
      () => p.engine.addNote('DEMO-1', 'whose?'),
      () => p.engine.setStatus('DEMO-1', 'done', seen: page),
      () => p.engine.addPhoto('DEMO-1', photo(10)),
      () => p.engine.tryAgain(stuck.id, text: 'short'),
      () => p.engine.letGo(stuck.id),
    ]) {
      await throws<NobodySignedIn>(work);
    }
    await p.engine.sync(now: true);
    same(notes(p.office), ['from Dana']);
    same([p.engine.changes, p.engine.jobs, p.engine.nextTryIn], [[], [], null]);
    same(p.engine.othersWithUnsentWork, {'dana'});

    // Also after a restart with nobody signed in.
    await p.restart(person: null, login: false);
    await throws<NobodySignedIn>(() => p.engine.addNote('DEMO-1', 'whose?'));

    p.logIn('sam');
    await p.engine.addNote('DEMO-1', 'from Sam');
    await p.untilQuiet();
    same(notes(p.office), ['from Dana', 'from Sam']);
    same(p.engine.othersWithUnsentWork, {'dana'});

    p.engine.signOut();
    p.logIn('dana');
    await p.engine.tryAgain(stuck.id, text: 'short');
    await p.untilQuiet();
    same(
      [
        for (final n in p.office.jobs['DEMO-1']!.notes)
          '${n['by']}: ${n['text']}',
      ],
      [
        'dana: from Dana', 'sam: from Sam', 'dana: short', //
        'dana: also from Dana',
      ],
    );
  });

  phoneTest('signed out during a photo: the rest waits for that person', (
    p,
  ) async {
    final office = script(p);
    p.engine = SyncEngine(p.store, office, person: 'dana', partSize: 100);
    p.logIn('dana');
    await p.engine.addPhoto('DEMO-1', photo(1000));
    final sent = <int>[];
    office.onPhoto = (from) {
      sent.add(from);
      if (sent.length == 3) p.engine.signOut();
      return PartWay(sent.length * 100);
    };
    await p.engine.sync();
    same(sent.length, 3, 'no part after signing out');
    office.onPhoto = null;
    p.logIn('sam');
    await p.engine.sync(now: true);
    same(p.office.photoBytes, 0);
    same(p.engine.othersWithUnsentWork, {'dana'});
    p.logIn('dana');
    await p.engine.sync(now: true);
    same(p.office.jobs['DEMO-1']!.photos.single, photo(1000));

    // Signing out while the photo is being read: not even the first request.
    await p.engine.addPhoto('DEMO-1', photo(500));
    office.calls = 0;
    final running = p.engine.sync();
    p.engine.signOut();
    await running;
    same(office.calls, 0);
  });

  phoneTest('phone full after sending: waits longer each time, sent once', (
    p,
  ) async {
    await p.engine.addNote('DEMO-1', 'x');
    await p.engine.addNote('DEMO-1', 'y');
    final normal = p.store.writeBytes;
    p.store.writeBytes = (_, __) => throw const FileSystemException('full');
    final waits = <int>[];
    for (var i = 0; i < 5; i++) {
      await throws<NotSaved>(() => p.engine.sync());
      same(p.engine.waiting.length, 2, 'not shown as sent');
      waits.add(p.engine.nextTryIn!.inSeconds);
      p.timer += p.engine.nextTryIn!;
    }
    same(waits.first >= 1 && waits.last >= 16, true, '$waits');
    p.store.writeBytes = normal;
    await p.untilQuiet();
    same(notes(p.office), ['x', 'y']);
  });

  phoneTest('a busy office: everything waits as long as it asks', (p) async {
    p.office.trouble.busySeconds = 120;
    await p.engine.addNote('DEMO-1', 'one');
    await p.engine.addNote('DEMO-1', 'two');
    await p.engine.sync();
    same(p.engine.nextTryIn, const Duration(seconds: 120));
    await p.engine.sync(now: true);
    same(notes(p.office), [], 'a tap does not break the pause');
    p.timer += const Duration(seconds: 120);
    await p.engine.sync();
    same(notes(p.office), ['one', 'two']);
  });

  // ------------------------------------------------------------ odd answers

  phoneTest('answers that are not about this change are not believed', (
    p,
  ) async {
    final session = Session('dana', 't');
    final change = await p.engine.addNote('DEMO-1', 'x');
    Future<Answer> ask(
      int code,
      String body, [
      Map<String, String> headers = const {},
    ]) async {
      final (server, _) = await answering(code, (_) => body, headers: headers);
      final office = at(server);
      final answer = await office.send(session, change);
      office.close();
      await server.close(force: true);
      return answer;
    }

    final mine = '"id": "${change.id}"';
    same(await ask(200, '{"result": "saved", $mine}') is Saved, true);
    for (final (code, body) in [
      (200, '{"result": "saved", "id": "another-change"}'),
      (200, '{"result": "saved"}'),
      (200, '{"result": "refused", "id": "another", "why": "no"}'),
      (200, '[]'),
      (200, ''),
      (413, '<h1>Request Entity Too Large</h1>'),
      (403, '<h1>Blocked</h1>'),
      (503, '<h1>Down for maintenance</h1>'),
    ]) {
      final answer = await ask(code, body);
      same(answer is TryLater && !answer.stopAll, true, '$code $body');
    }
    same(
      await ask(413, '{"result": "refused", $mine, "why": "big"}') is Refused,
      true,
    );
    same(await ask(401, '<h1>Please log in</h1>') is LoginExpired, true);

    Future<Duration?> pause(Map<String, String> headers) async {
      final answer = await ask(429, 'slow down', headers);
      same(answer is TryLater && answer.stopAll, true);
      return (answer as TryLater).pause;
    }

    same(await pause({'retry-after': '30'}), const Duration(seconds: 30));
    same(await pause({}), null);
    same(await pause({'retry-after': 'soon'}), null);
    same(await pause({'retry-after': '-5'}), null);
    // As a date: measured on the server's clock, not the phone's.
    same(
      await pause({
        'date': 'Tue, 01 Jan 2030 10:00:00 GMT',
        'retry-after': 'Tue, 01 Jan 2030 10:01:30 GMT',
      }),
      const Duration(seconds: 90),
    );
  });

  phoneTest('a redirect is not followed, so the login stays with the office', (
    p,
  ) async {
    final change = await p.engine.addNote('DEMO-1', 'x');
    final (other, asked) = await answering(
      200,
      (_) => jsonEncode({'result': 'saved', 'id': change.id}),
    );
    for (final code in [302, 303, 307]) {
      final (server, _) = await answering(
        code,
        (_) => '',
        headers: {'location': 'http://127.0.0.1:${other.port}/elsewhere'},
      );
      final office = at(server);
      final session = Session('dana', 'secret');
      same(await office.send(session, change) is TryLater, true);
      same((await office.jobs(session)).$2, null);
      office.close();
      await server.close(force: true);
    }
    same(asked, []);
    await other.close(force: true);
  });

  phoneTest('every request says what it is, so a server can read it', (
    p,
  ) async {
    final note = await p.engine.addNote('DEMO-1', 'x');
    final asked = <String>[];
    final (server, _) = await answering(200, (r) {
      asked.add(
        '${r.method} ${r.uri} ${r.headers.contentType?.mimeType} '
                '${r.headers.value('x-change-id')}'
            .replaceAll(note.id, 'ID'),
      );
      return '';
    });
    final office = at(server);
    final session = Session('dana', 't');
    await office.jobs(session);
    await office.send(session, note);
    await office.startPhoto(session, note);
    await office.sendPhotoPart(session, note, 0, [1]);
    office.close();
    await server.close(force: true);
    same(asked, [
      'GET /jobs null null',
      'POST /changes application/json ID',
      'POST /photos application/json ID',
      'POST /photos/ID?from=0 application/octet-stream ID',
    ]);
  });
  phoneTest('an old login that fails does not log out the new one', (p) async {
    final office = script(p);
    final answer = Completer<Answer>();
    office.onSend = (_, __) => answer.future;
    await p.engine.addNote('DEMO-1', 'x');
    final running = p.engine.sync();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    p.logIn('dana');
    office.onSend = null;
    answer.complete(LoginExpired());
    await running;
    same(p.engine.needsLogin, false);
    same(p.engine.waiting.length, 0, 'sent with the new login');

    office.onJobs = () {
      p.logIn('dana');
      office.onJobs = null;
      return (LoginExpired(), null);
    };
    await p.engine.sync();
    same(p.engine.needsLogin, false);
  });

  // ------------------------------------------------------------------ photos

  phoneTest('photo upload that gets nowhere gives up for now', (p) async {
    final office = script(p);
    await p.engine.addPhoto('DEMO-1', photo(100));
    for (final stuckAt in [0, -5, 100, 900]) {
      office
        ..calls = 0
        ..onPhoto = (_) {
          if (office.calls > 20) throw StateError('going in circles');
          return PartWay(stuckAt);
        };
      await p.engine.sync(now: true);
      same(office.calls <= 2, true, '${office.calls} calls');
      same(p.engine.waiting.length, 1);
    }
    office.onPhoto = null;
    await p.engine.sync(now: true);
    same(p.office.jobs['DEMO-1']!.photos.length, 1);
  });

  phoneTest('photos go last, even when they were taken first', (p) async {
    final order = <String>[];
    script(p)
      ..onSend = (_, c) {
        order.add(c.kind.name);
        return Saved(c.kind == ChangeKind.status ? 2 : null);
      }
      ..onPhoto = (_) {
        order.add('photo');
        return Saved();
      };
    await p.engine.addPhoto('DEMO-1', photo(10));
    await p.engine.addNote('DEMO-1', 'x');
    await p.tap('DEMO-1', 'done');
    await p.engine.sync();
    same(order, ['note', 'status', 'photo']);
  });

  phoneTest('a photo that cannot be read does not block the next one', (
    p,
  ) async {
    final bad = await p.engine.addPhoto('DEMO-1', photo(100));
    await p.engine.addPhoto('DEMO-1', photo(200));
    final path = '${p.folder.path}/photo-${bad.id}';
    await _chmod('000', path);
    try {
      await p.untilQuiet();
      same(p.office.jobs['DEMO-1']!.photos.single.length, 200);
      same(p.engine.needsYou.single.id, bad.id);
    } finally {
      await _chmod('600', path);
    }
    await p.engine.tryAgain(bad.id);
    await p.untilQuiet();
    same(p.office.jobs['DEMO-1']!.photos.length, 2);
  });

  phoneTest('photo that cannot be saved: says so, and leaves nothing', (
    p,
  ) async {
    await _chmod('500', p.folder.path); // no new files in this folder
    try {
      await throws<NotSaved>(() => p.engine.addPhoto('DEMO-1', photo(100)));
      same(p.engine.changes.length, 0);
    } finally {
      await _chmod('700', p.folder.path);
    }
    // The photo fits, but the line that points to it doesn't.
    final normal = p.store.writeBytes;
    p.store.writeBytes = (_, __) => throw const FileSystemException('full');
    await throws<NotSaved>(() => p.engine.addPhoto('DEMO-1', photo(100)));
    p.store.writeBytes = normal;
    same(p.folder.listSync().where((f) => f.path.contains('photo-')).length, 0);
  });

  phoneTest('a photo ID cannot point outside the folder', (p) async {
    for (final id in ['../journal.txt', 'a/b', '', 'x.new']) {
      await throws<ArgumentError>(() => p.store.savePhoto(id, [1]));
      await throws<ArgumentError>(() => p.store.readPhoto(id));
    }
  });

  phoneTest('5,000 waiting notes go out in reasonable time', (p) async {
    script(p).onSend = (_, __) => Saved();
    for (var i = 0; i < 5000; i++) {
      await p.engine.addNote('DEMO-1', '$i');
    }
    final watch = Stopwatch()..start();
    await p.engine.sync();
    same(p.engine.waiting.length, 0);
    same(watch.elapsed < const Duration(seconds: 10), true, '${watch.elapsed}');
  });
}

Future<void> _chmod(String mode, String path) async {
  final result = await Process.run('chmod', [mode, path]);
  if (result.exitCode != 0) throw 'chmod: ${result.stderr}';
}
