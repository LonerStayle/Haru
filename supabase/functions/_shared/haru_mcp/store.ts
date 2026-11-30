// 하루 데이터 접근 계층. 런타임 중립 (Deno.* 금지) — 클라이언트·설정은 인자로 받는다.
//
// 앱 동기화를 깨지 않기 위한 규칙은 전부 BaseStore 에 한 번만 구현하고,
// SupabaseStore / MemoryStore 는 원시 읽기·쓰기만 담당한다. 그래서 MemoryStore 로 검증한
// 규칙이 SupabaseStore 에도 그대로 적용된다.
//
// 규칙 (docs/features/2026-11-30-haru-mcp/haru-mcp-design.md §데이터 규칙):
//  - 모든 조회·쓰기에 user_id 조건 명시 (원격은 service_role 이라 RLS 가 없다).
//  - insert: id=uuid v4, calendar_origin='app', created_at/updated_at=now, type 기본 'task',
//    sort_order = 같은 형제(category + parent_id) 최소값 − 1 (형제 없으면 −1).
//  - update: 바뀐 컬럼만, 매번 updated_at=now. 카테고리/부모가 바뀌면 새 형제 최소 − 1.
//  - 캘린더·반복 컬럼은 절대 쓰지 않는다 (insert 의 calendar_origin='app' 만 예외).

import type { SupabaseClient } from "./deps.ts";
import { HaruError } from "./errors.ts";

export const SCHEMA = "solo_todo";

export interface TodoRow {
  id: string;
  user_id: string;
  title: string;
  category: string;
  due_at: string | null;
  done_at: string | null;
  started_at: string | null;
  created_at: string;
  updated_at: string;
  calendar_event_id: string | null;
  calendar_id: string | null;
  calendar_origin: string;
  calendar_provider: string | null;
  parent_id: string | null;
  type: "task" | "note" | string;
  sort_order: number;
  description: string | null;
  end_at: string | null;
  is_all_day: boolean;
  time_anchor: "start" | "end" | string;
  series_id: string | null;
  recurrence_rule: string | null;
  recurrence_end_at: string | null;
  is_series_master: boolean;
}

export interface CategoryRow {
  id: string;
  user_id: string;
  label: string;
  icon_code_point: number;
  color_value: number;
  sort_order: number;
  is_builtin: boolean;
  created_at: string;
  group_id: string | null;
  archived: boolean;
}

export interface GroupRow {
  id: string;
  user_id: string;
  label: string;
  color_value: number;
  sort_order: number;
  is_builtin: boolean;
  created_at: string;
  archived: boolean;
}

/** 이 서버가 절대 쓰지 않는 컬럼 (calendar_origin 은 insert 의 'app' 만 허용). */
export const FORBIDDEN_WRITE_COLUMNS = [
  "calendar_event_id",
  "calendar_id",
  "calendar_provider",
  "calendar_origin",
  "series_id",
  "recurrence_rule",
  "recurrence_end_at",
  "is_series_master",
] as const;

const INSERT_COLUMNS = new Set([
  "id",
  "user_id",
  "title",
  "category",
  "due_at",
  "done_at",
  "started_at",
  "created_at",
  "updated_at",
  "calendar_origin",
  "parent_id",
  "type",
  "sort_order",
  "description",
  "end_at",
  "is_all_day",
  "time_anchor",
]);

const PATCH_COLUMNS = new Set([
  "title",
  "category",
  "due_at",
  "done_at",
  "started_at",
  "updated_at",
  "parent_id",
  "type",
  "sort_order",
  "description",
  "end_at",
  "is_all_day",
  "time_anchor",
]);

export type TodoType = "task" | "note";
export type TodoStatus = "todo" | "in_progress" | "done";

/** 날짜 컬럼 묶음 — 함께 바뀐다. */
export interface ScheduleFields {
  due_at: string | null;
  end_at: string | null;
  is_all_day: boolean;
  time_anchor: "start" | "end";
}

export interface NewTodoInput {
  title: string;
  /** 카테고리 id. parent_id 가 있으면 생략 가능 (부모 카테고리 상속). */
  category?: string;
  parent_id?: string | null;
  type?: TodoType;
  description?: string | null;
  schedule?: ScheduleFields;
}

