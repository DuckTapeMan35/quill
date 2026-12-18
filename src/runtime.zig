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

// A program's `Allocator`: what allocates, and its `alloc`, `resize` and `free`. One written in Quill
// is a struct with those methods; Zig's own are wrapped.
const Interface = extern struct {
    state: *anyopaque,
    vtable: *const VTable,
};

const VTable = extern struct {
    alloc: *const fn (state: *anyopaque, len: usize, alignment: usize) callconv(.c) ?[*]u8,
    resize: *const fn (state: *anyopaque, memory: [*]u8, len: usize, alignment: usize, new_len: usize) callconv(.c) bool,
    free: *const fn (state: *anyopaque, memory: [*]u8, len: usize, alignment: usize) callconv(.c) void,
};

const Block = struct {
    allocator: Interface,
    memory: [*]u8,
    size: usize,
    alignment: usize,
};

const Entry = union(enum) {
    write: struct {
        addr: [*]u8,
        size: usize, // 0 once forgotten
        at: usize, // where the old bytes start in `saved`
        before: ?usize, // the entry that saved `addr` before this one, if any
    },
    created: Block, // undone by freeing it
    destroyed: Block, // freed once nothing can undo it
    undo: Undo, // a call that succeeded, whose undo runs if a call around it fails
    opened: Closer, // an allocator made, closed if its call is undone
    closed: Closer, // an allocator closed once nothing can undo it
};

// What closes an allocator the runtime keeps for a program, and its state
const Closer = struct { run: *const fn (*anyopaque) void, state: *anyopaque };

const Copy = []align(16) u8;

const Undo = struct {
    run: *const fn ([*]u8) callconv(.c) void,
    record: Copy, // what the call was given and returned, laid out for `run`
    kept: std.ArrayList(Copy) = .empty, // what references given to the call pointed at

    fn discard(u: *Undo) void {
        for (u.kept.items) |copy| gpa.free(copy);
        u.kept.deinit(gpa);
        gpa.free(u.record);
    }
};

const gpa = std.heap.smp_allocator;
var entries: std.ArrayList(Entry) = .empty;
var saved: std.ArrayList(u8) = .empty;
// Where each open call's entries start, innermost last
var marks: std.ArrayList(usize) = .empty;
// Entries and saved bytes below these belong to calls that are waiting for an allocator to finish
var base: usize = 0;
var saved_base: usize = 0;
// The latest entry that saved each address
var latest: std.AutoHashMapUnmanaged(usize, usize) = .empty;
var live_blocks: usize = 0; // only counted in debug builds

const heap: Allocator = std.heap.smp_allocator;

const heap_interface = wrap(&heap);

export fn quill_heap() *const Interface {
    return &heap_interface;
}

fn wrap(a: *const Allocator) Interface {
    return .{ .state = @ptrCast(@constCast(a)), .vtable = &zig_vtable };
}

const zig_vtable: VTable = .{ .alloc = zig_alloc, .resize = zig_resize, .free = zig_free };

fn zig_alloc(state: *anyopaque, len: usize, alignment: usize) callconv(.c) ?[*]u8 {
    const a: *const Allocator = @ptrCast(@alignCast(state));
    return a.rawAlloc(len, .fromByteUnits(alignment), @returnAddress());
}

fn zig_resize(state: *anyopaque, memory: [*]u8, len: usize, alignment: usize, new_len: usize) callconv(.c) bool {
    const a: *const Allocator = @ptrCast(@alignCast(state));
    return a.rawResize(memory[0..len], .fromByteUnits(alignment), new_len, @returnAddress());
}

fn zig_free(state: *anyopaque, memory: [*]u8, len: usize, alignment: usize) callconv(.c) void {
    const a: *const Allocator = @ptrCast(@alignCast(state));
    a.rawFree(memory[0..len], .fromByteUnits(alignment), @returnAddress());
}

// An allocator's own bookkeeping isn't part of the program's transactions, so it's never undone a
// second time: while it runs, it's as if no call were open. A call it makes is a transaction of its own.
const Outside = struct { marks: std.ArrayList(usize), base: usize, saved_base: usize };

