# pzish POSIX portability plan

Status: implemented (core portability + native macOS/BSD/DragonFly CI green, with an optional self-hosted Apple Silicon job; DragonFly uses Zig 0.16.0 via `pkg`; PTY suite in CI remains Linux-only, prebuilt checksummed release binaries and `gf` feat catalog cover every supported POSIX target)
Scope: make the pzish shell core and its feat ecosystem run natively on Linux,
macOS, FreeBSD, OpenBSD, and NetBSD without Linux-specific runtime assumptions.
Baseline inspected: pzish 0.26.4 (rev 684).
Toolchain objective: dual Zig 0.16.0 and 0.17.x support from one source tree
(see [dual-zig-plan.md](dual-zig-plan.md)).

## Goal and non-negotiables

pzish already has a portable parser, evaluator, line editor, history, and job
control core. The remaining Linux dependency is concentrated in a small number
of places, plus a much larger layer in `feats/`. The portability pass must:

- Run the same shell language and bash-compatible semantics on every target;
  bash remains the differential reference where it is available.
- Keep the execution core single-threaded: concurrency is processes (fork/exec),
  never threads in the interpreter.
- Keep `src/foreground.zig` as the single owner of foreground terminal and
  process-group handover; do not open new fork sites outside it.
- Keep containment fail-closed. A sandbox profile that cannot be enforced must
  refuse to run, never silently degrade to unrestricted.
- Keep feats as standalone binaries (`fork + exec + argv + stdio`); no plugin
  ABI. The shell must not grow a dependency on agent/model code.
- Keep the existing compatibility names: `ZISH_*`, `~/.zish/`, `~/.zishrc`
  fallback, `# zish-deps:`, and the `zish-` feat-directive namespace.
- Treat cross-compilation as a compile check only, **not proof of portability**.

## Dual-safe Zig standard-library foundation (0.16.0 + 0.17.x)

pzish supports Zig **0.16.0 and 0.17.x** from one source tree; Zig 0.17.1 is the
current release toolchain. See [dual-zig-plan.md](dual-zig-plan.md) for the
version gates and formatter rules. Prefer standard-library abstractions over
raw OS syscalls, and use the shared 0.16/0.17 stdlib surface so portability
work does not introduce 0.17-only code:

| Need | Use in Zig 0.16.0 / 0.17.x | Replaces |
| --- | --- | --- |
| Process startup data | `std.process.Init`: `init.io`, `init.gpa`, `init.arena`, `init.environ_map`, `init.minimal.args`, `init.minimal.environ` | `/proc/self/environ` in `feats/lib/feat.zig`; direct `std.c.environ` where practical |
| Current executable path | `std.process.executablePath`, `executablePathAlloc`, `executableDirPath`, `executableDirPathAlloc`, `openExecutable` | `/proc/self/exe` `readlink` in `eval.zig`, `completion.zig`, `gf` |
| File open/read/write/stat | `std.Io.Dir` + `std.Io.File`: `openFile`, `openFileAbsolute`, `readFileAllocOptions`, `readStreaming`, `writeStreamingAll`, `close`, `stat`, `statFile`, `sync`, `isTty`, `setPermissions`, `setLength` | raw `linux.open/read/write/close/statx/getdents64/openat` in feats; most hand-rolled wrappers in `compat.posix` |
| Directory and path operations | `std.Io.Dir.createDirPath`, `deleteFileAbsolute`, `renameAbsolute`, `readLinkAbsolute`, `walk`, `setPermissions` | `linux.mkdir/unlink/rename/access`, `std.c.mkdir` |
| File locks | `std.Io.File.lock` / `File.unlock` | `linux.flock` in `budget` and manual locking |
| Clock, timestamps, sleep | `std.Io.Clock`, `Clock.Timestamp.now`, `Timestamp`, `Duration`, `std.Io.sleep` | `linux.clock_gettime`, `linux.nanosleep`, ad-hoc `timespec` |
| Random bytes | `std.Io.random`, `std.Io.randomSecure` | `linux.getrandom` in `compat.randomBytes`, `rand`, `para`, `team` |
| Spawning child processes | `std.process.spawn` (`SpawnOptions`: `.argv`, `.stdin`/`.stdout`/`.stderr`, `.cwd`, `.environ_map`, `.pgid`, `request_resource_usage_statistics`) + `Child.wait` / `Child.kill`, or `std.process.run` | raw `fork`/`pipe2`/`dup2`/`execve`/`waitpid`/`kill` in feats and helper subprocesses |
| Signals, polling, terminal, process groups | `std.posix` (`sigaction`, `kill`, `poll`, `openat`, `read`, `tcgetattr`, `tcsetattr`, `F`, `O`, `FD_CLOEXEC`, `T`, `W`, `POLL`, `SIG`) with `builtin.os.tag` only where a real kernel difference exists | raw `linux.tcgetattr`, hardcoded `F_GETFL`/`F_SETFL`/`O_NONBLOCK`/`F_DUPFD_CLOEXEC`/`TIOCGWINSZ` constants |
| Linux-only containment | `std.os.linux` **only** inside explicitly named Linux backend files, guarded by `builtin.os.tag == .linux` | unguarded `std.os.linux` in shared code |

Dual-Zig constraints on using these APIs:

- **Format with Zig 0.16.0 only.** Never run `zig fmt` from 0.17 on this tree:
  it rewrites `@intFromEnum(v)` to 0.17-only `@backingInt(v)`, which 0.16.0
  cannot compile. Keep `@backingInt`/`@fromBackingInt` out of the source.
