#!/usr/bin/env bash
# Print a Keycloak access token (handy for MCP Inspector, curl, or jwt.io).
#
#   scripts/token.sh alice            # password grant for a demo user (password = <name>123)
#   scripts/token.sh agent            # client-credentials token for the weather-agent service account
#   scripts/token.sh alice --decode   # print the decoded claims instead
set -euo pipefail
source "$(dirname "$0")/lib.sh"
need_cmd jq "brew install jq"

who="${1:-}"; [[ -n "$who" ]] || fail "usage: token.sh <alice|bob|carol|dave|agent> [--decode]"
if [[ "$who" == "agent" ]]; then tok="$(agent_token)"; else tok="$(user_token "$who" "${who}123")"; fi
[[ -n "$tok" ]] || fail "No token returned - is Keycloak up (scripts/01-keycloak-up.sh)?"

if [[ "${2:-}" == "--decode" ]]; then
  b="$(cut -d. -f2 <<<"$tok" | tr '_-' '/+')"; while (( ${#b} % 4 )); do b="$b="; done
  echo "$b" | base64 -d | jq .
else
  echo "$tok"
fi
