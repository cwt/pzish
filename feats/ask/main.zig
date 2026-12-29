//! ask — pose a question to the human and BLOCK until they answer in the
//! dashboard (or any client of the ask queue). A reusable interaction primitive:
//! a script or another feat (team, an agent loop) calls it to get a human
//! decision mid-run, routed to the browser.
//!
//!   ask "Deploy to prod?" "Yes" "No" "Only staging" "Abort"   # up to 4 options
//!   ask "What should the service be called?"                   # open-ended (free text)
//!   ask -t 60 "Proceed?" "Yes" "No"                            # 60s timeout
//!
//! Protocol (file-based, matches pzish's file-shaped org state): writes the
//! question to ~/.zish/asks/<id>.json, then polls for ~/.zish/asks/<id>.answer.
//! For multiple choice the answer file holds the chosen 0-based INDEX; ask prints
//! that option's text. With -m (checkbox) it holds comma-separated indices and
//! ask prints each chosen option on its own line, in the order given, deduped.
//! Anything that is not a valid index (a typed "Other" answer) is echoed
//! verbatim. For an open question it holds free text, printed as-is.
//! Exit 0 = answered (answer on stdout), 3 = timed out, 2 = usage, 128+signal if interrupted.
//!
//! Herdr: when running inside a Herdr pane (HERDR_ENV=1 with HERDR_PANE_ID and
//! HERDR_BIN_PATH set) ask also reports the pane as `blocked` with the question
//! as the message, so the sidebar lights it up like an agent permission prompt —
//! including on remote machines. The report is released on every exit path
//! (answer, timeout, SIGINT/SIGTERM). It is best-effort: the reporter child gets
//! /dev/null on stdin/stderr and a drained pipe on stdout so it can never pollute
//! the answer on stdout, and
//! a hung Herdr socket is killed after a bound instead of delaying the ask.
//! Herdr keeps one hook authority per pane, last writer wins; releasing hands
//! the pane back to screen detection or the previous integration's next report.

const std = @import("std");
const feat = @import("lib/feat.zig");
const alloc = std.heap.page_allocator;

const MAX = 1 << 20;
const POLL_MS = 200;
const DEFAULT_TIMEOUT_S: u64 = 300;

var g_io: std.Io = undefined;

fn out(b: []const u8) void {
    _ = feat.writeFd(g_io, 1, b);
}
fn warn(b: []const u8) void {
    _ = feat.writeFd(g_io, 2, b);
}
fn nowNs() u64 {
    return @intCast(feat.monotonicMs(g_io) *% 1_000_000);
}

// ---------------------------------------------------------------------------
// Herdr lifecycle reporting (best-effort, never blocks the ask)
// ---------------------------------------------------------------------------

const HERDR_SOURCE = "custom:pzish-ask";
const HERDR_AGENT = "ask";
const HERDR_MESSAGE_CAP = 200;
const HERDR_REPORT_WAIT_MS: u64 = 5000;

/// Which signal interrupted us (0 = none). Atomic: written from a handler,
/// read in the poll loop; a plain global could legally be hoisted in ReleaseFast.
var interrupted_by = std.atomic.Value(u32).init(0);

fn interrupted() bool {
    return interrupted_by.load(.acquire) != 0;
}

fn onSignal(sig: std.posix.SIG) callconv(.c) void {
    interrupted_by.store(@intFromEnum(sig), .release);
}

