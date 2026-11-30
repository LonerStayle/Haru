import { assertEquals } from "../../supabase/functions/_shared/haru_mcp/test_deps.ts";
import { FileSessionStorage, parseEnvFile, writeSecretFile } from "./main.ts";

Deno.test("parseEnvFile: 두 키만, 따옴표·export·주석 처리", () => {
  const r = parseEnvFile(
    [
      "# 주석",
      "GOOGLE_OAUTH_CLIENT_ID_DESKTOP=secret-should-be-ignored",
      'SUPABASE_URL="https://example.supabase.co"',
      "export SUPABASE_ANON_KEY=abc.def  # 줄끝 주석",
      "SUPABASE_URL_OTHER=nope",
    ].join("\n"),
  );
  assertEquals(r, { url: "https://example.supabase.co", anonKey: "abc.def" });
  assertEquals(Object.keys(r).sort(), ["anonKey", "url"]);
});

Deno.test("parseEnvFile: 빈 값은 없는 것으로", () => {
  assertEquals(parseEnvFile("SUPABASE_URL=\nSUPABASE_ANON_KEY=''\n"), {});
});

Deno.test("FileSessionStorage: 0600 저장, 다른 프로세스가 갱신한 세션은 지우지 않음", async () => {
  const dir = await Deno.makeTempDir();
  const path = `${dir}/sub/session.json`;
  const s = new FileSessionStorage(path);
  const key = "haru-mcp-session";
  assertEquals(s.getItem(key), null);
  s.setItem(key, "v1");
  assertEquals((await Deno.stat(path)).mode! & 0o777, 0o600);
  assertEquals((await Deno.stat(`${dir}/sub`)).mode! & 0o777, 0o700);
  assertEquals(s.getItem("other"), null);
  // 다른 프로세스가 갱신 → 이 인스턴스의 removeItem 은 건너뜀
  new FileSessionStorage(path).setItem(key, "v2");
  s.removeItem(key);
  assertEquals(await Deno.readTextFile(path), "v2");
  // 최신을 읽은 뒤면 지운다
  assertEquals(s.getItem(key), "v2");
  s.removeItem(key);
  assertEquals(new FileSessionStorage(path).getItem(key), null);
  await Deno.remove(dir, { recursive: true });
});

Deno.test("writeSecretFile: 이미 있는 공용 디렉터리(HARU_SESSION_FILE 지정)의 권한은 건드리지 않는다", async () => {
  const shared = await Deno.makeTempDir();
  await Deno.chmod(shared, 0o755);
  writeSecretFile(`${shared}/haru-session.json`, "s");
  assertEquals((await Deno.stat(shared)).mode! & 0o777, 0o755);
  assertEquals((await Deno.stat(`${shared}/haru-session.json`)).mode! & 0o777, 0o600);
  // 새로 만든 디렉터리, 또는 기존 전용 디렉터리(…/haru-mcp)는 0700
  writeSecretFile(`${shared}/new/s.json`, "s");
  assertEquals((await Deno.stat(`${shared}/new`)).mode! & 0o777, 0o700);
  await Deno.mkdir(`${shared}/haru-mcp`, { mode: 0o755 });
  writeSecretFile(`${shared}/haru-mcp/session.json`, "s");
  assertEquals((await Deno.stat(`${shared}/haru-mcp`)).mode! & 0o777, 0o700);
  await Deno.remove(shared, { recursive: true });
});
