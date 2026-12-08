import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:relay/home_widget.dart';
import 'package:relay/cloud.dart';
import 'package:relay/model.dart';
import 'package:relay/storage.dart';
import 'package:relay/widget_background.dart';
import 'package:supabase_flutter/supabase_flutter.dart' hide Session;

class _PendingCloudStore extends CloudStore {
  _PendingCloudStore()
    : super(
        SupabaseClient('https://relay.example.invalid', 'test-key'),
        'owner-id',
        ['Baby 1'],
      );
  RelayState state = RelayState();
  int syncCalls = 0;
  bool blocked = false;
  @override
  Future<RelayState> load() async => RelayState.fromJson(state.toJson());
  @override
  Future<void> save(RelayState value) async {
    state = RelayState.fromJson(value.toJson());
    syncStatus.value = CloudSyncStatus(
      phase: blocked ? CloudSyncPhase.conflict : CloudSyncPhase.pending,
      pending: true,
    );
  }

  @override
  Future<bool> hasPendingChanges() async => true;
  @override
  Future<void> synchronize() async {
    syncCalls++;
    throw StateError('A timer tap must not wait for a network sync');
  }
}

class _BackgroundStore extends RelayStore {
  RelayState state = RelayState();
  int saves = 0;
  bool failSave = false;

  @override
  Future<RelayState> load() async => RelayState.fromJson(state.toJson());

