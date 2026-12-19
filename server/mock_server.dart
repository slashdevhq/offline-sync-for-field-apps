// A pretend office server with switchable trouble, for trying out the app.
// It keeps everything in memory, has no passwords and only answers this
// computer. Never use it for real work.
//
//   dart server/mock_server.dart [port]

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../sync_core/lib/src/crc32.dart';

Future<void> main(List<String> args) async {
  final server = MockServer();
  final port = await server.start(int.parse(args.firstOrNull ?? '8090'));
  print('Pretend office server: http://localhost:$port (Ctrl+C stops it)');
}

/// The trouble you can switch on. Numbers count down: 2 means the next two.
class Trouble {
  Duration slow = Duration.zero; // saves first, answers late
  int dropReply = 0; // saves, then hangs up without answering
  int errors = 0; // answers "something went wrong"
  int wifiPage = 0; // a hotel Wi-Fi page answers instead
  int busySeconds = 0; // once: "too many requests, come back in ... seconds"
}

class MockJob {
  MockJob(this.title, this.place, this.crew);
  final String title;
  final String place;
  final Set<String> crew;
  bool closed = false;
  String status = 'assigned';
  int version = 1;
  String by = 'office';
  final List<Map<String, Object?>> notes = [];
  final List<Uint8List> photos = [];
}

class MockServer {
  static const statuses = {
    'assigned', 'on the way', 'on site', 'done', 'cancelled', //
  };
  static const longestNote = 2000;
  static const biggestPhoto = 20 * 1024 * 1024;
  static const biggestRequest = 1024 * 1024;

  final trouble = Trouble();

  /// Changes that arrived again after they were already saved.
  int repeatsIgnored = 0;

  /// Bytes of photos received, to see that an upload really resumed.
  int photoBytes = 0;

  final Map<String, MockJob> jobs = {
    'DEMO-1': MockJob('Replace water heater', '12 Sample Street', {
      'dana',
      'sam',
    }),
    'DEMO-2': MockJob('Inspect roof unit', '48 Example Road', {'dana', 'sam'}),
    'DEMO-3': MockJob('Fix loading dock light', '7 Placeholder Lane', {'sam'}),
    'DEMO-4': MockJob('Service boiler', '3 Madeup Court', {'dana'}),
  };

  final Map<String, String> _logins = {}; // token -> person
  final Map<String, _Kept> _kept = {}; // change ID -> what we answered
  final Map<String, _Upload> _uploads = {};
  int _lastToken = 0;
  HttpServer? _http;

  Future<int> start([int port = 0]) async {
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
    _http = http;
    http.listen((request) async {
      try {
        await _serve(request);
      } catch (_) {
        // The phone hung up. Nothing to do, it will try again.
      }
    });
    return http.port;
  }

  Future<void> stop() async => _http?.close(force: true);

  String logIn(String person) {
    final token = 'demo-token-${++_lastToken}';
    _logins[token] = person;
    return token;
  }

  void expireLogins() => _logins.clear();

  /// Another person changes the same job.
  void someoneChanges(String job, String status, {String by = 'sam'}) {
    jobs[job]!
      ..status = status
      ..version += 1
      ..by = by;
  }

  Future<void> _serve(HttpRequest request) async {
    var size = 0;
    final body = BytesBuilder();
    await for (final piece in request) {
      size += piece.length;
      if (size <= biggestRequest) body.add(piece);
    }
    // The phone also puts the ID in a header, so even a change we can't read
    // gets an answer it will believe.
    final id = request.headers.value('x-change-id');
    if (size > biggestRequest) {
      return _reply(request, 413, {
        'result': 'refused',
        'id': id,
        'why': 'Too big for the office to accept',
      });
    }
    // From here to the answer nothing waits, so two copies of one change
    // can't be handled at the same moment. A real server needs a database
    // transaction and a unique index on the change ID.
    final work =
        request.uri.pathSegments.firstOrNull != 'trouble' &&
        request.uri.path != '/login';
    if (work && trouble.wifiPage > 0) {
      trouble.wifiPage--;
      request.response.headers.contentType = ContentType.html;
      request.response.write('<h1>Welcome to Demo Hotel Wi-Fi</h1>');
      await request.response.close();
      return;
    }
    if (work && trouble.busySeconds > 0) {
      request.response.headers.set('retry-after', '${trouble.busySeconds}');
      trouble.busySeconds = 0;
      return _reply(request, 429, {'result': 'error'});
    }
    if (work && trouble.errors > 0) {
      trouble.errors--;
      return _reply(request, 503, {'result': 'error'});
    }
    Map<String, Object?> answer;
    try {
      answer = _answer(request, body.takeBytes());
    } on Object {
      answer = {'result': 'refused', 'why': 'Not a valid request', 'id': id};
    }
    if (work && trouble.slow > Duration.zero) {
      await Future<void>.delayed(trouble.slow);
    }
    if (work && trouble.dropReply > 0) {
      trouble.dropReply--;
      final socket = await request.response.detachSocket(writeHeaders: false);
      socket.destroy();
      return;
    }
    final code = switch (answer['result']) {
      'login' => 401,
      'conflict' => 409,
      'refused' => 422,
      'later' => 503,
      _ => 200,
    };
    await _reply(request, code, answer);
  }

