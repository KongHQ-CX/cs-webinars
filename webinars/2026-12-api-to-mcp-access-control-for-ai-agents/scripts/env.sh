# Source this file (do not execute it) from the project root, in bash or zsh:
#
#   source scripts/env.sh
#
# It loads .env, .env.vault and .env.gateway into your shell and defines `kc`, a kongctl wrapper that adds
# your Konnect token, so the kc commands in the README stay short:
#
#   kc apply -f kongctl/mcp/01-forecast.yaml
#
# .env.gateway is loaded last on purpose: its AI_GATEWAY_ID (from scripts/07-kong-dp-up.sh) overrides .env.

if [ ! -f .env ]; then
  echo "env.sh: run this from the project root (no .env found in $(pwd))" >&2
  return 1 2>/dev/null || exit 1
fi

set -a
. ./.env
[ -f ./.env.vault ] && . ./.env.vault
[ -f ./.env.gateway ] && . ./.env.gateway
set +a

export KONGCTL_DEFAULT_KONNECT_REGION="${KONNECT_REGION:-us}"

kc() { kongctl "$@" --pat "$KONNECT_TOKEN"; }

if [ -z "${KONNECT_TOKEN:-}" ] || [ -z "${AI_GATEWAY_ID:-}" ]; then
  echo "env.sh: KONNECT_TOKEN or AI_GATEWAY_ID is empty. Set the token in .env and run scripts/07-kong-dp-up.sh (or set AI_GATEWAY_ID)." >&2
else
  echo "env.sh: ready. AI gateway ${AI_GATEWAY_ID}, region ${KONGCTL_DEFAULT_KONNECT_REGION}. Use:  kc apply -f <file>"
fi