export interface TodoChanges {
  title?: string;
  category?: string;
  /** null = 최상위로. undefined = 유지. */
  parent_id?: string | null;
  type?: TodoType;
  description?: string | null;
  schedule?: ScheduleFields;
}

export interface UpdateResult {
  todo: TodoRow;
  /** 실제로 쓴 컬럼 (updated_at 제외). 비면 아무것도 쓰지 않음. */
  changed: string[];
  /** 카테고리를 따라 옮겨진 자손 수. */
  movedDescendants: number;
}

export interface StatusResult {
  todo: TodoRow;
  changed: boolean;
}

export interface HaruStore {
  readonly userId: string;
  listCategories(): Promise<CategoryRow[]>;
  listGroups(): Promise<GroupRow[]>;
  /** 이 사용자의 모든 todo (반복 마스터 포함 — 거르는 건 호출자 몫). */
  listTodos(): Promise<TodoRow[]>;
  addTodos(items: NewTodoInput[]): Promise<TodoRow[]>;
  updateTodo(id: string, changes: TodoChanges): Promise<UpdateResult>;
  setStatus(ids: string[], status: TodoStatus): Promise<StatusResult[]>;
  /** ids 와 그 하위 전부 삭제. 캘린더 연결 항목은 force 없이는 거부. 지운 row 반환. */
  deleteTodos(ids: string[], opts?: { force?: boolean }): Promise<TodoRow[]>;
}

export interface StoreOptions {
  now?: () => Date;
  newId?: () => string;
}

// ── 순수 헬퍼 ───────────────────────────────────────────────────────────────

/** 앱 목록 정렬: 미체크 먼저(done_at NULLS FIRST, asc) → sort_order asc → created_at desc → id asc. */
export function compareAppOrder(a: TodoRow, b: TodoRow): number {
  if (a.done_at == null && b.done_at != null) return -1;
  if (a.done_at != null && b.done_at == null) return 1;
  if (a.done_at != null && b.done_at != null && a.done_at !== b.done_at) {
    return Date.parse(a.done_at) - Date.parse(b.done_at);
  }
  if (a.sort_order !== b.sort_order) return a.sort_order - b.sort_order;
  const c = Date.parse(b.created_at) - Date.parse(a.created_at);
  if (c !== 0) return c;
  return a.id < b.id ? -1 : a.id > b.id ? 1 : 0;
}

/** rootId 의 모든 자손 (자기 제외). 사이클이 있어도 방문 집합으로 멈춘다 (MovePolicy.descendants). */
export function descendantsOf(rootId: string, all: TodoRow[]): TodoRow[] {
  const byParent = new Map<string, TodoRow[]>();
  for (const t of all) {
    if (t.parent_id == null) continue;
    const list = byParent.get(t.parent_id) ?? [];
    list.push(t);
    byParent.set(t.parent_id, list);
  }
  const out: TodoRow[] = [];
  const visited = new Set([rootId]);
  const walk = (id: string) => {
    for (const c of byParent.get(id) ?? []) {
      if (visited.has(c.id)) continue;
      visited.add(c.id);
      out.push(c);
      walk(c.id);
    }
  };
  walk(rootId);
  return out;
}

export function statusOf(t: TodoRow): TodoStatus {
  if (t.type === "task" && t.done_at != null) return "done";
  if (t.type === "task" && t.started_at != null) return "in_progress";
  return "todo";
}

export const shortId = (id: string) => id.slice(0, 8);

// ── 반복(시리즈) 추론 ──────────────────────────────────────────────────────
//
// ⚠️ 앱의 동기화 매핑(lib/src/data/remote/supabase_todos_api.dart _toRow/_fromRow)은 series_id /
// recurrence_rule / recurrence_end_at / is_series_master 를 Supabase 에 올리지 않는다. 그래서 원격 row 의
// 이 컬럼들은 항상 NULL/false 이고, 그대로 믿으면 반복 마스터가 평범한 할 일로 보인다.
// 대신 앱의 결정적 인스턴스 id(RecurrenceMaterializer.instanceId = `${seriesId}#yyyymmdd`)로 추론한다:
//  - id 가 `<sid>#yyyymmdd` 인 row → 인스턴스 (series_id = sid)
//  - 어떤 인스턴스의 sid 와 id 가 같은 row → 마스터 (is_series_master = true)
// 한계: 인스턴스가 아직 하나도 없는 마스터(시작일이 미래)는 추론할 수 없다 (README 알려진 한계).
// DB 컬럼이 채워져 있으면(앱이 나중에 동기화하게 되면) 그 값이 우선이다.

