const std = @import("std");
const ts = @import("tree-sitter");
const syntax = @import("syntax.zig");
const lower = @import("lower.zig");
const modules = @import("modules.zig");
const defined_calls = @import("calls.zig");

const Mode = @import("backend.zig").Mode;
const Diagnostic = @import("report.zig").Diagnostic;
const Allocator = std.mem.Allocator;
const Effect = syntax.Effect;
const FnDecl = syntax.FnDecl;
const StructDecl = syntax.StructDecl;

// `coroutines`: some function suspends, so LLVM has state machines to make
pub const Output = struct { ir: []const u8, diagnostics: []const Diagnostic, coroutines: bool };

// `dir` is where the program is compiled from, for debuggers to find its files
pub fn generate(arena: Allocator, ms: *const modules.Modules, written: lower.Program, mode: Mode, dir: []const u8) Allocator.Error!Output {
    // A copy made for type arguments may suspend because of what they bring, which is worked out
    var program = written;
    program.fns = try defined_calls.work_out(arena, written.structs, written.fns);
    var g: Gen = .{ .arena = arena, .modules = ms, .program = program, .mode = mode, .lines = .{
        .on = mode.has_lines(),
        .dir = dir,
        .root = ms.list[0].path,
    } };
    for (program.fns) |f| if (f.spreads()) try g.commuting.put(arena, f.defines().?, f.commutes());
    for (ms.list) |m| try g.collect_struct_nodes(m.tree.rootNode());
    for (program.made_types) |made| try g.struct_nodes.put(arena, made.name, made.node);
    for (program.structs) |st| try g.struct_type(st);
    try g.out.appendSlice(arena, runtime_decls);
    for (program.structs) |st| if (try g.reaches_struct(st.name)) try g.reach_fn(st);
    // Files can declare the same C function, which is declared to LLVM once
    var declared: std.StringHashMapUnmanaged(void) = .empty;
    for (program.fns) |*f| {
        if (f.builtin != null) {
            if (!made_in_place(f)) try g.builtin_fn(f);
        } else if (f.link_name) |name| if (!declared.contains(name)) {
            try declared.put(arena, name, {});
            try g.extern_decl(f);
        };
    }
    for (ms.list) |m| {
        const root = m.tree.rootNode();
        var i: u32 = 0;
        while (root.namedChild(i)) |item| : (i += 1) {
            switch (kind(item)) {
                .function_declaration => try g.function(item, null),
                .struct_declaration, .enum_declaration, .union_declaration => {
                    const owner = try m.qualify(arena, g.text(item.childByFieldName("name").?));
                    var j: u32 = 0;
                    while (item.namedChild(j)) |member| : (j += 1) {
                        if (kind(member) == .function_declaration) try g.function(member, owner);
                    }
                },
                else => {},
            }
        }
    }
    // Each copy of a generic function is compiled from its declaration, with its types in place
    for (program.instances) |instance| {
        g.subst.clearRetainingCapacity();
        for (instance.bindings) |b| try g.subst.put(arena, b.param, b.type);
        try g.compile(instance.node, g.find_fn(instance.name).?, instance.name);
    }
    // And each struct a function makes has its methods compiled the same way
    for (program.made_types) |made| {
        g.subst.clearRetainingCapacity();
        for (made.bindings) |b| try g.subst.put(arena, b.param, b.type);
        var j: u32 = 0;
        while (made.node.namedChild(j)) |member| : (j += 1) {
            if (kind(member) == .function_declaration) try g.function(member, made.name);
        }
    }
    g.subst.clearRetainingCapacity();
    // One runner for each function used as an undo, however many functions it undoes
    var runners: std.StringHashMapUnmanaged(void) = .empty;
    for (program.fns) |f| if (f.undo()) |name| if (!runners.contains(name)) {
        try runners.put(arena, name, {});
        try g.undo_runner(g.find_fn(name).?);
    };
    if (g.find_fn("main")) |main| {
        var allocators: u8 = 0;
        var ios: u8 = 0;
        var others: u8 = 0;
        for (main.params) |p| {
            const t = try g.ty_of_effects(p.effects) orelse Ty.void;
            if (t == .allocator) allocators += 1 else if (is_io(t)) ios += 1 else others += 1;
        }
        if (others > 0 or allocators > 1 or ios > 1) {
            try g.report(ms.list[0].tree.rootNode(), "`main` takes an `Allocator`, a `std.io.Io`, both or nothing", .{});
        }
    } else try g.report(ms.list[0].tree.rootNode(), "a program needs `fn main` to be built", .{});
    var wrapped: std.StringHashMapUnmanaged(void) = .empty;
    for (program.fns) |f| if (f.builtin) |b| switch (b) {
        .start, .concurrent => |callee| if (!wrapped.contains(callee)) {
            try wrapped.put(arena, callee, {});
            try g.async_wrapper(g.find_fn(callee).?);
        },
        else => {},
    };
    try g.node_calls();
    const names = try g.constant_texts(g.errors.keys());
    try g.strings.appendSlice(arena, try g.print("@\"quill.errors\" = private unnamed_addr constant {s}\n", .{names}));
    try g.entry_point();
    try g.out.appendSlice(arena, if (mode.has_lines())
        "declare void @quill_trace(ptr)\n@quill_tracer = constant ptr @quill_trace\n"
    else
        "@quill_tracer = constant ptr null\n");
    try g.out.appendSlice(arena, g.strings.items);
    try g.out.appendSlice(arena, try g.lines.metadata(arena));
    return .{ .ir = g.out.items, .diagnostics = g.diagnostics.items, .coroutines = g.coroutines };
}

const runtime_decls =
    \\declare void @llvm.memcpy.p0.p0.i64(ptr, ptr, i64, i1)
    \\declare i1 @quill_logging()
    \\declare ptr @quill_future(ptr, i64, i1, i1)
    \\declare void @quill_cancel_started()
    \\declare ptr @quill_started()
    \\declare void @quill_succeeded(ptr, i16)
    \\declare ptr @quill_ended_frame(ptr)
    \\declare void @quill_end_started(ptr)
    \\declare void @quill_awaited(ptr, i16)
    \\declare i1 @quill_yield(ptr, ptr)
    \\declare i1 @quill_descend(ptr)
    \\declare ptr @quill_passes(i64, i64)
    \\declare void @quill_passed(ptr, i64, i64)
    \\declare ptr @quill_undo_record(ptr, i64)
    \\declare ptr @quill_keep(ptr, i64)
    \\declare i64 @quill_begin()
    \\declare void @quill_save(ptr, i64)
    \\declare void @quill_end()
    \\declare void @quill_undo(i64)
    \\declare void @quill_forget(ptr, i64)
    \\declare void @quill_exit()
    \\declare void @quill_main_failed(ptr, i16)
    \\declare ptr @quill_heap()
    \\declare ptr @quill_create(ptr, i64, i64)
    \\declare void @quill_destroy(ptr, ptr, i64, i64)
    \\declare void @quill_out_of_bounds(i64, i64) noreturn
    \\declare void @quill_bad_part(i64, i64, i64) noreturn
    \\declare void @quill_unequal_lengths(i64, i64) noreturn
    \\declare void @quill_int_cast_truncated() noreturn
    \\declare void @quill_float_out_of_bounds() noreturn
    \\declare void @quill_overflow() noreturn
    \\declare void @quill_divided_by_zero() noreturn
    \\declare void @quill_shift_too_far() noreturn
    \\declare void @quill_invalid_enum() noreturn
    \\declare token @llvm.coro.id(i32, ptr, ptr, ptr)
    \\declare i64 @llvm.coro.size.i64()
    \\declare ptr @llvm.coro.begin(token, ptr)
    \\declare i8 @llvm.coro.suspend(token, i1)
    \\declare ptr @llvm.coro.free(token, ptr)
    \\declare void @llvm.coro.end(ptr, i1, token)
    \\declare i1 @llvm.coro.done(ptr)
    \\declare void @llvm.coro.resume(ptr)
    \\declare void @llvm.coro.destroy(ptr)
    \\declare ptr @quill_frame(i64, i1)
    \\declare void @quill_unframe(ptr)
    \\declare token @llvm.coro.save(ptr)
    \\declare void @quill_finished(ptr)
    \\declare void @quill_link(ptr)
    \\declare void @quill_calling(ptr, ptr)
    \\declare void @quill_start_task(ptr)
    \\declare void @quill_back(ptr)
    \\declare i1 @quill_wait(ptr, ptr)
    \\declare void @quill_join(ptr)
    \\declare void @quill_discard(ptr)
    \\declare void @quill_cancel(ptr)
    \\declare ptr @quill_channel_item(ptr, i64)
    \\declare void @quill_start(ptr, ptr)
    \\declare i64 @quill_build_add(ptr, ptr, ptr)
    \\declare i64 @quill_build_resource(ptr, ptr, i64, ptr, ptr, i64)
    \\declare ptr @quill_task_given(ptr)
    \\declare i1 @quill_task_restore(ptr)
    \\declare void @quill_task_keep(ptr)
    \\declare ptr @quill_task_out(ptr)
    \\declare ptr @quill_task_io(ptr)
    \\declare ptr @quill_task_result(ptr, i64)
    \\declare ptr @quill_task_resource(ptr, i64)
    \\declare void @quill_run(ptr)
    \\declare ptr @quill_io_default()
    \\declare void @quill_stuck() noreturn
    \\
    \\
;

const Kind = enum {
    function_declaration,
    struct_declaration,
    enum_declaration,
    union_declaration,
    enum_literal,
    field_declaration,
    declaration,
    expression_statement,
    assignment,
    if_statement,
    while_statement,
    for_statement,
    break_statement,
    continue_statement,
    return_statement,
    block,
    identifier,
    self,
    integer,
    float,
    string,
    char,
    boolean,
    null,
    error_value,
    comment,
    field_expression,
    index_expression,
    dereference_expression,
    binary_expression,
    unary_expression,
    parenthesized_expression,
    struct_literal,
    array_literal,
    field_initializer,
    borrow_expression,
    call_expression,
    builtin_call,
    try_expression,
    catch_expression,
    orelse_expression,
    switch_expression,
    if_expression,
    switch_statement,
    switch_arm,
    arm_return,
    arm_break,
    arm_continue,
    bare_assignment,
    range,
    other,
    negative,
};

