//! Build for the sparsemap comparison harness (bench/compare).
//!
//! One driver binary links every implementation under test so that each row
//! runs the same inputs and the same query stream through all of them:
//!
//!   - C sparsemap from ../../sm.c, compiled twice under different
//!     SPARSEMAP_PREFIX values so both copies coexist in one binary: once
//!     for the host CPU at -O3 (`smn_`), once for the baseline CPU of the
//!     target architecture at -O2 (`smp_`, the "portable" build);
//!   - zroar, by path to a checkout (`-Dzroar=<dir>`);
//!   - the Zig sparsemap port, by path to its root source file
//!     (`-Dzigsm=<file>`), when it exists;
//!   - CRoaring roaring64, by path to a checkout (`-Dcroaring=<dir>`), when
//!     given.
//!
//! Every optional implementation that is not given is replaced by a stub
//! module whose `available` is false, and the driver skips it.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // Timings from a Debug build measure safety checks, so the driver
    // defaults to ReleaseFast.  An explicit -Doptimize still wins.
    const optimize = b.option(
        std.builtin.OptimizeMode,
        "optimize",
        "Optimization mode (default ReleaseFast)",
    ) orelse .ReleaseFast;

    const sm_dir = b.option(
        []const u8,
        "sm-src",
        "Directory holding the C library's sm.c and sm.h (default ../..)",
    ) orelse "../..";
    const zroar_dir = b.option(
        []const u8,
        "zroar",
        "Path to a zroar checkout (its src/zroar.zig is imported)",
    );
    const zigsm_root = b.option(
        []const u8,
        "zigsm",
        "Path to the Zig sparsemap root source file, or none (default ../../zig/src/sparsemap.zig if present)",
    );
    const croaring_dir = b.option(
        []const u8,
        "croaring",
        "Path to a CRoaring checkout (optional reference implementation)",
    );

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    // The C library, twice.  A static library per variant lets the portable
    // copy carry its own (baseline) CPU model while the rest of the binary
    // targets the host.
    const sm_abs = absolute(b, sm_dir);
    const native_lib = addCSparsemap(b, .{
        .name = "smnative",
        .sm_dir = sm_abs,
        .target = target,
        .optimize = optimize,
        .prefix = "smn_",
        .opt_flag = "-O3",
    });
    const portable_target = b.resolveTargetQuery(.{
        .cpu_arch = target.result.cpu.arch,
        .os_tag = target.result.os.tag,
        .abi = target.result.abi,
        .cpu_model = .baseline,
    });
    const portable_lib = addCSparsemap(b, .{
        .name = "smportable",
        .sm_dir = sm_abs,
        .target = portable_target,
        .optimize = optimize,
        .prefix = "smp_",
        .opt_flag = "-O2",
    });
    exe_mod.linkLibrary(native_lib);
    exe_mod.linkLibrary(portable_lib);

    exe_mod.addImport("zroar", optionalModule(b, target, optimize, "zroar", if (zroar_dir) |d|
        b.pathJoin(&.{ absolute(b, d), "src", "zroar.zig" })
    else
        null));

    exe_mod.addImport("zigsm", optionalModule(
        b,
        target,
        optimize,
        "zigsm",
        resolveZigsm(b, zigsm_root),
    ));

    addCroaring(b, exe_mod, target, optimize, croaring_dir);

    const exe = b.addExecutable(.{ .name = "smcompare", .root_module = exe_mod });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    if (b.args) |args| run.addArgs(args);
    b.step("run", "Run the comparison driver (arguments after --)").dependOn(&run.step);

    const tests = b.addTest(.{ .root_module = exe_mod });
    b.step("test", "Run the driver's own unit tests").dependOn(&b.addRunArtifact(tests).step);
}

/// `path` made absolute against the build root, so paths outside it can be
/// named (`b.path` refuses to leave the build root).
fn absolute(b: *std.Build, path: []const u8) []const u8 {
    if (std.fs.path.isAbsolute(path)) return path;
    return b.pathResolve(&.{ b.build_root.path orelse ".", path });
}

