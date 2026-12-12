#!/usr/bin/env bash
# Explains, with live data, how Token Vault turns "alice-agent" and "bob-agent" into two different upstream keys.
# Read-only: it only GETs from Konnect, asks Kong Identity for tokens, and calls /vault-keyed. It changes nothing.
#
#   scripts/09-token-vault-explain.sh             # run straight through
#   scripts/09-token-vault-explain.sh --pause     # wait for Enter between sections (use this live)
#   scripts/09-token-vault-explain.sh --no-call   # skip the calls through the gateway (/vault-keyed)
#
# For each agent it shows, in order:
#   1. the access token Kong Identity issues, decoded (header + claims; the raw token and signature are never printed)
#   2. how the GATEWAY maps that token to a consumer (strategy vault-oidc-auth, consumer_claims: sub)
#   3. how TOKEN VAULT maps the same token to a principal (issuer + sub -> linked identity -> principal + metadata)
#   4. how the credential is chosen: selectors evaluated in ASCENDING PRIORITY, first match wins, default last
#   5. the proof: the call through the gateway and which team key the upstream received (masked)
# Then a "what if" table and the rules of the selection.
#
# Needs: .env (KONNECT_TOKEN, AI_GATEWAY_ID) and .env.vault (KI_*, TV_KEYED_PROVIDER) from scripts/06-token-vault-setup.sh.
# Secrets are never printed: no client secret, no token string, no stored credential (Token Vault never returns one).
# KONNECT_API_URL overrides the API host (testing only).
set -euo pipefail
source "$(dirname "$0")/lib.sh"
need_cmd curl "Install curl."; need_cmd jq "brew install jq"
need_env KONNECT_TOKEN AI_GATEWAY_ID KI_TOKEN_ENDPOINT KI_ALICE_AGENT_ID KI_ALICE_AGENT_SECRET KI_BOB_AGENT_ID KI_BOB_AGENT_SECRET TV_KEYED_PROVIDER

PAUSE=0; CALL=1
for a in "$@"; do case "$a" in
  --pause) PAUSE=1 ;; --no-call) CALL=0 ;;
  *) fail "Unknown option: $a (use --pause or --no-call)" ;;
esac; done

API="${KONNECT_API_URL:-https://${KONNECT_REGION:-us}.api.konghq.com}"
GW="/v1/ai-gateways/$AI_GATEWAY_ID"

pause() { if (( PAUSE )); then read -r -p "${C_DIM}[Enter to continue]${C_RESET} " _ < /dev/tty || true; fi; }
say()   { echo "  $*"; }
why()   { echo "  ${C_YELLOW}why:${C_RESET} $*"; }

