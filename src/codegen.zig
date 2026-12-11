const std = @import("std");
const ts = @import("tree-sitter");
const syntax = @import("syntax.zig");
const lower = @import("lower.zig");

const Allocator = std.mem.Allocator;
const Effect = syntax.Effect;
const FnDecl = syntax.FnDecl;
const StructDecl = syntax.StructDecl;
const Diagnostic = lower.Diagnostic;

pub const Output = struct { ir: []const u8, diagnostics: []const Diagnostic };

pub fn generate(arena: Allocator, src: []const u8, root: ts.Node, program: lower.Program) Allocator.Error!Output {
    var g: Gen = .{ .arena = arena, .src = src, .program = program };
    try g.collect_struct_nodes(root);
    for (program.structs) |st| try g.struct_type(st);
    try g.out.appendSlice(arena, runtime_decls);
    for (program.fns) |*f| {
        if (f.body == null) try g.extern_decl(f);
    }
    var i: u32 = 0;
    while (root.namedChild(i)) |item| : (i += 1) {
        switch (kind(item)) {
            .function_declaration => try g.function(item, null),
            .struct_declaration => {
                const owner = g.text(item.childByFieldName("name").?);
                var j: u32 = 0;
                while (item.namedChild(j)) |member| : (j += 1) {
                    if (kind(member) == .function_declaration) try g.function(member, owner);
                }
            },
            else => {},
        }
    }
    if (g.find_fn("main") == null) try g.report(root, "a program needs `fn main` to be built", .{});
    try g.entry_point();
    return .{ .ir = g.out.items, .diagnostics = g.diagnostics.items };
}

const runtime_decls =
    \\declare i64 @quill_begin()
    \\declare void @quill_save(ptr, i64)
    \\declare void @quill_end()
    \\declare void @quill_undo(i64)
    \\declare void @quill_forget(ptr, i64)
    \\declare void @quill_exit()
    \\
    \\
;

const Kind = enum {
    function_declaration,
    struct_declaration,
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
    boolean,
    error_value,
    comment,
    field_expression,
    binary_expression,
    unary_expression,
    parenthesized_expression,
    struct_literal,
    field_initializer,
    borrow_expression,
    call_expression,
    try_expression,
    catch_expression,
    range,
    other,
};

