import 'package:drift/drift.dart';

import '../../domain/models/calendar_event.dart';
import '../../domain/models/enums.dart';
import '../../sync/usage_sync_plan.dart';
import '../local/db/database.dart';

/// Append-only device observations, not claims about provider creation time.
/// No meeting titles, bodies, attendees or credentials are retained.
class EventSequenceRepository {
  EventSequenceRepository(this.db);
  final AppDatabase db;

  Future<void> append({
    required DateTime at,
    required String kind,
    required String origin,
    String? calendarId,
    String? eventId,
    DateTime? start,
    DateTime? previousStart,
    bool? allDay,
    bool? recurring,
    bool? fresh,
    DateTime? providerCreated,
    DateTime? providerModified,
  }) => db.writeTransaction(() async {
    await db.customStatement(
      'INSERT INTO usage_sequence(observed_ms, week_minute, kind, origin, '
      'calendar_id, event_id, start_ms, previous_start_ms, start_week_minute, '
      'lead_minutes, all_day, recurring, fresh) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      [
        at.millisecondsSinceEpoch,
        CalendarOpening.minuteOfWeek(at.toLocal()),
        kind,
        origin,
        calendarId,
        eventId,
        start?.millisecondsSinceEpoch,
        previousStart?.millisecondsSinceEpoch,
        start == null ? null : CalendarOpening.minuteOfWeek(start.toLocal()),
        start?.difference(at).inMinutes,
        allDay == null ? null : (allDay ? 1 : 0),
        recurring == null ? null : (recurring ? 1 : 0),
        fresh == null ? null : (fresh ? 1 : 0),
      ],
    );
    if (providerCreated != null || providerModified != null) {
      await db.customStatement(
        'INSERT INTO usage_sequence_source_times VALUES (last_insert_rowid(), ?, ?)',
        [
          providerCreated?.millisecondsSinceEpoch,
          providerModified?.millisecondsSinceEpoch,
        ],
      );
    }
  });

  Future<void> opening(DateTime at, {bool? fresh}) async {
    final last = await db
        .customSelect(
          "SELECT MAX(observed_ms) AS last FROM usage_sequence WHERE kind = 'opening'",
        )
        .getSingle();
    final previous = last.readNullable<int>('last');
    final ms = at.millisecondsSinceEpoch;
    if (previous != null && ms >= previous && ms - previous < 60000) return;
    await append(at: at, kind: 'opening', origin: 'device', fresh: fresh);
    await prune(at);
  }

  Future<Map<String, Event>> snapshot(String calendarId) async => {
    for (final e in await (db.select(
      db.events,
    )..where((e) => e.calendarId.equals(calendarId))).get())
      e.id: e,
  };

  /// Called inside applyPull's transaction: failed/rolled-back pulls produce
  /// no sequence. A pull boundary lets offline gaps and polling batches be
  /// identified during analysis; first_seen is never labelled created.
  Future<void> pulled(
    String calendarId,
    Map<String, Event> before, {
    DateTime? at,
    Map<String, EventSource> sources = const {},
  }) async {
    final now = at ?? DateTime.now();
    final state = await db
        .customSelect(
          'SELECT last_observed_ms FROM usage_sequence_calendars WHERE calendar_id = ?',
          variables: [Variable(calendarId)],
        )
        .getSingleOrNull();
    final after = await snapshot(calendarId);
    for (final current in after.values) {
      final old = before[current.id];
      String? kind;
      if (state == null) {
        kind = 'baseline';
      } else if (old == null) {
        kind = 'first_seen';
      } else if (current.deletedRemotely != old.deletedRemotely ||
          current.status != old.status ||
          current.myResponse != old.myResponse) {
        kind = 'state_changed';
      } else if (!current.startUtc.isAtSameMomentAs(old.startUtc) ||
          !current.endUtc.isAtSameMomentAs(old.endUtc)) {
        kind = 'rescheduled';
      }
      if (kind == null) continue;
      await append(
        at: now,
        kind: kind,
        origin: 'remote_observed',
        calendarId: calendarId,
        eventId: current.id,
        start: current.startUtc,
        previousStart: old?.startUtc,
        allDay: current.allDay,
        recurring:
            current.recurrenceId != null || current.recurrenceRule != null,
        providerCreated: current.dirty ? null : sources[current.id]?.createdUtc,
        providerModified: current.dirty
            ? null
            : sources[current.id]?.modifiedUtc,
      );
    }
    for (final old in before.values.where((e) => !after.containsKey(e.id))) {
      // Window eviction does not prove a remote cancellation.
      await append(
        at: now,
        kind: 'cache_left',
        origin: 'remote_observed',
        calendarId: calendarId,
        eventId: old.id,
        start: old.startUtc,
        allDay: old.allDay,
        recurring: old.recurrenceId != null || old.recurrenceRule != null,
      );
    }
    await append(
      at: now,
      kind: 'pull_completed',
      origin: 'device',
      calendarId: calendarId,
    );
    await db.customStatement(
      'INSERT OR REPLACE INTO usage_sequence_calendars VALUES (?, ?)',
      [calendarId, now.millisecondsSinceEpoch],
    );
    await prune(now);
  }

  Future<void> local(CalendarEvent event, Event? previous) async {
    final kind = previous == null
        ? 'local_created'
        : event.status == EventStatus.cancelled &&
              previous.status != event.status
        ? 'local_cancelled'
        : !event.startUtc.isAtSameMomentAs(previous.startUtc) ||
              !event.endUtc.isAtSameMomentAs(previous.endUtc)
        ? 'local_rescheduled'
        : null;
    if (kind == null) return;
    await append(
      at: DateTime.now(),
      kind: kind,
      origin: 'local_action',
      calendarId: event.calendarId,
      eventId: event.id,
      start: event.startUtc,
      previousStart: previous?.startUtc,
      allDay: event.allDay,
      recurring: event.isRecurring,
    );
  }

  Future<void> prune(DateTime now) async {
    await db.customStatement(
      'DELETE FROM usage_sequence WHERE observed_ms < ?',
      [now.subtract(const Duration(days: 180)).millisecondsSinceEpoch],
    );
    await db.customStatement(
      'DELETE FROM usage_sequence WHERE id < '
      '(SELECT id FROM usage_sequence ORDER BY id DESC LIMIT 1 OFFSET 99999)',
    );
    await db.customStatement(
      'DELETE FROM usage_sequence_source_times WHERE '
      'sequence_id NOT IN (SELECT id FROM usage_sequence)',
    );
  }

  /// Cursor pagination preserves order for equal timestamps and avoids
  /// silently truncating an export. Historical sync_openings remain separate.
  Future<List<Map<String, Object?>>> read({
    int afterId = 0,
    int limit = 1000,
  }) async {
    final rows = await db
        .customSelect(
          'SELECT s.*, t.created_ms AS provider_created_ms, t.modified_ms AS provider_modified_ms '
          'FROM usage_sequence s LEFT JOIN usage_sequence_source_times t ON t.sequence_id = s.id '
          'WHERE s.id > ? ORDER BY s.id LIMIT ?',
          variables: [Variable(afterId), Variable(limit.clamp(1, 10000))],
        )
        .get();
    return rows.map((r) => r.data).toList();
  }

  /// Descriptive counts only. Baseline imports and expanded recurring
  /// occurrences are excluded from arrival statistics. Remote counts describe
  /// discovery, not creation. Keep origins separate rather than pooling them.
  Future<List<Map<String, Object?>>> timingSummary() async {
    final rows = await db.customSelect('''
      SELECT kind, origin, week_minute / 60 AS observed_hour_of_week,
        start_week_minute / 60 AS start_hour_of_week,
        CASE WHEN lead_minutes IS NULL THEN 'unknown'
             WHEN lead_minutes < 0 THEN 'already_started'
             WHEN lead_minutes < 15 THEN 'under_15m'
             WHEN lead_minutes < 60 THEN '15m_to_1h'
             WHEN lead_minutes < 1440 THEN '1h_to_1d'
             WHEN lead_minutes < 10080 THEN '1d_to_7d'
             ELSE '7d_or_more' END AS lead_bucket,
        COUNT(*) AS observations,
        COUNT(DISTINCT observed_ms) AS observation_batches
      FROM usage_sequence
      WHERE kind = 'opening' OR
        (kind IN ('first_seen', 'rescheduled', 'local_created', 'local_rescheduled')
         AND all_day = 0 AND recurring = 0)
      GROUP BY kind, origin, observed_hour_of_week, start_hour_of_week, lead_bucket
      ORDER BY kind, observed_hour_of_week, start_hour_of_week, lead_bucket
    ''').get();
    return rows.map((r) => r.data).toList();
  }
}
