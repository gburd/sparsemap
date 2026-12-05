const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    _ = b.addModule("sparsemap", .{
        .root_source_file = b.path("src/sparsemap.zig"),
        .target = target,
        .optimize = optimize,
    });
    const test_step = b.step("test", "Run the unit tests in Debug, ReleaseSafe and ReleaseFast");
    for ([_]std.builtin.OptimizeMode{ .Debug, .ReleaseSafe, .ReleaseFast }) |mode| {
        const t = b.addTest(.{
            .name = b.fmt("test-{s}", .{@tagName(mode)}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/sparsemap.zig"),
                .target = target,
                .optimize = mode,
            }),
        });
        test_step.dependOn(&b.addRunArtifact(t).step);
    }

    // A development timing driver over one gen.py dataset; always built
    // ReleaseFast unless -Doptimize says otherwise.
    const bench_opt: std.builtin.OptimizeMode = if (optimize == .Debug) .ReleaseFast else optimize;
    const bench_mod = b.createModule(.{
        .root_source_file = b.path("src/bench.zig"),
        .target = target,
        .optimize = bench_opt,
    });
    bench_mod.addImport("sparsemap", b.createModule(.{
        .root_source_file = b.path("src/sparsemap.zig"),
        .target = target,
        .optimize = bench_opt,
    }));
    const bench_exe = b.addExecutable(.{ .name = "bench", .root_module = bench_mod });
    b.installArtifact(bench_exe);
    const bench_run = b.addRunArtifact(bench_exe);
    if (b.args) |args| bench_run.addArgs(args);
    const bench_step = b.step("bench", "Time the main operations on a gen.py dataset (zig build bench -- <name>.pos.bin)");
    bench_step.dependOn(&bench_run.step);
}
