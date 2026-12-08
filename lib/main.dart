import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:url_launcher/url_launcher.dart';

import 'alerts.dart';
import 'baby_time_review.dart';
import 'app_theme.dart';
import 'model.dart';
import 'storage.dart';
import 'time_pies.dart';
import 'trends.dart';
import 'account.dart';
import 'account_session_guard.dart';
import 'cloud.dart';
import 'cloud_sync_ui.dart';
import 'cloud_sync_background.dart';
import 'connection_events.dart';
import 'diagnostics.dart';
import 'experience.dart';
import 'rating_prompt.dart';
import 'home_widget.dart';
import 'widget_background.dart';
import 'timer_guard.dart';

import 'package:supabase_flutter/supabase_flutter.dart' hide Session;

const ink = Color(0xFF24232C),
    muted = Color(0xFF73727C),
    paper = Color(0xFFF7F7F2);
const violet = Color(0xFF6450CA),
    paleViolet = Color(0xFFEEEBFC),
    green = Color(0xFFDDEAAD),
    amber = Color(0xFFF3C879);
String clockText(int seconds) =>
    '${(seconds ~/ 3600).toString().padLeft(2, '0')}:${((seconds ~/ 60) % 60).toString().padLeft(2, '0')}:${(seconds % 60).toString().padLeft(2, '0')}';
String durationText(int seconds) => seconds < 60
    ? '${seconds}s'
    : seconds < 3600
    ? '${seconds ~/ 60}m'
    : '${seconds ~/ 3600}h ${seconds ~/ 60 % 60}m';
String timeText(DateTime d) => DateFormat.jm().format(d);

Future<void> main() async {
  final launch = Stopwatch()..start();
  WidgetsFlutterBinding.ensureInitialized();
  // Preferences and optional monitoring must not make tracking unavailable.
  try {
    await RelayThemeController.instance.load().timeout(
      const Duration(seconds: 2),
    );
  } catch (_) {
    // System appearance remains the fallback when device storage is unavailable.
  }
  await Supabase.initialize(
    url: relaySupabaseUrl,
    publishableKey: relayPublishableKey,
  );
  runApp(const RelayApp());
  WidgetsBinding.instance.addPostFrameCallback((_) {
    final startupDuration = launch.elapsed;
    // Reporting starts after the UI is usable and never delays its first frame.
    unawaited(() async {
      try {
        await RelayDiagnostics.instance.initialize();
        RelayDiagnostics.instance.recordSlowOperation(
          'launch',
          startupDuration,
        );
      } catch (_) {
        // Optional monitoring cannot prevent access to the app or its timers.
      }
    }());
  });
}

Future<bool> _hasExistingRelayActivity() async {
  if (Supabase.instance.client.auth.currentUser != null) return true;
  try {
    final records = await RelayStore().load();
    return records.sessions.isNotEmpty || records.shifts.isNotEmpty;
  } catch (_) {
    // A returning user's unavailable records should not be covered by a guide.
    return true;
  }
}

@pragma('vm:entry-point')
Future<void> relayWidgetBackground() => runWidgetBackground();

@pragma('vm:entry-point')
Future<void> relayCloudSyncBackground() => runCloudSyncBackground();

class RelayApp extends StatelessWidget {
  const RelayApp({super.key});
  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: RelayThemeController.instance,
    builder: (context, _) => MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'Relay • A little more balance',
      theme: relayTheme(Brightness.light),
      darkTheme: relayTheme(Brightness.dark),
      themeMode: RelayThemeController.instance.mode,
      home: RelayExperienceHost(
        hasExistingActivity: _hasExistingRelayActivity,
        child: const AccountGate(),
      ),
    ),
  );
}

class RelayHome extends StatefulWidget {
  const RelayHome({
    super.key,
    this.store,
    this.alerts,
    this.readOnly = false,
    this.onMenu,
    this.homeWidget,
    this.ratingPrompter,
    this.observationTime,
  });
  final bool readOnly;
  final RelayStore? store;
  final ShiftAlerts? alerts;
  final VoidCallback? onMenu;
  final RelayHomeWidget? homeWidget;
  final RelayRatingPrompter? ratingPrompter;

  /// Read-only reports are snapshots, so active sessions stop at fetch time.
  final DateTime? observationTime;
  @override
  State<RelayHome> createState() => _RelayHomeState();
}

