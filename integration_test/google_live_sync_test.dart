import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:googleapis/calendar/v3.dart' as gc;
import 'package:googleapis/tasks/v1.dart' as gt;
import 'package:integration_test/integration_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:solo_todo/src/app/env.dart';
import 'package:solo_todo/src/core/theme.dart';
import 'package:solo_todo/src/core/ui_prefs.dart';
import 'package:solo_todo/src/data/calendar_aware_todo_repository.dart';
import 'package:solo_todo/src/data/local/app_database.dart';
import 'package:solo_todo/src/data/local/local_todo_repository.dart';
import 'package:solo_todo/src/data/providers.dart';
import 'package:solo_todo/src/data/remote/supabase_provider.dart';
import 'package:solo_todo/src/domain/category.dart';
import 'package:solo_todo/src/domain/recurrence_materializer.dart';
import 'package:solo_todo/src/domain/todo.dart';
import 'package:solo_todo/src/features/add_todo/add_todo_controller.dart';
import 'package:solo_todo/src/features/calendar/calendar_event.dart';
import 'package:solo_todo/src/features/calendar/calendar_gateway.dart';
import 'package:solo_todo/src/features/calendar/calendar_providers.dart';
import 'package:solo_todo/src/features/calendar/calendar_settings.dart';
import 'package:solo_todo/src/features/calendar/calendar_settings_screen.dart';
import 'package:solo_todo/src/features/calendar/calendar_sync_service.dart';
import 'package:solo_todo/src/features/calendar/google_auth_service.dart';
import 'package:solo_todo/src/features/calendar/google_calendar_gateway.dart';
import 'package:solo_todo/src/features/calendar/google_events_service.dart';
import 'package:solo_todo/src/features/calendar/google_inbox.dart';
import 'package:solo_todo/src/features/calendar/google_tasks_gateway.dart';
import 'package:solo_todo/src/features/system/window_service.dart';
import 'package:solo_todo/src/features/todo_actions/todo_actions_controller.dart';

// Runs only when explicitly enabled. Never use the user's Haru database,
// settings or Supabase. Each run owns just its new event IDs and task list.

const _sheet = bool.fromEnvironment('HARU_LIVE_UI');
const _live = bool.fromEnvironment('HARU_LIVE_GOOGLE');
const _consent = bool.fromEnvironment('HARU_LIVE_CONSENT');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  for (final tasks in [false, true]) {
    final label = tasks ? 'tasks' : 'calendar';
    testWidgets(
      'Google $label',
      (tester) async {
        debugPrint('HARU_QA $label start');
        final auth = DesktopCalendarAuth(
          clientId: Env.googleOAuthClientIdDesktop,
          clientSecret: Env.googleOAuthClientSecretDesktop,
          tasks: tasks,
        );
        final timer = Stopwatch()..start();
        var client = await auth.silentClient();
        if (client == null && _consent) {
          debugPrint('HARU_QA $label consent required');
          client = await auth.authedClient().timeout(
            const Duration(minutes: 5),
          );
        }
        if (client == null) {
          debugPrint('HARU_QA $label disconnected');
          fail('Google $label permission required');
        }
        debugPrint('HARU_QA $label authorized ${timer.elapsedMilliseconds}ms');
        final now = DateTime.now();
        final tag = '[하루 QA ${now.microsecondsSinceEpoch}]';
        final day = DateTime(now.year, now.month + 2, 12);
        final db = AppDatabase.memory();
        try {
          if (tasks) {
            await _tasks(gt.TasksApi(client), auth, db, tag, day, tester);
          } else {
            await _calendar(gc.CalendarApi(client), auth, db, tag, day, tester);
          }
        } finally {
          client.close();
          await db.close();
        }
      },
      skip: !_live,
      timeout: const Timeout(Duration(minutes: 7)),
    );
  }
}

class _Run {
  _Run(AppDatabase db, this.gateway, this.settings)
    : raw = LocalTodoRepository(db.todosDao),
      inbox = GoogleInbox(db) {
    ui = CalendarAwareTodoRepository(
      inner: raw,
      ops: db.calendarOpsDao,
      settings: () => settings,
    );
    sync = CalendarSyncService(
      gateway: gateway,
      ops: db.calendarOpsDao,
      repo: raw,
      inbox: inbox,
    );
  }
  final CalendarGateway gateway;
  final CalendarSettings settings;
  final LocalTodoRepository raw;
  final GoogleInbox inbox;
  late final CalendarAwareTodoRepository ui;
  late final CalendarSyncService sync;
  late final actions = TodoActionsController(ui, DateTime.now);
  final clock = Stopwatch();
  void start() => clock
    ..reset()
    ..start();
  void record(String operation) {
    clock.stop();
    debugPrint(
      'HARU_QA ${gateway.provider.name} $operation ${clock.elapsedMilliseconds}ms',
    );
  }