- All APIs in the table exist in both 0.16.0 and 0.17.1. Two details to wrap
  rather than call directly in shared code:
  - `std.process.openExecutable` takes `File.OpenFlags` in 0.16 and
    `Dir.OpenFileOptions` in 0.17; add a small `compat` wrapper or avoid it.
  - `std.os.linux.errno` takes `usize` in 0.16 and `anytype` in 0.17; always
    pass an explicit `@as(usize, @bitCast(result))`.
- Keep version branches centralized (`build.zig`, `src/compat.zig`,
  `src/main.zig` optimize-name label) as described in `dual-zig-plan.md`;
  do not scatter `builtin.zig_version` checks through the interpreter.

Important constraints on using these APIs:

- **The shell evaluator keeps fork-snapshot isolation.** `std.process.spawn`
  is for child *programs* (feats, curl, compilers, reporters), not for
  `evaluate()`-state shell subshells or job-control pipelines. Shell job
  control continues through `foreground.zig`/`jobs.zig` with libc/POSIX
  primitives.
- `std.Io.File.Stat` (`kind`, `mtime: std.Io.Timestamp`, etc.) replaces the
  `compat.posix.FileStat` adapter where possible; keep a single platform
  adapter if some legacy fields remain.
- `std.posix` is still the right layer for low-level POSIX operations used by
  the shell (fork/exec for evaluator children, terminal attrs, process groups,
  signals, poll). Use `std.c` only for missing libc symbols such as `mkfifo`,
  `wait4`, `getpwnam`; never hardcode another OS's numeric value.

## Current Linux-specific inventory (starting point)

The inventory below is derived from a full scan of rev 684 and maps directly
to the checks in Phases 1–5. Tick the actionable checks in the phases only after
tests on the target platform pass.

### Core shell

- `src/sandbox.zig` — Landlock raw syscalls (`probe`, `addPathRule`,
  `apply`); no OS guard.
- `src/seccomp.zig` — seccomp-BPF raw syscalls (`deniedSyscalls`,
  `apply`); arch guard only, no OS guard.
- `src/session.zig` — `mknodat` FIFO (`openCtlFifo`), `pidfd_open`
  (`pidfdOpen`), pidfd polling in `Shell.readNextAction`; hardcoded `fcntl`
  numbers in `setCloexec`/`setNonblock`.
- `src/compat.zig` — `F_DUPFD_CLOEXEC = 1030`; Linux `statx`
  branches; FreeBSD/NetBSD compile failure at `statPath` `.dev` cast; raw
  `extern stat/lstat` ABI.
- `src/trace.zig` — duplicate hardcoded `F_DUPFD_CLOEXEC = 1030`.
- `src/dispatch.zig` — hardcoded `F_GETFL`, `F_SETFL`, and
  `O_NONBLOCK = 0x800`.
- `src/Shell.zig` — `TIOCGWINSZ` Linux fallback `0x5413`; poll of
  session pidfds.
- `src/eval.zig` `systemFeatDir()` and `src/completion.zig`
  `featSystemDir()` — `/proc/self/exe` guarded to return null off Linux.
- already-good pattern: `src/jobs.zig` computes `TIOCSPGRP` per
  target and uses libc `waitpid`; `src/editor.zig` uses
  `compat.posix.T.IOCGWINSZ`; `src/foreground.zig` uses POSIX `/dev/tty` and
  `compat.posix`.

### Feats

- `feats/lib/feat.zig` — `env()` reads `/proc/self/environ`;
  `isTty()` uses `std.os.linux.tcgetattr`; `spillTemp`/`unlink`/`ensureDir` use
  `std.os.linux` (`getpid`, `unlink`, `mkdir`).
- raw `std.os.linux` users: `agent`, `ask`, `budget`, `gf`, `jevx`,
  `mcpc`, `para`, `rand`, `team`, `verify`, `web`.
- `feats/bus` has no direct syscalls but depends on `feat.env`
  (`/proc/self/environ`).
- `build.zig` skips `gf` only on non-Linux; Nix, flake, CI, release
  and `.deb`/PKGBUILD are Linux-only.

## Step-by-step work plan

### Phase 0 — Baseline, toolchain, and guardrails

- [x] Keep the dual-Zig toolchain consistent across metadata, docs, and CI:
  - [x] `build.zig.zon` and `feats/jevx/build.zig.zon` keep
        `.minimum_zig_version = "0.16.0"`.
  - [x] `.github/workflows/ci.yaml` tests both Zig `0.16.0` and `0.17.1`
        (see `dual-zig-plan.md`); release/deb/cross-build jobs pin `0.17.1`.
  - [x] README states Zig 0.16.0 or 0.17.x support; release binaries are built
        with 0.17.1.
  - [x] Dual-build gates/shim helpers from `docs/dual-zig-plan.md` are in place
        (optimize-mode gate, `compat.enumFields`/`optimize_mode_name`,
        `build.zig` `b.args`/`addPassthruArgs` gate).
  - [x] Format checks use Zig 0.16.0 only; CI rejects `@backingInt`.
- [x] Keep Linux reference jobs running the full current suite on both Zig
  0.16.0 and 0.17.1 (`zig build test`, `make test`, `tests/regress.sh`,
  `tests/pty_test.py`).
- [x] Add a source gate (`scripts/check-linux-apis.sh`) that reports
  `std.os.linux` or hardcoded Linux numeric syscall/ioctl constants outside
  the allow-listed platform/backend files; warn-only by default for local use,
  and CI runs it with `--fail` (or `PORTABILITY_GATE_FAIL=1`) after Phase 1.
- [x] Record the support matrix in `README.md`: Linux supported; macOS,
  FreeBSD, OpenBSD, NetBSD target milestones. Do not mark a target supported
  until runtime CI is green.