fn kind(node: ts.Node) Kind {
    return std.meta.stringToEnum(Kind, node.kind()) orelse .other;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

const Ty = union(enum) {
    int: syntax.Int,
    float: u16, // its bits: `f32` or `f64`
    boolean,
    void,
    structure: []const u8, // a struct or a union
    enumeration: []const u8, // held as its tag
    ref: *const Ty, // &T, &mut T and own<*T>
    array: Array,
    slice: *const Ty, // the item type; a slice is a pointer and a length
    allocator,
    optional: *const Ty, // ?T: a pointer that may be null, or a T and whether it's there
    c_pointer, // [*c]T: only C reads and writes through it, so what it points at doesn't matter here

    const Array = struct { len: u64, item: *const Ty };
};

const i64_ty: Ty = .{ .int = syntax.int_types.get("i64").? };
const u8_ty: Ty = .{ .int = syntax.int_types.get("u8").? };
const f64_ty: Ty = .{ .float = 64 };

const Value = struct { text: []const u8, ty: Ty };

// How a value crosses into C on x86-64 Linux, as the System V ABI has it: as itself, as the registers
// each eightbyte of a struct is classified into, or in memory
const CPass = union(enum) {
    direct,
    parts: []const []const u8, // the LLVM type of each eightbyte
    memory,
};

// The registers left for passing values: integers and pointers, and floats
const Registers = struct { int: u8, sse: u8 };

const Layout = struct { size: u64, alignment: u64 };

// A number or pointer inside a struct, where C sees it
const Scalar = struct { offset: u64, size: u64, float: bool };

// What a C function's values cross as
const CSignature = struct { ret: CPass, params: []const CPass };

// `shared` memory is outside this call, so writes to it are saved first
const Place = struct { ptr: []const u8, ty: Ty, shared: bool };

// What a method is called on, and where it is, worked out once
const Receiver = struct { node: ts.Node, place: Place };

const Local = struct { slot: []const u8, ty: Ty };

const Loop = struct { next: []const u8, end: []const u8 };

// `e` in `catch |e|`, and the error code it stands for
const Caught = struct { name: []const u8, code: []const u8 };

// A value a failed call's handler gives, and the block it comes from
const Incoming = struct { value: []const u8, block: []const u8 };

// A call statement that can start alongside the ones around it, and the names it uses and changes
const Member = struct {
    node: ts.Node,
    call: ts.Node,
    on_error: Gen.OnError,
    f: *const FnDecl,
    declares: ?[]const u8,
    declared: Ty,
    uses: []const []const u8,
    changes: []const []const u8,
    given: []const ts.Node, // the argument for each parameter
};

// Where each instruction comes from, as the metadata LLVM makes debug information of
const Lines = struct {
    on: bool,
    dir: []const u8,
    root: []const u8, // the program's file
    text: std.ArrayList(u8) = .empty,
    count: u32 = 4, // the first are in `metadata`
    files: std.StringHashMapUnmanaged(u32) = .empty,
    known: std.AutoHashMapUnmanaged([3]u32, u32) = .empty, // by function, line and column
    function: ?ts.Node = null, // the one being compiled
    scope: u32 = 0,
    at: ?At = null,

    const At = struct { id: u32, line: u32, column: u32 };

    fn add(l: *Lines, arena: Allocator, comptime fmt: []const u8, args: anytype) Allocator.Error!u32 {
        defer l.count += 1;
        try l.text.print(arena, "!{d} = " ++ fmt ++ "\n", .{l.count} ++ args);
        return l.count;
    }

    fn file(l: *Lines, arena: Allocator, path: []const u8) Allocator.Error!u32 {
        if (l.files.get(path)) |id| return id;
        const id = try l.add(arena, "!DIFile(filename: \"{f}\", directory: \"{f}\")", .{ Quoted{ .text = path }, Quoted{ .text = l.dir } });
        try l.files.put(arena, path, id);
        return id;
    }

    fn begin(l: *Lines, arena: Allocator, name: []const u8, path: []const u8, node: ts.Node) Allocator.Error!void {
        if (!l.on) return;
        const in = try l.file(arena, path);
        const line = node.childByFieldName("name").?.startPoint().row + 1;
        l.function = node;
        l.scope = try l.add(
            arena,
            "distinct !DISubprogram(name: \"{f}\", scope: !{d}, file: !{d}, line: {d}, type: !3, scopeLine: {d}, spFlags: DISPFlagDefinition, unit: !0)",
            .{ Quoted{ .text = name }, in, in, line, line },
        );
    }

    // One the compiler makes, which calls `f`: LLVM forgets where that's from if it's inlined into a
    // function that's from nowhere
    fn begin_made(l: *Lines, arena: Allocator, comptime name: []const u8, f: *const FnDecl) Allocator.Error!void {
        if (!l.on) return;
        const at = f.place orelse return;
        const in = try l.file(arena, at.path);
        const line = at.line();
        l.scope = try l.add(
            arena,
            "distinct !DISubprogram(name: \"" ++ name ++ " {f}\", scope: !{d}, file: !{d}, line: {d}, type: !3, scopeLine: {d}, flags: DIFlagArtificial, spFlags: DISPFlagDefinition, unit: !0)",
            .{ Quoted{ .text = f.name }, in, in, line, line },
        );
        l.at = .{
            .id = try l.add(arena, "!DILocation(line: {d}, scope: !{d})", .{ line, l.scope }),
            .line = @intCast(line),
            .column = 0,
        };
    }

    fn end(l: *Lines) void {
        l.function = null;
        l.scope = 0;
        l.at = null;
    }

    // What's compiled from here on is from `node`, unless that's outside the function, like the default
    // of a field
    fn enter(l: *Lines, arena: Allocator, node: ts.Node) Allocator.Error!void {
        const f = l.function orelse return;
        if (node.tree != f.tree or node.startByte() < f.startByte() or node.endByte() > f.endByte()) return;
        try l.move(arena, node.startPoint());
    }

    fn move(l: *Lines, arena: Allocator, to: ts.Point) Allocator.Error!void {
        const found = try l.known.getOrPut(arena, .{ l.scope, to.row, to.column });
        if (!found.found_existing) found.value_ptr.* = try l.add(
            arena,
            "!DILocation(line: {d}, column: {d}, scope: !{d})",
            .{ to.row + 1, to.column + 1, l.scope },
        );
        l.at = .{ .id = found.value_ptr.*, .line = to.row + 1, .column = to.column + 1 };
    }

    fn metadata(l: *Lines, arena: Allocator) Allocator.Error![]const u8 {
        if (!l.on) return "";
        const main = try l.file(arena, l.root);
        return std.fmt.allocPrint(arena,
            \\!llvm.dbg.cu = !{{!0}}
            \\!llvm.module.flags = !{{!1, !2}}
            \\!0 = distinct !DICompileUnit(language: DW_LANG_C11, file: !{d}, producer: "quill", isOptimized: false, runtimeVersion: 0, emissionKind: FullDebug)
            \\!1 = !{{i32 2, !"Debug Info Version", i32 3}}
            \\!2 = !{{i32 7, !"Dwarf Version", i32 5}}
            \\!3 = !DISubroutineType(types: !{{null}})
            \\{s}
        , .{ main, l.text.items });
    }
};

// Inside a string in LLVM's text
const Quoted = struct {
    text: []const u8,

    pub fn format(q: Quoted, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (q.text) |c| {
            if (c == '"' or c == '\\' or !std.ascii.isPrint(c)) try w.print("\\{X:0>2}", .{c}) else try w.writeByte(c);
        }
    }
};

// The passes of a loop that can run at the same time are started this many ahead of the oldest
const passes_at_once = "1024";

// A call started, not yet waited for
const Started = struct { m: Member, p: Gen.Prepared, running: Running };

// Where a call leaves what it returns, the link it ends through, and its frame
const Running = struct { out: []const u8, link: []const u8, frame: []const u8 };

// Names that may be the same memory: a reference and what it borrows, holders of one shared value, a
// capture and what it's taken from, and a result and what its call lent it from. Each name stands for
// its class, so two calls that use a class, one changing it, don't run at the same time.
const Aliases = struct {
    parent: std.StringHashMapUnmanaged([]const u8) = .empty,

    fn find(a: *const Aliases, x: []const u8) []const u8 {
        var at = root_name(x);
        while (a.parent.get(at)) |up| at = up;
        return at;
    }

    fn join(a: *Aliases, arena: Allocator, x: []const u8, y: []const u8) Allocator.Error!void {
        const rx = a.find(x);
        const ry = a.find(y);
        if (!eql(rx, ry)) try a.parent.put(arena, rx, ry);
    }

    fn note(a: *Aliases, arena: Allocator, fns: []const FnDecl, stmts: []const syntax.Stmt) Allocator.Error!void {
        for (stmts) |st| switch (st) {
            .share => |sh| try a.join(arena, sh.name, sh.source),
            .borrow => |b| try a.join(arena, b.ref, b.target),
            .capture, .unwrap => |cp| try a.join(arena, cp.name, cp.source),
            .let_call => |let| {
                if (called(fns, let.call)) |f| if (lends(f)) for (let.call.args) |arg| try a.join(
                    arena,
                    let.name,
                    arg.name(),
                );
                try a.note_kept(arena, fns, let.call);
                try a.note_handlers(arena, fns, let.call);
            },
            .call => |c| {
                try a.note_kept(arena, fns, c);
                try a.note_handlers(arena, fns, c);
            },
            .if_else => |b| {
                try a.note(arena, fns, b.then_body);
                try a.note(arena, fns, b.else_body);
            },
            .loop => |l| {
                try a.note(arena, fns, l.condition);
                try a.note(arena, fns, l.body);
            },
            else => {},
        };
    }

    // `into<list>`: from here on, `list` holds what it's given
    fn note_kept(a: *Aliases, arena: Allocator, fns: []const FnDecl, c: syntax.Call) Allocator.Error!void {
        const f = called(fns, c) orelse return;
        for (f.params) |p| for (p.effects) |e| if (eql(e.name, "into")) {
            for (c.args[1..]) |arg| try a.join(arena, c.args[0].name(), arg.name());
            return;
        };
    }

    fn note_handlers(a: *Aliases, arena: Allocator, fns: []const FnDecl, c: syntax.Call) Allocator.Error!void {
        switch (c.on_error) {
            .handle => |body| try a.note(arena, fns, body),
            .cases => |cases| for (cases) |case| try a.note(arena, fns, case.body),
            .replace => |r| if (r) |other| try a.note_handlers(arena, fns, other.*),
            else => {},
        }
    }
};

fn called(fns: []const FnDecl, c: syntax.Call) ?*const FnDecl {
    for (fns) |*f| {
        if (eql(f.name, c.func)) return f;
    }
    return null;
}

// `w.inner.data`, `xs[]` and `x#1` are `w`, `xs` and `x`
fn root_name(x: []const u8) []const u8 {
    return x[0 .. std.mem.indexOfAny(u8, x, ".[#") orelse x.len];
}

// What it returns borrows from what it's given
fn lends(f: *const FnDecl) bool {
    for (f.returns) |e| {
        if (eql(e.name, "from") or eql(e.name, "out") or eql(e.name, "ref") or eql(e.name, "refmut")) return true;
    }
    return false;
}

fn calls_inside(node: ts.Node) bool {
    switch (kind(node)) {
        .call_expression, .try_expression, .catch_expression => return true,
        else => {},
    }
    var i: u32 = 0;
    while (node.namedChild(i)) |child| : (i += 1) if (calls_inside(child)) return true;
    return false;
}

// Nothing says what a C pointer points at, so nothing could say what else does
fn c_pointer_param(p: syntax.Param) bool {
    for (p.effects) |e| if (std.mem.startsWith(u8, e.name, "[*c]")) return true;
    return false;
}

fn contains(names: []const []const u8, x: []const u8) bool {
    for (names) |n| if (eql(n, x)) return true;
    return false;
}

const Gen = struct {
    arena: Allocator,
    modules: *const modules.Modules,
    program: lower.Program,
    out: std.ArrayList(u8) = .empty,
    diagnostics: std.ArrayList(Diagnostic) = .empty,
    struct_nodes: std.StringArrayHashMapUnmanaged(ts.Node) = .empty,
    errors: std.StringArrayHashMapUnmanaged(u16) = .empty,
    mode: Mode,
    lines: Lines,
    strings: std.ArrayList(u8) = .empty, // the bytes of each string literal, as constants
    intrinsics: std.StringHashMapUnmanaged(void) = .empty, // the ones that check arithmetic, declared once each
    string_count: u32 = 0,

    self: ?*const FnDecl = null,
    allocas: std.ArrayList(u8) = .empty,
    body: std.ArrayList(u8) = .empty,
    locals: std.StringArrayHashMapUnmanaged(Local) = .empty,
    loops: std.ArrayList(Loop) = .empty,
    caught: std.ArrayList(Caught) = .empty,
    lent: std.StringArrayHashMapUnmanaged(Ty) = .empty, // slots whose address was given out
    ret_slot: ?[]const u8 = null,
    temp: u32 = 0,
    block: []const u8 = "entry",
    ended: bool = false,
    subst: std.array_hash_map.String([]const u8) = .empty, // in a copy of a generic function: "T" -> "Point"
    interface: []const u8 = "", // in an allocator builtin: where the `Allocator` it was given is, for the runtime
    vtables: std.StringArrayHashMapUnmanaged(void) = .empty,
    coroutines: bool = false,
    aliases: Aliases = .{}, // in the function being compiled
    nodes: std.StringArrayHashMapUnmanaged(NodeCall) = .empty, // what builds call, by the name of the code that does
    commuting: std.StringHashMapUnmanaged(bool) = .empty, // each spreading effect, and whether its uses commute

    fn text(g: *Gen, node: ts.Node) []const u8 {
        return g.modules.text(node);
    }

    fn resolved(g: *Gen, node: ts.Node) Allocator.Error!?modules.Modules.Found {
        if (!is_path(node)) return null;
        return g.modules.resolve(g.arena, g.modules.of(node), g.text(node));
    }

    fn print(g: *Gen, comptime fmt: []const u8, args: anytype) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(g.arena, fmt, args);
    }

    fn report(g: *Gen, node: ts.Node, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        try g.diagnostics.append(g.arena, .{ .message = try g.print(fmt, args), .place = g.modules.place(node) });
    }

    fn unsupported(g: *Gen, node: ts.Node, what: []const u8) Allocator.Error!void {
        try g.report(node, "{s} can't be compiled yet", .{what});
    }

    fn fresh(g: *Gen, prefix: []const u8) Allocator.Error![]const u8 {
        g.temp += 1;
        return g.print("%{s}{d}", .{ prefix, g.temp });
    }

    fn emit(g: *Gen, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        // LLVM wants unreachable code in a block too
        if (g.ended) try g.label(try g.fresh("dead"));
        try g.body.appendSlice(g.arena, "  ");
        try g.body.appendSlice(g.arena, try g.print(fmt, args));
        if (g.lines.at) |at| try g.body.print(g.arena, ", !dbg !{d}", .{at.id});
        try g.body.append(g.arena, '\n');
    }

    fn terminate(g: *Gen, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        try g.emit(fmt, args);
        g.ended = true;
    }

    fn label(g: *Gen, name: []const u8) Allocator.Error!void {
        if (!g.ended) {
            try g.body.appendSlice(g.arena, try g.print("  br label {s}\n", .{name}));
        }
        try g.body.appendSlice(g.arena, try g.print("{s}:\n", .{name[1..]}));
        g.block = name;
        g.ended = false;
    }

    fn llvm(g: *Gen, t: Ty) Allocator.Error![]const u8 {
        return switch (t) {
            .int => |n| g.print("i{d}", .{n.bits}),
            .float => |bits| if (bits == 32) "float" else "double",
            .boolean => "i1",
            .void => "void",
            .structure => |name| g.print("%\"{s}\"", .{name}),
            .enumeration => |name| g.llvm(.{ .int = g.find_struct(name).tag.? }),
            .ref, .c_pointer => "ptr",
            // What allocates, and its `alloc`, `resize` and `free`
            .allocator => "{ ptr, ptr }",
            .array => |a| g.print("[{d} x {s}]", .{ a.len, try g.llvm(a.item.*) }),
            .slice => "{ ptr, i64 }",
            .optional => |held| if (held.* == .ref) "ptr" else g.print("{{ {s}, i1 }}", .{try g.llvm(held.*)}),
        };
    }

    fn ty_of_effects(g: *Gen, effects: []const Effect) Allocator.Error!?Ty {
        const t = try g.plain_ty(effects) orelse return null;
        for (effects) |e| {
            if (eql(e.name, "nullable")) return .{ .optional = try g.boxed(t) };
        }
        return t;
    }

    fn plain_ty(g: *Gen, effects: []const Effect) Allocator.Error!?Ty {
        for (effects) |e| {
            if (eql(e.name, "static") and e.args.len == 1) {
                if (eql(e.args[0], syntax.allocator_type)) return .allocator;
                return g.pointer_to(std.mem.trimStart(u8, e.args[0], "&"));
            }
            if (eql(e.name, "ref") or eql(e.name, "refmut")) return g.pointer_to(e.args[0]);
            if (eql(e.name, "own") and e.args.len == 1) {
                const t = e.args[0];
                return if (std.mem.startsWith(u8, t, "*")) g.pointer_to(t[1..]) else g.named_ty(t);
            }
            if (e.args.len == 0) if (try g.named_ty(e.name)) |t| return t;
        }
        // `Shape<circle>` says which variant, and is the type only when nothing else is
        for (effects) |e| if (e.args.len > 0) if (try g.named_ty(e.name)) |t| if (g.is_tagged(t)) return t;
        return null;
    }

    // A `keeps` parameter is still the caller's afterwards, so it's passed as where the caller holds it
    fn param_ty(g: *Gen, p: syntax.Param) Allocator.Error!?Ty {
        const t = try g.ty_of_effects(p.effects) orelse return null;
        return if (keeps(p)) .{ .ref = try g.boxed(t) } else t;
    }

    fn boxed(g: *Gen, t: Ty) Allocator.Error!*const Ty {
        const p = try g.arena.create(Ty);
        p.* = t;
        return p;
    }

    // A slice is always borrowed, and already a pointer
    fn pointer_to(g: *Gen, name: []const u8) Allocator.Error!?Ty {
        const t = try g.named_ty(name) orelse return null;
        return if (t == .slice) t else .{ .ref = try g.boxed(t) };
    }

    // "[3]Point", "[]Point", "[2]~File", or a single type
    fn named_ty(g: *Gen, name: []const u8) Allocator.Error!?Ty {
        if (std.mem.startsWith(u8, name, "[*c]")) return .c_pointer;
        if (std.mem.startsWith(u8, name, "[")) {
            const close = std.mem.indexOfScalar(u8, name, ']') orelse return null;
            const item = try g.boxed(try g.item_ty(name[close + 1 ..]) orelse return null);
            if (close == 1) return .{ .slice = item };
            const len = std.fmt.parseInt(u64, name[1..close], 10) catch return null;
            return .{ .array = .{ .len = len, .item = item } };
        }
        if (syntax.int_types.get(name)) |n| return .{ .int = n };
        if (eql(name, "f64")) return f64_ty;
        if (eql(name, "f32")) return .{ .float = 32 };
        if (eql(name, "bool")) return .boolean;
        if (eql(name, "void")) return .void;
        if (eql(name, syntax.allocator_type)) return .allocator;
        for (g.program.structs) |st| {
            if (eql(st.name, name)) return if (st.kind == .enumeration) .{ .enumeration = st.name } else .{ .structure = st.name };
        }
        return null;
    }

    // "Point", "~File", "&Point" or "&mut Point"
    fn item_ty(g: *Gen, written: []const u8) Allocator.Error!?Ty {
        if (std.mem.startsWith(u8, written, "&mut ")) return g.pointer_to(written[5..]);
        if (std.mem.startsWith(u8, written, "&")) return g.pointer_to(written[1..]);
        return g.named_ty(std.mem.trimStart(u8, written, "~"));
    }

    fn find_struct(g: *Gen, name: []const u8) StructDecl {
        for (g.program.structs) |st| {
            if (eql(st.name, name)) return st;
        }
        unreachable;
    }

    fn find_fn(g: *Gen, name: []const u8) ?*const FnDecl {
        for (g.program.fns) |*f| {
            if (eql(f.name, name)) return f;
        }
        return null;
    }

    fn collect_struct_nodes(g: *Gen, root: ts.Node) Allocator.Error!void {
        var i: u32 = 0;
        while (root.namedChild(i)) |item| : (i += 1) {
            if (kind(item) == .struct_declaration or kind(item) == .enum_declaration or kind(item) == .union_declaration) {
                try g.struct_nodes.put(g.arena, try g.modules.of(item).qualify(g.arena, g.text(item.childByFieldName("name").?)), item);
            }
        }
    }

    fn struct_type(g: *Gen, st: StructDecl) Allocator.Error!void {
        if (eql(st.name, syntax.allocator_type) or st.kind == .enumeration) return;
        if (st.kind != .structure) {
            const payload = try g.payload_llvm(st);
            const t = if (st.kind == .tagged_union) try g.print(
                "{{ {s}, {s} }}",
                .{ payload, try g.llvm(.{ .int = st.tag.? }) },
            ) else try g.print("{{ {s} }}", .{payload});
            try g.out.appendSlice(g.arena, try g.print("%\"{s}\" = type {s}\n", .{ st.name, t }));
            return;
        }
        var fields: std.ArrayList(u8) = .empty;
        for (st.fields, 0..) |f, i| {
            const t = try g.ty_of_effects(f.effects) orelse {
                try g.report(g.struct_nodes.get(st.name).?, "the field `{s}` of `{s}` has a type that can't be compiled yet", .{ f.name, st.name });
                continue;
            };
            if (i > 0) try fields.appendSlice(g.arena, ", ");
            try fields.appendSlice(g.arena, try g.llvm(t));
        }
        try g.out.appendSlice(g.arena, try g.print("%\"{s}\" = type {{ {s} }}\n", .{ st.name, fields.items }));
    }

    // Room for the biggest variant, in pieces as aligned as the most aligned one, so any can be read in place
    fn payload_llvm(g: *Gen, st: StructDecl) Allocator.Error![]const u8 {
        const l = try g.payload_layout(st);
        if (l.size == 0) return "[0 x i8]";
        return g.print("[{d} x i{d}]", .{ l.size / l.alignment, l.alignment * 8 });
    }

    fn payload_layout(g: *Gen, st: StructDecl) Allocator.Error!Layout {
        var size: u64 = 0;
        var alignment: u64 = 1;
        for (st.fields, 0..) |f, i| {
            if (f.effects.len == 0) continue;
            const part = try g.layout(try g.field_ty(st, i));
            size = @max(size, part.size);
            alignment = @max(alignment, part.alignment);
        }
        return .{ .size = round_up(size, alignment), .alignment = alignment };
    }

    // `.red` or `Color.red`: the variant named
    fn tag_name(g: *Gen, node: ts.Node) Allocator.Error!?[]const u8 {
        if (kind(node) == .enum_literal) return g.text(node.childByFieldName("name").?);
        if (kind(node) == .field_expression) if (try g.variant_named(node)) |v| return v.name;
        return null;
    }

    // `Color.red` and `Shape.empty`: the type the variant is of, and its name
    fn variant_named(g: *Gen, node: ts.Node) Allocator.Error!?struct { ty: Ty, name: []const u8 } {
        const owner = node.childByFieldName("value").?;
        if (kind(owner) != .identifier and kind(owner) != .field_expression) return null;
        if (kind(owner) == .identifier and g.locals.contains(g.text(owner))) return null;
        const found = try g.modules.resolve(g.arena, g.modules.of(node), g.text(owner)) orelse return null;
        if (found != .structure) return null;
        const st = for (g.program.structs) |st| {
            if (eql(st.name, found.structure)) break st;
        } else return null;
        if (!st.is_enum_like()) return null;
        const name = g.text(node.childByFieldName("field").?);
        if (st.variant_index(name) == null) return null;
        return .{ .ty = (try g.named_ty(st.name)).?, .name = name };
    }

    // `.red` as an enum's value, or a tagged union holding a variant that holds nothing
    fn tag_value(g: *Gen, name: []const u8, t: Ty) Allocator.Error!?Value {
        switch (t) {
            .enumeration => |e| {
                const st = g.find_struct(e);
                const v = st.variants[st.variant_index(name).?];
                return .{ .text = try g.print("{d}", .{v.value}), .ty = t };
            },
            .structure => |u| {
                const st = g.find_struct(u);
                const tmp = try g.slot("literal", t);
                try g.store_tag(st, tmp, st.variant_index(name).?);
                return try g.load(.{ .ptr = tmp, .ty = t, .shared = false });
            },
            else => return null,
        }
    }

    fn store_tag(g: *Gen, st: StructDecl, ptr: []const u8, index: usize) Allocator.Error!void {
        try g.emit("store {s} {d}, ptr {s}", .{ try g.llvm(.{ .int = st.tag.? }), index, try g.tag_ptr(st, ptr) });
    }

    fn tag_ptr(g: *Gen, st: StructDecl, ptr: []const u8) Allocator.Error![]const u8 {
        const at = try g.fresh("t");
        try g.emit("{s} = getelementptr inbounds %\"{s}\", ptr {s}, i32 0, i32 1", .{ at, st.name, ptr });
        return at;
    }

    // Which variant a tagged union holds
    fn tag_of(g: *Gen, v: Value) Allocator.Error!Value {
        const st = g.find_struct(v.ty.structure);
        const r = try g.fresh("t");
        try g.emit("{s} = extractvalue {s} {s}, 1", .{ r, try g.llvm(v.ty), v.text });
        return .{ .text = r, .ty = .{ .int = st.tag.? } };
    }

    fn is_tagged(g: *Gen, t: Ty) bool {
        return t == .structure and g.find_struct(t.structure).kind == .tagged_union;
    }

    fn field_ty(g: *Gen, st: StructDecl, i: usize) Allocator.Error!Ty {
        return try g.ty_of_effects(st.fields[i].effects) orelse i64_ty;
    }

    // As Zig's error unions: the value, and beside it an error code that is 0 for success
    fn return_llvm(g: *Gen, f: *const FnDecl) Allocator.Error![]const u8 {
        const t = try g.ty_of_effects(f.returns) orelse Ty.void;
        if (!f.can_fail()) return g.llvm(t);
        if (t == .void) return "i16";
        return g.print("{{ {s}, i16 }}", .{try g.llvm(t)});
    }

    fn symbol(g: *Gen, f: *const FnDecl) Allocator.Error![]const u8 {
        return if (f.link_name) |name| g.print("@\"{s}\"", .{name}) else g.print("@\"q.{s}\"", .{f.name});
    }

    fn param_list(g: *Gen, f: *const FnDecl, named: bool) Allocator.Error![]const u8 {
        var list: std.ArrayList(u8) = .empty;
        for (f.params, 0..) |p, i| {
            const t = try g.param_ty(p) orelse i64_ty;
            if (i > 0) try list.appendSlice(g.arena, ", ");
            try list.appendSlice(g.arena, try g.llvm(t));
            if (named) try list.appendSlice(g.arena, try g.print(" %p.{s}", .{p.name}));
        }
        return list.items;
    }

    fn extern_decl(g: *Gen, f: *const FnDecl) Allocator.Error!void {
        // The runtime is given the frame that waits, and says whether it must
        if (f.suspends()) return g.out.appendSlice(g.arena, try g.print("declare i1 {s}(ptr{s}{s})\n\n", .{
            try g.symbol(f), if (f.params.len > 0) ", " else "", try g.param_list(f, false),
        }));
        if (!is_c(f)) return g.out.appendSlice(g.arena, try g.print("declare {s} {s}({s})\n\n", .{
            try g.return_llvm(f), try g.symbol(f), try g.param_list(f, false),
        }));
        const sig = try g.c_signature(f);
        const ret_ty = try g.ty_of_effects(f.returns) orelse Ty.void;
        var list: std.ArrayList(u8) = .empty;
        if (sig.ret == .memory) try list.appendSlice(
            g.arena,
            try g.print("ptr sret({s}) align {d}", .{ try g.llvm(ret_ty), (try g.layout(ret_ty)).alignment }),
        );
        for (f.params, sig.params) |p, pass| {
            const t = try g.param_ty(p) orelse i64_ty;
            switch (pass) {
                .direct => try g.c_arg(&list, try g.print("{s}{s}", .{ try g.llvm(t), c_attribute(t) })),
                .memory => try g.c_arg(&list, try g.print("ptr byval({s}) align {d}", .{ try g.llvm(t), (try g.layout(t)).alignment })),
                .parts => |parts| for (parts) |part| try g.c_arg(&list, part),
            }
        }
        try g.out.appendSlice(g.arena, try g.print(
            "declare {s} {s}({s})\n\n",
            .{ try g.c_return(ret_ty, sig.ret), try g.symbol(f), list.items },
        ));
    }

    fn c_arg(g: *Gen, list: *std.ArrayList(u8), arg: []const u8) Allocator.Error!void {
        if (list.items.len > 0) try list.appendSlice(g.arena, ", ");
        try list.appendSlice(g.arena, arg);
    }

    fn c_return(g: *Gen, t: Ty, pass: CPass) Allocator.Error![]const u8 {
        return switch (pass) {
            .direct => g.print("{s}{s}", .{ c_extension(t), try g.llvm(t) }),
            .memory => "void",
            .parts => |parts| if (parts.len == 1) parts[0] else g.print("{{ {s}, {s} }}", .{ parts[0], parts[1] }),
        };
    }

    // A struct is returned in up to two registers of each kind, or written where the caller says,
    // which takes the first integer register
    fn c_signature(g: *Gen, f: *const FnDecl) Allocator.Error!CSignature {
        const ret_ty = try g.ty_of_effects(f.returns) orelse Ty.void;
        var returned: Registers = .{ .int = 2, .sse = 2 };
        const ret = try g.c_pass(ret_ty, &returned);
        var left: Registers = .{ .int = if (ret == .memory) 5 else 6, .sse = 8 };
        const params = try g.arena.alloc(CPass, f.params.len);
        for (f.params, params) |p, *pass| pass.* = try g.c_pass(try g.param_ty(p) orelse i64_ty, &left);
        return .{ .ret = ret, .params = params };
    }

    // A struct of up to 16 bytes goes in registers, one per eightbyte: a float one if all it holds are
    // floats, an integer one otherwise. One that's bigger, or doesn't fit in the registers left, goes in
    // memory.
    fn c_pass(g: *Gen, t: Ty, left: *Registers) Allocator.Error!CPass {
        if (t != .structure) {
            if (t == .float) {
                if (left.sse > 0) left.sse -= 1;
            } else if (t != .void and left.int > 0) left.int -= 1;
            return .direct;
        }
        const l = try g.layout(t);
        if (l.size == 0 or l.size > 16) return .memory;
        var found: std.ArrayList(Scalar) = .empty;
        try g.scalars(t, 0, &found);
        const count = (l.size + 7) / 8;
        var parts: [2][]const u8 = undefined;
        var ints: u8 = 0;
        var sses: u8 = 0;
        for (0..count) |e| {
            const start = e * 8;
            const end = @min(start + 8, l.size);
            var floats: u64 = 0;
            var double = false;
            var integer = false;
            for (found.items) |s| {
                if (s.offset >= end or s.offset + s.size <= start) continue;
                if (!s.float) {
                    integer = true;
                } else if (s.size == 8) double = true else floats += 1;
            }
            if (integer) {
                ints += 1;
                parts[e] = try g.print("i{d}", .{(end - start) * 8});
            } else {
                sses += 1;
                parts[e] = if (double) "double" else if (floats == 2) "<2 x float>" else "float";
            }
        }
        if (ints > left.int or sses > left.sse) return .memory;
        left.int -= ints;
        left.sse -= sses;
        return .{ .parts = try g.arena.dupe([]const u8, parts[0..count]) };
    }

    // As C lays it out: each field after the last, at a multiple of its alignment
    fn layout(g: *Gen, t: Ty) Allocator.Error!Layout {
        return switch (t) {
            // As LLVM has it: up to 128 bits, a power of two of bytes; past that, 16-byte aligned
            .int => |n| blk: {
                const bytes: u64 = (@as(u64, n.bits) + 7) / 8;
                if (bytes > 16) break :blk .{ .size = round_up(bytes, 16), .alignment = 16 };
                const size = std.math.ceilPowerOfTwo(u64, bytes) catch unreachable;
                break :blk .{ .size = size, .alignment = size };
            },
            .float => |bits| .{ .size = bits / 8, .alignment = bits / 8 },
            .boolean => .{ .size = 1, .alignment = 1 },
            .void => .{ .size = 0, .alignment = 1 },
            .ref, .c_pointer => .{ .size = 8, .alignment = 8 },
            .slice, .allocator => .{ .size = 16, .alignment = 8 },
            .optional => |held| if (held.* == .ref) .{ .size = 8, .alignment = 8 } else blk: {
                const inner = try g.layout(held.*);
                break :blk .{ .size = round_up(inner.size + 1, inner.alignment), .alignment = inner.alignment };
            },
            .array => |a| blk: {
                const item = try g.layout(a.item.*);
                break :blk .{ .size = item.size * a.len, .alignment = item.alignment };
            },
            .enumeration => |name| g.layout(.{ .int = g.find_struct(name).tag.? }),
            .structure => |name| blk: {
                const st = g.find_struct(name);
                if (st.kind != .structure) {
                    const payload = try g.payload_layout(st);
                    if (st.kind == .untagged_union) break :blk payload;
                    const tag = try g.layout(.{ .int = st.tag.? });
                    const alignment = @max(payload.alignment, tag.alignment);
                    break :blk .{ .size = round_up(payload.size + tag.size, alignment), .alignment = alignment };
                }
                var size: u64 = 0;
                var alignment: u64 = 1;
                for (0..st.fields.len) |i| {
                    const part = try g.layout(try g.field_ty(st, i));
                    size = round_up(size, part.alignment) + part.size;
                    alignment = @max(alignment, part.alignment);
                }
                break :blk .{ .size = round_up(size, alignment), .alignment = alignment };
            },
        };
    }

    fn scalars(g: *Gen, t: Ty, at: u64, out: *std.ArrayList(Scalar)) Allocator.Error!void {
        switch (t) {
            .structure => |name| {
                const st = g.find_struct(name);
                // Every variant is where the payload is, so C classes them together
                if (st.kind != .structure) {
                    for (st.fields, 0..) |f, i| if (f.effects.len > 0) try g.scalars(try g.field_ty(st, i), at, out);
                    if (st.kind == .tagged_union) {
                        const payload = try g.payload_layout(st);
                        try g.scalars(.{ .int = st.tag.? }, at + payload.size, out);
                    }
                    return;
                }
                var offset = at;
                for (0..st.fields.len) |i| {
                    const ft = try g.field_ty(st, i);
                    const part = try g.layout(ft);
                    offset = round_up(offset, part.alignment);
                    try g.scalars(ft, offset, out);
                    offset += part.size;
                }
            },
            .array => |a| {
                const item = try g.layout(a.item.*);
                for (0..a.len) |i| try g.scalars(a.item.*, at + i * item.size, out);
            },
            else => try out.append(g.arena, .{ .offset = at, .size = (try g.layout(t)).size, .float = t == .float }),
        }
    }

    // A call to C, with each value passed as `c_signature` says
    fn c_call(g: *Gen, f: *const FnDecl, values: []const Value, tys: []const Ty) Allocator.Error!Value {
        const sig = try g.c_signature(f);
        const ret_ty = try g.ty_of_effects(f.returns) orelse Ty.void;
        var args: std.ArrayList(u8) = .empty;
        var into: ?[]const u8 = null;
        if (sig.ret == .memory) {
            into = try g.slot("c", ret_ty);
            try g.c_arg(&args, try g.print("ptr sret({s}) align {d} {s}", .{ try g.llvm(ret_ty), (try g.layout(ret_ty)).alignment, into.? }));
        }
        for (values, tys, sig.params) |v, t, pass| switch (pass) {
            .direct => try g.c_arg(&args, try g.print("{s}{s} {s}", .{ try g.llvm(t), c_attribute(t), v.text })),
            .memory => {
                const s = try g.slot("c", t);
                try g.emit("store {s} {s}, ptr {s}", .{ try g.llvm(t), v.text, s });
                try g.c_arg(&args, try g.print("ptr byval({s}) align {d} {s}", .{ try g.llvm(t), (try g.layout(t)).alignment, s }));
            },
            .parts => |parts| {
                const s = try g.coerced_slot();
                try g.emit("store {s} {s}, ptr {s}", .{ try g.llvm(t), v.text, s });
                for (parts, 0..) |part, i| {
                    const at = try g.fresh("t");
                    try g.emit("{s} = getelementptr inbounds i8, ptr {s}, i64 {d}", .{ at, s, i * 8 });
                    const loaded = try g.fresh("t");
                    try g.emit("{s} = load {s}, ptr {s}", .{ loaded, part, at });
                    try g.c_arg(&args, try g.print("{s} {s}", .{ part, loaded }));
                }
            },
        };
        const name = try g.symbol(f);
        if (ret_ty == .void or sig.ret == .memory) {
            try g.emit("call void {s}({s})", .{ name, args.items });
            if (into) |s| return g.load(.{ .ptr = s, .ty = ret_ty, .shared = false });
            return .{ .text = "", .ty = .void };
        }
        const r = try g.fresh("t");
        const returned = try g.c_return(ret_ty, sig.ret);
        try g.emit("{s} = call {s} {s}({s})", .{ r, returned, name, args.items });
        if (sig.ret == .direct) return .{ .text = r, .ty = ret_ty };
        const s = try g.coerced_slot();
        try g.emit("store {s} {s}, ptr {s}", .{ returned, r, s });
        return g.load(.{ .ptr = s, .ty = ret_ty, .shared = false });
    }

    // Room for a struct as the registers C passes it in, however they're split
    fn coerced_slot(g: *Gen) Allocator.Error![]const u8 {
        g.temp += 1;
        const s = try g.print("%v.coerced.{d}", .{g.temp});
        try g.allocas.appendSlice(g.arena, try g.print("  {s} = alloca [16 x i8], align 16\n", .{s}));
        return s;
    }

    fn begin_function(g: *Gen, f: ?*const FnDecl) void {
        g.self = f;
        g.allocas = .empty;
        g.body = .empty;
        g.locals = .empty;
        g.loops = .empty;
        g.lent = .empty;
        g.temp = 0;
        g.block = "%entry";
        g.ended = false;
        g.lines.end();
    }

    // What a function's definition says of where it's written
    fn described(g: *Gen) Allocator.Error![]const u8 {
        return if (g.lines.scope == 0) "" else g.print(" !dbg !{d}", .{g.lines.scope});
    }

    fn builtin_fn(g: *Gen, f: *const FnDecl) Allocator.Error!void {
        g.begin_function(f);
        const t = try g.item_ty(switch (f.builtin.?) {
            inline else => |name| name,
        }) orelse return;
        if (f.builtin.? == .allocator) return g.allocator_init(f, t.structure);
        if (f.builtin.? == .take or f.builtin.? == .put) return g.slot_fn(f, t);
        if (f.builtin.? == .load or f.builtin.? == .store) return g.message_fn(f, t);
        const size = try g.size_of(t);
        const alignment = try g.align_of(t);
        // The runtime is given the allocator where it is
        g.interface = try g.slot("allocator", .allocator);
        try g.emit("store {{ ptr, ptr }} %p.self, ptr {s}", .{g.interface});
        switch (f.builtin.?) {
            .allocator, .take, .put, .load, .store, .start, .concurrent, .await_call, .cancel, .node, .resource => unreachable,
            .create => {
                const p = try g.allocate(size, alignment, "{ ptr, i16 }", "ptr null");
                try g.store_fields(null, g.find_struct(t.structure), p);
                const r = try g.fresh("t");
                try g.emit("{s} = insertvalue {{ ptr, i16 }} zeroinitializer, ptr {s}, 0", .{ r, p });
                try g.terminate("ret {{ ptr, i16 }} {s}", .{r});
            },
            .destroy => {
                try g.emit("call void @quill_destroy(ptr {s}, ptr %p.value, i64 {s}, i64 {s})", .{ g.interface, size, alignment });
                try g.terminate("ret void", .{});
            },
            // Items start undefined, and the checker makes sure each is written before it's read
            .alloc => {
                try g.unless_empty("%p.len", .slice);
                try g.return_slice(try g.allocate_items(size, alignment, "%p.len"), "%p.len");
            },
            .dupe => {
                const from: Place = .{
                    .ptr = try g.slot("from", .{ .slice = try g.boxed(t) }),
                    .ty = .{ .slice = try g.boxed(t) },
                    .shared = false,
                };
                try g.emit("store {{ ptr, i64 }} %p.items, ptr {s}", .{from.ptr});
                const len = try g.slice_part(from, 1);
                try g.unless_empty(len, .slice);
                const p = try g.allocate_items(size, alignment, len);
                const bytes = try g.fresh("t");
                try g.emit("{s} = mul i64 {s}, {s}", .{ bytes, len, size });
                try g.emit("call void @llvm.memcpy.p0.p0.i64(ptr {s}, ptr {s}, i64 {s}, i1 false)", .{ p, try g.slice_part(from, 0), bytes });
                try g.return_slice(p, len);
            },
            .free => {
                const items: Place = .{
                    .ptr = try g.slot("items", .{ .slice = try g.boxed(t) }),
                    .ty = .{ .slice = try g.boxed(t) },
                    .shared = false,
                };
                try g.emit("store {{ ptr, i64 }} %p.value, ptr {s}", .{items.ptr});
                const len = try g.slice_part(items, 1);
                try g.unless_empty(len, .none);
                const bytes = try g.fresh("t");
                try g.emit("{s} = mul i64 {s}, {s}", .{ bytes, len, size });
                try g.emit("call void @quill_destroy(ptr {s}, ptr {s}, i64 {s}, i64 {s})", .{
                    g.interface,
                    try g.slice_part(items, 0),
                    bytes,
                    alignment,
                });
                try g.terminate("ret void", .{});
            },
            // `items` becomes `len` long, keeping what fits, with the rest undefined; where there's no
            // memory for it, it's left as it was. The old items are freed as `free` would.
            .realloc => {
                const old: Place = .{ .ptr = "%p.items", .ty = .{ .slice = try g.boxed(t) }, .shared = true };
                const old_ptr = try g.slice_part(old, 0);
                const old_len = try g.slice_part(old, 1);
                const to_empty = try g.fresh("empty");
                const grow = try g.fresh("grow");
                const copied = try g.fresh("copied");
                const empty = try g.fresh("t");
                try g.emit("{s} = icmp eq i64 %p.len, 0", .{empty});
                try g.terminate("br i1 {s}, label {s}, label {s}", .{ empty, to_empty, grow });
                try g.label(to_empty);
                try g.terminate("br label {s}", .{copied});
                try g.label(grow);
                const bytes = try g.fresh("t");
                try g.emit("{s} = mul i64 %p.len, {s}", .{ bytes, size });
                const p = try g.fresh("t");
                try g.emit("{s} = call ptr @quill_create(ptr {s}, i64 {s}, i64 {s})", .{ p, g.interface, bytes, alignment });
                const missing = try g.fresh("t");
                try g.emit("{s} = icmp eq ptr {s}, null", .{ missing, p });
                const made = try g.fresh("made");
                const out_of_memory = try g.fresh("oom");
                try g.terminate("br i1 {s}, label {s}, label {s}", .{ missing, out_of_memory, made });
                try g.label(out_of_memory);
                try g.terminate("ret i16 {d}", .{try g.error_code("OutOfMemory")});
                try g.label(made);
                const shorter = try g.fresh("t");
                try g.emit("{s} = icmp ult i64 {s}, %p.len", .{ shorter, old_len });
                const keeping = try g.fresh("t");
                try g.emit("{s} = select i1 {s}, i64 {s}, i64 %p.len", .{ keeping, shorter, old_len });
                const kept_bytes = try g.fresh("t");
                try g.emit("{s} = mul i64 {s}, {s}", .{ kept_bytes, keeping, size });
                try g.emit("call void @llvm.memcpy.p0.p0.i64(ptr {s}, ptr {s}, i64 {s}, i1 false)", .{ p, old_ptr, kept_bytes });
                const from_grow = g.block;
                try g.terminate("br label {s}", .{copied});
                try g.label(copied);
                const items = try g.fresh("t");
                try g.emit("{s} = phi ptr [ null, {s} ], [ {s}, {s} ]", .{ items, to_empty, p, from_grow });
                const had = try g.fresh("t");
                try g.emit("{s} = icmp ne i64 {s}, 0", .{ had, old_len });
                const free_old = try g.fresh("free");
                const done = try g.fresh("done");
                try g.terminate("br i1 {s}, label {s}, label {s}", .{ had, free_old, done });
                try g.label(free_old);
                const old_bytes = try g.fresh("t");
                try g.emit("{s} = mul i64 {s}, {s}", .{ old_bytes, old_len, size });
                try g.emit("call void @quill_destroy(ptr {s}, ptr {s}, i64 {s}, i64 {s})", .{ g.interface, old_ptr, old_bytes, alignment });
                try g.terminate("br label {s}", .{done});
                try g.label(done);
                try g.save(old);
                const with_ptr = try g.fresh("t");
                try g.emit("{s} = insertvalue {{ ptr, i64 }} zeroinitializer, ptr {s}, 0", .{ with_ptr, items });
                const slice = try g.fresh("t");
                try g.emit("{s} = insertvalue {{ ptr, i64 }} {s}, i64 %p.len, 1", .{ slice, with_ptr });
                try g.emit("store {{ ptr, i64 }} {s}, ptr %p.items", .{slice});
                try g.terminate("ret i16 0", .{});
            },
        }
        try g.out.appendSlice(g.arena, try g.print("define {s} {s}({s}) {{\nentry:\n{s}{s}}}\n\n", .{
            try g.return_llvm(f), try g.symbol(f), try g.param_list(f, true), g.allocas.items, g.body.items,
        }));
    }

    // `xs.take(i)` gives item `i` and `xs.put(i, item)` writes it, saving what was there as any write is
    fn slot_fn(g: *Gen, f: *const FnDecl, t: Ty) Allocator.Error!void {
        const items: Place = .{
            .ptr = try g.slot("items", .{ .slice = try g.boxed(t) }),
            .ty = .{ .slice = try g.boxed(t) },
            .shared = false,
        };
        try g.emit("store {{ ptr, i64 }} %p.items, ptr {s}", .{items.ptr});
        try g.check_bounds("%p.i", try g.slice_part(items, 1));
        const at = try g.fresh("t");
        try g.emit("{s} = getelementptr inbounds {s}, ptr {s}, i64 %p.i", .{ at, try g.llvm(t), try g.slice_part(items, 0) });
        if (f.builtin.? == .take) {
            const v = try g.load(.{ .ptr = at, .ty = t, .shared = true });
            try g.terminate("ret {s} {s}", .{ try g.llvm(t), v.text });
        } else {
            try g.save(.{ .ptr = at, .ty = t, .shared = true });
            try g.emit("store {s} %p.item, ptr {s}", .{ try g.llvm(t), at });
            try g.terminate("ret void", .{});
        }
        try g.out.appendSlice(g.arena, try g.print("define {s} {s}({s}) {{\nentry:\n{s}{s}}}\n\n", .{
            try g.return_llvm(f), try g.symbol(f), try g.param_list(f, true), g.allocas.items, g.body.items,
        }));
    }

    // `xs.load(at)` gives the item at `at`, and `xs.store(channel, item)` copies one into memory the runtime
    // gives, or gives null when it has none
    fn message_fn(g: *Gen, f: *const FnDecl, t: Ty) Allocator.Error!void {
        if (f.builtin.? == .load) {
            const v = try g.load(.{ .ptr = "%p.i", .ty = t, .shared = true });
            try g.terminate("ret {s} {s}", .{ try g.llvm(t), v.text });
        } else {
            const at = try g.fresh("t");
            try g.emit("{s} = call ptr @quill_channel_item(ptr %p.i, i64 {s})", .{ at, try g.size_of(t) });
            const missing = try g.fresh("t");
            try g.emit("{s} = icmp eq ptr {s}, null", .{ missing, at });
            const none = try g.fresh("none");
            const some = try g.fresh("some");
            try g.terminate("br i1 {s}, label {s}, label {s}", .{ missing, none, some });
            try g.label(some);
            try g.emit("store {s} %p.item, ptr {s}", .{ try g.llvm(t), at });
            try g.terminate("br label {s}", .{none});
            try g.label(none);
            try g.terminate("ret ptr {s}", .{at});
        }
        try g.out.appendSlice(g.arena, try g.print("define {s} {s}({s}) {{\nentry:\n{s}{s}}}\n\n", .{
            try g.return_llvm(f), try g.symbol(f), try g.param_list(f, true), g.allocas.items, g.body.items,
        }));
    }

    // `Allocator.init(self)`: `self`, and a table of its `alloc`, `resize` and `free`, one for each type
    fn allocator_init(g: *Gen, f: *const FnDecl, t: []const u8) Allocator.Error!void {
        const vtable = try g.print("@\"vtable.{s}\"", .{t});
        if (!g.vtables.contains(t)) {
            try g.vtables.put(g.arena, t, {});
            var methods: [3][]const u8 = undefined;
            for (&methods, [_][]const u8{ "alloc", "resize", "free" }) |*m, name| {
                m.* = try g.symbol(g.find_fn(try g.print("{s}.{s}", .{ t, name })).?);
            }
            try g.strings.appendSlice(g.arena, try g.print(
                "{s} = private unnamed_addr constant {{ ptr, ptr, ptr }} {{ ptr {s}, ptr {s}, ptr {s} }}\n",
                .{
                    vtable, methods[0], methods[1], methods[2],
                },
            ));
        }
        const with_state = try g.fresh("t");
        try g.emit("{s} = insertvalue {{ ptr, ptr }} poison, ptr %p.state, 0", .{with_state});
        const r = try g.fresh("t");
        try g.emit("{s} = insertvalue {{ ptr, ptr }} {s}, ptr {s}, 1", .{ r, with_state, vtable });
        try g.terminate("ret {{ ptr, ptr }} {s}", .{r});
        try g.out.appendSlice(g.arena, try g.print("define {s} {s}({s}) {{\nentry:\n{s}{s}}}\n\n", .{
            try g.return_llvm(f), try g.symbol(f), try g.param_list(f, true), g.allocas.items, g.body.items,
        }));
    }

    // As in Zig, no items take no memory, so the allocator isn't asked: an empty slice is returned, or
    // nothing is freed
    fn unless_empty(g: *Gen, len: []const u8, gives: enum { slice, none }) Allocator.Error!void {
        const empty = try g.fresh("t");
        try g.emit("{s} = icmp eq i64 {s}, 0", .{ empty, len });
        const nothing = try g.fresh("empty");
        const some = try g.fresh("some");
        try g.terminate("br i1 {s}, label {s}, label {s}", .{ empty, nothing, some });
        try g.label(nothing);
        switch (gives) {
            .slice => try g.return_slice("null", "0"),
            .none => try g.terminate("ret void", .{}),
        }
        try g.label(some);
    }

    // Fails with `OutOfMemory`, returning `failed` beside the error
    fn allocate(g: *Gen, size: []const u8, alignment: []const u8, ret: []const u8, failed: []const u8) Allocator.Error![]const u8 {
        const p = try g.fresh("t");
        try g.emit("{s} = call ptr @quill_create(ptr {s}, i64 {s}, i64 {s})", .{ p, g.interface, size, alignment });
        const missing = try g.fresh("t");
        try g.emit("{s} = icmp eq ptr {s}, null", .{ missing, p });
        const made = try g.fresh("made");
        const out_of_memory = try g.fresh("oom");
        try g.terminate("br i1 {s}, label {s}, label {s}", .{ missing, out_of_memory, made });
        try g.label(out_of_memory);
        try g.terminate("ret {s} {{ {s}, i16 {d} }}", .{ ret, failed, try g.error_code("OutOfMemory") });
        try g.label(made);
        return p;
    }

    fn allocate_items(g: *Gen, size: []const u8, alignment: []const u8, len: []const u8) Allocator.Error![]const u8 {
        const bytes = try g.fresh("t");
        try g.emit("{s} = mul i64 {s}, {s}", .{ bytes, len, size });
        return g.allocate(bytes, alignment, "{ { ptr, i64 }, i16 }", "{ ptr, i64 } zeroinitializer");
    }

    fn return_slice(g: *Gen, items: []const u8, len: []const u8) Allocator.Error!void {
        const with_ptr = try g.fresh("t");
        try g.emit("{s} = insertvalue {{ {{ ptr, i64 }}, i16 }} zeroinitializer, ptr {s}, 0, 0", .{ with_ptr, items });
        const r = try g.fresh("t");
        try g.emit("{s} = insertvalue {{ {{ ptr, i64 }}, i16 }} {s}, i64 {s}, 0, 1", .{ r, with_ptr, len });
        try g.terminate("ret {{ {{ ptr, i64 }}, i16 }} {s}", .{r});
    }

    fn function(g: *Gen, node: ts.Node, owner: ?[]const u8) Allocator.Error!void {
        const name = g.text(node.childByFieldName("name").?);
        const qualified = if (owner) |o| try g.print(
            "{s}.{s}",
            .{ o, name },
        ) else try g.modules.of(node).qualify(
            g.arena,
            name,
        );
        // A generic function has no code of its own, only its copies
        const f = g.find_fn(qualified) orelse return;
        try g.compile(node, f, qualified);
    }

    fn compile(g: *Gen, node: ts.Node, f: *const FnDecl, qualified: []const u8) Allocator.Error!void {
        // A definition only exists at compile time
        if (f.compile_time()) return;
        g.begin_function(f);
        try g.lines.begin(g.arena, f.name, g.modules.of(node).path, node);
        const ret = try g.return_llvm(f);
        g.ret_slot = if (eql(ret, "void")) null else "%ret";
        if (g.ret_slot) |r| try g.allocas.appendSlice(g.arena, try g.print("  {s} = alloca {s}\n", .{ r, ret }));

        if (f.suspends()) try g.begin_coroutine(ret);

        g.aliases = .{};
        try g.aliases.note(g.arena, g.program.fns, f.body orelse &.{});

        for (f.params) |p| {
            const t = try g.param_ty(p) orelse {
                try g.report(node, "the parameter `{s}` has a type that can't be compiled yet", .{p.name});
                continue;
            };
            try g.emit("store {s} %p.{s}, ptr {s}", .{ try g.llvm(t), p.name, try g.new_local(p.name, t) });
        }
        if (try g.ty_of_effects(f.returns) == null and f.returns.len > 0) {
            try g.report(node, "the return type of `{s}` can't be compiled yet", .{qualified});
        }
        // Nothing before this is from a line, so a breakpoint on the function stops at its first statement
        const body = node.childByFieldName("body").?;
        try g.block_stmts(body);
        // Like C, it returns from its closing brace
        const end = body.endPoint();
        if (g.lines.function != null) try g.lines.move(g.arena, .{ .row = end.row, .column = end.column - 1 });
        if (!g.ended) {
            if (eql(ret, "void")) try g.return_with(null) else if (eql(ret, "i16")) try g.return_with("0") else try g.terminate(
                "unreachable",
                .{},
            );
        }

        if (f.starts and f.can_fail() and f.suspends()) try g.end_started();

        // Every return comes through here, so what was lent out is forgotten on every way out
        try g.label("%exit");
        for (g.lent.keys(), g.lent.values()) |s, t| {
            try g.emit("call void @quill_forget(ptr {s}, i64 {s})", .{ s, try g.size_of(t) });
        }
        if (f.suspends()) return g.end_coroutine(try g.symbol(f), try g.param_list(f, true), ret);
        if (g.ret_slot) |r| {
            const v = try g.fresh("t");
            try g.emit("{s} = load {s}, ptr {s}", .{ v, ret, r });
            try g.terminate("ret {s} {s}", .{ ret, v });
        } else try g.terminate("ret void", .{});

        try g.out.appendSlice(g.arena, try g.print("define {s} {s}({s}){s} {{\nentry:\n{s}{s}}}\n\n", .{
            ret, try g.symbol(f), try g.param_list(f, true), try g.described(), g.allocas.items, g.body.items,
        }));
    }

    // A suspending function is a coroutine: called, it runs until it ends or waits, and gives its frame.
    // What it returns goes where its caller said, and its link says who to resume when it ends, if the
    // caller is waiting for it by then. Each place it waits is saved before the runtime hears of it, since
    // from then on another thread may resume it.
    fn begin_coroutine(g: *Gen, ret: []const u8) Allocator.Error!void {
        const recurses = g.self.?.recurses;
        g.coroutines = true;
        try g.emit("%coro.id = call token @llvm.coro.id(i32 0, ptr null, ptr null, ptr null)", .{});
        try g.emit("%coro.size = call i64 @llvm.coro.size.i64()", .{});
        try g.emit("%coro.memory = call ptr @quill_frame(i64 %coro.size, i1 {s})", .{if (recurses) "true" else "false"});
        if (recurses) {
            const none = try g.fresh("t");
            try g.emit("{s} = icmp eq ptr %coro.memory, null", .{none});
            const framed = try g.fresh("framed");
            const unframed = try g.fresh("unframed");
            try g.terminate("br i1 {s}, label {s}, label {s}", .{ none, unframed, framed });
            // It ends at once, failing
            try g.label(unframed);
            const code = try g.print("{d}", .{try g.error_code("OutOfMemory")});
            var failed = code;
            if (!eql(ret, "i16")) {
                failed = try g.fresh("t");
                try g.emit("{s} = insertvalue {s} zeroinitializer, i16 {s}, 1", .{ failed, ret, code });
            }
            try g.emit("store {s} {s}, ptr %coro.out", .{ ret, failed });
            try g.emit("call void @quill_finished(ptr %coro.link)", .{});
            try g.terminate("ret ptr null", .{});
            try g.label(framed);
        }
        try g.emit("%coro.frame = call ptr @llvm.coro.begin(token %coro.id, ptr %coro.memory)", .{});
        if (!recurses) return;
        const point = try g.save_here();
        const must = try g.fresh("t");
        try g.emit("{s} = call i1 @quill_descend(ptr %coro.frame)", .{must});
        try g.wait(point, must, try g.fresh("run"));
    }

    fn end_coroutine(g: *Gen, symbol_text: []const u8, params: []const u8, ret: []const u8) Allocator.Error!void {
        if (g.ret_slot) |r| {
            const v = try g.fresh("t");
            try g.emit("{s} = load {s}, ptr {s}", .{ v, ret, r });
            try g.emit("store {s} {s}, ptr %coro.out", .{ ret, v });
        }
        const point = try g.save_here();
        try g.emit("call void @quill_finished(ptr %coro.link)", .{});
        const last = try g.fresh("t");
        try g.emit("{s} = call i8 @llvm.coro.suspend(token {s}, i1 true)", .{ last, point });
        try g.terminate("switch i8 {s}, label %coro.end [ i8 0, label %coro.after i8 1, label %coro.cleanup ]", .{last});
        // Nothing resumes a call that has ended
        try g.label("%coro.after");
        try g.terminate("unreachable", .{});
        try g.label("%coro.cleanup");
        const memory = try g.fresh("t");
        try g.emit("{s} = call ptr @llvm.coro.free(token %coro.id, ptr %coro.frame)", .{memory});
        try g.emit("call void @quill_unframe(ptr {s})", .{memory});
        try g.terminate("br label %coro.end", .{});
        try g.label("%coro.end");
        try g.emit("call void @llvm.coro.end(ptr %coro.frame, i1 false, token none)", .{});
        try g.terminate("ret ptr %coro.frame", .{});

        try g.out.appendSlice(g.arena, try g.print(
            "define ptr {s}({s}{s}ptr %coro.out, ptr %coro.link) presplitcoroutine{s} {{\nentry:\n{s}{s}}}\n\n",
            .{
                symbol_text, params, if (params.len > 0) ", " else "", try g.described(), g.allocas.items, g.body.items,
            },
        ));
    }

    // A started call's future is memory from the runtime: the link the call ends through, its frame, and
    // what it returns, past `future_out`
    const future_frame = 32;
    const future_out = 80;

    // `io.async(f, ...)`: the call starts with a log of its own, in a frame that hands itself to the `Io`
    // before it runs, so it runs where the `Io` puts it. For `io.concurrent`, an `Io` that can't run it
    // alongside gives no future, and the call fails.
    fn start_future(g: *Gen, p: Prepared, concurrent: bool) Allocator.Error![]const u8 {
        const runs = g.find_fn(switch (p.f.builtin.?) {
            .start, .concurrent => |name| name,
            else => unreachable,
        }).?;
        const ret = try g.return_llvm(runs);
        const runtime = try g.fresh("t");
        try g.emit("{s} = extractvalue {s} {s}, 0", .{ runtime, try g.llvm(p.tys[0]), p.values[0].text });
        const size = if (eql(ret, "void")) "0" else try g.print("ptrtoint (ptr getelementptr ({s}, ptr null, i32 1) to i64)", .{ret});
        const future = try g.fresh("future");
        try g.emit("{s} = call ptr @quill_future(ptr {s}, i64 {s}, i1 {}, i1 {})", .{ future, runtime, size, concurrent, runs.can_fail() });
        var args: std.ArrayList(u8) = .empty;
        for (p.values[1..], p.tys[1..]) |v, t| try args.appendSlice(g.arena, try g.print(", {s} {s}", .{ try g.llvm(t), v.text }));
        var unavailable: []const u8 = "";
        var from_none: []const u8 = "";
        const done = try g.fresh("started");
        if (concurrent) {
            const ok = try g.fresh("t");
            try g.emit("{s} = icmp ne ptr {s}, null", .{ ok, future });
            const go = try g.fresh("concurrent");
            const none = try g.fresh("unavailable");
            try g.terminate("br i1 {s}, label {s}, label {s}", .{ ok, go, none });
            try g.label(none);
            unavailable = try g.fresh("t");
            try g.emit("{s} = insertvalue {s} zeroinitializer, i16 {d}, 1", .{ unavailable, p.ret, try g.error_code("ConcurrencyUnavailable") });
            from_none = g.block;
            try g.terminate("br label {s}", .{done});
            try g.label(go);
        }
        const out = try g.fresh("t");
        try g.emit("{s} = getelementptr i8, ptr {s}, i64 {d}", .{ out, future, future_out });
        try g.emit("call void @quill_start_task(ptr {s})", .{future});
        try g.calling(true);
        const frame = try g.fresh("frame");
        try g.emit("{s} = call ptr @\"quill.async.{s}\"(ptr {s}{s}, ptr {s}, ptr {s})", .{ frame, runs.name, runtime, args.items, out, future });
        try g.emit("call void @quill_back(ptr {s})", .{future});
        const at = try g.fresh("t");
        try g.emit("{s} = getelementptr i8, ptr {s}, i64 {d}", .{ at, future, future_frame });
        try g.emit("store ptr {s}, ptr {s}", .{ frame, at });
        const value = try g.fresh("t");
        const inner = try g.llvm(p.ret_ty);
        try g.emit("{s} = insertvalue {s} poison, ptr {s}, 0", .{ value, inner, future });
        if (!concurrent) return value;
        const given = try g.fresh("t");
        try g.emit("{s} = insertvalue {s} zeroinitializer, {s} {s}, 0", .{ given, p.ret, inner, value });
        const from_started = g.block;
        try g.terminate("br label {s}", .{done});
        try g.label(done);
        const r = try g.fresh("t");
        try g.emit("{s} = phi {s} [ {s}, {s} ], [ {s}, {s} ]", .{ r, p.ret, given, from_started, unavailable, from_none });
        return r;
    }

    // `f.await()`: waits for the started call, then takes what it did as the caller's, or undoes it when
    // it failed, and gives what it returned. `cancel` does the same, since no wait can fail yet.
    fn await_future(g: *Gen, node: ts.Node, p: Prepared) Allocator.Error!?[]const u8 {
        if (!g.self.?.suspends()) {
            try g.report(node, "`{s}` waits, so only a suspending function can call it", .{p.f.name});
            return null;
        }
        const runs = g.find_fn(switch (p.f.builtin.?) {
            .await_call, .cancel => |name| name,
            else => unreachable,
        }).?;
        const ret = try g.return_llvm(runs);
        const future = try g.fresh("future");
        try g.emit("{s} = extractvalue {s} {s}, 0", .{ future, try g.llvm(p.tys[0]), p.values[0].text });
        if (p.f.builtin.? == .cancel and runs.can_fail()) try g.emit("call void @quill_cancel(ptr {s})", .{future});
        const point = try g.save_here();
        try g.wait(point, try g.must_wait(future), try g.fresh("ended"));
        var r: ?[]const u8 = null;
        if (!eql(ret, "void")) {
            const out = try g.fresh("t");
            try g.emit("{s} = getelementptr i8, ptr {s}, i64 {d}", .{ out, future, future_out });
            const v = try g.fresh("t");
            try g.emit("{s} = load {s}, ptr {s}", .{ v, ret, out });
            r = v;
        }
        try g.destroy_future(future);
        const code = if (runs.can_fail()) try g.code_in(ret, r.?) else "0";
        try g.emit("call void @quill_awaited(ptr {s}, i16 {s})", .{ future, code });
        return r;
    }

    // A call that fails first ends the calls it started and hasn't awaited, latest first, and undoes them
    fn end_started(g: *Gen) Allocator.Error!void {
        try g.label("%failing");
        try g.emit("call void @quill_cancel_started()", .{});
        try g.terminate("br label %failing.next", .{});
        try g.label("%failing.next");
        const future = try g.fresh("future");
        try g.emit("{s} = call ptr @quill_started()", .{future});
        const none = try g.fresh("t");
        try g.emit("{s} = icmp eq ptr {s}, null", .{ none, future });
        const running = try g.fresh("running");
        try g.terminate("br i1 {s}, label %exit, label {s}", .{ none, running });
        try g.label(running);
        const point = try g.save_here();
        try g.wait(point, try g.must_wait(future), try g.fresh("ended"));
        try g.destroy_future(future);
        try g.emit("call void @quill_end_started(ptr {s})", .{future});
        try g.terminate("br label %failing.next", .{});
    }

    fn destroy_future(g: *Gen, future: []const u8) Allocator.Error!void {
        const frame = try g.fresh("frame");
        try g.emit("{s} = call ptr @quill_ended_frame(ptr {s})", .{ frame, future });
        const none = try g.fresh("t");
        try g.emit("{s} = icmp eq ptr {s}, null", .{ none, frame });
        const some = try g.fresh("frame.left");
        const after = try g.fresh("frame.gone");
        try g.terminate("br i1 {s}, label {s}, label {s}", .{ none, after, some });
        try g.label(some);
        try g.emit("call void @llvm.coro.destroy(ptr {s})", .{frame});
        try g.terminate("br label {s}", .{after});
        try g.label(after);
    }

    // The call a future runs: it hands its frame to the `Io` first, so the caller goes on, and the call
    // runs where the `Io` resumes it
    fn async_wrapper(g: *Gen, f: *const FnDecl) Allocator.Error!void {
        const w = try g.arena.create(FnDecl);
        w.* = .{
            .name = f.name,
            .params = f.params,
            .returns = f.returns,
            .effects = &.{.{ .name = "suspends" }},
            .body = &.{},
        };
        g.begin_function(w);
        try g.lines.begin_made(g.arena, "async", f);
        const ret = try g.return_llvm(f);
        g.ret_slot = if (eql(ret, "void")) null else "%ret";
        if (g.ret_slot) |r| try g.allocas.appendSlice(g.arena, try g.print("  {s} = alloca {s}\n", .{ r, ret }));
        try g.begin_coroutine(ret);
        const point = try g.save_here();
        const must = try g.fresh("t");
        try g.emit("{s} = call i1 @quill_yield(ptr %coro.frame, ptr %quill.runtime)", .{must});
        try g.wait(point, must, try g.fresh("run"));
        const args = try g.param_list(f, true);
        const r: ?[]const u8 = if (f.suspends()) try g.awaited_call(f, ret, args) else if (eql(ret, "void")) blk: {
            try g.emit("call void {s}({s})", .{ try g.symbol(f), args });
            break :blk null;
        } else blk: {
            const v = try g.fresh("t");
            try g.emit("{s} = call {s} {s}({s})", .{ v, ret, try g.symbol(f), args });
            break :blk v;
        };
        if (g.ret_slot) |slot_name| try g.emit("store {s} {s}, ptr {s}", .{ ret, r.?, slot_name });
        if (f.sends) try g.emit(
            "call void @quill_succeeded(ptr %coro.link, i16 {s})",
            .{if (f.can_fail()) try g.code_in(ret, r.?) else "0"},
        );
        try g.terminate("br label %exit", .{});
        try g.label("%exit");
        const params = try g.param_list(f, true);
        try g.end_coroutine(
            try g.print("@\"quill.async.{s}\"", .{f.name}),
            try g.print("ptr %quill.runtime{s}{s}", .{ if (params.len > 0) ", " else "", params }),
            ret,
        );
    }

    // Where a suspending call puts what it returns
    fn result_slot(g: *Gen, ret: []const u8) Allocator.Error![]const u8 {
        if (eql(ret, "void")) return "null";
        g.temp += 1;
        const out = try g.print("%v.result.{d}", .{g.temp});
        try g.allocas.appendSlice(g.arena, try g.print("  {s} = alloca {s}\n", .{ out, ret }));
        return out;
    }

    // Who a suspending call resumes when it ends, for the runtime
    fn link_slot(g: *Gen) Allocator.Error![]const u8 {
        g.temp += 1;
        const link = try g.print("%v.link.{d}", .{g.temp});
        try g.allocas.appendSlice(g.arena, try g.print("  {s} = alloca {{ ptr, ptr, ptr, i32 }}\n", .{link}));
        return link;
    }

    // Waits if `must` says so, from the place `point` saved, until the runtime resumes this call, which
    // then goes on at `then`
    fn wait(g: *Gen, point: []const u8, must: []const u8, then: []const u8) Allocator.Error!void {
        const waits = try g.fresh("wait");
        try g.terminate("br i1 {s}, label {s}, label {s}", .{ must, waits, then });
        try g.label(waits);
        const s = try g.fresh("t");
        try g.emit("{s} = call i8 @llvm.coro.suspend(token {s}, i1 false)", .{ s, point });
        try g.terminate("switch i8 {s}, label %coro.end [ i8 0, label {s} i8 1, label %coro.cleanup ]", .{ s, then });
        try g.label(then);
    }

    fn save_here(g: *Gen) Allocator.Error![]const u8 {
        const point = try g.fresh("save");
        try g.emit("{s} = call token @llvm.coro.save(ptr %coro.frame)", .{point});
        return point;
    }

    // Whether this call must wait for the one `link` is for
    fn must_wait(g: *Gen, link: []const u8) Allocator.Error![]const u8 {
        const must = try g.fresh("t");
        try g.emit("{s} = call i1 @quill_wait(ptr {s}, ptr %coro.frame)", .{ must, link });
        return must;
    }

    // Calls a suspending function and waits for it, giving what it returned as a plain call would. One
    // that waits on the runtime's account, like `std.io.sleep`, is told which frame to resume.
    fn awaited(g: *Gen, node: ts.Node, f: *const FnDecl, ret: []const u8, args: []const u8) Allocator.Error!?[]const u8 {
        if (!g.self.?.suspends()) {
            try g.report(node, "`{s}` suspends, so only a suspending function can call it", .{f.name});
            return null;
        }
        const resumed = try g.fresh("resumed");
        if (f.body == null) {
            if (!eql(ret, "void")) {
                try g.unsupported(node, "a wait that gives a value");
                return null;
            }
            const point = try g.save_here();
            const must = try g.fresh("t");
            try g.emit("{s} = call i1 {s}(ptr %coro.frame{s}{s})", .{ must, try g.symbol(f), if (args.len > 0) ", " else "", args });
            try g.wait(point, must, resumed);
            return null;
        }
        return g.awaited_call(f, ret, args);
    }

    // Where the suspending call that comes next is made, for a panic in it to say
    fn calling(g: *Gen, started: bool) Allocator.Error!void {
        if (!g.lines.on) return;
        const caller = if (started) "null" else "%coro.frame";
        const node = g.lines.function orelse return g.emit("call void @quill_calling(ptr null, ptr {s})", .{caller});
        const at = g.lines.at.?;
        const name = try g.constant_text(g.self.?.name);
        const path = try g.constant_text(g.modules.of(node).path);
        const dir = try g.constant_text(g.lines.dir);
        g.string_count += 1;
        const site = try g.print("@site.{d}", .{g.string_count});
        const site_ty = "{ " ++ text_ty ++ ", " ++ text_ty ++ ", " ++ text_ty ++ ", i32, i32, i1 }";
        try g.strings.appendSlice(g.arena, try g.print(
            "{s} = private unnamed_addr constant {s} {{ {s}, {s}, {s}, i32 {d}, i32 {d}, i1 {} }}\n",
            .{ site, site_ty, name, path, dir, at.line, at.column, started },
        ));
        try g.emit("call void @quill_calling(ptr {s}, ptr {s})", .{ site, caller });
    }

    // Calls a suspending function that has a body, and waits for it to end
    fn awaited_call(g: *Gen, f: *const FnDecl, ret: []const u8, args: []const u8) Allocator.Error!?[]const u8 {
        const out = try g.result_slot(ret);
        const link = try g.link_slot();
        try g.emit("call void @quill_link(ptr {s})", .{link});
        try g.calling(false);
        const frame = try g.fresh("frame");
        try g.emit("{s} = call ptr {s}({s}{s}ptr {s}, ptr {s})", .{ frame, try g.symbol(f), args, if (args.len > 0) ", " else "", out, link });
        return g.await_ended(f, ret, .{ .out = out, .link = link, .frame = frame });
    }

    // Waits for a call to end, if it hasn't, frees its frame, and gives what it returned
    fn await_ended(g: *Gen, f: *const FnDecl, ret: []const u8, call_made: Running) Allocator.Error!?[]const u8 {
        const point = try g.save_here();
        try g.wait(point, try g.must_wait(call_made.link), try g.fresh("resumed"));
        var r: ?[]const u8 = null;
        if (!eql(ret, "void")) {
            const v = try g.fresh("t");
            try g.emit("{s} = load {s}, ptr {s}", .{ v, ret, call_made.out });
            r = v;
        }
        if (!f.recurses) {
            try g.emit("call void @llvm.coro.destroy(ptr {s})", .{call_made.frame});
            return r;
        }
        // It has no frame when there was no memory for one
        const none = try g.fresh("t");
        try g.emit("{s} = icmp eq ptr {s}, null", .{ none, call_made.frame });
        const framed = try g.fresh("framed");
        const freed = try g.fresh("freed");
        try g.terminate("br i1 {s}, label {s}, label {s}", .{ none, freed, framed });
        try g.label(framed);
        try g.emit("call void @llvm.coro.destroy(ptr {s})", .{call_made.frame});
        try g.terminate("br label {s}", .{freed});
        try g.label(freed);
        return r;
    }

    // In the entry block, so loops don't grow the stack
    fn slot(g: *Gen, prefix: []const u8, t: Ty) Allocator.Error![]const u8 {
        g.temp += 1;
        const s = try g.print("%v.{s}.{d}", .{ prefix, g.temp });
        try g.allocas.appendSlice(g.arena, try g.print("  {s} = alloca {s}\n", .{ s, try g.llvm(t) }));
        return s;
    }

    fn new_local(g: *Gen, name: []const u8, t: Ty) Allocator.Error![]const u8 {
        const s = try g.slot(name, t);
        try g.locals.put(g.arena, name, .{ .slot = s, .ty = t });
        return s;
    }

    fn return_with(g: *Gen, value: ?[]const u8) Allocator.Error!void {
        if (value) |v| try g.emit("store {s} {s}, ptr {s}", .{ try g.return_llvm(g.self.?), v, g.ret_slot.? });
        try g.terminate("br label %exit", .{});
    }

    // A suspending `main` is run by the runtime until nothing is left to run, by which time it has ended
    fn entry_point(g: *Gen) Allocator.Error!void {
        const f = g.find_fn("main") orelse return;
        const t = try g.ty_of_effects(f.returns) orelse Ty.void;
        const ret = try g.return_llvm(f);
        var code: []const u8 = "0";
        var args: std.ArrayList(u8) = .empty;
        g.begin_function(null);
        try g.lines.begin_made(g.arena, "start", f);
        const from = if (g.lines.at) |at| try g.print(", !dbg !{d}", .{at.id}) else "";
        try g.out.appendSlice(g.arena, try g.print("define i32 @main(){s} {{\nentry:\n", .{try g.described()}));
        for (f.params) |p| {
            const pt = try g.param_ty(p) orelse continue;
            if (args.items.len > 0) try args.appendSlice(g.arena, ", ");
            if (pt == .allocator) {
                try g.out.appendSlice(g.arena, "  %interface = call ptr @quill_heap()\n  %heap = load { ptr, ptr }, ptr %interface\n");
                try args.appendSlice(g.arena, "{ ptr, ptr } %heap");
            } else {
                const io = try g.llvm(pt);
                try g.out.appendSlice(
                    g.arena,
                    try g.print("  %runtime = call ptr @quill_io_default()\n  %io = insertvalue {s} poison, ptr %runtime, 0\n", .{io}),
                );
                try args.appendSlice(g.arena, try g.print("{s} %io", .{io}));
            }
        }
        if (f.suspends()) {
            try g.out.appendSlice(
                g.arena,
                "  call void @quill_start(ptr @\"quill.resume\", ptr @\"quill.destroy\")\n  %link = alloca { ptr, ptr, ptr, i32 }\n  call void @quill_link(ptr %link)\n",
            );
            const out = if (eql(ret, "void")) "null" else "%out";
            if (!eql(ret, "void")) try g.out.appendSlice(g.arena, try g.print("  %out = alloca {s}\n", .{ret}));
            try g.out.appendSlice(g.arena, try g.print(
                "  %frame = call ptr @\"q.main\"({s}{s}ptr {s}, ptr %link){s}\n  call void @quill_run(ptr %link)\n" ++
                    "  %done = call i1 @llvm.coro.done(ptr %frame)\n  br i1 %done, label %ended, label %stuck\n" ++
                    "stuck:\n  call void @quill_stuck()\n  unreachable\nended:\n  call void @llvm.coro.destroy(ptr %frame)\n",
                .{ args.items, if (args.items.len > 0) ", " else "", out, from },
            ));
            if (!eql(ret, "void")) try g.out.appendSlice(g.arena, try g.print("  %r = load {s}, ptr %out\n", .{ret}));
        } else if (eql(ret, "void")) {
            try g.out.appendSlice(g.arena, try g.print("  call void @\"q.main\"({s}){s}\n", .{ args.items, from }));
        } else {
            try g.out.appendSlice(g.arena, try g.print("  %r = call {s} @\"q.main\"({s}){s}\n", .{ ret, args.items, from }));
        }
        if (t == .int) {
            const v = if (f.can_fail()) "%v" else "%r";
            if (f.can_fail()) try g.out.appendSlice(g.arena, try g.print("  %v = extractvalue {s} %r, 0\n", .{ret}));
            // The exit code is a C `int`
            const n = t.int;
            const resize = if (n.bits > 32) "trunc" else if (n.signed) "sext" else "zext";
            code = v;
            if (n.bits != 32) {
                try g.out.appendSlice(g.arena, try g.print("  %value = {s} i{d} {s} to i32\n", .{ resize, n.bits, v }));
                code = "%value";
            }
        }
        if (f.can_fail()) {
            const e = if (t == .void) "%r" else "%e";
            if (t != .void) try g.out.appendSlice(g.arena, try g.print("  %e = extractvalue {s} %r, 1\n", .{ret}));
            try g.out.appendSlice(g.arena, try g.print(
                "  %failed = icmp ne i16 {s}, 0\n  br i1 %failed, label %fails, label %exits\n" ++
                    "fails:\n  call void @quill_main_failed(ptr @\"quill.errors\", i16 {s})\n  br label %exits\n" ++
                    "exits:\n  %code = select i1 %failed, i32 1, i32 {s}\n",
                .{ e, e, code },
            ));
            code = "%code";
        }
        try g.out.appendSlice(g.arena, try g.print("  call void @quill_exit()\n  ret i32 {s}\n}}\n", .{code}));
        if (f.suspends()) try g.out.appendSlice(
            g.arena,
            "\ndefine void @\"quill.resume\"(ptr %frame) {\nentry:\n  call void @llvm.coro.resume(ptr %frame)\n  ret void\n}\n" ++
                "\ndefine void @\"quill.destroy\"(ptr %frame) {\nentry:\n  call void @llvm.coro.destroy(ptr %frame)\n  ret void\n}\n",
        );
    }

    // Calls to suspending functions written one after another start together when none can affect
    // another, and are waited for in order before what comes after them
    fn block_stmts(g: *Gen, node: ts.Node) Allocator.Error!void {
        var run: std.ArrayList(Member) = .empty;
        var i: u32 = 0;
        while (node.namedChild(i)) |s| : (i += 1) {
            if (kind(s) == .comment) continue;
            if (try g.member_of(s)) |m| {
                if (!g.affects(run.items, m)) {
                    try run.append(g.arena, m);
                    continue;
                }
                try g.run_calls(run.items);
                run.clearRetainingCapacity();
                try run.append(g.arena, m);
                continue;
            }
            try g.run_calls(run.items);
            run.clearRetainingCapacity();
            try g.statement(s);
        }
        try g.run_calls(run.items);
    }

    // A call statement that can start before the ones before it end: to a suspending function, passed
    // on with `try` or unable to fail, with nothing that could alias the memory it changes unaccounted for
    fn member_of(g: *Gen, node: ts.Node) Allocator.Error!?Member {
        const self = g.self orelse return null;
        if (!self.suspends()) return null;
        var declares: ?[]const u8 = null;
        var declared: Ty = .void;
        const written = switch (kind(node)) {
            .expression_statement => node.namedChild(0).?,
            .declaration => blk: {
                const value = node.childByFieldName("value") orelse return null;
                const name_node = node.childByFieldName("name").?;
                const effects = for (self.locals) |l| {
                    if (l.at == name_node.startByte()) break l.effects;
                } else return null;
                declared = try g.ty_of_effects(effects) orelse return null;
                declares = g.text(name_node);
                break :blk value;
            },
            else => return null,
        };
        const on_error: OnError = if (kind(written) == .try_expression) .propagate else .cannot_fail;
        const call_node = if (on_error == .propagate) written.childByFieldName("value").? else written;
        if (kind(call_node) != .call_expression) return null;
        const callee_node = call_node.childByFieldName("function").?;
        const key = try lower.call_key(g.arena, self.name, g.modules.of(call_node).path, call_node.startByte());
        const instance = g.program.instance_calls.get(key);
        const name = if (instance) |made| made.name else if (try g.resolved(callee_node)) |found| switch (found) {
            .function => |n| n,
            else => return null,
        } else return null;
        const f = g.find_fn(name) orelse return null;
        if (!f.suspends() or f.body == null or f.snapshots() or f.undo() != null or f.futures) return null;
        if (f.can_fail() != (on_error == .propagate)) return null;
        if (declares != null and !same(declared, try g.ty_of_effects(f.returns) orelse return null)) return null;

        var uses: std.ArrayList([]const u8) = .empty;
        var changes: std.ArrayList([]const u8) = .empty;
        var given: std.ArrayList(ts.Node) = .empty;
        const arg_nodes = call_node.childByFieldName("arguments").?;
        var n: u32 = 0;
        var ordinal: usize = 0;
        for (f.params) |p| {
            while (arg_nodes.namedChild(n)) |a| : (n += 1) {
                if (kind(a) == .comment) continue;
                if (instance) |made| if (std.mem.indexOfScalar(usize, made.types, ordinal) != null) {
                    ordinal += 1;
                    continue;
                };
                break;
            }
            const a = arg_nodes.namedChild(n) orelse return null;
            n += 1;
            ordinal += 1;
            if (calls_inside(a) or c_pointer_param(p)) return null;
            try given.append(g.arena, a);
            const before = uses.items.len;
            try g.names_in(a, &uses);
            if (try g.changes_through(p)) try changes.appendSlice(g.arena, uses.items[before..]);
        }
        return .{
            .node = node,
            .call = call_node,
            .on_error = on_error,
            .f = f,
            .declares = declares,
            .declared = declared,
            .uses = uses.items,
            .changes = changes.items,
            .given = given.items,
        };
    }

    // What an argument names, each as the names it may be the same memory as
    fn names_in(g: *Gen, node: ts.Node, out: *std.ArrayList([]const u8)) Allocator.Error!void {
        const before = out.items.len;
        try g.raw_names(node, out);
        for (out.items[before..]) |*x| x.* = g.aliases.find(x.*);
    }

    fn raw_names(g: *Gen, node: ts.Node, out: *std.ArrayList([]const u8)) Allocator.Error!void {
        switch (kind(node)) {
            .identifier, .self => return out.append(g.arena, g.text(node)),
            .field_expression => return g.raw_names(node.childByFieldName("value").?, out),
            .enum_literal => return,
            else => {},
        }
        var i: u32 = 0;
        while (node.namedChild(i)) |child| : (i += 1) try g.raw_names(child, out);
    }

    // Whether a parameter lets the call change what it's given, or keep it: through a `&` it only reads
    fn changes_through(g: *Gen, p: syntax.Param) Allocator.Error!bool {
        for (p.effects) |e| if (eql(e.name, "keeps") or eql(e.name, "moves") or eql(e.name, "frees")) return true;
        return g.mutable_inside(p.effects, &.{});
    }

    // A value passed whole that holds a `&mut` or owned memory reaches what they point at
    fn mutable_inside(g: *Gen, effects: []const Effect, inside: []const []const u8) Allocator.Error!bool {
        for (effects) |e| {
            if (eql(e.name, "refmut") or eql(e.name, "own")) return true;
            if (eql(e.name, "ref") or eql(e.name, "static")) return false;
        }
        const t = try g.ty_of_effects(effects) orelse return true;
        switch (t) {
            .c_pointer => return true,
            .structure => |name| {
                if (is_io(t)) return false;
                for (inside) |x| if (eql(x, name)) return false;
                const deeper = try std.mem.concat(g.arena, []const u8, &.{ inside, &.{name} });
                for (g.find_struct(name).fields) |member| if (try g.mutable_inside(member.effects, deeper)) return true;
                return false;
            },
            else => return false,
        }
    }

    // Whether `m` could affect a call before it in the run, or one could affect it: one uses what
    // another gives or changes, or they share an effect that keeps its order. A call whose `io` can't be
    // taken back doesn't start before one that can fail has ended.
    fn affects(g: *Gen, run: []const Member, m: Member) bool {
        for (run) |earlier| {
            if (earlier.declares) |x| if (contains(m.uses, g.aliases.find(x))) return true;
            for (m.changes) |x| if (contains(earlier.uses, x)) return true;
            for (earlier.changes) |x| if (contains(m.uses, x)) return true;
            // What each sends stays in order, and so does what each receives
            if ((earlier.f.sends and m.f.sends) or (earlier.f.receives and m.f.receives)) {
                for (m.uses) |x| if (contains(earlier.uses, x)) return true;
            }
            if (earlier.f.does_io() and m.f.does_io()) return true;
            if (m.f.does_io() and earlier.f.can_fail()) return true;
            for (earlier.f.effects) |e| {
                const commutes = g.commuting.get(e.name) orelse continue;
                if (!commutes and m.f.has_call_effect(e.name)) return true;
            }
        }
        return false;
    }

    // Each call starts with a log of its own, and they're waited for in the order they're written. When
    // one fails, the ones after it are undone once they end, and its error is what's passed on.
    fn run_calls(g: *Gen, run: []const Member) Allocator.Error!void {
        if (run.len == 0) return;
        if (run.len == 1) return g.statement(run[0].node);
        const from = g.lines.at;
        defer g.lines.at = from;
        var started: std.ArrayList(Started) = .empty;
        for (run) |m| {
            try g.lines.enter(g.arena, m.call);
            const p = try g.prepare(m.call) orelse return;
            const out = try g.result_slot(p.ret);
            const link = try g.link_slot();
            try g.emit("call void @quill_start_task(ptr {s})", .{link});
            try g.calling(false);
            const frame = try g.fresh("frame");
            try g.emit(
                "{s} = call ptr {s}({s}{s}ptr {s}, ptr {s})",
                .{ frame, try g.symbol(p.f), p.args, if (p.args.len > 0) ", " else "", out, link },
            );
            try g.emit("call void @quill_back(ptr {s})", .{link});
            try started.append(g.arena, .{
                .m = m,
                .p = p,
                .running = .{
                    .out = out,
                    .link = link,
                    .frame = frame,
                },
            });
        }
        for (started.items, 0..) |st, i| {
            try g.lines.enter(g.arena, st.m.node);
            const r = try g.await_ended(st.p.f, st.p.ret, st.running);
            var value = r;
            if (st.p.f.can_fail()) {
                const code = try g.code_in(st.p.ret, r.?);
                const ok = try g.fresh("t");
                try g.emit("{s} = icmp eq i16 {s}, 0", .{ ok, code });
                const succeeded = try g.fresh("ok");
                const failed = try g.fresh("failed");
                try g.terminate("br i1 {s}, label {s}, label {s}", .{ ok, succeeded, failed });
                try g.label(failed);
                try g.emit("call void @quill_discard(ptr {s})", .{st.running.link});
                for (started.items[i + 1 ..]) |later| if (later.p.f.can_fail()) try g.emit(
                    "call void @quill_cancel(ptr {s})",
                    .{later.running.link},
                );
                for (started.items[i + 1 ..]) |later| {
                    _ = try g.await_ended(later.p.f, later.p.ret, later.running);
                    try g.emit("call void @quill_discard(ptr {s})", .{later.running.link});
                }
                try g.ret_error(code);
                try g.label(succeeded);
                value = null;
                if (st.p.ret_ty != .void) {
                    const v = try g.fresh("t");
                    try g.emit("{s} = extractvalue {s} {s}, 0", .{ v, st.p.ret, r.? });
                    value = v;
                }
            }
            try g.emit("call void @quill_join(ptr {s})", .{st.running.link});
            if (st.m.declares) |name| {
                const local = try g.new_local(name, st.m.declared);
                try g.emit("store {s} {s}, ptr {s}", .{ try g.llvm(st.m.declared), value.?, local });
            }
        }
    }

    fn statement(g: *Gen, node: ts.Node) Allocator.Error!void {
        const from = g.lines.at;
        defer g.lines.at = from;
        try g.lines.enter(g.arena, node);
        switch (kind(node)) {
            .declaration => {
                const name = g.text(node.childByFieldName("name").?);
                const at = node.childByFieldName("name").?.startByte();
                const effects = for (g.self.?.locals) |l| {
                    if (l.at == at) break l.effects;
                } else &.{};
                const t = try g.ty_of_effects(effects) orelse {
                    return g.report(node, "a `{s}` can't be compiled yet", .{g.text(node.childByFieldName("effects").?)});
                };
                // With no value yet, the assigned system makes sure it's written before it's read
                const value = node.childByFieldName("value");
                if (value == null or eql(value.?.kind(), "undefined")) {
                    _ = try g.new_local(name, t);
                    return;
                }
                const v = try g.expr(value.?, t) orelse return;
                const s = try g.new_local(name, t);
                try g.emit("store {s} {s}, ptr {s}", .{ try g.llvm(t), v.text, s });
            },
            .expression_statement => {
                const e = node.namedChild(0).?;
                if (kind(e) == .switch_expression) {
                    _ = try g.switched(e, null);
                    return;
                }
                if (kind(e) == .if_expression) {
                    _ = try g.branched(e, null, false);
                    return;
                }
                _ = try g.expr(e, null);
            },
            .switch_statement => _ = try g.switched(node.namedChild(0).?, null),
            .assignment => try g.assignment(node),
            .if_statement => try g.if_statement(node),
            .while_statement => {
                const top = try g.fresh("while");
                const body = try g.fresh("do");
                const end = try g.fresh("done");
                try g.label(top);
                if (node.childByFieldName("capture")) |capture| {
                    try g.unwrap_into(node.childByFieldName("condition").?, capture, body, end);
                } else {
                    const c = try g.expr(node.childByFieldName("condition").?, .boolean) orelse return;
                    try g.terminate("br i1 {s}, label {s}, label {s}", .{ c.text, body, end });
                    try g.label(body);
                }
                // With a step, the end of a pass and `continue` go through it to the top
                const step_node = node.childByFieldName("step");
                const next = if (step_node != null) try g.fresh("step") else top;
                try g.loops.append(g.arena, .{ .next = next, .end = end });
                try g.block_stmts(node.childByFieldName("body").?);
                _ = g.loops.pop();
                if (step_node) |s| {
                    try g.label(next);
                    if (kind(s) == .bare_assignment) try g.assignment(s) else _ = try g.expr(s, null);
                }
                if (!g.ended) try g.terminate("br label {s}", .{top});
                try g.label(end);
            },
            .for_statement => try g.for_statement(node),
            .break_statement, .arm_break => try g.terminate("br label {s}", .{g.loops.items[g.loops.items.len - 1].end}),
            .continue_statement, .arm_continue => try g.terminate("br label {s}", .{g.loops.items[g.loops.items.len - 1].next}),
            .return_statement, .arm_return => try g.return_statement(node),
            .block => try g.block_stmts(node),
            .comment => {},
            else => try g.unsupported(node, "this statement"),
        }
    }

    fn if_statement(g: *Gen, node: ts.Node) Allocator.Error!void {
        const then = try g.fresh("then");
        const otherwise = try g.fresh("else");
        const end = try g.fresh("endif");
        if (node.childByFieldName("capture")) |capture| {
            try g.unwrap_into(node.childByFieldName("condition").?, capture, then, otherwise);
        } else {
            const c = try g.expr(node.childByFieldName("condition").?, .boolean) orelse return;
            try g.terminate("br i1 {s}, label {s}, label {s}", .{ c.text, then, otherwise });
            try g.label(then);
        }
        try g.block_stmts(node.childByFieldName("consequence").?);
        if (!g.ended) try g.terminate("br label {s}", .{end});
        try g.label(otherwise);
        if (node.childByFieldName("alternative")) |alt| try g.statement(alt);
        if (!g.ended) try g.terminate("br label {s}", .{end});
        try g.label(end);
    }

    fn unwrap_into(g: *Gen, condition: ts.Node, capture: ts.Node, then: []const u8, otherwise: []const u8) Allocator.Error!void {
        const name = g.text(capture.childByFieldName("name").?);
        if (capture.childByFieldName("borrow") == null) {
            const v = try g.expr(condition, null) orelse return;
            try g.terminate("br i1 {s}, label {s}, label {s}", .{ try g.present(v), then, otherwise });
            try g.label(then);
            const held = try g.unwrap(v);
            try g.emit("store {s} {s}, ptr {s}", .{ try g.llvm(held.ty), held.text, try g.new_local(name, held.ty) });
            return;
        }
        const p = try g.through_refs(try g.place(condition) orelse return);
        const v = try g.load(p);
        try g.terminate("br i1 {s}, label {s}, label {s}", .{ try g.present(v), then, otherwise });
        try g.label(then);
        const inner = p.ty.optional.*;
        // Borrowing an owned pointer borrows what it points to
        if (inner == .ref) {
            try g.emit("store ptr {s}, ptr {s}", .{ v.text, try g.new_local(name, inner) });
            return;
        }
        if (!p.shared) try g.lend(condition);
        const at = try g.fresh("t");
        try g.emit("{s} = getelementptr inbounds {s}, ptr {s}, i32 0, i32 0", .{ at, try g.llvm(p.ty), p.ptr });
        try g.emit("store ptr {s}, ptr {s}", .{ at, try g.new_local(name, .{ .ref = try g.boxed(inner) }) });
    }

    const Source = union(enum) {
        range: []const u8, // its start
        items: struct { place: Place, node: ts.Node },
    };

    // As in Zig, the iterables are walked together, and all that have a length must agree on it
    fn for_statement(g: *Gen, node: ts.Node) Allocator.Error!void {
        var sources: std.ArrayList(Source) = .empty;
        var captures: std.ArrayList(ts.Node) = .empty;
        var len: ?[]const u8 = null;
        var i: u32 = 0;
        while (node.namedChild(i)) |child| : (i += 1) {
            const role = node.fieldNameForNamedChild(i) orelse continue;
            if (eql(role, "capture")) try captures.append(g.arena, child);
            if (!eql(role, "iterable")) continue;
            var length: ?[]const u8 = null;
            if (kind(child) == .range) {
                const start = try g.expr(child.childByFieldName("start").?, i64_ty) orelse return;
                if (child.childByFieldName("end")) |end_node| {
                    const end = try g.expr(end_node, i64_ty) orelse return;
                    length = try g.fresh("t");
                    try g.emit("{s} = sub i64 {s}, {s}", .{ length.?, end.text, start.text });
                }
                try sources.append(g.arena, .{ .range = start.text });
            } else {
                const base = try g.through_refs(try g.place(child) orelse return);
                length = try g.length_of(base) orelse return g.unsupported(child, "looping over something that isn't an array or a slice");
                try sources.append(g.arena, .{ .items = .{ .place = base, .node = child } });
            }
            if (length) |l| if (len) |first| try g.check_equal(first, l) else {
                len = l;
            };
        }

        const count = len orelse return g.unsupported(node, "a `for` with nothing that has a length");

        if (try g.passes_apart(node, sources.items, captures.items)) |m| {
            return g.run_passes(m, sources.items, captures.items, count);
        }

        const index = try g.slot("index", i64_ty);
        try g.emit("store i64 0, ptr {s}", .{index});
        const top = try g.fresh("for");
        const body = try g.fresh("do");
        const next = try g.fresh("next");
        const end = try g.fresh("done");
        try g.label(top);
        const at = try g.fresh("t");
        try g.emit("{s} = load i64, ptr {s}", .{ at, index });
        const more = try g.fresh("t");
        try g.emit("{s} = icmp slt i64 {s}, {s}", .{ more, at, count });
        try g.terminate("br i1 {s}, label {s}, label {s}", .{ more, body, end });
        try g.label(body);
        for (sources.items, captures.items) |source, capture| try g.bind(capture, source, at);
        try g.loops.append(g.arena, .{ .next = next, .end = end });
        try g.block_stmts(node.childByFieldName("body").?);
        _ = g.loops.pop();
        try g.label(next);
        const bumped = try g.fresh("t");
        try g.emit("{s} = add i64 {s}, 1", .{ bumped, at });
        try g.emit("store i64 {s}, ptr {s}", .{ bumped, index });
        try g.terminate("br label {s}", .{top});
        try g.label(end);
    }

    // The one call a loop's body makes, when no pass can affect another: all a pass changes is the item
    // it borrows or takes, which nothing else it's given can reach, and it has no effect that keeps its
    // order
    fn passes_apart(g: *Gen, node: ts.Node, sources: []const Source, captures: []const ts.Node) Allocator.Error!?Member {
        const body = node.childByFieldName("body").?;
        var only: ?ts.Node = null;
        var i: u32 = 0;
        while (body.namedChild(i)) |s| : (i += 1) {
            if (kind(s) == .comment) continue;
            if (only != null) return null;
            only = s;
        }
        const m = try g.member_of(only orelse return null) orelse return null;
        if (m.declares != null or m.f.does_io() or m.f.sends or m.f.receives) return null;
        for (m.f.effects) |e| if (g.commuting.get(e.name)) |commutes| if (!commutes) return null;

        var named: std.ArrayList([]const u8) = .empty;
        var changed: std.ArrayList([]const u8) = .empty;
        for (m.f.params, m.given) |p, a| {
            if (keeps(p) or !g.lends_nothing_of_a_pass(a, sources, captures)) return null;
            const before = named.items.len;
            try g.raw_names(a, &named);
            // What counts a range is a number of the pass's own
            for (sources, captures) |source, c| {
                if (source == .range and kind(a) == .identifier and eql(g.text(a), g.text(c.childByFieldName("name").?))) {
                    named.shrinkRetainingCapacity(before);
                }
            }
            if (!try g.changes_through(p)) continue;
            for (named.items[before..]) |x| {
                const c = for (sources, captures) |source, c| {
                    if (source == .items and eql(g.text(c.childByFieldName("name").?), x)) break c;
                } else return null;
                const takes = for (p.effects) |e| {
                    if (eql(e.name, "own")) break true;
                } else false;
                if (c.childByFieldName("borrow") == null and !takes) return null;
                try changed.append(g.arena, x);
            }
        }
        for (changed.items) |x| {
            var uses: usize = 0;
            for (named.items) |y| if (eql(g.aliases.find(x), g.aliases.find(y))) {
                uses += 1;
            };
            if (uses != 1) return null;
        }
        return m;
    }

    // A capture's own memory is the next pass's too, so a pass can't lend it to its call; what a `|&x|`
    // points to it can. Nor can it lend a value made where it's given.
    fn lends_nothing_of_a_pass(g: *Gen, node: ts.Node, sources: []const Source, captures: []const ts.Node) bool {
        if (kind(node) == .borrow_expression) {
            var root = node.childByFieldName("value").?;
            while (kind(root) != .identifier) root = root.childByFieldName("value") orelse return false;
            for (sources, captures) |source, c| {
                if (!eql(g.text(c.childByFieldName("name").?), g.text(root))) continue;
                if (source == .range or c.childByFieldName("borrow") == null) return false;
            }
        }
        var i: u32 = 0;
        while (node.namedChild(i)) |child| : (i += 1) {
            if (!g.lends_nothing_of_a_pass(child, sources, captures)) return false;
        }
        return true;
    }

    // As many passes run at once as `passes_at_once` allows, and they're waited for in order: a pass past
    // that waits for the oldest to end, and takes its slot. When one fails, the ones after it are undone
    // once they end.
    fn run_passes(g: *Gen, m: Member, sources: []const Source, captures: []const ts.Node, len: []const u8) Allocator.Error!void {
        const ret = try g.return_llvm(m.f);
        const slot_ty = try g.print(
            "{{ {{ ptr, ptr, ptr, i32 }}, ptr{s}{s} }}",
            .{ if (eql(ret, "void")) "" else ", ", if (eql(ret, "void")) "" else ret },
        );
        const size = try g.print("ptrtoint (ptr getelementptr ({s}, ptr null, i32 1) to i64)", .{slot_ty});
        const some = try g.fresh("t");
        try g.emit("{s} = icmp sgt i64 {s}, 0", .{ some, len });
        const count = try g.fresh("count");
        try g.emit("{s} = select i1 {s}, i64 {s}, i64 0", .{ count, some, len });
        const window = try g.lesser(count, passes_at_once);
        const slots = try g.fresh("passes");
        try g.emit("{s} = call ptr @quill_passes(i64 {s}, i64 {s})", .{ slots, window, size });
        const last = try g.fresh("t");
        try g.emit("{s} = add i64 {s}, {s}", .{ last, count, window });
        const index = try g.slot("index", i64_ty);
        try g.emit("store i64 0, ptr {s}", .{index});
        const top = try g.fresh("for");
        const pass = try g.fresh("do");
        const take_one = try g.fresh("take");
        const taken = try g.fresh("taken");
        const start_one = try g.fresh("start");
        const next = try g.fresh("next");
        const end = try g.fresh("done");
        try g.label(top);
        const at = try g.fresh("t");
        try g.emit("{s} = load i64, ptr {s}", .{ at, index });
        const more = try g.fresh("t");
        try g.emit("{s} = icmp slt i64 {s}, {s}", .{ more, at, last });
        try g.terminate("br i1 {s}, label {s}, label {s}", .{ more, pass, end });

        try g.label(pass);
        const oldest = try g.fresh("t");
        try g.emit("{s} = sub i64 {s}, {s}", .{ oldest, at, window });
        const full = try g.fresh("t");
        try g.emit("{s} = icmp sge i64 {s}, 0", .{ full, oldest });
        try g.terminate("br i1 {s}, label {s}, label {s}", .{ full, take_one, taken });
        try g.label(take_one);
        const ending = try g.pass_at(slots, slot_ty, ret, oldest, window);
        const r = try g.await_ended(m.f, ret, ending);
        if (m.f.can_fail()) {
            const code = try g.code_in(ret, r.?);
            const ok = try g.fresh("t");
            try g.emit("{s} = icmp eq i16 {s}, 0", .{ ok, code });
            const succeeded = try g.fresh("ok");
            const failed = try g.fresh("failed");
            try g.terminate("br i1 {s}, label {s}, label {s}", .{ ok, succeeded, failed });
            try g.label(failed);
            try g.emit("call void @quill_discard(ptr {s})", .{ending.link});
            const begun = try g.lesser(at, count);
            const later = try g.slot("later", i64_ty);
            try g.emit("store i64 {s}, ptr {s}", .{ oldest, later });
            const drop = try g.fresh("drop");
            const dropping = try g.fresh("dropping");
            const dropped = try g.fresh("dropped");
            try g.label(drop);
            const before = try g.fresh("t");
            try g.emit("{s} = load i64, ptr {s}", .{ before, later });
            const k = try g.fresh("t");
            try g.emit("{s} = add i64 {s}, 1", .{ k, before });
            try g.emit("store i64 {s}, ptr {s}", .{ k, later });
            const left = try g.fresh("t");
            try g.emit("{s} = icmp slt i64 {s}, {s}", .{ left, k, begun });
            try g.terminate("br i1 {s}, label {s}, label {s}", .{ left, dropping, dropped });
            try g.label(dropping);
            const undone = try g.pass_at(slots, slot_ty, ret, k, window);
            _ = try g.await_ended(m.f, ret, undone);
            try g.emit("call void @quill_discard(ptr {s})", .{undone.link});
            try g.terminate("br label {s}", .{drop});
            try g.label(dropped);
            try g.emit("call void @quill_passed(ptr {s}, i64 {s}, i64 {s})", .{ slots, window, size });
            try g.ret_error(code);
            try g.label(succeeded);
        }
        try g.emit("call void @quill_join(ptr {s})", .{ending.link});
        try g.terminate("br label {s}", .{taken});

        try g.label(taken);
        const starts = try g.fresh("t");
        try g.emit("{s} = icmp slt i64 {s}, {s}", .{ starts, at, count });
        try g.terminate("br i1 {s}, label {s}, label {s}", .{ starts, start_one, next });
        try g.label(start_one);
        for (sources, captures) |source, capture| try g.bind(capture, source, at);
        const from = g.lines.at;
        try g.lines.enter(g.arena, m.call);
        const p = try g.prepare(m.call) orelse return;
        const begins = try g.pass_at(slots, slot_ty, ret, at, window);
        try g.emit("call void @quill_start_task(ptr {s})", .{begins.link});
        try g.calling(false);
        const frame = try g.fresh("frame");
        try g.emit(
            "{s} = call ptr {s}({s}{s}ptr {s}, ptr {s})",
            .{ frame, try g.symbol(p.f), p.args, if (p.args.len > 0) ", " else "", begins.out, begins.link },
        );
        try g.emit("call void @quill_back(ptr {s})", .{begins.link});
        const frame_at = try g.fresh("t");
        try g.emit("{s} = getelementptr {s}, ptr {s}, i64 0, i32 1", .{ frame_at, slot_ty, begins.link });
        try g.emit("store ptr {s}, ptr {s}", .{ frame, frame_at });
        g.lines.at = from;
        try g.terminate("br label {s}", .{next});

        try g.label(next);
        const bumped = try g.fresh("t");
        try g.emit("{s} = add i64 {s}, 1", .{ bumped, at });
        try g.emit("store i64 {s}, ptr {s}", .{ bumped, index });
        try g.terminate("br label {s}", .{top});
        try g.label(end);
        try g.emit("call void @quill_passed(ptr {s}, i64 {s}, i64 {s})", .{ slots, window, size });
    }

    fn pass_at(g: *Gen, slots: []const u8, slot_ty: []const u8, ret: []const u8, pass: []const u8, window: []const u8) Allocator.Error!Running {
        const n = try g.fresh("t");
        try g.emit("{s} = srem i64 {s}, {s}", .{ n, pass, window });
        const link = try g.fresh("link");
        try g.emit("{s} = getelementptr {s}, ptr {s}, i64 {s}", .{ link, slot_ty, slots, n });
        const frame_at = try g.fresh("t");
        try g.emit("{s} = getelementptr {s}, ptr {s}, i64 0, i32 1", .{ frame_at, slot_ty, link });
        const frame = try g.fresh("frame");
        try g.emit("{s} = load ptr, ptr {s}", .{ frame, frame_at });
        if (eql(ret, "void")) return .{ .out = "null", .link = link, .frame = frame };
        const out = try g.fresh("out");
        try g.emit("{s} = getelementptr {s}, ptr {s}, i64 0, i32 2", .{ out, slot_ty, link });
        return .{ .out = out, .link = link, .frame = frame };
    }

    fn lesser(g: *Gen, a: []const u8, b: []const u8) Allocator.Error![]const u8 {
        const less = try g.fresh("t");
        try g.emit("{s} = icmp slt i64 {s}, {s}", .{ less, a, b });
        const r = try g.fresh("t");
        try g.emit("{s} = select i1 {s}, i64 {s}, i64 {s}", .{ r, less, a, b });
        return r;
    }

    // `|x|` copies the item, or takes it if it's owned; `|&x|` and `|&mut x|` point to it
    fn bind(g: *Gen, capture: ts.Node, source: Source, index: []const u8) Allocator.Error!void {
        const name = g.text(capture.childByFieldName("name").?);
        switch (source) {
            .range => |start| {
                const v = try g.fresh("t");
                try g.emit("{s} = add i64 {s}, {s}", .{ v, start, index });
                try g.emit("store i64 {s}, ptr {s}", .{ v, try g.new_local(name, i64_ty) });
            },
            .items => |items| {
                const item = try g.item_at(items.place, index);
                if (capture.childByFieldName("borrow") == null) {
                    const v = try g.load(item);
                    try g.emit("store {s} {s}, ptr {s}", .{ try g.llvm(item.ty), v.text, try g.new_local(name, item.ty) });
                } else {
                    if (!items.place.shared) try g.lend(items.node);
                    const t: Ty = .{ .ref = try g.boxed(item.ty) };
                    try g.emit("store ptr {s}, ptr {s}", .{ item.ptr, try g.new_local(name, t) });
                }
            },
        }
    }

    fn check_equal(g: *Gen, a: []const u8, b: []const u8) Allocator.Error!void {
        const differ = try g.fresh("t");
        try g.emit("{s} = icmp ne i64 {s}, {s}", .{ differ, a, b });
        const bad = try g.fresh("unequal");
        const ok = try g.fresh("equal");
        try g.terminate("br i1 {s}, label {s}, label {s}", .{ differ, bad, ok });
        try g.label(bad);
        try g.emit("call void @quill_unequal_lengths(i64 {s}, i64 {s})", .{ a, b });
        try g.terminate("unreachable", .{});
        try g.label(ok);
    }

    fn return_statement(g: *Gen, node: ts.Node) Allocator.Error!void {
        const f = g.self.?;
        const ret = try g.return_llvm(f);
        const value_node = node.namedChild(0) orelse return g.return_with(if (f.can_fail()) "0" else null);
        if (kind(value_node) == .error_value) {
            const code = try g.print("{d}", .{try g.error_code(g.text(value_node.childByFieldName("name").?))});
            return g.ret_error(code);
        }
        // `return e;` in `catch |e|` passes the error on
        if (kind(value_node) == .identifier) if (g.caught_code(g.text(value_node))) |code| return g.ret_error(code);
        const t = try g.ty_of_effects(f.returns) orelse return;
        const v = try g.expr(value_node, t) orelse return;
        // `return try flush(b);`, where `flush` gives nothing
        if (t == .void) return g.return_with(if (f.can_fail()) "0" else null);
        if (!f.can_fail()) return g.return_with(v.text);
        const r = try g.fresh("t");
        try g.emit("{s} = insertvalue {s} zeroinitializer, {s} {s}, 0", .{ r, ret, try g.llvm(t), v.text });
        try g.return_with(r);
    }

    // The error code in what a call that can fail returns
    fn code_in(g: *Gen, ret: []const u8, r: []const u8) Allocator.Error![]const u8 {
        if (eql(ret, "i16")) return r;
        const code = try g.fresh("t");
        try g.emit("{s} = extractvalue {s} {s}, 1", .{ code, ret, r });
        return code;
    }

    fn ret_error(g: *Gen, code: []const u8) Allocator.Error!void {
        const ret = try g.return_llvm(g.self.?);
        var r = code;
        if (!eql(ret, "i16")) {
            r = try g.fresh("t");
            try g.emit("{s} = insertvalue {s} zeroinitializer, i16 {s}, 1", .{ r, ret, code });
        }
        try g.emit("store {s} {s}, ptr {s}", .{ ret, r, g.ret_slot.? });
        try g.terminate("br label {s}", .{if (g.self.?.starts and g.self.?.suspends()) "%failing" else "%exit"});
    }

    fn caught_code(g: *Gen, name: []const u8) ?[]const u8 {
        var i = g.caught.items.len;
        while (i > 0) {
            i -= 1;
            if (eql(g.caught.items[i].name, name)) return g.caught.items[i].code;
        }
        return null;
    }

    // One global error set
    fn error_code(g: *Gen, name: []const u8) Allocator.Error!u16 {
        if (g.errors.get(name)) |code| return code;
        const code: u16 = @intCast(g.errors.count() + 1);
        try g.errors.put(g.arena, name, code);
        return code;
    }

    fn assignment(g: *Gen, node: ts.Node) Allocator.Error!void {
        const p = try g.place(node.childByFieldName("target").?) orelse return;
        const op = g.text(node.childByFieldName("operator").?);
        const value_node = node.childByFieldName("value").?;
        const t = try g.llvm(p.ty);
        const v = if (eql(op, "=")) try g.expr(value_node, p.ty) orelse return else blk: {
            const old = try g.fresh("t");
            try g.emit("{s} = load {s}, ptr {s}", .{ old, t, p.ptr });
            const rhs = try g.expr(value_node, p.ty) orelse return;
            break :blk try g.operate(op[0 .. op.len - 1], .{ .text = old, .ty = p.ty }, rhs);
        };
        if (p.shared and !g.in_snapshot()) try g.save(p);
        try g.emit("store {s} {s}, ptr {s}", .{ t, v.text, p.ptr });
    }

    fn save(g: *Gen, p: Place) Allocator.Error!void {
        try g.emit("call void @quill_save(ptr {s}, i64 {s})", .{ p.ptr, try g.size_of(p.ty) });
    }

    // Every call to a `snapshot` function copies what it could change, so its own writes need no saving
    fn in_snapshot(g: *Gen) bool {
        const f = g.self orelse return false;
        return f.snapshots();
    }

    // What a call can change is what it reaches through its arguments
    fn copy_args(g: *Gen, f: *const FnDecl, args: []const Value) Allocator.Error!void {
        for (f.params, args) |p, v| {
            if (keeps(p)) {
                const held = v.ty.ref.*;
                try g.copy_at(v.text, held);
                if (writable_through(p.effects)) try g.copy_through(try g.load(.{ .ptr = v.text, .ty = held, .shared = true }));
            } else if (writable_through(p.effects)) {
                try g.copy_through(v);
            } else if (try g.reaches(v.ty)) {
                const tmp = try g.slot("copied", v.ty);
                try g.emit("store {s} {s}, ptr {s}", .{ try g.llvm(v.ty), v.text, tmp });
                try g.reach(tmp, v.ty);
            }
        }
    }

    fn copy_at(g: *Gen, ptr: []const u8, t: Ty) Allocator.Error!void {
        try g.save(.{ .ptr = ptr, .ty = t, .shared = true });
        try g.reach(ptr, t);
    }

    fn copy_through(g: *Gen, v: Value) Allocator.Error!void {
        switch (v.ty) {
            .ref => |t| try g.copy_at(v.text, t.*),
            .optional => |held| if (held.* == .ref) {
                const missing = try g.fresh("t");
                try g.emit("{s} = icmp eq ptr {s}, null", .{ missing, v.text });
                const there = try g.fresh("there");
                const done = try g.fresh("copied");
                try g.terminate("br i1 {s}, label {s}, label {s}", .{ missing, done, there });
                try g.label(there);
                try g.copy_at(v.text, held.ref.*);
                try g.label(done);
            },
            .slice => |item| {
                const s: Place = .{ .ptr = try g.slot("slice", v.ty), .ty = v.ty, .shared = false };
                try g.emit("store {s} {s}, ptr {s}", .{ try g.llvm(v.ty), v.text, s.ptr });
                const items = try g.slice_part(s, 0);
                const len = try g.slice_part(s, 1);
                const size = try g.fresh("t");
                try g.emit("{s} = mul i64 {s}, {s}", .{ size, len, try g.size_of(item.*) });
                try g.emit("call void @quill_save(ptr {s}, i64 {s})", .{ items, size });
                if (try g.reaches(item.*)) try g.reach_items(.{ .ptr = items, .ty = v.ty, .shared = true }, item.*, len);
            },
            else => {},
        }
    }

    fn reach(g: *Gen, ptr: []const u8, t: Ty) Allocator.Error!void {
        switch (t) {
            .structure => |name| if (try g.reaches_struct(name)) try g.emit("call void @\"reach.{s}\"(ptr {s})", .{ name, ptr }),
            .array => |a| if (try g.reaches(a.item.*)) try g.reach_items(
                .{ .ptr = ptr, .ty = t, .shared = true },
                a.item.*,
                try g.print("{d}", .{a.len}),
            ),
            else => {},
        }
    }

    fn reach_items(g: *Gen, base: Place, item: Ty, len: []const u8) Allocator.Error!void {
        const counter = try g.slot("i", i64_ty);
        try g.emit("store i64 0, ptr {s}", .{counter});
        const head = try g.fresh("items");
        const next = try g.fresh("item");
        const done = try g.fresh("reached");
        try g.label(head);
        const i = try g.fresh("t");
        try g.emit("{s} = load i64, ptr {s}", .{ i, counter });
        const more = try g.fresh("t");
        try g.emit("{s} = icmp ult i64 {s}, {s}", .{ more, i, len });
        try g.terminate("br i1 {s}, label {s}, label {s}", .{ more, next, done });
        try g.label(next);
        const at = switch (base.ty) {
            .slice => blk: {
                const p = try g.fresh("t");
                try g.emit("{s} = getelementptr inbounds {s}, ptr {s}, i64 {s}", .{ p, try g.llvm(item), base.ptr, i });
                break :blk p;
            },
            else => (try g.item_at(base, i)).ptr,
        };
        try g.reach(at, item);
        const after = try g.fresh("t");
        try g.emit("{s} = add i64 {s}, 1", .{ after, i });
        try g.emit("store i64 {s}, ptr {s}", .{ after, counter });
        try g.terminate("br label {s}", .{head});
        try g.label(done);
    }

    // Whether memory outside a value of this type can be changed through it
    fn reaches(g: *Gen, t: Ty) Allocator.Error!bool {
        return switch (t) {
            .structure => |name| g.reaches_struct(name),
            .array => |a| g.reaches(a.item.*),
            else => false,
        };
    }

    fn reaches_struct(g: *Gen, name: []const u8) Allocator.Error!bool {
        const st = g.find_struct(name);
        for (st.fields, 0..) |f, i| {
            if (writable_through(f.effects) or try g.reaches(try g.field_ty(st, i))) return true;
        }
        return false;
    }

    fn reach_fn(g: *Gen, st: StructDecl) Allocator.Error!void {
        g.begin_function(null);
        const t: Ty = .{ .structure = st.name };
        // Only what the variant held reaches anything
        if (st.kind == .tagged_union) {
            const tag = (try g.load(.{
                .ptr = try g.tag_ptr(st, "%p"),
                .ty = .{ .int = st.tag.? },
                .shared = true,
            })).text;
            for (st.fields, 0..) |f, i| {
                const ft = if (f.effects.len == 0) continue else try g.field_ty(st, i);
                if (!writable_through(f.effects) and !try g.reaches(ft)) continue;
                const is = try g.fresh("t");
                try g.emit("{s} = icmp eq {s} {s}, {d}", .{ is, try g.llvm(.{ .int = st.tag.? }), tag, i });
                const held = try g.fresh("held");
                const next = try g.fresh("next");
                try g.terminate("br i1 {s}, label {s}, label {s}", .{ is, held, next });
                try g.label(held);
                const at = try g.payload_of(.{ .ptr = "%p", .ty = t, .shared = true }, st, i);
                if (writable_through(f.effects)) {
                    try g.copy_through(try g.load(at));
                } else try g.reach(at.ptr, ft);
                try g.terminate("br label {s}", .{next});
                try g.label(next);
            }
            try g.terminate("ret void", .{});
            return g.out.appendSlice(g.arena, try g.print("define void @\"reach.{s}\"(ptr %p) {{\nentry:\n{s}{s}}}\n\n", .{
                st.name, g.allocas.items, g.body.items,
            }));
        }
        for (st.fields, 0..) |f, i| {
            const ft = try g.field_ty(st, i);
            const at = try g.fresh("t");
            try g.emit("{s} = getelementptr inbounds {s}, ptr %p, i32 0, i32 {d}", .{ at, try g.llvm(t), i });
            if (writable_through(f.effects)) {
                try g.copy_through(try g.load(.{ .ptr = at, .ty = ft, .shared = true }));
            } else try g.reach(at, ft);
        }
        try g.terminate("ret void", .{});
        try g.out.appendSlice(g.arena, try g.print("define void @\"reach.{s}\"(ptr %p) {{\nentry:\n{s}{s}}}\n\n", .{
            st.name, g.allocas.items, g.body.items,
        }));
    }

    fn align_of(g: *Gen, t: Ty) Allocator.Error![]const u8 {
        const at = try g.fresh("t");
        try g.emit("{s} = getelementptr {{ i8, {s} }}, ptr null, i32 0, i32 1", .{ at, try g.llvm(t) });
        const alignment = try g.fresh("t");
        try g.emit("{s} = ptrtoint ptr {s} to i64", .{ alignment, at });
        return alignment;
    }

    fn size_of(g: *Gen, t: Ty) Allocator.Error![]const u8 {
        const end = try g.fresh("t");
        try g.emit("{s} = getelementptr {s}, ptr null, i32 1", .{ end, try g.llvm(t) });
        const size = try g.fresh("t");
        try g.emit("{s} = ptrtoint ptr {s} to i64", .{ size, end });
        return size;
    }

    // The log may hold writes to it, which must not outlive this call
    fn lend(g: *Gen, node: ts.Node) Allocator.Error!void {
        var root = node;
        while (true) switch (kind(root)) {
            .field_expression, .index_expression, .dereference_expression => root = root.childByFieldName("value").?,
            .parenthesized_expression => root = root.namedChild(0).?,
            else => break,
        };
        const l = g.locals.get(g.text(root)) orelse return;
        if (l.ty != .ref and l.ty != .slice) try g.lent.put(g.arena, l.slot, l.ty);
    }

    fn place(g: *Gen, node: ts.Node) Allocator.Error!?Place {
        switch (kind(node)) {
            .identifier, .self => {
                // A name the checker knows but codegen doesn't had its declaration refused already
                const l = g.locals.get(g.text(node)) orelse return null;
                return .{ .ptr = l.slot, .ty = l.ty, .shared = false };
            },
            .field_expression => return g.field(try g.base_of(node) orelse return null, node),
            .index_expression => {
                const base = try g.base_of(node) orelse return null;
                const index = try g.expr(node.childByFieldName("index").?, i64_ty) orelse return null;
                const len = try g.length_of(base) orelse {
                    try g.unsupported(node, "indexing something that isn't an array or a slice");
                    return null;
                };
                try g.check_bounds(index.text, len);
                return try g.item_at(base, index.text);
            },
            .dereference_expression => {
                const p = try g.place(node.childByFieldName("value").?) orelse return null;
                if (p.ty != .ref) {
                    try g.unsupported(node, "`.*` of something that isn't a pointer");
                    return null;
                }
                return try g.deref(p);
            },
            .parenthesized_expression => return g.place(node.namedChild(0).?),
            // What isn't kept anywhere yet, like a call's result, is put somewhere first: `make(3).sum()`
            .call_expression, .try_expression, .catch_expression, .orelse_expression, .switch_expression, .if_expression => {
                const v = try g.expr(node, null) orelse return null;
                const s = try g.slot("tmp", v.ty);
                try g.emit("store {s} {s}, ptr {s}", .{ try g.llvm(v.ty), v.text, s });
                return .{ .ptr = s, .ty = v.ty, .shared = false };
            },
            else => {
                try g.unsupported(node, "assigning to this");
                return null;
            },
        }
    }

    fn base_of(g: *Gen, node: ts.Node) Allocator.Error!?Place {
        return try g.through_refs(try g.place(node.childByFieldName("value").?) orelse return null);
    }

    // A `keeps` parameter can point to an owned pointer, so this may take more than one step
    fn through_refs(g: *Gen, p: Place) Allocator.Error!Place {
        var at = p;
        while (at.ty == .ref) at = try g.deref(at);
        return at;
    }

    fn field(g: *Gen, base: Place, node: ts.Node) Allocator.Error!?Place {
        const st_name = switch (base.ty) {
            .structure => |n| n,
            else => {
                try g.unsupported(node, "a field of something that isn't a struct");
                return null;
            },
        };
        const st = g.find_struct(st_name);
        const name = g.text(node.childByFieldName("field").?);
        const index = for (st.fields, 0..) |f, i| {
            if (eql(f.name, name)) break i;
        } else unreachable;
        // A variant is read where the payload is; the variants system makes sure it's the one there
        if (st.kind != .structure) return try g.payload_of(base, st, index);
        const ptr = try g.fresh("t");
        try g.emit("{s} = getelementptr inbounds {s}, ptr {s}, i32 0, i32 {d}", .{ ptr, try g.llvm(base.ty), base.ptr, index });
        return .{ .ptr = ptr, .ty = try g.field_ty(st, index), .shared = base.shared };
    }

    fn payload_of(g: *Gen, base: Place, st: StructDecl, index: usize) Allocator.Error!Place {
        const ptr = try g.fresh("t");
        try g.emit("{s} = getelementptr inbounds %\"{s}\", ptr {s}, i32 0, i32 0", .{ ptr, st.name, base.ptr });
        return .{ .ptr = ptr, .ty = try g.field_ty(st, index), .shared = base.shared };
    }

    fn length_of(g: *Gen, p: Place) Allocator.Error!?[]const u8 {
        return switch (p.ty) {
            .array => |a| try g.print("{d}", .{a.len}),
            .slice => try g.slice_part(p, 1),
            else => null,
        };
    }

    // 0 is the pointer, 1 the length
    fn slice_part(g: *Gen, p: Place, part: u1) Allocator.Error![]const u8 {
        const s = try g.load(p);
        const r = try g.fresh("t");
        try g.emit("{s} = extractvalue {{ ptr, i64 }} {s}, {d}", .{ r, s.text, part });
        return r;
    }

    // Unchecked: callers check the index first
    fn item_at(g: *Gen, base: Place, index: []const u8) Allocator.Error!Place {
        const at = try g.fresh("t");
        switch (base.ty) {
            .array => |a| {
                try g.emit("{s} = getelementptr inbounds {s}, ptr {s}, i64 0, i64 {s}", .{ at, try g.llvm(base.ty), base.ptr, index });
                return .{ .ptr = at, .ty = a.item.*, .shared = base.shared };
            },
            .slice => |item| {
                try g.emit("{s} = getelementptr inbounds {s}, ptr {s}, i64 {s}", .{ at, try g.llvm(item.*), try g.slice_part(base, 0), index });
                return .{ .ptr = at, .ty = item.*, .shared = true };
            },
            else => unreachable,
        }
    }

    // Out of bounds is a panic, as in Zig
    fn check_bounds(g: *Gen, index: []const u8, len: []const u8) Allocator.Error!void {
        const inside = try g.fresh("t");
        try g.emit("{s} = icmp ult i64 {s}, {s}", .{ inside, index, len });
        const ok = try g.fresh("inbounds");
        const bad = try g.fresh("outofbounds");
        try g.terminate("br i1 {s}, label {s}, label {s}", .{ inside, ok, bad });
        try g.label(bad);
        try g.emit("call void @quill_out_of_bounds(i64 {s}, i64 {s})", .{ index, len });
        try g.terminate("unreachable", .{});
        try g.label(ok);
    }

    fn deref(g: *Gen, p: Place) Allocator.Error!Place {
        const pointee = switch (p.ty) {
            .ref => |t| t.*,
            else => return p,
        };
        const ptr = try g.fresh("t");
        try g.emit("{s} = load ptr, ptr {s}", .{ ptr, p.ptr });
        return .{ .ptr = ptr, .ty = pointee, .shared = true };
    }

    // `want` is the type the context expects, which literals need. A value given where one that may be
    // null is wanted is wrapped.
    fn expr(g: *Gen, node: ts.Node, want: ?Ty) Allocator.Error!?Value {
        const from = g.lines.at;
        defer g.lines.at = from;
        try g.lines.enter(g.arena, node);
        const v = try g.value_of(node, want) orelse return null;
        if (want) |w| if (w == .optional and v.ty != .optional) return try g.wrap(v, w);
        return v;
    }

    fn value_of(g: *Gen, node: ts.Node, want: ?Ty) Allocator.Error!?Value {
        switch (kind(node)) {
            // LLVM takes a decimal
            .integer => {
                const x = syntax.integer_value(u128, g.text(node)) orelse return null;
                const w = if (want) |t| (if (t == .optional) t.optional.* else t) else i64_ty;
                return .{ .text = try g.print("{d}", .{x}), .ty = if (w == .int) w else i64_ty };
            },
            .char => {
                const bytes = try syntax.unescape(g.arena, g.text(node)) orelse return null;
                return .{ .text = try g.print("{d}", .{@as(i8, @bitCast(bytes[0]))}), .ty = u8_ty };
            },
            .string => return g.string(node, want),
            // LLVM takes a decimal only when it's exact, so the literal is written as its bits. An `f32`
            // is rounded to one first, and still written as an `f64`'s bits, as LLVM has it.
            .float => {
                const digits = try std.mem.replaceOwned(u8, g.arena, g.text(node), "_", "");
                const x = std.fmt.parseFloat(f64, digits) catch unreachable;
                const w = if (want) |t| (if (t == .optional) t.optional.* else t) else f64_ty;
                const ty = if (w == .float) w else f64_ty;
                const rounded: f64 = if (ty.float == 32) @as(f32, @floatCast(x)) else x;
                return .{ .text = try float_bits(g, rounded), .ty = ty };
            },
            .boolean => return .{ .text = g.text(node), .ty = .boolean },
            .null => {
                const w = want orelse {
                    try g.unsupported(node, "a `null` whose type isn't known from where it's used");
                    return null;
                };
                if (w == .c_pointer) return .{ .text = "null", .ty = w };
                return .{ .text = if (w.optional.* == .ref) "null" else "zeroinitializer", .ty = w };
            },
            .orelse_expression => return g.fallback(node, want),
            .switch_expression => {
                var gives = want;
                return g.switched(node, &gives);
            },
            .if_expression => return g.branched(node, want, true),
            .identifier, .self, .index_expression, .dereference_expression => return g.read(try g.place(node) orelse return null, want),
            .enum_literal => {
                const w = if (want) |t| (if (t == .optional) t.optional.* else t) else {
                    try g.unsupported(node, "a variant whose enum isn't known from where it's used");
                    return null;
                };
                return g.tag_value(g.text(node.childByFieldName("name").?), w);
            },
            .field_expression => {
                if (try g.variant_named(node)) |v| return g.tag_value(v.name, v.ty);
                const base = try g.base_of(node) orelse return null;
                const name = g.text(node.childByFieldName("field").?);
                if (eql(name, "len")) {
                    if (try g.length_of(base)) |len| return .{ .text = len, .ty = i64_ty };
                }
                if (eql(name, "ptr") and base.ty == .slice) return .{ .text = try g.slice_part(base, 0), .ty = .c_pointer };
                return g.read(try g.field(base, node) orelse return null, want);
            },
            .parenthesized_expression => return g.expr(node.namedChild(0).?, want),
            .unary_expression => {
                const op = g.text(node.childByFieldName("operator").?);
                const value = node.childByFieldName("value").?;
                const v = try g.expr(value, if (eql(op, "!")) null else want) orelse return null;
                // `-128` fits an `i8`, though 128 doesn't
                if (eql(op, "-") and kind(value) == .integer) return .{ .text = try g.print("-{s}", .{v.text}), .ty = v.ty };
                const r = try g.fresh("t");
                if (eql(op, "!")) {
                    try g.emit("{s} = xor i1 {s}, true", .{ r, v.text });
                } else if (eql(op, "~")) {
                    try g.emit("{s} = xor {s} {s}, -1", .{ r, try g.llvm(v.ty), v.text });
                } else if (v.ty == .float) {
                    try g.emit("{s} = fneg {s} {s}", .{ r, try g.llvm(v.ty), v.text });
                } else return try g.operate(if (eql(op, "-%")) "-%" else "-", .{ .text = "0", .ty = v.ty }, v);
                return .{ .text = r, .ty = v.ty };
            },
            .binary_expression => return g.binary(node, want),
            .builtin_call => return g.conversion(node, want),
            .borrow_expression => {
                const target = node.childByFieldName("value").?;
                if (lower.part_bounds(target)) |range| return g.part_of(target, range);
                const p = try g.place(target) orelse return null;
                // Borrowing through a pointer reaches what it points to
                if (p.ty == .ref or p.ty == .slice) return try g.load(p);
                if (!p.shared) try g.lend(target);
                if (want) |w| if (w == .slice and p.ty == .array) return try g.slice_of(p);
                return .{ .text = p.ptr, .ty = .{ .ref = try g.boxed(p.ty) } };
            },
            // Where a value that may be null is wanted, the literal is what it holds, and `expr` wraps it
            .struct_literal => return g.struct_literal(node, if (want) |w| (if (w == .optional) w.optional.* else w) else null),
            .array_literal => return g.array_literal(node, if (want) |w| (if (w == .optional) w.optional.* else w) else null),
            .call_expression, .try_expression, .catch_expression => return g.call_form(node, want),
            else => {
                try g.unsupported(node, "this expression");
                return null;
            },
        }
    }

    // A reference passed on stays a reference, and a borrowed array passed as a slice is all of it;
    // anywhere else the value is meant
    fn read(g: *Gen, p: Place, want: ?Ty) Allocator.Error!?Value {
        if (p.ty == .optional) return try g.load(p);
        // A value given where a `?T` is wanted is wanted as a `T`
        if (want) |wanted| {
            const w = if (wanted == .optional) wanted.optional.* else wanted;
            if (p.ty == .ref and w == .ref) return try g.load(p);
            if (w == .slice) {
                const base = try g.through_refs(p);
                if (base.ty == .array) return try g.slice_of(base);
            }
        }
        return try g.load(try g.deref(p));
    }

    fn part_of(g: *Gen, node: ts.Node, range: ts.Node) Allocator.Error!?Value {
        const base = try g.base_of(node) orelse return null;
        const len = try g.length_of(base) orelse {
            try g.unsupported(node, "taking part of something that isn't an array or a slice");
            return null;
        };
        const start = (try g.expr(range.childByFieldName("start").?, i64_ty) orelse return null).text;
        const end = if (range.childByFieldName("end")) |e| (try g.expr(e, i64_ty) orelse return null).text else len;
        const ordered = try g.fresh("t");
        try g.emit("{s} = icmp ule i64 {s}, {s}", .{ ordered, start, end });
        const inside = try g.fresh("t");
        try g.emit("{s} = icmp ule i64 {s}, {s}", .{ inside, end, len });
        const fine = try g.fresh("t");
        try g.emit("{s} = and i1 {s}, {s}", .{ fine, ordered, inside });
        const ok = try g.fresh("inbounds");
        const bad = try g.fresh("outofbounds");
        try g.terminate("br i1 {s}, label {s}, label {s}", .{ fine, ok, bad });
        try g.label(bad);
        try g.emit("call void @quill_bad_part(i64 {s}, i64 {s}, i64 {s})", .{ start, end, len });
        try g.terminate("unreachable", .{});
        try g.label(ok);
        if (!base.shared) try g.lend(node);
        const first = try g.item_at(base, start);
        const count = try g.fresh("t");
        try g.emit("{s} = sub i64 {s}, {s}", .{ count, end, start });
        const with_ptr = try g.fresh("t");
        try g.emit("{s} = insertvalue {{ ptr, i64 }} poison, ptr {s}, 0", .{ with_ptr, first.ptr });
        const r = try g.fresh("t");
        try g.emit("{s} = insertvalue {{ ptr, i64 }} {s}, i64 {s}, 1", .{ r, with_ptr, count });
        return .{ .text = r, .ty = .{ .slice = try g.boxed(first.ty) } };
    }

    fn slice_of(g: *Gen, array: Place) Allocator.Error!Value {
        const with_ptr = try g.fresh("t");
        try g.emit("{s} = insertvalue {{ ptr, i64 }} poison, ptr {s}, 0", .{ with_ptr, array.ptr });
        const r = try g.fresh("t");
        try g.emit("{s} = insertvalue {{ ptr, i64 }} {s}, i64 {d}, 1", .{ r, with_ptr, array.ty.array.len });
        return .{ .text = r, .ty = .{ .slice = array.ty.array.item } };
    }

    fn load(g: *Gen, p: Place) Allocator.Error!Value {
        const r = try g.fresh("t");
        try g.emit("{s} = load {s}, ptr {s}", .{ r, try g.llvm(p.ty), p.ptr });
        return .{ .text = r, .ty = p.ty };
    }

    // The types system made sure the value and the type wanted are numbers that can be converted
    fn conversion(g: *Gen, node: ts.Node, want: ?Ty) Allocator.Error!?Value {
        const name = g.text(node.childByFieldName("name").?);
        const v = try g.deref_value(try g.expr(first_argument(node).?, null) orelse return null);
        if (eql(name, "@intFromEnum")) {
            if (g.is_tagged(v.ty)) return try g.tag_of(v);
            return .{ .text = v.text, .ty = .{ .int = g.find_struct(v.ty.enumeration).tag.? } };
        }
        if (eql(name, "@enumFromInt")) return g.enum_from_int(v, want);
        const r = try g.fresh("t");
        const float = if (want) |w| (if (w == .optional) w.optional.* else w) else f64_ty;
        const to_float = if (float == .float) float else f64_ty;
        if (eql(name, "@floatFromInt")) {
            try g.emit("{s} = {s} {s} {s} to {s}", .{ r, if (v.ty.int.signed) "sitofp" else "uitofp", try g.llvm(v.ty), v.text, try g.llvm(to_float) });
            return .{ .text = r, .ty = to_float };
        }
        if (eql(name, "@floatCast")) {
            if (v.ty.float == to_float.float) return v;
            try g.emit(
                "{s} = {s} {s} {s} to {s}",
                .{ r, if (v.ty.float > to_float.float) "fptrunc" else "fpext", try g.llvm(v.ty), v.text, try g.llvm(to_float) },
            );
            return .{ .text = r, .ty = to_float };
        }
        if (eql(name, "@intFromPtr")) {
            try g.emit("{s} = ptrtoint ptr {s} to i64", .{ r, v.text });
            return .{ .text = r, .ty = .{ .int = syntax.int_types.get("usize").? } };
        }
        const wanted = want orelse return null;
        const to = if (wanted == .optional) wanted.optional.* else wanted;
        const n = to.int;
        if (eql(name, "@intFromFloat")) {
            // An `f32` is checked as the `f64` it widens to exactly
            var x = v.text;
            if (v.ty.float == 32) {
                x = try g.fresh("t");
                try g.emit("{s} = fpext float {s} to double", .{ x, v.text });
            }
            const bounds = n.float_bounds();
            const above = try g.fresh("t");
            try g.emit("{s} = fcmp {s} double {s}, {s}", .{ above, if (bounds.inclusive) "oge" else "ogt", x, try float_bits(g, bounds.low) });
            const below = try g.fresh("t");
            try g.emit("{s} = fcmp olt double {s}, {s}", .{ below, x, try float_bits(g, bounds.high) });
            try g.check(above, below, "@quill_float_out_of_bounds");
            try g.emit("{s} = {s} double {s} to {s}", .{ r, if (n.signed) "fptosi" else "fptoui", x, try g.llvm(to) });
            return .{ .text = r, .ty = to };
        }
        if (same(v.ty, to)) return v;
        // Only the bounds the value can pass are checked, by what shifting it leaves, so that no
        // constant is wider than these small ones however many bits the types have
        const from = v.ty.int;
        const t = try g.llvm(v.ty);
        var bounds: [2][]const u8 = .{ "true", "true" };
        // Below the lowest: `to` holds no negatives, or fewer than the value can be
        if (from.signed and (!n.signed or n.bits < from.bits)) {
            bounds[0] = try g.fresh("t");
            if (n.signed) {
                const high = try g.fresh("t");
                try g.emit("{s} = ashr {s} {s}, {d}", .{ high, t, v.text, n.bits - 1 });
                try g.emit("{s} = icmp sge {s} {s}, -1", .{ bounds[0], t, high });
            } else try g.emit("{s} = icmp sge {s} {s}, 0", .{ bounds[0], t, v.text });
        }
        // Above the highest: what's left past `to`'s magnitude bits isn't positive
        if (n.magnitude_bits() < from.magnitude_bits()) {
            const high = try g.fresh("t");
            try g.emit("{s} = {s} {s} {s}, {d}", .{ high, if (from.signed) "ashr" else "lshr", t, v.text, n.magnitude_bits() });
            bounds[1] = try g.fresh("t");
            try g.emit("{s} = icmp {s} {s} {s}, 0", .{ bounds[1], if (from.signed) "sle" else "ule", t, high });
        }
        try g.check(bounds[0], bounds[1], "@quill_int_cast_truncated");
        if (n.bits == from.bits) return .{ .text = v.text, .ty = to };
        const resize = if (n.bits < from.bits) "trunc" else if (from.signed) "sext" else "zext";
        try g.emit("{s} = {s} {s} {s} to {s}", .{ r, resize, try g.llvm(v.ty), v.text, try g.llvm(to) });
        return .{ .text = r, .ty = to };
    }

    // Panics with `panic` unless both hold
    fn check(g: *Gen, a: []const u8, b: []const u8, panic: []const u8) Allocator.Error!void {
        const both = try g.fresh("t");
        try g.emit("{s} = and i1 {s}, {s}", .{ both, a, b });
        const ok = try g.fresh("fits");
        const bad = try g.fresh("doesnt");
        try g.terminate("br i1 {s}, label {s}, label {s}", .{ both, ok, bad });
        try g.label(bad);
        try g.emit("call void {s}()", .{panic});
        try g.terminate("unreachable", .{});
        try g.label(ok);
    }

    fn binary(g: *Gen, node: ts.Node, want: ?Ty) Allocator.Error!?Value {
        const op = g.text(node.childByFieldName("operator").?);
        // Arithmetic gives its literals the type wanted of it, as the types system does
        const given: ?Ty = if (!keeps_type(op)) null else if (want) |w| (if (w == .optional) w.optional.* else w) else null;
        if (eql(op, "&&") or eql(op, "||")) return g.short_circuit(node, eql(op, "&&"));
        // `maybe == null`
        const left = node.childByFieldName("left").?;
        const right = node.childByFieldName("right").?;
        if (kind(left) == .null or kind(right) == .null) {
            const v = try g.expr(if (kind(left) == .null) right else left, null) orelse return null;
            const there = try g.present(v);
            if (eql(op, "!=")) return .{ .text = there, .ty = .boolean };
            const out = try g.fresh("t");
            try g.emit("{s} = xor i1 {s}, true", .{ out, there });
            return .{ .text = out, .ty = .boolean };
        }
        if (eql(op, "==") or eql(op, "!=")) if (try g.tag_name(left) != null or try g.tag_name(right) != null) {
            const tag_node = if (try g.tag_name(left) != null) left else right;
            const other = try g.deref_value(try g.expr(if (tag_node.eql(left)) right else left, null) orelse return null);
            const name = (try g.tag_name(tag_node)).?;
            const out = try g.fresh("t");
            if (g.is_tagged(other.ty)) {
                const tag = try g.tag_of(other);
                const index = g.find_struct(other.ty.structure).variant_index(name).?;
                try g.emit("{s} = icmp {s} {s} {s}, {d}", .{ out, comparison(op, tag.ty), try g.llvm(tag.ty), tag.text, index });
                return .{ .text = out, .ty = .boolean };
            }
            const constant = try g.tag_value(name, other.ty) orelse return null;
            try g.emit("{s} = icmp {s} {s} {s}, {s}", .{ out, comparison(op, other.ty), try g.llvm(other.ty), other.text, constant.text });
            return .{ .text = out, .ty = .boolean };
        };
        // A literal on either side takes the other side's type: `c == 97` with `c: u8`. What's shifted
        // is the type wanted, and a literal it's shifted by is its type.
        var l: Value = undefined;
        var r: Value = undefined;
        if (is_shift(op)) {
            l = try g.expr(left, given) orelse return null;
            r = try g.expr(right, l.ty) orelse return null;
        } else if (kind(left) == .integer or kind(left) == .float) {
            r = try g.expr(right, given) orelse return null;
            l = try g.expr(left, r.ty) orelse return null;
        } else {
            l = try g.expr(left, given) orelse return null;
            r = try g.expr(right, l.ty) orelse return null;
        }
        if (keeps_type(op)) return try g.operate(op, l, r);
        const out = try g.fresh("t");
        try g.emit(
            "{s} = {s} {s} {s} {s}, {s}",
            .{ out, if (l.ty == .float) "fcmp" else "icmp", comparison(op, l.ty), try g.llvm(l.ty), l.text, r.text },
        );
        return .{ .text = out, .ty = .boolean };
    }

    // `l op r`, for an operator whose result is the type of `l`
    fn operate(g: *Gen, op: []const u8, l: Value, r: Value) Allocator.Error!Value {
        if (l.ty == .int) {
            if (eql(op, "/") or eql(op, "%")) return g.divide(op, l, r);
            if (overflowing(op)) |name| if (g.mode != .fast) return g.checked(name, l, r);
        }
        const out = try g.fresh("t");
        const t = try g.llvm(l.ty);
        if (arithmetic(op, l.ty)) |instr| {
            try g.emit("{s} = {s} {s} {s}, {s}", .{ out, instr, t, l.text, r.text });
        } else if (bitwise(op)) |instr| {
            try g.emit("{s} = {s} {s} {s}, {s}", .{ out, instr, t, l.text, r.text });
        } else {
            const by = try g.shift_amount(r, l.ty.int);
            const instr = if (eql(op, "<<")) "shl" else if (l.ty.int.signed) "ashr" else "lshr";
            try g.emit("{s} = {s} {s} {s}, {s}", .{ out, instr, t, l.text, by });
        }
        return .{ .text = out, .ty = l.ty };
    }

    // Panics if what `name` works out doesn't fit
    fn checked(g: *Gen, name: []const u8, l: Value, r: Value) Allocator.Error!Value {
        const t = try g.llvm(l.ty);
        const intrinsic = try g.print("@llvm.{s}{s}.with.overflow.{s}", .{ if (l.ty.int.signed) "s" else "u", name, t });
        if (!g.intrinsics.contains(intrinsic)) {
            try g.intrinsics.put(g.arena, intrinsic, {});
            try g.strings.appendSlice(g.arena, try g.print("declare {{ {s}, i1 }} {s}({s}, {s})\n", .{ t, intrinsic, t, t }));
        }
        const both = try g.fresh("t");
        try g.emit("{s} = call {{ {s}, i1 }} {s}({s} {s}, {s} {s})", .{ both, t, intrinsic, t, l.text, t, r.text });
        const over = try g.fresh("t");
        try g.emit("{s} = extractvalue {{ {s}, i1 }} {s}, 1", .{ over, t, both });
        const fits = try g.fresh("t");
        try g.emit("{s} = xor i1 {s}, true", .{ fits, over });
        try g.check(fits, "true", "@quill_overflow");
        const out = try g.fresh("t");
        try g.emit("{s} = extractvalue {{ {s}, i1 }} {s}, 0", .{ out, t, both });
        return .{ .text = out, .ty = l.ty };
    }

    // LLVM divides by neither 0 nor, for the lowest integer, -1, whatever the mode. What's left of
    // dividing by -1 is what dividing by 1 leaves.
    fn divide(g: *Gen, op: []const u8, l: Value, r: Value) Allocator.Error!Value {
        const t = try g.llvm(l.ty);
        const known = std.fmt.parseInt(i64, r.text, 10) catch null;
        if (known == null or known.? == 0) {
            const some = try g.fresh("t");
            try g.emit("{s} = icmp ne {s} {s}, 0", .{ some, t, r.text });
            try g.check(some, "true", "@quill_divided_by_zero");
        }
        const out = try g.fresh("t");
        const instr = arithmetic(op, l.ty).?;
        if (!l.ty.int.signed or (known != null and known.? != -1)) {
            try g.emit("{s} = {s} {s} {s}, {s}", .{ out, instr, t, l.text, r.text });
            return .{ .text = out, .ty = l.ty };
        }
        const negates = try g.fresh("t");
        try g.emit("{s} = icmp eq {s} {s}, -1", .{ negates, t, r.text });
        const by = try g.fresh("t");
        try g.emit("{s} = select i1 {s}, {s} 1, {s} {s}", .{ by, negates, t, t, r.text });
        const divided = try g.fresh("t");
        try g.emit("{s} = {s} {s} {s}, {s}", .{ divided, instr, t, l.text, by });
        if (eql(op, "%")) return .{ .text = divided, .ty = l.ty };
        const negated = try g.fresh("t");
        try g.emit("{s} = sub {s} 0, {s}", .{ negated, t, l.text });
        if (g.mode != .fast) {
            // Only the lowest integer is its own negative, besides 0
            const same_bits = try g.fresh("t");
            try g.emit("{s} = icmp eq {s} {s}, {s}", .{ same_bits, t, negated, l.text });
            const some = try g.fresh("t");
            try g.emit("{s} = icmp ne {s} {s}, 0", .{ some, t, l.text });
            const lowest = try g.fresh("t");
            try g.emit("{s} = and i1 {s}, {s}", .{ lowest, same_bits, some });
            const over = try g.fresh("t");
            try g.emit("{s} = and i1 {s}, {s}", .{ over, lowest, negates });
            const fits = try g.fresh("t");
            try g.emit("{s} = xor i1 {s}, true", .{ fits, over });
            try g.check(fits, "true", "@quill_overflow");
        }
        try g.emit("{s} = select i1 {s}, {s} {s}, {s} {s}", .{ out, negates, t, negated, t, divided });
        return .{ .text = out, .ty = l.ty };
    }

    // How far to shift an integer of type `to`, as `to`, as LLVM takes it. It must be under `to`'s
    // bits, which is only checked when it could reach them.
    fn shift_amount(g: *Gen, by: Value, to: syntax.Int) Allocator.Error![]const u8 {
        const n = by.ty.int;
        const t = try g.llvm(by.ty);
        var positive: []const u8 = "true";
        var under: []const u8 = "true";
        if (n.signed) {
            positive = try g.fresh("t");
            try g.emit("{s} = icmp sge {s} {s}, 0", .{ positive, t, by.text });
        }
        const can_reach = n.magnitude_bits() >= 16 or (@as(u32, 1) << @intCast(n.magnitude_bits())) > to.bits;
        if (can_reach) {
            under = try g.fresh("t");
            try g.emit("{s} = icmp {s} {s} {s}, {d}", .{ under, if (n.signed) "slt" else "ult", t, by.text, to.bits });
        }
        try g.check(positive, under, "@quill_shift_too_far");
        if (n.bits == to.bits) return by.text;
        const r = try g.fresh("t");
        try g.emit("{s} = {s} {s} {s} to i{d}", .{ r, if (n.bits < to.bits) "zext" else "trunc", t, by.text, to.bits });
        return r;
    }

    // A constant for the program's whole run, lent as a slice of all of it. A null byte follows the
    // bytes, so a literal can also be given to C as it is.
    fn string(g: *Gen, node: ts.Node, want: ?Ty) Allocator.Error!?Value {
        const bytes = try syntax.unescape(g.arena, g.text(node)) orelse return null;
        const name = try g.constant_bytes(bytes);
        if (want) |w| if (w == .c_pointer) return .{ .text = name, .ty = w };
        const with_ptr = try g.fresh("t");
        try g.emit("{s} = insertvalue {{ ptr, i64 }} poison, ptr {s}, 0", .{ with_ptr, name });
        const r = try g.fresh("t");
        try g.emit("{s} = insertvalue {{ ptr, i64 }} {s}, i64 {d}, 1", .{ r, with_ptr, bytes.len });
        return .{ .text = r, .ty = .{ .slice = try g.boxed(u8_ty) } };
    }

    fn present(g: *Gen, v: Value) Allocator.Error![]const u8 {
        const out = try g.fresh("t");
        if (v.ty == .c_pointer or v.ty.optional.* == .ref) {
            try g.emit("{s} = icmp ne ptr {s}, null", .{ out, v.text });
        } else try g.emit("{s} = extractvalue {s} {s}, 1", .{ out, try g.llvm(v.ty), v.text });
        return out;
    }

    fn unwrap(g: *Gen, v: Value) Allocator.Error!Value {
        const inner = v.ty.optional.*;
        if (inner == .ref) return .{ .text = v.text, .ty = inner };
        const out = try g.fresh("t");
        try g.emit("{s} = extractvalue {s} {s}, 0", .{ out, try g.llvm(v.ty), v.text });
        return .{ .text = out, .ty = inner };
    }

    fn wrap(g: *Gen, v: Value, t: Ty) Allocator.Error!Value {
        if (t.optional.* == .ref) return .{ .text = v.text, .ty = t };
        const with_value = try g.fresh("t");
        try g.emit("{s} = insertvalue {s} poison, {s} {s}, 0", .{ with_value, try g.llvm(t), try g.llvm(v.ty), v.text });
        const out = try g.fresh("t");
        try g.emit("{s} = insertvalue {s} {s}, i1 true, 1", .{ out, try g.llvm(t), with_value });
        return .{ .text = out, .ty = t };
    }

    fn fallback(g: *Gen, node: ts.Node, want: ?Ty) Allocator.Error!?Value {
        const v = try g.expr(node.childByFieldName("value").?, null) orelse return null;
        const t = want orelse v.ty.optional.*;
        const some = try g.fresh("some");
        const none = try g.fresh("none");
        const end = try g.fresh("either");
        try g.terminate("br i1 {s}, label {s}, label {s}", .{ try g.present(v), some, none });
        const handler = node.childByFieldName("handler").?;
        switch (kind(handler)) {
            .arm_return, .arm_break, .arm_continue => {
                try g.label(none);
                try g.statement(handler);
                try g.label(some);
                const there = try g.unwrap(v);
                return if (t == .optional) try g.wrap(there, t) else there;
            },
            else => {},
        }
        try g.label(some);
        var held = try g.unwrap(v);
        if (t == .optional) held = try g.wrap(held, t);
        const from_some = g.block;
        try g.terminate("br label {s}", .{end});
        try g.label(none);
        const other = try g.expr(handler, t) orelse return null;
        const from_none = g.block;
        try g.terminate("br label {s}", .{end});
        try g.label(end);
        const out = try g.fresh("t");
        try g.emit("{s} = phi {s} [ {s}, {s} ], [ {s}, {s} ]", .{ out, try g.llvm(t), held.text, from_some, other.text, from_none });
        return .{ .text = out, .ty = t };
    }

    // `switch (n) { 0 => ..., 1, 2 => ..., else => ... }`. With `gives`, the arms' values are what it gives,
    // of the type `gives` holds, or the first arm's when that's null. Lowering made sure the patterns
    // name each value once and, with no `else`, every value.
    fn switched(g: *Gen, node: ts.Node, gives: ?*?Ty) Allocator.Error!?Value {
        const subject = node.childByFieldName("value").?;
        var v = try g.deref_value(try g.expr(subject, null) orelse return null);
        // A tagged union is switched on by its tag, and an arm can capture what it holds
        const held: ?Ty = if (g.is_tagged(v.ty)) v.ty else null;
        if (held != null) v = try g.tag_of(v);
        const t = try g.llvm(v.ty);
        var cases: std.ArrayList(u8) = .empty;
        var arms: std.ArrayList(struct { body: ts.Node, label: []const u8, node: ts.Node }) = .empty;
        var otherwise: ?[]const u8 = null;
        var i: u32 = 0;
        while (node.namedChild(i)) |arm_node| : (i += 1) {
            if (kind(arm_node) != .switch_arm) continue;
            const label_name = try g.fresh("arm");
            try arms.append(g.arena, .{ .body = arm_node.childByFieldName("body").?, .label = label_name, .node = arm_node });
            if (arm_node.childByFieldName("default") != null) otherwise = label_name;
            var j: u32 = 0;
            while (arm_node.namedChild(j)) |pattern| : (j += 1) {
                if (!eql(arm_node.fieldNameForNamedChild(j) orelse "", "pattern")) continue;
                const p = if (kind(pattern) == .negative)
                    try g.print("-{s}", .{try std.mem.replaceOwned(
                        u8,
                        g.arena,
                        g.text(pattern.namedChild(0).?),
                        "_",
                        "",
                    )})
                else if (held) |u|
                    try g.print("{d}", .{g.find_struct(u.structure).variant_index(g.text(pattern.childByFieldName("name").?)).?})
                else
                    (try g.expr(pattern, v.ty) orelse return null).text;
                try cases.appendSlice(g.arena, try g.print("{s} {s}, label {s} ", .{ t, p, label_name }));
            }
        }
        const unmatched = otherwise orelse try g.fresh("unmatched");
        const join = try g.fresh("switched");
        try g.terminate("switch {s} {s}, label {s} [ {s}]", .{ t, v.text, unmatched, cases.items });
        var incoming: std.ArrayList(Incoming) = .empty;
        for (arms.items) |a| {
            try g.label(a.label);
            if (held) |u| if (a.node.childByFieldName("capture")) |c| try g.bind_variant(subject, u, a.node, c);
            switch (kind(a.body)) {
                .block => try g.block_stmts(a.body),
                .arm_return, .arm_break, .arm_continue => try g.statement(a.body),
                .bare_assignment => try g.assignment(a.body),
                else => if (gives) |want| {
                    const r = try g.expr(a.body, want.*) orelse return null;
                    if (want.* == null) want.* = r.ty;
                    if (!g.ended) try incoming.append(g.arena, .{ .value = r.text, .block = g.block });
                } else {
                    _ = try g.expr(a.body, null);
                },
            }
            if (!g.ended) try g.terminate("br label {s}", .{join});
        }
        if (otherwise == null) {
            try g.label(unmatched);
            try g.terminate("unreachable", .{});
        }
        try g.label(join);
        const want = gives orelse return .{ .text = "", .ty = .void };
        const result = want.* orelse return .{ .text = "", .ty = .void };
        // Every arm left, so nothing gets here
        if (incoming.items.len == 0) {
            try g.terminate("unreachable", .{});
            return .{ .text = "poison", .ty = result };
        }
        var phi: std.ArrayList(u8) = .empty;
        for (incoming.items, 0..) |in, n| {
            if (n > 0) try phi.appendSlice(g.arena, ", ");
            try phi.appendSlice(g.arena, try g.print("[ {s}, {s} ]", .{ in.value, in.block }));
        }
        const out = try g.fresh("t");
        try g.emit("{s} = phi {s} {s}", .{ out, try g.llvm(result), phi.items });
        return .{ .text = out, .ty = result };
    }

    // `.circle => |r|`: `r` is a copy of what's held, or with `|&mut r|` where it's held
    fn bind_variant(g: *Gen, subject: ts.Node, t: Ty, arm_node: ts.Node, capture: ts.Node) Allocator.Error!void {
        const st = g.find_struct(t.structure);
        var i: u32 = 0;
        const pattern = while (arm_node.namedChild(i)) |p| : (i += 1) {
            if (eql(arm_node.fieldNameForNamedChild(i) orelse "", "pattern")) break p;
        } else return;
        const index = st.variant_index(g.text(pattern.childByFieldName("name").?)).?;
        const p = try g.through_refs(try g.place(subject) orelse return);
        const payload = try g.payload_of(p, st, index);
        const name = g.text(capture.childByFieldName("name").?);
        if (capture.childByFieldName("borrow") == null) {
            const v = try g.load(payload);
            try g.emit("store {s} {s}, ptr {s}", .{ try g.llvm(v.ty), v.text, try g.new_local(name, payload.ty) });
            return;
        }
        try g.emit("store ptr {s}, ptr {s}", .{ payload.ptr, try g.new_local(name, .{ .ref = try g.boxed(payload.ty) }) });
    }

    // A reference to an enum or a union is switched on and compared as what it points to
    fn deref_value(g: *Gen, v: Value) Allocator.Error!Value {
        var at = v;
        while (at.ty == .ref) {
            const inner = at.ty.ref.*;
            if (inner != .enumeration and inner != .structure and inner != .ref) return at;
            if (inner == .structure and g.find_struct(inner.structure).kind == .structure) return at;
            at = try g.load(.{ .ptr = at.text, .ty = inner, .shared = true });
        }
        return at;
    }

    // Checked: an integer no variant has is a panic, as in Zig
    fn enum_from_int(g: *Gen, v: Value, want: ?Ty) Allocator.Error!?Value {
        const t = (if (want) |w| (if (w == .optional) w.optional.* else w) else null) orelse return null;
        const st = g.find_struct(t.enumeration);
        const n = v.ty.int;
        const lt = try g.llvm(v.ty);
        var any: []const u8 = "false";
        for (st.variants) |variant| {
            if (variant.value < n.min() or variant.value > n.max()) continue;
            const is = try g.fresh("t");
            try g.emit("{s} = icmp eq {s} {s}, {d}", .{ is, lt, v.text, variant.value });
            const either = try g.fresh("t");
            try g.emit("{s} = or i1 {s}, {s}", .{ either, any, is });
            any = either;
        }
        try g.check(any, "true", "@quill_invalid_enum");
        const tag = st.tag.?;
        if (tag.bits == n.bits) return .{ .text = v.text, .ty = t };
        const r = try g.fresh("t");
        try g.emit("{s} = {s} {s} {s} to i{d}", .{ r, if (tag.bits < n.bits) "trunc" else if (n.signed) "sext" else "zext", lt, v.text, tag.bits });
        return .{ .text = r, .ty = t };
    }

    // `if (c) a else b`, and `if (maybe) |v| v.x else 0`. With `giving`, the value of the branch taken,
    // of the type wanted, or the first branch's.
    fn branched(g: *Gen, node: ts.Node, want: ?Ty, giving: bool) Allocator.Error!?Value {
        const then = try g.fresh("then");
        const otherwise = try g.fresh("else");
        const end = try g.fresh("endif");
        if (node.childByFieldName("capture")) |capture| {
            try g.unwrap_into(node.childByFieldName("condition").?, capture, then, otherwise);
        } else {
            const c = try g.expr(node.childByFieldName("condition").?, .boolean) orelse return null;
            try g.terminate("br i1 {s}, label {s}, label {s}", .{ c.text, then, otherwise });
            try g.label(then);
        }
        const a = try g.expr(node.childByFieldName("consequence").?, if (giving) want else null) orelse return null;
        const t = if (giving) a.ty else Ty.void;
        const from_then = g.block;
        try g.terminate("br label {s}", .{end});
        try g.label(otherwise);
        const b = try g.expr(node.childByFieldName("alternative").?, if (giving) t else null) orelse return null;
        const from_else = g.block;
        try g.terminate("br label {s}", .{end});
        try g.label(end);
        if (t == .void) return .{ .text = "", .ty = .void };
        const out = try g.fresh("t");
        try g.emit("{s} = phi {s} [ {s}, {s} ], [ {s}, {s} ]", .{ out, try g.llvm(t), a.text, from_then, b.text, from_else });
        return .{ .text = out, .ty = t };
    }

    fn short_circuit(g: *Gen, node: ts.Node, is_and: bool) Allocator.Error!?Value {
        const l = try g.expr(node.childByFieldName("left").?, .boolean) orelse return null;
        const from_left = g.block;
        const right = try g.fresh("rhs");
        const end = try g.fresh("logic");
        if (is_and) {
            try g.terminate("br i1 {s}, label {s}, label {s}", .{ l.text, right, end });
        } else {
            try g.terminate("br i1 {s}, label {s}, label {s}", .{ l.text, end, right });
        }
        try g.label(right);
        const r = try g.expr(node.childByFieldName("right").?, .boolean) orelse return null;
        const from_right = g.block;
        try g.label(end);
        const out = try g.fresh("t");
        try g.emit("{s} = phi i1 [ {s}, {s} ], [ {s}, {s} ]", .{ out, if (is_and) "false" else "true", from_left, r.text, from_right });
        return .{ .text = out, .ty = .boolean };
    }

    fn struct_literal(g: *Gen, node: ts.Node, want: ?Ty) Allocator.Error!?Value {
        const t = want orelse {
            try g.unsupported(node, "a struct literal whose type isn't known from where it's used");
            return null;
        };
        const st = g.find_struct(t.structure);
        const tmp = try g.slot("literal", t);
        if (st.kind != .structure) {
            // One variant, given what it holds
            const given = node.namedChild(0).?;
            const index = st.variant_index(g.text(given.childByFieldName("name").?)).?;
            const v = try g.expr(given.childByFieldName("value").?, try g.field_ty(st, index)) orelse return null;
            const at = try g.payload_of(.{ .ptr = tmp, .ty = t, .shared = false }, st, index);
            try g.emit("store {s} {s}, ptr {s}", .{ try g.llvm(v.ty), v.text, at.ptr });
            if (st.kind == .tagged_union) try g.store_tag(st, tmp, index);
            return try g.load(.{ .ptr = tmp, .ty = t, .shared = false });
        }
        try g.store_fields(node, st, tmp);
        return try g.load(.{ .ptr = tmp, .ty = t, .shared = false });
    }

    // Given in the literal, or the field's default
    fn store_fields(g: *Gen, literal: ?ts.Node, st: StructDecl, ptr: []const u8) Allocator.Error!void {
        const decl = g.struct_nodes.get(st.name).?;
        const t: Ty = .{ .structure = st.name };
        for (st.fields, 0..) |f, index| {
            const ft = try g.field_ty(st, index);
            const given = if (literal) |l| given_field(g, l, f.name) else null;
            const value_node = given orelse default_of(g, decl, f.name) orelse continue;
            const v = try g.expr(value_node, ft) orelse continue;
            const at = try g.fresh("t");
            try g.emit("{s} = getelementptr inbounds {s}, ptr {s}, i32 0, i32 {d}", .{ at, try g.llvm(t), ptr, index });
            try g.emit("store {s} {s}, ptr {s}", .{ try g.llvm(ft), v.text, at });
        }
    }

    fn array_literal(g: *Gen, node: ts.Node, want: ?Ty) Allocator.Error!?Value {
        const t = want orelse {
            try g.unsupported(node, "an array literal whose type isn't known from where it's used");
            return null;
        };
        const tmp = try g.slot("literal", t);
        var index: u64 = 0;
        var i: u32 = 0;
        while (node.namedChild(i)) |item| : (i += 1) {
            if (kind(item) == .comment) continue;
            const v = try g.expr(item, t.array.item.*) orelse return null;
            const at = try g.item_at(.{ .ptr = tmp, .ty = t, .shared = false }, try g.print("{d}", .{index}));
            try g.emit("store {s} {s}, ptr {s}", .{ try g.llvm(v.ty), v.text, at.ptr });
            index += 1;
        }
        return try g.load(.{ .ptr = tmp, .ty = t, .shared = false });
    }

    fn call_form(g: *Gen, node: ts.Node, want: ?Ty) Allocator.Error!?Value {
        return switch (kind(node)) {
            .call_expression => g.call(node, .cannot_fail, want),
            .try_expression => g.call(node.childByFieldName("value").?, .propagate, want),
            .catch_expression => g.call(node.childByFieldName("value").?, .{ .handle = node }, want),
            else => unreachable,
        };
    }

    // `handle` is the whole `catch` expression
    const OnError = union(enum) { cannot_fail, propagate, handle: ts.Node };

    fn call(g: *Gen, node: ts.Node, on_error: OnError, want: ?Ty) Allocator.Error!?Value {
        const p = try g.prepare(node) orelse return null;
        if (p.f.builtin) |b| switch (b) {
            .node => return try g.add_node(node, p),
            .resource => return try g.add_resource(node, p),
            else => {},
        };
        return g.make_call(node, p, on_error, want);
    }

    fn make_call(g: *Gen, node: ts.Node, p: Prepared, on_error: OnError, want: ?Ty) Allocator.Error!?Value {
        const f = p.f;
        const args = p.args;
        const values = p.values;
        const ret_ty = p.ret_ty;
        const ret = p.ret;
        if (!f.can_fail()) {
            if (f.builtin) |b| switch (b) {
                .start => return .{ .text = try g.start_future(p, false), .ty = ret_ty },
                .await_call, .cancel => {
                    const r = try g.await_future(node, p);
                    return if (r) |given| .{ .text = given, .ty = ret_ty } else .{ .text = "", .ty = .void };
                },
                else => {},
            };
            if (f.snapshots() and !g.in_snapshot()) try g.copy_if_logging(f, values);
            if (f.suspends()) {
                const r = try g.awaited(node, f, ret, args);
                const v: Value = if (r) |given| .{ .text = given, .ty = ret_ty } else .{ .text = "", .ty = .void };
                if (f.undo() != null) try g.record_undo(f, values, if (ret_ty == .void) null else v);
                return v;
            }
            if (is_c(f)) {
                const v = try g.c_call(f, values, p.tys);
                if (f.undo() != null) try g.record_undo(f, values, if (ret_ty == .void) null else v);
                return v;
            }
            if (ret_ty == .void) {
                try g.emit("call void {s}({s})", .{ try g.symbol(f), args });
                if (f.undo() != null) try g.record_undo(f, values, null);
                return .{ .text = "", .ty = .void };
            }
            const r = try g.fresh("t");
            try g.emit("{s} = call {s} {s}({s})", .{ r, ret, try g.symbol(f), args });
            const v: Value = .{ .text = r, .ty = ret_ty };
            if (f.undo() != null) try g.record_undo(f, values, v);
            return v;
        }
        return g.fallible_call(node, p, on_error, want);
    }

    // A call with what it's given worked out, before it's made
    const Prepared = struct { f: *const FnDecl, args: []const u8, values: []const Value, tys: []const Ty, ret_ty: Ty, ret: []const u8 };

    fn prepare(g: *Gen, node: ts.Node) Allocator.Error!?Prepared {
        const callee_node = node.childByFieldName("function").?;
        var args: std.ArrayList(u8) = .empty;
        var receiver: ?Receiver = null;
        const key = try lower.call_key(
            g.arena,
            if (g.self) |s| s.name else "",
            g.modules.of(node).path,
            node.startByte(),
        );
        const instance = g.program.instance_calls.get(key);
        const name = if (instance) |made|
            made.name
        else if (try g.substituted_callee(callee_node)) |subst_name|
            subst_name
        else
            try g.callee(node, callee_node, &receiver) orelse return null;
        const f = g.find_fn(name) orelse {
            try g.report(callee_node, "`{s}` can't be compiled yet", .{name});
            return null;
        };
        const arg_nodes = node.childByFieldName("arguments").?;
        const in_build = if (f.builtin) |b| b == .node or b == .resource else false;
        if (in_build) {
            const object = callee_node.childByFieldName("value").?;
            receiver = .{ .node = object, .place = try g.place(object) orelse return null };
        }
        var values: std.ArrayList(Value) = .empty;
        var tys: std.ArrayList(Ty) = .empty;
        // `alloc.alloc(i64, n)`: the type is part of the name, not an argument
        var n: u32 = if (f.builtin != null and takes_type(@tagName(f.builtin.?))) first_index(arg_nodes) + 1 else 0;
        // `max(Point, p, q)`: the types are part of the copy called, not arguments
        var ordinal: usize = 0;
        for (f.params, 0..) |p, i| {
            const pt = try g.param_ty(p) orelse return null;
            const given = if (i == 0 and receiver != null) try g.receiver_arg(receiver.?, pt) else blk: {
                while (arg_nodes.namedChild(n)) |a| : (n += 1) {
                    if (kind(a) == .comment) continue;
                    if (instance) |made| if (std.mem.indexOfScalar(usize, made.types, ordinal) != null) {
                        ordinal += 1;
                        continue;
                    };
                    break;
                }
                const a = arg_nodes.namedChild(n) orelse return null;
                n += 1;
                ordinal += 1;
                break :blk if (keeps(p)) try g.address_of(a, pt) else try g.expr(a, pt);
            };
            var v = given orelse return null;
            if (pt == .structure and (eql(pt.structure, "std.Build.AnyNode") or eql(pt.structure, "std.Build.AnyTarget"))) {
                v = try g.same_id(v, pt);
            }
            try values.append(g.arena, v);
            // A node is given another in place of what it returns
            try tys.append(g.arena, if (in_build) v.ty else pt);
            if (i > 0) try args.appendSlice(g.arena, ", ");
            try args.appendSlice(g.arena, try g.print("{s} {s}", .{ try g.llvm(pt), v.text }));
        }
        return .{
            .f = f,
            .args = args.items,
            .values = values.items,
            .tys = tys.items,
            .ret_ty = try g.ty_of_effects(f.returns) orelse Ty.void,
            .ret = try g.return_llvm(f),
        };
    }

    // A `Node(T)` as an `AnyNode`, or a program or package as an `AnyTarget`, which hold the same
    fn same_id(g: *Gen, v: Value, any: Ty) Allocator.Error!Value {
        const id = try g.fresh("t");
        try g.emit("{s} = extractvalue {s} {s}, 0", .{ id, try g.llvm(v.ty), v.text });
        return g.with_id(id, any);
    }

    fn with_id(g: *Gen, id: []const u8, t: Ty) Allocator.Error!Value {
        const out = try g.fresh("t");
        try g.emit("{s} = insertvalue {s} poison, i64 {s}, 0", .{ out, try g.llvm(t), id });
        return .{ .text = out, .ty = t };
    }

    // The build the runtime knows, which is all a `std.Build` holds
    fn build_in(g: *Gen, b: Value) Allocator.Error![]const u8 {
        const build = try g.fresh("t");
        try g.emit("{s} = load ptr, ptr {s}", .{ build, b.text });
        return build;
    }

    // `b.add(f, ...)`: the runtime keeps what `f` is given, and what's known of the call
    fn add_node(g: *Gen, node: ts.Node, p: Prepared) Allocator.Error!Value {
        const f = g.find_fn(p.f.builtin.?.node).?;
        const given = try g.given_ty(p.tys[1..]);
        const record = try g.fresh("t");
        try g.allocas.appendSlice(g.arena, try g.print("  {s} = alloca {s}\n", .{ record, given }));
        for (p.values[1..], p.tys[1..], 0..) |v, t, i| {
            const at = try g.fresh("t");
            try g.emit("{s} = getelementptr {s}, ptr {s}, i32 0, i32 {d}", .{ at, given, record, i });
            try g.emit("store {s} {s}, ptr {s}", .{ try g.llvm(t), v.text, at });
        }
        const spec = try g.node_spec(node, f, p.tys[1..]);
        const id = try g.fresh("t");
        try g.emit("{s} = call i64 @quill_build_add(ptr {s}, ptr {s}, ptr {s})", .{ id, try g.build_in(p.values[0]), spec, record });
        return g.with_id(id, p.ret_ty);
    }

    fn add_resource(g: *Gen, node: ts.Node, p: Prepared) Allocator.Error!Value {
        const value = try g.slot("shared", p.tys[1]);
        try g.emit("store {s} {s}, ptr {s}", .{ try g.llvm(p.tys[1]), p.values[1].text, value });
        const id = try g.fresh("t");
        try g.emit("{s} = call i64 @quill_build_resource(ptr {s}, ptr {s}, i64 {s}, ptr {s}, ptr {s}, i64 {d})", .{
            id,
            try g.build_in(p.values[0]),
            value,
            try g.size_of(p.tys[1]),
            try g.constant_bytes(g.text(first_argument(node).?)),
            try g.constant_bytes(g.modules.of(node).path),
            node.startPoint().row + 1,
        });
        return g.with_id(id, p.ret_ty);
    }

    // What a node is given, one after another
    fn given_ty(g: *Gen, tys: []const Ty) Allocator.Error![]const u8 {
        var fields: std.ArrayList(u8) = .empty;
        for (tys, 0..) |t, i| {
            if (i > 0) try fields.appendSlice(g.arena, ", ");
            try fields.appendSlice(g.arena, try g.llvm(t));
        }
        return g.print("{{ {s} }}", .{fields.items});
    }

    // What the runtime is told of a node, laid out as `Spec` in `graph.zig`
    fn node_spec(g: *Gen, node: ts.Node, f: *const FnDecl, tys: []const Ty) Allocator.Error![]const u8 {
        const given = try g.given_ty(tys);
        var name = try g.print("node.{s}", .{f.name});
        for (tys) |t| name = try g.print("{s}{s}", .{ name, if (gives_node(t) != null) " node" else " value" });
        if (!g.nodes.contains(name)) try g.nodes.put(g.arena, name, .{ .f = f, .tys = tys, .node = node });
        var ordered: std.ArrayList([]const u8) = .empty;
        for (f.effects) |e| {
            const commutes = g.commuting.get(e.name) orelse continue;
            if (!commutes) try ordered.append(g.arena, e.name);
        }
        if (f.does_io()) try ordered.append(g.arena, "io");
        var uses: std.ArrayList([]const u8) = .empty;
        var takes = f.params;
        if (takes.len > 0 and syntax.takes_run(takes[0])) takes = takes[1..];
        for (tys, takes, 0..) |t, p, i| {
            const at = try g.print("i64 ptrtoint (ptr getelementptr ({s}, ptr null, i32 0, i32 {d}) to i64)", .{ given, i });
            if (gives_node(t) != null) {
                try uses.append(g.arena, try g.print("{s} {{ {s}, i64 0, i64 0, {s} }}", .{ use_ty, at, try g.no_states() }));
                continue;
            }
            if (syntax.shared_type(p) == null) continue;
            const changes: u1 = for (p.effects) |e| {
                if (eql(e.name, "refmut")) break 1;
            } else 0;
            const before = uses.items.len;
            for (p.effects) |e| for (g.program.machines) |m| if (eql(m.name, e.name)) try uses.append(
                g.arena,
                try g.print("{s} {{ {s}, i64 1, i64 {d}, {s} }}", .{ use_ty, at, changes, try g.use_states(e, m) }),
            );
            if (uses.items.len == before) try uses.append(
                g.arena,
                try g.print("{s} {{ {s}, i64 1, i64 {d}, {s} }}", .{ use_ty, at, changes, try g.no_states() }),
            );
        }
        const returns = try g.ty_of_effects(f.returns) orelse Ty.void;
        var given_back: std.ArrayList([]const u8) = .empty;
        const known = returns == .void or try g.pieces(returns, try g.llvm(returns), "", &given_back);
        var taken: std.ArrayList([]const u8) = .empty;
        var cached = known and for (f.effects) |e| {
            for ([_][]const u8{ "fails", "suspends", "std.Build.files", "std.heap.allocates" }) |allowed| {
                if (eql(e.name, allowed)) break;
            } else break false;
        } else true;
        for (tys, takes, 0..) |t, p, i| {
            const path = try g.print(", i32 {d}", .{i});
            if (syntax.shared_type(p) != null) {
                cached = false;
            } else if (gives_node(t) != null) {
                try taken.append(g.arena, try g.piece(3, given, path, 0));
            } else if (!try g.pieces(t, given, path, &taken)) cached = false;
        }
        const start = node.startPoint();
        g.string_count += 1;
        const spec = try g.print("@node.{d}", .{g.string_count});
        const fields = try g.print(
            "{s}, {s}, i64 {d}, i64 {d}, i64 {d}, i64 {s}, i64 {s}, ptr @\"quill.async.{s}\", {s}, {s}, ptr @\"quill.errors\", {s}, i64 {d}, i64 {d}, {s}, {s}",
            .{
                try g.constant_text(g.text(first_argument(node).?)),
                try g.constant_text(g.modules.of(node).path),
                start.row + 1,
                @intFromBool(f.can_fail()),
                @intFromBool(f.is_irrevocable()),
                if (returns == .void) "0" else try g.print(known_size, .{try g.llvm(returns)}),
                try g.print(known_size, .{given}),
                name,
                try g.constant_texts(ordered.items),
                try g.constant_list(use_ty, uses.items),
                try g.constant_text(f.name),
                @intFromBool(cached),
                @intFromBool(known),
                try g.constant_list(piece_ty, taken.items),
                try g.constant_list(piece_ty, given_back.items),
            },
        );
        try g.strings.appendSlice(g.arena, try g.print(
            "{s} = private unnamed_addr constant {{ {s}, {s}, i64, i64, i64, i64, i64, ptr, {s}, {s}, ptr, {s}, i64, i64, {s}, {s} }} {{ {s} }}\n",
            .{ spec, text_ty, text_ty, text_ty, text_ty, text_ty, text_ty, text_ty, fields },
        ));
        return spec;
    }

    // What a value holds, without the bytes between, which could be anything. Whether that's all of it.
    fn pieces(g: *Gen, t: Ty, whole: []const u8, path: []const u8, out: *std.ArrayList([]const u8)) Allocator.Error!bool {
        switch (t) {
            .int => |n| try out.append(g.arena, try g.piece(0, whole, path, (n.bits + 7) / 8)),
            .float => |bits| try out.append(g.arena, try g.piece(0, whole, path, bits / 8)),
            .boolean => try out.append(g.arena, try g.piece(0, whole, path, 1)),
            .enumeration => |name| return g.pieces(.{ .int = g.find_struct(name).tag.? }, whole, path, out),
            .slice => |item| {
                const size = switch (item.*) {
                    .int => |n| if (@popCount(n.bits) == 1 and n.bits >= 8) n.bits / 8 else return false,
                    .float => |bits| bits / 8,
                    else => return false,
                };
                try out.append(g.arena, try g.piece(1, whole, path, size));
            },
            .structure => |name| {
                if (eql(name, "std.Build.File")) {
                    try out.append(g.arena, try g.piece(2, whole, path, 0));
                    return true;
                }
                const st = g.find_struct(name);
                if (st.kind != .structure) return false;
                for (0..st.fields.len) |i| {
                    if (!try g.pieces(try g.field_ty(st, i), whole, try g.print("{s}, i32 {d}", .{ path, i }), out)) return false;
                }
            },
            else => return false,
        }
        return true;
    }

    // As `Piece` in `graph.zig`
    fn piece(g: *Gen, what: u8, whole: []const u8, path: []const u8, size: u64) Allocator.Error![]const u8 {
        return g.print(
            "{s} {{ i64 {d}, i64 ptrtoint (ptr getelementptr ({s}, ptr null, i32 0{s}) to i64), i64 {d} }}",
            .{ piece_ty, what, whole, path, size },
        );
    }

    const piece_ty = "{ i64, i64, i64 }";
    const known_size = "ptrtoint (ptr getelementptr ({s}, ptr null, i32 1) to i64)";
    const text_ty = "{ ptr, i64 }";
    const use_ty = "{ i64, i64, i64, { ptr, i64 }, { ptr, i64 }, { ptr, i64 }, { ptr, i64 }, { ptr, i64 } }";

    fn no_states(g: *Gen) Allocator.Error![]const u8 {
        const none = try g.constant_text("");
        return g.print("{s}, {s}, {s}, {s}, {s}", .{ none, none, none, none, try g.constant_texts(&.{}) });
    }

    // `Schema<empty -> migrated>`, and where such a value may start and end
    fn use_states(g: *Gen, e: Effect, m: syntax.Machine) Allocator.Error![]const u8 {
        const said = e.args[0];
        const arrow = std.mem.indexOf(u8, said, " -> ");
        var starts: []const u8 = "";
        var ends: std.ArrayList([]const u8) = .empty;
        for (m.states) |state| for (state.effects) |x| {
            if (eql(x.name, "start")) starts = state.name;
            if (eql(x.name, "end")) try ends.append(g.arena, state.name);
        };
        const dot = std.mem.lastIndexOfScalar(u8, m.name, '.');
        return g.print("{s}, {s}, {s}, {s}, {s}", .{
            try g.constant_text(if (dot) |i| m.name[i + 1 ..] else m.name),
            try g.constant_text(if (arrow) |i| said[0..i] else said),
            try g.constant_text(if (arrow) |i| said[i + 4 ..] else said),
            try g.constant_text(starts),
            try g.constant_texts(ends.items),
        });
    }

    fn constant_bytes(g: *Gen, bytes: []const u8) Allocator.Error![]const u8 {
        g.string_count += 1;
        const name = try g.print("@str.{d}", .{g.string_count});
        try g.strings.appendSlice(g.arena, try g.print("{s} = private unnamed_addr constant [{d} x i8] c\"", .{ name, bytes.len + 1 }));
        for (bytes) |b| {
            if (b >= ' ' and b <= '~' and b != '"' and b != '\\') {
                try g.strings.append(g.arena, b);
            } else try g.strings.appendSlice(g.arena, try g.print("\\{X:0>2}", .{b}));
        }
        try g.strings.appendSlice(g.arena, "\\00\"\n");
        return name;
    }

    fn constant_text(g: *Gen, bytes: []const u8) Allocator.Error![]const u8 {
        return g.print("{s} {{ ptr {s}, i64 {d} }}", .{ text_ty, try g.constant_bytes(bytes), bytes.len });
    }

    fn constant_texts(g: *Gen, list: []const []const u8) Allocator.Error![]const u8 {
        const items = try g.arena.alloc([]const u8, list.len);
        for (list, items) |bytes, *item| item.* = try g.constant_text(bytes);
        return g.constant_list(text_ty, items);
    }

    // Where constants of one type are, and how many
    fn constant_list(g: *Gen, t: []const u8, items: []const []const u8) Allocator.Error![]const u8 {
        g.string_count += 1;
        const name = try g.print("@list.{d}", .{g.string_count});
        try g.strings.appendSlice(g.arena, try g.print("{s} = private unnamed_addr constant [{d} x {s}] [{s}]\n", .{
            name, items.len, t, try std.mem.join(g.arena, ", ", items),
        }));
        return g.print("{s} {{ ptr {s}, i64 {d} }}", .{ text_ty, name, items.len });
    }

    // For each function nodes call, and each way they're given what it takes, a call the runtime can start
    fn node_calls(g: *Gen) Allocator.Error!void {
        if (g.nodes.count() == 0) return;
        for (g.nodes.keys(), g.nodes.values()) |name, call_made| {
            const runs = try g.arena.create(FnDecl);
            runs.* = .{
                .name = name,
                .params = &.{.{ .name = "task", .effects = &.{.{ .name = "[*c]u8" }} }},
                .effects = if (call_made.f.suspends()) &.{
                    .{ .name = "fails" },
                    .{ .name = "suspends" },
                } else &.{
                    .{ .name = "fails" },
                },
                .body = &.{},
                .sends = call_made.f.sends,
            };
            try g.node_call(runs, call_made);
            try g.async_wrapper(runs);
        }
    }

    fn node_call(g: *Gen, runs: *const FnDecl, call_made: NodeCall) Allocator.Error!void {
        const f = call_made.f;
        g.begin_function(runs);
        try g.lines.begin_made(g.arena, "node", f);
        g.ret_slot = "%ret";
        try g.allocas.appendSlice(g.arena, "  %ret = alloca i16\n");
        if (f.suspends()) try g.begin_coroutine("i16");
        const in_cache = try g.fresh("t");
        try g.emit("{s} = call i1 @quill_task_restore(ptr %p.task)", .{in_cache});
        const restored = try g.fresh("restored");
        const runs_it = try g.fresh("runs");
        try g.terminate("br i1 {s}, label {s}, label {s}", .{ in_cache, restored, runs_it });
        try g.label(restored);
        try g.return_with("0");
        try g.label(runs_it);
        const record = try g.fresh("t");
        try g.emit("{s} = call ptr @quill_task_given(ptr %p.task)", .{record});
        const given = try g.given_ty(call_made.tys);
        var values: std.ArrayList(Value) = .empty;
        var tys: std.ArrayList(Ty) = .empty;
        var args: std.ArrayList(u8) = .empty;
        var n: usize = 0;
        for (f.params, 0..) |p, i| {
            const pt = try g.param_ty(p) orelse return;
            const v: Value = if (i == 0 and syntax.takes_run(p)) try g.node_run() else blk: {
                defer n += 1;
                const at = try g.fresh("t");
                try g.emit("{s} = getelementptr {s}, ptr {s}, i32 0, i32 {d}", .{ at, given, record, n });
                const node = gives_node(call_made.tys[n]) != null;
                const shared = syntax.shared_type(p) != null;
                if (!node and !shared) break :blk try g.load(.{ .ptr = at, .ty = pt, .shared = true });
                const id = try g.fresh("t");
                try g.emit("{s} = load i64, ptr {s}", .{ id, at });
                const where = try g.fresh("t");
                try g.emit("{s} = call ptr @quill_task_{s}(ptr %p.task, i64 {s})", .{ where, if (node) "result" else "resource", id });
                break :blk if (node) try g.load(.{ .ptr = where, .ty = pt, .shared = true }) else .{ .text = where, .ty = pt };
            };
            try values.append(g.arena, v);
            try tys.append(g.arena, pt);
            if (i > 0) try args.appendSlice(g.arena, ", ");
            try args.appendSlice(g.arena, try g.print("{s} {s}", .{ try g.llvm(pt), v.text }));
        }
        const p: Prepared = .{
            .f = f,
            .args = args.items,
            .values = values.items,
            .tys = tys.items,
            .ret_ty = try g.ty_of_effects(f.returns) orelse Ty.void,
            .ret = try g.return_llvm(f),
        };
        const r = try g.make_call(call_made.node, p, if (f.can_fail()) .propagate else .cannot_fail, null) orelse return;
        if (r.ty != .void) {
            const out = try g.fresh("t");
            try g.emit("{s} = call ptr @quill_task_out(ptr %p.task)", .{out});
            try g.emit("store {s} {s}, ptr {s}", .{ try g.llvm(r.ty), r.text, out });
        }
        try g.emit("call void @quill_task_keep(ptr %p.task)", .{});
        try g.return_with("0");
        try g.label("%exit");
        for (g.lent.keys(), g.lent.values()) |s, t| {
            try g.emit("call void @quill_forget(ptr {s}, i64 {s})", .{ s, try g.size_of(t) });
        }
        const params = try g.param_list(runs, true);
        if (f.suspends()) return g.end_coroutine(try g.symbol(runs), params, "i16");
        const code = try g.fresh("t");
        try g.emit("{s} = load i16, ptr %ret", .{code});
        try g.terminate("ret i16 {s}", .{code});

        try g.out.appendSlice(g.arena, try g.print("define i16 {s}({s}){s} {{\nentry:\n{s}{s}}}\n\n", .{
            try g.symbol(runs), params, try g.described(), g.allocas.items, g.body.items,
        }));
    }

    // The `Run` a node's function is lent: the node, the program's allocator, and what the build runs on
    fn node_run(g: *Gen) Allocator.Error!Value {
        const t: Ty = .{ .structure = "std.Build.Run" };
        const run = try g.slot("run", t);
        try g.lent.put(g.arena, run, t);
        const written = try g.llvm(t);
        const runtime = try g.fresh("t");
        try g.emit("{s} = call ptr @quill_task_io(ptr %p.task)", .{runtime});
        const heap = try g.fresh("t");
        try g.emit("{s} = call ptr @quill_heap()", .{heap});
        const gpa = try g.fresh("t");
        try g.emit("{s} = load {{ ptr, ptr }}, ptr {s}", .{ gpa, heap });
        for ([_][]const u8{
            "ptr %p.task",
            try g.print("{{ ptr, ptr }} {s}", .{gpa}),
            try g.print("ptr {s}", .{runtime}),
        }, 0..) |v, i| {
            const at = try g.fresh("t");
            try g.emit("{s} = getelementptr {s}, ptr {s}, i32 0, i32 {d}", .{ at, written, run, i });
            try g.emit("store {s}, ptr {s}", .{ v, at });
        }
        return .{ .text = run, .ty = .{ .ref = try g.boxed(t) } };
    }

    // `T.less` in a copy made for `Point` is `Point.less`
    fn substituted_callee(g: *Gen, callee_node: ts.Node) Allocator.Error!?[]const u8 {
        if (kind(callee_node) != .field_expression) return null;
        const object = callee_node.childByFieldName("value").?;
        if (kind(object) != .identifier) return null;
        const t = g.subst.get(g.text(object)) orelse return null;
        return try g.print("{s}.{s}", .{ t, g.text(callee_node.childByFieldName("field").?) });
    }

    // The function a call names, or the method it calls on a value, which `receiver` is set to
    fn callee(g: *Gen, node: ts.Node, callee_node: ts.Node, receiver: *?Receiver) Allocator.Error!?[]const u8 {
        if (lower.allocator_init_callee(g.modules, callee_node)) {
            const arg = first_argument(node) orelse return null;
            const state = try g.place(if (kind(arg) == .borrow_expression) arg.childByFieldName("value").? else arg) orelse return null;
            const t = try g.through_refs(state);
            if (t.ty != .structure) return null;
            return try g.print("{s}.{s}({s})", .{ syntax.allocator_type, g.text(callee_node.childByFieldName("field").?), t.ty.structure });
        }
        const found = try g.resolved(callee_node);
        return if (found) |f| switch (f) {
            .function => |name| name,
            else => {
                try g.unsupported(callee_node, "calling this");
                return null;
            },
        } else switch (kind(callee_node)) {
            .identifier => g.text(callee_node),
            .field_expression => blk: {
                const object = callee_node.childByFieldName("value").?;
                const method = g.text(callee_node.childByFieldName("field").?);
                const at = try g.place(object) orelse return null;
                const p = try g.through_refs(at);
                receiver.* = .{ .node = object, .place = at };
                if (p.ty == .allocator) break :blk try g.allocator_method(node, method) orelse {
                    try g.unsupported(callee_node, "this allocator call");
                    return null;
                };
                if (p.ty == .slice) break :blk try g.slice_fn(method, p.ty.slice.*) orelse {
                    try g.unsupported(callee_node, "this call on a slice");
                    return null;
                };
                if (p.ty == .enumeration) break :blk try g.print("{s}.{s}", .{ p.ty.enumeration, method });
                if (p.ty != .structure) {
                    try g.unsupported(callee_node, "calling a method on this");
                    return null;
                }
                // `io.async(fetch, ...)` names what it starts first
                if (is_io(p.ty) and (eql(method, "async") or eql(method, "concurrent"))) {
                    const first = first_argument(node) orelse return null;
                    const started = (try g.resolved(first)) orelse return null;
                    if (started != .function) return null;
                    break :blk try g.print("{s}.{s}({s})", .{ p.ty.structure, method, started.function });
                }
                break :blk try g.print("{s}.{s}", .{ p.ty.structure, method });
            },
            else => {
                try g.unsupported(callee_node, "calling this");
                return null;
            },
        };
    }

    // What an undo is given, laid out one after another
    fn record_ty(g: *Gen, u: *const FnDecl) Allocator.Error![]const u8 {
        var fields: std.ArrayList(u8) = .empty;
        for (u.params, 0..) |p, i| {
            if (i > 0) try fields.appendSlice(g.arena, ", ");
            try fields.appendSlice(g.arena, try g.llvm(try g.param_ty(p) orelse i64_ty));
        }
        return g.print("{{ {s} }}", .{fields.items});
    }

    // Calls the undo with what's in a record
    fn undo_runner(g: *Gen, u: *const FnDecl) Allocator.Error!void {
        g.begin_function(null);
        try g.lines.begin_made(g.arena, "undo", u);
        const record = try g.record_ty(u);
        var args: std.ArrayList(u8) = .empty;
        for (u.params, 0..) |p, i| {
            const t = try g.llvm(try g.param_ty(p) orelse i64_ty);
            const at = try g.fresh("t");
            try g.emit("{s} = getelementptr inbounds {s}, ptr %record, i32 0, i32 {d}", .{ at, record, i });
            const v = try g.fresh("t");
            try g.emit("{s} = load {s}, ptr {s}", .{ v, t, at });
            if (i > 0) try args.appendSlice(g.arena, ", ");
            try args.appendSlice(g.arena, try g.print("{s} {s}", .{ t, v }));
        }
        try g.emit("call void {s}({s})", .{ try g.symbol(u), args.items });
        try g.terminate("ret void", .{});

        try g.out.appendSlice(g.arena, try g.print("define void @\"run.{s}\"(ptr %record){s} {{\nentry:\n{s}{s}}}\n\n", .{
            u.name, try g.described(), g.allocas.items, g.body.items,
        }));
    }

    // After a call with an undo succeeds, the log keeps what the undo will be given. What a reference
    // points at is copied, since it may be gone by the time the undo runs; static data never goes.
    fn record_undo(g: *Gen, f: *const FnDecl, args: []const Value, result: ?Value) Allocator.Error!void {
        const u = g.find_fn(f.undo().?).?;
        const on = try g.fresh("t");
        try g.emit("{s} = call i1 @quill_logging()", .{on});
        const keep = try g.fresh("keep");
        const done = try g.fresh("kept");
        try g.terminate("br i1 {s}, label {s}, label {s}", .{ on, keep, done });
        try g.label(keep);
        const record_type = try g.record_ty(u);
        const end = try g.fresh("t");
        try g.emit("{s} = getelementptr {s}, ptr null, i32 1", .{ end, record_type });
        const size = try g.fresh("t");
        try g.emit("{s} = ptrtoint ptr {s} to i64", .{ size, end });
        const record = try g.fresh("t");
        try g.emit("{s} = call ptr @quill_undo_record(ptr @\"run.{s}\", i64 {s})", .{ record, u.name, size });
        var given: std.ArrayList(Value) = .empty;
        for (f.params, args) |p, v| try given.append(g.arena, if (is_static(p)) v else try g.kept(v));
        if (result) |r| try given.append(g.arena, r);
        for (given.items, 0..) |v, i| {
            const at = try g.fresh("t");
            try g.emit("{s} = getelementptr inbounds {s}, ptr {s}, i32 0, i32 {d}", .{ at, record_type, record, i });
            try g.emit("store {s} {s}, ptr {s}", .{ try g.llvm(v.ty), v.text, at });
        }
        try g.label(done);
    }

    fn kept(g: *Gen, v: Value) Allocator.Error!Value {
        switch (v.ty) {
            .ref => |t| {
                const copy = try g.fresh("t");
                try g.emit("{s} = call ptr @quill_keep(ptr {s}, i64 {s})", .{ copy, v.text, try g.size_of(t.*) });
                return .{ .text = copy, .ty = v.ty };
            },
            .slice => |item| {
                const s: Place = .{ .ptr = try g.slot("slice", v.ty), .ty = v.ty, .shared = false };
                try g.emit("store {{ ptr, i64 }} {s}, ptr {s}", .{ v.text, s.ptr });
                const len = try g.slice_part(s, 1);
                const bytes = try g.fresh("t");
                try g.emit("{s} = mul i64 {s}, {s}", .{ bytes, len, try g.size_of(item.*) });
                const copy = try g.fresh("t");
                try g.emit("{s} = call ptr @quill_keep(ptr {s}, i64 {s})", .{ copy, try g.slice_part(s, 0), bytes });
                const with_ptr = try g.fresh("t");
                try g.emit("{s} = insertvalue {{ ptr, i64 }} poison, ptr {s}, 0", .{ with_ptr, copy });
                const r = try g.fresh("t");
                try g.emit("{s} = insertvalue {{ ptr, i64 }} {s}, i64 {s}, 1", .{ r, with_ptr, len });
                return .{ .text = r, .ty = v.ty };
            },
            else => return v,
        }
    }

    // Outside any transaction nothing can be undone. Inside a `snapshot` function the copy made for it
    // already covers an infallible call, so that isn't copied at all.
    fn copy_if_logging(g: *Gen, f: *const FnDecl, given: []const Value) Allocator.Error!void {
        const on = try g.fresh("t");
        try g.emit("{s} = call i1 @quill_logging()", .{on});
        const copy = try g.fresh("copy");
        const done = try g.fresh("copied");
        try g.terminate("br i1 {s}, label {s}, label {s}", .{ on, copy, done });
        try g.label(copy);
        try g.copy_args(f, given);
        try g.label(done);
    }

    // Lowering made a signature for each type allocated
    fn allocator_method(g: *Gen, node: ts.Node, method: []const u8) Allocator.Error!?[]const u8 {
        const arg = first_argument(node) orelse return null;
        if (takes_type(method)) {
            const t = if (kind(arg) == .identifier and g.subst.contains(g.text(arg))) g.subst.get(g.text(arg)).? else if (kind(arg) == .call_expression) try g.made_name(arg) else if (try g.resolved(arg)) |found| switch (found) {
                // Every value of a `struct: own` is owned
                .structure => |name| if (g.find_struct(name).is_owned()) try g.print("~{s}", .{name}) else name,
                else => g.text(arg),
            } else g.text(arg);
            return try g.print("{s}.{s}({s})", .{ syntax.allocator_type, method, t });
        }
        const p = try g.place(arg) orelse return null;
        if ((eql(method, "free") or eql(method, "realloc")) and p.ty == .slice) return g.slice_fn(method, p.ty.slice.*);
        if (p.ty != .ref) return null;
        return try g.print("{s}.destroy({s})", .{ syntax.allocator_type, p.ty.ref.structure });
    }

    // `Pair(T)` written as a call, as lowering named the struct it made
    fn made_name(g: *Gen, node: ts.Node) Allocator.Error![]const u8 {
        const key = try lower.call_key(
            g.arena,
            if (g.self) |s| s.name else "",
            g.modules.of(node).path,
            node.startByte(),
        );
        return g.program.made_names.get(key) orelse g.text(node);
    }

    // `c_long` and `i64` items are laid out alike, so either one's `free` or `realloc` does for both
    fn slice_fn(g: *Gen, method: []const u8, item: Ty) Allocator.Error!?[]const u8 {
        for (g.program.fns) |f| if (f.builtin) |b| switch (b) {
            .free => |t| if (eql(method, "free") and same(try g.item_ty(t) orelse continue, item)) return f.name,
            .realloc => |t| if (eql(method, "realloc") and same(try g.item_ty(t) orelse continue, item)) return f.name,
            .take => |t| if (eql(method, "take") and same(try g.item_ty(t) orelse continue, item)) return f.name,
            .put => |t| if (eql(method, "put") and same(try g.item_ty(t) orelse continue, item)) return f.name,
            .load => |t| if (eql(method, "load") and same(try g.item_ty(t) orelse continue, item)) return f.name,
            .store => |t| if (eql(method, "store") and same(try g.item_ty(t) orelse continue, item)) return f.name,
            else => {},
        };
        return null;
    }

    // A `keeps` parameter passed on is already where the caller holds it
    fn address_of(g: *Gen, node: ts.Node, pt: Ty) Allocator.Error!?Value {
        const p = try g.place(node) orelse return null;
        if (same(p.ty, pt)) return try g.load(p);
        if (!p.shared) try g.lend(node);
        return .{ .text = p.ptr, .ty = pt };
    }

    fn receiver_arg(g: *Gen, r: Receiver, pt: Ty) Allocator.Error!?Value {
        const p = r.place;
        if (pt == .ref) {
            if (p.ty == .ref) return try g.load(p);
            if (!p.shared) try g.lend(r.node);
            return .{ .text = p.ptr, .ty = pt };
        }
        return try g.load(try g.deref(p));
    }

    fn fallible_call(g: *Gen, node: ts.Node, p: Prepared, on_error: OnError, want: ?Ty) Allocator.Error!?Value {
        const f = p.f;
        const args = p.args;
        const given = p.values;
        const ret_ty = p.ret_ty;
        const ret = try g.return_llvm(f);
        const mark = try g.fresh("mark");
        try g.emit("{s} = call i64 @quill_begin()", .{mark});
        if (f.snapshots()) try g.copy_args(f, given);
        const in_place: ?[]const u8 = if (f.builtin) |b| switch (b) {
            .concurrent => try g.start_future(p, true),
            .await_call, .cancel => try g.await_future(node, p) orelse return null,
            else => null,
        } else null;
        const r = if (in_place) |v| v else if (f.suspends()) try g.awaited(
            node,
            f,
            ret,
            args,
        ) orelse return null else blk: {
            const t = try g.fresh("t");
            try g.emit("{s} = call {s} {s}({s})", .{ t, ret, try g.symbol(f), args });
            break :blk t;
        };
        const code = if (ret_ty == .void) r else blk: {
            const e = try g.fresh("t");
            try g.emit("{s} = extractvalue {s} {s}, 1", .{ e, ret, r });
            break :blk e;
        };
        const ok = try g.fresh("t");
        try g.emit("{s} = icmp eq i16 {s}, 0", .{ ok, code });
        const succeeded = try g.fresh("ok");
        const failed = try g.fresh("failed");
        const join = try g.fresh("after");
        try g.terminate("br i1 {s}, label {s}, label {s}", .{ ok, succeeded, failed });

        try g.label(failed);
        try g.emit("call void @quill_undo(i64 {s})", .{mark});
        var incoming: std.ArrayList(Incoming) = .empty;
        switch (on_error) {
            .cannot_fail => try g.terminate("unreachable", .{}),
            .propagate => try g.ret_error(code),
            .handle => |caught| try g.handle(caught, code, want orelse ret_ty, join, &incoming),
        }

        try g.label(succeeded);
        try g.emit("call void @quill_end()", .{});
        var value: Value = .{ .text = "", .ty = .void };
        if (ret_ty != .void) {
            const v = try g.fresh("t");
            try g.emit("{s} = extractvalue {s} {s}, 0", .{ v, ret, r });
            value = .{ .text = v, .ty = ret_ty };
        }
        if (f.undo() != null) try g.record_undo(f, given, if (ret_ty == .void) null else value);
        const from_ok = g.block;
        try g.terminate("br label {s}", .{join});
        try g.label(join);
        if (ret_ty == .void or incoming.items.len == 0) return value;
        var sources: std.ArrayList(u8) = .empty;
        try sources.appendSlice(g.arena, try g.print("[ {s}, {s} ]", .{ value.text, from_ok }));
        for (incoming.items) |in| try sources.appendSlice(g.arena, try g.print(", [ {s}, {s} ]", .{ in.value, in.block }));
        const out = try g.fresh("t");
        try g.emit("{s} = phi {s} {s}", .{ out, try g.llvm(ret_ty), sources.items });
        return .{ .text = out, .ty = ret_ty };
    }

    // The failed call was undone; its handler runs from there, with the error's code in `code`
    fn handle(g: *Gen, caught: ts.Node, code: []const u8, want: Ty, join: []const u8, incoming: *std.ArrayList(Incoming)) Allocator.Error!void {
        const handler = caught.childByFieldName("handler").?;
        const capture = caught.childByFieldName("capture");
        if (capture) |c| try g.caught.append(g.arena, .{ .name = g.text(c), .code = code });
        defer if (capture != null) {
            _ = g.caught.pop();
        };
        if (kind(handler) != .switch_expression) return g.arm(handler, want, join, incoming);
        var cases: std.ArrayList(u8) = .empty;
        var arms: std.ArrayList(struct { body: ts.Node, label: []const u8 }) = .empty;
        var otherwise: ?[]const u8 = null;
        var i: u32 = 0;
        while (handler.namedChild(i)) |arm_node| : (i += 1) {
            if (kind(arm_node) != .switch_arm) continue;
            const label_name = try g.fresh("arm");
            try arms.append(g.arena, .{ .body = arm_node.childByFieldName("body").?, .label = label_name });
            if (arm_node.childByFieldName("default") != null) otherwise = label_name;
            var j: u32 = 0;
            while (arm_node.namedChild(j)) |pattern| : (j += 1) {
                if (!eql(arm_node.fieldNameForNamedChild(j) orelse "", "pattern")) continue;
                const n = try g.error_code(g.text(pattern.childByFieldName("name").?));
                try cases.appendSlice(g.arena, try g.print("i16 {d}, label {s} ", .{ n, label_name }));
            }
        }
        // The checker made sure every error the call can fail with has an arm
        const unhandled = otherwise orelse try g.fresh("unhandled");
        try g.terminate("switch i16 {s}, label {s} [ {s}]", .{ code, unhandled, cases.items });
        for (arms.items) |a| {
            try g.label(a.label);
            try g.arm(a.body, want, join, incoming);
        }
        if (otherwise == null) {
            try g.label(unhandled);
            try g.terminate("unreachable", .{});
        }
    }

    fn arm(g: *Gen, body: ts.Node, want: Ty, join: []const u8, incoming: *std.ArrayList(Incoming)) Allocator.Error!void {
        switch (kind(body)) {
            .block => try g.block_stmts(body),
            .arm_return, .arm_break, .arm_continue => try g.statement(body),
            .bare_assignment => try g.assignment(body),
            else => if (try g.expr(body, want)) |v| {
                if (v.ty != .void and !g.ended) try incoming.append(g.arena, .{ .value = v.text, .block = g.block });
            },
        }
        if (!g.ended) try g.terminate("br label {s}", .{join});
    }
};

