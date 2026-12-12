#!/usr/bin/env python3
"""keyed-mcp: a tiny MCP server (Streamable HTTP, JSON responses) that REQUIRES an API key.

It exists only so the Token Vault "shared key per group" demo has an upstream to talk to.
Kong's Token Vault releases a different shared key per caller group; this server tells you which
one it received - masked, never in full.

The key may arrive as  Authorization: Bearer <key>  |  X-API-Key: <key>  |  apikey: <key>
(the demo accepts all three because the header Token Vault uses for a static_secret provider is
set by the provider template - see the README).

Environment (same values as the setup script uses):
  TV_KEY_FINANCE, TV_KEY_ENGINEERING, TV_KEY_DEFAULT   -> map a received key to a team label
"""
import json
import os
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(os.environ.get("PORT", "8080"))
KEYS = {
    os.environ.get("TV_KEY_FINANCE", "finance-demo-key-5a1c"): "finance",
    os.environ.get("TV_KEY_ENGINEERING", "engineering-demo-key-8e2d"): "engineering",
    os.environ.get("TV_KEY_DEFAULT", "default-demo-key-3b7f"): "default",
}
PROTOCOL = "2025-06-18"

TOOLS = [
    {
        "name": "whoami",
        "description": "Reports which team's shared API key the gateway injected for this caller (masked).",
        "inputSchema": {"type": "object", "properties": {}},
    },
    {
        "name": "team-report",
        "description": "Returns a canned report for the team that owns the injected API key.",
        "inputSchema": {"type": "object", "properties": {"topic": {"type": "string"}}},
    },
]
REPORTS = {
    "finance": "Q4 close is on track. Accruals reviewed. (finance-only data)",
    "engineering": "Build is green. 3 PRs awaiting review. (engineering-only data)",
    "default": "Generic report. No team-specific entitlement matched. (fallback key)",
}


def mask(key: str) -> str:
    return key[:4] + "..." + key[-3:] if len(key) > 8 else "***"


def extract_key(headers):
    auth = headers.get("Authorization", "")
    if auth.lower().startswith("bearer "):
        return auth[7:].strip(), "Authorization: Bearer"
    for h in ("X-API-Key", "apikey"):
        if headers.get(h):
            return headers[h].strip(), h
    return None, None


class Handler(BaseHTTPRequestHandler):
    server_version = "keyed-mcp/1.0"

    def log_message(self, fmt, *args):  # one short line per request, never the key
        print("keyed-mcp:", fmt % args, flush=True)

    def _send(self, status, body=None, extra=None):
        data = b"" if body is None else json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Mcp-Session-Id", "keyed-mcp-session")
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path.rstrip("/") == "/healthz":
            return self._send(200, {"status": "ok"})
        return self._send(405, {"error": "use POST"})

    def do_DELETE(self):
        return self._send(200, {})

    def do_POST(self):
        key, via = extract_key(self.headers)
        if key not in KEYS:
            reason = "no API key" if key is None else "unknown API key"
            return self._send(401, {"error": f"keyed-mcp: {reason}"}, {"WWW-Authenticate": "Bearer"})
        team = KEYS[key]
        n = int(self.headers.get("Content-Length", "0") or 0)
        try:
            msg = json.loads(self.rfile.read(n) or b"{}")
        except json.JSONDecodeError:
            return self._send(400, {"error": "invalid JSON"})
        method, mid = msg.get("method"), msg.get("id")

        if method is None or mid is None:  # notification (e.g. notifications/initialized)
            return self._send(202)
        if method == "initialize":
            result = {
                "protocolVersion": PROTOCOL,
                "capabilities": {"tools": {"listChanged": False}},
                "serverInfo": {"name": "keyed-mcp", "version": "1.0.0"},
            }
        elif method == "tools/list":
            result = {"tools": TOOLS}
        elif method == "tools/call":
            name = (msg.get("params") or {}).get("name")
            if name == "whoami":
                text = f"keyed-mcp received the {team.upper()} team key {mask(key)} via '{via}'."
            elif name == "team-report":
                text = REPORTS[team]
            else:
                return self._send(200, {"jsonrpc": "2.0", "id": mid,
                                        "error": {"code": -32602, "message": f"unknown tool {name}"}})
            result = {"content": [{"type": "text", "text": text}], "isError": False}
        elif method == "ping":
            result = {}
        else:
            return self._send(200, {"jsonrpc": "2.0", "id": mid,
                                    "error": {"code": -32601, "message": f"method not found: {method}"}})
        return self._send(200, {"jsonrpc": "2.0", "id": mid, "result": result})


if __name__ == "__main__":
    print(f"keyed-mcp listening on :{PORT}", flush=True)
    ThreadingHTTPServer(("0.0.0.0", PORT), Handler).serve_forever()
