// 하루 MCP — 원격 진입점 (Supabase Edge Function, claude.ai 커스텀 커넥터용).
//
// 경로: /haru-mcp/<HARU_MCP_TOKEN>   (Supabase 는 /functions/v1/haru-mcp/... 를 이 함수로 보낸다)
// 전송: Streamable HTTP, stateless — 요청마다 McpServer + transport 를 새로 만든다.
// 인증: 비밀 URL 토큰(상수 시간 비교). 토큰 없음/불일치, 또는 서버 토큰 미설정·32자 미만 → 빈 본문 404
//       (존재 자체를 숨긴다).
// 데이터: service_role key + 고정 HARU_USER_ID. RLS 가 없으므로 모든 쿼리의 user_id 범위 제한은
//        공용 코어(SupabaseStore)가 책임진다.
//
// 배포 시 반드시 --no-verify-jwt (claude.ai 는 Supabase JWT 를 보내지 않는다). mcp/README.md 참고.
//
// 환경변수
//   HARU_MCP_TOKEN            (필수, 32자 이상)  비밀 URL 토큰
//   HARU_USER_ID              (필수)             하루 사용자 auth.users.id
//   SUPABASE_URL              (Edge 자동 제공)
//   SUPABASE_SERVICE_ROLE_KEY (Edge 자동 제공)
//   HARU_TZ                   (선택, 기본 Asia/Seoul)
//   HARU_MCP_STORE=memory     (숨김, 로컬 테스트 전용) 실제 DB 대신 프로세스 메모리 저장소. HARU_MCP_PORT 로 포트 지정.

import { McpServer } from "../_shared/haru_mcp/deps.ts";
import { type CategoryRow, type HaruStore, MemoryStore, SupabaseStore } from "../_shared/haru_mcp/store.ts";
import { registerHaruTools } from "../_shared/haru_mcp/tools.ts";
import { createClient, WebStandardStreamableHTTPServerTransport } from "./deps.ts";

const FUNCTION_SLUG = "haru-mcp";
const MIN_TOKEN_LENGTH = 32;
const SERVER_INFO = { name: "haru", version: "1.0.0" };

const notFound = () => new Response(null, { status: 404 });
const misconfigured = () =>
  new Response("misconfigured", { status: 500, headers: { "content-type": "text/plain; charset=utf-8" } });

// ── 토큰 ──────────────────────────────────────────────────────────────

/** 경로에서 토큰 추출. `.../haru-mcp/<token>` 형태만 허용 (접두사는 무엇이든). */
export function tokenFromPath(pathname: string): string | null {
  const segs = pathname.split("/").filter((s) => s.length > 0);
  const i = segs.lastIndexOf(FUNCTION_SLUG);
  if (i < 0 || i !== segs.length - 2) return null;
  try {
    return decodeURIComponent(segs[i + 1]);
  } catch {
    return null;
  }
}

/** 상수 시간 비교 — 양쪽을 SHA-256 으로 고정 길이로 만든 뒤 XOR 누적 (길이 차이도 새지 않는다). */
export async function tokenEquals(given: string, expected: string): Promise<boolean> {
  const enc = new TextEncoder();
  const [a, b] = await Promise.all([
    crypto.subtle.digest("SHA-256", enc.encode(given)),
    crypto.subtle.digest("SHA-256", enc.encode(expected)),
  ]);
  const x = new Uint8Array(a);
  const y = new Uint8Array(b);
  let diff = 0;
  for (let k = 0; k < x.length; k++) diff |= x[k] ^ y[k];
  return diff === 0;
}

// ── 저장소 ────────────────────────────────────────────────────────────

interface Config {
  timeZone?: string;
  makeStore: () => HaruStore;
}

let memoryStore: MemoryStore | null = null;

