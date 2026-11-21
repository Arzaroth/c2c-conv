# Kick and rotate

The link is the whole credential, and a link that has been sent is one you no
longer control. Before these, the only undo was `c2c stop`, which ended the
claude session everyone was working in.

## kick

```sh
c2c ctl kick 01a8c1a0     # by id, or by name
```

Disconnects one bozo with a `bye` (`the host closed your connection`). It
revokes nothing: they still hold a working link and can walk back in. It is for
"you are in the wrong session". `c2c ctl status` and `who` list each bozo with
its id, because two bozos called `bozo` is the normal case; a name matching more
than one is refused rather than guessed. Also a whiteface command, from the
circus tab ([circus.md](circus.md)). Recorded as `kick` in the
[ledger](ledger.md).

## rotate

```sh
c2c ctl rotate
```

Puts everybody out, replaces the bozo token **and** the whiteface token, and
prints the new links, the whiteface one included. Every URL handed out stops
working, the old whiteface link too: rotating only the share link would leave an
old `w=` to paste onto the new `t=`. On a bigtop the uplink drops the room and
reclaims it under the new token at once. The claude session is untouched;
nobody loses work. A tunnel keeps its URL: only the query string changes.

Bozos are told (`bye`: `the host reset the link`) and closed *before* the tokens
change, so a browser stops retrying instead of reconnecting into a 401
([../architecture/security.md](../architecture/security.md#taking-a-link-back)).
The new tokens go into `ringmaster.json` and the snapshot, so `c2c invite` and a
later [restart](restart.md) carry them. Rotate stays off the whiteface: it mints
the secret, its reply is the only place the new link exists, and it would cut
the socket that asked.

## Sources

- `zig/src/server.zig` (`rotate`, `control` `kick`, `pick`, `findBozo`, `closeConn`)
- `zig/src/cli.zig` (`ctl`, `printLinks`)
- `test/conformance.test.ts` ("rotate puts everyone out and only the new link works")
