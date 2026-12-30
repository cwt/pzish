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

const MAX_GROUP_DEPTH: usize = 1024;

/// Match ERE `pattern` against `text` (leftmost-longest, unanchored unless
/// `^` is used). Fills `caps` with the full match at 0 and groups at 1..n.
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

/// Byte offset of the first top-level `|` in `pat` (outside groups/brackets).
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

const BraceRange = struct { min: usize, max: usize, end: usize };

fn braceRange(s: []const u8) ?BraceRange {
    if (s.len < 3 or s[0] != '{') return null;
    var i: usize = 1;
    const ds = i;
    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    if (i == ds) return null;
    const min = std.fmt.parseInt(usize, s[ds..i], 10) catch return null;
    var max = min;
    if (i < s.len and s[i] == ',') {
        i += 1;
        const ms = i;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        max = if (i > ms) (std.fmt.parseInt(usize, s[ms..i], 10) catch return null) else 10000;
    }
    if (i >= s.len or s[i] != '}') return null;
    return .{ .min = min, .max = max, .end = i + 1 };
}

fn parseOneQuant(s: []const u8) ?Quant {
    if (s.len == 0) return null;
    return switch (s[0]) {
        '*' => .{ .kind = .star, .len = 1 },
        '+' => .{ .kind = .plus, .min = 1, .len = 1 },
        '?' => .{ .kind = .question, .max = 1, .len = 1 },
        '{' => blk: {
            const r = braceRange(s) orelse break :blk null;
            if (r.min > 10000 or r.max > 10000) break :blk null;
            break :blk .{ .kind = .braces, .min = r.min, .max = r.max, .len = r.end };
        },
        else => null,
    };
}

/// glibc ERE allows stacked quantifiers (`a**`, `a+?`): the first one applies
/// and subsequent ones are ignored (#246 review).
fn parseQuant(s: []const u8) Quant {
    var q = parseOneQuant(s) orelse return .{ .kind = .none };
    var len = q.len;
    while (parseOneQuant(s[len..])) |extra| len += extra.len;
    q.len = len;
    return q;
}

/// Validate ERE syntax; bash returns status 2 on invalid patterns (#246 review).
pub fn valid(pattern: []const u8) bool {
    var i: usize = 0;
    var at_start = true;
    while (i < pattern.len) {
        const c = pattern[i];
        if (c == '\\') {
            if (i + 1 >= pattern.len) return false;
            i += 2;
            at_start = false;
            continue;
        }
        if (c == '[') {
            const end = glob.findBracketEnd(pattern, i) orelse return false;
            if (end <= i + 1 or (pattern[i + 1] == '^' and end <= i + 2)) return false;
            i = end + 1;
            const q = parseQuant(pattern[i..]);
            if (q.kind == .braces and q.min > q.max) return false;
            if (q.kind == .braces and q.min > q.max) return false;
            if (q.kind == .none and !stackedQuantValid(pattern[i..])) return false;
            i += q.len;
            at_start = false;
            continue;
        }
        if (c == '(') {
            const close = groupClose(pattern[i..]) orelse return false;
            if (!valid(pattern[i + 1 .. i + close])) return false;
            i += close + 1;
            const q = parseQuant(pattern[i..]);
            if (q.kind == .braces and q.min > q.max) return false;
            if (q.kind == .braces and q.min > q.max) return false;
            if (q.kind == .none and !stackedQuantValid(pattern[i..])) return false;
            i += q.len;
            at_start = false;
            continue;
        }
        if (c == '|') {
            at_start = true;
            i += 1;
            continue;
        }
        if (c == ')') return false; // unmatched close at this level
        if (c == '*' or c == '+' or c == '?') {
            if (at_start) return false;
            while (parseOneQuant(pattern[i..])) |q| i += q.len;
            continue;
        }
        if (c == '{') return false; // stray or unterminated brace expression
        const ch = glob.decodeUtf8At(pattern, i);
        i += ch.len;
        const q = parseQuant(pattern[i..]);
        if (q.kind == .braces and q.min > q.max) return false;
        if (q.kind == .none and !stackedQuantValid(pattern[i..])) return false;
        i += q.len;
        at_start = false;
    }
    return true;
}

