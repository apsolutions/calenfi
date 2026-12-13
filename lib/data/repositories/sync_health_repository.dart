import 'package:drift/drift.dart';

import '../../domain/models/enums.dart';
import '../local/db/database.dart';
import 'account_repository.dart';
import 'event_repository.dart';

/// Local diagnostics, never attached to a calendar or sent to its provider.
class SyncIssue {
  const SyncIssue({
    required this.account,
    required this.since,
    this.itemId,
    this.accountId,
    this.operation,
    this.title,
    this.retries = 0,
    this.httpStatus,
  });
  final String account;
  final String? accountId;
  final DateTime since;
  final int? itemId;
  final String? operation;
  final String? title;
  final int retries;
  final int? httpStatus;

  bool get exhausted => retries >= EventRepository.retryLimit;
  bool get missing => httpStatus == 404 || httpStatus == 410;
  bool needsAlert(DateTime now) =>
      itemId == null ||
      exhausted ||
      now.difference(since) >= const Duration(minutes: 15);
}

class SyncHealthRepository {
  SyncHealthRepository(this.db);
  final AppDatabase db;

  Stream<void> changes() => db
      .customSelect(
        'SELECT id, retry_count FROM outbox',
        readsFrom: {db.outbox, db.accounts},
      )
      .watch()
      .map((_) {});

  Future<List<SyncIssue>> inspect(DateTime now) async {
    final results = <SyncIssue>[];
    final rows = await db
        .customSelect(
          '''
      SELECT o.id, o.op, o.retry_count, o.created_at, e.title,
             a.id AS account_id, a.display_name, h.http_status
      FROM outbox o LEFT JOIN events e ON e.id = o.event_id
      LEFT JOIN accounts a ON e.account_id = a.id
      LEFT JOIN outbox_health h ON h.item_id = o.id
      WHERE o.retry_count > 0 OR o.created_at <= ?
      ORDER BY o.created_at, o.id
    ''',
          variables: [
            Variable.withInt(
              now
                      .subtract(const Duration(minutes: 15))
                      .millisecondsSinceEpoch ~/
                  1000,
            ),
          ],
        )
        .get();
    for (final r in rows) {
      results.add(
        SyncIssue(
          itemId: r.read<int>('id'),
          accountId: r.readNullable<String>('account_id'),
          account: r.readNullable<String>('display_name') ?? '—',
          title: r.readNullable<String>('title'),
          operation: r.read<String>('op'),
          retries: r.read<int>('retry_count'),
          httpStatus: r.readNullable<int>('http_status'),
          since: DateTime.fromMillisecondsSinceEpoch(
            r.read<int>('created_at') * 1000,
            isUtc: true,
          ),
        ),
      );
    }
    for (final a in await AccountRepository(db).allAccounts()) {
      final interval = a.refresh.effectiveInterval;
      if (interval == Duration.zero) continue;
      // Do not alarm for first-run setup or a single slow refresh.
      var last = a.lastSyncUtc;
      if (last == null && !a.incomingHealthy) {
        final row = await db
            .customSelect(
              'SELECT MIN(started) AS first_run '
              'FROM sync_runs WHERE account_id = ?',
              variables: [Variable(a.id)],
            )
            .getSingle();
        final ms = row.readNullable<int>('first_run');
        if (ms != null) {
          last = DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);
        }
      }
      if (last == null) continue;
      final age = now.difference(last);
      if (age >= const Duration(hours: 1) && age >= interval * 2) {
        results.add(
          SyncIssue(
            account: a.displayName,
            accountId: a.id,
            since: last,
            operation:
                a.status == AccountStatus.needsReconnect ||
                    a.status == AccountStatus.authError
                ? 'auth'
                : 'stale',
          ),
        );
      }
    }
    return results;
  }

  /// One receipt shared by both Android engines. No names or meeting details.
  Future<bool> claim(List<SyncIssue> issues, DateTime now) async {
    final keys = [
      for (final i in issues)
        if (i.needsAlert(now))
          i.itemId == null
              ? 'stale:${i.since.millisecondsSinceEpoch}'
              : 'item:${i.itemId}',
    ]..sort();
    if (keys.isEmpty) {
      if (await db
              .customSelect('SELECT 1 FROM sync_health_alert WHERE id = 1')
              .getSingleOrNull() ==
          null) {
        return false;
      }
      return (await db.customUpdate(
            'DELETE FROM sync_health_alert WHERE id = 1',
          )) >
          0;
    }
    final ms = now.millisecondsSinceEpoch;
    final changed = await db.customUpdate(
      '''
      INSERT INTO sync_health_alert (id, fingerprint, sent_ms) VALUES (1, ?, ?)
      ON CONFLICT(id) DO UPDATE SET fingerprint=excluded.fingerprint, sent_ms=excluded.sent_ms
      WHERE fingerprint != excluded.fingerprint OR sent_ms > excluded.sent_ms OR sent_ms <= ?
    ''',
      variables: [
        Variable(keys.join(',')),
        Variable(ms),
        Variable(ms - const Duration(days: 1).inMilliseconds),
      ],
    );
    return changed == 1;
  }

  Future<void> release(DateTime now) => db.customStatement(
    'DELETE FROM sync_health_alert WHERE sent_ms = ?',
    [now.millisecondsSinceEpoch],
  );
}
