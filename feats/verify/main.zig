//! verify — compile-check a snippet of code in whatever language its fence names,
//! using whatever compiler is installed. A reusable org primitive: `team` calls
//! it as the verifier member, but you can pipe any code to it directly.
//!
//!   verify caps                 → list the languages this host can check
//!   echo "<code>" | verify zig  → compile-check stdin as zig; exit 0 ok / 1 fail
//!   verify rust < file.rs       → same, from a file on stdin
//!
//! It compiles/checks only — it never runs the code. Each checker child runs
//! under a std.Io timeout so a pathological input can't hang. Exit: 0 compiles,
//! 1 does not (diagnostics on stdout), 2 usage error, 3 unknown language,
//! 4 known language with no checker installed.

const std = @import("std");
const feat = @import("lib/feat.zig");
const alloc = std.heap.page_allocator;

const MAX_IN = 4 * 1024 * 1024;

// --- languages this feat knows a compile/check command for ------------------
const Lang = enum { zig, rust, python, go, c, cpp, ts, js, bash, lean, coq, kani };
const ALL = [_]Lang{ .zig, .rust, .python, .go, .c, .cpp, .ts, .js, .bash, .lean, .coq, .kani };

/// Proof oracles differ from compilers: they attest a theorem is proved, so they
/// (a) get a longer default timeout and (b) must reject proof holes — a Lean
/// `sorry` or a Coq `admit`/`Admitted` type-checks but proves nothing, and for a
/// counterfeiting proof "it compiled" ≠ "it holds". Fail closed on holes.
fn isProof(l: Lang) bool {
    return switch (l) {
        .lean, .coq, .kani => true,
        else => false,
    };
}

const Spec = struct { name: []const u8, tags: []const []const u8, ext: []const u8, bin: []const u8 };

fn spec(l: Lang) Spec {
    return switch (l) {
        .zig => .{ .name = "zig", .tags = &.{"zig"}, .ext = "zig", .bin = "zig" },
        .rust => .{ .name = "rust", .tags = &.{ "rust", "rs" }, .ext = "rs", .bin = "rustc" },
        .python => .{ .name = "python", .tags = &.{ "python", "py" }, .ext = "py", .bin = "python3" },
        .go => .{ .name = "go", .tags = &.{ "go", "golang" }, .ext = "go", .bin = "gofmt" },
        .c => .{ .name = "c", .tags = &.{"c"}, .ext = "c", .bin = "cc" },
        .cpp => .{ .name = "c++", .tags = &.{ "cpp", "c++", "cxx" }, .ext = "cpp", .bin = "c++" },
        .ts => .{ .name = "typescript", .tags = &.{ "ts", "typescript" }, .ext = "ts", .bin = "bun" },
        .js => .{ .name = "javascript", .tags = &.{ "js", "javascript" }, .ext = "js", .bin = "node" },
        .bash => .{ .name = "bash", .tags = &.{ "bash", "sh", "shell" }, .ext = "sh", .bin = "bash" },
        .lean => .{ .name = "lean", .tags = &.{ "lean", "lean4" }, .ext = "lean", .bin = "lean" },
        .coq => .{ .name = "coq", .tags = &.{ "coq", "rocq" }, .ext = "v", .bin = "coqc" },
        .kani => .{ .name = "kani", .tags = &.{"kani"}, .ext = "rs", .bin = "kani" },
    };
}

fn detect(tag: []const u8) ?Lang {
    for (ALL) |l| for (spec(l).tags) |t| if (std.ascii.eqlIgnoreCase(tag, t)) return l;
    return null;
}

// --- portable helpers --------------------------------------------------------
var g_io: std.Io = undefined;

fn out(bytes: []const u8) void {
    _ = feat.writeFd(g_io, 1, bytes);
}
fn warn(bytes: []const u8) void {
    _ = feat.writeFd(g_io, 2, bytes);
}

fn readStreamCap(file: std.Io.File, cap: usize) []u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    var tmp: [65536]u8 = undefined;
    while (buf.items.len < cap) {
        const n = file.readStreaming(g_io, &.{tmp[0..]}) catch break;
        if (n == 0) break;
        buf.appendSlice(alloc, tmp[0..n]) catch break;
    }
    return buf.toOwnedSlice(alloc) catch &.{};
}

fn writeFileTrunc(path: []const u8, bytes: []const u8) bool {
    return feat.writeFileMode(g_io, path, bytes, 0o600);
}

fn unlinkPath(path: []const u8) void {
    feat.unlink(g_io, path);
}

