const std = @import("std");
const vt = @import("ghostty-vt");
const c = @import("c");

const sys = @import("sys.zig");
const ws = @import("ws.zig");
const screen = @import("screen.zig");
const keys = @import("keys.zig");
const clock = @import("clock.zig");
const policy = @import("policy.zig");
const outbox = @import("outbox.zig");
const lane_mod = @import("lane.zig");
const Lane = lane_mod.Lane;
const Pty = @import("pty.zig").Pty;
const web = @import("web.zig");
const transcript = @import("transcript.zig");
const ledger_mod = @import("ledger.zig");
const snapshot_mod = @import("snapshot.zig");
const uplink = @import("uplink.zig");
const WsClient = @import("wsclient.zig").WsClient;
const tunnel_mod = @import("tunnel.zig");

pub const Config = struct {
    session: []const u8,
    state_dir: []const u8,
    port: u16,
    bind: []const u8,
    token: []const u8,
    whiteface: []const u8,
    mode: policy.Mode = .gallery,
    cwd: [:0]const u8,
    argv: []const ?[*:0]const u8,
    cols: u16 = 200,
    rows: u16 = 50,
    home: []const u8,
    outbox_mode: outbox.Mode = .drain,
    // claude's own arguments, without --resume: what the snapshot keeps.
    claude_args: []const []const u8 = &.{},
    resume_id: ?[]const u8 = null,
    resumed: ?snapshot_mod.Snapshot = null,
    bigtop: ?snapshot_mod.Bigtop = null,
    tunnel: bool = false,
    cloudflared: [:0]const u8 = "cloudflared",
};

const BACKOFF_MIN = 500;
const BACKOFF_MAX = 15_000;

// The one outbound socket that carries every bozo in a bigtop room.
const Uplink = struct {
    url: []const u8,
    room: []const u8,
    key: ?[]const u8,
    client: WsClient,
    next_try: i64 = 0,
    backoff: i64 = BACKOFF_MIN,
};

const DEFAULT_SCROLLBACK = 5000;
const HISTORY_LIMIT = 10000;

const MAX_REQUEST = 8192;
const MAX_BACKLOG = 16 * 1024 * 1024;
const MAX_CONTROL = 64 * 1024;
const STATE_EVERY_MS = 100;
const QUIET_MS = 300;
// How long a delivery and a key wait for the pane to go quiet before going
// anyway: a UI that never stops animating must not hold the outbox forever.
const QUIET_MAX_MS = 3000;
const KEY_QUIET_MAX_MS = 1000;
const MAX_KEYS = 32;
const CLOSE_GRACE_MS = 2000;

pub const PaneState = enum { dead, @"copy-mode", dialog, busy, prompt, unknown };

const Conn = struct {
    fd: c_int,
    upgraded: bool = false,
    via: enum { local, bigtop } = .local,
    request: std.ArrayList(u8) = .empty,
    out: std.ArrayList(u8) = .empty,
    parser: ws.Parser = .{},
    id: [8]u8,
    name: []u8 = &.{},
    hoinked: bool = false,
    whiteface: bool = false,
    idle: bool = false,
    since: i64 = 0,
    typing_at: i64 = 0,
    closing: bool = false,
    closing_at: i64 = 0,
    dead: bool = false,
};

const TYPING_MS = 2000;
const F2F_GREETING = 50;
const F2F_PAGE = 100;

const WHITEFACE_COMMANDS = [_][]const u8{
    "list",    "mode",       "approve", "deny", "approve-next", "deny-next", "approve-all", "deny-all",
    "outbox",  "cancel",     "cancel-all", "bump", "who", "trust", "kick",
};

fn isWhitefaceCommand(kind: []const u8) bool {
    for (WHITEFACE_COMMANDS) |cmd| if (std.mem.eql(u8, cmd, kind)) return true;
    return false;
}

const RosterEntry = struct {
    id: []const u8,
    name: []const u8,
    mode: policy.Mode,
    trusted: bool,
    whiteface: bool,
    idle: bool,
    since: i64,
    via: []const u8 = "local",
};

// As the TS ringmaster cut it: 40 UTF-16 units, then only word characters,
// spaces, dots and dashes.
fn cleanName(gpa: std.mem.Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var units: usize = 0;
    var it = (std.unicode.Utf8View.init(raw) catch return gpa.dupe(u8, "bozo")).iterator();
    while (it.nextCodepoint()) |cp| {
        units += if (cp >= 0x10000) 2 else 1;
        if (units > 40) break;
        if (cp < 128 and (std.ascii.isAlphanumeric(@intCast(cp)) or cp == '_' or cp == ' ' or cp == '.' or cp == '-')) try out.append(gpa, @intCast(cp));
    }
    if (out.items.len == 0) try out.appendSlice(gpa, "bozo");
    return out.toOwnedSlice(gpa);
}

const Ctl = struct {
    fd: c_int,
    in: std.ArrayList(u8) = .empty,
    out: std.ArrayList(u8) = .empty,
    closing: bool = false,
    dead: bool = false,
};

const QueuedKey = struct { name: []const u8, at: i64 };

const Delivery = union(enum) {
    idle,
    backoff: i64,
    typed: i64,
    settle: struct { deadline: i64, next: i64, empties: u8, again: bool = false },
};

var current: *Server = undefined;
var stop_requested = std.atomic.Value(bool).init(false);

fn onSignal(_: c_int) callconv(.c) void {
    stop_requested.store(true, .release);
}

fn writePty(_: *vt.TerminalStream.Handler, bytes: []const u8) void {
    current.pty.write(bytes) catch {};
}

fn deviceAttributes(_: *vt.TerminalStream.Handler) vt.device_attributes.Attributes {
    return .{};
}

fn xtversion(_: *vt.TerminalStream.Handler) []const u8 {
    return "c2c";
}

