import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;

import '../../core/date_format.dart';
import '../../core/platform.dart';
import '../../core/theme.dart';
import '../../data/providers.dart';
import '../../domain/category.dart';
import '../category/categories_controller.dart';
import 'calendar_event.dart';
import 'calendar_gateway.dart';
import 'calendar_settings.dart';
import 'calendar_sync_scheduler.dart' show CalendarSyncNowFailed;
import 'google_auth_service.dart';
import 'google_calendar_gateway.dart';
import 'google_inbox.dart';
import 'google_inbox_screen.dart';
import 'google_tasks_gateway.dart';
import 'microsoft_auth_service.dart';
import 'microsoft_graph_gateway.dart';

// ---------------------------------------------------------------------------
// Providers — 이 화면과 동기화 서비스가 함께 볼 진입점들.
// ---------------------------------------------------------------------------

/// Google Calendar API 게이트웨이. [calendarAuthProvider] 로부터 파생 —
/// 키 미설정(auth == null)이면 null. 테스트는 `FakeCalendarGateway` 로 override.
final calendarGatewayProvider = Provider<CalendarGateway?>((ref) {
  final auth = ref.watch(calendarAuthProvider);
  return auth == null ? null : GoogleCalendarGateway(auth);
});

/// Calendar 권한과 별도로 동의한 Google Tasks를 사용한다.
final googleTasksGatewayProvider = Provider<CalendarGateway?>((ref) {
  final auth = ref.watch(googleTasksAuthProvider);
  return auth == null ? null : GoogleTasksGateway(auth);
});

/// Microsoft Graph 게이트웨이. Azure 클라이언트 ID 가 없으면 null.
final microsoftGatewayProvider = Provider<CalendarGateway?>((ref) {
  final auth = ref.watch(microsoftAuthProvider);
  return auth == null ? null : MicrosoftGraphGateway(auth);
});

/// provider 로 게이트웨이 고르기 — 화면·동기화 조립이 공통으로 쓴다.
final gatewayForProvider = Provider.family<CalendarGateway?, CalendarProvider>((
  ref,
  provider,
) {
  return switch (provider) {
    CalendarProvider.microsoft => ref.watch(microsoftGatewayProvider),
    CalendarProvider.googleTasks => ref.watch(googleTasksGatewayProvider),
    CalendarProvider.google => ref.watch(calendarGatewayProvider),
  };
});

/// provider 로 인증 고르기 (연결 / 연결 해제 버튼용).
final authForProvider = Provider.family<CalendarAuth?, CalendarProvider>((
  ref,
  provider,
) {
  return switch (provider) {
    CalendarProvider.microsoft => ref.watch(microsoftAuthProvider),
    CalendarProvider.googleTasks => ref.watch(googleTasksAuthProvider),
    CalendarProvider.google => ref.watch(calendarAuthProvider),
  };
});

/// 그 서비스의 연동을 사용자에게 노출할지 (OAuth 키가 빌드에 있는가).
final calendarAvailableFor = Provider.family<bool, CalendarProvider>((
  ref,
  provider,
) {
  return provider == CalendarProvider.microsoft
      ? ref.watch(microsoftCalendarAvailableProvider)
      : ref.watch(googleCalendarAvailableProvider);
});

/// 사용자가 접근 가능한 캘린더 목록 — 네트워크 호출. "연결됨" 상태에서만 watch 된다.
/// autoDispose — 화면을 벗어나면 캐시를 버려, 재진입 시 항상 최신 목록을 다시 받는다.
final calendarListProvider = FutureProvider.autoDispose
    .family<List<CalendarInfo>, CalendarProvider>((ref, provider) async {
      final gateway = ref.watch(gatewayForProvider(provider));
      if (gateway == null) return const [];
      return gateway.listCalendars();
    });

/// 캘린더 동기화 대기열 길이 — `CalendarOpsDao.watchCount` 위임.
/// 이 저장소 관례: 위젯 테스트는 Drift stream 을 직접 쓰지 않고 이 provider 를
/// override 해서 값을 주입한다.
final calendarPendingOpsCountProvider = StreamProvider.autoDispose<int>((ref) {
  return ref.watch(appDatabaseProvider).calendarOpsDao.watchCount();
});

/// "지금 동기화" 버튼의 실행부.
///
/// 동기화 서비스 쪽(`calendar_providers.dart`)이 이 provider 를 override 해서
/// 실제 동기화 함수를 주입한다 — 화면 코드는 그대로 두고 버튼만 살아난다.
final calendarSyncNowActionProvider = Provider<Future<void> Function()?>(
  (ref) => null,
);

