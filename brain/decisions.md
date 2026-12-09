# Decisions

The non-obvious calls, each with its why and what it was chosen over. A decision
with real alternatives gets the next `### NNNN` number; a smaller one is a
bullet under its area.

## The write path

### 0001 Keystroke injection into a PTY

Bozo text reaches claude as keystrokes written to its terminal: through
`tmux send-keys` until 0016, as a write to the PTY the server owns since. A spike
against Claude Code 2.1.251 confirmed the injected prompt lands in the transcript
as `type: user`, `userType: external`, `origin: {kind: "human"}`,
`promptSource: "typed"`, with no cross-session wrapper: byte-identical to the
host typing it, which is the requirement. The same spike drove the
workspace-trust dialog with `Down` + `Enter`, so answering a dialog and
submitting a prompt are one mechanism, which is what makes the gallery/yolo
ladder cheap.

Rejected:

- **The stream-json bridge** (`claude -p --input-format stream-json
  --output-format stream-json ...`). A real bidirectional protocol with genuine
  user turns, but it replaces the interactive TUI: the host would live inside
  our client and we would own permission-prompt rendering. Worth revisiting for a
  native web experience.
- **The local peer bus** (`~/.claude/sessions/<pid>.json`, the
  `$XDG_RUNTIME_DIR/cc-socks/<pid>.sock` socket behind `ListAgents` and
  `SendMessage`). Inbound peer messages are wrapped in
  `<cross-session-message>` and the receiving session is told they are never
  user intent. A bozo message delivered that way arrives explicitly downgraded.

Not to be confused with `claude --remote-control`, which drives a session from
claude.ai or mobile but is single-account, so it does not cover a second person.

### 0002 The pane is the source of truth

The mirror is the `pipe-pane` byte stream, not the transcript. The pane is what
the host actually sees, at token granularity, dialogs included. The transcript
is cleaner to render but undocumented, version-fragile and message-granular
(flushed per message, not per turn), so it is optional enrichment and must never
become load-bearing ([features/history.md](features/history.md)).

### 0003 Text and keys are two channels with opposite guards