/// Is `name` an executable on PATH?
fn onPath(init: std.process.Init, name: []const u8) bool {
    // Borrowed from the startup environment map (process-lifetime).
    const path_env = feat.env(init.environ_map, "PATH") orelse "/usr/bin:/bin";
    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        var buf: [4096]u8 = undefined;
        const full = std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, name }) catch continue;
        if (feat.pathExecutable(init.io, full)) return true;
    }
    return false;
}

const Run = struct { out: []u8, code: u8 };

/// Spawn a checker with stdout+stderr captured, optionally under a timeout
/// (handled by std.Io) and/or chdir'd into `cwd`. The child is a compiler, never
/// the checked code; the parent's cwd is never touched.
fn runChecker(init: std.process.Init, args: []const []const u8, timeout_s: u32) ?Run {
    return runCheckerIn(init, args, timeout_s, null);
}

/// Same, with the child chdir'd into `cwd` before exec.
fn runCheckerIn(init: std.process.Init, args: []const []const u8, timeout_s: u32, cwd: ?[]const u8) ?Run {
    var av: [40][]const u8 = undefined;
    var n: usize = 0;
    for (args) |a| {
        if (n >= av.len) return null;
        av[n] = a;
        n += 1;
    }
    const timeout: std.Io.Timeout = if (timeout_s > 0)
        .{ .duration = .{ .raw = .fromSeconds(@intCast(timeout_s)), .clock = .awake } }
    else
        .none;
    const result = std.process.run(alloc, init.io, .{
        .argv = av[0..n],
        .cwd = if (cwd) |d| .{ .path = d } else .inherit,
        .stdout_limit = .limited(MAX_IN),
        .stderr_limit = .limited(MAX_IN),
        .timeout = timeout,
    }) catch |err| switch (err) {
        error.Timeout => {
            const empty = alloc.alloc(u8, 0) catch return null;
            return .{ .out = empty, .code = 124 };
        },
        else => return null,
    };
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);
    const combined = alloc.alloc(u8, result.stdout.len + result.stderr.len) catch return null;
    @memcpy(combined[0..result.stdout.len], result.stdout);
    @memcpy(combined[result.stdout.len..], result.stderr);
    const code: u8 = switch (result.term) {
        .exited => |c| c,
        else => 128,
    };
    return .{ .out = combined, .code = code };
}

/// Compile-check `code` as language `l`. Returns exit 0 (ok) / 1 (fail); prints
/// diagnostics. Writes a temp file (0600) with the right extension, reaps it.
fn verifyTimeout(init: std.process.Init, default: u32) u32 {
    const v = feat.env(init.environ_map, "ZISH_VERIFY_TIMEOUT") orelse return default;
    return std.fmt.parseInt(u32, v, 10) catch default;
}

/// A word-boundary search for a proof-hole token, so we don't trip on it inside a
/// longer identifier (e.g. `sorryAx`, `admitted_by`). Returns the token if the
/// code admits its goal, else null.
fn containsWord(code: []const u8, word: []const u8) bool {
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, code, i, word)) |at| {
        const before = if (at == 0) 0 else code[at - 1];
        const after = if (at + word.len >= code.len) 0 else code[at + word.len];
        const bw = (before >= 'a' and before <= 'z') or (before >= 'A' and before <= 'Z') or (before >= '0' and before <= '9') or before == '_';
        const aw = (after >= 'a' and after <= 'z') or (after >= 'A' and after <= 'Z') or (after >= '0' and after <= '9') or after == '_';
        if (!bw and !aw) return true;
        i = at + word.len;
    }
    return false;
}

fn proofHole(l: Lang, code: []const u8) ?[]const u8 {
    const holes: []const []const u8 = switch (l) {
        .lean => &.{ "sorry", "admit" },
        .coq => &.{ "admit", "Admitted", "give_up" },
        .kani => &.{}, // kani has no admit; a passing harness is a real result
        else => &.{},
    };
    for (holes) |h| if (containsWord(code, h)) return h;
    return null;
}

