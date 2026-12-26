//! Structured session trace — one JSON record per top-level command.
//!
//! A harness driving pzish should never have to parse ANSI escapes, prompt
//! redraws or history replay to find out what happened. It opens a file
//! descriptor, and pzish writes it a machine-readable record per command:
//!
//!     pzish -c 'make test' 3>trace.jsonl
//!     {"ts":1785303570123,"cmd":"make test","cwd":"/src","exit":0,"ms":842,"sandbox":"none"}
//!
//! Design notes
//!
//! **Off unless asked for.** The trace fd is probed once at startup with
//! fstat. If it is not open, every call here is a branch on a bool. There is
//! no config file, no flag, and nothing to disable — a harness that wants the
//! trace opens the fd, and one that doesn't, doesn't.
//!
//! **A separate fd, never stdout.** stdout belongs to the command being run.
//! Multiplexing structured data onto it is exactly the ANSI-soup problem this
//! exists to avoid.
//!
//! **Top-level commands only.** `executeCommand` recurses for command
//! substitution and PROMPT_COMMAND; recording those would bury the command the
//! user or agent actually ran under its own internals. The caller gates
//! recording on `exec_depth == 0`.
//!
//! **Best-effort.** A failed write is dropped. The trace must never be able to
//! break or block the shell — if the harness stops reading, the shell keeps
//! working.
//!
//! Not recorded yet: bytes written to stdout/stderr. Counting them means
//! interposing on the command's output, which changes isatty() answers and
//! breaks interactive programs. That needs a real pty story, not a byte
//! counter, so it is deliberately absent rather than half-done.

const std = @import("std");
const compat = @import("compat.zig");

/// Default descriptor. 3 is the first fd past stdio, and the conventional
/// "extra channel" a parent opens for a child. Override with ZISH_TRACE_FD.
const default_fd: i32 = 3;

var trace_fd: ?i32 = null;
var probed = false;

/// The restriction profile in force, stamped into every record so a harness
/// can read what containment applied rather than assume it. Set once from
/// main, after the sandbox is applied, so the value in the trace reflects what
/// the kernel actually enforced — not merely what was asked for. A short
/// static string; never attacker-controlled.
var sandbox_label: []const u8 = "none";

/// Record which profile was enforced. Call after the sandbox is applied.
pub fn setSandbox(label: []const u8) void {
    sandbox_label = label;
}

/// Probe for a trace descriptor. Call once, from main, before anything runs.
pub fn init() void {
    if (probed) return;
    probed = true;

    var fd: i32 = default_fd;
    if (compat.posix.getenv("ZISH_TRACE_FD")) |s| {
        fd = std.fmt.parseInt(i32, s, 10) catch return;
        // Refusing stdio here is not paranoia: `ZISH_TRACE_FD=1` would
        // interleave JSON into the command's own output, which is precisely
        // the failure this module exists to prevent.
        if (fd <= 2) return;
    }

    // fstat fails with EBADF when the descriptor was never opened, which is
    // the common case — no harness, no trace.
    _ = compat.posix.fstat(fd) catch return;

    // Move the trace channel out of reach of the commands we run.
    //
    // The trace is pzish's private report to whoever launched it. Left on the
    // inherited descriptor it would be a shared, forgeable channel: every
    // forked child inherits fd 3, so `echo … >&3` from any command — or from
    // an agent pzish is wrapping — writes a record the operator will parse as
    // pzish's own. A harness that trusts the trace to know what ran could be
    // fed a clean-looking session over a dirty one.
    //
    // Duplicate it to a high descriptor with close-on-exec and drop the low
    // one. pzish writes records from its own process (no exec between fork and
    // these writes never run in a child), so CLOEXEC does not affect them; a
    // child, which reaches the channel only across exec, now cannot. The old
    // number is freed for the child's own use.
    if (compat.posix.dupHighCloexec(@intCast(fd))) |high| {
        _ = compat.posix.close(fd);
        // Never block the shell if the trace reader stops draining, and never
        // die from SIGPIPE if it closes fd 3 (#136).
        const flags_raw = std.posix.system.fcntl(high, compat.posix.F.GETFL, @as(usize, 0));
        const flags: usize = if (@TypeOf(flags_raw) == c_int) @intCast(flags_raw) else flags_raw;
        const NONBLOCK: usize = @as(u32, @bitCast(compat.posix.O{ .NONBLOCK = true }));
        _ = std.posix.system.fcntl(high, compat.posix.F.SETFL, flags | NONBLOCK);
        trace_fd = high;
    } else |_| {
        // Could not relocate it (out of descriptors, or no available dup-with-
        // CLOEXEC primitive). Fail closed: close the low descriptor so no
        // child can inherit it, and disable tracing (#136).
        _ = compat.posix.close(fd);
        return;
    }
}

