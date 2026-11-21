# The keypad

Claude asks things with arrow-key menus: permission prompts, `/model`, plan
approval, the workspace-trust dialog. When the pane state becomes `dialog`
([../architecture/screen.md](../architecture/screen.md#pane-states)) the browser
shows a keypad so a bozo can drive the menu rather than watch their text sit
held.

- The ringmaster accepts only `ALLOWED_KEYS`: arrows, Enter, Escape, Tab,
  `BSpace`, digits 1-9. Anything else is `key:refused` with `unknown key`, so no
  `C-c` and no control sequences. The browser keypad offers the arrows, 1-3,
  Enter and Esc.
- **The gallery cannot answer.** The ringmaster refuses the key (`key:refused`,
  reason `gallery`), not just the UI: answering a permission dialog is a side
  effect, and gallery means no side effects.
- Yolo bozos and **the whiteface in either mode** may press keys: the whiteface is
  the host, and since there is no attach it is how the host answers the trust
  dialog or a permission prompt ([whiteface.md](whiteface.md)).
- Keys bypass the [outbox](outbox.md): a keystroke should not wait out a queued
  text injection. Each one is recorded in the [ledger](ledger.md).
- **They do wait for the pane to go quiet.** claude draws a dialog before it
  reads input and drops a key sent in between, so keys queue in order and are
  pressed once the pane has drawn nothing for 300ms, or after 1s at most
  (`KEY_QUIET_MAX_MS`). At most 32 wait (`MAX_KEYS`); past that a key is
  `key:refused` with `too many keys waiting`
  ([../architecture/pane.md](../architecture/pane.md#the-startup-race)).
- **Encoded against claude's terminal modes.** A key name goes through
  libghostty's encoder with the pane's current modes when it is pressed, not
  when it arrives, because claude turns on
  cursor-key application mode and the kitty keyboard protocol: a fixed table
  sent `0x15` for C-u, which kitty mode reads as a literal `u`
  ([../architecture/pane.md](../architecture/pane.md)).

Why text and keys are separate channels:
[../decisions.md](../decisions.md#0003-text-and-keys-are-two-channels-with-opposite-guards).

## Sources

- `zig/src/policy.zig` (`submitKey`, `ALLOWED_KEYS`)
- `zig/src/keys.zig` (`encode`), `zig/src/server.zig` (`onMessage`, the `key` branch, `pressKeys`, `MAX_KEYS`, `KEY_QUIET_MAX_MS`)
- `web/client.ts` (keypad), `web/index.html`
- `test/conformance.test.ts` ("keys are refused in the gallery, and the whiteface answers dialogs")