class _RelayHomeState extends State<RelayHome> with WidgetsBindingObserver {
  ColorScheme get colors => Theme.of(context).colorScheme;
  Color get ink => colors.onSurface;
  Color get muted => colors.onSurfaceVariant;
  Color get paper => colors.surface;
  Color get paleViolet => colors.primaryContainer;
  Color get violet => colors.primary;
  Color get interruptionInk =>
      colors.brightness == Brightness.dark ? amber : const Color(0xFF985E00);
  Color get careInk => colors.brightness == Brightness.dark
      ? const Color(0xFFBCD88E)
      : const Color(0xFF789638);
  late final store = widget.store ?? RelayStore();
  late final alerts = widget.alerts ?? ShiftAlerts();
  late final homeWidget = widget.homeWidget ?? RelayHomeWidget.instance;
  late final ratingPrompter = widget.ratingPrompter ?? RelayRatingPrompter();
  String get widgetContext =>
      store is CloudStore ? 'cloud:${(store as CloudStore).userId}' : 'local';
  bool refreshWhenIdle = false;
  StreamSubscription<void>? widgetUpdates;
  StreamSubscription<void>? connectionUpdates;
  StreamSubscription<AuthState>? syncAuthUpdates;
  Timer? syncRetry;
  bool syncingCloud = false, householdScopeChanged = false;
  RelayState data = RelayState();
  bool loading = true, busy = false, loadFailed = false;
  String? error;
  int page = 0;
  DateTime now = DateTime.now(), selectedDay = dayStart(DateTime.now());
  DateTimeRange? insightsRange;
  bool insightsAllTime = false;
  Timer? timer;
  @override
  void initState() {
    super.initState();
    now = widget.observationTime?.toLocal() ?? DateTime.now();
    WidgetsBinding.instance.addObserver(this);
    if (store is CloudStore && !widget.readOnly) {
      connectionUpdates = connectionRestoredEvents().listen(
        (_) => unawaited(syncCloud()),
      );
      syncAuthUpdates = (store as CloudStore).client.auth.onAuthStateChange
          .listen((event) {
            if (event.event == AuthChangeEvent.tokenRefreshed ||
                event.event == AuthChangeEvent.signedIn) {
              unawaited(syncCloud());
            }
          }, onError: (Object _) {});
      syncRetry = Timer.periodic(const Duration(seconds: 30), (_) {
        if (WidgetsBinding.instance.lifecycleState == null ||
            WidgetsBinding.instance.lifecycleState ==
                AppLifecycleState.resumed) {
          unawaited(syncCloud());
        }
      });
    }
    if (!widget.readOnly) {
      widgetUpdates = homeWidget.updates.listen((_) {
        if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
        if (busy || loading) {
          refreshWhenIdle = true;
        } else {
          load();
        }
      });
    }
    load();
    if (widget.observationTime == null) {
      timer = Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) setState(() => now = DateTime.now());
        if (mounted &&
            !loading &&
            !busy &&
            !loadFailed &&
            !widget.readOnly &&
            ModalRoute.of(context)?.isCurrent == true &&
            data.active != null) {
          final guard = timerGuardSnapshot(data, now);
          final next = guard?['nextEventAtMillis'] as int?;
          if (next != null && now.millisecondsSinceEpoch >= next) {
            change(() => updateTimerGuard(data, now));
          }
        }
      });
    }
  }

  Future<void> load({bool silent = false}) async {
    final loadTime = Stopwatch()..start();
    setState(() {
      if (silent) {
        busy = true;
      } else {
        loading = true;
      }
      refreshWhenIdle = false;
      loadFailed = false;
      error = null;
      householdScopeChanged = false;
    });
    try {
      data = await store.load();
      if (widget.readOnly && widget.observationTime != null) {
        // Historical cloud copies may contain an open timer from an offline
        // device. Apply its safety limits to a display copy, never the source.
        data = RelayState.fromJson(data.toJson());
        updateTimerGuard(data, now);
      }
      if (!widget.readOnly && updateTimerGuard(data, DateTime.now()).changed) {
        await store.save(data);
      }
      if (data.active == null && data.sessions.isNotEmpty) {
        final last = data.sessions.last;
        if (last.kind != ShiftKind.point || !last.careEndReviewed) {
          error = last.autoStopReason;
        }
      }
    } catch (loadError, stack) {
      RelayDiagnostics.instance.captureError(
        loadError,
        stack,
        operation: 'load_records',
      );
      loadFailed = true;
      householdScopeChanged = loadError is CloudScopeException;
      error = loadError is CloudSaveException ? loadError.message : 'Could not load your saved data. Your existing data has not been changed.';
    } finally {
      RelayDiagnostics.instance.recordSlowOperation(
        'load_records',
        loadTime.elapsed,
      );
    }
    if (!loadFailed && !widget.readOnly) {
      try {
        await alerts.initialize();
        await alerts.sync(data);
      } catch (_) {
        error ??= 'Your data is saved. Enable shift alerts again to restore reminders.';
      }
    }
    if (mounted) {
      setState(() {
        loading = false;
        if (silent) busy = false;
      });
      if (!loadFailed && !widget.readOnly) {
        await syncHomeWidget();
        unawaited(syncCloud());
      }
    }
  }

  Future<void> syncCloud() async {
    if (store is! CloudStore ||
        widget.readOnly ||
        syncingCloud ||
        loading ||
        busy ||
        !mounted ||
        ModalRoute.of(context)?.isCurrent != true) {
      return;
    }
    final cloud = store as CloudStore;
    if (cloud.client.auth.currentUser?.id != cloud.userId) return;
    syncingCloud = true;
    try {
      await cloud.synchronize();
      if (!mounted) return;
      if (busy || loading) {
        refreshWhenIdle = true;
        return;
      }
      // Inspect without advancing the store's save baseline. A widget may have
      // changed the cache while the foreground is still showing older records.
      final current = await cloud.peekCachedState();
      if (!mounted) return;
      if (busy || loading) {
        refreshWhenIdle = true;
        return;
      }
      if (jsonEncode(current.toJson()) != jsonEncode(data.toJson())) {
        await load(silent: true);
      } else {
        await syncHomeWidget();
      }
    } catch (_) {
      // The store publishes offline/auth/conflict status and retains its outbox.
      // A network retry must never roll back a committed device save.
    } finally {
      syncingCloud = false;
    }
  }

  Future<void> reviewCloudSync() async {
    if (store is! CloudStore || busy) return;
    await Navigator.push<void>(
      context,
      MaterialPageRoute(
        builder: (_) => AccountSessionGuard(
          client: (store as CloudStore).client,
          expectedUserId: (store as CloudStore).userId,
          child: CloudSyncDetailsPage(
            store: store as CloudStore,
            onChanged: () async {
              await load(silent: true);
            },
          ),
        ),
      ),
    );
    if (mounted) {
      await load(silent: true);
      unawaited(syncCloud());
    }
  }

  Future<void> openCurrentHousehold() async {
    if (store is! CloudStore) return;
    final approved = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('Connect this household?'),
        content: const Text(
          'Saved records from the previous household will stay in Saved copies on this device. They will not be uploaded to the new household. A connection is needed to load the new household’s records.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('Connect household'),
          ),
        ],
      ),
    );
    if (approved != true || !mounted) return;
    try {
      await (store as CloudStore).useCurrentHousehold();
      await load();
    } catch (failure) {
      toast(
        failure is CloudSaveException ? failure.message : 'Connect to the internet and try again. Saved copies are still on this device.',
      );
    }
  }

  Future<void> syncHomeWidget() async {
    if (!mounted || widget.readOnly || loadFailed) return;
    if (store is CloudStore) {
      final cloud = store as CloudStore;
      if (cloud.client.auth.currentUser?.id != cloud.userId) return;
    }
    try {
      final cloud = store is CloudStore ? store as CloudStore : null;
      await homeWidget.sync(
        data,
        widgetContext,
        DateTime.now(),
        syncPending: cloud == null ? null : await cloud.hasPendingChanges(),
        syncBlocked: cloud == null
            ? null
            : {
                CloudSyncPhase.conflict,
                CloudSyncPhase.needsSignIn,
                CloudSyncPhase.error,
              }.contains(cloud.syncStatus.value.phase),
      );
    } catch (_) {
      // The widget is an optional view; it must never turn a confirmed save
      // into a reported failure or roll back the app's state.
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(RelayDiagnostics.instance.flush());
      unawaited(syncCloud());
      setState(() => now = widget.observationTime?.toLocal() ?? DateTime.now());
      if (!widget.readOnly &&
          (homeWidget.supported || store is CloudStore) &&
          ModalRoute.of(context)?.isCurrent == true) {
        if (busy || loading) {
          refreshWhenIdle = true;
        } else {
          load();
        }
      }
    }
  }

  @override
  void dispose() {
    timer?.cancel();
    widgetUpdates?.cancel();
    connectionUpdates?.cancel();
    syncAuthUpdates?.cancel();
    syncRetry?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  void toast(String text) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(text), behavior: SnackBarBehavior.floating),
      );
    }
  }

  Future<void> change(
    void Function() mutate, {
    String? message,
    bool offerRating = false,
  }) async {
    if (busy || loadFailed || widget.readOnly) return;
    setState(() => busy = true);
    final backup = data.toJson();
    final previousSessionStart = data.active?.start;
    final saveTime = Stopwatch()..start();
    try {
      updateTimerGuard(data, DateTime.now());
      mutate();
      await store.save(data);
    } catch (e, stack) {
      saveTime.stop();
      if (e is! LocalSaveConflict && e is! ArgumentError) {
        RelayDiagnostics.instance.captureError(
          e,
          stack,
          operation: 'save_records',
        );
      }
      data = RelayState.fromJson(backup);
      if (mounted) setState(() => busy = false);
      toast(
        e is CloudSaveException
            ? e.message
            : e is LocalSaveConflict
            ? e.message
            : e is ArgumentError
            ? e.message.toString()
            : 'Could not save this change. Please try again.',
      );
      // Reload after any failed or uncertain write before publishing a widget
      // snapshot. The background engine may already hold the newer state.
      if (mounted) await load();
      return;
    } finally {
      saveTime.stop();
      RelayDiagnostics.instance.recordSlowOperation(
        'save_records',
        saveTime.elapsed,
      );
    }
    final timerStarted =
        data.active != null && data.active!.start != previousSessionStart;
    try {
      await alerts.sync(data);
    } catch (_) {
      toast(
        'Saved. Reminders need attention: check notification and exact alarm permissions.',
      );
    }
    HapticFeedback.lightImpact();
    if (mounted) {
      setState(() {
        busy = false;
        now = DateTime.now();
      });
    }
    if (message != null) toast(message);
    await syncHomeWidget();
    unawaited(syncCloud());
    if (timerStarted) unawaited(requestTimerNotifications());
    if (refreshWhenIdle && mounted) {
      refreshWhenIdle = false;
      await load();
    }
    if (offerRating &&
        mounted &&
        data.active == null &&
        data.sessions.isNotEmpty) {
      final completed = data.sessions.last;
      if (completed.start == previousSessionStart) {
        unawaited(
          ratingPrompter.afterSession(
            context,
            session: completed,
            canShow: () =>
                mounted &&
                !loading &&
                !busy &&
                !loadFailed &&
                !widget.readOnly &&
                data.active == null &&
                ModalRoute.of(context)?.isCurrent == true &&
                (WidgetsBinding.instance.lifecycleState == null ||
                    WidgetsBinding.instance.lifecycleState ==
                        AppLifecycleState.resumed),
          ),
        );
      }
    }
  }

  Future<void> requestTimerNotifications() async {
    if (!homeWidget.supported) return;
    try {
      final settings = await homeWidget.timerNotificationSettings();
      if (settings['enabled'] != false) {
        await alerts.requestTimerNotifications();
        if (mounted && !loading && !busy) await syncHomeWidget();
      }
    } catch (_) {
      // Permission prompts never block controls or invalidate a saved timer.
    }
  }

  Future<void> enableAlerts() async {
    if (!alerts.supported) {
      toast(
        'Shift alerts work in the Android app. Browser preview supports tracking and planning.',
      );
      return;
    }
    try {
      if (data.alerts) {
        await change(
          () => data.alerts = false,
          message: 'Shift alerts turned off.',
        );
        return;
      }
      if (await alerts.enable()) {
        await change(
          () => data.alerts = true,
          message: 'Alerts set for 10 minutes before and at each handoff.',
        );
      } else {
        toast('Allow notifications and exact alarms to enable shift alerts.');
      }
    } catch (_) {
      toast('Could not enable alerts. Check Android notification settings.');
    }
  }

  @override
  Widget build(BuildContext context) {
    final wide = MediaQuery.sizeOf(context).width >= 950;
    final stoppedCareReview = widget.readOnly
        ? null
        : stoppedBabyTimeReviewTarget(data);
    return Scaffold(
      body: SafeArea(
        child: loading
            ? const Center(child: CircularProgressIndicator())
            : loadFailed
            ? Center(
                child: Padding(
                  padding: const EdgeInsets.all(32),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(error!),
                      const SizedBox(height: 20),
                      FilledButton(
                        onPressed: load,
                        child: const Text('Try again'),
                      ),
                      if (householdScopeChanged)
                        TextButton(
                          onPressed: openCurrentHousehold,
                          child: const Text('Connect current household'),
                        ),
                    ],
                  ),
                ),
              )
            : Row(
                children: [
                  if (wide && !widget.readOnly) sidebar(),
                  Expanded(
                    child: Column(
                      children: [
                        if (!widget.readOnly) topbar(wide),
                        if (store is CloudStore)
                          CloudSyncBanner(
                            store: store as CloudStore,
                            onSync: () => unawaited(syncCloud()),
                            onReview: reviewCloudSync,
                          ),
                        Expanded(
                          child: SingleChildScrollView(
                            padding: EdgeInsets.all(wide ? 36 : 20),
                            child: Center(
                              child: ConstrainedBox(
                                constraints: const BoxConstraints(
                                  maxWidth: 1180,
                                ),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    if (error != null)
                                      Padding(
                                        padding: const EdgeInsets.only(
                                          bottom: 20,
                                        ),
                                        child: Text(
                                          error!,
                                          style: TextStyle(color: colors.error),
                                        ),
                                      ),
                                    if (widget.readOnly)
                                      metrics()
                                    else if (page == 0) ...[
                                      if (data.active == null &&
                                          stoppedCareReview != null)
                                        babyTimeReview(stoppedCareReview),
                                      if (data.active?.firstUnansweredCheckIn !=
                                          null)
                                        timerCheckIn(),
                                      dashboard(wide),
                                      if (data.active != null &&
                                          stoppedCareReview != null)
                                        babyTimeReview(stoppedCareReview),
                                    ] else if (page == 1)
                                      schedule()
                                    else
                                      metrics(),
                                    const SizedBox(height: 24),
                                    Text(
                                      'MADE FOR REAL LIFE, TOGETHER.',
                                      style: TextStyle(
                                        fontSize: 10,
                                        letterSpacing: 2,
                                        color: muted.withValues(alpha: .75),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
      ),
      bottomNavigationBar: wide || widget.readOnly
          ? null
          : NavigationBar(
              selectedIndex: page,
              onDestinationSelected: (i) => setState(() => page = i),
              backgroundColor: colors.surfaceContainerLow,
              indicatorColor: paleViolet,
              destinations: const [
                NavigationDestination(
                  icon: Icon(Icons.space_dashboard_outlined),
                  selectedIcon: Icon(Icons.space_dashboard_rounded),
                  label: 'Today',
                ),
                NavigationDestination(
                  icon: Icon(Icons.calendar_today_outlined),
                  label: 'Schedule',
                ),
                NavigationDestination(
                  icon: Icon(Icons.bar_chart_rounded),
                  label: 'Insights',
                ),
              ],
            ),
    );
  }

  Widget logo() => Row(
    children: [
      ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: Image.asset(
          'assets/relay_icon.png',
          key: const ValueKey('relay-brand-logo'),
          width: 38,
          height: 38,
          fit: BoxFit.cover,
        ),
      ),
      const SizedBox(width: 10),
      const Text(
        'relay',
        textScaler: TextScaler.noScaling,
        style: TextStyle(
          fontSize: 30,
          fontWeight: FontWeight.w800,
          letterSpacing: -1.5,
        ),
      ),
    ],
  );

  Widget babyTimeReview(BabyTimeReviewTarget target) => BabyTimeReviewCard(
    target: target,
    childLabel: babyTimeReviewLabel(data, target),
    canContinue: canContinueReviewedBabyTime(data, target, now),
    busy: busy,
    onContinue: () => continueBabyTimeAfterReview(target),
    onChooseEnd: () => chooseBabyTimeEnd(target),
    onKeepRecordedEnd: () => acknowledgeBabyTimeEnd(target),
  );

  void clearReviewedBabyTimeMessage(BabyTimeReviewTarget target) {
    if (!mounted ||
        data.sessions.isEmpty ||
        error != target.originalStopReason) {
      return;
    }
    final latest = data.sessions.last;
    if (latest.kind == ShiftKind.point &&
        latest.start.isAtSameMomentAs(target.start) &&
        (latest.careEndReviewed ||
            (latest.end == null && latest.autoStopReason == null))) {
      setState(() => error = null);
    }
  }

  Future<void> continueBabyTimeAfterReview(BabyTimeReviewTarget target) async {
    if (busy || widget.readOnly || loadFailed) return;
    if (target.isStopped) {
      final confirmed = await confirmBabyTimeMissingGap(
        context,
        target,
        DateTime.now(),
      );
      if (!confirmed || !mounted) return;
    }
    await change(() => continueReviewedBabyTime(data, target, DateTime.now()));
    clearReviewedBabyTimeMessage(target);
  }

  Future<void> chooseBabyTimeEnd(BabyTimeReviewTarget target) async {
    if (busy || widget.readOnly || loadFailed) return;
    final observedAt = DateTime.now();
    if (observedAt.isBefore(target.start) ||
        babyTimeReviewLatestEnd(target, observedAt).isBefore(target.start)) {
      toast(
        'Check the saved timer dates and device clock before changing this Baby Time.',
      );
      return;
    }
    final actualEnd = await showBabyTimeEndReview(
      context,
      target: target,
      now: observedAt,
    );
    if (actualEnd == null || !mounted) return;
    await change(
      () => finishReviewedBabyTime(data, target, actualEnd, DateTime.now()),
    );
    clearReviewedBabyTimeMessage(target);
  }

  Future<void> acknowledgeBabyTimeEnd(BabyTimeReviewTarget target) async {
    if (busy || widget.readOnly || loadFailed) return;
    await change(() => keepRecordedBabyTimeEnd(data, target));
    clearReviewedBabyTimeMessage(target);
  }

  Widget timerCheckIn() {
    final babyReview = babyTimeReviewTarget(data);
    if (data.active?.kind == ShiftKind.point && babyReview != null) {
      return babyTimeReview(babyReview);
    }
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: card(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              data.active!.interruption != null
                  ? 'Are you still interrupted?'
                  : 'Are you still working?',
              style: const TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 8),
            const Text('Respond within 15 minutes to keep this timer running.'),
            const SizedBox(height: 12),
            FilledButton(
              onPressed: busy
                  ? null
                  : () => change(
                      () => updateTimerGuard(
                        data,
                        DateTime.now(),
                        action: 'confirmTimer',
                      ),
                    ),
              child: const Text('Yes, keep going'),
            ),
            TextButton(
              onPressed: busy
                  ? null
                  : () => change(
                      () => updateTimerGuard(
                        data,
                        DateTime.now(),
                        action: 'stopTimer',
                      ),
                    ),
              child: const Text('Stop timer'),
            ),
          ],
        ),
      ),
    );
  }

  Widget sidebar() => Container(
    width: 214,
    decoration: BoxDecoration(
      color: colors.surfaceContainerLow,
      border: Border(right: BorderSide(color: colors.outlineVariant)),
    ),
    padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 32),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        logo(),
        const SizedBox(height: 9),
        Text(
          'A little more balance.',
          style: TextStyle(color: muted, fontSize: 12),
        ),
        const SizedBox(height: 52),
        for (final entry in [
          (Icons.space_dashboard_outlined, 'Today'),
          (Icons.calendar_today_outlined, 'Schedule'),
          (Icons.bar_chart_rounded, 'Insights'),
        ].indexed)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Material(
              color: page == entry.$1 ? paleViolet : Colors.transparent,
              borderRadius: BorderRadius.circular(12),
              child: InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: () => setState(() => page = entry.$1),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 17,
                  ),
                  child: Row(
                    children: [
                      Icon(
                        entry.$2.$1,
                        size: 21,
                        color: page == entry.$1 ? violet : muted,
                      ),
                      const SizedBox(width: 13),
                      Text(
                        entry.$2.$2,
                        style: TextStyle(
                          fontWeight: FontWeight.w700,
                          color: page == entry.$1 ? violet : muted,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        const Spacer(),
        Container(
          padding: const EdgeInsets.all(18),
          decoration: BoxDecoration(
            color: paper,
            borderRadius: BorderRadius.circular(18),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(Icons.favorite_outline, color: violet, size: 22),
              SizedBox(height: 12),
              Text(
                'You’re a team.',
                style: TextStyle(fontWeight: FontWeight.w800),
              ),
              SizedBox(height: 6),
              Text(
                'One moment at a time.\nYou’ve got this.',
                style: TextStyle(color: muted, fontSize: 12, height: 1.7),
              ),
            ],
          ),
        ),
        const SizedBox(height: 24),
        Row(
          children: [
            Icon(Icons.lock_outline, size: 14, color: muted),
            const SizedBox(width: 7),
            Text(
              kIsWeb ? 'Saved in this browser' : 'Saved on this device',
              style: TextStyle(color: muted, fontSize: 10),
            ),
          ],
        ),
      ],
    ),
  );
  Widget topbar(bool wide) => Container(
    padding: EdgeInsets.symmetric(horizontal: wide ? 36 : 20, vertical: 18),
    decoration: BoxDecoration(
      border: Border(bottom: BorderSide(color: colors.outlineVariant)),
    ),
    child: Row(
      children: [
        if (!wide)
          Expanded(
            child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: logo(),
            ),
          )
        else
          Text(
            [
              'YOUR DAILY RHYTHM',
              'ROOM FOR EVERYTHING',
              'PROGRESS, NOT PERFECTION',
            ][page],
            style: TextStyle(
              color: muted,
              letterSpacing: 1.6,
              fontSize: 10,
              fontWeight: FontWeight.w700,
            ),
          ),
        if (wide) const Spacer(),
        if (wide)
          Text(
            DateFormat('EEEE, MMMM d').format(now),
            style: TextStyle(fontSize: 12, color: muted),
          ),
        const SizedBox(width: 18),
        IconButton(
          onPressed: busy ? null : enableAlerts,
          tooltip: data.alerts ? 'Disable shift alerts' : 'Enable shift alerts',
          style: IconButton.styleFrom(
            backgroundColor: colors.surfaceContainerLow,
          ),
          icon: Icon(
            data.alerts
                ? Icons.notifications_active_outlined
                : Icons.notifications_none_rounded,
            color: violet,
          ),
        ),
        if (widget.onMenu != null) ...[
          const SizedBox(width: 8),
          IconButton(
            onPressed: widget.onMenu,
            tooltip: 'Settings',
            style: IconButton.styleFrom(
              backgroundColor: colors.surfaceContainerLow,
            ),
            icon: Icon(Icons.menu_rounded, color: ink),
          ),
        ],
      ],
    ),
  );
  Widget heading(
    String eyebrow,
    String title,
    String subtitle, {
    Widget? trailing,
  }) {
    final compact = MediaQuery.sizeOf(context).width < 600;
    return Padding(
      padding: EdgeInsets.only(bottom: compact ? 18 : 26),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            eyebrow,
            style: TextStyle(
              color: violet,
              fontSize: 10,
              fontWeight: FontWeight.w800,
              letterSpacing: 2,
            ),
          ),
          SizedBox(height: compact ? 7 : 10),
          Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  style: TextStyle(
                    fontSize: compact ? 29 : 32,
                    height: 1.2,
                    letterSpacing: -1.2,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
              ?trailing,
            ],
          ),
          SizedBox(height: compact ? 6 : 10),
          Text(
            subtitle,
            style: TextStyle(
              color: muted,
              fontSize: compact ? 13 : 14,
              height: compact ? 1.4 : 1.6,
            ),
          ),
        ],
      ),
    );
  }

  Widget dashboard(bool wide) {
    final active = data.active;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (active == null || wide)
          heading(
            DateFormat('EEEE, MMMM d').format(now).toUpperCase(),
            active == null
                ? 'Find your rhythm.'
                : active.kind == ShiftKind.focus
                ? 'Space to do your thing.'
                : 'Little moments. Full attention.',
            'Work, care, and everything in between. Make room for both.',
          ),
        LayoutBuilder(
          builder: (context, box) {
            final split = box.maxWidth > 760;
            final left = Column(
              children: [
                statusCard(),
                SizedBox(height: active == null && !wide ? 12 : 18),
                if (active?.kind == ShiftKind.focus) ...[
                  focusActions(),
                  const SizedBox(height: 18),
                ],
                modeButtons(),
                const SizedBox(height: 24),
                todaySummary(),
              ],
            );
            final right = Column(
              children: [
                timelineCard(),
                const SizedBox(height: 18),
                reminderCard(),
              ],
            );
            return split
                ? Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(flex: 7, child: left),
                      const SizedBox(width: 24),
                      Expanded(flex: 4, child: right),
                    ],
                  )
                : Column(children: [left, const SizedBox(height: 24), right]);
          },
        ),
      ],
    );
  }

  Widget statusCard() {
    final compact = MediaQuery.sizeOf(context).width < 600;
    final s = data.active, block = data.activeShift;
    final compactIdle = compact && s == null;
    final interrupted = s?.interruption != null,
        focus = s?.kind == ShiftKind.focus;
    final color = interrupted
        ? amber
        : s == null || focus
        ? const Color(0xFF6450CA)
        : green;
    final fg = interrupted || (s != null && !focus)
        ? const Color(0xFF24232C)
        : Colors.white;
    final seconds = interrupted
        ? now.difference(s!.interruption!.start).inSeconds
        : data.sessionSeconds(now);
    final due = block != null && !block.end.isAfter(now);
    return Container(
      width: double.infinity,
      padding: EdgeInsets.all(
        compactIdle
            ? 16
            : compact
            ? 20
            : 28,
      ),
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(24),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 7,
                height: 7,
                decoration: BoxDecoration(color: fg, shape: BoxShape.circle),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  interrupted
                      ? 'LIFE HAPPENS'
                      : s == null
                      ? 'A FRESH START'
                      : block == null
                      ? 'CURRENT TIMER'
                      : 'CURRENT SHIFT',
                  style: TextStyle(
                    color: fg.withValues(alpha: .85),
                    fontSize: 10,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 1.8,
                  ),
                ),
              ),
              Icon(
                interrupted
                    ? Icons.pause_circle_outline
                    : focus
                    ? Icons.do_not_disturb_on_outlined
                    : s == null
                    ? Icons.wb_sunny_outlined
                    : Icons.child_care,
                color: fg,
                size: 24,
              ),
            ],
          ),
          SizedBox(
            height: compactIdle
                ? 8
                : compact
                ? 12
                : 22,
          ),
          Text(
            interrupted
                ? 'Interrupted'
                : s == null
                ? 'Ready when you are.'
                : focus
                ? 'Focus mode'
                : s.baby == null
                ? 'Baby Time'
                : data.babyName(s.baby!),
            style: TextStyle(
              color: fg,
              fontSize: compactIdle ? 25 : 30,
              fontWeight: FontWeight.w800,
              letterSpacing: -1,
            ),
          ),
          SizedBox(
            height: compactIdle
                ? 3
                : compact
                ? 5
                : 8,
          ),
          Text(
            interrupted
                ? 'Take care of what matters. We’ll keep track.'
                : s == null
                ? 'Choose Focus or Baby Time. We’ll keep the time.'
                : focus
                ? 'Your time to focus. Please do not disturb.'
                : s.baby == null
                ? 'Choose who you are caring for using Baby Time below.'
                : 'Taking care of ${data.babyName(s.baby!)}. Be here, fully.',
            style: TextStyle(
              color: fg.withValues(alpha: .85),
              height: 1.5,
              fontSize: compactIdle
                  ? 11
                  : compact
                  ? 12
                  : 13,
            ),
          ),
          SizedBox(
            height: compactIdle
                ? 9
                : compact
                ? 16
                : 26,
          ),
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Text(
              clockText(max(0, seconds)),
              style: TextStyle(
                color: fg,
                fontSize: compactIdle
                    ? 38
                    : compact
                    ? 52
                    : 62,
                fontWeight: FontWeight.w600,
                letterSpacing: -2,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
          Text(
            interrupted
                ? 'interruption time'
                : s == null
                ? 'a little time for what matters'
                : focus
                ? 'actual focus'
                : 'baby time',
            style: TextStyle(
              color: fg.withValues(alpha: .8),
              fontSize: compactIdle ? 11 : 12,
            ),
          ),
          if (focus && s != null) ...[
            const SizedBox(height: 12),
            Text(
              'Total work ${durationText(max(0, now.difference(s.start).inSeconds))}  ·  Actual focus ${durationText(data.sessionSeconds(now))}  ·  Interrupted ${durationText(max(0, now.difference(s.start).inSeconds - data.sessionSeconds(now)))}',
              style: TextStyle(
                color: fg,
                fontSize: compact ? 11 : 12,
                height: 1.5,
              ),
            ),
          ],
          if (!compactIdle) ...[
            SizedBox(height: compact ? 10 : 26),
            Divider(color: fg.withValues(alpha: .2)),
            SizedBox(height: compact ? 4 : 12),
            Row(
              children: [
                Icon(Icons.schedule, color: fg, size: 17),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    block == null
                        ? s == null
                              ? 'Start whenever you’re ready.'
                              : 'No scheduled end time'
                        : due
                        ? 'Scheduled handoff passed · timer still running'
                        : 'Scheduled handoff at ${timeText(block.end)}',
                    style: TextStyle(
                      color: fg,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                if (s != null)
                  Flexible(
                    child: TextButton(
                      onPressed: busy
                          ? null
                          : () => change(
                              () => data.finish(DateTime.now()),
                              message: block == null
                                  ? 'Timer ended. Your time is saved.'
                                  : 'Shift complete. Your time is saved.',
                              offerRating: true,
                            ),
                      style: TextButton.styleFrom(
                        foregroundColor: fg,
                        minimumSize: const Size(48, 48),
                      ),
                      child: Text(block == null ? 'End timer' : 'End shift'),
                    ),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget modeButtons() => Row(
    children: [
      Expanded(child: modeButton(ShiftKind.focus)),
      const SizedBox(width: 14),
      Expanded(child: modeButton(ShiftKind.point)),
    ],
  );
  Widget modeButton(ShiftKind kind) {
    final current = data.active?.kind == kind, focus = kind == ShiftKind.focus;
    final compact = MediaQuery.sizeOf(context).width < 600;
    return Material(
      color: focus ? paleViolet : green,
      borderRadius: BorderRadius.circular(18),
      child: InkWell(
        onTap: busy || (current && focus)
            ? null
            : focus
            ? () => change(() => data.start(kind, DateTime.now()))
            : chooseBaby,
        borderRadius: BorderRadius.circular(18),
        child: Container(
          constraints: BoxConstraints(minHeight: compact ? 96 : 112),
          padding: EdgeInsets.all(compact ? 16 : 19),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(
                    focus
                        ? Icons.center_focus_strong_rounded
                        : Icons.child_care_rounded,
                    color: focus ? violet : const Color(0xFF24232C),
                    size: 25,
                  ),
                  const Spacer(),
                  Icon(
                    current ? Icons.check_circle_outline : Icons.arrow_outward,
                    color: focus ? violet : const Color(0xFF24232C),
                    size: 19,
                  ),
                ],
              ),
              const SizedBox(height: 14),
              Text(
                current
                    ? (focus ? 'Focus active' : 'Baby Time')
                    : (focus ? 'Start Focus' : 'Baby Time'),
                style: TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w800,
                  color: focus ? violet : const Color(0xFF24232C),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> chooseBaby() async {
    final baby = await showModalBottomSheet<Baby>(
      context: context,
      showDragHandle: true,
      backgroundColor: paper,
      builder: (context) => SafeArea(
        child: SingleChildScrollView(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(24, 8, 24, 24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text(
                  'Who are you taking care of?',
                  style: TextStyle(fontSize: 25, fontWeight: FontWeight.w800),
                ),
                const SizedBox(height: 12),
                Text(
                  data.childNames.length == 1
                      ? 'Baby Time starts when you choose ${data.childNames.first}.'
                      : 'Choose one child or All children.',
                  style: TextStyle(color: muted),
                ),
                const SizedBox(height: 24),
                for (final baby in data.availableBabies)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: FilledButton.icon(
                      onPressed: () => Navigator.pop(context, baby),
                      style: FilledButton.styleFrom(
                        backgroundColor: green,
                        foregroundColor: const Color(0xFF24232C),
                        minimumSize: const Size(0, 84),
                      ),
                      icon: const Icon(Icons.child_care, size: 28),
                      label: Text(
                        data.babyName(baby),
                        style: const TextStyle(
                          fontSize: 25,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
    if (baby != null && mounted) {
      await change(
        () => data.start(ShiftKind.point, DateTime.now(), baby: baby),
      );
    }
  }

  Widget focusActions() {
    final interrupted = data.active!.interruption != null;
    return Column(
      children: [
        SizedBox(
          width: double.infinity,
          child: FilledButton.icon(
            onPressed: busy
                ? null
                : () => change(() => data.toggleInterruption(DateTime.now())),
            icon: Icon(
              interrupted ? Icons.play_arrow_rounded : Icons.pause_rounded,
              size: 29,
            ),
            label: Text(
              interrupted ? 'Resume Focus' : 'Interruption',
              style: const TextStyle(fontSize: 23, fontWeight: FontWeight.w800),
            ),
            style: FilledButton.styleFrom(
              backgroundColor: interrupted ? const Color(0xFF6450CA) : amber,
              foregroundColor: interrupted
                  ? Colors.white
                  : const Color(0xFF24232C),
              minimumSize: const Size(0, 88),
            ),
          ),
        ),
        if (data.activeShift != null) ...[
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              onPressed: busy
                  ? null
                  : () => change(
                      data.push,
                      message: 'Added 15 minutes. Overlapping blocks and reminders moved with you.',
                    ),
              icon: const Icon(Icons.more_time),
              label: const Text(
                'Push 15 Mins',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
              ),
              style: OutlinedButton.styleFrom(
                minimumSize: const Size(0, 64),
                foregroundColor: ink,
                side: BorderSide(color: colors.outlineVariant),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(16),
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }

  Widget card({required Widget child}) => Container(
    width: double.infinity,
    padding: const EdgeInsets.all(24),
    decoration: BoxDecoration(
      color: colors.surfaceContainerLow,
      borderRadius: BorderRadius.circular(22),
      border: Border.all(color: colors.outlineVariant),
    ),
    child: child,
  );
  Widget todaySummary() => card(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'Every bit counts.',
          style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
        ),
        const SizedBox(height: 20),
        Row(
          children: [
            Expanded(
              child: stat(
                durationText(data.totalWorkSeconds(now, now)),
                'Total work',
                violet,
              ),
            ),
            Expanded(
              child: stat(
                durationText(data.actualSeconds(now, now)),
                'Actual focus',
                violet,
              ),
            ),
            Expanded(
              child: stat(
                durationText(data.lostSeconds(now, now)),
                'Interrupted',
                interruptionInk,
              ),
            ),
          ],
        ),
        const SizedBox(height: 15),
        TextButton(
          onPressed: () => setState(() => page = 2),
          child: const Text('See your insights  →'),
        ),
      ],
    ),
  );
  Widget stat(String value, String label, Color color) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(
        value,
        style: TextStyle(
          fontSize: 23,
          fontWeight: FontWeight.w800,
          color: color,
          letterSpacing: -.7,
        ),
      ),
      const SizedBox(height: 5),
      Text(label, style: TextStyle(color: muted, fontSize: 11)),
    ],
  );
  Widget timelineCard() {
    final shifts = data.onDay(now);
    return card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Expanded(
                child: Text(
                  'The plan for today',
                  style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
                ),
              ),
              IconButton(
                onPressed: () => editShift(day: now),
                tooltip: 'Add a shift',
                icon: Icon(Icons.add, color: violet),
              ),
            ],
          ),
          Text(
            'A rhythm, not a rigid routine.',
            style: TextStyle(fontSize: 12, color: muted),
          ),
          const SizedBox(height: 24),
          if (shifts.isEmpty) ...[
            Container(
              height: 82,
              width: double.infinity,
              decoration: BoxDecoration(
                color: paper,
                borderRadius: BorderRadius.circular(14),
              ),
              child: Icon(Icons.wb_twilight_rounded, color: violet, size: 36),
            ),
            const SizedBox(height: 18),
            const Text(
              'Your day is a blank canvas.',
              style: TextStyle(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 8),
            Text(
              'Plan a shift here, or use a timer without a schedule.',
              style: TextStyle(color: muted, fontSize: 12, height: 1.7),
            ),
            const SizedBox(height: 12),
            TextButton(
              onPressed: () => editShift(day: now),
              child: const Text('Plan your first shift  →'),
            ),
          ] else ...[
            for (final s in shifts.take(5)) shiftTile(s),
            if (shifts.length > 5)
              TextButton(
                onPressed: () => setState(() => page = 1),
                child: Text('View all ${shifts.length} shifts'),
              ),
          ],
        ],
      ),
    );
  }

  Widget shiftTile(Shift s) {
    final isActive = data.active?.shiftId == s.id;
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Material(
        color: isActive ? paleViolet : paper,
        borderRadius: BorderRadius.circular(14),
        child: InkWell(
          onTap: () => editShift(shift: s),
          borderRadius: BorderRadius.circular(14),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Row(
              children: [
                Container(
                  width: 4,
                  height: 48,
                  decoration: BoxDecoration(
                    color: s.kind == ShiftKind.focus
                        ? violet
                        : const Color(0xFF7C993D),
                    borderRadius: BorderRadius.circular(5),
                  ),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '${timeText(s.start)} – ${timeText(s.end)}',
                        style: TextStyle(color: muted, fontSize: 10),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        s.kind == ShiftKind.focus ? 'Focus time' : 'Baby Time',
                        style: const TextStyle(
                          fontWeight: FontWeight.w800,
                          fontSize: 14,
                        ),
                      ),
                    ],
                  ),
                ),
                if (isActive)
                  Icon(Icons.radio_button_checked, color: violet, size: 17)
                else
                  Icon(
                    s.kind == ShiftKind.focus
                        ? Icons.center_focus_strong
                        : Icons.child_care,
                    size: 20,
                    color: muted,
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget reminderCard() => Container(
    padding: const EdgeInsets.all(22),
    decoration: BoxDecoration(
      color: colors.surfaceContainer,
      borderRadius: BorderRadius.circular(20),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Icon(Icons.notifications_none_rounded, size: 20),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                data.alerts
                    ? 'We’ll give you a heads-up.'
                    : 'One less thing to remember.',
                style: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        Text(
          'A nudge 10 minutes before your shift ends, and another when it’s time to hand off.',
          style: TextStyle(fontSize: 12, color: muted, height: 1.7),
        ),
        const SizedBox(height: 8),
        TextButton(
          onPressed: busy ? null : enableAlerts,
          child: Text(
            data.alerts
                ? 'Shift alerts enabled  ✓'
                : kIsWeb
                ? 'About Android alerts  →'
                : 'Enable shift alerts  →',
          ),
        ),
      ],
    ),
  );
  Widget dayPicker() => Row(
    children: [
      IconButton(
        tooltip: 'Previous day',
        onPressed: () => setState(
          () => selectedDay = DateTime(
            selectedDay.year,
            selectedDay.month,
            selectedDay.day - 1,
          ),
        ),
        icon: const Icon(Icons.chevron_left),
      ),
      Expanded(
        child: TextButton(
          onPressed: () async {
            final d = await showDatePicker(
              context: context,
              initialDate: selectedDay,
              firstDate: DateTime(min(2020, selectedDay.year)),
              lastDate: DateTime(max(2100, selectedDay.year), 12, 31),
            );
            if (d != null) setState(() => selectedDay = d);
          },
          child: Text(
            DateFormat('EEE, MMM d, yyyy').format(selectedDay),
            style: const TextStyle(fontWeight: FontWeight.w800),
          ),
        ),
      ),
      IconButton(
        tooltip: 'Next day',
        onPressed: () => setState(
          () => selectedDay = DateTime(
            selectedDay.year,
            selectedDay.month,
            selectedDay.day + 1,
          ),
        ),
        icon: const Icon(Icons.chevron_right),
      ),
    ],
  );
  Widget schedule() => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      heading(
        'YOUR SHARED RHYTHM',
        'Give your day some shape.',
        'Plan focus and childcare blocks. Leave a little room for life.',
      ),
      dayPicker(),
      const SizedBox(height: 20),
      SizedBox(
        width: double.infinity,
        child: FilledButton.icon(
          onPressed: busy ? null : () => editShift(day: selectedDay),
          icon: const Icon(Icons.add),
          label: const Text('Add a shift'),
        ),
      ),
      const SizedBox(height: 22),
      if (data.onDay(selectedDay).isEmpty)
        card(
          child: Padding(
            padding: EdgeInsets.symmetric(vertical: 40),
            child: Column(
              children: [
                Icon(Icons.calendar_month_outlined, size: 45, color: violet),
                SizedBox(height: 18),
                Text(
                  'A little space to plan.',
                  style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800),
                ),
                SizedBox(height: 8),
                Text(
                  'Add your first focus or childcare block.',
                  style: TextStyle(color: muted),
                ),
              ],
            ),
          ),
        )
      else
        ...data.onDay(selectedDay).map(shiftTile),
      const SizedBox(height: 16),
      Text(
        'Tap a block to edit it or add it to Google Calendar. Calendar export opens a draft for you to save; it is not two-way sync.',
        style: TextStyle(color: muted, fontSize: 12, height: 1.7),
      ),
    ],
  );
  Widget metrics() {
    final earliest = [
      ...data.sessions.map((s) => s.start),
      ...data.shifts.map((s) => s.start),
      now,
    ].reduce((a, b) => a.isBefore(b) ? a : b);
    final from = insightsAllTime
        ? dayStart(earliest)
        : insightsRange?.start ?? dayStart(now);
    final through = insightsAllTime
        ? dayStart(now)
        : insightsRange?.end ?? dayStart(now);
    final until = nextDay(through);
    final today = dayStart(now);
    final yesterday = DateTime(today.year, today.month, today.day - 1);
    final showingYesterday =
        !insightsAllTime &&
        insightsRange != null &&
        DateUtils.isSameDay(insightsRange!.start, yesterday) &&
        DateUtils.isSameDay(insightsRange!.end, yesterday);
    final interruptions = data.sessions
        .expand((s) => s.interruptions)
        .where((i) => i.start.isBefore(until) && (i.end ?? now).isAfter(from))
        .toList();
    final planned = data.scheduledSeconds(from, endDay: through),
        actual = data.actualSeconds(from, now, endDay: through),
        lost = data.lostSeconds(from, now, endDay: through),
        total = data.totalWorkSeconds(from, now, endDay: through),
        babyTotal = data.babySeconds(from, now, endDay: through),
        unassigned = data.babySeconds(
          from,
          now,
          unassignedOnly: true,
          endDay: through,
        );
    final largest = max(60, max(planned, total));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        heading(
          'SMALL WINS ADD UP',
          'See where your time goes.',
          'An honest picture of your time. No scores, no pressure.',
        ),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            ChoiceChip(
              label: const Text('Today'),
              selected: !insightsAllTime && insightsRange == null,
              onSelected: (_) => setState(() {
                insightsAllTime = false;
                insightsRange = null;
              }),
            ),
            ChoiceChip(
              label: const Text('Yesterday'),
              selected: showingYesterday,
              onSelected: (_) => setState(() {
                insightsAllTime = false;
                insightsRange = DateTimeRange(start: yesterday, end: yesterday);
              }),
            ),
            ChoiceChip(
              label: const Text('All time'),
              selected: insightsAllTime,
              onSelected: (_) => setState(() => insightsAllTime = true),
            ),
            ActionChip(
              label: const Text('Choose dates'),
              avatar: const Icon(Icons.date_range, size: 18),
              onPressed: () async {
                final range = await showDateRangePicker(
                  context: context,
                  firstDate: DateTime(min(1900, min(earliest.year, from.year))),
                  lastDate: dayStart(now),
                  initialDateRange: DateTimeRange(start: from, end: through),
                  helpText: 'Choose Insights dates',
                );
                if (range != null && mounted) {
                  setState(() {
                    insightsRange = range;
                    insightsAllTime = false;
                  });
                }
              },
            ),
          ],
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            IconButton(
              tooltip: 'Previous Insights date',
              onPressed: insightsAllTime
                  ? null
                  : () => setState(() {
                      insightsRange = DateTimeRange(
                        start: DateTime(from.year, from.month, from.day - 1),
                        end: DateTime(
                          through.year,
                          through.month,
                          through.day - 1,
                        ),
                      );
                    }),
              icon: const Icon(Icons.chevron_left),
            ),
            Expanded(
              child: Text(
                DateUtils.isSameDay(from, through)
                    ? DateFormat.yMMMMd().format(from)
                    : '${DateFormat.yMMMd().format(from)} – ${DateFormat.yMMMd().format(through)}',
                textAlign: TextAlign.center,
                style: TextStyle(color: muted),
              ),
            ),
            IconButton(
              tooltip: 'Next Insights date',
              onPressed: insightsAllTime || !through.isBefore(today)
                  ? null
                  : () => setState(() {
                      final nextStart = DateTime(
                        from.year,
                        from.month,
                        from.day + 1,
                      );
                      final nextEnd = DateTime(
                        through.year,
                        through.month,
                        through.day + 1,
                      );
                      insightsRange =
                          DateUtils.isSameDay(nextEnd, today) &&
                              DateUtils.isSameDay(nextStart, nextEnd)
                          ? null
                          : DateTimeRange(start: nextStart, end: nextEnd);
                    }),
              icon: const Icon(Icons.chevron_right),
            ),
          ],
        ),
        const SizedBox(height: 22),
        TimePies(data: data, day: from, endDay: through, now: now),
        const SizedBox(height: 20),
        card(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Focus, planned & lived',
                style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800),
              ),
              const SizedBox(height: 8),
              Text(
                'Total work = actual focus + interrupted time.',
                style: TextStyle(color: muted, fontSize: 12),
              ),
              const SizedBox(height: 32),
              chartBar(
                'Scheduled focus time',
                planned,
                largest,
                const Color(0xFFC8BFF3),
              ),
              const SizedBox(height: 25),
              chartBar('Total work time', total, largest, ink),
              const SizedBox(height: 25),
              chartBar('Actual focus', actual, largest, violet),
              const SizedBox(height: 25),
              chartBar('Interrupted time', lost, largest, amber),
              const SizedBox(height: 24),
              Text(
                widget.observationTime == null
                    ? 'Actual time includes active sessions and updates live.'
                    : 'Active sessions are counted only up to the snapshot time.',
                style: TextStyle(color: muted, fontSize: 11),
              ),
            ],
          ),
        ),
        const SizedBox(height: 20),
        card(
          child: Row(
            children: [
              Expanded(
                child: stat(durationText(actual), 'Actual focus', violet),
              ),
              Expanded(
                child: stat(durationText(lost), 'Interrupted', interruptionInk),
              ),
              Expanded(child: stat(durationText(total), 'Total work', ink)),
            ],
          ),
        ),
        const SizedBox(height: 20),
        card(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Baby Time',
                style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800),
              ),
              const SizedBox(height: 8),
              Text(
                'Total childcare: ${durationText(babyTotal)}',
                style: TextStyle(color: muted),
              ),
              const SizedBox(height: 24),
              for (final baby in data.availableBabies) ...[
                chartBar(
                  data.babyName(baby),
                  data.babySeconds(from, now, baby: baby, endDay: through),
                  max(60, babyTotal),
                  careInk,
                ),
                const SizedBox(height: 20),
              ],
              Text(
                '“All children” counts once in total childcare and also appears in each child’s individual time.',
                style: TextStyle(color: muted, fontSize: 11, height: 1.5),
              ),
              const SizedBox(height: 12),
              if (unassigned > 0)
                Text(
                  'Earlier childcare (child not recorded): ${durationText(unassigned)}',
                  style: TextStyle(color: muted, fontSize: 12),
                ),
            ],
          ),
        ),
        const SizedBox(height: 24),
        const Text(
          'Interruption log',
          style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800),
        ),
        const SizedBox(height: 14),
        if (interruptions.isEmpty)
          Text(
            'No interruptions logged for this period.',
            style: TextStyle(color: muted),
          )
        else
          ...interruptions.map(
            (i) => ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const CircleAvatar(
                backgroundColor: Color(0xFFFAEBCD),
                child: Icon(Icons.pause, color: Color(0xFF24232C)),
              ),
              title: Text(
                '${DateFormat.MMMd().format(i.start)} · ${timeText(i.start)} – ${i.end == null ? 'in progress' : timeText(i.end!)}',
              ),
              trailing: Text(
                durationText(
                  overlapSeconds(i.start, i.end ?? now, from, until),
                ),
              ),
            ),
          ),
        const SizedBox(height: 28),
        TrendsCard(data: data, starting: from, ending: through, now: now),
      ],
    );
  }

  Widget chartBar(String label, int value, int largest, Color color) =>
      Semantics(
        label: '$label: ${durationText(value)}',
        child: Column(
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    label,
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                Text(
                  durationText(value),
                  style: const TextStyle(fontWeight: FontWeight.w800),
                ),
              ],
            ),
            const SizedBox(height: 12),
            ClipRRect(
              borderRadius: BorderRadius.circular(9),
              child: LinearProgressIndicator(
                value: value / largest,
                minHeight: 38,
                backgroundColor: paper,
                color: color,
              ),
            ),
          ],
        ),
      );
  Future<void> editShift({Shift? shift, DateTime? day}) async {
    final base = dayStart(day ?? shift?.start ?? now);
    var start =
        shift?.start ??
        DateTime(
          base.year,
          base.month,
          base.day,
          base == dayStart(now) ? min(now.hour + 1, 23) : 9,
        );
    var end = shift?.end ?? start.add(const Duration(hours: 1));
    var kind = shift?.kind ?? ShiftKind.focus;
    final active = shift != null && data.active?.shiftId == shift.id;
    String? validation;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: paper,
      showDragHandle: true,
      builder: (sheetContext) => StatefulBuilder(
        builder: (sheetContext, update) => SafeArea(
          child: SingleChildScrollView(
            child: Padding(
              padding: EdgeInsets.fromLTRB(
                24,
                8,
                24,
                24 + MediaQuery.viewInsetsOf(sheetContext).bottom,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    shift == null ? 'Make a little room.' : 'Your shift',
                    style: const TextStyle(
                      fontSize: 26,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    DateFormat('EEEE, MMMM d').format(base),
                    style: TextStyle(color: muted),
                  ),
                  const SizedBox(height: 24),
                  SegmentedButton<ShiftKind>(
                    segments: const [
                      ButtonSegment(
                        value: ShiftKind.focus,
                        icon: Icon(Icons.center_focus_strong),
                        label: Text('Focus'),
                      ),
                      ButtonSegment(
                        value: ShiftKind.point,
                        icon: Icon(Icons.child_care),
                        label: Text('Baby Time'),
                      ),
                    ],
                    selected: {kind},
                    onSelectionChanged: active
                        ? null
                        : (v) => update(() => kind = v.first),
                  ),
                  const SizedBox(height: 20),
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton(
                          onPressed: active
                              ? null
                              : () async {
                                  final t = await showTimePicker(
                                    context: sheetContext,
                                    initialTime: TimeOfDay.fromDateTime(start),
                                  );
                                  if (t != null) {
                                    update(() {
                                      start = DateTime(
                                        base.year,
                                        base.month,
                                        base.day,
                                        t.hour,
                                        t.minute,
                                      );
                                      if (!end.isAfter(start)) {
                                        end = start.add(
                                          const Duration(hours: 1),
                                        );
                                      }
                                    });
                                    if (!sheetContext.mounted) return;
                                    final endTime = await showTimePicker(
                                      context: sheetContext,
                                      initialTime: TimeOfDay.fromDateTime(end),
                                      helpText: 'Choose end time',
                                    );
                                    if (endTime != null &&
                                        sheetContext.mounted) {
                                      update(() {
                                        end = DateTime(
                                          base.year,
                                          base.month,
                                          base.day,
                                          endTime.hour,
                                          endTime.minute,
                                        );
                                        if (!end.isAfter(start)) {
                                          end = DateTime(
                                            base.year,
                                            base.month,
                                            base.day + 1,
                                            endTime.hour,
                                            endTime.minute,
                                          );
                                        }
                                      });
                                    }
                                  }
                                },
                          child: Padding(
                            padding: const EdgeInsets.symmetric(vertical: 16),
                            child: Text(
                              'Start\n${timeText(start)}',
                              textAlign: TextAlign.center,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: OutlinedButton(
                          onPressed: active
                              ? null
                              : () async {
                                  final t = await showTimePicker(
                                    context: sheetContext,
                                    initialTime: TimeOfDay.fromDateTime(end),
                                  );
                                  if (t != null) {
                                    update(() {
                                      end = DateTime(
                                        base.year,
                                        base.month,
                                        base.day,
                                        t.hour,
                                        t.minute,
                                      );
                                      if (!end.isAfter(start)) {
                                        end = DateTime(
                                          base.year,
                                          base.month,
                                          base.day + 1,
                                          t.hour,
                                          t.minute,
                                        );
                                      }
                                    });
                                  }
                                },
                          child: Padding(
                            padding: const EdgeInsets.symmetric(vertical: 16),
                            child: Text(
                              'End\n${timeText(end)}${dayStart(end) != base ? ' (+1 day)' : ''}',
                              textAlign: TextAlign.center,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                  if (active)
                    Padding(
                      padding: EdgeInsets.only(top: 15),
                      child: Text(
                        'This shift is active. Use Push 15 Mins to extend it, or end it before editing.',
                        style: TextStyle(color: muted),
                      ),
                    ),
                  if (validation != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 14),
                      child: Text(
                        validation!,
                        style: TextStyle(color: colors.error),
                      ),
                    ),
                  const SizedBox(height: 24),
                  if (!active)
                    SizedBox(
                      width: double.infinity,
                      child: FilledButton(
                        onPressed: () async {
                          final candidate = Shift(
                            id: shift?.id ?? data.nextId,
                            kind: kind,
                            start: start,
                            end: end,
                          );
                          try {
                            final check = RelayState.fromJson(data.toJson());
                            check.putShift(candidate);
                          } catch (e) {
                            update(
                              () => validation = (e as ArgumentError).message
                                  .toString(),
                            );
                            return;
                          }
                          Navigator.pop(sheetContext);
                          await change(
                            () => data.putShift(candidate),
                            message:
                                'Shift saved. A little more shape to your day.',
                          );
                        },
                        child: Text(
                          shift == null ? 'Add shift' : 'Save changes',
                        ),
                      ),
                    ),
                  if (shift != null) ...[
                    const SizedBox(height: 10),
                    SizedBox(
                      width: double.infinity,
                      child: OutlinedButton.icon(
                        onPressed: () => exportCalendar(shift),
                        icon: const Icon(Icons.open_in_new, size: 18),
                        label: const Text('Add to Google Calendar'),
                        style: OutlinedButton.styleFrom(
                          minimumSize: const Size(0, 52),
                        ),
                      ),
                    ),
                    if (!active)
                      SizedBox(
                        width: double.infinity,
                        child: TextButton(
                          onPressed: () {
                            Navigator.pop(sheetContext);
                            change(
                              () => data.shifts.removeWhere(
                                (s) => s.id == shift.id,
                              ),
                              message: 'Schedule block removed. Logged time is kept.',
                            );
                          },
                          child: Text(
                            'Delete shift',
                            style: TextStyle(color: colors.error),
                          ),
                        ),
                      ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> exportCalendar(Shift shift) async {
    final format = DateFormat("yyyyMMdd'T'HHmmss'Z'");
    final uri = Uri.https('calendar.google.com', '/calendar/render', {
      'action': 'TEMPLATE',
      'text':
          'Relay · ${shift.kind == ShiftKind.focus ? 'Focus time' : 'Baby Time'}',
      'dates':
          '${format.format(shift.start.toUtc())}/${format.format(shift.end.toUtc())}',
      'details':
          'Planned with Relay. Changes in Relay are not synced to this event.',
    });
    try {
      if (!await launchUrl(uri, mode: LaunchMode.externalApplication)) {
        toast('Could not open Google Calendar.');
      }
    } catch (_) {
      toast('Could not open Google Calendar.');
    }
  }
}
