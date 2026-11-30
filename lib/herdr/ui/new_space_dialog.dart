import 'package:flutter/material.dart';

/// What the user asked for in [newSpaceDialog].
typedef NewSpace = ({String name, String? folder, bool withClaude});

/// Asks for a new space: its name and folder, both optional, and whether
/// Claude Code starts in it. Null when the user cancels.
Future<NewSpace?> newSpaceDialog(BuildContext context) =>
    showDialog<NewSpace>(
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
  var _withClaude = true;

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
      withClaude: _withClaude,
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
        CheckboxListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Start Claude Code in it'),
          value: _withClaude,
          onChanged: (v) => setState(() => _withClaude = v ?? false),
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
