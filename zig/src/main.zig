const std = @import("std");

test {
    _ = @import("screen.zig");
    _ = @import("keys.zig");
    _ = @import("policy.zig");
    _ = @import("outbox.zig");
    _ = @import("ws.zig");
    _ = @import("sys.zig");
    _ = @import("lane.zig");
    _ = @import("server.zig");
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const sub = if (args.len > 1) args[1] else "";
    if (std.mem.eql(u8, sub, "spike")) return @import("spike.zig").run(init, args[2..]);
    std.debug.print("usage: c2c spike [--cols N] [--rows N] --script FILE [-- command...]\n", .{});
    std.process.exit(2);
}
