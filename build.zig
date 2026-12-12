const std = @import("std");
const builtin = @import("builtin");

// Fingerprint Engine Build System
//
// O(1) build: every top-level step is declared up front in a
// tuple and implemented by a small helper function. Everything — tests, wasm,
// benchmarks, the browser npm package, docs, automation scripts — builds
// through Zig.
//
// Module graph (dependencies flow downward, no cycles):
//   model           - runtime data model (src/model/), depends on nothing
//   core            - deterministic algorithms (src/core/), depends on model
//   serialization   - codecs (src/serialization/), depends on model+core
//   engine          - deterministic process dispatch (src/engine/), depends on model+core+serialization
//   io              - async transport primitives (src/io/), depends on nothing
//   adapter         - transport implementations (src/adapter/), depends on io
//   worker          - worker app + CLI (src/cmd/worker.zig), depends on engine+adapter+core+serialization (it emits the ADR-013 envelope)
//   ingress         - ingress app + CLI (src/cmd/ingress.zig), depends on adapter only (never engine)
//   cmd             - combined fingerprint binary (src/cmd/main.zig), depends on worker+ingress
//   wasm            - WebAssembly infra artifact (src/wasm.zig), depends on core+model
//   browser_package - build-time npm package generator (src/build/), depends on model
//   test_utils      - test helpers (tests/utils/), depends on model
//   bench_module    - benchmarks (src/bench/), depends on core+model+serialization
//
// Steps:
//   zig build test                  - run all unit tests (plus integration/e2e)
//   zig build test-integration      - run integration and e2e tests
//   zig build test-integration-build - build the integration test binary
//   zig build wasm                  - build the WebAssembly module
//   zig build worker                - build the standalone worker executable
//   zig build ingress               - build the standalone ingress executable
//   zig build fingerprint           - build the combined worker+ingress binary
//   zig build docker:worker         - build the worker Docker image
//   zig build docker:ingress        - build the ingress Docker image
//   zig build bench                 - run performance benchmarks
//   zig build clients:browser       - build the browser npm package (dist/)
//   zig build docs                  - build docs (static site under website/)
//   zig build scripts -- <cmd>      - free-form automation scripts

const zig_version = std.SemanticVersion{
    .major = 0,
    .minor = 14,
    .patch = 1,
};

/// The product version, parsed from build.zig.zon at comptime — the single
/// source of truth (ADR-011). Injected into the worker, ingress, adapter,
/// wasm, and scripts modules as the `version` build-options module
/// (TigerBeetle pattern, BUG-002) so the CLI, AMQP properties, and image
/// tags can never drift from the release; CI reads the same value from
/// build.zig.zon.
const package_version = blk: {
    const zon = @embedFile("build.zig.zon");
    const marker = ".version = \"";
    const start = std.mem.indexOf(u8, zon, marker) orelse
        @compileError("build.zig.zon is missing .version");
    const rest = zon[start + marker.len ..];
    const end = std.mem.indexOfScalar(u8, rest, '"') orelse
        @compileError("build.zig.zon .version is not quoted");
    break :blk std.SemanticVersion.parse(rest[0..end]) catch
        @compileError("build.zig.zon .version is not a valid semantic version");
};

/// Canonical semver string, derived from `package_version` and injected
/// as `@import("version").version`. Prerelease/build suffixes are kept so
/// release candidates report as such (e.g. `1.0.0-rc.1`, never bare `1.0.0`).
const version_string = blk: {
    if (package_version.pre) |pre| {
        break :blk std.fmt.comptimePrint("{d}.{d}.{d}-{s}", .{
            package_version.major,
            package_version.minor,
            package_version.patch,
            pre,
        });
    }
    if (package_version.build) |build_meta| {
        break :blk std.fmt.comptimePrint("{d}.{d}.{d}+{s}", .{
            package_version.major,
            package_version.minor,
            package_version.patch,
            build_meta,
        });
    }
    break :blk std.fmt.comptimePrint("{d}.{d}.{d}", .{
        package_version.major,
        package_version.minor,
        package_version.patch,
    });
};

