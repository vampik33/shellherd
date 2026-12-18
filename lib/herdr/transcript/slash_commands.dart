/// The composer's slash commands come from one SSH exec (`slashCommandsCommand`)
/// that prints the frontmatter of
/// Claude Code's command and skill files and the plugin and settings JSON; Dart
/// decides which plugins count. A plugin's components go under the `name` of
/// its `.claude-plugin/plugin.json`, else of its entry; the manifest can name
/// its commands (`commands`: paths, or a map of names to a `source` file or
/// inline `content`, which replace `commands/`) and more skill folders
/// (`skills`, `.` its root, which add to `skills/`); those take a second SSH
/// exec (`claudePluginPathsCommand`), which reads each only where it lies in
/// the plugin with links resolved, as Claude Code requires (Codex checks its
/// manifest's roots by their text only, and so does the app). Not read: the
/// components a marketplace entry adds, and a plugin root that is one skill
/// without a `skills` key. Claude Code's own commands are a fixed list there,
/// without the ones that open a picker in the terminal. For Codex,
/// `codexSkillsCommand` prints the frontmatter of the `SKILL.md` files Codex
/// lists: in CODEX_HOME's `skills` (its own in `.system`), `~/.agents/skills`,
/// the project's `.agents/skills` and `.codex/skills` from the pane's folder up
/// to the git root (a `.git` file, or a `.git` folder with `HEAD`), and
/// installed plugins' (`plugins/cache/<marketplace>/<plugin>/<version>`, the
/// active version `local` or the highest); a skill goes in as `$name`, a
/// plugin's as `$plugin:name` after its manifest's name. Dart reads
/// CODEX_HOME's `config.toml` (the `toml` package) and over it, the nearest
/// last, each `.codex/config.toml` from the pane's folder up to the project
/// root whose folder the user config trusts (`[projects."<path>"] trust_level`:
/// the folder with links resolved, as it is, then the root, then a worktree's
/// main checkout, once its git folder names the worktree back, as Codex
/// checks). A plugin counts only with `[plugins."<plugin>@<marketplace>"]
/// enabled = true`, and `[skills.bundled]` turns Codex's own skills off;
/// `[[skills.config]]` (by name or `SKILL.md` path, the later over the earlier)
/// counts only in CODEX_HOME's, as in Codex. A rule's path matches after `./`,
/// `..` and `//` are taken out; a rule path that is a link is not resolved. A
/// plugin manifest's own `skills` roots replace `skills/` and take a second SSH
/// exec (`codexPluginRootsCommand`). Each skills folder is read as Codex reads
/// it: 7 levels deep, following folder links, but not into hidden folders below
/// it nor to a `SKILL.md` that is a link. An untrusted project's skills still
/// count. Not read: custom `project_root_markers`, the system config, remote
/// plugins. Codex 0.171 has no custom prompts (`/prompts:` is gone); `/new` in
/// a git repository and a bare `/review` open a picker, and a command Codex
/// does not know stays in its composer, in front of the next message.
///
/// OpenCode's menu is its own list (`openCodeCommandsCommand`): its
/// built-ins, its plugins', MCP prompts and the commands of its config
/// files and `command` folders, then the TUI's own that run from the chat
/// (`openCodeBuiltInSlashCommands`). It is read once per folder and link,
/// as each read starts an OpenCode server (about 5 s, with the user's MCP
/// servers, on a database of its own); a list that may lack commands still
/// loading is read again a minute later.
/// OpenCode 2.5.1 runs one of its own commands only with a space after the
/// name: alone, its prompt's list of commands takes the Enter and only
/// completes it. The menu puts the name with a space in the composer, and
/// the pane screen adds the space to one typed alone. Skills are left out:
/// typed as `@name`, OpenCode takes them as text and attaches none.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:isolate';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:toml/toml.dart';
// The parser's events, which package:yaml does not export: see
// [yamlHasCollectionKey].
// ignore: implementation_imports
import 'package:yaml/src/event.dart';
// ignore: implementation_imports
import 'package:yaml/src/parser.dart';
import 'package:yaml/yaml.dart';

import '../../ssh/ssh_exec.dart';
import '../agent_kind.dart';
import 'chat_items.dart';
import 'opencode_session.dart';
import 'transcript_command.dart';

/// A slash command that Claude Code or Codex takes, or a Codex skill, for
/// the composer's menu.
@immutable
class SlashCommand {
  const SlashCommand(
    this.name, {
    this.description = '',
    this.argumentHint = '',
    this.sign = '/',
  });

  /// Without the slash, such as `compact` or `codex:review`.
  final String name;

  /// One line; empty where the command has none.
  final String description;

  /// What the command takes after its name, such as `[instructions]`.
  final String argumentHint;

  /// What it is typed after: `/`, or `$` for a Codex skill.
  final String sign;

  /// As it is typed, such as `/compact` or `$imagegen`.
  String get typed => '$sign$name';

  @override
  bool operator ==(Object other) =>
      other is SlashCommand &&
      other.name == name &&
      other.description == description &&
      other.argumentHint == argumentHint &&
      other.sign == sign;

  @override
  int get hashCode => Object.hash(name, description, argumentHint, sign);

  @override
  String toString() => 'SlashCommand($typed, $argumentHint, $description)';
}

/// Claude Code's own commands that run from the chat: each sends a prompt
/// or prints text into the transcript. Commands that open a picker or a
/// panel in the terminal, such as `/model` or `/resume`, are left out:
/// the chat cannot show it.
const builtInSlashCommands = [
  SlashCommand('clear', description: 'Start a new session with empty context'),
  SlashCommand(
    'compact',
    description: 'Free up context by summarizing the conversation so far',
    argumentHint: '[instructions]',
  ),
  SlashCommand('context', description: 'Show what fills the context'),
  SlashCommand(
    'init',
    description: 'Initialize a new CLAUDE.md file with codebase documentation',
  ),
  SlashCommand('review', description: 'Review a pull request'),
  SlashCommand(
    'security-review',
    description: 'Complete a security review of the pending changes',
  ),
];

/// Codex's own commands that run from the chat, as text pasted into its
/// composer. Left out: those that open a picker or a panel, `/review`
/// without instructions among them and `/new` in a git repository (where
/// to run; `/clear` asks nothing), and those that change a mode the chat
/// cannot show, such as `/goal`, `/plan` and `/side`.
const codexBuiltInSlashCommands = [
  SlashCommand('clear', description: 'Clear the terminal and start a new chat'),
  SlashCommand(
    'compact',
    description: 'Summarize the conversation to free up context',
  ),
  SlashCommand(
    'init',
    description: 'Create an AGENTS.md file with instructions for Codex',
  ),
  SlashCommand(
    'review',
    description: 'Review the current changes as you instruct',
    argumentHint: '<instructions>',
  ),
];

/// OpenCode's own commands (its TUI's, OpenCode 2.5.1) that run from the
/// chat, as text pasted into its prompt. Left out: those that open a
/// picker or a dialog, `/btw`, whose answer stays in an overlay until Esc
/// on the computer, `/undo` and `/redo`, which put the prompt undone back
/// in OpenCode's prompt, before the next message, and `/exit`.
const openCodeBuiltInSlashCommands = [
  SlashCommand('compact', description: 'Compact the session'),
  SlashCommand('new', description: 'Start a new session'),
  SlashCommand(
    'rename',
    description: 'Rename the session',
    argumentHint: '<title>',
  ),
];

/// The built-in commands of [agent] for the menu.
List<SlashCommand> builtInSlashCommandsOf(AgentKind agent) => switch (agent) {
  AgentKind.claude => builtInSlashCommands,
  AgentKind.codex => codexBuiltInSlashCommands,
  AgentKind.opencode => openCodeBuiltInSlashCommands,
};

/// Finds what [agent] offers in the directory cwd on the remote host, in
/// the menu's order: Claude Code's custom commands, skills and plugin
/// commands, Codex's skills, or OpenCode's commands.
typedef SlashCommandLookup = Future<List<SlashCommand>> Function(
  AgentKind agent,
  String? cwd,
);

/// Marks each record of [slashCommandsCommand]'s output: the kind and the
/// path follow. Lines before the first come from the shell's startup
/// files.
const slashMarker = 'shellherd-slash ';

/// Marks each line of a record's content.
const _contentMark = '| ';

/// The longest output that is read; the rest is dropped.
const maxSlashOutput = 1024 * 1024;

/// Names Claude Code takes: no space, no slash. Plugin commands have the
/// plugin's name and a colon in front.
final slashCommandName = RegExp(r'^[A-Za-z0-9_][A-Za-z0-9_.:-]{0,99}$');

/// Prints, as records of [slashMarker], the kind and the path, then the
/// content with each line after `| `:
///
/// - `user-settings`, `project-settings`, `local-settings`: the
///   settings files that enable plugins, whole;
/// - `plugins`: `plugins/installed_plugins.json`, whole;
/// - `plugin-manifest`: a plugin's `.claude-plugin/plugin.json`, at most
///   64 KiB;
/// - `user-command`, `user-skill`, `project-command`, `project-skill`,
///   `plugin`: the frontmatter of a command (`commands/**/*.md`) or a
///   skill (`skills/*/SKILL.md`).
///
/// The config directory is CLAUDE_CONFIG_DIR or `~/.claude`. Project
/// commands and skills are in `.claude` of [cwd] and of each directory
/// above it, up to the home directory; project settings only in [cwd].
/// Plugin files are those under each `installPath` of
/// `installed_plugins.json`; which of them count is for
/// [parseSlashCommands] to decide. The paths a plugin's manifest names are
/// for [claudePluginPathsCommand].
///
/// [cwd] goes in only when it is absolute and has no backslash or control
/// character, which fish would read inside single quotes. Through `sh`,
/// because the login shell can be fish.
String slashCommandsCommand(String? cwd) {
  final inner = [
    'd="$claudeConfigDir"',
    'cwd=\$1',
    ..._record,
    ..._emitFile,
    ..._emitMd,
    ..._walkPlugin,
    'emit_commands() {',
    '  [ -d "\$2" ] || return 0',
    // From "$2/.", so that each path has "/./" where the name starts.
    '  if [ "\$1" = plugin ]; then',
    '    c=0; walk_plugin "\$2/." 0',
    '  else',
    // A name with a newline would reach the read below in parts.
    "    find -L \"\$2/.\" -maxdepth 3 -type f -name '*.md' ! -path \"*\$nl*\"",
    '  fi 2>/dev/null |',
    '    head -n 200 | while IFS= read -r f; do emit_md "\$1" "\$f"; done',
    '}',
    'emit_skills() {',
    '  for f in "\$2"/*/SKILL.md; do emit_md "\$1" "\$f"; done',
    '}',
    // Settings and plugins first: a read cut at the cap loses the
    // project's commands of the farthest directories, not the plugins.
    'emit_file user-settings "\$d/settings.json"',
    'if [ -n "\$cwd" ] && [ -d "\$cwd" ]; then',
    '  emit_file project-settings "\$cwd/.claude/settings.json"',
    '  emit_file local-settings "\$cwd/.claude/settings.local.json"',
    'fi',
    'i="\$d/plugins/installed_plugins.json"',
    'if [ -r "\$i" ]; then',
    '  emit_file plugins "\$i"',
    "  head -c 262144 -- \"\$i\" | awk -F'\"' '{",
    '    for (k = 1; k < NF; k++) if (\$k == "installPath") print \$(k + 2)',
    "  }' | head -n 100 | while IFS= read -r ip; do",
    '    emit_file plugin-manifest "\$ip/.claude-plugin/plugin.json" 65536',
    '    emit_commands plugin "\$ip/commands"',
    '    emit_skills plugin "\$ip/skills"',
    '  done',
    'fi',
    'emit_commands user-command "\$d/commands"',
    'emit_skills user-skill "\$d/skills"',
    'if [ -n "\$cwd" ] && [ -d "\$cwd" ]; then',
    '  p=\$cwd',
    '  while [ "\$p" != "\$HOME" ] && [ "\$p" != . ]; do',
    '    emit_commands project-command "\$p/.claude/commands"',
    '    emit_skills project-skill "\$p/.claude/skills"',
    '    [ "\$p" = / ] && break',
    '    p=\$(dirname -- "\$p")',
    '  done',
    'fi',
    'exit 0',
  ].join('\n');
  return _shWithCwd(inner, cwd);
}

