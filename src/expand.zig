//! expand.zig — variable / parameter / command / arithmetic expansion.
//!
//! The heavy `$`-expansion implementation lifted out of Shell.zig. `allocOpt`
//! walks a word once, handling `$VAR`, `${VAR...}` in all its bash forms
//! (default/alt/assign/error, prefix/suffix strip, pattern replace, substring,
//! case, length, indirect, array), `$(( ))` arithmetic, `$( )` and backtick
//! command substitution, positional params, and tilde prefixes.
//!
//! These are free functions over `*Shell` rather than methods: the shell struct
//! stays the state owner (variables, exit code, arrays, command capture), while
//! the expansion grammar lives here where it can be read as one unit. Shell.zig
//! keeps thin `expandVariables*` wrappers that fast-path the no-expansion case
//! and delegate here. Circular import with Shell.zig is fine (eval.zig already
//! does it) — no comptime type cycle, only function references.

const std = @import("std");
const Shell = @import("Shell.zig");
const compat = @import("compat.zig");
const arith = @import("arith.zig");
const glob = @import("glob.zig");
const builtins = @import("builtins.zig");
const paramexp = @import("paramexp.zig");
const lexer = @import("lexer.zig");
const unicode_case = @import("unicode_case.zig");

/// Append the positional parameters ($1, $2, ...) joined for `which`:
/// $@ joins with a space; $* joins with the first character of IFS (a space
/// when IFS is unset, nothing when IFS is empty), as bash does for "$*".
/// The count is tracked in the "#" variable.
fn appendPositionalParams(sh: *Shell, result: *std.ArrayList(u8), which: u8) !void {
    const sep: []const u8 = if (which == '@')
        " "
    else if (sh.variables.get("IFS")) |ifs|
        (if (ifs.len > 0) ifs[0..glob.decodeUtf8At(ifs, 0).len] else "")
    else
        " ";
    const count_str = sh.variables.get("#") orelse return;
    const count = std.fmt.parseInt(usize, count_str, 10) catch return;
    var idx: usize = 1;
    while (idx <= count) : (idx += 1) {
        var num_buf: [16]u8 = undefined;
        const num_str = std.fmt.bufPrint(&num_buf, "{d}", .{idx}) catch continue;
        if (sh.variables.get(num_str)) |val| {
            if (idx > 1 and sep.len > 0) try result.appendSlice(sh.allocator, sep);
            try result.appendSlice(sh.allocator, val);
        }
    }
}

/// Index just past the closing backtick of a backtick substitution starting at
/// `at`. In bash, single quotes inside backticks do NOT protect backticks; only
/// '\' (before $, `, \, ") escapes them.
pub fn backtickEnd(text: []const u8, at: usize) usize {
    var j = at + 1;
    while (j < text.len) : (j += 1) {
        const c = text[j];
        if (c == '\\' and j + 1 < text.len) {
            const nx = text[j + 1];
            if (nx == '$' or nx == '`' or nx == '\\' or nx == '"') {
                j += 1;
                continue;
            }
        }
        if (c == '`') return j + 1;
    }
    return text.len;
}

/// Remove POSIX backtick escapes (\$, \`, \\, \") from a command body.
fn unescapeBacktickBody(allocator: std.mem.Allocator, body: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < body.len) {
        if (body[i] == '\\' and i + 1 < body.len) {
            const nx = body[i + 1];
            if (nx == '$' or nx == '`' or nx == '\\' or nx == '"') {
                try out.append(allocator, nx);
                i += 2;
                continue;
            }
        }
        try out.append(allocator, body[i]);
        i += 1;
    }
    return out.toOwnedSlice(allocator);
}

/// Index just past the expansion that starts with '$' (or '`') at `at`.
/// Balanced over nested ${...}, $(...), quotes, backslashes and case patterns
/// (`$(case x in x) ... esac)`) (#242).
pub fn expansionEnd(text: []const u8, at: usize) usize {
    if (text[at] == '`') return backtickEnd(text, at);
    if (at + 1 >= text.len) return at + 1;
    const open = text[at + 1];
    if (open == '{' or open == '(') {
        const close: u8 = if (open == '{') '}' else ')';
        var depth: usize = 1;
        var quote: u8 = 0;
        var esc = false;
        // Grammar-aware case-pattern state for $(...) so `x)` inside
        // `case ... in x) ... esac` does not close the substitution.
        var case_depth: usize = 0;
        var case_state: u8 = 0; // 0 none, 1 await_in, 2 pattern, 3 body
        var wbuf: [8]u8 = undefined;
        var wlen: usize = 0;
        var j = at + 2;
        while (j < text.len) : (j += 1) {
            const ch = text[j];
            if (esc) {
                esc = false;
                continue;
            }
            if (quote != 0) {
                if (quote == '"' and ch == '\\') esc = true else if (ch == quote) quote = 0;
                continue;
            }
            switch (ch) {
                '\\' => esc = true,
                '\'', '"' => quote = ch,
                '`' => j = backtickEnd(text, j) - 1,
                else => {},
            }
            if (quote != 0 or esc or ch == '\\' or ch == '\'' or ch == '"' or ch == '`') continue;
            if (open == '(') {
                if (std.ascii.isAlphanumeric(ch) or ch == '_') {
                    if (wlen < wbuf.len) {
                        wbuf[wlen] = ch;
                        wlen += 1;
                    } else wlen = 0;
                    continue;
                }
                if (wlen > 0) {
                    const w = wbuf[0..wlen];
                    if (std.mem.eql(u8, w, "case")) {
                        case_depth += 1;
                        case_state = 1;
                    } else if (std.mem.eql(u8, w, "in") and case_state == 1) {
                        case_state = 2;
                    } else if (std.mem.eql(u8, w, "esac") and case_depth > 0) {
                        case_depth -= 1;
                        case_state = if (case_depth > 0) 2 else 0;
                    }
                    wlen = 0;
                }
                if (ch == '(' and case_state == 2) continue; // optional case-pattern '('
                if (ch == ')' and case_state == 2) {
                    case_state = 3;
                    continue;
                }
                if (ch == ';' and case_depth > 0) case_state = 2;
            }
            if (ch == open) depth += 1;
            if (ch == close) {
                depth -= 1;
                if (depth == 0) return j + 1;
            }
        }
        return text.len;
    }
    if (std.ascii.isAlphabetic(open) or open == '_') {
        var j = at + 1;
        while (j < text.len and (std.ascii.isAlphanumeric(text[j]) or text[j] == '_')) j += 1;
        return j;
    }
    if (std.mem.indexOfScalar(u8, "@*#?$!-0123456789", open) != null) return at + 2;
    return at + 1; // a lone '$' is literal
}

/// The operand of `${x#pat}`, `${x%pat}` or `${x/pat/rep}` after quote
/// removal. As a pattern (`as_pattern`), quoted text is backslash-escaped so it
/// matches literally while unquoted text and unquoted expansion results stay
/// pattern characters: `${x%"*"}` strips a literal star, `${x%$p}` uses $p as
/// a pattern. As a plain word (the replacement), quotes are only removed.
/// Caller frees.
fn operandWord(sh: *Shell, raw: []const u8, as_pattern: bool) anyerror![]u8 {
    // Fast path: nothing to remove or expand.
    if (std.mem.indexOfAny(u8, raw, "'\"\\$`") == null) return sh.allocator.dupe(u8, raw);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(sh.allocator);
    var i: usize = 0;
    while (i < raw.len) {
        const c = raw[i];
        if (c == '\'') {
            const end = std.mem.indexOfScalarPos(u8, raw, i + 1, '\'') orelse raw.len;
            if (as_pattern) {
                try appendLit(sh, &out, raw[i + 1 .. end], true);
            } else {
                // Single quotes protect `&` from substitution expansion (#180).
                for (raw[i + 1 .. end]) |qc| {
                    if (qc == '&' or qc == '\\') try out.append(sh.allocator, '\\');
                    try out.append(sh.allocator, qc);
                }
            }
            i = @min(end + 1, raw.len);
        } else if (c == '"') {
            // Body up to the closing quote, dq escapes undone; nested
            // expansions copied whole and expanded below.
            var body: std.ArrayList(u8) = .empty;
            defer body.deinit(sh.allocator);
            var k = i + 1;
            while (k < raw.len and raw[k] != '"') {
                if (raw[k] == '\\' and k + 1 < raw.len) {
                    switch (raw[k + 1]) {
                        '$' => try body.append(sh.allocator, lexer.LIT_DOLLAR),
                        '`' => try body.append(sh.allocator, lexer.LIT_BACKTICK),
                        '"', '\\' => try body.append(sh.allocator, raw[k + 1]),
                        else => try body.appendSlice(sh.allocator, raw[k .. k + 2]),
                    }
                    k += 2;
                } else if (raw[k] == '$' or raw[k] == '`') {
                    const e = expansionEnd(raw, k);
                    try body.appendSlice(sh.allocator, raw[k..e]);
                    k = e;
                } else {
                    try body.append(sh.allocator, raw[k]);
                    k += 1;
                }
            }
            const v = try allocOpt(sh, body.items, false, false);
            defer sh.allocator.free(v);
            try appendLit(sh, &out, v, as_pattern);
            i = @min(k + 1, raw.len);
        } else if (c == '\\' and i + 1 < raw.len) {
            // Preserve `\&` in replacements so appendReplacement emits a
            // literal '&' instead of the matched text (#236).
            if (as_pattern or raw[i + 1] == '&') {
                try out.appendSlice(sh.allocator, raw[i .. i + 2]);
            } else {
                try out.append(sh.allocator, raw[i + 1]);
            }
            i += 2;
        } else if (c == '$' or c == '`') {
            const e = expansionEnd(raw, i);
            const v = try allocOpt(sh, raw[i..e], false, false);
            defer sh.allocator.free(v);
            try out.appendSlice(sh.allocator, v);
            i = e;
        } else {
            try out.append(sh.allocator, c);
            i += 1;
        }
    }
    return out.toOwnedSlice(sh.allocator);
}

