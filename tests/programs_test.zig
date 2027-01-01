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

const File = struct { name: []const u8, path: []const u8, src: []const u8 };

fn qu_files(alloc: std.mem.Allocator, dir_path: []const u8) ![]File {
    var files: std.ArrayList(File) = .empty;
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".qu")) continue;
        try files.append(alloc, .{
            .name = try alloc.dupe(u8, entry.name),
            .path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir_path, entry.name }),
            .src = try dir.readFileAlloc(io, entry.name, alloc, .limited(1 << 24)),
        });
    }
    return files.items;
}

// `// error: <part of a message or its help>` on the first line
fn expected_error(src: []const u8) ?[]const u8 {
    const prefix = "// error: ";
    if (!std.mem.startsWith(u8, src, prefix)) return null;
    const line_end = std.mem.indexOfScalar(u8, src, '\n') orelse src.len;
    return std.mem.trim(u8, src[prefix.len..line_end], " \r");
}

// `// errors: N` on the second line, for a program that reports more than the one
fn expected_count(src: []const u8) !usize {
    const prefix = "// errors: ";
    const start = (std.mem.indexOfScalar(u8, src, '\n') orelse return 1) + 1;
    if (!std.mem.startsWith(u8, src[start..], prefix)) return 1;
    const line_end = std.mem.indexOfScalarPos(u8, src, start, '\n') orelse src.len;
    return std.fmt.parseInt(usize, std.mem.trim(u8, src[start + prefix.len .. line_end], " \r"), 10);
}

// Each message with its help, from the first stage that reported anything, for a file and what it imports
fn messages(alloc: std.mem.Allocator, path: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const ms = switch (try quill.modules.load(alloc, io, path, tools)) {
        .modules => |ms| ms,
        .rejected => |problems| {
            for (problems) |d| try out.append(alloc, try d.one_line(alloc));
            return out.items;
        },
    };
    defer ms.deinit();
    const program = try quill.lower.lower(alloc, &ms);
    for (program.diagnostics) |d| try out.append(alloc, try std.fmt.allocPrint(alloc, "{f}", .{d}));
    if (out.items.len > 0) return out.items;
    for (try quill.checker.check_program(alloc, program.structs, program.machines, program.fns)) |d| {
        // What the compiler makes for a type, like `Allocator.alloc(&mut Node)`, is in no file
        try std.testing.expect(d.place != null or std.mem.findScalar(u8, d.where, '(') != null);
        const text = if (d.help) |help| try std.fmt.allocPrint(alloc, "{s}\n    {s}", .{ d.message, help }) else d.message;
        try out.append(alloc, try shown(alloc, text));
    }
    return out.items;
}

// As the compiler prints it, with the names only it uses written as they are in the program
fn shown(alloc: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    try quill.syntax.write_shown(&out.writer, text);
    return out.written();
}

fn mentions(found: []const []const u8, needle: []const u8) bool {
    for (found) |m| {
        if (std.mem.indexOf(u8, m, needle) != null) return true;
    }
    return false;
}

fn check_dir(dir: []const u8, expect_errors: bool) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const files = try qu_files(alloc, try std.fmt.allocPrint(alloc, "tests/{s}", .{dir}));
    try std.testing.expect(files.len > 0);
    var failures: usize = 0;
    for (files) |file| {
        const found = try messages(alloc, file.path);
        const want = expected_error(file.src);
        if (expect_errors and want == null) {
            std.debug.print("FAIL {s}/{s}: no `// error:` line\n", .{ dir, file.name });
            failures += 1;
            continue;
        }
        const count = if (want != null) try expected_count(file.src) else 0;
        const mentioned = if (want) |needle| mentions(found, needle) else true;
        if (mentioned and found.len == count) continue;
        if (want) |needle| {
            std.debug.print("FAIL {s}/{s}: expected {d} error(s), got {d}, one mentioning: {s}\n", .{ dir, file.name, count, found.len, needle });
        } else {
            std.debug.print("FAIL {s}/{s}: expected no errors\n", .{ dir, file.name });
        }
        for (found) |m| std.debug.print("    {s}\n", .{m});
        failures += 1;
    }
    try std.testing.expectEqual(0, failures);
}

test "valid programs check clean" {
    try check_dir("valid", false);
}

test "each error program reports its error" {
    try check_dir("errors", true);
}

