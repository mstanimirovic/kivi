const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.addModule("kivi", .{
        .root_source_file = b.path("src/kivi.zig"),
        .target = target,
        .optimize = optimize,
    });

    const c_mod = b.createModule(.{
        .root_source_file = b.path("src/c_api.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .strip = true,
        .imports = &.{.{ .name = "kivi", .module = mod }},
    });
    const lib = b.addLibrary(.{ .name = "kivi", .linkage = .static, .root_module = c_mod });
    lib.bundle_compiler_rt = true;
    lib.installHeader(b.path("include/kivi.h"), "kivi.h");

    b.installArtifact(lib);

    const tests = b.addTest(.{ .root_module = mod });
    b.step("test", "Run tests").dependOn(&b.addRunArtifact(tests).step);

    const bench = b.addExecutable(.{
        .name = "bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/bench.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "kivi", .module = mod }},
        }),
    });
    b.step("bench", "Run benchmarks").dependOn(&b.addRunArtifact(bench).step);
}