comptime {
    const zig_version_equal =
        zig_version.major == builtin.zig_version.major and
        zig_version.minor == builtin.zig_version.minor and
        zig_version.patch == builtin.zig_version.patch;
    if (!zig_version_equal) {
        @compileError(std.fmt.comptimePrint(
            "unsupported zig version: expected {}, found {}",
            .{ zig_version, builtin.zig_version },
        ));
    }
}

pub fn build(b: *std.Build) !void {
    // A compile error stack trace of 10 is arbitrary in size but helps with debugging.
    b.reference_trace = 10;

    // Top-level steps you can invoke on the command line.
    const build_steps = .{
        .@"test" = b.step("test", "Run all tests"),
        .test_integration = b.step("test-integration", "Run integration and e2e tests"),
        .test_integration_build = b.step("test-integration-build", "Build integration tests"),
        .wasm = b.step("wasm", "Build the browser WebAssembly module"),
        .worker = b.step("worker", "Build the standalone worker executable"),
        .ingress = b.step("ingress", "Build the standalone ingress executable"),
        .fingerprint = b.step("fingerprint", "Build the combined fingerprint binary (worker + ingress subcommands)"),
        .bench = b.step("bench", "Run performance benchmarks"),
        .clients_browser = b.step("clients:browser", "Build the browser SDK npm package"),
        .docs = b.step("docs", "Build docs"),
        .scripts = b.step("scripts", "Free form automation scripts"),
        .scripts_build = b.step("scripts:build", "Build automation scripts"),
        .docker_worker = b.step("docker:worker", "Build the worker Docker image (requires docker)"),
        .docker_ingress = b.step("docker:ingress", "Build the ingress Docker image (requires docker)"),
    };

    const mode = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseSafe });
    const target = b.standardTargetOptions(.{});
    const wasm_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .freestanding,
    });

    // Darwin has no `std.posix.system` without libc (kqueue, EVFILT, EV, ...),
    // and the io layer's darwin backend needs that API surface. Roots that
    // transitively import `io` link libc on Darwin targets only (Zig bundles
    // the macOS SDK, so cross-compilation works from any host); Linux and
    // Windows stay libc-free.
    const link_libc_on_darwin = switch (target.result.os.tag) {
        .macos, .ios, .tvos, .watchos, .visionos => true,
        else => false,
    };

    // Version single source of truth (ADR-011/BUG-002): `package_version`
    // above is injected as `@import("version").version` into every module
    // that advertises a version (worker CLI, AMQP properties, wasm sdk
    // metadata, scripts image tag) — the TigerBeetle pattern. A drift from
    // build.zig.zon is impossible; the BUG-002 regression tests compare the
    // injected value against CLI output.
    const version_options = b.addOptions();
    version_options.addOption([]const u8, "version", version_string);
    const version_module = version_options.createModule();

    // Shutdown: the shared graceful-shutdown flag and signal handlers (H-2)
    // used by both the worker and the ingress — the combined `fingerprint`
    // binary installs one handler that drains both apps (ADR-011). Depends
    // on nothing.
    const shutdown = b.createModule(.{
        .root_source_file = b.path("src/cmd/shutdown.zig"),
        .target = target,
        .optimize = mode,
    });

    // Log: leaf application logger (specs/architecture/logging.md, F-2/S3).
    // Imports std only, so every executable module (worker, ingress, cmd,
    // scripts) can use it without creating cycles. Executables route their
    // `std_options.logFn` through it (the TigerBeetle pattern); core
    // algorithms never log.
    const log_module = b.createModule(.{
        .root_source_file = b.path("src/log.zig"),
        .target = target,
        .optimize = mode,
    });

    // Model: runtime data model (feature definitions, registry, fingerprint
    // value types). Depends on nothing.
    const model = b.createModule(.{
        .root_source_file = b.path("src/model/root.zig"),
        .target = target,
        .optimize = mode,
    });

    // Core: deterministic algorithms (normalization, hashing, validation,
    // similarity, entropy, risk). Depends on Model.
    const core = b.createModule(.{
        .root_source_file = b.path("src/core/root.zig"),
        .target = target,
        .optimize = mode,
        .imports = &.{
            .{ .name = "model", .module = model },
        },
    });

    // Serialization: binary and JSON codecs for the model, plus the
    // outbound collection-event envelope (which needs `core.risk` flag tags).
    // Depends on Model + Core.
    const serialization = b.createModule(.{
        .root_source_file = b.path("src/serialization/root.zig"),
        .target = target,
        .optimize = mode,
        .imports = &.{
            .{ .name = "model", .module = model },
            .{ .name = "core", .module = core },
        },
    });

    // Engine: deterministic request/response dispatch (operation, status,
    // request, response, process, per-op handlers). Depends on Core, Model,
    // and Serialization; imports no io/adapter/transport code.
    const engine = b.createModule(.{
        .root_source_file = b.path("src/engine/root.zig"),
        .target = target,
        .optimize = mode,
        .imports = &.{
            .{ .name = "model", .module = model },
            .{ .name = "core", .module = core },
            .{ .name = "serialization", .module = serialization },
        },
    });

    // IO: async transport primitives (message, ring buffer, channel,
    // completion, executor, frame, reader, writer, dispatcher). Depends on
    // nothing.
    const io = b.createModule(.{
        .root_source_file = b.path("src/io/root.zig"),
        .target = target,
        .optimize = mode,
    });

    // Obs: observability surfaces (ADR-014) — the comptime-declared metrics
    // registry and the scrape/probe listener. Leaf module: depends on io for
    // sockets only, never on engine/adapter/cmd, so both executables can
    // import it without inverting the layering (ADR-002).
    const obs = b.createModule(.{
        .root_source_file = b.path("src/obs/root.zig"),
        .target = target,
        .optimize = mode,
        .imports = &.{
            .{ .name = "io", .module = io },
        },
    });

    // Stdx: leaf utilities shared across subsystems (copy helpers, bitsets,
    // test PRNG, casing). Depends on nothing.
    const stdx = b.createModule(.{
        .root_source_file = b.path("src/stdx.zig"),
        .target = target,
        .optimize = mode,
    });

    // Adapter: transport implementations (loopback, tcp, amqp, framing
    // helpers). Depends on IO and Stdx only — never on engine or
    // serialization, so the engine stays transport-agnostic.
    const adapter = b.createModule(.{
        .root_source_file = b.path("src/adapter/root.zig"),
        .target = target,
        .optimize = mode,
        .imports = &.{
            .{ .name = "io", .module = io },
            .{ .name = "stdx", .module = stdx },
            .{ .name = "version", .module = version_module },
        },
    });

    // Worker app: the deterministic worker CLI (D9, D16, ADR-011). Depends
    // on Engine and Adapter; contains no business logic. Root of the
    // standalone `worker` binary and of the unit-test import `worker`.
    const worker = b.createModule(.{
        .root_source_file = b.path("src/cmd/worker/worker.zig"),
        .target = target,
        .optimize = mode,
        .link_libc = link_libc_on_darwin,
        .imports = &.{
            .{ .name = "engine", .module = engine },
            .{ .name = "adapter", .module = adapter },
            .{ .name = "io", .module = io },
            // The worker builds the ADR-013 collection envelope itself: it
            // needs the deterministic encoder (serialization) and the entropy
            // and risk ops it reports (core). The engine still owns every
            // fingerprint computation; nothing is added to the engine API.
            .{ .name = "core", .module = core },
            .{ .name = "serialization", .module = serialization },
            .{ .name = "version", .module = version_module },
            .{ .name = "shutdown", .module = shutdown },
            .{ .name = "log", .module = log_module },
            .{ .name = "obs", .module = obs },
        },
    });

    // Ingress app: the HTTP ingress CLI (F-1/M5, S4, ADR-011). Depends on
    // Adapter and IO only — `engine` is intentionally absent from this
    // module's import map, so the "no engine code in the ingress" rule
    // (design §7, D16) is structurally enforced.
    const ingress = b.createModule(.{
        .root_source_file = b.path("src/cmd/ingress/ingress.zig"),
        .target = target,
        .optimize = mode,
        .link_libc = link_libc_on_darwin,
        .imports = &.{
            .{ .name = "adapter", .module = adapter },
            .{ .name = "io", .module = io },
            .{ .name = "version", .module = version_module },
            .{ .name = "shutdown", .module = shutdown },
            .{ .name = "log", .module = log_module },
            .{ .name = "obs", .module = obs },
        },
    });

    // Combined CLI: the single `fingerprint` binary (ADR-011), dispatching
    // worker|ingress subcommands plus top-level version/help. Depends on the
    // same modules as the apps; the apps are imported as files.
    const cmd = b.createModule(.{
        .root_source_file = b.path("src/cmd/main.zig"),
        .target = target,
        .optimize = mode,
        .link_libc = link_libc_on_darwin,
        .imports = &.{
            .{ .name = "engine", .module = engine },
            .{ .name = "adapter", .module = adapter },
            .{ .name = "io", .module = io },
            // Same as the worker module: the combined binary imports
            // worker.zig directly, so it resolves the envelope's imports too.
            .{ .name = "core", .module = core },
            .{ .name = "serialization", .module = serialization },
            .{ .name = "version", .module = version_module },
            .{ .name = "shutdown", .module = shutdown },
            .{ .name = "log", .module = log_module },
            .{ .name = "obs", .module = obs },
        },
    });

    // Wasm: WebAssembly module compiled for the browser (ReleaseSmall so the
    // inlined base64 payload inside the npm package stays small; ReleaseSafe
    // wasm is ~8x larger). Tests run the same logic natively, so debugging
    // doesn't depend on the wasm mode. Depends on Core and Model.
    const wasm = b.createModule(.{
        .root_source_file = b.path("src/wasm.zig"),
        .target = wasm_target,
        .optimize = .ReleaseSmall,
        .imports = &.{
            .{ .name = "core", .module = core },
            .{ .name = "model", .module = model },
            .{ .name = "version", .module = version_module },
        },
    });

    // Browser package generator: emits generated/tables.ts + generated/config.ts
    // (FeatureID/FeatureType, version, ingress URL) that the hand-written TS
    // SDK imports. Depends on Model only.
    const browser_package = b.createModule(.{
        .root_source_file = b.path("src/build/browser_package.zig"),
        .target = target,
        .optimize = mode,
        .imports = &.{
            .{ .name = "model", .module = model },
        },
    });

    // Dist surface guard: scans the generated browser dist/ for forbidden
    // surface (wasm, base64 blobs, hash/compute exports). Depends on nothing.
    const dist_surface = b.createModule(.{
        .root_source_file = b.path("src/build/dist_surface.zig"),
        .target = target,
        .optimize = mode,
    });

    // Test utilities: assertions, generators, and mocks.
    const test_utils = b.createModule(.{
        .root_source_file = b.path("tests/utils/root.zig"),
        .target = target,
        .optimize = mode,
        .imports = &.{
            .{ .name = "model", .module = model },
        },
    });

    // Single test binary. tests/root.zig auto-discovers
    // and imports every test file under tests/.
    const test_core_module = b.createModule(.{
        .root_source_file = b.path("tests/root.zig"),
        .target = target,
        .optimize = mode,
        .link_libc = link_libc_on_darwin,
        .imports = &.{
            .{ .name = "model", .module = model },
            .{ .name = "core", .module = core },
            .{ .name = "serialization", .module = serialization },
            .{ .name = "engine", .module = engine },
            .{ .name = "io", .module = io },
            .{ .name = "stdx", .module = stdx },
            .{ .name = "adapter", .module = adapter },
            .{ .name = "worker", .module = worker },
            .{ .name = "ingress", .module = ingress },
            .{ .name = "test_utils", .module = test_utils },
            .{ .name = "browser_package", .module = browser_package },
            .{ .name = "dist_surface", .module = dist_surface },
            .{ .name = "version", .module = version_module },
            .{ .name = "log", .module = log_module },
            .{ .name = "obs", .module = obs },
        },
    });

    // Benchmark executable with core, model, and serialization as deps.
    const bench_module = b.createModule(.{
        .root_source_file = b.path("src/bench/main.zig"),
        .target = target,
        .optimize = mode,
        .imports = &.{
            .{ .name = "core", .module = core },
            .{ .name = "model", .module = model },
            .{ .name = "serialization", .module = serialization },
        },
    });

    // zig build test
    build_test(b, build_steps.@"test", .{ .test_core_module = test_core_module });

    // zig build wasm (installs the infra artifact; the SDK no longer inlines it)
    _ = build_wasm(b, .{
        .wasm_step = build_steps.wasm,
        .install_step = b.getInstallStep(),
    }, .{ .wasm_module = wasm });

    // zig build worker / ingress / fingerprint — individual + combined
    // binaries (ADR-011); the default install ships all three.
    const worker_exe = build_executable(b, .{
        .step = build_steps.worker,
        .install_step = b.getInstallStep(),
    }, .{ .name = "worker", .module = worker });
    const ingress_exe = build_executable(b, .{
        .step = build_steps.ingress,
        .install_step = b.getInstallStep(),
    }, .{ .name = "ingress", .module = ingress });
    const fingerprint_exe = build_executable(b, .{
        .step = build_steps.fingerprint,
        .install_step = b.getInstallStep(),
    }, .{ .name = "fingerprint", .module = cmd });

    // zig build bench
    const bench = build_bench(b, build_steps.bench, .{ .bench_module = bench_module });

    // zig build clients:browser
    // Ingress URL resolution: --ingress-url option, then the
    // FINGERPRINT_INGRESS_URL env var, then the built-in dev default. The
    // resolved value is baked into the generated SDK config (DESIGN §9.4.1).
    const ingress_url = b.option(
        []const u8,
        "ingress-url",
        "Default ingress URL baked into the browser SDK (overrides FINGERPRINT_INGRESS_URL)",
    ) orelse (std.process.getEnvVarOwned(b.allocator, "FINGERPRINT_INGRESS_URL") catch
        "http://127.0.0.1:8080");
    build_browser_client(b, build_steps.clients_browser, .{
        .browser_package_module = browser_package,
        .dist_surface_module = dist_surface,
        .ingress_url = ingress_url,
    });

    // zig build scripts, zig build scripts:build
    const scripts_exe = build_scripts(b, .{
        .scripts = build_steps.scripts,
        .scripts_build = build_steps.scripts_build,
    }, .{
        .target = target,
        .model = model,
        .serialization = serialization,
        .engine = engine,
        .io = io,
        .adapter = adapter,
        .stdx = stdx,
        .version = version_module,
        .log = log_module,
    });

    // zig build docker:worker, zig build docker:ingress
    build_docker_worker(b, build_steps.docker_worker);
    build_docker_ingress(b, build_steps.docker_ingress);

    // zig build test-integration, zig build test-integration-build
    build_test_integration(b, .{
        .test_integration = build_steps.test_integration,
        .test_integration_build = build_steps.test_integration_build,
    }, .{
        .target = target,
        .mode = mode,
        .bench_exe = bench.getEmittedBin(),
        .scripts_exe = scripts_exe.getEmittedBin(),
        .worker_exe = worker_exe.getEmittedBin(),
        .ingress_exe = ingress_exe.getEmittedBin(),
        .fingerprint_exe = fingerprint_exe.getEmittedBin(),
    });
    if (b.args == null) {
        // `zig build test -- <filter>` runs only matching unit tests; the
        // integration suite is reserved for the unfiltered run.
        build_steps.@"test".dependOn(build_steps.test_integration);
    }

    // zig build docs
    build_docs(b, build_steps.docs);
}

