# The f2f lane

*Farce-to-farce.* A chat lane between the clowns. Without it, every word a bozo
typed was a candidate prompt, so "wait, do not run that" either became a message
to claude or went unsaid.

**Nothing in the lane is injected, queued, gated or transcribed.** It has no code
path to the pane at all, and that is the specification
([../decisions.md](../decisions.md#0011-the-f2f-lane-has-no-code-path-to-the-pane)):
`zig/src/lane.zig` holds lines and imports nothing that could reach the PTY.

- **Browser.** The f2f tab (`web/lane.ts`), with an unread count on the tab
  that counts only lines newer than the newest one this browser has shown you
  in this room (`web/seen.ts`, in `localStorage`); a first visit counts none.
  The whiteface reads and writes the lane like any bozo.
- **Host shell.** `c2c say "..."` (or `c2c ctl say ...`) goes over the control
  socket and is marked `host`. A shell gets nothing pushed to it; the host reads
  the lane from the whiteface link, or after the fact with `c2c log --f2f`.
- **Agents.** `c2c_say` and `c2c_f2f` in [zavatta](zavatta.md), and lane lines
  from others are pushed to the agent unasked: an agent that cannot hear "wait"
  is the reason the lane exists.
- **History.** The ringmaster keeps the last 200 lines (`F2F_HISTORY`), each
  collapsed onto one line and capped at 2000 chars (`MAX_F2F_TEXT`); the hoink
  carries the last 50 (`F2F_GREETING`) so a late joiner sees the conversation.
  The lane survives a [restart](restart.md) and every line is in the
  [ledger](ledger.md). A `c2c host -- --resume <id>` after a stop refills it
  from the ledger with the last 200 lines of that conversation's runs
  (`ledger.runOf`, `ledger.lane`, `Server.laneFromLedger`); a host that resumes
  nothing starts with an empty lane.
- **Older lines.** Scrolling to the top of the tab asks for `f2f:older` with the
  oldest line's `at`, and the ringmaster answers 100 lines (`F2F_PAGE`) from the
  ledger, through the runs this one continues, with `more` while a full page
  came back. The cursor is inclusive because lines share a millisecond, so the
  client drops the lines it already holds and stops when a page adds none.
  Paged lines carry the ledger row id negated, never a live id.

## It knows who is in it

- **Presence.** The lane lists who else is here and whether they are watching,
  from the roster ([circus.md](circus.md)).
- **Typing.** Relayed as its own `typing` message to everyone but the typist,
  throttled at both ends (the ringmaster drops repeats within 2s) and timed out
  by the receiver, never kept as state.
- **Where you got to.** A line marks the last message you saw when you come back
  to the tab.
- **Your own line first.** The browser gives each line it sends a nonce and draws
  it at once; it settles when the ringmaster's broadcast echoes the nonce. One
  that does not come back is marked and offers a resend rather than vanishing.
  The nonce goes out with the broadcast and everyone else ignores it: one frame
  beats one frame each.

## Sources

- `zig/src/lane.zig` (`Lane`, `MAX_F2F_TEXT`, `F2F_HISTORY`)
- `zig/src/server.zig` (`onMessage` `f2f` / `typing` / `f2f:older`, `sendOlder`, `control` `say`, `F2F_GREETING`, `F2F_PAGE`, `TYPING_MS`), `zig/src/cli.zig` (`say`)
- `web/lane.ts` (`SETTLE_MS`, `TYPING_MS`, `TYPING_EVERY_MS`, `GROUP_MS`, `laneOlder`), `web/seen.ts`
- `test/conformance.test.ts` ("the f2f lane reaches the other clowns and never claude", "typing reaches the others and not the typist")