// A warning is reported, and the program still builds
test "each warning program reports its warning, and no error" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const files = try qu_files(alloc, "tests/warnings");
    try std.testing.expect(files.len > 0);
    var failures: usize = 0;
    for (files) |file| {
        const prefix = "// warning: ";
        const line_end = std.mem.indexOfScalar(u8, file.src, '\n') orelse file.src.len;
        if (!std.mem.startsWith(u8, file.src, prefix)) {
            std.debug.print("FAIL warnings/{s}: no `// warning:` line\n", .{file.name});
            failures += 1;
            continue;
        }
        const want = std.mem.trim(u8, file.src[prefix.len..line_end], " \r");
        const errors = try messages(alloc, file.path);
        const ms = switch (try quill.modules.load(alloc, io, file.path, tools)) {
            .modules => |ms| ms,
            .rejected => return error.TestUnexpectedResult,
        };
        defer ms.deinit();
        const program = try quill.lower.lower(alloc, &ms);
        var warned = false;
        for (program.warnings) |w| {
            if (std.mem.indexOf(u8, try shown(alloc, w.message), want) != null) warned = true;
        }
        if (warned and errors.len == 0) continue;
        std.debug.print("FAIL warnings/{s}: expected only a warning mentioning: {s}\n", .{ file.name, want });
        for (program.warnings) |w| std.debug.print("    warning: {s}\n", .{w.message});
        for (errors) |m| std.debug.print("    {s}\n", .{m});
        failures += 1;
    }
    try std.testing.expectEqual(0, failures);
}

test "headers imported alike are translated once" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ms = (try quill.modules.load(arena.allocator(), io, "tests/valid/c_import.qu", tools)).modules;
    defer ms.deinit();
    try std.testing.expectEqual(2, ms.list.len);
}

const Pointed = struct { line: usize, text: []const u8 };

// What each error in src points at, in order
fn expect_pointed(src: []const u8, wanted: []const Pointed) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const ms = (try quill.modules.load_source(alloc, io, "a.qu", src, tools)).modules;
    defer ms.deinit();
    const program = try quill.lower.lower(alloc, &ms);
    const found = try quill.checker.check_program(alloc, program.structs, program.machines, program.fns);
    try std.testing.expectEqual(wanted.len, found.len);
    for (wanted, found) |w, d| {
        const p = d.place.?;
        try std.testing.expectEqualStrings(w.text, src[p.start..p.end]);
        try std.testing.expectEqual(w.line, p.line());
    }
}

test "an error about ownership points at the statement" {
    try expect_pointed(
        \\Q = struct {
        \\    x: i64 = 0,
        \\};
        \\
        \\fn f(gpa: Allocator, c: bool) -> !void {
        \\    q: ~*Q = try gpa.create(Q);
        \\    p: &Q = &q;
        \\    if (c) {
        \\        p.x = 3;
        \\        gpa.destroy(q);
        \\        return;
        \\    }
        \\    for (0..2) |i| {
        \\        gpa.destroy(q);
        \\    }
        \\}
        \\
    , &.{
        .{ .line = 6, .text = "q" },
        .{ .line = 9, .text = "p.x = 3;" },
        .{ .line = 14, .text = "gpa.destroy(q);" },
    });
}

test "an error about `io`, a variant, a `switch` on errors or a local with no value points at the statement" {
    try expect_pointed(
        \\extern fn put(c: i64) -> void: [io];
        \\
        \\S = union(enum) {
        \\    a: i64,
        \\    b: i64,
        \\};
        \\
        \\fn more(n: i64) -> !bool {
        \\    if (n > 3) {
        \\        return error.Done;
        \\    }
        \\    return true;
        \\}
        \\
        \\fn f() -> !void: [io] {
        \\    i: i64 = 0;
        \\    while (try more(i)) : (i += 1) {
        \\        put(65);
        \\    }
        \\}
        \\
        \\fn g() -> void {
        \\    if (true) {
        \\        put(65);
        \\    }
        \\}
        \\
        \\fn h() -> i64 {
        \\    if (true) {
        \\        more(1) catch |e| switch (e) {
        \\            error.Late => {},
        \\            else => {},
        \\        };
        \\    }
        \\    n: i64;
        \\    s: S<a> = .{ .a = 1 };
        \\    s = .{ .b = 1 };
        \\    return n;
        \\}
        \\
    , &.{
        .{ .line = 17, .text = "while (try more(i)) : (i += 1) {\n        put(65);\n    }" },
        .{ .line = 24, .text = "put(65);" },
        .{ .line = 30, .text = "more(1) catch |e| switch (e) {\n            error.Late => {},\n            else => {},\n        };" },
        .{ .line = 37, .text = "s = .{ .b = 1 };" },
        .{ .line = 38, .text = "return n;" },
    });
}

