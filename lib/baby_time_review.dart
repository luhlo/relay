import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import 'model.dart';
import 'timer_guard.dart';

/// Identifies the exact saved timer the person chose to review. The end and
/// record count protect an open editor from changing a newer timer or revision.
class BabyTimeReviewTarget {
  BabyTimeReviewTarget._(
    Session session,
    this.recordIndex,
    this.recordCount, {
    this.nextSessionStart,
  }) : start = session.start,
       shiftId = session.shiftId,
       baby = session.baby,
       originalEnd = session.end,
       firstUnansweredCheckIn = session.firstUnansweredCheckIn,
       originalStopReason = session.autoStopReason;

  final DateTime start;
  final int shiftId, recordIndex, recordCount;
  final Baby? baby;
  final DateTime? originalEnd, firstUnansweredCheckIn, nextSessionStart;
  final String? originalStopReason;
  bool get isStopped => originalEnd != null;
  bool get hasLaterRecords => recordIndex < recordCount - 1;
}

BabyTimeReviewTarget? babyTimeReviewTarget(RelayState state) {
  final active = state.active;
  if (active?.kind == ShiftKind.point &&
      active!.firstUnansweredCheckIn != null) {
    return BabyTimeReviewTarget._(
      active,
      state.sessions.length - 1,
      state.sessions.length,
    );
  }
  return stoppedBabyTimeReviewTarget(state);
}

BabyTimeReviewTarget? stoppedBabyTimeReviewTarget(RelayState state) {
  for (var index = state.sessions.length - 1; index >= 0; index--) {
    final session = state.sessions[index];
    if (session.kind == ShiftKind.point &&
        session.end != null &&
        session.autoStopReason != null &&
        !session.careEndReviewed) {
      return BabyTimeReviewTarget._(
        session,
        index,
        state.sessions.length,
        nextSessionStart: index + 1 < state.sessions.length
            ? state.sessions[index + 1].start
            : null,
      );
    }
  }
  return null;
}

bool _sameTime(DateTime? a, DateTime? b) =>
    a == null ? b == null : b != null && a.isAtSameMomentAs(b);

Session _reviewedSession(RelayState state, BabyTimeReviewTarget target) {
  if (state.sessions.length != target.recordCount || state.sessions.isEmpty) {
    throw ArgumentError(
      'This timer changed. Review the latest Baby Time again.',
    );
  }
  final session = state.sessions[target.recordIndex];
  if (session.kind != ShiftKind.point ||
      session.shiftId != target.shiftId ||
      session.baby != target.baby ||
      !session.start.isAtSameMomentAs(target.start) ||
      !_sameTime(session.end, target.originalEnd) ||
      !_sameTime(
        session.firstUnansweredCheckIn,
        target.firstUnansweredCheckIn,
      ) ||
      session.autoStopReason != target.originalStopReason ||
      (target.hasLaterRecords &&
          !_sameTime(
            state.sessions[target.recordIndex + 1].start,
            target.nextSessionStart,
          )) ||
      (target.isStopped &&
          (session.autoStopReason == null || session.careEndReviewed))) {
    throw ArgumentError(
      'This timer changed. Review the latest Baby Time again.',
    );
  }
  return session;
}

DateTime babyTimeReviewLatestEnd(BabyTimeReviewTarget target, DateTime now) {
  final cap = target.start.add(timerBabyAbsoluteLimit);
  var latest = cap.isBefore(now) ? cap : now;
  // Confirmed historical corrections may fill a missing gap, but must stop
  // before the next saved timer so they never overlap or change another timer.
  if (target.nextSessionStart != null &&
      target.nextSessionStart!.isBefore(latest)) {
    latest = target.nextSessionStart!;
  }
  return latest;
}

DateTime suggestedBabyTimeEnd(BabyTimeReviewTarget target, DateTime now) {
  final latest = babyTimeReviewLatestEnd(target, now);
  var suggestion = target.firstUnansweredCheckIn ?? target.originalEnd ?? now;
  if (suggestion.isBefore(target.start)) suggestion = target.start;
  if (suggestion.isAfter(latest)) suggestion = latest;
  return suggestion;
}

/// A suggestion is never written until the person explicitly confirms it.
void finishReviewedBabyTime(
  RelayState state,
  BabyTimeReviewTarget target,
  DateTime actualEnd,
  DateTime now,
) {
  final session = _reviewedSession(state, target);
  if (actualEnd.isBefore(session.start) ||
      actualEnd.isAfter(babyTimeReviewLatestEnd(target, now))) {
    throw ArgumentError(
      'Choose an end time after Baby Time started and before now or its 18-hour limit.',
    );
  }
  session.end = actualEnd;
  session.autoStopReason = null;
  session.careEndReviewed = true;
  session.firstUnansweredCheckIn = null;
  session.lastReminderAt = null;
}

