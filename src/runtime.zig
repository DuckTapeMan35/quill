const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

const checks = builtin.mode == .debug;

// Zig's default handler would bring stack traces, the debug-info reader and its I/O into every program
pub const panic = std.debug.FullPanic(fail);

fn fail(message: []const u8, _: ?usize) noreturn {
    @branchHint(.cold);
    for ([_][]const u8{ "quill: ", message, "\n" }) |part| {
        _ = std.posix.system.write(std.posix.STDERR_FILENO, part.ptr, part.len);
    }
    std.process.abort();
}

const Block = struct {
    allocator: *const Allocator,
    memory: [*]u8,
    size: usize,
    alignment: std.mem.Alignment,
};

const Entry = union(enum) {
    write: struct {
        addr: [*]u8,
        size: usize, // 0 once forgotten
        at: usize, // where the old bytes start in `saved`
    },
    created: Block, // undone by freeing it
    destroyed: Block, // freed once nothing can undo it
};

const gpa = std.heap.smp_allocator;
var entries: std.ArrayList(Entry) = .empty;
var saved: std.ArrayList(u8) = .empty;
var open_calls: usize = 0;
var live_blocks: usize = 0; // only counted in debug builds

const heap: Allocator = std.heap.smp_allocator;

export fn quill_heap() *const Allocator {
    return &heap;
}

export fn quill_begin() usize {
    open_calls += 1;
    return entries.items.len;
}

fn log(entry: Entry) void {
    entries.append(gpa, entry) catch @panic("out of memory for the undo log");
}

export fn quill_save(addr: [*]u8, size: usize) void {
    if (open_calls == 0) return;
    const at = saved.items.len;
    saved.appendSlice(gpa, addr[0..size]) catch @panic("out of memory for the undo log");
    log(.{ .write = .{ .addr = addr, .size = size, .at = at } });
}

fn block_of(allocator: *const Allocator, memory: [*]u8, size: usize, alignment: usize) Block {
    // Allocators don't take empty requests
    return .{ .allocator = allocator, .memory = memory, .size = @max(size, 1), .alignment = .fromByteUnits(alignment) };
}

export fn quill_create(allocator: *const Allocator, size: usize, alignment: usize) ?[*]u8 {
    var block = block_of(allocator, undefined, size, alignment);
    block.memory = allocator.rawAlloc(block.size, block.alignment, @returnAddress()) orelse return null;
    if (checks) live_blocks += 1;
    if (open_calls > 0) log(.{ .created = block });
    return block.memory;
}

export fn quill_destroy(allocator: *const Allocator, memory: [*]u8, size: usize, alignment: usize) void {
    const block = block_of(allocator, memory, size, alignment);
    // An undo might still need it
    if (open_calls > 0) log(.{ .destroyed = block }) else release(block);
}

fn release(block: Block) void {
    if (checks) {
        // Reading it after this is a bug, so make it look like one
        @memset(block.memory[0..block.size], 0xaa);
        if (live_blocks == 0) @panic("more allocations freed than made");
        live_blocks -= 1;
    }
    block.allocator.rawFree(block.memory[0..block.size], block.alignment, @returnAddress());
}

fn close_call() void {
    open_calls -= 1;
    if (open_calls > 0) return;
    for (entries.items) |e| switch (e) {
        .destroyed => |block| release(block),
        else => {},
    };
    entries.clearRetainingCapacity();
    saved.clearRetainingCapacity();
}

// A call that succeeded leaves its changes to the transaction around it
export fn quill_end() void {
    close_call();
}

export fn quill_undo(mark: usize) void {
    while (entries.items.len > mark) {
        switch (entries.pop().?) {
            .write => |w| {
                if (w.size > 0) {
                    if (checks) check_live(w.addr, @frameAddress());
                    @memcpy(w.addr[0..w.size], saved.items[w.at..][0..w.size]);
                }
                saved.shrinkRetainingCapacity(w.at);
            },
            .created => |block| release(block),
            // It was never freed, so dropping the entry is the whole undo
            .destroyed => {},
        }
    }
    close_call();
}

// A returning function's locals are gone, so nothing may write them back
export fn quill_forget(addr: [*]u8, size: usize) void {
    const start = @intFromPtr(addr);
    for (entries.items) |*e| switch (e.*) {
        .write => |*w| {
            const a = @intFromPtr(w.addr);
            if (a >= start and a < start + size) w.size = 0;
        },
        else => {},
    };
}

export fn quill_out_of_bounds(index: usize, len: usize) noreturn {
    std.debug.panic("index out of bounds: index {d}, len {d}", .{ index, len });
}

export fn quill_unequal_lengths(a: usize, b: usize) noreturn {
    std.debug.panic("for loop over objects with non-equal lengths: {d} and {d}", .{ a, b });
}

export fn quill_exit() void {
    if (!checks) return;
    if (open_calls != 0 or entries.items.len != 0) {
        std.debug.panic("{d} calls still open and {d} entries still logged at exit", .{ open_calls, entries.items.len });
    }
    if (live_blocks != 0) std.debug.panic("{d} allocations never freed", .{live_blocks});
}

// Just below the undoing call's frame are the frames of calls that have returned. The window keeps heap
// addresses out, which is only reliable enough for debug builds.
fn check_live(addr: [*]u8, frame: usize) void {
    const a = @intFromPtr(addr);
    if (a < frame + 2 * @sizeOf(usize) and a + (1 << 20) > frame) {
        @panic("undo would write into the frame of a call that has returned");
    }
}
