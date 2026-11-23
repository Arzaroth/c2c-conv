# Transports

A transport does two things for the ringmaster: carry pane bytes out to bozos,
and carry their messages back in. Everything else (the gate, the outbox, the
injection guard) sits above it. Transports run side by side, and a bozo on one is
indistinguishable from a bozo on another apart from the roster's `via` column.

```
  ringmaster (one poll loop)
    +-- the listener   http + ws on a bound address           (always on)
    +-- the uplink     outbound ws to a rendezvous, via a     (--bigtop)
                       pump thread and a socketpair
```

There are no transport objects: every bozo is a `Conn` in `zig/src/server.zig`,
`via = local` with its own socket or `via = bigtop` with no socket at all, its
frames wrapped in uplink envelopes by `sendFrame`. Pane bytes cross an uplink
once, not once per bozo, and `broadcastJson` sends one `to: "*"` envelope.

## Loopback plus ssh

The default. The listener binds `127.0.0.1:7331` (IPv4 only: `--bind` takes an
address, not a name, and `c2c host` refuses anything else before it forks, as
it does a port already in use), serves the embedded client to a GET or HEAD with
`no-cache` (a bozo holding a cached client against an updated ringmaster looks
like a broken feature), and accepts a websocket upgrade whose `t=` matches the
token in constant time. Past `MAX_BOZOS` it answers 429. Nothing is reachable
until the bozo forwards a port: `ssh -N -L 7331:127.0.0.1:7331 you@your-machine`,
which the invite prints filled in with `$USER` and the hostname
([../features/hosting.md](../features/hosting.md)).

Only names the embedded table holds can be served (`zig/src/web.zig`), so there
is no filesystem path to contain; anything else is 404, and a binary built
before `dist/web` existed answers with how to build it. The bigtop serves from
the same table.

## Bind wider

`--bind 0.0.0.0` (LAN) or a tailnet address. From then on the URL token is the
only thing between the network and the session, and `c2c host` warns so. On
`0.0.0.0` the invite lists each non-loopback IPv4 address, labelling the one
`tailscale ip -4` reports; on loopback with tailscale up it suggests
`--bind <tailnet address>`.

## A cloudflared tunnel

`--tunnel` runs `cloudflared tunnel --no-autoupdate --url http://127.0.0.1:<port>`
(`zig/src/tunnel.zig`), which dials out and hands back a public
`trycloudflare.com` URL. The ringmaster still binds loopback.