const INSTANCE_ID = /^(.+)#(\d{8})$/;

export function inferSeries(rows: TodoRow[]): TodoRow[] {
  const masters = new Set<string>();
  for (const t of rows) {
    const m = INSTANCE_ID.exec(t.id);
    if (m) masters.add(t.series_id ?? m[1]);
  }
  return rows.map((t) => {
    const m = INSTANCE_ID.exec(t.id);
    if (m) return { ...t, series_id: t.series_id ?? m[1] };
    if (masters.has(t.id)) return { ...t, series_id: t.series_id ?? t.id, is_series_master: true };
    return t;
  });
}

/** 반복 시리즈에 속한 row (마스터 또는 인스턴스). */
export const isSeriesRow = (t: TodoRow) => !!t.is_series_master || t.series_id != null;

/** 반복 row 쓰기 거부 안내 — 앱이 반복 정보를 동기화하지 않아 외부 쓰기는 반복을 깨뜨린다. */
export function seriesWriteError(rows: TodoRow[]): HaruError {
  const list = rows.map((t) => `- ${shortId(t.id)} ${t.title}`).join("\n");
  return new HaruError(
    "반복 할 일은 여기서 체크·수정·삭제할 수 없습니다. 아무것도 바꾸지 않았습니다.\n" +
      "앱이 반복 정보를 Supabase 에 동기화하지 않아, 외부에서 바꾸면 앱이 그 항목의 반복 연결을 잃습니다 " +
      "(완료한 회차가 미완료로 되살아나거나 반복이 멈출 수 있음). 반복 할 일은 앱에서 처리해 주십시오.\n" +
      list,
  );
}

// ── 시각 정규화 ────────────────────────────────────────────────────────────
//
// PostgREST 는 timestamptz 를 '2026-11-30T15:00:00+00:00' 로 돌려주고 buildSchedule 은
// '2026-11-30T15:00:00.000Z' 를 만든다. 문자열로 비교하면 같은 시각도 '바뀜'으로 보이므로
// 읽은 row 를 toISOString 형태로 맞추고, 비교도 시각 기준으로 한다.

const TIME_COLUMNS = [
  "due_at",
  "end_at",
  "done_at",
  "started_at",
  "created_at",
  "updated_at",
  "recurrence_end_at",
] as const;

function canonicalTime(v: string | null | undefined): string | null {
  if (v == null) return null;
  const ms = Date.parse(v);
  return Number.isNaN(ms) ? v : new Date(ms).toISOString();
}

export function normalizeTimes(t: TodoRow): TodoRow {
  const out = { ...t } as Record<string, unknown>;
  for (const k of TIME_COLUMNS) if (k in out) out[k] = canonicalTime(out[k] as string | null);
  return out as unknown as TodoRow;
}

/** 같은 값인가 — 시각 컬럼은 문자열 형식이 달라도 같은 순간이면 같다. */
function sameValue(k: string, a: unknown, b: unknown): boolean {
  if ((TIME_COLUMNS as readonly string[]).includes(k)) {
    if (a == null || b == null) return a == null && b == null;
    return Date.parse(String(a)) === Date.parse(String(b));
  }
  return a === b;
}

/**
 * 전체 id 또는 6자 이상 고유 접두사 → 전체 id. 반복 마스터는 후보에서 제외.
 * 모호하거나 없으면 HaruError (후보 포함).
 */
