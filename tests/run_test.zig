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

// One of the first lines may be `// stdout: text`, with `\n` for a newline: what the program must print.
// `// stderr: text` is the same for its errors.
fn printed_to(alloc: std.mem.Allocator, src: []const u8, comptime where: []const u8) !?[]const u8 {
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |whole| {
        const line = std.mem.trimEnd(u8, whole, "\r");
        if (!std.mem.startsWith(u8, line, "//")) return null;
        if (std.mem.startsWith(u8, line, "// " ++ where ++ ": ")) {
            return try std.mem.replaceOwned(u8, alloc, line["// ".len + where.len + ": ".len ..], "\\n", "\n");
        }
    }
    return null;
}

// `// modes: debug, safe` on one of the first lines: the modes to run it in, instead of `debug` and `fast`
fn runs_in(src: []const u8, mode: quill.compile.Mode) bool {
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "//")) break;
        if (!std.mem.startsWith(u8, line, "// modes: ")) continue;
        return std.mem.find(u8, line, @tagName(mode)) != null;
    }
    return mode == .debug or mode == .fast;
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
        const printed = try printed_to(alloc, src, "stdout");
        const said = try printed_to(alloc, src, "stderr");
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
                    for (found) |d| std.debug.print("{f}\n", .{d});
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
            if (said) |want| if (!std.mem.eql(u8, want, result.stderr)) {
                std.debug.print("FAIL run/{s} ({t}): said \"{s}\", expected \"{s}\"\n", .{ name, mode, result.stderr, want });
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

// LLVM drops debug information that's wrong, rather than refuse it
test "a program has the lines it's from, unless it's `release` or `fast`" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const out = ".zig-cache/quill-run/lines";
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/quill-run");
    for (std.enums.values(quill.compile.Mode)) |mode| {
        for ([_][]const u8{ "arrays", "future_given" }) |name| {
            const path = try std.fmt.allocPrint(alloc, "tests/run/{s}.qu", .{name});
            const result = try quill.compile.compile(alloc, io, tools, path, out, .{ .mode = mode });
            try std.testing.expectEqual(.built, std.meta.activeTag(result));
            const bytes = try std.Io.Dir.cwd().readFileAlloc(io, out, alloc, .limited(1 << 24));
            try std.testing.expectEqual(mode.has_lines(), std.mem.indexOf(u8, bytes, ".debug_line\x00") != null);
            try std.testing.expectEqual(mode != .release, std.mem.indexOf(u8, bytes, ".symtab\x00") != null);
        }
    }
}

test "a `build.qu` becomes a program that runs the goal it's given" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const dir = ".zig-cache/quill-run/project";
    try std.Io.Dir.cwd().createDirPath(io, dir);
    switch (try quill.compile.compile(alloc, io, tools, "tests/build/build.qu", dir ++ "/build", .{ .describes = true })) {
        .built => {},
        else => |result| {
            std.debug.print("expected it to be built, got {any}\n", .{result});
            return error.TestUnexpectedResult;
        },
    }
    const ran = [_]struct { goal: []const u8, stdout: []const u8, stderr: []const u8 = "", code: u8 = 0 }{
        .{ .goal = "", .stdout = "hello, everyone" },
        .{ .goal = "quill", .stdout = "hello, quill" },
        .{
            .goal = "other",
            .stdout = "",
            .stderr = "error: the build has no goal `other`: it has `default`, `count`, `quill`, `program`, `broken`, `c`, `game`, `studio`, `overflows`\n",
            .code = 1,
        },
    };
    for (ran) |r| {
        const result = try std.process.run(alloc, io, .{ .argv = &.{ "./build", r.goal }, .cwd = .{ .path = dir } });
        try std.testing.expectEqualStrings(r.stderr, result.stderr);
        try std.testing.expectEqualStrings(r.stdout, result.stdout);
        try std.testing.expectEqual(r.code, result.term.exited);
    }
}

