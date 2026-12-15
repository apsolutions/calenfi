import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../app/keymap.dart';
import '../../app/providers.dart';
import '../../app/window_class.dart';
import '../../l10n/app_localizations.dart';
import '../../domain/models/calendar_event.dart';
import '../../domain/models/conference.dart';
import '../../domain/models/merged_event.dart';
import '../event_editor/event_editor_screen.dart';
import '../settings/settings_screen.dart';
import 'account_health_banner.dart';
import 'calendar_state.dart';
import 'day_view.dart';
import 'event_details_sheet.dart';
import 'month_view.dart';
import 'pending_edits.dart';
import 'week_view.dart';

/// Компактный стиль иконок топ-бара: убирает 48-px тач-таргет и лишние отступы,
/// чтобы Row верхней панели не переполнялся на узком экране (S23, overflow 8px).
final ButtonStyle _compactIconStyle = IconButton.styleFrom(
  visualDensity: VisualDensity.compact,
  padding: const EdgeInsets.all(6),
  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
);

/// С этой ширины панель ожидающих правок встаёт в строку топ-бара. Десктопная
/// строка без неё занимает около 780 точек, с ней и со счётчиком сбоя синка —
/// около 990, и полю поиска тоже нужно место.
const double _pendingInlineMinWidth = 1200;

/// Ниже этой ширины (плавающее окно, узкая половина разделённого экрана) в
/// статусе синка и на кнопке отмены правок остаётся только значок.
const double _syncTextMinWidth = 360;

/// Ниже этой ширины переключателю видов на среднем экране хватает места только
/// на подписи из одной буквы.
const double _fullLabelsMinWidth = 700;

/// Тонкая полоса «идёт синхронизация» — календарь показан сразу из кэша,
/// а синк крутится в фоне (без блокирующей шестерни).
class _SyncIndicator extends ConsumerWidget {
  const _SyncIndicator();
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final engine = ref.watch(syncEngineProvider);
    return StreamBuilder<int>(
      stream: engine.activeStream,
      initialData: engine.activeCount,
      builder: (_, snap) => (snap.data ?? 0) > 0
          ? const LinearProgressIndicator(minHeight: 2)
          : const SizedBox.shrink(),
    );
  }
}

/// Полоска-подсказка в режиме переноса: тянуть встречи, тап — детали.
class _MoveModeHint extends StatelessWidget {
  const _MoveModeHint();
  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      color: cs.primaryContainer,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.open_with, size: 14, color: cs.onPrimaryContainer),
          const SizedBox(width: 6),
          Expanded(
            child: Text(L10n.of(context).calMoveModeHint,
                style: TextStyle(fontSize: 12, color: cs.onPrimaryContainer)),
          ),
        ],
      ),
    );
  }
}

/// Поиск событий по названию / участнику / id с выпадающим списком результатов
/// и переключателем сортировки (по релевантности / по дате). Живёт в середине
/// верхней панели (десктоп). Результат по клику открывает карточку события.
class _EventSearch extends ConsumerStatefulWidget {
  const _EventSearch({this.autofocus = false});

  /// Сразу поставить курсор в поле: на среднем экране поиск открывается
  /// отдельной кнопкой, и второй тап по полю был бы лишним.
  final bool autofocus;

  @override
  ConsumerState<_EventSearch> createState() => _EventSearchState();
}

class _EventSearchState extends ConsumerState<_EventSearch> {
  final _controller = TextEditingController();
  final _focus = FocusNode();
  final _link = LayerLink();
  final _portal = OverlayPortalController();
  Timer? _debounce;
  List<CalendarEvent> _results = const [];
  bool _byDate = false; // false — релевантность, true — дата
  String _query = '';

