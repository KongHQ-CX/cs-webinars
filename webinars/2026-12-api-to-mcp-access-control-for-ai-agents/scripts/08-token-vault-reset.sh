#!/usr/bin/env bash
# Removes ONLY what the Token Vault part of this demo created, so you can start it again from scratch.
#
#   scripts/08-token-vault-reset.sh             # PLAN: read-only, lists what it would delete
#   scripts/08-token-vault-reset.sh --delete    # shows the plan, then asks you to type "delete"
#
# Matches by exact NAME from the lists below. Nothing else is touched.
#
# Konnect, AI gateway ($AI_GATEWAY_ID):
#   MCP servers  vault-github, vault-keyed, vault-keyed-kc
#   datastore    token-vault-datastore
#   auth strats  vault-oidc-auth, vault-keycloak-auth
#   consumers    alice-agent, bob-agent
# Konnect, Kong Identity (your existing directory is KEPT, and vault_enabled stays on; there is no vault purge):
#   providers    keyed-demo, github-demo   (their credentials are deleted first)
#   principals   alice-agent, bob-agent
#   trusted IdPs the demo's Kong Identity auth server, and the public Keycloak issuer
#   vault keys   mcp-weather-demo-key, mcp-weather-demo-key-ec
#   auth server  mcp-weather-demo (its clients alice-agent, bob-agent first)
# Local: .env.vault and the key files in .vault/ are MOVED to .vault/archive-<timestamp>/ (not deleted).
#
# Not touched: the Weather endpoints (/weather-key, /weather-oidc, ...), their auth strategies, consumers, policies,
# the data plane, Keycloak, and your Kong Identity directory.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
need_cmd curl "Install curl."; need_cmd jq "brew install jq"
need_env KONNECT_TOKEN AI_GATEWAY_ID

DO_DELETE=0
for a in "$@"; do case "$a" in --delete) DO_DELETE=1 ;; *) fail "Unknown option: $a (use --delete to remove; no option = plan only)" ;; esac; done

API="${KONNECT_API_URL:-https://${KONNECT_REGION:-us}.api.konghq.com}"   # KONNECT_API_URL is for testing only
GW="/v1/ai-gateways/$AI_GATEWAY_ID"
KC_PUBLIC_ISSUER="${PUBLIC_KEYCLOAK_URL:-https://keycloak.example.com}/realms/${KEYCLOAK_REALM:-kong-mcp}"
VAULT_KEY_NAMES="${TV_VAULT_KEY_NAME:-mcp-weather-demo-key-ec} mcp-weather-demo-key mcp-weather-demo-key-ec"
AS_NAME="${KI_AUTH_SERVER_NAME:-mcp-weather-demo}"

STATUS=""; BODY=""
api() { # api METHOD PATH
  local tmp; tmp="$(mktemp)"
  STATUS="$(curl -sS -o "$tmp" -w '%{http_code}' -X "$1" "$API$2" -H "Authorization: Bearer $KONNECT_TOKEN" -H 'Content-Type: application/json' || echo 000)"
  BODY="$(cat "$tmp")"; rm -f "$tmp"
}

ITEMS=()   # "label|path|name"
add_matches() { # add_matches <label> <list-path> <jq-select-on-item>
  local label="$1" lp="$2" filter="$3" id name
  api GET "$lp"
  if [[ "$STATUS" != 200 ]]; then warn "cannot list $label ($lp): HTTP $STATUS. Skipping; check it in the Konnect UI."; return 0; fi
  while IFS=$'\t' read -r id name; do
    [[ -n "$id" ]] && ITEMS+=("$label|$lp/$id|$name")
  done < <(jq -r "(.data // .)[]? | select($filter) | [.id, (.name // .display_name // .issuer_url // \"\")] | @tsv" <<<"$BODY")
}
names_filter() { local f="" n; for n in "$@"; do f="${f:+$f or }.name == \"$n\""; done; echo "$f"; }

step "Looking up what exists (read-only)"
# --- AI gateway ---
add_matches "gateway MCP server"   "$GW/mcp-servers"     "$(names_filter vault-github vault-keyed vault-keyed-kc)"
add_matches "gateway datastore"    "$GW/datastores"      "$(names_filter token-vault-datastore)"
add_matches "gateway auth strategy" "$GW/auth-strategies" "$(names_filter vault-oidc-auth vault-keycloak-auth)"
add_matches "gateway consumer"     "$GW/consumers"       "$(names_filter alice-agent bob-agent)"

