const std = @import("std");
const ts = @import("tree-sitter");
const parse = @import("parse.zig");
const cimport = @import("cimport.zig");

const Place = @import("report.zig").Place;
const Diagnostic = @import("report.zig").Diagnostic;
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Module = struct {
    id: []const u8,
    path: []const u8, // as messages show it
    src: []const u8,
    tree: *ts.Tree,
    package: Package,
    imports: std.StringArrayHashMapUnmanaged(Import) = .empty, // `shapes = @import(...)`
    decls: std.StringArrayHashMapUnmanaged(Decl) = .empty, // top-level functions, structs, states, bundles, traits and effects, and methods as `Point.area`
    untranslated: std.StringArrayHashMapUnmanaged([]const u8) = .empty, // what C declares that can't be used yet, and why
    headers: ?[]const []const u8 = null, // the files it's from, when it's C's

    pub const Import = struct { id: []const u8, public: bool };
    // `target`: what an alias names, as written in its file
    pub const Decl = struct { kind: enum { function, structure, states, bundle, trait, effect, alias }, public: bool, target: []const u8 = "" };

    pub fn qualify(m: *const Module, arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
        if (m.id.len == 0) return name;
        return std.fmt.allocPrint(arena, "{s}.{s}", .{ m.id, name });
    }

    // A file named after a `pub` struct in it is that struct too: `std.Build` is `std.Build.Build`
    fn own_struct(m: *const Module) ?[]const u8 {
        const name = if (std.mem.lastIndexOfScalar(u8, m.id, '.')) |dot| m.id[dot + 1 ..] else m.id;
        const d = m.decls.get(name) orelse return null;
        return if (d.kind == .structure and d.public) name else null;
    }

    // What `node` says in this file
    pub fn text(m: *const Module, node: ts.Node) []const u8 {
        return m.src[node.startByte()..node.endByte()];
    }
};

// Files whose namespaces are named from one directory: the program's, from the file being built, and
// `std`'s, from its `std.qu`. A file imports only from its own package, or `std`, and from the
// packages that its own is given.
pub const Package = struct {
    name: []const u8,
    root: []const u8, // the path of its root file, whose namespace is the package's name

    // `geo/shapes.qu` in the program is `geo.shapes`, and `fmt.qu` in `std` is `std.fmt`. The root file
    // may be imported too, and is still the package's namespace. Null when the path is outside the
    // package's directory.
    fn id_of(p: Package, arena: Allocator, path: []const u8) Allocator.Error!?[]const u8 {
        const relative = try std.fs.path.relativeAlloc(arena, "/", null, std.fs.path.dirname(p.root) orelse "", path);
        if (std.mem.startsWith(u8, relative, "..") or std.fs.path.isAbsolute(relative)) return null;
        if (std.mem.eql(u8, relative, std.fs.path.basename(p.root))) return p.name;
        const dotted = try std.mem.replaceOwned(u8, arena, relative[0 .. relative.len - 3], "/", ".");
        if (p.name.len == 0) return dotted;
        return try std.fmt.allocPrint(arena, "{s}.{s}", .{ p.name, dotted });
    }
};

// What loading needs from outside the program: `std_dir` holds the standard library,
// `c_headers_dir` the compiler's own C headers, like `stddef.h`, `include_dirs` the ones `-I` adds, and
// `packages` what the program, and the packages themselves, may import by name
pub const Tools = struct {
    std_dir: []const u8,
    c_headers_dir: []const u8,
    include_dirs: []const []const u8 = &.{},
    packages: []const Given = &.{},
};

// The package whose root file is `root`, and what can import it by `name`: the package `into`, or the program
pub const Given = struct { into: []const u8 = "", name: []const u8, root: []const u8 };

