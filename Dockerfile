# =============================================================================
# Multi-stage Dockerfile for Staff Matching SaaS Framework (Headless BFF + UI)
# Deployed via Azure Container Apps (`azd up` / `remoteBuild: true`)
# =============================================================================
FROM rust:bookworm AS builder

WORKDIR /workspace
COPY Cargo.toml Cargo.lock ./
COPY crates ./crates
COPY contracts ./contracts

RUN cargo build --release --bin staff-matching-api-bff

FROM debian:bookworm-slim AS runtime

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
