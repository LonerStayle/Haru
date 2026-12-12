import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/day_boundary_provider.dart';
import '../../data/providers.dart';
import '../../domain/recurrence_materializer.dart';
import '../../domain/todo.dart';
import '../calendar/calendar_settings.dart';
import '../calendar/calendar_event.dart';
import '../calendar/google_auth_service.dart';
import '../calendar/google_events_service.dart';
import '../category/categories_controller.dart';
import '../outline/tree_providers.dart';
import 'calendar_entry.dart';
import 'calendar_layout.dart';

/// 캘린더가 한 화면에 그리는 날짜 구간 (그리드 42칸의 양 끝, date-only, 양쪽 포함).
///
/// `Provider.family` 의 키로 쓰이므로 값 동등성이 필수다 — 같은 달을 다시 그릴 때
/// 새 provider 인스턴스가 생기면 캐시가 매번 날아간다.
class CalendarRange {
  CalendarRange(DateTime start, DateTime end)
    : start = dateOnly(start),
      end = dateOnly(end);

  /// [month] 가 속한 달의 6주 그리드 전체를 덮는 범위.
  factory CalendarRange.forMonth(DateTime month) {
    final days = monthGridDays(month);
    return CalendarRange(days.first, days.last);
  }

  final DateTime start;
  final DateTime end;

  @override
  bool operator ==(Object other) =>
      other is CalendarRange && other.start == start && other.end == end;

  @override
  int get hashCode => Object.hash(start, end);

  @override
  String toString() => 'CalendarRange($start~$end)';
}

/// 캘린더에 그릴 엔트리 — 실제 [Todo] + 미래 반복 고스트.
///
/// 구글 이벤트는 조회가 비동기라 별도 provider 로 두고 화면에서 합친다.
///
/// 순수 함수로 뽑은 이유: 날짜 필터·마스터 제외·고스트 합성이 캘린더 정확도의 전부라
/// 위젯 없이 단위 테스트로 못 박아야 한다.
List<CalendarEntry> buildCalendarEntries({
  required List<Todo> all,
  required Set<String> archivedIds,
  required CalendarRange range,
  required DateTime now,
}) {
  final out = <CalendarEntry>[];
  final seriesLinks = {
    for (final m in all)
      if (m.isSeriesMaster &&
          m.seriesId != null &&
          CalendarProvider.fromWire(m.calendarProvider) ==
              CalendarProvider.google)
        m.seriesId!: m.calendarEventId,
  };
  final today0 = dateOnly(now);

  for (final t in all) {
    // 반복 마스터는 숨김 템플릿이다. allTodosProvider 는 이걸 걸러주지 않으므로
    // (타임라인·전체보기도 안 거르는 기존 결함) 캘린더는 직접 막는다 —
    // 안 그러면 anchor 날짜에 유령 항목이 하나 더 뜬다.
    if (t.isSeriesMaster) continue;
    if (archivedIds.contains(t.category.id)) continue;
    final dated = t.dueAt == null
        ? null
        : TodoEntry(t, seriesEventId: seriesLinks[t.seriesId]);
    if (dated != null) out.add(dated);
    // 진행중은 날짜와 무관하게 오늘 칸에도 — 이미 오늘 칸에 보이면(오늘 날짜 / 오늘을
    // 걸친 기간) 같은 칸에 두 번 그리지 않는다.
    if (t.isInProgress &&
        (dated == null ||
            today0.isBefore(dated.startDate) ||
            today0.isAfter(dated.endDate))) {
      out.add(TodoEntry.pinnedToday(t, today0));
    }
  }

  out.addAll(
    buildRecurringGhosts(
      all: all,
      archivedIds: archivedIds,
      range: range,
      now: now,
    ),
  );
  return out;
}

