import 'package:drift/drift.dart';

import '../../sync/usage_sync_plan.dart';
import '../../domain/models/account.dart';
import '../../domain/models/enums.dart';
import '../local/db/database.dart';
import 'event_sequence_repository.dart';

/// Device-local usage only; no titles, attendees, tokens or remote telemetry.
class SyncUsageRepository {
  SyncUsageRepository(this.db);
  final AppDatabase db;

  Future<void> recordRun(
    String accountId,
    DateTime start,
    DateTime end,
    bool ok,
  ) async {
    await db.customStatement(
      'INSERT INTO sync_runs(account_id, started, finished, ok) VALUES (?, ?, ?, ?)',
      [
        accountId,
        start.millisecondsSinceEpoch,
        end.millisecondsSinceEpoch,
        ok ? 1 : 0,
      ],
    );
    await _prune(end);
  }

  Future<List<SyncTiming>> timings() async {
    final rows = await db
        .customSelect(
          'SELECT * FROM (SELECT * FROM sync_runs ORDER BY id DESC LIMIT 2048) ORDER BY id',
        )
        .get();
    return [
      for (final r in rows)
        SyncTiming(
          r.read<String>('account_id'),
          DateTime.fromMillisecondsSinceEpoch(
            r.read<int>('started'),
            isUtc: true,
          ),
          DateTime.fromMillisecondsSinceEpoch(
            r.read<int>('finished'),
            isUtc: true,
          ),
          r.read<int>('ok') == 1,
        ),
    ];
  }

  Future<Map<String, SyncTiming>> latestSuccessful() async {
    final rows = await db
        .customSelect(
          'SELECT * FROM sync_runs WHERE id IN '
          '(SELECT MAX(id) FROM sync_runs WHERE ok = 1 GROUP BY account_id)',
        )
        .get();
    return {
      for (final r in rows)
        r.read<String>('account_id'): SyncTiming(
          r.read<String>('account_id'),
          DateTime.fromMillisecondsSinceEpoch(
            r.read<int>('started'),
            isUtc: true,
          ),
          DateTime.fromMillisecondsSinceEpoch(
            r.read<int>('finished'),
            isUtc: true,
          ),
          true,
        ),
    };
  }

  Future<void> recordOpening(
    DateTime local,
    List<Account> accounts,
  ) => db.writeTransaction(() async {
    final now = local.toUtc();
    final latest = await latestSuccessful();
    final automatic = accounts
        .where((a) => a.refresh.effectiveInterval != Duration.zero)
        .toList();
    if (automatic.isEmpty) {
      await EventSequenceRepository(db).opening(local);
      return;
    }
    final fresh = automatic.every((a) {
      final run = latest[a.id];
      return a.incomingHealthy &&
          run != null &&
          !run.finished.isAfter(now) &&
          !run.started.isAfter(now) &&
          now.difference(run.started) <= UsageSyncPlan.freshness;
    });
    await EventSequenceRepository(db).opening(local, fresh: fresh);
    // Window focus churn (dialogs / notifications) is not a new opening.
    final previous = await db
        .customSelect('SELECT MAX(opened) AS last FROM sync_openings')
        .getSingle();
    final last = previous.readNullable<int>('last');
    if (last != null &&
        now.millisecondsSinceEpoch >= last &&
        now.millisecondsSinceEpoch - last < 60000) {
      return;
    }
    await db.customStatement(
      'INSERT INTO sync_openings(opened, week_minute, fresh) VALUES (?, ?, ?)',
      [
        now.millisecondsSinceEpoch,
        CalendarOpening.minuteOfWeek(local),
        fresh ? 1 : 0,
      ],
    );
    await _prune(now);
  });

  Future<UsageSyncPlan> plan(DateTime now) async {
    final rows = await db
        .customSelect('SELECT * FROM sync_openings ORDER BY opened')
        .get();
    final openings = [
      for (final r in rows)
        CalendarOpening(
          DateTime.fromMillisecondsSinceEpoch(
            r.read<int>('opened'),
            isUtc: true,
          ),
          r.read<int>('week_minute'),
          r.read<int>('fresh') == 1,
        ),
    ];
    return UsageSyncPlan.learn(
      openings,
      await timings(),
      now,
      meetings: await _meetingStarts(openings, now),
    );
  }

  Future<List<DateTime>> _meetingStarts(
    List<CalendarOpening> openings,
    DateTime now,
  ) async {
    var firstOpening = now.toUtc();
    if (openings.isNotEmpty) {
      firstOpening = openings.first.at.toUtc();
      for (final opening in openings.skip(1)) {
        final at = opening.at.toUtc();
        if (at.isBefore(firstOpening)) firstOpening = at;
      }
    }
    final from = firstOpening.subtract(UsageSyncPlan.maximumAfterMeeting);
    // A meeting just beyond the seven-day horizon can still imply an opening
    // inside it when the learned offset is positive.
    final to = now
        .toUtc()
        .add(UsageSyncPlan.meetingPredictionHorizon)
        .add(UsageSyncPlan.maximumBeforeMeeting);
    final selected = db.selectOnly(db.events, distinct: true)
      ..addColumns([db.events.startUtc]);
    final query =
        selected.join([
          innerJoin(
            db.calendars,
            db.calendars.id.equalsExp(db.events.calendarId),
          ),
        ])..where(
          db.calendars.visible.equals(true) &
              db.events.deletedRemotely.equals(false) &
              db.events.allDay.equals(false) &
              db.events.showAs.equals(ShowAs.busy.index) &
              db.events.status.isNotIn([EventStatus.cancelled.index]) &
              db.events.myResponse.isNotIn([ResponseStatus.declined.index]) &
              db.events.startUtc.isBiggerOrEqualValue(from) &
              db.events.startUtc.isSmallerOrEqualValue(to),
        );
    final result = await query.get();
    return [
      for (final row in result)
        if (row.read(db.events.startUtc) case final DateTime start)
          start.toUtc(),
    ];
  }

  Future<void> _prune(DateTime now) async {
    final cutoff = now
        .subtract(const Duration(days: 56))
        .millisecondsSinceEpoch;
    // Retain 56 observed days, not 56 elapsed days: background syncs and
    // holidays must not erase the only evidence of the user's habits.
    await db.customStatement(
      'DELETE FROM sync_openings WHERE opened <= ? AND '
      '(opened / 86400000) NOT IN '
      '(SELECT DISTINCT opened / 86400000 FROM sync_openings '
      'WHERE opened <= ? ORDER BY opened / 86400000 DESC LIMIT ?)',
      [
        now.millisecondsSinceEpoch,
        now.millisecondsSinceEpoch,
        UsageSyncPlan.historyDays,
      ],
    );
    await db.customStatement('DELETE FROM sync_runs WHERE finished < ?', [
      cutoff,
    ]);
  }
}