test "an error about effects or states points at the statement" {
    try expect_pointed(
        \\fn times(x: symbol<i64>, n: i64) -> void: effect<mul> {
        \\    x * n;
        \\}
        \\
        \\extern fn put(c: i64) -> void: [io];
        \\
        \\fn putting(c: symbol<i64>) -> void: effect<spreads<prints>> {
        \\    put(c);
        \\}
        \\
        \\Lock = states {
        \\    unlocked: [start, end],
        \\    locked,
        \\};
        \\
        \\Mutex = struct {
        \\    held: bool = false,
        \\};
        \\
        \\fn locking(m: symbol<&mut Mutex>) -> void: Lock<unlocked -> locked> {
        \\    m.held = true;
        \\}
        \\
        \\fn lock(m: [&mut Mutex, Lock<unlocked -> locked>]) -> void {
        \\    m.held = true;
        \\}
        \\
        \\fn f(y: [i64, mul<2>], b: bool) -> i64: [io] {
        \\    if (b) {
        \\        return 0;
        \\    }
        \\    y = 5;
        \\    put(65);
        \\    m: [Mutex, Lock] = .{};
        \\    lock(&mut m);
        \\    if (y > 1) {
        \\        lock(&mut m);
        \\    }
        \\    return y;
        \\}
        \\
    , &.{
        .{ .line = 30, .text = "return 0;" },
        .{ .line = 32, .text = "y = 5;" },
        .{ .line = 33, .text = "put(65);" },
        .{ .line = 37, .text = "lock(&mut m);" },
        .{ .line = 39, .text = "return y;" },
    });
}

test "an error in what the compiler makes points at what needed it" {
    try expect_pointed(
        \\std = @import("std");
        \\List = std.list.List;
        \\
        \\Node = struct {
        \\    value: i64 = 0,
        \\};
        \\
        \\fn f(gpa: Allocator, xs: [~[]&mut Node, frees]) -> !void: [std.heap.allocates] {
        \\    gpa.free(xs);
        \\    if (true) {
        \\        l: List(i64) = try List(i64).init(gpa);
        \\    }
        \\}
        \\
        \\fn g(gpa: Allocator) -> !void: [std.heap.allocates] {
        \\    l: List(&mut Node) = try List(&mut Node).init(gpa);
        \\    l.deinit(gpa);
        \\}
        \\
    , &.{
        .{ .line = 8, .text = "f" },
        .{ .line = 9, .text = "gpa.free(xs);" },
        .{ .line = 11, .text = "l" },
        .{ .line = 16, .text = "List(&mut Node)" },
        .{ .line = 16, .text = "List(&mut Node)" },
    });
}

test "an error about types points at the expression" {
    try expect_pointed(
        \\Q = struct {
        \\    x: i64,
        \\};
        \\
        \\fn take(n: i64, b: bool) -> i64 {
        \\    q: Q = .{ .x = n + 1 };
        \\    if (q == q) {
        \\        take(q.x, 4);
        \\    }
        \\    c: bool = (n);
        \\    for (0..2) |n| {
        \\        take(n, 1 + n);
        \\    }
        \\    if (b) {
        \\        return true;
        \\    }
        \\    return b;
        \\}
        \\
    , &.{
        .{ .line = 7, .text = "q == q" },
        .{ .line = 8, .text = "4" },
        .{ .line = 10, .text = "n" },
        .{ .line = 12, .text = "1 + n" },
        .{ .line = 15, .text = "return true;" },
        .{ .line = 17, .text = "b" },
    });
}

