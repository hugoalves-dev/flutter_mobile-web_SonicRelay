import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../app/di/app_providers.dart';
import '../../../app/di/lan_providers.dart';
import '../../../core/webrtc/connectivity_modes.dart';
import '../../sessions/data/dto/discoverable_session.dart';
import '../../sessions/data/sessions_repository.dart';
import '../../sessions/presentation/join_session_view_model.dart';
import '../domain/auto_connect_policy.dart';
import '../domain/auto_connect_settings.dart';
import 'auto_connect_settings_notifier.dart';
import 'paired_publishers_provider.dart';

typedef AutoConnectTimerFactory =
    Timer Function(Duration duration, void Function() callback);

/// Injectable so tests fire backoff timers by hand.
final autoConnectTimerFactoryProvider = Provider<AutoConnectTimerFactory>(
  (ref) => Timer.new,
);

final initialShortcutPauseProvider = Provider<bool>((ref) => false);

enum AutoConnectPhase { off, waiting, connecting, paused, error }

class AutoConnectStatus {
  const AutoConnectStatus(this.phase, {this.deviceName, this.message});

  static const off = AutoConnectStatus(AutoConnectPhase.off);

  final AutoConnectPhase phase;
  final String? deviceName;
  final String? message;
}

/// Not auto-disposed: the pause after Leave and the blocked sessions must survive the
/// join page being rebuilt, and last until the process restarts.
final autoConnectControllerProvider =
    NotifierProvider<AutoConnectController, AutoConnectStatus>(
      AutoConnectController.new,
    );

/// Joins the selected paired publisher's session when the join page reports discovery
/// results (spec 2026-11-17-auto-connect-paired-publisher). Holds only the in-process
/// state the pure [AutoConnectPolicy] needs: pause, blocked sessions and backoff.
class AutoConnectController extends Notifier<AutoConnectStatus> {
  final Set<String> _blocked = {};
  final Map<String, int> _attempts = {};
  final Map<String, Timer> _cooling = {};
  List<DiscoverableSession> _lastSessions = const [];
  bool _paused = false;
  String? _stopMessage;
  String? _message;
  bool _inFlight = false;
  bool _attached = false;
  bool _shortcutPaused = false;
  Object? _shortcutRequest;
  Future<void> _pauseWrite = Future.value();
  int _pauseGeneration = 0;
  void Function()? _cancelShortcutDelay;

  @override
  AutoConnectStatus build() {
    _shortcutPaused = ref.read(initialShortcutPauseProvider);
    ref.listen(autoConnectSettingsProvider, (_, _) => unawaited(_evaluate()));
    ref.onDispose(cancelPending);
    ref.onDispose(() => _cancelShortcutDelay?.call());
    return _idleStatus();
  }

  AutoConnectSettings get _settings =>
      ref.read(autoConnectSettingsProvider).value ?? AutoConnectSettings.off;

  /// The join page is showing. Auto-connect only ever acts while it is: that page is
  /// unmounted while a session plays, which is what keeps a playing session from being
  /// replaced (a settings change made from the listener page must not join anything).
  void attach() => _attached = true;

  /// The join page went away: stop acting, drop scheduled retries and forget the last
  /// discovery result so a stale list is never acted on later.
  void detach() {
    _attached = false;
    _lastSessions = const [];
    cancelPending();
  }

  /// Called with every discovery result while the join page is mounted.
  Future<void> onDiscovery(List<DiscoverableSession> sessions) {
    _lastSessions = sessions;
    return _evaluate();
  }

  /// The user explicitly left a session: stop auto-connecting until the next app start or
  /// an explicit [resume], so the session just left is not immediately rejoined.
  void pauseAfterLeave(String? sessionId) {
    _paused = true;
    _pauseGeneration++;
    _shortcutRequest = null;
    _cancelShortcutDelay?.call();
    cancelPending();
    state = _idleStatus();
  }

  /// The user's explicit go-ahead; it may rejoin the session that was left (the desktop
  /// keeps one session id alive for hours by rotating its code).
  Future<void> resume() async {
    _paused = false;
    _message = null;
    if (_shortcutPaused) await _setShortcutPause(false);
    if (!ref.mounted) return;
    unawaited(_evaluate());
  }

