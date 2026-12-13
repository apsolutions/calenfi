import 'package:calenfi/data/local/db/database.dart';
import 'package:calenfi/data/repositories/account_repository.dart';
import 'package:calenfi/data/repositories/event_repository.dart';
import 'package:calenfi/domain/models/account.dart';
import 'package:calenfi/domain/models/attendee.dart';
import 'package:calenfi/domain/models/calendar.dart';
import 'package:calenfi/domain/models/calendar_event.dart';
import 'package:calenfi/domain/models/enums.dart';
import 'package:calenfi/features/calendar/pending_edits.dart';
import 'package:calenfi/sync/sync_engine.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

class _Sync extends Fake implements SyncEngine {
  @override
  Future<void> syncAccountById(String id) async {}
}

void main() {
  late AppDatabase db;
  late EventRepository repo;
  late PendingEditsNotifier edits;
  CalendarEvent gym(int day, {String? series}) => CalendarEvent(
    id: 'gym-$day',
    calendarId: 'src',
    title: 'Private gym',
    startUtc: DateTime.utc(2026, 12, day, 10),
    endUtc: DateTime.utc(2026, 12, day, 11),
    recurrenceId: series,
    description: 'private details',
    location: 'private address',
    attendees: const [Attendee(email: 'friend@example.org')],
    source: const EventSource(
      accountId: 'g',
      calendarId: 'src',
      providerEventId: 'abc',
    ),
  );

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
    repo = EventRepository(db);
    edits = PendingEditsNotifier(repo, _Sync());
    final accounts = AccountRepository(db);
    for (final id in ['g', 'school', 'office']) {
      await accounts.upsertAccount(
        Account(
          id: id,
          email: '$id@example.org',
          displayName: id,
          provider: id == 'school' ? ProviderType.ews : ProviderType.google,
        ),
      );
    }
    await accounts.upsertCalendars([
      for (final (id, account) in [
        ('src', 'g'),
        ('class', 'school'),
        ('work', 'office'),
        ('ro', 'office'),
      ])
        Calendar(
          id: id,
          accountId: account,
          name: id,
          color: 1,
          readOnly: id == 'ro',
        ),
    ]);
  });
  tearDown(() async {
    edits.dispose();
    await db.close();
  });

  test(
    'only selected writable calendars receive a private, content-free block',
    () async {
      final event = gym(14);
      await repo.putLocalClean(event);
      await repo.setBusyCalendars(event, {'src', 'class', 'ro', 'missing'});
      await repo.setBusyCalendars(event, {'class'});
      final item = (await repo.pendingOutbox()).single;
      expect(item.op, 'create');
      expect(item.payloadJson, isNot(contains('private details')));
      final block = (await repo.getById(item.eventId))!;
      expect(block.calendarId, 'class');
      expect(block.source.accountId, 'school');
      expect(block.startUtc.toUtc(), event.startUtc);
      expect(block.title, 'Занят');
      expect(block.showAs, ShowAs.busy);
      expect(block.visibility, EventVisibility.private);
      expect(block.attendees, isEmpty);
      expect(block.location, isNull);
      expect(block.description, isNull);
      expect(block.conference, isNull);
      expect(block.reminders, isEmpty);
      expect(await repo.busyCalendars(event.id), {'class'});
      final serverCopy = block.copyWith(
        source: block.source.copyWith(providerEventId: 'EWS-item-id'),
      );
      await repo.acknowledgeWrite(item, block, serverCopy);
      await repo.applyPull(
        calendarId: 'class',
        upserts: [serverCopy.withLocalId('remote-id')],
        deletedProviderIds: [],
        windowStart: DateTime.utc(2026, 12),
        windowEnd: DateTime.utc(2027),
        keepIds: {'remote-id'},
      );
      await repo.applyPull(
        calendarId: 'src',
        upserts: [
          event.copyWith(endUtc: event.endUtc.add(const Duration(hours: 1))),
        ],
        deletedProviderIds: [],
      );
      final moved = (await repo.pendingOutbox()).single;
      expect(moved.eventId, 'remote-id');
      expect(moved.op, 'update');
      final changed = (await repo.getById('remote-id'))!;
      expect(changed.endUtc.toUtc().hour, 12);
      await repo.acknowledgeWrite(moved, changed, changed);
      await repo.applyPull(
        calendarId: 'src',
        upserts: [event.copyWith(showAs: ShowAs.free)],
        deletedProviderIds: [],
      );
      expect((await repo.pendingOutbox()).single.op, 'delete');
      expect(await repo.busyCalendars(event.id), isEmpty);
    },
  );

  test(
    'cancel does not emit blocks; confirmation and ID change create them once',
    () async {
      final event = gym(14);
      await edits.stage(
        event,
        const Duration(minutes: 1),
        op: 'create',
        busyCalendars: {'work'},
      );
      await edits.cancel(event.id);
      expect(await repo.pendingOutbox(), isEmpty);
      await edits.stage(
        event,
        Duration.zero,
        op: 'create',
        busyCalendars: {'work'},
      );
      final item = (await repo.pendingOutbox()).single;
      expect(item.eventId, event.id);
      await repo.acknowledgeWrite(item, event, event.withId('saved'));
      expect(await repo.busyCalendars('saved'), {'work'});
      final block = (await repo.pendingOutbox()).single;
      expect(block.op, 'create');
      await repo.hardDelete('saved');
      final delete = (await repo.pendingOutbox()).last;
      expect(delete.eventId, block.eventId);
      expect(delete.op, 'delete');
    },
  );

  test(
    'future blocks follow this exact series only, including later pulls',
    () async {
      final first = gym(14, series: 'gym');
      final again = gym(21, series: 'gym');
      await repo.upsertAll([
        gym(7, series: 'gym'),
        first,
        again,
        gym(22, series: 'other'),
      ]);
      await repo.setBusyCalendars(first, {'class'}, following: true);
      expect((await repo.pendingOutbox()).length, 2);
      expect(await repo.busyCalendars('gym-7'), isEmpty);
      expect(await repo.busyCalendars('gym-22'), isEmpty);
      await repo.applyPull(
        calendarId: 'src',
        upserts: [gym(28, series: 'gym')],
        deletedProviderIds: [],
      );
      expect(await repo.busyCalendars('gym-28'), {'class'});
      await repo.setBusyCalendars(again, {});
      await repo.applyPull(
        calendarId: 'src',
        upserts: [again],
        deletedProviderIds: [],
      );
      expect(await repo.busyCalendars('gym-21'), isEmpty);
      expect(await repo.busyCalendars('gym-28'), {'class'});
      await repo.setBusyCalendars(again, {}, following: true);
      expect(await repo.busyCalendars('gym-14'), {'class'});
      expect(await repo.busyCalendars('gym-21'), isEmpty);
      expect(await repo.busyCalendars('gym-28'), isEmpty);
    },
  );
}
