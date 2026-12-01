import 'dart:math' as math;

/// Local wall-clock observations retain the timezone at the time of opening.
class CalendarOpening {
  const CalendarOpening(this.at, this.weekMinute, this.fresh);
  final DateTime at;
  final int weekMinute;
  final bool fresh;
  static int minuteOfWeek(DateTime local) =>
      (local.weekday - 1) * 1440 + local.hour * 60 + local.minute;
}

class SyncTiming {
  const SyncTiming(this.accountId, this.started, this.finished, this.ok);
  final String accountId;
  final DateTime started;
  final DateTime finished;
  final bool ok;
}

/// Combines strong upcoming-meeting anchors with a personal weekday/time
/// histogram. 95% is target probability mass for the personal model, not a
/// guarantee of future behaviour. Actual opening freshness is measured
/// separately, including cold starts, offline and suspended apps.
class UsageSyncPlan {
  UsageSyncPlan._(
    this.slots,
    this.lead,
    this.modelCoverage,
    this.sampleCount,
    this.observedFreshFraction,
    this.meetingOpeningOffset,
    this.meetingSampleCount,
    this.meetingDayCount,
    this.upcomingMeetingCount,
    this._meetingOpeningPredictions,
  );
  static const freshness = Duration(minutes: 2);
  static const targetCoverage = .95;
  // Evidence ages only when another day of actual use is observed. Each day
  // contributes one unit of mass, so focus churn cannot replace a habit.
  static const historyHalfLifeDays = 7;
  static const historyDays = 56;
  static int observationDay(DateTime at) =>
      at.toUtc().millisecondsSinceEpoch ~/ Duration.millisecondsPerDay;
  static const bucketMinutes = 5;
  static const meetingPredictionHorizon = Duration(days: 7);
  static const maximumBeforeMeeting = Duration(minutes: 90);
  static const maximumAfterMeeting = Duration(minutes: 15);
  static const minimumMeetingObservationDays = 2;
  static const _buckets = 7 * 24 * 60 ~/ bucketMinutes;
  final Set<int> slots;
  final Duration lead;
  final double modelCoverage;
  final int sampleCount;
  final double? observedFreshFraction;

  /// A positive offset means that Calenfi was typically opened this long
  /// before a meeting. This optional calibration requires observations on
  /// multiple days. Meeting starts themselves remain an independent signal.
  final Duration? meetingOpeningOffset;
  final int meetingSampleCount;
  final int meetingDayCount;
  final int upcomingMeetingCount;
  final List<DateTime> _meetingOpeningPredictions;