  Future<void> push() async {
    final result = await sync.flushPending();
    expect(result.succeeded, 1, reason: result.toString());
    expect(result.retryable + result.dropped, 0);
  }

  Future<PullResult> pull([CalendarSettings? source]) async {
    final result = await sync.pull(
      settings: source ?? settings,
      categoryFor: (_) => throw StateError('Unexpected auto assignment'),
    );
    expect(result.authRequired, isFalse);
    expect(result.failedCalendars.length, 0);
    return result;
  }

  Future<Todo> accept(String id) async {
    final item = (await inbox.list()).single;
    expect(item.event.id == id, isTrue);
    expect(
      (await raw.watchAll().first).any((t) => t.calendarEventId == id),
      isFalse,
    );
    await sync.acceptGoogleEvent(item, Category.work);
    expect(await inbox.list(), isEmpty);
    final saved = (await raw.watchAll().first).singleWhere(
      (t) => t.calendarEventId == id,
    );
    expect(saved.category.id, Category.work.id);
    return saved;
  }
}

/// Keep only the records created by this run. The real gateway handles HTTP,
/// pagination, mapping, refresh and sync tokens.
class _OwnEvents extends GoogleCalendarGateway {
  _OwnEvents(super.auth);
  final owned = <String>{};

  @override
  Future<String?> insertEvent(String calendarId, CalEvent event) async {
    final id = await super.insertEvent(calendarId, event);
    if (id != null) owned.add(id);
    return id;
  }

  @override
  Future<void> updateEvent(String calendarId, String eventId, CalEvent event) {
    if (!owned.contains(eventId)) throw StateError('Unowned event');
    return super.updateEvent(calendarId, eventId, event);
  }

  @override
  Future<void> deleteEvent(String calendarId, String eventId) {
    if (!owned.contains(eventId)) throw StateError('Unowned event');
    return super.deleteEvent(calendarId, eventId);
  }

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
    return EventPage(
      events: page.events.where((e) => owned.contains(e.id)).toList(),
      nextSyncToken: page.nextSyncToken,
    );
  }
}

String _ymd(DateTime day) => day.toIso8601String().split('T').first;

Future<void> _calendar(
  gc.CalendarApi api,
  DesktopCalendarAuth auth,
  AppDatabase db,
  String tag,
  DateTime day,
  WidgetTester tester,
) async {
  const list = 'primary';
  final gateway = _OwnEvents(auth);
  final run = _Run(
    db,
    gateway,
    const CalendarSettings(connected: true, readCalendarIds: [list]),
  );
  try {
    final local = Todo.create(
      title: '$tag 내보내기',
      category: Category.daily,
      dueAt: day,
      isAllDay: true,
      now: DateTime.now,
    );
    run.start();
    await run.ui.upsert(
      local,
      addToCalendar: true,
      destination: gateway.provider,
    );
    await run.push();
    final linked = (await run.raw.getById(local.id))!;
    expect(gateway.owned.single, linked.calendarEventId);
    final sent = await api.events.get(list, linked.calendarEventId!);
    expect(sent.summary, local.title);
    expect(_ymd(sent.start!.date!), _ymd(day));
    run.record('export+get');

    final end = DateTime(day.year, day.month + 2, day.day);
    final remote = await api.events.insert(
      gc.Event(
        summary: '$tag 반복',
        colorId: '7',
        visibility: 'private',
        transparency: 'transparent',
        description: '기존 메모',
        start: gc.EventDateTime(date: day),
        end: gc.EventDateTime(date: day.add(const Duration(days: 1))),
        recurrence: [
          'RRULE:FREQ=MONTHLY;UNTIL=${_ymd(end).replaceAll("-", "")}',
        ],
        reminders: gc.EventReminders(useDefault: false),
      ),
      list,
      sendUpdates: 'none',
    );
    final id = remote.id!;
    gateway.owned.add(id);
    run.start();
    final pull = await run.pull();
    expect((await run.inbox.list()).length, 1);
    run.record('pull+inbox');
    final master = await run.accept(id);
    expect(master.isRecurringMaster, isTrue);
    expect(master.dueAt, day);
    final first = RecurrenceMaterializer.materializeOne(master, day, day)!;
    await run.ui.upsert(first);
    await run.actions.toggle(first);
    final next = RecurrenceMaterializer.nextPending(
      await run.raw.watchAll().first,
      day,
    );
    expect(next.single.dueAt, DateTime(day.year, day.month + 1, day.day));
    expect((await run.sync.flushPending()).succeeded, 0);
    final edited = master.copyWith(title: '$tag 수정', updatedAt: DateTime.now());
    run.start();
    await run.ui.upsert(edited);
    await run.push();
    final changed = await api.events.get(list, id);
    expect(changed.summary, edited.title);
    expect(changed.recurrence, remote.recurrence);
    expect(changed.colorId, '7');
    expect(changed.description, remote.description);
    expect(changed.reminders?.useDefault, false);
    run.record('edit+get+preserved');
    run.start();
    final overlay = await GoogleEventsService(
      auth,
    ).listRange(day, DateTime(end.year, end.month, end.day + 1));
    final repeats = overlay.where((e) => e.recurringEventId == id).toList();
    expect(repeats.length, 3);
    expect(
      repeats.every((e) => e.googleColor != null && e.title == edited.title),
      isTrue,
    );
    run.record('read-3-colored-occurrences');

    await run.pull(run.settings.copyWith(syncTokens: pull.newSyncTokens));
    expect(await run.inbox.list(), isEmpty);
    expect(
      (await run.raw.watchAll().first).where((t) => t.isSeriesMaster).length,
      1,
    );
    if (_sheet) {
      await _fromSheet(tester, db, run, tag, day, (sentId) async {
        final monthly = await api.events.get(list, sentId);
        expect(monthly.summary, tag);
        expect(_ymd(monthly.start!.date!), _ymd(day));
        expect(monthly.recurrence?.single, contains('FREQ=MONTHLY'));
        run.record('add-button+auto+get');
      });
    }
  } finally {
    int cleaned = 0;
    for (final id in gateway.owned) {
      try {
        await api.events.delete(list, id, sendUpdates: 'none');
        final reread = await api.events.get(list, id);
        if (reread.status == 'cancelled') cleaned++;
      } on gc.DetailedApiRequestError catch (e) {
        if (e.status == 404 || e.status == 410) cleaned++;
      } catch (_) {
        debugPrint('HARU_QA calendar cleanup error');
      }
    }
    debugPrint('HARU_QA calendar cleanup $cleaned/${gateway.owned.length}');
    expect(cleaned, gateway.owned.length);
  }
}

