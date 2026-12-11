#!/usr/bin/env bash
# Starts the OpenTelemetry Collector, Prometheus, Grafana and Jaeger on your data plane's Docker network.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
need_cmd docker "Install Docker Desktop."
need_env KONG_DOCKER_NETWORK

docker network inspect "$KONG_DOCKER_NETWORK" >/dev/null 2>&1 \
  || fail "Docker network '$KONG_DOCKER_NETWORK' does not exist. Set KONG_DOCKER_NETWORK in .env."

info "Starting observability stack on network $KONG_DOCKER_NETWORK ..."
docker compose -f "$ROOT_DIR/docker-compose.observability.yml" --project-directory "$ROOT_DIR" up -d

for i in $(seq 1 30); do
  curl -fsS http://localhost:3000/api/health >/dev/null 2>&1 && break
  sleep 2
  [[ $i -eq 30 ]] && warn "Grafana is not answering yet - check: docker logs grafana"
done

cat <<EOF

Grafana     http://localhost:3000   (admin/admin)  -> folder "Kong MCP" -> "Kong MCP - Weather demo"
Prometheus  http://localhost:9090
Jaeger      http://localhost:16686  (traces need KONG_TRACING_INSTRUMENTATIONS=request and KONG_TRACING_SAMPLING_RATE=1
                                     on the DATA PLANE container; metrics work without them)

Metrics appear after the first tool calls: run scripts/04-demo.sh, then watch the dashboard (10 s refresh).
Raw collector output:  docker logs otel-collector 2>&1 | grep -A 12 kong.gen_ai.mcp
EOF