fn build_test(b: *std.Build, step: *std.Build.Step, options: struct {
    test_core_module: *std.Build.Module,
}) void {
    // Single test binary rooted at tests/root.zig, which
    // discovers and imports every test file under tests/ and verifies its own
    // import list (SNAP_UPDATE=1 regenerates it). `zig build test -- <filter>`
    // runs only the tests matching the filter.
    const tests = b.addTest(.{
        .name = "test-unit",
        .root_module = options.test_core_module,
        .filters = b.args orelse &.{},
    });
    const run = b.addRunArtifact(tests);
    // The registry walks tests/ relative to the repository root.
    run.setCwd(b.path("."));
    if (b.args != null) {
        // Don't cache test results if running a specific test.
        run.has_side_effects = true;
    }
    step.dependOn(&run.step);
}

fn build_wasm(b: *std.Build, steps: struct {
    wasm_step: *std.Build.Step,
    install_step: *std.Build.Step,
}, options: struct {
    wasm_module: *std.Build.Module,
}) *std.Build.Step.Compile {
    // This executable has no entry point because it is loaded as a library
    // by JavaScript rather than executed as a standalone program.
    const wasm = b.addExecutable(.{
        .name = "fingerprint",
        .root_module = options.wasm_module,
    });
    wasm.entry = .disabled;
    wasm.rdynamic = true;

    // addInstallArtifact (returns *Step.InstallArtifact) instead of
    // installArtifact (returns void) so custom steps can depend on the
    // install step rather than just the compile step. Without this,
    // `zig build wasm` compiles the binary but never copies it to zig-out/.
    const wasm_install = b.addInstallArtifact(wasm, .{});
    steps.install_step.dependOn(&wasm_install.step);
    steps.wasm_step.dependOn(&wasm_install.step);
    return wasm;
}

