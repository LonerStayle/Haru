// 테스트 공용 픽스처 — 실제 Supabase 에 절대 연결하지 않는다 (MemoryStore 전용).
import { type CategoryRow, type GroupRow, makeTodoRow, MemoryStore, type TodoRow } from "./store.ts";

export const USER = "11111111-1111-4111-8111-111111111111";
export const OTHER_USER = "22222222-2222-4222-8222-222222222222";

export function cat(id: string, label: string, extra: Partial<CategoryRow> = {}): CategoryRow {
  return {
    id,
    user_id: USER,
    label,
    icon_code_point: 0,
    color_value: 0xff000000,
    sort_order: 0,
    is_builtin: false,
    created_at: "2026-01-01T00:00:00.000Z",
    group_id: null,
    archived: false,
    ...extra,
  };
}

export function group(id: string, label: string, extra: Partial<GroupRow> = {}): GroupRow {
  return {
    id,
    user_id: USER,
    label,
    color_value: 0xff000000,
    sort_order: 0,
    is_builtin: false,
    created_at: "2026-01-01T00:00:00.000Z",
    archived: false,
    ...extra,
  };
}

export const CATS: CategoryRow[] = [
  cat("work", "회사 할일", { sort_order: 0, is_builtin: true }),
  cat("personal_dev", "개인개발", { sort_order: 1, is_builtin: true }),
  cat("daily", "일상 할일", { sort_order: 2, is_builtin: true }),
  cat("cat-old", "옛 프로젝트", { sort_order: 3, archived: true }),
  cat("cat-g", "그룹보관 카테고리", { sort_order: 4, group_id: "grp-arch" }),
];

export const GROUPS: GroupRow[] = [group("grp-arch", "보관된 그룹", { archived: true })];

export function todo(id: string, extra: Partial<TodoRow> = {}): TodoRow {
  return makeTodoRow({ id, user_id: USER, ...extra });
}

/** 조작 가능한 시계. */
export class Clock {
  constructor(public t: Date) {}
  now = () => new Date(this.t.getTime());
  advance(ms: number) {
    this.t = new Date(this.t.getTime() + ms);
  }
}

let seq = 0;
export function seqId(): string {
  seq++;
  return `aaaaaaaa-0000-4000-8000-${String(seq).padStart(12, "0")}`;
}

export function makeStore(todos: TodoRow[] = [], clock = new Clock(new Date("2026-11-30T03:00:00.000Z"))) {
  const store = new MemoryStore(USER, { todos, categories: CATS, groups: GROUPS }, {
    now: clock.now,
  });
  return { store, clock };
}
