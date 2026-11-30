# 하루 MCP 서버 설계

Claude 가 하루의 할 일을 조회·추가·상태변경·수정·삭제하도록 MCP 서버를 만든다.
같은 도구 정의를 두 곳에서 띄운다.

| 실행 위치 | 쓰는 곳 | 전송 | 인증 |
|---|---|---|---|
| 맥 로컬 (`mcp/local/main.ts`, Deno) | Claude Code, Claude Desktop | stdio | 이메일 OTP 1회 로그인 → refresh token 을 `~/.config/haru-mcp/session.json` (0600) 에 보관. anon key + RLS |
| Supabase Edge Function (`supabase/functions/haru-mcp/index.ts`) | claude.ai (폰·웹) 커스텀 커넥터 | Streamable HTTP (stateless) | 비밀 URL: `/haru-mcp/<HARU_MCP_TOKEN>`. service_role key + 고정 `HARU_USER_ID`. 토큰 비교는 상수 시간 |

## 코드 배치 (전부 Deno TypeScript, npm: specifier)

```
supabase/functions/_shared/haru_mcp/   ← 공용 코어 (런타임 중립: Deno.* 직접 호출 금지, 설정은 인자로 받음)
  store.ts          HaruStore 인터페이스 + SupabaseStore + MemoryStore(테스트용)
  dates.ts          로컬 타임존(기본 Asia/Seoul, 설정 가능) ↔ UTC 변환, '오늘' 판정
  tools.ts          registerHaruTools(server, store, opts) — MCP 도구 등록
  *_test.ts         deno test
supabase/functions/haru-mcp/index.ts    ← 원격 진입점
mcp/local/main.ts                       ← 로컬 진입점 (`serve` 기본, `login`, `logout`)
mcp/README.md                           ← 설치·등록·배포 안내 (한국어)
```

## 데이터 규칙 (앱 동기화를 깨지 않기 위한 필수 규칙)

- 스키마는 `solo_todo` (`.schema('solo_todo')`). 테이블 `todos`, `categories`, `groups`. 컬럼은 `supabase/schema.sql` 참고.
- 모든 조회·쓰기에 `user_id = <사용자>` 조건을 명시한다 (원격은 service_role 이라 RLS 가 없다).
- insert: `id` = uuid v4 문자열, `calendar_origin='app'`, `created_at`/`updated_at` = now(UTC), `type` 기본 `'task'`.
  `sort_order` = 같은 형제(같은 `category` + 같은 `parent_id`, NULL=루트) 의 최소 sort_order − 1 (형제 없으면 −1).
- update: 바뀐 컬럼만 PATCH. **매번 `updated_at = now()`** (트리거 없음, 앱은 updated_at 이 더 클 때만 원격 변경 수용).
  카테고리를 바꾸면 새 카테고리 형제 최소 − 1 로 sort_order 갱신. 그 외 수정은 sort_order 유지.
- 절대 쓰지 않는 컬럼: `calendar_event_id`, `calendar_id`, `calendar_provider`, `calendar_origin`(insert 의 'app' 제외), `series_id`, `recurrence_rule`, `recurrence_end_at`, `is_series_master`.
- 상태 3종: 미완료(started_at·done_at 둘 다 null) / 진행중(started_at 만) / 완료(done_at 설정 + started_at null). note(`type='note'`)는 상태 변경 불가.
- 날짜 모드: 없음(due_at null) / 종일(due_at = 로컬 자정의 UTC, is_all_day=true, end_at null) / 시작시각(time_anchor='start') / 마감시각(time_anchor='end') / 기간(due_at=시작, end_at=끝, is_all_day 로 시각 표시 여부).
- 삭제: 하드 삭제. `parent_id` 체인으로 하위 전부 삭제. `calendar_event_id` 가 있는 항목(하위 포함)은 `force: true` 없이는 거부 — 외부 삭제는 캘린더 일정을 지우지 못해 고아 일정이 남기 때문 (이유를 응답에 설명).
- 목록에서 `is_series_master=true` 제외, 보관(archived) 카테고리의 할 일은 기본 제외.
- 이월은 DB 를 바꾸지 않는다. '오늘' 목록은 앱의 규칙을 그대로 계산한다 — `lib/src/domain/policies/carryover_policy.dart` 와 앱의 오늘 목록 provider(예: `visibleTodayTodos`, `watchTodayTodos`) 를 읽고 동일하게 구현.
- 알려진 한계 (README 에 적기): 외부에서 추가한 날짜 있는 할 일은 캘린더에 자동 등록되지 않는다 / 반복 일정 인스턴스를 수정하면 앱 로컬의 반복 연결이 끊길 수 있다.

## 도구

| 도구 | 하는 일 |
|---|---|
| `list_categories` | 카테고리 id·이름·그룹·보관 여부·남은 할 일 수 |
| `list_todos` | `view`: `today`(앱과 같은 규칙, 이월 포함) / `upcoming`(내일~N일) / `all` / `done`(최근 완료). 필터: `category`(id 또는 이름), `query`(제목·설명 부분일치), `include_done`, `limit`. 출력은 짧은 id(앞 8자)·제목·카테고리 이름·상태·로컬 날짜·하위 여부. |
| `add_todos` | `items[]` 일괄 추가 (1개도 배열). 항목: `title`, `category`(id 또는 이름; 모르면 오류로 후보 제시), `date`(YYYY-MM-DD, `today`/`tomorrow` 허용), `time`(HH:mm), `end_date`/`end_time`, `deadline`(true면 time_anchor='end'), `description`, `parent_id`, `type`('task'|'note') |
| `update_todo` | `id` + 바꿀 필드 (위와 같은 필드 + `clear_date`) |
| `set_status` | `ids[]` + `status`: `todo` / `in_progress` / `done` |
| `delete_todos` | `ids[]` + `force` |

- id 인자는 전체 id 또는 6자 이상 고유 접두사를 받는다. 모호하면 후보와 함께 오류.
- 도구 설명·오류 메시지는 한국어. 오류는 `isError: true` 결과로 돌려준다 (throw 로 프로세스를 죽이지 않는다).
- 응답은 사람이 읽을 짧은 텍스트 + 필요 시 JSON.