### Phase 1 — Stop silent wrong-syscall execution (safety critical)

Do this before advertising any non-Linux support. Raw `std.os.linux` wrappers
compile on every target and execute Linux syscalls on the host kernel; a green
cross-build is not portability.

- [x] **Landlock `src/sandbox.zig`**
  - [x] Add `builtin.os.tag == .linux` containment: `probe()`/`available()`
        return unsupported/false off Linux; `apply()` returns
        `error.Unsupported` (fail-closed) before touching any raw syscall.
  - [x] Keep raw Landlock/syscall code isolated behind the Linux guard (or a
        Linux-only file) and add a test that a restrictive `--profile` on a
        non-Linux target exits non-zero with a clear message rather than
        running Linux syscalls.
  - [x] Design native backends separately (Phase 8).
- [x] **Seccomp `src/seccomp.zig`**
  - [x] Guard on both OS and supported architecture before building/installing
        BPF; off Linux return `error.Unsupported` (or the platform backend's
        error), never raw `prctl`/`seccomp`.
  - [x] Keep the Linux x86_64/aarch64 implementation intact and covered by
        existing Linux tests.
- [x] **Session host `src/session.zig` + `src/Shell.zig`**
  - [x] Replace `std.os.linux.mknodat(..., S.IFIFO)` with a portable
        `mkfifo(3)` helper in `compat` (libc declaration where `std.c` does not
        expose it), with mode `0o600` and stale-FIFO cleanup preserved.
  - [x] Replace `pidfdOpen()` raw syscall with a guarded helper: on Linux use
        `pidfd_open`; off Linux return `-1` and complete the tool inline via
        blocking `waitpid` so an async session cannot park forever. (Linux PTY
        suite passes; non-Linux runtime test remains in Phase 7 CI.)
  - [x] Avoid relying on the Linux `O_RDWR` FIFO-open idiom; use a portable
        control-FIFO read/write strategy (or explicitly guard and test per OS).
  - [x] Replace `setCloexec`/`setNonblock` magic `fcntl` numbers with
        `std.posix`/`std.c` constants or `compat` helpers.
  - [ ] Add pty/session tests proving a session feat and a tool child work on
        a non-Linux target, or fail gracefully if the feature is unavailable
        (deferred to Phase 7 runtime CI; all non-Linux targets cross-compile).
- [x] **Replace hardcoded Linux numeric constants**
  - [x] `src/compat.zig dupHighCloexec` and `src/trace.zig init`: replace
        `F_DUPFD_CLOEXEC = 1030` with the target's constant
        (`std.posix.F`/`std.c`; fallback to `fcntl(F_DUPFD)` + `FD_CLOEXEC` if
        an OS lacks the command). Keep the trace fail-closed behavior when
        relocation fails.
  - [x] `src/dispatch.zig escapeSequenceAction`: replace `F_GETFL`,
        `F_SETFL`, `O_NONBLOCK = 0x800` with `std.posix.F`/`O` values; ensure
        temporary nonblocking read is restored on all paths.
  - [x] `src/Shell.zig getTerminalSize` and `src/editor.zig updateSize`:
        replace `TIOCGWINSZ = 0x5413` fallback and the `@hasDecl(..., "T")`
        check with one platform-correct `compat.posix.ioctlWinsize` helper.
        (Linux PTY resize tests pass; macOS/OpenBSD cross-compile; runtime
        target tests remain in Phase 7 CI.)
  - [x] Route `src/session.zig` and `src/Shell.zig` poll/select paths through
        one portable helper; no Linux-only fd types leak into shared logic.

### Phase 2 — Repair the POSIX compatibility layer (`src/compat.zig`)

- [x] Replace `compat.posix.FileStat`/`statPath` Linux `statx` vs libc split
  with `std.Io.File.Stat`/`std.Io.Dir.statFile` where field coverage allows,
  or fix the libc stat path for every target.
  - Kept the single `compat.posix.FileStat` adapter because `std.Io.File.Stat`
    lacks device id, uid/gid, and mode bits needed by `-ef/-O/-G/-k/-u/-g`;
    both `fstat` and `statPath` now normalize statx (Linux) and libc stat
    (elsewhere) into it.
- [x] Fix `src/compat.zig:515` FreeBSD/NetBSD compile failure:
  `.dev = @intCast(@as(i64, st.dev))` fails because `st.dev` is unsigned on
  those targets; use a target-width/unsigned-preserving conversion and verify
  `-ef/-O/-G/-nt/-ot/-L` tests on each OS.
  - Added signed/unsigned-preserving `toU64` for dev/ino; added differential
    regress cases for `-ef/-O/-G/-nt/-ot/-L` (Linux runs green); all five
    non-Linux cross-targets compile; non-Linux runtime execution remains in
    Phase 7 CI.
- [x] Replace raw `extern "c" fn lstat/stat` with Zig's libc bindings or
  `std.Io.Dir.statFile`, verifying Darwin's 64-bit inode stat ABI and BSD
  struct layouts at runtime.
  - Uses `std.c.fstatat` with target `AT.FDCWD`/`AT.SYMLINK_NOFOLLOW` (the
    `$INODE64` Darwin x86_64 and NetBSD ABI mappings live in Zig's libc
    bindings); x86_64/aarch64 macOS and BSD cross-builds pass. Runtime layout
    checks run through the new `compat.zig` unit tests on target CI.
- [x] Audit every direct `std.c.*` in `src/` (`environ`, `mkdir`, `getpid`,
  `kill`, `fsync`, `getpwnam`, `wait4`, `_errno`) and route it through
  `compat`/`std.posix`/`std.Io`; document any deliberate libc exception.
  - No direct `std.c.*`/`extern "c"` remains outside `src/compat.zig`. Added
    `environ`, `pidAlive`, `fsync`, `mkdir`, `homeDirForUser`, and `getsid`
    shims; `wait4` now uses `std.c.wait4` and `std.c.rusage`. Deliberate libc
    exceptions are documented in the `compat.posix` header.
