import { assert, assertEquals, assertFalse, assertThrows } from "./test_deps.ts";
import {
  buildSchedule,
  formatSchedule,
  isVisibleToday,
  localMidnightUtc,
  localYmd,
  mergeSchedule,
  parseDateInput,
  shouldCarryOverToday,
  startOfLocalDay,
  type VisibilityFields,
} from "./dates.ts";
import { HaruError } from "./errors.ts";

const SEOUL = "Asia/Seoul";
// 서울 2026-11-30(월) 12:00
const NOW = new Date("2026-11-30T03:00:00.000Z");

function v(extra: Partial<VisibilityFields>): VisibilityFields {
  return { type: "task", is_series_master: false, due_at: null, done_at: null, ...extra };
}

Deno.test("종일 날짜 → 로컬 자정의 UTC", () => {
  const s = buildSchedule({ date: "2026-12-01" }, NOW, SEOUL);
  assertEquals(s, {
    due_at: "2026-11-30T15:00:00.000Z",
    end_at: null,
    is_all_day: true,
    time_anchor: "start",
  });
});

Deno.test("today / tomorrow 는 로컬 기준", () => {
  // 서울은 이미 12/1 00:30 인데 UTC 는 11/30
  const lateNow = new Date("2026-11-30T15:30:00.000Z");
  assertEquals(parseDateInput("today", lateNow, SEOUL), "2026-12-01");
  assertEquals(parseDateInput("tomorrow", lateNow, SEOUL), "2026-12-02");
  assertEquals(parseDateInput("내일", NOW, SEOUL), "2026-12-01");
  assertThrows(() => parseDateInput("2026-02-30", NOW, SEOUL), HaruError);
  assertThrows(() => parseDateInput("12/1", NOW, SEOUL), HaruError);
});

Deno.test("시작 시각 / 마감(deadline) 앵커", () => {
  const start = buildSchedule({ date: "2026-12-01", time: "15:00" }, NOW, SEOUL);
  assertEquals(start.due_at, "2026-12-01T06:00:00.000Z");
  assertEquals(start.time_anchor, "start");
  assertFalse(start.is_all_day);
  const dl = buildSchedule({ date: "2026-12-01", time: "18:30", deadline: true }, NOW, SEOUL);
  assertEquals(dl.due_at, "2026-12-01T09:30:00.000Z");
  assertEquals(dl.time_anchor, "end");
  assertEquals(dl.end_at, null);
  assertThrows(() => buildSchedule({ date: "2026-12-01", deadline: true }, NOW, SEOUL), HaruError);
  assertThrows(
    () => buildSchedule({ date: "2026-12-01", time: "10:00", end_time: "11:00", deadline: true }, NOW, SEOUL),
    HaruError,
  );
});

Deno.test("기간 — 종일 기간은 양끝 로컬 자정, 시각 기간은 시각", () => {
  const allDay = buildSchedule({ date: "2026-12-01", end_date: "2026-12-03" }, NOW, SEOUL);
  assertEquals(allDay.due_at, "2026-11-30T15:00:00.000Z");
  assertEquals(allDay.end_at, "2026-12-02T15:00:00.000Z");
  assert(allDay.is_all_day);
  const timed = buildSchedule({ date: "2026-12-01", time: "10:00", end_time: "11:30" }, NOW, SEOUL);
  assertEquals(timed.due_at, "2026-12-01T01:00:00.000Z");
  assertEquals(timed.end_at, "2026-12-01T02:30:00.000Z");
  assertFalse(timed.is_all_day);
  assertThrows(() => buildSchedule({ date: "2026-12-03", end_date: "2026-12-01" }, NOW, SEOUL), HaruError);
  assertThrows(() => buildSchedule({ date: "2026-12-01", end_time: "11:00" }, NOW, SEOUL), HaruError);
  assertThrows(() => buildSchedule({ time: "11:00" }, NOW, SEOUL), HaruError);
  assertEquals(buildSchedule({}, NOW, SEOUL).due_at, null);
});

