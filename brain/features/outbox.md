# The outbox

Being cleared to send is not being sent. Everything past the gate (straight
through in yolo, or released by the host in the gallery) lands in the outbox,
which delivers one message at a time and waits for the session to be free.

Everyone sees it (the `outbox` message, on every change), with their own place
in the line and why the head is not moving. The whiteface can pull one back
(`cancel`, `cancel-all`) or move one to the front (`bump`); so can
`c2c ctl outbox|cancel|cancel-all|bump`. A head that is only held (waiting with
a reason) can still be cancelled; only the one whose text is actually being
typed cannot (`o4 is already going in`).

The outbox holds 50 (`MAX_OUTBOX`), and nothing is ever released into a full
one: a yolo send is refused to its sender as `outbox full`, `approve` and
`approve-next` are refused with `the outbox is full (50): #N stays held until it
drains` and the message stays pending, and `approve-all` releases as many as
fit, oldest first, replying with `approved` and how many stay `pending`.

## Delivering one

For the head of the queue, the ringmaster's loop:

1. holds with the pane state as its reason unless it is `prompt`;
2. waits until the pane has printed nothing for 300ms (`QUIET_MS`), because
   claude draws a screen before it reads input, but at most 3s
   (`QUIET_MAX_MS`), so an animation that never stops does not hold the queue;
3. holds with `draft` if the box has anything typed in it;
4. marks the head as going in (`Outbox.begin`), types the text, sends Enter
   150ms later, and settles once the box reads empty twice running;
5. if 5s pass and the box still holds the head of the text (`screen.boxHolds`,
   whitespace ignored), the Enter did not send it: one more bare Enter and
   another 5s. Still there, or something else in the box, and it fails as
   `unsubmitted` (`unsettled`). Retrying instead would read our own text as a
   draft and hold behind it forever, and reporting it sent is the failure the
   outbox exists to prevent. The second Enter only goes in at a prompt: a
   dialog can sit under a box still showing our text, and an Enter there
   confirms its highlighted option. A box that cannot be found fails too, as
   in 0.3.6; through mode settles as before.

A hold is retried every 400ms (`RETRY_MS`); the head stays `waiting` with its
reason and is broadcast only when that reason changes. The reason shows on the
first attempt: the TS server's drain mode waited up to 15s for a prompt before
naming a block. The gate collapsed the text onto one line and stripped control
characters before it got here, so a newline never splits a message into turns
and no escape sequence goes in as a keystroke. Keys from the keypad wait for the
same quiet in their own queue ([keypad.md](keypad.md)). Mechanics:
[../architecture/gate.md](../architecture/gate.md#the-outbox).

## Why a message is waiting

The reason sits on the head's `outbox` entry, kept across retries:

| reason | | clears when |
|---|---|---|
| `busy` | the session is still working | the turn ends (in `through`, it goes in anyway) |
| `draft` | something is typed in the prompt box, and injecting would splice into it | it is sent or cleared |
| `dialog` | the text would go nowhere and the Enter would confirm the highlighted option | someone answers the dialog ([keypad.md](keypad.md)) |
| `unknown` | the screen matched nothing known | the pane shows a prompt again |

With no attach, a draft is whatever the whiteface's keypad or a yolo key left in
the box, rather than a host at a terminal. Nobody has to resend: the queue
drains on its own. Only a dead pane (`dead`), a failed write (`error`) or an
Enter that never sent the text (`unsubmitted`, left in the box for the keypad's
Enter) loses a message, as `policy:held` to everyone and a `failed` row in the
[ledger](ledger.md).

A dim suggested prompt in an empty box is not a draft and does not hold anything
([../architecture/screen.md](../architecture/screen.md#ghost-suggestions)).
The workspace-trust incident is why `dialog` holds: an approved message once
arrived with that dialog up, and its trailing Enter picked `No, exit`.

## drain and through

`c2c host --outbox drain` (default) waits for each turn to end before the next
message, so the order and cancellation stay with c2c. `--outbox through` types
into a working session and lets claude queue it in its own UI: faster, but
nothing can be cancelled once it is in. A busy session may not draw the box at
all, so in `through` only a draft actually on screen holds; a dialog still
does, and the settle gives up after 1.5s rather than 5s.

Why it exists: [../decisions.md](../decisions.md#0004-a-cleared-message-is-never-dropped-for-being-busy).

## Sources

- `zig/src/outbox.zig` (`Outbox`, `next`, `begin`, `finish`, `cancel`, `MAX_OUTBOX`, `RETRY_MS`, `HoldReason`)
- `zig/src/screen.zig` (`boxHolds`)
- `zig/src/server.zig` (`deliver`, `attempt`, `unsettled`, `retry`, `settleHead`, `onOutboxEvent`, `holdText`, `QUIET_MS`, `QUIET_MAX_MS`, the `approve*` control commands)
- `web/client.ts` (outbox strip)
- `test/conformance.test.ts` ("a message waits out a dialog instead of answering it", "a message never types over the host draft", "in through mode a message goes into a busy session", "a message is never released into a full outbox", "an Enter that did not send is pressed once more, then the message fails loudly")