- [x] Add unit tests for `fstat`, `statPath`, `dupHighCloexec`, `randomBytes`,
  `lseek`, `tcgetattr`/`tcsetattr` and terminal-size helpers across target
  configs.
  - Added six `src/compat.zig` tests (eight total, including fstat/statPath
    agreement and symlink follow/nofollow); pass on Zig 0.16.0 and 0.17.1, and
    compile with `zig test --test-no-exec` for all five non-Linux targets.
- [x] Keep `src/compat.zig` the single owner of platform shims; remove
  duplicate `F_DUPFD_CLOEXEC` logic from `trace.zig`.

### Phase 3 — Portable executable path and feat discovery

- [x] In `src/eval.zig systemFeatDir()`, replace the `builtin.os.tag == .linux`
  guard and `/proc/self/exe` `readlink` with
  `std.process.executablePath`/`executableDirPath` (available in both Zig
  0.16.0 and 0.17.x) and keep the `<prefix>/share/pzish/feats` derivation.
  - Moved the one shared derivation to `src/feat_path.zig`
    (`systemFeatDir`), using `std.process.executableDirPath(compat.io(), ...)`;
    `eval.zig` calls `feat_path.systemFeatDir` (the old `completion.zig`
    import was dead and removed). Added a pure path-derivation
    unit test plus an executable-path end-to-end check.
- [x] In `src/completion.zig featSystemDir()`, call the same shared helper
  (one owner; do not duplicate path logic).
  - Removed the duplicated `/proc/self/exe` helper; completion now calls
    `feat_path.systemFeatDir` for its system-tier feat names.
- [x] Remove `/proc/self/exe` use from `feats/gf/main.zig` re-exec and replace
  it with `std.process.executablePath` (or an `openExecutable` wrapper that
  handles the 0.16/0.17 flag-type difference) or a portable re-exec strategy.
  - `execSelf` resolves the running binary with
    `std.process.executablePath(init.io, ...)` before fork and passes a
    NUL-terminated path to `execve`; comments updated. Added `gf setup
    true/false` re-exec cases to `tests/gf_test.sh`.
- [x] Test: system-tier feat resolution and Tab completion discover
  `<prefix>/share/pzish/feats` on macOS/BSD and Linux; `ZISH_FEAT_PATH`
  override still wins.
  - Added regress cases staging a copied binary in `<prefix>/bin` with a feat
    at `<prefix>/share/pzish/feats` (resolution, execution, and
    `ZISH_FEAT_PATH` override winning) and a PTY Tab-completion case against
    the same prefix layout. Linux runtime is green; all five non-Linux
    cross-builds and the `feat_path` test cross-compile cleanly. Non-Linux
    runtime execution remains in Phase 7 CI.

### Phase 4 — Port shared feat library (`feats/lib/feat.zig`)

- [x] Replace `env()`'s `/proc/self/environ` read with the startup environment:
  pass `std.process.Init.environ_map` (or `init.minimal.environ` for minimal
  mains) into the helper, or use `std.process.getEnvVarOwned` where the API
  accepts it. No `/proc` requirement.
  - `feat.env` now takes `*const std.process.Environ.Map` and returns a
    borrowed value (no allocation, no `/proc`). Callers with `init` pass
    `init.environ_map` (web, verify, budget, ask, gf, jevx, bus); agent and
    team capture it once in main for their `getEnv` helpers;
    `feat.rubric`/`feat.spillTemp` take `environ_map` too.
- [x] Replace `isTty()`'s `std.os.linux.termios`/`std.os.linux.tcgetattr` with
  `std.Io.File.isTty(io)` or a portable `std.posix` fallback.
  - `isTty(io, fd)` wraps `std.Io.File{ .handle = fd, ... }.isTty(io)`.
- [x] Replace `spillTemp`'s `std.os.linux.getpid` and raw `unlink`/`mkdir`
  with `std.Io.File`/`std.Io.Dir` operations (`createDirPath`,
  `deleteFileAbsolute`, exclusive create, `std.Io.randomSecure` for unique
  names where appropriate).
  - Uses `createDirPathStatus` with 0700 permissions, an 8-byte
    `randomSecure` hex suffix, O_EXCL `publish` with `PathAlreadyExists`
    retry, and `deleteFileAbsolute` for `unlink(io, path)`.
- [x] Keep `stdinIsTty`, `slurpStdin`, `publish`, `restoreSigpipe`, JSON/output
  helpers on `std.Io`/`std.posix` portable paths.
- [x] Update all feats to pass `io`/environment as required; verify every feat
  that uses `env`, `rubric`, `spillTemp`, `unlink` still behaves identically
  on Linux.
  - Updated every call site (gf, team, agent, ask, bus, budget, verify, web,
    jevx); Linux feat suites pass (bus_test run with its existing
    `USER=alice` assumption).
- [x] Add a unit test in `feats/lib` or a shell script that exercises `env`,
  `isTty`, `spillTemp`, `unlink` on every target.
  - Added two test blocks in `feats/lib/feat.zig` (env; isTty plus
    spillTemp/rubric/unlink round-trip) and wired `zig build test` to run the
    feat library test root directly. Passes natively on Zig 0.16.0/0.17.1 and
    compiles with `--test-no-exec` for all five non-Linux targets; non-Linux
    runtime remains in Phase 7 CI.

