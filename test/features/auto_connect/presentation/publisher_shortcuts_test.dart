import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sonic_relay/features/auto_connect/presentation/publisher_shortcuts.dart';

void main() {
  test('consumes a cold intent once and dispatches warm intents directly', () {
    final inbox = PublisherShortcutInbox();
    final actions = <PublisherShortcut>[];

    inbox.receive('connect_to_publisher');
    inbox.receive('unknown');
    expect(actions, isEmpty);

    inbox.bind(actions.add);
    inbox.bind(actions.add);
    inbox.receive('disconnect_from_publisher');
    inbox.receive('public_radio');

    expect(actions, [PublisherShortcut.connect, PublisherShortcut.disconnect]);
  });

  test('latest cold intent wins before the router is ready', () {
    final inbox = PublisherShortcutInbox();
    final actions = <PublisherShortcut>[];

    inbox.receive('connect_to_publisher');
    inbox.receive('disconnect_from_publisher');
    inbox.bind(actions.add);

    expect(actions, [PublisherShortcut.disconnect]);
  });

  test('locale changes preserve shortcut IDs and icons', () {
    for (final action in PublisherShortcut.values) {
      final english = action.item(const Locale('en'));
      final portuguese = action.item(const Locale('pt', 'BR'));

      expect(english.type, portuguese.type);
      expect(english.icon, portuguese.icon);
      expect(english.localizedTitle, isNot(portuguese.localizedTitle));
    }
  });
}
