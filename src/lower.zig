const std = @import("std");
const ts = @import("tree-sitter");
const syntax = @import("syntax.zig");
const modules = @import("modules.zig");

const Diagnostic = @import("report.zig").Diagnostic;
const Place = @import("report.zig").Place;
const Allocator = std.mem.Allocator;
const Effect = syntax.Effect;
const Param = syntax.Param;
const Arg = syntax.Arg;
const Call = syntax.Call;
const Stmt = syntax.Stmt;
const FnDecl = syntax.FnDecl;
const Expr = syntax.Expr;
const Local = syntax.Local;
const StructDecl = syntax.StructDecl;
const Use = syntax.Use;
const Case = syntax.OnError.Case;

const io_type = "std.io.Io";
const build_type = "std.Build.Build";
const future_type = "std.io.Future";

pub const Program = struct {
    structs: []const StructDecl,
    machines: []const syntax.Machine,
    fns: []const FnDecl,
    diagnostics: []const Diagnostic,
    warnings: []const Diagnostic = &.{},
    instances: []const Instance = &.{},
    instance_calls: std.array_hash_map.String(InstanceCall) = .empty,
    made_types: []const MadeType = &.{},
    // `List(i64)` written as a call, as in `alloc.create(List(i64))`, by `call_key`: the struct it names
    made_names: std.array_hash_map.String([]const u8) = .empty,
};

// `place` is what first named it, in the program rather than in another copy.
pub const MadeType = struct { name: []const u8, node: ts.Node, bindings: []const Binding, place: Place };

// A generic function compiled for some types: `max<Point>`, from `fn max(T: [type, Ordered], ...)`
pub const Instance = struct { name: []const u8, node: ts.Node, bindings: []const Binding, place: Place };
pub const Binding = struct { param: []const u8, type: []const u8 };

// A call to a copy of a generic function: which copy, and which arguments were the types
pub const InstanceCall = struct { name: []const u8, types: []const usize };

// A call, named by the function it's in and where it is, since one call in a generic function can
// call a different copy in each of its own
pub fn call_key(arena: Allocator, in: []const u8, path: []const u8, at: u32) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "{s}|{s}:{d}", .{ in, path, at });
}

// Every file's functions and structs, named as they are across the program. Names and effects are
// slices of the sources, so the trees can be destroyed afterwards.
pub fn lower(arena: Allocator, ms: *const modules.Modules) Allocator.Error!Program {
    return lower_with(arena, ms, true);
}

// `places`: whether bodies say where each statement is, which tests that compare them leave out
pub fn lower_with(arena: Allocator, ms: *const modules.Modules, places: bool) Allocator.Error!Program {
    const spans = try arena.create(syntax.Spans);
    spans.* = .empty;
    var l: Lowerer = .{
        .arena = arena,
        .modules = ms,
        .spans = spans,
        .places = places,
    };
    try l.types.put(l.arena, syntax.allocator_type, {});
    for (ms.list) |m| try l.check_brackets(m.tree.rootNode());
    for (ms.list) |m| try l.collect_bundles(m.tree.rootNode());
    for (ms.list) |m| try l.collect_types(m.tree.rootNode());
    for (ms.list) |m| try l.collect_structs(m.tree.rootNode());
    var structs: std.ArrayList(StructDecl) = .empty;
    var machines: std.ArrayList(syntax.Machine) = .empty;
    var fns: std.ArrayList(FnDecl) = .empty;
    for (ms.list) |m| try lower_file(&l, m.tree.rootNode(), &structs, &machines, &fns);
    // Each copy of a generic function is lowered once something calls it, in that order, and may call
    // more. So is each method of a struct a function makes, and they may name more such structs.
    var next: usize = 0;
    var next_made: usize = 0;
    var next_method: usize = 0;
    while (next < l.pending.items.len or next_made < l.made_types.items.len or next_method < l.called_methods.items.len) {
        if (next < l.pending.items.len) {
            const instance = l.instances.get(l.pending.items[next]).?;
            next += 1;
            l.subst.clearRetainingCapacity();
            for (instance.bindings) |b| try l.subst.put(arena, b.param, b.type);
            l.naming = instance.name;
            l.needed_by = instance.place;
            var copy = try l.function(instance.node, null);
            copy.made = true;
            try fns.append(arena, copy);
            l.naming = null;
            continue;
        }
        if (next_made < l.made_types.items.len) {
            const made = l.made_types.items[next_made];
            next_made += 1;
            l.subst.clearRetainingCapacity();
            for (made.bindings) |b| try l.subst.put(arena, b.param, b.type);
            l.needed_by = made.place;
            var fields: std.ArrayList(syntax.StructField) = .empty;
            var j: u32 = 0;
            while (made.node.namedChild(j)) |member| : (j += 1) {
                if (kind(member) == .field_declaration) try fields.append(arena, try l.struct_field(member));
            }
            try structs.append(arena, .{
                .name = made.name,
                .fields = fields.items,
                .effects = try l.field_effects(made.node, "effects"),
                .module = l.modules.of(made.node).id,
                .place = made.place,
            });
            continue;
        }
        const method = l.made_methods.get(l.called_methods.items[next_method]).?;
        next_method += 1;
        const made = l.made_types.items[method.made];
        l.subst.clearRetainingCapacity();
        for (made.bindings) |b| try l.subst.put(arena, b.param, b.type);
        l.needed_by = made.place;
        var copy = try l.function(method.node, made.name);
        copy.made = true;
        try fns.append(arena, copy);
    }
    l.subst.clearRetainingCapacity();
    // An allocator refers to what allocates, so to the checker it holds a `&` that can't be named
    try structs.append(arena, .{ .name = syntax.allocator_type, .fields = &.{.{
        .name = syntax.allocator_state,
        .effects = &.{.{ .name = "ref", .args = &.{"u8"} }},
    }} });
    try fns.appendSlice(arena, l.builtins.values());
    try structs.appendSlice(arena, l.futures.items);
    return .{
        .structs = structs.items,
        .machines = machines.items,
        .fns = fns.items,
        .diagnostics = l.diagnostics.items,
        .warnings = l.warnings.items,
        .instances = l.instances.values(),
        .instance_calls = l.instance_calls,
        .made_types = l.made_types.items,
        .made_names = l.made_names,
    };
}

fn lower_file(
    l: *Lowerer,
    root: ts.Node,
    structs: *std.ArrayList(StructDecl),
    machines: *std.ArrayList(syntax.Machine),
    fns: *std.ArrayList(FnDecl),
) Allocator.Error!void {
    const arena = l.arena;
    var i: u32 = 0;
    while (root.namedChild(i)) |item| : (i += 1) {
        switch (kind(item)) {
            .extern_function => {
                var f = try l.signature(item);
                f.name = try l.global(item);
                f.place = l.declared_at(item);
                // Linked by the name C knows it by, whatever file declares it
                f.link_name = l.text(item.childByFieldName("name").?);
                try fns.append(arena, f);
            },
            .function_declaration => {
                const name = try l.global(item);
                if (!l.generics.contains(name) and !l.type_fns.contains(name)) try fns.append(arena, try l.function(item, null));
            },
            .struct_declaration => {
                const owner = try l.global(item);
                var fields: std.ArrayList(syntax.StructField) = .empty;
                var j: u32 = 0;
                while (item.namedChild(j)) |member| : (j += 1) {
                    switch (kind(member)) {
                        .field_declaration => try fields.append(arena, try l.struct_field(member)),
                        .function_declaration => if (l.is_generic(member)) {
                            try l.report(member.childByFieldName("name").?, try std.fmt.allocPrint(
                                arena,
                                "`{s}` is a method, which can't take a type yet",
                                .{
                                    try l.qualified(owner, l.text(member.childByFieldName("name").?)),
                                },
                            ));
                        } else try fns.append(arena, try l.function(member, owner)),
                        else => {},
                    }
                }
                try structs.append(arena, .{
                    .name = owner,
                    .fields = fields.items,
                    .effects = try l.field_effects(item, "effects"),
                    .module = l.modules.of(item).id,
                    .place = l.declared_at(item),
                });
            },
            .enum_declaration, .union_declaration => {
                const owner = try l.global(item);
                var j: u32 = 0;
                while (item.namedChild(j)) |member| : (j += 1) {
                    if (kind(member) != .function_declaration) continue;
                    if (l.is_generic(member)) {
                        try l.report(member.childByFieldName("name").?, try std.fmt.allocPrint(
                            arena,
                            "`{s}` is a method, which can't take a type yet",
                            .{try l.qualified(owner, l.text(member.childByFieldName("name").?))},
                        ));
                    } else try fns.append(arena, try l.function(member, owner));
                }
                if (l.kinds.get(owner)) |decl| try structs.append(arena, decl);
            },
            .states_declaration => {
                var states: std.ArrayList(syntax.Machine.State) = .empty;
                var j: u32 = 0;
                while (item.namedChild(j)) |member| : (j += 1) {
                    if (kind(member) != .state) continue;
                    try states.append(arena, .{
                        .name = l.text(member.childByFieldName("name").?),
                        .effects = try l.field_effects(member, "effects"),
                    });
                }
                try machines.append(arena, .{
                    .name = try l.global(item),
                    .states = states.items,
                    .place = l.declared_at(item),
                });
            },
            else => {},
        }
    }
}

// The tree-sitter node kinds lowering tells apart; every other kind is `other`
const Kind = enum {
    extern_function,
    import_declaration,
    function_declaration,
    struct_declaration,
    enum_declaration,
    union_declaration,
    union_field,
    variant,
    enum_literal,
    states_declaration,
    bundle_declaration,
    trait_declaration,
    trait_method,
    parameter,
    state,
    field_declaration,
    declaration,
    expression_statement,
    assignment,
    if_statement,
    while_statement,
    for_statement,
    break_statement,
    continue_statement,
    return_statement,
    block,
    identifier,
    self,
    integer,
    float,
    string,
    char,
    boolean,
    null,
    error_value,
    comment,
    field_expression,
    builtin_call,
    arguments,
    field_initializer,
    binary_expression,
    unary_expression,
    parenthesized_expression,
    struct_literal,
    array_literal,
    index_expression,
    dereference_expression,
    borrow_expression,
    call_expression,
    try_expression,
    catch_expression,
    orelse_expression,
    switch_expression,
    switch_statement,
    if_expression,
    struct_expression,
    switch_arm,
    bare_assignment,
    negative,
    transition,
    offset,
    undefined,
    arm_return,
    arm_break,
    arm_continue,
    range,
    effect,
    nullable_marker,
    irrevocable_marker,
    mutable,
    other,
};

fn kind(node: ts.Node) Kind {
    return std.meta.stringToEnum(Kind, node.kind()) orelse .other;
}

// `arena`: an allocator whose memory is borrowed from it, `[Allocator, arena]`
const Var = struct { type: []const u8, is_ref: bool, arena: bool = false };

const Receiver = struct { type: ?[]const u8, kind: Arg.Kind };

const Catching = struct { name: []const u8, caught: Stmt.Caught };

const MadeMethod = struct { node: ts.Node, made: usize, called: bool = false };