/// 범위 안의 **미래** 반복 회차를 고스트로 만든다.
///
/// 과거~오늘 회차는 `RecurrenceMaterializer` 가 이미 실제 row 로 만들어 두므로
/// 여기서 만들면 같은 날에 두 개가 겹쳐 보인다. 그래서 오늘 이후만 합성하고,
/// 이미 실체가 있는 날짜(사용자가 미리 건드려 실체화한 회차)도 제외한다.
List<RecurringGhostEntry> buildRecurringGhosts({
  required List<Todo> all,
  required Set<String> archivedIds,
  required CalendarRange range,
  required DateTime now,
}) {
  final masters = RecurrenceMaterializer.activeMasters(all);
  if (masters.isEmpty) return const [];

  final existing = RecurrenceMaterializer.indexExistingInstanceDates(all);
  final today0 = dateOnly(now);
  final out = <RecurringGhostEntry>[];

  for (final m in masters) {
    if (archivedIds.contains(m.category.id)) continue;
    final rule = m.recurrence;
    final anchor = m.dueAt;
    final seriesId = m.seriesId;
    if (rule == null || anchor == null || seriesId == null) continue;

    // 시작점: 범위 시작 / anchor / 오늘 다음날 중 가장 늦은 날.
    var cursor = range.start;
    final anchor0 = dateOnly(anchor);
    if (cursor.isBefore(anchor0)) cursor = anchor0;
    final tomorrow = DateTime(today0.year, today0.month, today0.day + 1);
    if (cursor.isBefore(tomorrow)) cursor = tomorrow;

    // 끝점: 범위 끝과 반복 종료일 중 이른 날.
    var last = range.end;
    final end = m.recurrenceEndAt;
    if (end != null) {
      final end0 = dateOnly(end);
      if (end0.isBefore(last)) last = end0;
    }

    final taken = existing[seriesId] ?? const <DateTime>{};
    while (!cursor.isAfter(last)) {
      if (!taken.contains(cursor) && rule.isOccurrenceOn(cursor, anchor)) {
        out.add(RecurringGhostEntry(master: m, date: cursor));
      }
      cursor = DateTime(cursor.year, cursor.month, cursor.day + 1);
    }
  }
  return out;
}

/// "날짜 없음" 서랍 목록 — 아직 일정으로 옮기지 않은 할 일.
///
/// 제외 규칙과 이유:
/// - 완료된 것 — 이제 와서 일정으로 옮길 이유가 없다.
/// - 메모(note) — 이 서랍의 목적이 "할 일을 달력으로 끌어다 놓기" 라서.
/// - 반복 마스터 — 전 앱 불변 규칙 (숨김 템플릿).
/// - 보관 카테고리 — 다른 화면들과 동일.
List<Todo> buildUndatedTodos({
  required List<Todo> all,
  required Set<String> archivedIds,
}) {
  final out = all
      .where(
        (t) =>
            t.dueAt == null &&
            !t.isSeriesMaster &&
            t.type == TodoType.task &&
            !t.isDone &&
            !archivedIds.contains(t.category.id),
      )
      .toList();
  // 전 앱 공통 정렬 — updatedAt 은 키에 넣지 않는다 (체크·동기화로 자리가 튄다).
  out.sort((a, b) {
    final bySort = a.sortOrder.compareTo(b.sortOrder);
    if (bySort != 0) return bySort;
    final byCreated = b.createdAt.compareTo(a.createdAt);
    if (byCreated != 0) return byCreated;
    return a.id.compareTo(b.id);
  });
  return out;
}

/// 캘린더 엔트리 (로컬 Todo + 미래 반복 고스트) — 보이는 달 범위 기준.
///
/// base [allTodosProvider] 는 건드리지 않고 파생 [Provider] 에서 필터만 얹는다.
/// (StreamProvider 를 직접 손대면 보관 집합·범위 변화마다 재구독이 나서 테스트가
/// 정착하지 못한다 — `today_providers.dart` 의 확립된 관용구.)
final calendarEntriesProvider = Provider.family
    .autoDispose<AsyncValue<List<CalendarEntry>>, CalendarRange>((ref, range) {
      // 자정을 넘기면 "오늘 이후" 경계가 바뀌므로 고스트를 다시 계산해야 한다.
      ref.watch(currentDayProvider);
      // 참고: 과거~오늘 회차의 실체화(recurrenceMaterializerProvider)는 화면이 watch
      // 한다 — HomeScreen 과 같은 규약. 여기서 걸면 이 provider 를 쓰는 모든 테스트가
      // DB 를 띄워야 해서, 순수 계산 검증이 무거워진다.
      final all = ref.watch(allTodosProvider);
      final archived = ref.watch(archivedCategoryIdsProvider);
      final now = ref.watch(nowProvider);

      return all.whenData(
        (todos) => buildCalendarEntries(
          all: todos,
          archivedIds: archived,
          range: range,
          now: now(),
        ),
      );
    });

/// Google 계정이 **실제로 연결돼 있는지** — OAuth 키가 있고(available) 사용자가 연결까지
/// 마쳤을 때만 true. 캘린더 화면의 Google 일정 오버레이는 이 값으로만 켜진다.
///
/// 예전엔 "키 있음"만 봤다 → 연결 전/해제 후에도 오버레이가 켜져 조회가 로그인 창을
/// 띄웠다 (UX 감사 B4).
final googleCalendarConnectedProvider = Provider<bool>(
  (ref) =>
      ref.watch(googleCalendarAvailableProvider) &&
      ref.watch(calendarSettingsProvider.select((s) => s.connected)),
);