pub fn enabled() bool {
    return trace_fd != null;
}

/// The private high descriptor holding the trace channel, if any. User
/// redirections must never be allowed to duplicate onto or from it (#136).
pub fn protectedFd() ?i32 {
    return trace_fd;
}

/// Append `s` to `out` as the body of a JSON string (no surrounding quotes).
///
/// Command lines are arbitrary bytes, not guaranteed UTF-8, so anything that
/// would produce invalid JSON is replaced rather than passed through: a
/// harness parsing this must never hit a decode error because someone typed a
/// stray 0x80.
pub fn escapeJson(out: anytype, alloc: std.mem.Allocator, s: []const u8) !void {
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        switch (c) {
            '"' => {
                try out.appendSlice(alloc, "\\\"");
                i += 1;
                continue;
            },
            '\\' => {
                try out.appendSlice(alloc, "\\\\");
                i += 1;
                continue;
            },
            '\n' => {
                try out.appendSlice(alloc, "\\n");
                i += 1;
                continue;
            },
            '\r' => {
                try out.appendSlice(alloc, "\\r");
                i += 1;
                continue;
            },
            '\t' => {
                try out.appendSlice(alloc, "\\t");
                i += 1;
                continue;
            },
            else => {},
        }
        // C0 controls, DEL, and UTF-8 encoded C1 controls (U+0080..U+009F,
        // e.g. raw CSI/OSC from an untrusted transcript) must be escaped.
        if (c < 0x20 or c == 0x7f) {
            var buf: [6]u8 = undefined;
            const esc = std.fmt.bufPrint(&buf, "\\u{x:0>4}", .{c}) catch continue;
            try out.appendSlice(alloc, esc);
            i += 1;
            continue;
        }
        if (c < 0x80) {
            try out.append(alloc, c);
            i += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(c) catch {
            try out.appendSlice(alloc, "\u{FFFD}");
            i += 1;
            continue;
        };
        if (i + seq_len > s.len) {
            try out.appendSlice(alloc, "\u{FFFD}");
            i += 1;
            continue;
        }
        const cp = std.unicode.utf8Decode(s[i .. i + seq_len]) catch {
            try out.appendSlice(alloc, "\u{FFFD}");
            i += 1;
            continue;
        };
        if (cp >= 0x80 and cp <= 0x9f) {
            var buf: [6]u8 = undefined;
            const esc = std.fmt.bufPrint(&buf, "\\u{x:0>4}", .{cp}) catch continue;
            try out.appendSlice(alloc, esc);
        } else {
            try out.appendSlice(alloc, s[i .. i + seq_len]);
        }
        i += seq_len;
    }
}

/// Fixed-buffer RFC 8259 escaping, bounded by `buf.len` (for log lines).
pub fn escapeJsonFixed(buf: []u8, start: usize, s: []const u8) usize {
    var pos = start;
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        const esc: []const u8 = switch (c) {
            '"' => "\\\"",
            '\\' => "\\\\",
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            else => "",
        };
        if (esc.len > 0) {
            if (pos + esc.len > buf.len) break;
            @memcpy(buf[pos..][0..esc.len], esc);
            pos += esc.len;
            i += 1;
            continue;
        }
        var cp: u21 = c;
        var seq_len: usize = 1;
        if (c >= 0x80) {
            seq_len = std.unicode.utf8ByteSequenceLength(c) catch 0;
            if (seq_len == 0 or i + seq_len > s.len) {
                seq_len = 1;
                cp = 0xfffd;
            } else if (std.unicode.utf8Decode(s[i .. i + seq_len])) |decoded| {
                cp = decoded;
            } else |_| {
                seq_len = 1;
                cp = 0xfffd;
            }
        }
        if (cp < 0x20 or cp == 0x7f or (cp >= 0x80 and cp <= 0x9f)) {
            if (pos + 6 > buf.len) break;
            const hex = "0123456789abcdef";
            buf[pos] = '\\';
            buf[pos + 1] = 'u';
            buf[pos + 2] = '0';
            buf[pos + 3] = '0';
            buf[pos + 4] = hex[(cp >> 4) & 0xf];
            buf[pos + 5] = hex[cp & 0xf];
            pos += 6;
        } else if (cp == 0xfffd and seq_len == 1) {
            const repl = "\u{FFFD}";
            if (pos + repl.len > buf.len) break;
            @memcpy(buf[pos..][0..repl.len], repl);
            pos += repl.len;
        } else {
            if (pos + seq_len > buf.len) break;
            @memcpy(buf[pos..][0..seq_len], s[i .. i + seq_len]);
            pos += seq_len;
        }
        i += seq_len;
    }
    return pos;
}

