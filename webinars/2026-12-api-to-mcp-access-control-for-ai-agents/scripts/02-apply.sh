#!/usr/bin/env bash
# Basic setup in Konnect with kongctl: auth strategies, policies, consumers and consumer groups.
# NO MCP servers are created here. Step through those one at a time with the commands in the README (section "Build the MCP servers one at a time")
# (kongctl/mcp/01-... to 11-...), or create them all at once with --all.
#
#   scripts/02-apply.sh             # show the plan, ask, then apply (creates/updates only - never deletes)
#   scripts/02-apply.sh --dry-run   # show the diff only
#   scripts/02-apply.sh --all       # ALSO apply the all-at-once bundle: kongctl/40-mcp-sources.yaml + 41-mcp-listeners.yaml
#   scripts/02-apply.sh --extras    # also apply kongctl/extras/*.yaml (the /weather-lite endpoint)
#   scripts/02-apply.sh --vault     # also apply kongctl/60-token-vault.yaml (run 06-token-vault-setup.sh first)
#   scripts/02-apply.sh --yes       # skip the confirmation prompt
set -euo pipefail
source "$(dirname "$0")/lib.sh"
need_cmd kongctl "https://developer.konghq.com/kongctl/"
need_env KONNECT_TOKEN AI_GATEWAY_ID KEY_ALICE KEY_BOB KEY_CAROL KEY_DAVE KEYCLOAK_GATEWAY_CLIENT_SECRET
if [[ "${*:-}" == *--vault* ]]; then
  need_env KI_ISSUER_URL TV_DIRECTORY_NAME TV_KEYED_PROVIDER TV_VAULT_KEY_KID TV_PRIVATE_KEY_REF KI_ALICE_AGENT_ID KI_ALICE_AGENT_SECRET KI_ALICE_AGENT_SUB KI_BOB_AGENT_SUB
fi

DRY=0; EXTRAS=0; YES=0; VAULT=0; ALL=0
for a in "$@"; do
  case "$a" in
    --dry-run) DRY=1 ;; --extras) EXTRAS=1 ;; --yes|-y) YES=1 ;; --vault) VAULT=1 ;; --all) ALL=1 ;;
    *) fail "Unknown option: $a" ;;
  esac
done

cd "$ROOT_DIR"
FILES=(
  -f kongctl/10-auth-strategies.yaml
  -f kongctl/30-policies.yaml
  -f kongctl/20-identity.yaml
)
if (( ALL )); then
  FILES+=(-f kongctl/40-mcp-sources.yaml -f kongctl/41-mcp-listeners.yaml)
fi

step "Plan ($( (( ALL )) && echo 'basic setup + all MCP servers' || echo 'basic setup only' ))"
kc diff --mode apply "${FILES[@]}"

if (( DRY )); then ok "Dry run only - nothing was changed."; exit 0; fi

if (( ! YES )); then
  read -r -p "Apply these changes to AI Gateway $AI_GATEWAY_ID? [y/N] " ans
  [[ "$ans" =~ ^[Yy]$ ]] || fail "Aborted by user."
fi

step "Apply (core)"
kc apply "${FILES[@]}" --auto-approve

if (( EXTRAS )); then
  step "Apply (extras: /weather-lite)"
  kc diff --mode apply -f kongctl/extras/50-weather-lite.yaml
  kc apply -f kongctl/extras/50-weather-lite.yaml --auto-approve
fi

if (( VAULT )); then
  # applied together with the core files because 60-token-vault.yaml references the shared policies
  step "Apply (Token Vault endpoints: /vault-github, /vault-keyed)"
  kc diff --mode apply "${FILES[@]}" -f kongctl/60-token-vault.yaml
  kc apply "${FILES[@]}" -f kongctl/60-token-vault.yaml --auto-approve
fi

cat <<EOF

Inspect:  kongctl get ai-gateways
          kongctl get ai-gateway mcp-servers --gateway-name <your-gateway-name> --pat "\$KONNECT_TOKEN"
Note:  config reaches the local data plane within a few seconds of the apply.
EOF
if (( ALL )); then
  echo "Next:  scripts/04-demo.sh        (guided walkthrough)"
  echo "       Endpoints: $KONG_PROXY_URL/weather-key   $KONG_PROXY_URL/weather-oidc$([[ $EXTRAS == 1 ]] && echo "   $KONG_PROXY_URL/weather-lite")$([[ $VAULT == 1 ]] && echo "   $KONG_PROXY_URL/vault-github   $KONG_PROXY_URL/vault-keyed")"
else
  echo "Basic setup is in place. No MCP servers exist yet."
  echo "Next:  source scripts/env.sh     then follow the README section 'Build the MCP servers one at a time'."
fi
