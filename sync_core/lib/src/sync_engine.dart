import 'dart:convert';
import 'dart:math';

import 'crc32.dart';
import 'models.dart';
import 'office.dart';
import 'store.dart';

/// Saves work on the phone first, then sends it when it can.
///
/// Use one engine per phone. Every change goes through three steps:
/// saved here, sent, and then marked as sent once the office has answered.
class SyncEngine {
  SyncEngine(
    this._store,
    this._office, {
    required this.person,
    DateTime Function()? phoneClock,
    Duration Function()? timer,
    Random? random,
    this.partSize = 64 * 1024,
  }) : _phoneClock = phoneClock ?? DateTime.now,
       _random = random ?? Random() {
    final stopwatch = Stopwatch()..start();
    _timer = timer ?? (() => stopwatch.elapsed);
    // Starting up is replaying what was saved. A change that was being sent
    // when the app died is still "waiting", so it goes out again.
    _store.records.forEach(_apply);
  }

  static const firstWait = Duration(seconds: 2);
  static const longestWait = Duration(minutes: 5);

  final Store _store;
  final Office _office;
  final DateTime Function() _phoneClock;

  // Waits are measured with a stopwatch. If they used the phone's clock,
  // setting the clock back a year would mean waiting a year.
  late final Duration Function() _timer;
  final Random _random;
  final int partSize;

  /// The person using the phone. New work is saved under this name.
  String person;
  Session? _session;

  final Map<String, Change> _changes = {};
  final Map<String, Map<String, Job>> _jobs = {};
  int _lastNumber = 0;

  final Map<String, _Wait> _waits = {};
  _Wait _signal = _Wait();

  // ---------------------------------------------------------------- reading

  /// This person's work, oldest first.
  List<Change> get changes =>
      _changes.values.where((c) => c.person == person).toList()
        ..sort((a, b) => a.number.compareTo(b.number));

  List<Change> get waiting =>
      changes.where((c) => c.state == ChangeState.waiting).toList();

  List<Change> get needsYou =>
      changes.where((c) => c.state == ChangeState.needsYou).toList();

  /// Unsent work that belongs to someone else who used this phone. It waits
  /// until they log in, and is never sent under another name.
  Set<String> get othersWithUnsentWork => {
    for (final c in _changes.values)
      if (c.person != person &&
          (c.state == ChangeState.waiting || c.state == ChangeState.needsYou))
        c.person,
  };

  List<Job> get jobs => [...?_jobs[person]?.values];

  bool get needsLogin => _session == null;

  /// The status to show: the person's own newest choice if it isn't settled
  /// yet, otherwise what the office has.
  String statusOf(String jobId) {
    for (final c in changes.reversed) {
      if (c.job == jobId && c.kind == ChangeKind.status && _open(c)) {
        return c.status!;
      }
    }
    return _job(jobId).office.status;
  }

  /// Times this change has failed since the app was opened.
  int triesSoFar(String changeId) => _waits[changeId]?.tries ?? 0;

  /// When to call [sync] again. Null means there's nothing to try: all sent,
  /// or waiting for a person.
  Duration? get nextTryIn {
    if (needsLogin) return null;
    final now = _timer();
    Duration? soonest;
    for (final c in waiting.where(_isItsTurn)) {
      final own = _waits[c.id]?.left(now) ?? Duration.zero;
      final signal = _signal.left(now);
      final left = own > signal ? own : signal;
      if (soonest == null || left < soonest) soonest = left;
    }
    return soonest;
  }

  // ----------------------------------------------------------------- saving

  /// These finish only when the work is saved on the phone. If they throw
  /// [NotSaved], keep the text on the screen and tell the person.
  Future<Change> addNote(String jobId, String text) async {
    if (text.trim().isEmpty) throw ArgumentError('The note is empty');
    _job(jobId);
    return _add(jobId, ChangeKind.note, text: text);
  }

  Future<Change> setStatus(String jobId, String status) async {
    final job = _job(jobId);
    // If an earlier choice is still open, the person hasn't seen anything
    // newer than that one did.
    final open = changes.where(
      (c) => c.job == jobId && c.kind == ChangeKind.status && _open(c),
    );
    final base = open.isEmpty ? job.office.version : open.last.base;
    return _add(jobId, ChangeKind.status, status: status, base: base);
  }

  Future<Change> addPhoto(String jobId, List<int> bytes) async {
    if (bytes.isEmpty) throw ArgumentError('The photo is empty');
    _job(jobId);
    final id = _newId();
    final who = person;
    // The photo first, then the line that points to it. The other way round,
    // a crash in between would leave a change with no photo.
    await _store.savePhoto(id, bytes);
    return _add(
      jobId,
      ChangeKind.photo,
      id: id,
      who: who,
      length: bytes.length,
      crc: crc32(bytes),
    );
  }

