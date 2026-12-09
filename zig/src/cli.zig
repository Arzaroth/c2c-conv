const std = @import("std");
const c = @import("c");

const sys = @import("sys.zig");
const policy = @import("policy.zig");
const Server = @import("server.zig").Server;
const outbox = @import("outbox.zig");

const Options = struct {
    session: []const u8 = "c2c",
    port: u16 = 7331,
    bind: []const u8 = "127.0.0.1",
    token: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    mode: policy.Mode = .gallery,
    outbox: outbox.Mode = .drain,
    kinds: std.ArrayList([]const u8) = .empty,
    grep: ?[]const u8 = null,
    limit: i64 = 100,
    bigtop: ?[]const u8 = null,
    room: ?[]const u8 = null,
    room_key: ?[]const u8 = null,
    tunnel: bool = false,
    url: ?[]const u8 = null,
    name: ?[]const u8 = null,
    push: bool = true,
    rest: std.ArrayList([]const u8) = .empty,
    passthrough: std.ArrayList([]const u8) = .empty,
};

fn parse(arena: std.mem.Allocator, args: []const [:0]const u8) !Options {
    var o: Options = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        const eql = std.mem.eql;
        if (eql(u8, a, "--")) {
            for (args[i + 1 ..]) |p| try o.passthrough.append(arena, p);
            break;
        } else if (eql(u8, a, "--session") or eql(u8, a, "-s")) {
            i += 1;
            o.session = args[i];
        } else if (eql(u8, a, "--port") or eql(u8, a, "-p")) {
            i += 1;
            o.port = std.fmt.parseInt(u16, args[i], 10) catch die("--port must be a port number, not \"{s}\"", .{args[i]});
        } else if (eql(u8, a, "--bind")) {
            i += 1;
            o.bind = args[i];
        } else if (eql(u8, a, "--token")) {
            i += 1;
            o.token = args[i];
        } else if (eql(u8, a, "--cwd")) {
            i += 1;
            o.cwd = args[i];
        } else if (eql(u8, a, "--yolo")) {
            o.mode = .yolo;
        } else if (eql(u8, a, "--mode")) {
            i += 1;
            o.mode = policy.asMode(args[i]) catch die("--mode must be gallery or yolo, not \"{s}\"", .{args[i]});
        } else if (eql(u8, a, "--outbox")) {
            i += 1;
            o.outbox = std.meta.stringToEnum(outbox.Mode, args[i]) orelse die("--outbox must be drain or through, not \"{s}\"", .{args[i]});
        } else if (eql(u8, a, "--bigtop") or eql(u8, a, "--broker")) {
            i += 1;
            o.bigtop = args[i];
        } else if (eql(u8, a, "--url")) {
            i += 1;
            o.url = args[i];
        } else if (eql(u8, a, "--name")) {
            i += 1;
            o.name = args[i];
        } else if (eql(u8, a, "--no-push")) {
            o.push = false;
        } else if (eql(u8, a, "--tunnel")) {
            o.tunnel = true;
        } else if (eql(u8, a, "--room")) {
            i += 1;
            o.room = args[i];
        } else if (eql(u8, a, "--room-key")) {
            i += 1;
            o.room_key = args[i];
        } else if (eql(u8, a, "--f2f")) {
            try o.kinds.append(arena, "f2f");
        } else if (eql(u8, a, "--kind")) {
            i += 1;
            var parts = std.mem.splitScalar(u8, args[i], ',');
            while (parts.next()) |k| if (k.len > 0) try o.kinds.append(arena, k);
        } else if (eql(u8, a, "--grep")) {
            i += 1;
            o.grep = args[i];
        } else if (eql(u8, a, "-n") or eql(u8, a, "--limit")) {
            i += 1;
            o.limit = std.fmt.parseInt(i64, args[i], 10) catch 100;
            if (o.limit <= 0) o.limit = 100;
        } else if (eql(u8, a, "--no-attach")) {
            // There is no attach: the host is always the whiteface.
        } else {
            try o.rest.append(arena, a);
        }
    }
    return o;
}

fn die(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print(fmt ++ "\n", args);
    std.process.exit(1);
}

fn stateDir(arena: std.mem.Allocator, env: *const std.process.Environ.Map, session: []const u8) ![]const u8 {
    const home = env.get("HOME") orelse return error.NoHome;
    return std.fmt.allocPrint(arena, "{s}/.c2c-conv/{s}", .{ home, session });
}

fn fileExists(path: [:0]const u8) bool {
    return c.access(path.ptr, c.F_OK) == 0;
}

