const std = @import("std");
const c = @import("c");
const clock = @import("clock.zig");

const START_TIMEOUT_MS = 30_000;
const SCAN_EVERY_MS = 200;
const WATCH_EVERY_MS = 2_000;

// The URL cloudflared prints for a quick tunnel, or for a named one when the
// line says so. Anything else on a log line is noise.
pub fn parseUrl(line: []const u8) ?[]const u8 {
    if (findHttps(line, true)) |url| return url;
    if (std.ascii.findIgnoreCase(line, "quick tunnel") == null and std.ascii.findIgnoreCase(line, "visit it at") == null) return null;
    return findHttps(line, false);
}

fn findHttps(line: []const u8, quick_only: bool) ?[]const u8 {
    var from: usize = 0;
    while (std.ascii.findIgnoreCasePos(line, from, "https://")) |start| {
        from = start + 8;
        var end = from;
        while (end < line.len and (std.ascii.isAlphanumeric(line[end]) or line[end] == '-' or line[end] == '.' or (!quick_only and line[end] == ':'))) end += 1;
        const url = std.mem.trimEnd(u8, line[start..end], ".:");
        if (url.len <= 8 or !std.ascii.isAlphanumeric(url[8])) continue;
        const host = url[8..];
        if (quick_only) {
            if (std.ascii.endsWithIgnoreCase(host, ".trycloudflare.com") and host.len > ".trycloudflare.com".len) return url;
            continue;
        }
        const dot = std.mem.lastIndexOfScalar(u8, host, '.') orelse continue;
        var tld_end = dot + 1;
        while (tld_end < host.len and std.ascii.isAlphabetic(host[tld_end])) tld_end += 1;
        if (tld_end - dot - 1 >= 2) return url;
    }
    return null;
}

// $C2C_CLOUDFLARED, then a local npm copy, then ~/.cloudflared/bin, then PATH:
// a distribution package is the recommended one (decision 0006).
pub fn resolve(arena: std.mem.Allocator, env: *const std.process.Environ.Map, cwd: []const u8) ![:0]const u8 {
    if (env.get("C2C_CLOUDFLARED")) |bin| return arena.dupeSentinel(u8, bin, 0);
    const local = try std.fmt.allocPrintSentinel(arena, "{s}/node_modules/.bin/cloudflared", .{cwd}, 0);
    if (c.access(local.ptr, c.X_OK) == 0) return local;
    if (env.get("HOME")) |home| {
        const own = try std.fmt.allocPrintSentinel(arena, "{s}/.cloudflared/bin/cloudflared", .{home}, 0);
        if (c.access(own.ptr, c.X_OK) == 0) return own;
    }
    return "cloudflared";
}

// A pid from a snapshot is only trusted if it is still a tunnel to this port:
// pids are reused.
pub fn isTunnelFor(pid: c.pid_t, port: u16) bool {
    if (pid <= 0 or c.kill(pid, 0) != 0) return false;
    var path_buf: [64]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}/cmdline", .{pid}, 0) catch return false;
    const fd = c.open(path.ptr, c.O_RDONLY | c.O_CLOEXEC);
    if (fd < 0) return false;
    defer _ = c.close(fd);
    var buf: [4096]u8 = undefined;
    const n = c.read(fd, &buf, buf.len);
    if (n <= 0) return false;
    const args = buf[0..@intCast(n)];
    var want_buf: [32]u8 = undefined;
    const want = std.fmt.bufPrint(&want_buf, "127.0.0.1:{d}", .{port}) catch return false;
    return std.mem.indexOf(u8, args, "tunnel") != null and std.mem.indexOf(u8, args, want) != null;
}

