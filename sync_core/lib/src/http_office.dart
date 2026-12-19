import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'models.dart';
import 'office.dart';

/// Talks to the server over HTTP.
///
/// It only believes an answer that repeats the change's own ID. A hotel Wi-Fi
/// login page also answers "200 OK", and must never count as "sent".
class HttpOffice implements Office {
  HttpOffice(this._address, {this.patience = const Duration(seconds: 20)}) {
    final local =
        _address.host == 'localhost' ||
        (InternetAddress.tryParse(_address.host)?.isLoopback ?? false);
    if (!_address.isScheme('https') && !local) {
      throw ArgumentError('Use https. Plain http is only for this computer');
    }
  }

  final Uri _address;
  final Duration patience;
  final HttpClient _client = HttpClient();

  void close() => _client.close(force: true);

  @override
  Future<(Answer, List<Job>?)> jobs(Session session) async {
    try {
      final reply = await _ask('GET', '/jobs', session, null);
      if (reply['result'] == 'login') return (LoginExpired(), null);
      if (reply['result'] != 'jobs') return (_notTheOffice(), null);
      return (
        Saved(),
        [
          for (final j in reply['jobs'] as List)
            Job.fromJson((j as Map).cast<String, Object?>()),
        ],
      );
    } catch (error) {
      return (_failed(error), null);
    }
  }

  @override
  Future<Answer> send(Session session, Change change) => _answer(
    session,
    change,
    '/changes',
    utf8.encode(jsonEncode(change.toJson())),
  );

  @override
  Future<Answer> startPhoto(Session session, Change change) => _answer(
    session,
    change,
    '/photos',
    utf8.encode(jsonEncode(change.toJson())),
  );

  @override
  Future<Answer> sendPhotoPart(
    Session session,
    Change change,
    int from,
    List<int> bytes,
  ) => _answer(session, change, '/photos/${change.id}?from=$from', bytes);

  Future<Answer> _answer(
    Session session,
    Change change,
    String path,
    List<int> body,
  ) async {
    try {
      final reply = await _ask('POST', path, session, body);
      if (reply['result'] == 'login') return LoginExpired();
      if (reply['result'] == 'too big') {
        return Refused('Too big for the office to accept');
      }
      if (reply['id'] != change.id) return _notTheOffice();
      return switch (reply['result']) {
        // A status change without its new version isn't a full answer.
        'saved' =>
          change.kind == ChangeKind.status
              ? Saved(reply['version'] as int)
              : Saved(),
        'partway' => PartWay(reply['received'] as int),
        'conflict' => Conflict(OfficeStatus.fromJson(reply)),
        'refused' => Refused(reply['why'] as String),
        _ => _notTheOffice(),
      };
    } catch (error) {
      return _failed(error);
    }
  }

  Future<Map<String, Object?>> _ask(
    String method,
    String path,
    Session session,
    List<int>? body,
  ) async {
    HttpClientRequest? request;
    Future<(int, String)> go() async {
      final r = request = await _client.openUrl(method, _address.resolve(path));
      r.followRedirects = false;
      r.headers.set('authorization', 'Bearer ${session.token}');
      if (body != null) {
        r.contentLength = body.length;
        r.add(body);
      }
      final response = await r.close();
      final text = await utf8.decodeStream(response);
      return (response.statusCode, text);
    }

    final (int, String) got;
    try {
      got = await go().timeout(patience);
    } catch (error) {
      request?.abort();
      // With a connection, the trouble may be this one change, so the others
      // still get their turn.
      throw _NoAnswer(error, connected: request != null);
    }
    final (code, text) = got;
    if (code == 413) return {'result': 'too big'};
    return (jsonDecode(text) as Map).cast<String, Object?>();
  }

  static Answer _notTheOffice() =>
      TryLater('Something other than the office answered');

  static Answer _failed(Object error) => error is _NoAnswer
      ? TryLater(
          'No answer from the office (${error.why.runtimeType})',
          noSignal: !error.connected,
        )
      : _notTheOffice(); // an answer we can't read
}

class _NoAnswer implements Exception {
  _NoAnswer(this.why, {required this.connected});
  final Object why;
  final bool connected;
}
