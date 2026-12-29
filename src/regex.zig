//! regex.zig — UTF-8-aware POSIX ERE matcher with capture groups for `[[ =~ ]]`.
//! Pure Zig so it behaves identically regardless of the process locale.

const std = @import("std");
const glob = @import("glob.zig");

pub const MaxGroups: usize = 32;
pub const Captures = struct {
    spans: [MaxGroups]?[2]usize = @splat(null), // 1-based group index
};

const Quant = struct {
    kind: enum { none, star, plus, question, braces },
    min: usize = 0,
    max: usize = 0,
    len: usize = 0, // bytes consumed after the atom/group
};

/// Match ERE `pattern` against `text` (unanchored unless `^` is used).
/// Fills `caps` with the full match at index 0 and capture groups at 1..n.
pub fn match(pattern: []const u8, text: []const u8, caps: ?*Captures) bool {
    if (caps) |c| c.* = .{};
    var start: usize = 0;
    while (true) {
        var local: Captures = .{};
        if (exec(pattern, pattern, null, text, start, &local)) |end| {
            if (caps) |c| {
                c.* = local;
                if (c.spans[0] == null) c.spans[0] = .{ start, end };
            }
            return true;
        }
        if (start >= text.len) return false;
        start += utf8Len(text, start);
    }
}

fn utf8Len(s: []const u8, at: usize) usize {
    return glob.decodeUtf8At(s, at).len;
}

fn countGroups(s: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '\\' and i + 1 < s.len) {
            i += 2;
            continue;
        }
        if (s[i] == '[') {
            if (glob.findBracketEnd(s, i)) |end| {
                i = end + 1;
                continue;
            }
        }
        if (s[i] == '(') n += 1;
        i += 1;
    }
    return n;
}

/// Stable 1-based group index from a subslice's offset within the root pattern.
fn groupIndex(root: []const u8, sub: []const u8) usize {
    const off = @intFromPtr(sub.ptr) - @intFromPtr(root.ptr);
    return countGroups(root[0..off]) + 1;
}

fn groupClose(pat: []const u8) ?usize {
    var depth: usize = 1;
    var i: usize = 1;
    while (i < pat.len) {
        if (pat[i] == '\\' and i + 1 < pat.len) {
            i += 2;
            continue;
        }
        if (pat[i] == '[') {
            if (glob.findBracketEnd(pat, i)) |end| {
                i = end + 1;
                continue;
            }
        }
        if (pat[i] == '(') depth += 1 else if (pat[i] == ')') {
            depth -= 1;
            if (depth == 0) return i;
        }
        i += 1;
    }
    return null;
}

fn topAlt(pat: []const u8) ?usize {
    var depth: usize = 0;
    var i: usize = 0;
    while (i < pat.len) {
        if (pat[i] == '\\' and i + 1 < pat.len) {
            i += 2;
            continue;
        }
        if (pat[i] == '[') {
            if (glob.findBracketEnd(pat, i)) |end| {
                i = end + 1;
                continue;
            }
        }
        if (pat[i] == '(') depth += 1 else if (pat[i] == ')') {
            if (depth > 0) depth -= 1;
        } else if (pat[i] == '|' and depth == 0) return i;
        i += 1;
    }
    return null;
}

fn parseQuant(s: []const u8) Quant {
    if (s.len == 0) return .{ .kind = .none };
    switch (s[0]) {
        '*' => return .{ .kind = .star, .len = 1 },
        '+' => return .{ .kind = .plus, .min = 1, .len = 1 },
        '?' => return .{ .kind = .question, .max = 1, .len = 1 },
        '{' => {
            var i: usize = 1;
            const min = digitRun(s, &i);
            var max = min;
            if (i < s.len and s[i] == ',') {
                i += 1;
                const start = i;
                while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
                max = if (i > start) std.fmt.parseInt(usize, s[start..i], 10) catch min else 1000;
            }
            if (i < s.len and s[i] == '}' and min <= 1000) {
                return .{ .kind = .braces, .min = min, .max = @min(max, 1000), .len = i + 1 };
            }
        },
        else => {},
    }
    return .{ .kind = .none };
}

fn digitRun(s: []const u8, i: *usize) usize {
    const start = i.*;
    while (i.* < s.len and std.ascii.isDigit(s[i.*])) i.* += 1;
    return std.fmt.parseInt(usize, s[start..i.*], 10) catch 1000;
}

fn atomLen(pat: []const u8) usize {
    if (pat.len == 0) return 0;
    if (pat[0] == '\\' and pat.len >= 2) return 1 + utf8Len(pat, 1);
    if (pat[0] == '[') {
        if (glob.findBracketEnd(pat, 0)) |close| return close + 1;
        return 1;
    }
    return utf8Len(pat, 0);
}

fn atomMatches(atom: []const u8, ch: glob.Utf8Char) bool {
    if (atom.len == 0) return false;
    if (atom[0] == '\\' and atom.len >= 2) {
        const esc = glob.decodeUtf8At(atom, 1);
        return esc.valid == ch.valid and esc.cp == ch.cp;
    }
    if (atom[0] == '.') return ch.valid;
    if (atom[0] == '[') return ch.valid and classMatches(atom, ch);
    const lit = glob.decodeUtf8At(atom, 0);
    return lit.valid == ch.valid and lit.cp == ch.cp;
}

fn classMatches(class: []const u8, ch: glob.Utf8Char) bool {
    if (class.len < 2 or class[class.len - 1] != ']') return false;
    var start: usize = 1;
    var negate = false;
    if (start < class.len - 1 and class[start] == '^') {
        negate = true;
        start += 1;
    }
    return glob.matchBracketBody(class[start .. class.len - 1], negate, ch);
}

