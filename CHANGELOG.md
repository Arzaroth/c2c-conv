# Changelog

All notable changes to this project are documented here.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).
Before 1.0, a minor bump marks a change that breaks an existing checkout rather
than adding to it.

## [Unreleased]

## [0.4.1] - 2026-12-09

### Added

- **A bigtop image.** `docker build --target bigtop` makes an image with the
  binary alone that runs `c2c bigtop` as an unprivileged user, and
  `mise run docker:bigtop` pushes it to `git.arzaroth.com/arzaroth/c2c-bigtop`.
  Both images build the binary for a baseline CPU, so they run on machines
  older than the one that built them. The full image is otherwise unchanged.
- **Older lane lines as you scroll up.** The f2f tab loads 100 more lines
  from the ledger each time you reach the top, back through the earlier runs
  of the same conversation.
- **`host --resume` brings the lane back.** Hosting with
  `-- --resume <session id>` refills the f2f lane with the last 200 lines of
  that conversation's runs. The ledger now records which claude session each
  run hosts (a `claude` row) and which earlier run a resumed one continues (a
  `resumed` row), and `c2c log` shows both; for an older ledger, the last run
  stands in.

### Fixed

- **The page could arrive cut off** over loopback, an ssh forward or a
  tunnel when the browser read slowly: the ringmaster dropped a finished HTTP
  response two seconds after it began rather than two seconds after the reader
  stopped taking bytes. Pages served by a bigtop were not affected.
- **The f2f and history badges counted the whole greeting** as unread on
  every join. They now count only what this browser has not shown you, per
  room; a first visit counts nothing.
- **A restart passed `--resume` twice** when the session was hosted with
  `-- --resume <id>`. `c2c host` now splits it off claude's arguments.

## [0.4.0] - 2026-11-23

The server is rewritten in Zig on ghostty's terminal core, and tmux is gone.
This breaks an existing checkout (decision 0013): there is no `c2c attach`
and no prefix keys any more, and `c2c` is now a binary built by
`mise run build`, not a node script.

### Changed

- **One binary, no tmux.** `zig/zig-out/bin/c2c` owns claude's terminal itself,
  reads the screen from libghostty's cells, and embeds the web client. Nothing
  to install to run it: no node, no tmux. node, pnpm and zig 0.17.1 are build
  tools, pinned in `mise.toml`. `mise run install` links the binary.
- **The host is the whiteface.** `c2c host` always prints the whiteface link,
  `c2c invite` reprints it, and `c2c ctl` and `c2c say` cover a shell. The tmux
  prefix keys, the status line and the tmux notices are gone with tmux.
- **0.3.6 carries over.** Reserved bigtop rooms and the room key, bozos waiting
  for their host, the history following a `/clear`, a message whose Enter did
  not send it failing as `unsubmitted` after one more Enter, and the scrollback
  saying when a full-screen pane kept nothing all work the same on the Zig
  server. One difference: an agent waiting in a reserved room now answers its
  MCP client meanwhile, its session tools saying the host is not there yet,
  rather than holding the client until the host comes. And with no host
  terminal any more, the `/clear` notice goes to every bozo rather than the
  host's tmux status line.
- **`c2c restart` resurrects.** claude ends with the old server and comes back
  as `claude --resume <session>`, its conversation intact, with the links,
  tunnel, lane and both queues kept as before. A running tool call and an open
  dialog are lost. Crash recovery works the same way.
- A held message names its reason on the first attempt; the drain outbox used
  to wait up to 15s before saying why.
- `c2c bigtop` is the same binary, with the client embedded: deploying one is
  copying a file, and it takes `-p` as well as `--port`. The container is
  built in three stages and carries no tmux and no source.
- **The invite says how to get in.** `c2c host`, `c2c invite` and
  `c2c restart` print every way a bozo can reach the session: the tunnel and
  bigtop links, an ssh forward to copy, LAN and tailnet addresses on a
  `0.0.0.0` bind, a rebind hint when tailscale is up, then the whiteface link.
  `c2c host` adds the outbox mode, how to `c2c say`, the yolo and wide-bind
  warnings, and a note when claude opens on a dialog.
