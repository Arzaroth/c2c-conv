# Features index

The what, from the user's side. Each doc links down to the architecture it rides
on.

| Doc | What's here |
|---|---|
| [hosting.md](hosting.md) | `c2c host`, `invite`, `stop`, `ctl`, flags, passing args to claude, the state dir, why there is no `attach`. |
| [modes-and-trust.md](modes-and-trust.md) | Gallery and yolo, releasing held messages, the room default, per-bozo trust. |
| [keypad.md](keypad.md) | Answering claude's dialogs from the browser; keys encoded against claude's terminal modes. |
| [outbox.md](outbox.md) | Cleared messages delivered one at a time; why one is waiting; `drain` and `through`. |
| [f2f-lane.md](f2f-lane.md) | The lane between the clowns, `c2c say`, presence, typing, optimistic lines. |
| [circus.md](circus.md) | The roster: `c2c ctl who`, the circus tab, presence. |
| [whiteface.md](whiteface.md) | The host's control surface: a second link, always minted, run from a browser. |
| [history.md](history.md) | The conversation so far, from the transcript JSONL. |
| [scrollback.md](scrollback.md) | A snapshot of the pane and its history. |
| [zavatta.md](zavatta.md) | An agent as a bozo over MCP: the nine tools, channel push, `c2c_wait`, paged history. |
| [ledger.md](ledger.md) | `c2c log`: the lane, who sent what, releases, deliveries and joins, kept in SQLite after stop. |
| [restart.md](restart.md) | `c2c restart`: resurrection, claude resumed by session id, same links, tunnel, lane and queue. |
| [kick-and-rotate.md](kick-and-rotate.md) | Showing one bozo out; killing every link. |
| [container.md](container.md) | The three-stage Docker image and `compose.yaml`. |
