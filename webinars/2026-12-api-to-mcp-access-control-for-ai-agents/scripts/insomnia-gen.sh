#!/usr/bin/env bash
# Generates ready-to-import Insomnia MCP clients for the live demo.
#
#   scripts/insomnia-gen.sh            # writes ./insomnia/*.yaml  (git-ignored: the files contain your demo API keys)
#
# Each file is ONE MCP client in Insomnia's v5 format (type: mcpClient.insomnia/5.0), one per persona/endpoint:
#   01-05  /weather-key    no key, alice (admin), bob (developer), carol (viewer), dave (suspended)   X-API-Key header
#   06-08  /weather-oidc   no token, alice, carol                                                    OAuth 2.0 password grant to Keycloak
#   09     /weather-single the one-file conversion-listener (alice)
#   09b-c  /deepwiki       passthrough to the public DeepWiki MCP server: no key, alice          X-API-Key header
#   10-11  /vault-keyed-kc Token Vault with the PUBLIC Keycloak issuer (alice, bob)                  OAuth 2.0 password grant
#   12-13  /vault-keyed    Token Vault with the Kong Identity auth server (alice-agent, bob-agent)   OAuth 2.0 client credentials
#
# Import in Insomnia: Import -> File -> pick the files (or one at a time). If an import fails, create the client by hand
# from the values in the generated file (URL, auth type, token URL, credentials).
#
# Variables (all optional): INSOMNIA_OUT_DIR, INSOMNIA_PROXY_URL (default KONG_PROXY_URL),
#   INSOMNIA_KEYCLOAK_URL (default http://keycloak:8080), PUBLIC_KEYCLOAK_URL (default https://keycloak.example.com).
# Keycloak must be addressed as keycloak:8080 so the token issuer equals the Kong strategy issuer: add
# "127.0.0.1 keycloak" to /etc/hosts.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
need_cmd openssl "Install openssl."
need_env KEY_ALICE KEY_BOB KEY_CAROL KEY_DAVE

OUT="${INSOMNIA_OUT_DIR:-$ROOT_DIR/insomnia}"
PROXY="${INSOMNIA_PROXY_URL:-$KONG_PROXY_URL}"
KC_LOCAL="${INSOMNIA_KEYCLOAK_URL:-http://keycloak:8080}"
KC_PUBLIC="${PUBLIC_KEYCLOAK_URL:-https://keycloak.example.com}"
REALM="${KEYCLOAK_REALM:-kong-mcp}"
STAMP=1765000000000   # arbitrary fixed timestamp (ms)