export function resolveTodoId(input: string, all: TodoRow[]): TodoRow {
  const q = input.trim().toLowerCase();
  const pool = all.filter((t) => !t.is_series_master);
  const exact = pool.find((t) => t.id.toLowerCase() === q);
  if (exact) return exact;
  if (q.length < 6) {
    throw new HaruError(`id "${input}" 가 너무 짧습니다. 6자 이상(목록의 8자 id)을 주십시오.`);
  }
  const hits = pool.filter((t) => t.id.toLowerCase().startsWith(q));
  if (hits.length === 1) return hits[0];
  if (hits.length === 0) throw new HaruError(`id "${input}" 에 해당하는 할 일이 없습니다.`);
  const list = hits.slice(0, 10).map((t) => `- ${t.id} ${t.title}`).join("\n");
  throw new HaruError(`id "${input}" 가 여러 할 일과 겹칩니다. 더 길게 주십시오:\n${list}`);
}

function assertColumns(row: Record<string, unknown>, allowed: Set<string>, what: string) {
  for (const k of Object.keys(row)) {
    if (!allowed.has(k)) {
      throw new Error(`[haru-mcp] ${what} 에 허용되지 않은 컬럼: ${k}`);
    }
  }
  if (what === "insert" && row.calendar_origin !== "app") {
    throw new Error("[haru-mcp] insert 의 calendar_origin 은 'app' 이어야 합니다");
  }
}

// ── 규칙 구현 (공용) ────────────────────────────────────────────────────────

export abstract class BaseStore implements HaruStore {
  protected readonly now: () => Date;
  protected readonly newId: () => string;

  constructor(readonly userId: string, opts: StoreOptions = {}) {
    if (!userId) throw new Error("[haru-mcp] userId 가 필요합니다");
    this.now = opts.now ?? (() => new Date());
    this.newId = opts.newId ?? (() => crypto.randomUUID());
  }

  // 원시 연산 — 구현체는 반드시 user_id 로 범위를 제한한다.
  protected abstract fetchTodos(): Promise<TodoRow[]>;
  protected abstract fetchCategories(): Promise<CategoryRow[]>;
  protected abstract fetchGroups(): Promise<GroupRow[]>;
  protected abstract insertRows(rows: Record<string, unknown>[]): Promise<TodoRow[]>;
  protected abstract patchRow(id: string, patch: Record<string, unknown>): Promise<TodoRow>;
  protected abstract deleteRows(ids: string[]): Promise<void>;

  listCategories() {
    return this.fetchCategories();
  }
  listGroups() {
    return this.fetchGroups();
  }
  listTodos() {
    return this.loadTodos();
  }

  /** 모든 규칙은 이 결과(시각 정규화 + 반복 추론)를 기준으로 판단한다. */
  protected async loadTodos(): Promise<TodoRow[]> {
    return inferSeries((await this.fetchTodos()).map(normalizeTimes));
  }

  private async insert(rows: Record<string, unknown>[]) {
    rows.forEach((r) => assertColumns(r, INSERT_COLUMNS, "insert"));
    return (await this.insertRows(rows)).map(normalizeTimes);
  }

  private async patch(id: string, patch: Record<string, unknown>) {
    assertColumns(patch, PATCH_COLUMNS, "update");
    return normalizeTimes(await this.patchRow(id, patch));
  }

  private static minSibling(
    all: TodoRow[],
    category: string,
    parentId: string | null,
    excludeId?: string,
  ): number | null {
    let min: number | null = null;
    for (const t of all) {
      if (t.id === excludeId) continue;
      if (t.category !== category || (t.parent_id ?? null) !== parentId) continue;
      if (min == null || t.sort_order < min) min = t.sort_order;
    }
    return min;
  }

  private async knownCategoryIds(): Promise<Set<string>> {
    return new Set((await this.fetchCategories()).map((c) => c.id));
  }

