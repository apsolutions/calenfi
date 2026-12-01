import 'package:calenfi/app/providers.dart';
import 'package:calenfi/data/local/db/database.dart';
import 'package:calenfi/data/repositories/contact_repository.dart';
import 'package:calenfi/features/calendar/calendar_state.dart';
import 'package:calenfi/features/event_editor/event_editor_screen.dart';
import 'package:calenfi/l10n/app_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

class _Contacts extends Fake implements ContactRepository {
  final added = <String>[];

  @override
  Future<void> bumpUse({required String email, String? displayName}) async {
    added.add(email);
  }
}

void main() {
  testWidgets('Enter adds the highlighted invitee and keeps the field ready', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(700, 1200));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final repo = _Contacts();
    final contacts = [
      for (final name in ['Anna', 'Anne'])
        ContactRow(
          id: name,
          displayName: name,
          email: '$name@example.test',
          source: 'manual',
          useCount: 0,
        ),
    ];
    final container = ProviderContainer(
      overrides: [
        calendarsListProvider.overrideWith((ref) => Stream.value([])),
        accountsStreamProvider.overrideWith((ref) => Stream.value([])),
        contactsStreamProvider.overrideWith((ref) => Stream.value(contacts)),
        contactRepositoryProvider.overrideWithValue(repo),
      ],
    );
    addTearDown(container.dispose);
    await container.read(contactsStreamProvider.future);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          home: const Scaffold(body: EventEditorScreen()),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final field = find.descendant(
      of: find.byType(Autocomplete<ContactRow>),
      matching: find.byType(TextField),
    );
    await tester.ensureVisible(field);
    await tester.tap(field);
    tester.testTextInput.enterText('Ann');
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(repo.added, ['Anne@example.test']);
    expect(tester.widget<TextField>(field).focusNode!.hasPrimaryFocus, isTrue);
    expect(tester.widget<TextField>(field).controller!.text, isEmpty);

    // Continue typing through the same input connection, without tapping again.
    tester.testTextInput.enterText('external@example.test');
    await tester.pumpAndSettle();
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(repo.added, ['Anne@example.test', 'external@example.test']);
    expect(tester.widget<TextField>(field).focusNode!.hasPrimaryFocus, isTrue);
    expect(tester.widget<TextField>(field).controller!.text, isEmpty);
  });
}