  @override
  void initState() {
    super.initState();
    _controller.addListener(_onChanged);
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _controller.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _onChanged() {
    setState(() {}); // обновить крестик очистки
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 220), _run);
  }

  Future<void> _run() async {
    final q = _controller.text.trim();
    _query = q;
    if (q.isEmpty) {
      setState(() => _results = const []);
      _portal.hide();
      return;
    }
    final r = await ref.read(eventRepositoryProvider).search(q);
    if (!mounted) return;
    setState(() => _results = r);
    _portal.show();
  }

  int _relevance(CalendarEvent e) {
    final q = _query.toLowerCase();
    final t = e.title.toLowerCase();
    var s = 0;
    if (t == q) {
      s += 300;
    } else if (t.startsWith(q)) {
      s += 200;
    } else if (t.contains(q)) {
      s += 120;
    }
    if (e.people.any((a) =>
        a.email.toLowerCase().contains(q) ||
        (a.displayName?.toLowerCase().contains(q) ?? false))) {
      s += 60;
    }
    if (e.id.toLowerCase().contains(q)) s += 20;
    return s;
  }

  List<CalendarEvent> get _sorted {
    final list = [..._results];
    if (_byDate) {
      list.sort((a, b) => a.startUtc.compareTo(b.startUtc));
    } else {
      final now = DateTime.now().toUtc();
      list.sort((a, b) {
        final byScore = _relevance(b).compareTo(_relevance(a));
        if (byScore != 0) return byScore;
        return a.startUtc
            .difference(now)
            .abs()
            .compareTo(b.startUtc.difference(now).abs());
      });
    }
    return list;
  }

  void _open(CalendarEvent e) {
    _portal.hide();
    _focus.unfocus();
    showEventDetails(
        context, MergedEvent(groupId: e.id, primary: e, sources: [e]));
  }

  @override
  Widget build(BuildContext context) {
    return CompositedTransformTarget(
      link: _link,
      child: OverlayPortal(
        controller: _portal,
        overlayChildBuilder: _overlay,
        child: SizedBox(
          height: 38,
          child: TextField(
            controller: _controller,
            focusNode: _focus,
            autofocus: widget.autofocus,
            textInputAction: TextInputAction.search,
            style: const TextStyle(fontSize: 14),
            onTap: () {
              if (_results.isNotEmpty) _portal.show();
            },
            decoration: InputDecoration(
              isDense: true,
              prefixIcon: const Icon(Icons.search, size: 18),
              prefixIconConstraints:
                  const BoxConstraints(minWidth: 34, minHeight: 34),
              hintText: L10n.of(context).calSearchHint,
              hintStyle: TextStyle(
                  fontSize: 13,
                  color: Theme.of(context)
                      .colorScheme
                      .onSurfaceVariant
                      .withValues(alpha: 0.5)),
              contentPadding:
                  const EdgeInsets.symmetric(vertical: 8, horizontal: 4),
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
              suffixIcon: _controller.text.isEmpty
                  ? null
                  : IconButton(
                      icon: const Icon(Icons.close, size: 16),
                      onPressed: () => _controller.clear(),
                    ),
              suffixIconConstraints:
                  const BoxConstraints(minWidth: 34, minHeight: 34),
            ),
          ),
        ),
      ),
    );
  }

  Widget _overlay(BuildContext ctx) {
    final sorted = _sorted;
    final cs = Theme.of(ctx).colorScheme;
    return Stack(children: [
      // клик мимо — закрыть
      Positioned.fill(
        child: GestureDetector(
          behavior: HitTestBehavior.translucent,
          onTap: _portal.hide,
        ),
      ),
      CompositedTransformFollower(
        link: _link,
        targetAnchor: Alignment.bottomLeft,
        followerAnchor: Alignment.topLeft,
        offset: const Offset(0, 4),
        child: Align(
          alignment: Alignment.topLeft,
          child: Material(
            elevation: 8,
            borderRadius: BorderRadius.circular(10),
            clipBehavior: Clip.antiAlias,
            child: ConstrainedBox(
              constraints: const BoxConstraints(
                  minWidth: 340, maxWidth: 480, maxHeight: 440),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 6, 8, 4),
                    child: Row(children: [
                      Text(L10n.of(ctx).calSearchFound(sorted.length),
                          style: TextStyle(
                              fontSize: 12, color: cs.onSurfaceVariant)),
                      const Spacer(),
                      SegmentedButton<bool>(
                        style: const ButtonStyle(
                          visualDensity: VisualDensity.compact,
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        showSelectedIcon: false,
                        segments: [
                          ButtonSegment(
                              value: false,
                              label: Text(L10n.of(ctx).calSortRelevance)),
                          ButtonSegment(
                              value: true, label: Text(L10n.of(ctx).calSortDate)),
                        ],
                        selected: {_byDate},
                        onSelectionChanged: (s) =>
                            setState(() => _byDate = s.first),
                      ),
                    ]),
                  ),
                  const Divider(height: 1),
                  Flexible(
                    child: sorted.isEmpty
                        ? Padding(
                            padding: const EdgeInsets.all(16),
                            child: Text(L10n.of(ctx).calNothingFound))
                        : ListView.builder(
                            shrinkWrap: true,
                            padding: EdgeInsets.zero,
                            itemCount: sorted.length,
                            itemBuilder: (_, i) => _tile(sorted[i]),
                          ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    ]);
  }

  Widget _tile(CalendarEvent e) {
    final colors = ref.read(calendarColorsProvider).value ?? const {};
    final color = Color(e.colorOverride ?? colors[e.calendarId] ?? 0xFF888888);
    final d = e.startUtc.toLocal();
    String two(int v) => v.toString().padLeft(2, '0');
    final now = DateTime.now();
    final date = d.year == now.year
        ? '${two(d.day)}.${two(d.month)} ${two(d.hour)}:${two(d.minute)}'
        : '${two(d.day)}.${two(d.month)}.${d.year}';
    // если совпадение по участнику — покажем его почту подсказкой
    final q = _query.toLowerCase();
    final who = e.people
        .where((a) =>
            a.email.toLowerCase().contains(q) ||
            (a.displayName?.toLowerCase().contains(q) ?? false))
        .map((a) => a.displayName?.isNotEmpty == true ? a.displayName! : a.email)
        .take(1)
        .join();
    return ListTile(
      dense: true,
      visualDensity: VisualDensity.compact,
      leading: Container(
          width: 10,
          height: 10,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle)),
      title: Text(e.title.isEmpty ? L10n.of(context).calNoTitle : e.title,
          maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(who.isEmpty ? date : '$date · $who',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 11)),
      onTap: () => _open(e),
    );
  }
}

/// Компактная инлайн-версия панели ожидающих для топ-бара (широкий экран):
/// счётчик + «В облако» (отправить всё). Отмена отдельных правок — крестиком на
/// самом событии; «Отменить всё» — здесь же вторичной кнопкой.
class _PendingInline extends ConsumerWidget {
  const _PendingInline();
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final n = ref.watch(pendingEditsProvider).length;
    if (n == 0) return const SizedBox.shrink();
    final cs = Theme.of(context).colorScheme;
    final notifier = ref.read(pendingEditsProvider.notifier);
    final dense = ButtonStyle(
      visualDensity: VisualDensity.compact,
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      padding: WidgetStatePropertyAll(
          const EdgeInsets.symmetric(horizontal: 10, vertical: 4)),
    );
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(Icons.cloud_upload_outlined,
            size: 16, color: cs.onSurfaceVariant),
        const SizedBox(width: 4),
        Text('$n', style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant)),
        const SizedBox(width: 4),
        TextButton(
            style: dense,
            onPressed: notifier.cancelAll,
            child: Text(L10n.of(context).calCancel)),
        const SizedBox(width: 2),
        FilledButton(
            style: dense,
            onPressed: notifier.applyAll,
            child: Text(L10n.of(context).calToCloud)),
      ]),
    );
  }
}

