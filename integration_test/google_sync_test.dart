import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:integration_test/integration_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:solo_todo/src/core/theme.dart';
import 'package:solo_todo/src/core/ui_prefs.dart';
import 'package:solo_todo/src/data/local/app_database.dart';
import 'package:solo_todo/src/data/providers.dart';
import 'package:solo_todo/src/domain/category.dart';
import 'package:solo_todo/src/domain/todo.dart';
import 'package:solo_todo/src/features/add_todo/add_todo_controller.dart';
import 'package:solo_todo/src/features/calendar/calendar_auth.dart';
import 'package:solo_todo/src/features/calendar/calendar_providers.dart';
import 'package:solo_todo/src/features/calendar/calendar_settings.dart';
import 'package:solo_todo/src/features/calendar/calendar_settings_screen.dart';
import 'package:solo_todo/src/features/calendar/google_auth_service.dart';
import 'package:solo_todo/src/features/calendar/google_inbox.dart';
import 'package:solo_todo/src/features/calendar/google_inbox_screen.dart';
import 'package:solo_todo/src/features/home/today_providers.dart';
import 'package:solo_todo/src/features/system/window_service.dart';
import 'package:solo_todo/src/features/todo_actions/todo_actions_controller.dart';
import 'package:solo_todo/src/features/todo_actions/todo_row_actions.dart';

/// Exercise real Google client serialization, SQLite, providers, controllers
/// and the production screens, with all HTTP calls kept inside this process.
class _Google implements CalendarAuth, SilentCalendarAuth {
  final requests = <http.Request>[];
  int prompts = 0;
  @override
  Future<http.Client?> authedClient() async {
    prompts++;
    return null;
  }

