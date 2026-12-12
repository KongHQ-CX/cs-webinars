#!/usr/bin/env bash
# Sets up Kong Identity Token Vault for the demo, through the Konnect API.
# (kongctl's documented resource list has no Kong Identity directory / Token Vault resources, so this
#  part is a curl script; the MCP servers that USE the vault are declared in kongctl/60-token-vault.yaml.)
#
#   scripts/06-token-vault-setup.sh --dry-run   # read-only: show what exists and what would be created
#   scripts/06-token-vault-setup.sh             # show the plan, ask, then create what is missing
#   scripts/06-token-vault-setup.sh --yes       # skip the prompt
#
# Safe by design: it only CREATES or UPDATES-IN-PLACE (vault_enabled flag, principal metadata).
# It never deletes anything, and it reuses your existing Kong Identity directory.
#
# What it sets up
#   1. Enables Token Vault on your existing directory (vault_enabled: true)
#   2. Kong Identity auth server "mcp-weather-demo" + two machine clients: alice-agent, bob-agent
#      (these are the callers; a client is the "user" here because auth servers issue M2M tokens)
#   3. Trusted IdP = that auth server (vault_access_enabled: true)
#   4. Principals alice-agent (team=finance) and bob-agent (team=engineering), linked to the clients
#   5. A vault key (public key registered; private key saved in .vault/, see the TODO printed at the end)
#   6. Providers: "github-demo" (per-user OAuth, needs GITHUB_CLIENT_ID/SECRET) and
#      "keyed-demo" (static_secret, shared) with one key per team chosen by a CEL selector
#   7. Writes .env.vault (git-ignored) with the values kongctl/60-token-vault.yaml and 04-demo.sh need
set -euo pipefail
source "$(dirname "$0")/lib.sh"
need_cmd curl "Install curl."; need_cmd jq "brew install jq"; need_cmd openssl "Install openssl."
need_env KONNECT_TOKEN

DRY=0; YES=0
for a in "$@"; do
  case "$a" in --dry-run) DRY=1 ;; --yes|-y) YES=1 ;; *) fail "Unknown option: $a" ;; esac
done

API="${KONNECT_API_URL:-https://${KONNECT_REGION:-us}.api.konghq.com}"   # KONNECT_API_URL is for testing only
AS_NAME="${KI_AUTH_SERVER_NAME:-mcp-weather-demo}"
AS_AUDIENCE="${KI_AUTH_SERVER_AUDIENCE:-kong-mcp-weather-demo}"
GITHUB_PROVIDER_NAME="${TV_GITHUB_PROVIDER:-github-demo}"
KEYED_PROVIDER_NAME="${TV_KEYED_PROVIDER:-keyed-demo}"
VAULT_KEY_NAME="${TV_VAULT_KEY_NAME:-mcp-weather-demo-key-ec}"   # EC P-256, as in Kong's Token Vault tutorial
TV_KEY_FINANCE="${TV_KEY_FINANCE:-finance-demo-key-5a1c}"
TV_KEY_ENGINEERING="${TV_KEY_ENGINEERING:-engineering-demo-key-8e2d}"
TV_KEY_DEFAULT="${TV_KEY_DEFAULT:-default-demo-key-3b7f}"
VAULT_DIR="$ROOT_DIR/.vault"

