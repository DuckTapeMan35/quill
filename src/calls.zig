const std = @import("std");
const syntax = @import("syntax.zig");
const effects = @import("effects.zig");
const Diagnostic = @import("checker.zig").Diagnostic;

const Allocator = std.mem.Allocator;
const Effect = syntax.Effect;
const Expr = syntax.Expr;
const FnDecl = syntax.FnDecl;
const Stmt = syntax.Stmt;
const StructDecl = syntax.StructDecl;

pub fn check(arena: Allocator, structs: []const StructDecl, fns: []const FnDecl, diagnostics: *std.ArrayList(Diagnostic)) Allocator.Error!void {
    var s: System = .{ .arena = arena, .fns = fns, .diagnostics = diagnostics };
    for (fns) |*f| if (f.spreads()) {
        s.where = try s.print("fn {s}", .{f.name});
        const d = try s.spreading.getOrPut(arena, f.defines().?);
        if (!d.found_existing) d.value_ptr.* = .empty;
        if (try s.read_definition(f)) |definition| try d.value_ptr.append(arena, definition);
    };
    for (fns) |*f| if (f.defines()) |name| if (!f.spreads() and s.spreading.contains(name)) {
        s.where = try s.print("fn {s}", .{f.name});
        try s.report(
            try s.print("`{s}` defines `{s}` on values, but it's also defined as an effect calls can do", .{ f.name, name }),
            "an effect is on values or on calls, not both",
        );
    };
    for (structs) |st| {
        s.where = try s.print("struct {s}", .{st.name});
        for (st.fields) |field| try s.only_on_calls(field.effects);
    }
    for (fns) |*f| {
        s.where = try s.print("fn {s}", .{f.name});
        for (f.params) |p| try s.only_on_calls(p.effects);
        for (f.locals) |local| try s.only_on_calls(local.effects);
        try s.only_on_calls(f.returns);
        if (f.compile_time()) continue;
        const body = f.body orelse continue;
        for (s.spreading.keys(), s.spreading.values()) |name, definitions| {
            if (!f.has_call_effect(name)) try s.check_undeclared(f, name, definitions.items, body);
        }
    }
}

// A spreading effect's definition: its operations, with its parameters standing for anything
const Definition = struct { function: *const FnDecl, ops: []const Expr, any: []const []const u8 };

// Where a path can be through a definition's operations: how many it has done, and what each
// parameter has stood for in them
const Progress = struct {
    step: usize,
    bound: []const ?Expr,

    fn eql(a: Progress, b: Progress) bool {
        if (a.step != b.step) return false;
        for (a.bound, b.bound) |x, y| {
            if ((x == null) != (y == null)) return false;
            if (x) |e| if (!matches(e, y.?, &.{}, &.{})) return false;
        }
        return true;
    }
};

const Paths = []const Progress;

const LoopExits = struct { breaks: std.ArrayList(Progress) = .empty, continues: std.ArrayList(Progress) = .empty };