// What an own pointer, an owned slice or a `&mut` points at can be changed through it
fn writable_through(effects: []const Effect) bool {
    for (effects) |e| {
        if (eql(e.name, "refmut")) return true;
        if (eql(e.name, "own") and e.args.len == 1 and (std.mem.startsWith(u8, e.args[0], "*") or std.mem.startsWith(
            u8,
            e.args[0],
            "[]",
        ))) return true;
    }
    return false;
}

fn is_static(p: syntax.Param) bool {
    for (p.effects) |e| {
        if (eql(e.name, "static")) return true;
    }
    return false;
}

fn keeps(p: syntax.Param) bool {
    for (p.effects) |e| {
        if (eql(e.name, "keeps")) return true;
    }
    return false;
}

fn same(a: Ty, b: Ty) bool {
    return switch (a) {
        .structure => |n| b == .structure and eql(n, b.structure),
        .ref => |t| b == .ref and same(t.*, b.ref.*),
        .slice => |t| b == .slice and same(t.*, b.slice.*),
        .array => |x| b == .array and x.len == b.array.len and same(x.item.*, b.array.item.*),
        .optional => |t| b == .optional and same(t.*, b.optional.*),
        .int => |n| b == .int and n.bits == b.int.bits and n.signed == b.int.signed,
        .float => |bits| b == .float and bits == b.float,
        .enumeration => |name| b == .enumeration and eql(name, b.enumeration),
        else => std.meta.activeTag(a) == std.meta.activeTag(b),
    };
}

