// 하루 MCP — 맥 로컬 진입점 (Claude Code / Claude Desktop, stdio).
//
//   deno run ... main.ts [serve]   stdio MCP 서버 (기본)
//   deno run ... main.ts login     이메일 OTP 로 1회 로그인 → ~/.config/haru-mcp/session.json (0600)
//   deno run ... main.ts logout    서버에서 세션 무효화 + 세션 파일 삭제
//   deno run ... main.ts status    로그인 상태 확인
//
// 규칙:
//  - serve 모드에서 stdout 에는 JSON-RPC 만 나간다. 로그는 전부 stderr (console.log 도 stderr 로 돌린다).
//  - SUPABASE_URL / SUPABASE_ANON_KEY 는 env → 없으면 $HARU_ENV_FILE(기본: 저장소 루트 .env.local) 에서
//    그 두 키만 읽는다. 값은 절대 로그에 찍지 않는다.
//  - 로그인 안 됐거나 설정이 없으면 프로세스를 죽이지 않고, 도구 호출이 isError 결과로 안내한다.
//  - 숨은 스위치 HARU_MCP_STORE=memory → 실제 Supabase 대신 MemoryStore (스모크 테스트 전용).

import { createClient, McpServer, type Session, StdioServerTransport, type SupabaseClient } from "./deps.ts";
import { HaruError } from "../../supabase/functions/_shared/haru_mcp/errors.ts";
import {
  type CategoryRow,
  type HaruStore,
  MemoryStore,
  type NewTodoInput,
  SupabaseStore,
  type TodoChanges,
  type TodoStatus,
} from "../../supabase/functions/_shared/haru_mcp/store.ts";
import { registerHaruTools } from "../../supabase/functions/_shared/haru_mcp/tools.ts";
import { assertTimeZone, DEFAULT_TIME_ZONE } from "../../supabase/functions/_shared/haru_mcp/dates.ts";

export const SERVER_NAME = "haru";
export const SERVER_VERSION = "0.1.0";
/** supabase-js 가 세션을 저장하는 키. 세션 파일 하나에 이 키 하나만 들어간다. */
const STORAGE_KEY = "haru-mcp-session";
const LOGIN_HINT =
  "터미널에서 `cd <하루 저장소>/mcp/local && deno task login` 을 실행해 로그인한 뒤 다시 시도해 주세요.";

const log = (...a: unknown[]) => console.error("[haru-mcp]", ...a);

// ── 설정 ────────────────────────────────────────────────────────────────

export interface SupabaseConfig {
  url: string;
  anonKey: string;
}

