//! feat.zig — the primitives every feat was re-implementing.
//!
//! Feats are standalone binaries (`fork + exec + argv + stdio`), and this is a
//! *source* library: sharing it does not touch the process boundary the feat
//! spec rests on. What it removes is the per-feat copy of the same handful of
//! helpers — which is where the conventions drift, because "stdout is data,
//! stderr is diagnostics, one record per line, exit 2 on a usage error, never
//! block an agent on a terminal" was being remembered once per feat instead of
//! written down once.
//!
//! **Primitives only.** No policy, no configuration, no state, no I/O on behalf
//! of a caller that did not ask. A feat that needs a decision makes it itself.
//!
//! **Zero libc.** Zig 0.16 removed `std.posix.getenv` and
//! `std.process.getEnvVarOwned`, which is the only reason several feats linked
//! libc at all; `env` here reads the startup `std.process.Init.environ_map`
//! passed in by the caller, so no `/proc` or libc dependency is needed.
//!
//! ## How a feat uses this
//!
//! Zig 0.16 confines an import to the *root file's own directory tree*, so
//! `@import("../lib/feat.zig")` cannot work — no `..` form does, in any mode
//! (local, `-lc`, `-target x86_64-linux-musl`) or under `zig test`.
//!
//! So each feat carries a relative symlink and imports through it:
//!
//!     feats/<name>/lib/feat.zig -> ../../lib/feat.zig
//!     const feat = @import("lib/feat.zig");
//!
//! Keep the name exactly `lib/feat.zig`: one convention, verifiable at a glance.
//!
//! `build.zig` is the only build site now, so the module form
//! (`-Mroot`/`--dep`) is viable too and would delete the per-feat symlinks. That
//! is a migration to make deliberately, not a prerequisite for anything here.
//!
//! Take the full `std.process.Init` and use `init.io` / `init.gpa` /
//! `init.environ_map`. `init.arena` is the right home for the argv slice, so
//! `toSlice(init.arena.allocator())` is the idiom. `toSlice(init.gpa)` leaks:
//! harmless for a process that is about to exit, but ReleaseSafe's
//! DebugAllocator reports it on every run (stderr noise a caller reads as an
//! error), and in a session feat — which lives for a whole session — it is a
//! leak that actually accumulates.

const std = @import("std");
const builtin = @import("builtin");

/// Exit codes the feat convention pins (feat-spec §5): 0 success, 1 general
/// error, 2 usage error. Feats should not invent others.
pub const EXIT_OK: u8 = 0;
pub const EXIT_FAIL: u8 = 1;
pub const EXIT_USAGE: u8 = 2;

/// The value of environment variable `name` from the startup environment map,
/// or null when unset.
///
/// The returned slice is borrowed from `environ_map` (valid for the process
/// lifetime) and must not be freed. Using `Init.environ_map` avoids `/proc` and
/// libc entirely, so it works on every POSIX target.
pub fn env(environ_map: *const std.process.Environ.Map, name: []const u8) ?[]const u8 {
    if (name.len == 0 or std.mem.indexOfScalar(u8, name, '=') != null) return null;
    return environ_map.get(name);
}

/// Cached stdin lookahead shared by readStdin/slurpStdin so byte-at-a-time
/// protocol readers still issue block reads (#291).
var stdin_cache: [8192]u8 = undefined;
var stdin_pos: usize = 0;
var stdin_len: usize = 0;

/// Everything on stdin, read to EOF. Caller owns the slice.
pub fn slurpStdin(alloc: std.mem.Allocator, io: std.Io) ![]u8 {
    var cap: usize = 8192;
    var buf = try alloc.alloc(u8, cap);
    errdefer alloc.free(buf);
    var len: usize = 0;
    while (stdin_pos < stdin_len) {
        if (len == cap) {
            cap *= 2;
            buf = try alloc.realloc(buf, cap);
        }
        const n = @min(cap - len, stdin_len - stdin_pos);
        @memcpy(buf[len..][0..n], stdin_cache[stdin_pos..][0..n]);
        len += n;
        stdin_pos += n;
    }
    stdin_pos = 0;
    stdin_len = 0;
    while (true) {
        if (len == cap) {
            cap *= 2;
            buf = try alloc.realloc(buf, cap);
        }
        const n = std.Io.File.stdin().readStreaming(io, &.{buf[len..]}) catch 0;
        if (n == 0) break;
        len += n;
    }
    // Return an exact-sized allocation so callers can always `alloc.free(data)`;
    // a shorter sub-slice of an 8192-capacity buffer leaks or corrupts GPA (#261).
    if (len == 0) {
        alloc.free(buf);
        return alloc.dupe(u8, "");
    }
    const exact = try alloc.realloc(buf, len);
    return exact;
}