Deno.test("타임존 설정 가능 (DST 포함)", () => {
  const ny = "America/New_York";
  assertEquals(localMidnightUtc("2026-07-01", ny).toISOString(), "2026-07-01T04:00:00.000Z");
  assertEquals(localMidnightUtc("2026-01-15", ny).toISOString(), "2026-01-15T05:00:00.000Z");
  // DST 시작일 자정(EST) 과 그날 오후(EDT)
  assertEquals(localMidnightUtc("2026-03-08", ny).toISOString(), "2026-03-08T05:00:00.000Z");
  assertEquals(
    buildSchedule({ date: "2026-03-08", time: "15:00" }, NOW, ny).due_at,
    "2026-03-08T19:00:00.000Z",
  );
  assertThrows(() => buildSchedule({ date: "2026-03-08" }, NOW, "Mars/Base"), HaruError);
});

Deno.test("오늘 판정 = 앱 VisibilityPolicy / CarryoverPolicy", () => {
  const yesterday = v({ due_at: "2026-11-28T15:00:00.000Z" }); // 11/29 종일
  const today = v({ due_at: "2026-11-29T15:00:00.000Z" }); // 11/30 종일
  const todayLate = v({ due_at: "2026-11-30T14:59:00.000Z" }); // 11/30 23:59
  const tomorrow = v({ due_at: "2026-11-30T15:00:00.000Z" }); // 12/1 00:00
  assert(isVisibleToday(yesterday, NOW, SEOUL));
  assert(shouldCarryOverToday(yesterday, NOW, SEOUL));
  assert(isVisibleToday(today, NOW, SEOUL));
  assertFalse(shouldCarryOverToday(today, NOW, SEOUL));
  assert(isVisibleToday(todayLate, NOW, SEOUL));
  assertFalse(isVisibleToday(tomorrow, NOW, SEOUL));
  // 날짜 없음 / 메모 / 반복 마스터는 제외
  assertFalse(isVisibleToday(v({}), NOW, SEOUL));
  assertFalse(isVisibleToday(v({ type: "note", due_at: today.due_at }), NOW, SEOUL));
  assertFalse(isVisibleToday(v({ is_series_master: true, due_at: yesterday.due_at }), NOW, SEOUL));
  assertFalse(shouldCarryOverToday(v({ type: "note", due_at: yesterday.due_at }), NOW, SEOUL));
});

Deno.test("완료 항목 — 체크한 당일(로컬)까지만, 날짜 무관", () => {
  const doneToday = v({ due_at: "2026-11-20T15:00:00.000Z", done_at: "2026-11-29T15:30:00.000Z" }); // 11/30 00:30
  const doneYesterday = v({ due_at: "2026-11-29T15:00:00.000Z", done_at: "2026-11-29T14:59:00.000Z" }); // 11/29 23:59
  const doneFutureDue = v({ due_at: "2026-12-05T15:00:00.000Z", done_at: "2026-11-30T01:00:00.000Z" });
  assert(isVisibleToday(doneToday, NOW, SEOUL));
  assertFalse(shouldCarryOverToday(doneToday, NOW, SEOUL));
  assertFalse(isVisibleToday(doneYesterday, NOW, SEOUL));
  // 앱 규칙: 체크됐으면 doneAt 만 본다 (미래 날짜여도 오늘 체크했으면 보임)
  assert(isVisibleToday(doneFutureDue, NOW, SEOUL));
  // 완료라도 날짜가 없으면 오늘 대상 아님
  assertFalse(isVisibleToday(v({ done_at: "2026-11-30T01:00:00.000Z" }), NOW, SEOUL));
});

