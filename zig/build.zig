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
}
