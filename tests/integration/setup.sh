#!/usr/bin/env bash
# Build the fixture image and start the app container the integration suite
# binds to. Safe to re-run: the container is replaced if it already exists.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fixture="$here/fixture"
image="${RIFT_IT_IMAGE:-rift-it-img}"
container="${RIFT_IT_CONTAINER:-rift-it-app}"

go_image="${RIFT_IT_GO_IMAGE:-rift-it-go-img}"
go_container="${RIFT_IT_GO_CONTAINER:-rift-it-go-app}"
go_runtime_image="${RIFT_IT_GO_RUNTIME_IMAGE:-rift-it-go-runtime-img}"
go_runtime_container="${RIFT_IT_GO_RUNTIME_CONTAINER:-rift-it-go-runtime}"

rust_image="${RIFT_IT_RUST_IMAGE:-rift-it-rust-img}"
rust_container="${RIFT_IT_RUST_CONTAINER:-rift-it-rust-app}"

c_image="${RIFT_IT_C_IMAGE:-rift-it-c-img}"
c_container="${RIFT_IT_C_CONTAINER:-rift-it-c-app}"
c_musl_image="${RIFT_IT_C_MUSL_IMAGE:-rift-it-c-musl-img}"
c_musl_container="${RIFT_IT_C_MUSL_CONTAINER:-rift-it-c-musl}"

js_image="${RIFT_IT_JS_IMAGE:-rift-it-js-img}"
js_container="${RIFT_IT_JS_CONTAINER:-rift-it-js-app}"
js_volume="${RIFT_IT_JS_VOLUME:-rift-it-js-node-modules}"
ts_image="${RIFT_IT_TS_IMAGE:-rift-it-ts5-img}"
ts_container="${RIFT_IT_TS_CONTAINER:-rift-it-ts5-app}"
ts_volume="${RIFT_IT_TS_VOLUME:-rift-it-ts5-node-modules}"
pnpm_image="${RIFT_IT_PNPM_IMAGE:-rift-it-pnpm-img}"
pnpm_container="${RIFT_IT_PNPM_CONTAINER:-rift-it-pnpm-app}"
pnpm_root_volume="${RIFT_IT_PNPM_ROOT_VOLUME:-rift-it-pnpm-node-modules}"
pnpm_a_volume="${RIFT_IT_PNPM_A_VOLUME:-rift-it-pnpm-a-node-modules}"

py_musl_image="${RIFT_IT_PY_MUSL_IMAGE:-rift-it-py-musl-img}"
py_musl_container="${RIFT_IT_PY_MUSL_CONTAINER:-rift-it-py-musl}"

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

# The Go pair: a dev image with the toolchain and the module cache, and a
# runtime-only image with neither. The second exists to be refused.
docker build -q -t "$go_image" -f "$here/Dockerfile.go" "$here/gofixture" >/dev/null
docker build -q -t "$go_runtime_image" -f "$here/Dockerfile.go-runtime" "$here/gofixture" >/dev/null
docker rm -f "$go_container" "$go_runtime_container" >/dev/null 2>&1 || true

docker run -d --init --name "$go_container" \
  -v "$here/gofixture:/src" -w /src \
  "$go_image" sleep infinity >/dev/null

docker run -d --init --name "$go_runtime_container" \
  --entrypoint sleep "$go_runtime_image" infinity >/dev/null

echo "$go_container is up (image $go_image)"
echo "$go_runtime_container is up (image $go_runtime_image)"

# The Rust service. Same shape as the Go dev container: the dependency lives
# in the image's cargo registry and nowhere on the host, and the project is
# mounted at a destination of its own so the tooling container has to mount it
# a second time at the host path.
docker build -q -t "$rust_image" -f "$here/Dockerfile.rust" "$here/rustfixture" >/dev/null
docker rm -f "$rust_container" >/dev/null 2>&1 || true

docker run -d --init --name "$rust_container" \
  -v "$here/rustfixture:/src" -w /src \
  "$rust_image" sleep infinity >/dev/null

echo "$rust_container is up (image $rust_image)"

# The C pair, both **linux/amd64** on purpose: clangd publishes exactly one
# Linux asset and it is x86_64 glibc. On an arm64 host Docker emulates this,
# which is the same answer rift gives a developer on Apple Silicon.
#
# The glibc side bakes one header into the image and nothing else. A system
# header would not do: `/usr/include/stdio.h` exists on any Linux host, so the
# out-of-mount shim would never run there.
docker build -q --platform linux/amd64 -t "$c_image" \
  -f "$here/Dockerfile.c" "$here" >/dev/null
docker rm -f "$c_container" "$c_musl_container" >/dev/null 2>&1 || true

docker run -d --platform linux/amd64 --init --name "$c_container" \
  -v "$here/cfixture:/src" -w /src \
  "$c_image" sleep infinity >/dev/null

