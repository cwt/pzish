// glob.zig - wildcard pattern matching and expansion

const std = @import("std");
const compat = @import("compat.zig");
const unicode_case = @import("unicode_case.zig");

pub const GlobOptions = struct {
    dotglob: bool = false,
    nocaseglob: bool = false,
    globstar: bool = false,
    failglob: bool = false,
};

pub fn expandGlob(allocator: std.mem.Allocator, pattern: []const u8, opts: GlobOptions) ![][]const u8 {
    // With globstar off (bash default), '**' behaves like '*' (no recursive walk).
    var collapsed: ?[]u8 = null;
    defer if (collapsed) |c| allocator.free(c);
    var effective = pattern;
    if (!opts.globstar and hasActiveDoubleStar(pattern)) {
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(allocator);
        var i: usize = 0;
        while (i < pattern.len) {
            if (pattern[i] == '\\' and i + 1 < pattern.len) {
                try out.appendSlice(allocator, pattern[i .. i + 2]);
                i += 2;
                continue;
            }
            if (pattern[i] == '*') {
                try out.append(allocator, '*');
                while (i < pattern.len and pattern[i] == '*') i += 1;
                continue;
            }
            try out.append(allocator, pattern[i]);
            i += 1;
        }
        collapsed = try out.toOwnedSlice(allocator);
        effective = collapsed.?;
    }

    // check if pattern contains glob characters
    if (!hasActiveGlobChars(effective)) {
        // no (unescaped) glob chars, return as-is
        const result = try allocator.alloc([]const u8, 1);
        errdefer allocator.free(result);
        result[0] = try allocator.dupe(u8, effective);
        return result;
    }

    if (hasActiveDoubleStar(effective)) {
        return expandRecursiveGlob(allocator, effective, opts);
    }
    return expandSimpleGlob(allocator, effective, opts);
}

// Glob character check using lookup table
const glob_char_table: [256]bool = blk: {
    var table: [256]bool = @splat(false);
    table['*'] = true;
    table['?'] = true;
    table['['] = true;
    break :blk table;
};

/// Backslash-escape glob metacharacters in `text` (preserving extglob groups).
pub fn appendGlobEscaped(alloc: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    var i: usize = 0;
    while (i < text.len) {
        if (i + 1 < text.len and text[i + 1] == '(' and
            (text[i] == '@' or text[i] == '?' or text[i] == '*' or text[i] == '+' or text[i] == '!'))
        {
            var depth: usize = 1;
            var j = i + 2;
            while (j < text.len and depth > 0) : (j += 1) {
                if (text[j] == '\\' and j + 1 < text.len) {
                    j += 1;
                    continue;
                }
                if (text[j] == '(') depth += 1 else if (text[j] == ')') depth -= 1;
            }
            if (depth == 0) {
                try out.appendSlice(alloc, text[i..j]);
                i = j;
                continue;
            }
        }
        const c = text[i];
        if (c == '*' or c == '?' or c == '[' or c == ']' or c == '\\') try out.append(alloc, '\\');
        try out.append(alloc, c);
        i += 1;
    }
}

pub inline fn hasGlobChars(pattern: []const u8) bool {
    for (pattern) |c| {
        if (glob_char_table[c]) return true;
    }
    return false;
}

/// Like hasGlobChars, but a backslash-escaped glob character is literal.
/// Patterns built from quoted text (eval.zig FieldBuilder) escape their quoted
/// glob characters this way.
fn hasActiveGlobChars(pattern: []const u8) bool {
    var i: usize = 0;
    while (i < pattern.len) : (i += 1) {
        if (pattern[i] == '\\') {
            i += 1;
        } else if (glob_char_table[pattern[i]]) return true;
    }
    return false;
}

/// An unescaped `**` (`x\**` is a literal star followed by `*`).
/// Only a whole `**` path component is globstar; `src/typ**zig` is an ordinary
/// `*`-style component (#181).
fn hasActiveDoubleStar(pattern: []const u8) bool {
    var i: usize = 0;
    while (i + 1 < pattern.len) : (i += 1) {
        if (pattern[i] == '\\') {
            i += 1;
            continue;
        }
        if (pattern[i] == '*' and pattern[i + 1] == '*') {
            const before_ok = i == 0 or pattern[i - 1] == '/';
            var after = i + 2;
            while (after < pattern.len and pattern[after] == '*') after += 1;
            const after_ok = after == pattern.len or pattern[after] == '/';
            if (before_ok and after_ok) return true;
        }
    }
    return false;
}

/// Remove pattern escapes from a component that has no active glob chars.
fn unescape(allocator: std.mem.Allocator, comp: []const u8) ![]u8 {
    var out = try allocator.alloc(u8, comp.len);
    errdefer allocator.free(out);
    var n: usize = 0;
    var i: usize = 0;
    while (i < comp.len) : (i += 1) {
        if (comp[i] == '\\' and i + 1 < comp.len) i += 1;
        out[n] = comp[i];
        n += 1;
    }
    return allocator.realloc(out, n);
}

fn joinPath(allocator: std.mem.Allocator, prefix: []const u8, name: []const u8) ![]const u8 {
    if (prefix.len == 0 or prefix[prefix.len - 1] == '/')
        return std.fmt.allocPrint(allocator, "{s}{s}", .{ prefix, name });
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ prefix, name });
}

fn isDirPath(path: []const u8) bool {
    const st = std.Io.Dir.cwd().statFile(compat.io(), path, .{}) catch return false;
    return st.kind == .directory;
}

fn freeList(allocator: std.mem.Allocator, list: *std.ArrayList([]const u8)) void {
    for (list.items) |item| allocator.free(item);
    list.deinit(allocator);
}

// Expands one path component at a time. Splitting at the last '/' and opening
// the directory half literally can't do `*/main.zig`: there is no directory
// called `*`, so the pattern silently came back unexpanded.
fn collapseDoubleStar(out: *[512]u8, comp: []const u8) []const u8 {
    if (comp.len > out.len) return comp;
    var n: usize = 0;
    var i: usize = 0;
    while (i < comp.len) {
        if (comp[i] == '\\' and i + 1 < comp.len) {
            out[n] = comp[i];
            n += 1;
            out[n] = comp[i + 1];
            n += 1;
            i += 2;
            continue;
        }
        if (comp[i] == '*' and i + 1 < comp.len and comp[i + 1] == '*') {
            out[n] = '*';
            n += 1;
            while (i < comp.len and comp[i] == '*') : (i += 1) {}
        } else {
            out[n] = comp[i];
            n += 1;
            i += 1;
        }
    }
    return out[0..n];
}

