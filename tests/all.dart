// Run every test:  dart tests/all.dart

import 'check.dart';
import 'sync_test.dart' as sync;
import 'crash_test.dart' as crash;
import 'readme_test.dart' as readme;

Future<void> main() async {
  sync.main();
  crash.main();
  readme.main();
  await runAll();
}
