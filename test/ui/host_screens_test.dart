/// The host list and the host form on real temporary files, with an
/// in-memory key store.
@Timeout(Duration(seconds: 60))
library;

import 'dart:async';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart' show OpenSSHKeyPair, SSHKeyPair;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/app.dart';
import 'package:shellherd/herdr/ui/herdr_screen.dart';
import 'package:shellherd/herdr/ui/pane_screen.dart';
import 'package:shellherd/notify/notifier.dart';
import 'package:shellherd/notify/notify_control.dart';
import 'package:shellherd/herdr/api/herdr_client.dart';
import 'package:shellherd/ssh/host.dart';
import 'package:shellherd/ssh/json_file.dart';
import 'package:shellherd/ssh/known_hosts.dart';
import 'package:shellherd/ssh/secret_store.dart';
import 'package:shellherd/ssh/ssh_connector.dart';
import 'package:shellherd/ssh/ssh_pool.dart';
import 'package:shellherd/terminal/terminal_screen.dart';
import 'package:shellherd/ui/host_form_screen.dart';
import 'package:shellherd/ui/host_list_screen.dart';

import '../support/live_widgets.dart';
import '../support/memory_secret_store.dart';
import '../support/poll.dart' as poll;

/// Records the calls; [allowed] is what sync answers.
class _FakeNotify implements NotifyControl {
  final syncs = <bool>[];
  final panes = <(PaneTarget, bool)>[];
  var allowed = true;

  @override
  Future<bool> sync({bool ask = false}) async {
    syncs.add(ask);
    return allowed;
  }

  @override
  void paneShown(PaneTarget pane, bool shown) => panes.add((pane, shown));
}

