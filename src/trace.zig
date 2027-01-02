const std = @import("std");

const Called = @import("called.zig").Called;
const linux = std.os.linux;
const AT = std.dwarf.AT;
const FORM = std.dwarf.FORM;
const TAG = std.dwarf.TAG;

// What a panic says of the calls that led to it, from the lines LLVM wrote in the executable. Zig's own
// reader would bring forty times as much into the program, and leaves out who called what was inlined.

const most_shown = 48;

// Where the linker put the program
extern const __ehdr_start: u8;
extern const etext: u8;

export fn quill_trace(resumed: ?*const Called) void {
    const exe = map("/proc/self/exe") orelse return;
    const sections: Sections = .find(exe);
    var left: usize = most_shown;
    // Every function of the program keeps its caller's frame where its own points, and where it returns
    // to after that. The C library's don't, and nothing of the program called them.
    var frame: [*]const usize = @ptrFromInt(@frameAddress());
    const start = @intFromPtr(&__ehdr_start);
    while (frame[1] >= start and frame[1] < @intFromPtr(&etext)) {
        // What it returns to is after the call
        sections.show(frame[1] - 1 - start, &left);
        if (left == 0) return say("...\n", .{});
        frame = @ptrFromInt(frame[0]);
    }
    var next = resumed;
    while (next) |c| : (next = c.by) {
        const s = c.site orelse continue;
        if (left == 0) return say("...\n", .{});
        show_call(s.dir.slice(), s.file.slice(), s.line, s.column, if (s.started) "started in" else "in", s.function.slice());
        left -= 1;
    }
}

fn show_call(dir: []const u8, file: []const u8, line: u64, column: u64, how: []const u8, function: []const u8) void {
    // LLVM made one instruction of what was on many lines
    if (line == 0) return say("{s}: {s} {s}\n", .{ file, how, function });
    say("{s}:{d}:{d}: {s} {s}\n", .{ file, line, column, how, function });
    var buffer: [4096]u8 = undefined;
    const path = if (file.len > 0 and file[0] == '/')
        std.fmt.bufPrintSentinel(&buffer, "{s}", .{file}, 0)
    else
        std.fmt.bufPrintSentinel(&buffer, "{s}/{s}", .{ dir, file }, 0);
    const src = map(path catch return) orelse return;
    defer _ = linux.munmap(src.ptr, src.len);
    var lines = std.mem.splitScalar(u8, src, '\n');
    for (1..line) |_| _ = lines.next() orelse return;
    const text = lines.next() orelse return;
    say("{s}\n", .{text});
    if (column == 0 or column > text.len) return;
    for (text[0 .. column - 1]) |byte| say("{c}", .{@as(u8, if (byte == '\t') '\t' else ' ')});
    say("^\n", .{});
}

fn say(comptime fmt: []const u8, args: anytype) void {
    var buffer: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    w.print(fmt, args) catch {}; // cut short
    _ = linux.write(linux.STDERR_FILENO, w.buffered().ptr, w.end);
}

fn map(path: [*:0]const u8) ?[]const u8 {
    const file = linux.open(path, .{ .CLOEXEC = true }, 0);
    if (linux.errno(file) != .SUCCESS) return null;
    defer _ = linux.close(@intCast(file));
    const len = linux.lseek(@intCast(file), 0, linux.SEEK.END);
    if (linux.errno(len) != .SUCCESS or len == 0) return null;
    const at = linux.mmap(null, len, .{ .READ = true }, .{ .TYPE = .PRIVATE }, @intCast(file), 0);
    if (linux.errno(at) != .SUCCESS) return null;
    return @as([*]const u8, @ptrFromInt(at))[0..len];
}

const Cursor = struct {
    bytes: []const u8,
    at: usize = 0,

    fn int(c: *Cursor, comptime T: type) T {
        const size = @bitSizeOf(T) / 8;
        defer c.at += size;
        return std.mem.readInt(T, c.bytes[c.at..][0..size], .little);
    }

    fn uleb(c: *Cursor) u64 {
        var n: u64 = 0;
        var shift: u6 = 0;
        while (true) : (shift +%= 7) {
            const byte = c.int(u8);
            n |= @as(u64, byte & 0x7f) << shift;
            if (byte & 0x80 == 0) return n;
        }
    }

    fn sleb(c: *Cursor) i64 {
        const from = c.at;
        const n = c.uleb();
        const bits = (c.at - from) * 7;
        if (bits >= 64 or c.bytes[c.at - 1] & 0x40 == 0) return @bitCast(n);
        return @bitCast(n | @as(u64, std.math.maxInt(u64)) << @intCast(bits));
    }

    fn text(c: *Cursor) []const u8 {
        const t = std.mem.sliceTo(c.bytes[c.at..], 0);
        c.at += t.len + 1;
        return t;
    }
};