// A function a build calls: what each node gives it, and a call that adds one
const NodeCall = struct { f: *const FnDecl, tys: []const Ty, node: ts.Node };

// The `T` of a `std.Build.Node(T)`
fn gives_node(t: Ty) ?[]const u8 {
    const prefix = "std.Build.Node(";
    if (t != .structure or !std.mem.startsWith(u8, t.structure, prefix)) return null;
    return t.structure[prefix.len .. t.structure.len - 1];
}

fn is_io(t: Ty) bool {
    return t == .structure and eql(t.structure, "std.io.Io");
}

// Calls that the code calling them does in place, so they're never compiled as functions
fn made_in_place(f: *const FnDecl) bool {
    return switch (f.builtin orelse return false) {
        .start, .concurrent, .await_call, .cancel, .node, .resource => true,
        else => false,
    };
}

// An extern that can't fail is called as C calls it, unless it's one the runtime makes wait
fn is_c(f: *const FnDecl) bool {
    return f.link_name != null and f.body == null and f.builtin == null and !f.can_fail() and !f.suspends();
}

// C widens a small integer or a `bool` to 32 bits, and says how: before the type it returns, and after
// each it takes
fn c_extension(t: Ty) []const u8 {
    return switch (t) {
        .boolean => "zeroext ",
        .int => |n| if (n.bits < 32) (if (n.signed) "signext " else "zeroext ") else "",
        else => "",
    };
}

