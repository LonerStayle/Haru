# 하루 MCP — 다른 에이전트 제품에 연결하기

하루 MCP 는 두 가지 방식으로 붙일 수 있습니다. 제품이 지원하는 쪽을 고르면 됩니다.

| 방식 | 무엇 | 어디서 | 준비 |
|---|---|---|---|
| **로컬 (stdio)** | 맥에서 `deno` 프로세스를 띄움 | 이 맥에 설치된 데스크톱·CLI 도구 | `mcp/local` 에서 `deno task login` 1회 (README §1) |
| **원격 (HTTP URL)** | Supabase Edge Function | 웹·폰·다른 컴퓨터 어디서나 | 이미 배포됨. URL 하나만 등록 |

> 둘 다 같은 도구 6개(`list_categories`, `list_todos`, `add_todos`, `update_todo`, `set_status`, `delete_todos`)를 제공합니다.

### 다른 컴퓨터에서 연결할 때

**원격 방식을 쓰십시오.** 그 컴퓨터에는 저장소·Deno·하루 앱이 필요 없습니다.

1. **원래 맥**에서 아래 "원격 URL" 명령으로 URL 을 복사해 비밀번호 관리자 등 안전한 곳에 보관합니다.
   토큰 파일(`~/.config/haru-mcp/remote_token`)과 `.env.local` 은 원래 맥에만 있습니다. git 에는 없습니다.
2. **다른 컴퓨터**에서 아래 "제품별 설정" 중 쓰는 제품의 **원격** 예시에 그 URL 을 넣습니다.

로컬 방식 예시의 `/Users/seobi/...` 경로는 원래 맥 기준입니다. 다른 컴퓨터에서 로컬 방식을 쓰려면 그곳의 경로로 바꾸고, `.env.local` 복사와 `deno task login` 도 새로 해야 합니다 (README §1).

---

## 공통 값

### 원격 URL (비밀값 — 저장소·채팅·스크린샷에 남기지 말 것)

```sh
# 이 맥에서 실행하면 URL 을 출력합니다 (토큰은 ~/.config/haru-mcp/remote_token, 권한 600)
REF=$(grep '^SUPABASE_URL' ~/js-work/haru/.env.local | sed -E 's#.*https?://([^.]+)\..*#\1#')
echo "https://$REF.supabase.co/functions/v1/haru-mcp/$(cat ~/.config/haru-mcp/remote_token)"
```

아래 예시의 `<HARU_URL>` 자리에 이 값을 넣습니다.
- 인증 방식: **없음 (No auth)**. 토큰이 URL 경로에 들어 있으므로 OAuth·API 키 칸은 비워 둡니다.
- 전송 방식을 고르라고 하면 **Streamable HTTP** (SSE 아님).

### 로컬 실행 명령

```
command: /opt/homebrew/bin/deno
args:
  run --config=/Users/seobi/js-work/haru/mcp/local/deno.json --frozen
  --allow-net --allow-env --allow-read=/Users/seobi/js-work/haru/.env.local,/Users/seobi/.config/haru-mcp
  --allow-write=/Users/seobi/.config/haru-mcp
  /Users/seobi/js-work/haru/mcp/local/main.ts serve
```

아래 예시에서는 `--allow-net`·`--allow-env` 를 전체 허용으로 줄였습니다. 더 좁히려면 README §2 의 목록을 그대로 쓰면 됩니다.
JSON·TOML 설정에는 `$HOME` 같은 변수가 펼쳐지지 않으므로 **절대 경로**로 적습니다.

---

## 제품별 설정

| 제품 | 로컬 | 원격 | 설정 위치 |
|---|---|---|---|
| Claude Code | ✅ (등록 완료) | ✅ | `claude mcp add` |
| Claude Desktop | ✅ | ✅ (커넥터) | `claude_desktop_config.json` / 설정 → 커넥터 |
| claude.ai (웹·폰) | — | ✅ | 설정 → 커넥터 |
| ChatGPT | — | ✅ | 설정 → 앱·커넥터 (개발자 모드) |
| Codex CLI | ✅ | ✅ | `~/.codex/config.toml` |
| Gemini CLI | ✅ | ✅ | `~/.gemini/settings.json` |
| Cursor | ✅ | ✅ | `~/.cursor/mcp.json` |
| VS Code (Copilot) | ✅ | ✅ | `.vscode/mcp.json` 또는 사용자 설정 |
| Windsurf | ✅ | ✅ | `~/.codeium/windsurf/mcp_config.json` |

### Claude Code

이미 사용자 범위(`--scope user`)로 등록돼 있습니다. 새 세션부터 바로 쓸 수 있습니다. 확인: `claude mcp list`.
원격으로 붙이려면:

```sh
claude mcp add --scope user --transport http haru-remote "<HARU_URL>"
```

### Claude Desktop

로컬 — `~/Library/Application Support/Claude/claude_desktop_config.json`:

```json
{
  "mcpServers": {
    "haru": {
      "command": "/opt/homebrew/bin/deno",
      "args": [
        "run", "--config=/Users/seobi/js-work/haru/mcp/local/deno.json", "--frozen",
        "--allow-net", "--allow-env",
        "--allow-read=/Users/seobi/js-work/haru/.env.local,/Users/seobi/.config/haru-mcp",
        "--allow-write=/Users/seobi/.config/haru-mcp",
        "/Users/seobi/js-work/haru/mcp/local/main.ts", "serve"
      ]
    }
  }
}
```

원격 — 설정 → 커넥터 → **커스텀 커넥터 추가** → 이름 `하루`, URL `<HARU_URL>`. 저장 후 Claude Desktop 을 다시 켭니다.

### claude.ai (웹·폰)