  Future<Change> _add(
    String jobId,
    ChangeKind kind, {
    String? id,
    String? who,
    String? text,
    String? status,
    int? base,
    int? length,
    int? crc,
  }) async {
    final change = Change(
      id: id ?? _newId(),
      number: ++_lastNumber,
      job: jobId,
      person: who ?? person,
      kind: kind,
      phoneTime: _phoneClock().toIso8601String(),
      text: text,
      status: status,
      base: base,
      length: length,
      crc: crc,
    );
    await _record({'what': 'added', 'change': change.toJson()});
    return _changes[change.id]!;
  }

  // ---------------------------------------------------- needs your attention

  /// For two people editing one job: use my status after all. For a refused
  /// note: send it again, with new [text] if the person changed it.
  Future<void> tryAgain(String changeId, {String? text}) async {
    final c = _mineAndStuck(changeId);
    if (text != null && c.kind != ChangeKind.note) {
      throw ArgumentError('Only a note has text');
    }
    if (text != null && text.trim().isEmpty) {
      throw ArgumentError('The note is empty');
    }
    await _record({
      'what': 'again',
      'id': changeId,
      if (text != null) 'text': text,
    });
  }

  /// Use the office's version, or give up on a refused change. The change
  /// stays in the list, so nothing disappears without a trace.
  Future<void> letGo(String changeId) async {
    _mineAndStuck(changeId);
    await _record({'what': 'letGo', 'id': changeId});
  }

  Change _mineAndStuck(String id) {
    final c = _changes[id];
    if (c == null || c.person != person || c.state != ChangeState.needsYou) {
      throw StateError('This change is not waiting for $person');
    }
    return c;
  }

  // ---------------------------------------------------------------- sending

  /// After a login. Work saved while logged out goes out under this session
  /// only if the same person saved it.
  void signIn(Session session) {
    person = session.person;
    _session = session;
    _waits.clear();
    _signal = _Wait();
  }

  Future<void>? _running;
  bool _askedAgain = false;

  /// Sends what it can. Safe to call at any time and as often as you like:
  /// when the app opens, after each change, when the signal comes back, and
  /// after [nextTryIn]. With [now], it doesn't wait for the retry timer.
  ///
  /// It can throw [NotSaved] when the phone is full. The work is still there
  /// and goes out again later with the same ID.
  Future<void> sync({bool now = false}) {
    if (now) {
      _waits.updateAll((_, wait) => _Wait()..tries = wait.tries);
      _signal = _Wait()..tries = _signal.tries;
    }
    if (_running != null) {
      _askedAgain = true;
      return _running!;
    }
    return _running = _syncUntilQuiet();
  }

  Future<void> _syncUntilQuiet() async {
    try {
      do {
        _askedAgain = false;
        await _sendAll();
        await _fetchJobs();
      } while (_askedAgain);
    } finally {
      // Here, and not in the caller, so no request can slip in between.
      _running = null;
    }
  }

  Future<void> _sendAll() async {
    while (true) {
      final session = _session;
      final change = _next();
      if (session == null || change == null) return;
      final answer = change.kind == ChangeKind.photo
          ? await _sendPhoto(session, change)
          : await _office.send(session, change);
      await _handle(session, change, answer);
    }
  }

  /// Oldest first, but photos after everything else: they're big, and a note
  /// shouldn't have to wait for one.
  Change? _next() {
    final now = _timer();
    if (_signal.left(now) > Duration.zero) return null;
    final ready = waiting.where(
      (c) =>
          _isItsTurn(c) &&
          (_waits[c.id]?.left(now) ?? Duration.zero) <= Duration.zero,
    );
    Change? photo;
    for (final c in ready) {
      if (c.kind != ChangeKind.photo) return c;
      photo ??= c;
    }
    return photo;
  }

  /// Status changes on one job go strictly in order. Notes and photos only add
  /// something, so one that's stuck doesn't hold up the others.
  bool _isItsTurn(Change c) =>
      c.kind != ChangeKind.status ||
      !_changes.values.any(
        (earlier) =>
            earlier.person == c.person &&
            earlier.job == c.job &&
            earlier.kind == ChangeKind.status &&
            earlier.number < c.number &&
            _open(earlier),
      );

  Future<Answer> _sendPhoto(Session session, Change c) async {
    final bytes = await _store.readPhoto(c.id);
    if (bytes == null || bytes.length != c.length || crc32(bytes) != c.crc) {
      return Refused('The photo on this phone is missing or damaged');
    }
    // Always ask the office how much it has. The phone's own idea can be out
    // of date if a reply was lost.
    var answer = await _office.startPhoto(session, c);
    var sent = -1;
    while (answer is PartWay) {
      final from = answer.received;
      if (from <= sent || from < 0 || from >= bytes.length) {
        return TryLater('The photo upload made no progress');
      }
      sent = from;
      final to = min(from + partSize, bytes.length);
      answer = await _office.sendPhotoPart(
        session,
        c,
        from,
        bytes.sublist(from, to),
      );
    }
    return answer;
  }