pub const Modules = struct {
    list: []const Module,
    // Every function, struct and method by its name across the program, to tell whether a file other
    // than its own may use it
    owners: std.StringArrayHashMapUnmanaged(Owner) = .empty,

    pub const Owner = struct { module: *const Module, public: bool };

    // One file that imports nothing for tests, and for looking at a file on its own
    pub fn single(arena: Allocator, path: []const u8, src: []const u8, tree: *ts.Tree) Allocator.Error!Modules {
        const list = try arena.alloc(Module, 1);
        list[0] = .{
            .id = "",
            .path = path,
            .src = src,
            .tree = tree,
            .package = .{ .name = "", .root = path },
        };
        var problems: std.ArrayList(Diagnostic) = .empty;
        try collect_decls(arena, &list[0], &problems);
        var ms: Modules = .{ .list = list };
        try ms.collect_owners(arena);
        return ms;
    }

    pub fn deinit(ms: Modules) void {
        for (ms.list) |m| m.tree.destroy();
    }

    // The file a node is in
    pub fn of(ms: *const Modules, node: ts.Node) *const Module {
        for (ms.list) |*m| {
            if (m.tree == node.tree) return m;
        }
        unreachable;
    }

    pub fn place(ms: *const Modules, node: ts.Node) Place {
        const m = ms.of(node);
        return .of(m.path, m.src, node);
    }

    pub fn text(ms: *const Modules, node: ts.Node) []const u8 {
        return ms.of(node).text(node);
    }

    pub fn by_id(ms: *const Modules, id: []const u8) *const Module {
        for (ms.list) |*m| {
            if (std.mem.eql(u8, m.id, id)) return m;
        }
        unreachable;
    }

    fn collect_owners(ms: *Modules, arena: Allocator) Allocator.Error!void {
        for (ms.list) |*m| {
            for (m.decls.keys(), m.decls.values()) |name, d| {
                try ms.owners.put(arena, try m.qualify(arena, name), .{ .module = m, .public = d.public });
            }
        }
    }

    // `area`, `Point`, `Point.new`, `shapes.area`, `shapes.Point.new`, as written in `from`. Null when the
    // first name isn't declared at the top of `from`, so it's something local.
    pub fn resolve(ms: *const Modules, arena: Allocator, from: *const Module, written: []const u8) Allocator.Error!?Found {
        return ms.resolve_through(arena, from, written, 0);
    }

    // `aliases`: how many have been followed to get here, so one that names itself ends
    fn resolve_through(ms: *const Modules, arena: Allocator, from: *const Module, written: []const u8, aliases: usize) Allocator.Error!?Found {
        var at = from;
        var names = std.mem.splitScalar(u8, written, '.');
        var first = true;
        while (names.next()) |name| : (first = false) {
            const crossed = at != from;
            const rest = names.rest();
            if (at.imports.get(name)) |imported| {
                if (crossed and !imported.public) return .{ .problem = try hidden(arena, name, at) };
                at = ms.by_id(imported.id);
                if (names.peek() == null) return if (at.own_struct()) |own| .{ .structure = try at.qualify(
                    arena,
                    own,
                ) } else .{ .module = at };
                continue;
            }
            const d = at.decls.get(name) orelse {
                if (at.untranslated.get(name)) |why| {
                    return .{ .problem = try std.fmt.allocPrint(arena, "`{s}` from `{s}` can't be used yet: {s}", .{ name, at.path, why }) };
                }
                if (first) return null;
                // `Build.init`, for the `Build` in `Build.qu`
                if (at.own_struct()) |own| {
                    const method = try std.fmt.allocPrint(arena, "{s}.{s}", .{ own, name });
                    if (at.decls.contains(method)) return ms.resolve_through(arena, at, method, aliases);
                }
                return .{ .problem = try std.fmt.allocPrint(arena, "`{s}` declares no `{s}`", .{ at.path, name }) };
            };
            if (crossed and !d.public) return .{ .problem = try hidden(arena, name, at) };
            // What an alias names is found from its own file, with the rest of what's written after it
            if (d.kind == .alias) {
                if (aliases == max_aliases) return .{ .problem = try std.fmt.allocPrint(
                    arena,
                    "`{s}` is an alias that comes back to itself",
                    .{name},
                ) };
                const through = if (rest.len == 0) d.target else try std.fmt.allocPrint(arena, "{s}.{s}", .{ d.target, rest });
                return try ms.resolve_through(arena, at, through, aliases + 1) orelse .{
                    .problem = try std.fmt.allocPrint(arena, "`{s}` is an alias of `{s}`, which `{s}` doesn't declare", .{
                        name,
                        d.target,
                        at.path,
                    }),
                };
            }
            const qualified = try at.qualify(arena, name);
            if (rest.len == 0) return switch (d.kind) {
                .function => .{ .function = qualified },
                .structure => .{ .structure = qualified },
                .states => .{ .states = qualified },
                .bundle => .{ .bundle = qualified },
                .trait => .{ .trait = qualified },
                .effect => .{ .effect = qualified },
                .alias => unreachable,
            };
            if (d.kind != .structure or std.mem.indexOfScalar(u8, rest, '.') != null) {
                return .{ .problem = try std.fmt.allocPrint(arena, "`{s}` has no `{s}`", .{ name, rest }) };
            }
            const method = try std.fmt.allocPrint(arena, "{s}.{s}", .{ name, rest });
            const m = at.decls.get(method) orelse {
                return .{ .problem = try std.fmt.allocPrint(arena, "`{s}` has no method `{s}`", .{ name, rest }) };
            };
            if (crossed and !m.public) return .{ .problem = try hidden(arena, method, at) };
            return .{ .function = try at.qualify(arena, method) };
        }
        unreachable;
    }

    pub const Found = union(enum) {
        function: []const u8,
        structure: []const u8,
        states: []const u8,
        effect: []const u8,
        bundle: []const u8,
        trait: []const u8,
        module: *const Module,
        problem: []const u8,
    };

    // A type as written in `from`, with each struct in it named as it is across the program:
    // `own<*shapes.Point>` has `shapes.Point`, and `[2]Point` in `shapes.qu` has `shapes.Point` too
    pub fn resolve_type(ms: *const Modules, arena: Allocator, from: *const Module, written: []const u8, problem: *?[]const u8) Allocator.Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < written.len) {
            if (!is_name_char(written[i])) {
                try out.append(arena, written[i]);
                i += 1;
                continue;
            }
            var end = i;
            while (end < written.len and (is_name_char(written[end]) or written[end] == '.')) end += 1;
            const name = written[i..end];
            i = end;
            const found = try ms.resolve(arena, from, name) orelse {
                try out.appendSlice(arena, name);
                continue;
            };
            switch (found) {
                .structure => |qualified| try out.appendSlice(arena, qualified),
                .problem => |p| {
                    problem.* = p;
                    try out.appendSlice(arena, name);
                },
                // `List(i64)`: a function that makes a type, named as it is across the program
                .function => |qualified| try out.appendSlice(arena, if (i < written.len and written[i] == '(') qualified else name),
                .module, .states, .bundle, .trait, .effect => try out.appendSlice(arena, name),
            }
        }
        return out.items;
    }

    // Whether `from` may call `name` as it's named across the program
    pub fn visible(ms: *const Modules, from: *const Module, name: []const u8) bool {
        const owner = ms.owners.get(name) orelse return true;
        return owner.public or owner.module == from;
    }
};

