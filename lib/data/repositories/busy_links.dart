part of 'event_repository.dart';

/// Local ownership, not a title/time heuristic: a hand-made "Busy" event is
/// never a target for edits or deletion. Nothing identifying the source is
/// serialized to the destination provider.
extension BusyLinks on EventRepository {
  // EWS CreateItem returns ItemId, but FindItem builds local IDs from
  // calendar:UID and the (mutable) occurrence start. Only an exact ItemId
  // in the original calendar can transfer ownership to the new local key.
  Future<void> _rebindExchangeBlocks(
    String calendar,
    List<CalendarEvent> upserts,
  ) async {
    if (upserts.isEmpty) return;
    final rows = await _db
        .customSelect(
          'SELECT e.id, e.provider_event_id FROM busy_links l '
          'JOIN events e ON e.id=l.block_id JOIN accounts a ON e.account_id=a.id '
          'WHERE l.target_id = ? AND e.calendar_id = ? AND a.provider = ? '
          'AND e.dirty = 0 AND e.provider_event_id IS NOT NULL',
          variables: [
            Variable.withString(calendar),
            Variable.withString(calendar),
            Variable.withInt(ProviderType.ews.index),
          ],
        )
        .get();
    if (rows.isEmpty) return;
    final current = {
      for (final e in upserts)
        if (e.calendarId == calendar && e.source.providerEventId != null)
          e.source.providerEventId!: e.id,
    };
    for (final row in rows) {
      final old = row.read<String>('id');
      final fresh = current[row.read<String>('provider_event_id')];
      if (fresh == null || fresh == old) continue;
      await _db.customStatement(
        'UPDATE busy_links SET block_id = ? WHERE block_id = ?',
        [fresh, old],
      );
    }
  }

  Future<Map<String, String>> _links(String id) async {
    final rows = await _db
        .customSelect(
          'SELECT target_id, block_id FROM busy_links WHERE source_id = ?',
          variables: [Variable.withString(id)],
        )
        .get();
    return {
      for (final row in rows)
        row.read<String>('target_id'): row.read<String>('block_id'),
    };
  }

  Future<Set<String>> busyCalendars(String id) async =>
      (await _links(await resolveEventId(id))).keys.toSet();

  Future<Set<String>> _linkedSources(String calendar) async {
    final rows = await _db
        .customSelect(
          'SELECT DISTINCT source_id FROM busy_links JOIN events ON events.id = source_id '
          'WHERE events.calendar_id = ?',
          variables: [Variable.withString(calendar)],
        )
        .get();
    return rows.map((r) => r.read<String>('source_id')).toSet();
  }

  /// Use the actual master identifier, never the subject of the meeting.
  /// Google/Graph reference their master; CalDAV uses the resource URL.
  static String? seriesKey(CalendarEvent event) {
    final id = event.recurrenceId;
    if (id == null) return null;
    final href = event.source.providerEventId;
    if (href != null && href.contains('/') && int.tryParse(id) != null) {
      return href;
    }
    return id;
  }

  Future<void> setBusyCalendars(
    CalendarEvent reference,
    Set<String> targets, {
    bool following = false,
  }) => _db.writeTransaction(() async {
    final event = await getByReference(reference.id);
    if (event == null ||
        event.isCancelled ||
        event.calendarId != reference.calendarId) {
      throw StateError('Event no longer available');
    }
    await _reconcileBusy(
      event.id,
      event,
      targets: targets,
      following: following,
    );
  });

  Future<void> _setSeries(
    String calendar,
    String key,
    DateTime first,
    Set<String> targets,
  ) async {
    final args = [calendar, key, first.millisecondsSinceEpoch];
    await _db.customStatement(
      'DELETE FROM busy_series WHERE calendar_id = ? AND series_id = ? AND from_utc >= ?',
      args,
    );
    await _db.customStatement(
      'DELETE FROM busy_exceptions WHERE calendar_id = ? AND series_id = ? AND start_utc >= ?',
      args,
    );
    await _db.customStatement('INSERT INTO busy_series VALUES (?, ?, ?, ?)', [
      ...args,
      jsonEncode(targets.toList()),
    ]);
  }

