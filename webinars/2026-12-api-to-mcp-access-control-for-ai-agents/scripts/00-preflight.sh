#!/usr/bin/env bash
# Checks everything the demo needs BEFORE you change anything. Read-only.
set -uo pipefail
source "$(dirname "$0")/lib.sh"

errors=0
check() { if "$@"; then :; else errors=$((errors + 1)); fi; }

step "Tools"
need_cmd docker  "Install Docker Desktop."
need_cmd curl    "Install curl."
need_cmd jq      "brew install jq"
need_cmd kongctl "Install from https://developer.konghq.com/kongctl/ (v1.25.0+ recommended for AI Gateway)."
ok "docker, curl, jq, kongctl found"
info "kongctl version: $(kongctl version 2>/dev/null | head -1)"

step ".env"
[[ -f "$ROOT_DIR/.env" ]] || fail "Missing $ROOT_DIR/.env  ->  cp .env.example .env  and fill in KONNECT_TOKEN and AI_GATEWAY_ID."
need_env KONNECT_TOKEN AI_GATEWAY_ID KONG_DOCKER_NETWORK KEY_ALICE KEY_BOB KEY_CAROL KEY_DAVE
ok ".env has the required values (region: $KONGCTL_DEFAULT_KONNECT_REGION)"

step "Konnect / AI Gateway"
if gws="$(kc get ai-gateways --output json 2>&1)"; then
  if grep -q "$AI_GATEWAY_ID" <<<"$gws"; then
    ok "AI Gateway $AI_GATEWAY_ID is visible with this token/region"
  else
    warn "kongctl works, but AI_GATEWAY_ID=$AI_GATEWAY_ID was not listed. Check the ID and KONNECT_REGION. Output was:"
    echo "$gws" | head -20; errors=$((errors + 1))
  fi
else
  warn "kongctl could not list AI gateways (token or region wrong?):"; echo "$gws" | head -10; errors=$((errors + 1))
fi

step "Local data plane"
if docker network inspect "$KONG_DOCKER_NETWORK" >/dev/null 2>&1; then
  ok "Docker network '$KONG_DOCKER_NETWORK' exists"
  members="$(docker network inspect "$KONG_DOCKER_NETWORK" --format '{{range .Containers}}{{.Name}} {{end}}')"
  info "containers on that network: ${members:-<none>}"
else
  warn "Docker network '$KONG_DOCKER_NETWORK' not found. Networks: $(docker network ls --format '{{.Name}}' | tr '\n' ' ')"
  warn "Set KONG_DOCKER_NETWORK in .env to the network your data plane container uses."; errors=$((errors + 1))
fi
code="$(curl -s -o /dev/null -m 5 -w '%{http_code}' "$KONG_PROXY_URL/" || true)"
if [[ "$code" =~ ^[1-5][0-9][0-9]$ ]]; then ok "Proxy answers at $KONG_PROXY_URL (HTTP $code; 404 is normal before configuration)"
else warn "Nothing answering at $KONG_PROXY_URL - is the data plane running? (No data plane yet? scripts/07-kong-dp-up.sh starts one with docker-compose.kong.yml.)"; errors=$((errors + 1)); fi

step "Optional: /etc/hosts entry for the Keycloak admin console"
if grep -Eq '^[^#]*\bkeycloak\b' /etc/hosts 2>/dev/null; then ok "keycloak resolves on this Mac"
else info "Not needed for this demo's scripts. For the Keycloak admin UI/browser logins add:  127.0.0.1 keycloak   (sudo)"; fi

step "Result"
if (( errors )); then fail "$errors problem(s) above - fix them, then re-run."; else ok "Preflight passed."; fi
