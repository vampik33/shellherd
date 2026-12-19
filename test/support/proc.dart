import 'dart:io';

/// Whether a process of this user runs with [marker] in its environment,
/// as one started with a test's throwaway profile does.
bool runningWith(String marker) {
  for (final dir in Directory('/proc').listSync()) {
    if (int.tryParse(dir.uri.pathSegments.where((s) => s.isNotEmpty).last) ==
        null) {
      continue;
    }
    try {
      final environ = File('${dir.path}/environ').readAsStringSync();
      if (environ.contains(marker)) return true;
    } on FileSystemException {
      // Another user's, or gone.
    }
  }
  return false;
}
