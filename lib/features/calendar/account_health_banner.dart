import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../app/providers.dart';
import '../../app/sync_health.dart';
import '../../domain/models/account.dart';
import '../../domain/models/enums.dart';
import '../../l10n/app_localizations.dart';

/// Жирная плашка сверху, если какой-то отображаемый аккаунт **отвалился**
/// (после 3 попыток синка) или **нет сети** — критично, чтобы пользователь
/// не принял устаревшие/пустые данные за актуальные.
class AccountHealthBanner extends ConsumerWidget {
  const AccountHealthBanner({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = L10n.of(context);
    final accountsAsync = ref.watch(accountsStreamProvider);
    final accounts = accountsAsync.value ?? const <Account>[];
    final issues = ref.watch(syncIssuesProvider);
    final unhealthy = accounts.where((a) => !a.incomingHealthy).toList();
    final failedWrites = accounts.where(
      (a) => a.status == AccountStatus.pushError,
    );
    if (unhealthy.isEmpty && issues.isEmpty && failedWrites.isEmpty) {
      return const SizedBox.shrink();
    }

    final summary = [
      if (issues.any((i) => i.itemId != null))
        l10n.calPendingCount(issues.where((i) => i.itemId != null).length)
      else if (failedWrites.isNotEmpty)
        l10n.healthUnsent,
      if (unhealthy.isNotEmpty)
        l10n.uiNotUpdated(unhealthy.map((a) => _line(a, l10n)).join(', ')),
      if (issues.any((i) => i.itemId == null)) l10n.healthStale,
    ].join(' · ');
    final details = issues.isNotEmpty || failedWrites.isNotEmpty;

    final offline = unhealthy.any((a) => a.status == AccountStatus.offline);
    final color = offline ? const Color(0xFFB26A00) : const Color(0xFFB00020);

    return Material(
      color: color,
      child: InkWell(
        onTap: () =>
            details ? _showIssues(context) : ref.read(syncTriggerProvider)(),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 3, 6, 3),
          child: Row(
            children: [
              Icon(
                offline ? Icons.cloud_off : Icons.error_outline,
                color: Colors.white,
                size: 15,
              ),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  summary,
                  style: const TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.w600,
                    fontSize: 12,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (details)
                const Icon(Icons.chevron_right, color: Colors.white)
              else
                InkWell(
                  onTap: () => ref.read(syncTriggerProvider)(),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 3,
                    ),
                    child: Text(
                      l10n.uiRetry,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _showIssues(BuildContext context) => showModalBottomSheet<void>(
    context: context,
    useSafeArea: true,
    showDragHandle: true,
    builder: (_) => const _SyncIssues(),
  );

  /// Короткая метка: «Имя (причина)» — без времени, чтобы плашка была узкой.
  String _line(Account a, L10n l10n) {
    final what = switch (a.status) {
      AccountStatus.offline => l10n.uiReasonOffline,
      AccountStatus.authError => l10n.uiReasonAuthError,
      AccountStatus.needsReconnect => l10n.uiReasonNeedsReconnect,
      _ => l10n.uiReasonFailure,
    };
    return '${a.displayName} ($what)';
  }
}

class _SyncIssues extends ConsumerWidget {
  const _SyncIssues();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = L10n.of(context);
    final issues = ref.watch(syncIssuesProvider);
    final accounts =
        ref.watch(accountsStreamProvider).value ?? const <Account>[];
    final when = DateFormat.yMd(
      Localizations.localeOf(context).toString(),
    ).add_Hm();
    return SafeArea(
      child: ListView(
        shrinkWrap: true,
        children: [
          ListTile(
            title: Text(
              l.healthCheck,
              style: Theme.of(context).textTheme.titleLarge,
            ),
          ),
          for (final issue in issues)
            ListTile(
              leading: Icon(
                issue.itemId == null
                    ? Icons.cloud_off
                    : Icons.cloud_upload_outlined,
              ),
              title: Text(
                [
                  issue.account,
                  switch (issue.operation) {
                    'rsvp' => l.healthReply,
                    'create' => l.edNewEvent,
                    'update' => l.edEditEvent,
                    'delete' => l.detDelete,
                    'stale' => l.healthStale,
                    'auth' => l.accStatusNeedsReconnect,
                    _ => l.healthUnsent,
                  },
                ].join(' · '),
              ),
              subtitle: SelectableText(
                [
                  if (issue.title?.isNotEmpty == true) issue.title!,
                  [
                    when.format(issue.since.toLocal()),
                    if (issue.itemId != null)
                      '${l.healthAttempts}: ${issue.retries}',
                    if (issue.httpStatus != null) 'HTTP ${issue.httpStatus}',
                  ].join(' · '),
                  if (issue.missing) l.healthMissing,
                ].join('\n'),
              ),
            ),
          for (final a in accounts)
            if (!a.incomingHealthy ||
                (a.status == AccountStatus.pushError &&
                    !issues.any(
                      (i) => i.itemId != null && i.accountId == a.id,
                    )))
              ListTile(
                title: Text(a.displayName),
                subtitle: Text(
                  a.incomingHealthy
                      ? l.healthUnsent
                      : l.uiNotUpdated(a.displayName),
                ),
              ),
          if (issues.isEmpty && accounts.every((a) => a.isHealthy))
            ListTile(title: Text(l.calSynced)),
        ],
      ),
    );
  }
}
