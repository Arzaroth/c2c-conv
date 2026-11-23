# Hosting a session

```sh
c2c host [-s NAME] [-p PORT] [--bind ADDR] [--cwd DIR] [--tunnel]
         [--yolo | --mode gallery|yolo] [--outbox drain|through]
         [--bigtop URL] [--room NAME] [--room-key KEY] [--token SECRET]
         [-- claude args...]
```

- Forks the [ringmaster](../architecture/overview.md) into its own session,
  which starts `claude` under a PTY in the current directory or `--cwd`, and
  returns once it has written `ringmaster.json`. There is no terminal to attach
  to: the command prints the links and gives the shell back.
- What it prints, under `how your bozo gets in:`, every way in that applies:
  the `tunnel` and `bigtop` links when there are any; an `ssh -N -L
  PORT:ADDR:PORT user@host` forward with the local link to open after it; for a
  `0.0.0.0` bind each listening LAN address (the tailnet one labelled
  `tailscale`); for any other non-loopback bind a `direct` link; and, bound to
  loopback with tailscale up, a hint to rebind with `--bind <tailnet address>`.
  Then the [whiteface](whiteface.md) link, always minted and the host's own way
  in. For `c2c host` alone it adds the outbox mode, how to `c2c say` in the
  lane, a warning in yolo, and a warning when bound off loopback. `c2c invite`,
  `c2c restart` and `c2c ctl rotate` print the same ways in and whiteface link.
  With `--tunnel` it waits up to 30s for cloudflared to announce its URL, then
  says so if it has not.
- **A dialog on start.** It then polls `ctl status` (whose reply carries the
  pane `state`) for up to 6s; if the pane opens on a dialog (workspace trust,
  usually) it prints `note: the session is waiting on a dialog (workspace
  trust?)` and says to answer it from the whiteface keypad, since bozo messages
  are held until it clears.
- Everything after `--` goes to `claude` as its own argv, so arguments with
  spaces survive: `c2c host -- --model opus --permission-mode plan`.
- Defaults: session `c2c`, port 7331, bind `127.0.0.1`, mode gallery, outbox
  `drain`. `--yolo` is `--mode yolo`. `--no-attach` is accepted and ignored, so
  old scripts keep working.
- Refuses with a sentence, before it forks: a session of that name already
  answering on its control socket, an unknown `--mode` or `--outbox`, a
  `--token` under 8 characters (a bigtop would refuse it and the uplink retry
  forever), a port already in use (`port N is already in use - pick another
  with -p`), and a `--bind` that is not an IPv4 address.
- Which transport is chosen by the flags: see
  [../architecture/transports.md](../architecture/transports.md).
- State lives in `~/.c2c-conv/<session>/` (0700): `ringmaster.json`,
  `control.sock`, `ringmaster.log`, `snapshot.json`, `ledger.sqlite`,
  `cloudflared.log`.

Other commands:

| | |
|---|---|
| `c2c invite [-s NAME]` | the links again, the whiteface one included |
| `c2c say <text>` | a line in the [f2f lane](f2f-lane.md), marked `host` |
| `c2c ctl ...` | host control from a shell, see [modes-and-trust.md](modes-and-trust.md) and [../architecture/protocol.md](../architecture/protocol.md#the-control-dispatcher); bare `c2c ctl` is `status` |
| `c2c log [-s NAME] [--f2f] [--kind K,K] [--grep TEXT] [-n N]` | what happened, from the [ledger](ledger.md), during or after the session |
| `c2c restart [-s NAME]` (alias `resume`) | a new ringmaster with claude resumed, same links and tunnel, see [restart.md](restart.md) |
| `c2c stop [-s NAME]` | end it: claude, the server, the snapshot, and a cloudflared a crashed ringmaster left behind |
| `c2c bigtop [-p\|--port PORT] [--bind ADDR] [--rooms FILE]` (alias `broker`) | run a bigtop, default `0.0.0.0:8080` or `$BIND` / `$PORT`; `--rooms` (or `$C2C_BIGTOP_ROOMS`) serves only the reserved rooms in FILE |
| `c2c zavatta` / `c2c mcp` | the MCP bozo, see [zavatta.md](zavatta.md) |
| `c2c version` / `--version` | `package.json`'s version, baked in at build time |

`c2c attach` is gone ([../decisions.md](../decisions.md#0017-no-attach-the-host-is-the-whiteface)):
it exits 1 and says to open the whiteface link or use `c2c ctl`. Several
sessions run side by side with distinct `-s` names and ports, each with its own
state dir and control socket.

## Sources

- `zig/src/main.zig` (dispatch, `USAGE`)
- `zig/src/cli.zig` (`parse`, `host`, `launch`, `printInvite`, `printLinks`, `lanAddresses`, `tailscaleAddress`, `noteDialog`, `invite`, `stop`, `ctl`, `controlRequest`, `bigtop`)
- `zig/src/sys.zig` (`listenTcp`)
- `zig/src/server.zig` (`run`, `links`, `writeMeta`, `control` `status`), `zig/build.zig` (`packageVersion`)
