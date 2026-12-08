import 'package:flutter_test/flutter_test.dart';
import 'package:relay/model.dart';

void main() {
  test(
    'widget color preferences survive serialization and validate opaque values',
    () {
      final data = RelayState(
        widgetColors: const WidgetColors(baby: 0xFF336655, resume: 0xFFBB4400),
      );
      final copy = RelayState.fromJson(data.toJson());
      expect(copy.widgetColors.baby, 0xFF336655);
      expect(copy.widgetColors.resume, 0xFFBB4400);
      final legacy = data.toJson()..remove('widgetColors');
      expect(
        RelayState.fromJson(legacy).widgetColors.toJson(),
        const WidgetColors().toJson(),
      );
      final invalid = WidgetColors.fromJson({
        'work': -1,
        'baby': 'red',
        'resume': 0x00123456,
      });
      expect(invalid.work, const WidgetColors().work);
      expect(invalid.baby, const WidgetColors().baby);
      expect(invalid.resume, 0xFF123456);
    },
  );

  test(
    'personal-time settings serialize with backwards-compatible defaults',
    () {
      final state = RelayState(
        personalTimeEnabled: true,
        dailyPersonalHours: 4,
      );
      final copy = RelayState.fromJson(state.toJson());
      expect(copy.personalTimeEnabled, isTrue);
      expect(copy.dailyPersonalHours, 4);

      final old = RelayState.fromJson({
        'alerts': false,
        'shifts': <dynamic>[],
        'sessions': <dynamic>[],
      });
      expect(old.personalTimeEnabled, isFalse);
      expect(old.dailyPersonalHours, 3);
    },
  );

  test('inclusive range clips boundaries and preserves childcare totals', () {
    final data = RelayState();
    final from = DateTime(2026, 1, 1), end = DateTime(2026, 3, 1);
    data.start(ShiftKind.focus, DateTime(2025, 12, 31, 23));
    data.toggleInterruption(DateTime(2026, 1, 1));
    data.toggleInterruption(DateTime(2026, 1, 1, 0, 15));
    data.finish(DateTime(2026, 1, 1, 1));
    data.start(ShiftKind.point, DateTime(2026, 3, 1, 23), baby: Baby.both);
    data.finish(DateTime(2026, 3, 2, 1));
    final now = DateTime(2026, 3, 3);
    expect(data.totalWorkSeconds(from, now, endDay: end), 3600);
    expect(data.actualSeconds(from, now, endDay: end), 2700);
    expect(data.lostSeconds(from, now, endDay: end), 900);
    expect(data.babySeconds(from, now, endDay: end), 3600);
    expect(data.babySeconds(from, now, endDay: end, baby: Baby.chloe), 3600);
    expect(data.babySeconds(from, now, endDay: end, baby: Baby.luca), 3600);
  });
  final day = DateTime(2026, 9, 19, 9);
  test('focus subtracts both completed and ongoing interruptions', () {
    final data = RelayState();
    data.start(ShiftKind.focus, day);
    data.toggleInterruption(day.add(const Duration(minutes: 10)));
    expect(data.actualSeconds(day, day.add(const Duration(minutes: 15))), 600);
    data.toggleInterruption(day.add(const Duration(minutes: 20)));
    expect(data.actualSeconds(day, day.add(const Duration(minutes: 30))), 1200);
    expect(data.lostSeconds(day, day.add(const Duration(minutes: 30))), 600);
  });
  test('handoff closes an interruption and cannot double count focus', () {
    final data = RelayState();
    data.start(ShiftKind.focus, day);
    data.toggleInterruption(day.add(const Duration(minutes: 10)));
    data.start(ShiftKind.point, day.add(const Duration(minutes: 20)));
    expect(data.sessions.first.interruption, isNull);
    expect(data.actualSeconds(day, day.add(const Duration(minutes: 40))), 600);
    data.start(ShiftKind.point, day.add(const Duration(minutes: 30)));
    expect(data.sessions.length, 2);
  });
  test('restart preserves active interruption timestamps', () {
    final data = RelayState();
    data.start(ShiftKind.focus, day);
    data.toggleInterruption(day.add(const Duration(minutes: 5)));
    final restored = RelayState.fromJson(data.toJson());
    expect(
      restored.active!.interruption!.start,
      day.add(const Duration(minutes: 5)),
    );
    expect(
      restored.actualSeconds(day, day.add(const Duration(minutes: 20))),
      300,
    );
  });
  test(
    'push extends current block and ripples only conflicting later blocks',
    () {
      final data = RelayState(
        shifts: [
          Shift(
            id: 1,
            kind: ShiftKind.focus,
            start: day,
            end: day.add(const Duration(hours: 1)),
          ),
          Shift(
            id: 2,
            kind: ShiftKind.point,
            start: day.add(const Duration(hours: 1)),
            end: day.add(const Duration(hours: 2)),
          ),
          Shift(
            id: 3,
            kind: ShiftKind.focus,
            start: day.add(const Duration(hours: 3)),
            end: day.add(const Duration(hours: 4)),
          ),
        ],
      );
      data.start(ShiftKind.focus, day);
      data.push();
      expect(data.shifts[0].start, day);
      expect(data.shifts[0].end, day.add(const Duration(minutes: 75)));
      expect(data.shifts[1].start, day.add(const Duration(minutes: 75)));
      expect(data.shifts[1].end, day.add(const Duration(minutes: 135)));
      expect(data.shifts[2].start, day.add(const Duration(hours: 3)));
    },
  );
  test('overlaps rejected but adjacent blocks allowed', () {
    final data = RelayState();
    data.putShift(
      Shift(
        id: 1,
        kind: ShiftKind.focus,
        start: day,
        end: day.add(const Duration(hours: 1)),
      ),
    );
    expect(
      () => data.putShift(
        Shift(
          id: 2,
          kind: ShiftKind.point,
          start: day.add(const Duration(minutes: 45)),
          end: day.add(const Duration(hours: 2)),
        ),
      ),
      throwsArgumentError,
    );
    data.putShift(
      Shift(
        id: 2,
        kind: ShiftKind.point,
        start: day.add(const Duration(hours: 1)),
        end: day.add(const Duration(hours: 2)),
      ),
    );
    expect(data.shifts.length, 2);
  });
  test('midnight sessions are attributed to each local day', () {
    final start = DateTime(2026, 9, 19, 23, 30);
    final data = RelayState();
    data.start(ShiftKind.focus, start);
    data.toggleInterruption(start.add(const Duration(minutes: 20)));
    data.toggleInterruption(start.add(const Duration(minutes: 40)));
    data.finish(start.add(const Duration(hours: 1)));
    expect(
      data.actualSeconds(start, start.add(const Duration(hours: 1))),
      1200,
    );
    expect(
      data.actualSeconds(
        DateTime(2026, 9, 20),
        start.add(const Duration(hours: 1)),
      ),
      1200,
    );
    expect(data.scheduledSeconds(start), 0);
    expect(data.scheduledSeconds(DateTime(2026, 9, 20)), 0);
  });
  test(
    'manual timer runs past a later planned block without inventing a shift',
    () {
      final data = RelayState(
        shifts: [
          Shift(
            id: 1,
            kind: ShiftKind.point,
            start: day.add(const Duration(minutes: 20)),
            end: day.add(const Duration(hours: 1)),
          ),
        ],
      );
      data.start(ShiftKind.focus, day);
      expect(data.activeShift, isNull);
      expect(data.active!.shiftId, 0);
      expect(data.shifts, hasLength(1));
      final restored = RelayState.fromJson(data.toJson());
      expect(restored.activeShift, isNull);
      expect(restored.active!.shiftId, 0);
      expect(
        restored.totalWorkSeconds(day, day.add(const Duration(hours: 2))),
        7200,
      );
      expect(restored.active!.end, isNull);
      expect(restored.shifts, hasLength(1));
    },
  );
  test('manual timers record actual time without adding scheduled minutes', () {
    for (final kind in ShiftKind.values) {
      final data = RelayState()..start(kind, day, baby: Baby.both);
      expect(data.active!.shiftId, 0);
      expect(data.activeShift, isNull);
      expect(data.shifts, isEmpty);
      data.push();
      expect(data.shifts, isEmpty);
      expect(data.scheduledSeconds(day), 0);
      data.finish(day.add(const Duration(hours: 7)));
      expect(
        kind == ShiftKind.focus
            ? data.totalWorkSeconds(day, day.add(const Duration(hours: 7)))
            : data.babySeconds(day, day.add(const Duration(hours: 7))),
        25200,
      );
    }
  });
  test('timer associates only with a matching planned shift', () {
    final data = RelayState(
      shifts: [
        Shift(
          id: 1,
          kind: ShiftKind.focus,
          start: day,
          end: day.add(const Duration(hours: 1)),
        ),
      ],
    );
    data.start(ShiftKind.point, day, baby: Baby.chloe);
    expect(data.active!.shiftId, 0);
    expect(data.activeShift, isNull);
    data.start(ShiftKind.focus, day.add(const Duration(minutes: 10)));
    expect(data.active!.shiftId, 1);
    expect(data.activeShift, same(data.shifts.single));
    expect(data.shifts, hasLength(1));
  });
  test('adding a plan does not silently assign a running manual timer', () {
    final data = RelayState()..start(ShiftKind.point, day, baby: Baby.chloe);
    data.putShift(
      Shift(
        id: 1,
        kind: ShiftKind.point,
        start: day,
        end: day.add(const Duration(hours: 1)),
      ),
    );
    data.start(
      ShiftKind.point,
      day.add(const Duration(minutes: 5)),
      baby: Baby.chloe,
    );
    expect(data.sessions, hasLength(1));
    expect(data.active!.start, day);
    expect(data.activeShift, isNull);
    expect(data.active!.shiftId, 0);
  });
  test(
    'old schedule records and session links stay unchanged after restart',
    () {
      final data = RelayState(
        shifts: [
          Shift(
            id: 7,
            kind: ShiftKind.point,
            start: day,
            end: day.add(const Duration(hours: 1)),
          ),
        ],
        sessions: [
          Session(
            shiftId: 7,
            kind: ShiftKind.point,
            start: day,
            baby: Baby.both,
          ),
        ],
      );
      final restored = RelayState.fromJson(data.toJson());
      expect(restored.active!.shiftId, 7);
      expect(restored.activeShift!.id, 7);
      expect(restored.shifts.single.toJson(), data.shifts.single.toJson());
    },
  );
  test('manual sentinel cannot attach to an imported zero-id block', () {
    final data = RelayState(
      shifts: [
        Shift(
          id: 0,
          kind: ShiftKind.focus,
          start: day,
          end: day.add(const Duration(hours: 1)),
        ),
      ],
      sessions: [Session(shiftId: 0, kind: ShiftKind.focus, start: day)],
    );
    expect(data.activeShift, isNull);
  });
  test('deleting schedule does not erase actual focus history', () {
    final data = RelayState();
    data.start(ShiftKind.focus, day);
    data.finish(day.add(const Duration(minutes: 20)));
    data.shifts.clear();
    expect(data.actualSeconds(day, day.add(const Duration(hours: 1))), 1200);
    expect(data.scheduledSeconds(day), 0);
  });
  test('baby handoff splits time by child and survives restart', () {
    final data = RelayState();
    data.start(ShiftKind.point, day, baby: Baby.chloe);
    data.start(
      ShiftKind.point,
      day.add(const Duration(minutes: 20)),
      baby: Baby.luca,
    );
    final restored = RelayState.fromJson(data.toJson());
    final now = day.add(const Duration(minutes: 35));
    expect(restored.active!.baby, Baby.luca);
    expect(restored.babySeconds(day, now, baby: Baby.chloe), 1200);
    expect(restored.babySeconds(day, now, baby: Baby.luca), 900);
    expect(restored.babySeconds(day, now), 2100);
    expect(restored.totalWorkSeconds(day, now), 0);
    restored.start(ShiftKind.point, now, baby: Baby.luca);
    expect(restored.sessions.length, 2);
  });
  test('old childcare records remain unassigned without losing history', () {
    final data = RelayState();
    data.start(ShiftKind.point, day);
    final json = data.toJson();
    json['version'] = 1;
    for (final session in json['sessions']) {
      session.remove('baby');
    }
    final restored = RelayState.fromJson(json);
    final now = day.add(const Duration(minutes: 20));
    expect(restored.babySeconds(day, now, unassignedOnly: true), 1200);
    expect(restored.babySeconds(day, now, baby: Baby.chloe), 0);
  });
  test('total work includes interruptions, but excludes baby time', () {
    final data = RelayState();
    data.start(ShiftKind.focus, day);
    data.toggleInterruption(day.add(const Duration(minutes: 10)));
    final during = day.add(const Duration(minutes: 15));
    expect(data.totalWorkSeconds(day, during), 900);
    expect(data.actualSeconds(day, during), 600);
    expect(data.lostSeconds(day, during), 300);
    data.start(
      ShiftKind.point,
      day.add(const Duration(minutes: 20)),
      baby: Baby.luca,
    );
    final now = day.add(const Duration(minutes: 40));
    expect(data.totalWorkSeconds(day, now), 1200);
    expect(data.babySeconds(day, now, baby: Baby.luca), 1200);
  });
  test('baby time spanning midnight is split across local days', () {
    final start = DateTime(2026, 9, 19, 23, 45);
    final data = RelayState();
    data.start(ShiftKind.point, start, baby: Baby.chloe);
    final now = start.add(const Duration(minutes: 30));
    expect(data.babySeconds(start, now, baby: Baby.chloe), 900);
    expect(data.babySeconds(now, now, baby: Baby.chloe), 900);
  });
  test('both records shared time and includes it for each child', () {
    final data = RelayState();
    data.start(ShiftKind.point, day, baby: Baby.both);
    final now = day.add(const Duration(minutes: 30));
    expect(data.babySeconds(day, now), 1800);
    expect(data.babySeconds(day, now, baby: Baby.both), 1800);
    expect(data.babySeconds(day, now, baby: Baby.chloe), 1800);
    expect(data.babySeconds(day, now, baby: Baby.luca), 1800);
  });
  test('a third child is named, tracked, and restored', () {
    final data = RelayState(childNames: ['Ava', 'Noah', 'Mia']);
    data.start(ShiftKind.point, day, baby: Baby.child3);
    final restored = RelayState.fromJson(data.toJson());
    final now = day.add(const Duration(minutes: 12));
    expect(restored.childNames, ['Ava', 'Noah', 'Mia']);
    expect(restored.babyName(Baby.child3), 'Mia');
    expect(restored.availableBabies, [
      Baby.chloe,
      Baby.luca,
      Baby.child3,
      Baby.both,
    ]);
    expect(restored.babySeconds(day, now, baby: Baby.child3), 720);
  });
}