  async addTodos(items: NewTodoInput[]): Promise<TodoRow[]> {
    if (items.length === 0) throw new HaruError("추가할 항목이 없습니다.");
    const all = await this.loadTodos();
    const byId = new Map(all.map((t) => [t.id, t]));
    const cats = await this.knownCategoryIds();
    const nowIso = this.now().toISOString();

    // 1) 검증 + 카테고리/부모 확정
    const prepared = items.map((it, i) => {
      const label = items.length > 1 ? `${i + 1}번째 항목: ` : "";
      const title = it.title?.trim();
      if (!title) throw new HaruError(`${label}제목이 비었습니다.`);
      const type: TodoType = it.type ?? "task";
      let parentId: string | null = it.parent_id ?? null;
      let category = it.category;
      if (parentId) {
        const parent = byId.get(parentId);
        if (!parent || parent.is_series_master) {
          throw new HaruError(`${label}상위 할 일(${parentId})을 찾을 수 없습니다.`);
        }
        parentId = parent.id;
        // 자식은 부모 카테고리를 상속한다 (앱 MovePolicy).
        if (category && category !== parent.category) {
          throw new HaruError(`${label}하위 할 일의 카테고리는 상위 할 일과 같아야 합니다 (생략하면 자동 상속).`);
        }
        category = parent.category;
      }
      if (!category) throw new HaruError(`${label}카테고리가 필요합니다.`);
      if (!cats.has(category)) throw new HaruError(`${label}카테고리 "${category}" 가 없습니다.`);
      const schedule = it.schedule ?? { due_at: null, end_at: null, is_all_day: false, time_anchor: "start" };
      if (type === "note" && schedule.due_at) {
        throw new HaruError(`${label}메모(note)에는 날짜를 넣을 수 없습니다.`);
      }
      return { title, type, parentId, category, schedule, description: it.description ?? null };
    });

    // 2) sort_order — 형제 집합별로 min 을 한 번 구하고, 입력 순서를 보존해 위에 쌓는다
    //    (첫 항목이 맨 위, 마지막 항목이 min−1). 앱 add_todo_controller 일괄 추가와 동일.
    const groups = new Map<string, number[]>();
    prepared.forEach((p, i) => {
      const key = `${p.category}\u0000${p.parentId ?? ""}`;
      const list = groups.get(key) ?? [];
      list.push(i);
      groups.set(key, list);
    });
    const orders = new Array<number>(prepared.length);
    for (const idxs of groups.values()) {
      const p0 = prepared[idxs[0]];
      const min = BaseStore.minSibling(all, p0.category, p0.parentId) ?? 0;
      const n = idxs.length;
      idxs.forEach((idx, j) => (orders[idx] = min - (n - j)));
    }

    const rows = prepared.map((p, i) => ({
      id: this.newId(),
      user_id: this.userId,
      title: p.title,
      category: p.category,
      parent_id: p.parentId,
      type: p.type,
      description: p.description,
      due_at: p.schedule.due_at,
      end_at: p.schedule.end_at,
      is_all_day: p.schedule.is_all_day,
      time_anchor: p.schedule.time_anchor,
      done_at: null,
      started_at: null,
      created_at: nowIso,
      updated_at: nowIso,
      calendar_origin: "app",
      sort_order: orders[i],
    }));
    return await this.insert(rows);
  }