fn step_outside() Outside {
    const was: Outside = .{ .marks = marks, .base = base, .saved_base = saved_base };
    marks = .empty;
    base = entries.items.len;
    saved_base = saved.items.len;
    return was;
}

fn step_back(was: Outside) void {
    if (checks and (marks.items.len != 0 or entries.items.len != base)) @panic("an allocator left a call open");
    marks.deinit(gpa);
    marks = was.marks;
    base = was.base;
    saved_base = was.saved_base;
}

fn raw_alloc(a: Interface, len: usize, alignment: usize) ?[*]u8 {
    const was = step_outside();
    defer step_back(was);
    return a.vtable.alloc(a.state, len, alignment);
}

fn raw_free(a: Interface, memory: [*]u8, len: usize, alignment: usize) void {
    const was = step_outside();
    defer step_back(was);
    a.vtable.free(a.state, memory, len, alignment);
}

export fn quill_logging() bool {
    return marks.items.len > 0;
}

export fn quill_begin() usize {
    const mark = entries.items.len;
    marks.append(gpa, mark) catch out_of_memory();
    return mark;
}

fn out_of_memory() noreturn {
    @panic("out of memory for the undo log");
}

fn log(entry: Entry) void {
    entries.append(gpa, entry) catch out_of_memory();
}

// An undo puts back what was there when the innermost call began, which an earlier save in that call
// already holds. So within one call, each address is saved once, however often it's written.
export fn quill_save(addr: [*]u8, size: usize) void {
    if (marks.items.len == 0) return;
    const before = latest.get(@intFromPtr(addr));
    if (saved_at(before, addr, size, marks.items[marks.items.len - 1], entries.items.len)) return;
    const at = saved.items.len;
    saved.appendSlice(gpa, addr[0..size]) catch out_of_memory();
    latest.put(gpa, @intFromPtr(addr), entries.items.len) catch out_of_memory();
    log(.{ .write = .{ .addr = addr, .size = size, .at = at, .before = before } });
}

// Whether entry `i`, between `start` and `end`, saved these same bytes
fn saved_at(i: ?usize, addr: [*]u8, size: usize, start: usize, end: usize) bool {
    const index = i orelse return false;
    if (index < start or index >= end) return false;
    return switch (entries.items[index]) {
        .write => |w| w.addr == addr and w.size == size,
        else => false,
    };
}

fn block_of(allocator: *const Interface, memory: [*]u8, size: usize, alignment: usize) Block {
    // Allocators don't take empty requests
    return .{ .allocator = allocator.*, .memory = memory, .size = @max(size, 1), .alignment = alignment };
}

export fn quill_create(allocator: *const Interface, size: usize, alignment: usize) ?[*]u8 {
    var block = block_of(allocator, undefined, size, alignment);
    block.memory = raw_alloc(block.allocator, block.size, block.alignment) orelse return null;
    if (checks) live_blocks += 1;
    if (marks.items.len > 0) log(.{ .created = block });
    return block.memory;
}

export fn quill_destroy(allocator: *const Interface, memory: [*]u8, size: usize, alignment: usize) void {
    const block = block_of(allocator, memory, size, alignment);
    if (marks.items.len == 0) return release(block);
    if (created_since(block.memory, marks.items[marks.items.len - 1], entries.items.len)) |made| return cancel(made, block);
    // An undo might still need it
    log(.{ .destroyed = block });
}

fn created_since(memory: [*]u8, start: usize, end: usize) ?usize {
    var i = end;
    while (i > start) {
        i -= 1;
        if (entries.items[i] == .created and entries.items[i].created.memory == memory) return i;
    }
    return null;
}

// `block` was made and freed within one open call, so no undo can need it. It goes now, and so do its
// entries and any write saved inside it.
fn cancel(made: usize, block: Block) void {
    compact(made, Cancel{ .made = made, .start = @intFromPtr(block.memory), .end = @intFromPtr(block.memory) + block.size });
    release(block);
}

const Cancel = struct {
    made: usize,
    start: usize,
    end: usize,

    fn drops(c: Cancel, i: usize, e: Entry) bool {
        return switch (e) {
            .created => i == c.made,
            .destroyed => |b| @intFromPtr(b.memory) == c.start,
            .write => |w| @intFromPtr(w.addr) >= c.start and @intFromPtr(w.addr) < c.end,
            .undo, .opened, .closed => false,
        };
    }
};