/// Installs an executable and wires it to `zig build <name>` plus the
/// default install step. Shared by the worker/ingress/fingerprint binaries
/// (ADR-011).
fn build_executable(b: *std.Build, steps: struct {
    step: *std.Build.Step,
    install_step: *std.Build.Step,
}, options: struct {
    name: []const u8,
    module: *std.Build.Module,
}) *std.Build.Step.Compile {
    const exe = b.addExecutable(.{
        .name = options.name,
        .root_module = options.module,
    });
    const exe_install = b.addInstallArtifact(exe, .{});
    steps.install_step.dependOn(&exe_install.step);
    steps.step.dependOn(&exe_install.step);
    return exe;
}

/// `zig build docker:worker` — builds the worker container image with the
/// system docker (deploy/Dockerfile.worker). The image tag tracks
/// build.zig.zon. Requires a docker daemon; the step only fails when run.
fn build_docker_worker(b: *std.Build, step: *std.Build.Step) void {
    const tag = std.fmt.comptimePrint("fingerprint-worker:{s}", .{version_string});
    const docker = b.addSystemCommand(&.{ "docker", "build" });
    docker.addArg("-f");
    docker.addArg("deploy/Dockerfile.worker");
    docker.addArg("-t");
    docker.addArg(tag);
    docker.addArg(".");
    step.dependOn(&docker.step);
}

