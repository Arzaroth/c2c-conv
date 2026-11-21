const std = @import("std");
const embedded = @import("web").files;

pub fn find(path: []const u8) ?[]const u8 {
    const want = if (path.len == 0) "index.html" else path;
    for (embedded) |f| if (std.mem.eql(u8, f[0], want)) return f[1];
    return null;
}

pub fn contentType(path: []const u8) []const u8 {
    const ext = std.fs.path.extension(path);
    if (std.mem.eql(u8, ext, ".js")) return "text/javascript; charset=utf-8";
    if (std.mem.eql(u8, ext, ".css")) return "text/css; charset=utf-8";
    if (std.mem.eql(u8, ext, ".svg")) return "image/svg+xml";
    if (ext.len == 0 or std.mem.eql(u8, ext, ".html")) return "text/html; charset=utf-8";
    return "application/octet-stream";
}

pub fn empty() bool {
    return embedded.len == 0;
}