  async updateTodo(id: string, changes: TodoChanges): Promise<UpdateResult> {
    const all = await this.loadTodos();
    const cur = all.find((t) => t.id === id);
    if (!cur) throw new HaruError(`할 일(${id})을 찾을 수 없습니다.`);
    if (cur.is_series_master) throw new HaruError("반복 규칙(마스터)은 앱에서만 수정할 수 있습니다.");
    if (isSeriesRow(cur)) throw seriesWriteError([cur]);

    const patch: Record<string, unknown> = {};
    const set = (k: keyof TodoRow, v: unknown) => {
      if (!sameValue(k, cur[k], v)) patch[k] = v;
    };

    if (changes.title !== undefined) {
      const title = changes.title.trim();
      if (!title) throw new HaruError("제목이 비었습니다.");
      set("title", title);
    }
    if (changes.description !== undefined) set("description", changes.description);

    const nextType: TodoType = changes.type ?? (cur.type === "note" ? "note" : "task");
    if (changes.type !== undefined) set("type", changes.type);
    if (nextType === "note") {
      if (changes.schedule?.due_at) throw new HaruError("메모(note)에는 날짜를 넣을 수 없습니다.");
      if (cur.type !== "note") {
        // 메모가 되면 날짜·상태 개념이 없다 (앱 시트와 동일하게 비움).
        set("due_at", null);
        set("end_at", null);
        set("is_all_day", false);
        set("time_anchor", "start");
        set("done_at", null);
        set("started_at", null);
      }
    } else if (changes.schedule) {
      set("due_at", changes.schedule.due_at);
      set("end_at", changes.schedule.end_at);
      set("is_all_day", changes.schedule.is_all_day);
      set("time_anchor", changes.schedule.time_anchor);
    }

    // 이동 (부모 / 카테고리) — 앱 TodoActionsController.moveTo 와 같은 규칙.
    let newParent: string | null = cur.parent_id ?? null;
    let newCategory = cur.category;
    if (changes.parent_id !== undefined) {
      if (changes.parent_id === null) {
        newParent = null;
        newCategory = changes.category ?? cur.category;
      } else {
        const parent = all.find((t) => t.id === changes.parent_id);
        if (!parent || parent.is_series_master) {
          throw new HaruError(`상위 할 일(${changes.parent_id})을 찾을 수 없습니다.`);
        }
        if (parent.id === cur.id || descendantsOf(cur.id, all).some((d) => d.id === parent.id)) {
          throw new HaruError("자기 자신이나 자기 하위 항목 밑으로는 옮길 수 없습니다.");
        }
        if (changes.category && changes.category !== parent.category) {
          throw new HaruError("하위 할 일의 카테고리는 상위 할 일과 같아야 합니다.");
        }
        newParent = parent.id;
        newCategory = parent.category;
      }
    } else if (changes.category !== undefined && changes.category !== cur.category) {
      // 다른 카테고리로 옮기면 그 카테고리의 최상위로 간다 (부모는 옛 카테고리에 남으므로).
      newParent = null;
      newCategory = changes.category;
    }
    if (newCategory !== cur.category) {
      const cats = await this.knownCategoryIds();
      if (!cats.has(newCategory)) throw new HaruError(`카테고리 "${newCategory}" 가 없습니다.`);
    }
    const moved = newParent !== (cur.parent_id ?? null) || newCategory !== cur.category;
    if (moved) {
      set("parent_id", newParent);
      set("category", newCategory);
      const min = BaseStore.minSibling(all, newCategory, newParent, cur.id);
      patch.sort_order = (min ?? 0) - 1;
    }

    const changed = Object.keys(patch);
    if (changed.length === 0) return { todo: cur, changed: [], movedDescendants: 0 };

    // 카테고리 이동은 자손도 쓴다 — 반복 row 가 섞여 있으면 아무것도 쓰기 전에 거부.
    if (newCategory !== cur.category) {
      const seriesKids = descendantsOf(cur.id, all).filter((d) => d.category !== newCategory && isSeriesRow(d));
      if (seriesKids.length > 0) throw seriesWriteError(seriesKids);
    }

    const nowIso = this.now().toISOString();
    patch.updated_at = nowIso;
    const todo = await this.patch(cur.id, patch);

    // 카테고리가 바뀌면 자손도 따라간다 (sort_order 유지).
    let movedDescendants = 0;
    if (newCategory !== cur.category) {
      for (const d of descendantsOf(cur.id, all)) {
        if (d.category === newCategory) continue;
        await this.patch(d.id, { category: newCategory, updated_at: nowIso });
        movedDescendants++;
      }
    }
    return { todo, changed, movedDescendants };
  }

  async setStatus(ids: string[], status: TodoStatus): Promise<StatusResult[]> {
    if (ids.length === 0) throw new HaruError("id 가 없습니다.");
    const all = await this.loadTodos();
    const targets = ids.map((id) => {
      const t = all.find((x) => x.id === id);
      if (!t) throw new HaruError(`할 일(${id})을 찾을 수 없습니다.`);
      return t;
    });
    const notes = targets.filter((t) => t.type === "note" || t.is_series_master);
    if (notes.length > 0) {
      const list = notes.map((t) => `- ${shortId(t.id)} ${t.title}`).join("\n");
      throw new HaruError(`메모(note)·반복 규칙은 상태를 바꿀 수 없습니다. 아무것도 바꾸지 않았습니다:\n${list}`);
    }
    const series = targets.filter(isSeriesRow);
    if (series.length > 0) throw seriesWriteError(series);
    const out: StatusResult[] = [];
    const seen = new Set<string>();
    for (const t of targets) {
      if (seen.has(t.id)) continue;
      seen.add(t.id);
      if (statusOf(t) === status) {
        out.push({ todo: t, changed: false });
        continue;
      }
      const nowIso = this.now().toISOString();
      const patch = status === "done"
        ? { done_at: nowIso, started_at: null }
        : status === "in_progress"
        ? { started_at: nowIso, done_at: null }
        : { started_at: null, done_at: null };
      out.push({ todo: await this.patch(t.id, { ...patch, updated_at: nowIso }), changed: true });
    }
    return out;
  }