fn appendOwned(allocator: std.mem.Allocator, list: *std.ArrayList([]const u8), s: []const u8) !void {
    const owned = try allocator.dupe(u8, s);
    errdefer allocator.free(owned);
    try list.append(allocator, owned);
}

fn expandSimpleGlob(allocator: std.mem.Allocator, pattern: []const u8, opts: GlobOptions) ![][]const u8 {
    // leading slashes are kept verbatim (`//x` stays `//x`, as in bash)
    var lead: usize = 0;
    while (lead < pattern.len and pattern[lead] == '/') lead += 1;

    // candidate prefixes so far; "" joins as "name", "/" joins as "/name"
    var prefixes = try std.ArrayList([]const u8).initCapacity(allocator, 8);
    errdefer freeList(allocator, &prefixes);
    try appendOwned(allocator, &prefixes, pattern[0..lead]);

    var it = std.mem.splitScalar(u8, pattern[lead..], '/');
    while (it.next()) |comp| {
        const is_last = it.peek() == null;
        if (comp.len == 0 and !is_last) continue; // `a//b` is `a/b`

        var next = try std.ArrayList([]const u8).initCapacity(allocator, 16);
        errdefer freeList(allocator, &next);

        for (prefixes.items) |prefix| {
            if (comp.len == 0) {
                // trailing slash: directories only, keep the slash
                if (isDirPath(prefix)) {
                    const joined = try joinPath(allocator, prefix, "");
                    errdefer allocator.free(joined);
                    try next.append(allocator, joined);
                }
            } else if (!hasActiveGlobChars(comp)) {
                const lit = try unescape(allocator, comp);
                defer allocator.free(lit);
                const joined = try joinPath(allocator, prefix, lit);
                if (std.Io.Dir.cwd().access(compat.io(), joined, .{})) |_| {
                    try next.append(allocator, joined);
                } else |_| allocator.free(joined);
            } else {
                const dir_path = if (prefix.len == 0) "." else prefix;
                var dir = std.Io.Dir.cwd().openDir(compat.io(), dir_path, .{ .iterate = true }) catch continue;
                defer dir.close(compat.io());

                // A leading '.' is only matched by a literal '.' or dotglob.
                const matches_dot = comp[0] == '.' or opts.dotglob;
                var pbuf: [512]u8 = undefined;
                const comp_pat = collapseDoubleStar(&pbuf, comp);
                var iter = dir.iterate();
                while (try iter.next(compat.io())) |entry| {
                    if (entry.name.len > 0 and entry.name[0] == '.' and !matches_dot) continue;
                    const matched = if (opts.nocaseglob)
                        matchGlobNocase(comp_pat, entry.name)
                    else
                        matchGlob(comp_pat, entry.name);
                    if (!matched) continue;
                    // an intermediate component has to be enterable
                    if (!is_last and entry.kind != .directory and entry.kind != .sym_link) continue;
                    const joined = try joinPath(allocator, prefix, entry.name);
                    errdefer allocator.free(joined);
                    try next.append(allocator, joined);
                }
            }
        }

        freeList(allocator, &prefixes);
        prefixes = next;
    }

    std.mem.sort([]const u8, prefixes.items, {}, stringLessThan);
    return try prefixes.toOwnedSlice(allocator);
}

fn expandRecursiveGlob(allocator: std.mem.Allocator, pattern: []const u8, opts: GlobOptions) ![][]const u8 {
    var results = try std.ArrayList([]const u8).initCapacity(allocator, 16);
    errdefer {
        for (results.items) |item| allocator.free(item);
        results.deinit(allocator);
    }

    // split on the first unescaped **
    var star_star_idx: ?usize = null;
    var i: usize = 0;
    while (i + 1 < pattern.len) : (i += 1) {
        if (pattern[i] == '\\') {
            i += 1;
            continue;
        }
        if (pattern[i] == '*' and pattern[i + 1] == '*') {
            star_star_idx = i;
            break;
        }
    }
    const sp = star_star_idx orelse return error.InvalidPattern;
    const prefix = pattern[0..sp];
    // `**/x`: the suffix is a filename, so it must not keep the '/'
    const dirs_only_glob = std.mem.endsWith(u8, pattern, "**/");
    const suffix = std.mem.trim(u8, pattern[sp + 2 ..], "/");

    // Expand wildcard components in the prefix as directories.
    const starts = if (hasActiveGlobChars(prefix)) blk: {
        const pe = try std.fmt.allocPrint(allocator, "{s}/", .{prefix});
        defer allocator.free(pe);
        break :blk try expandSimpleGlob(allocator, pe, opts);
    } else blk: {
        const arr = try allocator.alloc([]const u8, 1);
        errdefer allocator.free(arr);
        const start_dir = if (prefix.len > 0 and prefix[prefix.len - 1] == '/')
            prefix[0 .. prefix.len - 1]
        else if (prefix.len > 0)
            prefix
        else
            ".";
        arr[0] = try allocator.dupe(u8, start_dir);
        break :blk arr;
    };
    defer {
        for (starts) |s| allocator.free(s);
        allocator.free(starts);
    }

    for (starts) |start_dir| {
        const dir_path = if (start_dir.len > 0 and start_dir[start_dir.len - 1] == '/')
            start_dir[0 .. start_dir.len - 1]
        else
            start_dir;
        if (std.mem.indexOfScalar(u8, suffix, '/')) |slash| {
            // `**/src/types.zig`: ** matches zero or more directory levels,
            // then the remaining components are matched from each level (#181).
            const head = suffix[0..slash];
            const rest = suffix[slash + 1 ..];
            var dirs: std.ArrayListUnmanaged([]const u8) = .empty;
            defer {
                for (dirs.items) |d| allocator.free(d);
                dirs.deinit(allocator);
            }
            // Include the zero-level `**` match (`src` relative to start_dir).
            const zero_level = if (std.mem.eql(u8, dir_path, "."))
                try allocator.dupe(u8, head)
            else
                try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir_path, head });
            if (std.Io.Dir.cwd().access(compat.io(), zero_level, .{})) |_| {
                try dirs.append(allocator, zero_level);
            } else |_| allocator.free(zero_level);
            try walkRecursive(allocator, &dirs, dir_path, head, 0, opts, true);
            for (dirs.items) |d| {
                const full = if (std.mem.eql(u8, d, "."))
                    try allocator.dupe(u8, rest)
                else
                    try std.fmt.allocPrint(allocator, "{s}/{s}", .{ d, rest });
                var keep_full = false;
                defer if (!keep_full) allocator.free(full);
                if (hasActiveGlobChars(rest)) {
                    const tail = try expandSimpleGlob(allocator, full, opts);
                    defer {
                        for (tail) |t| allocator.free(t);
                        allocator.free(tail);
                    }
                    for (tail) |t| {
                        const owned = try allocator.dupe(u8, t);
                        errdefer allocator.free(owned);
                        try results.append(allocator, owned);
                    }
                } else {
                    std.Io.Dir.cwd().access(compat.io(), full, .{}) catch continue;
                    try results.append(allocator, full);
                    keep_full = true;
                }
            }
        } else {
            try walkRecursive(allocator, &results, dir_path, suffix, 0, opts, dirs_only_glob);
        }
    }

    std.mem.sort([]const u8, results.items, {}, stringLessThan);
    // Deduplicate overlapping `**` matches (zero-level vs recursive walk).
    var w: usize = 0;
    for (results.items) |item| {
        if (w > 0 and std.mem.eql(u8, results.items[w - 1], item)) {
            allocator.free(item);
            continue;
        }
        results.items[w] = item;
        w += 1;
    }
    results.items.len = w;
    return try results.toOwnedSlice(allocator);
}

