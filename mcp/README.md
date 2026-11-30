# 하루 MCP 서버

Claude 가 하루의 할 일을 조회·추가·상태 변경·수정·삭제할 수 있게 해 주는 MCP 서버입니다.
같은 도구를 두 곳에서 띄웁니다.

| 실행 위치 | 쓰는 곳 | 인증 |
|---|---|---|
| 맥 로컬 (`mcp/local/main.ts`, Deno, stdio) | Claude Code, Claude Desktop | 이메일 OTP 로 한 번 로그인 → `~/.config/haru-mcp/session.json` (권한 600) |
| Supabase Edge Function (`supabase/functions/haru-mcp`) | claude.ai (폰·웹) 커스텀 커넥터 | 아래 "원격 (claude.ai)" 참고 |

다른 에이전트 제품(ChatGPT·Codex·Gemini CLI·Cursor·VS Code 등) 연결법: [`CONNECT.md`](CONNECT.md)

도구 정의와 데이터 규칙은 `supabase/functions/_shared/haru_mcp/` 에 한 번만 구현되어 있고, 두 진입점이 같은 코드를 씁니다.
설계 문서: `docs/features/2026-11-30-haru-mcp/haru-mcp-design.md`

## 준비물

- Deno 2.x (`brew install deno`). 아래 예시는 `/opt/homebrew/bin/deno` 기준입니다. `which deno` 로 확인하세요.
- 저장소 루트의 `.env.local` 에 `SUPABASE_URL`, `SUPABASE_ANON_KEY` (앱 빌드에 쓰는 그 파일).
  서버는 이 파일에서 **이 두 키만** 읽고 값은 로그에 남기지 않습니다.
  다른 위치의 파일을 쓰려면 `HARU_ENV_FILE=/경로/.env`, 또는 환경변수 `SUPABASE_URL`·`SUPABASE_ANON_KEY` 를 직접 주면 됩니다 (환경변수가 우선).

## 1. 로그인 (한 번만)

```sh
cd <하루 저장소>/mcp/local
deno task login     # 이메일 입력 → 메일로 온 6자리 코드 입력
# 입력창이 없는 곳(Claude Code 의 ! 명령 등)에서는 두 단계로:
deno task login 이메일          # 코드 메일 발송
deno task login 이메일 123456   # 받은 코드로 로그인
deno task status    # 로그인 상태 확인
deno task logout    # 서버에서 이 세션 무효화 + 세션 파일 삭제
```

- 앱에 이미 가입된 이메일만 로그인됩니다 (새 계정을 만들지 않음).
- 앱 로그인과 같은 메일(6자리 코드)을 씁니다. 메일에 링크만 있고 숫자가 없다면 Supabase 대시보드 → Authentication → Email Templates → Magic Link 템플릿에 `{{ .Token }}` 이 있는지 확인하세요.
- refresh token 은 `~/.config/haru-mcp/session.json` (디렉터리 700, 파일 600) 에 저장되고, 갱신(rotation)될 때마다 같은 파일에 덮어씁니다.
  Claude Code 와 Claude Desktop 이 서버를 각각 띄워도 같은 파일을 이어서 씁니다.
- 로그인 전에도 서버는 뜹니다. 이때 도구를 부르면 "로그인이 필요합니다" 오류 결과가 돌아옵니다.

## 2. Claude Code 에 등록

첫 실행 때 npm 패키지를 내려받느라 몇 초 걸릴 수 있습니다. 미리 `cd mcp/local && deno task check` 를 한 번 돌려 두면 빠릅니다.

```sh
HARU=/Users/<나>/js-work/haru          # 하루 저장소 절대 경로
claude mcp add --scope user haru -- /opt/homebrew/bin/deno run \
  --config=$HARU/mcp/local/deno.json --frozen \
  --allow-net=<프로젝트ref>.supabase.co \
  --allow-env=SUPABASE_URL,SUPABASE_ANON_KEY,HARU_ENV_FILE,HARU_TZ,HARU_MCP_STORE,HARU_SESSION_FILE,HOME \
  --allow-read=$HARU/.env.local,$HOME/.config/haru-mcp \
  --allow-write=$HOME/.config/haru-mcp \
  $HARU/mcp/local/main.ts serve
```

- `--config … --frozen`: `mcp/local/deno.lock` 에 고정된 버전·무결성 해시 그대로만 받습니다 (하위 npm 의존성이 몰래 바뀌지 않게). 의존성을 올릴 땐 `cd mcp/local && deno check main.ts main_test.ts smoke_test.ts` 로 lock 을 다시 만들고 함께 커밋하세요.
- `<프로젝트ref>.supabase.co` 는 `SUPABASE_URL` 의 호스트입니다. 귀찮으면 `--allow-net` (전체 허용) 으로 둬도 동작합니다.
- 셸이 `$HARU`·`$HOME` 을 등록 시점에 절대 경로로 펼쳐 저장합니다.
- 확인: `claude mcp list` 에서 `haru ... ✓ Connected`.

