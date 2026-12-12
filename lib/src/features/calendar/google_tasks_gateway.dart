import 'package:googleapis/tasks/v1.dart' as gt;

import 'calendar_auth.dart';
import 'calendar_event.dart';
import 'calendar_gateway.dart';
import 'google_calendar_gateway.dart' show classifyCalendarError;

/// A task list is the synchronization boundary. Tasks has no Calendar
/// syncToken and its due date is a calendar day, even on timed Haru todos.
class GoogleTasksGateway implements CalendarGateway {
  GoogleTasksGateway(this._auth);
  final CalendarAuth _auth;

  @override
  CalendarProvider get provider => CalendarProvider.googleTasks;

  Future<T> _withApi<T>(Future<T> Function(gt.TasksApi) run) async {
    final auth = _auth;
    final client = auth is SilentCalendarAuth
        ? await (auth as SilentCalendarAuth).silentClient()
        : await auth.authedClient();
    if (client == null) throw CalendarGatewayException.authRequired();
    try {
      return await run(gt.TasksApi(client));
    } catch (e, st) {
      Error.throwWithStackTrace(classifyCalendarError(e), st);
    } finally {
      client.close();
    }
  }

  @override
  Future<List<CalendarInfo>> listCalendars() => _withApi((api) async {
    final lists = <CalendarInfo>[];
    String? token;
    do {
      final page = await api.tasklists.list(maxResults: 100, pageToken: token);
      for (final list in page.items ?? const <gt.TaskList>[]) {
        final id = list.id;
        if (id == null || id.isEmpty) continue;
        lists.add(
          CalendarInfo(id: id, summary: list.title ?? id, accessRole: 'owner'),
        );
      }
      token = page.nextPageToken;
    } while (token != null && token.isNotEmpty);
    return lists;
  });

  @override
  Future<String?> insertEvent(String calendarId, CalEvent event) =>
      _withApi((api) async {
        final created = await api.tasks.insert(
          gt.Task.fromJson(_fields(event)),
          calendarId,
        );
        final id = created.id;
        if (id == null || id.isEmpty) {
          throw CalendarGatewayException.permanent('Google 할 일 ID가 없어요.');
        }
        return id;
      });

  @override
  Future<void> updateEvent(String calendarId, String eventId, CalEvent event) =>
      _withApi((api) async {
        final fields = _fields(event);
        if (fields.isNotEmpty) {
          await api.tasks.patch(_TaskPatch(fields), calendarId, eventId);
        }
      });

  static Map<String, dynamic> _fields(CalEvent event) {
    final day = event.start?.date;
    final fields = event.taskFields;
    bool includes(String key) => fields == null || fields.contains(key);
    return {
      if (includes('title')) 'title': event.title,
      if (includes('notes')) 'notes': event.description ?? '',
      if (includes('due'))
        'due': day == null
            ? null
            : DateTime.utc(day.year, day.month, day.day).toIso8601String(),
      if (includes('status'))
        'status': event.markDone ? 'completed' : 'needsAction',
    };
  }

  @override
  Future<void> deleteEvent(String calendarId, String eventId) =>
      _withApi((api) async {
        try {
          await api.tasks.delete(calendarId, eventId);
        } on gt.DetailedApiRequestError catch (e) {
          if (e.status != 404 && e.status != 410) rethrow;
        }
      });

  @override
  Future<EventPage> listChanges(
    String calendarId, {
    String? syncToken,
    DateTime? timeMin,
  }) => _withApi((api) async {
    final events = <CalEvent>[];
    String? token;
    DateTime? newest;
    do {
      final page = await api.tasks.list(
        calendarId,
        updatedMin: syncToken,
        showCompleted: true,
        showHidden: true,
        showDeleted: true,
        showAssigned: false,
        maxResults: 100,
        pageToken: token,
      );
      for (final task in page.items ?? const <gt.Task>[]) {
        if (task.assignmentInfo != null || task.id == null) continue;
        final updated = DateTime.tryParse(task.updated ?? '');
        if (updated != null && (newest == null || updated.isAfter(newest))) {
          newest = updated;
        }
        final day = DateTime.tryParse(task.due ?? '');
        events.add(
          CalEvent(
            id: task.id,
            title: task.title,
            description: task.notes,
            start: day == null
                ? null
                : CalEventTime.allDay(DateTime(day.year, day.month, day.day)),
            updated: updated,
            cancelled: task.deleted == true,
            markDone: task.status == 'completed',
            completedAt: DateTime.tryParse(task.completed ?? ''),
          ),
        );
      }
      token = page.nextPageToken;
    } while (token != null && token.isNotEmpty);
    // Overlap the last second so equal timestamps across pages are safe.
    // Use the server clock, since devices can be ahead.
    return EventPage(
      events: events,
      nextSyncToken:
          newest
              ?.toUtc()
              .subtract(const Duration(seconds: 1))
              .toIso8601String() ??
          syncToken,
    );
  });
}

/// The generated serializer omits nulls. A cleared date needs "due": null.
class _TaskPatch extends gt.Task {
  _TaskPatch(this.fields);
  final Map<String, dynamic> fields;
  @override
  Map<String, dynamic> toJson() => fields;
}
