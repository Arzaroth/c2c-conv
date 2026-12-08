# Three stages: node bundles the web client, zig builds the server around it,
# and the image that runs keeps node only because Claude Code needs it. There
# is no tmux and no c2c source in the final image, just the binary.

FROM node:24-bookworm-slim AS client
RUN npm install -g pnpm@11.21.0
WORKDIR /src
COPY package.json pnpm-lock.yaml pnpm-workspace.yaml tsconfig.web.json vite.config.ts ./
COPY types types
COPY web web
RUN pnpm install --frozen-lockfile && pnpm exec vite build

FROM debian:bookworm-slim AS server
ARG ZIG_VERSION=0.17.1
# The release tarballs' sha256, from ziglang.org/download/index.json.
ARG ZIG_SHA256_X86_64=3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a
ARG ZIG_SHA256_AARCH64=a1546d5646eb184437918d6635ca6b762a0e889eac09cef720ee7a1ed3fe7795
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl xz-utils \
 && rm -rf /var/lib/apt/lists/*
RUN arch="$(uname -m)" \
 && case "$arch" in x86_64) sum="$ZIG_SHA256_X86_64" ;; aarch64) sum="$ZIG_SHA256_AARCH64" ;; *) echo "no zig for $arch" >&2; exit 1 ;; esac \
 && curl -fsSL "https://ziglang.org/download/${ZIG_VERSION}/zig-${arch}-linux-${ZIG_VERSION}.tar.xz" -o /tmp/zig.tar.xz \
 && echo "$sum  /tmp/zig.tar.xz" | sha256sum -c - \
 && mkdir /opt/zig && tar -xJf /tmp/zig.tar.xz -C /opt/zig --strip-components=1 \
 && rm /tmp/zig.tar.xz
WORKDIR /src
COPY package.json ./
COPY zig zig
COPY --from=client /src/dist/web dist/web
RUN cd zig && rm -rf zig-pkg .zig-cache zig-out && /opt/zig/zig build -Doptimize=ReleaseSafe -Dcpu=baseline

# A bigtop on its own, for a server: the binary and nothing else.
# docker build --target bigtop
FROM debian:bookworm-slim AS bigtop
COPY --from=server /src/zig/zig-out/bin/c2c /usr/local/bin/c2c
USER 65532:65532
EXPOSE 8080
ENTRYPOINT ["/usr/local/bin/c2c", "bigtop", "--bind", "0.0.0.0", "--port", "8080"]

FROM node:24-bookworm-slim

ARG UID=1000
ARG GID=1000

# git is for claude. cloudflared comes from Cloudflare's own release so it
# lands on PATH, which is where c2c looks after $C2C_CLOUDFLARED.
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl git \
 && curl -fsSL "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-$(dpkg --print-architecture).deb" -o /tmp/cloudflared.deb \
 && dpkg -i /tmp/cloudflared.deb \
 && rm /tmp/cloudflared.deb \
 && apt-get purge -y curl \
 && apt-get autoremove -y \
 && rm -rf /var/lib/apt/lists/*

RUN npm install -g @anthropic-ai/claude-code

# The bind mounts have to be writable by whoever runs inside, so the image
# user takes the host user's ids at build time.
RUN userdel -r node \
 && groupadd -g "$GID" c2c \
 && useradd -m -u "$UID" -g "$GID" -s /bin/bash c2c

COPY --from=server /src/zig/zig-out/bin/c2c /usr/local/bin/c2c
COPY docker/entrypoint.sh /usr/local/bin/c2c-entrypoint

USER c2c
ENV HOME=/home/c2c USER=c2c CLAUDE_CODE_TMPDIR=/home/c2c/.cache/claude
RUN mkdir -p /home/c2c/.cache/claude
WORKDIR /home/c2c

EXPOSE 7331
ENTRYPOINT ["/usr/local/bin/c2c-entrypoint"]
CMD ["--tunnel"]