  Future<void> _refreshBusy(
    String calendar,
    Set<String> linked,
    Set<String> protected,
  ) async {
    final rules = await _db
        .customSelect(
          'SELECT series_id,from_utc,targets FROM busy_series WHERE calendar_id = ? ORDER BY from_utc DESC',
          variables: [Variable.withString(calendar)],
        )
        .get();
    if (rules.isNotEmpty) {
      final exceptions =
          (await _db
                  .customSelect(
                    'SELECT source_id FROM busy_exceptions WHERE calendar_id = ?',
                    variables: [Variable.withString(calendar)],
                  )
                  .get())
              .map((r) => r.read<String>('source_id'))
              .toSet();
      final keys = rules.map((r) => r.read<String>('series_id')).toSet();
      final rows =
          await (_db.select(_db.events)..where(
                (e) =>
                    e.calendarId.equals(calendar) &
                    e.recurrenceId.isNotNull() &
                    (e.recurrenceId.isIn(keys) | e.providerEventId.isIn(keys)) &
                    e.dirty.equals(false),
              ))
              .get();
      for (final row in rows) {
        if (protected.contains(row.id) || exceptions.contains(row.id)) continue;
        final e = _mapper.toDomain(row);
        final key = seriesKey(e);
        final rule = rules
            .where(
              (r) =>
                  r.read<String>('series_id') == key &&
                  r.read<int>('from_utc') <= e.startUtc.millisecondsSinceEpoch,
            )
            .firstOrNull;
        if (rule == null) continue;
        final wasLinked = linked.remove(e.id);
        final targets = (jsonDecode(rule.read<String>('targets')) as List)
            .cast<String>()
            .toSet();
        if (!wasLinked && targets.isEmpty) continue;
        await _reconcileBusy(e.id, e, targets: targets, fromRule: true);
      }
    }
    for (final id in linked.difference(protected)) {
      await _reconcileBusy(id, await getById(id));
    }
  }

  Future<void> _reconcileBusy(
    String id,
    CalendarEvent? source, {
    Set<String>? targets,
    bool following = false,
    bool fromRule = false,
  }) async {
    final links = await _links(id);
    if (links.isEmpty && targets == null) return;
    final active =
        source != null &&
        !source.isCancelled &&
        source.showAs == ShowAs.busy &&
        source.myResponse != ResponseStatus.declined;
    final desired = active
        ? {...?targets, if (targets == null) ...links.keys}
        : <String>{};
    desired.remove(source?.calendarId);
    if (source != null && !fromRule && targets != null) {
      final key = seriesKey(source);
      if (key != null && following) {
        await _setSeries(source.calendarId, key, source.startUtc, desired);
        await _refreshBusy(
          source.calendarId,
          await _linkedSources(source.calendarId),
          {id},
        );
      } else if (key != null) {
        await _db.customStatement(
          'INSERT OR REPLACE INTO busy_exceptions VALUES (?, ?, ?, ?)',
          [id, source.calendarId, key, source.startUtc.millisecondsSinceEpoch],
        );
      }
    }
    if (desired.isNotEmpty &&
        (await _db
                .customSelect(
                  'SELECT 1 FROM busy_links WHERE block_id = ?',
                  variables: [Variable.withString(id)],
                )
                .get())
            .isNotEmpty) {
      return;
    }
    for (final target in {...links.keys, ...desired}) {
      final cal = await (_db.select(
        _db.calendars,
      )..where((c) => c.id.equals(target))).getSingleOrNull();
      if (cal == null || cal.readOnly) continue;
      final blockId = links[target];
      final old = blockId == null ? null : await getById(blockId);
      // A different client may have converted the placeholder to a real
      // meeting. Do not edit it or notify its participants.
      final safe =
          old != null &&
          !old.isCancelled &&
          old.title == 'Занят' &&
          old.calendarId == target &&
          old.source.accountId == cal.accountId &&
          !old.isRecurring &&
          old.attendees.every((a) => a.isOrganizer) &&
          old.conference == null &&
          (old.description ?? '').trim().isEmpty &&
          (old.location ?? '').trim().isEmpty;
      if (blockId != null && (!desired.contains(target) || !safe)) {
        await _db.customStatement('DELETE FROM busy_links WHERE block_id = ?', [
          blockId,
        ]);
        if (safe) {
          await saveAndEnqueue(old.copyWith(deletedRemotely: true), 'delete', {
            'busyBlock': true,
          });
        }
        continue;
      }
      if (!desired.contains(target) || source == null) continue;
      if (old != null &&
          old.startUtc.isAtSameMomentAs(source.startUtc) &&
          old.endUtc.isAtSameMomentAs(source.endUtc) &&
          old.allDay == source.allDay &&
          old.showAs == ShowAs.busy) {
        continue;
      }
      final block = CalendarEvent(
        id: old?.id ?? '',
        calendarId: target,
        title: 'Занят',
        startUtc: source.startUtc,
        endUtc: source.endUtc,
        allDay: source.allDay,
        timeZoneId: source.timeZoneId,
        visibility: EventVisibility.private,
        source:
            old?.source ??
            EventSource(accountId: cal.accountId, calendarId: target),
      );
      if (old == null) {
        final created = block.withId(const Uuid().v4());
        await _db.customStatement('INSERT INTO busy_links VALUES (?, ?, ?)', [
          id,
          target,
          created.id,
        ]);
        await saveAndEnqueue(created, 'create', {'busyBlock': true});
      } else {
        await saveAndEnqueue(block, 'update', {'busyBlock': true});
      }
    }
  }
}