const Lowerer = struct {
    arena: Allocator,
    modules: *const modules.Modules,
    diagnostics: std.ArrayList(Diagnostic) = .empty,
    types: std.array_hash_map.String(void) = .empty,
    receivers: std.array_hash_map.String(?Receiver) = .empty,
    vars: std.array_hash_map.String(Var) = .empty,
    locals: std.ArrayList(Local) = .empty,
    uses: std.ArrayList(Use) = .empty,
    used_at: std.ArrayList(Place) = .empty,
    spans: *syntax.Spans,
    places: bool,
    place: ?Place = null, // the statement being lowered
    needed_by: ?Place = null, // what in the program first needed the copy being lowered
    captures: std.ArrayList(FnDecl.Captured) = .empty,
    loop_depth: u32 = 0,
    builtins: std.array_hash_map.String(FnDecl) = .empty,
    defaulted: std.array_hash_map.String(void) = .empty,
    always_owned: std.array_hash_map.String(void) = .empty, // `File = struct: own { ... }`
    signatures: std.array_hash_map.String(FnDecl) = .empty, // each function declared at the top of a file
    futures: std.ArrayList(StructDecl) = .empty, // `std.io.Future(fetch)`, for each function started on its own
    unstartable: std.array_hash_map.String(void) = .empty, // each call that can't be started, said once, and its future
    signing: std.StringHashMapUnmanaged(void) = .empty, // functions whose signatures are being read early
    warnings: std.ArrayList(Diagnostic) = .empty,
    fields: std.array_hash_map.String([]const syntax.StructField) = .empty,
    kinds: std.array_hash_map.String(syntax.StructDecl) = .empty, // enums and unions, as they're declared
    undeclared: std.array_hash_map.String(void) = .empty, // where each name that isn't declared was reported
    in_scope: std.array_hash_map.String([]const u8) = .empty, // as written -> as the compiler names it
    declared: std.array_hash_map.String(u32) = .empty, // how many declarations of each name the function has
    renamed: std.AutoArrayHashMapUnmanaged(u32, []const u8) = .empty, // where a name is declared -> its name
    catching: std.ArrayList(Catching) = .empty,
    defining: bool = false, // lowering an effect definition, which only runs at compile time
    expanding: std.ArrayList([]const u8) = .empty, // the bundles being put in an effect list, innermost last
    bundles: std.array_hash_map.String(ts.Node) = .empty, // "storage" -> `storage = [db, log];`
    traits: std.array_hash_map.String(ts.Node) = .empty, // "Ordered" -> `Ordered = trait { ... };`
    generics: std.array_hash_map.String(ts.Node) = .empty, // "max" -> `fn max(T: [type, Ordered], ...)`
    type_fns: std.array_hash_map.String(ts.Node) = .empty, // "List" -> `fn List(T: type) -> type { ... }`
    made_types: std.ArrayList(MadeType) = .empty, // in the order they're first named
    made_names: std.array_hash_map.String([]const u8) = .empty,
    // "List(i64).append" -> its declaration, lowered once something calls it, as a generic function's copy is
    made_methods: std.array_hash_map.String(MadeMethod) = .empty,
    called_methods: std.ArrayList([]const u8) = .empty,
    methods: std.array_hash_map.String(ts.Node) = .empty, // "Point.less" -> its declaration
    returning: std.array_hash_map.String([]const Effect) = .empty, // "make" -> what it returns, for methods called on it
    // While a copy of a generic function is lowered: "T" -> "Point", and its name
    subst: std.array_hash_map.String([]const u8) = .empty,
    naming: ?[]const u8 = null,
    current: []const u8 = "", // the function being lowered
    instances: std.array_hash_map.String(Instance) = .empty,
    pending: std.ArrayList([]const u8) = .empty,
    instance_calls: std.array_hash_map.String(InstanceCall) = .empty,
    step: ?[]const Stmt = null, // `while (...) : (i += 1)`: what the innermost loop runs after a pass and on `continue`

    // A name declared in another block before is renamed `x#1`, so each declaration has its own
    fn text(l: *Lowerer, node: ts.Node) []const u8 {
        const written = l.modules.text(node);
        if (kind(node) != .identifier or !names_a_value(node)) return written;
        return l.in_scope.get(written) orelse written;
    }

    fn report(l: *Lowerer, node: ts.Node, message: []const u8) Allocator.Error!void {
        const place = l.modules.place(node);
        // The types system's view of an expression is made more than once
        for (l.diagnostics.items) |old| {
            if (old.place.?.start == place.start and eql(old.place.?.path, place.path) and eql(old.message, message)) return;
        }
        try l.diagnostics.append(l.arena, .{ .message = message, .place = place });
    }

    // Where a declaration is, by its name when it has one
    fn declared_at(l: *Lowerer, node: ts.Node) Place {
        return l.modules.place(node.childByFieldName("name") orelse node);
    }

    // Without brackets, `-> T out<self>` would look like it returns two things
    fn check_brackets(l: *Lowerer, node: ts.Node) Allocator.Error!void {
        var effects: std.ArrayList([]const u8) = .empty;
        var first: ?ts.Node = null;
        var i: u32 = 0;
        while (node.namedChild(i)) |child| : (i += 1) {
            const field = node.fieldNameForNamedChild(i) orelse "";
            if (kind(child) == .effect and (eql(field, "effects") or eql(field, "value"))) {
                if (first == null) first = child;
                try effects.append(l.arena, l.text(child));
            }
            try l.check_brackets(child);
        }
        if (effects.items.len < 2) return;
        try l.report(first.?, try std.fmt.allocPrint(
            l.arena,
            "more than one effect goes in brackets: `[{s}]`",
            .{try std.mem.join(l.arena, ", ", effects.items)},
        ));
    }

    fn global(l: *Lowerer, item: ts.Node) Allocator.Error![]const u8 {
        return l.modules.of(item).qualify(l.arena, l.text(item.childByFieldName("name").?));
    }

    // `Point` or `shapes.Point`, as it's named across the program
    fn struct_named(l: *Lowerer, node: ts.Node) Allocator.Error!?[]const u8 {
        if (kind(node) == .call_expression) return l.made_by_call(node);
        if (kind(node) != .identifier and kind(node) != .field_expression) return null;
        if (kind(node) == .identifier) if (l.subst.get(l.text(node))) |t| return if (l.types.contains(t)) t else null;
        const found = try l.modules.resolve(l.arena, l.modules.of(node), l.text(node)) orelse return null;
        return switch (found) {
            .structure => |name| name,
            .problem => |p| {
                try l.report(node, p);
                return null;
            },
            else => null,
        };
    }

    // `area`, `shapes.area`, `Point.new`, `shapes.Point.new`. Null when it doesn't start with a
    // top-level name, so it's a method called on a value.
    fn function_named(l: *Lowerer, node: ts.Node) Allocator.Error!?Named {
        if (kind(node) != .identifier and kind(node) != .field_expression) return null;
        // `T.less` in a copy made for `Point` is `Point.less`
        if (kind(node) == .field_expression) {
            const object = node.childByFieldName("value").?;
            // `List(i64).init`: a function of the struct a function made
            const owner = if (kind(object) == .identifier) l.subst.get(l.text(object)) else if (kind(object) == .call_expression) try l.made_by_call(object) else null;
            if (owner) |t| {
                const method = l.text(node.childByFieldName("field").?);
                const name = try l.qualified(t, method);
                if (!l.receivers.contains(name)) return .{ .problem = try std.fmt.allocPrint(
                    l.arena,
                    "`{s}` has no method `{s}`",
                    .{ t, method },
                ) };
                return .{ .name = name };
            }
        }
        if (kind(node) == .field_expression and !is_path(node.childByFieldName("value").?)) return null;
        const found = try l.modules.resolve(l.arena, l.modules.of(node), l.text(node)) orelse return null;
        return switch (found) {
            .function => |name| .{ .name = name },
            .problem => |p| .{ .problem = p },
            .structure, .module, .states, .bundle, .trait, .effect => .{ .problem = try std.fmt.allocPrint(
                l.arena,
                "`{s}` isn't a function",
                .{l.text(node)},
            ) },
        };
    }

    const Named = union(enum) { name: []const u8, problem: []const u8 };

    // `List(i64)` written as a call, as the struct it names
    fn made_by_call(l: *Lowerer, node: ts.Node) Allocator.Error!?[]const u8 {
        const callee = node.childByFieldName("function").?;
        if (!is_path(callee)) return null;
        const found = try l.modules.resolve(l.arena, l.modules.of(node), l.text(callee)) orelse return null;
        if (found != .function or !l.type_fns.contains(found.function)) return null;
        const name = try l.typed(node, l.text(node));
        try l.made_names.put(l.arena, try call_key(l.arena, l.current, l.modules.of(node).path, node.startByte()), name);
        return name;
    }

    // A type as written where `node` is, with its structs named as they are across the program
    fn typed(l: *Lowerer, node: ts.Node, written: []const u8) Allocator.Error![]const u8 {
        var problem: ?[]const u8 = null;
        const resolved = try l.modules.resolve_type(l.arena, l.modules.of(node), written, &problem);
        if (problem) |p| try l.report(node, p);
        const substituted = try replaced(l.arena, resolved, &l.subst);
        if (std.mem.indexOfScalar(u8, substituted, '(') == null) return substituted;
        return l.made_in(node, substituted);
    }

    // `List(i64)` where a type is written, as the struct `List` makes for `i64`. Each one is made the
    // first time it's named, and the types it's given may be made too: `List(List(u8))`.
    fn made_in(l: *Lowerer, node: ts.Node, written: []const u8) Allocator.Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (std.mem.indexOfScalarPos(u8, written, i, '(')) |open| {
            var start = open;
            while (start > i and (is_name_char(written[start - 1]) or written[start - 1] == '.')) start -= 1;
            try out.appendSlice(l.arena, written[i..start]);
            var args: std.ArrayList([]const u8) = .empty;
            var depth: usize = 0;
            var from = open + 1;
            var close = open;
            while (close < written.len) : (close += 1) {
                switch (written[close]) {
                    '(', '<', '[' => depth += 1,
                    ')', '>', ']' => {
                        depth -= 1;
                        if (depth == 0) break;
                    },
                    ',' => if (depth == 1) {
                        try args.append(l.arena, try l.made_in(node, std.mem.trim(u8, written[from..close], " ")));
                        from = close + 1;
                    },
                    else => {},
                }
            }
            try args.append(
                l.arena,
                try l.made_in(node, std.mem.trim(u8, written[from..@min(close, written.len)], " ")),
            );
            try out.appendSlice(l.arena, try l.make_type(node, written[start..open], args.items));
            i = @min(close + 1, written.len);
        }
        try out.appendSlice(l.arena, written[i..]);
        return out.items;
    }

    // The struct `name` makes for `args`, named `List(i64)` across the program. Its fields, methods and
    // what they return are known as soon as it's made; each method is lowered once something calls it.
    fn make_type(l: *Lowerer, node: ts.Node, name: []const u8, written: []const []const u8) Allocator.Error![]const u8 {
        // `List(File)` holds `~File`s when every `File` needs cleanup
        const args = try l.arena.dupe([]const u8, written);
        for (args) |*a| if (l.always_owned.contains(a.*)) {
            a.* = try std.fmt.allocPrint(l.arena, "~{s}", .{a.*});
        };
        const made_name = try std.fmt.allocPrint(
            l.arena,
            "{s}({s})",
            .{ name, try std.mem.join(l.arena, ", ", args) },
        );
        if (l.types.contains(made_name)) return made_name;
        if (eql(name, future_type)) {
            if (args.len != 1) {
                try l.report(node, "`std.io.Future` is given the function its call runs, such as `std.io.Future(fetch)`");
                return made_name;
            }
            const f = try l.started_function(node, args[0]) orelse {
                try l.unstartable.put(l.arena, made_name, {});
                return made_name;
            };
            return try l.future_of(f);
        }
        const decl = l.type_fns.get(name) orelse {
            try l.report(node, try std.fmt.allocPrint(l.arena, "`{s}` isn't a function that makes a type", .{name}));
            return made_name;
        };
        const made_struct = struct_made_by(decl) orelse {
            try l.report(decl.childByFieldName("name").?, try std.fmt.allocPrint(
                l.arena,
                "`{s}` returns `type`, so its body is `return struct {{ ... }};`, or another type a function makes",
                .{name},
            ));
            return made_name;
        };
        var declared_params: std.ArrayList(ts.Node) = .empty;
        const declared = decl.childByFieldName("parameters").?;
        var i: u32 = 0;
        while (declared.namedChild(i)) |p| : (i += 1) {
            if (kind(p) == .parameter) try declared_params.append(l.arena, p);
        }
        if (declared_params.items.len != args.len) {
            try l.report(node, try std.fmt.allocPrint(l.arena, "`{s}` takes {d} type{s}, but is given {d}", .{
                name, declared_params.items.len, if (declared_params.items.len == 1) "" else "s", args.len,
            }));
            return made_name;
        }
        var bindings: std.ArrayList(Binding) = .empty;
        for (declared_params.items, args) |p, arg| {
            const param = l.text(p.childByFieldName("name").?);
            const effects = try l.field_effects(p, "effects");
            if (!takes_a_type(effects)) {
                try l.report(p, try std.fmt.allocPrint(
                    l.arena,
                    "a function that makes a type only takes types, but `{s}` isn't one",
                    .{param},
                ));
                return made_name;
            }
            for (effects) |e| {
                if (eql(e.name, "type")) continue;
                if (!l.traits.contains(e.name)) {
                    try l.report(p, try std.fmt.allocPrint(
                        l.arena,
                        "`{s}` is a type, so what else it says must be traits it has, and `{s}` isn't a trait",
                        .{ param, e.name },
                    ));
                    return made_name;
                }
                if (try l.unfitting(arg, e.name)) |why| {
                    try l.report(node, why);
                    return made_name;
                }
            }
            try bindings.append(l.arena, .{ .param = param, .type = arg });
        }
        const outer = l.subst;
        l.subst = .empty;
        defer l.subst = outer;
        // `return HashMap(K, V, AutoContext(K));` names a type another function makes
        if (kind(made_struct) != .struct_expression) {
            for (bindings.items) |b| try l.subst.put(l.arena, b.param, b.type);
            return l.typed(made_struct, l.text(made_struct));
        }
        try bindings.append(l.arena, .{ .param = "Self", .type = made_name });
        try l.types.put(l.arena, made_name, {});
        for (bindings.items) |b| try l.subst.put(l.arena, b.param, b.type);
        var fields: std.ArrayList(syntax.StructField) = .empty;
        var defaulted = true;
        i = 0;
        while (made_struct.namedChild(i)) |member| : (i += 1) {
            switch (kind(member)) {
                .field_declaration => {
                    defaulted = defaulted and member.childByFieldName("default") != null;
                    try fields.append(l.arena, try l.struct_field(member));
                },
                .function_declaration => {
                    const f = try l.signature(member);
                    const method = try l.qualified(made_name, f.name);
                    try l.receivers.put(l.arena, method, if (f.params.len == 0) null else .{
                        .type = if (l.type_of(f.params[0].effects)) |v| v.type else null,
                        .kind = ref_kind_of(f.params[0].effects),
                    });
                    try l.methods.put(l.arena, method, member);
                    try l.returning.put(l.arena, method, f.returns);
                    try l.made_methods.put(l.arena, method, .{ .node = member, .made = l.made_types.items.len });
                },
                else => {},
            }
        }
        try l.fields.put(l.arena, made_name, fields.items);
        if (defaulted) try l.defaulted.put(l.arena, made_name, {});
        try l.made_types.append(l.arena, .{
            .name = made_name,
            .node = made_struct,
            .bindings = bindings.items,
            .place = l.needed_by orelse l.modules.place(node),
        });
        return made_name;
    }

    // As in Zig, no name can be declared again while another with it is in scope
    fn introduce(l: *Lowerer, node: ts.Node) Allocator.Error!void {
        const name = l.modules.text(node);
        const m = l.modules.of(node);
        if (l.in_scope.contains(name) or m.decls.contains(name) or m.imports.contains(name)) {
            return l.report(node, try std.fmt.allocPrint(l.arena, "`{s}` is already declared, and names can't be shadowed", .{name}));
        }
        const found = try l.renamed.getOrPut(l.arena, node.startByte());
        if (!found.found_existing) {
            const before = l.declared.get(name) orelse 0;
            try l.declared.put(l.arena, name, before + 1);
            found.value_ptr.* = if (before == 0) name else try std.fmt.allocPrint(l.arena, "{s}{c}{d}", .{ name, syntax.renamed_mark, before });
        }
        try l.in_scope.put(l.arena, name, found.value_ptr.*);
    }

    fn collect_bundles(l: *Lowerer, root: ts.Node) Allocator.Error!void {
        var i: u32 = 0;
        while (root.namedChild(i)) |item| : (i += 1) {
            switch (kind(item)) {
                .bundle_declaration => try l.bundles.put(l.arena, try l.global(item), item),
                .trait_declaration => try l.traits.put(l.arena, try l.global(item), item),
                .function_declaration => if (l.makes_type(item)) {
                    try l.type_fns.put(l.arena, try l.global(item), item);
                } else if (l.is_generic(item)) try l.generics.put(l.arena, try l.global(item), item),
                else => {},
            }
        }
    }

    // As in Zig, a variant not given a value is one past the one before, and the tag type is the
    // smallest integer that holds every value, unless it's given
    fn enum_decl(l: *Lowerer, item: ts.Node, name: []const u8) Allocator.Error!syntax.StructDecl {
        var variants: std.ArrayList(syntax.StructDecl.Variant) = .empty;
        var next: i128 = 0;
        var j: u32 = 0;
        while (item.namedChild(j)) |member| : (j += 1) {
            if (kind(member) != .variant) continue;
            const variant = l.text(member.childByFieldName("name").?);
            const value = if (member.childByFieldName("value")) |v| pattern_value(l.arena, l.text(v), kind(v)) orelse {
                try l.report(v, try std.fmt.allocPrint(l.arena, "`{s}` is too big for an enum's value", .{l.text(v)}));
                continue;
            } else next;
            for (variants.items) |earlier| {
                if (eql(earlier.name, variant)) try l.report(member, try std.fmt.allocPrint(
                    l.arena,
                    "`{s}` is a variant of `{s}` twice",
                    .{ variant, name },
                ));
                if (earlier.value == value) try l.report(member, try std.fmt.allocPrint(
                    l.arena,
                    "`{s}` and `{s}` are both {d}",
                    .{ earlier.name, variant, value },
                ));
            }
            try variants.append(l.arena, .{ .name = variant, .value = value });
            next = value +| 1;
        }
        if (variants.items.len == 0) try l.report(item.childByFieldName("name").?, try std.fmt.allocPrint(
            l.arena,
            "`{s}` has no variants",
            .{name},
        ));
        var low: i128 = 0;
        var high: i128 = 0;
        for (variants.items) |v| {
            low = @min(low, v.value);
            high = @max(high, v.value);
        }
        const tag: syntax.Int = if (item.childByFieldName("tag")) |t| syntax.int_types.get(l.text(t)) orelse blk: {
            try l.report(t, try std.fmt.allocPrint(l.arena, "an enum's tag is an integer, but `{s}` isn't one", .{l.text(t)}));
            break :blk smallest(low, high);
        } else smallest(low, high);
        for (variants.items) |v| if (v.value < tag.min() or v.value > tag.max()) {
            try l.report(item, try std.fmt.allocPrint(
                l.arena,
                "`{s}` is {d}, which doesn't fit in `{s}`'s tag",
                .{ v.name, v.value, name },
            ));
        };
        return .{
            .name = name,
            .kind = .enumeration,
            .tag = tag,
            .variants = variants.items,
            .module = l.modules.of(item).id,
        };
    }

    // A tagged union's tag numbers its variants in order
    fn union_decl(l: *Lowerer, item: ts.Node, name: []const u8) Allocator.Error!syntax.StructDecl {
        var fields: std.ArrayList(syntax.StructField) = .empty;
        var j: u32 = 0;
        while (item.namedChild(j)) |member| : (j += 1) {
            if (kind(member) != .union_field) continue;
            const field = try l.struct_field(member);
            for (fields.items) |earlier| if (eql(earlier.name, field.name)) {
                try l.report(member, try std.fmt.allocPrint(l.arena, "`{s}` is a variant of `{s}` twice", .{ field.name, name }));
            };
            try fields.append(l.arena, field);
        }
        const tagged = item.childByFieldName("tagged") != null;
        // Which variant is held decides what's freed, and only a tagged union knows
        if (!tagged) for (fields.items) |field| for (field.effects) |e| {
            const owned = eql(e.name, "own") or l.always_owned.contains(e.name) or std.mem.startsWith(u8, e.name, "~");
            const lent = eql(e.name, "ref") or eql(e.name, "refmut") or std.mem.startsWith(u8, e.name, "&");
            if (!owned and !lent) continue;
            try l.report(item, try std.fmt.allocPrint(
                l.arena,
                "`{s}` of `{s}` holds {s}, but an untagged union never knows which field it holds",
                .{ field.name, name, if (owned) "an owned value" else "a reference" },
            ));
            break;
        };
        if (fields.items.len == 0) try l.report(item.childByFieldName("name").?, try std.fmt.allocPrint(
            l.arena,
            "`{s}` has no variants",
            .{name},
        ));
        if (tagged and fields.items.len > 64) try l.report(item.childByFieldName("name").?, try std.fmt.allocPrint(
            l.arena,
            "`{s}` has more than 64 variants, which a tagged union can't yet",
            .{name},
        ));
        if (!tagged) for (fields.items) |f| if (f.effects.len == 0) {
            try l.report(item, try std.fmt.allocPrint(
                l.arena,
                "`{s}` of `{s}` holds nothing, which only a tagged union's variant can",
                .{ f.name, name },
            ));
        };
        return .{
            .name = name,
            .kind = if (tagged) .tagged_union else .untagged_union,
            .tag = if (tagged) smallest(0, @intCast(@max(fields.items.len, 1) - 1)) else null,
            .fields = fields.items,
            .module = l.modules.of(item).id,
        };
    }

    // `Color.red` and `Shape.empty` name a variant, as `.red` does
    fn variant_named(l: *Lowerer, node: ts.Node) Allocator.Error!?syntax.Expr.Tag {
        const owner = node.childByFieldName("value").?;
        if (!is_path(owner) or l.var_of(owner) != null) return null;
        if (kind(owner) == .identifier and l.in_scope.contains(l.text(owner))) return null;
        const found = try l.modules.resolve(l.arena, l.modules.of(node), l.text(owner)) orelse return null;
        if (found != .structure) return null;
        const decl = l.kinds.get(found.structure) orelse return null;
        if (!decl.is_enum_like()) return null;
        const name = l.text(node.childByFieldName("field").?);
        return if (decl.variant_index(name) != null) .{ .name = name, .of = found.structure } else null;
    }

    // Before any field, which can name a type declared below it, or a future of a function that does
    fn collect_types(l: *Lowerer, root: ts.Node) Allocator.Error!void {
        var i: u32 = 0;
        while (root.namedChild(i)) |item| : (i += 1) {
            if (kind(item) != .struct_declaration and kind(item) != .enum_declaration and kind(item) != .union_declaration) continue;
            const name = try l.global(item);
            try l.types.put(l.arena, name, {});
            if (kind(item) != .struct_declaration) continue;
            for (try l.field_effects(item, "effects")) |e| {
                if (eql(e.name, "own")) try l.always_owned.put(l.arena, name, {});
            }
        }
    }

    // Before any body, so a method can be called above where its struct is declared
    fn collect_structs(l: *Lowerer, root: ts.Node) Allocator.Error!void {
        var i: u32 = 0;
        while (root.namedChild(i)) |item| : (i += 1) {
            if (kind(item) == .enum_declaration or kind(item) == .union_declaration) {
                const name = try l.global(item);
                const decl = if (kind(item) == .enum_declaration) try l.enum_decl(item, name) else try l.union_decl(item, name);
                try l.kinds.put(l.arena, name, decl);
                try l.fields.put(l.arena, name, decl.fields);
                continue;
            }
            if (kind(item) != .struct_declaration) continue;
            const name = try l.global(item);
            var fields: std.ArrayList(syntax.StructField) = .empty;
            var defaulted = true;
            var j: u32 = 0;
            while (item.namedChild(j)) |member| : (j += 1) {
                if (kind(member) != .field_declaration) continue;
                const field = try l.struct_field(member);
                defaulted = defaulted and field.has_default;
                try fields.append(l.arena, field);
            }
            try l.fields.put(l.arena, name, fields.items);
            if (defaulted) try l.defaulted.put(l.arena, name, {});
        }
        i = 0;
        while (root.namedChild(i)) |item| : (i += 1) {
            if (kind(item) != .struct_declaration and kind(item) != .enum_declaration and kind(item) != .union_declaration) continue;
            const owner = try l.global(item);
            var j: u32 = 0;
            while (item.namedChild(j)) |member| : (j += 1) {
                if (kind(member) != .function_declaration) continue;
                const f = try l.signature(member);
                const receiver: ?Receiver = if (f.params.len == 0) null else .{
                    .type = if (l.type_of(f.params[0].effects)) |v| v.type else null,
                    .kind = ref_kind_of(f.params[0].effects),
                };
                try l.receivers.put(l.arena, try l.qualified(owner, f.name), receiver);
                try l.methods.put(l.arena, try l.qualified(owner, f.name), member);
                try l.returning.put(l.arena, try l.qualified(owner, f.name), f.returns);
            }
        }
        i = 0;
        while (root.namedChild(i)) |item| : (i += 1) {
            if (kind(item) != .function_declaration and kind(item) != .extern_function) continue;
            const name = try l.global(item);
            if (l.generics.contains(name) or l.type_fns.contains(name) or l.signatures.contains(name)) continue;
            const sig = try l.signature(item);
            try l.returning.put(l.arena, name, sig.returns);
            try l.signatures.put(l.arena, name, sig);
        }
    }

    // Whether there's a function `name`. A signature that says `std.io.Future(work)` may come before
    // `work`'s own is known, so that one is read now.
    fn has_signature(l: *Lowerer, name: []const u8) Allocator.Error!bool {
        if (l.signatures.contains(name)) return true;
        if (l.generics.contains(name) or l.type_fns.contains(name) or l.signing.contains(name)) return false;
        for (l.modules.list) |*m| {
            const root = m.tree.rootNode();
            var i: u32 = 0;
            while (root.namedChild(i)) |item| : (i += 1) {
                if (kind(item) != .function_declaration and kind(item) != .extern_function) continue;
                if (!eql(try l.global(item), name)) continue;
                try l.signing.put(l.arena, name, {});
                const outer = l.subst;
                l.subst = .empty;
                defer l.subst = outer;
                const sig = try l.signature(item);
                try l.returning.put(l.arena, name, sig.returns);
                try l.signatures.put(l.arena, name, sig);
                return true;
            }
        }
        return false;
    }

    fn qualified(l: *Lowerer, owner: []const u8, name: []const u8) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(l.arena, "{s}.{s}", .{ owner, name });
    }

    // Methods are named after their struct: `deinit` in `Bar` is `Bar.deinit`
    fn function(l: *Lowerer, node: ts.Node, owner: ?[]const u8) Allocator.Error!FnDecl {
        var f = try l.signature(node);
        f.module = l.modules.of(node).id;
        f.place = l.declared_at(node);
        f.name = l.naming orelse if (owner) |o| try l.qualified(o, f.name) else try l.global(node);
        // A copy is given its types where it's named, so it takes none
        if (l.naming != null) f.params = try l.without_types(f.params);
        l.current = f.name;
        l.vars.clearRetainingCapacity();
        l.locals = .empty;
        l.uses = .empty;
        l.used_at = .empty;
        l.captures = .empty;
        l.in_scope.clearRetainingCapacity();
        l.declared.clearRetainingCapacity();
        l.renamed.clearRetainingCapacity();
        const declared = node.childByFieldName("parameters").?;
        var i: u32 = 0;
        while (declared.namedChild(i)) |p| : (i += 1) {
            if (p.childByFieldName("name")) |name| try l.introduce(name);
        }
        for (f.params) |p| try l.declare(p.name, p.effects);
        l.defining = f.compile_time();
        f.body = try l.block(node.childByFieldName("body").?);
        f.locals = l.locals.items;
        f.uses = l.uses.items;
        f.used_at = l.used_at.items;
        f.spans = l.spans;
        f.captures = l.captures.items;
        return f;
    }

    // `fn List(T: type) -> type`
    fn makes_type(l: *Lowerer, node: ts.Node) bool {
        const value = node.childByFieldName("return").?.childByFieldName("value") orelse return false;
        return kind(value) == .effect and eql(l.text(value), "type");
    }

    // `fn max(T: [type, Ordered], ...)`
    fn is_generic(l: *Lowerer, node: ts.Node) bool {
        const declared = node.childByFieldName("parameters") orelse return false;
        var i: u32 = 0;
        while (declared.namedChild(i)) |p| : (i += 1) {
            const effects = p.childByFieldName("effects") orelse continue;
            if (l.names_type(effects)) return true;
            var j: u32 = 0;
            while (effects.namedChild(j)) |e| : (j += 1) {
                if (l.names_type(e)) return true;
            }
        }
        return false;
    }

    fn names_type(l: *Lowerer, node: ts.Node) bool {
        if (kind(node) != .effect or node.namedChild(1) != null) return false;
        return eql(l.text(node.childByFieldName("name") orelse return false), "type");
    }

    fn without_types(l: *Lowerer, list: []const Param) Allocator.Error![]const Param {
        var out: std.ArrayList(Param) = .empty;
        for (list) |p| {
            if (!takes_a_type(p.effects)) try out.append(l.arena, p);
        }
        return out.items;
    }

    // `max(Point, p, q)` calls `max<Point>`, made for it if it isn't already. Null once it's reported
    // why it can't be.
    fn instantiate(l: *Lowerer, node: ts.Node, generic: []const u8) Allocator.Error!?InstanceCall {
        const key = try call_key(l.arena, l.current, l.modules.of(node).path, node.startByte());
        if (l.instance_calls.get(key)) |known| return known;
        const decl = l.generics.get(generic).?;
        var arg_nodes: std.ArrayList(ts.Node) = .empty;
        const arguments = node.childByFieldName("arguments").?;
        var i: u32 = 0;
        while (arguments.namedChild(i)) |a| : (i += 1) {
            if (kind(a) != .comment) try arg_nodes.append(l.arena, a);
        }
        var bindings: std.ArrayList(Binding) = .empty;
        var types: std.ArrayList(usize) = .empty;
        var shown: std.ArrayList([]const u8) = .empty;
        const declared = decl.childByFieldName("parameters").?;
        var ordinal: usize = 0;
        i = 0;
        while (declared.namedChild(i)) |p| : (i += 1) {
            if (kind(p) != .parameter) continue;
            defer ordinal += 1;
            const effects = try l.field_effects(p, "effects");
            if (!takes_a_type(effects)) continue;
            const param = l.text(p.childByFieldName("name").?);
            if (ordinal >= arg_nodes.items.len) {
                try l.report(node, try std.fmt.allocPrint(l.arena, "`{s}` takes a type for `{s}`", .{ generic, param }));
                return null;
            }
            const arg = arg_nodes.items[ordinal];
            const t = try l.type_given(arg) orelse return null;
            for (effects) |e| {
                if (eql(e.name, "type")) continue;
                if (!l.traits.contains(e.name)) {
                    try l.report(p, try std.fmt.allocPrint(
                        l.arena,
                        "`{s}` is a type, so what else it says must be traits it has, and `{s}` isn't a trait",
                        .{ param, e.name },
                    ));
                    return null;
                }
                if (try l.unfitting(t, e.name)) |why| {
                    try l.report(arg, why);
                    return null;
                }
            }
            try bindings.append(l.arena, .{ .param = param, .type = t });
            try types.append(l.arena, ordinal);
            try shown.append(l.arena, t);
        }
        const name = try std.fmt.allocPrint(
            l.arena,
            "{s}<{s}>",
            .{ generic, try std.mem.join(l.arena, ", ", shown.items) },
        );
        if (!l.instances.contains(name)) {
            try l.instances.put(l.arena, name, .{
                .name = name,
                .node = decl,
                .bindings = bindings.items,
                .place = l.needed_by orelse l.modules.place(node),
            });
            try l.pending.append(l.arena, name);
        }
        const made: InstanceCall = .{ .name = name, .types = types.items };
        try l.instance_calls.put(l.arena, key, made);
        return made;
    }

    // `Point`, `shapes.Point`, `i64`, or a type this copy was given
    fn type_given(l: *Lowerer, node: ts.Node) Allocator.Error!?[]const u8 {
        const written = l.text(node);
        if (kind(node) == .identifier) if (l.subst.get(written)) |t| return t;
        if (syntax.int_types.has(written) or eql(written, "f64") or eql(written, "f32") or eql(written, "bool")) return written;
        if (try l.struct_named(node)) |name| return name;
        try l.report(node, try std.fmt.allocPrint(l.arena, "`{s}` is given where a type goes, but it isn't one", .{written}));
        return null;
    }

    // Why `t` doesn't have what `trait` needs: each method it lists, with the same parameters, value
    // and effects, `Self` being `t`
    fn unfitting(l: *Lowerer, t: []const u8, trait: []const u8) Allocator.Error!?[]const u8 {
        const decl = l.traits.get(trait).?;
        var i: u32 = 0;
        while (decl.namedChild(i)) |m| : (i += 1) {
            if (kind(m) != .trait_method) continue;
            const method = l.text(m.childByFieldName("name").?);
            const node = l.methods.get(try l.qualified(t, method)) orelse {
                return try std.fmt.allocPrint(l.arena, "`{s}` isn't `{s}`: it has no method `{s}`", .{ t, trait, method });
            };
            const saved = try l.subst.clone(l.arena);
            try l.subst.put(l.arena, "Self", t);
            const want = try l.signature(m);
            l.subst = saved;
            const have = try l.signature(node);
            if (!same_signature(want, have)) return try std.fmt.allocPrint(
                l.arena,
                "`{s}` isn't `{s}`: its `{s}` is `{s}`, but `{s}` needs `{s}`",
                .{
                    t, trait, method, try l.shown_signature(have), trait, try l.shown_signature(want),
                },
            );
        }
        return null;
    }

    fn shown_signature(l: *Lowerer, f: FnDecl) Allocator.Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.print(l.arena, "fn {s}(", .{f.name});
        for (f.params, 0..) |p, i| {
            if (i > 0) try out.appendSlice(l.arena, ", ");
            try out.print(l.arena, "{s}: {s}", .{ p.name, try l.shown_effects(p.effects) });
        }
        try out.print(l.arena, ") -> {s}", .{if (f.returns.len == 0) "void" else try l.shown_effects(f.returns)});
        if (f.effects.len > 0) try out.print(l.arena, ": {s}", .{try l.shown_effects(f.effects)});
        return out.items;
    }

    fn shown_effects(l: *Lowerer, list: []const Effect) Allocator.Error![]const u8 {
        var each: std.ArrayList([]const u8) = .empty;
        for (list) |e| {
            const one = if (eql(e.name, "ref") and e.args.len == 1)
                try std.fmt.allocPrint(l.arena, "&{s}", .{e.args[0]})
            else if (eql(e.name, "refmut") and e.args.len == 1)
                try std.fmt.allocPrint(l.arena, "&mut {s}", .{e.args[0]})
            else if (e.args.len == 0)
                e.name
            else
                try std.fmt.allocPrint(l.arena, "{s}<{s}>", .{ e.name, try std.mem.join(l.arena, ", ", e.args) });
            try each.append(l.arena, one);
        }
        if (each.items.len == 1) return each.items[0];
        return std.fmt.allocPrint(l.arena, "[{s}]", .{try std.mem.join(l.arena, ", ", each.items)});
    }

    fn declare(l: *Lowerer, name: []const u8, effects: []const Effect) Allocator.Error!void {
        if (l.type_of(effects)) |v| try l.vars.put(l.arena, name, v);
    }

    // `[4]Point` and `[]Point` hold `Point`s; `[2]~File` holds `File`s
    fn element_of(name: []const u8) ?[]const u8 {
        if (!std.mem.startsWith(u8, name, "[")) return null;
        const end = std.mem.indexOfScalar(u8, name, ']') orelse return null;
        return std.mem.trimStart(u8, name[end + 1 ..], "~*");
    }

    fn type_of(l: *Lowerer, effects: []const Effect) ?Var {
        for (effects) |e| {
            // `static<&Bar>` is a `&Bar` to data that's there for the whole run
            if (eql(e.name, "static") and e.args.len == 1) return .{
                .type = std.mem.trimStart(u8, e.args[0], "&*"),
                .is_ref = true,
            };
            const is_ref = eql(e.name, "ref") or eql(e.name, "refmut");
            // A pointer's methods are those of what it points to
            if ((is_ref or eql(e.name, "own")) and e.args.len == 1) return .{
                .type = std.mem.trimStart(u8, e.args[0], "*"),
                .is_ref = is_ref,
            };
            if (l.types.contains(e.name) or element_of(e.name) != null) return .{
                .type = e.name,
                .is_ref = false,
                .arena = has_named(effects, "arena"),
            };
            // `~File`, a type given to a copy for its `T`
            if (std.mem.startsWith(u8, e.name, "~") and l.types.contains(e.name[1..])) return .{
                .type = e.name[1..],
                .is_ref = false,
            };
            // In a definition, `symbol<&mut Writer>` stands for any `&mut Writer`
            if (eql(e.name, "symbol") and e.args.len == 1) {
                const inner = e.args[0];
                var rest = if (std.mem.startsWith(u8, inner, "&mut ")) inner["&mut ".len..] else std.mem.trimStart(
                    u8,
                    inner,
                    "&",
                );
                const borrowed = rest.len != inner.len;
                if (std.mem.startsWith(
                    u8,
                    rest,
                    "own<",
                ) and std.mem.endsWith(
                    u8,
                    rest,
                    ">",
                )) rest = rest["own<".len .. rest.len - 1];
                if (l.types.contains(rest) or element_of(rest) != null) return .{ .type = rest, .is_ref = borrowed };
            }
        }
        return null;
    }

    fn signature(l: *Lowerer, node: ts.Node) Allocator.Error!FnDecl {
        const ret = node.childByFieldName("return").?;
        var effects: std.ArrayList(Effect) = .empty;
        if (ret.childByFieldName("call_effects")) |list| try l.append_effects(&effects, list);
        if (ret.childByFieldName("fails")) |marker| {
            try effects.append(l.arena, .{ .name = if (kind(marker) == .irrevocable_marker) "irrevocable" else "fails" });
        }
        return .{
            .name = l.text(node.childByFieldName("name").?),
            .params = try l.params(node.childByFieldName("parameters").?),
            .returns = try l.field_effects(ret, "value"),
            .effects = effects.items,
            .body = null,
        };
    }

    fn block(l: *Lowerer, node: ts.Node) Allocator.Error![]const Stmt {
        const outer = l.in_scope.count();
        defer l.in_scope.shrinkRetainingCapacity(outer);
        var out: std.ArrayList(Stmt) = .empty;
        var i: u32 = 0;
        while (node.namedChild(i)) |s| : (i += 1) {
            var j = i + 1;
            while (node.namedChild(j)) |next| : (j += 1) {
                if (kind(next) == .comment) continue;
                try l.check_started(s, next);
                break;
            }
            try l.statement(&out, s);
        }
        return out.items;
    }

    // What the types system checks in the statement being lowered
    fn use(l: *Lowerer, u: Use) Allocator.Error!void {
        try l.uses.append(l.arena, u);
        try l.used_at.append(l.arena, l.place.?);
    }

    // What's lowered next is from `node`
    fn enter(l: *Lowerer, out: *std.ArrayList(Stmt), node: ts.Node) Allocator.Error!void {
        l.place = l.modules.place(node);
        if (l.places) try out.append(l.arena, .{ .at = l.place.? });
    }

    fn statement(l: *Lowerer, out: *std.ArrayList(Stmt), node: ts.Node) Allocator.Error!void {
        if (kind(node) == .comment) return;
        const within = l.place;
        defer l.place = within;
        try l.enter(out, node);
        switch (kind(node)) {
            .declaration => return l.declaration(out, node),
            .expression_statement => {
                const e = node.namedChild(0).?;
                if (kind(e) == .switch_expression) return l.choose(out, e, null, null);
                if (kind(e) == .if_expression) return l.branch(out, e, null, null);
                try l.use(.{ .statement = try l.expr(e) });
                try out.append(l.arena, .{ .evaluate = .{ .value = try l.expr(e) } });
                if (!is_call_form(e)) return l.reads(out, e);
                if (try l.call_form(out, e, null)) |c| try out.append(l.arena, .{ .call = c });
            },
            .assignment => return l.assignment(out, node),
            .if_statement => {
                if (node.childByFieldName("capture")) |capture| return l.if_unwrap(out, node, capture);
                const condition = try l.expr(node.childByFieldName("condition").?);
                try l.use(.{ .condition = condition });
                try out.append(l.arena, .{ .evaluate = .{ .value = condition } });
                try l.reads(out, node.childByFieldName("condition").?);
                var then_body: std.ArrayList(Stmt) = .empty;
                var else_body: std.ArrayList(Stmt) = .empty;
                try l.narrowing(&then_body, node.childByFieldName("condition").?, true);
                try l.narrowing(&else_body, node.childByFieldName("condition").?, false);
                try then_body.appendSlice(l.arena, try l.block(node.childByFieldName("consequence").?));
                if (node.childByFieldName("alternative")) |alternative| try l.statement(&else_body, alternative);
                try out.append(l.arena, .{ .if_else = .{
                    .then_body = then_body.items,
                    .else_body = else_body.items,
                    .condition = condition,
                } });
            },
            .while_statement => {
                if (node.childByFieldName("capture")) |capture| return l.while_unwrap(out, node, capture);
                var condition: std.ArrayList(Stmt) = .empty;
                try l.use(.{ .condition = try l.expr(node.childByFieldName("condition").?) });
                try condition.append(l.arena, .{ .evaluate = .{ .value = try l.expr(node.childByFieldName("condition").?) } });
                try l.reads(&condition, node.childByFieldName("condition").?);
                // The step is lowered once, then put at the end of the body and before each `continue`
                var step: std.ArrayList(Stmt) = .empty;
                if (node.childByFieldName("step")) |s| try l.step_of(&step, s);
                l.loop_depth += 1;
                defer l.loop_depth -= 1;
                const outer = l.step;
                l.step = step.items;
                defer l.step = outer;
                var body: std.ArrayList(Stmt) = .empty;
                try body.appendSlice(l.arena, try l.block(node.childByFieldName("body").?));
                try body.appendSlice(l.arena, step.items);
                try out.append(l.arena, .{ .loop = .{ .condition = condition.items, .body = body.items } });
            },
            .for_statement => return l.for_statement(out, node),
            .break_statement, .arm_break => {
                if (l.loop_depth == 0) return l.report(node, "`break` outside a loop");
                try out.append(l.arena, .loop_break);
            },
            .continue_statement, .arm_continue => {
                if (l.loop_depth == 0) return l.report(node, "`continue` outside a loop");
                if (l.step) |s| try out.appendSlice(l.arena, s);
                try out.append(l.arena, .loop_continue);
            },
            .return_statement, .arm_return => return l.return_statement(out, node),
            .block => try out.appendSlice(l.arena, try l.block(node)),
            .switch_statement => return l.choose(out, node.namedChild(0).?, null, null),
            else => {},
        }
    }

    // x = v;    x.a += 1;    also an arm of a `switch`: `else => x = v,`
    fn assignment(l: *Lowerer, out: *std.ArrayList(Stmt), node: ts.Node) Allocator.Error!void {
        const operator = l.text(node.childByFieldName("operator").?);
        try l.use(.{ .assign = .{
            .target = try l.expr(node.childByFieldName("target").?),
            .value = try l.expr(node.childByFieldName("value").?),
            .op = if (eql(operator, "=")) null else operator[0 .. operator.len - 1],
        } });
        const value = node.childByFieldName("value").?;
        const target = node.childByFieldName("target").?;
        const x = try l.path_of(target) orelse return l.report(target, "only names, and the fields and items in them, can be assigned to");
        try l.index_reads(out, target);
        const whole = kind(target) == .identifier or kind(target) == .self;
        try out.append(l.arena, .{ .evaluate = .{
            .value = try l.assigned(node),
            .into = if (whole) x else null,
            .writes = if (whole) null else try l.expr(target),
        } });
        // `n += 1` reads `n` and computes the new value from it
        if (!eql(operator, "=")) {
            try out.append(l.arena, .{ .read = x });
            try l.reads(out, value);
            return out.append(l.arena, if (whole) .{ .reassign = x } else .{ .write = x });
        }
        if (try l.given(out, x, value, .{ .reassign = x })) return;
        try l.reads(out, value);
        try out.append(l.arena, if (whole) .{ .reassign = x } else .{ .write = x });
    }

    // `i += 1` or `advance(&it)` after `while (...) :`
    fn step_of(l: *Lowerer, out: *std.ArrayList(Stmt), node: ts.Node) Allocator.Error!void {
        const within = l.place;
        defer l.place = within;
        try l.enter(out, node);
        if (kind(node) == .bare_assignment) return l.assignment(out, node);
        try l.use(.{ .statement = try l.expr(node) });
        try out.append(l.arena, .{ .evaluate = .{ .value = try l.expr(node) } });
        if (!is_call_form(node)) return l.reads(out, node);
        if (try l.call_form(out, node, null)) |c| try out.append(l.arena, .{ .call = c });
    }

    // `x = v` works out `v`, and `x *= v` works out `x * v`
    fn assigned(l: *Lowerer, node: ts.Node) Allocator.Error!Expr {
        const value = try l.expr(node.childByFieldName("value").?);
        const operator = l.text(node.childByFieldName("operator").?);
        if (eql(operator, "=")) return value;
        const binary = try l.arena.create(Expr.Binary);
        binary.* = .{ .op = operator[0 .. operator.len - 1], .left = try l.expr(node.childByFieldName("target").?), .right = value };
        return .{ .binary = binary };
    }

    // `switch (n) { 0 => ..., 1, 2 => ..., else => ... }` on a number, a byte or a `bool`. `target` is where
    // the arm's value goes when the `switch` gives one, after `replace`. In effect definitions the arm is
    // chosen at compile time; anywhere else it's an `if` per arm, tried in order, with `else` last.
    fn choose(l: *Lowerer, out: *std.ArrayList(Stmt), node: ts.Node, target: ?[]const u8, replace: ?Stmt) Allocator.Error!void {
        const arms = try l.switch_arms(node) orelse return;
        const subject = node.childByFieldName("value").?;
        const value = try l.expr(subject);
        if (l.defining) {
            if (target != null) return l.report(node, "in a definition, a `switch` that gives a value isn't built yet");
            try l.use(.{ .statement = value });
            var lowered: std.ArrayList(Stmt.Arm) = .empty;
            for (arms) |arm| try lowered.append(l.arena, .{
                .patterns = try l.patterns(arm),
                .body = try l.arm_body(arm.childByFieldName("body").?, null),
            });
            return out.append(l.arena, .{ .choose = .{ .value = value, .arms = lowered.items } });
        }
        if (target == null) try l.use(.{ .statement = try l.choice(node, false) });
        try out.append(l.arena, .{ .evaluate = .{ .value = value } });
        try l.reads(out, subject);
        if (replace) |r| try out.append(l.arena, r);
        var tried: std.ArrayList(ts.Node) = .empty;
        var bodies: std.ArrayList([]const Stmt) = .empty;
        var otherwise: ?[]const Stmt = null;
        var named: std.ArrayList([]const u8) = .empty;
        for (arms) |arm| try named.appendSlice(l.arena, try l.arm_variants(arm));
        for (arms) |arm| {
            const outer = l.in_scope.count();
            var captured: std.ArrayList(Stmt) = .empty;
            if (arm.childByFieldName("default") != null) {
                try l.not_held(&captured, subject, named.items, false);
            } else try l.not_held(&captured, subject, try l.arm_variants(arm), true);
            try l.arm_capture(&captured, subject, arm);
            try captured.appendSlice(l.arena, try l.choice_arm(arm.childByFieldName("body").?, target));
            l.in_scope.shrinkRetainingCapacity(outer);
            const body = captured.items;
            if (arm.childByFieldName("default") != null) {
                otherwise = body;
            } else {
                try tried.append(l.arena, arm);
                try bodies.append(l.arena, body);
            }
        }
        // With no `else`, the arms name every value, so the last one is what's left
        if (otherwise == null) {
            otherwise = bodies.pop();
            _ = tried.pop();
        }
        var rest = otherwise.?;
        while (tried.pop()) |arm| {
            rest = try l.arena.dupe(Stmt, &.{.{ .if_else = .{
                .condition = try l.matched(value, arm),
                .then_body = bodies.pop().?,
                .else_body = rest,
            } }});
        }
        try out.appendSlice(l.arena, rest);
    }

    // `if (c) a else b` and `if (maybe) |v| v.x else 0`: the branch taken gives its value to `target`, or
    // is worked out and dropped where there's none
    fn branch(l: *Lowerer, out: *std.ArrayList(Stmt), node: ts.Node, target: ?[]const u8, replace: ?Stmt) Allocator.Error!void {
        const condition = node.childByFieldName("condition").?;
        const consequence = node.childByFieldName("consequence").?;
        const alternative = node.childByFieldName("alternative").?;
        const c = try l.expr(condition);
        try out.append(l.arena, .{ .evaluate = .{ .value = c } });
        const capture = node.childByFieldName("capture") orelse {
            try l.use(.{ .condition = c });
            try l.reads(out, condition);
            if (replace) |r| try out.append(l.arena, r);
            var then_body: std.ArrayList(Stmt) = .empty;
            var else_body: std.ArrayList(Stmt) = .empty;
            try l.narrowing(&then_body, condition, true);
            try l.narrowing(&else_body, condition, false);
            try then_body.appendSlice(l.arena, try l.choice_arm(consequence, target));
            try else_body.appendSlice(l.arena, try l.choice_arm(alternative, target));
            return out.append(l.arena, .{ .if_else = .{
                .condition = c,
                .then_body = then_body.items,
                .else_body = else_body.items,
            } });
        };
        try l.use(.{ .unwrap = c });
        const source = try l.unwrapped(out, condition) orelse return;
        if (replace) |r| try out.append(l.arena, r);
        const unwrapped_var = try l.value_var(condition);
        const outer = l.in_scope.count();
        try l.introduce(capture.childByFieldName("name").?);
        const name = l.text(capture.childByFieldName("name").?);
        const role = kind_of_capture(capture);
        try l.captures.append(l.arena, .{
            .name = name,
            .kind = role,
            .of = c,
            .unwraps = true,
        });
        if (unwrapped_var) |v| try l.vars.put(l.arena, name, .{ .type = v.type, .is_ref = v.is_ref or role != .value });
        var then_body: std.ArrayList(Stmt) = .empty;
        try then_body.append(l.arena, .{ .unwrap = .{
            .name = name,
            .source = source,
            .kind = role,
        } });
        try then_body.appendSlice(l.arena, try l.choice_arm(consequence, target));
        l.in_scope.shrinkRetainingCapacity(outer);
        var else_body: std.ArrayList(Stmt) = .empty;
        try else_body.append(l.arena, .{ .none = source });
        try else_body.appendSlice(l.arena, try l.choice_arm(alternative, target));
        try out.append(l.arena, .{ .if_else = .{ .then_body = then_body.items, .else_body = else_body.items } });
    }

    // The arms of a `switch` on a value, once they're known to name each value once, and every value
    // between them. Effect definitions may leave values out, since no arm is taken for those.
    fn switch_arms(l: *Lowerer, node: ts.Node) Allocator.Error!?[]const ts.Node {
        var arms: std.ArrayList(ts.Node) = .empty;
        var seen: std.AutoHashMapUnmanaged(i128, void) = .empty;
        var tags: std.ArrayList(ts.Node) = .empty;
        var defaults: usize = 0;
        var booleans: u2 = 0;
        var i: u32 = 0;
        while (node.namedChild(i)) |arm| : (i += 1) {
            if (kind(arm) != .switch_arm) continue;
            try arms.append(l.arena, arm);
            if (arm.childByFieldName("default") != null) {
                defaults += 1;
                if (defaults > 1) {
                    try l.report(arm, "a `switch` has one `else` arm at most");
                    return null;
                }
            }
            var j: u32 = 0;
            while (arm.namedChild(j)) |pattern| : (j += 1) {
                if (!eql(arm.fieldNameForNamedChild(j) orelse "", "pattern")) continue;
                if (kind(pattern) == .error_value) {
                    try l.report(pattern, "an error is only matched by a `switch` in a `catch`");
                    return null;
                }
                if (kind(pattern) == .enum_literal) {
                    for (tags.items) |earlier| if (eql(l.text(earlier), l.text(pattern))) {
                        try l.report(pattern, try std.fmt.allocPrint(
                            l.arena,
                            "`{s}` is matched by more than one arm",
                            .{l.text(pattern)},
                        ));
                        return null;
                    };
                    try tags.append(l.arena, pattern);
                    continue;
                }
                const v = pattern_value(l.arena, l.text(pattern), kind(pattern)) orelse {
                    try l.report(pattern, try std.fmt.allocPrint(l.arena, "`{s}` is too big to match", .{l.text(pattern)}));
                    return null;
                };
                if (kind(pattern) == .boolean) booleans |= @as(u2, 1) << @intCast(v);
                if ((try seen.fetchPut(l.arena, v, {})) != null) {
                    try l.report(pattern, try std.fmt.allocPrint(
                        l.arena,
                        "`{s}` is matched by more than one arm",
                        .{l.text(pattern)},
                    ));
                    return null;
                }
            }
        }
        if (tags.items.len > 0) return if (try l.variants_covered(
            node,
            tags.items,
            defaults > 0,
            seen.count() > 0,
        )) arms.items else null;
        if (!l.defining and defaults == 0 and booleans != 3) {
            try l.report(node, "this `switch` needs an `else` arm, for the values no arm names");
            return null;
        }
        return arms.items;
    }

    // A `switch` on an enum or a tagged union names its variants, and every one unless it has `else`
    fn variants_covered(l: *Lowerer, node: ts.Node, tags: []const ts.Node, otherwise: bool, numbers: bool) Allocator.Error!bool {
        if (numbers) {
            try l.report(node, "this `switch` matches both variants and numbers");
            return false;
        }
        const subject = node.childByFieldName("value").?;
        const owner = try l.value_var(subject) orelse {
            try l.report(subject, "this `switch` matches variants, but which enum or union this is can't be told here");
            return false;
        };
        const decl = l.kinds.get(owner.type) orelse {
            try l.report(subject, try std.fmt.allocPrint(
                l.arena,
                "this `switch` matches variants, but a `{s}` has none",
                .{owner.type},
            ));
            return false;
        };
        if (!decl.is_enum_like()) {
            try l.report(subject, try std.fmt.allocPrint(
                l.arena,
                "`{s}` is an untagged union, so which variant it holds can't be told",
                .{decl.name},
            ));
            return false;
        }
        for (tags) |t| if (decl.variant_index(l.text(t.childByFieldName("name").?)) == null) {
            try l.report(t, try std.fmt.allocPrint(l.arena, "`{s}` has no variant `{s}`", .{
                decl.name,
                l.text(t.childByFieldName("name").?),
            }));
            return false;
        };
        if (otherwise or l.defining) return true;
        var missing: std.ArrayList([]const u8) = .empty;
        for (try decl.variant_names(l.arena)) |v| {
            for (tags) |t| {
                if (eql(l.text(t.childByFieldName("name").?), v)) break;
            } else try missing.append(l.arena, try std.fmt.allocPrint(l.arena, "`.{s}`", .{v}));
        }
        if (missing.items.len == 0) return true;
        try l.report(node, try std.fmt.allocPrint(l.arena, "this `switch` leaves out {s}, so it needs an arm for {s} or an `else`", .{
            try std.mem.join(l.arena, ", ", missing.items),
            if (missing.items.len == 1) "it" else "them",
        }));
        return false;
    }

    // The variants an arm matches: `.circle, .square =>`
    fn arm_variants(l: *Lowerer, arm: ts.Node) Allocator.Error![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        var i: u32 = 0;
        while (arm.namedChild(i)) |p| : (i += 1) {
            if (!eql(arm.fieldNameForNamedChild(i) orelse "", "pattern") or kind(p) != .enum_literal) continue;
            try out.append(l.arena, l.text(p.childByFieldName("name").?));
        }
        return out.items;
    }

    // Where a tagged union is known to be only some variants, what the others would own isn't there,
    // as it isn't in a null optional, so the ownership checker has nothing in them to free. `held`: the
    // variants it may be; otherwise the ones it isn't.
    fn not_held(l: *Lowerer, out: *std.ArrayList(Stmt), subject: ts.Node, variants: []const []const u8, held: bool) Allocator.Error!void {
        const at = try l.path_of(subject) orelse return;
        const owner = try l.value_var(subject) orelse return;
        if (owner.is_ref) return;
        const decl = l.kinds.get(owner.type) orelse return;
        if (decl.kind != .tagged_union) return;
        for (decl.fields) |f| {
            if (f.effects.len == 0) continue;
            const listed = for (variants) |v| {
                if (eql(v, f.name)) break true;
            } else false;
            if (listed == held) continue;
            try out.append(l.arena, .{ .none = try std.fmt.allocPrint(l.arena, "{s}.{s}", .{ at, f.name }) });
        }
    }

    // `s == .circle` holds only where `s` is `circle`, and `s != .circle` where it isn't
    fn narrowing(l: *Lowerer, out: *std.ArrayList(Stmt), node: ts.Node, holds: bool) Allocator.Error!void {
        switch (kind(node)) {
            .parenthesized_expression => return l.narrowing(out, node.namedChild(0).?, holds),
            .unary_expression => if (eql(l.text(node.childByFieldName("operator").?), "!")) {
                return l.narrowing(out, node.childByFieldName("value").?, !holds);
            },
            .binary_expression => {
                const op = l.text(node.childByFieldName("operator").?);
                const left = node.childByFieldName("left").?;
                const right = node.childByFieldName("right").?;
                if (eql(op, "&&") and holds or eql(op, "||") and !holds) {
                    try l.narrowing(out, left, holds);
                    return l.narrowing(out, right, holds);
                }
                if (!eql(op, "==") and !eql(op, "!=")) return;
                const tag, const subject = if (try l.tag_named(right)) |t| .{
                    t,
                    left,
                } else if (try l.tag_named(left)) |t| .{
                    t,
                    right,
                } else return;
                return l.not_held(out, subject, &.{tag}, eql(op, "==") == holds);
            },
            else => {},
        }
    }

    fn tag_named(l: *Lowerer, node: ts.Node) Allocator.Error!?[]const u8 {
        if (kind(node) == .enum_literal) return l.text(node.childByFieldName("name").?);
        if (kind(node) == .field_expression) if (try l.variant_named(node)) |v| return v.name;
        return null;
    }

    // `.circle => |r| ...`: `r` is what the variant holds, as if `r: f32 = s.circle;` began the arm, or
    // it borrows it with `|&r|` and `|&mut r|`. It's in scope until the caller shrinks `in_scope`.
    fn arm_capture(l: *Lowerer, out: *std.ArrayList(Stmt), subject: ts.Node, arm: ts.Node) Allocator.Error!void {
        const capture = arm.childByFieldName("capture") orelse return;
        const name_node = capture.childByFieldName("name").?;
        try l.introduce(name_node);
        var pattern: ?ts.Node = null;
        var count: usize = 0;
        var i: u32 = 0;
        while (arm.namedChild(i)) |p| : (i += 1) {
            if (!eql(arm.fieldNameForNamedChild(i) orelse "", "pattern")) continue;
            pattern = p;
            count += 1;
        }
        if (count != 1 or kind(pattern.?) != .enum_literal) return l.report(capture, "an arm that captures what's held matches one variant");
        const variant = l.text(pattern.?.childByFieldName("name").?);
        const owner = try l.value_var(subject) orelse return l.report(capture, "what this arm captures can't be told here");
        const decl = l.kinds.get(owner.type) orelse return l.report(capture, "only a tagged union's arm captures what's held");
        if (decl.kind != .tagged_union) return l.report(capture, "only a tagged union's arm captures what's held");
        const field = decl.fields[decl.variant_index(variant) orelse return];
        if (field.effects.len == 0) return l.report(capture, try std.fmt.allocPrint(
            l.arena,
            "`{s}` holds nothing to capture",
            .{variant},
        ));
        const inner = if (kind(subject) == .dereference_expression) subject.childByFieldName("value").? else subject;
        const named = is_path(inner) or kind(inner) == .self;
        if (!named) return l.report(subject, "to capture what a variant holds, `switch` on a name: give the value one first");
        const name = l.text(name_node);
        const read = try l.arena.create(Expr.Field);
        read.* = .{ .value = try l.expr(subject), .name = variant };
        const at = name_node.startByte();
        if (capture.childByFieldName("borrow") == null) {
            try l.locals.append(l.arena, .{
                .name = name,
                .effects = field.effects,
                .value = .{ .field = read },
                .at = at,
            });
            try l.declare(name, field.effects);
            try out.append(l.arena, .{ .evaluate = .{
                .value = .{ .field = read },
                .into = name,
                .declares = true,
            } });
            // What's owned is taken out, as `r: ~[]u8 = s.name;` would take it
            const source = try l.path_of(subject) orelse return l.reads(out, subject);
            return out.append(l.arena, .{ .share = .{
                .name = name,
                .source = try std.fmt.allocPrint(l.arena, "{s}.{s}", .{ source, variant }),
            } });
        }
        // `|&s|` on a `~[]u8` lends the bytes, as `&s.name` would
        const only = field.effects[0];
        const lent = if (field.effects.len != 1) null else if (only.args.len == 0) only.name else if (eql(
            only.name,
            "own",
        ) and only.args.len == 1) only.args[0] else null;
        const held = lent orelse return l.report(capture, "borrowing what this variant holds isn't built yet");
        const exclusive = for (0..capture.namedChildCount()) |c| {
            if (kind(capture.namedChild(@intCast(c)).?) == .mutable) break true;
        } else false;
        const effects = try l.arena.dupe(Effect, &.{.{
            .name = if (exclusive) "refmut" else "ref",
            .args = try l.arena.dupe([]const u8, &.{held}),
        }});
        const borrowed = try l.arena.create(Expr.Borrowed);
        borrowed.* = .{ .value = .{ .field = read }, .exclusive = exclusive };
        try l.locals.append(l.arena, .{
            .name = name,
            .effects = effects,
            .value = .{ .borrow = borrowed },
            .at = at,
        });
        try l.declare(name, effects);
        try out.append(l.arena, .{ .evaluate = .{
            .value = .{ .borrow = borrowed },
            .into = name,
            .declares = true,
        } });
        try out.append(l.arena, .{ .borrow = .{
            .ref = name,
            .target = root_name(l, subject).?,
            .exclusive = exclusive,
        } });
    }

    fn patterns(l: *Lowerer, arm: ts.Node) Allocator.Error![]const Expr {
        var out: std.ArrayList(Expr) = .empty;
        var i: u32 = 0;
        while (arm.namedChild(i)) |pattern| : (i += 1) {
            if (eql(arm.fieldNameForNamedChild(i) orelse "", "pattern")) try out.append(l.arena, try l.expr(pattern));
        }
        return out.items;
    }

    // `n == 1 || n == 2` for the arm `1, 2 =>`
    fn matched(l: *Lowerer, value: Expr, arm: ts.Node) Allocator.Error!Expr {
        var condition: ?Expr = null;
        for (try l.patterns(arm)) |p| {
            const equal = try l.arena.create(Expr.Binary);
            equal.* = .{ .op = "==", .left = value, .right = p };
            if (condition) |c| {
                const either = try l.arena.create(Expr.Binary);
                either.* = .{ .op = "||", .left = c, .right = .{ .binary = equal } };
                condition = .{ .binary = either };
            } else condition = .{ .binary = equal };
        }
        return condition.?;
    }

    // `gives`: whether the arms' values are what the `switch` gives, rather than worked out and dropped
    fn choice(l: *Lowerer, node: ts.Node, gives: bool) Allocator.Error!Expr {
        var arms: std.ArrayList(Expr.Choice.Arm) = .empty;
        var i: u32 = 0;
        while (node.namedChild(i)) |arm| : (i += 1) {
            if (kind(arm) != .switch_arm) continue;
            const body = arm.childByFieldName("body").?;
            const giving = gives and kind(body) != .block and !leaves(body);
            // A capture is named as it is in the arm
            const outer = l.in_scope.count();
            if (arm.childByFieldName("capture")) |c| try l.introduce(c.childByFieldName("name").?);
            try arms.append(l.arena, .{ .patterns = try l.patterns(arm), .gives = if (giving) try l.expr(body) else null });
            l.in_scope.shrinkRetainingCapacity(outer);
        }
        const c = try l.arena.create(Expr.Choice);
        c.* = .{ .value = try l.expr(node.childByFieldName("value").?), .arms = arms.items };
        return .{ .choice = c };
    }

    // An arm of a `switch` that gives a value gives it to `target`, or leaves
    fn choice_arm(l: *Lowerer, body: ts.Node, target: ?[]const u8) Allocator.Error![]const Stmt {
        const x = target orelse return l.arm_body(body, null);
        var out: std.ArrayList(Stmt) = .empty;
        switch (kind(body)) {
            .block => {
                if (!leaves(body)) try l.report(body, "this arm gives no value, so it must leave with `return`, `break` or `continue`");
                return l.block(body);
            },
            .arm_return, .arm_break, .arm_continue => try l.statement(&out, body),
            .bare_assignment => try l.report(body, "this arm gives no value, so it can't be an assignment"),
            else => {
                try out.append(l.arena, .{ .evaluate = .{ .value = try l.expr(body), .into = x } });
                if (!try l.given(&out, x, body, null)) try l.reads(&out, body);
            },
        }
        return out.items;
    }

    // `while (it.next()) |x| { ... }` is `if (it.next()) |x| { ...; continue; }`, over and over until it falls
    // through, so all of it is the loop's condition
    fn while_unwrap(l: *Lowerer, out: *std.ArrayList(Stmt), node: ts.Node, capture: ts.Node) Allocator.Error!void {
        var step: std.ArrayList(Stmt) = .empty;
        if (node.childByFieldName("step")) |s| try l.step_of(&step, s);
        l.loop_depth += 1;
        defer l.loop_depth -= 1;
        const outer = l.step;
        l.step = step.items;
        defer l.step = outer;
        var condition: std.ArrayList(Stmt) = .empty;
        try l.if_unwrap(&condition, node, capture);
        try out.append(l.arena, .{ .loop = .{ .condition = condition.items, .body = &.{} } });
    }

    fn if_unwrap(l: *Lowerer, out: *std.ArrayList(Stmt), node: ts.Node, capture: ts.Node) Allocator.Error!void {
        const condition = node.childByFieldName("condition").?;
        try l.use(.{ .unwrap = try l.expr(condition) });
        try out.append(l.arena, .{ .evaluate = .{ .value = try l.expr(condition) } });
        const source = try l.unwrapped(out, condition) orelse return;
        const of = try l.expr(condition);
        const unwrapped_var = try l.value_var(condition);
        const outer = l.in_scope.count();
        try l.introduce(capture.childByFieldName("name").?);
        const name = l.text(capture.childByFieldName("name").?);
        const role = kind_of_capture(capture);
        try l.captures.append(l.arena, .{
            .name = name,
            .kind = role,
            .of = of,
            .unwraps = true,
        });
        if (unwrapped_var) |v| try l.vars.put(l.arena, name, .{ .type = v.type, .is_ref = v.is_ref or role != .value });
        var then_body: std.ArrayList(Stmt) = .empty;
        try then_body.append(l.arena, .{ .unwrap = .{
            .name = name,
            .source = source,
            .kind = role,
        } });
        if (kind(node) == .while_statement) {
            try then_body.appendSlice(l.arena, try l.block(node.childByFieldName("body").?));
            if (l.step) |s| try then_body.appendSlice(l.arena, s);
            try then_body.append(l.arena, .loop_continue);
        } else try then_body.appendSlice(l.arena, try l.block(node.childByFieldName("consequence").?));
        l.in_scope.shrinkRetainingCapacity(outer);
        var else_body: std.ArrayList(Stmt) = .empty;
        try else_body.append(l.arena, .{ .none = source });
        if (node.childByFieldName("alternative")) |alternative| try l.statement(&else_body, alternative);
        try out.append(l.arena, .{ .if_else = .{ .then_body = then_body.items, .else_body = else_body.items } });
    }

    fn unwrapped(l: *Lowerer, out: *std.ArrayList(Stmt), node: ts.Node) Allocator.Error!?[]const u8 {
        if (try l.path_of(node)) |x| {
            try l.index_reads(out, node);
            return x;
        }
        if (!is_call_form(node)) {
            try l.report(node, "only names, fields and calls can be unwrapped for now");
            return null;
        }
        if (!try l.temporary(out, node)) return null;
        return l.text(node);
    }

    fn fallback(l: *Lowerer, out: *std.ArrayList(Stmt), x: []const u8, node: ts.Node, replace: ?Stmt) Allocator.Error!void {
        const source = try l.unwrapped(out, node.childByFieldName("value").?) orelse return;
        if (replace) |r| try out.append(l.arena, r);
        var else_body: std.ArrayList(Stmt) = .empty;
        try else_body.append(l.arena, .{ .none = source });
        const other = node.childByFieldName("handler").?;
        if (leaves(other)) {
            try l.statement(&else_body, other);
        } else if (!try l.given(&else_body, x, other, null)) try l.reads(&else_body, other);
        try out.append(l.arena, .{ .if_else = .{
            .then_body = try l.arena.dupe(
                Stmt,
                &.{.{ .unwrap = .{
                    .name = x,
                    .source = source,
                    .kind = .value,
                } }},
            ),
            .else_body = else_body.items,
        } });
    }

    fn for_statement(l: *Lowerer, out: *std.ArrayList(Stmt), node: ts.Node) Allocator.Error!void {
        var iterables: std.ArrayList(ts.Node) = .empty;
        var captures: std.ArrayList(ts.Node) = .empty;
        var bounded = false;
        var i: u32 = 0;
        while (node.namedChild(i)) |child| : (i += 1) {
            const field = node.fieldNameForNamedChild(i) orelse continue;
            if (eql(field, "capture")) try captures.append(l.arena, child);
            if (!eql(field, "iterable")) continue;
            try iterables.append(l.arena, child);
            if (kind(child) != .range) {
                bounded = true;
                continue;
            }
            try l.reads(out, child.childByFieldName("start").?);
            if (child.childByFieldName("end")) |end| {
                bounded = true;
                try l.reads(out, end);
            }
        }
        if (!bounded) return l.report(node, "a `for` loop needs at least one range with an end, or items to loop over");
        if (iterables.items.len != captures.items.len) {
            return l.report(node, try std.fmt.allocPrint(
                l.arena,
                "a `for` needs one capture per range or array, but has {d} captures for {d}",
                .{ captures.items.len, iterables.items.len },
            ));
        }
        var walked: std.ArrayList(syntax.Use.Iterable) = .empty;
        for (iterables.items) |iterable| try walked.append(l.arena, if (kind(iterable) == .range) .{ .range = .{
            .start = try l.expr(iterable.childByFieldName("start").?),
            .end = if (iterable.childByFieldName("end")) |end| try l.expr(end) else null,
        } } else .{ .items = try l.expr(iterable) });
        try l.use(.{ .walk = walked.items });
        for (iterables.items) |iterable| if (kind(iterable) != .range) try out.append(
            l.arena,
            .{ .evaluate = .{ .value = try l.expr(iterable) } },
        );
        var start: std.ArrayList(Stmt) = .empty;
        var takes: std.ArrayList([]const u8) = .empty;
        const outer = l.in_scope.count();
        defer l.in_scope.shrinkRetainingCapacity(outer);
        for (iterables.items, captures.items) |iterable, capture| {
            try l.introduce(capture.childByFieldName("name").?);
            const name = l.text(capture.childByFieldName("name").?);
            const capture_kind = kind_of_capture(capture);
            if (kind(iterable) == .range) {
                try l.captures.append(l.arena, .{ .name = name });
                continue;
            }
            const source = try l.reached(out, iterable, "loops go over names, fields, items and what calls give") orelse return;
            try l.captures.append(
                l.arena,
                .{ .name = name, .kind = capture_kind, .of = try l.expr(iterable) },
            );
            if (try l.value_var(iterable)) |v| if (element_of(v.type)) |element| {
                try l.vars.put(l.arena, name, .{ .type = element, .is_ref = capture_kind != .value });
            };
            try start.append(
                l.arena,
                .{ .capture = .{
                    .name = name,
                    .source = source,
                    .kind = capture_kind,
                } },
            );
            if (capture_kind == .value) try takes.append(l.arena, source);
        }
        l.loop_depth += 1;
        defer l.loop_depth -= 1;
        const outer_step = l.step;
        l.step = null;
        defer l.step = outer_step;
        const body = node.childByFieldName("body").?;
        try start.appendSlice(l.arena, try l.block(body));
        for (iterables.items, captures.items) |iterable, capture| {
            if (l.fills(iterable, capture, body)) try out.append(l.arena, .{ .fill = (try l.path_of(iterable)).? });
        }
        try out.append(l.arena, .{ .loop = .{ .body = start.items, .takes = takes.items } });
    }

    // `for (xs) |&mut x| { x.* = ...; ... }` writes every item before anything can read one, as long as
    // what's written doesn't read `x`, nothing else in the body mentions `xs`, and no `break` stops it early
    fn fills(l: *Lowerer, iterable: ts.Node, capture: ts.Node, body: ts.Node) bool {
        if (kind(iterable) == .range or kind_of_capture(capture) != .ref_mut) return false;
        const source = root_name(l, iterable) orelse return false;
        const item = l.text(capture.childByFieldName("name").?);
        var statements: std.ArrayList(ts.Node) = .empty;
        var i: u32 = 0;
        while (body.namedChild(i)) |s| : (i += 1) {
            if (kind(s) != .comment) statements.append(l.arena, s) catch return false;
        }
        if (statements.items.len == 0) return false;
        const first = statements.items[0];
        if (kind(first) != .assignment or !eql(l.text(first.childByFieldName("operator").?), "=")) return false;
        const target = first.childByFieldName("target").?;
        if (kind(target) != .dereference_expression) return false;
        const pointer = target.childByFieldName("value").?;
        if (kind(pointer) != .identifier or !eql(l.text(pointer), item)) return false;
        const value = first.childByFieldName("value").?;
        if (l.names(value, item) or l.names(value, source)) return false;
        for (statements.items[1..]) |s| {
            if (l.names(s, source) or breaks(s)) return false;
        }
        return true;
    }

    fn names(l: *Lowerer, node: ts.Node, name: []const u8) bool {
        if (kind(node) == .identifier and eql(l.text(node), name)) return true;
        var i: u32 = 0;
        while (node.namedChild(i)) |child| : (i += 1) {
            if (l.names(child, name)) return true;
        }
        return false;
    }

    fn declaration(l: *Lowerer, out: *std.ArrayList(Stmt), node: ts.Node) Allocator.Error!void {
        try l.introduce(node.childByFieldName("name").?);
        const name = l.text(node.childByFieldName("name").?);
        const effects = try l.field_effects(node, "effects");
        const given_value = node.childByFieldName("value");
        if (given_value == null or kind(given_value.?) == .undefined) {
            try l.locals.append(l.arena, .{
                .name = name,
                .effects = effects,
                .value = null,
                .at = node.childByFieldName("name").?.startByte(),
            });
            try l.declare(name, effects);
            return out.append(l.arena, .{ .undefined = name });
        }
        const value = given_value.?;
        try l.locals.append(l.arena, .{
            .name = name,
            .effects = effects,
            .value = try l.expr(value),
            .at = node.childByFieldName("name").?.startByte(),
        });
        try l.declare(name, effects);
        try out.append(l.arena, .{ .evaluate = .{ .value = try l.expr(value), .into = name, .declares = true } });
        if (kind(value) == .borrow_expression) {
            const target = value.childByFieldName("value").?;
            const root = root_name(l, target) orelse return l.report(
                target,
                "only names and what's in them can be borrowed for now",
            );
            try l.index_reads(out, target);
            return out.append(l.arena, .{ .borrow = .{
                .ref = name,
                .target = root,
                .exclusive = kind(value.namedChild(0).?) == .mutable,
            } });
        }
        if (!try l.given(out, name, value, null)) try l.reads(out, value);
    }

    fn given(l: *Lowerer, out: *std.ArrayList(Stmt), x: []const u8, value: ts.Node, replace: ?Stmt) Allocator.Error!bool {
        if (is_call_form(value)) {
            // The call runs before `x` is replaced
            const c = try l.call_form(out, value, x) orelse return true;
            if (replace) |r| try out.append(l.arena, r);
            try out.append(l.arena, .{ .let_call = .{ .name = x, .call = c } });
            return true;
        }

        // `.none` and `Named.none` are one variant of a union
        if (l.union_at(x) != null) if (try l.tag_named(value)) |tag| {
            if (replace) |r| try out.append(l.arena, r);
            try out.append(l.arena, .{ .variant = .{ .path = x, .name = tag } });
            return true;
        };

        switch (kind(value)) {
            .borrow_expression => {
                const target = root_name(l, value.childByFieldName("value").?) orelse return false;
                try l.index_reads(out, value.childByFieldName("value").?);
                if (replace) |r| try out.append(l.arena, r);
                try out.append(l.arena, .{ .borrow = .{
                    .ref = x,
                    .target = target,
                    .exclusive = kind(value.namedChild(0).?) == .mutable,
                } });
                return true;
            },
            .null => {
                if (replace) |r| try out.append(l.arena, r);
                try out.append(l.arena, .{ .none = x });
                return true;
            },
            // A string literal is lent for as long as the program runs, so its loan never ends
            .string => {
                if (replace) |r| try out.append(l.arena, r);
                try out.append(l.arena, .{ .borrow = .{ .ref = x, .target = l.text(value) } });
                return true;
            },
            .orelse_expression => {
                try l.fallback(out, x, value, replace);
                return true;
            },
            .switch_expression => {
                try l.choose(out, value, x, replace);
                return true;
            },
            .if_expression => {
                try l.branch(out, value, x, replace);
                return true;
            },
            .struct_literal => {
                if (replace) |r| try out.append(l.arena, r);
                try out.append(l.arena, .{ .build = x });
                try l.literal_fields(out, x, value);
                // `.{ .name = s }` is one variant of a union
                if (l.union_at(x) != null) if (value.namedChild(0)) |only| if (kind(only) == .field_initializer) {
                    try out.append(l.arena, .{ .variant = .{
                        .path = x,
                        .name = l.text(only.childByFieldName("name").?),
                    } });
                };
                return true;
            },
            // Every item of `.{ a, b }` is given to `x[]`, which stands for all of them
            .array_literal => {
                if (replace) |r| try out.append(l.arena, r);
                try out.append(l.arena, .{ .build = x });
                const items = try std.fmt.allocPrint(l.arena, "{s}[]", .{x});
                var i: u32 = 0;
                while (value.namedChild(i)) |item| : (i += 1) {
                    if (kind(item) == .comment) continue;
                    if (!try l.given(out, items, item, null)) try l.reads(out, item);
                }
                return true;
            },
            else => {
                const source = try l.path_of(value) orelse return false;
                try l.index_reads(out, value);
                if (replace) |r| try out.append(l.arena, r);
                try out.append(l.arena, .{ .share = .{ .name = x, .source = source } });
                return true;
            },
        }
    }

    fn literal_fields(l: *Lowerer, out: *std.ArrayList(Stmt), x: []const u8, node: ts.Node) Allocator.Error!void {
        var i: u32 = 0;
        while (node.namedChild(i)) |child| : (i += 1) {
            if (kind(child) != .field_initializer) continue;
            const field = try std.fmt.allocPrint(l.arena, "{s}.{s}", .{ x, l.text(child.childByFieldName("name").?) });
            const value = child.childByFieldName("value").?;
            if (!try l.given(out, field, value, null)) try l.reads(out, value);
        }
    }

    fn path_of(l: *Lowerer, node: ts.Node) Allocator.Error!?[]const u8 {
        return switch (kind(node)) {
            .identifier, .self => l.text(node),
            .field_expression => if (try l.path_of(node.childByFieldName("value").?)) |base|
                try std.fmt.allocPrint(l.arena, "{s}.{s}", .{ base, l.text(node.childByFieldName("field").?) })
            else
                null,
            .index_expression => if (try l.path_of(node.childByFieldName("value").?)) |base|
                try std.fmt.allocPrint(l.arena, "{s}[]", .{base})
            else
                null,
            .dereference_expression => if (try l.path_of(node.childByFieldName("value").?)) |base|
                try std.fmt.allocPrint(l.arena, "{s}.*", .{base})
            else
                null,
            else => null,
        };
    }

    fn index_reads(l: *Lowerer, out: *std.ArrayList(Stmt), node: ts.Node) Allocator.Error!void {
        switch (kind(node)) {
            .field_expression, .dereference_expression => try l.index_reads(out, node.childByFieldName("value").?),
            .index_expression => {
                try l.index_reads(out, node.childByFieldName("value").?);
                try l.reads(out, node.childByFieldName("index").?);
            },
            else => {},
        }
    }

    fn return_statement(l: *Lowerer, out: *std.ArrayList(Stmt), node: ts.Node) Allocator.Error!void {
        const value = node.namedChild(0) orelse return out.append(l.arena, .ret);
        if (kind(value) != .error_value) {
            try l.use(.{ .ret = try l.expr(value) });
            try out.append(l.arena, .{ .evaluate = .{ .value = try l.expr(value), .returns = true } });
        }
        switch (kind(value)) {
            .error_value => return out.append(l.arena, .{ .ret_error = l.text(value.childByFieldName("name").?) }),
            .identifier, .self => {
                // `return e;` in `catch |e|` passes the error on
                if (l.caught_as(l.text(value))) |caught| return out.append(l.arena, .{ .ret_caught = caught });
                return out.append(l.arena, .{ .ret_value = l.text(value) });
            },
            // `return buf.data;` gives the field away; `return list.head;` reads it through a reference
            .field_expression, .index_expression, .dereference_expression => if (try l.path_of(value)) |x| {
                try l.index_reads(out, value);
                return out.append(l.arena, .{ .ret_value = x });
            },
            // `return .none;` gives a variant that holds nothing
            .enum_literal => return out.append(l.arena, .{ .ret_value = l.text(value) }),
            // `return .{ .data = p };` builds the value under its own text, then gives it away
            .struct_literal => {
                try l.literal_fields(out, l.text(value), value);
                return out.append(l.arena, .{ .ret_value = l.text(value) });
            },
            // `return &list.head;` borrows it under its own text
            .borrow_expression => if (try l.path_of(value.childByFieldName("value").?)) |x| {
                try l.index_reads(out, value.childByFieldName("value").?);
                try out.append(l.arena, .{ .borrow = .{
                    .ref = l.text(value),
                    .target = x,
                    .exclusive = kind(value.namedChild(0).?) == .mutable,
                } });
                return out.append(l.arena, .{ .ret_value = l.text(value) });
            },
            .orelse_expression => {
                try l.fallback(out, l.text(value), value, null);
                return out.append(l.arena, .{ .ret_value = l.text(value) });
            },
            .switch_expression => {
                try l.choose(out, value, l.text(value), null);
                return out.append(l.arena, .{ .ret_value = l.text(value) });
            },
            .if_expression => {
                try l.branch(out, value, l.text(value), null);
                return out.append(l.arena, .{ .ret_value = l.text(value) });
            },
            // `return Bar.init();` returns the call's result by its temporary's name
            .call_expression, .try_expression, .catch_expression => {
                if (try l.temporary(out, value)) try out.append(l.arena, .{ .ret_value = l.text(value) });
                return;
            },
            else => {},
        }
        try l.reads(out, value);
        try out.append(l.arena, .ret_computed);
    }

    // `target` is where the call's result goes, which a `catch` arm gives its value to instead
    fn call_form(l: *Lowerer, out: *std.ArrayList(Stmt), node: ts.Node, target: ?[]const u8) Allocator.Error!?Call {
        switch (kind(node)) {
            .call_expression => return l.call(out, node),
            .try_expression => {
                const value = node.childByFieldName("value").?;
                if (kind(value) != .call_expression) {
                    try l.report(value, "`try` must be followed by a call");
                    return null;
                }
                var c = try l.call(out, value) orelse return null;
                c.on_error = .propagate;
                return c;
            },
            .catch_expression => {
                const value = node.childByFieldName("value").?;
                if (kind(value) != .call_expression) {
                    try l.report(value, "`catch` must follow a call without `try`");
                    return null;
                }
                var c = try l.call(out, value) orelse return null;
                const handler = node.childByFieldName("handler").?;
                if (node.childByFieldName("capture")) |capture| {
                    c.on_error = .{ .cases = try l.cases(c.func, capture, handler, target) orelse return null };
                    return c;
                }
                switch (kind(handler)) {
                    .block, .arm_return, .arm_break, .arm_continue => c.on_error = .{ .handle = try l.arm_body(handler, null) },
                    .call_expression => {
                        var temporaries: std.ArrayList(Stmt) = .empty;
                        const replacement = try l.arena.create(Call);
                        replacement.* = try l.call(&temporaries, handler) orelse return null;
                        c.on_error = .{ .replace = replacement };
                        // Its temporaries are made only where the call failed, as an arm's would be
                        if (temporaries.items.len > 0) c.on_error = .{ .cases = try l.replaced_by(handler, target) };
                    },
                    .integer, .float, .string, .char, .boolean, .null, .enum_literal => c.on_error = .{ .replace = null },
                    .switch_expression => {
                        try l.report(handler, "a `switch` on the error needs it caught: `catch |e| switch (e) { ... }`");
                        return null;
                    },
                    // `f() catch fallback` gives what's in its place, like `catch |e| switch (e) { else => ... }`
                    else => c.on_error = .{ .cases = try l.replaced_by(handler, target) },
                }
                return c;
            },
            else => unreachable,
        }
    }

    fn cases(l: *Lowerer, func: []const u8, capture: ts.Node, handler: ts.Node, target: ?[]const u8) Allocator.Error!?[]const Case {
        const outer = l.in_scope.count();
        defer l.in_scope.shrinkRetainingCapacity(outer);
        try l.introduce(capture);
        const name = l.text(capture);
        if (kind(handler) == .block) {
            try l.catching.append(l.arena, .{ .name = name, .caught = .{ .func = func, .rest = true } });
            defer _ = l.catching.pop();
            return try l.arena.dupe(Case, &.{.{ .body = try l.block(handler) }});
        }
        if (kind(handler) != .switch_expression) {
            try l.report(handler, "with a capture, `catch` takes a block or a `switch`");
            return null;
        }
        const subject = handler.childByFieldName("value").?;
        if (kind(subject) != .identifier or !eql(l.text(subject), name)) {
            try l.report(
                subject,
                try std.fmt.allocPrint(
                    l.arena,
                    "a `switch` in a `catch` is on the error it caught: `switch ({s})`",
                    .{name},
                ),
            );
            return null;
        }
        var arms: std.ArrayList(ts.Node) = .empty;
        // Every error an arm names; `else` gets the rest
        var named: std.ArrayList([]const u8) = .empty;
        var i: u32 = 0;
        while (handler.namedChild(i)) |arm| : (i += 1) {
            if (kind(arm) != .switch_arm) continue;
            try arms.append(l.arena, arm);
            try named.appendSlice(l.arena, try l.arm_errors(arm));
        }
        var out: std.ArrayList(Case) = .empty;
        for (arms.items) |arm| {
            const errors = try l.arm_errors(arm);
            const rest = arm.childByFieldName("default") != null;
            try l.catching.append(l.arena, .{ .name = name, .caught = .{
                .func = func,
                .errors = if (rest) named.items else errors,
                .rest = rest,
            } });
            defer _ = l.catching.pop();
            const body = arm.childByFieldName("body").?;
            try out.append(l.arena, .{
                .errors = errors,
                .body = try l.arm_body(body, target),
                .gives = kind(body) != .block and !leaves(body) and kind(body) != .bare_assignment,
            });
        }
        return out.items;
    }

    fn replaced_by(l: *Lowerer, handler: ts.Node, target: ?[]const u8) Allocator.Error![]const Case {
        return l.arena.dupe(Case, &.{.{ .body = try l.arm_body(handler, target), .gives = true }});
    }

    fn arm_errors(l: *Lowerer, arm: ts.Node) Allocator.Error![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        var i: u32 = 0;
        while (arm.namedChild(i)) |child| : (i += 1) {
            if (eql(arm.fieldNameForNamedChild(i) orelse "", "pattern")) try out.append(l.arena, l.text(child.childByFieldName("name").?));
        }
        return out.items;
    }

    // An arm that's an expression gives its value where the call's result would have gone
    fn arm_body(l: *Lowerer, body: ts.Node, target: ?[]const u8) Allocator.Error![]const Stmt {
        var out: std.ArrayList(Stmt) = .empty;
        switch (kind(body)) {
            .block => return l.block(body),
            .arm_return, .arm_break, .arm_continue => try l.statement(&out, body),
            .bare_assignment => try l.assignment(&out, body),
            else => {
                const within = l.place;
                defer l.place = within;
                try l.enter(&out, body);
                try l.use(.{ .statement = try l.expr(body) });
                try out.append(l.arena, .{ .evaluate = .{ .value = try l.expr(body), .into = target } });
                if (target) |x| {
                    if (!try l.given(&out, x, body, null)) try l.reads(&out, body);
                } else if (is_call_form(body)) {
                    if (try l.call_form(&out, body, null)) |c| try out.append(l.arena, .{ .call = c });
                } else try l.reads(&out, body);
            },
        }
        return out.items;
    }

    fn caught_as(l: *Lowerer, name: []const u8) ?Stmt.Caught {
        var i = l.catching.items.len;
        while (i > 0) {
            i -= 1;
            if (eql(l.catching.items[i].name, name)) return l.catching.items[i].caught;
        }
        return null;
    }

    fn call(l: *Lowerer, out: *std.ArrayList(Stmt), node: ts.Node) Allocator.Error!?Call {
        const callee = node.childByFieldName("function").?;
        if (allocator_init_callee(l.modules, callee)) {
            const name = try l.allocator_init(node) orelse return null;
            const state = try l.operand(out, first_argument(node).?) orelse return null;
            return .{ .func = name, .args = try l.arena.dupe(Arg, &.{state}) };
        }
        var args: std.ArrayList(Arg) = .empty;
        var func = l.text(callee);
        defer l.calling(func) catch {};
        if (try l.function_named(callee)) |named| switch (named) {
            .name => |name| {
                func = name;
                // Codegen can't name the struct in `List(i64).init` from its text, so it's told
                if (kind(callee) == .field_expression and kind(callee.childByFieldName("value").?) == .call_expression) {
                    try l.instance_calls.put(
                        l.arena,
                        try call_key(l.arena, l.current, l.modules.of(node).path, node.startByte()),
                        .{ .name = name, .types = &.{} },
                    );
                }
            },
            .problem => |p| {
                try l.report(callee, p);
                return null;
            },
        } else switch (kind(callee)) {
            .identifier => {},
            .field_expression => {
                const object = callee.childByFieldName("value").?;
                const method = l.text(callee.childByFieldName("field").?);
                const name = l.text(object);
                const v = try l.value_var(object) orelse {
                    if (kind(object) == .identifier and !try l.check_declared(object)) return null;
                    try l.report(object, try std.fmt.allocPrint(l.arena, "can't tell the type of `{s}`", .{name}));
                    return null;
                };
                if (eql(v.type, syntax.allocator_type)) return l.allocator_call(
                    out,
                    node,
                    name,
                    method,
                    v.arena,
                );
                if (eql(v.type, io_type) and (eql(method, "async") or eql(method, "concurrent"))) return l.start_call(
                    out,
                    node,
                    object,
                    method,
                );
                if (eql(v.type, build_type) and eql_any(method, &.{ "add", "resource" })) return l.build_call(
                    out,
                    node,
                    object,
                    method,
                );
                if (std.mem.startsWith(u8, v.type, "[]")) return l.slot_call(
                    out,
                    node,
                    object,
                    v.type[2..],
                    method,
                );
                func = try l.qualified(v.type, method);
                const entry = l.receivers.get(func) orelse {
                    if (l.unstartable.contains(v.type)) return null;
                    try l.report(callee, try std.fmt.allocPrint(l.arena, "`{s}` has no method `{s}`", .{ v.type, method }));
                    return null;
                };
                if (!l.modules.visible(l.modules.of(callee), func)) {
                    const owner = l.modules.owners.get(func).?.module;
                    try l.report(callee, try std.fmt.allocPrint(
                        l.arena,
                        "`{s}` isn't `pub` in `{s}`",
                        .{ func[owner.id.len + 1 ..], owner.path },
                    ));
                    return null;
                }
                const receiver = entry orelse {
                    try l.report(callee, try std.fmt.allocPrint(
                        l.arena,
                        "`{s}` takes no parameters, so it can't be called on `{s}`",
                        .{ func, name },
                    ));
                    return null;
                };
                if (!eql(receiver.type orelse "", v.type)) {
                    try l.report(callee, try std.fmt.allocPrint(
                        l.arena,
                        "the first parameter of `{s}` isn't a `{s}`, so it can't be called on `{s}`",
                        .{ func, v.type, name },
                    ));
                    return null;
                }
                // A reference is passed on as it is; the checker compares its kind with the parameter's
                const path = try l.reached(out, object, "methods are called on names, fields, items and what calls give") orelse return null;
                // A reference is passed on as it is, and the checker compares its kind with the parameter's,
                // except that a method that only reads is lent it again: `get` works on a `&mut self`
                try args.append(l.arena, if (v.is_ref and receiver.kind != .ref) .{ .value = path } else Arg.of(receiver.kind, path));
            },
            else => {
                try l.report(callee, "only named functions can be called for now");
                return null;
            },
        }
        // A generic function's copy for the types given, which aren't arguments to it
        var types: []const usize = &.{};
        if (l.generics.contains(func)) {
            const made = try l.instantiate(node, func) orelse return null;
            func = made.name;
            types = made.types;
        }
        const arguments = node.childByFieldName("arguments").?;
        var i: u32 = 0;
        var ordinal: usize = 0;
        while (arguments.namedChild(i)) |a| : (i += 1) {
            if (kind(a) == .comment) continue;
            defer ordinal += 1;
            if (std.mem.indexOfScalar(usize, types, ordinal) != null) continue;
            try args.append(l.arena, try l.operand(out, a) orelse return null);
        }
        return .{ .func = func, .args = args.items };
    }

    fn allocator_call(l: *Lowerer, out: *std.ArrayList(Stmt), node: ts.Node, allocator: []const u8, method: []const u8, arena: bool) Allocator.Error!?Call {
        const arguments = node.childByFieldName("arguments").?;
        var args: std.ArrayList(ts.Node) = .empty;
        var i: u32 = 0;
        while (arguments.namedChild(i)) |a| : (i += 1) {
            if (kind(a) != .comment) try args.append(l.arena, a);
        }
        const self: Param = .{
            .name = "self",
            .effects = try l.arena.dupe(
                Effect,
                &.{.{ .name = syntax.allocator_type }},
            ),
        };
        if (eql(method, "create")) {
            const named = if (args.items.len == 1) try l.struct_named(args.items[0]) else null;
            const t = named orelse "";
            if (named == null) {
                try l.report(arguments, "`create` takes the type to allocate, such as `create(Bar)`");
                return null;
            }
            // So a new value is never uninitialized
            if (!l.defaulted.contains(t)) {
                try l.report(
                    arguments,
                    try std.fmt.allocPrint(
                        l.arena,
                        "`create({s})` needs every field of `{s}` to have a default",
                        .{ t, t },
                    ),
                );
                return null;
            }
            const pointer = try std.fmt.allocPrint(l.arena, "*{s}", .{t});
            const name = try std.fmt.allocPrint(l.arena, "{s}.create({s})", .{ syntax.allocator_type, t });
            try l.builtin(.{
                .name = name,
                .params = try l.arena.dupe(Param, &.{self}),
                .returns = try l.arena.dupe(
                    Effect,
                    &.{.{
                        .name = "own",
                        .args = try l.arena.dupe([]const u8, &.{pointer}),
                    }},
                ),
                .effects = try l.arena.dupe(Effect, &.{.{ .name = "fails" }}),
                .builtin = .{ .create = t },
            });
            const func = if (arena) try l.borrowed_from_arena(name, t) else name;
            return .{ .func = func, .args = try l.arena.dupe(Arg, &.{.{ .value = allocator }}) };
        }
        if (eql(method, "destroy")) {
            const target = if (args.items.len == 1) l.var_of(args.items[0]) else null;
            const t = if (target) |v| v.type else {
                try l.report(arguments, "`destroy` takes what to free, such as `destroy(p)` or `destroy(buf.data)`");
                return null;
            };
            const pointer = try std.fmt.allocPrint(l.arena, "*{s}", .{t});
            const value: Param = .{ .name = "value", .effects = try l.arena.dupe(Effect, &.{
                .{ .name = "own", .args = try l.arena.dupe([]const u8, &.{pointer}) },
                .{ .name = "frees" },
            }) };
            const name = try std.fmt.allocPrint(l.arena, "{s}.destroy({s})", .{ syntax.allocator_type, t });
            try l.builtin(.{
                .name = name,
                .params = try l.arena.dupe(Param, &.{ self, value }),
                .builtin = .{ .destroy = t },
            });
            const freed = try l.operand(out, args.items[0]) orelse return null;
            return .{ .func = name, .args = try l.arena.dupe(Arg, &.{ .{ .value = allocator }, freed }) };
        }
        if (eql(method, "alloc") or eql(method, "dupe")) {
            const allocating = eql(method, "alloc");
            const named = if (args.items.len == 2) try l.item_type(args.items[0]) else null;
            const item = named orelse {
                try l.report(arguments, if (allocating)
                    "`alloc` takes the item type and how many items, such as `alloc(i64, n)`"
                else
                    "`dupe` takes the item type and the items to copy, such as `dupe(u8, \"text\")`");
                return null;
            };
            if (!allocating and l.cleaned_up(item)) {
                try l.report(arguments, try std.fmt.allocPrint(
                    l.arena,
                    "`dupe` copies each item, but `{s}`s need cleanup, so they can't be copied",
                    .{item},
                ));
                return null;
            }
            const slice = try std.fmt.allocPrint(l.arena, "[]{s}", .{item});
            const name = (try l.allocator_fn(method, args.items)).?.name;
            const second: Param = if (allocating)
                .{ .name = "len", .effects = try l.arena.dupe(Effect, &.{.{ .name = "i64" }}) }
            else
                .{ .name = "items", .effects = try l.arena.dupe(
                    Effect,
                    &.{.{ .name = "ref", .args = try l.arena.dupe([]const u8, &.{slice}) }},
                ) };
            try l.builtin(.{
                .name = name,
                .params = try l.arena.dupe(Param, &.{ self, second }),
                .returns = try l.arena.dupe(
                    Effect,
                    &.{.{ .name = "own", .args = try l.arena.dupe([]const u8, &.{slice}) }},
                ),
                .effects = try l.arena.dupe(Effect, &.{.{ .name = "fails" }}),
                .builtin = if (allocating) .{ .alloc = item } else .{ .dupe = item },
            });
            const arg = try l.operand(out, args.items[1]) orelse return null;
            const func = if (arena) try l.borrowed_from_arena(name, slice) else name;
            return .{ .func = func, .args = try l.arena.dupe(Arg, &.{ .{ .value = allocator }, arg }) };
        }
        if (eql(method, "free")) {
            const found = if (args.items.len == 1) try l.allocator_fn(method, args.items) else null;
            const f = found orelse {
                try l.report(arguments, "`free` takes the owned slice to free, such as `free(xs)`");
                return null;
            };
            const value: Param = .{ .name = "value", .effects = try l.arena.dupe(Effect, &.{
                .{
                    .name = "own",
                    .args = try l.arena.dupe([]const u8, &.{try std.fmt.allocPrint(l.arena, "[]{s}", .{f.item})}),
                },
                .{ .name = "frees" },
            }) };
            try l.builtin(.{
                .name = f.name,
                .params = try l.arena.dupe(Param, &.{ self, value }),
                .builtin = .{ .free = f.item },
            });
            const freed = try l.operand(out, args.items[0]) orelse return null;
            return .{ .func = f.name, .args = try l.arena.dupe(Arg, &.{ .{ .value = allocator }, freed }) };
        }
        // `alloc.realloc(xs, n)` changes the owned slice in place, so its owner keeps it
        if (eql(method, "realloc")) {
            const found = if (args.items.len == 2) try l.allocator_fn(method, args.items) else null;
            const f = found orelse {
                try l.report(arguments, "`realloc` takes the owned slice to resize and its new length, such as `realloc(xs, n)`");
                return null;
            };
            // Growing leaves new items undefined among live ones, and shrinking drops some
            if (l.cleaned_up(f.item) and !std.mem.startsWith(u8, l.current, "std.")) {
                try l.report(arguments, try std.fmt.allocPrint(
                    l.arena,
                    "`realloc` would leave `{s}`s undefined or drop some, so only the standard library's containers resize these; use `std.list.List`",
                    .{f.item},
                ));
                return null;
            }
            const items: Param = .{ .name = "items", .effects = try l.arena.dupe(Effect, &.{
                .{
                    .name = "own",
                    .args = try l.arena.dupe([]const u8, &.{try std.fmt.allocPrint(l.arena, "[]{s}", .{f.item})}),
                },
                .{ .name = "keeps" },
            }) };
            const len: Param = .{ .name = "len", .effects = try l.arena.dupe(Effect, &.{.{ .name = "i64" }}) };
            try l.builtin(.{
                .name = f.name,
                .params = try l.arena.dupe(Param, &.{ self, items, len }),
                .effects = try l.arena.dupe(Effect, &.{.{ .name = "fails" }}),
                .builtin = .{ .realloc = f.item },
            });
            const resized = try l.operand(out, args.items[0]) orelse return null;
            const n = try l.operand(out, args.items[1]) orelse return null;
            return .{ .func = f.name, .args = try l.arena.dupe(Arg, &.{ .{ .value = allocator }, resized, n }) };
        }
        try l.report(node.childByFieldName("function").?, try std.fmt.allocPrint(
            l.arena,
            "`{s}` has no method `{s}`",
            .{ syntax.allocator_type, method },
        ));
        return null;
    }

    // `xs.take(i)` moves item `i` out of an owned slice and `xs.put(i, item)` moves one in, without the
    // checker following which items are there. The standard library's containers are built on them,
    // and say in their signatures what goes in and out. A channel's items are in the runtime's memory, so
    // `xs.store(channel, item)` and `xs.load(at)` copy one there and back, and `xs` only says what it is.
    fn slot_call(l: *Lowerer, out: *std.ArrayList(Stmt), node: ts.Node, object: ts.Node, item: []const u8, method: []const u8) Allocator.Error!?Call {
        const callee = node.childByFieldName("function").?;
        const which = std.meta.stringToEnum(enum { take, put, load, store }, method) orelse {
            try l.report(callee, try std.fmt.allocPrint(l.arena, "a slice has no method `{s}`", .{method}));
            return null;
        };
        const gives = which == .take or which == .load;
        if (!std.mem.startsWith(u8, l.current, "std.")) {
            try l.report(callee, try std.fmt.allocPrint(
                l.arena,
                "`{s}` moves one item {s} a slice without the checker following which items are there, so only the standard library uses it",
                .{ method, if (gives) "out of" else "into" },
            ));
            return null;
        }
        const slice = try std.fmt.allocPrint(l.arena, "[]{s}", .{item});
        const name = try std.fmt.allocPrint(l.arena, "{s}.{s}", .{ slice, method });
        const in_place = which == .take or which == .put;
        const items: Param = .{ .name = "items", .effects = try l.effect_list(&.{.{
            .name = if (in_place) "refmut" else "ref",
            .args = &.{slice},
        }}) };
        const raw = try l.effect_list(&.{.{ .name = "[*c]u8" }});
        const at: Param = .{ .name = "i", .effects = if (in_place) try l.effect_list(&.{.{ .name = "i64" }}) else raw };
        const value = try l.item_effects(item);
        if (!l.builtins.contains(name)) try l.builtin(if (gives) .{
            .name = name,
            .params = try l.arena.dupe(Param, &.{ items, at }),
            .returns = try std.mem.concat(
                l.arena,
                Effect,
                &.{ value, try l.effect_list(&.{.{
                    .name = "out",
                    .args = &.{"items"},
                }}) },
            ),
            .builtin = if (in_place) .{ .take = item } else .{ .load = item },
        } else .{
            .name = name,
            .params = try l.arena.dupe(Param, &.{ items, at, .{
                .name = "item",
                .effects = try std.mem.concat(l.arena, Effect, &.{
                    value,
                    try l.effect_list(&.{.{ .name = "into", .args = &.{"items"} }}),
                    if (l.cleaned_up(item)) &.{.{ .name = "moves" }} else &.{},
                }),
            } }),
            .returns = if (in_place) &.{} else raw,
            .builtin = if (in_place) .{ .put = item } else .{ .store = item },
        });
        const holder = try l.reached(
            out,
            object,
            "items are moved in and out of names and fields",
        ) orelse return null;
        var args: std.ArrayList(Arg) = .empty;
        try args.append(l.arena, if (in_place) .{ .ref_mut = holder } else .{ .ref = holder });
        const arguments = node.childByFieldName("arguments").?;
        var i: u32 = 0;
        while (arguments.namedChild(i)) |a| : (i += 1) {
            if (kind(a) != .comment) try args.append(l.arena, try l.operand(out, a) orelse return null);
        }
        return .{ .func = name, .args = args.items };
    }

    // `~File` is an `own<File>`, `&Bar` a `ref<Bar>`
    fn item_effects(l: *Lowerer, item: []const u8) Allocator.Error![]const Effect {
        if (std.mem.startsWith(u8, item, "~")) return l.effect_list(&.{.{
            .name = "own",
            .args = &.{item[1..]},
        }});
        if (std.mem.startsWith(u8, item, "&mut ")) return l.effect_list(&.{.{
            .name = "refmut",
            .args = &.{item[5..]},
        }});
        if (std.mem.startsWith(u8, item, "&")) return l.effect_list(&.{.{
            .name = "ref",
            .args = &.{item[1..]},
        }});
        return l.effect_list(&.{.{ .name = item }});
    }

    // Whether a value of this type must be consumed: it's owned, or holds something that is
    fn cleaned_up(l: *Lowerer, t: []const u8) bool {
        if (std.mem.startsWith(u8, t, "~")) return true;
        for (l.fields.get(t) orelse return false) |f| {
            for (f.effects) |e| {
                if (eql(e.name, "own")) return true;
                if (!eql(e.name, t) and l.cleaned_up(e.name)) return true;
            }
        }
        return false;
    }

    // A method of a struct a function makes is lowered, checked and compiled once something calls it
    fn calling(l: *Lowerer, func: []const u8) Allocator.Error!void {
        const method = l.made_methods.getPtr(func) orelse return;
        if (method.called) return;
        method.called = true;
        try l.called_methods.append(l.arena, func);
    }

    // `Allocator.init(self)`: an allocator that asks `self`. Its `alloc`, `resize` and `free` are called by
    // the runtime, so what they take and give is fixed. Each type has its own.
    fn allocator_init(l: *Lowerer, node: ts.Node) Allocator.Error!?[]const u8 {
        const arguments = node.childByFieldName("arguments").?;
        const arg = first_argument(node) orelse return l.no_state(arguments);
        if (arguments.namedChildCount() != 1) return l.no_state(arguments);
        const target = if (kind(arg) == .borrow_expression) arg.childByFieldName("value").? else arg;
        const v = l.var_of(target) orelse {
            try l.report(arg, try std.fmt.allocPrint(l.arena, "can't tell the type of `{s}`", .{l.text(arg)}));
            return null;
        };
        // `Allocator.arena(self)` is one whose memory is borrowed from `self`, freed all at once
        const way = l.text(node.childByFieldName("function").?.childByFieldName("field").?);
        const name = try std.fmt.allocPrint(l.arena, "{s}.{s}({s})", .{ syntax.allocator_type, way, v.type });
        if (l.builtins.contains(name)) return name;
        if (try l.not_allocating(v.type)) |why| {
            try l.report(arg, why);
            return null;
        }
        const allocator: Effect = .{ .name = syntax.allocator_type };
        const from: Effect = .{ .name = "from", .args = &.{"state"} };
        try l.builtin(.{ .name = name, .params = try l.arena.dupe(Param, &.{.{
            .name = "state",
            .effects = try l.effect_list(&.{.{ .name = "refmut", .args = &.{v.type} }}),
        }}), .returns = if (eql(way, "arena")) try l.effect_list(
            &.{ allocator, .{ .name = "arena" }, from },
        ) else try l.effect_list(
            &.{ allocator, from },
        ), .builtin = .{ .allocator = v.type } });
        return name;
    }

    fn no_state(l: *Lowerer, arguments: ts.Node) Allocator.Error!?[]const u8 {
        try l.report(arguments, "`Allocator.init` takes what allocates, such as `Allocator.init(self)`");
        return null;
    }

    fn effect_list(l: *Lowerer, list: []const Effect) Allocator.Error![]const Effect {
        const out = try l.arena.alloc(Effect, list.len);
        for (out, list) |*e, written| e.* = .{
            .name = written.name,
            .args = try l.arena.dupe([]const u8, written.args),
        };
        return out;
    }

    // Why `t` can't be an allocator: it needs the methods the runtime calls, as they are here
    fn not_allocating(l: *Lowerer, t: []const u8) Allocator.Error!?[]const u8 {
        const self: Param = .{
            .name = "self",
            .effects = try l.effect_list(&.{.{ .name = "refmut", .args = &.{t} }}),
        };
        const memory: Param = .{ .name = "memory", .effects = try l.effect_list(&.{.{ .name = "[*c]u8" }}) };
        const len: Param = .{ .name = "len", .effects = try l.effect_list(&.{.{ .name = "usize" }}) };
        const alignment: Param = .{ .name = "alignment", .effects = try l.effect_list(&.{.{ .name = "usize" }}) };
        const new_len: Param = .{ .name = "new_len", .effects = try l.effect_list(&.{.{ .name = "usize" }}) };
        const wanted = [_]FnDecl{
            .{
                .name = "alloc",
                .params = try l.arena.dupe(Param, &.{ self, len, alignment }),
                .returns = try l.effect_list(&.{.{ .name = "[*c]u8" }}),
            },
            .{
                .name = "resize",
                .params = try l.arena.dupe(Param, &.{ self, memory, len, alignment, new_len }),
                .returns = try l.effect_list(&.{.{ .name = "bool" }}),
            },
            .{
                .name = "free",
                .params = try l.arena.dupe(Param, &.{ self, memory, len, alignment }),
                .returns = try l.effect_list(&.{.{ .name = "void" }}),
            },
        };
        for (wanted) |want| {
            const node = l.methods.get(try l.qualified(t, want.name)) orelse {
                return try std.fmt.allocPrint(l.arena, "`{s}` can't be an allocator: it has no method `{s}`", .{ t, want.name });
            };
            const have = try l.signature(node);
            if (!same_signature(want, have)) return try std.fmt.allocPrint(
                l.arena,
                "`{s}` can't be an allocator: its `{s}` is `{s}`, but an allocator's is `{s}`",
                .{
                    t, want.name, try l.shown_signature(have), try l.shown_signature(want),
                },
            );
        }
        // The runtime calls them
        for (wanted) |want| try l.calling(try l.qualified(t, want.name));
        return null;
    }

    // What an arena's allocator makes is borrowed from it: `&mut Bar`, which needs no freeing and can't
    // outlive the arena. Code generation calls `name`, which this has the signature of for the checker.
    fn borrowed_from_arena(l: *Lowerer, name: []const u8, made: []const u8) Allocator.Error![]const u8 {
        const plain = l.builtins.get(name).?;
        const borrowed = try std.fmt.allocPrint(l.arena, "{s} in an arena", .{name});
        if (l.builtins.contains(borrowed)) return borrowed;
        var f = plain;
        f.name = borrowed;
        f.returns = try l.effect_list(&.{
            .{ .name = "refmut", .args = &.{made} },
            .{ .name = "from", .args = &.{"self"} },
        });
        try l.builtin(f);
        return borrowed;
    }

    const AllocatorFn = struct { name: []const u8, item: []const u8 = "", typed: bool = false };

    // Until there are generics, the type an allocator works with is part of its method's name:
    // `alloc.create(Bar)` calls `Allocator.create(Bar)`, and `alloc.free(xs)` calls `Allocator.free(i64)`.
    // `typed`: the first argument is that type, not a value.
    fn allocator_fn(l: *Lowerer, method: []const u8, args: []const ts.Node) Allocator.Error!?AllocatorFn {
        if (args.len == 0) return null;
        if (eql(method, "create") or eql(method, "alloc") or eql(method, "dupe")) {
            const t = try l.item_type(args[0]) orelse l.text(args[0]);
            return .{
                .name = try std.fmt.allocPrint(l.arena, "{s}.{s}({s})", .{ syntax.allocator_type, method, t }),
                .typed = true,
            };
        }
        const v = l.var_of(args[0]) orelse return null;
        if (eql(method, "destroy")) return .{ .name = try std.fmt.allocPrint(
            l.arena,
            "{s}.destroy({s})",
            .{ syntax.allocator_type, v.type },
        ) };
        if ((!eql(method, "free") and !eql(method, "realloc")) or !std.mem.startsWith(u8, v.type, "[]")) return null;
        const item = v.type[2..];
        return .{
            .name = try std.fmt.allocPrint(l.arena, "{s}.{s}({s})", .{ syntax.allocator_type, method, item }),
            .item = item,
        };
    }

    // `alloc(File, n)` makes `~File`s when every `File` needs cleanup
    fn item_type(l: *Lowerer, node: ts.Node) Allocator.Error!?[]const u8 {
        const written = l.text(node);
        if (kind(node) == .identifier) if (l.subst.get(written)) |t| return t;
        if (syntax.int_types.has(written) or eql(written, "f64") or eql(written, "f32") or eql(written, "bool")) return written;
        const name = try l.struct_named(node) orelse return null;
        return if (l.always_owned.contains(name)) try std.fmt.allocPrint(l.arena, "~{s}", .{name}) else name;
    }

    // The tagged union held at a path like `w.shape`, or `n.*` through a reference
    fn union_at(l: *Lowerer, path: []const u8) ?syntax.StructDecl {
        var parts = std.mem.splitScalar(u8, path, '.');
        var at = l.vars.get(parts.first()) orelse return null;
        while (parts.next()) |part| {
            if (eql(part, "*")) continue;
            const field = for (l.fields.get(at.type) orelse return null) |f| {
                if (eql(f.name, part)) break f;
            } else return null;
            at = l.type_of(field.effects) orelse return null;
        }
        const decl = l.kinds.get(at.type) orelse return null;
        return if (decl.kind == .tagged_union) decl else null;
    }

    // With `data: own<*Bytes>`, `buf.data` is a `Bytes`
    fn var_of(l: *Lowerer, node: ts.Node) ?Var {
        switch (kind(node)) {
            .identifier, .self => return l.vars.get(l.text(node)),
            .field_expression => {
                const owner = l.var_of(node.childByFieldName("value").?) orelse return null;
                const name = l.text(node.childByFieldName("field").?);
                for (l.fields.get(owner.type) orelse return null) |f| {
                    if (eql(f.name, name)) return l.type_of(f.effects);
                }
                return null;
            },
            else => return null,
        }
    }

    // The path of what a method is called on or a loop goes over, with what's worked out put in a
    // temporary first: in `make().pos.norm()`, `make()` is the call's temporary and `pos` its field.
    // `why` is said when it's something else.
    fn reached(l: *Lowerer, out: *std.ArrayList(Stmt), node: ts.Node, why: []const u8) Allocator.Error!?[]const u8 {
        switch (kind(node)) {
            .identifier, .self => return l.text(node),
            .parenthesized_expression => return l.reached(out, node.namedChild(0).?, why),
            .call_expression, .try_expression, .catch_expression => return if (try l.temporary(out, node)) l.text(node) else null,
            .orelse_expression, .switch_expression, .if_expression => {
                _ = try l.given(out, l.text(node), node, null);
                return l.text(node);
            },
            .field_expression => {
                const base = try l.reached(out, node.childByFieldName("value").?, why) orelse return null;
                return try std.fmt.allocPrint(l.arena, "{s}.{s}", .{ base, l.text(node.childByFieldName("field").?) });
            },
            .index_expression => {
                const base = try l.reached(out, node.childByFieldName("value").?, why) orelse return null;
                try l.reads(out, node.childByFieldName("index").?);
                return try std.fmt.allocPrint(l.arena, "{s}[]", .{base});
            },
            .dereference_expression => {
                const base = try l.reached(out, node.childByFieldName("value").?, why) orelse return null;
                return try std.fmt.allocPrint(l.arena, "{s}.*", .{base});
            },
            else => {
                try l.report(node, why);
                return null;
            },
        }
    }

    // As `var_of`, and also what an item or a call's result is: `pts[0]` and `make(3)` are `Point`s
    fn value_var(l: *Lowerer, node: ts.Node) Allocator.Error!?Var {
        switch (kind(node)) {
            .index_expression => {
                if (part_bounds(node) != null) return null;
                const of = try l.value_var(node.childByFieldName("value").?) orelse return null;
                return .{ .type = element_of(of.type) orelse return null, .is_ref = false };
            },
            .field_expression => {
                const owner = try l.value_var(node.childByFieldName("value").?) orelse return null;
                const name = l.text(node.childByFieldName("field").?);
                for (l.fields.get(owner.type) orelse return null) |f| {
                    if (eql(f.name, name)) return l.type_of(f.effects);
                }
                return null;
            },
            .call_expression => return l.returned(node),
            .try_expression, .catch_expression => return l.value_var(node.childByFieldName("value").?),
            .parenthesized_expression => return l.value_var(node.namedChild(0).?),
            .dereference_expression => {
                const of = try l.value_var(node.childByFieldName("value").?) orelse return null;
                return .{ .type = of.type, .is_ref = false };
            },
            else => return l.var_of(node),
        }
    }

    fn returned(l: *Lowerer, node: ts.Node) Allocator.Error!?Var {
        const callee = node.childByFieldName("function").?;
        const func = if (try l.function_named(callee)) |named| switch (named) {
            .name => |name| name,
            .problem => return null,
        } else if (kind(callee) == .field_expression) blk: {
            const owner = try l.value_var(callee.childByFieldName("value").?) orelse return null;
            break :blk try l.qualified(owner.type, l.text(callee.childByFieldName("field").?));
        } else return null;
        return l.type_of(l.returning.get(func) orelse return null);
    }

    // A function named where its call is started, as it's named across the program
    fn started_function(l: *Lowerer, node: ts.Node, written: []const u8) Allocator.Error!?[]const u8 {
        if (l.signatures.contains(written)) return written;
        if (try l.modules.resolve(l.arena, l.modules.of(node), written)) |f| switch (f) {
            .function => |name| if (try l.has_signature(name)) return name,
            .problem => |p| {
                try l.report(node, p);
                return null;
            },
            else => {},
        };
        const said = try std.fmt.allocPrint(l.arena, "{x}:{s}", .{ @intFromPtr(l.modules.of(node)), written });
        if (l.unstartable.contains(said)) return null;
        try l.unstartable.put(l.arena, said, {});
        try l.report(node, try std.fmt.allocPrint(
            l.arena,
            "`{s}` isn't a function declared at the top of a file, so its call can't be started on its own yet",
            .{written},
        ));
        return null;
    }

    // The same, where it's been reported already
    fn started_function_quietly(l: *Lowerer, node: ts.Node) Allocator.Error!?[]const u8 {
        const written = l.modules.text(node);
        if (l.signatures.contains(written)) return written;
        const found = try l.modules.resolve(l.arena, l.modules.of(node), written) orelse return null;
        if (found != .function or !try l.has_signature(found.function)) return null;
        return found.function;
    }

    // What `io.async(f, ...)` gives: an owned handle to the call, which `await` or `cancel` consumes,
    // giving what `f` returns
    fn future_of(l: *Lowerer, f: []const u8) Allocator.Error![]const u8 {
        const name = try std.fmt.allocPrint(l.arena, "{s}({s})", .{ future_type, f });
        if (l.types.contains(name)) return name;
        const sig = l.signatures.get(f).?;
        try l.types.put(l.arena, name, {});
        try l.always_owned.put(l.arena, name, {});
        try l.futures.append(l.arena, .{
            .name = name,
            .fields = try l.arena.dupe(syntax.StructField, &.{.{
                .name = "handle",
                .effects = try l.arena.dupe(Effect, &.{.{ .name = "[*c]u8" }}),
                .public = false,
            }}),
            .effects = try l.arena.dupe(Effect, &.{.{ .name = "own" }}),
            .module = "std.io",
        });
        const self: Param = .{ .name = "self", .effects = try l.arena.dupe(Effect, &.{
            .{ .name = "own", .args = try l.arena.dupe([]const u8, &.{name}) },
            .{ .name = "frees" },
        }) };
        var effects: std.ArrayList(Effect) = .empty;
        try effects.append(l.arena, .{ .name = "suspends" });
        if (sig.can_fail()) try effects.append(l.arena, .{ .name = "fails" });
        for ([_][]const u8{ "await", "cancel" }) |m| {
            const method = try l.qualified(name, m);
            try l.receivers.put(l.arena, method, .{ .type = name, .kind = .value });
            try l.returning.put(l.arena, method, sig.returns);
            try l.builtin(.{
                .name = method,
                .params = try l.arena.dupe(Param, &.{self}),
                .returns = sig.returns,
                .effects = effects.items,
                .builtin = if (eql(m, "await")) .{ .await_call = f } else .{ .cancel = f },
            });
        }
        return name;
    }

    // `io.async(fetch, io, "a")`: `fetch` starts on its own, given the rest, and what it does to the
    // outside world is done by starting it. `io.concurrent` fails when the `Io` can't run it alongside.
    fn start_call(l: *Lowerer, out: *std.ArrayList(Stmt), node: ts.Node, object: ts.Node, method: []const u8) Allocator.Error!?Call {
        const arguments = node.childByFieldName("arguments").?;
        var i: u32 = 0;
        while (arguments.namedChild(i)) |a| : (i += 1) if (kind(a) != .comment) break;
        const first = arguments.namedChild(i) orelse {
            try l.report(arguments, try std.fmt.allocPrint(
                l.arena,
                "`{s}` takes the function to run, then what it's given",
                .{method},
            ));
            return null;
        };
        const f = try l.started_function(first, l.modules.text(first)) orelse return null;
        const future = try l.future_of(f);
        const sig = l.signatures.get(f).?;
        const concurrent = eql(method, "concurrent");
        const name = try std.fmt.allocPrint(l.arena, "{s}.{s}({s})", .{ io_type, method, f });
        var effects: std.ArrayList(Effect) = .empty;
        if (concurrent) try effects.append(l.arena, .{ .name = "fails" });
        if (sig.is_irrevocable() and !sig.has_call_effect("io")) try effects.append(l.arena, .{ .name = "io" });
        for (sig.effects) |e| {
            if (eql_any(e.name, &.{ "fails", "irrevocable", "suspends", "snapshot", "undo", "effect" })) continue;
            try effects.append(l.arena, e);
        }
        const io_param: Param = .{ .name = "io", .effects = try l.arena.dupe(Effect, &.{.{ .name = io_type }}) };
        try l.builtin(.{
            .name = name,
            .params = try std.mem.concat(l.arena, Param, &.{ &.{io_param}, sig.params }),
            .returns = try l.arena.dupe(Effect, &.{.{
                .name = "own",
                .args = try l.arena.dupe([]const u8, &.{future}),
            }}),
            .effects = effects.items,
            .builtin = if (concurrent) .{ .concurrent = f } else .{ .start = f },
        });
        var args: std.ArrayList(Arg) = .empty;
        try args.append(l.arena, .{ .value = try l.reached(
            out,
            object,
            "methods are called on names, fields, items and what calls give",
        ) orelse return null });
        i += 1;
        while (arguments.namedChild(i)) |a| : (i += 1) {
            if (kind(a) == .comment) continue;
            try args.append(l.arena, try l.operand(out, a) orelse return null);
        }
        return .{ .func = name, .args = args.items };
    }

    // `b.add(pack, image)` records a call to `pack`, given `image` once the build runs it, and gives a
    // `Node` for what it returns. `b.resource(Db, .{ ... })` gives a `Resource` for a `Db` that nodes share.
    fn build_call(l: *Lowerer, out: *std.ArrayList(Stmt), node: ts.Node, object: ts.Node, method: []const u8) Allocator.Error!?Call {
        const arguments = node.childByFieldName("arguments").?;
        const adds = eql(method, "add");
        const first = first_given(arguments) orelse {
            try l.report(arguments, if (adds)
                "`add` takes the function a node calls, then what it's given"
            else
                "`resource` takes the type nodes share, then its value");
            return null;
        };
        const about = if (adds)
            try l.node_function(first) orelse return null
        else
            try l.type_given(first) orelse return null;
        const name = try std.fmt.allocPrint(l.arena, "{s}.{s}({s})", .{ build_type, method, about });
        var takes: std.ArrayList(Param) = .empty;
        try takes.append(l.arena, .{
            .name = "b",
            .effects = try l.effect_list(&.{.{
                .name = "refmut",
                .args = &.{build_type},
            }}),
        });
        var gives: []const u8 = undefined;
        if (adds) {
            const sig = l.signatures.get(about).?;
            for (sig.params, 0..) |p, i| {
                if (i == 0 and syntax.takes_run(p)) continue;
                try takes.append(
                    l.arena,
                    .{
                        .name = p.name,
                        .effects = if (syntax.shared_type(p)) |t| try l.effect_list(&.{.{
                            .name = try l.make_type(node, "std.Build.Resource", &.{t}),
                        }}) else p.effects,
                    },
                );
            }
            gives = try l.make_type(node, "std.Build.Node", &.{if (l.type_of(sig.returns)) |v|
                v.type
            else if (sig.returns.len > 0)
                sig.returns[0].name
            else
                "void"});
        } else {
            try takes.append(l.arena, .{ .name = "value", .effects = try l.effect_list(&.{.{ .name = about }}) });
            gives = try l.make_type(node, "std.Build.Resource", &.{about});
        }
        try l.builtin(.{
            .name = name,
            .params = takes.items,
            .returns = try l.effect_list(&.{.{ .name = gives }}),
            .builtin = if (adds) .{ .node = about } else .{ .resource = about },
        });
        try l.instance_calls.put(
            l.arena,
            try call_key(l.arena, l.current, l.modules.of(node).path, node.startByte()),
            .{ .name = name, .types = &.{0} },
        );
        var args: std.ArrayList(Arg) = .empty;
        const holder = try l.reached(out, object, "methods are called on names, fields, items and what calls give") orelse return null;
        const v = (try l.value_var(object)).?;
        try args.append(l.arena, if (v.is_ref) .{ .value = holder } else .{ .ref_mut = holder });
        var i: u32 = 0;
        while (arguments.namedChild(i)) |a| : (i += 1) {
            if (kind(a) == .comment or a.startByte() == first.startByte()) continue;
            try args.append(l.arena, try l.operand(out, a) orelse return null);
        }
        if (args.items.len != takes.items.len) {
            try l.report(arguments, try std.fmt.allocPrint(l.arena, "`{s}` takes {d} argument{s} here, but is given {d}", .{
                about, takes.items.len - 1, if (takes.items.len == 2) "" else "s", args.items.len - 1,
            }));
            return null;
        }
        return .{ .func = name, .args = args.items };
    }

    fn node_function(l: *Lowerer, node: ts.Node) Allocator.Error!?[]const u8 {
        const written = l.modules.text(node);
        if (try l.modules.resolve(l.arena, l.modules.of(node), written)) |f| switch (f) {
            .function => |name| if (try l.has_signature(name)) return name,
            .problem => |p| {
                try l.report(node, p);
                return null;
            },
            else => {},
        };
        try l.report(node, try std.fmt.allocPrint(
            l.arena,
            "`{s}` isn't a function declared at the top of a file, so a node can't call it",
            .{written},
        ));
        return null;
    }

    fn warn(l: *Lowerer, node: ts.Node, message: []const u8) Allocator.Error!void {
        try l.warnings.append(l.arena, .{ .level = .warning, .message = message, .place = l.modules.place(node) });
    }

    // `f: ~std.io.Future(g) = io.async(g, ...);` with `f` awaited by the next statement: a plain call says
    // the same
    fn check_started(l: *Lowerer, node: ts.Node, next: ts.Node) Allocator.Error!void {
        if (kind(node) != .declaration) return;
        const value = node.childByFieldName("value") orelse return;
        if (kind(value) != .call_expression) return;
        const callee = value.childByFieldName("function").?;
        if (kind(callee) != .field_expression or !eql(l.modules.text(callee.childByFieldName("field").?), "async")) return;
        const name = l.modules.text(node.childByFieldName("name").?);
        // One the statement also gives to a function can't be a plain call
        if (!awaits(l.modules, next, name) or times_named(l.modules, next, name) > 1) return;
        try l.warn(next, try std.fmt.allocPrint(
            l.arena,
            "`{s}` is awaited as soon as it's started, so nothing runs alongside it: a plain call says the same",
            .{name},
        ));
    }

    fn builtin(l: *Lowerer, f: FnDecl) Allocator.Error!void {
        if (l.builtins.contains(f.name)) return;
        var extern_fn = f;
        extern_fn.body = null;
        extern_fn.place = l.needed_by orelse l.place;
        try l.builtins.put(l.arena, f.name, extern_fn);
    }

    fn operand(l: *Lowerer, out: *std.ArrayList(Stmt), node: ts.Node) Allocator.Error!?Arg {
        switch (kind(node)) {
            .identifier, .self => return .{ .value = l.text(node) },
            .string => return .{ .ref = l.text(node) },
            // `free(buf.data)` passes the field itself
            .field_expression, .index_expression, .dereference_expression => if (try l.path_of(node)) |x| {
                try l.index_reads(out, node);
                return .{ .value = x };
            },
            // A literal argument is built under its own text, like any other temporary
            .binary_expression,
            .unary_expression,
            .parenthesized_expression,
            .struct_literal,
            .array_literal,
            .orelse_expression,
            .switch_expression,
            .if_expression,
            => {
                if (!try l.given(out, l.text(node), node, null)) try l.reads(out, node);
                return .{ .value = l.text(node) };
            },
            .borrow_expression => {
                const target = node.childByFieldName("value").?;
                // As far as ownership goes, borrowing part of a value borrows all of it
                const x = root_name(l, target) orelse {
                    try l.report(target, "only names and their fields can be borrowed for now");
                    return null;
                };
                try l.index_reads(out, target);
                const mutable = kind(node.namedChild(0).?) == .mutable;
                return if (mutable) .{ .ref_mut = x } else .{ .ref = x };
            },
            else => {},
        }
        if (!try l.temporary(out, node)) return null;
        return .{ .value = l.text(node) };
    }

    fn temporary(l: *Lowerer, out: *std.ArrayList(Stmt), node: ts.Node) Allocator.Error!bool {
        if (!is_call_form(node)) {
            try l.reads(out, node);
            return true;
        }
        const c = try l.call_form(out, node, l.text(node)) orelse return false;
        try out.append(l.arena, .{ .let_call = .{ .name = l.text(node), .call = c } });
        return true;
    }

    // `b.x > 1 && !b.dirty` reads `b.x` and `b.dirty`; what's computed from them doesn't matter to ownership
    fn reads(l: *Lowerer, out: *std.ArrayList(Stmt), node: ts.Node) Allocator.Error!void {
        switch (kind(node)) {
            .identifier, .self => try out.append(l.arena, .{ .read = l.text(node) }),
            .integer, .float, .string, .char, .boolean, .null, .error_value, .comment, .enum_literal => {},
            .field_expression, .index_expression, .dereference_expression => if (kind(node) == .field_expression and try l.variant_named(node) != null) {} else if (try l.path_of(node)) |x| {
                try l.index_reads(out, node);
                try out.append(l.arena, .{ .read = x });
            } else {
                try l.reads(out, node.childByFieldName("value").?);
                if (node.childByFieldName("index")) |index| try l.reads(out, index);
            },
            .borrow_expression, .field_initializer => try l.reads(out, node.childByFieldName("value").?),
            .builtin_call => try l.reads(out, node.childByFieldName("arguments").?),
            .binary_expression, .unary_expression, .parenthesized_expression, .struct_literal, .array_literal, .range, .arguments => {
                var i: u32 = 0;
                while (node.namedChild(i)) |child| : (i += 1) {
                    try l.reads(out, child);
                }
            },
            .call_expression, .try_expression, .catch_expression => _ = try l.temporary(out, node),
            .orelse_expression => try l.fallback(out, l.text(node), node, null),
            .switch_expression => try l.choose(out, node, l.text(node), null),
            .if_expression => try l.branch(out, node, l.text(node), null),
            .struct_expression => try l.report(
                node,
                "a `struct { ... }` is what a function that makes a type returns: `fn List(T: type) -> type { return struct { ... }; }`",
            ),
            else => try l.report(node, try std.fmt.allocPrint(l.arena, "`{s}` isn't lowered yet", .{node.kind()})),
        }
    }

    fn check_declared(l: *Lowerer, node: ts.Node) Allocator.Error!bool {
        const name = l.modules.text(node);
        const m = l.modules.of(node);
        if (l.in_scope.contains(name) or l.subst.contains(name)) return true;
        if (m.decls.contains(name) or m.imports.contains(name) or l.types.contains(name)) return true;
        // A type can be given too: `gpa.create(i64)`
        if (syntax.int_types.has(name) or eql_any(name, &.{ "f64", "f32", "bool", "void", syntax.allocator_type })) return true;
        // What's looked at more than once is said once
        const said = try std.fmt.allocPrint(l.arena, "{x}:{d}", .{ @intFromPtr(m), node.startByte() });
        if ((try l.undeclared.getOrPut(l.arena, said)).found_existing) return false;
        try l.report(node, try std.fmt.allocPrint(l.arena, "`{s}` isn't declared", .{name}));
        return false;
    }

    fn expr(l: *Lowerer, node: ts.Node) Allocator.Error!Expr {
        const e = try l.expr_of(node);
        // What's in parentheses, or after a `try`, keeps its own
        const key = e.key() orelse return e;
        const at = try l.spans.getOrPut(l.arena, key);
        if (!at.found_existing) at.value_ptr.* = .{ .start = node.startByte(), .end = node.endByte() };
        return e;
    }

    fn expr_of(l: *Lowerer, node: ts.Node) Allocator.Error!Expr {
        switch (kind(node)) {
            .identifier, .self => {
                _ = try l.check_declared(node);
                // Its own copy, since what tells expressions apart is where they're kept
                return .{ .name = try l.arena.dupe(u8, l.text(node)) };
            },
            .integer => return .{ .literal = .{ .integer = l.text(node) } },
            .float => return .{ .literal = .{ .float = l.text(node) } },
            .builtin_call => {
                const name = l.text(node.childByFieldName("name").?);
                const to = conversions.get(name) orelse {
                    try l.report(node, try std.fmt.allocPrint(l.arena, "unknown builtin `{s}`", .{name}));
                    return .{ .other = &.{} };
                };
                const args = node.childByFieldName("arguments").?;
                var values: std.ArrayList(Expr) = .empty;
                var i: u32 = 0;
                while (args.namedChild(i)) |a| : (i += 1) {
                    if (kind(a) != .comment) try values.append(l.arena, try l.expr(a));
                }
                if (values.items.len != 1) {
                    try l.report(node, try std.fmt.allocPrint(l.arena, "`{s}` takes one value", .{name}));
                    return .{ .other = values.items };
                }
                const conversion = try l.arena.create(Expr.Conversion);
                conversion.* = .{ .to = to, .value = values.items[0] };
                return .{ .conversion = conversion };
            },
            .string => {
                _ = try l.bytes_of(node);
                return .{ .literal = .{ .string = l.text(node) } };
            },
            .char => {
                if (try l.bytes_of(node)) |bytes| if (bytes.len != 1) {
                    try l.report(node, try std.fmt.allocPrint(
                        l.arena,
                        "`{s}` is {d} bytes, but a character literal is one",
                        .{ l.text(node), bytes.len },
                    ));
                };
                return .{ .literal = .{ .char = l.text(node) } };
            },
            .boolean => return .{ .literal = .{ .boolean = eql(l.text(node), "true") } },
            .negative => {
                const negated = try l.arena.create(Expr.Unary);
                negated.* = .{ .op = "-", .value = .{ .literal = .{ .integer = l.text(node.namedChild(0).?) } } };
                return .{ .unary = negated };
            },
            .null => return .{ .literal = .null },
            .error_value => return .{ .other = &.{} },
            .enum_literal => return .{ .literal = .{ .tag = .{ .name = l.text(node.childByFieldName("name").?) } } },
            .parenthesized_expression => return l.expr(node.namedChild(0).?),
            .field_expression => {
                if (try l.variant_named(node)) |variant| return .{ .literal = .{ .tag = variant } };
                const field = try l.arena.create(Expr.Field);
                field.* = .{
                    .value = try l.expr(node.childByFieldName("value").?),
                    .name = l.text(node.childByFieldName("field").?),
                };
                return .{ .field = field };
            },
            .dereference_expression => {
                const value = try l.arena.create(Expr);
                value.* = try l.expr(node.childByFieldName("value").?);
                return .{ .deref = value };
            },
            .borrow_expression => {
                const borrowed = try l.arena.create(Expr.Borrowed);
                borrowed.* = .{
                    .value = try l.expr(node.childByFieldName("value").?),
                    .exclusive = kind(node.namedChild(0).?) == .mutable,
                };
                return .{ .borrow = borrowed };
            },
            .call_expression => {
                var args: std.ArrayList(Expr) = .empty;
                var nodes: std.ArrayList(ts.Node) = .empty;
                const arguments = node.childByFieldName("arguments").?;
                var i: u32 = 0;
                while (arguments.namedChild(i)) |a| : (i += 1) {
                    if (kind(a) == .comment) continue;
                    try args.append(l.arena, try l.expr(a));
                    try nodes.append(l.arena, a);
                }
                const callee = node.childByFieldName("function").?;
                if (allocator_init_callee(l.modules, callee)) {
                    return .{ .call = .{ .func = try l.allocator_init(node), .args = args.items } };
                }
                var receiver: ?*const Expr = null;
                var func = try l.callee_name(callee);
                const named = try l.function_named(callee);
                if (kind(callee) == .field_expression and named == null) {
                    const object = try l.arena.create(Expr);
                    object.* = try l.expr(callee.childByFieldName("value").?);
                    receiver = object;
                    const v = l.var_of(callee.childByFieldName("value").?);
                    const method = l.modules.text(callee.childByFieldName("field").?);
                    // `io.async(fetch, ...)` is the call made for `fetch`, which isn't given itself
                    if (v != null and eql(v.?.type, io_type) and (eql(method, "async") or eql(method, "concurrent")) and nodes.items.len > 0) {
                        if (try l.started_function_quietly(nodes.items[0])) |f| {
                            func = try std.fmt.allocPrint(l.arena, "{s}.{s}({s})", .{ io_type, method, f });
                            args.items = args.items[1..];
                        }
                    }
                    if (v != null and eql(v.?.type, build_type) and eql_any(method, &.{ "add", "resource" }) and nodes.items.len > 0) {
                        const about = if (eql(method, "add")) try l.node_function(nodes.items[0]) else try l.type_given(nodes.items[0]);
                        if (about) |name| {
                            func = try std.fmt.allocPrint(l.arena, "{s}.{s}({s})", .{ build_type, method, name });
                            args.items = args.items[1..];
                        }
                    }
                    if (v != null and eql(v.?.type, syntax.allocator_type)) {
                        if (try l.allocator_fn(l.text(callee.childByFieldName("field").?), nodes.items)) |f| {
                            func = f.name;
                            if (f.typed) args.items = args.items[1..];
                            // The statement this is in makes it
                            if (v.?.arena and f.typed) func = try std.fmt.allocPrint(l.arena, "{s} in an arena", .{f.name});
                        }
                    }
                }
                if (func) |name| if (l.generics.contains(name)) {
                    if (try l.instantiate(node, name)) |made| {
                        func = made.name;
                        var kept: std.ArrayList(Expr) = .empty;
                        for (args.items, 0..) |a, ordinal| {
                            if (std.mem.indexOfScalar(usize, made.types, ordinal) == null) try kept.append(l.arena, a);
                        }
                        args.items = kept.items;
                    }
                };
                return .{ .call = .{ .func = func, .args = args.items, .receiver = receiver } };
            },
            .try_expression => return l.expr(node.childByFieldName("value").?),
            .catch_expression => {
                var e = try l.expr(node.childByFieldName("value").?);
                if (e == .call) e.call.handled = true;
                return e;
            },
            .switch_expression => return l.choice(node, true),
            .if_expression => {
                const yes = try l.arena.dupe(Expr, &.{.{ .literal = .{ .boolean = true } }});
                const outer = l.in_scope.count();
                if (node.childByFieldName("capture")) |held| try l.introduce(held.childByFieldName("name").?);
                const given_then = try l.expr(node.childByFieldName("consequence").?);
                l.in_scope.shrinkRetainingCapacity(outer);
                const c = try l.arena.create(Expr.Choice);
                c.* = .{
                    .value = try l.expr(node.childByFieldName("condition").?),
                    .from_if = true,
                    .arms = try l.arena.dupe(Expr.Choice.Arm, &.{
                        .{ .patterns = yes, .gives = given_then },
                        .{ .patterns = &.{}, .gives = try l.expr(node.childByFieldName("alternative").?) },
                    }),
                };
                return .{ .choice = c };
            },
            .orelse_expression => {
                const either = try l.arena.create(Expr.Fallback);
                const other = node.childByFieldName("handler").?;
                either.* = .{
                    .value = try l.expr(node.childByFieldName("value").?),
                    // One that leaves gives nothing, and is lowered as a statement of its own
                    .other = if (leaves(other)) .{ .other = &.{} } else try l.expr(other),
                };
                return .{ .fallback = either };
            },
            .binary_expression => {
                const binary = try l.arena.create(Expr.Binary);
                binary.* = .{
                    .op = l.text(node.childByFieldName("operator").?),
                    .left = try l.expr(node.childByFieldName("left").?),
                    .right = try l.expr(node.childByFieldName("right").?),
                };
                return .{ .binary = binary };
            },
            .unary_expression => {
                const unary = try l.arena.create(Expr.Unary);
                unary.* = .{
                    .op = l.text(node.childByFieldName("operator").?),
                    .value = try l.expr(node.childByFieldName("value").?),
                };
                return .{ .unary = unary };
            },
            .index_expression => {
                if (part_bounds(node)) |range| {
                    const part = try l.arena.create(Expr.Part);
                    part.* = .{
                        .value = try l.expr(node.childByFieldName("value").?),
                        .start = try l.expr(range.childByFieldName("start").?),
                        .end = if (range.childByFieldName("end")) |end| try l.expr(end) else null,
                    };
                    return .{ .part = part };
                }
                const index = try l.arena.create(Expr.Index);
                index.* = .{
                    .value = try l.expr(node.childByFieldName("value").?),
                    .index = try l.expr(node.childByFieldName("index").?),
                };
                return .{ .index = index };
            },
            .array_literal => {
                var items: std.ArrayList(Expr) = .empty;
                var i: u32 = 0;
                while (node.namedChild(i)) |child| : (i += 1) {
                    if (kind(child) != .comment) try items.append(l.arena, try l.expr(child));
                }
                return .{ .array_literal = items.items };
            },
            .struct_literal => {
                var fields: std.ArrayList(Expr.FieldValue) = .empty;
                var i: u32 = 0;
                while (node.namedChild(i)) |child| : (i += 1) {
                    if (kind(child) != .field_initializer) continue;
                    try fields.append(l.arena, .{
                        .name = l.text(child.childByFieldName("name").?),
                        .value = try l.expr(child.childByFieldName("value").?),
                    });
                }
                return .{ .struct_literal = fields.items };
            },
            else => {
                var parts: std.ArrayList(Expr) = .empty;
                var i: u32 = 0;
                while (node.namedChild(i)) |child| : (i += 1) {
                    if (kind(child) != .comment) try parts.append(l.arena, try l.expr(child));
                }
                return .{ .other = parts.items };
            },
        }
    }

    fn bytes_of(l: *Lowerer, node: ts.Node) Allocator.Error!?[]const u8 {
        return try syntax.unescape(l.arena, l.text(node)) orelse {
            try l.report(node, "this has an escape that isn't one of \\n \\t \\r \\0 \\\\ \\' \\\" \\xNN");
            return null;
        };
    }

    fn callee_name(l: *Lowerer, callee: ts.Node) Allocator.Error!?[]const u8 {
        if (try l.function_named(callee)) |named| return switch (named) {
            .name => |name| name,
            .problem => null,
        };
        if (kind(callee) == .identifier) return l.text(callee);
        if (kind(callee) != .field_expression) return null;
        const object = callee.childByFieldName("value").?;
        const method = l.text(callee.childByFieldName("field").?);
        const v = l.var_of(object) orelse return null;
        return try l.qualified(v.type, method);
    }

    fn params(l: *Lowerer, node: ts.Node) Allocator.Error![]const Param {
        var out: std.ArrayList(Param) = .empty;
        var i: u32 = 0;
        while (node.namedChild(i)) |p| : (i += 1) {
            try out.append(l.arena, .{
                .name = l.text(p.childByFieldName("name").?),
                .effects = try l.field_effects(p, "effects"),
            });
        }
        return out.items;
    }

    // `waiting: [bool, private] = false,`: only the file that declares the struct can name it
    fn struct_field(l: *Lowerer, member: ts.Node) Allocator.Error!syntax.StructField {
        return .{
            .name = l.text(member.childByFieldName("name").?),
            .effects = try l.field_effects(member, "effects"),
            .has_default = member.childByFieldName("default") != null,
            // A union's fields are what it is, as an enum's are
            .public = kind(member) != .field_declaration or member.childByFieldName("visibility") != null,
        };
    }

    fn field_effects(l: *Lowerer, node: ts.Node, field: []const u8) Allocator.Error![]const Effect {
        var out: std.ArrayList(Effect) = .empty;
        var i: u32 = 0;
        while (node.namedChild(i)) |child| : (i += 1) {
            if (kind(child) == .nullable_marker) {
                try out.append(l.arena, .{ .name = "nullable" });
            } else if (eql(node.fieldNameForNamedChild(i) orelse "", field)) {
                try l.append_effects(&out, child);
            }
        }
        return out.items;
    }

    // An `effect`, or an `effect_list` of them
    fn append_effects(l: *Lowerer, out: *std.ArrayList(Effect), node: ts.Node) Allocator.Error!void {
        if (kind(node) == .effect) return l.append_effect(out, node);
        var i: u32 = 0;
        while (node.namedChild(i)) |e| : (i += 1) {
            if (kind(e) == .nullable_marker) {
                try out.append(l.arena, .{ .name = "nullable" });
            } else try l.append_effect(out, e);
        }
    }

    // A bundle is its effects, put in where it's named, with what it's given in place of its parameters.
    // One it brings that's already there is left out.
    fn append_effect(l: *Lowerer, out: *std.ArrayList(Effect), node: ts.Node) Allocator.Error!void {
        const bundle = try l.bundle_named(node) orelse return out.append(l.arena, try l.effect(node));
        const decl = l.bundles.get(bundle).?;
        var filling: std.array_hash_map.String([]const u8) = .empty;
        var parameters: std.ArrayList([]const u8) = .empty;
        if (decl.childByFieldName("parameters")) |declared| {
            var i: u32 = 0;
            while (declared.namedChild(i)) |p| : (i += 1) {
                if (kind(p) != .comment) try parameters.append(l.arena, l.text(p));
            }
        }
        var values: std.ArrayList(ts.Node) = .empty;
        if (node.namedChild(1)) |arguments| {
            var i: u32 = 0;
            while (arguments.namedChild(i)) |a| : (i += 1) {
                if (kind(a) != .comment) try values.append(l.arena, a);
            }
        }
        if (parameters.items.len == 0 and values.items.len > 0) return l.report(node, try std.fmt.allocPrint(
            l.arena,
            "`{s}` is a bundle of effects, which takes no values",
            .{l.text(node)},
        ));
        if (parameters.items.len != values.items.len) return l.report(node, try std.fmt.allocPrint(
            l.arena,
            "`{s}` takes {d} value{s}, but is given {d}",
            .{
                bundle, parameters.items.len, if (parameters.items.len == 1) "" else "s", values.items.len,
            },
        ));
        for (parameters.items, values.items) |name, v| {
            try filling.put(l.arena, name, if (kind(v) == .effect) try l.typed(v, l.text(v)) else try l.state_written(v));
        }
        for (l.expanding.items, 0..) |outer, i| if (eql(outer, bundle)) {
            const through = l.expanding.items[i + 1 ..];
            if (through.len == 0) return l.report(node, try std.fmt.allocPrint(
                l.arena,
                "`{s}` is one of its own effects",
                .{bundle},
            ));
            return l.report(node, try std.fmt.allocPrint(
                l.arena,
                "`{s}` is made of itself, through `{s}`",
                .{ bundle, try std.mem.join(l.arena, "`, `", through) },
            ));
        };
        try l.expanding.append(l.arena, bundle);
        defer _ = l.expanding.pop();
        var brought: std.ArrayList(Effect) = .empty;
        try l.append_effects(&brought, decl.childByFieldName("effects").?);
        for (brought.items) |e| {
            const args = try l.arena.alloc([]const u8, e.args.len);
            for (e.args, args) |arg, *to| to.* = try replaced(l.arena, arg, &filling);
            const filled: Effect = .{ .name = try replaced(l.arena, e.name, &filling), .args = args };
            if (!has_effect(out.items, filled)) try out.append(l.arena, filled);
        }
    }

    fn bundle_named(l: *Lowerer, node: ts.Node) Allocator.Error!?[]const u8 {
        const name = node.childByFieldName("name") orelse return null;
        const found = try l.modules.resolve(l.arena, l.modules.of(node), l.text(name)) orelse return null;
        return if (found == .bundle) found.bundle else null;
    }

    // `T` given `~File` is `own<File>`, and given `&File` it's `ref<File>`
    fn effect(l: *Lowerer, node: ts.Node) Allocator.Error!Effect {
        const e = try l.written_effect(node);
        if (e.args.len == 0 and std.mem.startsWith(u8, e.name, "~")) return .{
            .name = "own",
            .args = try l.arena.dupe([]const u8, &.{e.name[1..]}),
        };
        if (e.args.len == 0 and std.mem.startsWith(u8, e.name, "&")) return (try l.item_effects(e.name))[0];
        return e;
    }

    // own<Bar> is `own` with argument "Bar"; &mut Bar is `refmut` with argument "Bar"
    fn written_effect(l: *Lowerer, node: ts.Node) Allocator.Error!Effect {
        // A pointer is a type of its own: `*Path`
        if (node.childByFieldName("pointee") != null) return .{ .name = try l.typed(node, l.text(node)) };
        if (node.childByFieldName("types") != null) return .{ .name = try l.typed(node, l.text(node)) };
        // `[4]Point`, `[]Point`, `[2]~File`: the whole text names the type
        if (node.childByFieldName("element")) |element| {
            const length = if (node.childByFieldName("length")) |n| l.text(n) else "";
            return .{
                .name = try l.typed(node, try std.fmt.allocPrint(l.arena, "[{s}]{s}", .{ length, l.text(element) })),
            };
        }
        if (node.childByFieldName("c_pointee")) |pointee| {
            const constant = if (node.childByFieldName("constant") != null) "const " else "";
            return .{ .name = try std.fmt.allocPrint(
                l.arena,
                "[*c]{s}{s}",
                .{ constant, try l.typed(pointee, l.text(pointee)) },
            ) };
        }
        if (node.childByFieldName("owned")) |owned| {
            return .{
                .name = "own",
                .args = try l.arena.dupe([]const u8, &.{try l.typed(owned, l.text(owned))}),
            };
        }
        if (node.childByFieldName("target")) |target| {
            const mutable = kind(node.namedChild(0).?) == .mutable;
            return .{ .name = if (mutable) "refmut" else "ref", .args = try l.arena.dupe(
                []const u8,
                &.{try l.typed(target, l.text(target))},
            ) };
        }
        const name = l.text(node.childByFieldName("name").?);
        const found = try l.modules.resolve(l.arena, l.modules.of(node), name);
        if (found) |f| if (f == .states) return .{ .name = f.states, .args = try l.state_arguments(node) };
        var args: std.ArrayList([]const u8) = .empty;
        if (node.namedChild(1)) |arguments| {
            var i: u32 = 0;
            while (arguments.namedChild(i)) |arg| : (i += 1) {
                // `from<list>` names parameters, `undo<remove>` a function, `effect<log>` the effect a
                // definition defines, and `mul<100>` gives a value. `effect<spreads<db>>` is `db`, marked.
                if (eql(name, "effect") and kind(arg) == .effect and eql(l.text(arg.childByFieldName("name") orelse arg), "spreads")) {
                    const spread = modules.spread_effect(l.modules.of(arg), arg) orelse {
                        try l.report(arg, "a spreading effect is defined with its name, like `effect<spreads<db>>`");
                        continue;
                    };
                    try args.append(l.arena, try l.modules.of(arg).qualify(l.arena, l.text(spread)));
                    try args.append(l.arena, "spreads");
                    continue;
                }
                if (eql(name, "effect") and args.items.len == 2 and eql(l.text(arg), "commutes")) {
                    try args.append(l.arena, "commutes");
                    continue;
                }
                if (kind(arg) == .effect) if (try l.bundle_named(arg)) |bundle| {
                    try l.report(arg, try std.fmt.allocPrint(
                        l.arena,
                        "`{s}` is a bundle of effects, so it goes in a list of them, not inside `<...>`",
                        .{bundle},
                    ));
                    continue;
                };
                const written = l.text(arg);
                try args.append(l.arena, if (eql_any(name, &.{ "from", "out", "into" }) or kind(arg) != .effect)
                    written
                else if (eql(name, "undo"))
                    try l.undo_named(arg)
                else if (eql(name, "effect"))
                    try l.modules.of(arg).qualify(l.arena, written)
                else
                    try l.typed(arg, written));
            }
        }
        // `log` and `telemetry.log`, named as they are across the program
        if (found) |f| switch (f) {
            .effect, .function, .trait => |effect_name| return .{ .name = effect_name, .args = args.items },
            .problem => |p| try l.report(node, p),
            else => {},
        };
        return .{ .name = try l.typed(node, name), .args = args.items };
    }

    // `Lock<unlocked>`, `Lock<unlocked -> locked>`, `Conn<retrying<n> -> retrying<n - 1>>`: the states
    // systems read them from text written one way, whatever spaces the source has
    fn state_arguments(l: *Lowerer, effect_node: ts.Node) Allocator.Error![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        const arguments = effect_node.namedChild(1) orelse return out.items;
        var i: u32 = 0;
        while (arguments.namedChild(i)) |arg| : (i += 1) {
            if (kind(arg) == .comment) continue;
            if (kind(arg) != .transition) {
                try out.append(l.arena, try l.state_written(arg));
                continue;
            }
            const from = try l.state_written(arg.childByFieldName("from").?);
            const to = try l.state_written(arg.childByFieldName("to").?);
            try out.append(l.arena, try std.fmt.allocPrint(l.arena, "{s} -> {s}", .{ from, to }));
        }
        return out.items;
    }

    fn state_written(l: *Lowerer, node: ts.Node) Allocator.Error![]const u8 {
        switch (kind(node)) {
            .negative => return std.fmt.allocPrint(l.arena, "-{s}", .{l.text(node.namedChild(0).?)}),
            .offset => return std.fmt.allocPrint(l.arena, "{s} {s} {s}", .{
                l.text(node.childByFieldName("name").?),
                l.text(node.childByFieldName("operator").?),
                l.text(node.childByFieldName("amount").?),
            }),
            .effect => {},
            else => return l.text(node),
        }
        const name = node.childByFieldName("name") orelse return l.text(node);
        const arguments = node.namedChild(1) orelse return l.text(name);
        var values: std.ArrayList([]const u8) = .empty;
        var i: u32 = 0;
        while (arguments.namedChild(i)) |value| : (i += 1) {
            if (kind(value) != .comment) try values.append(l.arena, try l.state_written(value));
        }
        return std.fmt.allocPrint(l.arena, "{s}<{s}>", .{ l.text(name), try std.mem.join(l.arena, ", ", values.items) });
    }

    fn undo_named(l: *Lowerer, node: ts.Node) Allocator.Error![]const u8 {
        const found = try l.modules.resolve(l.arena, l.modules.of(node), l.text(node)) orelse return l.text(node);
        return switch (found) {
            .function => |name| name,
            .problem => |p| {
                try l.report(node, p);
                return l.text(node);
            },
            else => l.text(node),
        };
    }
};

