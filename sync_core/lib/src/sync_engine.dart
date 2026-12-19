import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'crc32.dart';
import 'models.dart';
import 'office.dart';
import 'store.dart';

/// Saves work on the phone first, then sends it when it can.
///
/// Use one engine for the whole app, background tasks included. Every change
/// goes through three steps: saved here, sent, and then marked as sent once
/// the office has answered.
class SyncEngine {
  SyncEngine(
    this._store,
    this._office, {
    required String? person,
    DateTime Function()? phoneClock,
    Duration Function()? timer,
    Random? random,
    this.partSize = 64 * 1024,
  }) : _person = person,
       _phoneClock = phoneClock ?? DateTime.now,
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

  /// The person using the phone. New work is saved under this name. Null if
  /// nobody is signed in. Only [signIn] and [signOut] change it.
  String? get person => _person;
  String? _person;
  Session? _session;

  // Both are in the order the work was done. Most of the history is settled,
  // so anything that runs often looks only at the open ones.
  final Map<String, Change> _changes = {};
  final Map<String, Change> _open = {};

  // Every job this phone has known, and which ones are on the list now.
  final Map<String, Map<String, Job>> _jobs = {};
  final Map<String, List<String>> _listed = {};
  int _lastNumber = 0;

  final Map<String, _Wait> _waits = {};

  /// For everything at once: no signal, a full phone or a busy office.
  final _Wait _pause = _Wait();
  Duration _askedPauseUntil = Duration.zero;

  // ---------------------------------------------------------------- reading

  /// This person's work, oldest first.
  List<Change> get changes => [..._changes.values.where(_isMine)];

  List<Change> get waiting => [
    ..._open.values.where((c) => _isMine(c) && c.state == ChangeState.waiting),
  ];

  List<Change> get needsYou => [
    ..._open.values.where((c) => _isMine(c) && c.state == ChangeState.needsYou),
  ];

  bool _isMine(Change c) => c.person == person;

  /// Unsent work that belongs to someone else who used this phone. It waits
  /// until they log in, and is never sent under another name.
  Set<String> get othersWithUnsentWork => {
    for (final c in _open.values)
      if (!_isMine(c)) c.person,
  };

  /// The office's list, plus jobs taken off it that still have open work.
  List<Job> get jobs {
    final known = _jobs[person] ?? const {};
    return [
      for (final id in {
        ...?_listed[person],
        ..._open.values.where(_isMine).map((c) => c.job),
      })
        if (known[id] case final Job job) job,
    ];
  }

  bool get needsLogin => _session == null;

  /// What to show as the status: the person's own newest choice if it isn't
  /// settled yet, otherwise what the office has. Also works for a job that
  /// was taken off the list. Null if this person never had the job.
  Seen? statusOf(String jobId) {
    final own = _open.values.where(
      (c) => _isMine(c) && c.job == jobId && c.kind == ChangeKind.status,
    );
    if (own.isNotEmpty) {
      return Seen(own.last.status!, own.last.base!, change: own.last.id);
    }
    final office = _jobs[person]?[jobId]?.office;
    return office == null ? null : Seen(office.status, office.version);
  }

  /// Times this change has failed since the app was opened.
  int triesSoFar(String changeId) => _waits[changeId]?.tries ?? 0;

  /// When to call [sync] again. Null means there's nothing to try: all sent,
  /// or waiting for a person.
  Duration? get nextTryIn {
    if (needsLogin) return null;
    final now = _timer();
    final all = _pauseLeft(now);
    Duration? soonest;
    for (final c in _ready()) {
      final own = _waits[c.id]?.left(now) ?? Duration.zero;
      if (soonest == null || own < soonest) soonest = own;
      if (soonest <= all) return all;
    }
    return soonest;
  }

  Duration _pauseLeft(Duration now) {
    final asked = _askedPauseUntil - now;
    final own = _pause.left(now);
    return asked > own ? asked : own;
  }

  // ----------------------------------------------------------------- saving

