import 'package:drift/drift.dart';
import 'package:drift/isolate.dart' show DriftRemoteException;
import 'package:sqlite3/sqlite3.dart' show SqliteException;

import '../../../domain/models/enums.dart';

part 'database.g.dart';

/// Учётные записи (секреты — НЕ здесь, в SecureStore).
@DataClassName('AccountRow')
class Accounts extends Table {
  TextColumn get id => text()();
  IntColumn get provider => intEnum<ProviderType>()();
  TextColumn get displayName => text()();
  TextColumn get email => text()();
  IntColumn get status => intEnum<AccountStatus>()
      .withDefault(const Constant(0))();

  /// Сериализованный AccountConfig (JSON).
  TextColumn get configJson => text().withDefault(const Constant('{}'))();

  /// Политика обновления (JSON).
  TextColumn get refreshJson => text().withDefault(const Constant('{}'))();

  /// Время последнего УСПЕШНОГО синка и текст последней ошибки (для плашки).
  DateTimeColumn get lastSyncUtc => dateTime().nullable()();
  TextColumn get lastError => text().nullable()();

  @override
  Set<Column> get primaryKey => {id};
}

/// Календари внутри учётных записей (FR-A8).
@DataClassName('CalendarRow')
class Calendars extends Table {
  TextColumn get id => text()();
  TextColumn get accountId => text().references(Accounts, #id)();
  TextColumn get name => text()();

  /// Пользовательское имя (переименование). Синк не трогает; null → берём [name].
  TextColumn get nameOverride => text().nullable()();

  /// Цвет из источника (перезаписывается синком).
  IntColumn get color => integer()();

  /// Пользовательский цвет (FR-A9). Синк его не трогает; null → берём [color].
  IntColumn get colorOverride => integer().nullable()();

  /// Дефолтное напоминание календаря (минут до начала; 0 = в момент начала;
  /// null = без напоминания). Пользовательская настройка, синк не трогает (FR-N).
  IntColumn get defaultReminderMinutes => integer().nullable()();

  BoolColumn get visible => boolean().withDefault(const Constant(true))();
  TextColumn get syncState => text().nullable()();
  BoolColumn get isPrimary => boolean().withDefault(const Constant(false))();
  BoolColumn get readOnly => boolean().withDefault(const Constant(false))();

  @override
  Set<Column> get primaryKey => {id};
}

/// Локальный кэш событий (FR-C2). Время — в UTC.
class Events extends Table {
  TextColumn get id => text()();
  TextColumn get calendarId => text().references(Calendars, #id)();
  TextColumn get accountId => text()();

  /// Id события в источнике (для CRUD и как сигнал дедупа — UID).
  TextColumn get providerEventId => text().nullable()();
  TextColumn get etag => text().nullable()();

  TextColumn get title => text()();
  DateTimeColumn get startUtc => dateTime()();
  DateTimeColumn get endUtc => dateTime()();
  TextColumn get timeZoneId => text().withDefault(const Constant('UTC'))();
  BoolColumn get allDay => boolean().withDefault(const Constant(false))();
  TextColumn get location => text().nullable()();
  TextColumn get description => text().nullable()();
  TextColumn get recurrenceRule => text().nullable()();
  TextColumn get recurrenceId => text().nullable()();

  IntColumn get myResponse => intEnum<ResponseStatus>()
      .withDefault(const Constant(4))(); // organizer
  IntColumn get showAs => intEnum<ShowAs>().withDefault(const Constant(0))();
  IntColumn get visibility =>
      intEnum<EventVisibility>().withDefault(const Constant(0))();
  IntColumn get status =>
      intEnum<EventStatus>().withDefault(const Constant(0))(); // confirmed
  BoolColumn get deletedRemotely =>
      boolean().withDefault(const Constant(false))();

  IntColumn get colorOverride => integer().nullable()();
  TextColumn get mergedGroupId => text().nullable()();

  /// Готовая web-ссылка на событие в облаке (для карточки).
  TextColumn get webUrl => text().nullable()();

  /// Видеоконференция (JSON) и участники (JSON) — денормализованно для MVP.
  TextColumn get conferenceJson => text().nullable()();
  TextColumn get attendeesJson => text().nullable()();
  TextColumn get remindersJson => text().nullable()();

  /// Вложения события (ATTACH / attachments) — JSON-список ссылок с подписями.
  TextColumn get attachmentsJson => text().nullable()();

  /// Признак «есть несинхронизированные локальные правки» (для Outbox-логики).
  BoolColumn get dirty => boolean().withDefault(const Constant(false))();

  @override
  Set<Column> get primaryKey => {id};
}

/// Исходящая очередь изменений (Outbox, FR-S6).
class Outbox extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get op => text()(); // create | update | delete | rsvp
  TextColumn get eventId => text()();
  TextColumn get payloadJson => text().withDefault(const Constant('{}'))();
  IntColumn get retryCount => integer().withDefault(const Constant(0))();
  DateTimeColumn get createdAt => dateTime()();
}

/// Справочник контактов (автодополнение участников, FR-K).
@DataClassName('ContactRow')
class Contacts extends Table {
  TextColumn get id => text()();
  TextColumn get displayName => text()();
  TextColumn get email => text()();
  TextColumn get source => text().withDefault(const Constant('manual'))();

