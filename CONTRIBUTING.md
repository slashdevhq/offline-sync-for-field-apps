# Suggest a change

Corrections and new ways to lose work are welcome.

## Report a mistake

Open an issue and say what's wrong. If it's about an outside fact, link to the official page.

**Never post real jobs, customer details, photos or login tokens.** Use the DEMO jobs and made-up names.

Found a way to lose, repeat or overwrite a change? A short failing test is the best report. Add it to [`tests/sync_test.dart`](tests/sync_test.dart) or [`tests/crash_test.dart`](tests/crash_test.dart).

## Before you open a pull request

```bash
dart format .
dart analyze .
dart tests/all.dart
```

If the demo's output changes, update the saved copy and the README. A test fails until they match:

```bash
dart demo.dart > results/demo.txt
```

Added or renamed a test? Change the number in the README and save the new list. The first run still fails because the list is old, so do this twice:

```bash
dart tests/all.dart > new.txt; mv new.txt results/tests.txt
```

Please keep it free of packages.
