const std = @import("std");
const ts = @import("tree-sitter");
const parse = @import("parse.zig");
const syntax = @import("syntax.zig");

const Diagnostic = @import("report.zig").Diagnostic;
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const file_name = "build.qu.ill";

// A project whose `build.qu` says which packages it has. `path` is its directory.
pub const Dependency = struct { name: []const u8, path: []const u8, options: []const Option = &.{} };

// What `-Dname=value` gives the project being built
pub const Option = struct { name: []const u8, value: []const u8 };

pub const Manifest = union(enum) {
    dependencies: []const Dependency,
    rejected: []const Diagnostic,
};

// What the project in `dir` says it needs, which is nothing when it has no `build.qu.ill`
pub fn read(arena: Allocator, io: Io, dir: []const u8) !Manifest {
    const path = try std.fs.path.resolve(arena, &.{ dir, file_name });
    const src = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(16 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return .{ .dependencies = &.{} },
        else => return err,
    };
    return read_source(arena, io, dir, src);
}

pub fn read_source(arena: Allocator, io: Io, dir: []const u8, src: []const u8) !Manifest {
    const path = try std.fs.path.resolve(arena, &.{ dir, file_name });
    const tree = try parse.parse(src);
    defer tree.destroy();
    if (try parse.check(arena, tree, path, src)) |e| return .{
        .rejected = try arena.dupe(Diagnostic, &.{e}),
    };
    var r: Reader = .{ .arena = arena, .io = io, .dir = dir, .path = path, .src = src };
    try r.manifest(tree.rootNode());
    if (r.problems.items.len > 0) return .{ .rejected = r.problems.items };
    return .{ .dependencies = r.dependencies.items };
}

// Part of a build: `name` is what its `build.qu` is imported by, and `dir` where it is
pub const Project = struct {
    name: []const u8,
    dir: []const u8,
    dependencies: []const Dependency,
    options: []const Option = &.{},
};

pub const Projects = union(enum) {
    projects: []const Project,
    rejected: []const Diagnostic,
};

// The project in `dir` and all it depends on, each after its own dependencies
pub fn projects(arena: Allocator, io: Io, dir: []const u8) !Projects {
    var w: Walk = .{ .arena = arena, .io = io };
    try w.visit("project", try std.fs.path.resolve(arena, &.{dir}));
    for (w.found.items) |*p| p.options = try w.options(p.dir);
    if (w.problems.items.len > 0) return .{ .rejected = w.problems.items };
    return .{ .projects = w.found.items };
}

const Walk = struct {
    arena: Allocator,
    io: Io,
    found: std.ArrayList(Project) = .empty,
    within: std.ArrayList([]const u8) = .empty, // the projects this one was reached through
    names: std.StringHashMapUnmanaged(void) = .empty,
    given: std.ArrayList(struct { by: []const u8, to: []const u8, option: Option }) = .empty,
    problems: std.ArrayList(Diagnostic) = .empty,

    fn problem(w: *Walk, message: []const u8) Allocator.Error!void {
        try w.problems.append(w.arena, .{ .message = message });
    }

    // What the project in `dir` is given by all that depend on it, which have to agree, unless the one being
    // built says. That's the first in `given`, and the last in `found`.
    fn options(w: *Walk, dir: []const u8) ![]const Option {
        const built = w.found.items[w.found.items.len - 1].dir;
        var out: std.ArrayList(Option) = .empty;
        for (w.given.items, 0..) |g, i| {
            if (!std.mem.eql(u8, g.to, dir)) continue;
            const first = for (w.given.items[0..i]) |other| {
                if (std.mem.eql(u8, other.to, dir) and std.mem.eql(u8, other.option.name, g.option.name)) break other;
            } else {
                try out.append(w.arena, g.option);
                continue;
            };
            if (std.mem.eql(u8, first.by, built) or std.mem.eql(u8, first.option.value, g.option.value)) continue;
            try w.problem(try std.fmt.allocPrint(
                w.arena,
                "`{s}` is given `{s}` as its option `{s}` by `{s}`, and `{s}` by `{s}`: say which in `{s}`",
                .{ dir, first.option.value, g.option.name, first.by, g.option.value, g.by, file_name },
            ));
        }
        return out.items;
    }

    fn visit(w: *Walk, name: []const u8, dir: []const u8) !void {
        for (w.found.items) |p| if (std.mem.eql(u8, p.dir, dir)) return;
        for (w.within.items, 0..) |d, i| if (std.mem.eql(u8, d, dir)) {
            var through: std.ArrayList(u8) = .empty;
            for (w.within.items[i + 1 ..]) |between| try through.print(w.arena, "`{s}`, which needs ", .{between});
            return w.problem(try std.fmt.allocPrint(
                w.arena,
                "a project can't depend on itself: `{s}` needs {s}`{s}`",
                .{ dir, through.items, dir },
            ));
        };
        const dependencies = switch (try read(w.arena, w.io, dir)) {
            .dependencies => |ds| ds,
            .rejected => |problems| return w.problems.appendSlice(w.arena, problems),
        };
        try w.within.append(w.arena, dir);
        for (dependencies) |d| for (d.options) |o| try w.given.append(
            w.arena,
            .{ .by = dir, .to = d.path, .option = o },
        );
        for (dependencies) |d| try w.visit(try std.fmt.allocPrint(w.arena, "{s}_build", .{d.name}), d.path);
        _ = w.within.pop();
        var unique = name;
        var n: usize = 2;
        while (w.names.contains(unique)) : (n += 1) unique = try std.fmt.allocPrint(w.arena, "{s}{d}", .{ name, n });
        try w.names.put(w.arena, unique, {});
        try w.found.append(w.arena, .{ .name = unique, .dir = dir, .dependencies = dependencies });
    }
};

