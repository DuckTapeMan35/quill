const std = @import("std");
const libc = @import("libc");

extern fn quill_link(args: [*]const [*:0]const u8, count: usize, message: [*]u8, capacity: usize) c_int;

// Links a program's object into an executable with LLD, in this process, against the C library found
// when quill was built. Null when it's linked; otherwise what LLD said.
pub fn link(arena: std.mem.Allocator, io: std.Io, object: [:0]const u8, out: [:0]const u8) !?[]const u8 {
    const crt = struct {
        fn path(a: std.mem.Allocator, name: []const u8) std.mem.Allocator.Error![:0]const u8 {
            return std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ libc.crt_dir, name }, 0);
        }
    };
    const compiler_rt = try std.fmt.allocPrintSentinel(arena, "{s}.rt.a", .{out}, 0);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = compiler_rt, .data = @embedFile("compiler_rt.a") });
    defer std.Io.Dir.cwd().deleteFile(io, compiler_rt) catch {};
    const args = [_][*:0]const u8{
        "ld.lld",
        "-o",
        out,
        "-pie",
        "--eh-frame-hdr",
        "--dynamic-linker",
        try arena.dupeSentinel(u8, libc.dynamic_linker, 0),
        try crt.path(arena, "Scrt1.o"),
        try crt.path(arena, "crti.o"),
        object,
        try std.fmt.allocPrintSentinel(arena, "-L{s}", .{libc.crt_dir}, 0),
        "-lc",
        compiler_rt,
        try crt.path(arena, "crtn.o"),
    };
    var message: [4096]u8 = undefined;
    if (quill_link(&args, args.len, &message, message.len) == 0) return null;
    return try arena.dupe(u8, std.mem.sliceTo(&message, 0));
}
