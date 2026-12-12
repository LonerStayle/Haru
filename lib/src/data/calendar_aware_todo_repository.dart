import 'dart:convert';

import 'package:uuid/uuid.dart';

import '../domain/category.dart';
import '../domain/todo.dart';
import '../features/calendar/calendar_event.dart';
import '../features/calendar/calendar_op_decider.dart';
import '../features/calendar/calendar_settings.dart';
import '../features/calendar/google_inbox.dart';
import 'local/app_database.dart';
import 'local/calendar_ops_dao.dart';
import 'todo_repository.dart';

const _uuid = Uuid();

/// 모든 할 일 저장을 지나가며 **캘린더에 영향이 있는 것만** 큐에 적재하는 데코레이터.
///
/// **왜 데코레이터인가** — 편집 시트 진입점만 7곳이고 이동·정렬·완료·일괄 붙여넣기까지
/// 세면 더 많다. 각 호출부에 캘린더 호출을 흩뿌리면 반드시 누락이 생긴다 (실제로 이
/// 앱의 기존 결함이 그것이었다 — 수정·삭제가 캘린더에 반영되지 않았다). 반면
/// `SyncingTodoRepository` 안에 넣으면 Supabase 미인증 시 `LocalTodoRepository` 로
/// 빠져 캘린더 동기화가 통째로 사라진다. 캘린더 연동은 Supabase 로그인과 독립이어야 한다.
///
/// 그래서 **바깥에 한 겹 씌운다.** 연동이 꺼져 있으면 조립 단계에서 아예 끼우지 않으므로
/// 앱은 이전과 완전히 동일하게 동작한다.
class CalendarAwareTodoRepository implements TodoRepository {
  CalendarAwareTodoRepository({
    required this.inner,
    required this.ops,
    required this.settings,
    DateTime Function()? now,
    String Function()? idGen,
  }) : _now = now ?? DateTime.now,
       _idGen = idGen ?? _uuid.v4;

  final TodoRepository inner;
  final CalendarOpsDao ops;

  /// 호출 시점의 설정을 읽는다 — 사용자가 설정을 바꿔도 다음 저장부터 곧바로 반영된다.
  final CalendarSettings Function() settings;

  final DateTime Function() _now;
  final String Function() _idGen;

  /// **다음 upsert 1회에만** 적용되는 명시적 등록 의사.
  ///
  /// 일괄 정리 등 기존 호출자용이다. 추가·편집 시트는 항목별 인자를 직접 전달한다.
  bool? _pendingIntent;

  void intendCalendar(bool addToCalendar) => _pendingIntent = addToCalendar;

  bool? _consumeIntent() {
    final v = _pendingIntent;
    _pendingIntent = null;
    return v;
  }

  // --- 읽기 — 전부 위임 ------------------------------------------------

  @override
  Future<Todo?> getById(String id) => inner.getById(id);

  @override
  Stream<List<Todo>> watchAll() => inner.watchAll();

  @override
  Stream<List<Todo>> watchByCategory(Category category) =>
      inner.watchByCategory(category);

  @override
  Stream<List<Todo>> watchToday(DateTime Function() now) =>
      inner.watchToday(now);

  @override
  Future<int?> minSiblingSortOrder({
    required String categoryId,
    String? parentId,
  }) => inner.minSiblingSortOrder(categoryId: categoryId, parentId: parentId);

  // --- 쓰기 — 위임 후 판정 ---------------------------------------------

  @override
  Future<void> upsert(
    Todo todo, {
    bool? addToCalendar,
    CalendarProvider? destination,
  }) async {
    final intent = _consumeIntent();
    final current = settings();
    // 변경 전 상태를 먼저 확보한다 — 무엇이 바뀌었는지 알아야 판정할 수 있다.
    final prev = await inner.getById(todo.id);

    // **저장이 먼저다.** 캘린더 쪽에서 무슨 일이 나든 로컬 저장을 막아선 안 된다.
    // 편집 시트가 열린 사이 전송이 끝났다면 새 링크를 지우지 않는다.
    if (prev != null &&
        prev.calendarEventId != null &&
        todo.calendarEventId == null) {
      todo = todo.copyWith(
        calendarEventId: prev.calendarEventId,
        calendarId: prev.calendarId,
        calendarProvider: prev.calendarProvider,
        calendarOrigin: prev.calendarOrigin,
      );
    }
    if (prev != null &&
        todo.calendarEventId == null &&
        addToCalendar == false) {
      await ops.cancelCreate(todo.id);
    }
    await inner.upsert(todo);

    // 마지막 토글 선택은 신규·날짜 지정 시에만 적용한다. 정렬·완료는 등록 의사가 아니다.
    final register =
        addToCalendar ??
        intent ??
        (prev?.dueAt == null &&
            todo.dueAt != null &&
            current.defaultAddToCalendar &&
            current.creationTarget()?.provider != CalendarProvider.googleTasks);
    await _queueChange(prev, todo, register, current, destination);
  }

