# Multi-stage Pure-K KBoot production image (~10 MB final runtime, non-root UID 65532)
# Build from a KBoot service directory containing main.k, k.kcl, and k.lock:
#   docker build -f deploy/Dockerfile -t my-kboot-service:1.2.0 .

FROM debian:bookworm-slim AS builder
RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates clang lld curl git libsqlite3-dev \
    && rm -rf /var/lib/apt/lists/*

# Install klang toolchain (override K_VERSION or COPY pre-built k binary in air-gapped CI)
ARG K_BIN_URL=""
WORKDIR /src
COPY . .
RUN k build main.k --locked --offline -O3 --lto -o /out/app

FROM gcr.io/distroless/cc-debian12:nonroot
COPY --from=builder /usr/lib/*/libsqlite3.so.0 /usr/lib/
COPY --from=builder /out/app /app
ENV HOST=0.0.0.0 \
    PORT=8000 \
    KBOOT_KEEPALIVE_ENABLED=true \
    KBOOT_KEEPALIVE_TIMEOUT_MS=15000 \
    KBOOT_KEEPALIVE_MAX_REQUESTS=1000
EXPOSE 8000
USER 65532:65532
ENTRYPOINT ["/app"]