/// Length of single-character special parameters for ${#?}, ${#$}, ${#-}, ${#!}.
fn specialLength(sh: *Shell, name: []const u8) ?usize {
    if (name.len != 1) return null;
    switch (name[0]) {
        '@', '*' => return std.fmt.parseInt(usize, sh.variables.get("#") orelse "0", 10) catch 0,
        '!' => if (sh.last_bg_pid == 0) return 0,
        else => {},
    }
    var buf: [32]u8 = undefined;
    var flag_buf: [16]u8 = undefined;
    const val: []const u8 = switch (name[0]) {
        '?' => std.fmt.bufPrint(&buf, "{d}", .{sh.last_exit_code}) catch return null,
        '$' => std.fmt.bufPrint(&buf, "{d}", .{sh.shell_pid}) catch return null,
        '!' => std.fmt.bufPrint(&buf, "{d}", .{sh.last_bg_pid}) catch return null,
        '-' => sh.optionFlags(&flag_buf),
        else => return null,
    };
    return paramexp.utf8CharCount(val);
}

/// Evaluate a ${VAR:offset:length} arithmetic expression up to the next
/// top-level ':' or '}'. Oversized positive decimal literals saturate to
/// maxInt(i64) so ${x:1:99999999999999999999} clamps to the rest of the value.
fn parseSubscriptArith(sh: *Shell, input: []const u8, i: *usize) arith.SourceError!i64 {
    const start = i.*;
    var depth: usize = 0;
    var quote: u8 = 0;
    while (i.* < input.len) {
        const c = input[i.*];
        if (quote != 0) {
            if (c == '\\' and i.* + 1 < input.len) {
                i.* += 2;
                continue;
            }
            if (c == quote) quote = 0;
            i.* += 1;
            continue;
        }
        if (c == '\'' or c == '"') {
            quote = c;
            i.* += 1;
            continue;
        }
        if (c == '(') {
            depth += 1;
            i.* += 1;
            continue;
        }
        if (c == ')') {
            if (depth > 0) depth -= 1;
            i.* += 1;
            continue;
        }
        if (depth == 0 and (c == ':' or c == '}')) break;
        i.* += 1;
    }
    const raw = std.mem.trim(u8, input[start..i.*], " \t");
    if (raw.len == 0) return 0;
    // Delegate to the arithmetic parser without destructive zero-trimming:
    // it handles `0x2`, zero-padded digits and unary `~` with proper
    // precedence (`~0` => -1, `~1+1` => -1) (#180, #235).
    // Only saturate truly oversized digit runs; zero-padded literals like
    // `00000000000000000001` are parsed by the wrapping arithmetic parser (#235).
    if (raw.len > 19 and std.ascii.isDigit(raw[0])) blk: {
        for (raw) |c| if (!std.ascii.isDigit(c)) break :blk;
        const significant = std.mem.trimStart(u8, raw, "0");
        if (significant.len > 19) return std.math.maxInt(i64);
    }
    return arith.evaluateArithSource(sh, raw) catch 0;
}

/// Find the end of a ${VAR<op>...} operand, respecting nested `${...}` and
/// quotes so `${x#${p}}` and `${x/'/'/_}` do not stop early (#180).
fn findParamOperandEnd(input: []const u8, start: usize, stop_slash: bool) usize {
    var i = start;
    var brace_depth: usize = 1;
    var quote: u8 = 0;
    while (i < input.len) {
        const c = input[i];
        if (quote != 0) {
            if (c == '\\' and i + 1 < input.len) {
                i += 2;
                continue;
            }
            if (c == quote) quote = 0;
            i += 1;
            continue;
        }
        if (c == '\'' or c == '"') {
            quote = c;
            i += 1;
            continue;
        }
        if (c == '$' and i + 1 < input.len and input[i + 1] == '{') {
            brace_depth += 1;
            i += 2;
            continue;
        }
        if (c == '}') {
            brace_depth -= 1;
            if (brace_depth == 0) return i;
        }
        if (stop_slash and brace_depth == 1 and c == '/' and
            !(i > start and input[i - 1] == '\\'))
            return i;
        i += 1;
    }
    return input.len;
}

fn appendLit(sh: *Shell, out: *std.ArrayList(u8), text: []const u8, escape: bool) !void {
    if (escape) try glob.appendGlobEscaped(sh.allocator, out, text) else try out.appendSlice(sh.allocator, text);
}

// ${@:offset} / ${@:offset:len} — positional params starting at `offset`
// (1-based like bash; negative counts back from $#), space-joined.
fn appendPositionalSlice(sh: *Shell, result: *std.ArrayList(u8), offset: i64, length: ?i64) !void {
    const count_str = sh.variables.get("#") orelse return;
    const count = std.fmt.parseInt(usize, count_str, 10) catch return;
    const count_i: i64 = @intCast(@min(count, std.math.maxInt(i64)));
    const start_i: i64 = if (offset < 0)
        count_i + offset + 1
    else
        offset;
    if (start_i < 0) return;
    const start: usize = @intCast(start_i);
    const end: usize = if (length) |l| blk: {
        if (l <= 0) return;
        const len_u: usize = @intCast(@min(l, std.math.maxInt(i64)));
        break :blk @min(start +| len_u, count + 1);
    } else count + 1;
    var idx: usize = start;
    var emitted: usize = 0;
    while (idx < end and idx <= count) : (idx += 1) {
        var num_buf: [16]u8 = undefined;
        const num_str = if (idx == 0) "0" else std.fmt.bufPrint(&num_buf, "{d}", .{idx}) catch continue;
        if (sh.variables.get(num_str)) |val| {
            if (emitted > 0) try result.append(sh.allocator, ' ');
            try result.appendSlice(sh.allocator, val);
            emitted += 1;
        }
    }
}

/// Resolve a tilde-prefix name (the text between '~' and the first '/') to a
/// home/directory path. Returns an owned allocation, or null when the prefix
/// is not a recognised tilde form (caller then leaves the '~' literal).
///   ""     -> $HOME
///   "+"    -> $PWD
///   "-"    -> $OLDPWD
///   "user" -> that user's home via getpwnam
fn tildePrefixHome(sh: *Shell, name: []const u8) ?[]u8 {
    if (name.len == 0) {
        // Shell-variable HOME wins over inherited environ (bash: `HOME=/x; echo ~`).
        if (getVarValue(sh, "HOME")) |home| return sh.allocator.dupe(u8, home) catch null;
        return compat.getEnvVarOwned(sh.allocator, "HOME") catch null;
    }
    if (name.len == 1 and name[0] == '+') {
        if (getVarValue(sh, "PWD")) |pwd| return sh.allocator.dupe(u8, pwd) catch null;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const cwd = compat.posix.getcwd(&buf) catch return null;
        return sh.allocator.dupe(u8, cwd) catch null;
    }
    if (name.len == 1 and name[0] == '-') {
        const old = getVarValue(sh, "OLDPWD") orelse
            (compat.posix.getenv("OLDPWD") orelse return null);
        return sh.allocator.dupe(u8, old) catch null;
    }
    // ~user via getpwnam
    var name_buf: [256]u8 = undefined;
    if (name.len >= name_buf.len) return null;
    @memcpy(name_buf[0..name.len], name);
    name_buf[name.len] = 0;
    const home = compat.posix.homeDirForUser(name_buf[0..name.len :0]) orelse return null;
    return sh.allocator.dupe(u8, home) catch null;
}

