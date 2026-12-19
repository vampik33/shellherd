import 'package:flutter/material.dart';

import '../../ui/palette.dart';
import '../agent_kind.dart';
import '../agent_programs.dart';
import '../api/models.dart';
import '../installed_agents.dart';

/// What a picker of agents offers: the [agents] to choose from, a [note]
/// under them, and whether the check of the installed ones still runs.
typedef AgentOffer = ({
  List<AgentProgram> agents,
  String? note,
  bool checking,
});

/// Every agent of the Herdr app's table, where the link cannot tell which
/// ones the PC can start.
const AgentOffer everyAgent = (
  agents: builtInAgents,
  note: null,
  checking: false,
);

/// Nothing yet, while the check runs.
const AgentOffer checkingAgents = (
  agents: [],
  note: 'Checking installed agents…',
  checking: true,
);

/// What to offer once the check of which agents [pc] can start answered
/// with [known]: each one it found; every agent of the link, with a note,
/// when it failed, as starting a missing one fails visibly (with no answer
/// at all, or no list of the link's, the Herdr app's built-in ones).
AgentOffer agentOffer(KnownAgents? known, String pc) {
  final (agents: listed, :installed) =
      known ?? (agents: builtInAgents, installed: null);
  final all = listed ?? builtInAgents;
  if (listed == null) {
    return (
      agents: all,
      note: 'Could not read the agent list',
      checking: false,
    );
  }
  if (installed == null) {
    return (
      agents: all,
      note: 'Could not check installed agents',
      checking: false,
    );
  }
  final agents = [
    for (final a in all)
      if (installed.contains(a)) a,
  ];
  return (
    agents: agents,
    note: agents.isEmpty ? 'No agent installed on $pc' : null,
    checking: false,
  );
}

/// Asks which agent to start, of the ones that [installed] finds on [pc]
/// (see [agentOffer]; null: every agent); null when the user cancels.
Future<AgentProgram?> pickAgentDialog(
  BuildContext context, {
  required Future<KnownAgents>? installed,
  required String pc,
}) => showDialog<AgentProgram>(
  context: context,
  builder: (context) => FutureBuilder(
    future: installed,
    builder: (context, check) {
      final offer = installed == null
          ? everyAgent
          : check.connectionState == ConnectionState.done
          ? agentOffer(check.data, pc)
          : checkingAgents;
      return SimpleDialog(
        title: const Text('New agent'),
        children: [
          for (final a in offer.agents)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(context, a),
              child: Text(a.label),
            ),
          if (offer.note case final note?)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 8),
              child: Text(note, style: const TextStyle(color: Graphite.dim)),
            ),
        ],
      );
    },
  ),
);

/// Asks which of [spaces] to start [agent] in; null when the user cancels.
Future<Workspace?> pickSpaceDialog(
  BuildContext context,
  AgentProgram agent,
  List<Workspace> spaces,
) => _pick(
  context,
  title: 'Start ${agent.label} in',
  options: [for (final space in spaces) (space.label, space)],
);

Future<T?> _pick<T>(
  BuildContext context, {
  required String title,
  required List<(String, T)> options,
}) => showDialog<T>(
  context: context,
  builder: (context) => SimpleDialog(
    title: Text(title),
    children: [
      for (final (label, value) in options)
        SimpleDialogOption(
          onPressed: () => Navigator.pop(context, value),
          child: Text(label),
        ),
    ],
  ),
);
