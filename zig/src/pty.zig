const std = @import("std");
const c = @import("c");

// What a Claude Code session leaves in the environment of what it runs. The
// claude c2c starts is a session of its own for people to share, and with
// these it takes itself for a child: no transcript, so no history tab, and no
// session descriptor, so a restart cannot resume it.
pub const PARENT_SESSION = [_][*:0]const u8{
    "CLAUDECODE",                    "CLAUDE_CODE_CHILD_SESSION",  "CLAUDE_CODE_CHILD_NOTES_DIR",
    "CLAUDE_CODE_SESSION_ID",        "CLAUDE_CODE_ENTRYPOINT",     "CLAUDE_CODE_MESSAGING_SOCKET",
    "CLAUDE_CODE_MESSAGING_TOKEN",   "CLAUDE_CODE_SESSION_ATTENDED", "CLAUDE_CODE_EXECPATH",
    "CLAUDE_PID",                    "CLAUDE_AGENT_SDK_VERSION",
};

pub const Pty = struct {
    master: c_int,
    pid: c.pid_t,

    pub fn spawn(argv: []const [*:0]const u8, cols: u16, rows: u16) !Pty {
        var ws: c.struct_winsize = .{ .ws_col = cols, .ws_row = rows, .ws_xpixel = 0, .ws_ypixel = 0 };
        var master: c_int = -1;
        const pid = c.forkpty(&master, null, null, &ws);
        if (pid < 0) return error.ForkPtyFailed;
        if (pid == 0) {
            _ = c.setenv("TERM", "xterm-256color", 1);
            _ = c.setenv("COLORTERM", "truecolor", 1);
            _ = c.unsetenv("TMUX");
            _ = c.execvp(argv[0], @ptrCast(argv.ptr));
            c._exit(127);
        }
        return .{ .master = master, .pid = pid };
    }

    // argv ends with its null; claude starts in cwd, as tmux's -c did.
    pub fn spawnIn(argv: []const ?[*:0]const u8, cwd: [*:0]const u8, cols: u16, rows: u16) !Pty {
        var ws: c.struct_winsize = .{ .ws_col = cols, .ws_row = rows, .ws_xpixel = 0, .ws_ypixel = 0 };
        var master: c_int = -1;
        const pid = c.forkpty(&master, null, null, &ws);
        if (pid < 0) return error.ForkPtyFailed;
        if (pid == 0) {
            if (c.chdir(cwd) != 0) c._exit(126);
            _ = c.setenv("TERM", "xterm-256color", 1);
            _ = c.setenv("COLORTERM", "truecolor", 1);
            _ = c.unsetenv("TMUX");
            for (PARENT_SESSION) |name| _ = c.unsetenv(name);
            _ = c.execvp(argv[0].?, @ptrCast(argv.ptr));
            c._exit(127);
        }
        _ = c.fcntl(master, c.F_SETFD, @as(c_int, c.FD_CLOEXEC));
        return .{ .master = master, .pid = pid };
    }

    pub fn write(self: Pty, bytes: []const u8) !void {
        var rest = bytes;
        var stalls: usize = 0;
        while (rest.len > 0) {
            const n = c.write(self.master, rest.ptr, rest.len);
            if (n < 0) {
                const e = std.c._errno().*;
                if ((e == c.EAGAIN or e == c.EINTR) and stalls < 100) {
                    stalls += 1;
                    var fds = [_]c.struct_pollfd{.{ .fd = self.master, .events = c.POLLOUT, .revents = 0 }};
                    _ = c.poll(&fds, 1, 100);
                    continue;
                }
                return error.WriteFailed;
            }
            rest = rest[@intCast(n)..];
        }
    }

    pub fn read(self: Pty, buf: []u8) !usize {
        const n = c.read(self.master, buf.ptr, buf.len);
        if (n < 0) return error.ReadFailed;
        return @intCast(n);
    }

    pub fn resize(self: Pty, cols: u16, rows: u16) !void {
        var ws: c.struct_winsize = .{ .ws_col = cols, .ws_row = rows, .ws_xpixel = 0, .ws_ypixel = 0 };
        if (c.ioctl(self.master, c.TIOCSWINSZ, &ws) < 0) return error.ResizeFailed;
    }

    pub fn alive(self: Pty) bool {
        var status: c_int = 0;
        return c.waitpid(self.pid, &status, c.WNOHANG) == 0;
    }

    pub fn deinit(self: Pty) void {
        _ = c.kill(self.pid, c.SIGHUP);
        _ = c.close(self.master);
    }
};