/// Whether stdin is a terminal.
///
/// A feat that would otherwise read stdin must check this: an agent running it
/// with no pipe and no redirect would otherwise block forever on a prompt
/// nobody can answer. Fail closed — an unreadable stdin is treated as a tty,
/// because "I could not ask" must not become "I blocked".
pub fn stdinIsTty(io: std.Io) bool {
    return std.Io.File.stdin().isTty(io) catch true;
}

/// Whether `fd` is a terminal. Errors read as "not a terminal" (a closed fd, or
/// an fd that is not a tty), which is what a caller asking about an output or an
/// arbitrary descriptor wants.
///
/// Deliberately separate from `stdinIsTty`, which fails *closed*: the two
/// disagree on failure, and that disagreement is the point. A feat about to read
/// stdin must treat "unknown" as a terminal; a feat choosing pager-vs-help on a
/// closed stdin — as `aur` does — must treat it as not one.
pub fn isTty(io: std.Io, fd: std.posix.fd_t) bool {
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    return file.isTty(io) catch false;
}

/// Restore SIGPIPE to its default disposition: die on a closed stdout.
///
/// Full `std.process.Init` installs a no-op SIGPIPE handler, because its io
/// layer reports EPIPE rather than taking the signal. For a CLI filter that is a
/// behaviour change — `feat ... | head -c1` then exits 0 where the same feat
/// built against libc exits 141, and the producer keeps writing into a pipe
/// nobody is reading. Feats are filters, so they want the traditional
/// disposition; call this once at the top of `main`.
pub fn restoreSigpipe() void {
    var dfl: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.DFL },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.PIPE, &dfl, null);
}

/// Write `bytes` to stdout, once. Returns false if the write failed.
pub fn out(io: std.Io, bytes: []const u8) bool {
    std.Io.File.stdout().writeStreamingAll(io, bytes) catch return false;
    return true;
}

/// Write `bytes` to stderr, once. Diagnostics only — never data.
pub fn err(io: std.Io, bytes: []const u8) bool {
    std.Io.File.stderr().writeStreamingAll(io, bytes) catch return false;
    return true;
}

/// `out` with formatting, into a stack buffer. Terse output is the norm;
/// callers that can exceed 4 KiB should use printAlloc instead.
pub fn print(io: std.Io, comptime fmt: []const u8, args: anytype) bool {
    var buf: [4096]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch return false;
    return out(io, s);
}

/// `out` with formatting for arbitrarily large lines (e.g. an 8 KiB bus text).
pub fn printAlloc(alloc: std.mem.Allocator, io: std.Io, comptime fmt: []const u8, args: anytype) bool {
    const s = std.fmt.allocPrint(alloc, fmt, args) catch return false;
    defer alloc.free(s);
    return out(io, s);
}

/// `err` with formatting.
pub fn eprint(io: std.Io, comptime fmt: []const u8, args: anytype) bool {
    var buf: [4096]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch return false;
    return err(io, s);
}

/// Append `s` to `b` as the *contents* of a JSON string: quotes and backslashes
/// escaped, control bytes as `\u00XX`, so the result never contains a raw
/// newline or ESC. Callers add the surrounding quotes.
pub fn jsonEscape(b: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, s: []const u8) !void {
    for (s) |c| switch (c) {
        '"' => try b.appendSlice(alloc, "\\\""),
        '\\' => try b.appendSlice(alloc, "\\\\"),
        '\n' => try b.appendSlice(alloc, "\\n"),
        '\r' => try b.appendSlice(alloc, "\\r"),
        '\t' => try b.appendSlice(alloc, "\\t"),
        // 0x00-0x1F MUST be escaped (RFC 8259). \t \n \r have short forms above;
        // everything else in the range is \u00XX — including 0x08 (\b), which an
        // off-by-one here previously passed through raw and produced invalid JSON.
        0...8, 11, 12, 14...31 => {
            var ub: [8]u8 = undefined;
            try b.appendSlice(alloc, std.fmt.bufPrint(&ub, "\\u{x:0>4}", .{c}) catch "\\u0000");
        },
        else => try b.append(alloc, c),
    };
}

