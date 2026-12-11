#!/usr/bin/env bash
# Starts local Keycloak (imports realm 'kong-mcp') on your data plane's Docker network.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
need_cmd docker "Install Docker Desktop."
need_env KONG_DOCKER_NETWORK

docker network inspect "$KONG_DOCKER_NETWORK" >/dev/null 2>&1 \
  || fail "Docker network '$KONG_DOCKER_NETWORK' does not exist. Set KONG_DOCKER_NETWORK in .env."

info "Starting Keycloak on network $KONG_DOCKER_NETWORK ..."
docker compose -f "$ROOT_DIR/docker-compose.keycloak.yml" --project-directory "$ROOT_DIR" up -d

info "Waiting for the kong-mcp realm (first start takes ~30-60 s) ..."
for i in $(seq 1 60); do
  if curl -fsS "$KEYCLOAK_HOST_URL/realms/$KEYCLOAK_REALM/.well-known/openid-configuration" >/dev/null 2>&1; then
    ok "Keycloak is up. Realm: $KEYCLOAK_HOST_URL/realms/$KEYCLOAK_REALM"
    break
  fi
  sleep 3
  [[ $i -eq 60 ]] && { docker logs --tail 40 keycloak; fail "Keycloak did not become ready in time."; }
done

info "Issuer advertised to clients (must equal the issuer in kongctl/10-auth-strategies.yaml):"
curl -fsS "$KEYCLOAK_HOST_URL/realms/$KEYCLOAK_REALM/.well-known/openid-configuration" | jq -r '.issuer'

info "Can the DATA PLANE network reach Keycloak by name?"
if docker run --rm --network "$KONG_DOCKER_NETWORK" curlimages/curl:8.10.1 -fsS -m 10 \
     http://keycloak:8080/realms/$KEYCLOAK_REALM/.well-known/openid-configuration >/dev/null 2>&1; then
  ok "http://keycloak:8080 is reachable from the Docker network"
else
  warn "Not reachable from the network yet - wait a few seconds and re-run, or check: docker logs keycloak"
fi

cat <<EOF

Admin console : $KEYCLOAK_HOST_URL  (admin / admin)   [browser redirects use http://keycloak:8080 -> add '127.0.0.1 keycloak' to /etc/hosts]
Users         : alice/alice123 (admin)  bob/bob123 (developer)  carol/carol123 (viewer)  dave/dave123 (suspended)
Service acct  : client weather-agent / weather-agent-secret (client credentials, developer role)
EOF
