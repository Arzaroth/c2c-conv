# Stack

| Layer | What | Pinned in |
|---|---|---|
| Server | Zig 0.17.1, one binary (`c2c`) linked against libc | `mise.toml`, `zig/build.zig.zon` (`minimum_zig_version`) |
| Terminal emulator (server) | libghostty-vt, ghostty's VT core, tag `vt-1.0.1` | `zig/build.zig.zon`, by hash |
| Ledger store | SQLite 3.54.0 amalgamation, compiled in | `zig/build.zig.zon`, by hash; flags in `zig/build.zig` |
| TLS (bigtop uplink) | `std.crypto.tls.Client`, system CA bundle | the zig version |
| Client language | TypeScript (ESM) | `package.json`, `tsconfig.web.json` |
| Client bundle | vite, bundling `web/` with xterm.js into `dist/web` | `vite.config.ts` |
| Terminal emulator (browser) | `@xterm/xterm` 5.5.0, exact pin | `package.json` |
| Dev runtime | Node 24 (vite, tsc, the conformance suite); `>=20` declared | `mise.toml`, `package.json` `engines` |
| Package manager | pnpm 11 (`packageManager` field) | `package.json`, `mise.toml` |
| Task runner | mise | `mise.toml` |
| Host-side tools | `claude`; optionally `cloudflared` | README "Requirements" |
| Tests | `zig build test`; `node:test` over the compiled `dist/test` | `zig/build.zig`, `mise.toml` `test` |

## One binary, nothing to install

Why: [decisions.md](decisions.md#0019-one-binary-nothing-to-install), which
superseded 0007's "no runtime dependencies". What it means in practice:

- libghostty-vt and SQLite are fetched by `zig build` from URLs pinned by hash
  in `build.zig.zon` and compiled in; nothing is fetched or loaded at runtime.
  A new compiled-in library is a decision for `decisions.md`.
- The websocket framing (both ends) and HTTP are hand-written
  ([architecture/protocol.md](architecture/protocol.md)); TLS is std's.
- `web/` is bundled by vite into `dist/web`, and `zig/build.zig` embeds every
  file there through a generated `@embedFile` table (vite hashes asset names,
  so the table is built from whatever the directory holds). A bozo's browser
  loads nothing from a CDN, and the bigtop is the same binary with nothing
  beside it ([operations.md](operations.md#deploying-a-bigtop)).
- The version is `package.json`'s, read by `build.zig` into `build_options`, so
  there is one version for the whole checkout.
- node and pnpm are dev tools only: they build `web/` and run the conformance
  suite. Every entry in `package.json` is a `devDependency`.
- `cloudflared` is a binary c2c resolves, not a dependency it installs
  ([architecture/transports.md](architecture/transports.md#a-cloudflared-tunnel)).

## Two TypeScript builds

`tsconfig.json` compiles `test/` (the conformance suite and its fake claude) to
`dist/test`. `tsconfig.web.json` type-checks `web/` for the browser.
`types/protocol.d.ts` is shared by both and has no imports or exports, so every
wire type is ambient and the web client uses it without a module loader; the
Zig server mirrors it by hand. There is no linter: `pnpm check` (both builds,
`--noEmit`) plus a debug `zig build` is the lint step (`mise run check`).

## Layout

```
zig/            the server: build.zig, build.zig.zon, src/*.zig (unit tests inside)
zig/zig-out/    the built binary (gitignored, as are .zig-cache/ and zig-pkg/)
web/            the bozo client (index.html, client.ts, circus.ts, lane.ts)
types/          protocol.d.ts, the wire
test/           the conformance suite, its harness and fake claude
dist/           vite's web/ bundle and the compiled suite (gitignored)
deploy/         systemd unit, Caddy and nginx configs for a bigtop
docker/         the container entrypoint
```

## Sources

- `mise.toml`, `package.json`, `tsconfig.json`, `tsconfig.web.json`, `vite.config.ts`
- `zig/build.zig`, `zig/build.zig.zon`, `zig/src/version.zig`, `zig/src/web.zig`
- `types/protocol.d.ts`, `.gitignore`