/// Split `a[expr]` into the array name and the subscript text. The closing
/// bracket is found by depth, not by the first `]`: a subscript may itself
/// contain one (`${a[${#a[@]}-1]}`), and taking the first match cut it to
/// `${#a[@` — which evaluated to 0 and quietly returned the wrong element.
pub fn splitSubscript(var_name: []const u8) ?struct { name: []const u8, index: []const u8 } {
    const open = std.mem.indexOfScalar(u8, var_name, '[') orelse return null;
    var depth: usize = 0;
    var i = open;
    while (i < var_name.len) : (i += 1) {
        if (var_name[i] == '[') depth += 1;
        if (var_name[i] == ']') {
            depth -= 1;
            if (depth == 0) {
                return .{ .name = var_name[0..open], .index = var_name[open + 1 .. i] };
            }
        }
    }
    return null;
}

/// An array subscript is an arithmetic expression, not a literal number:
/// `${a[i+1]}`, `${a[$((i+1))]}` and `${a[-1]}` are all bash. A negative index
/// counts from the end; one that falls off either end is an unset element
/// (null), which expands to nothing.
pub fn subscriptIndex(sh: *Shell, arr_name: []const u8, index_str: []const u8) !?usize {
    if (index_str.len == 0) return 0;
    const idx = try arith.evaluateArithSource(sh, index_str);
    if (idx >= 0) return @intCast(idx);
    const len = sh.arrayHighIndex(arr_name) orelse return null;
    const from_end = @as(i64, @intCast(len)) + idx;
    if (from_end < 0) return null;
    return @intCast(from_end);
}

fn getVarValue(sh: *Shell, key: []const u8) ?[]const u8 {
    return sh.variables.get(key) orelse sh.dynamicSpecial(key);
}

/// Scalar value of a name: shell variables first, then element 0 of an array
/// (bash expands bare `$arr`, `${arr}`, and `${#arr}` from `arr[0]`).
fn scalarValue(sh: *Shell, key: []const u8) ?[]const u8 {
    // An array shadows a same-named scalar; its element 0 is the scalar view.
    return sh.getArrayElement(key, 0) orelse sh.variables.get(key) orelse sh.dynamicSpecial(key);
}

/// Apply a ${arr[@]<op>...} modifier to one array element (#235).
fn applyArrayElementModifier(sh: *Shell, elem: []const u8, input: []const u8, start: usize) ![]u8 {
    var i = start;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(sh.allocator);
    if (i < input.len and input[i] == '#') {
        i += 1;
        const greedy = i < input.len and input[i] == '#';
        if (greedy) i += 1;
        const pe = findParamOperandEnd(input, i, false);
        const pat = try operandWord(sh, input[i..pe], true);
        defer sh.allocator.free(pat);
        try out.appendSlice(sh.allocator, paramexp.stripPrefix(elem, pat, greedy));
    } else if (i < input.len and input[i] == '%') {
        i += 1;
        const greedy = i < input.len and input[i] == '%';
        if (greedy) i += 1;
        const pe = findParamOperandEnd(input, i, false);
        const pat = try operandWord(sh, input[i..pe], true);
        defer sh.allocator.free(pat);
        try out.appendSlice(sh.allocator, paramexp.stripSuffix(elem, pat, greedy));
    } else if (i < input.len and input[i] == '/') {
        i += 1;
        const replace_all = i < input.len and input[i] == '/';
        if (replace_all) i += 1;
        var anchor: u8 = 0;
        if (!replace_all and i < input.len and (input[i] == '#' or input[i] == '%')) {
            anchor = input[i];
            i += 1;
        }
        const pe = findParamOperandEnd(input, i, true);
        const pat = try operandWord(sh, input[i..pe], true);
        defer sh.allocator.free(pat);
        var rep: []const u8 = "";
        var rep_owned: ?[]u8 = null;
        defer if (rep_owned) |r| sh.allocator.free(r);
        if (pe < input.len and input[pe] == '/') {
            const re = findParamOperandEnd(input, pe + 1, false);
            rep_owned = try operandWord(sh, input[pe + 1 .. re], false);
            rep = rep_owned.?;
        }
        const replaced = try paramexp.patternReplaceAnchored(sh.allocator, elem, pat, rep, replace_all, anchor);
        defer sh.allocator.free(replaced);
        try out.appendSlice(sh.allocator, replaced);
    } else {
        try out.appendSlice(sh.allocator, elem);
    }
    return out.toOwnedSlice(sh.allocator);
}

/// Inherited environ lookup that honours `unset NAME`: expansion, child
/// environment and builtins must agree on what was unset (#233).
fn getEnvVarUnlessUnset(sh: *Shell, name: []const u8) ?[]u8 {
    if (sh.unset_names.contains(name)) return null;
    return compat.getEnvVarOwned(sh.allocator, name) catch null;
}

