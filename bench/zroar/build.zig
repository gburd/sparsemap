//! Build for the zroar review's tools: the differential test against a
//! sorted-array oracle and the minimal repros cited in REVIEW.md.
//!
//!     zig build -Dzroar=<zroar checkout> difftest -- --seed 1 --seconds 60
//!     zig build -Dzroar=<zroar checkout> repro -- <case>
//!
//! zroar is imported by path, so the checkout is read and never modified.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // ReleaseSafe by default: every assertion zroar carries stays on, and
    // a safety-checked panic is a finding, not noise.
    const optimize = b.option(
        std.builtin.OptimizeMode,
        "optimize",
        "Optimization mode (default ReleaseSafe)",
    ) orelse .ReleaseSafe;
    const zroar_dir = b.option([]const u8, "zroar", "Path to a zroar checkout") orelse {
        const fail = b.addFail("pass -Dzroar=<path to a zroar checkout>");
        b.getInstallStep().dependOn(&fail.step);
        return;
    };
    const zroar_root = if (std.fs.path.isAbsolute(zroar_dir))
        zroar_dir
    else
        b.pathResolve(&.{ b.build_root.path orelse ".", zroar_dir });
    const zroar = b.createModule(.{
        .root_source_file = .{ .cwd_relative = b.pathJoin(&.{ zroar_root, "src", "zroar.zig" }) },
        .target = target,
        .optimize = optimize,
    });

    inline for (.{ "difftest", "repro" }) |name| {
        const exe = b.addExecutable(.{
            .name = "zroar-" ++ name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(name ++ ".zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        exe.root_module.addImport("zroar", zroar);
        b.installArtifact(exe);
        const run = b.addRunArtifact(exe);
        if (b.args) |args| run.addArgs(args);
        b.step(name, "Run zroar-" ++ name).dependOn(&run.step);
    }
}
