import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:relay/baby_time_review.dart';
import 'package:relay/main.dart' show RelayHome;
import 'package:relay/model.dart';
import 'package:relay/storage.dart';
import 'package:relay/timer_guard.dart';

final _start = DateTime(2026, 12, 7, 11);

RelayState _care({DateTime? start, bool stopped = false}) {
  final beginning = start ?? _start;
  final state = RelayState(childNames: ['One', 'Two']);
  state.start(ShiftKind.point, beginning, baby: Baby.both);
  state.active!.firstUnansweredCheckIn = beginning.add(
    const Duration(hours: 3),
  );
  state.active!.lastReminderAt = beginning.add(const Duration(hours: 3));
  if (stopped) {
    state.finish(
      beginning.add(const Duration(hours: 3, minutes: 15)),
      reason: 'Timer stopped because there was no response within 15 minutes of the check-in.',
    );
  }
  return state;
}

class _CareStore extends RelayStore {
  _CareStore(this.state);
  RelayState state;
  String? expected;
  int saves = 0;

  @override
  Future<RelayState> load() async {
    expected = jsonEncode(state.toJson());
    return RelayState.fromJson(state.toJson());
  }

  @override
  Future<void> save(RelayState value) async {
    if (jsonEncode(state.toJson()) != expected) {
      throw const LocalSaveConflict();
    }
    state = RelayState.fromJson(value.toJson());
    expected = jsonEncode(state.toJson());
    saves++;
  }
}

