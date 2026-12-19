// A pretend phone: the real queue, the real file storage and real HTTP to the
// pretend office. Only the retry timer is moved by hand.

import 'dart:convert';
import 'dart:io';

import '../server/mock_server.dart';
import '../sync_core/lib/sync_core.dart';

class Phone {
  Phone(this.office, this.port, this.folder);

  final MockServer office;
  int port;
  final Directory folder;
  Duration timer = Duration.zero;
  DateTime clock = DateTime(2026, 12, 19, 9);
  int partSize = 64 * 1024;
  Duration patience = const Duration(seconds: 5);

  late FileStore store;
  late HttpOffice http;
  late SyncEngine engine;

  static Future<Phone> withJobs({String person = 'dana'}) async {
    final office = MockServer();
    final port = await office.start();
    final folder = await Directory.systemTemp.createTemp('field-app-test-');
    final phone = Phone(office, port, folder);
    await phone.open(person);
    phone.logIn(person);
    await phone.engine.sync();
    return phone;
  }

  Future<void> open(String? person) async {
    store = await FileStore.open(folder.path);
    http = HttpOffice(Uri.parse('http://127.0.0.1:$port'), patience: patience);
    engine = SyncEngine(
      store,
      http,
      person: person,
      phoneClock: () => clock,
      timer: () => timer,
      partSize: partSize,
    );
  }

  void logIn(String person) =>
      engine.signIn(Session(person, office.logIn(person)));

  /// A screen that was drawn just now, and a tap on it.
  Future<Change> tap(String job, String status) =>
      engine.setStatus(job, status, seen: engine.statusOf(job)!);

  /// Closes the app and opens it again with only what's on disk.
  Future<void> restart({String? person = 'dana', bool login = true}) async {
    http.close();
    await store.close();
    await open(person);
    if (login) logIn(person!);
  }

  /// Nothing listens on port 1, so every connection is refused.
  Future<void> loseSignal() => _usePort(1);
  Future<void> signalBack() => _usePort(port);

  Future<void> _usePort(int to) async {
    final keep = port;
    port = to;
    await restart();
    port = keep;
  }

  /// Syncs again after each wait, until there's nothing to try.
  Future<void> untilQuiet({int rounds = 30}) async {
    await engine.sync();
    for (var i = 0; i < rounds; i++) {
      final wait = engine.nextTryIn;
      if (wait == null) return;
      timer += wait + const Duration(milliseconds: 1);
      await engine.sync();
    }
    throw 'still busy after $rounds rounds';
  }

  /// One request without the app in between, to test only the server.
  Future<Map<String, Object?>> raw(
    String path, [
    Object? body,
    String person = 'dana',
  ]) async {
    final client = HttpClient();
    final request = await client.openUrl(
      body == null ? 'GET' : 'POST',
      Uri.parse('http://127.0.0.1:$port/$path'),
    );
    request.headers.set('authorization', 'Bearer ${office.logIn(person)}');
    if (body != null) {
      request.add(body is List<int> ? body : utf8.encode(jsonEncode(body)));
    }
    final answer = await request.close();
    final json = jsonDecode(await utf8.decodeStream(answer)) as Map;
    client.close();
    return json.cast<String, Object?>();
  }

  Future<void> throwAway() async {
    http.close();
    await store.close();
    await office.stop();
    await folder.delete(recursive: true);
  }
}
