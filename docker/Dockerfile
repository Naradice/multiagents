# Isolated Linux sandbox for running multiagents (Claude Code / Codex CLI)
# without exposing the Windows host filesystem outside /workspace.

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

# Create non-root user (required by Claude Code --dangerously-skip-permissions)
# Note: oven/bun:1-debian already defines user `bun` with UID 1000, so let useradd pick a free UID.
RUN useradd -m -s /bin/bash agent \
 && mkdir -p /opt/multiagents /workspace \
 && chown -R agent:agent /opt/multiagents /workspace

# Install this multiagents fork into /opt/multiagents
COPY --chown=agent:agent . /opt/multiagents

USER agent
ENV HOME=/home/agent
ENV BUN_INSTALL=/home/agent/.bun
ENV CLAUDE_CONFIG_DIR=/home/agent/.claude
ENV NO_BROWSER=true
ENV PATH="/home/agent/.bun/bin:/home/agent/.local/bin:/home/agent/.antigravity/bin:${PATH}"

# Install Antigravity CLI (agy) when enabled, and guard interactive bash against empty API keys & dashboard token leakage
RUN mkdir -p /home/agent/.claude /home/agent/.codex /home/agent/.gemini /home/agent/.multiagents /home/agent/.local/bin \
 && printf '\n# Unset empty API key / GCP project env vars so CLIs fall back to subscription OAuth login\nfor _k in ANTHROPIC_API_KEY OPENAI_API_KEY GEMINI_API_KEY GOOGLE_CLOUD_PROJECT GOOGLE_CLOUD_LOCATION; do [ -z "${!_k:-}" ] && unset "$_k"; done; unset _k\nunset MULTIAGENTS_DASHBOARD_TOKEN\n' >> /home/agent/.bashrc \
 && if [ "$INSTALL_AGY" = "1" ]; then curl -fsSL https://antigravity.google/cli/install.sh | bash; fi

WORKDIR /opt/multiagents
RUN (bun install --frozen-lockfile || bun install) \
 && sed -i 's/\r$//' \
      /opt/multiagents/docker/entrypoint.sh \
      /opt/multiagents/cli.ts \
      /opt/multiagents/broker.ts \
      /opt/multiagents/server.ts \
      /opt/multiagents/orchestrator/orchestrator-server.ts \
 && chmod +x \
      /opt/multiagents/docker/entrypoint.sh \
      /opt/multiagents/cli.ts \
      /opt/multiagents/broker.ts \
      /opt/multiagents/server.ts \
      /opt/multiagents/orchestrator/orchestrator-server.ts \
 && mkdir -p /home/agent/.local/bin \
 && ln -sf /opt/multiagents/cli.ts /home/agent/.local/bin/multiagents \
 && ln -sf /opt/multiagents/broker.ts /home/agent/.local/bin/multiagents-broker \
 && ln -sf /opt/multiagents/server.ts /home/agent/.local/bin/multiagents-server \
 && ln -sf /opt/multiagents/orchestrator/orchestrator-server.ts /home/agent/.local/bin/multiagents-orch

WORKDIR /workspace
EXPOSE 7900

ENTRYPOINT ["/opt/multiagents/docker/entrypoint.sh"]
CMD ["sleep", "infinity"]