### Phase 5 — Port feats from raw Linux syscalls to dual-safe Zig APIs

Convert `std.os.linux` calls feature-by-feature using APIs shared by Zig
0.16.0 and 0.17.x. Prefer `std.Io` for files, time, random, and
`std.process.spawn`/`run` for child programs; use `std.posix` for
signals/poll/termios. For shell job-control semantics in the core, keep
fork/exec in the evaluator and route through the existing `foreground.zig`
owner. Keep `dual-zig-plan.md` gates intact and cast raw Linux syscall results
to `usize` before calling `std.os.linux.errno`.

- [x] **Simple core feats**
  - [x] `rand`: replace `linux.getrandom`/`linux.getpid` seed with
        `std.Io.random` (or `randomSecure`) and process/time entropy.
  - [x] `bus`: verify it is portable once `feat.env` no longer uses `/proc`.
  - [x] `para`: replace raw `write/open/unlink/getrandom/getpid/read/
        waitpid/fork/dup2/lseek/exit` with `std.Io` file operations and
        `std.process.spawn`/`Child` where process orchestration is needed;
        preserve parallel batching and SIGPIPE behavior.
  - [x] `web`: replace raw `write/pipe2/fork/dup2/execve/waitpid` curl
        invocation with `std.process.spawn`/`run` or `Child` plus
        `std.Io.File` streams; preserve bounded output and error reporting.
  - `feat.zig` now owns the shared portable primitives (file write/append/
    unlink/chmod/rename/exists, temp files, monotonic/real clocks, secure
    random hex, `currentPid`, `runCapture` with optional stdin/merged stderr,
    and the guarded ownership/stat shim). `rand` uses `randomSecure` + real
    time; `para` uses `std.process.spawn` + unlinked temp output files and no
    longer links libc on Linux; `web` spawns curl and streams bounded stdout.
- [x] **Tooling feats**
  - [x] `jevx`: replace `memfd_create` temp buffers with portable temp files
        or pipes; replace `statx`/`open`/`read`/`write` with
        `std.Io.File`/`Dir`; replace raw `fork/pipe2/dup2/execve/kill/waitpid`
        and `nanosleep` with `std.process.spawn`/`std.Io`; keep key ownership
        and permission checks (0600, regular file, no symlink) portable.
  - [x] `mcpc`: replace `clock_gettime`, raw pipes/fork/exec/poll/kill/waitpid
        with `std.Io`/`std.process.spawn` and `std.posix.poll`/Child wait.
  - [x] `verify`: replace `statx/getdents64/openat/open/read/write/access/
        unlink/chdir/fork/exec/waitpid` with `std.Io.Dir.walk`/`statFile`,
        `std.Io.File`, and `std.process.spawn`; preserve symlink/FIFO safety
        and bounded scans.
  - [x] `gf`: drop the non-Linux skip in `build.zig`; replace raw
        fork/execve (`/usr/bin/env`, `/proc/self/exe`), file/chmod/access/
        rename/mkdir, `memfd_create`, `statx`, `clock_gettime`, `getpid` with
        `std.Io`/`std.process`; preserve sha256 pinning, quarantine, stripped
        extra env, and screen behavior.
  - `jevx` stages the 0600 curl config/body as temp files and a shell wrapper
    opens them on fds 3/4 and unlinks them before exec, preserving the
    no-argv/no-`~/.zish` secrecy contract; `mcpc` uses poll + streaming reads +
    `Child.kill`; `verify` captures compiler output via `std.process.run` with
    timeout/cwd and walks lake trees with stat-before-open; `gf` builds on
    every target and keeps its ledger/screen/review behavior.
- [x] **Agent-stack feats**
  - [x] `budget`: replace file open/write/read/mkdir and `linux.flock` with
        `std.Io.File` + `File.lock`/`unlock`; keep conservation invariants and
        concurrent-split safety.
  - [x] `ask`: replace raw file/signal/fork/exec/kill/wait/sleep with
        `std.Io`/`std.posix.sigaction`/`std.process.spawn`; preserve
        `/dev/null` reporter stdio, cleanup on SIGINT, and Herdr reporting.
  - [x] `team`: replace raw file/stat/clock/fork/pipe/exec/wait operations with
        `std.Io`/`std.process`; preserve worker budgets, traces, and lens
        prompts.
  - [x] `agent`: replace raw write/read/open/pipe/fork/dup2/exec/wait/nanosleep/
        clock/unlink/getpid with `std.Io`/`std.process`; preserve curl
        transport, key secrecy (0600, no argv), tool loop, and judge modes.
  - [x] Audit every feat after conversion: no `std.os.linux`, no raw
        `fork/execve/waitpid/pipe2`, no `/proc` requirement outside optional
        Linux-only diagnostics.
- [x] Add a CI source check that fails if `std.os.linux` returns anywhere under
  `feats/` without an explicit `builtin.os.tag == .linux` guard in a named
  Linux-only feature.
  - `scripts/check-linux-apis.sh` now also scans `feats/**/*.zig` for
    `std.os.linux` and raw `fork/exec/execve/execvp/waitpid/pipe2` calls and
    runs with `--fail` in CI (`fmt-016` job). All 19 feats also cross-build for
    aarch64/x86_64 macOS, x86_64 FreeBSD, aarch64 OpenBSD, and x86_64 NetBSD;
    non-Linux runtime execution remains Phase 7 CI.
  - Verification: Zig 0.16.0 and 0.17.1 `zig build -Dfeats=all` +
    `zig build test -Dfeats=all`; Linux feat suites (`agent`, `ask`, `budget`,
    `bus` with `USER=alice`, `gf`, `jevx`, `team`, `verify`, `web`,
    `feat_leaks`), `regress.sh` (496 passed, 15 skipped), and `pty_test.py`
    (91 passed) are green; all Linux feat binaries remain libc-free/static.

