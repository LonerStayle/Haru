// MCP 프로토콜 왕복으로 도구를 검증한다 (InMemoryTransport + 실제 SDK Client). 네트워크 없음.
import { assert, assertEquals, assertFalse, assertMatch, assertStringIncludes } from "./test_deps.ts";
import { Client, InMemoryTransport } from "./test_deps.ts";
import { McpServer } from "./deps.ts";
import { resolveCategory } from "./tools.ts";
import { registerHaruTools } from "./tools.ts";
import type { MemoryStore, TodoRow } from "./store.ts";
import { CATS, Clock, makeStore, todo } from "./test_fixtures.ts";

const NOW = new Date("2026-11-30T03:00:00.000Z"); // 서울 11/30 12:00

async function connect(seed: TodoRow[] = []) {
  const clock = new Clock(NOW);
  const { store } = makeStore(seed, clock);
  const server = new McpServer({ name: "haru-test", version: "0.0.0" });
  registerHaruTools(server, store, { timeZone: "Asia/Seoul", now: clock.now });
  const [a, b] = InMemoryTransport.createLinkedPair();
  const client = new Client({ name: "test", version: "0.0.0" });
  await Promise.all([server.connect(a), client.connect(b)]);
  const call = async (name: string, args: Record<string, unknown> = {}) => {
    const r = await client.callTool({ name, arguments: args });
    const text = (r.content as { type: string; text: string }[]).map((c) => c.text).join("\n");
    return { isError: !!r.isError, text };
  };
  return { client, server, store: store as MemoryStore, clock, call, close: () => client.close() };
}

Deno.test("도구 6종 등록", async () => {
  const t = await connect();
  const { tools } = await t.client.listTools();
  assertEquals(tools.map((x: { name: string }) => x.name).sort(), [
    "add_todos",
    "delete_todos",
    "list_categories",
    "list_todos",
    "set_status",
    "update_todo",
  ]);
  await t.close();
});

Deno.test("카테고리 조회 — id / 이름 / 부분일치 / 모호·없음은 후보 제시", () => {
  assertEquals(resolveCategory("work", CATS).id, "work");
  assertEquals(resolveCategory("회사 할일", CATS).id, "work");
  assertEquals(resolveCategory("회사할일", CATS).id, "work");
  assertEquals(resolveCategory("개인", CATS).id, "personal_dev");
  let msg = "";
  try {
    resolveCategory("할일", CATS); // 회사 할일 / 일상 할일
  } catch (e) {
    msg = (e as Error).message;
  }
  assertStringIncludes(msg, "여러 개");
  assertStringIncludes(msg, "일상 할일");
  try {
    resolveCategory("없는거", CATS);
  } catch (e) {
    msg = (e as Error).message;
  }
  assertStringIncludes(msg, "찾지 못했습니다");
  assertStringIncludes(msg, "개인개발 (id: personal_dev)");
});

Deno.test("add_todos — 이름으로 카테고리, today 종일, 시각, 오류는 isError", async () => {
  const t = await connect();
  const r = await t.call("add_todos", {
    items: [
      { title: "장보기", category: "일상", date: "today" },
      { title: "회의", category: "work", date: "tomorrow", time: "15:00" },
    ],
  });
  assertFalse(r.isError, r.text);
  assertStringIncludes(r.text, "2개 추가");
  const rows = await t.store.listTodos();
  const shop = rows.find((x) => x.title === "장보기")!;
  assertEquals(shop.category, "daily");
  assertEquals(shop.due_at, "2026-11-29T15:00:00.000Z");
  assert(shop.is_all_day);
  const meet = rows.find((x) => x.title === "회의")!;
  assertEquals(meet.due_at, "2026-12-01T06:00:00.000Z");

  const bad = await t.call("add_todos", { items: [{ title: "x", category: "없는카테고리" }] });
  assert(bad.isError);
  assertStringIncludes(bad.text, "회사 할일 (id: work)");
  const bad2 = await t.call("add_todos", { items: [{ title: "x", category: "work", date: "2026-13-01" }] });
  assert(bad2.isError);
  assertEquals((await t.store.listTodos()).length, 2);
  await t.close();
});