/// A path that a plugin's manifest names, for [claudePluginPathsCommand]:
/// `c` for a command file or directory, `s` for a skills directory, `f`
/// for the file of a command of its map; the plugin's directory, and the
/// path.
typedef PluginPath = (String kind, String root, String path);

/// The paths that the manifests of the plugins counting in [output] of
/// [slashCommandsCommand] for [cwd] name: their commands (`commands`, a
/// path or a list of them), the skills directories they add to `skills/`
/// (`skills`, `.` the plugin's own), and the files of the commands of a
/// `commands` map. At most 100, each in the plugin, as [_inPlugin] takes
/// it.
List<PluginPath> claudePluginPaths(String output, {String? cwd}) {
  final records = _records(output);
  return {
    for (final MapEntry(key: dir, value: (:plugin, :manifest)) in _manifests(
      records,
      _countingPlugins(records, cwd),
    ).entries) ...[
      for (final c in manifest.commands) ('c', dir, c),
      for (final s in manifest.skills) ('s', dir, s),
      for (final c in manifest.mapped)
        if (c.source case final s?
            when slashCommandName.hasMatch('$plugin:${c.name}'))
          ('f', dir, s),
    ],
  }.take(100).toList();
}

/// Prints, as records of [slashMarker], what [paths] of
/// [claudePluginPaths] hold, which [slashCommandsCommand] does not read:
///
/// - `plugin-command`: for a directory, each command file in it, as a
///   plugin's `commands/` is read; for a `.md` file, the file, with "/./"
///   before its name;
/// - `plugin-skill`: the `SKILL.md` of a skills directory, or of each
///   directory in it, at most 200;
/// - `plugin-source`: the file of a command of a manifest's map.
///
/// Each with its frontmatter, as [_emitMd] prints it, and only where it
/// lies in its plugin's directory with links resolved, as Claude Code
/// takes a manifest's paths: the path, each `SKILL.md` of a skills
/// directory, and in a directory of commands, which links the walk does
/// not follow. Where `realpath` is missing, a file that is a link is left
/// out. A path that [_quotable] does not take, or of another kind, is left
/// out.
String claudePluginPathsCommand(List<PluginPath> paths) {
  final inner = [
    ..._record,
    ..._emitMd,
    ..._walkPlugin,
    'unset CDPATH',
    // Sets t to the file or directory $1 with links resolved, every byte
    // kept: the x after the newline of pwd or realpath keeps command
    // substitution from taking trailing newlines of the name off. Fails
    // for one with a newline in it, or where it cannot tell. busybox's
    // realpath takes no --: ./ keeps a name that starts with - an operand.
    'real_of() {',
    '  if [ -d "\$1" ]; then t=\$(cd -P -- "\$1" 2>/dev/null && pwd && echo x) || return 1',
    '  elif [ -L "\$1" ]; then t=\$(case \$1 in (-*) set -- "./\$1" ;; esac; realpath "\$1" 2>/dev/null && echo x) || return 1',
    '  else t=\$(cd -P -- "\${1%/*}" 2>/dev/null && pwd && echo x) || return 1',
    '  fi',
    '  t=\${t%x}; t=\${t%"\$nl"}',
    '  [ -d "\$1" ] || [ -L "\$1" ] || t=\$t/\${1##*/}',
    '  case \$t in *"\$nl"*) return 1 ;; esac',
    '}',
    // $2 lies in $1, the plugin's directory with links resolved.
    'inside() {',
    '  real_of "\$2" || return 1',
    '  case \$t in "\$1" | "\$1"/*) return 0 ;; esac',
    '  return 1',
    '}',
    'emit_command_path() {',
    '  inside "\$1" "\$2" || return 0',
    '  if [ -d "\$2" ]; then',
    '    c=0; walk_plugin "\$2/." 0 2>/dev/null |',
    '      head -n 200 | while IFS= read -r f; do emit_md plugin-command "\$f"; done',
    '  else',
    '    case \$2 in *.md) emit_md plugin-command "\${2%/*}/./\${2##*/}" ;; esac',
    '  fi',
    '}',
    'emit_skill_root() {',
    '  inside "\$1" "\$2" || return 0',
    '  if [ -f "\$2/SKILL.md" ]; then',
    '    inside "\$1" "\$2/SKILL.md" && emit_md plugin-skill "\$2/SKILL.md"',
    '    return',
    '  fi',
    '  n=0',
    '  for f in "\$2"/*/SKILL.md; do',
    '    n=\$((n + 1)); [ "\$n" -le 200 ] || return',
    '    inside "\$1" "\$f" && emit_md plugin-skill "\$f"',
    '  done',
    '}',
    'while [ \$# -ge 3 ]; do',
    '  if real_of "\$2" && r=\$t && [ -n "\$r" ]; then',
    '    case \$1 in',
    '      c) emit_command_path "\$r" "\$3" ;;',
    '      s) emit_skill_root "\$r" "\$3" ;;',
    '      f) inside "\$r" "\$3" && emit_md plugin-source "\$3" ;;',
    '    esac',
    '  fi',
    '  shift 3',
    'done',
    'exit 0',
  ].join('\n');
  final args = [
    for (final (kind, root, path) in paths)
      if (const {'c', 's', 'f'}.contains(kind) &&
          _quotable(root) &&
          _quotable(path))
        ' ${shQuote(kind)} ${shQuote(root)} ${shQuote(path)}',
  ];
  return 'sh -c ${shQuote(inner)} sh${args.join()}';
}

/// Defines `walk_plugin`, which prints the command files of directory $1
/// of a plugin, $2 levels below its `commands/`, as Claude Code reads
/// them: a directory with a SKILL.md, in any case, gives only that, and
/// nothing below it. Links are not followed, as in Claude Code, which also
/// keeps a link to a directory above from looping. Builtins only, so no
/// process per directory, and the paths go out as it finds them, so that
/// the cap stops it; it stops itself once c, the paths it printed, is 200,
/// as the cap, so that it reads no more directories then. A variable is
/// global in sh: e is not used after the walk returns. Needs [_record].
const _walkPlugin = [
  // A name with a newline would reach the reader in parts: none goes out.
  'put_path() {',
  '  case \$1 in *"\$nl"*) return ;; esac',
  '  printf %s "\$1"; echo; c=\$((c + 1))',
  '}',
  'walk_plugin() {',
  '  for e in "\$1"/[Ss][Kk][Ii][Ll][Ll].[Mm][Dd]; do',
  '    [ -f "\$e" ] && [ ! -L "\$e" ] && { put_path "\$e"; return; }',
  '  done',
  '  for e in "\$1"/* "\$1"/.[!.]* "\$1"/..?*; do',
  '    [ "\$c" -lt 200 ] || return',
  '    if [ -L "\$e" ]; then :',
  '    elif [ -d "\$e" ]; then',
  '      [ "\$2" -lt 2 ] && walk_plugin "\$e" \$((\$2 + 1))',
  '    else',
  '      case \$e in *.md) [ -f "\$e" ] && put_path "\$e" ;; esac',
  '    fi',
  '  done',
  '}',
];

/// Defines `rec`, which prints the line that starts a record of kind $1
/// for the path $2. A path with a newline would start another record after
/// it: for one, it prints nothing and fails. Through `printf %s`: dash's
/// echo turns a backslash and an n in its argument into a newline.
const _record = [
  "nl='",
  "'",
  'rec() {',
  '  case \$2 in *"\$nl"*) return 1 ;; esac',
  '  printf %s "$slashMarker\$1 \$2"; echo',
  '}',
];

/// Prints a record of kind $1 for the file $2 with its frontmatter, at most
/// 80 lines of its first 16 KiB; nothing for a file it cannot read. Needs
/// [_record].
const _emitMd = [
  'emit_md() {',
  '  [ -f "\$2" ] && [ -r "\$2" ] || return 0',
  '  rec "\$1" "\$2" || return 0',
  "  head -c 16384 -- \"\$2\" | awk 'NR == 1 && !/^---[[:space:]]*\$/ { exit }",
  '    NR > 1 && /^---[[:space:]]*\$/ { exit }',
  "    NR > 1 && NR <= 80 { print \"$_contentMark\" \$0 }'",
  '}',
];

/// Prints a record of kind $1 for the file $2 with its content, at most $3
/// bytes, by default 256 KiB; nothing for a file it cannot read. Needs
/// [_record].
const _emitFile = [
  'emit_file() {',
  '  [ -f "\$2" ] && [ -r "\$2" ] || return 0',
  '  rec "\$1" "\$2" || return 0',
  "  head -c \"\${3:-262144}\" -- \"\$2\" | sed 's/^/$_contentMark/'",
  '  echo',
  '}',
];

/// Prints a `$slashMarker<kind> <path>` record for each `SKILL.md` Codex
/// reads, with its frontmatter, then a `real` one with its path with links
/// resolved: `emit_skills <kind> <dir>`, as Codex scans a skills
/// directory: in it and its subdirectories down to 6 levels, following
/// directory links, but not into hidden directories below it nor to a
/// `SKILL.md` that is a link; at most 200 files, links not counted. Needs
/// [_record].
const _emitSkills = [
  ..._emitMd,
  'emit_skill() {',
  '  [ -f "\$2" ] && [ -r "\$2" ] || return 0',
  '  emit_md "\$1" "\$2"',
  // No --, which busybox's realpath takes as a name: $2 comes from find,
  // which takes no start path that starts with -.
  '  rp=\$(realpath "\$2" 2>/dev/null) && rec real "\$rp"',
  '}',
  'emit_skills() {',
  '  [ -d "\$2" ] || return 0',
  '  ns=0',
  // A name with a newline would reach the read below in parts.
  '  find -L "\$2" -mindepth 1 -maxdepth 7 -type d -name ".*" -prune -o -type f -name SKILL.md ! -path "*\$nl*" -print 2>/dev/null |',
  '    while IFS= read -r f; do',
  '      [ -L "\$f" ] && continue',
  '      ns=\$((ns + 1)); [ "\$ns" -le 200 ] || break',
  '      emit_skill "\$1" "\$f"',
  '    done',
  '}',
];

