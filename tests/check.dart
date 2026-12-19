// A tiny test runner, so the tests need no packages.

import 'dart:io';

final List<(String, Future<void> Function())> _tests = [];

void test(String name, Future<void> Function() body) =>
    _tests.add((name, body));

/// For readme_test.dart, which checks the published list.
Iterable<String> get testNames => _tests.map((t) => t.$1);

void same(Object? got, Object? wanted, [String about = '']) {
  // Spelled out in full: long lists print as "a, b, ..., z" by default.
  String show(Object? x) => '${x is Iterable ? x.toList() : x}';
  if (show(got) != show(wanted))
    throw 'wanted ${show(wanted)}, got ${show(got)}  $about';
}

Future<void> throws<T>(Future<void> Function() body) async {
  try {
    await body();
  } catch (error) {
    if (error is T) return;
    throw 'wanted $T, got $error';
  }
  throw 'wanted $T, but nothing was thrown';
}

Future<void> runAll() async {
  final failed = <String>[];
  for (final (name, body) in _tests) {
    try {
      await body().timeout(const Duration(minutes: 2));
      print('ok    $name');
    } catch (error, stack) {
      failed.add(name);
      print('FAIL  $name\n      $error');
      print('      ${stack.toString().split('\n').take(4).join('\n      ')}');
    }
  }
  print('\n${_tests.length - failed.length} passed, ${failed.length} failed');
  exit(_tests.isEmpty || failed.isNotEmpty ? 1 : 0);
}
