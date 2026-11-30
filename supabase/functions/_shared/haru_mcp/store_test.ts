import { assert, assertEquals, assertMatch, assertNotEquals, assertRejects, assertThrows } from "./test_deps.ts";
import { HaruError } from "./errors.ts";
import { FORBIDDEN_WRITE_COLUMNS, inferSeries, MemoryStore, resolveTodoId, type ScheduleFields } from "./store.ts";
import { CATS, Clock, GROUPS, makeStore, OTHER_USER, todo, USER } from "./test_fixtures.ts";

const UUID_V4 = /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/;

function assertNoForbiddenWrites(store: MemoryStore) {
  for (const w of store.writes) {
    for (const col of FORBIDDEN_WRITE_COLUMNS) {
      if (col === "calendar_origin" && w.op === "insert") {
        assertEquals(w.data?.[col], "app");
        continue;
      }
      assert(!(w.data && col in w.data), `${w.op} ${w.id} 가 금지 컬럼 ${col} 을 썼습니다`);
    }
  }
}

Deno.test("insert — uuid v4, calendar_origin=app, created=updated=now, type 기본 task", async () => {
  const { store, clock } = makeStore();
  const [row] = await store.addTodos([{ title: "  보고서 쓰기 ", category: "work" }]);
  assertMatch(row.id, UUID_V4);
  assertEquals(row.title, "보고서 쓰기");
  assertEquals(row.calendar_origin, "app");
  assertEquals(row.created_at, clock.now().toISOString());
  assertEquals(row.updated_at, row.created_at);
  assertEquals(row.type, "task");
  assertEquals(row.user_id, USER);
  assertEquals(row.sort_order, -1); // 형제 없음 → −1
  assertEquals(row.calendar_event_id, null);
  assertNoForbiddenWrites(store);
});

Deno.test("sort_order — 같은 형제(category+parent) 최소 − 1", async () => {
  const { store } = makeStore([
    todo("r1", { category: "work", sort_order: -3 }),
    todo("r2", { category: "work", sort_order: 5 }),
    todo("other-cat", { category: "daily", sort_order: -100 }),
    todo("p", { category: "work", sort_order: 0 }),
    todo("c1", { category: "work", parent_id: "p", sort_order: -10 }),
    todo("x-other-user", { user_id: OTHER_USER, category: "work", sort_order: -999 }),
  ]);
  const [root] = await store.addTodos([{ title: "루트", category: "work" }]);
  assertEquals(root.sort_order, -4); // 루트 형제 min(-3,5,0) − 1. 자식(-10)·다른 카테고리·다른 사용자 무시
  const [child] = await store.addTodos([{ title: "하위", parent_id: "p" }]);
  assertEquals(child.sort_order, -11);
  assertEquals(child.category, "work"); // 부모 카테고리 상속
  assertEquals(child.parent_id, "p");
  const [firstChildOfC1] = await store.addTodos([{ title: "손자", parent_id: "c1" }]);
  assertEquals(firstChildOfC1.sort_order, -1);
  const [daily] = await store.addTodos([{ title: "일상", category: "daily" }]);
  assertEquals(daily.sort_order, -101);
});

Deno.test("sort_order — 일괄 추가는 입력 순서대로 맨 위에 쌓인다", async () => {
  const { store } = makeStore([todo("r1", { category: "work", sort_order: 0 })]);
  const rows = await store.addTodos([
    { title: "A", category: "work" },
    { title: "B", category: "work" },
    { title: "X", category: "daily" },
    { title: "C", category: "work" },
  ]);
  assertEquals(rows.map((r) => [r.title, r.sort_order]), [["A", -3], ["B", -2], ["X", -1], ["C", -1]]);
});

Deno.test("insert 검증 — 하위는 부모 카테고리와 같아야, 메모에 날짜 금지, 없는 카테고리", async () => {
  const { store } = makeStore([todo("p", { category: "work" })]);
  await assertRejects(() => store.addTodos([{ title: "x", parent_id: "p", category: "daily" }]), HaruError);
  await assertRejects(() => store.addTodos([{ title: "x", category: "nope" }]), HaruError);
  await assertRejects(() => store.addTodos([{ title: "x" }]), HaruError);
  await assertRejects(() => store.addTodos([{ title: "x", parent_id: "missing" }]), HaruError);
  const sched: ScheduleFields = {
    due_at: "2026-12-01T00:00:00.000Z",
    end_at: null,
    is_all_day: true,
    time_anchor: "start",
  };
  await assertRejects(
    () => store.addTodos([{ title: "메모", category: "work", type: "note", schedule: sched }]),
    HaruError,
  );
  assertEquals(store.writes.length, 0);
});

