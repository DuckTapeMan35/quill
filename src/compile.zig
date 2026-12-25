const std = @import("std");
const modules = @import("modules.zig");
const lower = @import("lower.zig");
const checker = @import("checker.zig");
const codegen = @import("codegen.zig");
const backend = @import("backend.zig");
const link = @import("link.zig");

const Io = std.Io;

pub const Result = union(enum) {
    built: []const []const u8, // the warnings
    rejected: []const []const u8,
    backend_failed: []const u8, // the IR or the runtime is wrong, not the program
    link_failed: []const u8,
};

pub const Libraries = link.Libraries;

pub const Options = struct {
    debug: bool = false, // unoptimized, and the runtime checks its own invariants
    libraries: Libraries = .{},
};

// Builds `path`, and every file it imports
pub fn compile(alloc: std.mem.Allocator, io: Io, tools: modules.Tools, path: []const u8, out: []const u8, options: Options) !Result {
    var found: std.ArrayList([]const u8) = .empty;
    const ms = switch (try modules.load(alloc, io, path, tools)) {
        .modules => |ms| ms,
        .rejected => |problems| return .{ .rejected = problems },
    };
    defer ms.deinit();
    const program = try lower.lower(alloc, &ms);
    var warnings: std.ArrayList([]const u8) = .empty;
    for (program.warnings) |d| try warnings.append(alloc, try std.fmt.allocPrint(alloc, "{f}", .{d}));
    for (program.diagnostics) |d| try found.append(alloc, try std.fmt.allocPrint(alloc, "{f}", .{d}));
    if (found.items.len > 0) return .{ .rejected = found.items };
    // These name the function they're in, which says which file
    for (try checker.check_program(alloc, program.structs, program.machines, program.fns)) |d| {
        try found.append(alloc, try std.fmt.allocPrint(alloc, "{f}", .{d}));
    }
    if (found.items.len > 0) return .{ .rejected = found.items };
    const generated = try codegen.generate(alloc, &ms, program);
    for (generated.diagnostics) |d| try found.append(alloc, try std.fmt.allocPrint(alloc, "{f}", .{d}));
    if (found.items.len > 0) return .{ .rejected = found.items };

    const object_path = try std.fmt.allocPrintSentinel(alloc, "{s}.o", .{out}, 0);
    if (try backend.emit_object(
        alloc,
        generated.ir,
        object_path,
        if (options.debug) .debug else .fast,
        generated.coroutines,
    )) |message| {
        return .{ .backend_failed = message };
    }
    defer Io.Dir.cwd().deleteFile(io, object_path) catch {};
    if (try link.link(
        alloc,
        io,
        object_path,
        try alloc.dupeSentinel(u8, out, 0),
        options.libraries,
    )) |message| return .{ .link_failed = message };
    return .{ .built = warnings.items };
}
