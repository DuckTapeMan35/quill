const std = @import("std");
const quill = @import("quill");

const syntax = quill.syntax;
const FnDecl = syntax.FnDecl;
const Effect = syntax.Effect;
const Stmt = syntax.Stmt;

fn lower_src(arena: std.mem.Allocator, src: []const u8) !quill.lower.Program {
    const tree = try quill.parse.parse(src);
    defer tree.destroy();
    try std.testing.expectEqual(null, quill.parse.syntax_error(tree));
    const ms = try quill.modules.Modules.single(arena, "test.qu", src, tree);
    return quill.lower.lower_with(arena, &ms, false);
}

fn expect_lowered(src: []const u8, expected: FnDecl) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const program = try lower_src(arena.allocator(), src);
    try std.testing.expectEqual(0, program.diagnostics.len);
    try std.testing.expectEqual(1, program.fns.len);
    // An extern is linked by the name it's declared with
    var want = expected;
    if (want.body == null) want.link_name = want.name;
    want.place = program.fns[0].place;
    want.spans = program.fns[0].spans;
    want.used_at = program.fns[0].used_at;
    try std.testing.expectEqualDeep(want, program.fns[0]);
}

fn expect_body(src: []const u8, expected: []const Stmt) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const program = try lower_src(arena.allocator(), src);
    for (program.diagnostics) |d| std.debug.print("{f}\n", .{d});
    try std.testing.expectEqual(0, program.diagnostics.len);
    try std.testing.expectEqualDeep(expected, try for_the_checker(arena.allocator(), program.fns[0].body.?));
}

// What the expressions are is for the effects system, which has tests of its own
fn for_the_checker(arena: std.mem.Allocator, stmts: []const Stmt) std.mem.Allocator.Error![]const Stmt {
    var out: std.ArrayList(Stmt) = .empty;
    for (stmts) |stmt| switch (stmt) {
        .evaluate => {},
        .if_else => |b| try out.append(arena, .{ .if_else = .{
            .then_body = try for_the_checker(arena, b.then_body),
            .else_body = try for_the_checker(arena, b.else_body),
        } }),
        .loop => |l| try out.append(arena, .{ .loop = .{
            .condition = try for_the_checker(arena, l.condition),
            .body = try for_the_checker(arena, l.body),
            .takes = l.takes,
        } }),
        .call => |c| try out.append(arena, .{ .call = try handled_for_the_checker(arena, c) }),
        .let_call => |l| try out.append(arena, .{ .let_call = .{ .name = l.name, .call = try handled_for_the_checker(arena, l.call) } }),
        else => try out.append(arena, stmt),
    };
    return out.items;
}

fn handled_for_the_checker(arena: std.mem.Allocator, c: syntax.Call) std.mem.Allocator.Error!syntax.Call {
    var out = c;
    switch (c.on_error) {
        .handle => |body| out.on_error = .{ .handle = try for_the_checker(arena, body) },
        .cases => |cases| {
            const arms = try arena.alloc(syntax.OnError.Case, cases.len);
            for (cases, arms) |case, *arm| {
                arm.* = case;
                arm.body = try for_the_checker(arena, case.body);
            }
            out.on_error = .{ .cases = arms };
        },
        else => {},
    }
    return out;
}

fn expect_lowering_error(src: []const u8, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const program = try lower_src(arena.allocator(), src);
    try std.testing.expectEqual(1, program.diagnostics.len);
    try std.testing.expectEqualStrings(expected, try program.diagnostics[0].one_line(arena.allocator()));
}

test "every expression is evaluated where the body works it out" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const program = try lower_src(arena.allocator(),
        \\fn f(y: i64) -> i64 {
        \\    z: i64 = y * 2;
        \\    z += 1;
        \\    if (z > 3) {
        \\        return z;
        \\    }
        \\    return 0;
        \\}
    );
    try std.testing.expectEqual(0, program.diagnostics.len);
    const body = program.fns[0].body.?;
    try std.testing.expectEqualStrings("z", body[0].evaluate.into.?);
    try std.testing.expect(body[0].evaluate.declares);
    try std.testing.expectEqualStrings("*", body[0].evaluate.value.binary.op);
    // `z += 1` works out `z + 1` into `z`
    const bumped = for (body) |stmt| {
        if (stmt == .evaluate and !stmt.evaluate.declares and stmt.evaluate.into != null) break stmt.evaluate;
    } else return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("+", bumped.value.binary.op);
    try std.testing.expectEqualStrings("z", bumped.value.binary.left.name);
    const branch = for (body) |stmt| {
        if (stmt == .if_else) break stmt.if_else;
    } else return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(">", branch.condition.?.binary.op);
}