  @override
  Future<void> save(RelayState state) async {
    saves++;
    if (failSave) throw StateError('Disk write was not acknowledged');
    this.state = RelayState.fromJson(state.toJson());
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('app.relay.relay/widget_background');
  late _BackgroundStore store;
  Map<String, dynamic>? job;
  late List<Map<String, dynamic>> completions;

  Map<String, dynamic> action(String kind, String id) {
    final snapshot = widgetSnapshot(store.state, 'local', DateTime.now());
    return {
      'context': 'local',
      'action': kind,
      'requestId': id,
      'expectedStatus': snapshot['status'],
      'sessionStart': snapshot['sessionStart'],
    };
  }

  Future<void> run() => runWidgetBackground(
    openStore: (context) async {
      expect(context, 'local');
      return store;
    },
  );

  setUp(() {
    store = _BackgroundStore();
    job = null;
    completions = [];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          switch (call.method) {
            case 'getAction':
              return job;
            case 'complete':
              completions.add(Map<String, dynamic>.from(call.arguments as Map));
              return null;
            default:
              throw StateError('Unexpected method ${call.method}');
          }
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test(
    'headless work, interruption and end save without mounting UI',
    () async {
      job = action('work', 'work-1');
      await run();
      expect(store.state.active?.kind, ShiftKind.focus);
      expect(store.state.shifts, isEmpty);
      expect(store.state.activeShift, isNull);
      expect(completions.last['success'], isTrue);
      expect((completions.last['snapshot'] as Map)['status'], 'work');
      final guard = (completions.last['snapshot'] as Map)['guard'] as Map;
      expect(guard['responseRequired'], isTrue);
      expect(guard['maxDurationHours'], 20);

      job = action('interruption', 'interruption-1');
      await run();
      expect(store.state.active?.interruption, isNotNull);
      expect(completions.last['success'], isTrue);
      expect((completions.last['snapshot'] as Map)['running'], isTrue);

      job = action('end', 'end-1');
      await run();
      expect(store.state.active, isNull);
      expect(store.state.sessions.single.interruptions.single.end, isNotNull);
      expect(completions.last['success'], isTrue);
      expect((completions.last['snapshot'] as Map)['status'], 'idle');
      expect(store.saves, 3);
      expect(completions, hasLength(3));
      expect(store.state.lastWidgetRequestId, 'end-1');
      expect(store.state.shifts, isEmpty);
    },
  );

  for (final babyIndex in [0, -1]) {
    test(
      'headless Baby Time $babyIndex starts without planning a shift',
      () async {
        job = {
          ...action('baby', 'manual-baby-$babyIndex'),
          'babyIndex': babyIndex,
        };
        await run();
        expect(completions.single['success'], isTrue);
        expect(store.state.active?.kind, ShiftKind.point);
        expect(
          store.state.active?.baby,
          babyIndex == -1 ? Baby.both : Baby.chloe,
        );
        expect(store.state.shifts, isEmpty);
        expect(store.state.activeShift, isNull);
        final snapshot = completions.single['snapshot'] as Map;
        expect(snapshot['status'], 'baby');
        expect((snapshot['guard'] as Map)['responseRequired'], isFalse);
        expect((snapshot['guard'] as Map)['maxDurationHours'], 18);
        expect(store.saves, 1);
      },
    );
  }

  test('a retried receipt never toggles or saves a second time', () async {
    store.state.start(ShiftKind.focus, DateTime.now());
    job = action('interruption', 'same-request');
    await run();
    final original = store.state.active!.interruption!.start;
    await run();
    expect(store.state.active!.interruption!.start, original);
    expect(store.state.active!.interruptions, hasLength(1));
    expect(store.saves, 1);
    expect(completions, hasLength(2));
    expect(completions.every((result) => result['success'] == true), isTrue);
  });

  for (final baby in [Baby.chloe, Baby.both]) {
    test('headless guard keeps seven-hour $baby care running', () async {
      final now = DateTime.now();
      final start = now.subtract(const Duration(hours: 7));
      store.state.start(ShiftKind.point, start, baby: baby);
      expect(store.state.shifts, isEmpty);
      expect(store.state.activeShift, isNull);
      store.state.active!
        ..firstUnansweredCheckIn = start.add(const Duration(hours: 3))
        ..lastReminderAt = start.add(const Duration(hours: 3));
      final children = store.state.active!.careChildren;
      job = action('guard', 'baby-missed-check-$baby');
      await run();
      expect(completions.single['success'], isTrue);
      expect(store.state.active, isNotNull);
      expect(store.state.active!.careChildren, children);
      final snapshot = completions.single['snapshot'] as Map;
      expect(snapshot['status'], 'baby');
      expect(
        snapshot['elapsedSeconds'],
        inInclusiveRange(7 * 3600, 7 * 3600 + 5),
      );
      expect((snapshot['guard'] as Map)['responseRequired'], isFalse);
      expect((snapshot['guard'] as Map)['maxDurationHours'], 18);
      expect(store.state.shifts, isEmpty);
      expect(store.saves, 1);
    });
  }

  test(
    'headless late baby guard saves the eighteen-hour cap for review',
    () async {
      final start = DateTime.now().subtract(const Duration(hours: 19));
      store.state.start(ShiftKind.point, start, baby: Baby.both);
      store.state.active!
        ..firstUnansweredCheckIn = start.add(const Duration(hours: 3))
        ..lastReminderAt = start.add(const Duration(hours: 15));
      job = action('guard', 'baby-cap-review');
      await run();
      expect(completions.single['success'], isTrue);
      expect(store.state.active, isNull);
      expect(
        store.state.sessions.single.end!.isAtSameMomentAs(
          start.add(const Duration(hours: 18)),
        ),
        isTrue,
      );
      expect(store.state.sessions.single.careEndReviewed, isFalse);
      expect(
        (completions.single['snapshot'] as Map)['message'],
        contains('review when care ended'),
      );
      expect(store.saves, 1);
    },
  );

  test('an unacknowledged save never publishes the mutated snapshot', () async {
    store.failSave = true;
    job = action('work', 'unconfirmed');
    await run();
    expect(store.state.active, isNull);
    expect(store.state.lastWidgetRequestId, isNull);
    expect(completions.single['success'], isFalse);
    expect(completions.single.containsKey('snapshot'), isFalse);
    expect(completions.single['error'], contains('Could not confirm the save'));
  });

  test('malformed and unknown contexts never open storage', () async {
    var opened = false;
    Future<RelayStore> unexpectedStore(String _) async {
      opened = true;
      return store;
    }

    job = {'context': 'local', 'action': 'work'};
    await runWidgetBackground(openStore: unexpectedStore);
    expect(opened, isFalse);
    expect(completions.single['success'], isFalse);

    job = {'context': 'not-an-account', 'action': 'work', 'requestId': 'bad'};
    await runWidgetBackground(openStore: unexpectedStore);
    expect(opened, isFalse);
    expect(completions.last['success'], isFalse);
    expect(store.saves, 0);
  });

  test('cloud timer taps acknowledge local saves and schedule sync without awaiting it', () async {
    final cloud = _PendingCloudStore();
    addTearDown(cloud.client.dispose);
    final snapshot = widgetSnapshot(
      cloud.state,
      'cloud:owner-id',
      DateTime.now(),
    );
    job = {
      'context': 'cloud:owner-id',
      'action': 'work',
      'requestId': 'cloud-offline-work',
      'expectedStatus': snapshot['status'],
      'sessionStart': snapshot['sessionStart'],
    };
    await runWidgetBackground(openStore: (_) async => cloud);
    expect(cloud.state.active?.kind, ShiftKind.focus);
    expect(cloud.syncCalls, 0);
    expect(completions.single['success'], isTrue);
    expect(completions.single['syncPending'], isTrue);
    expect(completions.single['syncBlocked'], isFalse);
    expect(completions.single['error'], contains('Saved on this device'));
  });

  test('conflicted offline saves remain successful while automatic syncing stays blocked', () async {
    final cloud = _PendingCloudStore()..blocked = true;
    addTearDown(cloud.client.dispose);
    final snapshot = widgetSnapshot(
      cloud.state,
      'cloud:owner-id',
      DateTime.now(),
    );
    job = {
      'context': 'cloud:owner-id',
      'action': 'work',
      'requestId': 'cloud-conflict-work',
      'expectedStatus': snapshot['status'],
      'sessionStart': snapshot['sessionStart'],
    };
    await runWidgetBackground(openStore: (_) async => cloud);
    expect(completions.single['success'], isTrue);
    expect(completions.single['syncPending'], isTrue);
    expect(completions.single['syncBlocked'], isTrue);
    expect(cloud.syncCalls, 0);
  });
}
