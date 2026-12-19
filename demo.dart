// A day with bad signal, in a few seconds. Everything in it is made up.
//
//   dart demo.dart
//
// It starts the pretend office on this computer, keeps the "phone" in a
// temporary folder and removes that folder at the end.

import 'dart:io';

import 'server/mock_server.dart';
import 'sync_core/lib/sync_core.dart';

late SyncEngine app;
late FileStore store;
late HttpOffice http;

Future<void> main() async {
  final office = MockServer();
  final port = await office.start();
  final phone = await Directory.systemTemp.createTemp('field-app-demo-');

  Future<void> openApp({required bool signal}) async {
    store = await FileStore.open(phone.path);
    http = HttpOffice(Uri.parse('http://127.0.0.1:${signal ? port : 1}'));
    app = SyncEngine(store, http, person: 'dana');
  }

  Future<void> closeApp() async {
    http.close();
    await store.close();
  }

  Future<void> logInAndSync() async {
    app.signIn(Session('dana', office.logIn('dana')));
    await app.sync(now: true);
  }

  await openApp(signal: true);
  await logInAndSync();
  say('Morning, with signal. ${app.jobs.length} jobs on the phone');
  await closeApp();

  say('In the basement, no signal');
  await openApp(signal: false);
  await app.setStatus('DEMO-1', 'on site', seen: app.statusOf('DEMO-1')!);
  await app.addNote('DEMO-1', 'Old valve is rusted, replaced it');
  await app.addPhoto('DEMO-1', List.generate(200000, (i) => i % 251));
  await app.setStatus('DEMO-1', 'done', seen: app.statusOf('DEMO-1')!);
  await app.addNote('DEMO-4', 'Boiler needs a new pump');
  show();

  say('The phone dies and restarts. Still no signal');
  await closeApp();
  await openApp(signal: false);
  show();
  await closeApp();

  say('Meanwhile the office cancels DEMO-1 and closes DEMO-4');
  office.someoneChanges('DEMO-1', 'cancelled', by: 'office');
  office.jobs['DEMO-4']!.closed = true;

  say('Signal is back, but the login has expired');
  office.expireLogins();
  await openApp(signal: true);
  app.signIn(Session('dana', 'old-login'));
  await app.sync();
  print(
    '   login needed: ${app.needsLogin}, '
    'still saved on this phone: ${app.waiting.length}',
  );

  say('Dana logs in. Two replies get lost on the way back');
  office.trouble.dropReply = 2;
  await logInAndSync();
  await app.sync(now: true);
  show();

  say('Dana decides: the job is done after all. The closed job she lets go');
  for (final stuck in app.needsYou) {
    if (stuck.kind == ChangeKind.status) {
      await app.tryAgain(stuck.id);
    } else {
      await app.letGo(stuck.id);
    }
  }
  await app.sync();
  show();

  final job = office.jobs['DEMO-1']!;
  say('What the office has for DEMO-1');
  print(
    '   status: ${job.status}, notes: ${job.notes.length}, '
    'photos: ${job.photos.length}, repeats ignored: ${office.repeatsIgnored}',
  );

  await closeApp();
  await office.stop();
  await phone.delete(recursive: true);
}

void say(String text) => print('\n$text');

void show() {
  for (final c in app.changes) {
    final what = switch (c.kind) {
      ChangeKind.note => 'note',
      ChangeKind.photo => 'photo',
      ChangeKind.status => 'status "${c.status}"',
    };
    final why = c.state == ChangeState.needsYou ? ': ${c.problem}' : '';
    print('   ${c.job}  ${what.padRight(18)} ${c.state.label}$why');
  }
}
