# Testing

Two layers: Zig unit tests beside the code, and a black-box conformance suite
that drives the built binary from outside. `mise run test` runs both, after
`mise run build` ([../operations.md](../operations.md#build)). There is no
coverage floor.

## Unit tests

`test` blocks at the bottom of each file in `zig/src/`, gathered by the `test`
block in `zig/src/main.zig` and run with `zig build test`. They cover what pure
logic can reach:

| File | Covers |
|---|---|
| `screen.zig` | `classify`, `readPromptBox`, the dim suggestion, the NBSP cursor, echoes above the box, the mirror replayed into a second terminal, scrollback |
| `keys.zig` | encodings under cursor-key application mode and the kitty protocol, every allowed key encodes |
| `policy.zig` | the gallery and yolo, trust and its precedence, text and key gates, control characters stripped, caps in UTF-16 units, restore |
| `outbox.zig` | ordering, retry with reasons, a held head staying cancellable and quiet, cancel and bump around the head going in, failure, the cap |
| `ws.zig` | the accept key, framing in pieces, fragments with a ping between, masking both ways, the frame cap |
| `lane.zig`, `ledger.zig`, `snapshot.zig`, `transcript.zig` | the lane's caps and restore, ledger rows filtered and capped, a snapshot round trip (and an old one without `claude`), transcript records kept or dropped and the project slug |
| `bigtop.zig`, `uplink.zig`, `tunnel.zig`, `zavatta.zig`, `server.zig` | room names and tokens, bigtop URLs, the cloudflared banner, agent-facing text and links, the query token |

The screen fixtures build a real `vt.Terminal` and feed it rows, so a state
test reads cells the way the server does.

## The conformance suite

`test/conformance.test.ts` is the server's contract seen from outside: it
imports nothing from the implementation and drives a session through the CLI
(`host`, `ctl`, `say`, `restart`, `stop`, `log`, `zavatta`), the websocket and
the state dir. Its 37 scenarios cover the gate, the dialog and draft guards, literal
text, the lane, the frame cap, the roster, the client's cache headers, the
transcript, scrollback, rotate, through mode, the ledger, restart and crash
recovery, the bigtop, the tunnel, zavatta and its channel push, the host's CLI,
approving into a full outbox, and claude starting as a session of its own.
It was written against the TS server and was green against both servers before
the TS one was deleted; that is how the port
([../decisions.md](../decisions.md#0016-a-zig-server-on-libghostty-vt-replaces-node-and-tmux))
proved each layer it replaced.

- **The binary under test** is `zig/zig-out/bin/c2c`, or `C2C_SERVER`;
  `C2C_BIGTOP` points the bigtop scenarios at another binary, defaulting to the
  server's. With no binary every scenario skips, saying to build first.
- **A fake claude** (`test/conformance/fake-claude.ts`) is put first on PATH. It
  draws the input box on the bottom rows, as Claude Code does, plus a dialog,
  a busy footer, a dim suggestion or a draft on command from a control file,
  and logs every line submitted to it. Tests assert on that log, so "reached
  claude exactly once, unspliced" is checked where it matters.
- **A fake cloudflared** announces a `trycloudflare.com` URL named after its
  pid, so the tunnel scenarios can tell a handed-over tunnel from a new one.
- **A parent session's environment.** The harness sets the markers a Claude
  Code session leaves (`CLAUDECODE`, `CLAUDE_CODE_SESSION_ID`, ...), as if c2c
  were run from inside one, and the fake claude records which reached it.
- **A fresh `HOME`** per session, so the state dir, the ledger and claude's
  session descriptors never touch the real ones.
- **A dotted cwd.** claude is hosted from `work.tree/`, so the transcript's
  project slug must turn the dot into a dash as Claude Code does
  ([../features/history.md](../features/history.md)); a worktree checkout once
  had no history for want of it.
- **Short paths.** Everything lives under `/tmp/c2c-*`, because unix socket
  paths are capped near 108 bytes and the per-user TMPDIR is long.
- **Waiting is read off the outbox.** A held message carries its reason on its
  `outbox` entry; `policy:held` is only sent when a delivery fails.

## Gone

The real-tmux integration test and the TS unit suites went with the TS server.
The incidents they pinned that still apply are conformance scenarios now (text
typed literally, a message waiting out a dialog, never typing over a draft);
the tmux-only ones (copy mode, bindings, `#` expansion) have nothing left to
break.

## Sources

- `zig/src/*.zig` (the `test` blocks), `zig/build.zig` (`test` step)
- `test/conformance.test.ts`, `test/conformance/harness.ts`, `test/conformance/fake-claude.ts`
- `mise.toml` (`test`), `package.json` (`test`), `.github/workflows/ci.yml`