  Future<CalendarProvider?> pendingDestination(String id) async {
    final pending = await ops.pendingCreate(id);
    return pending == null ? null : CalendarProvider.fromWire(pending.provider);
  }

  Future<void> restoreDeleted(Todo todo) async {
    final event = todo.calendarEventId;
    if (event == null || await ops.cancelDelete(todo.id, event) > 0) {
      await inner.upsert(todo);
      return;
    }
    // An already completed remote deletion cannot be undone by reusing its ID.
    // Keep the recovered item local until the user chooses to register again.
    await inner.upsert(
      todo.copyWith(
        calendarEventId: null,
        calendarId: null,
        calendarOrigin: 'app',
        calendarProvider: null,
      ),
    );
  }

  Future<void> registerExisting(Todo todo, {CalendarProvider? destination}) =>
      _queueChange(todo, todo, true, settings(), destination);

  /// 하루에서 반복을 멈춰도 Google의 시리즈 전체를 지우지 않는다.
  Future<void> stopRecurrence(Todo master) async {
    final current = await inner.getById(master.id);
    if (current == null || !current.isRecurringMaster) return;
    final event = current.calendarEventId;
    if (CalendarProvider.fromWire(current.calendarProvider) !=
        CalendarProvider.google) {
      return deleteById(master.id);
    }
    await ops.cancelForTodo(master.id);
    if (event != null) {
      await GoogleInbox(
        ops.attachedDatabase,
      ).remove(current.calendarId ?? 'primary', event, skip: true);
    }
    await inner.deleteById(master.id);
  }

  Future<void> _queueChange(
    Todo? prev,
    Todo todo,
    bool addToCalendar,
    CalendarSettings current,
    CalendarProvider? destination,
  ) async {
    if (!current.anyConnected) return;
    // 새로 만들 대상은 "기본 서비스, 없으면 연결된 다른 쪽" — 그 판단은 설정이 한다.
    final target = current.creationTarget(preferred: destination);
    if (todo.calendarEventId == null && target == null) return;
    final decision = decideCalendarOp(
      prev: prev,
      next: todo,
      addToCalendar: addToCalendar,
      writeCalendarId: target?.calendarId ?? current.writeCalendarId,
      createProvider: target?.provider ?? current.defaultProvider,
    );
    if (decision.kind == CalendarOpKind.none) return;
    // 연결이 끊긴 서비스로 보낼 작업은 쌓아봐야 실패만 반복한다.
    if (!current.viewFor(decision.provider).connected) return;
    await _enqueue(decision, todo: todo, previous: prev);
  }

  @override
  Future<void> deleteById(String id) async {
    final prev = await inner.getById(id);
    await inner.deleteById(id);

    final current = settings();
    if (!current.anyConnected) return;
    final eventId = prev?.calendarEventId;
    if (eventId == null) return;
    final provider = CalendarProvider.fromWire(prev!.calendarProvider);
    if (!current.viewFor(provider).connected) return;
    await _enqueue(
      CalendarOpDecision(
        CalendarOpKind.delete,
        eventId: eventId,
        calendarId:
            prev.calendarId ?? current.viewFor(provider).writeCalendarId,
        provider: provider,
      ),
      todo: prev,
    );
  }

  Future<void> _enqueue(
    CalendarOpDecision decision, {
    required Todo todo,
    Todo? previous,
  }) {
    final isDelete = decision.kind == CalendarOpKind.delete;
    final enqueue = decision.kind == CalendarOpKind.create
        ? ops.replacePendingCreate
        : ops.enqueue;
    return enqueue(
      CalendarOpRow(
        id: _idGen(),
        kind: decision.kind.name,
        todoId: todo.id,
        eventId: decision.eventId,
        calendarId: decision.calendarId ?? settings().writeCalendarId,
        provider: decision.provider.wire,
        // 값은 전송할 때 다시 읽되, Google 원본에서 수정할 필드는 저장 시점에 고정한다.
        payload: isDelete
            ? null
            : jsonEncode({
                ...todo.toJson(),
                if (decision.kind == CalendarOpKind.update &&
                    decision.provider == CalendarProvider.googleTasks &&
                    previous != null)
                  'taskFields': googleTaskChanges(previous, todo).toList(),
                if (decision.kind == CalendarOpKind.update &&
                    decision.provider == CalendarProvider.google &&
                    todo.isFromCalendar &&
                    previous != null)
                  'googlePatch': {
                    'title': previous.title != todo.title,
                    'time': calendarTimeChanged(previous, todo),
                  },
              }),
        attempts: 0,
        lastError: null,
        nextAttemptAt: null,
        createdAt: _now().toUtc(),
      ),
    );
  }
}