/// Write one record. Silently does nothing when tracing is off.
pub fn record(
    alloc: std.mem.Allocator,
    cmd: []const u8,
    cwd: []const u8,
    exit_code: u8,
    start_ms: i64,
    end_ms: i64,
) void {
    const fd = trace_fd orelse return;

    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(alloc);

    var num: [24]u8 = undefined;
    const int = struct {
        fn put(l: *std.ArrayList(u8), a: std.mem.Allocator, b: []u8, v: i64) !void {
            try l.appendSlice(a, std.fmt.bufPrint(b, "{d}", .{v}) catch "0");
        }
    }.put;

    line.appendSlice(alloc, "{\"ts\":") catch return;
    int(&line, alloc, &num, start_ms) catch return;
    line.appendSlice(alloc, ",\"cmd\":\"") catch return;
    escapeJson(&line, alloc, cmd) catch return;
    line.appendSlice(alloc, "\",\"cwd\":\"") catch return;
    escapeJson(&line, alloc, cwd) catch return;
    line.appendSlice(alloc, "\",\"exit\":") catch return;
    int(&line, alloc, &num, exit_code) catch return;
    line.appendSlice(alloc, ",\"ms\":") catch return;
    int(&line, alloc, &num, end_ms - start_ms) catch return;
    // A fixed enum of profile names — never attacker input — so it needs no
    // escaping. A harness diffs this against what it requested to confirm the
    // session it launched is the one it is reading.
    line.appendSlice(alloc, ",\"sandbox\":\"") catch return;
    line.appendSlice(alloc, sandbox_label) catch return;
    line.appendSlice(alloc, "\"}\n") catch return;

    // One write per record keeps lines atomic up to PIPE_BUF, so a harness
    // reading concurrently never sees a torn record. Failures are dropped:
    // a dead harness must not take the shell with it.
    const ignore = compat.posix.Sigaction{
        .handler = .{ .handler = compat.posix.SIG.IGN },
        .mask = std.mem.zeroes(compat.posix.sigset_t),
        .flags = 0,
    };
    var old: compat.posix.Sigaction = undefined;
    _ = compat.posix.sigaction(compat.posix.SIG.PIPE, &ignore, &old);
    defer _ = compat.posix.sigaction(compat.posix.SIG.PIPE, &old, null);

    var off: usize = 0;
    while (off < line.items.len) {
        const n = compat.posix.write(fd, line.items[off..]) catch return;
        if (n == 0) return;
        off += n;
    }
}

// ============================================================
// Tests
// ============================================================

test "escapeJson: quotes, backslashes and control bytes" {
    const alloc = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try escapeJson(&out, alloc, "echo \"hi\"\\ \n\t");
    try std.testing.expectEqualStrings("echo \\\"hi\\\"\\\\ \\n\\t", out.items);
}

test "escapeJson: invalid UTF-8 becomes U+FFFD" {
    const alloc = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    // 0x80 is a bare continuation byte — not valid on its own.
    try escapeJson(&out, alloc, "a\x80b");
    try std.testing.expectEqualStrings("a\u{FFFD}b", out.items);
}

test "escapeJson: valid UTF-8 passes through" {
    const alloc = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try escapeJson(&out, alloc, "echo äö→");
    try std.testing.expectEqualStrings("echo äö→", out.items);
}

test "record: no-op when tracing is disabled" {
    // trace_fd is null in the test binary (fd 3 is not a trace sink), so this
    // must not write anywhere or crash.
    record(std.testing.allocator, "echo hi", "/tmp", 0, 100, 142);
}

test "escapeJson escapes C1 controls without corrupting valid UTF-8" {
    const alloc = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try escapeJson(&out, alloc, "ก\u{009b}\xffค");
    try std.testing.expectEqualStrings("ก\\u009b\u{FFFD}ค", out.items);
}