웹에서 설정 → 커넥터 → **커스텀 커넥터 추가** → URL `<HARU_URL>` (고급 설정의 OAuth 칸은 비움).
같은 계정이면 폰 Claude 앱에도 자동으로 나타납니다. 대화 화면의 도구(+) 메뉴에서 `하루` 가 켜져 있는지 확인합니다.

### ChatGPT

원격만 됩니다. 설정 → 앱·커넥터 → 고급 → **개발자 모드** 켜기 → 커넥터 만들기:
- MCP 서버 URL: `<HARU_URL>`
- 인증: **없음**

대화에서 `+` → 개발자 모드 → `하루` 를 선택하고 씁니다. 쓰기 도구(추가·수정·삭제)는 실행 전 확인을 물을 수 있습니다.

### Codex CLI (OpenAI)

`~/.codex/config.toml`:

```toml
# 로컬
[mcp_servers.haru]
command = "/opt/homebrew/bin/deno"
args = [
  "run", "--config=/Users/seobi/js-work/haru/mcp/local/deno.json", "--frozen",
  "--allow-net", "--allow-env",
  "--allow-read=/Users/seobi/js-work/haru/.env.local,/Users/seobi/.config/haru-mcp",
  "--allow-write=/Users/seobi/.config/haru-mcp",
  "/Users/seobi/js-work/haru/mcp/local/main.ts", "serve",
]

# 또는 원격
[mcp_servers.haru_remote]
url = "<HARU_URL>"
```

확인: `codex mcp list`.

### Gemini CLI

`~/.gemini/settings.json`:

```json
{
  "mcpServers": {
    "haru": {
      "command": "/opt/homebrew/bin/deno",
      "args": ["run", "--config=/Users/seobi/js-work/haru/mcp/local/deno.json", "--frozen",
               "--allow-net", "--allow-env",
               "--allow-read=/Users/seobi/js-work/haru/.env.local,/Users/seobi/.config/haru-mcp",
               "--allow-write=/Users/seobi/.config/haru-mcp",
               "/Users/seobi/js-work/haru/mcp/local/main.ts", "serve"]
    },
    "haru-remote": { "httpUrl": "<HARU_URL>" }
  }
}
```

확인: Gemini CLI 안에서 `/mcp`.

### Cursor

`~/.cursor/mcp.json` (전역) 또는 프로젝트의 `.cursor/mcp.json`:

```json
{
  "mcpServers": {
    "haru": { "command": "/opt/homebrew/bin/deno", "args": ["…로컬 실행 명령의 args 와 동일…"] },
    "haru-remote": { "url": "<HARU_URL>" }
  }
}
```

확인: Cursor 설정 → MCP 에서 초록 불.

### VS Code (GitHub Copilot 에이전트 모드)

명령 팔레트 → `MCP: Open User Configuration` (또는 프로젝트의 `.vscode/mcp.json`). 최상위 키가 `servers` 입니다:

```json
{
  "servers": {
    "haru": { "type": "stdio", "command": "/opt/homebrew/bin/deno", "args": ["…로컬 실행 명령의 args 와 동일…"] },
    "haru-remote": { "type": "http", "url": "<HARU_URL>" }
  }
}
```

### Windsurf

`~/.codeium/windsurf/mcp_config.json`:

```json
{
  "mcpServers": {
    "haru": { "command": "/opt/homebrew/bin/deno", "args": ["…로컬 실행 명령의 args 와 동일…"] },
    "haru-remote": { "serverUrl": "<HARU_URL>" }
  }
}
```

### 그 밖의 제품

MCP 를 지원하면 대부분 둘 중 하나를 받습니다.
- "명령 + 인자" 칸 → 위 **로컬 실행 명령**
- "서버 URL" 칸 (Streamable HTTP, 인증 없음) → `<HARU_URL>`

SSE 전용(구형 `/sse` 엔드포인트만 받는) 클라이언트는 지원하지 않습니다.

---

## 보안 수칙

- 원격 URL 을 **공유 저장소의 설정 파일**(예: 커밋되는 `.cursor/mcp.json`, `.vscode/mcp.json`)에 넣지 마십시오. 원격은 사용자 전역 설정에만 둡니다.
- URL 이 샜다고 의심되면 토큰을 바꿉니다:
  ```sh
  openssl rand -hex 32 > ~/.config/haru-mcp/remote_token
  supabase secrets set --remote=<프로젝트ref> --yes HARU_MCP_TOKEN=$(cat ~/.config/haru-mcp/remote_token)
  ```
  예전 URL 은 바로 막히고(404), 각 제품에 새 URL 을 다시 등록해야 합니다.
- 로컬 세션을 끊으려면 `cd mcp/local && deno task logout`.

## 연결이 안 될 때

| 증상 | 확인 |
|---|---|
| 원격이 404 | URL 끝 토큰이 `remote_token` 과 같은지. 토큰을 바꾼 뒤 옛 URL 을 쓰는 중일 수 있음 |
| 원격이 401 | 함수가 `--no-verify-jwt` 없이 배포됨 → `supabase functions deploy haru-mcp --no-verify-jwt --use-api` |
| 로컬 도구가 "로그인이 필요합니다" | `cd mcp/local && deno task status` → 안 되면 `deno task login 이메일` → `deno task login 이메일 코드` |
| 로컬이 첫 실행에서 시간 초과 | npm 패키지 첫 다운로드. `cd mcp/local && deno task check` 를 한 번 돌린 뒤 다시 시도 |
| 추가한 할 일이 캘린더에 없음 | 알려진 한계 — MCP 로 추가한 항목은 캘린더에 자동 등록되지 않음 (README "알려진 한계") |
