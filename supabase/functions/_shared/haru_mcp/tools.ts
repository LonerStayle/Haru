// MCP 도구 6종 등록. 런타임 중립 — 저장소·타임존·시계는 인자로 받는다.

import { type CallToolResult, type McpServer, z } from "./deps.ts";
import {
  addDaysYmd,
  assertTimeZone,
  buildSchedule,
  DEFAULT_TIME_ZONE,
  formatSchedule,
  isVisibleToday,
  localMidnightUtc,
  localYmd,
  mergeSchedule,
  type ScheduleColumns,
  type ScheduleInput,
  shouldCarryOverToday,
} from "./dates.ts";
import { HaruError } from "./errors.ts";
import {
  type CategoryRow,
  compareAppOrder,
  type GroupRow,
  type HaruStore,
  resolveTodoId,
  shortId,
  statusOf,
  type TodoChanges,
  type TodoRow,
  type TodoStatus,
} from "./store.ts";

export interface HaruToolOptions {
  /** 로컬 타임존 (기본 Asia/Seoul). */
  timeZone?: string;
  /** 테스트용 시계. */
  now?: () => Date;
}

const STATUS_MARK: Record<TodoStatus, string> = { todo: "□", in_progress: "△", done: "◯" };
const STATUS_LABEL: Record<TodoStatus, string> = { todo: "미완료", in_progress: "진행중", done: "완료" };

/** 캘린더 일정에 영향을 주는 컬럼. */
const CALENDAR_FIELDS = ["title", "description", "type", "due_at", "end_at", "is_all_day", "time_anchor"];
/**
 * 앱은 원격(=MCP) 변경을 캘린더 데코레이터를 거치지 않고 로컬에 바로 적용한다
 * (supabase_realtime_sync.dart localApply: LocalTodoRepository). 그래서 연결된 일정은 따라오지 않는다.
 */
const CALENDAR_NOT_SYNCED =
  "\n주의: 구글 캘린더에 연결된 항목입니다. 여기서 바꾼 내용은 캘린더 일정에 반영되지 않습니다 " +
  "(앱도 외부 변경은 캘린더로 보내지 않음). 일정을 맞추려면 앱에서 이 할 일을 수정하거나 구글 캘린더에서 직접 고쳐 주십시오.";

function ok(text: string): CallToolResult {
  return { content: [{ type: "text", text }] };
}

function fail(text: string): CallToolResult {
  return { content: [{ type: "text", text }], isError: true };
}

/** 핸들러 감싸기 — 어떤 예외도 프로세스를 죽이지 않고 isError 결과가 된다. */
function guard<A>(fn: (args: A) => Promise<CallToolResult>) {
  return async (args: A): Promise<CallToolResult> => {
    try {
      return await fn(args);
    } catch (e) {
      if (e instanceof HaruError) return fail(e.message);
      const msg = e instanceof Error ? e.message : String(e);
      return fail(`처리 중 예기치 못한 오류가 났습니다: ${msg}`);
    }
  };
}

// ── 카테고리 조회 ─────────────────────────────────────────────────────────

const norm = (s: string) => s.replace(/\s+/g, "").toLowerCase();

/** 카테고리 id 또는 이름 → row. 정확 id → 정확 이름 → 공백무시 이름 → 고유 부분일치. */
export function resolveCategory(input: string, cats: CategoryRow[]): CategoryRow {
  const q = input.trim();
  const byId = cats.find((c) => c.id === q);
  if (byId) return byId;
  const exact = cats.filter((c) => c.label === q);
  const pick = (list: CategoryRow[]) => list.find((c) => !c.archived) ?? list[0];
  if (exact.length) return pick(exact);
  const loose = cats.filter((c) => norm(c.label) === norm(q));
  if (loose.length) return pick(loose);
  const partial = cats.filter((c) => norm(c.label).includes(norm(q)) && norm(q).length > 0);
  const activePartial = partial.filter((c) => !c.archived);
  if (activePartial.length === 1) return activePartial[0];
  if (activePartial.length === 0 && partial.length === 1) return partial[0];
  const candidates = (partial.length > 1 ? partial : cats)
    .map((c) => `- ${c.label} (id: ${c.id})${c.archived ? " [보관]" : ""}`)
    .join("\n");
  const head = partial.length > 1
    ? `카테고리 "${input}" 가 여러 개와 겹칩니다. 하나를 골라 주십시오:`
    : `카테고리 "${input}" 를 찾지 못했습니다. 다음 중에서 골라 주십시오:`;
  throw new HaruError(`${head}\n${candidates}`);
}

