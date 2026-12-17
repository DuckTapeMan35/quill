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
    switch (command.?) {
        .parse => return parse(init, alloc, path),
        .check => return check(init, alloc, path),
        .build => return build(init, alloc, path),
    }
}

// The one file's syntax tree, without what it imports
fn parse(init: std.process.Init, alloc: std.mem.Allocator, path: []const u8) !void {
    const src = try Io.Dir.cwd().readFileAlloc(init.io, path, alloc, .limited(16 * 1024 * 1024));
    const tree = try quill.parse.parse(src);
    defer tree.destroy();
    if (quill.parse.syntax_error(tree)) |e| {
        std.debug.print("{s}:{f}\n", .{ path, e });
        return error.Reported;
    }
    var stdout_buf: [4096]u8 = undefined;
    var stdout_writer = Io.File.stdout().writer(init.io, &stdout_buf);
    const out = &stdout_writer.interface;
    try out.print("{s}\n", .{try tree.rootNode().toSexp(alloc)});
    try out.flush();
}

// Installed, quill is `bin/quill`, the standard library `lib/std` and the C headers `lib/include`, under
// the same prefix
fn tools(init: std.process.Init, alloc: std.mem.Allocator) !quill.modules.Tools {
    const bin = try std.process.executableDirPathAlloc(init.io, alloc);
    return .{
        .std_dir = try std.fs.path.resolve(alloc, &.{ bin, "..", "lib", "std" }),
        .c_headers_dir = try std.fs.path.resolve(alloc, &.{ bin, "..", "lib", "include" }),
    };
}

fn check(init: std.process.Init, alloc: std.mem.Allocator, path: []const u8) !void {
    const ms = switch (try quill.modules.load(alloc, init.io, path, try tools(init, alloc))) {
        .modules => |ms| ms,
        .rejected => |problems| {
            for (problems) |p| std.debug.print("{s}\n", .{p});
            return error.Reported;
        },
    };
    defer ms.deinit();
    const program = try quill.lower.lower(alloc, &ms);
    for (program.diagnostics) |d| std.debug.print("{f}\n", .{d});
    // Checking what was only partly lowered gives misleading errors
    if (program.diagnostics.len > 0) return error.Reported;
    const found = try quill.checker.check_program(alloc, program.structs, program.machines, program.fns);
    for (found) |d| std.debug.print("{f}\n\n", .{d});
    if (found.len > 0) return error.Reported;
}

// `quill build hello.qu` makes `hello`
fn build(init: std.process.Init, alloc: std.mem.Allocator, path: []const u8) !void {
    const out = if (std.mem.endsWith(u8, path, ".qu")) path[0 .. path.len - 3] else try std.fmt.allocPrint(
        alloc,
        "{s}.out",
        .{path},
    );
    switch (try quill.compile.compile(alloc, init.io, try tools(init, alloc), path, out, .{})) {
        .built => {},
        .rejected => |found| {
            for (found) |d| std.debug.print("{s}\n", .{d});
            return error.Reported;
        },
        .backend_failed => |message| {
            std.debug.print("{s}: the generated code didn't compile, which is a bug in quill:\n{s}", .{ path, message });
            return error.Reported;
        },
        .link_failed => |message| {
            std.debug.print("{s}: couldn't be linked into `{s}`:\n{s}", .{ path, out, message });
            return error.Reported;
        },
    }
}

pub fn main(init: std.process.Init) !void {
    main_impl(init) catch |err| {
        if (err != error.Reported) std.debug.print("error: {t}\n", .{err});
        std.process.exit(1);
    };
}
