const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const ts = @import("tree-sitter");
const parse = @import("parse.zig");

pub const Module = struct {
    id: []const u8,
    path: []const u8, // as messages show it
    src: []const u8,
    tree: *ts.Tree,
    imports: std.StringArrayHashMapUnmanaged(Import) = .empty, // `const shapes = @import(...)`
    decls: std.StringArrayHashMapUnmanaged(Decl) = .empty, // top-level functions and structs, and methods as `Point.area`

    pub const Import = struct { id: []const u8, public: bool };
    pub const Decl = struct { kind: enum { function, structure }, public: bool };

    pub fn qualify(m: *const Module, arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
        if (m.id.len == 0) return name;
        return std.fmt.allocPrint(arena, "{s}.{s}", .{ m.id, name });
    }

    // What `node` says in this file
    pub fn text(m: *const Module, node: ts.Node) []const u8 {
        return m.src[node.startByte()..node.endByte()];
    }
};

pub const Modules = struct {
    list: []const Module,
    // Every function, struct and method by its name across the program, to tell whether a file other
    // than its own may use it
    owners: std.StringArrayHashMapUnmanaged(Owner) = .empty,

    pub const Owner = struct { module: *const Module, public: bool };

    // One file that imports nothing for tests, and for looking at a file on its own
    pub fn single(arena: Allocator, path: []const u8, src: []const u8, tree: *ts.Tree) Allocator.Error!Modules {
        const list = try arena.alloc(Module, 1);
        list[0] = .{ .id = "", .path = path, .src = src, .tree = tree };
        var problems: std.ArrayList([]const u8) = .empty;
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
        var at = from;
        var names = std.mem.splitScalar(u8, written, '.');
        var first = true;
        while (names.next()) |name| : (first = false) {
            const crossed = at != from;
            const rest = names.rest();
            if (at.imports.get(name)) |imported| {
                if (crossed and !imported.public) return .{ .problem = try hidden(arena, name, at) };
                at = ms.by_id(imported.id);
                if (names.peek() == null) return .{ .module = at };
                continue;
            }
            const d = at.decls.get(name) orelse {
                if (first) return null;
                return .{ .problem = try std.fmt.allocPrint(arena, "`{s}` declares no `{s}`", .{ at.path, name }) };
            };
            if (crossed and !d.public) return .{ .problem = try hidden(arena, name, at) };
            const qualified = try at.qualify(arena, name);
            if (rest.len == 0) return if (d.kind == .function) .{ .function = qualified } else .{ .structure = qualified };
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
                .function, .module => try out.appendSlice(arena, name),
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

fn hidden(arena: Allocator, name: []const u8, m: *const Module) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "`{s}` isn't `pub` in `{s}`", .{ name, m.path });
}

fn is_name_char(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

pub const Loaded = union(enum) {
    modules: Modules,
    rejected: []const []const u8,
};

// Reads `path`, then every file it imports, and every file those import. A file is read once
// however many import it, and imports can go in circles, as in Zig.
pub fn load(arena: Allocator, io: Io, path: []const u8) !Loaded {
    var list: std.ArrayList(Module) = .empty;
    var problems: std.ArrayList([]const u8) = .empty;
    const root_dir = std.fs.path.dirname(path) orelse "";
    try list.append(arena, try read(arena, io, path, "") orelse return .{
        .rejected = &.{try std.fmt.allocPrint(arena, "{s}: can't be read", .{path})},
    });
    var next: usize = 0;
    while (next < list.items.len) : (next += 1) {
        const m = &list.items[next];
        if (parse.syntax_error(m.tree)) |e| {
            try problems.append(arena, try std.fmt.allocPrint(arena, "{s}:{f}", .{ m.path, e }));
            continue;
        }
        try collect_decls(arena, m, &problems);
        const root = m.tree.rootNode();
        var i: u32 = 0;
        while (root.namedChild(i)) |item| : (i += 1) {
            if (kind_is(item, "import_declaration")) try import(
                arena,
                io,
                &list,
                &problems,
                root_dir,
                next,
                item,
            );
        }
    }
    if (problems.items.len > 0) {
        for (list.items) |m| m.tree.destroy();
        return .{ .rejected = problems.items };
    }
    var ms: Modules = .{ .list = list.items };
    try ms.collect_owners(arena);
    return .{ .modules = ms };
}

fn import(arena: Allocator, io: Io, list: *std.ArrayList(Module), problems: *std.ArrayList([]const u8), root_dir: []const u8, index: usize, item: ts.Node) !void {
    const m = &list.items[index];
    const value = item.childByFieldName("value").?;
    const where = item.startPoint();
    const arg = value.childByFieldName("arguments").?.namedChild(0);
    if (!std.mem.eql(u8, m.text(value.childByFieldName("name").?), "@import") or arg == null or !kind_is(arg.?, "string")) {
        return problem_at(
            arena,
            problems,
            m,
            where,
            "a file's top level can only name an import, as in `const shapes = @import(\"shapes.qu\");`",
        );
    }
    const written = m.text(arg.?);
    const relative = written[1 .. written.len - 1];
    if (!std.mem.endsWith(u8, relative, ".qu")) {
        return problem_at(
            arena,
            problems,
            m,
            where,
            try std.fmt.allocPrint(arena, "only files can be imported for now, like `@import(\"{s}.qu\")`", .{relative}),
        );
    }
    const path = try std.fs.path.join(arena, &.{ std.fs.path.dirname(m.path) orelse "", relative });
    const from_root = try std.fs.path.relativeAlloc(arena, "/", null, root_dir, path);
    if (std.mem.startsWith(u8, from_root, "..") or std.fs.path.isAbsolute(from_root)) {
        return problem_at(
            arena,
            problems,
            m,
            where,
            try std.fmt.allocPrint(
                arena,
                "`{s}` is outside the directory of the file being built, which imports can't reach",
                .{relative},
            ),
        );
    }
    // The file being built may be imported too, and is still the empty namespace
    const id = if (std.mem.eql(u8, from_root, std.fs.path.basename(list.items[0].path)))
        ""
    else
        try std.mem.replaceOwned(u8, arena, from_root[0 .. from_root.len - 3], "/", ".");
    const alias = m.text(item.childByFieldName("name").?);
    try list.items[index].imports.put(arena, alias, .{ .id = id, .public = item.childByFieldName("visibility") != null });
    for (list.items) |other| {
        if (std.mem.eql(u8, other.id, id)) return;
    }
    const imported = try read(arena, io, path, id) orelse {
        return problem_at(
            arena,
            problems,
            &list.items[index],
            where,
            try std.fmt.allocPrint(arena, "`{s}` can't be read", .{relative}),
        );
    };
    try list.append(arena, imported);
}

fn problem_at(arena: Allocator, problems: *std.ArrayList([]const u8), m: *const Module, at: ts.Point, message: []const u8) Allocator.Error!void {
    try problems.append(arena, try std.fmt.allocPrint(arena, "{s}:{d}:{d}: {s}", .{ m.path, at.row + 1, at.column + 1, message }));
}

fn read(arena: Allocator, io: Io, path: []const u8, id: []const u8) !?Module {
    const src = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(16 * 1024 * 1024)) catch return null;
    return .{ .id = id, .path = path, .src = src, .tree = try parse.parse(src) };
}

fn collect_decls(arena: Allocator, m: *Module, problems: *std.ArrayList([]const u8)) Allocator.Error!void {
    const root = m.tree.rootNode();
    var names: std.StringHashMapUnmanaged(void) = .empty;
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
                name_node.startPoint(),
                try std.fmt.allocPrint(arena, "`{s}` is declared twice", .{name}),
            );
        }
        try names.put(arena, name, {});
        if (kind_is(item, "function_declaration") or kind_is(item, "extern_function")) {
            try m.decls.put(arena, name, .{ .kind = .function, .public = public });
        } else if (kind_is(item, "struct_declaration")) {
            try m.decls.put(arena, name, .{ .kind = .structure, .public = public });
            var j: u32 = 0;
            while (item.namedChild(j)) |member| : (j += 1) {
                if (!kind_is(member, "function_declaration")) continue;
                const method = try std.fmt.allocPrint(arena, "{s}.{s}", .{ name, m.text(member.childByFieldName("name").?) });
                try m.decls.put(arena, method, .{ .kind = .function, .public = member.childByFieldName("visibility") != null });
            }
        }
    }
}

fn kind_is(node: ts.Node, name: []const u8) bool {
    return std.mem.eql(u8, node.kind(), name);
}