fn kind_of_capture(capture: ts.Node) Arg.Kind {
    if (capture.childByFieldName("borrow") == null) return .value;
    return if (kind(capture.namedChild(0).?) == .mutable) .ref_mut else .ref;
}

fn ref_kind_of(effects: []const Effect) Arg.Kind {
    for (effects) |e| {
        if (eql(e.name, "ref") or eql(e.name, "static")) return .ref;
        if (eql(e.name, "refmut")) return .ref_mut;
    }
    return .value;
}

fn root_of(path: []const u8) []const u8 {
    return path[0 .. std.mem.indexOfAny(u8, path, ".[") orelse path.len];
}

// `Allocator.init(self)`
pub fn allocator_init_callee(ms: *const modules.Modules, callee: ts.Node) bool {
    if (kind(callee) != .field_expression) return false;
    const object = callee.childByFieldName("value").?;
    const way = ms.text(callee.childByFieldName("field").?);
    return kind(object) == .identifier and eql(ms.text(object), syntax.allocator_type) and (eql(way, "init") or eql(way, "arena"));
}

fn has_named(effects: []const Effect, name: []const u8) bool {
    for (effects) |e| {
        if (eql(e.name, name)) return true;
    }
    return false;
}

// Field names and error names are written like other names, but aren't the values in scope
fn names_a_value(node: ts.Node) bool {
    const parent = node.parent() orelse return true;
    return switch (kind(parent)) {
        .field_expression => !parent.childByFieldName("field").?.eql(node),
        .field_initializer, .error_value, .effect => false,
        else => true,
    };
}