API_STATUS=""; API_BODY=""
# api GET|POST|PATCH <path> [json]   -> API_STATUS / API_BODY. Writes are skipped (logged) in --dry-run.
api() {
  local method="$1" path="$2" data="${3:-}" tmp
  if (( DRY )) && [[ "$method" != "GET" ]]; then
    echo "  ${C_DIM}[dry-run] would $method $path${C_RESET}"; API_STATUS=000; API_BODY='{}'; return 0
  fi
  tmp="$(mktemp)"
  if [[ -n "$data" ]]; then
    API_STATUS="$(curl -sS -o "$tmp" -w '%{http_code}' -X "$method" "$API$path" \
      -H "Authorization: Bearer $KONNECT_TOKEN" -H 'Content-Type: application/json' --data "$data")"
  else
    API_STATUS="$(curl -sS -o "$tmp" -w '%{http_code}' -X "$method" "$API$path" \
      -H "Authorization: Bearer $KONNECT_TOKEN" -H 'Content-Type: application/json')"
  fi
  API_BODY="$(cat "$tmp")"; rm -f "$tmp"
}
# ok_or_exists <what>: accept 2xx and 409 (already there); anything else stops with the API's message
ok_or_exists() {
  (( DRY )) && return 0
  case "$API_STATUS" in
    2??) ok "$1 applied" ;;
    409) ok "$1 already exists" ;;
    *) fail "$1 failed: HTTP $API_STATUS $(jq -c '.' <<<"$API_BODY" 2>/dev/null | head -c 400)" ;;
  esac
}
# list_find <path> <jq-select>  -> first matching object (or empty)
list_find() { api GET "$1"; [[ "$API_STATUS" == 200 ]] || fail "GET $1 -> HTTP $API_STATUS: $(head -c 300 <<<"$API_BODY")"; jq -c "first(.data[]? | $2) // empty" <<<"$API_BODY"; }

# ---- plan ---------------------------------------------------------------------------------------
step "Plan (nothing is deleted; existing resources are reused)"
cat <<EOF
  Konnect region/API : $API
  Directory          : your existing Kong Identity directory (looked up, not created)
  Auth server        : $AS_NAME (audience $AS_AUDIENCE)  + clients alice-agent, bob-agent
  Trusted IdP        : the auth server above (vault_access_enabled: true)
  Principals         : alice-agent (team=finance), bob-agent (team=engineering)
  Vault key          : $VAULT_KEY_NAME  (EC P-256; private key stays in $VAULT_DIR and is given to the data plane as TOKEN_VAULT_PRIVATE_KEY)
  Providers          : $GITHUB_PROVIDER_NAME (github, per-user OAuth) $([[ -n "${GITHUB_CLIENT_ID:-}" && -n "${GITHUB_CLIENT_SECRET:-}" ]] || echo "- SKIPPED: GITHUB_CLIENT_ID/SECRET not set")
                       $KEYED_PROVIDER_NAME (static_secret, shared; finance / engineering / default keys)
EOF
if (( ! DRY && ! YES )); then
  read -r -p "Create the missing resources above in Konnect? [y/N] " ans
  [[ "$ans" =~ ^[Yy]$ ]] || fail "Aborted by user."
fi

# ---- 1. directory + vault flag ------------------------------------------------------------------
step "1. Directory and Token Vault flag"
api GET /v2/directories
[[ "$API_STATUS" == 200 ]] || fail "GET /v2/directories -> HTTP $API_STATUS: $(head -c 300 <<<"$API_BODY")"
DIR_ID="$(jq -r '.data[0].id // empty' <<<"$API_BODY")"; DIR_NAME="$(jq -r '.data[0].name // empty' <<<"$API_BODY")"
[[ -n "$DIR_ID" ]] || fail "No Kong Identity directory found in region '${KONNECT_REGION:-us}'. Create one in Konnect (Identity), then re-run."
ok "using directory '$DIR_NAME' ($DIR_ID)"
api GET "/v2/directories/$DIR_ID"
if [[ "$(jq -r '.vault_enabled // false' <<<"$API_BODY")" == "true" ]]; then ok "vault_enabled already true"
else api PATCH "/v2/directories/$DIR_ID" '{"vault_enabled": true}'; ok_or_exists "vault_enabled=true"; fi

# ---- 2. auth server + clients -------------------------------------------------------------------
step "2. Kong Identity auth server and clients"
AS="$(list_find /v1/auth-servers "select(.name==\"$AS_NAME\")")"
if [[ -z "$AS" ]]; then
  api POST /v1/auth-servers "$(jq -nc --arg n "$AS_NAME" --arg a "$AS_AUDIENCE" '{name:$n,audience:$a,description:"Callers for the Kong MCP weather demo Token Vault scenarios"}')"
  ok_or_exists "auth server $AS_NAME"; AS="$API_BODY"
