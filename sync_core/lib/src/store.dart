import 'dart:typed_data';

/// Where the phone keeps its work. Swap this for SQLite in a real app.
///
/// The one promise that matters: [append] and [savePhoto] must not finish
/// until the data is saved. The screen may only say "saved on this phone"
/// after that.
abstract interface class Store {
  /// Every record saved so far, oldest first.
  List<Map<String, Object?>> get records;

  /// Lines that couldn't be read when the store was opened.
  int get damagedRecords;

  Future<void> append(Map<String, Object?> record);

  Future<void> savePhoto(String id, List<int> bytes);

  /// The photo's bytes, or null if the file isn't there.
  Future<Uint8List?> readPhoto(String id);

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
