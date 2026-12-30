const std = @import("std");
const Io = std.Io;
const quill = @import("quill");

const usage =
    \\usage: quill <command> <file> [--mode debug|safe|fast] [-o file] [-I dir] [-L dir] [-l library]
    \\             [--package [into:]name=file]
    \\       quill build [goal] [--mode debug|safe|fast] [-Dname=value]
    \\       quill fmt [--check] <file>...
    \\
    \\  parse  print the syntax tree
    \\  check  check the program's effects
    \\  fmt    lay the files out as the standard library is, or with `--check`, say which aren't
    \\  build  compile the program to an executable beside it. Without a file, run a goal of the build
    \\         that `build.qu` describes, or without a goal, all of it that can be undone.
    \\
    \\  --mode debug  not optimized, and panics when an integer overflows: what's built if none is given
    \\         safe   optimized, and still panics
    \\         fast   optimized, and integers that overflow wrap
    \\  --inputs      list the files the program is made from in this file, when it has no warnings
    \\  --package     have `@import("name")` be the package whose root is this file, in the program or in
    \\                the package `into`
    \\  -o            where to put the executable
    \\  -D            give the build an option, which `build.qu` asks for
    \\  -I            look for `@cInclude`d headers in this directory too
    \\  -L            look for libraries in this directory, when linking and when the program runs
    \\  -l            link this C library: `-l raylib` is `libraylib`
    \\
;

// What's given beside the command and the file
const Flags = struct {
    include_dirs: std.ArrayList([]const u8) = .empty,
    library_dirs: std.ArrayList([]const u8) = .empty,
    libraries: std.ArrayList([]const u8) = .empty,
    mode: quill.compile.Mode = .debug,
    out: ?[]const u8 = null,
    inputs: ?[]const u8 = null,
    packages: std.ArrayList(quill.modules.Given) = .empty,
    options: std.ArrayList([]const u8) = .empty, // each as it's given: `-Dname=value`
};

const Command = enum { parse, check, build };

fn main_impl(init: std.process.Init) !void {
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const args = try init.minimal.args.toSlice(alloc);
    if (args.len >= 3 and std.mem.eql(u8, args[1], "fmt")) return format(init, alloc, args[2..]);
    const command = if (args.len >= 2) std.meta.stringToEnum(Command, args[1]) else null;
    var path: ?[]const u8 = null;
    var flags: Flags = .{};
    var i: usize = 2;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--mode")) {
            i += 1;
            if (i == args.len) break;
            flags.mode = std.meta.stringToEnum(quill.compile.Mode, args[i]) orelse break;
            continue;
        }
        if (std.mem.eql(u8, arg, "-o")) {
            i += 1;
            if (i == args.len) break;
            flags.out = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "--inputs")) {
            i += 1;
            if (i == args.len) break;
            flags.inputs = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "--package")) {
            i += 1;
            if (i == args.len) break;
            const whose, const root = std.mem.cutScalar(u8, args[i], '=') orelse break;
            const into, const name = std.mem.cutScalar(u8, whose, ':') orelse .{ "", whose };
            try flags.packages.append(alloc, .{ .into = into, .name = name, .root = root });
            continue;
        }
        if (std.mem.startsWith(u8, arg, "-D")) {
            try flags.options.append(alloc, arg);
            continue;
        }
        const list = if (std.mem.startsWith(u8, arg, "-I"))
            &flags.include_dirs
        else if (std.mem.startsWith(u8, arg, "-L"))
            &flags.library_dirs
        else if (std.mem.startsWith(u8, arg, "-l"))
            &flags.libraries
        else {
            // Only one file is built
            if (path != null) break;
            path = arg;
            continue;
        };
        // `-Idir` or `-I dir`
        if (arg.len > 2) {
            try list.append(alloc, arg[2..]);
        } else if (i + 1 < args.len) {
            i += 1;
            try list.append(alloc, args[i]);
        } else break;
    } else if (command == .build and (path == null or !std.mem.endsWith(u8, path.?, ".qu"))) {
        // A build says itself which packages its programs use
        if (flags.packages.items.len == 0) return build_goal(init, alloc, path orelse "", flags);
    } else if (command != null and path != null and flags.options.items.len == 0) switch (command.?) {
        .parse => return parse(init, alloc, path.?),
        .check => return check(init, alloc, path.?, flags),
        .build => return build(init, alloc, path.?, flags),
    };
    std.debug.print("{s}", .{usage});
    return error.InvalidArgs;
}