/// Верхняя панель ожидающих отправки правок (перенос/ресайз с задержкой).
/// «В облако» — отправить всё сейчас; «Отменить» — вернуть всё из облака.
class _PendingBar extends ConsumerWidget {
  const _PendingBar();
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final n = ref.watch(pendingEditsProvider).length;
    if (n == 0) return const SizedBox.shrink();
    final cs = Theme.of(context).colorScheme;
    final notifier = ref.read(pendingEditsProvider.notifier);
    return Material(
      color: cs.tertiaryContainer,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 2, 6, 2),
        child: Row(
          children: [
            Icon(Icons.cloud_upload_outlined,
                size: 16, color: cs.onTertiaryContainer),
            const SizedBox(width: 8),
            Expanded(
              child: Text(L10n.of(context).calPendingCount(n),
                  style:
                      TextStyle(fontSize: 13, color: cs.onTertiaryContainer)),
            ),
            // В совсем узком окне подпись «Отменить» сжимала счётчик до
            // столбика по три буквы — там остаётся только значок.
            if (MediaQuery.sizeOf(context).width < _syncTextMinWidth)
              IconButton(
                style: _compactIconStyle,
                onPressed: notifier.cancelAll,
                tooltip: L10n.of(context).calCancel,
                icon: Icon(Icons.undo, size: 18, color: cs.onTertiaryContainer),
              )
            else
              TextButton.icon(
                onPressed: notifier.cancelAll,
                icon: const Icon(Icons.undo, size: 16),
                label: Text(L10n.of(context).calCancel),
              ),
            const SizedBox(width: 4),
            FilledButton.icon(
              onPressed: notifier.applyAll,
              icon: const Icon(Icons.cloud_upload, size: 16),
              label: Text(L10n.of(context).calToCloud),
            ),
          ],
        ),
      ),
    );
  }
}

/// Главный экран календаря: верхняя панель + текущий вид + FAB создания.
class CalendarScreen extends ConsumerStatefulWidget {
  const CalendarScreen({super.key});

  @override
  ConsumerState<CalendarScreen> createState() => _CalendarScreenState();
}