else ok "auth server $AS_NAME exists"; fi
AS_ID="$(jq -r '.id // empty' <<<"$AS")"
ISSUER="$(jq -r '.issuer // .issuer_url // empty' <<<"$AS")"
if (( ! DRY )); then
  [[ -n "$AS_ID" ]] || fail "Could not read the auth server id from: $(head -c 300 <<<"$AS")"
  [[ -n "$ISSUER" ]] || fail "Could not find the issuer URL in the auth server response (keys: $(jq -r 'keys|join(",")' <<<"$AS")). Set KI_ISSUER_URL in .env.vault manually and re-run."
fi
ok "issuer: ${ISSUER:-<pending>}"
TOKEN_ENDPOINT=""
if [[ -n "$ISSUER" ]]; then
  TOKEN_ENDPOINT="$(curl -fsS -m 15 "${ISSUER%/}/.well-known/openid-configuration" | jq -r '.token_endpoint // empty' || true)"
  [[ -n "$TOKEN_ENDPOINT" ]] && ok "token endpoint: $TOKEN_ENDPOINT" || warn "could not discover token_endpoint from the issuer"
fi

# ensure_client <name> -> sets CLIENT_ID_OUT and CLIENT_SECRET_OUT  (secret is only shown once by Konnect)
ensure_client() {
  local name="$1" var known_secret c
  var="$(echo "$name" | tr 'a-z-' 'A-Z_')"; eval "known_secret=\${KI_${var}_SECRET:-}"
  c=""; [[ -n "$AS_ID" ]] && c="$(list_find "/v1/auth-servers/$AS_ID/clients" "select(.name==\"$name\")")"
  CLIENT_ID_OUT=""; CLIENT_SECRET_OUT=""
  if (( DRY )) && [[ -z "$AS_ID" ]]; then   # auth server does not exist yet, so neither do its clients
    echo "  ${C_DIM}[dry-run] would create client $name${C_RESET}"; CLIENT_ID_OUT="(new)"; CLIENT_SECRET_OUT="(new)"; return 0
  fi
  if [[ -z "$c" ]]; then
    api POST "/v1/auth-servers/$AS_ID/clients" "$(jq -nc --arg n "$name" '{name:$n,grant_types:["client_credentials"],allow_all_scopes:true,access_token_duration:3600,id_token_duration:3600,response_types:["token"]}')"
    ok_or_exists "client $name"
    CLIENT_ID_OUT="$(jq -r '.client_id // .id // empty' <<<"$API_BODY")"
    CLIENT_SECRET_OUT="$(jq -r '.client_secret // .secret // empty' <<<"$API_BODY")"
  else
    ok "client $name exists"
    CLIENT_ID_OUT="$(jq -r '.client_id // .id // empty' <<<"$c")"
    CLIENT_SECRET_OUT="$known_secret"
    if [[ -z "$CLIENT_SECRET_OUT" ]] && (( ! DRY )); then
      warn "no stored secret for $name - adding a new secret (an auth server client can hold two)"
      api POST "/v1/auth-servers/$AS_ID/clients/$(jq -r '.id' <<<"$c")/secrets" '{"enabled": true}'
      ok_or_exists "secret for $name"
      CLIENT_SECRET_OUT="$(jq -r '.secret // .client_secret // empty' <<<"$API_BODY")"
    fi
  fi
  if (( ! DRY )); then
    [[ -n "$CLIENT_ID_OUT" && -n "$CLIENT_SECRET_OUT" ]] || fail "No client id/secret for $name (response keys: $(jq -r 'keys|join(",")' <<<"$API_BODY" 2>/dev/null))."
  fi
}
ensure_client alice-agent; ALICE_ID="$CLIENT_ID_OUT"; ALICE_SECRET="$CLIENT_SECRET_OUT"
ensure_client bob-agent;   BOB_ID="$CLIENT_ID_OUT";   BOB_SECRET="$CLIENT_SECRET_OUT"

# ---- 3. trusted IdP -----------------------------------------------------------------------------
step "3. Trusted IdP (Token Vault trusts tokens from this auth server)"
api POST "/v2/directories/$DIR_ID/trusted-idps" "$(jq -nc --arg i "$ISSUER" '{issuer_url:$i,display_name:"MCP weather demo (Kong Identity)",vault_access_enabled:true}')"
ok_or_exists "trusted IdP"