fn root_name(l: *Lowerer, node: ts.Node) ?[]const u8 {
    return switch (kind(node)) {
        .identifier, .self => l.text(node),
        .field_expression, .index_expression, .dereference_expression => root_name(l, node.childByFieldName("value").?),
        else => null,
    };
}

// The range in `items[1..3]`
pub fn part_bounds(node: ts.Node) ?ts.Node {
    if (kind(node) != .index_expression) return null;
    const index = node.childByFieldName("index").?;
    return if (kind(index) == .range) index else null;
}

const conversions = std.StaticStringMap(Expr.Conversion.To).initComptime(.{
    .{ "@floatFromInt", .float_from_int },
    .{ "@intFromFloat", .int_from_float },
    .{ "@intFromPtr", .int_from_ptr },
    .{ "@intCast", .int_cast },
    .{ "@floatCast", .float_cast },
    .{ "@intFromEnum", .int_from_enum },
    .{ "@enumFromInt", .enum_from_int },
});

fn is_path(node: ts.Node) bool {
    return switch (kind(node)) {
        .identifier => true,
        .field_expression => is_path(node.childByFieldName("value").?),
        else => false,
    };
}

fn breaks(node: ts.Node) bool {
    switch (kind(node)) {
        .break_statement, .arm_break => return true,
        .while_statement, .for_statement => return false,
        else => {},
    }
    var i: u32 = 0;
    while (node.namedChild(i)) |child| : (i += 1) {
        if (breaks(child)) return true;
    }
    return false;
}

