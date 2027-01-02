const builtin = @import("builtin");

pub const Bool = c_int;
pub const Context = opaque {};
pub const Attribute = opaque {};
pub const Module = opaque {};
pub const MemoryBuffer = opaque {};
pub const Target = opaque {};
pub const TargetMachine = opaque {};
pub const PassBuilderOptions = opaque {};
pub const Error = opaque {};
pub const DiagnosticInfo = opaque {};
pub const Value = opaque {};

pub const CodeGenOptLevel = enum(c_int) { none, less, default, aggressive };
pub const RelocMode = enum(c_int) { default, static, pic, _ };
pub const CodeModel = enum(c_int) { default, _ };
pub const FileType = enum(c_int) { assembly, object };
pub const DiagnosticSeverity = enum(c_int) { err, warning, remark, note };
pub const Linkage = enum(c_int) { external = 0, internal = 8, _ };
pub const Visibility = enum(c_int) { default, hidden, protected };

pub const DiagnosticHandler = *const fn (*DiagnosticInfo, ?*anyopaque) callconv(.c) void;

pub extern fn LLVMContextCreate() *Context;
pub extern fn LLVMContextDispose(*Context) void;
pub extern fn LLVMContextSetDiagnosticHandler(*Context, DiagnosticHandler, ?*anyopaque) void;
pub extern fn LLVMGetDiagInfoDescription(*DiagnosticInfo) [*:0]u8;
pub extern fn LLVMGetDiagInfoSeverity(*DiagnosticInfo) DiagnosticSeverity;
pub extern fn LLVMDisposeMessage([*:0]u8) void;

pub extern fn LLVMCreateMemoryBufferWithMemoryRangeCopy(data: [*]const u8, len: usize, name: [*:0]const u8) *MemoryBuffer;
pub extern fn LLVMDisposeMemoryBuffer(*MemoryBuffer) void;
// Reads text IR or bitcode; leaves the buffer to the caller
pub extern fn LLVMParseIRInContext2(*Context, *MemoryBuffer, out: *?*Module, message: *?[*:0]u8) Bool;

pub extern fn LLVMDisposeModule(*Module) void;
pub extern fn LLVMGetTarget(*Module) [*:0]const u8;
pub extern fn LLVMSetTarget(*Module, triple: [*:0]const u8) void;
pub extern fn LLVMGetDataLayoutStr(*Module) [*:0]const u8;
pub extern fn LLVMSetDataLayout(*Module, layout: [*:0]const u8) void;
// Destroys `src`, whether it succeeds or not; errors go to the context's diagnostic handler
pub extern fn LLVMLinkModules2(dest: *Module, src: *Module) Bool;

pub extern fn LLVMGetFirstFunction(*Module) ?*Value;
pub extern fn LLVMCreateStringAttribute(*Context, key: [*]const u8, c_uint, text: [*]const u8, c_uint) *Attribute;
pub extern fn LLVMGetEnumAttributeKindForName(name: [*]const u8, usize) c_uint;
pub extern fn LLVMCreateEnumAttribute(*Context, kind: c_uint, value: u64) *Attribute;
pub extern fn LLVMGetEnumAttributeAtIndex(function: *Value, index: c_uint, kind: c_uint) ?*Attribute;
pub extern fn LLVMAddAttributeAtIndex(function: *Value, index: c_uint, *Attribute) void;
pub extern fn LLVMGetNextFunction(*Value) ?*Value;
pub extern fn LLVMGetFirstGlobal(*Module) ?*Value;
pub extern fn LLVMGetNextGlobal(*Value) ?*Value;
pub extern fn LLVMGetFirstGlobalAlias(*Module) ?*Value;
pub extern fn LLVMGetNextGlobalAlias(*Value) ?*Value;
pub extern fn LLVMIsDeclaration(*Value) Bool;
pub extern fn LLVMGetValueName2(*Value, length: *usize) [*]const u8;
pub extern fn LLVMSetLinkage(*Value, Linkage) void;
pub extern fn LLVMSetVisibility(*Value, Visibility) void;

pub extern fn LLVMGetTargetFromTriple(triple: [*:0]const u8, out: *?*Target, message: *?[*:0]u8) Bool;
pub extern fn LLVMGetHostCPUName() [*:0]u8;
pub extern fn LLVMGetHostCPUFeatures() [*:0]u8;
pub extern fn LLVMCreateTargetMachine(*Target, triple: [*:0]const u8, cpu: [*:0]const u8, features: [*:0]const u8, CodeGenOptLevel, RelocMode, CodeModel) *TargetMachine;
pub extern fn LLVMDisposeTargetMachine(*TargetMachine) void;
pub extern fn LLVMTargetMachineEmitToFile(*TargetMachine, *Module, path: [*:0]const u8, FileType, message: *?[*:0]u8) Bool;

pub extern fn LLVMCreatePassBuilderOptions() *PassBuilderOptions;
pub extern fn LLVMDisposePassBuilderOptions(*PassBuilderOptions) void;
pub extern fn LLVMRunPasses(*Module, passes: [*:0]const u8, *TargetMachine, *PassBuilderOptions) ?*Error;
pub extern fn LLVMGetErrorMessage(*Error) [*:0]u8;
pub extern fn LLVMDisposeErrorMessage([*:0]u8) void;

// Inline, since LLVM takes a function whose name starts with `llvm.` for one of its own
pub inline fn initialize_native_target() void {
    const name = switch (builtin.cpu.arch) {
        .x86_64 => "X86",
        .aarch64 => "AArch64",
        else => @compileError("quill can't build programs for this architecture yet"),
    };
    inline for (.{ "TargetInfo", "Target", "TargetMC", "AsmPrinter", "AsmParser" }) |part| {
        const initialize = @extern(*const fn () callconv(.c) void, .{ .name = "LLVMInitialize" ++ name ++ part });
        initialize();
    }
}