class _CalendarScreenState extends ConsumerState<CalendarScreen> {
  /// Узким ли было окно при прошлой сборке (null — ещё не знаем).
  bool? _wasCompact;

  /// Вид, на котором пользователь остановился на узком и на широком экране.
  /// Складной телефон — это два экрана у одного приложения: на внешнем
  /// удобен день, на внутреннем неделя, и у каждого своя память.
  final Map<bool, CalendarViewMode> _modeOf = {};

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final compact = windowClassOf(context) == WindowClass.compact;
    final was = _wasCompact;
    if (was == compact) return;
    _wasCompact = compact;

    final current = ref.read(viewModeProvider);
    CalendarViewMode target;
    if (was == null) {
      // На телефоне по умолчанию — дневной вид (недельная сетка слишком
      // тесная).
      target = compact ? CalendarViewMode.day : current;
    } else if (isMobilePlatform) {
      // Телефон раскрыли или сложили (либо окно поделили пополам): вид,
      // выбранный на одном экране, не годится для другого. День на 750 точек
      // — это одна пустая колонка, неделя на 411 — семь нечитаемых. На
      // десктопе окно тянут мышью, там вид не трогаем.
      _modeOf[was] = current;
      target = _modeOf[compact] ??
          (compact ? CalendarViewMode.day : CalendarViewMode.week);
    } else {
      return;
    }
    if (target == current) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) ref.read(viewModeProvider.notifier).state = target;
    });
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(meetingNoticeProvider, (_, notice) {
      if (notice == null) return;
      final l = L10n.of(context);
      final service = conferenceLabel(notice.event.conference!.type);
      final message = notice.confirmed
          ? l.detMeetingConfirmed(service)
          : l.detMeetingUnconfirmed(service);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        duration: const Duration(seconds: 7),
        content: Text('$message\n${notice.event.title}', maxLines: 3,
            overflow: TextOverflow.ellipsis),
      ));
    });
    final mode = ref.watch(viewModeProvider);
    final width = MediaQuery.sizeOf(context).width;
    final compact = width < kMediumMinWidth;
    return CalenfiKeymap(
      child: Scaffold(
        body: SafeArea(
          child: Column(
            children: [
              const _TopBar(),
              const AccountHealthBanner(),
              const _SyncIndicator(),
              // Панель ожидающих отправки правок отдельной полосой — везде, где
              // она не помещается в топ-бар. На широком десктопе она инлайн и
              // не ресайзит сетку.
              if (width < _pendingInlineMinWidth &&
                  ref.watch(pendingEditsProvider).isNotEmpty)
                const _PendingBar(),
              // Баннер-подсказка только на телефоне; на десктопе не нужен.
              if (ref.watch(moveModeProvider) && compact)
                const _MoveModeHint(),
              // Дата целиком — отдельной строкой, только на телефоне: в
              // топ-баре там на неё не хватает ширины.
              if (compact) ...[
                const PeriodLine(),
              ],
              const Divider(height: 1),
              Expanded(
                child: switch (mode) {
                  // Дневной вид листается плавно своим PageView.
                  CalendarViewMode.day => const DayView(),
                  // Неделя/месяц — свайп листает период.
                  CalendarViewMode.week => _SwipePeriod(child: WeekView()),
                  CalendarViewMode.month => _SwipePeriod(child: MonthView()),
                  _ => Center(child: Text(L10n.of(context).calViewInDev)),
                },
              ),
            ],
          ),
        ),
        floatingActionButton: FloatingActionButton(
          onPressed: () => EventEditor.open(context,
              initialDay: ref.read(focusedDateProvider)),
          child: const Icon(Icons.add),
        ),
        // Настройки — боковая панель (не закрывает календарь целиком, FR-C).
        // Внутренний Navigator: «Учётные записи» тоже открываются панелью, а не
        // на весь экран.
        endDrawer: Drawer(
          width: 400,
          child: SafeArea(
            child: Navigator(
              onGenerateRoute: (_) => MaterialPageRoute(
                builder: (_) => const _SettingsDrawerHome(),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Корень боковой панели настроек (внутри endDrawer c вложенным Navigator).
/// «Учётные записи» из [SettingsPanel] пушатся в этот же Navigator → остаются
/// панелью, а не открываются на весь экран.
class _SettingsDrawerHome extends StatelessWidget {
  const _SettingsDrawerHome();

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Builder(
          builder: (ctx) => Padding(
            padding: const EdgeInsets.fromLTRB(16, 6, 6, 6),
            child: Row(
              children: [
                Text(L10n.of(context).calSettings,
                    style: const TextStyle(
                        fontSize: 18, fontWeight: FontWeight.bold)),
                const Spacer(),
                IconButton(
                  icon: const Icon(Icons.close),
                  onPressed: () => Scaffold.of(ctx).closeEndDrawer(),
                ),
              ],
            ),
          ),
        ),
        const Divider(height: 1),
        const Expanded(child: SettingsPanel()),
      ],
    );
  }
}

/// Свайп влево/вправо листает период (для недели/месяца).
class _SwipePeriod extends ConsumerWidget {
  const _SwipePeriod({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) => GestureDetector(
        onHorizontalDragEnd: (d) {
          final v = d.primaryVelocity ?? 0;
          if (v.abs() < 120) return;
          shiftFocused(ref, v < 0 ? 1 : -1);
        },
        child: child,
      );
}

/// Всегда видимое время последней синхронизации + жирный красный «!», если
/// какой-то календарь не синхронизировался. Тап — запустить синк.
class _SyncStatus extends ConsumerWidget {
  const _SyncStatus({this.iconOnly = false});

  /// Только значок (и «!» при сбое), без времени: для совсем узкого окна.
  final bool iconOnly;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final accounts = ref.watch(accountsStreamProvider).value ?? const [];
    final now = DateTime.now().toUtc();
    // Когда всё исправно, показываем самый старый успешный синк: один свежий
    // аккаунт не должен маскировать отставший. При частичном сбое не выдаём
    // дату сломанного аккаунта за состояние всего приложения — показываем
    // число действительно актуальных аккаунтов и время худшего из них.
    DateTime? oldest;
    DateTime? oldestFresh;
    var freshCount = 0;
    bool anyNever = false; // есть аккаунт, ни разу не синканный
    bool anyStale = false; // есть аккаунт, отставший от своего интервала
    for (final a in accounts) {
      final t = a.lastSyncUtc;
      if (t == null) {
        anyNever = true;
        continue;
      }
      if (oldest == null || t.isBefore(oldest)) oldest = t;
      final iv = a.refresh.effectiveInterval;
      final limit = iv == Duration.zero
          ? const Duration(minutes: 30)
          : iv * 2 + const Duration(minutes: 2);
      final isStale = now.difference(t) > limit;
      if (isStale) anyStale = true;
      if (a.incomingHealthy && !isStale) {
        freshCount++;
        if (oldestFresh == null || t.isBefore(oldestFresh)) oldestFresh = t;
      }
    }
    final failed = accounts.any((a) => !a.incomingHealthy);
    final stale = anyNever || anyStale;
    final ok = accounts.isNotEmpty && !failed && !stale;
    final warn = failed || stale;

    const green = Color(0xFF2ECC71);
    const amber = Color(0xFFFF8F00);
    final color = warn ? amber : (ok ? green : null);
    final statusText = warn
        ? '$freshCount/${accounts.length}'
              '${oldestFresh == null ? '' : ' · ${_fmtSince(oldestFresh.toLocal())}'}'
        : (oldest == null ? '—' : _fmtSince(oldest.toLocal()));

    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: () async {
        // Сперва отправить ВСЕ отложенные правки (перенос/ресайз ждут таймера
        // commitDelay) в Outbox — иначе синк пушил лишь те, чей таймер уже
        // истёк (обычно первое перенесённое событие), а остальные «висели».
        await ref.read(pendingEditsProvider.notifier).applyAll();
        await ref.read(syncTriggerProvider)();
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text(L10n.of(context).calRefreshFinished)));
        }
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
        // Пока идёт синк и ни один аккаунт не в ошибке, отставание — не
        // тревога, а работа: показываем жёлтый значок синка без «!». Иначе
        // человек открывал приложение после паузы и видел «3/5 !», хотя
        // данные как раз обновлялись.
        child: StreamBuilder<int>(
          stream: ref.read(syncEngineProvider).activeStream,
          initialData: ref.read(syncEngineProvider).activeCount,
          builder: (_, snap) {
            final syncing = (snap.data ?? 0) > 0;
            final calm = syncing && !failed;
            final shownColor = calm ? const Color(0xFFFFC400) : color;
            return Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                syncing
                    ? const Icon(Icons.cloud_sync,
                        size: 20, color: Color(0xFFFFC400))
                    : Icon(
                        ok
                            ? Icons.cloud_done_outlined
                            : (failed ? Icons.sync_problem : Icons.sync),
                        size: 20,
                        color: color),
                if (!iconOnly) ...[
                  const SizedBox(width: 3),
                  Text(statusText,
                      style: TextStyle(
                          fontSize: 12,
                          color: shownColor,
                          fontWeight: ok ? FontWeight.w600 : null)),
                ],
                if (warn && !calm)
                  const Padding(
                    padding: EdgeInsets.only(left: 2),
                    child: Text('!',
                        style: TextStyle(
                            color: Color(0xFFFF1744),
                            fontWeight: FontWeight.w900,
                            fontSize: 18)),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }

  static String _fmtSince(DateTime d) {
    String two(int v) => v.toString().padLeft(2, '0');
    final now = DateTime.now();
    final sameDay =
        d.year == now.year && d.month == now.month && d.day == now.day;
    return sameDay
        ? '${two(d.hour)}:${two(d.minute)}'
        : '${two(d.day)}.${two(d.month)} ${two(d.hour)}:${two(d.minute)}';
  }
}

class _TopBar extends ConsumerStatefulWidget {
  const _TopBar();

  @override
  ConsumerState<_TopBar> createState() => _TopBarState();
}

class _TopBarState extends ConsumerState<_TopBar> {
  /// Средний экран: строка занята полем поиска вместо обычных кнопок.
  bool _searching = false;

  @override
  Widget build(BuildContext context) {
    final mode = ref.watch(viewModeProvider);
    final showCancelled = ref.watch(showCancelledProvider);
    final showMonth = ref.watch(showMonthViewProvider);
    final width = MediaQuery.sizeOf(context).width;
    final windowClass = windowClassForWidth(width);
    // На узком экране (телефон) убираем стрелки (листание — свайпом) и
    // сокращаем подписи, чтобы переключатель видов влезал.
    final narrow = windowClass == WindowClass.compact;
    // Средний экран (внутренний экран складного телефона): стрелки остаются,
    // а поле поиска и «Сегодня» сворачиваются в значки. Десктопная строка на
    // 750 точках не помещалась, и кнопка настроек уезжала за край.
    final medium = windowClass == WindowClass.medium;
    if (!medium) _searching = false;
    // Панель ожидающих правок показываем ИНЛАЙН в топ-баре (между датой и
    // Д/Н/М), только когда ширины хватает — иначе она уезжает отдельной полосой
    // (см. CalendarScreen) и не ресайзит сетку на десктопе.
    final wideForPending = width >= _pendingInlineMinWidth;
    final pendingN = ref.watch(pendingEditsProvider).length;
    final shortLabels = narrow || width < _fullLabelsMinWidth;

    if (_searching) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 48),
          child: Row(
            children: [
              IconButton(
                style: _compactIconStyle,
                tooltip: MaterialLocalizations.of(context).backButtonTooltip,
                onPressed: () => setState(() => _searching = false),
                icon: const Icon(Icons.arrow_back),
              ),
              const SizedBox(width: 4),
              const Expanded(child: _EventSearch(autofocus: true)),
            ],
          ),
        ),
      );
    }

    // Если месяц скрыт, а сейчас выбран месяц — мягко переключаемся на неделю.
    final selectedMode =
        (!showMonth && mode == CalendarViewMode.month) ? CalendarViewMode.week : mode;
    if (selectedMode != mode) {
      WidgetsBinding.instance.addPostFrameCallback(
          (_) => ref.read(viewModeProvider.notifier).state = selectedMode);
    }

    // Три точки открывают Настройки сразу (панелью) — попап из одного пункта не
    // нужен. «Показать удалённые/отменённые» и всё прочее живёт в Настройках.
    final menu = Builder(
      builder: (ctx) => IconButton(
        style: _compactIconStyle,
        icon: const Icon(Icons.more_vert),
        tooltip: L10n.of(context).calSettings,
        onPressed: () => Scaffold.of(ctx).openEndDrawer(),
      ),
    );

    final switcher = SegmentedButton<CalendarViewMode>(
      showSelectedIcon: false,
      style: narrow
          ? const ButtonStyle(
              visualDensity: VisualDensity.compact,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap)
          : null,
      segments: [
        ButtonSegment(
            value: CalendarViewMode.day,
            label: Text(shortLabels
                ? L10n.of(context).calDayShort
                : L10n.of(context).calDay)),
        ButtonSegment(
            value: CalendarViewMode.week,
            label: Text(shortLabels
                ? L10n.of(context).calWeekShort
                : L10n.of(context).calWeek)),
        if (showMonth)
          ButtonSegment(
              value: CalendarViewMode.month,
              label: Text(shortLabels
                  ? L10n.of(context).calMonthShort
                  : L10n.of(context).calMonth)),
      ],
      selected: {selectedMode},
      onSelectionChanged: (s) =>
          ref.read(viewModeProvider.notifier).state = s.first,
    );

    return Padding(
      // В окне уже 360 точек кнопке «сегодня» не хватало двух точек, и она
      // уходила под переключатель видов.
      padding: EdgeInsets.symmetric(
          horizontal: width < _syncTextMinWidth ? 4 : 8, vertical: 8),
      // На среднем экране высота строки совпадает с высотой строки поиска,
      // чтобы сетка под панелью не прыгала при его открытии.
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: medium ? 48 : 0),
        child: Row(
        children: [
          if (medium) ...[
            IconButton(
                style: _compactIconStyle,
                onPressed: () => shiftFocused(ref, -1),
                icon: const Icon(Icons.chevron_left)),
            IconButton(
              style: _compactIconStyle,
              onPressed: () => goToday(ref),
              tooltip: L10n.of(context).calToday,
              icon: const Icon(Icons.today_outlined),
            ),
            IconButton(
                style: _compactIconStyle,
                onPressed: () => shiftFocused(ref, 1),
                icon: const Icon(Icons.chevron_right)),
            const SizedBox(width: 6),
            // Единственный Expanded: лишнюю ширину забирает дата, а при
            // нехватке она же и сокращается, не выталкивая кнопки за край.
            const Expanded(child: _PeriodTitle()),
            IconButton(
              key: const ValueKey('top-bar-search'),
              style: _compactIconStyle,
              tooltip: MaterialLocalizations.of(context).searchFieldLabel,
              onPressed: () => setState(() => _searching = true),
              icon: const Icon(Icons.search),
            ),
            const SizedBox(width: 4),
          ] else if (narrow)
            // Дата уехала в отдельную строку под топ-баром (PeriodLine), здесь
            // от неё оставалось «ПН, 2…». Освободившуюся ширину забирает
            // переключатель видов, а возврат к сегодняшнему дню — кнопкой.
            Expanded(
              child: Align(
                alignment: Alignment.centerLeft,
                child: IconButton(
                  style: _compactIconStyle,
                  onPressed: () => goToday(ref),
                  tooltip: L10n.of(context).calToday,
                  icon: const Icon(Icons.today_outlined),
                ),
              ),
            )
          else ...[
            IconButton(
                onPressed: () => shiftFocused(ref, -1),
                icon: const Icon(Icons.chevron_left)),
            OutlinedButton(
                onPressed: () => goToday(ref),
                child: Text(L10n.of(context).calToday)),
            IconButton(
                onPressed: () => shiftFocused(ref, 1),
                icon: const Icon(Icons.chevron_right)),
            const SizedBox(width: 6),
            const _PeriodTitle(),
            const SizedBox(width: 12),
            // Поиск событий по названию/участнику/id — единственный Expanded,
            // тянется на всю свободную длину; правый кластer (Д/Н/М, синк, меню)
            // прижат к правому краю без «дыры».
            const Expanded(child: _EventSearch()),
            const SizedBox(width: 8),
          ],
          // Ожидающие правки — между датой и Д/Н/М (если ширина позволяет).
          if (wideForPending && pendingN > 0) const _PendingInline(),
          switcher,
          const SizedBox(width: 4),
          _SyncStatus(iconOnly: width < _syncTextMinWidth),
          // Быстрый переключатель «открепить встречи» (перенос перетаскиванием).
          // Только на мобиле: на десктопе «закреп» не нужен (нет ложных нажатий),
          // режим перетаскивания/ресайза включён по умолчанию, тумблер скрыт.
          if (isMobilePlatform)
            Builder(builder: (_) {
              final moveMode = ref.watch(moveModeProvider);
              return IconButton(
                style: _compactIconStyle,
                tooltip: moveMode
                    ? L10n.of(context).calPinEvents
                    : L10n.of(context).calUnpinEvents,
                isSelected: moveMode,
                onPressed: () =>
                    ref.read(moveModeProvider.notifier).state = !moveMode,
                icon: const Icon(Icons.push_pin_outlined),
                selectedIcon: const Icon(Icons.open_with),
              );
            }),
          if (!narrow && !medium) ...[
            // Склейка дублей из разных календарей: отжать — и каждая встреча
            // показывается отдельно (можно работать с каждой копией). На
            // телефоне и на среднем экране оба тумблера живут в Настройках.
            Builder(builder: (_) {
              final combine = ref.watch(combineProvider);
              return IconButton(
                style: _compactIconStyle,
                tooltip: combine
                    ? L10n.of(context).calCombineOn
                    : L10n.of(context).calCombineOff,
                isSelected: combine,
                onPressed: () =>
                    ref.read(combineProvider.notifier).state = !combine,
                icon: const Icon(Icons.layers_clear_outlined),
                selectedIcon: const Icon(Icons.layers),
              );
            }),
            IconButton(
              style: _compactIconStyle,
              tooltip: L10n.of(context).calShowCancelled,
              isSelected: showCancelled,
              onPressed: () => ref.read(showCancelledProvider.notifier).state =
                  !showCancelled,
              icon: const Icon(Icons.event_busy_outlined),
              selectedIcon: const Icon(Icons.event_busy),
            ),
          ],
          menu,
        ],
        ),
      ),
    );
  }
}