  /// These finish only when the work is saved on the phone. If they throw
  /// [NotSaved], keep the text on the screen and tell the person.
  ///
  /// The job may have been taken off the list while the person was typing.
  /// The work is saved anyway, and the office says what it thinks of it.
  Future<Change> addNote(String jobId, String text) async {
    if (text.trim().isEmpty) throw ArgumentError('The note is empty');
    final who = _someone();
    _mustBeKnown(jobId);
    return _add(_newId(), who, jobId, ChangeKind.note, text: text);
  }

  /// [seen] is what [statusOf] gave when the screen was drawn, not a fresh
  /// one. If the office has changed the status since, the person is asked.
  Future<Change> setStatus(
    String jobId,
    String status, {
    required Seen seen,
  }) async {
    final who = _someone();
    _mustBeKnown(jobId);
    // If the screen showed the person's own choice and that has been sent
    // since, this one comes right after it.
    final own = _changes[seen.change];
    return _add(
      _newId(),
      who,
      jobId,
      ChangeKind.status,
      status: status,
      base: own?.version ?? seen.version,
    );
  }

  Future<Change> addPhoto(String jobId, List<int> bytes) async {
    if (bytes.isEmpty) throw ArgumentError('The photo is empty');
    final who = _someone();
    _mustBeKnown(jobId);
    final id = _newId();
    // The photo first, then the line that points to it. The other way round,
    // a crash in between would leave a change with no photo.
    await _store.savePhoto(id, bytes);
    try {
      return await _add(
        id,
        who,
        jobId,
        ChangeKind.photo,
        length: bytes.length,
        crc: crc32(bytes),
      );
    } on NotSaved {
      await _store.deletePhoto(id).catchError((_) {});
      rethrow;
    }
  }

  Future<Change> _add(
    String id,
    String who,
    String jobId,
    ChangeKind kind, {
    String? text,
    String? status,
    int? base,
    int? length,
    int? crc,
  }) async {
    final change = Change(
      id: id,
      number: ++_lastNumber,
      job: jobId,
      person: who,
      kind: kind,
      phoneTime: _phoneClock().toIso8601String(),
      text: text,
      status: status,
      base: base,
      length: length,
      crc: crc,
    );
    await _record({'what': 'added', 'change': change.toJson()});
    return _changes[id]!;
  }

  String _someone() => person ?? (throw NobodySignedIn());

  void _mustBeKnown(String jobId) {
    if (!_jobs.values.any((jobs) => jobs.containsKey(jobId))) {
      throw ArgumentError('This phone has never had a job $jobId');
    }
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
    _someone();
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
    _person = session.person;
    _session = session;
    _hurry();
  }

  /// For shared phones, when somebody hands the phone over. It sends nothing
  /// more and takes no new work until someone signs in. Unsent work stays,
  /// and only goes out once the person who did it signs in again.
  ///
  /// This isn't the same as a login that has run out. Then the person is
  /// still there, and can go on working.
  void signOut() {
    _person = null;
    _session = null;
  }

  Future<void>? _running;
  bool _askedAgain = false;
  bool _askedNow = false;

  /// Sends what it can. Safe to call at any time and as often as you like.
  ///
  /// Without [now], it respects the waits after a failure, and may do nothing
  /// for up to five minutes. So use `now: true` when the app opens, when the
  /// signal comes back and when somebody taps "Sync". `SyncLoop` does this.
  ///
  /// It can throw [NotSaved] when the phone is full. The work is still there
  /// and goes out again later with the same ID.
  Future<void> sync({bool now = false}) {
    if (_running != null) {
      _askedAgain = true;
      _askedNow |= now;
      return _running!;
    }
    _askedNow = now;
    return _running = _syncUntilQuiet();
  }

  void _hurry() {
    for (final wait in _waits.values) {
      wait.hurry();
    }
    _pause.hurry();
  }

