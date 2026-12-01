# yugen-bundlerd (the Yugen bundling node) and b2verify (System B's node-proof verifier), for a
# testnet Yugen host (infra/testnet-seeds/nodes with a network's `yugen`; README "The Yugen hosts").
# Both are cloned at pinned commits inside the build and checked (AGENTS.md rule 5: nothing of their
# source is copied here); this file only says how. The image serves twice: the bundler host runs
# yugen-bundlerd from it, and every Yugen node takes /usr/local/bin/b2verify out of it (seedctl-yugen),
# so it is built on the node image's base (Ubuntu 22.04, glibc 2.35: ycash6 contrib/docker/ycashd).
#   docker build images/yugen-bundler          (CI: yugen-bundler-image.yml, which passes the commits)
# Sources (public, MIT): yugen-bundler (with its PINS siblings yugen-spec, yugen-falcon and
# yugen-proof-a, fetched by its scripts/deps.sh at the commits PINS names) and yugen-proof-b2, built
# with the features docs/b2verify.md names (a verifier built without them refuses the plan). recbench
# (yugen-proof-b2's example) is kept beside them: it writes the verifying plan (`vplan`, README).
FROM ubuntu:22.04@sha256:b000e69a50ff940390233025e7a337fb8469b509e2334fa4d018ac30f3e18cdb AS build
ARG BUNDLER_COMMIT=2863ccda7bb94454b63344475bd89f34c851ac4a
ARG PROOF_B2_COMMIT=3e7a5d061285f56ad5941264741248c4bd7f5325
ARG GIT_BASE=https://github.com/boyfromcave
# rustup-init 1.28.2, its published SHA-256; the toolchain the Yugen repositories pin (rust-toolchain.toml)
ARG RUSTUP_SHA256=20a06e644b0d9bd2fbdbfd52d42540bdde820ea7df86e92e533c073da0cdd43c
ARG RUST_TOOLCHAIN=1.98.1
RUN apt-get update -q && DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends \
      ca-certificates curl git build-essential pkg-config clang \
    && rm -rf /var/lib/apt/lists/*
RUN curl -fsSL --proto '=https' -o /tmp/rustup-init https://static.rust-lang.org/rustup/archive/1.28.2/x86_64-unknown-linux-gnu/rustup-init \
    && echo "$RUSTUP_SHA256  /tmp/rustup-init" | sha256sum -c - \
    && chmod 0755 /tmp/rustup-init && /tmp/rustup-init -y -q --profile minimal --default-toolchain "$RUST_TOOLCHAIN" && rm /tmp/rustup-init
ENV PATH=/root/.cargo/bin:$PATH
WORKDIR /src
# each checkout by full commit, then checked: a moved branch or tag cannot change what is built
RUN git clone -q "$GIT_BASE/yugen-bundler.git" yugen-bundler \
    && git -C yugen-bundler -c advice.detachedHead=false checkout -q --detach "$BUNDLER_COMMIT" \
    && test "$(git -C yugen-bundler rev-parse HEAD)" = "$BUNDLER_COMMIT" \
    && sh yugen-bundler/scripts/deps.sh \
    && while read -r repo _ rev; do case $repo in ''|'#'*) continue ;; esac; \
         test "$(git -C "$repo" rev-parse HEAD)" = "$rev" || { echo "$repo is not at $rev" >&2; exit 1; }; \
       done < yugen-bundler/PINS
RUN git clone -q "$GIT_BASE/yugen-proof-b2.git" yugen-proof-b2 \
    && git -C yugen-proof-b2 -c advice.detachedHead=false checkout -q --detach "$PROOF_B2_COMMIT" \
    && test "$(git -C yugen-proof-b2 rev-parse HEAD)" = "$PROOF_B2_COMMIT"
RUN cd yugen-proof-b2 && cargo build -q --release --locked --features cat1t,blake3 --bin b2verify --example recbench
RUN cd yugen-bundler && cargo build -q --release --locked --manifest-path crates/bundler-verify/Cargo.toml --bin yugen-bundlerd
RUN mkdir -p /out \
    && install -m 0755 yugen-proof-b2/target/release/b2verify yugen-proof-b2/target/release/examples/recbench /out/ \
    && install -m 0755 "$(find yugen-bundler/target yugen-bundler/crates/bundler-verify -path '*/release/yugen-bundlerd' -type f 2>/dev/null | head -n 1)" /out/yugen-bundlerd \
    && printf 'yugen-bundler %s\nyugen-proof-b2 %s\n' "$BUNDLER_COMMIT" "$PROOF_B2_COMMIT" > /out/SOURCES \
    && cat yugen-bundler/PINS >> /out/SOURCES

FROM ubuntu:22.04@sha256:b000e69a50ff940390233025e7a337fb8469b509e2334fa4d018ac30f3e18cdb
RUN useradd --system --uid 2010 --no-create-home --shell /usr/sbin/nologin bundler
COPY --from=build /out/yugen-bundlerd /out/b2verify /out/recbench /usr/local/bin/
COPY --from=build /out/SOURCES /usr/share/doc/yugen-bundler/SOURCES
COPY entrypoint.sh /usr/local/bin/yugen-bundler-entrypoint
USER 2010
ENTRYPOINT ["/usr/local/bin/yugen-bundler-entrypoint"]
CMD ["--help"]