/// Create `path` exclusively and write `bytes` in one go. Returns error.PathAlreadyExists
/// when it exists — which is what makes this an atomic publish: two writers
/// racing produce one winner, never a half-written record or an interleaved one.
/// A caller that needs uniqueness in the name supplies it.
pub fn publish(io: std.Io, path: []const u8, bytes: []const u8) !void {
    const file = try std.Io.Dir.createFileAbsolute(io, path, .{
        .exclusive = true,
        .permissions = .fromMode(0o600),
    });
    var complete = false;
    defer if (!complete) std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
    complete = true;
}

/// A whole file, with a default cap so no caller has to pick one.
pub fn readFile(alloc: std.mem.Allocator, io: std.Io, path: []const u8, limit: usize) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(limit));
}

/// Write `bytes` to `path`, creating or truncating it with `mode`.
/// Returns false on any failure (callers report the failure themselves).
pub fn writeFileMode(io: std.Io, path: []const u8, bytes: []const u8, mode: std.posix.mode_t) bool {
    const file = std.Io.Dir.cwd().createFile(io, path, .{
        .truncate = true,
        .permissions = .fromMode(mode),
    }) catch return false;
    defer file.close(io);
    file.writeStreamingAll(io, bytes) catch return false;
    return true;
}

/// Append `bytes` to `path`, creating it with `mode` when absent.
pub fn appendFile(io: std.Io, path: []const u8, bytes: []const u8, mode: std.posix.mode_t) bool {
    // O_APPEND makes seek-to-end + write atomic across concurrent appenders;
    // reading length and using positional writes raced (#265).
    const fd = std.posix.openat(std.posix.AT.FDCWD, path, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .APPEND = true,
        .CLOEXEC = true,
    }, mode) catch return false;
    const file = std.Io.File{ .handle = fd, .flags = .{ .nonblocking = false } };
    defer file.close(io);
    file.writeStreamingAll(io, bytes) catch return false;
    return true;
}

/// Create `path` and any missing parents, using 0700 for new components.
/// Failures (already existing, unwritable) are ignored, matching the callers
/// that report a later stage failure themselves.
pub fn ensureDir(io: std.Io, path: []const u8) void {
    _ = std.Io.Dir.cwd().createDirPathStatus(io, path, .fromMode(0o700)) catch .existed;
}

/// Remove a file or symlink, ignoring failure. Accepts absolute or relative paths.
pub fn unlink(io: std.Io, path: []const u8) void {
    if (std.fs.path.isAbsolute(path)) {
        std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    } else {
        std.Io.Dir.cwd().deleteFile(io, path) catch {};
    }
}

/// Resolve a sibling feat binary using the shell's roots: ZISH_FEAT_PATH,
/// ~/.zish/feats, <prefix>/share/pzish/feats (from PATH) and PATH itself.
/// Caller owns the returned path (#255).
pub fn resolveFeatBin(io: std.Io, env_map: *const std.process.Environ.Map, alloc: std.mem.Allocator, name: []const u8) ?[]u8 {
    var roots: [3]?[]u8 = .{ null, null, null };
    defer for (&roots) |r| if (r) |v| alloc.free(v);
    if (env(env_map, "ZISH_FEAT_PATH")) |p| roots[0] = alloc.dupe(u8, p) catch null;
    if (env(env_map, "HOME")) |h| roots[1] = std.fmt.allocPrint(alloc, "{s}/.zish/feats", .{h}) catch null;
    if (env(env_map, "PATH")) |path_env| {
        var it = std.mem.splitScalar(u8, path_env, ':');
        while (it.next()) |dir| {
            if (std.mem.endsWith(u8, dir, "/bin")) {
                roots[2] = std.fmt.allocPrint(alloc, "{s}/../share/pzish/feats", .{dir}) catch null;
                break;
            }
        }
    }
    for (roots) |ro| {
        const root = ro orelse continue;
        for ([_][]const u8{ "standard", "extra" }) |tier| {
            const cand = std.fmt.allocPrint(alloc, "{s}/{s}/{s}/bin/{s}", .{ root, tier, name, name }) catch continue;
            if (pathExecutable(io, cand)) return cand;
            alloc.free(cand);
        }
    }
    if (env(env_map, "PATH")) |path_env| {
        var it = std.mem.splitScalar(u8, path_env, ':');
        while (it.next()) |dir| {
            const cand = std.fmt.allocPrint(alloc, "{s}/{s}", .{ if (dir.len == 0) "." else dir, name }) catch continue;
            if (pathExecutable(io, cand)) return cand;
            alloc.free(cand);
        }
    }
    return null;
}

