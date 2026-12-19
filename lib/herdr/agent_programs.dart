/// Which agents the app can start: the Herdr app's table of them, with the
/// user's own `programs.json` over it, and herdr's kinds of them.
///
/// The Herdr app keeps its programs in a table (herdr-app
/// `src/programs.rs`, `defaults/programs.json`, checked at herdr-app
/// 0.1.21, 11ca88f): an entry with `run`, an argv, is an agent its menus
/// start, and `programs.json` in its folder on the PC
/// (`$HERDR_APP_HOME`, else `$XDG_CONFIG_HOME/herdr-app`, else
/// `~/.config/herdr-app`, as mods.rs `app_dir`) changes entries field by
/// field or adds its own ([herdrAppAgents]). [builtInAgents] are the
/// table's agents; its other entries, programs that are no agent, are left
/// out, so an entry of the user's that gives one of those a `run` shows by
/// its key unless it has a `name` of its own.
///
/// herdr starts an agent by its kind and runs the program it has for that
/// kind (herdr `src/detect/mod.rs` `interactive_agent_executable`,
/// checked at herdr 0.9.5, fc0f99a), with the args after it, so a `run` of
/// the user's cannot change it: herdr links offer [herdrAgents], the
/// table's agents that are a herdr kind, and read no `programs.json`.
///
/// Both tables are taken from herdr and the Herdr app, under the Apache
/// License 2.0 (assets/licenses/Apache-2.0-herdr.txt).
library;

import 'dart:convert';

import 'agent_kind.dart';

/// The Herdr app's agents, in the order of its menus
/// (programs.rs `startable`): [_pickedFirst], then the rest by key.
const builtInAgents = [
  AgentProgram.claude,
  AgentProgram.codex,
  AgentProgram('pi', 'Pi', ['pi']),
  AgentProgram.opencode,
  AgentProgram('cursor', 'Cursor', ['agent']),
  AgentProgram('copilot', 'Copilot', ['copilot']),
  AgentProgram('amp', 'Amp', ['amp']),
  AgentProgram('gemini', 'Gemini', ['gemini']),
  AgentProgram('grok', 'Grok', ['grok']),
  AgentProgram('antigravity', 'Antigravity', ['agy']),
  AgentProgram('crush', 'Crush', ['crush']),
  AgentProgram('dsh-tui', 'DeepSeek Harness', ['dsh-tui']),
  AgentProgram('goose', 'goose', ['goose']),
  AgentProgram('hermes', 'Hermes', ['hermes']),
  AgentProgram('kimi', 'Kimi', ['kimi']),
  AgentProgram('kiro', 'Kiro', ['kiro-cli']),
  AgentProgram('omp', 'oh-my-pi', ['omp']),
  AgentProgram('pig', 'PiG', ['pig']),
  AgentProgram('qoder', 'Qoder', ['qodercli']),
];

/// The agents of [builtInAgents] that herdr starts, in their order: keyed
/// by herdr's kind (`agent_label`), with the program herdr runs for it
/// and the args of the Herdr app's `run`. pig, dsh-tui, goose and crush
/// are no herdr kind.
const herdrAgents = [
  AgentProgram.claude,
  AgentProgram.codex,
  AgentProgram('pi', 'Pi', ['pi']),
  AgentProgram.opencode,
  AgentProgram('cursor', 'Cursor', ['cursor-agent']),
  AgentProgram('copilot', 'Copilot', ['copilot']),
  AgentProgram('amp', 'Amp', ['amp']),
  AgentProgram('gemini', 'Gemini', ['gemini']),
  AgentProgram('grok', 'Grok', ['grok']),
  AgentProgram('agy', 'Antigravity', ['agy']),
  AgentProgram('hermes', 'Hermes', ['hermes']),
  AgentProgram('kimi', 'Kimi', ['kimi']),
  AgentProgram('kiro', 'Kiro', ['kiro-cli']),
  AgentProgram('omp', 'oh-my-pi', ['omp']),
  AgentProgram('qodercli', 'Qoder', ['qodercli']),
];

