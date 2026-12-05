#!/usr/bin/env bash
# Base layer entrypoint: environment hygiene only. Starts nothing in the background.
set -euo pipefail

# Unset empty API key / GCP project env vars so CLIs cleanly use subscription OAuth login
# (an empty ANTHROPIC_API_KEY makes headless `claude -p` fail with "Invalid API key").
for _k in ANTHROPIC_API_KEY OPENAI_API_KEY GEMINI_API_KEY GOOGLE_CLOUD_PROJECT GOOGLE_CLOUD_LOCATION; do
  [ -z "${!_k:-}" ] && unset "$_k"
done
unset _k

mkdir -p "${HOME}/.claude" "${HOME}/.codex" "${HOME}/.gemini"

# A layer on top (e.g. multiagents) runs its own entrypoint first and then execs this one.
exec "$@"