  Future<void> _reply(
    HttpRequest request,
    int code,
    Map<String, Object?> body,
  ) async {
    request.response
      ..statusCode = code
      ..headers.contentType = ContentType.json
      ..write(jsonEncode(body));
    await request.response.close();
  }

  Map<String, Object?> _answer(HttpRequest request, Uint8List body) {
    Map<String, Object?> json() =>
        (jsonDecode(utf8.decode(body)) as Map).cast<String, Object?>();
    final path = request.uri.pathSegments;

    switch ((request.method, path)) {
      case ('POST', ['login']):
        return {'result': 'ok', 'token': logIn(json()['person'] as String)};
      case ('POST', ['trouble']):
        return _setTrouble(json());
    }

    final auth = request.headers.value('authorization') ?? '';
    final person = _logins[auth.replaceFirst('Bearer ', '')];
    if (person == null) return {'result': 'login'};

    return switch ((request.method, path)) {
      ('GET', ['jobs']) => _jobsFor(person),
      ('POST', ['changes']) => _change(person, json()),
      ('POST', ['photos']) => _startPhoto(person, json()),
      ('POST', ['photos', final id]) => _photoPart(
        person,
        id,
        int.parse(request.uri.queryParameters['from']!),
        body,
      ),
      _ => {'result': 'error'},
    };
  }

  Map<String, Object?> _jobsFor(String person) => {
    'result': 'jobs',
    'jobs': [
      for (final MapEntry(key: id, value: job) in jobs.entries)
        if (job.crew.contains(person))
          {
            'id': id,
            'title': job.title,
            'place': job.place,
            'status': job.status,
            'version': job.version,
            'by': job.by,
          },
    ],
  };

  /// Null means go ahead. Otherwise it's the answer to give.
  Map<String, Object?>? _check(String person, Map<String, Object?> c) {
    Map<String, Object?> refuse(String why) => {
      'result': 'refused',
      'id': c['id'],
      'why': why,
    };
    final before = _kept[c['id']];
    if (before != null) {
      // Seen before. Give the same answer, unless it isn't the same change.
      if (before.person != person || before.contents != _contents(c)) {
        return refuse('This ID was already used for something else');
      }
      repeatsIgnored++;
      return before.answer;
    }
    final job = jobs[c['job']];
    // The change says who did the work, the login says who is sending it.
    if (c['person'] != person) return refuse('Saved by a different person');
    if (job == null || !job.crew.contains(person)) {
      return refuse('You are not on this job');
    }
    if (job.closed) return refuse('The office has closed this job');
    return null;
  }

  // "base" is left out: the phone may correct it between two tries.
  static String _contents(Map<String, Object?> c) => jsonEncode([
    c['job'],
    c['kind'],
    c['text'],
    c['status'],
    c['length'],
    c['crc'],
  ]);

  Map<String, Object?> _keep(
    String person,
    Map<String, Object?> c,
    Map<String, Object?> answer,
  ) {
    _kept[c['id'] as String] = _Kept(person, _contents(c), answer);
    return answer;
  }

