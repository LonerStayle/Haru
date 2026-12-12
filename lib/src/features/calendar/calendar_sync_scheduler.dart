import 'dart:async';

import 'package:flutter/widgets.dart';

import 'calendar_sync_coordinator.dart';

/// 자동 동기화 트리거. **연결된 모든 서비스**를 한 tick 에 돈다.
///
/// 시작·포그라운드 복귀·5분 주기에는 양방향으로 동기화한다.
/// 새 작업은 짧게 모아 전송만 하고, 캘린더 변경분은 다음 주기에 받는다.
class CalendarSyncScheduler with WidgetsBindingObserver {
  CalendarSyncScheduler({
    required this.coordinators,
    required this.autoSyncEnabled,
    this.interval = const Duration(minutes: 5),
  });

  /// 서비스별 코디네이터 (구글 / Microsoft). 연결 안 된 쪽은 스스로 skip 한다.
  ///
  /// **순차로 돈다.** 동시에 돌리면 두 수신 결과가 같은 할 일을 겹쳐 쓰는 경합이
  /// 생기고, 그 경합은 재현이 어렵다. 5분 주기 작업이라 순차로도 충분하다.
  final List<CalendarSyncCoordinator> coordinators;

  /// 호출 시점의 자동 동기화 설정 — 사용자가 끄면 다음 tick 부터 멈춘다.
  final bool Function() autoSyncEnabled;

  final Duration interval;

  Timer? _timer;
  Timer? _pushTimer;
  Future<void> _tail = Future.value();

  /// 진행 중인 요청의 정리가 끝난 뒤 계정이나 DB를 닫을 수 있게 한다.
  Future<void> get idle => _tail;

  void schedulePush() {
    _pushTimer?.cancel();
    if (!_started || !autoSyncEnabled()) return;
    _pushTimer = Timer(const Duration(milliseconds: 400), () {
      unawaited(_tick(pushOnly: true));
    });
  }

  bool _started = false;

  /// 앱 시작 시 1회 호출. 즉시 한 번 돌리고 주기 타이머를 건다.
  void start() {
    if (_started) return;
    _started = true;
    WidgetsBinding.instance.addObserver(this);
    unawaited(_tick());
    _restartTimer();
  }

  void dispose() {
    if (!_started) return;
    _started = false;
    _pushTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    _timer = null;
  }

  /// 사용자가 "지금 동기화" 를 눌렀을 때 — 자동 동기화 설정과 무관하게 돈다.
  ///
  /// 한 서비스라도 실패하거나 재인증이 필요하면 [CalendarSyncNowFailed] 를 던진다 —
  /// 설정 화면이 결과를 사실대로 알리게(예전엔 실패해도 "동기화했어요" 였다).
  /// 나머지 서비스는 끝까지 돈다(실패 격리).
  Future<void> syncNow() => _enqueue(pushOnly: false);

  // 수신 도중 등록된 작업도 앞선 동기화가 끝난 직후 처리한다.
  Future<void> _enqueue({required bool pushOnly}) {
    final result = _tail.then((_) => _run(pushOnly));
    _tail = result.catchError((Object _) {});
    return result;
  }

  Future<void> _run(bool pushOnly) async {
    var failed = false;
    var authRequired = false;
    for (final coordinator in coordinators) {
      final outcome = pushOnly
          ? await coordinator.pushPending()
          : await coordinator.syncNow();
      failed =
          failed ||
          outcome.failed ||
          outcome.push.retryable > 0 ||
          outcome.push.dropped > 0;
      authRequired = authRequired || outcome.authRequired;
    }
    if (failed || authRequired) {
      throw CalendarSyncNowFailed(authRequired: authRequired);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.resumed:
        unawaited(_tick());
        _restartTimer();
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
        // 방금 저장한 변경은 400ms를 기다리지 않고 전송한다. 주기 조회는 멈춘다.
        final pending = _pushTimer?.isActive ?? false;
        _pushTimer?.cancel();
        _timer?.cancel();
        _timer = null;
        if (pending) unawaited(_tick(pushOnly: true));
      case AppLifecycleState.inactive:
      case AppLifecycleState.detached:
        break;
    }
  }

  void _restartTimer() {
    _timer?.cancel();
    _timer = Timer.periodic(interval, (_) => unawaited(_tick()));
  }

  Future<void> _tick({bool pushOnly = false}) async {
    if (!autoSyncEnabled()) return;
    try {
      await _enqueue(pushOnly: pushOnly);
    } on CalendarSyncNowFailed catch (e) {
      debugPrint('[solo_todo] 자동 동기화 실패: $e');
    }
  }
}

/// "지금 동기화" 실패 — [authRequired] 면 다시 연결이 필요하다.
class CalendarSyncNowFailed implements Exception {
  const CalendarSyncNowFailed({this.authRequired = false});

  final bool authRequired;

  @override
  String toString() => 'CalendarSyncNowFailed(authRequired: $authRequired)';
}
