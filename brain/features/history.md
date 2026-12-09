# History

The mirror shows the current screen, so a bozo who joins late has no idea what
came before. The **history** tab is the conversation from the first turn, as
readable turns: what was asked, what claude said, and which tools it reached for.
Its tab badge counts only turns newer than the newest one this browser has
shown you in this room (`web/seen.ts`), so a join does not mark the whole
history unread.

## Where it comes from

`zig/src/transcript.zig` tails Claude Code's session JSONL at
`~/.claude/projects/<cwd-slug>/<session-id>.jsonl`, polled every 250ms. The
transcript is flushed per message, so turns arrive while a turn is still
running. The slug (`projectSlug`) is Claude Code's rule: every character of the
cwd that is not a letter, digit or dash becomes a dash, so
`/home/me/repo.worktrees/x` is `-home-me-repo-worktrees-x`. Replacing only
slashes once left every session hosted from a dotted directory, a worktree
included, with no history.

**Only if claude is its own session.** A claude started from inside another
Claude Code session takes itself for a child and saves no transcript. `c2c` is
often run from inside one, so the PTY clears the parent-session markers
(`PARENT_SESSION`, [../architecture/pane.md](../architecture/pane.md#the-pty))
before claude starts; without that there is no history, no reply wait for
zavatta and no [resume](restart.md).

**Finding the right file.** A project directory holds a transcript per session,
so the newest file would grab any other session sharing the cwd. Instead
claude's pid leads to Claude Code's live-session descriptor at
`~/.claude/sessions/<pid>.json`, which carries the `sessionId` and `cwd` that
name the file. claude is the PTY's own child, exec'd without a shell, so its pid
is the one to look up. The id is kept as soon as the descriptor exists, before
the JSONL does (it only appears with the first message), because a
[restart](restart.md) resumes the conversation by that id.

**What is kept** (`toEntry`). User and assistant turns, with tool calls reduced
to their names. Meta and sidechain (subagent) records are skipped. Tool results
are dropped: they carry whole files and command output, and a user-role record
holding a `tool_result` is not something a person said. Bozos see all of it in
the mirror; this is about readability, not concealment. The ringmaster keeps the
last 500 entries (`MAX_HISTORY`) and sends them as `transcript:history` on join,
then `transcript` per new entry.

**Following a `/clear`.** `/clear` keeps the pane, the pid and the descriptor and
writes a new session id into it, so a tail pinned to the file it found at start
would go quiet for good. The descriptor is re-read every 3s (`FOLLOW_MS`); a new
id drops the kept entries and opens the new file, and every bozo gets an empty
`transcript:history` (the arrival message, so both clients already handle it)
and a `notice` that the session was cleared. What came before is no longer in
the session's context, so it is not the conversation any more. The snapshot
takes the new id, and a [restart](restart.md) resumes the cleared session, not
the old one.

## Never load-bearing

The format is undocumented and drifts between CLI versions
([../decisions.md](../decisions.md#0002-the-pane-is-the-source-of-truth)).
Locating retries rather than failing, every parse is wrapped, and if any of it
breaks the mirror is unaffected and the tab stays empty.

Zavatta's `c2c_history` reads the same entries, and a new assistant turn is
pushed to the agent ([zavatta.md](zavatta.md)).

## Sources

- `zig/src/transcript.zig` (`Tail`, `locate`, `poll`, `follow`, `FOLLOW_MS`, `toEntry`, `projectSlug`, `MAX_HISTORY`)
- `zig/src/pty.zig` (`PARENT_SESSION`)
- `zig/src/server.zig` (`pollTranscript`, `onTranscript`, `hoink`), `web/client.ts` (history panel)
- `test/conformance.test.ts` ("the transcript reaches bozos live, and late joiners get its history", "claude is a session of its own, not a child of whoever ran c2c", "a cleared session takes the history with it, and a restart resumes the new one"; the suite hosts claude from a dotted `work.tree/` directory)
