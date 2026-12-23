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
//! (`-Mroot`/`--dep`) is viable too and would delete the sixteen symlinks. That
//! is a migration to make deliberately, not a prerequisite for anything here.
//!
//! Take the full `std.process.Init` and use `init.io` / `init.gpa`. `init.arena`
//! is the right home for values from `env` — and for the argv slice, so
//! `toSlice(init.arena.allocator())` is the idiom. `toSlice(init.gpa)` leaks:
//! harmless for a process that is about to exit, but ReleaseSafe's
//! DebugAllocator reports it on every run (stderr noise a caller reads as an
//! error), and in a session feat — which lives for a whole session — it is a
//! leak that actually accumulates.

const std = @import("std");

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

/// Everything on stdin, read to EOF. Caller owns the slice.
pub fn slurpStdin(alloc: std.mem.Allocator, io: std.Io) ![]u8 {
    _ = io;
    var cap: usize = 8192;
    var buf = try alloc.alloc(u8, cap);
    errdefer alloc.free(buf);
    var len: usize = 0;
    while (true) {
        if (len == cap) {
            cap *= 2;
            buf = try alloc.realloc(buf, cap);
        }
        const n = try std.posix.read(0, buf[len..]);
        if (n == 0) break;
        len += n;
    }
    return buf[0..len];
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

/// `out` with formatting, into a stack buffer. Terse output is the norm, so a
/// fixed buffer is the right shape; anything longer should be assembled by the
/// caller.
pub fn print(io: std.Io, comptime fmt: []const u8, args: anytype) bool {
    var buf: [4096]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch return false;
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
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
}

/// A whole file, with a default cap so no caller has to pick one.
pub fn readFile(alloc: std.mem.Allocator, io: std.Io, path: []const u8, limit: usize) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(limit));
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

/// Delete `path`, ignoring failure — the other half of `spillTemp`, so the file
/// it hands out has one owner for both ends of its life.
pub fn unlink(io: std.Io, path: []const u8) void {
    std.Io.Dir.deleteFileAbsolute(io, path) catch {};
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
