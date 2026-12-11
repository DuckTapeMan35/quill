const std = @import("std");
const Io = std.Io;
const parse = @import("parse.zig");
const lower = @import("lower.zig");
const checker = @import("checker.zig");
const codegen = @import("codegen.zig");

const runtime = @embedFile("runtime.zig");

pub const Result = union(enum) {
    built,
    rejected: []const []const u8,
    link_failed: []const u8,
};

pub const Options = struct {
    cache_dir: []const u8,
    debug: bool = false,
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
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = ir_path, .data = generated.ir });
    const object_path = switch (try build_runtime(alloc, io, zig_exe, options)) {
        .built => |path| path,
        .failed => |stderr| return .{ .link_failed = stderr },
    };
    const ir_mode = if (options.debug) "-O0" else "-O2";
    if (try run(alloc, io, &.{ zig_exe, "cc", ir_mode, "-Wno-override-module", "-o", out, ir_path, object_path })) |stderr| {
        return .{ .link_failed = stderr };
    }
    return .built;
}

fn build_runtime(alloc: std.mem.Allocator, io: Io, zig_exe: []const u8, options: Options) !union(enum) { built: []const u8, failed: []const u8 } {
    const mode = if (options.debug) "debug" else "fast";
    const base = try std.fmt.allocPrint(alloc, "{s}/runtime-{x}-{s}", .{ options.cache_dir, std.hash.Wyhash.hash(0, runtime), mode });
    const object_path = try std.fmt.allocPrint(alloc, "{s}.o", .{base});
    if (Io.Dir.cwd().access(io, object_path, .{})) |_| {
        return .{ .built = object_path };
    } else |_| {}

    const source_path = try std.fmt.allocPrint(alloc, "{s}.zig", .{base});
    try Io.Dir.cwd().createDirPath(io, options.cache_dir);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = source_path, .data = runtime });
    const emit = try std.fmt.allocPrint(alloc, "-femit-bin={s}", .{object_path});
    if (try run(alloc, io, &.{ zig_exe, "build-obj", "-O", mode, source_path, emit })) |stderr| {
        return .{ .failed = stderr };
    }
    return .{ .built = object_path };
}

fn run(alloc: std.mem.Allocator, io: Io, argv: []const []const u8) !?[]const u8 {
    const result = try std.process.run(alloc, io, .{ .argv = argv });
    const ok = switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
    return if (ok) null else result.stderr;
}
