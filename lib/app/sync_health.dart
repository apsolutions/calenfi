import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/local/db/database_provider.dart';
import '../data/repositories/sync_health_repository.dart';
import '../services/diag_log.dart';
import '../services/notification_service.dart';

final syncIssuesProvider = StateProvider<List<SyncIssue>>((_) => const []);
final healthRepositoryProvider = Provider(
  (ref) => SyncHealthRepository(ref.watch(databaseProvider)),
);

/// Best effort only: a notification failure must never re-run a calendar write.
Future<void> checkSyncHealth(
  SyncHealthRepository repo, {
  void Function(List<SyncIssue>)? publish,
}) async {
  final now = DateTime.now().toUtc();
  try {
    final issues = await repo.inspect(now);
    publish?.call(issues);
    if (defaultTargetPlatform != TargetPlatform.android) return;
    if (!await repo.claim(issues, now)) return;
    try {
      await NotificationService.instance.syncHealth(
        clear: !issues.any((issue) => issue.needsAlert(now)),
      );
    } catch (_) {
      await repo.release(now);
      rethrow;
    }
  } catch (e) {
    DiagLog.instance.add('health', 'Проверка синхронизации: ${e.runtimeType}');
  }
}

/// React to outgoing changes immediately. A periodic reread also catches
/// ageing items and writes from a different Flutter engine / SQLite connection.
final syncHealthLoopProvider = Provider<void>((ref) {
  final repo = ref.watch(healthRepositoryProvider);
  var disposed = false, running = false, pending = false;
  Future<void> check() async {
    if (running) {
      pending = true;
      return;
    }
    running = true;
    try {
      do {
        pending = false;
        await checkSyncHealth(
          repo,
          publish: (issues) {
            if (!disposed) ref.read(syncIssuesProvider.notifier).state = issues;
          },
        );
      } while (!disposed && pending);
    } finally {
      running = false;
    }
  }

  final changes = repo.changes().listen(
    (_) => check(),
    onError: (Object e) {
      DiagLog.instance.add('health', 'Очередь: ${e.runtimeType}');
    },
  );
  final timer = Timer.periodic(const Duration(minutes: 5), (_) => check());
  final lifecycle = AppLifecycleListener(onResume: check);
  ref.onDispose(() {
    disposed = true;
    changes.cancel();
    timer.cancel();
    lifecycle.dispose();
  });
});
