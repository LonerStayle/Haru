import 'dart:ui' show AppLifecycleState, Color;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:solo_todo/src/data/calendar_aware_todo_repository.dart';
import 'package:solo_todo/src/data/local/app_database.dart';
import 'package:solo_todo/src/data/local/local_todo_repository.dart';
import 'package:solo_todo/src/data/providers.dart';
import 'package:solo_todo/src/domain/category.dart';
import 'package:solo_todo/src/domain/recurrence.dart';
import 'package:solo_todo/src/domain/recurrence_materializer.dart';
import 'package:solo_todo/src/domain/todo.dart';
import 'package:solo_todo/src/features/calendar/calendar_event.dart';
import 'package:solo_todo/src/features/calendar/calendar_gateway.dart';
import 'package:solo_todo/src/features/calendar/calendar_providers.dart';
import 'package:solo_todo/src/features/calendar/calendar_settings.dart';
import 'package:solo_todo/src/features/calendar/calendar_settings_screen.dart';
import 'package:solo_todo/src/features/calendar/calendar_sync_coordinator.dart';
import 'package:solo_todo/src/features/calendar/calendar_sync_scheduler.dart';
import 'package:solo_todo/src/features/calendar/calendar_sync_service.dart';
import 'package:solo_todo/src/features/calendar/google_inbox.dart';
import 'package:solo_todo/src/features/calendar_view/calendar_entry.dart';
import 'package:solo_todo/src/features/calendar_view/calendar_providers.dart';
import 'package:solo_todo/src/features/todo_actions/todo_actions_controller.dart';

import 'fake_calendar_gateway.dart';

/// 실제 시간 지연에 의존하지 않고 서버에서 응답을 만드는 순간과
/// 클라이언트가 응답을 받는 순간 사이에 편집·삭제·연결 해제를 끼워 넣는다.
class _InterleavedGateway extends FakeCalendarGateway {
  _InterleavedGateway({required super.provider, required super.now});

  Future<void> Function()? beforePullReturns;
  Future<void> Function()? beforeInsertReturns;
  Future<void> Function()? beforeDeleteReturns;

  @override
  Future<EventPage> listChanges(
    String calendarId, {
    String? syncToken,
    DateTime? timeMin,
  }) async {
    final page = await super.listChanges(
      calendarId,
      syncToken: syncToken,
      timeMin: timeMin,
    );
    await beforePullReturns?.call();
    return page;
  }

  @override
  Future<String?> insertEvent(String calendarId, CalEvent event) async {
    final id = await super.insertEvent(calendarId, event);
    await beforeInsertReturns?.call();
    return id;
  }

