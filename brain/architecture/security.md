# Security model

## Credentials

- **The bozo token** in the URL (`t=`) is the only credential for watching and
  talking. 16 random bytes (32 hex chars) per session unless `--token` pins one.
  Compared in constant time (`sys.timingSafeEql`) by the ringmaster and the
  bigtop.
- **The whiteface token** (`w=`) is a second, separate secret, minted on every
  `c2c host`: the host is always the whiteface now that nothing attaches
  ([../decisions.md](../decisions.md#0017-no-attach-the-host-is-the-whiteface)).
  Leaking the share link must not hand over control
  ([../features/whiteface.md](../features/whiteface.md)). One connection holds
  it at a time; a second claim is refused until the holder leaves.
- State lives in `~/.c2c-conv/<session>/` at mode 0700, the files the server
  writes at 0600 (`ledger.sqlite` included: it is created 0600 before SQLite
  opens it, rather than under the umask); the token is never written anywhere
  world-readable. `ringmaster.json` holds it and
  is unlinked on stop. `snapshot.json` holds it too, with the whiteface secret,
  the held queue, the outbox and the f2f lane, so `c2c restart` (or recovery
  from a crash) can bring them back; it is rewritten on every change and removed
  on stop ([../features/restart.md](../features/restart.md)). `ringmaster.log`
  prints the local link, token included.
- **The ledger keeps every bozo's words after stop.** `ledger.sqlite` in the
  state dir records the f2f lane, every message sent or held and who sent it
  ([../features/ledger.md](../features/ledger.md)). Never the token. Delete the
  file to forget a session.
- **A room key** claims a reserved bigtop room's host side, and only that. It
  lives in the bigtop's rooms file and with the host (`--room-key`,
  `C2C_ROOM_KEY`, `snapshot.json`), never in a bozo link. A room's name is not
  a secret: a closed bigtop answers 404 for a room it does not serve and 401
  for a wrong key, so names can be probed but not claimed
  ([transports.md](transports.md#reserved-rooms)).
- **A tunnel can outlive its ringmaster**: a handover leaves it for the next
  one, and a crash leaves it forwarding to a dead port until `c2c stop` or
  `c2c restart`. Nothing answers behind it, but the URL is still public.
- The host's own control path is the unix socket (`control.sock`, 0600),
  reachable only from the machine, and the whiteface link.

## What each mode can do

**Gallery.** A bozo cannot cause a side effect: text sits in the pending queue
until the host releases it, and keys are refused outright. Even released text
cannot answer a dialog ([screen.md](screen.md#the-injection-guard)), and it
cannot smuggle a keystroke: text goes to the PTY as raw bytes, where under the
kitty keyboard protocol `ESC[13u` is Enter, so the gate strips C0/C1 control
characters and DEL from it ([gate.md](gate.md#policy)). What the host approves
is the words it read, nothing more.

**Yolo.** A bozo can run arbitrary code as the host. There is no way to offer
"send prompts freely" without this, because a prompt can ask for anything. The
mitigation is social: only elevate someone you would hand your keyboard to. The
name is kept loud on purpose
([../decisions.md](../decisions.md#0012-circus-names-that-explain-the-part)).
In the container, yolo means commands as the container user over the mounted
paths ([../features/container.md](../features/container.md)).

**Trust is per bozo and per connection** (`MAX_BOZOS` is 30, so a room-wide
switch would elevate everyone). It does not survive a reconnect or a restart,
the fail-safe direction, and `drop` forgets it. A pin to `gallery` holds when
the room default goes to yolo. Only what a bozo may do is per bozo;
`policy:mode` tells each bozo its own mode and the room default rides the
roster.

## Gates are in the ringmaster

Every check (mode, key allowlist, whiteface commands, the whiteface claim) runs
in the ringmaster, not the UI. A bozo opening its own websocket and sending a
raw key, an approve, or a whiteface claim with a wrong token is refused exactly
as the browser would be (`not the whiteface`, `key:refused`,
`whiteface:refused`). Zavatta has no host tools at all
([../decisions.md](../decisions.md#0010-zavatta-has-no-host-tools)).

## Bounded input

A bozo may be anyone holding the token, from anywhere over a bigtop or tunnel,
so every input is capped: frames, request headers, the send backlog, text, the
pending queue, the outbox, the key queue, the lane, the bozo count, bigtop rooms. Table in
[protocol.md](protocol.md#limits).

## Taking a link back

- **`c2c ctl kick <who>`** disconnects one bozo (`bye`, then close; a bigtop
  bozo is evicted) without revoking anything.
- **`c2c ctl rotate`** replaces the bozo token **and** the whiteface secret (so
  an old `w=` cannot be pasted onto the new `t=`), puts everyone out, and on a
  bigtop drops and reclaims the room under the new token. Each bozo gets `bye`
  and is closed *before* the tokens change, because rotating the bigtop token
  drops the uplink and a `bye` after that reaches nobody; bozos would then get
  the bigtop's "host disconnected" and reconnect into a 401 forever.

User-facing detail: [../features/kick-and-rotate.md](../features/kick-and-rotate.md).

## Exposure by transport

Loopback needs an ssh forward, so ssh is the authentication. `--bind` off
loopback, `--tunnel` and `--bigtop` all leave the token doing all the work; the
tunnel URL is public and handed out by Cloudflare, and a bigtop sees every pane
byte in cleartext ([transports.md](transports.md)). The uplink's TLS verifies
the bigtop's certificate against the system CA bundle.

## Sources

- `zig/src/sys.zig` (`timingSafeEql`, `randomHex`, `listenUnix`, `writeFile`)
- `zig/src/server.zig` (`hoink`, `onMessage`, `control`, `rotate`, `drop`,
  `writeMeta`, `persist`, `WHITEFACE_COMMANDS`)
- `zig/src/cli.zig` (`host`, `launch`), `zig/src/policy.zig` (`normalize`), `zig/src/snapshot.zig`, `zig/src/ledger.zig` (`open`)
- `zig/src/bigtop.zig`, `zig/src/uplink.zig`
- `test/conformance.test.ts` (wrong token, host commands from a bozo, rotate)