test "a local declared without a value" {
    try expect_body("fn f() -> void { n: i64; m: i64 = undefined; n = 1; }", &.{
        .{ .undefined = "n" },
        .{ .undefined = "m" },
        .{ .reassign = "n" },
    });
}

test "in an effect definition, a switch on values is kept to be chosen at compile time" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const program = try lower_src(arena.allocator(),
        \\fn scaled(x: symbol<i64>, n: i64) -> void: effect<scale> {
        \\    switch (n) {
        \\        0 => {},
        \\        1, -2 => x * n,
        \\        else => {},
        \\    }
        \\}
    );
    try std.testing.expectEqual(0, program.diagnostics.len);
    try std.testing.expectEqualStrings("scale", program.fns[0].defines().?);
    const choose = program.fns[0].body.?[0].choose;
    try std.testing.expectEqual(3, choose.arms.len);
    try std.testing.expectEqual(2, choose.arms[1].patterns.len);
    try std.testing.expectEqualStrings("-", choose.arms[1].patterns[1].unary.op);
    try std.testing.expectEqual(0, choose.arms[2].patterns.len);
}

test "an owned parameter" {
    try expect_lowered("extern fn free(x: [own<Bar>, frees]) -> void;", .{
        .name = "free",
        .params = &.{.{ .name = "x", .effects = &.{ .{ .name = "own", .args = &.{"Bar"} }, .{ .name = "frees" } } }},
        .returns = &.{.{ .name = "void" }},
        .body = null,
    });
}

test "call effects and !" {
    try expect_lowered("extern fn flush(b: &mut Bar) -> !void: [io];", .{
        .name = "flush",
        .params = &.{.{ .name = "b", .effects = &.{.{ .name = "refmut", .args = &.{"Bar"} }} }},
        .returns = &.{.{ .name = "void" }},
        .effects = &.{ .{ .name = "io" }, .{ .name = "fails" } },
        .body = null,
    });
}

test "a single call effect needs no brackets" {
    try expect_lowered("extern fn print(b: &Bar) -> !void: io;", .{
        .name = "print",
        .params = &.{.{ .name = "b", .effects = &.{.{ .name = "ref", .args = &.{"Bar"} }} }},
        .returns = &.{.{ .name = "void" }},
        .effects = &.{ .{ .name = "io" }, .{ .name = "fails" } },
        .body = null,
    });
}

test "$ is irrevocable" {
    try expect_lowered("extern fn save(b: &Bar) -> $void;", .{
        .name = "save",
        .params = &.{.{ .name = "b", .effects = &.{.{ .name = "ref", .args = &.{"Bar"} }} }},
        .returns = &.{.{ .name = "void" }},
        .effects = &.{.{ .name = "irrevocable" }},
        .body = null,
    });
}

test "a returned reference" {
    try expect_lowered("extern fn peek(b: &Bar) -> [&Bar, from<b>];", .{
        .name = "peek",
        .params = &.{.{ .name = "b", .effects = &.{.{ .name = "ref", .args = &.{"Bar"} }} }},
        .returns = &.{ .{ .name = "ref", .args = &.{"Bar"} }, .{
            .name = "from",
            .args = &.{"b"},
        } },
        .body = null,
    });
}

test "nullable values" {
    try expect_lowered("extern fn find(b: ?own<Bar>) -> ?own<Bar>;", .{
        .name = "find",
        .params = &.{.{ .name = "b", .effects = &.{
            .{ .name = "nullable" },
            .{ .name = "own", .args = &.{"Bar"} },
        } }},
        .returns = &.{ .{ .name = "nullable" }, .{ .name = "own", .args = &.{"Bar"} } },
        .body = null,
    });
}

