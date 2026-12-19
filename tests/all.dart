// Run every test:  dart tests/all.dart

import 'check.dart';
import 'sync_test.dart' as sync;
import 'crash_test.dart' as crash;
import 'engine_test.dart' as engine;
import 'readme_test.dart' as readme;

Future<void> main() async {
  sync.main();
  engine.main();
  crash.main();
  readme.main();
  await runAll();
}
