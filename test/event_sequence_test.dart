import 'package:calenfi/data/local/db/database.dart';
import 'package:calenfi/data/repositories/event_repository.dart';
import 'package:calenfi/data/repositories/event_sequence_repository.dart';
import 'package:calenfi/data/repositories/sync_usage_repository.dart';
import 'package:calenfi/data/repositories/late_reminder_repository.dart';
import 'package:calenfi/data/providers/calendar/caldav/ics.dart';
import 'package:calenfi/domain/models/calendar_event.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late AppDatabase db;
  late EventRepository events;
  late EventSequenceRepository sequence;
  final start = DateTime.utc(2026, 11, 4, 12);
  CalendarEvent meeting(String id, {DateTime? at}) => CalendarEvent(
    id: id,
    calendarId: 'c',
    title: 'Must not enter usage log',
    startUtc: at ?? start,
    endUtc: (at ?? start).add(const Duration(hours: 1)),
    source: const EventSource(accountId: 'a', calendarId: 'c'),
  );
  Future<void> pull(List<CalendarEvent> items) =>
      events.applyPull(calendarId: 'c', upserts: items, deletedProviderIds: []);
  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    events = EventRepository(db);
    sequence = EventSequenceRepository(db);
  });
  tearDown(() => db.close());

  test('provider creation is retained separately from discovery', () async {
    final created = start.subtract(const Duration(hours: 1));
    final modified = start.subtract(const Duration(minutes: 5));
    final event = meeting('remote').copyWith(
      source: EventSource(
        accountId: 'a',
        calendarId: 'c',
        createdUtc: created,
        modifiedUtc: modified,
      ),
    );
    await pull([event]);
    final row = (await sequence.read()).first;
    expect(row['provider_created_ms'], created.millisecondsSinceEpoch);
    expect(row['provider_modified_ms'], modified.millisecondsSinceEpoch);
    expect(row['observed_ms'], isNot(created.millisecondsSinceEpoch));
  });

  test('CalDAV CREATED is not replaced by DTSTAMP', () {
    final withCreated = parseIcs(
      'BEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\nUID:x\r\n'
      'DTSTART:20261104T120000Z\r\nDTEND:20261104T130000Z\r\n'
      'CREATED:20261104T110000Z\r\nDTSTAMP:20261104T115500Z\r\n'
      'END:VEVENT\r\nEND:VCALENDAR\r\n',
    ).single;
    expect(withCreated.createdUtc, start.subtract(const Duration(hours: 1)));
    final noCreated = parseIcs(
      'BEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\nUID:x\r\n'
      'DTSTART:20261104T120000Z\r\nDTEND:20261104T130000Z\r\n'
      'DTSTAMP:20261104T115500Z\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n',
    ).single;
    expect(noCreated.createdUtc, isNull);
  });

  test(
    'late discovery gets one durable catch-up, failed delivery may retry',
    () async {
      final event = meeting('sudden');
      final now = start.add(const Duration(minutes: 2));
      await sequence.append(
        at: now,
        kind: 'first_seen',
        origin: 'remote_observed',
        eventId: event.id,
        start: start,
      );
      final receipts = LateReminderRepository(db);
      final claims = await Future.wait([
        receipts.claim(event, now),
        receipts.claim(event, now),
      ]);
      expect(claims.whereType<int>().length, 1);
      expect(await LateReminderRepository(db).claim(event, now), isNull);
      await receipts.release(event);
      expect(await receipts.claim(event, now), isNotNull);
    },
  );

  test(
    'initial import and stale discovery do not cause catch-up storms',
    () async {
      final event = meeting('old');
      await sequence.append(
        at: start,
        kind: 'baseline',
        origin: 'remote_observed',
        eventId: event.id,
        start: start,
      );
      final receipts = LateReminderRepository(db);
      expect(await receipts.claim(event, start), isNull);
      await sequence.append(
        at: start,
        kind: 'first_seen',
        origin: 'remote_observed',
        eventId: event.id,
        start: start,
      );
      expect(
        await receipts.claim(event, start.add(const Duration(minutes: 16))),
        isNull,
      );
      expect(
        await receipts.claim(event, start.add(const Duration(hours: 1))),
        isNull,
      );
    },
  );

  test(
    'timing summary separates sources and excludes imports and repeats',
    () async {
      for (final kind in ['baseline', 'first_seen', 'local_created']) {
        await sequence.append(
          at: start.subtract(const Duration(minutes: 10)),
          kind: kind,
          origin: kind == 'local_created' ? 'local_action' : 'remote_observed',
          start: start,
          allDay: false,
          recurring: false,
        );
      }
      await sequence.append(
        at: start,
        kind: 'first_seen',
        origin: 'remote_observed',
        start: start,
        allDay: false,
        recurring: true,
      );
      final rows = await sequence.timingSummary();
      expect(rows.length, 2);
      expect(rows.map((r) => r['kind']).toSet(), {
        'first_seen',
        'local_created',
      });
      expect(rows.every((r) => r['lead_bucket'] == 'under_15m'), isTrue);
      expect(rows.every((r) => r['observations'] == 1), isTrue);
    },
  );

  test('initial import, polling, arrival and move remain distinct', () async {
    await pull([meeting('old')]);
    await pull([meeting('old')]);
    await pull([meeting('old'), meeting('new')]);
    await pull([meeting('new', at: start.add(const Duration(minutes: 30)))]);
    final rows = await sequence.read();
    expect(rows.map((r) => r['kind']), [
      'baseline',
      'pull_completed',
      'pull_completed',
      'first_seen',
      'pull_completed',
      'rescheduled',
      'pull_completed',
    ]);
    final moved = rows.firstWhere((r) => r['kind'] == 'rescheduled');
    expect(moved['previous_start_ms'], start.millisecondsSinceEpoch);
    expect(rows.toString(), isNot(contains('Must not enter')));
    expect((await sequence.read(afterId: rows[3]['id'] as int)).length, 3);
  });

  test(
    'local create and reschedule do not repeat on same writes or rekey',
    () async {
      await events.putLocalDirty(meeting('local'));
      await events.putLocalDirty(meeting('local'));
      await events.putLocalDirty(
        meeting('local', at: start.add(const Duration(hours: 1))),
      );
      await events.rekeyLocalDirtyAndOutbox('local', meeting('server'));
      expect((await sequence.read()).map((r) => r['kind']), [
        'local_created',
        'local_rescheduled',
      ]);
    },
  );

  test(
    'opening sequence includes manual-only use and deduplicates focus churn',
    () async {
      final usage = SyncUsageRepository(db);
      await usage.recordOpening(start, []);
      await usage.recordOpening(start.add(const Duration(seconds: 20)), []);
      await usage.recordOpening(start.add(const Duration(minutes: 2)), []);
      final rows = await sequence.read();
      expect(rows.length, 2);
      expect(rows.every((r) => r['kind'] == 'opening'), isTrue);
      expect(rows.first['fresh'], isNull);
    },
  );

  test(
    'rollback discards sequence and calendar initialization together',
    () async {
      await expectLater(
        db.transaction(() async {
          await pull([meeting('old')]);
          throw StateError('rollback');
        }),
        throwsStateError,
      );
      expect(await sequence.read(), isEmpty);
      await pull([meeting('old')]);
      expect((await sequence.read()).first['kind'], 'baseline');
    },
  );

  test(
    'lead measures discovery-to-start, including already started meetings',
    () async {
      await sequence.append(
        at: start.add(const Duration(minutes: 10)),
        kind: 'first_seen',
        origin: 'remote_observed',
        start: start,
      );
      expect((await sequence.read()).single['lead_minutes'], -10);
    },
  );
}