/// Prints, as records of [slashMarker], what Codex needs to list its
/// skills:
///
/// - `codex-config`: CODEX_HOME's `config.toml`, whole;
/// - `codex-project-root`: the root of [cwd]'s project, the nearest
///   directory with a `.git` file or a `.git` directory with `HEAD`,
///   else [cwd], then `real`, and `codex-repo-root`: where it is a git
///   worktree that its git directory names back, the main checkout, as
///   Codex checks it;
/// - `codex-project-config`: each `.codex/config.toml` from [cwd] up to
///   that root, nearest first, but CODEX_HOME's own, then `real`: its
///   directory's (the one with `.codex`) with links resolved;
/// - `codex-skill`: the frontmatter of each `SKILL.md` Codex finds,
///   nearest first: in `.agents/skills` and `.codex/skills` of [cwd]
///   and of each directory above it up to the root of its git repository
///   (outside one, of [cwd] only), then in `skills` of CODEX_HOME
///   (`~/.codex`) and in `~/.agents/skills`;
/// - `codex-system-skill`: Codex's own, in `skills/.system` of
///   CODEX_HOME;
/// - `codex-plugin`: each installed plugin version,
///   `plugins/cache/<marketplace>/<plugin>/<version>`, then its
///   `codex-plugin-manifest`s (`plugin.json` in `.codex-plugin`,
///   `.claude-plugin` or `.cursor-plugin`, whole) and its
///   `codex-plugin-skill`s, in `skills` and in the commands Codex
///   turned into skills on install;
/// - `real`: after each skill, its path with links resolved.
///
/// Skills are read as [_emitSkills] says, of at most 100 versions of the
/// plugins that a `config.toml` names. Which plugins and skills count is
/// for [parseCodexSkills] to decide; the skills of a plugin's own roots
/// are for [codexPluginRootsCommand]. [cwd] as for [slashCommandsCommand].
String codexSkillsCommand(String? cwd) {
  final inner = [
    'd="$codexHome"',
    'cwd=\$1',
    // The project's config files, for the plugin check below.
    'set --',
    ..._record,
    ..._emitFile,
    ..._emitSkills,
    'real() { (cd -P -- "\$1" 2>/dev/null && pwd); }',
    // A git metadata file, whole, as Codex reads one: a file of at most
    // 64 KiB that is no link.
    'meta() { [ -f "\$1" ] && [ ! -L "\$1" ] && [ "\$(wc -c < "\$1")" -le 65536 ] && cat -- "\$1"; }',
    // The git directory that the .git file in $1 names.
    'gitdir_of() {',
    '  x=\$(meta "\$1/.git" | sed -n "s/^gitdir: *//p" | head -n 1)',
    '  case \$x in "" | /*) ;; *) x=\$1/\$x ;; esac',
    '  printf %s "\$x"',
    '}',
    'emit_file codex-config "\$d/config.toml"',
    'if [ -n "\$cwd" ] && [ -d "\$cwd" ]; then',
    // As Codex: a .git directory without HEAD is no root.
    '  r=\$cwd',
    '  until [ -e "\$r/.git" ] && { [ ! -d "\$r/.git" ] || [ -e "\$r/.git/HEAD" ]; }; do',
    '    [ "\$r" = / ] && { r=\$cwd; break; }',
    '    r=\$(dirname -- "\$r")',
    '  done',
    '  rec codex-project-root "\$r"',
    '  rp=\$(real "\$r") && rec real "\$rp"',
    // A worktree's .git names its git directory, worktrees/<name> in the
    // main checkout's .git, which must name this .git back and have the
    // main checkout's .git as its commondir, as Codex checks.
    '  g=\$(gitdir_of "\$r") w=',
    '  [ -n "\$g" ] && [ -d "\$g" ] && [ ! -L "\$g" ] && gc=\$(real "\$g") && w=\${gc%/*}',
    '  if [ "\${w##*/}" = worktrees ]; then',
    '    cm=\${w%/*}; cm=\${cm:-/}; m=\${cm%/*}; m=\${m:-/}',
    '    b=\$(meta "\$gc/gitdir"); case \$b in "" | /*) ;; *) b=\$gc/\$b ;; esac',
    '    c=\$(meta "\$gc/commondir"); case \$c in "" | /*) ;; *) c=\$gc/\$c ;; esac',
    '    mg=\$m/.git; [ -d "\$mg" ] || mg=\$(gitdir_of "\$m")',
    '    if [ -n "\$b" ] && [ "\${b##*/}" = .git ] && [ -n "\$rp" ] &&',
    '      [ "\$(real "\${b%/*}/")" = "\$rp" ] && [ -n "\$c" ] &&',
    '      [ "\$(real "\$c")" = "\$cm" ] && [ -n "\$mg" ] &&',
    '      [ "\$(real "\$mg")" = "\$cm" ]; then',
    '      rec codex-repo-root "\$m"',
    '    fi',
    '  fi',
    '  home=\$(real "\$d")',
    '  p=\$cwd',
    '  while :; do',
    '    c=\$p/.codex/config.toml',
    '    if [ -f "\$c" ] && [ -r "\$c" ] && [ "\$(real "\$p/.codex")" != "\$home" ]; then',
    '      emit_file codex-project-config "\$c"',
    '      rp=\$(real "\$p") && rec real "\$rp"',
    '      set -- "\$@" "\$c"',
    '    fi',
    '    emit_skills codex-skill "\$p/.agents/skills"',
    '    emit_skills codex-skill "\$p/.codex/skills"',
    '    if [ "\$p" = "\$r" ] || [ "\$p" = / ]; then break; fi',
    '    p=\$(dirname -- "\$p")',
    '  done',
    'fi',
    'emit_skills codex-skill "\$d/skills"',
    'emit_skills codex-system-skill "\$d/skills/.system"',
    'emit_skills codex-skill "\$HOME/.agents/skills"',
    'n=0',
    'for v in "\$d"/plugins/cache/*/*/*; do',
    '  [ -d "\$v" ] || continue',
    // Only a plugin that a config.toml names can count.
    '  k=\${v%/*}; pl=\${k##*/}; k=\${k%/*}; k="\$pl@\${k##*/}"',
    '  grep -qF -- "\$k" "\$d/config.toml" "\$@" 2>/dev/null || continue',
    '  n=\$((n + 1))',
    '  [ "\$n" -le 100 ] || break',
    '  rec codex-plugin "\$v" || continue',
    '  for m in .codex-plugin .claude-plugin .cursor-plugin; do',
    '    emit_file codex-plugin-manifest "\$v/\$m/plugin.json"',
    '  done',
    '  emit_skills codex-plugin-skill "\$v/skills"',
    '  emit_skills codex-plugin-skill "\$v/.codex-plugin/migrated-command-skills"',
    'done',
    'exit 0',
  ].join('\n');
  return _shWithCwd(inner, cwd);
}

/// Prints the `codex-plugin-skill`s, as [_emitSkills] reads them, of each
/// directory of [roots]: those of [codexPluginRoots], which
/// [codexSkillsCommand] does not read. A root that [_quotable] does not
/// take is left out.
String codexPluginRootsCommand(List<String> roots) {
  final inner = [
    ..._record,
    ..._emitSkills,
    'for r; do emit_skills codex-plugin-skill "\$r"; done',
    'exit 0',
  ].join('\n');
  final args = [
    for (final r in roots)
      if (_quotable(r)) ' ${shQuote(r)}',
  ];
  return 'sh -c ${shQuote(inner)} sh${args.join()}';
}

/// The skill directories that the manifests of the plugins counting in
/// [output] of [codexSkillsCommand] name, other than `skills` and their
/// migrated commands, which it has read: for [codexPluginRootsCommand].
/// At most 50, and none that [_quotable] does not take.
List<String> codexPluginRoots(String output) {
  final records = _records(output);
  final config = _CodexConfig.of(records);
  return {
    for (final MapEntry(key: dir, :value) in _activePlugins(
      records,
      config.plugins,
    ).entries)
      for (final root in value.roots)
        if (root != p.posix.normalize('$dir/skills') &&
            root != p.posix.normalize('$dir/$_migratedCommands') &&
            _quotable(root))
          root,
  }.take(50).toList();
}

/// Where Codex puts the skills it makes of a plugin's commands on install.
const _migratedCommands = '.codex-plugin/migrated-command-skills';

/// The skills in [output] of [codexSkillsCommand] that Codex offers, by
/// name, typed after `$`. As in Codex:
///
/// - a skill needs a description, and one without a name is named by its
///   directory; the first of each name counts;
/// - Codex's own skills count unless `[skills.bundled] enabled = false`;
/// - a plugin counts when `[plugins."<plugin>@<marketplace>"]` says
///   `enabled = true`, in its active version (`local`, else the
///   highest); its skills are `<plugin>:<skill>`, after the name in its
///   manifest, and only those under the `skills` roots its manifest
///   names (else `skills`) or in its migrated commands;
/// - each `[[skills.config]]` turns the skills of its `name`, or of its
///   `path` to a `SKILL.md`, on or off, the later over the earlier;
///   paths match after `.`, `..` and repeated slashes are taken out,
///   without resolving links in the rule's path.
///
/// Only CODEX_HOME's `config.toml` is read; where it does not parse,
/// nothing is turned off and no plugin counts. A name that could not be
/// typed, with a space say, is left out.
List<SlashCommand> parseCodexSkills(String output) {
  final records = _records(output);
  final config = _CodexConfig.of(records);
  final plugins = _activePlugins(records, config.plugins);
  final first = <String, SlashCommand>{};
  for (final (i, r) in records.indexed) {
    final String? namespace;
    switch (r.kind) {
      case 'codex-skill':
        namespace = null;
      case 'codex-system-skill' when config.bundled:
        namespace = null;
      case 'codex-plugin-skill':
        final path = p.posix.normalize(r.path);
        final root = plugins.keys.where((d) => path.startsWith('$d/'));
        if (root.isEmpty) continue;
        final plugin = plugins[root.first]!;
        if (!plugin.roots.any((d) => path.startsWith('$d/'))) continue;
        namespace = plugin.namespace;
      default:
        continue;
    }
    final parts = r.path.split('/');
    if (parts.length < 2 || parts.last != 'SKILL.md') continue;
    final front = parseFrontmatter(r.content);
    final description = _oneLine(front['description'] ?? '', 300);
    if (description.isEmpty) continue;
    final named = front['name']?.trim() ?? '';
    final own = named.isEmpty ? parts[parts.length - 2] : named;
    final name = namespace == null ? own : '$namespace:$own';
    if (!slashCommandName.hasMatch(name)) continue;
    final next = i + 1 < records.length ? records[i + 1] : null;
    final real = next?.kind == 'real' ? next!.path : null;
    if (!config.enabled(name, r.path, real)) continue;
    first.putIfAbsent(
      name,
      () => SlashCommand(name, description: description, sign: r'$'),
    );
  }
  return first.values.toList()..sort((a, b) => a.name.compareTo(b.name));
}

