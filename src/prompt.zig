//! prompt.zig — PS1 escape expansion and prompt building, extracted from
//! Shell.zig. Coupled to the shell only for allocator/last_exit_code/vi-mode/
//! variables via the passed *Shell.
const std = @import("std");
const compat = @import("compat.zig");
const posix = compat.posix;
const Shell = @import("Shell.zig");
const unicode = @import("unicode.zig");
const sanitize = @import("sanitize.zig");
const expand = @import("expand.zig");
const lexer = @import("lexer.zig");

/// Sanitize dynamic prompt fields (user/host/cwd/git branch) so hostile names
/// cannot inject ANSI/OSC/BiDi sequences into the terminal (#141).
fn safeText(s: []const u8, buf: *[256]u8) []const u8 {
    if (s.len > buf.len) return "";
    var w: std.Io.Writer = .fixed(buf);
    sanitize.writeSanitized(&w, s) catch return "";
    return w.buffered();
}

pub const PROMPT_BUF_SIZE = 1024;

pub const PromptInfo = struct {
    slice: []const u8,
    visible_len: u16,
};

fn safePrefixLen(s: []const u8, max_bytes: usize) usize {
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == 0x1b) {
            const next = unicode.skipEscape(s, i);
            if (next > max_bytes) break;
            i = next;
            continue;
        }
        const clen = unicode.utf8CharLen(s, i);
        if (clen == 0 or i + clen > max_bytes) break;
        i += clen;
    }
    return i;
}

/// Advance visible column count across `s`, skipping ANSI escapes, resetting
/// to 0 on CR/LF, expanding tabs to 8-column stops, and saturating at u16 max.
fn advanceVisibleWidth(cur: u16, s: []const u8) u16 {
    var v: usize = cur;
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c == 0x1b) {
            i = unicode.skipEscape(s, i);
            continue;
        }
        if (c == '\n' or c == '\r') {
            v = 0;
            i += 1;
            continue;
        }
        if (c == '\t') {
            v = ((v / 8) + 1) * 8;
            i += 1;
            continue;
        }
        const cl = unicode.nextCluster(s, i);
        v += cl.width;
        i += cl.byte_len;
    }
    return @intCast(@min(v, std.math.maxInt(u16)));
}

fn putPromptBytes(b: *[PROMPT_BUF_SIZE]u8, l: *usize, v: *u16, np: bool, trunc: *bool, s: []const u8) void {
    if (trunc.* or s.len == 0) return;
    const avail = b.len -| l.*;
    if (avail == 0) {
        trunc.* = true;
        return;
    }
    if (np and s.len > avail) {
        trunc.* = true;
        return;
    }
    const take = if (s.len > avail) safePrefixLen(s, avail) else s.len;
    if (take < s.len) trunc.* = true;
    if (take == 0) return;
    @memcpy(b[l.* .. l.* + take], s[0..take]);
    l.* += take;
    if (!np) v.* = advanceVisibleWidth(v.*, s[0..take]);
}

const EscapeScratch = struct {
    sb: [256]u8 = undefined,
    tb: [16]u8 = undefined,
    db: [32]u8 = undefined,
    hb: [posix.HOST_NAME_MAX]u8 = undefined,
    cwd_buf: [256]u8 = undefined,
    pb: [256]u8 = undefined,
};

