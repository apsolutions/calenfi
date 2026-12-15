import 'dart:async';

import 'package:calenfi/domain/models/calendar_event.dart';
import 'package:calenfi/domain/models/conference.dart';
import 'package:calenfi/domain/models/enums.dart';
import 'package:calenfi/domain/models/merged_event.dart';
import 'package:calenfi/features/calendar/calendar_state.dart';
import 'package:calenfi/features/calendar/event_details_sheet.dart';
import 'package:calenfi/l10n/app_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('no empty join action; an open sheet picks up the server URL', (
    tester,
  ) async {
    final stream = StreamController<CalendarEvent?>();
    addTearDown(stream.close);
    final event = CalendarEvent(
      id: 'temporary',
      title: 'Call',
      calendarId: 'calendar',
      source: const EventSource(accountId: 'a', calendarId: 'calendar'),
      startUtc: DateTime.utc(2026, 1, 1, 11),
      endUtc: DateTime.utc(2026, 1, 1, 12),
      conference: const Conference.pending(ConferenceType.teams),
    );
    final merged = MergedEvent(
      groupId: event.id,
      primary: event,
      sources: [event],
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          calendarInfoProvider.overrideWith(
            (ref) => const <String, CalendarInfo>{},
          ),
          pendingConferenceEventProvider(
            event.id,
          ).overrideWith((_) => stream.stream),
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
    final copy = find.byKey(const ValueKey('meeting-link-copy'));
    expect(copy, findsNothing);
    expect(find.textContaining('not confirmed'), findsOneWidget);
    stream.add(
      event
          .withLocalId('a:server')
          .copyWith(
            conference: const Conference(
              type: ConferenceType.teams,
              joinUrl: 'https://teams.microsoft.com/meet/123',
            ),
          ),
    );
    await tester.pumpAndSettle();
    expect(copy, findsOneWidget);
    expect(find.textContaining('not confirmed'), findsNothing);
  });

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
