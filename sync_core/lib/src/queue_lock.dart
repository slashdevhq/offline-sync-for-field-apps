import 'dart:ffi';
import 'dart:io';

import 'store.dart';

/// Makes sure only one part of one program has the queue open.
///
/// Dart's own file lock isn't enough on phones: it belongs to the whole
/// process, so two isolates (a screen and a background task, for example) both
/// get it. `flock` belongs to the one open file. The second open is refused,
/// in the same isolate, another isolate or another process.
///
/// There's no "old owner" to guess about. The system lets go of the lock when
/// the file is closed or the process dies, however it dies.
class QueueLock implements Finalizable {
  QueueLock._(this._descriptor, this._windows) {
    // If the isolate ends without closing, let go then.
    if (_windows == null) {
      _closeLater.attach(this, Pointer.fromAddress(_descriptor), detach: this);
    }
  }

  final int _descriptor;
  final RandomAccessFile? _windows;

  static Future<QueueLock> take(String path) async {
    final file = await File(path).open(mode: FileMode.append);
    if (Platform.isWindows) {
      // On Windows the lock belongs to the open file already.
      try {
        return QueueLock._(-1, await file.lock(FileLock.exclusive));
      } on FileSystemException {
        await file.close();
        throw AlreadyOpen(path);
      }
    }
    await file.close(); // it exists now, and that's all this was for
    final descriptor = _open(path);
    if (descriptor < 0) throw FileSystemException('Cannot open the lock', path);
    if (_flock(descriptor, _exclusive | _dontWait) != 0) {
      _close(descriptor);
      throw AlreadyOpen(path);
    }
    return QueueLock._(descriptor, null);
  }

  Future<void> release() async {
    final windows = _windows;
    if (windows != null) return windows.close();
    _closeLater.detach(this);
    _close(_descriptor);
  }

  // ---------------------------------------------- the system's own functions

  static const _exclusive = 2, _dontWait = 4; // the same on all of them
  static const _readWrite = 2;

  // Close the file in programs started from here, or they'd keep the lock.
  static final _closeOnExec = Platform.isMacOS || Platform.isIOS
      ? 0x1000000
      : 0x80000;

  static final _system = DynamicLibrary.process();
  static final _flock = _system
      .lookupFunction<Int Function(Int, Int), int Function(int, int)>('flock');
  static final _close = _system
      .lookupFunction<Int Function(Int), int Function(int)>('close');
  static final _openFile = _system
      .lookupFunction<
        Int Function(Pointer<Uint8>, Int),
        int Function(Pointer<Uint8>, int)
      >('open');
  static final _malloc = _system
      .lookupFunction<
        Pointer<Uint8> Function(Size),
        Pointer<Uint8> Function(int)
      >('malloc');
  static final _free = _system
      .lookupFunction<
        Void Function(Pointer<Uint8>),
        void Function(Pointer<Uint8>)
      >('free');
  static final _closeLater = NativeFinalizer(
    _system.lookup<NativeFinalizerFunction>('close'),
  );

  static int _open(String path) {
    final name = [...systemEncoding.encode(path), 0];
    final memory = _malloc(name.length);
    for (var i = 0; i < name.length; i++) {
      memory[i] = name[i];
    }
    final descriptor = _openFile(memory, _readWrite | _closeOnExec);
    _free(memory);
    return descriptor;
  }
}
