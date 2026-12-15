import '../sync/platform_account_lock.dart';
import 'dart:async';
import 'dart:isolate';
import 'dart:ui';
import 'sync_health.dart';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/local/db/database_provider.dart';
import '../data/providers/calendar/provider_registry.dart';
import '../data/local/db/database.dart';
import '../data/repositories/account_repository.dart';
import '../data/repositories/contact_repository.dart';
import '../data/repositories/event_repository.dart';
import '../data/notes/notes_sync.dart';
import '../data/repositories/notes_repository.dart';
import '../domain/models/account.dart';
import '../domain/models/calendar.dart';
import '../domain/models/calendar_event.dart';
import '../services/diag_log.dart';
import '../sync/sync_engine.dart';
import '../sync/predictive_wake.dart';
import '../data/repositories/sync_usage_repository.dart';

final eventRepositoryProvider = Provider<EventRepository>((ref) {
  return EventRepository(ref.watch(databaseProvider));
});

final accountRepositoryProvider = Provider<AccountRepository>((ref) {
  return AccountRepository(ref.watch(databaseProvider));
});

final providerRegistryProvider = Provider<ProviderRegistry>((ref) {
  return ProviderRegistry();
});

/// Имя порта, под которым живое приложение принимает просьбу фоновой задачи
/// Android «синхронизируй просроченное» (см. `lib/background_sync.dart`).
const kUiSyncPortName = 'ru.apsolutions.calenfi.ui-sync';

/// Идёт фоновая задача Android: на её время система выдала приложению сеть,
/// хотя оно не на экране.
bool backgroundJobActive = false;

/// Когда компьютер в последний раз проснулся (см. [periodicSyncProvider]).
DateTime? lastWakeUtc;

/// Сколько после пробуждения сеть может ещё не подняться. Wi-Fi на маке
/// подключается за 10–30 секунд после открытия крышки.
const wakeGrace = Duration(minutes: 2);

/// Можно ли сейчас рассчитывать на сеть. На телефоне приложению в фоне её
/// режут, а сразу после сна компьютера она ещё не поднялась: отказ «хост не
/// найден» в обоих случаях ничего не говорит об аккаунте.
bool networkExpectedAt(DateTime nowUtc) {
  final woke = lastWakeUtc;
  if (woke != null && nowUtc.difference(woke) < wakeGrace) return false;
  final mobile =
      defaultTargetPlatform == TargetPlatform.android ||
      defaultTargetPlatform == TargetPlatform.iOS;
  if (!mobile || backgroundJobActive) return true;
  final state = WidgetsBinding.instance.lifecycleState;
  return state == null ||
      state == AppLifecycleState.resumed ||
      state == AppLifecycleState.inactive;
}

bool _networkExpected() => networkExpectedAt(DateTime.now().toUtc());

/// Разрыв между минутными тиками, после которого считаем, что компьютер спал:
/// во сне таймеры стоят, и после пробуждения тик приходит с опозданием.
const _sleepGap = Duration(minutes: 3);

final syncUsageRepositoryProvider = Provider<SyncUsageRepository>((ref) {
  return SyncUsageRepository(ref.watch(databaseProvider));
});

final meetingNoticeProvider = StateProvider<({CalendarEvent event, bool confirmed})?>((ref) => null);

final syncEngineProvider = Provider<SyncEngine>((ref) {
  final ownership = PlatformAccountLock();
  final notices = ref.watch(meetingNoticeProvider.notifier);
  var disposed = false;
  ref.onDispose(() => disposed = true);
  final engine = SyncEngine(
    onMeetingResult: (event, confirmed) {
      if (!disposed) notices.state = (event: event, confirmed: confirmed);
    },
    registry: ref.watch(providerRegistryProvider),
    accounts: ref.watch(accountRepositoryProvider),
    events: ref.watch(eventRepositoryProvider),
    contacts: ref.watch(contactRepositoryProvider),
    networkExpected: _networkExpected,
    onPassFinished: ref.watch(syncUsageRepositoryProvider).recordRun,
    acquireAccount: ownership.acquire,
    releaseAccount: ownership.release,
  );
  ref.onDispose(engine.dispose);
  return engine;
});

final accountsStreamProvider = StreamProvider<List<Account>>((ref) {
  return ref.watch(accountRepositoryProvider).watchAccounts();
});

final calendarsStreamProvider = StreamProvider<List<Calendar>>((ref) {
  return ref.watch(accountRepositoryProvider).watchCalendars();
});