Deno.test("update — 매번 updated_at 갱신, 바뀐 컬럼만, 무변경은 쓰지 않음", async () => {
  const { store, clock } = makeStore([todo("t1", { title: "원래", sort_order: 7 })]);
  clock.advance(60_000);
  const r1 = await store.updateTodo("t1", { title: "바꿈" });
  assertEquals(r1.changed, ["title"]);
  assertEquals(r1.todo.updated_at, clock.now().toISOString());
  assertEquals(r1.todo.sort_order, 7); // 카테고리 그대로면 sort_order 유지
  assertEquals(store.writes.at(-1)?.data, { title: "바꿈", updated_at: clock.now().toISOString() });

  clock.advance(60_000);
  const r2 = await store.updateTodo("t1", { description: "메모" });
  assertEquals(r2.todo.updated_at, clock.now().toISOString());
  assertNotEquals(r2.todo.updated_at, r1.todo.updated_at);

  const before = store.writes.length;
  clock.advance(60_000);
  const r3 = await store.updateTodo("t1", { title: "바꿈", description: "메모" });
  assertEquals(r3.changed, []);
  assertEquals(store.writes.length, before);
  assertEquals(r3.todo.updated_at, r2.todo.updated_at);
  assertNoForbiddenWrites(store);
});

Deno.test("update — 카테고리 변경: 새 형제 최소−1, 자손도 따라감, 하위였으면 최상위로", async () => {
  const { store } = makeStore([
    todo("p", { category: "work", sort_order: 3 }),
    todo("c", { category: "work", parent_id: "p", sort_order: 9 }),
    todo("g", { category: "work", parent_id: "c", sort_order: 4 }),
    todo("d1", { category: "daily", sort_order: -5 }),
  ]);
  const r = await store.updateTodo("p", { category: "daily" });
  assertEquals(r.todo.category, "daily");
  assertEquals(r.todo.sort_order, -6);
  assertEquals(r.movedDescendants, 2);
  const after = await store.listTodos();
  const byId = new Map(after.map((t) => [t.id, t]));
  assertEquals(byId.get("c")!.category, "daily");
  assertEquals(byId.get("c")!.sort_order, 9); // 자손 순서 유지
  assertEquals(byId.get("g")!.category, "daily");
  assertEquals(byId.get("c")!.updated_at, r.todo.updated_at);

  // 하위 항목을 다른 카테고리로 → 그 카테고리의 최상위
  const r2 = await store.updateTodo("g", { category: "work" });
  assertEquals(r2.todo.parent_id, null);
  assertEquals(r2.todo.category, "work");
  assertEquals(r2.todo.sort_order, -1);
  assertNoForbiddenWrites(store);
});

Deno.test("update — 부모 변경은 사이클 거부, 부모 카테고리 상속", async () => {
  const { store } = makeStore([
    todo("a", { category: "work" }),
    todo("b", { category: "work", parent_id: "a" }),
    todo("z", { category: "daily", sort_order: 2 }),
  ]);
  await assertRejects(() => store.updateTodo("a", { parent_id: "b" }), HaruError);
  await assertRejects(() => store.updateTodo("a", { parent_id: "a" }), HaruError);
  const r = await store.updateTodo("a", { parent_id: "z" });
  assertEquals(r.todo.category, "daily");
  assertEquals(r.todo.parent_id, "z");
  assertEquals((await store.listTodos()).find((t) => t.id === "b")!.category, "daily");
});

Deno.test("update — 메모로 바꾸면 날짜·상태 비움, 메모에 날짜 넣기 거부", async () => {
  const { store } = makeStore([
    todo("t", { due_at: "2026-12-01T00:00:00.000Z", is_all_day: true, started_at: "2026-11-30T00:00:00.000Z" }),
    todo("n", { type: "note" }),
  ]);
  const r = await store.updateTodo("t", { type: "note" });
  assertEquals(r.todo.due_at, null);
  assertEquals(r.todo.started_at, null);
  assertEquals(r.todo.is_all_day, false);
  const sched: ScheduleFields = {
    due_at: "2026-12-01T00:00:00.000Z",
    end_at: null,
    is_all_day: true,
    time_anchor: "start",
  };
  await assertRejects(() => store.updateTodo("n", { schedule: sched }), HaruError);
});