/// Remove a file tree (e.g. a compiler output directory), ignoring failure.
pub fn removeTree(io: std.Io, path: []const u8) void {
    std.Io.Dir.cwd().deleteTree(io, path) catch {};
}

/// chmod `path` to `mode`. Returns false on failure.
pub fn chmodPath(io: std.Io, path: []const u8, mode: std.posix.mode_t) bool {
    std.Io.Dir.cwd().setFilePermissions(io, path, .fromMode(mode), .{}) catch return false;
    return true;
}

/// Rename `old_path` to `new_path`. Returns false on failure.
pub fn renamePath(io: std.Io, old_path: []const u8, new_path: []const u8) bool {
    if (std.fs.path.isAbsolute(old_path) and std.fs.path.isAbsolute(new_path)) {
        std.Io.Dir.renameAbsolute(old_path, new_path, io) catch return false;
    } else {
        std.Io.Dir.cwd().rename(old_path, .cwd(), new_path, io) catch return false;
    }
    return true;
}

pub fn pathExists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

pub fn pathExecutable(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{ .execute = true }) catch return false;
    return true;
}

/// Create an exclusive temp file under the system temp directory, open for
/// read/write, and unlink it immediately so the descriptor keeps the inode
/// alive without leaving an on-disk artifact. Null on failure.
pub fn openUnlinkedTemp(io: std.Io, tag: []const u8) ?std.Io.File {
    var attempt: usize = 0;
    while (attempt < 8) : (attempt += 1) {
        var hex_buf: [16]u8 = undefined;
        const hex = randomHex(io, &hex_buf) orelse return null;
        var path_buf: [256]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "/tmp/.pzish-{s}-{s}", .{ tag, hex }) catch return null;
        const file = std.Io.Dir.cwd().createFile(io, path, .{
            .read = true,
            .exclusive = true,
            .truncate = true,
            .permissions = .fromMode(0o600),
        }) catch continue;
        std.Io.Dir.deleteFileAbsolute(io, path) catch {
            file.close(io);
            return null;
        };
        return file;
    }
    return null;
}

/// Current process id, through the target's POSIX system bindings.
pub fn currentPid() i32 {
    return @intCast(std.posix.system.getpid());
}

pub const RunCaptureOptions = struct {
    /// Bytes fed to the child's stdin (through an unlinked temp file, so a
    /// large input cannot deadlock against captured output). Null inherits
    /// the parent's stdin.
    stdin: ?[]const u8 = null,
    /// Fold stderr into `out` after stdout (compiler diagnostics and the like).
    merge_err: bool = false,
    cap: usize = 16 * 1024 * 1024,
};

pub const RunCaptureResult = struct { out: []u8, code: u8 };

