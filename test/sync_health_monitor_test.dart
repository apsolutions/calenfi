import 'package:calenfi/app/providers.dart';
import 'package:calenfi/app/sync_health.dart';
import 'package:calenfi/data/local/db/database.dart' show AppDatabase;
import 'package:calenfi/data/repositories/account_repository.dart';
import 'package:calenfi/data/repositories/event_repository.dart';
import 'package:calenfi/data/repositories/sync_health_repository.dart';
import 'package:calenfi/data/repositories/sync_usage_repository.dart';
import 'package:calenfi/domain/models/account.dart';
import 'package:calenfi/domain/models/enums.dart';
import 'package:calenfi/domain/models/refresh_policy.dart';
import 'package:calenfi/features/calendar/account_health_banner.dart';
import 'package:calenfi/l10n/app_localizations.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const account = Account(
    id: 'a',
    displayName: 'Work',
    email: 'me@example.org',
    provider: ProviderType.caldav,
  );
  final now = DateTime.utc(2026, 12, 14, 8);
  late AppDatabase db;
  late SyncHealthRepository health;
  late AccountRepository accounts;
  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
    health = SyncHealthRepository(db);
    accounts = AccountRepository(db);
    await accounts.upsertAccount(account);
  });
  tearDown(() => db.close());

  test(
    'outbox timeout, HTTP diagnosis, cross-engine dedup and resolution',
    () async {
      final events = EventRepository(db);
      final id = await events.enqueue('rsvp', 'event');
      final created = (await events.pendingOutbox()).single.createdAt;
      expect(
        await health.inspect(created.add(const Duration(minutes: 14))),
        isEmpty,
      );
      expect(
        (await health.inspect(
          created.add(const Duration(minutes: 15)),
        )).single.operation,
        'rsvp',
      );
      await events.recordWriteFailure(id, 5, 404);
      final issues = await health.inspect(created);
      expect(issues.single.missing, isTrue);
      expect(issues.single.exhausted, isTrue);
      expect(await health.claim(issues, created), isTrue);
      expect(await SyncHealthRepository(db).claim(issues, created), isFalse);
      expect(
        await health.claim(issues, created.add(const Duration(hours: 23))),
        isFalse,
      );
      expect(
        await health.claim(issues, created.add(const Duration(hours: 24))),
        isTrue,
      );
      await events.removeOutbox(id);
      expect(await events.recentMissingResource(id), isNull);
      expect(await health.inspect(created), isEmpty);
      expect(await health.claim([], created), isTrue);
      expect(await health.claim([], created), isFalse);
    },
  );

  test(
    'stale automatic accounts only; successful pull counts despite failed upload',
    () async {
      final usage = SyncUsageRepository(db);
      final old = now.subtract(const Duration(hours: 2));
      await accounts.recordSyncSuccess('a', old);
      expect((await health.inspect(now)).single.operation, 'stale');
      await accounts.setRefresh(
        'a',
        const RefreshPolicy(mode: RefreshMode.manual),
      );
      expect(await health.inspect(now), isEmpty);
      await accounts.setRefresh('a', const RefreshPolicy());
      await accounts.recordSyncSuccess('a', now, pushError: 'Outgoing error');
      await usage.recordRun(
        'a',
        now.subtract(const Duration(seconds: 12)),
        now,
        true,
      );
      await usage.recordOpening(now.toLocal(), await accounts.allAccounts());
      expect(
        (await db.customSelect('SELECT fresh FROM sync_openings').getSingle())
            .read<int>('fresh'),
        1,
      );
      expect(await health.inspect(now), isEmpty);
      await accounts.recordSyncFailure(
        'a',
        AccountStatus.syncError,
        'Pull failed',
      );
      expect((await accounts.allAccounts()).single.incomingHealthy, isFalse);
    },
  );

  testWidgets('outgoing problem is not a failed calendar download', (
    tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          accountsStreamProvider.overrideWith(
            (ref) => Stream.value([
              account.copyWith(status: AccountStatus.pushError),
            ]),
          ),
          syncIssuesProvider.overrideWith(
            (ref) => [
              SyncIssue(
                account: 'Work',
                since: now,
                itemId: 7,
                operation: 'rsvp',
                retries: 5,
                title: 'Planning',
                httpStatus: 404,
              ),
            ],
          ),
        ],
        child: const MaterialApp(
          locale: Locale('en'),
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          home: Scaffold(body: AccountHealthBanner()),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('Not sent to cloud'), findsOneWidget);
    await tester.tap(find.byType(AccountHealthBanner));
    await tester.pumpAndSettle();
    expect(find.textContaining('Invitation response'), findsOneWidget);
    expect(find.textContaining('HTTP 404'), findsOneWidget);
  });
}
