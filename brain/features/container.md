# In a container

```sh
cd ~/my-project
C2C_UID=$(id -u) C2C_GID=$(id -g) docker compose -f ~/repos/c2c-conv/compose.yaml up
```

Compose builds the image on the first `up`, passing `C2C_UID` / `C2C_GID` so the
image user takes your ids and can write the bind mounts. From the c2c-conv
checkout, `mise run docker:build` rebuilds it and `mise run docker:host` runs
the compose command for the current directory.

## The image

Three stages (`Dockerfile`):

1. **client** (`node:24-bookworm-slim`): pnpm and vite bundle `web/`.
2. **server** (`debian:bookworm-slim`): the pinned zig release, checked against
   its sha256, builds `zig/` with `ReleaseSafe` around that bundle.
3. **runtime** (`node:24-bookworm-slim`): git, cloudflared from Cloudflare's own
   release, Claude Code from npm, and the `c2c` binary. node stays only because
   Claude Code needs it.

No tmux and no c2c source in the final image, just the binary
([../decisions.md](../decisions.md#0019-one-binary-nothing-to-install)). The
`bigtop` stage, built only with `--target bigtop`, is a server-side image with
no claude in it ([../operations.md](../operations.md#deploying-a-bigtop)).

## Running

It runs one headless session for the directory compose was started from, over a
tunnel by default, and prints the links, the whiteface one included, in its
log. `c2c host` returns once the session is up, so the entrypoint follows
`ringmaster.log` until the server exits, and traps TERM and INT into `c2c stop`
so bozos get a `bye` rather than a vanished session (`stop_grace_period: 15s`).

What `compose.yaml` brings in:

- **The login.** `~/.claude` and `~/.claude.json` are bind-mounted. On macOS the
  login is in the Keychain, so log in once from inside instead:
  `docker compose run --rm --entrypoint claude c2c`. `ANTHROPIC_API_KEY` also
  works; the entrypoint refuses to start with neither.
- **The project**, mounted at the same path it has on the host, so the transcript
  and claude's recorded workspace trust carry over.
- **The port**, published on `127.0.0.1:7331` only. Inside, c2c binds every
  interface (`--bind 0.0.0.0`); the published port is the boundary.

`C2C_ARGS` replaces the default `--tunnel` (`"--tunnel --yolo"`,
`--bigtop wss://...`). There is no terminal to attach to: the host drives the
session from the whiteface link, and `docker compose exec c2c c2c ctl status`
(or `c2c invite`, `c2c say`) for the rest. If claude asks whether to trust the
folder, answer it from the whiteface link: the keypad works for the whiteface
in either mode ([keypad.md](keypad.md)).

In yolo a bozo runs commands as the container user over the mounted paths,
rather than as you over everything.

## Sources

- `Dockerfile`, `compose.yaml`, `docker/entrypoint.sh`, `mise.toml` (`docker:*`)