void main() {
  LiveTestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late _ControlledSecrets secrets;
  late _ControlledHosts hosts;
  late AppServices services;
  late _FakeNotify notify;

  /// The probe's answer by address; an address with none is offline.
  late Map<String, Future<bool> Function()> probeAnswers;
  late List<String> probed;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('shellherd-ui-');
    secrets = _ControlledSecrets();
    hosts = _ControlledHosts(JsonFile(File('${dir.path}/hosts.json')));
    services = AppServices(dataDir: dir, secrets: secrets, hosts: hosts);
    notify = _FakeNotify();
    services.notify = notify;
    probeAnswers = {};
    probed = [];
    services.probeHost = (address, port) {
      probed.add('$address:$port');
      return probeAnswers[address]?.call() ?? Future.value(false);
    };
  });
  tearDown(() async {
    // A form that closed with the test may still delete an unsaved key,
    // which also writes the keystore's list in dir.
    await pumpEventQueue();
    await services.keys.leftNames();
    await dir.delete(recursive: true);
  });

  const trusted = HostKey('ssh-ed25519', 'SHA256:the-server');

  /// Saves a host with a real generated key.
  Future<Host> savedHost({
    String id = 'h1',
    String address = 'pc.example',
    int port = 22,
    String? herdrSession,
    bool mosh = false,
  }) async {
    final host = Host(
      id: id,
      label: 'label-$id',
      address: address,
      port: port,
      user: 'dev',
      keyId: await services.keys.generate(),
      herdrSession: herdrSession,
      mosh: mosh,
    );
    await services.hosts.save(host);
    await services.keys.inUse(keyId: host.keyId);
    return host;
  }

  /// What the next start of the app does with the keys and passwords left:
  /// this process no longer runs then.
  Future<void> nextStart() async {
    final later = AppServices(
      dataDir: dir,
      secrets: secrets,
      hosts: hosts,
      processRunning: (_) => false,
    );
    await later.deleteLeft(await later.leftSecrets());
  }

  Future<void> pumpApp(WidgetTester tester) async {
    await tester.pumpWidget(ShellherdApp(services));
    await until(
      tester,
      () => find.byType(CircularProgressIndicator).evaluate().isEmpty,
      'loaded list',
    );
  }

  Future<void> tapOn(WidgetTester tester, Finder finder) async {
    await tester.ensureVisible(finder);
    await tester.pump();
    await tester.tap(finder);
    await tester.pump();
  }

  Future<void> tapText(WidgetTester tester, String text) =>
      tapOn(tester, find.text(text).last);

  Future<void> openAddForm(WidgetTester tester) async {
    await tester.tap(find.byTooltip('Add host'));
    await untilFound(tester, hostField('Label'));
  }

  Future<void> fillForm(WidgetTester tester, {String port = '22'}) async {
    await tester.enterText(hostField('Label'), ' workbox ');
    await tester.enterText(hostField('Address'), 'pc.example');
    await tester.enterText(hostField('Port'), port);
    await tester.enterText(hostField('User'), 'dev');
    await tester.pump();
  }

  Finder publicLine() => find.textContaining('ssh-ed25519 AAAA');

  Future<void> openEdit(WidgetTester tester, Host host) async {
    await tester.tap(find.byTooltip('Edit ${host.label}'));
    await untilFound(tester, publicLine());
  }

  String pemOf(String id) => secrets.values['ssh-key.$id']!;

  Future<void> choose(WidgetTester tester, String login) => tapOn(
    tester,
    find.descendant(
      of: find.byType(SegmentedButton<SshAuth>),
      matching: find.text(login),
    ),
  );

  testWidgets('adds a host: a key is required, and the line is shown', (
    tester,
  ) async {
    await pumpApp(tester);
    expect(find.text('No hosts yet. Add your PC.'), findsOneWidget);

    await openAddForm(tester);
    await fillForm(tester, port: '2222');
    await tapText(tester, 'Save');
    await untilFound(tester, find.text('Generate or import a key first.'));
    expect(await services.hosts.list(), isEmpty);

    await tapText(tester, 'Generate key');
    await untilFound(tester, publicLine());
    expect(find.text('Generate or import a key first.'), findsNothing);
    await tapText(tester, 'Save');
    await untilFound(tester, find.text('dev@pc.example:2222'));
    await untilGone(tester, hostField('Label'));
    expect(find.text('workbox'), findsOneWidget, reason: 'trimmed');

    final saved = (await services.hosts.list()).single;
    expect(saved.port, 2222);
    expect(await services.keys.identities(saved.keyId!), hasLength(1));
    expect(await services.keys.ids(), [saved.keyId]);
  });

  testWidgets('rejects empty fields and a bad port', (tester) async {
    await pumpApp(tester);
    await openAddForm(tester);
    await tester.enterText(hostField('Port'), '70000');
    await tapText(tester, 'Save');
    await untilFound(tester, find.text('1 to 65535'));
    expect(find.text('Required'), findsNWidgets(3));
    expect(await services.hosts.list(), isEmpty);
  });

  testWidgets('leaving the form deletes a key made in it', (tester) async {
    await pumpApp(tester);
    await openAddForm(tester);
    await tapText(tester, 'Generate key');
    await untilFound(tester, publicLine());
    expect(await services.keys.ids(), hasLength(1));

    await tester.tap(find.byType(BackButton));
    await untilGone(tester, hostField('Label'));
    await until(
      tester,
      () => secrets.values.isEmpty,
      'the unsaved key to be deleted',
    );
    expect(await services.hosts.list(), isEmpty);
  });

  testWidgets('a second generate replaces the unsaved key', (tester) async {
    await pumpApp(tester);
    await openAddForm(tester);
    await tapText(tester, 'Generate key');
    await untilFound(tester, publicLine());
    final first = (await services.keys.ids()).single;

    await tapText(tester, 'Generate key');
    await untilFound(tester, find.text('Replace'));
    await tapText(tester, 'Replace');
    await until(
      tester,
      () =>
          secrets.values.length == 1 &&
          !secrets.values.containsKey('ssh-key.$first'),
      'the first key to be replaced',
    );
  });

  testWidgets('an edit keeps the fields the form does not show', (
    tester,
  ) async {
    final host = await savedHost(herdrSession: 'main', mosh: true);
    await pumpApp(tester);
    await openEdit(tester, host);
    await tester.enterText(hostField('Label'), 'renamed');
    await tapText(tester, 'Save');
    await untilGone(tester, hostField('Label'));

    final saved = (await services.hosts.list()).single;
    expect(saved.id, host.id);
    expect(saved.keyId, host.keyId);
    expect(saved.herdrSession, 'main');
    expect(saved.mosh, isTrue);
  });

  testWidgets('mosh: the switch shows the server command', (tester) async {
    final host = await savedHost();
    await pumpApp(tester);
    await openEdit(tester, host);
    expect(hostField('mosh-server command'), findsNothing);
    final moshSwitch = find.widgetWithText(SwitchListTile, 'Mosh');
    await tester.ensureVisible(moshSwitch);
    await tester.tap(moshSwitch);
    await tester.pump();
    await tester.enterText(
      hostField('mosh-server command'),
      ' ~/bin/mosh-server ',
    );
    await tapText(tester, 'Save');
    await untilGone(tester, hostField('Label'));
    final saved = (await services.hosts.list()).single;
    expect(saved.mosh, isTrue);
    expect(saved.moshServer, '~/bin/mosh-server');
  });

  for (final mosh in [false, true]) {
    testWidgets('the one terminal button opens ${mosh ? 'mosh' : 'SSH'} when '
        'the host has mosh ${mosh ? 'on' : 'off'}', (tester) async {
      // Port 1 refuses at once.
      final host = await savedHost(address: '127.0.0.1', port: 1, mosh: mosh);
      await pumpApp(tester);
      await untilFound(tester, find.byTooltip('Terminal on ${host.label}'));
      expect(find.byIcon(Icons.terminal), findsOneWidget);
      await tester.tap(find.byTooltip('Terminal on ${host.label}'));
      await untilFound(tester, find.byType(TerminalScreen));
      expect(
        tester.widget<TerminalScreen>(find.byType(TerminalScreen)).mosh,
        mosh,
      );
    });
  }

  testWidgets('the Herdr app is a choice of the host, kept on edit', (
    tester,
  ) async {
    final host = await savedHost();
    await pumpApp(tester);
    await openEdit(tester, host);
    final choice = find.descendant(
      of: find.byType(SegmentedButton<HerdrKind>),
      matching: find.text('Herdr app'),
    );
    await tester.ensureVisible(choice);
    await tapOn(tester, choice);
    expect(find.textContaining('Herdr desktop app'), findsOneWidget);
    await tapText(tester, 'Save');
    await untilGone(tester, hostField('Label'));
    expect((await services.hosts.list()).single.herdrKind, HerdrKind.herdrApp);

    await openEdit(tester, host);
    await tester.enterText(hostField('Label'), 'renamed');
    await tapText(tester, 'Save');
    await untilGone(tester, hostField('Label'));
    expect((await services.hosts.list()).single.herdrKind, HerdrKind.herdrApp);
  });

  testWidgets('mosh: an empty server command is the default', (tester) async {
    final host = await savedHost(mosh: true);
    await pumpApp(tester);
    await openEdit(tester, host);
    await tester.enterText(hostField('mosh-server command'), '  ');
    await tapText(tester, 'Save');
    await untilGone(tester, hostField('Label'));
    expect((await services.hosts.list()).single.moshServer, 'mosh-server');
  });

  group('notify', () {
    Finder notifySwitch() => find.widgetWithText(SwitchListTile, 'Notify');

    Future<void> saveWithNotifyOn(WidgetTester tester, Host host) async {
      await openEdit(tester, host);
      await tester.ensureVisible(notifySwitch());
      await tester.tap(notifySwitch());
      await tester.pump();
      await tapText(tester, 'Save');
    }

    testWidgets('is off for a new host', (tester) async {
      await pumpApp(tester);
      await openAddForm(tester);
      expect(tester.widget<SwitchListTile>(notifySwitch()).value, isFalse);
      await fillForm(tester);
      await tapText(tester, 'Generate key');
      await untilFound(tester, publicLine());
      await tapText(tester, 'Save');
      await untilGone(tester, hostField('Label'));
      expect((await services.hosts.list()).single.notify, isFalse);
      expect(notify.syncs, [false], reason: 'no permission prompt');
    });

    testWidgets('on saves it, and asks to allow notifications', (tester) async {
      final host = await savedHost();
      await pumpApp(tester);
      await saveWithNotifyOn(tester, host);
      await untilGone(tester, hostField('Label'));
      expect((await services.hosts.list()).single.notify, isTrue);
      expect(notify.syncs, [true]);
    });

    testWidgets('says so when the system does not allow notifications', (
      tester,
    ) async {
      final host = await savedHost();
      notify.allowed = false;
      await pumpApp(tester);
      await saveWithNotifyOn(tester, host);
      await untilFound(
        tester,
        find.text(
          'Notifications are off for shellherd in the system settings.',
        ),
      );
      expect((await services.hosts.list()).single.notify, isTrue);
    });

    testWidgets('a tapped notification opens its pane over the screens open '
        'now', (tester) async {
      // Port 1 refuses at once: the screens show no link.
      final host = await savedHost(address: '127.0.0.1', port: 1);
      await pumpApp(tester);
      await openEdit(tester, host);
      unawaited(services.openPane(PaneTarget(host.id, 'w1:p2')));
      await untilFound(tester, find.byType(PaneScreen));
      expect(hostField('Label'), findsNothing, reason: 'the form is gone');
      expect(
        tester.widget<PaneScreen>(find.byType(PaneScreen)).paneId,
        'w1:p2',
      );
      expect(notify.panes, [(PaneTarget(host.id, 'w1:p2'), true)]);
      await tester.pageBack();
      await untilGone(tester, find.byType(PaneScreen));
      expect(find.byType(HerdrScreen), findsOneWidget);
      expect(notify.panes.last, (PaneTarget(host.id, 'w1:p2'), false));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('a newly trusted server key updates the watchers', (
      tester,
    ) async {
      final host = await savedHost();
      services.connector.onTrusted!(host);
      await tester.pump();
      expect(notify.syncs, [false], reason: 'no permission prompt');
    });

    testWidgets('a notification of a removed host opens nothing', (
      tester,
    ) async {
      await pumpApp(tester);
      await services.openPane(const PaneTarget('gone', 'w1:p1'));
      await tester.pump();
      expect(find.byType(HerdrScreen), findsNothing);
    });
  });

  testWidgets('Save deletes the key that a new one replaced', (tester) async {
    final host = await savedHost();
    await pumpApp(tester);
    await openEdit(tester, host);
    await tapText(tester, 'Generate key');
    await untilFound(tester, find.text('Replace'));
    await tapText(tester, 'Replace');
    await until(tester, () => secrets.values.length == 2, 'the new key');
    await until(
      tester,
      () => find.text('Replace').evaluate().isEmpty,
      'the dialog to close',
    );
    await tapText(tester, 'Save');
    await untilGone(tester, hostField('Label'));

    final saved = (await services.hosts.list()).single;
    expect(saved.keyId, isNot(host.keyId));
    await until(tester, () => secrets.values.length == 1, 'the old key gone');
    expect(await services.keys.ids(), [saved.keyId]);
  });

  testWidgets('a Save whose old key cannot be deleted says what is saved and '
      'what is left', (tester) async {
    final host = await savedHost();
    await pumpApp(tester);
    await openEdit(tester, host);
    await tapText(tester, 'Generate key');
    await untilFound(tester, find.text('Replace'));
    await tapText(tester, 'Replace');
    await until(tester, () => secrets.values.length == 2, 'the new key');
    await untilGone(tester, find.text('Replace'));
    secrets.failDeletes = true;
    await tapText(tester, 'Save');
    await untilFound(
      tester,
      find.text('Saved label-h1, but cannot delete its old private key.'),
    );
    await untilGone(tester, hostField('Label'));
    secrets.failDeletes = false;
    final saved = (await services.hosts.list()).single;
    expect(saved.keyId, isNot(host.keyId));
    expect(
      await services.keys.ids(),
      unorderedEquals([host.keyId, saved.keyId]),
    );
    // The next start deletes it.
    await nextStart();
    expect(await services.keys.ids(), [saved.keyId]);
  });

  group('a form whose host changed since it opened', () {
    /// Opens two forms on [host]; the one on top renames it and saves.
    Future<void> renameFromAnotherForm(WidgetTester tester, Host host) async {
      final navigator = services.navigatorKey.currentState!;
      for (var i = 0; i < 2; i++) {
        unawaited(
          navigator.push(
            MaterialPageRoute<void>(
              builder: (_) => HostFormScreen(services, host: host),
            ),
          ),
        );
      }
      // The form below is offstage once the one on top is in.
      await until(
        tester,
        () =>
            hostField('Label').evaluate().length == 1 &&
            publicLine().evaluate().isNotEmpty,
        'the form on top',
      );
      await tester.enterText(hostField('Label'), 'renamed');
      await tapText(tester, 'Save');
      await until(
        tester,
        () =>
            hostField('Label').evaluate().length == 1 &&
            find.widgetWithText(TextFormField, host.label).evaluate().isNotEmpty,
        'the form below',
      );
    }

    testWidgets('saves nothing, and its new key goes when it is left', (
      tester,
    ) async {
      final host = await savedHost();
      await pumpApp(tester);
      await renameFromAnotherForm(tester, host);
      await tapText(tester, 'Generate key');
      await untilFound(tester, find.text('Replace'));
      await tapText(tester, 'Replace');
      await until(tester, () => secrets.values.length == 2, 'the new key');
      await untilGone(tester, find.text('Replace'));
      await tapText(tester, 'Save');
      await untilFound(tester, find.textContaining('changed since'));
      final saved = (await services.hosts.list()).single;
      expect(saved.label, 'renamed');
      expect(saved.keyId, host.keyId);

      await tester.tap(find.byType(BackButton));
      await untilGone(tester, hostField('Label'));
      await until(tester, () => secrets.values.length == 1, 'the new key gone');
      expect(await services.keys.ids(), [host.keyId]);
    });

    testWidgets('removes nothing', (tester) async {
      final host = await savedHost();
      await pumpApp(tester);
      await renameFromAnotherForm(tester, host);
      await tester.tap(find.byTooltip('Remove host'));
      await untilFound(tester, find.text('Remove'));
      await tapText(tester, 'Remove');
      await untilFound(tester, find.textContaining('changed since'));
      expect((await services.hosts.list()).single.label, 'renamed');
      expect(await services.keys.ids(), [host.keyId]);
    });
  });

  testWidgets('leaving an edit keeps the old key and drops the new one', (
    tester,
  ) async {
    final host = await savedHost();
    await pumpApp(tester);
    await openEdit(tester, host);
    await tapText(tester, 'Generate key');
    await tapText(tester, 'Replace');
    await until(tester, () => secrets.values.length == 2, 'the new key');
    await untilGone(tester, find.text('Replace'));

    await tester.tap(find.byType(BackButton));
    await untilGone(tester, hostField('Label'));
    await until(tester, () => secrets.values.length == 1, 'the new key gone');
    expect(await services.keys.ids(), [host.keyId]);
    expect((await services.hosts.list()).single.keyId, host.keyId);
  });

  Finder button(String text) => find.widgetWithText(OutlinedButton, text);
  bool enabled(WidgetTester tester, String text) =>
      tester.widget<OutlinedButton>(button(text)).onPressed != null;
  Finder saveButton() => find.widgetWithText(TextButton, 'Save');

  testWidgets('no action runs until the saved key has loaded', (tester) async {
    final host = await savedHost();
    final gate = secrets.readGate = Completer<void>();
    await pumpApp(tester);
    await tester.tap(find.byTooltip('Edit ${host.label}'));
    await untilFound(tester, button('Generate key'));

    expect(enabled(tester, 'Generate key'), isFalse);
    expect(enabled(tester, 'Import key'), isFalse);
    expect(tester.widget<TextButton>(saveButton()).onPressed, isNull);
    expect(
      tester
          .widget<IconButton>(
            find.widgetWithIcon(IconButton, Icons.delete_outline),
          )
          .onPressed,
      isNull,
    );

    secrets.readGate = null;
    gate.complete();
    await untilFound(tester, publicLine());
    await tester.pump();
    expect(enabled(tester, 'Generate key'), isTrue);
    expect(tester.widget<TextButton>(saveButton()).onPressed, isNotNull);
  });

  testWidgets('the form can be left while the saved key loads', (tester) async {
    final host = await savedHost();
    final gate = secrets.readGate = Completer<void>();
    await pumpApp(tester);
    await tester.tap(find.byTooltip('Edit ${host.label}'));
    await untilFound(tester, button('Generate key'));
    await tester.tap(find.byType(BackButton));
    await untilGone(tester, hostField('Label'));
    secrets.readGate = null;
    gate.complete();
    expect(await services.keys.ids(), [host.keyId]);
  });

  testWidgets('a failed read of a new key deletes both unsaved keys on leave', (
    tester,
  ) async {
    await pumpApp(tester);
    await openAddForm(tester);
    await tapText(tester, 'Generate key');
    await untilFound(tester, publicLine());
    final firstLine = tester
        .widget<SelectableText>(find.byType(SelectableText))
        .data;

    secrets.failReads = true;
    await tapText(tester, 'Generate key');
    await untilFound(tester, find.text('Replace'));
    await tapText(tester, 'Replace');
    await untilFound(tester, find.textContaining('Cannot store the key'));
    secrets.failReads = false;
    expect(secrets.values, hasLength(2));
    expect(
      tester.widget<SelectableText>(find.byType(SelectableText)).data,
      firstLine,
      reason: 'the first key stays selected',
    );

    await tester.tap(find.byType(BackButton));
    await untilGone(tester, hostField('Label'));
    await until(tester, () => secrets.values.isEmpty, 'both keys deleted');
  });

  testWidgets('a failed delete of the old unsaved key is retried at the end', (
    tester,
  ) async {
    await pumpApp(tester);
    await openAddForm(tester);
    await fillForm(tester);
    await tapText(tester, 'Generate key');
    await untilFound(tester, publicLine());

    secrets.failDeletes = true;
    await tapText(tester, 'Generate key');
    await untilFound(tester, find.text('Replace'));
    await tapText(tester, 'Replace');
    await untilFound(tester, find.textContaining('Cannot store the key'));
    secrets.failDeletes = false;
    expect(secrets.values, hasLength(2));

    await tapText(tester, 'Save');
    await untilGone(tester, hostField('Label'));
    await until(tester, () => secrets.values.length == 1, 'the old key gone');
    final saved = (await services.hosts.list()).single;
    expect(await services.keys.ids(), [saved.keyId]);
  });

  group('a tapped notification during an action', () {
    /// What openPane does to the screens open now: it pops them all, also
    /// a form that is busy.
    void popToList() =>
        services.navigatorKey.currentState!.popUntil((r) => r.isFirst);

    Future<void> release(WidgetTester tester, Completer<void> gate) async {
      secrets.writeGate = null;
      gate.complete();
      await until(tester, () => secrets.waitingWrites == 0, 'the write');
    }

    testWidgets('leaves no key that Generate was storing', (tester) async {
      await pumpApp(tester);
      await openAddForm(tester);
      final gate = secrets.writeGate = Completer<void>();
      await tapText(tester, 'Generate key');
      await until(tester, () => secrets.waitingWrites == 1, 'the key write');
      popToList();
      await untilGone(tester, hostField('Label'));
      await release(tester, gate);
      await until(tester, () => secrets.values.isEmpty, 'the key deleted');
    });

    testWidgets('leaves no key that Import was storing', (tester) async {
      final id = await services.keys.generate();
      final pem = pemOf(id);
      await services.keys.delete(id);
      await pumpApp(tester);
      await openAddForm(tester);
      await tapText(tester, 'Import key');
      await untilFound(tester, find.text('Private key (PEM text)'));
      await tester.enterText(
        find.widgetWithText(TextField, 'Private key (PEM text)'),
        pem,
      );
      final gate = secrets.writeGate = Completer<void>();
      await tapText(tester, 'Import');
      await until(tester, () => secrets.waitingWrites == 1, 'the key write');
      popToList();
      await untilGone(tester, hostField('Label'));
      await release(tester, gate);
      await until(tester, () => secrets.values.isEmpty, 'the key deleted');
    });

    testWidgets('keeps the new key of a host that Save was saving', (
      tester,
    ) async {
      final host = await savedHost();
      await pumpApp(tester);
      await openEdit(tester, host);
      await tapText(tester, 'Generate key');
      await untilFound(tester, find.text('Replace'));
      await tapText(tester, 'Replace');
      await until(tester, () => secrets.values.length == 2, 'the new key');
      await untilGone(tester, find.text('Replace'));
      final newKey = (await services.keys.ids()).singleWhere(
        (id) => id != host.keyId,
      );

      final gate = hosts.gate = Completer<void>();
      await tapText(tester, 'Save');
      await until(tester, () => hosts.waiting == 1, 'the save to start');
      popToList();
      await untilGone(tester, hostField('Label'));
      hosts.gate = null;
      gate.complete();
      await until(tester, () => hosts.waiting == 0, 'the save');
      await until(
        tester,
        () =>
            secrets.values.length == 1 &&
            secrets.values.containsKey('ssh-key.$newKey'),
        'only the new key left',
      );
      expect((await services.hosts.list()).single.keyId, newKey);
    });
  });

  group('a tapped notification while the form slides out', () {
    // openPane pops the form and a dialog over it and pushes the pane at
    // once; the popped routes stay mounted while they slide out.
    Future<Host> unreachable() => savedHost(address: '127.0.0.1', port: 1);

    /// Taps a notification of [host] and returns, with no frame drawn,
    /// once it has popped the route of [onRoute]: that route slides out
    /// from the next frame on. Returns the element found.
    Future<Element> tapNotification(Host host, Finder onRoute) async {
      final element = onRoute.evaluate().single;
      final route = ModalRoute.of(element)!;
      unawaited(services.openPane(PaneTarget(host.id, 'w1:p1')));
      await poll.until(() => !route.isCurrent, 'the notification');
      return element;
    }

    /// Lets the held action end before the next frame, and checks that
    /// [element] was still mounted then, as it is while it slides out.
    Future<void> endsNow(
      Element element,
      bool Function() done,
      String what,
    ) async {
      await poll.until(done, what);
      await Future<void>.delayed(Duration.zero);
      expect(element.mounted, isTrue, reason: 'the old route slides out');
    }

    Future<void> paneStays(WidgetTester tester) async {
      await untilGone(tester, hostField('Label'));
      await untilFound(tester, find.byType(PaneScreen));
      expect(find.byType(HerdrScreen, skipOffstage: false), findsOneWidget);
    }

    testWidgets('an import that ends then deletes its key and pops nothing', (
      tester,
    ) async {
      final host = await unreachable();
      final id = await services.keys.generate();
      final pem = pemOf(id);
      await services.keys.delete(id);
      await pumpApp(tester);
      await openAddForm(tester);
      await tapText(tester, 'Import key');
      await untilFound(tester, find.text('Private key (PEM text)'));
      await tester.enterText(
        find.widgetWithText(TextField, 'Private key (PEM text)'),
        pem,
      );
      final gate = secrets.writeGate = Completer<void>();
      await tapText(tester, 'Import');
      await until(tester, () => secrets.waitingWrites == 1, 'the key write');
      final dialog = await tapNotification(
        host,
        find.text('Private key (PEM text)'),
      );
      secrets.writeGate = null;
      gate.complete();
      await endsNow(dialog, () => secrets.waitingWrites == 0, 'the write');
      await paneStays(tester);
      await until(
        tester,
        () => secrets.values.keys.toSet().difference({
          'ssh-key.${host.keyId}',
        }).isEmpty,
        'only the key of the saved host',
      );
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('a save that ends then pops nothing', (tester) async {
      final host = await unreachable();
      await pumpApp(tester);
      await openEdit(tester, host);
      await tester.enterText(hostField('Label'), 'renamed');
      final gate = hosts.gate = Completer<void>();
      await tapText(tester, 'Save');
      await until(tester, () => hosts.waiting == 1, 'the save');
      final form = await tapNotification(host, hostField('Label'));
      hosts.gate = null;
      gate.complete();
      await endsNow(form, () => notify.syncs.isNotEmpty, 'the end of the save');
      await paneStays(tester);
      expect((await services.hosts.list()).single.label, 'renamed');
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('a remove that ends then pops nothing', (tester) async {
      final host = await unreachable();
      await pumpApp(tester);
      await openEdit(tester, host);
      await tester.tap(find.byTooltip('Remove host'));
      await untilFound(tester, find.text('Remove'));
      final gate = hosts.gate = Completer<void>();
      await tapText(tester, 'Remove');
      await until(tester, () => hosts.waiting == 1, 'the remove');
      final form = await tapNotification(host, hostField('Label'));
      hosts.gate = null;
      gate.complete();
      await endsNow(form, () => notify.syncs.isNotEmpty, 'the end');
      await paneStays(tester);
      expect(await services.hosts.list(), isEmpty);
      await tester.pumpWidget(const SizedBox());
    });
  });

  group('a prompt over the form while an action ends', () {
    // A connection that is still on its way can show its host key prompt on
    // the root navigator, over the form and its dialogs.
    void cover() => unawaited(
      showDialog<void>(
        context: services.navigatorKey.currentContext!,
        builder: (_) => const AlertDialog(title: Text('A prompt')),
      ),
    );

    Future<void> uncover(WidgetTester tester) async {
      services.navigatorKey.currentState!.pop();
      await untilGone(tester, find.text('A prompt'));
    }

    testWidgets('an import that ends under it gives the key to the form', (
      tester,
    ) async {
      final id = await services.keys.generate();
      final pem = pemOf(id);
      final line = await services.keys.publicLine(id);
      await services.keys.delete(id);
      await pumpApp(tester);
      await openAddForm(tester);
      await tapText(tester, 'Import key');
      await untilFound(tester, find.text('Private key (PEM text)'));
      await tester.enterText(
        find.widgetWithText(TextField, 'Private key (PEM text)'),
        pem,
      );
      final gate = secrets.writeGate = Completer<void>();
      await tapText(tester, 'Import');
      await until(tester, () => secrets.waitingWrites == 1, 'the key write');
      cover();
      await untilFound(tester, find.text('A prompt'));
      secrets.writeGate = null;
      gate.complete();
      await until(tester, () => secrets.waitingWrites == 0, 'the key write');
      await uncover(tester);
      await untilFound(tester, find.text(line));
      expect(find.text('Private key (PEM text)'), findsNothing);
      expect(await services.keys.ids(), hasLength(1));
    });

    testWidgets('a save that ends under it closes the form', (tester) async {
      final host = await savedHost();
      await pumpApp(tester);
      await openEdit(tester, host);
      await tester.enterText(hostField('Label'), 'renamed');
      final gate = hosts.gate = Completer<void>();
      await tapText(tester, 'Save');
      await until(tester, () => hosts.waiting == 1, 'the save');
      cover();
      await untilFound(tester, find.text('A prompt'));
      hosts.gate = null;
      gate.complete();
      await until(tester, () => notify.syncs.isNotEmpty, 'the end of the save');
      await uncover(tester);
      await untilGone(tester, hostField('Label'));
      expect(find.byType(HostListScreen), findsOneWidget);
      expect((await services.hosts.list()).single.label, 'renamed');
    });

    testWidgets('a remove that ends under it closes the form', (tester) async {
      final host = await savedHost();
      await pumpApp(tester);
      await openEdit(tester, host);
      await tester.tap(find.byTooltip('Remove host'));
      await untilFound(tester, find.text('Remove'));
      final gate = hosts.gate = Completer<void>();
      await tapText(tester, 'Remove');
      await until(tester, () => hosts.waiting == 1, 'the remove');
      cover();
      await untilFound(tester, find.text('A prompt'));
      hosts.gate = null;
      gate.complete();
      await until(
        tester,
        () => notify.syncs.isNotEmpty,
        'the end of the remove',
      );
      await uncover(tester);
      await untilFound(tester, find.text('No hosts yet. Add your PC.'));
      expect(hostField('Label'), findsNothing);
    });
  });

  group('import', () {
    Future<void> openImport(WidgetTester tester) async {
      await tapText(tester, 'Import key');
      await untilFound(tester, find.text('Private key (PEM text)'));
    }

    Finder pemField() =>
        find.widgetWithText(TextField, 'Private key (PEM text)');

    testWidgets('a bad text shows a message that does not quote it', (
      tester,
    ) async {
      await pumpApp(tester);
      await openAddForm(tester);
      await openImport(tester);
      await tester.enterText(pemField(), 'not-a-key-SENSITIVE');
      await tapText(tester, 'Import');
      await untilFound(tester, find.text('This is not a private key.'));
      expect(await services.keys.ids(), isEmpty);
    });

    testWidgets('a pasted key is used, with surrounding space removed', (
      tester,
    ) async {
      final id = await services.keys.generate();
      final pem = pemOf(id);
      final line = await services.keys.publicLine(id);
      await services.keys.delete(id);

      await pumpApp(tester);
      await openAddForm(tester);
      await openImport(tester);
      await tester.enterText(pemField(), '\n  $pem  \n');
      await tapText(tester, 'Import');
      await untilFound(tester, find.text(line));
      expect(await services.keys.ids(), hasLength(1));
    });

    Finder passphraseField() =>
        find.widgetWithText(TextField, 'Passphrase, if it has one');

    testWidgets('a kind of key it cannot read says so', (tester) async {
      await pumpApp(tester);
      await openAddForm(tester);
      await openImport(tester);
      await tester.enterText(
        pemField(),
        '-----BEGIN PRIVATE KEY-----\nAAAA\n-----END PRIVATE KEY-----',
      );
      await tapText(tester, 'Import');
      await untilFound(
        tester,
        find.textContaining('cannot read this kind of key'),
      );
      expect(await services.keys.ids(), isEmpty);
    });

    testWidgets('a key with a passphrase asks for it, and says when it is '
        'wrong', (tester) async {
      final id = await services.keys.generate();
      final pair = SSHKeyPair.fromPem(pemOf(id)).single as OpenSSHKeyPair;
      final line = await services.keys.publicLine(id);
      await services.keys.delete(id);

      await pumpApp(tester);
      await openAddForm(tester);
      await openImport(tester);
      await tester.enterText(
        pemField(),
        pair.toPem(passphrase: 'pass phrase', rounds: 2),
      );
      await tapText(tester, 'Import');
      await untilFound(
        tester,
        find.text('This key has a passphrase. Type it.'),
      );
      await tester.enterText(passphraseField(), 'wrong');
      await tapText(tester, 'Import');
      await untilFound(tester, find.text('The passphrase is wrong.'));
      expect(await services.keys.ids(), isEmpty);
      await tester.enterText(passphraseField(), 'pass phrase');
      await tapText(tester, 'Import');
      await untilFound(tester, find.text(line));
    });

    testWidgets('a passphrase typed for a key that has none is ignored', (
      tester,
    ) async {
      final id = await services.keys.generate();
      final pem = pemOf(id);
      final line = await services.keys.publicLine(id);
      await services.keys.delete(id);

      await pumpApp(tester);
      await openAddForm(tester);
      await openImport(tester);
      await tester.enterText(pemField(), pem);
      await tester.enterText(passphraseField(), 'typed anyway');
      await tapText(tester, 'Import');
      await untilFound(tester, find.text(line));
    });
  });

  testWidgets('Copy puts the public line on the clipboard', (tester) async {
    final copied = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied.add((call.arguments as Map)['text'] as String);
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    final host = await savedHost();
    await pumpApp(tester);
    await openEdit(tester, host);
    await tapText(tester, 'Copy');
    await untilFound(tester, find.text('Public line copied.'));
    expect(copied, [await services.keys.publicLine(host.keyId!)]);
  });

  testWidgets('a host whose key is missing says so and can get a new one', (
    tester,
  ) async {
    final host = await savedHost();
    await services.keys.delete(host.keyId!);
    await pumpApp(tester);
    await tester.tap(find.byTooltip('Edit ${host.label}'));
    await untilFound(
      tester,
      find.text('The saved key is missing. Make a new one.'),
    );
    await tapText(tester, 'Generate key');
    await untilFound(tester, publicLine());
    expect(find.text('Replace'), findsNothing, reason: 'nothing to replace');
  });

  testWidgets('an unreadable keystore locks the form and deletes nothing', (
    tester,
  ) async {
    final host = await savedHost();
    final saved = Map.of(secrets.values);
    secrets
      ..failReads = true
      ..readError = const SecretStoreException('locked');
    await pumpApp(tester);
    await tester.tap(find.byTooltip('Edit ${host.label}'));
    await untilFound(tester, find.textContaining('could not read the saved'));
    expect(find.text('The saved key is missing. Make a new one.'), findsNothing);
    expect(find.text('Generate key'), findsNothing);
    expect(
      tester.widget<TextButton>(find.widgetWithText(TextButton, 'Save')).onPressed,
      isNull,
    );
    await tester.pageBack();
    await untilGone(tester, hostField('Label'));
    expect(secrets.values, saved);
  });

  group('remove', () {
    Future<void> remove(WidgetTester tester, Host host) async {
      await openEdit(tester, host);
      await tester.tap(find.byTooltip('Remove host'));
      await untilFound(tester, find.text('Remove'));
      await tapText(tester, 'Remove');
      await untilGone(tester, hostField('Label'));
    }

    testWidgets('deletes the host, its key and the trusted server key', (
      tester,
    ) async {
      final host = await savedHost();
      await services.knownHosts.trust(host.address, 22, trusted);
      await pumpApp(tester);
      await remove(tester, host);
      await untilFound(tester, find.text('No hosts yet. Add your PC.'));
      expect(await services.hosts.list(), isEmpty);
      expect(await services.keys.ids(), isEmpty);
      expect(await services.knownHosts.lookup(host.address, 22), isNull);
      expect(notify.syncs, [false], reason: 'its watcher stops');
    });

    testWidgets('keeps the trusted key while another host uses the address', (
      tester,
    ) async {
      final host = await savedHost();
      final other = await savedHost(id: 'h2', address: 'PC.example');
      await services.knownHosts.trust(host.address, 22, trusted);
      await pumpApp(tester);
      await remove(tester, host);
      await untilGone(tester, find.text(host.label));
      expect(await services.knownHosts.lookup(host.address, 22), trusted);
      expect(await services.keys.ids(), [other.keyId]);
    });

    testWidgets('works while the keystore cannot read the host', (
      tester,
    ) async {
      final host = await savedHost();
      secrets
        ..failReads = true
        ..readError = const SecretStoreException('locked');
      await pumpApp(tester);
      await tester.tap(find.byTooltip('Edit ${host.label}'));
      await untilFound(tester, find.textContaining('could not read the saved'));
      await tester.tap(find.byTooltip('Remove host'));
      await untilFound(tester, find.text('Remove'));
      await tapText(tester, 'Remove');
      await untilGone(tester, hostField('Label'));
      expect(await services.hosts.list(), isEmpty);
      expect(secrets.values, isEmpty, reason: 'its key is deleted too');
    });

    testWidgets('a key that cannot be deleted does not stop the rest, and '
        'says so', (tester) async {
      final host = await savedHost();
      await services.knownHosts.trust(host.address, 22, trusted);
      await pumpApp(tester);
      secrets.failDeletes = true;
      await remove(tester, host);
      await untilFound(
        tester,
        find.text('Removed label-h1, but cannot delete its private key.'),
      );
      expect(await services.hosts.list(), isEmpty);
      expect(await services.knownHosts.lookup(host.address, 22), isNull);
      expect(notify.syncs, [false], reason: 'its watcher stops');
      expect(find.text('No hosts yet. Add your PC.'), findsOneWidget);
      secrets.failDeletes = false;
      await nextStart();
      expect(secrets.values, isEmpty, reason: 'the next start deletes it');
    });

    testWidgets('puts its key on the list before the host goes', (
      tester,
    ) async {
      final host = await savedHost();
      await pumpApp(tester);
      await openEdit(tester, host);
      final gate = hosts.gate = Completer<void>();
      await tester.tap(find.byTooltip('Remove host'));
      await untilFound(tester, find.text('Remove'));
      await tapText(tester, 'Remove');
      await until(tester, () => hosts.waiting == 1, 'the remove');
      // A crash now leaves the key to the next start.
      expect((await services.keys.leftNames()).keys, ['ssh-key.${host.keyId}']);
      hosts.gate = null;
      gate.complete();
      await untilGone(tester, hostField('Label'));
      expect(secrets.values, isEmpty);
      expect(await services.keys.leftNames(), isEmpty);
    });

    testWidgets('Cancel removes nothing', (tester) async {
      final host = await savedHost();
      await pumpApp(tester);
      await openEdit(tester, host);
      await tester.tap(find.byTooltip('Remove host'));
      await untilFound(tester, find.text('Remove'));
      await tapText(tester, 'Cancel');
      await untilGone(tester, find.text('Remove'));
      expect(await services.hosts.list(), hasLength(1));
      expect(await services.keys.ids(), [host.keyId]);
    });
  });

  group('password login', () {
    const kept = 'Saved. Leave empty to keep it.';

    Future<Host> savedPasswordHost({String password = 'old pw'}) async {
      final host = Host(
        id: 'p1',
        label: 'label-p1',
        address: 'pc.example',
        user: 'dev',
        auth: SshAuth.password,
      );
      await services.keys.savePassword(host.id, password);
      await services.hosts.save(host);
      await services.keys.inUse(passwordSlot: host.passwordSlot);
      return host;
    }

    Future<void> openPasswordEdit(WidgetTester tester, Host host) async {
      await tester.tap(find.byTooltip('Edit ${host.label}'));
      await untilFound(tester, find.text(kept));
    }

    testWidgets('a new host: the password goes to the keystore only', (
      tester,
    ) async {
      await pumpApp(tester);
      await openAddForm(tester);
      await fillForm(tester);
      await choose(tester, 'Password');
      expect(find.text('Generate key'), findsNothing);
      await tapText(tester, 'Save');
      await untilFound(tester, find.text('Required'));
      expect(await services.hosts.list(), isEmpty);

      await tester.enterText(hostField('Password'), 'hunter 2');
      await tapText(tester, 'Save');
      await untilGone(tester, hostField('Label'));

      final saved = (await services.hosts.list()).single;
      expect(saved.auth, SshAuth.password);
      expect(saved.keyId, isNull);
      expect(await services.keys.password(saved.passwordSlot!), 'hunter 2');
      expect(await services.keys.ids(), isEmpty);
      final file = File('${dir.path}/hosts.json').readAsStringSync();
      expect(file, isNot(contains('hunter')));
    });

    testWidgets('an edit keeps the saved password, or takes a new one', (
      tester,
    ) async {
      final host = await savedPasswordHost();
      await pumpApp(tester);
      await openPasswordEdit(tester, host);
      await tester.enterText(hostField('Label'), 'renamed');
      await tapText(tester, 'Save');
      await untilGone(tester, hostField('Label'));
      expect(await services.keys.password(host.id), 'old pw');

      await tester.tap(find.byTooltip('Edit renamed'));
      await untilFound(tester, find.text(kept));
      await tester.enterText(hostField('Password'), 'new pw');
      await tapText(tester, 'Save');
      await untilGone(tester, hostField('Label'));
      final saved = (await services.hosts.list()).single;
      expect(await services.keys.password(saved.passwordSlot!), 'new pw');
      expect(await services.keys.password(host.id), isNull);
    });

    testWidgets('while a new password is saved, the host as it was still '
        'reads its old one', (tester) async {
      final host = await savedPasswordHost();
      await pumpApp(tester);
      await openPasswordEdit(tester, host);
      await tester.enterText(hostField('Address'), 'new.example');
      await tester.enterText(hostField('Password'), 'new pw');
      final gate = hosts.gate = Completer<void>();
      await tapText(tester, 'Save');
      await until(tester, () => hosts.waiting == 1, 'the save');
      // What a watcher of the host as it was logs in to pc.example with.
      expect(await services.keys.password(host.id), 'old pw');
      // A crash now leaves the next start to sort out both slots.
      expect(await services.keys.leftNames(), hasLength(2));
      hosts.gate = null;
      gate.complete();
      await untilGone(tester, hostField('Label'));
      final saved = (await services.hosts.list()).single;
      expect(await services.keys.password(saved.passwordSlot!), 'new pw');
      expect(await services.keys.password(host.id), isNull);
      expect(secrets.values.keys, ['ssh-password.${saved.passwordSlot}']);
      expect(await services.keys.leftNames(), isEmpty);
    });

    testWidgets('saves the fields as they were when Save was tapped', (
      tester,
    ) async {
      final host = await savedPasswordHost();
      await services.knownHosts.trust(host.address, 22, trusted);
      await pumpApp(tester);
      await openPasswordEdit(tester, host);
      await tester.enterText(hostField('Address'), 'new.example');
      await tester.enterText(hostField('Password'), 'new pw');
      // Save writes the new password first; the fields stay editable.
      final gate = secrets.writeGate = Completer<void>();
      await tapText(tester, 'Save');
      await until(tester, () => secrets.waitingWrites == 1, 'the write');
      await tester.enterText(hostField('Address'), host.address);
      secrets.writeGate = null;
      gate.complete();
      await untilGone(tester, hostField('Label'));
      final saved = (await services.hosts.list()).single;
      expect(saved.address, 'new.example');
      expect(await services.knownHosts.lookup(host.address, 22), isNull);
      expect(await services.keys.password(saved.passwordSlot!), 'new pw');
    });

    testWidgets('a failed save keeps the old host and its password', (
      tester,
    ) async {
      final host = await savedPasswordHost();
      await pumpApp(tester);
      await openPasswordEdit(tester, host);
      await tester.enterText(hostField('Address'), 'new.example');
      await tester.enterText(hostField('Password'), 'new pw');
      await _blockHostsWrite(dir);
      await tapText(tester, 'Save');
      await untilFound(tester, find.textContaining('Cannot save the host'));
      expect((await services.hosts.list()).single.address, 'pc.example');
      expect(await services.keys.password(host.id), 'old pw');
      expect(secrets.values.keys, ['ssh-password.p1'], reason: 'no new slot');
    });

    testWidgets('a host file that cannot be read keeps the old password', (
      tester,
    ) async {
      final host = await savedPasswordHost();
      await pumpApp(tester);
      await openPasswordEdit(tester, host);
      await tester.enterText(hostField('Password'), 'new pw');
      final file = File('${dir.path}/hosts.json');
      await file.writeAsString('{not json');
      await tapText(tester, 'Save');
      await untilFound(tester, find.textContaining('Cannot save the host'));
      expect(await services.keys.password(host.id), 'old pw');
      expect(await file.readAsString(), '{not json');
    });

    testWidgets('a failed save of a new host leaves no password', (
      tester,
    ) async {
      await pumpApp(tester);
      await openAddForm(tester);
      await fillForm(tester);
      await choose(tester, 'Password');
      await tester.enterText(hostField('Password'), 'pw');
      await _blockHostsWrite(dir);
      await tapText(tester, 'Save');
      await untilFound(tester, find.textContaining('Cannot save the host'));
      expect(secrets.values, isEmpty);
    });

    testWidgets('a missing saved password has to be typed again', (
      tester,
    ) async {
      final host = await savedPasswordHost();
      await services.keys.deletePassword(host.id);
      await pumpApp(tester);
      await tester.tap(find.byTooltip('Edit ${host.label}'));
      await untilFound(tester, hostField('Password'));
      expect(find.text(kept), findsNothing);
      await tapText(tester, 'Save');
      await untilFound(tester, find.text('Required'));
    });

    testWidgets('a key host that moves to a password loses its key', (
      tester,
    ) async {
      final host = await savedHost();
      await pumpApp(tester);
      await openEdit(tester, host);
      await choose(tester, 'Password');
      await tester.enterText(hostField('Password'), 'pw');
      await tapText(tester, 'Save');
      await untilGone(tester, hostField('Label'));
      final saved = (await services.hosts.list()).single;
      expect(saved.auth, SshAuth.password);
      expect(await services.keys.ids(), isEmpty);
      expect(await services.keys.password(saved.passwordSlot!), 'pw');
    });

    testWidgets('a password host that moves to a key loses its password', (
      tester,
    ) async {
      final host = await savedPasswordHost();
      await pumpApp(tester);
      await openPasswordEdit(tester, host);
      await choose(tester, 'SSH key');
      await tapText(tester, 'Save');
      await untilFound(tester, find.text('Generate or import a key first.'));
      await tapText(tester, 'Generate key');
      await untilFound(tester, publicLine());
      await tapText(tester, 'Save');
      await untilGone(tester, hostField('Label'));
      final saved = (await services.hosts.list()).single;
      expect(saved.auth, SshAuth.key);
      expect(await services.keys.ids(), [saved.keyId]);
      expect(await services.keys.password(host.id), isNull);
    });

    testWidgets('removing the host deletes its password', (tester) async {
      final host = await savedPasswordHost();
      await pumpApp(tester);
      await openPasswordEdit(tester, host);
      await tester.tap(find.byTooltip('Remove host'));
      await untilFound(tester, find.text('Remove'));
      await tapText(tester, 'Remove');
      await untilFound(tester, find.text('No hosts yet. Add your PC.'));
      expect(secrets.values, isEmpty);
    });
  });

  group('Tailscale login', () {
    testWidgets('a new host has no key and no password', (tester) async {
      await pumpApp(tester);
      await openAddForm(tester);
      await fillForm(tester);
      await choose(tester, 'Tailscale');
      expect(find.text('Generate key'), findsNothing);
      expect(hostField('Password'), findsNothing);
      await tapText(tester, 'Save');
      await untilGone(tester, hostField('Label'));
      final saved = (await services.hosts.list()).single;
      expect(saved.auth, SshAuth.tailscale);
      expect(saved.keyId, isNull);
      expect(secrets.values, isEmpty);
    });

    testWidgets('a key host that moves to Tailscale loses its key', (
      tester,
    ) async {
      final host = await savedHost();
      await pumpApp(tester);
      await openEdit(tester, host);
      await choose(tester, 'Tailscale');
      await tapText(tester, 'Save');
      await untilGone(tester, hostField('Label'));
      expect((await services.hosts.list()).single.auth, SshAuth.tailscale);
      expect(secrets.values, isEmpty);
    });

    testWidgets('a password host that moves to Tailscale loses its password', (
      tester,
    ) async {
      final host = Host(
        id: 'p1',
        label: 'label-p1',
        address: 'pc.example',
        user: 'dev',
        auth: SshAuth.password,
      );
      await services.keys.savePassword(host.id, 'pw');
      await services.hosts.save(host);
      await pumpApp(tester);
      await tester.tap(find.byTooltip('Edit ${host.label}'));
      await untilFound(tester, find.text('Saved. Leave empty to keep it.'));
      await choose(tester, 'Tailscale');
      await tapText(tester, 'Save');
      await untilGone(tester, hostField('Label'));
      expect((await services.hosts.list()).single.auth, SshAuth.tailscale);
      expect(secrets.values, isEmpty);
    });

    group('check dialog', () {
      final url = Uri.parse('https://login.tailscale.com/a/test0123');

      Future<(TailscaleCheck, Completer<bool>, List<String>)> showCheck(
        WidgetTester tester,
      ) async {
        await pumpApp(tester);
        final result = Completer<bool>();
        final cancels = <String>[];
        final check = TailscaleCheck(
          Host(
            id: 't',
            label: 'workbox',
            address: 'workbox',
            user: 'dev',
            auth: SshAuth.tailscale,
          ),
          url,
          result.future,
          () => cancels.add('cancel'),
        );
        services.connector.onTailscaleCheck!(check);
        await untilFound(tester, find.text('Tailscale check: workbox'));
        expect(find.text('$url'), findsOneWidget);
        return (check, result, cancels);
      }

      testWidgets('closes by itself once the login is approved, and then '
          'updates the watchers', (tester) async {
        final (_, result, cancels) = await showCheck(tester);
        result.complete(true);
        await untilGone(tester, find.text('Tailscale check: workbox'));
        expect(find.text('No hosts yet. Add your PC.'), findsOneWidget);
        expect(cancels, isEmpty);
        expect(notify.syncs, [false], reason: 'no permission prompt');
      });

      testWidgets('Cancel gives up the login', (tester) async {
        final (_, result, cancels) = await showCheck(tester);
        await tapText(tester, 'Cancel');
        expect(cancels, ['cancel']);
        result.complete(false); // what the connector does then
        await untilGone(tester, find.text('Tailscale check: workbox'));
        expect(notify.syncs, isEmpty);
      });

      testWidgets('Back closes the dialog and gives up the login', (
        tester,
      ) async {
        final (_, result, cancels) = await showCheck(tester);
        await tester.binding.handlePopRoute();
        await untilGone(tester, find.text('Tailscale check: workbox'));
        expect(cancels, ['cancel']);
        result.complete(false);
        await tester.pump();
        expect(cancels, ['cancel'], reason: 'once');
        expect(find.text('No hosts yet. Add your PC.'), findsOneWidget);
      });
    });
  });

  group('Disconnect', () {
    // Port 1 refuses at once: the screens show no link.
    Future<Host> unreachable() => savedHost(address: '127.0.0.1', port: 1);
    Finder disconnect() => find.byTooltip('Disconnect');
    Finder hostList() => find.byType(HostListScreen);

    Future<bool> disconnected(Host host) async =>
        (await services.hosts.get(host.id))!.disconnected;

    Future<void> watchersUpdated(WidgetTester tester, int times) => until(
      tester,
      () => notify.syncs.length == times,
      '$times updates of the watchers',
    );

    testWidgets('the terminal goes back to the host list, and saves the '
        'disconnect', (tester) async {
      final host = await unreachable();
      await pumpApp(tester);
      await tester.tap(find.byTooltip('Terminal on ${host.label}'));
      await untilFound(tester, find.byType(TerminalScreen));
      expect(notify.syncs, isEmpty, reason: 'opening changed nothing');
      await tester.tap(disconnect());
      await untilGone(tester, find.byType(TerminalScreen));
      expect(hostList(), findsOneWidget);
      await watchersUpdated(tester, 1);
      expect(notify.syncs, [false], reason: 'no permission prompt');
      expect(await disconnected(host), isTrue);
    });

    testWidgets('the herdr screen saves the disconnect, a new start of the '
        'app keeps it, and opening the host connects it again', (
      tester,
    ) async {
      final host = await unreachable();
      await pumpApp(tester);
      await tester.tap(find.text(host.label));
      await untilFound(tester, find.byType(HerdrScreen));
      await tester.tap(disconnect());
      await untilGone(tester, find.byType(HerdrScreen));
      await watchersUpdated(tester, 1);
      final restarted = AppServices(dataDir: dir, secrets: secrets);
      expect((await restarted.hosts.get(host.id))!.disconnected, isTrue);

      await tester.tap(find.text(host.label));
      await untilFound(tester, find.byType(HerdrScreen));
      await watchersUpdated(tester, 2);
      expect(await disconnected(host), isFalse);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('the terminal button connects a disconnected host again', (
      tester,
    ) async {
      final host = await unreachable();
      await services.hosts.setDisconnected(host.id, true);
      await pumpApp(tester);
      await tester.tap(find.byTooltip('Terminal on ${host.label}'));
      await untilFound(tester, find.byType(TerminalScreen));
      await watchersUpdated(tester, 1);
      expect(await disconnected(host), isFalse);
    });

    testWidgets('a tapped notification connects a disconnected host again', (
      tester,
    ) async {
      final host = await unreachable();
      await services.hosts.setDisconnected(host.id, true);
      await pumpApp(tester);
      unawaited(services.openPane(PaneTarget(host.id, 'w1:p1')));
      await untilFound(tester, find.byType(PaneScreen));
      await watchersUpdated(tester, 1);
      expect(await disconnected(host), isFalse);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('an edit keeps the disconnect, also one saved after the list '
        'was read', (tester) async {
      final host = await savedHost();
      await pumpApp(tester);
      await services.hosts.setDisconnected(host.id, true);
      await openEdit(tester, host);
      await tester.enterText(hostField('Label'), 'renamed');
      await tapText(tester, 'Save');
      await untilGone(tester, hostField('Label'));
      final saved = (await services.hosts.list()).single;
      expect(saved.label, 'renamed');
      expect(saved.disconnected, isTrue);
    });

    testWidgets('a disconnect that cannot be saved says so', (tester) async {
      final host = await unreachable();
      await pumpApp(tester);
      await tester.tap(find.text(host.label));
      await untilFound(tester, find.byType(HerdrScreen));
      await _blockHostsWrite(dir);
      await tester.tap(disconnect());
      await untilGone(tester, find.byType(HerdrScreen));
      await untilFound(
        tester,
        find.textContaining('Cannot save the disconnect'),
      );
      expect(notify.syncs, isEmpty);
    });

    testWidgets('the terminal over the herdr screen closes both', (
      tester,
    ) async {
      final host = await unreachable();
      await pumpApp(tester);
      await tester.tap(find.text(host.label));
      await untilFound(tester, find.byType(HerdrScreen));
      await tester.tap(find.widgetWithText(NavigationDestination, 'terminal'));
      await untilFound(tester, find.byType(TerminalScreen));
      await tester.tap(disconnect().last);
      await untilGone(tester, find.byType(TerminalScreen));
      await untilGone(tester, find.byType(HerdrScreen));
      expect(hostList(), findsOneWidget);
    });
  });

  group('status dot', () {
    Finder dot(Host host, String status) =>
        find.byTooltip('${host.label}: $status');

    testWidgets('green for a host that answers, red for one that does not', (
      tester,
    ) async {
      final up = await savedHost(id: 'up', address: 'up.example');
      final down = await savedHost(id: 'down', address: 'down.example');
      probeAnswers['up.example'] = () async => true;
      await pumpApp(tester);
      await untilFound(tester, dot(up, 'online'));
      await untilFound(tester, dot(down, 'offline'));
      expect(probed, unorderedEquals(['up.example:22', 'down.example:22']));
    });

    testWidgets('grey and not checked while the answer is out', (
      tester,
    ) async {
      final host = await savedHost();
      final answer = Completer<bool>();
      probeAnswers[host.address] = () => answer.future;
      await pumpApp(tester);
      await untilFound(tester, dot(host, 'not checked yet'));
      answer.complete(true);
      await untilFound(tester, dot(host, 'online'));
    });

    testWidgets('a disconnected host is grey and not checked', (tester) async {
      final host = await savedHost();
      final other = await savedHost(id: 'h2', address: 'other.example');
      await services.hosts.setDisconnected(host.id, true);
      probeAnswers[host.address] = () async => true;
      await pumpApp(tester);
      await untilFound(tester, dot(other, 'offline'));
      expect(dot(host, 'disconnected'), findsOneWidget);
      expect(probed, ['other.example:22']);
    });

    testWidgets('Disconnect turns the dot grey, and opening the host checks '
        'it again', (tester) async {
      // Port 1 refuses at once: the terminal shows no link.
      final host = await savedHost(address: '127.0.0.1', port: 1);
      probeAnswers[host.address] = () async => true;
      await pumpApp(tester);
      await untilFound(tester, dot(host, 'online'));
      await tester.tap(find.byTooltip('Terminal on ${host.label}'));
      await untilFound(tester, find.byType(TerminalScreen));
      probed.clear();
      await tester.tap(find.byTooltip('Disconnect'));
      await untilFound(tester, dot(host, 'disconnected'));
      expect((await services.hosts.get(host.id))!.disconnected, isTrue);
      expect(probed, isEmpty, reason: 'the list read the saved disconnect');

      probeAnswers[host.address] = () async => false;
      await tester.tap(find.byTooltip('Terminal on ${host.label}'));
      await untilFound(tester, find.byType(TerminalScreen));
      await tester.pageBack();
      await untilFound(tester, dot(host, 'offline'));
      expect(probed, isNotEmpty);
    });

    /// Takes the app to the background and back: the return checks.
    void pauseAndResume(WidgetTester tester) {
      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
    }

    testWidgets('hosts on one server share one check, and a check still out '
        'is not started again', (tester) async {
      services.probeEvery = const Duration(hours: 1); // no check on the timer
      final a = await savedHost(id: 'a');
      final b = await savedHost(id: 'b');
      final answer = Completer<bool>();
      probeAnswers[a.address] = () => answer.future;
      await pumpApp(tester);
      await until(tester, () => probed.isNotEmpty, 'the first check');
      expect(probed, ['pc.example:22']);
      pauseAndResume(tester);
      expect(probed, hasLength(1), reason: 'the first check is still out');
      answer.complete(true);
      await untilFound(tester, dot(a, 'online'));
      expect(dot(b, 'online'), findsOneWidget);
      pauseAndResume(tester);
      expect(probed, hasLength(2), reason: 'the first check is done');
    });

    testWidgets('a return from a notification checks again', (tester) async {
      services.probeEvery = const Duration(hours: 1); // no check on the timer
      final host = await savedHost(address: '127.0.0.1', port: 1);
      probeAnswers[host.address] = () async => true;
      await pumpApp(tester);
      await untilFound(tester, dot(host, 'online'));
      unawaited(services.openPane(PaneTarget(host.id, 'w1:p1')));
      await untilFound(tester, find.byType(PaneScreen));
      probeAnswers[host.address] = () async => false;
      services.navigatorKey.currentState!.popUntil((r) => r.isFirst);
      await untilFound(tester, dot(host, 'offline'));
    });

    testWidgets('an edited address does not keep the old answer', (
      tester,
    ) async {
      final host = await savedHost(address: 'old.example');
      probeAnswers['old.example'] = () async => true;
      final answer = Completer<bool>();
      probeAnswers['new.example'] = () => answer.future;
      await pumpApp(tester);
      await untilFound(tester, dot(host, 'online'));
      await openEdit(tester, host);
      await tester.enterText(hostField('Address'), 'new.example');
      await tapText(tester, 'Save');
      await untilGone(tester, hostField('Address'));
      await untilFound(tester, dot(host, 'not checked yet'));
      answer.complete(false);
      await untilFound(tester, dot(host, 'offline'));
    });

    testWidgets('checks again on a timer, but not under another screen or '
        'in the background', (tester) async {
      services.probeEvery = const Duration(milliseconds: 20);
      final host = await savedHost(address: '127.0.0.1', port: 1);
      await pumpApp(tester);
      await until(tester, () => probed.length >= 3, 'checks on the timer');

      await tester.tap(find.byTooltip('Terminal on ${host.label}'));
      await untilFound(tester, find.byType(TerminalScreen));
      var seen = probed.length;
      // Ten ticks of the timer; the absence of a check needs a wait.
      await tester.runAsync(
        () => Future<void>.delayed(services.probeEvery * 10),
      );
      expect(probed.length, seen, reason: 'the terminal is over the list');
      await tester.pageBack();
      await until(tester, () => probed.length > seen, 'a check on return');

      final binding = tester.binding;
      addTearDown(
        () => binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed),
      );
      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
      ]) {
        binding.handleAppLifecycleStateChanged(state);
      }
      await tester.pump();
      seen = probed.length;
      await tester.runAsync(
        () => Future<void>.delayed(services.probeEvery * 10),
      );
      expect(probed.length, seen, reason: 'the app is in the background');
    });

    testWidgets('checks when the app comes back to the front', (tester) async {
      services.probeEvery = const Duration(hours: 1); // no check on the timer
      await savedHost();
      await pumpApp(tester);
      await until(tester, () => probed.length == 1, 'the first check');
      final binding = tester.binding;
      addTearDown(
        () => binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed),
      );
      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        binding.handleAppLifecycleStateChanged(state);
      }
      await until(tester, () => probed.length == 2, 'a check on resume');
    });
  });

  group('an edited address or port', () {
    Future<void> editEndpoint(
      WidgetTester tester,
      Host host, {
      String? address,
      String? port,
    }) async {
      await openEdit(tester, host);
      if (address != null) {
        await tester.enterText(hostField('Address'), address);
      }
      if (port != null) await tester.enterText(hostField('Port'), port);
      await tapText(tester, 'Save');
      await untilGone(tester, hostField('Label'));
    }

    testWidgets('forgets the server key of the old address', (tester) async {
      final host = await savedHost();
      await services.knownHosts.trust(host.address, 22, trusted);
      await pumpApp(tester);
      await editEndpoint(tester, host, address: 'new.example');
      expect(await services.knownHosts.lookup(host.address, 22), isNull);
    });

    testWidgets('forgets the server key of the old port', (tester) async {
      final host = await savedHost();
      await services.knownHosts.trust(host.address, 22, trusted);
      await pumpApp(tester);
      await editEndpoint(tester, host, port: '2222');
      expect(await services.knownHosts.lookup(host.address, 22), isNull);
    });

    testWidgets('keeps the server key while another host uses it', (
      tester,
    ) async {
      final host = await savedHost();
      await savedHost(id: 'h2', address: 'PC.example');
      await services.knownHosts.trust(host.address, 22, trusted);
      await pumpApp(tester);
      await editEndpoint(tester, host, address: 'new.example');
      expect(await services.knownHosts.lookup(host.address, 22), trusted);
    });

    testWidgets('saves even when the old server key cannot be forgotten', (
      tester,
    ) async {
      final host = await savedHost();
      await pumpApp(tester);
      await openEdit(tester, host);
      await File('${dir.path}/known_hosts.json').writeAsString('{not json');
      await tester.enterText(hostField('Address'), 'new.example');
      await tapText(tester, 'Save');
      await untilFound(
        tester,
        find.text(
          'Saved label-h1, but cannot delete the trusted key of its old '
          'server.',
        ),
      );
      await untilGone(tester, hostField('Label'));
      expect((await services.hosts.list()).single.address, 'new.example');
    });

    testWidgets('closes the shared connection of the host as it was', (
      tester,
    ) async {
      final host = await savedHost();
      final pool = services.sshPool = _RecordingPool(services.connector);
      await pumpApp(tester);
      await editEndpoint(tester, host, address: 'new.example');
      expect(pool.evicted, ['host h1']);
    });

    testWidgets('keeps the server key of the same server', (tester) async {
      final host = await savedHost();
      await services.knownHosts.trust(host.address, 22, trusted);
      await pumpApp(tester);
      await editEndpoint(tester, host, address: 'PC.Example', port: '22');
      expect(await services.knownHosts.lookup(host.address, 22), trusted);
    });
  });

  testWidgets('Forget removes the trusted server key after a confirm', (
    tester,
  ) async {
    final host = await savedHost();
    await services.knownHosts.trust(host.address, 22, trusted);
    final pool = services.sshPool = _RecordingPool(services.connector);
    await pumpApp(tester);
    await openEdit(tester, host);
    await untilFound(tester, find.textContaining(trusted.fingerprint));

    await tapText(tester, 'Forget server key');
    await untilFound(tester, find.text('Forget'));
    await tapText(tester, 'Forget');
    await untilGone(tester, find.text('Forget server key'));
    expect(await services.knownHosts.lookup(host.address, 22), isNull);
    expect(pool.evicted, ['server pc.example:22'], reason: 'no shared one');
  });

  testWidgets('Save checks a field that is scrolled out of view', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(360, 200));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await pumpApp(tester);
    await openAddForm(tester);
    await tapText(tester, 'Generate key'); // scrolls to the bottom
    await untilFound(tester, publicLine());
    await tester.ensureVisible(find.text('Import key'));
    await tester.pump();
    await tester.tap(find.text('Save'));
    await tester.pump();
    await until(
      tester,
      () => find.text('Required', skipOffstage: false).evaluate().length == 3,
      'the three empty fields to be flagged',
    );
    expect(await services.hosts.list(), isEmpty);
  });

  testWidgets('a damaged hosts file is an error, with no way to overwrite', (
    tester,
  ) async {
    await File('${dir.path}/hosts.json').writeAsString('{not json');
    await pumpApp(tester);
    await untilFound(
      tester,
      find.textContaining('Cannot read the saved hosts'),
    );
    await untilGone(tester, find.byTooltip('Add host'));
  });

  group('saved lists', () {
    final snapshot = HerdrSnapshot.fromJson({
      'version': '1',
      'protocol': 1,
      'workspaces': [
        {'workspace_id': 'w1', 'label': 'api', 'pane_count': 1, 'agent_status': 'idle'},
      ],
    });
    File savedFile(String id) => File('${dir.path}/snapshots/$id.json');

    test('a disconnect deletes them, and none are saved until the host '
        'opens again', () async {
      final host = await savedHost();
      await services.snapshots.save(host, snapshot, DateTime.now());
      expect(savedFile('h1').existsSync(), isTrue);
      await services.setDisconnected('h1', true);
      await poll.until(() => !savedFile('h1').existsSync(), 'the delete');
      // As from a screen of the host that closes after the disconnect.
      await services.snapshots.save(host, snapshot, DateTime.now(), always: true);
      expect(savedFile('h1').existsSync(), isFalse);
      await services.setDisconnected('h1', false);
      await services.snapshots.save(host, snapshot, DateTime.now());
      expect(savedFile('h1').existsSync(), isTrue);
    });

    test('removing the host deletes them', () async {
      final host = await savedHost();
      await services.snapshots.save(host, snapshot, DateTime.now());
      final left = await services.removeHost(host);
      expect(left, isEmpty);
      expect(savedFile('h1').existsSync(), isFalse);
      await services.snapshots.save(host, snapshot, DateTime.now(), always: true);
      expect(savedFile('h1').existsSync(), isFalse);
    });
  });

  group('shared connection', () {
    test('a disconnect closes it, a reconnect does not', () async {
      await savedHost();
      final pool = services.sshPool = _RecordingPool(services.connector);
      await services.setDisconnected('h1', true);
      expect(pool.evicted, ['host h1']);
      await services.setDisconnected('h1', false);
      expect(pool.evicted, ['host h1']);
    });

    testWidgets('the herdr screen takes its connection from it', (
      tester,
    ) async {
      // Port 1 refuses at once.
      final host = await savedHost(address: '127.0.0.1', port: 1);
      final pool = services.sshPool = _RecordingPool(services.connector);
      await pumpApp(tester);
      await tapText(tester, host.label);
      await untilFound(tester, find.byType(HerdrScreen));
      await until(tester, () => pool.leased.isNotEmpty, 'a lease');
      expect(pool.leased.toSet(), {'h1'});
      await tester.pumpWidget(const SizedBox());
    });

    for (final mosh in [false, true]) {
      testWidgets('${mosh ? 'a mosh' : 'an SSH'} terminal ${mosh ? 'starts '
          'its server over it' : 'opens its own'}', (tester) async {
        final host = await savedHost(address: '127.0.0.1', port: 1, mosh: mosh);
        final pool = services.sshPool = _RecordingPool(services.connector);
        await pumpApp(tester);
        await untilFound(tester, find.byTooltip('Terminal on ${host.label}'));
        await tester.tap(find.byTooltip('Terminal on ${host.label}'));
        await untilFound(tester, find.byType(TerminalScreen));
        await untilFound(tester, find.text('closed'));
        expect(pool.leased, mosh ? ['h1'] : isEmpty);
      });
    }

    test('a wake of the links makes its idle connections answer a ping',
        () async {
      final pool = services.sshPool = _RecordingPool(services.connector);
      services.linkWake.wake();
      expect(pool.evicted, ['wake']);
    });

    test('removing the host closes it', () async {
      final host = await savedHost();
      final pool = services.sshPool = _RecordingPool(services.connector);
      expect(await services.removeHost(host), isEmpty);
      expect(pool.evicted, ['host h1']);
    });
  });
}

