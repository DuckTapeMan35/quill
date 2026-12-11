const std = @import("std");
const Io = std.Io;
const parse = @import("parse.zig");
const lower = @import("lower.zig");
const checker = @import("checker.zig");
const codegen = @import("codegen.zig");

const runtime = @embedFile("runtime.c");

pub const Result = union(enum) {
    built,
    rejected: []const []const u8, // what the program got wrong, each ready to print
    link_failed: []const u8, // zig cc's output; the IR is wrong, not the program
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

    const ir_path = try std.fmt.allocPrint(alloc, "{s}.ll", .{out});
    const runtime_path = try std.fmt.allocPrint(alloc, "{s}.runtime.c", .{out});
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = ir_path, .data = generated.ir });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = runtime_path, .data = runtime });
    const mode: []const []const u8 = if (options.debug) &.{ "-O0", "-DQUILL_CHECKS" } else &.{"-O2"};
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(alloc, &.{ zig_exe, "cc" });
    try argv.appendSlice(alloc, mode);
    try argv.appendSlice(alloc, &.{ "-Wno-override-module", "-o", out, ir_path, runtime_path });
    const result = try std.process.run(alloc, io, .{ .argv = argv.items });
    const ok = switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
    return if (ok) .built else .{ .link_failed = result.stderr };
}