// Each file is rewritten in place, unless only checked
fn format(init: std.process.Init, alloc: std.mem.Allocator, args: []const []const u8) !void {
    const checking = std.mem.eql(u8, args[0], "--check");
    const paths = if (checking) args[1..] else args;
    var unformatted = false;
    for (paths) |path| {
        const src = try Io.Dir.cwd().readFileAlloc(init.io, path, alloc, .limited(16 * 1024 * 1024));
        const formatted = try quill.format.format(alloc, src) orelse {
            std.debug.print("{s}: doesn't parse, so it isn't formatted\n", .{path});
            unformatted = true;
            continue;
        };
        if (std.mem.eql(u8, src, formatted)) continue;
        if (checking) {
            std.debug.print("{s}\n", .{path});
            unformatted = true;
        } else try Io.Dir.cwd().writeFile(init.io, .{ .sub_path = path, .data = formatted });
    }
    if (unformatted) return error.Reported;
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

fn tools(init: std.process.Init, alloc: std.mem.Allocator, flags: Flags) !quill.modules.Tools {
    const bin = try std.process.executableDirPathAlloc(init.io, alloc);
    return .{
        .std_dir = try std.fs.path.resolve(alloc, &.{ bin, "..", "lib", "std" }),
        .c_headers_dir = try std.fs.path.resolve(alloc, &.{ bin, "..", "lib", "include" }),
        .include_dirs = flags.include_dirs.items,
        .packages = flags.packages.items,
    };
}

fn check(init: std.process.Init, alloc: std.mem.Allocator, path: []const u8, flags: Flags) !void {
    const ms = switch (try quill.modules.load(
        alloc,
        init.io,
        path,
        try tools(init, alloc, flags),
    )) {
        .modules => |ms| ms,
        .rejected => |problems| {
            for (problems) |p| std.debug.print("{s}\n", .{p});
            return error.Reported;
        },
    };
    defer ms.deinit();
    const program = try quill.lower.lower(alloc, &ms);
    for (program.warnings) |d| std.debug.print("{f}\n", .{d});
    for (program.diagnostics) |d| std.debug.print("{f}\n", .{d});
    // Checking what was only partly lowered gives misleading errors
    if (program.diagnostics.len > 0) return error.Reported;
    const found = try quill.checker.check_program(alloc, program.structs, program.machines, program.fns);
    for (found) |d| std.debug.print("{f}\n\n", .{d});
    if (found.len > 0) return error.Reported;
}

fn build(init: std.process.Init, alloc: std.mem.Allocator, path: []const u8, flags: Flags) !void {
    return compile(init, alloc, path, flags.out orelse path[0 .. path.len - 3], flags, false);
}

// Compiles the program `build.qu` describes, unless it's made from the same files as last time, and has it
// run `goal`, with this compiler for its nodes. The mode is theirs: what describes the build does little
// enough itself.
fn build_goal(init: std.process.Init, alloc: std.mem.Allocator, goal: []const u8, flags: Flags) !void {
    switch (try quill.manifest.read(alloc, init.io, ".")) {
        .dependencies => {},
        .rejected => |problems| {
            for (problems) |p| std.debug.print("{s}\n", .{p});
            return error.Reported;
        },
    }
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(init.io, ".quill-cache");
    const program = ".quill-cache/build";
    const inputs = program ++ ".inputs";
    const kept = program ++ ".key";
    const compiler = try std.process.executablePathAlloc(init.io, alloc);
    const last = cwd.readFileAlloc(init.io, kept, alloc, .limited(1024)) catch "";
    const now = try build_key(init.io, alloc, compiler, flags, inputs, null) orelse "none";
    const there = if (cwd.access(init.io, program, .{})) true else |_| false;
    if (!there or !std.mem.eql(u8, last, now)) {
        // Not kept until it's compiled, and not at all when it has warnings, which list no inputs
        for ([_][]const u8{ kept, inputs }) |path| cwd.deleteFile(init.io, path) catch |err| {
            if (err != error.FileNotFound) return err;
        };
        var describing = flags;
        describing.mode = .debug;
        describing.inputs = inputs;
        const began = Io.Clock.real.now(init.io);
        try compile(init, alloc, "build.qu", program, describing, true);
        if (try build_key(init.io, alloc, compiler, flags, inputs, began)) |key| {
            try cwd.writeFile(init.io, .{ .sub_path = kept, .data = key });
        }
    }
    const args = try std.mem.concat(alloc, []const u8, &.{
        &.{ program, goal, compiler, @tagName(flags.mode) },
        flags.options.items,
    });
    var child = try std.process.spawn(init.io, .{ .argv = args });
    const term = try child.wait(init.io);
    if (!term.success()) return error.Reported;
}

// What the build's program is made from: the compiler, what it's told, and what's in the files listed in
// `inputs`. Null when they can't be read, or one changed after `began`, so may not be what was compiled.
fn build_key(io: Io, alloc: std.mem.Allocator, compiler: []const u8, flags: Flags, inputs: []const u8, began: ?Io.Timestamp) !?[]const u8 {
    const cwd = Io.Dir.cwd();
    const list = cwd.readFileAlloc(io, inputs, alloc, .limited(16 * 1024 * 1024)) catch return null;
    var h: std.crypto.hash.Blake3 = .init(.{});
    const built = try cwd.statFile(io, compiler, .{});
    h.update(try std.fmt.allocPrint(alloc, "{s}\x00{d}\x00{d}\x00", .{ compiler, built.size, built.mtime.nanoseconds }));
    for ([_][]const []const u8{ flags.include_dirs.items, flags.library_dirs.items, flags.libraries.items }) |given| {
        for (given) |text| h.update(try std.fmt.allocPrint(alloc, "{s}\x00", .{text}));
        h.update("\x00");
    }
    h.update(list);
    var paths = std.mem.tokenizeScalar(u8, list, '\n');
    while (paths.next()) |path| {
        const src = cwd.readFileAlloc(io, path, alloc, .limited(1024 * 1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => {
                h.update("missing");
                continue;
            },
            else => return null,
        };
        h.update(try std.fmt.allocPrint(alloc, "{d}\x00", .{src.len}));
        h.update(src);
        // Files are dated by a clock that's a few milliseconds behind
        const changed = cwd.statFile(io, path, .{}) catch return null;
        if (began) |b| if (changed.mtime.nanoseconds >= b.nanoseconds - 20 * std.time.ns_per_ms) return null;
    }
    var digest: [32]u8 = undefined;
    h.final(&digest);
    return try alloc.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
}

fn compile(init: std.process.Init, alloc: std.mem.Allocator, path: []const u8, out: []const u8, flags: Flags, describes: bool) !void {
    const libraries: quill.compile.Libraries = .{ .dirs = flags.library_dirs.items, .names = flags.libraries.items };
    switch (try quill.compile.compile(
        alloc,
        init.io,
        try tools(init, alloc, flags),
        path,
        out,
        .{
            .mode = flags.mode,
            .libraries = libraries,
            .inputs = flags.inputs,
            .describes = describes,
        },
    )) {
        .built => |warnings| for (warnings) |w| std.debug.print("{s}\n", .{w}),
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