Future<void> _tasks(
  gt.TasksApi api,
  DesktopCalendarAuth auth,
  AppDatabase db,
  String tag,
  DateTime day,
  WidgetTester tester,
) async {
  final list = (await api.tasklists.insert(gt.TaskList(title: tag))).id!;
  try {
    final gateway = GoogleTasksGateway(auth);
    final connection = CalendarConnection(
      connected: true,
      writeCalendarId: list,
      readCalendarIds: [list],
    );
    final run = _Run(db, gateway, CalendarSettings(googleTasks: connection));
    final local = Todo.create(
      title: '$tag 할 일',
      category: Category.daily,
      description: '테스트 메모',
      dueAt: day,
      isAllDay: true,
      now: DateTime.now,
    );
    run.start();
    await run.ui.upsert(
      local,
      addToCalendar: true,
      destination: gateway.provider,
    );
    await run.push();
    Future<Todo> current() async => (await run.raw.getById(local.id))!;
    final id = (await current()).calendarEventId!;
    Future<gt.Task> reread() => api.tasks.get(list, id);
    final sent = await reread();
    expect(sent.title, local.title);
    expect(sent.notes, local.description);
    expect(_ymd(DateTime.parse(sent.due!)), _ymd(day));
    expect(sent.status, 'needsAction');
    run.record('export+get');
    for (final status in ['completed', 'needsAction']) {
      run.start();
      await run.actions.toggle(await current());
      await run.push();
      expect((await reread()).status, status);
      run.record('$status+get');
    }
    run.start();
    await run.ui.upsert(
      (await current()).copyWith(
        dueAt: null,
        isAllDay: false,
        updatedAt: DateTime.now(),
      ),
    );
    await run.push();
    expect((await reread()).due, isNull);
    run.record('clear-due+get');

    final inbound = await api.tasks.insert(
      gt.Task(title: '$tag 날짜 없음', notes: '원본 메모'),
      list,
    );
    run.start();
    final pull = await run.pull();
    expect((await run.inbox.list()).length, 1);
    run.record('pull+inbox');
    final accepted = await run.accept(inbound.id!);
    expect(accepted.dueAt, isNull);
    expect(accepted.description, inbound.notes);
    await api.tasks.patch(gt.Task(status: 'completed'), list, inbound.id!);
    run.start();
    await run.pull(
      CalendarSettings(
        googleTasks: connection.copyWith(syncTokens: pull.newSyncTokens),
      ),
    );
    expect((await run.raw.getById(accepted.id))!.isDone, isTrue);
    expect(await run.inbox.list(), isEmpty);
    run.record('incremental-completion');
    if (_sheet) {
      for (var trial = 1; trial <= 3; trial++) {
        final title = '$tag $trial';
        await _fromSheet(tester, db, run, title, day, (sentId) async {
          final task = await api.tasks.get(list, sentId);
          expect(task.title, title);
          expect(_ymd(DateTime.parse(task.due!)), _ymd(day));
          run.record('add-button+auto+get');
        });
      }
    }
  } finally {
    await api.tasklists.delete(list);
    var gone = false;
    try {
      await api.tasklists.get(list);
    } on gt.DetailedApiRequestError catch (e) {
      gone = e.status == 404 || e.status == 410;
    }
    debugPrint('HARU_QA tasks cleanup ${gone ? 1 : 0}/1');
    expect(gone, isTrue);
  }
}

