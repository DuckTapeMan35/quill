const std = @import("std");
const syntax = @import("syntax.zig");
const Diagnostic = @import("checker.zig").Diagnostic;

const Allocator = std.mem.Allocator;
const Call = syntax.Call;
const Stmt = syntax.Stmt;
const FnDecl = syntax.FnDecl;
const Case = syntax.OnError.Case;

const Set = struct {
    any: bool = false,
    names: []const []const u8 = &.{},

    fn has(set: Set, name: []const u8) bool {
        return contains(set.names, name);
    }
};

pub fn check(arena: Allocator, fns: []const FnDecl, diagnostics: *std.ArrayList(Diagnostic)) Allocator.Error!void {
    var s: System = .{ .arena = arena, .fns = fns, .diagnostics = diagnostics };
    try s.infer();
    for (fns) |*f| {
        if (f.compile_time()) continue;
        s.self = f;
        try s.check_block(f.body orelse continue);
    }
}

const System = struct {
    arena: Allocator,
    fns: []const FnDecl,
    diagnostics: *std.ArrayList(Diagnostic),
    self: ?*const FnDecl = null,
    place: ?syntax.Place = null, // the statement being checked
    sets: std.array_hash_map.String(Set) = .empty,

    fn print(s: *System, comptime fmt: []const u8, args: anytype) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(s.arena, fmt, args);
    }

    fn report(s: *System, message: []const u8, help: ?[]const u8) Allocator.Error!void {
        try s.diagnostics.append(s.arena, .{
            .where = try s.print("fn {s}", .{s.self.?.name}),
            .place = s.place,
            .message = message,
            .help = help,
        });
    }

    // Recursion can make a function's errors depend on its own, so this goes on until no set grows
    fn infer(s: *System) Allocator.Error!void {
        for (s.fns) |f| try s.sets.put(s.arena, f.name, initial(f));
        var grew = true;
        while (grew) {
            grew = false;
            for (s.fns) |f| {
                if (!f.can_fail()) continue;
                const before = s.sets.get(f.name).?;
                var set = before;
                // Waiting for a call fails as the call did
                if (f.builtin) |b| switch (b) {
                    .await_call, .cancel => |callee| try s.add(&set, s.set_of(callee)),
                    else => {},
                };
                if (f.body) |body| try s.collect(&set, body);
                if (set.any == before.any and set.names.len == before.names.len) continue;
                try s.sets.put(s.arena, f.name, set);
                grew = true;
            }
        }
    }

    fn initial(f: FnDecl) Set {
        if (!f.can_fail()) return .{};
        if (f.builtin) |b| return switch (b) {
            .create, .alloc, .dupe, .realloc => .{ .names = &.{"OutOfMemory"} },
            .concurrent => .{ .names = &.{"ConcurrencyUnavailable"} },
            .destroy, .free, .allocator, .take, .put, .load, .store, .start, .await_call, .cancel, .node, .resource => .{},
        };
        return .{ .any = f.body == null, .names = if (f.recurses) &.{"OutOfMemory"} else &.{} };
    }

    fn set_of(s: *System, func: []const u8) Set {
        return s.sets.get(func) orelse .{};
    }

    fn collect(s: *System, set: *Set, stmts: []const Stmt) Allocator.Error!void {
        for (stmts) |st| switch (st) {
            .ret_error => |name| try s.add(set, .{ .names = &.{name} }),
            .ret_caught => |caught| try s.add(set, try s.passed_on(caught)),
            .call => |c| try s.collect_call(set, c),
            .let_call => |let| try s.collect_call(set, let.call),
            .if_else => |b| {
                try s.collect(set, b.then_body);
                try s.collect(set, b.else_body);
            },
            .loop => |l| {
                try s.collect(set, l.condition);
                try s.collect(set, l.body);
            },
            else => {},
        };
    }

    fn collect_call(s: *System, set: *Set, c: Call) Allocator.Error!void {
        switch (c.on_error) {
            .propagate => try s.add(set, s.set_of(c.func)),
            .handle => |handler| try s.collect(set, handler),
            .cases => |cases| for (cases) |case| try s.collect(set, case.body),
            .cannot_fail, .replace => {},
        }
    }

    // `return e;` in an arm passes on the errors that reach it
    fn passed_on(s: *System, caught: Stmt.Caught) Allocator.Error!Set {
        if (!caught.rest) return .{ .names = caught.errors };
        const from = s.set_of(caught.func);
        if (from.any) return .{ .any = true };
        var rest: std.ArrayList([]const u8) = .empty;
        for (from.names) |name| {
            if (!contains(caught.errors, name)) try rest.append(s.arena, name);
        }
        return .{ .names = rest.items };
    }

    fn add(s: *System, set: *Set, more: Set) Allocator.Error!void {
        if (more.any) set.any = true;
        for (more.names) |name| {
            if (!set.has(name)) set.names = try std.mem.concat(s.arena, []const u8, &.{ set.names, &.{name} });
        }
    }

    fn check_block(s: *System, stmts: []const Stmt) Allocator.Error!void {
        const place = s.place;
        defer s.place = place;
        for (stmts) |st| switch (st) {
            .at => |p| s.place = p,
            .call => |c| try s.check_call(c),
            .let_call => |let| try s.check_call(let.call),
            .if_else => |b| {
                try s.check_block(b.then_body);
                try s.check_block(b.else_body);
            },
            .loop => |l| {
                try s.check_block(l.condition);
                try s.check_block(l.body);
            },
            else => {},
        };
    }

    fn check_call(s: *System, c: Call) Allocator.Error!void {
        switch (c.on_error) {
            .handle => |handler| try s.check_block(handler),
            .cases => |cases| {
                for (cases) |case| try s.check_block(case.body);
                try s.check_cases(c.func, cases);
            },
            .cannot_fail, .propagate, .replace => {},
        }
    }

    fn check_cases(s: *System, func: []const u8, cases: []const Case) Allocator.Error!void {
        const from = s.set_of(func);
        var handled: std.ArrayList([]const u8) = .empty;
        var has_else = false;
        for (cases) |case| {
            if (case.errors.len == 0) has_else = true;
            for (case.errors) |name| {
                if (contains(handled.items, name)) {
                    try s.report(try s.print("`error.{s}` is handled twice", .{name}), "remove one of its arms");
                }
                try handled.append(s.arena, name);
                if (!from.any and !from.has(name)) {
                    try s.report(try s.print("`{s}` can't fail with `error.{s}`", .{ func, name }), try s.which(func, from));
                }
            }
        }
        // `catch |e| { ... }` takes every error, like a `switch` with only `else`
        if (handled.items.len == 0) return;
        if (from.any) {
            if (!has_else) try s.report(
                try s.print("`{s}` may fail with any error, so the `switch` needs an `else`", .{func}),
                "an extern's errors can't be known, and neither can those of a function that passes them on",
            );
            return;
        }
        var missing = false;
        for (from.names) |name| {
            if (contains(handled.items, name)) continue;
            missing = true;
            if (!has_else) try s.report(
                try s.print("the `switch` doesn't handle `error.{s}`, which `{s}` can fail with", .{ name, func }),
                "add an arm for it, or an `else`",
            );
        }
        if (has_else and !missing) try s.report(
            try s.print("the `else` can't happen: every error `{s}` can fail with has an arm", .{func}),
            "remove the `else`",
        );
    }

    fn which(s: *System, func: []const u8, set: Set) Allocator.Error![]const u8 {
        if (set.names.len == 0) return s.print("`{s}` never returns an error", .{func});
        var list: std.ArrayList(u8) = .empty;
        for (set.names, 0..) |name, i| {
            if (i > 0) try list.appendSlice(s.arena, if (i + 1 == set.names.len) " or " else ", ");
            try list.appendSlice(s.arena, try s.print("`error.{s}`", .{name}));
        }
        return s.print("`{s}` can fail with {s}", .{ func, list.items });
    }
};

fn contains(names: []const []const u8, x: []const u8) bool {
    for (names) |n| {
        if (std.mem.eql(u8, n, x)) return true;
    }
    return false;
}
