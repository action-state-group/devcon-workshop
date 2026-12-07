# syntax=docker/dockerfile:1.7
# Devcon 8 workshop participant image. Build one architecture natively per runner:
#   docker buildx build --platform linux/arm64 -t devcon-workshop:dev .
# Every input is pinned in versions.lock; see README.md "What is in the image". mesh-llm is the lab
# build and lexe-wallet is the settled-preimage branch build, each compiled here from its commit for each
# architecture; capsules are release assets; the capsulectl CLIs are built from the evidencebook commit (build/capsulectl.sh).

# Ubuntu 24.04 (glibc 2.39): the base every stage builds and the smoke tests run on. The release
# binaries downloaded into it (capsules) are checked by those tests, not by glibc
# version; moving to an older base needs that check again.
ARG BASE=ubuntu:24.04@sha256:fe81560990fae86dc4743202b2cb4d3df98d0bcf949173cecef15ce1127ef852

# --- per-stage pins: each source build copies only the pins it uses, so a bump of another pin (the deal
# plugin, say) leaves its layers cached. BuildKit compares the copied file's content, not versions.lock's.
FROM ${BASE} AS pins
COPY versions.lock /src/versions.lock
RUN mkdir /pins && cd /pins \
    && grep -E '^(RUST_TOOLCHAIN|JUST_VERSION)=' /src/versions.lock > toolchain.lock \
    && grep -E '^MESH_LLM_' /src/versions.lock > mesh.lock \
    && grep -E '^CAPSULES_(REPO|COMMIT|VERSION)=' /src/versions.lock > capsules.lock \
    && grep -E '^LEXE_' /src/versions.lock > lexe.lock \
    && grep -E '^GOOSE_' /src/versions.lock > goose.lock \
    && wc -l *.lock

