# c2c-conv

Share one interactive Claude Code session with other people: they watch the
pane in a browser and, when the host lets them, type into it as genuine human
input. The server is one Zig binary (`zig/`) on ghostty's terminal core; the
browser client is TypeScript (`web/`), embedded into the binary. How it works
is in `brain/` (start at `brain/BRAIN.md`); this file holds the rules a change
can break, each with the incident behind it.

## Develop

```bash
mise run check    # type-check web/ and the suite, compile the server
mise run test     # build, zig unit tests, then the conformance suite on the binary
mise run local    # share a session here, loopback only
```

Work lands on `master` as layered `[<branch>] type(scope): ...` commits. Pushing
is the user's call. Releases: the `release` skill; a finished branch: the
`feature-treatment` skill.

## The gate is in the server

Every check on what a bozo may do (`Policy.submit`, `Policy.submitKey` in
`zig/src/policy.zig`, `WHITEFACE_COMMANDS` and the whiteface claim in
`zig/src/server.zig`) runs in the server, never only in `web/`. A bozo can open
its own websocket and send anything the protocol declares, so a UI that hides a
button guards nothing. Keys are refused in the gallery for everyone but the
whiteface. Zavatta exposes no approve, deny, mode, trust or whiteface tool: an
agent that could release its own messages collapses the gate
(`brain/decisions.md` 0010). A new control command decides explicitly whether
it belongs in `WHITEFACE_COMMANDS`; `status` (carries the links), `stop`,
`handover`, `rotate` (its reply is the only copy of the new link) and `say` do
not.

## Writing to the pane

The outbox is the only writer of text to the pane. Nothing writes text to the
PTY outside the delivery steps in `server.zig` (`attempt`, `deliver`), which
wait for a prompt, wait until the pane has printed nothing for 300ms (3s at
most, or an animating UI would hold the outbox for good), refuse to type over a
draft, and settle after each send. An approved message once arrived
while the workspace-trust dialog was up; its trailing Enter picked `No, exit`
and killed the session. The pane spike hit the same dialog from the other side:
claude draws it before it reads input, so a Down sent at once was dropped and
the next Enter picked `No, exit` again. That is what the quiet wait is for, and
why keys queue behind it too (1s at most, 32 waiting). A
cleared message is never dropped for being busy: it waits with its reason on its
outbox entry. Only a dead pane, a failed write or a full outbox loses one,
loudly (`zig/src/outbox.zig` tests, `test/conformance.test.ts`).

Bozo text goes to the PTY as bytes and is never read as a key name; keys are
only the names in `ALLOWED_KEYS`, encoded by `zig/src/keys.zig`. `normalize()`
collapses newlines and drops every control character before anything is
queued: under the kitty protocol `ESC[13u` is Enter, so a message the host
approved could otherwise carry keystrokes it never showed. A message is never
released into a full outbox: approving one is refused and it stays held.

## Reading the pane

State comes from libghostty's cells (`zig/src/screen.zig`), never a byte
stream. The draft is read with faint cells dropped: claude paints a dim
suggestion into the empty box, and reading it as a draft wedged every queued
message behind a line nobody typed. claude draws its cursor in the empty box as
a no-break space, which must read as blank: the TS server only got that right
because JS `trim()` strips every Unicode space. The input box is found
structurally (a `❯` under a rule, near the bottom), never by the footer or a
bare marker.

## The PTY and the terminal

- claude's terminal queries are answered (`write_pty`, `device_attributes`):
  without the answers claude does not start.
- Named keys go through libghostty's encoder with the terminal's current modes.
  claude pushes the kitty keyboard protocol once it reads input, and a C-u sent
  as `0x15` after that was typed as a literal `u`.
- The forked server builds its own `std.Io.Threaded`: the parent's pool does
  not survive `fork`, and the first name lookup (the bigtop uplink) waited for
  its workers forever.
- The server is one `poll()` loop over libc, no threads, so "one writer" holds
  without a lock. The only threads are the uplink's pump (blocking TCP and TLS
  relayed over a socketpair), one per connection and both directions on it:
  std's TLS client rekeys its writing half from inside a read on a KeyUpdate.
  Never call a blocking std I/O function from the loop.

## A restart resurrects the session