// ---------------------------------------------------------------------------
// 화면
// ---------------------------------------------------------------------------

/// 캘린더 연동 설정 화면 (설정 > Google Calendar / Microsoft 365).
///
/// **한 화면이 두 서비스를 모두 담당한다** — [provider] 만 다르다. 구글용과
/// Microsoft 용 화면을 따로 두면 항목 하나 고칠 때마다 두 곳을 고쳐야 하고,
/// 반드시 한쪽을 빠뜨린다.
///
/// 3 상태:
/// - **키 없음** — 안내만. OAuth 클라이언트 키 자체가 없는 설정 문제다.
/// - **미연결** — [계정 연결] 버튼만 노출.
/// - **연결됨** — 쓰기 캘린더 선택 / 가져올 캘린더 + 카테고리 매핑 / 옵션 /
///   동기화 상태 전부 노출.
class CalendarSettingsScreen extends ConsumerStatefulWidget {
  const CalendarSettingsScreen({
    super.key,
    this.provider = CalendarProvider.google,
  });

  /// 이 화면이 다루는 캘린더 서비스.
  final CalendarProvider provider;

  static Future<void> show(
    BuildContext context, {
    CalendarProvider provider = CalendarProvider.google,
  }) {
    return Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => CalendarSettingsScreen(provider: provider),
      ),
    );
  }

  @override
  ConsumerState<CalendarSettingsScreen> createState() =>
      _CalendarSettingsScreenState();
}