## 3. Claude Desktop 에 등록

`~/Library/Application Support/Claude/claude_desktop_config.json` 의 `mcpServers` 에 추가하고 Claude Desktop 을 다시 켭니다.
JSON 에는 `$HOME` 이 펼쳐지지 않으므로 **모든 경로를 절대 경로로** 적어야 합니다.

```json
{
  "mcpServers": {
    "haru": {
      "command": "/opt/homebrew/bin/deno",
      "args": [
        "run",
        "--config=/Users/<나>/js-work/haru/mcp/local/deno.json",
        "--frozen",
        "--allow-net=<프로젝트ref>.supabase.co",
        "--allow-env=SUPABASE_URL,SUPABASE_ANON_KEY,HARU_ENV_FILE,HARU_TZ,HARU_MCP_STORE,HARU_SESSION_FILE,HOME",
        "--allow-read=/Users/<나>/js-work/haru/.env.local,/Users/<나>/.config/haru-mcp",
        "--allow-write=/Users/<나>/.config/haru-mcp",
        "/Users/<나>/js-work/haru/mcp/local/main.ts",
        "serve"
      ]
    }
  }
}
```

로그는 stderr 로만 나갑니다 (Claude Desktop: `~/Library/Logs/Claude/mcp-server-haru.log`). stdout 은 JSON-RPC 전용입니다.

### 선택 환경변수

| 이름 | 뜻 |
|---|---|
| `HARU_TZ` | '오늘'·날짜 계산 타임존 (기본 `Asia/Seoul`). 잘못된 값이면 기본값으로 동작 |
| `HARU_ENV_FILE` | `.env.local` 대신 읽을 파일 (그 경로를 `--allow-read` 에도 추가) |
| `HARU_SESSION_FILE` | 세션 파일 위치 바꾸기 (그 디렉터리를 `--allow-read`·`--allow-write` 에도 추가). 이미 있는 디렉터리의 권한은 바꾸지 않으니 전용 디렉터리를 쓰세요 |

## 도구

| 도구 | 하는 일 |
|---|---|
| `list_categories` | 카테고리 id·이름·그룹·보관 여부·남은 할 일 수 |
| `list_todos` | `view`: `today`(앱의 오늘 화면과 같은 규칙 — 이월 포함) / `upcoming`(내일부터 `days`일, 기본 7) / `all` / `done`(최근 완료). 필터 `category`(id 또는 이름), `query`(제목·설명 부분일치), `include_done`, `include_archived`, `limit` |
| `add_todos` | `items[]` 일괄 추가 (1개도 배열). `title`, `category`, `date`(YYYY-MM-DD·`today`·`tomorrow`·오늘·내일·모레), `time`(HH:mm), `end_date`/`end_time`(기간), `deadline`(마감 시각), `description`, `parent_id`(하위 할 일), `type`(`task`/`note`) |
| `update_todo` | `id` + 바꿀 필드 (위와 같은 필드, `clear_date`, 일부 일정 필드는 `null` 로 지우기) |
| `set_status` | `ids[]` + `status`: `todo`(미완료) / `in_progress`(진행중) / `done`(완료) |
| `delete_todos` | `ids[]` (하위 할 일까지 삭제). 캘린더에 연결된 항목은 `force: true` 없이는 거부 |

- id 는 전체 id 또는 6자 이상의 고유 앞부분(목록의 `[8자 id]`)을 받습니다. 모호하면 후보를 보여 주며 거부합니다.
- 오류는 프로세스를 죽이지 않고 `isError` 결과(한국어 안내)로 돌아옵니다.

예시 요청: "오늘 할 일 보여줘", "회사 할일에 '주간 보고서' 내일 오후 3시로 추가", "a1b2c3 완료 처리".

## 알려진 한계

- **구글 캘린더 미등록**: MCP 로 추가·수정한 날짜 있는 할 일은 구글 캘린더에 자동 등록되지 않습니다 (캘린더 연동은 앱 안에서만 동작).
- **반복 할 일은 읽기 전용**: 앱의 동기화(`lib/src/data/remote/supabase_todos_api.dart` 의 `_toRow`/`_fromRow`)가
  `series_id`·`recurrence_rule`·`recurrence_end_at`·`is_series_master` 를 Supabase 에 올리지 않아, 원격에서는 반복 할 일이
  평범한 할 일과 구별되지 않습니다. 원격 row 가 앱에 내려가면 앱은 그 항목의 반복 정보를 비워 덮어쓰므로, 외부에서 체크·수정·삭제하면
  반복이 멈추거나 완료한 회차가 미완료로 되살아납니다. 그래서 MCP 는 앱의 결정적 인스턴스 id(`<마스터id>#yyyymmdd`)로 반복을 추론해
  마스터는 목록에서 빼고, 반복 할 일(마스터·회차, 그리고 회차를 하위로 둔 항목의 삭제·카테고리 이동)은 상태 변경·수정·삭제를 모두 거부합니다.
  회차가 아직 하나도 없는 반복(시작일이 미래)은 추론할 수 없어 평범한 할 일처럼 보이니 건드리지 마세요.
  **근본 해결(선행 조건)**: 앱의 `_toRow`/`_fromRow` 가 반복 컬럼 4개를 동기화하도록 고쳐야 합니다 (MCP 범위 밖, 앱 작업).
