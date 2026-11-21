# The gate

Two objects decide what reaches the pane. `Policy` decides **whether** a bozo
may send something; `Outbox` decides **when** it lands. Both live only in the
ringmaster and change only through the control dispatcher (the unix socket or a
whiteface), so a bozo can never self-promote.

## Policy

`zig/src/policy.zig`.

- **Modes.** `gallery` (default) and `yolo`. `asMode` takes the old spellings
  (`spectator` -> gallery, `ring` -> yolo) wherever a mode is named, `trust`
  and `--mode` included. `toggle` is resolved by the dispatcher before it
  reaches `setMode`.
- **Room default plus trust.** `mode` is the room default; `trust(id, mode)`
  pins one connection, `untrust` clears it (`default` or `clear` in the
  dispatcher), `forget` drops it on disconnect so nothing lingers for an id
  nobody holds. `modeFor(id)` is what every gate asks. Overrides are keyed by
  connection id, not name
  ([../decisions.md](../decisions.md#0009-trust-is-per-bozo-keyed-by-connection)).
- **`submit`** normalizes (every Unicode space JS's `\s` matches collapsed to
  one, so a newline cannot submit mid-message; then C0/C1 control characters
  and DEL stripped, because text reaches the PTY as raw bytes and under the
  kitty protocol `ESC[13u` is Enter, so even an approved message could carry
  keystrokes), ignores empty text, rejects past
  `MAX_TEXT` (8000, counted in UTF-16 units as the TS gate did). In yolo it
  returns `send`; in the gallery it adds a `Pending` (rejected past
  `MAX_PENDING`, 50) and returns `queued`.
- **`submitKey`** rejects anything outside `ALLOWED_KEYS` (arrows, Enter,
  Escape, Tab, BSpace, digits 1-9: no `C-c`, no control sequences) and refuses
  any key from a bozo not in yolo, unless the caller is the whiteface, which is
  the host and can always answer the pane.
- **Pending** entries are released by `approve`, `deny`, `approveAll`,
  `denyAll` (and `approve-next` / `deny-next` in the dispatcher). The
  dispatcher never approves into a full outbox: `approve` / `approve-next`
  refuse and leave the message pending, `approve-all` releases what fits,
  oldest first, and reports how many stay `pending`. `restore`
  re-normalizes and re-caps a snapshot's queue rather than trusting it.
- **Events** drive the broadcasts and the [ledger](../features/ledger.md):
  `queued` goes to the whiteface alone as `policy:queued`; `approved`,
  `denied`, `sent` and `key` are broadcast as `policy:*`; `mode` and `trust`
  reach each affected bozo as its own `policy:mode` and update the roster.

### Two channels

| | text | keys |
|---|---|---|
| pane at `prompt` | yes | yes |
| pane at `dialog` | **no**, held in the outbox | **yes**, that is the point |
| bozo in the gallery | queued for approval | **refused outright** |
| bozo in yolo | yes | yes |

Why: [../decisions.md](../decisions.md#0003-text-and-keys-are-two-channels-with-opposite-guards).
The gate is in the ringmaster, not the UI: a bozo opening its own websocket and
sending a raw key is refused the same. An allowed key is queued (at most 32,
`MAX_KEYS`, past that `too many keys waiting`), then encoded against the
terminal's modes and written once the pane is quiet
([pane.md](pane.md#the-startup-race)).

## The outbox

`zig/src/outbox.zig`. Everything the policy clears (`send` in yolo, `approve`
in the gallery) is added here; it is **the only writer of text to the pane**.

- No pump of its own: the server's loop drives it. `next()` hands out the head
  without changing it; `Server.deliver` runs the delivery steps
  ([screen.md](screen.md#the-injection-guard)), calls `begin()` to mark it
  `sending` only as its text is typed, and settles it with `finish`: `ok`, a
  `retry` with a `HoldReason`, or a `fail`. One thread, so "one writer" holds
  without a lock.
- A retry leaves the head `waiting` with its reason, broadcasting only when the
  reason changes, and the loop tries again 400ms later (`RETRY_MS`), forever.
  The reason shows on the first attempt; the TS drain mode waited up to 15s for
  a prompt before naming one.
- A fail (`dead`, `error`) drops the entry loudly: `policy:held` to everyone and
  a `failed` row in the ledger.
- Capped at `MAX_OUTBOX` (50), and nothing is released into it when full: a
  yolo send is refused with `rejected` / `outbox full`, and the host's approve
  commands keep the message pending (above).
- `cancel`, `cancelAll` and `bump` (to the front, behind a `sending` head)
  work on `waiting` entries, a held head included; only a `sending` one,
  already on the wire, is out of reach.
- The whole list is broadcast as `outbox` on every change, to everyone.
- **Modes** (`--outbox`): `drain` (default) waits for each turn to end, so order
  and cancellation stay ours; `through` types into a busy pane and lets claude
  queue it, faster, but nothing can be cancelled once it is in claude's queue.

Keys skip the outbox: they are single keystrokes and should not wait out a text
delivery, only the pane's quiet. User-facing detail:
[../features/outbox.md](../features/outbox.md).

## Sources

- `zig/src/policy.zig` (`Policy`, `asMode`, `normalize`, `utf16Len`,
  `ALLOWED_KEYS`, `MAX_TEXT`, `MAX_PENDING`, `MAX_BOZOS`)
- `zig/src/outbox.zig` (`Outbox`, `next`, `begin`, `finish`, `RETRY_MS`, `MAX_OUTBOX`)
- `zig/src/server.zig` (`onMessage`, `control`, `deliver`, `attempt`,
  `pressKeys`, `MAX_KEYS`, `onPolicyEvent`, `onOutboxEvent`)
