import 'package:flutter/material.dart';

import '../agent_kind.dart';
import '../api/models.dart';

/// Asks which agent to start; null when the user cancels.
Future<AgentProgram?> pickAgentDialog(BuildContext context) => _pick(
  context,
  title: 'New agent',
  options: [for (final kind in AgentProgram.values) (kind.label, kind)],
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
