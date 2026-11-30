---
paths:
  - "lib/herdr/**"
  - "lib/notify/**"
  - "lib/ui/**"
---

# herdr

- herdr sends no event for a rename or a cwd change, and its JSON API has no
  output stream. The exact pane screen streams over an SSH exec of
  `herdr terminal session observe` (lib/herdr/pane_stream.dart); the text
  view and the fallback poll `pane.read`. At the top of the text view,
  older lines come from deeper reads (`historySteps` in
  lib/herdr/pane_history.dart); herdr 0.9.5's `pane.read` gives at most
  1000 lines, whatever `lines` asks, and counts the blank lines at the
  end of the screen in `lines` but leaves them out of the text.
- The chat reads Claude Code's transcript, or Codex's rollout
  (`$CODEX_HOME/sessions/YYYY/MM/DD/rollout-*-<id>.jsonl`, or after a
  rewind the newest `rollout-*-<id>_*.jsonl`), over an SSH
  exec (`transcriptCommand` in lib/herdr/transcript/transcript_command.dart);
  lib/herdr/transcript/transcript.dart is the shared reader, with a line
  parser per agent. herdr's Codex hook reports only the session id.
  herdr keeps only the session id its Claude hook reports, not the path;
  it replaces the id only for a SessionStart of `clear` or `resume`, and
  sends no event for it, so a new session shows at the next snapshot
  refresh (15 s). Claude Code
  writes the transcript with the first message, so the read waits for it;
  until then the pane shows its text. A read starts with the last 2 MiB;
  scrolling up loads the 2 MiB before (`transcriptRangeCommand`; more
  reads only to find the start of a longer line), until about 18 MiB more
  have come.
- herdr-core knows no session: `HcCache` looks it up by the terminal's
  foreground pid, again every 15 s for `/clear`, `/new` and `/resume`
  (lib/herdr/transcript/agent_sessions.dart): for Claude Code in its
  `~/.claude/sessions/<pid>.json` (claude_sessions.dart); for Codex by
  the thread locks and rollouts held open by the first process, of that
  pid and those under it in breadth-first order, that holds a lock (an
  npm install runs Codex under node), from `/proc/<pid>/fd` or `lsof`
  (codex_sessions.dart). Codex keeps earlier threads open after `/new`
  and `/resume` and opens one per subagent, so the most recently active
  thread that is no subagent counts. By default Codex runs its threads in a shared background
  server, which no pid ties to a terminal: only `codex --no-daemon` (or
  `daemon_auto_start` off) holds them itself. Without a session the pane
  shows its text.
- The composer's slash commands come from one SSH exec
  (`slashCommandsCommand` in lib/herdr/transcript/slash_commands.dart)
  that prints the frontmatter of Claude Code's command and skill files and
  the plugin and settings JSON; Dart decides which plugins count. A
  plugin's components go under the `name` of its
  `.claude-plugin/plugin.json`, else of its entry; the manifest can name
  its commands
  (`commands`: paths, or a map of names to a `source` file or inline
  `content`, which replace `commands/`) and more skill folders
  (`skills`, `.` its root, which add to `skills/`); those take a second
  SSH exec (`claudePluginPathsCommand`), which reads each only where it
  lies in the plugin with links resolved, as Claude Code requires (Codex
  checks its manifest's roots by their text only, and so does the app). Not read: the components a
  marketplace entry adds, and a plugin root that is one skill without a
  `skills` key. Claude
  Code's own commands are a fixed list there, without the ones that open
  a picker in the terminal. For Codex, `codexSkillsCommand` prints the
  frontmatter of the `SKILL.md` files Codex lists: in CODEX_HOME's
  `skills` (its own in `.system`), `~/.agents/skills`, the
  project's `.agents/skills` and `.codex/skills` from the pane's folder
  up to the git root (a `.git` file, or a `.git` folder with `HEAD`), and
  installed plugins'
  (`plugins/cache/<marketplace>/<plugin>/<version>`, the active version
  `local` or the highest); a skill goes in as `$name`, a plugin's as
  `$plugin:name` after its manifest's name. Dart reads CODEX_HOME's
  `config.toml` (the `toml` package) and over it, the nearest last,
  each `.codex/config.toml` from the pane's folder up to the project
  root whose folder the user config trusts (`[projects."<path>"]
  trust_level`: the folder with links resolved, as it is, then the
  root, then a worktree's main checkout, once its git folder names the
  worktree back, as Codex checks). A plugin counts only with
  `[plugins."<plugin>@<marketplace>"] enabled = true`, and
  `[skills.bundled]` turns Codex's own skills off; `[[skills.config]]`
  (by name or `SKILL.md` path, the later over the earlier) counts only
  in CODEX_HOME's, as in Codex. A rule's path matches after `./`, `..`
  and `//` are taken out; a rule path that is a link is not resolved. A
  plugin manifest's own `skills` roots replace `skills/` and take a
  second SSH exec (`codexPluginRootsCommand`). Each skills folder is
  read as Codex reads it: 7 levels deep, following folder links, but
  not into hidden folders below it nor to a `SKILL.md` that is a link.
  An untrusted project's skills still count. Not read: custom
  `project_root_markers`, the system config, remote plugins. Codex 0.171 has no
  custom prompts (`/prompts:` is gone); `/new` in a git repository and
  a bare `/review` open a picker, and a command Codex does not know stays
  in its composer, in front of the next message.
- Spaces and agents change through `SessionControl`
  (lib/herdr/server_api.dart). The Herdr app's spaces and tabs are in
  herdr-core's `herdr-app` document, which only its window writes: change
  them with `herdr-app do` over an SSH exec (lib/herdr/herdr_app.dart),
  never with `doc.set`. herdr's `agent.start` fails with
  `agent_not_ready` for an agent blocked at its start (a folder-trust
  question), but the agent runs. herdr starts an agent by its kind
  (`claude`, `codex`) with args after its program; the Herdr app runs an
  argv. Both come from `agentArgs`: Codex starts as `codex --no-daemon`,
  since under its shared server herdr's Codex hook gives the session to
  the server's pane, not the new one (herdr #4649), and in the Herdr app
  no pid leads to it.
- Don't add a "start herdr" action: a server started over SSH lacks the
  desktop environment.
- A pane or agent feature works with herdr and the Herdr app through
  `PaneApi` (lib/herdr/server_api.dart), with a test on each; the Herdr app
  is the main use. One that cannot work there yet is a review finding, and
  README says herdr-only.
- A widget that branches on more than live or not (`is LinkLive`) switches
  over every `LinkState`, with no default; nothing shows as loading in
  `LinkNoServer` or `LinkFailed`; a message tied to a state goes with it.
