/**
 * 사용자(Claude)에게 그대로 보여줄 수 있는 오류. 메시지는 한국어.
 * 도구 핸들러가 잡아 `isError: true` 결과로 바꾼다 — 프로세스를 죽이지 않는다.
 */
export class HaruError extends Error {
  constructor(message: string) {
    super(message);
    this.name = "HaruError";
  }
}
