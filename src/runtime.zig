const std = @import("std");
const builtin = @import("builtin");
const graph = @import("graph.zig");

const Called = @import("called.zig").Called;
const Site = @import("called.zig").Site;
const Allocator = std.mem.Allocator;

const checks = builtin.mode == .debug;
// In place of a package that isn't there, which was said already
const no_package = std.math.minInt(i64);
// The project whose `build` runs, for when it fails
var describing: ?[]const u8 = null;

// Zig's default handler would bring stack traces, the debug-info reader and its I/O into every program
pub const panic = std.debug.FullPanic(fail);

// What says which calls led here, in a program that has lines: those on the stack, and then the ones
// that wait for the call that was resumed
extern const quill_tracer: ?*const fn (resumed: ?*const Called) callconv(.c) void;

fn traces() bool {
    return !builtin.is_test and quill_tracer != null;
}

fn fail(message: []const u8, _: ?usize) noreturn {
    @branchHint(.cold);
    for ([_][]const u8{ "quill: ", message, "\n" }) |part| {
        _ = std.posix.system.write(std.posix.STDERR_FILENO, part.ptr, part.len);
    }
    if (traces()) quill_tracer.?(if (resumed) |frame| called_of(frame) else null);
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
    staged: Staged, // a file changed, which changes once nothing can undo it
    sent: *Item, // delivered as far up as the call that sent it has succeeded; undone by taking it back
    received: *Item, // undone by putting it back
    opened: *Channel, // undone by freeing it
    closed: *Channel, // freed once nothing can undo it
    began: *Build, // undone by freeing it
    grew: Build.Size, // undone by making it that size again
    dropped: *Build, // freed once nothing can undo it
    made: [:0]u8, // a directory, undone by removing it if it's empty
};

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
const heap: Allocator = std.heap.smp_allocator;
// Each thread has the log of the call it's running
threadlocal var entries: std.ArrayList(Entry) = .empty;
threadlocal var saved: std.ArrayList(u8) = .empty;
// Where each open call's entries start, innermost last
threadlocal var marks: std.ArrayList(usize) = .empty;
// Entries and saved bytes below these belong to calls that are waiting for an allocator to finish
threadlocal var base: usize = 0;
threadlocal var saved_base: usize = 0;
// The latest entry that saved each address
threadlocal var latest: std.AutoHashMapUnmanaged(usize, usize) = .empty;
// Where the latest memory from one of Zig's allocators was logged, unless entries have moved since
threadlocal var newest: usize = 0;
// Only counted in debug builds, and only for Zig's allocators: one written in Quill, like an arena, may
// free what it handed out all at once
var live_blocks: usize = 0;

fn tally(n: *usize, comptime by: enum { up, down }) void {
    _ = @atomicRmw(usize, n, if (by == .up) .Add else .Sub, 1, .monotonic);
}

const heap_interface = wrap(&heap);

// The log above is the one of the call running now. A call started alongside others keeps its own,
// which joins its caller's when it's waited for, so each is undone on its own if it fails.
const Log = struct {
    entries: std.ArrayList(Entry) = .empty,
    saved: std.ArrayList(u8) = .empty,
    marks: std.ArrayList(usize) = .empty,
    base: usize = 0,
    saved_base: usize = 0,
    latest: std.AutoHashMapUnmanaged(usize, usize) = .empty,
    // The log of the call that started this one, and how many calls were open in it then
    parent: ?*Log = null,
    depth: usize = 0,
    // Calls started from this log that haven't ended, and how many were open at the deepest start
    children: usize = 0,
    shared: usize = 0,
    canceled: bool = false,
    futures: ?*Future = null, // what it started and hasn't awaited, latest first
    kept: std.ArrayList(Kept) = .empty, // oldest first
    verdict: Verdict = .none,
    staged: std.ArrayList(Staged) = .empty, // the files its entries change, which calls it started see too
    task: ?*Task = null, // the build's node this is the log of

    fn deinit(l: *Log) void {
        l.entries.deinit(gpa);
        l.saved.deinit(gpa);
        l.marks.deinit(gpa);
        l.latest.deinit(gpa);
        l.kept.deinit(gpa);
        l.staged.deinit(gpa);
    }
};

var main_log: Log = .{};
threadlocal var current: *Log = &main_log;
// What a thread has while it runs no call, which nothing is logged in
threadlocal var scratch: Log = .{};

fn switch_to(l: *Log) void {
    if (l == current) return;
    current.entries = entries;
    current.saved = saved;
    current.marks = marks;
    current.base = base;
    current.saved_base = saved_base;
    current.latest = latest;
    entries = l.entries;
    saved = l.saved;
    marks = l.marks;
    base = l.base;
    saved_base = l.saved_base;
    latest = l.latest;
    current = l;
}

export fn quill_heap() *const Interface {
    return &heap_interface;
}

fn wrap(a: *const Allocator) Interface {
    return .{ .state = @ptrCast(@constCast(a)), .vtable = &zig_vtable };
}

const zig_vtable: VTable = .{
    .alloc = zig_alloc,
    .resize = zig_resize,
    .free = zig_free,
};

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
const Outside = struct { marks: std.ArrayList(usize), base: usize, saved_base: usize, outside: bool };

threadlocal var outside: bool = false;

fn step_outside() Outside {
    const was: Outside = .{ .marks = marks, .base = base, .saved_base = saved_base, .outside = outside };
    outside = true;
    marks = .empty;
    base = entries.items.len;
    saved_base = saved.items.len;
    return was;
}

fn step_back(was: Outside) void {
    if (checks and (marks.items.len != 0 or entries.items.len != base)) @panic("an allocator left a call open");
    marks.deinit(gpa);
    marks = was.marks;
    outside = was.outside;
    base = was.base;
    saved_base = was.saved_base;
}

// Zig's allocators can be used from any thread at once, and one written in Quill is used by one at a
// time: calls running at the same time can share an arena
fn raw_alloc(a: Interface, len: usize, alignment: usize) ?[*]u8 {
    const was = step_outside();
    defer step_back(was);
    const shared = a.vtable != &zig_vtable;
    if (shared) allocating.acquire();
    defer if (shared) allocating.release();
    return a.vtable.alloc(a.state, len, alignment);
}

fn raw_free(a: Interface, memory: [*]u8, len: usize, alignment: usize) void {
    const was = step_outside();
    defer step_back(was);
    const shared = a.vtable != &zig_vtable;
    if (shared) allocating.acquire();
    defer if (shared) allocating.release();
    a.vtable.free(a.state, memory, len, alignment);
}

var allocating: Recursive = .{};

// A lock taken by one thread at a time, which waits in the kernel when it has to
const Lock = struct {
    state: u32 = 0, // 0 free, 1 taken, 2 taken and waited for

    fn acquire(l: *Lock) void {
        if (@cmpxchgStrong(u32, &l.state, 0, 1, .acquire, .monotonic) == null) return;
        while (@atomicRmw(u32, &l.state, .Xchg, 2, .acquire) != 0) futex_wait(&l.state, 2, null);
    }

    fn release(l: *Lock) void {
        if (@atomicRmw(u32, &l.state, .Xchg, 0, .release) == 2) futex_wake(&l.state, 1);
    }
};

// One an allocator can take again while it has it, as an arena does when it asks the allocator under it
const Recursive = struct {
    lock: Lock = .{},
    owner: i32 = 0,
    depth: u32 = 0,

    fn acquire(r: *Recursive) void {
        const me = linux.gettid();
        if (@atomicLoad(i32, &r.owner, .monotonic) == me) {
            r.depth += 1;
            return;
        }
        r.lock.acquire();
        @atomicStore(i32, &r.owner, me, .monotonic);
        r.depth = 1;
    }

    fn release(r: *Recursive) void {
        r.depth -= 1;
        if (r.depth > 0) return;
        @atomicStore(i32, &r.owner, 0, .monotonic);
        r.lock.release();
    }
};

fn futex_wait(word: *const u32, expected: u32, ns: ?u64) void {
    var t: linux.timespec = undefined;
    if (ns) |n| t = .{ .sec = @intCast(n / std.time.ns_per_s), .nsec = @intCast(n % std.time.ns_per_s) };
    _ = linux.futex(
        word,
        .{ .cmd = .WAIT, .private = true },
        expected,
        .{ .timeout = if (ns != null) &t else null },
        null,
        0,
    );
}

// The kernel reads `n` as signed, so more than an `i32` holds would wake one
fn futex_wake(word: *const u32, n: i32) void {
    _ = linux.futex(
        word,
        .{ .cmd = .WAKE, .private = true },
        @intCast(n),
        .{ .val2 = 0 },
        null,
        0,
    );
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
    const since = @max(marks.items[marks.items.len - 1], kept_until());
    if (is_new(addr, since)) return;
    const before = latest.get(@intFromPtr(addr));
    if (saved_at(before, addr, size, since, entries.items.len)) return;
    const at = saved.items.len;
    saved.appendSlice(gpa, addr[0..size]) catch out_of_memory();
    latest.put(gpa, @intFromPtr(addr), entries.items.len) catch out_of_memory();
    log(.{ .write = .{ .addr = addr, .size = size, .at = at, .before = before } });
}

// Memory the innermost call created itself is freed by an undo, so nothing in it needs saving. That's
// only known of the latest, which is the one that gets filled. An allocator written in Quill can give out
// memory that was there before, like the bytes of a fixed buffer.
fn is_new(addr: [*]u8, since: usize) bool {
    if (newest < since or newest >= entries.items.len) return false;
    const block = switch (entries.items[newest]) {
        .created => |b| b,
        else => return false,
    };
    const start = @intFromPtr(block.memory);
    return counted(block) and @intFromPtr(addr) >= start and @intFromPtr(addr) < start + block.size;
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
    if (checks and counted(block)) tally(&live_blocks, .up);
    if (marks.items.len > 0) {
        if (counted(block)) newest = entries.items.len;
        log(.{ .created = block });
    }
    return block.memory;
}

export fn quill_destroy(allocator: *const Interface, memory: [*]u8, size: usize, alignment: usize) void {
    const block = block_of(allocator, memory, size, alignment);
    if (marks.items.len == 0) return release(block);
    const since = @max(marks.items[marks.items.len - 1], kept_until());
    if (created_since(block.memory, since, entries.items.len)) |made| return cancel(made, block);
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
            .undo, .staged, .sent, .received, .opened, .closed, .began, .grew, .dropped, .made => false,
        };
    }
};

fn counted(block: Block) bool {
    return block.allocator.vtable == &zig_vtable;
}

fn release(block: Block) void {
    if (checks) {
        // Reading it after this is a bug, so make it look like one
        @memset(block.memory[0..block.size], 0xaa);
        if (counted(block)) {
            if (@atomicLoad(usize, &live_blocks, .monotonic) == 0) @panic("more allocations freed than made");
            tally(&live_blocks, .down);
        }
    }
    raw_free(block.allocator, block.memory, block.size, block.alignment);
}

