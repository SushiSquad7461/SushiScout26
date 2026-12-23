---
name: run-tests
description: Run the right test suite based on what changed - Flutter (frontend), pytest (functions), and/or the Firestore rules suite (emulator). Regenerates mockito mocks first when needed.
disable-model-invocation: true
---

# Run Tests

Run only the suites that the change can affect.

## Decide what to run

Run `git status` and `git diff --name-only` to see what changed:

- Files under `frontend/`: run the Flutter suite.
- Files under `functions/`: run the Python suite.
- A membership callable in `functions/main.py`, or
  `functions/services/sheet_lease.py`: also run the Python emulator tests.
- `firestore.rules` or `test/firestore-rules/`: run the rules suite.
- A new query or a new write in `frontend/lib/data/`: also run the rules
  suite. If the query has a new shape, add a test for it there.

## Frontend (Flutter)

1. If you changed a `@GenerateMocks` annotation, or a class that a test mocks,
   regenerate the mocks first. No other code in this project is generated.
```bash
cd frontend && dart run build_runner build --delete-conflicting-outputs
```
2. Run the tests:
```bash
cd frontend && flutter test
```
3. For one file: `cd frontend && flutter test test/path/to/test.dart`

## Backend (Python)

```bash
cd functions && ./venv/bin/python -m pytest tests/
```
On Windows, the interpreter is `./venv/Scripts/python.exe`.

pytest skips the emulator tests if no emulator runs. A skip is not a pass.

## Emulator suites

The emulator needs JDK 21 or later. If it does not start, check
`java -version` and set `JAVA_HOME`. Run these commands from the repo root.

1. Install the packages one time: `cd test/firestore-rules && npm ci`
2. Run the Firestore rules suite:
```bash
firebase emulators:exec --only firestore "cd test/firestore-rules && ./node_modules/.bin/jest --runInBand"
```
3. Run the Python emulator tests:
```bash
firebase emulators:exec --only firestore --project demo-sushiscout "cd functions && ./venv/bin/python -m pytest tests/test_membership_emulator.py tests/test_sheet_lease_emulator.py"
```

Do not run `npm test` inside `emulators:exec`. That command has a
shell-quoting bug on Linux.

On Windows, use `.\node_modules\.bin\jest` and `.\venv\Scripts\python` in these
commands.

## Report

- Which suites ran, and why
- The number of tests that passed, failed, and were skipped
- For each failure: the test name and the assertion, not the whole log
