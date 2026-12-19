/// What the person did.
enum ChangeKind { note, status, photo }

/// Where a change is now. The label is what the screen should say.
enum ChangeState {
  waiting('Saved on this phone'),
  sent('Sent'),
  needsYou('Needs your attention'),
  letGo('You let this go');

  const ChangeState(this.label);
  final String label;
}

/// One piece of work, kept in the queue until the office has it.
class Change {
  Change({
    required this.id,
    required this.number,
    required this.job,
    required this.person,
    required this.kind,
    required this.phoneTime,
    this.text,
    this.status,
    this.base,
    this.length,
    this.crc,
  });

  /// Made once, when the work is saved. Every retry uses the same ID, so the
  /// office can tell a repeat from a new change.
  final String id;

  /// 1, 2, 3 in the order things were done on this phone. Use this for order,
  /// never the clock.
  final int number;
  final String job;
  final String person;
  final ChangeKind kind;

  /// What the phone's clock said. Show it, but never decide anything with it.
  final String phoneTime;

  /// For notes.
  String? text;

  /// For status changes: the new status, and the version of the job the person
  /// was looking at when they chose it.
  final String? status;
  int? base;

  /// For photos: the size in bytes and the checksum.
  final int? length;
  final int? crc;

  ChangeState state = ChangeState.waiting;

  /// Not sent yet, or waiting for the person to decide.
  bool get isOpen =>
      state == ChangeState.waiting || state == ChangeState.needsYou;

  /// For a status change that was sent: the version the office gave it.
  int? version;

  /// Why it needs a person, in words.
  String? problem;

  /// For two people editing one job: what the office has now.
  OfficeStatus? office;

  Map<String, Object?> toJson() => {
    'id': id,
    'number': number,
    'job': job,
    'person': person,
    'kind': kind.name,
    'phoneTime': phoneTime,
    if (text != null) 'text': text,
    if (status != null) 'status': status,
    if (base != null) 'base': base,
    if (length != null) 'length': length,
    if (crc != null) 'crc': crc,
  };

  static Change fromJson(Map<String, Object?> json) => Change(
    id: json['id'] as String,
    number: json['number'] as int,
    job: json['job'] as String,
    person: json['person'] as String,
    kind: ChangeKind.values.byName(json['kind'] as String),
    phoneTime: json['phoneTime'] as String,
    text: json['text'] as String?,
    status: json['status'] as String?,
    base: json['base'] as int?,
    length: json['length'] as int?,
    crc: json['crc'] as int?,
  );
}

/// The status the office has, its version number, and who set it.
class OfficeStatus {
  OfficeStatus(this.status, this.version, this.by);
  final String status;
  final int version;
  final String by;

  Map<String, Object?> toJson() => {
    'status': status,
    'version': version,
    'by': by,
  };

  static OfficeStatus fromJson(Map<String, Object?> json) => OfficeStatus(
    json['status'] as String,
    json['version'] as int,
    json['by'] as String,
  );
}

/// The status a screen shows. Keep it with the screen and hand it back to
/// `setStatus`, so the office can tell what the person was looking at.
class Seen {
  Seen(this.status, this.version, {this.change});
  final String status;
  final int version;

  /// Set if the status is the person's own choice, not settled yet.
  final String? change;
}

/// A job as the office last described it.
class Job {
  Job(this.id, this.title, this.place, this.office);
  final String id;
  final String title;
  final String place;
  OfficeStatus office;

  Map<String, Object?> toJson() => {
    'id': id,
    'title': title,
    'place': place,
    ...office.toJson(),
  };

  static Job fromJson(Map<String, Object?> json) => Job(
    json['id'] as String,
    json['title'] as String,
    json['place'] as String,
    OfficeStatus.fromJson(json),
  );
}

/// Who is logged in. Keep the token in the phone's secure storage, not in the
/// queue file.
class Session {
  Session(this.person, this.token);
  final String person;
  final String token;
}

/// New work needs a name. Show the login page and keep the text.
class NobodySignedIn implements Exception {
  @override
  String toString() => 'Nobody is signed in on this phone';
}
