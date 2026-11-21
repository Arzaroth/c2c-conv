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
    if (std.mem.eql(u8, sub, "zavatta") or std.mem.eql(u8, sub, "mcp")) return cli.zavatta(init, rest);
    if (std.mem.eql(u8, sub, "version") or std.mem.eql(u8, sub, "--version")) {
        std.debug.print("c2c-conv {s}\n", .{@import("version.zig").string});
        return;
    }
    if (std.mem.eql(u8, sub, "bigtop") or std.mem.eql(u8, sub, "broker")) return cli.bigtop(init, rest);
    if (std.mem.eql(u8, sub, "restart") or std.mem.eql(u8, sub, "resume")) return cli.restart(init, rest);
    if (std.mem.eql(u8, sub, "spike")) return @import("spike.zig").run(init, rest);
    std.debug.print(
        \\usage: c2c host [--session S] [--port P] [--bind H] [--token T] [--cwd D] [--yolo] [-- claude args]
        \\       c2c ctl <command> [args] [--session S]
        \\       c2c stop [--session S]
        \\       c2c spike [--cols N] [--rows N] --script FILE [-- command...]
        \\
    , .{});
    std.process.exit(2);
}
