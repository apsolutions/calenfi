import 'package:calenfi/domain/models/calendar_event.dart';
import 'package:calenfi/domain/models/merged_event.dart';
import 'package:calenfi/features/calendar/calendar_state.dart';
import 'package:calenfi/features/calendar/event_details_sheet.dart';
import 'package:calenfi/l10n/app_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'long macOS event uses the bottom of a short window',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(800, 360));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final start = DateTime.utc(2026, 12, 4, 12);
      final event = CalendarEvent(
        id: 'long-event',
        calendarId: 'calendar',
        source: const EventSource(accountId: 'account', calendarId: 'calendar'),
        title: 'Review',
        description: List.filled(30, 'Agenda item').join('\n'),
        startUtc: start,
        endUtc: start.add(const Duration(hours: 1)),
      );
      final merged = MergedEvent(
        groupId: 'group',
        primary: event,
        sources: [event],
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            calendarInfoProvider.overrideWith(
              (ref) => const <String, CalendarInfo>{},
            ),
          ],
          child: MaterialApp(
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            home: Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  onPressed: () => showEventDetails(context, merged),
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();

      final sheet = find.byType(BottomSheet);
      final viewport = find.ancestor(
        of: find.text('Delete'),
        matching: find.byType(SingleChildScrollView),
      );
      expect(tester.getBottomLeft(viewport).dy, tester.getBottomLeft(sheet).dy);
      expect(find.text('Delete').hitTestable(), findsNothing);
      await tester.drag(viewport, const Offset(0, -1600));
      await tester.pumpAndSettle();
      expect(find.text('Edit').hitTestable(), findsOneWidget);
      await tester.tap(find.text('Delete').hitTestable());
      await tester.pumpAndSettle();
      expect(find.text('Delete event?'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );
}