### Phase 6 — Portable process execution and shell integration

- [x] Keep the shell evaluator's `fork` (state snapshot) and
  `foreground.zig` job-control sequence; do not replace them with
  `std.process.spawn`.
  - Audited: the evaluator's command substitution/pipeline/background forks,
    `time`'s timed foreground child, session feat/tool-child forks, and the
    single `foreground.Session` terminal/pgroup/wait sequence remain intact;
    `std.process.spawn` is used only for helper children.
- [x] Replace helper children spawned by feats (`curl`, `env`, compilers,
  reporters) with `std.process.spawn`/`run` and `Child.wait`/`kill`.
  - Completed with Phase 5: all feat helper children go through
    `std.process.spawn`/`run` (plus the shared `feat.runCapture` wrapper) with
    `Child.wait`/`Child.kill`; no raw fork/exec/wait/pipe calls remain under
    `feats/` (enforced by `scripts/check-linux-apis.sh --fail`). Core helper
    probes (`completion.zig`, `git.zig`, `expand.zig`) also use std.process.
- [x] Probe `std.process.spawn` `SpawnOptions` on macOS/BSD for:
  `.stdin/.stdout/.stderr` `.pipe`/`.ignore`/`.inherit`, `.environ_map`,
  `.cwd`, `.pgid`, `request_resource_usage_statistics`; verify `time` builtin
  rusage path with a libc-backed `wait4` fallback where needed.
  - Added `src/compat.zig` probe tests covering pipe/ignore/file/inherit
    stdio, `environ_map` replacement/isolation, `cwd` by path and dir handle,
    `pgid = 0`, `request_resource_usage_statistics` (`getMaxRss`), `Child.kill`
    cleanup, and the libc-backed `compat.posix.waitRusage` path used by `time`.
    `time -v` rusage/exit-status coverage added to `tests/pty_test.py`. Tests
    pass natively on Linux (Zig 0.16.0/0.17.x) and compile with
    `--test-no-exec` for all five non-Linux targets; macOS/BSD runtime
    execution runs in Phase 7 CI.
  - `compat.posix.waitRusage` uses `std.c.wait4`/target `rusage` layout with
    `foreground.Session.reap`'s EINTR retry; no raw Linux `wait4` syscall is
    used off Linux.
- [x] Verify `src/session.zig` async host falls back cleanly when pidfd is
  unavailable (no pidfd on macOS/BSD) and that sync host mode remains
  identical to Linux behavior.
  - Added `ZISH_NO_PIDFD=1` test seam in `compat.posix.pidfdOpen` and a PTY
    test that forces the pidfd-less path: the async host completes the tool
    inline, returns the real result, and the prompt stays usable after the
    session ends. The sync host path is unchanged and covered by the existing
    redirected-stdout session-feat test; `docs/frames.md` documents the
    non-pidfd fallback. Non-Linux runtime remains Phase 7 CI.

### Phase 7 — Build, packaging, CI, and platform targets

- [x] Remove the `gf`-only non-Linux skip in `build.zig` after `gf` and
  the shared feat library are portable; build all feats on every target.
  - Done in Phase 5: every feat cross-builds on all five non-Linux targets.
- [x] Update `nix/pzish.nix` `meta.platforms` and remove the “Linux-only by
  construction” comment once targets are verified.
  - `meta.platforms` now lists the six supported build systems
    (Linux x86_64/aarch64, macOS arm64, FreeBSD/OpenBSD/NetBSD x86_64); the
    stale Linux-only comment is replaced by the cross-POSIX status and the
    per-target sandbox backend caveat (Phase 8 adds macOS/OpenBSD backends).
- [x] Expand `flake.nix` systems beyond `x86_64-linux`/`aarch64-linux` as
  targets become green.
  - `systems` now includes `aarch64-darwin`, `x86_64-freebsd`,
    `x86_64-openbsd`, and `x86_64-netbsd` (matching `meta.platforms`; DragonFly
    is supported natively but not in Nix `meta.platforms` because nixpkgs has
    no `x86_64-dragonfly` system).