pub fn host(init: std.process.Init, args: []const [:0]const u8) !void {
    const arena = init.arena.allocator();
    const o = try parse(arena, args);
    const dir = try stateDir(arena, init.environ_map, o.session);
    sys.mkdirs(dir, 0o700);

    const ctl_path = try std.fmt.allocPrintSentinel(arena, "{s}/control.sock", .{dir}, 0);
    if (sys.connectUnix(ctl_path)) |fd| {
        _ = c.close(fd);
        std.debug.print("session \"{s}\" is already running - c2c stop -s {s} first\n", .{ o.session, o.session });
        std.process.exit(1);
    } else |_| {}

    const meta = try std.fmt.allocPrintSentinel(arena, "{s}/ringmaster.json", .{dir}, 0);
    _ = c.unlink(meta.ptr);

    // A bigtop refuses a short token, and the uplink would retry forever with
    // nothing on screen saying why.
    if (o.token) |t| if (t.len < 8 or t.len > 256) die("--token must be 8 to 256 characters: it is the only thing protecting the session", .{});
    const room_key = o.room_key orelse init.environ_map.get("C2C_ROOM_KEY");
    if (room_key) |k| if (k.len < 8 or k.len > 256) die("the room key must be 8 to 256 characters, like the one in the bigtop's rooms file", .{});
    // Caught here rather than by the server after the fork, which would only
    // point at a log: a second shared session hits it every time.
    if (sys.listenTcp(o.bind, o.port)) |fd| {
        _ = c.close(fd);
    } else |err| switch (err) {
        error.AddressInUse => die("port {d} is already in use - pick another with -p", .{o.port}),
        error.BadHost => die("--bind takes an IPv4 address, not \"{s}\"", .{o.bind}),
        else => {},
    }

    const token_hex = sys.randomHex(16);
    const wf_hex = sys.randomHex(16);
    const token = o.token orelse try arena.dupe(u8, &token_hex);
    const whiteface = try arena.dupe(u8, &wf_hex);

    const cwd = if (o.cwd) |d| try arena.dupeSentinel(u8, d, 0) else blk: {
        var buf: [4096]u8 = undefined;
        const got = c.getcwd(&buf, buf.len) orelse return error.NoCwd;
        break :blk try arena.dupeSentinel(u8, std.mem.span(got), 0);
    };

    const claude = try splitResume(arena, o.passthrough.items);
    try launch(init, dir, .{
        .session = o.session,
        .state_dir = dir,
        .port = o.port,
        .bind = o.bind,
        .token = token,
        .whiteface = whiteface,
        .mode = o.mode,
        .cwd = cwd,
        .argv = try claudeArgv(arena, claude.resume_id, claude.rest),
        .home = init.environ_map.get("HOME") orelse "/",
        .outbox_mode = o.outbox,
        .claude_args = claude.rest,
        .resume_id = claude.resume_id,
        .bigtop = if (o.bigtop) |url| .{ .url = url, .room = o.room orelse o.session, .key = room_key } else null,
        .tunnel = o.tunnel,
        .cloudflared = try @import("tunnel.zig").resolve(arena, init.environ_map, cwd),
    });
    try printInvite(arena, dir, .{ .session = o.session, .what = "is live", .wants_tunnel = o.tunnel, .mode = o.mode, .outbox_mode = o.outbox });
    noteDialog(arena, dir);
}

const Meta = struct {
    url: []const u8,
    tunnel: ?[]const u8 = null,
    whitefaceUrl: []const u8,
    bigtop: ?struct { url: []const u8 } = null,
};