test "a `build.qu` that isn't one is refused" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const refused = [_][2][]const u8{
        .{ "does_io", "so it can't do `io`" },
        .{ "takes_nothing", "needs a `pub fn build(b: &mut std.Build) -> void`" },
        .{ "no_build", "needs a `pub fn build(b: &mut std.Build) -> void`" },
        .{ "missing", "can't be read" },
    };
    for (refused) |r| {
        const path = try std.fmt.allocPrint(alloc, "tests/build/{s}.qu", .{r[0]});
        const result = try quill.compile.compile(alloc, io, tools, path, ".zig-cache/quill-run/refused", .{ .describes = true });
        const said = for (result.rejected) |d| {
            if (std.mem.indexOf(u8, d.message, r[1]) != null) break true;
        } else false;
        try std.testing.expect(said);
    }
}

test "a node compiles a program, or fails with what the compiler said" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const dir = ".zig-cache/quill-run/compiles";
    const cwd: std.process.Child.Cwd = .{ .path = dir };
    const compiler = "../../../zig-out/bin/quill";
    try std.Io.Dir.cwd().createDirPath(io, dir);
    const built = try quill.compile.compile(alloc, io, tools, "tests/build/build.qu", dir ++ "/build", .{ .describes = true });
    try std.testing.expectEqual(.built, std.meta.activeTag(built));

    const compiled = try std.process.run(alloc, io, .{ .argv = &.{ "./build", "program", compiler }, .cwd = cwd });
    try std.testing.expectEqualStrings("", compiled.stderr);
    try std.testing.expectEqual(0, compiled.term.exited);
    const ran = try std.process.run(alloc, io, .{ .argv = &.{"quill-out/bin/hello"}, .cwd = cwd });
    try std.testing.expectEqualStrings("hello, world\n", ran.stdout);

    // `hello` is compiled again here, and stays as it was
    const failed = try std.process.run(alloc, io, .{ .argv = &.{ "./build", "broken", compiler }, .cwd = cwd });
    try std.testing.expectEqual(1, failed.term.exited);
    try std.testing.expect(std.mem.indexOf(u8, failed.stderr, "divides by zero") != null);
    try std.testing.expect(std.mem.indexOf(u8, failed.stderr, "failed: CompileFailed") != null);
    try std.Io.Dir.cwd().access(io, dir ++ "/quill-out/bin/hello", .{});
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, dir ++ "/quill-out/bin/broken", .{}));
}

test "a program is compiled in the build's mode, with the C libraries it's linked with" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const dir = ".zig-cache/quill-run/options";
    const cwd: std.process.Child.Cwd = .{ .path = dir };
    const compiler = "../../../zig-out/bin/quill";
    const here = std.Io.Dir.cwd();
    try here.createDirPath(io, dir ++ "/lib");
    try here.copyFile(config.abi_lib, here, dir ++ "/lib/libabi.a", io, .{});
    const built = try quill.compile.compile(alloc, io, tools, "tests/build/build.qu", dir ++ "/build", .{ .describes = true });
    try std.testing.expectEqual(.built, std.meta.activeTag(built));

    const linked = try std.process.run(alloc, io, .{ .argv = &.{ "./build", "c", compiler }, .cwd = cwd });
    try std.testing.expectEqualStrings("", linked.stderr);
    const calls_c = try std.process.run(alloc, io, .{ .argv = &.{"quill-out/bin/calls_c"}, .cwd = cwd });
    try std.testing.expectEqual(20, calls_c.term.exited); // as the first line of `c_abi.qu` says

    // `overflow_in_fast.qu` exits with 127 when integers wrap, and panics when they don't
    for ([_]struct { []const u8, bool }{ .{ "fast", true }, .{ "safe", false } }) |mode| {
        const compiled = try std.process.run(alloc, io, .{ .argv = &.{ "./build", "overflows", compiler, mode[0] }, .cwd = cwd });
        try std.testing.expectEqualStrings("", compiled.stderr);
        const ran = try std.process.run(alloc, io, .{ .argv = &.{"quill-out/bin/overflows"}, .cwd = cwd });
        try std.testing.expectEqual(mode[1], std.meta.eql(ran.term, .{ .exited = 127 }));
    }
}

