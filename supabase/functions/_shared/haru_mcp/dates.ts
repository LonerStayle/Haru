// 로컬 타임존 ↔ UTC 변환 + '오늘' 판정. 런타임 중립 (Intl 만 사용, Deno.* 금지).
//
// '오늘' 규칙은 앱의 단일 출처를 그대로 옮긴 것이다:
//   - lib/src/domain/policies/visibility_policy.dart  (VisibilityPolicy.isVisibleToday)
//   - lib/src/domain/policies/carryover_policy.dart   (CarryoverPolicy.shouldCarryOverToday)
//   - lib/src/features/home/today_providers.dart      (visibleTodayTodos: 보관 카테고리 제외,
//                                                      dedupedToday: 같은 반복 미체크 1건만)
// 판정은 due_at(시작 앵커) 하나만 본다 — 기간(end_at)은 '오늘' 판정에 쓰지 않는다 (앱과 동일).

import { HaruError } from "./errors.ts";

export const DEFAULT_TIME_ZONE = "Asia/Seoul";

/** 판정에 필요한 최소 필드 (TodoRow 의 부분집합). */
export interface VisibilityFields {
  type: string;
  is_series_master: boolean;
  due_at: string | null;
  done_at: string | null;
}

interface LocalParts {
  y: number;
  m: number;
  d: number;
  hh: number;
  mm: number;
  ss: number;
}

const fmtCache = new Map<string, Intl.DateTimeFormat>();

function formatter(tz: string): Intl.DateTimeFormat {
  let f = fmtCache.get(tz);
  if (!f) {
    try {
      f = new Intl.DateTimeFormat("en-US", {
        timeZone: tz,
        hourCycle: "h23",
        year: "numeric",
        month: "2-digit",
        day: "2-digit",
        hour: "2-digit",
        minute: "2-digit",
        second: "2-digit",
      });
    } catch {
      throw new HaruError(`알 수 없는 타임존입니다: ${tz}`);
    }
    fmtCache.set(tz, f);
  }
  return f;
}

/** 타임존 이름 검증 (잘못되면 HaruError). */
export function assertTimeZone(tz: string): string {
  formatter(tz);
  return tz;
}

function localParts(date: Date, tz: string): LocalParts {
  const parts = formatter(tz).formatToParts(date);
  const get = (t: string) => Number(parts.find((p) => p.type === t)?.value);
  return {
    y: get("year"),
    m: get("month"),
    d: get("day"),
    hh: get("hour") % 24,
    mm: get("minute"),
    ss: get("second"),
  };
}

/** date 시점의 tz 오프셋(ms). 로컬 = UTC + offset. */
function offsetMs(date: Date, tz: string): number {
  const p = localParts(date, tz);
  const asUtc = Date.UTC(p.y, p.m - 1, p.d, p.hh, p.mm, p.ss);
  return asUtc - Math.floor(date.getTime() / 1000) * 1000;
}

/** 로컬 벽시계 (y-m-d hh:mm, tz) → UTC 시점. DST 경계는 2회 보정으로 처리. */
export function zonedToUtc(
  y: number,
  m: number,
  d: number,
  hh: number,
  mm: number,
  tz: string,
): Date {
  const guess = Date.UTC(y, m - 1, d, hh, mm);
  const off1 = offsetMs(new Date(guess), tz);
  let t = guess - off1;
  const off2 = offsetMs(new Date(t), tz);
  if (off2 !== off1) t = guess - off2;
  return new Date(t);
}

const pad = (n: number) => String(n).padStart(2, "0");

/** UTC 시점 → 로컬 'YYYY-MM-DD'. */
export function localYmd(date: Date | string, tz: string): string {
  const p = localParts(typeof date === "string" ? new Date(date) : date, tz);
  return `${p.y}-${pad(p.m)}-${pad(p.d)}`;
}

/** UTC 시점 → 로컬 'HH:mm'. */
export function localHm(date: Date | string, tz: string): string {
  const p = localParts(typeof date === "string" ? new Date(date) : date, tz);
  return `${pad(p.hh)}:${pad(p.mm)}`;
}

function splitYmd(ymd: string): [number, number, number] {
  const [y, m, d] = ymd.split("-").map(Number);
  return [y, m, d];
}

/** 'YYYY-MM-DD' 로컬 날짜의 자정(00:00) → UTC 시점. 종일 항목의 due_at. */
export function localMidnightUtc(ymd: string, tz: string): Date {
  const [y, m, d] = splitYmd(ymd);
  return zonedToUtc(y, m, d, 0, 0, tz);
}

/** now 가 속한 로컬 날짜의 자정 → UTC 시점 (앱의 `DateTime(now.y, now.m, now.d)`). */
export function startOfLocalDay(now: Date, tz: string): Date {
  return localMidnightUtc(localYmd(now, tz), tz);
}

/** 달력 날짜 산술 (타임존 무관). */
export function addDaysYmd(ymd: string, n: number): string {
  const [y, m, d] = splitYmd(ymd);
  const t = new Date(Date.UTC(y, m - 1, d + n));
  return `${t.getUTCFullYear()}-${pad(t.getUTCMonth() + 1)}-${pad(t.getUTCDate())}`;
}