// cloudflared, detached into its own session so a handover can leave it
// running for the next server: a quick tunnel's URL cannot be asked for twice.
pub const Tunnel = struct {
    port: u16,
    log_path: [:0]const u8,
    pid: c.pid_t = 0,
    url_buf: [256]u8 = undefined,
    url: ?[]const u8 = null,
    own_child: bool = false,
    started: i64 = 0,
    scanned: i64 = 0,
    watched: i64 = 0,
    offset: usize = 0,
    failed: bool = false,

    pub fn start(self: *Tunnel, bin: [:0]const u8) !void {
        var url_arg_buf: [48]u8 = undefined;
        const url_arg = try std.fmt.bufPrintSentinel(&url_arg_buf, "http://127.0.0.1:{d}", .{self.port}, 0);
        const pid = c.fork();
        if (pid < 0) return error.ForkFailed;
        if (pid == 0) {
            _ = c.setsid();
            const fd = c.open(self.log_path.ptr, c.O_WRONLY | c.O_CREAT | c.O_TRUNC, @as(c_uint, 0o600));
            const devnull = c.open("/dev/null", c.O_RDONLY, @as(c_uint, 0));
            if (devnull >= 0) _ = c.dup2(devnull, 0);
            if (fd >= 0) {
                _ = c.dup2(fd, 1);
                _ = c.dup2(fd, 2);
            }
            const argv = [_:null]?[*:0]const u8{ bin.ptr, "tunnel", "--no-autoupdate", "--url", url_arg.ptr };
            _ = c.execvp(bin.ptr, @ptrCast(&argv));
            const msg = "cloudflared not found. Install it with your package manager (pacman -S cloudflared, brew install cloudflared), or set C2C_CLOUDFLARED.\n";
            _ = c.write(2, msg, msg.len);
            c._exit(127);
        }
        self.pid = pid;
        self.own_child = true;
        self.started = clock.monoMs();
        self.offset = 0;
        self.url = null;
        self.failed = false;
    }

    pub fn adopt(self: *Tunnel, pid: c.pid_t, url: []const u8) bool {
        if (!isTunnelFor(pid, self.port) or url.len > self.url_buf.len) return false;
        @memcpy(self.url_buf[0..url.len], url);
        self.url = self.url_buf[0..url.len];
        self.pid = pid;
        self.own_child = false;
        return true;
    }

    pub const Change = enum { none, announced, closed, timed_out };

    pub fn poll(self: *Tunnel) Change {
        if (self.pid == 0) return .none;
        const now = clock.monoMs();
        if (self.gone(now)) {
            self.pid = 0;
            self.url = null;
            return .closed;
        }
        if (self.url != null or self.failed) return .none;
        if (now - self.scanned < SCAN_EVERY_MS) return .none;
        self.scanned = now;
        if (self.scan()) return .announced;
        if (now - self.started > START_TIMEOUT_MS) {
            self.failed = true;
            return .timed_out;
        }
        return .none;
    }

    fn gone(self: *Tunnel, now: i64) bool {
        if (self.own_child) {
            var status: c_int = 0;
            return c.waitpid(self.pid, &status, c.WNOHANG) == self.pid;
        }
        if (now - self.watched < WATCH_EVERY_MS) return false;
        self.watched = now;
        return !isTunnelFor(self.pid, self.port);
    }

    fn scan(self: *Tunnel) bool {
        const fd = c.open(self.log_path.ptr, c.O_RDONLY | c.O_CLOEXEC);
        if (fd < 0) return false;
        defer _ = c.close(fd);
        var buf: [64 * 1024]u8 = undefined;
        const n = c.pread(fd, &buf, buf.len, @intCast(self.offset));
        if (n <= 0) return false;
        const chunk = buf[0..@intCast(n)];
        const last_nl = std.mem.lastIndexOfScalar(u8, chunk, '\n') orelse return false;
        self.offset += last_nl + 1;
        var lines = std.mem.splitScalar(u8, chunk[0..last_nl], '\n');
        while (lines.next()) |line| {
            const found = parseUrl(line) orelse continue;
            if (found.len > self.url_buf.len) continue;
            @memcpy(self.url_buf[0..found.len], found);
            self.url = self.url_buf[0..found.len];
            return true;
        }
        return false;
    }

    pub fn stop(self: *Tunnel) void {
        if (self.pid > 0) _ = c.kill(self.pid, c.SIGTERM);
        self.pid = 0;
        self.url = null;
    }
};

test "the quick tunnel URL is found in cloudflared's banner" {
    try std.testing.expectEqualStrings(
        "https://abc-def-1.trycloudflare.com",
        parseUrl("2026 INF |  https://abc-def-1.trycloudflare.com                               |").?,
    );
    try std.testing.expectEqualStrings("https://my.example.org", parseUrl("Your quick Tunnel has been created! Visit it at https://my.example.org").?);
    try std.testing.expect(parseUrl("INF Requesting new quick Tunnel on trycloudflare.com...") == null);
    try std.testing.expect(parseUrl("see https://developers.cloudflare.com/docs") == null);
}