Deno.test("상태 전이 3종 + updated_at, 같은 상태면 쓰지 않음", async () => {
  const { store, clock } = makeStore([todo("t", { sort_order: 4 })]);
  clock.advance(1000);
  let [r] = await store.setStatus(["t"], "in_progress");
  assert(r.changed);
  assertEquals(r.todo.started_at, clock.now().toISOString());
  assertEquals(r.todo.done_at, null);
  assertEquals(r.todo.updated_at, clock.now().toISOString());

  clock.advance(1000);
  [r] = await store.setStatus(["t"], "done");
  assertEquals(r.todo.done_at, clock.now().toISOString());
  assertEquals(r.todo.started_at, null);
  assertEquals(r.todo.sort_order, 4); // 상태 변경은 자리 유지

  clock.advance(1000);
  [r] = await store.setStatus(["t"], "in_progress");
  assertEquals(r.todo.done_at, null);
  assertEquals(r.todo.started_at, clock.now().toISOString());

  clock.advance(1000);
  [r] = await store.setStatus(["t"], "todo");
  assertEquals([r.todo.done_at, r.todo.started_at], [null, null]);
  assertEquals(r.todo.updated_at, clock.now().toISOString());

  const n = store.writes.length;
  [r] = await store.setStatus(["t"], "todo");
  assertEquals(r.changed, false);
  assertEquals(store.writes.length, n);
  assertNoForbiddenWrites(store);
});

Deno.test("상태 변경 — 메모가 섞이면 전체 거부 (아무것도 안 씀)", async () => {
  const { store } = makeStore([todo("t"), todo("n", { type: "note" })]);
  const err = await assertRejects(() => store.setStatus(["t", "n"], "done"), HaruError);
  assertMatch(err.message, /메모/);
  assertEquals(store.writes.length, 0);
});

Deno.test("삭제 — 하위 전부, 캘린더 연결은 force 필요", async () => {
  const seed = [
    todo("p"),
    todo("c", { parent_id: "p" }),
    todo("g", { parent_id: "c", calendar_event_id: "evt1" }),
    todo("keep"),
  ];
  const { store } = makeStore(seed);
  const err = await assertRejects(() => store.deleteTodos(["p"]), HaruError);
  assertMatch(err.message, /force/);
  assertMatch(err.message, /고아/);
  assertEquals((await store.listTodos()).length, 4);
  assertEquals(store.writes.length, 0);

  const deleted = await store.deleteTodos(["p"], { force: true });
  assertEquals(deleted.map((t) => t.id).sort(), ["c", "g", "p"]);
  assertEquals((await store.listTodos()).map((t) => t.id), ["keep"]);

  const s2 = makeStore([todo("a"), todo("b", { parent_id: "a" })]).store;
  assertEquals((await s2.deleteTodos(["a"])).length, 2);
});

Deno.test("사용자 범위 — 다른 사용자의 행은 보이지도 지워지지도 않음", async () => {
  const store = new MemoryStore(USER, {
    todos: [todo("mine"), todo("theirs", { user_id: OTHER_USER })],
    categories: CATS,
    groups: GROUPS,
  }, { now: new Clock(new Date()).now });
  assertEquals((await store.listTodos()).map((t) => t.id), ["mine"]);
  await assertRejects(() => store.deleteTodos(["theirs"]), HaruError);
  await assertRejects(() => store.updateTodo("theirs", { title: "x" }), HaruError);
  assertEquals(store.todos.length, 2);
});

Deno.test("id 접두사 해석 + 모호함 + 마스터 제외", () => {
  const all = [
    todo("abcdef12-0000-4000-8000-000000000001"),
    todo("abcdef34-0000-4000-8000-000000000002"),
    todo("1234567a-0000-4000-8000-000000000003"),
    todo("99999999-0000-4000-8000-000000000004", { is_series_master: true }),
  ];
  assertEquals(resolveTodoId("1234567a", all).id, all[2].id);
  assertEquals(resolveTodoId("ABCDEF12", all).id, all[0].id);
  assertEquals(resolveTodoId(all[1].id, all).id, all[1].id);
  const amb = assertThrows(() => resolveTodoId("abcdef", all), HaruError);
  assertMatch(amb.message, /abcdef12-0000/);
  assertMatch(amb.message, /abcdef34-0000/);
  assertThrows(() => resolveTodoId("abc", all), HaruError); // 6자 미만
  assertThrows(() => resolveTodoId("999999", all), HaruError); // 마스터는 후보 아님
  assertThrows(() => resolveTodoId("ffffff", all), HaruError);
});

Deno.test("캘린더·반복 컬럼은 어떤 경로로도 쓰지 않는다", async () => {
  const { store } = makeStore([
    todo("cal", {
      calendar_event_id: "e",
      calendar_id: "primary",
      calendar_provider: "google",
      calendar_origin: "gcal",
    }),
    todo("child", { parent_id: "cal" }),
  ]);
  await store.addTodos([{ title: "새", category: "work" }, { title: "하위", parent_id: "cal" }]);
  await store.updateTodo("cal", {
    title: "제목",
    category: "daily",
    description: "d",
    schedule: { due_at: "2026-12-01T00:00:00.000Z", end_at: null, is_all_day: false, time_anchor: "end" },
  });
  await store.setStatus(["cal"], "done");
  await store.deleteTodos(["cal"], { force: true });
  assertNoForbiddenWrites(store);
  const ins = store.writes.filter((w) => w.op === "insert");
  assertEquals(ins.length, 2);
});