/// SIGINT/SIGTERM only set a flag: sleep returns early, the poll loop sees
/// the flag and returns normally, so the defers (unlink + herdr release) run.
fn installSignalHandlers() void {
    const act = std.posix.Sigaction{
        .handler = .{ .handler = onSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.INT, &act, null);
    std.posix.sigaction(.TERM, &act, null);
}

const HerdrPane = struct {
    bin: []const u8,
    pane: []const u8,

    /// Present only when Herdr says so AND both handles are non-empty.
    fn detect(init: std.process.Init) ?HerdrPane {
        // Values are borrowed from the startup environment map (process-lifetime).
        const env = feat.env(init.environ_map, "HERDR_ENV") orelse return null;
        if (!std.mem.eql(u8, env, "1")) return null;
        const bin = feat.env(init.environ_map, "HERDR_BIN_PATH") orelse return null;
        const pane = feat.env(init.environ_map, "HERDR_PANE_ID") orelse return null;
        if (bin.len == 0 or pane.len == 0) return null;
        return .{ .bin = bin, .pane = pane };
    }

    fn reportBlocked(self: HerdrPane, init: std.process.Init, question: []const u8) void {
        var msg: [HERDR_MESSAGE_CAP + 1]u8 = undefined;
        const m = sidebarMessage(&msg, question);
        self.exec(init, &.{ "pane", "report-agent", self.pane, "--source", HERDR_SOURCE, "--agent", HERDR_AGENT, "--state", "blocked", "--message", m }, true);
    }

    fn release(self: HerdrPane, init: std.process.Init) void {
        self.exec(init, &.{ "pane", "release-agent", self.pane, "--source", HERDR_SOURCE, "--agent", HERDR_AGENT }, false);
    }

    /// Spawn (bin, argv) inheriting our environment, stdin/stderr on /dev/null
    /// and stdout piped (drained for EOF), reaped within HERDR_REPORT_WAIT_MS or killed.
    /// Every failure is silently ignored: the report is a courtesy to the
    /// sidebar, the ask itself must still work.
    fn exec(self: HerdrPane, init: std.process.Init, args: []const []const u8, honor_interrupt: bool) void {
        var argv_buf: [16][]const u8 = undefined;
        if (args.len + 1 >= argv_buf.len) return;
        argv_buf[0] = self.bin;
        for (args, 1..) |a, i| argv_buf[i] = a;
        const argv = argv_buf[0 .. args.len + 1];
        var child = std.process.spawn(init.io, .{
            .argv = argv,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .ignore,
        }) catch return;
        const stdout = child.stdout orelse {
            child.kill(init.io);
            return;
        };
        const deadline = nowNs() + HERDR_REPORT_WAIT_MS * 1_000_000;
        var pfd = [_]std.posix.pollfd{.{ .fd = stdout.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        var buf: [256]u8 = undefined;
        var finished = false;
        while (true) {
            if ((honor_interrupt and interrupted()) or nowNs() >= deadline) break;
            const remaining = deadline -% nowNs();
            const wait_ms: i32 = @intCast(@min(@as(u64, 20), remaining / 1_000_000));
            pfd[0].revents = 0;
            const n = std.posix.poll(&pfd, wait_ms) catch break;
            if (n == 0) continue;
            const r = stdout.readStreaming(init.io, &.{buf[0..]}) catch |e| switch (e) {
                error.EndOfStream => {
                    finished = true;
                    break;
                },
                else => break,
            };
            if (r == 0) {
                finished = true;
                break;
            }
        }
        if (!finished) {
            child.kill(init.io);
            if (child.stdout) |s| {
                s.close(init.io);
                child.stdout = null;
            }
            return;
        }
        if (child.stdout) |s| {
            s.close(init.io);
            child.stdout = null;
        }
        _ = child.wait(init.io) catch {};
    }
};

/// The question, capped to HERDR_MESSAGE_CAP bytes at a UTF-8 boundary, with
/// control bytes flattened to spaces: it is headed for a sidebar, not a terminal.
fn sidebarMessage(buf: []u8, q: []const u8) []const u8 {
    var n: usize = 0;
    for (q) |c| {
        if (n >= HERDR_MESSAGE_CAP) break;
        buf[n] = if (c < 0x20 or c == 0x7f) ' ' else c;
        n += 1;
    }
    // don't split a multibyte sequence: back off over continuation bytes
    if (n < q.len) while (n > 0 and (buf[n - 1] & 0xC0) == 0x80) : (n -= 1) {};
    if (n < q.len and n > 0 and buf[n - 1] >= 0xC0) n -= 1;
    return buf[0..n];
}

/// JSON-escape into `o`.
fn jsonEsc(o: *std.ArrayListUnmanaged(u8), s: []const u8) void {
    for (s) |c| switch (c) {
        '"' => o.appendSlice(alloc, "\\\"") catch {},
        '\\' => o.appendSlice(alloc, "\\\\") catch {},
        '\n' => o.appendSlice(alloc, "\\n") catch {},
        '\r' => {},
        '\t' => o.appendSlice(alloc, "\\t") catch {},
        else => if (c >= 0x20) (o.append(alloc, c) catch {}),
    };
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

    var timeout_s: u64 = DEFAULT_TIMEOUT_S;
    var multi = false; // allow choosing several options (answer = comma-sep indices)
    var question: ?[]const u8 = null;
    var options: std.ArrayListUnmanaged([]const u8) = .empty;
    defer options.deinit(alloc);

    while (it.next()) |a| {
        if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            warn("usage: ask [-t <seconds>] [-m] \"<question>\" [\"opt1\" ... \"opt4\"]\n");
            return 0;
        }
        if (std.mem.eql(u8, a, "-t")) {
            const v = it.next() orelse return usageErr();
            timeout_s = std.fmt.parseInt(u64, v, 10) catch return usageErr();
            continue;
        }
        if (std.mem.eql(u8, a, "-m") or std.mem.eql(u8, a, "--multi")) {
            multi = true;
            continue;
        }
        if (question == null) {
            question = a;
        } else {
            if (options.items.len >= 4) {
                warn("ask: at most 4 options\n");
                return 2;
            }
            options.append(alloc, a) catch {};
        }
    }
    const q = question orelse return usageErr();
    if (options.items.len == 1) {
        warn("ask: give 0 (open) or 2-4 options\n");
        return 2;
    }
    if (multi and options.items.len == 0) {
        warn("ask: -m needs options to choose from\n");
        return 2;
    }

    const home = feat.env(init.environ_map, "HOME") orelse {
        warn("ask: HOME unset\n");
        return 2;
    };
    // ensure ~/.zish/asks
    {
        var db: [4096]u8 = undefined;
        if (std.fmt.bufPrint(&db, "{s}/.zish", .{home})) |d| {
            feat.ensureDir(init.io, d);
        } else |_| {}
        if (std.fmt.bufPrint(&db, "{s}/.zish/asks", .{home})) |d| {
            feat.ensureDir(init.io, d);
        } else |_| {}
    }

    var id_buf: [16]u8 = undefined;
    const id = feat.randomHex(init.io, &id_buf) orelse return 2;
    const qpath = std.fmt.allocPrint(alloc, "{s}/.zish/asks/{s}.json", .{ home, id }) catch return 2;
    defer alloc.free(qpath);
    const apath = std.fmt.allocPrint(alloc, "{s}/.zish/asks/{s}.answer", .{ home, id }) catch return 2;
    defer alloc.free(apath);

    // write the question record
    {
        var j: std.ArrayListUnmanaged(u8) = .empty;
        defer j.deinit(alloc);
        j.appendSlice(alloc, "{\"id\":\"") catch {};
        jsonEsc(&j, id);
        j.appendSlice(alloc, "\",\"q\":\"") catch {};
        jsonEsc(&j, q);
        j.appendSlice(alloc, "\",\"options\":[") catch {};
        for (options.items, 0..) |opt, i| {
            if (i > 0) j.append(alloc, ',') catch {};
            j.append(alloc, '"') catch {};
            jsonEsc(&j, opt);
            j.append(alloc, '"') catch {};
        }
        j.appendSlice(alloc, if (multi) "],\"multi\":true}" else "],\"multi\":false}") catch {};
        if (!feat.writeFileMode(init.io, qpath, j.items, 0o600)) {
            warn("ask: cannot write question\n");
            return 2;
        }
    }
    defer feat.unlink(init.io, qpath);
    defer feat.unlink(init.io, apath);

    // handlers first: a signal during the (bounded) report must still release
    installSignalHandlers();

    // surface the question in Herdr's sidebar; released on every exit path
    const herdr = HerdrPane.detect(init);
    if (herdr) |h| h.reportBlocked(init, q);
    defer if (herdr) |h| h.release(init);

    // block, polling for the answer file
    const deadline = nowNs() + timeout_s *% 1_000_000_000;
    while (nowNs() < deadline and !interrupted()) {
        if (feat.readFile(alloc, init.io, apath, MAX) catch null) |raw| {
            defer alloc.free(raw);
            const ans = std.mem.trim(u8, raw, " \t\r\n");
            if (ans.len == 0) {
                // written but empty; keep waiting a beat
            } else if (options.items.len == 0) {
                out(ans); // open question — free text
                out("\n");
                return 0;
            } else if (multi) {
                // checkbox: "0,2" -> the chosen options, one per line
                if (!printChecked(ans, options.items)) out(ans);
                out("\n");
                return 0;
            } else {
                // MC: a plain in-range index prints that option; anything else
                // (an "Other" custom answer, or an out-of-range number) is echoed
                // verbatim — so a choice question always accepts a typed answer too.
                if (std.fmt.parseInt(usize, ans, 10)) |idx| {
                    if (idx < options.items.len) {
                        out(options.items[idx]);
                        out("\n");
                        return 0;
                    }
                } else |_| {}
                out(ans);
                out("\n");
                return 0;
            }
        }
        feat.sleepMs(init.io, POLL_MS);
    }
    const sig = interrupted_by.load(.acquire);
    if (sig != 0) {
        warn("ask: interrupted\n");
        return @intCast(128 + (sig & 0x7f));
    }
    warn("ask: timed out with no answer\n");
    return 3;
}

/// Checkbox answer: comma-separated 0-based indices. Prints each chosen option
/// on its own line (order as given, duplicates dropped) and returns true.
/// Returns false without printing when any token is not an in-range index, so
/// the caller can echo the raw answer (a typed "Other") verbatim instead.
fn printChecked(ans: []const u8, options: []const []const u8) bool {
    var picked: [4]usize = undefined;
    const n = parseChecked(ans, options, &picked) orelse return false;
    for (picked[0..n], 0..) |idx, i| {
        if (i > 0) out("\n");
        out(options[idx]);
    }
    return true;
}

/// The picks in `ans` ("2, 0,2") as indices into `options`, deduped, in input
/// order. Null when the answer is empty, out of range, or malformed.
///
/// Pure on purpose: deciding the picks and WRITING them are separate concerns,
/// and the write side owns fd 1. A test that exercised the printing version
/// wrote into fd 1 — which, under `zig build test`, is the test runner's own
/// protocol, so the writes corrupted the handshake and the runner reported a
/// bogus "zig version mismatch". The verdict is what needs testing; the output
/// is a loop.
fn parseChecked(ans: []const u8, options: []const []const u8, picked: *[4]usize) ?usize {
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, ans, ',');
    while (it.next()) |tok| {
        const t = std.mem.trim(u8, tok, " \t");
        if (t.len == 0) return null;
        const idx = std.fmt.parseInt(usize, t, 10) catch return null;
        if (idx >= options.len) return null;
        var dup = false;
        for (picked[0..n]) |p| dup = dup or p == idx;
        if (dup) continue;
        if (n >= picked.len) return null;
        picked[n] = idx;
        n += 1;
    }
    if (n == 0) return null;
    return n;
}

test "parseChecked accepts in-range comma lists and rejects anything else" {
    const opts = [_][]const u8{ "a", "b", "c" };
    var picked: [4]usize = undefined;
    // The verdict only. Parsing is separate from printing precisely so this
    // test never writes to fd 1 — that is the runner's protocol under
    // `zig build test`.
    try std.testing.expect(parseChecked("0", &opts, &picked).? == 1);
    try std.testing.expect(parseChecked("2, 0,2", &opts, &picked).? == 2); // dedup
    try std.testing.expect(parseChecked("0,2", &opts, &picked).? == 2);
    try std.testing.expect(parseChecked("", &opts, &picked) == null);
    try std.testing.expect(parseChecked("3", &opts, &picked) == null);
    try std.testing.expect(parseChecked("0,", &opts, &picked) == null);
    try std.testing.expect(parseChecked("0,x", &opts, &picked) == null);
    try std.testing.expect(parseChecked("something else", &opts, &picked) == null);
}

fn usageErr() u8 {
    warn("usage: ask [-t <seconds>] [-m] \"<question>\" [\"opt1\" ... \"opt4\"]\n");
    return 2;
}
