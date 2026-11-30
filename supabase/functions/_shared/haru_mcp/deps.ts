// 외부 의존성 단일 출처 — 버전은 정확히 고정한다 (npm: specifier).
// 진입점(로컬 stdio / Edge Function)도 같은 버전을 써야 McpServer 인스턴스 타입이 맞는다.
//
// 진입점용 경로 (같은 SDK 버전):
//   npm:@modelcontextprotocol/sdk@1.32.2/server/mcp.js                       → McpServer
//   npm:@modelcontextprotocol/sdk@1.32.2/server/stdio.js                     → StdioServerTransport
//   npm:@modelcontextprotocol/sdk@1.32.2/server/webStandardStreamableHttp.js → WebStandardStreamableHTTPServerTransport
export { McpServer } from "npm:@modelcontextprotocol/sdk@1.32.2/server/mcp.js";
export type { CallToolResult } from "npm:@modelcontextprotocol/sdk@1.32.2/types.js";
export { z } from "npm:zod@4.6.7";
export type { SupabaseClient } from "npm:@supabase/supabase-js@2.119.0";