/** 로컬 테스트 전용 메모리 저장소 — 요청 간에 유지되도록 프로세스 단일 인스턴스. 실제 DB 와 무관. */
function getMemoryStore(): MemoryStore {
  if (memoryStore) return memoryStore;
  const user = "00000000-0000-4000-8000-000000000000";
  const mk = (id: string, label: string, sort: number): CategoryRow => ({
    id,
    user_id: user,
    label,
    icon_code_point: 0,
    color_value: 0xff000000,
    sort_order: sort,
    is_builtin: true,
    created_at: "2026-01-01T00:00:00.000Z",
    group_id: null,
    archived: false,
  });
  memoryStore = new MemoryStore(user, {
    categories: [
      mk("work", "회사 할일", 0),
      mk("dev", "개인개발 할일", 1),
      mk("life", "일상 할일", 2),
    ],
  });
  return memoryStore;
}

/** 토큰 확인 이후에만 호출한다. 문제가 있으면 null (→ 500 misconfigured, 상세 비공개). */
function loadConfig(): Config | null {
  const timeZone = Deno.env.get("HARU_TZ") || undefined;
  if (Deno.env.get("HARU_MCP_STORE") === "memory") {
    return { timeZone, makeStore: getMemoryStore };
  }
  const url = Deno.env.get("SUPABASE_URL");
  const key = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  const userId = Deno.env.get("HARU_USER_ID");
  if (!url || !key || !userId) return null;
  return {
    timeZone,
    makeStore: () => {
      const client = createClient(url, key, {
        auth: { persistSession: false, autoRefreshToken: false, detectSessionInUrl: false },
      });
      return new SupabaseStore(client, userId);
    },
  };
}

// ── 핸들러 ────────────────────────────────────────────────────────────

export async function handler(req: Request): Promise<Response> {
  // 토큰이 없거나 약하면 누구에게나 빈 404 — 함수의 존재도, 비밀이 약하다는 사실도 드러내지 않는다.
  const expected = Deno.env.get("HARU_MCP_TOKEN");
  if (!expected || expected.length < MIN_TOKEN_LENGTH) {
    console.error("[haru-mcp] HARU_MCP_TOKEN 이 없거나 너무 짧습니다 (32자 이상 필요) — 모든 요청을 404 로 막습니다");
    return notFound();
  }

  const given = tokenFromPath(new URL(req.url).pathname);
  if (given === null || !(await tokenEquals(given, expected))) return notFound();

  // stateless: GET(SSE 스트림)·DELETE(세션 종료)는 의미가 없다. GET 을 열어두면 Edge 함수가 끝나지 않는다.
  if (req.method !== "POST") {
    return new Response(null, { status: 405, headers: { allow: "POST" } });
  }

  const config = loadConfig();
  if (!config) {
    console.error("[haru-mcp] 환경변수 누락 (SUPABASE_URL / SUPABASE_SERVICE_ROLE_KEY / HARU_USER_ID)");
    return misconfigured();
  }

  let server: McpServer;
  try {
    server = new McpServer(SERVER_INFO);
    registerHaruTools(server, config.makeStore(), { timeZone: config.timeZone });
  } catch (e) {
    // 잘못된 HARU_TZ 등 — 상세는 로그에만.
    console.error("[haru-mcp] 서버 초기화 실패:", e instanceof Error ? e.message : e);
    return misconfigured();
  }

  const transport = new WebStandardStreamableHTTPServerTransport({
    sessionIdGenerator: undefined,
    enableJsonResponse: true,
  });
  try {
    await server.connect(transport);
    // enableJsonResponse: 모든 응답이 모인 뒤 Response 가 만들어지므로 이후 close 해도 안전하다.
    return await transport.handleRequest(req);
  } catch (e) {
    console.error("[haru-mcp] 요청 처리 실패:", e instanceof Error ? e.message : e);
    return new Response(
      JSON.stringify({ jsonrpc: "2.0", error: { code: -32603, message: "내부 오류" }, id: null }),
      { status: 500, headers: { "content-type": "application/json" } },
    );
  } finally {
    await server.close().catch(() => {});
  }
}

const devPort = Deno.env.get("HARU_MCP_STORE") === "memory" ? Number(Deno.env.get("HARU_MCP_PORT")) : NaN;
Deno.serve(Number.isFinite(devPort) && devPort > 0 ? { port: devPort } : {}, handler);