const System = struct {
    arena: Allocator,
    fns: []const FnDecl,
    diagnostics: *std.ArrayList(Diagnostic),
    spreading: std.StringArrayHashMapUnmanaged(std.ArrayList(Definition)) = .empty,
    where: []const u8 = "",
    // While one body is walked for one definition
    definition: Definition = undefined,
    completed: bool = false,
    loops: std.ArrayList(LoopExits) = .empty,

    fn print(s: *System, comptime fmt: []const u8, args: anytype) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(s.arena, fmt, args);
    }

    fn report(s: *System, message: []const u8, help: ?[]const u8) Allocator.Error!void {
        for (s.diagnostics.items) |d| {
            if (std.mem.eql(u8, d.where, s.where) and std.mem.eql(u8, d.message, message)) return;
        }
        try s.diagnostics.append(s.arena, .{ .where = s.where, .message = message, .help = help });
    }

    fn only_on_calls(s: *System, list: []const Effect) Allocator.Error!void {
        for (list) |e| if (s.spreading.contains(e.name)) try s.report(
            try s.print("`{s}` is an effect calls can do, so it goes after the type a function returns", .{e.name}),
            try s.print("like `-> void: [{s}]`", .{e.name}),
        );
    }

    // A definition is one list of operations: what's done to its parameters, in order
    fn read_definition(s: *System, f: *const FnDecl) Allocator.Error!?Definition {
        const name = f.defines().?;
        var any: std.ArrayList([]const u8) = .empty;
        for (f.params) |p| {
            if (effects.symbol_of(p.effects) == null) {
                try s.report(
                    try s.print("`{s}` defines `{s}`, which calls can do, so `{s}` must be a `symbol<...>`", .{ f.name, name, p.name }),
                    "a spreading effect takes no values yet; each parameter stands for anything",
                );
                return null;
            }
            try any.append(s.arena, p.name);
        }
        for (f.returns) |e| if (!std.mem.eql(u8, e.name, "void")) {
            try s.report(try s.print("`{s}` defines `{s}`, so it returns nothing", .{ f.name, name }), null);
        };
        var ops: std.ArrayList(Expr) = .empty;
        for (f.body orelse &.{}) |stmt| switch (stmt) {
            .evaluate => |e| {
                if (e.into != null) {
                    try s.report(
                        try s.print("`{s}` gives `{s}` a value, but what `{s}` does is a list of operations", .{ f.name, e.into.?, name }),
                        null,
                    );
                    return null;
                }
                try ops.append(s.arena, try effects.worked_out(s.arena, e));
            },
            .if_else, .loop, .choose, .undefined, .ret, .ret_value, .ret_computed, .ret_error, .ret_caught => {
                try s.report(
                    try s.print("`{s}` {s}, but what `{s}` does is one list of operations", .{ f.name, what_it_does(stmt), name }),
                    null,
                );
                return null;
            },
            else => {},
        };
        if (ops.items.len == 0) {
            try s.report(try s.print("`{s}` does nothing, so it can't be told when `{s}` is done", .{ f.name, name }), null);
            return null;
        }
        return .{ .function = f, .ops = ops.items, .any = any.items };
    }

    fn check_undeclared(s: *System, f: *const FnDecl, name: []const u8, definitions: []const Definition, body: []const Stmt) Allocator.Error!void {
        const help = try s.print("say so after the type it returns, like `-> void: [{s}]`", .{name});
        if (s.callee_with(body, name)) |callee| return s.report(
            try s.print("`{s}` can do `{s}`: it calls `{s}`, which can", .{ f.name, name, callee }),
            help,
        );
        for (definitions) |d| {
            s.definition = d;
            s.completed = false;
            const bound = try s.arena.alloc(?Expr, d.any.len);
            @memset(bound, null);
            _ = try s.walk(body, &.{.{ .step = 0, .bound = bound }});
            if (s.completed) return s.report(
                try s.print("`{s}` can do `{s}`: it does what `{s}` defines", .{ f.name, name, d.function.name }),
                help,
            );
        }
    }

    // A call the body makes, caught or not, to a function that says it can do `name`
    fn callee_with(s: *System, stmts: []const Stmt, name: []const u8) ?[]const u8 {
        for (stmts) |stmt| {
            const found: ?[]const u8 = switch (stmt) {
                .evaluate => |e| s.calls_with(e.value, name),
                .if_else => |b| s.callee_with(b.then_body, name) orelse s.callee_with(b.else_body, name),
                .loop => |l| s.callee_with(l.condition, name) orelse s.callee_with(l.body, name),
                .call => |c| s.handler_callee_with(c, name),
                .let_call => |c| s.handler_callee_with(c.call, name),
                else => null,
            };
            if (found != null) return found;
        }
        return null;
    }

    fn handler_callee_with(s: *System, c: syntax.Call, name: []const u8) ?[]const u8 {
        switch (c.on_error) {
            .handle => |body| return s.callee_with(body, name),
            .cases => |cases| for (cases) |case| {
                if (s.callee_with(case.body, name)) |callee| return callee;
            },
            else => {},
        }
        return null;
    }

    fn calls_with(s: *System, e: Expr, name: []const u8) ?[]const u8 {
        var parts: std.ArrayList(Expr) = .empty;
        effects.collect(s.arena, &parts, e) catch return null;
        for (parts.items) |part| {
            if (part != .call) continue;
            const func = part.call.func orelse continue;
            for (s.fns) |*callee| {
                if (std.mem.eql(u8, callee.name, func) and callee.has_call_effect(name)) return func;
            }
        }
        return null;
    }

    fn walk(s: *System, stmts: []const Stmt, start: Paths) Allocator.Error!Paths {
        var paths = start;
        for (stmts) |stmt| {
            if (paths.len == 0) break;
            switch (stmt) {
                .evaluate => |e| paths = try s.evaluate(paths, e),
                .if_else => |b| paths = try merge(
                    s.arena,
                    try s.walk(b.then_body, paths),
                    try s.walk(b.else_body, paths),
                ),
                .loop => |l| paths = try s.loop(l, paths),
                .loop_break, .loop_continue => {
                    const exits = &s.loops.items[s.loops.items.len - 1];
                    const list = if (stmt == .loop_break) &exits.breaks else &exits.continues;
                    for (paths) |p| try add(s.arena, list, p);
                    paths = &.{};
                },
                .call => |c| paths = try merge(s.arena, paths, try s.handlers(c, paths)),
                .let_call => |c| paths = try merge(s.arena, paths, try s.handlers(c.call, paths)),
                .ret, .ret_value, .ret_computed, .ret_error, .ret_caught => paths = &.{},
                else => {},
            }
        }
        return paths;
    }

    fn handlers(s: *System, c: syntax.Call, paths: Paths) Allocator.Error!Paths {
        var out: Paths = &.{};
        switch (c.on_error) {
            .handle => |body| out = try s.walk(body, paths),
            .cases => |cases| for (cases) |case| {
                out = try merge(s.arena, out, try s.walk(case.body, paths));
            },
            else => {},
        }
        return out;
    }

    // A pass may or may not run, so the top of the loop sees the paths before it and after every
    // pass, until they stop changing
    fn loop(s: *System, l: Stmt.Loop, before: Paths) Allocator.Error!Paths {
        try s.loops.append(s.arena, .{});
        defer _ = s.loops.pop();
        var top = before;
        var exits: Paths = &.{};
        while (true) {
            const tested = try s.walk(l.condition, top);
            exits = try merge(s.arena, exits, tested);
            const after = try s.walk(l.body, tested);
            const next = try merge(
                s.arena,
                try merge(s.arena, top, after),
                s.loops.items[s.loops.items.len - 1].continues.items,
            );
            if (next.len == top.len) break;
            top = next;
        }
        return merge(s.arena, exits, s.loops.items[s.loops.items.len - 1].breaks.items);
    }

    // A part of what's worked out that matches a path's next operation takes it one further. The path
    // may also not count it, so it stays where it was too.
    fn evaluate(s: *System, start: Paths, e: Stmt.Evaluated) Allocator.Error!Paths {
        const d = s.definition;
        var parts: std.ArrayList(Expr) = .empty;
        try effects.collect(s.arena, &parts, try effects.worked_out(s.arena, e));
        var paths = start;
        for (parts.items) |part| {
            var next: std.ArrayList(Progress) = .empty;
            for (paths) |p| {
                try add(s.arena, &next, p);
                if (p.step == d.ops.len) continue;
                const bound = try s.arena.dupe(?Expr, p.bound);
                if (!matches(d.ops[p.step], part, d.any, bound)) continue;
                if (p.step + 1 == d.ops.len) s.completed = true;
                try add(s.arena, &next, .{ .step = p.step + 1, .bound = bound });
            }
            paths = next.items;
        }
        return paths;
    }
};