function archivedCategoryIds(cats: CategoryRow[], groups: GroupRow[]): Set<string> {
  const archivedGroups = new Set(groups.filter((g) => g.archived).map((g) => g.id));
  return new Set(
    cats.filter((c) => c.archived || (c.group_id != null && archivedGroups.has(c.group_id))).map((c) => c.id),
  );
}

// ── 출력 ─────────────────────────────────────────────────────────────────

interface LineCtx {
  tz: string;
  now: Date;
  catLabel: Map<string, string>;
  childCount: Map<string, number>;
  hiddenBySeries?: Map<string, number>;
}

function schedOf(t: TodoRow): ScheduleColumns {
  return {
    due_at: t.due_at,
    end_at: t.end_at,
    is_all_day: !!t.is_all_day,
    time_anchor: t.time_anchor === "end" ? "end" : "start",
  };
}

function todoLine(t: TodoRow, ctx: LineCtx): string {
  const mark = t.type === "note" ? "메모" : STATUS_MARK[statusOf(t)];
  const parts = [`[${shortId(t.id)}] ${mark} ${t.title}`, ctx.catLabel.get(t.category) ?? t.category];
  const when = formatSchedule(schedOf(t), ctx.tz);
  if (when) parts.push(when + (shouldCarryOverToday(t, ctx.now, ctx.tz) ? " (이월)" : ""));
  const kids = ctx.childCount.get(t.id) ?? 0;
  if (kids > 0) parts.push(`하위 ${kids}`);
  if (t.parent_id) parts.push(`상위 ${shortId(t.parent_id)}`);
  if (t.done_at && t.type === "task") parts.push(`완료 ${localYmd(t.done_at, ctx.tz)}`);
  if (t.calendar_event_id) parts.push("캘린더연결");
  if (t.series_id) parts.push("반복(앱에서만 변경)");
  const hidden = t.series_id ? ctx.hiddenBySeries?.get(t.series_id) : undefined;
  if (hidden) parts.push(`같은 반복 외 ${hidden}건`);
  return parts.join(" · ");
}

function childCounts(all: TodoRow[]): Map<string, number> {
  const m = new Map<string, number>();
  for (const t of all) if (t.parent_id) m.set(t.parent_id, (m.get(t.parent_id) ?? 0) + 1);
  return m;
}

/** RecurrenceDedupPolicy.dedupe — 같은 반복의 미체크가 2건 이상이면 가장 이른 1건만. */
export function dedupeSeries(todays: TodoRow[]): { visible: TodoRow[]; hidden: Map<string, number> } {
  const undone = new Map<string, TodoRow[]>();
  for (const t of todays) {
    if (t.series_id && t.type === "task" && t.done_at == null) {
      const l = undone.get(t.series_id) ?? [];
      l.push(t);
      undone.set(t.series_id, l);
    }
  }
  const leader = new Map<string, string>();
  const hidden = new Map<string, number>();
  for (const [sid, list] of undone) {
    if (list.length < 2) continue;
    const sorted = [...list].sort((a, b) => {
      if (a.due_at && b.due_at) {
        const c = Date.parse(a.due_at) - Date.parse(b.due_at);
        if (c !== 0) return c;
      }
      return Date.parse(a.created_at) - Date.parse(b.created_at);
    });
    leader.set(sid, sorted[0].id);
    hidden.set(sid, sorted.length - 1);
  }
  const visible = todays.filter((t) => {
    const collapsed = t.series_id && t.type === "task" && t.done_at == null &&
      (undone.get(t.series_id)?.length ?? 0) >= 2;
    return !collapsed || leader.get(t.series_id!) === t.id;
  });
  return { visible, hidden };
}