fn c_attribute(t: Ty) []const u8 {
    return switch (t) {
        .boolean => " zeroext",
        .int => |n| if (n.bits < 32) (if (n.signed) " signext" else " zeroext") else "",
        else => "",
    };
}

fn round_up(n: u64, alignment: u64) u64 {
    return (n + alignment - 1) / alignment * alignment;
}

fn unsigned(t: Ty) bool {
    return t == .int and !t.int.signed;
}

fn bitwise(op: []const u8) ?[]const u8 {
    if (eql(op, "&")) return "and";
    if (eql(op, "|")) return "or";
    if (eql(op, "^")) return "xor";
    return null;
}

fn is_shift(op: []const u8) bool {
    return eql(op, "<<") or eql(op, ">>");
}

// An operator whose result is the type of what it's given
fn keeps_type(op: []const u8) bool {
    return arithmetic(op, i64_ty) != null or bitwise(op) != null or is_shift(op);
}

// What LLVM calls the operators that can overflow
fn overflowing(op: []const u8) ?[]const u8 {
    if (eql(op, "+")) return "add";
    if (eql(op, "-")) return "sub";
    if (eql(op, "*")) return "mul";
    return null;
}

fn arithmetic(op: []const u8, t: Ty) ?[]const u8 {
    const float = t == .float;
    if (eql(op, "+") or eql(op, "+%")) return if (float) "fadd" else "add";
    if (eql(op, "-") or eql(op, "-%")) return if (float) "fsub" else "sub";
    if (eql(op, "*") or eql(op, "*%")) return if (float) "fmul" else "mul";
    if (eql(op, "/")) return if (float) "fdiv" else if (unsigned(t)) "udiv" else "sdiv";
    if (eql(op, "%")) return if (float) "frem" else if (unsigned(t)) "urem" else "srem";
    return null;
}

