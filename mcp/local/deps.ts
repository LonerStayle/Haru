// 로컬 진입점 외부 의존성 — 공용 코어(_shared/haru_mcp/deps.ts)와 같은 버전으로 정확히 고정한다.
// (SDK 버전이 다르면 McpServer 인스턴스 타입이 어긋난다.)
export { McpServer } from "../../supabase/functions/_shared/haru_mcp/deps.ts";
export { StdioServerTransport } from "npm:@modelcontextprotocol/sdk@1.32.2/server/stdio.js";
export { createClient } from "npm:@supabase/supabase-js@2.119.0";
export type { Session, SupabaseClient } from "npm:@supabase/supabase-js@2.119.0";
