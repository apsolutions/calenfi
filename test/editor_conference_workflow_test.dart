import 'dart:io';
import 'package:calenfi/app/conference_defaults.dart';
import 'package:calenfi/app/providers.dart';
import 'package:calenfi/data/repositories/event_repository.dart';
import 'package:calenfi/data/repositories/account_repository.dart';
import 'package:calenfi/data/repositories/notes_repository.dart';
import 'package:calenfi/domain/models/account.dart';
import 'package:calenfi/domain/models/attendee.dart';
import 'package:calenfi/features/event_editor/guest_changes.dart';
import 'package:calenfi/features/event_editor/busy_picker.dart';
import 'package:calenfi/domain/models/calendar.dart';
import 'package:calenfi/domain/models/calendar_event.dart';
import 'package:calenfi/domain/models/conference.dart';
import 'package:calenfi/domain/models/enums.dart';
import 'package:calenfi/domain/models/merged_event.dart';
import 'package:calenfi/features/calendar/calendar_state.dart';
import 'package:calenfi/features/calendar/pending_edits.dart';
import 'package:calenfi/features/event_editor/event_editor_screen.dart';
import 'package:calenfi/features/settings/settings_screen.dart';
import 'package:calenfi/l10n/app_localizations.dart';
import 'package:calenfi/sync/sync_engine.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

class _Events extends Fake implements EventRepository {}

class _Accounts extends Fake implements AccountRepository {}

class _Sync extends Fake implements SyncEngine {}

class _Notes extends Fake implements NotesRepository {
  @override
  Future<String?> read(MergedEvent m) async => null;
}

class _Pending extends PendingEditsNotifier {
  _Pending() : super(_Events(), _Sync());
  CalendarEvent? event;
  Set<String>? targets;
  @override
  Future<void> stage(
    CalendarEvent updated,
    Duration delay, {
    String op = 'update',
    CalendarEvent? original,
    Set<String>? busyCalendars,
    bool busyFollowing = false,
    RecurrenceScope scope = RecurrenceScope.thisOnly,
  }) async {
    event = updated;
    targets = busyCalendars;
  }
}

