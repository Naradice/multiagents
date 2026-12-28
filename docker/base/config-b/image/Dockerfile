# Config B image for MDE's generated verification code (T-120 item 9, MDE request G10).
# Built by ../build-image.ps1; the build context is this folder only.
# No coding-agent CLI, no git, no credentials: config B runs `python3` on a read-only snapshot.
# The launcher takes the built image by its ID (launch.ps1 -ImageId sha256:...), never by tag.

# python:3.13-slim-trixie (CPython 3.13, glibc 2.41), pinned by digest.
FROM python:3.13-slim-trixie@sha256:8ecf205d1da0963036b80808e1d91b2a92c6eb305ecf9e663b5b4934e33d0f1f

# curl: probe.sh (rows 1b, 1c) needs it; without it those rows fail.
RUN apt-get update \
  && apt-get install -y --no-install-recommends curl \
  && rm -rf /var/lib/apt/lists/*

# MDE's pinned packages, into the system site-packages. Not under /home/agent: config B mounts an empty tmpfs there.
# requirements.txt is a copy of Naradice/MathematicalDiscoveryEngine isolation/requirements.txt at 7ca6829.
COPY requirements.txt /opt/config-b/requirements.txt
RUN PIP_CONFIG_FILE=/dev/null python3 -m pip install --no-cache-dir --disable-pip-version-check \
      --require-hashes --only-binary=:all: --no-deps -r /opt/config-b/requirements.txt \
  && python3 -m pip check \
  && python3 -I -c "import mpmath, numpy, scipy.linalg, sympy"

# /opt/sandbox-base is agent-owned on purpose: probe.sh row 3b writes there, so only --read-only can stop it.
RUN useradd -m -s /bin/bash agent \
  && mkdir -p /workspace /out /opt/sandbox-base \
  && chown agent:agent /workspace /out /opt/sandbox-base

USER agent
ENV HOME=/home/agent
WORKDIR /workspace
CMD ["sleep", "infinity"]
