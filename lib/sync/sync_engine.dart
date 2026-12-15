import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';

import '../data/providers/calendar/empty_provider.dart';
import '../data/providers/calendar/provider_registry.dart';
import '../data/providers/calendar/token_exception.dart';
import '../data/providers/conference/conference_provisioner.dart';
import '../data/repositories/account_repository.dart';
import '../data/repositories/contact_repository.dart';
import '../data/repositories/event_repository.dart';
import '../domain/models/account.dart';
import '../domain/models/calendar.dart';
import '../domain/models/calendar_event.dart';
import '../domain/models/enums.dart';
import '../domain/providers/calendar_provider.dart';
import '../services/diag_log.dart';

/// Результат синхронизации одного аккаунта.
class AccountSyncReport {
  AccountSyncReport(this.accountId, {this.error, this.outgoingOnly = false});
  final String accountId;
  final Object? error;
  final bool outgoingOnly;
  bool get incomingOk => ok || outgoingOnly;
  bool get ok => error == null;
}

/// Движок синхронизации (docs/architecture.md §7).
///
/// Pull: инкрементальный синк по сохранённому syncState каждого календаря.
/// Push: отправка локальных правок из Outbox. Ошибки изолируются по аккаунту
/// (FR-S7) — падение одного источника не ломает остальные.
class SyncEngine {
  SyncEngine({
    required this.registry,
    required this.accounts,
    required this.events,
    this.contacts,
    ConferenceProvisioner? provisioner,
    this.softLimit = const Duration(seconds: 150),
    this.hardLimit = const Duration(minutes: 15),
    this.networkExpected,
    this.onPassFinished,
    this._onMeetingResult,
    this.acquireAccount,
    this.releaseAccount,
  }) : _provisioner = provisioner ?? ConferenceProvisioner();

  final void Function(CalendarEvent event, bool confirmed)? _onMeetingResult;

  void _reportMeeting(CalendarEvent event, bool confirmed) {
    // Notification delivery is never a reason to retry a successful write.
    if (_onMeetingResult != null) {
      scheduleMicrotask(() => _onMeetingResult(event, confirmed));
    }
  }

  /// Можно ли сейчас рассчитывать на сеть. null — всегда можно.
  ///
  /// На телефоне приложению в фоне система режет сеть: попытка синка падает
  /// с «не удалось найти хост», хотя с аккаунтом и с интернетом всё в порядке.
  /// Такой отказ не должен превращаться в статус «нет сети»: человек открывал
  /// приложение и видел тревожный баннер, пока не пройдёт новый синк.
  final bool Function()? networkExpected;

  final Future<void> Function(
    String accountId,
    DateTime started,
    DateTime finished,
    bool ok,
  )?
  onPassFinished;

  /// Optional process-wide ownership shared by foreground/background engines.
  final Future<void> Function(String accountId)? acquireAccount;
  final Future<void> Function(String accountId)? releaseAccount;

  final ProviderRegistry registry;
  final AccountRepository accounts;
  final EventRepository events;

  /// Справочник контактов — автопополняется участниками синкнутых встреч (FR-K),
  /// чтобы они появлялись в автодополнении при создании события. Опционально
  /// (в CLI не задаётся).
  final ContactRepository? contacts;

  /// Развязка провижининга видеовстреч (Teams/Meet/Zoom/Telemost) от календаря.
  final ConferenceProvisioner _provisioner;

  /// Число аккаунтов, синхронизирующихся прямо сейчас (>0 → индикатор «идёт
  /// синхронизация»). Через Stream (не ValueNotifier), чтобы движок не тянул
  /// Flutter и работал в чистом Dart-CLI.
  int _active = 0;
  final _activeCtrl = StreamController<int>.broadcast();
  Stream<int> get activeStream => _activeCtrl.stream;
  int get activeCount => _active;
  void _setActive(int delta) {
    _active += delta;
    if (!_activeCtrl.isClosed) _activeCtrl.add(_active);
  }

