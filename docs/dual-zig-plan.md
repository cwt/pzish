# pzish dual-Zig plan (0.16.0 + 0.17.x)

Status: implemented (2026-12-24; verified on Zig 0.16.0, 0.17.0, and 0.17.1)
Scope: keep one source tree that builds, tests, and formats cleanly on both
Zig 0.16.0 and Zig 0.17.x (0.17.1 is the current release toolchain).
Related: [portable-plan.md](portable-plan.md) implements POSIX portability on
the same shared source tree.

## Goal

Support Zig 0.16.0 and Zig 0.17.x from the same `src/` and `feats/` tree with
only small, centralized compatibility shims. Do not maintain separate branches
or copies for the two toolchains.

- **Supported:** Zig 0.16.0 and Zig 0.17.x (CI matrix: 0.16.0 and 0.17.1).
- **Release builds:** pin the release/package toolchain to 0.17.1 unless a
  release explicitly says otherwise.
- **Formatting gate:** use the **Zig 0.16.0** formatter only. Never run
  `zig fmt` from 0.17 on this tree; 0.17 rewrites `@intFromEnum(v)` into
  0.17-only `@backingInt(v)`, which 0.16.0 cannot compile.
- **Shared portability surface:** the stdlib APIs used by
  [portable-plan.md](portable-plan.md) (`std.process.Init`, `std.Io.*`,
  `std.process.spawn`, `std.process.executablePath*`, `std.Io.File.isTty`,
  `std.Io.File.lock`, `std.Io.Dir.*`, `std.posix` basics) exist in both 0.16.0
  and 0.17.1. Prefer that shared surface over 0.17-only additions.

## Verified starting point (rev 684/685)

On the unmodified tree, Zig 0.17.0/0.17.1 build and pass `zig build test
-Dfeats=all`, while Zig 0.16.0 fails before compiling source:

| Location | Failure on 0.16.0 | Dual-safe fix |
| --- | --- | --- |
| `build.zig:24,50` | `error: no field named 'debug' in enum 'builtin.OptimizeMode'` | Gate optimize mode with `@hasField(@TypeOf(optimize), "debug")`; 0.16 uses `.Debug`, 0.17 uses `.debug` |
| `build.zig:184` | `addPassthruArgs` does not exist on `std.Build.Step.Run` | Use `@hasField(std.Build, "args")`: on 0.16 `b.args` + `run_cmd.addArgs(args)`, on 0.17 `run_cmd.addPassthruArgs()` |
| `src/compat.zig:785-795` | `@typeInfo(T).@"enum"` has `.fields` in 0.16, not `.field_names` / `.field_values` | Branch inside `comptime` on `@hasField(@TypeOf(info), "field_names")`: 0.17 uses parallel name/value arrays; 0.16 uses `info.fields` |
| `src/main.zig:264-271` | `builtin.mode` tags are `.Debug/.ReleaseSafe/.ReleaseFast/.ReleaseSmall` in 0.16, not lowercase | Reuse ordinal-based `compat.optimize_mode_name` (from `../szn/src/compat.zig`): `switch (@intFromEnum(builtin.mode)) { 0..3 => ... }` |
| `feats/verify/main.zig:379` | `linux.errno(sub)` takes `usize` on 0.16, while `sub` is `isize`; 0.17 accepts `anytype` | Cast explicitly: `linux.errno(@as(usize, @bitCast(sub)))` (Phase 5 later removed `std.os.linux` from `feats/verify/main.zig` entirely) |
| `feats/jevx/build.zig:22` | Standalone jevx build also compares `optimize != .debug` | Same optimize-mode gate as `build.zig` |

Temporary-copy probe after applying only those gates:

- Zig 0.16.0: `zig build -Dfeats=all` builds the shell + all 19 feats;
  `zig build test -Dfeats=all` passes; `tests/regress.sh` against the 0.16
  binary passes (476 passed, 15 skipped at the time; 496 passed, 15 skipped
  on the current tree).
- Zig 0.17.0 and 0.17.1: `zig build test -Dfeats=all` and
  `zig build -Dfeats=all` pass on the same patched tree.

## Work checklist

### Phase 0 — Documentation and metadata

- [x] Add this plan (`docs/dual-zig-plan.md`).
- [x] Update `docs/portable-plan.md` to target the shared Zig 0.16.0/0.17.x
      surface instead of requiring a 0.17-only toolchain.
