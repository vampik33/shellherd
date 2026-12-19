import 'package:flutter/material.dart';

import '../agent_kind.dart';
import '../installed_agents.dart';
import 'new_agent_dialog.dart';

/// What the user asked for in [newSpaceDialog].
typedef NewSpace = ({String name, String? folder, AgentProgram? agent});

/// Asks for a new space: its name and folder, both optional, and the agent
/// that starts in it, if any, of the ones that [installed] finds on [pc]
/// (see [agentOffer]; null: every agent). Null when the user cancels.
Future<NewSpace?> newSpaceDialog(
  BuildContext context, {
  required Future<KnownAgents>? installed,
  required String pc,
}) => showDialog<NewSpace>(
  context: context,
  builder: (context) => _NewSpaceDialog(installed, pc),
);

class _NewSpaceDialog extends StatefulWidget {
  const _NewSpaceDialog(this.installed, this.pc);

  final Future<KnownAgents>? installed;
  final String pc;

  @override
  State<_NewSpaceDialog> createState() => _NewSpaceDialogState();
}

class _NewSpaceDialogState extends State<_NewSpaceDialog> {
  final _name = TextEditingController();
  final _folder = TextEditingController();
  AgentProgram? _agent;
  late AgentOffer _offer;

  @override
  void initState() {
    super.initState();
    final installed = widget.installed;
    if (installed == null) {
      _offer = everyAgent;
      _agent = _offer.agents.first;
      return;
    }
    _offer = checkingAgents;
    installed.then((found) {
      if (!mounted) return;
      // The first one offered is chosen, as Claude Code was before; none
      // when the link's list could not be read, as its first agent can
      // start otherwise than the built-in one offered in its place.
      setState(() {
        _offer = agentOffer(found, widget.pc);
        _agent = found.agents == null ? null : _offer.agents.firstOrNull;
      });
    });
  }

  @override
  void dispose() {
    _name.dispose();
    _folder.dispose();
    super.dispose();
  }

  void _create() {
    if (_offer.checking) return;
    final folder = _folder.text.trim();
    Navigator.pop<NewSpace>(context, (
      name: _name.text.trim(),
      folder: folder.isEmpty ? null : folder,
      agent: _agent,
    ));
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('New space'),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        TextField(
          controller: _name,
          autofocus: true,
          decoration: const InputDecoration(
            labelText: 'Name',
            helperText: 'Empty: the server names it.',
          ),
          onSubmitted: (_) => _create(),
        ),
        TextField(
          controller: _folder,
          autocorrect: false,
          decoration: const InputDecoration(
            labelText: 'Folder',
            helperText: 'An absolute path on the PC. Empty: the default.',
          ),
          onSubmitted: (_) => _create(),
        ),
        const SizedBox(height: 8),
        DropdownButtonFormField<AgentProgram?>(
          // A new field once the check answers: the choice starts again.
          key: ValueKey(_offer.checking),
          initialValue: _agent,
          decoration: InputDecoration(
            labelText: 'Agent',
            helperText: _offer.note,
          ),
          items: [
            const DropdownMenuItem(child: Text('None')),
            for (final kind in _offer.agents)
              DropdownMenuItem(value: kind, child: Text(kind.label)),
          ],
          onChanged: _offer.checking ? null : (v) => setState(() => _agent = v),
        ),
      ],
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      FilledButton(
        onPressed: _offer.checking ? null : _create,
        child: const Text('Create'),
      ),
    ],
  );
}
