---
paths:
  - "lib/herdr/transcript/**"
  - "lib/herdr/*_link.dart"
  - "lib/herdr/herdr_app.dart"
  - "lib/herdr/installed_agents.dart"
  - "lib/ssh/ssh_exec.dart"
  - "lib/terminal/mosh_shell_session.dart"
---

# Commands run on the PC

- A command for the PC runs as `sh -c` plus `shQuote(inner)` (the login
  shell can be fish) and uses only POSIX sh and tools every PC has. Check a
  change under dash, bash and busybox sh, and awk under mawk and gawk. No
  GNU-only flags: macOS is a target.
- A script that runs after the user's login profile prefixes its variables
  (`shellherd_check_index`): a profile's `readonly c` breaks a plain `c`.
- A value in a command is digits only or goes through `shQuote`; a name is
  checked against its pattern before the SSH round trip.
- Cap the output on the PC before Dart reads it, so that one large entry
  cannot use up the cap for the others.
- The output is untrusted: bound the parse, parse large output off the UI
  isolate, and let one bad value drop its entry, not the view.