const MAX_GLOB_DEPTH: u8 = 32; // prevent runaway recursion

fn walkRecursive(
    allocator: std.mem.Allocator,
    results: *std.ArrayList([]const u8),
    dir_path: []const u8,
    file_pattern: []const u8,
    depth: u8,
    opts: GlobOptions,
    dirs_only: bool,
) !void {
    // depth limit to prevent stack overflow on deep/cyclic trees
    if (depth >= MAX_GLOB_DEPTH) return;

    const clean_dir = if (std.mem.startsWith(u8, dir_path, "./")) dir_path[2..] else dir_path;
    var dir = std.Io.Dir.cwd().openDir(compat.io(), clean_dir, .{ .iterate = true }) catch return;
    defer dir.close(compat.io());

    var iter = dir.iterate();
    while (try iter.next(compat.io())) |entry| {
        const full_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ clean_dir, entry.name });
        defer allocator.free(full_path);

        // skip hidden files unless explicitly in pattern
        // (length-guarded like the same check in expandGlob — indexing [0] on an
        // empty name is an out-of-bounds read)
        if (entry.name.len > 0 and entry.name[0] == '.' and
            (file_pattern.len == 0 or file_pattern[0] != '.') and !opts.dotglob)
        {
            continue;
        }

        // only recurse into real directories, skip symlinks to avoid loops
        if (entry.kind == .directory) {
            try walkRecursive(allocator, results, full_path, file_pattern, depth + 1, opts, dirs_only);
        }

        // check if file matches pattern
        const matched = if (opts.nocaseglob)
            matchGlobNocase(file_pattern, entry.name)
        else
            matchGlob(file_pattern, entry.name);
        if (file_pattern.len == 0 or matched) {
            if (dirs_only and entry.kind != .directory) continue;
            // Don't prefix matched names with `./` when the globstar started
            // at the working directory (#181).
            const path_to_emit = if (std.mem.eql(u8, clean_dir, "."))
                entry.name
            else
                full_path;
            const result = if (dirs_only and file_pattern.len == 0)
                try std.fmt.allocPrint(allocator, "{s}/", .{path_to_emit})
            else
                try allocator.dupe(u8, path_to_emit);
            errdefer allocator.free(result);
            try results.append(allocator, result);
        }
    }
}

/// A decoded UTF-8 character or a single invalid raw byte (`valid == false`).
/// Keeping `valid` prevents an invalid byte like 0xE0 from falsely matching
/// Latin-1 U+00E0 ('à').
pub const Utf8Char = struct {
    cp: u21,
    len: usize,
    valid: bool,
};

pub inline fn decodeUtf8At(s: []const u8, pos: usize) Utf8Char {
    const b0 = s[pos];
    if (b0 < 0x80) return .{ .cp = b0, .len = 1, .valid = true };
    const len = std.unicode.utf8ByteSequenceLength(b0) catch return .{ .cp = b0, .len = 1, .valid = false };
    if (pos + len > s.len) return .{ .cp = b0, .len = 1, .valid = false };
    const cp = std.unicode.utf8Decode(s[pos .. pos + len]) catch return .{ .cp = b0, .len = 1, .valid = false };
    return .{ .cp = cp, .len = len, .valid = true };
}

/// Step backward one UTF-8 character (or one invalid byte) from `pos` in O(1).
pub fn prevUtf8Boundary(s: []const u8, pos: usize) usize {
    if (pos == 0) return 0;
    if (s[pos - 1] < 0x80) return pos - 1;
    var back: usize = 2;
    while (back <= 4 and back <= pos) : (back += 1) {
        const start = pos - back;
        const ch = decodeUtf8At(s, start);
        if (ch.valid and ch.len == back) return start;
    }
    return pos - 1;
}

/// Find the index of the closing `]` for a bracket expression starting at
/// `pattern[open_pos] == '['`, skipping leading `!`/`^`, leading literal `]`,
/// and nested POSIX `[:...:]`, `[....]`, and `[=...=]` sub-expressions.
pub fn findBracketEnd(pattern: []const u8, open_pos: usize) ?usize {
    var i = open_pos + 1;
    if (i < pattern.len and (pattern[i] == '!' or pattern[i] == '^')) i += 1;
    if (i < pattern.len and pattern[i] == ']') i += 1;
    while (i < pattern.len) {
        if (pattern[i] == ']') return i;
        if (pattern[i] == '\\' and i + 1 < pattern.len) {
            i += 1 + decodeUtf8At(pattern, i + 1).len;
            continue;
        }
        if (pattern[i] == '[' and i + 1 < pattern.len) {
            const tag = pattern[i + 1];
            if (tag == ':' or tag == '.' or tag == '=') {
                var j = i + 2;
                var found: ?usize = null;
                while (j + 1 < pattern.len) {
                    if (pattern[j] == tag and pattern[j + 1] == ']') {
                        found = j + 2;
                        break;
                    }
                    j += decodeUtf8At(pattern, j).len;
                }
                if (found) |next_i| {
                    i = next_i;
                    continue;
                }
            }
        }
        i += decodeUtf8At(pattern, i).len;
    }
    return null;
}