final notesRepositoryProvider = Provider<NotesRepository>((ref) {
  return NotesRepository(ref.watch(databaseProvider));
});

final notesSyncProvider = Provider<NotesSync>((ref) {
  return NotesSync(
    notes: ref.watch(notesRepositoryProvider),
    accounts: ref.watch(accountRepositoryProvider),
  );
});

/// Через какой Google-аккаунт синхронизируются заметки (null — только здесь).
final notesSyncChannelProvider = FutureProvider<String?>((ref) async {
  ref.watch(accountsStreamProvider);
  return (await ref.watch(notesSyncProvider).channel())?.email;
});

/// Держит заметки в синхроне с другими устройствами: при старте, через
/// несколько секунд после правки, раз в 5 минут и при возврате на экран.
/// Watch'ить в корне App.
final notesSyncLoopProvider = Provider<void>((ref) {
  void run() => ref.read(notesSyncProvider).sync();
  final start = Timer(const Duration(seconds: 5), run);
  final periodic = Timer.periodic(const Duration(minutes: 5), (_) => run());
  Timer? debounce;
  final edits = NotesRepository.localEdits.listen((_) {
    debounce?.cancel();
    debounce = Timer(const Duration(seconds: 3), run);
  });
  final lifecycle = AppLifecycleListener(onResume: run);
  ref.onDispose(() {
    start.cancel();
    periodic.cancel();
    debounce?.cancel();
    edits.cancel();
    lifecycle.dispose();
  });
});

/// Ключи встреч, у которых есть личная заметка (значок на блоке встречи).
final noteKeysProvider = StreamProvider<Set<String>>((ref) {
  return ref.watch(notesRepositoryProvider).watchKeys();
});

final contactRepositoryProvider = Provider<ContactRepository>((ref) {
  return ContactRepository(ref.watch(databaseProvider));
});

/// Справочник контактов (FR-K) для автодополнения участников.
final contactsStreamProvider = StreamProvider<List<ContactRow>>((ref) {
  return ref.watch(contactRepositoryProvider).watchAll();
});

/// Колбэк ручной синхронизации (FR-S3). Кроме отсутствующих ресурсов (404/410)
/// ручной синк сбрасывает счётчики попыток
/// Outbox — задания, «сгоревшие» из-за временной проблемы (протухший пароль),
/// получают новый шанс после её починки. Фоновый синк ретраи не сбрасывает.
final syncTriggerProvider = Provider<Future<void> Function()>((ref) {
  return () async {
    await ref.read(eventRepositoryProvider).resetOutboxRetries();
    await ref.read(syncEngineProvider).syncAll();
  };
});