void main() {
  testWidgets('historical care review keeps current work controls in reach', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final now = DateTime.now();
    final state = _care(
      start: now.subtract(const Duration(hours: 7)),
      stopped: true,
    );
    state.start(ShiftKind.focus, now.subtract(const Duration(minutes: 1)));
    await tester.pumpWidget(
      MaterialApp(home: RelayHome(store: _CareStore(state))),
    );
    await tester.pumpAndSettle();
    expect(find.text('Interruption').hitTestable(), findsOneWidget);
    expect(
      tester.getTopLeft(find.byType(BabyTimeReviewCard)).dy,
      greaterThan(tester.getBottomLeft(find.text('Interruption')).dy),
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  test(
    'a first unanswered check-in is only a suggestion, never a saved finish',
    () {
      final state = _care();
      final before = jsonEncode(state.toJson());
      final target = babyTimeReviewTarget(state)!;
      expect(
        suggestedBabyTimeEnd(target, _start.add(const Duration(hours: 7))),
        _start.add(const Duration(hours: 3)),
      );
      expect(jsonEncode(state.toJson()), before);
      expect(state.active, isNotNull);
    },
  );

  test(
    'confirmed actual finish preserves seven hours and original children',
    () {
      final state = _care();
      final target = babyTimeReviewTarget(state)!;
      final originalChildren = List<Baby>.of(state.active!.careChildren!);
      final now = _start.add(const Duration(hours: 7));
      finishReviewedBabyTime(state, target, now, now);
      expect(state.active, isNull);
      expect(state.sessions.single.start, _start);
      expect(state.sessions.single.end, now);
      expect(state.sessions.single.careChildren, originalChildren);
      expect(state.babySeconds(_start, now), 7 * 3600);
      expect(state.babySeconds(_start, now, baby: Baby.chloe), 7 * 3600);
      final restored = RelayState.fromJson(state.toJson());
      expect(restored.sessions.single.careEndReviewed, isTrue);
      expect(babyTimeReviewTarget(restored), isNull);
    },
  );

  test('actual finish may be earlier than the unanswered reminder', () {
    final state = _care();
    final finish = _start.add(const Duration(hours: 2));
    finishReviewedBabyTime(
      state,
      babyTimeReviewTarget(state)!,
      finish,
      _start.add(const Duration(hours: 7)),
    );
    expect(state.sessions.single.end, finish);
    expect(state.babySeconds(_start, finish), 7200);
  });

  test(
    'legacy stopped care can be explicitly corrected later without opening it',
    () {
      final state = _care(stopped: true);
      final actualEnd = _start.add(const Duration(hours: 7));
      finishReviewedBabyTime(
        state,
        babyTimeReviewTarget(state)!,
        actualEnd,
        actualEnd,
      );
      expect(state.sessions.single.end, actualEnd);
      expect(state.sessions.single.autoStopReason, isNull);
      expect(state.active, isNull);
      expect(state.babySeconds(_start, actualEnd), 7 * 3600);
    },
  );

  test('confirmed gap continuation restores only the latest care record', () {
    final state = _care(stopped: true);
    final now = _start.add(const Duration(hours: 7));
    final target = babyTimeReviewTarget(state)!;
    final beforeChildren = List<Baby>.of(state.sessions.single.careChildren!);
    expect(canContinueReviewedBabyTime(state, target, now), isTrue);
    continueReviewedBabyTime(state, target, now);
    expect(state.sessions, hasLength(1));
    expect(state.active!.start, _start);
    expect(state.active!.careChildren, beforeChildren);
    expect(state.active!.lastConfirmedAt, now);
    expect(state.active!.firstUnansweredCheckIn, isNull);
    expect(state.active!.autoStopReason, isNull);
    expect(state.babySeconds(_start, now), 7 * 3600);
    expect(
      timerGuardSnapshot(state, now)!['nextEventAtMillis'],
      now.add(timerCheckInterval).millisecondsSinceEpoch,
    );
  });

  test('invalid end times leave the record unchanged', () {
    for (final end in [
      _start.subtract(const Duration(minutes: 1)),
      _start.add(const Duration(hours: 8)),
      _start.add(const Duration(hours: 18, minutes: 1)),
    ]) {
      final state = _care(stopped: true);
      final before = jsonEncode(state.toJson());
      expect(
        () => finishReviewedBabyTime(
          state,
          babyTimeReviewTarget(state)!,
          end,
          _start.add(const Duration(hours: 7)),
        ),
        throwsArgumentError,
      );
      expect(jsonEncode(state.toJson()), before);
    }
  });

  test(
    '18-hour cap requires review and never silently accepts a suggestion',
    () {
      final state = _care();
      final now = _start.add(const Duration(hours: 19));
      updateTimerGuard(state, now);
      final target = babyTimeReviewTarget(state)!;
      final recordedEnd = _start.add(timerBabyAbsoluteLimit);
      expect(state.sessions.single.end, recordedEnd);
      expect(state.sessions.single.careEndReviewed, isFalse);
      expect(canContinueReviewedBabyTime(state, target, now), isFalse);
      expect(
        () => continueReviewedBabyTime(state, target, now),
        throwsArgumentError,
      );
      final earlierEnd = _start.add(const Duration(hours: 12));
      finishReviewedBabyTime(state, target, earlierEnd, now);
      expect(state.sessions.single.end, earlierEnd);
      expect(state.sessions.single.careEndReviewed, isTrue);
    },
  );

  test(
    'keeping a recorded end is explicit, persistent, and clears guard notice',
    () {
      final state = _care();
      final now = _start.add(const Duration(hours: 19));
      updateTimerGuard(state, now);
      final end = state.sessions.single.end;
      keepRecordedBabyTimeEnd(state, babyTimeReviewTarget(state)!);
      final reloaded = RelayState.fromJson(state.toJson());
      expect(reloaded.sessions.single.end, end);
      expect(reloaded.sessions.single.autoStopReason, isNotNull);
      expect(reloaded.sessions.single.careEndReviewed, isTrue);
      expect(babyTimeReviewTarget(reloaded), isNull);
      expect(timerGuardSnapshot(reloaded, now), isNull);
    },
  );

  test('old completed 20-hour records are not automatically shortened', () {
    final state = _care();
    state.finish(
      _start.add(const Duration(hours: 20)),
      reason: 'Old 20-hour limit',
    );
    keepRecordedBabyTimeEnd(state, babyTimeReviewTarget(state)!);
    expect(state.sessions.single.end, _start.add(const Duration(hours: 20)));
  });

  test(
    'stale end, reminder, or later-session edits are rejected without mutation',
    () {
      for (final change in ['end', 'reminder', 'session']) {
        final state = _care();
        final target = babyTimeReviewTarget(state)!;
        switch (change) {
          case 'end':
            state.finish(_start.add(const Duration(hours: 4)));
          case 'reminder':
            state.active!.firstUnansweredCheckIn = null;
          case 'session':
            state.start(ShiftKind.focus, _start.add(const Duration(hours: 4)));
        }
        final current = jsonEncode(state.toJson());
        expect(
          () => finishReviewedBabyTime(
            state,
            target,
            _start.add(const Duration(hours: 3)),
            _start.add(const Duration(hours: 7)),
          ),
          throwsArgumentError,
        );
        expect(
          () => continueReviewedBabyTime(
            state,
            target,
            _start.add(const Duration(hours: 7)),
          ),
          throwsArgumentError,
        );
        expect(jsonEncode(state.toJson()), current);
      }
    },
  );

  test(
    'manual ends and other newer timers do not become recovery candidates',
    () {
      final state = _care();
      state.finish(_start.add(const Duration(hours: 4)));
      expect(babyTimeReviewTarget(state), isNull);
      state.sessions.last.autoStopReason = 'Old stop';
      state.sessions.last.careEndReviewed = true;
      expect(babyTimeReviewTarget(state), isNull);
      state.start(ShiftKind.focus, _start.add(const Duration(hours: 5)));
      expect(babyTimeReviewTarget(state), isNull);
    },
  );

  test('a capped review stays available after another timer starts', () {
    final state = _care();
    final atCap = _start.add(timerBabyAbsoluteLimit);
    updateTimerGuard(state, atCap);
    state.start(ShiftKind.focus, atCap.add(const Duration(minutes: 1)));
    final activeBefore = jsonEncode(state.active!.toJson());
    final target = stoppedBabyTimeReviewTarget(state)!;
    expect(target.recordIndex, 0);
    expect(target.hasLaterRecords, isTrue);
    expect(
      canContinueReviewedBabyTime(
        state,
        target,
        atCap.add(const Duration(hours: 1)),
      ),
      isFalse,
    );
    finishReviewedBabyTime(
      state,
      target,
      _start.add(const Duration(hours: 17)),
      atCap.add(const Duration(hours: 1)),
    );
    expect(state.sessions.first.end, _start.add(const Duration(hours: 17)));
    expect(state.sessions.first.careEndReviewed, isTrue);
    expect(jsonEncode(state.active!.toJson()), activeBefore);
  });

  test(
    'historical review cannot extend or reopen care through a newer timer',
    () {
      final state = _care(stopped: true);
      final oldEnd = state.sessions.first.end!;
      state.start(ShiftKind.focus, _start.add(const Duration(hours: 4)));
      final now = _start.add(const Duration(hours: 7));
      final target = stoppedBabyTimeReviewTarget(state)!;
      final unchanged = jsonEncode(state.toJson());
      final nextStart = _start.add(const Duration(hours: 4));
      expect(babyTimeReviewLatestEnd(target, now), nextStart);
      expect(
        () => finishReviewedBabyTime(
          state,
          target,
          nextStart.add(const Duration(minutes: 1)),
          now,
        ),
        throwsArgumentError,
      );
      expect(
        () => continueReviewedBabyTime(state, target, now),
        throwsArgumentError,
      );
      expect(jsonEncode(state.toJson()), unchanged);
      keepRecordedBabyTimeEnd(state, target);
      expect(state.active!.kind, ShiftKind.focus);
      expect(state.sessions.first.end, oldEnd);
      expect(stoppedBabyTimeReviewTarget(state), isNull);
    },
  );

  test('an explicit correction may fill a gap up to the next saved start', () {
    final state = _care(stopped: true);
    final nextStart = _start.add(const Duration(hours: 6));
    state.start(ShiftKind.focus, nextStart);
    final target = stoppedBabyTimeReviewTarget(state)!;
    final work = jsonEncode(state.active!.toJson());
    finishReviewedBabyTime(
      state,
      target,
      nextStart,
      _start.add(const Duration(hours: 7)),
    );
    expect(state.sessions.first.end, nextStart);
    expect(state.babySeconds(_start, nextStart), 6 * 3600);
    expect(jsonEncode(state.active!.toJson()), work);
  });

  test(
    'changing the following start invalidates an open earlier-care review',
    () {
      final state = _care(stopped: true);
      state.start(ShiftKind.focus, _start.add(const Duration(hours: 5)));
      final target = stoppedBabyTimeReviewTarget(state)!;
      final oldWork = state.sessions.last;
      state.sessions[1] = Session(
        shiftId: oldWork.shiftId,
        kind: ShiftKind.focus,
        start: oldWork.start.subtract(const Duration(hours: 1)),
      );
      final before = jsonEncode(state.toJson());
      expect(
        () => finishReviewedBabyTime(
          state,
          target,
          _start.add(const Duration(hours: 5)),
          _start.add(const Duration(hours: 7)),
        ),
        throwsArgumentError,
      );
      expect(jsonEncode(state.toJson()), before);
    },
  );

  test('review acknowledgement reveals an older pending capped session', () {
    final state = _care();
    updateTimerGuard(state, _start.add(timerBabyAbsoluteLimit));
    final secondStart = _start.add(const Duration(days: 2));
    state.start(ShiftKind.point, secondStart, baby: Baby.luca);
    updateTimerGuard(state, secondStart.add(timerBabyAbsoluteLimit));
    expect(stoppedBabyTimeReviewTarget(state)!.recordIndex, 1);
    keepRecordedBabyTimeEnd(state, stoppedBabyTimeReviewTarget(state)!);
    expect(stoppedBabyTimeReviewTarget(state)!.recordIndex, 0);
  });

  testWidgets(
    'returning to seven-hour care asks and preserves the running timer',
    (tester) async {
      final start = DateTime.now().subtract(const Duration(hours: 7));
      final store = _CareStore(_care(start: start));
      await tester.pumpWidget(MaterialApp(home: RelayHome(store: store)));
      await tester.pumpAndSettle();
      expect(find.text('Still taking care of the children?'), findsOneWidget);
      expect(store.state.active, isNotNull);
      expect(
        store.state.babySeconds(start, DateTime.now(), endDay: DateTime.now()),
        greaterThanOrEqualTo(7 * 3600),
      );
      await tester.ensureVisible(
        find.byKey(const ValueKey('baby-time-still-caring')),
      );
      await tester.tap(find.byKey(const ValueKey('baby-time-still-caring')));
      await tester.pumpAndSettle();
      expect(store.state.active!.firstUnansweredCheckIn, isNull);
      expect(store.state.active!.start.isAtSameMomentAs(start), isTrue);
      expect(find.text('Still taking care of the children?'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('cancelling the suggested finish changes no recorded care', (
    tester,
  ) async {
    final start = DateTime.now().subtract(const Duration(hours: 7));
    final store = _CareStore(_care(start: start));
    await tester.pumpWidget(MaterialApp(home: RelayHome(store: store)));
    await tester.pumpAndSettle();
    final before = jsonEncode(store.state.toJson());
    final saves = store.saves;
    await tester.ensureVisible(
      find.byKey(const ValueKey('baby-time-review-end')),
    );
    await tester.tap(find.byKey(const ValueKey('baby-time-review-end')));
    await tester.pumpAndSettle();
    expect(find.text('When did you finish caring?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(jsonEncode(store.state.toJson()), before);
    expect(store.saves, saves);
    expect(store.state.active, isNotNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('saving the suggested finish requires an explicit confirmation', (
    tester,
  ) async {
    final start = DateTime.now().subtract(const Duration(hours: 7));
    final store = _CareStore(_care(start: start));
    await tester.pumpWidget(MaterialApp(home: RelayHome(store: store)));
    await tester.pumpAndSettle();
    final proposed = store.state.active!.firstUnansweredCheckIn!;
    await tester.ensureVisible(
      find.byKey(const ValueKey('baby-time-review-end')),
    );
    await tester.tap(find.byKey(const ValueKey('baby-time-review-end')));
    await tester.pumpAndSettle();
    expect(store.state.active, isNotNull);
    await tester.tap(find.byKey(const ValueKey('baby-time-save-end')));
    await tester.pumpAndSettle();
    expect(store.state.active, isNull);
    expect(store.state.sessions.single.end!.isAtSameMomentAs(proposed), isTrue);
    expect(store.state.sessions.single.careEndReviewed, isTrue);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('cancelled missing-gap continuation preserves the old stop', (
    tester,
  ) async {
    final start = DateTime.now().subtract(const Duration(hours: 7));
    final store = _CareStore(_care(start: start, stopped: true));
    await tester.pumpWidget(MaterialApp(home: RelayHome(store: store)));
    await tester.pumpAndSettle();
    final before = jsonEncode(store.state.toJson());
    await tester.ensureVisible(
      find.byKey(const ValueKey('baby-time-still-caring')),
    );
    await tester.tap(find.byKey(const ValueKey('baby-time-still-caring')));
    await tester.pumpAndSettle();
    expect(find.text('Were you caring throughout this time?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(jsonEncode(store.state.toJson()), before);
    await tester.tap(find.byKey(const ValueKey('baby-time-still-caring')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('baby-time-confirm-gap')));
    await tester.pumpAndSettle();
    expect(store.state.active, isNotNull);
    expect(store.state.sessions, hasLength(1));
    expect(store.state.active!.start.isAtSameMomentAs(start), isTrue);
    expect(
      store.state.babySeconds(start, DateTime.now(), endDay: DateTime.now()),
      greaterThanOrEqualTo(7 * 3600),
    );
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a newer store write while the editor is open is retained', (
    tester,
  ) async {
    final start = DateTime.now().subtract(const Duration(hours: 7));
    final store = _CareStore(_care(start: start));
    await tester.pumpWidget(MaterialApp(home: RelayHome(store: store)));
    await tester.pumpAndSettle();
    await tester.ensureVisible(
      find.byKey(const ValueKey('baby-time-review-end')),
    );
    await tester.tap(find.byKey(const ValueKey('baby-time-review-end')));
    await tester.pumpAndSettle();
    store.state.start(ShiftKind.focus, DateTime.now());
    final newer = jsonEncode(store.state.toJson());
    await tester.tap(find.byKey(const ValueKey('baby-time-save-end')));
    await tester.pumpAndSettle();
    expect(jsonEncode(store.state.toJson()), newer);
    expect(store.state.active!.kind, ShiftKind.focus);
    expect(
      find.text('The widget changed your time. Refresh before trying again.'),
      findsOneWidget,
    );
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('actual end editor supports a different date across midnight', (
    tester,
  ) async {
    final state = _care(start: DateTime(2026, 12, 7, 22));
    final target = babyTimeReviewTarget(state)!;
    DateTime? picked;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: FilledButton(
              onPressed: () async {
                picked = await showBabyTimeEndReview(
                  context,
                  target: target,
                  now: DateTime(2026, 12, 8, 7),
                );
              },
              child: const Text('Review'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Review'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('baby-time-end-date')));
    await tester.pumpAndSettle();
    Navigator.of(tester.element(find.byType(DatePickerDialog)))
        .pop(DateTime(2026, 12, 8));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('baby-time-end-time')));
    await tester.pumpAndSettle();
    Navigator.of(tester.element(find.byType(TimePickerDialog)))
        .pop(const TimeOfDay(hour: 6, minute: 30));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('baby-time-save-end')));
    await tester.pumpAndSettle();
    expect(picked, DateTime(2026, 12, 8, 6, 30));
  });

  testWidgets(
    'an earlier stopped review does not disturb the current work timer',
    (tester) async {
      final start = DateTime.now().subtract(const Duration(hours: 7));
      final state = _care(start: start, stopped: true);
      state.start(
        ShiftKind.focus,
        DateTime.now().subtract(const Duration(hours: 1)),
      );
      final store = _CareStore(state);
      await tester.pumpWidget(MaterialApp(home: RelayHome(store: store)));
      await tester.pumpAndSettle();
      expect(find.text('Review earlier Baby Time'), findsOneWidget);
      expect(find.text('Focus mode'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('baby-time-still-caring')),
        findsNothing,
      );
      final work = jsonEncode(store.state.active!.toJson());
      await tester.ensureVisible(
        find.byKey(const ValueKey('baby-time-keep-recorded-end')),
      );
      await tester.tap(
        find.byKey(const ValueKey('baby-time-keep-recorded-end')),
      );
      await tester.pumpAndSettle();
      expect(store.state.sessions.first.careEndReviewed, isTrue);
      expect(jsonEncode(store.state.active!.toJson()), work);
      expect(find.text('Review earlier Baby Time'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'Baby Time recovery and editor fit a small phone with large text',
    (tester) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final start = DateTime.now().subtract(const Duration(hours: 7));
      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(2)),
            child: child!,
          ),
          home: RelayHome(
            store: _CareStore(_care(start: start, stopped: true)),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.ensureVisible(
        find.byKey(const ValueKey('baby-time-review-end')),
      );
      await tester.tap(find.byKey(const ValueKey('baby-time-review-end')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.ensureVisible(find.text('Cancel'));
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );
}
