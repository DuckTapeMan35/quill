const std = @import("std");
const Io = std.Io;
const quill = @import("quill");

const usage =
    \\usage: quill <command> <file>
    \\
    \\  parse  print the syntax tree
    \\  check  check the program's effects
    \\  build  compile the program to an executable beside it
    \\
;

const Command = enum { parse, check, build };

fn main_impl(init: std.process.Init) !void {
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const args = try init.minimal.args.toSlice(alloc);
    const command = if (args.len == 3) std.meta.stringToEnum(Command, args[1]) else null;
    if (command == null) {
        std.debug.print("{s}", .{usage});
        return error.InvalidArgs;
    }
    const path = args[2];
    if (command.? == .build) return build(init, alloc, path);
    const src = try Io.Dir.cwd().readFileAlloc(init.io, path, alloc, .limited(16 * 1024 * 1024));

    const tree = try quill.parse.parse(src);
    defer tree.destroy();
    if (quill.parse.syntax_error(tree)) |e| {
        std.debug.print("{s}:{f}\n", .{ path, e });
        return error.Reported;
    }

    switch (command.?) {
        .parse => {
            var stdout_buf: [4096]u8 = undefined;
            var stdout_writer = Io.File.stdout().writer(init.io, &stdout_buf);
            const out = &stdout_writer.interface;
            try out.print("{s}\n", .{try tree.rootNode().toSexp(alloc)});
            try out.flush();
        },
        .check => {
            const program = try quill.lower.lower(alloc, src, tree.rootNode());
            for (program.diagnostics) |d| std.debug.print("{s}:{f}\n", .{ path, d });
            // Checking what was only partly lowered gives misleading errors
            if (program.diagnostics.len > 0) return error.Reported;
            const found = try quill.checker.check_program(alloc, program.structs, program.fns);
            for (found) |d| std.debug.print("{f}\n\n", .{d});
            if (found.len > 0) return error.Reported;
        },
        .build => unreachable,
    }
}

fn build(init: std.process.Init, alloc: std.mem.Allocator, path: []const u8) !void {
    const src = try Io.Dir.cwd().readFileAlloc(init.io, path, alloc, .limited(16 * 1024 * 1024));
    const out = if (std.mem.endsWith(u8, path, ".qu")) path[0 .. path.len - 3] else try std.fmt.allocPrint(
        alloc,
        "{s}.out",
        .{path},
    );
    switch (try quill.compile.compile(
        alloc,
        init.io,
        "zig",
        src,
        out,
        .{ .cache_dir = try cache_dir(init, alloc) },
    )) {
        .built => {},
        .rejected => |found| {
            for (found) |d| std.debug.print("{s}:{s}\n", .{ path, d });
            return error.Reported;
        },
        .link_failed => |stderr| {
            std.debug.print("{s}: the generated code didn't compile, which is a bug in quill:\n{s}", .{ path, stderr });
            return error.Reported;
        },
    }
}

fn cache_dir(init: std.process.Init, alloc: std.mem.Allocator) ![]const u8 {
    if (init.environ_map.get("XDG_CACHE_HOME")) |dir| return std.fmt.allocPrint(alloc, "{s}/quill", .{dir});
    if (init.environ_map.get("HOME")) |home| return std.fmt.allocPrint(alloc, "{s}/.cache/quill", .{home});
    return ".quill-cache";
}

pub fn main(init: std.process.Init) !void {
    main_impl(init) catch |err| {
        if (err != error.Reported) std.debug.print("error: {t}\n", .{err});
        std.process.exit(1);
    };
}
