import 'dart:convert';

// foundation 전체를 들이면 그쪽 `Category` 가 도메인 `Category` 와 충돌한다.
import 'package:drift/drift.dart' show Value;
import 'package:flutter/foundation.dart' show debugPrint;

import '../../data/local/app_database.dart';
import '../../data/local/calendar_ops_dao.dart';
import '../../data/todo_repository.dart';
import '../../domain/category.dart';
import '../../domain/recurrence_materializer.dart';
import '../../domain/todo.dart';
import 'calendar_event.dart';
import 'calendar_gateway.dart';
import 'calendar_merge.dart';
import 'calendar_op_decider.dart';
import 'calendar_service.dart';
import 'calendar_settings.dart';
import 'event_import_filter.dart';
import 'event_to_todo.dart';
import 'google_inbox.dart';

/// 큐 한 번 비우기의 결과. 설정 화면이 상태를 보여주는 데 쓴다.
class PushResult {
  const PushResult({
    this.succeeded = 0,
    this.retryable = 0,
    this.dropped = 0,
    this.authRequired = false,
  });

  /// 구글에 반영된 항목 수.
  final int succeeded;

  /// 실패했지만 큐에 남아 다시 시도될 항목 수.
  final int retryable;

  /// 더 할 일이 없어 큐에서 내린 항목 수 (대상이 사라졌거나 재시도 상한 초과).
  final int dropped;

  /// 재인증이 필요해 중단됐는가. 설정 화면이 "다시 연결" 을 띄운다.
  final bool authRequired;

  @override
  String toString() =>
      'PushResult(성공 $succeeded, 재시도 $retryable, 폐기 $dropped, '
      '재인증 필요 $authRequired)';
}

/// 수신 1회의 결과.
class PullResult {
  const PullResult({
    this.imported = 0,
    this.updated = 0,
    this.deleted = 0,
    this.unlinked = 0,
    this.skipped = 0,
    this.authRequired = false,
    this.newSyncTokens = const {},
    this.expiredCalendars = const {},
    this.failedCalendars = const {},
  });

  /// 캘린더에서 새로 들어온 할 일 수.
  final int imported;

  /// 캘린더 쪽 수정이 반영된 할 일 수.
  final int updated;

  /// 캘린더에서 지워져 함께 삭제된 할 일 수 (유입 항목).
  final int deleted;

  /// 캘린더에서 지워졌지만 할 일은 남기고 연결만 끊은 수 (앱이 만든 항목).
  final int unlinked;

  /// 필터에 걸려 들이지 않은 이벤트 수.
  final int skipped;

  final bool authRequired;

  /// 캘린더 id → 다음 회차에 쓸 토큰. 호출자가 설정에 저장한다.
  final Map<String, String> newSyncTokens;

  /// 토큰이 만료돼 전체 재수집으로 폴백한 캘린더들.
  final Set<String> expiredCalendars;
  final Set<String> failedCalendars;

  @override
  String toString() =>
      'PullResult(유입 $imported, 갱신 $updated, 삭제 $deleted, '
      '연결해제 $unlinked, 건너뜀 $skipped)';
}

