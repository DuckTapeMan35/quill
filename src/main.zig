const std = @import("std");
const Io = std.Io;
const quill = @import("quill");

const usage =
    \\usage: quill <command> <file>
    \\
    \\  parse  print the syntax tree
    \\  check  check the program's effects
    \\
;

const Command = enum { parse, check };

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
    }
}

pub fn main(init: std.process.Init) !void {
    main_impl(init) catch |err| {
        if (err != error.Reported) std.debug.print("error: {t}\n", .{err});
        std.process.exit(1);
    };
}
