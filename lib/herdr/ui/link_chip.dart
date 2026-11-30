import '../../ssh/ssh_connector.dart';
import '../../ui/link_status.dart';
import '../../ui/palette.dart';
import '../herdr_connection.dart';

/// The chip for the state of a herdr link.
LinkChip herdrLinkChip(LinkState state) => switch (state) {
  LinkOffline() => const LinkChip('offline', Graphite.dim),
  LinkConnecting() => const LinkChip('connecting', Graphite.yellow),
  LinkSyncing() => const LinkChip('syncing', Graphite.yellow),
  LinkLive() => const LinkChip('live', Graphite.green),
  LinkReconnecting() => const LinkChip('retrying', Graphite.yellow),
  LinkNoServer() => const LinkChip('no herdr', Graphite.red),
  LinkFailed() => const LinkChip('failed', Graphite.red),
};

/// Why a link stopped trying, with [retry] where trying again can help:
/// these states never try again by themselves. Null in the other states.
/// [server] names herdr or the Herdr app, [pc] the PC.
StatusBanner? linkStoppedBanner(
  LinkState state, {
  required String server,
  required String pc,
  required void Function() retry,
}) {
  final action = ('Retry', retry);
  return switch (state) {
    LinkOffline() ||
    LinkConnecting() ||
    LinkSyncing() ||
    LinkLive() ||
    LinkReconnecting() => null,
    LinkNoServer(:final cause) => StatusBanner(
      '$server is not running on $pc.',
      detail: '$cause',
      action: action,
    ),
    LinkFailed(cause: final SshConnectException error) => sshFailureBanner(
      error,
      action,
    ),
    LinkFailed(cause: final ArgumentError cause) => StatusBanner(
      'The session set for $pc is not a valid $server session name.',
      detail: '$cause',
    ),
    LinkFailed(:final cause) => StatusBanner(
      '$server on $pc sent something this app cannot read.',
      detail: '$cause',
      action: action,
    ),
  };
}
