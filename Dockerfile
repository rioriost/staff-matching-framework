# =============================================================================
# Multi-stage Dockerfile for Staff Matching SaaS Framework (Headless BFF + UI)
# Deployed via Azure Container Apps (`azd up` / `remoteBuild: true`)
# =============================================================================
FROM rust:1.100.1-bookworm@sha256:ee8a3230f0354f37138a93947f3e75893448215e160623e125340aa2da114b1d AS builder

WORKDIR /workspace
COPY Cargo.toml Cargo.lock ./
COPY crates ./crates
COPY contracts ./contracts

RUN cargo build --locked --release --bin staff-matching-api-bff

FROM debian:bookworm-slim@sha256:8fc23199a66929a35c183c2592c022cd5a99f07fd512fc0e1b9cee4b7329fe2c AS runtime

RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates \
    curl \
    libssl3 \
    && rm -rf /var/lib/apt/lists/* \
    && groupadd -g 10001 appgroup \
    && useradd -u 10001 -g appgroup -m -s /usr/sbin/nologin appuser

WORKDIR /app

COPY --from=builder /workspace/target/release/staff-matching-api-bff /app/staff-matching-api-bff
COPY apps/web-portal/dist /app/apps/web-portal/dist
COPY contracts /app/contracts
COPY db /app/db

ENV PORT=8080
ENV WEB_PORTAL_DIR=/app/apps/web-portal/dist
ENV RUST_LOG=info

EXPOSE 8080
USER appuser

HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
  CMD curl -fsS http://127.0.0.1:8080/api/v1/health || exit 1

ENTRYPOINT ["/app/staff-matching-api-bff"]
