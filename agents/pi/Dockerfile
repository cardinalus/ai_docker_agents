# agents/pi/Dockerfile — image for the pi coding agent (ENTRYPOINT: pi).
# Adapted from the install-pi-stack.sh Dockerfile heredoc (reference).
# Pin for reproducible builds: --build-arg PI_VERSION=<ver> --build-arg NODE_IMAGE=node:22-bookworm-slim
ARG NODE_IMAGE=node:22-bookworm-slim
ARG UV_IMAGE=ghcr.io/astral-sh/uv:latest
ARG DOCKER_CLI_IMAGE=docker:cli

# Define named stages from external images so COPY --from can reference them
FROM ${UV_IMAGE} AS uv
FROM ${DOCKER_CLI_IMAGE} AS docker-cli

FROM ${NODE_IMAGE}

RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates \
    curl \
    git \
    ripgrep \
    fd-find \
    python3 \
    python3-venv \
    python3-pip \
    build-essential \
    procps \
    && rm -rf /var/lib/apt/lists/*

# uv binary and docker CLI straight from their named stages.
COPY --from=uv /uv /usr/local/bin/uv
COPY --from=docker-cli /usr/local/bin/docker /usr/local/bin/docker

# pi is installed here as root: the runtime container runs as 'node' and
# cannot write /usr/local/lib/node_modules, and the --rm container would
# lose anything installed inside it anyway.
# NPM_CACHE_BUST invalidates ONLY this layer; the ARG must stay directly
# before this RUN — anywhere earlier it would also invalidate the apt/uv
# chain and slow down every rebuild.
ARG PI_VERSION=latest
ARG NPM_CACHE_BUST=0
RUN npm install -g @earendil-works/pi-coding-agent@${PI_VERSION}

# Pre-create the pi state layout. The pi-agent-state volume is mounted at
# /home/node/.pi by pid.sh; settings.json/models.json are written into it
# at runtime, so the image itself ships no model configuration.
RUN mkdir -p /home/node/.pi/agent/extensions /home/node/.pi/agent/skills \
    && chown -R node:node /home/node

USER node
WORKDIR /workspace

ENTRYPOINT ["pi"]
