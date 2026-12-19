import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'crc32.dart';
import 'queue_lock.dart';
import 'store.dart';

/// Keeps the work in one text file that only grows: one line per record, each
/// with a checksum in front. If the app is killed halfway through a line, the
/// checksum shows it, and every line before it is still good.
///
/// Old lines are never rewritten. Unreadable ones stay where they are and are
/// counted, so opening needs no free space, even on a full phone.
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

  int _damaged = 0, _damagedSeen = 0;
  int _unfinished = 0, _unfinishedSeen = 0;

  @override
  int get damagedRecords => max(0, _damaged - _damagedSeen);
  @override
  int get unfinishedRecords => max(0, _unfinished - _unfinishedSeen);

  /// Goes in front of the next line if the last one has no proper end.
  List<int> _ending = const [];
  static final _unfinishedMark = ascii.encode(' unfinished');

  /// Throws [AlreadyOpen] if anything else has this folder open, also another
  /// isolate in the same app. With [wait], it keeps trying that long first:
  /// just after a crash, the system may need a moment to free the lock.
  static Future<FileStore> open(
    String path, {
    Duration wait = Duration.zero,
  }) async {
    final folder = await Directory(path).create(recursive: true);
    final watch = Stopwatch()..start();
    while (true) {
      final QueueLock lock;
      try {
        lock = await QueueLock.take('${folder.path}/lock');
      } on AlreadyOpen {
        if (watch.elapsed >= wait) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 50));
        continue;
      }
      try {
        return FileStore._(folder.path, lock).._load();
      } catch (_) {
        await lock.release();
        rethrow;
      }
    }
  }

  void _load() {
    final file = File('$_folder/journal.txt');
    _file = file.openSync(mode: FileMode.append);
    final bytes = file.readAsBytesSync();
    _goodLength = bytes.length;
    var start = 0;
    while (start < bytes.length) {
      final newline = bytes.indexOf(10, start);
      if (newline == -1) {
        _loadLastLine(Uint8List.sublistView(bytes, start));
        break;
      }
      _loadLine(Uint8List.sublistView(bytes, start, newline));
      start = newline + 1;
    }
    _file.setPositionSync(_goodLength);
  }

  void _loadLine(Uint8List line) {
    final record = _decode(line);
    if (record != null) {
      _keep(record);
    } else if (_endsWith(line, _unfinishedMark)) {
      _unfinished++;
    } else {
      _damaged++;
    }
  }

  /// The last line has no line break.
  void _loadLastLine(Uint8List line) {
    final whole = _decode(line);
    if (whole != null) {
      // Only the line break is missing.
      _keep(whole);
      _ending = const [10];
      return;
    }
    final record = _decode(Uint8List.sublistView(line, 0, line.length - 1));
    if (record != null) {
      // The line break turned into something else. Cut that off.
      _keep(record);
      _file.truncateSync(--_goodLength);
      _ending = const [10];
      return;
    }
    // Most likely cut off while it was being written. Mark it, so it's still
    // told apart from damage next time.
    _unfinished++;
    _ending = [..._unfinishedMark, 10];
  }

  void _keep(Map<String, Object?> record) {
    if (record['what'] == 'problems seen') {
      _damagedSeen = record['damaged'] as int;
      _unfinishedSeen = record['unfinished'] as int;
    } else {
      records.add(record);
    }
  }

  @override
  Future<void> acknowledgeProblems() => append({
    'what': 'problems seen',
    'damaged': _damaged,
    'unfinished': _unfinished,
  });

  @override
  Future<void> append(Map<String, Object?> record) async {
    if (_closed || _broken) throw NotSaved('the store is closed');
    final line = [..._ending, ..._encode(record)];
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
    _ending = const [];
    _keep(record);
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

  static bool _endsWith(List<int> line, List<int> end) =>
      line.length >= end.length &&
      latin1.decode(line.sublist(line.length - end.length)) ==
          latin1.decode(end);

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