/// Spawn `argv`, capture stdout (and optionally merge stderr), wait, and
/// return the output plus a shell-shaped exit code (128 when signalled).
/// Null on spawn/plumbing failure or output over `cap`.
pub fn runCapture(io: std.Io, alloc: std.mem.Allocator, argv: []const []const u8, opts: RunCaptureOptions) ?RunCaptureResult {
    var in_file: ?std.Io.File = null;
    if (opts.stdin) |data| {
        const f = openUnlinkedTemp(io, "stdin") orelse return null;
        f.writePositionalAll(io, data, 0) catch {
            f.close(io);
            return null;
        };
        in_file = f;
    }
    defer if (in_file) |f| f.close(io);

    var child = std.process.spawn(io, .{
        .argv = argv,
        .stdin = if (in_file) |f| .{ .file = f } else .inherit,
        .stdout = .pipe,
        .stderr = if (opts.merge_err) .pipe else .inherit,
    }) catch return null;
    if (in_file) |f| {
        f.close(io);
        in_file = null;
    }
    var safe_kill = true;
    defer if (safe_kill) child.kill(io);

    var streams: std.Io.File.MultiReader.Buffer(2) = undefined;
    var mr: std.Io.File.MultiReader = undefined;
    var files: [2]std.Io.File = undefined;
    files[0] = child.stdout.?;
    var nstreams: usize = 1;
    if (opts.merge_err) {
        files[1] = child.stderr.?;
        nstreams = 2;
    }
    const streams_ptr = streams.toStreams();
    streams_ptr.len = @intCast(nstreams);
    mr.init(alloc, io, streams_ptr, files[0..nstreams]);
    defer mr.deinit();

    var overflow = false;
    while (true) {
        mr.fill(1, .none) catch |e| switch (e) {
            error.EndOfStream => break,
            else => return null,
        };
        if (mr.reader(0).buffered().len > opts.cap) {
            overflow = true;
            break;
        }
        if (nstreams == 2 and mr.reader(1).buffered().len > opts.cap) {
            overflow = true;
            break;
        }
    }
    if (overflow) return null;
    mr.checkAnyError() catch return null;

    const out0 = mr.toOwnedSlice(0) catch return null;
    var out1: []u8 = &.{};
    if (nstreams == 2) {
        out1 = mr.toOwnedSlice(1) catch {
            alloc.free(out0);
            return null;
        };
    }
    const term = child.wait(io) catch {
        alloc.free(out0);
        if (nstreams == 2) alloc.free(out1);
        return null;
    };
    safe_kill = false;
    const code: u8 = switch (term) {
        .exited => |c| c,
        else => 128,
    };
    if (opts.merge_err) {
        const combined = alloc.alloc(u8, out0.len + out1.len) catch {
            alloc.free(out0);
            alloc.free(out1);
            return null;
        };
        @memcpy(combined[0..out0.len], out0);
        @memcpy(combined[out0.len..], out1);
        alloc.free(out0);
        alloc.free(out1);
        return .{ .out = combined, .code = code };
    }
    return .{ .out = out0, .code = code };
}

/// Write to an arbitrary file descriptor through Io (used by feats' terse
/// output helpers that used to call the raw write syscall).
pub fn writeFd(io: std.Io, fd: std.posix.fd_t, bytes: []const u8) bool {
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    file.writeStreamingAll(io, bytes) catch return false;
    return true;
}

/// Read up to `buf.len` bytes from stdin; 0 on EOF/error.
pub fn readStdin(io: std.Io, buf: []u8) usize {
    if (buf.len == 0) return 0;
    if (stdin_pos < stdin_len) {
        const n = @min(buf.len, stdin_len - stdin_pos);
        @memcpy(buf[0..n], stdin_cache[stdin_pos..][0..n]);
        stdin_pos += n;
        return n;
    }
    if (buf.len >= stdin_cache.len) return std.Io.File.stdin().readStreaming(io, &.{buf}) catch 0;
    const got = std.Io.File.stdin().readStreaming(io, &.{stdin_cache[0..]}) catch 0;
    if (got == 0) return 0;
    stdin_pos = 0;
    stdin_len = got;
    const n = @min(buf.len, got);
    @memcpy(buf[0..n], stdin_cache[0..n]);
    stdin_pos = n;
    return n;
}

/// Milliseconds on the non-suspending monotonic clock (for deadlines/durations).
pub fn monotonicMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Clock.now(.awake, io).nanoseconds, std.time.ns_per_ms));
}

/// Milliseconds since the Unix epoch (for timestamps).
pub fn realMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Clock.now(.real, io).nanoseconds, std.time.ns_per_ms));
}

/// Seconds since the Unix epoch.
pub fn realSeconds(io: std.Io) i64 {
    return @intCast(@divFloor(std.Io.Clock.now(.real, io).nanoseconds, std.time.ns_per_s));
}