Deno.test("list_todos today — 이월·오늘완료 포함, 미래·무날짜·메모·보관 제외, 반복 접기", async () => {
  const t = await connect([
    todo("carry001", { title: "지난주 일", due_at: "2026-11-20T15:00:00.000Z" }),
    todo("today001", { title: "오늘 일", due_at: "2026-11-29T15:00:00.000Z", is_all_day: true }),
    todo("donetd01", { title: "오늘 끝냄", due_at: "2026-11-25T15:00:00.000Z", done_at: "2026-11-30T01:00:00.000Z" }),
    todo("doneyd01", { title: "어제 끝냄", due_at: "2026-11-29T15:00:00.000Z", done_at: "2026-11-29T10:00:00.000Z" }),
    todo("future01", { title: "내일 일", due_at: "2026-11-30T15:00:00.000Z" }),
    todo("nodate01", { title: "날짜 없음" }),
    todo("note0001", { title: "메모", type: "note", due_at: "2026-11-29T15:00:00.000Z" }),
    todo("archiv01", { title: "보관 카테고리 일", category: "cat-old", due_at: "2026-11-29T15:00:00.000Z" }),
    todo("grparc01", { title: "보관 그룹 일", category: "cat-g", due_at: "2026-11-29T15:00:00.000Z" }),
    todo("master01", {
      title: "반복 마스터",
      series_id: "s1",
      is_series_master: true,
      due_at: "2026-11-01T15:00:00.000Z",
    }),
    todo("inst0001", { title: "반복 11/28", series_id: "s1", due_at: "2026-11-27T15:00:00.000Z" }),
    todo("inst0002", { title: "반복 11/29", series_id: "s1", due_at: "2026-11-28T15:00:00.000Z" }),
    todo("inst0003", { title: "반복 11/30", series_id: "s1", due_at: "2026-11-29T15:00:00.000Z" }),
  ]);
  const r = await t.call("list_todos", { view: "today" });
  assertFalse(r.isError, r.text);
  assertStringIncludes(r.text, "오늘 (2026-11-30)");
  assertMatch(r.text, /\[carry001\] □ 지난주 일 .*\(이월\)/);
  assertStringIncludes(r.text, "[today001] □ 오늘 일");
  assertStringIncludes(r.text, "[donetd01] ◯ 오늘 끝냄");
  assertStringIncludes(r.text, "[inst0001]");
  assertStringIncludes(r.text, "같은 반복 외 2건");
  for (
    const hidden of [
      "doneyd01",
      "future01",
      "nodate01",
      "note0001",
      "archiv01",
      "grparc01",
      "master01",
      "inst0002",
      "inst0003",
    ]
  ) {
    assertFalse(r.text.includes(hidden), `${hidden} 는 오늘에 없어야 합니다\n${r.text}`);
  }
  // 미체크가 완료보다 먼저
  assert(r.text.indexOf("today001") < r.text.indexOf("donetd01"));

  const withArchived = await t.call("list_todos", { view: "today", include_archived: true });
  assertStringIncludes(withArchived.text, "archiv01");
  const upcoming = await t.call("list_todos", { view: "upcoming", days: 3 });
  assertStringIncludes(upcoming.text, "future01");
  assertFalse(upcoming.text.includes("today001"));
  const all = await t.call("list_todos", { view: "all", category: "회사 할일" });
  assertStringIncludes(all.text, "nodate01");
  assertFalse(all.text.includes("master01"));
  const done = await t.call("list_todos", { view: "done" });
  assert(done.text.indexOf("donetd01") < done.text.indexOf("doneyd01"));
  const q = await t.call("list_todos", { view: "all", query: "지난주" });
  assertStringIncludes(q.text, "— 1개");
  await t.close();
});

Deno.test("update_todo / set_status / delete_todos — 접두사 id, 메모 거부, 캘린더 가드", async () => {
  const t = await connect([
    todo("abc12345-0000-4000-8000-000000000001", { title: "원래 제목", due_at: "2026-11-30T00:00:00.000Z" }),
    todo("abc12399-0000-4000-8000-000000000002", { title: "다른 것" }),
    todo("note1234-0000-4000-8000-000000000003", { title: "메모", type: "note" }),
    todo("cal12345-0000-4000-8000-000000000004", { title: "캘린더", calendar_event_id: "evt" }),
  ]);
  const amb = await t.call("update_todo", { id: "abc123", title: "x" });
  assert(amb.isError);
  assertStringIncludes(amb.text, "여러 할 일");

  t.clock.advance(5000);
  const up = await t.call("update_todo", { id: "abc12345", title: "새 제목", time: "09:00", date: "2026-12-02" });
  assertFalse(up.isError, up.text);
  const row = (await t.store.listTodos()).find((x) => x.id.startsWith("abc12345"))!;
  assertEquals(row.title, "새 제목");
  assertEquals(row.due_at, "2026-12-02T00:00:00.000Z");
  assertEquals(row.updated_at, t.clock.now().toISOString());

  const st = await t.call("set_status", { ids: ["abc12345", "note1234"], status: "done" });
  assert(st.isError);
  assertStringIncludes(st.text, "메모");
  const st2 = await t.call("set_status", { ids: ["abc12345"], status: "in_progress" });
  assertFalse(st2.isError, st2.text);
  assertStringIncludes(st2.text, "△");

  const del = await t.call("delete_todos", { ids: ["cal12345"] });
  assert(del.isError);
  assertStringIncludes(del.text, "force: true");
  const del2 = await t.call("delete_todos", { ids: ["cal12345"], force: true });
  assertFalse(del2.isError, del2.text);
  assertEquals((await t.store.listTodos()).length, 3);
  await t.close();
});

