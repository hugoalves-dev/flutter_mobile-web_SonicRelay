import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sonic_relay/app/di/app_providers.dart';
import 'package:sonic_relay/features/auto_connect/domain/auto_connect_policy.dart';
import 'package:sonic_relay/features/auto_connect/presentation/auto_connect_controller.dart';
import 'package:sonic_relay/features/auto_connect/presentation/auto_connect_settings_notifier.dart';
import 'package:sonic_relay/features/sessions/data/dto/discoverable_session.dart';
import 'package:sonic_relay/features/sessions/data/dto/public_room_info.dart';
import 'package:sonic_relay/features/sessions/data/sessions_repository.dart';
import 'package:sonic_relay/features/sessions/domain/stream_session.dart';
import 'package:sonic_relay/features/sessions/presentation/join_session_view_model.dart';

DiscoverableSession _session(String id, {String publisher = 'pub-1'}) =>
    DiscoverableSession(
      sessionId: id,
      publisherDeviceId: publisher,
      publisherDeviceName: 'Home PC',
      status: 'waiting',
      viewerCount: 0,
      maxViewers: 2,
    );

class _FakeRepository implements SessionsRepository {
  final List<String> joinedIds = [];
  final List<SessionsFailure?> results = [];
  Completer<void>? gate;
  List<DiscoverableSession> discoverable = [];
  int discoveries = 0;

  @override
  StreamSession? get currentSession => null;

  @override
  Future<StreamSession> joinById(String sessionId) async {
    joinedIds.add(sessionId);
    if (gate case final g?) await g.future;
    final failure = results.isEmpty ? null : results.removeAt(0);
    if (failure != null) throw failure;
    return StreamSession(
      sessionId: sessionId,
      signalingUrl: Uri.parse('wss://x/ws'),
    );
  }

  @override
  Future<StreamSession> join(String code) => throw UnimplementedError();

  @override
  Future<List<DiscoverableSession>> discover() async {
    discoveries++;
    return discoverable;
  }

  @override
  Future<PublicRoomInfo> getPublicRoom() async =>
      const PublicRoomInfo.disabled();
}

class _FakeTimers {
  final List<_FakeTimer> timers = [];

  Timer create(Duration duration, void Function() callback) {
    final timer = _FakeTimer(duration, callback);
    timers.add(timer);
    return timer;
  }
}

class _FakeTimer implements Timer {
  _FakeTimer(this.duration, this.callback);
  final Duration duration;
  final void Function() callback;
  bool cancelled = false;

  void fire() {
    if (!cancelled) callback();
  }

  @override
  void cancel() => cancelled = true;

  @override
  bool get isActive => !cancelled;

  @override
  int get tick => 0;
}

const _network = SessionsFailure(SessionsFailureKind.network, 'offline');

