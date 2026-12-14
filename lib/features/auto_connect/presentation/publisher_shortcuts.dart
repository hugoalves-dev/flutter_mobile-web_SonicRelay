import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:quick_actions/quick_actions.dart';

import '../../../app/di/app_providers.dart';
import '../../../app/di/lan_providers.dart';
import '../../../app/router/app_router.dart';
import '../../listener/presentation/listener_view_model.dart';
import '../../sessions/presentation/join_session_view_model.dart';
import 'auto_connect_controller.dart';

enum PublisherShortcut {
  connect('connect_to_publisher', 'ic_shortcut_connect'),
  disconnect('disconnect_from_publisher', 'ic_shortcut_disconnect');

  const PublisherShortcut(this.id, this.icon);
  final String id;
  final String icon;

  ShortcutItem item(Locale locale) {
    final portuguese = locale.languageCode == 'pt';
    final label = switch (this) {
      connect =>
        portuguese ? 'Conectar ao transmissor' : 'Connect to publisher',
      disconnect =>
        portuguese ? 'Desconectar do transmissor' : 'Disconnect from publisher',
    };
    return ShortcutItem(type: id, localizedTitle: label, icon: icon);
  }
}

/// Initialized before startup storage reads. Deliver the latest intent once
/// the router is mounted, and deliver subsequent launches directly.
class PublisherShortcutInbox {
  PublisherShortcut? _pending;
  ValueChanged<PublisherShortcut>? _dispatch;

  void receive(String id) {
    final action = PublisherShortcut.values
        .where((item) => item.id == id)
        .firstOrNull;
    if (action == null) return;
    final dispatch = _dispatch;
    if (dispatch == null) {
      _pending = action;
    } else {
      dispatch(action);
    }
  }

  void bind(ValueChanged<PublisherShortcut> dispatch) {
    _dispatch = dispatch;
    final pending = _pending;
    _pending = null;
    if (pending != null) dispatch(pending);
  }

  void unbind() => _dispatch = null;
}

final publisherShortcutCoordinatorProvider =
    Provider<PublisherShortcutCoordinator>(PublisherShortcutCoordinator.new);

class PublisherShortcutCoordinator {
  PublisherShortcutCoordinator(this._ref);
  final Ref _ref;

  PublisherShortcut? _running;
  Future<void>? _teardown;
  Object? _request;

  Future<void> dispatch(
    PublisherShortcut action, {
    required ValueChanged<String> showMessage,
  }) async {
    if (_running == action) return;
    _running = action;
    final controller = _ref.read(autoConnectControllerProvider.notifier);
    final router = _ref.read(appRouterProvider);
    final request = _request = Object();
    bool current() => _ref.mounted && identical(request, _request);

    try {
      switch (action) {
        case PublisherShortcut.disconnect:
          final join = _ref.read(joinSessionViewModelProvider);
          final pause = controller.disconnectShortcut();
          final hasSession = _hasSessionRoute(router);
          final leave = hasSession || join.session != null
              ? _ref
                    .read(listenerViewModelProvider.notifier)
                    .leave(pauseAutoConnect: false)
              : Future<void>.value();
          if (hasSession) router.go('/join');
          final teardown = _teardown = Future.wait<void>([
            pause,
            leave,
          ]).then((_) {});
          try {
            await teardown;
          } finally {
            if (identical(_teardown, teardown)) _teardown = null;
          }
        case PublisherShortcut.connect:
          if (_teardown case final teardown?) await teardown;
          if (!current()) return;
          final message = await controller.connectShortcut(
            canJoin: () => current() && !_hasSessionRoute(router),
            prepare: _prepare,
            onJoined: () {
              if (current() && !_hasSessionRoute(router)) {
                router.go('/session/waiting');
              }
            },
          );
          if (!current()) return;
          if (message != null) showMessage(message);
      }
    } on Object {
      if (current()) {
        showMessage(
          action == PublisherShortcut.connect
              ? 'Unable to connect through the shortcut. Open SonicRelay and try again.'
              : 'Unable to complete the shortcut disconnect. Open SonicRelay to check playback.',
        );
      }
    } finally {
      if (current()) _running = null;
    }
  }

  Future<void> _prepare() async {
    if (!_ref.read(onboardingCompletedProvider)) {
      throw StateError('Finish onboarding first.');
    }
    if (_ref.read(lanOnlyActiveProvider)) return;
    if (_ref.read(deviceReadinessProvider).status ==
        DeviceReadinessStatus.restoring) {
      await _ref
          .read(deviceReadinessProvider.notifier)
          .initialize()
          .timeout(const Duration(seconds: 25));
    }
    final status = _ref.read(deviceReadinessProvider).status;
    if (status != DeviceReadinessStatus.ready &&
        status != DeviceReadinessStatus.pairingRequired) {
      throw StateError('Device identity is unavailable.');
    }
  }

  bool _hasSessionRoute(GoRouter router) {
    bool isSession(String path) =>
        path == '/listener' || path == '/session/waiting';
    return isSession(router.routeInformationProvider.value.uri.path) ||
        router.routerDelegate.currentConfiguration.matches.any(
          (match) => isSession(match.matchedLocation),
        );
  }
}