fn close_call() void {
    const mark = marks.pop().?;
    if (!outside) settle();
    if (marks.items.len > 0) return hand_over(mark, marks.items[marks.items.len - 1]);
    // Freeing runs an allocator, which may log and drop entries of its own above these
    var i = base;
    while (i < entries.items.len) : (i += 1) switch (entries.items[i]) {
        .destroyed => |block| release(block),
        .undo => |*u| u.discard(),
        .staged => |s| {
            unstage(s);
            s.commit();
        },
        .sent => |item| {
            deliver(item, .{});
            forget(item);
        },
        .received => |item| forget(item),
        .closed => |c| destroy(c),
        .dropped => |b| b.free(),
        .made => |path| gpa.free(path),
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
    // What kept futures did stays as it is, and goes with the call that ends their keeping
    if (current.kept.items.len > 0) {
        for (entries.items[child..]) |e| if (e == .sent) deliver(e.sent, here());
        return;
    }
    compact(child, HandOver{ .parent = parent, .child = child });
    var i = child;
    while (i < entries.items.len) {
        const e = entries.items[i];
        if (e == .destroyed) if (created_since(e.destroyed.memory, parent, i)) |made| {
            cancel(made, e.destroyed);
            i = made;
            continue;
        };
        if (e == .sent) deliver(e.sent, here());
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
    while (true) {
        if (!outside) if (current.kept.getLastOrNull()) |k| if (k.open >= marks.items.len and k.end == entries.items.len) {
            give_back();
            continue;
        };
        if (entries.items.len <= mark) break;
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
            // It was never freed, so dropping the entry is the whole undo
            .destroyed => {},
            .staged => |s| {
                unstage(s);
                s.discard();
            },
            .sent => |item| take_back(item),
            .received => |item| put_back(item),
            .opened => |c| destroy(c),
            .closed => {},
            .began => |b| b.free(),
            .grew => |size| size.build.shrink(size),
            .dropped => {},
            .made => |path| {
                _ = linux.unlinkat(linux.AT.FDCWD, path, linux.AT.REMOVEDIR);
                gpa.free(path);
            },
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

// Files change with the calls that change them. A file's new bytes are written beside it, as
// `.name.quill-<pid>-<n>`, and renamed over it once nothing can undo the call: a reader sees the old file
// or the new one, never part of either. A removed file goes then too. Until then, the program itself
// reads what it has written, and what it removed isn't there. Outside any call that can fail, the change
// is made at once. A process that dies partway through a commit may leave some files changed and others
// not, and what it staged beside them. Paths are made absolute first, so `x.txt` and `./x.txt` are one file.
const linux = std.os.linux;

const Staged = struct {
    path: [:0]u8,
    temp: ?[:0]u8, // what it will hold; null when it's removed

    fn commit(s: Staged) void {
        const rc = if (s.temp) |t| linux.renameat(linux.AT.FDCWD, t, linux.AT.FDCWD, s.path) else linux.unlinkat(
            linux.AT.FDCWD,
            s.path,
            0,
        );
        if (failure(rc) != 0) std.debug.panic("couldn't change `{s}` once its call succeeded: error {d}", .{ s.path, failure(rc) });
        s.free();
    }

    fn discard(s: Staged) void {
        if (s.temp) |t| _ = linux.unlinkat(linux.AT.FDCWD, t, 0);
        s.free();
    }

    fn free(s: Staged) void {
        if (s.temp) |t| gpa.free(t);
        gpa.free(s.path);
    }
};

var staged_count: u64 = 0;

// The errno of a call that failed, or 0
fn failure(rc: usize) i32 {
    return @intCast(@backingInt(linux.errno(rc)));
}

// `a/./b/../c` from the working directory, as `/home/me/a/c`. Links aren't followed.
fn path_of(ptr: [*]const u8, len: usize) [:0]u8 {
    var whole: std.ArrayList(u8) = .empty;
    defer whole.deinit(gpa);
    if (len == 0 or ptr[0] != '/') {
        var cwd: [4096]u8 = undefined;
        const rc = linux.getcwd(&cwd, cwd.len);
        if (failure(rc) == 0) whole.appendSlice(gpa, std.mem.sliceTo(&cwd, 0)) catch out_of_memory();
        whole.append(gpa, '/') catch out_of_memory();
    }
    whole.appendSlice(gpa, ptr[0..len]) catch out_of_memory();
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(gpa);
    var it = std.mem.tokenizeScalar(u8, whole.items, '/');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            _ = parts.pop();
            continue;
        }
        parts.append(gpa, part) catch out_of_memory();
    }
    var out: std.ArrayList(u8) = .empty;
    for (parts.items) |part| {
        out.append(gpa, '/') catch out_of_memory();
        out.appendSlice(gpa, part) catch out_of_memory();
    }
    if (parts.items.len == 0) out.append(gpa, '/') catch out_of_memory();
    return out.toOwnedSliceSentinel(gpa, 0) catch out_of_memory();
}

var staging: Lock = .{};

fn stage(s: Staged) void {
    staging.acquire();
    defer staging.release();
    current.staged.append(gpa, s) catch out_of_memory();
}

fn unstage(s: Staged) void {
    staging.acquire();
    defer staging.release();
    var i = current.staged.items.len;
    while (i > 0) {
        i -= 1;
        if (current.staged.items[i].path.ptr == s.path.ptr) {
            _ = current.staged.orderedRemove(i);
            return;
        }
    }
}

// Where the program finds what's at `path`: the latest change not made yet, by this call, the nodes a
// build ran before it or the calls that started it, or else the file itself. Null once it's removed.
fn view(path: []const u8) ?[:0]u8 {
    staging.acquire();
    defer staging.release();
    var l: ?*const Log = current;
    const at = while (l) |x| : (l = x.parent) {
        if (latest_in(x, path)) |s| break s.temp orelse return null;
        if (x.task) |t| if (t.latest_before(path)) |s| break s.temp orelse return null;
    } else path;
    return gpa.dupeSentinel(u8, at, 0) catch out_of_memory();
}

fn latest_in(l: *const Log, path: []const u8) ?Staged {
    var i = l.staged.items.len;
    while (i > 0) {
        i -= 1;
        if (std.mem.eql(u8, l.staged.items[i].path, path)) return l.staged.items[i];
    }
    return null;
}

fn open_view(given: []const u8) i32 {
    const path = path_of(given.ptr, given.len);
    defer gpa.free(path);
    const f = view(path) orelse return -@as(i32, @backingInt(linux.E.NOENT));
    defer gpa.free(f);
    const rc = linux.openat(linux.AT.FDCWD, f, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (failure(rc) != 0) return -failure(rc);
    return @intCast(rc);
}

// How many bytes the program would read at `path`, or minus the errno
export fn quill_fs_size(ptr: [*]const u8, len: usize) i64 {
    const fd = open_view(ptr[0..len]);
    if (fd < 0) return fd;
    defer _ = linux.close(fd);
    var info: linux.Statx = undefined;
    const rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .SIZE = true, .TYPE = true }, &info);
    if (failure(rc) != 0) return -failure(rc);
    if (info.mode & linux.S.IFMT == linux.S.IFDIR) return -@as(i64, @backingInt(linux.E.ISDIR));
    return @intCast(info.size);
}

// Reads up to `count` bytes of what's at `path` into `into`: how many it read, or minus the errno
export fn quill_fs_read(ptr: [*]const u8, len: usize, into: [*]u8, count: usize) i64 {
    const fd = open_view(ptr[0..len]);
    if (fd < 0) return fd;
    defer _ = linux.close(fd);
    var done: usize = 0;
    while (done < count) {
        const rc = linux.read(fd, into + done, count - done);
        if (failure(rc) != 0) return -failure(rc);
        if (rc == 0) break;
        done += rc;
    }
    return @intCast(done);
}

export fn quill_fs_exists(ptr: [*]const u8, len: usize) bool {
    const fd = open_view(ptr[0..len]);
    if (fd < 0) return false;
    _ = linux.close(fd);
    return true;
}

// `/a/.b.quill-7-1` for `/a/b`: a name nothing else uses
fn temp_beside(path: []const u8) [:0]u8 {
    const slash = if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| i + 1 else 0;
    const n = @atomicRmw(u64, &staged_count, .Add, 1, .monotonic) + 1;
    return std.fmt.allocPrintSentinel(
        gpa,
        "{s}.{s}.quill-{d}-{d}",
        .{ path[0..slash], path[slash..], linux.getpid(), n },
        0,
    ) catch out_of_memory();
}

// Writes `bytes` beside `path` to be put in its place, after what's there now with `append`. The
// errno, or 0.
export fn quill_fs_write(ptr: [*]const u8, len: usize, bytes: [*]const u8, count: usize, append: bool) i32 {
    const path = path_of(ptr, len);
    const staged: Staged = .{ .path = path, .temp = temp_beside(path) };
    if (write_temp(staged, bytes[0..count], append)) |code| {
        staged.discard();
        return code;
    }
    if (marks.items.len == 0) {
        staged.commit();
    } else {
        stage(staged);
        log(.{ .staged = staged });
    }
    return 0;
}

// The new file keeps the old one's permissions. What couldn't be renamed over is found now, while the
// call can still fail.
fn write_temp(s: Staged, bytes: []const u8, append: bool) ?i32 {
    var mode: linux.mode_t = 0o644;
    var info: linux.Statx = undefined;
    if (failure(linux.statx(linux.AT.FDCWD, s.path, 0, .{ .MODE = true, .TYPE = true }, &info)) == 0) {
        if (info.mode & linux.S.IFMT == linux.S.IFDIR) return @backingInt(linux.E.ISDIR);
        mode = info.mode & 0o7777;
    }
    const rc = linux.openat(
        linux.AT.FDCWD,
        s.temp.?,
        .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true },
        mode,
    );
    if (failure(rc) != 0) return failure(rc);
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    if (append) {
        const from = open_view(s.path);
        if (from >= 0) {
            defer _ = linux.close(from);
            var buffer: [16384]u8 = undefined;
            while (true) {
                const got = linux.read(from, &buffer, buffer.len);
                if (failure(got) != 0) return failure(got);
                if (got == 0) break;
                if (write_all(fd, buffer[0..got])) |code| return code;
            }
        } else if (from != -@as(i32, @backingInt(linux.E.NOENT))) return -from;
    }
    if (write_all(fd, bytes)) |code| return code;
    const synced = linux.fsync(fd);
    if (failure(synced) != 0) return failure(synced);
    return null;
}

fn write_all(fd: i32, bytes: []const u8) ?i32 {
    var done: usize = 0;
    while (done < bytes.len) {
        const rc = linux.write(fd, bytes.ptr + done, bytes.len - done);
        if (failure(rc) != 0) return failure(rc);
        done += rc;
    }
    return null;
}