- No message is released into a full outbox: `approve` and `approve-next` say
  the outbox is full and leave it held, and `approve-all` releases what fits,
  replying with how many stay pending.

### Added

- **Channel push for agents.** zavatta declares Claude Code's `claude/channel`
  capability and pushes lane lines from others, claude's replies and dialogs
  as they happen, coalesced to one notification every 2s. Off with
  `--no-push`. An agent used to hear of them only when it thought to ask.
- zavatta can join over `wss`, through a tunnel or bigtop link, and `--url`
  takes a raw bigtop `wss://host/bozo?room=R&t=T` as well as a browser link.
- `c2c invite` prints the whiteface link too, and `c2c attach` says what
  replaced it.

### Fixed

- Named keys are encoded for the terminal's current modes. claude turns on the
  kitty keyboard protocol once it reads input, and keys sent in the old
  encoding could arrive as text.
- Keys and deliveries wait for the pane to stop drawing first: claude draws
  its trust dialog before it reads input, and a key sent in that window was
  dropped, leaving Enter on `No, exit`. The wait is bounded (3s for a
  message, 1s for keys) so an animation cannot hold either, and at most 32
  keys queue for it.
- Control characters are stripped from bozo text. It reaches the pane as raw
  bytes, and under the kitty protocol `ESC[13u` is Enter, so a message, even
  an approved one, could carry keystrokes.
- History works for a session hosted from a directory with a dot in its path,
  a worktree included: the transcript's project directory is now named as
  Claude Code names it.
- Hosted from inside a Claude Code session, claude no longer takes itself for
  a child of it, which turned off its transcript: no history, no reply waits,
  no resume.
- `c2c host` refuses a bad `--mode` or `--outbox`, a short `--token`, a busy
  port and a `--bind` that is not an IPv4 address before it forks, each with
  a sentence. A busy port used to fail in the forked server, with only its log
  to say why.
- `ledger.sqlite` is created 0600 instead of under the umask.

### Removed

- `c2c attach`, the prefix keys and the tmux status line.
- The node server, the node bigtop (`dist/bigtop/server.js`) and the
  `c2c` entry in `package.json`.

## [0.3.6] - 2026-11-13

### Added

- **Reserved bigtop rooms.** `c2c bigtop --rooms FILE` serves only the rooms in
  a JSON file of room name to room key, and only a host presenting the key
  (`c2c host --room-key`, or `C2C_ROOM_KEY`) can claim one. A reserved room
  outlives its host, so a session running on one machine keeps a fixed address
  on another: with `--token` pinned the link never changes, and bozos who open
  it while the host is away wait and are let in when it comes back, in the
  browser and in zavatta alike. A bigtop without the file is unchanged.

### Fixed

- **A closed websocket lets go.** Closing one ended only its write side: the
  peer could keep it open forever, still read from, outside every map and cap,
  and a malformed frame sent after the close grew its buffer without bound. It
  now ignores its peer and is destroyed after a short grace.
- The browser shows the link as live once the ringmaster answers, not as soon as
  a socket opens.
- `c2c_scrollback` tells an agent when the pane is full screen and kept no
  history, rather than handing it the screen as if that were all of it.

- **The history follows a `/clear`.** The transcript was located once at startup
  and tailed for the life of the ringmaster. `/clear` keeps the pane, the pid
  and the descriptor and writes a new session id into it, so the file being
  read stopped growing: the history tab froze on the conversation from before
  the clear and never said why. The descriptor is now re-read on a timer, and a
  new session id swaps the stream over and empties the history first - what came
  before is not in claude's context any more, so showing it as the conversation
  says something about claude that is not true.