/// Expand every `$`/backtick construct in `input`, allocating the result.
/// `expand_tilde` controls whether a leading `~` is treated as a home prefix
/// (false inside double quotes, where bash leaves `~` literal).
pub fn allocOpt(sh: *Shell, input: []const u8, expand_tilde: bool, quoted: bool) ![]const u8 {

    // Simple variable expansion - replace $VAR with variable value
    var result = try std.ArrayList(u8).initCapacity(sh.allocator, input.len);
    defer result.deinit(sh.allocator);

    var i: usize = 0;

    // Tilde expansion at start of input: ~ ~/ ~user ~+ ~-
    if (expand_tilde and input.len > 0 and input[0] == '~') {
        // the prefix runs to the first '/' (or end of word)
        const slash = std.mem.indexOfScalar(u8, input, '/') orelse input.len;
        const name = input[1..slash]; // text between '~' and '/'
        if (tildePrefixHome(sh, name)) |home| {
            defer sh.allocator.free(home);
            try result.appendSlice(sh.allocator, home);
            i = slash; // continue after the prefix (keep the '/')
        }
    }

    while (i < input.len) {
        if (input[i] == '$' and i + 1 < input.len) {
            // Found variable expansion
            i += 1; // skip $

            // Handle special single-character variables first
            if (i < input.len and input[i] == '?') {
                var exit_code_buf: [8]u8 = undefined;
                const exit_code_str = std.fmt.bufPrint(&exit_code_buf, "{d}", .{sh.last_exit_code}) catch "0";
                try result.appendSlice(sh.allocator, exit_code_str);
                i += 1; // consume the ?
                continue;
            }

            // $# - number of positional parameters
            if (i < input.len and input[i] == '#') {
                const count = sh.variables.get("#") orelse "0";
                try result.appendSlice(sh.allocator, count);
                i += 1;
                continue;
            }

            // $@ (joined with space) and $* (joined with first char of $IFS)
            if (i < input.len and (input[i] == '@' or input[i] == '*')) {
                try appendPositionalParams(sh, &result, input[i]);
                i += 1;
                continue;
            }

            // $$ - shell process ID (temp-file idiom: /tmp/foo.$$)
            if (i < input.len and input[i] == '$') {
                var buf: [16]u8 = undefined;
                const s = std.fmt.bufPrint(&buf, "{d}", .{sh.shell_pid}) catch "0";
                try result.appendSlice(sh.allocator, s);
                i += 1;
                continue;
            }

            // $- - the shell's option letters (an empty string when none are
            // set, like bash). Never a variable lookup: `-` is not a name.
            if (i < input.len and input[i] == '-') {
                var flags_buf: [16]u8 = undefined;
                try result.appendSlice(sh.allocator, sh.optionFlags(&flags_buf));
                i += 1;
                continue;
            }

            // $! - PID of the most recent background command
            if (i < input.len and input[i] == '!') {
                if (sh.last_bg_pid != 0) {
                    var buf: [16]u8 = undefined;
                    const s = std.fmt.bufPrint(&buf, "{d}", .{sh.last_bg_pid}) catch "";
                    try result.appendSlice(sh.allocator, s);
                }
                i += 1;
                continue;
            }

            // Check for $((arithmetic)) first
            if (i + 1 < input.len and input[i] == '(' and input[i + 1] == '(') {
                i += 2; // skip ((
                const expr_start = i;

                // Find matching ))
                var paren_count: u32 = 2;
                while (i < input.len and paren_count > 0) {
                    if (input[i] == '(') {
                        paren_count += 1;
                    } else if (input[i] == ')') {
                        paren_count -= 1;
                        if (paren_count == 0) break;
                    }
                    i += 1;
                }

                if (paren_count == 0) {
                    const expr = input[expr_start .. i - 1];
                    i += 1; // consume final ) (first one was consumed in loop)

                    // Evaluate arithmetic expression (expansions first)
                    const arith_result = try arith.evaluateArithSource(sh, expr);
                    var buf: [32]u8 = undefined;
                    const result_str = std.fmt.bufPrint(&buf, "{d}", .{arith_result}) catch "0";
                    try result.appendSlice(sh.allocator, result_str);
                    continue;
                }
            }

            // Handle command substitution $(command)
            if (i < input.len and input[i] == '(') {
                i += 1; // skip (
                const cmd_start = i;

                // Find the matching ')' with the shared, quote-aware scanner
                // (a quoted paren in the body is not a delimiter).
                const end = expansionEnd(input, cmd_start - 2);
                const closed = end <= input.len and end > cmd_start and input[end - 1] == ')';
                if (closed) i = end - 1;

                if (closed) {
                    const command = input[cmd_start..i];
                    i += 1; // consume )

                    // Execute command and capture output
                    const cmd_output = captureSubstitution(sh, command);
                    defer if (cmd_output.len > 0) sh.allocator.free(cmd_output);
                    try result.appendSlice(sh.allocator, std.mem.trimEnd(u8, cmd_output, "\n"));
                    continue;
                } else {
                    // Unmatched parens, treat as regular text
                    try result.append(sh.allocator, '$');
                    try result.append(sh.allocator, '(');
                    i = cmd_start;
                    continue;
                }
            }

            // Handle ${VAR} and ${VAR:-default} syntax
            if (i < input.len and input[i] == '{') {
                i += 1; // skip {

                // ${-} is the same parameter as $-, in braced form.
                if (i + 1 < input.len and input[i] == '-' and input[i + 1] == '}') {
                    var flags_buf: [16]u8 = undefined;
                    try result.appendSlice(sh.allocator, sh.optionFlags(&flags_buf));
                    i += 2;
                    continue;
                }

                // ${!name} - indirect expansion; ${!prefix@} / ${!prefix*} -
                // names of variables with that prefix; ${!arr[@]} - array indices.
                if (i < input.len and input[i] == '!') {
                    const after = if (i + 1 < input.len) input[i + 1] else 0;
                    if (after != '}' and after != 0) {
                        i += 1; // skip !
                        const ref_start = i;
                        while (i < input.len and input[i] != '}') i += 1;
                        const ref_name = input[ref_start..i];
                        if (i < input.len and input[i] == '}') i += 1;

                        if (std.mem.endsWith(u8, ref_name, "[@]") or std.mem.endsWith(u8, ref_name, "[*]")) {
                            const arr_name = ref_name[0 .. ref_name.len - 3];
                            var indices: std.ArrayListUnmanaged(usize) = .empty;
                            defer indices.deinit(sh.allocator);
                            try sh.arrayIndices(arr_name, &indices);
                            var nb: [16]u8 = undefined;
                            for (indices.items, 0..) |k, pos| {
                                if (pos > 0) try result.append(sh.allocator, ' ');
                                const ks = std.fmt.bufPrint(&nb, "{d}", .{k}) catch continue;
                                try result.appendSlice(sh.allocator, ks);
                            }
                            continue;
                        }
                        if (ref_name.len > 0 and (ref_name[ref_name.len - 1] == '@' or ref_name[ref_name.len - 1] == '*')) {
                            const prefix = ref_name[0 .. ref_name.len - 1];
                            var names: std.ArrayListUnmanaged([]const u8) = .empty;
                            defer names.deinit(sh.allocator);
                            var it = sh.variables.keyIterator();
                            while (it.next()) |k| {
                                if (prefix.len > 0 and !std.mem.startsWith(u8, k.*, prefix)) continue;
                                if (std.mem.indexOfScalar(u8, k.*, '[') != null) continue;
                                try names.append(sh.allocator, k.*);
                            }
                            // Inherited environ names are also parameter names
                            // (minus anything `unset`), deduplicated against
                            // shell variables (#233).
                            const environ_ptr = compat.posix.environ();
                            var ei: usize = 0;
                            while (environ_ptr[ei]) |entry| : (ei += 1) {
                                const entry_slice = std.mem.sliceTo(entry, 0);
                                const eq = std.mem.indexOfScalar(u8, entry_slice, '=') orelse continue;
                                const k = entry_slice[0..eq];
                                if (prefix.len > 0 and !std.mem.startsWith(u8, k, prefix)) continue;
                                if (sh.variables.contains(k) or sh.unset_names.contains(k)) continue;
                                try names.append(sh.allocator, k);
                            }
                            const less = struct {
                                fn f(_: void, a: []const u8, b: []const u8) bool {
                                    return std.mem.order(u8, a, b) == .lt;
                                }
                            }.f;
                            std.mem.sort([]const u8, names.items, {}, less);
                            for (names.items, 0..) |n, idx| {
                                if (idx > 0) try result.append(sh.allocator, ' ');
                                try result.appendSlice(sh.allocator, n);
                            }
                            continue;
                        }

                        const indirect = sh.variables.get(ref_name) orelse "";
                        if (indirect.len > 0) {
                            if (sh.variables.get(indirect)) |v| {
                                try result.appendSlice(sh.allocator, v);
                            } else if (getEnvVarUnlessUnset(sh, indirect)) |val| {
                                try result.appendSlice(sh.allocator, val);
                                sh.allocator.free(val);
                            }
                        }
                        continue;
                    }
                }

                // Check for ${#VAR} or ${#arr[@]} length expansion
                if (i < input.len and input[i] == '#') {
                    i += 1; // skip #
                    const name_start = i;
                    // The name runs to its own `}` — but a subscript can hold a
                    // whole expansion of its own (`${#a[${#a[@]}-1]}`), so a
                    // nested `${` is skipped as a unit, not stopped at.
                    var brace_depth: usize = 0;
                    while (i < input.len and (input[i] != '}' or brace_depth > 0)) {
                        if (input[i] == '$' and i + 1 < input.len and input[i + 1] == '{') {
                            brace_depth += 1;
                            i += 2;
                            continue;
                        }
                        if (input[i] == '}' and brace_depth > 0) brace_depth -= 1;
                        i += 1;
                    }
                    const var_name = input[name_start..i];
                    if (i < input.len and input[i] == '}') i += 1;

                    // ${#} is the positional-parameter count ($#), not a length.
                    if (var_name.len == 0) {
                        const count = sh.variables.get("#") orelse "0";
                        try result.appendSlice(sh.allocator, count);
                        continue;
                    }

                    var var_len: usize = 0;

                    // check for array length: ${#arr[@]} or ${#arr[*]}
                    if (std.mem.endsWith(u8, var_name, "[@]") or std.mem.endsWith(u8, var_name, "[*]")) {
                        const arr_name = var_name[0 .. var_name.len - 3];
                        if (sh.getArrayLen(arr_name)) |len| {
                            var_len = len;
                        } else if (sh.variables.get(arr_name) != null) {
                            var_len = 1; // scalar acts as a 1-element array
                        } else if (sh.opt_nounset) {
                            std.debug.print("pzish: {s}: unbound variable\n", .{arr_name});
                            return error.UnboundVariable;
                        }
                    } else if (splitSubscript(var_name)) |sub| {
                        // ${#arr[n]} - length of element (scalar acts as [0]).
                        if (try subscriptIndex(sh, sub.name, sub.index)) |idx| {
                            if (sh.getArrayElement(sub.name, idx)) |elem| {
                                var_len = paramexp.utf8CharCount(elem);
                            } else if (idx == 0) {
                                if (scalarValue(sh, sub.name)) |v| var_len = paramexp.utf8CharCount(v);
                            }
                        }
                    } else if (specialLength(sh, var_name)) |slen| {
                        var_len = slen;
                    } else {
                        // regular variable length (arrays use element 0)
                        if (scalarValue(sh, var_name)) |value| {
                            var_len = paramexp.utf8CharCount(value);
                        } else if (getEnvVarUnlessUnset(sh, var_name)) |val| {
                            var_len = paramexp.utf8CharCount(val);
                            sh.allocator.free(val);
                        } else if (sh.opt_nounset) {
                            std.debug.print("pzish: {s}: unbound variable\n", .{var_name});
                            return error.UnboundVariable;
                        }
                    }

                    var len_buf: [20]u8 = undefined;
                    const len_str = std.fmt.bufPrint(&len_buf, "{d}", .{var_len}) catch "0";
                    try result.appendSlice(sh.allocator, len_str);
                    continue;
                }

                // ${@} and ${*} - all positional parameters
                if (i < input.len and (input[i] == '@' or input[i] == '*')) {
                    const which = input[i];
                    i += 1;
                    if (i < input.len and input[i] == '}') {
                        i += 1;
                        try appendPositionalParams(sh, &result, which);
                        continue;
                    }
                    // ${@:offset} / ${@:offset:len} - positional-parameter slice.
                    if (i < input.len and input[i] == ':') {
                        i += 1;
                        const offset = parseSubscriptArith(sh, input, &i) catch 0;
                        var length: ?i64 = null;
                        if (i < input.len and input[i] == ':') {
                            i += 1;
                            length = parseSubscriptArith(sh, input, &i) catch 0;
                        }
                        if (i < input.len and input[i] == '}') i += 1;
                        try appendPositionalSlice(sh, &result, offset, length);
                        continue;
                    }
                    // Not a plain ${@}/${*}; rewind and fall through.
                    i -= 1;
                }

                const name_start = i;

                // Find end of variable name or modifier.
                // Stop at: } : - + ? = # % / ^ , — except inside a subscript,
                // which belongs to the name and is an arithmetic expression in
                // its own right: `${a[i+1]}` and `${a[$((i+1))]}` both contain
                // stop characters, and scanning for them blindly cut the name
                // to `a[i` and expanded to nothing.
                while (i < input.len and input[i] != '}' and input[i] != ':' and
                    input[i] != '-' and input[i] != '+' and input[i] != '?' and
                    input[i] != '=' and input[i] != '#' and input[i] != '%' and
                    input[i] != '/' and input[i] != '^' and input[i] != ',' and input[i] != '@')
                {
                    if (input[i] == '[') {
                        var depth: usize = 0;
                        while (i < input.len) : (i += 1) {
                            if (input[i] == '[') depth += 1;
                            if (input[i] == ']') {
                                depth -= 1;
                                if (depth == 0) {
                                    i += 1;
                                    break;
                                }
                            }
                        }
                        continue;
                    }
                    i += 1;
                }

                const var_name = input[name_start..i];

                // Look up variable value first (needed for all modifiers)
                var var_value: ?[]const u8 = null;
                var owned_value: ?[]const u8 = null;
                defer if (owned_value) |v| sh.allocator.free(v);

                // check for array expansion: ${arr[@]} or ${arr[*]} or ${arr[n]}
                if (std.mem.endsWith(u8, var_name, "[@]") or std.mem.endsWith(u8, var_name, "[*]")) {
                    const is_star = std.mem.endsWith(u8, var_name, "[*]");
                    const arr_name = var_name[0 .. var_name.len - 3];
                    // Optional ${arr[@]:offset:length} / ${arr[*]:offset:length}.
                    var slice_off: i64 = 0;
                    var slice_len: ?i64 = null;
                    if (i < input.len and input[i] == ':') {
                        i += 1;
                        slice_off = parseSubscriptArith(sh, input, &i) catch 0;
                        if (i < input.len and input[i] == ':') {
                            i += 1;
                            slice_len = parseSubscriptArith(sh, input, &i) catch 0;
                        }
                    }
                    const mod_pos = i;
                    const has_mod = i < input.len and
                        (input[i] == '#' or input[i] == '%' or input[i] == '/');
                    if (i < input.len and input[i] == '}') i += 1;

                    const sep: []const u8 = if (!is_star)
                        " "
                    else if (sh.variables.get("IFS")) |ifs|
                        (if (ifs.len > 0) ifs[0..glob.decodeUtf8At(ifs, 0).len] else "")
                    else
                        " ";
                    var joined: std.ArrayList(u8) = .empty;
                    defer joined.deinit(sh.allocator);
                    if (sh.getArrayAll(arr_name)) |elements| {
                        const total: i64 = @intCast(elements.len);
                        const start: i64 = if (slice_off < 0) @max(0, total + slice_off) else @min(slice_off, total);
                        const end: i64 = if (slice_len) |l|
                            @min(start +| l, total)
                        else
                            total;
                        if (end > start) {
                            for (elements[@intCast(start)..@intCast(end)], 0..) |elem, idx| {
                                if (idx > 0 and sep.len > 0) try joined.appendSlice(sh.allocator, sep);
                                if (has_mod) {
                                    const mapped = try applyArrayElementModifier(sh, elem, input, mod_pos);
                                    defer sh.allocator.free(mapped);
                                    try joined.appendSlice(sh.allocator, mapped);
                                } else try joined.appendSlice(sh.allocator, elem);
                            }
                        }
                    } else if (scalarValue(sh, arr_name)) |v| {
                        // A scalar is its own element 0 in bash (#235).
                        if (slice_off <= 0 and (slice_len == null or slice_len.? > 0)) {
                            if (has_mod) {
                                const mapped = try applyArrayElementModifier(sh, v, input, mod_pos);
                                defer sh.allocator.free(mapped);
                                try joined.appendSlice(sh.allocator, mapped);
                            } else try joined.appendSlice(sh.allocator, v);
                        }
                    } else if (sh.opt_nounset) {
                        std.debug.print("pzish: {s}: unbound variable\n", .{arr_name});
                        return error.UnboundVariable;
                    }
                    if (has_mod) {
                        // Consume the modifier operand up to the closing '}'.
                        var k = mod_pos;
                        while (k < input.len) {
                            const next = findParamOperandEnd(input, k, input[k] == '/');
                            k = if (next > k) next else k + 1;
                            if (k >= input.len or input[k] == '}') break;
                        }
                        if (k < input.len and input[k] == '}') k += 1;
                        i = k;
                    }
                    try result.appendSlice(sh.allocator, joined.items);
                    continue;
                } else if (splitSubscript(var_name)) |sub| {
                    // array element: ${arr[n]}
                    if (try subscriptIndex(sh, sub.name, sub.index)) |idx| {
                        if (sh.getArrayElement(sub.name, idx)) |elem| {
                            var_value = elem;
                        } else if (idx == 0) {
                            // A scalar is its own element 0 in bash.
                            var_value = sh.variables.get(sub.name);
                        }
                    }
                } else if (std.mem.eql(u8, var_name, "*") or std.mem.eql(u8, var_name, "@")) {
                    // `${*#pat}` and `${@#pat}` operate on the joined
                    // positional parameters (#235).
                    const sep: []const u8 = if (std.mem.eql(u8, var_name, "*"))
                        (if (sh.variables.get("IFS")) |ifs|
                            (if (ifs.len > 0) ifs[0..glob.decodeUtf8At(ifs, 0).len] else "")
                        else
                            " ")
                    else
                        " ";
                    var joined: std.ArrayList(u8) = .empty;
                    defer joined.deinit(sh.allocator);
                    const count = std.fmt.parseInt(usize, sh.variables.get("#") orelse "0", 10) catch 0;
                    var k: usize = 1;
                    while (k <= count) : (k += 1) {
                        if (k > 1 and sep.len > 0) try joined.appendSlice(sh.allocator, sep);
                        var nb: [16]u8 = undefined;
                        const ns = std.fmt.bufPrint(&nb, "{d}", .{k}) catch break;
                        try joined.appendSlice(sh.allocator, sh.variables.get(ns) orelse "");
                    }
                    const s = try joined.toOwnedSlice(sh.allocator);
                    owned_value = s;
                    var_value = s;
                } else {
                    // regular scalar variable (arrays use element 0)
                    if (scalarValue(sh, var_name)) |value| {
                        var_value = value;
                    } else {
                        const env_value = getEnvVarUnlessUnset(sh, var_name);
                        if (env_value) |val| {
                            owned_value = val;
                            var_value = val;
                        }
                    }
                }

                // A modifier operand can run arithmetic/assignments in the
                // parent shell (e.g. `${x#$((x=5))}` or `${x:(x=2)}`), freeing
                // and replacing the variable whose value `var_value` borrows.
                // Own the value before any such evaluation (#204).
                if (i < input.len and (input[i] == '#' or input[i] == '%' or
                    input[i] == '/' or input[i] == ':' or input[i] == '@'))
                {
                    if (var_value) |v| {
                        if (owned_value == null) {
                            const copy = try sh.allocator.dupe(u8, v);
                            owned_value = copy;
                            var_value = copy;
                        }
                    }
                }

                // nounset applies to every parameter form, not just `$VAR` (#234).
                if (i < input.len and sh.opt_nounset and var_value == null) {
                    const c = input[i];
                    const is_substr = c == ':' and (i + 1 >= input.len or
                        input[i + 1] == ':' or
                        std.mem.indexOfScalar(u8, "0123456789:( ~", input[i + 1]) != null);
                    if (c == '#' or c == '%' or c == '/' or is_substr) {
                        std.debug.print("pzish: {s}: unbound variable\n", .{var_name});
                        return error.UnboundVariable;
                    }
                }

                // Handle different modifiers
                if (i < input.len and input[i] == '#') {
                    // ${VAR#pattern} or ${VAR##pattern} - remove prefix
                    i += 1;
                    const greedy = i < input.len and input[i] == '#';
                    if (greedy) i += 1;

                    const pattern_start = i;
                    i = findParamOperandEnd(input, i, false);
                    const raw_pattern = input[pattern_start..i];
                    if (i < input.len and input[i] == '}') i += 1;

                    // Quote removal, variables, literal quoted parts.
                    const pattern = try operandWord(sh, raw_pattern, true);
                    defer sh.allocator.free(pattern);

                    if (var_value) |v| {
                        const stripped = paramexp.stripPrefix(v, pattern, greedy);
                        try result.appendSlice(sh.allocator, stripped);
                    }
                } else if (i < input.len and input[i] == '%') {
                    // ${VAR%pattern} or ${VAR%%pattern} - remove suffix
                    i += 1;
                    const greedy = i < input.len and input[i] == '%';
                    if (greedy) i += 1;

                    const pattern_start = i;
                    i = findParamOperandEnd(input, i, false);
                    const raw_pattern = input[pattern_start..i];
                    if (i < input.len and input[i] == '}') i += 1;

                    // Quote removal, variables, literal quoted parts.
                    const pattern = try operandWord(sh, raw_pattern, true);
                    defer sh.allocator.free(pattern);

                    if (var_value) |v| {
                        const stripped = paramexp.stripSuffix(v, pattern, greedy);
                        try result.appendSlice(sh.allocator, stripped);
                    }
                } else if (i < input.len and input[i] == '/') {
                    // ${VAR/pattern/replacement}   - replace first match
                    // ${VAR//pattern/replacement}  - replace all matches
                    // ${VAR/#pattern/replacement}  - anchor at start
                    // ${VAR/%pattern/replacement}  - anchor at end
                    i += 1;
                    const replace_all = i < input.len and input[i] == '/';
                    if (replace_all) i += 1;

                    var anchor: u8 = 0; // 0 = none, '#' = start, '%' = end
                    if (!replace_all and i < input.len and (input[i] == '#' or input[i] == '%')) {
                        anchor = input[i];
                        i += 1;
                    }

                    const pattern_start = i;
                    i = findParamOperandEnd(input, i, true);
                    const pattern = input[pattern_start..i];

                    var replacement: []const u8 = "";
                    if (i < input.len and input[i] == '/') {
                        i += 1;
                        const repl_start = i;
                        i = findParamOperandEnd(input, i, false);
                        replacement = input[repl_start..i];
                    }
                    if (i < input.len and input[i] == '}') i += 1;

                    const pat = try operandWord(sh, pattern, true);
                    defer sh.allocator.free(pat);
                    const rep = try operandWord(sh, replacement, false);
                    defer sh.allocator.free(rep);
                    if (var_value) |v| {
                        const replaced = try paramexp.patternReplaceAnchored(sh.allocator, v, pat, rep, replace_all, anchor);
                        defer sh.allocator.free(replaced);
                        try result.appendSlice(sh.allocator, replaced);
                    }
                } else if (i < input.len and input[i] == ':' and
                    (paramexp.isSubstringOffset(input[i + 1 ..]) or
                        (i + 1 < input.len and input[i + 1] == ':')))
                {
                    // ${VAR:offset} or ${VAR:offset:length} - substring.
                    // Note: ${VAR:-x}, ${VAR:=x}, ${VAR:+x}, ${VAR:?x} are default/alt/assign/error
                    // operators, NOT substring; a negative offset must be written as `${VAR: -n}`
                    // (with a space) or `${VAR:(-n)}`.
                    i += 1;
                    const offset: i64 = if (i < input.len and input[i] == ':') 0 else parseSubscriptArith(sh, input, &i) catch 0;

                    var length: ?i64 = null;
                    if (i < input.len and input[i] == ':') {
                        i += 1;
                        length = parseSubscriptArith(sh, input, &i) catch 0;
                    }
                    if (i < input.len and input[i] == '}') i += 1;

                    if (var_value) |v| {
                        if (length) |l| if (l < 0) {
                            const total: i64 = @intCast(paramexp.utf8CharCount(v));
                            const start: i64 = if (offset < 0) total + offset else offset;
                            if (total + l < start or start < 0) {
                                try sh.stderr().writeAll("pzish: substring expression < 0\n");
                                return error.InvalidSubscript;
                            }
                        };
                        try result.appendSlice(sh.allocator, paramexp.utf8Slice(v, offset, length));
                    }
                } else if (i < input.len and input[i] == '@') {
                    // ${VAR@Q}, ${VAR@U}, ${VAR@u}, ${VAR@L}, ${VAR@A}, ${VAR@a}
                    i += 1;
                    const op = if (i < input.len) input[i] else 0;
                    i += 1;
                    while (i < input.len and input[i] != '}') i += 1;
                    if (i < input.len and input[i] == '}') i += 1;
                    // ${VAR@a}: attribute flags of the variable itself, even
                    // when it is unset (bash order: a, i, r, x, l, u).
                    if (op == 'a') {
                        const base = if (std.mem.indexOfScalar(u8, var_name, '[')) |lb| var_name[0..lb] else var_name;
                        const attrs = sh.var_attrs.get(base);
                        if (sh.arrays.contains(base)) try result.append(sh.allocator, 'a');
                        if (attrs) |a| if (a.integer) try result.append(sh.allocator, 'i');
                        if (sh.readonly_names.contains(base)) try result.append(sh.allocator, 'r');
                        if (sh.exported.contains(base)) try result.append(sh.allocator, 'x');
                        if (attrs) |a| {
                            if (a.lower) try result.append(sh.allocator, 'l');
                            if (a.upper) try result.append(sh.allocator, 'u');
                        }
                        continue;
                    }
                    if (var_value) |v| {
                        switch (op) {
                            'Q' => {
                                // Bash ${x@Q}: single-quote printable words,
                                // ANSI-C $'...' when control bytes appear (#235).
                                var has_control = false;
                                for (v) |c| if (c < 0x20 or c == 0x7f) {
                                    has_control = true;
                                    break;
                                };
                                if (has_control) {
                                    try result.appendSlice(sh.allocator, "$'");
                                    for (v) |c| {
                                        switch (c) {
                                            '\n' => try result.appendSlice(sh.allocator, "\\n"),
                                            '\r' => try result.appendSlice(sh.allocator, "\\r"),
                                            '\t' => try result.appendSlice(sh.allocator, "\\t"),
                                            0x07 => try result.appendSlice(sh.allocator, "\\a"),
                                            0x08 => try result.appendSlice(sh.allocator, "\\b"),
                                            0x1b => try result.appendSlice(sh.allocator, "\\E"),
                                            '\'' => try result.appendSlice(sh.allocator, "\\'"),
                                            '\\' => try result.appendSlice(sh.allocator, "\\\\"),
                                            else => {
                                                if (c >= 0x20 and c < 0x7f) {
                                                    try result.append(sh.allocator, c);
                                                } else {
                                                    var hb: [4]u8 = undefined;
                                                    const hs = std.fmt.bufPrint(&hb, "\\x{x:0>2}", .{c}) catch "\\x00";
                                                    try result.appendSlice(sh.allocator, hs);
                                                }
                                            },
                                        }
                                    }
                                    try result.append(sh.allocator, '\'');
                                } else {
                                    try result.append(sh.allocator, '\'');
                                    for (v) |c| {
                                        if (c == '\'') try result.appendSlice(sh.allocator, "'\\''") else try result.append(sh.allocator, c);
                                    }
                                    try result.append(sh.allocator, '\'');
                                }
                            },
                            'U' => try unicode_case.appendMapped(sh.allocator, &result, v, .upper),
                            'L' => try unicode_case.appendMapped(sh.allocator, &result, v, .lower),
                            'u' => {
                                if (v.len > 0) {
                                    const clen = std.unicode.utf8ByteSequenceLength(v[0]) catch 1;
                                    const n = @min(clen, v.len);
                                    const cp = std.unicode.utf8Decode(v[0..n]) catch v[0];
                                    var buf: [4]u8 = undefined;
                                    const upper = unicode_case.toUpper(cp);
                                    const enc_len = std.unicode.utf8Encode(upper, &buf) catch 0;
                                    if (enc_len > 0) try result.appendSlice(sh.allocator, buf[0..enc_len]) else try result.appendSlice(sh.allocator, v[0..n]);
                                    try result.appendSlice(sh.allocator, v[n..]);
                                }
                            },
                            'A' => {
                                const base = if (std.mem.indexOfScalar(u8, var_name, '[')) |lb| var_name[0..lb] else var_name;
                                if (sh.var_attrs.get(base)) |a| {
                                    if (a.integer) try result.appendSlice(sh.allocator, "declare -i ");
                                }
                                try result.appendSlice(sh.allocator, base);
                                try result.appendSlice(sh.allocator, "='");
                                for (v) |c| {
                                    if (c == '\'') try result.appendSlice(sh.allocator, "'\\''") else try result.append(sh.allocator, c);
                                }
                                try result.append(sh.allocator, '\'');
                            },
                            else => try result.appendSlice(sh.allocator, v),
                        }
                    }
                    continue;
                } else if (i < input.len and (input[i] == '^' or input[i] == ',')) {
                    // ${VAR^} ${VAR^^} ${VAR,} ${VAR,,} - case modification (bash).
                    const op = input[i];
                    i += 1;
                    const all = i < input.len and input[i] == op;
                    if (all) i += 1;
                    // Optional pattern: only characters matching it are converted.
                    const pat_body = if (i < input.len and input[i] != '}') input[i .. std.mem.indexOfScalarPos(u8, input, i, '}') orelse input.len] else "";
                    const pat = if (pat_body.len > 0) try operandWord(sh, pat_body, true) else null;
                    defer if (pat) |p| sh.allocator.free(p);
                    while (i < input.len and input[i] != '}') i += 1;
                    if (i < input.len and input[i] == '}') i += 1;

                    if (var_value) |v| {
                        const upper = op == '^';
                        var pos: usize = 0;
                        var cp_idx: usize = 0;
                        while (pos < v.len) {
                            const ch = glob.decodeUtf8At(v, pos);
                            const candidate = all or (cp_idx == 0);
                            const selected = if (candidate)
                                (if (pat) |p| glob.matchGlob(p, v[pos .. pos + ch.len]) else true)
                            else
                                false;
                            if (selected and ch.valid) {
                                const mapped = if (upper) unicode_case.toUpper(ch.cp) else unicode_case.toLower(ch.cp);
                                var buf: [4]u8 = undefined;
                                if (std.unicode.utf8Encode(mapped, &buf)) |n| {
                                    try result.appendSlice(sh.allocator, buf[0..n]);
                                } else |_| {
                                    try result.appendSlice(sh.allocator, v[pos .. pos + ch.len]);
                                }
                            } else {
                                try result.appendSlice(sh.allocator, v[pos .. pos + ch.len]);
                            }
                            pos += ch.len;
                            cp_idx += 1;
                        }
                    }
                } else {
                    // Original modifier handling: ${VAR:-default}, ${VAR:+alt}, ${VAR:?error}
                    var modifier: u8 = 0;
                    var has_colon = false;
                    var default_value: []const u8 = "";

                    if (i < input.len and input[i] == ':') {
                        has_colon = true;
                        i += 1;
                    }

                    if (i < input.len and (input[i] == '-' or input[i] == '+' or input[i] == '?' or input[i] == '=')) {
                        modifier = input[i];
                        i += 1;

                        // Find the default/alternate value up to closing }
                        const val_start = i;
                        var brace_depth: u32 = 1;
                        while (i < input.len and brace_depth > 0) {
                            if (input[i] == '{') brace_depth += 1;
                            if (input[i] == '}') brace_depth -= 1;
                            if (brace_depth > 0) i += 1;
                        }
                        default_value = input[val_start..i];
                        // Strip one layer of surrounding quotes from the word
                        // (`${UNSET:-"hello"}` -> hello, not "hello") (#180).
                        // Inside double quotes single quotes are literal (#234).
                        if (default_value.len >= 2) {
                            const q = default_value[0];
                            if ((q == '"' or (!quoted and q == '\'')) and default_value[default_value.len - 1] == q) {
                                default_value = default_value[1 .. default_value.len - 1];
                            }
                        }
                    }

                    // Skip closing }
                    if (i < input.len and input[i] == '}') i += 1;

                    // Apply modifier
                    const is_set = var_value != null;
                    const is_empty = if (var_value) |v| v.len == 0 else true;
                    const use_default = if (has_colon) !is_set or is_empty else !is_set;

                    switch (modifier) {
                        '-' => {
                            // ${VAR:-default} or ${VAR-default}
                            if (use_default) {
                                // Recursively expand the default value
                                const expanded_default = try allocOpt(sh, default_value, false, quoted);
                                defer sh.allocator.free(expanded_default);
                                try result.appendSlice(sh.allocator, expanded_default);
                            } else if (var_value) |v| {
                                try result.appendSlice(sh.allocator, v);
                            }
                        },
                        '+' => {
                            // ${VAR:+alternate} or ${VAR+alternate}
                            if (!use_default) {
                                const expanded_alt = try allocOpt(sh, default_value, false, quoted);
                                defer sh.allocator.free(expanded_alt);
                                try result.appendSlice(sh.allocator, expanded_alt);
                            }
                        },
                        '=' => {
                            // ${VAR:=word} or ${VAR=word} - assign default if unset (or empty w/ colon)
                            if (use_default) {
                                const expanded_default = try allocOpt(sh, default_value, expand_tilde, quoted);
                                defer sh.allocator.free(expanded_default);
                                // Copy into the result before transferring ownership
                                // to the variable map; put() failure must not leave a
                                // dangling slice here.
                                try result.appendSlice(sh.allocator, expanded_default);
                                if (sh.isReadonly(var_name)) {
                                    std.debug.print("pzish: {s}: readonly variable\n", .{var_name});
                                    return error.ReadonlyVariable;
                                }
                                const assigned = try sh.applyVarAttrs(var_name, expanded_default);
                                defer sh.allocator.free(assigned);
                                try @import("eval.zig").setShellVar(sh, var_name, assigned);
                            } else if (var_value) |v| {
                                try result.appendSlice(sh.allocator, v);
                            }
                        },
                        '?' => {
                            // ${VAR:?error} or ${VAR?error}
                            if (use_default) {
                                std.debug.print("pzish: {s}: {s}\n", .{ var_name, if (default_value.len > 0) default_value else "parameter not set" });
                                return error.ParameterNotSet;
                            } else if (var_value) |v| {
                                try result.appendSlice(sh.allocator, v);
                            }
                        },
                        else => {
                            // No modifier, just ${VAR}
                            if (var_value) |v| {
                                try result.appendSlice(sh.allocator, v);
                            } else if (sh.opt_nounset) {
                                std.debug.print("pzish: {s}: unbound variable\n", .{var_name});
                                return error.UnboundVariable;
                            }
                        },
                    }
                }
            } else {
                // Simple $VAR without braces. A leading digit is a single
                // positional parameter (`$10` -> `$1` + `0`, `$1foo` -> `$1` +
                // `foo`), while `${10}` is braced (#180).
                const name_start = i;
                if (i < input.len and std.ascii.isDigit(input[i])) {
                    i += 1;
                } else {
                    while (i < input.len and (std.ascii.isAlphanumeric(input[i]) or input[i] == '_')) {
                        i += 1;
                    }
                }

                if (i > name_start) {
                    const var_name = input[name_start..i];

                    // Look up variable (arrays use element 0)
                    if (scalarValue(sh, var_name)) |value| {
                        try result.appendSlice(sh.allocator, value);
                    } else {
                        // Try environment variable
                        const env_value = getEnvVarUnlessUnset(sh, var_name);
                        if (env_value) |val| {
                            defer sh.allocator.free(val);
                            try result.appendSlice(sh.allocator, val);
                        } else if (sh.opt_nounset) {
                            // nounset: error on unbound variable
                            std.debug.print("pzish: {s}: unbound variable\n", .{var_name});
                            return error.UnboundVariable;
                        }
                        // If no variable found and nounset not set, leave empty
                    }
                } else {
                    // Just a lone $, keep it
                    try result.append(sh.allocator, '$');
                }
            }
        } else if (input[i] == '`') {
            // Handle backtick command substitution with POSIX quoting rules.
            const end = backtickEnd(input, i);
            const cmd_start = i + 1;
            if (end > cmd_start and input[end - 1] == '`') {
                const raw_cmd = input[cmd_start .. end - 1];
                const command = try unescapeBacktickBody(sh.allocator, raw_cmd);
                defer sh.allocator.free(command);
                i = end;

                // Execute command and capture output
                const cmd_output = captureSubstitution(sh, command);
                defer if (cmd_output.len > 0) sh.allocator.free(cmd_output);
                try result.appendSlice(sh.allocator, std.mem.trimEnd(u8, cmd_output, "\n"));
            } else {
                // Unmatched backtick, treat as regular text
                try result.append(sh.allocator, '`');
                i = cmd_start;
            }
        } else if (input[i] == lexer.QUOTE_BEGIN or input[i] == lexer.QUOTE_END) {
            // Quoted-region markers only matter to field splitting (eval.zig
            // walkWord); a flat expansion drops them.
            i += 1;
        } else if (input[i] == lexer.LIT_DOLLAR) {
            // Escaped '$' - emit literally, do not expand.
            try result.append(sh.allocator, '$');
            i += 1;
        } else if (input[i] == lexer.LIT_BACKTICK) {
            // Escaped '`' - emit literally, do not run as command substitution.
            try result.append(sh.allocator, '`');
            i += 1;
        } else if (input[i] == lexer.LIT_CTRL and i + 1 < input.len) {
            // Escaped literal control byte 0x01..0x05 from mixed-word $'...'.
            try result.append(sh.allocator, input[i + 1] -% 0x40);
            i += 2;
        } else {
            try result.append(sh.allocator, input[i]);
            i += 1;
        }
    }

    return try result.toOwnedSlice(sh.allocator);
}

