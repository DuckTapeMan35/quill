const std = @import("std");
const quill = @import("quill");
const config = @import("config");

const io = std.testing.io;

// The repository's own standard library, and the C in `tests/run/c`
const tools: quill.modules.Tools = .{
    .std_dir = "lib/std",
    .c_headers_dir = std.fs.path.dirname(config.stddef_h).?,
    .include_dirs = &.{std.fs.path.dirname(config.abi_h).?},
};
const libraries: quill.compile.Libraries = .{ .dirs = &.{std.fs.path.dirname(config.abi_lib).?}, .names = &.{"abi"} };

// A program that hangs fails, rather than stopping the whole run
const seconds_allowed = 10;

// The first line: `// exit: N`, or `// panic: message`
const Expected = union(enum) {
    exit: u8,
    panic: []const u8,

    fn of(src: []const u8) ?Expected {
        const line = src[0 .. std.mem.indexOfScalar(u8, src, '\n') orelse src.len];
        if (std.mem.startsWith(u8, line, "// exit: ")) {
            return .{ .exit = std.fmt.parseInt(u8, std.mem.trim(u8, line["// exit: ".len..], " \r"), 10) catch return null };
        }
        if (std.mem.startsWith(u8, line, "// panic: ")) return .{
            .panic = std.mem.trim(u8, line["// panic: ".len..], " \r"),
        };
        return null;
    }

    pub fn format(e: Expected, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (e) {
            .exit => |code| try w.print("exit {d}", .{code}),
            .panic => |message| try w.print("a panic with \"{s}\"", .{message}),
        }
    }

    fn met(e: Expected, result: std.process.RunResult) bool {
        return switch (e) {
            .exit => |code| result.term == .exited and result.term.exited == code,
            .panic => |message| result.term != .exited and std.mem.indexOf(u8, result.stderr, message) != null,
        };
    }
};

// The second line may be `// stdout: text`, with `\n` for a newline: what the program must print
fn stdout_of(alloc: std.mem.Allocator, src: []const u8) !?[]const u8 {
    var lines = std.mem.splitScalar(u8, src, '\n');
    _ = lines.next();
    const line = std.mem.trimEnd(u8, lines.next() orelse return null, "\r");
    if (!std.mem.startsWith(u8, line, "// stdout: ")) return null;
    return try std.mem.replaceOwned(u8, alloc, line["// stdout: ".len..], "\\n", "\n");
}

// `// modes: debug, safe` on one of the first lines: the modes to run it in, instead of `debug` and `fast`
fn runs_in(src: []const u8, mode: quill.compile.Mode) bool {
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "//")) break;
        if (!std.mem.startsWith(u8, line, "// modes: ")) continue;
        return std.mem.find(u8, line, @tagName(mode)) != null;
    }
    return mode != .safe;
}

test "each run program exits as its first line says" {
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
        const expected = Expected.of(src) orelse {
            std.debug.print("FAIL run/{s}: no `// exit:` or `// panic:` line\n", .{name});
            failures += 1;
            continue;
        };
        const printed = try stdout_of(alloc, src);
        // Inlining can hide a write to a returned call's frame, so each program also runs unoptimized
        for (std.enums.values(quill.compile.Mode)) |mode| {
            if (!runs_in(src, mode)) continue;
            const exe = try std.fmt.allocPrint(alloc, "{s}/{s}-{t}", .{ out_dir, name[0 .. name.len - 3], mode });
            const path = try std.fmt.allocPrint(alloc, "tests/run/{s}", .{name});
            switch (try quill.compile.compile(
                alloc,
                io,
                tools,
                path,
                exe,
                .{ .mode = mode, .libraries = libraries },
            )) {
                .built => {},
                .rejected => |found| {
                    std.debug.print("FAIL run/{s}: rejected\n", .{name});
                    for (found) |m| std.debug.print("    {s}\n", .{m});
                    failures += 1;
                    break;
                },
                .backend_failed => |message| {
                    std.debug.print("FAIL run/{s}: the IR didn't compile\n{s}\n", .{ name, message });
                    failures += 1;
                    break;
                },
                .link_failed => |message| {
                    std.debug.print("FAIL run/{s}: didn't link\n{s}\n", .{ name, message });
                    failures += 1;
                    break;
                },
            }
            const allowed: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(seconds_allowed), .clock = .awake } };
            const result = std.process.run(
                alloc,
                io,
                .{ .argv = &.{exe}, .timeout = allowed.toDeadline(io) },
            ) catch |err| switch (err) {
                error.Timeout => {
                    std.debug.print("FAIL run/{s} ({t}): still running after {d} seconds\n", .{ name, mode, seconds_allowed });
                    failures += 1;
                    continue;
                },
                else => |e| return e,
            };
            if (!expected.met(result)) {
                std.debug.print("FAIL run/{s} ({t}): ended with {any}, expected {f}\n{s}", .{ name, mode, result.term, expected, result.stderr });
                failures += 1;
            }
            if (printed) |want| if (!std.mem.eql(u8, want, result.stdout)) {
                std.debug.print("FAIL run/{s} ({t}): printed \"{s}\", expected \"{s}\"\n", .{ name, mode, result.stdout, want });
                failures += 1;
            };
        }
    }
    try std.testing.expect(count > 0);
    try std.testing.expectEqual(0, failures);
}

test "a program that can't be linked says what LLD said" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // The executable's name is taken by a directory
    const out = ".zig-cache/quill-run/taken";
    try std.Io.Dir.cwd().createDirPath(io, out);
    switch (try quill.compile.compile(alloc, io, tools, "tests/run/arrays.qu", out, .{})) {
        .link_failed => |message| try std.testing.expect(std.mem.indexOf(u8, message, "cannot open output file") != null),
        else => |result| {
            std.debug.print("expected the link to fail, got {t}\n", .{result});
            return error.TestUnexpectedResult;
        },
    }
}

test "a program is linked as a position-independent executable, with a table to unwind by" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const out = ".zig-cache/quill-run/linked";
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/quill-run");
    try std.testing.expectEqual(.built, std.meta.activeTag(try quill.compile.compile(alloc, io, tools, "tests/run/arrays.qu", out, .{})));
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, out, alloc, .limited(1 << 24));
    var reader: std.Io.Reader = .fixed(bytes);
    const header = try std.elf.Header.read(&reader);
    try std.testing.expectEqual(std.elf.ET.DYN, header.type);
    var headers = header.iterateProgramHeadersBuffer(bytes);
    const unwinding = while (try headers.next()) |h| {
        if (h.type == std.elf.PT.GNU_EH_FRAME) break true;
    } else false;
    try std.testing.expect(unwinding);
}