/** 두 날짜의 일수 차 (b - a). */
export function diffDaysYmd(a: string, b: string): number {
  const [ay, am, ad] = splitYmd(a);
  const [by, bm, bd] = splitYmd(b);
  return Math.round((Date.UTC(by, bm - 1, bd) - Date.UTC(ay, am - 1, ad)) / 86400000);
}

const YMD_RE = /^(\d{4})-(\d{2})-(\d{2})$/;
const HM_RE = /^(\d{1,2}):(\d{2})$/;

/** 날짜 입력 → 'YYYY-MM-DD'. `today`/`tomorrow`(오늘/내일/모레) 허용. */
export function parseDateInput(input: string, now: Date, tz: string): string {
  const s = input.trim().toLowerCase();
  const today = localYmd(now, tz);
  if (s === "today" || s === "오늘") return today;
  if (s === "tomorrow" || s === "내일") return addDaysYmd(today, 1);
  if (s === "모레") return addDaysYmd(today, 2);
  const m = YMD_RE.exec(s);
  if (!m) {
    throw new HaruError(
      `날짜 형식이 올바르지 않습니다: "${input}". YYYY-MM-DD 또는 today/tomorrow 로 주십시오.`,
    );
  }
  const [y, mo, d] = [Number(m[1]), Number(m[2]), Number(m[3])];
  const check = new Date(Date.UTC(y, mo - 1, d));
  if (check.getUTCFullYear() !== y || check.getUTCMonth() !== mo - 1 || check.getUTCDate() !== d) {
    throw new HaruError(`존재하지 않는 날짜입니다: "${input}".`);
  }
  return `${m[1]}-${m[2]}-${m[3]}`;
}

/** 시각 입력 'HH:mm' → [h, m]. */
export function parseTimeInput(input: string): [number, number] {
  const m = HM_RE.exec(input.trim());
  const h = m ? Number(m[1]) : NaN;
  const mi = m ? Number(m[2]) : NaN;
  if (!m || h > 23 || mi > 59) {
    throw new HaruError(`시각 형식이 올바르지 않습니다: "${input}". HH:mm (예: 09:30) 으로 주십시오.`);
  }
  return [h, mi];
}

// ── 날짜 모드 ↔ 컬럼 ──────────────────────────────────────────────────────

/** 도구 입력의 날짜 필드 (null = 그 부분을 비움). */
export interface ScheduleInput {
  date?: string | null;
  time?: string | null;
  end_date?: string | null;
  end_time?: string | null;
  deadline?: boolean | null;
}

/** DB 날짜 컬럼 4종. */
export interface ScheduleColumns {
  due_at: string | null;
  end_at: string | null;
  is_all_day: boolean;
  time_anchor: "start" | "end";
}

export const NO_SCHEDULE: ScheduleColumns = {
  due_at: null,
  end_at: null,
  is_all_day: false,
  time_anchor: "start",
};

function at(ymd: string, hm: string, tz: string): Date {
  const [y, m, d] = splitYmd(ymd);
  const [hh, mm] = parseTimeInput(hm);
  return zonedToUtc(y, m, d, hh, mm, tz);
}

/**
 * 도구 입력 → DB 컬럼. 앱 add_todo_sheet `_serializeDate` 와 같은 조합을 만든다.
 *  - 없음: due_at null
 *  - 종일: due_at = 로컬 자정의 UTC, is_all_day=true, end_at null
 *  - 시작시각 / 마감시각(deadline): time_anchor 'start' / 'end'
 *  - 기간: due_at=시작, end_at=끝 (종일 기간은 양끝 로컬 자정, 끝 날짜 포함), is_all_day=시각 없음 여부
 */
export function buildSchedule(input: ScheduleInput, now: Date, tz: string): ScheduleColumns {
  const { time, end_date, end_time, deadline } = input;
  if (input.date == null || input.date === "") {
    if (time || end_date || end_time || deadline) {
      throw new HaruError("time / end_date / end_time / deadline 은 date 와 함께 주십시오.");
    }
    return { ...NO_SCHEDULE };
  }
  const date = parseDateInput(input.date, now, tz);
  const isRange = !!end_date || !!end_time;

  if (!isRange) {
    if (!time) {
      if (deadline) throw new HaruError("마감(deadline)은 시각(time)이 있어야 합니다.");
      return {
        due_at: localMidnightUtc(date, tz).toISOString(),
        end_at: null,
        is_all_day: true,
        time_anchor: "start",
      };
    }
    return {
      due_at: at(date, time, tz).toISOString(),
      end_at: null,
      is_all_day: false,
      time_anchor: deadline ? "end" : "start",
    };
  }

  if (deadline) throw new HaruError("기간(end_date/end_time)과 마감(deadline)은 함께 쓸 수 없습니다.");
  const endDate = end_date ? parseDateInput(end_date, now, tz) : date;
  let start: Date;
  let end: Date;
  let allDay: boolean;
  if (!time && !end_time) {
    start = localMidnightUtc(date, tz);
    end = localMidnightUtc(endDate, tz);
    allDay = true;
  } else if (!time) {
    throw new HaruError("기간의 끝 시각(end_time)을 쓰려면 시작 시각(time)도 주십시오.");
  } else {
    start = at(date, time, tz);
    end = at(endDate, end_time ?? time, tz);
    allDay = false;
  }
  if (end.getTime() < start.getTime()) {
    throw new HaruError("기간의 끝이 시작보다 앞섭니다.");
  }
  return {
    due_at: start.toISOString(),
    end_at: end.toISOString(),
    is_all_day: allDay,
    time_anchor: "start",
  };
}

