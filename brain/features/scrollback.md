# Scrollback

The mirror is the pane, and the pane is what fits on screen. The **scrollback**
tab is a snapshot of the pane plus whatever the server's terminal kept above it,
which you can scroll, page and refresh. Against claude that is nothing: claude
draws full screen, on the alternate screen, which keeps no history.

## A snapshot, not a surface

The mirror renders a byte stream that positions its cursor relative to a fixed
grid, which is why the live xterm has `scrollback: 0`: scrolling it would put
every later redraw a row off. So the scrollback view is a second xterm, fed the
screen plus the `lines` of history above it, formatted as VT by libghostty, on
request (`scrollback` message) and nothing else: the reply carries `lines` asked
plus the screen's rows, counted the way `capture-pane -S` counted them. It goes
stale the moment it arrives, which is honest; `refresh` takes another. The
ringmaster uses `DEFAULT_SCROLLBACK` (5000) lines when the request names none.

Zavatta asks with the same message (500 lines above the screen unless the agent
names another number) and gets it as plain text from `c2c_scrollback`
([zavatta.md](zavatta.md)).

## How far back

Each reply says how much of it is above the fold: `history` (rows scrolled off
the active screen) and `alternate` (`screen.history`). On the alternate screen
`history` is 0 however many lines were asked for, so the snapshot is only ever
the pane again. The web tab then says the pane is all there is and points at the
history tab, and greys out the paging buttons rather than offering ones with
nothing to move; zavatta opens its answer with `FULL_SCREEN_NOTE`.

The ringmaster's own terminal keeps up to 10MB of scrollback, and a request is
capped at `HISTORY_LIMIT` (10000) lines above the screen
([../architecture/pane.md](../architecture/pane.md)). The history lives in the
server, so after a [restart](restart.md) it holds only what the resumed claude
has drawn since; the history tab still has the whole conversation.

## Sources

- `zig/src/screen.zig` (`scrollback`, `history`), `zig/src/zavatta.zig` (`SCROLLBACK_LINES`, `FULL_SCREEN_NOTE`)
- `zig/src/server.zig` (`onMessage` `scrollback`, `DEFAULT_SCROLLBACK`, `HISTORY_LIMIT`, `max_scrollback_bytes` in `run`)
- `web/client.ts` (scrollback panel, `applyScrollback`, the mirror's `scrollback: 0`)
- `test/conformance.test.ts` ("scrollback reaches past the visible pane", "scrollback says when a full-screen pane kept no history")
