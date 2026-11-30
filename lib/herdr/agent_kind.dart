import 'api/models.dart';

/// What Claude Code calls itself in its OSC 7501 status reports, which
/// herdr-core passes on as the terminal's `status.app`.
const claudeCodeApp = 'claude-code';

/// The agents whose own files the app reads, for the chat and the slash
/// commands.
enum AgentKind {
  claude,
  codex;

  /// The kind of [agent]: herdr's agent kind (`claude`, `codex`), or the
  /// `status.app` a program reports to herdr-core (`claude-code`,
  /// `codex`). Null for any other agent, or none.
  static AgentKind? of(String? agent) => switch (agent) {
    'claude' || claudeCodeApp => claude,
    'codex' => codex,
    _ => null,
  };
}

/// A session whose transcript the chat reads: the agent's kind and the
/// session's id. Two are the same session when both fields are.
typedef TranscriptSession = ({AgentKind kind, String id});

extension AgentSessionTranscript on AgentSession {
  /// The session whose transcript the chat can read; null for any other.
  /// So far only a Claude Code session, by its id.
  TranscriptSession? get transcript =>
      AgentKind.of(agent) == AgentKind.claude && kind == AgentSessionKind.id
      ? (kind: AgentKind.claude, id: value)
      : null;
}