test "a package is refused when its name or its root can't be used" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const Given = quill.modules.Given;
    const shapes: Given = .{ .name = "shapes", .root = "tests/packages/shapes/shapes.qu" };
    const uses = "shapes = @import(\"shapes\");\n";
    const Refused = struct { src: []const u8 = uses, packages: []const Given, why: []const u8 };
    for ([_]Refused{
        .{ .packages = &.{}, .why = "game.qu:1:1: no package here is named `shapes`, and a file is imported by its path, like `@import(\"shapes.qu\")`" },
        .{
            .packages = &.{.{ .name = "shapes", .root = "missing.qu" }},
            .why = "game.qu:1:1: the package `shapes` should be at `missing.qu`, but it can't be read",
        },
        .{
            .src = "round = @import(\"shapes/round.qu\");\n",
            .packages = &.{shapes},
            .why = "game.qu:1:1: `shapes/round.qu` would be named `shapes.round`, but `shapes` is a package's name",
        },
        .{
            .packages = &.{ shapes, .{ .name = "shapes", .root = "other.qu" } },
            .why = "two packages are named `shapes`: `tests/packages/shapes/shapes.qu` and `other.qu`",
        },
        .{
            .packages = &.{.{ .into = "paint", .name = "shapes", .root = shapes.root }},
            .why = "`shapes` is given to `paint`, which isn't a package here",
        },
        // Given to `paint`, but not to the program
        .{
            .packages = &.{ .{ .name = "paint", .root = "paint.qu" }, .{ .into = "paint", .name = "shapes", .root = shapes.root } },
            .why = "game.qu:1:1: no package here is named `shapes`, and a file is imported by its path, like `@import(\"shapes.qu\")`",
        },
        .{
            .packages = &.{.{ .name = "std", .root = "other.qu" }},
            .why = "a package can't be named `std`, which is the standard library's name",
        },
        .{ .packages = &.{.{ .name = "my-shapes", .root = "other.qu" }}, .why = "a package can't be named `my-shapes`, which isn't a name" },
        .{
            .packages = &.{.{ .name = "shapes", .root = "shapes" }},
            .why = "the package `shapes` is given by its root file, and `shapes` isn't a `.qu` file",
        },
    }) |r| {
        var given = tools;
        given.packages = r.packages;
        const problems = (try quill.modules.load_source(alloc, io, "game.qu", r.src, given)).rejected;
        try std.testing.expectEqual(1, problems.len);
        try std.testing.expectEqualStrings(r.why, try problems[0].one_line(alloc));
    }
}

// Every program here is written as `quill fmt` lays it out, which also shows that formatting doesn't
// change what a program means: the standard library and all these tests are its examples
test "the standard library and every test program are formatted" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var failures: usize = 0;
    const dirs = [_][]const u8{
        "lib/std",
        "tests/valid",
        "tests/valid/modules",
        "tests/errors",
        "tests/errors/modules",
        "tests/errors/std",
        "tests/run",
        "tests/run/modules",
        "tests/warnings",
        "tests/packages",
        "tests/packages/shapes",
        "tests/packages/paint",
    };
    for (dirs) |dir| {
        for (try qu_files(alloc, dir)) |f| {
            const formatted = try quill.format.format(alloc, f.src) orelse continue;
            if (std.mem.eql(u8, formatted, f.src)) continue;
            std.debug.print("FAIL {s} isn't formatted\n", .{f.path});
            failures += 1;
        }
    }
    try std.testing.expectEqual(0, failures);
}

test "a program that isn't `fast` says which line each call is from" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const ms = (try quill.modules.load_source(alloc, io, "a.qu",
        \\fn one() -> i64 {
        \\    return 1;
        \\}
        \\
        \\fn main() -> i64 {
        \\    n: i64 = 2 +
        \\        one();
        \\    if (n > 2) {
        \\        n = one();
        \\    }
        \\    return n;
        \\}
        \\
    , tools)).modules;
    defer ms.deinit();
    const program = try quill.lower.lower(alloc, &ms);
    const ir = (try quill.codegen.generate(alloc, &ms, program, .debug, "/src")).ir;
    try std.testing.expect(std.mem.indexOf(u8, ir, "!DIFile(filename: \"a.qu\", directory: \"/src\")") != null);
    var lines = std.mem.tokenizeScalar(u8, ir, '\n');
    for ([_]usize{ 7, 9 }) |line| {
        const call = while (lines.next()) |l| {
            if (std.mem.indexOf(u8, l, "call i64 @\"q.one\"()") != null) break l;
        } else return error.TestUnexpectedResult;
        const id = call[std.mem.lastIndexOfScalar(u8, call, '!').?..];
        const from = try std.fmt.allocPrint(alloc, "\n{s} = !DILocation(line: {d}, ", .{ id, line });
        try std.testing.expect(std.mem.indexOf(u8, ir, from) != null);
    }
    const fast = (try quill.codegen.generate(alloc, &ms, program, .fast, "/src")).ir;
    try std.testing.expect(std.mem.indexOf(u8, fast, "!DI") == null);
}