- **A message that never went in is no longer reported as sent.** The delivery
  path waited for the input box to go empty and then ignored the answer: when
  the box never emptied it returned success anyway, so the entry left the
  outbox, everybody was told it had been delivered, and the text sat in claude's
  prompt box as a draft nobody meant to leave. A stuck box is now noticed. If
  the text still in there is ours a second Enter finishes it, and if that fails
  too the entry fails loudly with the reason on every surface, text left in
  place, one keypress from going in.

- **The scrollback tab stops offering paging it cannot do.** It presented `top`,
  `page up`, `page down` and `bottom` over a buffer that was always exactly the
  visible pane, so the buttons and the scrollbar moved nothing and there was no
  way to tell that from a broken view. claude draws full screen, and tmux keeps
  no history for a pane on the alternate screen, so `capture-pane -S -5000`
  could only ever return what was already on screen - in every session c2c
  hosts, not just some. The snapshot now says what it is and greys out the
  paging; the conversation is in the **history** tab, which is built from the
  transcript and never depended on the pane.
- **`history-limit` is actually applied.** `set-option` ran against a tmux
  socket that did not exist yet, failed into a swallowed `catch`, and
  `new-session` then started the server on the tmux default of 2000. The 10000
  lines the code asked for had never reached a pane. Invisible until now
  because the alternate screen keeps none of them either, but it decided how
  far back any non-claude pane could reach.

## [0.3.5] - 2026-10-27

### Added

- **The ledger and `c2c log`.** The f2f lane, every message sent, held,
  released, dropped and delivered (with who sent it and its id), keys pressed,
  mode and trust changes, joins and leaves are recorded in
  `~/.c2c-conv/<session>/ledger.sqlite` and kept after stop. `c2c log` reads it,
  with `--f2f`, `--kind`, `--grep` and `-n`. Uses the SQLite built into node
  22.13 and later; off on older nodes. Capped at 200000 rows per session.
- **`c2c restart`** (alias `resume`) gives a running session a new ringmaster,
  after a hotfix or a crash. Every link handed out keeps working, the whiteface
  link and the cloudflared URL included, and the f2f lane, the held queue and
  the outbox come back with their ids. The state lives in `snapshot.json` in
  the state dir, rewritten on every change and removed on stop. Per-bozo trust
  is not kept: it belongs to a connection.
- **`c2c_scrollback`** for agents: the screen plus what scrolled off it, as
  plain text. An agent only had the visible screen before.
- **`c2c_history` pages.** Turns are numbered, a page says how many there are,
  and `before` reaches the older ones. Agents given a bare last 20 did not know
  there was more.

### Changed

- cloudflared runs detached and logs to `cloudflared.log` in the state dir, so
  a restart can hand it on. `c2c stop` kills one a crashed ringmaster left
  running.
- Zavatta reconnects when the ringmaster goes away and comes back, and exits
  only when the session says goodbye. It used to exit on any dropped socket,
  which took the agent's tools away for the rest of its run.
- `c2c_history`'s answer opens with a `turns N-M of T` line and numbers each
  turn (`#12 typed: ...`). Anything reading the old bare `typed:` / `claude:`
  lines will find the number in front.

### Fixed

- A one-line answer no longer hides the input box. After `/model`, its echo sat
  close enough to the bottom of the screen to be taken for the box, the pane
  read as neither idle nor busy, and every queued message waited with `the
  session is not at a prompt` until something else scrolled the echo away. The
  box is now the lowest prompt marker on screen.

## [0.3.4] - 2026-10-26

### Fixed

- A dialog hint left in the transcript no longer reads as a dialog. When a
  usage-limit countdown was cancelled, its `esc to cancel` line stayed on screen
  above an empty input box, the pane read as a dialog for as long as the line
  was visible, and every queued message waited behind it with nothing able to
  push the line off. The hint now counts only from the input box down, where a
  real dialog draws it.

## [0.3.3] - 2026-10-12

### Added