/** .env 형식에서 SUPABASE_URL / SUPABASE_ANON_KEY 두 키만 뽑는다. 다른 키는 읽지도 보관하지도 않는다. */
export function parseEnvFile(text: string): Partial<SupabaseConfig> {
  const out: Partial<SupabaseConfig> = {};
  for (const raw of text.split(/\r?\n/)) {
    const m = raw.match(/^\s*(?:export\s+)?(SUPABASE_URL|SUPABASE_ANON_KEY)\s*=\s*(.*)$/);
    if (!m) continue;
    let v = m[2].trim();
    const q = v[0];
    if ((q === '"' || q === "'") && v.length >= 2 && v.endsWith(q)) v = v.slice(1, -1);
    else v = v.replace(/\s+#.*$/, "").trim(); // 따옴표 없는 값의 줄끝 주석 제거
    if (!v) continue;
    if (m[1] === "SUPABASE_URL") out.url = v;
    else out.anonKey = v;
  }
  return out;
}

function env(name: string): string | undefined {
  try {
    const v = Deno.env.get(name);
    return v && v.trim() ? v.trim() : undefined;
  } catch {
    return undefined; // --allow-env 에 없는 키
  }
}

/** 이 파일 기준 저장소 루트의 .env.local (mcp/local/../../.env.local). */
export function defaultEnvFile(): string {
  return decodeURIComponent(new URL("../../.env.local", import.meta.url).pathname);
}

export function loadSupabaseConfig(): { config?: SupabaseConfig; problem?: string } {
  let url = env("SUPABASE_URL");
  let anonKey = env("SUPABASE_ANON_KEY");
  if (!url || !anonKey) {
    const file = env("HARU_ENV_FILE") ?? defaultEnvFile();
    try {
      const parsed = parseEnvFile(Deno.readTextFileSync(file));
      url ??= parsed.url;
      anonKey ??= parsed.anonKey;
    } catch (e) {
      if (!(e instanceof Deno.errors.NotFound)) {
        return { problem: `설정 파일(${file})을 읽지 못했습니다: ${e instanceof Error ? e.name : String(e)}` };
      }
    }
    if (!url || !anonKey) {
      return {
        problem:
          `Supabase 설정이 없습니다. 환경변수 SUPABASE_URL·SUPABASE_ANON_KEY 를 주거나 ${file} 에 두 값을 넣어 주세요.`,
      };
    }
  }
  try {
    new URL(url);
  } catch {
    return { problem: "SUPABASE_URL 형식이 올바르지 않습니다." };
  }
  return { config: { url: url.replace(/\/+$/, ""), anonKey } };
}

// ── 세션 파일 ───────────────────────────────────────────────────────────

export function sessionFilePath(): string {
  const override = env("HARU_SESSION_FILE");
  if (override) return override;
  const home = env("HOME");
  if (!home) throw new HaruError("HOME 환경변수를 읽을 수 없어 세션 파일 위치를 정할 수 없습니다.");
  return `${home}/.config/haru-mcp/session.json`;
}

function dirOf(path: string): string {
  const i = path.lastIndexOf("/");
  return i <= 0 ? "/" : path.slice(0, i);
}

function dirExists(dir: string): boolean {
  try {
    return Deno.statSync(dir).isDirectory;
  } catch (e) {
    if (e instanceof Deno.errors.NotFound) return false;
    throw e;
  }
}

/**
 * 파일 0600. 디렉터리는 이 함수가 새로 만들었거나 전용 디렉터리(…/haru-mcp)일 때만 0700 으로 맞춘다 —
 * HARU_SESSION_FILE 로 $HOME 같은 공용 디렉터리를 가리켜도 그 권한은 건드리지 않는다.
 * 임시 파일에 쓰고 rename 해 반쯤 쓴 파일이 남지 않게 한다.
 */
export function writeSecretFile(path: string, data: string): void {
  const dir = dirOf(path);
  const created = !dirExists(dir);
  if (created) Deno.mkdirSync(dir, { recursive: true, mode: 0o700 });
  if (created || /(^|\/)haru-mcp$/.test(dir)) Deno.chmodSync(dir, 0o700);
  const tmp = `${path}.${crypto.randomUUID()}.tmp`;
  try {
    Deno.writeTextFileSync(tmp, data, { mode: 0o600 });
    Deno.chmodSync(tmp, 0o600);
    Deno.renameSync(tmp, path);
  } catch (e) {
    try {
      Deno.removeSync(tmp);
    } catch { /* 없으면 그만 */ }
    throw e;
  }
}

function readFileOrNull(path: string): string | null {
  try {
    return Deno.readTextFileSync(path);
  } catch (e) {
    if (e instanceof Deno.errors.NotFound) return null;
    throw e;
  }
}

/**
 * supabase-js 용 저장소 어댑터 — 세션 JSON 을 파일 하나에 둔다.
 * supabase-js 가 refresh token 을 돌리면(rotation) setItem 이 불려 새 토큰이 즉시 파일에 남는다.
 * getItem 은 매번 파일을 다시 읽는다: Claude Code·Desktop 이 서버를 따로 띄워도 한쪽이 돌린 토큰을
 * 다른 쪽이 이어받는다. removeItem 은 마지막으로 읽은 내용과 같을 때만 지운다 — 다른 프로세스가 방금
 * 갱신한 세션을 낡은 토큰 실패 때문에 지워버리지 않게.
 */
export class FileSessionStorage {
  private lastSeen: string | null = null;
  constructor(readonly path: string) {}

  getItem(key: string): string | null {
    if (key !== STORAGE_KEY) return null;
    const v = readFileOrNull(this.path);
    this.lastSeen = v;
    return v;
  }

  setItem(key: string, value: string): void {
    if (key !== STORAGE_KEY) return;
    writeSecretFile(this.path, value);
    this.lastSeen = value;
  }

  removeItem(key: string): void {
    if (key !== STORAGE_KEY) return;
    const current = readFileOrNull(this.path);
    if (current === null) return;
    if (this.lastSeen !== null && current !== this.lastSeen) {
      log("다른 프로세스가 세션을 갱신해 두어 세션 파일 삭제를 건너뜁니다.");
      return;
    }
    Deno.removeSync(this.path);
    this.lastSeen = null;
  }
}

export function makeClient(config: SupabaseConfig, storage: FileSessionStorage): SupabaseClient {
  return createClient(config.url, config.anonKey, {
    auth: {
      storage,
      storageKey: STORAGE_KEY,
      persistSession: true,
      // 타이머를 두지 않는다 — getSession() 이 만료된 access token 을 그때그때 refresh 한다.
      autoRefreshToken: false,
      detectSessionInUrl: false,
    },
  });
}

/**
 * 파일의 세션을 되살린다. 만료됐으면 refreshSession 으로 갱신(새 refresh token 은 저장소 어댑터가 파일에 기록).
 * 세션이 없거나 refresh token 이 무효면 null.
 */
export async function restoreSession(client: SupabaseClient): Promise<Session | null> {
  const { data, error } = await client.auth.getSession();
  if (error) {
    log("세션 복원 실패:", error.message);
    return null;
  }
  let session = data.session;
  if (!session) return null;
  // getSession 은 만료 직전이면 이미 refresh 한다. 그래도 만료 상태면 한 번 더 명시적으로 갱신.
  if (session.expires_at && session.expires_at * 1000 <= Date.now() + 30_000) {
    const r = await client.auth.refreshSession();
    if (r.error || !r.data.session) {
      log("세션 갱신 실패:", r.error?.message ?? "세션 없음");
      return null;
    }
    session = r.data.session;
  }
  return session;
}

// ── 로그인 확인을 미루는 스토어 ────────────────────────────────────────────

/**
 * 도구가 호출될 때마다 세션을 확인하고 SupabaseStore 에 위임한다.
 * 로그인 안 됐으면 HaruError → 도구 guard 가 isError 결과로 바꾼다 (프로세스는 계속 산다).
 */
export class SessionStore implements HaruStore {
  private inner: SupabaseStore | null = null;

  constructor(
    private readonly client: SupabaseClient | null,
    private readonly configProblem?: string,
  ) {}

  get userId(): string {
    return this.inner?.userId ?? "";
  }

  private async store(): Promise<SupabaseStore> {
    if (!this.client) throw new HaruError(this.configProblem ?? "Supabase 설정이 없습니다.");
    let session: Session | null;
    try {
      session = await restoreSession(this.client);
    } catch (e) {
      throw new HaruError(`세션을 확인하지 못했습니다 (${e instanceof Error ? e.message : String(e)}).`);
    }
    if (!session) throw new HaruError(`하루에 로그인되어 있지 않습니다. ${LOGIN_HINT}`);
    const uid = session.user.id;
    if (!this.inner || this.inner.userId !== uid) this.inner = new SupabaseStore(this.client, uid);
    return this.inner;
  }

  async listCategories() {
    return (await this.store()).listCategories();
  }
  async listGroups() {
    return (await this.store()).listGroups();
  }
  async listTodos() {
    return (await this.store()).listTodos();
  }
  async addTodos(items: NewTodoInput[]) {
    return (await this.store()).addTodos(items);
  }
  async updateTodo(id: string, changes: TodoChanges) {
    return (await this.store()).updateTodo(id, changes);
  }
  async setStatus(ids: string[], status: TodoStatus) {
    return (await this.store()).setStatus(ids, status);
  }
  async deleteTodos(ids: string[], opts?: { force?: boolean }) {
    return (await this.store()).deleteTodos(ids, opts);
  }
}

// ── 스모크 테스트용 메모리 스토어 ───────────────────────────────────────────

const MEMORY_USER = "00000000-0000-4000-8000-000000000001";

function memoryStore(): MemoryStore {
  const mk = (id: string, label: string, sort: number): CategoryRow => ({
    id,
    user_id: MEMORY_USER,
    label,
    icon_code_point: 0,
    color_value: 0xff000000,
    sort_order: sort,
    is_builtin: true,
    created_at: "2026-01-01T00:00:00.000Z",
    group_id: null,
    archived: false,
  });
  return new MemoryStore(MEMORY_USER, {
    categories: [
      mk("work", "회사 할일", 0),
      mk("personal_dev", "개인개발 할일", 1),
      mk("daily", "일상 할일", 2),
      mk("long_term", "장기 목표", 3),
      mk("ideas", "개인 아이디어", 4),
    ],
  });
}

// ── 명령 ────────────────────────────────────────────────────────────────

function timeZone(): string {
  const tz = env("HARU_TZ") ?? DEFAULT_TIME_ZONE;
  try {
    return assertTimeZone(tz);
  } catch {
    log(`HARU_TZ 값이 올바른 타임존이 아니라 ${DEFAULT_TIME_ZONE} 을 씁니다.`);
    return DEFAULT_TIME_ZONE;
  }
}

async function serve(): Promise<void> {
  // stdout 은 JSON-RPC 전용. 어떤 라이브러리가 console.log 를 해도 stderr 로 간다.
  console.log = console.error;
  console.info = console.error;
  console.debug = console.error;

  let store: HaruStore;
  if (env("HARU_MCP_STORE") === "memory") {
    log("메모리 스토어로 실행합니다 (테스트 전용, 실제 데이터에 연결하지 않음).");
    store = memoryStore();
  } else {
    const { config, problem } = loadSupabaseConfig();
    if (!config) {
      log(problem);
      store = new SessionStore(null, problem);
    } else {
      let client: SupabaseClient | null = null;
      let p: string | undefined;
      try {
        client = makeClient(config, new FileSessionStorage(sessionFilePath()));
      } catch (e) {
        p = e instanceof HaruError ? e.message : `Supabase 클라이언트를 만들지 못했습니다.`;
        log(p);
      }
      store = new SessionStore(client, p);
      // 시작 시 상태만 stderr 에 알린다 (토큰·키·이메일은 찍지 않음).
      if (client) {
        restoreSession(client)
          .then((s) => log(s ? "로그인 세션 확인됨." : "로그인 필요 — `deno task login` 을 실행하세요."))
          .catch(() => log("세션 확인 실패 — 도구 호출 시 다시 시도합니다."));
      }
    }
  }

  const server = new McpServer({ name: SERVER_NAME, version: SERVER_VERSION });
  registerHaruTools(server, store, { timeZone: timeZone() });
  const transport = new StdioServerTransport();
  await server.connect(transport);
  log("stdio 서버 시작.");
}

/** TTY 면 prompt(), 아니면(파이프) stdin 에서 한 줄 읽는다. 안내 문구는 stderr. */
async function ask(question: string): Promise<string | null> {
  if (Deno.stdin.isTerminal()) return prompt(question);
  await Deno.stderr.write(new TextEncoder().encode(`${question} `));
  const buf = new Uint8Array(1);
  const bytes: number[] = [];
  while (true) {
    const n = await Deno.stdin.read(buf);
    if (n === null) break;
    if (buf[0] === 0x0a) break;
    bytes.push(buf[0]);
  }
  if (bytes.length === 0) return null;
  return new TextDecoder().decode(new Uint8Array(bytes)).replace(/\r$/, "");
}

/**
 * 인자 없이: 이메일·코드를 차례로 묻는다 (터미널용).
 * `login <email>`: 코드 메일만 보내고 끝난다. `login <email> <code>`: 코드만 확인한다.
 * 입력을 받을 수 없는 환경(Claude Code 의 `!` 명령 등)은 두 단계 인자 방식을 쓴다.
 */
async function login(args: string[] = []): Promise<number> {
  const { config, problem } = loadSupabaseConfig();
  if (!config) {
    console.error(problem);
    return 1;
  }
  const path = sessionFilePath();
  const client = makeClient(config, new FileSessionStorage(path));

  const email = (args[0] ?? await ask("하루 계정 이메일:"))?.trim();
  if (!email || !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)) {
    console.error("이메일 형식이 올바르지 않습니다.");
    console.error("입력창이 없는 환경이면: `deno task login 이메일` → 메일 확인 → `deno task login 이메일 코드`");
    return 1;
  }
  if (args[1] === undefined) {
    const sent = await client.auth.signInWithOtp({ email, options: { shouldCreateUser: false } });
    if (sent.error) {
      console.error(`인증 코드 메일을 보내지 못했습니다: ${sent.error.message}`);
      console.error("(앱에 이미 가입된 이메일만 로그인할 수 있습니다.)");
      return 1;
    }
    if (args[0] !== undefined) {
      console.error(`인증 코드 메일을 보냈습니다. 받은 코드로 \`deno task login ${email} <코드>\` 를 실행하세요.`);
      return 0;
    }
    console.error(
      "메일로 받은 인증 코드를 입력하세요. (메일에 링크만 있고 숫자 코드가 없다면 README 의 '메일 템플릿' 참고)",
    );
  }
  const token = (args[1] ?? await ask("인증 코드:"))?.replace(/\s+/g, "");
  if (!token || !/^\d{6,10}$/.test(token)) {
    console.error("인증 코드는 숫자 6자리입니다.");
    return 1;
  }
  const verified = await client.auth.verifyOtp({ email, token, type: "email" });
  if (verified.error || !verified.data.session) {
    console.error(`인증에 실패했습니다: ${verified.error?.message ?? "세션 없음"}`);
    return 1;
  }
  // supabase-js 가 저장소 어댑터로 이미 썼다 (권한 0600). 혹시 안 남았으면 같은 형식(세션 JSON)으로 남긴다.
  if (readFileOrNull(path) === null) writeSecretFile(path, JSON.stringify(verified.data.session));
  console.error(`로그인 완료. 세션을 ${path} 에 저장했습니다 (권한 600).`);
  return 0;
}

