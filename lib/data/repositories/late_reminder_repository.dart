import 'package:drift/drift.dart';
import '../../domain/models/calendar_event.dart';
import '../local/db/database.dart';

/// Durable one-time catch-up for recently discovered/changed meetings only.
class LateReminderRepository {
  LateReminderRepository(this.db);
  final AppDatabase db;

  Future<int?> claim(CalendarEvent event, DateTime now) =>
      db.writeTransaction(() async {
        if (event.allDay ||
            event.isCancelled ||
            !event.endUtc.isAfter(now) ||
            now.difference(event.startUtc) > const Duration(minutes: 15)) {
          return null;
        }
        final row = await db
            .customSelect(
              '''
      SELECT MAX(id) AS id FROM usage_sequence
      WHERE event_id = ? AND start_ms = ? AND observed_ms >= ? AND observed_ms <= ?
      AND kind IN ('first_seen', 'rescheduled', 'local_created', 'local_rescheduled')
    ''',
              variables: [
                Variable(event.id),
                Variable(event.startUtc.millisecondsSinceEpoch),
                Variable(
                  now
                      .subtract(const Duration(minutes: 15))
                      .millisecondsSinceEpoch,
                ),
                Variable(now.millisecondsSinceEpoch),
              ],
            )
            .getSingle();
        final id = row.readNullable<int>('id');
        if (id == null) return null;
        await db.customStatement(
          'DELETE FROM late_reminder_receipts WHERE claimed_ms < ?',
          [now.subtract(const Duration(days: 180)).millisecondsSinceEpoch],
        );
        final changed = await db.customUpdate(
          'INSERT OR IGNORE INTO late_reminder_receipts VALUES (?, ?, ?)',
          variables: [
            Variable(event.id),
            Variable(event.startUtc.millisecondsSinceEpoch),
            Variable(now.millisecondsSinceEpoch),
          ],
        );
        return changed == 1 ? 0x40000000 + (id % 0x3ffff000) : null;
      });

  Future<void> release(CalendarEvent event) => db.customStatement(
    'DELETE FROM late_reminder_receipts WHERE event_id = ? AND start_ms = ?',
    [event.id, event.startUtc.millisecondsSinceEpoch],
  );
}