/** DB 컬럼 → 도구 입력 형태 (수정 시 일부만 덮어쓰기 위해). */
export function decomposeSchedule(c: ScheduleColumns, tz: string): ScheduleInput {
  if (!c.due_at) return {};
  const date = localYmd(c.due_at, tz);
  if (c.end_at) {
    const out: ScheduleInput = { date, end_date: localYmd(c.end_at, tz) };
    if (!c.is_all_day) {
      out.time = localHm(c.due_at, tz);
      out.end_time = localHm(c.end_at, tz);
    }
    return out;
  }
  if (c.is_all_day) return { date };
  return { date, time: localHm(c.due_at, tz), deadline: c.time_anchor === "end" };
}

/**
 * 기존 일정 + 부분 수정 → 새 컬럼. 입력에서 undefined 인 키는 유지, null 은 비움.
 * 기간 항목의 date 만 옮기면 end_date 도 같은 일수만큼 함께 옮긴다.
 */
export function mergeSchedule(
  current: ScheduleColumns,
  patch: ScheduleInput & { clear_date?: boolean },
  now: Date,
  tz: string,
): ScheduleColumns {
  if (patch.clear_date) return { ...NO_SCHEDULE };
  const base = decomposeSchedule(current, tz);
  const merged: ScheduleInput = { ...base };
  for (const k of ["date", "time", "end_date", "end_time", "deadline"] as const) {
    if (patch[k] !== undefined) (merged as Record<string, unknown>)[k] = patch[k];
  }
  // time: null = 종일로. 시각에 딸린 속성(마감 표시·끝 시각)은 이어받지 않는다 — 직접 준 값만 쓴다.
  // (기간이면 end_date 는 남아 종일 기간이 된다.)
  if (patch.time === null) {
    if (patch.deadline === undefined) delete merged.deadline;
    if (patch.end_time === undefined) delete merged.end_time;
  }
  if (
    patch.date != null && patch.end_date === undefined && base.date && base.end_date
  ) {
    const newDate = parseDateInput(patch.date, now, tz);
    merged.end_date = addDaysYmd(base.end_date, diffDaysYmd(base.date, newDate));
  }
  return buildSchedule(merged, now, tz);
}

// ── '오늘' 판정 (앱 정책 이식) ────────────────────────────────────────────

const isDone = (t: VisibilityFields) => t.type === "task" && t.done_at != null;

/** VisibilityPolicy.isVisibleToday 와 동일. */
export function isVisibleToday(t: VisibilityFields, now: Date, tz: string): boolean {
  if (t.type === "note") return false;
  if (t.is_series_master) return false;
  if (t.due_at == null) return false;
  const today0 = startOfLocalDay(now, tz).getTime();
  const tomorrow0 = localMidnightUtc(addDaysYmd(localYmd(now, tz), 1), tz).getTime();
  if (isDone(t)) {
    // 체크한 그 날까지만 노출.
    return new Date(t.done_at!).getTime() >= today0;
  }
  // 미체크: 내일 자정 이전(= 오늘 또는 그 이전 → 이월) 이면 노출.
  return new Date(t.due_at).getTime() < tomorrow0;
}

/** CarryoverPolicy.shouldCarryOverToday 와 동일. */
export function shouldCarryOverToday(t: VisibilityFields, now: Date, tz: string): boolean {
  if (t.type === "note") return false;
  if (t.is_series_master) return false;
  if (isDone(t)) return false;
  if (t.due_at == null) return false;
  return new Date(t.due_at).getTime() < startOfLocalDay(now, tz).getTime();
}

/** 사람이 읽을 로컬 날짜 표기. */
export function formatSchedule(c: ScheduleColumns, tz: string): string {
  if (!c.due_at) return "";
  const d = localYmd(c.due_at, tz);
  if (c.end_at) {
    const e = localYmd(c.end_at, tz);
    if (c.is_all_day) return `${d} ~ ${e}`;
    const sameDay = d === e;
    return `${d} ${localHm(c.due_at, tz)} ~ ${sameDay ? "" : e + " "}${localHm(c.end_at, tz)}`;
  }
  if (c.is_all_day) return `${d} 종일`;
  return `${d} ${localHm(c.due_at, tz)}${c.time_anchor === "end" ? " 마감" : ""}`;
}
