import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:relay/main.dart';
import 'package:relay/model.dart';
import 'package:relay/storage.dart';

class MemoryStore extends RelayStore {
  RelayState state = RelayState();
  bool fail = false;
  @override
  Future<RelayState> load() async => RelayState.fromJson(state.toJson());
  @override
  Future<void> save(RelayState value) async {
    if (fail) throw StateError('disk full');
    state = RelayState.fromJson(value.toJson());
  }
}

void main() {
  for (final kind in ShiftKind.values) {
    testWidgets('manual $kind shows a timer without a planned handoff', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final store = MemoryStore();
      store.state.start(
        kind,
        DateTime.now().subtract(const Duration(minutes: 20)),
        baby: Baby.chloe,
      );
      await tester.pumpWidget(MaterialApp(home: RelayHome(store: store)));
      await tester.pumpAndSettle();
      expect(find.text('CURRENT TIMER'), findsOneWidget);
      expect(find.text('CURRENT SHIFT'), findsNothing);
      expect(find.text('No scheduled end time'), findsOneWidget);
      expect(find.textContaining('Scheduled handoff'), findsNothing);
      expect(find.text('Push 15 Mins'), findsNothing);
      expect(store.state.shifts, isEmpty);
      await tester.ensureVisible(find.text('End timer'));
      await tester.tap(find.text('End timer'));
      await tester.pumpAndSettle();
      expect(store.state.active, isNull);
      expect(store.state.shifts, isEmpty);
      expect(store.state.sessions.single.end, isNotNull);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    });
  }
  testWidgets('planned focus shows its assigned handoff and extension', (
    tester,
  ) async {
    final now = DateTime.now();
    final store = MemoryStore();
    store.state.putShift(
      Shift(
        id: 1,
        kind: ShiftKind.focus,
        start: now.subtract(const Duration(minutes: 20)),
        end: now.add(const Duration(minutes: 40)),
      ),
    );
    store.state.start(ShiftKind.focus, now);
    await tester.pumpWidget(MaterialApp(home: RelayHome(store: store)));
    await tester.pumpAndSettle();
    expect(find.text('CURRENT SHIFT'), findsOneWidget);
    expect(find.text('CURRENT TIMER'), findsNothing);
    expect(find.textContaining('Scheduled handoff at'), findsOneWidget);
    expect(find.text('Push 15 Mins'), findsOneWidget);
    expect(find.text('End shift'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });
  testWidgets('a due check-in can be confirmed inside the app', (tester) async {
    final store = MemoryStore();
    store.state.start(
      ShiftKind.focus,
      DateTime.now().subtract(const Duration(hours: 3, minutes: 1)),
    );
    await tester.pumpWidget(MaterialApp(home: RelayHome(store: store)));
    await tester.pumpAndSettle();
    expect(find.text('Are you still working?'), findsOneWidget);
    await tester.ensureVisible(find.text('Yes, keep going'));
    await tester.tap(find.text('Yes, keep going'));
    await tester.pumpAndSettle();
    expect(store.state.active, isNotNull);
    expect(store.state.active!.firstUnansweredCheckIn, isNull);
    expect(store.state.active!.lastConfirmedAt, isNotNull);
    expect(find.text('Are you still working?'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'opening an expired timer records and explains the 20-hour stop',
    (tester) async {
      final store = MemoryStore();
      final now = DateTime.now();
      final start = now.subtract(const Duration(hours: 21));
      store.state.start(ShiftKind.focus, start);
      store.state.active!.lastConfirmedAt = now.subtract(
        const Duration(hours: 1),
      );
      await tester.pumpWidget(MaterialApp(home: RelayHome(store: store)));
      await tester.pumpAndSettle();
      expect(store.state.active, isNull);
      expect(
        store.state.sessions.last.end,
        start.add(const Duration(hours: 20)),
      );
      expect(
        find.text('Timer stopped after the 20-hour time limit.'),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('phone dashboard keeps both shift choices above the fold', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        home: RelayHome(store: MemoryStore(), onMenu: () {}),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('relay-brand-logo')), findsOneWidget);
    expect(find.text('Start Focus').hitTestable(), findsOneWidget);
    expect(find.text('Baby Time').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('phone flow: focus, interrupt, resume, handoff, metrics', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final store = MemoryStore();
    await tester.pumpWidget(MaterialApp(home: RelayHome(store: store)));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Start Focus'));
    await tester.tap(find.text('Start Focus'));
    await tester.pumpAndSettle();
    expect(find.text('Focus mode'), findsOneWidget);
    await tester.ensureVisible(find.text('Interruption'));
    await tester.tap(find.text('Interruption'));
    await tester.pumpAndSettle();
    expect(find.text('Interrupted'), findsNWidgets(2));
    expect(store.state.active!.interruption, isNotNull);
    await tester.tap(find.text('Resume Focus'));
    await tester.pumpAndSettle();
    expect(store.state.active!.interruption, isNull);
    await tester.ensureVisible(find.text('Baby Time'));
    await tester.tap(find.text('Baby Time'));
    await tester.pumpAndSettle();
    expect(store.state.active!.kind, ShiftKind.focus);
    await tester.tap(find.text('Baby 1'));
    await tester.pumpAndSettle();
    expect(store.state.active!.kind, ShiftKind.point);
    expect(store.state.active!.baby, Baby.chloe);
    expect(find.text('Taking care of Baby 1. Be here, fully.'), findsOneWidget);
    await tester.ensureVisible(find.text('Baby Time'));
    await tester.tap(find.text('Baby Time'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Baby 2'));
    await tester.pumpAndSettle();
    expect(store.state.active!.baby, Baby.luca);
    await tester.ensureVisible(find.text('Baby Time'));
    await tester.tap(find.text('Baby Time'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('All children'));
    await tester.tap(find.text('All children'));
    await tester.pumpAndSettle();
    expect(store.state.active!.baby, Baby.both);
    await tester.tap(find.text('Insights'));
    await tester.pumpAndSettle();
    expect(find.text('Focus, planned & lived'), findsOneWidget);
    expect(find.text('Total work time'), findsOneWidget);
    expect(find.text('Baby 1'), findsOneWidget);
    expect(find.text('Baby 2'), findsOneWidget);
    await tester.ensureVisible(find.text('All time'));
    await tester.tap(find.text('All time'));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<ChoiceChip>(find.widgetWithText(ChoiceChip, 'All time'))
          .selected,
      isTrue,
    );
    await tester.tap(find.text('Choose dates'));
    await tester.pumpAndSettle();
    expect(find.byType(DateRangePickerDialog), findsOneWidget);
    await tester.tap(find.byTooltip('Close'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });
  testWidgets('failed writes roll back the active mode', (tester) async {
    final store = MemoryStore()..fail = true;
    await tester.pumpWidget(MaterialApp(home: RelayHome(store: store)));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Start Focus'));
    await tester.tap(find.text('Start Focus'));
    await tester.pumpAndSettle();
    expect(
      find.text('Could not save this change. Please try again.'),
      findsOneWidget,
    );
    expect(find.text('Ready when you are.'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('active focus keeps interruption and account menu visible', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final store = MemoryStore();
    store.state.start(ShiftKind.focus, DateTime.now());

    await tester.pumpWidget(
      MaterialApp(
        home: RelayHome(store: store, onMenu: () {}),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Interruption').hitTestable(), findsOneWidget);
    expect(find.byTooltip('Settings'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Insights supports Yesterday and adjacent date arrows', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(MaterialApp(home: RelayHome(store: MemoryStore())));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Insights'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Yesterday'));
    await tester.pumpAndSettle();

    expect(
      tester
          .widget<ChoiceChip>(find.widgetWithText(ChoiceChip, 'Yesterday'))
          .selected,
      isTrue,
    );
    expect(find.byTooltip('Previous Insights date'), findsOneWidget);
    expect(find.byTooltip('Next Insights date'), findsOneWidget);
    await tester.tap(find.byTooltip('Previous Insights date'));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<ChoiceChip>(find.widgetWithText(ChoiceChip, 'Yesterday'))
          .selected,
      isFalse,
    );
    await tester.tap(find.byTooltip('Next Insights date'));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<ChoiceChip>(find.widgetWithText(ChoiceChip, 'Yesterday'))
          .selected,
      isTrue,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('choosing a start time immediately opens end time', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(MaterialApp(home: RelayHome(store: MemoryStore())));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Schedule'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Add a shift'));
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('Start\n'));
    await tester.pumpAndSettle();
    expect(find.byType(TimePickerDialog), findsOneWidget);
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    expect(find.byType(TimePickerDialog), findsOneWidget);
    expect(find.text('Choose end time'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
