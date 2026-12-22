import 'dart:io';

/// Whether a process of this user runs with [marker] in its environment,
/// as one started with a test's throwaway profile does.
///
/// A process can end while `/proc` is listed: `listSync` then throws for
/// the whole listing, about once in a hundred listings while processes come
/// and go. The stream skips that entry and goes on.
Future<bool> runningWith(String marker) async {
  final dirs = Directory('/proc').list().handleError(
    (Object _) {},
    test: (e) => e is FileSystemException,
  );
  await for (final dir in dirs) {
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
