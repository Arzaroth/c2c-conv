# The Zig server (in progress)

The port that replaces node and tmux with one binary
([../decisions.md](../decisions.md#0016-a-zig-server-on-libghostty-vt-replaces-node-and-tmux)).
It lives in `zig/`, beside the TS server it is replacing, and is proven by the
same [conformance suite](testing.md#the-conformance-suite). Until it ships,
every other architecture doc describes the TS server.

## Build

`mise run zig:build` builds the client with vite, then `zig/zig-out/bin/c2c`
with the client embedded; `mise run zig:test` runs the Zig unit tests and the
conformance suite against that binary. zig 0.17.1 is pinned in `mise.toml`. libghostty-vt is
pinned to the `vt-1.0.1` tag by hash in `zig/build.zig.zon`, and the libc
headers come in through one translate-c module (`zig/src/c.h`).

## Shape

One process per session, forked by `c2c host` into its own session with its
log at `~/.c2c-conv/<session>/ringmaster.log`. It owns everything tmux used
to: claude's PTY (`forkpty`, started in `--cwd`), the terminal state
(libghostty), and the encoding of keys.

**One poll loop, no threads.** `Server.tick` polls the listener, the control
socket, the PTY and each connection with a 50ms timeout, then re-reads the pane
state, steps the delivery, and reaps closed connections. It is libc `poll()`
rather than `std.Io`, which zig is still reshaping. Every socket write is
nonblocking into a per-connection backlog, capped at 16MB before the
connection is dropped.

| File | What it holds |
|---|---|
| `screen.zig` | `classifyScreen` / `readPromptBox` over libghostty cells (faint cells are a suggestion, not a draft), and `mirror`, the visible screen as VT from libghostty's formatter. |
| `keys.zig` | Named keys encoded against the terminal's modes (kitty, cursor-key application). |
| `policy.zig` | The gate, as `src/policy.ts`. |
| `outbox.zig` | The queue. The loop drives it with `next()` and `finish()` instead of an async pump. |
| `lane.zig` | The f2f lane. No path to the pane. |
| `ws.zig` | RFC 6455 framing and the 1MB cap, as `src/ws.ts`. |
| `server.zig` | The loop, HTTP upgrade, the bozo protocol, the control dispatcher, delivery. |
| `web.zig` | The embedded client. `build.zig` walks `dist/web` and generates the `@embedFile` table, since vite hashes asset names. |
| `cli.zig` | `host`, `ctl`, `stop`, with the TS CLI's flags. |
| `sys.zig`, `clock.zig`, `pty.zig` | libc plumbing. |
| `spike.zig` | `c2c spike`: the pane spike's scripted driver, kept for poking at a real claude. |

## Delivery

The outbox is still the only writer of text to the pane. For the head of the
queue the loop:

1. reads the pane state, and holds with that reason unless it is `prompt`;
2. waits until the pane has printed nothing for 300ms, because claude draws a
   screen before it reads input;
3. holds with `draft` if the box has anything typed in it;
4. types the text, sends Enter 150ms later, and settles until the box reads
   empty twice running, giving up after 5s as the TS server does.

A hold is retried every 400ms and its reason sits on the `outbox` entry.
Unlike the TS drain mode, which waited up to 15s for a prompt before naming a
block, the reason shows up on the first attempt.

## Serving the client

A plain GET is answered from the embedded table and nothing else: only names
it holds can be served, so there is no filesystem path to contain, which is
what `src/transport/local.ts` approximates by stripping `../`. Same no-cache
headers. A binary built before `dist/web` existed embeds nothing and answers
with how to build it.

## Not ported yet

What the TS server does that this one does not, roughly in the order it
should land:

- `through` mode, `rotate`, `scrollback`, the transcript tail
- the ledger (SQLite amalgamation, 0019) and `c2c log`
- the snapshot and resurrection (0018)
- `--tunnel` and the bigtop uplink, and the bigtop itself
- zavatta, with channel push

## Sources

- `zig/build.zig`, `zig/build.zig.zon`, `zig/src/*.zig`
- `test/conformance.test.ts`, `test/conformance/harness.ts`
