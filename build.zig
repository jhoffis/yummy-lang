//! Builds the Yum compiler, yumc, from the repository root. Same as running
//! `zig build` in compiler/: the binary lands in compiler/zig-out/bin either
//! way. The examples are not built here; run `yumc build` inside one.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.createModule(.{
        .root_source_file = b.path("compiler/src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    const exe = b.addExecutable(.{ .name = "yumc", .root_module = mod });
    const install = b.addInstallArtifact(exe, .{
        .dest_dir = .{ .override = .{ .custom = "../compiler/zig-out/bin" } },
    });
    b.getInstallStep().dependOn(&install.step);

    const run = b.addRunArtifact(exe);
    run.step.dependOn(b.getInstallStep());
    b.step("run", "Run yumc").dependOn(&run.step);

    const tests = b.addTest(.{ .root_module = mod });
    b.step("test", "Run yumc's unit tests").dependOn(&b.addRunArtifact(tests).step);
}
