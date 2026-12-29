const std = @import("std");
const modules = @import("modules.zig");
const lower = @import("lower.zig");
const checker = @import("checker.zig");
const codegen = @import("codegen.zig");
const backend = @import("backend.zig");
const link = @import("link.zig");
const parse = @import("parse.zig");
const syntax = @import("syntax.zig");
const libc = @import("libc");

const Io = std.Io;

pub const Result = union(enum) {
    built: []const []const u8, // the warnings
    rejected: []const []const u8,
    backend_failed: []const u8, // the IR or the runtime is wrong, not the program
    link_failed: []const u8,
};

pub const Libraries = link.Libraries;
pub const Mode = backend.Mode;

pub const Options = struct {
    mode: Mode = .debug,
    libraries: Libraries = .{},
    inputs: ?[]const u8 = null, // where to list the files the program was made from, when it has no warnings
    describes: bool = false, // `path` is a `build.qu`, whose `build` says what a build does
};

// The program a `build.qu` becomes: it makes the graph `build` describes, and runs the goal it's given
fn build_main(alloc: std.mem.Allocator, io: Io, path: []const u8) !union(enum) { main: []const u8, problem: []const u8 } {
    const src = Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(16 * 1024 * 1024)) catch {
        return .{ .problem = try std.fmt.allocPrint(
            alloc,
            "`{s}` can't be read: `quill build` runs the build it describes, and `quill build main.qu` builds one file",
            .{path},
        ) };
    };
    const tree = try parse.parse(src);
    defer tree.destroy();
    const root = tree.rootNode();
    var i: u32 = 0;
    const build = while (root.namedChild(i)) |item| : (i += 1) {
        if (!std.mem.eql(u8, item.kind(), "function_declaration") or item.childByFieldName("visibility") == null) continue;
        const name = item.childByFieldName("name").?;
        if (std.mem.eql(u8, src[name.startByte()..name.endByte()], "build")) break item;
    } else return .{ .problem = try std.fmt.allocPrint(alloc, "`{s}` {s}", .{ path, needs_build }) };
    const fails = build.childByFieldName("return").?.childByFieldName("fails") != null;
    return .{ .main = try std.fmt.allocPrint(alloc,
        \\std = @import("std");
        \\project = @import("{s}");
        \\
        \\fn main(io: std.io.Io) -> $void: [suspends, std.heap.allocates] {{
        \\    b: ~std.Build = std.Build.init_asked();
        \\    {s}project.build(&mut b);
        \\    try b.run_asked(io);
        \\    b.deinit();
        \\}}
        \\
    , .{ std.fs.path.basename(path), if (fails) "try " else "" }) };
}

const needs_build = "needs a `pub fn build(b: &mut std.Build) -> void`, which says what the build does";

fn check_build(alloc: std.mem.Allocator, path: []const u8, fns: []const syntax.FnDecl, found: *std.ArrayList([]const u8)) !void {
    const stem = std.fs.path.stem(path);
    const build = for (fns) |f| {
        if (std.mem.eql(u8, f.name, try std.fmt.allocPrint(alloc, "{s}.build", .{stem}))) break f;
    } else return;
    const takes_build = build.params.len == 1 and for (build.params[0].effects) |e| {
        if (std.mem.eql(u8, e.name, "refmut") and std.mem.eql(u8, e.args[0], "std.Build.Build")) break true;
    } else false;
    if (!takes_build) return found.append(alloc, try std.fmt.allocPrint(alloc, "`{s}` {s}", .{ path, needs_build }));
    for (build.effects) |e| {
        for ([_][]const u8{ "fails", "std.heap.allocates" }) |allowed| {
            if (std.mem.eql(u8, e.name, allowed)) break;
        } else try found.append(alloc, try std.fmt.allocPrint(
            alloc,
            "error: `build` only says what the build is, so it can't do `{s}`\n  = help: do it in a function, and add that with `b.add`",
            .{if (std.mem.eql(u8, e.name, "irrevocable")) "io" else e.name},
        ));
    }
}

// Builds `path`, and every file it imports
pub fn compile(alloc: std.mem.Allocator, io: Io, tools: modules.Tools, path: []const u8, out: []const u8, options: Options) !Result {
    var found: std.ArrayList([]const u8) = .empty;
    const loaded = if (options.describes) switch (try build_main(alloc, io, path)) {
        .main => |src| try modules.load_source(
            alloc,
            io,
            try std.fs.path.join(alloc, &.{ std.fs.path.dirname(path) orelse "", "build main" }),
            src,
            tools,
        ),
        .problem => |p| return .{ .rejected = try alloc.dupe([]const u8, &.{p}) },
    } else try modules.load(alloc, io, path, tools);
    const ms = switch (loaded) {
        .modules => |ms| ms,
        .rejected => |problems| return .{ .rejected = problems },
    };
    defer ms.deinit();
    const program = try lower.lower(alloc, &ms);
    if (options.describes) try check_build(alloc, path, program.fns, &found);
    var warnings: std.ArrayList([]const u8) = .empty;
    for (program.warnings) |d| try warnings.append(alloc, try std.fmt.allocPrint(alloc, "{f}", .{d}));
    for (program.diagnostics) |d| try found.append(alloc, try std.fmt.allocPrint(alloc, "{f}", .{d}));
    if (found.items.len > 0) return .{ .rejected = found.items };
    // These name the function they're in, which says which file
    for (try checker.check_program(alloc, program.structs, program.machines, program.fns)) |d| {
        try found.append(alloc, try std.fmt.allocPrint(alloc, "{f}", .{d}));
    }
    if (found.items.len > 0) return .{ .rejected = found.items };
    const generated = try codegen.generate(alloc, &ms, program, options.mode);
    for (generated.diagnostics) |d| try found.append(alloc, try std.fmt.allocPrint(alloc, "{f}", .{d}));
    if (found.items.len > 0) return .{ .rejected = found.items };

    const object_path = try std.fmt.allocPrintSentinel(alloc, "{s}.o", .{out}, 0);
    if (try backend.emit_object(
        alloc,
        generated.ir,
        object_path,
        options.mode,
        generated.coroutines,
    )) |message| {
        return .{ .backend_failed = message };
    }
    defer Io.Dir.cwd().deleteFile(io, object_path) catch {};
    if (try link.link(
        alloc,
        io,
        object_path,
        try alloc.dupeSentinel(u8, out, 0),
        options.libraries,
    )) |message| return .{ .link_failed = message };
    if (options.inputs) |list| if (warnings.items.len == 0) try write_inputs(
        alloc,
        io,
        list,
        &ms,
        options.libraries,
    );
    return .{ .built = warnings.items };
}

// One path on each line. A library is listed everywhere it's looked for, since it may appear there later.
fn write_inputs(alloc: std.mem.Allocator, io: Io, list: []const u8, ms: *const modules.Modules, libraries: Libraries) !void {
    var paths: std.ArrayList(u8) = .empty;
    for (ms.list) |m| {
        for (m.headers orelse &.{m.path}) |path| try paths.print(alloc, "{s}\n", .{path});
    }
    for ([_][]const []const u8{ libraries.dirs, &.{libc.crt_dir} }) |dirs| for (dirs) |dir| {
        for (libraries.names) |name| try paths.print(alloc, "{s}/lib{s}.so\n{s}/lib{s}.a\n", .{ dir, name, dir, name });
    };
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = list, .data = paths.items });
}