const max_aliases = 16;

fn hidden(arena: Allocator, name: []const u8, m: *const Module) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "`{s}` isn't `pub` in `{s}`", .{ name, m.path });
}

fn is_name_char(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

pub const Loaded = union(enum) {
    modules: Modules,
    rejected: []const Diagnostic,
};

// Reads `path`, then every file it imports, and every file those import. A file is read once
// however many import it, and imports can go in circles, as in Zig.
pub fn load(arena: Allocator, io: Io, path: []const u8, tools: Tools) !Loaded {
    const src = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_size)) catch {
        return .{ .rejected = try arena.dupe(Diagnostic, &.{.{
            .message = try std.fmt.allocPrint(
                arena,
                "`{s}` can't be read",
                .{path},
            ),
        }}) };
    };
    return load_source(arena, io, path, src, tools);
}

pub fn load_source(arena: Allocator, io: Io, path: []const u8, src: []const u8, tools: Tools) !Loaded {
    if (try package_problem(arena, tools.packages)) |p| return .{
        .rejected = try arena.dupe(Diagnostic, &.{.{ .message = p }}),
    };
    var l: Loader = .{ .arena = arena, .io = io, .tools = tools };
    try l.list.append(arena, .{
        .id = "",
        .path = path,
        .src = src,
        .tree = try parse.parse(src),
        .package = .{ .name = "", .root = path },
    });
    var next: usize = 0;
    while (next < l.list.items.len) : (next += 1) {
        const m = &l.list.items[next];
        if (try parse.check(arena, m.tree, m.path, m.src)) |e| {
            try l.problems.append(arena, e);
            continue;
        }
        try collect_decls(arena, m, &l.problems);
        const root = m.tree.rootNode();
        var i: u32 = 0;
        while (root.namedChild(i)) |item| : (i += 1) {
            if (kind_is(item, "struct_literal")) try l.problem(
                m,
                item,
                "a value can't be on its own in a `.qu` file, which holds declarations",
            );
            if (kind_is(item, "import_declaration")) try l.import(next, item);
        }
    }
    if (l.problems.items.len > 0) {
        for (l.list.items) |m| m.tree.destroy();
        return .{ .rejected = l.problems.items };
    }
    var ms: Modules = .{ .list = l.list.items };
    try ms.collect_owners(arena);
    return .{ .modules = ms };
}