test "a build asks for options, and refuses what it doesn't ask for" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const dir = ".zig-cache/quill-run/asks";
    try std.Io.Dir.cwd().createDirPath(io, dir);
    const built = try quill.compile.compile(alloc, io, tools, "tests/build/build.qu", dir ++ "/build", .{ .describes = true });
    try std.testing.expectEqual(.built, std.meta.activeTag(built));
    const has = "It has:\n  -Dname  who to greet\n  -Dtwice  greet someone else too\n  -Dto  how far to count\n";
    const ran = [_]struct { goal: []const u8 = "", options: []const []const u8, stdout: []const u8 = "", stderr: []const u8 = "" }{
        .{ .options = &.{"-Dname=duck"}, .stdout = "hello, duck" },
        .{ .options = &.{ "-Dname=a", "-Dname=b=c" }, .stdout = "hello, b=c" },
        .{ .goal = "count", .options = &.{}, .stdout = "012" },
        .{ .goal = "count", .options = &.{"-Dto=0x5"}, .stdout = "01234" },
        .{ .goal = "twice", .options = &.{"-Dtwice"}, .stdout = "hello, someone else" },
        .{ .options = &.{"-Dtwice=false"}, .stdout = "hello, everyone" },
        .{ .options = &.{"-Dto=five"}, .stderr = "error: the option `to` takes a number, but it's given `five`\n" },
        .{ .options = &.{"-Dtwice=maybe"}, .stderr = "error: the option `twice` takes `true` or `false`, but it's given `maybe`\n" },
        .{ .options = &.{"-Dname"}, .stderr = "error: the option `name` takes some text: write `-Dname=...`\n" },
        .{ .options = &.{"-Dnames=x"}, .stderr = "error: the build has no option `names`. " ++ has },
    };
    for (ran) |r| {
        const argv = try std.mem.concat(alloc, []const u8, &.{ &.{ "./build", r.goal, "quill", "debug" }, r.options });
        const result = try std.process.run(alloc, io, .{ .argv = argv, .cwd = .{ .path = dir } });
        try std.testing.expectEqualStrings(r.stderr, result.stderr);
        try std.testing.expectEqualStrings(r.stdout, result.stdout);
        try std.testing.expectEqual(@intFromBool(r.stderr.len > 0), result.term.exited);
    }
}

test "a node that only does the build's files isn't run again for what it was given before" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const path = ".zig-cache/quill-run/cached";
    const cwd = std.Io.Dir.cwd();
    try cwd.deleteTree(io, path);
    try cwd.createDirPath(io, path);
    const built = try quill.compile.compile(alloc, io, tools, "tests/build/cached.qu", path ++ "/build", .{ .describes = true });
    try std.testing.expectEqual(.built, std.meta.activeTag(built));
    const Step = struct { in: []const u8 = "one", goal: []const u8 = "show", to: []const u8 = "-Dto=a/twice", stdout: []const u8 = "" };

    // It's kept though the build failed, and changed here, to see when it's what a build uses
    const kept = path ++ "/.quill-cache/files/b7df68a3461ba630dca5c8f5a0c435c4";
    for ([_]Step{
        .{ .goal = "fail" },
        .{ .stdout = "kept6" },
        .{ .in = "three", .stdout = "threethree10" },
        .{ .stdout = "kept6" },
        .{ .to = "-Dto=b", .stdout = "oneone6" },
    }, 0..) |step, i| {
        try cwd.writeFile(io, .{ .sub_path = path ++ "/in", .data = step.in });
        const argv = [_][]const u8{ "./build", step.goal, "quill", "debug", step.to };
        const result = try std.process.run(alloc, io, .{ .argv = &argv, .cwd = .{ .path = path } });
        try std.testing.expectEqualStrings(step.stdout, result.stdout);
        if (i == 0) {
            try std.testing.expectError(error.FileNotFound, cwd.access(io, path ++ "/quill-out/a/twice", .{}));
            try std.testing.expectEqualStrings("oneone", try cwd.readFileAlloc(io, kept, alloc, .limited(100)));
            try cwd.writeFile(io, .{ .sub_path = kept, .data = "kept" });
        }
    }

    // Without what it wrote, it runs
    try cwd.deleteFile(io, kept);
    const again = try std.process.run(alloc, io, .{ .argv = &.{ "./build", "show" }, .cwd = .{ .path = path } });
    try std.testing.expectEqualStrings("oneone6", again.stdout);
}

