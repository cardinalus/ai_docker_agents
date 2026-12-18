# Pin for reproducible builds: --build-arg CLAUDE_CODE_VERSION=<ver> --build-arg NODE_IMAGE=node:22-slim
ARG NODE_IMAGE=node:22-slim
FROM ${NODE_IMAGE}

# System tools needed by Claude Code and agent helper scripts.
# --no-install-recommends keeps the image lean; apt lists removed after install.
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      git \
      ripgrep \
      python3 \
      ca-certificates \
      curl \
      procps \
 && rm -rf /var/lib/apt/lists/*

# Claude config dir must be owned by the non-root user before switching.
RUN mkdir -p /home/node/.claude && chown -R node:node /home/node

# Placed BEFORE the npm install so that updating the CLI only invalidates
# the npm layer (and everything below), never the apt/chown layers.
ARG CLAUDE_CODE_VERSION=latest
ARG NPM_CACHE_BUST=0
RUN npm install -g @anthropic-ai/claude-code@${CLAUDE_CODE_VERSION}

USER node
WORKDIR /workspace
ENV CLAUDE_CONFIG_DIR=/home/node/.claude

ENTRYPOINT ["claude"]
