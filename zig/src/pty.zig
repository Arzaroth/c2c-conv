const std = @import("std");
const c = @import("c");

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

    pub fn write(self: Pty, bytes: []const u8) !void {
        var rest = bytes;
        while (rest.len > 0) {
            const n = c.write(self.master, rest.ptr, rest.len);
            if (n < 0) return error.WriteFailed;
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
