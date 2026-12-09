# Protocol

## The websocket

`zig/src/ws.zig` is RFC 6455 framing for both ends, hand-written as the TS one
was ([../decisions.md](../decisions.md#0019-one-binary-nothing-to-install)):
`acceptKey` and server frames (never masked) for the ringmaster and the bigtop,
`appendClientFrame` (masked) for the bigtop uplink, and one `Parser` that reads
either direction and refuses a frame masked the wrong way. The HTTP upgrade is
parsed in `Server.feedRequest`, request headers capped at 8KB (431 past it).
Pings are answered with pongs; the bigtop sends them as a heartbeat.

Frames are capped at `MAX_MESSAGE` (1MB). A peer can declare a payload length up
to 2^63 and send nothing, so without a cap the receive buffer grows until the
process dies. An oversized declaration, slow dribbling towards one (the buffer
itself is capped at 1MB plus 1KB), and fragments that only exceed the cap once
reassembled all close the connection. Verified against a live ringmaster with a
declared 4GiB frame: connection closed, resident memory unchanged. The
conformance suite keeps the check.

Every write is nonblocking into a per-connection backlog that the loop flushes
on `POLLOUT`; a bozo that stops reading is dropped once its backlog passes
16MB, rather than holding pane bytes for it forever.

A closing connection parses nothing more, is sent nothing after its close
frame, and is closed as soon as that frame is flushed, or 2s later
(`CLOSE_GRACE_MS`) if its peer has stopped reading. The TS server ended only its write side, and a peer that
never closed its own held the socket indefinitely, still parsed, outside every
map and cap (fixed there in 0.3.6).

## Messages

Every wire type is declared once in `types/protocol.d.ts`, ambient, the
contract for `web/`; the Zig server builds the same shapes by hand, and the
[conformance suite](testing.md#the-conformance-suite) catches drift. Pane bytes
travel as binary frames; everything else is one JSON object per text frame with
a `type`.

**Bozo to ringmaster** (`BozoMessage`). Parsed from an untrusted socket into a
`std.json.Value`, so every field is checked again in `Server.onMessage`; a
wrong type is ignored. Nothing but `hoink` is read before the hoink.

| type | |
|---|---|
| `hoink` | the greeting: `name`, and `whiteface` (the token) to claim the role |
| `name` | rename (cut to 40 UTF-16 units of `[\w .-]`, else `bozo`) |
| `submit` | text for the session, through the [gate](gate.md) |
| `key` | one allowlisted key, through the gate |
| `refresh` | ask for a fresh `screen` snapshot |
| `scrollback` | ask for the screen plus `lines` of history above it |
| `f2f` | a lane line, with an optional `nonce` |
| `here` | presence heartbeat, `idle` true or false |
| `typing` | typing in the lane, relayed at most every 2s per bozo |
| `list`, `mode`, `approve`, `deny`, `approve-next`, ... `trust`, `kick` | whiteface commands, shaped like a control request without `cmd` |

**Ringmaster to bozo** (`ServerMessage`).

| type | |
|---|---|
| `hoink` | the reply: this bozo's own mode, pane state, size, id, name, whether it holds the whiteface, the outbox and its mode, the last 50 f2f lines, and the pending queue for the whiteface alone. Then `screen`, `transcript:history` and the roster follow |
| `named` | the name the ringmaster accepted after a rename |
| `screen`, `state` | snapshot with cursor, pane state change. `resize` is declared but never sent: the geometry is fixed ([pane.md](pane.md#what-a-bozo-is-seeded-with)) |
| `accepted`, `pending`, `rejected`, `key:refused` | what happened to this bozo's submission or key |
| `policy:queued` / `approved` / `denied` / `sent` / `key` | gate events. `policy:queued` goes to the whiteface alone |
| `policy:mode` | what THIS bozo may now do, sent to the bozo it is about |
| `policy:held` | a message dropped for good (`dead`, `error`); a wait shows on its `outbox` entry instead |
| `outbox` | the whole outbox, every change |
| `roster` | the whole roster plus the room default, every change |
| `f2f`, `typing` | a lane line (nonce echoed), someone typing |
| `transcript`, `transcript:history` | [history](../features/history.md) entries |
| `scrollback` | the requested snapshot |
| `control` | a whiteface command's reply: `cmd` plus the dispatcher's own reply fields |
| `whiteface:refused`, `notice`, `bye` | role refused, informational line (the bigtop's `host disconnected`), you are being disconnected and why |

Whole-list messages (`outbox`, `roster`) are sent whole every time: at most
fifty or thirty short rows, and a list that disagrees with the host's is worse
than the bytes.

## The control dispatcher

One vocabulary, two ways in, both ending in `Server.control`: the unix socket
behind `c2c ctl` (`control.sock`, mode 0600; one JSON request per line, one JSON
reply per line, a line capped at 64KB) and a whiteface over its bozo socket.
`WHITEFACE_COMMANDS` in `zig/src/server.zig` is the subset a browser may run:
everything except `status` (it carries the token), `stop` and `handover`
(ending the session or its ringmaster is the host's alone), `rotate` (its reply
is the only place the new link exists) and `say` (a browser already has the
lane). A non-whiteface bozo sending one gets `not the whiteface`.

`c2c ctl` subcommands: `status`, `list`, `who`, `mode <m|toggle>`,
`approve|deny <id>`, `approve-next`, `deny-next`, `approve-all`, `deny-all`,
`outbox`, `cancel <id>`, `cancel-all`, `bump <id>`, `say <text>`,
`trust <who> <mode|default>`, `kick <who>`, `rotate`. An id may carry its `#`
or `o`. A `<who>` is an id or a name; a name matching more than one bozo is
refused rather than guessed. `handover` is sent only by `c2c restart`.
`c2c ctl` prints `status` and `who` as text, `rotate` as the new links, and
everything else as the JSON reply.

## Limits

| | | Where |
|---|---|---|
| frame | 1MB | `MAX_MESSAGE`, `zig/src/ws.zig` |
| request headers (ringmaster, bigtop, uplink reply) | 8KB | `MAX_REQUEST`, `zig/src/server.zig`, `zig/src/bigtop.zig` |
| send backlog per connection (and the uplink, and zavatta's socket) | 16MB, then dropped | `MAX_BACKLOG`, `zig/src/server.zig`, `zig/src/bigtop.zig`, `zig/src/wsclient.zig` |
| reserved rooms in a bigtop rooms file | 64 rooms, 1MB file, else the bigtop refuses to start | `MAX_ROOMS`, `loadRooms`, `zig/src/bigtop.zig` |
| control line | 64KB | `MAX_CONTROL`, `zig/src/server.zig` |
| submitted text | 8000 UTF-16 units | `MAX_TEXT`, `zig/src/policy.zig` |
| pending queue | 50 | `MAX_PENDING`, `zig/src/policy.zig` |
| outbox | 50 | `MAX_OUTBOX`, `zig/src/outbox.zig` |
| keys waiting for the pane to go quiet | 32 | `MAX_KEYS`, `zig/src/server.zig` (`key:refused`, `too many keys waiting`) |
| bozos per session and per bigtop room | 30 | `MAX_BOZOS`, `zig/src/policy.zig` (429 past it) |
| f2f line / lines kept | 2000 chars / 200 | `MAX_F2F_TEXT`, `F2F_HISTORY`, `zig/src/lane.zig` |
| f2f lines per `f2f:older` page | 100 | `F2F_PAGE`, `zig/src/server.zig` |
| bigtop rooms | 64 | `MAX_ROOMS`, `zig/src/bigtop.zig` |
| ledger rows per session | 200000 | `MAX_LEDGER_ROWS`, `zig/src/ledger.zig` (oldest pruned every 500 inserts) |
| scrollback request | 10000 lines above the screen | `HISTORY_LIMIT`, `zig/src/server.zig` |

The pending queue and the outbox are the two things a bozo can grow without the
host agreeing to anything, so neither is unbounded. A restart restores both and
the lane through the same caps rather than trusting the snapshot
([../features/restart.md](../features/restart.md)). The f2f caps are about
memory: the lane reaches nothing but other browsers.

## Sources

- `types/protocol.d.ts`
- `zig/src/ws.zig`, `zig/src/policy.zig`, `zig/src/outbox.zig`, `zig/src/lane.zig`
- `zig/src/server.zig` (`feedRequest`, `feedFrames`, `onMessage`, `hoink`,
  `queue`, `controlLine`, `control`, `WHITEFACE_COMMANDS`, `cleanName`)
- `zig/src/cli.zig` (`controlRequest`, `ctl`, `printStatus`, `printWho`)
- `test/conformance.test.ts`