/// Регулярная автосинхронизация по индивидуальному расписанию каждого аккаунта
/// (FR-A10/FR-S2). Тикаем раз в минуту и синкаем те аккаунты, у которых истёк
/// их интервал (`RefreshPolicy.effectiveInterval`; `manual` → не автосинкается).
/// Watch'ить в корне App. Без неё календарь обновлялся только при старте/кнопке.
final periodicSyncProvider = Provider<void>((ref) {
  var disposed = false;
  Timer? predictionTimer;
  Future<void> syncDue({bool opening = false}) async {
    // Движок и репозиторий читаем на каждом тике, а не один раз при создании.
    // Переподключение аккаунта пересоздаёт реестр провайдеров и движок; если
    // держать здесь прежний движок, фоновый синк продолжит ходить со старыми
    // учётными данными (пустыми или отозванными) и через несколько минут
    // после успешного входа снова пометит аккаунт «нужно переподключение» —
    // и так до перезапуска приложения.
    final engine = ref.read(syncEngineProvider);
    final repo = ref.read(syncUsageRepositoryProvider);
    final all = await ref.read(accountRepositoryProvider).allAccounts();
    if (disposed) return;
    final now = DateTime.now();
    if (opening) await repo.recordOpening(now, all);
    final plan = await repo.plan(now.toUtc());
    final latest = await repo.latestSuccessful();
    if (disposed) return;
    if (opening) {
      final meetingOffset = plan.meetingOpeningOffset;
      final meetingOffsetLabel = meetingOffset == null
          ? 'только начало встречи'
          : meetingOffset == Duration.zero
          ? 'к началу встречи'
          : '${meetingOffset.inMinutes} мин до начала';
      DiagLog.instance.add(
        'sync-plan',
        'открытий: ${plan.sampleCount}; покрытие модели: ${(plan.modelCoverage * 100).toStringAsFixed(1)}%; '
            'фактически свежих ≤2 мин: ${plan.observedFreshFraction == null ? "нет данных" : "${(plan.observedFreshFraction! * 100).toStringAsFixed(1)}%"}; '
            'время синка p95: ${plan.lead.inSeconds} с; '
            'будущих встреч: ${plan.upcomingMeetingCount}; '
            'открытий около встреч: ${plan.meetingSampleCount} за ${plan.meetingDayCount} дн.; '
            'типичный сдвиг: $meetingOffsetLabel',
      );
    }
    final foreground =
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
    for (final a in all) {
      if (plan.needsRefresh(
        now: now.toUtc(),
        lastStarted: latest[a.id]?.started,
        lastFinished: a.lastSyncUtc,
        normalInterval: a.refresh.effectiveInterval,
        opening: opening,
        foreground: foreground,
      )) {
        unawaited(engine.syncAccount(a, automatic: true));
      }
    }
    DateTime? next;
    for (final a in all) {
      final candidate = plan.nextCheck(
        now: now,
        normalInterval: a.refresh.effectiveInterval,
        lastStarted: latest[a.id]?.started,
        lastFinished: a.lastSyncUtc,
      );
      if (candidate != null && (next == null || candidate.isBefore(next))) {
        next = candidate;
      }
    }
    predictionTimer?.cancel();
    if (next != null) {
      predictionTimer = Timer(next.difference(now), () => syncDue());
    }
    await schedulePredictiveWake(next);
  }

  // Тик после сна запускал синк, пока сеть ещё не поднялась, и аккаунты
  // на полминуты получали «нет сети». Замечаем сон по опозданию тика.
  var lastTick = DateTime.now().toUtc();
  final timer = Timer.periodic(const Duration(minutes: 1), (_) {
    final now = DateTime.now().toUtc();
    if (now.difference(lastTick) > _sleepGap) {
      lastWakeUtc = now;
      DiagLog.instance.add(
        'app',
        'пробуждение после сна (${now.difference(lastTick).inMinutes} мин): '
            'сетевые сбои ${wakeGrace.inMinutes} мин не показываю',
      );
    }
    lastTick = now;
    syncDue();
  });
  // Android в энергосбережении отрезает сеть фоновым приложениям: фоновые
  // попытки падают, и аккаунт висит «нет сети» со старыми встречами. При
  // возврате на экран досинкиваем просроченное сразу, не ждём минутного тика.
  // Короткая пауза — система снимает сетевой запрет чуть позже onResume.
  Timer? resumeDelay;
  final lifecycle = AppLifecycleListener(
    onStateChange: (state) =>
        DiagLog.instance.add('app', 'состояние: ${state.name}'),
    onResume: () {
      resumeDelay?.cancel();
      resumeDelay = Timer(
        const Duration(seconds: 2),
        () => syncDue(opening: true),
      );
    },
  );
  final initialOpening = Timer(Duration.zero, () => syncDue(opening: true));
  // Фоновая задача Android будит процесс раз в 15 минут и просит живое
  // приложение синхронизироваться: у него уже открыта база и собран движок.
  final jobs = ReceivePort();
  IsolateNameServer.removePortNameMapping(kUiSyncPortName);
  IsolateNameServer.registerPortWithName(jobs.sendPort, kUiSyncPortName);
  jobs.listen((message) async {
    if (message is! SendPort) return;
    message.send('ack');
    backgroundJobActive = true;
    DiagLog.instance.add('bg', 'фоновая задача: синхронизирую просроченное');
    try {
      await syncDue();
      await ref.read(syncEngineProvider).whenIdle();
      await checkSyncHealth(ref.read(healthRepositoryProvider));
      await ref.read(notesSyncProvider).sync();
      DiagLog.instance.add('bg', 'фоновая задача: готово');
      message.send('done');
    } on Object catch (e, st) {
      DiagLog.instance.error('bg', 'фоновая задача не удалась', e, st);
      message.send('failed');
    } finally {
      backgroundJobActive = false;
    }
  });

  ref.onDispose(() {
    disposed = true;
    timer.cancel();
    initialOpening.cancel();
    predictionTimer?.cancel();
    resumeDelay?.cancel();
    lifecycle.dispose();
    IsolateNameServer.removePortNameMapping(kUiSyncPortName);
    jobs.close();
  });
});