`c2c restart` moves a session to a new server through `snapshot.json`
(`brain/features/restart.md`, decision 0018). claude dies with the old server
and comes back as `claude --resume <session>`, so the session id has to be in
the snapshot: it is read from the descriptor claude writes at start
(`~/.claude/sessions/<pid>.json`), not from the transcript, which only appears
with the first message; a restart before anyone spoke once came back with no
conversation. State a bozo would miss on reconnect goes in `Snapshot` and is
restored; per-bozo trust never does. A real stop kills cloudflared and removes
the snapshot; only a handover leaves the tunnel, and SIGTERM is a real stop. A
message typed into the pane and not yet confirmed stays out of the snapshot, or
the next server types it twice.

## The ledger is a record, never a path

`ledger.sqlite` (`brain/features/ledger.md`) is written by the server as things
happen and read by `c2c log`, and for the lane only: once at start by a host
that resumes a conversation, and on a bozo's `f2f:older` to page past what the
lane holds (`brain/decisions.md` 0022). Nothing waits on
it: `Ledger.record` never fails and opening or reading it never fails the
session, because a full disk must cost the record, not the session. It never
holds the token.

## The f2f lane never reaches the pane

Not a flag on the submit path: `zig/src/lane.zig` holds lines and nothing else,
and the server's f2f handler never touches the outbox or the PTY. Keep it that
way (`brain/decisions.md` 0011).

## Anything a bozo can grow is capped

Frames, text, the pending queue, the outbox, the lane, bozos per session and per
room, bigtop rooms, request headers, control lines, each connection's send
backlog. A new collection a bozo can add to gets a cap and a row in
`brain/architecture/protocol.md`'s limits table.

## A reserved room's host proves itself with the room key

Never the token: every bozo holds it, a kicked one included, and a reserved
room spends time with nobody on the host side (`brain/decisions.md` 0021). The
bigtop detaches every bozo it closes from the room before closing it: the TS
bigtop once reported waiting bozos it was dropping to the host that had just
arrived, as a `leave` for someone who never joined.

## The wire

`types/protocol.d.ts` is the one contract: `web/` compiles against it and the
Zig server mirrors it by hand, so a new message is declared there, built and
checked in `server.zig`, handled by `web/`, zavatta and the bigtop where they
see it, and covered by a conformance scenario. The conformance suite is how
drift is caught; it imports nothing from the server. The bigtop passes bozo
traffic through, re-serialised but unchanged; there is one client. Old
spellings (`spectator`, `ring`, `broker`, `--broker`) keep working, in
`policy.asMode` and `main.zig`.

## One binary, nothing to install

Libraries are compiled in, vendored and pinned by hash in `zig/build.zig.zon`
(libghostty-vt, the SQLite amalgamation), and `web/` is embedded; nothing is
fetched at runtime and a bozo's browser loads nothing from a CDN. node and pnpm
are build and test tools only. A new compiled-in library is a decision for
`brain/decisions.md` (0019), not a convenience.

## Zig

zig is pinned to 0.17.1 in `mise.toml` and libghostty-vt needs it; its std is
still moving, so OS calls go through libc via the translate-c module
(`zig/src/c.h`) rather than `std.posix`. Unit tests use the testing allocator,
so a leak fails them. zig caches what `build.zig` computes, so a file it reads
to configure the build is declared (`dependOnFileContents`,
`dependOnDirectoryContents`): before that, bumping `package.json` left the
binary printing the old version.

## The brain (knowledge base)

`brain/` is the committed knowledge base describing how the app works:
architecture, features, decisions, glossary. It exists so a developer or AI can
understand the app **without reading the source**. `brain/BRAIN.md` is the entry
index - it links to the `architecture/` and `features/` sub-indexes, which link
to leaf docs. Read it before hunting for where something lives, and navigate via
the indexes rather than grepping the whole tree. The `brain` skill has the full
navigate / maintain / audit checklist.

- It is load-bearing: keep it TRUE to the code. When a change makes a brain doc
  wrong, fix the doc in the same change, as its own docs layer.
- The code is the source of truth. If the brain disagrees with reality, reality
  wins: correct the brain.
- New feature -> add `brain/features/<name>.md`, plus a row in
  `brain/features/index.md` and the features table in `brain/BRAIN.md`. New
  cross-cutting tech or subsystem -> add or update a `brain/architecture/*.md`.
- Capture the WHY in `brain/decisions.md` and new terms in `brain/glossary.md` as
  they happen - decisions not written down are lost.
- Don't restate code: link to source paths and cross-link sibling docs with
  relative markdown links. Match the existing dense, skimmable style, no
  em-dashes.