/// The agents the Herdr app's menus show first (programs.rs
/// `AGENTS_FIRST`).
const _pickedFirst = [
  'claude',
  'codex',
  'pi',
  'opencode',
  'cursor',
  'copilot',
  'amp',
  'gemini',
  'grok',
];

/// What an entry of the table says of an agent: its name and how to start
/// it (empty: it is none).
typedef _Entry = ({String? name, List<String> run});

/// The Herdr app's agents with [mine], the text of the user's
/// `programs.json` (null: there is none), over [builtInAgents], as
/// programs.rs `load` and `startable` make them: a `name` of the user's
/// replaces the table's, a `run` that is not empty replaces its `run`,
/// and a new key adds an entry; the entries with a `run` are the agents,
/// a name defaulting to the key. A file that is not such a table (not
/// JSON, a field of another type, as serde refuses it) counts for nothing,
/// as in the Herdr app.
List<AgentProgram> herdrAppAgents(String? mine) {
  final Map<String, _Entry> theirs;
  try {
    theirs = mine == null ? const {} : _parse(mine);
  } on FormatException {
    return builtInAgents;
  }
  final table = <String, _Entry>{
    for (final a in builtInAgents) a.key: (name: a.label, run: a.run),
  };
  for (final MapEntry(:key, :value) in theirs.entries) {
    final base = table[key];
    table[key] = (
      name: value.name ?? base?.name,
      run: value.run.isNotEmpty ? value.run : base?.run ?? const [],
    );
  }
  final keys = [
    for (final MapEntry(:key, :value) in table.entries)
      if (value.run.isNotEmpty) key,
  ]..sort(_inMenuOrder);
  return [
    for (final key in keys)
      AgentProgram(key, table[key]!.name ?? key, List.unmodifiable(table[key]!.run)),
  ];
}

int _inMenuOrder(String a, String b) {
  int rank(String k) {
    final i = _pickedFirst.indexOf(k);
    return i < 0 ? _pickedFirst.length : i;
  }

  final byRank = rank(a).compareTo(rank(b));
  return byRank != 0 ? byRank : _compareUtf8(a, b);
}

/// Rust's order of strings: by their UTF-8 bytes.
int _compareUtf8(String a, String b) {
  final x = utf8.encode(a);
  final y = utf8.encode(b);
  for (var i = 0; i < x.length && i < y.length; i++) {
    if (x[i] != y[i]) return x[i].compareTo(y[i]);
  }
  return x.length.compareTo(y.length);
}

/// The entries of a `programs.json`, checked as serde reads it into
/// programs.rs `Table`: absent fields are empty, and any field of the
/// wrong type, `null` for a list too, makes the whole file a
/// [FormatException].
Map<String, _Entry> _parse(String text) {
  final top = jsonDecode(text);
  if (top is! Map<String, Object?>) throw const FormatException('not a table');
  _strings(top, 'shells');
  _strings(top, 'interpreters');
  final programs = top['programs'];
  if (programs == null && !top.containsKey('programs')) return const {};
  if (programs is! Map<String, Object?>) {
    throw const FormatException('programs is not a map');
  }
  return {
    for (final MapEntry(:key, :value) in programs.entries)
      key: switch (value) {
        final Map<String, Object?> e => _entry(e),
        _ => throw FormatException('$key is not an entry'),
      },
  };
}

_Entry _entry(Map<String, Object?> e) {
  for (final k in ['icon', 'tile', 'color']) {
    _optional<String>(e, k);
  }
  _optional<bool>(e, 'tint');
  _strings(e, 'match');
  return (name: _optional<String>(e, 'name'), run: _strings(e, 'run'));
}

T? _optional<T>(Map<String, Object?> m, String key) => switch (m[key]) {
  null => null,
  final T v => v,
  _ => throw FormatException('$key is no $T'),
};

List<String> _strings(Map<String, Object?> m, String key) {
  if (!m.containsKey(key)) return const [];
  return switch (m[key]) {
    final List<Object?> l when l.every((s) => s is String) => l.cast<String>(),
    _ => throw FormatException('$key is no list of strings'),
  };
}
