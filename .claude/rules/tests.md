---
paths:
  - "test/**"
  - "dart_test.yaml"
---

# Tests

- Offline tests use the in-memory servers in test/support (`FakeHerdr` in
  fake_herdr.dart, fake_hc.dart).
- Wait with `until`/`eventually` (test/support/poll.dart), never a fixed
  delay.
- Live tests start their herdr and herdr-core with `HerdrTestSession` and
  `HcTestSession`.
- `find.text` also matches a text field's value: after a form closes, wait
  for a widget only the next screen has (`app_flow_live_test`, #9).
- Some test files are not `dart format`-clean: format only the lines you
  change.
- A value that reaches the test beside the thing under test (a server's
  stdout, a file, a process list) is waited for, not read at once; helpers
  signal and count only processes the test started.