// ── 스키마 ──────────────────────────────────────────────────────────────

const dateField = z.string().describe("날짜 YYYY-MM-DD, 또는 today / tomorrow");
const timeField = z.string().describe("시각 HH:mm (24시간, 로컬 시간)");

const itemShape = {
  title: z.string().min(1).describe("제목"),
  category: z.string().optional().describe("카테고리 id 또는 이름 (parent_id 가 있으면 생략 시 상위 카테고리 상속)"),
  date: dateField.optional().describe("날짜. 없으면 날짜 없는 할 일 (오늘 목록에 안 뜸). 날짜만 주면 종일"),
  time: timeField.optional().describe("시작 시각 (deadline=true 면 마감 시각)"),
  end_date: dateField.optional().describe("기간의 끝 날짜 (끝 날 포함)"),
  end_time: timeField.optional().describe("기간의 끝 시각"),
  deadline: z.boolean().optional().describe("true 면 time 을 마감 시각으로 표시"),
  description: z.string().optional().describe("상세 메모"),
  parent_id: z.string().optional().describe("상위 할 일 id (하위 항목으로 추가)"),
  type: z.enum(["task", "note"]).optional().describe("task(기본) 또는 note(체크 없는 메모)"),
};

type Args<S extends z.ZodRawShape> = z.infer<z.ZodObject<S>>;

const listTodosShape = {
  view: z.enum(["today", "upcoming", "all", "done"]).optional().describe("기본 today"),
  category: z.string().optional().describe("카테고리 id 또는 이름으로 거르기"),
  query: z.string().optional().describe("제목·설명 부분일치 검색"),
  include_done: z.boolean().optional().describe(
    "완료 항목 포함 (today 는 기본 true — 오늘 완료한 것만, 그 외 기본 false)",
  ),
  include_archived: z.boolean().optional().describe("보관된 카테고리의 할 일도 포함 (기본 false)"),
  days: z.number().int().min(1).max(60).optional().describe("upcoming 기간 일수 (기본 7)"),
  limit: z.number().int().min(1).max(500).optional().describe("최대 개수 (기본 50, done 은 20)"),
};

const addTodosShape = { items: z.array(z.object(itemShape)).min(1).max(50) };

const updateTodoShape = {
  id: z.string().describe("할 일 id (전체 또는 6자 이상 접두사)"),
  title: z.string().min(1).optional(),
  category: z.string().optional().describe("카테고리 id 또는 이름"),
  date: dateField.nullable().optional(),
  time: timeField.nullable().optional(),
  end_date: dateField.nullable().optional(),
  end_time: timeField.nullable().optional(),
  deadline: z.boolean().optional(),
  clear_date: z.boolean().optional().describe("true 면 날짜 없음으로"),
  description: z.string().nullable().optional().describe("상세 메모 (null 이면 비움)"),
  parent_id: z.string().nullable().optional().describe("상위 할 일 id (null 이면 최상위로)"),
  type: z.enum(["task", "note"]).optional(),
};

const setStatusShape = {
  ids: z.array(z.string()).min(1).max(100).describe("할 일 id 목록 (전체 또는 6자 이상 접두사)"),
  status: z.enum(["todo", "in_progress", "done"]),
};

const deleteTodosShape = {
  ids: z.array(z.string()).min(1).max(100).describe("할 일 id 목록 (전체 또는 6자 이상 접두사)"),
  force: z.boolean().optional().describe("캘린더 연결 항목도 지움 (기본 false)"),
};

// ── 등록 ────────────────────────────────────────────────────────────────