// Whether a block always ends by leaving, with `return`, `break` or `continue`, or branches that all do
fn leaves(node: ts.Node) bool {
    switch (kind(node)) {
        .return_statement,
        .break_statement,
        .continue_statement,
        .arm_return,
        .arm_break,
        .arm_continue,
        => return true,
        .block => {
            var last: ?ts.Node = null;
            var i: u32 = 0;
            while (node.namedChild(i)) |child| : (i += 1) {
                if (kind(child) != .comment) last = child;
            }
            return if (last) |s| leaves(s) else false;
        },
        .if_statement => {
            const alternative = node.childByFieldName("alternative") orelse return false;
            return leaves(node.childByFieldName("consequence").?) and leaves(alternative);
        },
        .switch_statement => {
            const s = node.namedChild(0).?;
            var i: u32 = 0;
            while (s.namedChild(i)) |arm| : (i += 1) {
                if (kind(arm) == .switch_arm and !leaves(arm.childByFieldName("body").?)) return false;
            }
            return true;
        },
        else => return false,
    }
}

// What a `switch` pattern matches, as a number: `true` is 1, and `'a'` its byte
fn pattern_value(arena: Allocator, text: []const u8, k: Kind) ?i128 {
    return switch (k) {
        .integer => syntax.integer_value(i128, text),
        .negative => if (pattern_value(arena, std.mem.trimStart(u8, text[1..], " "), .integer)) |v| -v else null,
        .boolean => if (eql(text, "true")) 1 else 0,
        .char => if (syntax.unescape(arena, text) catch null) |bytes| (if (bytes.len == 1) bytes[0] else null) else null,
        else => null,
    };
}

