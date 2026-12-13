import 'dart:async';
import 'dart:isolate';
import 'dart:ui';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'package:timezone/data/latest.dart' as tzdata;

import 'app/accounts_config.dart';
import 'app/providers.dart';
import 'app/sync_health.dart';
import 'app/version.dart';
import 'data/secure/data_dir.dart';
import 'data/secure/secret_store.dart';
import 'data/secure/secret_store_mobile.dart';
import 'domain/models/account.dart';
import 'features/notifications/notification_sync.dart';
import 'features/widget/agenda_widget_service.dart';
import 'services/diag_log.dart';
import 'sync/predictive_wake.dart';

/// Сколько фоновая задача ждёт: Android даёт ей 10 минут.
const _budget = Duration(minutes: 8);

/// Точка входа фоновой задачи Android (см. BackgroundSyncWorker.kt).
///
/// Запускается в отдельном движке без интерфейса. Если приложение в этом же
/// процессе живо, синхронизацию делает оно: у него открыта база и собран
/// движок синка. Если процесс подняли с нуля — синхронизируем сами.
Future<void> runBackgroundSyncEntrypoint() async {
  WidgetsFlutterBinding.ensureInitialized();
  DartPluginRegistrant.ensureInitialized();
  const channel = MethodChannel('ru.apsolutions.calenfi/background');
  var ok = false;
  try {
    if (!await _askLiveApp()) await _syncHeadless();
    ok = true;
  } on Object catch (e, st) {
    DiagLog.instance.error('bg', 'фоновая синхронизация не удалась', e, st);
  } finally {
    await channel.invokeMethod<void>('done', {'ok': ok});
  }
}

/// Просит живое приложение синхронизироваться. false — приложения нет.
Future<bool> _askLiveApp() async {
  final ui = IsolateNameServer.lookupPortByName(kUiSyncPortName);
  if (ui == null) return false;
  final reply = ReceivePort();
  final answers = StreamIterator<dynamic>(reply);
  try {
    ui.send(reply.sendPort);
    // Порт мог остаться от уже закрытого приложения: живое отвечает сразу.
    final acked = await answers.moveNext().timeout(
      const Duration(seconds: 5),
      onTimeout: () => false,
    );
    if (!acked || answers.current != 'ack') {
      IsolateNameServer.removePortNameMapping(kUiSyncPortName);
      return false;
    }
    if (!await answers.moveNext().timeout(_budget) || answers.current != 'done') {
      throw StateError('UI background refresh did not finish successfully');
    }
    return true;
  } finally {
    reply.close();
  }
}

Future<void> _syncHeadless() async {
  calenfiDataDir = (await getApplicationSupportDirectory()).path;
  DiagLog.instance.echo = true;
  DiagLog.instance.attachFile('${configDir()}/calenfi.log');
  DiagLog.instance.add('bg', 'фоновая синхронизация $kAppVersion: старт');
  backgroundJobActive = true;
  SecretStore.backend = const MobileSecureStorageBackend();
  await SecretStore.instance.warmUp();
  tzdata.initializeTimeZones();

  final container = ProviderContainer();
  try {
    final int synced;
    try {
      synced = await syncDueAccounts(container).timeout(_budget);
    } finally {
      await checkSyncHealth(container.read(healthRepositoryProvider));
    }
    await pushAgendaWidgetOnce(container);
    await rescheduleNotificationsOnce(container);
    DiagLog.instance.add('bg', 'готово, запрошено обновлений: $synced');
  } finally {
    container.dispose();
  }
}

/// Синхронизирует аккаунты, у которых истёк их интервал, и ждёт, пока все
/// проходы действительно закончатся. Возвращает число запущенных проходов.
Future<int> syncDueAccounts(ProviderContainer container) async {
  final repo = container.read(accountRepositoryProvider);
  final known = (await repo.allAccounts()).map((a) => a.id).toSet();
  for (final a in loadConfiguredAccounts()) {
    if (!known.contains(a.id)) await repo.upsertAccount(a);
  }
  final engine = container.read(syncEngineProvider);
  final now = DateTime.now().toUtc();
  final usage = container.read(syncUsageRepositoryProvider);
  final plan = await usage.plan(now);
  final latest = await usage.latestSuccessful();
  var started = 0;
  final all = await repo.allAccounts();
  for (final Account a in all) {
    final interval = a.refresh.effectiveInterval;
    if (interval == Duration.zero) continue; // ручной режим
    final last = a.lastSyncUtc;
    if (plan.needsRefresh(
      now: now,
      lastStarted: latest[a.id]?.started,
      lastFinished: last,
      normalInterval: interval,
    )) {
      started++;
      unawaited(engine.syncAccount(a, automatic: true));
    }
  }
  await engine.whenIdle();
  final after = DateTime.now();
  final refreshedPlan = await usage.plan(after.toUtc());
  final refreshedRuns = await usage.latestSuccessful();
  DateTime? next;
  for (final a in await repo.allAccounts()) {
    final candidate = refreshedPlan.nextCheck(
      now: after,
      normalInterval: a.refresh.effectiveInterval,
      lastStarted: refreshedRuns[a.id]?.started,
      lastFinished: a.lastSyncUtc,
    );
    if (candidate != null && (next == null || candidate.isBefore(next))) {
      next = candidate;
    }
  }
  await schedulePredictiveWake(next);
  await container.read(notesSyncProvider).sync();
  return started;
}