// ---------------------------------------------------------------------------
// Command substitution backend
//
// $(...) and `...` capture a command's stdout. These live here because command
// substitution is part of expansion; they drive the shell's own evaluator
// (sh.executeCommand) so shell-local variables, functions, and builtins
// behave exactly as in an interactive session, and only fall back to /bin/sh
// when the internal path errors.
// ---------------------------------------------------------------------------

/// Log capture failures instead of silently returning empty output (#256).
fn captureSubstitution(sh: *Shell, command: []const u8) []const u8 {
    return executeCommandAndCapture(sh, command) catch |err| {
        sh.diagnostics().print("pzish: command substitution: {}\n", .{err}) catch {};
        return "";
    };
}

pub fn executeCommandAndCapture(sh: *Shell, command: []const u8) ![]const u8 {
    // Execute a command and capture its output using pzish's own evaluator so
    // that shell-local variables, functions, nested substitutions and builtins
    // (echo, printf, ...) behave exactly as in an interactive session.
    const trimmed_cmd = std.mem.trim(u8, command, " \t\n\r");
    if (trimmed_cmd.len == 0) return sh.allocator.dupe(u8, "");

    // pwd fast path: share the pwd builtin's logical $PWD resolution so
    // $(pwd) and pwd agree after cd through a symlink.
    if (std.mem.eql(u8, trimmed_cmd, "pwd")) {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const cwd = builtins.logicalCwd(sh, &buf);
        return sh.allocator.dupe(u8, cwd);
    }

    const cap = try captureForked(sh, trimmed_cmd);
    sh.last_cmdsubst_status = cap.status;
    return cap.output;
}

