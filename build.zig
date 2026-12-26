const std = @import("std");
/// airlock's build, for its test seam.
const airlock_build = @import("airlock");

/// What a project that depends on chronicle builds: the `chronicle` module,
/// on aegis, warp, strand and airlock. The tests, examples and gate are `dev`'s.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    //=====================================================================
    // The module. Pure Zig, three dependencies, nothing to configure: the
    // package's only knobs are the `Options` a caller passes to `open`, so
    // there is no build option to forward and no way for a consumer's build
    // graph to disagree with this one. strand reads and writes a record's
    // line, airlock makes files durable, warp owns checksums and aegis owns
    // the kinds of number; this package keeps the lines.
    //=====================================================================

    const aegis = b.dependency("aegis", .{ .target = target, .optimize = optimize }).module("aegis");
    const warp = b.dependency("warp", .{ .target = target, .optimize = optimize }).module("warp");
    const strand = b.dependency("strand", .{ .target = target, .optimize = optimize }).module("strand");
    const airlock_dependency = b.dependency("airlock", .{ .target = target, .optimize = optimize });
    const airlock = airlock_dependency.module("airlock");
    _ = b.addModule("chronicle", .{
        .root_source_file = b.path("src/chronicle.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "aegis", .module = aegis },
            .{ .name = "warp", .module = warp },
            .{ .name = "strand", .module = strand },
            .{ .name = "airlock", .module = airlock },
        },
    });
}