fn check(init: std.process.Init, l: Lang, code: []const u8) u8 {
    const sp = spec(l);
    const home = feat.env(init.environ_map, "HOME") orelse "/tmp";
    var tag_buf: [16]u8 = undefined;
    const tag = feat.randomHex(init.io, &tag_buf) orelse return 2;
    const path = std.fmt.allocPrint(alloc, "{s}/.zish-verify-{s}.{s}", .{ home, tag, sp.ext }) catch return 2;
    defer alloc.free(path);
    if (!feat.writeFileMode(init.io, path, code, 0o600)) {
        warn("verify: cannot write temp file\n");
        return 2;
    }
    defer feat.unlink(init.io, path);
    const rmeta = std.fmt.allocPrint(alloc, "{s}/.zish-verify-{s}.rmeta", .{ home, tag }) catch (alloc.dupe(u8, "/tmp/zv.rmeta") catch "/tmp/zv.rmeta");
    defer alloc.free(rmeta);
    defer feat.unlink(init.io, rmeta);
    const od = std.fmt.allocPrint(alloc, "{s}/.zish-verify-{s}.out", .{ home, tag }) catch (alloc.dupe(u8, "/tmp") catch "/tmp");
    defer alloc.free(od);

    // proof oracles can be slow (Kani model-checking, Lean elaboration) — give
    // them room; override with ZISH_VERIFY_TIMEOUT.
    const t: u32 = if (isProof(l)) verifyTimeout(init, 300) else verifyTimeout(init, 60);
    const res: ?Run = switch (l) {
        .zig => runChecker(init, &.{ "zig", "ast-check", path }, t),
        .rust => runChecker(init, &.{ "rustc", "--edition", "2021", "--crate-type", "lib", "--emit=metadata", "-o", rmeta, path }, t),
        .python => runChecker(init, &.{ "python3", "-m", "py_compile", path }, t),
        .go => runChecker(init, &.{ "gofmt", "-e", path }, t),
        .c => runChecker(init, &.{ "cc", "-fsyntax-only", path }, t),
        .cpp => runChecker(init, &.{ "c++", "-fsyntax-only", path }, t),
        .ts => runChecker(init, &.{ "bun", "build", "--outdir", od, path }, t),
        .js => runChecker(init, &.{ "node", "--check", path }, t),
        .bash => runChecker(init, &.{ "bash", "-n", path }, t),
        // lean type-checks the file (errors → non-zero); with no `sorry` a
        // successful elaboration means the theorems are proved.
        .lean => runChecker(init, &.{ "lean", path }, t),
        // coqc compiles the .v; Admitted/admit already rejected above.
        .coq => runChecker(init, &.{ "coqc", "-q", path }, t),
        // kani model-checks the Rust harnesses; exit 0 = no counterexample found.
        .kani => runChecker(init, &.{ "kani", path }, t),
    };
    const r = res orelse {
        warn("verify: compiler spawn failed\n");
        return 2;
    };
    defer alloc.free(r.out);
    const trimmed = std.mem.trim(u8, r.out, " \t\r\n");
    if (trimmed.len > 0) {
        out(trimmed);
        out("\n");
    }
    return if (r.code == 0) 0 else 1;
}

// --- lake mode: a whole Lean 4 project ---------------------------------------
//
// `verify lake <dir>` attests a lake project, not a snippet. The attestation is
// only worth anything if none of the project's own sources admit a goal, so the
// hole scan walks `<dir>` for `*.lean` first, excluding `.lake/` (the dependency
// and build tree: mathlib etc. legitimately carry `sorry` in docs/tests and are
// not what we are attesting). The scan must be conclusive: anything it cannot
// read, or a walk that trips a cap, is reported as inconclusive and fails (1)
// rather than being skipped — an unscanned file could be the hidden hole.

const LAKE_MAX_DEPTH: usize = 64; // also bounds symlink cycles (we follow dir symlinks, as lake does)
const LAKE_MAX_VISITS: usize = 200_000; // total directory entries examined
const LAKE_MAX_FILE: usize = 16 * 1024 * 1024; // a source file larger than this is unscannable

const ScanFail = enum { hole, inconclusive };
const Scan = struct { fail: ScanFail, path: []const u8, detail: []const u8 };