const max_size = 16 * 1024 * 1024;

// Whether `id` is `name`, or `name.something`
fn named_under(id: []const u8, name: []const u8) bool {
    return std.mem.startsWith(u8, id, name) and (id.len == name.len or id[name.len] == '.');
}

// What's wrong with `packages`, which each start the names of what they declare
fn package_problem(arena: Allocator, packages: []const Given) Allocator.Error!?[]const u8 {
    for (packages, 0..) |p, i| {
        const named = for (p.name) |c| {
            if (!is_name_char(c)) break false;
        } else p.name.len > 0 and !std.ascii.isDigit(p.name[0]);
        if (!named) return try std.fmt.allocPrint(arena, "a package can't be named `{s}`, which isn't a name", .{p.name});
        if (std.mem.eql(u8, p.name, "std")) return "a package can't be named `std`, which is the standard library's name";
        if (!std.mem.endsWith(u8, p.root, ".qu")) {
            return try std.fmt.allocPrint(arena, "the package `{s}` is given by its root file, and `{s}` isn't a `.qu` file", .{ p.name, p.root });
        }
        const known = p.into.len == 0 or for (packages) |other| {
            if (std.mem.eql(u8, p.into, other.name)) break true;
        } else false;
        if (!known) return try std.fmt.allocPrint(arena, "`{s}` is given to `{s}`, which isn't a package here", .{ p.name, p.into });
        // One can be given to many
        for (packages[0..i]) |other| if (std.mem.eql(u8, p.name, other.name) and !std.mem.eql(u8, p.root, other.root)) {
            return try std.fmt.allocPrint(arena, "two packages are named `{s}`: `{s}` and `{s}`", .{ p.name, other.root, p.root });
        };
    }
    return null;
}

