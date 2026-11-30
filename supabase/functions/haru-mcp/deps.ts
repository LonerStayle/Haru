// 원격 진입점 전용 외부 의존성 — 공용 코어(_shared/haru_mcp/deps.ts)와 반드시 같은 버전을 쓴다.
// (McpServer 인스턴스 타입이 어긋나면 registerHaruTools 에 넘길 수 없다.)
export { WebStandardStreamableHTTPServerTransport } from "npm:@modelcontextprotocol/sdk@1.32.2/server/webStandardStreamableHttp.js";
export { createClient } from "npm:@supabase/supabase-js@2.119.0";