/// Decode a single bash PS1 backslash escape (`\u`, `\h`, `\w`, etc.),
/// returning null for `\[`, `\]`, and unknown escapes handled by callers.
fn decodePromptEscape(shell: ?*Shell, allocator: std.mem.Allocator, e: u8, s: *EscapeScratch) ?[]const u8 {
    return switch (e) {
        '\\' => "\\",
        'n' => "\n",
        'r' => "\r",
        't' => ps1Time(&s.tb), // HH:MM:SS (UTC)
        'd' => ps1Date(&s.db), // Weekday Mon DD (UTC)
        'u' => blk: {
            const shell_user = if (shell) |sh| sh.variables.get("USER") else null;
            const user = shell_user orelse (compat.getEnvVarOwned(allocator, "USER") catch "");
            defer if (user.len > 0 and shell_user == null) allocator.free(user);
            break :blk safeText(user, &s.sb);
        },
        'h', 'H' => blk: {
            const host = posix.gethostname(&s.hb) catch "localhost";
            const out = if (e == 'h') hblk: {
                const dot = std.mem.indexOfScalar(u8, host, '.') orelse host.len;
                break :hblk host[0..dot];
            } else host;
            break :blk safeText(out, &s.sb);
        },
        'w', 'W' => blk: {
            const cwd = posix.getcwd(&s.cwd_buf) catch "?";
            const shell_home = if (shell) |sh| sh.variables.get("HOME") else null;
            const home = shell_home orelse (compat.getEnvVarOwned(allocator, "HOME") catch null);
            defer if (home) |h| if (shell_home == null) allocator.free(h);
            if (e == 'w') {
                const disp = if (home) |h| dblk: {
                    if (std.mem.eql(u8, cwd, h)) break :dblk "~";
                    if (std.mem.startsWith(u8, cwd, h) and cwd.len > h.len and cwd[h.len] == '/')
                        break :dblk std.fmt.bufPrint(&s.pb, "~{s}", .{cwd[h.len..]}) catch cwd;
                    break :dblk cwd;
                } else cwd;
                break :blk safeText(disp, &s.sb);
            }
            // \W: basename, or ~ for home, or / for root
            if (home != null and std.mem.eql(u8, cwd, home.?)) break :blk "~";
            if (std.mem.eql(u8, cwd, "/")) break :blk "/";
            const base = std.fs.path.basename(cwd);
            break :blk safeText(if (base.len == 0) cwd else base, &s.sb);
        },
        '$' => if (compat.posix.geteuid() == 0) "#" else "$",
        'e' => "\x1b",
        'a' => "\x07",
        's' => "pzish",
        else => null,
    };
}

/// Append decoded escape text into the promptvars staging buffer with lexer
/// literal sentinels so hostile \u/\h/\w values and `\$` are never expanded.
fn appendProtected(allocator: std.mem.Allocator, stage: *std.ArrayList(u8), s: []const u8) !void {
    for (s) |b| switch (b) {
        '$' => try stage.append(allocator, lexer.LIT_DOLLAR),
        '`' => try stage.append(allocator, lexer.LIT_BACKTICK),
        0x01...0x05 => {
            try stage.append(allocator, lexer.LIT_CTRL);
            try stage.append(allocator, b +% 0x40);
        },
        else => try stage.append(allocator, b),
    };
}

/// Emit staged bytes while decoding lexer literal sentinels, batching plain
/// runs so UTF-8 clusters and ANSI escapes stay intact across width tracking.
fn emitDecodedSentinels(b: *[PROMPT_BUF_SIZE]u8, l: *usize, v: *u16, np: bool, trunc: *bool, s: []const u8) void {
    var i: usize = 0;
    var run_start: usize = 0;
    while (i < s.len and !trunc.*) {
        switch (s[i]) {
            lexer.LIT_DOLLAR => {
                putPromptBytes(b, l, v, np, trunc, s[run_start..i]);
                putPromptBytes(b, l, v, np, trunc, "$");
                i += 1;
                run_start = i;
            },
            lexer.LIT_BACKTICK => {
                putPromptBytes(b, l, v, np, trunc, s[run_start..i]);
                putPromptBytes(b, l, v, np, trunc, "`");
                i += 1;
                run_start = i;
            },
            lexer.LIT_CTRL => {
                putPromptBytes(b, l, v, np, trunc, s[run_start..i]);
                if (i + 1 < s.len) {
                    const ch = [_]u8{s[i + 1] -% 0x40};
                    putPromptBytes(b, l, v, np, trunc, &ch);
                    i += 2;
                } else {
                    i += 1;
                }
                run_start = i;
            },
            else => i += 1,
        }
    }
    if (run_start < i) putPromptBytes(b, l, v, np, trunc, s[run_start..i]);
}

fn flushPromptStage(
    shell: *Shell,
    stage: *std.ArrayList(u8),
    stage_has_expand: *bool,
    buf: *[PROMPT_BUF_SIZE]u8,
    len: *usize,
    visible: *u16,
    nonprint: bool,
    truncated: *bool,
) void {
    if (stage.items.len == 0) return;
    defer {
        stage.clearRetainingCapacity();
        stage_has_expand.* = false;
    }
    if (stage_has_expand.*) {
        const saved_exit = shell.last_exit_code;
        shell.in_prompt_expand = true;
        shell.exec_depth += 1;
        defer {
            shell.exec_depth -= 1;
            shell.in_prompt_expand = false;
            shell.last_exit_code = saved_exit;
        }
        if (expand.allocOpt(shell, stage.items, false, false)) |expanded| {
            defer shell.allocator.free(expanded);
            putPromptBytes(buf, len, visible, nonprint, truncated, expanded);
            return;
        } else |_| {}
    }
    emitDecodedSentinels(buf, len, visible, nonprint, truncated, stage.items);
}