fn readMeta(arena: std.mem.Allocator, dir: []const u8) ?Meta {
    const path = std.fmt.allocPrintSentinel(arena, "{s}/ringmaster.json", .{dir}, 0) catch return null;
    const fd = c.open(path.ptr, c.O_RDONLY);
    if (fd < 0) return null;
    defer _ = c.close(fd);
    var buf: [8192]u8 = undefined;
    const n = c.read(fd, &buf, buf.len);
    if (n <= 0) return null;
    return std.json.parseFromSliceLeaky(Meta, arena, buf[0..@intCast(n)], .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch null;
}

const Shown = struct {
    session: []const u8,
    what: []const u8,
    wants_tunnel: bool = false,
    mode: ?policy.Mode = null,
    outbox_mode: ?outbox.Mode = null,
};

// The links as the server wrote them, waiting for a tunnel's URL when one was
// asked for: cloudflared takes a few seconds to announce it.
fn printLinks(arena: std.mem.Allocator, dir: []const u8, session: []const u8, what: []const u8, wants_tunnel: bool) !void {
    try printInvite(arena, dir, .{ .session = session, .what = what, .wants_tunnel = wants_tunnel });
}

fn printInvite(arena: std.mem.Allocator, dir: []const u8, shown: Shown) !void {
    var meta = readMeta(arena, dir) orelse return error.NoMeta;
    var tries: usize = 0;
    while (shown.wants_tunnel and meta.tunnel == null and tries < 60) : (tries += 1) {
        _ = c.usleep(500_000);
        meta = readMeta(arena, dir) orelse meta;
    }
    const local = try parseLocal(arena, meta.url);
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "c2c-conv {s} - session \"{s}\" {s}\n\n  how your bozo gets in:\n", .{ @import("version.zig").string, shown.session, shown.what });
    if (meta.tunnel) |t| try out.print(arena, "    tunnel    {s}\n              a public cloudflared URL: anyone with the link can reach it\n", .{t});
    if (meta.bigtop) |b| try out.print(arena, "    bigtop    {s}\n              works through NAT on both sides, nothing to forward\n", .{b.url});

    const wide = std.mem.eql(u8, local.host, "0.0.0.0");
    const loopback = std.mem.startsWith(u8, local.host, "127.") or std.mem.eql(u8, local.host, "localhost");
    const forward_to = if (wide or loopback) "127.0.0.1" else local.host;
    var host_buf: [256]u8 = undefined;
    const hostname = if (c.gethostname(&host_buf, host_buf.len) == 0) std.mem.sliceTo(&host_buf, 0) else "this-machine";
    const user = std.mem.span(c.getenv("USER") orelse @as([*c]u8, @constCast("you")));
    try out.print(arena, "    ssh       ssh -N -L {d}:{s}:{d} {s}@{s}\n              then open http://127.0.0.1:{d}/?t={s}\n", .{ local.port, forward_to, local.port, user, hostname, local.port, local.token });

    const tailnet = tailscaleAddress(arena);
    if (wide) {
        for (try lanAddresses(arena)) |address| {
            const label = if (tailnet != null and std.mem.eql(u8, address, tailnet.?)) "tailscale" else "lan      ";
            try out.print(arena, "    {s} http://{s}:{d}/?t={s}\n", .{ label, address, local.port, local.token });
        }
    } else if (!loopback) {
        try out.print(arena, "    direct    {s}\n", .{meta.url});
    }
    if (loopback) if (tailnet) |t| try out.print(arena, "    tailscale rebind with --bind {s} to serve the tailnet directly\n", .{t});

    try out.print(arena, "\n  your own link, which makes you the whiteface (keep it to yourself):\n    {s}\n    it gives you approve, deny, the mode switch and the keypad in the browser\n\n", .{meta.whitefaceUrl});
    if (shown.outbox_mode) |m| try out.appendSlice(arena, if (m == .through) "  outbox      through - messages are typed into a working session, and claude queues them\n\n" else "  outbox      drain - one message at a time, each waits for the last turn to finish\n\n");
    if (shown.mode != null) try out.appendSlice(arena, "  the clowns can talk to each other without claude hearing it:\n    c2c say \"...\"   post to the f2f lane; theirs show in the whiteface's f2f tab\n\n");
    if (shown.mode == .yolo) try out.appendSlice(arena, "warning: in yolo. Any bozo with the link runs commands as you. Keep the link tight.\n\n");
    if (!loopback and shown.mode != null) try out.print(arena, "warning: bound to {s}, so anyone who can reach this port and\n         guess the token can watch. Prefer ssh forwarding or --bigtop.\n\n", .{local.host});
    if (shown.wants_tunnel and meta.tunnel == null) try out.appendSlice(arena, "note: cloudflared has not reported a URL yet; c2c invite prints it once it has.\n\n");
    try sys.writeAll(1, out.items);
}

const Local = struct { host: []const u8, port: u16, token: []const u8 };

fn parseLocal(arena: std.mem.Allocator, url: []const u8) !Local {
    _ = arena;
    const rest = url[(std.mem.indexOf(u8, url, "://") orelse return error.BadUrl) + 3 ..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    const authority = rest[0..slash];
    const colon = std.mem.lastIndexOfScalar(u8, authority, ':') orelse return error.BadUrl;
    const t = std.mem.indexOf(u8, url, "t=") orelse return error.BadUrl;
    const token_end = std.mem.indexOfScalarPos(u8, url, t, '&') orelse url.len;
    return .{ .host = authority[0..colon], .port = try std.fmt.parseInt(u16, authority[colon + 1 ..], 10), .token = url[t + 2 .. token_end] };
}

// Only addresses that are listening: a socket bound to one address does not
// answer on the others, so these are listed for a 0.0.0.0 bind alone.
fn lanAddresses(arena: std.mem.Allocator) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var head: ?*c.struct_ifaddrs = null;
    if (c.getifaddrs(&head) != 0) return list.items;
    defer c.freeifaddrs(head);
    var it = head;
    while (it) |ifa| : (it = ifa.ifa_next) {
        const addr = ifa.ifa_addr orelse continue;
        if (addr.*.sa_family != c.AF_INET or ifa.ifa_flags & c.IFF_LOOPBACK != 0) continue;
        const in: *const c.struct_sockaddr_in = @ptrCast(@alignCast(addr));
        var buf: [16]u8 = undefined;
        const text = c.inet_ntop(c.AF_INET, &in.sin_addr, &buf, buf.len) orelse continue;
        try list.append(arena, try arena.dupe(u8, std.mem.span(text)));
    }
    return list.items;
}

fn tailscaleAddress(arena: std.mem.Allocator) ?[]const u8 {
    const pipe = c.popen("tailscale ip -4 2>/dev/null", "r") orelse return null;
    defer _ = c.pclose(pipe);
    var buf: [64]u8 = undefined;
    const line = c.fgets(&buf, buf.len, pipe) orelse return null;
    const text = std.mem.trim(u8, std.mem.span(line), " \r\n");
    if (text.len == 0) return null;
    return arena.dupe(u8, text) catch null;
}