fn release(block: Block) void {
    if (checks) {
        // Reading it after this is a bug, so make it look like one
        @memset(block.memory[0..block.size], 0xaa);
        if (live_blocks == 0) @panic("more allocations freed than made");
        live_blocks -= 1;
    }
    raw_free(block.allocator, block.memory, block.size, block.alignment);
}

fn close_call() void {
    const mark = marks.pop().?;
    if (marks.items.len > 0) return hand_over(mark, marks.items[marks.items.len - 1]);
    // Freeing runs an allocator, which may log and drop entries of its own above these
    var i = base;
    while (i < entries.items.len) : (i += 1) switch (entries.items[i]) {
        .destroyed => |block| release(block),
        .undo => |*u| u.discard(),
        .closed => |c| c.run(c.state),
        else => {},
    };
    entries.shrinkRetainingCapacity(base);
    saved.shrinkRetainingCapacity(saved_base);
    if (base == 0) return latest.clearRetainingCapacity();
    var stale: std.ArrayList(usize) = .empty;
    defer stale.deinit(gpa);
    var it = latest.iterator();
    while (it.next()) |e| if (e.value_ptr.* >= base) stale.append(gpa, e.key_ptr.*) catch out_of_memory();
    for (stale.items) |key| _ = latest.remove(key);
}

// The entries from `child` on now belong to the call whose entries start at `parent`. Where that call
// saved the same bytes, its older copy is the one an undo needs, so the newer one goes, and so does any
// write that was forgotten. A block that call made and this one freed can go now too.
fn hand_over(child: usize, parent: usize) void {
    compact(child, HandOver{ .parent = parent, .child = child });
    var i = child;
    while (i < entries.items.len) {
        const e = entries.items[i];
        if (e == .destroyed) if (created_since(e.destroyed.memory, parent, i)) |made| {
            cancel(made, e.destroyed);
            i = made;
            continue;
        };
        i += 1;
    }
}

const HandOver = struct {
    parent: usize,
    child: usize,

    fn drops(h: HandOver, _: usize, e: Entry) bool {
        if (e != .write) return false;
        const w = e.write;
        return w.size == 0 or saved_at(w.before, w.addr, w.size, h.parent, h.child);
    }
};

// Removes the entries from `start` on that `rule` drops, moves the rest and their saved bytes down,
// and keeps `latest` pointing at the same saves. A `before` can be left pointing at an entry that
// moved; that only loses a chance to skip a save, since every lookup checks the entry it finds.
fn compact(start: usize, rule: anytype) void {
    var kept = start;
    var bytes = saved.items.len;
    for (entries.items[start..]) |e| {
        if (e == .write) {
            bytes = e.write.at;
            break;
        }
    }
    for (start..entries.items.len) |i| {
        var e = entries.items[i];
        const drop = rule.drops(i, e);
        if (e == .write) {
            const w = &e.write;
            if (drop) {
                relink(i, w.addr, w.before);
                continue;
            }
            std.mem.copyForwards(u8, saved.items[bytes..][0..w.size], saved.items[w.at..][0..w.size]);
            w.at = bytes;
            bytes += w.size;
            relink(i, w.addr, kept);
        } else if (drop) continue;
        entries.items[kept] = e;
        kept += 1;
    }
    entries.shrinkRetainingCapacity(kept);
    saved.shrinkRetainingCapacity(bytes);
}

// The latest save of `addr` was entry `i`, which is now `to`, or gone
fn relink(i: usize, addr: [*]u8, to: ?usize) void {
    const key = @intFromPtr(addr);
    const p = latest.getPtr(key) orelse return;
    if (p.* != i) return;
    if (to) |t| p.* = t else _ = latest.remove(key);
}

// A call that succeeded leaves its changes to the transaction around it
export fn quill_end() void {
    close_call();
}