/// 구글 이벤트를 함께 그릴지 (세션 내 토글).
///
/// 기본값은 Google 이 연결돼 있으면 on. 영속 저장은 하지 않는다 — 표시 여부는
/// "지금 뭘 보고 싶은가" 라서 기기 설정으로 굳힐 성질이 아니다.
class ShowGoogleEventsNotifier extends Notifier<bool> {
  @override
  bool build() => ref.watch(googleCalendarConnectedProvider);

  void toggle() => state = !state;
}

final showGoogleEventsProvider =
    NotifierProvider<ShowGoogleEventsNotifier, bool>(
      ShowGoogleEventsNotifier.new,
    );

/// 보이는 달 범위의 구글 이벤트 (읽기 전용).
///
/// `autoDispose` 를 쓰지 않는 이유: 달을 오갈 때마다 재조회하면 네트워크 왕복만큼
/// 이벤트가 깜빡인다. 한 세션에서 방문한 달 수만큼만 캐시가 쌓이므로 부담도 없다.
///
/// 조회 실패는 서비스가 빈 리스트로 삼키므로 여기서도 화면을 막지 않는다.
///
/// 표시 on/off 게이트는 여기가 아니라 [calendarBucketsProvider] 에 있다 — 그래야
/// 껐다 켜도 이미 받아둔 결과를 그대로 쓰고 재조회가 일어나지 않는다.
final googleEventsProvider =
    FutureProvider.family<List<GoogleEventEntry>, CalendarRange>((
      ref,
      range,
    ) async {
      if (!ref.watch(googleCalendarConnectedProvider)) return const [];
      final service = ref.watch(googleEventsServiceProvider);
      if (service == null) return const [];
      // timeMax 는 exclusive — 마지막 날이 잘리지 않게 하루 더 준다.
      final until = DateTime(
        range.end.year,
        range.end.month,
        range.end.day + 1,
      );
      return service.listRange(range.start, until);
    });

/// 보이는 달의 날짜별 버킷. 각 리스트는 `compareEntries` 순서로 정렬돼 있다.
///
/// 구글 이벤트는 비동기라 **로딩을 기다리지 않는다** — 로컬 항목이 먼저 그려지고
/// 이벤트가 도착하면 그때 합쳐진다. 구글이 느리다고 내 할 일이 안 보이면 안 된다.
final calendarBucketsProvider = Provider.family
    .autoDispose<AsyncValue<Map<DateTime, List<CalendarEntry>>>, CalendarRange>(
      (ref, range) {
        final entries = ref.watch(calendarEntriesProvider(range));
        // 토글이 꺼져 있으면 googleEventsProvider 를 아예 watch 하지 않는다 →
        // 조회 자체가 일어나지 않는다.
        final google = ref.watch(showGoogleEventsProvider)
            ? ref.watch(googleEventsProvider(range)).asData?.value ??
                  const <GoogleEventEntry>[]
            : const <GoogleEventEntry>[];
        return entries.whenData(
          (list) => bucketByDate(
            entries: mergeGoogleEntries(google, list),
            rangeStart: range.start,
            rangeEnd: range.end,
          ),
        );
      },
    );

/// 중복을 숨기기 전에 같은 일정·반복 회차의 지정색을 로컬 칩에 반영한다.
@visibleForTesting
List<CalendarEntry> mergeGoogleEntries(
  List<GoogleEventEntry> events,
  List<CalendarEntry> local,
) {
  if (events.isEmpty) return local;
  final byId = {for (final e in events) e.id: e.googleColor};
  final byDate = {
    for (final e in events)
      if (e.recurringEventId != null)
        (e.recurringEventId, e.startDate): e.googleColor,
  };
  CalendarEntry applyColor(CalendarEntry entry) {
    if (entry is RecurringGhostEntry) {
      final master = entry.master;
      final id = master.calendarEventId;
      if (id == null ||
          CalendarProvider.fromWire(master.calendarProvider) !=
              CalendarProvider.google) {
        return entry;
      }
      final color = byDate[(id, entry.startDate)] ?? byId[id];
      return color == null
          ? entry
          : RecurringGhostEntry(
              master: master,
              date: entry.startDate,
              googleColor: color,
            );
    }
    if (entry is! TodoEntry || entry.isPinnedToday) return entry;
    final id = entry.todo.calendarEventId ?? entry.seriesEventId;
    if (id == null ||
        CalendarProvider.fromWire(entry.todo.calendarProvider) !=
            CalendarProvider.google) {
      return entry;
    }
    final color = byId[id] ?? byDate[(id, entry.startDate)];
    return color == null
        ? entry
        : TodoEntry(
            entry.todo,
            googleColor: color,
            seriesEventId: entry.seriesEventId,
          );
  }

  return [...local.map(applyColor), ...hideLinkedGoogleEvents(events, local)];
}