// After host: a session that opens on a dialog (workspace trust, usually)
// holds every message until it is answered, and with no attach the host
// answers it from the whiteface keypad.
fn noteDialog(arena: std.mem.Allocator, dir: []const u8) void {
    var tries: usize = 0;
    while (tries < 30) : (tries += 1) {
        _ = c.usleep(200_000);
        const reply = (request(arena, dir, "{\"cmd\":\"status\"}") catch null) orelse return;
        if (std.mem.indexOf(u8, reply, "\"state\":\"dialog\"") != null) {
            sys.writeAll(1, "note: the session is waiting on a dialog (workspace trust?).\n      answer it from your whiteface link's keypad - bozo messages are held until it clears.\n\n") catch {};
            return;
        }
        if (std.mem.indexOf(u8, reply, "\"state\":\"prompt\"") != null) return;
    }
}

const ClaudeArgs = struct {
    resume_id: ?[]const u8 = null,
    rest: []const []const u8,
};

// A bare --resume opens claude's picker and stays in the rest.
fn splitResume(arena: std.mem.Allocator, args: []const []const u8) !ClaudeArgs {
    var rest: std.ArrayList([]const u8) = .empty;
    var id: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        const resume_flag = std.mem.eql(u8, a, "--resume") or std.mem.eql(u8, a, "-r");
        if (resume_flag and i + 1 < args.len and !std.mem.startsWith(u8, args[i + 1], "-")) {
            id = args[i + 1];
            i += 1;
        } else if (std.mem.startsWith(u8, a, "--resume=")) {
            id = a["--resume=".len..];
        } else try rest.append(arena, a);
    }
    return .{ .resume_id = id, .rest = rest.items };
}

fn claudeArgv(arena: std.mem.Allocator, resume_id: ?[]const u8, args: []const []const u8) ![]const ?[*:0]const u8 {
    const split = try splitResume(arena, args);
    var argv: std.ArrayList(?[*:0]const u8) = .empty;
    try argv.append(arena, "claude");
    if (resume_id orelse split.resume_id) |id| {
        try argv.append(arena, "--resume");
        try argv.append(arena, (try arena.dupeSentinel(u8, id, 0)).ptr);
    }
    for (split.rest) |p| try argv.append(arena, (try arena.dupeSentinel(u8, p, 0)).ptr);
    try argv.append(arena, null);
    return argv.items;
}

test "--resume is taken out of claude's arguments, once, whichever way it is spelled" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const spaced = try splitResume(a, &.{ "--model", "opus", "--resume", "abc", "--verbose" });
    try std.testing.expectEqualStrings("abc", spaced.resume_id.?);
    try std.testing.expectEqual(@as(usize, 3), spaced.rest.len);
    try std.testing.expectEqualStrings("--verbose", spaced.rest[2]);
    try std.testing.expectEqualStrings("def", (try splitResume(a, &.{"--resume=def"})).resume_id.?);
    try std.testing.expectEqualStrings("ghi", (try splitResume(a, &.{ "-r", "ghi" })).resume_id.?);

    const picker = try splitResume(a, &.{ "--resume", "--model", "opus" });
    try std.testing.expect(picker.resume_id == null);
    try std.testing.expectEqual(@as(usize, 3), picker.rest.len);

    const argv = try claudeArgv(a, "abc", &.{ "--resume", "abc", "--model", "opus" });
    var resumes: usize = 0;
    for (argv) |p| if (p) |s| {
        if (std.mem.eql(u8, std.mem.span(s), "--resume")) resumes += 1;
    };
    try std.testing.expectEqual(@as(usize, 1), resumes);
}