fn isPosixUpper(cp: u21) bool {
    return (cp >= 'A' and cp <= 'Z') or
        (cp >= 0x00C0 and cp <= 0x00D6) or
        (cp >= 0x00D8 and cp <= 0x00DE) or
        (cp >= 0x0100 and cp <= 0x012E and (cp & 1) == 0) or
        (cp >= 0x0132 and cp <= 0x0136 and (cp & 1) == 0) or
        (cp >= 0x0139 and cp <= 0x0147 and (cp & 1) == 1) or
        (cp >= 0x014A and cp <= 0x0176 and (cp & 1) == 0) or
        cp == 0x0178 or
        (cp >= 0x0179 and cp <= 0x017D and (cp & 1) == 1) or
        (cp >= 0x0391 and cp <= 0x03A1) or
        (cp >= 0x03A3 and cp <= 0x03AB) or
        (cp >= 0x0400 and cp <= 0x042F) or
        (cp >= 0x0531 and cp <= 0x0556) or
        (cp >= 0xFF21 and cp <= 0xFF3A);
}

fn isPosixLower(cp: u21) bool {
    return (cp >= 'a' and cp <= 'z') or
        (cp >= 0x00DF and cp <= 0x00F6) or
        (cp >= 0x00F8 and cp <= 0x00FF) or
        (cp >= 0x0101 and cp <= 0x012F and (cp & 1) == 1) or
        (cp >= 0x0133 and cp <= 0x0137 and (cp & 1) == 1) or
        (cp >= 0x013A and cp <= 0x0148 and (cp & 1) == 0) or
        (cp >= 0x014B and cp <= 0x0177 and (cp & 1) == 1) or
        (cp >= 0x017A and cp <= 0x017E and (cp & 1) == 0) or
        (cp >= 0x03B1 and cp <= 0x03C1) or
        (cp >= 0x03C3 and cp <= 0x03CB) or
        (cp >= 0x0430 and cp <= 0x045F) or
        (cp >= 0x0561 and cp <= 0x0587) or
        (cp >= 0xFF41 and cp <= 0xFF5A);
}

fn isPosixAlpha(cp: u21) bool {
    return isPosixUpper(cp) or isPosixLower(cp) or
        (cp >= 0x0100 and cp <= 0x02AF) or
        (cp >= 0x0370 and cp <= 0x03FF) or
        (cp >= 0x0400 and cp <= 0x052F) or
        (cp >= 0x0531 and cp <= 0x0587) or
        (cp >= 0x05D0 and cp <= 0x05EA) or
        (cp >= 0x0620 and cp <= 0x064A) or
        (cp >= 0x066E and cp <= 0x06D5) or
        (cp >= 0x0904 and cp <= 0x0939) or
        (cp >= 0x0958 and cp <= 0x0961) or
        (cp >= 0x0972 and cp <= 0x097F) or
        (cp >= 0x0985 and cp <= 0x09B9) or
        (cp >= 0x0A05 and cp <= 0x0A39) or
        (cp >= 0x0A85 and cp <= 0x0AB9) or
        (cp >= 0x0B05 and cp <= 0x0B39) or
        (cp >= 0x0B85 and cp <= 0x0BB9) or
        (cp >= 0x0C05 and cp <= 0x0C39) or
        (cp >= 0x0C85 and cp <= 0x0CB9) or
        (cp >= 0x0D05 and cp <= 0x0D3A) or
        (cp >= 0x0E01 and cp <= 0x0E30) or
        (cp >= 0x0E32 and cp <= 0x0E33) or
        (cp >= 0x0E40 and cp <= 0x0E46) or
        (cp >= 0x0E81 and cp <= 0x0EB0) or
        (cp >= 0x0EB2 and cp <= 0x0EB3) or
        (cp >= 0x0EC0 and cp <= 0x0EC6) or
        (cp >= 0x0EDC and cp <= 0x0EDF) or
        (cp >= 0x1000 and cp <= 0x102A) or
        (cp >= 0x10A0 and cp <= 0x10FA) or
        (cp >= 0x1100 and cp <= 0x11FF) or
        (cp >= 0x1200 and cp <= 0x137C) or
        (cp >= 0x1780 and cp <= 0x17B3) or
        (cp >= 0x1E00 and cp <= 0x1EFF) or
        (cp >= 0x1F00 and cp <= 0x1FFF) or
        (cp >= 0x3041 and cp <= 0x3096) or
        (cp >= 0x30A1 and cp <= 0x30FA) or
        (cp >= 0x3105 and cp <= 0x312F) or
        (cp >= 0x3131 and cp <= 0x318E) or
        (cp >= 0x3400 and cp <= 0x4DBF) or
        (cp >= 0x4E00 and cp <= 0x9FFF) or
        (cp >= 0xAC00 and cp <= 0xD7A3) or
        (cp >= 0xF900 and cp <= 0xFAFF) or
        (cp >= 0xFF66 and cp <= 0xFFDC) or
        (cp >= 0x20000 and cp <= 0x323AF);
}

fn isPosixSpace(cp: u21) bool {
    return cp == ' ' or
        (cp >= 0x09 and cp <= 0x0D) or
        cp == 0x1680 or
        (cp >= 0x2000 and cp <= 0x200A) or
        cp == 0x2028 or
        cp == 0x2029 or
        cp == 0x202F or
        cp == 0x205F or
        cp == 0x3000;
}

fn isPosixCntrl(cp: u21) bool {
    return cp <= 0x1F or (cp >= 0x7F and cp <= 0x9F);
}

fn isPosixDigit(cp: u21) bool {
    return cp >= '0' and cp <= '9';
}

fn matchPosixClass(name: []const u8, cp: u21) bool {
    if (std.mem.eql(u8, name, "alnum")) return isPosixAlpha(cp) or isPosixDigit(cp);
    if (std.mem.eql(u8, name, "alpha")) return isPosixAlpha(cp);
    if (std.mem.eql(u8, name, "ascii")) return cp <= 0x7F;
    if (std.mem.eql(u8, name, "blank")) return cp == ' ' or cp == '\t' or cp == 0x1680 or (cp >= 0x2000 and cp <= 0x200A) or cp == 0x202F or cp == 0x205F or cp == 0x3000;
    if (std.mem.eql(u8, name, "cntrl")) return isPosixCntrl(cp);
    if (std.mem.eql(u8, name, "digit")) return isPosixDigit(cp);
    if (std.mem.eql(u8, name, "graph")) return cp > 0x20 and !isPosixCntrl(cp) and !isPosixSpace(cp);
    if (std.mem.eql(u8, name, "lower")) return isPosixLower(cp);
    if (std.mem.eql(u8, name, "print")) return cp >= 0x20 and !isPosixCntrl(cp) and cp != 0x2028 and cp != 0x2029;
    if (std.mem.eql(u8, name, "punct")) return cp > 0x20 and !isPosixCntrl(cp) and !isPosixSpace(cp) and !isPosixAlpha(cp) and !isPosixDigit(cp);
    if (std.mem.eql(u8, name, "space")) return isPosixSpace(cp);
    if (std.mem.eql(u8, name, "upper")) return isPosixUpper(cp);
    if (std.mem.eql(u8, name, "word")) return isPosixAlpha(cp) or isPosixDigit(cp) or cp == '_';
    if (std.mem.eql(u8, name, "xdigit")) return isPosixDigit(cp) or (cp >= 'a' and cp <= 'f') or (cp >= 'A' and cp <= 'F');
    return false;
}

