const std = @import("std");
const Io = std.Io;
const parse = @import("parse.zig");
const lower = @import("lower.zig");
const checker = @import("checker.zig");
const codegen = @import("codegen.zig");
const backend = @import("backend.zig");

pub const Result = union(enum) {
    built,
    rejected: []const []const u8,
    backend_failed: []const u8, // the IR or the runtime is wrong, not the program
};

pub const Options = struct {
    debug: bool = false, // unoptimized, and the runtime checks its own invariants
};

pub fn compile(alloc: std.mem.Allocator, io: Io, zig_exe: []const u8, src: []const u8, out: []const u8, options: Options) !Result {
    var found: std.ArrayList([]const u8) = .empty;
    const tree = try parse.parse(src);
    defer tree.destroy();
    if (parse.syntax_error(tree)) |e| {
        try found.append(alloc, try std.fmt.allocPrint(alloc, "{f}", .{e}));
        return .{ .rejected = found.items };
    }
    const program = try lower.lower(alloc, src, tree.rootNode());
    for (program.diagnostics) |d| try found.append(alloc, try std.fmt.allocPrint(alloc, "{f}", .{d}));
    if (found.items.len > 0) return .{ .rejected = found.items };
    for (try checker.check_program(alloc, program.structs, program.fns)) |d| {
        try found.append(alloc, try std.fmt.allocPrint(alloc, "{f}", .{d}));
    }
    if (found.items.len > 0) return .{ .rejected = found.items };
    const generated = try codegen.generate(alloc, src, tree.rootNode(), program);
    for (generated.diagnostics) |d| try found.append(alloc, try std.fmt.allocPrint(alloc, "{f}", .{d}));
    if (found.items.len > 0) return .{ .rejected = found.items };

    const object_path = try std.fmt.allocPrintSentinel(alloc, "{s}.o", .{out}, 0);
    if (try backend.emit_object(alloc, generated.ir, object_path, if (options.debug) .debug else .fast)) |message| {
        return .{ .backend_failed = message };
    }
    defer Io.Dir.cwd().deleteFile(io, object_path) catch {};
    const result = try std.process.run(alloc, io, .{ .argv = &.{ zig_exe, "cc", "-o", out, object_path } });
    const linked = switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
    return if (linked) .built else .{ .backend_failed = result.stderr };
}