bool canContinueReviewedBabyTime(
  RelayState state,
  BabyTimeReviewTarget target,
  DateTime now,
) {
  try {
    _reviewedSession(state, target);
    return !target.hasLaterRecords &&
        (!target.isStopped ||
            (state.active == null && !now.isBefore(target.originalEnd!))) &&
        !now.isBefore(target.start) &&
        now.isBefore(target.start.add(timerBabyAbsoluteLimit));
  } on ArgumentError {
    return false;
  }
}

/// Used only after an explicit confirmation that care continued through the gap.
void continueReviewedBabyTime(
  RelayState state,
  BabyTimeReviewTarget target,
  DateTime now,
) {
  final session = _reviewedSession(state, target);
  if (target.hasLaterRecords || (target.isStopped && state.active != null)) {
    throw ArgumentError(
      'A newer timer is saved after this Baby Time. Review its recorded end without reopening it.',
    );
  }
  if (now.isBefore(session.start) ||
      (target.isStopped && now.isBefore(target.originalEnd!)) ||
      !now.isBefore(session.start.add(timerBabyAbsoluteLimit))) {
    throw ArgumentError(
      'This Baby Time reached its 18-hour limit. Review its end time, then start a new timer if you are still caring.',
    );
  }
  session.end = null;
  session.autoStopReason = null;
  session.careEndReviewed = false;
  session.lastConfirmedAt = now;
  session.firstUnansweredCheckIn = null;
  session.lastReminderAt = null;
}

void keepRecordedBabyTimeEnd(RelayState state, BabyTimeReviewTarget target) {
  final session = _reviewedSession(state, target);
  if (session.end == null) {
    throw ArgumentError('Baby Time is still running. Choose when care ended.');
  }
  // Keep old historical records intact, including records from earlier limits.
  session.careEndReviewed = true;
}

String babyTimeReviewLabel(RelayState state, BabyTimeReviewTarget target) =>
    target.baby == null || target.baby == Baby.both
    ? 'the children'
    : state.babyName(target.baby!);

String _dateTimeText(DateTime time) =>
    DateFormat.yMMMd().add_jm().format(time.toLocal());

class BabyTimeReviewCard extends StatelessWidget {
  const BabyTimeReviewCard({
    super.key,
    required this.target,
    required this.childLabel,
    required this.canContinue,
    required this.onContinue,
    required this.onChooseEnd,
    required this.onKeepRecordedEnd,
    this.busy = false,
  });

  final BabyTimeReviewTarget target;
  final String childLabel;
  final bool canContinue, busy;
  final VoidCallback onContinue, onChooseEnd, onKeepRecordedEnd;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 16),
    child: Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              target.hasLaterRecords
                  ? 'Review earlier Baby Time'
                  : target.isStopped
                  ? 'When did Baby Time end?'
                  : 'Still taking care of $childLabel?',
              style: Theme.of(context).textTheme.titleLarge
                  ?.copyWith(fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 8),
            Text(
              target.isStopped
                  ? 'Baby Time started ${_dateTimeText(target.start)} and stopped recording at ${_dateTimeText(target.originalEnd!)}. Do you remember when you finished caring?'
                  : 'Baby Time is still recording. If you finished earlier, do you remember when?',
            ),
            const SizedBox(height: 8),
            if (target.firstUnansweredCheckIn != null)
              Text(
                'Scheduled check-in time: ${_dateTimeText(target.firstUnansweredCheckIn!)}. You can use it as a suggested end time or choose another time.',
              ),
            if (!target.isStopped)
              const Text(
                'Missed reminders do not stop Baby Time. It stops automatically after 18 hours.',
              ),
            const SizedBox(height: 12),
            if (canContinue)
              FilledButton(
                key: const ValueKey('baby-time-still-caring'),
                onPressed: busy ? null : onContinue,
                child: Text(
                  target.isStopped
                      ? 'Still caring — include missing time'
                      : 'Still caring — keep going',
                  textAlign: TextAlign.center,
                ),
              ),
            OutlinedButton(
              key: const ValueKey('baby-time-review-end'),
              onPressed: busy ? null : onChooseEnd,
              child: Text(
                target.isStopped
                    ? 'Choose actual end time'
                    : 'Finished earlier',
              ),
            ),
            if (target.isStopped)
              TextButton(
                key: const ValueKey('baby-time-keep-recorded-end'),
                onPressed: busy ? null : onKeepRecordedEnd,
                child: const Text('Keep recorded end'),
              ),
            if (target.hasLaterRecords)
              const Text(
                'A newer timer is saved after this one. You can review when this earlier Baby Time ended without changing your current timer.',
              ),
            if (target.isStopped && !canContinue && !target.hasLaterRecords)
              const Text(
                'Review this timer first. If you are still caring, you can then start a new Baby Time.',
              ),
          ],
        ),
      ),
    ),
  );
}