// 앱은 series_id / is_series_master 를 Supabase 에 올리지 않는다 — 원격 row 는 이 컬럼이 비어 있다.
// 결정적 인스턴스 id(`<마스터id>#yyyymmdd`)로 추론해야 한다.
const M = "7f3c2a10-0000-4000-8000-00000000abcd";
function appLikeSeries() {
  return [
    todo(M, { title: "매일 운동", due_at: "2026-11-15T15:00:00.000Z" }), // 원격의 마스터: 평범해 보임
    todo(`${M}#20261128`, { title: "매일 운동", due_at: "2026-11-27T15:00:00+00:00" }),
    todo(`${M}#20261129`, { title: "매일 운동", due_at: "2026-11-28T15:00:00+00:00" }),
    todo("plain001-0000-4000-8000-000000000001", { title: "일반" }),
  ];
}

Deno.test("inferSeries — 컬럼이 비어 있어도 id 로 마스터·인스턴스를 알아낸다", () => {
  const rows = inferSeries(appLikeSeries());
  const master = rows.find((t) => t.id === M)!;
  assert(master.is_series_master);
  assertEquals(master.series_id, M);
  for (const t of rows.filter((t) => t.id.includes("#"))) {
    assertEquals(t.series_id, M);
    assert(!t.is_series_master);
  }
  const plain = rows.find((t) => t.id.startsWith("plain"))!;
  assertEquals(plain.series_id, null);
  assert(!plain.is_series_master);
});

Deno.test("반복 row(앱이 쓴 모양) 는 상태·수정·삭제·카테고리 연쇄 이동 모두 거부, 아무것도 쓰지 않음", async () => {
  const { store } = makeStore([
    ...appLikeSeries(),
    todo("parent01-0000-4000-8000-000000000009", { title: "상위" }),
  ]);
  // 인스턴스가 하위로 걸린 상위 (앱 인스턴스는 마스터의 parentId 를 물려받는다)
  store.todos.push(todo(`${M}#20261130`, { title: "매일 운동", parent_id: "parent01-0000-4000-8000-000000000009" }));
  const inst = `${M}#20261128`;
  const e1 = await assertRejects(
    () => store.setStatus([inst, "plain001-0000-4000-8000-000000000001"], "done"),
    HaruError,
  );
  assertMatch(e1.message, /반복 할 일/);
  await assertRejects(() => store.setStatus([M], "done"), HaruError);
  await assertRejects(() => store.updateTodo(inst, { title: "x" }), HaruError);
  await assertRejects(() => store.updateTodo(M, { title: "x" }), HaruError);
  await assertRejects(() => store.deleteTodos([inst], { force: true }), HaruError);
  await assertRejects(() => store.deleteTodos(["parent01-0000-4000-8000-000000000009"], { force: true }), HaruError);
  await assertRejects(
    () => store.updateTodo("parent01-0000-4000-8000-000000000009", { category: "daily" }),
    HaruError,
  );
  assertEquals(store.writes.length, 0);
  // 반복이 아닌 항목은 그대로 된다
  await store.setStatus(["plain001-0000-4000-8000-000000000001"], "done");
  assertEquals(store.writes.length, 1);
});

Deno.test("PostgREST 형식(+00:00) 시각 — 같은 순간이면 바뀐 것으로 보지 않는다", async () => {
  const id = "ts000001-0000-4000-8000-000000000001";
  const { store } = makeStore([
    todo(id, {
      due_at: "2026-11-30T06:00:00+00:00",
      created_at: "2026-11-01T00:00:00+00:00",
      updated_at: "2026-11-01T00:00:00+00:00",
    }),
  ]);
  const same: ScheduleFields = {
    due_at: "2026-11-30T06:00:00.000Z",
    end_at: null,
    is_all_day: false,
    time_anchor: "start",
  };
  const r = await store.updateTodo(id, { schedule: same });
  assertEquals(r.changed, []);
  assertEquals(store.writes.length, 0);
  // 읽기 결과도 정규화돼 있다
  const row = (await store.listTodos())[0];
  assertEquals(row.due_at, "2026-11-30T06:00:00.000Z");
  assertEquals(row.created_at, "2026-11-01T00:00:00.000Z");
  // 실제로 다른 순간이면 바뀐다
  const r2 = await store.updateTodo(id, { schedule: { ...same, due_at: "2026-11-30T07:00:00.000Z" } });
  assertEquals(r2.changed, ["due_at"]);
});