fn kind(node: ts.Node) Kind {
    return std.meta.stringToEnum(Kind, node.kind()) orelse .other;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

const Ty = union(enum) {
    int,
    boolean,
    void,
    structure: []const u8,
    ref: *const Ty, // &T and &mut T are both a pointer at run time
};

const Value = struct { text: []const u8, ty: Ty };

const Place = struct { ptr: []const u8, ty: Ty, shared: bool };

const Local = struct { slot: []const u8, ty: Ty };

const Loop = struct { next: []const u8, end: []const u8 };

const Gen = struct {
    arena: Allocator,
    src: []const u8,
    program: lower.Program,
    out: std.ArrayList(u8) = .empty,
    diagnostics: std.ArrayList(Diagnostic) = .empty,
    struct_nodes: std.StringArrayHashMapUnmanaged(ts.Node) = .empty,
    errors: std.StringArrayHashMapUnmanaged(u16) = .empty,

    // Per function
    self: ?*const FnDecl = null,
    allocas: std.ArrayList(u8) = .empty,
    body: std.ArrayList(u8) = .empty,
    locals: std.StringArrayHashMapUnmanaged(Local) = .empty,
    loops: std.ArrayList(Loop) = .empty,
    lent: std.StringArrayHashMapUnmanaged(Ty) = .empty, // slots of locals whose address was given out
    ret_slot: ?[]const u8 = null,
    temp: u32 = 0,
    block: []const u8 = "entry",
    ended: bool = false, // the current block already has its terminator

    fn text(g: *Gen, node: ts.Node) []const u8 {
        return g.src[node.startByte()..node.endByte()];
    }

    fn print(g: *Gen, comptime fmt: []const u8, args: anytype) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(g.arena, fmt, args);
    }

    fn report(g: *Gen, node: ts.Node, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        const p = node.startPoint();
        try g.diagnostics.append(g.arena, .{ .line = p.row + 1, .column = p.column + 1, .message = try g.print(fmt, args) });
    }

    fn unsupported(g: *Gen, node: ts.Node, what: []const u8) Allocator.Error!void {
        try g.report(node, "{s} can't be compiled yet", .{what});
    }

    fn fresh(g: *Gen, prefix: []const u8) Allocator.Error![]const u8 {
        g.temp += 1;
        return g.print("%{s}{d}", .{ prefix, g.temp });
    }

    fn emit(g: *Gen, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        // Code after a `ret` or `br` is never reached, but LLVM still wants it in a block
        if (g.ended) try g.label(try g.fresh("dead"));
        try g.body.appendSlice(g.arena, "  ");
        try g.body.appendSlice(g.arena, try g.print(fmt, args));
        try g.body.append(g.arena, '\n');
    }

    fn terminate(g: *Gen, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        try g.emit(fmt, args);
        g.ended = true;
    }

    fn label(g: *Gen, name: []const u8) Allocator.Error!void {
        if (!g.ended) {
            try g.body.appendSlice(g.arena, try g.print("  br label {s}\n", .{name}));
        }
        try g.body.appendSlice(g.arena, try g.print("{s}:\n", .{name[1..]}));
        g.block = name;
        g.ended = false;
    }

    // ---------- types ----------
    fn llvm(g: *Gen, t: Ty) Allocator.Error![]const u8 {
        return switch (t) {
            .int => "i64",
            .boolean => "i1",
            .void => "void",
            .structure => |name| g.print("%\"{s}\"", .{name}),
            .ref => "ptr",
        };
    }

    fn ty_of_effects(g: *Gen, effects: []const Effect) Allocator.Error!?Ty {
        for (effects) |e| {
            if (eql(e.name, "ref") or eql(e.name, "refmut")) {
                const pointee = try g.arena.create(Ty);
                pointee.* = try g.named_ty(e.args[0]) orelse return null;
                return .{ .ref = pointee };
            }
            if (try g.named_ty(e.name)) |t| return t;
        }
        return null;
    }

    fn named_ty(g: *Gen, name: []const u8) Allocator.Error!?Ty {
        if (eql(name, "i64")) return .int;
        if (eql(name, "bool")) return .boolean;
        if (eql(name, "void")) return .void;
        for (g.program.structs) |st| {
            if (eql(st.name, name)) return .{ .structure = st.name };
        }
        return null;
    }

    fn find_struct(g: *Gen, name: []const u8) StructDecl {
        for (g.program.structs) |st| {
            if (eql(st.name, name)) return st;
        }
        unreachable; // the type system checked it exists
    }

    fn find_fn(g: *Gen, name: []const u8) ?*const FnDecl {
        for (g.program.fns) |*f| {
            if (eql(f.name, name)) return f;
        }
        return null;
    }

    fn collect_struct_nodes(g: *Gen, root: ts.Node) Allocator.Error!void {
        var i: u32 = 0;
        while (root.namedChild(i)) |item| : (i += 1) {
            if (kind(item) == .struct_declaration) try g.struct_nodes.put(g.arena, g.text(item.childByFieldName("name").?), item);
        }
    }

    fn struct_type(g: *Gen, st: StructDecl) Allocator.Error!void {
        var fields: std.ArrayList(u8) = .empty;
        for (st.fields, 0..) |f, i| {
            const t = try g.ty_of_effects(f.effects) orelse {
                try g.report(g.struct_nodes.get(st.name).?, "the field `{s}` of `{s}` has a type that can't be compiled yet", .{ f.name, st.name });
                continue;
            };
            if (i > 0) try fields.appendSlice(g.arena, ", ");
            try fields.appendSlice(g.arena, try g.llvm(t));
        }
        try g.out.appendSlice(g.arena, try g.print("%\"{s}\" = type {{ {s} }}\n", .{ st.name, fields.items }));
    }

    fn field_ty(g: *Gen, st: StructDecl, i: usize) Allocator.Error!Ty {
        return try g.ty_of_effects(st.fields[i].effects) orelse .int;
    }

    // ---------- functions ----------
    fn return_llvm(g: *Gen, f: *const FnDecl) Allocator.Error![]const u8 {
        const t = try g.ty_of_effects(f.returns) orelse Ty.void;
        if (!f.can_fail()) return g.llvm(t);
        if (t == .void) return "i16";
        return g.print("{{ {s}, i16 }}", .{try g.llvm(t)});
    }

    fn symbol(g: *Gen, f: *const FnDecl) Allocator.Error![]const u8 {
        // Externs keep their own names so the linker finds them; Quill's own get a prefix
        return if (f.body == null) g.print("@\"{s}\"", .{f.name}) else g.print("@\"q.{s}\"", .{f.name});
    }

    fn param_list(g: *Gen, f: *const FnDecl, named: bool) Allocator.Error![]const u8 {
        var list: std.ArrayList(u8) = .empty;
        for (f.params, 0..) |p, i| {
            const t = try g.ty_of_effects(p.effects) orelse Ty.int;
            if (i > 0) try list.appendSlice(g.arena, ", ");
            try list.appendSlice(g.arena, try g.llvm(t));
            if (named) try list.appendSlice(g.arena, try g.print(" %p.{s}", .{p.name}));
        }
        return list.items;
    }

    fn extern_decl(g: *Gen, f: *const FnDecl) Allocator.Error!void {
        try g.out.appendSlice(g.arena, try g.print("declare {s} {s}({s})\n\n", .{
            try g.return_llvm(f), try g.symbol(f), try g.param_list(f, false),
        }));
    }

    fn function(g: *Gen, node: ts.Node, owner: ?[]const u8) Allocator.Error!void {
        const name = g.text(node.childByFieldName("name").?);
        const qualified = if (owner) |o| try g.print("{s}.{s}", .{ o, name }) else name;
        const f = g.find_fn(qualified).?;
        g.self = f;
        g.allocas = .empty;
        g.body = .empty;
        g.locals = .empty;
        g.loops = .empty;
        g.lent = .empty;
        g.temp = 0;
        g.block = "%entry";
        g.ended = false;
        const ret = try g.return_llvm(f);
        g.ret_slot = if (eql(ret, "void")) null else "%ret";
        if (g.ret_slot) |r| try g.allocas.appendSlice(g.arena, try g.print("  {s} = alloca {s}\n", .{ r, ret }));

        for (f.params) |p| {
            const t = try g.ty_of_effects(p.effects) orelse {
                try g.report(node, "the parameter `{s}` has a type that can't be compiled yet", .{p.name});
                continue;
            };
            const slot = try g.new_slot(p.name, t);
            try g.emit("store {s} %p.{s}, ptr {s}", .{ try g.llvm(t), p.name, slot });
        }
        if (try g.ty_of_effects(f.returns) == null and f.returns.len > 0) {
            try g.report(node, "the return type of `{s}` can't be compiled yet", .{qualified});
        }
        try g.block_stmts(node.childByFieldName("body").?);
        // Reaching the end returns nothing; the checker made sure a value-returning function can't
        if (!g.ended) {
            if (eql(ret, "void")) try g.return_with(null) else if (eql(ret, "i16")) try g.return_with("0") else try g.terminate(
                "unreachable",
                .{},
            );
        }

        // Every return comes here, so the locals it lent out are forgotten on every way out
        try g.label("%exit");
        for (g.lent.keys(), g.lent.values()) |s, t| {
            try g.emit("call void @quill_forget(ptr {s}, i64 {s})", .{ s, try g.size_of(t) });
        }
        if (g.ret_slot) |r| {
            const v = try g.fresh("t");
            try g.emit("{s} = load {s}, ptr {s}", .{ v, ret, r });
            try g.terminate("ret {s} {s}", .{ ret, v });
        } else try g.terminate("ret void", .{});

        try g.out.appendSlice(g.arena, try g.print("define {s} {s}({s}) {{\nentry:\n{s}{s}}}\n\n", .{
            ret, try g.symbol(f), try g.param_list(f, true), g.allocas.items, g.body.items,
        }));
    }

    // Every local gets its stack slot in the entry block, so loops don't grow the stack
    fn new_slot(g: *Gen, name: []const u8, t: Ty) Allocator.Error![]const u8 {
        g.temp += 1;
        const s = try g.print("%v.{s}.{d}", .{ name, g.temp });
        try g.allocas.appendSlice(g.arena, try g.print("  {s} = alloca {s}\n", .{ s, try g.llvm(t) }));
        try g.locals.put(g.arena, name, .{ .slot = s, .ty = t });
        return s;
    }

    fn return_with(g: *Gen, value: ?[]const u8) Allocator.Error!void {
        if (value) |v| try g.emit("store {s} {s}, ptr {s}", .{ try g.return_llvm(g.self.?), v, g.ret_slot.? });
        try g.terminate("br label %exit", .{});
    }

    fn entry_point(g: *Gen) Allocator.Error!void {
        const f = g.find_fn("main") orelse return;
        const t = try g.ty_of_effects(f.returns) orelse Ty.void;
        const ret = try g.return_llvm(f);
        var code: []const u8 = "0";
        try g.out.appendSlice(g.arena, "define i32 @main() {\nentry:\n");
        if (eql(ret, "void")) {
            try g.out.appendSlice(g.arena, "  call void @\"q.main\"()\n");
        } else {
            try g.out.appendSlice(g.arena, try g.print("  %r = call {s} @\"q.main\"()\n", .{ret}));
        }
        if (t == .int) {
            const v = if (f.can_fail()) "%v" else "%r";
            if (f.can_fail()) try g.out.appendSlice(g.arena, try g.print("  %v = extractvalue {s} %r, 0\n", .{ret}));
            try g.out.appendSlice(g.arena, try g.print("  %value = trunc i64 {s} to i32\n", .{v}));
            code = "%value";
        }
        if (f.can_fail()) {
            const e = if (t == .void) "%r" else "%e";
            if (t != .void) try g.out.appendSlice(g.arena, try g.print("  %e = extractvalue {s} %r, 1\n", .{ret}));
            try g.out.appendSlice(
                g.arena,
                try g.print(
                    "  %failed = icmp ne i16 {s}, 0\n  %code = select i1 %failed, i32 1, i32 {s}\n",
                    .{ e, code },
                ),
            );
            code = "%code";
        }
        try g.out.appendSlice(g.arena, try g.print("  call void @quill_exit()\n  ret i32 {s}\n}}\n", .{code}));
    }

    // ---------- statements ----------
    fn block_stmts(g: *Gen, node: ts.Node) Allocator.Error!void {
        var i: u32 = 0;
        while (node.namedChild(i)) |s| : (i += 1) try g.statement(s);
    }

    fn statement(g: *Gen, node: ts.Node) Allocator.Error!void {
        switch (kind(node)) {
            .declaration => {
                const name = g.text(node.childByFieldName("name").?);
                const effects = for (g.self.?.locals) |l| {
                    if (eql(l.name, name)) break l.effects;
                } else &.{};
                const t = try g.ty_of_effects(effects) orelse {
                    return g.report(node, "a `{s}` can't be compiled yet", .{g.text(node.childByFieldName("effects").?)});
                };
                const v = try g.expr(node.childByFieldName("value").?, t) orelse return;
                const s = try g.new_slot(name, t);
                try g.emit("store {s} {s}, ptr {s}", .{ try g.llvm(t), v.text, s });
            },
            .expression_statement => _ = try g.expr(node.namedChild(0).?, null),
            .assignment => try g.assignment(node),
            .if_statement => try g.if_statement(node),
            .while_statement => {
                const top = try g.fresh("while");
                const body = try g.fresh("do");
                const end = try g.fresh("done");
                try g.label(top);
                const c = try g.expr(node.childByFieldName("condition").?, .boolean) orelse return;
                try g.terminate("br i1 {s}, label {s}, label {s}", .{ c.text, body, end });
                try g.label(body);
                try g.loops.append(g.arena, .{ .next = top, .end = end });
                try g.block_stmts(node.childByFieldName("body").?);
                _ = g.loops.pop();
                if (!g.ended) try g.terminate("br label {s}", .{top});
                try g.label(end);
            },
            .for_statement => try g.for_statement(node),
            .break_statement => try g.terminate("br label {s}", .{g.loops.items[g.loops.items.len - 1].end}),
            .continue_statement => try g.terminate("br label {s}", .{g.loops.items[g.loops.items.len - 1].next}),
            .return_statement => try g.return_statement(node),
            .block => try g.block_stmts(node),
            .comment => {},
            else => try g.unsupported(node, "this statement"),
        }
    }

    fn if_statement(g: *Gen, node: ts.Node) Allocator.Error!void {
        const c = try g.expr(node.childByFieldName("condition").?, .boolean) orelse return;
        const then = try g.fresh("then");
        const otherwise = try g.fresh("else");
        const end = try g.fresh("endif");
        try g.terminate("br i1 {s}, label {s}, label {s}", .{ c.text, then, otherwise });
        try g.label(then);
        try g.block_stmts(node.childByFieldName("consequence").?);
        if (!g.ended) try g.terminate("br label {s}", .{end});
        try g.label(otherwise);
        if (node.childByFieldName("alternative")) |alt| try g.statement(alt);
        if (!g.ended) try g.terminate("br label {s}", .{end});
        try g.label(end);
    }

    // Only a single range for now: `for (a..b) |i|`
    fn for_statement(g: *Gen, node: ts.Node) Allocator.Error!void {
        const range = node.childByFieldName("iterable").?;
        const capture = node.childByFieldName("capture").?;
        if (kind(range) != .range or node.namedChild(1).?.eql(capture) == false) {
            return g.unsupported(node, "a `for` over anything but one range");
        }
        const end_node = range.childByFieldName("end") orelse return g.unsupported(node, "a `for` without an end");
        const start = try g.expr(range.childByFieldName("start").?, .int) orelse return;
        const end_value = try g.expr(end_node, .int) orelse return;
        const i = try g.new_slot(g.text(capture.childByFieldName("name").?), .int);
        try g.emit("store i64 {s}, ptr {s}", .{ start.text, i });
        const top = try g.fresh("for");
        const body = try g.fresh("do");
        const next = try g.fresh("next");
        const end = try g.fresh("done");
        try g.label(top);
        const at = try g.fresh("t");
        try g.emit("{s} = load i64, ptr {s}", .{ at, i });
        const more = try g.fresh("t");
        try g.emit("{s} = icmp slt i64 {s}, {s}", .{ more, at, end_value.text });
        try g.terminate("br i1 {s}, label {s}, label {s}", .{ more, body, end });
        try g.label(body);
        try g.loops.append(g.arena, .{ .next = next, .end = end });
        try g.block_stmts(node.childByFieldName("body").?);
        _ = g.loops.pop();
        try g.label(next);
        const was = try g.fresh("t");
        try g.emit("{s} = load i64, ptr {s}", .{ was, i });
        const bumped = try g.fresh("t");
        try g.emit("{s} = add i64 {s}, 1", .{ bumped, was });
        try g.emit("store i64 {s}, ptr {s}", .{ bumped, i });
        try g.terminate("br label {s}", .{top});
        try g.label(end);
    }

    fn return_statement(g: *Gen, node: ts.Node) Allocator.Error!void {
        const f = g.self.?;
        const ret = try g.return_llvm(f);
        const value_node = node.namedChild(0) orelse return g.return_with(if (f.can_fail()) "0" else null);
        if (kind(value_node) == .error_value) {
            const code = try g.print("{d}", .{try g.error_code(g.text(value_node.childByFieldName("name").?))});
            return g.ret_error(code);
        }
        const t = try g.ty_of_effects(f.returns) orelse return;
        const v = try g.expr(value_node, t) orelse return;
        if (!f.can_fail()) return g.return_with(v.text);
        const r = try g.fresh("t");
        try g.emit("{s} = insertvalue {s} zeroinitializer, {s} {s}, 0", .{ r, ret, try g.llvm(t), v.text });
        try g.return_with(r);
    }

    fn ret_error(g: *Gen, code: []const u8) Allocator.Error!void {
        const ret = try g.return_llvm(g.self.?);
        if (eql(ret, "i16")) return g.return_with(code);
        const r = try g.fresh("t");
        try g.emit("{s} = insertvalue {s} zeroinitializer, i16 {s}, 1", .{ r, ret, code });
        try g.return_with(r);
    }

    fn error_code(g: *Gen, name: []const u8) Allocator.Error!u16 {
        if (g.errors.get(name)) |code| return code;
        const code: u16 = @intCast(g.errors.count() + 1);
        try g.errors.put(g.arena, name, code);
        return code;
    }

    fn assignment(g: *Gen, node: ts.Node) Allocator.Error!void {
        const p = try g.place(node.childByFieldName("target").?) orelse return;
        const op = g.text(node.childByFieldName("operator").?);
        const value_node = node.childByFieldName("value").?;
        const t = try g.llvm(p.ty);
        const v = if (eql(op, "=")) try g.expr(value_node, p.ty) orelse return else blk: {
            const old = try g.fresh("t");
            try g.emit("{s} = load {s}, ptr {s}", .{ old, t, p.ptr });
            const rhs = try g.expr(value_node, p.ty) orelse return;
            const r = try g.fresh("t");
            try g.emit("{s} = {s} i64 {s}, {s}", .{ r, arithmetic(op[0..1]).?, old, rhs.text });
            break :blk Value{ .text = r, .ty = p.ty };
        };
        if (p.shared) try g.save(p);
        try g.emit("store {s} {s}, ptr {s}", .{ t, v.text, p.ptr });
    }

    fn save(g: *Gen, p: Place) Allocator.Error!void {
        try g.emit("call void @quill_save(ptr {s}, i64 {s})", .{ p.ptr, try g.size_of(p.ty) });
    }

    fn size_of(g: *Gen, t: Ty) Allocator.Error![]const u8 {
        const end = try g.fresh("t");
        try g.emit("{s} = getelementptr {s}, ptr null, i32 1", .{ end, try g.llvm(t) });
        const size = try g.fresh("t");
        try g.emit("{s} = ptrtoint ptr {s} to i64", .{ size, end });
        return size;
    }

    fn lend(g: *Gen, node: ts.Node) Allocator.Error!void {
        var root = node;
        while (kind(root) == .field_expression or kind(root) == .parenthesized_expression) {
            root = root.childByFieldName("value") orelse root.namedChild(0).?;
        }
        const l = g.locals.get(g.text(root)) orelse return;
        if (l.ty != .ref) try g.lent.put(g.arena, l.slot, l.ty);
    }

    // ---------- places ----------
    // `bar.x` through `bar: &mut Bar` is the caller's memory
    fn place(g: *Gen, node: ts.Node) Allocator.Error!?Place {
        switch (kind(node)) {
            .identifier, .self => {
                const name = g.text(node);
                // The checker knows every name, so a missing one's declaration was already refused
                const l = g.locals.get(name) orelse return null;
                return .{ .ptr = l.slot, .ty = l.ty, .shared = false };
            },
            .field_expression => {
                const base = try g.deref(try g.place(node.childByFieldName("value").?) orelse return null);
                const st_name = switch (base.ty) {
                    .structure => |n| n,
                    else => {
                        try g.unsupported(node, "a field of something that isn't a struct");
                        return null;
                    },
                };
                const st = g.find_struct(st_name);
                const field = g.text(node.childByFieldName("field").?);
                const index = for (st.fields, 0..) |f, i| {
                    if (eql(f.name, field)) break i;
                } else unreachable;
                const ptr = try g.fresh("t");
                try g.emit("{s} = getelementptr inbounds {s}, ptr {s}, i32 0, i32 {d}", .{ ptr, try g.llvm(base.ty), base.ptr, index });
                return .{ .ptr = ptr, .ty = try g.field_ty(st, index), .shared = base.shared };
            },
            .parenthesized_expression => return g.place(node.namedChild(0).?),
            else => {
                try g.unsupported(node, "assigning to this");
                return null;
            },
        }
    }

    // Through a reference, the place is what it points to
    fn deref(g: *Gen, p: Place) Allocator.Error!Place {
        const pointee = switch (p.ty) {
            .ref => |t| t.*,
            else => return p,
        };
        const ptr = try g.fresh("t");
        try g.emit("{s} = load ptr, ptr {s}", .{ ptr, p.ptr });
        return .{ .ptr = ptr, .ty = pointee, .shared = true };
    }

    // ---------- expressions ----------
    fn expr(g: *Gen, node: ts.Node, want: ?Ty) Allocator.Error!?Value {
        switch (kind(node)) {
            .integer => {
                const digits = try std.mem.replaceOwned(u8, g.arena, g.text(node), "_", "");
                return .{ .text = digits, .ty = .int };
            },
            .boolean => return .{ .text = g.text(node), .ty = .boolean },
            .identifier, .self, .field_expression => {
                const p = try g.deref_value(try g.place(node) orelse return null, want);
                return try g.load(p);
            },
            .parenthesized_expression => return g.expr(node.namedChild(0).?, want),
            .unary_expression => {
                const op = g.text(node.childByFieldName("operator").?);
                const v = try g.expr(node.childByFieldName("value").?, null) orelse return null;
                const r = try g.fresh("t");
                if (eql(op, "!")) try g.emit("{s} = xor i1 {s}, true", .{ r, v.text }) else try g.emit(
                    "{s} = sub i64 0, {s}",
                    .{ r, v.text },
                );
                return .{ .text = r, .ty = v.ty };
            },
            .binary_expression => return g.binary(node),
            .borrow_expression => {
                const p = try g.place(node.childByFieldName("value").?) orelse return null;
                if (!p.shared) try g.lend(node.childByFieldName("value").?);
                const pointee = try g.arena.create(Ty);
                pointee.* = p.ty;
                return .{ .text = p.ptr, .ty = .{ .ref = pointee } };
            },
            .struct_literal => return g.struct_literal(node, want),
            .call_expression, .try_expression, .catch_expression => return g.call_form(node, want),
            else => {
                try g.unsupported(node, "this expression");
                return null;
            },
        }
    }

    fn deref_value(g: *Gen, p: Place, want: ?Ty) Allocator.Error!Place {
        if (p.ty == .ref) if (want) |w| if (w == .ref) return p;
        return g.deref(p);
    }

    fn load(g: *Gen, p: Place) Allocator.Error!Value {
        const r = try g.fresh("t");
        try g.emit("{s} = load {s}, ptr {s}", .{ r, try g.llvm(p.ty), p.ptr });
        return .{ .text = r, .ty = p.ty };
    }

    fn binary(g: *Gen, node: ts.Node) Allocator.Error!?Value {
        const op = g.text(node.childByFieldName("operator").?);
        if (eql(op, "&&") or eql(op, "||")) return g.short_circuit(node, eql(op, "&&"));
        const l = try g.expr(node.childByFieldName("left").?, null) orelse return null;
        const r = try g.expr(node.childByFieldName("right").?, null) orelse return null;
        const out = try g.fresh("t");
        if (arithmetic(op)) |instr| {
            try g.emit("{s} = {s} i64 {s}, {s}", .{ out, instr, l.text, r.text });
            return .{ .text = out, .ty = .int };
        }
        const cmp = get_cmp(op);
        try g.emit("{s} = icmp {s} {s} {s}, {s}", .{ out, cmp, try g.llvm(l.ty), l.text, r.text });
        return .{ .text = out, .ty = .boolean };
    }

    fn short_circuit(g: *Gen, node: ts.Node, is_and: bool) Allocator.Error!?Value {
        const l = try g.expr(node.childByFieldName("left").?, .boolean) orelse return null;
        const from_left = g.block;
        const right = try g.fresh("rhs");
        const end = try g.fresh("logic");
        if (is_and) {
            try g.terminate("br i1 {s}, label {s}, label {s}", .{ l.text, right, end });
        } else {
            try g.terminate("br i1 {s}, label {s}, label {s}", .{ l.text, end, right });
        }
        try g.label(right);
        const r = try g.expr(node.childByFieldName("right").?, .boolean) orelse return null;
        const from_right = g.block;
        try g.label(end);
        const out = try g.fresh("t");
        try g.emit("{s} = phi i1 [ {s}, {s} ], [ {s}, {s} ]", .{ out, if (is_and) "false" else "true", from_left, r.text, from_right });
        return .{ .text = out, .ty = .boolean };
    }

    fn struct_literal(g: *Gen, node: ts.Node, want: ?Ty) Allocator.Error!?Value {
        const t = want orelse {
            try g.unsupported(node, "a struct literal whose type isn't known from where it's used");
            return null;
        };
        const st = g.find_struct(switch (t) {
            .structure => |n| n,
            else => unreachable,
        });
        const tmp = try g.new_slot("literal", t);
        const decl = g.struct_nodes.get(st.name).?;
        for (st.fields, 0..) |field, index| {
            const ft = try g.field_ty(st, index);
            const value_node = given_field(g, node, field.name) orelse default_of(g, decl, field.name) orelse continue;
            const v = try g.expr(value_node, ft) orelse continue;
            const ptr = try g.fresh("t");
            try g.emit("{s} = getelementptr inbounds {s}, ptr {s}, i32 0, i32 {d}", .{ ptr, try g.llvm(t), tmp, index });
            try g.emit("store {s} {s}, ptr {s}", .{ try g.llvm(ft), v.text, ptr });
        }
        return try g.load(.{ .ptr = tmp, .ty = t, .shared = false });
    }

    // ---------- calls ----------
    fn call_form(g: *Gen, node: ts.Node, want: ?Ty) Allocator.Error!?Value {
        return switch (kind(node)) {
            .call_expression => g.call(node, .cannot_fail, want),
            .try_expression => g.call(node.childByFieldName("value").?, .propagate, want),
            .catch_expression => g.call(node.childByFieldName("value").?, .{ .handle = node.childByFieldName("handler").? }, want),
            else => unreachable,
        };
    }

    const OnError = union(enum) { cannot_fail, propagate, handle: ts.Node };

    fn call(g: *Gen, node: ts.Node, on_error: OnError, want: ?Ty) Allocator.Error!?Value {
        const callee_node = node.childByFieldName("function").?;
        var args: std.ArrayList(u8) = .empty;
        var receiver: ?ts.Node = null;
        const name = switch (kind(callee_node)) {
            .identifier => g.text(callee_node),
            .field_expression => blk: {
                const object = callee_node.childByFieldName("value").?;
                const method = g.text(callee_node.childByFieldName("field").?);
                if (g.struct_nodes.contains(g.text(object))) break :blk try g.print("{s}.{s}", .{ g.text(object), method });
                // `bar.deinit()` is `Bar.deinit(bar)`
                const p = try g.place(object) orelse return null;
                const st = switch (p.ty) {
                    .structure => |n| n,
                    .ref => |t| switch (t.*) {
                        .structure => |n| n,
                        else => return null,
                    },
                    else => return null,
                };
                receiver = object;
                break :blk try g.print("{s}.{s}", .{ st, method });
            },
            else => {
                try g.unsupported(callee_node, "calling this");
                return null;
            },
        };
        const f = g.find_fn(name) orelse {
            try g.report(callee_node, "`{s}` can't be compiled yet", .{name});
            return null;
        };
        const arg_nodes = node.childByFieldName("arguments").?;
        var n: u32 = 0;
        for (f.params, 0..) |p, i| {
            const pt = try g.ty_of_effects(p.effects) orelse return null;
            const given = if (i == 0 and receiver != null) try g.receiver_arg(receiver.?, pt) else blk: {
                while (arg_nodes.namedChild(n)) |a| : (n += 1) {
                    if (kind(a) != .comment) break;
                }
                const a = arg_nodes.namedChild(n) orelse return null;
                n += 1;
                break :blk try g.expr(a, pt);
            };
            const v = given orelse return null;
            if (i > 0) try args.appendSlice(g.arena, ", ");
            try args.appendSlice(g.arena, try g.print("{s} {s}", .{ try g.llvm(pt), v.text }));
        }
        const ret_ty = try g.ty_of_effects(f.returns) orelse Ty.void;
        const ret = try g.return_llvm(f);
        if (!f.can_fail()) {
            if (ret_ty == .void) {
                try g.emit("call void {s}({s})", .{ try g.symbol(f), args.items });
                return .{ .text = "", .ty = .void };
            }
            const r = try g.fresh("t");
            try g.emit("{s} = call {s} {s}({s})", .{ r, ret, try g.symbol(f), args.items });
            return .{ .text = r, .ty = ret_ty };
        }
        return g.fallible_call(f, args.items, ret_ty, on_error, want);
    }

    fn receiver_arg(g: *Gen, object: ts.Node, pt: Ty) Allocator.Error!?Value {
        const p = try g.place(object) orelse return null;
        if (pt == .ref) {
            if (p.ty == .ref) return try g.load(p);
            if (!p.shared) try g.lend(object);
            return .{ .text = p.ptr, .ty = pt };
        }
        return try g.load(try g.deref(p));
    }

    // The transaction around a fallible call: begin, call, then either end it or undo it and handle the error
    fn fallible_call(g: *Gen, f: *const FnDecl, args: []const u8, ret_ty: Ty, on_error: OnError, want: ?Ty) Allocator.Error!?Value {
        const ret = try g.return_llvm(f);
        const mark = try g.fresh("mark");
        try g.emit("{s} = call i64 @quill_begin()", .{mark});
        const r = try g.fresh("t");
        try g.emit("{s} = call {s} {s}({s})", .{ r, ret, try g.symbol(f), args });
        const code = if (ret_ty == .void) r else blk: {
            const e = try g.fresh("t");
            try g.emit("{s} = extractvalue {s} {s}, 1", .{ e, ret, r });
            break :blk e;
        };
        const ok = try g.fresh("t");
        try g.emit("{s} = icmp eq i16 {s}, 0", .{ ok, code });
        const succeeded = try g.fresh("ok");
        const failed = try g.fresh("failed");
        const join = try g.fresh("after");
        try g.terminate("br i1 {s}, label {s}, label {s}", .{ ok, succeeded, failed });

        // The failed call is undone before anything else sees its changes
        try g.label(failed);
        try g.emit("call void @quill_undo(i64 {s})", .{mark});
        var replacement: ?Value = null;
        switch (on_error) {
            .cannot_fail => try g.terminate("unreachable", .{}),
            .propagate => try g.ret_error(code),
            .handle => |handler| if (kind(handler) == .block) {
                try g.block_stmts(handler);
            } else {
                replacement = try g.expr(handler, want orelse ret_ty);
            },
        }
        const from_failed = g.block;
        if (!g.ended) try g.terminate("br label {s}", .{join});

        try g.label(succeeded);
        try g.emit("call void @quill_end()", .{});
        var value: Value = .{ .text = "", .ty = .void };
        if (ret_ty != .void) {
            const v = try g.fresh("t");
            try g.emit("{s} = extractvalue {s} {s}, 0", .{ v, ret, r });
            value = .{ .text = v, .ty = ret_ty };
        }
        const from_ok = g.block;
        try g.terminate("br label {s}", .{join});
        try g.label(join);
        if (replacement) |rep| {
            const out = try g.fresh("t");
            try g.emit("{s} = phi {s} [ {s}, {s} ], [ {s}, {s} ]", .{ out, try g.llvm(ret_ty), value.text, from_ok, rep.text, from_failed });
            return .{ .text = out, .ty = ret_ty };
        }
        return value;
    }
};