// Expand a bash-style PS1 string into `buf`, honouring the common backslash
// escapes. `\[` / `\]` mark non-printing regions whose bytes are emitted but
// excluded from the visible-width count. Returns the rendered prompt.
fn expandPS1(allocator: std.mem.Allocator, ps1: []const u8, buf: *[PROMPT_BUF_SIZE]u8) PromptInfo {
    var len: usize = 0;
    var visible: u16 = 0;
    var nonprint = false; // inside a \[ ... \] region
    var np_start: ?usize = null;
    var truncated = false;
    var scratch = EscapeScratch{};

    var i: usize = 0;
    while (i < ps1.len and !truncated) {
        const c = ps1[i];
        if (c != '\\') {
            if (c == 0x1b) {
                const next = unicode.skipEscape(ps1, i);
                putPromptBytes(buf, &len, &visible, true, &truncated, ps1[i..next]);
                i = next;
                continue;
            }
            const cl = unicode.nextCluster(ps1, i);
            putPromptBytes(buf, &len, &visible, nonprint, &truncated, ps1[i .. i + cl.byte_len]);
            i += cl.byte_len;
            continue;
        }
        // backslash escape
        i += 1;
        if (i >= ps1.len) {
            putPromptBytes(buf, &len, &visible, nonprint, &truncated, "\\");
            break;
        }
        const e = ps1[i];
        i += 1;
        switch (e) {
            '[' => {
                if (!nonprint) np_start = len;
                nonprint = true;
            },
            ']' => {
                nonprint = false;
                np_start = null;
            },
            else => {
                if (decodePromptEscape(null, allocator, e, &scratch)) |decoded| {
                    putPromptBytes(buf, &len, &visible, nonprint, &truncated, decoded);
                } else {
                    // unknown escape: emit backslash + char literally
                    const eb = [_]u8{ '\\', e };
                    putPromptBytes(buf, &len, &visible, nonprint, &truncated, &eb);
                }
            },
        }
    }

    if (truncated) {
        if (np_start) |s| len = s;
    }

    return .{ .slice = buf[0..len], .visible_len = visible };
}

/// Expand PS1 for a live shell, honoring `shopt promptvars` while keeping
/// decoded escape fields (\u, \h, \w, \$) protected from re-expansion.
pub fn expandPS1ForShell(shell: *Shell, ps1: []const u8, buf: *[PROMPT_BUF_SIZE]u8) PromptInfo {
    if (!shell.opt_promptvars or shell.in_prompt_expand or
        (std.mem.indexOfScalar(u8, ps1, '$') == null and std.mem.indexOfScalar(u8, ps1, '`') == null))
    {
        return expandPS1(shell.allocator, ps1, buf);
    }

    const allocator = shell.allocator;
    var stage: std.ArrayList(u8) = .empty;
    defer stage.deinit(allocator);
    var stage_has_expand = false;
    var len: usize = 0;
    var visible: u16 = 0;
    var nonprint = false;
    var np_start: ?usize = null;
    var truncated = false;
    var scratch = EscapeScratch{};

    var i: usize = 0;
    while (i < ps1.len and !truncated) {
        const c = ps1[i];
        if (c != '\\') {
            switch (c) {
                '$', '`' => {
                    stage.append(allocator, c) catch return expandPS1(allocator, ps1, buf);
                    stage_has_expand = true;
                },
                0x01...0x05 => {
                    stage.append(allocator, lexer.LIT_CTRL) catch return expandPS1(allocator, ps1, buf);
                    stage.append(allocator, c +% 0x40) catch return expandPS1(allocator, ps1, buf);
                },
                else => stage.append(allocator, c) catch return expandPS1(allocator, ps1, buf),
            }
            i += 1;
            continue;
        }
        i += 1;
        if (i >= ps1.len) {
            stage.append(allocator, '\\') catch return expandPS1(allocator, ps1, buf);
            break;
        }
        const e = ps1[i];
        i += 1;
        switch (e) {
            '[' => {
                flushPromptStage(shell, &stage, &stage_has_expand, buf, &len, &visible, nonprint, &truncated);
                if (!nonprint) np_start = len;
                nonprint = true;
            },
            ']' => {
                flushPromptStage(shell, &stage, &stage_has_expand, buf, &len, &visible, nonprint, &truncated);
                nonprint = false;
                np_start = null;
            },
            else => {
                if (decodePromptEscape(shell, allocator, e, &scratch)) |decoded| {
                    appendProtected(allocator, &stage, decoded) catch return expandPS1(allocator, ps1, buf);
                } else if (e == '`') {
                    stage.append(allocator, lexer.LIT_BACKTICK) catch return expandPS1(allocator, ps1, buf);
                } else {
                    stage.append(allocator, '\\') catch return expandPS1(allocator, ps1, buf);
                    stage.append(allocator, e) catch return expandPS1(allocator, ps1, buf);
                }
            },
        }
    }

    flushPromptStage(shell, &stage, &stage_has_expand, buf, &len, &visible, nonprint, &truncated);
    if (truncated) {
        if (np_start) |s| len = s;
    }
    return .{ .slice = buf[0..len], .visible_len = visible };
}

