import 'package:flutter/foundation.dart';

/// Tells the links that the network may have changed under them: the app
/// came back to the front, or the device's network changed. The
/// connectors ping their connections ([SshConnector.checkLinks]), and a
/// herdr link that waits to retry tries at once.
class LinkWake extends ChangeNotifier {
  void wake() => notifyListeners();
}