/// Match a decoded UTF-8 character against the body of `[...]` (after any
/// leading `!`/`^` and before the closing `]`). Shared by glob and `=~` regex.
pub fn matchBracketBody(body: []const u8, negated: bool, ch: Utf8Char) bool {
    var i: usize = 0;
    var matched = false;
    while (i < body.len) {
        if (body[i] == '[' and i + 1 < body.len) {
            const tag = body[i + 1];
            if (tag == ':' or tag == '=' or tag == '.') {
                var j = i + 2;
                var close_pos: ?usize = null;
                while (j + 1 < body.len) {
                    if (body[j] == tag and body[j + 1] == ']') {
                        close_pos = j;
                        break;
                    }
                    j += decodeUtf8At(body, j).len;
                }
                if (close_pos) |k| {
                    const inner = body[i + 2 .. k];
                    if (tag == ':') {
                        if (ch.valid and matchPosixClass(inner, ch.cp)) {
                            matched = true;
                            break;
                        }
                    } else if (inner.len > 0) {
                        const c = decodeUtf8At(inner, 0);
                        if (c.len == inner.len and ch.valid == c.valid and ch.cp == c.cp) {
                            matched = true;
                            break;
                        }
                    }
                    i = k + 2;
                    continue;
                }
            }
        }
        if (body[i] == '\\' and i + 1 < body.len) {
            const esc = decodeUtf8At(body, i + 1);
            if (ch.valid and esc.valid and ch.cp == esc.cp) {
                matched = true;
                break;
            }
            i += 1 + esc.len;
            continue;
        }
        const c1 = decodeUtf8At(body, i);
        const next_i = i + c1.len;
        if (next_i < body.len and body[next_i] == '-' and next_i + 1 < body.len) {
            const c2 = decodeUtf8At(body, next_i + 1);
            if (ch.valid and c1.valid and c2.valid and ch.cp >= c1.cp and ch.cp <= c2.cp) {
                matched = true;
                break;
            }
            i = next_i + 1 + c2.len;
        } else {
            if (ch.valid == c1.valid and ch.cp == c1.cp) {
                matched = true;
                break;
            }
            i = next_i;
        }
    }
    return if (negated) !matched else matched;
}

pub fn isIfsChar(ifs: []const u8, ch: Utf8Char) bool {
    if (ch.valid and ch.cp < 0x80) {
        return std.mem.indexOfScalar(u8, ifs, @intCast(ch.cp)) != null;
    }
    var i: usize = 0;
    while (i < ifs.len) {
        const d = decodeUtf8At(ifs, i);
        if (d.valid == ch.valid and d.cp == ch.cp) return true;
        i += d.len;
    }
    return false;
}

pub inline fn isIfsWhitespace(ifs: []const u8, ch: Utf8Char) bool {
    return ch.valid and
        (ch.cp == ' ' or ch.cp == '\t' or ch.cp == '\n' or ch.cp == '\r' or ch.cp == 0x0b or ch.cp == 0x0c) and
        std.mem.indexOfScalar(u8, ifs, @intCast(ch.cp)) != null;
}

/// POSIX / UTF-8-aware `$IFS` field splitter: IFS whitespace runs collapse and
/// trim at ends; each non-whitespace IFS character separates exactly one field
/// (so consecutive non-whitespace delimiters yield empty fields).
pub const IfsSplitter = struct {
    s: []const u8,
    ifs: []const u8,
    pos: usize = 0,
    done: bool = false,

    pub fn init(s: []const u8, ifs: []const u8) IfsSplitter {
        return .{ .s = s, .ifs = ifs };
    }

    fn skipWs(self: *IfsSplitter) void {
        while (self.pos < self.s.len) {
            const ch = decodeUtf8At(self.s, self.pos);
            if (!isIfsWhitespace(self.ifs, ch)) break;
            self.pos += ch.len;
        }
    }

    pub fn next(self: *IfsSplitter) ?[]const u8 {
        if (self.done) return null;
        if (self.ifs.len == 0) {
            self.done = true;
            return if (self.s.len > 0) self.s else null;
        }
        self.skipWs();
        if (self.pos >= self.s.len) {
            self.done = true;
            return null;
        }
        const start = self.pos;
        while (self.pos < self.s.len) {
            const ch = decodeUtf8At(self.s, self.pos);
            if (isIfsChar(self.ifs, ch)) break;
            self.pos += ch.len;
        }
        const field_end = self.pos;
        self.skipWs();
        if (self.pos < self.s.len) {
            const ch = decodeUtf8At(self.s, self.pos);
            if (isIfsChar(self.ifs, ch) and !isIfsWhitespace(self.ifs, ch)) {
                self.pos += ch.len;
                self.skipWs();
            }
        }
        return self.s[start..field_end];
    }
};

/// Match a shell glob against `text`. Standard globs run in O(|pattern| * |text|)
/// using iterative star backtracking (no recursion, no exponential blowup on `*a*a*...`);
/// extglob groups (`?(...)`, `*(...)`, `+(...)`, `@(...)`, `!(...)`) recurse via `matchExtGlob`.
const MemoEntry = struct {
    key: u64 = 0,
    pat: []const u8 = "",
    txt: []const u8 = "",
    depth: usize = 0,
    nocase: bool = false,
    value: bool = false,
    gen: u32 = 0,
};
var memo_table: [4096]MemoEntry = undefined;
var memo_gen: u32 = 0;

fn nextMemoGen() void {
    memo_gen +%= 1;
    if (memo_gen == 0) {
        memo_table = std.mem.zeroes([4096]MemoEntry);
        memo_gen = 1;
    }
}

fn memoKey(pattern: []const u8, text: []const u8, depth: usize, nocase: bool) u64 {
    var h = std.hash.Wyhash.init(0);
    h.update(std.mem.asBytes(&pattern.ptr));
    h.update(std.mem.asBytes(&pattern.len));
    h.update(std.mem.asBytes(&text.ptr));
    h.update(std.mem.asBytes(&text.len));
    h.update(std.mem.asBytes(&depth));
    h.update(&.{@intFromBool(nocase)});
    return h.final();
}

