---
name: docker
description: Docker image best practices: layer ordering and cache efficiency, version pinning via build args, multi-stage builds, non-root runtime, slim bases.
---

# Docker Images

Rules:

1. Order layers by change frequency: OS packages → runtime/tool copies → dependency installs → app code. Place volatile or cache-busting ARGs immediately before the layer they must invalidate.
2. Pin versions via build args (`NODE_IMAGE`, tool versions) with sensible defaults; never leave `latest` unpinned in reproducible builds.
3. Use multi-stage builds (`COPY --from`) to ship only artifacts, never build toolchains.
4. Slim bases (`-slim`); combine apt installs into one RUN and `rm -rf /var/lib/apt/lists/*` afterwards; use `--no-install-recommends`.
5. Run as a non-root user (`USER`); create and chown state directories before switching.
6. Use exec-form `ENTRYPOINT`; document required env/config in comments.
7. Keep the build context small: never COPY entire repositories when a subdirectory suffices.