/// chronicle's development: its tests, examples and benchmarks, under
/// preflight's gate. Run through bay.
pub fn dev(b: *std.Build, tools: type) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const preflight = tools.preflight;
    const package = b.dependency("chronicle", .{ .target = target, .optimize = optimize });
    const p = package.builder;
    const module = package.module("chronicle");
    const aegis_dependency = p.dependency("aegis", .{ .target = target, .optimize = optimize });
    const aegis = aegis_dependency.module("aegis");
    const warp = p.dependency("warp", .{ .target = target, .optimize = optimize }).module("warp");
    const strand = p.dependency("strand", .{ .target = target, .optimize = optimize }).module("strand");
    const airlock_dependency = p.dependency("airlock", .{ .target = target, .optimize = optimize });
    const airlock = airlock_dependency.module("airlock");

    //=====================================================================
    // Tests.
    //=====================================================================

    // A second process is the only honest way to prove that a second writer
    // is refused, so the suite spawns one. The helper is built here and named
    // to the suite by its run.
    const lock_helper = b.addExecutable(.{
        .name = "chronicle-lock-helper",
        .root_module = b.createModule(.{
            .root_source_file = p.path("src/testing/lock_helper.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "chronicle", .module = module }},
        }),
    });

    const test_filter = b.option([]const u8, "test-filter", "Run tests whose names contain this text");
    const tests = b.addTest(.{
        .filters = if (test_filter) |filter| &.{filter} else &.{},
        .name = "chronicle-tests",
        .root_module = b.createModule(.{
            .root_source_file = p.path("src/tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "aegis", .module = aegis },
                .{ .name = "warp", .module = warp },
                .{ .name = "strand", .module = strand },
                .{ .name = "airlock", .module = airlock },
            },
        }),
    });
    // shakedown, and airlock's seam built on it.
    const shakedown = b.dependency("shakedown", .{ .target = target, .optimize = optimize }).module("shakedown");
    tests.root_module.addImport("shakedown", shakedown);
    tests.root_module.addImport("airlock.testing", airlock_build.testing(airlock_dependency, shakedown));
    // The evented `Io` the runtime leg runs the journal on beside Threaded.
    tests.root_module.addImport("reactor", b.dependency("reactor", .{ .target = target, .optimize = optimize }).module("reactor"));
    const run_tests = b.addRunArtifact(tests);
    // The run's, not an option: an option would have the tests' compile wait for the helper's, and bake in a path that a run on another machine does not have.
    run_tests.addPrefixedFileArg("--preflight-env=CHRONICLE_LOCK_HELPER=", lock_helper.getEmittedBin());

    const test_step = b.step("test", "Run chronicle tests");
    test_step.dependOn(&run_tests.step);

    // Compiling without running: the step a cross-compilation check uses, and
    // the one an editor can keep warm. It covers the tests too, which the
    // default install step does not.
    const check_step = b.step("check", "Compile everything without running it");
    check_step.dependOn(&tests.step);
    check_step.dependOn(&lock_helper.step);

    //=====================================================================
    // Examples
    //
    // Built AND run, against the module a consumer gets. An example that is
    // only compiled proves the names still resolve; running it is what
    // proves the package still works. examples/usage.zig is also where
    // README.md's Usage block comes from -- see bay docs -- usage -- so a
    // snippet a reader copies cannot drift from code CI executes.
    //=====================================================================

    const examples_step = b.step("examples", "Build and run the examples");
    for (example_sources) |source| {
        const example = b.addExecutable(.{
            .name = std.Io.Dir.path.stem(source),
            .root_module = b.createModule(.{
                .root_source_file = p.path(source),
                .target = target,
                .optimize = optimize,
                // A migration parses an older event out of its bytes with
                // strand, which a program that keeps events depends on too.
                .imports = &.{ .{ .name = "chronicle", .module = module }, .{ .name = "strand", .module = strand } },
            }),
        });
        b.installArtifact(example);
        check_step.dependOn(&example.step);
        // Each runs in a temporary directory of its own, which is under the
        // caches: a suite compiled apart replays its runs where nothing it
        // installed is carried.
        const run = b.addRunArtifact(example);
        run.setCwd(b.tmpPath());
        examples_step.dependOn(&run.step);
    }
    if (test_filter == null) test_step.dependOn(examples_step);

    //=====================================================================
    // CI wiring
    //=====================================================================

    // A project that depends on chronicle by path, with the packages its
    // manifest depends on and nothing else to fetch: the build a consumer gets.
    preflight.addConsumerCheck(b, p, .{
        .package = "chronicle",
        .program = p.path("ci/consumer.zig"),
    });
    // `bay bench` times each program in bench/ in ReleaseFast, one
    // after another, each running every workload it has; `bay test`
    // runs each once with `--smoke`.
    preflight.addCi(b, p, .{
        .tests = test_step,
        // The release tier fuzzes the properties and runs the suite under
        // ThreadSanitizer. A journal is one mutex between an appender and
        // the tasks that wait on `waitPast` or fold live through a sink, and
        // a clean reopen inspects the segments concurrently: whether those
        // are free of races is a claim a race detector checks and a reader
        // cannot (`bay hardened-tsan` on Linux).
        .hardened = .{ .fuzz_step = "test", .tsan_step = "test" },
        .bench = .{
            .programs = &.{
                .{ .name = "chronicle-bench", .source = "bench/chronicle_bench.zig" },
                .{ .name = "work-bench", .source = "bench/work_bench.zig" },
                .{ .name = "cover-bench", .source = "bench/cover_bench.zig" },
            },
            .imports = tools.preflight.Bench.importsFrom(benchImports),
            .target = target,
            .optimize = optimize,
        },
    });
}

/// chronicle, strand and airlock again, in the mode a benchmark builds in:
/// an imported module keeps its own mode, so a ReleaseFast benchmark over
/// the Debug module would time the Debug module. And shakedown.
fn benchImports(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) []const std.Build.Module.Import {
    const package = b.dependency("chronicle", .{ .target = target, .optimize = optimize });
    const p = package.builder;
    const strand = p.dependency("strand", .{ .target = target, .optimize = optimize }).module("strand");
    const airlock = p.dependency("airlock", .{ .target = target, .optimize = optimize }).module("airlock");
    const aegis = p.dependency("aegis", .{ .target = target, .optimize = optimize }).module("aegis");
    return b.allocator.dupe(std.Build.Module.Import, &.{
        .{ .name = "chronicle", .module = package.module("chronicle") },
        .{ .name = "aegis", .module = aegis },
        .{ .name = "strand", .module = strand },
        .{ .name = "airlock", .module = airlock },
    }) catch @panic("OOM");
}

/// Every example, listed rather than globbed: a build graph that scans a
/// directory is not reproducible from the manifest alone.
const example_sources = [_][]const u8{
    "examples/quickstart.zig",
    "examples/usage.zig",
    "examples/migrate.zig",
};

// Build-only tooling belongs to a root invocation, never a consumer's dependency graph.
