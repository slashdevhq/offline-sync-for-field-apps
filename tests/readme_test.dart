// Fails when the README or the published results stop matching the code.

import 'dart:convert';
import 'dart:io';

import 'check.dart';
import 'phone.dart';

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

  test('server README: the JSON is what the code sends and answers', () async {
    final examples = RegExp(r'```json\n(.*)\n```')
        .allMatches(File('server/README.md').readAsStringSync())
        .map((m) => _shape(jsonDecode(m.group(1)!)))
        .toSet();
    final p = await Phone.withJobs();
    final note = await p.engine.addNote('DEMO-1', 'x');
    final status = await p.tap('DEMO-1', 'done');
    final photo = await p.engine.addPhoto('DEMO-1', [1, 2, 3]);
    final refused = {...note.toJson(), 'id': 'r', 'job': 'DEMO-3'};
    final conflict = {...status.toJson(), 'id': 'c', 'base': 0};
    final real = <Object?>[
      for (final c in [note, status, photo]) c.toJson(),
      await _raw(p, 'changes', conflict),
      await _raw(p, 'changes', note.toJson()),
      await _raw(p, 'changes', status.toJson()),
      await _raw(p, 'changes', refused),
      await _raw(p, 'photos', photo.toJson()),
      await _raw(p, 'jobs', null),
    ].map(_shape).toSet();
    await p.throwAway();
    same(real.difference(examples), <String>{}, 'not in the README');
    same(examples.difference(real), <String>{}, 'never seen');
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

/// Field names and types, plus the words that have to match exactly.
String _shape(Object? json) => switch (json) {
  Map() =>
    '{${[for (final MapEntry(:key, :value) in json.entries) key == 'result' || key == 'kind' ? '$key=$value' : '$key:${_shape(value)}']..sort()}}',
  List() => '[${json.map(_shape).toSet()}]',
  _ => json is String ? 'text' : 'number',
};

Future<Object?> _raw(Phone p, String path, Object? body) async {
  final client = HttpClient();
  final request = await client.open(
    body == null ? 'GET' : 'POST',
    '127.0.0.1',
    p.port,
    path,
  );
  request.headers.set('authorization', 'Bearer ${p.office.logIn('dana')}');
  if (body != null) request.write(jsonEncode(body));
  final answer = await request.close();
  final json = jsonDecode(await utf8.decodeStream(answer));
  client.close();
  return json;
}