  Map<String, Object?> _change(String person, Map<String, Object?> c) {
    final early = _check(person, c);
    if (early != null) return early;
    final id = c['id'] as String;
    final job = jobs[c['job']]!;
    Map<String, Object?> refuse(String why) => {
      'result': 'refused',
      'id': id,
      'why': why,
    };

    if (c['kind'] == 'note') {
      final text = c['text'] as String;
      if (text.length > longestNote) {
        return refuse('The note is longer than $longestNote characters');
      }
      job.notes.add({
        'text': text,
        'by': person,
        'number': c['number'], // the order on that phone
        'phoneSaid': c['phoneTime'],
        'received': DateTime.now().toIso8601String(), // the time we trust
      });
      return _keep(person, c, {'result': 'saved', 'id': id});
    }
    if (c['kind'] != 'status') return refuse('Unknown kind of change');
    final status = c['status'] as String;
    if (!statuses.contains(status)) return refuse('Unknown status: $status');
    if (job.status != status) {
      if (c['base'] != job.version) {
        // Not kept: the person may come back with the same change.
        return {
          'result': 'conflict',
          'id': id,
          'status': job.status,
          'version': job.version,
          'by': job.by,
        };
      }
      job
        ..status = status
        ..version += 1
        ..by = person;
    }
    // Also if the job already had this status: both want the same.
    return _keep(person, c, {
      'result': 'saved',
      'id': id,
      'version': job.version,
    });
  }

  Map<String, Object?> _startPhoto(String person, Map<String, Object?> c) {
    final early = _check(person, c);
    if (early != null) return early;
    final id = c['id'] as String;
    final length = c['length'] as int;
    if (length <= 0 || length > biggestPhoto) {
      return {'result': 'refused', 'id': id, 'why': 'The photo is too big'};
    }
    final upload = _uploads[id] ??= _Upload(person, c);
    if (upload.person != person || _contents(upload.change) != _contents(c)) {
      return {
        'result': 'refused',
        'id': id,
        'why': 'This ID was already used for something else',
      };
    }
    return {'result': 'partway', 'id': id, 'received': upload.bytes.length};
  }

  Map<String, Object?> _photoPart(
    String person,
    String id,
    int from,
    Uint8List part,
  ) {
    final kept = _kept[id];
    if (kept != null && kept.person == person) {
      repeatsIgnored++;
      return kept.answer;
    }
    final upload = _uploads[id];
    if (upload == null || upload.person != person) {
      return {'result': 'later', 'id': id, 'why': 'Start the photo again'};
    }
    final length = upload.change['length'] as int;
    // Only accept the next missing part. Anything else: say what we have.
    if (from == upload.bytes.length && from + part.length <= length) {
      upload.bytes.add(part);
      photoBytes += part.length;
    }
    if (upload.bytes.length < length) {
      return {'result': 'partway', 'id': id, 'received': upload.bytes.length};
    }
    _uploads.remove(id);
    final photo = upload.bytes.takeBytes();
    if (crc32(photo) != upload.change['crc']) {
      return {'result': 'later', 'id': id, 'why': 'Photo arrived damaged'};
    }
    // The job may have been closed or given away during a long upload.
    final late = _check(person, upload.change);
    if (late != null) return late;
    jobs[upload.change['job']]!.photos.add(photo);
    return _keep(person, upload.change, {'result': 'saved', 'id': id});
  }

  /// For use with curl. See the README.
  Map<String, Object?> _setTrouble(Map<String, Object?> t) {
    if (t['slowMs'] case final int ms)
      trouble.slow = Duration(milliseconds: ms);
    if (t['dropReply'] case final int n) trouble.dropReply = n;
    if (t['errors'] case final int n) trouble.errors = n;
    if (t['wifiPage'] case final int n) trouble.wifiPage = n;
    if (t['busySeconds'] case final int n) trouble.busySeconds = n;
    if (t['expireLogins'] == true) expireLogins();
    if (t['someoneChanges'] case {'job': String job, 'status': String status}) {
      someoneChanges(job, status);
    }
    return {'result': 'ok'};
  }
}

class _Kept {
  _Kept(this.person, this.contents, this.answer);
  final String person;
  final String contents;
  final Map<String, Object?> answer;
}

class _Upload {
  _Upload(this.person, this.change);
  final String person;
  final Map<String, Object?> change;
  final BytesBuilder bytes = BytesBuilder();
}
