const std = @import("std");
const quill = @import("quill");
const config = @import("config");

const io = std.testing.io;

fn expected_exit(src: []const u8) ?u8 {
    const prefix = "// exit: ";
    if (!std.mem.startsWith(u8, src, prefix)) return null;
    const line_end = std.mem.indexOfScalar(u8, src, '\n') orelse src.len;
    return std.fmt.parseInt(u8, std.mem.trim(u8, src[prefix.len..line_end], " \r"), 10) catch null;
}

test "each run program exits with its code" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const out_dir = ".zig-cache/quill-run";
    try std.Io.Dir.cwd().createDirPath(io, out_dir);
    var dir = try std.Io.Dir.cwd().openDir(io, "tests/run", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var count: usize = 0;
    var failures: usize = 0;
    while (try it.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".qu")) continue;
        count += 1;
        const name = try alloc.dupe(u8, entry.name);
        const src = try dir.readFileAlloc(io, name, alloc, .limited(1 << 24));
        const want = expected_exit(src) orelse {
            std.debug.print("FAIL run/{s}: no `// exit:` line\n", .{name});
            failures += 1;
            continue;
        };
        // Inlining can hide a write to a returned call's frame, so each program also runs unoptimized
        for ([_]bool{ true, false }) |debug| {
            const mode = if (debug) "debug" else "release";
            const exe = try std.fmt.allocPrint(alloc, "{s}/{s}-{s}", .{ out_dir, name[0 .. name.len - 3], mode });
            switch (try quill.compile.compile(
                alloc,
                io,
                config.zig_exe,
                src,
                exe,
                .{ .cache_dir = out_dir, .debug = debug },
            )) {
                .built => {},
                .rejected => |found| {
                    std.debug.print("FAIL run/{s}: rejected\n", .{name});
                    for (found) |m| std.debug.print("    {s}\n", .{m});
                    failures += 1;
                    break;
                },
                .link_failed => |stderr| {
                    std.debug.print("FAIL run/{s}: the IR didn't compile\n{s}\n", .{ name, stderr });
                    failures += 1;
                    break;
                },
            }
            const result = try std.process.run(alloc, io, .{ .argv = &.{exe} });
            const got: ?u8 = switch (result.term) {
                .exited => |code| code,
                else => null,
            };
            if (got != want) {
                std.debug.print("FAIL run/{s} ({s}): exited with {?d}, expected {d}\n{s}", .{ name, mode, got, want, result.stderr });
                failures += 1;
            }
        }
    }
    try std.testing.expect(count > 0);
    try std.testing.expectEqual(0, failures);
}