- **캘린더 연결 항목 수정·완료**: 앱은 원격(MCP) 변경을 캘린더 연동을 거치지 않고 로컬에 바로 반영합니다. 그래서 캘린더에 연결된 할 일의
  제목·일정·종류·완료를 MCP 로 바꿔도 구글 캘린더 일정은 그대로 남습니다 (응답에 경고가 붙습니다). 맞추려면 앱에서 그 할 일을 수정하거나
  캘린더에서 직접 고치세요.
- **로그아웃**: `deno task logout` 은 서버에서 이 세션(scope=local, 앱 등 다른 기기 세션은 유지)의 refresh token 을 무효화한 뒤
  파일을 지웁니다. 무효화에 실패하면 그렇게 알리고 종료 코드 1 을 돌려줍니다 — 이때는 앱이나 Supabase 대시보드에서 모든 세션 로그아웃을 하세요.
- **캘린더 연결 항목 삭제**: 외부 삭제는 캘린더 일정을 지우지 못해 고아 일정이 남으므로 기본 거부합니다. `force: true` 로 지우면 캘린더 일정은 직접 지워야 합니다.
- **이월은 표시만**: '오늘' 목록의 이월은 앱과 같은 규칙으로 계산해 보여 줄 뿐 DB 를 바꾸지 않습니다.

## 개발

```sh
cd mcp/local
deno task check   # 타입 검사
deno task test    # 단위 + stdio 스모크 테스트 (실제 Supabase 에 연결하지 않음: 메모리 스토어 / 127.0.0.1 가짜 서버)
cd ../../supabase/functions/_shared/haru_mcp && deno task test   # 공용 코어 테스트
```

`HARU_MCP_STORE=memory` 는 테스트 전용 숨은 스위치입니다 (실제 데이터 대신 메모리 스토어로 실행).

## 원격 (claude.ai)

폰·웹의 claude.ai 에서 쓰려면 Edge Function 으로 배포하고, 비밀 URL 을 커스텀 커넥터로 등록합니다.
URL 에 든 토큰이 곧 비밀번호입니다. 아는 사람은 누구나 할 일을 읽고 쓸 수 있으니 공유하지 마십시오.

| 단계 | 명령·작업 |
|---|---|
| CLI 설치·로그인 (1회) | `brew install supabase/tap/supabase` → `supabase login` |
| 프로젝트 연결 (1회) | 저장소 루트에서 `supabase link --project-ref <프로젝트ref>` (`SUPABASE_URL` 의 앞부분) |
| 토큰 만들기 | `openssl rand -hex 32` (64자) |
| 사용자 id | `jq -r .user.id ~/.config/haru-mcp/session.json` (로컬 로그인 후), 또는 대시보드 → Authentication → Users |
| 비밀값 등록 | `supabase secrets set HARU_MCP_TOKEN=<토큰> HARU_USER_ID=<사용자 id>` |
| 배포 | `supabase functions deploy haru-mcp --no-verify-jwt` |
| claude.ai 등록 | 설정 → 커넥터 → 커스텀 커넥터 추가 → URL `https://<프로젝트ref>.supabase.co/functions/v1/haru-mcp/<토큰>` (OAuth 칸은 비움) |

- `--no-verify-jwt` 가 빠지면 claude.ai 요청이 Supabase 게이트웨이에서 401 로 막힙니다.
- `SUPABASE_URL`·`SUPABASE_SERVICE_ROLE_KEY` 는 Edge 런타임이 자동으로 넣어 줍니다. 등록하지 마십시오.
- `HARU_MCP_STORE` 는 로컬 테스트 전용입니다. 배포 환경에 절대 설정하지 마십시오.
- 토큰이 틀리거나 설정이 없으면 빈 본문 404 를 돌려줍니다 (함수의 존재를 숨김).
- **토큰 교체**: 새 토큰으로 `supabase secrets set HARU_MCP_TOKEN=…` → claude.ai 커넥터 URL 을 새 토큰으로 바꿈. 예전 URL 은 즉시 막힙니다.
- 데스크톱 앱에서 커넥터를 추가하면 같은 계정의 폰 claude.ai 앱에서도 쓸 수 있습니다.