/// `zig build docker:ingress` — builds the ingress container image with the
/// system docker (deploy/Dockerfile.ingress). The image tag tracks
/// build.zig.zon (package_version), mirroring build_docker_worker.
fn build_docker_ingress(b: *std.Build, step: *std.Build.Step) void {
    const tag = std.fmt.comptimePrint("fingerprint-ingress:{s}", .{version_string});
    const docker = b.addSystemCommand(&.{ "docker", "build" });
    docker.addArg("-f");
    docker.addArg("deploy/Dockerfile.ingress");
    docker.addArg("-t");
    docker.addArg(tag);
    docker.addArg(".");
    step.dependOn(&docker.step);
}

fn build_bench(b: *std.Build, step: *std.Build.Step, options: struct {
    bench_module: *std.Build.Module,
}) *std.Build.Step.Compile {
    const bench = b.addExecutable(.{
        .name = "fingerprint-bench",
        .root_module = options.bench_module,
    });
    const run = b.addRunArtifact(bench);
    step.dependOn(&run.step);
    return bench;
}

fn build_browser_client(b: *std.Build, step: *std.Build.Step, options: struct {
    browser_package_module: *std.Build.Module,
    dist_surface_module: *std.Build.Module,
    ingress_url: []const u8,
}) void {
    // 1. Generator: writes generated/tables.ts + generated/config.ts from the
    //    model enums, package.json version, and the resolved ingress URL.
    //    Side-effecting: runs on every invocation.
    const generator = b.addExecutable(.{
        .name = "browser_package",
        .root_module = options.browser_package_module,
    });
    const run = b.addRunArtifact(generator);
    run.addFileArg(b.path("src/clients/browser/package.json"));
    run.addArg(options.ingress_url);
    run.addDirectoryArg(b.path("src/clients/browser"));

    // 2. tsc: compiles the hand-written TS SDK into dist/. This is the
    //    documented Node exception (D13/D14) — everything else builds via
    //    Zig. Side-effecting so dist/ is refreshed on every invocation.
    //    The dist tree is wiped first so stale artifacts from older builds
    //    (e.g. the pre-rework UMD/ESM bundles) can never leak into dist/.
    const clean_dist = b.addRemoveDirTree(b.path("src/clients/browser/dist"));
    const tsc = b.addSystemCommand(&.{ "tsc", "-p", "src/clients/browser/tsconfig.json" });
    tsc.has_side_effects = true;
    tsc.step.dependOn(&clean_dist.step);
    tsc.step.dependOn(&run.step);

    // 3. Surface guard: rejects wasm/base64/hash/compute leaks in dist/
    //    (DESIGN §9.4.6) — the canonical digest stays server-side.
    const surface = b.addExecutable(.{
        .name = "dist_surface",
        .root_module = options.dist_surface_module,
    });
    const surface_run = b.addRunArtifact(surface);
    surface_run.addDirectoryArg(b.path("src/clients/browser/dist"));
    surface_run.step.dependOn(&tsc.step);

    step.dependOn(&surface_run.step);
}

