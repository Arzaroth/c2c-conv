# Operations

## Build

Two compile steps, in order, because the binary embeds the client:
`pnpm run build` (tsc compiles the conformance suite to `dist/test`, vite
bundles `web/` to `dist/web`), then `zig build -Doptimize=ReleaseSafe` in
`zig/`, which embeds `dist/web` and writes `zig/zig-out/bin/c2c`. `dist/` and
`zig/zig-out/` are gitignored. Every mise task that runs the binary depends on
`build`.

| Task | What |
|---|---|
| `mise run deps` | `pnpm install` |
| `mise run build` | the client and the suite to `dist/`, then the binary around `dist/web` |
| `mise run check` | `pnpm check` (both TypeScript builds, no emit), then a debug `zig build` |
| `mise run test` | build, then `zig build test`, then `node --test dist/test/*.test.js` (the conformance suite) |
| `mise run install` / `uninstall` | build, then symlink `~/.local/bin/c2c` to `zig/zig-out/bin/c2c` / remove it |
| `mise run host` / `local` | share a session here, over a tunnel / loopback only |
| `mise run bigtop` | a bigtop on `127.0.0.1:8080` |
| `mise run zavatta` | join the running session as an MCP bozo on stdio |
| `mise run status` / `invite` / `stop` | `c2c ctl status`, `c2c invite`, `c2c stop` |
| `mise run docker:build` / `docker:host` | see [features/container.md](features/container.md) |
| `mise run docker:bigtop` | build the bigtop-only image and push it as `git.arzaroth.com/arzaroth/c2c-bigtop:<version>` |

`c2c version` prints `c2c-conv` and `package.json`'s version, read at build
time; there is no git revision in it any more.

zig 0.17 caches what `build.zig` itself computes, so the files it reads to
configure the build are declared to it: `package.json` (the version) and every
directory of `dist/web` (the embed table). A version bump or a rebuilt client
reaches the next bare `zig build`; without the declaration the binary kept the
old version. Without `dist/web` (never built, or deleted) the build embeds
nothing, and that binary answers every page with how to build the client.

## The gate

```bash
mise run check   # both TypeScript builds, and the server compiles
mise run test    # Zig unit tests, then the conformance suite against the binary
```

Nothing needs tmux any more. The suite needs node and a built binary; without
one every scenario skips ([architecture/testing.md](architecture/testing.md)).
`C2C_SERVER=<binary>` and `C2C_BIGTOP=<binary>` point it elsewhere.

## CI

`.github/workflows/ci.yml`, on every push and pull request (GitHub mirror):
`jdx/mise-action` installs node, pnpm and zig at the versions `mise.toml` pins,
then `mise run check` and `mise run test`. There is no coverage floor and no
release workflow.

## The container

`Dockerfile`, three stages: node bundles `web/`; a Debian stage fetches zig
0.17.1 by sha256 and builds the binary around the bundle for a baseline CPU (an image runs on other machines: a native build died with SIGILL on an Ivy Bridge Xeon); the final image is
node (Claude Code needs it) plus claude, git, cloudflared and the `c2c` binary,
with no tmux and no c2c source. Use: [features/container.md](features/container.md).
A fourth stage, `bigtop`, is only built with `--target bigtop`: see
[Deploying a bigtop](#deploying-a-bigtop).

## Repository and remotes

`origin` is the Forgejo repository; GitHub (`Arzaroth/c2c-conv`) is a push
mirror, and the one CI runs on. Work lands on `master` as layered
`[<branch>] type(scope): ...` commits.

## Releases

By hand, there is no release task. The version lives in `package.json` only,
and the binary takes it from there; `CHANGELOG.md` follows Keep a Changelog,
and the README's `c2c version` example quotes it. The project is pre-1.0 and
the versioning rule is written in the CHANGELOG header: **a minor bump marks a
change that breaks an existing checkout**, everything additive is a patch (see
[decisions.md](decisions.md#0013-pre-10-a-minor-means-a-checkout-breaks));
dropping attach and tmux is one
([decisions.md](decisions.md#0017-no-attach-the-host-is-the-whiteface)). A
release is a `[master] chore(release): x.y.z` commit whose body explains the
bump in prose, plus an annotated `vX.Y.Z` tag whose message, since 0.3.1, is
`c2c-conv x.y.z - <theme>`. The project's `release` skill walks it.

## Deploying a bigtop

The only piece meant to live on a server, and the same binary: build it
anywhere with `mise run build` (ReleaseSafe, linked against glibc only), copy
`zig/zig-out/bin/c2c` to `/usr/local/bin/c2c`, add a system user, and install
`deploy/c2c-bigtop.service`, which runs `c2c bigtop --port 8080 --bind
127.0.0.1` under systemd's sandboxing. No node, no checkout on the server. An
update is the same copy and `systemctl restart c2c-bigtop`. Run by hand,
`c2c bigtop` defaults to `0.0.0.0:8080`, or `$BIND` / `$PORT`.

Or as a container: the `bigtop` stage of the `Dockerfile` is `debian:bookworm-slim`
with the binary alone, running as 65532 and listening on `0.0.0.0:8080`; extra
arguments (`--rooms FILE`) append to `c2c bigtop`. `mise run docker:bigtop`
builds it and pushes it to `git.arzaroth.com/arzaroth/c2c-bigtop`, tagged with
`package.json`'s version. A mounted rooms file is owned by 65532 at mode 0600,
or the bigtop warns that others can read every room's key.

To serve only your own rooms, add `--rooms /etc/c2c-bigtop/rooms.json` to
`ExecStart`: a JSON object of room name to room key, owned by the `c2c` user
and created at mode 0600 (`deploy/README.md`). Adding a room or changing a key
means restarting the bigtop; hosts and bozos reconnect on their own.

TLS goes in front: `deploy/Caddyfile` and `deploy/nginx.conf` carry the two
things a proxy must get right for websockets (pass the upgrade, do not time out
idle connections), and `deploy/README.md` says which parts were tested against
a real proxy and lists what the host's `ringmaster.log` says when the uplink
cannot connect. `GET /healthz` answers `{"ok":true,"rooms":N}`. Protocol and
limits: [architecture/transports.md](architecture/transports.md#the-bigtop).

## Sources

- `package.json`, `mise.toml`, `.github/workflows/ci.yml`, `Dockerfile`
- `zig/build.zig` (`packageVersion`, `webModule`), `zig/src/main.zig` (`version`)
- `deploy/README.md`, `deploy/c2c-bigtop.service`, `deploy/Caddyfile`, `deploy/nginx.conf`
- `CHANGELOG.md` (header)
