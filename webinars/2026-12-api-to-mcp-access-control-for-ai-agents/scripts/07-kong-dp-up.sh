#!/usr/bin/env bash
# Creates (or reuses) a Konnect AI Gateway for this demo, registers a data-plane client certificate,
# writes .env.kong, and starts the AI Gateway 2.3 data plane with docker-compose.kong.yml.
#
#   scripts/07-kong-dp-up.sh --dry-run   # read-only: show what exists and what would be created
#   scripts/07-kong-dp-up.sh             # show the plan, ask, then create/register/start
#   scripts/07-kong-dp-up.sh --no-start  # prepare .env.kong and certs but do not start the container
#   scripts/07-kong-dp-up.sh --yes       # skip the prompt
#
# Safe by design: it never deletes anything and never stops other containers. If something already
# listens on port 8000 (for example the Kong quickstart data plane), it stops and tells you to remove
# that container yourself.
#
# Mechanics follow Kong's own quickstart script (https://get.konghq.com/ai): a new AI Gateway is created with
# POST /v1/ai-gateways, its control-plane and telemetry endpoints are read from the response, a self-signed
# client cert is registered with POST /v1/ai-gateways/{id}/data-plane-certificates, and the data plane connects
# over mTLS (KONG_CLUSTER_MTLS=pki).
set -euo pipefail
source "$(dirname "$0")/lib.sh"
need_cmd curl "Install curl."; need_cmd jq "brew install jq"; need_cmd openssl "Install openssl."
need_env KONNECT_TOKEN

DRY=0; YES=0; START=1
for a in "$@"; do
  case "$a" in --dry-run) DRY=1 ;; --yes|-y) YES=1 ;; --no-start) START=0 ;; *) fail "Unknown option: $a" ;; esac
done

API="${KONNECT_API_URL:-https://${KONNECT_REGION:-us}.api.konghq.com}"   # KONNECT_API_URL is for testing only
GW_NAME="${KONG_AI_GATEWAY_NAME:-mcp-weather-demo}"
CERT_DIR="$ROOT_DIR/.kong-certs"

api() { # api GET|POST <path> [json] -> API_STATUS / API_BODY
  local method="$1" path="$2" data="${3:-}" tmp; tmp="$(mktemp)"
  if [[ -n "$data" ]]; then
    API_STATUS="$(curl -sS -o "$tmp" -w '%{http_code}' -X "$method" "$API$path" -H "Authorization: Bearer $KONNECT_TOKEN" \
      -H 'Content-Type: application/json' -H 'Accept: application/json' --data "$data")"
  else
    API_STATUS="$(curl -sS -o "$tmp" -w '%{http_code}' -X "$method" "$API$path" -H "Authorization: Bearer $KONNECT_TOKEN" -H 'Accept: application/json')"
  fi
  API_BODY="$(cat "$tmp")"; rm -f "$tmp"
}

# find an AI Gateway by name (paginated, same query shape as Kong's quickstart)
find_gateway() {
  local page=1 more
  while :; do
    api GET "/v1/ai-gateways?page%5Bnumber%5D=$page&page%5Bsize%5D=100"
    [[ "$API_STATUS" == 200 ]] || fail "GET /v1/ai-gateways -> HTTP $API_STATUS: $(head -c 300 <<<"$API_BODY")"
    GW="$(jq -c --arg n "$GW_NAME" 'first(.data[]? | select((.name // .display_name) == $n)) // empty' <<<"$API_BODY")"
    [[ -n "$GW" ]] && return 0
    more="$(jq -r '((.meta.page.number // 0) * (.meta.page.size // 0)) < (.meta.page.total // 0)' <<<"$API_BODY")"
    [[ "$more" == "true" ]] || return 0
    page=$((page + 1))
  done
}

# ---- plan ---------------------------------------------------------------------------------------
step "Plan (nothing is deleted; no other container is touched)"
cat <<EOF
  Konnect API     : $API
  AI Gateway      : '$GW_NAME' - reused if it exists, otherwise created (a NEW control plane, separate from AI_GATEWAY_ID in .env)
  Data-plane cert : self-signed RSA 2048 in $CERT_DIR, public cert registered on that AI Gateway
  Files written   : .env.kong (container settings), .env.gateway (AI_GATEWAY_ID for the other scripts)
  Container       : kong-ai-gateway-dp  (kong/kong-ai-gateway:${KONG_DP_IMAGE_TAG:-2.3.2}) on network ${KONG_DOCKER_NETWORK:-kong-ai-quickstart-net}, ports 8000/8443