fn build_scripts(b: *std.Build, steps: struct {
    scripts: *std.Build.Step,
    scripts_build: *std.Build.Step,
}, options: struct {
    target: std.Build.ResolvedTarget,
    model: *std.Build.Module,
    serialization: *std.Build.Module,
    engine: *std.Build.Module,
    io: *std.Build.Module,
    adapter: *std.Build.Module,
    stdx: *std.Build.Module,
    version: *std.Build.Module,
    log: *std.Build.Module,
}) *std.Build.Step.Compile {
    // Darwin needs libc for std.posix.system (see build()); scripts transitively
    // import io through the adapter.
    const link_libc = switch (options.target.result.os.tag) {
        .macos, .ios, .tvos, .watchos, .visionos => true,
        else => false,
    };
    const scripts_exe = b.addExecutable(.{
        .name = "scripts",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/scripts.zig"),
            .target = options.target,
            .optimize = .Debug,
            .link_libc = link_libc,
            .imports = &.{
                .{ .name = "model", .module = options.model },
                .{ .name = "serialization", .module = options.serialization },
                .{ .name = "engine", .module = options.engine },
                .{ .name = "io", .module = options.io },
                .{ .name = "adapter", .module = options.adapter },
                .{ .name = "stdx", .module = options.stdx },
                .{ .name = "version", .module = options.version },
                .{ .name = "log", .module = options.log },
            },
        }),
    });
    steps.scripts_build.dependOn(
        &b.addInstallArtifact(scripts_exe, .{}).step,
    );

    const scripts_run = b.addRunArtifact(scripts_exe);
    scripts_run.setEnvironmentVariable("ZIG_EXE", b.graph.zig_exe);
    // Fixture paths in scripts are repository-root-relative.
    scripts_run.setCwd(b.path("."));
    if (b.args) |args| scripts_run.addArgs(args);
    steps.scripts.dependOn(&scripts_run.step);
    return scripts_exe;
}