test "a lowered signature is checked" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const program = try lower_src(arena.allocator(), "extern fn bad(b: &Bar) -> &Bar;\nBar = struct {};");
    const found = try quill.checker.check_program(arena.allocator(), program.structs, program.machines, program.fns);
    try std.testing.expectEqual(1, found.len);
    try std.testing.expectEqualStrings("`bad` returns a reference but doesn't say what it borrows from", found[0].message);
}

test "states, and the states written in effects, whatever the spaces" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const program = try lower_src(arena.allocator(),
        \\Conn = states { closed: [start, end], retrying: u8, open };
        \\S = struct { t: u8 = 0, };
        \\fn backing_off(c: symbol<&mut S>, n: u8) -> void: Conn<retrying< n >   ->retrying<n-1>> {
        \\    c.t += 1;
        \\}
        \\fn f(c: [&mut S, Conn<retrying<-3> -> closed>]) -> void {
        \\    c.t = 1;
        \\}
    );
    try std.testing.expectEqual(0, program.diagnostics.len);
    const conn = program.machines[0];
    try std.testing.expectEqualStrings("Conn", conn.name);
    try std.testing.expectEqual(3, conn.states.len);
    try std.testing.expectEqualStrings("end", conn.states[0].effects[1].name);
    try std.testing.expectEqualStrings("u8", conn.states[1].effects[0].name);
    const transition = program.fns[0].transition().?;
    try std.testing.expectEqualStrings("Conn", transition.name);
    try std.testing.expectEqualStrings("retrying<n> -> retrying<n - 1>", transition.args[0]);
    try std.testing.expect(program.fns[0].compile_time());
    try std.testing.expectEqualStrings("retrying<-3> -> closed", program.fns[1].params[0].effects[1].args[0]);
    // `c.t = 1;` writes `c.t`
    const written = program.fns[1].body.?[0].evaluate;
    try std.testing.expectEqualStrings("t", written.writes.?.field.name);
    try std.testing.expect(written.into == null);
}

test "effects on calls are named, and marked" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const program = try lower_src(arena.allocator(),
        \\fn querying(sql: symbol<&[]u8>) -> void: effect<spreads<db>> {
        \\    run(sql);
        \\}
        \\fn log(msg: symbol<&[]u8>) -> void: effect {
        \\    run(msg);
        \\}
        \\fn run(sql: &[]u8) -> void {}
        \\fn audited(n: i64) -> void: effect<audit> {
        \\    run("audit");
        \\}
    );
    try std.testing.expectEqual(0, program.diagnostics.len);
    try std.testing.expectEqualStrings("db", program.fns[0].defines().?);
    try std.testing.expect(program.fns[0].spreads());
    try std.testing.expect(!program.fns[0].promises());
    try std.testing.expectEqualStrings("log", program.fns[1].defines().?);
    try std.testing.expect(!program.fns[1].on_calls());
    // No `symbol<...>`: a promise
    try std.testing.expectEqualStrings("audit", program.fns[3].defines().?);
    try std.testing.expect(program.fns[3].promises());
}

test "a bundle is its effects, each once" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const program = try lower_src(arena.allocator(),
        \\storage = [io, fails];
        \\checked = [storage, irrevocable];
        \\fn f(n: [i64, storage]) -> void: [io, checked] {}
        \\scales = [scale<1>, scale<2>];
        \\fn g(n: [i64, scales, scale<1>]) -> void {}
    );
    try std.testing.expectEqual(0, program.diagnostics.len);
    const f = program.fns[0];
    try std.testing.expectEqual(3, f.effects.len);
    try std.testing.expectEqualStrings("io", f.effects[0].name);
    try std.testing.expectEqualStrings("fails", f.effects[1].name);
    try std.testing.expectEqualStrings("irrevocable", f.effects[2].name);
    try std.testing.expectEqualStrings("fails", f.params[0].effects[2].name);
    // The same effect with other values is another effect
    try std.testing.expectEqual(4, program.fns[1].params[0].effects.len);
}