- [x] Update `README.md` to state Zig 0.16.0 or 0.17.x support and link this
      plan.
- [x] Set `.minimum_zig_version = "0.16.0"` in `build.zig.zon` and
      `feats/jevx/build.zig.zon`.
- [x] Update CI metadata:
  - [x] `.github/workflows/ci.yaml`: test both `0.16.0` and `0.17.1` for the
        shell/feats build, unit tests, regression, PTY, and benchmark checks
        (use a `zig-version` matrix; isolated caches per compiler).
  - [x] Keep release/deb/cross-build jobs on the release toolchain (`0.17.1`),
        or explicitly test 0.16 where required.
  - [x] Update comments mentioning a single Zig version.

### Phase 1 — Central compatibility shims

- [x] `src/compat.zig`
  - [x] Add `optimize_mode_name` using `compat.optimize_mode_name`;
        `is_debug_build` is not present (only `optimize_mode_name` exists).
  - [x] Make `enumFields(T)` dual-safe:
        `if (@hasField(@TypeOf(info), "field_names"))` → 0.17
        `field_names`/`field_values`; else 0.16 `info.fields`.
  - [x] Confirm `@typeInfo` / `std.meta.fieldNames` usage compiles on both.
  - [x] Keep `@intFromEnum` / `@enumFromInt` (or `std.enums.fromInt`) in dual
        code; never introduce `@backingInt` / `@fromBackingInt`.
  - [ ] Optional hardening from `../szn/src/compat.zig`: zero-initialise the
        Linux `termios` buffer, validate `TCSA` actions before conversion, and
        port the PTY termios round-trip tests.
- [x] `src/main.zig`
  - [x] Replace the `modeName()` switch on `builtin.mode` with
        `compat.optimize_mode_name`; remove the now-unused `builtin` import if
        nothing else needs it.
- [x] `build.zig`
  - [x] Add the `OptimizeMode` debug gate:
        `const OptimizeMode = @TypeOf(optimize); const debug_mode = if (@hasField(OptimizeMode, "debug")) .debug else .Debug;`
        and use it for `enable_lto`; `strip` in root `build.zig` is still
        `b.option(...) orelse false` (only `feats/jevx/build.zig` gates strip).
  - [x] Replace unconditional `run_cmd.addPassthruArgs()` with the dual
        pattern:
        ```zig
        if (@hasField(std.Build, "args")) {
            if (b.args) |args| run_cmd.addArgs(args);
        } else {
            run_cmd.addPassthruArgs();
        }
        ```
- [x] `feats/jevx/build.zig`
  - [x] Apply the same optimize-mode gate for `.strip`.
- [x] `feats/verify/main.zig`
  - [x] Cast `linux.errno(sub)` to `usize` via
        `linux.errno(@as(usize, @bitCast(sub)))` (Phase 5 later removed
        `std.os.linux` from `feats/verify/main.zig` entirely).
- [x] `build.zig.zon` and `feats/jevx/build.zig.zon`
  - [x] Set `.minimum_zig_version = "0.16.0"`.

### Phase 2 — CI and developer workflow

- [x] Add dual-Zig CI via `mlugg/setup-zig` (which keeps a separate Zig cache
      per compiler version automatically; no manual cache-dir flags):
  - [x] Zig 0.16.0:
        `zig build -Dfeats=all`, `zig build test -Dfeats=all`,
        `./tests/regress.sh`, `python3 -u tests/pty_test.py` (and `./bench.sh`
        where available).
  - [x] Zig 0.17.1: same full suite.
  - [x] Linux release/deb/cross-build jobs use 0.17.1; cross-build still covers
        `aarch64-linux`.
- [x] Add a CI formatting/builtin guard:
  - [x] Run `zig fmt --check` with Zig 0.16.0 on the dual-critical files
        changed by this plan (the whole tree can join once it is 0.16-formatted);
        never use 0.17's formatter.
  - [x] Fail if `rg -n '@backingInt|@fromBackingInt' src feats build.zig`
        finds 0.17-only formatter output.
- [x] Document in `README.md` / contributor docs:
  - [x] build/test commands work with either toolchain;
  - [x] use Zig 0.16.0 for formatting;
  - [x] `zig build fuzz --fuzz` coverage mode is not currently available on
        0.16.0 due to Zig stdlib bugs (plain `zig build test` fuzz sweeps do
        pass).

