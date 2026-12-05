# Base layer (profile 1): one isolated container + the coding-agent CLIs.
# No broker, no dashboard, no multiagents code: the build context is docker/base only,
# so nothing outside this folder can end up in the image. The multiagents layer
# (docker/Dockerfile) is built FROM this image.

FROM oven/bun:1-debian

ARG DEBIAN_FRONTEND=noninteractive
ARG INSTALL_CLAUDE=1
ARG INSTALL_CODEX=1
ARG INSTALL_AGY=1
ARG INSTALL_GEMINI=0

# Core runtime, git, Python, and Node.js 22 LTS (for Claude Code / Codex CLI)
RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates \
    curl \
    git \
    gnupg \
    jq \
    lsof \
    procps \
    python3 \
    python3-pip \
    python3-venv \
    ripgrep \
  && curl -fsSL https://deb.nodesource.com/setup_22.x | bash - \
  && apt-get install -y --no-install-recommends nodejs \
  && rm -rf /var/lib/apt/lists/*

# Install npm-based agent CLIs globally
RUN if [ "$INSTALL_CLAUDE" = "1" ]; then npm install -g @anthropic-ai/claude-code; fi \
 && if [ "$INSTALL_CODEX" = "1" ]; then npm install -g @openai/codex; fi \
 && if [ "$INSTALL_GEMINI" = "1" ]; then npm install -g @google/gemini-cli; fi \
 && npm cache clean --force

# Non-root user (required by Claude Code --dangerously-skip-permissions).
# oven/bun:1-debian already defines user `bun` with UID 1000, so let useradd pick a free UID.
# /data and /out are mount points for the stage-2 mounts (read-only datasets, per-run output).
RUN useradd -m -s /bin/bash agent \
 && mkdir -p /workspace /data /out /opt/sandbox-base \
 && chown -R agent:agent /workspace /out /opt/sandbox-base

COPY --chown=agent:agent entrypoint.sh /opt/sandbox-base/entrypoint.sh
RUN sed -i 's/\r$//' /opt/sandbox-base/entrypoint.sh && chmod +x /opt/sandbox-base/entrypoint.sh

USER agent
ENV HOME=/home/agent
ENV BUN_INSTALL=/home/agent/.bun
ENV CLAUDE_CONFIG_DIR=/home/agent/.claude
ENV NO_BROWSER=true
ENV PATH="/home/agent/.bun/bin:/home/agent/.local/bin:/home/agent/.antigravity/bin:${PATH}"

# Install Antigravity CLI (agy) when enabled, and guard interactive bash against empty API keys
RUN mkdir -p /home/agent/.claude /home/agent/.codex /home/agent/.gemini /home/agent/.local/bin \
 && printf '\n# Unset empty API key / GCP project env vars so CLIs fall back to subscription OAuth login\nfor _k in ANTHROPIC_API_KEY OPENAI_API_KEY GEMINI_API_KEY GOOGLE_CLOUD_PROJECT GOOGLE_CLOUD_LOCATION; do [ -z "${!_k:-}" ] && unset "$_k"; done; unset _k\nunset MULTIAGENTS_DASHBOARD_TOKEN\n' >> /home/agent/.bashrc \
 && if [ "$INSTALL_AGY" = "1" ]; then curl -fsSL https://antigravity.google/cli/install.sh | bash; fi

WORKDIR /workspace

ENTRYPOINT ["/opt/sandbox-base/entrypoint.sh"]
CMD ["sleep", "infinity"]