/// True when no valid quantifier starts here (a trailing unterminated `{...}`
/// after an atom means an invalid brace expression in glibc ERE).
fn stackedQuantValid(s: []const u8) bool {
    if (s.len == 0) return true;
    if (s[0] == '{') return false;
    return true;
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

fn isWordChar(ch: glob.Utf8Char) bool {
    return ch.valid and (ch.cp >= 0x80 or ch.cp == '_' or
        (ch.cp < 0x80 and std.ascii.isAlphanumeric(@intCast(ch.cp))));
}

fn isWordAt(text: []const u8, pos: usize) bool {
    if (pos >= text.len) return false;
    return isWordChar(glob.decodeUtf8At(text, pos));
}

fn atomMatches(atom: []const u8, ch: glob.Utf8Char) bool {
    if (atom.len == 0) return false;
    if (atom[0] == '\\' and atom.len >= 2) {
        const esc = glob.decodeUtf8At(atom, 1);
        if (esc.valid and !ch.valid) return false;
        return switch (esc.cp) {
            'w' => isWordChar(ch),
            'W' => ch.valid and !isWordChar(ch),
            's' => ch.valid and (ch.cp == ' ' or ch.cp == '\t' or ch.cp == '\n' or ch.cp == '\r' or ch.cp == 0x0b or ch.cp == 0x0c),
            'S' => ch.valid and !(ch.cp == ' ' or ch.cp == '\t' or ch.cp == '\n' or ch.cp == '\r' or ch.cp == 0x0b or ch.cp == 0x0c),
            else => esc.valid == ch.valid and esc.cp == ch.cp,
        };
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

    // POSIX leftmost-longest: try every top-level alternative and keep the
    // longest full match, restoring the winning capture set.
    if (topAlt(pat)) |_| {
        const base = snapshot(caps);
        var best: ?usize = null;
        var best_caps = base;
        var start: usize = 0;
        while (true) {
            const bar = topAlt(pat[start..]) orelse pat.len - start;
            const alt = pat[start .. start + bar];
            restore(caps, base);
            if (exec(root, alt, cont, text, pos, caps)) |end| {
                if (best == null or end > best.?) {
                    best = end;
                    best_caps = snapshot(caps);
                }
            }
            if (start + bar == pat.len) break;
            start += bar + 1;
        }
        if (best) |end| {
            caps.* = best_caps;
            return end;
        }
        restore(caps, base);
        return null;
    }

    // Zero-width word-boundary assertions (glibc ERE extensions, #246 review).
    if (pat.len >= 2 and pat[0] == '\\') {
        const prev_word = if (pos > 0) blk: {
            var p = pos - 1;
            while (p > 0 and (text[p] & 0xC0) == 0x80) p -= 1;
            break :blk isWordAt(text, p);
        } else false;
        const next_word = isWordAt(text, pos);
        switch (pat[1]) {
            'b' => {
                if (prev_word == next_word) return null;
                return exec(root, pat[2..], cont, text, pos, caps);
            },
            'B' => {
                if (prev_word != next_word) return null;
                return exec(root, pat[2..], cont, text, pos, caps);
            },
            '<' => {
                if (prev_word or !next_word) return null;
                return exec(root, pat[2..], cont, text, pos, caps);
            },
            '>' => {
                if (!prev_word or next_word) return null;
                return exec(root, pat[2..], cont, text, pos, caps);
            },
            else => {},
        }
    }

    // Anchors apply anywhere in the pattern (e.g. `(^a)`, `x|^a`, `(a$)`).
    if (pat[0] == '^') {
        if (pos != 0) return null;
        return exec(root, pat[1..], cont, text, pos, caps);
    }
    if (pat[0] == '$' and (pat.len == 1 or pat[1] == '|')) {
        if (pos != text.len) return null;
        if (pat.len > 1) return exec(root, pat[1..], cont, text, pos, caps);
        return exec(root, "", cont, text, pos, caps);
    }
    if (pat[0] == '(') {
        const close = groupClose(pat) orelse return null;
        const body = pat[1..close];
        const rest = pat[close + 1 ..];
        const q = parseQuant(rest);
        const after = rest[q.len..];
        const gidx = groupIndex(root, pat);
        if (q.kind == .none) {
            return execGroupOnce(root, body, after, cont, text, pos, caps, gidx);
        }
        return execGroupQuant(root, body, after, cont, text, pos, caps, gidx, q, 0);
    }

    const alen = atomLen(pat);
    if (alen == 0) return null;
    const atom = pat[0..alen];
    const q = parseQuant(pat[alen..]);
    const rest = pat[alen + q.len ..];
    // At end of text only zero-minimum quantifiers can still match (#246 review).
    const min_rep = if (q.kind == .plus) 1 else q.min;
    if (pos >= text.len and (q.kind == .none or min_rep > 0)) return null;
    if (q.kind == .none) {
        const ch = glob.decodeUtf8At(text, pos);
        if (!atomMatches(atom, ch)) return null;
        return exec(root, rest, cont, text, pos + ch.len, caps);
    }
    return execAtomQuant(root, atom, rest, cont, text, pos, caps, q);
}

/// Match one group body (leftmost-longest over its alternatives), record the
/// capture span as body-only, then continue with `after` + `cont`.
fn execGroupOnce(root: []const u8, body: []const u8, after: []const u8, cont: ?[]const u8, text: []const u8, pos: usize, caps: *Captures, gidx: usize) ?usize {
    const base = snapshot(caps);
    var best: ?usize = null;
    var best_caps = base;
    var start: usize = 0;
    while (true) {
        const bar = topAlt(body[start..]) orelse body.len - start;
        const alt = body[start .. start + bar];
        restore(caps, base);
        if (gidx < caps.spans.len) caps.spans[gidx] = .{ pos, pos };
        if (exec(root, alt, null, text, pos, caps)) |group_end| {
            // Capture ends where the GROUP ends, not after `after` (#248 review).
            if (gidx < caps.spans.len) caps.spans[gidx] = .{ pos, group_end };
            if (exec(root, after, cont, text, group_end, caps)) |final_end| {
                if (best == null or final_end > best.?) {
                    best = final_end;
                    best_caps = snapshot(caps);
                }
            }
        }
        if (start + bar == body.len) break;
        start += bar + 1;
    }
    if (best) |end| {
        caps.* = best_caps;
        return end;
    }
    restore(caps, base);
    return null;
}

fn execAtomQuant(root: []const u8, atom: []const u8, rest: []const u8, cont: ?[]const u8, text: []const u8, pos: usize, caps: *Captures, q: Quant) ?usize {
    const max_rep: usize = switch (q.kind) {
        .question => 1,
        .braces => q.max,
        else => @min(text.len - pos + 1, 100000),
    };
    const min = if (q.kind == .plus) @max(q.min, 1) else q.min;

    // Count matches first, then allocate only for the repetitions that
    // actually matched: a non-matching atom on a huge text no longer triggers
    // a page-sized mmap/munmap per start offset (#288).
    var count: usize = 0;
    var p = pos;
    while (count < max_rep and p < text.len) : (count += 1) {
        const ch = glob.decodeUtf8At(text, p);
        if (!atomMatches(atom, ch)) break;
        p += ch.len;
    }
    if (count < min) return null;

    var stack_ends: [65]usize = undefined;
    const heap: ?[]usize = if (count + 1 > stack_ends.len)
        std.heap.page_allocator.alloc(usize, count + 1) catch return null
    else
        null;
    defer if (heap) |h| std.heap.page_allocator.free(h);
    const ends: []usize = heap orelse stack_ends[0 .. count + 1];

    ends[0] = pos;
    p = pos;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const ch = glob.decodeUtf8At(text, p);
        p += ch.len;
        ends[i + 1] = p;
    }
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

/// Backtrack across repetitions and per-repetition alternatives (#248 review).
fn execGroupQuant(root: []const u8, body: []const u8, after: []const u8, cont: ?[]const u8, text: []const u8, pos: usize, caps: *Captures, gidx: usize, q: Quant, done: usize) ?usize {
    if (done > MAX_GROUP_DEPTH) return null;
    const min = if (q.kind == .plus) @max(q.min, 1) else q.min;
    const max_rep: usize = if (q.kind == .question) 1 else if (q.kind == .braces) q.max else MAX_GROUP_DEPTH;

    const base = snapshot(caps);
    var best: ?usize = null;
    var best_caps = base;

    // Stop repeating and match what follows the group.
    if (done >= min) {
        restore(caps, base);
        if (exec(root, after, cont, text, pos, caps)) |end| {
            best = end;
            best_caps = snapshot(caps);
        }
    }

    // Try another repetition, backtracking through each body alternative.
    if (done < max_rep) {
        var start: usize = 0;
        while (true) {
            const bar = topAlt(body[start..]) orelse body.len - start;
            const alt = body[start .. start + bar];
            restore(caps, base);
            if (gidx < caps.spans.len) caps.spans[gidx] = .{ pos, pos };
            if (exec(root, alt, null, text, pos, caps)) |group_end| {
                // Avoid infinite empty-match loops; still allow empty reps to
                // satisfy a minimum like `(a?){2}` on empty text.
                const empty_ok = group_end > pos or done < min;
                if (empty_ok) {
                    if (gidx < caps.spans.len) caps.spans[gidx] = .{ pos, group_end };
                    if (execGroupQuant(root, body, after, cont, text, group_end, caps, gidx, q, done + 1)) |end| {
                        if (best == null or end > best.?) {
                            best = end;
                            best_caps = snapshot(caps);
                        }
                    }
                }
            }
            if (start + bar == body.len) break;
            start += bar + 1;
        }
    }

    if (best) |end| {
        caps.* = best_caps;
        return end;
    }
    restore(caps, base);
    return null;
}

test "regex must-fix cases" {
    var a300: [300]u8 = undefined;
    @memset(&a300, 'a');
    try std.testing.expect(match("a{300}", &a300, null));
    try std.testing.expect(match("(a){300}", &a300, null));
    try std.testing.expect(match("^a+$", &a300, null));
    var caps = Captures{};
    try std.testing.expect(match("(a)b", "ab", &caps));
    try std.testing.expectEqualSlices(u8, "a", "ab"[caps.spans[1].?[0]..caps.spans[1].?[1]]);
    try std.testing.expect(match("(a|ab)+c", "abc", &caps));
    try std.testing.expect(match("(a?){2}", "", null));
    try std.testing.expect(match("(^a)", "a", null));
    try std.testing.expect(match("(a$)", "a", null));
    try std.testing.expect(match("x|^a", "a", null));
    try std.testing.expect(match("a|ab", "ab", &caps));
    try std.testing.expectEqual(@as(usize, 2), caps.spans[0].?[1]);
}