fn add(arena: Allocator, list: *std.ArrayList(Progress), p: Progress) Allocator.Error!void {
    for (list.items) |q| {
        if (q.eql(p)) return;
    }
    try list.append(arena, p);
}

fn merge(arena: Allocator, a: Paths, b: Paths) Allocator.Error!Paths {
    var out: std.ArrayList(Progress) = .empty;
    for (a) |p| try add(arena, &out, p);
    for (b) |p| try add(arena, &out, p);
    return out.items;
}

fn what_it_does(stmt: Stmt) []const u8 {
    return switch (stmt) {
        .if_else, .choose => "branches",
        .loop => "loops",
        .undefined => "declares a local",
        else => "returns",
    };
}

// `op` is a definition's, where each of `any` stands for whatever is there in `e`: the same thing
// wherever it's named again in `op`
fn matches(op: Expr, e: Expr, any: []const []const u8, bound: []?Expr) bool {
    const eql = std.mem.eql;
    if (op == .name) for (any, bound) |name, *b| {
        if (!eql(u8, op.name, name)) continue;
        if (b.*) |earlier| return matches(earlier, e, &.{}, &.{});
        b.* = e;
        return true;
    };
    switch (op) {
        .name => |n| return e == .name and eql(u8, n, e.name),
        .literal => |l| {
            if (e != .literal or std.meta.activeTag(l) != std.meta.activeTag(e.literal)) return false;
            return switch (l) {
                .integer => |x| eql(u8, x, e.literal.integer),
                .float => |x| eql(u8, x, e.literal.float),
                .string => |x| eql(u8, x, e.literal.string),
                .char => |x| eql(u8, x, e.literal.char),
                .boolean => |x| x == e.literal.boolean,
                .null => true,
            };
        },
        .field => |f| return e == .field and eql(u8, f.name, e.field.name) and matches(f.value, e.field.value, any, bound),
        .borrow => |b| return e == .borrow and b.exclusive == e.borrow.exclusive and matches(b.value, e.borrow.value, any, bound),
        .deref => |d| return e == .deref and matches(d.*, e.deref.*, any, bound),
        .unary => |u| return e == .unary and eql(u8, u.op, e.unary.op) and matches(u.value, e.unary.value, any, bound),
        .binary => |b| return e == .binary and eql(u8, b.op, e.binary.op) and
            matches(b.left, e.binary.left, any, bound) and matches(b.right, e.binary.right, any, bound),
        .index => |x| return e == .index and matches(
            x.value,
            e.index.value,
            any,
            bound,
        ) and matches(
            x.index,
            e.index.index,
            any,
            bound,
        ),
        .part => |x| {
            if (e != .part or !matches(
                x.value,
                e.part.value,
                any,
                bound,
            ) or !matches(
                x.start,
                e.part.start,
                any,
                bound,
            )) return false;
            if (x.end == null or e.part.end == null) return x.end == null and e.part.end == null;
            return matches(x.end.?, e.part.end.?, any, bound);
        },
        .conversion => |c| return e == .conversion and c.to == e.conversion.to and matches(c.value, e.conversion.value, any, bound),
        .fallback => |f| return e == .fallback and matches(
            f.value,
            e.fallback.value,
            any,
            bound,
        ) and matches(
            f.other,
            e.fallback.other,
            any,
            bound,
        ),
        .call => |c| {
            if (e != .call) return false;
            const func = c.func orelse return false;
            if (!eql(u8, func, e.call.func orelse return false)) return false;
            if ((c.receiver == null) != (e.call.receiver == null)) return false;
            if (c.receiver) |receiver| if (!matches(receiver.*, e.call.receiver.?.*, any, bound)) return false;
            return all_match(c.args, e.call.args, any, bound);
        },
        .array_literal => |items| return e == .array_literal and all_match(items, e.array_literal, any, bound),
        .struct_literal => |fields| {
            if (e != .struct_literal or fields.len != e.struct_literal.len) return false;
            for (fields, e.struct_literal) |a, b| {
                if (!eql(u8, a.name, b.name) or !matches(a.value, b.value, any, bound)) return false;
            }
            return true;
        },
        .other => return false,
    }
}

fn all_match(a: []const Expr, b: []const Expr, any: []const []const u8, bound: []?Expr) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!matches(x, y, any, bound)) return false;
    }
    return true;
}