/// One `[[skills.config]]` entry: a name or a path, and whether it turns
/// the skills on.
typedef _SkillRule = ({String? name, String? path, bool enabled});

/// What CODEX_HOME's `config.toml` says about skills and plugins.
class _CodexConfig {
  const _CodexConfig({
    this.bundled = true,
    this.rules = const [],
    this.plugins = const {},
  });

  /// Reads the `codex-config` record of [records], and over it the
  /// `codex-project-config`s of trusted projects (see [_projectLayers]),
  /// the nearest last; `[[skills.config]]` only from the first, as Codex
  /// reads them. As Codex, it keeps none of `[skills]` where a value there
  /// has the wrong type.
  factory _CodexConfig.of(List<_Record> records) {
    final record = records.where((r) => r.kind == 'codex-config').firstOrNull;
    final user = record == null ? null : _toml(record.content);
    if (record == null || user == null) return const _CodexConfig();
    final doc = {...user};
    for (final layer in _projectLayers(records, user).reversed) {
      _mergeToml(doc, layer);
    }
    final plugins = <String>{
      if (doc['plugins'] case final Map<String, dynamic> m)
        for (final MapEntry(:key, :value) in m.entries)
          if (value case {'enabled': true}) key,
    };
    final dir = _dirname(record.path);
    return _CodexConfig(
      bundled: _skillsConfig(doc['skills'], dir)?.bundled ?? true,
      rules: _skillsConfig(user['skills'], dir)?.rules ?? const [],
      plugins: plugins,
    );
  }

  /// Codex's own skills count.
  final bool bundled;

  /// The `[[skills.config]]` entries in order.
  final List<_SkillRule> rules;

  /// The plugins that are on, as `<plugin>@<marketplace>`.
  final Set<String> plugins;

  /// The skill [name] at [path], or [real] with links resolved, counts:
  /// the last entry of its name or path decides.
  bool enabled(String name, String path, String? real) {
    final at = p.posix.normalize(path);
    final realAt = real == null ? null : p.posix.normalize(real);
    var on = true;
    for (final r in rules) {
      final hit = r.name != null
          ? r.name == name
          : r.path == at || r.path == realAt;
      if (hit) on = r.enabled;
    }
    return on;
  }
}

/// [text] as TOML, or null where it does not parse.
Map<String, dynamic>? _toml(String text) {
  try {
    return TomlDocument.parse(text).toMap();
  } on Object {
    return null;
  }
}

/// [over] merged into [base] as Codex merges its config layers: table by
/// table, any other value replacing the one before. Changes no table of
/// [base] in place.
void _mergeToml(Map<String, dynamic> base, Map<String, dynamic> over) {
  for (final MapEntry(:key, :value) in over.entries) {
    if ((base[key], value) case (
      final Map<String, dynamic> old,
      final Map<String, dynamic> table,
    )) {
      _mergeToml(base[key] = {...old}, table);
    } else {
      base[key] = value;
    }
  }
}

/// The `codex-project-config`s of [records] that parse, nearest first,
/// of the projects that [user]'s `[projects."<path>"]` trusts, as Codex
/// looks them up: by the directory with `.codex`, with links resolved
/// and as it is, then by the project's root, then by the main checkout of
/// a worktree; the first with a `trust_level` decides.
List<Map<String, dynamic>> _projectLayers(
  List<_Record> records,
  Map<String, dynamic> user,
) {
  final projects = switch (user['projects']) {
    final Map<String, dynamic> m => m,
    _ => const <String, dynamic>{},
  };
  String? realOf(int i) =>
      i + 1 < records.length && records[i + 1].kind == 'real'
      ? records[i + 1].path
      : null;
  final root = records.indexWhere((r) => r.kind == 'codex-project-root');
  final rootKeys = [
    if (root >= 0) ...[?realOf(root), records[root].path],
    for (final r in records)
      if (r.kind == 'codex-repo-root') r.path,
  ];
  String? trustOf(List<String> keys) {
    for (final key in keys) {
      if (projects[key] case {'trust_level': final String level}) return level;
    }
    return null;
  }

  return [
    for (final (i, r) in records.indexed)
      if (r.kind == 'codex-project-config' &&
          trustOf([?realOf(i), _dirname(_dirname(r.path)), ...rootKeys]) ==
              'trusted')
        ?_toml(r.content),
  ];
}

/// `[skills]` of a config in [dir], or null where a value has the wrong
/// type, as Codex reads it. A relative `path` is from [dir]; paths are
/// kept normalized by text (Codex resolves them on disk).
({bool bundled, List<_SkillRule> rules})? _skillsConfig(
  Object? value,
  String dir,
) {
  if (value == null) return (bundled: true, rules: const []);
  if (value is! Map<String, dynamic>) return null;
  var bundled = true;
  switch (value['bundled']) {
    case null:
      break;
    case {'enabled': final bool on}:
      bundled = on;
    case final Map<String, dynamic> m when !m.containsKey('enabled'):
      break;
    default:
      return null;
  }
  if (value['include_instructions'] case final v? when v is! bool) {
    return null;
  }
  if (value['max_context_tokens'] case final v? when v is! int || v <= 0) {
    return null;
  }
  final rules = <_SkillRule>[];
  switch (value['config']) {
    case null:
      break;
    case final List<dynamic> entries:
      for (final entry in entries) {
        if (entry is! Map<String, dynamic>) return null;
        final enabled = entry['enabled'];
        final name = entry['name'];
        final path = entry['path'];
        if (enabled is! bool) return null;
        if (name != null && name is! String) return null;
        if (path != null && path is! String) return null;
        // Codex ignores an entry with both, with neither, or with an
        // empty name.
        if ((name == null) == (path == null)) continue;
        if (name is String) {
          if (name.trim().isEmpty) continue;
          rules.add((name: name.trim(), path: null, enabled: enabled));
        } else {
          final at = p.posix.normalize(p.posix.join(dir, path as String));
          rules.add((name: null, path: at, enabled: enabled));
        }
      }
    default:
      return null;
  }
  return (bundled: bundled, rules: rules);
}

/// A version directory Codex takes: only ASCII letters, digits and `.`,
/// `+`, `_`, `-`, and not `.` or `..`.
final _pluginVersion = RegExp(r'^[A-Za-z0-9.+_-]+$');

/// The active version of each plugin of [records] that [enabled] names,
/// in `plugins/cache` beside the `codex-config`, as its directory
/// (normalized), the namespace of its skills (the name in its first
/// manifest, else the plugin's own) and the directories its skills count
/// in (see [_pluginSkillRoots]). The active version is `local` where
/// there is one, else the highest, as Codex picks it.
Map<String, ({String namespace, List<String> roots})> _activePlugins(
  List<_Record> records,
  Set<String> enabled,
) {
  final config = records.where((r) => r.kind == 'codex-config').firstOrNull;
  if (config == null) return {};
  final cache = p.posix.normalize('${_dirname(config.path)}/plugins/cache');
  final versions = <String, List<(String, String)>>{};
  for (final r in records.where((r) => r.kind == 'codex-plugin')) {
    final dir = p.posix.normalize(r.path);
    if (!dir.startsWith('$cache/')) continue;
    final parts = dir.substring(cache.length + 1).split('/');
    if (parts.length != 3) continue;
    final [marketplace, plugin, version] = parts;
    if (!_pluginVersion.hasMatch(version)) continue;
    if (!enabled.contains('$plugin@$marketplace')) continue;
    versions.putIfAbsent('$plugin@$marketplace', () => []).add((version, dir));
  }
  final active = <String, ({String namespace, List<String> roots})>{};
  for (final MapEntry(:key, value: all) in versions.entries) {
    final (_, dir) =
        all.where((v) => v.$1 == 'local').firstOrNull ??
        all.reduce((a, b) => comparePluginVersions(a.$1, b.$1) >= 0 ? a : b);
    final manifest = records
        .where(
          (m) =>
              m.kind == 'codex-plugin-manifest' &&
              p.posix.normalize(m.path).startsWith('$dir/'),
        )
        .firstOrNull;
    final json = _json(manifest?.content ?? '');
    active[dir] = (
      namespace: switch (json) {
        {'name': final String name} when name.trim().isNotEmpty => name.trim(),
        _ => key.substring(0, key.lastIndexOf('@')),
      },
      roots: _pluginSkillRoots(dir, json),
    );
  }
  return active;
}

/// The directories, normalized, whose skills count for the plugin
/// version [dir] with the manifest [json], as Codex reads its `skills`: a
/// path or a list of paths, each as [_inPlugin] takes it. Others are left
/// out; with none that [_pluginPathForm] takes, or another type, `skills`:
/// one that only the remote shell could misread is not read, but replaces
/// `skills` all the same, as in Codex. The commands Codex made skills on
/// install count too.
List<String> _pluginSkillRoots(String dir, Object? json) {
  final declared = switch (json) {
    {'skills': final String path} => [path],
    {'skills': final List<dynamic> paths}
        when paths.every((p) => p is String) =>
      paths.cast<String>(),
    _ => const <String>[],
  };
  final roots = [for (final path in declared) ?_inPlugin(dir, path)];
  final replaced = declared.any((path) => _pluginPathForm(path));
  return [
    if (!replaced) p.posix.normalize('$dir/skills') else ...roots,
    p.posix.normalize('$dir/$_migratedCommands'),
  ];
}

/// Orders plugin versions as Codex does: by semantic version where both
/// are one, else as text.
int comparePluginVersions(String a, String b) {
  final va = _semver.firstMatch(a);
  final vb = _semver.firstMatch(b);
  if (va == null || vb == null) return a.compareTo(b);
  for (var i = 1; i <= 3; i++) {
    final byNumber = BigInt.parse(va[i]!).compareTo(BigInt.parse(vb[i]!));
    if (byNumber != 0) return byNumber;
  }
  // A pre-release comes before its release.
  final pa = va[4], pb = vb[4];
  if (pa != pb) {
    if (pa == null) return 1;
    if (pb == null) return -1;
    final byPre = _compareIdentifiers(pa, pb);
    if (byPre != 0) return byPre;
  }
  return _compareIdentifiers(va[5] ?? '', vb[5] ?? '');
}

