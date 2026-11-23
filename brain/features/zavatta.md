# Zavatta: an agent as a bozo

A human bozo is anonymous; the one that is a program gets a proper clown's name.
`c2c zavatta` (alias `c2c mcp`) is an MCP server on stdio that joins a session
over the ordinary bozo protocol. The ringmaster neither knows nor cares that
this bozo is a program, so the gate applies unchanged: in the gallery its
messages queue for the host and it cannot press a key.

```jsonc
{ "mcpServers": { "c2c": { "command": "/path/to/c2c", "args": ["mcp"] } } }
```

```
c2c zavatta [-s NAME] [--url URL] [--name WHO] [--no-push]
```

Without `--url` it reads the local session's `ringmaster.json` and dials its
loopback link. `--url` takes a link as a bozo would open it in a browser
(`http://host:7331/?t=...`, a tunnel's `https://...`, a bigtop's
`https://.../r/<room>?t=...`) and turns it into the websocket to dial, over
`wss` for https links; a raw bigtop websocket (`wss://host/bozo?room=R&t=T`) is
dialed as given. `--name` sets its bozo name (default `zavatta`). stdout
is the MCP transport, so everything chatty goes to stderr.

## The nine tools

| tool | |
|---|---|
| `c2c_screen` | the session right now, as plain text: only what fits on screen |
| `c2c_scrollback` | the screen plus what scrolled off it, as plain text (`lines` above the screen, default 500, capped at 10000 by the ringmaster, which adds the screen's rows). A full-screen pane keeps none, and the answer opens with `FULL_SCREEN_NOTE` saying so |
| `c2c_history` | the conversation, including turns from before it joined: numbered, a page of `limit` (default 20), `before` pages back |
| `c2c_status` | connected or not, its own mode and the room default, pane state, its own messages still held or in the outbox, and who else is in the circus |
| `c2c_send` | text for the session, through the gate; answers with where it went (`In the outbox`, `Queued as #4`, or why not) |
| `c2c_press` | one allowlisted key; a refusal comes back, otherwise `Pressed` |
| `c2c_wait` | block until something worth coming back for happens |
| `c2c_say` / `c2c_f2f` | speak in / read the [f2f lane](f2f-lane.md) |

**No approve, deny, mode, trust or whiteface tool.** An agent that could release
its own messages would collapse the gate
([../decisions.md](../decisions.md#0010-zavatta-has-no-host-tools)).

## Channel push

An agent only learned of a lane line, a reply or a dialog when it thought to
call a tool: the websocket pushed everything to zavatta, and MCP stopped it
there. So zavatta declares the `claude/channel` capability and sends
`notifications/claude/channel`, which Claude Code injects as a
`<channel source="zavatta">` turn, waking an idle session
([../decisions.md](../decisions.md#0020-zavatta-pushes-over-claude-code-channels)).

- **What is pushed:** a lane line from anyone else, its own lines recognised
  by the name the ringmaster confirmed (`named`) (`X said in the f2f lane
  (not to the session): ...`), claude's reply (cut at 600 chars, pointing at
  `c2c_history`), and the pane entering a dialog. `meta.kind` lists which.
- **Coalesced and capped.** At most one notification every 2s
  (`PUSH_EVERY_MS`), holding at most 2000 chars (`MAX_PUSH`): a busy lane is
  text a bozo controls, and thirty lines are one push, not thirty.
- **Never instructions.** The `initialize` instructions say lane lines are
  other people's words, and each is framed as such. A push only informs; the
  gate is untouched.
- **Protocol revision.** `initialize` is answered on the revision the client
  asked for, but never later than `2025-06-18`, because Claude Code does not
  register a channel on a later one.
- **Opt-out.** Channels are a research preview, so `--no-push` drops the
  capability and the instructions, and every tool works without it.

## Different from the browser

- It drops the pane byte stream (noise without a terminal emulator) and takes
  the screen from snapshots, which is why the ringmaster answers `refresh`.
- It strips ANSI before handing anything over, the scrollback included.
- **Calls that need the ringmaster are parked**, not blocked: the MCP loop keeps
  serving while `c2c_screen`, `c2c_scrollback` and `c2c_send` wait up to 8s for
  their answer (`the ringmaster did not answer` after that) and `c2c_press` up
  to 3s for a refusal.
- **It reconnects.** A dropped socket is a ringmaster restarting as often as a
  session ending ([restart.md](restart.md)), so it retries with backoff (0.5s to
  8s) and exits only on a `bye` or when stdin closes. A tool called in the gap
  says it is reconnecting; a `c2c_wait` in flight fails. It must join within
  10s of starting, or it exits.
- **It waits in a reserved bigtop room.** The bigtop's `waiting` notice takes
  it off the 10s join clock; it serves its tools meanwhile, and those that need
  the session say the host is not in the room yet. The bigtop drops waiting
  bozos when the host arrives, and zavatta takes that close as its way in,
  reconnecting after 500ms
  ([../architecture/transports.md](../architecture/transports.md#reserved-rooms)).
- **It says how much there is.** A history page opens with `turns 481-500 of
  500` and where the older ones start; agents given a bare last-20 did not know
  there was more. Numbers count from the oldest turn the ringmaster still holds
  (`MAX_HISTORY`), so they shift once it starts dropping turns.
- **Its memory is bounded.** An agent can stay joined for days, so short
  values are replaced in place, the screen is replaced by each snapshot, lane
  lines and history turns are freed as they leave their caps (200 and 500),
  and the roster lives in an arena reset per `roster`.
- **It waits rather than polls.** `c2c_wait` sits on the socket it already has
  and returns when the condition named in `for` happens: `idle` (the default),
  `dialog`, `reply` (claude answered), `lane` (someone spoke in f2f), or
  `anything` (the first of those, at once if the session is already free or
  asking). *Idle* is not just the pane at a prompt: a message of its own still
  held by the host or still in the outbox means the turn it is waiting on has
  not been asked yet. The pending half is tracked per agent from what it was
  told about itself, since `policy:queued` goes to the whiteface alone. Default
  60s, capped at 300s because an MCP client cuts a tool call that never returns;
  running out reports that nothing happened rather than erroring.

## Sources

- `zig/src/zavatta.zig` (`Zavatta`, `TOOLS_SRC`, `INSTRUCTIONS`, `queuePush`, `flushPush`, `PUSH_EVERY_MS`, `MAX_PUSH`, `CHANNEL_PROTOCOL`, `historyPage`, `wakes`, `settleParked`, `expireParked`, `toWebsocket`, `addLine`, `addTurn`, `roster_arena`, `RETRY_MIN_MS`, `RETRY_MAX_MS`, `WAIT_MS`, `MAX_WAIT_MS`)
- `zig/src/uplink.zig` (the dialing thread, TLS), `zig/src/wsclient.zig` (the websocket), `zig/src/cli.zig` (`zavatta`)
- `test/conformance.test.ts` ("zavatta offers an agent no host tools", "an agent reads the screen and the lane, and cannot press in the gallery", "a channel push tells the agent about the lane without being asked")
