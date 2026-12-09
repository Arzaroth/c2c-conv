# TODO

What is left, and why each thing is worth doing. Grounded in the code as it
stands after the Zig server replaced the TS one and tmux.

Done in v0.4.1: a bigtop-only image; `host -- --resume` brings the f2f lane
back with the conversation, and the lane pages older lines from the ledger as
you scroll up; badges count only what you have not seen.

Done in v0.4.0: the server is one Zig binary on libghostty-vt
with the client embedded and no tmux, and 0.3.6's reserved rooms, waiting
bozos, `/clear` following, unsubmitted detection and full-screen scrollback
came across to it; the host is the whiteface; `c2c restart` resurrects claude
with `--resume`; zavatta pushes lane lines, replies and dialogs over Claude Code
channels and can dial `wss`; the container, CI and the bigtop deploy run the
binary. The drift items listed at v0.3.5 went with the TS server, and so did
0.3.6's duplicated bigtop startup: `src/transport/local.ts` and its `../` stripping (the client is now
served from an embedded table), the tmux integration test, the mode aliases
listed twice, the cloudflared resolution comment and the bigtop README's
`npm ci`.

How the code works is in [brain/BRAIN.md](brain/BRAIN.md). It keeps no
open-work list of its own, so there is one of it rather than two.

## Drift and small fixes

- [ ] The browser resets its retry to 500ms on every open, so bozos in a
      reserved room whose host crash-loops reconnect in lockstep at 500ms for
      as long as it flaps. Jitter, and only reset once the server answered.
- [ ] A browser waiting in a reserved room after its host left still shows the
      last session's roster and outbox until the host is back.
- [ ] std's TLS client rekeys its writing half when the bigtop asks for a
      KeyUpdate but never sends its own back, so the bigtop can no longer
      read the uplink (`zig/src/uplink.zig`). Rare: only on a server that
      requests one. Fix upstream or answer it in the pump.
- [ ] Reloading the bigtop's rooms file on SIGHUP, so adding a room or changing
      a key does not drop every other room.

## History labelled by bozo

**S.** The [ledger](brain/features/ledger.md) knows who sent each delivered
message and when it landed. Label the history panel's user turns with it.

*Risk.* Do not match on the transcript text: `normalize()` in
`zig/src/policy.zig` collapses whitespace before injection, so a turn and its
submission differ. Match on order and time from the `delivered` rows instead.

*Touches:* `zig/src/server.zig`, `zig/src/transcript.zig`, `web/client.ts`.

## `--cols` and `--rows`

**S.** Geometry is fixed at 200x50 in the server's `Config`, and there is no
flag. With the PTY in the server this is now only a flag and a resize: no
`window-size manual` to fight.

Fitting automatically to the smallest connected bozo is the larger version:
`TIOCSWINSZ` on the PTY, `Terminal.resize`, and a `resize` message to every
bozo.

*Touches:* `zig/src/cli.zig`, `zig/src/server.zig`, `zig/src/pty.zig`.

## Session replay

**L.** The server sees every byte claude prints. Timestamp them into a file
kept on stop, and `c2c replay` gives an asciinema-style playback: something to
hand to someone who was not there.

*Why.* The mirror is live-only. This is also the largest change in what the
product is, from "share a session" to "share what happened".

*Risk.* It holds everything that was ever on screen, secrets included.
Retention has to be opt-in, capped, and rolled rather than discarded.

*Touches:* `zig/src/server.zig` (`readPane`), `zig/src/cli.zig`, `web/`.

## Order

By value against effort:

1. History labelled by bozo
2. `--cols` / `--rows`
3. Replay