class _CalendarSettingsScreenState
    extends ConsumerState<CalendarSettingsScreen> {
  /// 연결 / 연결 해제 / 재연결 진행 중 — 버튼 잠금 공용.
  bool _connectBusy = false;

  /// "지금 동기화" 진행 중.
  bool _syncBusy = false;

  /// 연결 시도 번호 — "취소" 를 누르면 올려서, 늦게 끝난 옛 시도의 결과를 버린다.
  /// (브라우저 로그인 대기는 중간에 끊을 수 없다 — 결과만 무시한다.)
  int _connectAttempt = 0;

  CalendarProvider get _provider => widget.provider;
  bool get _tasks => _provider == CalendarProvider.googleTasks;

  // The mobile SDK signs out the entire Google account, including other scopes.
  bool _canSignOut(CalendarAuth auth) {
    if (auth is! MobileCalendarAuth) return true;
    final settings = ref.read(calendarSettingsProvider);
    return _tasks ? !settings.connected : !settings.googleTasks.connected;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final available = ref.watch(calendarAvailableFor(_provider));

    return Scaffold(
      appBar: AppBar(title: Text(_provider.label)),
      body: !available
          ? _KeyMissing(theme: theme, provider: _provider)
          : _buildGate(theme),
    );
  }

  Widget _buildGate(ThemeData theme) {
    final settings = ref.watch(calendarSettingsProvider);
    if (!settings.viewFor(_provider).connected) {
      return _NotConnected(
        theme: theme,
        provider: _provider,
        busy: _connectBusy,
        onConnect: _connect,
        onCancel: _cancelConnect,
      );
    }
    return _connectedBody(theme, settings);
  }

  // --- 연결 / 연결 해제 --------------------------------------------------

  Future<void> _connect() async {
    final auth = ref.read(authForProvider(_provider));
    if (auth == null || _connectBusy) return;
    final attempt = ++_connectAttempt;
    setState(() => _connectBusy = true);

    final canSignOut = _canSignOut(auth);
    final tasksGateway = _tasks
        ? ref.read(gatewayForProvider(_provider))
        : null;
    List<CalendarInfo> lists = const [];
    String? error;
    http.Client? client;
    try {
      client = await auth.authedClient();
      if (client != null &&
          tasksGateway != null &&
          attempt == _connectAttempt) {
        lists = await tasksGateway.listCalendars();
        if (lists.isEmpty) error = 'Google Tasks에 할 일 목록을 먼저 만들어 주세요.';
      }
    } catch (e) {
      if (_tasks && client != null) {
        error = e is CalendarGatewayException && e.status == 403
            ? 'Google Tasks 권한과 Google Cloud 프로젝트의 Tasks API 사용 설정을 확인해 주세요.'
            : 'Google 할 일 목록을 불러오지 못했어요. 연결을 확인하고 다시 시도해 주세요.';
      } else {
        client = null;
      }
    } finally {
      client?.close();
    }

    // 사용자가 기다리다 취소했다 — 늦게 온 결과는 버린다. 그사이 브라우저에서 로그인을
    // 마쳤다면 토큰만 저장되고 화면은 미연결로 남는 어긋남이 생기므로 로그아웃해 맞춘다.
    if (attempt != _connectAttempt) {
      if (client != null &&
          canSignOut &&
          _connectAttempt == attempt + 1 &&
          mounted &&
          !ref.read(calendarSettingsProvider).viewFor(_provider).connected) {
        await auth.signOut();
      }
      return;
    }
    if (!mounted) return;
    if (client == null || error != null || (_tasks && lists.isEmpty)) {
      setState(() => _connectBusy = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(error ?? '${_provider.label} 계정 연결이 취소됐거나 실패했어요.'),
          behavior: SnackBarBehavior.floating,
        ),
      );
      return;
    }

    await ref.read(calendarSettingsProvider.notifier).updateConnection(
      _provider,
      (c) {
        if (!_tasks) return c.copyWith(connected: true);
        final ids = lists.map((list) => list.id).toSet();
        return c.copyWith(
          connected: true,
          writeCalendarId: ids.contains(c.writeCalendarId)
              ? c.writeCalendarId
              : lists.first.id,
          readCalendarIds: c.readCalendarIds.where(ids.contains).toList(),
        );
      },
    );
    if (_provider == CalendarProvider.microsoft) await _seedDefaultCalendar();
    if (mounted) setState(() => _connectBusy = false);
  }

  /// 연결 직후 쓰기/읽기 캘린더가 비어 있으면 계정의 기본 캘린더로 채운다.
  ///
  /// Microsoft 는 캘린더 id 가 계정마다 다른 긴 문자열이라 기본값에 미리 넣어둘 수
  /// 없다. 비워둔 채로 두면 "연결은 했는데 아무것도 안 들어온다" 가 되므로, 목록을
  /// 한 번 받아 기본 캘린더를 골라 준다. (구글은 기본값 `primary` 가 이미 유효해
  /// 아무 일도 일어나지 않는다.)
  Future<void> _seedDefaultCalendar() async {
    final view = ref.read(calendarSettingsProvider).viewFor(_provider);
    if (view.writeCalendarId.isNotEmpty && view.readCalendarIds.isNotEmpty) {
      return;
    }
    final gateway = ref.read(gatewayForProvider(_provider));
    if (gateway == null) return;

    List<CalendarInfo> calendars;
    try {
      calendars = await gateway.listCalendars();
    } catch (_) {
      return; // 목록을 못 받아도 연결 자체는 성공이다 — 설정에서 직접 고르면 된다.
    }
    if (calendars.isEmpty) return;
    final primary = calendars.firstWhere(
      (c) => c.primary && c.canWrite,
      orElse: () => calendars.firstWhere(
        (c) => c.canWrite,
        orElse: () => calendars.first,
      ),
    );

    await ref
        .read(calendarSettingsProvider.notifier)
        .updateConnection(
          _provider,
          (c) => c.copyWith(
            writeCalendarId: c.writeCalendarId.isEmpty
                ? primary.id
                : c.writeCalendarId,
            readCalendarIds: c.readCalendarIds.isEmpty
                ? [primary.id]
                : c.readCalendarIds,
          ),
        );
  }

  /// 연결 대기 취소 — 브라우저 창은 사용자가 닫는다.
  void _cancelConnect() {
    _connectAttempt++;
    setState(() => _connectBusy = false);
  }

  /// 연결 해제 확인 — 대기 중인 변경이 있으면 버려진다고 알린다.
  Future<void> _confirmDisconnect() async {
    final pending =
        ref.read(calendarPendingOpsCountProvider).asData?.value ?? 0;
    final ok =
        await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            key: const ValueKey('disconnect-confirm'),
            title: Text('${_provider.label} 연결을 해제할까요?'),
            content: Text(
              (_tasks
                      ? '이 기기의 대기함에서 Google 할 일이 비워져요.\n'
                      : _provider == CalendarProvider.google
                      ? '이 기기의 Google 일정 대기함이 비워져요.\n'
                      : '') +
                  (pending > 0
                      ? '아직 캘린더에 반영되지 않은 변경이 있어요(대기 $pending건).\n'
                            '해제하면 이 서비스로 보낼 변경은 버려져요. 할 일 자체는 그대로 남아요.'
                      : _tasks
                      ? '하루와 Google에 저장된 할 일은 그대로 남아요.'
                      : '할 일은 그대로 남고, 캘린더와 주고받기만 멈춰요.\n'
                            '다시 연결하면 캘린더 선택이 돌아와요.'),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(false),
                child: const Text('취소'),
              ),
              FilledButton(
                key: const ValueKey('disconnect-confirm-ok'),
                onPressed: () => Navigator.of(ctx).pop(true),
                style: FilledButton.styleFrom(
                  backgroundColor: Theme.of(ctx).colorScheme.error,
                ),
                child: const Text('연결 해제'),
              ),
            ],
          ),
        ) ??
        false;
    if (ok && mounted) await _disconnect();
  }

  /// 늦은 동기화 응답이 대기함을 다시 채우지 않도록 연결 상태부터 갱신한다.
  /// 쓰기/읽기 캘린더 선택과 카테고리 매핑은 그대로 보존된다 (재연결 시 복원).
  /// 캘린더 이벤트와 todo 의 calendarEventId 링크는 이 화면이 건드리지 않는다.
  ///
  /// 대기 중인 push 큐는 **이 서비스 것만 비운다**. 연결이 끊긴 상태로 남겨두면
  /// 재연결 시점에 (계정이 바뀌었을 수도 있는데) 오래된 작업이 되살아나 엉뚱한
  /// 캘린더에 재생되거나 실패만 반복한다. 다른 서비스의 대기열은 건드리지 않는다.
  Future<void> _disconnect() async {
    if (_connectBusy) return;
    setState(() => _connectBusy = true);
    try {
      final auth = ref.read(authForProvider(_provider));
      final signOut = auth != null && _canSignOut(auth);
      final ops = ref.read(appDatabaseProvider).calendarOpsDao;
      final inbox = _provider == CalendarProvider.microsoft
          ? null
          : ref.read(googleInboxProvider);
      await ref
          .read(calendarSettingsProvider.notifier)
          .updateConnection(
            _provider,
            (c) => c.copyWith(
              connected: false,
              syncTokens: const {},
              clearLastSyncedAt: true,
            ),
          );
      await Future.wait([
        if (signOut) auth.signOut(),
        ops.clearProvider(_provider),
        if (inbox != null) inbox.clear(provider: _provider),
      ]);
    } finally {
      if (mounted) setState(() => _connectBusy = false);
    }
  }

  /// 캘린더 목록 조회가 재인증 필요(authRequired) 오류를 낸 뒤 사용자가
  /// "다시 연결" 을 눌렀을 때 — 동의를 다시 받고 목록을 새로 받는다.
  Future<void> _reconnect() async {
    await _connect();
    ref.invalidate(calendarListProvider(_provider));
  }

  Future<void> _syncNow() async {
    final action = ref.read(calendarSyncNowActionProvider);
    if (action == null || _syncBusy) return;
    setState(() => _syncBusy = true);
    String message = '동기화했어요';
    try {
      await action();
    } on CalendarSyncNowFailed catch (e) {
      message = e.authRequired
          ? '다시 연결이 필요해요. 위의 "다시 연결" 을 눌러 주세요.'
          : '동기화하지 못했어요. 잠시 뒤 다시 시도해 주세요.';
    } catch (_) {
      // 자세한 오류 처리는 동기화 서비스 책임 — 여기선 결과만 알린다.
      message = '동기화하지 못했어요. 잠시 뒤 다시 시도해 주세요.';
    } finally {
      if (mounted) setState(() => _syncBusy = false);
    }
    if (!mounted) return;
    // 예전엔 결과를 알리지 않아 눌렀는지조차 알 수 없었다.
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        key: const ValueKey('sync-now-result'),
        content: Text(message),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  // --- 연결됨 본문 ---------------------------------------------------------

  Widget _connectedBody(ThemeData theme, CalendarSettings settings) {
    final scheme = theme.colorScheme;
    final calendarsAsync = ref.watch(calendarListProvider(_provider));
    final categories =
        ref.watch(activeCategoriesProvider).asData?.value ?? const <Category>[];
    final pendingCount =
        ref.watch(calendarPendingOpsCountProvider).asData?.value ?? 0;
    final hPad = AppPlatform.isMobile ? AppTokens.space16 : AppTokens.space20;

    return ListView(
      padding: EdgeInsets.symmetric(
        horizontal: hPad,
        vertical: AppTokens.space16,
      ),
      children: [
        _connectionHeader(
          theme,
          scheme,
          needsReauth: calendarsAsync.maybeWhen(
            error: (err, _) =>
                err is CalendarGatewayException &&
                err.kind == CalendarErrorKind.authRequired,
            orElse: () => false,
          ),
        ),
        const SizedBox(height: AppTokens.space16),
        const Divider(height: AppTokens.hairline),
        const SizedBox(height: AppTokens.space16),
        if (_provider != CalendarProvider.microsoft) const GoogleInboxLink(),
        calendarsAsync.when(
          data: (calendars) =>
              _calendarSections(theme, scheme, settings, calendars, categories),
          loading: () => const Padding(
            padding: EdgeInsets.symmetric(vertical: AppTokens.space32),
            child: Center(child: CircularProgressIndicator()),
          ),
          error: (err, _) => _CalendarListError(
            tasks: _tasks,
            theme: theme,
            authRequired:
                err is CalendarGatewayException &&
                err.kind == CalendarErrorKind.authRequired,
            busy: _connectBusy,
            onRetry: () => ref.invalidate(calendarListProvider(_provider)),
            onReconnect: _reconnect,
          ),
        ),
        const SizedBox(height: AppTokens.space16),
        const Divider(height: AppTokens.hairline),
        const SizedBox(height: AppTokens.space8),
        _optionsSection(settings),
        const SizedBox(height: AppTokens.space16),
        const Divider(height: AppTokens.hairline),
        const SizedBox(height: AppTokens.space16),
        _syncFooter(theme, scheme, settings, pendingCount),
      ],
    );
  }

  /// 연결 상태 표시 줄 — 초록 점 + "연결됨" + [연결 해제] 버튼.
  ///
  /// 계정 이메일은 표시하지 않는다: [CalendarAuth] 인터페이스가 로그인 계정의
  /// 이메일을 노출하는 메서드를 갖고 있지 않다 (authedClient/signOut 뿐).
  Widget _connectionHeader(
    ThemeData theme,
    ColorScheme scheme, {
    required bool needsReauth,
  }) {
    return Row(
      children: [
        Container(
          width: 10,
          height: 10,
          decoration: BoxDecoration(
            color: needsReauth ? scheme.error : AppPalette.success,
            shape: BoxShape.circle,
          ),
        ),
        const SizedBox(width: AppTokens.space8),
        Expanded(
          child: Text(
            needsReauth ? '다시 연결이 필요해요' : '연결됨',
            key: const ValueKey('calendar-connection-status'),
            style: theme.textTheme.titleSmall?.copyWith(
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
        if (_connectBusy)
          const SizedBox(
            width: 18,
            height: 18,
            child: CircularProgressIndicator(strokeWidth: 2),
          )
        else
          TextButton(
            key: const ValueKey('disconnect-button'),
            onPressed: _confirmDisconnect,
            child: const Text('연결 해제'),
          ),
      ],
    );
  }

  Widget _calendarSections(
    ThemeData theme,
    ColorScheme scheme,
    CalendarSettings settings,
    List<CalendarInfo> calendars,
    List<Category> categories,
  ) {
    final view = settings.viewFor(_provider);
    // 읽기 전용 캘린더(공휴일 등)는 쓰기 대상에서 제외.
    final writable = calendars.where((c) => c.canWrite).toList();
    final writeValue = writable
        .where(
          (c) =>
              c.id == view.writeCalendarId ||
              (_provider == CalendarProvider.google &&
                  c.primary &&
                  view.writeCalendarId == 'primary'),
        )
        .firstOrNull
        ?.id;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          _tasks ? '등록할 할 일 목록' : '할 일을 등록할 캘린더',
          style: theme.textTheme.labelLarge?.copyWith(
            fontWeight: FontWeight.w700,
          ),
        ),
        const SizedBox(height: AppTokens.space8),
        if (_provider == CalendarProvider.google)
          const Text(
            '여기서는 Google 일정으로 등록해요. 할 일로 등록하려면 설정에서 Google Tasks를 연결하세요. 생일 등록은 지원하지 않아요.',
          ),
        if (_tasks)
          const Text(
            '제목, 메모, 날짜, 완료 상태를 동기화해요. 시각은 하루에만 저장되고 반복은 Google 일정으로 등록할 수 있어요.',
          ),
        if (writable.isEmpty)
          Text(
            _tasks ? '등록할 할 일 목록이 없어요.' : '쓰기 가능한 캘린더가 없어요.',
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurface.withValues(alpha: 0.6),
            ),
          )
        else
          DropdownButton<String>(
            key: const ValueKey('write-calendar-dropdown'),
            isExpanded: true,
            value: writeValue,
            hint: Text(_tasks ? '할 일 목록 선택' : '캘린더 선택'),
            items: [
              for (final c in writable)
                DropdownMenuItem(
                  value: c.id,
                  child: Text(c.summary, overflow: TextOverflow.ellipsis),
                ),
            ],
            onChanged: (id) {
              if (id == null) return;
              ref
                  .read(calendarSettingsProvider.notifier)
                  .updateConnection(
                    _provider,
                    (c) => c.copyWith(writeCalendarId: id),
                  );
            },
          ),
        const SizedBox(height: AppTokens.space20),
        Text(
          _tasks ? '가져올 할 일 목록' : '가져올 캘린더',
          style: theme.textTheme.labelLarge?.copyWith(
            fontWeight: FontWeight.w700,
          ),
        ),
        const SizedBox(height: AppTokens.space4),
        if (_provider == CalendarProvider.google)
          const Text('선택한 캘린더의 새 일정은 대기함에 모여요. 등록만 하려면 모두 해제하세요.'),
        if (_tasks)
          const Text(
            '선택한 목록의 미완료 할 일을 대기함에 모아요. 이미 연결한 할 일은 목록 선택과 관계없이 동기화해요.',
          ),
        if (!_tasks && calendars.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: AppTokens.space8),
            child: Text(
              '연결된 캘린더가 없어요.',
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurface.withValues(alpha: 0.6),
              ),
            ),
          )
        else
          for (final c in calendars)
            _readCalendarRow(theme, scheme, settings, c, categories),
        _defaultProviderRow(theme, scheme, settings),
      ],
    );
  }

  /// 새 할 일을 어느 서비스에 올릴지. 두 서비스를 동시에 연결했을 때만 의미가 있어
  /// 그때만 노출한다 — 한쪽만 켠 대표님에게 고민거리를 만들지 않는다.
  Widget _defaultProviderRow(
    ThemeData theme,
    ColorScheme scheme,
    CalendarSettings settings,
  ) {
    final connected = CalendarProvider.values
        .where((p) => settings.viewFor(p).connected)
        .toList();
    // 항목이 없을 때는 여백까지 통째로 사라져야 한다 — 안 그러면 아래 내용이
    // 이유 없이 밀려 내려간다.
    if (connected.length < 2) return const SizedBox.shrink();

    return Padding(
      padding: const EdgeInsets.only(top: AppTokens.space20),
      child: Row(
        children: [
          Expanded(
            child: Text(
              settings.googleTasks.connected ? '기본 등록 위치' : '새 할 일을 올릴 캘린더',
              style: theme.textTheme.labelLarge?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          DropdownButton<CalendarProvider>(
            key: const ValueKey('default-provider-dropdown'),
            value: settings.creationTarget()?.provider,
            items: [
              for (final p in connected)
                DropdownMenuItem(value: p, child: Text(p.label)),
            ],
            onChanged: (p) {
              if (p == null) return;
              ref
                  .read(calendarSettingsProvider.notifier)
                  .update((s) => s.copyWith(defaultProvider: p));
            },
          ),
        ],
      ),
    );
  }

  Widget _readCalendarRow(
    ThemeData theme,
    ColorScheme scheme,
    CalendarSettings settings,
    CalendarInfo calendar,
    List<Category> categories,
  ) {
    final view = settings.viewFor(_provider);
    final primary = _provider == CalendarProvider.google && calendar.primary;
    final readId = primary && view.readCalendarIds.contains('primary')
        ? 'primary'
        : calendar.id;
    final checked = view.readCalendarIds.contains(readId);
    final mapped = view.categoryMap[readId] ?? view.categoryMap[calendar.id];
    final fallback = settings.defaultCategoryId.isNotEmpty
        ? settings.defaultCategoryId
        : (categories.isNotEmpty ? categories.first.id : null);
    final currentCategoryId =
        (mapped != null && categories.any((cat) => cat.id == mapped))
        ? mapped
        : fallback;

    return Padding(
      padding: EdgeInsets.symmetric(
        vertical: AppPlatform.isMobile ? AppTokens.space2 : AppTokens.space4,
      ),
      child: Row(
        children: [
          Checkbox(
            key: ValueKey('read-cal-checkbox-${calendar.id}'),
            value: checked,
            visualDensity: AppPlatform.isMobile
                ? VisualDensity.compact
                : VisualDensity.standard,
            onChanged: (v) {
              final set = Set<String>.of(view.readCalendarIds);
              if (v ?? false) {
                set.add(calendar.id);
              } else {
                set.remove(calendar.id);
                if (primary) set.remove('primary');
              }
              ref
                  .read(calendarSettingsProvider.notifier)
                  .updateConnection(
                    _provider,
                    (c) => c.copyWith(readCalendarIds: set.toList()),
                  );
            },
          ),
          Expanded(
            child: Text(
              calendar.summary,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodyMedium,
            ),
          ),
          if (_provider == CalendarProvider.microsoft) ...[
            const SizedBox(width: AppTokens.space8),
            if (categories.isEmpty)
              Text(
                '카테고리 없음',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onSurface.withValues(alpha: 0.5),
                ),
              )
            else
              DropdownButton<String>(
                key: ValueKey('read-cal-category-${calendar.id}'),
                value: currentCategoryId,
                items: [
                  for (final cat in categories)
                    DropdownMenuItem(value: cat.id, child: Text(cat.label)),
                ],
                onChanged: (catId) {
                  if (catId == null) return;
                  final map = Map<String, String>.of(view.categoryMap)
                    ..[readId] = catId;
                  ref
                      .read(calendarSettingsProvider.notifier)
                      .updateConnection(
                        _provider,
                        (c) => c.copyWith(categoryMap: map),
                      );
                },
              ),
          ],
        ],
      ),
    );
  }

  Widget _optionsSection(CalendarSettings settings) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // 아래 두 옵션은 서비스별이 아니라 **모든 캘린더 연동 공통**이다 — Google·
        // Microsoft 어느 화면에서 바꿔도 같이 바뀐다는 걸 제목으로 밝힌다.
        Text(
          _tasks ? '공통 옵션 · 모든 연동에 적용' : '공통 옵션 · 모든 캘린더에 적용',
          key: const ValueKey('calendar-common-options'),
          style: theme.textTheme.labelLarge?.copyWith(
            fontWeight: FontWeight.w700,
          ),
        ),
        if (!_tasks)
          CheckboxListTile(
            key: const ValueKey('import-invited-checkbox'),
            contentPadding: EdgeInsets.zero,
            controlAffinity: ListTileControlAffinity.leading,
            dense: true,
            value: settings.importInvited,
            title: const Text('초대받은 일정도 가져오기'),
            onChanged: (v) {
              ref
                  .read(calendarSettingsProvider.notifier)
                  .update((s) => s.copyWith(importInvited: v ?? false));
            },
          ),
        CheckboxListTile(
          key: const ValueKey('auto-sync-checkbox'),
          contentPadding: EdgeInsets.zero,
          controlAffinity: ListTileControlAffinity.leading,
          dense: true,
          value: settings.autoSync,
          title: const Text('자동 동기화 (5분)'),
          onChanged: (v) {
            ref
                .read(calendarSettingsProvider.notifier)
                .update((s) => s.copyWith(autoSync: v ?? false));
          },
        ),
      ],
    );
  }

  /// "오늘 14:05" / "9/24 14:05" — 시각만 있으면 며칠 전 동기화인지 알 수 없었다.
  String _syncedLabel(DateTime at) {
    final now = ref.read(nowProvider)();
    final sameDay =
        at.year == now.year && at.month == now.month && at.day == now.day;
    return sameDay
        ? '오늘 ${KoDate.time(at)}'
        : '${KoDate.shortDate(at)} ${KoDate.time(at)}';
  }

  Widget _syncFooter(
    ThemeData theme,
    ColorScheme scheme,
    CalendarSettings settings,
    int pendingCount,
  ) {
    final lastSyncedAt = settings.viewFor(_provider).lastSyncedAt;
    final lastSyncedLabel = lastSyncedAt == null
        ? '동기화 기록 없음'
        : '마지막 동기화 ${_syncedLabel(lastSyncedAt.toLocal())}';
    final syncAvailable = ref.watch(calendarSyncNowActionProvider) != null;

    return Row(
      children: [
        Expanded(
          child: Text(
            '$lastSyncedLabel · 대기 $pendingCount건',
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurface.withValues(alpha: 0.6),
            ),
          ),
        ),
        if (_syncBusy)
          const SizedBox(
            width: 18,
            height: 18,
            child: CircularProgressIndicator(strokeWidth: 2),
          )
        else
          TextButton(
            key: const ValueKey('sync-now-button'),
            onPressed: syncAvailable ? _syncNow : null,
            child: const Text('지금 동기화'),
          ),
      ],
    );
  }
}