void main() {
  late _FakeRepository repository;
  late _FakeTimers timers;
  late ProviderContainer container;

  ProviderContainer createContainer({bool shortcutPaused = false}) {
    final result = ProviderContainer(
      overrides: [
        sessionsRepositoryProvider.overrideWithValue(repository),
        autoConnectTimerFactoryProvider.overrideWithValue(timers.create),
        initialShortcutPauseProvider.overrideWithValue(shortcutPaused),
      ],
    );
    addTearDown(result.dispose);
    return result;
  }

  Future<void> start({bool enabled = true, bool attached = true}) async {
    FlutterSecureStorage.setMockInitialValues({
      'autoConnect.enabled': enabled ? 'true' : 'false',
      'autoConnect.publisherDeviceId': 'pub-1',
      'autoConnect.publisherDeviceName': 'Home PC',
    });
    repository = _FakeRepository();
    timers = _FakeTimers();
    container = createContainer();
    await container.read(autoConnectSettingsProvider.future);
    if (attached) {
      container.read(autoConnectControllerProvider.notifier).attach();
    }
  }

  AutoConnectController controller() =>
      container.read(autoConnectControllerProvider.notifier);
  AutoConnectStatus status() => container.read(autoConnectControllerProvider);

  Future<void> discover(List<DiscoverableSession> sessions) async {
    await controller().onDiscovery(sessions);
  }

  test('joins the selected publisher session', () async {
    await start();

    await discover([_session('s1')]);

    expect(repository.joinedIds, ['s1']);
    expect(
      container.read(joinSessionViewModelProvider).status,
      JoinSessionStatus.joined,
    );
  });

  test('does nothing when the setting is off', () async {
    await start(enabled: false);

    await discover([_session('s1')]);

    expect(repository.joinedIds, isEmpty);
    expect(status().phase, AutoConnectPhase.off);
  });

  test('reports waiting with the device name when nothing matches', () async {
    await start();

    await discover([_session('s9', publisher: 'pub-2')]);

    expect(repository.joinedIds, isEmpty);
    expect(status().phase, AutoConnectPhase.waiting);
    expect(status().deviceName, 'Home PC');
  });

  test('does not start a second join while one is in flight', () async {
    await start();
    repository.gate = Completer<void>();

    final first = discover([_session('s1')]);
    await Future<void>.delayed(Duration.zero);
    expect(status().phase, AutoConnectPhase.connecting);
    await discover([_session('s1')]);
    repository.gate!.complete();
    await first;

    expect(repository.joinedIds, ['s1']);
  });

  test('retries a network failure after 5 seconds', () async {
    await start();
    repository.results.add(_network);

    await discover([_session('s1')]);
    expect(timers.timers.single.duration, const Duration(seconds: 5));
    // Still cooling down: the next poll must not attempt it.
    await discover([_session('s1')]);
    expect(repository.joinedIds, ['s1']);

    timers.timers.single.fire();
    await Future<void>.delayed(Duration.zero);

    expect(repository.joinedIds, ['s1', 's1']);
  });

  test('after three network retries it cools down for five minutes', () async {
    // The desktop keeps one session id alive for hours, so a temporary outage
    // must not block that publisher until the app restarts.
    await start();
    repository.results.addAll([_network, _network, _network, _network]);

    await discover([_session('s1')]);
    for (var i = 0; i < 3; i++) {
      timers.timers.last.fire();
      await Future<void>.delayed(Duration.zero);
    }
    await discover([_session('s1')]);

    expect(repository.joinedIds, hasLength(4));
    expect(timers.timers.last.duration, const Duration(minutes: 5));
    expect(status().message, isNotNull);

    timers.timers.last.fire();
    await Future<void>.delayed(Duration.zero);
    expect(repository.joinedIds, hasLength(5));
  });

  test('a full session is retried after a cooldown, not blocked', () async {
    await start();
    repository.results.add(
      const SessionsFailure(SessionsFailureKind.maxViewers, 'full'),
    );

    await discover([_session('s1')]);
    timers.timers.single.fire();
    await Future<void>.delayed(Duration.zero);

    expect(repository.joinedIds, ['s1', 's1']);
  });

  test('never joins while the join page is not showing', () async {
    await start(attached: false);

    await discover([_session('s1')]);

    expect(repository.joinedIds, isEmpty);
  });

  test(
    'a failure that lands after leaving the join page schedules no retry',
    () async {
      await start();
      repository.gate = Completer<void>();
      repository.results.add(_network);

      final attempt = discover([_session('s1')]);
      await Future<void>.delayed(Duration.zero);
      controller().detach();
      repository.gate!.complete();
      await attempt;

      expect(timers.timers, isEmpty);
    },
  );

  test('leave pauses auto-connect and blocks the left session', () async {
    await start();

    controller().pauseAfterLeave('s1');
    await discover([_session('s1'), _session('s2')]);

    expect(repository.joinedIds, isEmpty);
    expect(status().phase, AutoConnectPhase.paused);
  });

  test('resume may rejoin the session that was left', () async {
    // Resume is the user's explicit go-ahead; the desktop keeps the same
    // session id alive, so blocking it would make Resume do nothing.
    await start();
    controller().pauseAfterLeave('s1');
    await discover([_session('s1')]);
    expect(repository.joinedIds, isEmpty);

    controller().resume();
    await discover([_session('s1')]);

    expect(repository.joinedIds, ['s1']);
  });

  test('an identity failure stops all further attempts', () async {
    await start();
    repository.results.add(
      const SessionsFailure(SessionsFailureKind.unauthorized, 'no'),
    );

    await discover([_session('s1')]);
    await discover([_session('s2')]);

    expect(repository.joinedIds, ['s1']);
    expect(status().phase, AutoConnectPhase.error);
  });

  test(
    'a session ended by the publisher does not block the next one',
    () async {
      await start();

      await discover([_session('s1')]);
      await discover([_session('s2')]);

      expect(repository.joinedIds, ['s1', 's2']);
    },
  );

  test('leaving the join page cancels a scheduled retry', () async {
    await start();
    repository.results.add(_network);
    await discover([_session('s1')]);

    controller().detach();
    timers.timers.single.fire();
    await Future<void>.delayed(Duration.zero);

    expect(repository.joinedIds, ['s1']);
  });

  Future<String?> shortcut({void Function()? onJoined, bool canJoin = true}) =>
      controller().connectShortcut(
        canJoin: () => canJoin,
        prepare: () async {},
        onJoined: onJoined ?? () {},
      );

  test(
    'shortcut joins only the configured publisher with auto-connect off',
    () async {
      await start(enabled: false, attached: false);
      repository.discoverable = [
        _session('public', publisher: '0b1e5a7a-0000-4000-8000-000000000001'),
        _session('other', publisher: 'pub-2'),
        _session('selected'),
      ];
      repository.gate = Completer<void>();
      var completions = 0;

      final first = shortcut(onJoined: () => completions++);
      await Future<void>.delayed(Duration.zero);
      await shortcut(onJoined: () => completions++);
      repository.gate!.complete();
      expect(await first, isNull);

      expect(repository.joinedIds, ['selected']);
      expect(completions, 1);
      expect(
        container.read(autoConnectSettingsProvider).requireValue.enabled,
        isFalse,
      );

      await shortcut(canJoin: false);
      expect(repository.joinedIds, ['selected']);
    },
  );

  test(
    'disconnect invalidates an in-flight join and suppresses auto-connect on restart',
    () async {
      await start(attached: false);
      repository.discoverable = [_session('selected')];
      repository.gate = Completer<void>();
      final pending = shortcut(
        onJoined: () => fail('Cancelled join navigated'),
      );
      await Future<void>.delayed(Duration.zero);
      expect(repository.joinedIds, ['selected']);

      await controller().disconnectShortcut();
      repository.gate!.complete();
      await pending;
      expect(container.read(joinSessionViewModelProvider).session, isNull);
      expect(timers.timers, isEmpty);

      final storage = container.read(autoConnectStorageProvider);
      final savedPause = await storage.readShortcutPause();
      expect(savedPause, isTrue);
      container = createContainer(shortcutPaused: savedPause);
      await container.read(autoConnectSettingsProvider.future);
      controller().attach();
      await discover(repository.discoverable);
      expect(repository.joinedIds, ['selected']);
      expect(status().phase, AutoConnectPhase.paused);

      await shortcut();
      expect(await storage.readShortcutPause(), isFalse);
      expect(repository.joinedIds, ['selected', 'selected']);
    },
  );

  test(
    'manual leave cancels a pending shortcut but allows a new one',
    () async {
      await start(enabled: false, attached: false);
      final pending = shortcut(
        onJoined: () => fail('Cancelled join navigated'),
      );
      await Future<void>.delayed(Duration.zero);
      final retry = timers.timers.single;
      expect(retry.isActive, isTrue);
      expect(repository.discoveries, 1);

      repository.discoverable = [_session('selected')];
      controller().pauseAfterLeave('previous-session');
      retry.fire();
      await pending;

      expect(retry.cancelled, isTrue);
      expect(repository.discoveries, 1);
      expect(repository.joinedIds, isEmpty);

      var joined = false;
      expect(await shortcut(onJoined: () => joined = true), isNull);
      expect(repository.joinedIds, ['selected']);
      expect(joined, isTrue);
    },
  );

  test('disconnect cancels a scheduled shortcut retry', () async {
    await start(attached: false);
    final pending = shortcut();
    await Future<void>.delayed(Duration.zero);
    expect(repository.discoveries, 1);
    expect(timers.timers.single.isActive, isTrue);

    await controller().disconnectShortcut();
    await pending;
    timers.timers.single.fire();
    expect(repository.discoveries, 1);
    expect(repository.joinedIds, isEmpty);
  });

  test(
    'an unavailable publisher stops after three discovery attempts',
    () async {
      await start(attached: false);
      final pending = shortcut();
      for (var retry = 0; retry < 2; retry++) {
        await Future<void>.delayed(Duration.zero);
        timers.timers.last.fire();
      }
      expect(await pending, contains('Home PC is unavailable'));
      expect(repository.discoveries, 3);
      expect(repository.joinedIds, isEmpty);
    },
  );

  test('a revoked cloud pairing stops retries', () async {
    await start(attached: false);
    repository.discoverable = [_session('selected')];
    repository.results.add(
      const SessionsFailure(SessionsFailureKind.notPaired, 'Pair again'),
    );
    expect(await shortcut(), 'Pair again');
    expect(repository.joinedIds, ['selected']);
    expect(timers.timers, isEmpty);
  });

  test('uses the policy retry schedule', () {
    expect(AutoConnectPolicy.retryDelays.first, const Duration(seconds: 5));
  });
}