// Forks the server into its own session, logging to the state dir, and
// returns once it has written ringmaster.json.
fn launch(init: std.process.Init, dir: []const u8, cfg: @import("server.zig").Config) !void {
    const arena = init.arena.allocator();
    const meta = try std.fmt.allocPrintSentinel(arena, "{s}/ringmaster.json", .{dir}, 0);
    _ = c.unlink(meta.ptr);
    const pid = c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        _ = c.setsid();
        const log_path = try std.fmt.allocPrintSentinel(arena, "{s}/ringmaster.log", .{dir}, 0);
        const fd = c.open(log_path.ptr, c.O_WRONLY | c.O_CREAT | c.O_APPEND, @as(c_uint, 0o600));
        const devnull = c.open("/dev/null", c.O_RDONLY, @as(c_uint, 0));
        if (devnull >= 0) _ = c.dup2(devnull, 0);
        if (fd >= 0) {
            _ = c.dup2(fd, 1);
            _ = c.dup2(fd, 2);
        }
        // The parent's I/O thread pool does not survive fork: its workers
        // stay behind, and the first async call (name resolution, for the
        // bigtop uplink) waits for them forever.
        var threaded: std.Io.Threaded = .init(init.gpa, .{ .environ = init.minimal.environ });
        Server.run(init.gpa, threaded.io(), cfg) catch |err| {
            std.debug.print("[ringmaster] failed: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        };
        std.process.exit(0);
    }
    var tries: usize = 0;
    while (!fileExists(meta) and tries < 150) : (tries += 1) {
        var status: c_int = 0;
        if (c.waitpid(pid, &status, c.WNOHANG) == pid) break;
        _ = c.usleep(100_000);
    }
    if (!fileExists(meta)) {
        std.debug.print("ringmaster failed to start - see {s}/ringmaster.log\n", .{dir});
        std.process.exit(1);
    }
}

// A new server for a running session, after a hotfix or a crash: the old one
// hands over (or is found dead), and the new one resumes claude's conversation
// and puts back the links, the lane and both queues (decision 0018).
pub fn restart(init: std.process.Init, args: []const [:0]const u8) !void {
    const arena = init.arena.allocator();
    const o = try parse(arena, args);
    const dir = try stateDir(arena, init.environ_map, o.session);
    const ctl_path = try std.fmt.allocPrintSentinel(arena, "{s}/control.sock", .{dir}, 0);
    const meta_path = try std.fmt.allocPrintSentinel(arena, "{s}/ringmaster.json", .{dir}, 0);

    if (request(arena, dir, "{\"cmd\":\"handover\"}") catch null) |_| {
        var tries: usize = 0;
        while (fileExists(ctl_path) and tries < 300) : (tries += 1) _ = c.usleep(50_000);
    }
    if (fileExists(ctl_path)) {
        if (metaPid(arena, meta_path)) |pid| {
            // After a crash the pid in ringmaster.json may belong to anything
            // by now: only a c2c server is killed.
            if (isServer(pid)) {
                std.debug.print("the ringmaster (pid {d}) did not hand over, killing it\n", .{pid});
                _ = c.kill(pid, c.SIGKILL);
                _ = c.usleep(300_000);
            }
        }
    }

    const snap_path = try std.fmt.allocPrintSentinel(arena, "{s}/snapshot.json", .{dir}, 0);
    const snap = @import("snapshot.zig").read(arena, snap_path) catch {
        std.debug.print("nothing saved for \"{s}\" to restart from - c2c host starts one\n", .{o.session});
        std.process.exit(1);
    };
    _ = c.unlink(ctl_path.ptr);

    const wf_hex = sys.randomHex(16);
    const whiteface = snap.whiteface orelse try arena.dupe(u8, &wf_hex);
    try launch(init, dir, .{
        .session = snap.session,
        .state_dir = dir,
        .port = snap.port,
        .bind = snap.bind,
        .token = snap.token,
        .whiteface = whiteface,
        .mode = snap.mode,
        .cwd = try arena.dupeSentinel(u8, snap.claude.cwd, 0),
        .argv = try claudeArgv(arena, snap.claude.sessionId, snap.claude.args),
        .home = init.environ_map.get("HOME") orelse "/",
        .outbox_mode = snap.outboxMode,
        .claude_args = snap.claude.args,
        .resumed = snap,
        .bigtop = snap.bigtop,
        .tunnel = snap.tunnel.wanted,
        .cloudflared = try @import("tunnel.zig").resolve(arena, init.environ_map, snap.claude.cwd),
    });

    try printLinks(arena, dir, snap.session, "has a new ringmaster", snap.tunnel.wanted);
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena,
        \\  claude      {s}
        \\  kept        mode {s}, {d} f2f lines, {d} held, {d} in the outbox
        \\  trust is per connection, so anyone trusted personally is back on the room default.
        \\
    , .{
        if (snap.claude.sessionId != null) "resumed its conversation" else "started fresh: its session was never found",
        @tagName(snap.mode),
        snap.f2f.len,
        snap.pending.len,
        snap.outbox.len,
    });
    try sys.writeAll(1, out.items);
}

// The server is forked from c2c host or c2c restart without exec, so its
// command line is theirs.
fn isServer(pid: c.pid_t) bool {
    if (pid <= 0 or c.kill(pid, 0) != 0) return false;
    var path_buf: [64]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}/cmdline", .{pid}, 0) catch return false;
    const fd = c.open(path.ptr, c.O_RDONLY | c.O_CLOEXEC);
    if (fd < 0) return false;
    defer _ = c.close(fd);
    var buf: [4096]u8 = undefined;
    const n = c.read(fd, &buf, buf.len);
    if (n <= 0) return false;
    var args = std.mem.splitScalar(u8, buf[0..@intCast(n)], 0);
    const argv0 = args.next() orelse return false;
    if (!std.mem.eql(u8, std.fs.path.basename(argv0), "c2c")) return false;
    const sub = args.next() orelse return false;
    return std.mem.eql(u8, sub, "host") or std.mem.eql(u8, sub, "restart") or std.mem.eql(u8, sub, "resume");
}

fn metaPid(arena: std.mem.Allocator, path: [:0]const u8) ?c.pid_t {
    const fd = c.open(path.ptr, c.O_RDONLY);
    if (fd < 0) return null;
    defer _ = c.close(fd);
    var buf: [4096]u8 = undefined;
    const n = c.read(fd, &buf, buf.len);
    if (n <= 0) return null;
    const parsed = std.json.parseFromSliceLeaky(struct { pid: c.pid_t }, arena, buf[0..@intCast(n)], .{ .ignore_unknown_fields = true }) catch return null;
    return parsed.pid;
}