/// `MAJOR.MINOR.PATCH`, then `-` and a pre-release, then `+` and build
/// metadata, as Rust's semver takes it.
final _semver = RegExp(
  r'^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)'
  r'(?:-([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?'
  r'(?:\+([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?$',
);

final _digits = RegExp(r'^[0-9]+$');

/// Dot-separated identifiers, one by one: numbers by value and before
/// words, words as text; a list that runs out first is lower, and none
/// is lowest.
int _compareIdentifiers(String a, String b) {
  if (a.isEmpty || b.isEmpty) return a.isEmpty ? (b.isEmpty ? 0 : -1) : 1;
  final xs = a.split('.'), ys = b.split('.');
  for (var i = 0; i < xs.length && i < ys.length; i++) {
    final x = xs[i], y = ys[i];
    final xn = _digits.hasMatch(x), yn = _digits.hasMatch(y);
    final c = xn && yn
        ? BigInt.parse(x).compareTo(BigInt.parse(y))
        : xn != yn
        ? (xn ? -1 : 1)
        : x.compareTo(y);
    if (c != 0) return c;
  }
  return xs.length.compareTo(ys.length);
}

/// Marks the line in front of OpenCode's reply in
/// [openCodeCommandsCommand]'s output: the exit code of the read follows,
/// then ` partial` where the list may lack commands still loading.
const openCodeCommandsMarker = 'shellherd-opencode-commands ';

/// Names OpenCode gives its commands: those of files in a subfolder have
/// its name and a slash in front, MCP prompts the server's and a colon.
final openCodeCommandName = RegExp(r'^[A-Za-z0-9_][A-Za-z0-9_.:/-]{0,99}$');

/// Prints [openCodeCommandsMarker]'s line, then OpenCode's own list of its
/// commands in [cwd] (`GET /api/command`), as OpenCode 2.5.1 gives it to
/// its TUI: its built-ins, its plugins', MCP prompts, and the commands of
/// its config files and `command` folders.
///
/// A server of OpenCode's own answers that before its plugins are loaded,
/// without theirs, so this starts one that stays (`opencode serve --stdio`,
/// on 127.0.0.1 with a password of its own) and asks it
/// (`opencode api --server`) once it lists plugins and no MCP server is
/// still connecting, about 10 s at most, until two lists in a row are the
/// same, as MCP prompts come in after their server connects. A list read
/// before then is `partial`. The server gets a database of its own, in
/// memory: one with the user's would run their automations that are due,
/// and holds their sessions. So an MCP server that needs a sign-in
/// OpenCode saved there adds no prompts. It starts the user's other MCP
/// servers, as OpenCode does.
///
/// The server ends once its stdin closes, when this ends, and is killed
/// [serverSeconds] after it starts all the same: a request to it that
/// hangs keeps this running. Lines before the marker, one each wait, keep
/// the read from going silent. Without `opencode` the exit code is 127,
/// without a server 124.
String openCodeCommandsCommand(
  String? cwd, {
  @visibleForTesting int serverSeconds = 45,
}) {
  final dir = usableSlashCwd(cwd);
  final query = dir == null
      ? ''
      : '?${Uri.encodeQueryComponent('location[directory]')}='
            '${Uri.encodeQueryComponent(dir)}';
  final inner = [
    ...findOpenCode('${openCodeCommandsMarker}127'),
    r'd=$(mktemp -d) || exit 70',
    r'''trap 'exec 3>&-; rm -rf "$d"' EXIT''',
    r'mkfifo "$d/in" || exit 70',
    r'OPENCODE_PASSWORD=$(od -An -N24 -tx1 /dev/urandom | tr -dc 0-9a-f)',
    'export OPENCODE_PASSWORD OPENCODE_DISABLE_AUTOUPDATE=1 OPENCODE_DB=:memory:',
    r'cd "${1:-${TMPDIR:-/tmp}}" 2>/dev/null || cd "${TMPDIR:-/tmp}" || exit 70',
    // The server and its deadline, which ends with it: by short sleeps,
    // so that none stays long once the server ends.
    '(',
    r'  "$o" serve --stdio --port 0 <"$d/in" >"$d/out" 2>/dev/null &',
    r'  s=$!',
    '  (',
    '    i=0',
    '    while [ "\$i" -lt ${serverSeconds * 5} ]; do sleep 0.2; i=\$((i + 1)); done',
    r'    kill "$s"',
    '  ) &',
    r'  k=$!',
    r'  wait "$s"',
    r'  kill "$k"',
    ') >/dev/null 2>&1 &',
    r'pid=$!',
    // The server reads its stdin from here until this closes.
    r'exec 3>"$d/in"',
    'i=0',
    'while :; do',
    r'''  url=$(sed -n '/"url"/{s|^.*"url" *: *"||;s|".*$||;p;}' "$d/out" | head -n 1)''',
    // Only a server on this computer's loopback.
    r'  case $url in http://127.0.0.1:[0-9]*) ;; *) url= ;; esac',
    r'  case $url in *[!0-9a-z:/.]*) url= ;; esac',
    r'  [ -n "$url" ] && break',
    r'  i=$((i + 1))',
    r'  if [ "$i" -gt 100 ] || ! kill -0 "$pid" 2>/dev/null; then',
    '    echo "${openCodeCommandsMarker}124"',
    '    echo "opencode serve did not start"',
    '    exit 0',
    '  fi',
    '  echo',
    '  sleep 0.1',
    'done',
    'partial=',
    'i=0',
    'while :; do',
    r'  p=$("$o" api --server "$url" GET "/api/plugin$2" 2>/dev/null)',
    r'  m=$("$o" api --server "$url" GET "/api/mcp$2" 2>/dev/null)',
    r'''  case $p in *'"data":[{'*) case $m in *'"status":"pending"'*) ;; *'"data":'*) break ;; esac ;; esac''',
    r'  i=$((i + 1))',
    r'''  if [ "$i" -ge 30 ]; then partial=' partial'; break; fi''',
    '  echo',
    '  sleep 0.2',
    'done',
    r'"$o" api --server "$url" GET "/api/command$2" >"$d/cmd" 2>&1',
    r'c=$?',
    'i=0',
    r'while [ "$c" -eq 0 ]; do',
    r'''  if [ "$i" -ge 10 ]; then partial=' partial'; break; fi''',
    '  echo',
    '  sleep 0.3',
    r'  "$o" api --server "$url" GET "/api/command$2" >"$d/again" 2>&1',
    r'  c=$?',
    r'  cmp -s "$d/cmd" "$d/again" && break',
    r'  mv "$d/again" "$d/cmd"',
    r'  i=$((i + 1))',
    'done',
    'echo "$openCodeCommandsMarker\$c\$partial"',
    'head -c $maxSlashOutput "\$d/cmd"',
  ].join('\n');
  return 'sh -c ${shQuote(inner)} sh ${shQuote(dir ?? '')} ${shQuote(query)}';
}

/// OpenCode's commands in [output], [openCodeCommandsCommand]'s, in its
/// order. Throws [ExecFailed] with what OpenCode said when the read
/// failed, [SlashCommandsIncomplete] with them for a `partial` list, and a
/// [FormatException] for a reply that is no list. An entry that is no
/// command with a name OpenCode takes is left out.
List<SlashCommand> parseOpenCodeCommands(String output) {
  final at = output.startsWith(openCodeCommandsMarker)
      ? 0
      : output.indexOf('\n$openCodeCommandsMarker') + 1;
  if (at == 0 && !output.startsWith(openCodeCommandsMarker)) {
    throw const FormatException('no reply from the read');
  }
  final rest = output.substring(at + openCodeCommandsMarker.length);
  final end = rest.indexOf('\n');
  final head = (end < 0 ? rest : rest.substring(0, end)).split(' ');
  final partial = head.length == 2 && head.last == 'partial';
  final code = head.length == 1 || partial ? int.tryParse(head.first) : null;
  final body = end < 0 ? '' : rest.substring(end + 1);
  if (code == null) throw const FormatException('no reply from the read');
  if (code != 0) {
    final said = body
        .split('\n')
        .map((l) => l.trim())
        .firstWhere((l) => l.isNotEmpty, orElse: () => '');
    throw ExecFailed('opencode command read', code, _oneLine(said, 200));
  }
  if (_json(body) case {'data': final List<Object?> data}) {
    final seen = <String>{};
    final found = [
      for (final c in data)
        if (c case {'name': final String name}
            when openCodeCommandName.hasMatch(name) && seen.add(name))
          SlashCommand(
            name,
            description: switch (c['description']) {
              final String d => _oneLine(d, 200),
              _ => '',
            },
          ),
    ];
    if (partial) {
      throw SlashCommandsIncomplete(found, 'OpenCode was still loading');
    }
    return found;
  }
  throw const FormatException('OpenCode did not reply with commands');
}

/// [script] run by `sh`, because the login shell can be fish, with [cwd]
/// as its one argument when [usableSlashCwd] takes it.
String _shWithCwd(String script, String? cwd) {
  final dir = usableSlashCwd(cwd);
  final arg = dir == null ? '' : ' ${shQuote(dir)}';
  return 'sh -c ${shQuote(script)} sh$arg';
}

/// [cwd] when [slashCommandsCommand] can take it, else null.
String? usableSlashCwd(String? cwd) {
  if (cwd == null || !cwd.startsWith('/')) return null;
  return _quotable(cwd) ? cwd : null;
}

