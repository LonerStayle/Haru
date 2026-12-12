import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:solo_todo/src/data/calendar_aware_todo_repository.dart';
import 'package:solo_todo/src/data/local/app_database.dart';
import 'package:solo_todo/src/data/local/local_todo_repository.dart';
import 'package:solo_todo/src/domain/category.dart';
import 'package:solo_todo/src/domain/recurrence.dart';
import 'package:solo_todo/src/domain/todo.dart';
import 'package:solo_todo/src/features/add_todo/add_todo_controller.dart';
import 'package:solo_todo/src/features/add_todo/add_todo_sheet.dart';
import 'package:solo_todo/src/features/calendar/calendar_auth.dart';
import 'package:solo_todo/src/features/calendar/calendar_event.dart';
import 'package:solo_todo/src/features/calendar/calendar_gateway.dart';
import 'package:solo_todo/src/features/calendar/calendar_settings.dart';
import 'package:solo_todo/src/features/calendar/calendar_sync_service.dart';
import 'package:solo_todo/src/features/calendar/google_auth_service.dart';
import 'package:solo_todo/src/features/calendar/google_inbox.dart';
import 'package:solo_todo/src/features/calendar/google_tasks_gateway.dart';
import 'package:solo_todo/src/features/todo_actions/todo_actions_controller.dart';

import 'fake_calendar_gateway.dart';

class _Auth implements CalendarAuth, SilentCalendarAuth {
  _Auth(this.send);
  final Future<http.Response> Function(http.Request) send;
  @override
  Future<http.Client?> silentClient() async => MockClient(send);
  @override
  Future<http.Client?> authedClient() =>
      throw StateError('background prompted');
  @override
  Future<void> signOut() async {}
}