// POSIX struct tm / localtime_r for local-time \t and \d in PS1 (#246).
const Tm = extern struct {
    tm_sec: c_int,
    tm_min: c_int,
    tm_hour: c_int,
    tm_mday: c_int,
    tm_mon: c_int,
    tm_year: c_int,
    tm_wday: c_int,
    tm_yday: c_int,
    tm_isdst: c_int,
    tm_gmtoff: c_long = 0,
    tm_zone: ?[*:0]const u8 = null,
};
const c_localtime_r = @extern(*const fn (*const c_long, *Tm) callconv(.c) ?*Tm, .{ .name = "localtime_r" });

fn localTm() ?Tm {
    var secs: c_long = std.math.cast(c_long, @max(0, compat.timestamp())) orelse 0;
    var tm: Tm = undefined;
    return if (c_localtime_r(&secs, &tm)) |_| tm else null;
}

fn ps1Time(out: *[16]u8) []const u8 {
    const tm = localTm() orelse return "";
    return std.fmt.bufPrint(out, "{d:0>2}:{d:0>2}:{d:0>2}", .{
        @as(u32, @intCast(@max(0, tm.tm_hour))), @as(u32, @intCast(@max(0, tm.tm_min))), @as(u32, @intCast(@max(0, tm.tm_sec))),
    }) catch "";
}

fn ps1Date(out: *[32]u8) []const u8 {
    const tm = localTm() orelse return "";
    const wdays = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
    const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    const wday = if (tm.tm_wday >= 0 and tm.tm_wday < 7) wdays[@intCast(tm.tm_wday)] else "Sun";
    const mon = if (tm.tm_mon >= 0 and tm.tm_mon < 12) months[@intCast(tm.tm_mon)] else "Jan";
    return std.fmt.bufPrint(out, "{s} {s} {d:0>2}", .{ wday, mon, @as(u32, @intCast(@max(0, tm.tm_mday))) }) catch "";
}

