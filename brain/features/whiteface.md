# The whiteface

The clown who runs the ring: the host, from a browser. There is no attach, no
prefix key and no status line
([../decisions.md](../decisions.md#0017-no-attach-the-host-is-the-whiteface)),
so the whiteface link is the host's control surface, with `c2c ctl` and
`c2c say` kept for a shell or a script on the machine.

Every session mints it, and `c2c host` prints it under the ways a bozo gets in
([hosting.md](hosting.md)):

```
  your own link, which makes you the whiteface (keep it to yourself):
    https://....trycloudflare.com/?t=<bozo token>&w=<whiteface token>
    it gives you approve, deny, the mode switch and the keypad in the browser
```

**Getting it back.** `c2c invite` prints it again at any time, and so do
`c2c restart` (same link) and `c2c ctl rotate` (the new one). Only a shell on
the machine can ask: `status` and `rotate` are not whiteface commands.

It rides on whichever link a browser can reach from elsewhere: the tunnel's,
else the bigtop's, else the local one. Opening it gives release, drop and the
mode switch, the outbox controls, the roster buttons ([circus.md](circus.md))
and the keypad in either mode ([keypad.md](keypad.md)), which is how the host
answers the workspace-trust dialog and permission prompts. Bozos get the link
without `w=`.

## Rules

- **A separate secret** from the bozo token, so sharing the session never
  shares control of it
  ([../decisions.md](../decisions.md#0008-the-whiteface-holds-a-separate-secret)).
- **One holder at a time.** The token is not consumed, so a dropped connection
  can reclaim the role, but nobody can take it from whoever holds it
  (`whiteface:refused`: someone else holds it, or a wrong token). It is released
  on disconnect. Each claim, granted or refused, is a `whiteface` row in the
  [ledger](ledger.md).
- **Claimed in the hoink.** The reply carries the role and the pending queue as
  it stands, so a whiteface that reconnects sees what piled up; after that each
  new one arrives as `policy:queued`.
- **The pending queue goes to the whiteface alone.** Another bozo's unreleased
  message is not the gallery's business.
- **Commands are the `c2c ctl` ones**, through the same dispatcher, limited to
  `WHITEFACE_COMMANDS`: `list`, `mode`, `approve`, `deny`, `approve-next`,
  `deny-next`, `approve-all`, `deny-all`, `outbox`, `cancel`, `cancel-all`,
  `bump`, `who`, `trust`, `kick`. Not `status` (it carries the token), `stop`,
  `handover`, `rotate` (its reply is the only copy of the new link) or `say`
  (the whiteface speaks in the lane as a bozo). An approve into a full outbox
  is refused and the message stays held; `approve-all` releases what fits
  ([outbox.md](outbox.md)). The check is in the ringmaster:
  a bozo asking to approve gets `not the whiteface`
  ([../architecture/protocol.md](../architecture/protocol.md#the-control-dispatcher)).
- **Rotated with the share link** by `c2c ctl rotate`, and kept by a
  [restart](restart.md), whose holder reclaims the role on reconnect.
- Zavatta cannot claim it: it has no tool for it.

## Sources

- `zig/src/server.zig` (`WHITEFACE_COMMANDS`, `isWhitefaceCommand`, `hoink`, `onMessage`, `links`, `rotate`)
- `zig/src/cli.zig` (`host`, `printInvite`, `printLinks`, `invite`, `restart`), `web/client.ts`
- `test/conformance.test.ts` ("host commands from a bozo are refused at the server", "keys are refused in the gallery, and the whiteface answers dialogs")
