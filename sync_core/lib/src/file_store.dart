import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'crc32.dart';
import 'store.dart';

/// Keeps the work in one text file that only grows: one line per record, each
/// with a checksum in front. If the app is killed halfway through a line, the
/// checksum shows it, and every line before it is still good.
class FileStore implements Store {
  FileStore._(this._folder, this._lock);

  final Directory _folder;
  final RandomAccessFile _lock;
  late RandomAccessFile _file;
  int _goodLength = 0;
  bool _broken = false;
  bool _closed = false;
  Future<void> _lastWrite = Future.value();

  // A file lock stops another process, but not a second open in this one.
  static final Set<String> _openFolders = {};

  @override
  final List<Map<String, Object?>> records = [];
  @override
  int damagedRecords = 0;

  File get _journal => File('${_folder.path}/journal.txt');
  File get _damaged => File('${_folder.path}/damaged.txt');

  static Future<FileStore> open(String path) async {
    final folder = await Directory(path).create(recursive: true);
    final key = await folder.resolveSymbolicLinks();
    if (!_openFolders.add(key)) {
      throw StateError('This folder is already open: $path');
    }
    RandomAccessFile? lock;
    try {
      lock = await File('$key/lock').open(mode: FileMode.append);
      await lock.lock(FileLock.exclusive);
      final store = FileStore._(Directory(key), lock);
      await store._load();
      return store;
    } catch (_) {
      _openFolders.remove(key);
      await lock?.close();
      rethrow;
    }
  }

  Future<void> _load() async {
    final bytes = await _journal.exists()
        ? await _journal.readAsBytes()
        : Uint8List(0);
    final good = BytesBuilder();
    final bad = BytesBuilder();
    var start = 0;
    while (start < bytes.length) {
      final newline = bytes.indexOf(10, start);
      final end = newline == -1 ? bytes.length : newline;
      final line = Uint8List.sublistView(bytes, start, end);
      // A line with no newline at the end was cut off while being written.
      final record = newline == -1 ? null : _decode(line);
      final target = record == null ? bad : good;
      target
        ..add(line)
        ..addByte(10);
      if (record == null) {
        damagedRecords++;
      } else {
        records.add(record);
      }
      start = end + 1;
    }
    if (damagedRecords > 0) {
      // Keep the unreadable bytes for a person to look at, then carry on with
      // a clean file. Without this, the next line would be glued to half a
      // line and lost as well.
      await _damaged.writeAsBytes(
        bad.takeBytes(),
        mode: FileMode.append,
        flush: true,
      );
      await _replace(_journal, good.toBytes());
    }
    _file = await _journal.open(mode: FileMode.append);
    _goodLength = await _file.length();
  }

  @override
  Future<void> append(Map<String, Object?> record) {
    // Writes happen one at a time, in the order they were asked for.
    final write = _lastWrite.then((_) => _append(record));
    _lastWrite = write.catchError((_) {});
    return write;
  }

  Future<void> _append(Map<String, Object?> record) async {
    if (_closed || _broken) throw NotSaved('the store is closed');
    final line = _encode(record);
    try {
      await writeBytes(_file, line);
      await _file.flush();
    } catch (error) {
      // Take the half-written line out again. If that fails too, stop.
      try {
        await _file.truncate(_goodLength);
        await _file.setPosition(_goodLength);
      } catch (_) {
        _broken = true;
      }
      throw NotSaved('$error');
    }
    _goodLength += line.length;
    records.add(_decode(line.sublist(0, line.length - 1))!);
  }

  /// Separate so a test can make the phone "run out of space".
  Future<void> Function(RandomAccessFile file, List<int> bytes) writeBytes = (
    file,
    bytes,
  ) => file.writeFrom(bytes);

  @override
  Future<void> savePhoto(String id, List<int> bytes) async {
    if (_closed) throw NotSaved('the store is closed');
    try {
      await _replace(_photo(id), bytes);
    } on FileSystemException catch (error) {
      // Give back the space the half-written photo took.
      final half = File('${_photo(id).path}.new');
      await half.delete().then<void>((_) {}, onError: (_) {});
      throw NotSaved('$error');
    }
  }

  @override
  Future<Uint8List?> readPhoto(String id) async {
    final file = _photo(id);
    return await file.exists() ? file.readAsBytes() : null;
  }

  File _photo(String id) {
    if (!RegExp(r'^[a-zA-Z0-9-]+$').hasMatch(id)) {
      throw ArgumentError.value(id, 'id');
    }
    return File('${_folder.path}/photo-$id');
  }

  /// Writes a new file next to the old one, then swaps the name. Killed at any
  /// moment, the file is either the old one or the new one, never half.
  static Future<void> _replace(File file, List<int> bytes) async {
    final next = File('${file.path}.new');
    await next.writeAsBytes(bytes, flush: true);
    await next.rename(file.path);
  }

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
    await _lastWrite;
    _closed = true;
    await _file.close();
    await _lock.close();
    _openFolders.remove(_folder.path);
  }
}
