const std = @import("std");
const builtin = @import("builtin");

// Debug builds check the runtime's own invariants
const checks = builtin.mode == .debug;

// The runtime is compiled into every program, so its panics only write the message and abort: Zig's
// default handler would bring stack traces, the debug-info reader and its I/O with it
pub const panic = std.debug.FullPanic(fail);

fn fail(message: []const u8, _: ?usize) noreturn {
    @branchHint(.cold);
    for ([_][]const u8{ "quill: ", message, "\n" }) |part| {
        _ = std.posix.system.write(std.posix.STDERR_FILENO, part.ptr, part.len);
    }
    std.process.abort();
}

const Entry = struct {
    addr: [*]u8,
    size: usize, // 0 once forgotten
    at: usize, // where the old bytes start in `saved`
};

const gpa = std.heap.smp_allocator;
var entries: std.ArrayList(Entry) = .empty;
var saved: std.ArrayList(u8) = .empty;
var open_calls: usize = 0;

export fn quill_begin() usize {
    open_calls += 1;
    return entries.items.len;
}

export fn quill_save(addr: [*]u8, size: usize) void {
    // With no fallible call in progress, no write can be undone
    if (open_calls == 0) return;
    const at = saved.items.len;
    saved.appendSlice(gpa, addr[0..size]) catch @panic("out of memory for the undo log");
    entries.append(gpa, .{ .addr = addr, .size = size, .at = at }) catch @panic("out of memory for the undo log");
}

fn close_call() void {
    open_calls -= 1;
    if (open_calls == 0) {
        entries.clearRetainingCapacity();
        saved.clearRetainingCapacity();
    }
}

// The call succeeded: its changes now belong to whatever transaction is still open around it
export fn quill_end() void {
    close_call();
}

// The call failed: put back everything it changed, newest first
export fn quill_undo(mark: usize) void {
    while (entries.items.len > mark) {
        const e = entries.pop().?;
        if (e.size > 0) {
            if (checks) check_live(e.addr, @frameAddress());
            @memcpy(e.addr[0..e.size], saved.items[e.at..][0..e.size]);
        }
        saved.shrinkRetainingCapacity(e.at);
    }
    close_call();
}

// A returning function's locals are gone, so no transaction still open may write them back
export fn quill_forget(addr: [*]u8, size: usize) void {
    const start = @intFromPtr(addr);
    for (entries.items) |*e| {
        const a = @intFromPtr(e.addr);
        if (a >= start and a < start + size) e.size = 0;
    }
}

// Called as `main` returns
export fn quill_exit() void {
    if (!checks) return;
    if (open_calls != 0 or entries.items.len != 0) {
        std.debug.panic("{d} calls still open and {d} writes still logged at exit", .{ open_calls, entries.items.len });
    }
}

// What lies just below the undoing call's frame belongs to calls that have returned. The window keeps
// heap addresses out, which is only reliable enough for debug builds.
fn check_live(addr: [*]u8, frame: usize) void {
    const a = @intFromPtr(addr);
    if (a < frame + 2 * @sizeOf(usize) and a + (1 << 20) > frame) {
        @panic("undo would write into the frame of a call that has returned");
    }
}
