const std = @import("std");
const libc = @import("libc");

extern fn quill_link(args: [*]const [*:0]const u8, count: usize, message: [*]u8, capacity: usize) c_int;

// C libraries beside the C library: `-l raylib`, found in the `-L` directories, which a shared one is
// also found in when the program runs
pub const Libraries = struct { dirs: []const []const u8 = &.{}, names: []const []const u8 = &.{} };

// Links a program's object into an executable with LLD, in this process, against the C library found
// when quill was built. `stripped` leaves out its functions' names. Null when it's linked; otherwise what LLD said.
pub fn link(arena: std.mem.Allocator, io: std.Io, object: [:0]const u8, out: [:0]const u8, libraries: Libraries, stripped: bool) !?[]const u8 {
    const crt = struct {
        fn path(a: std.mem.Allocator, name: []const u8) std.mem.Allocator.Error![:0]const u8 {
            return std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ libc.crt_dir, name }, 0);
        }
    };
    const compiler_rt = try std.fmt.allocPrintSentinel(arena, "{s}.rt.a", .{out}, 0);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = compiler_rt, .data = @embedFile("compiler_rt.a") });
    defer std.Io.Dir.cwd().deleteFile(io, compiler_rt) catch {};
    var args: std.ArrayList([*:0]const u8) = .empty;
    try args.appendSlice(arena, &.{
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
    });
    if (stripped) try args.append(arena, "--strip-all");
    for (libraries.dirs) |d| {
        try args.append(arena, try std.fmt.allocPrintSentinel(arena, "-L{s}", .{d}, 0));
        try args.append(arena, try std.fmt.allocPrintSentinel(arena, "-rpath={s}", .{d}, 0));
    }
    for (libraries.names) |name| try args.append(arena, try std.fmt.allocPrintSentinel(arena, "-l{s}", .{name}, 0));
    try args.appendSlice(arena, &.{
        try std.fmt.allocPrintSentinel(arena, "-L{s}", .{libc.crt_dir}, 0),
        "-lc",
        compiler_rt,
        try crt.path(arena, "crtn.o"),
    });
    var message: [4096]u8 = undefined;
    if (quill_link(args.items.ptr, args.items.len, &message, message.len) == 0) return null;
    return try arena.dupe(u8, std.mem.sliceTo(&message, 0));
}
