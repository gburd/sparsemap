//! Build script for the C<->Zig interop package.
//!
//! This package exists so the sparsemap library package (one directory up)
//! stays free of dependencies and of C.  It compiles the C library from the
//! repository root (../../sm.c) as an oracle and provides:
//!
//!   zig build test      everything below, with a 3-second soak.
//!   zig build wire      wire compatibility in both directions and both
//!                       byte orders, plus hostile streams; Debug and
//!                       ReleaseSafe.
//!   zig build examples  build and run ../examples/*.zig.
//!   zig build c-bugs    tests pinning known C library bugs; they fail
//!                       until the C library is fixed.
//!   zig build diff      the differential soak, e.g.
//!                       `zig build diff -- --seed 7 --seconds 600`.
//!   zig build wire-corpus
//!                       install the Zig writer/reader of the
//!                       cross-language wire corpus check
//!                       (scripts/wire_corpus.sh); Zig only, no C.

const std = @import("std");

/// Flags for the C library, matching the C project's own build.
const c_flags: []const []const u8 = &.{ "-O2", "-std=c11", "-D_GNU_SOURCE" };

/// The examples, built and run by `zig build test` so they never rot.
const examples: []const []const u8 = &.{ "quickstart", "posting_list" };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // The soak defaults to ReleaseSafe: fast, with every safety check on.
    const optimize = b.option(std.builtin.OptimizeMode, "optimize", "Optimize mode of the soak (default ReleaseSafe)") orelse .ReleaseSafe;

    const test_step = b.step("test", "Wire tests, examples and a short soak");
    const wire_step = b.step("wire", "C<->Zig wire compatibility tests (Debug and ReleaseSafe)");
    const examples_step = b.step("examples", "Build and run the examples in ../examples");
    test_step.dependOn(wire_step);
    test_step.dependOn(examples_step);

    for ([_]std.builtin.OptimizeMode{ .Debug, .ReleaseSafe }) |mode| {
        const wire = b.addTest(.{
            .name = b.fmt("wire-{s}", .{@tagName(mode)}),
            .root_module = harnessModule(b, target, mode, "src/wire_test.zig"),
        });
        wire_step.dependOn(&b.addRunArtifact(wire).step);
    }

    // Bugs in the C library itself; red until C fixes them, so not part
    // of `test`.
    const c_bugs = b.addTest(.{
        .name = "c-bugs",
        .root_module = harnessModule(b, target, .Debug, "src/c_bugs_test.zig"),
    });
    b.step("c-bugs", "Tests that pin known C library bugs (fail until C is fixed)")
        .dependOn(&b.addRunArtifact(c_bugs).step);

    for (examples) |name| {
        const exe = b.addExecutable(.{
            .name = name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt("../examples/{s}.zig", .{name})),
                .target = target,
                .optimize = .Debug,
                .imports = &.{.{ .name = "sparsemap", .module = libModule(b, target, .Debug) }},
            }),
        });
        const run = b.addRunArtifact(exe);
        run.expectExitCode(0);
        examples_step.dependOn(&run.step);
    }

    const diff_exe = b.addExecutable(.{
        .name = "sparsemap-diff",
        .root_module = harnessModule(b, target, optimize, "src/diff.zig"),
    });
    b.installArtifact(diff_exe);

    const smoke = b.addRunArtifact(diff_exe);
    smoke.addArgs(&.{ "--seed", "1", "--seconds", "3" });
    smoke.expectExitCode(0);
    test_step.dependOn(&smoke.step);

    const diff = b.addRunArtifact(diff_exe);
    if (b.args) |args| diff.addArgs(args);
    diff.has_side_effects = true;
    const diff_step = b.step("diff", "Differential soak: zig build diff -- --seed N --seconds S");
    diff_step.dependOn(&diff.step);

    const corpus_exe = b.addExecutable(.{
        .name = "wire-corpus",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/wire_corpus.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "sparsemap", .module = libModule(b, target, optimize) }},
        }),
    });
    b.step("wire-corpus", "Install the Zig tool of scripts/wire_corpus.sh")
        .dependOn(&b.addInstallArtifact(corpus_exe, .{}).step);
}

/// The sparsemap module from the library package, built for `mode`.
fn libModule(b: *std.Build, target: std.Build.ResolvedTarget, mode: std.builtin.OptimizeMode) *std.Build.Module {
    const dep = b.dependency("sparsemap", .{ .target = target, .optimize = mode });
    return dep.module("sparsemap");
}

/// A module rooted at `root` that can import "sparsemap" (the Zig port)
/// and "sm_c" (the translated sm.h), with sm.c and src/shim.c compiled
/// in.  The files
/// under src/ import each other by name.
fn harnessModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    mode: std.builtin.OptimizeMode,
    root: []const u8,
) *std.Build.Module {
    const sm_h = b.addTranslateC(.{
        .root_source_file = b.path("../../sm.h"),
        .target = target,
        .optimize = mode,
    });
    const m = b.createModule(.{
        .root_source_file = b.path(root),
        .target = target,
        .optimize = mode,
        .link_libc = true,
        .imports = &.{
            .{ .name = "sparsemap", .module = libModule(b, target, mode) },
            .{ .name = "sm_c", .module = sm_h.createModule() },
        },
    });
    m.addCSourceFile(.{ .file = b.path("../../sm.c"), .flags = c_flags });
    m.addCSourceFile(.{ .file = b.path("src/shim.c"), .flags = c_flags });
    m.addIncludePath(b.path("../.."));
    return m;
}