// Undos only read their copies, so they can wait until memory is back. They run latest first, outside
// the call being undone, so a call they make is a transaction of its own.
export fn quill_undo(mark: usize) void {
    var undos: std.ArrayList(Undo) = .empty;
    defer undos.deinit(gpa);
    while (entries.items.len > mark) {
        switch (entries.pop().?) {
            .undo => |u| undos.append(gpa, u) catch out_of_memory(),
            .write => |w| {
                if (w.size > 0) {
                    if (checks) check_live(w.addr, @frameAddress());
                    @memcpy(w.addr[0..w.size], saved.items[w.at..][0..w.size]);
                }
                saved.shrinkRetainingCapacity(w.at);
                relink(entries.items.len, w.addr, w.before);
            },
            .created => |block| release(block),
            .opened => |c| c.run(c.state),
            // It was never freed or closed, so dropping the entry is the whole undo
            .destroyed, .closed => {},
        }
    }
    close_call();
    for (undos.items) |*u| {
        u.run(u.record.ptr);
        u.discard();
    }
}

// After a call with an undo succeeds: room for what the undo will be given
export fn quill_undo_record(run: *const fn ([*]u8) callconv(.c) void, size: usize) [*]u8 {
    const record = gpa.alignedAlloc(u8, .@"16", @max(size, 1)) catch out_of_memory();
    log(.{ .undo = .{ .run = run, .record = record } });
    return record.ptr;
}

// What a reference given to that call points at, as it is now, for its undo
export fn quill_keep(from: [*]const u8, size: usize) [*]u8 {
    const copy = gpa.alignedAlloc(u8, .@"16", @max(size, 1)) catch out_of_memory();
    @memcpy(copy[0..size], from[0..size]);
    const u = &entries.items[entries.items.len - 1].undo;
    u.kept.append(gpa, copy) catch out_of_memory();
    return copy.ptr;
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

export fn quill_bad_part(start: usize, end: usize, len: usize) noreturn {
    if (start > end) std.debug.panic("start index {d} is larger than end index {d}", .{ start, end });
    std.debug.panic("index out of bounds: index {d}, len {d}", .{ end, len });
}

export fn quill_int_cast_truncated() noreturn {
    @panic("integer cast truncated bits");
}

export fn quill_float_out_of_bounds() noreturn {
    @panic("integer part of floating point value out of bounds");
}

export fn quill_unequal_lengths(a: usize, b: usize) noreturn {
    std.debug.panic("for loop over objects with non-equal lengths: {d} and {d}", .{ a, b });
}

export fn quill_exit() void {
    if (!checks) return;
    if (marks.items.len != 0 or entries.items.len != 0 or base != 0) {
        std.debug.panic("{d} calls still open and {d} entries still logged at exit", .{ marks.items.len, entries.items.len });
    }
    if (live_blocks != 0) std.debug.panic("{d} allocations never freed", .{live_blocks});
}

// What an allocator written in Quill does to itself stays, even when the call that asked it fails
var bump_used: usize = 0;
var bump_bytes: [64]u8 align(16) = undefined;

fn bump_alloc(_: *anyopaque, len: usize, _: usize) callconv(.c) ?[*]u8 {
    if (marks.items.len != 0) @panic("an allocator ran inside a call");
    const at = bump_used;
    bump_used += len;
    return bump_bytes[at..].ptr;
}

fn bump_resize(_: *anyopaque, _: [*]u8, _: usize, _: usize, _: usize) callconv(.c) bool {
    return false;
}

fn bump_free(_: *anyopaque, _: [*]u8, len: usize, _: usize) callconv(.c) void {
    bump_used -= len;
}

const bump_vtable: VTable = .{ .alloc = bump_alloc, .resize = bump_resize, .free = bump_free };

test "an allocator runs outside the calls that ask it, and undo frees what it gave" {
    bump_used = 0;
    const bump: Interface = .{ .state = @ptrCast(&bump_used), .vtable = &bump_vtable };
    var x: i64 = 1;
    const mark = quill_begin();
    save(&x);
    x = 2;
    _ = quill_create(&bump, 8, 8).?;
    try testing.expectEqual(8, bump_used);
    try testing.expectEqual(2, entries.items.len);
    quill_undo(mark);
    try testing.expectEqual(0, bump_used);
    try testing.expectEqual(1, x);
    try expect_closed();
}

// The allocators of `std.heap` that Zig has: the system's pages, and an arena. Each one's state stays
// where it is, so an `Allocator` can point to it.
const page: Allocator = std.heap.page_allocator;

export fn quill_page() Interface {
    return wrap(&page);
}

// The arena takes its memory from the program's allocator, through a Zig one that asks it
const Parent = struct {
    interface: Interface,

    const vtable: Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = Allocator.noRemap, .free = free };

    fn alloc(state: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
        const p: *Parent = @ptrCast(@alignCast(state));
        return raw_alloc(p.interface, len, alignment.toByteUnits());
    }

    fn resize(state: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, _: usize) bool {
        const p: *Parent = @ptrCast(@alignCast(state));
        const was = step_outside();
        defer step_back(was);
        return p.interface.vtable.resize(p.interface.state, memory.ptr, memory.len, alignment.toByteUnits(), new_len);
    }

    fn free(state: *anyopaque, memory: []u8, alignment: std.mem.Alignment, _: usize) void {
        const p: *Parent = @ptrCast(@alignCast(state));
        raw_free(p.interface, memory.ptr, memory.len, alignment.toByteUnits());
    }
};