// Removes `path` once nothing can undo the call. The errno, or 0: removing what isn't there fails, and
// so does removing a directory.
export fn quill_fs_remove(ptr: [*]const u8, len: usize) i32 {
    const size = quill_fs_size(ptr, len);
    if (size < 0) return @intCast(-size);
    const staged: Staged = .{ .path = path_of(ptr, len), .temp = null };
    if (marks.items.len == 0) {
        const rc = linux.unlinkat(linux.AT.FDCWD, staged.path, 0);
        staged.free();
        return failure(rc);
    }
    stage(staged);
    log(.{ .staged = staged });
    return 0;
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

export fn quill_overflow() noreturn {
    @panic("integer overflow");
}

export fn quill_divided_by_zero() noreturn {
    @panic("division by zero");
}

export fn quill_shift_too_far() noreturn {
    @panic("shift amount is greater than the type size");
}

export fn quill_invalid_enum() noreturn {
    @panic("invalid enum value");
}

export fn quill_float_out_of_bounds() noreturn {
    @panic("integer part of floating point value out of bounds");
}

export fn quill_unequal_lengths(a: usize, b: usize) noreturn {
    std.debug.panic("for loop over objects with non-equal lengths: {d} and {d}", .{ a, b });
}

// `names` are of every error, and `code` is one more than where in them it is
export fn quill_main_failed(names: *const graph.Many(graph.Text), code: u16) void {
    const name = names.items()[code - 1].items();
    const dir = describing orelse return say("error: {s}\n", .{name});
    const file = path_in(dir, "build.qu");
    defer gpa.free(file);
    say("error: `{s}` failed: {s}\n", .{ file, name });
}

export fn quill_exit() void {
    if (!checks) return;
    if (marks.items.len != 0 or entries.items.len != 0 or base != 0) {
        std.debug.panic("{d} calls still open and {d} entries still logged at exit", .{ marks.items.len, entries.items.len });
    }
    if (live_blocks != 0) std.debug.panic("{d} allocations never freed", .{live_blocks});
    if (frames != 0 or timers.items.len != 0 or started != 0) std.debug.panic("{d} suspending calls never finished", .{frames});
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

const bump_vtable: VTable = .{
    .alloc = bump_alloc,
    .resize = bump_resize,
    .free = bump_free,
};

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

// The system's pages, for `std.heap.page()`. Its state stays where it is, so an `Allocator` can point to it.
const page: Allocator = std.heap.page_allocator;

export fn quill_page() Interface {
    return wrap(&page);
}

// Just below the undoing call's frame are the frames of calls that have returned. The window keeps heap
// addresses out, which is only reliable enough for debug builds.
fn check_live(addr: [*]u8, frame: usize) void {
    const a = @intFromPtr(addr);
    if (a < frame + 2 * @sizeOf(usize) and a + (1 << 20) > frame) {
        @panic("undo would write into the frame of a call that has returned");
    }
}

// A suspending call is a coroutine, and a call that's waiting is its frame. One that waits on its own
// account, as `sleep` does, is resumed by the `Io` once what it waits for is done; one that waits for a
// call it made is resumed once that call ends. `main`'s `Io` is a pool of threads, one for each core and
// `main`'s among them: each runs what's ready, and sleeps until a timer is due when nothing is. A frame
// is resumed with the log of the call it's part of, on whichever thread takes it. A thread lets go of a
// log before the frame that has it can be resumed elsewhere, so a log is only ever on one thread.
const Frame = *anyopaque;

const Kind = enum(u8) { blocking, threads };

const Runtime = extern struct { kind: Kind };

var blocking_io: Runtime = .{ .kind = .blocking };
var threads_io: Runtime = .{ .kind = .threads };

const Waiting = struct { frame: Frame, log: *Log };

const Timer = struct { at: u64, waiting: Waiting };

// What a caller gives a suspending call: who to resume when it ends, and with which log, and the log of
// a call started alongside others, which is the call's own until it's waited for. Whichever of the call
// ending and the caller waiting comes second, on whichever thread, decides whether the caller waits.
const Link = extern struct {
    waiter: ?Frame,
    waiter_log: *Log,
    own: ?*Log,
    state: u32,
};

const running: u32 = 0;
const waited_for: u32 = 1;
const ended: u32 = 2;
const in_build: u32 = 3; // a node, which nothing waits for by itself

// Resuming a frame is LLVM's to do, so the program hands over a function that does it
var resume_frame: ?*const fn (Frame) callconv(.c) void = null;
var destroy_frame: ?*const fn (Frame) callconv(.c) void = null;
var scheduling: Lock = .{};
var ready: std.ArrayList(Waiting) = .empty;
var next_ready: usize = 0;
var timers: std.ArrayList(Timer) = .empty;
// Counts what's been made ready, for idle threads to wait on
var wakes: u32 = 0;
// `main`'s, which its thread runs until it ends
var main_link: ?*Link = null;
var frames: usize = 0;
var started: usize = 0;
// The threads of the pool, and those of them with nothing to run
var pool: usize = 1;
var idle: usize = 0;

const frame_header = 16;

// What the thread took to run
threadlocal var resumed: ?Frame = null;
// Who makes the suspending call that's about to start
threadlocal var calling: Called = .{};

// Where the thread's stack was when it took what it's running
threadlocal var stack_start: usize = 0;
const stack_use = 1 << 20;

export fn quill_io_blocking() *Runtime {
    return &blocking_io;
}

export fn quill_io_default() *Runtime {
    return &threads_io;
}

extern fn pthread_create(thread: *usize, attr: ?*const anyopaque, start: *const fn (?*anyopaque) callconv(.c) ?*anyopaque, arg: ?*anyopaque) c_int;

// The other threads of the pool, which run until the program ends
export fn quill_start(run: *const fn (Frame) callconv(.c) void, destroy_ended: *const fn (Frame) callconv(.c) void) void {
    resume_frame = run;
    destroy_frame = destroy_ended;
    stack_start = @frameAddress();
    var set: linux.cpu_set_t = @splat(0);
    const cores: usize = if (linux.sched_getaffinity(0, @sizeOf(linux.cpu_set_t), &set) == 0) linux.CPU_COUNT(set) else 1;
    scheduling.acquire();
    defer scheduling.release();
    for (1..@max(cores, 1)) |_| {
        var thread: usize = undefined;
        if (pthread_create(&thread, null, worker, null) != 0) break;
        pool += 1;
    }
}

fn worker(_: ?*anyopaque) callconv(.c) ?*anyopaque {
    current = &scratch;
    while (next(null)) |w| take(w);
    return null;
}

// Runs what's ready until `main` has ended, and takes its log back
export fn quill_run(link: *Link) void {
    main_link = link;
    while (next(link)) |w| take(w);
    switch_to(&main_log);
}

fn take(w: Waiting) void {
    switch_to(w.log);
    stack_start = @frameAddress();
    resumed = w.frame;
    resume_frame.?(w.frame);
    resumed = null;
}

// Waits until something is ready, or `stop` has ended. What's been woken is read first: `stop` ends
// without the lock, so seen after, its wake could be missed.
fn next(stop: ?*Link) ?Waiting {
    scheduling.acquire();
    defer scheduling.release();
    while (true) {
        const seen = @atomicLoad(u32, &wakes, .acquire);
        if (next_ready < ready.items.len) {
            const w = ready.items[next_ready];
            next_ready += 1;
            if (next_ready == ready.items.len) {
                ready.clearRetainingCapacity();
                next_ready = 0;
            }
            return w;
        }
        if (stop) |l| if (@atomicLoad(u32, &l.state, .acquire) == ended) return null;
        const at = now();
        var soonest: ?u64 = null;
        var i: usize = 0;
        while (i < timers.items.len) {
            const t = timers.items[i];
            if (t.at <= at) {
                ready.append(gpa, t.waiting) catch out_of_memory();
                _ = timers.swapRemove(i);
                continue;
            }
            soonest = if (soonest) |s| @min(s, t.at) else t.at;
            i += 1;
        }
        if (next_ready < ready.items.len) continue;
        idle += 1;
        defer idle -= 1;
        if (idle == pool and soonest == null and release_stuck()) continue;
        scheduling.release();
        futex_wait(&wakes, seen, if (soonest) |s| s - at else null);
        scheduling.acquire();
    }
}

fn wake(n: i32) void {
    _ = @atomicRmw(u32, &wakes, .Add, 1, .release);
    futex_wake(&wakes, n);
}

fn make_ready(w: Waiting) void {
    scheduling.acquire();
    ready.append(gpa, w) catch out_of_memory();
    scheduling.release();
    wake(1);
}

// Before what it's running can be resumed by another thread
fn let_go() void {
    switch_to(&scratch);
}

// What's kept before a frame, for freeing it. Before that is a `Called`, in a program that has lines.
const Header = extern struct { size: usize align(frame_header), recurses: bool };

fn before_frame() usize {
    return if (traces()) 2 * frame_header else frame_header;
}

fn called_of(frame: Frame) *Called {
    return @ptrFromInt(@intFromPtr(frame) - 2 * frame_header);
}

// Comes before each suspending call, in a program that has lines. `caller` is none for a call that's
// started on its own.
export fn quill_calling(site: ?*const Site, caller: ?Frame) void {
    calling = .{ .site = site, .by = if (caller) |frame| called_of(frame) else null };
}

// How deep a cycle of calls goes isn't known, so what its frames can take is limited: going on for ever
// ends with an error, not with the machine out of memory
var recursive_limit: usize = 64 << 20;
var recursive_bytes: usize = 0;

// None when a call on a cycle can't have one, which is an error it can fail with
export fn quill_frame(size: usize, recurses: bool) ?[*]u8 {
    const from = calling;
    calling = .{};
    if (recurses and @atomicRmw(usize, &recursive_bytes, .Add, size, .monotonic) + size > recursive_limit) {
        _ = @atomicRmw(usize, &recursive_bytes, .Sub, size, .monotonic);
        return null;
    }
    const before = before_frame();
    const memory = gpa.alignedAlloc(u8, .fromByteUnits(frame_header), before + size) catch {
        if (!recurses) @panic("out of memory for a suspending call");
        _ = @atomicRmw(usize, &recursive_bytes, .Sub, size, .monotonic);
        return null;
    };
    const frame: [*]align(frame_header) u8 = @alignCast(memory.ptr + before);
    @as(*Header, @ptrCast(frame - frame_header)).* = .{ .size = size, .recurses = recurses };
    if (traces()) called_of(frame).* = from;
    if (checks) tally(&frames, .up);
    return frame;
}

export fn quill_unframe(memory: [*]u8) void {
    const before = before_frame();
    const start: [*]align(frame_header) u8 = @alignCast(memory - before);
    const header = @as(*Header, @ptrCast(@alignCast(memory - frame_header))).*;
    if (header.recurses) _ = @atomicRmw(usize, &recursive_bytes, .Sub, header.size, .monotonic);
    gpa.free(start[0 .. before + header.size]);
    if (checks) tally(&frames, .down);
}

// A call made with the caller's log
export fn quill_link(link: *Link) void {
    link.* = .{ .waiter = null, .waiter_log = current, .own = null, .state = running };
}

// A call started alongside others runs with a log of its own, opened as a transaction is, so all it
// does can be undone or handed to its caller once it's waited for
export fn quill_start_task(link: *Link) void {
    const own = gpa.create(Log) catch @panic("out of memory for a suspending call");
    const depth = marks.items.len;
    own.* = .{ .parent = current, .depth = depth };
    current.shared = if (current.children == 0) depth else @max(current.shared, depth);
    current.children += 1;
    link.* = .{ .waiter = null, .waiter_log = current, .own = own, .state = running };
    switch_to(own);
    _ = quill_begin();
    if (checks) tally(&started, .up);
}

// Back to the caller's log once the call has ended or waits
export fn quill_back(link: *Link) void {
    switch_to(link.waiter_log);
}

// Whether `frame` must wait for the call: not when it has ended, and then the caller's log is back
export fn quill_wait(link: *Link, frame: Frame) bool {
    link.waiter = frame;
    let_go();
    if (@cmpxchgStrong(
        u32,
        &link.state,
        running,
        waited_for,
        .acq_rel,
        .acquire,
    ) == null) return true;
    switch_to(link.waiter_log);
    return false;
}

// Once this is ended, the caller may go on and free the frame, so nothing here is read after
export fn quill_finished(link: *Link) void {
    let_go();
    const stops = link == main_link;
    const was = @atomicRmw(u32, &link.state, .Xchg, ended, .acq_rel);
    if (was == waited_for) make_ready(.{ .frame = link.waiter.?, .log = link.waiter_log });
    if (was == in_build) node_ended(@fieldParentPtr("link", link));
    if (stops) wake(std.math.maxInt(i32));
}

// The started call succeeded, so what it did is the caller's now, as a call's that succeeded is. Its
// entries go on the caller's log as a call of their own that has just ended.
export fn quill_join(link: *Link) void {
    const own = link.own.?;
    if (checks and (own.marks.items.len != 1 or own.base != 0)) @panic("a call started alongside others left a call open");
    _ = quill_begin();
    take_entries(own);
    close_call();
    end_task(own);
}

fn take_entries(own: *Log) void {
    const shift = saved.items.len;
    saved.appendSlice(gpa, own.saved.items) catch out_of_memory();
    {
        staging.acquire();
        defer staging.release();
        current.staged.appendSlice(gpa, own.staged.items) catch out_of_memory();
        own.staged.clearRetainingCapacity();
    }
    for (own.entries.items) |e| {
        var entry = e;
        if (entry == .write) {
            const w = &entry.write;
            w.at += shift;
            w.before = latest.get(@intFromPtr(w.addr));
            latest.put(gpa, @intFromPtr(w.addr), entries.items.len) catch out_of_memory();
        }
        log(entry);
    }
}

// The started call failed, or was started after one that did, so all it did is undone
export fn quill_discard(link: *Link) void {
    const own = link.own.?;
    const was = current;
    switch_to(own);
    quill_undo(0);
    switch_to(was);
    end_task(own);
}

fn end_task(own: *Log) void {
    if (checks and own.kept.items.len > 0) @panic("a call started alongside others left what it was given");
    own.parent.?.children -= 1;
    own.deinit();
    gpa.destroy(own);
    if (checks) tally(&started, .down);
}

// What `io.async` gives: the link the call ends through, its frame, and what it returns, past `future_out`.
// `io.concurrent` gets none from an `Io` that can't run the call alongside. The log it's started from
// keeps it, so a call that fails can end what it started.
const Future = extern struct {
    link: Link,
    frame: ?Frame,
    size: usize, // of what it returns
    depth: usize, // how many calls were open when it started
    previous: ?*Future, // started before it
    next: ?*Future,
    fallible: bool,
};

const future_out = 80;

comptime {
    std.debug.assert(@sizeOf(Link) == 32 and @offsetOf(Future, "frame") == 32 and @sizeOf(Future) <= future_out);
}

export fn quill_future(io: *Runtime, size: usize, concurrent: bool, fallible: bool) ?*Future {
    if (concurrent and io.kind == .blocking) return null;
    const memory = gpa.alignedAlloc(u8, .@"16", future_out + size) catch @panic("out of memory for a call started on its own");
    const future: *Future = @ptrCast(memory.ptr);
    future.* = .{
        .link = undefined,
        .frame = null,
        .size = size,
        .depth = marks.items.len,
        .previous = current.futures,
        .next = null,
        .fallible = fallible,
    };
    if (current.futures) |f| f.next = future;
    current.futures = future;
    return future;
}

// A call that fails ends the calls it started before it's undone. Those that can fail are told so.
export fn quill_cancel_started() void {
    var it = quill_started();
    while (it) |f| : (it = f.previous) {
        if (f.depth < marks.items.len) return;
        if (f.fallible) quill_cancel(&f.link);
    }
}

// The frame of a call that has ended, for freeing it. One that was given back has none left.
export fn quill_ended_frame(future: *Future) ?Frame {
    defer future.frame = null;
    return future.frame;
}

export fn quill_end_started(future: *Future) void {
    if (future.link.own != null) quill_discard(&future.link);
    unfuture(future);
}

// `await` takes what the call did as the caller's if it succeeded, and undoes it if it failed. A future
// given to a call that can still fail is kept until that call ends, since failing gives it back.
export fn quill_awaited(future: *Future, code: u16) void {
    const own = future.link.own;
    if (future.depth >= marks.items.len) {
        if (own != null) if (code == 0) quill_join(&future.link) else quill_discard(&future.link);
        return unfuture(future);
    }
    const start = entries.items.len;
    if (own) |l| if (code == 0) {
        take_entries(l);
        l.entries.clearAndFree(gpa);
        l.saved.clearAndFree(gpa);
        l.latest.clearAndFree(gpa);
    } else {
        quill_discard(&future.link);
        future.link.own = null;
    };
    const k: Kept = .{ .future = future, .open = marks.items.len, .start = start, .end = entries.items.len };
    current.kept.append(gpa, k) catch out_of_memory();
}

// A future awaited by a call it was given to: how many calls were open, and which entries it added
const Kept = struct { future: *Future, open: usize, start: usize, end: usize };

// Where the entries end that a failing call must be able to give back
fn kept_until() usize {
    return if (current.kept.getLastOrNull()) |k| k.end else 0;
}

// The latest future awaited by the failing call goes back to who gave it, finished, with what its call did
fn give_back() void {
    const k = current.kept.pop().?;
    const own = k.future.link.own orelse return;
    own.entries.appendSlice(gpa, entries.items[k.start..]) catch out_of_memory();
    for (own.entries.items) |e| if (e == .staged) {
        unstage(e.staged);
        staging.acquire();
        defer staging.release();
        own.staged.append(gpa, e.staged) catch out_of_memory();
    };
    for (own.entries.items) |*e| if (e.* == .write) {
        const w = &e.write;
        const bytes = saved.items[w.at..][0..w.size];
        w.at = own.saved.items.len;
        own.saved.appendSlice(gpa, bytes) catch out_of_memory();
    };
    while (entries.items.len > k.start) if (entries.pop()) |e| if (e == .write) {
        saved.shrinkRetainingCapacity(e.write.at);
        relink(entries.items.len, e.write.addr, e.write.before);
    };
}

// When a call ends, what it started and didn't await is its caller's, and no failure can give back what
// it awaited of its caller's
fn settle() void {
    const open = marks.items.len;
    {
        scheduling.acquire();
        defer scheduling.release();
        var it = current.futures;
        while (it) |f| : (it = f.previous) {
            if (f.depth <= open) break;
            f.depth = open;
            if (f.link.own) |own| own.depth = open;
        }
    }
    var i: usize = 0;
    while (i < current.kept.items.len) {
        const k = &current.kept.items[i];
        k.open = @min(k.open, open);
        if (k.future.depth < open) {
            i += 1;
            continue;
        }
        const future = current.kept.orderedRemove(i).future;
        if (future.link.own) |own| end_task(own);
        unfuture(future);
    }
}

// The latest call the failing one started and hasn't awaited
export fn quill_started() ?*Future {
    const f = current.futures orelse return null;
    return if (f.depth >= marks.items.len) f else null;
}

// Ends a call that sends. One started on its own is awaited sooner or later, or undone together with
// whoever could receive from it, so what it sent is there as soon as it succeeds.
export fn quill_succeeded(link: *Link, code: u16) void {
    const own = link.own.?;
    if (code != 0) return;
    scheduling.acquire();
    defer scheduling.release();
    for (entries.items) |e| if (e == .sent) move_to(e.sent, .{ .log = own.parent, .depth = own.depth });
}

fn unfuture(future: *Future) void {
    if (future.next) |f| f.previous = future.previous else current.futures = future.previous;
    if (future.previous) |f| f.next = future.next;
    const memory = @as([*]align(16) u8, @ptrCast(@alignCast(future)))[0 .. future_out + future.size];
    if (checks) @memset(memory, 0xaa);
    gpa.free(memory);
}

// A call started on its own hands its frame to the `Io`, which runs it on a thread of its own; the
// blocking `Io` runs it at once
export fn quill_yield(frame: Frame, io: *Runtime) bool {
    if (current.task) |t| t.frame = frame;
    if (io.kind == .blocking) return false;
    const w: Waiting = .{ .frame = frame, .log = current };
    let_go();
    make_ready(w);
    return true;
}

// A call starts on its caller's stack, so a deep cycle would run out of it. With little left, the call
// waits for a thread to resume it, which does so with the stack empty.
export fn quill_descend(frame: Frame) bool {
    if (stack_start -| @frameAddress() < stack_use) return false;
    const w: Waiting = .{ .frame = frame, .log = current };
    let_go();
    make_ready(w);
    return true;
}

// Up to `window` passes of a loop run at the same time, each with a slot for its link, its frame and what
// it returns
export fn quill_passes(window: usize, size: usize) [*]align(16) u8 {
    return (gpa.alignedAlloc(u8, .@"16", window * size) catch @panic("out of memory for the passes of a loop")).ptr;
}

export fn quill_passed(slots: [*]align(16) u8, window: usize, size: usize) void {
    gpa.free(slots[0 .. window * size]);
}

// Whether the call must wait: on the blocking `Io` the thread sleeps instead
export fn quill_io_sleep(frame: Frame, io: *Runtime, ns: u64) bool {
    switch (io.kind) {
        .blocking => {
            sleep_for(ns);
            return false;
        },
        .threads => {
            const timer: Timer = .{ .at = now() +| ns, .waiting = .{ .frame = frame, .log = current } };
            let_go();
            scheduling.acquire();
            timers.append(gpa, timer) catch @panic("out of memory for a timer");
            scheduling.release();
            wake(1);
            return true;
        },
    }
}

// A channel's items are kept in piles, one for each call they've been delivered as far as: `depth` calls
// deep in `log`, or to everyone. The calls that see a pile are the ones made from there, and if that
// call is undone, so are they. All of it is guarded by `scheduling`, so a call that finds nothing and one
// that sends to it can't miss each other.
const Level = struct { log: ?*Log = null, depth: usize = 0 };

const What = enum { value, end, broken };

const Item = struct {
    channel: *Channel,
    what: What,
    block: Block,
    sequence: u64 = 0,
    level: Level = .{},
    queued: bool = false,
    gone: bool = false, // what sent it was undone before what received it
    entries: u8 = 0, // the log entries that name it
    previous: ?*Item = null,
    next: ?*Item = null,
};

const item_header = std.mem.alignForward(usize, @sizeOf(Item), 16);

const Pile = struct {
    level: Level,
    first: ?*Item = null,
    last: ?*Item = null,
    counts: [3]usize = @splat(0), // how many there are of each `What`

    fn count(p: *Pile, what: What) *usize {
        return &p.counts[@backingInt(what)];
    }

    fn has(p: Pile, what: What) usize {
        return p.counts[@backingInt(what)];
    }
};

const Wait = struct { waiting: Waiting, sends: bool };

const Channel = struct {
    memory: Interface,
    capacity: usize,
    immediate: bool, // what's sent is delivered at once, and nothing undoes it
    sent: u64 = 0,
    piles: std.ArrayList(Pile) = .empty,
    waits: std.ArrayList(Wait) = .empty,
    previous: ?*Channel = null,
    next: ?*Channel = null,
};

var channels: ?*Channel = null;

// What a call that waited is told when it wasn't woken by what it waited for
const Verdict = enum { none, over, deadlock };

const Answer = enum(i32) { ready, wait, end, closed, canceled, deadlock };

// What the thread's call has just received
threadlocal var taken: *Item = undefined;

fn here() Level {
    return if (marks.items.len == 0) .{} else .{ .log = current, .depth = marks.items.len };
}

// Whether a call with this log is made from the one `level` is delivered as far as
fn visible(level: Level, log_of: *const Log) bool {
    const from = level.log orelse return true;
    var l = log_of;
    var limit: usize = std.math.maxInt(usize);
    while (l != from) {
        limit = l.depth;
        l = l.parent orelse return false;
    }
    return level.depth <= limit;
}

fn is_canceled(log_of: *const Log) bool {
    var l: ?*const Log = log_of;
    while (l) |x| : (l = x.parent) if (x.canceled) return true;
    return false;
}

fn pile_at(c: *Channel, level: Level) *Pile {
    for (c.piles.items) |*p| if (p.level.log == level.log and p.level.depth == level.depth) return p;
    const p = c.piles.addOne(gpa) catch out_of_memory();
    p.* = .{ .level = level };
    return p;
}

// Each pile is in the order its items were sent, and nearly always what's added was sent last
fn enqueue(item: *Item) void {
    const p = pile_at(item.channel, item.level);
    var after = p.last;
    while (after) |x| : (after = x.previous) if (x.sequence < item.sequence) break;
    item.previous = after;
    item.next = if (after) |x| x.next else p.first;
    if (item.previous) |x| x.next = item else p.first = item;
    if (item.next) |x| x.previous = item else p.last = item;
    p.count(item.what).* += 1;
    item.queued = true;
}

fn unqueue(item: *Item) void {
    const c = item.channel;
    const p = pile_at(c, item.level);
    if (item.previous) |x| x.next = item.next else p.first = item.next;
    if (item.next) |x| x.previous = item.previous else p.last = item.previous;
    p.count(item.what).* -= 1;
    item.queued = false;
    if (p.first == null) _ = c.piles.swapRemove((@intFromPtr(p) - @intFromPtr(c.piles.items.ptr)) / @sizeOf(Pile));
}

// How many items others could take now. What a call sent itself and nobody else can see isn't counted,
// or it could wait for room only its own end makes.
fn delivered(c: *const Channel, log_of: *const Log) usize {
    var n: usize = 0;
    for (c.piles.items) |p| {
        if (!visible(p.level, log_of)) continue;
        if (p.level.log == log_of and (log_of.children == 0 or p.level.depth > log_of.shared)) continue;
        n += p.has(.value);
    }
    return n;
}

fn resume_wait(c: *Channel, i: usize, verdict: Verdict) void {
    const w = c.waits.orderedRemove(i);
    w.waiting.log.verdict = verdict;
    ready.append(gpa, w.waiting) catch out_of_memory();
    wake(1);
}

fn wake_receiver(c: *Channel, level: Level) void {
    for (c.waits.items, 0..) |w, i| if (!w.sends and visible(level, w.waiting.log)) return resume_wait(c, i, .none);
}

fn wake_sender(c: *Channel) void {
    for (c.waits.items, 0..) |w, i| if (w.sends and delivered(c, w.waiting.log) < c.capacity) return resume_wait(c, i, .none);
}

// The end of a channel is for everyone who can see it, and one item is for one of them
fn announce(item: *Item) void {
    const c = item.channel;
    if (item.what == .value) return wake_receiver(c, item.level);
    var i: usize = 0;
    while (i < c.waits.items.len) {
        if (visible(item.level, c.waits.items[i].waiting.log)) resume_wait(c, i, .none) else i += 1;
    }
}

// Every thread is idle and nothing is due, so what's waited for can't come. A send waits only so that a
// channel doesn't grow, so it goes on; when nothing waits to send, each receive fails.
fn release_stuck() bool {
    if (main_link) |l| if (@atomicLoad(u32, &l.state, .acquire) == ended) return false;
    for ([_]bool{ true, false }) |sends| {
        var any = false;
        var it = channels;
        while (it) |c| : (it = c.next) {
            var i: usize = 0;
            while (i < c.waits.items.len) {
                if (c.waits.items[i].sends != sends) {
                    i += 1;
                    continue;
                }
                resume_wait(c, i, if (sends) .over else .deadlock);
                any = true;
            }
        }
        if (any) return true;
    }
    return false;
}

// The call that sent it has succeeded, so the one that made that call has sent it now
fn deliver(item: *Item, level: Level) void {
    scheduling.acquire();
    defer scheduling.release();
    move_to(item, level);
}

fn move_to(item: *Item, level: Level) void {
    // What a started call sent was delivered when it succeeded
    if (item.level.log != null and item.level.log == level.log and item.level.depth <= level.depth) return;
    if (!item.queued) {
        item.level = level;
        return;
    }
    unqueue(item);
    item.level = level;
    enqueue(item);
    announce(item);
}

fn take_back(item: *Item) void {
    {
        scheduling.acquire();
        defer scheduling.release();
        if (item.queued) unqueue(item) else item.gone = true;
        wake_sender(item.channel);
    }
    forget(item);
}

fn put_back(item: *Item) void {
    {
        scheduling.acquire();
        defer scheduling.release();
        if (!item.gone) {
            enqueue(item);
            announce(item);
        }
    }
    forget(item);
}

// One log entry fewer names it, and with none left, what was received is freed
fn forget(item: *Item) void {
    scheduling.acquire();
    item.entries -= 1;
    const done = item.entries == 0 and !item.queued;
    scheduling.release();
    if (done) release(item.block);
}

fn make_item(c: *Channel, what: What, size: usize) ?*Item {
    const from = if (what == .value) c.memory else heap_interface;
    var block: Block = .{ .allocator = from, .memory = undefined, .size = item_header + size, .alignment = 16 };
    block.memory = raw_alloc(block.allocator, block.size, block.alignment) orelse return null;
    if (checks and counted(block)) tally(&live_blocks, .up);
    const item: *Item = @ptrCast(@alignCast(block.memory));
    item.* = .{ .channel = c, .what = what, .block = block };
    return item;
}

fn add(item: *Item) void {
    const c = item.channel;
    const logged = !c.immediate and marks.items.len > 0;
    if (logged) log(.{ .sent = item });
    scheduling.acquire();
    defer scheduling.release();
    c.sent += 1;
    item.sequence = c.sent;
    item.entries = @intFromBool(logged);
    item.level = if (logged) here() else .{};
    enqueue(item);
    announce(item);
}

// A channel's memory comes from the allocator it was given, and it's freed with what's left in it
export fn quill_channel_open(memory: Interface, capacity: i64, immediate: bool) ?*Channel {
    const c = gpa.create(Channel) catch return null;
    c.* = .{ .memory = memory, .capacity = @intCast(@max(capacity, 1)), .immediate = immediate };
    {
        scheduling.acquire();
        defer scheduling.release();
        c.next = channels;
        if (channels) |first| first.previous = c;
        channels = c;
    }
    if (marks.items.len > 0) log(.{ .opened = c });
    return c;
}

export fn quill_channel_free(c: *Channel) void {
    if (marks.items.len == 0) return destroy(c);
    var i = entries.items.len;
    while (i > marks.items[marks.items.len - 1]) {
        i -= 1;
        if (entries.items[i] != .opened or entries.items[i].opened != c) continue;
        // Opened and freed within one call, so no undo can need it
        var items: std.ArrayList(*Item) = .empty;
        defer items.deinit(gpa);
        for (entries.items[i..]) |e| switch (e) {
            .sent, .received => |item| if (item.channel == c) items.append(gpa, item) catch out_of_memory(),
            else => {},
        };
        compact(i, Freed{ .channel = c });
        for (items.items) |item| forget(item);
        return destroy(c);
    }
    log(.{ .closed = c });
}

const Freed = struct {
    channel: *Channel,

    fn drops(f: Freed, _: usize, e: Entry) bool {
        return switch (e) {
            .sent, .received => |item| item.channel == f.channel,
            .opened => |c| c == f.channel,
            else => false,
        };
    }
};

fn destroy(c: *Channel) void {
    scheduling.acquire();
    if (c.previous) |x| x.next = c.next else channels = c.next;
    if (c.next) |x| x.previous = c.previous;
    scheduling.release();
    if (checks and c.waits.items.len != 0) @panic("a channel was freed while a call waits for it");
    for (c.piles.items) |p| {
        var it = p.first;
        while (it) |item| {
            it = item.next;
            release(item.block);
        }
    }
    c.piles.deinit(gpa);
    c.waits.deinit(gpa);
    gpa.destroy(c);
}

fn has_ended(c: *const Channel, log_of: *const Log, what: What) bool {
    for (c.piles.items) |p| if (p.has(what) > 0 and visible(p.level, log_of)) return true;
    return false;
}

fn room(c: *const Channel, log_of: *const Log) Answer {
    if (is_canceled(log_of)) return .canceled;
    if (has_ended(c, log_of, .end) or has_ended(c, log_of, .broken)) return .closed;
    if (log_of.verdict == .over or delivered(c, log_of) < c.capacity) return .ready;
    return .wait;
}

// Whether a call can send now, or has to wait
export fn quill_channel_room(c: *Channel) i32 {
    scheduling.acquire();
    defer scheduling.release();
    const answer = room(c, current);
    current.verdict = .none;
    // It was woken for room it won't use
    if (answer == .canceled) wake_sender(c);
    return @backingInt(answer);
}

// Room for `size` bytes to send
export fn quill_channel_item(c: *Channel, size: usize) ?[*]u8 {
    const item = make_item(c, .value, size) orelse return null;
    return item.block.memory + item_header;
}

export fn quill_channel_send(memory: [*]u8) void {
    add(@ptrCast(@alignCast(memory - item_header)));
}

export fn quill_channel_end(c: *Channel, broken: bool) void {
    add(make_item(c, if (broken) .broken else .end, 0) orelse out_of_memory());
}

// What's done to a stream stays done
export fn quill_stream_send(memory: [*]u8) void {
    quill_channel_send(memory);
}

export fn quill_stream_end(c: *Channel, broken: bool) void {
    quill_channel_end(c, broken);
}

fn oldest(c: *const Channel, log_of: *const Log) ?*Item {
    var found: ?*Item = null;
    for (c.piles.items) |p| {
        if (!visible(p.level, log_of)) continue;
        var it = p.first;
        while (it) |item| : (it = item.next) if (item.what == .value) {
            if (found == null or item.sequence < found.?.sequence) found = item;
            break;
        };
    }
    return found;
}

fn arrived(c: *const Channel, log_of: *const Log) Answer {
    if (is_canceled(log_of)) return .canceled;
    if (has_ended(c, log_of, .broken)) return .closed;
    if (oldest(c, log_of) != null) return .ready;
    if (has_ended(c, log_of, .end)) return .end;
    return if (log_of.verdict == .deadlock) .deadlock else .wait;
}

// The oldest item the call can see is now the thread's to copy out, through `quill_channel_taken`
fn take_oldest(c: *Channel) void {
    taken = oldest(c, current).?;
    unqueue(taken);
    taken.entries += 1;
    wake_sender(c);
}

export fn quill_channel_receive(c: *Channel) i32 {
    var answer: Answer = undefined;
    {
        scheduling.acquire();
        defer scheduling.release();
        answer = arrived(c, current);
        current.verdict = .none;
        if (answer == .ready) take_oldest(c);
        // It was woken for an item it won't take
        if (answer == .canceled) for (c.piles.items) |p| if (p.has(.value) > 0) wake_receiver(c, p.level);
    }
    if (answer == .ready and marks.items.len > 0) log(.{ .received = taken });
    return @backingInt(answer);
}

// Takes an item that's there, even after the channel's end
export fn quill_channel_left(c: *Channel) bool {
    {
        scheduling.acquire();
        defer scheduling.release();
        if (oldest(c, current) == null) return false;
        take_oldest(c);
    }
    if (marks.items.len > 0) log(.{ .received = taken });
    return true;
}

export fn quill_channel_taken() [*]u8 {
    return taken.block.memory + item_header;
}

// Once it's been copied out
export fn quill_channel_done() void {
    if (marks.items.len == 0) forget(taken);
}

// Whether the call must wait: not if what it's waiting for came since it asked
export fn quill_channel_wait(frame: Frame, _: *Runtime, c: *Channel, sends: bool) bool {
    scheduling.acquire();
    defer scheduling.release();
    const answer = if (sends) room(c, current) else arrived(c, current);
    if (answer != .wait) return false;
    c.waits.append(gpa, .{ .waiting = .{ .frame = frame, .log = current }, .sends = sends }) catch out_of_memory();
    let_go();
    return true;
}

// A call written before this one failed, so it would never have run: it fails the next time it waits, or
// now if it's waiting
export fn quill_cancel(link: *Link) void {
    scheduling.acquire();
    defer scheduling.release();
    cancel_task(link);
}

fn cancel_task(link: *Link) void {
    const own = link.own orelse return;
    own.canceled = true;
    var it = channels;
    while (it) |c| : (it = c.next) {
        var i: usize = 0;
        while (i < c.waits.items.len) {
            if (is_canceled(c.waits.items[i].waiting.log)) resume_wait(c, i, .none) else i += 1;
        }
    }
}

// A build: the calls added to it, what they share, and which go before which. `graph.zig` works out an
// order, and each call then runs as one started on its own does, as soon as what it waits for has
// succeeded. When one fails, those after it in the order are cancelled or never run, and those before it
// go on, so what a build says went wrong is the same however its nodes ran.
const Build = struct {
    nodes: std.ArrayList(*graph.Node) = .empty,
    resources: std.ArrayList(*graph.Resource) = .empty,
    relations: std.ArrayList(graph.Relation) = .empty,
    goals: std.ArrayList(graph.Goal) = .empty,
    files: std.ArrayList(*BuildFile) = .empty,
    flags: std.ArrayList(Flag) = .empty,
    packages: std.ArrayList(Package) = .empty,
    imports: std.ArrayList(Import) = .empty,
    options: std.ArrayList(Option) = .empty,
    given: std.ArrayList(Given) = .empty,
    misgiven: bool = false, // whether an option was given what it doesn't take
    // Whose `build` is running: where the dependency is, or nowhere for the project being built
    dir: []const u8 = "",
    depends: std.ArrayList(Depends) = .empty,
    missing: bool = false, // whether it asked for a dependency, or a package of one, that isn't there
    answer: struct { number: i64 = 0, text: graph.Text = .of("") } = .{},
    asked: bool,
    program: ?Digest = null, // of the program running this build, which all its functions are part of
    // Of the plan being run
    arena: std.heap.ArenaAllocator = .init(heap),
    order: []const *graph.Node = &.{},
    tasks: []Task = &.{},
    io: *Runtime = undefined,
    log: *Log = undefined,
    depth: usize = 0,
    waiter: Frame = undefined,
    running: usize = 0,
    limit: usize = 0, // where in the order the first node that failed is

    const Size = struct {
        build: *Build,
        nodes: usize,
        resources: usize,
        relations: usize,
        goals: usize,
        files: usize,
        flags: usize,
        packages: usize,
        imports: usize,
        options: usize,
    };

    // Before anything is added, so a call that fails leaves the build as it was
    fn grow(b: *Build) void {
        if (marks.items.len > 0) log(.{ .grew = .{
            .build = b,
            .nodes = b.nodes.items.len,
            .resources = b.resources.items.len,
            .relations = b.relations.items.len,
            .goals = b.goals.items.len,
            .files = b.files.items.len,
            .flags = b.flags.items.len,
            .packages = b.packages.items.len,
            .imports = b.imports.items.len,
            .options = b.options.items.len,
        } });
    }

    fn shrink(b: *Build, to: Size) void {
        while (b.nodes.items.len > to.nodes) {
            const n = b.nodes.pop().?;
            gpa.free(n.given);
            gpa.destroy(n);
        }
        while (b.resources.items.len > to.resources) {
            const r = b.resources.pop().?;
            gpa.free(r.value);
            gpa.free(r.memory);
            gpa.destroy(r);
        }
        while (b.goals.items.len > to.goals) gpa.free(b.goals.pop().?.name);
        while (b.files.items.len > to.files) {
            const f = b.files.pop().?;
            gpa.free(f.path);
            gpa.destroy(f);
        }
        while (b.options.items.len > to.options) {
            const o = b.options.pop().?;
            gpa.free(o.name);
            gpa.free(o.about);
        }
        while (b.flags.items.len > to.flags) gpa.free(b.flags.pop().?.text);
        while (b.packages.items.len > to.packages) gpa.free(b.packages.pop().?.text);
        b.imports.shrinkRetainingCapacity(to.imports);
        b.relations.shrinkRetainingCapacity(to.relations);
    }

    fn free(b: *Build) void {
        b.shrink(.{
            .build = b,
            .nodes = 0,
            .resources = 0,
            .relations = 0,
            .goals = 0,
            .files = 0,
            .flags = 0,
            .packages = 0,
            .imports = 0,
            .options = 0,
        });
        b.nodes.deinit(gpa);
        b.resources.deinit(gpa);
        b.relations.deinit(gpa);
        b.goals.deinit(gpa);
        b.files.deinit(gpa);
        b.flags.deinit(gpa);
        b.packages.deinit(gpa);
        b.imports.deinit(gpa);
        b.options.deinit(gpa);
        b.given.deinit(gpa);
        b.depends.deinit(gpa);
        b.arena.deinit();
        gpa.destroy(b);
    }
};

// What the compiler is run with for a program, or for those that import a package: `-lraylib`
const Flag = struct { target: i64, text: [:0]u8 };

// Files that can be imported by name, as the compiler is given them: `name=root`. `dir` is of the project
// whose build made it.
const Package = struct { text: [:0]u8, dir: []const u8 };

// What the project in `dir` calls the one in `on`
const Depends = struct { dir: []const u8, name: []const u8, on: []const u8 };

// A program or a package, and a package it can import
const Import = struct { into: i64, package: i64 };

// A target is the node that compiles a program, or a package: -1 is the first, -2 the second
fn package_at(b: *Build, target: i64) ?[:0]const u8 {
    if (target >= 0) return null;
    return b.packages.items[@intCast(-1 - target)].text;
}

fn check_target(b: *Build, target: i64) void {
    if (target >= 0 and target >= b.nodes.items.len) @panic("a build was told about a node of another");
    if (target < 0 and -1 - target >= b.packages.items.len) @panic("a build was told about a package of another");
}

// One that the project in `dir` has asked for
const Option = struct { dir: []const u8, name: []u8, about: []u8 };

// `-Dgui=true`, for the project in `dir`
const Given = struct { dir: []const u8, text: []const u8 };

const BuildFile = struct { path: []u8, written: bool = false };

const Task = struct {
    link: Link,
    build: *Build,
    node: *graph.Node,
    waits_for: usize,
    began: bool = false,
    frame: ?Frame = null,
    code: u16 = 0,
    out: []align(16) u8 = &.{},
    key: ?Digest = null, // what's in the cache for it, if anything can be
    wrote: std.ArrayList(usize) = .empty, // each of the build's files that it did

    // What the nodes this one comes after have done to `path`, which stays as it is while this runs
    fn latest_before(t: *const Task, path: []const u8) ?Staged {
        var i = t.node.position;
        while (i > 0) {
            i -= 1;
            const n = t.build.order[i];
            if (!n.reaches.isSet(t.node.index)) continue;
            if (latest_in(t.build.tasks[n.index].link.own.?, path)) |s| return s;
        }
        return null;
    }
};

const Start = *const fn (*Runtime, *Task, *u16, *Link) callconv(.c) Frame;

// `asked`: `quill build` runs this program, and says what to build
export fn quill_build_open(asked: bool) *Build {
    const b = gpa.create(Build) catch out_of_memory();
    b.* = .{ .asked = asked };
    if (asked and command_line.len == 0) read_command_line();
    var i: usize = first_option;
    while (asked) : (i += 1) b.given.append(gpa, .{ .dir = "", .text = argument(i) orelse break }) catch out_of_memory();
    if (marks.items.len > 0) log(.{ .began = b });
    return b;
}

export fn quill_build_free(b: *Build) void {
    if (marks.items.len > 0) log(.{ .dropped = b }) else b.free();
}

export fn quill_build_add(b: *Build, spec: *const graph.Spec, given: [*]const u8) usize {
    b.grow();
    const n = gpa.create(graph.Node) catch out_of_memory();
    const copy = gpa.alignedAlloc(u8, .@"16", spec.given) catch out_of_memory();
    @memcpy(copy, given[0..spec.given]);
    n.* = .{
        .spec = spec,
        .given = copy,
        .index = b.nodes.items.len,
        .dir = b.dir,
    };
    for (spec.uses.items()) |u| {
        const known = if (u.resource == 0) b.nodes.items.len else b.resources.items.len;
        if (n.target(u) >= known) @panic("a node was given one of another build");
    }
    b.nodes.append(gpa, n) catch out_of_memory();
    return n.index;
}

export fn quill_build_resource(b: *Build, value: [*]const u8, size: usize, name: [*:0]const u8, path: [*:0]const u8, line: usize) usize {
    b.grow();
    const r = gpa.create(graph.Resource) catch out_of_memory();
    r.* = .{
        .value = gpa.dupe(u8, value[0..size]) catch out_of_memory(),
        .memory = gpa.alignedAlloc(u8, .@"16", size) catch out_of_memory(),
        .name = std.mem.span(name),
        .path = std.mem.span(path),
        .line = line,
    };
    b.resources.append(gpa, r) catch out_of_memory();
    return b.resources.items.len - 1;
}

export fn quill_build_relate(b: *Build, kind: u8, x: usize, y: usize) void {
    if (x >= b.nodes.items.len or y >= b.nodes.items.len) @panic("a build was told about a node of another");
    b.grow();
    b.relations.append(gpa, .{ .kind = @fromBackingInt(@intCast(kind)), .x = x, .y = y }) catch out_of_memory();
}

export fn quill_build_goal(b: *Build, name: [*]const u8, len: usize, node: usize) void {
    if (node >= b.nodes.items.len) @panic("a build was told about a node of another");
    if (b.dir.len > 0) return; // `quill build` runs its own project's
    b.grow();
    b.goals.append(gpa, .{ .name = gpa.dupe(u8, name[0..len]) catch out_of_memory(), .node = node }) catch out_of_memory();
}

export fn quill_build_flag(b: *Build, target: i64, kind: u8, value: [*]const u8, len: usize) void {
    if (target == no_package) return;
    check_target(b, target);
    b.grow();
    const given = path_in(if (kind == 'l') "" else b.dir, value[0..len]);
    defer gpa.free(given);
    const text = std.fmt.allocPrintSentinel(gpa, "-{c}{s}", .{ kind, given }, 0) catch out_of_memory();
    b.flags.append(gpa, .{ .target = target, .text = text }) catch out_of_memory();
}

// The same one each time it's asked for
export fn quill_build_package(b: *Build, name: [*]const u8, len: usize, root: [*]const u8, root_len: usize) i64 {
    const path = path_in(b.dir, root[0..root_len]);
    defer gpa.free(path);
    const text = std.fmt.allocPrintSentinel(gpa, "{s}={s}", .{ name[0..len], path }, 0) catch out_of_memory();
    for (b.packages.items, 0..) |p, i| if (std.mem.eql(u8, p.text, text) and std.mem.eql(u8, p.dir, b.dir)) {
        gpa.free(text);
        return -1 - @as(i64, @intCast(i));
    };
    b.grow();
    b.packages.append(gpa, .{ .text = text, .dir = b.dir }) catch out_of_memory();
    return -@as(i64, @intCast(b.packages.items.len));
}

export fn quill_build_import(b: *Build, into: i64, package: i64) void {
    if (into == no_package or package == no_package) return;
    check_target(b, into);
    check_target(b, package);
    for (b.imports.items) |i| if (i.into == into and i.package == package) return;
    b.grow();
    b.imports.append(gpa, .{ .into = into, .package = package }) catch out_of_memory();
}

// What's said of the build from here on is what the project in `dir` says
export fn quill_build_project(b: *Build, dir: [*]const u8, len: usize) void {
    b.dir = dir[0..len];
    describing = b.dir;
}

// The project calls the one in `on` `name`, as its `build.qu.ill` says
export fn quill_build_depends(b: *Build, name: [*]const u8, len: usize, on: [*]const u8, on_len: usize) void {
    b.depends.append(gpa, .{ .dir = b.dir, .name = name[0..len], .on = on[0..on_len] }) catch out_of_memory();
}

// Where it is in `depends`, or -1 when it's not there
export fn quill_build_dependency(b: *Build, name: [*]const u8, len: usize) i64 {
    var known: std.ArrayList(u8) = .empty;
    defer known.deinit(gpa);
    for (b.depends.items, 0..) |d, i| {
        if (!std.mem.eql(u8, d.dir, b.dir)) continue;
        if (std.mem.eql(u8, d.name, name[0..len])) return @intCast(i);
        known.print(gpa, "{s}`{s}`", .{ if (known.items.len > 0) ", " else ": it has ", d.name }) catch out_of_memory();
    }
    const file = path_in(b.dir, "build.qu.ill");
    defer gpa.free(file);
    say("error: `{s}` has no dependency `{s}`{s}\n", .{ file, name[0..len], known.items });
    b.missing = true;
    return -1;
}

// The package that the dependency's build made with this name
export fn quill_build_dependency_package(b: *Build, dependency: i64, name: [*]const u8, len: usize) i64 {
    if (dependency < 0) return no_package;
    const d = b.depends.items[@intCast(dependency)];
    var known: std.ArrayList(u8) = .empty;
    defer known.deinit(gpa);
    for (b.packages.items, 0..) |p, i| {
        if (!std.mem.eql(u8, p.dir, d.on)) continue;
        const called = p.text[0..std.mem.findScalar(u8, p.text, '=').?];
        if (std.mem.eql(u8, called, name[0..len])) return -1 - @as(i64, @intCast(i));
        known.print(gpa, "{s}`{s}`", .{ if (known.items.len > 0) ", " else ": it has ", called }) catch out_of_memory();
    }
    say("error: the dependency `{s}` has no package `{s}`{s}\n", .{ d.name, name[0..len], known.items });
    b.missing = true;
    return no_package;
}

export fn quill_build_give(b: *Build, option: [*]const u8, len: usize) void {
    b.given.append(gpa, .{ .dir = b.dir, .text = option[0..len] }) catch out_of_memory();
}

// `path` as a project in `dir` means it
fn path_in(dir: []const u8, path: []const u8) [:0]u8 {
    const inside = dir.len > 0 and !std.mem.startsWith(u8, path, "/");
    return if (inside)
        std.fmt.allocPrintSentinel(gpa, "{s}/{s}", .{ dir, path }, 0) catch out_of_memory()
    else
        gpa.dupeSentinel(u8, path, 0) catch out_of_memory();
}

// Adds what the compiler is told for a program, about itself and each package it can reach. `made` holds
// what has to be freed after.
fn target_flags(b: *Build, program: i64, args: *std.ArrayList([:0]const u8), made: *std.ArrayList([:0]u8)) void {
    var reached: std.ArrayList(i64) = .empty;
    defer reached.deinit(gpa);
    reached.append(gpa, program) catch out_of_memory();
    var at: usize = 0;
    while (at < reached.items.len) : (at += 1) {
        const target = reached.items[at];
        for (b.flags.items) |f| if (f.target == target) args.append(gpa, f.text) catch out_of_memory();
        for (b.imports.items) |i| {
            if (i.into != target) continue;
            const given = package_at(b, i.package).?;
            const text = if (package_at(b, target)) |into| text: {
                const name = into[0..std.mem.findScalar(u8, into, '=').?];
                const text = std.fmt.allocPrintSentinel(gpa, "{s}:{s}", .{ name, given }, 0) catch out_of_memory();
                made.append(gpa, text) catch out_of_memory();
                break :text text;
            } else given;
            args.appendSlice(gpa, &.{ "--package", text }) catch out_of_memory();
            if (std.mem.findScalar(i64, reached.items, i.package) == null) reached.append(gpa, i.package) catch out_of_memory();
        }
    }
}

export fn quill_build_file(b: *Build, path: [*]const u8, len: usize) usize {
    b.grow();
    const from = path_in(b.dir, path[0..len]);
    defer gpa.free(from);
    return add_file(b, from, false);
}

fn add_file(b: *Build, path: []const u8, written: bool) usize {
    const f = gpa.create(BuildFile) catch out_of_memory();
    f.* = .{ .path = gpa.dupe(u8, path) catch out_of_memory(), .written = written };
    b.files.append(gpa, f) catch out_of_memory();
    return b.files.items.len - 1;
}

fn say(comptime fmt: []const u8, args: anytype) void {
    const text = std.fmt.allocPrint(gpa, fmt, args) catch out_of_memory();
    defer gpa.free(text);
    _ = write_all(std.posix.STDERR_FILENO, text);
}

// Works out what runs for `goal`, or says why nothing can
export fn quill_build_plan(b: *Build, goal: [*]const u8, len: usize) bool {
    return plan(b, goal[0..len]);
}

export fn quill_build_plan_asked(b: *Build) bool {
    return options_fit(b) and plan(b, argument(1) orelse "");
}

// `quill build` runs its program with the goal, the compiler's own path, the mode to compile in, and the
// options it was given. They stay in memory, since the text of an option is static.
var command_line: []const u8 = "";

fn read_command_line() void {
    const rc = linux.openat(linux.AT.FDCWD, "/proc/self/cmdline", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (failure(rc) != 0) return;
    defer _ = linux.close(@intCast(rc));
    var read: std.ArrayList(u8) = .empty;
    while (true) {
        read.ensureUnusedCapacity(gpa, 4096) catch out_of_memory();
        const got = linux.read(@intCast(rc), read.unusedCapacitySlice().ptr, 4096);
        if (failure(got) != 0 or got == 0) break;
        read.items.len += got;
    }
    command_line = read.items;
}

fn argument(n: usize) ?[:0]const u8 {
    var at: usize = 0;
    for (0..n + 1) |i| {
        const end = std.mem.indexOfScalarPos(u8, command_line, at, 0) orelse return null;
        if (i == n) return command_line[at..end :0];
        at = end + 1;
    }
    unreachable;
}

const first_option = 4;

// Asks for an option: whether it was given, and is what's asked for. It's kept in `b.answer`.
export fn quill_build_option(b: *Build, kind: u8, name: [*]const u8, len: usize, about: [*]const u8, about_len: usize) bool {
    b.grow();
    const o: Option = .{
        .dir = b.dir,
        .name = gpa.dupe(u8, name[0..len]) catch out_of_memory(),
        .about = gpa.dupe(u8, about[0..about_len]) catch out_of_memory(),
    };
    b.options.append(gpa, o) catch out_of_memory();
    var value: ?[]const u8 = null;
    for (b.given.items) |g| if (std.mem.eql(u8, g.dir, b.dir) and std.mem.eql(u8, option_name(g.text), o.name)) {
        value = g.text["-D".len + len ..];
    };
    const given = value orelse return false;
    const text = if (given.len > 0) given[1..] else "";
    const wrong: ?[]const u8 = switch (kind) {
        0 => if (given.len == 0 or std.mem.eql(u8, text, "true")) blk: {
            b.answer.number = 1;
            break :blk null;
        } else if (std.mem.eql(u8, text, "false")) blk: {
            b.answer.number = 0;
            break :blk null;
        } else "takes `true` or `false`",
        1 => if (std.fmt.parseInt(i64, text, 0)) |n| blk: {
            b.answer.number = n;
            break :blk null;
        } else |_| "takes a number",
        else => if (given.len > 0) blk: {
            b.answer.text = .of(text);
            break :blk null;
        } else "takes some text",
    };
    // Said at once, since a build that's told the wrong thing may fail for it
    if (wrong) |w| {
        b.misgiven = true;
        say("error: the option `{s}`", .{o.name});
        if (b.dir.len > 0) say(" of `{s}`", .{b.dir});
        if (b.dir.len == 0 and text.len == 0) {
            say(" {s}: write `-D{s}=...`\n", .{ w, o.name });
        } else say(" {s}, but it's given `{s}`\n", .{ w, text });
    }
    return wrong == null;
}

export fn quill_build_option_number(b: *Build) i64 {
    return b.answer.number;
}

export fn quill_build_option_text(b: *Build) graph.Text {
    return b.answer.text;
}

// The `gui` of `-Dgui=true`
fn option_name(given: []const u8) []const u8 {
    return given["-D".len .. std.mem.indexOfScalar(u8, given, '=') orelse given.len];
}

// Whether every option that was given is one that's asked for, and takes what it's given
fn options_fit(b: *Build) bool {
    var fit = !b.misgiven;
    for (b.given.items) |g| {
        var others = false;
        const known = for (b.options.items) |o| {
            if (!std.mem.eql(u8, o.dir, g.dir)) continue;
            if (std.mem.eql(u8, o.name, option_name(g.text))) break true;
            others = true;
        } else false;
        if (known) continue;
        fit = false;
        if (g.dir.len > 0) say("error: `{s}`", .{g.dir}) else say("error: the build", .{});
        say(" has no option `{s}`{s}\n", .{ option_name(g.text), if (others) ". It has:" else "" });
        for (b.options.items) |o| {
            if (std.mem.eql(u8, o.dir, g.dir)) say("  -D{s}  {s}\n", .{ o.name, o.about });
        }
    }
    return fit;
}

fn plan(b: *Build, goal: []const u8) bool {
    if (b.missing) return false;
    _ = b.arena.reset(.free_all);
    b.order = &.{};
    var p: graph.Plan = .{
        .arena = b.arena.allocator(),
        .nodes = b.nodes.items,
        .resources = b.resources.items,
        .relations = b.relations.items,
        .goals = b.goals.items,
    };
    p.make(goal) catch out_of_memory();
    for (p.problems.items) |problem| say("error: {s}\n", .{problem});
    if (p.problems.items.len > 0) return false;
    b.order = p.order.items;
    return true;
}

// Runs what was planned. Whether the call must wait for it.
export fn quill_build_run(frame: Frame, io: *Runtime, b: *Build) bool {
    b.tasks = gpa.alloc(Task, b.nodes.items.len) catch out_of_memory();
    for (b.tasks, b.nodes.items) |*t, n| t.* = .{
        .link = .{ .waiter = null, .waiter_log = current, .own = null, .state = in_build },
        .build = b,
        .node = n,
        .waits_for = n.before,
    };
    for (b.order) |n| b.tasks[n.index].out = gpa.alignedAlloc(u8, .@"16", n.spec.size) catch out_of_memory();
    for (b.files.items) |f| f.written = false;
    for (b.resources.items) |r| @memcpy(r.memory, r.value);
    b.io = io;
    b.log = current;
    b.depth = marks.items.len;
    b.waiter = frame;
    b.limit = b.order.len;
    if (b.asked and b.program == null) b.program = digest_of("/proc/self/exe");
    current.shared = if (current.children == 0) b.depth else @max(current.shared, b.depth);
    if (io.kind == .blocking) {
        for (b.order) |n| if (n.position < b.limit) begin_node(&b.tasks[n.index]);
        return false;
    }
    // One more than there are, until all that can begin have
    b.running = 1;
    let_go();
    if (!begin_nodes(b)) return true;
    switch_to(b.log);
    return false;
}

// Begins what has nothing left to wait for, in place of what has just ended. Whether everything has.
fn begin_nodes(b: *Build) bool {
    var able: std.ArrayList(*Task) = .empty;
    defer able.deinit(gpa);
    scheduling.acquire();
    for (b.order[0..b.limit]) |n| {
        const t = &b.tasks[n.index];
        if (t.began or t.waits_for > 0) continue;
        t.began = true;
        able.append(gpa, t) catch out_of_memory();
    }
    b.running += able.items.len;
    scheduling.release();
    for (able.items) |t| begin_node(t);
    scheduling.acquire();
    defer scheduling.release();
    b.running -= 1;
    return b.running == 0;
}

fn begin_node(t: *Task) void {
    const b = t.build;
    const own = gpa.create(Log) catch out_of_memory();
    own.* = .{ .parent = b.log, .depth = b.depth, .task = t };
    {
        scheduling.acquire();
        defer scheduling.release();
        b.log.children += 1;
        t.began = true;
        t.link.own = own;
        // One before it failed since it was chosen
        own.canceled = t.node.position >= b.limit;
    }
    const was = current;
    switch_to(own);
    _ = quill_begin();
    if (checks) tally(&started, .up);
    const start: Start = @ptrCast(t.node.spec.start.?);
    _ = start(b.io, t, &t.code, &t.link);
    switch_to(was);
}

// What it did is in its own log, which nodes after it only read
fn node_ended(t: *Task) void {
    const b = t.build;
    scheduling.acquire();
    if (t.code == 0) {
        for (t.node.after.items) |n| b.tasks[n.index].waits_for -= 1;
    } else {
        b.limit = @min(b.limit, t.node.position);
        for (b.order[t.node.position + 1 ..]) |n| cancel_task(&b.tasks[n.index].link);
    }
    scheduling.release();
    if (b.io.kind == .blocking) return;
    if (begin_nodes(b)) make_ready(.{ .frame = b.waiter, .log = b.log });
}

// Takes what each node did as the caller's, which undoes it all if one failed. Whether none did.
export fn quill_build_end(b: *Build) bool {
    const failed = b.limit < b.order.len;
    for (b.order) |n| {
        const t = &b.tasks[n.index];
        if (!t.began) continue;
        destroy_frame.?(t.frame.?);
        if (t.code == 0) quill_join(&t.link) else quill_discard(&t.link);
    }
    if (failed) {
        const n = b.order[b.limit];
        const names = n.spec.errors.?.items();
        say("error: {f} failed: {s}\n", .{ n, names[b.tasks[n.index].code - 1].items() });
    }
    for (b.tasks) |*t| {
        gpa.free(t.out);
        t.wrote.deinit(gpa);
    }
    gpa.free(b.tasks);
    b.tasks = &.{};
    return !failed;
}

// For the code that calls a node's function: what it was given, and where it puts what it returns
export fn quill_task_given(t: *Task) [*]const u8 {
    return t.node.given.ptr;
}

export fn quill_task_out(t: *Task) [*]u8 {
    return t.out.ptr;
}

export fn quill_task_io(t: *Task) *Runtime {
    return t.build.io;
}

export fn quill_task_result(t: *Task, node: usize) [*]const u8 {
    return t.build.tasks[node].out.ptr;
}

export fn quill_task_resource(t: *Task, resource: usize) [*]u8 {
    return t.build.resources.items[resource].memory.ptr;
}

fn file_at(t: *Task, file: usize) []const u8 {
    scheduling.acquire();
    defer scheduling.release();
    if (file >= t.build.files.items.len) @panic("a node was given a file of another build");
    return t.build.files.items[file].path;
}

export fn quill_task_file_size(t: *Task, file: usize) i64 {
    const path = file_at(t, file);
    return quill_fs_size(path.ptr, path.len);
}

export fn quill_task_file_read(t: *Task, file: usize, into: [*]u8, count: usize) i64 {
    const path = file_at(t, file);
    return quill_fs_read(path.ptr, path.len, into, count);
}

const build_dir = "quill-out/";

// Writes what a node made under `quill-out`. The file, or minus the errno.
export fn quill_task_file_write(t: *Task, name: [*]const u8, len: usize, bytes: [*]const u8, count: usize) i64 {
    const file = claim_file(t, name[0..len]);
    if (file < 0) return file;
    const path = file_at(t, @intCast(file));
    const code = quill_fs_write(path.ptr, path.len, bytes, count, false);
    return if (code != 0) -code else file;
}

// The cache: what a node returned, and the files it wrote, by all it was given. A function whose only
// effect is on the build's files does the same each time it's given the same: it can only read files it's
// given. What's kept stays when the build fails, and is never removed.
const Digest = [32]u8; // in hex
const Hash = std.crypto.auth.siphash.SipHash128(1, 3);

fn digest(h: *Hash) Digest {
    return std.fmt.bytesToHex(h.finalResult(), .lower);
}

// Whether `fd` is a file, and all of it could be read
fn hash_file(h: *Hash, fd: i32) bool {
    if (fd < 0) return false;
    defer _ = linux.close(fd);
    var size: usize = 0;
    var buffer: [16384]u8 = undefined;
    while (true) {
        const got = linux.read(fd, &buffer, buffer.len);
        if (failure(got) != 0) return false;
        if (got == 0) break;
        h.update(buffer[0..got]);
        size += got;
    }
    h.update(std.mem.asBytes(&size));
    return true;
}

fn digest_of(path: []const u8) ?Digest {
    var h: Hash = .init(&@splat(0));
    return if (hash_file(&h, open_view(path))) digest(&h) else null;
}

// Whether all of a value could be read
fn hash_pieces(h: *Hash, t: *Task, value: [*]const u8, pieces: []const graph.Piece) bool {
    for (pieces) |p| switch (p.kind) {
        graph.Piece.plain => h.update(value[p.at..][0..p.size]),
        graph.Piece.text => {
            const text: *align(1) const graph.Text = @ptrCast(value + p.at);
            h.update(std.mem.asBytes(&text.len));
            h.update(text.ptr[0 .. text.len * p.size]);
        },
        graph.Piece.file => if (!hash_file(h, open_view(file_at(t, number_at(value + p.at))))) return false,
        else => {
            const from = &t.build.tasks[number_at(value + p.at)];
            if (from.node.spec.known == 0) return false;
            if (!hash_pieces(h, t, from.out.ptr, from.node.spec.gives.items())) return false;
        },
    };
    return true;
}

fn number_at(p: [*]const u8) usize {
    return std.mem.readInt(usize, p[0..@sizeOf(usize)], .native);
}

fn cache_path(kind: []const u8, name: *const Digest) [:0]u8 {
    return std.fmt.allocPrintSentinel(gpa, ".quill-cache/{s}/{s}", .{ kind, name }, 0) catch out_of_memory();
}

fn read_whole(path: []const u8) ?[]u8 {
    const size = quill_fs_size(path.ptr, path.len);
    if (size < 0) return null;
    const bytes = gpa.alloc(u8, @intCast(size)) catch out_of_memory();
    if (quill_fs_read(path.ptr, path.len, bytes.ptr, bytes.len) == size) return bytes;
    gpa.free(bytes);
    return null;
}

// Nothing is kept if this fails, and nothing undoes it
fn write_kept(kind: []const u8, name: *const Digest, bytes: []const u8) bool {
    const path = cache_path(kind, name);
    defer gpa.free(path);
    for ([_][:0]const u8{ ".quill-cache", if (kind[0] == 'n') ".quill-cache/nodes" else ".quill-cache/files" }) |dir| {
        _ = linux.mkdirat(linux.AT.FDCWD, dir, 0o755);
    }
    const temp = temp_beside(path);
    defer gpa.free(temp);
    const rc = linux.openat(
        linux.AT.FDCWD,
        temp,
        .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true },
        0o644,
    );
    if (failure(rc) != 0) return false;
    const wrong = write_all(@intCast(rc), bytes);
    _ = linux.close(@intCast(rc));
    if (wrong == null and failure(linux.renameat(linux.AT.FDCWD, temp, linux.AT.FDCWD, path)) == 0) return true;
    _ = linux.unlinkat(linux.AT.FDCWD, temp, 0);
    return false;
}

// Puts back what the node did when it was last given this, if that's kept. Whether it was.
export fn quill_task_restore(t: *Task) bool {
    const spec = t.node.spec;
    const program = t.build.program orelse return false;
    if (spec.cached == 0) return false;
    var h: Hash = .init(&@splat(0));
    h.update(&program);
    h.update(spec.function.items());
    if (!hash_pieces(&h, t, t.node.given.ptr, spec.takes.items())) return false;
    t.key = digest(&h);
    const path = cache_path("nodes", &t.key.?);
    defer gpa.free(path);
    const kept = read_whole(path) orelse return false;
    defer gpa.free(kept);
    if (put_kept(t, kept)) return true;
    scheduling.acquire();
    defer scheduling.release();
    for (t.wrote.items) |f| t.build.files.items[f].written = false;
    t.wrote.clearRetainingCapacity();
    return false;
}

// `kept` is what it returned, with its files numbered as it wrote them, then the digest and name of each
fn put_kept(t: *Task, kept: []const u8) bool {
    if (kept.len < t.out.len) return false;
    var lines = std.mem.tokenizeScalar(u8, kept[t.out.len..], '\n');
    while (lines.next()) |line| {
        const content = cache_path("files", line[0..@sizeOf(Digest)]);
        defer gpa.free(content);
        const bytes = read_whole(content) orelse return false;
        defer gpa.free(bytes);
        const file = claim_file(t, line[@sizeOf(Digest) + 1 ..]);
        if (file < 0) return false;
        const path = file_at(t, @intCast(file));
        if (read_whole(path)) |there| {
            defer gpa.free(there);
            if (std.mem.eql(u8, there, bytes)) continue;
        }
        if (quill_fs_write(path.ptr, path.len, bytes.ptr, bytes.len, false) != 0) return false;
    }
    @memcpy(t.out, kept[0..t.out.len]);
    for (t.node.spec.gives.items()) |p| if (p.kind == graph.Piece.file) {
        const at = t.out[p.at..][0..@sizeOf(usize)];
        std.mem.writeInt(usize, at, t.wrote.items[number_at(at)], .native);
    };
    return true;
}

export fn quill_task_keep(t: *Task) void {
    const key = t.key orelse return;
    var kept: std.ArrayList(u8) = .empty;
    defer kept.deinit(gpa);
    kept.appendSlice(gpa, t.out) catch out_of_memory();
    for (t.node.spec.gives.items()) |p| if (p.kind == graph.Piece.file) {
        const at = kept.items[p.at..][0..@sizeOf(usize)];
        // One it was given can be another file next time
        const n = std.mem.indexOfScalar(usize, t.wrote.items, number_at(at)) orelse return;
        std.mem.writeInt(usize, at, n, .native);
    };
    const root = path_of(build_dir, build_dir.len);
    defer gpa.free(root);
    for (t.wrote.items) |f| {
        const path = file_at(t, f);
        if (std.mem.indexOfScalar(u8, path, '\n') != null) return;
        const bytes = read_whole(path) orelse return;
        defer gpa.free(bytes);
        var h: Hash = .init(&@splat(0));
        h.update(bytes);
        const name = digest(&h);
        if (!write_kept("files", &name, bytes)) return;
        kept.print(gpa, "{s} {s}\n", .{ &name, path[root.len + 1 ..] }) catch out_of_memory();
    }
    _ = write_kept("nodes", &key, kept.items);
}

const compile_failed: i64 = -10000; // which is no errno

// Has the compiler build `root` as `quill-out/bin/name`, unless what's kept was made from the same files.
// The file, or minus the errno.
export fn quill_task_compile(t: *Task, name: [*]const u8, len: usize, root: [*]const u8, root_len: usize) i64 {
    t.key = null; // it reads files the node isn't given
    const under = std.mem.concat(gpa, u8, &.{ "bin/", name[0..len] }) catch out_of_memory();
    defer gpa.free(under);
    const file = claim_file(t, under);
    if (file < 0) return file;
    const path = gpa.dupeSentinel(u8, file_at(t, @intCast(file)), 0) catch out_of_memory();
    const staged: Staged = .{ .path = path, .temp = temp_beside(path) };
    const from = path_in(t.node.dir, root[0..root_len]);
    defer gpa.free(from);
    const inputs = temp_beside(path);
    defer gpa.free(inputs);
    defer _ = linux.unlinkat(linux.AT.FDCWD, inputs, 0);
    var args: std.ArrayList([:0]const u8) = .empty;
    defer args.deinit(gpa);
    args.appendSlice(gpa, &.{
        (if (t.build.asked) argument(2) else null) orelse "quill",
        "build",
        from,
        "--mode",
        (if (t.build.asked) argument(3) else null) orelse "debug",
    }) catch out_of_memory();
    var made: std.ArrayList([:0]u8) = .empty;
    defer {
        for (made.items) |text| gpa.free(text);
        made.deinit(gpa);
    }
    target_flags(t.build, @intCast(t.node.index), &args, &made);
    const how = if (t.build.program != null) compiled_how(args.items) else null;
    if (how) |h| if (kept_program(&h)) |bytes| {
        defer gpa.free(bytes);
        const code = write_program(staged.temp.?, bytes);
        if (code != 0) {
            staged.discard();
            return -code;
        }
        stage(staged);
        log(.{ .staged = staged });
        return file;
    };
    args.appendSlice(gpa, &.{ "-o", staged.temp.?, "--inputs", inputs }) catch out_of_memory();
    const began = realtime();
    const code = run_program(args.items);
    if (code != 0) {
        staged.discard();
        return if (code > 0) compile_failed else code;
    }
    if (how) |h| keep_program(&h, inputs, staged.temp.?, began);
    stage(staged);
    log(.{ .staged = staged });
    return file;
}

// A program is kept in two steps. How it's compiled gives the files it was made from last time, and those
// with what's in them now give the program.
fn compiled_how(args: []const [:0]const u8) ?Digest {
    var h: Hash = .init(&@splat(0));
    // The compiler is large, so when it was last changed stands for what's in it
    var info: linux.Statx = undefined;
    if (failure(linux.statx(linux.AT.FDCWD, args[0], 0, .{ .SIZE = true, .MTIME = true }, &info)) != 0) return null;
    h.update(std.mem.asBytes(&[_]i64{ @intCast(info.size), info.mtime.sec, info.mtime.nsec }));
    for (args) |a| h.update(a[0 .. a.len + 1]);
    return digest(&h);
}

fn compiled_from(how: *const Digest, inputs: []const u8) ?Digest {
    var h: Hash = .init(&@splat(0));
    h.update(how);
    h.update(inputs);
    var paths = std.mem.tokenizeScalar(u8, inputs, '\n');
    while (paths.next()) |path| {
        const whole = path_of(path.ptr, path.len);
        defer gpa.free(whole);
        // As the compiler sees it, without what the build hasn't changed yet
        const rc = linux.openat(linux.AT.FDCWD, whole, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        const missing = failure(rc) == @backingInt(linux.E.NOENT);
        h.update(&.{@intFromBool(missing)});
        if (!missing and (failure(rc) != 0 or !hash_file(&h, @intCast(rc)))) return null;
    }
    return digest(&h);
}

fn kept_program(how: *const Digest) ?[]u8 {
    const list = cache_path("nodes", how);
    defer gpa.free(list);
    const inputs = read_whole(list) orelse return null;
    defer gpa.free(inputs);
    const key = compiled_from(how, inputs) orelse return null;
    const program = cache_path("files", &key);
    defer gpa.free(program);
    return read_whole(program);
}

fn keep_program(how: *const Digest, list: []const u8, program: []const u8, began: i64) void {
    const inputs = read_whole(list) orelse return;
    defer gpa.free(inputs);
    const key = compiled_from(how, inputs) orelse return;
    // One changed since may not be what the compiler read
    var paths = std.mem.tokenizeScalar(u8, inputs, '\n');
    while (paths.next()) |path| if (changed_since(path, began)) return;
    const bytes = read_whole(program) orelse return;
    defer gpa.free(bytes);
    if (write_kept("files", &key, bytes)) _ = write_kept("nodes", how, inputs);
}

fn realtime() i64 {
    var t: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &t);
    return t.sec * std.time.ns_per_s + t.nsec;
}

// Files are dated by a clock that's a few milliseconds behind
fn changed_since(path: []const u8, time: i64) bool {
    const whole = path_of(path.ptr, path.len);
    defer gpa.free(whole);
    var info: linux.Statx = undefined;
    const code = failure(linux.statx(linux.AT.FDCWD, whole, 0, .{ .MTIME = true }, &info));
    if (code != 0) return code != @backingInt(linux.E.NOENT);
    return info.mtime.sec * std.time.ns_per_s + info.mtime.nsec >= time - 20 * std.time.ns_per_ms;
}

// The errno, or 0
fn write_program(path: [:0]const u8, bytes: []const u8) i32 {
    const rc = linux.openat(linux.AT.FDCWD, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true }, 0o755);
    if (failure(rc) != 0) return failure(rc);
    defer _ = linux.close(@intCast(rc));
    return write_all(@intCast(rc), bytes) orelse 0;
}

extern fn posix_spawnp(pid: *c_int, file: [*:0]const u8, actions: ?*const anyopaque, attributes: ?*const anyopaque, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) c_int;
extern var environ: [*:null]const ?[*:0]const u8;

// Its exit code, or minus the errno of not running it
fn run_program(args: []const [:0]const u8) i64 {
    const argv = gpa.allocSentinel(?[*:0]const u8, args.len, null) catch out_of_memory();
    defer gpa.free(argv);
    for (args, argv) |a, *to| to.* = a.ptr;
    var pid: c_int = undefined;
    const code = posix_spawnp(&pid, args[0].ptr, null, null, argv.ptr, environ);
    if (code != 0) return -code;
    var status: i32 = undefined;
    while (true) {
        const waited = failure(linux.waitpid(pid, &status, 0));
        if (waited == 0) break;
        if (waited != @backingInt(linux.E.INTR)) return -waited;
    }
    const ended_as: u32 = @bitCast(status);
    return if (linux.W.IFEXITED(ended_as)) linux.W.EXITSTATUS(ended_as) else 1;
}

// `quill-out/name`, with its directories made, for a node that's about to write it: each file is one
// node's. The file, or minus the errno.
fn claim_file(t: *Task, name: []const u8) i64 {
    const root = path_of(build_dir, build_dir.len);
    defer gpa.free(root);
    const given = std.mem.concat(gpa, u8, &.{ root, "/", name }) catch out_of_memory();
    defer gpa.free(given);
    const path = path_of(given.ptr, given.len);
    defer gpa.free(path);
    if (path.len <= root.len + 1 or !std.mem.startsWith(u8, path, root) or path[root.len] != '/') {
        return -@as(i64, @backingInt(linux.E.ACCES));
    }
    const file = blk: {
        scheduling.acquire();
        defer scheduling.release();
        for (t.build.files.items) |f| {
            if (f.written and std.mem.eql(u8, f.path, path)) return -@as(i64, @backingInt(linux.E.EXIST));
        }
        const added = add_file(t.build, path, true);
        t.wrote.append(gpa, added) catch out_of_memory();
        break :blk added;
    };
    var i = root.len;
    while (i < path.len) : (i += 1) if (path[i] == '/') {
        const parent = gpa.dupeSentinel(u8, path[0..i], 0) catch out_of_memory();
        const code = failure(linux.mkdirat(linux.AT.FDCWD, parent, 0o755));
        if (code == 0) log(.{ .made = parent }) else gpa.free(parent);
        if (code != 0 and code != @backingInt(linux.E.EXIST)) return -code;
    };
    return @intCast(file);
}

export fn quill_stuck() noreturn {
    @panic("`main` is waiting for something that can't happen");
}

fn now() u64 {
    var t: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &t);
    return @as(u64, @intCast(t.sec)) * std.time.ns_per_s + @as(u64, @intCast(t.nsec));
}