fn snapshot(caps: *Captures) Captures {
    return caps.*;
}

fn restore(caps: *Captures, saved: Captures) void {
    caps.* = saved;
}

/// Match `pat` starting at `pos`, then `cont` (if any). `root` is the full
/// pattern for stable group numbering; `pat` and `cont` are subslices of root.
fn exec(root: []const u8, pat: []const u8, cont: ?[]const u8, text: []const u8, pos: usize, caps: *Captures) ?usize {
    if (pos > text.len) return null;
    if (pat.len == 0) {
        if (cont) |c| return exec(root, c, null, text, pos, caps);
        return pos;
    }

    if (topAlt(pat)) |bar| {
        const saved = snapshot(caps);
        if (exec(root, pat[0..bar], cont, text, pos, caps)) |end| return end;
        restore(caps, saved);
        return exec(root, pat[bar + 1 ..], cont, text, pos, caps);
    }

    const at_root = @intFromPtr(pat.ptr) - @intFromPtr(root.ptr) == 0;
    if (pat[0] == '^' and at_root) {
        if (pos != 0) return null;
        return exec(root, pat[1..], cont, text, pos, caps);
    }
    if (pat[0] == '$' and (pat.len == 1 or pat[1] == '|') and cont == null) {
        return if (pos == text.len) pos else null;
    }
    if (pos >= text.len) return null;

    if (pat[0] == '(') {
        const close = groupClose(pat) orelse return null;
        const body = pat[1..close];
        const rest = pat[close + 1 ..];
        const q = parseQuant(rest);
        const after = rest[q.len..];
        const gidx = groupIndex(root, pat);
        if (q.kind == .none) {
            const saved = snapshot(caps);
            if (gidx < caps.spans.len) caps.spans[gidx] = .{ pos, pos };
            // Each body alternative continues with `after` (then `cont`).
            if (execGroupBody(root, body, after, cont, text, pos, caps, gidx)) |end| return end;
            restore(caps, saved);
            return null;
        }
        return execGroupQuant(root, body, after, cont, text, pos, caps, gidx, q);
    }

    const alen = atomLen(pat);
    if (alen == 0) return null;
    const atom = pat[0..alen];
    const q = parseQuant(pat[alen..]);
    const rest = pat[alen + q.len ..];
    if (q.kind == .none) {
        const ch = glob.decodeUtf8At(text, pos);
        if (!atomMatches(atom, ch)) return null;
        return exec(root, rest, cont, text, pos + ch.len, caps);
    }
    return execAtomQuant(root, atom, rest, cont, text, pos, caps, q);
}

/// Match one group body (handling its alternatives), then `after`, then `cont`.
fn execGroupBody(root: []const u8, body: []const u8, after: []const u8, cont: ?[]const u8, text: []const u8, pos: usize, caps: *Captures, gidx: usize) ?usize {
    if (topAlt(body)) |bar| {
        const saved = snapshot(caps);
        if (execGroupBody(root, body[0..bar], after, cont, text, pos, caps, gidx)) |end| return end;
        restore(caps, saved);
        return execGroupBody(root, body[bar + 1 ..], after, cont, text, pos, caps, gidx);
    }
    const end = exec(root, body, after, text, pos, caps) orelse return null;
    if (gidx < caps.spans.len) caps.spans[gidx] = .{ pos, end };
    if (cont) |c| return exec(root, c, null, text, end, caps);
    return end;
}

fn execAtomQuant(root: []const u8, atom: []const u8, rest: []const u8, cont: ?[]const u8, text: []const u8, pos: usize, caps: *Captures, q: Quant) ?usize {
    const max_rep: usize = if (q.kind == .question) 1 else if (q.kind == .braces) q.max else 256;
    var ends: [257]usize = undefined;
    ends[0] = pos;
    var count: usize = 0;
    while (count < max_rep and ends[count] < text.len) : (count += 1) {
        const ch = glob.decodeUtf8At(text, ends[count]);
        if (!atomMatches(atom, ch)) break;
        ends[count + 1] = ends[count] + ch.len;
    }
    const min = if (q.kind == .plus) @max(q.min, 1) else q.min;
    if (count < min) return null;
    var n = count;
    while (true) {
        const saved = snapshot(caps);
        if (exec(root, rest, cont, text, ends[n], caps)) |end| return end;
        restore(caps, saved);
        if (n == min) break;
        n -= 1;
    }
    return null;
}

fn execGroupQuant(root: []const u8, body: []const u8, after: []const u8, cont: ?[]const u8, text: []const u8, pos: usize, caps: *Captures, gidx: usize, q: Quant) ?usize {
    const max_rep: usize = if (q.kind == .question) 1 else if (q.kind == .braces) q.max else 256;
    var ends: [257]usize = undefined;
    ends[0] = pos;
    var count: usize = 0;
    while (count < max_rep) : (count += 1) {
        const saved = snapshot(caps);
        const end = execGroupBody(root, body, "", null, text, ends[count], caps, gidx) orelse {
            restore(caps, saved);
            break;
        };
        if (end <= ends[count]) {
            restore(caps, saved);
            break;
        }
        ends[count + 1] = end;
    }
    const min = if (q.kind == .plus) @max(q.min, 1) else q.min;
    if (count < min) return null;
    var n = count;
    while (true) {
        const saved = snapshot(caps);
        if (exec(root, after, cont, text, ends[n], caps)) |end| return end;
        restore(caps, saved);
        if (n == min) break;
        n -= 1;
    }
    return null;
}

test "invalid UTF-8 byte literal" {
    const pat = [1]u8{0xe0};
    const txt = [1]u8{0xe0};
    try std.testing.expect(match(&pat, &txt, null));
}
