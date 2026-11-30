// 로컬 진입점 스모크 테스트 — 서버를 실제 프로세스로 띄워 stdin/stdout JSON-RPC 로 검증한다.
// 실제 Supabase 에 절대 연결하지 않는다: MemoryStore(HARU_MCP_STORE=memory) 또는 127.0.0.1 의 가짜 서버만 쓴다.
// 자식 프로세스는 README 와 같은 최소 권한(--allow-*)으로 띄워, 권한이 모자라면 여기서 드러나게 한다.
import { assert, assertEquals, assertStringIncludes } from "../../supabase/functions/_shared/haru_mcp/test_deps.ts";

const MAIN = new URL("./main.ts", import.meta.url).pathname;
const ENV_KEYS = "SUPABASE_URL,SUPABASE_ANON_KEY,HARU_ENV_FILE,HARU_TZ,HARU_MCP_STORE,HARU_SESSION_FILE,HOME";
const UID = "33333333-3333-4333-8333-333333333333";

interface Rpc {
  jsonrpc: string;
  id?: number;
  result?: Record<string, unknown>;
  error?: unknown;
}

function fakeJwt(exp: number): string {
  const b64 = (o: unknown) => btoa(JSON.stringify(o)).replace(/=+$/, "").replace(/\+/g, "-").replace(/\//g, "_");
  return `${b64({ alg: "HS256", typ: "JWT" })}.${b64({ sub: UID, exp, role: "authenticated" })}.c2ln`;
}

function sessionJson(refreshToken: string, expiresAt: number) {
  return {
    access_token: fakeJwt(expiresAt),
    refresh_token: refreshToken,
    token_type: "bearer",
    expires_in: 3600,
    expires_at: expiresAt,
    user: {
      id: UID,
      aud: "authenticated",
      role: "authenticated",
      email: "me@example.com",
      app_metadata: {},
      user_metadata: {},
      created_at: "2026-01-01T00:00:00Z",
    },
  };
}

/** 가짜 Supabase (auth + PostgREST 일부). 받은 요청을 기록한다. */
function fakeSupabase() {
  const seen: { method: string; path: string; search: string; auth: string | null; body: string }[] = [];
  const todos: Record<string, unknown>[] = [];
  const server = Deno.serve({ hostname: "127.0.0.1", port: 0, onListen() {} }, async (req) => {
    const u = new URL(req.url);
    const body = req.method === "GET" ? "" : await req.text();
    seen.push({ method: req.method, path: u.pathname, search: u.search, auth: req.headers.get("authorization"), body });
    const json = (v: unknown, status = 200) =>
      new Response(JSON.stringify(v), { status, headers: { "content-type": "application/json" } });
    const now = Math.floor(Date.now() / 1000);
    if (u.pathname === "/auth/v1/token") {
      const rt = JSON.parse(body).refresh_token;
      if (rt === "rt-old") return json({ ...sessionJson("rt-new", now + 3600) });
      return json({ code: 400, error_code: "refresh_token_not_found", msg: "Invalid Refresh Token" }, 400);
    }
    if (u.pathname === "/auth/v1/otp") return json({});
    if (u.pathname === "/auth/v1/logout") return new Response(null, { status: 204 });
    if (u.pathname === "/auth/v1/verify") {
      const b = JSON.parse(body);
      if (b.token !== "123456") {
        return json({ code: 403, error_code: "otp_expired", msg: "Token has expired or is invalid" }, 403);
      }
      return json(sessionJson("rt-login", now + 3600));
    }
    if (u.pathname === "/rest/v1/categories") {
      return json([{
        id: "work",
        user_id: UID,
        label: "회사 할일",
        icon_code_point: 0,
        color_value: 0,
        sort_order: 0,
        is_builtin: true,
        created_at: "2026-01-01T00:00:00Z",
        group_id: null,
        archived: false,
      }]);
    }
    if (u.pathname === "/rest/v1/groups") return json([]);
    if (u.pathname === "/rest/v1/todos" && req.method === "GET") return json(todos);
    if (u.pathname === "/rest/v1/todos" && req.method === "POST") {
      const rows = JSON.parse(body);
      todos.push(...rows);
      return json(rows, 201);
    }
    return json({ message: "not found" }, 404);
  });
  return { url: `http://127.0.0.1:${server.addr.port}`, seen, server };
}

/** 서버 자식 프로세스 + 줄 단위 JSON-RPC 클라이언트. stdout 의 모든 줄을 모아 나중에 검사한다. */
function spawn(args: string[], env: Record<string, string>, dir: string, net: string | null) {
  const perms = [
    net ? `--allow-net=${net}` : "",
    `--allow-env=${ENV_KEYS}`,
    `--allow-read=${dir}`,
    `--allow-write=${dir}`,
  ].filter(Boolean);
  const child = new Deno.Command(Deno.execPath(), {
    args: ["run", "--quiet", ...perms, MAIN, ...args],
    env: { HOME: dir, ...env },
    clearEnv: true,
    stdin: "piped",
    stdout: "piped",
    stderr: "piped",
  }).spawn();
  const writer = child.stdin.getWriter();
  const stdoutLines: string[] = [];
  const waiters = new Map<number, (r: Rpc) => void>();
  const reader = (async () => {
    let buf = "";
    for await (const chunk of child.stdout.pipeThrough(new TextDecoderStream())) {
      buf += chunk;
      let i;
      while ((i = buf.indexOf("\n")) >= 0) {
        const line = buf.slice(0, i);
        buf = buf.slice(i + 1);
        stdoutLines.push(line);
        try {
          const msg = JSON.parse(line) as Rpc;
          if (typeof msg.id === "number") waiters.get(msg.id)?.(msg);
        } catch { /* 검사 단계에서 실패로 잡는다 */ }
      }
    }
    if (buf) stdoutLines.push(buf);
  })();
  const stderrP = new Response(child.stderr).text();
  let nextId = 1;
  const enc = new TextEncoder();
  return {
    stdoutLines,
    async notify(method: string, params: unknown = {}) {
      await writer.write(enc.encode(JSON.stringify({ jsonrpc: "2.0", method, params }) + "\n"));
    },
    async request(method: string, params: unknown = {}): Promise<Rpc> {
      const id = nextId++;
      const p = new Promise<Rpc>((res, rej) => {
        waiters.set(id, res);
        setTimeout(() => rej(new Error(`응답 없음: ${method}`)), 30_000);
      });
      await writer.write(enc.encode(JSON.stringify({ jsonrpc: "2.0", id, method, params }) + "\n"));
      return await p;
    },
    async close() {
      await writer.close();
      const status = await child.status;
      await reader;
      return { status, stderr: await stderrP };
    },
  };
}

async function handshake(c: ReturnType<typeof spawn>) {
  const init = await c.request("initialize", {
    protocolVersion: "2025-06-18",
    capabilities: {},
    clientInfo: { name: "smoke", version: "0" },
  });
  assertEquals(init.jsonrpc, "2.0");
  assertEquals((init.result?.serverInfo as { name: string }).name, "haru");
  await c.notify("notifications/initialized");
}

function text(r: Rpc): string {
  return ((r.result?.content as { text: string }[]) ?? []).map((x) => x.text).join("\n");
}

function assertOnlyJsonRpc(lines: string[]) {
  assert(lines.length > 0, "stdout 이 비어 있음");
  for (const l of lines) {
    const m = JSON.parse(l); // JSON 이 아니면 여기서 실패
    assertEquals(m.jsonrpc, "2.0", `JSON-RPC 가 아닌 stdout 줄: ${l}`);
  }
}

Deno.test("serve(memory): initialize → tools/list → add_todos → list_todos, stdout 은 JSON-RPC 만", async () => {
  const dir = await Deno.makeTempDir();
  const c = spawn(["serve"], { HARU_MCP_STORE: "memory", HARU_TZ: "Asia/Seoul" }, dir, null);
  await handshake(c);
  const list = await c.request("tools/list");
  const names = (list.result?.tools as { name: string }[]).map((t) => t.name).sort();
  assertEquals(names, ["add_todos", "delete_todos", "list_categories", "list_todos", "set_status", "update_todo"]);

  const add = await c.request("tools/call", {
    name: "add_todos",
    arguments: { items: [{ title: "스모크 테스트 할 일", category: "회사", date: "today", time: "15:00" }] },
  });
  assert(!add.result?.isError, text(add));
  assertStringIncludes(text(add), "스모크 테스트 할 일");

  const today = await c.request("tools/call", { name: "list_todos", arguments: { view: "today" } });
  assert(!today.result?.isError, text(today));
  assertStringIncludes(text(today), "스모크 테스트 할 일");
  assertStringIncludes(text(today), "회사 할일");

  const { status, stderr } = await c.close();
  assert(status.success, `종료 코드 ${status.code}: ${stderr}`);
  assertOnlyJsonRpc(c.stdoutLines);
  assertEquals(c.stdoutLines.length, 4); // initialize, tools/list, add_todos, list_todos 응답만
  await Deno.remove(dir, { recursive: true });
});

Deno.test("serve: 로그인 전이면 도구가 isError 로 로그인 안내, 프로세스는 계속 산다", async () => {
  const fake = fakeSupabase();
  const dir = await Deno.makeTempDir();
  const c = spawn(["serve"], { SUPABASE_URL: fake.url, SUPABASE_ANON_KEY: "anon-test" }, dir, "127.0.0.1");
  await handshake(c);
  const r = await c.request("tools/call", { name: "list_categories", arguments: {} });
  assertEquals(r.result?.isError, true);
  assertStringIncludes(text(r), "deno task login");
  const again = await c.request("tools/list"); // 죽지 않았다
  assert(Array.isArray(again.result?.tools));
  const { stderr } = await c.close();
  assertOnlyJsonRpc(c.stdoutLines);
  assert(!stderr.includes("anon-test"), "anon key 가 로그에 찍힘");
  assertEquals(fake.seen.filter((s) => s.path.startsWith("/rest/")).length, 0);
  await fake.server.shutdown();
  await Deno.remove(dir, { recursive: true });
});

Deno.test("serve: 설정이 없으면 도구가 isError 로 설정 안내", async () => {
  const dir = await Deno.makeTempDir();
  const c = spawn(["serve"], { HARU_ENV_FILE: `${dir}/none.env` }, dir, null);
  await handshake(c);
  const r = await c.request("tools/call", { name: "list_todos", arguments: {} });
  assertEquals(r.result?.isError, true);
  assertStringIncludes(text(r), "SUPABASE_URL");
  await c.close();
  assertOnlyJsonRpc(c.stdoutLines);
  await Deno.remove(dir, { recursive: true });
});

Deno.test("serve: 만료된 세션을 refresh 하고 새 refresh token 을 0600 파일에 저장, 쿼리는 user_id 로 제한", async () => {
  const fake = fakeSupabase();
  const dir = await Deno.makeTempDir();
  const cfg = `${dir}/.config/haru-mcp`;
  await Deno.mkdir(cfg, { recursive: true });
  const file = `${cfg}/session.json`;
  await Deno.writeTextFile(file, JSON.stringify(sessionJson("rt-old", Math.floor(Date.now() / 1000) - 60)));
  // URL·키는 env 대신 HARU_ENV_FILE 로 — 파일 파싱 경로도 함께 검증.
  const envFile = `${dir}/test.env`;
  await Deno.writeTextFile(
    envFile,
    `# test\nOTHER=x\nSUPABASE_URL="${fake.url}"\nexport SUPABASE_ANON_KEY=anon-test # c\n`,
  );
  const c = spawn(["serve"], { HARU_ENV_FILE: envFile }, dir, "127.0.0.1");
  await handshake(c);
  const add = await c.request("tools/call", {
    name: "add_todos",
    arguments: { items: [{ title: "원격 추가", category: "work" }] },
  });
  assert(!add.result?.isError, text(add));
  const r = await c.request("tools/call", { name: "list_todos", arguments: { view: "all" } });
  assert(!r.result?.isError, text(r));
  assertStringIncludes(text(r), "원격 추가");
  const { stderr } = await c.close();
  assertOnlyJsonRpc(c.stdoutLines);
  assert(!stderr.includes("anon-test") && !stderr.includes("rt-new"), "비밀값이 로그에 찍힘");

  const refreshes = fake.seen.filter((s) => s.path === "/auth/v1/token");
  assert(refreshes.length >= 1);
  assertEquals(JSON.parse(refreshes[0].body).refresh_token, "rt-old");
  const rest = fake.seen.filter((s) => s.path.startsWith("/rest/"));
  assert(rest.length > 0);
  for (const s of rest) {
    assertStringIncludes(s.auth ?? "", "Bearer ");
    assert(!s.auth!.includes("anon-test"), "REST 요청이 사용자 토큰 대신 anon key 로 감");
    if (s.method === "GET") assertStringIncludes(s.search, `user_id=eq.${UID}`);
  }
  const inserted = JSON.parse(rest.find((s) => s.method === "POST")!.body)[0];
  assertEquals(inserted.user_id, UID);
  assertEquals(inserted.calendar_origin, "app");

  const saved = JSON.parse(await Deno.readTextFile(file));
  assertEquals(saved.refresh_token, "rt-new");
  assertEquals((await Deno.stat(file)).mode! & 0o777, 0o600);
  assertEquals((await Deno.stat(cfg)).mode! & 0o777, 0o700);
  await fake.server.shutdown();
  await Deno.remove(dir, { recursive: true });
});

Deno.test("login(파이프 입력) → 세션 0600 저장 → logout 이 삭제", async () => {
  const fake = fakeSupabase();
  const dir = await Deno.makeTempDir();
  const env = { SUPABASE_URL: fake.url, SUPABASE_ANON_KEY: "anon-test" };
  const run = async (cmd: string, input: string) => {
    const child = new Deno.Command(Deno.execPath(), {
      args: [
        "run",
        "--quiet",
        "--allow-net=127.0.0.1",
        `--allow-env=${ENV_KEYS}`,
        `--allow-read=${dir}`,
        `--allow-write=${dir}`,
        MAIN,
        cmd,
      ],
      env: { HOME: dir, ...env },
      clearEnv: true,
      stdin: "piped",
      stdout: "piped",
      stderr: "piped",
    }).spawn();
    const w = child.stdin.getWriter();
    await w.write(new TextEncoder().encode(input));
    await w.close();
    const out = await child.output();
    return {
      code: out.code,
      stdout: new TextDecoder().decode(out.stdout),
      stderr: new TextDecoder().decode(out.stderr),
    };
  };
  const bad = await run("login", "me@example.com\n000000\n");
  assertEquals(bad.code, 1);
  const file = `${dir}/.config/haru-mcp/session.json`;
  const login = await run("login", "me@example.com\n123456\n");
  assertEquals(login.code, 0, login.stderr);
  assertStringIncludes(login.stderr, "로그인 완료");
  const otp = fake.seen.find((s) => s.path === "/auth/v1/otp")!;
  assertEquals(JSON.parse(otp.body).create_user, false);
  const verify = fake.seen.filter((s) => s.path === "/auth/v1/verify").at(-1)!;
  assertEquals(JSON.parse(verify.body).type, "email");
  assertEquals(JSON.parse(await Deno.readTextFile(file)).refresh_token, "rt-login");
  assertEquals((await Deno.stat(file)).mode! & 0o777, 0o600);

  const status = await run("status", "");
  assertEquals(status.code, 0, status.stderr);
  assertStringIncludes(status.stderr, "로그인됨");

  const out = await run("logout", "");
  assertEquals(out.code, 0, out.stderr);
  assertStringIncludes(out.stderr, "무효화");
  // 파일만 지우지 않고 서버에서 이 세션(scope=local)의 refresh token 을 무효화한다
  const revoke = fake.seen.find((s) => s.path === "/auth/v1/logout");
  assert(revoke, "logout 이 서버 signOut 을 부르지 않음");
  assertStringIncludes(revoke.search, "scope=local");
  assertStringIncludes(revoke.auth ?? "", "Bearer ");
  let exists = true;
  try {
    await Deno.stat(file);
  } catch {
    exists = false;
  }
  assertEquals(exists, false);
  const again = await run("logout", "");
  assertEquals(again.code, 0);
  assertStringIncludes(again.stderr, "이미 로그아웃");
  await fake.server.shutdown();
  await Deno.remove(dir, { recursive: true });
});