const Value = struct { form: u64, n: u64 };

// A function, or a place one was inlined, as `.debug_info` describes it
const Entry = struct {
    tag: u64,
    values: std.EnumArray(Attribute, ?Value) = .initFill(null),

    const Attribute = enum(u16) {
        name = AT.name,
        low_pc = AT.low_pc,
        high_pc = AT.high_pc,
        ranges = AT.ranges,
        artificial = AT.artificial,
        abstract_origin = AT.abstract_origin,
        call_file = AT.call_file,
        call_line = AT.call_line,
        call_column = AT.call_column,
        stmt_list = AT.stmt_list,
        str_offsets_base = AT.str_offsets_base,
        addr_base = AT.addr_base,
        rnglists_base = AT.rnglists_base,
    };

    fn number(e: Entry, a: Attribute) u64 {
        return if (e.values.get(a)) |v| v.n else 0;
    }
};

const Location = struct { file: u64, line: u64, column: u64 };

const Sections = struct {
    info: []const u8 = "",
    abbrev: []const u8 = "",
    line: []const u8 = "",
    line_str: []const u8 = "",
    str: []const u8 = "",
    str_offsets: []const u8 = "",
    addr: []const u8 = "",
    rnglists: []const u8 = "",

    fn find(exe: []const u8) Sections {
        var found: Sections = .{};
        const header: *const std.elf.Elf64_Ehdr = @ptrCast(@alignCast(exe.ptr));
        const all = @as([*]const std.elf.Elf64_Shdr, @ptrCast(@alignCast(exe.ptr + header.e_shoff)))[0..header.e_shnum];
        const names = exe[all[header.e_shstrndx].sh_offset..];
        for (all) |s| {
            const name = std.mem.sliceTo(names[s.sh_name..], 0);
            inline for (comptime std.meta.fieldNames(Sections)) |f| {
                if (std.mem.eql(u8, name, ".debug_" ++ f)) @field(found, f) = exe[s.sh_offset..][0..s.sh_size];
            }
        }
        return found;
    }

    // The function at `pc`, and the ones it's inlined into
    fn show(s: *const Sections, pc: u64, left: *usize) void {
        var c: Cursor = .{ .bytes = s.info };
        while (c.at < s.info.len) {
            var unit: Unit = .{ .s = s, .offset = c.at };
            const len = c.int(u32);
            const end = c.at + len;
            defer c.at = end;
            if (c.int(u16) != 5) continue;
            c.at += 2; // the kind of unit, and how big an address is
            unit.abbrev = c.int(u32);
            unit.about = (unit.entry(&c) orelse continue) orelse continue;
            if (!unit.has(unit.about, pc)) continue;
            var calls: [64]Entry = undefined;
            var depth: usize = 0;
            while (c.at < end) {
                const e = (unit.entry(&c) orelse break) orelse continue;
                if (e.tag != TAG.subprogram and e.tag != TAG.inlined_subroutine) continue;
                if (depth == calls.len or !unit.has(e, pc)) continue;
                calls[depth] = e;
                depth += 1;
            }
            if (depth == 0) return;
            const lines: Lines = .init(s, unit.about.number(.stmt_list));
            var at = lines.find(pc) orelse return;
            while (depth > 0 and left.* > 0) {
                depth -= 1;
                const e = calls[depth];
                const function = if (e.values.get(.abstract_origin)) |origin| unit.entry_at(unit.offset + origin.n) else e;
                // One the compiler made says nothing of the program
                if (function.values.get(.artificial) == null) {
                    lines.show(at, unit.text(function.values.get(.name)));
                    left.* -= 1;
                }
                at = .{ .file = e.number(.call_file), .line = e.number(.call_line), .column = e.number(.call_column) };
            }
            return;
        }
    }
};