STATUS=""; BODY=""
api_get() { # api_get <path>  -> STATUS, BODY. The bearer token goes through stdin so it never appears in `ps`.
  local tmp; tmp="$(mktemp)"
  STATUS="$(printf 'header = "Authorization: Bearer %s"\n' "$KONNECT_TOKEN" | curl -sS -m 20 -K - -o "$tmp" -w '%{http_code}' "$API$1" || echo 000)"
  BODY="$(cat "$tmp")"; rm -f "$tmp"
}
ki_token() { # ki_token <client_id> <client_secret> -> access token (client credentials). Secrets go through stdin, URL-encoded.
  jq -rn --arg c "$1" --arg s "$2" '"grant_type=client_credentials&client_id=\($c|@uri)&client_secret=\($s|@uri)"' \
    | curl -sS -m 20 -X POST "$KI_TOKEN_ENDPOINT" -H 'Content-Type: application/x-www-form-urlencoded' --data @- | jq -r '.access_token // empty'
}
b64url_decode() { local s="${1//-/+}"; s="${s//_//}"; while (( ${#s} % 4 )); do s="${s}="; done; printf '%s' "$s" | base64 -d 2>/dev/null; }

# eval_selector <selector> <principal-metadata-json> -> prints MATCH | NO MATCH | CANNOT EVALUATE HERE
# Only the pattern this demo uses is evaluated here:  principal.metadata.<key> == "<value>"  (or !=).
# The real evaluation is a full CEL engine inside Token Vault; anything else is reported, not guessed.
eval_selector() {
  local sel="$1" md="$2" k v
  local re_eq='^principal\.metadata\.([A-Za-z0-9_]+) == "([^"]*)"$'
  local re_ne='^principal\.metadata\.([A-Za-z0-9_]+) != "([^"]*)"$'
  if [[ "$sel" =~ $re_eq ]]; then
    k="${BASH_REMATCH[1]}"; v="${BASH_REMATCH[2]}"
    if [[ "$(jq -r --arg k "$k" '.[$k] // empty' <<<"$md")" == "$v" ]]; then echo "MATCH"; else echo "NO MATCH"; fi
  elif [[ "$sel" =~ $re_ne ]]; then
    k="${BASH_REMATCH[1]}"; v="${BASH_REMATCH[2]}"
    if [[ "$(jq -r --arg k "$k" '.[$k] // empty' <<<"$md")" != "$v" ]]; then echo "MATCH"; else echo "NO MATCH"; fi
  else echo "CANNOT EVALUATE HERE"; fi
}

# ---------------------------------------------------------------------------------------------------
step "0. Where the pieces live"
cat <<EOF
  Kong Identity auth server  issues the agent's access token (OAuth client credentials).      $KI_ISSUER_URL
  AI Gateway                 validates that token, then asks Token Vault for the upstream key. /vault-keyed
  Token Vault                verifies the token again, finds the PRINCIPAL, picks one credential.
  keyed-mcp                  the upstream that REQUIRES an API key. It only ever sees the key.
EOF
why "two different jobs: the token proves WHO the caller is; the stored credential is WHAT the upstream needs. They never mix: the token never becomes the stored credential."
pause

# ---- Konnect lookups that every agent shares -----------------------------------------------------
step "1. Look up the directory, provider and credentials (metadata only)"
api_get /v2/directories
DIR_ID="$(jq -r '.data[0].id // empty' <<<"$BODY")"
[[ -n "$DIR_ID" ]] || fail "could not read the Kong Identity directory (HTTP $STATUS). Check KONNECT_TOKEN and KONNECT_REGION."
D="/v2/directories/$DIR_ID"
api_get "$D/vault/providers"
PID="$(jq -r --arg n "$TV_KEYED_PROVIDER" '(.data // .)[]? | select(.name==$n) | .id' <<<"$BODY" | head -1)"
[[ -n "$PID" ]] || fail "provider '$TV_KEYED_PROVIDER' not found (HTTP $STATUS). Run scripts/06-token-vault-setup.sh."
PROV_JSON="$(jq -c --arg n "$TV_KEYED_PROVIDER" '(.data // .)[]? | select(.name==$n)' <<<"$BODY" | head -1)"
say "provider    : $TV_KEYED_PROVIDER   template=$(jq -r '.template_name // "?"' <<<"$PROV_JSON")   credential_type=$(jq -r '.credential_type // "?"' <<<"$PROV_JSON")   enabled=$(jq -r '.enabled // "?"' <<<"$PROV_JSON")"
api_get "$D/vault/providers/$PID/credentials"
[[ "$STATUS" == 200 ]] || fail "could not list credentials (HTTP $STATUS)."
# Evaluation order: selectors by ascending priority, then the default (no selector) last.
CREDS="$(jq -c '[(.data // .)[]?] | sort_by(if ((.selector // "") == "") then 1 else 0 end, (.priority // 0))' <<<"$BODY")"
echo
printf '  %-10s %-48s %-8s %s\n' "PRIORITY" "SELECTOR (CEL, evaluated against the principal)" "STATUS" "CREDENTIAL ID"
jq -r '.[] | [((.priority // "-")|tostring), (if (.selector // "")=="" then "(none)  = the DEFAULT credential" else .selector end), (.status // "?"), (.id[0:8] + "...")] | @tsv' <<<"$CREDS" \
  | while IFS=$'\t' read -r p s st i; do printf '  %-10s %-48s %-8s %s\n' "$p" "$s" "$st" "$i"; done
say "(the secret values are never returned by any API; only this metadata is)"
why "Token Vault walks this list from the LOWEST priority number up and releases the FIRST selector that matches. The default is only used when nothing matches. Priorities are unique per provider; only one default is allowed."
pause

# ---- principals + identities (read once) ---------------------------------------------------------
api_get "$D/principals"
PRINCIPALS="$(jq -c '[(.data // .)[]?]' <<<"$BODY" 2>/dev/null || echo '[]')"
[[ "$STATUS" == 200 ]] || warn "could not list principals (HTTP $STATUS)."
api_get "$GW/consumers"
CONSUMERS="$(jq -c '[(.data // .)[]?]' <<<"$BODY" 2>/dev/null || echo '[]')"; CONSUMERS_STATUS="$STATUS"

explain_agent() { # explain_agent <label> <client_id> <client_secret> <expected_sub_from_setup>
  local label="$1" cid="$2" csec="$3" exp_sub="$4" tok hdr pay iss sub pid md pname ident_note matched_by cname
  step "2. $label: the token Kong Identity issues"
  tok="$(ki_token "$cid" "$csec")"
  [[ "$tok" == *.*.* ]] || { warn "could not get a token for $label (check .env.vault and KI_TOKEN_ENDPOINT)."; return 0; }
  hdr="$(b64url_decode "${tok%%.*}")"; pay="$(b64url_decode "$(cut -d. -f2 <<<"$tok")")"
  say "request : POST $KI_TOKEN_ENDPOINT   grant_type=client_credentials   client_id=$cid   (secret sent in the body, not shown)"
  say "header  : $(jq -c '{alg, typ, kid}' <<<"$hdr")      <- RS/PS/ES signatures only; the signature itself is not shown"
  say "claims  :"
  jq -r 'to_entries[] | "            \(.key): \(.value|tojson)"' <<<"$pay"
  iss="$(jq -r '.iss // empty' <<<"$pay")"; sub="$(jq -r '.sub // empty' <<<"$pay")"
  say "expires : $(jq -r 'if .exp then (.exp|todate) else "?" end' <<<"$pay")   (checked by the gateway AND by Token Vault)"
  echo
  say "How each claim is used:"
  say "  ${C_BOLD}iss${C_RESET}  = $iss"
  say "       -> must equal the strategy issuer on the gateway AND the trusted IdP issuer_url in the directory. $( [[ "$iss" == "${KI_ISSUER_URL:-}" ]] && echo "${C_GREEN}match${C_RESET}" || echo "${C_RED}differs from KI_ISSUER_URL${C_RESET}" )"
  say "  ${C_BOLD}sub${C_RESET}  = $sub"
  say "       -> THE identifier. The gateway maps it to a consumer; Token Vault maps (iss, sub) to a principal."
  say "  ${C_BOLD}exp / nbf / signature${C_RESET} -> validity only. They decide IF the caller is trusted, not WHICH key is released."
  say "  aud, scope, client_id, jti ... -> not used to choose the credential."
  pause

  step "3. $label: gateway side, token -> consumer"
  say "strategy : vault-oidc-auth (openid-connect)   consumer_claims: [ [ sub ] ]"
  cname="$(jq -r --arg s "$sub" 'first(.[] | select(.custom_id == $s)) | .name // empty' <<<"$CONSUMERS" 2>/dev/null || true)"
  if [[ -n "$cname" ]]; then say "result   : sub matches the custom_id of AI consumer '${C_BOLD}$cname${C_RESET}'  -> the gateway now knows the caller as $cname"
  else say "result   : (consumer list not readable: HTTP $CONSUMERS_STATUS) setup recorded custom_id = $exp_sub  $( [[ "$exp_sub" == "$sub" ]] && echo "${C_GREEN}= token sub${C_RESET}" || echo "${C_RED}differs from token sub${C_RESET}" )"; fi
  why "this is the gateway's own view of the caller (ACLs, rate limits, logs). It has nothing to do with which key is injected."
  pause

  step "4. $label: Token Vault side, token -> principal -> metadata"
  say "Token Vault re-verifies the token against the trusted IdP (signature via JWKS, iss, exp/nbf) and reads iss + sub."
  # Find the principal whose linked OIDC identity equals (iss, sub). The identities listing is read per principal.
  pid=""; matched_by=""
  while IFS= read -r p; do
    local id; id="$(jq -r '.id' <<<"$p")"
    api_get "$D/principals/$id/identities"
    if [[ "$STATUS" == 200 ]] && jq -e --arg i "$iss" --arg s "$sub" '[(.data // .)[]? | select((.type=="oidc") and (.issuer==$i) and ((.claim.value // .claim_value // "")==$s))] | length > 0' <<<"$BODY" >/dev/null 2>&1; then
      pid="$id"; matched_by="linked identity (oidc, issuer + sub)"; break
    fi
  done < <(jq -c '.[]' <<<"$PRINCIPALS")
  if [[ -z "$pid" ]]; then
    pid="$(jq -r --arg n "$label" 'first(.[] | select(.display_name==$n)) | .id // empty' <<<"$PRINCIPALS")"
    [[ -n "$pid" ]] && matched_by="display_name (the identities listing was not readable, so this is the setup's naming, not a proof of the (iss, sub) link)"
  fi
  if [[ -z "$pid" ]]; then
    warn "no principal found for $label. Token Vault would create one just in time with NO metadata, so the DEFAULT credential would be released."
    md='{}'; pname="(just-in-time principal)"
  else
    md="$(jq -c --arg id "$pid" 'first(.[] | select(.id==$id)) | (.metadata // {})' <<<"$PRINCIPALS")"
    pname="$(jq -r --arg id "$pid" 'first(.[] | select(.id==$id)) | .display_name' <<<"$PRINCIPALS")"
    say "match    : principal ${C_BOLD}$pname${C_RESET}  (id ${pid:0:8}...)   found by $matched_by"
  fi
  say "metadata : $md"
  say "CEL sees : principal.id, principal.display_name, principal.groups, principal.metadata  (NOT the token, NOT its claims)"
  why "the token only IDENTIFIES the principal; the selectors read the principal's metadata. Change a team in Kong Identity and the next call picks a different key, with no change to the token or the agent."
  pause

  step "5. $label: choosing the credential (ascending priority, first match wins)"
  local n=0 chosen="" row sel prio res
  while IFS=$'\t' read -r prio sel; do
    n=$((n+1))
    if [[ -z "$sel" ]]; then
      if [[ -z "$chosen" ]]; then chosen="default"; say "  [$n] default credential (no selector): nothing above matched  ->  ${C_GREEN}RELEASE the default${C_RESET}"; else say "  [$n] default credential: not evaluated (a selector already matched)"; fi
      continue
    fi
    if [[ -n "$chosen" ]]; then say "  [$n] priority $prio   $sel   ${C_DIM}not evaluated (an earlier selector already matched)${C_RESET}"; continue; fi
    res="$(eval_selector "$sel" "$md")"
    case "$res" in
      "MATCH")    chosen="$prio"; say "  [$n] priority $prio   $sel   -> ${C_GREEN}MATCH${C_RESET}  ->  RELEASE this credential and STOP" ;;
      "NO MATCH") say "  [$n] priority $prio   $sel   -> no match, try the next priority" ;;
      *)          say "  [$n] priority $prio   $sel   -> ${C_YELLOW}$res${C_RESET} (Token Vault evaluates the full CEL expression; this script only handles metadata equality)" ;;
    esac
  done < <(jq -r '.[] | [((.priority // "")|tostring), (.selector // "")] | @tsv' <<<"$CREDS")
  [[ -n "$chosen" ]] || say "  nothing matched and there is no default credential: Token Vault releases nothing and the call fails."
  pause

  if (( CALL )); then
    step "6. $label: the proof, one call through the gateway"
    local url="$KONG_PROXY_URL/vault-keyed"
    say "POST $url   Authorization: Bearer <the token above>   tool: whoami"
    mcp_init "$url" -H "Authorization: Bearer $tok"
    if [[ "$MCP_STATUS" != 200 ]]; then warn "initialize returned HTTP $MCP_STATUS (check the data plane and the README troubleshooting table)."; return 0; fi
    mcp_call_tool "$url" "$MCP_SESSION" whoami '{}' -H "Authorization: Bearer $tok"
    say "upstream answered: $(jq -r '.result.content[0].text // .error.message // .' <<<"$MCP_BODY" 2>/dev/null | head -c 200)"
    why "the upstream received the key Token Vault chose (shown masked by keyed-mcp). The agent sent only its token and never saw that key."
    pause
  fi
}

explain_agent "alice-agent" "$KI_ALICE_AGENT_ID" "$KI_ALICE_AGENT_SECRET" "${KI_ALICE_AGENT_SUB:-}"
explain_agent "bob-agent"   "$KI_BOB_AGENT_ID"   "$KI_BOB_AGENT_SECRET"   "${KI_BOB_AGENT_SUB:-}"

# ---- what-if -------------------------------------------------------------------------------------
step "7. What if the caller's metadata were different? (same selectors, same priorities)"
printf '  %-34s %s\n' "PRINCIPAL METADATA" "CREDENTIAL RELEASED"
for md in '{"team":"finance"}' '{"team":"engineering"}' '{"team":"data"}' '{}'; do
  chosen="none (nothing matched, no default)"; unknown=0
  while IFS=$'\t' read -r prio sel; do
    if [[ -z "$sel" ]]; then chosen="the DEFAULT credential"; break; fi
    r="$(eval_selector "$sel" "$md")"
    if [[ "$r" == "MATCH" ]]; then chosen="priority $prio  ($sel)"; break; fi
    [[ "$r" == "NO MATCH" ]] || unknown=1
  done < <(jq -r '.[] | [((.priority // "")|tostring), (.selector // "")] | @tsv' <<<"$CREDS")
  (( unknown )) && chosen="$chosen   (some selectors not evaluable here)"
  printf '  %-34s %s\n' "$md" "$chosen"
done
echo
say "${C_BOLD}Rules of the selection${C_RESET}"
say "  1. Selectors run in ascending priority; the first match wins and the rest are skipped."
say "  2. If no selector matches, the default credential (the one without a selector) is released."
say "  3. A selector that fails to evaluate FAILS the request. It does not fall through to the next one."
say "  4. A broader selector with a LOWER priority number wins over a narrower one. Order your selectors from most to least specific."
say "  5. A caller with no principal gets one just in time, with no metadata: only the default credential can match."
say "  6. Disabling the provider (enabled: false) is the kill switch: nothing is released for any caller."
echo
ok "done. Nothing was changed. Both agents sent the same request shape; only the principal's metadata decided the key."
