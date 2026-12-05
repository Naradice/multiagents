#!/usr/bin/env bash
# multiagents layer entrypoint: start the broker and dashboard, then run the base entrypoint.
set -euo pipefail

# Unset empty API key / GCP project env vars before anything (broker, dashboard) inherits them.
for _k in ANTHROPIC_API_KEY OPENAI_API_KEY GEMINI_API_KEY GOOGLE_CLOUD_PROJECT GOOGLE_CLOUD_LOCATION; do
  [ -z "${!_k:-}" ] && unset "$_k"
done
unset _k

# Capture dashboard token for the dashboard server only; unset before starting broker/shell.
DASH_TOKEN="${MULTIAGENTS_DASHBOARD_TOKEN:-}"
unset MULTIAGENTS_DASHBOARD_TOKEN

mkdir -p "${HOME}/.multiagents" "${HOME}/.claude" "${HOME}/.codex" "${HOME}/.gemini"

# Configure MCP servers inside the container (idempotent)
multiagents install-mcp >/dev/null 2>&1 || true

# Start the singleton broker daemon
multiagents broker start >/dev/null 2>&1 || true

# Start Web Dashboard in background (bound to MULTIAGENTS_WEB_HOST, published only to host 127.0.0.1)
if [ "${MULTIAGENTS_START_DASHBOARD:-1}" = "1" ]; then
  MULTIAGENTS_NO_OPEN=1 \
  MULTIAGENTS_DASHBOARD_QUIET_TOKEN=1 \
  MULTIAGENTS_DASHBOARD_TOKEN="${DASH_TOKEN}" \
    bun /opt/multiagents/dashboard/server.ts >/tmp/multiagents-dashboard.log 2>&1 &
fi
unset DASH_TOKEN

exec /opt/sandbox-base/entrypoint.sh "$@"