const Unit = struct {
    s: *const Sections,
    offset: usize,
    abbrev: usize = 0,
    about: Entry = undefined,

    // Null inside when it ends a list of them, and outside when it says something LLVM doesn't
    fn entry(u: *const Unit, c: *Cursor) ??Entry {
        const code = c.uleb();
        if (code == 0) return @as(?Entry, null);
        var a: Cursor = .{ .bytes = u.s.abbrev, .at = u.abbrev };
        while (true) {
            const found = a.uleb();
            if (found == 0) return null;
            const tag = a.uleb();
            a.at += 1; // whether others are inside it
            var e: Entry = .{ .tag = tag };
            while (true) {
                const attribute = a.uleb();
                const form = a.uleb();
                const implicit = if (form == FORM.implicit_const) a.sleb() else 0;
                if (attribute == 0 and form == 0) break;
                if (found != code) continue;
                const v: Value = .{ .form = form, .n = if (form == FORM.implicit_const) @bitCast(implicit) else value(c, form) orelse return null };
                if (std.enums.fromInt(Entry.Attribute, attribute)) |known| e.values.set(known, v);
            }
            if (found == code) return e;
        }
    }

    fn entry_at(u: *const Unit, offset: usize) Entry {
        var c: Cursor = .{ .bytes = u.s.info, .at = offset };
        return (u.entry(&c) orelse return u.about) orelse u.about;
    }

    fn text(u: *const Unit, v: ?Value) []const u8 {
        const name = v orelse return "?";
        var c: Cursor = .{ .bytes = u.s.str, .at = name.n };
        if (name.form != FORM.strp) {
            var offsets: Cursor = .{ .bytes = u.s.str_offsets, .at = u.about.number(.str_offsets_base) + name.n * 4 };
            c.at = offsets.int(u32);
        }
        return c.text();
    }

    fn address(u: *const Unit, v: Value) u64 {
        return if (v.form == FORM.addr) v.n else u.indexed(v.n);
    }

    fn indexed(u: *const Unit, i: u64) u64 {
        var c: Cursor = .{ .bytes = u.s.addr, .at = u.about.number(.addr_base) + i * 8 };
        return c.int(u64);
    }

    fn has(u: *const Unit, e: Entry, pc: u64) bool {
        if (e.values.get(.ranges)) |v| return u.in_ranges(v, pc);
        const low = u.address(e.values.get(.low_pc) orelse return false);
        return pc >= low and pc - low < e.number(.high_pc);
    }

    fn in_ranges(u: *const Unit, v: Value, pc: u64) bool {
        const RLE = std.dwarf.RLE;
        var c: Cursor = .{ .bytes = u.s.rnglists, .at = v.n };
        if (v.form == FORM.rnglistx) {
            const base = u.about.number(.rnglists_base);
            c.at = base + v.n * 4;
            c.at = base + c.int(u32);
        }
        var base = if (u.about.values.get(.low_pc)) |low| u.address(low) else 0;
        while (true) {
            const from, const to = switch (c.int(u8)) {
                RLE.base_addressx => {
                    base = u.indexed(c.uleb());
                    continue;
                },
                RLE.base_address => {
                    base = c.int(u64);
                    continue;
                },
                RLE.startx_endx => .{ u.indexed(c.uleb()), u.indexed(c.uleb()) },
                RLE.startx_length => range: {
                    const start = u.indexed(c.uleb());
                    break :range .{ start, start + c.uleb() };
                },
                RLE.offset_pair => .{ base + c.uleb(), base + c.uleb() },
                RLE.start_end => .{ c.int(u64), c.int(u64) },
                RLE.start_length => range: {
                    const start = c.int(u64);
                    break :range .{ start, start + c.uleb() };
                },
                else => return false,
            };
            if (pc >= from and pc < to) return true;
        }
    }
};

fn value(c: *Cursor, form: u64) ?u64 {
    return switch (form) {
        FORM.flag_present => 1,
        FORM.data1, FORM.strx1, FORM.addrx1, FORM.flag => c.int(u8),
        FORM.data2, FORM.strx2, FORM.addrx2 => c.int(u16),
        FORM.strx3, FORM.addrx3 => c.int(u24),
        FORM.data4, FORM.strx4, FORM.addrx4, FORM.strp, FORM.line_strp, FORM.sec_offset, FORM.ref4 => c.int(u32),
        FORM.data8, FORM.addr => c.int(u64),
        FORM.udata, FORM.strx, FORM.addrx, FORM.rnglistx, FORM.loclistx => c.uleb(),
        FORM.sdata => @bitCast(c.sleb()),
        FORM.exprloc => {
            const len = c.uleb();
            c.at += len;
            return 0;
        },
        FORM.data16 => {
            c.at += 16;
            return 0;
        },
        else => null,
    };
}