  /// Сколько раз контакт добавляли участником — для сортировки подсказок по
  /// частоте (FR-K).
  IntColumn get useCount => integer().withDefault(const Constant(0))();

  @override
  Set<Column> get primaryKey => {id};
}

@DriftDatabase(tables: [Accounts, Calendars, Events, Outbox, Contacts])
class AppDatabase extends _$AppDatabase {
  AppDatabase(super.executor);

  /// Acquire SQLite's writer reservation before taking a read snapshot.
  /// Drift starts deferred transactions: upgrading two concurrent snapshots
  /// to writers can fail immediately even with busy_timeout configured.
  Future<T> writeTransaction<T>(Future<T> Function() action) async {
    final elapsed = Stopwatch()..start();
    var delayMs = 25;
    while (true) {
      var entered = false;
      try {
        return await transaction(() async {
          await customStatement('UPDATE accounts SET id = id WHERE 0');
          entered = true;
          return action();
        });
      } catch (error) {
        // SQLite can report BUSY immediately. Release the failed transaction
        // before waiting, and never replay user code or a failed commit.
        final cause = error is DriftRemoteException ? error.remoteCause : error;
        if (entered || cause is! SqliteException || cause.resultCode != 5 ||
            elapsed.elapsedMilliseconds >= 5000) {
          rethrow;
        }
        await Future<void>.delayed(Duration(milliseconds: delayMs));
        if (delayMs < 200) delayMs *= 2;
      }
    }
  }

  @override
  int get schemaVersion => 9;

  @override
  MigrationStrategy get migration => MigrationStrategy(
        // Личные заметки к встречам: отдельная таблица без кодогенерации и
        // без смены schemaVersion — старые сборки (CLI, десктоп другой
        // версии) открывают ту же базу и не видят повода для миграции.
        beforeOpen: (_) async {
          await customStatement(kEventNotesDdl);
          await customStatement(kMeetingNotesDdl);
          await customStatement('CREATE TABLE IF NOT EXISTS outbox_health ('
              'item_id INTEGER PRIMARY KEY, http_status INTEGER, checked_ms INTEGER NOT NULL)');
          await customStatement('CREATE TRIGGER IF NOT EXISTS clear_outbox_health '
              'AFTER DELETE ON outbox BEGIN DELETE FROM outbox_health WHERE item_id = OLD.id; END');
          await customStatement('CREATE TABLE IF NOT EXISTS sync_health_alert ('
              'id INTEGER PRIMARY KEY, fingerprint TEXT NOT NULL, sent_ms INTEGER NOT NULL)');
          await customStatement('CREATE TABLE IF NOT EXISTS busy_links ('
              'source_id TEXT NOT NULL, target_id TEXT NOT NULL, '
              'block_id TEXT NOT NULL UNIQUE, PRIMARY KEY(source_id, target_id))');
          await customStatement('CREATE TABLE IF NOT EXISTS busy_series ('
              'calendar_id TEXT NOT NULL, series_id TEXT NOT NULL, '
              'from_utc INTEGER NOT NULL, targets TEXT NOT NULL, '
              'PRIMARY KEY(calendar_id, series_id, from_utc))');
          await customStatement('CREATE TABLE IF NOT EXISTS busy_exceptions ('
              'source_id TEXT PRIMARY KEY, calendar_id TEXT NOT NULL, '
              'series_id TEXT NOT NULL, start_utc INTEGER NOT NULL)');
          await customStatement('CREATE TABLE IF NOT EXISTS event_id_aliases ('
              'old_id TEXT PRIMARY KEY, event_id TEXT NOT NULL)');
          await customStatement('CREATE TABLE IF NOT EXISTS sync_openings ('
              'opened INTEGER PRIMARY KEY, week_minute INTEGER NOT NULL, fresh INTEGER NOT NULL)');
          await customStatement('CREATE TABLE IF NOT EXISTS sync_runs ('
              'id INTEGER PRIMARY KEY AUTOINCREMENT, account_id TEXT NOT NULL, '
              'started INTEGER NOT NULL, finished INTEGER NOT NULL, ok INTEGER NOT NULL)');
          await customStatement('CREATE INDEX IF NOT EXISTS sync_runs_finished ON sync_runs(finished)');
          await customStatement('CREATE TABLE IF NOT EXISTS usage_sequence ('
              'id INTEGER PRIMARY KEY AUTOINCREMENT, observed_ms INTEGER NOT NULL, '
              'week_minute INTEGER NOT NULL, kind TEXT NOT NULL, origin TEXT NOT NULL, '
              'calendar_id TEXT, event_id TEXT, start_ms INTEGER, previous_start_ms INTEGER, '
              'start_week_minute INTEGER, lead_minutes INTEGER, all_day INTEGER, '
              'recurring INTEGER, fresh INTEGER)');
          await customStatement('CREATE INDEX IF NOT EXISTS usage_sequence_time ON usage_sequence(observed_ms)');
          await customStatement('CREATE TABLE IF NOT EXISTS usage_sequence_calendars ('
              'calendar_id TEXT PRIMARY KEY, last_observed_ms INTEGER NOT NULL)');
          await customStatement('CREATE TABLE IF NOT EXISTS late_reminder_receipts ('
              'event_id TEXT NOT NULL, start_ms INTEGER NOT NULL, claimed_ms INTEGER NOT NULL, '
              'PRIMARY KEY(event_id, start_ms))');
          await customStatement('CREATE TABLE IF NOT EXISTS usage_sequence_source_times ('
              'sequence_id INTEGER PRIMARY KEY, created_ms INTEGER, modified_ms INTEGER)');
        },
        onUpgrade: (m, from, to) async {
          if (from < 2) {
            await m.addColumn(accounts, accounts.lastSyncUtc);
            await m.addColumn(accounts, accounts.lastError);
          }
          if (from < 3) {
            await m.addColumn(calendars, calendars.colorOverride);
          }
          if (from < 4) {
            await m.addColumn(calendars, calendars.defaultReminderMinutes);
          }
          if (from < 5) {
            await m.createTable(contacts);
          }
          if (from < 6) {
            await m.addColumn(events, events.webUrl);
          }
          if (from < 7) {
            await m.addColumn(calendars, calendars.nameOverride);
          }
          if (from < 8) {
            await m.addColumn(contacts, contacts.useCount);
          }
          if (from < 9) {
            await m.addColumn(events, events.attachmentsJson);
          }
        },
      );