# The musl half exists to be refused, so it needs a compiler of its own.
docker build -q --platform linux/amd64 -t "$c_musl_image" \
  -f "$here/Dockerfile.c-musl" "$here" >/dev/null
docker run -d --platform linux/amd64 --init --name "$c_musl_container" \
  "$c_musl_image" sleep infinity >/dev/null

echo "$c_container is up (image $c_image, linux/amd64)"
echo "$c_musl_container is up (image $c_musl_image)"

# On an arm64 engine, an arm64 copy of the glibc fixture too: option A, LLVM's
# arm64 clangd in an arm64 container (RIFT-11). An x86_64 engine has no use
# for it, and may have no way to run it.
c_arm64_image="${RIFT_IT_C_ARM64_IMAGE:-rift-it-c-arm64-img}"
c_arm64_container="${RIFT_IT_C_ARM64_CONTAINER:-rift-it-c-arm64}"
if [ "$(docker version --format '{{.Server.Arch}}')" = arm64 ]; then
  docker build -q --platform linux/arm64 -t "$c_arm64_image" \
    -f "$here/Dockerfile.c" "$here" >/dev/null
  docker rm -f "$c_arm64_container" >/dev/null 2>&1 || true
  docker run -d --platform linux/arm64 --init --name "$c_arm64_container" \
    -v "$here/cfixture:/src" -w /src \
    "$c_arm64_image" sleep infinity >/dev/null
  echo "$c_arm64_container is up (image $c_arm64_image, linux/arm64)"
fi

# The JavaScript service, with `node_modules` on a **named volume** -- the
# shape the whole JS suite exists to test. Docker populates an empty named
# volume from the image's own content at that path, so the dependencies come
# from the image and the host never needs a `node_modules` at all.
#
# `--volumes-from` then brings that volume into the tooling container at the
# *app's* path (`/src/node_modules`), which is not under the project's host
# path, so the adapter has to mount it a second time. That second mount is
# what the suite asserts.
docker build -q -t "$js_image" -f "$here/Dockerfile.js" "$here/jsfixture" >/dev/null
docker rm -f "$js_container" >/dev/null 2>&1 || true
docker volume rm "$js_volume" >/dev/null 2>&1 || true
docker volume create "$js_volume" >/dev/null

docker run -d --init --name "$js_container" \
  -v "$here/jsfixture:/src" \
  -v "$js_volume:/src/node_modules" \
  -w /src \
  "$js_image" sleep infinity >/dev/null

echo "$js_container is up (image $js_image, node_modules on volume $js_volume)"

# The same shape on TypeScript 5, for `ts_ls`: the version rule sends a
# project older than 7 there, and the server must run the project's own
# TypeScript from the volume.
docker build -q -t "$ts_image" -f "$here/Dockerfile.ts" "$here/tsfixture" >/dev/null
docker rm -f "$ts_container" >/dev/null 2>&1 || true
docker volume rm "$ts_volume" >/dev/null 2>&1 || true
docker volume create "$ts_volume" >/dev/null

docker run -d --init --name "$ts_container" \
  -v "$here/tsfixture:/src" \
  -v "$ts_volume:/src/node_modules" \
  -w /src \
  "$ts_image" sleep infinity >/dev/null

echo "$ts_container is up (image $ts_image, node_modules on volume $ts_volume)"

# A pnpm workspace: the root's `node_modules` and the package's each on a
# volume of their own, the usual compose shape for a monorepo. The nested
# one is the point -- `packages/a`'s dependencies resolve only through it,
# so the server needs it at its host path too.
docker build -q -t "$pnpm_image" -f "$here/Dockerfile.pnpm" "$here/pnpmfixture" >/dev/null
docker rm -f "$pnpm_container" >/dev/null 2>&1 || true
for volume in "$pnpm_root_volume" "$pnpm_a_volume"; do
  docker volume rm "$volume" >/dev/null 2>&1 || true
  docker volume create "$volume" >/dev/null
done

docker run -d --init --name "$pnpm_container" \
  -v "$here/pnpmfixture:/src" \
  -v "$pnpm_root_volume:/src/node_modules" \
  -v "$pnpm_a_volume:/src/packages/a/node_modules" \
  -w /src \
  "$pnpm_image" sleep infinity >/dev/null

echo "$pnpm_container is up (image $pnpm_image, node_modules on volumes $pnpm_root_volume and $pnpm_a_volume)"

# A musl Python image without libstdc++, as `python:*-alpine` ships. rift's
# Node cannot run there, so the Node servers are refused, while `ty`, a
# static binary, attaches.
docker build -q -t "$py_musl_image" -f "$here/Dockerfile.py-musl" "$here" >/dev/null
docker rm -f "$py_musl_container" >/dev/null 2>&1 || true

docker run -d --init --name "$py_musl_container" \
  -v "$here/pymuslfixture:/app" -w /app \
  "$py_musl_image" sleep infinity >/dev/null

echo "$py_musl_container is up (image $py_musl_image)"
