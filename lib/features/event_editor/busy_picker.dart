import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../data/repositories/event_repository.dart';
import '../../domain/models/calendar.dart';
import '../../domain/models/calendar_event.dart';
import '../../l10n/app_localizations.dart';
import '../calendar/pending_edits.dart';

final busySelectionProvider = FutureProvider.autoDispose
    .family<Set<String>, String>((ref, id) async {
      final staged = ref.watch(
        pendingEditsProvider.select((p) => p[id]?.busyCalendars),
      );
      if (staged != null) return staged;
      return ref.watch(eventRepositoryProvider).busyCalendars(id);
    });

class BusyPicker extends ConsumerWidget {
  const BusyPicker({
    super.key,
    required this.calendars,
    required this.sourceId,
    required this.existing,
    required this.selected,
    required this.following,
    required this.onChanged,
  });
  final List<Calendar> calendars;
  final String sourceId;
  final CalendarEvent? existing;
  final Set<String>? selected;
  final bool following;
  final void Function(Set<String>, bool) onChanged;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = L10n.of(context);
    final lookup = existing == null
        ? null
        : ref.watch(busySelectionProvider(existing!.id));
    final values = selected ?? lookup?.valueOrNull ?? const <String>{};
    final accounts = ref.watch(accountsStreamProvider).valueOrNull ?? const [];
    final choices = calendars
        .where((c) => !c.readOnly || c.id == sourceId)
        .toList();
    String name(Calendar c) {
      final owner = accounts.where((a) => a.id == c.accountId).firstOrNull;
      return [
        c.effectiveName,
        if (owner != null && owner.email != c.effectiveName) owner.email,
        if (c.isPrimary) l.edPrimary,
      ].join(' · ');
    }

    final checked = {...values, sourceId};
    return ExpansionTile(
      key: const ValueKey('busy-calendars'),
      tilePadding: EdgeInsets.zero,
      leading: const Icon(Icons.event_busy_outlined),
      title: Text(l.edBusyCalendars),
      subtitle: Text(
        lookup?.hasError == true
            ? l.edBusyLoadError
            : choices.where((c) => checked.contains(c.id)).map(name).join('\n'),
      ),
      children: [
        Text(l.edBusyInfo, style: Theme.of(context).textTheme.bodySmall),
        if (lookup?.isLoading == true) const LinearProgressIndicator(),
        if (lookup == null || lookup.hasValue) ...[
          for (final c in choices)
            CheckboxListTile(
              key: ValueKey('busy-target-${c.id}'),
              contentPadding: EdgeInsets.zero,
              title: Text(name(c)),
              value: checked.contains(c.id),
              onChanged: c.id == sourceId
                  ? null
                  : (v) {
                      final next = {...values}..remove(sourceId);
                      if (v == true) {
                        next.add(c.id);
                      } else {
                        next.remove(c.id);
                      }
                      onChanged(next, following);
                    },
            ),
          if (existing != null && BusyLinks.seriesKey(existing!) != null)
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(l.edBusyFollowing),
              value: following,
              onChanged: (v) => onChanged({...values}, v!),
            ),
        ],
      ],
    );
  }
}