  @override
  Future<void> deleteEvent(String calendarId, String eventId) async {
    await super.deleteEvent(calendarId, eventId);
    await beforeDeleteReturns?.call();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const google = CalendarProvider.google;
  const tasks = CalendarProvider.googleTasks;
  const list = 'primary';
  const everyMonth = CalRecurrence(
    rule: RecurrenceRule(freq: RecurrenceFreq.monthly),
  );
  final jan = DateTime(2028, 1, 31);
  final feb = DateTime(2028, 2, 29);
  final mar = DateTime(2028, 3, 31);

  late DateTime now;
  late AppDatabase db;
  late GoogleInbox inbox;
  late LocalTodoRepository raw;
  late CalendarAwareTodoRepository ui;
  late TodoActionsController actions;
  late CalendarSettings settings;
  late _InterleavedGateway gateway;
  late CalendarSyncService sync;
  late CalendarSyncCoordinator coordinator;

  void use(CalendarProvider provider) {
    gateway = _InterleavedGateway(provider: provider, now: () => now);
    sync = CalendarSyncService(
      gateway: gateway,
      ops: db.calendarOpsDao,
      repo: raw,
      inbox: inbox,
      now: () => now,
    );
    coordinator = CalendarSyncCoordinator(
      service: sync,
      preference: const SharedPrefsCalendarSettingsPreference(),
      readSettings: () => settings,
      writeSettings: (s) => settings = s,
      activeCategories: () => [Category.daily],
    );
  }

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    now = jan.add(const Duration(hours: 9));
    settings = const CalendarSettings(
      connected: true,
      readCalendarIds: [list],
      defaultAddToCalendar: true,
      googleTasks: CalendarConnection(
        connected: true,
        writeCalendarId: list,
        readCalendarIds: [list],
      ),
    );
    db = AppDatabase.memory();
    inbox = GoogleInbox(db);
    raw = LocalTodoRepository(db.todosDao);
    ui = CalendarAwareTodoRepository(
      inner: raw,
      ops: db.calendarOpsDao,
      settings: () => settings,
      now: () => now,
    );
    actions = TodoActionsController(ui, () => now);
    use(google);
  });

  tearDown(() => db.close());

  CalEvent remote({
    DateTime? date,
    CalRecurrence? recurrence,
    String title = '수금',
  }) => CalEvent(
    id: 'event',
    title: title,
    start: CalEventTime.allDay(date ?? jan),
    recurrence: recurrence,
  );

  Todo make() => Todo.create(
    title: '수금',
    category: Category.daily,
    now: () => now,
    dueAt: jan,
    isAllDay: true,
  );
  Future<Todo> linked() async {
    final row = make().copyWith(
      calendarEventId: 'event',
      calendarId: list,
      calendarProvider: gateway.provider.wire,
    );
    await raw.upsert(row);
    gateway.seedEvent(list, remote());
    return (await raw.getById(row.id))!;
  }

  Future<PullResult> pull() => sync.pull(
    settings: settings,
    categoryFor: (_) => throw StateError('분류는 대기함에서'),
  );
  Future<Todo> accept(CalEvent e) async {
    gateway.seedEvent(list, e);
    await pull();
    final item = (await inbox.list()).single;
    await sync.acceptGoogleEvent(item, Category.work);
    return (await raw.watchAll().first).single;
  }

  test('오래된 월말 반복 → 승인 → 오늘 한 건 → 완료 → 윤년 2월 한 건', () async {
    final master = await accept(
      remote(date: DateTime(2021, 1, 31), recurrence: everyMonth),
    );
    expect(master.isRecurringMaster, isTrue);
    expect(master.seriesId, master.id);
    final current = RecurrenceMaterializer.materializeDue([master], {}, now);
    expect(current.single.dueAt, jan);
    expect(current.single.category.id, Category.work.id);
    await ui.upsert(current.single);
    await actions.toggle(current.single);
    final next = RecurrenceMaterializer.nextPending(
      await raw.watchAll().first,
      now,
    );
    expect(next.single.dueAt, feb);
    expect(await db.calendarOpsDao.dueOps(now), isEmpty);
  });

  test('나중 회차를 미리 편집해도 바로 다음 회차가 생긴다', () {
    final master = make().copyWith(
      seriesId: 'series',
      isSeriesMaster: true,
      recurrenceRule: everyMonth.rule!.encode(),
    );
    final current = RecurrenceMaterializer.materializeOne(master, jan, now)!;
    final third = RecurrenceMaterializer.materializeOne(master, mar, now)!;
    final next = RecurrenceMaterializer.nextPending([
      master,
      current.copyWith(doneAt: now),
      third,
    ], now);
    expect(next.single.dueAt, feb);
    expect(
      RecurrenceMaterializer.nextPending([master, current, third], now),
      isEmpty,
    );
  });

  test('원본 제목과 날짜가 그대로여도 반복 켜기·간격 수정·해제를 수신한다', () async {
    final local = await accept(remote());
    for (final rule in [
      everyMonth,
      const CalRecurrence(rule: RecurrenceRule(freq: RecurrenceFreq.weekly)),
      null,
    ]) {
      now = now.add(const Duration(minutes: 1));
      gateway.seedEvent(list, remote(recurrence: rule));
      await pull();
      final current = (await raw.getById(local.id))!;
      expect(current.recurrence, rule?.rule);
      expect(current.isRecurringMaster, rule != null);
      expect(current.seriesId, rule == null ? null : local.id);
    }
  });

  test('하루에서 반복을 멈춰도 Google 시리즈를 지우거나 다시 들이지 않는다', () async {
    final master = await accept(remote(recurrence: everyMonth));
    final current = RecurrenceMaterializer.materializeOne(master, jan, now)!;
    await raw.upsert(current);
    await actions.update(master.copyWith(title: '전송 전'));
    await actions.stopRecurrence(master);
    await sync.flushPending();
    await pull();
    expect(gateway.callCount(CalendarOp.deleteEvent), 0);
    expect(gateway.liveEvents(list).single.title, '수금');
    expect(await raw.getById(master.id), isNull);
    expect(await raw.getById(current.id), isNotNull);
    expect(await inbox.list(), isEmpty);
  });

  for (final cancelled in [true, false]) {
    test(
      'Google 반복 ${cancelled ? "삭제" : "해제"} 시 생성분만 정리하고 완료·편집 이력은 보존한다',
      () async {
        final master = await accept(remote(recurrence: everyMonth));
        Todo instance(DateTime day) =>
            RecurrenceMaterializer.materializeOne(master, day, now)!;
        final current = instance(jan);
        final completed = instance(feb).copyWith(doneAt: now);
        final changed = instance(mar).copyWith(title: '직접 수정');
        for (final item in [current, completed, changed]) {
          await raw.upsert(item);
        }
        now = now.add(const Duration(minutes: 1));
        gateway.seedEvent(list, remote(title: '변경', recurrence: everyMonth));
        await pull();
        expect((await raw.getById(current.id))?.title, '변경');
        now = now.add(const Duration(minutes: 1));
        if (cancelled) {
          gateway.cancelRemotely(list, 'event');
        } else {
          gateway.seedEvent(list, remote());
        }
        await pull();
        expect(await raw.getById(current.id), isNull);
        expect((await raw.getById(completed.id))?.isDone, isTrue);
        expect((await raw.getById(changed.id))?.title, '직접 수정');
        expect(
          (await raw.getById(master.id))?.isSeriesMaster,
          cancelled ? isNull : isFalse,
        );
      },
    );
  }

  test('반복 미리보기에도 Google 회차별 지정색이 남고 중복은 없다', () {
    final master = make().copyWith(
      seriesId: 'series',
      isSeriesMaster: true,
      calendarEventId: 'event',
      recurrenceRule: everyMonth.rule!.encode(),
    );
    final local = buildCalendarEntries(
      all: [master],
      archivedIds: {},
      range: CalendarRange(feb, mar),
      now: now,
    );
    const green = Color(0xff12aa78);
    final result = mergeGoogleEntries([
      GoogleEventEntry(
        id: 'feb',
        recurringEventId: 'event',
        title: '수금',
        start: feb,
        end: feb,
        isAllDay: true,
        googleColor: green,
      ),
    ], local);
    expect(result, hasLength(2));
    expect(result.first.color, green);
    expect(result.last.color, master.category.color);
  });

  for (final provider in [google, tasks]) {
    test('$provider 전송 전 하루에만을 선택하면 기존 전송을 취소한다', () async {
      use(provider);
      final row = make();
      await ui.upsert(row, addToCalendar: true, destination: provider);
      await actions.update((await raw.getById(row.id))!, addToCalendar: false);
      await sync.flushPending();
      expect(gateway.liveEvents(list), isEmpty);
      expect((await raw.getById(row.id))!.calendarEventId, isNull);
    });

    test('$provider 원본 삭제 전에 되돌리면 기존 연결을 보존한다', () async {
      use(provider);
      final row = await linked();
      final saved = await actions.deleteTree(row);
      await actions.restoreDeleted(saved);
      await sync.flushPending();
      expect(gateway.callCount(CalendarOp.deleteEvent), 0);
      expect((await raw.getById(row.id))!.calendarEventId, 'event');
      expect(await db.calendarOpsDao.dueOps(now), isEmpty);
    });

    test('$provider 서버 삭제 요청 중 되돌려도 살아 있는 연결 하나만 남는다', () async {
      use(provider);
      final row = await linked();
      final snapshot = await actions.deleteTree(row);
      gateway.beforeDeleteReturns = () => actions.restoreDeleted(snapshot);
      await sync.flushPending();
      final saved = (await raw.getById(row.id))!;
      expect(gateway.liveEvents(list).single.id, saved.calendarEventId);
      expect(saved.calendarEventId, isNot('event'));
      expect(saved.calendarProvider, provider.wire);
      expect(await db.calendarOpsDao.dueOps(now), isEmpty);
    });

    test('$provider 수신 도중 편집한 최신 항목을 덮지 않는다', () async {
      use(provider);
      final row = await linked();
      now = now.add(const Duration(minutes: 1));
      gateway.seedEvent(list, remote(title: '서버 변경'));
      gateway.beforePullReturns = () async {
        now = now.add(const Duration(minutes: 1));
        await actions.update(
          row.copyWith(title: '새 편집', description: '보존할 내용'),
        );
      };
      await pull();
      expect((await raw.getById(row.id))!.title, '새 편집');
      expect((await raw.getById(row.id))!.description, '보존할 내용');
    });

    test('$provider 수신 대기 중 삭제한 항목이 부활하지 않는다', () async {
      use(provider);
      final row = await linked();
      now = now.add(const Duration(minutes: 1));
      gateway.seedEvent(list, remote(title: '오래된 응답'));
      gateway.beforePullReturns = () => actions.delete(row);
      await pull();
      expect(await raw.getById(row.id), isNull);
      expect(await inbox.list(), isEmpty);
    });

    test('$provider 연결을 해제하면 늦은 응답으로 대기함과 토큰이 복원되지 않는다', () async {
      use(provider);
      gateway.seedEvent(list, remote());
      gateway.beforePullReturns = () async {
        settings = settings.withConnection(
          provider,
          const CalendarConnection(),
        );
        await inbox.clear(provider: provider);
      };
      await coordinator.syncNow();
      expect(await inbox.list(), isEmpty);
      expect(settings.viewFor(provider).syncTokens, isEmpty);
      expect(settings.viewFor(provider).lastSyncedAt, isNull);
    });
  }

  test('일정에서 날짜를 지웠다가 다시 지정해도 원래 이벤트를 지우지 않는다', () async {
    final row = await linked();
    await actions.update(row.copyWith(dueAt: null));
    await actions.update(row.copyWith(dueAt: feb));
    await sync.flushPending();
    expect(gateway.callCount(CalendarOp.deleteEvent), 0);
    expect(gateway.eventById(list, 'event')?.start?.date, feb);
    expect((await raw.getById(row.id))!.calendarEventId, 'event');
  });

  test('Tasks 생성 도중 편집 후 첫 PATCH 실패 → 재시도는 복제 없이 변경을 반영한다', () async {
    use(tasks);
    final row = make();
    await ui.upsert(row, addToCalendar: true, destination: tasks);
    gateway.beforeInsertReturns = () async {
      now = now.add(const Duration(seconds: 3));
      await actions.update(row.copyWith(title: '수정 완료'));
      gateway.failNext(
        CalendarGatewayException.transient(),
        op: CalendarOp.updateEvent,
      );
    };
    expect((await sync.flushPending()).retryable, 1);
    now = now.add(const Duration(minutes: 2));
    await sync.flushPending();
    expect(gateway.liveEvents(list).single.title, '수정 완료');
    expect(gateway.callCount(CalendarOp.insertEvent), 1);
  });

  for (final provider in [google, tasks]) {
    test('$provider 저장 직후 창을 숨겨도 중복 없이 전송하고 주기 조회는 멈춘다', () async {
      use(provider);
      final scheduler = CalendarSyncScheduler(
        coordinators: [coordinator],
        autoSyncEnabled: () => true,
      )..start();
      addTearDown(scheduler.dispose);
      await scheduler.idle;
      final reads = gateway.callCount(CalendarOp.listChanges);
      await ui.upsert(make(), addToCalendar: true, destination: provider);
      scheduler.schedulePush();
      scheduler.didChangeAppLifecycleState(AppLifecycleState.hidden);
      scheduler.didChangeAppLifecycleState(AppLifecycleState.paused);
      await scheduler.idle;
      expect(gateway.callCount(CalendarOp.insertEvent), 1);
      expect(gateway.callCount(CalendarOp.listChanges), reads);
      expect(await db.calendarOpsDao.dueOps(now), isEmpty);
    });
  }

  test('설정 화면이 닫힌 상태에서도 전송 건수 변화 없이 대상만 바꾼 항목을 자동 전송한다', () async {
    use(tasks);
    final row = make();
    // Keep one Calendar item pending before the Tasks scheduler starts.
    await ui.upsert(row, addToCalendar: true, destination: google);
    await const SharedPrefsCalendarSettingsPreference().save(settings);
    final container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWithValue(db),
        nowProvider.overrideWithValue(() => now),
        gatewayForProvider(tasks).overrideWithValue(gateway),
        gatewayForProvider(google).overrideWithValue(null),
      ],
    );
    addTearDown(container.dispose);
    await container.read(calendarSettingsProvider.notifier).restored;
    final scheduler = container.read(calendarSyncSchedulerProvider)!..start();
    await scheduler.idle;
    final repo =
        container.read(todoRepositoryProvider) as CalendarAwareTodoRepository;
    await repo.registerExisting(row, destination: tasks);
    await pumpEventQueue();
    scheduler.didChangeAppLifecycleState(AppLifecycleState.hidden);
    await scheduler.idle;
    expect(gateway.callCount(CalendarOp.insertEvent), 1);
    expect((await raw.getById(row.id))!.calendarProvider, tasks.wire);
    expect(await db.calendarOpsDao.dueOps(now), isEmpty);
  });

  test('Google 한 목록이 실패하면 성공으로 표시하지 않고 성공 목록의 토큰만 보존한다', () async {
    settings = settings.copyWith(readCalendarIds: [list, 'other']);
    gateway.failNext(
      CalendarGatewayException.transient(),
      op: CalendarOp.listChanges,
    );
    final scheduler = CalendarSyncScheduler(
      coordinators: [coordinator],
      autoSyncEnabled: () => true,
    );
    await expectLater(
      scheduler.syncNow(),
      throwsA(isA<CalendarSyncNowFailed>()),
    );
    expect(settings.syncTokens.keys, ['other']);
    expect(settings.lastSyncedAt, isNull);
  });

  test('대기함에서 동시에 두 번 승인해도 한 건만 저장한다', () async {
    gateway.seedEvent(list, remote());
    await pull();
    final item = (await inbox.list()).single;
    await Future.wait([
      sync.acceptGoogleEvent(item, Category.work),
      sync.acceptGoogleEvent(item, Category.daily),
    ]);
    expect(await raw.watchAll().first, hasLength(1));
    expect(await inbox.list(), isEmpty);
  });
}