// Sends one request and returns the reply line, or null when nothing listens.
fn request(arena: std.mem.Allocator, dir: []const u8, json: []const u8) !?[]const u8 {
    const ctl_path = try std.fmt.allocPrint(arena, "{s}/control.sock", .{dir});
    const fd = sys.connectUnix(ctl_path) catch return null;
    defer _ = c.close(fd);
    try sys.writeAll(fd, json);
    try sys.writeAll(fd, "\n");
    var reply: std.ArrayList(u8) = .empty;
    var buf: [4096]u8 = undefined;
    while (std.mem.indexOfScalar(u8, reply.items, '\n') == null) {
        var fds = [_]c.struct_pollfd{.{ .fd = fd, .events = c.POLLIN, .revents = 0 }};
        if (c.poll(&fds, 1, 10_000) <= 0) return error.Timeout;
        const n = c.read(fd, &buf, buf.len);
        if (n <= 0) break;
        try reply.appendSlice(arena, buf[0..@intCast(n)]);
    }
    const end = std.mem.indexOfScalar(u8, reply.items, '\n') orelse reply.items.len;
    return reply.items[0..end];
}

pub fn stop(init: std.process.Init, args: []const [:0]const u8) !void {
    const arena = init.arena.allocator();
    const o = try parse(arena, args);
    const dir = try stateDir(arena, init.environ_map, o.session);
    if (try request(arena, dir, "{\"cmd\":\"stop\"}")) |_| {
        const ctl_path = try std.fmt.allocPrintSentinel(arena, "{s}/control.sock", .{dir}, 0);
        var tries: usize = 0;
        while (fileExists(ctl_path) and tries < 100) : (tries += 1) _ = c.usleep(50_000);
    }
    // A server that died without stopping leaves its cloudflared running,
    // still a public URL, and a snapshot c2c restart would bring back.
    const snap_path = try std.fmt.allocPrintSentinel(arena, "{s}/snapshot.json", .{dir}, 0);
    if (@import("snapshot.zig").read(arena, snap_path)) |left| {
        if (left.tunnel.pid) |pid| {
            if (@import("tunnel.zig").isTunnelFor(@intCast(pid), left.port)) _ = c.kill(@intCast(pid), c.SIGTERM);
        }
    } else |_| {}
    _ = c.unlink(snap_path.ptr);
    var out: [256]u8 = undefined;
    try sys.writeAll(1, try std.fmt.bufPrint(&out, "stopped \"{s}\"\n", .{o.session}));
}

pub fn ctl(init: std.process.Init, args: []const [:0]const u8) !void {
    const arena = init.arena.allocator();
    const o = try parse(arena, args);
    const dir = try stateDir(arena, init.environ_map, o.session);
    const sub = if (o.rest.items.len > 0) o.rest.items[0] else "status";
    const rest = if (o.rest.items.len > 1) o.rest.items[1..] else &.{};
    const json = try controlRequest(arena, sub, rest) orelse {
        std.debug.print("unknown or incomplete command: ctl {s}\n", .{sub});
        std.process.exit(2);
    };
    const reply = try request(arena, dir, json) orelse {
        std.debug.print("no session \"{s}\" is running\n", .{o.session});
        std.process.exit(1);
    };
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, reply, .{}) catch {
        try sys.writeAll(1, reply);
        return;
    };
    const ok = parsed == .object and (parsed.object.get("ok") orelse std.json.Value{ .bool = false }) == .bool and parsed.object.get("ok").?.bool;
    var out: std.ArrayList(u8) = .empty;
    if (!ok) {
        const err = if (parsed == .object) (if (parsed.object.get("error")) |e| (if (e == .string) e.string else "refused") else "refused") else "refused";
        std.debug.print("{s}\n", .{err});
        std.process.exit(1);
    }
    if (std.mem.eql(u8, sub, "status")) {
        try printStatus(arena, &out, parsed.object);
    } else if (std.mem.eql(u8, sub, "who")) {
        try printWho(arena, &out, parsed.object);
    } else if (std.mem.eql(u8, sub, "rotate")) {
        try out.appendSlice(arena, "the old links are dead, and everyone who held one was put out.\n\n");
        try sys.writeAll(1, out.items);
        out.clearRetainingCapacity();
        try printLinks(arena, dir, o.session, "has new links", false);
    } else {
        try out.print(arena, "{f}\n", .{std.json.fmt(parsed, .{ .whitespace = .indent_2 })});
    }
    try sys.writeAll(1, out.items);
}

fn field(obj: std.json.ObjectMap, key: []const u8) []const u8 {
    const v = obj.get(key) orelse return "";
    return switch (v) {
        .string => |s| s,
        else => "",
    };
}

fn flag(obj: std.json.ObjectMap, key: []const u8) bool {
    const v = obj.get(key) orelse return false;
    return v == .bool and v.bool;
}

