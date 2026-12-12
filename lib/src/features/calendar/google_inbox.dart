import 'dart:convert';

import 'package:drift/drift.dart' show TableUpdate, TableUpdateQuery, Variable;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/local/app_database.dart';
import '../../data/providers.dart';
import '../../domain/recurrence.dart';
import 'calendar_event.dart';

typedef InboxItem = ({
  CalendarProvider provider,
  String calendarId,
  CalEvent event,
});

/// 기기 내 분류 대기함. 카테고리를 고르기 전까지 Todo를 생성하지 않는다.
/// 건너뛴 일정은 ID만 남겨 전체 재수집 때 다시 나타나지 않게 한다.
class GoogleInbox {
  GoogleInbox(this.db);
  final AppDatabase db;

  // Keep existing Calendar keys and dismissed entries intact across upgrades.
  static const _tasksPrefix = 'gtasks:';
  String _key(CalendarProvider provider, String id) =>
      provider == CalendarProvider.googleTasks ? '$_tasksPrefix$id' : id;

  Future<void> stage(
    String calendarId,
    CalEvent event, {
    CalendarProvider provider = CalendarProvider.google,
  }) async {
    final task = provider == CalendarProvider.googleTasks;
    if (event.id == null || (!task && event.start?.value == null)) return;
    if (task && event.markDone) {
      await remove(
        calendarId,
        event.id!,
        provider: provider,
        pendingOnly: true,
      );
      return;
    }
    final payload = jsonEncode({
      'title': event.title,
      if (task) 'notes': event.description,
      'start': event.start?.value?.toIso8601String(),
      'end': event.end?.value?.toIso8601String(),
      'allDay': event.start?.isAllDay,
      'repeat': event.recurrence != null,
      'rule': event.recurrence?.rule?.encode(),
      'until': event.recurrence?.until?.toIso8601String(),
    });
    final count = await db.customUpdate(
      '''
      INSERT INTO google_inbox(calendar_id,event_id,payload) VALUES (?,?,?)
      ON CONFLICT(calendar_id,event_id) DO UPDATE SET payload=excluded.payload
      WHERE google_inbox.payload IS NOT NULL AND google_inbox.payload <> excluded.payload
    ''',
      variables: [
        Variable(_key(provider, calendarId)),
        Variable(event.id!),
        Variable(payload),
      ],
    );
    if (count > 0) _changed();
  }

  Future<List<InboxItem>> list() async {
    final rows = await db
        .customSelect('SELECT * FROM google_inbox WHERE payload IS NOT NULL')
        .get();
    final items = rows
        .map(
          (r) => _decode(
            r.read<String>('calendar_id'),
            r.read<String>('event_id'),
            r.read<String>('payload'),
          ),
        )
        .toList();
    items.sort((a, b) {
      final first = a.event.start?.value;
      final second = b.event.start?.value;
      if (first == null && second == null) {
        return (a.event.title ?? '').compareTo(b.event.title ?? '');
      }
      if (first == null) return 1;
      return second == null ? -1 : first.compareTo(second);
    });
    return items;
  }

  Future<bool> alreadyLinked(
    String id, {
    CalendarProvider provider = CalendarProvider.google,
    String? calendarId,
  }) async {
    final task = provider == CalendarProvider.googleTasks;
    final row = await db
        .customSelect(
          task
              ? 'SELECT 1 FROM todos WHERE calendar_event_id=? AND calendar_provider=? AND calendar_id=? LIMIT 1'
              : "SELECT 1 FROM todos WHERE calendar_event_id=? AND (calendar_provider IS NULL OR calendar_provider='google') LIMIT 1",
          variables: [
            Variable(id),
            if (task) ...[Variable(provider.wire), Variable(calendarId!)],
          ],
        )
        .getSingleOrNull();
    return row != null;
  }

  Future<InboxItem?> find(
    String calendarId,
    String id, {
    CalendarProvider provider = CalendarProvider.google,
  }) async {
    final key = _key(provider, calendarId);
    final row = await db
        .customSelect(
          'SELECT payload FROM google_inbox WHERE calendar_id=? AND event_id=? AND payload IS NOT NULL',
          variables: [Variable(key), Variable(id)],
        )
        .getSingleOrNull();
    return row == null ? null : _decode(key, id, row.read<String>('payload'));
  }

  InboxItem _decode(String calendarId, String id, String payload) {
    final data = jsonDecode(payload) as Map<String, dynamic>;
    CalEventTime time(String raw) => data['allDay'] == true
        ? CalEventTime.allDay(DateTime.parse(raw))
        : CalEventTime.at(DateTime.parse(raw));
    return (
      provider: calendarId.startsWith(_tasksPrefix)
          ? CalendarProvider.googleTasks
          : CalendarProvider.google,
      calendarId: calendarId.startsWith(_tasksPrefix)
          ? calendarId.substring(_tasksPrefix.length)
          : calendarId,
      event: CalEvent(
        id: id,
        title: data['title'] as String?,
        description: data['notes'] as String?,
        start: data['start'] == null ? null : time(data['start'] as String),
        end: data['end'] == null ? null : time(data['end'] as String),
        recurrence: data['repeat'] == true
            ? CalRecurrence(
                rule: data['rule'] == null
                    ? null
                    : RecurrenceRule.decode(data['rule'] as String),
                until: DateTime.tryParse(data['until'] as String? ?? ''),
              )
            : null,
      ),
    );
  }

  Future<void> remove(
    String calendarId,
    String id, {
    bool skip = false,
    bool pendingOnly = false,
    CalendarProvider provider = CalendarProvider.google,
  }) async {
    final count = await db.customUpdate(
      skip
          ? 'INSERT INTO google_inbox(calendar_id,event_id,payload) VALUES(?,?,NULL) '
                'ON CONFLICT(calendar_id,event_id) DO UPDATE SET payload=NULL'
          : 'DELETE FROM google_inbox WHERE calendar_id=? AND event_id=?${pendingOnly ? " AND payload IS NOT NULL" : ""}',
      variables: [Variable(_key(provider, calendarId)), Variable(id)],
    );
    if (count > 0) _changed();
  }

  Future<void> clear({CalendarProvider? provider}) async {
    if (provider == null) {
      await db.customStatement('DELETE FROM google_inbox');
    } else {
      final match = provider == CalendarProvider.googleTasks
          ? 'GLOB'
          : 'NOT GLOB';
      await db.customStatement(
        'DELETE FROM google_inbox WHERE calendar_id $match ?',
        ['$_tasksPrefix*'],
      );
    }
    _changed();
  }

  void _changed() => db.notifyUpdates({const TableUpdate('google_inbox')});
}

final googleInboxProvider = Provider<GoogleInbox>(
  (ref) => GoogleInbox(ref.watch(appDatabaseProvider)),
);

final googleInboxItemsProvider = FutureProvider.autoDispose<List<InboxItem>>((
  ref,
) {
  final inbox = ref.watch(googleInboxProvider);
  final sub = inbox.db
      .tableUpdates(const TableUpdateQuery.onTableName('google_inbox'))
      .listen((_) => ref.invalidateSelf());
  ref.onDispose(sub.cancel);
  return inbox.list();
});