/// Строка периода на телефоне: «пн, 21 · сентябрь 2026» во всю ширину.
///
/// Раньше эту строку занимали день недели и число в кружке («ПН 21»), а дата в
/// левом углу топ-бара обрезалась до «ПН, 2…». Здесь она помещается целиком и
/// работает вместо кнопок: тап по дню открывает неделю, тап по месяцу — месяц.
class PeriodLine extends ConsumerWidget {
  const PeriodLine({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final d = ref.watch(focusedDateProvider);
    final now = ref.watch(calendarClockProvider);
    final isToday =
        d.year == now.year && d.month == now.month && d.day == now.day;
    final loc = Localizations.localeOf(context).toString();
    // Месяц отдельной частью: «21 сентября 2026» одной строкой не разрезать на
    // два жеста, а склейка «пн, 21 сентябрь» читается неграмотно.
    final dayText = '${DateFormat.E(loc).format(d)}, ${d.day}';
    final monthText = DateFormat.yMMMM(loc).format(d);
    final colors = Theme.of(context).colorScheme;

    Widget part(String text, ValueKey<String> key, CalendarViewMode mode,
            {Color? color}) =>
        InkWell(
          key: key,
          onTap: () => ref.read(viewModeProvider.notifier).state = mode,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
            child: Text(text,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                    fontSize: 14, fontWeight: FontWeight.w600, color: color)),
          ),
        );

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6),
      child: Row(
        children: [
          part(dayText, const ValueKey('period-line-day'),
              CalendarViewMode.week,
              color: isToday ? colors.primary : null),
          Text('·', style: TextStyle(color: colors.outline)),
          Flexible(
            child: part(monthText, const ValueKey('period-line-month'),
                CalendarViewMode.month),
          ),
        ],
      ),
    );
  }
}

