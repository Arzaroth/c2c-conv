# The ledger

claude cannot tell a bozo's message from the host's, which is the point
([../decisions.md](../decisions.md#0001-keystroke-injection-into-a-pty)), so the
transcript cannot say who sent a turn either. The f2f lane and the held queue
used to live in memory only and were gone on stop. The ledger is the record the
ringmaster can keep because it already knows who did what when it happens.

```
c2c log [-s NAME] [--f2f] [--kind K,K] [--grep TEXT] [-n N]
```

It reads `~/.c2c-conv/<session>/ledger.sqlite` directly, so it works with no
ringmaster running and after `c2c stop`. Newest last, 100 rows by default.
`--f2f` is `--kind f2f`; `--grep` matches the text or the name.

## What is recorded

| kind | when | `ref` |
|---|---|---|
| `f2f` | a line in the [lane](f2f-lane.md); `who` is `host` for `c2c say` | |
| `sent` | a yolo bozo's message, straight to the outbox | |
| `held` / `approved` / `denied` | the gallery queue | `#id` |
| `delivered` / `failed` | the [outbox](outbox.md) typed it, or gave up (the text carries why) | `oN` |
| `key` | a key pressed from the browser, the whiteface or zavatta | |
| `mode` / `trust` | room default, one bozo's override | |
| `join` / `leave` / `kick` | the [circus](circus.md); `join` carries the transport | |
| `whiteface` | a claim, `claimed` or `refused` | |
| `rotate` | the link was reset (the token is never written) | |
| `start` | `hosted` or `restarted` ([restart.md](restart.md)) | |
| `claude` | the claude session id the run hosts, in `ref`; again after a `/clear` | |
| `resumed` | the start row id of the run this one seeded its lane from, `ref` the session id | |

A run is everything from one `hosted` start to the next, restarts included.
The `claude` rows tie a run to its conversation, which is how a later
`c2c host -- --resume <id>` finds that run (`runOf`); a ledger from before
`claude` rows has none to match, so the last run stands in, unless it named a
conversation. The `resumed` row chains the new run to it, so a conversation's
lane is its run and every run it continues (`lane`, a recursive query).

The ledger is read back into a session in two places, both for the lane
([f2f-lane.md](f2f-lane.md)): once at start to seed it, and on `f2f:older`
to page past what the lane holds. A missing or unreadable ledger leaves the
lane as it is and answers an empty page.

`delivered` is when it actually reached the pane, which can be long after it was
released. Who released or dropped a held message is whoever holds the gate, so
it is not a column.

## Kept, and capped

The file is per session name and outlives stop, so hosting the same name again
appends to it. It holds every bozo's words, so it is created 0600 before SQLite
opens it rather than left to the umask
([../architecture/security.md](../architecture/security.md)). `MAX_LEDGER_ROWS` (200000) caps it, pruned oldest first every 500
writes: a bozo can write to the lane as fast as it likes. Delete the file to
forget a session.

## Never load-bearing

SQLite is the amalgamation compiled into the binary, vendored and pinned by hash
([../decisions.md](../decisions.md#0019-one-binary-nothing-to-install)), with
the schema and file the TS server's `node:sqlite` wrote
([../decisions.md](../decisions.md#0015-the-ledger-uses-the-sqlite-built-into-node)),
so an older ledger reads the same. A file that cannot be opened turns the ledger
off with one line in `ringmaster.log`; a write that fails is logged and
dropped, and `record` never fails: a full disk costs the record, not the
session.

## Sources

- `zig/src/ledger.zig` (`Ledger`, `open`, `record`, `read`, `MAX_LEDGER_ROWS`, `PRUNE_EVERY`, `SCHEMA`)
- `zig/src/server.zig` (`record`, `recordPolicy`), `zig/src/cli.zig` (`log`)
- `zig/build.zig`, `zig/build.zig.zon` (the `sqlite` dependency)
- `test/conformance.test.ts` ("the ledger keeps who said and sent what, after the session ends")