  @override
  Future<void> signOut() async {}
  @override
  Future<http.Client?> silentClient() async => MockClient((req) async {
    requests.add(req);
    final task = req.url.host == 'tasks.googleapis.com';
    final map = req.method == 'POST'
        ? {'id': task ? 'task-out' : 'event-out'}
        : req.url.path.endsWith('/calendarList')
        ? {
            'items': [
              {
                'id': 'primary',
                'summary': '테스트',
                'accessRole': 'owner',
                'primary': true,
              },
            ],
          }
        : task
        ? {
            'items': [
              {
                'id': 'task-in',
                'title': '받은 할 일',
                'status': 'needsAction',
                'updated': '2028-01-01T00:00:00Z',
              },
            ],
          }
        : {
            'items': [
              {
                'id': 'event-in',
                'summary': '월말 보고',
                'colorId': '7',
                'start': {'date': '2024-01-31'},
                'end': {'date': '2024-02-01'},
                'recurrence': ['RRULE:FREQ=MONTHLY'],
                'updated': '2028-01-01T00:00:00Z',
              },
            ],
            'nextSyncToken': 'calendar-next',
          };
    return http.Response(
      jsonEncode(map),
      200,
      headers: {'content-type': 'application/json; charset=utf-8'},
    );
  });
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('화면 → 실제 Google 클라이언트 요청 → 대기함 → 월말 완료 및 다음 회차', (tester) async {
    await const WindowService().showMainWindow();
    final db = AppDatabase.memory();
    final google = _Google();
    final date = DateTime(2028, 1, 31, 12);
    SharedPreferences.setMockInitialValues({});
    await const SharedPrefsCalendarSettingsPreference().save(
      const CalendarSettings(
        connected: true,
        readCalendarIds: ['primary'],
        autoSync: false,
        googleTasks: CalendarConnection(
          connected: true,
          writeCalendarId: 'personal',
          readCalendarIds: ['personal'],
        ),
      ),
    );
    final container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWithValue(db),
        nowProvider.overrideWithValue(() => date),
        uiPrefsStoreProvider.overrideWithValue(MemoryUiPrefsStore()),
        calendarAuthProvider.overrideWithValue(google),
        googleTasksAuthProvider.overrideWithValue(google),
        calendarSyncNowOverride,
      ],
    );
    addTearDown(() async {
      container.dispose();
      await db.close();
    });
    await container.read(calendarSettingsProvider.notifier).restored;
    container.read(recurrenceMaterializerProvider);
    container.read(calendarSyncSchedulerProvider)!.start();
    Todo? edit;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.mobileLight(),
          home: Consumer(
            builder: (context, ref, _) => Scaffold(
              body: ListView(
                children: [
                  FilledButton(
                    onPressed: () => showNewTodoSheet(
                      context,
                      ref,
                      initialCategory: Category.daily,
                    ),
                    child: const Text('새 항목'),
                  ),
                  TextButton(
                    onPressed: () => openTodoEdit(context, ref, edit!),
                    child: const Text('항목 편집'),
                  ),
                  TextButton(
                    onPressed: () => CalendarSettingsScreen.show(context),
                    child: const Text('연동 설정'),
                  ),
                  const GoogleInboxLink(),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    Future<void> settle() async {
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pumpAndSettle(
        const Duration(milliseconds: 100),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 12),
      );
    }

    Future<void> press(Finder finder, {bool scrollUp = false}) async {
      if (finder.evaluate().isEmpty) {
        await tester.scrollUntilVisible(
          finder,
          scrollUp ? -220 : 220,
          scrollable: find.byType(Scrollable).first,
          maxScrolls: 8,
        );
      }
      // Android can change the sheet viewport while its IME is closing.
      // Center the target after layout, and require an actual hit before tapping.
      for (var attempt = 0; attempt < 4; attempt++) {
        await Scrollable.ensureVisible(tester.element(finder), alignment: 0.5);
        await settle();
        if (finder.hitTestable().evaluate().isNotEmpty) break;
        FocusManager.instance.primaryFocus?.unfocus();
      }
      expect(finder.hitTestable(), findsOneWidget);
      await tester.tap(finder);
      await settle();
    }

    Finder key(String name) => find.byKey(ValueKey(name));
    Future<List<Todo>> all() async {
      final rows = await db.select(db.todos).get();
      return [for (final row in rows) (await db.todosDao.getById(row.id))!];
    }

    Future<void> add(
      String title,
      String target, {
      bool monthly = false,
    }) async {
      await press(find.text('새 항목'));
      await tester.enterText(key('add-todo-title'), title);
      FocusManager.instance.primaryFocus?.unfocus();
      await settle();
      if (monthly) await press(key('quick-due-today'));
      await press(key('add-todo-more'));
      await press(key('register-$target'));
      if (monthly) await press(find.text('매월'));
      await press(find.widgetWithText(FilledButton, '추가'));
    }

    await settle();
    await add('보내지 않을 항목', 'google_tasks');
    edit = (await all()).single;
    await press(find.text('항목 편집'));
    await press(key('add-todo-more'));
    expect(
      tester.widget<ChoiceChip>(key('register-google_tasks')).selected,
      isTrue,
    );
    await press(key('register-none'));
    await press(find.widgetWithText(FilledButton, '저장'));
    expect(await db.calendarOpsDao.dueOps(DateTime(2100)), isEmpty);
    await add('장보기', 'google_tasks');
    await add('보내는 월간 일정', 'google', monthly: true);
    expect(google.requests, isEmpty);
    await press(find.text('연동 설정'));
    await press(key('sync-now-button'));
    final posts = google.requests.where((req) => req.method == 'POST').toList();
    expect(posts, hasLength(2));
    final task = posts.singleWhere(
      (req) => req.url.host == 'tasks.googleapis.com',
    );
    expect(task.url.path, endsWith('/lists/personal/tasks'));
    expect(jsonDecode(task.body), {
      'title': '장보기',
      'status': 'needsAction',
      'notes': '',
    });
    final event = posts.singleWhere((req) => req != task);
    final sent = jsonDecode(event.body) as Map;
    expect(sent['summary'], '보내는 월간 일정');
    expect(sent['recurrence'], isNotEmpty);
    expect(
      (await all()).where((t) => t.title == '월말 보고' || t.title == '받은 할 일'),
      isEmpty,
    );
    expect(await container.read(googleInboxProvider).list(), hasLength(2));
    await press(find.text('Google 일정·할 일 대기함'), scrollUp: true);
    await press(find.text('카테고리 선택').first);
    await press(find.text('일상').last);
    await settle();
    final received = (await all()).where((t) => t.title == '월말 보고').toList();
    final master = received.singleWhere((t) => t.isSeriesMaster);
    expect(master.calendarEventId, 'event-in');
    final current = received.singleWhere((t) => !t.isSeriesMaster);
    expect(current.dueAt, DateTime(2028, 1, 31));
    await container.read(todoActionsProvider).toggle(current);
    await settle();
    expect(
      (await all())
          .where(
            (t) => t.seriesId == master.id && !t.isSeriesMaster && !t.isDone,
          )
          .single
          .dueAt,
      DateTime(2028, 2, 29),
    );
    expect(await db.calendarOpsDao.dueOps(DateTime(2100)), isEmpty);
    expect(google.prompts, 0);
    expect(
      (await container.read(googleInboxProvider).list()).single.event.title,
      '받은 할 일',
    );
    container.read(calendarSyncSchedulerProvider)?.dispose();
    await tester.pumpWidget(const SizedBox.shrink());
    await settle();
  });
}