/// Records what the app evicts from the shared connections.
class _RecordingPool extends SshPool {
  _RecordingPool(super.connector) : super.of();

  final evicted = <String>[];
  final leased = <String>[];

  @override
  Future<SshLease> lease(Host host, {bool unattended = false}) {
    leased.add('${host.id}${unattended ? ' unattended' : ''}');
    return super.lease(host, unattended: unattended);
  }

  @override
  void evictHost(String hostId) {
    evicted.add('host $hostId');
    super.evictHost(hostId);
  }

  @override
  void wake() {
    evicted.add('wake');
    super.wake();
  }

  @override
  void evictServer(String address, int port) {
    evicted.add('server $address:$port');
    super.evictServer(address, port);
  }
}

/// An in-memory store whose reads and writes can wait, whose reads can
/// fail, and whose deletes can fail.
class _ControlledSecrets extends MemorySecretStore {
  Completer<void>? readGate;
  bool failReads = false;
  Object readError = StateError('read failed');
  bool failDeletes = false;
  Completer<void>? writeGate;

  /// Writes that have not reached the store yet.
  int waitingWrites = 0;

  @override
  Future<void> write(String key, String value) async {
    waitingWrites++;
    await writeGate?.future;
    await super.write(key, value);
    waitingWrites--;
  }

