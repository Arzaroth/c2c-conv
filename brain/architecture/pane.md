# The pane

What tmux used to own, the server now does itself: claude's PTY, the terminal
state the outbox reads, the encoding of keys, and the bytes a bozo's mirror is
seeded with. Why: [../decisions.md](../decisions.md#0016-a-zig-server-on-libghostty-vt-replaces-node-and-tmux).
How the screen is read for state and drafts is [screen.md](screen.md).

## The PTY

`Pty.spawnIn` (`zig/src/pty.zig`) is one `forkpty` at 200x50 (`Config.cols` /
`rows`, no flag sets them yet). The child `chdir`s to `--cwd` (exit 126 when it
cannot), sets `TERM=xterm-256color` and `COLORTERM=truecolor`, unsets `TMUX`
and the variables a Claude Code session leaves for its children
(`PARENT_SESSION`: `CLAUDECODE`, `CLAUDE_CODE_SESSION_ID`, ...), and `execvp`s
`claude` plus everything after `--`, as an argv rather than a shell string
(exit 127 when claude is not on PATH). Run from inside a claude session, the
shared claude otherwise took itself for a child: no transcript, so no history,
and no session descriptor, so a restart could not resume it. The master is
nonblocking and close-on-exec, so cloudflared never inherits it.

- **Writes** loop through `EAGAIN`, polling for room up to 100 times, and fail
  loudly past that: a write that fails is the outbox's `error`, the one
  non-retryable outcome besides `dead`.
- **Death.** A read of 0 or a hard error, or `waitpid` reaping the child each
  tick, sets the state to `dead`. The server does not exit on it: the last
  screen stays up and every message fails as `dead` until `c2c stop`.
- **Shutdown** sends `SIGHUP`, waits up to a second, then `SIGKILL`.

There is no attach, no prefix key, no status line and no `display-message`
([../decisions.md](../decisions.md#0017-no-attach-the-host-is-the-whiteface)):
the host is the [whiteface](../features/whiteface.md) plus `c2c ctl`.

## The terminal

Every PTY read goes three ways in `Server.readPane` (`zig/src/server.zig`): into
libghostty-vt's `vt.Terminal` through its stream, out to every bozo as a binary
frame (one `bin` envelope per bigtop bozo), and into `last_output`, which the
quiet wait below reads. Nothing is written to disk: there is no `pane.raw`, so
there is no rotation and no gap to reseed over. The terminal keeps up to 10MB
of scrollback (`max_scrollback_bytes`).

libghostty is pinned to `vt-1.0.1` by hash in `zig/build.zig.zon`.

### Answering claude's queries

claude asks its terminal questions at start (device attributes, version) and
does not start until they are answered. tmux used to answer for it. The stream
handler's effects do now: `write_pty` sends libghostty's replies back into the
PTY, `device_attributes` returns the defaults, `xtversion` says `c2c`.

## Keys

`keys.encode` (`zig/src/keys.zig`) maps a key name to libghostty's
`input.encodeKey`, encoded against the terminal's current modes. A fixed table
is wrong twice over: claude turns on cursor-key application mode, so Down is
`ESC O B` rather than `ESC [ B`, and it pushes the kitty keyboard protocol once
it reads input, after which a `C-u` sent as `0x15` is typed as a literal `u`.
The Enter that ends a delivery goes through the same encoder.

The table also names `C-c`, `C-u` and `BTab` for `c2c spike`; what a bozo may
send is the gate's `ALLOWED_KEYS`, and a unit test checks every one of those
has an encoding ([gate.md](gate.md#policy)).

Text is not a key: a delivery writes the normalized text bytes as they are,
then the encoded Enter, so a bozo typing `C-u` sends three characters. Because
the bytes go in raw, `normalize` strips C0/C1 controls and DEL from bozo text:
under the kitty protocol `ESC[13u` is Enter, and a message could otherwise carry
keystrokes ([gate.md](gate.md#policy)).

## What a bozo is seeded with

- **The mirror.** `screen.mirror` runs libghostty's `ScreenFormatter` over the
  visible screen, emitting VT (text plus SGR, trimmed), and the cursor goes
  beside it in the `screen` message. A joining bozo gets it before the stream,
  so the stream lands on a grid that matches; `refresh` asks again. A unit test
  replays the mirror into a second terminal and checks both read the same.
- **Scrollback.** `screen.scrollback` formats the screen with its history and
  keeps the `lines` asked for above the screen (5000 by default, at most 10000
  per request) plus the screen's own rows
  ([../features/scrollback.md](../features/scrollback.md)).

The geometry never changes after start: nothing attaches, so `resize` is never
sent.

## The startup race

claude draws its first screen, the workspace-trust dialog included, before it
reads input, and tmux's latency used to hide that window. A key sent in it is
dropped; a Down lost there makes the next Enter pick `No, exit`. So both wait
for the pane to stop drawing (300ms with no output, `QUIET_MS`), and both are
bounded, because a UI that never stops animating must not hold them forever:

- **A delivery** at `prompt` checks every 50ms and goes anyway after 3s
  (`QUIET_MAX_MS`).
- **Keys** are queued in order (`keys_queued`, at most 32, `MAX_KEYS`; past
  that a key is `key:refused` with `too many keys waiting`) and pressed together
  once the pane is quiet or the oldest has waited 1s (`KEY_QUIET_MAX_MS`). Each
  is encoded when pressed, against the modes claude has set by then.

The draft and dialog guards are in [screen.md](screen.md#the-injection-guard).

## What went away with tmux

The traps the old `CLAUDE.md` rules guarded have no counterpart: bindings that
print into a view-mode pane, copy mode (`copy-mode` survives only as a wire
value no state produces), `#{...}` expansion in `display-message`,
`history-limit` set too late, server-global key tables, the host's `.tmux.conf`.

## Sources

- `zig/src/pty.zig` (`Pty.spawnIn`, `PARENT_SESSION`), `zig/src/keys.zig`, `zig/src/screen.zig` (`mirror`, `scrollback`)
- `zig/src/server.zig` (`Server.run`, `readPane`, `checkChild`, `paneDied`,
  `shutdown`, `writePty`, `deviceAttributes`, `xtversion`, `sendScreen`, `pressKeys`,
  `QUIET_MS`, `QUIET_MAX_MS`, `KEY_QUIET_MAX_MS`, `MAX_KEYS`)
- `zig/src/spike.zig`, `zig/build.zig.zon`