// The `struct { ... }` in `return struct { ... };`, or the call in `return HashMap(K, V, Auto(K));`
fn struct_made_by(decl: ts.Node) ?ts.Node {
    const body = decl.childByFieldName("body").?;
    var i: u32 = 0;
    while (body.namedChild(i)) |s| : (i += 1) {
        if (kind(s) == .comment) continue;
        if (kind(s) != .return_statement) return null;
        const value = s.namedChild(0) orelse return null;
        return if (kind(value) == .struct_expression or kind(value) == .call_expression) value else null;
    }
    return null;
}

fn is_call_form(node: ts.Node) bool {
    return switch (kind(node)) {
        .call_expression, .try_expression, .catch_expression => true,
        else => false,
    };
}

fn takes_a_type(effects: []const Effect) bool {
    for (effects) |e| {
        if (eql(e.name, "type") and e.args.len == 0) return true;
    }
    return false;
}

fn same_signature(a: FnDecl, b: FnDecl) bool {
    if (a.params.len != b.params.len) return false;
    for (a.params, b.params) |x, y| {
        if (!same_effects(x.effects, y.effects)) return false;
    }
    return same_effects(a.returns, b.returns) and same_effects(a.effects, b.effects);
}

// The same effects, in any order
fn same_effects(a: []const Effect, b: []const Effect) bool {
    if (a.len != b.len) return false;
    for (a) |e| {
        if (!has_effect(b, e)) return false;
    }
    return true;
}

