# Testing

`node:test`, written in TypeScript under `test/` and run compiled:
`pnpm test` builds, then `node --test dist/test/*.test.js`. There is no coverage
floor.

## Pure logic

Most of the suite, because that is what unit tests can reach:

| Suite | Covers |
|---|---|
| `policy.test.ts` | modes, aliases, trust and its precedence, text and key gates, caps |
| `outbox.test.ts` | ordering, retry with reasons, cancel, bump, failure |
| `screen.test.ts` | `classifyScreen`, `readPromptBox`, ghost suggestions |
| `ws.test.ts` | framing, fragments, the frame cap |
| `bigtop.test.ts` | room rules, envelopes, `resolvePublic`, limits |
| `local.test.ts` | the URL the local transport hands out, the token check, token rotation |
| `whiteface.test.ts` | claims, one holder, reclaim, the command set |
| `transcript.test.ts` | `toEntry` and the records it keeps or drops |
| `zavatta.test.ts` | `stripAnsi`, what wakes a wait, wait timeouts and dropped connections |
| `f2f.test.ts`, `tunnel.test.ts`, `version.test.ts`, `root.test.ts` | the rest |

## The real-tmux integration test

Every bug that cost real time lived in the tmux integration, not in pure logic:
text injected into copy mode wedging the queue, bozo text read as a tmux key,
bindings pointing at the wrong session. `test/tmux.integration.test.ts` drives a
real tmux server running a plain shell and pins those failures. Each guard was
checked by reintroducing its bug and confirming the test goes red; one did not,
and was rewritten until it did. The literal-send test only bites when the payload
is exactly a key name like `C-u`, because tmux sends anything else literally
anyway.

It needs `tmux` on PATH. Its `available` guard does not work: `skip` is read when
the test is declared, before the async `before()` hook can clear the flag, so a
machine without tmux fails those tests rather than skipping them. CI installs
tmux explicitly for that reason ([../operations.md](../operations.md#ci)).

## The conformance suite

`test/conformance.test.ts` is the server's contract seen from outside: it
imports nothing from the implementation and drives a session through the CLI
(`host --no-attach`, `ctl`, `stop`), the websocket and the state dir. It runs in
the normal suite against the TS server, and `C2C_SERVER=<binary> mise run
conformance` runs the same scenarios against another server, which is how the
Zig port ([../decisions.md](../decisions.md#0016-a-zig-server-on-libghostty-vt-replaces-node-and-tmux))
proves each layer it replaces.

- **A fake claude** (`test/conformance/fake-claude.ts`) is put first on PATH. It
  draws the input box on the bottom rows, as Claude Code does, plus a dialog,
  a busy footer, a dim suggestion or a draft on command from a control file,
  and logs every line submitted to it. Tests assert on that log, so "reached
  claude exactly once, unspliced" is checked where it matters.
- **Its own tmux server.** Each session gets a fresh `TMUX_TMPDIR`: a session
  created on an already-running `-L c2c` server inherits that server's PATH and
  would start the real claude.
- **Short paths.** Everything lives under `/tmp/c2c-*`, because unix socket
  paths are capped near 108 bytes and the per-user TMPDIR is long.
- **Waiting is read off the outbox.** A held message carries its reason on its
  `outbox` entry; `policy:held` is only sent when a delivery fails. The TS
  server's drain mode waits up to 15s for a prompt before naming a dialog.
- **The skip works.** `unavailable()` checks tmux synchronously when the tests
  are declared, unlike the integration test's guard below.

## Sources

- `test/*.test.ts`, `test/conformance/`, `package.json` (`test`), `mise.toml` (`conformance`), `.github/workflows/ci.yml`