/**
 * 서버에서 이 세션의 refresh token 을 무효화(signOut scope 'local' — 앱 등 다른 기기 세션은 유지)한 뒤
 * 세션 파일을 지운다. 파일만 지우면 예전에 복사된 파일(백업·동기화)의 refresh token 이 계속 살아 있다.
 */
async function logout(): Promise<number> {
  const path = sessionFilePath();
  if (readFileOrNull(path) === null) {
    console.error("이미 로그아웃 상태입니다.");
    return 0;
  }
  let revoked = false;
  let why = "";
  const { config, problem } = loadSupabaseConfig();
  if (!config) {
    why = problem ?? "Supabase 설정이 없습니다.";
  } else {
    try {
      const { error } = await makeClient(config, new FileSessionStorage(path)).auth.signOut({ scope: "local" });
      if (error) why = error.message;
      else revoked = true;
    } catch (e) {
      why = e instanceof Error ? e.message : String(e);
    }
  }
  try {
    Deno.removeSync(path); // signOut 이 이미 지웠을 수 있다
  } catch (e) {
    if (!(e instanceof Deno.errors.NotFound)) throw e;
  }
  if (revoked) {
    console.error(`로그아웃했습니다. 서버에서 세션을 무효화하고 ${path} 를 지웠습니다.`);
    return 0;
  }
  console.error(`${path} 는 지웠지만 서버에서 세션을 무효화하지 못했습니다 (${why}).`);
  console.error("세션 파일이 유출됐을 수 있다면 앱이나 Supabase 대시보드에서 로그아웃(모든 세션)을 해 주십시오.");
  return 1;
}

async function status(): Promise<number> {
  const { config, problem } = loadSupabaseConfig();
  if (!config) {
    console.error(problem);
    return 1;
  }
  const session = await restoreSession(makeClient(config, new FileSessionStorage(sessionFilePath())));
  if (!session) {
    console.error(`로그인되어 있지 않습니다. ${LOGIN_HINT}`);
    return 1;
  }
  console.error(`로그인됨: ${session.user.email ?? "(이메일 없음)"} (사용자 ${session.user.id.slice(0, 8)}…)`);
  return 0;
}

const USAGE = "사용법: main.ts [serve|login [이메일 [코드]]|logout|status]";

if (import.meta.main) {
  const cmd = Deno.args[0] ?? "serve";
  switch (cmd) {
    case "serve":
      await serve();
      break;
    case "login":
      Deno.exit(await login(Deno.args.slice(1)));
      break;
    case "logout":
      Deno.exit(await logout());
      break;
    case "status":
      Deno.exit(await status());
      break;
    default:
      console.error(USAGE);
      Deno.exit(2);
  }
}
