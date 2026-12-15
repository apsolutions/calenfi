import 'dart:convert';
import 'dart:isolate';

import 'package:collection/collection.dart';
import 'package:dio/dio.dart';
import 'package:meta/meta.dart';
import 'package:rrule/rrule.dart';
import 'package:timezone/timezone.dart' as tz;
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:xml/xml.dart';

import '../../../../domain/models/account.dart';
import '../../../../domain/models/attachment.dart';
import '../../../../domain/models/attendee.dart';
import '../../../../domain/models/calendar.dart';
import '../../../../domain/models/calendar_event.dart';
import '../../../../domain/models/conference.dart';
import '../../../../domain/models/enums.dart';
import '../../../../domain/providers/calendar_provider.dart';
import '../../../../domain/providers/provider_capabilities.dart';
import '../../../../domain/providers/yandex_caldav.dart';
import '../../../../services/conference_parser.dart';
import '../../../../services/diag_log.dart';
import 'ics.dart';

/// Один удалённый .ics-ресурс. Legacy-версии Calenfi могли
/// создать несколько ресурсов с UID, отличающимися только
/// повторённым `account:calendar:`-префиксом.
class _CalDavResource {
  const _CalDavResource({
    required this.href,
    required this.etag,
    required this.events,
    required this.legacyDepth,
  });

  final String href;
  final String? etag;
  final List<VEvent> events;
  final int legacyDepth;

  int get _sequence =>
      events.map((e) => e.sequence ?? -1).fold(-1, (a, b) => a > b ? a : b);

  int get _revisionMicros => events
      .map((e) => e.lastModifiedUtc ?? e.dtStampUtc)
      .whereType<DateTime>()
      .map((e) => e.microsecondsSinceEpoch)
      .fold(-1, (a, b) => a > b ? a : b);

  String get _uidFingerprint {
    final uids = events.map((e) => e.uid.trim()).toSet().toList()..sort();
    return uids.join('\u0000');
  }

  /// LAST-MODIFIED/DTSTAMP — главный межресурсный сигнал. SEQUENCE не
  /// сравним между разными producer/UID lineage (старый Calenfi писал
  /// epoch seconds, а Windows — малые инкременты). Поэтому SEQUENCE можно
  /// сравнивать только между ресурсами с тем же точным UID fingerprint.
  /// При равном времени между разными lineage предпочитаем raw UID, затем
  /// наименьшую глубину legacy-префикса. href даёт полную детерминированность.
  bool isNewerThan(_CalDavResource other) {
    if (_revisionMicros != other._revisionMicros) {
      return _revisionMicros > other._revisionMicros;
    }
    if (_uidFingerprint == other._uidFingerprint &&
        _sequence != other._sequence) {
      return _sequence > other._sequence;
    }
    if (legacyDepth != other.legacyDepth) {
      return legacyDepth < other.legacyDepth;
    }
    return href.compareTo(other.href) > 0;
  }
}

class _CompleteCalendarResponse {
  const _CompleteCalendarResponse({
    required this.href,
    required this.etag,
    required this.ics,
  });

  final String href;
  final String? etag;
  final String ics;
}

class _CalDavDeleteTarget {
  const _CalDavDeleteTarget({
    required this.href,
    required this.etag,
    required this.legacyDepth,
  });

  final String href;
  final String? etag;
  final int legacyDepth;
}

class _RawVEvent {
  const _RawVEvent({required this.match, required this.event});

  final RegExpMatch match;
  final VEvent event;
}

