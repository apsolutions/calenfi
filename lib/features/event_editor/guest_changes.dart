import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../app/providers.dart';
import '../../domain/models/account.dart';
import '../../domain/models/calendar_event.dart';
import '../../domain/providers/yandex_caldav.dart';
import '../../l10n/app_localizations.dart';
import '../../services/diag_log.dart';

bool needsRole(CalendarEvent? event) =>
    event != null && event.attendees.any((a) => a.isOrganizer);

Account? guestAccount(WidgetRef ref, CalendarEvent? event) {
  if (event == null || !needsRole(event)) return null;
  final accounts = ref.watch(accountsStreamProvider).valueOrNull;
  return accounts
      ?.where((a) => yandexGuestOrganizer(a, event) != null)
      .firstOrNull;
}

/// Never fall through to a full PUT while the account is still loading.
Future<Account?> resolveEditorAccount(
  WidgetRef ref,
  CalendarEvent event,
) async {
  if (!needsRole(event)) return null;
  final accounts = await ref.read(accountsStreamProvider.future);
  return accounts.where((a) => a.id == event.source.accountId).firstOrNull;
}

Future<bool> interceptGuestEdit(
  BuildContext context,
  WidgetRef ref,
  CalendarEvent before,
  CalendarEvent after,
) async {
  if (!needsRole(before)) return false;
  final owner = await resolveEditorAccount(ref, before);
  if (!context.mounted || owner == null) return true;
  if (yandexGuestOrganizer(owner, before) == null) return false;
  await reviewGuestChanges(context, owner, GuestChanges(before, after));
  return true;
}

/// Only explicit changes belong in a request. Never serialize the meeting
/// description, attachments, personal notes or the original attendee list.
class GuestChanges {
  GuestChanges(this.original, this.proposed);

  final CalendarEvent original;
  final CalendarEvent proposed;

  static Set<String> _people(CalendarEvent event) => {
    for (final a in event.people) a.email.trim().toLowerCase(),
  };

  Set<String> get added => _people(proposed).difference(_people(original));
  Set<String> get removed => _people(original).difference(_people(proposed));

  bool get rescheduled =>
      !original.startUtc.isAtSameMomentAs(proposed.startUtc) ||
      !original.endUtc.isAtSameMomentAs(proposed.endUtc) ||
      original.allDay != proposed.allDay;

  bool get locationChanged =>
      (original.location ?? '').trim() != (proposed.location ?? '').trim();

  bool get otherChanges =>
      original.title != proposed.title ||
      locationChanged ||
      rescheduled ||
      removed.isNotEmpty;

  bool get changed => otherChanges || added.isNotEmpty;

  String request(L10n l, Set<String> remaining) {
    String when(CalendarEvent e) {
      final date = DateFormat.yMMMd(l.localeName);
      final time = DateFormat.Hm(l.localeName);
      final start = e.startUtc.toLocal();
      final end = e.endUtc.toLocal();
      if (e.allDay) return '${date.format(start)} · ${l.edAllDay}';
      return '${date.format(start)} ${time.format(start)} – '
          '${DateUtils.isSameDay(start, end) ? '' : '${date.format(end)} '}'
          '${time.format(end)} ${start.timeZoneName}';
    }

    return [
      l.guestRequestIntro,
      '${original.title} · ${when(original)}',
      '',
      if (original.title != proposed.title)
        '${l.edTitleHint}: ${proposed.title}',
      if (rescheduled) '${l.edStart} / ${l.edEnd}: ${when(proposed)}',
      if (locationChanged) '${l.edLocationHint}: ${proposed.location ?? '—'}',
      if (remaining.isNotEmpty) '${l.guestAdd}: ${remaining.join(', ')}',
      if (removed.isNotEmpty) '${l.detDelete}: ${removed.join(', ')}',
    ].join('\n');
  }

  Uri? draft(String host, L10n l, Set<String> remaining) {
    if (!isGuestMailbox(host)) return null;
    final subject = '${l.guestChangeTitle}: ${original.title}'.replaceAll(
      RegExp(r'[\r\n]+'),
      ' ',
    );
    final body = request(l, remaining).replaceAll('\n', '\r\n');
    return Uri(
      scheme: 'mailto',
      path: host,
      query:
          'subject=${Uri.encodeComponent(subject)}&body=${Uri.encodeComponent(body)}',
    );
  }
}

