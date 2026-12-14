import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../app/di/lan_providers.dart';
import '../../pairing/domain/device_pairing.dart';
import '../domain/auto_connect_settings.dart';
import 'auto_connect_settings_notifier.dart';
import 'paired_publishers_provider.dart';

/// Settings → Auto-connect: one global switch plus the single paired publisher to join
/// automatically (issue #65). Off by default.
class AutoConnectSection extends ConsumerStatefulWidget {
  const AutoConnectSection({super.key});

  @override
  ConsumerState<AutoConnectSection> createState() => _AutoConnectSectionState();
}

class _AutoConnectSectionState extends ConsumerState<AutoConnectSection> {
  bool _needsDevice = false;

  @override
  Widget build(BuildContext context) {
    final settings =
        ref.watch(autoConnectSettingsProvider).value ?? AutoConnectSettings.off;
    final lanOnly = ref.watch(lanOnlyActiveProvider);
    final publishers = lanOnly ? null : ref.watch(pairedPublishersProvider);
    final localPublishers = ref.watch(lanEnabledProvider)
        ? ref.watch(trustedPublishersProvider).value ?? []
        : [];
    final cloudPublishers = publishers?.value ?? [];
    final choices = <String, String>{
      for (final publisher in localPublishers)
        if (publisher.publisherDeviceId != publicRadioPublisherDeviceId)
          publisher.publisherDeviceId: publisher.name,
      for (final pairing in cloudPublishers)
        pairing.publisherDeviceId: _label(pairing),
    };
    final notifier = ref.read(autoConnectSettingsProvider.notifier);
    final textTheme = Theme.of(context).textTheme;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!lanOnly)
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            value: settings.isActive,
            title: const Text('Automatically connect to selected device'),
            subtitle: const Text(
              'Joins the chosen PC without a code when it is streaming and '
              'this screen is open.',
            ),
            onChanged: (value) {
              if (value && settings.publisherDeviceId == null) {
                setState(() => _needsDevice = true);
                return;
              }
              setState(() => _needsDevice = false);
              notifier.setEnabled(value);
            },
          ),
        if (!lanOnly && _needsDevice)
          Text(
            'Choose a device first.',
            style: textTheme.bodySmall?.copyWith(
              color: Theme.of(context).colorScheme.error,
            ),
          ),
        if (choices.isNotEmpty || lanOnly || publishers is AsyncData)
          _PublisherList(
            publishers: choices,
            selectedId: settings.publisherDeviceId,
            onSelected: (id) {
              setState(() => _needsDevice = false);
              notifier.select(id, choices[id]!);
            },
          )
        else if (publishers is AsyncError)
          Text('Could not load paired devices.', style: textTheme.bodySmall)
        else
          const Padding(
            padding: EdgeInsets.all(8),
            child: Center(child: CircularProgressIndicator()),
          ),
      ],
    );
  }

  static String _label(DevicePairing pairing) => pairing.hasPublisherDeviceName
      ? pairing.publisherDeviceName!
      : pairing.publisherDeviceId;
}

class _PublisherList extends StatelessWidget {
  const _PublisherList({
    required this.publishers,
    required this.selectedId,
    required this.onSelected,
  });

  final Map<String, String> publishers;
  final String? selectedId;
  final ValueChanged<String> onSelected;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    if (publishers.isEmpty) {
      return Text(
        'Pair with a PC to use auto-connect.',
        style: textTheme.bodySmall,
      );
    }
    final revoked = selectedId != null && !publishers.containsKey(selectedId);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (revoked)
          Text(
            'Pairing revoked — choose another device',
            style: textTheme.bodySmall?.copyWith(
              color: Theme.of(context).colorScheme.error,
            ),
          ),
        Material(
          color: Colors.transparent,
          child: RadioGroup<String>(
            groupValue: selectedId,
            onChanged: (id) {
              if (id != null) onSelected(id);
            },
            child: Column(
              children: [
                for (final entry in publishers.entries)
                  RadioListTile<String>(
                    contentPadding: EdgeInsets.zero,
                    value: entry.key,
                    title: Text(entry.value),
                    subtitle: Text(entry.key),
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}