  /// Реактивный поток событий в диапазоне для видимых календарей (FR-V4).
  ///
  /// Maybe остаётся видимым; отменённые, удалённые и отклонённые — опционально.
  Stream<List<Event>> watchEventsInRange(
    DateTime startUtc,
    DateTime endUtc, {
    bool includeCancelled = false,
  }) {
    final query = select(events).join([
      innerJoin(calendars, calendars.id.equalsExp(events.calendarId)),
    ])
      ..where(calendars.visible.equals(true))
      ..where(events.startUtc.isSmallerThanValue(endUtc))
      ..where(events.endUtc.isBiggerThanValue(startUtc));

    if (!includeCancelled) {
      query
        ..where(events.deletedRemotely.equals(false))
        ..where(events.status.isNotIn([EventStatus.cancelled.index]))
        ..where(events.myResponse.isNotIn([
          ResponseStatus.declined.index,
        ]));
    }

    return query.watch().map(
          (rows) => rows.map((r) => r.readTable(events)).toList(),
        );
  }

  /// То же, что [watchEventsInRange], но вместе с календарём и учётной
  /// записью каждого события: склейке нужно знать, чья копия «моя».
  Stream<List<EventWithOwner>> watchEventsWithOwnersInRange(
    DateTime startUtc,
    DateTime endUtc, {
    bool includeCancelled = false,
  }) {
    final query = select(events).join([
      innerJoin(calendars, calendars.id.equalsExp(events.calendarId)),
      leftOuterJoin(accounts, accounts.id.equalsExp(calendars.accountId)),
    ])
      ..where(calendars.visible.equals(true))
      ..where(events.startUtc.isSmallerThanValue(endUtc))
      ..where(events.endUtc.isBiggerThanValue(startUtc));

    if (!includeCancelled) {
      query
        ..where(events.deletedRemotely.equals(false))
        ..where(events.status.isNotIn([EventStatus.cancelled.index]))
        ..where(events.myResponse.isNotIn([
          ResponseStatus.declined.index,
        ]));
    }

    return query.watch().map(
          (rows) => [
            for (final r in rows)
              EventWithOwner(
                r.readTable(events),
                r.readTable(calendars),
                r.readTableOrNull(accounts),
              ),
          ],
        );
  }
}

/// Таблица личных заметок к встречам (см. `NotesRepository`).
const kEventNotesDdl = '''
CREATE TABLE IF NOT EXISTS event_notes (
  note_key TEXT NOT NULL PRIMARY KEY,
  body TEXT NOT NULL,
  updated_utc INTEGER NOT NULL
)''';

/// Заметки к встречам с данными синхронизации через Google Tasks (с 0.3.19).
/// `event_notes` остаётся только как источник однократного переноса заметок
/// версии 0.3.18.
const kMeetingNotesDdl = '''
CREATE TABLE IF NOT EXISTS meeting_notes (
  id TEXT NOT NULL PRIMARY KEY,
  note_keys TEXT NOT NULL,
  title TEXT NOT NULL DEFAULT '',
  start_utc INTEGER NOT NULL DEFAULT 0,
  body TEXT NOT NULL,
  updated_utc INTEGER NOT NULL,
  task_id TEXT,
  task_updated TEXT,
  dirty INTEGER NOT NULL DEFAULT 1,
  deleted INTEGER NOT NULL DEFAULT 0
)''';

/// Строка события вместе с её календарём и учётной записью.
class EventWithOwner {
  const EventWithOwner(this.event, this.calendar, this.account);
  final Event event;
  final CalendarRow calendar;
  final AccountRow? account;
}
