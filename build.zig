const std = @import("std");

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

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run quill").dependOn(&run.step);

    // The run tests compile programs with the same zig that builds quill
    const test_config = b.addOptions();
    test_config.addOption([]const u8, "zig_exe", b.graph.zig_exe);

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = mod })).step);
    // The runtime's own tests, built as a debug program's runtime is
    const runtime_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/runtime.zig"),
        .target = target,
        .optimize = .Debug,
    }) });
    test_step.dependOn(&b.addRunArtifact(runtime_tests).step);
    for ([_][]const u8{ "states", "syntax", "parse", "lower", "programs", "run" }) |name| {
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
        // The .qu programs are read at run time, so the cache can't tell when they change
        if (std.mem.eql(u8, name, "programs") or std.mem.eql(u8, name, "run")) run_tests.has_side_effects = true;
        test_step.dependOn(&run_tests.step);
    }
}
