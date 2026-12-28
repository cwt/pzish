const std = @import("std");

// High-performance build configuration for pzish shell
// Optimized for maximum throughput and minimal latency
pub fn build(b: *std.Build) void {
    // Target options with performance-focused defaults
    const target = b.standardTargetOptions(.{});

    // No preferred_optimize_mode: setting it makes standardOptimizeOption
    // *ignore* `--release=<mode>`, so `zig build --release=safe` would silently
    // produce a ReleaseFast binary. Safety matters more than speed here:
    // ReleaseFast removes the bounds, overflow and alignment checks that turn a
    // memory bug into a clean abort instead of undefined behaviour — in a shell
    // an agent drives, those checks are the difference between a crash and an
    // exploitable primitive.
    //
    // Releases build with `--release=safe`. Measured against bash 5.3 on
    // x86_64-linux across bench.sh (short, startup-dominated commands):
    // static musl release builds (`-Dtarget=x86_64-linux-musl`) are
    // 1.38-4.12x faster than bash (typical ~2.0-2.4x); dynamically-linked
    // native glibc builds (`.link_libc = true`) are 1.03-2.13x faster than
    // bash versus 1.08-2.47x unchecked. That benchmark does not reflect
    // steady-state loops: on Zig 0.17+, ReleaseSafe's default SafeAllocator
    // costs 1.6-2.5x on allocation-heavy loops (`[ ... ]`, function calls,
    // global globs) relative to `--release=fast`. src/main.zig selects
    // smp_allocator for ReleaseSafe on Zig 0.17+ to recover most of that gap
    // while keeping the runtime checks; 0.16 with link_libc already uses
    // c_allocator.
    const optimize = b.standardOptimizeOption(.{});

    // Zig 0.16 spells the optimize tags with capitals (`.Debug`); 0.17 uses
    // lowercase (`.debug`). Resolve the debug value once for both toolchains.
    const OptimizeMode = @TypeOf(optimize);
    const debug_mode: OptimizeMode = if (@hasField(OptimizeMode, "debug")) .debug else .Debug;

    // Build options
    // LTO requires LLD; Zig uses its native Mach-O linker on macOS, so only
    // default LTO on for ELF targets (explicit -Dlto=true still overrides).
    const enable_lto = b.option(bool, "lto", "Enable Link Time Optimization") orelse (optimize != debug_mode and target.result.ofmt == .elf);
    // Strip debug symbols. Off by default so local/dev builds stay debuggable;
    // release artifacts pass -Dstrip=true — release=safe's runtime checks are
    // unaffected (strip removes symbols, not check code), it just drops the
    // debug info end users don't need (~9.9M -> ~1.8M native glibc, ~11M -> ~1.8M static musl).
    const strip_symbols = b.option(bool, "strip", "Strip debug symbols (for release artifacts)") orelse false;

    const exe = b.addExecutable(.{
        .name = "pzish",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip_symbols,
            // Link libc: compat.zig's POSIX layer uses libc (stat, signals,
            // termios outside Linux) so the shell builds on every POSIX
            // target; Linux keeps raw-syscall fast paths.
            .link_libc = true,
        }),
        .use_llvm = true,
    });

    exe.root_module.addAnonymousImport("build.zig.zon", .{
        .root_source_file = b.path("build.zig.zon"),
    });

    if (enable_lto and optimize != debug_mode) {
        exe.lto = .full;
    }

    b.installArtifact(exe);

    // Ship the feat set beside the binary — the lean base, grown with the
    // package manager (Arch = base + pacman, not everything preinstalled). Core
    // is the zero-dep unix utilities plus gf. Tooling is the general-purpose
    // building blocks on top — typed decisions (jevx), MCP calls (mcpc), web
    // search and fetch (web), code checking (verify) — and the agent stack
    // (agent, team, budget, bus, ask) is the orchestration built on those. Both
    // are published to the gf index by `make dist-all` and installed on demand,
    // so the base carries no LLM-agent stack and the nix closure stays small.
    // Feats tied to one domain (pen for Penumbra, aur for Arch) live outside
    // this repo, in rotko-feats, and reach the index through
    // feats/index-extra.jsonl. The resolver searches
    // this system tier plus the writable ~/.zish/feats (where gf installs), so
    // core is present out of the box like curl on $PATH.
    //
    // Which set ships: "core" (default), "tooling" (core + the tooling tier),
    // or "all". ONE list, one owner — this is
    // the only place that decides a feat exists, (all feats compile with link_libc = false) and
    // where it installs.
    //
    // It has to be: the Makefile carried a second copy and the suites a third,
    // and they had drifted three ways — the Makefile shipped `bus` which this
    // list omitted, this list linked libc for eight feats the Makefile said
    // needed none, and the per-suite `zig build-exe` calls compiled a different
    // binary than either installed. So the suites were validating something
    // other than what ships.
    const feat_set = b.option([]const u8, "feats", "feat set to ship: 'core' (default), 'tooling', or 'all'") orelse "core";
    // Where a feat lands relative to --prefix:
    //   system   <prefix>/share/pzish/feats/standard/<name>/  the shell's own
    //            system root — what a package or the nix derivation installs
    //   registry <prefix>/standard/<name>/                   a feat registry
    //            root — so `--prefix ~/.zish/feats -Dfeat-layout=registry` is
    //            the local-dev staging that `make feats` used to do in shell
    const feat_layout = b.option([]const u8, "feat-layout", "feat layout: 'system' (default) or 'registry'") orelse "system";
    const registry_layout = std.mem.eql(u8, feat_layout, "registry");

    const core_feats = [_][]const u8{ "cnt", "pk", "frq", "snf", "jls", "jget", "calc", "rand", "para", "gf" };
    const tooling_feats = core_feats ++ [_][]const u8{ "jevx", "mcpc", "web", "verify" };
    const all_feats = tooling_feats ++ [_][]const u8{ "agent", "team", "budget", "bus", "ask" };
    // -Dfeats takes "core" (default), "tooling", "all", or an explicit
    // comma-separated list ("agent,web") so a packaging step builds exactly
    // what it packs instead of a whole set to throw most of it away. An unknown name fails the build
    // here rather than shipping a set that is quietly missing a member.
    var explicit: std.ArrayListUnmanaged([]const u8) = .empty;
    const feat_names: []const []const u8 = if (std.mem.eql(u8, feat_set, "all"))
        &all_feats
    else if (std.mem.eql(u8, feat_set, "tooling"))
        &tooling_feats
    else if (std.mem.eql(u8, feat_set, "core"))
        &core_feats
    else blk: {
        var it = std.mem.splitScalar(u8, feat_set, ',');
        while (it.next()) |raw| {
            const n = std.mem.trim(u8, raw, " \t");
            if (n.len == 0) continue;
            var known = false;
            for (all_feats) |f| {
                if (std.mem.eql(u8, f, n)) known = true;
            }
            if (!known) std.debug.panic("unknown feat '{s}': -Dfeats takes 'core', 'tooling', 'all', or comma-separated names from all_feats", .{n});
            explicit.append(b.allocator, n) catch @panic("OOM");
        }
        if (explicit.items.len == 0) std.debug.panic("-Dfeats={s} names no feat", .{feat_set});
        break :blk explicit.items;
    };
    // No feat links libc: each uses std.Io/std.process (spawn/search) and
    // reaches the environment through feats/lib/feat.zig's startup environ_map
    // (no /proc). bus_test and agent_test assert this property, so a regression
    // fails loudly instead of quietly re-growing a libc dependency.

    const install_feats = b.step("install-feats", "Install the feat set (-Dfeats, -Dfeat-layout)");
    b.getInstallStep().dependOn(install_feats);

    const test_feats = b.step("test-feats", "Run each feat's own unit tests");

    for (feat_names) |name| {
        const special = if (registry_layout)
            b.fmt("standard/{s}", .{name})
        else
            b.fmt("share/pzish/feats/standard/{s}", .{name});
        const feat_exe = b.addExecutable(.{
            .name = name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt("feats/{s}/main.zig", .{name})),
                .target = target,
                .optimize = optimize,
                .strip = strip_symbols,
                .link_libc = false,
            }),
        });
        const bin_inst = b.addInstallArtifact(feat_exe, .{
            .dest_dir = .{ .override = .{ .custom = b.fmt("{s}/bin", .{special}) } },
        });
        install_feats.dependOn(&bin_inst.step);
        const toml_inst = b.addInstallFileWithDir(
            b.path(b.fmt("feats/{s}/feat.toml", .{name})),
            .{ .custom = special },
            "feat.toml",
        );
        install_feats.dependOn(&toml_inst.step);

        // The feat's unit tests, compiled from the same module with the same
        // link decision — so `zig build test-feats` cannot test a differently
        // built binary than the one that installs.
        const feat_tests = b.addTest(.{
            .name = b.fmt("{s}-test", .{name}),
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt("feats/{s}/main.zig", .{name})),
                .target = target,
                .optimize = optimize,
                .link_libc = false,
            }),
        });
        test_feats.dependOn(&b.addRunArtifact(feat_tests).step);
    }

    const run_step = b.step("run", "Run the app");

    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);

    run_cmd.step.dependOn(b.getInstallStep());

    // Zig 0.16 exposes `b.args`; 0.17 replaced it with addPassthruArgs().
    if (@hasField(std.Build, "args")) {
        if (b.args) |args| run_cmd.addArgs(args);
    } else {
        run_cmd.addPassthruArgs();
    }

    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
    });

    const run_exe_tests = b.addRunArtifact(exe_tests);

    // Fuzz targets over the pure parsing/eval surfaces. Rooted at its own file
    // rather than main.zig so it imports only the pure modules.
    // `zig build fuzz` runs each target once (a smoke test); `zig build fuzz
    // --fuzz` searches continuously.
    const fuzz_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/fuzz.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    const run_fuzz_tests = b.addRunArtifact(fuzz_tests);
    const fuzz_step = b.step("fuzz", "Fuzz lexer/parser/arithmetic/glob (add --fuzz to search)");
    fuzz_step.dependOn(&run_fuzz_tests.step);

    // Shared feat-library primitives (env/isTty/spillTemp/rubric/unlink) live
    // in feats/lib/feat.zig, which is imported by feats rather than being a root
    // test target of its own. Run its tests explicitly so `zig build test`
    // exercises the portable std.Io/std.process paths on every host target.
    const feat_lib_tests = b.addTest(.{
        .name = "feat-lib-test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("feats/lib/feat.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_feat_lib_tests = b.addRunArtifact(feat_lib_tests);

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_exe_tests.step);
    test_step.dependOn(&run_fuzz_tests.step);
    test_step.dependOn(&run_feat_lib_tests.step);
    // The feats' own unit tests live here too: they were two hand-written lines
    // in the Makefile, which is why only two of the original sixteen feats had any (all 19 feats now run here).
    test_step.dependOn(test_feats);
}