pub fn buildPrompt(self: *Shell, buf: *[PROMPT_BUF_SIZE]u8) PromptInfo {
    // Custom PS1 overrides the built-in prompt when set, including `PS1=""`.
    if (self.variables.get("PS1") orelse posix.getenv("PS1")) |ps1| {
        return expandPS1ForShell(self, ps1, buf);
    }

    // get mode indicator
    const mode_str = self.vi.modeIndicatorColored();

    // get user
    const user = posix.getenv("USER") orelse "?";

    // get hostname
    var hostname_buf: [posix.HOST_NAME_MAX]u8 = undefined;
    const hostname = posix.gethostname(&hostname_buf) catch "localhost";

    // get cwd
    var cwd_buf: [256]u8 = undefined;
    const cwd = posix.getcwd(&cwd_buf) catch "?";

    // simplify home path
    const home = posix.getenv("HOME");

    var path_buf: [256]u8 = undefined;
    const display_path = if (home) |h| blk: {
        if (std.mem.startsWith(u8, cwd, h) and
            (cwd.len == h.len or cwd[h.len] == '/'))
        {
            if (std.mem.eql(u8, cwd, h)) {
                break :blk "~";
            } else {
                break :blk std.fmt.bufPrint(&path_buf, "~{s}", .{cwd[h.len..]}) catch cwd;
            }
        }
        break :blk cwd;
    } else cwd;

    var user_sb: [256]u8 = undefined;
    var host_sb: [256]u8 = undefined;
    var path_sb: [256]u8 = undefined;
    var branch_sb: [256]u8 = undefined;
    const safe_user = safeText(user, &user_sb);
    const safe_hostname = safeText(hostname, &host_sb);
    const safe_display_path = safeText(display_path, &path_sb);

    // color codes
    const green = "\x1b[32m"; // user@host
    const cyan = "\x1b[36m"; // path
    const red = "\x1b[31m"; // error
    const yellow = "\x1b[33m"; // git branch
    const reset = "\x1b[0m";

    // get git branch (fast — reads .git/HEAD directly). O_NOFOLLOW|O_NONBLOCK
    // plus a regular-file check prevents a planted FIFO/symlink from hanging
    // the shell on cd (#141).
    var branch_buf: [64]u8 = undefined;
    const branch_str = blk: {
        var zbuf: [std.fs.max_path_bytes]u8 = undefined;
        const pathz = std.fmt.bufPrintSentinel(&zbuf, "{s}", .{".git/HEAD"}, 0) catch break :blk "";
        const fd = posix.openZ(pathz.ptr, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true }, 0) catch break :blk "";
        defer posix.close(fd);
        const st = compat.posix.fstat(fd) catch break :blk "";
        if (st.mode & 0o170000 != 0o100000) break :blk "";
        var hbuf: [256]u8 = undefined;
        const n = compat.posix.read(fd, &hbuf) catch break :blk "";
        const content = std.mem.trim(u8, hbuf[0..n], " \t\r\n");
        if (std.mem.startsWith(u8, content, "ref: refs/heads/")) {
            const name = content[16..];
            const max_bytes = unicode.utf8FloorBoundary(name, @min(name.len, 48));
            const trunc = unicode.truncatePrefix(name[0..max_bytes], 30);
            const safe_name = safeText(name[0..trunc.byte_len], &branch_sb);
            break :blk std.fmt.bufPrint(&branch_buf, " {s}({s}){s}", .{ yellow, safe_name, reset }) catch "";
        }
        break :blk "";
    };

    // exit code indicator
    var exit_buf: [32]u8 = undefined;
    const exit_str = if (self.last_exit_code != 0)
        std.fmt.bufPrint(&exit_buf, " {s}[{d}]{s}", .{ red, self.last_exit_code, reset }) catch ""
    else
        "";

    // format: [M] user@host path (branch) [exit] $
    const len = std.fmt.bufPrint(buf, "{s} {s}{s}@{s}{s} {s}{s}{s}{s}{s} $ ", .{
        mode_str,
        green,
        safe_user,
        safe_hostname,
        reset,
        cyan,
        safe_display_path,
        reset,
        branch_str,
        exit_str,
    }) catch return .{ .slice = "$ ", .visible_len = 2 };

    // Calculate visible column width by stripping ANSI escapes and summing
    // Unicode display widths.
    const formatted = buf[0..len.len];
    const visible: u16 = advanceVisibleWidth(0, formatted);

    return .{
        .slice = formatted,
        .visible_len = visible,
    };
}

