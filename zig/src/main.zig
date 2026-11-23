const std = @import("std");

test {
    _ = @import("screen.zig");
    _ = @import("keys.zig");
    _ = @import("policy.zig");
    _ = @import("outbox.zig");
    _ = @import("ws.zig");
    _ = @import("lane.zig");
    _ = @import("server.zig");
    _ = @import("transcript.zig");
    _ = @import("ledger.zig");
    _ = @import("snapshot.zig");
    _ = @import("bigtop.zig");
    _ = @import("uplink.zig");
    _ = @import("wsclient.zig");
    _ = @import("tunnel.zig");
    _ = @import("zavatta.zig");
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const sub = if (args.len > 1) args[1] else "";
    const rest = if (args.len > 2) args[2..] else &.{};
    const cli = @import("cli.zig");
    if (std.mem.eql(u8, sub, "host")) return cli.host(init, rest);
    if (std.mem.eql(u8, sub, "stop")) return cli.stop(init, rest);
    if (std.mem.eql(u8, sub, "ctl")) return cli.ctl(init, rest);
    if (std.mem.eql(u8, sub, "log")) return cli.log(init, rest);
    if (std.mem.eql(u8, sub, "say")) return cli.say(init, rest);
    if (std.mem.eql(u8, sub, "invite")) return cli.invite(init, rest);
    if (std.mem.eql(u8, sub, "attach")) {
        std.debug.print("there is no attach any more: open your whiteface link (c2c invite prints it), or use c2c ctl\n", .{});
        std.process.exit(1);
    }
    if (std.mem.eql(u8, sub, "zavatta") or std.mem.eql(u8, sub, "mcp")) return cli.zavatta(init, rest);
    if (std.mem.eql(u8, sub, "version") or std.mem.eql(u8, sub, "--version")) {
        try @import("sys.zig").writeAll(1, "c2c-conv " ++ @import("version.zig").string ++ "\n");
        return;
    }
    if (std.mem.eql(u8, sub, "bigtop") or std.mem.eql(u8, sub, "broker")) return cli.bigtop(init, rest);
    if (std.mem.eql(u8, sub, "restart") or std.mem.eql(u8, sub, "resume")) return cli.restart(init, rest);
    if (std.mem.eql(u8, sub, "spike")) return @import("spike.zig").run(init, rest);
    try @import("sys.zig").writeAll(1, USAGE);
    const asked = sub.len == 0 or std.mem.eql(u8, sub, "help") or std.mem.eql(u8, sub, "--help") or std.mem.eql(u8, sub, "-h");
    if (!asked) std.process.exit(2);
}

const USAGE =
    \\c2c-conv - share one Claude Code session with other people
    \\
    \\usage:
    \\  c2c host [-s NAME] [-p PORT] [--bind ADDR] [--cwd DIR] [--tunnel]
    \\           [--yolo | --mode gallery|yolo] [--outbox drain|through]
    \\           [--bigtop wss://HOST] [--room NAME] [--room-key KEY] [--token SECRET]
    \\           [-- <claude args>]
    \\  c2c invite [-s NAME]   the links again, the whiteface one included
    \\  c2c say <text>         post a line to the f2f lane, which claude never sees
    \\  c2c ctl <status|who|list|mode gallery|mode yolo|trust WHO gallery|yolo|default
    \\           |approve ID|deny ID|approve-next|deny-next|approve-all|deny-all
    \\           |outbox|cancel ID|cancel-all|bump ID|say TEXT|kick ID|rotate>
    \\  c2c restart [-s NAME]  a new server for a running session: same links, claude resumed
    \\  c2c log [-s NAME] [--f2f] [--kind K,K] [--grep TEXT] [-n N]
    \\                         what happened: the lane, who sent what, releases, keys, joins
    \\  c2c stop [-s NAME]
    \\  c2c version
    \\  c2c bigtop [--port PORT] [--bind ADDR] [--rooms FILE]
    \\  c2c zavatta [-s NAME] [--url URL] [--name WHO] [--no-push]
    \\                         join a session as an AI bozo (MCP), with channel push
    \\
    \\who may send:
    \\  mode <m>         the room default, for everyone the host has not singled out
    \\  trust WHO <m>    one bozo, whatever the room does. "default" puts them back
    \\  who              the roster: who is in the circus, and what each of them may do
    \\
    \\the outbox:
    \\  drain (default)  one message at a time, each waiting for the last turn to end
    \\  through          type into a working session and let claude queue it itself
    \\
    \\transports:
    \\  loopback + ssh   default, nothing to deploy
    \\  --bind ADDR      serve a LAN or tailnet address directly
    \\  --bigtop URL     dial out to a bigtop, works through NAT both ends
    \\  --tunnel         public URL via cloudflared, nothing to deploy or forward
    \\
    \\a bigtop:
    \\  --rooms FILE     serve only the rooms in FILE ({"room": "room key"}); only a
    \\                   host with the key claims one, it outlives its host, and bozos
    \\                   wait in it for the host to dial in (host: --room-key or
    \\                   C2C_ROOM_KEY)
    \\
    \\the host is the whiteface: there is no attach. state lives in ~/.c2c-conv/<session>
    \\
;
