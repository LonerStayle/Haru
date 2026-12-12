# 하루에서 Google 할 일 연결하기

## 앱에서 설정하기

1. **설정 → 캘린더 연동 → Google Tasks**에서 Google 계정을 연결합니다. Google Calendar를 이미 연결한 경우에도 할 일 접근 권한은 별도로 요청합니다.
2. **등록할 할 일 목록**에서 하루가 새 할 일을 보낼 Google 목록을 고릅니다. 처음에는 계정에서 조회한 첫 목록이 선택됩니다.
3. Google에 있는 할 일도 가져오려면 **가져올 할 일 목록**을 선택한 뒤 **지금 동기화**를 누릅니다. 처음에는 가져올 목록이 비어 있습니다.
4. 대기함에서 카테고리를 선택하면 하루에 추가됩니다. 건너뛰면 Google 원본은 유지됩니다. 이미 완료한 항목은 새로 가져오지 않습니다.
5. 하루에서 할 일을 만들거나 편집할 때 **더보기 → 등록 위치 → Google 할 일**을 고릅니다. 날짜가 없어도 등록할 수 있습니다. Google Tasks에서 등록 여부를 확인할 때는 위에서 선택한 목록을 엽니다.

## 동기화 범위

| 항목 | 동작 |
| --- | --- |
| 제목, 메모, 날짜, 완료 여부 | 양방향으로 반영합니다. 완료 취소도 반영합니다. |
| 날짜 해제 | Google 할 일에서 날짜만 지웁니다. |
| 시각과 기간 | 하루에 보관합니다. Google Tasks로는 하루의 기준 날짜만 보냅니다. |
| 반복 | 하루에서 반복을 설정하고 Google에 등록하려면 Google 일정을 선택합니다. |
| 가져올 목록 선택 해제 | 새 항목을 가져오지 않습니다. 이미 연결한 할 일은 계속 동기화합니다. |
| 삭제 | 하루에서 연결된 할 일을 삭제하면 Google에서도 삭제합니다. Google에서 삭제하면 Google에서 가져온 항목은 하루에서도 지우고, 하루에서 만든 항목은 연결만 해제합니다. |
| 연결 해제 | 기기에서 해당 서비스의 대기함과 전송 대기열을 비웁니다. 이미 저장된 할 일은 유지합니다. |

[Google Tasks API의 할 일 데이터](https://developers.google.com/workspace/tasks/reference/rest/v1/tasks)는 날짜의 시각 부분을 저장하지 않으며 반복 규칙을 제공하지 않습니다. [목록 조회](https://developers.google.com/workspace/tasks/reference/rest/v1/tasks/list) 시 할당받은 할 일은 제외합니다.

## Google Cloud 프로젝트 설정

앱에서 사용하는 Google OAuth 클라이언트의 프로젝트에서 [Google Tasks API를 활성화](https://developers.google.com/workspace/tasks/quickstart/python#enable_the_api)하고 [할 일 읽기·쓰기 범위](https://developers.google.com/workspace/tasks/auth)인 `https://www.googleapis.com/auth/tasks`를 설정합니다. 기존 클라이언트 ID를 사용합니다. 빌드에 필요한 환경 변수는 저장소 루트의 `.env.example`에 있습니다.

로그인 후 목록 조회가 거부되면 Google Cloud에서 선택한 프로젝트와 OAuth 클라이언트의 프로젝트가 같은지, Tasks API가 켜져 있는지, 로그인한 사용자가 할 일 접근에 동의했는지 확인합니다.

## 연동 검증

일반 검증은 메모리 DB와 모의 Google 응답을 사용합니다. 화면에서 전송 취소, 수동 동기화, 대기함 분류, 윤년의 월말 반복을 확인합니다. Android에서는 `macos`를 테스트 기기의 ID로 바꿉니다.

```sh
flutter test test/src/features/calendar
LC_ALL=en_US.UTF-8 flutter test -d macos integration_test/google_sync_test.dart
```

실계정 검증은 **연결된 Google 계정에 테스트 일정을 만들고 임시 할 일 목록을 추가합니다.** macOS에서만 아래 명령으로 실행합니다. 하루의 DB와 설정은 테스트용으로 분리합니다. 앱의 Google 인증과 기본 캘린더를 사용하고, 가져온 일정 중 이번 실행에서 만든 ID만 테스트 DB에 전달합니다. 처음 연결하는 경우에만 명령에 `--dart-define=HARU_LIVE_CONSENT=true`를 추가하면 브라우저에서 권한을 요청합니다.

```sh
LC_ALL=en_US.UTF-8 flutter test -d macos --reporter expanded \
  --dart-define-from-file=.env.local \
  --dart-define=HARU_LIVE_GOOGLE=true \
  --dart-define=HARU_LIVE_UI=true \
  integration_test/google_live_sync_test.dart
```

로그의 `HARU_QA` 줄에서 측정 구간을 확인합니다. `export+get`은 저장과 즉시 전송, Google 서버 재조회까지 걸린 시간입니다. `add-button+auto+get`은 화면에서 추가를 누른 순간부터 자동 전송과 서버 재조회가 끝날 때까지 측정합니다. `pull+inbox`는 동기화를 시작한 시점부터 대기함 저장까지이며 정기 동기화 대기 시간은 제외합니다. Google 웹이나 휴대전화의 화면 갱신 시간은 별도입니다.

테스트는 종료 시 자신이 만든 데이터만 지우고 다시 조회합니다. `calendar cleanup`과 `tasks cleanup`에서 확인한 개수와 생성한 개수가 같은지 확인합니다. 강제 종료로 정리 로그가 없다면 실행 시각에 해당하는 `[하루 QA …]` 일정과 임시 목록만 확인합니다.
