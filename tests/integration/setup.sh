#!/usr/bin/env bash
# Build the fixture image and start the app container the integration suite
# binds to. Safe to re-run: the container is replaced if it already exists.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fixture="$here/fixture"
image="${RIFT_IT_IMAGE:-rift-it-img}"
container="${RIFT_IT_CONTAINER:-rift-it-app}"

docker build -q -t "$image" -f "$here/Dockerfile" "$here" >/dev/null
docker rm -f "$container" >/dev/null 2>&1 || true

# The project is mounted at a destination of its own (`/app`), not at its host
# path: that is what a real compose service looks like, and it exercises the
# residual-hole case where the tooling container can see the project twice.
# `--init`: `sleep` as PID 1 ignores SIGTERM, so without a real init every
# `docker restart` in the suite would wait out the full 10s stop timeout.
docker run -d --init --name "$container" \
  -v "$fixture:/app" -w /app \
  "$image" sleep infinity >/dev/null

echo "$container is up (image $image)"