test "a generic function is lowered as a copy for each type it's called with" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const program = try lower_src(arena.allocator(),
        \\fn first(T: type, a: T, b: T) -> T {
        \\    return a;
        \\}
        \\fn f() -> i64 {
        \\    x: i64 = first(i64, 1, 2);
        \\    y: bool = first(bool, true, false);
        \\    z: i64 = first(i64, 3, 4);
        \\    return x;
        \\}
    );
    try std.testing.expectEqual(0, program.diagnostics.len);
    try std.testing.expectEqual(2, program.instances.len);
    const copy = program.fns[1];
    try std.testing.expectEqualStrings("first<i64>", copy.name);
    // The type is given by the copy's name, so it isn't a parameter
    try std.testing.expectEqual(2, copy.params.len);
    try std.testing.expectEqualStrings("i64", copy.params[0].effects[0].name);
    try std.testing.expectEqualStrings("i64", copy.returns[0].name);
    // Nor an argument
    const call = program.fns[0].body.?[0].evaluate.value.call;
    try std.testing.expectEqualStrings("first<i64>", call.func.?);
    try std.testing.expectEqual(2, call.args.len);
}

test "declarations, calls and borrows" {
    try expect_body(
        \\fn f() -> !void {
        \\    bar: Bar = try alloc();
        \\    show(&bar);
        \\    free(bar);
        \\}
    , &.{
        .{ .let_call = .{ .name = "bar", .call = .{ .func = "alloc", .on_error = .propagate } } },
        .{ .call = .{ .func = "show", .args = &.{.{ .ref = "bar" }} } },
        .{ .call = .{ .func = "free", .args = &.{.{ .value = "bar" }} } },
    });
}

test "both forms of catch" {
    try expect_body(
        \\fn f() -> void {
        \\    bar: Bar = load() catch empty();
        \\    flush(bar) catch {
        \\        free(bar);
        \\        return;
        \\    };
        \\}
    , &.{
        .{ .let_call = .{ .name = "bar", .call = .{
            .func = "load",
            .on_error = .{
                .replace = &.{ .func = "empty" },
            },
        } } },
        .{ .call = .{ .func = "flush", .args = &.{.{ .value = "bar" }}, .on_error = .{ .handle = &.{
            .{ .call = .{ .func = "free", .args = &.{.{ .value = "bar" }} } },
            .ret,
        } } } },
    });
}

test "local references, reads and writes" {
    try expect_body(
        \\fn f(bar: &mut Bar) -> void {
        \\    m: &mut Bar = &mut bar;
        \\    m.x = bar.y + 1;
        \\}
    , &.{
        .{ .borrow = .{ .ref = "m", .target = "bar", .exclusive = true } },
        .{ .read = "bar.y" },
        .{ .write = "m.x" },
    });
}

test "range bounds are read before the loop" {
    try expect_body(
        \\fn f(n: i64) -> void {
        \\    for (0..n, 0..) |i, j| {
        \\        g();
        \\    }
        \\}
    , &.{
        .{ .read = "n" },
        .{ .loop = .{ .body = &.{.{ .call = .{ .func = "g" } }} } },
    });
}

test "a for loop has one capture per range or array" {
    try expect_lowering_error("fn f() -> void { for (0..3) |i, j| {} }", "test.qu:1:18: a `for` needs one capture per range or array, but has 2 captures for 1");
}

test "a for loop needs a range with an end, or items" {
    try expect_lowering_error("fn f() -> void { for (0..) |i| {} }", "test.qu:1:18: a `for` loop needs at least one range with an end, or items to loop over");
}

test "an item loop captures each item at the start of a pass" {
    try expect_body(
        \\fn f(items: &mut []Point, files: [2]~File) -> void {
        \\    for (items, files, 0..) |&mut p, file, i| {
        \\        p.x = files[i].fd;
        \\    }
        \\}
    , &.{
        .{ .loop = .{
            .body = &.{
                .{ .capture = .{ .name = "p", .source = "items", .kind = .ref_mut } },
                .{ .capture = .{ .name = "file", .source = "files", .kind = .value } },
                .{ .read = "i" },
                .{ .reassign = "p.x" },
                .{ .share = .{ .name = "p.x", .source = "files[].fd" } },
            },
            .takes = &.{"files"},
        } },
    });
}