/// An unlinked O_EXCL temp file for capturing command output. A regular file
/// never blocks on `write`, so a command emitting more than a pipe buffer
/// cannot deadlock a single-threaded reader-after-the-fact; unlinked
/// immediately, only the returned fd reaches the inode (no symlink/TOCTOU
/// window). Shared by command substitution and the session tool-child runner.
pub fn createCaptureFile() !compat.posix.fd_t {
    const O = compat.posix.O;
    var rnd: [8]u8 = undefined;
    var name_buf: [64]u8 = undefined;
    var attempt: u8 = 0;
    while (true) {
        compat.posix.randomBytes(&rnd);
        const path = std.fmt.bufPrintSentinel(&name_buf, "/tmp/zish_capture_{s}", .{std.fmt.bytesToHex(rnd, .lower)}, 0) catch return error.NameTooLong;
        if (compat.posix.openZ(path.ptr, O{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .CLOEXEC = true }, 0o600)) |fd| {
            std.Io.Dir.deleteFileAbsolute(compat.io(), path) catch {};
            return fd;
        } else |err| {
            attempt += 1;
            if (err == error.PathAlreadyExists and attempt < 8) continue;
            return err;
        }
    }
}

/// Run a command through pzish's own evaluator in a FORKED subshell with
/// stdout captured. Forking is what makes `$(...)` isolated (variable, cwd,
/// function and option changes stay in the child) and preserves its exit status
/// for `$?` and `set -e` (#169). The capture sink is an unlinked O_EXCL temp
/// file, so large output cannot deadlock a single-threaded reader.
fn captureForked(sh: *Shell, command: []const u8) !struct { output: []const u8, status: u8 } {
    const capfd = try createCaptureFile();
    defer compat.posix.close(capfd);

    // Flush pending buffered stdout before forking so it lands on the parent's
    // terminal rather than being duplicated into the capture.
    sh.stdout().flush() catch {};

    const pid = try compat.posix.fork();
    if (pid == 0) {
        var child_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        sh.allocator = child_arena.allocator();
        sh.clearTraps();
        // A command-substitution subshell is never the foreground job: keep it
        // in the parent's pgroup and let nested commands stay there too. Without
        // this flag, executeCommand's Session.begin treats the forked evaluator
        // as top-level foreground, calls setpgid/tcsetpgrp for its child from a
        // pgroup with SIGTTOU at SIG_DFL, and the child is born stopped
        // (SIGTTOU), leaking "[1]+ Stopped ..." into the captured output.
        sh.forked_child = true;
        // bash clears errexit inside command substitutions unless
        // inherit_errexit is enabled; keep `set -e` from aborting `$(false; echo ok)`.
        sh.opt_errexit = false;
        @import("jobs.zig").resetChildSignals();
        compat.posix.dup2(capfd, compat.posix.STDOUT_FILENO) catch compat.posix.exit(1);
        if (capfd != compat.posix.STDOUT_FILENO) compat.posix.close(capfd);
        const status: u8 = sh.executeCommand(command) catch |err|
            @import("eval.zig").childStatus(sh, err);
        sh.stdout().flush() catch {};
        compat.posix.exit(status);
    }

    const w = compat.posix.waitpid(pid, 0);
    const status: u8 = if (compat.posix.W.IFEXITED(w.status))
        compat.posix.W.EXITSTATUS(w.status)
    else if (compat.posix.W.IFSIGNALED(w.status))
        @truncate(128 + @as(u32, @intCast(@intFromEnum(compat.posix.W.TERMSIG(w.status)))))
    else
        1;

    _ = compat.posix.lseek(capfd, 0, 0) catch return error.SeekFailed; // SEEK_SET
    var buffer: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buffer.deinit(sh.allocator);
    var tmp: [4096]u8 = undefined;
    while (true) {
        const n = compat.posix.read(capfd, &tmp) catch break;
        if (n == 0) break;
        try buffer.appendSlice(sh.allocator, tmp[0..n]);
    }
    return .{ .output = try buffer.toOwnedSlice(sh.allocator), .status = status };
}