// Ordered comparisons are false when either side is NaN, and `!=` is true, as in Zig
fn comparison(op: []const u8, t: Ty) []const u8 {
    const float = t == .float;
    if (eql(op, "==")) return if (float) "oeq" else "eq";
    if (eql(op, "!=")) return if (float) "une" else "ne";
    if (eql(op, "<")) return if (float) "olt" else if (unsigned(t)) "ult" else "slt";
    if (eql(op, ">")) return if (float) "ogt" else if (unsigned(t)) "ugt" else "sgt";
    if (eql(op, "<=")) return if (float) "ole" else if (unsigned(t)) "ule" else "sle";
    return if (float) "oge" else if (unsigned(t)) "uge" else "sge";
}

// LLVM takes a decimal only when it's exact, so a constant is written as its bits
fn float_bits(g: *Gen, x: f64) Allocator.Error![]const u8 {
    return g.print("0x{X:0>16}", .{@as(u64, @bitCast(x))});
}

fn takes_type(method: []const u8) bool {
    return eql(method, "create") or eql(method, "alloc") or eql(method, "dupe") or eql(method, "start") or eql(method, "concurrent");
}

fn first_index(arguments: ts.Node) u32 {
    var i: u32 = 0;
    while (arguments.namedChild(i)) |a| : (i += 1) {
        if (kind(a) != .comment) return i;
    }
    return 0;
}

fn is_path(node: ts.Node) bool {
    return switch (kind(node)) {
        .identifier => true,
        .field_expression => is_path(node.childByFieldName("value").?),
        else => false,
    };
}

fn first_argument(call: ts.Node) ?ts.Node {
    const arguments = call.childByFieldName("arguments").?;
    var i: u32 = 0;
    while (arguments.namedChild(i)) |a| : (i += 1) {
        if (kind(a) != .comment) return a;
    }
    return null;
}

fn given_field(g: *Gen, literal: ts.Node, name: []const u8) ?ts.Node {
    var i: u32 = 0;
    while (literal.namedChild(i)) |child| : (i += 1) {
        if (kind(child) != .field_initializer) continue;
        if (eql(g.text(child.childByFieldName("name").?), name)) return child.childByFieldName("value").?;
    }
    return null;
}

fn default_of(g: *Gen, decl: ts.Node, name: []const u8) ?ts.Node {
    var i: u32 = 0;
    while (decl.namedChild(i)) |member| : (i += 1) {
        if (kind(member) != .field_declaration) continue;
        if (eql(g.text(member.childByFieldName("name").?), name)) return member.childByFieldName("default");
    }
    return null;
}