void main() {
  const accounts = [
    Account(
      id: 'm',
      email: 'm@example.test',
      displayName: 'Office',
      provider: ProviderType.graph,
    ),
    Account(
      id: 'g',
      email: 'g@example.test',
      displayName: 'Google',
      provider: ProviderType.google,
    ),
    Account(
      id: 'y',
      email: 'y@example.test',
      displayName: 'Yandex',
      provider: ProviderType.caldav,
    ),
  ];
  const calendars = [
    Calendar(id: 'c1', accountId: 'g', name: 'Google', color: 0xff999999),
    Calendar(id: 'c2', accountId: 'y', name: 'Yandex', color: 0xff999999),
    Calendar(
      id: 'c3',
      accountId: 'g',
      name: 'Other Google calendar',
      color: 0xff999999,
    ),
    Calendar(id: 'c4', accountId: 'm', name: 'Office', color: 0xff999999),
    Calendar(id: 'c5', accountId: 'y', name: 'Personal', color: 0xff999999),
  ];
  late File file;
  late Directory dir;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('calenfi-conference-test-');
    file = File('${dir.path}/defaults.json');
    final defaults = ConferenceDefaults(file);
    defaults.set('c1', 'meet|g');
    defaults.set('c2', 'telemost|y');
    defaults.dispose();
  });
  tearDown(() => dir.deleteSync(recursive: true));
  testWidgets('settings menu persists and clears only the chosen calendar', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(360, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          accountsStreamProvider.overrideWith((_) => Stream.value(accounts)),
          calendarsStreamProvider.overrideWith((_) => Stream.value(calendars)),
          accountRepositoryProvider.overrideWithValue(_Accounts()),
          conferenceDefaultsProvider.overrideWith(
            (_) => ConferenceDefaults(file),
          ),
          notesSyncChannelProvider.overrideWith((_) async => null),
        ],
        child: const MaterialApp(
          locale: Locale('ru'),
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          home: SettingsScreen(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const PageStorageKey('settings-calendars-y')));
    await tester.pumpAndSettle();
    final menu = find.byKey(const ValueKey('conference-default-c2'));
    await tester.tap(menu);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Meet · g@example.test').last);
    await tester.pumpAndSettle();
    Map<String, String> reload() {
      final container = ProviderContainer(
        overrides: [
          conferenceDefaultsProvider.overrideWith(
            (_) => ConferenceDefaults(file),
          ),
        ],
      );
      try {
        return container.read(conferenceDefaultsProvider);
      } finally {
        container.dispose();
      }
    }

    expect(reload(), {'c1': 'meet|g', 'c2': 'meet|g'});
    await tester.tap(menu);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Нет').last);
    await tester.pumpAndSettle();
    expect(reload(), {'c1': 'meet|g'});
    expect(tester.takeException(), isNull);
  });
  final menu = find.byKey(const ValueKey('event-editor-conference-dropdown'));
  final calMenu = find.byKey(const ValueKey('event-editor-calendar-dropdown'));
  const link = 'https://telemost.yandex.ru/j/123456789';
  Future<_Pending> pump(WidgetTester tester, {CalendarEvent? existing}) async {
    await tester.binding.setSurfaceSize(const Size(500, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final pending = _Pending();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          accountsStreamProvider.overrideWith((_) => Stream.value(accounts)),
          calendarsListProvider.overrideWith((_) => Stream.value(calendars)),
          conferenceDefaultsProvider.overrideWith(
            (_) => ConferenceDefaults(file),
          ),
          notesRepositoryProvider.overrideWithValue(_Notes()),
          pendingEditsProvider.overrideWith((_) => pending),
          busySelectionProvider.overrideWith((ref, id) async => <String>{}),
        ],
        child: MaterialApp(
          locale: const Locale('ru'),
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          home: Scaffold(body: EventEditorScreen(existing: existing)),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return pending;
  }

  for (final add in [false, true]) {
    testWidgets('suggest the native host, opt in only (add=$add)', (tester) async {
      final pending = await pump(tester);
      Future<void> calendar(String id) async {
        tester.widget<DropdownButton<String>>(calMenu).onChanged!(id);
        await tester.pumpAndSettle();
      }

      final button = find.byKey(const ValueKey('editor-add-native-conference'));
      expect(button, findsNothing); // saved default for c1
      await calendar('c3');
      expect(find.text('Добавить Meet'), findsOneWidget);
      await calendar('c5');
      expect(find.text('Добавить Телемост'), findsOneWidget);
      await calendar('c4');
      expect(find.text('Добавить Teams'), findsOneWidget);
      expect(tester.widget<DropdownButton<String?>>(menu).value, isNull);
      if (add) {
        await tester.ensureVisible(button);
        await tester.tap(button);
        await tester.pumpAndSettle();
        expect(button, findsNothing);
        expect(tester.widget<DropdownButton<String?>>(menu).value, 'teams|m');
      }
      await tester.tap(find.text('Готово'));
      await tester.pumpAndSettle();
      expect(pending.event!.calendarId, 'c4');
      if (add) {
        expect(pending.event!.conference!.accountId, 'm');
        expect(pending.event!.conference!.type, ConferenceType.teams);
        expect(pending.event!.conference!.isReady, isFalse);
      } else {
        expect(pending.event!.conference, isNull);
      }
    });
  }

  testWidgets('a guest reviews the proposal instead of staging a rename', (
    tester,
  ) async {
    final e = CalendarEvent(
      id: 'y:invite',
      calendarId: 'c2',
      title: 'Meeting & team',
      description: 'private details',
      myResponse: ResponseStatus.accepted,
      startUtc: DateTime.utc(2026, 12, 17, 10).toLocal(),
      endUtc: DateTime.utc(2026, 12, 17, 11).toLocal(),
      source: const EventSource(accountId: 'y', calendarId: 'c2'),
      attendees: const [
        Attendee(email: 'host@example.test', isOrganizer: true),
        Attendee(email: 'y@example.test'),
      ],
    );
    final pending = await pump(tester, existing: e);
    final l = L10n.of(tester.element(find.byType(EventEditorScreen)));
    expect(find.text(l.guestChangeHint), findsOneWidget);
    expect(calMenu, findsNothing);
    await tester.enterText(find.byType(TextField).first, 'Renamed');
    await tester.tap(find.text(l.edDone));
    await tester.pumpAndSettle();
    expect(find.text(l.guestCompose), findsOneWidget);
    expect(find.text(l.guestAddOnly), findsNothing);
    expect(pending.event, isNull);
    final changes = GuestChanges(
      e,
      e.copyWith(title: 'Other &bcc=x', startUtc: e.startUtc.toUtc()),
    );
    expect(changes.rescheduled, isFalse);
    final draft = changes.draft('host@example.test', l, {'new@example.test'})!;
    expect(draft.queryParameters.keys, unorderedEquals(['subject', 'body']));
    expect(draft.queryParameters['body'], contains('new@example.test'));
    expect(draft.queryParameters['body'], isNot(contains('private details')));
    expect(changes.draft('host@example.test?bcc=x', l, {}), isNull);
    await tester.tap(find.text(l.detCancel));
    await tester.pumpAndSettle();
    expect(pending.event, isNull);
  });

  testWidgets(
    'busy dropdown keeps source and sends only the selected destination',
    (tester) async {
      final pending = await pump(tester);
      final picker = find.byKey(const ValueKey('busy-calendars'));
      await tester.tap(picker);
      await tester.pumpAndSettle();
      final dest = find.byKey(const ValueKey('busy-target-c2'));
      expect(
        tester
            .widget<CheckboxListTile>(
              find.byKey(const ValueKey('busy-target-c1')),
            )
            .onChanged,
        isNull,
      );
      await tester.ensureVisible(dest);
      await tester.tap(dest);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Готово'));
      await tester.pumpAndSettle();
      expect(pending.targets, {'c2'});
      expect(pending.event!.calendarId, 'c1');
    },
  );

  testWidgets(
    'new calendar loads its persisted host; explicit link survives switching',
    (tester) async {
      final pending = await pump(tester);
      String? value() => tester.widget<DropdownButton<String?>>(menu).value;
      Future<void> choose(String id) async {
        tester.widget<DropdownButton<String>>(calMenu).onChanged!(id);
        await tester.pumpAndSettle();
      }

      expect(value(), 'meet|g');
      await choose('c2');
      expect(value(), 'telemost|y');
      await choose('c3');
      expect(value(), isNull);
      await tester.tap(menu);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Вставить ссылку Телемоста').last);
      await tester.pumpAndSettle();
      final field = find.byKey(const ValueKey('editor-telemost-url'));
      await tester.enterText(field, 'https://invalid.test/j/123');
      await tester.tap(find.text('Готово'));
      await tester.pumpAndSettle();
      expect(pending.event, isNull);
      expect(find.text('Введите ссылку на встречу Телемоста'), findsOneWidget);
      await tester.enterText(field, link);
      await choose('c2');
      expect(value(), 'paste');
      await tester.tap(find.text('Готово'));
      await tester.pumpAndSettle();
      expect(pending.event!.calendarId, 'c2');
      expect(pending.event!.conference!.joinUrl, link);
      expect(pending.event!.conference!.accountId, isNull);
      expect(pending.event!.description, contains(link));
    },
  );
  testWidgets(
    'edit does not apply defaults; replacing pasted URL preserves notes',
    (tester) async {
      const old = Conference(
        type: ConferenceType.telemost,
        joinUrl: 'https://telemost.yandex.ru/j/987',
      );
      final existing = CalendarEvent(
        id: 'e',
        calendarId: 'c1',
        title: 'event',
        startUtc: DateTime.utc(2030),
        endUtc: DateTime.utc(2030, 1, 1, 1),
        description: descriptionWithConference('Original agenda', old),
        conference: old,
        source: const EventSource(accountId: 'g', calendarId: 'c1'),
      );
      final pending = await pump(tester, existing: existing);
      expect(tester.widget<DropdownButton<String?>>(menu).value, 'telemost|');
      tester.widget<DropdownButton<String?>>(menu).onChanged!('paste');
      await tester.pumpAndSettle();
      final field = find.byKey(const ValueKey('editor-telemost-url'));
      expect(tester.widget<TextField>(field).controller!.text, old.joinUrl);
      await tester.enterText(field, link);
      await tester.tap(find.text('Готово'));
      await tester.pumpAndSettle();
      expect(pending.event!.conference!.joinUrl, link);
      expect(
        pending.event!.description,
        descriptionWithConference('Original agenda', pending.event!.conference),
      );
    },
  );
}