test "expandPS1 computes Unicode display width accurately" {
    var buf: [PROMPT_BUF_SIZE]u8 = undefined;

    const p1 = expandPS1(std.testing.allocator, "\\[\\e[32m\\]ไทย❯ \\[\\e[0m\\]", &buf);
    try std.testing.expectEqual(@as(u16, 5), p1.visible_len);

    const p2 = expandPS1(std.testing.allocator, "กี้> ", &buf);
    try std.testing.expectEqual(@as(u16, 3), p2.visible_len);

    const p3 = expandPS1(std.testing.allocator, "中> ", &buf);
    try std.testing.expectEqual(@as(u16, 4), p3.visible_len);

    const p4 = expandPS1(std.testing.allocator, "\x1b[32mไทย> \x1b[0m", &buf);
    try std.testing.expectEqual(@as(u16, 5), p4.visible_len);

    const p5 = expandPS1(std.testing.allocator, "line1\\n> ", &buf);
    try std.testing.expectEqual(@as(u16, 2), p5.visible_len);

    const p6 = expandPS1(std.testing.allocator, "\n\x1b[1;37muser\x1b[0m\n\x1b[1;32m❯\x1b[0m ", &buf);
    try std.testing.expectEqual(@as(u16, 2), p6.visible_len);

    const esc = "\x1b[38;5;208m";
    var long_ps1_buf: [esc.len * 30 + 5]u8 = undefined;
    var off: usize = 0;
    for (0..30) |_| {
        @memcpy(long_ps1_buf[off .. off + esc.len], esc);
        off += esc.len;
    }
    @memcpy(long_ps1_buf[off..], "ok\n> ");
    const p7 = expandPS1(std.testing.allocator, &long_ps1_buf, &buf);
    try std.testing.expect(p7.slice.len > 300);
    try std.testing.expect(std.mem.endsWith(u8, p7.slice, "ok\n> "));
    try std.testing.expectEqual(@as(u16, 2), p7.visible_len);

    // Tab stops expand to next multiple of 8.
    const p8 = expandPS1(std.testing.allocator, "ab\t> ", &buf);
    try std.testing.expectEqual(@as(u16, 10), p8.visible_len);

    // Buffer cap never splits an ANSI escape sequence or drops a wide char for later ASCII.
    var cap_ps1: [PROMPT_BUF_SIZE + 16]u8 = undefined;
    @memset(cap_ps1[0 .. PROMPT_BUF_SIZE - 2], 'a');
    @memcpy(cap_ps1[PROMPT_BUF_SIZE - 2 .. PROMPT_BUF_SIZE + 5], "\x1b[31m!x");
    const p9 = expandPS1(std.testing.allocator, cap_ps1[0 .. PROMPT_BUF_SIZE + 5], &buf);
    try std.testing.expectEqual(@as(usize, PROMPT_BUF_SIZE - 2), p9.slice.len);

    var wide_cap: [PROMPT_BUF_SIZE + 4]u8 = undefined;
    @memset(wide_cap[0 .. PROMPT_BUF_SIZE - 2], 'a');
    @memcpy(wide_cap[PROMPT_BUF_SIZE - 2 .. PROMPT_BUF_SIZE + 1], "中");
    wide_cap[PROMPT_BUF_SIZE + 1] = 'Z';
    const p10 = expandPS1(std.testing.allocator, wide_cap[0 .. PROMPT_BUF_SIZE + 2], &buf);
    try std.testing.expectEqual(@as(usize, PROMPT_BUF_SIZE - 2), p10.slice.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(p10.slice));
}

fn setTestVar(shell: *Shell, key: []const u8, val: []const u8) !void {
    const kc = try shell.allocator.dupe(u8, key);
    errdefer shell.allocator.free(kc);
    const vc = try shell.allocator.dupe(u8, val);
    errdefer shell.allocator.free(vc);
    if (shell.variables.fetchRemove(key)) |old| {
        shell.allocator.free(old.key);
        shell.allocator.free(old.value);
    }
    try shell.variables.put(kc, vc);
}

test "expandPS1ForShell honors opt_promptvars and protects dynamic escapes (#198)" {
    const shell = try Shell.initNonInteractive(std.testing.allocator);
    defer shell.deinit();

    var buf: [PROMPT_BUF_SIZE]u8 = undefined;
    try setTestVar(shell, "FOO", "world");
    shell.last_exit_code = 42;

    shell.opt_promptvars = true;
    const p1 = expandPS1ForShell(shell, "[$FOO] $((1+2)) \\$ ", &buf);
    const want_sig = if (compat.posix.geteuid() == 0) "#" else "$";
    const want1 = if (std.mem.eql(u8, want_sig, "#")) "[world] 3 # " else "[world] 3 $ ";
    try std.testing.expectEqualStrings(want1, p1.slice);
    try std.testing.expectEqual(@as(u8, 42), shell.last_exit_code);

    try setTestVar(shell, "GREEN", "\x1b[32m");
    const p2 = expandPS1ForShell(shell, "\\[$GREEN\\]ok\\[\x1b[0m\\] ", &buf);
    try std.testing.expectEqualStrings("\x1b[32mok\x1b[0m ", p2.slice);
    try std.testing.expectEqual(@as(u16, 3), p2.visible_len);

    shell.opt_promptvars = false;
    const p3 = expandPS1ForShell(shell, "[$FOO] \\$ ", &buf);
    const want3 = if (std.mem.eql(u8, want_sig, "#")) "[$FOO] # " else "[$FOO] $ ";
    try std.testing.expectEqualStrings(want3, p3.slice);

    shell.opt_promptvars = true;
    try setTestVar(shell, "FOO", "\\w");
    const p4 = expandPS1ForShell(shell, "$FOO", &buf);
    try std.testing.expectEqualStrings("\\w", p4.slice);

    shell.last_exit_code = 42;
    const p5 = expandPS1ForShell(shell, "$(false)$? ", &buf);
    try std.testing.expectEqual(@as(u8, 42), shell.last_exit_code);
    try std.testing.expect(p5.slice.len > 0);
}