// A unit's part of `.debug_line`: its files, and a program that lists the line of each address
const Lines = struct {
    s: *const Sections,
    files: usize, // where they're listed
    program: usize,
    end: usize,
    line_base: i8,
    line_range: u8,
    opcode_base: u8,

    fn init(s: *const Sections, offset: u64) Lines {
        var c: Cursor = .{ .bytes = s.line, .at = offset };
        const len = c.int(u32);
        const end = c.at + len;
        c.at += 4; // the version, and how big an address is
        const header = c.int(u32);
        const program = c.at + header;
        c.at += 3; // how big an instruction is, on x86-64 always 1, and whether lines start as statements
        const line_base: i8 = @bitCast(c.int(u8));
        const line_range = c.int(u8);
        const opcode_base = c.int(u8);
        return .{
            .s = s,
            .files = c.at + opcode_base - 1,
            .program = program,
            .end = end,
            .line_base = line_base,
            .line_range = line_range,
            .opcode_base = opcode_base,
        };
    }

    fn find(l: Lines, pc: u64) ?Location {
        const LNS = std.dwarf.LNS;
        const LNE = std.dwarf.LNE;
        const first: Location = .{ .file = 1, .line = 1, .column = 0 };
        var c: Cursor = .{ .bytes = l.s.line, .at = l.program };
        var address: u64 = 0;
        var at = first;
        var before: ?struct { address: u64, at: Location } = null;
        while (c.at < l.end) {
            const opcode = c.int(u8);
            var ends = false;
            if (opcode >= l.opcode_base) {
                const both = opcode - l.opcode_base;
                address += both / l.line_range;
                at.line +%= @bitCast(@as(i64, l.line_base) + both % l.line_range);
            } else switch (opcode) {
                LNS.extended_op => {
                    const len = c.uleb();
                    const after = c.at + len;
                    defer c.at = after;
                    switch (c.int(u8)) {
                        LNE.end_sequence => ends = true,
                        LNE.set_address => {
                            address = c.int(u64);
                            continue;
                        },
                        else => continue,
                    }
                },
                LNS.copy => {},
                LNS.advance_pc => {
                    address += c.uleb();
                    continue;
                },
                LNS.advance_line => {
                    at.line +%= @bitCast(c.sleb());
                    continue;
                },
                LNS.set_file => {
                    at.file = c.uleb();
                    continue;
                },
                LNS.set_column => {
                    at.column = c.uleb();
                    continue;
                },
                LNS.const_add_pc => {
                    address += (255 - l.opcode_base) / l.line_range;
                    continue;
                },
                LNS.fixed_advance_pc => {
                    address += c.int(u16);
                    continue;
                },
                LNS.set_isa => {
                    _ = c.uleb();
                    continue;
                },
                else => continue,
            }
            if (before) |b| if (pc >= b.address and pc < address) return b.at;
            before = .{ .address = address, .at = at };
            if (ends) {
                address = 0;
                at = first;
                before = null;
            }
        }
        return null;
    }

    fn file(l: Lines, wanted: u64) struct { dir: []const u8, name: []const u8 } {
        var c: Cursor = .{ .bytes = l.s.line, .at = l.files };
        const dirs = c;
        l.skip(&c);
        const name, const in = l.listed(c, wanted);
        return .{ .dir = l.listed(dirs, in)[0], .name = name };
    }

    fn listed(l: Lines, from: Cursor, wanted: u64) struct { []const u8, u64 } {
        var c = from;
        return l.list(&c, wanted);
    }

    fn skip(l: Lines, c: *Cursor) void {
        _ = l.list(c, std.math.maxInt(u64));
    }

    // Directories and files are lists of the same form, which starts by saying what it has of each
    fn list(l: Lines, c: *Cursor, wanted: u64) struct { []const u8, u64 } {
        const LNCT = std.dwarf.LNCT;
        const parts = c.int(u8);
        const described = c.at;
        for (0..parts) |_| {
            _ = c.uleb();
            _ = c.uleb();
        }
        const count = c.uleb();
        for (0..count) |i| {
            var d: Cursor = .{ .bytes = c.bytes, .at = described };
            var name: []const u8 = "?";
            var in: u64 = 0;
            for (0..parts) |_| {
                const what = d.uleb();
                const form = d.uleb();
                const v = value(c, form) orelse return .{ name, in };
                if (what == LNCT.directory_index) in = v;
                if (what == LNCT.path) {
                    var t: Cursor = .{ .bytes = if (form == FORM.line_strp) l.s.line_str else l.s.str, .at = v };
                    name = t.text();
                }
            }
            if (i == wanted) return .{ name, in };
        }
        return .{ "?", 0 };
    }

    fn show(l: Lines, at: Location, function: []const u8) void {
        const f = l.file(at.file);
        show_call(f.dir, f.name, at.line, at.column, "in", function);
    }
};
