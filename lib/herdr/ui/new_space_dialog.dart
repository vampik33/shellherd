import 'package:flutter/material.dart';

import '../agent_kind.dart';

/// What the user asked for in [newSpaceDialog].
typedef NewSpace = ({String name, String? folder, AgentProgram? agent});

/// Asks for a new space: its name and folder, both optional, and the agent
/// that starts in it, if any. Null when the user cancels.
Future<NewSpace?> newSpaceDialog(BuildContext context) => showDialog<NewSpace>(
  context: context,
  builder: (context) => const _NewSpaceDialog(),
);

class _NewSpaceDialog extends StatefulWidget {
  const _NewSpaceDialog();

  @override
  State<_NewSpaceDialog> createState() => _NewSpaceDialogState();
}

class _NewSpaceDialogState extends State<_NewSpaceDialog> {
  final _name = TextEditingController();
  final _folder = TextEditingController();
  AgentProgram? _agent = AgentProgram.claude;

  @override
  void dispose() {
    _name.dispose();
    _folder.dispose();
    super.dispose();
  }

  void _create() {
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
          initialValue: _agent,
          decoration: const InputDecoration(labelText: 'Agent'),
          items: [
            const DropdownMenuItem(child: Text('None')),
            for (final kind in AgentProgram.values)
              DropdownMenuItem(value: kind, child: Text(kind.label)),
          ],
          onChanged: (v) => setState(() => _agent = v),
        ),
      ],
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      FilledButton(onPressed: _create, child: const Text('Create')),
    ],
  );
}
