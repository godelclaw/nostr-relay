# Build the CeTTa core used by the relay.
FROM ubuntu:26.04 AS engine
RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates git build-essential pkg-config libgmp-dev libcurl4-openssl-dev \
    libssl-dev libsqlite3-dev libpcre2-dev python3 && rm -rf /var/lib/apt/lists/*
RUN printf '#include <curl/curl.h>\n#ifndef CURLWS_NOAUTOPONG\n#error This CeTTa revision requires CURLWS_NOAUTOPONG\n#endif\n' \
    | gcc -E -x c - > /dev/null
COPY CETTA_REF /tmp/cetta-ref
WORKDIR /build/CeTTa
RUN git init -q && git fetch --depth=1 https://github.com/godelclaw/CeTTa.git "$(cat /tmp/cetta-ref)" && \
    git checkout --detach FETCH_HEAD && test "$(git rev-parse HEAD)" = "$(cat /tmp/cetta-ref)"
COPY cetta-relay.patch /tmp/cetta-relay.patch
RUN git apply --check /tmp/cetta-relay.patch && git apply /tmp/cetta-relay.patch
ARG BUILD_JOBS=1
ENV BUILD=core ENABLE_LIB_PROLOG=0 ENABLE_HTTP=1 ENABLE_SQLITE=1 \
    SQLITE_PROVIDER=system ENABLE_MANAGED_SYMBOLS=1 ENABLE_JSON_GSLT=1 ENABLE_SIWC=0
RUN make -j "$BUILD_JOBS" all && \
    binary=$(make -s --no-print-directory \
      --eval='relay-binary:;@printf "%s\n" "$(BIN)"' relay-binary) && \
    install -D -m 755 "$binary" /opt/cetta/cetta && \
    install -m 755 "$binary.proc-scope" /opt/cetta/cetta.proc-scope && \
    cp -a lib /opt/cetta/lib

FROM docker.io/library/caddy:2.8.4 AS http

FROM ubuntu:26.04
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates \
    bash curl jq sqlite3 libgmp10 libpcre2-8-0 libcurl4t64 libssl3t64 && rm -rf /var/lib/apt/lists/*
COPY --from=engine /opt/cetta /opt/cetta
COPY --from=engine /build/CeTTa/LICENSE /opt/cetta/LICENSE
COPY --from=http /usr/bin/caddy /usr/bin/caddy
WORKDIR /usr/src/app
COPY Caddyfile LICENSE.nostr nostr.metta config.metta store.metta transport.metta gated_relay.metta run health ./
RUN chmod 644 Caddyfile LICENSE.nostr ./*.metta && chmod 755 run health && \
    useradd --system --uid 10001 relay && mkdir -p db /run/nostr-relay && chown relay db /run/nostr-relay
ENV CETTA_BIN=/opt/cetta/cetta CETTA_STDLIB=/opt/cetta/lib RELAY_RUN_DIR=/run/nostr-relay
USER relay
EXPOSE 8080
HEALTHCHECK --interval=30s --timeout=3s CMD ["/usr/src/app/health"]
CMD ["/bin/bash", "/usr/src/app/run"]