pub fn sleepMs(io: std.Io, ms: u64) void {
    const dur: std.Io.Clock.Duration = .{
        .raw = .fromMilliseconds(@intCast(ms)),
        .clock = .awake,
    };
    dur.sleep(io) catch {};
}

/// Fill `buf` with lowercase hex from fresh secure random bytes. Null on
/// entropy failure or when `buf` is too small (16 chars needed).
pub fn randomHex(io: std.Io, buf: []u8) ?[]const u8 {
    var rnd: [8]u8 = undefined;
    std.Io.randomSecure(io, &rnd) catch return null;
    const hex = std.fmt.bytesToHex(rnd, .lower);
    if (buf.len < hex.len) return null;
    @memcpy(buf[0..hex.len], &hex);
    return buf[0..hex.len];
}

/// Create a fresh exclusive file under the system temp directory with `mode`
/// and write `bytes` to it; returns the path in `buf`. Caller unlinks it.
pub fn writeTempFile(io: std.Io, buf: []u8, tag: []const u8, bytes: []const u8, mode: std.posix.mode_t) ?[]const u8 {
    var attempt: usize = 0;
    while (attempt < 4) : (attempt += 1) {
        var hex_buf: [16]u8 = undefined;
        const hex = randomHex(io, &hex_buf) orelse return null;
        const path = std.fmt.bufPrint(buf, "/tmp/.pzish-{s}-{s}", .{ tag, hex }) catch return null;
        const file = std.Io.Dir.cwd().createFile(io, path, .{
            .exclusive = true,
            .truncate = true,
            .permissions = .fromMode(mode),
        }) catch |e| switch (e) {
            error.PathAlreadyExists => continue,
            else => return null,
        };
        defer file.close(io);
        file.writeStreamingAll(io, bytes) catch {
            std.Io.Dir.cwd().deleteFile(io, path) catch {};
            return null;
        };
        return path;
    }
    return null;
}

/// Ownership/mode/type view used by feats that enforce key/socket safety.
/// std.Io.File.Stat deliberately omits uid, so the platform stat shim lives
/// here: the std.posix Linux backend is used on libc-free Linux builds, and the
/// target libc binding elsewhere.
pub const StatInfo = struct {
    kind: std.Io.File.Kind,
    mode: u32,
    uid: u32,
    size: u64,
};

fn kindFromMode(mode: u32) std.Io.File.Kind {
    return switch (mode & std.posix.S.IFMT) {
        std.posix.S.IFBLK => .block_device,
        std.posix.S.IFCHR => .character_device,
        std.posix.S.IFDIR => .directory,
        std.posix.S.IFIFO => .named_pipe,
        std.posix.S.IFLNK => .sym_link,
        std.posix.S.IFREG => .file,
        std.posix.S.IFSOCK => .unix_domain_socket,
        else => .unknown,
    };
}

pub fn currentUid() u32 {
    if (builtin.os.tag == .linux) return @intCast(std.posix.system.getuid());
    return @intCast(std.c.getuid());
}

/// lstat/stat a path (follow=false does not follow symlinks). Null on any
/// stat failure.
pub fn statPath(path: []const u8, follow: bool) ?StatInfo {
    var z: [std.fs.max_path_bytes]u8 = undefined;
    if (path.len >= z.len) return null;
    @memcpy(z[0..path.len], path);
    z[path.len] = 0;
    const pz: [*:0]const u8 = @ptrCast(&z);
    if (builtin.os.tag == .linux) {
        const sys = std.posix.system;
        var st: sys.Statx = undefined;
        const mask: sys.STATX = .{ .TYPE = true, .MODE = true, .UID = true, .SIZE = true };
        const flags: u32 = if (follow) 0 else sys.AT.SYMLINK_NOFOLLOW;
        if (@as(isize, @bitCast(sys.statx(sys.AT.FDCWD, pz, flags, mask, &st))) != 0) return null;
        return .{ .kind = kindFromMode(st.mode), .mode = st.mode, .uid = st.uid, .size = st.size };
    }
    var st: std.c.Stat = undefined;
    const flags: u32 = if (follow) 0 else @intCast(std.c.AT.SYMLINK_NOFOLLOW);
    if (std.c.fstatat(std.c.AT.FDCWD, pz, &st, flags) != 0) return null;
    const mode: u32 = @intCast(st.mode);
    return .{ .kind = kindFromMode(mode), .mode = mode, .uid = @intCast(st.uid), .size = @intCast(st.size) };
}

