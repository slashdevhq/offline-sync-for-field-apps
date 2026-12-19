// Fails when the README or the published results stop matching the code.

import 'dart:io';

import 'check.dart';

void main() {
  final readme = File('README.md').readAsStringSync();

  test('README: the demo prints what the page says', () async {
    final run = await Process.run(Platform.resolvedExecutable, ['demo.dart']);
    final printed = '${run.stdout}';
    same(printed, File('results/demo.txt').readAsStringSync());
    final shown = RegExp(r'```text\n([\s\S]*?)```')
        .firstMatch(readme)!
        .group(1)!;
    same(printed.contains(shown), true);
  });

  const name = 'README: the number and list of tests are right';
  test(name, () async {
    final count = testNames.length;
    same(RegExp(r'(\d+) tests').allMatches(readme).map((m) => m.group(1)), [
      '$count',
      '$count',
    ]);
    final published = {
      for (final line in File('results/tests.txt').readAsLinesSync())
        if (line.startsWith('ok    ')) line.substring(6),
    };
    // Without this test itself: it can't be "ok" in the list before it passes.
    final others = testNames.toSet()..remove(name);
    same(others.difference(published), <String>{}, 'missing in tests.txt');
    same(published.difference({...others, name}), <String>{}, 'gone');
  });
}