# --- release assets, Go and Node: downloaded and sha256-checked ---------------------------
FROM ${BASE} AS fetch
ARG TARGETARCH
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl xz-utils unzip \
    && rm -rf /var/lib/apt/lists/*
COPY versions.lock /src/versions.lock
COPY build/fetch.sh /src/build/fetch.sh
RUN /src/build/fetch.sh "$TARGETARCH" /fetch && rm -rf /fetch/dl

# --- shared Rust and Node toolchain for the source builds -----------------------------------------
FROM ${BASE} AS toolchain
ARG TARGETARCH
RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates curl git cmake ninja-build pkg-config libssl-dev libdbus-1-dev python3 \
      build-essential jq patchelf xz-utils mold lld \
    && rm -rf /var/lib/apt/lists/*
COPY --from=pins /pins/toolchain.lock /src/versions.lock
COPY --from=fetch /fetch/opt/node /usr/local/node
ENV PATH=/root/.cargo/bin:/usr/local/node/bin:$PATH CARGO_NET_GIT_FETCH_WITH_CLI=true
RUN . /src/versions.lock \
    && curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal --default-toolchain "$RUST_TOOLCHAIN" \
    && cargo install --locked just --version "$JUST_VERSION"
# Each source build below ends its compile RUN by deleting its checkout, build tree and these per-user
# caches, so the layer it leaves holds only /out (the one path a later stage copies). The build trees are
# several GB per architecture; kept in the layers, they pushed image.yml's type=gha,mode=max cache past
# the repository's 10 GB Actions cache, its blobs were evicted and every main run recompiled (#110).
ENV DROP_BUILD_CACHES="/root/.cache /root/.npm /root/.local/share/pnpm /root/.cargo/git"

# --- mesh-llm lab build: host, CPU native runtimes ------------------------------------------------
FROM toolchain AS mesh
ARG TARGETARCH
COPY --from=pins /pins/mesh.lock /src/versions.lock
RUN . /src/versions.lock && git clone --filter=blob:none "$MESH_LLM_REPO" /build/mesh-llm \
    && git -C /build/mesh-llm checkout --detach "$MESH_LLM_SHA"
WORKDIR /build/mesh-llm
# mesh-llm's build requires sccache (.cargo/config.toml, the with-lld recipe); its own installer checks the archive
# against the release's published .sha256. Version as in mesh-llm's mesh/deploy/fly/Dockerfile.
RUN TARGETARCH="$TARGETARCH" SCCACHE_VERSION=0.16.0 scripts/install-sccache.sh \
    && npm install -g "$(node -p 'require("./mesh/crates/mesh-llm-ui/package.json").packageManager')"
# No MESH_LLM_POSTHOG_KEY: the build carries no analytics key (design section 6).
# The same recipes as .github/workflows/mesh-llm-lab-release.yml, which publishes the native tarballs:
# `just release-build` (`release-build-aarch64` on arm64), then `just release-bundle`. The image takes
# mesh-bundle/'s host and native runtimes from that tarball.
RUN --mount=type=cache,id=devcon-cargo-registry-${TARGETARCH},target=/root/.cargo/registry,sharing=locked \
    . /src/versions.lock \
    && case "$TARGETARCH" in amd64) recipe=release-build triple=x86_64-unknown-linux-gnu;; arm64) recipe=release-build-aarch64 triple=aarch64-unknown-linux-gnu;; esac \
    && just "$recipe" \
    && just release-bundle "v$MESH_LLM_VERSION" /bundle \
    && (cd /bundle && sha256sum -c "mesh-llm-$triple.tar.gz.sha256") \
    && mkdir -p /x /out/bin && tar -xzf "/bundle/mesh-llm-$triple.tar.gz" -C /x \
    && cp -a /x/mesh-bundle/mesh-llm /x/mesh-bundle/native-runtimes /out/bin/ \
    && /out/bin/mesh-llm --version | tee /out/version \
    && cd / && rm -rf /build/mesh-llm /bundle /x $DROP_BUILD_CACHES

# --- s08's liar plugin: the pinned capsules plus selective-log.patch -----------------------------------
FROM toolchain AS redteam
ARG TARGETARCH
COPY demos/s08-liar/redteam/selective-log.patch /src/selective-log.patch
COPY --from=fetch /fetch/opt/mesh/plugins/ /release/
COPY --from=pins /pins/capsules.lock /src/versions.lock
RUN . /src/versions.lock && git clone --filter=blob:none "$CAPSULES_REPO" /build/capsules \
    && git -C /build/capsules checkout --detach "$CAPSULES_COMMIT" && git -C /build/capsules apply /src/selective-log.patch
WORKDIR /build/capsules/crates/evidence-plugin
RUN --mount=type=cache,id=devcon-cargo-registry-${TARGETARCH},target=/root/.cargo/registry,sharing=locked \
    . /src/versions.lock \
    && case "$TARGETARCH" in amd64) triple=x86_64-unknown-linux-gnu;; arm64) triple=aarch64-unknown-linux-gnu;; esac \
    && cargo build --locked --release --bin capsules \
    && mkdir /pkg && tar -xzf "/release/capsules-$CAPSULES_VERSION-$triple.tar.gz" -C /pkg \
    && cp target/release/capsules /pkg/capsules/capsules && chmod 755 /pkg/capsules/capsules \
    && touch -r /pkg/capsules/plugin.toml /pkg/capsules/capsules \
    && [ "$(/pkg/capsules/capsules --print-package-manifest | jq -S .)" = "$(jq -S . /pkg/capsules/plugin-manifest.json)" ] \
    && mkdir -p /out \
    && (cd /pkg && tar --sort=name --format=ustar --owner=0 --group=0 --numeric-owner -cf - capsules) \
       | gzip -n -9 > "/out/capsules-$CAPSULES_VERSION-selective-log-$triple.tar.gz" \
    && cd / && rm -rf /build/capsules /pkg $DROP_BUILD_CACHES

# --- lexe-wallet plugin (mesh-llm paid inference only; `--pay lexe` uses lexe-sidecar from fetch), built from the settled-preimage branch (Mesh-LLM/lexe-wallet-plugin#7) ----
FROM toolchain AS lexe
ARG TARGETARCH
COPY --from=pins /pins/lexe.lock /src/versions.lock
RUN . /src/versions.lock && git clone --filter=blob:none "$LEXE_REPO" /build/lexe \
    && git -C /build/lexe checkout --detach "$LEXE_COMMIT"
WORKDIR /build/lexe
RUN --mount=type=cache,id=devcon-cargo-registry-${TARGETARCH},target=/root/.cargo/registry,sharing=locked \
    cargo build --release --locked && python3 scripts/package.py \
    && mkdir -p /out && cp dist/lexe-wallet-v*.tar.gz /out/ \
    && cd / && rm -rf /build/lexe $DROP_BUILD_CACHES

# --- npm CLIs (claude, codex and their ACP adapters) ----------------------------------------------
FROM ${BASE} AS npm
COPY --from=fetch /fetch/opt/node /usr/local/node
ENV PATH=/usr/local/node/bin:$PATH
WORKDIR /opt/devcon8/npm
COPY package.json package-lock.json ./
RUN npm ci --omit=dev --no-audit --no-fund && npm cache clean --force

# --- Go programs: the SDK example, vendored so it builds offline ----------------------------------
FROM ${BASE} AS gobuild
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates git jq && rm -rf /var/lib/apt/lists/*
COPY --from=fetch /fetch/opt/go /usr/local/go
ENV PATH=/usr/local/go/bin:$PATH CGO_ENABLED=0 GOFLAGS=-trimpath GOTOOLCHAIN=local
COPY examples/ /src/examples/
RUN cd /src/examples/go-seal && go mod download && go mod vendor && go build -mod=vendor -o /out/go-seal .
# s08 step 8's reconcile tool (demos/s08-liar/reconcile).
COPY demos/s08-liar/reconcile/ /src/reconcile/
RUN cd /src/reconcile && go build -o /out/reconcile-asked .
# The rules checker the deal profile pins on a buying run (trade.sh): `capsule-engine guard check`, built at the pinned commit.
COPY versions.lock /src/versions.lock
RUN . /src/versions.lock && GOBIN=/out GOFLAGS=-trimpath go install "github.com/action-state-group/capsule-engine/go/cmd/capsule-engine@$CAPSULE_ENGINE_COMMIT"

# capsulectl and its plugins, from the evidencebook commit versions.lock pins.
COPY build/capsulectl.sh /src/build/capsulectl.sh
RUN /src/build/capsulectl.sh /out/capsulectl

# --- goose: the pinned release commit plus patches/ (see versions.lock) -----------------------------
# The release build (`cargo build --release -p goose-cli --bin goose`, as goose's build-cli-linux workflow)
# with the patches applied. goose's rust-toolchain.toml makes rustup fetch the toolchain it asks for.
FROM toolchain AS goose
ARG TARGETARCH
RUN apt-get update && apt-get install -y --no-install-recommends clang libclang-dev libxcb1-dev \
    && rm -rf /var/lib/apt/lists/*
COPY patches/ /src/patches/
COPY --from=pins /pins/goose.lock /src/versions.lock
RUN . /src/versions.lock && git clone --filter=blob:none "$GOOSE_REPO" /build/goose \
    && git -C /build/goose checkout --detach "$GOOSE_SHA" \
    && for p in /src/patches/goose-*.patch; do git -C /build/goose apply "$p"; done
WORKDIR /build/goose
RUN --mount=type=cache,id=devcon-cargo-registry-${TARGETARCH},target=/root/.cargo/registry,sharing=locked \
    cargo build --release --locked -p goose-cli --bin goose \
    && mkdir -p /out && install -m 0755 target/release/goose /out/goose \
    && /out/goose --version \
    && cd / && rm -rf /build/goose $DROP_BUILD_CACHES

# --- the participant image ------------------------------------------------------------------------
FROM ${BASE}
ARG TARGETARCH
ARG BUILD_REVISION=unknown
RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates libgomp1 libdbus-1-3 bash curl jq openssl iproute2 procps python3 git tini less xxd \
    && rm -rf /var/lib/apt/lists/* \
    && (userdel -r ubuntu 2>/dev/null || true) \
    && useradd --create-home --uid 1000 --shell /bin/bash participant
ENV D=/opt/devcon8
COPY --from=fetch /fetch/opt/bin/ $D/bin/
COPY --from=goose /out/goose $D/bin/goose
COPY --from=fetch /fetch/opt/node/ $D/node/
COPY --from=fetch /fetch/opt/go/ $D/go/
COPY --from=fetch /fetch/opt/mesh/plugins/ $D/mesh/plugins/
COPY --from=lexe /out/ $D/mesh/plugins/
COPY --from=mesh /out/bin/ $D/mesh/bin/
COPY --from=fetch /fetch/opt/mesh/capsules.version $D/mesh/capsules.version
COPY --from=redteam /out/ $D/s08/dist/
COPY --from=gobuild /out/reconcile-asked $D/s08/bin-tools/reconcile-asked
COPY --from=npm /opt/devcon8/npm/ $D/npm/
COPY --from=gobuild /src/examples/go-seal/ $D/examples/go-seal/
COPY --from=gobuild /out/go-seal $D/bin/go-seal
COPY --from=gobuild /out/capsule-engine $D/bin/capsule-engine
COPY --from=gobuild /out/capsulectl/bin/ $D/bin/
COPY --from=gobuild /out/capsulectl/agent/ $D/agent/
COPY --from=gobuild /out/capsulectl/plugin-assets/ $D/plugin-assets/
COPY versions.lock $D/versions.lock
COPY bin/ $D/bin/
COPY lib/ $D/lib/
COPY demos/ $D/demos/
COPY agent/bin/ $D/agent/bin/
COPY agent/recipes/ $D/agent/recipes/
COPY agent/fixtures/sticker.png $D/agent/fixtures/sticker.png
COPY agent/fixtures/admission/ $D/agent/fixtures/admission/
COPY README.md $D/README.md
COPY tests/goose-approve/ $D/tests/goose-approve/
COPY tests/goose-cancel/ $D/tests/goose-cancel/
COPY tests/fixtures/ $D/tests/fixtures/
COPY tests/smoke.sh tests/console-relay-serve.sh tests/goose-approve.sh tests/goose-cancel.sh tests/sim-payment.sh tests/sim-buyer.sh tests/sim-lightning.sh tests/fake_sidecar.py tests/test_wallet.sh tests/s08-ci.sh tests/mbx-net.sh tests/recipe-prompt.sh $D/tests/
# claude: the Claude Code CLI that claude-agent-acp's SDK bundles, so it ships once (package.json).
RUN case "$TARGETARCH" in amd64) a=x64;; arm64) a=arm64;; esac \
    && ln -s "$D/npm/node_modules/@anthropic-ai/claude-agent-sdk-linux-$a/claude" $D/bin/claude
# s08's dist/ holds the capsules release archive beside the liar's patched one.
RUN ln -s "$(ls $D/mesh/plugins/capsules-*-unknown-linux-gnu.tar.gz)" $D/s08/dist/
RUN chmod -R a+rX $D \
    && { echo "build_revision=$BUILD_REVISION"; echo "arch=$TARGETARCH"; \
         echo "mesh_llm=$($D/mesh/bin/mesh-llm --version)"; \
         echo "capsules=$(cat $D/mesh/capsules.version)"; \
         echo; cat $D/versions.lock; echo; \
         cd $D && find . -type f ! -path './npm/*' ! -path './node/*' ! -path './go/*' ! -name MANIFEST -print0 | sort -z | xargs -0 sha256sum; \
       } > $D/MANIFEST
ARG MESH_LLM_SHA
ARG CAPSULES_COMMIT
ARG CAPSULES_VERSION
ARG LEXE_VERSION
ARG LEXE_COMMIT
LABEL org.opencontainers.image.source=https://github.com/action-state-group/devcon-workshop \
      org.opencontainers.image.revision=$BUILD_REVISION \
      org.opencontainers.image.description="Devcon 8 workshop participant image" \
      dev.actionstate.mesh-llm=$MESH_LLM_SHA \
      dev.actionstate.capsules="$CAPSULES_VERSION $CAPSULES_COMMIT" \
      dev.actionstate.lexe-wallet="$LEXE_VERSION $LEXE_COMMIT"
ENV PATH=$D/bin:$D/agent/bin:$D/mesh/bin:$D/npm/node_modules/.bin:$D/node/bin:$D/go/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    DO_NOT_TRACK=1 GOTOOLCHAIN=local
USER participant
WORKDIR /home/participant
VOLUME /home/participant
EXPOSE 3132 8080 9611-9614 9621-9624
ENTRYPOINT ["/usr/bin/tini", "--", "/opt/devcon8/bin/devcon8-entry"]
CMD ["bash", "-l"]