/// fstat an open file. Null on failure.
pub fn statFile(file: std.Io.File) ?StatInfo {
    if (builtin.os.tag == .linux) {
        const sys = std.posix.system;
        var st: sys.Statx = undefined;
        const mask: sys.STATX = .{ .TYPE = true, .MODE = true, .UID = true, .SIZE = true };
        if (@as(isize, @bitCast(sys.statx(file.handle, "", sys.AT.EMPTY_PATH, mask, &st))) != 0) return null;
        return .{ .kind = kindFromMode(st.mode), .mode = st.mode, .uid = st.uid, .size = st.size };
    }
    var st: std.c.Stat = undefined;
    if (std.c.fstat(file.handle, &st) != 0) return null;
    const mode: u32 = @intCast(st.mode);
    return .{ .kind = kindFromMode(mode), .mode = mode, .uid = @intCast(st.uid), .size = @intCast(st.size) };
}

// ---------------------------------------------------------------------------
// feat data files — a grading rubric, a persona sheet: prompt data a feat
// behaves by. It belongs to the feat that reads it (one consumer), and it is
// COMPILED IN for the same reason the shared library is: it must be present
// wherever the feat is.
//
// A file staged beside the binary instead has to be re-delivered by every
// packager — `make feats`, the AUR recipe, the dist tarballs, `gf install` — and
// the one that forgets hands out a feat that installs, runs, and cannot do its
// job. The binary is the artifact, so the data rides in it.
//
// Customizing is a separate concern with its own two owners below: an explicit
// directory (ZISH_RUBRIC_DIR) or the user's own copy (~/.zish/rubrics). Both are
// checked before the compiled-in default.
// ---------------------------------------------------------------------------

/// Cap on a rubric read. These are prompt sheets of a few KB.
const RUBRIC_CAP = 64 * 1024;

/// The rubric named `name` (`"lenses.toml"`), as bytes the caller owns.
///
///   `$ZISH_RUBRIC_DIR/<name>`    an explicit override. When set it is the ONLY
///                                place searched, so a miss is a miss.
///   `$HOME/.zish/rubrics/<name>` the user's own copy, overriding the default
///                                the same way a user feat shadows a shipped one.
///   `default_bytes`              what this feat compiled in.
///
/// Null only when an explicit ZISH_RUBRIC_DIR is set and lacks the file.
/// Otherwise a feat always has its data: the bad state — installed without it —
/// is unrepresentable rather than defended against by staging discipline.
pub fn rubric(
    alloc: std.mem.Allocator,
    environ_map: *const std.process.Environ.Map,
    io: std.Io,
    name: []const u8,
    default_bytes: []const u8,
) ?[]u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (env(environ_map, "ZISH_RUBRIC_DIR")) |d| {
        const p = std.fmt.bufPrint(&buf, "{s}/{s}", .{ d, name }) catch return null;
        return readFile(alloc, io, p, RUBRIC_CAP) catch null;
    }
    if (env(environ_map, "HOME")) |home| {
        if (std.fmt.bufPrint(&buf, "{s}/.zish/rubrics/{s}", .{ home, name })) |p| {
            if (readFile(alloc, io, p, RUBRIC_CAP)) |bytes| return bytes else |_| {}
        } else |_| {}
    }
    return alloc.dupe(u8, default_bytes) catch null;
}