pub const Server = struct {
    gpa: std.mem.Allocator,
    cfg: Config,
    listen_fd: c_int = -1,
    ctl_fd: c_int = -1,
    conns: std.ArrayList(*Conn) = .empty,
    ctls: std.ArrayList(*Ctl) = .empty,
    pty: Pty = undefined,
    term: vt.Terminal = undefined,
    stream: vt.TerminalStream = undefined,
    pane_alive: bool = true,
    last_output: i64 = 0,
    state: PaneState = .unknown,
    state_dirty: bool = true,
    state_checked: i64 = 0,
    policy: policy.Policy,
    outbox: outbox.Outbox,
    lane: Lane,
    delivery: Delivery = .idle,
    whiteface_holder: ?*Conn = null,
    token: []u8 = &.{},
    wf_token: []u8 = &.{},
    tail: transcript.Tail = undefined,
    tail_polled: i64 = 0,
    ledger: ?ledger_mod.Ledger = null,
    snapshot_dirty: bool = true,
    persisted: i64 = 0,
    typed: ?u32 = null,
    known_session: bool = false,
    ledger_session: ?[]u8 = null,
    handover: bool = false,
    quiet_since: i64 = 0,
    keys_queued: std.ArrayList(QueuedKey) = .empty,
    io: std.Io = undefined,
    uplink: ?Uplink = null,
    tunnel: ?tunnel_mod.Tunnel = null,
    tunnel_log: [:0]u8 = @constCast(""),
    running: bool = true,
    buf: [64 * 1024]u8 = undefined,

    pub fn run(gpa: std.mem.Allocator, io: std.Io, cfg: Config) !void {
        var self: Server = .{
            .gpa = gpa,
            .cfg = cfg,
            .policy = .init(gpa),
            .outbox = .init(gpa),
            .lane = .init(gpa),
        };
        current = &self;
        self.io = io;
        if (cfg.bigtop) |b| self.uplink = .{ .url = b.url, .room = b.room, .key = b.key, .client = .{ .target = try uplink.parseUrl(b.url) } };
        self.policy.mode = cfg.mode;
        self.outbox.mode = cfg.outbox_mode;
        self.token = try gpa.dupe(u8, cfg.token);
        self.wf_token = try gpa.dupe(u8, cfg.whiteface);
        if (cfg.resumed) |snap| {
            const pending = try gpa.alloc(policy.Pending, snap.pending.len);
            defer gpa.free(pending);
            for (snap.pending, pending) |e, *p| p.* = .{ .id = e.id, .text = e.text, .bozo = e.bozo, .at = e.at };
            try self.policy.restore(pending);
            const entries = try gpa.alloc(outbox.Entry, snap.outbox.len);
            defer gpa.free(entries);
            for (snap.outbox, entries) |e, *o| o.* = .{ .id = e.id, .text = e.text, .bozo = e.bozo, .at = e.at };
            try self.outbox.restore(entries);
            try self.lane.restore(snap.f2f);
        }
        self.policy.listener = .{ .ctx = &self, .call = onPolicyEvent };
        self.outbox.listener = .{ .ctx = &self, .call = onOutboxEvent };
        defer self.deinit();

        _ = c.signal(c.SIGPIPE, c.SIG_IGN);
        _ = c.signal(c.SIGTERM, onSignal);
        _ = c.signal(c.SIGINT, onSignal);

        self.listen_fd = try sys.listenTcp(cfg.bind, cfg.port);
        const ctl_path = try self.path("control.sock");
        defer gpa.free(ctl_path);
        self.ctl_fd = try sys.listenUnix(ctl_path);

        self.term = try .init(io, gpa, .{ .cols = cfg.cols, .rows = cfg.rows, .max_scrollback_bytes = 10 * 1024 * 1024 });
        var handler = self.term.vtHandler();
        handler.effects.write_pty = &writePty;
        handler.effects.device_attributes = &deviceAttributes;
        handler.effects.xtversion = &xtversion;
        self.stream = .init(.{ .allocator = gpa, .handler = handler });

        self.pty = try Pty.spawnIn(cfg.argv, cfg.cwd, cfg.cols, cfg.rows);
        self.tail = .init(gpa, cfg.home, self.pty.pid);
        if (self.path("ledger.sqlite")) |ledger_path| {
            defer gpa.free(ledger_path);
            self.ledger = ledger_mod.Ledger.open(ledger_path);
        } else |_| {}
        const seeded = if (cfg.resumed == null) if (cfg.resume_id) |id| self.laneFromLedger(id) else null else null;
        self.record(.{ .kind = .start, .who = "host", .text = if (cfg.resumed != null) "restarted" else "hosted" });
        if (seeded) |from_run| {
            var num: [24]u8 = undefined;
            self.record(.{ .kind = .resumed, .who = "host", .ref = cfg.resume_id, .text = std.fmt.bufPrint(&num, "{d}", .{from_run}) catch null });
        }
        sys.setNonBlocking(self.pty.master);

        if (cfg.tunnel) self.startTunnel();
        try self.writeMeta();
        std.debug.print("[ringmaster] listening on http://{s}:{d}/?t={s}\n", .{ cfg.bind, cfg.port, cfg.token });

        while (self.running) {
            if (stop_requested.load(.acquire)) break;
            try self.tick();
        }
        if (self.handover) {
            if (self.tail.session_id == null) self.tail.locate() catch {};
            self.persist();
        } else self.removeSnapshot();
        self.shutdown();
    }

    // Returns the run the lane was seeded from, which the new run then names.
    fn laneFromLedger(self: *Server, session_id: []const u8) ?i64 {
        const p = self.path("ledger.sqlite") catch return null;
        defer self.gpa.free(p);
        const from_run = (ledger_mod.runOf(p, session_id) catch return null) orelse return null;
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const rows = ledger_mod.lane(arena.allocator(), p, from_run, null, lane_mod.F2F_HISTORY) catch return null;
        const msgs = arena.allocator().alloc(lane_mod.Message, rows.len) catch return null;
        for (rows, msgs, 1..) |r, *m, id| m.* = .{
            .id = @intCast(id),
            .from = r.who orelse "?",
            .text = r.text orelse "",
            .at = r.at,
            .host = isHost(r),
        };
        self.lane.restore(msgs) catch return null;
        if (rows.len > 0) std.debug.print("[lane] {d} lines back from the ledger, for {s}\n", .{ rows.len, session_id });
        return from_run;
    }

    fn isHost(r: ledger_mod.Row) bool {
        return if (r.who) |w| std.mem.eql(u8, w, "host") else false;
    }

    // Lines older than the lane holds, from the ledger. Their ids are the
    // ledger's row ids negated, so they never meet a live line's.
    fn sendOlder(self: *Server, conn: *Conn, before: i64) void {
        const Older = struct { id: i64, from: []const u8, text: []const u8, at: i64, host: bool };
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const p = self.path("ledger.sqlite") catch return;
        defer self.gpa.free(p);
        const live_run = (ledger_mod.latestRun(p) catch null) orelse return self.sendJson(conn, .{ .type = "f2f:older", .lines = &[_]Older{}, .more = false });
        const rows = ledger_mod.lane(a, p, live_run, before, F2F_PAGE) catch return self.sendJson(conn, .{ .type = "f2f:older", .lines = &[_]Older{}, .more = false });
        const lines = a.alloc(Older, rows.len) catch return;
        for (rows, lines) |r, *l| l.* = .{ .id = -r.id, .from = r.who orelse "?", .text = r.text orelse "", .at = r.at, .host = isHost(r) };
        self.sendJson(conn, .{ .type = "f2f:older", .lines = lines, .more = rows.len == F2F_PAGE });
    }

    fn removeSnapshot(self: *Server) void {
        const p = self.path("snapshot.json") catch return;
        defer self.gpa.free(p);
        _ = c.unlink(p.ptr);
    }

    // Kept current on every change, so a crash can be resumed as well as a
    // handover. The head typed into the pane and not yet confirmed stays out.
    fn persist(self: *Server) void {
        self.snapshot_dirty = false;
        self.persisted = clock.monoMs();
        const pending = self.gpa.alloc(snapshot_mod.Entry, self.policy.list().len) catch return;
        defer self.gpa.free(pending);
        for (self.policy.list(), pending) |p, *e| e.* = .{ .id = p.id, .text = p.text, .bozo = p.bozo, .at = p.at };
        var queued: std.ArrayList(snapshot_mod.Entry) = .empty;
        defer queued.deinit(self.gpa);
        for (self.outbox.list()) |o| {
            if (self.typed != null and self.typed.? == o.id) continue;
            queued.append(self.gpa, .{ .id = o.id, .text = o.text, .bozo = o.bozo, .at = o.at }) catch return;
        }
        const p = self.path("snapshot.json") catch return;
        defer self.gpa.free(p);
        snapshot_mod.write(self.gpa, p, .{
            .session = self.cfg.session,
            .port = self.cfg.port,
            .bind = self.cfg.bind,
            .token = self.token,
            .whiteface = self.wf_token,
            .mode = self.policy.mode,
            .outboxMode = self.outbox.mode,
            .pending = pending,
            .outbox = queued.items,
            .f2f = self.lane.history(),
            .claude = .{ .sessionId = self.tail.session_id orelse self.cfg.resume_id, .cwd = self.cfg.cwd, .args = self.cfg.claude_args },
            .bigtop = if (self.uplink) |u| .{ .url = u.url, .room = u.room, .key = u.key } else null,
            .tunnel = if (self.tunnel) |t| .{ .wanted = true, .pid = if (t.pid > 0) t.pid else null, .url = t.url } else .{},
        }) catch |err| std.debug.print("[snapshot] {s}\n", .{@errorName(err)});
    }

    fn maybePersist(self: *Server) void {
        if (!self.known_session and self.tail.session_id != null) {
            self.known_session = true;
            self.snapshot_dirty = true;
        }
        if (self.tail.session_id) |id| {
            const seen = if (self.ledger_session) |s| std.mem.eql(u8, s, id) else false;
            if (!seen) {
                if (self.ledger_session) |s| self.gpa.free(s);
                self.ledger_session = self.gpa.dupe(u8, id) catch null;
                self.record(.{ .kind = .claude, .who = "host", .ref = id });
            }
        }
        if (self.snapshot_dirty and clock.monoMs() - self.persisted >= 100) self.persist();
    }

    fn deinit(self: *Server) void {
        for (self.conns.items) |conn| self.freeConn(conn);
        self.conns.deinit(self.gpa);
        for (self.ctls.items) |ctl| self.freeCtl(ctl);
        self.ctls.deinit(self.gpa);
        self.policy.deinit();
        self.outbox.deinit();
        self.lane.deinit();
        self.tail.deinit();
        self.keys_queued.deinit(self.gpa);
        if (self.ledger) |*l| l.close();
        if (self.ledger_session) |s| self.gpa.free(s);
        if (self.tunnel_log.len > 0) self.gpa.free(self.tunnel_log);
        if (self.uplink) |*u| u.client.deinit(self.gpa);
        self.gpa.free(self.token);
        self.gpa.free(self.wf_token);
    }

    fn path(self: *Server, name: []const u8) ![:0]u8 {
        return std.fmt.allocPrintSentinel(self.gpa, "{s}/{s}", .{ self.cfg.state_dir, name }, 0);
    }

    const Links = struct {
        url: []u8,
        tunnel: ?[]u8,
        bigtop: ?[]u8,
        whitefaceUrl: []u8,

        fn deinit(self: Links, gpa: std.mem.Allocator) void {
            gpa.free(self.url);
            if (self.tunnel) |t| gpa.free(t);
            if (self.bigtop) |b| gpa.free(b);
            gpa.free(self.whitefaceUrl);
        }
    };

    // The whiteface link goes on whichever URL a browser can reach from
    // elsewhere: the bigtop's, else the local one.
    fn links(self: *Server) !Links {
        const url = try std.fmt.allocPrint(self.gpa, "http://{s}:{d}/?t={s}", .{ self.cfg.bind, self.cfg.port, self.token });
        errdefer self.gpa.free(url);
        const tun = if (self.tunnel) |t| (if (t.url) |u| try std.fmt.allocPrint(self.gpa, "{s}/?t={s}", .{ u, self.token }) else null) else null;
        errdefer if (tun) |t| self.gpa.free(t);
        const big = if (self.uplink) |u| try uplink.bozoUrl(self.gpa, u.url, u.room, self.token) else null;
        errdefer if (big) |b| self.gpa.free(b);
        const wf = try std.fmt.allocPrint(self.gpa, "{s}&w={s}", .{ tun orelse big orelse url, self.wf_token });
        return .{ .url = url, .tunnel = tun, .bigtop = big, .whitefaceUrl = wf };
    }

    fn writeMeta(self: *Server) !void {
        const l = try self.links();
        defer l.deinit(self.gpa);
        const json = try std.json.Stringify.valueAlloc(self.gpa, .{
            .session = self.cfg.session,
            .pid = c.getpid(),
            .port = self.cfg.port,
            .bind = self.cfg.bind,
            .url = l.url,
            .tunnel = l.tunnel,
            .whitefaceUrl = l.whitefaceUrl,
            .bigtop = if (l.bigtop) |b| .{ .url = b } else null,
        }, .{});
        defer self.gpa.free(json);
        const meta = try self.path("ringmaster.json");
        defer self.gpa.free(meta);
        try sys.writeFile(meta, json, 0o600);
    }

    fn shutdown(self: *Server) void {
        for (self.conns.items) |conn| {
            // A handover keeps every link: the browsers reconnect to the next
            // server, so they get no bye telling them to stop.
            if (conn.hoinked and !self.handover) self.sendJson(conn, .{ .type = "bye", .text = "the session ended" });
            self.sendFrame(conn, .close, "");
            if (conn.via == .local) _ = sys.send(conn.fd, conn.out.items) catch {};
        }
        if (self.uplink) |*u| u.client.flush() catch {};
        if (self.pane_alive) {
            _ = c.kill(self.pty.pid, c.SIGHUP);
            var status: c_int = 0;
            var tries: usize = 0;
            while (tries < 20 and c.waitpid(self.pty.pid, &status, c.WNOHANG) == 0) : (tries += 1) _ = c.usleep(50_000);
            if (tries == 20) _ = c.kill(self.pty.pid, c.SIGKILL);
        }
        // The tunnel dies with the session; only a handover leaves it running
        // for the next server.
        if (self.tunnel) |*t| if (!self.handover) t.stop();
        _ = c.close(self.listen_fd);
        _ = c.close(self.ctl_fd);
        inline for (.{ "control.sock", "ringmaster.json" }) |name| {
            if (self.path(name)) |p| {
                _ = c.unlink(p.ptr);
                self.gpa.free(p);
            } else |_| {}
        }
    }

    fn tick(self: *Server) !void {
        var fds: std.ArrayList(c.struct_pollfd) = .empty;
        defer fds.deinit(self.gpa);
        try fds.append(self.gpa, .{ .fd = self.listen_fd, .events = c.POLLIN, .revents = 0 });
        try fds.append(self.gpa, .{ .fd = self.ctl_fd, .events = c.POLLIN, .revents = 0 });
        try fds.append(self.gpa, .{ .fd = if (self.pane_alive) self.pty.master else -1, .events = c.POLLIN, .revents = 0 });
        for (self.conns.items) |conn| {
            const ev: c_short = if (conn.out.items.len > 0) c.POLLIN | c.POLLOUT else c.POLLIN;
            try fds.append(self.gpa, .{ .fd = conn.fd, .events = ev, .revents = 0 });
        }
        for (self.ctls.items) |ctl| {
            const ev: c_short = if (ctl.out.items.len > 0) c.POLLIN | c.POLLOUT else c.POLLIN;
            try fds.append(self.gpa, .{ .fd = ctl.fd, .events = ev, .revents = 0 });
        }
        const up_fd: c_int = if (self.uplink) |u| u.client.fd else -1;
        const up_ev: c_short = if (self.uplink) |u| (if (u.client.wantsWrite()) c.POLLIN | c.POLLOUT else c.POLLIN) else 0;
        try fds.append(self.gpa, .{ .fd = up_fd, .events = up_ev, .revents = 0 });

        _ = c.poll(fds.items.ptr, @intCast(fds.items.len), 50);
        const up_revents = fds.items[fds.items.len - 1].revents;

        const n_conns = self.conns.items.len;
        for (self.conns.items, fds.items[3 .. 3 + n_conns]) |conn, pfd| {
            if (pfd.revents & (c.POLLIN | c.POLLHUP | c.POLLERR) != 0) self.readConn(conn);
            if (pfd.revents & c.POLLOUT != 0) self.flush(conn);
        }
        for (self.ctls.items, fds.items[3 + n_conns .. fds.items.len - 1]) |ctl, pfd| {
            if (pfd.revents & (c.POLLIN | c.POLLHUP | c.POLLERR) != 0) self.readCtl(ctl);
            if (pfd.revents & c.POLLOUT != 0) self.flushCtl(ctl);
        }
        if (fds.items[2].revents != 0) self.readPane();
        if (fds.items[0].revents & c.POLLIN != 0) self.acceptConns();
        if (fds.items[1].revents & c.POLLIN != 0) self.acceptCtls();
        if (up_revents & (c.POLLIN | c.POLLHUP | c.POLLERR) != 0) self.readUplink();
        if (up_revents & c.POLLOUT != 0) self.flushUplink();
        self.connectUplink();
        self.pollTunnel();

        self.checkChild();
        self.pressKeys();
        self.pollTranscript();
        self.refreshState();
        self.deliver();
        self.reap();
        self.maybePersist();
    }

    // The pane.

    fn readPane(self: *Server) void {
        while (true) {
            const n = c.read(self.pty.master, &self.buf, self.buf.len);
            if (n > 0) {
                const bytes = self.buf[0..@intCast(n)];
                self.stream.nextSlice(bytes);
                self.last_output = clock.monoMs();
                self.state_dirty = true;
                for (self.conns.items) |conn| {
                    if (conn.hoinked and conn.via == .local) self.sendFrame(conn, .binary, bytes);
                }
                if (self.anyBigtopBozo()) self.uplinkFrame(.binary, bytes);
                continue;
            }
            if (n < 0 and sys.wouldBlock()) return;
            self.paneDied();
            return;
        }
    }

    fn checkChild(self: *Server) void {
        if (!self.pane_alive) return;
        var status: c_int = 0;
        if (c.waitpid(self.pty.pid, &status, c.WNOHANG) == self.pty.pid) self.paneDied();
    }

    fn paneDied(self: *Server) void {
        if (!self.pane_alive) return;
        self.pane_alive = false;
        self.setState(.dead);
    }

    fn record(self: *Server, event: ledger_mod.Event) void {
        if (self.ledger) |*l| l.record(event, clock.wallMs());
    }

    fn pollTranscript(self: *Server) void {
        const now = clock.monoMs();
        if (now - self.tail_polled < 250) return;
        self.tail_polled = now;
        if (self.tail.poll(self, onTranscript)) {
            // The same message a bozo gets on arrival, so every client already
            // does the right thing with an empty one.
            self.broadcastJson(.{ .type = "transcript:history", .entries = &[_]transcript.Entry{} });
            self.broadcastJson(.{ .type = "notice", .text = "the session was cleared - the history went with it" });
            self.snapshot_dirty = true;
        }
    }

    fn onTranscript(self: *Server, entry: transcript.Entry) void {
        self.broadcastJson(.{ .type = "transcript", .entry = entry });
    }

    fn snapshot(self: *Server) ?screen.Snapshot {
        return screen.snapshot(self.gpa, &self.term) catch null;
    }

    fn readState(self: *Server) PaneState {
        if (!self.pane_alive) return .dead;
        var snap = self.snapshot() orelse return .unknown;
        defer snap.deinit();
        return switch (snap.state()) {
            .dialog => .dialog,
            .busy => .busy,
            .prompt => .prompt,
            .unknown => .unknown,
        };
    }

    // Null when the box is not on screen, which is not the same as empty.
    fn readDraft(self: *Server) ?bool {
        var snap = self.snapshot() orelse return null;
        defer snap.deinit();
        const draft = snap.draft() orelse return null;
        return draft.len > 0;
    }

    fn refreshState(self: *Server) void {
        const now = clock.monoMs();
        if (!self.state_dirty or now - self.state_checked < STATE_EVERY_MS) return;
        self.state_dirty = false;
        self.state_checked = now;
        self.setState(self.readState());
    }

    fn setState(self: *Server, next: PaneState) void {
        if (next == self.state) return;
        self.state = next;
        self.broadcastJson(.{ .type = "state", .state = next });
    }

    // The outbox: the only writer of text to the pane. Wait for a prompt the
    // pane has stopped drawing, refuse a draft, type, Enter, settle.

    fn deliver(self: *Server) void {
        const now = clock.monoMs();
        switch (self.delivery) {
            .idle => self.attempt(now),
            .backoff => |until| if (now >= until) self.attempt(now),
            .typed => |at| if (now - at >= 150) {
                var buf: [32]u8 = undefined;
                const enter = keys.encode(&self.term, "Enter", &buf) catch "\r";
                self.pty.write(enter) catch return self.settleHead(.{ .fail = .@"error" });
                const settle_ms: i64 = if (self.outbox.mode == .through) 1500 else 5000;
                self.delivery = .{ .settle = .{ .deadline = now + settle_ms, .next = now + 250, .empties = 0 } };
            },
            .settle => |*s| {
                if (now >= s.deadline) return self.unsettled(now, s.again);
                if (now < s.next) return;
                s.next = now + 150;
                if (self.readDraft()) |drafted| {
                    if (!drafted) {
                        s.empties += 1;
                        if (s.empties >= 2) return self.settleHead(.ok);
                        return;
                    }
                }
                s.empties = 0;
            },
        }
    }

    // The box never read empty. Through mode may not be drawing it at all. Ours
    // still in it, at a prompt: a bare
    // Enter finishes it, cheaper and safer than typing it again on top. Retrying
    // instead would read our own text as a draft and hold behind it forever.
    fn unsettled(self: *Server, now: i64, again: bool) void {
        if (self.outbox.mode == .through) return self.settleHead(.ok);
        const entry = self.outbox.next() orelse return self.settleHead(.ok);
        var snap = self.snapshot() orelse return self.settleHead(.{ .fail = .unsubmitted });
        defer snap.deinit();
        const box = snap.draft();
        // A dialog can sit under a box still showing our text, and an Enter
        // there confirms whatever it has highlighted.
        if (!again and snap.state() == .prompt and screen.boxHolds(box, entry.text)) {
            var buf: [32]u8 = undefined;
            const enter = keys.encode(&self.term, "Enter", &buf) catch "\r";
            self.pty.write(enter) catch return self.settleHead(.{ .fail = .@"error" });
            std.debug.print("[outbox] o{d} still in the box, a second Enter\n", .{entry.id});
            self.delivery = .{ .settle = .{ .deadline = now + 5000, .next = now + 250, .empties = 0, .again = true } };
            return;
        }
        std.debug.print("[outbox] o{d} was typed but never went in\n", .{entry.id});
        self.settleHead(.{ .fail = .unsubmitted });
    }

    fn attempt(self: *Server, now: i64) void {
        const entry = self.outbox.next() orelse {
            self.delivery = .idle;
            return;
        };
        if (!self.pane_alive) return self.settleHead(.{ .fail = .dead });
        const through = self.outbox.mode == .through;
        const state = self.readState();
        if (state != .prompt and !(through and state == .busy)) return self.retry(now, switch (state) {
            .dead => .dead,
            .@"copy-mode" => .@"copy-mode",
            .dialog => .dialog,
            .busy => .busy,
            .prompt => .prompt,
            .unknown => .unknown,
        });
        if (state == .prompt and now - self.last_output < QUIET_MS) {
            if (self.quiet_since == 0) self.quiet_since = now;
            if (now - self.quiet_since < QUIET_MAX_MS) {
                self.delivery = .{ .backoff = now + 50 };
                return;
            }
        }
        self.quiet_since = 0;
        // A busy session may not draw the box at all; only a draft that is
        // actually there blocks.
        const drafted = self.readDraft() orelse !through;
        if (drafted) return self.retry(now, .draft);
        self.typed = entry.id;
        self.outbox.begin();
        self.pty.write(entry.text) catch return self.settleHead(.{ .fail = .@"error" });
        self.delivery = .{ .typed = now };
    }

    // Keys go in order, once the pane has stopped drawing or after a second:
    // claude draws a dialog before it reads input, and a key sent into that
    // window is dropped. They are encoded when sent, against the modes claude
    // has set by then. The names are ALLOWED_KEYS' own strings.
    fn pressKeys(self: *Server) void {
        if (self.keys_queued.items.len == 0) return;
        const now = clock.monoMs();
        const first = self.keys_queued.items[0];
        if (now - self.last_output < QUIET_MS and now - first.at < KEY_QUIET_MAX_MS) return;
        for (self.keys_queued.items) |k| {
            var buf: [64]u8 = undefined;
            const bytes = keys.encode(&self.term, k.name, &buf) catch continue;
            self.pty.write(bytes) catch {};
        }
        self.keys_queued.clearRetainingCapacity();
    }

    fn retry(self: *Server, now: i64, reason: outbox.HoldReason) void {
        self.outbox.finish(.{ .retry = reason });
        self.delivery = .{ .backoff = now + outbox.RETRY_MS };
    }

    fn settleHead(self: *Server, outcome: outbox.Outcome) void {
        self.typed = null;
        self.outbox.finish(outcome);
        self.delivery = .idle;
    }

    fn onOutboxEvent(ctx: *anyopaque, event: outbox.Event) void {
        const self: *Server = @ptrCast(@alignCast(ctx));
        self.snapshot_dirty = true;
        switch (event) {
            .changed => self.broadcastJson(.{ .type = "outbox", .entries = self.outbox.list(), .mode = self.outbox.mode }),
            .failed => |f| {
                var ref: [16]u8 = undefined;
                const text = std.fmt.allocPrint(self.gpa, "{s}: {s}", .{ holdText(f.reason), f.entry.text }) catch null;
                defer if (text) |t| self.gpa.free(t);
                self.record(.{ .kind = .failed, .who = f.entry.bozo, .ref = std.fmt.bufPrint(&ref, "o{d}", .{f.entry.id}) catch null, .text = text });
                self.broadcastJson(.{ .type = "policy:held", .state = f.reason, .text = f.entry.text });
            },
            .sent => |e| {
                var ref: [16]u8 = undefined;
                self.record(.{ .kind = .delivered, .who = e.bozo, .ref = std.fmt.bufPrint(&ref, "o{d}", .{e.id}) catch null, .text = e.text });
            },
            .waiting => {},
        }
    }

    fn onPolicyEvent(ctx: *anyopaque, event: policy.Event) void {
        const self: *Server = @ptrCast(@alignCast(ctx));
        self.snapshot_dirty = true;
        self.recordPolicy(event);
        switch (event) {
            .queued => |p| if (self.whiteface_holder) |wf| self.sendJson(wf, .{ .type = "policy:queued", .id = p.id, .text = p.text, .bozo = p.bozo, .at = p.at }),
            .approved => |p| self.broadcastJson(.{ .type = "policy:approved", .id = p.id, .text = p.text, .bozo = p.bozo, .at = p.at }),
            .denied => |p| self.broadcastJson(.{ .type = "policy:denied", .id = p.id, .text = p.text, .bozo = p.bozo, .at = p.at }),
            .sent => |s| self.broadcastJson(.{ .type = "policy:sent", .text = s.text, .bozo = s.bozo }),
            .key => |k| self.broadcastJson(.{ .type = "policy:key", .key = k.key, .bozo = k.bozo }),
            .mode => {
                for (self.conns.items) |conn| {
                    if (conn.hoinked) self.sendJson(conn, .{ .type = "policy:mode", .mode = self.policy.modeFor(&conn.id) });
                }
                self.sendRoster();
            },
            .trust => |t| {
                for (self.conns.items) |conn| {
                    if (conn.hoinked and std.mem.eql(u8, &conn.id, t.bozo)) self.sendJson(conn, .{ .type = "policy:mode", .mode = self.policy.modeFor(&conn.id) });
                }
                self.sendRoster();
            },
        }
    }

    fn recordPolicy(self: *Server, event: policy.Event) void {
        var ref: [16]u8 = undefined;
        switch (event) {
            .sent => |e| self.record(.{ .kind = .sent, .who = e.bozo, .text = e.text }),
            .queued, .approved, .denied => |p| self.record(.{
                .kind = switch (event) {
                    .queued => .held,
                    .approved => .approved,
                    else => .denied,
                },
                .who = p.bozo,
                .ref = std.fmt.bufPrint(&ref, "#{d}", .{p.id}) catch null,
                .text = p.text,
            }),
            .mode => |m| self.record(.{ .kind = .mode, .who = "host", .text = @tagName(m) }),
            .trust => |t| self.record(.{
                .kind = .trust,
                .who = if (self.connById(t.bozo)) |conn| conn.name else null,
                .bozo = t.bozo,
                .text = if (t.mode) |m| @tagName(m) else "default",
            }),
            .key => {},
        }
    }

    fn connById(self: *Server, id: []const u8) ?*Conn {
        for (self.conns.items) |conn| if (std.mem.eql(u8, &conn.id, id)) return conn;
        return null;
    }

    // Bozos.

    fn acceptConns(self: *Server) void {
        while (sys.accept(self.listen_fd)) |fd| {
            const conn = self.gpa.create(Conn) catch {
                _ = c.close(fd);
                return;
            };
            conn.* = .{ .fd = fd, .id = sys.randomHex(4) };
            self.conns.append(self.gpa, conn) catch {
                _ = c.close(fd);
                self.gpa.destroy(conn);
                return;
            };
        }
    }

    fn readConn(self: *Server, conn: *Conn) void {
        while (!conn.dead) {
            const n = c.read(conn.fd, &self.buf, self.buf.len);
            if (n == 0) return self.drop(conn);
            if (n < 0) {
                if (!sys.wouldBlock()) self.drop(conn);
                return;
            }
            const bytes = self.buf[0..@intCast(n)];
            if (conn.upgraded) self.feedFrames(conn, bytes) else self.feedRequest(conn, bytes);
        }
    }

    fn feedRequest(self: *Server, conn: *Conn, bytes: []const u8) void {
        if (conn.request.items.len + bytes.len > MAX_REQUEST) return self.refuse(conn, "431 Request Header Fields Too Large");
        conn.request.appendSlice(self.gpa, bytes) catch return self.drop(conn);
        const end = std.mem.indexOf(u8, conn.request.items, "\r\n\r\n") orelse return;
        const head = conn.request.items[0..end];
        const rest = conn.request.items[end + 4 ..];

        var lines = std.mem.splitSequence(u8, head, "\r\n");
        const request_line = lines.next() orelse return self.refuse(conn, "400 Bad Request");
        var parts = std.mem.splitScalar(u8, request_line, ' ');
        _ = parts.next();
        const target = parts.next() orelse return self.refuse(conn, "400 Bad Request");

        var upgrade = false;
        var key: ?[]const u8 = null;
        while (lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            const name = std.mem.trim(u8, line[0..colon], " ");
            const value = std.mem.trim(u8, line[colon + 1 ..], " ");
            if (std.ascii.eqlIgnoreCase(name, "upgrade") and std.ascii.eqlIgnoreCase(value, "websocket")) upgrade = true;
            if (std.ascii.eqlIgnoreCase(name, "sec-websocket-key")) key = value;
        }
        if (!upgrade) return self.serve(conn, request_line, target);

        var token_buf: [256]u8 = undefined;
        const token = queryParam(target, "t", &token_buf) orelse "";
        if (!sys.timingSafeEql(token, self.token)) return self.refuse(conn, "401 Unauthorized");
        if (self.bozoCount() >= policy.MAX_BOZOS) return self.refuse(conn, "429 Too Many Requests");
        const k = key orelse return self.refuse(conn, "400 Bad Request");

        var accept_buf: [28]u8 = undefined;
        const accept = ws.acceptKey(k, &accept_buf);
        var resp: [160]u8 = undefined;
        const head_out = std.fmt.bufPrint(&resp, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n", .{accept}) catch unreachable;
        self.queue(conn, head_out);
        conn.upgraded = true;
        const one: c_int = 1;
        _ = c.setsockopt(conn.fd, c.IPPROTO_TCP, c.TCP_NODELAY, &one, @sizeOf(c_int));
        const leftover = self.gpa.dupe(u8, rest) catch return self.drop(conn);
        defer self.gpa.free(leftover);
        conn.request.clearAndFree(self.gpa);
        if (leftover.len > 0) self.feedFrames(conn, leftover);
    }

    // The client, out of the binary. Only names the table holds can be served,
    // so there is no path to contain.
    fn serve(self: *Server, conn: *Conn, request_line: []const u8, target: []const u8) void {
        const get = std.mem.startsWith(u8, request_line, "GET ");
        if (!get and !std.mem.startsWith(u8, request_line, "HEAD ")) return self.refuse(conn, "405 Method Not Allowed");
        const path_end = std.mem.indexOfAny(u8, target, "?#") orelse target.len;
        const name = std.mem.trimStart(u8, target[0..path_end], "/");
        const body = web.find(name) orelse {
            const text = if (web.empty()) "the client is not built: run mise run build, then zig build\n" else "not found\n";
            return self.respond(conn, "404 Not Found", "text/plain; charset=utf-8", text, get);
        };
        self.respond(conn, "200 OK", web.contentType(name), body, get);
    }

    fn respond(self: *Server, conn: *Conn, status: []const u8, content_type: []const u8, body: []const u8, with_body: bool) void {
        const head = std.fmt.allocPrint(self.gpa, "HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nCache-Control: no-cache, no-store, must-revalidate\r\nConnection: close\r\n\r\n", .{ status, content_type, body.len }) catch return self.drop(conn);
        defer self.gpa.free(head);
        conn.out.appendSlice(self.gpa, head) catch return self.drop(conn);
        if (with_body) conn.out.appendSlice(self.gpa, body) catch return self.drop(conn);
        conn.closing = true;
        conn.closing_at = clock.monoMs();
        self.flush(conn);
    }

    fn bozoCount(self: *Server) usize {
        var n: usize = 0;
        for (self.conns.items) |conn| n += @intFromBool(conn.upgraded and !conn.dead);
        return n;
    }

    fn refuse(self: *Server, conn: *Conn, status: []const u8) void {
        var resp: [128]u8 = undefined;
        const text = std.fmt.bufPrint(&resp, "HTTP/1.1 {s}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{status}) catch return self.drop(conn);
        _ = sys.send(conn.fd, text) catch {};
        self.drop(conn);
    }

    fn feedFrames(self: *Server, conn: *Conn, bytes: []const u8) void {
        conn.parser.feed(self.gpa, bytes) catch return self.closeConn(conn);
        while (!conn.dead and !conn.closing) {
            const msg = conn.parser.next(self.gpa) catch return self.closeConn(conn);
            switch (msg orelse return) {
                .text => |text| self.onMessage(conn, text),
                .binary => {},
                .ping => |payload| self.sendFrame(conn, .pong, payload),
                .pong => {},
                .close => return self.closeConn(conn),
            }
        }
    }

    fn onMessage(self: *Server, conn: *Conn, text: []const u8) void {
        const parsed = std.json.parseFromSlice(std.json.Value, self.gpa, text, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const obj = parsed.value.object;
        const kind = str(obj, "type") orelse return;

        if (std.mem.eql(u8, kind, "hoink")) return self.hoink(conn, str(obj, "name"), str(obj, "whiteface"));
        if (!conn.hoinked) return;

        if (std.mem.eql(u8, kind, "submit")) {
            const body = str(obj, "text") orelse return;
            const result = self.policy.submit(body, conn.name, &conn.id) catch return;
            switch (result) {
                .ignored => {},
                .rejected => |reason| self.sendJson(conn, .{ .type = "rejected", .reason = reason }),
                .queued => |id| {
                    const entry = self.policy.list()[self.policy.list().len - 1];
                    self.sendJson(conn, .{ .type = "pending", .id = id, .text = entry.text, .bozo = entry.bozo });
                },
                .send => |clean| {
                    defer self.gpa.free(clean);
                    const added = self.outbox.add(clean, conn.name) catch null;
                    if (added == null) {
                        self.sendJson(conn, .{ .type = "rejected", .reason = "outbox full" });
                    } else self.sendJson(conn, .{ .type = "accepted", .text = clean });
                },
            }
        } else if (std.mem.eql(u8, kind, "key")) {
            const name = str(obj, "key") orelse return;
            switch (self.policy.submitKey(name, conn.name, &conn.id, conn.whiteface)) {
                .rejected, .refused => |reason| self.sendJson(conn, .{ .type = "key:refused", .key = name, .reason = reason }),
                .send => |k| {
                    if (self.keys_queued.items.len >= MAX_KEYS) return self.sendJson(conn, .{ .type = "key:refused", .key = name, .reason = "too many keys waiting" });
                    self.record(.{ .kind = .key, .who = conn.name, .bozo = &conn.id, .text = k });
                    self.keys_queued.append(self.gpa, .{ .name = k, .at = clock.monoMs() }) catch return;
                    self.pressKeys();
                },
            }
        } else if (std.mem.eql(u8, kind, "f2f")) {
            const body = str(obj, "text") orelse return;
            const msg = (self.lane.say(conn.name, body, false, clock.wallMs()) catch return) orelse return;
            self.record(.{ .kind = .f2f, .who = msg.from, .text = msg.text });
            self.snapshot_dirty = true;
            self.broadcastJson(.{ .type = "f2f", .msg = msg, .nonce = str(obj, "nonce") });
        } else if (std.mem.eql(u8, kind, "name")) {
            const raw = str(obj, "name") orelse return;
            const owned = cleanName(self.gpa, raw) catch return;
            self.gpa.free(conn.name);
            conn.name = owned;
            self.sendJson(conn, .{ .type = "named", .name = conn.name });
            self.sendRoster();
        } else if (std.mem.eql(u8, kind, "here")) {
            const idle = if (obj.get("idle")) |v| v == .bool and v.bool else false;
            if (idle != conn.idle) {
                conn.idle = idle;
                self.sendRoster();
            }
        } else if (std.mem.eql(u8, kind, "typing")) {
            const now = clock.monoMs();
            if (conn.typing_at != 0 and now - conn.typing_at < TYPING_MS) return;
            conn.typing_at = now;
            for (self.conns.items) |other| {
                if (other != conn and other.hoinked) self.sendJson(other, .{ .type = "typing", .bozo = &conn.id, .name = conn.name });
            }
        } else if (std.mem.eql(u8, kind, "f2f:older")) {
            const before: i64 = if (obj.get("before")) |v| switch (v) {
                .integer => |i| i,
                .float => |f| if (std.math.isFinite(f)) @intFromFloat(@max(@min(f, 9e15), -9e15)) else return,
                else => return,
            } else return;
            self.sendOlder(conn, before);
        } else if (std.mem.eql(u8, kind, "refresh")) {
            self.sendScreen(conn);
        } else if (std.mem.eql(u8, kind, "scrollback")) {
            const asked: usize = if (obj.get("lines")) |v| switch (v) {
                .integer => |i| if (i > 0) @intCast(@min(i, HISTORY_LIMIT)) else DEFAULT_SCROLLBACK,
                .float => |f| if (f >= 1) @intFromFloat(@min(f, HISTORY_LIMIT)) else DEFAULT_SCROLLBACK,
                else => DEFAULT_SCROLLBACK,
            } else DEFAULT_SCROLLBACK;
            // asked is the lines above the screen, as capture-pane -S counted
            // them; the screen comes with them.
            const data = screen.scrollback(self.gpa, &self.term, asked + self.cfg.rows) catch return;
            defer self.gpa.free(data);
            const kept = screen.history(&self.term);
            self.sendJson(conn, .{ .type = "scrollback", .data = data, .cols = self.cfg.cols, .rows = self.cfg.rows, .lines = std.mem.count(u8, data, "\n") + 1, .history = kept.size, .alternate = kept.alternate });
        } else if (isWhitefaceCommand(kind)) {
            var reply: std.ArrayList(u8) = .empty;
            defer reply.deinit(self.gpa);
            if (conn.whiteface) self.control(obj, kind, &reply) else self.replyError(&reply, "not the whiteface");
            if (reply.items.len < 2 or reply.items[0] != '{') return;
            const framed = std.fmt.allocPrint(self.gpa, "{{\"type\":\"control\",\"cmd\":\"{s}\",{s}", .{ kind, reply.items[1..] }) catch return;
            defer self.gpa.free(framed);
            self.sendFrame(conn, .text, framed);
        }
    }

    fn hoink(self: *Server, conn: *Conn, name: ?[]const u8, whiteface: ?[]const u8) void {
        if (name) |raw| {
            const owned = cleanName(self.gpa, raw) catch return;
            self.gpa.free(conn.name);
            conn.name = owned;
        } else if (conn.name.len == 0) {
            conn.name = self.gpa.dupe(u8, "bozo") catch return;
        }
        var refused = false;
        if (whiteface) |wf| {
            if (sys.timingSafeEql(wf, self.wf_token) and (self.whiteface_holder == null or self.whiteface_holder == conn)) {
                conn.whiteface = true;
                self.whiteface_holder = conn;
            } else refused = true;
        }
        if (!conn.hoinked) conn.since = clock.wallMs();
        conn.hoinked = true;
        self.record(.{ .kind = .join, .who = conn.name, .bozo = &conn.id, .text = @tagName(conn.via) });
        if (whiteface != null) self.record(.{ .kind = .whiteface, .who = conn.name, .bozo = &conn.id, .text = if (refused) "refused" else "claimed" });
        const lane = self.lane.history();
        self.sendJson(conn, .{
            .type = "hoink",
            .mode = self.policy.modeFor(&conn.id),
            .state = self.readState(),
            .cols = self.cfg.cols,
            .rows = self.cfg.rows,
            .bozoId = &conn.id,
            .name = conn.name,
            .whiteface = conn.whiteface,
            .pending = if (conn.whiteface) self.policy.list() else null,
            .outbox = self.outbox.list(),
            .outboxMode = self.outbox.mode,
            .f2f = lane[lane.len -| F2F_GREETING ..],
        });
        if (refused) self.sendJson(conn, .{ .type = "whiteface:refused", .reason = if (self.whiteface_holder != null) "someone else holds the whiteface" else "wrong whiteface token" });
        self.sendScreen(conn);
        var history: [transcript.MAX_HISTORY]transcript.Entry = undefined;
        const entries = self.tail.entries(&history);
        if (entries.len > 0) self.sendJson(conn, .{ .type = "transcript:history", .entries = entries });
        self.sendRoster();
    }

    fn sendScreen(self: *Server, conn: *Conn) void {
        const m = screen.mirror(self.gpa, &self.term) catch return;
        defer self.gpa.free(m.data);
        self.sendJson(conn, .{ .type = "screen", .data = m.data, .cursor = .{ .x = m.x, .y = m.y } });
    }

    fn roster(self: *Server) ![]RosterEntry {
        var list: std.ArrayList(RosterEntry) = .empty;
        for (self.conns.items) |conn| {
            if (!conn.hoinked or conn.dead) continue;
            try list.append(self.gpa, .{
                .id = &conn.id,
                .name = conn.name,
                .mode = self.policy.modeFor(&conn.id),
                .trusted = self.policy.trustedMode(&conn.id) != null,
                .whiteface = self.whiteface_holder == conn,
                .idle = conn.idle,
                .since = conn.since,
                .via = @tagName(conn.via),
            });
        }
        return list.toOwnedSlice(self.gpa);
    }

    fn sendRoster(self: *Server) void {
        const bozos = self.roster() catch return;
        defer self.gpa.free(bozos);
        self.broadcastJson(.{ .type = "roster", .mode = self.policy.mode, .bozos = bozos });
    }

    fn sendJson(self: *Server, conn: *Conn, value: anytype) void {
        const json = std.json.Stringify.valueAlloc(self.gpa, value, .{ .emit_null_optional_fields = false }) catch return;
        defer self.gpa.free(json);
        self.sendFrame(conn, .text, json);
    }

    fn broadcastJson(self: *Server, value: anytype) void {
        const json = std.json.Stringify.valueAlloc(self.gpa, value, .{ .emit_null_optional_fields = false }) catch return;
        defer self.gpa.free(json);
        for (self.conns.items) |conn| {
            if (conn.hoinked and conn.via == .local) self.sendFrame(conn, .text, json);
        }
        if (self.anyBigtopBozo()) self.uplinkEnvelope("*", json);
    }

    fn sendFrame(self: *Server, conn: *Conn, opcode: ws.Opcode, payload: []const u8) void {
        if (conn.dead or conn.closing or !conn.upgraded) return;
        if (conn.via == .bigtop) {
            switch (opcode) {
                .text => self.uplinkEnvelope(&conn.id, payload),
                .binary => {
                    const b64 = self.gpa.alloc(u8, std.base64.standard.Encoder.calcSize(payload.len)) catch return;
                    defer self.gpa.free(b64);
                    const text = std.fmt.allocPrint(self.gpa, "{{\"to\":\"{s}\",\"bin\":\"{s}\"}}", .{ &conn.id, std.base64.standard.Encoder.encode(b64, payload) }) catch return;
                    defer self.gpa.free(text);
                    self.uplinkFrame(.text, text);
                },
                else => {},
            }
            return;
        }
        var hb: [10]u8 = undefined;
        self.queue(conn, ws.header(&hb, opcode, payload.len));
        self.queue(conn, payload);
    }

    fn queue(self: *Server, conn: *Conn, bytes: []const u8) void {
        if (conn.dead) return;
        if (conn.out.items.len + bytes.len > MAX_BACKLOG) return self.drop(conn);
        conn.out.appendSlice(self.gpa, bytes) catch return self.drop(conn);
        self.flush(conn);
    }

    fn flush(self: *Server, conn: *Conn) void {
        if (conn.dead) return;
        while (conn.out.items.len > 0) {
            const n = sys.send(conn.fd, conn.out.items) catch return self.drop(conn);
            if (n == 0) return;
            if (conn.closing) conn.closing_at = clock.monoMs();
            const rest = conn.out.items.len - n;
            std.mem.copyForwards(u8, conn.out.items[0..rest], conn.out.items[n..]);
            conn.out.shrinkRetainingCapacity(rest);
        }
        if (conn.closing) self.drop(conn);
    }

    fn closeConn(self: *Server, conn: *Conn) void {
        if (conn.closing or conn.dead) return;
        if (conn.via == .bigtop) {
            var buf: [48]u8 = undefined;
            self.uplinkFrame(.text, std.fmt.bufPrint(&buf, "{{\"to\":\"{s}\",\"evict\":true}}", .{&conn.id}) catch return);
            return self.drop(conn);
        }
        self.sendFrame(conn, .close, "");
        conn.closing = true;
        conn.closing_at = clock.monoMs();
        self.flush(conn);
    }

    fn drop(self: *Server, conn: *Conn) void {
        if (conn.dead) return;
        conn.dead = true;
        if (conn.via == .local) _ = c.close(conn.fd);
        if (self.whiteface_holder == conn) self.whiteface_holder = null;
        self.policy.forget(&conn.id);
        if (conn.hoinked) {
            self.record(.{ .kind = .leave, .who = conn.name, .bozo = &conn.id });
            self.sendRoster();
        }
    }

    fn freeConn(self: *Server, conn: *Conn) void {
        if (!conn.dead and conn.via == .local) _ = c.close(conn.fd);
        conn.request.deinit(self.gpa);
        conn.out.deinit(self.gpa);
        conn.parser.deinit(self.gpa);
        self.gpa.free(conn.name);
        self.gpa.destroy(conn);
    }

    fn reap(self: *Server) void {
        // A peer that stops reading would otherwise keep a closed connection's
        // close frame, and the connection, forever: there is no heartbeat here.
        // The grace runs from the last byte it took, so a slow reader of a big
        // response is not cut off mid-body.
        const now = clock.monoMs();
        for (self.conns.items) |conn| if (conn.closing and !conn.dead and now - conn.closing_at > CLOSE_GRACE_MS) self.drop(conn);
        var i: usize = 0;
        while (i < self.conns.items.len) {
            if (self.conns.items[i].dead) self.freeConn(self.conns.swapRemove(i)) else i += 1;
        }
        i = 0;
        while (i < self.ctls.items.len) {
            if (self.ctls.items[i].dead) self.freeCtl(self.ctls.swapRemove(i)) else i += 1;
        }
    }

    // The tunnel.

    fn startTunnel(self: *Server) void {
        self.tunnel_log = self.path("cloudflared.log") catch return;
        self.tunnel = .{ .port = self.cfg.port, .log_path = self.tunnel_log };
        const t = &self.tunnel.?;
        if (self.cfg.resumed) |snap| if (snap.tunnel.pid) |pid| if (snap.tunnel.url) |url| {
            if (t.adopt(@intCast(pid), url)) {
                std.debug.print("[tunnel] kept {s} (cloudflared {d})\n", .{ url, pid });
                return;
            }
        };
        t.start(self.cfg.cloudflared) catch |err| {
            std.debug.print("[tunnel] {s}\n", .{@errorName(err)});
            self.tunnel = null;
        };
    }

    fn pollTunnel(self: *Server) void {
        const t = if (self.tunnel) |*t| t else return;
        switch (t.poll()) {
            .none => return,
            .announced => std.debug.print("[tunnel] {s}\n", .{t.url.?}),
            .closed => std.debug.print("[tunnel] cloudflared exited\n", .{}),
            .timed_out => std.debug.print("[tunnel] cloudflared did not announce a URL in time - see {s}\n", .{self.tunnel_log}),
        }
        self.writeMeta() catch {};
        self.snapshot_dirty = true;
    }

    // The bigtop uplink.

    fn anyBigtopBozo(self: *Server) bool {
        const u = self.uplink orelse return false;
        if (u.client.state != .open) return false;
        for (self.conns.items) |conn| if (conn.via == .bigtop and conn.hoinked and !conn.dead) return true;
        return false;
    }

    fn connectUplink(self: *Server) void {
        const u = if (self.uplink) |*u| u else return;
        if (u.client.state != .idle or clock.monoMs() < u.next_try) return;
        const where = uplink.uplinkPath(self.gpa, u.client.target.prefix, u.room, self.token, u.key) catch return;
        defer self.gpa.free(where);
        u.client.connect(self.gpa, self.io, where) catch |err| {
            if (err != error.Closed) std.debug.print("[bigtop] {s}\n", .{@errorName(err)});
            return self.uplinkClosed();
        };
    }

    fn uplinkRetry(self: *Server) void {
        const u = if (self.uplink) |*u| u else return;
        u.next_try = clock.monoMs() + u.backoff;
        u.backoff = @min(u.backoff * 2, BACKOFF_MAX);
    }

    // Every bigtop bozo goes with the uplink; their browsers reconnect.
    fn uplinkClosed(self: *Server) void {
        const u = if (self.uplink) |*u| u else return;
        if (u.client.state == .open) std.debug.print("[bigtop] uplink closed\n", .{});
        u.client.close();
        for (self.conns.items) |conn| if (conn.via == .bigtop) self.drop(conn);
        self.uplinkRetry();
    }

    const UplinkEvents = struct {
        server: *Server,

        pub fn onOpen(e: UplinkEvents) void {
            const u = &e.server.uplink.?;
            u.backoff = BACKOFF_MIN;
            std.debug.print("[bigtop] uplink open, room {s}\n", .{u.room});
        }

        pub fn onText(e: UplinkEvents, text: []const u8) void {
            e.server.downlink(text);
        }
    };

    fn readUplink(self: *Server) void {
        const u = if (self.uplink) |*u| u else return;
        u.client.read(self.gpa, &self.buf, UplinkEvents{ .server = self }) catch |err| {
            if (err == error.Refused) std.debug.print("[bigtop] refused: {s}\n", .{u.client.refusal()});
            self.uplinkClosed();
        };
    }

    fn downlink(self: *Server, text: []const u8) void {
        const parsed = std.json.parseFromSlice(std.json.Value, self.gpa, text, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const obj = parsed.value.object;
        const from = str(obj, "from") orelse return;
        const event = str(obj, "event") orelse return;
        if (from.len != 8) return;
        if (std.mem.eql(u8, event, "join")) {
            if (self.bigtopConn(from) != null) return;
            const conn = self.gpa.create(Conn) catch return;
            conn.* = .{ .fd = -1, .id = from[0..8].*, .upgraded = true, .via = .bigtop };
            self.conns.append(self.gpa, conn) catch self.gpa.destroy(conn);
        } else if (std.mem.eql(u8, event, "leave")) {
            if (self.bigtopConn(from)) |conn| self.drop(conn);
        } else if (std.mem.eql(u8, event, "message")) {
            const conn = self.bigtopConn(from) orelse return;
            const payload = obj.get("payload") orelse return;
            const raw = std.json.Stringify.valueAlloc(self.gpa, payload, .{}) catch return;
            defer self.gpa.free(raw);
            self.onMessage(conn, raw);
        }
    }

    fn bigtopConn(self: *Server, id: []const u8) ?*Conn {
        for (self.conns.items) |conn| if (conn.via == .bigtop and !conn.dead and std.mem.eql(u8, &conn.id, id)) return conn;
        return null;
    }

    fn uplinkEnvelope(self: *Server, to: []const u8, payload: []const u8) void {
        const text = std.fmt.allocPrint(self.gpa, "{{\"to\":\"{s}\",\"payload\":{s}}}", .{ to, payload }) catch return;
        defer self.gpa.free(text);
        self.uplinkFrame(.text, text);
    }

    fn uplinkFrame(self: *Server, opcode: ws.Opcode, payload: []const u8) void {
        const u = if (self.uplink) |*u| u else return;
        u.client.frame(self.gpa, opcode, payload) catch self.uplinkClosed();
    }

    fn flushUplink(self: *Server) void {
        const u = if (self.uplink) |*u| u else return;
        u.client.flush() catch self.uplinkClosed();
    }

    // The control socket: one JSON request per line, one JSON reply per line.

    fn acceptCtls(self: *Server) void {
        while (sys.accept(self.ctl_fd)) |fd| {
            const ctl = self.gpa.create(Ctl) catch {
                _ = c.close(fd);
                return;
            };
            ctl.* = .{ .fd = fd };
            self.ctls.append(self.gpa, ctl) catch {
                _ = c.close(fd);
                self.gpa.destroy(ctl);
            };
        }
    }

    fn readCtl(self: *Server, ctl: *Ctl) void {
        while (!ctl.dead) {
            const n = c.read(ctl.fd, &self.buf, self.buf.len);
            if (n == 0) return self.dropCtl(ctl);
            if (n < 0) {
                if (!sys.wouldBlock()) self.dropCtl(ctl);
                return;
            }
            if (ctl.in.items.len + @as(usize, @intCast(n)) > MAX_CONTROL) return self.dropCtl(ctl);
            ctl.in.appendSlice(self.gpa, self.buf[0..@intCast(n)]) catch return self.dropCtl(ctl);
            while (std.mem.indexOfScalar(u8, ctl.in.items, '\n')) |nl| {
                const line = self.gpa.dupe(u8, ctl.in.items[0..nl]) catch return self.dropCtl(ctl);
                defer self.gpa.free(line);
                const rest = ctl.in.items.len - nl - 1;
                std.mem.copyForwards(u8, ctl.in.items[0..rest], ctl.in.items[nl + 1 ..]);
                ctl.in.shrinkRetainingCapacity(rest);
                self.controlLine(ctl, line);
            }
        }
    }

    fn controlLine(self: *Server, ctl: *Ctl, line: []const u8) void {
        var reply: std.ArrayList(u8) = .empty;
        defer reply.deinit(self.gpa);
        const parsed = std.json.parseFromSlice(std.json.Value, self.gpa, line, .{}) catch {
            self.replyError(&reply, "not json");
            return self.answerCtl(ctl, reply.items);
        };
        defer parsed.deinit();
        if (parsed.value != .object) {
            self.replyError(&reply, "not an object");
            return self.answerCtl(ctl, reply.items);
        }
        const cmd = str(parsed.value.object, "cmd") orelse "";
        self.control(parsed.value.object, cmd, &reply);
        self.answerCtl(ctl, reply.items);
        if (std.mem.eql(u8, cmd, "stop") or std.mem.eql(u8, cmd, "handover")) {
            self.flushCtl(ctl);
            self.handover = std.mem.eql(u8, cmd, "handover");
            self.running = false;
        }
    }

    fn answerCtl(self: *Server, ctl: *Ctl, reply: []const u8) void {
        ctl.out.appendSlice(self.gpa, reply) catch return self.dropCtl(ctl);
        ctl.out.append(self.gpa, '\n') catch return self.dropCtl(ctl);
        self.flushCtl(ctl);
    }

    fn flushCtl(self: *Server, ctl: *Ctl) void {
        while (!ctl.dead and ctl.out.items.len > 0) {
            const n = sys.send(ctl.fd, ctl.out.items) catch return self.dropCtl(ctl);
            if (n == 0) return;
            const rest = ctl.out.items.len - n;
            std.mem.copyForwards(u8, ctl.out.items[0..rest], ctl.out.items[n..]);
            ctl.out.shrinkRetainingCapacity(rest);
        }
    }

    fn dropCtl(self: *Server, ctl: *Ctl) void {
        _ = self;
        if (ctl.dead) return;
        ctl.dead = true;
        _ = c.close(ctl.fd);
    }

    fn freeCtl(self: *Server, ctl: *Ctl) void {
        if (!ctl.dead) _ = c.close(ctl.fd);
        ctl.in.deinit(self.gpa);
        ctl.out.deinit(self.gpa);
        self.gpa.destroy(ctl);
    }

    fn replyJson(self: *Server, reply: *std.ArrayList(u8), value: anytype) void {
        const json = std.json.Stringify.valueAlloc(self.gpa, value, .{ .emit_null_optional_fields = false }) catch return;
        defer self.gpa.free(json);
        reply.appendSlice(self.gpa, json) catch {};
    }

    fn replyError(self: *Server, reply: *std.ArrayList(u8), message: []const u8) void {
        self.replyJson(reply, .{ .ok = false, .@"error" = message });
    }

    // The commands both the CLI and the whiteface can send, with the replies the
    // TS dispatcher gave. Gate decisions are made here, never in a client.
    fn control(self: *Server, obj: std.json.ObjectMap, cmd: []const u8, reply: *std.ArrayList(u8)) void {
        const eql = std.mem.eql;
        if (eql(u8, cmd, "status")) {
            const bozos = self.roster() catch return self.replyError(reply, "out of memory");
            defer self.gpa.free(bozos);
            const l = self.links() catch return;
            defer l.deinit(self.gpa);
            const connected = if (self.uplink) |u| u.client.state == .open else false;
            return self.replyJson(reply, .{ .ok = true, .session = self.cfg.session, .state = self.state, .mode = self.policy.mode, .outboxMode = self.outbox.mode, .bozos = bozos, .pending = self.policy.list(), .outbox = self.outbox.list(), .url = l.url, .tunnel = l.tunnel, .whitefaceUrl = l.whitefaceUrl, .bigtop = if (l.bigtop) |b| .{ .url = b, .connected = connected } else null });
        }
        if (eql(u8, cmd, "who")) {
            const bozos = self.roster() catch return self.replyError(reply, "out of memory");
            defer self.gpa.free(bozos);
            return self.replyJson(reply, .{ .ok = true, .mode = self.policy.mode, .bozos = bozos });
        }
        if (eql(u8, cmd, "list")) return self.replyJson(reply, .{ .ok = true, .pending = self.policy.list() });
        if (eql(u8, cmd, "outbox")) return self.replyJson(reply, .{ .ok = true, .outbox = self.outbox.list() });
        if (eql(u8, cmd, "mode")) {
            const want = str(obj, "mode") orelse return self.replyError(reply, "which mode?");
            const next = if (eql(u8, want, "toggle")) (if (self.policy.mode == .gallery) "yolo" else "gallery") else want;
            const mode = self.policy.setMode(next) catch return self.replyErrorFmt(reply, "unknown mode: {s}", .{want});
            return self.replyJson(reply, .{ .ok = true, .mode = mode });
        }
        if (eql(u8, cmd, "approve") or eql(u8, cmd, "deny") or eql(u8, cmd, "approve-next") or eql(u8, cmd, "deny-next")) {
            const approving = eql(u8, cmd, "approve") or eql(u8, cmd, "approve-next");
            const id = if (eql(u8, cmd, "approve") or eql(u8, cmd, "deny"))
                idOf(obj) orelse return self.replyError(reply, "which id?")
            else if (self.policy.list().len > 0) self.policy.list()[0].id else return self.replyJson(reply, .{ .ok = true, .pending = 0 });
            // Released into a full outbox, a message would be lost: it stays
            // held, and the host is told why.
            if (approving and self.outbox.list().len >= outbox.MAX_OUTBOX) return self.replyErrorFmt(reply, "the outbox is full ({d}): #{d} stays held until it drains", .{ outbox.MAX_OUTBOX, id });
            const entry = (if (approving) self.policy.approve(id) else self.policy.deny(id)) orelse
                return self.replyErrorFmt(reply, "no pending message {d}", .{id});
            defer self.policy.freePending(entry);
            if (approving) {
                _ = self.outbox.add(entry.text, entry.bozo) catch null;
                return self.replyJson(reply, .{ .ok = true, .approved = entry });
            }
            return self.replyJson(reply, .{ .ok = true, .denied = entry });
        }
        if (eql(u8, cmd, "deny-all")) {
            const all = self.policy.denyAll() catch return self.replyError(reply, "out of memory");
            defer {
                for (all) |e| self.policy.freePending(e);
                self.gpa.free(all);
            }
            return self.replyJson(reply, .{ .ok = true, .denied = all });
        }
        if (eql(u8, cmd, "approve-all")) {
            // As many as the outbox has room for, oldest first; the rest stay
            // held rather than being released into nothing.
            var released: std.ArrayList(policy.Pending) = .empty;
            defer {
                for (released.items) |e| self.policy.freePending(e);
                released.deinit(self.gpa);
            }
            while (self.policy.list().len > 0 and self.outbox.list().len < outbox.MAX_OUTBOX) {
                const entry = self.policy.approve(self.policy.list()[0].id) orelse break;
                released.append(self.gpa, entry) catch {
                    self.policy.freePending(entry);
                    break;
                };
                _ = self.outbox.add(entry.text, entry.bozo) catch null;
            }
            return self.replyJson(reply, .{ .ok = true, .approved = released.items, .pending = self.policy.list().len });
        }
        if (eql(u8, cmd, "cancel")) {
            const id = idOf(obj) orelse return self.replyError(reply, "which id?");
            const e = self.outbox.cancel(id) catch |err| return self.outboxError(reply, err, id);
            defer self.outbox.release(e);
            return self.replyJson(reply, .{ .ok = true, .cancelled = e });
        }
        if (eql(u8, cmd, "bump")) {
            const id = idOf(obj) orelse return self.replyError(reply, "which id?");
            self.outbox.bump(id) catch |err| return self.outboxError(reply, err, id);
            for (self.outbox.list()) |e| if (e.id == id) return self.replyJson(reply, .{ .ok = true, .bumped = e });
            return self.replyJson(reply, .{ .ok = true });
        }
        if (eql(u8, cmd, "cancel-all")) {
            var dropping: std.ArrayList(outbox.Entry) = .empty;
            defer dropping.deinit(self.gpa);
            for (self.outbox.list()) |e| if (e.state != .sending) dropping.append(self.gpa, e) catch {};
            self.replyJson(reply, .{ .ok = true, .cancelled = dropping.items });
            _ = self.outbox.cancelAll();
            return;
        }
        if (eql(u8, cmd, "say")) {
            const body = str(obj, "text") orelse "";
            const msg = (self.lane.say("host", body, true, clock.wallMs()) catch null) orelse return self.replyError(reply, "nothing to say");
            self.record(.{ .kind = .f2f, .who = "host", .text = msg.text });
            self.snapshot_dirty = true;
            self.broadcastJson(.{ .type = "f2f", .msg = msg });
            return self.replyJson(reply, .{ .ok = true, .said = msg });
        }
        if (eql(u8, cmd, "kick")) {
            const who = str(obj, "who") orelse return self.replyError(reply, "who?");
            const conn = self.pick(who, reply) orelse return;
            self.record(.{ .kind = .kick, .who = conn.name, .bozo = &conn.id });
            self.replyJson(reply, .{ .ok = true, .kicked = .{ .id = &conn.id, .name = conn.name } });
            self.sendJson(conn, .{ .type = "bye", .text = "the host closed your connection" });
            self.closeConn(conn);
            return;
        }
        if (eql(u8, cmd, "trust")) {
            const who = str(obj, "who") orelse return self.replyError(reply, "who?");
            const mode = str(obj, "mode") orelse return self.replyError(reply, "which mode?");
            const conn = self.pick(who, reply) orelse return;
            if (eql(u8, mode, "default") or eql(u8, mode, "clear")) {
                _ = self.policy.untrust(&conn.id);
                return self.replyJson(reply, .{ .ok = true, .trusted = .{ .id = &conn.id, .name = conn.name } });
            }
            const m = self.policy.trust(&conn.id, mode) catch return self.replyErrorFmt(reply, "unknown mode: {s}", .{mode});
            return self.replyJson(reply, .{ .ok = true, .trusted = .{ .id = &conn.id, .name = conn.name, .mode = m } });
        }
        if (eql(u8, cmd, "stop")) return self.replyJson(reply, .{ .ok = true, .stopping = true });
        if (eql(u8, cmd, "rotate")) return self.rotate(reply);
        if (eql(u8, cmd, "handover")) return self.replyJson(reply, .{ .ok = true, .stopping = true });
        self.replyErrorFmt(reply, "unknown command: {s}", .{cmd});
    }

    // The link is the whole credential, so taking one back means changing what
    // is behind it: everyone is put out first, then both tokens change.
    fn rotate(self: *Server, reply: *std.ArrayList(u8)) void {
        for (self.conns.items) |conn| {
            if (!conn.upgraded or conn.dead) continue;
            self.sendJson(conn, .{ .type = "bye", .text = "the host reset the link - ask them for the new one" });
            self.closeConn(conn);
        }
        const token = sys.randomHex(16);
        const wf = sys.randomHex(16);
        const new_token = self.gpa.dupe(u8, &token) catch return self.replyError(reply, "out of memory");
        const new_wf = self.gpa.dupe(u8, &wf) catch {
            self.gpa.free(new_token);
            return self.replyError(reply, "out of memory");
        };
        self.record(.{ .kind = .rotate, .who = "host" });
        self.snapshot_dirty = true;
        self.gpa.free(self.token);
        self.gpa.free(self.wf_token);
        self.token = new_token;
        self.wf_token = new_wf;
        // A bigtop room's token is fixed by whoever claimed it, so rotating is
        // leaving the room and reclaiming it under the new secret, at once.
        if (self.uplink) |*u| {
            self.uplinkClosed();
            u.next_try = 0;
            u.backoff = BACKOFF_MIN;
        }
        self.writeMeta() catch {};
        const l = self.links() catch return;
        defer l.deinit(self.gpa);
        self.replyJson(reply, .{ .ok = true, .meta = .{ .session = self.cfg.session, .pid = c.getpid(), .port = self.cfg.port, .token = self.token, .url = l.url, .whitefaceUrl = l.whitefaceUrl, .bigtop = if (l.bigtop) |b| .{ .url = b } else null } });
    }

    fn replyErrorFmt(self: *Server, reply: *std.ArrayList(u8), comptime fmt: []const u8, args: anytype) void {
        var buf: [256]u8 = undefined;
        self.replyError(reply, std.fmt.bufPrint(&buf, fmt, args) catch "error");
    }

    fn outboxError(self: *Server, reply: *std.ArrayList(u8), err: outbox.Outbox.CancelError, id: u32) void {
        if (err == error.Sending) return self.replyErrorFmt(reply, "o{d} is already going in", .{id});
        self.replyErrorFmt(reply, "nothing in the outbox with id {d}", .{id});
    }

    fn pick(self: *Server, who: []const u8, reply: *std.ArrayList(u8)) ?*Conn {
        return self.findBozo(who) orelse {
            self.replyErrorFmt(reply, "no single bozo matches {s}", .{who});
            return null;
        };
    }

    fn findBozo(self: *Server, who: []const u8) ?*Conn {
        var found: ?*Conn = null;
        for (self.conns.items) |conn| {
            if (!conn.hoinked or conn.dead) continue;
            if (std.mem.eql(u8, &conn.id, who)) return conn;
            if (std.mem.eql(u8, conn.name, who)) {
                if (found != null) return null;
                found = conn;
            }
        }
        return found;
    }
};

// Why a message is not going in, in words the person who sent it can act on.
pub fn holdText(reason: outbox.HoldReason) []const u8 {
    return switch (reason) {
        .draft => "the host has an unsent draft in the prompt box",
        .busy => "the session is still working",
        .dialog => "the session is waiting on a dialog",
        .@"copy-mode" => "the pane is in copy mode",
        .unknown => "the session is not at a prompt",
        .dead => "the pane is gone",
        .@"error" => "the write failed",
        .prompt => "the pane is prompt",
        .unsubmitted => "it was typed into the box but never went in - press Enter on the keypad to send it",
    };
}

fn str(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn idOf(obj: std.json.ObjectMap) ?u32 {
    const v = obj.get("id") orelse return null;
    return switch (v) {
        .integer => |i| if (i > 0 and i <= std.math.maxInt(u32)) @intCast(i) else null,
        .string => |s| std.fmt.parseInt(u32, std.mem.trimStart(u8, s, "#oO"), 10) catch null,
        else => null,
    };
}

fn queryParam(target: []const u8, name: []const u8, out: []u8) ?[]const u8 {
    const q = std.mem.indexOfScalar(u8, target, '?') orelse return null;
    var pairs = std.mem.splitScalar(u8, target[q + 1 ..], '&');
    while (pairs.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (!std.mem.eql(u8, pair[0..eq], name)) continue;
        return percentDecode(pair[eq + 1 ..], out);
    }
    return null;
}

fn percentDecode(in: []const u8, out: []u8) ?[]const u8 {
    var i: usize = 0;
    var n: usize = 0;
    while (i < in.len) : (n += 1) {
        if (n >= out.len) return null;
        if (in[i] == '%' and i + 2 < in.len + 0 and i + 2 <= in.len - 1) {
            out[n] = std.fmt.parseInt(u8, in[i + 1 .. i + 3], 16) catch return null;
            i += 3;
        } else {
            out[n] = if (in[i] == '+') ' ' else in[i];
            i += 1;
        }
    }
    return out[0..n];
}

test "the token is read out of the query, percent-decoded" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("a b/c", queryParam("/?x=1&t=a%20b%2Fc", "t", &buf).?);
    try std.testing.expect(queryParam("/?x=1", "t", &buf) == null);
    try std.testing.expect(queryParam("/", "t", &buf) == null);
}
