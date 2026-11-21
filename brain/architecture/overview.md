# Overview

```
                                               bozo browser / zavatta
                                                       |
                                               xterm.js <--- pane bytes
                                                       |  ---> submissions
  +------------------------------------------+   +-----v------+
  | ringmaster: one c2c process, one loop    |<->| listener   |  ws, http
  |                                          |   +------------+
  |   PTY (forkpty) ---> libghostty-vt       |<->| uplink     |  -> bigtop
  |      claude      <--- outbox, keys       |   +------------+
  +------------------------------------------+
        |                       ^
        +--> ~/.claude/...jsonl | control.sock
             (transcript tail)  c2c ctl (host)
```

One Zig binary, `zig/zig-out/bin/c2c`, is the CLI, the ringmaster, the bigtop
and zavatta, with the web client embedded. It replaced the TS server on node and
tmux ([../decisions.md](../decisions.md#0016-a-zig-server-on-libghostty-vt-replaces-node-and-tmux)).

## Processes

- **`c2c host`** (`host` in `zig/src/cli.zig`) refuses a session whose
  `control.sock` still answers, mints the bozo token (16 random bytes, or
  `--token`) and the whiteface token, then `launch` forks the ringmaster into
  its own session (`setsid`, stdout and stderr to `ringmaster.log`), waits up to
  15s for `ringmaster.json`, prints the links and returns. There is no attach
  ([../decisions.md](../decisions.md#0017-no-attach-the-host-is-the-whiteface)):
  `c2c attach` says so and exits 1.
- **The ringmaster** (`Server.run` in `zig/src/server.zig`) owns claude's PTY
  ([pane.md](pane.md)) and lives until `stop`, `handover`, SIGTERM or SIGINT.
  It outlives claude: a dead pane is a state, not an exit. The forked process
  builds its own `std.Io.Threaded`, because the parent's I/O pool does not
  survive `fork` ([transports.md](transports.md#the-uplink)).
- **`c2c ctl ...`**, `c2c say`, `c2c invite`, `c2c stop`, `c2c restart` speak
  newline-delimited JSON to the ringmaster's unix control socket, or read the
  state dir.
- **`c2c restart`** asks for a `handover` (or `SIGKILL`s a ringmaster that does
  not hand over), then launches a new ringmaster from `snapshot.json`, which
  spawns `claude --resume <sessionId>` ([../features/restart.md](../features/restart.md)).
- **`c2c bigtop`** (`zig/src/bigtop.zig`) is a separate process on another
  machine, only for the bigtop rung ([transports.md](transports.md#the-bigtop)).
- **`c2c zavatta`** (`zig/src/zavatta.zig`) is an MCP server on stdio that
  connects as a bozo ([../features/zavatta.md](../features/zavatta.md)).
- **`c2c log`** reads `ledger.sqlite` ([../features/ledger.md](../features/ledger.md)).

## One poll loop

`Server.tick` polls the listener, the control socket, the PTY, every bozo and
control connection and the uplink's socket with a 50ms timeout, then in order:
connects the uplink if it is due, polls the tunnel, reaps claude, presses any
queued keys once the pane is quiet, tails the transcript (every 250ms), re-reads the pane state, steps the delivery, frees
closed connections, and persists the snapshot if anything changed. It is libc
`poll()` rather than `std.Io`, which zig is still reshaping; one thread keeps
the outbox's "one writer" true without a lock. The only other threads are the
uplink's pump, which never touches server state ([transports.md](transports.md#the-uplink)).

Every socket write is nonblocking into a per-connection backlog flushed on
`POLLOUT`, capped at 16MB before the connection is dropped.

## The state dir

`~/.c2c-conv/<session>/`, mode 0700:

| File | What |
|---|---|
| `control.sock` | the control socket behind `c2c ctl`, 0600. Unlinked on exit |
| `ringmaster.json` | pid, port, bind, links (local, tunnel, bigtop, whiteface). Unlinked on exit |
| `ringmaster.log` | the ringmaster's stdout and stderr, appended across restarts |
| `snapshot.json` | what a restart puts back, rewritten on every change; removed on stop ([../features/restart.md](../features/restart.md)) |
| `ledger.sqlite` | the session's record, kept after stop ([../features/ledger.md](../features/ledger.md)) |
| `cloudflared.log` | the tunnel's output, scanned for its URL ([transports.md](transports.md#a-cloudflared-tunnel)) |

## Components

| File | Job |
|---|---|
| `zig/src/main.zig` | Subcommand dispatch and usage; gathers every unit test |
| `zig/src/cli.zig` | `host`, `restart`, `stop`, `ctl`, `say`, `invite`, `log`, `bigtop`, `zavatta` |
| `zig/src/server.zig` | The loop, the HTTP upgrade, the bozo protocol, the control dispatcher, delivery, the uplink's websocket, the tunnel, persistence |
| `zig/src/pty.zig`, `keys.zig` | claude's PTY and key encoding. [pane.md](pane.md) |
| `zig/src/screen.zig` | State, draft, mirror and scrollback over libghostty cells. [screen.md](screen.md), [pane.md](pane.md) |
| `zig/src/policy.zig`, `outbox.zig` | The gate. [gate.md](gate.md) |
| `zig/src/lane.zig` | The f2f lane: lines and nothing else. [../features/f2f-lane.md](../features/f2f-lane.md) |
| `zig/src/ws.zig` | RFC 6455 framing, both ends. [protocol.md](protocol.md) |
| `zig/src/uplink.zig`, `bigtop.zig`, `tunnel.zig` | The bigtop uplink's pump, the bigtop, cloudflared. [transports.md](transports.md) |
| `zig/src/transcript.zig` | Finds claude's session through `~/.claude/sessions/<pid>.json` and tails its JSONL. [../features/history.md](../features/history.md) |
| `zig/src/snapshot.zig` | `snapshot.json`, read and written atomically |
| `zig/src/ledger.zig` | The record on the compiled-in SQLite |
| `zig/src/zavatta.zig` | The MCP bozo |
| `zig/src/web.zig` | The embedded client, looked up by name |
| `zig/src/sys.zig`, `clock.zig`, `c.h` | libc plumbing: sockets, files, randomness, constant-time compare, clocks |
| `zig/src/spike.zig` | `c2c spike`: a scripted driver for poking at a real claude |
| `web/` | The bozo client: `client.ts` (socket, protocol, mirror, keypad, panels), `circus.ts` (roster tab), `lane.ts` (f2f tab) |
| `types/protocol.d.ts` | The wire, the contract for `web/`, mirrored by hand in Zig |

Build, layout and pins: [../stack.md](../stack.md), [../operations.md](../operations.md).

## Data flow

**Out.** claude writes to the PTY; the loop reads it, feeds libghostty, and
sends the same bytes as one binary frame to every local bozo and once over the
uplink. A joining bozo gets a `screen` (the visible screen as VT, plus the
cursor) first, so the stream lands on a grid that already matches. After any
output the loop re-reads the pane state (at most every 100ms) and broadcasts a
change, which is how the client knows to show the keypad.

**In.** A bozo sends `submit`; the `Policy` decides (queue it for approval, or
clear it); a cleared message enters the `Outbox`; the loop delivers the head
when the pane is at a quiet prompt (or after 3s of drawing) with an empty box,
types it, sends Enter and waits for the box to settle. The gate has already
collapsed its whitespace and stripped control characters. Keys take the short
path: `Policy.submitKey`, a queue of at most 32 that waits for the same quiet
(1s at most), then libghostty's encoder, then the PTY. Details in [gate.md](gate.md) and
[screen.md](screen.md).

## Sources

- `zig/src/main.zig`, `zig/src/cli.zig` (`host`, `launch`, `restart`, `request`)
- `zig/src/server.zig` (`Config`, `Server.run`, `tick`, `readPane`, `shutdown`, `writeMeta`)
- `zig/src/*.zig`, `types/protocol.d.ts`, `web/`
