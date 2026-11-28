const std = @import("std");

fn createExecutable(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    strip: bool,
    cairn_mod: *std.Build.Module,
) *std.Build.Step.Compile {
    return b.addExecutable(.{
        .name = "cairn",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .imports = &.{.{ .name = "cairn", .module = cairn_mod }},
        }),
    });
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = optimize == .ReleaseFast or optimize == .ReleaseSmall;

    const mod = b.addModule("cairn", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
    });

    const exe = createExecutable(b, target, optimize, strip, mod);
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);

    const run_step = b.step("run", "Run cairn");
    run_step.dependOn(&run_cmd.step);

    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const mod_tests = b.addTest(.{ .root_module = test_mod });
    const run_mod_tests = b.addRunArtifact(mod_tests);

    const exe_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "cairn", .module = test_mod }},
        }),
    });
    const run_exe_tests = b.addRunArtifact(exe_tests);

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_exe_tests.step);

    const release_step = b.step("release", "Build release binaries for all platforms");
    const ReleaseTarget = struct {
        cpu_arch: std.Target.Cpu.Arch,
        os_tag: std.Target.Os.Tag,
        abi: ?std.Target.Abi = null,
        name: []const u8,
    };
    const release_targets: []const ReleaseTarget = &.{
        .{ .cpu_arch = .x86_64, .os_tag = .macos, .name = "x86_64-macos" },
        .{ .cpu_arch = .aarch64, .os_tag = .macos, .name = "aarch64-macos" },
        .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .musl, .name = "x86_64-linux" },
        .{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .musl, .name = "aarch64-linux" },
        .{ .cpu_arch = .x86_64, .os_tag = .windows, .name = "x86_64-windows" },
        .{ .cpu_arch = .aarch64, .os_tag = .windows, .name = "aarch64-windows" },
    };
    for (release_targets) |rt| {
        const resolved = b.resolveTargetQuery(.{
            .cpu_arch = rt.cpu_arch,
            .os_tag = rt.os_tag,
            .abi = rt.abi,
        });
        const rel_mod = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = resolved,
            .optimize = .ReleaseFast,
            .strip = true,
        });
        const rel_exe = createExecutable(b, resolved, .ReleaseFast, true, rel_mod);
        const install = b.addInstallArtifact(rel_exe, .{
            .dest_dir = .{ .override = .{ .custom = rt.name } },
        });
        release_step.dependOn(&install.step);
    }
}