# ---- 4. principals ------------------------------------------------------------------------------
step "4. Principals (carry the team metadata that selects the shared key)"
# the token's real `sub` is used for the oidc identity, so we do not have to guess how it is formed
sub_of() { # sub_of <client_id> <secret>
  [[ -n "$TOKEN_ENDPOINT" ]] || return 0
  curl -fsS -m 20 -X POST "$TOKEN_ENDPOINT" -d grant_type=client_credentials -d "client_id=$1" -d "client_secret=$2" 2>/dev/null \
    | jq -r '.access_token // empty' | cut -d. -f2 | tr '_-' '/+' \
    | { read -r b || true; while (( ${#b} % 4 )); do b="$b="; done; echo "$b" | base64 -d 2>/dev/null | jq -r '.sub // empty'; } || true
}
ensure_principal() { # ensure_principal <name> <team> <client_id> <secret>
  local name="$1" team="$2" cid="$3" secret="$4" p pid sub
  p="$(list_find "/v2/directories/$DIR_ID/principals" "select(.display_name==\"$name\")")"
  if [[ -z "$p" ]]; then
    api POST "/v2/directories/$DIR_ID/principals" "$(jq -nc --arg n "$name" --arg t "$team" '{display_name:$n,description:"MCP weather demo caller",metadata:{team:$t}}')"
    ok_or_exists "principal $name"; p="$API_BODY"
  else
    ok "principal $name exists"
    pid="$(jq -r '.id' <<<"$p")"
    api PATCH "/v2/directories/$DIR_ID/principals/$pid" "$(jq -nc --arg t "$team" '{metadata:{team:$t}}')"; ok_or_exists "principal $name metadata team=$team"
  fi
  pid="$(jq -r '.id // empty' <<<"$p")"
  (( DRY )) && return 0
  [[ -n "$pid" ]] || fail "no principal id for $name"
  api POST "/v2/directories/$DIR_ID/principals/$pid/identities" "$(jq -nc --arg a "$AS_ID" --arg c "$cid" '{type:"auth_server_client",auth_server_id:$a,client_id:$c}')"
  case "$API_STATUS" in 2??|409) ok "identity auth_server_client linked" ;; *) warn "auth_server_client identity: HTTP $API_STATUS $(head -c 200 <<<"$API_BODY")" ;; esac
  sub="$(sub_of "$cid" "$secret")"; SUB_OUT="${sub:-$cid}"
  if [[ -n "$sub" ]]; then
    api POST "/v2/directories/$DIR_ID/principals/$pid/identities" "$(jq -nc --arg i "$ISSUER" --arg s "$sub" '{type:"oidc",issuer:$i,claim:{name:"sub",value:$s}}')"
    case "$API_STATUS" in 2??|409) ok "identity oidc (sub=$sub) linked" ;; *) warn "oidc identity: HTTP $API_STATUS $(head -c 200 <<<"$API_BODY")" ;; esac
  else warn "could not read a token 'sub' for $name - skipped the oidc identity"; fi
}
SUB_OUT=""
ensure_principal alice-agent finance "$ALICE_ID" "$ALICE_SECRET"; ALICE_SUB="$SUB_OUT"
ensure_principal bob-agent engineering "$BOB_ID" "$BOB_SECRET";   BOB_SUB="$SUB_OUT"

# ---- 5. vault key -------------------------------------------------------------------------------
step "5. Vault key (customer-managed encryption key)"
VAULT_PRIV="$VAULT_DIR/vault-private-ec.pem"; VAULT_PUB="$VAULT_DIR/vault-public-ec.pem"
VAULT_KEY_KID=""
K="$(list_find "/v2/directories/$DIR_ID/vault/keys" "select(.name==\"$VAULT_KEY_NAME\")")"
if [[ -n "$K" ]]; then
  VAULT_KEY_KID="$(jq -r '.kid // empty' <<<"$K")"
  # The list response may not carry the kid. Never blank a value we already have from .env.vault.
  VAULT_KEY_KID="${VAULT_KEY_KID:-${TV_VAULT_KEY_KID:-}}"
  ok "vault key $VAULT_KEY_NAME already registered (kid: ${VAULT_KEY_KID:-<not in response>})"
  [[ -f "$VAULT_PRIV" ]] || warn "$VAULT_PRIV is missing: the private key for this vault key is not on this machine. Delete the vault key in Konnect or set TV_VAULT_KEY_NAME to a new name."