  /// Освободить ресурсы (закрыть Stream). Нужно в одноразовых сценариях (CLI/
  /// тесты), иначе незакрытый StreamController держит изолят живым.
  void dispose() {
    if (!_activeCtrl.isClosed) _activeCtrl.close();
  }

  /// Аккаунты, чей список календарей уже перечитан в этой сессии (чтобы не
  /// дёргать listCalendars на каждом периодическом синке, но подхватить новые
  /// календари хотя бы раз за запуск).
  final Set<String> _calsRefreshed = {};

  /// Полный синк уже идёт? Повторные вызовы (напр. многократный refresh)
  /// присоединяются к нему, а не запускают ещё один параллельно.
  Future<List<AccountSyncReport>>? _inFlight;

  /// Синхронизировать все аккаунты. Возвращает отчёты (для UI-статусов).
  /// Идемпотентно: если синк уже идёт — возвращаем его же будущее.
  Future<List<AccountSyncReport>> syncAll() {
    // A manual apply-all may have enqueued edits after an active pass took
    // its snapshot. Coalesce requests into one subsequent pass per account.
    _rerunRequested.addAll(_accountInFlight.keys);
    return _inFlight ??= _runSyncAll().whenComplete(() => _inFlight = null);
  }

  Future<List<AccountSyncReport>> _runSyncAll() async {
    final all = await accounts.allAccounts();
    final reports = <AccountSyncReport>[];
    for (final acc in all) {
      reports.add(await syncAccount(acc));
    }
    return reports;
  }

  /// Синхронизировать один аккаунт по id (мгновенный пуш изменения именно его
  /// календаря). Тихо игнорирует неизвестный id.
  Future<void> syncAccountById(String accountId) async {
    final all = await accounts.allAccounts();
    for (final acc in all) {
      if (acc.id == accountId) {
        if (_accountInFlight.containsKey(acc.id)) _rerunRequested.add(acc.id);
        await syncAccount(acc);
        return;
      }
    }
  }

  /// Dispatch only newly queued blocks. Never wait for another account
  /// while holding a provider lock, or spin on an earlier failed operation.
  Future<void> flushBusyBlocks({int after = 0}) async {
    final targets = <String>{};
    for (final item in await events.pendingOutbox()) {
      if (item.id <= after || item.retryCount != 0 ||
          !item.payloadJson.contains('"busyBlock":true')) {
        continue;
      }
      if (jsonDecode(item.payloadJson)['busyBlock'] != true) continue;
      final e = await events.getByReference(item.eventId);
      if (e != null) targets.add(e.source.accountId);
    }
    if (targets.isEmpty) return;
    for (final account in await accounts.allAccounts()) {
      if (!targets.contains(account.id)) continue;
      if (_accountInFlight.containsKey(account.id)) _rerunRequested.add(account.id);
      unawaited(syncAccount(account));
    }
  }

  /// Проходы синхронизации, идущие прямо сейчас, по одному на аккаунт. Пока
  /// проход не закончился по-настоящему, новый для того же аккаунта не
  /// запускается: ручной refresh и минутный тик присоединяются к идущему.
  final Map<String, Future<AccountSyncReport>> _accountInFlight = {};
  final Set<String> _rerunRequested = {};

  // An explicit guest invitation may notify real people. Serialize it with
  // sync, but never put a refused or ambiguous invitation on automatic retry.
  final _inviting = <String, Completer<void>>{};

