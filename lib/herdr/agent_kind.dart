import 'package:flutter/foundation.dart' show immutable, listEquals;

import 'api/models.dart';

/// What Claude Code calls itself in its OSC 7501 status reports, which
/// herdr-core passes on as the terminal's `status.app`.
const claudeCodeApp = 'claude-code';

/// An agent the app starts in a space: [key], its entry in the Herdr app's
/// table of programs or herdr's kind of it (agent_programs.dart), [label],
/// its name for people, and [run], the argv that starts it, never empty.
/// Only those that are also an [AgentKind] get a chat.
@immutable
final class AgentProgram {
  const AgentProgram(this.key, this.label, this.run);

  static const claude = AgentProgram('claude', 'Claude Code', ['claude']);

  /// Codex runs without its shared background server, as the Herdr app
  /// starts it: under it, herdr's hook would give the session to the
  /// server's pane, not the new one (herdr #4649), and in the Herdr app no
  /// terminal's pid would lead to the session's files (`codex_sessions.dart`).
  static const codex = AgentProgram('codex', 'Codex', ['codex', '--no-daemon']);

  /// OpenCode runs on its shared background service, as herdr and the
  /// Herdr app start it: its TUI names the session it shows, to herdr's
  /// integration and in its OSC 7501 status records.
  static const opencode = AgentProgram('opencode', 'OpenCode', ['opencode']);

  final String key;
  final String label;
  final List<String> run;

  /// The program that [run] starts, which the installed check looks up.
  String get program => run.first;

  @override
  bool operator ==(Object other) =>
      other is AgentProgram &&
      other.key == key &&
      other.label == label &&
      listEquals(other.run, run);

  @override
  int get hashCode => Object.hash(key, label, Object.hashAll(run));

  @override
  String toString() => 'AgentProgram($key, $label, $run)';
}

/// What OpenCode calls itself in its OSC 7501 status reports, and herdr's
/// agent kind of it.
const openCodeApp = 'opencode';

/// The agents whose conversation the app reads, for the chat: Claude Code
/// and Codex from their files, OpenCode from its server (opencode_session.dart).
/// Claude Code and Codex also have the slash command menu.
enum AgentKind {
  claude,
  codex,
  opencode;

  /// The kind of [agent]: herdr's agent kind (`claude`, `codex`,
  /// `opencode`), or the `status.app` a program reports to herdr-core
  /// (`claude-code`, `codex`, `opencode`). Null for any other agent, or
  /// none.
  static AgentKind? of(String? agent) => switch (agent) {
    'claude' || claudeCodeApp => claude,
    'codex' => codex,
    openCodeApp => opencode,
    _ => null,
  };

  /// The agent's name for people.
  String get label => switch (this) {
    claude => AgentProgram.claude.label,
    codex => AgentProgram.codex.label,
    opencode => AgentProgram.opencode.label,
  };
}

/// A session whose transcript the chat reads: the agent's kind and the
/// session's id. Two are the same session when both fields are.
typedef TranscriptSession = ({AgentKind kind, String id});

extension AgentSessionTranscript on AgentSession {
  /// The session whose transcript the chat can read; null for any other.
  /// A Claude Code, Codex or OpenCode session, by its id.
  TranscriptSession? get transcript => switch ((AgentKind.of(agent), kind)) {
    (final AgentKind agent, AgentSessionKind.id) => (kind: agent, id: value),
    _ => null,
  };
}
