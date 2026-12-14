import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../app/di/app_providers.dart';
import '../../../app/theme/app_spacing.dart';
import 'auto_connect_controller.dart';

/// Lives on the join page and is the only thing that drives auto-connect: it feeds
/// discovery results to [AutoConnectController], refreshes discovery on app resume and
/// network recovery, and shows the auto-connect status. Being on the join page is what
/// keeps auto-connect from ever replacing a session that is already playing.
class AutoConnectBanner extends ConsumerStatefulWidget {
  const AutoConnectBanner({super.key, this.discoverCloud = true});

  final bool discoverCloud;

  @override
  ConsumerState<AutoConnectBanner> createState() => _AutoConnectBannerState();
}

class _AutoConnectBannerState extends ConsumerState<AutoConnectBanner>
    with WidgetsBindingObserver {
  late final AutoConnectController _controller;
  StreamSubscription<bool>? _network;
  bool _visible = false;

  @override
  void initState() {
    super.initState();
    _controller = ref.read(autoConnectControllerProvider.notifier);
    WidgetsBinding.instance.addObserver(this);
    if (!widget.discoverCloud) return;
    ref.listenManual(discoverableSessionsProvider, (_, next) {
      if (next case AsyncData(:final value)) {
        unawaited(_controller.onDiscovery(value));
      }
    });
    _network = ref.read(networkMonitorProvider).onChanged.listen((online) {
      if (online) _refreshDiscovery();
    });
  }

  /// Mounted is not visible: Settings, Pairing or Help pushed over the join page keep it
  /// (and this banner) alive underneath. Auto-connect acts only while the join page is
  /// the current route, so it never joins — and navigates away — while the user is
  /// editing preferences, and re-evaluates as soon as the join page is back on top.
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!widget.discoverCloud) return;
    final visible = ModalRoute.of(context)?.isCurrent ?? true;
    if (visible == _visible) return;
    _visible = visible;
    // Providers must not change while the tree is building; apply after this frame.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _visible != visible) return;
      if (!visible) {
        _controller.detach();
        return;
      }
      _controller.attach();
      if (ref.read(discoverableSessionsProvider).value case final sessions?) {
        unawaited(_controller.onDiscovery(sessions));
      }
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_network?.cancel());
    if (widget.discoverCloud) _controller.detach();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _refreshDiscovery();
  }

  void _refreshDiscovery() {
    if (mounted && widget.discoverCloud) {
      ref.invalidate(discoverableSessionsProvider);
    }
  }

  @override
  Widget build(BuildContext context) {
    final status = ref.watch(autoConnectControllerProvider);
    if (status.phase == AutoConnectPhase.off ||
        (!widget.discoverCloud && status.phase != AutoConnectPhase.paused)) {
      return const SizedBox.shrink();
    }

    final theme = Theme.of(context);
    final device = status.deviceName ?? 'the selected device';
    final (icon, title) = switch (status.phase) {
      AutoConnectPhase.connecting => (
        Icons.sync_rounded,
        'Connecting to $device…',
      ),
      AutoConnectPhase.paused => (
        Icons.pause_circle_outline_rounded,
        'Auto-connect paused (you left the session)',
      ),
      AutoConnectPhase.error => (
        Icons.error_outline_rounded,
        status.message ?? 'Auto-connect stopped.',
      ),
      _ => (Icons.autorenew_rounded, 'Auto-connect: waiting for $device'),
    };
    final detail = status.phase == AutoConnectPhase.waiting
        ? status.message
        : null;

    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.md),
      child: Row(
        children: [
          Icon(icon, size: 20, color: theme.colorScheme.primary),
          const SizedBox(width: AppSpacing.sm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: theme.textTheme.bodyMedium),
                if (detail != null)
                  Text(detail, style: theme.textTheme.bodySmall),
              ],
            ),
          ),
          if (status.phase == AutoConnectPhase.paused)
            TextButton(
              onPressed: () async {
                try {
                  await _controller.resume();
                } on Object {
                  if (context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text(
                          'Unable to save auto-connect preferences.',
                        ),
                      ),
                    );
                  }
                }
              },
              child: const Text('Resume'),
            ),
        ],
      ),
    );
  }
}