fn get_cmp(op: []const u8) []const u8 {
    const map = std.StaticStringMap([]const u8).initComptime(.{
        .{ "==", "eq" },
        .{ "!=", "ne" },
        .{ "<", "slt" },
        .{ ">", "sgt" },
        .{ "<=", "sle" },
    });
    return map.get(op) orelse "sge";
}

fn arithmetic(op: []const u8) ?[]const u8 {
    if (eql(op, "+")) return "add";
    if (eql(op, "-")) return "sub";
    if (eql(op, "*")) return "mul";
    if (eql(op, "/")) return "sdiv";
    if (eql(op, "%")) return "srem";
    return null;
}

fn given_field(g: *Gen, literal: ts.Node, name: []const u8) ?ts.Node {
    var i: u32 = 0;
    while (literal.namedChild(i)) |child| : (i += 1) {
        if (kind(child) != .field_initializer) continue;
        if (eql(g.text(child.childByFieldName("name").?), name)) return child.childByFieldName("value").?;
    }
    return null;
}

fn default_of(g: *Gen, decl: ts.Node, name: []const u8) ?ts.Node {
    var i: u32 = 0;
    while (decl.namedChild(i)) |member| : (i += 1) {
        if (kind(member) != .field_declaration) continue;
        if (eql(g.text(member.childByFieldName("name").?), name)) return member.childByFieldName("default");
    }
    return null;
}
