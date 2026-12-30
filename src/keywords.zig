// keywords.zig - Shell keywords and builtins for pzish
// Centralized list for lexer, highlighter, and completion

const std = @import("std");
const builtins = @import("builtins.zig");

pub const shell_keywords = [_][]const u8{
    "break",
    "case",
    "coproc",
    "do",
    "done",
    "elif",
    "else",
    "esac",
    "exec",
    "exit",
    "fi",
    "for",
    "function",
    "if",
    "in",
    "return",
    "select",
    "then",
    "time",
    "trap",
    "until",
    "while",
};

/// Standard bash builtin names for syntax highlighting and completion, merged
/// with every name in builtins.table at comptime so highlighting/completion can
/// never drift from runtime dispatch (#256).
const standard_builtins = [_][]const u8{
    ":",        ".",        "[",
    "alias",    "bg",       "bind",
    "builtin",  "caller",   "cd",
    "command",  "compgen",  "complete",
    "compopt",  "continue", "declare",
    "dirs",     "disown",   "echo",
    "enable",   "eval",     "exec",
    "exit",     "export",   "false",
    "fc",       "fg",       "getopts",
    "hash",     "help",     "history",
    "jobs",     "kill",     "let",
    "local",    "logout",   "mapfile",
    "popd",     "printf",   "pushd",
    "pwd",      "read",     "readarray",
    "readonly", "return",   "set",
    "shift",    "shopt",    "source",
    "suspend",  "test",     "times",
    "trap",     "true",     "type",
    "typeset",  "ulimit",   "umask",
    "unalias",  "unset",    "wait",
};

fn addUnique(names: [][]const u8, count: *usize, name: []const u8) void {
    for (names[0..count.*]) |existing| {
        if (std.mem.eql(u8, existing, name)) return;
    }
    names[count.*] = name;
    count.* += 1;
}

const builtin_count = blk: {
    @setEvalBranchQuota(10000);
    var names: [96][]const u8 = undefined;
    var n: usize = 0;
    for (standard_builtins) |b| addUnique(&names, &n, b);
    for (builtins.table) |b| addUnique(&names, &n, b.name);
    break :blk n;
};

pub const shell_builtins: [builtin_count][]const u8 = blk: {
    @setEvalBranchQuota(10000);
    var names: [builtin_count][]const u8 = undefined;
    var n: usize = 0;
    for (standard_builtins) |b| addUnique(&names, &n, b);
    for (builtins.table) |b| addUnique(&names, &n, b.name);
    break :blk names;
};

const keyword_map = blk: {
    var kvs: [shell_keywords.len]struct { []const u8, void } = undefined;
    for (shell_keywords, 0..) |kw, i| kvs[i] = .{ kw, {} };
    break :blk std.StaticStringMap(void).initComptime(kvs);
};
const builtin_map = blk: {
    var kvs: [shell_builtins.len]struct { []const u8, void } = undefined;
    for (shell_builtins, 0..) |b, i| kvs[i] = .{ b, {} };
    break :blk std.StaticStringMap(void).initComptime(kvs);
};

pub fn isKeyword(word: []const u8) bool {
    return keyword_map.has(word);
}

pub fn isBuiltin(word: []const u8) bool {
    return builtin_map.has(word);
}