  Future<void> _syncUntilQuiet() async {
    try {
      do {
        _askedAgain = false;
        if (_askedNow) _hurry();
        _askedNow = false;
        await _sendAll();
        await _fetchJobs();
      } while (_askedAgain);
    } catch (_) {
      _pause.failed(_timer(), _random);
      rethrow;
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
    if (_pauseLeft(now) > Duration.zero) return null;
    Change? photo;
    for (final c in _ready()) {
      if ((_waits[c.id]?.left(now) ?? Duration.zero) > Duration.zero) continue;
      if (c.kind != ChangeKind.photo) return c;
      photo ??= c;
    }
    return photo;
  }

  /// This person's waiting work, oldest first. Status changes on one job go
  /// strictly in order, so only the first open one is ready. Notes and photos
  /// only add something, so one that's stuck doesn't hold up the others.
  Iterable<Change> _ready() sync* {
    final statusAhead = <String>{};
    for (final c in _open.values) {
      if (!_isMine(c)) continue;
      if (c.kind == ChangeKind.status && !statusAhead.add(c.job)) continue;
      if (c.state == ChangeState.waiting) yield c;
    }
  }

  Future<Answer> _sendPhoto(Session session, Change c) async {
    Uint8List? bytes;
    try {
      bytes = await _store.readPhoto(c.id);
    } catch (_) {
      // Can't be read. The person hears about it, and the others go on.
    }
    if (bytes == null || bytes.length != c.length || crc32(bytes) != c.crc) {
      return Refused('The photo on this phone is missing or damaged');
    }
    if (!identical(_session, session)) return LoginExpired();
    // Always ask the office how much it has. The phone's own idea can be out
    // of date if a reply was lost.
    var answer = await _office.startPhoto(session, c);
    var sent = -1;
    while (answer is PartWay) {
      final from = answer.received;
      if (from <= sent || from < 0 || from >= bytes.length) {
        return TryLater('The photo upload made no progress');
      }
      // Signed out, or somebody else signed in. Carry on another time.
      if (!identical(_session, session)) return LoginExpired();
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
      case TryLater(stopAll: true, :final pause):
        _stopFor(pause);
        return;
      case TryLater() || PartWay():
        (_waits[c.id] ??= _Wait()).failed(_timer(), _random);
    }
    _pause.hurry(); // there is a connection, and saving works
  }

  /// A pause the office asks for also holds back `sync(now: true)`. It's cut
  /// at an hour, so a mistake over there can't silence a phone for days.
  void _stopFor(Duration? asked) {
    if (asked == null) return _pause.failed(_timer(), _random);
    const longest = Duration(hours: 1);
    _askedPauseUntil = _timer() + (asked < longest ? asked : longest);
  }

  Future<void> _fetchJobs() async {
    final session = _session;
    if (session == null || _pauseLeft(_timer()) > Duration.zero) return;
    final (answer, jobs) = await _office.jobs(session);
    if (answer is LoginExpired && identical(_session, session)) _session = null;
    if (answer case TryLater(stopAll: true, :final pause)) _stopFor(pause);
    if (jobs == null) return;
    final list = [for (final j in jobs) j.toJson()];
    final known = [
      for (final id in _listed[session.person] ?? const <String>[])
        _jobs[session.person]![id]!.toJson(),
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
      _open[added.id] = added;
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
        c.version = version;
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
    if (!c.isOpen) _open.remove(c.id);
  }

  void _statusArrived(Change sent, int version) {
    // The person's next status change was made on top of this one.
    for (final c in _open.values) {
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

  /// Jobs taken off the list stay known: somebody may be typing a note for
  /// one right now.
  void _applyJobs(Map<String, Object?> record) {
    final who = record['person'] as String;
    final jobs = [
      for (final j in record['jobs'] as List) Job.fromJson(_map(j)),
    ];
    _listed[who] = [for (final job in jobs) job.id];
    (_jobs[who] ??= {}).addAll({for (final job in jobs) job.id: job});
  }

  static Map<String, Object?> _map(Object? value) =>
      (value as Map).cast<String, Object?>();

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
  int _step = 0;
  Duration _until = Duration.zero;

  Duration left(Duration now) => _until > now ? _until - now : Duration.zero;

  void failed(Duration now, Random random) {
    tries++;
    final full = SyncEngine.firstWait * pow(2, min(_step++, 20)).toInt();
    final capped = full > SyncEngine.longestWait
        ? SyncEngine.longestWait
        : full;
    _until = now + capped * (0.5 + random.nextDouble() / 2);
  }

  /// Try now, and start again with short waits.
  void hurry() {
    _step = 0;
    _until = Duration.zero;
  }
}