/// [s] can go to the remote shell in [shQuote]'s quotes: it has no
/// backslash, which fish reads inside single quotes, and no control
/// character.
bool _quotable(String s) =>
    !s.contains(r'\') && !s.codeUnits.any((c) => c < 0x20 || c == 0x7f);

/// One record of [slashCommandsCommand]'s output.
class _Record {
  _Record(this.kind, this.path);
  final String kind;
  final String path;
  final lines = <String>[];
  String get content => lines.join('\n');
}

List<_Record> _records(String output) {
  final records = <_Record>[];
  _Record? current;
  // By newline only: a carriage return alone stays in its line, so that
  // no file's content starts a record; one before the newline, as in a
  // CRLF file, goes.
  for (var line in output.split('\n')) {
    if (line.endsWith('\r')) line = line.substring(0, line.length - 1);
    if (line.startsWith(slashMarker)) {
      final rest = line.substring(slashMarker.length);
      final space = rest.indexOf(' ');
      current = space <= 0
          ? null
          : _Record(rest.substring(0, space), rest.substring(space + 1));
      if (current != null) records.add(current);
    } else if (current != null && line.startsWith(_contentMark)) {
      current.lines.add(line.substring(_contentMark.length));
    }
  }
  return records;
}

/// The commands in [output] of [slashCommandsCommand] for [cwd], in the
/// menu's order: the user's skills, the project's skills, the user's
/// commands, the project's commands, then those of plugins, each group by
/// name. One per name, the first: as in Claude Code, the user's skill wins
/// over the project's, and a skill over a command.
///
/// A plugin counts when `installed_plugins.json` lists it with an entry
/// for all projects or for the project of [cwd], and the settings enable
/// it (`enabledPlugins` true; local settings over project settings over
/// the user's), as Claude Code writes on install. Its commands are
/// `<plugin>:<name>`, after the name in its manifest where it has one. A skill whose
/// frontmatter says `user-invocable: false` is left out. The commands that
/// a plugin's manifest names replace those of its `commands/`, and its
/// skills directories add to `skills/` (see [claudePluginPaths]).
List<SlashCommand> parseSlashCommands(String output, {String? cwd}) {
  final records = _records(output);
  final plugins = _countingPlugins(records, cwd);
  final manifests = _manifests(records, plugins);
  final groups = {
    for (final kind in const [
      'user-skill',
      'project-skill',
      'user-command',
      'project-command',
      'plugin',
    ])
      kind: <SlashCommand>[],
  };
  // As in Claude Code, a directory with a SKILL.md gives only that.
  final skillDirs = {
    for (final r in records)
      if (_isSkillFile(r.path)) _dirname(r.path),
  };
  for (final r in records) {
    if (r.kind == 'plugin-source') {
      groups['plugin']!.addAll(_mappedCommands(manifests, r));
      continue;
    }
    final fromManifest = r.kind == 'plugin-command' || r.kind == 'plugin-skill';
    final group = groups[fromManifest ? 'plugin' : r.kind];
    if (group == null) continue;
    if (!_isSkillFile(r.path) && skillDirs.contains(_dirname(r.path))) {
      continue;
    }
    if ((r.kind == 'plugin' || r.kind == 'plugin-command') &&
        _belowSkillDir(r.path, skillDirs)) {
      continue;
    }
    final command = fromManifest
        ? _manifestCommand(r, manifests)
        : r.kind == 'plugin'
        ? _pluginCommand(r, plugins, manifests)
        : _command(r, skill: r.kind.endsWith('-skill'));
    if (command != null) group.add(command);
  }
  // The commands of a manifest's map with their content in it.
  groups['plugin']!.addAll(_mappedCommands(manifests, null));
  // One per name: in a group the first found, then the first group.
  final seen = <String>{};
  return [
    for (final group in groups.values)
      for (final c in _byName(group))
        if (seen.add(c.name)) c,
  ];
}

/// The plugin name by install path of the plugins in [records] that count
/// for [cwd] (see [parseSlashCommands]).
Map<String, String> _countingPlugins(List<_Record> records, String? cwd) {
  final enabled = <String, bool>{};
  for (final kind in const [
    'user-settings',
    'project-settings',
    'local-settings',
  ]) {
    for (final r in records.where((r) => r.kind == kind)) {
      if (_json(r.content) case {
        'enabledPlugins': final Map<String, Object?> m,
      }) {
        for (final MapEntry(:key, :value) in m.entries) {
          if (value is bool) enabled[key] = value;
        }
      }
    }
  }
  // Plugin name by install path, of the plugins that count.
  final plugins = <String, String>{};
  for (final r in records.where((r) => r.kind == 'plugins')) {
    if (_json(r.content) case {
      'plugins': final Map<String, Object?> installed,
    }) {
      for (final MapEntry(:key, :value) in installed.entries) {
        final name = key.split('@').first;
        if (enabled[key] != true || !slashCommandName.hasMatch(name)) continue;
        if (value is! List) continue;
        for (final entry in value) {
          if (entry is Map && _forProject(entry, cwd)) {
            if (entry['installPath'] case final String path) {
              plugins[_trimSlash(path)] = name;
              break;
            }
          }
        }
      }
    }
  }
  return plugins;
}

/// A command of a manifest's `commands` map: its name, the file it reads
/// (null for one with its `content` in the map), and the description and
/// argument hint the map gives it.
typedef _MapCommand = ({
  String name,
  String? source,
  String? description,
  String? argumentHint,
});

/// What a plugin's `.claude-plugin/plugin.json` says of its commands and
/// skills, its paths normalized: with `commands`, those replace
/// `commands/`, as paths ([commands]) or as a map ([mapped]); `skills` adds
/// [skills] to `skills/`.
typedef _Manifest = ({
  bool replacesCommands,
  List<String> commands,
  List<String> skills,
  List<_MapCommand> mapped,
});

/// A plugin's name as Claude Code takes one from its manifest: no space,
/// `@`, `:`, slash or control character, and one that
/// [slashCommandName] takes.
final _pluginName = RegExp(r'^[A-Za-z0-9_][A-Za-z0-9_.-]{0,99}$');

/// The manifest of each plugin of [plugins] (by install path), by its
/// install path normalized, with the name its components go under: the
/// manifest's where [_pluginName] takes it, else the plugin's own.
Map<String, ({String plugin, _Manifest manifest})> _manifests(
  List<_Record> records,
  Map<String, String> plugins,
) {
  final found = {
    for (final r in records)
      if (r.kind == 'plugin-manifest') p.posix.normalize(r.path): r.content,
  };
  return {
    for (final MapEntry(key: path, value: plugin) in plugins.entries)
      if (p.posix.normalize(path) case final dir)
        if (_json(found['$dir/.claude-plugin/plugin.json'] ?? '')
            case final json)
          dir: (
            plugin: switch (json) {
              {'name': final String name} when _pluginName.hasMatch(name) =>
                name,
              _ => plugin,
            },
            manifest: _manifest(dir, json),
          ),
  };
}

/// [json], the manifest of the plugin in [dir], as Claude Code reads its
/// `commands` (a path, a list of paths, or a map of names to a `source`
/// or a `content`) and `skills` (a path or a list of paths). Another type
/// counts as no key; a path or an entry [_inPlugin] does not take is left
/// out.
_Manifest _manifest(String dir, Object? json) {
  List<String>? paths(Object? value) => switch (value) {
    final String path => [path],
    final List<dynamic> list when list.every((e) => e is String) =>
      list.cast<String>(),
    _ => null,
  };
  final manifest = json is Map<String, dynamic> ? json : const {};
  final commands = manifest['commands'];
  final listed = paths(commands);
  final mapped = <_MapCommand>[];
  if (commands case final Map<String, dynamic> map) {
    for (final MapEntry(:key, :value) in map.entries) {
      if (value is! Map<String, dynamic>) continue;
      final source = value['source'];
      final content = value['content'];
      // Exactly one of them, as Claude Code takes it.
      if ((source == null) == (content == null)) continue;
      if (content != null && content is! String) continue;
      final String? at;
      if (source == null) {
        at = null;
      } else {
        at = source is String ? _inPlugin(dir, source) : null;
        if (at == null) continue;
      }
      mapped.add((
        name: key,
        source: at,
        description: value['description'] is String
            ? value['description'] as String
            : null,
        argumentHint: value['argumentHint'] is String
            ? value['argumentHint'] as String
            : null,
      ));
    }
  }
  final skills = p.posix.normalize('$dir/skills');
  return (
    replacesCommands: listed != null || commands is Map<String, dynamic>,
    commands: [for (final path in listed ?? const []) ?_inPlugin(dir, path)],
    skills: [
      for (final path in paths(manifest['skills']) ?? const [])
        if (_inPlugin(dir, path, root: true) case final at? when at != skills)
          at,
    ],
    mapped: mapped,
  );
}

/// [path] of a plugin's manifest in the plugin's [dir], normalized, as
/// Claude Code and Codex take one ([_pluginPathForm]) and one that
/// [_quotable] takes, which goes to the remote shell. Null for another.
String? _inPlugin(String dir, String path, {bool root = false}) {
  if (!_pluginPathForm(path, root: root) || !_quotable(path)) return null;
  return p.posix.normalize('$dir/$path');
}

/// [path] of a plugin's manifest has the form Claude Code and Codex take:
/// `./` and more, with no `..` segment; with [root], also `.` or `./`,
/// the plugin's own directory.
bool _pluginPathForm(String path, {bool root = false}) {
  if (root && (path == '.' || path == './')) return true;
  return path.startsWith('./') &&
      path.length > 2 &&
      !path.startsWith('/', 2) &&
      !path.split('/').contains('..');
}

/// A command or a skill of [r], a `plugin-command` or `plugin-skill` of
/// [claudePluginPathsCommand], when it lies under a path that the manifest
/// of its plugin names.
SlashCommand? _manifestCommand(
  _Record r,
  Map<String, ({String plugin, _Manifest manifest})> manifests,
) {
  final path = p.posix.normalize(r.path);
  for (final MapEntry(key: dir, value: (:plugin, :manifest))
      in manifests.entries) {
    if (!path.startsWith('$dir/')) continue;
    final skill = r.kind == 'plugin-skill';
    final roots = skill ? manifest.skills : manifest.commands;
    if (!roots.any((root) => path == root || path.startsWith('$root/'))) {
      continue;
    }
    return _command(r, skill: skill, plugin: plugin);
  }
  return null;
}

/// The commands of the manifests' maps that read [source], a
/// `plugin-source` of [claudePluginPathsCommand], or with null those with
/// their content in the map. The map's description and argument hint go
/// over those of the file's frontmatter.
Iterable<SlashCommand> _mappedCommands(
  Map<String, ({String plugin, _Manifest manifest})> manifests,
  _Record? source,
) sync* {
  final front = source == null
      ? const <String, String>{}
      : parseFrontmatter(source.content);
  if (front['user-invocable']?.toLowerCase() == 'false') return;
  for (final (:plugin, :manifest) in manifests.values) {
    for (final c in manifest.mapped) {
      if (c.source != source?.path) continue;
      final name = '$plugin:${c.name}';
      if (!slashCommandName.hasMatch(name)) continue;
      yield SlashCommand(
        name,
        description: _oneLine(c.description ?? front['description'] ?? '', 300),
        argumentHint: _oneLine(
          c.argumentHint ?? front['argument-hint'] ?? '',
          100,
        ),
      );
    }
  }
}

/// A SKILL.md, in any case, as Claude Code finds one.
bool _isSkillFile(String path) =>
    path.substring(path.lastIndexOf('/') + 1).toLowerCase() == 'skill.md';

/// [path], a plugin's command, lies below a directory of [skillDirs]
/// under its `commands/`: Claude Code looks no further down a plugin's
/// commands there, from `commands/` itself on.
bool _belowSkillDir(String path, Set<String> skillDirs) {
  final root = path.lastIndexOf('/./');
  if (root < 0) return false;
  for (
    var dir = _dirname(_dirname(path));
    dir.length >= root + 2;
    dir = _dirname(dir)
  ) {
    if (skillDirs.contains(dir)) return true;
  }
  return false;
}

String _dirname(String path) {
  final at = path.lastIndexOf('/');
  return at < 0 ? '' : path.substring(0, at);
}

/// [commands] by name, the first of each name only.
List<SlashCommand> _byName(List<SlashCommand> commands) {
  final first = <String, SlashCommand>{};
  for (final c in commands) {
    first.putIfAbsent(c.name, () => c);
  }
  return first.values.toList()..sort((a, b) => a.name.compareTo(b.name));
}

Object? _json(String text) {
  try {
    return jsonDecode(text);
  } on FormatException {
    return null;
  }
}

String _trimSlash(String path) => path.length > 1 && path.endsWith('/')
    ? path.substring(0, path.length - 1)
    : path;

/// An entry of `installed_plugins.json` counts for all projects, or for
/// the project it names when [cwd] is in it.
bool _forProject(Map<Object?, Object?> entry, String? cwd) {
  final scope = entry['scope'];
  if (scope != 'project' && scope != 'local') return true;
  final project = entry['projectPath'];
  if (project is! String || cwd == null) return false;
  final root = _trimSlash(project);
  return cwd == root || cwd.startsWith(root == '/' ? '/' : '$root/');
}

SlashCommand? _pluginCommand(
  _Record r,
  Map<String, String> plugins,
  Map<String, ({String plugin, _Manifest manifest})> manifests,
) {
  for (final MapEntry(key: root, value: plugin) in plugins.entries) {
    if (!r.path.startsWith('$root/')) continue;
    final rel = r.path.substring(root.length + 1);
    final skill = rel.startsWith('skills/');
    if (!skill && !rel.startsWith('commands/')) continue;
    final manifest = manifests[p.posix.normalize(root)];
    // A manifest's commands replace commands/.
    if (!skill && manifest?.manifest.replacesCommands == true) return null;
    return _command(r, skill: skill, plugin: manifest?.plugin ?? plugin);
  }
  return null;
}

/// A command from its file: a skill is named by its frontmatter or its
/// directory, a command by its path under `commands/`, with a colon for
/// each slash (`sub/deep.md` is `sub:deep`, `ops/deploy/SKILL.md` is
/// `ops:deploy`); one of a [plugin] after its name and a colon.
SlashCommand? _command(_Record r, {required bool skill, String? plugin}) {
  final parts = r.path.split('/');
  if (parts.length < 2) return null;
  final front = parseFrontmatter(r.content);
  final String fallback;
  if (skill) {
    if (parts.last != 'SKILL.md') return null;
    fallback = parts[parts.length - 2];
  } else {
    // [slashCommandsCommand] marks where the path under `commands/`
    // starts with "/./".
    final at = r.path.lastIndexOf('/./');
    final rel = (at < 0 ? parts.last : r.path.substring(at + 3)).split('/');
    if (_isSkillFile(rel.last)) {
      // Named by its directory, as Claude Code does; one at the top by
      // the directory `commands`.
      fallback = rel.length == 1
          ? 'commands'
          : rel.sublist(0, rel.length - 1).join(':');
    } else {
      if (!rel.last.endsWith('.md')) return null;
      final path = rel.join(':');
      fallback = path.substring(0, path.length - 3);
    }
  }
  // Claude Code hides any command that says so, not only skills.
  if (front['user-invocable']?.toLowerCase() == 'false') return null;
  final named = skill ? front['name'] : null;
  final own = named != null && slashCommandName.hasMatch(named)
      ? named
      : fallback;
  final name = plugin == null ? own : '$plugin:$own';
  if (!slashCommandName.hasMatch(name)) return null;
  return SlashCommand(
    name,
    description: _oneLine(front['description'] ?? '', 300),
    argumentHint: _oneLine(front['argument-hint'] ?? '', 100),
  );
}

final _spaces = RegExp(r'\s+');
final _spaceOrSlash = RegExp(r'[\s/]');

/// A `key: value` line of frontmatter that is not YAML.
final _keyLine = RegExp(r'^([A-Za-z][A-Za-z0-9_-]*):[ \t]*(.*)$');

final _commentedFalse = RegExp(
  r'''^(?:false|"false"|'false')[ \t]+#''',
  caseSensitive: false,
);

String _oneLine(String s, int max) {
  final line = s.replaceAll(_spaces, ' ').trim();
  return line.length <= max ? line : '${line.substring(0, max - 1)}…';
}

/// The keys of YAML frontmatter that [_command] reads.
const _frontmatterKeys = {
  'name',
  'description',
  'argument-hint',
  'user-invocable',
};

/// The longest list value of frontmatter; [_command] keeps less.
const _maxListValue = 1000;

/// The keys of YAML frontmatter [text] that [_command] reads, as strings.
/// A list of scalars becomes its items, each in brackets, cut at
/// [_maxListValue] characters: `argument-hint: [file]` is YAML for a
/// list. A nested list or a map has no value: aliases could make it huge.
/// Where the YAML does not parse, as for `argument-hint: [a] [b]`, or
/// has a key that is a collection or its alias ([yamlHasCollectionKey]),
/// each `key: value` line counts, without its quotes. An inline comment
/// does not make `user-invocable: false` visible in that fallback.
Map<String, String> parseFrontmatter(String text) {
  Object? yaml;
  if (yamlHasCollectionKey(text) == false) {
    try {
      yaml = loadYaml(text);
    } on Object {
      // A deep nesting overflows the stack: an Error, not an Exception.
      yaml = null;
    }
  }
  if (yaml is YamlMap) {
    return {
      for (final MapEntry(:key, :value) in yaml.entries)
        if (key is String && _frontmatterKeys.contains(key))
          key: ?_value(value),
    };
  }
  if (yaml != null) return {};
  return {
    for (final l in const LineSplitter().convert(text))
      if (_keyLine.firstMatch(l) case final m?)
        if (_frontmatterKeys.contains(m[1]))
          m[1]!: _fallbackFrontmatterValue(m[1]!, m[2]!.trim()),
  };
}

String _fallbackFrontmatterValue(String key, String value) {
  if (key == 'user-invocable' && _commentedFalse.hasMatch(value)) return 'false';
  return _unquote(value);
}

/// Whether a mapping in [text] has a key that is a collection, or an
/// alias of one, as package:yaml (3.1.4) parses it; null where [text] does
/// not parse or nests deeper than [_maxYamlDepth]. Loading such a key
/// hashes it deeply, with no memo: twice for each key nested in a key, and
/// again through every alias, so a few lines can take minutes. The parse
/// stops at the first nesting too deep, and does not start where brackets
/// nest deeper ([_bracketsTooDeep]): it takes linear time.
@visibleForTesting
bool? yamlHasCollectionKey(String text) {
  if (_bracketsTooDeep(text)) return null;
  final parser = Parser(text);
  // For each open collection: in a mapping, whether its next node is a
  // key; null in a sequence.
  final keyNext = <bool?>[];
  // The anchors that, as last defined, are on a scalar.
  final scalarAnchors = <String>{};
  // Whether a node that starts here is a key that is a collection.
  bool collectionKey({required bool collection}) {
    final isKey = keyNext.lastOrNull;
    if (isKey == null) return false;
    keyNext.last = !isKey;
    return isKey && collection;
  }

  try {
    while (!parser.isDone) {
      switch (parser.parse()) {
        case ScalarEvent(:final anchor):
          collectionKey(collection: false);
          if (anchor != null) scalarAnchors.add(anchor);
        case AliasEvent(:final name):
          final collection = !scalarAnchors.contains(name);
          if (collectionKey(collection: collection)) return true;
        case SequenceStartEvent(:final anchor):
          if (collectionKey(collection: true)) return true;
          if (anchor != null) scalarAnchors.remove(anchor);
          keyNext.add(null);
        case MappingStartEvent(:final anchor):
          if (collectionKey(collection: true)) return true;
          if (anchor != null) scalarAnchors.remove(anchor);
          keyNext.add(true);
        case Event(type: EventType.sequenceEnd || EventType.mappingEnd):
          keyNext.removeLast();
        case _:
          break;
      }
      if (keyNext.length > _maxYamlDepth) return null;
    }
  } on Exception {
    // A YamlException, or a FormatException from a %YAML directive.
    return null;
  }
  return false;
}

/// How deep [yamlHasCollectionKey] lets frontmatter nest. The loader
/// recurses for each level, and overflows the stack of the isolate the
/// commands are parsed in some thousands deep.
const _maxYamlDepth = 64;

/// Whether `[` and `{` nest deeper than [_maxYamlDepth] in [text], counted
/// in the raw text, those in quotes and comments too. package:yaml's
/// scanner (3.1.4) takes time that grows with the square of a nesting of
/// `[` before the parser gives its first event: some 0.7 s at 8000 deep.
bool _bracketsTooDeep(String text) {
  var depth = 0;
  for (final c in text.codeUnits) {
    if (c == 0x5B || c == 0x7B) {
      if (++depth > _maxYamlDepth) return true;
    } else if ((c == 0x5D || c == 0x7D) && depth > 0) {
      depth--;
    }
  }
  return false;
}

/// A scalar, or a list of scalars (null among them), as a string.
String? _value(Object? value) {
  if (value is! YamlList) return _scalar(value);
  if (!value.every((v) => v == null || _scalar(v) != null)) return null;
  final out = StringBuffer();
  for (final v in value) {
    if (out.length > _maxListValue) break;
    if (out.isNotEmpty) out.write(' ');
    out.write('[${_scalar(v) ?? ''}]');
  }
  final s = '$out';
  return s.length <= _maxListValue ? s : s.substring(0, _maxListValue);
}

String? _scalar(Object? value) => switch (value) {
  final String s => s,
  num() || bool() => '$value',
  _ => null,
};

String _unquote(String s) {
  if (s.length >= 2 &&
      ((s.startsWith('"') && s.endsWith('"')) ||
          (s.startsWith("'") && s.endsWith("'")))) {
    return s.substring(1, s.length - 1);
  }
  return s;
}

/// A lookup whose second read, of the paths that plugin manifests name,
/// failed: [found] is what the first read found, which lacks those.
class SlashCommandsIncomplete implements Exception {
  const SlashCommandsIncomplete(this.found, this.cause);
  final List<SlashCommand> found;
  final Object cause;

  @override
  String toString() => 'SlashCommandsIncomplete: $cause';
}

/// A read of these commands that stopped at [maxSlashOutput]: [output] is
/// what came, which lacks the rest.
class SlashReadCut implements Exception {
  const SlashReadCut(this.output);
  final String output;

  @override
  String toString() =>
      'SlashReadCut: the read stopped at $maxSlashOutput bytes';
}

/// The output of a read of these commands, from its stdout [bytes] and
/// exit [code], as [sshExecBytes] gives them with [maxSlashOutput]. Throws
/// [SlashReadCut] for one that stopped there, [ExecFailed] for one that
/// did not exit 0 (null: no exit came). A file cut inside a character
/// does not fail it.
String slashOutput(List<int> bytes, int? code) {
  final out = utf8.decode(bytes, allowMalformed: true);
  if (bytes.length >= maxSlashOutput) throw SlashReadCut(out);
  if (code != 0) throw ExecFailed('slash command read', code ?? -1, '');
  return out;
}

/// A [SlashCommandLookup] that runs [slashCommandsCommand] and then, where
/// [claudePluginPaths] names any, [claudePluginPathsCommand], or for Codex
/// [codexSkillsCommand] and then, where [codexPluginRoots] names any,
/// [codexPluginRootsCommand], on the remote host, on its own bounded exec
/// channel each, each read as [slashOutput] takes it. Parses on another
/// isolate: a host can have thousands of command files.
SlashCommandLookup sshSlashCommandLookup(
  SSHClient ssh, {
  Duration timeout = const Duration(seconds: 15),
}) => slashCommandLookupBy((command) async {
  final (bytes, code) = await sshExecBytes(
    ssh,
    command,
    timeout,
    maxBytes: maxSlashOutput,
  );
  return slashOutput(bytes, code);
});

/// The [SlashCommandLookup] of [sshSlashCommandLookup], with [run] for
/// each command's output. A first read that [run] fails fails it; one
/// that stopped at the cap ([SlashReadCut]), or a second read that failed
/// in any way, makes it [SlashCommandsIncomplete], with what came.
SlashCommandLookup slashCommandLookupBy(
  Future<String> Function(String command) run,
) => (agent, cwd) async {
  if (agent == AgentKind.opencode) {
    // One read: one cut at the cap fails ([SlashReadCut]), as its JSON
    // would not parse.
    final out = await run(openCodeCommandsCommand(cwd));
    return Isolate.run(_parse(agent, out, null));
  }
  Object? incomplete;
  String out;
  try {
    out = await run(switch (agent) {
      AgentKind.claude => slashCommandsCommand(cwd),
      AgentKind.codex => codexSkillsCommand(cwd),
      AgentKind.opencode => throw StateError('read above'),
    });
  } on SlashReadCut catch (e) {
    out = _wholeRecords(e.output);
    incomplete = e;
  }
  // A plugin's own skill and command paths, named in its manifest, take
  // a second read.
  final String? more;
  switch (agent) {
    case AgentKind.opencode:
      more = null;
    case AgentKind.codex:
      final roots = out.contains('${slashMarker}codex-plugin-manifest ')
          ? await Isolate.run(_pluginRoots(out))
          : const <String>[];
      more = roots.isEmpty ? null : codexPluginRootsCommand(roots);
    case AgentKind.claude:
      final paths = out.contains('${slashMarker}plugin-manifest ')
          ? await Isolate.run(_claudePluginPaths(out, usableSlashCwd(cwd)))
          : const <PluginPath>[];
      more = paths.isEmpty ? null : claudePluginPathsCommand(paths);
  }
  if (more != null) {
    try {
      out = '$out\n${await run(more)}';
    } on SlashReadCut catch (e) {
      out = '$out\n${_wholeRecords(e.output)}';
      incomplete ??= e;
    } catch (e) {
      // What the first read found is all there is.
      incomplete ??= e;
    }
  }
  final found = await Isolate.run(_parse(agent, out, usableSlashCwd(cwd)));
  if (incomplete != null) throw SlashCommandsIncomplete(found, incomplete);
  return found;
};

/// [out] of a read cut at the cap without its last record, which the cut
/// can have shortened: up to the last line that starts a record.
String _wholeRecords(String out) {
  final at = out.lastIndexOf('\n$slashMarker');
  if (at >= 0) return out.substring(0, at);
  return out.startsWith(slashMarker) ? '' : out;
}

/// [codexPluginRoots] of [out], by a closure that holds only its input, as
/// [_parse].
List<String> Function() _pluginRoots(String out) =>
    () => codexPluginRoots(out);

/// [claudePluginPaths] of [out], by a closure that holds only its input,
/// as [_parse].
List<PluginPath> Function() _claudePluginPaths(String out, String? cwd) =>
    () => claudePluginPaths(out, cwd: cwd);

/// The parse of [out] for [agent], by a closure that holds only its input:
/// one made in the lookup would hold the SSH client, which no isolate
/// message can carry.
List<SlashCommand> Function() _parse(
  AgentKind agent,
  String out,
  String? cwd,
) => switch (agent) {
  AgentKind.claude => () => parseSlashCommands(out, cwd: cwd),
  AgentKind.codex => () => parseCodexSkills(out),
  AgentKind.opencode => () => parseOpenCodeCommands(out),
};

/// The query of the menu while [text] is a sign and a name being typed:
/// a slash, or for Codex the `$` of a skill. Null for anything else.
({String sign, String query})? menuQuery(String text, AgentKind agent) {
  if (text.isEmpty) return null;
  final sign = text[0];
  if (sign != '/' && (sign != r'$' || agent != AgentKind.codex)) return null;
  final query = text.substring(1);
  if (query.contains(_spaceOrSlash)) return null;
  return (sign: sign, query: query);
}

/// The commands run lately in [items], the latest first, as typed
/// (`/compact`, `$imagegen`): the first words of prompts that start
/// with a slash or a `$`. Codex keeps no slash command in its rollout,
/// only the prompts that name a skill.
List<String> recentSlashCommands(List<ChatItem> items, {int max = 5}) {
  final recent = <String>[];
  for (final item in items.reversed) {
    if (item is! ChatPrompt) continue;
    final word = item.text.split(_spaces).first;
    if (word.isEmpty || (word[0] != '/' && word[0] != r'$')) continue;
    if (!slashCommandName.hasMatch(word.substring(1))) continue;
    if (recent.contains(word)) continue;
    recent.add(word);
    if (recent.length == max) break;
  }
  return recent;
}

/// The commands of [found] and [agent]'s built-ins that match [query]
/// after [sign], in the menu's order: after `$` only skills. Names that
/// start with it come first, then names with a part after a colon that
/// starts with it, then names that contain it; within each, the [recent]
/// ones (latest first), then the rest in the order of [found] and the
/// built-ins, for Codex the built-ins first: they are few, its skills can
/// be many. A recent command shows only while it is known: one that went,
/// or a picker that is left out, does not.
List<SlashCommand> slashMatches(
  String query,
  List<SlashCommand> found, {
  required AgentKind agent,
  String sign = '/',
  List<String> recent = const [],
}) {
  final q = query.toLowerCase();
  final builtIns = builtInSlashCommandsOf(agent);
  final ordered = agent == AgentKind.codex
      ? [...builtIns, ...found]
      : [...found, ...builtIns];
  final seen = <String>{};
  final all = [
    for (final c in ordered)
      if ((sign == '/' || c.sign == sign) && seen.add(c.typed)) c,
  ];
  int? bucket(SlashCommand c) {
    final name = c.name.toLowerCase();
    if (name.startsWith(q)) return 0;
    if (name.split(':').skip(1).any((p) => p.startsWith(q))) return 1;
    if (name.contains(q)) return 2;
    return null;
  }

  int rank(SlashCommand c) {
    final i = recent.indexOf(c.typed);
    return i < 0 ? recent.length : i;
  }

  final matches = [
    for (final (i, c) in all.indexed)
      if (bucket(c) case final b?) (b, rank(c), i, c),
  ];
  matches.sort((a, b) {
    final byBucket = a.$1.compareTo(b.$1);
    if (byBucket != 0) return byBucket;
    final byRecent = a.$2.compareTo(b.$2);
    if (byRecent != 0) return byRecent;
    return a.$3.compareTo(b.$3);
  });
  return [for (final m in matches) m.$4];
}

/// What [SlashCommands] reads for: an agent in a directory.
typedef _Want = ({AgentKind agent, String? cwd});

/// The commands that a lookup found, for one screen. Reads again when the
/// menu wants them for another agent or directory, with another lookup (a
/// new link), or after [maxAge], but not OpenCode's after a read that did
/// not fail: each read starts an OpenCode server; one read at a time. One wanted for
/// another agent or directory while a read runs is read after it. A failed
/// read keeps what was found before for the same agent and directory, and
/// is tried again after [maxAge]. So does a [SlashCommandsIncomplete] one
/// with a whole read of the same lookup before; without one, it shows
/// what it found.
class SlashCommands extends ChangeNotifier {
  SlashCommands({
    this.maxAge = const Duration(minutes: 1),
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  final Duration maxAge;
  final DateTime Function() _now;

  var _found = const <SlashCommand>[];
  _Want? _foundKey;

  /// The lookup of [_found], and whether its read was whole.
  SlashCommandLookup? _foundLookup;
  var _foundWhole = false;
  var _loading = false;
  var _failed = false;
  var _disposed = false;
  DateTime? _at;
  _Want? _key;

  /// The lookup of the last read: a new link reads again.
  SlashCommandLookup? _lookup;
  (SlashCommandLookup, _Want)? _next;

  /// What the last read that did not fail found, when it was for [agent]
  /// in [cwd], or the part an incomplete read found without a whole one
  /// before; empty otherwise. Another agent's commands, or another
  /// directory's project ones, are not these.
  List<SlashCommand> foundFor(AgentKind agent, String? cwd) =>
      _foundKey == (agent: agent, cwd: cwd) ? _found : const [];

  /// A read runs.
  bool get loading => _loading;

  /// The last read failed.
  bool get failed => _failed;

  /// Starts a read with [lookup] of [agent]'s commands unless the last one,
  /// with [lookup], for [agent] and [cwd] is younger than [maxAge], or for
  /// OpenCode did not fail. While a read runs, it
  /// keeps only the last [agent] and [cwd] wanted, to read after. Without
  /// [lookup], as with no link, it does nothing.
  void want(SlashCommandLookup? lookup, AgentKind agent, String? cwd) {
    if (lookup == null || _disposed) return;
    final key = (agent: agent, cwd: cwd);
    if (_loading) {
      _next = (lookup, key);
      return;
    }
    final at = _at;
    if (at != null &&
        _key == key &&
        identical(_lookup, lookup) &&
        ((agent == AgentKind.opencode && !_failed) ||
            _now().difference(at) < maxAge)) {
      return;
    }
    _loading = true;
    notifyListeners();
    unawaited(_load(lookup, key));
  }

  Future<void> _load(SlashCommandLookup lookup, _Want key) async {
    try {
      final found = await lookup(key.agent, key.cwd);
      if (_disposed) return;
      _found = List.unmodifiable(found);
      _foundKey = key;
      _foundLookup = lookup;
      _foundWhole = true;
      _failed = false;
    } on SlashCommandsIncomplete catch (e) {
      if (_disposed) return;
      debugPrint('shellherd: slash command lookup incomplete: $e');
      if (!(_foundWhole &&
          _foundKey == key &&
          identical(_foundLookup, lookup))) {
        _found = List.unmodifiable(e.found);
        _foundKey = key;
        _foundLookup = lookup;
        _foundWhole = false;
      }
      _failed = true;
    } catch (e) {
      if (_disposed) return;
      debugPrint('shellherd: slash command lookup failed: $e');
      _failed = true;
    }
    _at = _now();
    _key = key;
    _lookup = lookup;
    _loading = false;
    final next = _next;
    _next = null;
    if (next case (final lookup, final want)?) {
      this.want(lookup, want.agent, want.cwd);
    }
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