/// 구글 오버레이에서 **이미 할 일로 보이는 일정**을 뺀다 — 같은 일이 카테고리 색 칩과
/// 회색 구글 칩으로 두 번 보이던 문제(2026-09-25 대표님 제보).
///
/// 할 일에 연결된 일정(앱에서 등록했거나 캘린더에서 가져온 것)은 `calendarEventId` 로 안다.
/// - 같은 id 의 일정 → 숨김.
/// - 반복 일정의 회차(`recurringEventId`) → 앱 반복(마스터·회차)에 연결된 원본이면 모든
///   회차를 숨긴다(앱이 고스트로 미래 회차를 그린다). 단발 할 일이 원본에 연결된 경우
///   (예: 매년 생일을 한 번 가져옴)는 **그 날짜 회차만** 숨긴다 — 다른 해는 그대로 보인다.
@visibleForTesting
List<GoogleEventEntry> hideLinkedGoogleEvents(
  List<GoogleEventEntry> events,
  List<CalendarEntry> local,
) {
  if (events.isEmpty) return events;
  final linked = <String>{};
  final series = <String>{};
  final singleDates = <String, Set<DateTime>>{};
  for (final e in local) {
    switch (e) {
      // 오늘 칸 복제본의 날짜는 일정 날짜가 아니다 — 여기 넣으면 오늘 회차를 잘못 숨긴다.
      case TodoEntry(isPinnedToday: true):
        continue;
      case TodoEntry(:final todo):
        if (CalendarProvider.fromWire(todo.calendarProvider) !=
            CalendarProvider.google) {
          continue;
        }
        final id = todo.calendarEventId ?? e.seriesEventId;
        if (id == null) continue;
        linked.add(id);
        if (todo.seriesId != null) {
          series.add(id);
        } else {
          (singleDates[id] ??= {}).add(e.startDate);
        }
      case RecurringGhostEntry(:final master):
        if (CalendarProvider.fromWire(master.calendarProvider) !=
            CalendarProvider.google) {
          continue;
        }
        final id = master.calendarEventId;
        if (id != null) series.add(id);
      default:
        break;
    }
  }
  if (linked.isEmpty && series.isEmpty) return events;
  return [
    for (final g in events)
      if (!linked.contains(g.id) &&
          !series.contains(g.id) &&
          !(g.recurringEventId != null &&
              (series.contains(g.recurringEventId) ||
                  (singleDates[g.recurringEventId]?.contains(g.startDate) ??
                      false))))
        g,
  ];
}

/// "날짜 없음" 서랍 목록.
final calendarUndatedTodosProvider = Provider<AsyncValue<List<Todo>>>((ref) {
  final all = ref.watch(allTodosProvider);
  final archived = ref.watch(archivedCategoryIdsProvider);
  return all.whenData(
    (todos) => buildUndatedTodos(all: todos, archivedIds: archived),
  );
});

/// 캘린더 화면에서 지금 선택된 날짜 — ⌘N·새 할 일 버튼이 캘린더 화면에서 눌렸을 때
/// 그 날짜를 기본값으로 넣으려고 셸이 읽는다.
///
/// 반응형 상태가 아니라 단순 보관함이다: 셸은 누르는 순간에만 읽고, 화면은 선택이
/// 바뀔 때 쓴다. provider 상태로 두면 화면 initState/dispose 에서 쓸 수 없다
/// (위젯 build 중 provider 변경 금지).
class CalendarSelectionHolder {
  DateTime? selectedDay;
}

final calendarSelectionProvider = Provider<CalendarSelectionHolder>(
  (ref) => CalendarSelectionHolder(),
);

/// 캘린더 화면 보기 상태 저장 키 ([persistedIdSetProvider]) — 접힘 플래그 모음 / 패널 폭.
const String calendarPrefsKey = 'calendar.flags';
const String calendarPanelWidthKey = 'calendar.panelWidth';