http.Response _json(Map<String, dynamic> body) => http.Response(
  jsonEncode(body),
  200,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

const tasks = CalendarProvider.googleTasks;
const config = CalendarSettings(
  connected: true,
  readCalendarIds: ['primary'],
  defaultAddToCalendar: true,
  googleTasks: CalendarConnection(
    connected: true,
    writeCalendarId: 'shopping',
    readCalendarIds: ['shopping'],
  ),
);

void main() {
  test('Calendar 권한·목록·토큰과 Tasks를 분리하고 명시적 선택은 대체하지 않는다', () async {
    SharedPreferences.setMockInitialValues({});
    expect(calendarScopes, isNot(contains(googleTasksScopes.single)));
    const prefs = SharedPrefsCalendarSettingsPreference();
    await prefs.save(config.copyWith(defaultProvider: tasks));
    await prefs.setSyncToken(tasks, 'shopping', 'task-cursor');
    await prefs.setSyncToken(
      CalendarProvider.google,
      'shopping',
      'calendar-cursor',
    );
    final loaded = await prefs.load();
    expect(loaded.creationTarget(), (provider: tasks, calendarId: 'shopping'));
    expect(loaded.googleTasks.readCalendarIds, ['shopping']);
    expect(loaded.googleTasks.syncTokens, {'shopping': 'task-cursor'});
    expect(loaded.syncTokens, {'shopping': 'calendar-cursor'});
    expect(loaded.readCalendarIds, ['primary']);
    expect(
      loaded.creationTarget(preferred: CalendarProvider.microsoft),
      isNull,
    );
    await prefs.clearSyncToken(tasks, 'shopping');
    expect((await prefs.load()).syncTokens, loaded.syncTokens);
    expect((await prefs.load()).googleTasks.syncTokens, isEmpty);
  });

  test('실제 Tasks 클라이언트가 목록과 할 일을 끝 페이지까지 조회하고 완료·삭제도 읽는다', () async {
    final requests = <http.Request>[];
    final gateway = GoogleTasksGateway(
      _Auth((req) async {
        requests.add(req);
        final next = req.url.queryParameters['pageToken'] != null;
        if (req.url.path.endsWith('/users/@me/lists')) {
          return _json({
            if (!next) 'nextPageToken': 'p2',
            'items': [
              {'id': next ? 'b' : 'a', 'title': next ? '두번째' : '첫번째'},
            ],
          });
        }
        return _json({
          if (!next) 'nextPageToken': 'more',
          'items': next
              ? [
                  {
                    'id': 'd',
                    'deleted': true,
                    'updated': '2026-12-03T01:20:00Z',
                  },
                ]
              : [
                  {
                    'id': 'a',
                    'title': '장보기',
                    'notes': '메모',
                    'due': '2026-12-01T00:00:00Z',
                    'updated': '2026-12-01T12:30:00Z',
                  },
                  {
                    'id': 'b',
                    'status': 'completed',
                    'hidden': true,
                    'completed': '2026-12-02T11:00:00Z',
                  },
                  {'id': 'c', 'assignmentInfo': {}},
                ],
        });
      }),
    );
    final lists = await gateway.listCalendars();
    expect(lists.map((l) => l.summary), ['첫번째', '두번째']);
    expect(lists.every((l) => l.canWrite), isTrue);
    const since = '2026-10-01T00:00:00Z';
    final page = await gateway.listChanges('a', syncToken: since);
    expect(page.events.map((e) => e.id), ['a', 'b', 'd']);
    expect(page.events.first.start!.date, DateTime(2026, 12, 1));
    expect(page.events[1].markDone, isTrue);
    expect(page.events[1].completedAt, DateTime.utc(2026, 12, 2, 11));
    expect(page.events.last.cancelled, isTrue);
    expect(page.nextSyncToken, '2026-12-03T01:19:59.000Z');
    expect(requests, hasLength(4));
    for (final r in requests.skip(2)) {
      expect(r.url.host, 'tasks.googleapis.com');
      expect(r.url.path, '/tasks/v1/lists/a/tasks');
      expect(r.url.queryParameters, containsPair('updatedMin', since));
      for (final flag in ['showHidden', 'showCompleted', 'showDeleted']) {
        expect(r.url.queryParameters[flag], 'true');
      }
      expect(r.url.queryParameters['showAssigned'], 'false');
    }
  });

  test('목록 접근 거부는 연결 성공으로 처리하지 않는다', () async {
    final gateway = GoogleTasksGateway(
      _Auth(
        (req) async => http.Response(
          '{"error":{"code":403,"message":"API disabled"}}',
          403,
          headers: {'content-type': 'application/json'},
        ),
      ),
    );
    await expectLater(
      gateway.listCalendars(),
      throwsA(
        isA<CalendarGatewayException>().having((e) => e.status, 'status', 403),
      ),
    );
  });

  group('Google 할 일 왕복', () {
    late AppDatabase db;
    late GoogleInbox inbox;
    late CalendarAwareTodoRepository ui;
    late LocalTodoRepository raw;
    late DateTime now;
    late FakeCalendarGateway gateway;
    late CalendarSyncService sync;
    late TodoActionsController actions;
    late AddTodoController add;

    CalendarSyncService service(CalendarGateway gateway) => CalendarSyncService(
      gateway: gateway,
      ops: db.calendarOpsDao,
      repo: raw,
      inbox: inbox,
      now: () => now,
    );
    setUp(() {
      db = AppDatabase.memory();
      now = DateTime(2026, 12, 1, 9);
      inbox = GoogleInbox(db);
      raw = LocalTodoRepository(db.todosDao);
      ui = CalendarAwareTodoRepository(
        inner: raw,
        ops: db.calendarOpsDao,
        settings: () => config,
        now: () => now,
      );
      gateway = FakeCalendarGateway(provider: tasks, now: () => now);
      sync = service(gateway);
      actions = TodoActionsController(ui, () => now);
      add = AddTodoController(repo: ui, now: () => now, calendar: null);
    });
    tearDown(() => db.close());

    Future<PullResult> pull([CalendarSettings settings = config]) => sync.pull(
      settings: settings,
      categoryFor: (_) => throw StateError('자동 분류 금지'),
    );
    Future<Todo> saved() async => (await raw.watchAll().first).single;

    test('날짜 없는 할 일은 사용자가 분류할 때만 한 번 저장하고 완료·재개를 받는다', () async {
      const item = CalEvent(id: 'a', title: '할 일', description: '내용');
      gateway.seedEvent('shopping', item);
      gateway.seedEvent(
        'shopping',
        const CalEvent(id: 'already-done', markDone: true),
      );
      await pull();
      await pull();
      expect(await raw.watchAll().first, isEmpty);
      final row = (await inbox.list()).single;
      expect(row.event.start, isNull);
      expect(row.provider, tasks);
      await sync.acceptGoogleEvent(row, Category.work);
      await sync.acceptGoogleEvent(row, Category.daily);
      final todo = await saved();
      expect(todo.description, '내용');
      expect(todo.calendarOrigin, 'gtasks');
      expect(todo.calendarId, 'shopping');
      expect(todo.category.id, Category.work.id);
      expect(await inbox.list(), isEmpty);
      now = now.add(const Duration(hours: 1));
      gateway.seedEvent(
        'shopping',
        item.copyWith(
          markDone: true,
          start: CalEventTime.allDay(DateTime(2026, 12, 10)),
        ),
      );
      expect((await pull()).updated, 1);
      expect((await saved()).isDone, isTrue);
      expect((await saved()).dueAt, DateTime(2026, 12, 10));
      now = now.add(const Duration(hours: 1));
      gateway.seedEvent('shopping', item.copyWith(title: '재개'));
      await pull();
      expect((await saved()).isDone, isFalse);
      expect((await saved()).dueAt, isNull);
      expect((await saved()).title, '재개');
      expect(await db.calendarOpsDao.dueOps(now), isEmpty);
      gateway.cancelRemotely('shopping', 'a');
      await pull();
      expect(await raw.watchAll().first, isEmpty);
    });

    test('전송 전 등록 위치를 바꾸면 마지막으로 선택한 서비스 한 곳에만 보낸다', () async {
      final local = Todo.create(
        title: '변경',
        category: Category.daily,
        now: () => now,
        dueAt: now,
      );
      await ui.upsert(
        local,
        addToCalendar: true,
        destination: CalendarProvider.google,
      );
      await actions.update(
        await saved(),
        addToCalendar: true,
        destination: tasks,
      );
      expect((await db.calendarOpsDao.dueOps(now)).single.provider, tasks.wire);
      expect((await sync.flushPending()).succeeded, 1);
      expect(await db.calendarOpsDao.dueOps(now), isEmpty);
      expect((await saved()).calendarProvider, tasks.wire);
    });

    test('캘린더와 목록별로 ID가 같아도 건너뛰기와 연결 해제가 섞이지 않는다', () async {
      final item = CalEvent(
        id: 'id',
        title: '동일 ID',
        start: CalEventTime.allDay(DateTime(2026, 12, 20)),
      );
      await inbox.stage('shopping', item);
      await inbox.stage('another', item, provider: tasks);
      gateway.seedEvent('shopping', item);
      await pull();
      expect(await inbox.list(), hasLength(3));
      await inbox.remove('shopping', 'id', skip: true, provider: tasks);
      await pull();
      expect(await inbox.list(), hasLength(2));
      await inbox.clear(provider: CalendarProvider.google);
      expect((await inbox.list()).single.calendarId, 'another');
      await inbox.clear(provider: tasks);
      expect(await inbox.list(), isEmpty);
    });

    test('새 할 일은 실제 Tasks로 전송하고 체크·체크 해제·날짜 삭제는 해당 필드만 PATCH한다', () async {
      final requests = <http.Request>[];
      sync = service(
        GoogleTasksGateway(
          _Auth((req) async {
            requests.add(req);
            if (req.method == 'DELETE') return http.Response('', 204);
            return _json({'id': 'task1'});
          }),
        ),
      );
      await add.add(
        AddTodoSubmission(
          title: '장보기',
          category: Category.daily,
          dueAt: DateTime(2026, 12, 5, 19, 30),
          description: '우유',
          addToCalendar: true,
          destination: tasks,
        ),
      );
      expect((await sync.flushPending()).succeeded, 1);
      expect((await saved()).calendarProvider, tasks.wire);
      expect((await saved()).dueAt, DateTime(2026, 12, 5, 19, 30));
      expect(requests.single.url.path, '/tasks/v1/lists/shopping/tasks');
      expect(requests.single.method, 'POST');
      expect(jsonDecode(requests.single.body), {
        'title': '장보기',
        'notes': '우유',
        'due': '2026-12-05T00:00:00.000Z',
        'status': 'needsAction',
      });
      for (final status in ['completed', 'needsAction']) {
        await actions.toggle(await saved());
        await sync.flushPending();
        expect(requests.last.method, 'PATCH');
        expect(jsonDecode(requests.last.body), {'status': status});
      }
      await actions.update((await saved()).copyWith(dueAt: null));
      await sync.flushPending();
      expect(jsonDecode(requests.last.body), {'due': null});
      expect((await saved()).calendarEventId, 'task1');
      await actions.update(
        (await saved()).copyWith(description: null, title: '새 이름'),
      );
      await sync.flushPending();
      expect(jsonDecode(requests.last.body), {'notes': '', 'title': '새 이름'});
      await ui.deleteById((await saved()).id);
      await sync.flushPending();
      expect(requests.last.method, 'DELETE');
      expect(requests.last.url.path, '/tasks/v1/lists/shopping/tasks/task1');
    });

    test('날짜 없는 기존 할 일 편집 등록, 연결된 항목만 수신, 변경된 날짜에 시각 유지', () async {
      final local = Todo.create(
        title: '기존',
        category: Category.daily,
        now: () => now,
      );
      await ui.upsert(local);
      expect(await db.calendarOpsDao.dueOps(now), isEmpty);
      await actions.update(
        await saved(),
        addToCalendar: true,
        destination: tasks,
      );
      await sync.flushPending();
      final created = gateway.liveEvents('shopping').single;
      expect(created.start, isNull);
      await actions.update(
        (await saved()).copyWith(
          dueAt: DateTime(2026, 12, 26, 15),
          endAt: DateTime(2026, 12, 26, 16),
        ),
      );
      await sync.flushPending();
      now = now.add(const Duration(days: 1));
      gateway.seedEvent(
        'shopping',
        CalEvent(
          id: created.id,
          title: '수정',
          start: CalEventTime.allDay(DateTime(2026, 12, 29)),
          markDone: true,
        ),
      );
      gateway.seedEvent(
        'shopping',
        const CalEvent(id: 'other', title: '다른 할 일'),
      );
      await pull(
        config.copyWith(
          googleTasks: config.googleTasks.copyWith(readCalendarIds: []),
        ),
      );
      expect(await inbox.list(), isEmpty);
      expect((await saved()).dueAt, DateTime(2026, 12, 29, 15));
      expect((await saved()).endAt, DateTime(2026, 12, 29, 16));
      expect((await saved()).isDone, isTrue);
      gateway.cancelRemotely('shopping', created.id!);
      await pull();
      expect((await saved()).calendarEventId, isNull);
    });

    test('반복·메모는 Tasks로 보내지 않고 일괄 추가는 선택한 서비스만 사용한다', () async {
      await add.addAll([
        for (final name in ['가', '나'])
          AddTodoSubmission(
            title: name,
            category: Category.daily,
            dueAt: null,
            addToCalendar: true,
            destination: tasks,
          ),
        AddTodoSubmission(
          title: '반복',
          category: Category.daily,
          dueAt: now,
          addToCalendar: true,
          destination: tasks,
          recurrence: const RecurrenceRule(freq: RecurrenceFreq.monthly),
        ),
        const AddTodoSubmission(
          title: '메모',
          category: Category.daily,
          dueAt: null,
          type: TodoType.note,
          addToCalendar: true,
          destination: tasks,
        ),
        AddTodoSubmission(
          title: '일정',
          category: Category.daily,
          dueAt: now,
          addToCalendar: true,
          destination: CalendarProvider.google,
        ),
        AddTodoSubmission(
          title: '미연결',
          category: Category.daily,
          dueAt: now,
          addToCalendar: true,
          destination: CalendarProvider.microsoft,
        ),
      ]);
      expect((await sync.flushPending()).succeeded, 2);
      expect(
        gateway.liveEvents('shopping').map((e) => e.title),
        unorderedEquals(['가', '나']),
      );
      expect((await db.calendarOpsDao.dueOps(now)).single.provider, 'google');
    });
  });
}