pub fn matchGlob(pattern: []const u8, text: []const u8) bool {
    nextMemoGen();
    return matchGlobDepth(pattern, text, 0, false);
}

/// Case-insensitive glob match for `nocaseglob` (#181).
pub fn matchGlobNocase(pattern: []const u8, text: []const u8) bool {
    nextMemoGen();
    return matchGlobDepth(pattern, text, 0, true);
}

/// Backtracking glob matcher with bash extglob support (#181).
fn matchGlobDepth(pattern: []const u8, text: []const u8, depth: usize, nocase: bool) bool {
    if (depth > 64) return false;
    // Memoize (pattern suffix, text suffix) so nested extglob backtracking
    // stays polynomial instead of exponential (#185).
    const key = memoKey(pattern, text, depth, nocase);
    const slot = &memo_table[@intCast(key % memo_table.len)];
    // Verify the actual key components, not just the 64-bit hash, so a hash
    // collision can never produce a false glob match (#257).
    if (slot.gen == memo_gen and slot.key == key and slot.depth == depth and
        slot.nocase == nocase and std.mem.eql(u8, slot.pat, pattern) and
        std.mem.eql(u8, slot.txt, text)) return slot.value;
    const result = matchGlobDepthImpl(pattern, text, depth, nocase);
    slot.* = .{
        .key = key,
        .pat = pattern,
        .txt = text,
        .depth = depth,
        .nocase = nocase,
        .value = result,
        .gen = memo_gen,
    };
    return result;
}

fn matchGlobDepthImpl(pattern: []const u8, text: []const u8, depth: usize, nocase: bool) bool {
    var p: usize = 0;
    var t: usize = 0;
    var star_p: ?usize = null;
    var star_t: usize = 0;

    while (t < text.len) {
        if (p < pattern.len and pattern[p] == '*') {
            while (p < pattern.len and pattern[p] == '*') p += 1;
            star_p = p;
            star_t = t;
            continue;
        }
        if (p < pattern.len) {
            if (isExtGlobStart(pattern, p)) {
                if (tryExtGlob(pattern, p, text, t, depth, nocase)) return true;
                // Extglob failed to lead to a full match; backtrack to a '*'
                // if one exists, otherwise fail.
                if (star_p) |sp| {
                    p = sp;
                    star_t += decodeUtf8At(text, star_t).len;
                    t = star_t;
                    continue;
                }
                return false;
            } else if (matchOne(pattern, p, text, t, nocase)) |next_p| {
                p = next_p;
                t += decodeUtf8At(text, t).len;
                continue;
            }
        }
        if (star_p) |sp| {
            p = sp;
            star_t += decodeUtf8At(text, star_t).len;
            t = star_t;
            continue;
        }
        return false;
    }
    return patternMatchesEmpty(pattern, p, depth, nocase);
}

/// Try every viable end position of an extglob group (longest first) and
/// check whether the rest of the pattern matches the rest of the text.
fn tryExtGlob(pattern: []const u8, p: usize, text: []const u8, t: usize, depth: usize, nocase: bool) bool {
    const op = pattern[p];
    const open = p + 1;
    const close = extGlobClose(pattern, open) orelse return false;
    const body = pattern[open + 1 .. close];
    const after = close + 1;

    var ends: [256]usize = undefined;
    var n: usize = 0;
    var cand: [256]usize = undefined;

    if (op == '@' or op == '?') {
        n = extAlternativeEnds(body, text, t, &ends, ends.len, depth, nocase);
        if (op == '?' and n < ends.len) {
            ends[n] = t;
            n += 1;
        }
    } else if (op == '!') {
        // Bash `!(pat)` consumes the longest prefix NOT matched by pat, so
        // `!(a)b` matches `xb` (#243). Offer every non-excluded end position.
        const c = extAlternativeEnds(body, text, t, &cand, cand.len, depth, nocase);
        var e = t;
        while (e <= text.len) {
            var excluded = false;
            for (cand[0..c]) |ce| if (ce == e) {
                excluded = true;
                break;
            };
            if (!excluded and n < ends.len) {
                ends[n] = e;
                n += 1;
            }
            if (e == text.len) break;
            e += decodeUtf8At(text, e).len;
        }
    } else {
        // *(...) / +(...) : collect all repetition lengths at every step so
        // the suffix can backtrack (#181).
        if (op == '*') {
            ends[n] = t;
            n += 1;
        }
        var step_starts: [32]usize = undefined;
        var ns: usize = 0;
        step_starts[ns] = t;
        ns += 1;
        var si: usize = 0;
        while (si < ns and n < ends.len) : (si += 1) {
            const cur = step_starts[si];
            const c = extAlternativeEnds(body, text, cur, &cand, @min(cand.len, ends.len - n), depth, nocase);
            var ci = c;
            while (ci > 0) : (ci -= 1) {
                const e = cand[ci - 1];
                if (e <= cur) continue;
                var dup = false;
                for (ends[0..n]) |x| if (x == e) {
                    dup = true;
                    break;
                };
                if (!dup) {
                    ends[n] = e;
                    n += 1;
                }
                if (ns < step_starts.len) {
                    var ds = false;
                    for (step_starts[0..ns]) |x| if (x == e) {
                        ds = true;
                        break;
                    };
                    if (!ds) {
                        step_starts[ns] = e;
                        ns += 1;
                    }
                }
            }
        }
        var a: usize = 0;
        while (a + 1 < n) : (a += 1) {
            var b = a;
            while (b > 0 and ends[b - 1] < ends[b]) : (b -= 1) {
                const tmp = ends[b];
                ends[b] = ends[b - 1];
                ends[b - 1] = tmp;
            }
        }
    }

    var i = n;
    while (i > 0) {
        i -= 1;
        const end = ends[i];
        if (matchGlobDepth(pattern[after..], text[end..], depth + 1, nocase)) return true;
    }
    return false;
}

/// True when pattern[p..] can match zero text characters ('*' or '?(...)').
fn patternMatchesEmpty(pattern: []const u8, start: usize, depth: usize, nocase: bool) bool {
    var p = start;
    while (p < pattern.len) {
        if (isExtGlobStart(pattern, p)) {
            return tryExtGlob(pattern, p, "", 0, depth + 1, nocase);
        } else if (pattern[p] == '*') {
            p += 1;
        } else return false;
    }
    return true;
}

