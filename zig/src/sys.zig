const std = @import("std");
const c = @import("c");

pub fn errno() c_int {
    return std.c._errno().*;
}

pub fn wouldBlock() bool {
    const e = errno();
    return e == c.EAGAIN or e == c.EWOULDBLOCK or e == c.EINTR;
}

pub fn setNonBlocking(fd: c_int) void {
    const flags = c.fcntl(fd, c.F_GETFL, @as(c_int, 0));
    _ = c.fcntl(fd, c.F_SETFL, flags | c.O_NONBLOCK);
}

pub fn closeOnExec(fd: c_int) void {
    _ = c.fcntl(fd, c.F_SETFD, @as(c_int, c.FD_CLOEXEC));
}

pub fn listenTcp(host: []const u8, port: u16) !c_int {
    var hostz: [64]u8 = undefined;
    if (host.len >= hostz.len) return error.BadHost;
    @memcpy(hostz[0..host.len], host);
    hostz[host.len] = 0;

    var addr: c.struct_sockaddr_in = std.mem.zeroes(c.struct_sockaddr_in);
    addr.sin_family = c.AF_INET;
    addr.sin_port = std.mem.nativeToBig(u16, port);
    if (c.inet_pton(c.AF_INET, &hostz, &addr.sin_addr) != 1) return error.BadHost;

    const fd = c.socket(c.AF_INET, c.SOCK_STREAM, 0);
    if (fd < 0) return error.SocketFailed;
    errdefer _ = c.close(fd);
    const one: c_int = 1;
    _ = c.setsockopt(fd, c.SOL_SOCKET, c.SO_REUSEADDR, &one, @sizeOf(c_int));
    if (c.bind(fd, @ptrCast(&addr), @sizeOf(c.struct_sockaddr_in)) != 0) return error.AddressInUse;
    if (c.listen(fd, 64) != 0) return error.ListenFailed;
    setNonBlocking(fd);
    closeOnExec(fd);
    return fd;
}

fn unixAddr(path: []const u8) !c.struct_sockaddr_un {
    var addr: c.struct_sockaddr_un = std.mem.zeroes(c.struct_sockaddr_un);
    addr.sun_family = c.AF_UNIX;
    if (path.len >= addr.sun_path.len) return error.PathTooLong;
    @memcpy(addr.sun_path[0..path.len], path);
    return addr;
}

pub fn listenUnix(path: []const u8) !c_int {
    var addr = try unixAddr(path);
    const fd = c.socket(c.AF_UNIX, c.SOCK_STREAM, 0);
    if (fd < 0) return error.SocketFailed;
    errdefer _ = c.close(fd);
    _ = c.unlink(&addr.sun_path);
    if (c.bind(fd, @ptrCast(&addr), @sizeOf(c.struct_sockaddr_un)) != 0) return error.BindFailed;
    _ = c.chmod(&addr.sun_path, 0o600);
    if (c.listen(fd, 16) != 0) return error.ListenFailed;
    setNonBlocking(fd);
    closeOnExec(fd);
    return fd;
}

pub fn connectUnix(path: []const u8) !c_int {
    var addr = try unixAddr(path);
    const fd = c.socket(c.AF_UNIX, c.SOCK_STREAM, 0);
    if (fd < 0) return error.SocketFailed;
    if (c.connect(fd, @ptrCast(&addr), @sizeOf(c.struct_sockaddr_un)) != 0) {
        _ = c.close(fd);
        return error.ConnectFailed;
    }
    return fd;
}

pub fn accept(fd: c_int) ?c_int {
    const client = c.accept(fd, null, null);
    if (client < 0) return null;
    setNonBlocking(client);
    closeOnExec(client);
    return client;
}

// Never raises SIGPIPE on a socket the peer closed.
pub fn send(fd: c_int, bytes: []const u8) !usize {
    const n = c.send(fd, bytes.ptr, bytes.len, c.MSG_NOSIGNAL);
    if (n < 0) return if (wouldBlock()) 0 else error.WriteFailed;
    return @intCast(n);
}

pub fn writeAll(fd: c_int, bytes: []const u8) !void {
    var rest = bytes;
    while (rest.len > 0) {
        const n = c.write(fd, rest.ptr, rest.len);
        if (n < 0) {
            if (errno() == c.EINTR) continue;
            return error.WriteFailed;
        }
        rest = rest[@intCast(n)..];
    }
}

pub fn writeFile(path: [:0]const u8, data: []const u8, mode: c_uint) !void {
    const fd = c.open(path.ptr, c.O_WRONLY | c.O_CREAT | c.O_TRUNC | c.O_CLOEXEC, mode);
    if (fd < 0) return error.OpenFailed;
    defer _ = c.close(fd);
    try writeAll(fd, data);
}

pub fn mkdirs(path: []const u8, mode: c_uint) void {
    var buf: [4096]u8 = undefined;
    if (path.len >= buf.len) return;
    var i: usize = 1;
    while (i <= path.len) : (i += 1) {
        if (i == path.len or path[i] == '/') {
            @memcpy(buf[0..i], path[0..i]);
            buf[i] = 0;
            _ = c.mkdir(&buf, mode);
        }
    }
}

pub fn randomHex(comptime n: usize) [n * 2]u8 {
    var bytes: [n]u8 = undefined;
    _ = c.getrandom(&bytes, n, 0);
    return std.fmt.bytesToHex(bytes, .lower);
}

pub fn timingSafeEql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var diff: u8 = 0;
    for (a, b) |x, y| diff |= x ^ y;
    return diff == 0;
}