  /// Reads that wait for [readGate].
  int waitingReads = 0;

  @override
  Future<String?> read(String key) async {
    waitingReads++;
    await readGate?.future;
    waitingReads--;
    if (failReads) throw readError;
    return super.read(key);
  }

  @override
  Future<void> delete(String key) async {
    if (failDeletes) throw StateError('delete failed');
    await super.delete(key);
  }
}

/// A host store whose saves and removes can wait for [gate].
class _ControlledHosts extends HostStore {
  _ControlledHosts(super.file);

  Completer<void>? gate;

  /// Saves and removes that have not reached the file yet.
  int waiting = 0;

  Future<void> _gated(Future<void> Function() write) async {
    waiting++;
    await gate?.future;
    await write();
    waiting--;
  }

  @override
  Future<void> save(Host host, {Host? expected}) =>
      _gated(() => super.save(host, expected: expected));

  @override
  Future<void> remove(String id, {Host? expected}) =>
      _gated(() => super.remove(id, expected: expected));
}

/// Makes the next write of hosts.json in [dir] fail: a directory takes the
/// path of the file it locks.
Future<void> _blockHostsWrite(Directory dir) async {
  final lock = File('${dir.path}/hosts.json.lock');
  if (lock.existsSync()) lock.deleteSync();
  await Directory(lock.path).create();
}
