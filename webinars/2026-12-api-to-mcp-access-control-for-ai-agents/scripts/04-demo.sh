#!/usr/bin/env bash
# Guided walkthrough of the demo. Read-only against Kong: it only sends MCP requests.
#
#   scripts/04-demo.sh            # everything, pausing between sections
#   scripts/04-demo.sh --no-pause # run straight through
#   scripts/04-demo.sh acl        # one section: auth | tools | acl | oidc | ratelimit | validation | lite | vault
set -uo pipefail
source "$(dirname "$0")/lib.sh"
need_cmd curl "Install curl."; need_cmd jq "brew install jq"
need_env KEY_ALICE KEY_BOB KEY_CAROL KEY_DAVE

PAUSE=1; SECTION=all
for a in "$@"; do case "$a" in --no-pause) PAUSE=0 ;; *) SECTION="$a" ;; esac; done
pause() { (( PAUSE )) && [[ -t 0 ]] && read -r -p "${C_DIM}-- press Enter to continue --${C_RESET}" _ || true; }
want() { [[ "$SECTION" == all || "$SECTION" == "$1" ]]; }

KEY_URL="$KONG_PROXY_URL/weather-key"
OIDC_URL="$KONG_PROXY_URL/weather-oidc"
LITE_URL="$KONG_PROXY_URL/weather-lite"

# persona -> API key
key_for() { case "$1" in alice) echo "$KEY_ALICE";; bob) echo "$KEY_BOB";; carol) echo "$KEY_CAROL";; dave) echo "$KEY_DAVE";; esac; }
pass_for() { echo "${1}123"; }
role_for() { case "$1" in alice) echo admin;; bob) echo developer;; carol) echo viewer;; dave) echo suspended;; esac; }

# Berlin, in case search-location is not reachable for the persona
LAT=52.52; LON=13.41

expect() { # expect <label> <expected-status-regex>   (uses MCP_STATUS / MCP_BODY of the last call)
  local label="$1" want_re="$2" verdict
  if [[ "$MCP_STATUS" =~ ^($want_re)$ ]]; then verdict="${C_GREEN}as expected${C_RESET}"; else verdict="${C_RED}UNEXPECTED (wanted $want_re)${C_RESET}"; fi
  printf '  %-46s %s  [%s]\n' "$label" "$(short_result)" "$verdict"
}

# ------------------------------------------------------------------------------------------------
if want auth; then
  step "1. Authentication: no credentials -> 401 on both endpoints"
  for u in "$KEY_URL" "$OIDC_URL"; do
    mcp_init "$u"; printf '  %-34s HTTP %s  %s\n' "${u#$KONG_PROXY_URL}" "$MCP_STATUS" "$(jq -r '.message // .' <<<"$MCP_BODY" 2>/dev/null | head -c 80)"
  done
  echo "  wrong API key:"; mcp_init "$KEY_URL" -H "X-API-Key: not-a-real-key"
  printf '  %-34s HTTP %s\n' "/weather-key (bad key)" "$MCP_STATUS"
  pause
fi

# ------------------------------------------------------------------------------------------------
if want tools; then
  step "2. MCP server generated from the Open-Meteo REST API: tools/list for the admin (API key)"
  mcp_init "$KEY_URL" -H "X-API-Key: $KEY_ALICE"
  [[ "$MCP_STATUS" == 200 ]] || fail "initialize failed (HTTP $MCP_STATUS): $MCP_BODY"
  echo "  session: $MCP_SESSION   X-Request-ID (correlation-id policy): ${MCP_REQID:-<none>}"
  mcp_rpc "$KEY_URL" "$MCP_SESSION" tools/list '{}' -H "X-API-Key: $KEY_ALICE"
  jq -r '.result.tools[] | "  - \(.name): \(.description[0:90])..."' <<<"$MCP_BODY"
  echo; echo "  input schema of get-current-weather (generated from the OpenAPI-style 'parameters'):"
  jq -c '.result.tools[] | select(.name=="get-current-weather") | .inputSchema' <<<"$MCP_BODY" | sed 's/^/  /'
  pause
