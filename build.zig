const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = optimize != .Debug;

    const mod = b.addModule("cairn", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
    });

    const exe = b.addExecutable(.{
        .name = "cairn",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .imports = &.{
                .{ .name = "cairn", .module = mod },
            },
        }),
    });

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);

    const run_step = b.step("run", "Run cairn");
    run_step.dependOn(&run_cmd.step);

    const mod_tests = b.addTest(.{ .root_module = mod });
    const run_mod_tests = b.addRunArtifact(mod_tests);

    const exe_tests = b.addTest(.{ .root_module = exe.root_module });
    const run_exe_tests = b.addRunArtifact(exe_tests);

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_exe_tests.step);

    // Release step: build optimized binaries for distribution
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
        const query: std.Target.Query = .{
            .cpu_arch = rt.cpu_arch,
            .os_tag = rt.os_tag,
            .abi = rt.abi,
        };
        const rel_mod = b.addModule("cairn_rel", .{
            .root_source_file = b.path("src/root.zig"),
            .target = b.resolveTargetQuery(query),
            .optimize = .ReleaseFast,
            .strip = true,
        });
        const rel_exe = b.addExecutable(.{
            .name = "cairn",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/main.zig"),
                .target = b.resolveTargetQuery(query),
                .optimize = .ReleaseFast,
                .strip = true,
                .imports = &.{
                    .{ .name = "cairn", .module = rel_mod },
                },
            }),
        });
        const install = b.addInstallArtifact(rel_exe, .{
            .dest_dir = .{ .override = .{ .custom = rt.name } },
        });
        release_step.dependOn(&install.step);
    }
}
