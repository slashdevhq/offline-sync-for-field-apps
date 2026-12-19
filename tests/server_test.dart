// The rules in server/README.md, checked on the pretend server without the
// app in between. Writing your own server? These are the cases to copy.

import '../sync_core/lib/src/crc32.dart';
import 'check.dart';
import 'sync_test.dart' show notes, phoneTest, photo;

Map<String, Object?> change(String id, String kind, Map<String, Object?> more) {
  return {
    'id': id, 'number': 1, 'job': 'DEMO-1', 'person': 'dana', //
    'kind': kind, 'phoneTime': '', ...more,
  };
}

Map<String, Object?> status(String id, String status, int base) =>
    change(id, 'status', {'status': status, 'base': base});

void main() {
  phoneTest('server: after a conflict, the same ID with a new base is fresh', (
    p,
  ) async {
    final job = p.office.jobs['DEMO-1']!;
    p.office.someoneChanges('DEMO-1', 'cancelled'); // now version 2
    final late = await p.raw('changes', status('s', 'done', 1));
    same(
      [late['result'], late['status'], late['version'], late['by']],
      [
        'conflict', 'cancelled', 2, 'sam', //
      ],
    );
    same(
      (await p.raw('changes', status('s', 'done', 1)))['result'],
      'conflict',
    );
    final mine = await p.raw('changes', status('s', 'done', 2));
    same([mine['result'], mine['version']], ['saved', 3]);
    same([job.status, job.version], ['done', 3]);
  });

  phoneTest('server: after a refusal, the same ID with new text is fresh', (
    p,
  ) async {
    final long = change('n', 'note', {'text': 'x' * 2001});
    same((await p.raw('changes', long))['result'], 'refused');
    final short = change('n', 'note', {'text': 'short'});
    same((await p.raw('changes', short))['result'], 'saved');
    p.office.jobs['DEMO-1']!.closed = true;
    final other = change('m', 'note', {'text': 'again'});
    same((await p.raw('changes', other))['result'], 'refused');
    p.office.jobs['DEMO-1']!.closed = false;
    same((await p.raw('changes', other))['result'], 'saved', 'unchanged');
    same(notes(p.office), ['short', 'again']);
  });

  phoneTest(
    'server: a saved change gets its first answer, whatever came next',
    (p) async {
      final job = p.office.jobs['DEMO-1']!;
      final first = await p.raw('changes', status('s', 'done', 1));
      final note = change('n', 'note', {'text': 'x'});
      await p.raw('changes', note);
      p.office.someoneChanges('DEMO-1', 'on site');
      job.closed = true;
      job.crew.remove('dana');
      same(await p.raw('changes', status('s', 'done', 1)), first);
      same(await p.raw('changes', status('s', 'done', 7)), first, 'new base');
      same((await p.raw('changes', note))['result'], 'saved');
      // The same ID for something else is a mistake, and never "saved".
      for (final wrong in [
        status('s', 'cancelled', 1),
        {...status('s', 'done', 1), 'job': 'DEMO-2'},
        change('n', 'note', {'text': 'y'}),
        change('s', 'note', {'text': 'x'}),
      ]) {
        same((await p.raw('changes', wrong))['result'], 'refused');
      }
      same([job.status, job.version], ['on site', 3]);
      same(notes(p.office), ['x']);
    },
  );

  phoneTest('server: the status is already right, so saved at any base', (
    p,
  ) async {
    p.office.someoneChanges('DEMO-1', 'done');
    final answer = await p.raw('changes', status('s', 'done', 1));
    same(answer, {'result': 'saved', 'id': 's', 'version': 2});
    same(p.office.jobs['DEMO-1']!.version, 2, 'nothing changed');
  });

  phoneTest('server: a photo that arrives damaged starts again from 0', (
    p,
  ) async {
    final good = photo(100);
    final c = change('f', 'photo', {'length': 100, 'crc': crc32(good)});
    final photos = p.office.jobs['DEMO-1']!.photos;
    same((await p.raw('photos', c))['received'], 0);
    same((await p.raw('photos/f?from=0', good.sublist(0, 60)))['received'], 60);
    same((await p.raw('photos/f?from=10', [1, 2]))['received'], 60, 'ignored');
    same((await p.raw('photos', c))['received'], 60);
    final bad = [...good.sublist(60)]..[5] ^= 1;
    same((await p.raw('photos/f?from=60', bad))['result'], 'later');
    same(photos, []);
    same((await p.raw('photos/f?from=60', bad))['result'], 'later', 'unknown');
    same((await p.raw('photos', c))['received'], 0);
    same((await p.raw('photos/f?from=0', good))['result'], 'saved');
    same((await p.raw('photos/f?from=0', good))['result'], 'saved', 'repeat');
    same((await p.raw('photos', c))['result'], 'saved', 'repeat');
    same(photos, [good]);
  });

  phoneTest('server: a job closed during an upload does not get the photo', (
    p,
  ) async {
    final job = p.office.jobs['DEMO-1']!;
    final good = photo(100);
    final c = change('f', 'photo', {'length': 100, 'crc': crc32(good)});
    await p.raw('photos', c);
    await p.raw('photos/f?from=0', good.sublist(0, 60));
    job.closed = true;
    final last = await p.raw('photos/f?from=60', good.sublist(60));
    same(last['result'], 'refused');
    same(job.photos, []);
    job.closed = false;
    same((await p.raw('photos', c))['received'], 0, 'a fresh try');
    same((await p.raw('photos/f?from=0', good))['result'], 'saved');
  });
}