else
  mkdir -p "$VAULT_DIR"; chmod 700 "$VAULT_DIR"
  if [[ ! -f "$VAULT_PRIV" ]]; then
    if (( DRY )); then echo "  ${C_DIM}[dry-run] would generate an EC P-256 key pair in $VAULT_DIR${C_RESET}"
    else
      openssl ecparam -name prime256v1 -genkey -noout | openssl pkcs8 -topk8 -nocrypt -out "$VAULT_PRIV"
      openssl pkey -in "$VAULT_PRIV" -pubout -out "$VAULT_PUB"
      chmod 600 "$VAULT_PRIV"; ok "generated EC P-256 key pair in $VAULT_DIR (private key never leaves your machine)"
    fi
  fi
  if (( ! DRY )); then
    api POST "/v2/directories/$DIR_ID/vault/keys" "$(jq -nc --arg n "$VAULT_KEY_NAME" --rawfile k "$VAULT_PUB" '{name:$n,public_key:$k}')"
    VAULT_KEY_KID="$(jq -r '.kid // empty' <<<"$API_BODY")"
  else api POST "/v2/directories/$DIR_ID/vault/keys" ""; fi
  ok_or_exists "vault key $VAULT_KEY_NAME (kid: ${VAULT_KEY_KID:-<unknown>})"
fi
if (( ! DRY )) && [[ -z "$VAULT_KEY_KID" ]]; then
  warn "could not read the vault key's kid from the API response. Find it with: curl -s $API/v2/directories/$DIR_ID/vault/keys -H \"Authorization: Bearer \$KONNECT_TOKEN\" | jq . ; then set TV_VAULT_KEY_KID in .env.vault."
fi
# Private key for the data plane's TOKEN_VAULT_PRIVATE_KEY: the FULL PEM, with the BEGIN/END lines and real newlines.
# (A headerless one-line value, as in Kong's public tutorial, gives "no private key configured" on the data plane.)
TOKEN_VAULT_PRIVATE_KEY_LINE=""
[[ -f "$VAULT_PRIV" ]] && TOKEN_VAULT_PRIVATE_KEY_LINE="$(cat "$VAULT_PRIV")"

# ---- 6. providers + credentials -----------------------------------------------------------------
step "6. Providers"
if [[ -n "${GITHUB_CLIENT_ID:-}" && -n "${GITHUB_CLIENT_SECRET:-}" ]]; then
  G="$(list_find "/v2/directories/$DIR_ID/vault/providers" "select(.name==\"$GITHUB_PROVIDER_NAME\")")"
  if [[ -n "$G" ]]; then ok "provider $GITHUB_PROVIDER_NAME exists"
  else
    api POST "/v2/directories/$DIR_ID/vault/providers" "$(jq -nc --arg n "$GITHUB_PROVIDER_NAME" --arg i "$GITHUB_CLIENT_ID" --arg s "$GITHUB_CLIENT_SECRET" \
      '{template_name:"github",name:$n,client_id:$i,client_secret:$s,scopes:["repo","read:user"]}')"
    ok_or_exists "provider $GITHUB_PROVIDER_NAME (github)"
  fi
else warn "GITHUB_CLIENT_ID / GITHUB_CLIENT_SECRET not set - skipping the GitHub provider (optional, see .env.example)."; fi

P="$(list_find "/v2/directories/$DIR_ID/vault/providers" "select(.name==\"$KEYED_PROVIDER_NAME\")")"
if [[ -z "$P" ]]; then
  api POST "/v2/directories/$DIR_ID/vault/providers" "$(jq -nc --arg n "$KEYED_PROVIDER_NAME" '{template_name:"static_secret",name:$n,credential_type:"shared"}')"
  ok_or_exists "provider $KEYED_PROVIDER_NAME (static_secret)"; P="$API_BODY"
