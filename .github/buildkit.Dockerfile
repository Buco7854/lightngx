FROM golang:1.27.5-alpine3.24 AS toolchain
ENV GOTOOLCHAIN=local GOFLAGS=-mod=mod
RUN apk upgrade --no-cache

# Keep BuildKit's built-in Dockerfile frontend on the patched Go toolchain.
FROM toolchain AS buildkit
ADD --checksum=sha256:7912de3a25c79658ce09e48fdc54da27b46d4c118b7d1290b90c0b2e6b932c45 \
    https://codeload.github.com/moby/buildkit/tar.gz/refs/tags/v0.35.2 /tmp/buildkit.tgz
WORKDIR /src/buildkit
RUN tar -xzf /tmp/buildkit.tgz --strip-components=1 \
    && go get github.com/containerd/containerd/v2@v2.4.4 github.com/moby/go-archive@v0.3.0 \
        golang.org/x/net@v0.64.0 golang.org/x/crypto@v0.61.0 \
        go.opentelemetry.io/otel/exporters/otlp/otlpmetric/otlpmetricgrpc@v1.48.0 \
        go.opentelemetry.io/otel/exporters/otlp/otlpmetric/otlpmetrichttp@v1.48.0 \
        go.opentelemetry.io/otel/exporters/otlp/otlptrace/otlptracegrpc@v1.48.0 \
        go.opentelemetry.io/otel/exporters/otlp/otlptrace/otlptracehttp@v1.48.0 \
    && CGO_ENABLED=0 go build -trimpath -tags 'osusergo netgo static_build seccomp grpcnotrace' \
        -ldflags '-X github.com/moby/buildkit/version.Version=v0.35.2 -X github.com/moby/buildkit/version.Revision=44bd8481ac316b532d5514834d7796cfcd1f4ec6' \
        -o /out/ ./cmd/buildkitd ./cmd/buildctl

FROM toolchain AS runc
RUN apk add --no-cache build-base pkgconf libseccomp-dev libseccomp-static
ADD --checksum=sha256:16e797f1f03e17847156f897a5818aed80a68d567480e96350ab7e696af84ad8 \
    https://codeload.github.com/opencontainers/runc/tar.gz/refs/tags/v1.6.1 /tmp/runc.tgz
WORKDIR /src/runc
RUN tar -xzf /tmp/runc.tgz --strip-components=1 \
    && go get golang.org/x/net@v0.64.0 \
    && CGO_ENABLED=1 go build -trimpath -tags 'apparmor seccomp netgo cgo static_build osusergo' \
        -ldflags '-extldflags -static' -o /out/buildkit-runc .

FROM moby/buildkit:v0.35.2@sha256:806a47f64ca083ba5729962932a9a5221cce2caf09948e20e671161835091f0c
RUN apk upgrade --no-cache
COPY --from=buildkit /out/ /usr/bin/
COPY --from=runc /out/buildkit-runc /usr/bin/buildkit-runc
RUN buildkitd --version && buildkit-runc --version