fi

# ------------------------------------------------------------------------------------------------
if want acl; then
  step "3. Tool-level ACLs (API key): each persona sees - and may call - a different tool set"
  printf '  %-8s %-10s %s\n' persona role "tools/list"
  for p in alice bob carol dave; do
    mcp_init "$KEY_URL" -H "X-API-Key: $(key_for "$p")"
    if [[ "$MCP_STATUS" == 200 ]]; then
      names="$(mcp_tool_names "$KEY_URL" "$MCP_SESSION" -H "X-API-Key: $(key_for "$p")" | tr '\n' ' ')"
      printf '  %-8s %-10s %s\n' "$p" "$(role_for "$p")" "${names:-<none>}"
    else
      printf '  %-8s %-10s initialize -> HTTP %s\n' "$p" "$(role_for "$p")" "$MCP_STATUS"
    fi
  done
  echo
  echo "  tools/call enforcement (403 = denied by ACL, 200 = allowed):"
  call() { # call <persona> <tool> <args-json> <expected>
    local p="$1" tool="$2" args="$3" want_re="$4"
    mcp_init "$KEY_URL" -H "X-API-Key: $(key_for "$p")"
    mcp_call_tool "$KEY_URL" "$MCP_SESSION" "$tool" "$args" -H "X-API-Key: $(key_for "$p")"
    expect "$p ($(role_for "$p")) -> $tool" "$want_re"
  }
  call carol search-location          '{"query_name":"Berlin","query_count":1}' 200
  call carol get-current-weather      "{\"query_latitude\":$LAT,\"query_longitude\":$LON}" 200
  call carol get-forecast             "{\"query_latitude\":$LAT,\"query_longitude\":$LON,\"query_forecast_days\":3}" 403
  call bob   get-forecast             "{\"query_latitude\":$LAT,\"query_longitude\":$LON,\"query_forecast_days\":3}" 200
  call bob   get-air-quality          "{\"query_latitude\":$LAT,\"query_longitude\":$LON}" 200
  call bob   get-historical-weather   "{\"query_latitude\":$LAT,\"query_longitude\":$LON,\"query_start_date\":\"2024-01-01\",\"query_end_date\":\"2024-01-03\"}" 403
  call alice get-historical-weather   "{\"query_latitude\":$LAT,\"query_longitude\":$LON,\"query_start_date\":\"2024-01-01\",\"query_end_date\":\"2024-01-03\"}" 200
  call alice get-marine-forecast      '{"query_latitude":54.5,"query_longitude":10.2,"query_forecast_days":2}' 200
  call bob   get-marine-forecast      '{"query_latitude":54.5,"query_longitude":10.2,"query_forecast_days":2}' 403
  call dave  search-location          '{"query_name":"Berlin"}' 403
  pause
fi

