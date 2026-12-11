#!/usr/bin/env bash
# Shared helpers. Source this file; do not execute it.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# ---- load .env ---------------------------------------------------------------------------------
if [[ -f "$ROOT_DIR/.env" ]]; then
  set -a
  # shellcheck disable=SC1091
  source "$ROOT_DIR/.env"
  set +a
fi

# Token Vault values written by scripts/06-token-vault-setup.sh (git-ignored, optional)
if [[ -f "$ROOT_DIR/.env.vault" ]]; then
  set -a
  # shellcheck disable=SC1091
  source "$ROOT_DIR/.env.vault"
  set +a
fi

# AI Gateway created by scripts/07-kong-dp-up.sh. Sourced last on purpose: it overrides AI_GATEWAY_ID from .env.
if [[ -f "$ROOT_DIR/.env.gateway" ]]; then
  set -a
  # shellcheck disable=SC1091
  source "$ROOT_DIR/.env.gateway"
  set +a
fi

# kongctl: region comes from env (config path konnect.region), token is passed with --pat
export KONGCTL_DEFAULT_KONNECT_REGION="${KONNECT_REGION:-us}"
export AI_GATEWAY_ID KEY_ALICE KEY_BOB KEY_CAROL KEY_DAVE KEYCLOAK_GATEWAY_CLIENT_SECRET
export KI_ISSUER_URL TV_DIRECTORY_NAME TV_GITHUB_PROVIDER TV_KEYED_PROVIDER
export KI_ALICE_AGENT_ID KI_ALICE_AGENT_SECRET KI_ALICE_AGENT_SUB KI_BOB_AGENT_ID KI_BOB_AGENT_SECRET KI_BOB_AGENT_SUB

# Keycloak as seen from your Mac. The token issuer follows the host used to reach Keycloak (no fixed KC_HOSTNAME).
# Kong's strategy expects http://keycloak:8080/..., so set KEYCLOAK_HOST_URL=http://keycloak:8080 in .env and add
# '127.0.0.1 keycloak' to /etc/hosts; with the localhost default the issuer would be http://localhost:8080/...
KEYCLOAK_HOST_URL="${KEYCLOAK_HOST_URL:-http://localhost:8080}"
KEYCLOAK_REALM="${KEYCLOAK_REALM:-kong-mcp}"
KONG_PROXY_URL="${KONG_PROXY_URL:-http://localhost:8000}"