const Walker = struct {
    visits: usize = 0,
    /// relative path of the entry being examined, for the report
    rel: [4096]u8 = undefined,
    rel_len: usize = 0,

    fn push(w: *Walker, name: []const u8) bool {
        if (w.rel_len + name.len + 1 >= w.rel.len) return false;
        if (w.rel_len > 0) {
            w.rel[w.rel_len] = '/';
            w.rel_len += 1;
        }
        @memcpy(w.rel[w.rel_len .. w.rel_len + name.len], name);
        w.rel_len += name.len;
        return true;
    }
    fn relPath(w: *Walker) []const u8 {
        return w.rel[0..w.rel_len];
    }

    fn fail(w: *Walker, kind: ScanFail, detail: []const u8) Scan {
        const p = alloc.dupe(u8, w.relPath()) catch "?";
        return .{ .fail = kind, .path = p, .detail = detail };
    }

    /// Scan one `.lean` file open as `file` (consumed). Null = clean.
    fn scanFile(w: *Walker, file: std.Io.File) ?Scan {
        defer file.close(g_io);
        const st = file.stat(g_io) catch return w.fail(.inconclusive, "cannot stat source file");
        if (st.kind != .file) return w.fail(.inconclusive, "not a regular file");
        if (st.size >= LAKE_MAX_FILE) return w.fail(.inconclusive, "file too large to scan");
        const data = readStreamCap(file, LAKE_MAX_FILE);
        defer alloc.free(data);
        if (data.len >= LAKE_MAX_FILE) return w.fail(.inconclusive, "file too large to scan");
        if (proofHole(.lean, data)) |tok| return w.fail(.hole, tok);
        return null;
    }

    /// Walk the directory open as `dir` (consumed). Null = clean.
    fn walkDir(w: *Walker, dir: std.Io.Dir, depth: usize) ?Scan {
        defer dir.close(g_io);
        if (depth > LAKE_MAX_DEPTH) return w.fail(.inconclusive, "directory nesting too deep (symlink cycle?)");
        var it = dir.iterate();
        while (it.next(g_io) catch return w.fail(.inconclusive, "cannot list directory")) |entry| {
            const name = entry.name;
            if (std.mem.eql(u8, name, ".lake") or std.mem.eql(u8, name, ".git")) continue;

            w.visits += 1;
            if (w.visits > LAKE_MAX_VISITS) return w.fail(.inconclusive, "too many entries (symlink cycle?)");
            const saved = w.rel_len;
            defer w.rel_len = saved;
            if (!w.push(name)) return w.fail(.inconclusive, "path too long");

            // Follow symlinks (lake does), but never open a FIFO/device: stat
            // first and only open regular files. Cycles trip the depth/visit
            // caps and fail closed.
            const st = dir.statFile(g_io, name, .{ .follow_symlinks = true }) catch {
                if (std.mem.endsWith(u8, name, ".lean")) return w.fail(.inconclusive, "cannot read source file");
                continue;
            };
            if (st.kind == .directory) {
                const sub = dir.openDir(g_io, name, .{ .iterate = true }) catch return w.fail(.inconclusive, "cannot open directory");
                if (w.walkDir(sub, depth + 1)) |s| return s;
                continue;
            }
            if (!std.mem.endsWith(u8, name, ".lean")) continue;
            if (st.kind != .file) return w.fail(.inconclusive, "not a regular file");
            const file = dir.openFile(g_io, name, .{ .mode = .read_only, .follow_symlinks = true }) catch return w.fail(.inconclusive, "cannot read source file");
            if (w.scanFile(file)) |s| return s;
        }
        return null;
    }
};

/// Hole-scan every own-source `.lean` under `root`. Null = clean and conclusive.
fn lakeHoleScan(root: []const u8) ?Scan {
    var w = Walker{};
    const dir = std.Io.Dir.cwd().openDir(g_io, root, .{ .iterate = true }) catch return w.fail(.inconclusive, "cannot open project directory");
    return w.walkDir(dir, 0);
}
fn fileExists(dir: []const u8, name: []const u8) bool {
    var buf: [4096]u8 = undefined;
    const full = std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, name }) catch return false;
    return feat.pathExists(g_io, full);
}

/// `verify lake <dir>`: 2 usage / 1 hole-or-inconclusive-or-build-fail /
/// 4 no lake / 0 built.
fn checkLake(init: std.process.Init, dir: []const u8) u8 {
    if (!fileExists(dir, "lakefile.lean") and !fileExists(dir, "lakefile.toml")) {
        var b: [4400]u8 = undefined;
        warn(std.fmt.bufPrint(&b, "verify: lake: '{s}' is not a lake project (no lakefile.lean/lakefile.toml)\n", .{dir}) catch "verify: lake: not a lake project\n");
        return 2;
    }
    // Hole gate before the toolchain check (same order as single-file proofs):
    // a holed project is a definitive fail, never a "no checker" skip.
    if (lakeHoleScan(dir)) |s| {
        var b: [4600]u8 = undefined;
        const msg = switch (s.fail) {
            .hole => std.fmt.bufPrint(&b, "verify: proof hole — {s} contains `{s}`; a proof that admits its goal is not a proof.\n", .{ s.path, s.detail }) catch "verify: proof hole\n",
            .inconclusive => std.fmt.bufPrint(&b, "verify: lake: scan inconclusive — {s}: {s}; refusing to attest.\n", .{ s.path, s.detail }) catch "verify: lake: scan inconclusive\n",
        };
        out(msg);
        return 1;
    }
    if (!onPath(init, "lake")) {
        warn("verify: 'lake' toolchain ('lake') not installed\n");
        return 4;
    }
    // whole-project builds (mathlib) are slow: much longer default than a snippet.
    const r = runCheckerIn(init, &.{ "lake", "build" }, verifyTimeout(init, 1800), dir) orelse {
        warn("verify: compiler spawn failed\n");
        return 2;
    };
    defer alloc.free(r.out);
    const trimmed = std.mem.trim(u8, r.out, " \t\r\n");
    if (trimmed.len > 0) {
        out(trimmed);
        out("\n");
    }
    if (r.code == 124) out("verify: lake build timed out\n");
    if (r.code == 126) out("verify: lake: cannot enter project directory\n");
    return if (r.code == 0) 0 else 1;
}