/// Write `bytes` to a fresh 0600 file under `$HOME/.zish` and return its path
/// (into `buf`), for handing to a child that takes a PATH rather than stdin —
/// the shape `aur` already uses for the message it hands to ssh-keygen. The
/// caller unlinks it with `unlink(io, path)`. Null when HOME is unset or the
/// file cannot be created.
///
/// O_EXCL, so a pre-planted name is refused rather than written through; the
/// name carries fresh random bytes to make a collision (or pre-planting) a
/// non-issue. The shared state directory is the private one feats already keep
/// their ledgers in.
pub fn spillTemp(environ_map: *const std.process.Environ.Map, io: std.Io, buf: []u8, tag: []const u8, bytes: []const u8) ?[]const u8 {
    const home = env(environ_map, "HOME") orelse return null;
    var dbuf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = std.fmt.bufPrint(&dbuf, "{s}/.zish", .{home}) catch return null;
    _ = std.Io.Dir.cwd().createDirPathStatus(io, dir, .fromMode(0o700)) catch .existed;

    var attempt: usize = 0;
    while (attempt < 4) : (attempt += 1) {
        var rnd: [8]u8 = undefined;
        std.Io.randomSecure(io, &rnd) catch return null;
        const hex = std.fmt.bytesToHex(rnd, .lower);
        const p = std.fmt.bufPrint(buf, "{s}/.{s}-{s}", .{ dir, tag, hex }) catch return null;
        publish(io, p, bytes) catch |e| switch (e) {
            error.PathAlreadyExists => continue,
            else => return null,
        };
        return p;
    }
    return null;
}

test "env reads the startup environment map" {
    var map = std.process.Environ.Map.init(std.testing.allocator);
    defer map.deinit();
    try map.put("ZISH_FEAT_TEST", "hello");
    try map.put("ZISH_FEAT_EMPTY", "");

    try std.testing.expectEqualStrings("hello", env(&map, "ZISH_FEAT_TEST").?);
    try std.testing.expectEqualStrings("", env(&map, "ZISH_FEAT_EMPTY").?);
    try std.testing.expect(env(&map, "ZISH_FEAT_MISSING") == null);
    try std.testing.expect(env(&map, "") == null);
    try std.testing.expect(env(&map, "A=B") == null);
}

test "isTty rejects non-terminals; spillTemp, rubric, unlink round-trip" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    const devnull = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{});
    defer devnull.close(io);
    try std.testing.expect(!isTty(io, devnull.handle));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.process.currentPath(io, &cwd_buf);
    var home_buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = try std.fmt.bufPrint(&home_buf, "{s}/.zig-cache/tmp/{s}", .{ cwd_buf[0..cwd_len], tmp.sub_path[0..] });

    var map = std.process.Environ.Map.init(alloc);
    defer map.deinit();
    try map.put("HOME", home);

    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const spilled = spillTemp(&map, io, &pbuf, "feat-test", "secret-bytes") orelse return error.TestUnexpectedResult;
    const got = try readFile(alloc, io, spilled, 64);
    defer alloc.free(got);
    try std.testing.expectEqualStrings("secret-bytes", got);
    unlink(io, spilled);
    try std.testing.expectError(error.FileNotFound, readFile(alloc, io, spilled, 64));

    var rdir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const rdir = try std.fmt.bufPrint(&rdir_buf, "{s}/.zish/rubrics", .{home});
    try std.Io.Dir.cwd().createDirPath(io, rdir);
    var rpath_buf: [std.fs.max_path_bytes]u8 = undefined;
    const rpath = try std.fmt.bufPrint(&rpath_buf, "{s}/lenses.toml", .{rdir});
    try publish(io, rpath, "override-rubric");
    try map.put("ZISH_RUBRIC_DIR", rdir);

    const r = rubric(alloc, &map, io, "lenses.toml", "default-rubric") orelse return error.TestUnexpectedResult;
    defer alloc.free(r);
    try std.testing.expectEqualStrings("override-rubric", r);
    try std.testing.expect(rubric(alloc, &map, io, "missing.toml", "default-rubric") == null);
}

test "jsonEscape escapes control bytes and keeps ownership with the caller (#266)" {
    const a = std.testing.allocator;
    var b: std.ArrayListUnmanaged(u8) = .empty;
    defer b.deinit(a);
    try jsonEscape(&b, a, "a\"b\\c\t\n\x01d");
    const expected = "a\\\"b\\\\c\\t\\n\\u0001d";
    try std.testing.expectEqualStrings(expected, b.items);
    const owned = try b.toOwnedSlice(a);
    defer a.free(owned);
    try std.testing.expectEqualStrings(expected, owned);
}