Deno.test("list_categories — 그룹·보관·남은 수", async () => {
  const t = await connect([
    todo("w1"),
    todo("w2", { done_at: "2026-11-30T00:00:00.000Z" }),
    todo("w3", { type: "note" }),
  ]);
  const r = await t.call("list_categories");
  assertFalse(r.isError);
  assertStringIncludes(r.text, "회사 할일 (id: work) · 그룹: 미분류 · 남은 1");
  assertStringIncludes(r.text, "옛 프로젝트 (id: cat-old) · 그룹: 미분류 · 남은 0 · 보관됨");
  assertStringIncludes(r.text, "그룹: 보관된 그룹 · 남은 0 · 보관됨");
  await t.close();
});

Deno.test("오늘 — 앱이 쓴 모양의 반복(컬럼 비어 있음): 마스터 숨김, 인스턴스 접기, 일괄 완료 거부", async () => {
  const M = "5e1d0c00-0000-4000-8000-0000000000aa";
  const t = await connect([
    todo(M, { title: "매일 물 마시기", due_at: "2026-11-15T15:00:00+00:00" }),
    todo(`${M}#20261128`, { title: "매일 물 마시기", due_at: "2026-11-27T15:00:00+00:00" }),
    todo(`${M}#20261129`, { title: "매일 물 마시기", due_at: "2026-11-28T15:00:00+00:00" }),
    todo(`${M}#20261130`, { title: "매일 물 마시기", due_at: "2026-11-29T15:00:00+00:00" }),
    todo("plainaa1-0000-4000-8000-000000000001", { title: "보고서", due_at: "2026-11-29T15:00:00+00:00" }),
  ]);
  const r = await t.call("list_todos", { view: "today" });
  assertFalse(r.isError, r.text);
  assertStringIncludes(r.text, "— 2개"); // 반복 1(접힘) + 보고서
  assertStringIncludes(r.text, "같은 반복 외 2건");
  assertStringIncludes(r.text, "반복(앱에서만 변경)");
  const all = await t.call("list_todos", { view: "all" });
  assertFalse(all.text.includes(`[${M.slice(0, 8)}] □ 매일 물 마시기 · 회사 할일 · 2026-11-16`), all.text);

  const done = await t.call("set_status", { ids: [`${M}#20261128`, "plainaa1"], status: "done" });
  assert(done.isError);
  assertStringIncludes(done.text, "반복 할 일");
  assertEquals(t.store.writes.length, 0);
  await t.close();
});

Deno.test("캘린더 연결 항목 수정·완료 — 캘린더에 반영되지 않는다고 경고", async () => {
  const t = await connect([
    todo("calaaaa1-0000-4000-8000-000000000001", {
      title: "회의",
      due_at: "2026-12-01T01:00:00.000Z",
      calendar_event_id: "evt",
    }),
  ]);
  const up = await t.call("update_todo", { id: "calaaaa1", time: "15:00" });
  assertFalse(up.isError, up.text);
  assertStringIncludes(up.text, "캘린더 일정에 반영되지 않습니다");
  assertFalse(up.text.includes("다음 동기화 때 반영"));
  const st = await t.call("set_status", { ids: ["calaaaa1"], status: "done" });
  assertStringIncludes(st.text, "캘린더 일정에 반영되지 않습니다");
  await t.close();
});

Deno.test("update_todo — 마감 항목을 time: null 로 종일 전환", async () => {
  const t = await connect([
    todo("dlaaaaa1-0000-4000-8000-000000000001", {
      title: "제출",
      due_at: "2026-12-01T09:00:00.000Z",
      time_anchor: "end",
    }),
  ]);
  const r = await t.call("update_todo", { id: "dlaaaaa1", time: null });
  assertFalse(r.isError, r.text);
  const row = (await t.store.listTodos())[0];
  assert(row.is_all_day);
  assertEquals(row.time_anchor, "start");
  await t.close();
});
