# Isolated Linux sandbox for running multiagents (Claude Code / Codex CLI)
# without exposing the Windows host filesystem outside /workspace.

FROM oven/bun:1-debian

ARG DEBIAN_FRONTEND=noninteractive
ARG INSTALL_CLAUDE=1
ARG INSTALL_CODEX=1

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

# Install agent CLIs globally
RUN if [ "$INSTALL_CLAUDE" = "1" ]; then npm install -g @anthropic-ai/claude-code; fi \
 && if [ "$INSTALL_CODEX" = "1" ]; then npm install -g @openai/codex; fi \
 && npm cache clean --force

# Create non-root user (required by Claude Code --dangerously-skip-permissions)
RUN useradd -m -s /bin/bash -u 1000 agent \
 && mkdir -p /opt/multiagents /workspace \
 && chown -R agent:agent /opt/multiagents /workspace

# Install this multiagents fork into /opt/multiagents
COPY --chown=agent:agent . /opt/multiagents

USER agent
ENV HOME=/home/agent
ENV PATH="/home/agent/.bun/bin:/home/agent/.local/bin:${PATH}"

WORKDIR /opt/multiagents
RUN bun install --frozen-lockfile || bun install \
 && bun install -g /opt/multiagents \
 && sed -i 's/\r$//' /opt/multiagents/docker/entrypoint.sh \
 && chmod +x /opt/multiagents/docker/entrypoint.sh

WORKDIR /workspace
EXPOSE 7900

ENTRYPOINT ["/opt/multiagents/docker/entrypoint.sh"]
CMD ["sleep", "infinity"]