fn sleep_for(ns: u64) void {
    var t: linux.timespec = .{ .sec = @intCast(ns / std.time.ns_per_s), .nsec = @intCast(ns % std.time.ns_per_s) };
    while (true) {
        const rc = linux.nanosleep(&t, &t);
        if (linux.errno(rc) != .INTR) return;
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

test "what a call writes to memory it created isn't saved, but what an inner call does is" {
    const c = wrap(&std.heap.c_allocator);
    const outer = quill_begin();
    const x: *i64 = @ptrCast(@alignCast(quill_create(&c, 8, 8).?));
    save(x);
    x.* = 1;
    try testing.expectEqual(1, entries.items.len);
    const inner = quill_begin();
    save(x);
    x.* = 2;
    try testing.expectEqual(2, entries.items.len);
    quill_undo(inner);
    try testing.expectEqual(1, x.*);
    quill_undo(outer);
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

fn read_back(path: []const u8, into: []u8) []u8 {
    const n = quill_fs_read(path.ptr, path.len, into.ptr, into.len);
    return if (n < 0) into[0..0] else into[0..@intCast(n)];
}

test "whichever of a call ending and its caller waiting comes second says whether the caller waits" {
    var a: Link = undefined;
    quill_link(&a);
    quill_finished(&a);
    try testing.expect(!quill_wait(&a, @ptrFromInt(0x10)));
    var b: Link = undefined;
    quill_link(&b);
    try testing.expect(quill_wait(&b, @ptrFromInt(0x20)));
    quill_finished(&b);
    try testing.expect(quill_io_sleep(@ptrFromInt(0x30), quill_io_default(), 1));
    try testing.expect(!quill_io_sleep(@ptrFromInt(0x40), quill_io_blocking(), 1));
    var c: Link = undefined;
    quill_link(&c);
    try testing.expectEqual(0x20, @intFromPtr(next(&c).?.frame));
    try testing.expectEqual(0x30, @intFromPtr(next(&c).?.frame));
    quill_finished(&c);
    try testing.expect(next(&c) == null);
    switch_to(&main_log);
    try expect_closed();
}

test "a call started alongside others joins its caller's transaction, or is undone on its own" {
    var x: i64 = 1;
    var y: i64 = 1;
    const mark = quill_begin();
    var a: Link = undefined;
    quill_start_task(&a);
    save(&x);
    x = 2;
    var b: Link = undefined;
    quill_back(&a);
    quill_start_task(&b);
    save(&y);
    y = 2;
    quill_back(&b);
    try testing.expectEqual(mark, entries.items.len);
    quill_discard(&b);
    try testing.expectEqual(1, y);
    quill_join(&a);
    try testing.expectEqual(2, x);
    quill_undo(mark);
    try testing.expectEqual(1, x);
    try expect_closed();
}

test "a call started alongside others leaves nothing its caller saved already" {
    var x: i64 = 1;
    const mark = quill_begin();
    save(&x);
    x = 2;
    var a: Link = undefined;
    quill_start_task(&a);
    save(&x);
    x = 3;
    quill_back(&a);
    quill_join(&a);
    try testing.expectEqual(1, entries.items.len);
    quill_undo(mark);
    try testing.expectEqual(1, x);
    try expect_closed();
}

const Ender = struct {
    var link: Link = undefined;
    var round: u32 = 0;
    var seen: u32 = 0;
    const rounds = 2_000;

    // Ends each round's call at a slightly different moment, and says so when `main`'s thread misses it
    fn run(_: ?*anyopaque) callconv(.c) ?*anyopaque {
        for (1..rounds + 1) |r| {
            while (@atomicLoad(u32, &round, .acquire) != r) std.atomic.spinLoopHint();
            for (0..r) |_| std.atomic.spinLoopHint();
            quill_finished(&link);
            const until = now() + 5 * std.time.ns_per_s;
            while (@atomicLoad(u32, &seen, .acquire) != r) {
                if (now() > until) @panic("`main` ended, and its thread still sleeps");
            }
        }
        return null;
    }
};

// Looking through the timers takes a while, so most rounds end during it
test "the thread running `main` always notices that it ended" {
    const far: Timer = .{ .at = std.math.maxInt(u64), .waiting = .{ .frame = @ptrFromInt(0x10), .log = &scratch } };
    try timers.appendNTimes(gpa, far, 5_000);
    defer timers.clearRetainingCapacity();
    var thread: usize = undefined;
    try testing.expectEqual(0, pthread_create(&thread, null, Ender.run, null));
    for (1..Ender.rounds + 1) |r| {
        quill_link(&Ender.link);
        main_link = &Ender.link;
        @atomicStore(u32, &Ender.round, @intCast(r), .release);
        quill_run(&Ender.link);
        @atomicStore(u32, &Ender.seen, @intCast(r), .release);
    }
    try expect_closed();
}

test "a file changed in a call that fails is as it was, and the call saw its own change" {
    const path = "/tmp/quill-runtime-staged-a";
    _ = linux.unlinkat(linux.AT.FDCWD, path, 0);
    try testing.expectEqual(0, quill_fs_write(path, path.len, "old", 3, false));
    const mark = quill_begin();
    try testing.expectEqual(0, quill_fs_write(path, path.len, "new", 3, false));
    try testing.expectEqual(0, quill_fs_write(path, path.len, "er", 2, true));
    var buffer: [16]u8 = undefined;
    try testing.expectEqualStrings("newer", read_back(path, &buffer));
    try testing.expectEqual(0, quill_fs_remove(path, path.len));
    try testing.expect(!quill_fs_exists(path, path.len));
    quill_undo(mark);
    try testing.expectEqualStrings("old", read_back(path, &buffer));
    try expect_closed();
    _ = linux.unlinkat(linux.AT.FDCWD, path, 0);
}

test "a file changed in calls that succeed changes once the outermost one ends" {
    const path = "/tmp/quill-runtime-staged-b";
    _ = linux.unlinkat(linux.AT.FDCWD, path, 0);
    _ = quill_begin();
    _ = quill_begin();
    try testing.expectEqual(0, quill_fs_write(path, path.len, "made", 4, false));
    quill_end();
    try testing.expect(failure(linux.faccessat(linux.AT.FDCWD, path, linux.F_OK, 0)) != 0);
    try testing.expect(quill_fs_exists(path, path.len));
    quill_end();
    var buffer: [16]u8 = undefined;
    try testing.expectEqualStrings("made", read_back(path, &buffer));
    const none = "/tmp/quill-runtime-staged-none";
    try testing.expectEqual(@backingInt(linux.E.NOENT), quill_fs_remove(none, none.len));
    try testing.expectEqual(0, quill_fs_remove(path, path.len));
    try testing.expect(!quill_fs_exists(path, path.len));
    try expect_closed();
}

test "a directory can't be written over or removed, so a change never fails once its call has succeeded" {
    _ = quill_begin();
    try testing.expectEqual(@backingInt(linux.E.ISDIR), quill_fs_write("/tmp", 4, "x", 1, false));
    try testing.expectEqual(@backingInt(linux.E.ISDIR), quill_fs_remove("/tmp", 4));
    quill_end();
    try expect_closed();
}

fn send_byte(c: *Channel, byte: u8) void {
    const memory = quill_channel_item(c, 1).?;
    memory[0] = byte;
    quill_channel_send(memory);
}

fn receive_byte(c: *Channel) ?u8 {
    if (quill_channel_receive(c) != @backingInt(Answer.ready)) return null;
    defer quill_channel_done();
    return quill_channel_taken()[0];
}

test "what a call sends is seen from the call it was made in once it succeeds, and what fails puts back" {
    const c = quill_channel_open(heap_interface, 2, false).?;
    const outer = quill_begin();
    var sender: Link = undefined;
    quill_start_task(&sender);
    send_byte(c, 7);
    send_byte(c, 8);
    try testing.expectEqual(0, delivered(c, current));
    quill_back(&sender);
    try testing.expectEqual(null, receive_byte(c));
    quill_join(&sender);
    const inner = quill_begin();
    try testing.expectEqual(7, receive_byte(c));
    try testing.expectEqual(8, receive_byte(c));
    try testing.expectEqual(null, receive_byte(c));
    quill_undo(inner);
    try testing.expectEqual(7, receive_byte(c));
    quill_undo(outer);
    try testing.expectEqual(null, receive_byte(c));
    quill_channel_free(c);
    try expect_closed();
}

test "a channel is full of what others can take, not of what the call sent itself" {
    const c = quill_channel_open(heap_interface, 1, false).?;
    _ = quill_begin();
    send_byte(c, 1);
    send_byte(c, 2);
    try testing.expectEqual(@backingInt(Answer.ready), quill_channel_room(c));
    var other: Link = undefined;
    quill_start_task(&other);
    try testing.expectEqual(@backingInt(Answer.wait), quill_channel_room(c));
    quill_back(&other);
    try testing.expectEqual(@backingInt(Answer.wait), quill_channel_room(c));
    quill_join(&other);
    quill_end();
    try testing.expectEqual(@backingInt(Answer.wait), quill_channel_room(c));
    quill_channel_free(c);
    try expect_closed();
}

test "the oldest item is received first, whichever call sent it" {
    const c = quill_channel_open(heap_interface, 2, false).?;
    _ = quill_begin();
    send_byte(c, 1);
    _ = quill_begin();
    send_byte(c, 2);
    const inner = quill_begin();
    try testing.expectEqual(1, receive_byte(c));
    quill_undo(inner);
    try testing.expectEqual(1, receive_byte(c));
    try testing.expectEqual(2, receive_byte(c));
    quill_end();
    quill_end();
    quill_channel_free(c);
    try expect_closed();
}

test "a call doesn't see what another sends in a call it wasn't made from" {
    const c = quill_channel_open(heap_interface, 2, false).?;
    _ = quill_begin();
    var other: Link = undefined;
    quill_start_task(&other);
    quill_back(&other);
    _ = quill_begin();
    send_byte(c, 1);
    try testing.expect(oldest(c, other.own.?) == null);
    try testing.expect(oldest(c, current) != null);
    quill_end();
    try testing.expect(oldest(c, other.own.?) != null);
    quill_join(&other);
    quill_end();
    quill_channel_free(c);
    try expect_closed();
}

// Starts a call that waits for the channel at once
fn start_waiting(link: *Link, c: *Channel, sends: bool) !void {
    quill_start_task(link);
    try testing.expect(quill_channel_wait(@ptrCast(link), &threads_io, c, sends));
    quill_back(link);
}

fn expect_ready(link: *Link) !void {
    try testing.expectEqual(1, ready.items.len);
    try testing.expectEqual(@as(Frame, @ptrCast(link)), ready.items[0].frame);
    ready.clearRetainingCapacity();
}

test "a call that waits goes on once what it waits for comes, or it's canceled" {
    const c = quill_channel_open(heap_interface, 1, false).?;
    _ = quill_begin();
    var receiver: Link = undefined;
    try start_waiting(&receiver, c, false);
    _ = quill_begin();
    send_byte(c, 1);
    try testing.expectEqual(0, ready.items.len);
    quill_end();
    try expect_ready(&receiver);
    var sender: Link = undefined;
    try start_waiting(&sender, c, true);
    try testing.expectEqual(1, receive_byte(c));
    try expect_ready(&sender);
    var canceled: Link = undefined;
    try start_waiting(&canceled, c, false);
    quill_cancel(&canceled);
    try expect_ready(&canceled);
    for ([_]*Link{ &receiver, &sender, &canceled }) |link| quill_join(link);
    quill_end();
    quill_channel_free(c);
    try expect_closed();
}