/// Реальный адаптер CalDAV (Yandex и совместимые). App-password + Basic auth.
/// Параметры host/port/principal — из [Account.config] (FR-A3).
class CalDavProvider
    implements
        DraftCalendarProvider,
        GuestInvitationWriter,
        InvitationResponseValidator,
        InviteResponseVerifier {
  CalDavProvider({required this.account, required this.password, Dio? dio})
    : _dio = dio ?? Dio() {
    _dio.options
      ..validateStatus = ((s) => s != null && s < 500)
      ..connectTimeout = const Duration(seconds: 20)
      ..sendTimeout = const Duration(seconds: 30)
      ..receiveTimeout = const Duration(seconds: 30)
      ..headers['Authorization'] = _basic
      ..headers['Content-Type'] = 'application/xml; charset=utf-8';
  }

  final Account account;
  final String password;
  final Dio _dio;

  String get _basic =>
      'Basic ${base64.encode(utf8.encode('${account.email}:$password'))}';

  String get _base {
    final host = account.config.caldavHost ?? 'caldav.yandex.ru';
    final port = account.config.caldavPort ?? 443;
    return 'https://$host:$port';
  }

  String _url(String href) {
    final uri = Uri.tryParse(href);
    if (uri != null && (uri.scheme == 'http' || uri.scheme == 'https')) {
      return uri.toString();
    }
    return '$_base${href.startsWith('/') ? href : '/$href'}';
  }

  @override
  ProviderType get type => ProviderType.caldav;

  @override
  ProviderCapabilities get caps => ProviderCapabilities.caldav;

  @override
  Future<AuthResult> authenticate(AccountConfig cfg) async {
    try {
      await _propfind(
        '/',
        0,
        '<d:propfind xmlns:d="DAV:"><d:prop><d:current-user-principal/></d:prop></d:propfind>',
      );
      return AuthResult(success: true);
    } catch (e) {
      return AuthResult(success: false, error: '$e');
    }
  }

  @override
  Future<void> refreshAuth(Account acc) async {}

  // ───────── структура ─────────

  Future<String> _calendarHome() async {
    final principal =
        account.config.caldavPrincipalPath ??
        '/principals/users/${Uri.encodeComponent(account.email)}/';
    final doc = await _propfind(
      principal,
      0,
      '<d:propfind xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav"><d:prop><c:calendar-home-set/></d:prop></d:propfind>',
    );
    final href = doc
        .findAllElements(
          'calendar-home-set',
          namespace: 'urn:ietf:params:xml:ns:caldav',
        )
        .expand((e) => e.findElements('href', namespace: 'DAV:'))
        .map((e) => e.innerText.trim())
        .firstOrNull;
    return href ?? '/calendars/${Uri.encodeComponent(account.email)}/';
  }

  @override
  Future<List<Calendar>> listCalendars(Account acc) async {
    final home = await _calendarHome();
    final doc = await _propfind(
      home,
      1,
      '<d:propfind xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav" xmlns:cs="http://calendarserver.org/ns/" xmlns:ic="http://apple.com/ns/ical/"><d:prop><d:displayname/><d:resourcetype/><cs:getctag/><ic:calendar-color/></d:prop></d:propfind>',
    );

    final calendars = <Calendar>[];
    for (final resp in doc.findAllElements('response', namespace: 'DAV:')) {
      final href = resp
          .findElements('href', namespace: 'DAV:')
          .firstOrNull
          ?.innerText
          .trim();
      if (href == null) continue;
      final isCalendar = resp
          .findAllElements(
            'calendar',
            namespace: 'urn:ietf:params:xml:ns:caldav',
          )
          .isNotEmpty;
      if (!isCalendar) continue;
      if (href.endsWith('/inbox/') || href.endsWith('/outbox/')) continue;
      if (href.contains('/todos-')) continue; // списки задач — пропускаем

      final name = resp
          .findAllElements('displayname', namespace: 'DAV:')
          .firstOrNull
          ?.innerText
          .trim();
      final colorHex = resp
          .findAllElements(
            'calendar-color',
            namespace: 'http://apple.com/ns/ical/',
          )
          .firstOrNull
          ?.innerText
          .trim();

      calendars.add(
        Calendar(
          id: '${acc.id}|$href',
          accountId: acc.id,
          name: (name == null || name.isEmpty) ? href : name,
          color: _parseColor(colorHex),
          // syncState НЕ ставим здесь — иначе incrementalSync решит, что менять
          // нечего, и не подтянет события на первом синке. Его выставит синк.
        ),
      );
    }
    return calendars;
  }

  // ───────── чтение ─────────

  String _calHref(Calendar cal) => cal.id.split('|').last;

  @override
  Future<List<CalendarEvent>> fetchEvents(
    Account acc,
    Calendar cal,
    DateRange range,
  ) async {
    final body =
        '<c:calendar-query xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">'
        '<d:prop><d:getetag/><c:calendar-data/></d:prop>'
        '<c:filter><c:comp-filter name="VCALENDAR"><c:comp-filter name="VEVENT">'
        '<c:time-range start="${_z(range.startUtc)}" end="${_z(range.endUtc)}"/>'
        '</c:comp-filter></c:comp-filter></c:filter></c:calendar-query>';

    final resp = await _dio.requestUri(
      Uri.parse(_url(_calHref(cal))),
      data: body,
      options: _requestOptions('REPORT', headers: {'Depth': '1'}),
    );
    return decodeReportInBackground(resp.data.toString(), acc, cal, range);
  }

  /// Only immutable input data crosses the isolate boundary, never Dio,
  /// database connections or the provider (which holds credentials).
  @visibleForTesting
  static Future<List<CalendarEvent>> decodeReportInBackground(
    String xml, Account acc, Calendar cal, DateRange range,
  ) => Isolate.run(() {
    tzdata.initializeTimeZones();
    return _decodeReport(xml, acc, cal, range);
  });

  static List<CalendarEvent> _decodeReport(
    String xml, Account acc, Calendar cal, DateRange range,
  ) {
    final doc = XmlDocument.parse(xml);
    final resourcesByUid = <String, List<_CalDavResource>>{};
    for (final r in doc.findAllElements('response', namespace: 'DAV:')) {
      final parsed = _completeCalendarResponse(r);
      final href = parsed.href;
      final etag = parsed.etag;
      final ics = parsed.ics;

      // Один CalDAV-ресурс обычно содержит VEVENT-ы одного UID
      // (мастер + exceptions), но группируем явно, чтобы не полагаться
      // на это правило в кривом ответе сервера.
      final parsedEvents = parseIcs(ics);
      if (parsedEvents.isEmpty) {
        throw FormatException(
          'CalDAV REPORT: calendar-data без валидного VEVENT ($href)',
        );
      }
      if (parsedEvents.any((v) => v.uid.trim().isEmpty)) {
        throw FormatException('CalDAV REPORT: VEVENT без UID ($href)');
      }
      final byUid = parsedEvents.groupListsBy(
        (v) => _canonicalUid(acc, cal, v.uid),
      );
      for (final entry in byUid.entries) {
        final candidate = _CalDavResource(
          href: href,
          etag: etag,
          events: entry.value,
          legacyDepth: entry.value
              .map((v) => _legacyPrefixDepth(acc, cal, v.uid))
              .fold(0, (a, b) => a > b ? a : b),
        );
        resourcesByUid.putIfAbsent(entry.key, () => []).add(candidate);
      }
    }

    final out = <CalendarEvent>[];
    for (final entry in resourcesByUid.entries) {
      final resource = _newestResource(entry.value);
      out.addAll(_expandResource(acc, cal, resource, range));
    }
    return out;
  }

  static _CalDavResource _newestResource(List<_CalDavResource> resources) {
    var newest = resources.first;
    for (final resource in resources.skip(1)) {
      if (resource.isNewerThan(newest)) newest = resource;
    }
    return newest;
  }

  /// HTTP 207 означает лишь успех Multistatus целиком. Каждый
  /// response/propstat может быть 4xx/5xx. Неполный REPORT нельзя
  /// возвращать как fullWindow: reconcile принял бы недостающие
  /// ресурсы за remote delete и удалил бы их из кэша.
  static _CompleteCalendarResponse _completeCalendarResponse(XmlElement r) {
    final href = r
        .findElements('href', namespace: 'DAV:')
        .firstOrNull
        ?.innerText
        .trim();
    if (href == null || href.isEmpty) {
      throw const FormatException('CalDAV REPORT: response без href');
    }

    var hasStatus = false;
    final directStatuses = r.findElements('status', namespace: 'DAV:').toList();
    for (final status in directStatuses) {
      hasStatus = true;
      _requireSuccessfulDavStatus(status.innerText, href);
    }

    String? ics;
    String? etag;
    final propstats = r.findElements('propstat', namespace: 'DAV:').toList();
    for (final propstat in propstats) {
      final status = propstat
          .findElements('status', namespace: 'DAV:')
          .firstOrNull
          ?.innerText;
      if (status == null) {
        throw FormatException('CalDAV REPORT: propstat без status ($href)');
      }
      hasStatus = true;
      final code = _davStatusCode(status, href);
      final successful = code >= 200 && code < 300;
      final calendarData = propstat
          .findAllElements(
            'calendar-data',
            namespace: 'urn:ietf:params:xml:ns:caldav',
          )
          .toList();
      if (calendarData.isNotEmpty) {
        if (!successful) {
          throw FormatException(
            'CalDAV REPORT: calendar-data status $code ($href)',
          );
        }
        final value = calendarData.first.innerText;
        if (value.trim().isEmpty) {
          throw FormatException('CalDAV REPORT: пустой calendar-data ($href)');
        }
        ics ??= value;
      }
      if (successful) {
        etag ??= propstat
            .findAllElements('getetag', namespace: 'DAV:')
            .firstOrNull
            ?.innerText
            .trim();
      }
    }
    if (!hasStatus) {
      throw FormatException('CalDAV REPORT: response без status ($href)');
    }

    // Некоторые совместимые серверы кладут properties прямо в response.
    // Принимаем это только вместе с успешным direct status.
    if (ics == null && directStatuses.isNotEmpty) {
      final directCalendarData = r
          .findElements(
            'calendar-data',
            namespace: 'urn:ietf:params:xml:ns:caldav',
          )
          .firstOrNull
          ?.innerText;
      if (directCalendarData != null && directCalendarData.trim().isNotEmpty) {
        ics = directCalendarData;
      }
      etag ??= r
          .findElements('getetag', namespace: 'DAV:')
          .firstOrNull
          ?.innerText
          .trim();
    }
    if (ics == null || ics.trim().isEmpty) {
      throw FormatException(
        'CalDAV REPORT: successful response без calendar-data ($href)',
      );
    }
    return _CompleteCalendarResponse(href: href, etag: etag, ics: ics);
  }

  static int _davStatusCode(String value, String href) {
    final code = int.tryParse(
      RegExp(r'(?:^|\s)(\d{3})(?:\s|$)').firstMatch(value)?.group(1) ?? '',
    );
    if (code == null) {
      throw FormatException('CalDAV REPORT: invalid status $value ($href)');
    }
    return code;
  }

  static void _requireSuccessfulDavStatus(String value, String href) {
    final code = _davStatusCode(value, href);
    if (code < 200 || code >= 300) {
      throw FormatException('CalDAV REPORT: status $code ($href)');
    }
  }

  @override
  Future<SyncResult> incrementalSync(
    Account acc,
    Calendar cal,
    String? syncState,
  ) async {
    // CTag сохраняем для диагностики, но НЕ используем как
    // основание пропустить REPORT. Yandex может вернуть старое значение
    // после DELETE (фактически это max modified, а не надёжная версия
    // коллекции). Без полного окна SyncEngine не сможет удалить
    // локальный ресурс, исчезнувший в Windows/Yandex.
    final doc = await _propfind(
      _calHref(cal),
      0,
      '<d:propfind xmlns:d="DAV:" xmlns:cs="http://calendarserver.org/ns/"><d:prop><cs:getctag/></d:prop></d:propfind>',
    );
    final ctag = doc
        .findAllElements('getctag', namespace: 'http://calendarserver.org/ns/')
        .firstOrNull
        ?.innerText
        .trim();
    final now = DateTime.now().toUtc();
    final range = DateRange(
      now.subtract(const Duration(days: 90)),
      now.add(const Duration(days: 365)),
    );
    final events = await fetchEvents(acc, cal, range);
    return SyncResult(
      upserts: events,
      deletedIds: const [],
      newSyncState: ctag,
      fullWindow: range,
    );
  }

  // ───────── запись (CRUD) ─────────

  /// Путь ресурса .ics для события. Пришедший из REPORT href всегда
  /// имеет приоритет: имя CalDAV-ресурса не обязано совпадать с UID.
  /// Для нового/старого события без href строим best-effort путь из
  /// канонического UID, а не из локального `account:calendar:UID`.
  String _resourceHref(Calendar cal, CalendarEvent e, String uid) {
    final pid = e.source.providerEventId?.trim();
    if (pid != null && pid.isNotEmpty) {
      final uri = Uri.tryParse(pid);
      final absoluteHttp =
          uri != null && (uri.scheme == 'http' || uri.scheme == 'https');
      if (pid.startsWith('/') || absoluteHttp) return pid;

      // Некоторые DAV-серверы возвращают только имя ресурса.
      if (!pid.contains('/') && pid.toLowerCase().endsWith('.ics')) {
        return '${_calendarDir(cal)}$pid';
      }
    }
    return '${_calendarDir(cal)}${Uri.encodeComponent(uid)}.ics';
  }

  String _calendarDir(Calendar cal) {
    final href = _calHref(cal);
    return href.endsWith('/') ? href : '$href/';
  }

  static bool _successfulStatus(int? status) =>
      status != null && status >= 200 && status < 300;

  static Options _requestOptions(
    String method, {
    Map<String, dynamic>? headers,
  }) => Options(
    method: method,
    headers: headers,
    validateStatus: _successfulStatus,
  );

  @override
  Future<CalendarEvent> createEvent(
    Account acc,
    Calendar cal,
    CalendarEvent e, {
    DraftCallback? onDraft,
  }) async {
    final uid = _uidOf(acc, cal, e);
    final href = _resourceHref(cal, e, uid);
    final verify = _needsLink(e);
    final draft = verify ? e.copyWith(attendees: const []) : e;
    late Response<dynamic> response;
    try {
      response = await _dio.requestUri(
        Uri.parse(_url(href)),
        data: _toIcs(draft, uid),
        options: _requestOptions(
          'PUT',
          headers: {
            'Content-Type': 'text/calendar; charset=utf-8',
            'If-None-Match': '*',
          },
        ),
      );
    } on DioException catch (error) {
      if (error.response?.statusCode != 412) rethrow;

      // PUT create идемпотентен по детерминированному href. Сервер мог успеть
      // сохранить ресурс, а клиент — потерять успешный ответ; тогда retry с
      // If-None-Match:* закономерно получает 412. Подтверждаем именно этот
      // ресурс и именно наш UID, прежде чем считать повтор успешным. Чужой
      // ресурс на том же href остаётся настоящим конфликтом.
      final existing = await _dio.requestUri(
        Uri.parse(_url(href)),
        options: _requestOptions('GET'),
      );
      final existingEvents = parseIcs(existing.data.toString());
      final ownsResource =
          existingEvents.isNotEmpty &&
          existingEvents.every((event) => event.uid.trim() == uid);
      if (!ownsResource) rethrow;
      response = existing;
    }
    // запоминаем href ресурса, чтобы update/delete били точно в него
    final created = e
        .withLocalId(_eventId(acc, cal, uid, e.recurrenceId))
        .copyWith(
          source: EventSource(
            accountId: acc.id,
            calendarId: cal.id,
            providerEventId: href,
            etag: response.headers.value('etag')?.trim() ?? e.source.etag,
          ),
        );
    if (!verify) return created;
    await onDraft?.call(created);
    return _confirmCreated(acc, created, uid, href);
  }

  bool _needsLink(CalendarEvent event) =>
      event.conference is ProvisionedConference ||
      (event.conference?.type == ConferenceType.telemost &&
          event.conference?.accountId == account.id &&
          !event.conference!.isReady && isYandexCalDavAccount(account));

  Conference _verifiedLink(Conference room, VEvent actual) {
    if (room is ProvisionedConference) {
      room.verifyBody(actual.description);
      return room;
    }
    final url = confirmedJoinUrl(ConferenceType.telemost, actual.telemostConferenceUrl);
    if (url == null || actual.status == 'CANCELLED') {
      throw StateError('Телемост: Яндекс не подтвердил ссылку на встречу');
    }
    return Conference(type: ConferenceType.telemost, joinUrl: url,
        meetingId: Uri.parse(url).pathSegments.where((p) => p.isNotEmpty).last,
        accountId: account.id);
  }

  Future<CalendarEvent> _confirmCreated(
      Account acc, CalendarEvent draft, String uid, String href) async {
    final stored = await _dio.requestUri(Uri.parse(_url(href)),
        options: _requestOptions('GET', headers: {'Cache-Control': 'no-cache'}));
    final saved = parseIcs(stored.data.toString()).singleWhere(
        (v) => v.uid.trim() == uid && v.recurrenceIdUtc == null);
    if (saved.status == 'CANCELLED' || saved.summary != draft.title ||
        saved.startUtc != draft.startUtc || saved.endUtc != draft.endUtc) {
      throw StateError('CalDAV: сохранено другое событие');
    }
    final room = _verifiedLink(draft.conference!, saved);
    final etag = stored.headers.value('etag')?.trim() ?? draft.source.etag;
    final confirmed = draft.copyWith(conference: room,
        source: draft.source.copyWith(etag: etag));
    final organizer = (saved.organizerEmail ?? acc.email).trim().toLowerCase();
    final guests = {for (final a in saved.attendees) a.email.trim().toLowerCase()}
        ..remove(organizer);
    final wanted = {for (final a in draft.attendees)
        if (!a.isOrganizer) a.email.trim().toLowerCase()}..remove(organizer);
    if (const SetEquality<String>().equals(guests, wanted)) return confirmed;
    if (guests.isNotEmpty || etag == null || etag.isEmpty) {
      throw StateError('CalDAV: нельзя безопасно добавить участников');
    }
    return updateEvent(acc, confirmed);
  }

  @override
  Future<CalendarEvent> updateEvent(
    Account acc,
    CalendarEvent e, {
    RecurrenceScope scope = RecurrenceScope.thisOnly,
    DateTime? originalStartUtc,
  }) async {
    final cal = _calOf(e);
    final uid = _uidOf(acc, cal, e);
    final href = _resourceHref(cal, e, uid);
    if (_needsLink(e) && !e.conference!.isReady &&
        e.attendees.any((a) => !a.isOrganizer)) {
      e = await _prepareTelemost(acc, cal, e, href, uid, scope);
    }
    var body = _toIcs(e, uid);
    var etag = e.source.etag?.trim();

    // CalDAV хранит мастер и все RECURRENCE-ID exceptions в одном .ics.
    // Однокомпонентный PUT уничтожил бы RRULE/остальные исключения. Поэтому
    // повторяющееся событие сначала читаем целиком и заменяем ровно его
    // мастер либо один exception. Свежий GET ETag одновременно закрывает
    // гонку с изменением серии другим клиентом.
    if (e.isRecurring) {
      final existing = await _dio.requestUri(
        Uri.parse(_url(href)),
        options: _requestOptions('GET'),
      );
      body = _mergeRecurringUpdate(
        acc,
        cal,
        existing.data.toString(),
        e,
        uid,
        scope: scope,
        originalStartUtc: originalStartUtc,
      );
      etag = existing.headers.value('etag')?.trim() ?? etag;
    }

    final response = await _dio.requestUri(
      Uri.parse(_url(href)),
      data: body,
      options: _requestOptions(
        'PUT',
        headers: {
          'Content-Type': 'text/calendar; charset=utf-8',
          if (etag != null && etag.isNotEmpty) 'If-Match': etag,
        },
      ),
    );
    // A successful PUT only acknowledges the request. Scheduling servers may
    // retain the organizer's original time for an attendee's attempted move.
    // Do not clear the durable outbox until a fresh read confirms the edit.
    final stored = await _dio.requestUri(
      Uri.parse(_url(href)),
      options: _requestOptions('GET', headers: {'Cache-Control': 'no-cache'}),
    );
    final actual = parseIcs(stored.data.toString());
    final room = e.conference;
    final occurrence = scope == RecurrenceScope.thisOnly
        ? int.tryParse(e.recurrenceId ?? '') : null;
    Conference? verified;
    for (final wanted in parseIcs(body)) {
      final saved = actual
          .where(
            (candidate) =>
                _canonicalUid(acc, cal, candidate.uid) ==
                    _canonicalUid(acc, cal, wanted.uid) &&
                candidate.recurrenceIdUtc == wanted.recurrenceIdUtc,
          )
          .firstOrNull;
      if (saved == null ||
          saved.startUtc != wanted.startUtc ||
          saved.endUtc != wanted.endUtc ||
          saved.transparent != wanted.transparent ||
          saved.allDay != wanted.allDay ||
          saved.summary != wanted.summary ||
          saved.rrule != wanted.rrule) {
        throw StateError(
          'Сервер календаря не подтвердил изменение: сохранённая встреча '
          'отличается от отправленной. Правка остаётся в очереди. '
          'У приглашённого участника могут быть ограничены права.',
        );
      }
      if (room != null && _canonicalUid(acc, cal, saved.uid) == uid &&
          saved.recurrenceIdUtc?.millisecondsSinceEpoch == occurrence) {
        if (_needsLink(e)) {
          verified = _verifiedLink(room, saved);
        } else if (room.type == ConferenceType.telemost &&
                   room.accountId == acc.id && room.isReady) {
          if (saved.telemostConferenceUrl != null) {
            verified = _verifiedLink(room, saved);
          } else {
            ProvisionedConference(room).verifyBody(saved.description);
          }
        }
      }
      if (isYandexCalDavAccount(acc) || _needsLink(e)) {
        // Yandex may list the organizer separately or as an ATTENDEE as
        // well. Ignore that representation, ordering and RSVP changes.
        Set<String> guests(VEvent event) => {
          for (final a in event.attendees)
            if (a.email.trim().toLowerCase() !=
                wanted.organizerEmail?.trim().toLowerCase())
              a.email.trim().toLowerCase(),
        };
        if (!const SetEquality<String>().equals(guests(saved), guests(wanted))) {
          throw StateError(
            'Яндекс не подтвердил состав участников. Проверьте встречу в календаре.',
          );
        }
      }
    }
    if (_needsLink(e) && verified == null) {
      throw StateError('CalDAV: видеовстреча не подтверждена');
    }
    return e
        .withLocalId(_eventId(acc, cal, uid, e.recurrenceId))
        .copyWith(
          conference: verified,
          source: EventSource(
            accountId: e.source.accountId,
            calendarId: e.calendarId,
            providerEventId: href,
            etag:
                stored.headers.value('etag')?.trim() ??
                response.headers.value('etag')?.trim() ??
                e.source.etag,
          ),
        );
  }

  /// On edits, request the room on the existing resource before exposing
  /// any new guests. Preserve its attendees, times and recurrence exceptions.
  Future<CalendarEvent> _prepareTelemost(Account acc, Calendar cal, CalendarEvent e,
      String href, String uid, RecurrenceScope scope) async {
    final path = Uri.parse(_url(href));
    final occurrence = scope == RecurrenceScope.thisOnly
        ? int.tryParse(e.recurrenceId ?? '') : null;
    for (var pass = 0; pass <= 1; pass++) {
      final response = await _dio.requestUri(path,
          options: _requestOptions('GET',headers: {'Cache-Control':'no-cache'}));
      final etag = response.headers.value('etag')?.trim();
      final raw = response.data.toString();
      final target = _rawVEvents(raw).where((v) =>
          _canonicalUid(acc,cal,v.event.uid) == uid &&
          v.event.recurrenceIdUtc?.millisecondsSinceEpoch == occurrence).firstOrNull;
      if (target == null || etag == null || etag.isEmpty ||
          target.event.status == 'CANCELLED') {
        throw StateError('Телемост: не удалось подтвердить исходное событие');
      }
      if (pass == 1 || target.event.telemostConferenceUrl != null) {
        final room = _verifiedLink(e.conference!,target.event);
        return e.copyWith(source:e.source.copyWith(etag:etag),conference:room);
      }
      if (e.source.etag != null && e.source.etag != etag) {
        throw StateError('Телемост: событие изменено другим клиентом');
      }
      final text = target.match.group(0)!;
      final eol = text.contains('\r\n') ? '\r\n' : '\n';
      final lines = _logicalPropertyBlocks(text,eol)
        ..removeWhere((line) => _propertyName(line) == 'X-TELEMOST-REQUIRED')
        ..insert(1,'X-TELEMOST-REQUIRED:TRUE');
      await _dio.requestUri(path,
          data:raw.replaceRange(target.match.start,target.match.end,lines.join(eol)),
          options:_requestOptions('PUT',headers:{
            'Content-Type':'text/calendar; charset=utf-8','If-Match':etag,
          }));
    }
    throw StateError('Телемост: ссылка не подтверждена');
  }

  String _mergeRecurringUpdate(
    Account acc,
    Calendar cal,
    String ics,
    CalendarEvent updated,
    String canonicalUid, {
    RecurrenceScope scope = RecurrenceScope.thisOnly,
    DateTime? originalStartUtc,
  }) {
    final components = _rawVEvents(ics);
    final family = components
        .where(
          (component) =>
              _canonicalUid(acc, cal, component.event.uid) == canonicalUid,
        )
        .toList();
    if (family.isEmpty) {
      throw FormatException(
        'CalDAV update: ресурс не содержит UID $canonicalUid',
      );
    }

    // Правка «на всю серию»: адресуем мастер и сдвигаем его DTSTART на ту же
    // дельту, что получило вхождение. RRULE берём из правки, если пользователь
    // сменил периодичность, иначе из мастера: _mergeVEventFields перезаписывает
    // это свойство, и без подстановки правило серии потерялось бы.
    if (scope != RecurrenceScope.thisOnly && updated.recurrenceId != null) {
      final master = family.firstWhereOrNull(
        (component) =>
            component.event.recurrenceIdUtc == null &&
            component.event.rrule != null,
      );
      if (master == null) {
        throw const FormatException(
          'CalDAV update: мастер повторяющейся серии не найден',
        );
      }
      final millis = int.tryParse(updated.recurrenceId!);
      final origStart =
          originalStartUtc?.toUtc() ??
          (millis == null
              ? null
              : DateTime.fromMillisecondsSinceEpoch(millis, isUtc: true));
      final shift = origStart == null
          ? Duration.zero
          : updated.startUtc.toUtc().difference(origStart);
      final masterStart = master.event.startUtc.add(shift);
      final seriesUpdate = updated.asSeriesMaster(
        startUtc: masterStart,
        endUtc: masterStart.add(updated.endUtc.difference(updated.startUtc)),
        recurrenceRule: updated.recurrenceRule ?? master.event.rrule,
      );
      final replacement = _mergeVEventFields(
        master.match.group(0)!,
        seriesUpdate,
        master.event.uid,
      );
      return ics.replaceRange(
        master.match.start,
        master.match.end,
        replacement,
      );
    }

    _RawVEvent? target;
    if (updated.recurrenceId == null) {
      target = family.firstWhereOrNull(
        (component) =>
            component.event.recurrenceIdUtc == null &&
            component.event.rrule != null,
      );
      if (target == null) {
        throw const FormatException(
          'CalDAV update: мастер повторяющейся серии не найден',
        );
      }
    } else {
      final recurrenceMillis = int.tryParse(updated.recurrenceId!);
      if (recurrenceMillis == null) {
        throw UnsupportedError(
          'CalDAV update: неизвестный RECURRENCE-ID ${updated.recurrenceId}',
        );
      }
      target = family.firstWhereOrNull(
        (component) =>
            component.event.recurrenceIdUtc?.millisecondsSinceEpoch ==
            recurrenceMillis,
      );

      // Первое редактирование экземпляра создаёт новый exception рядом с
      // мастером. Повторное — заменяет exception с тем же RECURRENCE-ID.
      if (target == null) {
        final master = family.firstWhereOrNull(
          (component) =>
              component.event.recurrenceIdUtc == null &&
              component.event.rrule != null,
        );
        if (master == null) {
          throw const FormatException(
            'CalDAV update: серия для нового exception не найдена',
          );
        }
        return _insertVEvent(ics, _toVEvent(updated, master.event.uid));
      }
    }

    final replacement = _mergeVEventFields(
      target.match.group(0)!,
      updated,
      target.event.uid,
    );
    return ics.replaceRange(target.match.start, target.match.end, replacement);
  }

  /// Обновляет только поля, которыми владеет редактор Calenfi, сохраняя
  /// остальные top-level свойства и вложенные компоненты исходного VEVENT.
  /// В частности, EXDATE/RDATE и VALARM нельзя терять при редактировании
  /// мастера: иначе ранее исключённые экземпляры воскреснут после PUT.
  String _mergeVEventFields(
    String existing,
    CalendarEvent updated,
    String remoteUid,
  ) {
    final replacedProperties = {
      'DTSTAMP',
      'SEQUENCE',
      'DTSTART',
      'DTEND',
      // RFC 5545 allows DURATION instead of DTEND, but never both. Generated
      // updates use DTEND, so an old DURATION must not survive the merge.
      'DURATION',
      'TRANSP',
      if (updated.visibility != EventVisibility.defaultVis) 'CLASS',
      'SUMMARY',
      'RRULE',
      'LOCATION',
      'DESCRIPTION',
      'ORGANIZER',
      'ATTENDEE',
      // Yandex consumes this marker and returns X-TELEMOST-CONFERENCE on the
      // stored event. The latter is a server response field and is not sent.
      'X-TELEMOST-REQUIRED',
      'X-TELEMOST-CONFERENCE',
    };
    final eol = existing.contains('\r\n') ? '\r\n' : '\n';
    final blocks = _logicalPropertyBlocks(existing, eol);
    final kept = <String>[];
    var nestedDepth = 0;
    for (final block in blocks) {
      final unfolded = block.replaceAll(RegExp(r'\r?\n[ \t]'), '');
      final name = _propertyName(unfolded);
      final value = _propertyValue(unfolded).toUpperCase();
      if (name == 'BEGIN' && value != 'VEVENT') {
        nestedDepth++;
        kept.add(block);
        continue;
      }
      if (name == 'END' && value != 'VEVENT') {
        kept.add(block);
        if (nestedDepth > 0) nestedDepth--;
        continue;
      }
      if (nestedDepth == 0 && replacedProperties.contains(name)) continue;
      kept.add(block);
    }

    final generated = _toVEvent(updated, remoteUid)
        .split(RegExp(r'\r?\n'))
        .where((line) {
          final name = _propertyName(line);
          return replacedProperties.contains(name);
        })
        .toList();
    final uidIndex = kept.indexWhere((block) => _propertyName(block) == 'UID');
    if (uidIndex < 0) {
      throw const FormatException('CalDAV update: VEVENT без UID');
    }
    kept.insertAll(uidIndex + 1, generated);
    return kept.join(eol);
  }

  static List<String> _logicalPropertyBlocks(String component, String eol) {
    final physical = component.split(RegExp(r'\r?\n'));
    final blocks = <String>[];
    for (final line in physical) {
      if ((line.startsWith(' ') || line.startsWith('\t')) &&
          blocks.isNotEmpty) {
        blocks[blocks.length - 1] = '${blocks.last}$eol$line';
      } else {
        blocks.add(line);
      }
    }
    return blocks;
  }

  static String _propertyName(String line) {
    final colon = line.indexOf(':');
    final semicolon = line.indexOf(';');
    final int end;
    if (colon < 0) {
      end = semicolon < 0 ? line.length : semicolon;
    } else if (semicolon < 0) {
      end = colon;
    } else {
      end = colon < semicolon ? colon : semicolon;
    }
    return line.substring(0, end).toUpperCase();
  }

  static String _propertyValue(String line) {
    final colon = line.indexOf(':');
    return colon < 0 ? '' : line.substring(colon + 1).trim();
  }

  static List<_RawVEvent> _rawVEvents(String ics) {
    final pattern = RegExp(
      r'BEGIN:VEVENT(?:\r?\n)[\s\S]*?END:VEVENT',
      caseSensitive: false,
    );
    final result = <_RawVEvent>[];
    for (final match in pattern.allMatches(ics)) {
      final parsed = parseIcs(
        'BEGIN:VCALENDAR\r\n${match.group(0)!}\r\nEND:VCALENDAR',
      );
      if (parsed.length == 1) {
        result.add(_RawVEvent(match: match, event: parsed.single));
      }
    }
    return result;
  }

  static String _insertVEvent(String ics, String component) {
    final ends = RegExp(
      r'^END:VCALENDAR\s*$',
      caseSensitive: false,
      multiLine: true,
    ).allMatches(ics).toList();
    if (ends.isEmpty) {
      throw const FormatException('CalDAV update: END:VCALENDAR не найден');
    }
    final end = ends.last;
    final eol = ics.contains('\r\n') ? '\r\n' : '\n';
    final normalized = component.replaceAll(RegExp(r'\r?\n'), eol);
    final prefix = ics.substring(0, end.start);
    final separator = prefix.endsWith('\n') ? '' : eol;
    return '$prefix$separator$normalized$eol${ics.substring(end.start)}';
  }

  @override
  Future<void> deleteEvent(
    Account acc,
    CalendarEvent e,
    RecurrenceScope scope,
  ) async {
    final cal = _calOf(e);
    final uid = _uidOf(acc, cal, e);
    final href = _resourceHref(cal, e, uid);
    final url = _url(href);
    // Вся серия или не повтор → удаляем всю legacy-семью UID.
    if (scope == RecurrenceScope.all || e.recurrenceRule == null) {
      await _deleteUidFamily(acc, cal, e, uid, href);
      return;
    }
    // Один экземпляр / это-и-последующие → правим мастер-VEVENT и кладём назад.
    final resp = await _dio.requestUri(
      Uri.parse(url),
      options: _requestOptions('GET'),
    );
    var ics = resp.data.toString();
    final recurrenceMillis = int.tryParse(e.recurrenceId ?? '');
    final occ = recurrenceMillis == null
        ? e.startUtc.toUtc()
        : DateTime.fromMillisecondsSinceEpoch(recurrenceMillis, isUtc: true);
    final family = _rawVEvents(ics)
        .where(
          (component) => _canonicalUid(acc, cal, component.event.uid) == uid,
        )
        .toList();
    if (!family.any(
      (c) => c.event.recurrenceIdUtc == null && c.event.rrule != null,
    )) {
      throw const FormatException('CalDAV delete: мастер серии не найден');
    }
    // Remove moved exceptions too, otherwise pull overlays them onto EXDATE
    // and resurrects the cancelled meeting. Change only this UID's family.
    for (final component in family.reversed) {
      final rid = component.event.recurrenceIdUtc;
      var replacement = component.match.group(0)!;
      if (rid != null) {
        final remove = scope == RecurrenceScope.thisOnly
            ? rid.isAtSameMomentAs(occ)
            : !rid.isBefore(occ);
        if (remove) replacement = '';
      } else if (component.event.rrule != null) {
        replacement = scope == RecurrenceScope.thisOnly
            ? _addExdate(replacement, occ, allDay: component.event.allDay)
            : _setRruleUntil(
                replacement,
                occ.subtract(const Duration(seconds: 1)),
                allDay: component.event.allDay,
              );
      }
      ics = ics.replaceRange(
        component.match.start,
        component.match.end,
        replacement,
      );
    }
    final etag = resp.headers.value('etag')?.trim() ?? e.source.etag?.trim();
    await _dio.requestUri(
      Uri.parse(url),
      data: ics,
      options: _requestOptions(
        'PUT',
        headers: {
          'Content-Type': 'text/calendar; charset=utf-8',
          if (etag != null && etag.isNotEmpty) 'If-Match': etag,
        },
      ),
    );
  }

  /// Legacy-версии Calenfi могли записать одну встречу в
  /// несколько .ics-ресурсов, каждый раз добавляя к UID ещё один
  /// `account:calendar:`. Pull намеренно показывает только новейшую
  /// копию; удаление только её href дало бы старой копии «воскреснуть».
  ///
  /// Поэтому перед мутацией делаем REPORT по UID без time-range и
  /// удаляем все ресурсы, чей UID сводится к тому же каноническому
  /// значению. Это работает и в свежем provider до первого pull.
  Future<void> _deleteUidFamily(
    Account acc,
    Calendar cal,
    CalendarEvent event,
    String uid,
    String primaryHref,
  ) async {
    final discovered = await _discoverUidFamily(acc, cal, uid);
    final primaryUrl = _url(primaryHref);
    final byUrl = <String, _CalDavDeleteTarget>{};
    var primaryWasDiscovered = false;

    for (final target in discovered) {
      final targetUrl = _url(target.href);
      if (targetUrl == primaryUrl) primaryWasDiscovered = true;
      final old = byUrl[targetUrl];
      if (old == null || (old.etag == null && target.etag != null)) {
        byUrl[targetUrl] = target;
      }
    }

    // REPORT может не увидеть только что созданный ресурс
    // из-за eventual consistency. Сохранённый href всё равно удаляем.
    byUrl.putIfAbsent(
      primaryUrl,
      () => _CalDavDeleteTarget(
        href: primaryHref,
        etag: event.source.etag?.trim(),
        legacyDepth: 0,
      ),
    );

    // Сначала старые копии, победитель pull — последним. Если
    // промежуточный DELETE получит 412, актуальная копия останется
    // видимой, а outbox безопасно повторит всю операцию.
    final targets = byUrl.entries.toList()
      ..sort((a, b) {
        final aPrimary = a.key == primaryUrl;
        final bPrimary = b.key == primaryUrl;
        if (aPrimary != bPrimary) return aPrimary ? 1 : -1;
        if (a.value.legacyDepth != b.value.legacyDepth) {
          return b.value.legacyDepth.compareTo(a.value.legacyDepth);
        }
        return a.key.compareTo(b.key);
      });

    for (final entry in targets) {
      final etag = entry.value.etag?.trim();
      final primaryMissingBeforeDelete =
          entry.key == primaryUrl && !primaryWasDiscovered;
      await _dio.requestUri(
        Uri.parse(entry.key),
        options: Options(
          method: 'DELETE',
          headers: {if (etag != null && etag.isNotEmpty) 'If-Match': etag},
          validateStatus: (status) =>
              _successfulStatus(status) ||
              (primaryMissingBeforeDelete && (status == 404 || status == 410)),
        ),
      );
    }
  }

  Future<List<_CalDavDeleteTarget>> _discoverUidFamily(
    Account acc,
    Calendar cal,
    String uid,
  ) async {
    // RFC 4791 §9.7.5: text-match — substring match. Значит чистый
    // UID найдёт и raw UID, и UID с любым числом legacy-префиксов.
    final escapedUid = XmlText(uid).toXmlString();
    final body =
        '<c:calendar-query xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">'
        '<d:prop><d:getetag/><c:calendar-data/></d:prop>'
        '<c:filter><c:comp-filter name="VCALENDAR"><c:comp-filter name="VEVENT">'
        '<c:prop-filter name="UID"><c:text-match collation="i;octet">'
        '$escapedUid</c:text-match></c:prop-filter>'
        '</c:comp-filter></c:comp-filter></c:filter></c:calendar-query>';
    final response = await _dio.requestUri(
      Uri.parse(_url(_calHref(cal))),
      data: body,
      options: _requestOptions('REPORT', headers: {'Depth': '1'}),
    );
    final doc = XmlDocument.parse(response.data.toString());
    final targets = <_CalDavDeleteTarget>[];

    for (final element in doc.findAllElements('response', namespace: 'DAV:')) {
      final parsed = _completeCalendarResponse(element);
      final events = parseIcs(parsed.ics);
      if (events.isEmpty || events.any((event) => event.uid.trim().isEmpty)) {
        throw FormatException(
          'CalDAV delete discovery: invalid VEVENT (${parsed.href})',
        );
      }
      final canonicalUids = events
          .map((event) => _canonicalUid(acc, cal, event.uid))
          .toSet();
      if (!canonicalUids.contains(uid)) continue;
      if (canonicalUids.length != 1) {
        throw FormatException(
          'CalDAV delete discovery: resource mixes UID families '
          '(${parsed.href})',
        );
      }
      targets.add(
        _CalDavDeleteTarget(
          href: parsed.href,
          etag: parsed.etag,
          legacyDepth: events
              .map((event) => _legacyPrefixDepth(acc, cal, event.uid))
              .fold(0, (a, b) => a > b ? a : b),
        ),
      );
    }
    return targets;
  }

  static String _icsStamp(DateTime d) {
    String p(int v, [int w = 2]) => v.toString().padLeft(w, '0');
    final u = d.toUtc();
    return '${p(u.year, 4)}${p(u.month)}${p(u.day)}T${p(u.hour)}${p(u.minute)}${p(u.second)}Z';
  }

  /// Добавляет EXDATE сразу после строки RRULE (внутри мастер-VEVENT).
  static String _addExdate(String ics, DateTime occ, {bool allDay = false}) {
    final m = RegExp(r'^RRULE:[^\r\n]*', multiLine: true).firstMatch(ics);
    if (m == null) return ics;
    final exclusion = allDay
        ? 'EXDATE;VALUE=DATE:${_icsStamp(occ).substring(0, 8)}'
        : 'EXDATE:${_icsStamp(occ)}';
    return '${ics.substring(0, m.end)}\r\n$exclusion${ics.substring(m.end)}';
  }

  /// Ставит UNTIL в RRULE (убирая конфликтующие UNTIL/COUNT).
  static String _setRruleUntil(
    String ics,
    DateTime until, {
    bool allDay = false,
  }) {
    final u = allDay ? _icsStamp(until).substring(0, 8) : _icsStamp(until);
    return ics.replaceAllMapped(RegExp(r'^RRULE:([^\r\n]*)', multiLine: true), (
      m,
    ) {
      final parts =
          m
              .group(1)!
              .split(';')
              .where(
                (p) =>
                    p.isNotEmpty &&
                    !p.toUpperCase().startsWith('UNTIL') &&
                    !p.toUpperCase().startsWith('COUNT'),
              )
              .toList()
            ..add('UNTIL=$u');
      return 'RRULE:${parts.join(';')}';
    });
  }

  Uri _invitationResource(Account acc, CalendarEvent e) {
    if (acc.id != account.id ||
        e.source.accountId != acc.id ||
        e.source.providerEventId == null) {
      throw ArgumentError('CalDAV RSVP: событие не принадлежит аккаунту');
    }
    final uri = Uri.parse(
      _url(_resourceHref(_calOf(e), e, _uidOf(acc, _calOf(e), e))),
    );
    if (uri.origin != Uri.parse(_base).origin || uri.userInfo.isNotEmpty) {
      throw ArgumentError('CalDAV RSVP: ресурс находится на другом сервере');
    }
    return uri;
  }

  @override
  Future<CalendarEvent> addGuests(
    Account acc,
    CalendarEvent e,
    Set<String> emails,
  ) async {
    final host = yandexGuestOrganizer(acc, e);
    if (host == null || e.isRecurring || e.isCancelled ||
        emails.isEmpty || !emails.every(isGuestMailbox)) {
      throw UnsupportedError('Cannot invite guests to this event');
    }
    final uri = _invitationResource(acc, e);
    final cal = _calOf(e);
    final uid = _uidOf(acc, cal, e);
    final me = acc.email.trim().toLowerCase();
    _RawVEvent checked(String ics) {
      final components = _rawVEvents(ics);
      if (components.length != 1) {
        throw StateError('Expected a single invitation');
      }
      final v = components.single.event;
      if (_canonicalUid(acc, cal, v.uid) != uid ||
          v.rrule != null || v.recurrenceIdUtc != null ||
          v.status == 'CANCELLED' ||
          v.organizerEmail?.trim().toLowerCase() != host.toLowerCase() ||
          !v.attendees.any((a) => a.email.trim().toLowerCase() == me) ||
          !v.startUtc.isAtSameMomentAs(e.startUtc) || !v.endUtc.isAtSameMomentAs(e.endUtc) ||
          v.allDay != e.allDay || v.summary != e.title) {
        throw StateError('Invitation changed; review it before adding guests');
      }
      return components.single;
    }

    final original = await _readInvite(uri);
    final ics = original.data.toString();
    final resource = checked(ics);
    final known = {
      host.toLowerCase(),
      for (final a in resource.event.attendees) a.email.trim().toLowerCase(),
    };
    final additions = emails.where((email) => known.add(email.toLowerCase())).toList();
    var stored = original;
    if (additions.isNotEmpty) {
      final etag = original.headers.value('etag')?.trim();
      if (etag == null || etag.isEmpty || etag == '*' || etag.startsWith('W/')) {
        throw UnsupportedError('No usable invitation version');
      }
      // Preserve the host's scheduling metadata, responses, conference,
      // attachments, time zones and alarms. Never serialize the guest's copy
      // as an organizer edit, even if the draft also contains a new title.
      final eol = ics.startsWith('\r\n', resource.match.start + 'BEGIN:VEVENT'.length)
          ? '\r\n' : '\n';
      final added = additions.map((address) =>
        'ATTENDEE;ROLE=REQ-PARTICIPANT;CUTYPE=INDIVIDUAL;PARTSTAT=NEEDS-ACTION;'
        '$eol RSVP=TRUE:mailto:$address$eol').join();
      final insert = resource.match.start + 'BEGIN:VEVENT'.length + eol.length;
      await _dio.requestUri(
        uri,
        data: ics.replaceRange(insert, insert, added),
        options: _requestOptions('PUT', headers: {
          'Content-Type': 'text/calendar; charset=utf-8',
          'If-Match': etag,
        })..followRedirects = false,
      );
      stored = await _readInvite(uri);
    }
    final saved = checked(stored.data.toString()).event;
    return _build(acc, cal, saved, e.source.providerEventId!,
        stored.headers.value('etag')?.trim(), saved.startUtc, saved.endUtc, null)
        .withLocalId(e.id);
  }

  Future<Uri> _inviteUri(Account acc, CalendarEvent e, ResponseStatus r) async {
    if (!{
      ResponseStatus.accepted,
      ResponseStatus.declined,
      ResponseStatus.tentative,
    }.contains(r)) {
      throw ArgumentError.value(
        r,
        'response',
        'Unsupported invitation response',
      );
    }
    final uri = _invitationResource(acc, e);
    final capabilities = await _dio.requestUri(
      uri,
      options: _requestOptions('OPTIONS')..followRedirects = false,
    );
    final dav = (capabilities.headers['dav'] ?? const <String>[])
        .expand((value) => value.split(','))
        .map((value) => value.trim().toLowerCase());
    if (!dav.contains('calendar-auto-schedule')) {
      throw UnsupportedError(
        'CalDAV-сервер не поддерживает автоматическую отправку ответов',
      );
    }
    return uri;
  }

  Future<Response<dynamic>> _readInvite(Uri uri) => _dio.requestUri(
    uri,
    options: _requestOptions('GET', headers: {'Cache-Control': 'no-cache'})
      ..followRedirects = false,
  );

  @override
  Future<void> validateInviteResponse(
    Account acc,
    CalendarEvent e,
    ResponseStatus r,
  ) async {
    final uri = await _inviteUri(acc, e, r);
    final existing = await _readInvite(uri);
    _mergeInviteReply(
      acc,
      _calOf(e),
      e,
      _uidOf(acc, _calOf(e), e),
      existing.data.toString(),
      _partstatIcs(r),
    );
    _requireInviteVersion(existing);
  }

  static void _requireInviteVersion(Response<dynamic> response) {
    if ((response.headers.value('schedule-tag')?.trim().isEmpty ?? true) &&
        (response.headers.value('etag')?.trim().isEmpty ?? true)) {
      throw UnsupportedError('CalDAV RSVP: сервер не вернул версию события');
    }
  }

  @override
  Future<void> respondToInvite(
    Account acc,
    CalendarEvent e,
    ResponseStatus r,
  ) async {
    final uri = await _inviteUri(acc, e, r);
    final cal = _calOf(e);
    final uid = _uidOf(acc, cal, e);
    final existing = await _readInvite(uri);
    final original = existing.data.toString();
    var body = _mergeInviteReply(acc, cal, e, uid, original, _partstatIcs(r));
    if (body == original) {
      final codes = _replyDeliveryCodes(acc, cal, e, uid, original);
      // Only a known temporary delivery failure warrants another REPLY. Pending,
      // unknown and permanent failures must never generate duplicate messages.
      if (codes.isNotEmpty &&
          codes.contains('5.1') &&
          codes.every((c) => c == '5.1' || _deliverySucceeded(c))) {
        body = _mergeInviteReply(
          acc,
          cal,
          e,
          uid,
          original,
          _partstatIcs(r),
          forceReply: true,
        );
      } else {
        _requireReplyDelivered(codes);
        return;
      }
    }
    _requireInviteVersion(existing);
    final scheduleTag = existing.headers.value('schedule-tag')?.trim();
    await _dio.requestUri(
      uri,
      data: body,
      options: _requestOptions(
        'PUT',
        headers: {
          'Content-Type': 'text/calendar; charset=utf-8',
          if (scheduleTag != null && scheduleTag.isNotEmpty)
            'If-Schedule-Tag-Match': scheduleTag
          else
            'If-Match': existing.headers.value('etag')!.trim(),
        },
      )..followRedirects = false,
    );
    // RFC 6638: successful PUT stores the resource; ORGANIZER SCHEDULE-STATUS
    // separately records delivery. A failed read leaves the durable queue intact.
    final saved = (await _readInvite(uri)).data.toString();
    if (_mergeInviteReply(acc, cal, e, uid, saved, _partstatIcs(r)) != saved) {
      throw StateError('CalDAV: сервер не подтвердил сохранение ответа');
    }
    _requireReplyDelivered(_replyDeliveryCodes(acc, cal, e, uid, saved));
  }

  @override
  Future<void> verifyInviteResponse(
    Account acc,
    CalendarEvent event,
    ResponseStatus response,
  ) async {
    final uri = await _inviteUri(acc, event, response);
    final saved = (await _readInvite(uri)).data.toString();
    final cal = _calOf(event);
    final uid = _uidOf(acc, cal, event);
    if (_mergeInviteReply(
          acc,
          cal,
          event,
          uid,
          saved,
          _partstatIcs(response),
        ) !=
        saved) {
      throw StateError('CalDAV: сервер не подтвердил сохранение ответа');
    }
    _requireReplyDelivered(_replyDeliveryCodes(acc, cal, event, uid, saved));
  }

  List<String> _replyDeliveryCodes(
    Account acc,
    Calendar cal,
    CalendarEvent event,
    String uid,
    String ics,
  ) {
    final family = _rawVEvents(
      ics,
    ).where((c) => _canonicalUid(acc, cal, c.event.uid) == uid).toList();
    final millis = event.recurrenceId == null
        ? null
        : int.tryParse(event.recurrenceId!);
    final target =
        family.firstWhereOrNull(
          (c) => c.event.recurrenceIdUtc?.millisecondsSinceEpoch == millis,
        ) ??
        family.firstWhereOrNull((c) => c.event.recurrenceIdUtc == null);
    if (target == null) return const [];
    var depth = 0;
    final raw = target.match.group(0)!;
    for (final block in _logicalPropertyBlocks(
      raw,
      raw.contains('\r\n') ? '\r\n' : '\n',
    )) {
      final property = IcsProperty.parse(
        block.replaceAll(RegExp(r'\r?\n[ \t]'), ''),
      );
      if (property == null) continue;
      if (property.name == 'BEGIN') depth++;
      if (property.name == 'END') depth--;
      if (depth == 1 && property.name == 'ORGANIZER') {
        return property.params['SCHEDULE-STATUS']
                ?.split(',')
                .map((c) => c.trim())
                .toList() ??
            const [];
      }
    }
    return const [];
  }

  static bool _deliverySucceeded(String code) =>
      code == '1.1' || code == '1.2' || code == '2.0';

  void _requireReplyDelivered(List<String> codes) {
    // Yandex advertises calendar-auto-schedule and persists PARTSTAT but omits
    // ORGANIZER SCHEDULE-STATUS. A fresh read confirms the saved response;
    // absence of a separate delivery receipt is not a failed calendar write.
    // Keep strict receipt checks for other servers and all explicit failures.
    if (codes.isEmpty && isYandexCalDavAccount(account)) {
      DiagLog.instance.add(
        'caldav',
        '${account.id}: Yandex подтвердил сохранение ответа; '
            'отдельный статус доставки организатору не предоставлен',
      );
      return;
    }
    if (codes.isNotEmpty && codes.every(_deliverySucceeded)) return;
    final reason = codes.isEmpty
        ? 'сервер не сообщил статус доставки'
        : codes.contains('1.0')
        ? 'доставка ещё ожидается'
        : 'ошибка доставки: ${codes.join(', ')}';
    throw StateError(
      'Ответ сохранён, но отправка организатору не подтверждена: $reason',
    );
  }

  String _mergeInviteReply(
    Account acc,
    Calendar cal,
    CalendarEvent event,
    String uid,
    String ics,
    String response, {
    bool forceReply = false,
  }) {
    final family = _rawVEvents(
      ics,
    ).where((c) => _canonicalUid(acc, cal, c.event.uid) == uid).toList();
    final recurrenceId = event.recurrenceId;
    final millis = recurrenceId == null ? null : int.tryParse(recurrenceId);
    if (recurrenceId != null && millis == null) {
      throw UnsupportedError('CalDAV RSVP: неизвестный RECURRENCE-ID');
    }
    final target = family.firstWhereOrNull(
      (c) => c.event.recurrenceIdUtc?.millisecondsSinceEpoch == millis,
    );
    final master = family.firstWhereOrNull(
      (c) => c.event.recurrenceIdUtc == null && c.event.rrule != null,
    );
    final source = target ?? (millis != null ? master : null);
    if (source == null) {
      throw UnsupportedError('CalDAV RSVP: исходное приглашение не найдено');
    }
    if (target == null) {
      final occurrence = DateTime.fromMillisecondsSinceEpoch(
        millis!,
        isUtc: true,
      );
      final instances = _expand(
        acc,
        cal,
        source.event,
        '',
        null,
        DateRange(occurrence, occurrence),
      );
      if (!instances.any((instance) => instance.recurrenceId == recurrenceId)) {
        throw UnsupportedError('CalDAV RSVP: экземпляр исключён из серии');
      }
    }
    final raw = source.match.group(0)!;
    final replacement = _replyVEvent(
      raw,
      acc.email,
      response,
      occurrence: target == null
          ? DateTime.fromMillisecondsSinceEpoch(millis!, isUtc: true)
          : null,
      duration: source.event.endUtc.difference(source.event.startUtc),
      forceReply: forceReply,
    );
    if (replacement == raw) return ics;
    if (target == null) return _insertVEvent(ics, replacement);
    return ics.replaceRange(target.match.start, target.match.end, replacement);
  }

  String _replyVEvent(
    String raw,
    String email,
    String response, {
    DateTime? occurrence,
    required Duration duration,
    bool forceReply = false,
  }) {
    final eol = raw.contains('\r\n') ? '\r\n' : '\n';
    final blocks = _logicalPropertyBlocks(raw, eol);
    final result = <String>[];
    var depth = 0;
    var foundAttendee = false;
    var foundOrganizer = false;
    var changed = false;
    var stampIndex = -1;
    for (final block in blocks) {
      final property = IcsProperty.parse(
        block.replaceAll(RegExp(r'\r?\n[ \t]'), ''),
      );
      if (property == null) {
        result.add(block);
        continue;
      }
      if (property.name == 'BEGIN') depth++;
      if (property.name == 'END') depth--;
      if (depth != 1) {
        result.add(block);
        continue;
      }
      if (property.name == 'STATUS' &&
          property.value.toUpperCase() == 'CANCELLED') {
        throw UnsupportedError('CalDAV RSVP: встреча отменена организатором');
      }
      if (property.name == 'ORGANIZER') {
        final organizer = Uri.tryParse(property.value);
        if (organizer?.scheme.toLowerCase() != 'mailto' ||
            organizer!.path.toLowerCase() == email.toLowerCase() ||
            (property.params['SCHEDULE-AGENT'] ?? 'SERVER').toUpperCase() !=
                'SERVER') {
          throw UnsupportedError(
            'CalDAV RSVP: приглашение не допускает ответ через сервер',
          );
        }
        foundOrganizer = true;
        if (forceReply) {
          changed = true;
          result.add(property.withParameters({'SCHEDULE-FORCE-SEND': 'REPLY'}));
          continue;
        }
      }
      if (property.name == 'ATTENDEE') {
        final attendee = Uri.tryParse(property.value);
        if (attendee?.scheme.toLowerCase() == 'mailto' &&
            attendee!.path.toLowerCase() == email.toLowerCase()) {
          foundAttendee = true;
          // RSVP is the organizer's request for a reply, not a delivery flag.
          // Keep it intact, including when the server retains RSVP=TRUE.
          changed |= property.params['PARTSTAT']?.toUpperCase() != response;
          result.add(property.withParameters({'PARTSTAT': response}));
          continue;
        }
      }
      if (property.name == 'DTSTAMP') stampIndex = result.length;
      if (occurrence != null) {
        if ({'RRULE', 'RDATE', 'EXDATE', 'EXRULE'}.contains(property.name)) {
          continue;
        }
        if (property.name == 'DTSTART') {
          result.add(_replyDate('RECURRENCE-ID', occurrence, property));
          result.add(_replyDate('DTSTART', occurrence, property));
          continue;
        }
        if (property.name == 'DTEND') {
          result.add(_replyDate('DTEND', occurrence.add(duration), property));
          continue;
        }
      }
      result.add(block);
    }
    if (!foundOrganizer || !foundAttendee) {
      throw UnsupportedError(
        'CalDAV RSVP: организатор или текущий участник не найден',
      );
    }
    if (!changed) return raw;
    final stamp = 'DTSTAMP:${_z(DateTime.now())}';
    if (stampIndex >= 0) {
      result[stampIndex] = stamp;
    } else {
      result.insert(1, stamp);
    }
    return result.join(eol);
  }

  static String _replyDate(
    String name,
    DateTime instant,
    IcsProperty template,
  ) {
    String pad(int value, [int width = 2]) => '$value'.padLeft(width, '0');
    if (template.params['VALUE'] == 'DATE' || template.value.length == 8) {
      return '$name;VALUE=DATE:${pad(instant.year, 4)}${pad(instant.month)}${pad(instant.day)}';
    }
    final tzid = template.params['TZID'];
    if (tzid == null && template.value.endsWith('Z')) {
      return '$name:${_icsStamp(instant)}';
    }
    final local = tzid == null
        ? instant.toLocal()
        : tz.TZDateTime.from(instant, tz.getLocation(tzid));
    final value =
        '${pad(local.year, 4)}${pad(local.month)}${pad(local.day)}T${pad(local.hour)}${pad(local.minute)}${pad(local.second)}';
    return '$name${tzid == null ? '' : ';TZID="$tzid"'}:$value';
  }

  // ───────── helpers ─────────

  Calendar _calOf(CalendarEvent e) => Calendar(
    id: e.calendarId,
    accountId: e.source.accountId,
    name: '',
    color: 0,
  );

  Future<XmlDocument> _propfind(String path, int depth, String body) async {
    final resp = await _dio.requestUri(
      Uri.parse(_url(path)),
      data: body,
      options: _requestOptions('PROPFIND', headers: {'Depth': '$depth'}),
    );
    return XmlDocument.parse(resp.data.toString());
  }

  /// Разворачивает мастер и накладывает серверные RECURRENCE-ID exceptions.
  /// Без overlay перенесённый экземпляр появлялся дважды: старое время снова
  /// генерировалось из RRULE, а exception терял свой стабильный локальный id.
  static List<CalendarEvent> _expandResource(
    Account acc,
    Calendar cal,
    _CalDavResource resource,
    DateRange range,
  ) {
    final master = resource.events.firstWhereOrNull(
      (event) =>
          event.recurrenceIdUtc == null &&
          event.rrule != null &&
          event.rrule!.isNotEmpty,
    );
    if (master == null) {
      return [
        for (final event in resource.events)
          if (_overlaps(event.startUtc, event.endUtc, range))
            _build(
              acc,
              cal,
              event,
              resource.href,
              resource.etag,
              event.startUtc,
              event.endUtc,
              event.recurrenceIdUtc?.millisecondsSinceEpoch.toString(),
            ),
      ];
    }

    final expanded = _expand(
      acc,
      cal,
      master,
      resource.href,
      resource.etag,
      range,
    );
    final byRecurrenceId = <String, CalendarEvent>{
      for (final event in expanded)
        if (event.recurrenceId != null) event.recurrenceId!: event,
    };
    final withoutStableId = expanded
        .where((event) => event.recurrenceId == null)
        .toList();

    for (final exception in resource.events.where(
      (event) => event.recurrenceIdUtc != null,
    )) {
      final recurrenceId = exception.recurrenceIdUtc!.millisecondsSinceEpoch
          .toString();
      // Удаляем сгенерированное старое время даже если exception был перенесён
      // за пределы окна либо отменён.
      byRecurrenceId.remove(recurrenceId);
      if (!_overlaps(exception.startUtc, exception.endUtc, range)) continue;
      byRecurrenceId[recurrenceId] = _build(
        acc,
        cal,
        exception,
        resource.href,
        resource.etag,
        exception.startUtc,
        exception.endUtc,
        recurrenceId,
        recurrenceRule: master.rrule,
      );
    }

    final result = [...withoutStableId, ...byRecurrenceId.values]
      ..sort((a, b) => a.startUtc.compareTo(b.startUtc));
    return result;
  }

  static bool _overlaps(DateTime start, DateTime end, DateRange range) =>
      end.isAfter(range.startUtc) && start.isBefore(range.endUtc);

  /// Разворачивает VEVENT в экземпляры внутри [range] (повторы RRULE, FR-E6).
  static List<CalendarEvent> _expand(
    Account acc,
    Calendar cal,
    VEvent v,
    String href,
    String? etag,
    DateRange range,
  ) {
    if (v.rrule == null || v.rrule!.isEmpty) {
      return [_build(acc, cal, v, href, etag, v.startUtc, v.endUtc, null)];
    }
    try {
      final duration = v.endUtc.difference(v.startUtc);
      final rule = RecurrenceRule.fromString('RRULE:${v.rrule}');
      final start = v.startUtc.isUtc ? v.startUtc : v.startUtc.toUtc();
      final excluded = v.exdatesUtc
          .map((date) => date.toUtc().millisecondsSinceEpoch)
          .toSet();
      final result = <CalendarEvent>[];
      for (final occ in rule.getInstances(start: start)) {
        if (occ.isAfter(range.endUtc)) break;
        if (excluded.contains(occ.toUtc().millisecondsSinceEpoch)) continue;
        final occEnd = occ.add(duration);
        if (occEnd.isBefore(range.startUtc)) continue;
        result.add(
          _build(
            acc,
            cal,
            v,
            href,
            etag,
            occ,
            occEnd,
            occ.millisecondsSinceEpoch.toString(),
          ),
        );
        if (result.length > 500) break;
      }
      return result;
    } catch (_) {
      return [_build(acc, cal, v, href, etag, v.startUtc, v.endUtc, null)];
    }
  }

  /// Короткий стабильный токен календаря для id события: последний непустой
  /// сегмент пути (напр. `events-10000001`). Нужен, чтобы id был УНИКАЛЕН per
  /// календарь: CalDAV-сервер (Яндекс) кладёт одно приглашение с одним UID в
  /// НЕСКОЛЬКО коллекций (основной календарь + календарь переговорки). Раньше
  /// id был `acc:UID` — одна строка на все копии, и copy из скрытого календаря
  /// перезаписывала копию из видимого → событие «пропадало» из сетки.
  /// Теперь копии сосуществуют (склейка дублей объединяет их в UI), а
  /// видимость календаря фильтрует каждую копию отдельно.
  static String _calToken(Calendar cal) {
    final segs = cal.id.split('/').where((s) => s.isNotEmpty);
    return segs.isEmpty ? cal.id : segs.last;
  }

  static String _eventPrefix(Account acc, Calendar cal) =>
      '${acc.id}:${_calToken(cal)}:';

  /// Снимает точный Calenfi-префик account+calendar, а также
  /// более старый account-only префик. Account-only форму снимаем,
  /// если остаток не похож на calendar-scoped UID из другой коллекции.
  /// Это сохраняет межкалендарную уникальность и мигрирует ID версий,
  /// где локальный ключ был `account:UID`.
  static String _canonicalUid(Account acc, Calendar cal, String value) {
    var uid = value.trim();
    while (true) {
      final stripped = _stripLegacyPrefix(acc, cal, uid);
      if (stripped == null) break;
      uid = stripped;
    }
    return uid;
  }

  static int _legacyPrefixDepth(Account acc, Calendar cal, String value) {
    var uid = value.trim();
    var depth = 0;
    while (true) {
      final stripped = _stripLegacyPrefix(acc, cal, uid);
      if (stripped == null) break;
      uid = stripped;
      depth++;
    }
    return depth;
  }

  static String? _stripLegacyPrefix(Account acc, Calendar cal, String value) {
    final scopedPrefix = _eventPrefix(acc, cal);
    if (value.length > scopedPrefix.length && value.startsWith(scopedPrefix)) {
      return value.substring(scopedPrefix.length);
    }

    final accountPrefix = '${acc.id}:';
    if (value.length <= accountPrefix.length ||
        !value.startsWith(accountPrefix)) {
      return null;
    }
    final remainder = value.substring(accountPrefix.length);

    // `account:other-calendar:UID` — не account-only legacy, а чужой
    // calendar-scoped UID. Повторённый `account:account:UID`
    // однозначно legacy и должен схлопнуться.
    if (remainder.contains(':') && !remainder.startsWith(accountPrefix)) {
      return null;
    }
    return remainder;
  }

  static String _eventId(
    Account acc,
    Calendar cal,
    String uid,
    String? recurrenceId,
  ) {
    final canonical = _canonicalUid(acc, cal, uid);
    return '${_eventPrefix(acc, cal)}$canonical'
        '${recurrenceId != null ? ':$recurrenceId' : ''}';
  }

  static String _uidOf(Account acc, Calendar cal, CalendarEvent e) {
    var candidate = e.id;
    final recurrenceId = e.recurrenceId;
    if (recurrenceId != null) {
      final suffix = ':$recurrenceId';
      if (candidate.endsWith(suffix)) {
        candidate = candidate.substring(0, candidate.length - suffix.length);
      }
    }
    return _canonicalUid(acc, cal, candidate);
  }

  /// Открытая обёртка [_build] для тестов (регресс календарно-скоупных id).
  @visibleForTesting
  CalendarEvent buildEventForTest(Account acc, Calendar cal, VEvent v) =>
      _build(acc, cal, v, 'href', null, v.startUtc, v.endUtc, null);

  static CalendarEvent _build(
    Account acc,
    Calendar cal,
    VEvent v,
    String href,
    String? etag,
    DateTime start,
    DateTime end,
    String? recurrenceId, {
    String? recurrenceRule,
  }) {
    final myEmail = acc.email.toLowerCase();
    final mine = v.attendees
        .where((a) => a.email.toLowerCase() == myEmail)
        .firstOrNull;
    final response = v.organizerEmail?.toLowerCase() == myEmail
        ? ResponseStatus.organizer
        : _partstat(mine?.partstat);
    final status = switch (v.status) {
      'CANCELLED' => EventStatus.cancelled,
      'TENTATIVE' => EventStatus.tentative,
      _ => EventStatus.confirmed,
    };
    final telemostUrl = confirmedJoinUrl(ConferenceType.telemost, v.telemostConferenceUrl);
    final telemostUri = telemostUrl == null ? null : Uri.tryParse(telemostUrl);
    final telemostMeetingId = telemostUri?.pathSegments
        .where((segment) => segment.isNotEmpty)
        .lastOrNull;
    return CalendarEvent(
      id: _eventId(acc, cal, v.uid, recurrenceId),
      calendarId: cal.id,
      title: v.summary,
      startUtc: start,
      endUtc: end,
      timeZoneId: v.timeZoneId,
      allDay: v.allDay,
      location: v.location,
      description: v.description,
      recurrenceRule: recurrenceRule ?? v.rrule,
      recurrenceId: recurrenceId,
      attendees: [
        if (v.organizerEmail != null &&
            !v.attendees.any(
              (a) => a.email.toLowerCase() == v.organizerEmail!.toLowerCase(),
            ))
          Attendee(
            email: v.organizerEmail!,
            isOrganizer: true,
            response: ResponseStatus.organizer,
          ),
        ...v.attendees.map(
          (a) => Attendee(
            email: a.email,
            response: _partstat(a.partstat),
            isOrganizer:
                a.email.toLowerCase() == v.organizerEmail?.toLowerCase(),
            isResource: a.cutype == 'ROOM' || a.cutype == 'RESOURCE',
          ),
        ),
      ],
      myResponse: response,
      showAs: v.transparent ? ShowAs.free : ShowAs.busy,
      visibility: v.isPrivate ? EventVisibility.private : EventVisibility.defaultVis,
      status: status,
      attachments: [
        for (final a in v.attachments)
          Attachment(
            uri: a.uri,
            fileName: a.fileName,
            mimeType: a.mimeType,
            sizeBytes: a.sizeBytes,
          ),
      ],
      webUrl: v.url,
      conference: telemostUrl == null || telemostUrl.isEmpty
          ? null
          : Conference(
              type: ConferenceType.telemost,
              joinUrl: telemostUrl,
              meetingId: telemostMeetingId,
              accountId: acc.id,
            ),
      source: EventSource(
        accountId: acc.id,
        calendarId: cal.id,
        providerEventId: href,
        etag: etag,
        createdUtc: v.createdUtc,
        modifiedUtc: v.lastModifiedUtc,
      ),
    );
  }

  static String _partstatIcs(ResponseStatus r) => switch (r) {
    ResponseStatus.accepted => 'ACCEPTED',
    ResponseStatus.declined => 'DECLINED',
    ResponseStatus.tentative => 'TENTATIVE',
    _ => 'NEEDS-ACTION',
  };

  static ResponseStatus _partstat(String? p) => switch (p) {
    'ACCEPTED' => ResponseStatus.accepted,
    'DECLINED' => ResponseStatus.declined,
    'TENTATIVE' => ResponseStatus.tentative,
    _ => ResponseStatus.needsAction,
  };

  String _toIcs(CalendarEvent e, String uid) =>
      'BEGIN:VCALENDAR\n'
      'VERSION:2.0\n'
      'PRODID:-//Calenfi//EN\n'
      '${_toVEvent(e, uid)}\n'
      'END:VCALENDAR\n';

  String _toVEvent(CalendarEvent e, String uid) {
    // SEQUENCE должен расти при каждом PUT, иначе Yandex игнорирует изменения.
    final seq = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final buf = StringBuffer()
      ..writeln('BEGIN:VEVENT')
      ..writeln('UID:$uid')
      ..writeln('DTSTAMP:${_z(DateTime.now())}')
      ..writeln('SEQUENCE:$seq');
    final recurrenceId = e.recurrenceId;
    if (recurrenceId != null) {
      final millis = int.tryParse(recurrenceId);
      if (millis == null) {
        throw UnsupportedError(
          'CalDAV update: неизвестный RECURRENCE-ID $recurrenceId',
        );
      }
      buf.writeln(
        'RECURRENCE-ID:${_z(DateTime.fromMillisecondsSinceEpoch(millis, isUtc: true))}',
      );
    }
    buf
      ..writeln(e.allDay ? 'DTSTART;VALUE=DATE:${_z(e.startUtc).substring(0,8)}' : 'DTSTART:${_z(e.startUtc)}')
      ..writeln(e.allDay ? 'DTEND;VALUE=DATE:${_z(e.endUtc).substring(0,8)}' : 'DTEND:${_z(e.endUtc)}')
      ..writeln('TRANSP:${e.showAs == ShowAs.free ? 'TRANSPARENT' : 'OPAQUE'}')
      ..writeln('SUMMARY:${_esc(e.title)}');
    if (e.visibility != EventVisibility.defaultVis) {
      buf.writeln('CLASS:${e.visibility.name.toUpperCase()}');
    }
    // Повторяющаяся серия (FR-E6). RRULE только у мастера, не у экземпляров.
    if (e.recurrenceRule != null && e.recurrenceId == null) {
      buf.writeln('RRULE:${e.recurrenceRule}');
    }
    if (e.location != null) buf.writeln('LOCATION:${_esc(e.location!)}');
    // Yandex Calendar consumes this CalDAV extension, creates Telemost and
    // returns its URL in X-TELEMOST-CONFERENCE and DESCRIPTION. The already
    // configured Yandex account is enough; no separate Telemost OAuth token.
    final conference = e.conference;
    if (conference?.type == ConferenceType.telemost &&
        conference?.accountId == account.id &&
        isYandexCalDavAccount(account)) {
      buf.writeln('X-TELEMOST-REQUIRED:TRUE');
    }
    // Кросс-аккаунтная конференция (Teams/Meet/Zoom/Telemost) встраивается в
    // описание. Для pending Telemost на Yandex ссылку добавит сервер.
    final description = descriptionWithConference(e.description, e.conference);
    if (description != null) buf.writeln('DESCRIPTION:${_esc(description)}');
    // Yandex принимает участников только с ORGANIZER и полными параметрами ATTENDEE.
    if (e.attendees.isNotEmpty) {
      buf.writeln(
        'ORGANIZER:mailto:${e.attendees.where((a) => a.isOrganizer).firstOrNull?.email ?? account.email}',
      );
      for (final a in e.attendees) {
        final cn = a.displayName != null ? ';CN=${_esc(a.displayName!)}' : '';
        if (a.isResource) {
          // Переговорка: ресурс-участник, комната сама подтверждает бронь.
          buf.writeln(
            'ATTENDEE;ROLE=NON-PARTICIPANT;CUTYPE=ROOM;PARTSTAT=${_partstatIcs(a.response)};RSVP=FALSE$cn:mailto:${a.email}',
          );
        } else {
          buf.writeln(
            'ATTENDEE;ROLE=REQ-PARTICIPANT;CUTYPE=INDIVIDUAL;PARTSTAT=${_partstatIcs(a.response)};RSVP=TRUE$cn:mailto:${a.email}',
          );
        }
      }
    }
    buf.write('END:VEVENT');
    return buf.toString();
  }

  static String _esc(String s) => s
      .replaceAll('\\', '\\\\')
      .replaceAll('\n', r'\n')
      .replaceAll(',', r'\,')
      .replaceAll(';', r'\;');

  static String _z(DateTime d) =>
      '${d.toUtc().toIso8601String().replaceAll(RegExp(r'[-:]'), '').split('.').first}Z';

  static int _parseColor(String? hex) {
    if (hex == null || !hex.startsWith('#')) return 0xFF7E57C2;
    var h = hex.substring(1);
    if (h.length == 8) {
      h = h.substring(6) + h.substring(0, 6); // RRGGBBAA→AARRGGBB? нет
    }
    if (h.length >= 6) {
      final rgb = int.tryParse(h.substring(0, 6), radix: 16);
      if (rgb != null) return 0xFF000000 | rgb;
    }
    return 0xFF7E57C2;
  }
}
