# Architecture index

The how. Start with [overview.md](overview.md).

| Doc | What's here |
|---|---|
| [overview.md](overview.md) | The one binary, its processes, the poll loop, the state dir, every source file, data flow both ways. |
| [pane.md](pane.md) | What replaced tmux: the PTY, libghostty-vt, answering claude's queries, key encoding, the mirror and scrollback, the startup race. |
| [screen.md](screen.md) | Pane states, `classify`, `readPromptBox`, faint cells as ghost suggestions, the NBSP cursor, the delivery steps and the draft guard. |
| [gate.md](gate.md) | `Policy` (room default, trust, text and key gates) and `Outbox` (one writer, driven by the loop, hold reasons, `drain` / `through`). |
| [protocol.md](protocol.md) | The RFC 6455 framing, `ServerMessage` / `BozoMessage`, the control dispatcher, every limit. |
| [transports.md](transports.md) | Loopback, `--bind`, `--tunnel`, the bigtop uplink (pump thread, TLS) and the bigtop itself, the envelope, room rules, reserved rooms and the room key. |
| [security.md](security.md) | Tokens and the state dir, what gallery and yolo can do, whiteface secrecy, rotate and kick. |
| [testing.md](testing.md) | Zig unit tests beside the code, the black-box conformance suite and its fakes. |