test "a program isn't compiled again until a file it's made from changes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const path = ".zig-cache/quill-run/programs";
    const cwd = std.Io.Dir.cwd();
    try cwd.deleteTree(io, path);
    try cwd.createDirPath(io, path ++ "/include");
    const Source = struct { []const u8, []const u8 };
    for ([_]Source{
        .{
            "build.qu",
            \\std = @import("std");
            \\Build = std.Build;
            \\Node = Build.Node;
            \\
            \\pub fn build(b: &mut Build) -> void {
            \\    said: Node(Build.Executable) = b.add(Build.compile, .{ .name = "said", .root = "said.qu" });
            \\    b.include_path(said, "include");
            \\}
            \\
        },
        .{
            "said.qu",
            \\std = @import("std");
            \\words = @import("words.qu");
            \\c = @cImport(@cInclude("outer.h"));
            \\
            \\fn main() -> void: [std.io.stdout, io] {
            \\    std.io.print(words.said());
            \\}
            \\
        },
        .{ "words.qu", "pub fn said() -> static<&[]u8> {\n    return \"one\";\n}\n" },
        .{ "include/outer.h", "#include \"inner.h\"\n" },
        .{ "include/inner.h", "int f(void);\n" },
    }) |s| try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(alloc, &.{ path, s[0] }), .data = s[1] });

    const two = "pub fn said() -> static<&[]u8> {\n    return \"two\";\n}\n";
    const Step = struct { change: ?Source = null, stdout: []const u8, kept: usize };
    for ([_]Step{
        .{ .stdout = "one", .kept = 1 },
        .{ .stdout = "one", .kept = 1 },
        .{ .change = .{ "words.qu", two }, .stdout = "two", .kept = 2 },
        .{ .change = .{ "include/inner.h", "int g(void);\n" }, .stdout = "two", .kept = 3 },
        .{ .change = .{ "include/inner.h", "int f(void);\n" }, .stdout = "two", .kept = 3 },
    }) |step| {
        if (step.change) |c| try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(alloc, &.{ path, c[0] }), .data = c[1] });
        // What was written just before it's compiled isn't kept
        try io.sleep(.fromMilliseconds(50), .awake);
        const built = try std.process.run(alloc, io, .{
            .argv = &.{ "../../../zig-out/bin/quill", "build" },
            .cwd = .{ .path = path },
        });
        try std.testing.expectEqualStrings("", built.stderr);
        const said = try std.process.run(alloc, io, .{ .argv = &.{path ++ "/quill-out/bin/said"} });
        try std.testing.expectEqualStrings(step.stdout, said.stdout);
        var kept: usize = 0;
        var files = try cwd.openDir(io, path ++ "/.quill-cache/files", .{ .iterate = true });
        defer files.close(io);
        var each = files.iterate();
        while (try each.next(io)) |_| kept += 1;
        try std.testing.expectEqual(step.kept, kept);
    }
}

test "a `build.qu` isn't compiled again until a file it's made from changes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const path = ".zig-cache/quill-run/kept_build";
    const cwd = std.Io.Dir.cwd();
    try cwd.deleteTree(io, path);
    try cwd.createDirPath(io, path);
    try cwd.writeFile(io, .{ .sub_path = path ++ "/build.qu", .data =
        \\std = @import("std");
        \\words = @import("words.qu");
        \\Build = std.Build;
        \\
        \\fn say(run: &mut Build.Run, text: static<&[]u8>) -> !Build.File: Build.files {
        \\    return try run.write("said", text);
        \\}
        \\
        \\pub fn build(b: &mut Build) -> void {
        \\    b.add(say, words.said());
        \\}
        \\
    });
    const one = "pub fn said() -> static<&[]u8> {\n    return \"one\";\n}\n";
    const two = "pub fn said() -> static<&[]u8> {\n    return \"two\";\n}\n";
    const program = path ++ "/.quill-cache/build";
    const Step = struct { words: ?[]const u8 = null, program: enum { left, replaced, deleted } = .left, said: []const u8 };
    for ([_]Step{
        .{ .words = one, .said = "one" },
        // Says something else, to see when it's what runs
        .{ .program = .replaced, .said = "kept" },
        .{ .words = one, .said = "kept" },
        .{ .words = two, .said = "two" },
        .{ .program = .deleted, .said = "two" },
    }) |step| {
        if (step.words) |w| try cwd.writeFile(io, .{ .sub_path = path ++ "/words.qu", .data = w });
        // It may still count as running, so it isn't written over
        if (step.program != .left) try cwd.deleteFile(io, program);
        if (step.program == .replaced) try cwd.writeFile(io, .{
            .sub_path = program,
            .data = "#!/bin/sh\nprintf kept > quill-out/said\n",
            .flags = .{ .permissions = .executable_file },
        });
        // What was written just before it's compiled isn't kept
        try io.sleep(.fromMilliseconds(50), .awake);
        const built = try std.process.run(alloc, io, .{
            .argv = &.{ "../../../zig-out/bin/quill", "build" },
            .cwd = .{ .path = path },
        });
        try std.testing.expectEqualStrings("", built.stderr);
        try std.testing.expectEqualStrings(step.said, try cwd.readFileAlloc(io, path ++ "/quill-out/said", alloc, .limited(100)));
    }
}