const Loader = struct {
    arena: Allocator,
    io: Io,
    tools: Tools,
    list: std.ArrayList(Module) = .empty,
    problems: std.ArrayList(Diagnostic) = .empty,

    // Importing reads more files onto `list`, so the importing file is known by its index
    fn import(l: *Loader, index: usize, item: ts.Node) !void {
        const m = &l.list.items[index];
        const value = item.childByFieldName("value").?;
        const where = item;
        const how = m.text(value.childByFieldName("name").?);
        if (std.mem.eql(u8, how, "@cImport")) return l.c_import(index, item);
        const arg = value.childByFieldName("arguments").?.namedChild(0);
        if (!std.mem.eql(u8, how, "@import") or arg == null or !kind_is(arg.?, "string")) {
            return l.problem(m, where, "a file's top level can only name an import, as in `shapes = @import(\"shapes.qu\");`");
        }
        const written = m.text(arg.?);
        const relative = written[1 .. written.len - 1];
        if (std.mem.eql(u8, relative, "std")) {
            const package: Package = .{
                .name = "std",
                .root = try std.fs.path.join(l.arena, &.{ l.tools.std_dir, "std.qu" }),
            };
            const missing = try std.fmt.allocPrint(l.arena, "the standard library should be at `{s}`, but it can't be read", .{package.root});
            return l.open(index, item, package, package.root, missing);
        }
        if (!std.mem.endsWith(u8, relative, ".qu")) {
            for (l.tools.packages) |p| {
                if (!std.mem.eql(u8, p.into, m.package.name) or !std.mem.eql(u8, p.name, relative)) continue;
                const missing = try std.fmt.allocPrint(l.arena, "the package `{s}` should be at `{s}`, but it can't be read", .{ p.name, p.root });
                return l.open(index, item, .{ .name = p.name, .root = p.root }, p.root, missing);
            }
            return l.problem(m, where, try std.fmt.allocPrint(
                l.arena,
                "no package here is named `{s}`, and a file is imported by its path, like `@import(\"{s}.qu\")`",
                .{ relative, relative },
            ));
        }
        const path = try std.fs.path.join(l.arena, &.{ std.fs.path.dirname(m.path) orelse "", relative });
        const id = try m.package.id_of(l.arena, path) orelse {
            return l.problem(m, where, try std.fmt.allocPrint(
                l.arena,
                "`{s}` is outside the directory of the file being built, which imports can't reach",
                .{relative},
            ));
        };
        if (m.package.name.len == 0) {
            if (named_under(id, "std")) return l.problem(m, where, try std.fmt.allocPrint(
                l.arena,
                "`{s}` would be named `{s}`, but `std` is the standard library's name",
                .{ relative, id },
            ));
            for (l.tools.packages) |p| if (named_under(id, p.name)) return l.problem(m, where, try std.fmt.allocPrint(
                l.arena,
                "`{s}` would be named `{s}`, but `{s}` is a package's name",
                .{ relative, id, p.name },
            ));
        }
        return l.open(
            index,
            item,
            m.package,
            path,
            try std.fmt.allocPrint(l.arena, "`{s}` can't be read", .{relative}),
        );
    }

    // Reads `path` into `package`, unless an import read it already
    fn open(l: *Loader, index: usize, item: ts.Node, package: Package, path: []const u8, missing: []const u8) !void {
        const id = (try package.id_of(l.arena, path)).?;
        if (try l.imported(index, item, id)) return;
        const src = Io.Dir.cwd().readFileAlloc(l.io, path, l.arena, .limited(max_size)) catch {
            return l.problem(&l.list.items[index], item, missing);
        };
        try l.list.append(l.arena, .{
            .id = id,
            .path = path,
            .src = src,
            .tree = try parse.parse(src),
            .package = package,
        });
    }

    // `c = @cImport(@cInclude("stdio.h"), @cInclude("stdlib.h"));` is a namespace of what the
    // headers declare, named `<stdio.h, stdlib.h>` across the program. Files that import the same
    // headers share it.
    fn c_import(l: *Loader, index: usize, item: ts.Node) !void {
        const m = &l.list.items[index];
        const where = item;
        var headers: std.ArrayList([]const u8) = .empty;
        const args = item.childByFieldName("value").?.childByFieldName("arguments").?;
        var i: u32 = 0;
        while (args.namedChild(i)) |arg| : (i += 1) {
            if (kind_is(arg, "comment")) continue;
            try headers.append(l.arena, included(m, arg) orelse return l.problem(m, where, c_import_usage));
        }
        if (headers.items.len == 0) return l.problem(m, where, c_import_usage);
        const id = try std.fmt.allocPrint(l.arena, "<{s}>", .{try std.mem.join(l.arena, ", ", headers.items)});
        if (try l.imported(index, item, id)) return;
        switch (try cimport.translate(l.arena, l.tools.c_headers_dir, l.tools.include_dirs, headers.items)) {
            .failed => |why| return l.problem(m, where, try std.fmt.allocPrint(
                l.arena,
                "`{s}` can't be imported: {s}",
                .{ id, why },
            )),
            .source => |s| try l.list.append(l.arena, .{
                .id = id,
                .path = id,
                .src = s.src,
                .tree = try parse.parse(s.src),
                .package = m.package,
                .untranslated = s.untranslated,
                .headers = s.headers,
            }),
        }
    }

    // Names the namespace `id` in the importing file, and says whether it's been read already
    fn imported(l: *Loader, index: usize, item: ts.Node, id: []const u8) Allocator.Error!bool {
        const m = &l.list.items[index];
        try m.imports.put(l.arena, m.text(item.childByFieldName("name").?), .{
            .id = id,
            .public = item.childByFieldName("visibility") != null,
        });
        for (l.list.items) |other| {
            if (std.mem.eql(u8, other.id, id)) return true;
        }
        return false;
    }

    fn problem(l: *Loader, m: *const Module, at: ts.Node, message: []const u8) Allocator.Error!void {
        try problem_at(l.arena, &l.problems, m, at, message);
    }
};

const c_import_usage = "`@cImport` takes the headers to include, as in `@cImport(@cInclude(\"stdio.h\"))`";

// `@cInclude("stdio.h")`
fn included(m: *const Module, node: ts.Node) ?[]const u8 {
    if (!kind_is(node, "builtin_call") or !std.mem.eql(u8, m.text(node.childByFieldName("name").?), "@cInclude")) return null;
    const arg = node.childByFieldName("arguments").?.namedChild(0) orelse return null;
    if (!kind_is(arg, "string")) return null;
    const written = m.text(arg);
    return written[1 .. written.len - 1];
}

fn problem_at(arena: Allocator, problems: *std.ArrayList(Diagnostic), m: *const Module, at: ts.Node, message: []const u8) Allocator.Error!void {
    try problems.append(arena, .{ .message = message, .place = .of(m.path, m.src, at) });
}