Future<bool> confirmBabyTimeMissingGap(
  BuildContext context,
  BabyTimeReviewTarget target,
  DateTime now,
) async =>
    await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        scrollable: true,
        title: const Text('Were you caring throughout this time?'),
        content: Text(
          'Continuing will include the missing time from ${_dateTimeText(target.originalEnd!)} to ${_dateTimeText(now)} and keep the original start and children. Only continue if you were caring throughout that gap.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            key: const ValueKey('baby-time-confirm-gap'),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Include gap & continue'),
          ),
        ],
      ),
    ) ??
    false;

Future<DateTime?> showBabyTimeEndReview(
  BuildContext context, {
  required BabyTimeReviewTarget target,
  required DateTime now,
}) => showDialog<DateTime>(
  context: context,
  builder: (_) => BabyTimeEndReviewDialog(target: target, observedAt: now),
);

class BabyTimeEndReviewDialog extends StatefulWidget {
  const BabyTimeEndReviewDialog({
    super.key,
    required this.target,
    required this.observedAt,
  });

  final BabyTimeReviewTarget target;
  final DateTime observedAt;

  @override
  State<BabyTimeEndReviewDialog> createState() =>
      _BabyTimeEndReviewDialogState();
}

class _BabyTimeEndReviewDialogState extends State<BabyTimeEndReviewDialog> {
  late DateTime selected = suggestedBabyTimeEnd(
    widget.target,
    widget.observedAt,
  ).toLocal();
  String? error;
  DateTime get latest =>
      babyTimeReviewLatestEnd(widget.target, widget.observedAt).toLocal();

  Future<void> chooseDate() async {
    final day = await showDatePicker(
      context: context,
      initialDate: selected,
      firstDate: dayStart(widget.target.start.toLocal()),
      lastDate: dayStart(latest),
    );
    if (day != null && mounted) {
      setState(() {
        selected = DateTime(
          day.year,
          day.month,
          day.day,
          selected.hour,
          selected.minute,
        );
        error = null;
      });
    }
  }

  Future<void> chooseTime() async {
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(selected),
    );
    if (time != null && mounted) {
      setState(() {
        selected = DateTime(
          selected.year,
          selected.month,
          selected.day,
          time.hour,
          time.minute,
        );
        error = null;
      });
    }
  }

  void save() {
    if (selected.isBefore(widget.target.start) || selected.isAfter(latest)) {
      setState(
        () => error =
            'Choose an end time between ${_dateTimeText(widget.target.start)} and ${_dateTimeText(latest)}.',
      );
      return;
    }
    Navigator.pop(context, selected);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: const Text('When did you finish caring?'),
    content: SizedBox(
      width: 440,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('Baby Time started ${_dateTimeText(widget.target.start)}.'),
          const SizedBox(height: 12),
          Text(
            widget.target.firstUnansweredCheckIn == null
                ? 'The recorded stop time is a suggestion. Confirm it or choose when you actually finished.'
                : 'The scheduled check-in time is only a suggestion. Confirm it or choose when you actually finished.',
          ),
          if (widget.target.hasLaterRecords) ...[
            const SizedBox(height: 12),
            Text(
              'This Baby Time can end no later than the next timer started at ${_dateTimeText(widget.target.nextSessionStart!)}. Your current timer is unchanged.',
            ),
          ],
          const SizedBox(height: 16),
          OutlinedButton.icon(
            key: const ValueKey('baby-time-end-date'),
            onPressed: chooseDate,
            icon: const Icon(Icons.calendar_today_outlined),
            label: Text(DateFormat.yMMMd().format(selected)),
          ),
          const SizedBox(height: 8),
          OutlinedButton.icon(
            key: const ValueKey('baby-time-end-time'),
            onPressed: chooseTime,
            icon: const Icon(Icons.schedule),
            label: Text(DateFormat.jm().format(selected)),
          ),
          const SizedBox(height: 12),
          Text(
            'No time changes until you save. The latest end you can record is ${_dateTimeText(latest)}.',
          ),
          if (error != null) ...[
            const SizedBox(height: 12),
            Text(
              error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ],
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      FilledButton(
        key: const ValueKey('baby-time-save-end'),
        onPressed: save,
        child: const Text('Save actual end time'),
      ),
    ],
  );
}
