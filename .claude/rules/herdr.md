---
paths:
  - "lib/herdr/**"
  - "lib/notify/**"
  - "lib/ui/**"
---

# herdr

- How a pane's screen and text reach the app (the live stream, `pane.read`
  and its limits): the library doc comment of lib/herdr/pane_stream.dart.
  Keep it current with a change there.
- How the chat reads Claude Code's transcript or Codex's rollout (the
  session id herdr's hooks give, the 256 KiB first read and the 2 MiB
  reads): the library doc
  comment of lib/herdr/transcript/transcript.dart. Keep it current with a
  change there.
- How the chat reads OpenCode's sessions (through `opencode api
  --standalone`, the session from herdr's integration or the Herdr app's
  status records, the polls while the agent works): the library doc
  comment of lib/herdr/transcript/opencode_session.dart. Keep it current
  with a change there.
- How the Herdr app's panes find their agent's session (by pid, for
  Claude Code and Codex): the library doc comment of
  lib/herdr/transcript/agent_sessions.dart. Keep it current with a change
  there.
- The composer's slash commands (Claude Code's, Codex's and OpenCode's,
  plugins, skills, which config counts): the library doc comment of
  lib/herdr/transcript/slash_commands.dart. Keep it current with a change
  there.
- Spaces and agents change through `SessionControl`
  (lib/herdr/server_api.dart); how each backend makes and ends them is in
  its doc comment. Keep it current with a change there.
- Don't add a "start herdr" action: a server started over SSH lacks the
  desktop environment.
- A pane or agent feature works with herdr and the Herdr app through
  `PaneApi` (lib/herdr/server_api.dart), with a test on each; the Herdr app
  is the main use. One that cannot work there yet is a review finding, and
  README says herdr-only.
- Match a tab by its space and tab id (`HerdrSnapshot.tab`), never by tab
  id alone: two spaces of the Herdr app can have the same tab id.
- A widget that branches on more than live or not (`is LinkLive`) switches
  over every `LinkState`, with no default; nothing shows as loading in
  `LinkNoServer` or `LinkFailed`; a message tied to a state goes with it.
- A snapshot shown while the link is not live, the last one or one saved
  by an earlier screen (`HerdrConnection.saved`), is dimmed, says the time
  it is as of, and offers no action, in every state but `LinkLive`; a saved
  one opens no pane either (a pane on the screen holds its alerts). Only
  the lists read `saved`: anything that acts (`SeenMarker`, `PaneScreen`,
  the watchers) reads `snapshot`, the link's own.