mkdir -p "$OUT"
rm -f "$OUT"/*.yaml    # only the generated client files in this git-ignored folder

q()   { printf '"%s"' "$(printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g')"; }     # YAML double-quoted string
hid() { printf '%s' "$1" | openssl md5 | awk '{print $NF}'; }                       # stable 32-hex id from a name
hdr() { printf '    - name: %s\n      value: %s\n' "$1" "$(q "$2")"; }              # one header item
auth_password() { # <token-url> <client-id> <username> <password>
  printf '    type: oauth2\n    grantType: password\n    accessTokenUrl: %s\n    clientId: %s\n    clientSecret: ""\n    username: %s\n    password: %s\n    credentialsInBody: true\n' \
    "$(q "$1")" "$(q "$2")" "$(q "$3")" "$(q "$4")"
}
auth_client_credentials() { # <token-url> <client-id> <client-secret>
  printf '    type: oauth2\n    grantType: client_credentials\n    accessTokenUrl: %s\n    clientId: %s\n    clientSecret: %s\n    credentialsInBody: true\n' \
    "$(q "$1")" "$(q "$2")" "$(q "$3")"
}

COUNT=0
emit() { # emit <file> <client-name> <description> <url> <headers-block|""> <auth-block|"">
  local file="$1" name="$2" desc="$3" url="$4" headers="$5" auth="$6"
  {
    printf 'type: mcpClient.insomnia/5.0\nschema_version: "5.1"\nname: %s\nmeta:\n  id: wrk_%s\n  created: %s\n  modified: %s\n  description: %s\n' \
      "$(q "$name")" "$(hid "wrk:$name")" "$STAMP" "$STAMP" "$(q "$desc")"
    printf 'mcpRequest:\n  name: %s\n  url: %s\n  transportType: streamable-http\n' "$(q "$name")" "$(q "$url")"
    if [[ -n "$headers" ]]; then printf '  headers:\n%s\n' "$headers"; else printf '  headers: []\n'; fi
    if [[ -n "$auth" ]]; then printf '  authentication:\n%s\n' "$auth"; else printf '  authentication: {}\n'; fi
    printf '  meta:\n    id: mcp-req_%s\n    created: %s\n    modified: %s\n' "$(hid "req:$name")" "$STAMP" "$STAMP"
  } > "$OUT/$file"
  COUNT=$((COUNT+1))
}

TOKEN_URL_LOCAL="$KC_LOCAL/realms/$REALM/protocol/openid-connect/token"
TOKEN_URL_PUBLIC="$KC_PUBLIC/realms/$REALM/protocol/openid-connect/token"

# ---- /weather-key (API key) --------------------------------------------------------------------
emit 01-key-no-key.yaml        "Weather KEY - no key (expect 401)"           "No credentials: the gateway answers 401."          "$PROXY/weather-key" "" ""
emit 02-key-alice-admin.yaml   "Weather KEY - alice (admin)"                 "7 tools."                                           "$PROXY/weather-key" "$(hdr X-API-Key "$KEY_ALICE")" ""
emit 03-key-bob-developer.yaml "Weather KEY - bob (developer)"               "5 tools; admin-only tools return 403."              "$PROXY/weather-key" "$(hdr X-API-Key "$KEY_BOB")" ""
emit 04-key-carol-viewer.yaml  "Weather KEY - carol (viewer)"                "2 tools; limited to 30 requests a minute."          "$PROXY/weather-key" "$(hdr X-API-Key "$KEY_CAROL")" ""
emit 05-key-dave-suspended.yaml "Weather KEY - dave (suspended)"             "Authenticates, but every tool is denied (0 tools)." "$PROXY/weather-key" "$(hdr X-API-Key "$KEY_DAVE")" ""

# ---- /weather-oidc (Keycloak) ------------------------------------------------------------------
emit 06-oidc-no-token.yaml     "Weather OIDC - no token (expect 401)"        "No bearer token: 401."                              "$PROXY/weather-oidc" "" ""
emit 07-oidc-alice-admin.yaml  "Weather OIDC - alice (admin, Keycloak)"      "Password grant to Keycloak as alice. 7 tools."      "$PROXY/weather-oidc" "" "$(auth_password "$TOKEN_URL_LOCAL" mcp-cli alice alice123)"
emit 08-oidc-carol-viewer.yaml "Weather OIDC - carol (viewer, Keycloak)"     "Password grant to Keycloak as carol. 2 tools."      "$PROXY/weather-oidc" "" "$(auth_password "$TOKEN_URL_LOCAL" mcp-cli carol carol123)"

# ---- one-file conversion-listener --------------------------------------------------------------
emit 09-single-alice.yaml      "Weather SINGLE - alice (one-file conversion-listener)" "3 forecast tools served by one conversion-listener." "$PROXY/weather-single" "$(hdr X-API-Key "$KEY_ALICE")" ""

# ---- passthrough-listener to a public MCP server (kongctl/extras/62-passthrough-deepwiki.yaml) ----
emit 09b-deepwiki-no-key.yaml  "DeepWiki passthrough - no key (expect 401)"  "No credentials: Kong answers 401 before DeepWiki is reached." "$PROXY/deepwiki" "" ""
emit 09c-deepwiki-alice.yaml   "DeepWiki passthrough - alice (API key)"      "Public DeepWiki MCP server behind Kong. 3 tools come from the upstream." "$PROXY/deepwiki" "$(hdr X-API-Key "$KEY_ALICE")" ""

# ---- Token Vault, variant B: PUBLIC Keycloak issuer (kongctl/extras/61-token-vault-keycloak.yaml) ----
emit 10-vault-kc-alice.yaml    "Vault KC - alice (finance, public Keycloak)" "Token issued via $KC_PUBLIC; Token Vault injects the finance key." "$PROXY/vault-keyed-kc" "" "$(auth_password "$TOKEN_URL_PUBLIC" mcp-cli alice alice123)"
emit 11-vault-kc-bob.yaml      "Vault KC - bob (engineering, public Keycloak)" "Token issued via $KC_PUBLIC; Token Vault injects the engineering key." "$PROXY/vault-keyed-kc" "" "$(auth_password "$TOKEN_URL_PUBLIC" mcp-cli bob bob123)"

# ---- Token Vault, variant A: Kong Identity auth server (kongctl/60-token-vault.yaml) -----------
if [[ -n "${KI_TOKEN_ENDPOINT:-}" && -n "${KI_ALICE_AGENT_ID:-}" && -n "${KI_ALICE_AGENT_SECRET:-}" && -n "${KI_BOB_AGENT_ID:-}" && -n "${KI_BOB_AGENT_SECRET:-}" ]]; then
  emit 12-vault-ki-alice-agent.yaml "Vault KI - alice-agent (finance, Kong Identity)"      "Client credentials against the Kong Identity auth server." "$PROXY/vault-keyed" "" "$(auth_client_credentials "$KI_TOKEN_ENDPOINT" "$KI_ALICE_AGENT_ID" "$KI_ALICE_AGENT_SECRET")"
  emit 13-vault-ki-bob-agent.yaml   "Vault KI - bob-agent (engineering, Kong Identity)"    "Client credentials against the Kong Identity auth server." "$PROXY/vault-keyed" "" "$(auth_client_credentials "$KI_TOKEN_ENDPOINT" "$KI_BOB_AGENT_ID" "$KI_BOB_AGENT_SECRET")"
  KI_NOTE=""
else
  KI_NOTE="  (12-13 skipped: no Kong Identity values in .env.vault. Run scripts/06-token-vault-setup.sh to get them.)"
fi

ok "wrote $COUNT Insomnia MCP client files to ${OUT#$ROOT_DIR/}/"
[[ -z "${KI_NOTE:-}" ]] || echo "$KI_NOTE"
cat <<EOF

Next: in Insomnia choose Import -> File and select the files in ${OUT#$ROOT_DIR/}/.
  - Keycloak password-grant clients (07, 08, 10, 11): open the Auth tab and click "Fetch tokens" before Connect.
  - 07/08 need '127.0.0.1 keycloak' in /etc/hosts (the token issuer must be http://keycloak:8080/realms/$REALM).
  - 10/11 need the public Keycloak URL $KC_PUBLIC to answer (Cloudflare tunnel up).
  - The files contain your demo API keys: they are git-ignored; do not share them.
EOF