/// Print the comma-joined names of every language whose checker is installed.
fn printCaps(init: std.process.Init) void {
    var o: std.ArrayListUnmanaged(u8) = .empty;
    defer o.deinit(alloc);
    for (ALL) |l| {
        const sp = spec(l);
        if (!onPath(init, sp.bin)) continue;
        if (o.items.len > 0) o.appendSlice(alloc, ", ") catch {};
        o.appendSlice(alloc, sp.name) catch {};
    }
    if (onPath(init, "lake")) {
        if (o.items.len > 0) o.appendSlice(alloc, ", ") catch {};
        o.appendSlice(alloc, "lake") catch {};
    }
    o.append(alloc, '\n') catch {};
    out(o.items);
}

fn usage() void {
    warn(
        \\verify — compile-check code, or check a PROOF with its assistant.
        \\  verify caps            list installed checkers (compilers + proof oracles)
        \\  verify <lang> < code   check stdin; exit 0 ok / 1 fail / 3 unknown / 4 no checker
        \\  verify lake <dir>      `lake build` a Lean 4 project; its own *.lean (not .lake/)
        \\                         must be hole-free; exit 0 built / 1 hole|fail / 2 no lakefile / 4 no lake
        \\  compilers: zig rust python go c c++ ts js bash
        \\  proof oracles: lean coq kani   (reject `sorry`/`admit` holes; longer timeout)
        \\
    );
}

pub fn main(init: std.process.Init) u8 {
    // Full Init installs a no-op SIGPIPE handler; a filter must die on a closed
    // stdout like every other CLI, so restore the default before doing anything.
    feat.restoreSigpipe();
    g_io = init.io;
    return run(init);
}

fn run(init: std.process.Init) u8 {
    var it = init.minimal.args.iterate();
    _ = it.next(); // argv[0]
    const sub = it.next() orelse {
        usage();
        return 2;
    };

    if (std.mem.eql(u8, sub, "caps") or std.mem.eql(u8, sub, "--caps")) {
        printCaps(init);
        return 0;
    }
    if (std.mem.eql(u8, sub, "-h") or std.mem.eql(u8, sub, "--help") or std.mem.eql(u8, sub, "help")) {
        usage();
        return 0;
    }

    // `lake <dir>`: a whole project on disk, not a snippet on stdin.
    if (std.mem.eql(u8, sub, "lake")) {
        const dir = it.next() orelse {
            usage();
            return 2;
        };
        return checkLake(init, dir);
    }

    // otherwise `sub` is a language tag; code comes on stdin
    const l = detect(sub) orelse {
        var b: [256]u8 = undefined;
        warn(std.fmt.bufPrint(&b, "verify: no checker for language '{s}'\n", .{sub}) catch "verify: unknown language\n");
        return 3; // skip, not a compile failure
    };
    const code = readStreamCap(std.Io.File.stdin(), MAX_IN);
    defer alloc.free(code);
    if (std.mem.trim(u8, code, " \t\r\n").len == 0) {
        warn("verify: no code on stdin\n");
        return 2;
    }
    // Proof-hole gate runs before the toolchain check: a proof that admits its goal
    // is a definitive fail (1), never an ambiguous "no checker" skip — fail closed.
    if (isProof(l)) {
        if (proofHole(l, code)) |tok| {
            var b: [160]u8 = undefined;
            out(std.fmt.bufPrint(&b, "verify: proof hole — contains `{s}`; a proof that admits its goal is not a proof.\n", .{tok}) catch "verify: proof hole\n");
            return 1;
        }
    }
    if (!onPath(init, spec(l).bin)) {
        var b: [256]u8 = undefined;
        warn(std.fmt.bufPrint(&b, "verify: '{s}' toolchain ('{s}') not installed\n", .{ spec(l).name, spec(l).bin }) catch "verify: toolchain missing\n");
        return 4; // known language, checker missing — distinct from an unknown tag (3)
    }
    return check(init, l, code);
}