fn isExtGlobStart(pattern: []const u8, p: usize) bool {
    if (p + 1 >= pattern.len or pattern[p + 1] != '(') return false;
    return switch (pattern[p]) {
        '@', '?', '*', '+', '!' => true,
        else => false,
    };
}

/// Find the ')' matching the '(' at `open` in an extglob group.
fn extGlobClose(pattern: []const u8, open: usize) ?usize {
    var depth: usize = 1;
    var i = open + 1;
    while (i < pattern.len) : (i += 1) {
        if (pattern[i] == '\\' and i + 1 < pattern.len) {
            i += 1;
            continue;
        }
        if (pattern[i] == '(') depth += 1 else if (pattern[i] == ')') {
            depth -= 1;
            if (depth == 0) return i;
        }
    }
    return null;
}

/// Collect all text end positions reachable by any top-level '|' alternative
/// matching a prefix of text[t..], longest first (#181).
fn extAlternativeEnds(body: []const u8, text: []const u8, t: usize, ends: *[256]usize, max: usize, depth: usize, nocase: bool) usize {
    var n: usize = 0;
    var paren_depth: usize = 0;
    var alt_start: usize = 0;
    var i: usize = 0;
    while (i <= body.len) : (i += 1) {
        const at_end = i == body.len;
        const c: u8 = if (at_end) '|' else body[i];
        if (!at_end) {
            if (c == '\\' and i + 1 < body.len) {
                i += 1;
                continue;
            }
            if (c == '(') paren_depth += 1 else if (c == ')') {
                if (paren_depth > 0) paren_depth -= 1;
            }
        }
        if (paren_depth == 0 and (c == '|' or at_end)) {
            const alt = body[alt_start..i];
            var te = text.len;
            while (te >= t) {
                if (matchGlobDepth(alt, text[t..te], depth + 1, nocase)) {
                    var dup = false;
                    for (ends[0..n]) |e| if (e == te) {
                        dup = true;
                        break;
                    };
                    if (!dup and n < max) {
                        ends[n] = te;
                        n += 1;
                    }
                }
                if (te == t) break;
                te -= 1;
            }
            alt_start = i + 1;
        }
    }
    var a: usize = 0;
    while (a + 1 < n) : (a += 1) {
        var b = a;
        while (b > 0 and ends[b - 1] < ends[b]) : (b -= 1) {
            const tmp = ends[b];
            ends[b] = ends[b - 1];
            ends[b - 1] = tmp;
        }
    }
    return n;
}

/// Match exactly one pattern atom (escape, '?', bracket class, or literal)
/// against one UTF-8 character of text; returns the next pattern index.
fn matchOne(pattern: []const u8, p_idx: usize, text: []const u8, t_idx: usize, nocase: bool) ?usize {
    const p_char = pattern[p_idx];

    // `\c` matches c literally (POSIX). Quoted pattern text reaches here
    // escaped this way (eval.zig patternFromWord): `[[ ax == a"*" ]]` is false.
    if (p_char == '\\' and p_idx + 1 < pattern.len) {
        const p_esc = decodeUtf8At(pattern, p_idx + 1);
        const t = decodeUtf8At(text, t_idx);
        if (p_esc.valid != t.valid or p_esc.cp != t.cp) return null;
        return p_idx + 1 + p_esc.len;
    }

    if (p_char == '?') return p_idx + 1;

    if (p_char == '[') {
        // Character class (supports leading `!`/`^`, leading literal `]`, and POSIX classes).
        if (findBracketEnd(pattern, p_idx)) |close_idx| {
            const char_class = pattern[p_idx + 1 .. close_idx];
            const t = decodeUtf8At(text, t_idx);
            if (!matchCharClass(char_class, t)) return null;
            return close_idx + 1;
        }
        // Unclosed '[' matches literally.
        const t = decodeUtf8At(text, t_idx);
        if (!t.valid or t.cp != '[') return null;
        return p_idx + 1;
    }

    // Literal UTF-8 character.
    const p = decodeUtf8At(pattern, p_idx);
    const t = decodeUtf8At(text, t_idx);
    const pc = if (nocase and p.valid) unicode_case.toLower(p.cp) else p.cp;
    const tc = if (nocase and t.valid) unicode_case.toLower(t.cp) else t.cp;
    if (p.valid != t.valid or pc != tc) return null;
    return p_idx + p.len;
}

fn matchCharClass(class: []const u8, ch: Utf8Char) bool {
    if (class.len == 0) return false;
    const negated = class[0] == '!' or class[0] == '^';
    const body = if (negated) class[1..] else class;
    return matchBracketBody(body, negated, ch);
}

fn stringLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

// free expanded glob results
pub fn freeGlobResults(allocator: std.mem.Allocator, results: [][]const u8) void {
    for (results) |item| {
        allocator.free(item);
    }
    allocator.free(results);
}

test "decodeUtf8At and prevUtf8Boundary handle valid and invalid UTF-8" {
    const s = "aก\xff🦀";
    try std.testing.expectEqual(Utf8Char{ .cp = 'a', .len = 1, .valid = true }, decodeUtf8At(s, 0));
    try std.testing.expectEqual(Utf8Char{ .cp = 0x0e01, .len = 3, .valid = true }, decodeUtf8At(s, 1));
    try std.testing.expectEqual(Utf8Char{ .cp = 0xff, .len = 1, .valid = false }, decodeUtf8At(s, 4));
    try std.testing.expectEqual(Utf8Char{ .cp = 0x1f980, .len = 4, .valid = true }, decodeUtf8At(s, 5));

    try std.testing.expectEqual(@as(usize, 5), prevUtf8Boundary(s, 9));
    try std.testing.expectEqual(@as(usize, 4), prevUtf8Boundary(s, 5));
    try std.testing.expectEqual(@as(usize, 1), prevUtf8Boundary(s, 4));
    try std.testing.expectEqual(@as(usize, 0), prevUtf8Boundary(s, 1));
    try std.testing.expectEqual(@as(usize, 0), prevUtf8Boundary(s, 0));
}

