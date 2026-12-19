import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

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
      final reply = await _ask('GET', '/jobs', session);
      if (reply['result'] != 'jobs') return (_notTheOffice(), null);
      final jobs = [
        for (final j in reply['jobs'] as List)
          Job.fromJson((j as Map).cast<String, Object?>()),
      ];
      return (Saved(), jobs);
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
      final reply = await _ask('POST', path, session, body, change.id);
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
    Session session, [
    List<int>? body,
    String? changeId,
  ]) async {
    HttpClientRequest? request;
    Future<(HttpClientResponse, String)> go() async {
      final r = request = await _client.openUrl(method, _address.resolve(path));
      r.followRedirects = false; // never hand the login to another address
      r.headers.set('authorization', 'Bearer ${session.token}');
      // So the office can name the change even if it can't read the rest.
      if (changeId != null) r.headers.set('x-change-id', changeId);
      if (body != null) {
        final isPart = path.contains('?'); // of a photo, so not JSON
        r.headers.contentType = isPart ? ContentType.binary : ContentType.json;
        r.contentLength = body.length;
        r.add(body);
      }
      final response = await r.close();
      return (
        response,
        await const Utf8Decoder(allowMalformed: true).bind(response).join(),
      );
    }

    final (HttpClientResponse, String) got;
    try {
      got = await go().timeout(patience);
    } catch (error) {
      request?.abort();
      // With a connection, the trouble may be this one change, so the others
      // still get their turn.
      throw _NoAnswer(error, connected: request != null);
    }
    final (response, text) = got;
    // These count whoever says them: a proxy in front of the office may
    // answer without our JSON. Nothing is marked as sent or refused by them.
    if (response.statusCode == 401) throw LoginExpired();
    if (response.statusCode == 429 || response.statusCode == 503) {
      final pause = _pauseAsked(response.headers);
      if (pause != null || response.statusCode == 429) {
        throw TryLater('The office is busy', stopAll: true, pause: pause);
      }
    }
    return (jsonDecode(text) as Map).cast<String, Object?>();
  }

  /// "Retry-After" is a number of seconds or a date. A date is compared with
  /// the server's own clock, because the phone's may be wrong.
  static Duration? _pauseAsked(HttpHeaders headers) {
    final asked = headers.value('retry-after')?.trim();
    if (asked == null) return null;
    final seconds = int.tryParse(asked);
    if (seconds != null) {
      return seconds < 0 ? null : Duration(seconds: min(seconds, 86400));
    }
    try {
      final pause = HttpDate.parse(asked)
          .difference(HttpDate.parse(headers.value('date')!));
      return pause.isNegative ? null : pause;
    } catch (_) {
      return null;
    }
  }

  static Answer _notTheOffice() =>
      TryLater('Something other than the office answered');

  static Answer _failed(Object error) => switch (error) {
    Answer() => error,
    _NoAnswer(:final why, :final connected) => TryLater(
      'No answer from the office (${why.runtimeType})',
      stopAll: !connected,
    ),
    _ => _notTheOffice(), // an answer we can't read
  };
}

class _NoAnswer implements Exception {
  _NoAnswer(this.why, {required this.connected});
  final Object why;
  final bool connected;
}