# ------------------------------------------------------------------------------------------------
if want oidc; then
  step "4. Keycloak OIDC endpoint: same tools, identity comes from a bearer token"
  if ! curl -fsS -m 5 "$KEYCLOAK_HOST_URL/realms/$KEYCLOAK_REALM/.well-known/openid-configuration" >/dev/null 2>&1; then
    warn "Keycloak not reachable at $KEYCLOAK_HOST_URL - run scripts/01-keycloak-up.sh first. Skipping."
  else
    for p in alice bob carol dave; do
      tok="$(user_token "$p" "$(pass_for "$p")")"
      [[ -n "$tok" ]] || { warn "could not get a token for $p"; continue; }
      mcp_init "$OIDC_URL" -H "Authorization: Bearer $tok"
      if [[ "$MCP_STATUS" == 200 ]]; then
        names="$(mcp_tool_names "$OIDC_URL" "$MCP_SESSION" -H "Authorization: Bearer $tok" | tr '\n' ' ')"
        printf '  %-8s %-10s %s\n' "$p" "$(role_for "$p")" "${names:-<none>}"
      else
        printf '  %-8s %-10s initialize -> HTTP %s\n' "$p" "$(role_for "$p")" "$MCP_STATUS"
      fi
    done
    echo
    tok="$(agent_token)"
    if [[ -n "$tok" ]]; then
      echo "  client-credentials service account (weather-agent, no human involved):"
      mcp_init "$OIDC_URL" -H "Authorization: Bearer $tok"
      printf '  %-34s HTTP %s  tools: %s\n' "weather-agent" "$MCP_STATUS" \
        "$(mcp_tool_names "$OIDC_URL" "$MCP_SESSION" -H "Authorization: Bearer $tok" | tr '\n' ' ')"
    fi
    echo
    echo "  decoded claims Kong maps to an AI Consumer (alice):"
    tok="$(user_token alice alice123)"
    cut -d. -f2 <<<"$tok" | tr '_-' '/+' | { read -r b; while (( ${#b} % 4 )); do b="$b="; done; echo "$b" | base64 -d 2>/dev/null; } \
      | jq '{iss, preferred_username, realm_roles: .realm_access.roles}' | sed 's/^/  /'
    echo
    echo "  no token / tampered token:"
    mcp_init "$OIDC_URL"; printf '  %-34s HTTP %s\n' "no token" "$MCP_STATUS"
    mcp_init "$OIDC_URL" -H "Authorization: Bearer ${tok}x"; printf '  %-34s HTTP %s\n' "tampered token" "$MCP_STATUS"
    echo
    echo "  ACL enforcement over OIDC:"
    tc="$(user_token carol carol123)"; mcp_init "$OIDC_URL" -H "Authorization: Bearer $tc"
    mcp_call_tool "$OIDC_URL" "$MCP_SESSION" get-forecast "{\"query_latitude\":$LAT,\"query_longitude\":$LON}" -H "Authorization: Bearer $tc"
    expect "carol (viewer) -> get-forecast" 403
    tb="$(user_token bob bob123)"; mcp_init "$OIDC_URL" -H "Authorization: Bearer $tb"
    mcp_call_tool "$OIDC_URL" "$MCP_SESSION" get-forecast "{\"query_latitude\":$LAT,\"query_longitude\":$LON}" -H "Authorization: Bearer $tb"
    expect "bob (developer) -> get-forecast" 200
  fi
  pause
fi

# ------------------------------------------------------------------------------------------------
if want ratelimit; then
  step "5. Tiered rate limiting per Consumer Group: carol (viewer) is limited to 30 requests/minute"
  H=(-H "X-API-Key: $KEY_CAROL")
  mcp_init "$KEY_URL" "${H[@]}"
  sess="$MCP_SESSION"; hits=0
  for i in $(seq 1 32); do
    mcp_call_tool "$KEY_URL" "$sess" get-current-weather "{\"query_latitude\":$LAT,\"query_longitude\":$LON}" "${H[@]}"
    printf '  call %2d -> HTTP %s\n' "$i" "$MCP_STATUS"
    [[ "$MCP_STATUS" == 429 ]] && { hits=$((hits+1)); (( hits == 1 )) && echo "       ^ first 429: limit reached (initialize + notifications count too)"; }
  done
  (( hits )) && ok "Rate limit enforced" || warn "No 429 seen - check that rl-viewer is attached to group mcp-viewer."
  echo "  Wait ~60 s before re-running section 3 as carol."
  pause
fi

# ------------------------------------------------------------------------------------------------
if want validation; then
  step "6. Input validation from the tool schema (no custom code): latitude out of range"
  mcp_init "$KEY_URL" -H "X-API-Key: $KEY_ALICE"
  mcp_call_tool "$KEY_URL" "$MCP_SESSION" get-current-weather '{"query_latitude":999,"query_longitude":13.4}' -H "X-API-Key: $KEY_ALICE"
  printf '  latitude=999 -> %s\n' "$(short_result)"
  mcp_call_tool "$KEY_URL" "$MCP_SESSION" get-current-weather '{"query_longitude":13.4}' -H "X-API-Key: $KEY_ALICE"
  printf '  missing latitude -> %s\n' "$(short_result)"
  echo "  (whether Kong itself or Open-Meteo rejects these depends on the data plane version - either way no weather data should come back)"
  pause
fi

# ------------------------------------------------------------------------------------------------
if want lite; then
  step "7. (extras) /weather-lite: per-tool rate limit - 3 get-current-weather calls per 10 s"
  H=(-H "X-API-Key: $KEY_ALICE")
  mcp_init "$LITE_URL" "${H[@]}"
  if [[ "$MCP_STATUS" != 200 ]]; then warn "/weather-lite not deployed (apply with: scripts/02-apply.sh --extras). HTTP $MCP_STATUS"; else
    for i in 1 2 3 4 5; do
      mcp_call_tool "$LITE_URL" "$MCP_SESSION" get-current-weather "{\"query_latitude\":$LAT,\"query_longitude\":$LON}" "${H[@]}"
      printf '  call %d -> HTTP %s %s\n' "$i" "$MCP_STATUS" "$(jq -r '.error.code // empty' <<<"$MCP_BODY" 2>/dev/null)"
    done
    echo "  expect 429 (JSON-RPC error -32023) from call 4."
  fi
fi

# ------------------------------------------------------------------------------------------------
if want vault; then
  step "8. (Token Vault) the agent never holds the upstream credential"
  if [[ -z "${KI_TOKEN_ENDPOINT:-}" || -z "${KI_ALICE_AGENT_ID:-}" ]]; then
    warn "No Token Vault values - run scripts/06-token-vault-setup.sh and scripts/02-apply.sh --vault first. Skipping."
  else
    ki_token() { # ki_token <client_id> <secret> -> Kong Identity access token (client credentials)
      curl -sS -m 20 -X POST "$KI_TOKEN_ENDPOINT" -d grant_type=client_credentials -d "client_id=$1" -d "client_secret=$2" | jq -r '.access_token // empty'
    }
    TA="$(ki_token "$KI_ALICE_AGENT_ID" "$KI_ALICE_AGENT_SECRET")"; TB="$(ki_token "$KI_BOB_AGENT_ID" "$KI_BOB_AGENT_SECRET")"
    [[ -n "$TA" && -n "$TB" ]] || { warn "could not get Kong Identity tokens (check .env.vault)"; TA=""; }
    if [[ -n "$TA" ]]; then
      KEYED_URL="$KONG_PROXY_URL/vault-keyed"

      echo "  8a. No token -> 401 (Token Vault only ever serves an authenticated caller):"
      mcp_init "$KEYED_URL"; printf '  %-34s HTTP %s\n' "/vault-keyed (no token)" "$MCP_STATUS"

      echo; echo "  8b. Shared key per team: same endpoint, same tool, different injected key per caller"
      for who in alice bob; do
        tok="$TA"; [[ "$who" == bob ]] && tok="$TB"
        mcp_init "$KEYED_URL" -H "Authorization: Bearer $tok"
        if [[ "$MCP_STATUS" != 200 ]]; then printf '  %-8s initialize -> HTTP %s\n' "$who" "$MCP_STATUS"; continue; fi
        mcp_call_tool "$KEYED_URL" "$MCP_SESSION" whoami '{}' -H "Authorization: Bearer $tok"
        printf '  %-8s %s\n' "$who-agent" "$(jq -r '.result.content[0].text // .error.message // .message // .' <<<"$MCP_BODY" 2>/dev/null | head -c 150)"
      done
      echo "  expect: alice -> FINANCE key, bob -> ENGINEERING key (selected by principal.metadata.team)."

    fi
  fi
fi

echo; ok "Walkthrough finished. See the dashboards: Grafana http://localhost:3000, and Konnect > Observability > Dashboards > 'Agentic analytics'."