test "a program imports the packages it's given" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var given = tools;
    given.packages = &.{.{ .name = "shapes", .root = "tests/packages/shapes/shapes.qu" }};
    const out = ".zig-cache/quill-run/packages";
    const built = try quill.compile.compile(alloc, io, given, "tests/packages/game.qu", out, .{});
    try std.testing.expectEqual(.built, std.meta.activeTag(built));
    const result = try std.process.run(alloc, io, .{ .argv = &.{out} });
    try std.testing.expectEqualStrings("36 3", result.stdout);
}

test "a build gives programs and packages the packages they import" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const dir = ".zig-cache/quill-run/given_packages";
    const here = std.Io.Dir.cwd();
    try here.createDirPath(io, dir ++ "/lib");
    try here.copyFile(config.abi_lib, here, dir ++ "/lib/libabi.a", io, .{});
    const built = try quill.compile.compile(alloc, io, tools, "tests/build/build.qu", dir ++ "/build", .{ .describes = true });
    try std.testing.expectEqual(.built, std.meta.activeTag(built));
    const Case = struct { goal: []const u8, stdout: []const u8 };
    for ([_]Case{
        .{ .goal = "game", .stdout = "36 3" },
        .{ .goal = "studio", .stdout = "25" },
    }) |case| {
        const compiled = try std.process.run(alloc, io, .{
            .argv = &.{ "./build", case.goal, "../../../zig-out/bin/quill" },
            .cwd = .{ .path = dir },
        });
        try std.testing.expectEqualStrings("", compiled.stderr);
        const program = try std.fs.path.join(alloc, &.{ dir, "quill-out/bin", case.goal });
        const result = try std.process.run(alloc, io, .{ .argv = &.{program} });
        try std.testing.expectEqualStrings(case.stdout, result.stdout);
    }
}

test "a build runs the builds of its dependencies, but not what only they ask for" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const path = ".zig-cache/quill-run/dependencies";
    const cwd = std.Io.Dir.cwd();
    try cwd.deleteTree(io, path);
    try cwd.createDirPath(io, path ++ "/game");
    try cwd.createDirPath(io, path ++ "/words");
    // Each writes its own file when it's built
    const build =
        \\std = @import("std");
        \\Build = std.Build;
        \\
        \\fn say(run: &mut Build.Run) -> !Build.File: Build.files {
        \\    return try run.write("$", "said");
        \\}
        \\
        \\pub fn build(b: &mut Build) -> void {
        \\    b.goal("default", b.add(say));
        \\}
        \\
    ;
    const without = "std = @import(\"std\");\n";
    const needs = ".{ .dependencies = .{ .words = .{ .path = \"../words\" } } }\n";
    const Source = struct { []const u8, []const u8 };
    const Step = struct { sources: []const Source, stderr: []const u8 = "" };
    for ([_]Step{
        .{ .sources = &.{
            .{ "/game/build.qu", try std.mem.replaceOwned(u8, alloc, build, "$", "game") },
            .{ "/game/build.qu.ill", needs },
            .{ "/words/build.qu", try std.mem.replaceOwned(u8, alloc, build, "$", "words") },
        } },
        .{
            .sources = &.{.{ "/words/build.qu", without }},
            .stderr = "error: `../words/build.qu` needs a `pub fn build(b: &mut std.Build) -> void`, which says what the build does\n\n",
        },
        .{ .sources = &.{.{ "/game/build.qu.ill", ".{}\n" }} },
        .{ .sources = &.{.{ "/game/build.qu.ill", ".{ .needs = .{} }\n" }}, .stderr =
        \\error: a `build.qu.ill` has no `.needs`, only `.dependencies`
        \\ --> build.qu.ill:1:4
        \\  |
        \\1 | .{ .needs = .{} }
        \\  |    ^^^^^^^^^^^^
        \\
        \\
        },
    }) |step| {
        for (step.sources) |s| {
            try cwd.writeFile(io, .{ .sub_path = try std.mem.concat(
                alloc,
                u8,
                &.{ path, s[0] },
            ), .data = s[1] });
        }
        // What was written just before it's compiled isn't kept
        try io.sleep(.fromMilliseconds(50), .awake);
        const built = try std.process.run(alloc, io, .{
            .argv = &.{ "../../../../zig-out/bin/quill", "build" },
            .cwd = .{ .path = path ++ "/game" },
        });
        try std.testing.expectEqualStrings(step.stderr, built.stderr);
        try cwd.access(io, path ++ "/game/quill-out/game", .{});
        try std.testing.expectError(error.FileNotFound, cwd.access(io, path ++ "/game/quill-out/words", .{}));
    }
}