  Future<void> _handle(Session session, Change c, Answer answer) async {
    if (answer is! TryLater || !answer.noSignal) _signal = _Wait();
    switch (answer) {
      case Saved(:final version):
        _waits.remove(c.id);
        await _record({'what': 'sent', 'id': c.id, 'version': version});
      case Conflict(:final office):
        _waits.remove(c.id);
        await _record({
          'what': 'stuck',
          'id': c.id,
          'problem':
              '${office.by} changed this job to '
              '"${office.status}" before yours arrived',
          'office': office.toJson(),
        });
      case Refused(:final why):
        _waits.remove(c.id);
        await _record({'what': 'stuck', 'id': c.id, 'problem': why});
      case LoginExpired():
        // Somebody may have logged in again while this was on its way.
        if (identical(_session, session)) _session = null;
      case TryLater(noSignal: true):
        _signal.failed(_timer(), _random);
      case TryLater() || PartWay():
        (_waits[c.id] ??= _Wait()).failed(_timer(), _random);
    }
  }

  Future<void> _fetchJobs() async {
    final session = _session;
    if (session == null || _signal.left(_timer()) > Duration.zero) return;
    final (answer, jobs) = await _office.jobs(session);
    if (answer is LoginExpired && identical(_session, session)) _session = null;
    if (jobs == null) return;
    final list = [for (final j in jobs) j.toJson()];
    final known = [
      for (final j in _jobs[session.person]?.values ?? const <Job>[])
        j.toJson(),
    ];
    if (jsonEncode(list) == jsonEncode(known)) return;
    await _record({'what': 'jobs', 'person': session.person, 'jobs': list});
  }

  // --------------------------------------------------------------- recording

  Future<void> _record(Map<String, Object?> record) async {
    await _store.append(record);
    _apply(record);
  }

  /// The only place that changes what the app knows. It runs after a record is
  /// saved and again at startup, so both always give the same result.
  void _apply(Map<String, Object?> record) {
    if (record['what'] == 'jobs') return _applyJobs(record);
    if (record['what'] == 'added') {
      final added = Change.fromJson(_map(record['change']));
      _changes[added.id] = added;
      _lastNumber = max(_lastNumber, added.number);
      return;
    }
    final c = _changes[record['id']];
    // The line that added it was damaged. The store has counted that line.
    if (c == null) return;
    switch (record['what']) {
      case 'sent':
        c.state = ChangeState.sent;
        final version = record['version'] as int?;
        if (version != null) _statusArrived(c, version);
      case 'stuck':
        final office = record['office'];
        c
          ..state = ChangeState.needsYou
          ..problem = record['problem'] as String
          ..office = office == null
              ? null
              : OfficeStatus.fromJson(_map(office));
      case 'again':
        if (c.state != ChangeState.needsYou) return; // two quick taps
        c
          ..state = ChangeState.waiting
          ..text = record['text'] as String? ?? c.text
          ..base = c.office?.version ?? c.base
          ..problem = null
          ..office = null;
      case 'letGo':
        if (c.state == ChangeState.needsYou) c.state = ChangeState.letGo;
    }
  }

  void _statusArrived(Change sent, int version) {
    // The person's next status change was made on top of this one.
    for (final c in _changes.values) {
      if (c.person == sent.person &&
          c.job == sent.job &&
          c.kind == ChangeKind.status &&
          c.number > sent.number &&
          c.state == ChangeState.waiting) {
        c.base = version;
      }
    }
    final job = _jobs[sent.person]?[sent.job];
    if (job != null && version >= job.office.version) {
      job.office = OfficeStatus(sent.status!, version, sent.person);
    }
  }

  void _applyJobs(Map<String, Object?> record) {
    final who = record['person'] as String;
    final old = _jobs[who] ?? {};
    final fresh = {
      for (final j in record['jobs'] as List)
        (j as Map)['id'] as String: Job.fromJson(_map(j)),
    };
    // A job taken off the list stays while it still has unsent work.
    for (final job in old.values) {
      final open = _changes.values.any(
        (c) => c.person == who && c.job == job.id && _open(c),
      );
      if (open) fresh.putIfAbsent(job.id, () => job);
    }
    _jobs[who] = fresh;
  }

  static bool _open(Change c) =>
      c.state == ChangeState.waiting || c.state == ChangeState.needsYou;

  static Map<String, Object?> _map(Object? value) =>
      (value as Map).cast<String, Object?>();

  Job _job(String id) =>
      _jobs[person]?[id] ?? (throw ArgumentError('Unknown job: $id'));

  static final Random _secure = Random.secure();
  static String _newId() => [
    for (var i = 0; i < 16; i++)
      _secure.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ].join();
}

/// How long to wait after a failure: 2, 4, 8 seconds and so on, up to five
/// minutes. Each wait is cut by a random amount of up to half, so a whole crew
/// coming back into signal doesn't hit the server in the same second.
class _Wait {
  int tries = 0;
  Duration _until = Duration.zero;

  Duration left(Duration now) => _until > now ? _until - now : Duration.zero;

  void failed(Duration now, Random random) {
    tries++;
    final full = SyncEngine.firstWait * pow(2, min(tries - 1, 20)).toInt();
    final capped = full > SyncEngine.longestWait
        ? SyncEngine.longestWait
        : full;
    _until = now + capped * (0.5 + random.nextDouble() / 2);
  }
}
