#!/usr/bin/env bash
# Removes what this demo created. NOTHING is deleted without you typing "delete" at the prompt.
#
#   scripts/05-teardown.sh --dry-run   # show what would be removed, change nothing
#   scripts/05-teardown.sh             # prompts, then removes Konnect resources + local containers
#   scripts/05-teardown.sh --with-dataplane   # also removes the kong-ai-gateway-dp container from 07-kong-dp-up.sh
#
# Konnect: only resources declared in kongctl/*.yaml are touched (never your AI Gateway itself).
# Docker : stops/removes the keycloak and observability containers started by this demo.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
need_cmd kongctl "https://developer.konghq.com/kongctl/"
need_env KONNECT_TOKEN AI_GATEWAY_ID KEY_ALICE KEY_BOB KEY_CAROL KEY_DAVE KEYCLOAK_GATEWAY_CLIENT_SECRET

DRY=0; WITH_DP=0
for a in "$@"; do
  case "$a" in --dry-run) DRY=1 ;; --with-dataplane) WITH_DP=1 ;; *) fail "Unknown option: $a" ;; esac
done
cd "$ROOT_DIR"

FILES=()
# The vault file uses !env values from .env.vault, so it is only included if the setup script ran.
[[ -f "$ROOT_DIR/.env.vault" ]] && FILES+=(-f kongctl/60-token-vault.yaml)
FILES+=(
  -f kongctl/extras/50-weather-lite.yaml
  -f kongctl/extras/51-weather-single.yaml
  -f kongctl/extras/62-passthrough-deepwiki.yaml
  -f kongctl/41-mcp-listeners.yaml
  -f kongctl/40-mcp-sources.yaml
  -f kongctl/20-identity.yaml
  -f kongctl/30-policies.yaml
  -f kongctl/10-auth-strategies.yaml
)

step "Konnect resources that would be deleted"
echo "Declared resources: 5 MCP sources, 3 MCP listeners (key, oidc, lite), the optional extras (weather-single, deepwiki), the vault-backed MCP server (keyed) and its token-vault datastore,"
echo "3 auth strategies, 11 AI consumers, 4 consumer groups, 8 AI policies."
echo "Preview with:  kongctl delete ${FILES[*]} --pat \$KONNECT_TOKEN"
echo "(kongctl delete shows its own plan and asks for confirmation. Entries from files you never applied are simply absent.)"

step "Kong Identity / Token Vault resources (NOT removed by this script)"
cat <<EOF
Created by scripts/06-token-vault-setup.sh in your Konnect org - review and remove them yourself, only if you want to:
  - auth server '${KI_AUTH_SERVER_NAME:-mcp-weather-demo}' with clients alice-agent and bob-agent  (Konnect > Identity > Authorization servers)
  - trusted IdP for that issuer, principals alice-agent / bob-agent, providers '${TV_GITHUB_PROVIDER:-github-demo}' / '${TV_KEYED_PROVIDER:-keyed-demo}',
    vault key '${TV_VAULT_KEY_NAME:-mcp-weather-demo-key-ec}'  (Konnect > Identity / AI Access Management)
  - to remove ALL of the Token Vault pieces by exact name, with a plan first: scripts/08-token-vault-reset.sh  (then --delete)
  - vault_enabled stays on for your directory; there is no one-step vault purge (providers and credentials are deleted individually)
  - local files: .env.vault and .vault/ (private key) - delete when done
Nothing above is touched here.
EOF

step "Data plane and AI Gateway created by scripts/07-kong-dp-up.sh"
cat <<EOF
  - The data-plane container 'kong-ai-gateway-dp' is removed ONLY if you pass --with-dataplane (it also owns the Docker network).
  - The AI Gateway '${KONG_AI_GATEWAY_NAME:-mcp-weather-demo}' in Konnect is NEVER removed by this script; delete it yourself in
    Konnect (AI Manager > Gateways) if you no longer want it. Local files .env.kong, .env.gateway and .kong-certs/ are left in place.
EOF

step "Local containers that would be removed"
docker ps -a --format '{{.Names}}' | grep -E '^(keycloak|otel-collector|jaeger|prometheus|grafana|keyed-mcp)$' || echo "(none running)"
(( WITH_DP )) && { docker ps -a --format '{{.Names}}' | grep -E '^kong-ai-gateway-dp$' || echo "(kong-ai-gateway-dp not found)"; }

if (( DRY )); then ok "Dry run - nothing was changed."; exit 0; fi

read -r -p "Type 'delete' to remove the demo resources listed above: " ans
[[ "$ans" == "delete" ]] || fail "Aborted - nothing was deleted."

step "Deleting Konnect resources (kongctl will show its plan and ask again)"
kc delete "${FILES[@]}"

step "Removing containers"
docker compose -f docker-compose.observability.yml --project-directory "$ROOT_DIR" down 2>/dev/null || true
docker compose -f docker-compose.vault.yml --project-directory "$ROOT_DIR" down 2>/dev/null || true
docker compose -f docker-compose.keycloak.yml --project-directory "$ROOT_DIR" down 2>/dev/null || true
if (( WITH_DP )); then
  # last, because this compose file owns the shared network
  docker compose -f docker-compose.kong.yml --project-directory "$ROOT_DIR" down 2>/dev/null || true
  ok "Done. The data-plane container was removed; the Konnect AI Gateway was not."
else
  ok "Done. Your AI Gateway and data plane were not touched."
fi