  Future<CalendarEvent> addGuests(
    Account account,
    CalendarEvent event,
    Set<String> emails,
  ) async {
    final id = account.id;
    while (_accountInFlight.containsKey(id)) {
      await _accountInFlight[id];
    }
    if (_inviting.containsKey(id)) throw StateError('Invitation in progress');
    final done = _inviting[id] = Completer<void>();
    var acquired = false;
    try {
      await acquireAccount?.call(id);
      acquired = true;
      final current = await events.getById(event.id);
      if (current == null || current.isCancelled ||
          current.source.accountId != id ||
          current.calendarId != event.calendarId ||
          current.source.providerEventId != event.source.providerEventId ||
          (await events.watchWriteState(event.id).first)?.dirty != false) {
        throw StateError('Invitation is no longer available for editing');
      }
      final calendars = await accounts.calendarsOf(id);
      if (!calendars.any((c) => c.id == event.calendarId && !c.readOnly)) {
        throw UnsupportedError('Calendar is not writable');
      }
      final provider = registry.forAccount(account);
      if (provider is! GuestInvitationWriter) {
        throw UnsupportedError('Guest invitations unavailable');
      }
      final saved = await (provider as GuestInvitationWriter)
          .addGuests(account, event, emails);
      await events.applyGuestList(current, saved);
      return saved;
    } finally {
      try {
        if (acquired) await releaseAccount?.call(id);
      } finally {
        _inviting.remove(id);
        done.complete();
      }
    }
  }

  /// Сколько вызывающий ждёт проход. Дольше — получает отчёт «ещё идёт», а
  /// проход продолжается в фоне (иначе один медленный аккаунт держал бы
  /// `syncAll` и остальные аккаунты).
  final Duration softLimit;

  /// После этого срока аккаунт получает статус ошибки. Владение проходом
  /// сохраняется до фактического завершения сетевых запросов.
  final Duration hardLimit;

  /// Синхронизация аккаунта с учётом «идёт синхронизация» (для индикатора в
  /// UI) и защитой от параллельных проходов одного аккаунта.
  ///
  /// Раньше лимит в 150 секунд снимал защиту, хотя сам проход продолжал
  /// работать: каждую минуту к нему добавлялся ещё один, они делили сеть и
  /// замедляли друг друга, а аккаунт показывал «превышен лимит времени», пока
  /// какой-нибудь из них не доходил до конца.
  Future<AccountSyncReport> syncAccount(Account acc, {bool automatic = false}) {
    final pass = _accountInFlight[acc.id] ??= _runPass(acc, automatic: automatic);
    return pass.timeout(
      softLimit,
      onTimeout: () {
        DiagLog.instance.add(
          'sync',
          '${acc.id}: идёт дольше ${softLimit.inSeconds} с, '
              'продолжается в фоне',
        );
        return AccountSyncReport(acc.id, error: 'still running');
      },
    );
  }

  /// Завершается, когда не осталось ни одного идущего прохода. Нужна фоновой
  /// задаче: движок без интерфейса нельзя гасить, пока синк не дописал базу.
  Future<void> whenIdle() async {
    while (_accountInFlight.isNotEmpty || _inviting.isNotEmpty) {
      await Future.wait([
        ..._accountInFlight.values,
        for (final invite in _inviting.values) invite.future,
      ]);
    }
  }

  Future<AccountSyncReport> _runPass(Account acc, {required bool automatic}) async {
    _setActive(1);
    var acquired = false;
    try {
      final invitation = _inviting[acc.id];
      if (invitation != null) await invitation.future;
      await acquireAccount?.call(acc.id);
      acquired = true;
      if (automatic && acquireAccount != null) {
        // The other engine may have serviced this deadline while we waited.
        final current = (await accounts.allAccounts()).where((a) => a.id == acc.id).firstOrNull;
        if (!_rerunRequested.contains(acc.id) && current?.incomingHealthy == true &&
            current!.lastSyncUtc != null &&
            (acc.lastSyncUtc == null || current.lastSyncUtc!.isAfter(acc.lastSyncUtc!))) {
          return AccountSyncReport(acc.id);
        }
      }
      AccountSyncReport report;
      do {
        _rerunRequested.remove(acc.id);
        final passStarted = DateTime.now().toUtc();
        final work = _syncAccount(acc);
        report = await work.timeout(
          hardLimit,
          onTimeout: () async {
            await accounts.recordSyncFailure(
              acc.id,
              AccountStatus.syncError,
              'Синхронизация превысила лимит времени',
            );
            // Future.timeout does NOT cancel network or DB work. Keep ownership
            // until it actually settles, or a retry can duplicate writes.
            return await work;
          },
        );
        try {
          await onPassFinished?.call(
            acc.id,
            passStarted,
            DateTime.now().toUtc(),
            report.incomingOk,
          );
        } catch (e) {
          DiagLog.instance.add(
            'sync',
            'Не удалось сохранить длительность синка: $e',
          );
        }
      } while (_rerunRequested.contains(acc.id));
      return report;
    } catch (e) {
      await accounts.recordSyncFailure(
        acc.id,
        AccountStatus.syncError,
        'Не удалось завершить синхронизацию: $e',
      );
      return AccountSyncReport(acc.id, error: e);
    } finally {
      try {
        if (acquired) await releaseAccount?.call(acc.id);
      } finally {
        _setActive(-1);
        _accountInFlight.remove(acc.id);
      }
    }
  }