test "an array literal gives every item to the array" {
    try expect_body("fn f(a: Point) -> void { line: [2]Point = .{ a, .{ .x = 1 } }; }", &.{
        .{ .build = "line" },
        .{ .share = .{ .name = "line[]", .source = "a" } },
        .{ .build = "line[]" },
    });
}

test "a call inside an expression becomes a temporary" {
    try expect_body("fn f(a: i64) -> void { x: i64 = g(a) + 1; }", &.{
        .{ .let_call = .{ .name = "g(a)", .call = .{ .func = "g", .args = &.{.{ .value = "a" }} } } },
    });
}

test "computed arguments are temporaries" {
    try expect_body(
        \\fn f(b: &Bar, n: i64) -> void {
        \\    free(make());
        \\    show(&b.inner);
        \\    put(.{ .x = n });
        \\}
    , &.{
        .{ .let_call = .{ .name = "make()", .call = .{ .func = "make" } } },
        .{ .call = .{ .func = "free", .args = &.{.{ .value = "make()" }} } },
        .{ .call = .{ .func = "show", .args = &.{.{ .ref = "b" }} } },
        .{ .build = ".{ .x = n }" },
        .{ .share = .{ .name = ".{ .x = n }.x", .source = "n" } },
        .{ .call = .{ .func = "put", .args = &.{.{ .value = ".{ .x = n }" }} } },
    });
}

test "a returned call is returned by its temporary" {
    try expect_body("fn f() -> own<Bar> { return make(); }", &.{
        .{ .let_call = .{ .name = "make()", .call = .{ .func = "make" } } },
        .{ .ret_value = "make()" },
    });
}

test "a value given whole is shared, and an assignment replaces" {
    try expect_body(
        \\fn f(a: Point) -> void {
        \\    b: Point = a;
        \\    b = a;
        \\    b = .{ .x = a.x };
        \\    b.x = a.x + 1;
        \\    b.x += 1;
        \\}
    , &.{
        .{ .share = .{ .name = "b", .source = "a" } },
        .{ .reassign = "b" },
        .{ .share = .{ .name = "b", .source = "a" } },
        .{ .reassign = "b" },
        .{ .build = "b" },
        .{ .share = .{ .name = "b.x", .source = "a.x" } },
        .{ .read = "a.x" },
        .{ .write = "b.x" },
        .{ .read = "b.x" },
        .{ .write = "b.x" },
    });
}

test "fields of a literal are given their values one by one" {
    try expect_body(
        \\fn f(p: Bytes) -> !Buffer {
        \\    buf: Buffer = .{ .data = p, .len = 1, .more = try make(), .inner = .{ .x = p.x } };
        \\    return .{ .data = buf.data };
        \\}
    , &.{
        .{ .build = "buf" },
        .{ .share = .{ .name = "buf.data", .source = "p" } },
        .{ .let_call = .{ .name = "buf.more", .call = .{ .func = "make", .on_error = .propagate } } },
        .{ .build = "buf.inner" },
        .{ .share = .{ .name = "buf.inner.x", .source = "p.x" } },
        .{ .share = .{ .name = ".{ .data = buf.data }.data", .source = "buf.data" } },
        .{ .ret_value = ".{ .data = buf.data }" },
    });
}

test "assigning a call replaces the value with the call's" {
    try expect_body(
        \\fn f(b: own<*Bar>, n: i64) -> !void {
        \\    b = try alloc(n);
        \\}
    , &.{
        .{ .reassign = "b" },
        .{ .let_call = .{ .name = "b", .call = .{
            .func = "alloc",
            .args = &.{.{ .value = "n" }},
            .on_error = .propagate,
        } } },
    });
}

test "~T is own<T>, and a struct can have effects" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const program = try lower_src(arena.allocator(),
        \\File = struct: own { fd: i64, };
        \\Bar = struct { x: i64, };
        \\extern fn open(path: ~*Path) -> !~File;
    );
    try std.testing.expect(program.structs[0].is_owned());
    try std.testing.expect(!program.structs[1].is_owned());
    try std.testing.expectEqualDeep(
        &[_]Effect{.{ .name = "own", .args = &.{"*Path"} }},
        program.fns[0].params[0].effects,
    );
    try std.testing.expectEqualDeep(&[_]Effect{.{ .name = "own", .args = &.{"File"} }}, program.fns[0].returns);
}

