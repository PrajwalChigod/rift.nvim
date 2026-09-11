# A dev image: the Go toolchain plus the module cache, and no source.
#
# The dependency is baked into the image's module cache on purpose. The host
# has only `go.sum` -- hashes, not code -- so an import that resolves proves
# the server is reading `/go/pkg/mod` inside the image rather than anything
# on the host.
FROM golang:1.25

WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download all