test "a dependency is given the options that `build.qu.ill` says" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const path = ".zig-cache/quill-run/dependency_options";
    const cwd = std.Io.Dir.cwd();
    try cwd.deleteTree(io, path);
    try cwd.createDirPath(io, path ++ "/game");
    try cwd.createDirPath(io, path ++ "/words");
    try cwd.writeFile(io, .{ .sub_path = path ++ "/words/build.qu", .data =
        \\std = @import("std");
        \\
        \\pub fn build(b: &mut std.Build) -> !void {
        \\    if (b.flag("loud", "shout them") orelse false) {
        \\        return error.Loud;
        \\    }
        \\    if ((b.number("count", "how many") orelse 4) != 4) {
        \\        return error.Count;
        \\    }
        \\    if ((b.text("first", "the first one") orelse "one").len != 3) {
        \\        return error.First;
        \\    }
        \\}
        \\
    });
    try cwd.writeFile(io, .{ .sub_path = path ++ "/game/build.qu", .data = "std = @import(\"std\");\n\npub fn build(b: &mut std.Build) -> void {}\n" });
    const has =
        \\ It has:
        \\  -Dloud  shout them
        \\  -Dcount  how many
        \\  -Dfirst  the first one
        \\
    ;
    const Case = struct { options: []const u8, exit: u8, stderr: []const u8 = "" };
    for ([_]Case{
        .{ .options = "", .exit = 0 },
        .{ .options = ".loud = false, .count = 0b1_00, .first = \"\\\"a\\\"\"", .exit = 0 },
        .{ .options = ".loud = true", .exit = 1, .stderr = "error: `../words/build.qu` failed: Loud\n" },
        .{ .options = ".count = -4", .exit = 1, .stderr = "error: `../words/build.qu` failed: Count\n" },
        .{ .options = ".first = \"three\"", .exit = 1, .stderr = "error: `../words/build.qu` failed: First\n" },
        .{
            .options = ".loud = 3, .count = \"x\"",
            .exit = 1,
            .stderr =
            \\error: the option `loud` of `../words` takes `true` or `false`, but it's given `3`
            \\error: the option `count` of `../words` takes a number, but it's given `x`
            \\
            ,
        },
        .{ .options = ".last = 1", .exit = 1, .stderr = "error: `../words` has no option `last`." ++ has },
    }) |case| {
        const src = try std.fmt.allocPrint(alloc, ".{{ .dependencies = .{{ .words = .{{ .path = \"../words\", .options = .{{ {s} }} }} }} }}\n", .{case.options});
        try cwd.writeFile(io, .{ .sub_path = path ++ "/game/build.qu.ill", .data = src });
        const built = try std.process.run(alloc, io, .{
            .argv = &.{ "../../../../zig-out/bin/quill", "build" },
            .cwd = .{ .path = path ++ "/game" },
        });
        try std.testing.expectEqualStrings(case.stderr, built.stderr);
        try std.testing.expectEqual(case.exit, built.term.exited);
    }
}

