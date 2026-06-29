FROM debian:bookworm-slim

ARG NYDUS_VERSION=2.4.4
ARG TARGETARCH=arm64

RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates curl unzip jq \
    && rm -rf /var/lib/apt/lists/*

RUN set -eux; \
    url="https://github.com/dragonflyoss/nydus/releases/download/v${NYDUS_VERSION}/nydus-static-${NYDUS_VERSION}-linux-${TARGETARCH}.zip"; \
    curl -fsSL -o /tmp/nydus.zip "$url"; \
    unzip /tmp/nydus.zip -d /tmp/nydus; \
    install -m 0755 /tmp/nydus/nydus-image     /usr/local/bin/; \
    install -m 0755 /tmp/nydus/nydusd          /usr/local/bin/; \
    install -m 0755 /tmp/nydus/nydusify        /usr/local/bin/; \
    install -m 0755 /tmp/nydus/nydusctl        /usr/local/bin/ || true; \
    install -m 0755 /tmp/nydus/nydus-overlayfs /usr/local/bin/ || true; \
    rm -rf /tmp/nydus /tmp/nydus.zip

COPY scripts/builder-entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod +x /usr/local/bin/entrypoint.sh

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
