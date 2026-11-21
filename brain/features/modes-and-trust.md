# Modes and trust

Bozos start in **the gallery**: they see everything, and anything they send waits
for the host. **Yolo** puts a bozo in the ring: their text goes straight to the
[outbox](outbox.md) and they can press keys, which means running commands as the
host ([../architecture/security.md](../architecture/security.md)).

## Releasing what waits

The host releases from the [whiteface](whiteface.md) link in a browser, or from
a shell:

```sh
c2c ctl list                 # the pending queue
c2c ctl approve 4            # release #4 (also "#4"); deny 4 drops it
c2c ctl approve-next         # the oldest; deny-next drops it
c2c ctl approve-all          # or deny-all
```

Gallery is the safe mode, so the safe path has to be the easy one: if approving
were awkward, everyone would park in yolo. The whiteface gets each queued
message as `policy:queued` the moment it arrives, and the pending queue as it
stands when it claims the role. Nobody else sees another bozo's unreleased
message. `approve-next` on an empty queue answers `pending: 0` rather than an
error. Nothing is released into a full [outbox](outbox.md): `approve` and
`approve-next` are refused with `the outbox is full (50): #N stays held until it
drains`, and `approve-all` releases what fits, oldest first, answering with the
`approved` list and how many stay `pending`.

## Room default and per-bozo trust

`c2c ctl mode gallery|yolo|toggle` (or the whiteface's mode switch) sets the
**room default**: what a bozo gets when the host has said nothing about them.
With up to thirty bozos that is blunt, so trust is also per bozo:

```sh
c2c ctl who                    # who is here and what each may do
c2c ctl trust alice yolo       # alice alone goes into the ring
c2c ctl trust bob gallery      # bob stays out, whatever the room does
c2c ctl trust alice default    # back to the room default ("clear" too)
```

- A pin holds against the room default moving, in both directions.
- Trust belongs to the connection, not the name, so it does not survive a
  reconnect or a [restart](restart.md): whoever comes back is on the room
  default until the host says otherwise.
- `<who>` is an id or a name; a name matching several bozos is refused
  (`no single bozo matches`).
- Each bozo is told its own mode (`policy:mode`); the roster carries the room
  default. The circus tab gives the whiteface the same controls per row
  ([circus.md](circus.md)).
- Old spellings work wherever a mode is named: `spectator`, `ring`.

`--yolo` (or `--mode yolo`) starts the room wide open; then the link is the whole
security boundary.

## Sources

- `zig/src/policy.zig` (`Policy`, `submit`, `submitKey`, `trust`, `asMode`)
- `zig/src/server.zig` (`control`, `onPolicyEvent`, `findBozo`, `WHITEFACE_COMMANDS`)
- `zig/src/cli.zig` (`controlRequest`, `printWho`, `printStatus`)