export function registerHaruTools(server: McpServer, store: HaruStore, opts: HaruToolOptions = {}): void {
  const tz = assertTimeZone(opts.timeZone ?? DEFAULT_TIME_ZONE);
  const clock = opts.now ?? (() => new Date());

  async function snapshot() {
    const [cats, groups, all] = await Promise.all([store.listCategories(), store.listGroups(), store.listTodos()]);
    const visibleAll = all.filter((t) => !t.is_series_master);
    return { cats, groups, all, visibleAll };
  }

  function ctxOf(cats: CategoryRow[], all: TodoRow[], now: Date): LineCtx {
    return { tz, now, catLabel: new Map(cats.map((c) => [c.id, c.label])), childCount: childCounts(all) };
  }

  // 1) list_categories
  server.registerTool(
    "list_categories",
    {
      title: "카테고리 목록",
      description: "하루의 카테고리 목록을 보여줍니다. id·이름·그룹·보관 여부·남은(미완료) 할 일 수.",
      inputSchema: {},
      annotations: { readOnlyHint: true },
    },
    guard<Record<string, never>>(async () => {
      const { cats, groups, visibleAll } = await snapshot();
      const groupLabel = new Map(groups.map((g) => [g.id, g]));
      const archived = archivedCategoryIds(cats, groups);
      const remaining = new Map<string, number>();
      for (const t of visibleAll) {
        if (t.type === "task" && t.done_at == null) remaining.set(t.category, (remaining.get(t.category) ?? 0) + 1);
      }
      if (cats.length === 0) return ok("카테고리가 없습니다.");
      const lines = cats.map((c) => {
        const g = c.group_id ? groupLabel.get(c.group_id) : undefined;
        const parts = [
          `${c.label} (id: ${c.id})`,
          `그룹: ${g ? g.label : "미분류"}`,
          `남은 ${remaining.get(c.id) ?? 0}`,
        ];
        if (archived.has(c.id)) parts.push("보관됨");
        return "- " + parts.join(" · ");
      });
      return ok(`카테고리 ${cats.length}개\n${lines.join("\n")}`);
    }),
  );

  // 2) list_todos
  server.registerTool(
    "list_todos",
    {
      title: "할 일 목록",
      description:
        "할 일을 조회합니다. view: today(앱의 오늘 화면과 같은 규칙 — 오늘 날짜 + 지난 미완료 이월 + 오늘 완료한 것) / " +
        "upcoming(내일부터 days일) / all(전체) / done(최근 완료). 상태 표시: □ 미완료, △ 진행중, ◯ 완료. " +
        "각 줄 맨 앞 [8자 id] 를 다른 도구의 id 로 쓸 수 있습니다. 보관 카테고리의 할 일은 기본 제외.",
      inputSchema: listTodosShape,
      annotations: { readOnlyHint: true },
    },
    guard<Args<typeof listTodosShape>>(async (args) => {
      const now = clock();
      const view = args.view ?? "today";
      const { cats, groups, all, visibleAll } = await snapshot();
      const archived = archivedCategoryIds(cats, groups);
      let rows = visibleAll;
      if (!args.include_archived) rows = rows.filter((t) => !archived.has(t.category));
      let catName: string | undefined;
      if (args.category) {
        const c = resolveCategory(args.category, cats);
        catName = c.label;
        rows = rows.filter((t) => t.category === c.id);
      }
      if (args.query) {
        const q = args.query.toLowerCase();
        rows = rows.filter((t) => t.title.toLowerCase().includes(q) || (t.description ?? "").toLowerCase().includes(q));
      }
      const ctx = ctxOf(cats, all, now);
      let title: string;
      if (view === "today") {
        rows = rows.filter((t) => isVisibleToday(t, now, tz)).sort(compareAppOrder);
        if (args.include_done === false) rows = rows.filter((t) => statusOf(t) !== "done");
        const d = dedupeSeries(rows);
        rows = d.visible;
        ctx.hiddenBySeries = d.hidden;
        title = `오늘 (${localYmd(now, tz)})`;
      } else if (view === "upcoming") {
        const days = args.days ?? 7;
        const today = localYmd(now, tz);
        const from = localMidnightUtc(addDaysYmd(today, 1), tz).getTime();
        const to = localMidnightUtc(addDaysYmd(today, 1 + days), tz).getTime();
        rows = rows.filter((t) => {
          if (t.type === "note" || !t.due_at) return false;
          const due = Date.parse(t.due_at);
          return due >= from && due < to && (args.include_done || statusOf(t) !== "done");
        }).sort((a, b) => Date.parse(a.due_at!) - Date.parse(b.due_at!) || compareAppOrder(a, b));
        title = `다가오는 ${days}일 (${addDaysYmd(today, 1)} ~ ${addDaysYmd(today, days)})`;
      } else if (view === "done") {
        rows = rows.filter((t) => statusOf(t) === "done")
          .sort((a, b) => Date.parse(b.done_at!) - Date.parse(a.done_at!));
        title = "최근 완료";
      } else {
        const catOrder = new Map(cats.map((c, i) => [c.id, i]));
        if (!args.include_done) rows = rows.filter((t) => statusOf(t) !== "done");
        rows = [...rows].sort((a, b) =>
          (catOrder.get(a.category) ?? 1e9) - (catOrder.get(b.category) ?? 1e9) || compareAppOrder(a, b)
        );
        title = "전체";
      }
      if (catName) title += ` · ${catName}`;
      const limit = args.limit ?? (view === "done" ? 20 : 50);
      const total = rows.length;
      const shown = rows.slice(0, limit);
      if (total === 0) return ok(`${title}: 할 일이 없습니다.`);
      const more = total > shown.length ? `\n… 외 ${total - shown.length}개 (limit 으로 더 보기)` : "";
      return ok(`${title} — ${total}개\n${shown.map((t) => todoLine(t, ctx)).join("\n")}${more}`);
    }),
  );

  // 3) add_todos
  server.registerTool(
    "add_todos",
    {
      title: "할 일 추가",
      description: "할 일을 추가합니다 (한 개도 items 배열로). 날짜만 주면 종일, time 을 주면 그 시각, " +
        "deadline=true 면 마감 시각, end_date/end_time 을 주면 기간. 새 항목은 같은 목록 맨 위에 들어갑니다. " +
        "여기서 추가한 날짜 있는 할 일은 구글 캘린더에 자동 등록되지 않습니다.",
      inputSchema: addTodosShape,
    },
    guard<Args<typeof addTodosShape>>(async ({ items }) => {
      const now = clock();
      const { cats, all } = await snapshot();
      const inputs = items.map((it, i) => {
        const label = items.length > 1 ? `${i + 1}번째 항목(${it.title}): ` : "";
        try {
          const parent = it.parent_id ? resolveTodoId(it.parent_id, all) : undefined;
          const category = it.category ? resolveCategory(it.category, cats).id : undefined;
          const schedule = buildSchedule(it, now, tz);
          return {
            title: it.title,
            category,
            parent_id: parent?.id ?? null,
            type: it.type,
            description: it.description ?? null,
            schedule,
          };
        } catch (e) {
          if (e instanceof HaruError) throw new HaruError(label + e.message);
          throw e;
        }
      });
      const added = await store.addTodos(inputs);
      const ctx = ctxOf(cats, [...all, ...added], now);
      const lines = added.map((t) => todoLine(t, ctx));
      return ok(
        `${added.length}개 추가했습니다.\n${lines.join("\n")}\n\n` +
          JSON.stringify({ ids: added.map((t) => t.id) }),
      );
    }),
  );

  // 4) update_todo
  server.registerTool(
    "update_todo",
    {
      title: "할 일 수정",
      description:
        "할 일 하나를 수정합니다. 준 필드만 바뀝니다. 날짜는 일부만 줘도 됩니다 (예: time 만 주면 같은 날 시각만 변경, " +
        "time: null 이면 종일로). clear_date=true 면 날짜를 지웁니다. category 를 바꾸면 하위 항목도 함께 옮겨집니다. " +
        "상태(완료 등)는 set_status 로 바꾸십시오. 구글 캘린더에 연결된 항목을 고쳐도 캘린더 일정은 바뀌지 않습니다. " +
        "반복 할 일은 바꿀 수 없습니다 (앱에서).",
      inputSchema: updateTodoShape,
    },
    guard<Args<typeof updateTodoShape>>(async (args) => {
      const now = clock();
      const { cats, all } = await snapshot();
      const target = resolveTodoId(args.id, all);
      const changes: TodoChanges = {};
      if (args.title !== undefined) changes.title = args.title;
      if (args.description !== undefined) changes.description = args.description;
      if (args.type !== undefined) changes.type = args.type;
      if (args.category !== undefined) changes.category = resolveCategory(args.category, cats).id;
      if (args.parent_id !== undefined) {
        changes.parent_id = args.parent_id === null ? null : resolveTodoId(args.parent_id, all).id;
      }
      const schedKeys = ["date", "time", "end_date", "end_time", "deadline", "clear_date"] as const;
      if (schedKeys.some((k) => args[k] !== undefined)) {
        const patch: ScheduleInput & { clear_date?: boolean } = {};
        for (const k of schedKeys) if (args[k] !== undefined) (patch as Record<string, unknown>)[k] = args[k];
        changes.schedule = mergeSchedule(schedOf(target), patch, now, tz);
      }
      const res = await store.updateTodo(target.id, changes);
      const ctx = ctxOf(cats, all, now);
      if (res.changed.length === 0) return ok(`바뀐 내용이 없어 저장하지 않았습니다.\n${todoLine(res.todo, ctx)}`);
      const extra = res.movedDescendants > 0
        ? `\n하위 항목 ${res.movedDescendants}개도 같은 카테고리로 옮겼습니다.`
        : "";
      const cal = res.todo.calendar_event_id &&
          res.changed.some((k) => CALENDAR_FIELDS.includes(k))
        ? CALENDAR_NOT_SYNCED
        : "";
      return ok(`수정했습니다 (${res.changed.join(", ")}).\n${todoLine(res.todo, ctx)}${extra}${cal}`);
    }),
  );

  // 5) set_status
  server.registerTool(
    "set_status",
    {
      title: "상태 변경",
      description:
        "할 일 상태를 바꿉니다: todo(미완료) / in_progress(진행중) / done(완료). 메모(note)와 반복 할 일은 " +
        "바꿀 수 없습니다 (반복 할 일은 앱에서 체크).",
      inputSchema: setStatusShape,
    },
    guard<Args<typeof setStatusShape>>(async ({ ids, status }) => {
      const now = clock();
      const { cats, all } = await snapshot();
      const targets = ids.map((id) => resolveTodoId(id, all).id);
      const res = await store.setStatus(targets, status);
      const ctx = ctxOf(cats, all, now);
      const changed = res.filter((r) => r.changed).length;
      const lines = res.map((r) => todoLine(r.todo, ctx) + (r.changed ? "" : " (이미 그 상태)"));
      const cal = res.some((r) => r.changed && r.todo.calendar_event_id) ? CALENDAR_NOT_SYNCED : "";
      return ok(`${changed}개를 '${STATUS_LABEL[status]}'(으)로 바꿨습니다.\n${lines.join("\n")}${cal}`);
    }),
  );

  // 6) delete_todos
  server.registerTool(
    "delete_todos",
    {
      title: "할 일 삭제",
      description: "할 일을 완전히 지웁니다 (하위 항목 포함, 되돌릴 수 없음). 캘린더 일정과 연결된 항목은 " +
        "여기서 지우면 캘린더 일정이 고아로 남으므로 기본 거부합니다 — force=true 일 때만 지웁니다.",
      inputSchema: deleteTodosShape,
      annotations: { destructiveHint: true },
    },
    guard<Args<typeof deleteTodosShape>>(async ({ ids, force }) => {
      const now = clock();
      const { cats, all } = await snapshot();
      const targets = ids.map((id) => resolveTodoId(id, all).id);
      const deleted = await store.deleteTodos(targets, { force: !!force });
      const ctx = ctxOf(cats, all, now);
      const sub = deleted.length - new Set(targets).size;
      return ok(
        `${deleted.length}개 삭제했습니다${sub > 0 ? ` (하위 ${sub}개 포함)` : ""}.\n` +
          deleted.map((t) => todoLine(t, ctx)).join("\n"),
      );
    }),
  );
}