class _KeyMissing extends StatelessWidget {
  const _KeyMissing({required this.theme, required this.provider});
  final ThemeData theme;
  final CalendarProvider provider;

  @override
  Widget build(BuildContext context) {
    final scheme = theme.colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(AppTokens.space24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.event_busy_outlined,
              size: 48,
              color: scheme.onSurface.withValues(alpha: 0.3),
            ),
            const SizedBox(height: AppTokens.space16),
            Text(
              '${provider.label} 연동이 아직 설정되지 않았어요',
              textAlign: TextAlign.center,
              style: theme.textTheme.titleSmall?.copyWith(
                color: scheme.onSurface.withValues(alpha: 0.7),
              ),
            ),
            const SizedBox(height: AppTokens.space8),
            Text(
              'OAuth 클라이언트 키가 설정되면 이 화면에서 연결할 수 있어요.',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurface.withValues(alpha: 0.45),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _NotConnected extends StatelessWidget {
  const _NotConnected({
    required this.theme,
    required this.provider,
    required this.busy,
    required this.onConnect,
    required this.onCancel,
  });

  final ThemeData theme;
  final CalendarProvider provider;
  final bool busy;
  final VoidCallback onConnect;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final scheme = theme.colorScheme;
    final account = provider == CalendarProvider.microsoft
        ? 'Microsoft 회사 계정'
        : 'Google 계정';
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(AppTokens.space24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              provider == CalendarProvider.googleTasks
                  ? Icons.task_alt_outlined
                  : Icons.event_available_outlined,
              size: 48,
              color: scheme.primary.withValues(alpha: 0.6),
            ),
            const SizedBox(height: AppTokens.space16),
            Text(
              provider == CalendarProvider.googleTasks
                  ? 'Google 할 일의 제목, 메모, 날짜, 완료 상태를 하루와 동기화해요. 가져올 목록은 연결 후 직접 골라 주세요.'
                  : '$account을 연결하면\n할 일을 캘린더에 자동으로 등록할 수 있어요',
              textAlign: TextAlign.center,
              style: theme.textTheme.titleSmall?.copyWith(
                color: scheme.onSurface.withValues(alpha: 0.75),
              ),
            ),
            const SizedBox(height: AppTokens.space20),
            FilledButton.icon(
              key: const ValueKey('connect-button'),
              onPressed: busy ? null : onConnect,
              icon: busy
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    )
                  : const Icon(Icons.login),
              label: Text('$account 연결'),
            ),
            // 로그인은 브라우저(폰은 계정 선택 창)에서 이어진다 — 무엇을 기다리는지 알리고
            // 그만둘 길을 준다.
            if (busy) ...[
              const SizedBox(height: AppTokens.space12),
              Text(
                AppPlatform.isDesktop
                    ? '브라우저에서 로그인을 마쳐 주세요'
                    : '계정 선택 창에서 로그인을 마쳐 주세요',
                key: const ValueKey('connect-waiting'),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onSurface.withValues(alpha: 0.6),
                ),
              ),
              TextButton(
                key: const ValueKey('connect-cancel'),
                onPressed: onCancel,
                child: const Text('취소'),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _CalendarListError extends StatelessWidget {
  final bool tasks;
  const _CalendarListError({
    required this.tasks,
    required this.theme,
    required this.authRequired,
    required this.busy,
    required this.onRetry,
    required this.onReconnect,
  });

  final ThemeData theme;
  final bool authRequired;
  final bool busy;
  final VoidCallback onRetry;
  final VoidCallback onReconnect;

  @override
  Widget build(BuildContext context) {
    final scheme = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: AppTokens.space24),
      child: Column(
        children: [
          Icon(Icons.error_outline, size: 32, color: scheme.error),
          const SizedBox(height: AppTokens.space8),
          Text(
            authRequired
                ? '다시 연결이 필요해요.'
                : tasks
                ? 'Google 할 일 목록을 불러오지 못했어요.'
                : '캘린더 목록을 불러오지 못했어요.',
            style: theme.textTheme.bodyMedium,
          ),
          const SizedBox(height: AppTokens.space12),
          TextButton(
            key: const ValueKey('calendar-list-retry'),
            onPressed: busy ? null : (authRequired ? onReconnect : onRetry),
            child: Text(authRequired ? '다시 연결' : '재시도'),
          ),
        ],
      ),
    );
  }
}