test "matchGlob handles UTF-8 wildcards, classes, escapes, and invalid bytes" {
    try std.testing.expect(matchGlob("?", "ก"));
    try std.testing.expect(matchGlob("?", "🦀"));
    try std.testing.expect(!matchGlob("?", "กข"));
    try std.testing.expect(matchGlob("??", "กข"));
    try std.testing.expect(matchGlob("[กขค]", "ก"));
    try std.testing.expect(!matchGlob("[กขค]", "ง"));
    try std.testing.expect(matchGlob("[ก-ฮ]", "ข"));
    try std.testing.expect(!matchGlob("[ก-ฮ]", "a"));
    try std.testing.expect(matchGlob("[!ก-ฮ]", "a"));
    try std.testing.expect(!matchGlob("[!ก-ฮ]", "ข"));
    try std.testing.expect(matchGlob("[🦀🐟]", "🦀"));
    try std.testing.expect(matchGlob("[]ก]", "]"));
    try std.testing.expect(matchGlob("[]ก]", "ก"));
    try std.testing.expect(matchGlob("[", "["));
    try std.testing.expect(matchGlob("\\ก", "ก"));
    try std.testing.expect(matchGlob("a***b", "aก🦀b"));
    // Invalid byte 0xE0 must never match valid U+00E0 ('à').
    try std.testing.expect(!matchGlob("à", "\xe0"));
    try std.testing.expect(!matchGlob("[à]", "\xe0"));
    try std.testing.expect(!matchGlob("[ -ÿ]", "\xe0"));

    // POSIX character classes, equivalence, and collating elements (#51).
    try std.testing.expectEqual(@as(?usize, 10), findBracketEnd("[[:alpha:]]", 0));
    try std.testing.expect(matchGlob("[[:alpha:]]", "a"));
    try std.testing.expect(matchGlob("[[:alpha:]]", "ก"));
    try std.testing.expect(!matchGlob("[[:alpha:]]", ":"));
    try std.testing.expect(!matchGlob("[[:alpha:]]", "]"));
    try std.testing.expect(matchGlob("[[:digit:]]", "5"));
    try std.testing.expect(matchGlob("[![:digit:]]", "a"));
    try std.testing.expect(matchGlob("[[:alpha:]0-9]", "7"));
    try std.testing.expect(matchGlob("[[=a=]]", "a"));
    try std.testing.expect(matchGlob("[[.a.]]", "a"));
}

test "IfsSplitter handles POSIX and multibyte IFS" {
    var it1 = IfsSplitter.init("a:b::c:", ":");
    try std.testing.expectEqualStrings("a", it1.next().?);
    try std.testing.expectEqualStrings("b", it1.next().?);
    try std.testing.expectEqualStrings("", it1.next().?);
    try std.testing.expectEqualStrings("c", it1.next().?);
    try std.testing.expect(it1.next() == null);

    var it2 = IfsSplitter.init(" a : b :: c : ", " :");
    try std.testing.expectEqualStrings("a", it2.next().?);
    try std.testing.expectEqualStrings("b", it2.next().?);
    try std.testing.expectEqualStrings("", it2.next().?);
    try std.testing.expectEqualStrings("c", it2.next().?);
    try std.testing.expect(it2.next() == null);

    var it3 = IfsSplitter.init("·ก·ข··ค·", "·");
    try std.testing.expectEqualStrings("", it3.next().?);
    try std.testing.expectEqualStrings("ก", it3.next().?);
    try std.testing.expectEqualStrings("ข", it3.next().?);
    try std.testing.expectEqualStrings("", it3.next().?);
    try std.testing.expectEqualStrings("ค", it3.next().?);
    try std.testing.expect(it3.next() == null);

    var it4 = IfsSplitter.init("ขค", "ก");
    try std.testing.expectEqualStrings("ขค", it4.next().?);
    try std.testing.expect(it4.next() == null);

    var it5 = IfsSplitter.init("a🐟b", "🦀");
    try std.testing.expectEqualStrings("a🐟b", it5.next().?);
    try std.testing.expect(it5.next() == null);

    var it6 = IfsSplitter.init(":", ":");
    try std.testing.expectEqualStrings("", it6.next().?);
    try std.testing.expect(it6.next() == null);

    var it7 = IfsSplitter.init("::", ":");
    try std.testing.expectEqualStrings("", it7.next().?);
    try std.testing.expectEqualStrings("", it7.next().?);
    try std.testing.expect(it7.next() == null);

    var it8 = IfsSplitter.init("a b", "");
    try std.testing.expectEqualStrings("a b", it8.next().?);
    try std.testing.expect(it8.next() == null);

    var it9 = IfsSplitter.init("", " \t\n");
    try std.testing.expect(it9.next() == null);

    inline for ([_][]const u8{ "\r", "\x0b", "\x0c" }) |ws| {
        var it_ws = IfsSplitter.init(ws ++ ws ++ "a" ++ ws ++ ws ++ "b" ++ ws ++ ws, ws);
        try std.testing.expectEqualStrings("a", it_ws.next().?);
        try std.testing.expectEqualStrings("b", it_ws.next().?);
        try std.testing.expect(it_ws.next() == null);
    }
}

/// Longest prefix of `text` matched by a simple glob pattern (no extglob).
/// Single-pass backtracking with greedy `*` in O(pattern * text), used by
/// `${var/pat/rep}` to avoid O(n^3) rescanning (#185).
pub fn longestPrefixMatch(pattern: []const u8, text: []const u8) ?usize {
    if (std.mem.indexOfScalar(u8, pattern, '(') != null) {
        // Extglob patterns reuse the memoized full-match matcher, trying
        // longest prefixes first (#236).
        var end = text.len;
        while (true) {
            if (matchGlob(pattern, text[0..end])) return end;
            if (end == 0) break;
            end = prevUtf8Boundary(text, end);
        }
        return null;
    }
    var p: usize = 0;
    var t: usize = 0;
    var star_p: ?usize = null;
    var star_t: usize = 0;
    var best: ?usize = null;

    while (t <= text.len) {
        if (p < pattern.len and pattern[p] == '*') {
            while (p < pattern.len and pattern[p] == '*') p += 1;
            star_p = p;
            star_t = t;
            if (p == pattern.len) return text.len;
            continue;
        }
        if (p < pattern.len and t < text.len) {
            if (matchOne(pattern, p, text, t, false)) |next_p| {
                p = next_p;
                t += decodeUtf8At(text, t).len;
                if (p == pattern.len) {
                    best = t;
                    // Greedy: if no more '*' can extend this match, we're done.
                    if (star_p == null) return best;
                    // Keep backtracking the last '*' to find the longest match.
                    p = star_p.?;
                    if (star_t >= text.len) break;
                    star_t += decodeUtf8At(text, star_t).len;
                    t = star_t;
                }
                continue;
            }
        }
        if (star_p) |sp| {
            p = sp;
            if (star_t >= text.len) break;
            star_t += decodeUtf8At(text, star_t).len;
            t = star_t;
            continue;
        }
        break;
    }
    return best;
}
