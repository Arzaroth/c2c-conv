# Deploying the bigtop

The bigtop is the only piece meant to live on a server. It is `c2c bigtop`,
the same binary as everything else, with the browser client embedded: nothing
else to install on the server, no node, no checkout. It binds loopback and
holds no state worth persisting: rooms exist only while a host is connected.

Build the binary anywhere (`mise run build` makes `zig/zig-out/bin/c2c`,
ReleaseSafe, linked against glibc only), copy it over, and install the unit:

```sh
useradd --system --no-create-home c2c
install -m755 zig/zig-out/bin/c2c /usr/local/bin/c2c
install -m644 deploy/c2c-bigtop.service /etc/systemd/system/
systemctl enable --now c2c-bigtop
```

An update is the same `install` of the new binary and `systemctl restart c2c-bigtop`.

Or run it as a container. `mise run docker:bigtop` builds the `bigtop` stage of
the `Dockerfile` (the binary on `debian:bookworm-slim`, as uid 65532, on
`0.0.0.0:8080`) and pushes it as `git.arzaroth.com/arzaroth/c2c-bigtop:<version>`:

```yaml
services:
  bigtop:
    image: git.arzaroth.com/arzaroth/c2c-bigtop:0.4.1
    restart: always
    command: ["--rooms", "/etc/c2c-bigtop/rooms.json"]
    volumes:
      - ./rooms.json:/etc/c2c-bigtop/rooms.json:ro   # owned by 65532, mode 0600
    ports:
      - "127.0.0.1:7331:8080"
```

To serve only your own rooms, give the bigtop a rooms file mapping each room
to a room key, and add `--rooms /etc/c2c-bigtop/rooms.json` to `ExecStart`.
Create it unreadable from the start rather than tightening it afterwards:

```sh
install -d -o c2c -m700 /etc/c2c-bigtop
install -o c2c -m600 /dev/null /etc/c2c-bigtop/rooms.json
printf '{"standup": "%s"}\n' "$(openssl rand -hex 16)" > /etc/c2c-bigtop/rooms.json
```

Hosts claim a reserved room with `--room-key` (or `C2C_ROOM_KEY`). Adding a room
or changing a key means restarting the bigtop; hosts reconnect on their own.

Then put TLS in front of it with [Caddyfile](Caddyfile) or
[nginx.conf](nginx.conf), and point hosts at it:

```sh
c2c host --bigtop wss://bigtop.example.com --room standup --token <secret>
```

## What the proxy has to get right

Two things, and only one of them is obvious.

**Pass the upgrade through.** Caddy's `reverse_proxy` does this on its own.
nginx does **not**: without `proxy_set_header Upgrade` and `Connection`, the
handshake returns 200 instead of 101 and every bozo sits at "offline"
retrying. That looks like a broken bigtop rather than a proxy problem.

**Do not time out idle connections.** A bozo watching without typing sends
nothing for minutes. nginx's default `proxy_read_timeout` is 60s, which would
cut healthy connections repeatedly. The bigtop already pings every 15s and
drops peers that miss a pong, so dead connections are detected without the
proxy's help. Both configs here set the timeouts accordingly.

## Checking it works

`GET /healthz` returns `{"ok":true,"rooms":N}` and is the fastest way to tell
whether the proxy reaches the bigtop at all.

If the uplink will not connect, `c2c ctl status` shows the bigtop line as
disconnected, and the host's `~/.c2c-conv/<session>/ringmaster.log` says why:
the uplink's connection thread logs the actual failure, and the handshake logs
what the bigtop answered.

```
[bigtop] cannot reach big.example.com:443: ConnectionRefused   # nothing listening
[bigtop] cannot reach big.example.com:443: TlsCertificateNotVerified   # untrusted certificate
[bigtop] cannot reach big.example.com:443: UnknownHostName     # bad hostname
[bigtop] refused: HTTP/1.1 401 bad token                       # room claimed under another token
[bigtop] refused: HTTP/1.1 409 room already has a host         # a second host on the room
```

## What has actually been tested

The `wss://` path was verified end to end against a TLS terminator in front of
the bigtop with the earlier node server: uplink connected, a bozo joined over
TLS, a message reached the session and the pane stream came back. The Zig
uplink's TLS client (std's, with the system CA bundle, verification on) has
been checked against a public `wss://` server; every host and bigtop pairing
is in the conformance suite over plain `ws://`.

A websocket upgrade has since been carried end to end through a real
HTTP-aware proxy - Cloudflare's edge, via `c2c host --tunnel` - so the protocol
survives header rewriting rather than only a TCP pipe.

Still untested specifically: **these two config files.** nginx and Caddy are
not installed on the machine this was built on, so the directives below are
informed by the failure mode rather than proven against it. Check for a `101`
on the first bozo connection.
