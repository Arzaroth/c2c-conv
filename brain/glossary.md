# Glossary

Component names come from the circus, and each was picked because it explains
the part rather than because it is on theme
([decisions.md](decisions.md#0012-circus-names-that-explain-the-part)).
Vocabulary owned by the tools underneath is deliberately left alone.

## The circus

- **bigtop** - the rendezvous server both sides dial out to, when neither can
  reach the other. [architecture/transports.md](architecture/transports.md#the-bigtop).
  Avoid: broker, relay server (`--broker` and `c2c broker` survive as aliases).
- **ringmaster** - the Zig server process running one shared session, forked
  by `c2c host` into its own session: it owns claude's PTY and terminal state,
  holds the gate, serves the transports and the control socket. One per session.
  [architecture/overview.md](architecture/overview.md). Avoid: relay, daemon,
  "the server" when a bigtop could be meant.
- **bozo** - anyone connected to a session over the bozo protocol: a browser,
  or an agent through zavatta. The whiteface is a bozo holding a second secret.
  Avoid: guest, viewer, client.
- **the circus** - the roster: who is in the tent, what each may do, which way
  they got in, whether anyone is watching. [features/circus.md](features/circus.md).
  Avoid: room, participants.
- **the gallery** - the default mode. Bozo text queues for host approval; keys
  are refused. [features/modes-and-trust.md](features/modes-and-trust.md).
  Avoid: spectator (an alias), read-only.
- **yolo** - the other mode. A bozo's text goes straight to the outbox and keys
  are allowed: they act as the host. Being "in the ring" means being in yolo.
  Avoid: ring as a mode name (an alias only), trusted mode.
- **reserved room** - a bigtop room listed in its rooms file: only a host with
  its room key claims it, it outlives its host, and bozos wait in it.
  [architecture/transports.md](architecture/transports.md#reserved-rooms).
  Avoid: static room, permanent room.
- **room key** - the secret a host presents to claim a reserved room; never in
  a bozo link. Avoid: host token, room password.
- **room default** - the mode a bozo gets when the host has said nothing about
  them in particular. Set by `c2c ctl mode` or the whiteface's mode switch.
- **handover** - the old ringmaster's half of `c2c restart`: on the `handover`
  control command it writes the snapshot, closes bozos without a `bye`, and
  exits leaving cloudflared running for the next. claude does not survive it.
  [features/restart.md](features/restart.md). Avoid: reload.
- **resurrection** - what `c2c restart` does to a session: claude comes back as
  `claude --resume <sessionId>` in a new ringmaster, with the snapshot
  reapplied around it. Also how a crashed ringmaster is recovered
  ([decisions.md](decisions.md#0018-a-server-restart-resurrects-rather-than-hands-over)).
  Avoid: resume (the command's alias, and claude's flag), reattach.
- **ledger** - `ledger.sqlite`, the per-session record of what happened, read
  with `c2c log`. [features/ledger.md](features/ledger.md). Avoid: audit log,
  history (that is the transcript tab).
- **snapshot** - `snapshot.json`, what a handover or a crash leaves for the next
  ringmaster, claude's session id included. Not the scrollback snapshot, which
  is a capture of the pane, nor `screen.zig`'s `Snapshot` of the rows.
- **trust** - a per-bozo override of the room default, keyed by connection id.
  `default` clears it. Avoid: role, permission.
- **whiteface** - the clown who runs the ring: the host, from a browser, holding
  a second secret that every session mints. With no attach, the host's main
  control surface. [features/whiteface.md](features/whiteface.md). Avoid: admin, owner.
- **the outbox** - what is cleared to send and waiting for the pane to be free.
  [features/outbox.md](features/outbox.md). Avoid: queue (that is the pending
  queue, before approval).
- **pending** - a gallery bozo's message waiting for the host to approve or deny
  it. Distinct from the outbox, which comes after approval.
- **f2f** - farce-to-farce: the chat lane between the clowns, which claude never
  hears. [features/f2f-lane.md](features/f2f-lane.md). Avoid: chat, side channel.
- **HOINK** - the greeting. A bozo hoinks its name (and optionally the whiteface
  token), the ringmaster hoinks back with everything the bozo needs to render.
- **zavatta** - the MCP server through which an agent joins as a bozo.
  [features/zavatta.md](features/zavatta.md). Avoid: bot, agent bridge.
- **channel push** - zavatta telling the agent unasked, through
  `notifications/claude/channel`, about a lane line, claude's reply or a
  dialog; coalesced every 2s, capped at 2000 chars, off with `--no-push`.
  [features/zavatta.md](features/zavatta.md#channel-push). Avoid: notification
  (MCP's generic word), webhook.
- **mirror** - the live xterm in the browser fed the pane's byte stream, seeded
  on join with the visible screen as libghostty formats it.

## Borrowed terms (kept as the tools name them)

- **pane** - claude's terminal: the PTY the ringmaster forked it under, and
  the libghostty terminal state fed from it. The word outlived tmux.
  [architecture/pane.md](architecture/pane.md). Avoid: window, tty.
- **session** - one shared claude, named by `-s` (default `c2c`), with its
  state dir `~/.c2c-conv/<session>/`. Not claude's own session, whose id is
  the `sessionId` a restart resumes.
- **pane state** - `dead`, `dialog`, `busy`, `prompt`, `unknown`: what the
  ringmaster reads off the terminal's rows. `copy-mode` is still in the wire
  type but nothing produces it now. [architecture/screen.md](architecture/screen.md).
- **hold reason** - a pane state, or `draft` / `error`: why the outbox head is
  not moving.
- **draft** - text in claude's input box that nobody has sent: with no attach,
  what a keypad or a yolo key left there.
- **ghost suggestion** - the dim suggested prompt claude paints into an empty
  box, told apart by the cells' faint flag. Not a draft. [architecture/screen.md](architecture/screen.md#ghost-suggestions).
- **transcript** - Claude Code's session JSONL under
  `~/.claude/projects/<cwd-slug>/`, the slug being the cwd with every character
  but letters, digits and dashes turned into a dash.
  [features/history.md](features/history.md).
- **uplink** - the single websocket from a ringmaster to a bigtop, dialed by a
  pump thread (`zig/src/uplink.zig`) so the loop never waits on a remote host.
- **quiet** - the pane having printed nothing for 300ms, which a delivery (up
  to 3s) and a key (up to 1s) wait for: claude draws a screen before it reads
  input. [architecture/pane.md](architecture/pane.md#the-startup-race).
- **parent session** - the Claude Code session c2c may be run from. Its markers
  (`CLAUDECODE`, `CLAUDE_CODE_SESSION_ID`, ...) are cleared before claude
  starts, or claude takes itself for a child and saves no transcript.
  [architecture/pane.md](architecture/pane.md#the-pty).
- **connection** - one bozo as the ringmaster sees it, whichever transport
  carries it (`Conn` in `zig/src/server.zig`). Trust is keyed by its id.
  Avoid: channel (that is Claude Code's, see channel push).
- **frame** - a websocket frame. [architecture/protocol.md](architecture/protocol.md).
