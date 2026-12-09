# Restart

claude runs under the ringmaster's own PTY, so it dies with the process. A
hotfix or a crash would otherwise mean `c2c stop`, a new session, new links for
everyone, a new tunnel URL, and the lane, the held queue and the conversation
gone. `c2c restart` **resurrects** the session in a fresh ringmaster instead
([../decisions.md](../decisions.md#0018-a-server-restart-resurrects-rather-than-hands-over)):
claude comes back as `claude --resume <sessionId>` in the same cwd with the same
arguments, and the sharing is put back around it.

```
c2c restart [-s NAME]    (alias: resume)
```

It prints the links (`has a new ringmaster`), whether claude resumed its
conversation or started fresh because its session id was never found, and what
was kept.

## What survives

| | |
|---|---|
| the conversation | `claude --resume` with the id from claude's descriptor ([history.md](history.md)), or the `--resume` the host was started with until the descriptor is read. `c2c host` splits `--resume` off claude's arguments, so the snapshot's `args` never carry it and a restart passes it once; claude writes a descriptor only as a session of its own, which is why the PTY clears a parent Claude Code session's markers when c2c is run from inside one ([../architecture/pane.md](../architecture/pane.md#the-pty)) |
| bozo token, port, bind address | every link handed out keeps working |
| whiteface secret | the whiteface link too, and its holder reclaims the role on reconnect |
| the cloudflared tunnel | same URL, when the old process is still a tunnel to this port ([transports](../architecture/transports.md#a-cloudflared-tunnel)); else a new one |
| the bigtop room | the uplink dials the same URL and room again |
| room default, outbox mode | as the host left them |
| the held queue | ids kept, so `approve 4` still means #4 |
| the outbox | ids kept, delivered from the top |
| the f2f lane | the last 200 lines |
| the history tab | re-read from the transcript JSONL, as on any start |

**Not kept.** Per-bozo trust: it belongs to a connection, and every connection
drops across a restart, the fail-safe direction
([../decisions.md](../decisions.md#0009-trust-is-per-bozo-keyed-by-connection));
the restart says so. Whatever was in flight in claude: a running tool call and
an open dialog. And the [scrollback](scrollback.md), which lived in the old
server's terminal.

Browsers reconnect on their own backoff: a handover sends them no `bye`, since
a `bye` means stop retrying. Zavatta reconnects too, and exits only on a `bye`
([zavatta.md](zavatta.md)).

## How

`snapshot.json` in the state dir (0600) is rewritten within 100ms of any change,
and as soon as claude's session id is known, so a ringmaster that crashed comes
back from where it was, not only one that was asked to go. A real stop removes
it, so a session the host ended never comes back.

1. `c2c restart` sends `handover` over the control socket.
2. The ringmaster stops its loop, writes the snapshot, closes every bozo without
   a `bye`, hangs up claude (SIGKILL after 1s), and exits without stopping
   cloudflared.
3. A ringmaster that does not answer within 10s, or whose control socket is
   still there after 15s, is SIGKILLed by the pid in `ringmaster.json`, but
   only if `/proc` says that pid is still a `c2c host`, `restart` or `resume`
   process (`isServer`): after a crash the pid may belong to anything by now.
   The snapshot on disk is at most one change old. With no ringmaster at all, as
   after a crash, the CLI goes straight to the snapshot; with no snapshot it
   says there is nothing to restart from.
4. The CLI forks a new ringmaster from the snapshot: it spawns
   `claude --resume`, restores the lane, the queue and the outbox (caps applied
   again), and adopts the cloudflared pid if its `/proc` command line is still
   a tunnel to that port.

**No message is typed twice.** A message typed into the pane but not yet
settled by the outbox is left out of the snapshot. One that was still waiting
for a prompt was never typed, and goes in from the top.

`handover` is not a whiteface command: like `stop` it ends the ringmaster, and
starting the next one needs the machine. SIGTERM and SIGINT are a real stop,
which removes the snapshot and takes cloudflared down. `c2c stop` also kills a
tunnel a crashed ringmaster left behind and removes its snapshot.

## Sources

- `zig/src/cli.zig` (`restart`, `launch`, `claudeArgv`, `metaPid`, `isServer`, `stop`)
- `zig/src/pty.zig` (`PARENT_SESSION`)
- `zig/src/server.zig` (`run`, `persist`, `maybePersist`, `removeSnapshot`, `shutdown`, `controlLine`, `startTunnel`, `typed`)
- `zig/src/snapshot.zig` (`Snapshot`, `Claude`), `zig/src/transcript.zig` (`locate`)
- `zig/src/tunnel.zig` (`adopt`, `isTunnelFor`, `stop`)
- `zig/src/lane.zig`, `zig/src/policy.zig`, `zig/src/outbox.zig` (`restore`)
- `test/conformance.test.ts` ("restart keeps the links, the lane and the held queue", "a crashed server comes back from its snapshot", "stop leaves nothing to restart", "restart keeps the same tunnel")
