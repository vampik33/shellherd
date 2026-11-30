import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/api/hc_client.dart';
import 'package:shellherd/herdr/api/herdr_client.dart';
import 'package:shellherd/herdr/herdr_app.dart';
import 'package:shellherd/herdr/server_api.dart';

import '../support/fake_hc.dart';
import '../support/fake_herdr.dart';
import '../support/fake_snapshots.dart';

/// herdr's rule for agent names (`invalid_agent_name`, herdr 0.9.5).
final _herdrName = RegExp(r'^[a-z][a-z0-9_-]{0,31}$');

/// Records compare their maps' runtime types too; this compares contents.
void expectChanges(
  List<(String, Map<String, Object?>)> actual,
  List<(String, Map<String, Object?>)> expected,
) => expect(
  [for (final (method, params) in actual) [method, params]],
  [for (final (method, params) in expected) [method, params]],
);

void main() {
  group('herdrAgentName', () {
    test('is claude- and the pane id in letters herdr takes', () {
      expect(herdrAgentName('w1:p2'), 'claude-w1-p2');
      expect(herdrAgentName('W12:P3'), 'claude-w12-p3');
      expect(herdrAgentName('a.b c'), 'claude-a-b-c');
    });

    test('is cut to 32 characters', () {
      final name = herdrAgentName('w1:p${'9' * 40}');
      expect(name, hasLength(32));
      expect(name, startsWith('claude-w1-p999'));
    });

    test('herdr takes it for any pane id', () {
      final random = Random(7);
      for (var i = 0; i < 500; i++) {
        final id = String.fromCharCodes([
          for (var j = 0; j < random.nextInt(60); j++) random.nextInt(0x250),
        ]);
        expect(herdrAgentName(id), matches(_herdrName), reason: id);
      }
    });

    test('differs for different panes of a session', () {
      final names = {
        for (var w = 1; w < 20; w++)
          for (var p = 1; p < 50; p++) herdrAgentName('w$w:p$p'),
      };
      expect(names, hasLength(19 * 49));
    });
  });

  group('HerdrSessionControl', () {
    late FakeHerdr herdr;
    late HerdrSessionControl control;

    setUp(() {
      herdr = FakeHerdr()..newPane = 'w9:p1';
      control = HerdrSessionControl(herdr.client);
    });

    test('can change spaces', () {
      expect(control.canChangeSpaces, isTrue);
    });

    test('makes a space without moving the focus, and nothing in it', () async {
      await control.createSpace(name: 'api', folder: '/srv/api', withClaude: false);
      expectChanges(herdr.changes, [
        ('workspace.create', {'label': 'api', 'cwd': '/srv/api', 'focus': false}),
      ]);
    });

    test('an empty name and no folder leave both to herdr', () async {
      await control.createSpace(name: '', withClaude: false);
      expectChanges(herdr.changes, [
        ('workspace.create', {'focus': false}),
      ]);
    });

    test('starts Claude Code in the first pane of a new space', () async {
      await control.createSpace(name: 'api', withClaude: true);
      expect(herdr.changes.map((c) => c.$1), ['workspace.create', 'agent.start']);
      expect(herdr.changes.last.$2, {
        'pane_id': 'w9:p1',
        'name': 'claude-w9-p1',
        'kind': 'claude',
        'timeout_ms': 30000,
      });
    });

    test('a new agent gets a tab of its own', () async {
      herdr.newPane = 'w1:p7';
      await control.startAgent('w1');
      expectChanges(herdr.changes, [
        ('tab.create', {'workspace_id': 'w1', 'focus': false}),
        (
          'agent.start',
          {
            'pane_id': 'w1:p7',
            'name': 'claude-w1-p7',
            'kind': 'claude',
            'timeout_ms': 30000,
          },
        ),
      ]);
    });

    test('an agent that waits at its start counts as started', () async {
      herdr.errors['agent.start'] = ['agent_not_ready'];
      herdr.snapshotJson = fakeSnapshot(
        agents: [fakeAgent('w9:p1', 'w9', 'blocked', {'agent': 'claude'})],
      );
      await control.startAgent('w1');
      expect(herdr.methods, isNot(contains('pane.close')));
    });

    test('not ready with no agent in the pane is a failure', () async {
      herdr.errors['agent.start'] = ['agent_not_ready'];
      herdr.snapshotJson = fakeSnapshot(
        agents: [fakeAgent('w1:p1', 'w1', 'idle', {'agent': 'claude'})],
      );
      await expectLater(
        control.startAgent('w1'),
        throwsA(
          isA<HerdrApiException>().having((e) => e.code, 'code', 'agent_not_ready'),
        ),
      );
      expectChanges([herdr.changes.last], [('pane.close', {'pane_id': 'w9:p1'})]);
    });

    test('a start that fails closes the new pane and says why', () async {
      herdr.errors['agent.start'] = ['agent_name_taken'];
      await expectLater(
        control.startAgent('w1'),
        throwsA(
          isA<HerdrApiException>().having((e) => e.code, 'code', 'agent_name_taken'),
        ),
      );
      expectChanges([herdr.changes.last], [('pane.close', {'pane_id': 'w9:p1'})]);
    });

    test('the start error wins over one of the cleanup', () async {
      herdr.errors['agent.start'] = ['agent_name_taken'];
      herdr.errors['pane.close'] = ['pane_not_found'];
      await expectLater(
        control.createSpace(name: '', withClaude: true),
        throwsA(
          isA<HerdrApiException>().having((e) => e.code, 'code', 'agent_name_taken'),
        ),
      );
      expect(herdr.methods.last, 'pane.close');
    });

    test('a start that gets no answer closes the new pane too', () async {
      herdr.broken.add('agent.start');
      await expectLater(
        control.startAgent('w1'),
        throwsA(isA<HerdrException>()),
      );
      expectChanges([herdr.changes.last], [('pane.close', {'pane_id': 'w9:p1'})]);
    });

    // The agent may run even though herdr's answer was lost or unreadable.
    final lostReplies = <String, void Function(FakeHerdr)>{
      'a reply of an unknown type': (h) => h.strangeReplies.add('agent.start'),
      'a reply cut off': (h) => h.torn.add('agent.start'),
      'a failed channel': (h) => h.broken.add('agent.start'),
    };
    for (final MapEntry(key: fault, value: inject) in lostReplies.entries) {
      test('after $fault, an agent that herdr lists is started', () async {
        inject(herdr);
        herdr.snapshotJson = fakeSnapshot(
          agents: [
            fakeAgent('w9:p1', 'w9', 'idle', {'agent': 'claude'}),
          ],
        );
        await control.startAgent('w1');
        expect(herdr.methods, contains('session.snapshot'));
        expect(herdr.methods, isNot(contains('pane.close')));
      });

      test('after $fault, no agent in the pane closes it', () async {
        inject(herdr);
        herdr.snapshotJson = fakeSnapshot(
          agents: [
            fakeAgent('w1:p1', 'w1', 'idle', {'agent': 'claude'}),
          ],
        );
        await expectLater(
          control.startAgent('w1'),
          throwsA(
            isA<HerdrException>().having(
              (e) => '$e',
              'error',
              contains('agent.start'),
            ),
          ),
        );
        expect(herdr.methods.last, 'pane.close');
        expectChanges(
          [herdr.changes.last],
          [
            ('pane.close', {'pane_id': 'w9:p1'}),
          ],
        );
      });
    }

    test('an unreadable start and a failed snapshot close the pane', () async {
      herdr.strangeReplies.add('agent.start');
      herdr.broken.add('session.snapshot');
      await expectLater(
        control.startAgent('w1'),
        throwsA(
          isA<HerdrProtocolException>().having(
            (e) => e.message,
            'message',
            contains('agent.start'),
          ),
        ),
      );
      expect(herdr.methods, contains('session.snapshot'));
      expectChanges(
        [herdr.changes.last],
        [
          ('pane.close', {'pane_id': 'w9:p1'}),
        ],
      );
    });

    test(
      'not ready and a failed snapshot close the pane and say not ready',
      () async {
        herdr.errors['agent.start'] = ['agent_not_ready'];
        herdr.errors['session.snapshot'] = ['server_busy'];
        await expectLater(
          control.startAgent('w1'),
          throwsA(
            isA<HerdrApiException>().having(
              (e) => e.code,
              'code',
              'agent_not_ready',
            ),
          ),
        );
        expectChanges(
          [herdr.changes.last],
          [
            ('pane.close', {'pane_id': 'w9:p1'}),
          ],
        );
      },
    );

    test('a refusal closes the pane without asking for a snapshot', () async {
      herdr.errors['agent.start'] = ['agent_name_taken'];
      herdr.snapshotJson = fakeSnapshot(
        agents: [
          fakeAgent('w9:p1', 'w9', 'idle', {'agent': 'claude'}),
        ],
      );
      await expectLater(
        control.startAgent('w1'),
        throwsA(isA<HerdrApiException>()),
      );
      expect(herdr.methods, isNot(contains('session.snapshot')));
      expectChanges(
        [herdr.changes.last],
        [
          ('pane.close', {'pane_id': 'w9:p1'}),
        ],
      );
    });

    test('a failed tab makes no agent', () async {
      herdr.errors['tab.create'] = ['workspace_not_found'];
      await expectLater(control.startAgent('w1'), throwsA(isA<HerdrApiException>()));
      expect(herdr.methods, isNot(contains('agent.start')));
    });

    test('closes a space and an agent pane', () async {
      await control.closeSpace('w2');
      await control.closeAgent('w1:p3');
      expectChanges(herdr.changes, [
        ('workspace.close', {'workspace_id': 'w2'}),
        ('pane.close', {'pane_id': 'w1:p3'}),
      ]);
    });
  });

  group('HcSessionControl', () {
    late FakeHc hc;
    late HcClient client;
    late List<(String, Map<String, Object?>)> commands;

    setUp(() async {
      hc = FakeHc();
      client = await hc.connect();
      commands = [];
    });

    tearDown(() => client.close());

    HcSessionControl withApp() =>
        HcSessionControl(client, (command, args) async => commands.add((command, args)));

    test('makes a space in the window, without moving the focus', () async {
      await withApp().createSpace(name: 'api', folder: '/srv/api', withClaude: true);
      expectChanges(commands, [
        (
          'space.new',
          {
            'name': 'api',
            'folder': '/srv/api',
            'argv': ['claude'],
            'focus': false,
          },
        ),
      ]);
    });

    test('leaves out what the user left empty', () async {
      await withApp().createSpace(name: '', withClaude: false);
      expectChanges(commands, [
        ('space.new', {'focus': false}),
      ]);
    });

    test('closes a space without the window asking', () async {
      await withApp().closeSpace('sp1');
      expectChanges(commands, [
        ('space.close', {'id': 'sp1', 'confirmed': true}),
      ]);
    });

    test('starts Claude Code in a new tab of the space', () async {
      await withApp().startAgent('sp1');
      expectChanges(commands, [
        (
          'tab.new',
          {
            'space': 'sp1',
            'argv': ['claude'],
            'focus': false,
          },
        ),
      ]);
    });

    test("the window's refusal reaches the caller", () async {
      final control = HcSessionControl(
        client,
        (command, args) async => throw const HerdrAppException('no space sp9'),
      );
      await expectLater(
        control.closeSpace('sp9'),
        throwsA(isA<HerdrAppException>().having((e) => e.message, 'message', 'no space sp9')),
      );
    });

    test('ends an agent through herdr-core, with or without the window', () async {
      await HcSessionControl(client).closeAgent('t4');
      await withApp().closeAgent('t5');
      expect(commands, isEmpty);
      expect(
        hc.requests.where((r) => r.$1 == 'terminal.kill').map((r) => r.$2),
        [
          {'terminal': 't4'},
          {'terminal': 't5'},
        ],
      );
    });

    test('a gone terminal is the error of a gone pane', () async {
      hc.errors['terminal.kill'] = ['not_found'];
      await expectLater(
        HcSessionControl(client).closeAgent('t4'),
        throwsA(isA<HerdrApiException>().having((e) => e.code, 'code', 'pane_not_found')),
      );
    });

    test('without the window, spaces cannot change', () async {
      final control = HcSessionControl(client);
      expect(control.canChangeSpaces, isFalse);
      expect(withApp().canChangeSpaces, isTrue);
      expect(() => control.startAgent('sp1'), throwsStateError);
    });
  });
}