test "a borrow given to a field makes the field a reference" {
    try expect_body("fn f(list: &mut List) -> void { c: Cursor = .{ .list = &mut list.head, .at = 1 }; }", &.{
        .{ .build = "c" },
        .{ .borrow = .{ .ref = "c.list", .target = "list", .exclusive = true } },
    });
}

test "conditions are read before the if" {
    try expect_body(
        \\fn f(b: &Bar) -> !void {
        \\    if (b.x > 1) {
        \\        return error.Big;
        \\    } else if (b.ok) {
        \\        return;
        \\    }
        \\}
    , &.{
        .{ .read = "b.x" },
        .{ .if_else = .{
            .then_body = &.{.{ .ret_error = "Big" }},
            .else_body = &.{
                .{ .read = "b.ok" },
                .{ .if_else = .{ .then_body = &.{.ret} } },
            },
        } },
    });
}

const bar_struct =
    \\Bar = struct {
    \\    pub fn init() -> !own<Bar> {}
    \\    pub fn show(self: &Bar) -> void {}
    \\    pub fn reset(self: &mut Bar) -> void {}
    \\    pub fn deinit(self: [own<Bar>, frees]) -> void {}
    \\};
    \\
;

test "structs keep their fields, and functions their declarations" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const program = try lower_src(arena.allocator(),
        \\Point = struct {
        \\    pub x: f64 = 0.0,
        \\    owner: own<Bar>,
        \\};
        \\fn f() -> void {
        \\    n: i64 = 1;
        \\}
    );
    try std.testing.expectEqualDeep(syntax.StructDecl{ .name = "Point", .fields = &.{
        .{ .name = "x", .effects = &.{.{ .name = "f64" }}, .has_default = true },
        .{ .name = "owner", .effects = &.{.{ .name = "own", .args = &.{"Bar"} }}, .public = false },
    }, .place = program.structs[0].place }, program.structs[0]);
    try std.testing.expectEqual(1, program.structs[0].place.?.line());
    try std.testing.expectEqual(5, program.fns[0].place.?.line());
    try std.testing.expectEqualDeep(&[_]syntax.Local{.{
        .name = "n",
        .effects = &.{.{ .name = "i64" }},
        .value = .{ .literal = .{ .integer = "1" } },
        .at = 84,
    }}, program.fns[0].locals);
}

test "expressions keep their shape for the types system" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const program = try lower_src(arena.allocator(), "fn f(b: &Bar) -> void { g(&b.x, (1 + 2.5)); }");
    const field: syntax.Expr.Field = .{ .value = .{ .name = "b" }, .name = "x" };
    const borrowed: syntax.Expr.Borrowed = .{ .value = .{ .field = &field }, .exclusive = false };
    const sum: syntax.Expr.Binary = .{
        .op = "+",
        .left = .{ .literal = .{ .integer = "1" } },
        .right = .{ .literal = .{ .float = "2.5" } },
    };
    try std.testing.expectEqualDeep(&[_]syntax.Use{.{ .statement = .{ .call = .{ .func = "g", .args = &.{
        .{ .borrow = &borrowed },
        .{ .binary = &sum },
    } } } }}, program.fns[0].uses);
}

test "a pointer is a type of its own" {
    try expect_lowered("extern fn create() -> !own<*Bar>;", .{
        .name = "create",
        .returns = &.{.{ .name = "own", .args = &.{"*Bar"} }},
        .effects = &.{.{ .name = "fails" }},
        .body = null,
    });
}

test "methods are named after their struct" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const program = try lower_src(arena.allocator(), bar_struct);
    try std.testing.expectEqual(4, program.fns.len);
    try std.testing.expectEqualStrings("Bar.init", program.fns[0].name);
    try std.testing.expectEqualStrings("Bar.deinit", program.fns[3].name);
}

test "the receiver is passed the way self asks" {
    try expect_body(
        \\fn f() -> !void {
        \\    bar: Bar = try Bar.init();
        \\    bar.show();
        \\    bar.reset();
        \\    bar.deinit();
        \\}
        \\
    ++ bar_struct, &.{
        .{ .let_call = .{ .name = "bar", .call = .{ .func = "Bar.init", .on_error = .propagate } } },
        .{ .call = .{ .func = "Bar.show", .args = &.{.{ .ref = "bar" }} } },
        .{ .call = .{ .func = "Bar.reset", .args = &.{.{ .ref_mut = "bar" }} } },
        .{ .call = .{ .func = "Bar.deinit", .args = &.{.{ .value = "bar" }} } },
    });
}