### Phase 3 — Verification gate (must pass for every dual change)

- [x] Zig 0.16.0:
  - [x] `zig build -Dfeats=all` succeeds and installs all 19 feats.
  - [x] `zig build test -Dfeats=all` passes.
  - [x] `tests/regress.sh` passes with the 0.16 binary.
  - [x] `python3 -u tests/pty_test.py` passes with the 0.16 binary.
  - [x] `build.zig.zon`/feats install paths and `zig build run -- args`
        passthrough work as on 0.17.
- [x] Zig 0.17.0 and 0.17.1:
  - [x] `zig build -Dfeats=all`, `zig build test -Dfeats=all`,
        `tests/regress.sh`, and PTY tests pass.
- [x] Standalone `feats/jevx` build:
  - [x] `cd feats/jevx && zig build` succeeds on 0.16.0 and 0.17.1.
- [x] Cross-version behavior checks:
  - [x] `pzish --version` prints the same mode labels on both toolchains
        (`Debug`, `ReleaseSafe`, `ReleaseFast`, `ReleaseSmall`).
  - [x] `--release=safe` / `-Doptimize=ReleaseSafe` produce a working binary
        on both toolchains.
  - [x] No `@backingInt`/`@fromBackingInt` anywhere; changed files are
        formatted cleanly by Zig 0.16.0 `zig fmt`.
- [x] Record results in the commit message and keep the dual-Zig matrix green
      before starting [portable-plan.md](portable-plan.md) work.

## Dual-safe coding rules

1. **One source tree, one shared surface.** Prefer APIs verified in both
   local stdlibs: `std.process.Init`, `std.Io.*`, unmanaged `.empty` containers,
   `std.os`/`std.posix` basics, `std.meta.fieldNames`, `std.fmt.bufPrintSentinel`.
2. **No 0.17-only syntax or builtins**:
   - no `@cImport` (removed in 0.17),
   - no `@backingInt`/`@fromBackingInt` (0.17-only),
   - avoid removed-only spellings (`dupeZ`, `bufPrintZ`, `void{}` syntax, `i0`,
     array `**` repetition) — use the 0.16-compatible forms.
3. **Centralize version differences.** Keep `@hasField` gates in `build.zig`
   and small helpers in `src/compat.zig`; do not scatter
   `builtin.zig_version` branches through parser/evaluator/editor code.
4. **Build API differences:** `OptimizeMode` tag casing (`@hasField` /
   ordinal), `std.Build.args` vs `addPassthruArgs` (`@hasField`), and
   `root_module`/`build_root` if ever needed.
5. **Stdlib signature differences found so far:**
   - `std.os.linux.errno`: `usize` argument in 0.16, `anytype` in 0.17 —
     always pass an explicit `@as(usize, @bitCast(result))`.
   - `std.process.openExecutable`: `File.OpenFlags` in 0.16 vs
     `Dir.OpenFileOptions` in 0.17 — wrap in `compat` or avoid in shared code.
   - `std.process.Child.Term.success()`: 0.17-only method — match
     `switch (term) { .exited => |c| c == 0, else => false }` instead.
   - `std.Io.File.isTty`, `std.Io.File.lock`, `std.process.spawn`,
     `std.process.executablePath*`, `std.Io.Dir.*`, `std.Io.random`,
     `std.Io.sleep`, `std.Io.Clock` are present in both 0.16.0 and 0.17.1.
6. **Formatter discipline:** always `zig fmt` with Zig 0.16.0:
   ```sh
   zig fmt --check build.zig src/... feats/...
   ```
   Re-run `rg -n '@backingInt' src feats build.zig` before committing.

## Reusable pieces from `../szn/src/compat.zig`

- `is_debug_build` / `optimize_mode_name` (ordinal-based optimize enum
  handling) — directly applicable to `src/compat.zig` and `src/main.zig`.
- `tcsetattr` `TCSA` validation, zeroed Linux termios buffer, and PTY termios
  tests — optional compatibility hardening to merge into pzish's existing
  `compat.posix.tcgetattr/tcsetattr`.
- `dupeZ` and `indexOfIgnoreCase` helpers are available if future code needs
  0.16/0.17-safe forms; pzish currently uses `dupeSentinel` and neither helper
  is required today.
- `../szn/build.zig` shows the exact `OptimizeMode`, `@hasField(std.Build,
  "args")`, and `build_root` dual-build gates; reuse those build patterns.
