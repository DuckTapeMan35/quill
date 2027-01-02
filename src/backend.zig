const std = @import("std");
const llvm = @import("llvm.zig");

// Built from src/runtime.zig by build.zig
const runtime_debug = @embedFile("runtime_debug.bc");
const runtime_fast = @embedFile("runtime_fast.bc");

// `debug` isn't optimized, and only `fast` lets integers wrap when they overflow
pub const Mode = enum {
    debug,
    safe,
    release,
    fast,

    // Whether a program says which lines it's from
    pub fn has_lines(mode: Mode) bool {
        return mode == .debug or mode == .safe;
    }
};

// The program and the runtime become one module, so the runtime can be inlined into the program
pub fn emit_object(alloc: std.mem.Allocator, ir: []const u8, path: [:0]const u8, mode: Mode, coroutines: bool) !?[]const u8 {
    llvm.initialize_native_target();
    const context = llvm.LLVMContextCreate();
    defer llvm.LLVMContextDispose(context);
    var diagnostics: Diagnostics = .{ .alloc = alloc };
    llvm.LLVMContextSetDiagnosticHandler(context, Diagnostics.handle, &diagnostics);

    const program = switch (try parse(alloc, context, ir, "program")) {
        .module => |m| m,
        .failed => |message| return message,
    };
    defer llvm.LLVMDisposeModule(program);
    const runtime = switch (try parse(alloc, context, if (mode == .debug) runtime_debug else runtime_fast, "runtime")) {
        .module => |m| m,
        .failed => |message| return message,
    };
    // The runtime was built for this machine
    llvm.LLVMSetTarget(program, llvm.LLVMGetTarget(runtime));
    llvm.LLVMSetDataLayout(program, llvm.LLVMGetDataLayoutStr(runtime));
    if (llvm.LLVMLinkModules2(program, runtime) != 0) return diagnostics.errors.items;
    internalize(program);

    if (mode.has_lines()) keep_calls(context, program);

    var target: ?*llvm.Target = null;
    var message: ?[*:0]u8 = null;
    if (llvm.LLVMGetTargetFromTriple(llvm.LLVMGetTarget(program), &target, &message) != 0) return try take(alloc, message.?);
    const cpu = llvm.LLVMGetHostCPUName();
    defer llvm.LLVMDisposeMessage(cpu);
    const features = llvm.LLVMGetHostCPUFeatures();
    defer llvm.LLVMDisposeMessage(features);
    const level: llvm.CodeGenOptLevel = if (mode == .debug) .none else .default;
    const machine = llvm.LLVMCreateTargetMachine(target.?, llvm.LLVMGetTarget(program), cpu, features, level, .pic, .default);
    defer llvm.LLVMDisposeTargetMachine(machine);

    // What the program doesn't use of the runtime goes first. Debug builds aren't optimized, so the
    // runtime's checks see every call as written. Suspending functions still have to be made into state
    // machines, which LLVM only does for the ones called.
    const passes: [*:0]const u8 = if (mode != .debug)
        "globaldce,default<O2>"
    else if (coroutines)
        "globaldce,coro-early,cgscc(coro-split),coro-cleanup"
    else
        "globaldce";
    {
        const options = llvm.LLVMCreatePassBuilderOptions();
        defer llvm.LLVMDisposePassBuilderOptions(options);
        if (llvm.LLVMRunPasses(program, passes, machine, options)) |err| {
            const text = llvm.LLVMGetErrorMessage(err);
            defer llvm.LLVMDisposeErrorMessage(text);
            return try alloc.dupe(u8, std.mem.span(text));
        }
    }
    if (llvm.LLVMTargetMachineEmitToFile(machine, program, path, .object, &message) != 0) return try take(alloc, message.?);
    return null;
}

// Only `main` is called from outside. This also turns the runtime's exports, which Zig makes aliases
// that calls can't be inlined through, into plain functions.
fn internalize(module: *llvm.Module) void {
    var function = llvm.LLVMGetFirstFunction(module);
    while (function) |f| : (function = llvm.LLVMGetNextFunction(f)) hide(f);
    var global = llvm.LLVMGetFirstGlobal(module);
    while (global) |g| : (global = llvm.LLVMGetNextGlobal(g)) hide(g);
    var alias = llvm.LLVMGetFirstGlobalAlias(module);
    while (alias) |a| : (alias = llvm.LLVMGetNextGlobalAlias(a)) hide(a);
}

// Keeps what a panic says its calls from: frame pointers, to walk from each function to its caller, and
// a call for each check that can fail, which LLVM would make one call of, from no line
fn keep_calls(context: *llvm.Context, module: *llvm.Module) void {
    const on_function = std.math.maxInt(c_uint);
    const frames = llvm.LLVMCreateStringAttribute(context, "frame-pointer", "frame-pointer".len, "all", "all".len);
    const noreturn_kind = llvm.LLVMGetEnumAttributeKindForName("noreturn", "noreturn".len);
    const apart = llvm.LLVMCreateEnumAttribute(context, llvm.LLVMGetEnumAttributeKindForName("nomerge", "nomerge".len), 0);
    var function = llvm.LLVMGetFirstFunction(module);
    while (function) |f| : (function = llvm.LLVMGetNextFunction(f)) {
        if (llvm.LLVMIsDeclaration(f) != 0) continue;
        llvm.LLVMAddAttributeAtIndex(f, on_function, frames);
        if (llvm.LLVMGetEnumAttributeAtIndex(f, on_function, noreturn_kind) != null) {
            llvm.LLVMAddAttributeAtIndex(f, on_function, apart);
        }
    }
}

fn hide(value: *llvm.Value) void {
    if (llvm.LLVMIsDeclaration(value) != 0) return;
    var length: usize = 0;
    const name = llvm.LLVMGetValueName2(value, &length)[0..length];
    // `llvm.` globals are LLVM's own, like the list of constructors
    if (std.mem.eql(u8, name, "main") or std.mem.startsWith(u8, name, "llvm.")) return;
    llvm.LLVMSetLinkage(value, .internal);
    llvm.LLVMSetVisibility(value, .default);
}

fn parse(alloc: std.mem.Allocator, context: *llvm.Context, bytes: []const u8, name: [*:0]const u8) !union(enum) { module: *llvm.Module, failed: []const u8 } {
    const buffer = llvm.LLVMCreateMemoryBufferWithMemoryRangeCopy(bytes.ptr, bytes.len, name);
    defer llvm.LLVMDisposeMemoryBuffer(buffer);
    var module: ?*llvm.Module = null;
    var message: ?[*:0]u8 = null;
    if (llvm.LLVMParseIRInContext2(context, buffer, &module, &message) != 0) return .{ .failed = try take(alloc, message.?) };
    return .{ .module = module.? };
}

fn take(alloc: std.mem.Allocator, message: [*:0]u8) ![]const u8 {
    defer llvm.LLVMDisposeMessage(message);
    return alloc.dupe(u8, std.mem.span(message));
}

// Without a handler, an error in linking modules ends the whole process
const Diagnostics = struct {
    alloc: std.mem.Allocator,
    errors: std.ArrayList(u8) = .empty,

    fn handle(info: *llvm.DiagnosticInfo, context: ?*anyopaque) callconv(.c) void {
        const self: *Diagnostics = @ptrCast(@alignCast(context.?));
        if (llvm.LLVMGetDiagInfoSeverity(info) != .err) return;
        const text = llvm.LLVMGetDiagInfoDescription(info);
        defer llvm.LLVMDisposeMessage(text);
        self.errors.print(self.alloc, "{s}\n", .{std.mem.span(text)}) catch {};
    }
};
