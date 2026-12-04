#!/usr/bin/env bash
set -euo pipefail

# Unset empty API key / GCP project env vars so CLIs cleanly use subscription OAuth login.
[ -z "${ANTHROPIC_API_KEY:-}" ] && unset ANTHROPIC_API_KEY
[ -z "${OPENAI_API_KEY:-}" ] && unset OPENAI_API_KEY
[ -z "${GEMINI_API_KEY:-}" ] && unset GEMINI_API_KEY
[ -z "${GOOGLE_CLOUD_PROJECT:-}" ] && unset GOOGLE_CLOUD_PROJECT
[ -z "${GOOGLE_CLOUD_LOCATION:-}" ] && unset GOOGLE_CLOUD_LOCATION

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

exec "$@"