  /// Синхронизация одного аккаунта с **3 попытками** перед вердиктом «упал»
  /// (критично: не гасим календарь по разовому сбою — FR-A6/надёжность).
  Future<AccountSyncReport> _syncAccount(Account acc) async {
    final provider = registry.forAccount(acc);

    // Нет провайдера/кредов (напр. на телефоне без on-device авторизации) —
    // НЕ делаем вид, что синхронизировано: помечаем «не подключён», чтобы
    // пользователь видел реальный статус, а не устаревшие данные (FR-A6).
    if (provider is EmptyProvider) {
      DiagLog.instance.add(
        'sync',
        '${acc.id} (${acc.provider.name}): в хранилище секретов нет учётных '
            'данных для ${acc.email}, нужен вход',
      );
      await accounts.recordSyncFailure(
        acc.id,
        AccountStatus.needsReconnect,
        'Нет учётных данных на устройстве — аккаунт не синхронизируется',
      );
      return AccountSyncReport(acc.id, error: 'not connected');
    }

    Object? lastErr;
    StackTrace? lastStack;
    final started = DateTime.now();

    for (var attempt = 1; attempt <= 3; attempt++) {
      try {
        // 1) убедиться, что календари известны. Перечитываем список при первом
        // синке аккаунта в сессии (и если пусто) — иначе новый календарь в
        // облаке не появится, а устаревшие/mock-календари навсегда заблокируют
        // открытие реальных. upsert сохраняет visible/цвета/syncState.
        var cals = await accounts.calendarsOf(acc.id);
        if (cals.isEmpty || !_calsRefreshed.contains(acc.id)) {
          final discovered = await provider.listCalendars(acc);
          if (discovered.isNotEmpty) {
            await accounts.upsertCalendars(discovered);
            _calsRefreshed.add(acc.id);
            cals = await accounts.calendarsOf(acc.id);
          }
        }

        // 2) push сначала — чтобы не перетереть локальные правки приходящим pull.
        // Возвращает текст ошибки, если правка не доехала (не поддержано/лимит),
        // — тогда pull всё равно делаем и сохраняем два разных результата.
        final lastQueued = (await events.pendingOutbox()).lastOrNull?.id ?? 0;
        final pushError = await _processOutbox(acc, provider);

        // Перечитываем очередь ПОСЛЕ push: успешные задания уже удалены,
        // rekey обновил eventId, а неуспешные update/delete/rsvp/create должны
        // пережить pull без потери локальной версии.
        final protectedIds = (await events.pendingOutbox())
            .map((item) => item.eventId)
            .toSet();

        // 3) pull по каждому календарю
        for (final cal in cals) {
          await _pullCalendar(acc, provider, cal, protectedIds);
        }

        // 4) подчистить «призраков» — UUID-копии, не удалённые после создания,
        // у которых уже есть серверный двойник (иначе дубль в UI).
        await flushBusyBlocks(after: lastQueued);
        await events.cleanupGhostDuplicates();
        await events.cleanupOrphanSeriesMasters();

        await accounts.recordSyncSuccess(acc.id, DateTime.now().toUtc(), pushError: pushError);
        if (pushError != null) {
          DiagLog.instance.add(
            'sync',
            '${acc.id}: правка не отправлена: $pushError',
          );
          return AccountSyncReport(acc.id, error: pushError, outgoingOnly: true);
        }
        DiagLog.instance.add(
          'sync',
          '${acc.id}: готово за '
              '${DateTime.now().difference(started).inMilliseconds} мс, '
              'календарей ${cals.length}'
              '${attempt > 1 ? ', с попытки $attempt' : ''}',
        );
        return AccountSyncReport(acc.id);
      } catch (e, st) {
        lastErr = e;
        lastStack = st;
        DiagLog.instance.add(
          'sync',
          '${acc.id}: попытка $attempt из 3 не удалась: ${e.runtimeType}: $e',
        );
        if (attempt < 3) {
          await Future<void>.delayed(Duration(milliseconds: 400 * attempt));
        }
      }
    }

    // после 3 неудач — фиксируем статус: переподключение / офлайн / ошибка.
    final status = lastErr is TokenExpiredException
        ? AccountStatus.needsReconnect
        : _isNetwork(lastErr)
        ? AccountStatus.offline
        : AccountStatus.syncError;
    if (status == AccountStatus.offline && !(networkExpected?.call() ?? true)) {
      DiagLog.instance.add(
        'sync',
        '${acc.id}: приложение в фоне, сети нет — статус аккаунта не трогаю '
            '(${lastErr.runtimeType})',
      );
      return AccountSyncReport(acc.id, error: lastErr);
    }
    DiagLog.instance.error(
      'sync',
      '${acc.id} (${acc.provider.name}, ${acc.email}): статус ${status.name}',
      lastErr ?? 'неизвестная ошибка',
      lastStack,
    );
    await accounts.recordSyncFailure(acc.id, status, _describe(lastErr));
    return AccountSyncReport(acc.id, error: lastErr);
  }

