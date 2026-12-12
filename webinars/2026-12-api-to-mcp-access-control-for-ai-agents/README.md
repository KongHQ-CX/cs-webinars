# API to MCP: Access Control for AI Agents

Code from the Kong Customer Success webinar. It turns the public Open-Meteo REST API into governed MCP servers on a Konnect-managed **Kong AI Gateway 2.x** data plane running in Docker, then adds authentication, per-tool access control, rate limits, observability and credential brokering (Token Vault). Everything in Konnect is created with `kongctl`.

All commands below run from this folder.

## Scenarios

| # | Scenario | Endpoint | Section |
|---|---|---|---|
| 1 | Convert a REST API into MCP tools and aggregate them | `/weather-key` | [Build the MCP servers](#2-build-the-mcp-servers) |
| 2 | API-key authentication and per-tool ACLs | `/weather-key` | [API key and ACLs](#3-api-key-authentication-and-tool-acls) |
| 3 | OIDC authentication with Keycloak | `/weather-oidc` | [OIDC](#4-oidc-with-keycloak) |
| 4 | Tiered rate limits and input validation | `/weather-key`, `/weather-lite` | [Limits](#5-rate-limits-and-validation) |
| 5 | Observability (OpenTelemetry, Prometheus, Grafana, Jaeger) | | [Observability](#6-observability) |
| 6 | Convert and serve in one object | `/weather-single` | [One-file server](#7-optional-convert-and-serve-in-one-file) |
| 7 | A public MCP server behind the gateway (DeepWiki) | `/deepwiki` | [Passthrough](#8-a-public-mcp-server-behind-the-gateway) |
| 8 | Token Vault: a different upstream key per team | `/vault-keyed` | [Token Vault](#9-token-vault) |
| 9 | Token Vault with a public Keycloak as the identity provider (optional) | `/vault-keyed-kc` | [Public Keycloak](#10-optional-token-vault-with-a-public-keycloak) |

Personas used throughout: **alice** (admin), **bob** (developer), **carol** (viewer), **dave** (suspended: authenticated, denied everything), and the **weather-agent** service account (developer, client credentials).

| Tool | admin | developer | viewer | suspended |
|---|:-:|:-:|:-:|:-:|
| `search-location` | yes | yes | yes | no |
| `get-current-weather` | yes | yes | yes | no |
| `get-forecast`, `get-hourly-forecast` | yes | yes | no | no |
| `get-air-quality` | yes | yes | no | no |
| `get-historical-weather`, `get-marine-forecast` | yes | no | no | no |

## What is in this folder

| Path | Purpose |
|---|---|
| `kongctl/` | Declarative Konnect config: auth strategies, policies, identity, MCP servers (`mcp/` one file per server, `40`/`41` the same as two bundles), Token Vault (`60`), extras (`extras/`) |
| `scripts/` | Setup, demo and teardown scripts (see the sections below) |
| `docker-compose.kong.yml` | Konnect-managed data plane `kong/kong-ai-gateway` |
| `docker-compose.keycloak.yml`, `keycloak/` | Local Keycloak with the `kong-mcp` realm |
| `docker-compose.observability.yml`, `observability/` | OTel Collector, Prometheus, Grafana (dashboard provisioned), Jaeger |
| `docker-compose.vault.yml`, `keyed-mcp/` | A tiny MCP server that requires an API key (the Token Vault upstream) |
| `.env.example` | Settings and demo-only credentials |

## Prerequisites

- A Konnect organization with access to **AI Gateway 2.x**, and a Konnect **personal access token** (https://cloud.konghq.com/global/account/tokens).
- `docker` with Compose v2, `kongctl` (v1.25.0 or later), `jq`, `curl`, `openssl`, `python3`.
- Outbound internet from the data plane to `*.open-meteo.com` (and `mcp.deepwiki.com` for scenario 7).
- For scenarios 8 and 9 only: a Kong Identity **directory** in your organization (the script reuses an existing one and creates nothing in it that it does not need).

## 0. Setup

```bash
chmod +x scripts/*.sh     # git may not keep the executable bit; or prefix each call with `bash`
cp .env.example .env      # then edit it
```

Set at least `KONNECT_TOKEN` and `KONNECT_REGION` (`us`, `eu`, `au`, `me`, `in` or `sg`). Leave `AI_GATEWAY_ID` blank if you start the data plane with the script below; it creates its own gateway and records the ID in `.env.gateway`. If you already run an AI Gateway data plane, set `AI_GATEWAY_ID` (`kongctl get ai-gateways --pat "$KONNECT_TOKEN"`) and `KONG_DOCKER_NETWORK` (the Docker network your data plane is on).

The demo keys and passwords in `.env.example` and `keycloak/realm-kong-mcp.json` are **demo values for a local setup**. Do not reuse them anywhere real.

Check your environment (read-only):

```bash
scripts/00-preflight.sh
```

Start the data plane (skip if you already run one). It creates a Konnect AI Gateway named `mcp-weather-demo`, registers a self-signed client certificate, and starts the container with `docker-compose.kong.yml`:

```bash
scripts/07-kong-dp-up.sh --dry-run   # preview
scripts/07-kong-dp-up.sh             # shows the plan, asks, then creates and starts
```

Start Keycloak (needed for scenarios 3, 8 and 9). It joins the data plane's Docker network under the name `keycloak`:

```bash
scripts/01-keycloak-up.sh
echo "127.0.0.1 keycloak" | sudo tee -a /etc/hosts   # so tokens fetched from your machine carry the same issuer
```

| Item | Value |
|---|---|
| Admin console | http://localhost:8080 (`admin` / `admin`) |
| Realm | `kong-mcp` |
| Users | `alice/alice123`, `bob/bob123`, `carol/carol123`, `dave/dave123` |
| Service account | client `weather-agent`, secret `weather-agent-secret` |

Create the basic Konnect setup (auth strategies, policies, consumers, consumer groups; no MCP servers yet), then load the helpers into your shell:

```bash
scripts/02-apply.sh --dry-run   # show the diff only
scripts/02-apply.sh             # show the diff, ask, apply (creates and updates, never deletes)
source scripts/env.sh           # loads .env* and defines `kc` = kongctl + your token (run from this folder)
```

## 1. and 2. Build the MCP servers

Open-Meteo is spread over five hosts and an MCP server points at one upstream URL, so each host becomes one `conversion-only` source (it defines tools, serves nothing). A `listener` then aggregates the sources into one endpoint.

One command at a time (preview with `kc diff --mode apply -f <file>`):

```bash
kc apply -f kongctl/mcp/01-forecast.yaml       # 3 tools
kc apply -f kongctl/mcp/02-geocoding.yaml      # search-location
kc apply -f kongctl/mcp/03-air-quality.yaml
kc apply -f kongctl/mcp/04-archive.yaml
kc apply -f kongctl/mcp/05-marine.yaml
kc apply -f kongctl/mcp/10-listener-key.yaml   # /weather-key, API-key auth (needs the five sources first)
```

Or all at once: `scripts/02-apply.sh --all` (the same definitions, from `kongctl/40-mcp-sources.yaml` and `41-mcp-listeners.yaml`; keep the two copies in sync if you edit a tool).

Use `kc apply`, not `kc sync`: sync deletes anything not in the file. Config reaches the data plane a few seconds after an apply.

## 3. API key authentication and tool ACLs

```bash
scripts/04-demo.sh auth     # no key or a wrong key -> 401
scripts/04-demo.sh tools    # the seven tools and their generated input schemas
scripts/04-demo.sh acl      # each persona sees and may call a different set; denied calls -> 403
```

`scripts/04-demo.sh` with no argument runs every section and pauses between them (`--no-pause` to run straight through). Sections: `auth`, `tools`, `acl`, `oidc`, `ratelimit`, `validation`, `lite`, `vault`.

By hand (MCP Streamable HTTP needs an `initialize` handshake first):

```bash
source scripts/env.sh
SID=$(curl -si -X POST "$KONG_PROXY_URL/weather-key" -H "X-API-Key: $KEY_CAROL" \
  -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
  --json '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"cli","version":"1"}}}' \
  | tr -d '\r' | awk -F': ' 'tolower($1)=="mcp-session-id"{print $2}')
curl -s -X POST "$KONG_PROXY_URL/weather-key" -H "X-API-Key: $KEY_CAROL" \
  -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' -H "Mcp-Session-Id: $SID" \
  --json '{"jsonrpc":"2.0","id":2,"method":"tools/list"}'
```

MCP Inspector works too: `npx -y @modelcontextprotocol/inspector`, transport **Streamable HTTP**, URL `http://localhost:8000/weather-key`, header `X-API-Key: <key>`.

## 4. OIDC with Keycloak

Same five sources and ACLs, a different front door:

```bash
kc apply -f kongctl/mcp/11-listener-oidc.yaml   # /weather-oidc
scripts/04-demo.sh oidc
scripts/token.sh alice --decode                 # decoded claims; `scripts/token.sh agent` for the service account
```

The token's `iss` must equal the issuer in `kongctl/10-auth-strategies.yaml` (`http://keycloak:8080/realms/kong-mcp`), and the AI Consumer `custom_id` must equal the token's `preferred_username`.

## 5. Rate limits and validation

```bash
scripts/04-demo.sh ratelimit    # viewer tier: 30 requests a minute -> HTTP 429 (admin 300, developer 60)
scripts/04-demo.sh validation   # out-of-range input (for example latitude 95) is rejected by the tool schema
```

The limit counts every HTTP request from a consumer (initialize, list, calls), not only tool calls.

Per-tool limits on a single conversion-listener:

```bash
kc apply -f kongctl/extras/50-weather-lite.yaml   # /weather-lite
scripts/04-demo.sh lite
```

## 6. Observability

```bash
scripts/03-observability-up.sh
```

Grafana http://localhost:3000 (dashboard **Kong MCP - Weather demo**: calls by tool, latency, ACL allowed versus denied), Jaeger http://localhost:16686. Metrics need no extra setup. For traces, add `KONG_TRACING_INSTRUMENTATIONS=request` and `KONG_TRACING_SAMPLING_RATE=1` to the data plane's environment and recreate it. Generate traffic first (run the sections above, including a few 403s on purpose).

## 7. Optional: convert and serve in one file

```bash
kc apply -f kongctl/extras/51-weather-single.yaml   # /weather-single: three forecast tools in one conversion-listener
```

A `conversion-listener` has one upstream URL, so one file covers one Open-Meteo host.

## 8. A public MCP server behind the gateway

A `passthrough-listener` fronts an MCP server you already run. No tools are defined in Kong; `tools/list` goes to the upstream at runtime. API-key auth and policies are added in front.

```bash
kc apply -f kongctl/extras/62-passthrough-deepwiki.yaml   # /deepwiki -> https://mcp.deepwiki.com/mcp
source scripts/env.sh
curl -s -o /dev/null -w '%{http_code}\n' -X POST "$KONG_PROXY_URL/deepwiki" \
  -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
  --json '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"cli","version":"1"}}}'   # 401: no key
```

Repeat the handshake with `-H "X-API-Key: $KEY_ALICE"`, then `tools/list`: DeepWiki's tools (`read_wiki_structure`, `read_wiki_contents`, `ask_wiki_question`) come back. This scenario has not been run end to end against a live gateway; confirm the tool argument names from `tools/list`.

## 9. Token Vault

[Kong Identity Token Vault](https://developer.konghq.com/identity/token-vault/) stores credentials for upstream services and releases them to the gateway, which injects them into the call. The agent never holds the credential. Here `/vault-keyed` fronts the `keyed-mcp` mock (it requires an API key), and the gateway picks the key from the caller's principal: `alice-agent` (team finance) gets the finance key, `bob-agent` (team engineering) the engineering key, anyone else the default key.

Callers authenticate with a **Kong Identity auth server**, not Keycloak, because Token Vault runs in Konnect and must reach its trusted IdP over public HTTPS.

```bash
scripts/06-token-vault-setup.sh --dry-run    # read-only preview
scripts/06-token-vault-setup.sh              # shows the plan, asks, creates what is missing (never deletes); writes .env.vault
source scripts/env.sh                        # load .env.vault into this shell
docker compose -f docker-compose.kong.yml up -d --force-recreate   # gives the vault private key to the data plane
docker compose -f docker-compose.vault.yml up -d                   # the keyed-mcp upstream
scripts/02-apply.sh --vault                  # declares the token-vault datastore and /vault-keyed
scripts/04-demo.sh vault                     # alice-agent -> finance key, bob-agent -> engineering key
scripts/09-token-vault-explain.sh --pause    # read-only: decodes the tokens, shows the principal, walks the selectors by priority
```

How the key is chosen, as `09-token-vault-explain.sh` shows it: the access token only identifies the caller (`iss` and `sub`). Token Vault maps those to a **principal** (carrying metadata such as `team`), then evaluates each stored credential's CEL **selector** in ascending **priority** and releases the first match (priority 10 `team == "finance"`, priority 20 `team == "engineering"`, then the default credential). A selector that errors fails the request; it does not fall through. Credentials are cached on the gateway for up to 5 minutes. The script prints no token, client secret or stored credential.

Things that commonly go wrong:

- `TOKEN_VAULT_PRIVATE_KEY` must be the **full PEM** (with the `-----BEGIN PRIVATE KEY-----` lines and real newlines). A headerless one-line value gives HTTP 502 `no private key configured`. The setup script writes it correctly to `.env.vault`; recreate the data plane after sourcing it.
- Needs AI Gateway **2.3 or later**.
- After a reset the auth server gets a new hostname, so re-run `scripts/insomnia-gen.sh` and re-import its clients.

The shared-key-per-team path was verified end to end on 2026-12-10 against AI Gateway 2.3. The per-user GitHub OAuth provider is optional (`GITHUB_CLIENT_ID` and `GITHUB_CLIENT_SECRET` in `.env`) and is not part of this demo.

To start the Token Vault part again from scratch: `scripts/08-token-vault-reset.sh` (plan only) and `--delete` (asks you to type `delete`).

## 10. Optional: Token Vault with a public Keycloak

`kongctl/extras/61-token-vault-keycloak.yaml` declares `/vault-keyed-kc`, where Keycloak (reachable over public HTTPS) is the trusted IdP instead of a Kong Identity auth server. It is **untested**. Set `PUBLIC_KEYCLOAK_URL` in `.env` to your public Keycloak base URL, replace the placeholder `keycloak.example.com` issuer in the YAML with it, and register that issuer as a trusted IdP in Konnect with principals whose identities map to the `team` metadata.

Konnect has to reach the issuer over public HTTPS, so the local Keycloak needs a public URL. Pick one:

- **Cloudflare Tunnel** (what the demo was built with): `cloudflared tunnel --url http://localhost:8080` gives a random `trycloudflare.com` hostname per run, or a stable hostname if you have a Cloudflare-managed domain.
- **ngrok, free account** (an alternative to the Cloudflare tunnel): `ngrok http 8080`. ngrok's [current free plan](https://ngrok.com/docs/pricing-limits/free-plan-limits) gives you one automatically assigned dev domain that stays the same across restarts, with 1 GB of bandwidth a month and 20k HTTP requests a month, which is plenty for a demo. It does not let you reserve a custom domain, so the issuer is whatever hostname ngrok assigns. Put that hostname in `PUBLIC_KEYCLOAK_URL` and the YAML issuer. Keycloak must accept the forwarded host and protocol headers, as `docker-compose.keycloak.yml` already does for a tunnel.
- **Okta instead of Keycloak** (no tunnel at all): sign up for a free [Okta Integrator Free Plan](https://developer.okta.com/signup/) org (it replaced the Developer Edition orgs in 2025) and use its authorization server as the trusted IdP, as in Kong's [Token Vault with Okta guide](https://developer.konghq.com/ai-gateway/use-token-vault-with-github-mcp-server/). Okta is already public, so nothing has to be exposed. You would recreate the demo users (alice, bob) and an OIDC app in Okta, change `issuer`, `client_id` and `client_secret` in `61-token-vault-keycloak.yaml` to the Okta values, and confirm which claim in the Okta access token matches the AI Consumer `custom_id` (`preferred_username` is a Keycloak claim). That path has not been tried here.

Whichever you choose, the issuer in Konnect, the issuer in the YAML and the `iss` in the token must be identical, and a new tunnel hostname means updating all three.

## Insomnia clients (optional)

```bash
scripts/insomnia-gen.sh   # writes ready-to-import MCP clients to insomnia/ (git-ignored: the files contain demo keys and client secrets)
```

In Insomnia: Import, File, pick the files. For the Keycloak password-grant clients open the Auth tab and click **Fetch tokens** before connecting.

## Troubleshooting

| Symptom | Likely cause and fix |
|---|---|
| `/weather-oidc` returns 401 with a valid token | Issuer mismatch. Compare `scripts/token.sh alice --decode` with the issuer in `kongctl/10-auth-strategies.yaml`, and confirm the data plane can resolve `keycloak` (`scripts/01-keycloak-up.sh` tests this). |
| 401 for a user who should exist | The AI Consumer `custom_id` must equal `preferred_username`. A valid token with no matching consumer is rejected by design. |
| `tools/list` shows every tool | Per-tool ACLs may be enforced at `tools/call` (403) while `tools/list` follows the default ACL. The calls are still denied. |
| `kongctl apply` rejects a field | kongctl's schema can lag the API. Run `kongctl explain ai_gateway_mcp_servers` and remove the field. |
| 429 sooner than expected | The tier limit counts all requests from a consumer. Wait a minute. |
| No metrics in Grafana | Generate traffic first. Check `docker logs otel-collector 2>&1 \| grep kong.gen_ai.mcp`. |
| No traces in Jaeger | Set `KONG_TRACING_INSTRUMENTATIONS=request` and `KONG_TRACING_SAMPLING_RATE=1` on the data plane. |
| Empty reply or HTTP 000 right after recreating the data plane | It is still starting. Wait for `docker ps` to show `healthy`. |
| `/vault-keyed` returns 502 | The vault private key is missing or not a full PEM (see Token Vault above). |
| `/vault-keyed` returns the default key for everyone | The principal was not matched or the selector was false. Check the principal's identity and `team` metadata in Konnect, then run `scripts/09-token-vault-explain.sh`. |
| 401 on `/vault-keyed` with a valid Kong Identity token | The token `sub` must equal the AI Consumer `custom_id`, and `KI_ISSUER_URL` must equal the token `iss` (both in `.env.vault`). |
| Insomnia "Fetch tokens" returns 404 | The auth server host changed after a vault reset. Regenerate with `scripts/insomnia-gen.sh` and re-import. |
| Keycloak cannot join the network | Fix `KONG_DOCKER_NETWORK` (`docker network ls`). The compose file declares it as external. |

## Clean up

```bash
scripts/05-teardown.sh --dry-run          # preview
scripts/05-teardown.sh                    # asks you to type 'delete'; removes the demo's Konnect resources and local containers
scripts/05-teardown.sh --with-dataplane   # also removes the data plane container and the network it owns
```

Only resources declared in `kongctl/*.yaml` are removed; your AI Gateway is untouched, and so are the Kong Identity resources (auth server, principals, providers, vault key). Remove those with `scripts/08-token-vault-reset.sh --delete` or in Konnect.

## References

- AI MCP Server: https://developer.konghq.com/ai-gateway/entities/ai-mcp-server/
- Map a REST API to MCP tools: https://developer.konghq.com/ai-gateway/map-api-to-mcp-tools/
- Aggregate MCP tools: https://developer.konghq.com/ai-gateway/aggregate-mcp-tools/
- OpenID Connect with AI Gateway: https://developer.konghq.com/ai-gateway/openid-connect/
- Monitor MCP traffic with OpenTelemetry: https://developer.konghq.com/ai-gateway/monitor-mcp-traffic-with-otel/
- kongctl for AI Gateway: https://developer.konghq.com/ai-gateway/kongctl/
- Kong Identity Token Vault: https://developer.konghq.com/identity/token-vault/
- Open-Meteo: https://open-meteo.com/en/docs
