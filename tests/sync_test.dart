import 'dart:convert';
import 'dart:io';

import '../server/mock_server.dart';
import '../sync_core/lib/sync_core.dart';
import 'check.dart';
import 'phone.dart';

/// One test with its own phone and its own office.
void phoneTest(String name, Future<void> Function(Phone) body) =>
    test(name, () async {
      final phone = await Phone.withJobs();
      try {
        await body(phone);
      } finally {
        await phone.throwAway();
      }
    });

List<int> photo(int size) =>
    List.generate(size, (i) => (i * 31 + i ~/ 7) % 256);

Iterable<Object?> notes(MockServer office, [String job = 'DEMO-1']) =>
    office.jobs[job]!.notes.map((n) => n['text']);

void main() {
  phoneTest('no signal: work is kept and sent in order later', (p) async {
    await p.loseSignal();
    await p.engine.addNote('DEMO-1', 'one');
    await p.tap('DEMO-1', 'on site');
    await p.engine.addNote('DEMO-1', 'two');
    await p.tap('DEMO-1', 'done');
    await p.engine.sync();
    same(p.engine.waiting.length, 4);
    same(p.engine.statusOf('DEMO-1')!.status, 'done');
    same(p.office.jobs['DEMO-1']!.status, 'assigned');
    await p.signalBack();
    await p.untilQuiet();
    same(p.engine.waiting.length, 0);
    same(notes(p.office), ['one', 'two']);
    same(p.office.jobs['DEMO-1']!.status, 'done');
    same(p.office.jobs['DEMO-1']!.version, 3);
  });

  phoneTest('reply lost after the server saved: no duplicate', (p) async {
    p.office.trouble.dropReply = 3;
    await p.engine.addNote('DEMO-1', 'only once');
    await p.engine.sync();
    same(notes(p.office), ['only once'], 'the server has it');
    same(p.engine.waiting.length, 1, 'but the phone cannot know');
    await p.untilQuiet();
    same(p.engine.waiting.length, 0);
    same(notes(p.office), ['only once']);
    same(p.office.repeatsIgnored > 0, true);
  });

  phoneTest('status reply lost, then the office changes it: theirs stays', (
    p,
  ) async {
    p.office.trouble.dropReply = 1;
    await p.tap('DEMO-1', 'on site');
    await p.engine.sync();
    p.office.someoneChanges('DEMO-1', 'cancelled');
    await p.untilQuiet();
    same(p.office.jobs['DEMO-1']!.status, 'cancelled');
    same(p.engine.statusOf('DEMO-1')!.status, 'cancelled');
    same(p.engine.needsYou.length, 0);
  });

  phoneTest('slow server: gives up waiting, retries, no duplicate', (p) async {
    p.patience = const Duration(milliseconds: 150);
    await p.restart();
    p.office.trouble.slow = const Duration(milliseconds: 400);
    await p.engine.addNote('DEMO-1', 'slow');
    await p.engine.sync();
    same(p.engine.waiting.length, 1);
    p.office.trouble.slow = Duration.zero;
    await p.untilQuiet();
    same(notes(p.office), ['slow']);
  });

  phoneTest('server errors: waits grow, then it gets through', (p) async {
    p.office.trouble.errors = 1000;
    final note = await p.engine.addNote('DEMO-1', 'patience');
    final waits = <int>[];
    for (var i = 0; i < 12; i++) {
      await p.engine.sync();
      final wait = p.engine.nextTryIn!;
      waits.add(wait.inMilliseconds);
      final full = (2000 * (1 << i)).clamp(0, 300000);
      same(
        wait.inMilliseconds >= full ~/ 2 && wait.inMilliseconds <= full,
        true,
        '$waits',
      );
      p.timer += wait + const Duration(milliseconds: 1);
    }
    same(p.engine.triesSoFar(note.id), 12);
    p.office.trouble.errors = 0;
    await p.untilQuiet();
    same(notes(p.office), ['patience']);
  });

  phoneTest('before the wait is over, sync does not ask again', (p) async {
    p.office.trouble.errors = 1;
    await p.engine.addNote('DEMO-1', 'wait');
    await p.engine.sync();
    await p.engine.sync();
    same(notes(p.office), []);
    await p.engine.sync(now: true);
    same(notes(p.office), ['wait']);
  });

  phoneTest('one change that keeps failing does not block the rest', (p) async {
    p.office.trouble.errors = 1;
    await p.engine.addNote('DEMO-1', 'unlucky');
    await p.engine.addNote('DEMO-1', 'fine');
    await p.engine.sync();
    same(notes(p.office), ['fine']);
    await p.untilQuiet();
    same(p.office.jobs['DEMO-1']!.notes.map((n) => n['number']), [
      2,
      1,
    ], 'the number still shows the real order');
  });

  phoneTest('one dropped connection does not block the rest', (p) async {
    p.office.trouble.dropReply = 1;
    await p.engine.addNote('DEMO-1', 'unlucky');
    await p.engine.addNote('DEMO-1', 'fine');
    await p.engine.sync();
    same(p.engine.waiting.single.text, 'unlucky');
    same(notes(p.office), ['unlucky', 'fine']);
  });

  phoneTest('a note added while a sync is ending still goes out', (p) async {
    p.office.trouble.slow = const Duration(milliseconds: 100);
    final running = p.engine.sync(); // nothing to send, asks for the jobs
    await p.engine.addNote('DEMO-1', 'just in time');
    await p.engine.sync();
    same(p.engine.waiting.length, 0);
    await running;
  });

  phoneTest('two people edit one job: a person decides, "use mine"', (p) async {
    await p.loseSignal();
    await p.tap('DEMO-1', 'on site');
    await p.tap('DEMO-1', 'done');
    await p.engine.addNote('DEMO-1', 'both notes stay');
    p.office.someoneChanges('DEMO-1', 'cancelled');
    await p.signalBack();
    await p.untilQuiet();
    same(p.office.jobs['DEMO-1']!.status, 'cancelled', 'nothing overwritten');
    same(notes(p.office), ['both notes stay'], 'notes do not wait');
    same(p.engine.needsYou.length, 1);
    same(p.engine.needsYou.single.office!.by, 'sam');
    same(p.engine.waiting.length, 1, '"done" waits behind "on site"');
    await p.restart(); // the question survives a restart
    await p.engine.tryAgain(p.engine.needsYou.single.id);
    await p.untilQuiet();
    same(p.office.jobs['DEMO-1']!.status, 'done');
    same(p.engine.needsYou.length, 0);
  });

  phoneTest('two people edit one job: "use theirs"', (p) async {
    p.office.someoneChanges('DEMO-1', 'cancelled');
    final mine = await p.tap('DEMO-1', 'done');
    await p.untilQuiet();
    await p.engine.letGo(mine.id);
    await p.untilQuiet();
    same(p.office.jobs['DEMO-1']!.status, 'cancelled');
    same(p.engine.statusOf('DEMO-1')!.status, 'cancelled');
    same(p.engine.changes.single.state, ChangeState.letGo, 'still listed');
  });

  phoneTest('"use theirs" does not let a later change overwrite them', (
    p,
  ) async {
    p.office.someoneChanges('DEMO-1', 'cancelled');
    await p.tap('DEMO-1', 'on site');
    await p.tap('DEMO-1', 'done');
    await p.untilQuiet();
    await p.engine.letGo(p.engine.needsYou.single.id);
    await p.untilQuiet();
    same(p.office.jobs['DEMO-1']!.status, 'cancelled');
    same(p.engine.needsYou.single.status, 'done', 'asks about this one too');
  });

  phoneTest('a choice made while a question is open does not overwrite them', (
    p,
  ) async {
    p.office.someoneChanges('DEMO-1', 'cancelled');
    final first = await p.tap('DEMO-1', 'on site');
    await p.untilQuiet(); // the phone now knows the office's new version
    await p.tap('DEMO-1', 'done');
    await p.engine.letGo(first.id);
    await p.untilQuiet();
    same(p.office.jobs['DEMO-1']!.status, 'cancelled');
    same(p.engine.needsYou.single.status, 'done');
  });

  phoneTest('"use mine", but they changed it again: asks again', (p) async {
    p.office.someoneChanges('DEMO-1', 'cancelled');
    await p.tap('DEMO-1', 'done');
    await p.untilQuiet();
    p.office.someoneChanges('DEMO-1', 'on the way');
    await p.engine.tryAgain(p.engine.needsYou.single.id);
    await p.untilQuiet();
    same(p.office.jobs['DEMO-1']!.status, 'on the way');
    same(p.engine.needsYou.single.office!.status, 'on the way');
  });

  phoneTest('both people chose the same status: nothing to decide', (p) async {
    p.office.someoneChanges('DEMO-1', 'done');
    await p.tap('DEMO-1', 'done');
    await p.untilQuiet();
    same(p.engine.needsYou.length, 0);
    same(p.office.jobs['DEMO-1']!.version, 2);
  });

  phoneTest('phone clock wrong: order and retries still right', (p) async {
    p.office.trouble.errors = 1;
    p.clock = DateTime(2031);
    await p.engine.addNote('DEMO-1', 'first');
    await p.engine.sync();
    p.clock = DateTime(1999); // set back 32 years while it waits to retry
    same(p.engine.nextTryIn! <= const Duration(seconds: 2), true);
    await p.engine.addNote('DEMO-1', 'second');
    await p.tap('DEMO-1', 'done');
    await p.restart();
    same(p.engine.changes.map((c) => c.text ?? c.status), [
      'first',
      'second',
      'done',
    ]);
    await p.untilQuiet();
    same(p.office.jobs['DEMO-1']!.status, 'done');
    for (final note in p.office.jobs['DEMO-1']!.notes) {
      final received = DateTime.parse(note['received']! as String);
      same(DateTime.now().difference(received).inMinutes, 0);
    }
  });

  phoneTest('login expired while offline: work waits for the login', (p) async {
    await p.engine.addNote('DEMO-1', 'before');
    p.office.expireLogins();
    await p.engine.sync();
    same(p.engine.needsLogin, true);
    same(p.engine.nextTryIn, null, 'no pointless retries');
    await p.engine.addNote('DEMO-1', 'while logged out');
    await p.restart(login: false);
    same(p.engine.waiting.length, 2);
    p.logIn('dana');
    await p.untilQuiet();
    same(notes(p.office), ['before', 'while logged out']);
  });

  phoneTest('someone else logs in: work is not sent under their name', (
    p,
  ) async {
    p.office.expireLogins();
    await p.engine.addNote('DEMO-1', 'by dana');
    await p.engine.sync();
    p.logIn('sam');
    await p.untilQuiet();
    same(notes(p.office), []);
    same(p.engine.changes.length, 0);
    same(p.engine.othersWithUnsentWork, {'dana'});
    p.logIn('dana');
    await p.untilQuiet();
    same(p.office.jobs['DEMO-1']!.notes.single['by'], 'dana');
  });

  phoneTest('photo half uploaded, app closed: resumes from there', (p) async {
    p.partSize = 1000;
    await p.restart();
    final bytes = photo(10500);
    await p.engine.addPhoto('DEMO-1', bytes);
    // Reply 1 is "start", 2 to 4 are parts. Hang up on the fifth.
    var replies = 0;
    final relay = await _relay(p.port, (_) => ++replies > 5);
    final real = p.port;
    p.port = relay.port;
    await p.restart();
    await p.engine.sync();
    same(p.office.jobs['DEMO-1']!.photos.length, 0);
    final before = p.office.photoBytes;
    same(before > 0 && before < bytes.length, true, 'half way: $before');
    await relay.close();
    p.port = real;
    await p.restart();
    await p.untilQuiet();
    same(p.office.jobs['DEMO-1']!.photos.single, bytes);
    same(p.office.photoBytes, bytes.length, 'no part was sent twice');
  });

  phoneTest('photo: last reply lost, still one photo', (p) async {
    final bytes = photo(500);
    await p.engine.addPhoto('DEMO-1', bytes);
    var replies = 0;
    final relay = await _relay(p.port, (_) => ++replies == 2);
    final real = p.port;
    p.port = relay.port;
    await p.restart();
    await p.engine.sync();
    same(p.office.jobs['DEMO-1']!.photos.length, 1);
    same(p.engine.waiting.length, 1);
    await relay.close();
    p.port = real;
    await p.restart();
    await p.untilQuiet();
    same(p.office.jobs['DEMO-1']!.photos.length, 1);
    same(p.engine.changes.single.state, ChangeState.sent);
  });

  phoneTest('photo damaged on the phone: says so, sends nothing', (p) async {
    final change = await p.engine.addPhoto('DEMO-1', photo(500));
    final other = await p.engine.addPhoto('DEMO-1', photo(500));
    final file = File('${p.folder.path}/photo-${change.id}');
    await file.writeAsBytes(photo(500)..[250] ^= 1); // same size, one bit off
    await File('${p.folder.path}/photo-${other.id}').delete();
    await p.untilQuiet();
    same(p.office.photoBytes, 0);
    same(p.engine.needsYou.length, 2);
    for (final c in p.engine.needsYou) {
      same(c.problem, 'The photo on this phone is missing or damaged');
    }
  });

  phoneTest('refused for good: kept, shown, can be fixed and sent', (p) async {
    final long = 'x' * 2001;
    await p.engine.addNote('DEMO-1', long);
    await p.engine.addNote('DEMO-1', 'next one');
    p.office.jobs['DEMO-4']!.closed = true;
    await p.engine.addNote('DEMO-4', 'job is closed');
    await p.untilQuiet();
    same(notes(p.office), ['next one']);
    same(p.engine.needsYou.length, 2);
    same(p.engine.nextTryIn, null, 'no endless retries');
    await p.restart();
    final stuck = p.engine.needsYou.first;
    same(stuck.text, long, 'the words are still there');
    await p.engine.tryAgain(stuck.id, text: 'shorter');
    await p.untilQuiet();
    same(notes(p.office), ['next one', 'shorter']);
    await p.engine.letGo(p.engine.needsYou.single.id);
    same(p.engine.needsYou.length, 0);
  });

  phoneTest('hotel Wi-Fi page answers "200 OK": not counted as sent', (
    p,
  ) async {
    p.office.trouble.wifiPage = 2;
    await p.engine.addNote('DEMO-1', 'in the lobby');
    await p.engine.sync();
    same(p.engine.waiting.length, 1);
    await p.untilQuiet();
    same(notes(p.office), ['in the lobby']);
  });

  phoneTest('a huge note, or one a firewall blocks, does not hold up others', (
    p,
  ) async {
    await p.engine.addNote('DEMO-1', 'x' * (2 * 1024 * 1024));
    await p.engine.addNote('DEMO-1', 'blocked');
    await p.engine.addNote('DEMO-1', 'fine');
    final relay = await _relay(
      p.port,
      (_) => false,
      page: (body) => body.contains('"blocked"'),
    );
    final real = p.port;
    p.port = relay.port;
    await p.restart();
    await p.engine.sync();
    same(notes(p.office), ['fine']);
    same(p.engine.needsYou.single.problem, 'Too big for the office to accept');
    same(p.engine.waiting.single.text, 'blocked');
    same(p.engine.triesSoFar(p.engine.waiting.single.id), 1);
    await relay.close();
    p.port = real;
  });

  phoneTest('phone full: says not saved, and earlier work is fine', (p) async {
    await p.engine.addNote('DEMO-1', 'before');
    final normal = p.store.writeBytes;
    p.store.writeBytes = (file, bytes) {
      normal(file, bytes.sublist(0, bytes.length ~/ 2));
      throw const FileSystemException('No space left on device');
    };
    await throws<NotSaved>(() => p.engine.addNote('DEMO-1', 'no room'));
    same(p.engine.changes.length, 1, 'the screen must not show it');
    p.store.writeBytes = normal;
    await p.restart();
    same(p.store.unfinishedLine, false, 'the half line was taken out');
    p.store.writeBytes = (file, bytes) {
      normal(file, bytes.sublist(0, bytes.length ~/ 2));
      throw const FileSystemException('No space left on device');
    };
    await throws<NotSaved>(() => p.engine.addNote('DEMO-1', 'no room'));
    p.store.writeBytes = normal;
    await p.engine.addNote('DEMO-1', 'after');
    await p.restart();
    same(p.store.damagedRecords, 0);
    same(p.engine.changes.map((c) => c.text), ['before', 'after']);
  });

  phoneTest('many taps and syncs at once: each sent once, in order', (p) async {
    await Future.wait([
      for (var i = 1; i <= 50; i++) ...[
        p.engine.addNote('DEMO-1', 'n$i'),
        p.engine.sync(),
      ],
    ]);
    await p.untilQuiet();
    same(notes(p.office), [for (var i = 1; i <= 50; i++) 'n$i']);
    same(p.office.repeatsIgnored, 0);
  });

  phoneTest('server: a person cannot use a job or ID that is not theirs', (
    p,
  ) async {
    final note = await p.engine.addNote('DEMO-1', 'mine');
    await p.untilQuiet();
    final sam = Session('sam', p.office.logIn('sam'));
    final copy = Change.fromJson({...note.toJson(), 'person': 'sam'});
    same((await p.http.send(sam, copy)).runtimeType, Refused);
    same((await p.http.send(sam, note)).runtimeType, Refused);
    // Dana's unsent work, arriving under Sam's login.
    final danas = Change.fromJson({...note.toJson(), 'id': 'unsent'});
    same((await p.http.send(sam, danas)).runtimeType, Refused);
    final dana = Session('dana', p.office.logIn('dana'));
    final notHers = Change.fromJson({
      ...note.toJson(),
      'id': 'new',
      'job': 'DEMO-3',
    });
    same((await p.http.send(dana, notHers)).runtimeType, Refused);
    same(notes(p.office), ['mine']);
    same(notes(p.office, 'DEMO-3'), []);
  });

  phoneTest('odd text arrives unchanged', (p) async {
    const odd = 'Dörr 5\nline two "quoted" \u{1F527} \t\u0000 \u2028 end';
    await p.engine.addNote('DEMO-1', odd);
    await p.restart();
    await p.untilQuiet();
    same(notes(p.office).single == odd, true);
    await throws<ArgumentError>(() => p.engine.addNote('DEMO-1', '  \n '));
    await throws<ArgumentError>(() => p.engine.addNote('NOPE', 'hello'));
  });

  test('plain http is refused for anything but this computer', () async {
    await throws<ArgumentError>(
      () async => HttpOffice(Uri.parse('http://office.example.com')),
    );
    HttpOffice(Uri.parse('https://office.example.com')).close();
  });
}

/// Passes requests on to the office, and hangs up instead of passing back the
/// replies that [hangUp] picks. Bodies that match [page] get a web page back.
Future<HttpServer> _relay(
  int port,
  bool Function(HttpRequest) hangUp, {
  bool Function(String body)? page,
}) async {
  final relay = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final client = HttpClient();
  relay.listen((request) async {
    final body = await request.fold(<int>[], (all, part) => all..addAll(part));
    if (page != null && page(latin1.decode(body))) {
      request.response.statusCode = 403;
      request.response.write('<h1>Blocked</h1>');
      await request.response.close();
      return;
    }
    final out = await client.open(
      request.method,
      '127.0.0.1',
      port,
      '${request.uri}',
    );
    out.headers.set(
      'authorization',
      request.headers.value('authorization') ?? '',
    );
    final id = request.headers.value('x-change-id');
    if (id != null) out.headers.set('x-change-id', id);
    out.contentLength = body.length;
    out.add(body);
    final answer = await out.close();
    if (hangUp(request)) {
      await answer.drain<void>();
      (await request.response.detachSocket(writeHeaders: false)).destroy();
      return;
    }
    request.response.statusCode = answer.statusCode;
    await request.response.addStream(answer);
    await request.response.close();
  });
  return relay;
}