// One bozo as the host reads them, with the id: two bozos called "bozo" is
// the default, and the id is what kick and trust take.
fn bozoLine(arena: std.mem.Allocator, out: *std.ArrayList(u8), b: std.json.ObjectMap) !void {
    const name = field(b, "name");
    try out.print(arena, "  {s}  {s}", .{ field(b, "id"), name });
    if (name.len < 16) try out.appendNTimes(arena, ' ', 16 - name.len);
    try out.print(arena, "{s}{s}", .{ field(b, "mode"), if (flag(b, "trusted")) " (trusted)" else "" });
    if (flag(b, "whiteface")) try out.appendSlice(arena, "  whiteface");
    try out.print(arena, "  {s}  via {s}\n", .{ if (flag(b, "idle")) "idle" else "here", field(b, "via") });
}

fn printWho(arena: std.mem.Allocator, out: *std.ArrayList(u8), reply: std.json.ObjectMap) !void {
    try out.print(arena, "the room is {s} by default\n", .{field(reply, "mode")});
    const bozos = reply.get("bozos") orelse return;
    if (bozos != .array or bozos.array.items.len == 0) return out.appendSlice(arena, "nobody is in the circus\n");
    for (bozos.array.items) |b| if (b == .object) try bozoLine(arena, out, b.object);
}

fn printStatus(arena: std.mem.Allocator, out: *std.ArrayList(u8), reply: std.json.ObjectMap) !void {
    try out.print(arena, "session  {s}\nmode     {s}\nurl      {s}\n", .{ field(reply, "session"), field(reply, "mode"), field(reply, "url") });
    if (field(reply, "tunnel").len > 0) try out.print(arena, "tunnel   {s}\n", .{field(reply, "tunnel")});
    if (reply.get("bigtop")) |b| if (b == .object) {
        try out.print(arena, "bigtop   {s}  {s}\n", .{ if (flag(b.object, "connected")) "connected" else "disconnected", field(b.object, "url") });
    };
    const bozos = reply.get("bozos");
    if (bozos != null and bozos.? == .array and bozos.?.array.items.len > 0) {
        try out.appendSlice(arena, "bozos:\n");
        for (bozos.?.array.items) |b| if (b == .object) try bozoLine(arena, out, b.object);
    } else try out.appendSlice(arena, "bozos    none\n");
    const pending = reply.get("pending");
    if (pending != null and pending.? == .array and pending.?.array.items.len > 0) {
        try out.appendSlice(arena, "pending:\n");
        for (pending.?.array.items) |e| if (e == .object) {
            try out.print(arena, "  #{d}  {s}: {s}\n", .{ (e.object.get("id") orelse std.json.Value{ .integer = 0 }).integer, field(e.object, "bozo"), field(e.object, "text") });
        };
    } else try out.appendSlice(arena, "pending  none\n");
    const queue = reply.get("outbox");
    const mode = field(reply, "outboxMode");
    if (queue != null and queue.? == .array and queue.?.array.items.len > 0) {
        try out.print(arena, "outbox   {s}\n", .{mode});
        for (queue.?.array.items) |e| if (e == .object) {
            const sending = std.mem.eql(u8, field(e.object, "state"), "sending");
            const reason = field(e.object, "reason");
            try out.print(arena, "  o{d}  {s}: {s}  (", .{ (e.object.get("id") orelse std.json.Value{ .integer = 0 }).integer, field(e.object, "bozo"), field(e.object, "text") });
            if (sending) try out.appendSlice(arena, "going in") else if (reason.len > 0) try out.print(arena, "waiting: {s}", .{reason}) else try out.appendSlice(arena, "waiting");
            try out.appendSlice(arena, ")\n");
        };
    } else try out.print(arena, "outbox   empty ({s})\n", .{mode});
}

// The host's way into the f2f lane.
pub fn say(init: std.process.Init, args: []const [:0]const u8) !void {
    const arena = init.arena.allocator();
    const o = try parse(arena, args);
    const text = try std.mem.join(arena, " ", o.rest.items);
    if (std.mem.trim(u8, text, " ").len == 0) {
        std.debug.print("usage: c2c say <text>\n", .{});
        std.process.exit(1);
    }
    const dir = try stateDir(arena, init.environ_map, o.session);
    const json = try std.json.Stringify.valueAlloc(arena, .{ .cmd = "say", .text = text }, .{});
    const reply = try request(arena, dir, json) orelse {
        std.debug.print("no session \"{s}\" is running\n", .{o.session});
        std.process.exit(1);
    };
    if (std.mem.indexOf(u8, reply, "\"ok\":true") == null) {
        std.debug.print("{s}\n", .{reply});
        std.process.exit(1);
    }
    try sys.writeAll(1, "said\n");
}

pub fn invite(init: std.process.Init, args: []const [:0]const u8) !void {
    const arena = init.arena.allocator();
    const o = try parse(arena, args);
    const dir = try stateDir(arena, init.environ_map, o.session);
    if (readMeta(arena, dir) == null) {
        std.debug.print("no ringmaster running for session \"{s}\"\n", .{o.session});
        std.process.exit(1);
    }
    try printLinks(arena, dir, o.session, "is live", false);
}

