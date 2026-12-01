# yugen-hostd, the Yugen mailbox / PIR host of lightwalletd-dd (yugen/hostd, docs yugen/docs/yugen-host.md),
# for a testnet Yugen host (infra/testnet-seeds/nodes with a network's `yugen.host`; README "The Yugen
# hosts"). The lightwalletd tree is cloned at one commit inside the build and checked (AGENTS.md
# rule 5); its yugen/scripts/deps.sh fetches the Yugen libraries at the commits yugen/PINS names. The
# clone keeps .git, so the binary publishes its true commit (yh_gettransparency, build.rs).
#   docker build images/yugen-hostd          (CI: yugen-hostd-image.yml, which passes the commit)
FROM ubuntu:22.04@sha256:b000e69a50ff940390233025e7a337fb8469b509e2334fa4d018ac30f3e18cdb AS build
ARG LWD_COMMIT=924230a950cc814653bb3d42bbd450b343672a7e
ARG GIT_BASE=https://github.com/boyfromcave
ARG RUSTUP_SHA256=20a06e644b0d9bd2fbdbfd52d42540bdde820ea7df86e92e533c073da0cdd43c
ARG RUST_TOOLCHAIN=1.98.1
RUN apt-get update -q && DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends \
      ca-certificates curl git build-essential pkg-config \
    && rm -rf /var/lib/apt/lists/*
RUN curl -fsSL --proto '=https' -o /tmp/rustup-init https://static.rust-lang.org/rustup/archive/1.28.2/x86_64-unknown-linux-gnu/rustup-init \
    && echo "$RUSTUP_SHA256  /tmp/rustup-init" | sha256sum -c - \
    && chmod 0755 /tmp/rustup-init && /tmp/rustup-init -y -q --profile minimal --default-toolchain "$RUST_TOOLCHAIN" && rm /tmp/rustup-init
ENV PATH=/root/.cargo/bin:$PATH
WORKDIR /src
RUN git clone -q "$GIT_BASE/lightwalletd.git" lightwalletd \
    && git -C lightwalletd -c advice.detachedHead=false checkout -q --detach "$LWD_COMMIT" \
    && test "$(git -C lightwalletd rev-parse HEAD)" = "$LWD_COMMIT" \
    && YUGEN_GIT_BASE="$GIT_BASE" sh lightwalletd/yugen/scripts/deps.sh
RUN cd lightwalletd/yugen && cargo build -q --release --locked -p yugen-hostd \
    && mkdir -p /out && install -m 0755 target/release/yugen-hostd /out/yugen-hostd \
    && { echo "lightwalletd $LWD_COMMIT"; grep -v '^#' PINS; } > /out/SOURCES

FROM ubuntu:22.04@sha256:b000e69a50ff940390233025e7a337fb8469b509e2334fa4d018ac30f3e18cdb
RUN useradd --system --uid 2011 --no-create-home --shell /usr/sbin/nologin yhost
COPY --from=build /out/yugen-hostd /usr/local/bin/yugen-hostd
COPY --from=build /out/SOURCES /usr/share/doc/yugen-hostd/SOURCES
COPY entrypoint.sh /usr/local/bin/yugen-hostd-entrypoint
USER 2011
EXPOSE 19501
ENTRYPOINT ["/usr/local/bin/yugen-hostd-entrypoint"]