  async deleteTodos(ids: string[], opts: { force?: boolean } = {}): Promise<TodoRow[]> {
    if (ids.length === 0) throw new HaruError("id 가 없습니다.");
    const all = await this.loadTodos();
    const victims = new Map<string, TodoRow>();
    for (const id of ids) {
      const t = all.find((x) => x.id === id);
      if (!t) throw new HaruError(`할 일(${id})을 찾을 수 없습니다.`);
      if (t.is_series_master) throw new HaruError("반복 규칙(마스터)은 앱에서만 지울 수 있습니다.");
      victims.set(t.id, t);
      for (const d of descendantsOf(t.id, all)) victims.set(d.id, d);
    }
    const series = [...victims.values()].filter(isSeriesRow);
    if (series.length > 0) throw seriesWriteError(series);
    const linked = [...victims.values()].filter((t) => t.calendar_event_id);
    if (linked.length > 0 && !opts.force) {
      const list = linked.map((t) => `- ${shortId(t.id)} ${t.title}`).join("\n");
      throw new HaruError(
        "캘린더 일정과 연결된 할 일이 있어 지우지 않았습니다 (하위 항목 포함).\n" +
          "여기서 지우면 캘린더 일정은 지워지지 않고 고아 일정으로 남습니다. " +
          "앱에서 지우면 일정도 함께 지워집니다. 그래도 지우려면 force: true 로 다시 요청하십시오.\n" +
          list,
      );
    }
    const rows = [...victims.values()];
    await this.deleteRows(rows.map((t) => t.id));
    return rows;
  }
}

// ── Supabase 구현 ──────────────────────────────────────────────────────────

const PAGE = 1000;

/**
 * 이미 만들어진 SupabaseClient(anon+세션 또는 service_role) + userId 로 동작한다.
 * service_role 이면 RLS 가 없으므로 모든 쿼리에 user_id 조건을 명시한다.
 */
export class SupabaseStore extends BaseStore {
  constructor(private readonly client: SupabaseClient, userId: string, opts: StoreOptions = {}) {
    super(userId, opts);
  }

  private get db() {
    return this.client.schema(SCHEMA);
  }

  private static check<T>(res: { data: T | null; error: { message: string } | null }, what: string): T {
    if (res.error) throw new HaruError(`Supabase ${what} 실패: ${res.error.message}`);
    return res.data as T;
  }

  /** PostgREST max-rows(기본 1000) 를 넘어도 전부 읽는다. */
  private async selectAll<T>(table: string, order: string): Promise<T[]> {
    const out: T[] = [];
    for (let from = 0;; from += PAGE) {
      const res = await this.db.from(table).select("*").eq("user_id", this.userId)
        .order(order, { ascending: true }).order("id", { ascending: true })
        .range(from, from + PAGE - 1);
      const rows = SupabaseStore.check(res, `${table} 조회`) as T[];
      out.push(...rows);
      if (rows.length < PAGE) return out;
    }
  }

  protected fetchTodos() {
    return this.selectAll<TodoRow>("todos", "created_at");
  }

  protected async fetchCategories() {
    const rows = await this.selectAll<CategoryRow>("categories", "sort_order");
    return rows.map((c) => ({ ...c, group_id: c.group_id ?? null, archived: !!c.archived }));
  }

  protected async fetchGroups() {
    const rows = await this.selectAll<GroupRow>("groups", "sort_order");
    return rows.map((g) => ({ ...g, archived: !!g.archived }));
  }

  protected async insertRows(rows: Record<string, unknown>[]) {
    const res = await this.db.from("todos").insert(rows).select("*");
    return SupabaseStore.check(res, "할 일 추가") as TodoRow[];
  }