fn build_test_integration(b: *std.Build, steps: struct {
    test_integration: *std.Build.Step,
    test_integration_build: *std.Build.Step,
}, options: struct {
    target: std.Build.ResolvedTarget,
    mode: std.builtin.OptimizeMode,
    bench_exe: std.Build.LazyPath,
    scripts_exe: std.Build.LazyPath,
    worker_exe: std.Build.LazyPath,
    ingress_exe: std.Build.LazyPath,
    fingerprint_exe: std.Build.LazyPath,
}) void {
    // Integration tests: the test binary contains no engine
    // code and only interacts with the engine through pre-built executables,
    // whose paths are injected as build options. addOptionPath tracks the
    // executables as dependencies, so they are built before the test binary.
    const integration_tests_options = b.addOptions();
    integration_tests_options.addOptionPath("bench_exe", options.bench_exe);
    integration_tests_options.addOptionPath("scripts_exe", options.scripts_exe);
    integration_tests_options.addOptionPath("worker_exe", options.worker_exe);
    integration_tests_options.addOptionPath("ingress_exe", options.ingress_exe);
    integration_tests_options.addOptionPath("fingerprint_exe", options.fingerprint_exe);
    const integration_tests = b.addTest(.{
        .name = "test-integration",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/integration_tests.zig"),
            .target = options.target,
            .optimize = options.mode,
        }),
        .filters = b.args orelse &.{},
    });
    integration_tests.root_module.addOptions("test_options", integration_tests_options);
    steps.test_integration_build.dependOn(&b.addInstallArtifact(integration_tests, .{}).step);

    const run_integration_tests = b.addRunArtifact(integration_tests);
    // Fixture files (tests/fixtures/) are read relative to the repository
    // root, matching the unit test runner's cwd.
    run_integration_tests.setCwd(b.path("."));
    if (b.args != null) {
        // Don't cache test results if running a specific test.
        run_integration_tests.has_side_effects = true;
    }
    steps.test_integration.dependOn(&run_integration_tests.step);
}

fn build_docs(b: *std.Build, step: *std.Build.Step) void {
    // The docs website is a static Astro site under website/. Building it
    // requires Node.js/npm. This step runs `npm install` (idempotent) and
    // `npm run build`, then installs the generated static output into
    // zig-out/docs.
    const npm_exe = "npm";

    const npm_install = b.addSystemCommand(&.{ npm_exe, "install" });
    npm_install.setCwd(b.path("./website/"));
    npm_install.has_side_effects = true;
    step.dependOn(&npm_install.step);

    const npm_build = b.addSystemCommand(&.{ npm_exe, "run", "build" });
    npm_build.setCwd(b.path("./website/"));
    step.dependOn(&npm_build.step);

    const install = b.addInstallDirectory(.{
        .source_dir = b.path("./website/dist"),
        .install_dir = .prefix,
        .install_subdir = "docs",
    });
    step.dependOn(&install.step);
}
