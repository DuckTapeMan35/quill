const std = @import("std");

// A line of what `zig libc` says, like `crt_dir=/usr/lib/x86_64-linux-gnu`
fn libc_field(b: *std.Build, name: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, b.run(&.{ b.graph.zig_exe, "libc" }), '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, name) and line.len > name.len and line[name.len] == '=') return line[name.len + 1 ..];
    }
    std.debug.panic("`zig libc` doesn't say where `{s}` is", .{name});
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const ts_options = b.addOptions();
    ts_options.addOption(bool, "enable_wasm", false);

    const ts_mod = b.createModule(.{
        .root_source_file = b.path("deps/zig-tree-sitter/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    ts_mod.addOptions("build", ts_options);
    ts_mod.addCSourceFile(.{ .file = b.path("deps/tree-sitter/lib/src/lib.c"), .flags = &.{"-std=c11"} });
    ts_mod.addIncludePath(b.path("deps/tree-sitter/lib/include"));
    ts_mod.addIncludePath(b.path("deps/tree-sitter/lib/src"));
    ts_mod.addCMacro("_POSIX_C_SOURCE", "200112L");
    ts_mod.addCMacro("_DEFAULT_SOURCE", "");
    ts_mod.addCMacro("_BSD_SOURCE", "");
    ts_mod.addCMacro("_DARWIN_C_SOURCE", "");

    const ts_gen = b.addSystemCommand(&.{ "tree-sitter", "generate", "--js-runtime", "native" });
    ts_gen.addFileArg(b.path("tree_sitter_quill/grammar.js"));
    ts_gen.addArg("-o");
    const parser_dir = ts_gen.addOutputDirectoryArg("tree_sitter_quill");
    ts_gen.setCwd(b.path("tree_sitter_quill"));

    const mod = b.addModule("quill", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "tree-sitter", .module = ts_mod }},
    });
    mod.addCSourceFile(.{ .file = parser_dir.path(b, "parser.c") });
    mod.addIncludePath(parser_dir);
    mod.linkSystemLibrary("LLVM", .{});
    mod.linkSystemLibrary("clang", .{});

    // Programs are linked by LLD in quill's own process, through a C++ shim, since LLD has no C API.
    // LLD and LLVM are built against libstdc++, so the shim is built by the system's C++ compiler and
    // linked with libstdc++, not Zig's libc++.
    const cxx = b.graph.environ_map.get("CXX") orelse "c++";
    const shim = b.addSystemCommand(&.{ cxx, "-c", "-std=c++17", "-fno-rtti", "-fno-exceptions", "-fPIC", "-O2" });
    shim.addFileArg(b.path("src/link.cpp"));
    shim.addArg("-o");
    mod.addObjectFile(shim.addOutputFileArg("link.o"));
    mod.linkSystemLibrary("lldELF", .{ .preferred_link_mode = .static });
    mod.linkSystemLibrary("lldCommon", .{ .preferred_link_mode = .static });
    mod.linkSystemLibrary("zstd", .{});
    mod.linkSystemLibrary("z", .{});
    const libstdcxx = std.mem.trim(u8, b.run(&.{ cxx, "-print-file-name=libstdc++.so" }), "\n");
    mod.addObjectFile(.{ .cwd_relative = libstdcxx });
    mod.addRPath(.{ .cwd_relative = std.fs.path.dirname(libstdcxx).? });

    // Where the C library is, found once here, so building a program needs nothing but quill
    const libc = b.addOptions();
    libc.addOption([]const u8, "crt_dir", libc_field(b, "crt_dir"));
    libc.addOption([]const []const u8, "include_dirs", &.{ libc_field(b, "include_dir"), libc_field(b, "sys_include_dir") });
    libc.addOption([]const u8, "dynamic_linker", target.result.dynamic_linker.get() orelse @panic("no dynamic linker for this target"));
    mod.addOptions("libc", libc);

    // The runtime goes into every program's module as bitcode, one for each mode. It's built for the
    // baseline CPU, so LLVM can inline it into code built for this machine's.
    const runtime_target = b.resolveTargetQuery(.{
        .cpu_arch = target.result.cpu.arch,
        .os_tag = target.result.os.tag,
        .abi = target.result.abi,
        .cpu_model = .baseline,
    });
    for ([_]std.builtin.Optimize{ .debug, .fast }) |mode| {
        const runtime = b.addObject(.{
            .name = b.fmt("runtime_{t}", .{mode}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/runtime.zig"),
                .target = runtime_target,
                .optimize = mode,
                .strip = true,
            }),
            .use_llvm = true,
        });
        mod.addAnonymousImport(b.fmt("runtime_{t}.bc", .{mode}), .{ .root_source_file = runtime.getEmittedLlvmBc() });
    }

    // Zig's compiler-rt, linked into every program for what the runtime and LLVM's code call on, like
    // 128-bit division and stack probes, which a C toolchain would otherwise bring
    const compiler_rt = b.addLibrary(.{
        .name = "compiler_rt",
        .linkage = .static,
        .root_module = b.createModule(.{
            .root_source_file = b.addWriteFiles().add("empty.zig", ""),
            .target = runtime_target,
            .optimize = .fast,
            .strip = true,
            .pic = true,
        }),
    });
    compiler_rt.bundle_compiler_rt = true;
    mod.addAnonymousImport("compiler_rt.a", .{ .root_source_file = compiler_rt.getEmittedBin() });

    // What says which calls led to a panic, linked into the programs that have lines
    const trace = b.addLibrary(.{
        .name = "trace",
        .linkage = .static,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/trace.zig"),
            .target = runtime_target,
            .optimize = .small,
            .strip = true,
            .pic = true,
            .omit_frame_pointer = false,
        }),
    });
    mod.addAnonymousImport("trace.a", .{ .root_source_file = trace.getEmittedBin() });

    const exe = b.addExecutable(.{
        .name = "quill",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "quill", .module = mod }},
        }),
    });
    b.installArtifact(exe);
    b.installDirectory(.{ .source_dir = b.path("lib/std"), .install_dir = .prefix, .install_subdir = "lib/std" });
    // The compiler's own C headers, like `stddef.h`, which the C library's headers include
    const c_headers = std.Build.LazyPath.zig_lib.path(b, "include");
    b.installDirectory(.{ .source_dir = c_headers, .install_dir = .prefix, .install_subdir = "lib/include" });

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run quill").dependOn(&run.step);

    // The tests use zig's C headers where they are. Options take files, not directories, so this names
    // one of them.
    const test_config = b.addOptions();
    test_config.addOptionPath("stddef_h", c_headers.path(b, "stddef.h"));

    // C for the run tests to call, to check values cross as C passes them. Built for release, so it
    // needs none of the sanitizer runtime Zig puts in debug C.
    const abi = b.addLibrary(.{
        .name = "abi",
        .linkage = .static,
        .root_module = b.createModule(.{ .target = target, .optimize = .ReleaseFast, .link_libc = true, .pic = true }),
    });
    abi.root_module.addCSourceFile(.{ .file = b.path("tests/run/c/abi.c") });
    test_config.addOptionPath("abi_h", b.path("tests/run/c/abi.h"));
    test_config.addOptionPath("abi_lib", abi.getEmittedBin());

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = mod })).step);
    // The runtime's own tests, built as a debug program's runtime is, with the C library a program has for its threads
    const runtime_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/runtime.zig"),
        .target = target,
        .optimize = .Debug,
        .link_libc = true,
    }) });
    test_step.dependOn(&b.addRunArtifact(runtime_tests).step);
    for ([_][]const u8{ "states", "syntax", "parse", "report", "lower", "manifest", "programs", "run" }) |name| {
        const tests = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path(b.fmt("tests/{s}_test.zig", .{name})),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "quill", .module = mod },
                .{ .name = "config", .module = test_config.createModule() },
            },
        }) });
        const run_tests = b.addRunArtifact(tests);
        run_tests.setCwd(b.path("."));
        // What they compare has no colours, whatever terminal they're run from
        run_tests.color = .disable;
        // The .qu programs are read at run time, so the cache can't tell when they change
        if (std.mem.eql(u8, name, "programs") or std.mem.eql(u8, name, "run")) run_tests.has_side_effects = true;
        // Builds have the installed compiler compile their programs
        if (std.mem.eql(u8, name, "run")) run_tests.step.dependOn(b.getInstallStep());
        test_step.dependOn(&run_tests.step);
    }
}