# ---- pretty output -----------------------------------------------------------------------------
if [[ -t 1 ]]; then
  C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'; C_DIM=$'\033[2m'
  C_RED=$'\033[31m'; C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'; C_BLUE=$'\033[34m'; C_CYAN=$'\033[36m'
else
  C_RESET=; C_BOLD=; C_DIM=; C_RED=; C_GREEN=; C_YELLOW=; C_BLUE=; C_CYAN=
fi
info()  { echo "${C_BLUE}==>${C_RESET} $*"; }
ok()    { echo "${C_GREEN} ok${C_RESET} $*"; }
warn()  { echo "${C_YELLOW}warn${C_RESET} $*" >&2; }
fail()  { echo "${C_RED}FAIL${C_RESET} $*" >&2; exit 1; }
step()  { echo; echo "${C_BOLD}${C_CYAN}### $*${C_RESET}"; }

need_cmd() { command -v "$1" >/dev/null 2>&1 || fail "'$1' not found in PATH. $2"; }
need_env() { local v; for v in "$@"; do [[ -n "${!v:-}" ]] || fail "$v is not set. Edit $ROOT_DIR/.env (see .env.example)."; done; }

kc() { kongctl "$@" --pat "$KONNECT_TOKEN"; }

# ---- Keycloak tokens ---------------------------------------------------------------------------
# user_token <username> <password>  -> access token (password grant via the public mcp-cli client)
user_token() {
  curl -sS -X POST "$KEYCLOAK_HOST_URL/realms/$KEYCLOAK_REALM/protocol/openid-connect/token" \
    -d grant_type=password -d client_id=mcp-cli -d "username=$1" -d "password=$2" \
    | jq -r '.access_token // empty'
}
# agent_token -> access token for the weather-agent service account (client credentials)
agent_token() {
  curl -sS -X POST "$KEYCLOAK_HOST_URL/realms/$KEYCLOAK_REALM/protocol/openid-connect/token" \
    -d grant_type=client_credentials \
    -d "client_id=${KEYCLOAK_AGENT_CLIENT_ID:-weather-agent}" \
    -d "client_secret=${KEYCLOAK_AGENT_CLIENT_SECRET:-weather-agent-secret}" \
    | jq -r '.access_token // empty'
}

# ---- MCP over Streamable HTTP -----------------------------------------------------------------
# All helpers take: <endpoint-url> then optional extra curl args (auth headers), and set globals.
#   mcp_init   <url> [curl args...]   -> MCP_STATUS (HTTP status), MCP_SESSION (Mcp-Session-Id), MCP_REQID
#   mcp_rpc    <url> <session> <method> <params-json> [curl args...] -> MCP_STATUS, MCP_BODY (JSON), MCP_REQID
MCP_PROTOCOL_VERSION="2025-06-18"
MCP_STATUS=""; MCP_SESSION=""; MCP_BODY=""; MCP_REQID=""
_MCP_ID=0

# Streamable HTTP replies are either plain JSON or an SSE stream ("event: message\ndata: {...}").
_mcp_json() { # stdin -> JSON
  local raw; raw="$(cat)"
  if grep -q '^data:' <<<"$raw"; then sed -n 's/^data: *//p' <<<"$raw" | tail -1; else printf '%s' "$raw"; fi
}

mcp_init() {
  local url="$1"; shift
  local hdr body
  hdr="$(mktemp)"; body="$(mktemp)"
  MCP_STATUS="$(curl -sS -o "$body" -D "$hdr" -w '%{http_code}' -X POST "$url" \
    -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' "$@" \
    --data "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"$MCP_PROTOCOL_VERSION\",\"capabilities\":{},\"clientInfo\":{\"name\":\"kong-weather-demo\",\"version\":\"1.0.0\"}}}")"
  MCP_SESSION="$(grep -i '^mcp-session-id:' "$hdr" | tr -d '\r' | awk '{print $2}' || true)"
  MCP_REQID="$(grep -i '^x-request-id:' "$hdr" | tr -d '\r' | awk '{print $2}' || true)"
  MCP_BODY="$(_mcp_json < "$body")"
  rm -f "$hdr" "$body"
  if [[ "$MCP_STATUS" == "200" ]]; then
    local sess_hdr=(); [[ -n "$MCP_SESSION" ]] && sess_hdr=(-H "Mcp-Session-Id: $MCP_SESSION")
    curl -sS -o /dev/null -X POST "$url" -H 'Content-Type: application/json' \
      -H 'Accept: application/json, text/event-stream' ${sess_hdr[@]+"${sess_hdr[@]}"} "$@" \
      --data '{"jsonrpc":"2.0","method":"notifications/initialized"}' || true
  fi
}

mcp_rpc() {
  local url="$1" session="$2" method="$3" params="$4"; shift 4
  _MCP_ID=$((_MCP_ID + 1))
  local hdr body; hdr="$(mktemp)"; body="$(mktemp)"
  local sess_hdr=(); [[ -n "$session" ]] && sess_hdr=(-H "Mcp-Session-Id: $session")
  MCP_STATUS="$(curl -sS -o "$body" -D "$hdr" -w '%{http_code}' -X POST "$url" \
    -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
    ${sess_hdr[@]+"${sess_hdr[@]}"} "$@" \
    --data "{\"jsonrpc\":\"2.0\",\"id\":$_MCP_ID,\"method\":\"$method\",\"params\":$params}")"
  MCP_REQID="$(grep -i '^x-request-id:' "$hdr" | tr -d '\r' | awk '{print $2}' || true)"
  MCP_BODY="$(_mcp_json < "$body")"
  rm -f "$hdr" "$body"
}

# Convenience wrappers --------------------------------------------------------------------------
# mcp_tool_names <url> <session> [curl args...]  -> prints one tool name per line
mcp_tool_names() {
  mcp_rpc "$1" "$2" tools/list '{}' "${@:3}"
  jq -r '.result.tools[]?.name' <<<"$MCP_BODY" 2>/dev/null | sort
}
# mcp_call_tool <url> <session> <tool> <arguments-json> [curl args...]  -> sets MCP_STATUS / MCP_BODY
mcp_call_tool() {
  mcp_rpc "$1" "$2" tools/call "{\"name\":\"$3\",\"arguments\":$4}" "${@:5}"
}
# short_result: one-line summary of the last tools/call response
short_result() {
  if [[ "$MCP_STATUS" != "200" ]]; then
    echo "HTTP $MCP_STATUS  $(jq -r '.message // .error.message // .' <<<"$MCP_BODY" 2>/dev/null | head -c 160)"
    return
  fi
  if jq -e '.error' >/dev/null 2>&1 <<<"$MCP_BODY"; then
    echo "HTTP 200  JSON-RPC error: $(jq -r '.error.message' <<<"$MCP_BODY" | head -c 160)"
  elif jq -e '.result.isError == true' >/dev/null 2>&1 <<<"$MCP_BODY"; then
    echo "HTTP 200  tool error: $(jq -r '.result.content[0].text' <<<"$MCP_BODY" | head -c 160)"
  else
    echo "HTTP 200  $(jq -r '.result.content[0].text' <<<"$MCP_BODY" | head -c 140)..."
  fi
}