// Each name in `text` that `names` has, put in its place: `[]T` with `T` as `Point` is `[]Point`
fn replaced(arena: Allocator, text: []const u8, names: *const std.array_hash_map.String([]const u8)) Allocator.Error![]const u8 {
    if (names.count() == 0) return text;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (!is_name_char(text[i])) {
            try out.append(arena, text[i]);
            i += 1;
            continue;
        }
        var end = i;
        while (end < text.len and is_name_char(text[end])) end += 1;
        const name = text[i..end];
        try out.appendSlice(arena, names.get(name) orelse name);
        i = end;
    }
    return out.items;
}

fn is_name_char(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn has_effect(list: []const Effect, e: Effect) bool {
    for (list) |x| {
        if (!eql(x.name, e.name) or x.args.len != e.args.len) continue;
        for (x.args, e.args) |p, q| {
            if (!eql(p, q)) break;
        } else return true;
    }
    return false;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn first_argument(call_node: ts.Node) ?ts.Node {
    const arguments = call_node.childByFieldName("arguments").?;
    var i: u32 = 0;
    while (arguments.namedChild(i)) |a| : (i += 1) {
        if (kind(a) != .comment) return a;
    }
    return null;
}

// The fewest bits that hold `low` to `high`, one at least, and unsigned when nothing is below zero
fn smallest(low: i128, high: i128) syntax.Int {
    var bits: u16 = 1;
    if (low >= 0) {
        while (bits < 127 and (@as(i128, 1) << @intCast(bits)) - 1 < high) bits += 1;
        return .{ .bits = bits, .signed = false };
    }
    bits = 2;
    while (bits < 127 and (-(@as(i128, 1) << @intCast(bits - 1)) > low or (@as(i128, 1) << @intCast(bits - 1)) - 1 < high)) bits += 1;
    return .{ .bits = bits, .signed = true };
}

fn first_given(arguments: ts.Node) ?ts.Node {
    var i: u32 = 0;
    while (arguments.namedChild(i)) |a| : (i += 1) if (kind(a) != .comment) return a;
    return null;
}

fn eql_any(x: []const u8, options: []const []const u8) bool {
    for (options) |o| if (eql(x, o)) return true;
    return false;
}

fn times_named(ms: *const modules.Modules, node: ts.Node, name: []const u8) usize {
    if (kind(node) == .identifier) return if (eql(ms.text(node), name)) 1 else 0;
    var n: usize = 0;
    var i: u32 = 0;
    while (node.namedChild(i)) |child| : (i += 1) n += times_named(ms, child, name);
    return n;
}

// Whether `node` calls `name.await()` anywhere in it
fn awaits(ms: *const modules.Modules, node: ts.Node, name: []const u8) bool {
    if (kind(node) == .call_expression) {
        const callee = node.childByFieldName("function").?;
        if (kind(callee) == .field_expression) {
            const object = callee.childByFieldName("value").?;
            if (eql(ms.text(callee.childByFieldName("field").?), "await") and eql(ms.text(object), name)) return true;
        }
    }
    var i: u32 = 0;
    while (node.namedChild(i)) |child| : (i += 1) if (awaits(ms, child, name)) return true;
    return false;
}