EOF
if (( ! DRY && ! YES )); then
  read -r -p "Proceed? [y/N] " ans; [[ "$ans" =~ ^[Yy]$ ]] || fail "Aborted by user."
fi

# ---- 1. AI Gateway ------------------------------------------------------------------------------
step "1. AI Gateway in Konnect"
GW=""; find_gateway
if [[ -n "$GW" ]]; then ok "AI Gateway '$GW_NAME' exists - reusing it"
elif (( DRY )); then echo "  ${C_DIM}[dry-run] would POST /v1/ai-gateways (name=$GW_NAME)${C_RESET}"
else
  api POST /v1/ai-gateways "$(jq -nc --arg n "$GW_NAME" '{name:$n,display_name:$n,description:"Kong MCP weather demo (created by scripts/07-kong-dp-up.sh)"}')"
  [[ "$API_STATUS" =~ ^2 ]] || fail "creating the AI Gateway failed: HTTP $API_STATUS $(head -c 400 <<<"$API_BODY")"
  GW="$API_BODY"; ok "created AI Gateway '$GW_NAME'"
fi
if [[ -n "$GW" ]]; then
  GW_ID="$(jq -r '.id // empty' <<<"$GW")"
  CP_ENDPOINT="$(jq -r '.endpoints.configuration // empty' <<<"$GW")"
  TELEMETRY_ENDPOINT="$(jq -r '.endpoints.telemetry // empty' <<<"$GW")"
  [[ -n "$GW_ID" && -n "$CP_ENDPOINT" && -n "$TELEMETRY_ENDPOINT" ]] || \
    fail "Missing id/endpoints in the AI Gateway response (keys: $(jq -r 'keys|join(",")' <<<"$GW")). Expected .id, .endpoints.configuration, .endpoints.telemetry."
  ok "id $GW_ID   control plane: $CP_ENDPOINT"
else GW_ID="(new)"; fi

# ---- 2. certificate -----------------------------------------------------------------------------
step "2. Data-plane client certificate"
if [[ -s "$CERT_DIR/tls.crt" && -s "$CERT_DIR/key.crt" ]]; then ok "reusing $CERT_DIR/tls.crt"; NEW_CERT=0
elif (( DRY )); then echo "  ${C_DIM}[dry-run] would generate a self-signed cert in $CERT_DIR${C_RESET}"; NEW_CERT=0
else
  mkdir -p "$CERT_DIR"; chmod 0711 "$CERT_DIR"
  openssl req -new -x509 -nodes -newkey rsa:2048 -days 365 -subj "/CN=mcp-weather-demo/C=US" \
    -keyout "$CERT_DIR/key.crt" -out "$CERT_DIR/tls.crt" >/dev/null 2>&1
  # Kong runs as a non-root user inside the container and must be able to read both files
  chmod 0644 "$CERT_DIR/tls.crt"; chmod 0604 "$CERT_DIR/key.crt"
  ok "generated $CERT_DIR/{tls.crt,key.crt}"; NEW_CERT=1
fi
if (( ! DRY )) && [[ "$GW_ID" != "(new)" ]]; then
  # register the cert unless this exact cert is already registered on the gateway
  api GET "/v1/ai-gateways/$GW_ID/data-plane-certificates"
  fp="$(openssl x509 -in "$CERT_DIR/tls.crt" -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2)"
  if [[ "$API_STATUS" == 200 ]] && jq -e --arg c "$(tr -d '\r' < "$CERT_DIR/tls.crt")" '[.data[]? | .cert // empty | gsub("\\s";"")] | index($c | gsub("\\s";"")) != null' <<<"$API_BODY" >/dev/null 2>&1; then
    ok "certificate already registered ($fp)"
  else
    api POST "/v1/ai-gateways/$GW_ID/data-plane-certificates" "$(jq -nc --rawfile c "$CERT_DIR/tls.crt" '{cert:$c,title:"mcp-weather-demo-certificate"}')"
    case "$API_STATUS" in 2??) ok "registered certificate ($fp)" ;; 409) ok "certificate already registered" ;;
      *) fail "registering the certificate failed: HTTP $API_STATUS $(head -c 400 <<<"$API_BODY")" ;; esac
  fi