const ArenaState = struct { parent: Parent, arena: std.heap.ArenaAllocator, zig: Allocator };

export fn quill_arena_init(parent: Interface) ?*ArenaState {
    const a = gpa.create(ArenaState) catch return null;
    a.parent = .{ .interface = parent };
    a.arena = .init(.{ .ptr = &a.parent, .vtable = &Parent.vtable });
    a.zig = a.arena.allocator();
    open(.{ .run = close_arena, .state = a });
    return a;
}

export fn quill_arena_allocator(a: *ArenaState) Interface {
    return wrap(&a.zig);
}

export fn quill_arena_deinit(a: *ArenaState) void {
    close(.{ .run = close_arena, .state = a });
}

fn close_arena(state: *anyopaque) void {
    const a: *ArenaState = @ptrCast(@alignCast(state));
    a.arena.deinit();
    gpa.destroy(a);
}

// Made inside a call, an allocator is closed again if that call is undone
fn open(c: Closer) void {
    if (marks.items.len > 0) log(.{ .opened = c });
}

// Inside a call, closing waits until nothing can undo it, since memory from the allocator may be
// written back by an undo
fn close(c: Closer) void {
    if (marks.items.len == 0) return c.run(c.state);
    log(.{ .closed = c });
}

// Just below the undoing call's frame are the frames of calls that have returned. The window keeps heap
// addresses out, which is only reliable enough for debug builds.
fn check_live(addr: [*]u8, frame: usize) void {
    const a = @intFromPtr(addr);
    if (a < frame + 2 * @sizeOf(usize) and a + (1 << 20) > frame) {
        @panic("undo would write into the frame of a call that has returned");
    }
}

const testing = std.testing;

fn save(x: *i64) void {
    quill_save(@ptrCast(x), @sizeOf(i64));
}

fn expect_closed() !void {
    try testing.expectEqual(0, marks.items.len);
    try testing.expectEqual(0, entries.items.len);
}

test "a call saves each address once, however often it writes it" {
    var x: i64 = 1;
    const mark = quill_begin();
    for (0..1000) |_| {
        save(&x);
        x += 1;
    }
    try testing.expectEqual(1, entries.items.len);
    quill_undo(mark);
    try testing.expectEqual(1, x);
    try expect_closed();
}

test "a call that succeeds leaves nothing its caller saved already" {
    var x: i64 = 1;
    const outer = quill_begin();
    save(&x);
    x = 2;
    for (0..1000) |_| {
        _ = quill_begin();
        save(&x);
        x += 1;
        quill_end();
    }
    try testing.expectEqual(1, entries.items.len);
    try testing.expectEqual(@sizeOf(i64), saved.items.len);
    quill_undo(outer);
    try testing.expectEqual(1, x);
    try expect_closed();
}

test "an inner call's undo puts back what that call found" {
    var x: i64 = 1;
    const outer = quill_begin();
    save(&x);
    x = 2;
    const inner = quill_begin();
    save(&x);
    x = 3;
    quill_undo(inner);
    try testing.expectEqual(2, x);
    // Back in the outer call, which saved it already
    save(&x);
    x = 4;
    try testing.expectEqual(1, entries.items.len);
    quill_undo(outer);
    try testing.expectEqual(1, x);
    try expect_closed();
}