fn controlRequest(arena: std.mem.Allocator, sub: []const u8, args: []const []const u8) !?[]const u8 {
    const eql = std.mem.eql;
    const simple = [_][]const u8{ "status", "rotate", "list", "approve-all", "deny-all", "approve-next", "deny-next", "outbox", "cancel-all", "who" };
    for (simple) |s| if (eql(u8, sub, s)) return try std.json.Stringify.valueAlloc(arena, .{ .cmd = sub }, .{});
    const ided = [_][]const u8{ "approve", "deny", "cancel", "bump" };
    for (ided) |s| if (eql(u8, sub, s)) {
        if (args.len == 0) return null;
        return try std.json.Stringify.valueAlloc(arena, .{ .cmd = sub, .id = args[0] }, .{});
    };
    if (eql(u8, sub, "mode")) {
        if (args.len == 0) return null;
        return try std.json.Stringify.valueAlloc(arena, .{ .cmd = sub, .mode = args[0] }, .{});
    }
    if (eql(u8, sub, "say")) {
        return try std.json.Stringify.valueAlloc(arena, .{ .cmd = sub, .text = try std.mem.join(arena, " ", args) }, .{});
    }
    if (eql(u8, sub, "kick")) {
        if (args.len == 0) return null;
        return try std.json.Stringify.valueAlloc(arena, .{ .cmd = sub, .who = args[0] }, .{});
    }
    if (eql(u8, sub, "trust")) {
        if (args.len < 2) return null;
        return try std.json.Stringify.valueAlloc(arena, .{ .cmd = sub, .who = args[0], .mode = args[1] }, .{});
    }
    return null;
}

pub fn log(init: std.process.Init, args: []const [:0]const u8) !void {
    const arena = init.arena.allocator();
    const o = try parse(arena, args);
    const dir = try stateDir(arena, init.environ_map, o.session);
    const path = try std.fmt.allocPrintSentinel(arena, "{s}/ledger.sqlite", .{dir}, 0);
    const rows = @import("ledger.zig").read(arena, path, .{ .kinds = o.kinds.items, .grep = o.grep, .limit = o.limit }) catch {
        std.debug.print("no ledger for session \"{s}\" at {s}\n", .{ o.session, path });
        std.process.exit(1);
    };
    var out: std.ArrayList(u8) = .empty;
    for (rows) |row| {
        var when: [32]u8 = undefined;
        const secs: c.time_t = @intCast(@divFloor(row.at, 1000));
        var tm: c.struct_tm = undefined;
        _ = c.localtime_r(&secs, &tm);
        const n = c.strftime(&when, when.len, "%Y-%m-%d %H:%M:%S", &tm);
        try out.print(arena, "{s}  {s}", .{ when[0..n], row.kind });
        if (row.kind.len < 9) try out.appendNTimes(arena, ' ', 9 - row.kind.len);
        try out.append(arena, ' ');
        if (row.ref) |r| try out.print(arena, "{s} ", .{r});
        const who = row.who orelse "";
        try out.appendSlice(arena, who);
        if (row.text) |t| try out.print(arena, "{s}{s}", .{ if (who.len > 0) ": " else "", t });
        try out.append(arena, '\n');
    }
    try sys.writeAll(1, out.items);
}

pub fn bigtop(init: std.process.Init, args: []const [:0]const u8) !void {
    var port: u16 = 8080;
    var bind: []const u8 = init.environ_map.get("BIND") orelse "0.0.0.0";
    if (init.environ_map.get("PORT")) |p| port = std.fmt.parseInt(u16, p, 10) catch port;
    var rooms_file: ?[]const u8 = init.environ_map.get("C2C_BIGTOP_ROOMS");
    var i: usize = 0;
    while (i + 1 < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--port") or std.mem.eql(u8, args[i], "-p")) {
            i += 1;
            port = try std.fmt.parseInt(u16, args[i], 10);
        } else if (std.mem.eql(u8, args[i], "--bind")) {
            i += 1;
            bind = args[i];
        } else if (std.mem.eql(u8, args[i], "--rooms")) {
            i += 1;
            rooms_file = args[i];
        }
    }
    const big = @import("bigtop.zig");
    const arena = init.arena.allocator();
    const reserved = if (rooms_file) |f| if (f.len > 0) try big.loadRooms(arena, try arena.dupeSentinel(u8, f, 0)) else null else null;
    try big.Bigtop.run(init.gpa, bind, port, reserved);
}

// Joins the running session as an agent, over MCP on stdio. stdout is the MCP
// transport, so everything chatty goes to stderr.
pub fn zavatta(init: std.process.Init, args: []const [:0]const u8) !void {
    const arena = init.arena.allocator();
    const o = try parse(arena, args);
    const url = o.url orelse blk: {
        const dir = try stateDir(arena, init.environ_map, o.session);
        const meta = readMeta(arena, dir) orelse {
            std.debug.print("no ringmaster running for session \"{s}\" - start one with c2c host\n", .{o.session});
            std.process.exit(1);
        };
        break :blk meta.url;
    };
    try @import("zavatta.zig").Zavatta.run(init.gpa, init.io, .{ .url = url, .name = o.name orelse "zavatta", .push = o.push });
}