- **Per-bozo trust.** `c2c ctl trust <who> yolo|gallery|default` elevates one
  person to the ring, or pins one out of it, without moving the other
  twenty-nine. A pin holds when the room default goes the other way, which is
  the point of pinning to `gallery`. Trust belongs to the connection it was
  given to, not to a name, so it does not survive a reconnect - whoever comes
  back is in the gallery until the host says otherwise.
- **The circus.** A roster of who is in the tent: what each bozo may do, which
  way they got in, whether they hold the whiteface, and whether anyone is
  actually watching. `c2c ctl who` prints it, and the browser has it as a tab
  with a live count. For the whiteface each row carries the buttons with it -
  gallery, ring, default, kick - so a headless host hands out the ring from the
  same roster everybody else is reading.
- **Presence and typing in the f2f lane.** The lane says who else is in it and
  whether they are watching (a hidden tab, or a minute of nobody touching
  anything, reads as idle), shows who is typing, and draws a line at where you
  got to when you come back to it.
- The lane draws your own line the moment you send it and settles it when the
  ringmaster echoes it back. One that does not come back says so and offers to
  send it again rather than vanishing.
- `trust`, `kick` and `who` are whiteface commands now that a browser has a
  roster to pick a target from. `rotate` deliberately stays on the control
  socket: its reply is the only place the new link exists.
- `c2c_status` for the MCP bozo says who else is in the circus, and reports the
  room default when it differs from what the agent itself may do.

### Changed

- `policy:mode` on the wire means what THAT bozo may now do, rather than what
  the room does. The room default rides the roster instead.
- The tmux status line counts how many bozos are in the ring while the room is
  in the gallery, which in a gallery is the only thing that can act.
- `c2c ctl status` lists each bozo with its mode, whether it was trusted
  personally, whether it holds the whiteface and whether it is idle.
- The old mode spellings (`ring`, `spectator`) work wherever a mode is named,
  `trust` included.
- The design docs moved from `docs/` into `brain/`, a knowledge base with an
  index, one doc per subsystem and feature, a glossary and numbered decisions.
  Start at `brain/BRAIN.md`; anything linking to `docs/*.md` will not find it.

### Fixed

- Claude Code's dim suggested prompt in an empty input box no longer reads as
  the host's unsent draft. It is repainted after every turn, so every queued
  message used to pile up behind a line nobody typed until somebody cleared it.

## [0.3.2] - 2026-09-02

### Added

- `c2c_wait` for the MCP bozo: an agent can block until the session does
  something instead of asking for the screen in a loop. It waits for the turn
  to end with nothing of its own still queued, for a dialog, for a reply from
  claude, or for a line in the f2f lane. Bounded, and a wait that runs out
  reports that nothing happened rather than erroring.
- `c2c_status` says how many of the agent's own messages the host is still
  holding, which until now it had no way to see.
- **Revocation.** `c2c ctl rotate` mints a new token, puts everyone out and
  prints the new invite, so a link that has been shared too widely can be taken
  back without ending the claude session. It rotates the whiteface secret with
  it, since that one is separate and would otherwise survive. On a bigtop the
  room is reclaimed under the new token.
- `c2c ctl kick <id|name>` disconnects one bozo. It revokes nothing - they still
  hold a working link - and a name matching more than one bozo is refused rather
  than guessed at.

### Changed

- `c2c ctl status` lists bozos one per line with their id, which is what
  `c2c ctl kick` takes and what tells two bozos called `bozo` apart.

## [0.3.1] - 2026-09-02

### Added

- **The outbox.** Everything the gate clears now waits in a queue that
  delivers one message at a time, and waits for the session to finish the last
  turn before starting the next. It is broadcast to everyone, with each entry's
  place in the line and, when the head is blocked, why. The whiteface can pull
  one back out (`cancel`) or move one to the front (`bump`).
- `--outbox through`, which types into a working session and lets claude do the
  queueing in its own UI instead. Faster, and nothing can be cancelled once it
  is in. It relaxes only the busy case: a dialog still waits.
