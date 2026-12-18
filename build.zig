const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const mod = b.addModule("zrpc", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    mod.addImport("mvzr", b.createModule(.{
        .root_source_file = b.path("vendor/mvzr/mvzr.zig"),
        .target = target,
        .optimize = optimize,
    }));

    const mod_tests = b.addTest(.{
        .root_module = mod,
    });

    const run_mod_tests = b.addRunArtifact(mod_tests);

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_mod_tests.step);

    // Never installed or run, so Zig checks them with -fno-emit-bin.
    const mod_tests_check = b.addTest(.{
        .root_module = mod,
    });

    const check = b.step("check", "Check if zrpc and the examples compile");
    check.dependOn(&mod_tests_check.step);

    addExamples(b, mod, target, optimize, check);
}

/// Adds `zig build example-<name>` for every `examples/<name>.zig`, each
/// importing the library as `zrpc`, and adds each example to `check`.
fn addExamples(
    b: *std.Build,
    zrpc: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    check: *std.Build.Step,
) void {
    // Reconfigure when an example is added, removed or renamed.
    b.dependOnDirectoryContents(b.path("examples"));

    const io = b.graph.io;
    var examples_dir = b.root.openDir(io, "examples", .{ .iterate = true }) catch |err|
        std.debug.panic("unable to open examples/: {t}", .{err});
    defer examples_dir.close(io);

    var entries = examples_dir.iterate();
    while (entries.next(io) catch |err| std.debug.panic("unable to list examples/: {t}", .{err})) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".zig")) continue;
        const name = b.dupe(entry.name[0 .. entry.name.len - ".zig".len]);

        const example_module = b.createModule(.{
            .root_source_file = b.path(b.fmt("examples/{s}", .{entry.name})),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zrpc", .module = zrpc }},
        });

        const example = b.addExecutable(.{ .name = name, .root_module = example_module });
        const run_example = b.addRunArtifact(example);
        run_example.addPassthruArgs();
        b.step(b.fmt("example-{s}", .{name}), b.fmt("Run examples/{s}", .{entry.name}))
            .dependOn(&run_example.step);

        const example_check = b.addExecutable(.{ .name = name, .root_module = example_module });
        check.dependOn(&example_check.step);
    }
}