else ok "provider $KEYED_PROVIDER_NAME exists"; fi
PID="$(jq -r '.id // empty' <<<"$P")"
if [[ -n "$PID" ]]; then
  # add_cred <secret> <selector|""> <priority|"">   (CEL selectors are evaluated in ascending priority; first match wins)
  add_cred() {
    local secret="$1" selector="$2" prio="$3" existing body
    api GET "/v2/directories/$DIR_ID/vault/providers/$PID/credentials"
    [[ "$API_STATUS" == 200 ]] || fail "GET credentials -> HTTP $API_STATUS: $(head -c 300 <<<"$API_BODY")"
    # --arg keeps the CEL expression's quotes intact; an empty selector matches the default credential
    existing="$(jq -c --arg s "$selector" 'first(.data[]? | select((.selector // "") == $s)) // empty' <<<"$API_BODY")"
    if [[ -n "$existing" ]]; then ok "credential for '${selector:-default}' exists (rotate with PUT .../credentials/<id>)"; return; fi
    if [[ -n "$selector" ]]; then body="$(jq -nc --arg s "$secret" --arg c "$selector" --argjson p "$prio" '{secret:$s,selector:$c,priority:$p}')"
    else body="$(jq -nc --arg s "$secret" '{secret:$s}')"; fi
    api POST "/v2/directories/$DIR_ID/vault/providers/$PID/credentials" "$body"; ok_or_exists "credential for '${selector:-default}'"
  }
  add_cred "$TV_KEY_FINANCE"     'principal.metadata.team == "finance"'     10
  add_cred "$TV_KEY_ENGINEERING" 'principal.metadata.team == "engineering"' 20
  add_cred "$TV_KEY_DEFAULT"     ""                                         ""
elif (( ! DRY )); then fail "no provider id for $KEYED_PROVIDER_NAME"; fi

# ---- 7. write .env.vault ------------------------------------------------------------------------
step "7. Writing .env.vault"
if (( DRY )); then echo "  ${C_DIM}[dry-run] would write $ROOT_DIR/.env.vault${C_RESET}"; else
  umask 077
  cat > "$ROOT_DIR/.env.vault" <<EOF
# Generated by scripts/06-token-vault-setup.sh - contains secrets, git-ignored. Safe to delete and re-generate.
KI_ISSUER_URL=$ISSUER
KI_TOKEN_ENDPOINT=$TOKEN_ENDPOINT
KI_AUTH_SERVER_ID=$AS_ID
TV_DIRECTORY_NAME=$DIR_NAME
TV_GITHUB_PROVIDER=$GITHUB_PROVIDER_NAME
TV_KEYED_PROVIDER=$KEYED_PROVIDER_NAME
KI_ALICE_AGENT_ID=$ALICE_ID
KI_ALICE_AGENT_SECRET=$ALICE_SECRET
KI_ALICE_AGENT_SUB=$ALICE_SUB
KI_BOB_AGENT_ID=$BOB_ID
KI_BOB_AGENT_SECRET=$BOB_SECRET
KI_BOB_AGENT_SUB=$BOB_SUB
TV_VAULT_KEY_KID=$VAULT_KEY_KID
TV_PRIVATE_KEY_REF={vault://env/TOKEN_VAULT_PRIVATE_KEY}
TOKEN_VAULT_PRIVATE_KEY='$TOKEN_VAULT_PRIVATE_KEY_LINE'
EOF
  ok "wrote $ROOT_DIR/.env.vault (mode 600)"
fi

cat <<EOF

${C_YELLOW}Give the private key to the data plane (it is in .env.vault as TOKEN_VAULT_PRIVATE_KEY):${C_RESET}
  source scripts/env.sh                                      # loads .env.vault into your shell
  docker compose -f docker-compose.kong.yml up -d --force-recreate   # the data plane reads it as {vault://env/TOKEN_VAULT_PRIVATE_KEY}
  (the datastore in kongctl/60-token-vault.yaml points at that reference; the key itself is never in a kongctl file)

Next:  scripts/02-apply.sh --vault        (declares the vault-backed MCP servers)
       docker compose -f docker-compose.vault.yml up -d      (the keyed-mcp upstream)
       scripts/04-demo.sh vault
EOF