const CLibOptions = struct {
    name: []const u8,
    sm_dir: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    prefix: []const u8,
    opt_flag: []const u8,
};

/// A static library holding one copy of sm.c with every public symbol
/// renamed by SPARSEMAP_PREFIX.
fn addCSparsemap(b: *std.Build, o: CLibOptions) *std.Build.Step.Compile {
    const mod = b.createModule(.{
        .target = o.target,
        .optimize = o.optimize,
        .link_libc = true,
    });
    mod.addIncludePath(.{ .cwd_relative = o.sm_dir });
    mod.addCSourceFile(.{
        .file = .{ .cwd_relative = b.pathJoin(&.{ o.sm_dir, "sm.c" }) },
        .flags = &.{
            o.opt_flag,
            "-D_GNU_SOURCE",
            "-DNDEBUG",
            b.fmt("-DSPARSEMAP_PREFIX={s}", .{o.prefix}),
        },
    });
    return b.addLibrary(.{ .name = o.name, .root_module = mod });
}

/// The module at `root`, or src/stub_<name>.zig (whose `available` is
/// false) when the path is null or names no file.
fn optionalModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    comptime name: []const u8,
    root: ?[]const u8,
) *std.Build.Module {
    const stub = b.path("src/stub_" ++ name ++ ".zig");
    const path: std.Build.LazyPath = if (root) |r| blk: {
        if (!exists(b, r)) {
            std.log.warn("{s} not found; that implementation is skipped", .{r});
            break :blk stub;
        }
        break :blk .{ .cwd_relative = r };
    } else stub;
    return b.createModule(.{
        .root_source_file = path,
        .target = target,
        .optimize = optimize,
    });
}

/// The Zig port's root file: the explicit option (`none` leaves the port
/// out), or the in-tree default when that file exists (it will once the
/// port lands on this branch's lineage).
fn resolveZigsm(b: *std.Build, opt: ?[]const u8) ?[]const u8 {
    if (opt) |p| {
        if (std.mem.eql(u8, p, "none")) return null;
        return absolute(b, p);
    }
    const default = absolute(b, "../../zig/src/sparsemap.zig");
    return if (exists(b, default)) default else null;
}

fn exists(b: *std.Build, path: []const u8) bool {
    const io = b.graph.io;
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// Compiles CRoaring into the driver when a checkout is given; otherwise
/// imports the stub as `croaring`.
fn addCroaring(
    b: *std.Build,
    mod: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    dir: ?[]const u8,
) void {
    const root = if (dir) |d| absolute(b, d) else {
        mod.addImport("croaring", optionalModule(b, target, optimize, "croaring", null));
        return;
    };
    const wrapper = b.createModule(.{
        .root_source_file = b.path("src/roaring64.zig"),
        .target = target,
        .optimize = optimize,
    });
    mod.addImport("croaring", wrapper);
    mod.addIncludePath(.{ .cwd_relative = b.pathJoin(&.{ root, "include" }) });
    // The amalgamation-free way: every .c under src/, as zroar's own bench
    // compiles it.
    const src = b.pathJoin(&.{ root, "src" });
    mod.addCSourceFiles(.{
        .root = .{ .cwd_relative = src },
        .files = listCSources(b, src) catch |err|
            std.debug.panic("no CRoaring sources under {s}: {s}", .{ src, @errorName(err) }),
        .flags = &.{"-O3"},
    });
}

fn listCSources(b: *std.Build, dir: []const u8) ![]const []const u8 {
    const io = b.graph.io;
    var d = try std.Io.Dir.openDirAbsolute(io, dir, .{ .iterate = true });
    defer d.close(io);
    var files: std.ArrayListUnmanaged([]const u8) = .empty;
    var walker = try d.walk(b.allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.basename, ".c")) continue;
        try files.append(b.allocator, b.dupe(entry.path));
    }
    if (files.items.len == 0) return error.NoCSources;
    std.mem.sort([]const u8, files.items, {}, lessThanPath);
    return files.items;
}

fn lessThanPath(_: void, a: []const u8, c: []const u8) bool {
    return std.mem.lessThan(u8, a, c);
}