  factory UsageSyncPlan.learn(
    List<CalendarOpening> observations,
    List<SyncTiming> timings,
    DateTime now, {
    List<DateTime> meetings = const [],
  }) {
    final cutoff = now.subtract(const Duration(days: 56));
    // UTC day boundaries are stable even if the device changes timezone.
    // Predicted windows still use the local weekday/time saved on opening.
    final valid = observations.where((o) => !o.at.isAfter(now)).toList();
    final days = valid.map((o) => observationDay(o.at)).toSet().toList()
      ..sort((a, b) => b.compareTo(a));
    final dayAges = {
      for (var i = 0; i < math.min(days.length, historyDays); i++) days[i]: i,
    };
    final recent = valid
        .where((o) => dayAges.containsKey(observationDay(o.at)))
        .toList();
    final dayCounts = <int, int>{};
    for (final o in recent) {
      final day = observationDay(o.at);
      dayCounts[day] = (dayCounts[day] ?? 0) + 1;
    }
    final byAccount = <String, List<int>>{};
    for (final t in timings) {
      if (t.started.isBefore(cutoff) ||
          t.finished.isAfter(now) ||
          !t.ok ||
          t.finished.isBefore(t.started)) {
        continue;
      }
      byAccount
          .putIfAbsent(t.accountId, () => [])
          .add(t.finished.difference(t.started).inSeconds);
    }
    // Use the slowest account's p95; many fast accounts must not conceal one
    // slow calendar. Cold start uses the reported upper duration, 120 seconds.
    var seconds = byAccount.isEmpty ? 120 : 30;
    for (final durations in byAccount.values) {
      durations.sort();
      seconds = math.max(
        seconds,
        durations[(durations.length * .95).ceil() - 1],
      );
    }
    final weights = List<double>.filled(_buckets, 0);
    for (final o in recent) {
      final day = observationDay(o.at);
      final weight =
          math.pow(.5, dayAges[day]! / historyHalfLifeDays).toDouble() /
          dayCounts[day]!;
      final bucket = o.weekMinute ~/ bucketMinutes;
      // Smooth ±5 minutes, including across Sunday/Monday midnight.
      for (final delta in [-1, 0, 1]) {
        weights[(bucket + delta) % _buckets] += weight * (delta == 0 ? .6 : .2);
      }
    }
    final ranked = List<int>.generate(_buckets, (i) => i)
      ..sort((a, b) {
        final c = weights[b].compareTo(weights[a]);
        return c == 0 ? a.compareTo(b) : c;
      });
    final total = weights.fold(0.0, (a, b) => a + b);
    var covered = 0.0;
    final selected = <int>{};
    if (total > 0) {
      for (final slot in ranked) {
        selected.add(slot);
        covered += weights[slot];
        if (covered / total >= targetCoverage) break;
      }
    }

    final meetingTimesByInstant = <int, DateTime>{};
    for (final meeting in meetings) {
      final utc = meeting.toUtc();
      meetingTimesByInstant[utc.microsecondsSinceEpoch] = utc;
    }
    final meetingTimes = meetingTimesByInstant.values.toList()..sort();
    final meetingMatches = <_MeetingOpeningMatch>[];
    final minimumMeetingDelta = Duration(
      microseconds: -maximumAfterMeeting.inMicroseconds,
    );
    for (final opening in recent) {
      final openingUtc = opening.at.toUtc();
      final first = _lowerBound(
        meetingTimes,
        openingUtc.subtract(maximumAfterMeeting),
      );
      Duration? nearest;
      for (var i = first; i < meetingTimes.length; i++) {
        final delta = meetingTimes[i].difference(openingUtc);
        if (delta.compareTo(maximumBeforeMeeting) > 0) break;
        if (delta.compareTo(minimumMeetingDelta) < 0) continue;
        if (nearest == null ||
            delta.inMicroseconds.abs() < nearest.inMicroseconds.abs() ||
            (delta.inMicroseconds.abs() == nearest.inMicroseconds.abs() &&
                !delta.isNegative &&
                nearest.isNegative)) {
          nearest = delta;
        }
      }
      if (nearest == null) continue;
      final day = observationDay(opening.at);
      meetingMatches.add(
        _MeetingOpeningMatch(
          nearest.inSeconds / Duration.secondsPerMinute,
          math.pow(.5, dayAges[day]! / historyHalfLifeDays).toDouble() /
              dayCounts[day]!,
          day,
          ((opening.weekMinute + nearest.inMinutes) % (7 * 1440)) ~/ 1440 + 1,
        ),
      );
    }
    final meetingDays = meetingMatches.map((m) => m.day).toSet().length;
    Duration? offsetFor(List<_MeetingOpeningMatch> matches) {
      if (matches.map((m) => m.day).toSet().length < minimumMeetingObservationDays) return null;
      matches.sort((a, b) => a.offsetMinutes.compareTo(b.offsetMinutes));
      final matchWeight = matches.fold(
        0.0,
        (sum, match) => sum + match.weight,
      );
      var accumulated = 0.0;
      var medianMinutes = matches.last.offsetMinutes;
      for (final match in matches) {
        accumulated += match.weight;
        if (accumulated >= matchWeight / 2) {
          medianMinutes = match.offsetMinutes;
          break;
        }
      }
      final quantized = (medianMinutes / bucketMinutes).round() * bucketMinutes;
      return Duration(
        minutes: quantized.clamp(0, maximumBeforeMeeting.inMinutes).toInt(),
      );
    }
    final meetingOffset = offsetFor(meetingMatches);
    final offsets = {
      for (var day = 1; day <= 7; day++)
        day: offsetFor(meetingMatches.where((m) => m.weekday == day).toList()),
    };

    final nowUtc = now.toUtc();
    final predictionEnd = nowUtc.add(meetingPredictionHorizon);
    final predictionInstants = <int, DateTime>{};
    final upcomingMeetings = <int>{};
    bool addPrediction(DateTime prediction) {
      if (prediction.isBefore(nowUtc.subtract(freshness)) ||
          prediction.isAfter(predictionEnd)) {
        return false;
      }
      predictionInstants[prediction.microsecondsSinceEpoch] = prediction;
      return true;
    }

    for (final meeting in meetingTimes) {
      // The calendar schedule is a strong signal on its own, including on a
      // fresh install and on weekdays never seen in opening history.
      var included = addPrediction(meeting);
      // Personal history may add an earlier access point (for example when the
      // user habitually opens the meeting card ten minutes before it starts),
      // but can never suppress the meeting-start prediction above.
      final offset = offsets[meeting.toLocal().weekday] ?? meetingOffset;
      if (offset != null && offset > Duration.zero) {
        included = addPrediction(meeting.subtract(offset)) || included;
      }
      if (included) {
        upcomingMeetings.add(meeting.microsecondsSinceEpoch);
      }
    }
    final meetingPredictions = predictionInstants.values.toList()..sort();
    return UsageSyncPlan._(
      selected,
      Duration(seconds: seconds),
      total == 0 ? 0 : covered / total,
      recent.length,
      recent.isEmpty
          ? null
          : recent.where((o) => o.fresh).length / recent.length,
      meetingOffset,
      meetingMatches.length,
      meetingDays,
      upcomingMeetings.length,
      meetingPredictions,
    );
  }