Text must never reach a dialog, or a bozo message becomes an answer to a
permission prompt. Keys must reach dialogs, or the bozo is stuck the moment
claude asks anything. So keys are their own capability, yolo-only rather than a
third rung: answering a dialog is a side effect by definition, and queueing
individual arrow presses for approval would be unusable. Keys also skip the
outbox: they are single atomic keystrokes. Table in
[architecture/gate.md](architecture/gate.md#two-channels).

### 0004 A cleared message is never dropped for being busy

The first version injected on approval and gave up after a timeout with a tmux
notice. The bozo was told it went through, the host saw a notice scroll past, and
the words existed nowhere. The outbox inverts it: blocked means *not yet*, with
the reason on the entry for everyone to read. Only a dead pane, a failed write
and a full outbox lose a message, and all three are loud on every surface. The retry announces a reason
once per change of reason, not every 400ms.

### 0005 One writer to the pane

The outbox is the only code that writes text to the pane, so serialisation is
structural rather than a promise chain, and a pane that is not ready blocks the
queue instead of losing its head. What it cannot see is the host typing: the
draft guard and the settle step cover that ([architecture/screen.md](architecture/screen.md)),
and the host starting to type in the very instant an injection lands stays
unhandled, because it needs a lock the TUI does not offer.

## tmux

Historical: these held while claude ran inside tmux, before 0016.

- **An isolated server with no config** (`-L c2c -f /dev/null`): the host's
  `~/.tmux.conf` would otherwise decide what c2c's documented keys do. The
  prefix inside a c2c session is always `C-b`.
- **Host controls live on prefix keys**, because gallery is the safe mode and a
  safe path that needs another terminal is one nobody takes: everyone would park
  in yolo.
- **The status line reads a file** the ringmaster rewrites on change, rather than
  a `#(c2c ctl ...)` job spawning node every couple of seconds.

## Transports

### 0006 A bigtop rather than WebRTC

A data channel still needs a signalling server, and a TURN server whenever both
peers sit behind symmetric NAT. That is the bigtop plus more moving parts, for a
latency win that does not matter when the payload is terminal bytes.
Peer-to-peer would slot in behind the same `Transport` interface if it ever
became worth it.

- **One client for every transport.** Bozos on a bigtop speak the ringmaster's
  own protocol, unwrapped by the bigtop, so `web/client.ts` cannot tell where it
  is connected.
- **No cloudflared dependency.** The npm `cloudflared` package downloads the same
  Go binary with no checksum or signature check, and the protocol is proprietary
  QUIC, so there is no pure-JS alternative. c2c takes no dependency on it and
  recommends a distribution package, but resolves `$C2C_CLOUDFLARED`, then a
  local npm copy, then `~/.cloudflared/bin`, and only then PATH.
- **The tunnel dies with the session.** A public URL that outlives the session
  it shared is a hole. A restart is the exception, handing it to the next
  ringmaster (0014); `c2c stop` kills it even when the ringmaster crashed.

### 0007 No runtime dependencies

The websocket server is RFC 6455 on `node:http` upgrades, and the client bundle
inlines xterm. A built checkout runs with nothing installed and a bozo's browser
loads nothing from a CDN. Chosen over `ws` and a CDN-hosted xterm for supply
chain surface and for a bigtop that deploys with no `node_modules`. Superseded
by 0019.

### 0021 A reserved room is claimed with its own key

A reserved room outlives its host, so it spends time with nobody holding the
host side, and whoever presents the right credential then gets it. The bozo
token cannot be that credential: every invitee holds it, a kicked one included.
The rooms file holds a room key the host alone presents; the token stays the
host's, taken on each claim as in an ad-hoc room.

- **Rejected: the token in the rooms file.** The first cut. Any bozo could
  claim the room while its host was away and take every hoink, whiteface
  secret included. It also froze the token at the operator's, so rotate needed
  a refusal, an explicit-token variant and a frame telling the ringmaster the
  room was reserved, all wrong whenever that frame had not arrived yet.
- **Rejected: replaying a waiting bozo's hoink.** The bigtop would have to know
  the protocol it otherwise only relays. Dropping waiting bozos when the host
  arrives lets the client's ordinary reconnect hoink instead.
- **A rooms file closes the bigtop.** Leaving ad-hoc claims open beside the
  reserved rooms would keep exactly the hole the file exists to close.

## Trust and control

### 0008 The whiteface holds a separate secret

A detached session had nobody at the prefix keys, so the gallery was unusable
headless. Moving host control onto the share link would hand control to everyone
holding the session; a second token means sharing the session never shares
control of it. One holder at a time, the token is not consumed (a dropped
connection can reclaim), and it rotates with the share link.

### 0009 Trust is per bozo, keyed by connection

With 30 seats, a room-wide switch elevates twenty-nine people to let one in.
Overrides key on the connection id rather than the name, because two bozos can
share a name and a name is theirs to pick. So trust does not survive a reconnect,
which is the fail-safe direction. A pin to `gallery` is worth as much as one to
`yolo`. Not carried over by `c2c restart` either, for the same reason (0014).

### 0010 Zavatta has no host tools

The MCP server exposes no approve, deny, mode or whiteface tool. An agent that
could release its own messages would collapse the gate the project is built on.
Host control stays on the whiteface link and the unix socket (the tmux keys
before 0017), the socket reachable only from the
machine.

### 0011 The f2f lane has no code path to the pane

Not a flag on the submission path: a lane whose implementation never calls
the outbox or the PTY (`zig/src/lane.zig`). A flag can be wrong; a missing path
cannot.

- **Rotate stays off the whiteface.** It mints the new secret, its reply is the
  only place the new link exists, and it would cut the socket that asked.
- **Bozos are told and closed before the tokens change**, because rotating the
  bigtop token drops the uplink and a `bye` sent after reaches nobody.

## Naming and versioning

### 0012 Circus names that explain the part

`bigtop` over `broker` (a meeting place, not just an intermediary), `ringmaster`
over `relay` (it arbitrates rather than forwards), `circus` for what anyone else
would call a room. `yolo` kept its name over the on-theme `ring`, because this is
the mode where someone else runs commands as you, and a name that says so is
worth more than a consistent metaphor. Borrowed vocabulary (tmux panes,
websocket frames, the transcript) is left alone so the code maps onto the tools
it drives. Old spellings survive as aliases: mode spellings in `ALIASES`
(`policy.asMode`, `zig/src/policy.zig`, which `--mode` and `ctl mode` both go
through) and `broker` in `zig/src/main.zig`.

### 0013 Pre-1.0, a minor means a checkout breaks

Written in the CHANGELOG header: a minor bump marks a change that breaks an
existing checkout rather than adding to it. Additions ship as patches, because
the client and the ringmaster ship from the same checkout, so new protocol
messages never meet an old peer. Each release commit says in prose why its bump
is the size it is.

## Restarting

### 0014 A restart hands over rather than starting fresh

A hotfix used to cost everyone their link and the tunnel URL, and cost the room
its f2f lane and held queue, because all of it lived in the ringmaster's
memory. `c2c restart` keeps the tmux session and moves the rest to a new
process through `snapshot.json`, kept current on every change so a crash can be
resumed as well as a handover. Two costs were accepted. cloudflared is detached
rather than a child, because a quick tunnel's URL cannot be asked for twice, so
a ringmaster that dies uncleanly leaves a public URL pointing at a dead port
until `c2c stop`. And the whiteface secret is on disk, at 0600 in the 0700 state
dir next to the token that is already there. Trust stays out: it is per
connection by design (0009), and a restart drops every connection. Superseded
by 0018: claude no longer survives the old process.

### 0015 The ledger uses the SQLite built into node

The lane, the held queue and who sent which turn were lost on stop, and the
transcript cannot attribute a turn by design (0001). The ringmaster records it
as it happens, in SQLite because `c2c log` has to filter by kind and phrase
over a file that grows for as long as a session name is reused. `node:sqlite`
ships with node 22.13 and later, so the no-dependency rule (0007) holds; it is
loaded dynamically and the ledger is simply off on an older node, the same
never-load-bearing stance as the transcript. It sits beside `snapshot.json`
rather than replacing it: the snapshot is the state a restart needs and is
removed on stop; the ledger is history and is kept. Since 0019 the SQLite is
the vendored amalgamation compiled into the binary, with the same schema and
file, so a ledger written by either server reads the same.

## Without tmux

Landed: the TS server and tmux are gone, and the conformance suite passed
against both servers before the TS one was deleted.

### 0016 A Zig server on libghostty-vt replaces node and tmux

tmux was rented for four jobs: owning the PTY, rendering the screen the outbox
reads, encoding keys, and the host's attach. Most rules in `CLAUDE.md` are its
traps (bindings that print, `#` expansion, copy mode, `history-limit` order,
server-global key tables), and it is one more thing to install, which is why
the integration test went red on bare CI. The server becomes one Zig binary
that forks claude under `forkpty` and feeds its output to ghostty's VT core,
pinned to `vt-1.0.1` (which needs zig 0.17). A spike against Claude Code
2.1.330 read every state the outbox depends on: trust dialog, prompt, busy, a
typed draft, `/model`'s picker. The ghost suggestion is told apart by the
cell's faint flag rather than by diffing two captures.

Rejected:

- **Rust**, which had every library ready (`portable-pty`, `alacritty_terminal`,
  `tokio`). libghostty-vt is the core of a terminal people ship, with a C ABI
  frozen at 1.0, and in Zig a PTY is a libc call.
- **node plus `node-pty`**: a native runtime dependency on every install, and
  still a headless emulator to bundle.
- **node plus a small PTY helper binary**: two artifacts to build and version
  instead of one.
- **Keeping tmux behind a `Pane` interface**: keeps every trap and the install.

What the spike showed tmux had been doing for us, which the server now does
itself:

- **It answers claude's terminal queries** through `write_pty` and
  `device_attributes`. Without those claude does not start.
- **It encodes keys against the terminal's modes.** claude pushes the kitty
  keyboard protocol once it is reading, and a C-u sent as `0x15` after that is
  typed as a literal `u`. Keys go through libghostty's encoder.
- **It hid a startup race.** claude draws the trust dialog before it reads
  input. A Down sent in that window is dropped and the next Enter picks
  `No, exit`, so keys and deliveries wait for the pane to go quiet.
- **JS `trim()` hid a no-break space.** claude draws its cursor in the empty
  box as U+00A0, and a port that only strips ASCII spaces reads it as a draft.

Accepted costs: zig moves fast, so it is pinned in `mise.toml`. Websocket,
HTTP and the bigtop uplink's TLS are hand-written or from std, as the
websocket already was. `types/protocol.d.ts` stays the contract for `web/`, and
the Zig types mirror it by hand, with the conformance suite catching drift.

- **One poll loop over libc, not `std.Io`.** The server is a single-threaded
  `poll()` over the PTY and every socket ([architecture/overview.md](architecture/overview.md#one-poll-loop)).
  zig's I/O interface was reworked in 0.15 to 0.17 and is still moving; libc's
  is not, and one thread keeps the outbox's "one writer" true without a lock.

### 0017 No attach: the host is the whiteface

Nobody attached: sessions are run from the web UI or through zavatta, and the
attach caused more incidents than it served. So there is no `c2c attach`, no
prefix keys, no status line and no `display-message`. The host holds the
whiteface link, and `c2c ctl` stays for scripts on the machine. An attach
client of our own (raw stdin, a reserved status row, a prefix intercept) was
rejected as a downgrade of tmux that nobody would use. It breaks a checkout,
so it is a minor bump (0013). The draft guard then protects
against the whiteface's own keypad rather than a person at a terminal.

### 0018 A server restart resurrects rather than hands over

With the PTY inside the server, claude's process dies with it. A session is
resurrected instead: on start with a `snapshot.json`, the server spawns
`claude --resume <sessionId>` in the same cwd, the id the transcript tail
already finds, and restores links, tunnel, lane and both queues as 0014 did.
What is lost is whatever was in flight: a running tool call and an open
dialog. A message typed into the pane and not confirmed still stays out of the
snapshot. Rejected: a separate PTY-holding process that outlives the server,
the Rex or Zellij persistent-server shape. It is a second process that must
never need a hotfix, and rebuilding a screen from a truncated byte buffer can
draw the wrong one. Supersedes 0014's "keeps the tmux session". The session id
is read from the descriptor claude writes at start, not the transcript: the
transcript only appears with the first message, and a restart before anyone
spoke came back with no conversation to resume.

### 0022 A resumed conversation gets its lane back from the ledger

`--resume` brought claude's conversation back after a stop but not the lane,
which only lived in the server and its snapshot, and a stop removes the
snapshot. So hosting with `-- --resume <id>` seeds the lane, once at start,
from the ledger: the f2f lines of the run whose `claude` row names that id.
The ledger stays a record: nothing waits on it, and a missing or unreadable
one costs the lines, not the session. Rejected: **keeping the snapshot after a
stop**, which would also bring back the held queue, the outbox and a tunnel a
stop is meant to end; and **matching runs by session name alone**, since one
name hosts many conversations over time. A ledger from before `claude` rows
falls back to its last run, the one a resume almost always means.

The seeded lines are not written again, so a run that seeded from another names
it in a `resumed` row, and the lane of a conversation is its run and every run
it continues. The same chain serves `f2f:older`, which pages older lines from
the ledger when a bozo scrolls past what the lane holds: the lane keeps 200 in
memory and the greeting carries 50, but a conversation that ran for weeks has
thousands. The cursor is a timestamp, inclusive, because the lines in memory
carry no ledger id; the client drops what it already has.

### 0019 One binary, nothing to install

0007's point was supply chain surface and a checkout that runs with nothing
installed. In a compiled binary the rule becomes: libraries are compiled in,
vendored and pinned by hash in `build.zig.zon` (libghostty-vt, and SQLite's
amalgamation, 3.54.0), nothing is fetched at runtime, and the
`web/` bundle is embedded. node and pnpm stay as dev tools for building `web/`
and running the test suite. A new compiled-in library is still a decision
here. Supersedes 0007.

- **The uplink's connection lives in a thread.** Name resolution, TCP and TLS
  are blocking in std, and the loop must never wait on a remote host, so a pump
  thread relays plain bytes over a socketpair and the loop speaks websocket over
  its end (`zig/src/uplink.zig`). One thread per connection drives both
  directions: std's TLS client rekeys its writing half from inside a read when
  asked for a KeyUpdate, so its halves cannot run on two threads. zavatta dials
  through the same pump and the same `WsClient`, so a tunnel or bigtop link
  works over `wss`.

## Agents

### 0020 Zavatta pushes over Claude Code channels

An agent only learned of a lane line, a reply or a dialog when it thought to
call a tool: the websocket pushed everything to zavatta, and MCP stopped it
there. zavatta now declares the `claude/channel` capability and sends
`notifications/claude/channel` for lane lines from others, claude's replies
and dialogs, which Claude Code injects as `<channel>` turns, waking an idle
session. Pushes are coalesced to one every 2s and capped at 2000 characters,
because a busy lane is text a bozo controls, and lane lines are framed as other
people's words, never instructions. It answers `initialize` on revision
2025-06-18 at the newest, since Claude Code does not register a channel on a
later one. The gate is untouched: a push only informs.

Rejected: **appending news to every tool result**, which still needs the
agent to call something; and **an `asyncRewake` hook**, which wakes once per
process and would have to re-arm for every message. Channels are a research
preview, so the push is opt-out (`--no-push`) and the tools work without it.

## Sources

- `zig/build.zig.zon`, `zig/build.zig`, `zig/src/server.zig`, `zig/src/screen.zig`, `zig/src/keys.zig`
- `zig/src/policy.zig`, `zig/src/outbox.zig`, `zig/src/lane.zig`, `zig/src/snapshot.zig`, `zig/src/uplink.zig`, `zig/src/zavatta.zig`
- `git log` before the `refactor!: the Zig binary replaces the TS server` commit, for the TS server
- `CHANGELOG.md`, release commits (`git log --grep 'chore(release)'`)
