const std = @import("std");
const syntax = @import("syntax.zig");
const Diagnostic = @import("checker.zig").Diagnostic;

const Allocator = std.mem.Allocator;
const Call = syntax.Call;
const Stmt = syntax.Stmt;
const FnDecl = syntax.FnDecl;

// Changes to the outside world are only rolled back by an undo, or held back until nothing can undo them,
// as the runtime does for files. A function that calls an `io` function does `io` itself, and one that may
// fail after `io` that nothing undoes has happened must be `irrevocable`.
pub fn check(arena: Allocator, fns: []const FnDecl, f: *const FnDecl, diagnostics: *std.ArrayList(Diagnostic)) Allocator.Error!void {
    var s: System = .{ .arena = arena, .fns = fns, .self = f, .diagnostics = diagnostics };
    try s.does_too(FnDecl.does_io, "does `io`", "io");
    try s.does_too(FnDecl.suspends, "suspends", "suspends");
    if (f.undo() != null and !f.does_io()) try s.report(
        try s.print("`{s}` doesn't do `io`, and the memory it changes is put back already, so it needs no undo", .{f.name}),
        null,
    );
    if (f.undo() != null and f.is_irrevocable()) try s.report(
        try s.print("`{s}` has an undo, so it can't be irrevocable: it must leave nothing behind when it fails itself", .{f.name}),
        "an undo only puts back what a call that succeeded did",
    );
    if (f.recurses and !f.can_fail()) try s.report(
        try s.print("`{s}` suspends and can end up calling itself, so there may be no memory for its next call: it must be able to fail", .{f.name}),
        "say so in what it returns, e.g. `-> !void`; the error is `error.OutOfMemory`",
    );
    _ = try s.block(f.body.?, .{});
}

// Only the runtime holds `io` back, so only the standard library's externs, which it answers, say `staged`.
// A function whose `io` is all staged is found to be so from its body.
pub fn check_staged(arena: Allocator, f: *const FnDecl, diagnostics: *std.ArrayList(Diagnostic)) Allocator.Error!void {
    if (!f.is_staged()) return;
    if (f.body == null and std.mem.startsWith(u8, f.name, "std.")) return;
    try diagnostics.append(arena, .{
        .where = try std.fmt.allocPrint(arena, "fn {s}", .{f.name}),
        .message = try std.fmt.allocPrint(
            arena,
            "`{s}` says `staged`, which only the standard library's externs say, since the runtime is what holds their `io` back",
            .{f.name},
        ),
        .help = "a function whose `io` is all staged, like what `std.fs` does, needs no undo and says nothing",
    });
}

// The runtime resumes what waits, so only the standard library's externs, which it answers, suspend
pub fn check_waits(arena: Allocator, f: *const FnDecl, diagnostics: *std.ArrayList(Diagnostic)) Allocator.Error!void {
    if (!f.suspends() or f.body != null or std.mem.startsWith(u8, f.name, "std.")) return;
    try diagnostics.append(arena, .{
        .where = try std.fmt.allocPrint(arena, "fn {s}", .{f.name}),
        .message = try std.fmt.allocPrint(
            arena,
            "`{s}` is an extern that suspends, which only the standard library's externs do, since the runtime is what resumes them",
            .{f.name},
        ),
        .help = "wait with what `std.io` gives, like `std.io.sleep`",
    });
}

// The first calls that did `io`, and that started one which may still be running
const Path = struct { done: ?[]const u8 = null, started: ?[]const u8 = null };

fn merge(a: ?Path, b: ?Path) ?Path {
    const x = a orelse return b;
    const y = b orelse return a;
    return .{ .done = x.done orelse y.done, .started = x.started orelse y.started };
}

fn leaves_running(f: FnDecl) bool {
    if (f.builtin) |b| return b == .start or b == .concurrent;
    return f.starts and f.futures;
}