- **The f2f lane.** A chat surface between the clowns that never reaches
  claude: not gated, not queued, not transcribed, and with no code path from
  the lane to the pane. `c2c say` is the host's side of it, since the terminal
  has no panel, and a bozo's line arrives there as a tmux message.
- **The scrollback view.** A snapshot of the pane and everything that has
  scrolled off it, in its own tab, with paging and a refresh. tmux keeps 10000
  lines per pane now, which is the ceiling on how far back it reaches.
- `c2c_say` and `c2c_f2f` for the MCP bozo, so an agent in the room can hear
  and use the lane.
- `c2c ctl outbox|cancel ID|cancel-all|bump ID|say TEXT`, and the outbox in
  `c2c ctl status` and on the tmux status line.

### Changed

- A cleared message is no longer written to the pane directly. The outbox is
  the only writer, so serialisation is structural rather than a promise chain.
- Being blocked means "not yet" rather than "never": a message waits for as
  long as the pane needs, and the host is told the reason once per change of
  reason rather than once per attempt.
- The scrollback view is a second xterm fed snapshots, never the live stream.
  The mirror positions its cursor against a fixed grid, so scrolling it would
  put every later redraw a row out.

### Fixed

- A message cleared to send while claude was working was dropped after 15
  seconds, with a tmux notice and nothing else: the bozo had been told it went
  through, and the words then existed nowhere. Only a dead pane or a failed
  write loses a message now, and both are loud on every surface.
- `tmux display-message` expands `#{...}` formats, and most of what it carries
  is a bozo's name or a bozo's words. Hashes are doubled on the way in.

## [0.3.0] - 2026-09-02

### Changed

- The build needs `pnpm` and `vite` now. `pnpm-lock.yaml` replaces
  `package-lock.json`, `package.json` pins the package manager, and the mise
  `build` and `check` tasks call the package scripts rather than restating
  them. A new `deps` task runs `pnpm install`, so `mise run install` is the
  whole setup. A checkout that pulls and rebuilds with npm gets a missing
  command.
- vite bundles `web/` into `dist/web`: the page, the client and xterm as one
  hashed script and one stylesheet. The ringmaster and the bigtop serve that
  directory rather than `web/`, so a stale build answers 404 for every page
  until it is rebuilt.
- The web TypeScript config only type-checks; esbuild does the emit.
- The container image installs with a frozen lockfile, prunes for production,
  which empties `node_modules` since every dependency is a dev one, and drops
  the pnpm store.

### Removed

- The two `cdn.jsdelivr.net` tags in the page. xterm ships in the bundle, so a
  bozo's browser loads nothing from outside the session, and a bozo with no
  route out gets a mirror rather than a blank page.
- The hand-written `Terminal` declaration in `web/globals.d.ts`; the types come
  with the package.

### Fixed

- `c2c --version` inside the container image reported a `-dirty` revision for
  code identical to the commit: the entrypoint's executable bit was set at build
  time rather than tracked, and `npm prune` rewrote the lockfile on its way out.

## [0.2.0] - 2026-09-02

### Changed

- The source is TypeScript. `src/`, `bigtop/` and `test/` compile to `dist/`,
  and `bin` points at `dist/src/cli.js`, so a build step is mandatory. A
  `~/.local/bin/c2c` symlink that predates this gets ENOENT until
  `mise run install` is run again.
- Every mise task that runs code builds first, so there is no stale `dist/`
  trap.

### Added

- Shared protocol types in `types/protocol.d.ts`, used by the ringmaster, the
  bigtop, Zavatta and the browser client alike.
- `mise run check` type-checks both builds without emitting. The compiler is
  the lint step.

## [0.1.0] - 2026-09-02

The first release. Everything below arrived between the first commit and the
tag.

### Added

- **The mirror.** `c2c host` runs `claude` in a tmux session on a dedicated
  server (`-L c2c`), streams the pane's bytes through `pipe-pane` to every
  connected bozo, and renders them in a read-only xterm.js in the browser.
  Bozo messages are injected as real keystrokes, so the session records them
  as typed rather than through any wrapper.