# --- Kong Identity directory ---
api GET /v2/directories
DIR_ID="$(jq -r '.data[0].id // empty' <<<"$BODY")"
if [[ -z "$DIR_ID" ]]; then warn "no Kong Identity directory found (HTTP $STATUS): skipping the Identity part."; else
  D="/v2/directories/$DIR_ID"
  api GET "$D/vault/providers"
  if [[ "$STATUS" == 200 ]]; then
    while IFS=$'\t' read -r pid pname; do
      [[ -n "$pid" ]] || continue
      add_matches "vault credential ($pname)" "$D/vault/providers/$pid/credentials" "true"
      ITEMS+=("vault provider|$D/vault/providers/$pid|$pname")
    done < <(jq -r '(.data // .)[]? | select(.name == "keyed-demo" or .name == "github-demo") | [.id, .name] | @tsv' <<<"$BODY")
  else warn "cannot list vault providers: HTTP $STATUS"; fi
  add_matches "principal"  "$D/principals"   "$(names_filter alice-agent bob-agent | sed 's/\.name/.display_name/g')"
  add_matches "trusted IdP" "$D/trusted-idps" ".display_name == \"MCP weather demo (Kong Identity)\" or .issuer_url == \"$KC_PUBLIC_ISSUER\"${KI_ISSUER_URL:+ or .issuer_url == \"$KI_ISSUER_URL\"}"
  add_matches "vault key"  "$D/vault/keys"   "$(names_filter $VAULT_KEY_NAMES)"
fi
# --- auth server (clients first) ---
api GET /v1/auth-servers
ASID="$(jq -r --arg n "$AS_NAME" '(.data // .)[]? | select(.name == $n) | .id' <<<"$BODY" | head -1)"
if [[ -n "$ASID" ]]; then
  add_matches "auth-server client" "/v1/auth-servers/$ASID/clients" "$(names_filter alice-agent bob-agent)"
  ITEMS+=("auth server|/v1/auth-servers/$ASID|$AS_NAME")
fi

step "Plan"
if (( ${#ITEMS[@]} == 0 )); then ok "nothing to remove: no Token Vault resources from this demo were found."; else
  printf '  %-30s %s\n' "KIND" "NAME"
  for it in "${ITEMS[@]}"; do IFS='|' read -r k p n <<<"$it"; printf '  %-30s %s\n' "$k" "$n"; done
fi
echo
echo "  Local files that would be moved to .vault/archive-<timestamp>/ :"
for f in .env.vault .vault/vault-private.pem .vault/vault-public.pem .vault/vault-private-ec.pem .vault/vault-public-ec.pem; do [[ -f "$ROOT_DIR/$f" ]] && echo "    $f"; done
echo "  Kept: your Kong Identity directory (vault_enabled stays true), the Weather endpoints, the data plane, Keycloak."

if (( ! DO_DELETE )); then echo; ok "plan only. Nothing was changed. Run with --delete to remove the items above."; exit 0; fi
(( ${#ITEMS[@]} )) || [[ -f "$ROOT_DIR/.env.vault" ]] || exit 0

echo; read -r -p "Type \"delete\" to remove everything listed above: " ans
[[ "$ans" == "delete" ]] || fail "Aborted: you did not type delete. Nothing was changed."

step "Deleting"
FAILED=0
for it in "${ITEMS[@]}"; do
  IFS='|' read -r k p n <<<"$it"
  api DELETE "$p"
  case "$STATUS" in
    2??) ok "deleted $k: $n" ;;
    404) ok "already gone: $k: $n" ;;
    *)   warn "FAILED $k: $n -> HTTP $STATUS $(head -c 300 <<<"$BODY")"; FAILED=$((FAILED+1)) ;;
  esac
done

step "Archiving local files"
TS="$(date +%Y%m%d-%H%M%S)"; ARCH="$ROOT_DIR/.vault/archive-$TS"; mkdir -p "$ARCH"; chmod 700 "$ROOT_DIR/.vault" "$ARCH" 2>/dev/null || true
for f in .env.vault .vault/vault-private.pem .vault/vault-public.pem .vault/vault-private-ec.pem .vault/vault-public-ec.pem; do
  [[ -f "$ROOT_DIR/$f" ]] && mv "$ROOT_DIR/$f" "$ARCH/" && ok "moved $f -> .vault/archive-$TS/"
done

echo
if (( FAILED )); then warn "$FAILED item(s) failed. Fix them (Konnect UI) and run this script again: it only removes what is still there."; else ok "Token Vault configuration removed."; fi
cat <<EOF

Start again (open a NEW terminal so old variables are gone):
  scripts/06-token-vault-setup.sh            # new EC key, providers, principals; writes a fresh .env.vault
  source scripts/env.sh
  docker compose -f docker-compose.kong.yml up -d --force-recreate     # data plane reads TOKEN_VAULT_PRIVATE_KEY
  scripts/02-apply.sh --vault                # token-vault datastore + /vault-keyed
  scripts/04-demo.sh vault
EOF