const Reader = struct {
    arena: Allocator,
    io: Io,
    dir: []const u8,
    path: []const u8,
    src: []const u8,
    dependencies: std.ArrayList(Dependency) = .empty,
    problems: std.ArrayList(Diagnostic) = .empty,

    fn manifest(r: *Reader, root: ts.Node) !void {
        var i: u32 = 0;
        const whole = while (root.namedChild(i)) |child| : (i += 1) {
            if (!is(child, "comment")) break child;
        } else root;
        for (try r.fields(whole, "a `build.qu.ill` holds `.{ .dependencies = .{ ... } }`")) |field| {
            if (!std.mem.eql(u8, field.name, "dependencies")) {
                try r.problem(field.node, try r.print("a `build.qu.ill` has no `.{s}`, only `.dependencies`", .{field.name}));
                continue;
            }
            const usage = "dependencies are given by name, like `.taylib = .{ .path = \"../taylib\" }`";
            for (try r.fields(field.value, usage)) |d| try r.dependency(d);
        }
    }

    fn dependency(r: *Reader, d: Field) !void {
        const usage = "a dependency says where it is, like `.{ .path = \"../taylib\" }`";
        const already = r.problems.items.len;
        var given: ?Field = null;
        var options: []const Option = &.{};
        for (try r.fields(d.value, usage)) |field| {
            if (std.mem.eql(u8, field.name, "path")) given = field else if (std.mem.eql(u8, field.name, "options")) {
                options = try r.options_in(field.value);
            } else try r.problem(field.node, try r.print("a dependency has no `.{s}`, only `.path` and `.options`", .{field.name}));
        }
        if (r.problems.items.len > already) return;
        const field = given orelse return r.problem(d.value, usage);
        const written = if (is(field.value, "string")) try syntax.unescape(r.arena, r.text(field.value)) else null;
        const to = written orelse return r.problem(field.value, "a dependency's `.path` is a string, like `\"../taylib\"`");
        const path = try std.fs.path.resolve(r.arena, &.{ r.dir, to });
        const build = try std.fs.path.join(r.arena, &.{ path, "build.qu" });
        Io.Dir.cwd().access(r.io, build, .{}) catch return r.problem(
            field.value,
            try r.print("the dependency `{s}` should have a `build.qu` in `{s}`, but it can't be read", .{ d.name, path }),
        );
        try r.dependencies.append(r.arena, .{ .name = d.name, .path = path, .options = options });
    }

    fn options_in(r: *Reader, node: ts.Node) ![]const Option {
        var out: std.ArrayList(Option) = .empty;
        for (try r.fields(node, "options are given by name, like `.{ .gui = false }`")) |o| {
            const written = r.text(o.value);
            const value = if (is(o.value, "string"))
                try syntax.unescape(r.arena, written)
            else if (is(o.value, "boolean"))
                written
            else if (std.fmt.parseInt(i64, written, 0)) |n| try r.print("{d}", .{n}) else |_| null;
            try out.append(r.arena, .{
                .name = o.name,
                .value = value orelse {
                    try r.problem(o.value, "an option is `true`, `false`, a number or a string");
                    continue;
                },
            });
        }
        return out.items;
    }

    const Field = struct { name: []const u8, node: ts.Node, value: ts.Node };

    // Those of `.{ .x = ..., .y = ... }`, or none and a problem when `node` isn't one
    fn fields(r: *Reader, node: ts.Node, usage: []const u8) ![]const Field {
        var out: std.ArrayList(Field) = .empty;
        if (!is(node, "struct_literal")) {
            try r.problem(node, usage);
            return out.items;
        }
        var i: u32 = 0;
        while (node.namedChild(i)) |child| : (i += 1) {
            if (!is(child, "field_initializer")) continue;
            const name = r.text(child.childByFieldName("name").?);
            for (out.items) |other| {
                if (std.mem.eql(u8, other.name, name)) try r.problem(child, try r.print("`.{s}` is given twice", .{name}));
            }
            try out.append(r.arena, .{ .name = name, .node = child, .value = child.childByFieldName("value").? });
        }
        return out.items;
    }

    fn text(r: *const Reader, node: ts.Node) []const u8 {
        return r.src[node.startByte()..node.endByte()];
    }

    fn print(r: *Reader, comptime fmt: []const u8, args: anytype) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(r.arena, fmt, args);
    }

    fn problem(r: *Reader, node: ts.Node, message: []const u8) Allocator.Error!void {
        try r.problems.append(r.arena, .{ .message = message, .place = .of(r.path, r.src, node) });
    }
};

fn is(node: ts.Node, kind: []const u8) bool {
    return std.mem.eql(u8, node.kind(), kind);
}
