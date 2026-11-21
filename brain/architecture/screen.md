# Reading the screen

Pane state and the host's draft both come from libghostty's cells
([pane.md](pane.md)). `classify` and `readPromptBox` in `zig/src/screen.zig`
are pure functions over rows of text with their own tests beside them, because
every subtlety here was found the hard way.

## Two views of the rows

`screen.snapshot` walks the active screen once and builds two arrays of lines,
trailing blanks trimmed:

- **`plain`**: every glyph. Feeds `classify`, so state detection matches
  phrases in text, never in escape sequences.
- **`typed`**: the same, with faint cells blanked. Feeds `readPromptBox`, so a
  draft is only what was typed (see the ghost suggestion below).

Unicode spaces a JS `trim()` would strip (NBSP, the U+2000 block, U+3000, ...)
are read as spaces. claude draws its cursor in the empty box as a no-break
space; a port that stripped only ASCII spaces read every idle prompt as a draft.

## Pane states

`readState` returns, in order of precedence:

| State | How |
|---|---|
| `dead` | claude's process is gone ([pane.md](pane.md#the-pty)) |
| `dialog` | `Enter to confirm` or `Esc to cancel / reject / go back` from the input box's top rule down, or anywhere when no box is drawn. Above the box it is transcript: a cancelled usage-limit countdown leaves `esc to cancel` there and once wedged the outbox |
| `busy` | `esc to interrupt` anywhere: a turn is running |
| `prompt` | `readPromptBox` finds an input box |
| `unknown` | none of the above |

Matching ignores case. `copy-mode` is still a `PaneState` on the wire for the
client's sake; nothing produces it.

The loop re-reads the state at most every 100ms and only after the pane printed
something, and broadcasts a change as `state`; the browser shows the
[keypad](../features/keypad.md) on `dialog`.

## readPromptBox

- **The footer is not a signal.** It reads `? for shortcuts` when idle and
  disappears as soon as the host types, so footer-keyed detection reports
  `unknown` for any drafted pane. The box is found structurally: a `❯` line in
  the last 6 rows, directly under a rule of at least 20 `─`.
- **Submitted turns are echoed with the same marker.** A bare-marker scan finds
  the last submitted message and reports it as a draft. The rule above is what
  tells them apart, and the lowest marker in the window is the one checked: a
  slash command's echo is short enough to share the window with the box, and
  taking the first marker read the pane as `unknown` and held the outbox for
  good.
- **No input box is `null`, not `""`.** The box vanishes during redraws;
  conflating that with empty is what made the settle step necessary.

### Ghost suggestions

claude paints a suggested prompt into the empty box in dim text (SGR 2), which
tab accepts. Nobody typed it and it is repainted after every turn, so reading
it as a draft wedged every queued message behind a line nobody wrote. The
characters are identical; only the style differs. The cell's faint flag is the
whole test, so the `typed` view blanks faint cells, and text typed before a
suggestion appeared survives it.

## The injection guard

Text plus Enter typed into a pane showing a modal types into nothing and then
confirms whatever option is highlighted. Found in the first end-to-end run: an
approved bozo message arrived while the workspace-trust dialog was up, and the
trailing Enter selected `No, exit` and killed the session. The same mechanism
would let an innocuous message confirm a permission prompt, which would defeat
the gallery.

So every text write is a step of the delivery state machine in
`Server.deliver` / `attempt` ([gate.md](gate.md#the-outbox)):

1. **Wait for a prompt.** Anything but `prompt` is a hold with the state as
   its reason. In `through`, `busy` is accepted too (claude queues what is
   typed mid-turn); a dialog never is.
2. **Wait for quiet.** At `prompt`, the pane must have printed nothing for
   300ms: claude draws before it reads ([pane.md](pane.md#the-startup-race)).
   The wait is capped at 3s (`QUIET_MAX_MS`), then the delivery goes anyway.
3. **The draft guard.** A non-empty box means the host (through the whiteface
   keypad, now that nobody attaches) has an unsent draft, and typing would
   splice bozo words into it: a hold with reason `draft`. In `drain` a missing
   box is a draft too; in `through` only a box actually drawn with text in it
   blocks, because a busy session may not draw one.
4. **Type** (the head is marked going in only now, so a held one stays
   cancellable), then Enter 150ms later, then **settle**: the next message would
   otherwise catch this one mid-render and be held as a phantom draft. Settle
   reads the box from 250ms after Enter, every 150ms, until it is empty twice
   running, and gives up
   (counting the message as sent) after 5s, 1.5s in `through`.

A hold reaches the outbox entry on the first attempt and is retried every
400ms. A dead pane or a failed write drops the head loudly.

What stays unhandled: the whiteface pressing a key in the instant a delivery
lands. Keys skip this machine; they share only the quiet wait, in their own
queue ([pane.md](pane.md#the-startup-race)).

## Sources

- `zig/src/screen.zig` (`snapshot`, `isBlank`, `classify`, `readPromptBox`,
  `promptBoxLine`, the tests at the bottom)
- `zig/src/server.zig` (`readState`, `readDraft`, `refreshState`, `deliver`,
  `attempt`, `retry`, `settleHead`, `STATE_EVERY_MS`, `QUIET_MS`, `QUIET_MAX_MS`)
- `test/conformance.test.ts` (dialog, draft, dim suggestion, through mode)
