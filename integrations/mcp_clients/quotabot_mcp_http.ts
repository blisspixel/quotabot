import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StreamableHTTPClientTransport } from "@modelcontextprotocol/sdk/client/streamableHttp.js";

import {
  errorMessage,
  mcpBearerHeaders,
  printRoutingDecision,
  requireLoopbackMcpUrl,
} from "./quotabot_mcp_common.js";

const rawUrl =
  process.env.QUOTABOT_MCP_URL ?? "http://127.0.0.1:8722/mcp";

const client = new Client({
  name: "quotabot-mcp-http-example",
  version: "1.0.0",
});

try {
  const url = requireLoopbackMcpUrl(rawUrl);
  const headers = mcpBearerHeaders();
  const transport = new StreamableHTTPClientTransport(url, {
    requestInit: {
      headers,
      redirect: "error",
    },
    fetch: (input, init) => {
      const timeout = AbortSignal.timeout(60_000);
      const signal = init?.signal
        ? AbortSignal.any([init.signal, timeout])
        : timeout;
      return fetch(input, { ...init, redirect: "error", signal });
    },
  });
  await client.connect(transport);
  await printRoutingDecision(client, {
    task: process.env.QUOTABOT_TASK ?? "standard",
  });
} catch (error) {
  console.error(`quotabot MCP unavailable: ${errorMessage(error)}`);
  process.exitCode = 1;
} finally {
  await client.close().catch(() => undefined);
}
