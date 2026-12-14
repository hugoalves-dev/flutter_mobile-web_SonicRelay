import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';
import 'package:quick_actions/quick_actions.dart';

import 'app/di/app_providers.dart';
import 'app/di/lan_providers.dart';
import 'app/env/app_config.dart';
import 'app/sonic_relay_app.dart';
import 'core/diagnostics/sonic_log.dart';
import 'core/platform/host_platform.dart';
import 'core/storage/auto_connect_storage.dart';
import 'core/storage/background_playback_storage.dart';
import 'core/storage/connectivity_mode_storage.dart';
import 'core/storage/coturn_override_storage.dart';
import 'core/storage/initial_server_setup_storage.dart';
import 'core/storage/onboarding_storage.dart';
import 'core/storage/relay_mode_storage.dart';
import 'core/storage/server_config_storage.dart';
import 'core/storage/theme_mode_storage.dart';
import 'features/auto_connect/presentation/auto_connect_controller.dart';
import 'features/auto_connect/presentation/publisher_shortcuts.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  final shortcutInbox = isAndroidHost ? PublisherShortcutInbox() : null;
  if (shortcutInbox != null) {
    unawaited(
      const QuickActions()
          .initialize(shortcutInbox.receive)
          .catchError(
            (Object error) =>
                sonicLog('Shortcuts', 'Initialization failed: $error'),
          ),
    );
  }

  const secureStorage = FlutterSecureStorage();
  final shortcutPaused =
      isAndroidHost &&
      await const AutoConnectStorage(secureStorage).readShortcutPause();
  final savedServerUrl =
      await const ServerConfigStorage(secureStorage).read() ??
      AppConfig.defaultServerUrl;
  final savedRelayMode = await const RelayModeStorage(secureStorage).read();
  final savedConnectivityMode = await const ConnectivityModeStorage(
    secureStorage,
  ).read();
  final savedCoturnOverride = await const CoturnOverrideStorage(
    secureStorage,
  ).read();
  final savedKeepPlaying = await const BackgroundPlaybackStorage(
    secureStorage,
  ).read();
  final savedThemeMode = await const ThemeModeStorage(secureStorage).read();
  final savedOnboardingCompleted = await const OnboardingStorage(
    secureStorage,
  ).read();
  final initialServerSetupCompleted = await const InitialServerSetupStorage(
    secureStorage,
  ).read();
  final diagnosticsDirectory = kIsWeb
      ? 'web'
      : (await getApplicationSupportDirectory()).path;

  runApp(
    ProviderScope(
      overrides: [
        initialShortcutPauseProvider.overrideWithValue(shortcutPaused),
        serverUrlProvider.overrideWith(() => ServerUrlNotifier(savedServerUrl)),
        relayModeProvider.overrideWith(() => RelayModeNotifier(savedRelayMode)),
        connectivityModeProvider.overrideWith(
          () => ConnectivityModeNotifier(savedConnectivityMode),
        ),
        coturnOverrideProvider.overrideWith(
          () => CoturnOverrideNotifier(savedCoturnOverride),
        ),
        backgroundPlaybackEnabledProvider.overrideWith(
          () => BackgroundPlaybackNotifier(savedKeepPlaying),
        ),
        themeModeProvider.overrideWith(() => ThemeModeNotifier(savedThemeMode)),
        onboardingCompletedProvider.overrideWith(
          () => OnboardingCompletedNotifier(savedOnboardingCompleted),
        ),
        initialServerSetupCompletedProvider.overrideWith(
          () =>
              InitialServerSetupCompletedNotifier(initialServerSetupCompleted),
        ),
        diagnosticsDirectoryProvider.overrideWithValue(diagnosticsDirectory),
      ],
      child: SonicRelayApp(shortcutInbox: shortcutInbox),
    ),
  );
}