const System = struct {
    arena: Allocator,
    fns: []const FnDecl,
    self: *const FnDecl,
    diagnostics: *std.ArrayList(Diagnostic),
    reported: bool = false,
    place: ?syntax.Place = null, // the statement being checked

    fn print(s: *System, comptime fmt: []const u8, args: anytype) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(s.arena, fmt, args);
    }

    fn report(s: *System, message: []const u8, help: ?[]const u8) Allocator.Error!void {
        try s.diagnostics.append(s.arena, .{
            .where = try s.print("fn {s}", .{s.self.name}),
            .place = s.place,
            .message = message,
            .help = help,
        });
    }

    // A function does what a call in it does, and must say so
    fn does_too(s: *System, comptime does: fn (FnDecl) bool, what: []const u8, effect: []const u8) Allocator.Error!void {
        const f = s.self;
        if (does(f.*)) return;
        defer s.place = null;
        const callee = s.first_io(f.body.?, does) orelse return;
        try s.report(
            try s.print("`{s}` calls `{s}`, which {s}, so `{s}` {s} too", .{ f.name, callee, what, f.name, what }),
            try s.print("add `{s}` to its call effects, e.g. `-> void: [{s}]`", .{ effect, effect }),
        );
    }

    fn find_fn(s: *System, name: []const u8) ?*const FnDecl {
        for (s.fns) |*f| {
            if (std.mem.eql(u8, f.name, name)) return f;
        }
        return null;
    }

    // Null when every path has left the function or the loop
    fn block(s: *System, stmts: []const Stmt, start: Path) Allocator.Error!?Path {
        const place = s.place;
        defer s.place = place;
        var path = start;
        for (stmts) |st| {
            path = try s.stmt(st, path) orelse return null;
        }
        return path;
    }

    fn stmt(s: *System, st: Stmt, path: Path) Allocator.Error!?Path {
        switch (st) {
            .at => |p| {
                s.place = p;
                return path;
            },
            .call => |c| return try s.call(c, path),
            .let_call => |let| return try s.call(let.call, path),
            .if_else => |b| return merge(try s.block(b.then_body, path), try s.block(b.else_body, path)),
            // Every pass but the first may run after `io` done by the one before
            .loop => |l| {
                const place = s.place;
                const lasting = s.lasting_in(l.condition, s.fns.len) or s.lasting_in(l.body, s.fns.len);
                const inside: Path = .{
                    .done = path.done orelse if (lasting)
                        s.first_io(
                            l.condition,
                            FnDecl.does_io,
                        ) orelse s.first_io(
                            l.body,
                            FnDecl.does_io,
                        )
                    else
                        null,
                    .started = path.started orelse s.first_io(
                        l.condition,
                        leaves_running,
                    ) orelse s.first_io(
                        l.body,
                        leaves_running,
                    ),
                };
                s.place = place; // which `first_io` moved
                if (try s.block(l.condition, inside)) |tested| _ = try s.block(l.body, tested);
                return inside;
            },
            .ret_error, .ret_caught => {
                try s.fails_here(path);
                return null;
            },
            .ret, .ret_value, .ret_computed, .loop_break, .loop_continue => return null,
            .read, .write, .borrow, .share, .build, .reassign, .capture, .unwrap, .none, .fill, .evaluate, .choose, .undefined, .variant => return path,
        }
    }

    fn call(s: *System, c: Call, path: Path) Allocator.Error!Path {
        const callee = s.find_fn(c.func) orelse return path;
        if (callee.builtin) |b| switch (b) {
            .start, .concurrent => |name| if (s.find_fn(name)) |f| if (f.futures) try s.report(
                try s.print("`{s}` is given a future or gives one, so its call can't be started on its own yet", .{name}),
                "a future is awaited by the call that started it, or by one it's given to",
            ),
            else => {},
        };
        const after: Path = .{
            .done = path.done orelse if (s.lasting_io(callee, s.fns.len)) callee.name else null,
            .started = path.started orelse if (leaves_running(callee.*)) callee.name else null,
        };
        // An irrevocable callee may have done its `io` before failing
        const failed: Path = .{
            .done = path.done orelse if (callee.is_irrevocable()) callee.name else null,
            .started = path.started,
        };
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
        if (path.started) |name| if (!s.self.suspends() and !s.reported) {
            s.reported = true;
            return s.report(
                try s.print(
                    "`{s}` can fail while a call started by `{s}` is running, and it doesn't suspend, so it can't wait for that call to end",
                    .{ s.self.name, name },
                ),
                "add `suspends` to its call effects, e.g. `-> !void: suspends`",
            );
        };
        const done = path.done orelse return;
        if (s.self.is_irrevocable() or s.reported) return;
        s.reported = true;
        if (s.self.undo() != null) return s.report(
            try s.print("`{s}` can fail after `{s}` has done `io`, and its undo only puts back calls that succeeded", .{ s.self.name, done }),
            "do the `io` after the last thing that can fail",
        );
        try s.report(
            try s.print("`{s}` can fail after `{s}` has done `io`, which can't be rolled back", .{ s.self.name, done }),
            "do the `io` after the last thing that can fail, or mark the function irrevocable with `$`, e.g. `-> $void`",
        );
    }

    // Whether a call to `f` that succeeded leaves `io` behind that nothing undoes. Its own undo puts all
    // of it back, and so do the undos of what it calls. `depth` bounds the search through recursion.
    fn lasting_io(s: *System, f: *const FnDecl, depth: usize) bool {
        if (!f.does_io() or f.undo() != null or f.is_staged()) return false;
        // Starting a call does what it does
        if (f.builtin) |b| switch (b) {
            .start, .concurrent => |callee| return if (s.find_fn(callee)) |c| depth > 0 and s.lasting_io(c, depth - 1) else true,
            else => {},
        };
        const body = f.body orelse return true;
        if (depth == 0) return true;
        return s.lasting_in(body, depth - 1);
    }

    fn lasting_in(s: *System, stmts: []const Stmt, depth: usize) bool {
        for (stmts) |st| {
            const lasting = switch (st) {
                .call => |c| s.lasting_call(c, depth),
                .let_call => |let| s.lasting_call(let.call, depth),
                .if_else => |b| s.lasting_in(b.then_body, depth) or s.lasting_in(b.else_body, depth),
                .loop => |l| s.lasting_in(l.condition, depth) or s.lasting_in(l.body, depth),
                else => false,
            };
            if (lasting) return true;
        }
        return false;
    }

    fn lasting_call(s: *System, c: Call, depth: usize) bool {
        if (s.find_fn(c.func)) |callee| if (s.lasting_io(callee, depth)) return true;
        return switch (c.on_error) {
            .cannot_fail, .propagate => false,
            .handle => |handler| s.lasting_in(handler, depth),
            .replace => |replacement| if (replacement) |r| s.lasting_call(r.*, depth) else false,
            .cases => |cases| for (cases) |case| {
                if (s.lasting_in(case.body, depth)) break true;
            } else false,
        };
    }

    // The first function called that `does` what's asked: `io`, or suspending. `place` is left at that call.
    fn first_io(s: *System, stmts: []const Stmt, comptime does: fn (FnDecl) bool) ?[]const u8 {
        for (stmts) |st| {
            if (st == .at) s.place = st.at;
            const found = switch (st) {
                .call => |c| s.call_io(c, does),
                .let_call => |let| s.call_io(let.call, does),
                .if_else => |b| s.first_io(b.then_body, does) orelse s.first_io(b.else_body, does),
                .loop => |l| s.first_io(l.condition, does) orelse s.first_io(l.body, does),
                else => null,
            };
            if (found) |name| return name;
        }
        return null;
    }

    fn call_io(s: *System, c: Call, comptime does: fn (FnDecl) bool) ?[]const u8 {
        if (s.find_fn(c.func)) |callee| if (does(callee.*)) return callee.name;
        return switch (c.on_error) {
            .cannot_fail, .propagate => null,
            .handle => |handler| s.first_io(handler, does),
            .replace => |replacement| if (replacement) |r| s.call_io(r.*, does) else null,
            .cases => |cases| for (cases) |case| {
                if (s.first_io(case.body, does)) |found| break found;
            } else null,
        };
    }
};