  protected async patchRow(id: string, patch: Record<string, unknown>) {
    const res = await this.db.from("todos").update(patch).eq("id", id).eq("user_id", this.userId)
      .select("*").single();
    return SupabaseStore.check(res, "할 일 수정") as TodoRow;
  }

  protected async deleteRows(ids: string[]) {
    for (let i = 0; i < ids.length; i += 200) {
      const res = await this.db.from("todos").delete().in("id", ids.slice(i, i + 200))
        .eq("user_id", this.userId);
      SupabaseStore.check(res as { data: unknown; error: { message: string } | null }, "할 일 삭제");
    }
  }
}

// ── 메모리 구현 (테스트용) ─────────────────────────────────────────────────

export interface WriteLogEntry {
  op: "insert" | "update" | "delete";
  id: string;
  data?: Record<string, unknown>;
}

/** DB 기본값을 흉내 낸 todo row (테스트 시드용). */
export function makeTodoRow(partial: Partial<TodoRow> & { id: string; user_id: string }): TodoRow {
  const ts = partial.created_at ?? "2026-01-01T00:00:00.000Z";
  return {
    title: "할 일",
    category: "work",
    due_at: null,
    done_at: null,
    started_at: null,
    created_at: ts,
    updated_at: partial.updated_at ?? ts,
    calendar_event_id: null,
    calendar_id: null,
    calendar_origin: "app",
    calendar_provider: null,
    parent_id: null,
    type: "task",
    sort_order: 0,
    description: null,
    end_at: null,
    is_all_day: false,
    time_anchor: "start",
    series_id: null,
    recurrence_rule: null,
    recurrence_end_at: null,
    is_series_master: false,
    ...partial,
  };
}

export class MemoryStore extends BaseStore {
  todos: TodoRow[];
  categories: CategoryRow[];
  groups: GroupRow[];
  readonly writes: WriteLogEntry[] = [];

  constructor(
    userId: string,
    seed: { todos?: TodoRow[]; categories?: CategoryRow[]; groups?: GroupRow[] } = {},
    opts: StoreOptions = {},
  ) {
    super(userId, opts);
    this.todos = (seed.todos ?? []).map((t) => ({ ...t }));
    this.categories = (seed.categories ?? []).map((c) => ({ ...c }));
    this.groups = (seed.groups ?? []).map((g) => ({ ...g }));
  }

  protected fetchTodos() {
    return Promise.resolve(this.todos.filter((t) => t.user_id === this.userId).map((t) => ({ ...t })));
  }
  protected fetchCategories() {
    return Promise.resolve(
      this.categories.filter((c) => c.user_id === this.userId)
        .sort((a, b) => a.sort_order - b.sort_order || a.created_at.localeCompare(b.created_at))
        .map((c) => ({ ...c })),
    );
  }
  protected fetchGroups() {
    return Promise.resolve(
      this.groups.filter((g) => g.user_id === this.userId)
        .sort((a, b) => a.sort_order - b.sort_order || a.created_at.localeCompare(b.created_at))
        .map((g) => ({ ...g })),
    );
  }
  protected insertRows(rows: Record<string, unknown>[]) {
    const out: TodoRow[] = [];
    for (const r of rows) {
      if (this.todos.some((t) => t.id === r.id)) throw new Error(`duplicate id ${r.id}`);
      const row = makeTodoRow(r as Partial<TodoRow> & { id: string; user_id: string });
      this.todos.push(row);
      this.writes.push({ op: "insert", id: row.id, data: { ...r } });
      out.push({ ...row });
    }
    return Promise.resolve(out);
  }
  protected patchRow(id: string, patch: Record<string, unknown>) {
    const row = this.todos.find((t) => t.id === id && t.user_id === this.userId);
    if (!row) return Promise.reject(new HaruError(`할 일(${id})을 찾을 수 없습니다.`));
    Object.assign(row, patch);
    this.writes.push({ op: "update", id, data: { ...patch } });
    return Promise.resolve({ ...row });
  }
  protected deleteRows(ids: string[]) {
    const set = new Set(ids);
    this.todos = this.todos.filter((t) => !(set.has(t.id) && t.user_id === this.userId));
    ids.forEach((id) => this.writes.push({ op: "delete", id }));
    return Promise.resolve();
  }
}