else echo "  ${C_DIM}[dry-run] would register the certificate on the AI Gateway${C_RESET}"; fi

# ---- 3. env files -------------------------------------------------------------------------------
step "3. Writing .env.kong and .env.gateway"
if (( DRY )); then echo "  ${C_DIM}[dry-run] would write $ROOT_DIR/.env.kong and .env.gateway${C_RESET}"; else
  umask 077
  CP_HOST="${CP_ENDPOINT#https://}"; TEL_HOST="${TELEMETRY_ENDPOINT#https://}"
  cat > "$ROOT_DIR/.env.kong" <<EOF
# Generated by scripts/07-kong-dp-up.sh - read by docker-compose.kong.yml. Safe to delete and re-generate.
KONG_ROLE=data_plane
KONG_DATABASE=off
KONG_KONNECT_MODE=on
KONG_CLUSTER_MTLS=pki
KONG_CLUSTER_CONTROL_PLANE=${CP_HOST}:443
KONG_CLUSTER_SERVER_NAME=${CP_HOST}
KONG_CLUSTER_TELEMETRY_ENDPOINT=${TEL_HOST}:443
KONG_CLUSTER_TELEMETRY_SERVER_NAME=${TEL_HOST}
KONG_LUA_SSL_TRUSTED_CERTIFICATE=system
KONG_CLUSTER_CERT=/etc/kong/certs/tls.crt
KONG_CLUSTER_CERT_KEY=/etc/kong/certs/key.crt
EOF
  cat > "$ROOT_DIR/.env.gateway" <<EOF
# Generated by scripts/07-kong-dp-up.sh. lib.sh sources this AFTER .env, so these values override the
# AI_GATEWAY_ID in .env (the gateway this data plane belongs to).
AI_GATEWAY_ID=$GW_ID
AI_GATEWAY_NAME=$GW_NAME
EOF
  ok "wrote .env.kong and .env.gateway (AI_GATEWAY_ID=$GW_ID now overrides .env)"
fi

# ---- 4. start -----------------------------------------------------------------------------------
step "4. Start the data plane"
if (( DRY )); then echo "  ${C_DIM}[dry-run] would run: docker compose -f docker-compose.kong.yml up -d${C_RESET}"; exit 0; fi
if (( ! START )); then ok "prepared only (--no-start). Start with: docker compose -f docker-compose.kong.yml up -d"; exit 0; fi
need_cmd docker "Install Docker Desktop."
busy="$(docker ps --filter publish=8000 --format '{{.Names}}' | grep -v '^kong-ai-gateway-dp$' || true)"
if [[ -n "$busy" ]]; then
  fail "Port 8000 is already published by: $busy. Stop that container yourself (for example: docker stop $busy) and re-run. Nothing was stopped for you."
fi
docker compose -f "$ROOT_DIR/docker-compose.kong.yml" --project-directory "$ROOT_DIR" up -d
info "waiting for the data plane to become healthy..."
for _ in $(seq 1 30); do
  st="$(docker inspect -f '{{.State.Health.Status}}' kong-ai-gateway-dp 2>/dev/null || echo none)"
  [[ "$st" == healthy ]] && break; sleep 3
done
[[ "$st" == healthy ]] && ok "kong-ai-gateway-dp is healthy" || warn "not healthy yet (status: $st). Check: docker logs kong-ai-gateway-dp"
cat <<EOF

Konnect: AI Manager > Gateways > '$GW_NAME' > Data plane nodes - the node should show as connected within seconds.
Proxy:   $KONG_PROXY_URL  (container kong-ai-gateway-dp, network ${KONG_DOCKER_NETWORK:-kong-ai-quickstart-net})
Next:    scripts/00-preflight.sh, scripts/01-keycloak-up.sh, scripts/02-apply.sh
Note:    AI_GATEWAY_ID for kongctl now comes from .env.gateway (overrides .env).
EOF
