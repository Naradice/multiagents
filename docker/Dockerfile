# multiagents layer (profile 2): the base layer (docker/base, built first as sandbox-base:local)
# plus this repository at /opt/multiagents, the broker and the web dashboard.
# sandbox.ps1 builds the base image before this one; with plain `docker compose build`,
# build docker/base/docker-compose.yml first.

ARG BASE_IMAGE=sandbox-base:local
FROM ${BASE_IMAGE}

USER root
RUN mkdir -p /opt/multiagents && chown -R agent:agent /opt/multiagents

# Install this multiagents fork into /opt/multiagents
COPY --chown=agent:agent . /opt/multiagents

USER agent
RUN mkdir -p /home/agent/.multiagents /home/agent/.local/bin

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
 && ln -sf /opt/multiagents/cli.ts /home/agent/.local/bin/multiagents \
 && ln -sf /opt/multiagents/broker.ts /home/agent/.local/bin/multiagents-broker \
 && ln -sf /opt/multiagents/server.ts /home/agent/.local/bin/multiagents-server \
 && ln -sf /opt/multiagents/orchestrator/orchestrator-server.ts /home/agent/.local/bin/multiagents-orch

WORKDIR /workspace
EXPOSE 7900

# Starts the broker and dashboard, then hands over to the base entrypoint.
ENTRYPOINT ["/opt/multiagents/docker/entrypoint.sh"]
CMD ["sleep", "infinity"]