/// Заголовок периода: в дне — «ср, 17 июн», в неделе — «14–20 июн»,
/// в месяце — «июнь 2026». Чётко показывает, на что смотрит пользователь.
class _PeriodTitle extends ConsumerWidget {
  const _PeriodTitle();
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final mode = ref.watch(viewModeProvider);
    final d = ref.watch(focusedDateProvider);
    final now = ref.watch(calendarClockProvider);
    final isToday =
        d.year == now.year && d.month == now.month && d.day == now.day;

    // Форматирование по активной локали (intl) — символы дат грузит
    // GlobalMaterialLocalizations при установленной локали MaterialApp.
    final loc = Localizations.localeOf(context).toString();
    final dayMon = DateFormat.MMMd(loc); // «17 июн» / «Jun 17»
    // На телефоне дата — единственная подпись периода (строку «ПН 21» над
    // сеткой там больше не рисуем), и она обязана помещаться целиком:
    // приписка «Сегодня · » обрезала её до «ПН, 2…». Сегодняшний день
    // помечаем цветом и насыщенностью, а не словом.
    // На среднем экране строка тоже тесная: слово убираем, цвет оставляем.
    final narrow = windowClassOf(context) != WindowClass.expanded;
    String text;
    switch (mode) {
      case CalendarViewMode.day:
        text = DateFormat.MMMEd(loc).format(d); // «ср, 17 июн» / «Wed, Jun 17»
        if (isToday && !narrow) {
          text = '${L10n.of(context).calToday} · $text';
        }
      case CalendarViewMode.week:
        final s = weekStart(d);
        final e = s.add(const Duration(days: 6));
        text = '${dayMon.format(s)} – ${dayMon.format(e)}';
      default:
        text = DateFormat.yMMMM(loc).format(d); // «июнь 2026» / «June 2026»
    }
    return Text(text,
        key: const ValueKey('period-title'),
        overflow: TextOverflow.ellipsis,
        softWrap: false,
        style: TextStyle(
          fontSize: 13,
          fontWeight: FontWeight.w600,
          color: isToday && narrow
              ? Theme.of(context).colorScheme.primary
              : null,
        ));
  }
}