Deno.test("기간 항목은 시작(due_at)만으로 판정 — end_at 무시 (앱과 동일)", () => {
  const startedYesterday = v({ due_at: "2026-11-28T15:00:00.000Z" }); // end_at 이 내일이어도
  assert(isVisibleToday(startedYesterday, NOW, SEOUL));
  assert(shouldCarryOverToday(startedYesterday, NOW, SEOUL));
  const startsTomorrow = v({ due_at: "2026-11-30T15:00:00.000Z" });
  assertFalse(isVisibleToday(startsTomorrow, NOW, SEOUL));
});

Deno.test("자정 경계 — 로컬 날짜 기준", () => {
  const after = new Date("2026-11-30T15:00:00.000Z"); // 서울 12/1 00:00
  assertEquals(localYmd(after, SEOUL), "2026-12-01");
  assertEquals(startOfLocalDay(after, SEOUL).toISOString(), "2026-11-30T15:00:00.000Z");
  const due1130 = v({ due_at: "2026-11-29T15:00:00.000Z" });
  assert(shouldCarryOverToday(due1130, after, SEOUL));
  const doneLastNight = v({ due_at: "2026-11-29T15:00:00.000Z", done_at: "2026-11-30T14:00:00.000Z" });
  assertFalse(isVisibleToday(doneLastNight, after, SEOUL));
});

Deno.test("mergeSchedule — 일부만 바꾸기", () => {
  const cur = buildSchedule({ date: "2026-12-01", time: "09:00" }, NOW, SEOUL);
  const timeOnly = mergeSchedule(cur, { time: "15:00" }, NOW, SEOUL);
  assertEquals(timeOnly.due_at, "2026-12-01T06:00:00.000Z");
  const toAllDay = mergeSchedule(cur, { time: null }, NOW, SEOUL);
  assert(toAllDay.is_all_day);
  assertEquals(toAllDay.due_at, "2026-11-30T15:00:00.000Z");
  const toDeadline = mergeSchedule(cur, { deadline: true }, NOW, SEOUL);
  assertEquals(toDeadline.time_anchor, "end");
  const range = buildSchedule({ date: "2026-12-01", end_date: "2026-12-03" }, NOW, SEOUL);
  const shifted = mergeSchedule(range, { date: "2026-12-10" }, NOW, SEOUL);
  assertEquals(localYmd(shifted.end_at!, SEOUL), "2026-12-12");
  assertEquals(mergeSchedule(cur, { clear_date: true }, NOW, SEOUL).due_at, null);
  assertEquals(formatSchedule(toDeadline, SEOUL), "2026-12-01 09:00 마감");
  assertEquals(formatSchedule(range, SEOUL), "2026-12-01 ~ 2026-12-03");
});

Deno.test("mergeSchedule — time: null 은 마감·기간 시각에서도 종일로", () => {
  const deadline = buildSchedule({ date: "2026-12-01", time: "18:00", deadline: true }, NOW, SEOUL);
  const a = mergeSchedule(deadline, { time: null }, NOW, SEOUL);
  assert(a.is_all_day);
  assertEquals(a.time_anchor, "start");
  assertEquals(a.end_at, null);
  assertEquals(a.due_at, "2026-11-30T15:00:00.000Z");

  const timedRange = buildSchedule({ date: "2026-12-01", time: "10:00", end_time: "12:00" }, NOW, SEOUL);
  const b = mergeSchedule(timedRange, { time: null }, NOW, SEOUL);
  assert(b.is_all_day);
  assertEquals(formatSchedule(b, SEOUL), "2026-12-01 ~ 2026-12-01");

  const multiDay = buildSchedule(
    { date: "2026-12-01", time: "10:00", end_date: "2026-12-03", end_time: "12:00" },
    NOW,
    SEOUL,
  );
  assertEquals(formatSchedule(mergeSchedule(multiDay, { time: null }, NOW, SEOUL), SEOUL), "2026-12-01 ~ 2026-12-03");

  // 직접 준 값은 존중 — time 없이 deadline 을 주면 여전히 오류.
  assertThrows(() => mergeSchedule(deadline, { time: null, deadline: true }, NOW, SEOUL), HaruError);
});