  Future<void> disconnectShortcut() {
    pauseAfterLeave(null);
    ref.read(joinSessionViewModelProvider.notifier).cancelJoin();
    return _setShortcutPause(true);
  }

  Future<void> _setShortcutPause(bool paused) {
    _shortcutPaused = paused;
    state = _idleStatus();
    final storage = ref.read(autoConnectStorageProvider);
    return _pauseWrite = _pauseWrite
        .then<void>((_) {}, onError: (Object _, StackTrace _) {})
        .then((_) => storage.writeShortcutPause(paused));
  }

  /// A one-shot request uses the same settings, target selection and join
  /// view model as normal auto-connect. Its retries end with this request.
  Future<String?> connectShortcut({
    required bool Function() canJoin,
    required Future<void> Function() prepare,
    required void Function() onJoined,
  }) async {
    if (_shortcutRequest != null) return null;
    final request = _shortcutRequest = Object();
    bool current() => ref.mounted && identical(_shortcutRequest, request);
    cancelPending();
    try {
      await resume();
      if (!current()) return null;
      if (!canJoin()) return null;
      await prepare();
      if (!current()) return null;

      final settings = await ref.read(autoConnectSettingsProvider.future);
      if (!current()) return null;
      final id = settings.publisherDeviceId;
      if (id == null || id == publicRadioPublisherDeviceId) {
        return 'Choose a paired publisher in Settings → Auto-connect.';
      }

      final mode = ref.read(connectivityModeProvider);
      final cloudAllowed = ConnectivityModes.allowsCloud(mode);
      final lanAllowed = ref.read(lanEnabledProvider);
      bool eligible() =>
          current() &&
          canJoin() &&
          _settings.publisherDeviceId == id &&
          ref.read(connectivityModeProvider) == mode;

      final repository = ref.read(sessionsRepositoryProvider);
      final join = ref.read(joinSessionViewModelProvider.notifier);
      for (var attempt = 0; attempt < 3; attempt++) {
        if (!eligible()) return null;
        final lan = lanAllowed
            ? (await ref.read(trustedPublisherStoreProvider).list())
                  .where((publisher) => publisher.publisherDeviceId == id)
                  .firstOrNull
            : null;
        if (!eligible()) return null;

        Future<DiscoverableSession?> discover() async {
          if (!cloudAllowed || !eligible()) return null;
          // RelayControl discovery returns sessions for active viewer
          // pairings, and joinById checks the pairing again at join time.
          final sessions = await repository.discover().timeout(
            const Duration(seconds: 10),
            onTimeout: () => const [],
          );
          if (!eligible()) return null;
          return AutoConnectPolicy.pick(
            settings: settings.copyWith(enabled: true),
            paused: false,
            stopped: false,
            joinStatus: JoinSessionStatus.idle,
            sessions: sessions,
            blocked: const {},
            coolingDown: const {},
          );
        }

        if (ref.read(joinSessionViewModelProvider).isJoining) return null;
        if (lan != null) {
          await join.joinLan(
            lan,
            canCommit: eligible,
            cloudFallback: () async {
              final target = await discover();
              if (target == null) return null;
              try {
                return await repository.joinById(target.sessionId);
              } on SessionsFailure {
                return null;
              }
            },
          );
          if (!current()) return null;
          final result = ref.read(joinSessionViewModelProvider);
          if (result.status == JoinSessionStatus.joined) {
            onJoined();
            return null;
          }
          // Only retry an unavailable LAN route. Authorization and pin
          // failures stay visible and must never lead to another transport.
          final diagnostic = result.notice;
          if (diagnostic == null ||
              !JoinSessionViewModel.canFallBackFromLanDiagnostic(diagnostic)) {
            return result.errorMessage;
          }
        } else if (await discover() case final target?) {
          if (!eligible() || ref.read(joinSessionViewModelProvider).isJoining) {
            return null;
          }
          final failure = await join.joinDiscovered(
            target,
            canCommit: eligible,
          );
          if (!current()) return null;
          if (failure == null) {
            onJoined();
            return null;
          }
          if (failure != SessionsFailureKind.network &&
              failure != SessionsFailureKind.manualRetry &&
              failure != SessionsFailureKind.invalidCode &&
              failure != SessionsFailureKind.expiredCode) {
            return ref.read(joinSessionViewModelProvider).errorMessage;
          }
        } else if (!cloudAllowed) {
          return 'Pair with the selected publisher on the local network.';
        }
        if (attempt < 2 && eligible()) {
          await _waitForShortcutRetry();
        }
      }
      return eligible()
          ? '${settings.displayName} is unavailable. Check pairing and try the shortcut again.'
          : null;
    } finally {
      if (current()) {
        _shortcutRequest = null;
        state = _idleStatus();
      }
    }
  }