  static bool _isNetwork(Object? error) {
    Object? cause = error;

    if (error is DioException) {
      // Dio groups DNS/no-route, refused/reset and TLS failures under
      // connectionError. Only an underlying SocketException with an explicit
      // local-network marker proves that the device itself is offline.
      if (error.type != DioExceptionType.connectionError &&
          error.type != DioExceptionType.unknown) {
        return false;
      }
      cause = error.error;
    }

    if (cause is! SocketException) return false;

    final details = [
      cause.message,
      cause.osError?.message,
    ].whereType<String>().join(' ').toLowerCase();
    const offlineMarkers = [
      'failed host lookup',
      'name or service not known',
      'no such host is known',
      'nodename nor servname provided',
      'no address associated with hostname',
      'temporary failure in name resolution',
      'network is unreachable',
      'network is down',
      'no route to host',
      'unreachable network',
    ];
    return offlineMarkers.any(details.contains);
  }

  static String _describe(Object? e) {
    final s = e.toString();
    return s.length > 200 ? s.substring(0, 200) : s;
  }

  Future<void> _pullCalendar(
    Account acc,
    CalendarProvider provider,
    Calendar cal,
    Set<String> protectedIds,
  ) async {
    final result = await provider.incrementalSync(acc, cal, cal.syncState);
    // Всё применяем ОДНОЙ транзакцией (upsert + tombstone + сверка окна), чтобы
    // события не мигали в UI между отдельными записями. Сверка: [upserts] —
    // полный набор за окно, локальные события в окне, которых больше нет в
    // источнике, удаляем (кроме dirty).
    final window = result.fullWindow;
    await events.applyPull(
      calendarId: cal.id,
      upserts: result.upserts,
      deletedProviderIds: result.deletedIds,
      protectedIds: protectedIds,
      windowStart: window?.startUtc,
      windowEnd: window?.endUtc,
      keepIds: window != null
          ? result.upserts.map((e) => e.id).toSet()
          : const {},
    );
    await accounts.setCalendarSyncState(cal.id, result.newSyncState);
    await _harvestContacts(result.upserts);
  }

