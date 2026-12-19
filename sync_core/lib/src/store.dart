import 'dart:typed_data';

/// Where the phone keeps its work. Swap this for SQLite in a real app.
///
/// The one promise that matters: [append] and [savePhoto] must not finish
/// until the data is saved. The screen may only say "saved on this phone"
/// after that.
abstract interface class Store {
  /// Every record saved so far, oldest first.
  List<Map<String, Object?>> get records;

  /// Records that were saved once and can't be read any more. Work may be
  /// lost for good, so keep telling the person, also after a restart, until
  /// somebody calls [acknowledgeProblems]. It counts damaged places: if a
  /// line break is hit, one place can be two records.
  int get damagedRecords;

  /// Lines that stop halfway, because the app died while writing them. The
  /// person was never told these were saved, so it's nearly always harmless.
  int get unfinishedRecords;

  /// Somebody has seen the warning. The unreadable data itself is kept.
  Future<void> acknowledgeProblems();

  /// Adds one record, or throws [NotSaved] and leaves no trace of it.
  Future<void> append(Map<String, Object?> record);

  /// Saves the whole photo or throws [NotSaved], never half of it.
  Future<void> savePhoto(String id, List<int> bytes);

  /// The photo's bytes, or null if the file isn't there.
  Future<Uint8List?> readPhoto(String id);

  /// Only for a photo whose record couldn't be saved.
  Future<void> deletePhoto(String id);

  Future<void> close();
}

/// Saving failed, for example because the phone is full. Tell the person:
/// this piece of work is NOT saved.
class NotSaved implements Exception {
  NotSaved(this.why);
  final String why;
  @override
  String toString() => 'Not saved: $why';
}

/// Something else has the queue open: another isolate, such as a background
/// task, or another copy of the app. Two at once would destroy saved work.
class AlreadyOpen implements Exception {
  AlreadyOpen(this.path);
  final String path;
  @override
  String toString() =>
      'This queue is already open somewhere else ($path). Close it there '
      'first, and use one SyncEngine for the whole app';
}