- [x] Add CI jobs for:
  - [x] Linux x86_64/aarch64 full suite (existing).
    - Existing `build-test` (x86_64: release build, unit tests, regress, PTY,
      benchmark) and `deb` aarch64 build/install/regress jobs remain.
  - [x] macOS (Apple Silicon and x86_64 if hosted) build + `zig build test` +
        shell smoke + `tests/regress.sh` (accounting for bash 3.2 differences
        or install bash 5 as the reference).
    - Added `macos` native job (`macos-15-intel` x86_64) that installs Homebrew
      bash 5 + coreutils (`timeout`), builds `-Dfeats=all`, runs
      `zig build test`, shell/feat smoke checks, and `tests/regress.sh` with
      `BASH_BIN` pinned to Homebrew bash, plus a `macos-arm64` job gated on
      `MACOS_ARM64_RUNNER` (GitHub's hosted arm64 runner quota is too unreliable
      to gate on; set that variable to a self-hosted Apple Silicon runner to
      enable blocking arm64 CI). `aarch64-macos` is cross-built with all feats in CI
      (interactive PTY suite in CI remains Linux-only; macOS arm64 PTY
      verified manually; both macOS binaries ship on releases, with arm64
      cross-compiled and ad-hoc signed by Zig).
  - [x] FreeBSD, OpenBSD, NetBSD build + `zig build test` + smoke/regress.
    - Added pinned `vmactions/{freebsd,openbsd,netbsd}-vm` jobs (full commit
      SHAs) with package prepare steps and `scripts/ci-bsd.sh`, which downloads
      the checksum-pinned official Zig 0.17.1 BSD tarball, builds all feats,
      runs unit tests + smoke + `tests/regress.sh` under the package bash 5.
      Native VMs run on GitHub-hosted QEMU; FreeBSD, OpenBSD, and NetBSD VM
      CI jobs are now green (`zig build test -Dfeats=all` + smoke +
      `regress.sh`; PTY suite not yet in VM CI).
  - [x] DragonFly BSD 6.4 native verification and VM CI (Zig 0.16.0 via `pkg`).
    - Needed two compat shims: `VMIN`/`VTIME` from DragonFly's
      `<sys/_termios.h>` (Zig 0.16/0.17 `std.c.V` has no DragonFly arm) and
      skipping the `ru_maxrss > 0` assertion where the kernel reports 0 for
      trivial children. `zig build --release=safe -Dlto=false -Dfeats=all`
      and `zig build test -Dfeats=all` pass; 19 feats build. CI adds a
      `DragonFly 6.4` VM job via `vmactions/dragonflybsd-vm` running
      `scripts/ci-bsd.sh`, with GNU coreutils exposed unprefixed and `ZISH_SKIP`
      for 6 reference-bash differences (DragonFly's login `/etc/profile` fortune
      that bash prints and pzish does not, strict RFC 3629 rejection of UTF-8
      surrogates that bash's libc accepts, and root's `access(X_OK)` on a FIFO
      making bash's `[ -x fifo ]` true). `pty_test.py` passes
      except the pidfd-dependent async session test (the async host still runs on
      BSD; individual `run` tool children wait inline without pidfd). Burst raw-mode input required coalescing line-editor
      redraws while stdin has queued bytes.
  - [x] Cross-compile matrix for all supported targets, combined with the
        no-Linux-syscall source gate.
    - Expanded `cross-build` to six targets (aarch64-linux + aarch64-macos,
      x86_64-macos, x86_64-freebsd, aarch64-openbsd, x86_64-netbsd), builds
      `-Dfeats=all`, runs the source gate, and cross-compiles the compat test
      root with `--test-no-exec`.
- [x] Update packaging:
  - [x] `install.sh` POSIX release installer and checksummed release assets.
    - `install.sh` normalises the independent `pzish-v<semver>` tag, downloads
      prebuilt binaries for Linux, macOS, FreeBSD, OpenBSD, NetBSD and
      DragonFly, verifies them against `SHA256SUMS-$target` (published by
      `release.yaml`, with BSD `sha256 -q` support), and smoke-tests the
      staged binary before installing. `release.yaml` publishes the full
      POSIX matrix plus `.deb` packages and `gf` feat tarballs/index.
  - [x] `.deb`/PKGBUILD remain Linux-specific (fine), add per-OS packaging
        notes only when release artifacts exist.
    - Kept Linux packaging; refreshed stale `/proc/self/exe` comments to the
      portable executable-path resolution. No non-Linux release artifacts yet.
  - [x] Update `README.md` portability table and `pzish.1` with native CI
        status and per-target caveats.
    - Native macOS Intel (`macos-15-intel`) and FreeBSD/OpenBSD/NetBSD VM CI
      jobs are green, with `aarch64-macos` cross-built and a best-effort native
      arm64 job; README rows are updated to Supported with honest notes that
      PTY tests in CI remain Linux-only; prebuilt release binaries now cover
      all supported POSIX targets.
      `pzish.1` documents the per-target profile backends and fail-closed
      behavior.
- [x] Verify docs examples (`docs/agents.md`, `docs/security.md`,
  `docs/feat-spec.md`) state which sandbox/profile features are Linux-only
  versus portable.
  - Added explicit platform notes: shell, feats, session protocol, stripped
    extra env, and fd-3 tracing are portable; sandbox/profile support is
    per-backend (Linux Landlock+seccomp; macOS Seatbelt; OpenBSD unveil+pledge
    readonly; DragonFly BSD, FreeBSD/NetBSD and unsupported profiles fail closed). Phase 8
    implements the macOS and OpenBSD backends and updates the docs accordingly.
    `pzish --version --json` advertises `"sandbox"` only when the target has an
    enforcing backend.

### Phase 8 — Native sandbox backends (after core portability)

Until a backend lands, `--profile` must fail closed with a clear message
explaining that no kernel sandbox backend can enforce the request.

- [x] Define a small `Sandbox` interface in `src/sandbox.zig` (or a platform
  module) with `apply(profile, roots) !void`, `probe()`, `available()`, and a
  common error set. Keep Linux Landlock + seccomp implementation in a Linux
  backend file.
  - `src/sandbox.zig` now owns `Profile`, the common `Error` set, `probe()`,
    `available()`, and the single `apply()` dispatch. Platform backends:
    `src/sandbox_linux.zig` (Landlock + seccomp), `src/sandbox_macos.zig`
    (Seatbelt), `src/sandbox_openbsd.zig` (unveil + pledge),
    `src/sandbox_freebsd.zig` / `src/sandbox_netbsd.zig` (explicit
    fail-closed). Platform libc symbols live in `compat.posix` as shims.
- [x] macOS: Seatbelt (`sandbox_init`/profile) backend, testing read-only and
      workdir-style profiles.
  - `sandbox_macos.zig` builds a Seatbelt profile (`allow default`, `deny
    file-write*`, then re-allow exact write roots + non-persistent device
    literals), escapes/rejects control bytes in paths, applies via
    `sandbox_init` with error cleanup, and fails closed on any profile error.
    Profile-builder tests compile on macOS; the native macOS Intel CI job
    (`macos-15-intel`) is green running the regress
    readonly/workdir/allow-write sandbox subtests.
- [x] OpenBSD: `pledge` + `unveil` backend, fail-closed on unsupported kernels.
  - `sandbox_openbsd.zig` unveils `/` read+exec plus device sinks,
    locks unveil, and calls `pledge()` with broad parent promises and
    write-free `execpromises` (with `error` for graceful ENOSYS denials), so
    `readonly` remains enforced across child execs. Because OpenBSD resets
    unveils on `execve` and pledge cannot express path-scoped writes,
    `workdir`/`--allow-write` fail closed with `Unsupported`; the native
    OpenBSD VM CI job is green running runtime validation.
- [ ] FreeBSD: Capsicum capabilities-mode backend.
  - Evaluated and deliberately not claimed: Capsicum restricts capability
    descriptors, not pathname opens in arbitrary unmodified children, so it
    cannot enforce "read anywhere, write only roots" on this shell without a
    capability-fd-aware execution design. `sandbox_freebsd.zig` fails closed
    with explicit `Unsupported`.
- [x] NetBSD: evaluate available kernel sandboxing (kauth/secmodel) or keep
      fail-closed with explicit `Unsupported`.
  - Evaluated: no equivalent userspace path-write sandbox is available for
    arbitrary children; `sandbox_netbsd.zig` keeps explicit fail-closed
    `Unsupported`.
- [x] Keep fd-3 trace unforgeable and self-attesting on every backend.
  - Existing `trace.init()` high-fd relocation with `FD_CLOEXEC` (portable
    `compat.posix.dupHighCloexec`) remains the sole trace channel owner;
    `main` stamps the profile label only after the backend's `apply()`
    succeeds. DragonFly BSD, FreeBSD/NetBSD and unsupported profiles fail before any command
    runs, so no false label is ever emitted.
- [x] Extend `tests/regress.sh`/PTY tests with per-OS sandbox expectations.
  - `regress.sh` now uses portable `/etc/hosts` for the read check, gates
    allow-write success subtests on backend acceptance (skip on OpenBSD where
    it fails closed), adds workdir allow/deny subtests skipped when the
    backend refuses, and keeps the capability-probe assertion aligned with
    real enforcement. `pty_test.py` starts an interactive
    `--profile readonly` shell where the backend supports it (skips cleanly
    on fail-closed targets).

## Per-target acceptance criteria

For each target marked supported in README, the bar is:

- `zig build --release=safe -Dfeats=all` succeeds on both Zig 0.16.0 and
  Zig 0.17.x (CI release artifact uses 0.17.1).
- `zig build test` passes (including fuzz smoke).
- `make test` passes, with any platform-specific skips documented and
  individually justified.
- `tests/regress.sh` passes against the platform's bash reference; expected
  bash-version differences are recorded as `expect` cases, not silenced.
- `tests/pty_test.py` passes (line editor, job control, signal handover,
  terminal resize).
- `pzish -c`, script mode, pipeline/job control, redirections, heredocs,
  arithmetic, globbing, and process substitution behave as on Linux.
- `feat list/run/deps/need` work; system feat root resolves via the
  dual-safe Zig executable-path APIs (0.16.0/0.17.x); all feats build and
  pass their own suites or have an explicit platform note.
- `--profile` either uses a native backend or fails closed with a clear
  non-zero error; it never silently runs unrestricted.
- No unguarded `std.os.linux` or Linux-only numeric constants remain
  outside allow-listed Linux backend files.
- fd-3 trace, session host, and feat dependency declarations behave
  correctly on the target.

**Current CI coverage:** build + `zig build test` + `regress.sh` run on
Linux (both Zig versions), macOS Intel, best-effort macOS arm64, and the
three BSD VMs; `make test`, `tests/pty_test.py`, and the 0.16.0 build run
on Linux only. Non-Linux PTY/session checks are listed as remaining gaps
rather than claimed green.

## Quick verification commands while executing

```sh
# Portability source gate (CI runs --fail; default is warn-only locally)
./scripts/check-linux-apis.sh --fail

# Dual-Zig Linux baseline after every change (isolated caches)
zig build test -Dfeats=all --cache-dir /tmp/pzish-cache-016   # Zig 0.16.0
/opt/zig/0.17.1/zig build test -Dfeats=all --cache-dir /tmp/pzish-cache-017
./tests/regress.sh                                             # tested binary
python3 -u tests/pty_test.py
zig fmt --check build.zig src/compat.zig src/main.zig src/feat_path.zig src/sandbox.zig src/sandbox_linux.zig src/sandbox_macos.zig src/sandbox_openbsd.zig src/sandbox_freebsd.zig src/sandbox_netbsd.zig feats/lib/feat.zig feats/verify/main.zig feats/jevx/build.zig  # Zig 0.16 only

# Compile checks for targets (necessary but not sufficient)
zig build -Dtarget=aarch64-macos -Dfeats=all --prefix /tmp/pzish-macos
zig build -Dtarget=x86_64-freebsd -Dfeats=all --prefix /tmp/pzish-freebsd
# DragonFly: build natively on DragonFly with Zig 0.16.0 (Zig ships no DragonFly libc)
zig build -Dtarget=aarch64-openbsd -Dfeats=all --prefix /tmp/pzish-openbsd
zig build -Dtarget=x86_64-netbsd -Dfeats=all --prefix /tmp/pzish-netbsd

# Guard check (scripts/check-linux-apis.sh; CI uses --fail)
# fail if std.os.linux appears outside allow-listed platform/backend files
# @backingInt / @fromBackingInt are gated in .github/workflows/ci.yaml (not scripts/check-linux-apis.sh)
```
