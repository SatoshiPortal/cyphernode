# barkd: the bark wallet daemon, built from the scuttle fork at a pinned commit.
#
# The wallet lives in /barkd/data. The bearer token the proxy uses is copied
# to /barkd/token/auth_token so the proxy only needs that subdirectory.

FROM rust:1-bookworm AS builder

ARG SCUTTLE_REPO=https://github.com/SatoshiPortal/scuttle.git
ARG SCUTTLE_1_0_0_COMMIT=6951fb2b54a42ec53a7a146a435c41c224b4bcd8
ARG SCUTTLE_COMMIT=${SCUTTLE_1_0_0_COMMIT}

RUN apt-get update \
 && apt-get install -y --no-install-recommends git clang pkg-config libssl-dev protobuf-compiler \
 && rm -rf /var/lib/apt/lists/*

WORKDIR /src
RUN git init . \
 && git fetch --depth=1 "${SCUTTLE_REPO}" "${SCUTTLE_COMMIT}" \
 && git checkout --detach FETCH_HEAD

# No web UI and no swagger UI: the proxy is the only client.
# Scuttle's published binaries use the Bark crate version plus the release tag.
RUN if [ "$(git rev-parse HEAD)" = "$SCUTTLE_1_0_0_COMMIT" ]; then export BARK_VERSION=0.9.0-scuttle.1.0.0; fi \
 && cargo build --release --locked -p bark-cli --bin barkd --bin bark --bin bark-cli \
      --no-default-features --features tls-webpki-roots,sqlite-bundled

FROM debian:bookworm-slim

RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl jq sqlite3 \
 && rm -rf /var/lib/apt/lists/*

COPY --from=builder /src/target/release/barkd /src/target/release/bark /src/target/release/bark-cli /usr/local/bin/
COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

VOLUME ["/barkd"]
EXPOSE 3000

ENTRYPOINT ["/entrypoint.sh"]