/// 앱 → 캘린더 방향의 실행부. 큐에 쌓인 작업을 캘린더 서비스에 반영한다.
///
/// **서비스 하나당 인스턴스 하나**다 ([gateway] 의 provider 가 곧 이 서비스의
/// 담당 범위). 큐에서도 자기 provider 의 작업만 집어간다 — 섞이면 구글 이벤트 id 가
/// 그래프로 날아가 404 만 반복한다.
///
/// 기존 Supabase outbox 와 달리 **항목이 서로 독립**이다. 하나가 실패해도 나머지를
/// 계속 진행한다 — 캘린더 작업은 서로 순서 의존이 없고, 한 건의 rate limit 때문에
/// 나머지 전부가 막히면 사용자는 "동기화가 죽었다" 고 느낀다.
///
/// 예외는 재인증뿐이다. 토큰이 무효한 상태에서는 어떤 재시도도 무의미하므로 즉시
/// 멈추고 큐를 그대로 보존한다.
class CalendarSyncService {
  CalendarSyncService({
    required this.gateway,
    required this.ops,
    required this.repo,
    this.inbox,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  final CalendarGateway gateway;
  final CalendarOpsDao ops;
  final TodoRepository repo;
  final GoogleInbox? inbox;
  final DateTime Function() _now;

  /// 이 인스턴스가 담당하는 서비스.
  CalendarProvider get provider => gateway.provider;
  bool get _tasks => provider == CalendarProvider.googleTasks;

  bool _matches(Todo todo, CalendarOpRow op) =>
      CalendarProvider.fromWire(todo.calendarProvider) == provider &&
      (!_tasks || todo.calendarId == op.calendarId);

  /// 재시도 상한. 넘으면 큐에서 내리고 마지막 오류만 남긴다 —
  /// 고칠 수 없는 작업이 큐에 영원히 남아 매 동기화를 지연시키는 것을 막는다.
  static const maxAttempts = 5;

  /// 시도 횟수별 대기 시간. rate limit 은 금방 풀리지 않으므로 빠르게 벌린다.
  static const _backoff = [
    Duration(minutes: 1),
    Duration(minutes: 5),
    Duration(minutes: 30),
  ];

  /// 큐를 한 번 비운다. 이미 진행 중이면 중복 실행하지 않는다.
  Future<PushResult> flushPending() async {
    if (_flushing) return const PushResult();
    _flushing = true;
    try {
      return await _doFlush();
    } finally {
      _flushing = false;
    }
  }

  bool _flushing = false;

  Future<PushResult> _doFlush() async {
    final due = await ops.dueOps(_now(), provider: provider);
    var succeeded = 0;
    var retryable = 0;
    var dropped = 0;

    for (final op in due) {
      try {
        if (!await ops.isPending(op.id)) continue;
        final handled = await _apply(op);
        await ops.removeById(op.id);
        if (handled) {
          succeeded++;
        } else {
          dropped++;
        }
      } on CalendarGatewayException catch (e) {
        if (e.kind == CalendarErrorKind.authRequired) {
          // 재인증 전에는 남은 항목도 전부 같은 실패다. 큐를 보존하고 즉시 중단.
          return PushResult(
            succeeded: succeeded,
            retryable: retryable,
            dropped: dropped,
            authRequired: true,
          );
        }
        final attempts = op.attempts + 1;
        if (!e.isRetryable || attempts >= maxAttempts) {
          debugPrint('[solo_todo] 캘린더 작업 폐기 (${op.kind}): $e');
          await ops.removeById(op.id);
          dropped++;
        } else {
          await ops.bumpAttempt(
            op.id,
            attempts: attempts,
            lastError: e.toString(),
            nextAttemptAt: _now().add(_backoffFor(attempts)),
          );
          retryable++;
        }
      }
    }

    return PushResult(
      succeeded: succeeded,
      retryable: retryable,
      dropped: dropped,
    );
  }

  Duration _backoffFor(int attempts) =>
      _backoff[(attempts - 1).clamp(0, _backoff.length - 1)];

  /// 작업 1건 실행. 실제로 구글에 뭔가 반영했으면 true, 할 일이 없어졌으면 false.
  Future<bool> _apply(CalendarOpRow op) async {
    // 큐에 쌓인 뒤에도 할 일은 계속 바뀐다 — 스냅샷이 아니라 **지금 상태**를 보낸다.
    final todo = await repo.getById(op.todoId);

    switch (op.kind) {
      case 'delete':
        final eventId = op.eventId;
        if (eventId == null) return false;
        if (todo != null &&
            todo.calendarEventId == eventId &&
            _matches(todo, op) &&
            eligibleForRegistration(todo, provider)) {
          return true; // 삭제 전 날짜 복구 또는 되돌리기
        }
        await gateway.deleteEvent(op.calendarId, eventId);
        final latest = await repo.getById(op.todoId);
        if (latest != null &&
            latest.calendarEventId == eventId &&
            _matches(latest, op)) {
          final detached = latest.copyWith(
            calendarEventId: null,
            calendarId: null,
            calendarProvider: null,
            calendarOrigin: 'app',
          );
          await repo.upsert(detached);
          // If an undo raced the network, keep the item on its original service.
          if (eligibleForRegistration(detached, provider)) {
            await ops.enqueue(
              op.copyWith(
                kind: 'create',
                eventId: const Value(null),
                payload: Value(jsonEncode(detached.toJson())),
              ),
            );
            return _apply(
              op.copyWith(kind: 'create', eventId: const Value(null)),
            );
          }
        }
        return true;

      case 'create':
        if (todo == null || !eligibleForRegistration(todo, provider)) {
          return false;
        }
        // 다른 기기가 먼저 만들었을 수 있다. 그대로 create 하면 이벤트가 둘이 된다.
        final existing = todo.calendarEventId;
        if (existing != null) {
          if (!_matches(todo, op)) return false;
          if (_tasks) return true;
          await gateway.updateEvent(
            todo.calendarId ?? op.calendarId,
            existing,
            _buildEvent(todo),
          );
          return true;
        }
        final created = await gateway.insertEvent(
          op.calendarId,
          _buildEvent(todo),
        );
        if (created == null || created.isEmpty) {
          throw CalendarGatewayException.permanent('등록한 항목의 ID가 없어요.');
        }
        await _saveLink(todo, created, op);
        return true;

      case 'update':
        final eventId = op.eventId;
        if (eventId == null) return false;
        // 갱신하려는데 할 일이 사라졌다면 이벤트도 남을 이유가 없다.
        if (todo != null &&
            (!_matches(todo, op) || todo.calendarEventId != eventId)) {
          return false;
        }
        if (todo == null || (!_tasks && todo.dueAt == null)) {
          await gateway.deleteEvent(op.calendarId, eventId);
          return true;
        }
        await gateway.updateEvent(
          op.calendarId,
          eventId,
          _updateFields(op, todo),
        );
        return true;

      default:
        return false;
    }
  }

  // 제목 편집으로 반복 일정의 기준 시간대가 UTC로 바뀌지 않게 한다.
  CalEvent _updateFields(CalendarOpRow op, Todo todo) {
    if (_tasks) {
      final payload = op.payload;
      final data = payload == null ? null : jsonDecode(payload);
      final fields = data is Map ? data['taskFields'] : null;
      return _buildEvent(
        todo,
        fields: fields is List ? fields.whereType<String>().toSet() : null,
      );
    }
    final event = _buildEvent(todo);
    if (provider != CalendarProvider.google ||
        !todo.isFromCalendar ||
        op.payload == null) {
      return event;
    }
    Object? data;
    try {
      data = jsonDecode(op.payload!);
    } on FormatException {
      return event;
    }
    final fields = data is Map ? data['googlePatch'] : null;
    if (fields is! Map) return event;
    return CalEvent(
      fromCalendar: true,
      title: fields['title'] == true ? event.title : null,
      start: fields['time'] == true ? event.start : null,
      end: fields['time'] == true ? event.end : null,
    );
  }

  CalEvent _buildEvent(Todo todo, {Set<String>? fields}) {
    if (!_tasks) return CalendarService.buildEvent(todo);
    final due = todo.dueAt?.toLocal();
    return CalEvent(
      title: todo.title,
      description: todo.description,
      start: due == null
          ? null
          : CalEventTime.allDay(DateTime(due.year, due.month, due.day)),
      markDone: todo.isDone,
      taskFields: fields,
    );
  }

  /// 생성된 이벤트 id 를 할 일에 붙인다.
  ///
  /// Calendar 일정은 기존 시각을 보존한다. Tasks는 서명이 없어서 링크 변경 시각을 반영한다. 이벤트에 심어둔 서명(`haruRev`)이 push 시점의
  /// `updatedAt` 이라, 여기서 시각을 갱신하면 서명과 어긋나 다음 수신에서 자기 변경을
  /// echo 로 인식하지 못한다.
  Future<void> _saveLink(Todo todo, String eventId, CalendarOpRow op) async {
    final calendarId = op.calendarId;
    if (!await ops.isPending(op.id)) {
      // This specific insertion was cancelled or replaced during the request.
      await gateway.deleteEvent(calendarId, eventId);
      return;
    }
    // 네트워크를 기다리는 동안 바뀐 내용을 옛 스냅샷으로 덮거나 삭제된 항목을 되살리지 않는다.
    final latest = await repo.getById(todo.id);
    if (latest?.calendarEventId != null) return;
    if (latest == null ||
        (_tasks ? !canRegisterGoogleTask(latest) : latest.dueAt == null) ||
        latest.type != TodoType.task) {
      await gateway.deleteEvent(calendarId, eventId);
      return;
    }
    final linkedAt = _now();
    await repo.upsert(
      latest.copyWith(
        updatedAt: _tasks && linkedAt.isAfter(latest.updatedAt)
            ? linkedAt
            : latest.updatedAt,
        calendarEventId: eventId,
        calendarId: calendarId,
        // 어느 서비스에 묶였는지 함께 남긴다 — 이후 수정·삭제가 이 값으로 라우팅된다.
        calendarProvider: provider.wire,
      ),
    );
    if (latest != todo) {
      final fields = _tasks ? googleTaskChanges(todo, latest) : null;
      if (fields != null && fields.isEmpty) return;
      // The insert is complete. A failed follow-up must retry just the PATCH.
      final update = op.copyWith(
        kind: 'update',
        eventId: Value(eventId),
        payload: Value(
          jsonEncode({if (fields != null) 'taskFields': fields.toList()}),
        ),
      );
      await ops.enqueue(update);
      await gateway.updateEvent(
        calendarId,
        eventId,
        _buildEvent(latest, fields: fields),
      );
    }
  }

  // ── 캘린더 → 앱 ─────────────────────────────────────────────────────────

  /// 읽기 캘린더들의 변경분을 받아 앱에 반영한다.
  ///
  /// [categoryFor] 는 캘린더 id 로 유입 항목의 카테고리를 정한다 — 설정의 매핑과
  /// 활성 카테고리 목록을 아는 것은 호출자이므로 함수로 주입받는다.
  ///
  /// 새 토큰은 저장하지 않고 [PullResult] 로 돌려준다. 설정 저장은 호출자 몫이라
  /// 이 서비스는 설정 저장소를 몰라도 되고, 테스트도 가벼워진다.
  Future<PullResult> pull({
    required CalendarSettings settings,
    required Category Function(String calendarId) categoryFor,
    bool Function()? stillConnected,
  }) async {
    final view = settings.viewFor(provider);
    if (!_tasks && view.readCalendarIds.isEmpty) return const PullResult();

    // 링크 조회를 위해 한 번만 전체를 읽는다 — 이벤트마다 DB 를 뒤지지 않기 위함.
    final all = await repo.watchAll().first;
    // **이 서비스에 묶인 할 일만** 짝짓기 후보다. 두 서비스를 동시에 켜면 서로의
    // 이벤트 id 를 넘볼 수 있고, 그러면 한쪽 수신이 다른 쪽 링크를 덮어쓴다.
    (String?, String?) key(String? list, String? id) =>
        (_tasks ? list : null, id);
    final byEventId = <(String?, String?), Todo>{
      for (final t in all)
        if (t.calendarEventId != null &&
            CalendarProvider.fromWire(t.calendarProvider) == provider)
          key(t.calendarId, t.calendarEventId): t,
    };
    final knownTodoIds = all.map((t) => t.id).toSet();

    var imported = 0;
    var updated = 0;
    var deleted = 0;
    var unlinked = 0;
    var skipped = 0;
    final newTokens = <String, String>{};
    final expired = <String>{};
    final failed = <String>{};

    // Explicitly linked tasks continue to receive completion updates even when
    // a list is not selected for new imports. Keep the cursors independent.
    final lists = {
      ...view.readCalendarIds,
      if (_tasks)
        ...byEventId.values.map((t) => t.calendarId).whereType<String>(),
    };
    for (final calendarId in lists) {
      final importNew = view.readCalendarIds.contains(calendarId);
      final cursor = importNew ? calendarId : 'linked:$calendarId';
      EventPage page;
      try {
        page = await _fetchChanges(calendarId, view.syncTokens[cursor]);
      } on _SyncTokenExpired {
        expired.add(cursor);
        try {
          page = await _fetchChanges(calendarId, null);
        } on CalendarGatewayException catch (e) {
          if (e.kind == CalendarErrorKind.authRequired) {
            return PullResult(
              imported: imported,
              updated: updated,
              deleted: deleted,
              unlinked: unlinked,
              skipped: skipped,
              authRequired: true,
              newSyncTokens: newTokens,
              expiredCalendars: expired,
            );
          }
          failed.add(calendarId);
          continue; // 일시 오류 — 다음 회차에 다시.
        }
      } on CalendarGatewayException catch (e) {
        if (e.kind == CalendarErrorKind.authRequired) {
          return PullResult(
            imported: imported,
            updated: updated,
            deleted: deleted,
            unlinked: unlinked,
            skipped: skipped,
            authRequired: true,
            newSyncTokens: newTokens,
            expiredCalendars: expired,
          );
        }
        failed.add(calendarId);
        continue;
      }

      if (stillConnected?.call() == false) return const PullResult();
      // Never apply a stale server copy over a queued write, including a
      // backoff retry. Re-read this page after those writes have succeeded.
      final pending = await ops.pendingFor(provider);
      final blocked = {
        for (final op in pending)
          if (op.eventId != null) key(op.calendarId, op.eventId),
      };
      var deferred = false;
      for (final event in page.events) {
        if (stillConnected?.call() == false) return const PullResult();
        final verdict = judgeImport(
          event,
          importInvited: settings.importInvited,
          knownTodoIds: knownTodoIds,
        );
        final eventKey = key(calendarId, event.id);
        if (blocked.contains(eventKey)) {
          deferred = true;
          continue;
        }
        final snapshot = byEventId[eventKey];
        final linked = snapshot == null
            ? null
            : await repo.getById(snapshot.id);
        if (snapshot != null && (linked == null || linked != snapshot)) {
          deferred = true;
          continue;
        }
        if (linked == null && !importNew) continue;
        final queue = inbox;
        if (queue != null && event.id != null) {
          if (linked != null || !verdict.isAccepted) {
            await queue.remove(calendarId, event.id!, provider: provider);
          } else {
            await queue.stage(calendarId, event, provider: provider);
            continue;
          }
        }

        if (verdict == ImportVerdict.cancelled) {
          if (linked == null) continue;
          if (linked.isFromCalendar) {
            // 캘린더가 원본이었다 — 원본이 사라졌으니 할 일도 지운다.
            await repo.deleteById(linked.id);
            await _refreshInstances(all, linked, null);
            deleted++;
          } else {
            // 앱이 원본이다 — 할 일은 대표님 것이므로 남기고 연결만 끊는다.
            await repo.upsert(
              linked.copyWith(
                calendarEventId: null,
                calendarId: null,
                calendarProvider: null,
              ),
            );
            unlinked++;
          }
          byEventId.remove(eventKey);
          continue;
        }

        if (linked != null) {
          final merge = _tasks
              ? mergeGoogleTask(event: event, local: linked)
              : mergeEventIntoTodo(event: event, local: linked);
          if (merge.kind == MergeKind.updated) {
            await repo.upsert(merge.merged!);
            await _refreshInstances(all, linked, merge.merged);
            updated++;
          }
          continue;
        }

        if (_tasks || !verdict.isAccepted) {
          skipped++;
          continue;
        }

        final created = await _importEvent(event, calendarId, categoryFor);
        if (created == null) {
          skipped++;
        } else {
          imported++;
          byEventId[eventKey] = created;
          knownTodoIds.add(created.id);
        }
      }

      final token = page.nextSyncToken;
      if (!deferred && token != null) newTokens[cursor] = token;
    }

    return PullResult(
      imported: imported,
      updated: updated,
      deleted: deleted,
      unlinked: unlinked,
      skipped: skipped,
      newSyncTokens: newTokens,
      expiredCalendars: expired,
      failedCalendars: failed,
    );
  }

  // Only touch unedited, generated occurrences. Preserve completed history,
  // individual overrides and parents with subtasks when Google changes a rule.
  Future<void> _refreshInstances(
    List<Todo> snapshot,
    Todo before,
    Todo? after,
  ) async {
    if (provider != CalendarProvider.google || !before.isRecurringMaster) {
      return;
    }
    final parents = snapshot.map((t) => t.parentId).whereType<String>().toSet();
    for (final item in snapshot) {
      final day = item.dueAt;
      if (day == null ||
          item.isSeriesMaster ||
          item.seriesId != before.seriesId ||
          item.isDone ||
          item.startedAt != null ||
          parents.contains(item.id)) {
        continue;
      }
      final original = RecurrenceMaterializer.materializeOne(
        before,
        day,
        item.createdAt,
      );
      if (original != item) continue;
      final replacement = after == null
          ? null
          : RecurrenceMaterializer.materializeOne(after, day, item.createdAt);
      if (replacement == item || await repo.getById(item.id) != item) continue;
      if (replacement == null) {
        await repo.deleteById(item.id);
      } else {
        await repo.upsert(replacement);
      }
    }
  }

  /// 만료 토큰을 [_SyncTokenExpired] 로 바꿔 호출부의 폴백 분기를 단순하게 만든다.
  Future<EventPage> _fetchChanges(String calendarId, String? token) async {
    try {
      return await gateway.listChanges(
        calendarId,
        syncToken: token,
        timeMin: !_tasks && token == null ? _fullSyncFloor() : null,
      );
    } on CalendarGatewayException catch (e) {
      if (e.kind == CalendarErrorKind.syncTokenExpired) {
        throw const _SyncTokenExpired();
      }
      rethrow;
    }
  }

  /// 전체 수집의 과거 방향 하한. 지난 일정까지 통째로 가져오면 첫 동기화가 무거워진다.
  DateTime _fullSyncFloor() =>
      _now().toUtc().subtract(const Duration(days: 30));

  final _approvals = <(String, String?), Future<void>>{};

  Future<void> acceptGoogleEvent(InboxItem item, Category category) {
    final key = (item.calendarId, item.event.id);
    return _approvals.putIfAbsent(
      key,
      () => _accept(item, category).whenComplete(() {
        _approvals.remove(key);
      }),
    );
  }

  Future<void> _accept(InboxItem item, Category category) async {
    if (item.provider != provider) throw StateError('다른 서비스의 항목이에요.');
    final queue = inbox!;
    final current = await queue.find(
      item.calendarId,
      item.event.id!,
      provider: provider,
    );
    if (current == null) return;
    final linked = await queue.alreadyLinked(
      current.event.id!,
      provider: provider,
      calendarId: current.calendarId,
    );
    if (!linked) {
      final saved = await _importEvent(
        current.event,
        current.calendarId,
        (_) => category,
      );
      if (saved == null) throw StateError('일정 날짜가 없어요.');
    }
    await queue.remove(
      current.calendarId,
      current.event.id!,
      provider: provider,
    );
  }

  Future<Todo?> _importEvent(
    CalEvent event,
    String calendarId,
    Category Function(String) categoryFor,
  ) async {
    final day = event.start?.date;
    final patch = _tasks
        ? EventDatePatch(
            title: googleTaskTitle(event),
            dueAt: day,
            endAt: null,
            isAllDay: day != null,
            timeAnchor: 'start',
            dateMode: day == null ? TodoDateMode.none : TodoDateMode.allDay,
          )
        : eventToTodoPatch(event);
    if (patch == null || (!_tasks && patch.dueAt == null)) return null;

    final category = categoryFor(calendarId);
    final minSibling = await repo.minSiblingSortOrder(
      categoryId: category.id,
      parentId: null,
    );
    final todo =
        Todo.create(
          title: patch.title,
          description: _tasks ? event.description : null,
          category: category,
          dueAt: patch.dueAt,
          now: _now,
          // 방금 들어온 것을 바로 볼 수 있게 맨 위로.
          sortOrder: (minSibling ?? 0) - 1,
          endAt: patch.endAt,
          isAllDay: patch.isAllDay,
          timeAnchor: patch.timeAnchor,
          recurrenceRule: patch.recurrence?.encode(),
          recurrenceEndAt: patch.recurrenceEndAt,
        ).copyWith(
          calendarEventId: event.id,
          calendarId: calendarId,
          // 출처를 기록해야 삭제 규칙이 성립한다 — 캘린더에서 지워졌을 때
          // 할 일을 함께 지울지, 연결만 끊을지가 이 값으로 갈린다.
          calendarOrigin: provider.originTag,
          calendarProvider: provider.wire,
        );
    final saved = patch.recurrence == null
        ? todo
        : todo.copyWith(seriesId: todo.id, isSeriesMaster: true);
    await repo.upsert(saved);
    return saved;
  }
}

/// 만료 토큰 폴백용 내부 신호.
class _SyncTokenExpired implements Exception {
  const _SyncTokenExpired();
}