  Future<void> _waitForShortcutRetry() async {
    final ready = Completer<void>();
    final timer = ref.read(autoConnectTimerFactoryProvider)(
      const Duration(seconds: 3),
      ready.complete,
    );
    void cancel() {
      timer.cancel();
      if (!ready.isCompleted) ready.complete();
    }

    _cancelShortcutDelay = cancel;
    await ready.future;
    if (identical(_cancelShortcutDelay, cancel)) _cancelShortcutDelay = null;
  }

  /// Drops scheduled retries. Attempt counts are kept, so a session that already used its
  /// quick retries goes straight back to the long cooldown.
  void cancelPending() {
    for (final timer in _cooling.values) {
      timer.cancel();
    }
    _cooling.clear();
  }

  Future<void> _evaluate() async {
    if (_inFlight || !_attached || _shortcutRequest != null) return;
    final settings = _settings;
    final target = AutoConnectPolicy.pick(
      settings: settings,
      paused: _paused || _shortcutPaused,
      stopped: _stopMessage != null,
      joinStatus: ref.read(joinSessionViewModelProvider).status,
      sessions: _lastSessions,
      blocked: _blocked,
      coolingDown: _cooling.keys.toSet(),
    );
    if (target == null) {
      state = _idleStatus();
      return;
    }
    await _attempt(target, settings.displayName ?? target.publisherDeviceName);
  }

  Future<void> _attempt(DiscoverableSession target, String deviceName) async {
    final pauseGeneration = _pauseGeneration;
    _inFlight = true;
    state = AutoConnectStatus(
      AutoConnectPhase.connecting,
      deviceName: deviceName,
    );
    final SessionsFailureKind? failure;
    try {
      failure = await ref
          .read(joinSessionViewModelProvider.notifier)
          .joinDiscovered(target);
    } finally {
      _inFlight = false;
    }
    if (!ref.mounted || pauseGeneration != _pauseGeneration) return;
    if (failure == null) {
      _attempts.remove(target.sessionId);
      _message = null;
      state = _idleStatus();
      return;
    }
    final attempt = (_attempts[target.sessionId] ?? 0) + 1;
    _attempts[target.sessionId] = attempt;
    switch (AutoConnectPolicy.onFailure(failure, attempt, deviceName)) {
      case RetryAfter(:final delay, :final message):
        _message = message;
        // The page may have gone away while the join was in flight.
        if (!_attached) break;
        _cooling[target.sessionId] = ref.read(autoConnectTimerFactoryProvider)(
          delay,
          () {
            _cooling.remove(target.sessionId);
            unawaited(_evaluate());
          },
        );
      case BlockSession(:final message):
        _blocked.add(target.sessionId);
        _message = message;
      case StopAll(:final message):
        _stopMessage = message;
        cancelPending();
    }
    state = _idleStatus();
  }

  AutoConnectStatus _idleStatus() {
    final settings = _settings;
    if (_shortcutPaused) {
      return AutoConnectStatus(
        AutoConnectPhase.paused,
        deviceName: settings.displayName,
      );
    }
    if (!settings.isActive) return AutoConnectStatus.off;
    final name = settings.displayName;
    if (_stopMessage case final message?) {
      return AutoConnectStatus(
        AutoConnectPhase.error,
        deviceName: name,
        message: message,
      );
    }
    if (_paused) {
      return AutoConnectStatus(AutoConnectPhase.paused, deviceName: name);
    }
    return AutoConnectStatus(
      AutoConnectPhase.waiting,
      deviceName: name,
      message: _message,
    );
  }
}