Future<bool> reviewGuestChanges(
  BuildContext context,
  Account account,
  GuestChanges changes, {
  bool allowInvites = false,
}) async {
  if (!changes.changed) return true;
  return await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (_) => _Review(account, changes, allowInvites),
      ) ??
      false;
}

class _Review extends ConsumerStatefulWidget {
  const _Review(this.account, this.changes, this.allowInvites);
  final Account account;
  final GuestChanges changes;
  final bool allowInvites;

  @override
  ConsumerState<_Review> createState() => _ReviewState();
}

class _ReviewState extends ConsumerState<_Review> {
  bool busy = false;
  bool attempted = false;
  bool mailFailed = false;
  final listed = <String>{};

  Future<void> _invite() async {
    if (busy || attempted) return;
    setState(() {
      attempted = true;
      busy = true;
    });
    try {
      final stored = await ref
          .read(syncEngineProvider)
          .addGuests(
            widget.account,
            widget.changes.original,
            widget.changes.added,
          );
      listed.addAll(
        GuestChanges._people(stored).intersection(widget.changes.added),
      );
    } on Object catch (error) {
      DiagLog.instance.add(
        'caldav',
        'Guest list not confirmed: ${error.runtimeType}',
      );
      // A timeout may follow a successful write. Don't send again or
      // attribute the failure to permissions without evidence.
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _compose(Uri uri) async {
    try {
      if (await launchUrl(uri, mode: LaunchMode.externalApplication)) {
        if (mounted) Navigator.pop(context, true);
        return;
      }
    } on Exception {
      // No mail handler. Keep the text available for copying.
    }
    if (mounted) setState(() => mailFailed = true);
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final changes = widget.changes;
    final event = changes.original;
    final host = yandexGuestOrganizer(widget.account, event)!;
    final remaining = changes.added.difference(listed);
    final draft = changes.draft(host, l, remaining);
    final request = changes.request(l, remaining);
    final complete =
        listed.isNotEmpty && remaining.isEmpty && !changes.otherChanges;
    final url = Uri.tryParse(event.webUrl ?? '');
    final web =
        url != null &&
            url.scheme == 'https' &&
            const {
              'calendar.yandex.ru',
              'calendar.360.yandex.ru',
              'calendar.yandex.com',
            }.contains(url.host) &&
            url.userInfo.isEmpty
        ? url
        : Uri.https('calendar.yandex.ru', '/');
    return PopScope(
      canPop: !busy,
      child: AlertDialog(
        scrollable: true,
        title: Text(complete ? l.edAttendees : l.guestChangeTitle),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (listed.isNotEmpty)
              Text('${l.guestListed}: ${listed.join(', ')}'),
            if (busy) const LinearProgressIndicator(),
            if (attempted && !busy && remaining.isNotEmpty)
              Text(
                '${l.guestUnconfirmed}\n${remaining.join(', ')}',
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            if (!complete) ...[
              Text('${l.detOrganizer}: $host'),
              const SizedBox(height: 12),
              SelectableText(request),
              if (mailFailed) Text(l.guestMailFailed),
            ],
            if (!busy && !complete) ...[
              const SizedBox(height: 8),
              if (widget.allowInvites &&
                  !event.isRecurring &&
                  !event.isCancelled &&
                  !attempted &&
                  remaining.isNotEmpty)
                FilledButton(onPressed: _invite, child: Text(l.guestAddOnly)),
              if (draft != null)
                TextButton(
                  onPressed: () => _compose(draft),
                  child: Text(l.guestCompose),
                ),
              TextButton(
                onPressed: () async {
                  await Clipboard.setData(ClipboardData(text: request));
                  if (context.mounted) Navigator.pop(context, true);
                },
                child: Text(l.guestCopy),
              ),
              TextButton(
                onPressed: () =>
                    launchUrl(web, mode: LaunchMode.externalApplication),
                child: Text(l.guestWeb),
              ),
            ],
          ],
        ),
        actions: busy
            ? []
            : [
                TextButton(
                  onPressed: () => Navigator.pop(context, complete),
                  child: Text(complete ? l.edDone : l.detCancel),
                ),
              ],
      ),
    );
  }
}
