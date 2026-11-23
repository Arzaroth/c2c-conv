const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const c = b.addTranslateC(.{
        .root_source_file = b.path("src/c.h"),
        .target = target,
        .optimize = optimize,
    });

    const sqlite = b.dependency("sqlite", .{});
    c.addIncludePath(sqlite.path(""));

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.addImport("c", c.createModule());
    // The ledger's SQLite, compiled in (decision 0019): no threads, no
    // extension loading, double-quoted strings are identifiers only.
    mod.addCSourceFile(.{ .file = sqlite.path("sqlite3.c"), .flags = &.{
        "-DSQLITE_THREADSAFE=0",
        "-DSQLITE_OMIT_LOAD_EXTENSION",
        "-DSQLITE_DQS=0",
        "-DSQLITE_DEFAULT_MEMSTATUS=0",
        "-DSQLITE_OMIT_DEPRECATED",
        "-DSQLITE_OMIT_SHARED_CACHE",
    } });
    mod.addIncludePath(sqlite.path(""));
    if (b.lazyDependency("ghostty", .{})) |dep| {
        mod.addImport("ghostty-vt", dep.module("ghostty-vt"));
    }

    const options = b.addOptions();
    options.addOption([]const u8, "version", packageVersion(b));
    mod.addOptions("build_options", options);
    mod.addImport("web", webModule(b, b.option([]const u8, "web", "The built client to embed, relative to zig/") orelse "../dist/web"));

    const exe = b.addExecutable(.{ .name = "c2c", .root_module = mod });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.step.dependOn(b.getInstallStep());
    run.addPassthruArgs();
    b.step("run", "Run the pane spike").dependOn(&run.step);

    const tests = b.addTest(.{ .root_module = mod });
    b.step("test", "Run the unit tests").dependOn(&b.addRunArtifact(tests).step);
}

// The client vite built, embedded file by file. vite hashes the asset names,
// so the table is generated from whatever the directory holds at build time;
// a missing directory embeds nothing and the server says how to build it.
fn webModule(b: *std.Build, dir: []const u8) *std.Build.Module {
    const io = b.graph.io;
    const files = b.addWriteFiles();
    var index: std.ArrayList(u8) = .empty;
    index.appendSlice(b.allocator, "pub const files = [_]struct { []const u8, []const u8 }{\n") catch @panic("OOM");
    // The nearest directory that exists: declaring a missing one fails the
    // configure step, and creating dist/ later has to be noticed.
    var watch: []const u8 = std.fs.path.dirname(dir) orelse ".";
    while (true) {
        if (b.root.openDir(io, watch, .{})) |d| {
            d.close(io);
            break;
        } else |_| watch = std.fs.path.dirname(watch) orelse ".";
        if (std.mem.eql(u8, watch, ".")) break;
    }
    b.dependOnDirectoryContents(b.path(watch));
    if (b.root.openDir(io, dir, .{ .iterate = true })) |root| {
        b.dependOnDirectoryContents(b.path(dir));
        var walker = root.walk(b.allocator) catch @panic("OOM");
        defer walker.deinit();
        while (walker.next(io) catch null) |entry| {
            if (entry.kind == .directory) b.dependOnDirectoryContents(b.path(b.pathJoin(&.{ dir, entry.path })));
            if (entry.kind != .file) continue;
            const rel = b.dupe(entry.path);
            _ = files.addCopyFile(b.path(b.pathJoin(&.{ dir, rel })), b.pathJoin(&.{ "files", rel }));
            index.print(b.allocator, "    .{{ \"{s}\", @embedFile(\"files/{s}\") }},\n", .{ rel, rel }) catch @panic("OOM");
        }
    } else |_| {}
    index.appendSlice(b.allocator, "};\n") catch @panic("OOM");
    return b.createModule(.{ .root_source_file = files.add("web.zig", index.items) });
}

// One version for the whole checkout: package.json's, which the release
// process bumps.
fn packageVersion(b: *std.Build) []const u8 {
    const io = b.graph.io;
    b.dependOnFileContents(b.path("../package.json"));
    const dir = b.root.openDir(io, "..", .{}) catch return "0.0.0";
    defer dir.close(io);
    const raw = dir.readFileAlloc(io, "package.json", b.allocator, .limited(1 << 20)) catch return "0.0.0";
    const parsed = std.json.parseFromSliceLeaky(struct { version: []const u8 }, b.allocator, raw, .{ .ignore_unknown_fields = true }) catch return "0.0.0";
    return parsed.version;
}
