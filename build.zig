const std = @import("std");
const zon = @import("build.zig.zon");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // Ship a fast binary by default; `zig build -Doptimize=Debug` opts back in.
    //
    // Deliberately not `standardOptimizeOption`: with a preferred mode that
    // helper still defaults to Debug unless `-Drelease` is passed, so a plain
    // `zig build` — which is what CI, the release workflow, and anyone building
    // from source runs — produced a Debug binary whose allocator captures a
    // stack trace on every allocation. That is around 25x slower on a tree of
    // any size. The default is the mode we ship.
    const optimize_name = b.option(
        []const u8,
        "optimize",
        "Prioritize performance, safety, or binary size",
    );
    const optimize: std.lang.Optimize = if (optimize_name) |name|
        std.lang.Optimize.fromString(name) orelse std.debug.panic("unknown optimize mode: {s}", .{name})
    else
        .fast;
    const apricot_source = b.option(std.Build.LazyPath, "apricot-source", "Path to a local Apricot checkout");

    // Release packaging passes -Dstatic=true for Linux/musl. Keep this an
    // explicit build property instead of relying on Zig's target-dependent
    // default executable linkage.
    const static_executable = b.option(
        bool,
        "static",
        "Statically link the executable (used by Linux/musl release builds)",
    ) orelse false;
    const test_filters = b.option(
        []const []const u8,
        "test-filter",
        "Only run tests whose name contains this substring",
    ) orelse &[0][]const u8{};

    const apricot_mod = apricotModule(b, target, optimize, apricot_source) orelse return;
    const libdeflate = buildLibdeflate(b, target);

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = optimize != .debug,
        .link_libc = true,
    });
    linkLibgit2(b, exe_mod, target, optimize);
    exe_mod.linkLibrary(libdeflate);
    exe_mod.addImport("apricot", apricot_mod);

    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", zon.version);
    exe_mod.addOptions("build_options", build_options);

    const exe = b.addExecutable(.{
        .name = "sdt",
        .root_module = exe_mod,
        .linkage = if (static_executable) .static else null,
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run the sdt binary");
    run_step.dependOn(&run_cmd.step);

    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        // Tests always run in Debug for leak detection and safety checks.
        .optimize = .debug,
        .link_libc = true,
    });
    linkLibgit2(b, test_mod, target, .debug);
    test_mod.linkLibrary(libdeflate);
    const apricot_test_mod = apricotModule(b, target, .debug, apricot_source) orelse return;
    test_mod.addImport("apricot", apricot_test_mod);
    test_mod.addOptions("build_options", build_options);
    const tests = b.addTest(.{ .root_module = test_mod, .filters = test_filters });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);

    const fmt_paths = b.pathList(&.{ "src", "build.zig" });
    const fmt = b.addFmt(.{ .paths = fmt_paths });
    const fmt_step = b.step("fmt", "Format the source tree");
    fmt_step.dependOn(&fmt.step);

    const fmt_check = b.addFmt(.{ .paths = fmt_paths, .check = true });
    const fmt_check_step = b.step("fmt-check", "Fail if the source tree is unformatted");
    fmt_check_step.dependOn(&fmt_check.step);

    const typecheck_step = b.step("typecheck", "Type-check Superdetermine");
    typecheck_step.dependOn(&exe.step);

    const lint_step = b.step("lint", "Run static checks");
    lint_step.dependOn(&fmt_check.step);
    lint_step.dependOn(&exe.step);

    const check_step = b.step("check", "Run all quality gates");
    check_step.dependOn(&fmt_check.step);
    check_step.dependOn(&exe.step);
    check_step.dependOn(&run_tests.step);
}

fn apricotModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    source: ?std.Build.LazyPath,
) ?*std.Build.Module {
    if (source) |root| return b.createModule(.{
        .root_source_file = root.path(b, "src/lib.zig"),
        .target = target,
        .optimize = optimize,
    });
    const dependency = b.lazyDependency("apricot", .{ .target = target, .optimize = optimize }) orelse return null;
    return dependency.module("apricot");
}

fn linkLibgit2(
    b: *std.Build,
    m: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) void {
    // Build libgit2 (and its bundled deps) from source and statically link it,
    // so the released binary carries no runtime dependency on libgit2.
    const libgit2 = b.dependency("libgit2", .{
        .target = target,
        .optimize = optimize,
        .@"enable-ssh" = true,
    });
    if (target.result.os.tag.isDarwin() or target.result.os.tag == .linux) {
        for (libgit2.artifact("git2").root_module.link_objects.items) |link| {
            if (link == .other_step and std.mem.eql(u8, link.other_step.name, "ssh2")) {
                link.other_step.root_module.addCMacro("HAVE_SYS_UN_H", "1");
                link.other_step.root_module.addCMacro("HAVE_O_NONBLOCK", "1");
                link.other_step.root_module.addCMacro("HAVE_POLL", "1");
            }
        }
    }
    m.addImport("git2", libgit2.module("git2"));
}

fn buildLibdeflate(b: *std.Build, target: std.Build.ResolvedTarget) *std.Build.Step.Compile {
    const upstream = b.dependency("libdeflate", .{});
    const lib = b.addLibrary(.{
        .name = "deflate",
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = .fast,
            .link_libc = true,
        }),
    });
    lib.root_module.addCSourceFiles(.{
        .root = upstream.path(""),
        .files = &.{
            "lib/adler32.c",
            "lib/arm/cpu_features.c",
            "lib/crc32.c",
            "lib/deflate_compress.c",
            "lib/deflate_decompress.c",
            "lib/gzip_compress.c",
            "lib/gzip_decompress.c",
            "lib/utils.c",
            "lib/x86/cpu_features.c",
            "lib/zlib_compress.c",
            "lib/zlib_decompress.c",
        },
        .flags = &.{"-O2"},
    });
    lib.installHeader(upstream.path("libdeflate.h"), "libdeflate.h");
    return lib;
}