test "what a call hands over keeps its saved bytes" {
    var a: i64 = 1;
    var b: i64 = 10;
    var c: i64 = 100;
    const outer = quill_begin();
    save(&a);
    a = 2;
    _ = quill_begin();
    save(&b);
    b = 20;
    save(&a);
    a = 3;
    save(&c);
    c = 200;
    quill_end();
    try testing.expectEqual(3, entries.items.len);
    try testing.expectEqual(3 * @sizeOf(i64), saved.items.len);
    quill_undo(outer);
    try testing.expectEqual(1, a);
    try testing.expectEqual(10, b);
    try testing.expectEqual(100, c);
    try expect_closed();
}

test "a block made and freed in one call is freed then and there" {
    const blocks = live_blocks;
    const mark = quill_begin();
    for (0..1000) |_| {
        const p: *i64 = @ptrCast(@alignCast(quill_create(&heap_interface, @sizeOf(i64), @alignOf(i64)).?));
        save(p);
        p.* = 1;
        quill_destroy(&heap_interface, @ptrCast(p), @sizeOf(i64), @alignOf(i64));
    }
    try testing.expectEqual(0, entries.items.len);
    try testing.expectEqual(0, saved.items.len);
    try testing.expectEqual(blocks, live_blocks);
    quill_undo(mark);
    try expect_closed();
}

test "a block a caller made, freed by a call that succeeds, goes when that call ends" {
    const blocks = live_blocks;
    var x: i64 = 1;
    const outer = quill_begin();
    save(&x);
    x = 2;
    const p = quill_create(&heap_interface, @sizeOf(i64), @alignOf(i64)).?;
    _ = quill_begin();
    quill_save(p, @sizeOf(i64));
    quill_destroy(&heap_interface, p, @sizeOf(i64), @alignOf(i64));
    try testing.expectEqual(blocks + 1, live_blocks);
    quill_end();
    try testing.expectEqual(blocks, live_blocks);
    try testing.expectEqual(1, entries.items.len);
    quill_undo(outer);
    try testing.expectEqual(1, x);
    try expect_closed();
}

test "a block made before a call is only freed once that call can't be undone" {
    const blocks = live_blocks;
    const p = quill_create(&heap_interface, @sizeOf(i64), @alignOf(i64)).?;
    const mark = quill_begin();
    quill_destroy(&heap_interface, p, @sizeOf(i64), @alignOf(i64));
    try testing.expectEqual(1, entries.items.len);
    quill_undo(mark);
    try testing.expectEqual(blocks + 1, live_blocks);
    quill_destroy(&heap_interface, p, @sizeOf(i64), @alignOf(i64));
    try testing.expectEqual(blocks, live_blocks);
    try expect_closed();
}

test "a save that moves down is still found where it went" {
    var a: i64 = 1;
    var b: i64 = 10;
    const outer = quill_begin();
    save(&a);
    _ = quill_begin();
    save(&a);
    save(&b);
    quill_end();
    // `b` moved down into the place of the copy of `a` that went
    save(&b);
    try testing.expectEqual(2, entries.items.len);
    quill_undo(outer);
    try expect_closed();
}

var undone: [8]u8 = undefined;
var undone_count: usize = 0;

fn note_undone(record: [*]u8) callconv(.c) void {
    undone[undone_count] = record[0];
    undone_count += 1;
}

test "undos run when a call around them fails, latest first, with the copies kept for them" {
    undone_count = 0;
    var given: u8 = 'a';
    const outer = quill_begin();
    for ([_]u8{ 'a', 'b' }) |c| {
        given = c;
        const record = quill_undo_record(note_undone, 8);
        const copy = quill_keep(@ptrCast(&given), 1);
        record[0] = copy[0];
    }
    given = 'z';
    quill_undo(outer);
    try testing.expectEqualSlices(u8, "ba", undone[0..undone_count]);
    try expect_closed();
}

test "undos of calls that end up final never run" {
    undone_count = 0;
    _ = quill_begin();
    _ = quill_undo_record(note_undone, 8);
    quill_end();
    try testing.expectEqual(0, undone_count);
    try expect_closed();
}
