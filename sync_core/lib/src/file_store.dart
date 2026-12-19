import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'crc32.dart';
import 'queue_lock.dart';
import 'store.dart';

/// Keeps the work in one text file that only grows: one line per record, each
/// with a checksum in front. If the app is killed halfway through a line, the
/// checksum shows it, and every line before it is still good.
///
/// The lines are small and written without `await` on purpose. A waiting write
/// could still reach the file after its isolate was killed and another one had
/// opened the queue.
class FileStore implements Store {
  FileStore._(this._folder, this._lock);

  final String _folder;
  final QueueLock _lock;
  late final RandomAccessFile _file;
  int _goodLength = 0;
  bool _broken = false;
  bool _closed = false;

  @override
  final List<Map<String, Object?>> records = [];
  @override
  int damagedRecords = 0;

  /// The last line was cut off while it was being written. Nobody was told it
  /// was saved, so it's no loss. Only about this start of the app.
  bool unfinishedLine = false;

  File get _journal => File('$_folder/journal.txt');

  /// Damaged lines nobody has acknowledged yet, and the ones somebody has.
  File get _damaged => File('$_folder/damaged.txt');
  File get _damagedSeen => File('$_folder/damaged-seen.txt');

  /// Throws [AlreadyOpen] if anything else has this folder open, also another
  /// isolate in the same app.
  static Future<FileStore> open(String path) async {
    final folder = await Directory(path).create(recursive: true);
    final lock = await QueueLock.take('${folder.path}/lock');
    try {
      return FileStore._(folder.path, lock).._load();
    } catch (_) {
      await lock.release();
      rethrow;
    }
  }

  void _load() {
    final bytes = _read(_journal);
    final good = BytesBuilder();
    final bad = <Uint8List>[];
    var start = 0;
    while (start < bytes.length) {
      final newline = bytes.indexOf(10, start);
      if (newline == -1) {
        unfinishedLine = true;
        break;
      }
      final line = Uint8List.sublistView(bytes, start, newline);
      final record = _decode(line);
      if (record == null) {
        bad.add(line);
      } else {
        records.add(record);
        good.add(Uint8List.sublistView(bytes, start, newline + 1));
      }
      start = newline + 1;
    }
    // First put the damaged lines aside, then clean the file. Killed in
    // between, the same lines are found again and not counted twice.
    final aside = _lines(_damaged);
    if (bad.isNotEmpty) {
      aside.addAll(bad.map(latin1.decode));
      _replace(_damaged, latin1.encode(aside.map((l) => '$l\n').join()));
    }
    damagedRecords = aside.length;
    // Without this, the next line would be glued to half a line and lost.
    if (bad.isNotEmpty || unfinishedLine) _replace(_journal, good.toBytes());
    _file = _journal.openSync(mode: FileMode.append);
    _goodLength = _file.lengthSync();
  }

  @override
  Future<void> acknowledgeDamage() async {
    if (_closed) throw StateError('The store is closed');
    if (damagedRecords == 0) return;
    final seen = _lines(_damagedSeen)..addAll(_lines(_damaged));
    _replace(_damagedSeen, latin1.encode(seen.map((l) => '$l\n').join()));
    _damaged.deleteSync();
    damagedRecords = 0;
  }

  @override
  Future<void> append(Map<String, Object?> record) async {
    if (_closed || _broken) throw NotSaved('the store is closed');
    final line = _encode(record);
    try {
      writeBytes(_file, line);
      _file.flushSync();
    } catch (error) {
      // Take the half-written line out again. If that fails too, stop.
      try {
        _file
          ..truncateSync(_goodLength)
          ..setPositionSync(_goodLength);
      } catch (_) {
        _broken = true;
      }
      throw NotSaved('$error');
    }
    _goodLength += line.length;
    records.add(record);
  }

  /// Separate so a test can make the phone "run out of space".
  void Function(RandomAccessFile file, List<int> bytes) writeBytes = (
    file,
    bytes,
  ) => file.writeFromSync(bytes);

  @override
  Future<void> savePhoto(String id, List<int> bytes) async {
    if (_closed || _broken) throw NotSaved('the store is closed');
    final file = _photo(id);
    final next = File('${file.path}.new');
    try {
      // A new file, then a new name: the photo is there completely or not.
      await next.writeAsBytes(bytes, flush: true);
      await next.rename(file.path);
    } on FileSystemException catch (error) {
      // Give back the space the half-written photo took.
      await next.delete().then<void>((_) {}, onError: (_) {});
      throw NotSaved('$error');
    }
  }

  @override
  Future<Uint8List?> readPhoto(String id) async {
    final file = _photo(id);
    return await file.exists() ? file.readAsBytes() : null;
  }

  @override
  Future<void> deletePhoto(String id) async {
    // If the file is in an unknown state, its record may still be there.
    if (!_broken) await _photo(id).delete();
  }

  File _photo(String id) {
    if (!RegExp(r'^[a-zA-Z0-9-]+$').hasMatch(id)) {
      throw ArgumentError.value(id, 'id');
    }
    return File('$_folder/photo-$id');
  }

  static Uint8List _read(File file) =>
      file.existsSync() ? file.readAsBytesSync() : Uint8List(0);

  static Set<String> _lines(File file) =>
      latin1.decode(_read(file)).split('\n').where((l) => l.isNotEmpty).toSet();

  /// Killed at any moment, the file is either the old one or the new one.
  static void _replace(File file, List<int> bytes) => (File(
    '${file.path}.new',
  )..writeAsBytesSync(bytes, flush: true)).renameSync(file.path);

  static List<int> _encode(Map<String, Object?> record) {
    final body = utf8.encode(jsonEncode(record));
    final check = crc32(body).toRadixString(16).padLeft(8, '0');
    return [...ascii.encode('$check '), ...body, 10];
  }

  static Map<String, Object?>? _decode(List<int> line) {
    if (line.length < 10 || line[8] != 32) return null;
    final body = line.sublist(9);
    final check = crc32(body).toRadixString(16).padLeft(8, '0');
    if (String.fromCharCodes(line, 0, 8) != check) return null;
    return (jsonDecode(utf8.decode(body)) as Map).cast<String, Object?>();
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _file.closeSync();
    await _lock.release();
  }
}