test "a reference receiver is passed on as it is" {
    try expect_body("fn f(r: &Bar) -> void { r.reset(); }\n" ++ bar_struct, &.{
        .{ .call = .{ .func = "Bar.reset", .args = &.{.{ .value = "r" }} } },
    });
}

test "a method call needs a receiver that's declared" {
    try expect_lowering_error("fn f() -> void { bar.deinit(); }", "test.qu:1:18: `bar` isn't declared");
}

test "a method must exist" {
    try expect_lowering_error("fn f(b: &Bar) -> void { b.nope(); }\n" ++ bar_struct, "test.qu:1:25: `Bar` has no method `nope`");
}

test "a function without parameters can't be called on a value" {
    try expect_lowering_error("fn f(b: &Bar) -> void { b.init(); }\n" ++ bar_struct, "test.qu:1:25: `Bar.init` takes no parameters, so it can't be called on `b`");
}

test "the receiver is the first parameter, whatever its name" {
    try expect_body(
        \\fn f(r: &Bar) -> void { r.size(); }
        \\Bar = struct {
        \\    pub fn size(bar: &Bar) -> void {}
        \\};
    , &.{
        .{ .call = .{ .func = "Bar.size", .args = &.{.{ .ref = "r" }} } },
    });
}

test "the first parameter must be the receiver's type" {
    try expect_lowering_error(
        \\fn f(r: &Bar) -> void { r.scale(); }
        \\Bar = struct {
        \\    pub fn scale(by: i64) -> void {}
        \\};
    , "test.qu:1:25: the first parameter of `Bar.scale` isn't a `Bar`, so it can't be called on `r`");
}

test "a field is passed and returned as itself, also when read through a reference" {
    try expect_body(
        \\fn f(b: Buffer, r: &Buffer) -> i64 {
        \\    free(b.data);
        \\    return r.len;
        \\}
    , &.{
        .{ .call = .{ .func = "free", .args = &.{.{ .value = "b.data" }} } },
        .{ .ret_value = "r.len" },
    });
}

test "`?` can go inside brackets" {
    try expect_lowered("extern fn close(b: [?own<Bar>, frees]) -> void;", .{
        .name = "close",
        .params = &.{.{ .name = "b", .effects = &.{
            .{ .name = "nullable" },
            .{ .name = "own", .args = &.{"Bar"} },
            .{ .name = "frees" },
        } }},
        .returns = &.{.{ .name = "void" }},
        .body = null,
    });
}

test "an if with a capture unwraps on one path, and is null on the other" {
    try expect_body(
        \\fn f(maybe: [?own<Bar>, frees]) -> void {
        \\    if (maybe) |p| {
        \\        free(p);
        \\    }
        \\}
    , &.{
        .{ .if_else = .{
            .then_body = &.{
                .{ .unwrap = .{ .name = "p", .source = "maybe", .kind = .value } },
                .{ .call = .{ .func = "free", .args = &.{.{ .value = "p" }} } },
            },
            .else_body = &.{.{ .none = "maybe" }},
        } },
    });
}

test "orelse gives what may be null, or else the replacement" {
    try expect_body(
        \\fn f() -> !void {
        \\    b: own<Bar> = find() orelse try make();
        \\}
    , &.{
        .{ .let_call = .{ .name = "find()", .call = .{ .func = "find" } } },
        .{ .if_else = .{
            .then_body = &.{.{ .unwrap = .{ .name = "b", .source = "find()", .kind = .value } }},
            .else_body = &.{
                .{ .none = "find()" },
                .{ .let_call = .{ .name = "b", .call = .{ .func = "make", .on_error = .propagate } } },
            },
        } },
    });
}

test "a lowering error says where it is" {
    try expect_lowering_error("fn f() -> void {\n    make().x = 1;\n}", "test.qu:2:5: only names, and the fields and items in them, can be assigned to");
}
