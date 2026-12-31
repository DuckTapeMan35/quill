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
const manifest = @import("manifest.zig");

const Diagnostic = @import("report.zig").Diagnostic;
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

fn shown(alloc: std.mem.Allocator, diagnostics: []const Diagnostic) ![]const []const u8 {
    const out = try alloc.alloc([]const u8, diagnostics.len);
    for (out, diagnostics) |*text, d| text.* = try std.fmt.allocPrint(alloc, "{f}", .{d});
    return out;
}

// The program a `build.qu` becomes: it makes the graph that `build` and its dependencies' describe, each
// from its own directory, and runs the goal it's given. The project at `path` is the last of `projects`.
fn build_main(alloc: std.mem.Allocator, io: Io, path: []const u8, projects: []const manifest.Project) !union(enum) { main: []const u8, problem: []const u8 } {
    var builds: std.ArrayList(u8) = .empty;
    for (projects, 1..) |p, i| {
        const last = i == projects.len;
        const file = if (last) path else try std.fs.path.join(alloc, &.{ p.dir, "build.qu" });
        const src = Io.Dir.cwd().readFileAlloc(io, file, alloc, .limited(16 * 1024 * 1024)) catch {
            return .{ .problem = try std.fmt.allocPrint(
                alloc,
                "`{s}` can't be read: `quill build` runs the build it describes, and `quill build main.qu` builds one file",
                .{file},
            ) };
        };
        const fails = try build_fails(src) orelse {
            return .{ .problem = try std.fmt.allocPrint(alloc, "`{s}` {s}", .{ file, needs_build }) };
        };
        const dir = if (last) "" else p.dir;
        try builds.print(alloc, "    b.project(\"{f}\");\n", .{std.zig.fmtString(dir)});
        for (p.dependencies) |d| {
            try builds.print(alloc, "    b.depends(\"{s}\", \"{f}\");\n", .{ d.name, std.zig.fmtString(d.path) });
        }
        for (p.options) |o| {
            try builds.print(alloc, "    b.give(\"-D{s}={f}\");\n", .{ o.name, std.zig.fmtString(o.value) });
        }
        try builds.print(alloc, "    {s}{s}.build(&mut b);\n", .{ if (fails) "try " else "", p.name });
    }
    var imports: std.ArrayList(u8) = .empty;
    for (projects[0 .. projects.len - 1]) |p| try imports.print(alloc, "{s} = @import(\"{s}\");\n", .{ p.name, p.name });
    return .{ .main = try std.fmt.allocPrint(alloc,
        \\std = @import("std");
        \\project = @import("{s}");
        \\{s}
        \\fn main(io: std.io.Io) -> $i64: [suspends, std.heap.allocates] {{
        \\    b: ~std.Build = std.Build.init_asked();
        \\{s}    code: i64 = 0;
        \\    b.run_asked(io) catch {{
        \\        code = 1;
        \\    }};
        \\    b.deinit();
        \\    return code;
        \\}}
        \\
    , .{ std.fs.path.basename(path), imports.items, builds.items }) };
}

// Whether the `build` in `src` can fail, or null when it has none
fn build_fails(src: []const u8) !?bool {
    const tree = try parse.parse(src);
    defer tree.destroy();
    const root = tree.rootNode();
    var i: u32 = 0;
    while (root.namedChild(i)) |item| : (i += 1) {
        if (!std.mem.eql(u8, item.kind(), "function_declaration") or item.childByFieldName("visibility") == null) continue;
        const name = item.childByFieldName("name").?;
        if (!std.mem.eql(u8, src[name.startByte()..name.endByte()], "build")) continue;
        return item.childByFieldName("return").?.childByFieldName("fails") != null;
    }
    return null;
}

const needs_build = "needs a `pub fn build(b: &mut std.Build) -> void`, which says what the build does";

// `file` is the namespace of the `build.qu` at `path`
fn check_build(alloc: std.mem.Allocator, path: []const u8, file: []const u8, fns: []const syntax.FnDecl, found: *std.ArrayList([]const u8)) !void {
    const build = for (fns) |f| {
        if (std.mem.eql(u8, f.name, try std.fmt.allocPrint(alloc, "{s}.build", .{file}))) break f;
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
            "error: `build` only says what the build is, so it can't do `{s}`\n  --> in {s}\n  = help: do it in a function, and add that with `b.add`",
            .{ if (std.mem.eql(u8, e.name, "irrevocable")) "io" else e.name, path },
        ));
    }
}

// Builds `path`, and every file it imports
pub fn compile(alloc: std.mem.Allocator, io: Io, tools: modules.Tools, path: []const u8, out: []const u8, options: Options) !Result {
    var found: std.ArrayList([]const u8) = .empty;
    var projects: []const manifest.Project = &.{};
    const loaded = if (options.describes) described: {
        projects = switch (try manifest.projects(alloc, io, std.fs.path.dirname(path) orelse ".")) {
            .projects => |ps| ps,
            .rejected => |problems| return .{ .rejected = try shown(alloc, problems) },
        };
        const src = switch (try build_main(alloc, io, path, projects)) {
            .main => |src| src,
            .problem => |p| return .{ .rejected = try alloc.dupe([]const u8, &.{p}) },
        };
        var with_builds = tools;
        const given = try alloc.alloc(modules.Given, projects.len - 1);
        for (given, projects[0..given.len]) |*g, p| {
            g.* = .{ .name = p.name, .root = try std.fs.path.join(alloc, &.{ p.dir, "build.qu" }) };
        }
        with_builds.packages = given;
        const main = try std.fs.path.join(alloc, &.{ std.fs.path.dirname(path) orelse "", "build main" });
        break :described try modules.load_source(alloc, io, main, src, with_builds);
    } else try modules.load(alloc, io, path, tools);
    const ms = switch (loaded) {
        .modules => |ms| ms,
        .rejected => |problems| return .{ .rejected = try shown(alloc, problems) },
    };
    defer ms.deinit();
    const program = try lower.lower(alloc, &ms);
    for (projects, 1..) |p, i| {
        if (i == projects.len) {
            try check_build(alloc, path, std.fs.path.stem(path), program.fns, &found);
        } else try check_build(alloc, try std.fs.path.join(alloc, &.{ p.dir, "build.qu" }), p.name, program.fns, &found);
    }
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
        projects,
        options.libraries,
    );
    return .{ .built = warnings.items };
}

// One path on each line. A library is listed everywhere it's looked for, since it may appear there later.
fn write_inputs(alloc: std.mem.Allocator, io: Io, list: []const u8, ms: *const modules.Modules, projects: []const manifest.Project, libraries: Libraries) !void {
    var paths: std.ArrayList(u8) = .empty;
    for (projects) |p| try paths.print(alloc, "{s}\n", .{try std.fs.path.resolve(alloc, &.{ p.dir, manifest.file_name })});
    for (ms.list) |m| {
        for (m.headers orelse &.{m.path}) |path| try paths.print(alloc, "{s}\n", .{path});
    }
    for ([_][]const []const u8{ libraries.dirs, &.{libc.crt_dir} }) |dirs| for (dirs) |dir| {
        for (libraries.names) |name| try paths.print(alloc, "{s}/lib{s}.so\n{s}/lib{s}.a\n", .{ dir, name, dir, name });
    };
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = list, .data = paths.items });
}