  /// Include the lead-in before a predicted opening window. DateTime.add
  /// handles timezone/DST transitions in the same way as the running device.
  bool activeAt(DateTime local) {
    final instant = local.toUtc();
    final meetingWindowStart = instant.subtract(freshness);
    final meetingWindowEnd = instant.add(lead + const Duration(minutes: 1));
    final first = _lowerBound(_meetingOpeningPredictions, meetingWindowStart);
    if (first < _meetingOpeningPredictions.length &&
        !_meetingOpeningPredictions[first].isAfter(meetingWindowEnd)) {
      return true;
    }
    for (var seconds = 0; seconds <= lead.inSeconds + 60; seconds += 60) {
      final minute = CalendarOpening.minuteOfWeek(
        local.add(Duration(seconds: seconds)),
      );
      if (slots.contains(minute ~/ bucketMinutes)) return true;
    }
    return false;
  }

  DateTime? nextWake(DateTime local) {
    if (slots.isEmpty && _meetingOpeningPredictions.isEmpty) return null;
    // One-minute cadence inside selected windows; the engine serializes
    // passes, including when measured durations exceed this cadence.
    // Advance along the timeline, including during a repeated DST hour.
    // Reconstructing wall-clock components can pick a time in the past.
    var candidate = local
        .subtract(
          Duration(
            seconds: local.second,
            milliseconds: local.millisecond,
            microseconds: local.microsecond,
          ),
        )
        .add(const Duration(minutes: 1));
    for (var i = 0; i <= 7 * 1440; i++) {
      if (activeAt(candidate)) return candidate;
      candidate = candidate.add(const Duration(minutes: 1));
    }
    return null;
  }

  static int _lowerBound(List<DateTime> values, DateTime target) {
    var low = 0;
    var high = values.length;
    while (low < high) {
      final middle = low + (high - low) ~/ 2;
      if (values[middle].isBefore(target)) {
        low = middle + 1;
      } else {
        high = middle;
      }
    }
    return low;
  }

  bool needsRefresh({
    required DateTime now,
    required DateTime? lastStarted,
    required DateTime? lastFinished,
    required Duration normalInterval,
    bool opening = false,
    bool foreground = false,
  }) {
    if (normalInterval == Duration.zero) return false;
    if (lastFinished == null) return true;
    if (lastFinished.isAfter(now)) return true; // clock changed
    if (now.difference(lastStarted ?? lastFinished) >= normalInterval) {
      return true;
    }
    if (!opening && !foreground && !activeAt(now.toLocal())) return false;
    if (lastStarted == null || lastStarted.isAfter(now)) return true;
    // Refresh ahead of expiration, allowing for the observed network cost.
    final ageLimit = opening ? freshness : freshness - lead;
    return now.difference(lastStarted) >=
        (ageLimit.isNegative ? Duration.zero : ageLimit);
  }

  /// Even with no predicted openings, poll for unknown, newly scheduled events.
  /// Use the last start so a slow sync cannot extend the stale-data interval.
  DateTime? nextCheck({
    required DateTime now,
    required Duration normalInterval,
    DateTime? lastStarted,
    DateTime? lastFinished,
  }) {
    if (normalInterval == Duration.zero) return null;
    final floor = now.add(const Duration(minutes: 1));
    final last = lastStarted ?? lastFinished;
    var due = last == null || last.isAfter(now)
        ? floor
        : last.add(normalInterval);
    if (due.isBefore(floor)) due = floor;
    final predicted = nextWake(now);
    return predicted != null && predicted.isBefore(due) ? predicted : due;
  }
}

class _MeetingOpeningMatch {
  const _MeetingOpeningMatch(this.offsetMinutes, this.weight, this.day, this.weekday);

  final double offsetMinutes;
  final double weight;
  final int day;
  final int weekday;
}