test "a program imports the packages of its project's dependencies" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const path = ".zig-cache/quill-run/dependency_packages";
    const cwd = std.Io.Dir.cwd();
    try cwd.deleteTree(io, path);
    const Source = struct { []const u8, []const u8 };
    const game =
        \\std = @import("std");
        \\Build = std.Build;
        \\
        \\pub fn build(b: &mut Build) -> void {
        \\    game: Build.Node(Build.Executable) = b.add(Build.compile, .{ .name = "game", .root = "game.qu" });
        \\    b.import(game, b.dependency("window").package("window"));
        \\    b.import(game, b.dependency("colors").package("colors"));
        \\}
        \\
    ;
    for ([_]Source{
        .{
            "/colors/build.qu",
            \\std = @import("std");
            \\
            \\pub fn build(b: &mut std.Build) -> void {
            \\    b.package("colors", "src/colors.qu");
            \\}
            \\
        },
        .{ "/colors/src/colors.qu", "pub Color = struct {\n    pub red: i64,\n};\n" },
        // Its C library and headers are found from its own directory
        .{ "/window/build.qu.ill", ".{ .dependencies = .{ .colors = .{ .path = \"../colors\" } } }\n" },
        .{
            "/window/build.qu",
            \\std = @import("std");
            \\
            \\pub fn build(b: &mut std.Build) -> void {
            \\    window: std.Build.Package = b.package("window", "window.qu");
            \\    b.import(window, b.dependency("colors").package("colors"));
            \\    b.include_path(window, "c");
            \\    b.library_path(window, "c");
            \\    b.link_library(window, "abi");
            \\}
            \\
        },
        .{
            "/window/window.qu",
            \\colors = @import("colors");
            \\c = @cImport(@cInclude("abi.h"));
            \\
            \\pub fn background() -> colors.Color: io {
            \\    return .{ .red = @intFromFloat(c.abi_number_of(4.0).f) };
            \\}
            \\
        },
        .{ "/game/build.qu.ill", ".{ .dependencies = .{ .window = .{ .path = \"../window\" }, .colors = .{ .path = \"../colors\" } } }\n" },
        .{
            "/game/game.qu",
            \\std = @import("std");
            \\window = @import("window");
            \\colors = @import("colors");
            \\
            \\fn main() -> void: [std.io.stdout, io] {
            \\    background: colors.Color = window.background();
            \\    std.io.print_int(background.red);
            \\}
            \\
        },
    }) |s| {
        const file = try std.mem.concat(alloc, u8, &.{ path, s[0] });
        try cwd.createDirPath(io, std.fs.path.dirname(file).?);
        try cwd.writeFile(io, .{ .sub_path = file, .data = s[1] });
    }
    try cwd.createDirPath(io, path ++ "/window/c");
    try cwd.copyFile(config.abi_lib, cwd, path ++ "/window/c/libabi.a", io, .{});
    try cwd.copyFile(config.abi_h, cwd, path ++ "/window/c/abi.h", io, .{});

    const Case = struct { build: []const u8, stderr: []const u8 = "" };
    for ([_]Case{
        .{ .build = game },
        .{
            .build = try std.mem.replaceOwned(u8, alloc, game, "dependency(\"colors\")", "dependency(\"color\")"),
            .stderr = "error: `build.qu.ill` has no dependency `color`: it has `window`, `colors`\n",
        },
        .{
            .build = try std.mem.replaceOwned(u8, alloc, game, "package(\"window\")", "package(\"windows\")"),
            .stderr = "error: the dependency `window` has no package `windows`: it has `window`\n",
        },
    }) |case| {
        try cwd.writeFile(io, .{ .sub_path = path ++ "/game/build.qu", .data = case.build });
        const built = try std.process.run(alloc, io, .{
            .argv = &.{ "../../../../zig-out/bin/quill", "build" },
            .cwd = .{ .path = path ++ "/game" },
        });
        try std.testing.expectEqualStrings(case.stderr, built.stderr);
        try std.testing.expectEqual(@as(u8, if (case.stderr.len > 0) 1 else 0), built.term.exited);
        const ran = try std.process.run(alloc, io, .{ .argv = &.{path ++ "/game/quill-out/bin/game"} });
        try std.testing.expectEqualStrings("5", ran.stdout);
    }
}