  /// Кладёт участников синкнутых встреч в справочник контактов (только новых —
  /// [ContactRepository.addIfAbsent] не затирает существующие). Ресурсы
  /// (переговорки) и записи без валидной почты пропускаем. Ошибки глотаем —
  /// пополнение справочника не должно ронять синк.
  Future<void> _harvestContacts(List<CalendarEvent> upserts) async {
    final cr = contacts;
    if (cr == null || upserts.isEmpty) return;
    final seen = <String>{};
    for (final ev in upserts) {
      for (final a in ev.attendees) {
        if (a.isResource) continue;
        final email = a.email.trim();
        final low = email.toLowerCase();
        if (email.isEmpty || !email.contains('@') || !seen.add(low)) continue;
        final dn = a.displayName?.trim();
        final name = (dn != null && dn.isNotEmpty) ? dn : email;
        try {
          await cr.addIfAbsent(email: email, displayName: name);
        } catch (_) {
          /* пополнение справочника — best-effort */
        }
      }
    }
  }

  /// Лимит автоматических попыток. Ошибка видна уже после первой неудачи.
  static const _maxOutboxRetries = EventRepository.retryLimit;

  /// Проталкивает Outbox своего аккаунта. Возвращает текст ошибки, если хотя бы
  /// одна правка не доехала, иначе null. Неуспех показываем сразу, не ожидая
  /// окончания pull; [_syncAccount] сохраняет этот статус после чтения.
  Future<String?> _processOutbox(Account acc, CalendarProvider provider) async {
    final pending = await events.pendingOutbox();
    // pending — snapshot. Если первый create/update канонизирует id,
    // следующие элементы этого уже загруженного snapshot всё ещё
    // содержат old id. Алиасы дополняют транзакционный retarget в БД.
    final aliases = <String, String>{};
    String resolveEventId(String id) {
      final seen = <String>{};
      var resolved = id;
      while (seen.add(resolved) && aliases.containsKey(resolved)) {
        resolved = aliases[resolved]!;
      }
      return resolved;
    }

    String? failure;
    final blocked = <String>{};
    for (final item in pending) {
      // Another account's pass can rekey rows while this snapshot is waiting.
      // Resolve the durable alias and read the row in one transaction, before
      // deciding whether an operation is orphaned or belongs to this account.
      final current = await events.getByReference(resolveEventId(item.eventId));
      var effectiveEventId = current?.id ?? resolveEventId(item.eventId);
      if (blocked.contains(effectiveEventId)) continue;
      // Задание уже исчерпало попытки — не долбим сервер молча; ошибка уже
      // отражена в статусе аккаунта (см. catch ниже). Ждём ручного действия.
      if (item.retryCount >= _maxOutboxRetries) {
        // Но принадлежность СВОЕМУ аккаунту всё равно проверим для отчёта.
        if (current?.source.accountId == acc.id) {
          // Read-only recovery: a previous PUT may have succeeded even though
          // its confirmation was lost. Never resend an exhausted operation.
          if (item.op == 'rsvp' && provider is InviteResponseVerifier) {
            final missing = await events.recentMissingResource(item.id);
            if (missing != null) {
              failure ??= 'Ответ не подтверждён: HTTP $missing';
              blocked.add(effectiveEventId);
              continue;
            }
            final sent = events.eventForOperation(item, current!);
            final responseIndex = int.tryParse(
              _readInt(item.payloadJson, 'resp') ?? '',
            );
            if (responseIndex != null &&
                responseIndex >= 0 &&
                responseIndex < ResponseStatus.values.length) {
              try {
                await (provider as InviteResponseVerifier).verifyInviteResponse(
                  acc,
                  sent,
                  ResponseStatus.values[responseIndex],
                );
                await events.acknowledgeWrite(item, sent, sent);
                await events.removeOutbox(item.id);
                continue;
              } catch (e) {
                await events.recordWriteFailure(item.id, item.retryCount,
                    e is DioException ? e.response?.statusCode : null);
                failure ??= 'Изменение не отправлено: ${_describe(e)}';
              }
            }
          }
          blocked.add(effectiveEventId);
          failure ??= 'изменение не отправлено (исчерпаны попытки)';
        }
        continue;
      }
      CalendarEvent? pendingMeeting;
      try {
        final event = current == null
            ? null
            : events.eventForOperation(item, current);
        // Пуш только для СВОЕГО аккаунта. Раньше синк другого аккаунта доходил
        // до removeOutbox и СТИРАЛ чужое задание, не отправив его (баг: локально
        // удалено, в облаке осталось). Для create аккаунт определяется по
        // календарю ниже (свой `continue`).
        if (item.op != 'create') {
          if (event == null) {
            await events.removeOutbox(item.id); // сирота — чистим
            continue;
          }
          if (event.source.accountId != acc.id) continue; // чужой — не трогаем
        }
        switch (item.op) {
          case 'create':
            // Defense-in-depth: событие пушит только СВОЙ аккаунт. Раньше guard
            // держался лишь на совпадении calendarId; при коллизии id календарей
            // между провайдерами этого мало — проверяем владельца явно, как в
            // update/delete/rsvp. Так O365 никогда не создаст чужое событие.
            // ВАЖНО: чужое задание именно ПРОПУСКАЕМ (continue) — упади мы вниз
            // switch'а, removeOutbox стёр бы его, не отправив (см. тест
            // cross_account_create_test).
            if (event != null && event.source.accountId != acc.id) continue;
            if (event != null) {
              final cals = await accounts.calendarsOf(acc.id);
              // СТРОГО: создаём только если целевой календарь принадлежит ЭТОМУ
              // аккаунту. Раньше был orElse → cals.first: при синке «не того»
              // аккаунта событие с чужим calendarId создавалось в его первом
              // календаре (guard cal.accountId==acc.id это НЕ ловил, т.к.
              // cals.first — календарь текущего аккаунта) → дубль в чужом
              // календаре (напр. в личном вместо рабочего). Если владельца
              // тут нет — пропускаем, задание обработает нужный аккаунт.
              Calendar? cal;
              for (final c in cals) {
                if (c.id == event.calendarId) {
                  cal = c;
                  break;
                }
              }
              if (cal == null) continue; // не наш календарь — не создаём
              if (event.conference?.isReady == false) pendingMeeting = event;
              // Завести видеовстречу нужной УЗ до создания события (если выбран
              // тип и она ещё «ожидающая»). Кросс-аккаунт → реальная ссылка в теле.
              var ev = event;
              if (ev.conference != null && !ev.conference!.isReady) {
                ev = await _provisioner.ensure(
                  ev,
                  target: acc,
                  allAccounts: await accounts.allAccounts(),
                  events: events,
                  job: item.id,
                );
              }
              final saved = provider is DraftCalendarProvider
                  ? await provider.createEvent(acc, cal, ev, onDraft: (draft) async {
                      await events.rememberDraft(event.id, draft);
                      effectiveEventId = draft.id;
                    })
                  : await provider.createEvent(acc, cal, ev);
              _provisioner.verifyWrite(event, saved);
              await events.acknowledgeWrite(
                item, event.withLocalId(effectiveEventId), saved,
              );
              if (saved.id != event.id) aliases[event.id] = saved.id;
              if (pendingMeeting != null) _reportMeeting(saved, true);
            }
          case 'update':
            if (event != null && event.source.accountId == acc.id) {
              // Область правки повторяющегося события выбирает пользователь;
              // origStart — время вхождения ДО правки, по нему адаптер сдвигает
              // серию ровно на дельту, а не переставляет её на дату вхождения.
              final scope = _readScope(item.payloadJson);
              if (event.conference?.isReady == false) pendingMeeting = event;
              final outgoing = event.conference?.isReady == false
                  ? await _provisioner.ensure(event, target: acc, job: item.id,
                      allAccounts: await accounts.allAccounts(), events: events)
                  : event;
              final updated = await provider.updateEvent(
                acc,
                outgoing,
                scope: scope,
                originalStartUtc: _readEpochUtc(item.payloadJson, 'origStart'),
              );
              _provisioner.verifyWrite(event, updated);
              await events.acknowledgeWrite(item, event, updated);
              if (updated.id != event.id) aliases[event.id] = updated.id;
              if (pendingMeeting != null) _reportMeeting(updated, true);
            }
          case 'delete':
            if (event != null && event.source.accountId == acc.id) {
              final idx = int.tryParse(
                _readInt(item.payloadJson, 'scope') ?? '',
              );
              final scope =
                  (idx != null &&
                      idx >= 0 &&
                      idx < RecurrenceScope.values.length)
                  ? RecurrenceScope.values[idx]
                  : RecurrenceScope.all;
              await provider.deleteEvent(acc, event, scope);
              // Удалить и внешнюю видеовстречу (Zoom standalone) — best-effort.
              await _provisioner.deleteConference(event.conference);
              await events.hardDelete(event.id);
            }
          case 'rsvp':
            if (event != null && event.source.accountId == acc.id) {
              final resp =
                  ResponseStatus.values[int.tryParse(
                        _readInt(item.payloadJson, 'resp') ?? '0',
                      ) ??
                      0];
              await provider.respondToInvite(acc, event, resp);
              await events.acknowledgeWrite(item, event, event);
            }
        }
        if (item.op != 'create' && item.op != 'update' || event == null) {
          await events.removeOutbox(item.id);
        }
      } catch (e) {
        if (pendingMeeting != null && item.retryCount == 0) {
          _reportMeeting(pendingMeeting, false);
        }
        failure ??= 'Изменение не отправлено: ${_describe(e)}';
        await accounts.recordSyncFailure(
          acc.id,
          AccountStatus.syncError,
          failure,
        );
        if (item.op == 'rsvp' && e is UnsupportedError && current != null) {
          await events.rejectUnsupportedReply(
            item,
            events.eventForOperation(item, current),
          );
          // Report the refusal, but never freeze later CRUD behind an operation
          // the server cannot perform. Delivery failures are not UnsupportedError.
          continue;
        }
        blocked.add(effectiveEventId);
        final attempts = item.retryCount + 1;
        // Постоянные ошибки (не поддерживается провайдером) ретраить бессмысленно
        // — сразу «сжигаем» попытки. Временные ошибки оставляем для retry,
        // сохраняя видимый статус ошибки.
        final permanent = e is UnsupportedError || e is UnimplementedError;
        await events.recordWriteFailure(item.id,
            permanent ? _maxOutboxRetries : attempts,
            e is DioException ? e.response?.statusCode : null);
      }
    }
    return failure;
  }

  /// Область правки/удаления из задания Outbox (по умолчанию — одно вхождение:
  /// так безопаснее, случайная правка не заденет всю серию).
  static RecurrenceScope _readScope(String json) {
    final idx = int.tryParse(_readInt(json, 'scope') ?? '');
    return (idx != null && idx >= 0 && idx < RecurrenceScope.values.length)
        ? RecurrenceScope.values[idx]
        : RecurrenceScope.thisOnly;
  }

  static DateTime? _readEpochUtc(String json, String key) {
    final m = RegExp('"$key"\\s*:\\s*(\\d+)').firstMatch(json);
    final ms = m == null ? null : int.tryParse(m.group(1)!);
    return ms == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);
  }

  /// Числовое поле payload или null, если его нет. Раньше отсутствие давало
  /// '0', и delete без `scope` превращался в thisOnly вместо всей серии.
  static String? _readInt(String json, String key) {
    final m = RegExp('"$key"\\s*:\\s*(\\d+)').firstMatch(json);
    return m?.group(1);
  }
}