fn collect_decls(arena: Allocator, m: *Module, problems: *std.ArrayList(Diagnostic)) Allocator.Error!void {
    const root = m.tree.rootNode();
    var names: std.StringHashMapUnmanaged(void) = .empty;
    var effects: std.ArrayList(struct { name: []const u8, public: bool, at: ts.Node }) = .empty;
    var i: u32 = 0;
    while (root.namedChild(i)) |item| : (i += 1) {
        const public = item.childByFieldName("visibility") != null;
        const name_node = item.childByFieldName("name") orelse continue;
        const name = m.text(name_node);
        if (names.contains(name)) {
            try problem_at(
                arena,
                problems,
                m,
                name_node,
                try std.fmt.allocPrint(arena, "`{s}` is declared twice", .{name}),
            );
        }
        try names.put(arena, name, {});
        if (kind_is(item, "function_declaration") or kind_is(item, "extern_function")) {
            try m.decls.put(arena, name, .{ .kind = .function, .public = public });
            if (named_effect(m, item)) |effect| try effects.append(arena, .{
                .name = effect,
                .public = public,
                .at = name_node,
            });
        } else if (kind_is(item, "struct_declaration") or kind_is(item, "enum_declaration") or kind_is(item, "union_declaration")) {
            try m.decls.put(arena, name, .{ .kind = .structure, .public = public });
            var j: u32 = 0;
            while (item.namedChild(j)) |member| : (j += 1) {
                if (!kind_is(member, "function_declaration")) continue;
                const method = try std.fmt.allocPrint(arena, "{s}.{s}", .{ name, m.text(member.childByFieldName("name").?) });
                try m.decls.put(arena, method, .{ .kind = .function, .public = member.childByFieldName("visibility") != null });
            }
        } else if (kind_is(item, "states_declaration")) {
            try m.decls.put(arena, name, .{ .kind = .states, .public = public });
        } else if (kind_is(item, "bundle_declaration")) {
            try m.decls.put(arena, name, .{ .kind = .bundle, .public = public });
        } else if (kind_is(item, "trait_declaration")) {
            try m.decls.put(arena, name, .{ .kind = .trait, .public = public });
        } else if (kind_is(item, "alias_declaration")) {
            try m.decls.put(arena, name, .{
                .kind = .alias,
                .public = public,
                .target = m.text(item.childByFieldName("value").?),
            });
        }
    }
    // An effect may have several definitions, and is public if one of them is. One of them can be
    // `fn log(...) -> void: [effect]`, named after its function.
    for (effects.items) |e| {
        const d = try m.decls.getOrPut(arena, e.name);
        if (!d.found_existing) {
            d.value_ptr.* = .{ .kind = .effect, .public = e.public };
        } else switch (d.value_ptr.kind) {
            .effect => d.value_ptr.public = d.value_ptr.public or e.public,
            .function => {},
            .structure, .states, .bundle, .trait, .alias => try problem_at(
                arena,
                problems,
                m,
                e.at,
                try std.fmt.allocPrint(arena, "`{s}` is declared twice", .{e.name}),
            ),
        }
    }
}

// `log` in `-> void: effect<log>`
fn named_effect(m: *const Module, function: ts.Node) ?[]const u8 {
    const effects = function.childByFieldName("return").?.childByFieldName("call_effects") orelse return null;
    if (kind_is(effects, "effect")) return effect_argument(m, effects);
    var i: u32 = 0;
    while (effects.namedChild(i)) |e| : (i += 1) {
        if (effect_argument(m, e)) |name| return name;
    }
    return null;
}

fn effect_argument(m: *const Module, effect: ts.Node) ?[]const u8 {
    const name = effect.childByFieldName("name") orelse return null;
    if (!std.mem.eql(u8, m.text(name), "effect")) return null;
    const arguments = effect.namedChild(1) orelse return null;
    const arg = arguments.namedChild(0) orelse return null;
    return m.text(spread_effect(m, arg) orelse arg);
}

pub fn spread_effect(m: *const Module, arg: ts.Node) ?ts.Node {
    const name = arg.childByFieldName("name") orelse return null;
    if (!std.mem.eql(u8, m.text(name), "spreads")) return null;
    return (arg.namedChild(1) orelse return null).namedChild(0);
}

fn kind_is(node: ts.Node, name: []const u8) bool {
    return std.mem.eql(u8, node.kind(), name);
}
