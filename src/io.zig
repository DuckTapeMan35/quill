const std = @import("std");
const syntax = @import("syntax.zig");
const Diagnostic = @import("checker.zig").Diagnostic;

const Allocator = std.mem.Allocator;
const Call = syntax.Call;
const Stmt = syntax.Stmt;
const FnDecl = syntax.FnDecl;

pub fn check(arena: Allocator, fns: []const FnDecl, f: *const FnDecl, diagnostics: *std.ArrayList(Diagnostic)) Allocator.Error!void {
    var s: System = .{ .arena = arena, .fns = fns, .self = f, .diagnostics = diagnostics };
    if (s.first_io(f.body.?)) |callee| if (!f.does_io()) {
        try s.report(
            try s.print("`{s}` calls `{s}`, which does `io`, so `{s}` does `io` too", .{ f.name, callee, f.name }),
            "add `io` to its call effects, e.g. `-> [io]: void`",
        );
    };
    _ = try s.block(f.body.?, .{});
}

const Path = struct { done: ?[]const u8 = null };

fn merge(a: ?Path, b: ?Path) ?Path {
    const x = a orelse return b;
    const y = b orelse return a;
    return .{ .done = x.done orelse y.done };
}

const System = struct {
    arena: Allocator,
    fns: []const FnDecl,
    self: *const FnDecl,
    diagnostics: *std.ArrayList(Diagnostic),
    reported: bool = false,

    fn print(s: *System, comptime fmt: []const u8, args: anytype) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(s.arena, fmt, args);
    }

    fn report(s: *System, message: []const u8, help: ?[]const u8) Allocator.Error!void {
        try s.diagnostics.append(s.arena, .{
            .where = try s.print("fn {s}", .{s.self.name}),
            .message = message,
            .help = help,
        });
    }

    fn find_fn(s: *System, name: []const u8) ?*const FnDecl {
        for (s.fns) |*f| {
            if (std.mem.eql(u8, f.name, name)) return f;
        }
        return null;
    }

    // Null when every path has left the function or the loop
    fn block(s: *System, stmts: []const Stmt, start: Path) Allocator.Error!?Path {
        var path = start;
        for (stmts) |st| {
            path = try s.stmt(st, path) orelse return null;
        }
        return path;
    }

    fn stmt(s: *System, st: Stmt, path: Path) Allocator.Error!?Path {
        switch (st) {
            .call => |c| return try s.call(c, path),
            .let_call => |let| return try s.call(let.call, path),
            .if_else => |b| return merge(try s.block(b.then_body, path), try s.block(b.else_body, path)),
            // Every pass but the first may run after `io` done by the one before
            .loop => |l| {
                const inside: Path = .{ .done = path.done orelse s.first_io(l.body) };
                _ = try s.block(l.body, inside);
                return inside;
            },
            .ret_error, .ret_caught => {
                try s.fails_here(path);
                return null;
            },
            .ret, .ret_value, .ret_computed, .loop_break, .loop_continue => return null,
            .read, .write, .borrow, .share, .build, .reassign, .capture, .unwrap, .none, .fill => return path,
        }
    }

    fn call(s: *System, c: Call, path: Path) Allocator.Error!Path {
        const callee = s.find_fn(c.func) orelse return path;
        const after: Path = .{ .done = path.done orelse if (callee.does_io()) callee.name else null };
        // An irrevocable callee may have done its `io` before failing
        const failed: Path = .{ .done = path.done orelse if (callee.is_irrevocable()) callee.name else null };
        switch (c.on_error) {
            .cannot_fail => return after,
            .propagate => {
                try s.fails_here(failed);
                return after;
            },
            .handle => |handler| return merge(after, try s.block(handler, failed)).?,
            .cases => |cases| {
                var out: ?Path = after;
                for (cases) |case| out = merge(out, try s.block(case.body, failed));
                return out.?;
            },
            .replace => |replacement| {
                const replaced = if (replacement) |r| try s.call(r.*, failed) else failed;
                return merge(after, replaced).?;
            },
        }
    }

    fn fails_here(s: *System, path: Path) Allocator.Error!void {
        const done = path.done orelse return;
        if (s.self.is_irrevocable() or s.reported) return;
        s.reported = true;
        try s.report(
            try s.print("`{s}` can fail after `{s}` has done `io`, which can't be rolled back", .{ s.self.name, done }),
            "do the `io` after the last thing that can fail, or mark the function irrevocable with `$`, e.g. `-> $void`",
        );
    }

    fn first_io(s: *System, stmts: []const Stmt) ?[]const u8 {
        for (stmts) |st| {
            const found = switch (st) {
                .call => |c| s.call_io(c),
                .let_call => |let| s.call_io(let.call),
                .if_else => |b| s.first_io(b.then_body) orelse s.first_io(b.else_body),
                .loop => |l| s.first_io(l.body),
                else => null,
            };
            if (found) |name| return name;
        }
        return null;
    }

    fn call_io(s: *System, c: Call) ?[]const u8 {
        if (s.find_fn(c.func)) |callee| if (callee.does_io()) return callee.name;
        return switch (c.on_error) {
            .cannot_fail, .propagate => null,
            .handle => |handler| s.first_io(handler),
            .replace => |replacement| if (replacement) |r| s.call_io(r.*) else null,
            .cases => |cases| for (cases) |case| {
                if (s.first_io(case.body)) |found| break found;
            } else null,
        };
    }
};