// Exercise the add button and production 400 ms scheduler without ever invoking
// flushPending from the test. Limit this part to the selected export target.
Future<void> _fromSheet(
  WidgetTester tester,
  AppDatabase db,
  _Run run,
  String tag,
  DateTime day,
  Future<void> Function(String id) verify,
) async {
  final provider = run.gateway.provider;
  final monthly = provider == CalendarProvider.google;
  SharedPreferences.setMockInitialValues({});
  await const SharedPrefsCalendarSettingsPreference().save(
    run.settings.withConnection(
      provider,
      run.settings.viewFor(provider).copyWith(readCalendarIds: []),
    ),
  );
  final container = ProviderContainer(
    overrides: [
      appDatabaseProvider.overrideWithValue(db),
      supabaseClientProvider.overrideWithValue(null),
      uiPrefsStoreProvider.overrideWithValue(MemoryUiPrefsStore()),
      gatewayForProvider(provider).overrideWithValue(run.gateway),
    ],
  );
  await container.read(calendarSettingsProvider.notifier).restored;
  final scheduler = container.read(calendarSyncSchedulerProvider)!..start();

  Future<void> tap(Finder button) async {
    await tester.ensureVisible(button);
    await tester.pumpAndSettle();
    await tester.tap(button);
    await tester.pumpAndSettle();
  }

  try {
    debugPrint('HARU_QA ${provider.name} open sheet');
    await const WindowService().showMainWindow();
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.mobileLight(),
          home: Consumer(
            builder: (context, ref, _) => Scaffold(
              body: Center(
                child: FilledButton(
                  onPressed: () => showNewTodoSheet(
                    context,
                    ref,
                    initialCategory: Category.daily,
                    initialDueAt: day,
                    initialTitle: tag,
                  ),
                  child: const Text('새 항목'),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tap(find.text('새 항목'));
    await tap(find.byKey(const ValueKey('add-todo-more')));
    if (monthly) {
      await tap(find.byType(Switch).last);
      await tap(find.text('매월'));
    } else {
      final tasks = find.byKey(const ValueKey('register-google_tasks'));
      await tap(tasks);
      expect(tester.widget<ChoiceChip>(tasks).selected, isTrue);
    }
    expect(container.read(calendarSettingsProvider).autoSync, isTrue);
    final add = find.widgetWithText(FilledButton, '추가');
    await tester.ensureVisible(add);
    await tester.pumpAndSettle();
    await const WindowService().showMainWindow();
    var local = false;
    debugPrint('HARU_QA ${provider.name} tap');
    run.start();
    await tester.tap(add);
    while (run.clock.elapsed < const Duration(seconds: 25)) {
      // An obscured macOS window can throttle Flutter frames. Use real time
      // to observe the database instead of waiting for the next rendered frame.
      await Future<void>.delayed(const Duration(milliseconds: 25));
      final rows = await (db.select(
        db.todos,
      )..where((t) => t.title.equals(tag))).get();
      if (rows.isNotEmpty && !local) {
        local = true;
        debugPrint(
          'HARU_QA ${provider.name} local ${run.clock.elapsedMilliseconds}ms',
        );
      }
      final sent = rows.where((t) => t.calendarEventId != null);
      if (sent.isEmpty) continue;
      expect(rows.where((t) => !t.isSeriesMaster).length, 1);
      expect(sent.single.calendarProvider, provider.wire);
      debugPrint(
        'HARU_QA ${provider.name} linked ${run.clock.elapsedMilliseconds}ms',
      );
      await verify(sent.single.calendarEventId!);
      return;
    }
    final pending = await db.calendarOpsDao.pendingFor(provider);
    debugPrint(
      'HARU_QA ${provider.name} pending=${pending.length} attempts=${pending.firstOrNull?.attempts}',
    );
    fail('자동 전송 후 링크가 생성되지 않았어요.');
  } finally {
    scheduler.dispose();
    await scheduler.idle;
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    container.dispose();
  }
}
