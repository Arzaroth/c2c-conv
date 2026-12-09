# c2c-conv 🤡

*clown to clown conversation*

Share one Claude Code session with a second person. They watch it live, and when
you let them, they talk to it as if they were you.

Not a screen share. Bozo messages land in the session as genuine typed input:
`origin: {kind: "human"}`, `promptSource: "typed"`, no wrapper, no tag. Claude
cannot tell the difference. See [brain/decisions.md](brain/decisions.md#0001-keystroke-injection-into-a-pty) for
how that was verified.

## The names

It is a circus, but the names are load-bearing rather than decorative:

| name | what it is |
|---|---|
| **bigtop** | the tent everyone gathers in: the rendezvous server both sides dial out to |
| **ringmaster** | runs one shared session: holds the mode, gates what reaches the ring |
| **bozo** | your guest. The premise is clown to clown, so there are two of you |
| **the gallery** | the cheap seats. A bozo watches and can heckle, but cannot act |
| **yolo** | the other mode. A bozo in yolo types as you do, with your permissions |
| **the circus** | who is in the tent: the roster, what each of them may do, and whether anyone is still watching |
| **f2f** | farce-to-farce: the lane between the clowns. Claude never hears it |
| **the outbox** | what is cleared to send and waiting for the session to be free |
| **HOINK** | the greeting. A bozo hoinks its name, the ringmaster hoinks back |

`yolo` kept its name on purpose. The circus word for it was `ring`, which reads
as a place rather than a warning, and this is the mode where someone else runs
commands as you. A name that says "this is dangerous" is worth more than a
consistent metaphor.

Borrowed vocabulary is left alone: PTYs, websockets and transcripts keep
their real names, because renaming terms owned by the tools underneath makes the
code harder to map onto them.

`--broker`, `c2c broker`, `c2c mcp`, `mode spectator` and `mode ring` still work
as aliases.

## Requirements

To run: `claude` on PATH, and the `c2c` binary. That is all. c2c is one Zig
binary on ghostty's terminal core: it runs claude in a PTY of its own, so it
needs no tmux, no node and nothing else installed at runtime. The web
client is embedded in the binary, so a bozo's browser loads nothing from a CDN.

To build: [mise](https://mise.jdx.dev) installs the toolchain pinned in
`mise.toml`: zig 0.17.1, plus node and pnpm, which only bundle the web client
and run the test suite. Libraries (libghostty-vt, SQLite) are compiled in and
pinned by hash in `zig/build.zig.zon`.

## Build and install

`mise run build` bundles `web/` to `dist/web` with vite, compiles the test suite
to `dist/test`, then builds `zig/zig-out/bin/c2c` with the client embedded.
`dist/` and `zig/zig-out/` are gitignored.

```sh
mise trust && mise run install     # pnpm install, build, then symlink ~/.local/bin/c2c
c2c --version                      # c2c-conv 0.4.0
```

`mise tasks` lists the rest: `deps`, `build`, `test`, `check`, `host`, `local`,
`bigtop`, `zavatta`, `status`, `invite`, `stop`, `uninstall`, `docker:build`,
`docker:host`, `docker:bigtop`. Everything that runs code builds first, so there is no stale
binary trap.

`mise run check` type-checks the client and the suite and compiles the server.
There is no separate lint step: the compilers are the lint step. `mise run test`
runs the Zig unit tests, then the conformance suite against the built binary.

Without mise, with zig 0.17.1, node and pnpm on PATH:
`pnpm install && pnpm run build && (cd zig && zig build -Doptimize=ReleaseSafe)`,
then `ln -s "$PWD/zig/zig-out/bin/c2c" ~/.local/bin/c2c`. The binary is
self-contained, so you can also just copy it where you want it.

[CHANGELOG.md](CHANGELOG.md) says what each release changed, and which ones
break an existing checkout.

## Use

```sh
c2c host                       # start a shared session in the background
```

**Which directory.** The session starts in your current directory, so `cd` to
the project first. Or point at it: `c2c host --cwd ~/Repos/thing`.

**Which model, and any other claude flag.** Everything after `--` is handed to
`claude` untouched:

```sh
c2c host -- --model opus
c2c host --cwd ~/Repos/thing -- --model opus --permission-mode plan
c2c host -- --append-system-prompt "keep answers short"
```

Each argument reaches claude as one argument, so ones containing spaces survive.

`c2c host` returns once the session is up and prints its links:

```
c2c-conv 0.4.0 - session "c2c" is live

  how your bozo gets in:
    ssh       ssh -N -L 7331:127.0.0.1:7331 you@your-machine
              then open http://127.0.0.1:7331/?t=<token>

  your own link, which makes you the whiteface (keep it to yourself):
    http://127.0.0.1:7331/?t=<token>&w=<whiteface token>
    it gives you approve, deny, the mode switch and the keypad in the browser

  outbox      drain - one message at a time, each waits for the last turn to finish

  the clowns can talk to each other without claude hearing it:
    c2c say "..."   post to the f2f lane; theirs show in the whiteface's f2f tab
```

The first part is what you send, one line per way in: a `tunnel` or `bigtop`
link when there is one, the ssh forward, your LAN (and tailnet) addresses on a
`--bind 0.0.0.0`, and a hint to rebind when tailscale is up and you are on
loopback. The whiteface link is yours: there is no terminal to attach to, and
the session is run from that link (see
[Your link: the whiteface](#your-link-the-whiteface)). If claude opens on a
dialog (workspace trust, usually), `c2c host` says so: answer it from the
whiteface keypad, or every message waits behind it. `c2c invite` prints the
links again at any time. claude and the server keep running after your shell
exits, until `c2c stop`. Its log is `~/.c2c-conv/<session>/ringmaster.log`.

A bad flag, a `--token` under 8 characters, a port already in use or a `--bind`
that is not an IPv4 address is refused at once, with a sentence saying which.

`-s NAME` runs more than one session side by side; every command takes it, and
the default is `c2c`.

By default the ringmaster binds loopback, so your bozo arrives over ssh:

```sh
ssh -N -L 7331:127.0.0.1:7331 you@your-machine
```

and opens `http://127.0.0.1:7331/?t=<token>` to see your session live.

## Getting a bozo in from anywhere

Four rungs, all carrying the same client and the same guarantees. Pick by what
your network allows:

```sh
c2c host                                   # loopback, bozo forwards a port
c2c host --tunnel                          # public URL via cloudflared
c2c host --bind 100.64.0.39                # serve a LAN or tailnet address directly
c2c host --bigtop wss://bigtop.example.com --room standup
```

`--tunnel` is the quickest way to share with someone right now: cloudflared
connects out, so there is nothing to deploy and nothing to forward, and you get
a `https://...trycloudflare.com` link to send. It needs the `cloudflared`
binary, from your package manager (or `$C2C_CLOUDFLARED`, or an npm copy in the
project's `node_modules/.bin`). The link is **public** - the token is the only
thing protecting it - and the tunnel dies with the session rather than
outliving it. `c2c restart` is the one exception: it hands the running tunnel to
the next ringmaster, so the URL stays the same.

The bigtop rung has both sides dial *out*, so it works when neither machine can
reach the other. Run one anywhere with `c2c bigtop` (the same binary,
[deploy/README.md](deploy/README.md) for a server). Your bozo opens
`https://bigtop.example.com/r/standup?t=<token>` and installs nothing.

To keep a fixed address for a session that runs somewhere else, reserve its
room on the bigtop. The rooms file maps each room to a **room key**, which only
the host presents; the link token stays the host's own:

```sh
(umask 077; printf '{"standup": "%s"}\n' "$(openssl rand -hex 16)" > rooms.json)
c2c bigtop --rooms rooms.json                     # on the reachable box

# wherever claude runs; the key can also come from C2C_ROOM_KEY
c2c host --bigtop wss://bigtop.example.com --room standup \
  --room-key <the key from rooms.json> --token a-long-secret-token
```

The bigtop then serves only the rooms in the file, and nobody without the key
can claim one, link holders included. A reserved room outlives its host: pin
`--token` and the link never changes, and once the host has been there, bozos
who open it while it is away wait and are let in when it comes back.
`c2c ctl rotate` works as anywhere else.

Details and wire protocol in [brain/architecture/transports.md](brain/architecture/transports.md).

## What happened

Everything said in the f2f lane, every message sent, held, released, dropped
and delivered, with who sent it and its id, keys pressed, mode and trust
changes, and who came and went are recorded in `~/.c2c-conv/<session>/ledger.sqlite`.
It is kept after `c2c stop`. `c2c log` reads it: `--f2f` for the lane alone,
`--kind` for some kinds of row, `--grep` for a phrase, `-n` for how many rows.
claude cannot tell who typed a turn; this can. Details in
[brain/features/ledger.md](brain/features/ledger.md).

## Restarting without losing anyone

`c2c restart` gives a running session a new ringmaster: after you rebuild c2c
for a hotfix, or after the old one crashed. claude runs inside the server, so it
comes back as `claude --resume` on the same conversation, in the same
directory. Every link you handed out keeps working (the whiteface link and the
tunnel URL too), and the f2f lane, the held messages and the outbox come back
with their ids. Browsers and agents reconnect on their own.

After a stop, `c2c host -- --resume <session id>` picks the conversation back
up, and the f2f lane with it: the last 200 lines that conversation's run left,
read from the ledger.

Two things are dropped. Whatever was in flight when the old server went: a
running tool call, an open dialog. And per-bozo trust, which belongs to a
connection; whoever you trusted is back on the room default until you say
otherwise. Details in [brain/features/restart.md](brain/features/restart.md).

## The two modes

Bozos start in **the gallery** - the cheap seats. They see the whole show and can
heckle, but nothing they shout reaches the ring until you let it. Anything they
send waits for you, and you handle it from your whiteface link: the waiting
messages are listed there with release and drop on each, next to the mode
switch.

This is deliberate. Gallery is both the default and the safe mode, and if
approving meant going somewhere else to type a command, people would just leave
the session in yolo instead. A safe path that is annoying is not a safe path.

There is a full CLI too, for scripting or a second window on the machine:

```
c2c ctl status            # who is connected, what is waiting, what is going in
c2c ctl approve 3         # release a specific message
c2c ctl deny 3
c2c ctl approve-next      # or the oldest one waiting
c2c ctl cancel o2         # pull one back out of the outbox
c2c ctl kick 01a8c1a0     # show one bozo the door
c2c ctl rotate            # new links, everyone out, the old ones dead
```

## Who is in the circus

The mode switch and `c2c ctl mode` set the **room default**: what a bozo may do
when you have not said anything about them in particular. With thirty seats that
is a blunt instrument, so trust is also per bozo:

```sh
c2c ctl who                    # the roster: who is here, and what each may do
c2c ctl trust alice yolo       # alice alone goes into the ring
c2c ctl trust bob gallery      # bob alone stays out of it, whatever the room does
c2c ctl trust alice default    # back to whatever the room is
```

A pin holds against the room moving underneath it, in both directions: the point
of `trust bob gallery` is that switching the room to yolo leaves bob where he is.

Trust is tied to the connection it was given to, not to a name - two bozos can
call themselves the same thing, and a name is theirs to pick. So it does not
survive a reconnect: whoever comes back is in the gallery until you say
otherwise. The fail-safe direction, and a reload is cheap to redo.

The **circus** tab is the same thing in the browser: everyone who is here, with a
green pip for anyone actually watching and an amber one for a tab that has been
left alone. The whiteface gets the buttons with it - gallery, ring, default and
kick, per row - so the roster is where you hand out trust and show somebody the
door.

## Your link: the whiteface

There is no `c2c attach` and nothing to sit at in a terminal. `c2c host` always
mints a second link next to the one you share:

```
  your own link, which makes you the whiteface (keep it to yourself):
    https://....trycloudflare.com/?t=<bozo token>&w=<whiteface token>
```

The **whiteface** is the clown who runs the ring, and that is you. Open the link
and you get the session itself, release, drop, the mode switch, the keypad and
the roster's buttons, so the whole session runs from a browser - from your
phone if you like. Bozos get the ordinary link without the `w=`. Lost it?
`c2c invite` prints it again.

The whiteface token is a **separate secret** from the share link on purpose:
handing someone the session must not hand them control of it. Only one bozo
holds the role at a time, the queue is shown to them alone, and every host
action is checked in the ringmaster rather than the UI - a bozo opening its own
socket and asking to approve is refused just the same.

If you would rather have no gate at all, `--yolo` starts wide open. Then the
link is the whole security boundary: anyone holding it runs commands as you,
unwatched.

## In a container

```sh
cd ~/my-project
mise run docker:build                                  # once
C2C_UID=$(id -u) C2C_GID=$(id -g) docker compose -f ~/repos/c2c-conv/compose.yaml up
```

The image has the c2c binary, claude (and the node it needs), git and
cloudflared. The container runs one session for the directory you started it
from, over a tunnel, and prints the bozo link and your whiteface link in its
log. `docker stop` ends the session the way `c2c stop` does.

It gets three things from outside, all in [compose.yaml](compose.yaml):

- **Your login.** `~/.claude` and `~/.claude.json` are bind-mounted, so log in
  on the host once. On macOS the login lives in the Keychain, so instead log in
  once from inside the container, which writes it into the mounted directory:
  `docker compose run --rm --entrypoint claude c2c`. `ANTHROPIC_API_KEY` works
  too.
- **The project.** Mounted at the same path it has on the host, so the
  transcript and the workspace trust claude already recorded for it carry over.
- **The port.** Published on loopback only. Inside, c2c binds every interface;
  the published port is the boundary.

If claude asks whether to trust the folder, the session waits on that dialog.
Trust it on the host once and the container inherits the answer, or answer it
from the whiteface link: the keypad works for the whiteface in either mode.

`C2C_ARGS` replaces the default `--tunnel`: `C2C_ARGS="--tunnel --yolo"`, or
`--bigtop wss://...`. For the rest, `docker compose exec c2c c2c ctl status`.

The trust model shifts with the container: in yolo, a bozo now runs commands as
the container user over the mounted paths rather than as you over everything.

## How many bozos

Up to **30** at once, per session and per bigtop room. A clown car holds about
thirty; past that a shared terminal is a broadcast, and every bozo costs another
copy of the screen stream. The 31st is refused rather than quietly degrading
everyone else.

## Taking it back

The link is the whole credential. `--tunnel` in particular is a public URL where
the token is the only thing between a stranger and your session, and a link that
has been sent to someone is a link you no longer control. `c2c stop` undoes
that, but it also ends the claude session everyone is working in.

```sh
c2c ctl kick 01a8c1a0     # disconnect one bozo, by id or by name
c2c ctl rotate            # mint new links and kill the old ones
```

**kick** shows one person out. `c2c ctl status` lists each bozo with its id,
because a name is what a bozo calls itself and two of them called `bozo` is the
normal case rather than the exception - a name matching more than one is refused
rather than guessed at. Kick does not revoke anything: they still hold a working
link and can walk back in. It is for "you are in the wrong session", not for "I
should not have sent you that".

**rotate** is the one for that. It puts everybody out, replaces the token, and
prints the new links. Every URL you have handed round stops working, including
the whiteface link: that secret is separate, so rotating only the share link
would leave an old whiteface token to be pasted onto the new one. On a bigtop the
room is dropped and reclaimed under the new token, so the room URL changes with
it. The claude session is untouched throughout - nobody loses any work.

Everyone put out is told why, so a browser stops retrying rather than sitting on
a dead token reconnecting into a 401.

## When the session asks a question

Claude asks things with arrow-key menus: permission prompts, `/model`, plan
approval. The bozo client notices and shows a keypad, so a bozo can drive the
menu rather than watching helplessly while their text sits held.

**The gallery cannot answer.** Not just a greyed-out button: the ringmaster
refuses the keypress, because answering a permission dialog is a side effect and
gallery mode means no side effects. Only yolo unlocks it, and the whiteface,
who may always press keys.

When you trust them, elevate:

```sh
c2c ctl mode yolo         # the whole room goes straight in
c2c ctl trust alice yolo  # or just the one person you meant
c2c ctl mode gallery      # back to the cheap seats
```

**In yolo, your bozo can run arbitrary commands as you.** They are in the ring
with you, and everything they do is real. A prompt can ask for anything, so
there is no version of "prompts only, no approvals" that is also safe. Elevate
for people you would hand your actual keyboard to.

## Commands

| | |
|---|---|
| `c2c host [-s NAME] [-p PORT] [--bind ADDR] [--cwd DIR] [--tunnel] [--yolo \| --mode M] [--outbox drain\|through] [--bigtop URL] [--room NAME] [--room-key KEY] [--token SECRET] [-- args]` | start a shared session |
| `c2c invite [-s NAME]` | print the links again, the whiteface one included |
| `c2c say <text>` | post a line to the f2f lane |
| `c2c ctl <status\|list\|mode M\|approve ID\|deny ID\|approve-next\|deny-next\|approve-all\|deny-all>` | host control |
| `c2c ctl <who\|trust WHO gallery\|yolo\|default>` | the roster, and trust one bozo at a time |
| `c2c ctl <outbox\|cancel ID\|cancel-all\|bump ID\|say TEXT>` | the outbox and the lane |
| `c2c ctl <kick ID\|rotate>` | show one bozo out, or reset the links for everybody |
| `c2c log [-s NAME] [--f2f] [--kind K,K] [--grep TEXT] [-n N]` | what happened, kept after stop |
| `c2c restart [-s NAME]` | a new ringmaster for the running session: same links and tunnel, claude resumed |
| `c2c stop [-s NAME]` | tear it down |
| `c2c zavatta [-s NAME] [--url URL] [--name WHO] [--no-push]` | join a session as an AI bozo, over MCP |
| `c2c bigtop [-p\|--port PORT] [--bind ADDR] [--rooms FILE]` | run a bigtop, optionally serving only reserved rooms |
| `c2c version` | which release this binary is |

State lives in `~/.c2c-conv/<session>/`: the control socket, the log, the
snapshot a restart reads, and the ledger.

## History

The mirror shows the current screen, so a bozo who joins late has no idea what
came before. The **history** tab fills that in: the conversation so far, from the
first turn, as readable turns rather than replayed ANSI - what was asked, what
Claude said, and which tools it reached for.

It is built from Claude Code's own session transcript, which is an undocumented
file format, so it is treated as strictly optional. If it cannot be read the
mirror is unaffected and the tab simply stays empty. Hosting from inside a Claude
Code session works: c2c clears that session's markers before starting claude,
which would otherwise take itself for a child and save no transcript.

## Scrollback

The **scrollback** tab is a snapshot of the screen plus whatever the server has
kept above it, which you can scroll, page through and refresh.

**How far back it reaches depends on what the session is running, and against
claude the answer is nowhere.** An ordinary program's lines scroll into history;
a program that draws full screen, which is what claude does, runs on the
terminal's alternate screen, where nothing is kept. So the snapshot of a claude
session is the screen and nothing above it: the tab says so and greys out the
paging rather than offering buttons with nothing to move. The conversation
itself is in the **history** tab, which is built from the transcript and does
not depend on the screen at all. The tab still earns its place: the snapshot is
the whole screen at readable size, and it holds still while the mirror keeps
repainting.

It is deliberately a separate surface rather than scrollback on the live mirror.
The mirror renders a byte stream that positions its cursor relative to a fixed
grid, so anything that scrolls it puts every later redraw a row off. A snapshot
cannot do that: it is taken when you open the tab, and stops being live the
moment it arrives. `refresh` takes another one.

For a program that does scroll, a snapshot reaches back at most 10000 lines.

## The f2f lane

*farce-to-farce.* Two people sharing a session could not, until now, say anything
to each other that did not go through claude. Every word a bozo typed was a
candidate prompt, so "wait, do not run that" had to either become a message to
the session or not be said at all.

The **f2f** tab is a chat lane between the clowns. Nothing in it is injected,
queued or transcribed - it never touches the session, which is the whole point:
clown to clown is what claude hears, and this is not that.

You are in it from your whiteface link like anyone else, and from a shell on the
machine:

```sh
c2c say "on it, hands off the keyboard"
```

An unread count sits on the tab for everyone who is not looking at it.

It knows who is in it. The lane says who else is here and whether they are
watching, who is typing, and draws a line at where you got to when you come back
- because a line typed into an empty room looks exactly like one that was read.
Anything you say appears the moment you send it and settles when the ringmaster
echoes it back; if it does not come back it says so and offers to send it again,
rather than vanishing.

## The outbox

Being cleared to send is not the same as being sent. Everything past the gate -
straight through in yolo, or released by you in gallery - lands in the **outbox**,
which delivers one message at a time and waits for the session to finish the last
turn before starting the next.

Everyone can see it, along with their own place in the line, and why the head is
not moving (the session is working, there is a draft in the prompt box, a dialog
is up). The whiteface can pull one back out or move one to the front.

The point is that nothing is dropped for being busy. Before this, a message
arriving while claude was working was held and discarded with a notice, which is
the one failure this design cannot afford: everybody was told it was sent.

```sh
c2c host --outbox through
```

The other way: type into a working session and let claude do the queueing, so the
messages land in its own queue and show up in its UI. Faster, and nothing can be
cancelled once it is in. `drain` is the default.

## Letting an AI join

A second agent can join as a bozo, under exactly the same gate as a person.
`c2c zavatta` is an MCP server on stdio that joins the running session:

```jsonc
// .mcp.json, or wherever your client keeps MCP servers
{ "mcpServers": { "c2c": { "command": "c2c", "args": ["zavatta"] } } }
```

It gets nine tools: `c2c_screen` (the session right now, as plain text),
`c2c_scrollback` (the screen plus what scrolled off it, which for claude's
full-screen pane is nothing, and it says so), `c2c_history` (the
conversation, including turns from before it joined, numbered so `before` pages
further back), `c2c_status`, `c2c_send`, `c2c_press`, `c2c_wait`, and `c2c_say` / `c2c_f2f` for
the lane - an agent that cannot hear "wait, do not run that" is the reason the
lane exists.

It does not have to ask. In Claude Code, zavatta pushes what happens as channel
notifications (`notifications/claude/channel`): lines in the lane, claude's
replies, and dialogs coming up, batched every couple of seconds. That needs
Claude Code's channels feature; for a server that is not on the approved list,
start the agent with
`claude --dangerously-load-development-channels server:c2c` (the name in your
MCP config). `--no-push` turns pushing off.

`c2c_wait` is the pull side, for clients without channels: it blocks until the
session does something worth coming back for - the turn ends with nothing of
the agent's still queued (`idle`), a question comes up (`dialog`), claude
answers (`reply`), or somebody speaks in the lane (`lane`). Without either, the
only way to notice any of that is to ask for the screen in a loop, which costs a
whole screen every time round and still misses whatever happened between two
asks.

There is deliberately **no tool to approve, deny or change the mode.** An agent
that could release its own messages would not be a bozo, it would be an unlocked
door. Those stay with the host, on the whiteface link and the unix socket. In
gallery mode an agent's messages queue for you like anyone else's, and it cannot
answer a permission prompt at all.

`-s NAME` picks the session, `--name` what the agent is called in the circus,
and `--url` points it at a remote session: any link a bozo would open in a
browser, or a bigtop's raw `wss://.../bozo?room=...&t=...`.

## If a message will not go in

It waits in the outbox, and everyone can see why:

- **the session is still working**, so it waits for the turn to end (in
  `--outbox through` it goes in anyway and claude queues it)
- **there is an unsent draft** in the prompt box, typed from the whiteface's
  keypad, so injecting would splice the bozo's words into the half-typed line
- **the session is showing a dialog**, so the text would go nowhere and the
  trailing Enter would confirm whatever is highlighted

Clear or send the draft, answer the dialog, and the queue drains on its own -
nobody has to resend. Only a dead session or a failed write loses a message, and
both are loud on every surface. So does one more case: text that reached the
box but whose Enter did not send it, if a second Enter does not either. It
fails as **typed but never went in**, with the text still in the box, where the
keypad's Enter finishes it; retrying would read it as a draft and wait forever. The outbox holds fifty; when it is full, an
approve leaves the message held and says so, and `approve-all` releases only
what fits.

## Status

v0. Works end to end. What is left, and why each thing is worth doing, is in
[TODO.md](TODO.md). How it works, and why it is built the way it is, is in
[brain/BRAIN.md](brain/BRAIN.md).