It is forked into its own session, logging to `cloudflared.log` in the state
dir, and the loop scans that file every 200ms for the URL (30s before it gives
up and says so in `ringmaster.log`), then rewrites `ringmaster.json`.
`c2c host` waits up to 30s for it before printing the links. Detached so
`c2c restart` can hand it on: a quick tunnel's URL cannot be asked for twice,
and the next ringmaster `adopt`s the recorded pid once `/proc/<pid>/cmdline`
shows it is still a cloudflared tunnel to the same port (pid reuse after a crash
is real), then watches it every 2s. A stop kills it; only a handover leaves it.
A ringmaster that dies without stopping leaves it running, pointing at a dead
port; `c2c stop` kills it from the snapshot
([../features/restart.md](../features/restart.md)). The binary is resolved from
`$C2C_CLOUDFLARED`, then `node_modules/.bin/` under `--cwd`, then
`~/.cloudflared/bin/`, then PATH (why no dependency:
[../decisions.md](../decisions.md#0006-a-bigtop-rather-than-webrtc)).

Verified against a real tunnel with the TS server (cloudflared 2026.8.2): a
bozo connected over `wss://`, its message reached the session, the stream came
back, and the tunnel died with the session. That also settled that the
websocket upgrade survives a real HTTP-aware reverse proxy. The Zig tunnel path
is covered by the conformance suite with a fake cloudflared.

## The bigtop

For when neither side can reach the other: both dial **out** to a bigtop
(`c2c bigtop`, `zig/src/bigtop.zig`, the same binary).

```sh
c2c host --bigtop wss://bigtop.example.com --room standup [--token <secret>]
```

The bozo opens `https://bigtop.example.com/r/standup?t=<token>`; the bigtop
serves the same embedded client, so nothing is installed on either side. The
room defaults to the session name. A fresh `c2c host` mints a new token, so the
link changes on every host unless `--token` pins it; `c2c restart` keeps it.

### The uplink

`zig/src/uplink.zig`. Name resolution, TCP and TLS are blocking in std, and
the loop must never wait on a remote host, so `uplink.spawn` opens a
`socketpair` and a detached pump thread that connects and relays plain bytes
between the bigtop and its end; the loop speaks websocket over the other end as
if it were a plain socket. Either side closing ends the relay.

- **TLS** for `wss://` is std's client with the system CA bundle, verification
  on, driven both ways from the pump's one thread with `poll()`: the reading
  half rekeys the writing half when the bigtop asks for a KeyUpdate, so the two
  never run side by side. Upward flushes both the TLS writer and the stream
  writer under it, or the bytes sit in a buffer. Downward does one record read
  (`fillMore`) when the socket is readable or a whole record is already
  buffered, and passes on whatever has been decrypted: a websocket frame is
  often a few bytes and must not wait for the next record, and a handshake
  record (a session ticket) must not block the upward side.
- **The websocket over it** is `WsClient` (`zig/src/wsclient.zig`), shared with
  zavatta: the upgrade request, the 101 check, masked frames, pongs, and a 16MiB
  send backlog past which the connection is dropped. The server keeps only the
  reconnect and the envelopes.
- **Reconnect** with backoff from 500ms to 15s, reset once a handshake
  succeeds. When the uplink closes, every bigtop bozo goes with it; their
  browsers reconnect.
- **Failures** are logged in `ringmaster.log`: the pump's `cannot reach
  host:port: <error>` and the handshake's `refused: <status line>`.
- The forked server builds its own `std.Io.Threaded` in `cli.launch`: the
  parent's I/O pool does not survive `fork`, and the first name resolution
  waited for its workers forever.

### Uplink protocol

One websocket carries every bozo in a room. The host connects to
`/uplink?room=R&t=T`; bozos connect to `/bozo?room=R&t=T` and speak the
ringmaster's protocol unchanged, the bigtop unwrapping envelopes both ways, so
there is exactly one client.

| direction | frame | meaning |
|---|---|---|
| host -> bigtop | binary | pane bytes, fanned out to every bozo |
| host -> bigtop | `{"to":"*","payload":{...}}` | JSON to every bozo |
| host -> bigtop | `{"to":"<gid>","payload":{...}}` | JSON to one bozo |
| host -> bigtop | `{"to":"<gid>","bin":"<base64>"}` | binary to one bozo |
| host -> bigtop | `{"to":"<gid>","evict":true}` | drop that bozo |
| bigtop -> host | `{"from":"<gid>","event":"join"}` / `"leave"` | a bozo arrived / left |
| bigtop -> host | `{"from":"<gid>","event":"message","payload":{...}}` | a bozo said something |

(`UplinkFrame`, `DownlinkFrame` in `types/protocol.d.ts`.) A `gid` is the
8-character id the bigtop gave the bozo, which the ringmaster uses as its
connection id. The ringmaster's own pane broadcast goes as binary only while at
least one bigtop bozo has hoinked.

### Room rules

- The first host to present a room name claims it and fixes its token; a second
  host is refused (409, or 401 on a wrong token), so a room cannot be stolen or
  used to probe for the secret.
- Bozos are refused when the room has no live host (404), the token does not
  match (401, constant time), or the room holds `MAX_BOZOS` (429).
- Host gone: bozos are told `host disconnected` and dropped, and the room is
  deleted. The uplink reconnects and reclaims the name.
- Every websocket is pinged every 15s and dropped on a missed pong. Without it a
  half-open host connection kept a room claimed forever with the dead host's
  token, and every later host got a 401. Found in exactly that state.
- Bozo text reaches the host only as JSON that parsed; the ringmaster checks
  every field.

### Reserved rooms

`c2c bigtop --rooms FILE` (or `C2C_BIGTOP_ROOMS`) reads a JSON object of room
name to **room key**. With a rooms file the bigtop is closed: it serves those
rooms and nothing else (404 `no such room`). A bad entry (name, key length, an
empty file, not JSON) refuses the whole file without quoting it, and a file
readable by group or others is warned about, since it holds every key.

A reserved room exists from startup and is never deleted:

- **Only the key claims it.** The host presents it as `k=` on the uplink
  (`c2c host --room-key`, or `C2C_ROOM_KEY`, carried through the restart
  snapshot); anything else is 401 `bad room key`. The token cannot double as
  the host's credential: every bozo holds it, and in a room that outlives its
  host any of them could otherwise stand in for it while it is away.
- **The token is the host's.** The room takes whatever token its host brings
  on each claim, as an ad-hoc room does, so `c2c ctl rotate` works unchanged
  and `--token` pins the link. Until a host has come since the bigtop started
  the room has no token, and bozos are refused (404) as in an empty ad-hoc room.
- **Bozos wait in it.** Once it has a token, a bozo holding it may connect
  while the host is away and gets `{"type":"notice","waiting":true}`. The web
  client shows the link as waiting rather than live (live means the ringmaster
  answered a hoink), and zavatta stops its join timeout and serves its tools,
  which say the host is not there yet.
- **The host's arrival drops them.** Every waiting bozo is told `the host is
  here, joining` and closed, and reconnects 500ms later to hoink: the
  ringmaster answers nobody who has not hoinked to it, and whatever a waiting
  bozo said went nowhere. Zavatta treats that close as its way in rather than a
  failure. Each is detached from the room before its socket closes, so the
  host is never sent a `leave` for somebody who never joined.
- **The host's departure** gives its bozos `host disconnected` and drops them
  as before; they reconnect and wait.

Without a rooms file every room is ad hoc, claimed by its first host, exactly
as above.

### Limits

| | |
|---|---|
| rooms | 64 (claiming one costs a stranger nothing; 503 past it) |
| bozos per room | 30 |
| room name | 64 chars, `[A-Za-z0-9_.-]` only |
| token | 8 to 256 chars |
| request headers | 8KB |
| send backlog per connection | 16MB |

`GET /healthz` answers `{"ok":true,"rooms":N}`; `/r/<room>` serves the client's
`index.html`. The bigtop sees every pane byte in cleartext: run it on a machine
you control, behind TLS. Deployment:
[../operations.md](../operations.md#deploying-a-bigtop).

## Sources

- `zig/src/server.zig` (`acceptConns`, `feedRequest`, `serve`, `sendFrame`,
  `broadcastJson`, `connectUplink`, `readUplink`, `downlink`, `uplinkClosed`,
  `startTunnel`, `pollTunnel`, `links`)
- `zig/src/uplink.zig` (`uplinkPath`, the room key), `zig/src/wsclient.zig`,
  `zig/src/bigtop.zig` (`loadRooms`, `acceptHost`, `acceptBozo`), `zig/src/tunnel.zig`, `zig/src/web.zig`, `zig/src/sys.zig` (`listenTcp`)
- `zig/src/cli.zig` (`launch`, `printLinks`, `bigtop`)
- `types/protocol.d.ts` (`UplinkFrame`, `DownlinkFrame`)
- `deploy/README.md`, `test/conformance.test.ts`