- **Two modes.** `gallery` (the default) queues every bozo message for the
  host to release or drop; `yolo` sends it straight in. `spectator` and `ring`
  survive as aliases. The mode lives only in the ringmaster and changes only
  through host control, so a bozo cannot promote itself.
- **Host control without leaving the session.** `prefix+a` releases the next
  waiting message, `prefix+d` drops it, `prefix+y` toggles the mode, and a
  status bar shows the mode, the bozo count and what is waiting. `c2c ctl`
  does the same over a unix control socket: `status`, `list`, `mode`,
  `approve`, `deny`, `approve-next`, `deny-next`, `approve-all`, `deny-all`.
- **Three ways in.** A loopback http+websocket server for ssh forwarding; the
  bigtop, a rendezvous server with rooms for a host behind NAT
  (`--bigtop wss://... --room NAME`); and `--tunnel`, which spawns cloudflared
  and prints a public URL. The tunnel is a child of the ringmaster, so it dies
  with the session. An npm-installed cloudflared is used when one is present.
- **Dialogs from the gallery.** A keypad sends arrow keys, Enter, Escape, Tab
  and digits when the session is asking a question, in yolo mode.
- **History.** The ringmaster tails Claude Code's own session transcript and
  bozos get a history panel: every turn from the start, with tool calls named,
  including turns that predate their arrival.
- **Zavatta, the AI bozo.** An MCP server that joins over the ordinary bozo
  protocol with five tools: `screen`, `history`, `status`, `send`, `press`.
  It has no approve, deny or mode tool on purpose.
- **Headless sessions.** `--no-attach`, `--yolo` and `--mode` start a session
  nobody is attached to. A detached session mints a second link carrying a
  whiteface token: the whiteface runs the ring from the browser, with release,
  drop, the mode switch and the keypad in either mode. One holder at a time;
  the token stays valid so a dropped connection can reclaim the role.
- **A container.** `Dockerfile`, `compose.yaml` and an entrypoint that runs one
  headless session for the directory it is started from, mounts the host's
  login and project at their own paths, and turns `docker stop` into
  `c2c stop`.
- **Deploy configs** for the bigtop: a systemd unit, a Caddyfile and an nginx
  config that pass the websocket upgrade through and never time out an idle
  bozo.
- **Tooling.** mise tasks for install, test, check, host, local, bigtop,
  zavatta, status, invite, stop and the docker pair. `c2c --version` reports
  the release, the git revision and the checkout it runs from, marked `-dirty`
  when the tree has changes.
- A tmux integration suite that drives a real tmux server and pins the bugs
  that cost the most time: text injected into copy mode, bozo text read as a
  key name, bindings resolving the wrong session.
- The circus vocabulary: bigtop, ringmaster, bozo, whiteface, Zavatta, and
  HOINK for the greeting.

### Security

- Tokens are compared in constant time, and the bigtop requires them to be 8
  to 256 characters. Rooms are capped at 64 with names limited to 64 characters
  of `[\w.-]`.
- Bozo input is bounded: websocket frames at 1 MB including declared lengths
  and reassembled fragments, messages at 8000 characters, the pending queue at
  50, and bozos at 30.
- Static paths on both servers are resolved and checked against the web root
  rather than having `../` stripped.
- TLS certificate verification on the bigtop uplink is enforced, and failures
  are diagnosed rather than retried silently.
- A non-loopback `--bind` prints a warning; a headless session in yolo prints
  a stronger one, since the link is then the whole security boundary.
- The whiteface token is a separate secret from the share link, so handing
  someone the session does not hand them control of it, and every host action
  is checked in the ringmaster rather than the UI.
- Every text injection waits for an idle prompt and is held, with the host
  told why, when the pane is in a dialog, in copy mode, or holding the host's
  own unsent draft.
