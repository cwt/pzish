// builtins.zig - all shell builtin commands
const std = @import("std");
const Shell = @import("Shell.zig");
const argv_mod = @import("argv.zig");
const lexer = @import("lexer.zig");
const parser = @import("parser.zig");
const input_mod = @import("input.zig");
const BindableAction = input_mod.BindableAction;
const glob = @import("glob.zig");
const compat = @import("compat.zig");
const types = @import("types.zig");
const foreground = @import("foreground.zig");
const session_mod = @import("session.zig");
// libc's variadic snprintf gives exact C printf flags/precision/%g semantics.
const c_snprintf = @extern(*const fn ([*]u8, usize, [*:0]const u8, ...) callconv(.c) c_int, .{ .name = "snprintf" });

/// One builtin: a name and the function that runs it.
///
/// A table rather than a chain of `if (std.mem.eql(...))`. The chain carried
/// a second, hand-maintained list in isBuiltin with the comment "This list
/// must stay in sync with dispatch() cases below" — a rule a human had to
/// remember. Deriving both from one table makes drift unrepresentable rather
/// than merely discouraged.
///
/// `run` returns `?u8`: null means "this name IS a builtin, but eval.zig
/// handles it" (feat, chpw), which the chain expressed the same way.
pub const Builtin = struct {
    name: []const u8,
    run: *const fn (*Shell, []const []const u8) anyerror!?u8,
};

// Adapters, so every entry has one signature. The alternative is a tagged
// union and a switch at the call site, which is more machinery for less.
fn bTrue(_: *Shell, _: []const []const u8) anyerror!?u8 {
    return 0;
}
fn bFalse(_: *Shell, _: []const []const u8) anyerror!?u8 {
    return 1;
}
fn bContinue(shell: *Shell, args: []const []const u8) anyerror!?u8 {
    const n: u32 = if (args.len > 1) std.fmt.parseInt(u32, args[1], 10) catch 1 else 1;
    return try shell.requestLoopControl(.continue_loop, n);
}
fn bBreak(shell: *Shell, args: []const []const u8) anyerror!?u8 {
    const n: u32 = if (args.len > 1) std.fmt.parseInt(u32, args[1], 10) catch 1 else 1;
    return try shell.requestLoopControl(.break_loop, n);
}
/// Handled in eval.zig; listed here so isBuiltin agrees with reality.
fn bElsewhere(_: *Shell, _: []const []const u8) anyerror!?u8 {
    return null;
}

/// Wrap `fn(*Shell, args) !u8` into the table signature.
fn withArgs(comptime f: fn (*Shell, []const []const u8) anyerror!u8) fn (*Shell, []const []const u8) anyerror!?u8 {
    return struct {
        fn call(sh: *Shell, args: []const []const u8) anyerror!?u8 {
            return try f(sh, args);
        }
    }.call;
}

/// Wrap `fn(*Shell) !u8` (the builtins that take no arguments).
fn noArgs(comptime f: fn (*Shell) anyerror!u8) fn (*Shell, []const []const u8) anyerror!?u8 {
    return struct {
        fn call(sh: *Shell, _: []const []const u8) anyerror!?u8 {
            return try f(sh);
        }
    }.call;
}

/// Every builtin pzish implements. Aliases (`:` for true, `[` for test, `.` for
/// source, `which` for type, `readarray` for mapfile, `declare` for local) are
/// separate rows pointing at the same function, so the alias set is data you
/// can read rather than `or` clauses buried in a condition.
pub const table = [_]Builtin{
    .{ .name = "true", .run = bTrue },
    .{ .name = ":", .run = bTrue },
    .{ .name = "false", .run = bFalse },
    .{ .name = "continue", .run = bContinue },
    .{ .name = "break", .run = bBreak },

    .{ .name = "cd", .run = withArgs(cd) },
    .{ .name = "pwd", .run = withArgs(pwd) },
    .{ .name = "pushd", .run = withArgs(pushd) },
    .{ .name = "popd", .run = withArgs(popd) },
    .{ .name = "dirs", .run = withArgs(dirs) },
    .{ .name = "..", .run = noArgs(dotdot) },
    .{ .name = "...", .run = noArgs(dotdotdot) },
    .{ .name = "-", .run = noArgs(dash) },

    .{ .name = "echo", .run = withArgs(echo) },
    .{ .name = "printf", .run = withArgs(printf) },
    .{ .name = "read", .run = withArgs(read) },
    .{ .name = "mapfile", .run = withArgs(mapfile) },
    .{ .name = "readarray", .run = withArgs(mapfile) },

    .{ .name = "test", .run = withArgs(testCmd) },
    .{ .name = "[", .run = withArgs(testCmd) },

    .{ .name = "export", .run = withArgs(exportVar) },
    .{ .name = "unset", .run = withArgs(unset) },
    .{ .name = "local", .run = withArgs(local) },
    .{ .name = "declare", .run = withArgs(local) },
    .{ .name = "typeset", .run = withArgs(local) },
    .{ .name = "let", .run = withArgs(letBuiltin) },
    .{ .name = "umask", .run = withArgs(umaskBuiltin) },
    .{ .name = "ulimit", .run = withArgs(ulimitBuiltin) },
    .{ .name = "readonly", .run = withArgs(readonly) },
    .{ .name = "set", .run = withArgs(set) },
    .{ .name = "shopt", .run = withArgs(shopt) },
    .{ .name = "shift", .run = withArgs(shift) },
    .{ .name = "getopts", .run = withArgs(getopts) },

    .{ .name = "alias", .run = withArgs(alias) },
    .{ .name = "unalias", .run = withArgs(unalias) },

    .{ .name = "source", .run = withArgs(source) },
    .{ .name = ".", .run = withArgs(source) },
    .{ .name = "eval", .run = withArgs(eval) },
    .{ .name = "exec", .run = withArgs(exec) },

    .{ .name = "type", .run = withArgs(typeCmd) },
    .{ .name = "which", .run = withArgs(typeCmd) },
    .{ .name = "hash", .run = withArgs(hash) },
    .{ .name = "history", .run = withArgs(history) },
    .{ .name = "help", .run = withArgs(help) },

    .{ .name = "jobs", .run = withArgs(jobs) },
    .{ .name = "fg", .run = withArgs(fg) },
    .{ .name = "bg", .run = withArgs(bg) },
    .{ .name = "wait", .run = withArgs(wait) },
    .{ .name = "kill", .run = withArgs(kill) },
    .{ .name = "disown", .run = withArgs(disown) },
    .{ .name = "trap", .run = withArgs(trap) },

    .{ .name = "exit", .run = withArgs(exit) },
    .{ .name = "return", .run = withArgs(returnCmd) },
    .{ .name = "builtin", .run = withArgs(builtinCmd) },
    .{ .name = "command", .run = withArgs(commandCmd) },
    .{ .name = "time", .run = withArgs(timeCmd) },
    .{ .name = "times", .run = withArgs(timesCmd) },
    .{ .name = "compgen", .run = withArgs(compgenCmd) },

    .{ .name = "feat", .run = bElsewhere },
    .{ .name = "chpw", .run = bElsewhere },

    .{ .name = "session", .run = withArgs(sessionCmd) },
};

const builtin_map = blk: {
    var kvs: [table.len]struct { []const u8, Builtin } = undefined;
    for (table, 0..) |b, i| kvs[i] = .{ b.name, b };
    break :blk std.StaticStringMap(Builtin).initComptime(kvs);
};

fn lookup(name: []const u8) ?Builtin {
    return builtin_map.get(name);
}

/// Is `name` a builtin dispatch() knows about?
///
/// Derived from the same table dispatch uses, so the two cannot disagree.
/// (For syntax highlighting of standard bash builtins, see
/// keywords.shell_builtins instead — that list is deliberately wider.)
pub fn isBuiltin(name: []const u8) bool {
    return lookup(name) != null;
}

// main dispatch function - called from eval.zig
pub fn dispatch(shell: *Shell, cmd_name: []const u8, args: []const []const u8) !?u8 {
    const b = lookup(cmd_name) orelse return null; // not a builtin
    return b.run(shell, args) catch |err| switch (err) {
        error.ReadonlyVariable => 1,
        else => err,
    };
}

// ============ directory builtins ============

/// True when `path` is an absolute path that resolves to the same directory
/// as "." right now. Used to validate logical $PWD before trusting it.
fn cwdPathValid(path: []const u8) bool {
    if (path.len == 0 or path[0] != '/' or path.len >= std.fs.max_path_bytes) return false;
    var zbuf: [std.fs.max_path_bytes]u8 = undefined;
    @memcpy(zbuf[0..path.len], path);
    zbuf[path.len] = 0;
    const pathz: [*:0]const u8 = @ptrCast(&zbuf);
    return compat.posix.pathIsCwd(pathz);
}

/// Logical current directory: $PWD when it still names ".", else physical
/// getcwd. Copies into `buf` so callers can safely mutate variables afterwards.
pub fn logicalCwd(shell: *Shell, buf: []u8) []const u8 {
    if (shell.variables.get("PWD")) |pwd_var| {
        if (cwdPathValid(pwd_var) and pwd_var.len <= buf.len) {
            @memcpy(buf[0..pwd_var.len], pwd_var);
            return buf[0..pwd_var.len];
        }
    }
    return compat.posix.getcwd(buf) catch "";
}

/// Lexically normalize `base` + `path` (absolute path replaces `base`),
/// removing "." and resolving ".." without consulting symlinks.
fn normalizeLogicalPath(allocator: std.mem.Allocator, base: []const u8, path: []const u8) ![]u8 {
    var combined: std.ArrayListUnmanaged(u8) = .empty;
    defer combined.deinit(allocator);
    if (path.len > 0 and path[0] == '/') {
        try combined.appendSlice(allocator, path);
    } else {
        if (base.len > 0) {
            try combined.appendSlice(allocator, base);
            if (base[base.len - 1] != '/') try combined.append(allocator, '/');
        } else {
            try combined.append(allocator, '/');
        }
        try combined.appendSlice(allocator, path);
    }

    var comps: std.ArrayListUnmanaged([]const u8) = .empty;
    defer comps.deinit(allocator);
    var it = std.mem.splitScalar(u8, combined.items, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (comps.items.len > 0) _ = comps.pop();
            continue;
        }
        try comps.append(allocator, part);
    }

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    if (comps.items.len == 0) {
        try out.append(allocator, '/');
    } else {
        for (comps.items) |part| {
            try out.append(allocator, '/');
            try out.appendSlice(allocator, part);
        }
    }
    return out.toOwnedSlice(allocator);
}

/// Record OLDPWD/PWD after a successful chdir. In logical mode the candidate
/// path is kept only if it still resolves to the new working directory;
/// otherwise fall back to physical getcwd.
fn updatePwdAfterChdir(shell: *Shell, old_pwd: []const u8, target: []const u8, physical: bool) !void {
    var new_buf: [std.fs.max_path_bytes]u8 = undefined;
    var new_pwd: []const u8 = "";
    if (!physical and old_pwd.len > 0) {
        const cand = try normalizeLogicalPath(shell.allocator, old_pwd, target);
        defer shell.allocator.free(cand);
        if (cwdPathValid(cand) and cand.len <= new_buf.len) {
            @memcpy(new_buf[0..cand.len], cand);
            new_pwd = new_buf[0..cand.len];
        }
    }
    if (new_pwd.len == 0) new_pwd = compat.posix.getcwd(&new_buf) catch "";
    if (old_pwd.len > 0) try setVar(shell, "OLDPWD", old_pwd);
    if (new_pwd.len > 0) try setVar(shell, "PWD", new_pwd);
}

fn cd(shell: *Shell, args: []const []const u8) !u8 {
    var physical = false;
    var arg_start: usize = 1;
    while (arg_start < args.len) {
        const a = args[arg_start];
        if (std.mem.eql(u8, a, "--")) {
            arg_start += 1;
            break;
        }
        if (std.mem.eql(u8, a, "-L")) {
            physical = false;
            arg_start += 1;
            continue;
        }
        if (std.mem.eql(u8, a, "-P")) {
            physical = true;
            arg_start += 1;
            continue;
        }
        if (a.len > 1 and a[0] == '-' and !std.mem.eql(u8, a, "-")) {
            for (a[1..]) |f| {
                switch (f) {
                    'L' => physical = false,
                    'P' => physical = true,
                    else => {
                        try shell.diagnostics().print("cd: {s}: invalid option\n", .{a});
                        return 2;
                    },
                }
            }
            arg_start += 1;
            continue;
        }
        break;
    }

    var old_buf: [std.fs.max_path_bytes]u8 = undefined;
    const old_pwd = logicalCwd(shell, &old_buf);

    var target_buf: [std.fs.max_path_bytes]u8 = undefined;
    var target: []const u8 = "";
    var print_target = false;
    if (arg_start < args.len) {
        const arg = args[arg_start];
        if (std.mem.eql(u8, arg, "-")) {
            const oldpwd = shell.variables.get("OLDPWD") orelse
                compat.posix.getenv("OLDPWD") orelse {
                try shell.diagnostics().writeAll("cd: OLDPWD not set\n");
                return 1;
            };
            if (oldpwd.len > target_buf.len) {
                try shell.diagnostics().writeAll("cd: OLDPWD path too long\n");
                return 1;
            }
            @memcpy(target_buf[0..oldpwd.len], oldpwd);
            target = target_buf[0..oldpwd.len];
            print_target = true;
        } else {
            target = arg;
        }
    } else {
        target = (shell.variables.get("HOME") orelse compat.posix.getenv("HOME")) orelse {
            try shell.diagnostics().writeAll("cd: HOME not set\n");
            return 1;
        };
    }

    // In logical mode, resolve relative `..` against $PWD before chdir so
    // `cd /bin; cd ..` reaches `/` (logical parent) rather than `/usr` (#182).
    var logical_owned: ?[]u8 = null;
    defer if (logical_owned) |p| shell.allocator.free(p);
    if (!physical and old_pwd.len > 0 and target.len > 0 and target[0] != '/' and
        std.mem.indexOf(u8, target, "..") != null)
    {
        logical_owned = try normalizeLogicalPath(shell.allocator, old_pwd, target);
        target = logical_owned.?;
    }

    compat.posix.chdir(target) catch {
        try shell.diagnostics().print("cd: {s}: no such file or directory\n", .{target});
        return 1;
    };

    if (print_target) try shell.stdout().print("{s}\n", .{target});
    try updatePwdAfterChdir(shell, old_pwd, target, physical);
    return 0;
}

fn pwd(shell: *Shell, args: []const []const u8) !u8 {
    var physical = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--")) break;
        if (std.mem.eql(u8, a, "-P")) {
            physical = true;
            continue;
        }
        if (std.mem.eql(u8, a, "-L")) {
            physical = false;
            continue;
        }
        if (a.len > 1 and a[0] == '-') {
            try shell.diagnostics().print("pwd: {s}: invalid option\n", .{a});
            return 2;
        }
        break;
    }

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = if (physical)
        compat.posix.getcwd(&cwd_buf) catch {
            try shell.diagnostics().writeAll("pwd: cannot get current directory\n");
            return 1;
        }
    else blk: {
        const logical = logicalCwd(shell, &cwd_buf);
        if (logical.len == 0) {
            try shell.diagnostics().writeAll("pwd: cannot get current directory\n");
            return 1;
        }
        break :blk logical;
    };
    try shell.stdout().print("{s}\n", .{cwd});
    return 0;
}

fn dotdot(shell: *Shell) !u8 {
    var old_buf: [std.fs.max_path_bytes]u8 = undefined;
    const old_pwd = logicalCwd(shell, &old_buf);
    compat.posix.chdir("..") catch {
        try shell.diagnostics().writeAll("..: cannot go up\n");
        return 1;
    };
    try updatePwdAfterChdir(shell, old_pwd, "..", false);
    return 0;
}

fn dotdotdot(shell: *Shell) !u8 {
    var old_buf: [std.fs.max_path_bytes]u8 = undefined;
    const old_pwd = logicalCwd(shell, &old_buf);
    compat.posix.chdir("../..") catch {
        try shell.diagnostics().writeAll("...: cannot go up\n");
        return 1;
    };
    try updatePwdAfterChdir(shell, old_pwd, "../..", false);
    return 0;
}

fn dash(shell: *Shell) !u8 {
    const oldpwd_raw = shell.variables.get("OLDPWD") orelse
        compat.posix.getenv("OLDPWD") orelse {
        try shell.diagnostics().writeAll("-: OLDPWD not set\n");
        return 1;
    };

    var target_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (oldpwd_raw.len > target_buf.len) {
        try shell.diagnostics().writeAll("-: OLDPWD path too long\n");
        return 1;
    }
    @memcpy(target_buf[0..oldpwd_raw.len], oldpwd_raw);
    const target = target_buf[0..oldpwd_raw.len];

    var old_buf: [std.fs.max_path_bytes]u8 = undefined;
    const old_pwd = logicalCwd(shell, &old_buf);

    compat.posix.chdir(target) catch {
        try shell.diagnostics().print("-: {s}: no such directory\n", .{target});
        return 1;
    };

    try shell.stdout().print("{s}\n", .{target});
    try updatePwdAfterChdir(shell, old_pwd, target, false);
    return 0;
}

pub fn pushd(shell: *Shell, args: []const []const u8) !u8 {
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = logicalCwd(shell, &cwd_buf);
    if (cwd.len == 0) {
        try shell.diagnostics().writeAll("pushd: cannot get current directory\n");
        return 1;
    }

    var path_start: usize = 1;
    if (path_start < args.len and std.mem.eql(u8, args[path_start], "--")) path_start += 1;
    if (path_start >= args.len) {
        if (shell.dir_stack.items.len == 0) {
            try shell.diagnostics().writeAll("pushd: no other directory\n");
            return 1;
        }
        const top = shell.dir_stack.pop() orelse {
            try shell.diagnostics().writeAll("pushd: no other directory\n");
            return 1;
        };
        var top_owned = true;
        errdefer if (top_owned) shell.allocator.free(@constCast(top));
        compat.posix.chdir(top) catch {
            try shell.diagnostics().print("pushd: {s}: no such directory\n", .{top});
            shell.dir_stack.append(shell.allocator, top) catch {
                shell.allocator.free(@constCast(top));
                return 1;
            };
            top_owned = false;
            return 1;
        };
        try updatePwdAfterChdir(shell, cwd, top, false);
        shell.allocator.free(@constCast(top)); // free the popped string after successful chdir
        top_owned = false;
        const cwd_copy = try shell.allocator.dupe(u8, cwd);
        errdefer shell.allocator.free(cwd_copy);
        try shell.dir_stack.append(shell.allocator, cwd_copy);
        try printDirStack(shell);
        return 0;
    }

    const path = args[path_start];
    compat.posix.chdir(path) catch {
        try shell.diagnostics().print("pushd: {s}: no such directory\n", .{path});
        return 1;
    };
    try updatePwdAfterChdir(shell, cwd, path, false);

    const cwd_copy = try shell.allocator.dupe(u8, cwd);
    errdefer shell.allocator.free(cwd_copy);
    try shell.dir_stack.append(shell.allocator, cwd_copy);
    try printDirStack(shell);
    return 0;
}

pub fn popd(shell: *Shell, args: []const []const u8) !u8 {
    _ = args;

    if (shell.dir_stack.items.len == 0) {
        try shell.diagnostics().writeAll("popd: directory stack empty\n");
        return 1;
    }

    const path = shell.dir_stack.pop() orelse {
        try shell.diagnostics().writeAll("popd: directory stack empty\n");
        return 1;
    };
    defer shell.allocator.free(path);

    var old_buf: [std.fs.max_path_bytes]u8 = undefined;
    const old_pwd = logicalCwd(shell, &old_buf);

    compat.posix.chdir(path) catch {
        try shell.diagnostics().print("popd: {s}: no such directory\n", .{path});
        return 1;
    };
    try updatePwdAfterChdir(shell, old_pwd, path, false);

    try printDirStack(shell);
    return 0;
}

pub fn dirs(shell: *Shell, args: []const []const u8) !u8 {
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "-c")) {
            for (shell.dir_stack.items) |p| shell.allocator.free(p);
            shell.dir_stack.clearRetainingCapacity();
            return 0;
        }
    }
    try printDirStack(shell);
    return 0;
}

fn printDirStack(shell: *Shell) !void {
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = logicalCwd(shell, &cwd_buf);
    const home = shell.variables.get("HOME") orelse compat.posix.getenv("HOME");
    if (home) |h| {
        if (h.len > 0 and std.mem.eql(u8, cwd, h)) {
            try shell.stdout().writeAll("~");
        } else try shell.stdout().print("{s}", .{cwd});
    } else try shell.stdout().print("{s}", .{cwd});
    var i: usize = shell.dir_stack.items.len;
    while (i > 0) {
        i -= 1;
        try shell.stdout().print(" {s}", .{shell.dir_stack.items[i]});
    }
    try shell.stdout().writeAll("\n");
}

// ============ io builtins ============

fn echo(shell: *Shell, args: []const []const u8) !u8 {
    var interpret_escapes = false;
    var print_newline = true;
    var start: usize = 1;

    // parse flags — only commit a cluster when every character is valid (#176)
    while (start < args.len) {
        const arg = args[start];
        if (arg.len >= 2 and arg[0] == '-') {
            var valid = true;
            var esc = interpret_escapes;
            var nl = print_newline;
            for (arg[1..]) |c| {
                switch (c) {
                    'e' => esc = true,
                    'n' => nl = false,
                    'E' => esc = false,
                    else => {
                        valid = false;
                        break;
                    },
                }
            }
            if (valid) {
                interpret_escapes = esc;
                print_newline = nl;
                start += 1;
                continue;
            }
        }
        break;
    }

    // output args
    for (args[start..], 0..) |arg, i| {
        if (i > 0) try shell.stdout().writeAll(" ");
        if (interpret_escapes) {
            // \c suppresses everything after it, including the newline.
            if (try writeEscaped(shell, arg)) return 0;
        } else {
            try shell.stdout().writeAll(arg);
        }
    }
    if (print_newline) try shell.stdout().writeAll("\n");
    return 0;
}

/// Write `s` with backslash escapes decoded (echo -e dialect). Returns true if
/// a `\c` was hit: bash then suppresses ALL further output, including the other
/// arguments and the trailing newline.
fn writeEscaped(shell: *Shell, s: []const u8) !bool {
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '\\') {
            const esc = parseEscape(s[i + 1 ..], .echo);
            if (esc.stop) return true;
            try shell.stdout().writeAll(esc.slice());
            i += 1 + esc.len;
        } else {
            try shell.stdout().writeByte(s[i]);
            i += 1;
        }
    }
    return false;
}

fn printf(shell: *Shell, argv_in: []const []const u8) !u8 {
    // `-v NAME` assigns the output to NAME instead of printing it (bash).
    var argv = argv_in;
    var var_name: ?[]const u8 = null;
    if (argv.len >= 3 and std.mem.eql(u8, argv[1], "-v")) {
        const name = argv[2];
        const base = if (std.mem.indexOfScalar(u8, name, '[')) |lb| name[0..lb] else name;
        const valid = base.len > 0 and isValidName(base) and
            (std.mem.indexOfScalar(u8, name, '[') == null or std.mem.endsWith(u8, name, "]"));
        if (!valid) {
            try shell.diagnostics().print("printf: `{s}': not a valid identifier\n", .{name});
            return 2;
        }
        var_name = name;
        argv = argv[2..]; // argv[0] stays a name slot
    }
    // Invalid options fail with status 2 (bash), not printed as format text.
    if (argv.len >= 2 and argv[1].len > 1 and argv[1][0] == '-' and
        !std.mem.eql(u8, argv[1], "--"))
    {
        try shell.diagnostics().print("printf: {s}: invalid option\n", .{argv[1]});
        return 2;
    }
    // `--` ends options: `printf -- "$fmt" args` must use "$fmt" as the
    // format, not print a literal `--`. Drop it; args[0] stays the name slot.
    const args = if (argv.len >= 2 and std.mem.eql(u8, argv[1], "--")) argv[1..] else argv;
    if (args.len < 2) {
        try shell.diagnostics().writeAll("printf: usage: printf [-v var] format [arguments]\n");
        return 2;
    }

    var captured: std.Io.Writer.Allocating = .init(shell.allocator);
    defer captured.deinit();
    const status = try printfTo(shell, if (var_name != null) &captured.writer else shell.stdout(), args);
    if (var_name) |name| {
        if (std.mem.indexOfScalar(u8, name, '[')) |lb| {
            if (!std.mem.endsWith(u8, name, "]")) {
                try shell.diagnostics().print("printf: `{s}': not a valid identifier\n", .{name});
                return 2;
            }
            const arr_name = name[0..lb];
            const sub = std.mem.trim(u8, name[lb + 1 .. name.len - 1], " \t");
            const arith = @import("arith.zig");
            const idx = arith.evaluateArithSource(shell, sub) catch {
                try shell.diagnostics().print("printf: `{s}': bad array subscript\n", .{name});
                return 1;
            };
            const pos = shell.resolveArraySubscript(arr_name, idx) orelse {
                try shell.diagnostics().print("printf: `{s}': bad array subscript\n", .{name});
                return 1;
            };
            try shell.setArrayElement(arr_name, pos, captured.written());
        } else {
            try setVar(shell, name, captured.written());
        }
    }
    return status;
}

fn printfTo(shell: *Shell, writer: *std.Io.Writer, args: []const []const u8) !u8 {
    const format = args[1];
    var arg_idx: usize = 2;
    var invalid = false;
    var out_of_range = false;

    // POSIX: the format is reused as often as necessary to consume all the
    // arguments (`printf '%s\n' a b c` prints three lines). Repeat until every
    // argument is consumed; break if a whole pass consumes no argument (the
    // format has no conversions) so a format like "hi\n" prints exactly once
    // instead of looping forever.
    while (true) {
        const pass_start = arg_idx;
        var i: usize = 0;
        while (i < format.len) {
            if (format[i] == '\\') {
                const escaped = parseEscape(format[i + 1 ..], .printf_format);
                try writer.writeAll(escaped.slice());
                i += 1 + escaped.len;
            } else if (format[i] == '%') {
                var spec = printfParseSpec(format[i..]);
                if (spec.specifier == '%') {
                    try writer.writeByte('%');
                } else {
                    // `*` takes its width — and its precision — from the
                    // argument list, before the value argument. Without this a
                    // `%*s` was parsed as the unknown conversion `*` followed by
                    // the literal `s`, so `printf '[%*s]' 5 x` printed `[s][s]`.
                    if (spec.width_star) {
                        applyStarWidth(&spec, if (arg_idx < args.len) args[arg_idx] else "0");
                        if (arg_idx < args.len) arg_idx += 1;
                    }
                    if (spec.precision_star) {
                        const p = if (arg_idx < args.len) args[arg_idx] else "0";
                        if (arg_idx < args.len) arg_idx += 1;
                        const pv = printfParseInt(p, true);
                        spec.precision = if (printfCharConst(p)) |cp|
                            @min(@as(usize, @intCast(cp)), 65536)
                        else if (pv.ok and pv.val >= 0)
                            @min(@as(usize, @intCast(pv.val)), 65536)
                        else
                            null; // negative precision means omitted (bash)
                    }
                    const arg = if (arg_idx < args.len) args[arg_idx] else if (std.mem.indexOfScalar(u8, "diuxXofFeEgG", spec.specifier) != null) "0" else "";
                    if (arg_idx < args.len) arg_idx += 1;
                    // %b's \c aborts the whole printf: rest of the format,
                    // remaining arguments, and any format-reuse passes.
                    if (try printfFormatArg(shell, writer, spec, arg, &invalid, &out_of_range))
                        return if (invalid) 1 else 0;
                }
                i += spec.len;
            } else {
                try writer.writeByte(format[i]);
                i += 1;
            }
        }
        if (arg_idx >= args.len) break; // all arguments consumed
        if (arg_idx == pass_start) break; // format has no conversions — avoid infinite loop
    }
    if (invalid) {
        try shell.diagnostics().writeAll("printf: invalid number\n");
    }
    if (invalid or out_of_range) return 1;
    return 0;
}

const PrintfSpec = struct {
    specifier: u8,
    time_fmt: ?[]const u8 = null,
    width: ?usize = null,
    precision: ?usize = null,
    /// The width/precision came from a `*` and must be consumed from the
    /// argument list before the value argument itself.
    width_star: bool = false,
    precision_star: bool = false,
    left_align: bool = false,
    zero_pad: bool = false,
    plus: bool = false,
    space: bool = false,
    alt: bool = false,
    len: usize,
};

fn printfParseSpec(fmt: []const u8) PrintfSpec {
    if (fmt.len < 2 or fmt[0] != '%') return .{ .specifier = 0, .len = 1 };

    var pos: usize = 1;
    var left_align = false;
    var zero_pad = false;
    var plus = false;
    var space = false;
    var alt = false;

    // flags
    while (pos < fmt.len) {
        switch (fmt[pos]) {
            '-' => left_align = true,
            '0' => if (!left_align) {
                zero_pad = true;
            },
            '+' => plus = true,
            ' ' => space = true,
            '#' => alt = true,
            else => break,
        }
        pos += 1;
    }

    // width — a literal count, or `*`: take it from the next argument
    var width: ?usize = null;
    var width_star = false;
    if (pos < fmt.len and fmt[pos] == '*') {
        width_star = true;
        pos += 1;
    } else {
        const width_start = pos;
        while (pos < fmt.len and fmt[pos] >= '0' and fmt[pos] <= '9') : (pos += 1) {}
        if (pos > width_start) {
            width = std.fmt.parseInt(usize, fmt[width_start..pos], 10) catch null;
        }
    }

    // precision — `.` then a literal count, `.*` (from the next argument), or a
    // bare `.` meaning zero
    var precision: ?usize = null;
    var precision_star = false;
    if (pos < fmt.len and fmt[pos] == '.') {
        pos += 1;
        if (pos < fmt.len and fmt[pos] == '*') {
            precision_star = true;
            pos += 1;
        } else {
            const prec_start = pos;
            while (pos < fmt.len and fmt[pos] >= '0' and fmt[pos] <= '9') : (pos += 1) {}
            precision = std.fmt.parseInt(usize, fmt[prec_start..pos], 10) catch 0;
        }
    }

    // specifier — including bash's %(<strftime>)T time conversion
    var time_fmt: ?[]const u8 = null;
    var specifier: u8 = if (pos < fmt.len) fmt[pos] else 0;
    if (specifier == '(') {
        if (std.mem.indexOfScalarPos(u8, fmt, pos + 1, ')')) |close| {
            if (close + 1 < fmt.len and fmt[close + 1] == 'T') {
                time_fmt = fmt[pos + 1 .. close];
                specifier = 'T';
                pos = close + 2;
            }
        }
    }
    if (specifier != 0 and time_fmt == null) pos += 1;

    return .{
        .specifier = specifier,
        .time_fmt = time_fmt,
        .width = width,
        .precision = precision,
        .width_star = width_star,
        .precision_star = precision_star,
        .left_align = left_align,
        .zero_pad = zero_pad,
        .plus = plus,
        .space = space,
        .alt = alt,
        .len = pos,
    };
}

/// Decode a printf numeric character constant (`'c` or `"c`). Returns the
/// Unicode scalar value for a valid RFC 3629 UTF-8 character, 0 for a bare
/// quote, or the first raw byte for an invalid, truncated, overlong, surrogate,
/// or >U+10FFFF sequence (note: bash still decodes 4-byte >U+10FFFF sequences
/// in some contexts). Must be called on the untrimmed argument: leading space
/// disables character-constant syntax in bash.
fn printfCharConst(arg: []const u8) ?u21 {
    if (arg.len == 0 or (arg[0] != '\'' and arg[0] != '"')) return null;
    const rest = arg[1..];
    if (rest.len == 0) return 0;
    const b0 = rest[0];
    if (b0 < 0x80) return b0;
    const len = std.unicode.utf8ByteSequenceLength(b0) catch return b0;
    if (len > rest.len) return b0;
    return std.unicode.utf8Decode(rest[0..len]) catch return b0;
}

/// Bash printf numeric arguments: optional sign, 0x/0 hex/octal (leading 0),
/// base#digits, decimal, or 'c character constants. Returns ok=false on an
/// invalid number, and range=true on overflow (saturating like bash's
/// strtoimax/strtoumax instead of trapping in ReleaseSafe).
fn printfParseInt(arg: []const u8, signed: bool) struct { val: i64, ok: bool, range: bool } {
    if (printfCharConst(arg)) |cp| return .{ .val = @as(i64, @intCast(cp)), .ok = true, .range = false };
    const trimmed = std.mem.trim(u8, arg, " \t\n\r");
    if (trimmed.len == 0) return .{ .val = 0, .ok = false, .range = false };
    var neg = false;
    var body = trimmed;
    if (body[0] == '+' or body[0] == '-') {
        neg = body[0] == '-';
        body = body[1..];
        if (body.len == 0) return .{ .val = 0, .ok = false, .range = false };
    }
    var base: u8 = 10;
    if (body.len >= 2 and body[0] == '0' and (body[1] == 'x' or body[1] == 'X')) {
        base = 16;
        body = body[2..];
    } else if (body[0] == '0') {
        base = 8;
    }
    if (std.mem.indexOfScalar(u8, body, '#')) |h| {
        base = std.fmt.parseInt(u8, body[0..h], 10) catch return .{ .val = 0, .ok = false, .range = false };
        if (base < 2 or base > 64) return .{ .val = 0, .ok = false, .range = false };
        body = body[h + 1 ..];
    }
    if (body.len == 0) return .{ .val = 0, .ok = true, .range = false };
    var range = false;
    var v: u64 = 0;
    for (body) |c| {
        const d: u64 = if (c >= '0' and c <= '9')
            c - '0'
        else if (c >= 'a' and c <= 'z')
            c - 'a' + 10
        else if (c >= 'A' and c <= 'Z')
            c - 'A' + 10
        else if (c == '@') 62 else if (c == '_') 63 else return .{ .val = 0, .ok = false, .range = false };
        if (d >= base) return .{ .val = 0, .ok = false, .range = false };
        if (range) continue; // keep validating digits after saturation
        const mul = @mulWithOverflow(v, base);
        if (mul[1] != 0) {
            range = true;
            v = std.math.maxInt(u64);
            continue;
        }
        const add = @addWithOverflow(mul[0], d);
        if (add[1] != 0) {
            range = true;
            v = std.math.maxInt(u64);
            continue;
        }
        v = add[0];
    }
    if (signed) {
        const limit: u64 = if (neg) (@as(u64, 1) << 63) else std.math.maxInt(i64);
        if (v > limit) {
            return .{ .val = if (neg) std.math.minInt(i64) else std.math.maxInt(i64), .ok = true, .range = true };
        }
        if (neg) {
            const val = if (v == (@as(u64, 1) << 63))
                std.math.minInt(i64)
            else
                -%@as(i64, @intCast(v));
            return .{ .val = val, .ok = true, .range = range };
        }
        return .{ .val = @intCast(v), .ok = true, .range = range };
    }
    return .{ .val = @bitCast(if (neg) 0 -% v else v), .ok = true, .range = range };
}

/// Format strftime-style directives for bash's `printf '%(FMT)T' EPOCH`.
fn printfFormatTime(writer: anytype, fmt: []const u8, arg: []const u8) !void {
    // bash: -1 and empty mean current time, -2 means shell start time;
    // clamp other epochs to the range std.time.epoch handles without overflow
    // (getEpochDay uses u47) instead of panicking in ReleaseSafe (#158).
    const trimmed = std.mem.trim(u8, arg, " \t\n\r");
    const secs_i = printfParseInt(arg, true);
    const secs: u64 = if (trimmed.len == 0 or (secs_i.ok and secs_i.val == -1))
        @intCast(@max(0, compat.timestamp()))
    else if (secs_i.ok and secs_i.val == -2)
        @intCast(@max(0, compat.timestamp()))
    else if (secs_i.ok and secs_i.val >= 0)
        @min(@as(u64, @intCast(secs_i.val)), std.math.maxInt(u47) - 1)
    else
        0;
    const es = std.time.epoch.EpochSeconds{ .secs = secs };
    const ds = es.getDaySeconds();
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const year: i64 = @as(i64, yd.year);
    const month: u32 = @intFromEnum(md.month);
    const day: u32 = md.day_index + 1;
    var i: usize = 0;
    while (i < fmt.len) {
        if (fmt[i] != '%' or i + 1 >= fmt.len) {
            try writer.writeByte(fmt[i]);
            i += 1;
            continue;
        }
        const d = fmt[i + 1];
        var tmp: [32]u8 = undefined;
        const piece: []const u8 = switch (d) {
            'Y' => std.fmt.bufPrint(&tmp, "{d}", .{year}) catch "",
            'm' => std.fmt.bufPrint(&tmp, "{d:0>2}", .{month}) catch "",
            'd' => std.fmt.bufPrint(&tmp, "{d:0>2}", .{day}) catch "",
            'H' => std.fmt.bufPrint(&tmp, "{d:0>2}", .{ds.getHoursIntoDay()}) catch "",
            'M' => std.fmt.bufPrint(&tmp, "{d:0>2}", .{ds.getMinutesIntoHour()}) catch "",
            'S' => std.fmt.bufPrint(&tmp, "{d:0>2}", .{ds.getSecondsIntoMinute()}) catch "",
            'F' => std.fmt.bufPrint(&tmp, "{d:0>4}-{d:0>2}-{d:0>2}", .{ year, month, day }) catch "",
            'T' => std.fmt.bufPrint(&tmp, "{d:0>2}:{d:0>2}:{d:0>2}", .{
                ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(),
            }) catch "",
            's' => std.fmt.bufPrint(&tmp, "{d}", .{secs_i.val}) catch "",
            '%' => "%",
            else => &[_]u8{ '%', d },
        };
        try writer.writeAll(piece);
        i += 2;
    }
}

/// Resolve a `*` width from an argument. C (and bash) read a negative value as
/// "left-justify by this much" — the same instruction as the `-` flag — so the
/// sign is folded into `left_align` rather than becoming a bogus huge width.
fn applyStarWidth(spec: *PrintfSpec, text: []const u8) void {
    if (printfCharConst(text)) |cp| {
        spec.width = @min(@as(usize, @intCast(cp)), 65536);
        return;
    }
    const t = std.mem.trim(u8, text, " \t\n\r");
    const negative = t.len > 0 and t[0] == '-';
    const digits = if (negative) t[1..] else t;
    // Bound the padding width so a huge `*` argument cannot exhaust memory
    // or hang the shell; bash rejects out-of-range widths (#158).
    const mag: u64 = std.fmt.parseInt(u64, digits, 10) catch 0;
    if (negative) spec.left_align = true;
    spec.width = @intCast(@min(mag, 65536));
}

/// Rewrite Zig's float exponent (`3.142e4`, `1e-4`) into C printf's `e+04` /
/// `e-04` form, into `out`. `upper` uppercases the `e`. Falls back to the input
/// if it has no exponent or doesn't fit.
/// Format one argument per `spec`. Returns true when a %b argument hit `\c`,
/// which aborts the entire printf invocation (bash semantics).
/// Build a C printf conversion string from PrintfSpec and delegate numeric
/// conversions to libc snprintf so flags, precision and %g match bash (#176).
fn printfCFormat(shell: *Shell, spec: PrintfSpec, writer: anytype, arg: []const u8, invalid: *bool, out_of_range: *bool) !void {
    var fmt: [64]u8 = undefined;
    var fpos: usize = 0;
    fmt[fpos] = '%';
    fpos += 1;
    if (spec.left_align) {
        fmt[fpos] = '-';
        fpos += 1;
    }
    if (spec.plus) {
        fmt[fpos] = '+';
        fpos += 1;
    }
    if (spec.space) {
        fmt[fpos] = ' ';
        fpos += 1;
    }
    if (spec.alt) {
        fmt[fpos] = '#';
        fpos += 1;
    }
    if (spec.zero_pad and !spec.left_align and spec.precision == null) {
        fmt[fpos] = '0';
        fpos += 1;
    }
    if (spec.width) |w| {
        fpos += (std.fmt.bufPrint(fmt[fpos..], "{d}", .{@min(w, 65536)}) catch @as([]const u8, "")).len;
    }
    if (spec.precision) |pr| {
        fmt[fpos] = '.';
        fpos += 1;
        fpos += (std.fmt.bufPrint(fmt[fpos..], "{d}", .{@min(pr, 65536)}) catch @as([]const u8, "")).len;
    }
    const is_float = spec.specifier == 'f' or spec.specifier == 'F' or
        spec.specifier == 'e' or spec.specifier == 'E' or
        spec.specifier == 'g' or spec.specifier == 'G';
    if (!is_float) {
        fmt[fpos] = 'l';
        fmt[fpos + 1] = 'l';
        fpos += 2;
    }
    fmt[fpos] = spec.specifier;
    fpos += 1;
    fmt[fpos] = 0;

    var out: [512]u8 = undefined;
    const spec_c: [*:0]const u8 = @ptrCast(&fmt);
    var n: c_int = 0;
    var fval: f64 = 0;
    var ival: c_longlong = 0;
    var uval: c_ulonglong = 0;
    if (is_float) {
        fval = if (printfCharConst(arg)) |cp|
            @floatFromInt(cp)
        else blk: {
            const trimmed = std.mem.trim(u8, arg, " \t\n\r");
            break :blk std.fmt.parseFloat(f64, trimmed) catch blk2: {
                invalid.* = true;
                break :blk2 @as(f64, 0.0);
            };
        };
        n = c_snprintf(&out, out.len, spec_c, fval);
    } else if (spec.specifier == 'd' or spec.specifier == 'i') {
        const parsed = printfParseInt(arg, true);
        if (!parsed.ok) invalid.* = true;
        if (parsed.range) {
            out_of_range.* = true;
            try shell.diagnostics().print("printf: {s}: Numerical result out of range\n", .{arg});
        }
        ival = parsed.val;
        n = c_snprintf(&out, out.len, spec_c, ival);
    } else {
        const parsed = printfParseInt(arg, false);
        if (!parsed.ok) invalid.* = true;
        if (parsed.range) out_of_range.* = true;
        uval = @bitCast(parsed.val);
        n = c_snprintf(&out, out.len, spec_c, uval);
    }
    if (n < 0) return;
    const needed: usize = @intCast(n);
    if (needed < out.len) {
        try writer.writeAll(out[0..needed]);
        return;
    }
    // Wide numeric fields exceed the 512-byte stack buffer; format into an
    // exactly sized heap buffer instead of silently truncating (#276).
    const big = try shell.allocator.alloc(u8, needed + 1);
    defer shell.allocator.free(big);
    const n2 = if (is_float)
        c_snprintf(big.ptr, big.len, spec_c, fval)
    else if (spec.specifier == 'd' or spec.specifier == 'i')
        c_snprintf(big.ptr, big.len, spec_c, ival)
    else
        c_snprintf(big.ptr, big.len, spec_c, uval);
    if (n2 > 0) try writer.writeAll(big[0..@min(@as(usize, @intCast(n2)), needed)]);
}

fn printfFormatArg(shell: *Shell, writer: anytype, spec: PrintfSpec, arg: []const u8, invalid: *bool, out_of_range: *bool) !bool {
    var owned_output: ?[]u8 = null;
    defer if (owned_output) |o| shell.allocator.free(o);
    var output: []const u8 = "";

    switch (spec.specifier) {
        's' => {
            output = if (spec.precision) |p| arg[0..@min(p, arg.len)] else arg;
        },
        'c' => {
            // bash %c is the FIRST BYTE of the argument, never a numeric code;
            // an empty argument prints a NUL byte (padded to width).
            output = if (arg.len > 0) arg[0..1] else "\x00";
        },
        'T' => {
            try printfFormatTime(writer, spec.time_fmt orelse "", arg);
            return false;
        },
        'd', 'i', 'u', 'x', 'X', 'o', 'f', 'F', 'e', 'E', 'g', 'G' => {
            try printfCFormat(shell, spec, writer, arg, invalid, out_of_range);
            return false;
        },
        'b' => {
            // string with backslash escapes interpreted (\t, \n, \xNN, \0nnn…)
            var cap: std.Io.Writer.Allocating = .init(shell.allocator);
            defer cap.deinit();
            var k: usize = 0;
            while (k < arg.len) {
                if (arg[k] == '\\') {
                    const esc = parseEscape(arg[k + 1 ..], .printf_b);
                    if (esc.stop) {
                        try writer.writeAll(cap.written());
                        return true;
                    }
                    if (esc.len > 0) {
                        try cap.writer.writeAll(esc.slice());
                        k += 1 + esc.len;
                        continue;
                    }
                }
                try cap.writer.writeByte(arg[k]);
                k += 1;
            }
            owned_output = try shell.allocator.dupe(u8, cap.written());
            output = owned_output.?;
        },
        'q' => {
            var cap: std.Io.Writer.Allocating = .init(shell.allocator);
            defer cap.deinit();
            // Quote so the result re-reads as this exact word (bash %q):
            //  - empty            -> ''
            //  - any control byte -> wrap the WHOLE word in $'...' (so a newline
            //    becomes $'a\nb', which round-trips; a backslash-newline would
            //    reparse as a line continuation and NOT round-trip)
            //  - otherwise        -> backslash-escape shell metacharacters in place
            if (arg.len == 0) {
                try cap.writer.writeAll("''");
            }
            var has_ctrl = false;
            for (arg) |c| {
                if (c < 0x20 or c == 0x7f) has_ctrl = true;
            }
            if (has_ctrl) {
                try cap.writer.writeAll("$'");
                for (arg) |c| switch (c) {
                    '\n' => try cap.writer.writeAll("\\n"),
                    '\t' => try cap.writer.writeAll("\\t"),
                    '\r' => try cap.writer.writeAll("\\r"),
                    '\\' => try cap.writer.writeAll("\\\\"),
                    '\'' => try cap.writer.writeAll("\\'"),
                    else => {
                        if (c < 0x20 or c == 0x7f) {
                            var ob: [8]u8 = undefined;
                            try cap.writer.writeAll(std.fmt.bufPrint(&ob, "\\{o:0>3}", .{c}) catch "");
                        } else try cap.writer.writeByte(c);
                    },
                };
                try cap.writer.writeAll("'");
            } else {
                for (arg) |c| {
                    const needs_escape = switch (c) {
                        ' ', '|', '&', ';', '<', '>', '(', ')', '$', '`', '"', '\'', '\\', '*', '?', '[', ']', '{', '}', '~', '#', '!' => true,
                        else => false,
                    };
                    if (needs_escape) try cap.writer.writeByte('\\');
                    try cap.writer.writeByte(c);
                }
            }
            owned_output = try shell.allocator.dupe(u8, cap.written());
            output = owned_output.?;
        },
        else => {
            invalid.* = true;
            return true;
        },
    }

    // apply width padding
    const width = spec.width orelse 0;
    if (output.len >= width) {
        try writer.writeAll(output);
    } else {
        const pad_len = width - output.len;
        const pad_char: u8 = if (spec.zero_pad and !spec.left_align) '0' else ' ';
        if (spec.left_align) {
            try writer.writeAll(output);
            for (0..pad_len) |_| try writer.writeByte(pad_char);
        } else {
            for (0..pad_len) |_| try writer.writeByte(pad_char);
            try writer.writeAll(output);
        }
    }
    return false;
}

// Re-export the single escape decoder from lexer.zig so $'...', echo, and
// printf share one owner and cannot drift apart.
pub const EscapeMode = lexer.EscapeMode;
pub const EscapeResult = lexer.EscapeResult;
pub const parseEscape = lexer.parseEscape;

// One owner for delimiter-terminated reads from an fd — backs both `read` and
// `mapfile`. It over-reads a block and serves lines out of it (bash's strategy:
// ~1 read/line instead of ~1 poll+read per byte), growing the caller's buffer so
// there is no line-length limit, and reconciling the fd offset on pushback().
//
// SAFETY: over-reading past a delimiter is only sound on a fd we can
// rewind. init() probes with lseek; a non-seekable fd (pipe/tty/socket) drops to
// byte-at-a-time so it never reads past what it returns — the over-read branch
// is unreachable unless rewind is proven. INVARIANT: after pushback() the kernel
// fd offset sits exactly past the last byte returned, so a following reader (even
// a process sharing the OFD) sees the exact remainder. Buffered bytes never
// outlive a pushback().
const LineReader = struct {
    const SEEK_CUR: u32 = 1;

    fd: compat.posix.fd_t,
    buf: [4096]u8 = undefined,
    start: usize = 0, // unconsumed region is buf[start..end]
    end: usize = 0,
    overread: bool, // block-read (seekable) vs byte-at-a-time (non-seekable)

    fn init(fd: compat.posix.fd_t) LineReader {
        // Seekable ⇒ we can lseek unconsumed bytes back, so over-reading is safe.
        var overread = true;
        _ = compat.posix.lseek(fd, 0, SEEK_CUR) catch {
            overread = false;
        };
        return .{ .fd = fd, .overread = overread };
    }

    // Refill buf when empty; returns bytes now available (0 = EOF). Reads a full
    // block when we can rewind, a single byte when we cannot.
    fn fill(self: *LineReader) !usize {
        if (self.start < self.end) return self.end - self.start;
        self.start = 0;
        self.end = 0;
        const cap: usize = if (self.overread) self.buf.len else 1;
        self.end = compat.posix.read(self.fd, self.buf[0..cap]) catch return error.ReadFailed;
        return self.end;
    }

    // Append bytes up to and including the next `delim` into `out` (grows as
    // needed). Returns true if a delimiter was consumed, false at EOF first.
    fn nextLine(self: *LineReader, alloc: std.mem.Allocator, out: *std.ArrayList(u8), delim: u8) !bool {
        while (true) {
            if (try self.fill() == 0) return false; // EOF
            const region = self.buf[self.start..self.end];
            if (std.mem.indexOfScalar(u8, region, delim)) |i| {
                try out.appendSlice(alloc, region[0 .. i + 1]); // include the delim
                self.start += i + 1;
                return true;
            }
            try out.appendSlice(alloc, region);
            self.start = self.end; // whole buffer consumed; read more
        }
    }

    // Reconcile the fd: push buffered-but-unconsumed bytes back so the offset
    // sits exactly past the last byte returned. No-op in byte mode (nothing is
    // ever over-read) and at EOF (buffer drained).
    fn pushback(self: *LineReader) void {
        const leftover = self.end - self.start;
        if (leftover == 0 or !self.overread) return;
        _ = compat.posix.lseek(self.fd, -@as(i64, @intCast(leftover)), SEEK_CUR) catch {};
        self.start = self.end;
    }
};

const ReadByteError = error{ Timeout, ReadFailed };

fn readOneByte(fd: compat.posix.fd_t, timeout_ms: i32, _: u8, out: *[1]u8) ReadByteError!usize {
    // poll() is only needed to honour -t; without a timeout it is pure syscall
    // overhead, so gate it.
    if (timeout_ms != -1) {
        var fds = [_]compat.posix.pollfd{.{
            .fd = fd,
            .events = compat.posix.POLL.IN,
            .revents = 0,
        }};
        const poll_result = compat.posix.poll(&fds, timeout_ms) catch return error.ReadFailed;
        if (poll_result == 0) return error.Timeout;
    }
    return compat.posix.read(fd, out) catch return error.ReadFailed;
}

const Utf8CharRead = struct {
    len: usize,
    hit_delim: bool,
};

/// Read one UTF-8 character (or invalid byte sequence) for `read -n`/`-N`.
/// When `keep_delim` is true (`-N`), '\n' is a character like any other;
/// otherwise (`-n`) it ends the read without being consumed.
fn readUtf8Char(fd: compat.posix.fd_t, timeout_ms: i32, delim: u8, keep_delim: bool, out: *[4]u8) ReadByteError!?Utf8CharRead {
    var b: [1]u8 = undefined;
    const n = try readOneByte(fd, timeout_ms, delim, &b);
    if (n == 0) return null;
    if (b[0] == delim) {
        if (keep_delim) {
            // -N preserves the actual delimiter byte, never synthesizes '\n' (#230).
            out[0] = b[0];
            return .{ .len = 1, .hit_delim = false };
        }
        return .{ .len = 0, .hit_delim = true };
    }
    out[0] = b[0];
    if (b[0] < 0x80) return .{ .len = 1, .hit_delim = false };
    // Reject illegal UTF-8 lead bytes (continuation bytes, C0/C1 overlong
    // leads, and F5..FF) immediately without reading a second byte so
    // `read -n 1` matches bash and never over-consumes `\xc0\x80`.
    if (b[0] < 0xC2 or b[0] > 0xF4) return .{ .len = 1, .hit_delim = false };
    const expected = std.unicode.utf8ByteSequenceLength(b[0]) catch return .{ .len = 1, .hit_delim = false };
    var len: usize = 1;
    while (len < expected) {
        const n2 = try readOneByte(fd, timeout_ms, delim, &b);
        if (n2 == 0) return .{ .len = len, .hit_delim = false };
        if (b[0] == delim) {
            if (keep_delim) return .{ .len = len, .hit_delim = false };
            return .{ .len = len, .hit_delim = true };
        }
        out[len] = b[0];
        len += 1;
        if ((b[0] & 0xC0) != 0x80) return .{ .len = len, .hit_delim = false };
    }
    return .{ .len = len, .hit_delim = false };
}

// Escape one byte of a non-raw `read` value so IFS splitting cannot break at
// an escaped character (e.g. `read x y` with `a\ b c` -> `a b`, `c`). Uses the
// lexer's LIT_CTRL encoding for both escaped bytes and any literal LIT_CTRL.
fn appendReadByte(alloc: std.mem.Allocator, buf: *std.ArrayList(u8), c: u8, escaped: bool) !void {
    if (escaped or c == Shell.LIT_CTRL) {
        try buf.append(alloc, Shell.LIT_CTRL);
        try buf.append(alloc, c +% 0x40);
    } else {
        try buf.append(alloc, c);
    }
}

fn appendReadSlice(alloc: std.mem.Allocator, buf: *std.ArrayList(u8), s: []const u8, escaped: bool) !void {
    for (s) |c| try appendReadByte(alloc, buf, c, escaped);
}

/// Decode the protected byte stream produced by appendReadByte.
fn decodeReadBytes(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == Shell.LIT_CTRL and i + 1 < s.len) {
            try out.append(alloc, s[i + 1] -% 0x40);
            i += 2;
        } else {
            try out.append(alloc, s[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(alloc);
}

fn decodedField(alloc: std.mem.Allocator, s: []const u8, encoded: bool) ![]u8 {
    return if (encoded) decodeReadBytes(alloc, s) else alloc.dupe(u8, s);
}

fn read(shell: *Shell, args: []const []const u8) !u8 {
    // parse options (clustered short flags supported, bash-style; #175)
    var prompt: ?[]const u8 = null;
    var timeout_ms: i32 = -1;
    var nchars: ?usize = null;
    var exact_chars: ?usize = null; // -N: read exactly N UTF-8 chars, keeping delimiters
    var delim: u8 = '\n';
    var array_var: ?[]const u8 = null; // -a NAME
    var silent = false;
    var raw = false;
    var varnames_start: usize = 1;
    var stdin_fd: compat.posix.fd_t = compat.posix.STDIN_FILENO;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (arg.len == 0 or arg[0] != '-' or std.mem.eql(u8, arg, "-")) break;
        if (std.mem.eql(u8, arg, "--")) {
            varnames_start = i + 1;
            break;
        }
        var ci: usize = 1;
        while (ci < arg.len) {
            const flag = arg[ci];
            const attached: ?[]const u8 = if (ci + 1 < arg.len) arg[ci + 1 ..] else null;
            const need_value = std.mem.indexOfScalar(u8, "ptnNadui", flag) != null;
            var val: ?[]const u8 = null;
            if (need_value) {
                if (attached) |a| {
                    val = a;
                } else {
                    i += 1;
                    if (i >= args.len) {
                        try shell.diagnostics().print("read: -{c} requires an argument\n", .{flag});
                        return 1;
                    }
                    val = args[i];
                }
                ci = arg.len;
            } else {
                ci += 1;
            }
            switch (flag) {
                'p' => prompt = val,
                't' => {
                    const secs = std.fmt.parseFloat(f64, val.?) catch {
                        try shell.diagnostics().writeAll("read: invalid timeout\n");
                        return 1;
                    };
                    if (!std.math.isFinite(secs) or secs < 0) {
                        try shell.diagnostics().writeAll("read: invalid timeout specification\n");
                        return 1;
                    }
                    // Clamp in float space before the integer cast: inf/NaN or
                    // huge finite values overflow @intFromFloat (#210).
                    if (secs == 0) timeout_ms = 0 else timeout_ms = @intFromFloat(@min(secs * 1000, @as(f64, std.math.maxInt(i32))));
                },
                'n' => nchars = std.fmt.parseInt(usize, val.?, 10) catch {
                    try shell.diagnostics().writeAll("read: invalid count\n");
                    return 1;
                },
                'N' => exact_chars = std.fmt.parseInt(usize, val.?, 10) catch {
                    try shell.diagnostics().writeAll("read: invalid count\n");
                    return 1;
                },
                'd' => delim = if (val.?.len == 0) 0 else val.?[0],
                'a' => array_var = val,
                'u' => {
                    stdin_fd = std.fmt.parseInt(compat.posix.fd_t, val.?, 10) catch {
                        try shell.diagnostics().print("read: {s}: invalid file descriptor\n", .{val.?});
                        return 1;
                    };
                    if (stdin_fd < 0) {
                        try shell.diagnostics().print("read: {s}: invalid file descriptor\n", .{val.?});
                        return 1;
                    }
                },
                's' => silent = true,
                'r' => raw = true,
                'i' => {}, // initial text for readline (no readline editing in pzish)
                else => {
                    try shell.diagnostics().print("read: -{c}: invalid option\n", .{flag});
                    return 1;
                },
            }
        }
        varnames_start = i + 1;
    }

    // Validate variable names before reading (bash: `read 123` -> status 1).
    if (array_var) |name| {
        if (!isValidName(name)) {
            try shell.diagnostics().print("read: `{s}': not a valid identifier\n", .{name});
            return 1;
        }
    }
    if (varnames_start < args.len) {
        for (args[varnames_start..]) |name| {
            if (!isValidName(name)) {
                try shell.diagnostics().print("read: `{s}': not a valid identifier\n", .{name});
                return 1;
            }
        }
    }

    // Bash prints `read -p` to stderr when stdin is not a terminal, so the
    // prompt never pollutes captured stdout (#175).
    if (prompt) |p| {
        if (compat.posix.isatty(stdin_fd)) {
            try shell.stdout().writeAll(p);
            shell.stdout().flush() catch {};
        } else {
            try shell.diagnostics().writeAll(p);
            shell.diagnostics().flush() catch {};
        }
    }

    // Cook the terminal for the duration of the read.
    //
    // The interactive line editor leaves the terminal in raw mode: no canonical
    // line discipline, ECHO off, ICRNL off. A `read` running in that state has
    // no echo (you can't see what you type) and, worse, receives Enter as CR
    // rather than LF — so this loop, which ends the line on '\n', waits forever.
    // That is the "overwrite? [y/N] — stuck, can't press y and Enter" bug: the
    // prompt is a shell function's `printf` + `read`, not the program's own.
    // bash's read relies on the terminal being cooked; do the same. For -n
    // (fixed char count) stay non-canonical so it returns without Enter, but
    // still echo and translate CR->LF. Restore the prior mode on every exit.
    var orig_termios: ?compat.posix.termios = null;
    if (compat.posix.isatty(stdin_fd)) {
        orig_termios = compat.posix.tcgetattr(stdin_fd) catch null;
        if (orig_termios) |ot| {
            var nt = ot;
            nt.lflag.ICANON = (nchars == null and exact_chars == null); // line mode unless -n/-N
            nt.lflag.ECHO = !silent;
            nt.lflag.ISIG = true; // Ctrl+C can abort the read
            nt.iflag.ICRNL = true; // Enter (CR) arrives as LF
            nt.cc[compat.posix.VMIN] = 1;
            nt.cc[compat.posix.VTIME] = 0;
            compat.posix.tcsetattr(stdin_fd, .NOW, nt) catch {};
        }
    }
    defer {
        if (orig_termios) |ot| {
            compat.posix.tcsetattr(stdin_fd, .NOW, ot) catch {};
            // echo was suppressed for -s: move to a fresh line as the user's
            // Enter was not shown.
            if (silent) _ = compat.posix.write(compat.posix.STDOUT_FILENO, "\n") catch {};
        }
    }

    // track EOF so we can report failure (like bash: read returns non-zero at
    // end of input). without this, `while read x` never terminates on a pipe.
    var hit_eof = false;
    var n_eof = false; // -N reached EOF before reading the requested count
    var encoded = false; // value contains LIT_CTRL escape markers

    // Growable buffer holding the bytes read this call across all modes.
    var value: []const u8 = &.{};
    var line_buf: std.ArrayList(u8) = .empty;
    defer line_buf.deinit(shell.allocator);

    // Fast path for the hot case — a plain raw whole-line read. LineReader
    // block-reads on a seekable fd and byte-reads on a pipe/tty, growing the
    // buffer so there is no line-length limit; pushback() leaves the fd exactly
    // past the line. -n (char count), -t (timeout), and non-raw (backslash
    // processing) change the stop condition, so they keep the byte path below.
    var used_fast = false;
    if (raw and nchars == null and exact_chars == null and timeout_ms == -1) {
        var lr = LineReader.init(stdin_fd);
        const had_delim = lr.nextLine(shell.allocator, &line_buf, delim) catch return 1;
        lr.pushback();
        var v = line_buf.items;
        if (had_delim and v.len > 0 and v[v.len - 1] == delim) v = v[0 .. v.len - 1];
        value = v;
        hit_eof = !had_delim; // EOF before a delimiter ⇒ read reports failure
        used_fast = true;
    }

    if (!used_fast) {
        if (exact_chars) |limit| {
            // -N reads exactly `limit` UTF-8 characters, preserving delimiters.
            var chars_read: usize = 0;
            while (chars_read < limit) {
                var ch: [4]u8 = undefined;
                const r = (readUtf8Char(stdin_fd, timeout_ms, delim, true, &ch) catch return 1) orelse {
                    hit_eof = true;
                    n_eof = true;
                    break;
                };
                try line_buf.appendSlice(shell.allocator, ch[0..r.len]);
                chars_read += 1;
            }
            // -N early EOF still assigns what was read before returning 1 (#230).
        } else if (nchars) |limit| {
            var chars_read: usize = 0;
            while (chars_read < limit) {
                var ch: [4]u8 = undefined;
                const r = (readUtf8Char(stdin_fd, timeout_ms, delim, false, &ch) catch return 1) orelse {
                    hit_eof = true;
                    break;
                };
                if (r.len == 0 and r.hit_delim) break;
                if (!raw and r.len == 1 and ch[0] == '\\') {
                    const r2 = (readUtf8Char(stdin_fd, timeout_ms, delim, false, &ch) catch return 1) orelse {
                        hit_eof = true;
                        break;
                    };
                    // backslash-newline continues the line without counting a char
                    if (r2.len == 0 and r2.hit_delim) continue;
                    encoded = true;
                    try appendReadSlice(shell.allocator, &line_buf, ch[0..r2.len], true);
                    chars_read += 1;
                    if (r2.hit_delim) break;
                    continue;
                }
                if (!raw) {
                    encoded = true;
                    try appendReadSlice(shell.allocator, &line_buf, ch[0..r.len], false);
                } else try line_buf.appendSlice(shell.allocator, ch[0..r.len]);
                chars_read += 1;
                if (r.hit_delim) break;
            }
        } else {
            // Non-`-n` byte-at-a-time path keeps '\n' and '\\' handling exact
            // without letting invalid UTF-8 lead bytes consume a backslash.
            while (true) {
                var c: [1]u8 = undefined;
                const n = readOneByte(stdin_fd, timeout_ms, delim, &c) catch return 1;
                if (n == 0) {
                    hit_eof = true;
                    break;
                }
                if (c[0] == delim) {
                    if (delim == 0) {
                        // NUL delimiter is stripped, not appended (#175).
                    }
                    break;
                }
                if (!raw and c[0] == '\\') {
                    const n2 = readOneByte(stdin_fd, timeout_ms, delim, &c) catch return 1;
                    if (n2 == 0) {
                        hit_eof = true;
                        break;
                    }
                    if (c[0] == '\n') continue;
                    encoded = true;
                    try appendReadByte(shell.allocator, &line_buf, c[0], true);
                    continue;
                }
                if (!raw) {
                    encoded = true;
                    try appendReadByte(shell.allocator, &line_buf, c[0], false);
                } else try line_buf.append(shell.allocator, c[0]);
            }
        }
        value = line_buf.items;
    }

    // assign to variable(s)
    // Own IFS: assigning to a variable named IFS below frees the old value,
    // which this slice would otherwise keep reading during field splitting.
    const ifs = try shell.allocator.dupe(u8, shell.variables.get("IFS") orelse " \t\n");
    defer shell.allocator.free(ifs);

    if (array_var) |name| {
        var fields: std.ArrayListUnmanaged([]const u8) = .empty;
        defer {
            for (fields.items) |f| shell.allocator.free(f);
            fields.deinit(shell.allocator);
        }
        var it = glob.IfsSplitter.init(value, ifs);
        while (it.next()) |field| {
            const decoded = try decodedField(shell.allocator, field, encoded);
            fields.append(shell.allocator, decoded) catch |err| {
                shell.allocator.free(decoded);
                return err;
            };
        }
        try shell.setArray(name, fields.items);
        return if ((hit_eof and exact_chars == null) or n_eof) 1 else 0;
    }

    if (varnames_start >= args.len) {
        // no variable specified, use REPLY
        const f = try decodedField(shell.allocator, value, encoded);
        defer shell.allocator.free(f);
        try setVar(shell, "REPLY", f);
    } else {
        const varnames = args[varnames_start..];
        if (varnames.len == 1) {
            // single variable gets the whole line with leading/trailing IFS
            // whitespace stripped (bash behaviour)
            const f = try decodedField(shell.allocator, if (exact_chars != null) value else stripIfsWs(value, ifs), encoded);
            defer shell.allocator.free(f);
            try setVar(shell, varnames[0], f);
        } else if (ifs.len == 0) {
            // Empty IFS disables splitting: first var gets the whole line.
            const f = try decodedField(shell.allocator, value, encoded);
            defer shell.allocator.free(f);
            try setVar(shell, varnames[0], f);
            for (varnames[1..]) |name| try setVar(shell, name, "");
        } else {
            // Multiple variables: split on POSIX/UTF-8 IFS; the last variable
            // gets the remaining text (stripping trailing IFS whitespace, and
            // a single trailing non-whitespace delimiter only when no other IFS
            // char remains in it — matching bash `a:b:` vs `a:b:c:`).
            var rest = trimLeadingIfsWs(value, ifs);
            for (varnames, 0..) |name, vi| {
                const is_last = vi == varnames.len - 1;
                if (is_last) {
                    var tail = trimTrailingIfsWs(rest, ifs);
                    if (tail.len > 0) {
                        const last_start = glob.prevUtf8Boundary(tail, tail.len);
                        const last_ch = glob.decodeUtf8At(tail, last_start);
                        if (glob.isIfsChar(ifs, last_ch) and !glob.isIfsWhitespace(ifs, last_ch)) {
                            const before = trimTrailingIfsWs(tail[0..last_start], ifs);
                            var has_ifs = false;
                            var j: usize = 0;
                            while (j < before.len) {
                                const ch = glob.decodeUtf8At(before, j);
                                if (glob.isIfsChar(ifs, ch)) {
                                    has_ifs = true;
                                    break;
                                }
                                j += ch.len;
                            }
                            if (!has_ifs) tail = before;
                        }
                    }
                    const f = try decodedField(shell.allocator, tail, encoded);
                    defer shell.allocator.free(f);
                    try setVar(shell, name, f);
                    break;
                }
                var end: usize = 0;
                while (end < rest.len) {
                    const ch = glob.decodeUtf8At(rest, end);
                    if (glob.isIfsChar(ifs, ch)) break;
                    end += ch.len;
                }
                const f = try decodedField(shell.allocator, rest[0..end], encoded);
                defer shell.allocator.free(f);
                try setVar(shell, name, f);
                rest = trimLeadingIfsWs(rest[end..], ifs);
                if (rest.len > 0) {
                    const ch = glob.decodeUtf8At(rest, 0);
                    if (glob.isIfsChar(ifs, ch) and !glob.isIfsWhitespace(ifs, ch)) {
                        rest = trimLeadingIfsWs(rest[ch.len..], ifs);
                    }
                }
            }
        }
    }

    // bash/POSIX: read returns non-zero when EOF is reached before a line
    // delimiter. hit_eof is set only in that case (a newline-terminated line
    // breaks/returns before EOF is seen), so a partial final line without a
    // trailing newline still reports failure — its data is assigned, but a
    // `while read` loop correctly skips the body for it, matching bash.
    return if ((hit_eof and exact_chars == null) or n_eof) 1 else 0;
}

// mapfile / readarray — read lines of stdin into an array variable.
// Supports: -t (strip trailing newline), -n count, -s skip, -O origin,
// -d delim (line delimiter). Default array name is MAPFILE.
fn mapfile(shell: *Shell, args: []const []const u8) !u8 {
    var strip = false; // -t
    var max_count: usize = 0; // -n (0 = all)
    var skip: usize = 0; // -s
    var origin: ?usize = null; // -O (null = clear + start at 0)
    var delim: u8 = '\n'; // -d
    var name: []const u8 = "MAPFILE";

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (arg.len == 0 or arg[0] != '-' or std.mem.eql(u8, arg, "-")) break;
        if (std.mem.eql(u8, arg, "--")) {
            i += 1;
            break;
        }
        if (std.mem.eql(u8, arg, "-t")) {
            strip = true;
        } else if (std.mem.eql(u8, arg, "-n") or std.mem.eql(u8, arg, "-c")) {
            i += 1;
            if (i >= args.len) return 1;
            max_count = std.fmt.parseInt(usize, args[i], 10) catch return 1;
        } else if (std.mem.eql(u8, arg, "-s")) {
            i += 1;
            if (i >= args.len) return 1;
            skip = std.fmt.parseInt(usize, args[i], 10) catch return 1;
        } else if (std.mem.eql(u8, arg, "-O")) {
            i += 1;
            if (i >= args.len) return 1;
            origin = std.fmt.parseInt(usize, args[i], 10) catch return 1;
        } else if (std.mem.eql(u8, arg, "-d")) {
            i += 1;
            if (i >= args.len) return 1;
            delim = if (args[i].len > 0) args[i][0] else 0;
        } else if (std.mem.startsWith(u8, arg, "-") and (std.mem.indexOfScalar(u8, "utnc", arg[1]) != null)) {
            // ignore unsupported flags that take no arg (e.g. -u fd handled loosely)
        } else {
            break;
        }
    }

    if (i < args.len) name = args[i];

    // Collect lines (each retains its trailing delimiter, like bash).
    var lines: std.ArrayList([]const u8) = .empty;
    defer {
        for (lines.items) |l| shell.allocator.free(l);
        lines.deinit(shell.allocator);
    }

    const stdin_fd = compat.posix.STDIN_FILENO;
    var lr = LineReader.init(stdin_fd);
    var cur: std.ArrayList(u8) = .empty; // one buffer, recycled per line
    defer cur.deinit(shell.allocator);

    var skipped: usize = 0;
    var kept: usize = 0;
    while (true) {
        if (max_count != 0 and kept >= max_count) break;
        cur.clearRetainingCapacity();
        // nextLine appends up to and including `delim` (or to EOF); had_delim is
        // false only when EOF was reached first.
        const had_delim = lr.nextLine(shell.allocator, &cur, delim) catch break;
        if (!had_delim and cur.items.len == 0) break; // clean EOF

        if (skipped < skip) {
            skipped += 1;
        } else {
            var line = cur.items;
            if (strip and line.len > 0 and line[line.len - 1] == delim) {
                line = line[0 .. line.len - 1];
            }
            const line_copy = try shell.allocator.dupe(u8, line);
            lines.append(shell.allocator, line_copy) catch |err| {
                shell.allocator.free(line_copy);
                return err;
            };
            kept += 1;
        }
        if (!had_delim) break; // trailing partial line (no delimiter at EOF)
    }
    // Reconcile the fd when we stopped early (-n) on a seekable fd, so a later
    // reader sees the lines we did not consume — parity with bash's mapfile.
    lr.pushback();

    if (origin) |o| {
        // -O: assign starting at index origin, keeping existing elements.
        for (lines.items, 0..) |line, idx| {
            try shell.setArrayElement(name, o +| idx, line);
        }
    } else {
        try shell.setArray(name, lines.items);
    }
    return 0;
}

fn trimLeadingIfsWs(s: []const u8, ifs: []const u8) []const u8 {
    var start: usize = 0;
    while (start < s.len) {
        const ch = glob.decodeUtf8At(s, start);
        if (!glob.isIfsWhitespace(ifs, ch)) break;
        start += ch.len;
    }
    return s[start..];
}

fn trimTrailingIfsWs(s: []const u8, ifs: []const u8) []const u8 {
    var end = s.len;
    while (end > 0) {
        const prev = glob.prevUtf8Boundary(s, end);
        const ch = glob.decodeUtf8At(s, prev);
        if (!glob.isIfsWhitespace(ifs, ch)) break;
        end = prev;
    }
    return s[0..end];
}

fn stripIfsWs(s: []const u8, ifs: []const u8) []const u8 {
    return trimTrailingIfsWs(trimLeadingIfsWs(s, ifs), ifs);
}

// ============ test builtin ============

fn testCmd(shell: *Shell, args: []const []const u8) !u8 {
    if (args.len == 0) return 1;

    var test_args = args[1..];

    // handle [ ... ] syntax - require and remove trailing ] (#177)
    if (args[0].len == 1 and args[0][0] == '[') {
        if (test_args.len == 0 or !std.mem.eql(u8, test_args[test_args.len - 1], "]")) {
            try shell.diagnostics().writeAll("[: missing ]\n");
            return 2;
        }
        test_args = test_args[0 .. test_args.len - 1];
    }

    if (test_args.len == 0) return 1;

    // Delegate to the one `test` evaluator (handles !, -a/-o, -nt/-ot/-ef).
    // Imported here rather than at module scope: eval imports builtins, so the
    // cycle is broken at the call site.
    const eval_mod = @import("eval.zig");
    const res = eval_mod.evaluateTestExpr(shell, test_args) catch |err| switch (err) {
        error.TestSyntax => return 2,
    };
    return if (res) 0 else 1;
}

// ============ variable builtins ============

fn exportVar(shell: *Shell, args: []const []const u8) !u8 {
    for (args[1..]) |arg| {
        // Accept a leading `-p`/`--` gracefully (ignore); real work is names.
        if (std.mem.eql(u8, arg, "-p") or std.mem.eql(u8, arg, "--")) continue;
        if (std.mem.indexOfScalar(u8, arg, '=')) |eq_pos| {
            const name = arg[0..eq_pos];
            if (!isValidName(name)) {
                try shell.diagnostics().print("export: `{s}': not a valid identifier\n", .{name});
                return 1;
            }
            try setVar(shell, name, arg[eq_pos + 1 ..]);
            try shell.markExported(name);
        } else {
            // `export NAME` marks an existing (or future) variable exported
            // without assigning — bash accepts this; it is not an error.
            if (!isValidName(arg)) {
                try shell.diagnostics().print("export: `{s}': not a valid identifier\n", .{arg});
                return 1;
            }
            try shell.markExported(arg);
        }
    }
    return 0;
}

fn isValidName(name: []const u8) bool {
    if (name.len == 0) return false;
    if (!(std.ascii.isAlphabetic(name[0]) or name[0] == '_')) return false;
    for (name[1..]) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    }
    return true;
}

fn unset(shell: *Shell, args: []const []const u8) !u8 {
    const arith = @import("arith.zig");
    var start: usize = 1;
    var functions_only = false;
    while (start < args.len) {
        if (std.mem.eql(u8, args[start], "--")) {
            start += 1;
            break;
        }
        if (std.mem.eql(u8, args[start], "-f")) {
            functions_only = true;
            start += 1;
            continue;
        }
        break;
    }
    for (args[start..]) |arg| {
        if (functions_only) {
            if (shell.functions.fetchRemove(arg)) |kv| {
                kv.value.destroy(shell.allocator);
                shell.allocator.free(kv.key);
            }
            continue;
        }
        const base_name = if (std.mem.indexOfScalar(u8, arg, '[')) |lb| arg[0..lb] else arg;
        if (!isValidName(base_name)) {
            try shell.diagnostics().print("pzish: unset: `{s}': not a valid identifier\n", .{base_name});
            return 1;
        }
        if (shell.isReadonly(base_name)) {
            try shell.diagnostics().print("pzish: {s}: readonly variable\n", .{base_name});
            return 1;
        }
        if (std.mem.indexOfScalar(u8, arg, '[')) |lb| {
            if (!std.mem.endsWith(u8, arg, "]")) {
                try shell.diagnostics().print("pzish: unset: `{s}': bad array subscript\n", .{arg});
                return 1;
            }
            const name = arg[0..lb];
            const sub = std.mem.trim(u8, arg[lb + 1 .. arg.len - 1], " \t");
            const idx = arith.evaluateArithSource(shell, sub) catch {
                try shell.diagnostics().print("pzish: unset: `{s}': bad array subscript\n", .{arg});
                return 1;
            };
            const pos = shell.resolveArraySubscript(name, idx) orelse {
                try shell.diagnostics().print("pzish: unset: `{s}': bad array subscript\n", .{arg});
                return 1;
            };
            shell.unsetArrayElement(name, pos);
            continue;
        }
        if (shell.variables.fetchRemove(arg)) |kv| {
            shell.allocator.free(kv.key);
            shell.allocator.free(kv.value);
        }
        if (shell.arrays.fetchRemove(arg)) |kv| {
            shell.allocator.free(kv.key);
            var arr = kv.value;
            arr.deinit();
        }
        // Drop the export mark too, so a later same-name assignment stays local,
        // and remember the unset so inherited environ cannot resurrect it (#173).
        if (shell.exported.fetchRemove(arg)) |kv| shell.allocator.free(kv.key);
        if (shell.var_attrs.fetchRemove(arg)) |kv| shell.allocator.free(kv.key);
        try shell.markUnset(arg);
    }
    return 0;
}

fn local(shell: *Shell, args: []const []const u8) !u8 {
    const eval_mod = @import("eval.zig");
    // declare -p [name...] prints variable declarations.
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "-p")) {
            var p_idx: usize = 1;
            while (p_idx < args.len and !std.mem.eql(u8, args[p_idx], "-p")) : (p_idx += 1) {}
            const filters = args[p_idx + 1 ..];
            var it = shell.variables.iterator();
            while (it.next()) |entry| {
                const k = entry.key_ptr.*;
                if (k.len == 0 or !(std.ascii.isAlphabetic(k[0]) or k[0] == '_')) continue;
                if (filters.len > 0) {
                    var wanted = false;
                    for (filters) |f| {
                        if (std.mem.eql(u8, f, k)) wanted = true;
                    }
                    if (!wanted) continue;
                }
                const exported = shell.isExported(k);
                try shell.stdout().print("declare -{s} {s}=\"{s}\"\n", .{
                    if (exported) "x" else "-",
                    k,
                    entry.value_ptr.*,
                });
            }
            return 0;
        }
    }
    var attrs = Shell.VarAttrs{};
    var export_attr = false;
    var readonly_attr = false;
    var array_attr = false;
    var global_attr = false;
    var idx: usize = 1;
    while (idx < args.len) : (idx += 1) {
        const arg = args[idx];
        if (arg.len > 1 and arg[0] == '-') {
            for (arg[1..]) |flag| {
                switch (flag) {
                    'a' => array_attr = true,
                    'i' => attrs.integer = true,
                    'l' => {
                        attrs.lower = true;
                        attrs.upper = false;
                    },
                    'u' => {
                        attrs.upper = true;
                        attrs.lower = false;
                    },
                    'x' => export_attr = true,
                    'r' => readonly_attr = true,
                    'g' => global_attr = true,
                    'n' => {
                        try shell.diagnostics().writeAll("pzish: declare: namerefs (-n) are not supported\n");
                        return 1;
                    },
                    else => {},
                }
            }
            continue;
        }
        break;
    }

    for (args[idx..]) |arg| {
        const eq_pos = std.mem.indexOfScalar(u8, arg, '=');
        const name = if (eq_pos) |pos| arg[0..pos] else arg;
        if (!isValidName(name)) {
            try shell.diagnostics().print("pzish: declare: `{s}': not a valid identifier\n", .{name});
            return 1;
        }
        // Register the variable as local to the current function call so its
        // prior (global) value is restored on return. Outside a function this
        // returns false and `local` degrades to a plain assignment.
        // `declare -g` bypasses function-local scoping (#232).
        if (!global_attr) _ = try eval_mod.declareLocal(shell, name);
        if (array_attr) {
            try shell.setVarAttrs(name, attrs);
            if (eq_pos) |pos| {
                _ = try eval_mod.assignArrayValue(shell, name, arg[pos + 1 ..], false);
            } else {
                try shell.setArray(name, &.{});
            }
            if (export_attr) try shell.markExported(name);
            if (readonly_attr) _ = try shell.markReadonly(name);
            continue;
        }
        if (shell.isReadonly(name)) {
            try shell.diagnostics().print("pzish: {s}: readonly variable\n", .{name});
            return 1;
        }
        try shell.setVarAttrs(name, attrs);
        if (eq_pos) |pos| {
            const rhs = arg[pos + 1 ..];
            // `declare a=(...)` / `local a=(...)` create an array even without
            // `-a`, so they must take the same expansion path as `a=(...)`.
            if (rhs.len >= 2 and rhs[0] == '(' and rhs[rhs.len - 1] == ')') {
                _ = try eval_mod.assignArrayValue(shell, name, rhs, false);
            } else {
                try setVar(shell, name, rhs);
            }
        } else {
            // Bare `declare -i x` / `local -x x` only records attributes; it
            // does not re-evaluate or initialize an existing/unset value
            // (bash), and holding a map pointer across applyVarAttrs was a
            // use-after-free on rehash (#273).
        }
        if (export_attr) try shell.markExported(name);
        if (readonly_attr) _ = try shell.markReadonly(name);
    }
    return 0;
}

fn readonly(shell: *Shell, args: []const []const u8) !u8 {
    for (args[1..]) |arg| {
        if (arg.len > 1 and arg[0] == '-') continue; // -p/-a/-A/-i etc.
        const eq = std.mem.indexOfScalar(u8, arg, '=');
        const name = if (eq) |pos| arg[0..pos] else arg;
        if (!isValidName(name)) {
            try shell.diagnostics().print("pzish: readonly: `{s}': not a valid identifier\n", .{name});
            return 1;
        }
        if (eq) |pos| {
            try setVar(shell, name, arg[pos + 1 ..]);
        }
        _ = try shell.markReadonly(name);
    }
    return 0;
}

/// Single owner of `-o NAME` / `+o NAME` option state, shared by set and
/// `shopt -o` (#174).
fn setShellOption(shell: *Shell, name: []const u8, enable: bool) bool {
    if (std.mem.eql(u8, name, "errexit")) {
        shell.opt_errexit = enable;
    } else if (std.mem.eql(u8, name, "nounset")) {
        shell.opt_nounset = enable;
    } else if (std.mem.eql(u8, name, "xtrace")) {
        shell.opt_xtrace = enable;
    } else if (std.mem.eql(u8, name, "noglob")) {
        shell.opt_noglob = enable;
    } else if (std.mem.eql(u8, name, "pipefail")) {
        shell.opt_pipefail = enable;
    } else if (std.mem.eql(u8, name, "errtrace")) {
        shell.opt_errtrace = enable;
    } else if (std.mem.eql(u8, name, "noclobber")) {
        shell.opt_noclobber = enable;
        @import("eval.zig").setNoclobber(enable);
    } else {
        return false;
    }
    return true;
}

fn shellOptionOn(shell: *Shell, name: []const u8) ?bool {
    if (std.mem.eql(u8, name, "errexit")) return shell.opt_errexit;
    if (std.mem.eql(u8, name, "nounset")) return shell.opt_nounset;
    if (std.mem.eql(u8, name, "xtrace")) return shell.opt_xtrace;
    if (std.mem.eql(u8, name, "noglob")) return shell.opt_noglob;
    if (std.mem.eql(u8, name, "pipefail")) return shell.opt_pipefail;
    if (std.mem.eql(u8, name, "errtrace")) return shell.opt_errtrace;
    if (std.mem.eql(u8, name, "noclobber")) return shell.opt_noclobber;
    return null;
}

fn setPositionalsFrom(shell: *Shell, args: []const []const u8) !void {
    // Single positional owner in eval.zig clears stale ${100}+ left behind by
    // `set --` shrinking the argument list (#202, #255).
    try @import("eval.zig").installPositionals(shell, args);
}

fn set(shell: *Shell, args: []const []const u8) !u8 {
    // no args: show current options
    if (args.len < 2) {
        try shell.stdout().print("errexit\t{s}\n", .{if (shell.opt_errexit) "on" else "off"});
        try shell.stdout().print("nounset\t{s}\n", .{if (shell.opt_nounset) "on" else "off"});
        try shell.stdout().print("xtrace\t{s}\n", .{if (shell.opt_xtrace) "on" else "off"});
        try shell.stdout().print("noglob\t{s}\n", .{if (shell.opt_noglob) "on" else "off"});
        try shell.stdout().print("pipefail\t{s}\n", .{if (shell.opt_pipefail) "on" else "off"});
        try shell.stdout().print("errtrace\t{s}\n", .{if (shell.opt_errtrace) "on" else "off"});
        try shell.stdout().print("noclobber\t{s}\n", .{if (shell.opt_noclobber) "on" else "off"});
        return 0;
    }

    // process each argument
    var i: usize = 1;
    while (i < args.len) {
        const arg = args[i];
        i += 1;

        // `--` ends option processing; the rest are positional parameters (#174).
        if (std.mem.eql(u8, arg, "--")) {
            try setPositionalsFrom(shell, args[i..]);
            return 0;
        }

        // handle -o option_name / +o option_name
        if ((arg.len == 2 and arg[0] == '-' and arg[1] == 'o') or
            (arg.len == 2 and arg[0] == '+' and arg[1] == 'o'))
        {
            const enable = arg[0] == '-';
            if (i >= args.len) {
                return set(shell, &.{"set"}); // print the option table
            }
            const opt_name = args[i];
            i += 1;
            if (!setShellOption(shell, opt_name, enable)) {
                try shell.diagnostics().print("set: unknown option: {s}\n", .{opt_name});
                return 1;
            }
            continue;
        }

        // handle -euxo / +eux style options; `o` inside a cluster consumes
        // the following option name with the same enable/disable sign.
        if (arg.len >= 2 and (arg[0] == '-' or arg[0] == '+')) {
            const enable = arg[0] == '-';
            var ci: usize = 1;
            while (ci < arg.len) : (ci += 1) {
                const c = arg[ci];
                switch (c) {
                    'e' => shell.opt_errexit = enable,
                    'E' => shell.opt_errtrace = enable,
                    'u' => shell.opt_nounset = enable,
                    'x' => shell.opt_xtrace = enable,
                    'f' => shell.opt_noglob = enable,
                    'C' => {
                        shell.opt_noclobber = enable;
                        @import("eval.zig").setNoclobber(enable);
                    },
                    'o' => {
                        if (i >= args.len) {
                            try shell.diagnostics().print("set: option requires an argument -- 'o'\n", .{});
                            return 1;
                        }
                        const opt_name = args[i];
                        i += 1;
                        if (!setShellOption(shell, opt_name, enable)) {
                            try shell.diagnostics().print("set: unknown option: {s}\n", .{opt_name});
                            return 1;
                        }
                        break;
                    },
                    else => {
                        try shell.diagnostics().print("set: invalid option: -{c}\n", .{c});
                        return 1;
                    },
                }
            }
            continue;
        }

        // legacy style: set option [on|off]. `i` already points past `arg`,
        // so the value (if present) is args[i], not args[i+1] (#282).
        const has_value = i < args.len and
            (std.mem.eql(u8, args[i], "on") or std.mem.eql(u8, args[i], "off") or
                std.mem.eql(u8, args[i], "1") or std.mem.eql(u8, args[i], "0") or
                std.mem.eql(u8, args[i], "true") or std.mem.eql(u8, args[i], "false"));
        const value = if (has_value) args[i] else "on";
        const enabled = std.mem.eql(u8, value, "on") or std.mem.eql(u8, value, "1") or std.mem.eql(u8, value, "true");
        if (has_value) i += 1;

        if (std.mem.eql(u8, arg, "git_prompt")) {
            shell.show_git_info = enabled;
        } else if (std.mem.eql(u8, arg, "errexit")) {
            shell.opt_errexit = enabled;
        } else if (std.mem.eql(u8, arg, "nounset")) {
            shell.opt_nounset = enabled;
        } else if (std.mem.eql(u8, arg, "xtrace")) {
            shell.opt_xtrace = enabled;
        } else if (std.mem.eql(u8, arg, "noglob")) {
            shell.opt_noglob = enabled;
        } else if (std.mem.eql(u8, arg, "pipefail")) {
            shell.opt_pipefail = enabled;
        } else if (std.mem.eql(u8, arg, "errtrace")) {
            shell.opt_errtrace = enabled;
        } else if (std.mem.eql(u8, arg, "noclobber")) {
            shell.opt_noclobber = enabled;
            @import("eval.zig").setNoclobber(enabled);
        } else if (std.mem.eql(u8, arg, "autosuggestion") or std.mem.eql(u8, arg, "ghost")) {
            shell.ghost.enabled = enabled;
        } else {
            try shell.diagnostics().print("set: unknown option: {s}\n", .{arg});
            return 1;
        }
    }

    return 0;
}

fn shift(shell: *Shell, args: []const []const u8) !u8 {
    var start: usize = 1;
    if (start < args.len and std.mem.eql(u8, args[start], "--")) start += 1;
    const n: usize = if (start < args.len) std.fmt.parseInt(usize, args[start], 10) catch {
        try shell.diagnostics().print("shift: {s}: numeric argument required\n", .{args[start]});
        return 2;
    } else 1;

    const argc_str = shell.variables.get("#") orelse "0";
    const argc = std.fmt.parseInt(usize, argc_str, 10) catch 0;

    if (n > argc) {
        try shell.diagnostics().print("shift: {d}: shift count out of range\n", .{n});
        return 1;
    }

    // shift: $2 -> $1, $3 -> $2, etc
    var i: usize = 1;
    while (i <= argc - n) : (i += 1) {
        var src_buf: [24]u8 = undefined;
        var dst_buf: [24]u8 = undefined;
        const src_str = std.fmt.bufPrint(&src_buf, "{d}", .{i + n}) catch continue;
        const dst_str = std.fmt.bufPrint(&dst_buf, "{d}", .{i}) catch continue;

        if (shell.variables.get(src_str)) |value| {
            try setVar(shell, dst_str, value);
        }
    }

    // remove extra parameters
    i = argc - n + 1;
    while (i <= argc) : (i += 1) {
        var num_buf: [24]u8 = undefined;
        const num_str = std.fmt.bufPrint(&num_buf, "{d}", .{i}) catch continue;
        if (shell.variables.fetchRemove(num_str)) |old| {
            shell.allocator.free(old.key);
            shell.allocator.free(old.value);
        }
    }

    // update $#
    var count_buf: [24]u8 = undefined;
    const new_count = std.fmt.bufPrint(&count_buf, "{d}", .{argc - n}) catch "0";
    try setVar(shell, "#", new_count);

    return 0;
}

fn getopts(shell: *Shell, args: []const []const u8) !u8 {
    if (args.len < 3) {
        try shell.diagnostics().writeAll("getopts: usage: getopts optstring name\n");
        return 1;
    }

    const optstring = args[1];
    const varname = args[2];
    if (!isValidName(varname)) {
        try shell.diagnostics().print("getopts: `{s}': not a valid identifier\n", .{varname});
        return 1;
    }

    const optind_str = shell.variables.get("OPTIND") orelse "1";
    var optind = std.fmt.parseInt(usize, optind_str, 10) catch 1;
    if (optind == 0) optind = 1;

    // Bash allows explicit arguments after NAME; otherwise parse $1..$#.
    const explicit = args.len > 3;
    const argc: usize = if (explicit)
        args.len - 3
    else
        std.fmt.parseInt(usize, shell.variables.get("#") orelse "0", 10) catch 0;
    const getArg = struct {
        fn get(sh: *Shell, av: []const []const u8, expl: bool, n: usize) ?[]const u8 {
            if (expl) return av[3 + n - 1];
            var nb: [24]u8 = undefined;
            const ns = std.fmt.bufPrint(&nb, "{d}", .{n}) catch return null;
            return sh.variables.get(ns);
        }
    }.get;

    // Out-of-range OPTIND (including hostile huge values) ends option parsing
    // at argc+1 instead of overflowing a fixed formatting buffer (#282).
    if (optind > argc) {
        try setVar(shell, varname, "?");
        try setVar(shell, "OPTARG", "");
        try setOptind(shell, argc + 1);
        return 1;
    }

    // Own the argument: setVar(varname, ...) below can free the borrowed value
    // from shell.variables, and arg[2..] is still needed after it.
    const arg = try shell.allocator.dupe(u8, getArg(shell, args, explicit, optind) orelse {
        try setVar(shell, varname, "?");
        try setVar(shell, "OPTARG", "");
        try setOptind(shell, argc + 1);
        return 1;
    });
    defer shell.allocator.free(arg);

    if (std.mem.eql(u8, arg, "--")) {
        try setVar(shell, varname, "?");
        try setVar(shell, "OPTARG", "");
        try setOptind(shell, optind + 1);
        return 1;
    }
    if (arg.len < 2 or arg[0] != '-') return 1;

    const opt = arg[1];

    var valid = false;
    var needs_arg = false;
    for (optstring, 0..) |c, i| {
        if (c == opt) {
            valid = true;
            if (i + 1 < optstring.len and optstring[i + 1] == ':') {
                needs_arg = true;
            }
            break;
        }
    }

    if (!valid) {
        try setVar(shell, varname, "?");
        try setVar(shell, "OPTARG", "");
        optind += 1;
        try setOptind(shell, optind);
        return 0;
    }

    var opt_buf: [2]u8 = .{ opt, 0 };
    try setVar(shell, varname, opt_buf[0..1]);

    if (needs_arg) {
        if (arg.len > 2) {
            try setVar(shell, "OPTARG", arg[2..]);
            optind += 1;
        } else {
            optind += 1;
            const next_arg = getArg(shell, args, explicit, optind) orelse {
                try shell.diagnostics().print("getopts: option requires argument -- {c}\n", .{opt});
                return 1;
            };
            try setVar(shell, "OPTARG", next_arg);
            optind += 1;
        }
    } else {
        try setVar(shell, "OPTARG", "");
        optind += 1;
    }

    try setOptind(shell, optind);
    return 0;
}

// ============ alias builtins ============

fn alias(shell: *Shell, args: []const []const u8) !u8 {
    const start: usize = if (args.len > 1 and
        (std.mem.eql(u8, args[1], "-p") or std.mem.eql(u8, args[1], "--"))) 2 else 1;
    if (start >= args.len) {
        var iter = shell.aliases.iterator();
        while (iter.next()) |entry| {
            try shell.stdout().print("alias {s}='{s}'\n", .{ entry.key_ptr.*, entry.value_ptr.* });
        }
        return 0;
    }

    for (args[start..]) |arg| {
        if (std.mem.indexOfScalar(u8, arg, '=')) |eq_pos| {
            const name = arg[0..eq_pos];
            var value = arg[eq_pos + 1 ..];

            // remove quotes if present
            if (value.len >= 2) {
                if ((value[0] == '\'' and value[value.len - 1] == '\'') or
                    (value[0] == '"' and value[value.len - 1] == '"'))
                {
                    value = value[1 .. value.len - 1];
                }
            }

            const name_copy = try shell.allocator.dupe(u8, name);
            errdefer shell.allocator.free(name_copy);
            const value_copy = try shell.allocator.dupe(u8, value);
            errdefer shell.allocator.free(value_copy);

            if (try shell.aliases.fetchPut(name_copy, value_copy)) |old| {
                // fetchPut updates in place and keeps the existing key in the
                // map; free the unused duplicate and only the old value (#206).
                shell.allocator.free(name_copy);
                shell.allocator.free(old.value);
            }
            shell.recordAliasLine(name, shell.current_cmd_line);
        } else {
            if (shell.aliases.get(arg)) |value| {
                try shell.stdout().print("alias {s}='{s}'\n", .{ arg, value });
            } else {
                try shell.diagnostics().print("alias: {s}: not found\n", .{arg});
                return 1;
            }
        }
    }
    return 0;
}

fn unalias(shell: *Shell, args: []const []const u8) !u8 {
    var start: usize = 1;
    if (start < args.len and std.mem.eql(u8, args[start], "--")) start += 1;
    for (args[start..]) |arg| {
        if (shell.aliases.fetchRemove(arg)) |old| {
            shell.allocator.free(old.key);
            shell.allocator.free(old.value);
        }
        shell.removeAliasLine(arg);
    }
    return 0;
}

// ============ source/eval/exec ============

fn source(shell: *Shell, args: []const []const u8) !u8 {
    var start: usize = 1;
    if (start < args.len and std.mem.eql(u8, args[start], "--")) start += 1;
    if (start >= args.len) {
        try shell.diagnostics().print("{s}: filename argument required\n", .{args[0]});
        return 1;
    }
    return sourceFileWithArgs(shell, args[0], args[start], args[start + 1 ..]);
}

/// Load and evaluate a script file given as a literal path (never parsed from
/// a command string), so paths containing spaces or shell metacharacters are
/// safe. Used by `source` and by startup config loading.
pub fn sourceFile(shell: *Shell, filename: []const u8) !u8 {
    return sourceFileWithArgs(shell, "source", filename, &.{});
}

fn sourceFileWithArgs(shell: *Shell, builtin_name: []const u8, filename: []const u8, extra_args: []const []const u8) !u8 {
    const file = std.Io.Dir.cwd().openFile(compat.io(), filename, .{}) catch {
        try shell.diagnostics().print("{s}: {s}: No such file or directory\n", .{ builtin_name, filename });
        return 1;
    };
    defer file.close(compat.io());

    // Read from the already-open handle: reopening the path consumed a FIFO's
    // single writer and blocked forever, and raced if the path changed (#231).
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(shell.allocator);
    var chunk: [8192]u8 = undefined;
    while (true) {
        const n = file.readStreaming(compat.io(), &.{chunk[0..]}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => {
                try shell.diagnostics().print("{s}: {s}: Error reading file\n", .{ builtin_name, filename });
                return 1;
            },
        };
        if (n == 0) break;
        if (content.items.len + n > types.MAX_SCRIPT_LENGTH) {
            try shell.diagnostics().print("{s}: {s}: Error reading file\n", .{ builtin_name, filename });
            return 1;
        }
        try content.appendSlice(shell.allocator, chunk[0..n]);
    }

    const eval_mod = @import("eval.zig");

    // `source file a b c` runs the script with $1..$n set to a b c (and $#
    // updated), restoring the caller's positionals afterward — same discipline as
    // a function call. With no extra args, the caller's positionals are left
    // untouched (bash). The old code set $1.. but never $# and never restored,
    // so a sourced script permanently clobbered the caller's $1.
    var saved: std.ArrayList([]u8) = .empty;
    defer {
        for (saved.items) |s| shell.allocator.free(s);
        saved.deinit(shell.allocator);
    }
    const have_args = extra_args.len > 0;
    if (have_args) {
        try eval_mod.savePositionals(shell, &saved);
        try eval_mod.installPositionals(shell, extra_args);
    }
    defer if (have_args) eval_mod.restorePositionals(shell, saved.items);

    var p = parser.Parser.init(content.items, shell.allocator) catch {
        try shell.diagnostics().print("{s}: {s}: Parse error\n", .{ builtin_name, filename });
        return 2;
    };
    defer p.deinit();

    const tree = p.parse() catch {
        try shell.diagnostics().print("{s}: {s}: Syntax error\n", .{ builtin_name, filename });
        return 2;
    };

    shell.source_depth += 1;
    defer shell.source_depth -= 1;

    return eval_mod.evaluateAst(shell, tree) catch |err| switch (err) {
        error.FunctionReturn => shell.return_code,
        else => return err,
    };
}

fn eval(shell: *Shell, args: []const []const u8) !u8 {
    var start: usize = 1;
    // `eval -- CMD` (as emitted by `starship init bash`) strips one leading
    // end-of-options marker; a second `--` is an ordinary command word.
    if (start < args.len and std.mem.eql(u8, args[start], "--")) start += 1;
    if (start >= args.len) return 0;

    const cmd = try std.mem.join(shell.allocator, " ", args[start..]);
    defer shell.allocator.free(cmd);

    // Through the shell's one command owner, not a private parser: it is
    // what turns `<<EOF ... EOF` into a redirect, so a heredoc inside eval
    // (every command Claude Code runs is `eval '...'`) works as it does at
    // top level.
    return shell.executeCommand(cmd);
}

fn exec(shell: *Shell, args: []const []const u8) !u8 {
    if (args.len < 2) {
        try shell.diagnostics().writeAll("exec: usage: exec command [arguments]\n");
        return 1;
    }

    // Options (bash): `-a NAME` sets argv[0], `-l` prefixes it with '-' (login
    // convention), `--` ends options. `exec -a NAME` is how multi-call
    // binaries are dispatched by name — Claude Code's snapshot routes grep and
    // find through `(exec -a ugrep claude ...)`.
    var i: usize = 1;
    var argv0_name: ?[]const u8 = null;
    var login_dash = false;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--")) {
            i += 1;
            break;
        } else if (std.mem.eql(u8, a, "-a")) {
            if (i + 1 >= args.len) {
                try shell.diagnostics().writeAll("exec: -a: option requires an argument\n");
                return 2;
            }
            i += 1;
            argv0_name = args[i];
        } else if (std.mem.eql(u8, a, "-l")) {
            login_dash = true;
        } else break;
    }
    if (i >= args.len) return 0; // options only: nothing to exec (bash)

    const cmd_name = args[i];
    const full_path = shell.lookupCommand(cmd_name) orelse cmd_name;

    // Sized to the command rather than to a fixed array: a longer argv is not an
    // error, it is just a longer argv. The process is replaced or exits below,
    // so the store is deliberately not freed.
    const argv_slices = try shell.allocator.dupe([]const u8, args[i..]);
    errdefer shell.allocator.free(argv_slices);
    const base = argv0_name orelse cmd_name;
    const login_name: ?[]u8 = if (login_dash) try std.mem.concat(shell.allocator, u8, &.{ "-", base }) else null;
    errdefer if (login_name) |n| shell.allocator.free(n);
    argv_slices[0] = login_name orelse base;
    const argv_store = try argv_mod.fromSlices(shell.allocator, argv_slices);
    errdefer argv_store.deinit();
    const argv = argv_store.view();
    // Pass the shell's full environment (exported vars set this session), not the
    // raw process environ — otherwise `FOO=1; exec env` loses FOO.
    const eval_mod = @import("eval.zig");
    const envp = eval_mod.buildEnvironment(shell) catch compat.posix.environ();

    const path_z = try shell.allocator.dupeSentinel(u8, full_path, 0);
    errdefer shell.allocator.free(path_z);
    // execvpeZ returns an error value; it never returns on success.
    const err = compat.posix.execvpeZ(path_z.ptr, argv, envp);
    // bash: 127 and "not found" when nothing was found, 126 otherwise.
    const missing = err == error.FileNotFound or err == error.NotDir;
    shell.diagnostics().print("exec: {s}: {s}\n", .{ cmd_name, if (missing) "not found" else "cannot execute" }) catch {};
    shell.diagnostics().flush() catch {};
    compat.posix.exit(if (missing) 127 else 126);
}

// ============ info builtins ============

fn isShellKeyword(name: []const u8) bool {
    for ([_][]const u8{ "if", "then", "else", "elif", "fi", "for", "while", "until", "do", "done", "case", "esac", "in", "function", "select", "time", "!", "[[", "]]", "{", "}" }) |kw| {
        if (std.mem.eql(u8, name, kw)) return true;
    }
    return false;
}

fn typeCmd(shell: *Shell, args: []const []const u8) !u8 {
    var show_all = false;
    var type_only = false;
    var path_only = false;
    var i: usize = 1;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-') : (i += 1) {
        if (std.mem.eql(u8, args[i], "--")) {
            i += 1;
            break;
        }
        for (args[i][1..]) |f| switch (f) {
            'a' => show_all = true,
            't' => type_only = true,
            'p' => path_only = true,
            else => {
                try shell.diagnostics().print("type: -{c}: invalid option\n", .{f});
                return 2;
            },
        };
    }
    if (i >= args.len) {
        try shell.diagnostics().writeAll("type: usage: type [-atp] name [name ...]\n");
        return 1;
    }

    var ret: u8 = 0;
    for (args[i..]) |name| {
        if (path_only) {
            if (shell.lookupCommand(name)) |path| {
                try shell.stdout().print("{s}\n", .{path});
                continue;
            }
            ret = 1;
            continue;
        }
        var found = false;
        if (isShellKeyword(name)) {
            found = true;
            if (type_only) {
                try shell.stdout().writeAll("keyword\n");
            } else {
                try shell.stdout().print("{s} is a shell keyword\n", .{name});
            }
            if (!show_all) continue;
        }
        if (shell.aliases.get(name)) |value| {
            found = true;
            if (type_only) try shell.stdout().writeAll("alias\n") else try shell.stdout().print("{s} is aliased to '{s}'\n", .{ name, value });
        }
        if (shell.functions.get(name)) |body| {
            found = true;
            if (!type_only or !show_all) {
                if (type_only) try shell.stdout().writeAll("function\n") else {
                    const eval_mod = @import("eval.zig");
                    try shell.stdout().print("{s} is a function\n", .{name});
                    var buf: std.ArrayListUnmanaged(u8) = .empty;
                    defer buf.deinit(shell.allocator);
                    try eval_mod.formatFunctionDef(shell.allocator, &buf, name, body);
                    try shell.stdout().writeAll(buf.items);
                }
            }
        }
        if (isBuiltin(name)) {
            found = true;
            if (type_only) try shell.stdout().writeAll("builtin\n") else try shell.stdout().print("{s} is a shell builtin\n", .{name});
        }
        if (!found or show_all) {
            if (shell.lookupCommand(name)) |path| {
                found = true;
                if (type_only) try shell.stdout().writeAll("file\n") else try shell.stdout().print("{s} is {s}\n", .{ name, path });
            }
        }
        if (!found) {
            try shell.diagnostics().print("type: {s}: not found\n", .{name});
            ret = 1;
        }
    }
    return ret;
}

/// shopt [-s|-u] [-q] [-p] [-o] [name...]. Only options pzish implements are
/// accepted; anything else is an error rather than a silent no-op, so a
/// script never believes it got behaviour it did not.
fn shopt(shell: *Shell, args: []const []const u8) !u8 {
    const Mutability = enum { mutable, readonly_silent, always_on };
    const Opt = struct { name: []const u8, ptr: ?*bool, mut: Mutability = .mutable };
    const opts = [_]Opt{
        .{ .name = "checkwinsize", .ptr = &shell.opt_checkwinsize },
        .{ .name = "expand_aliases", .ptr = &shell.expand_aliases },
        .{ .name = "extglob", .ptr = &shell.opt_extglob },
        .{ .name = "nullglob", .ptr = &shell.opt_nullglob },
        .{ .name = "failglob", .ptr = &shell.opt_failglob },
        .{ .name = "globstar", .ptr = &shell.opt_globstar },
        .{ .name = "dotglob", .ptr = &shell.opt_dotglob },
        .{ .name = "nocaseglob", .ptr = &shell.opt_nocaseglob },
        .{ .name = "login_shell", .ptr = &shell.opt_login_shell, .mut = .readonly_silent },
        .{ .name = "promptvars", .ptr = &shell.opt_promptvars },
        .{ .name = "histappend", .ptr = &shell.opt_histappend, .mut = .always_on },
    };
    var set_mode: ?bool = null;
    var quiet = false;
    var print_cmd = false;
    var o_mode = false;
    var i: usize = 1;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-') : (i += 1) {
        if (std.mem.eql(u8, args[i], "--")) {
            i += 1;
            break;
        }
        for (args[i][1..]) |f| switch (f) {
            's' => set_mode = true,
            'u' => set_mode = false,
            'q' => quiet = true,
            'p' => print_cmd = true,
            'o' => o_mode = true,
            else => {
                try shell.diagnostics().print("shopt: -{c}: invalid option\nshopt: usage: shopt [-opqsu] [optname ...]\n", .{f});
                return 2;
            },
        };
    }
    const names = args[i..];

    if (o_mode) {
        if (set_mode == null and names.len == 0) return set(shell, &.{"set"});
        var status: u8 = 0;
        for (names) |n| {
            if (shellOptionOn(shell, n)) |on| {
                if (set_mode) |want| {
                    if (!setShellOption(shell, n, want)) {
                        try shell.diagnostics().print("shopt: {s}: invalid shell option name\n", .{n});
                        return 1;
                    }
                } else if (print_cmd) {
                    try shell.stdout().print("set {s}o {s}\n", .{ if (on) "-" else "+", n });
                    if (!on) status = 1;
                } else if (quiet) {
                    if (!on) status = 1;
                } else {
                    try shell.stdout().print("{s:<20}\t{s}\n", .{ n, if (on) "on" else "off" });
                }
            } else {
                try shell.diagnostics().print("shopt: {s}: invalid shell option name\n", .{n});
                return 1;
            }
        }
        return status;
    }

    var status: u8 = 0;
    for (opts) |o| {
        // with names given, only those; without, every option
        var wanted = names.len == 0;
        for (names) |n| {
            if (std.mem.eql(u8, n, o.name)) wanted = true;
        }
        if (!wanted) continue;
        const on = if (o.ptr) |p| p.* else false;
        if (set_mode) |want| {
            if (names.len == 0) {
                // `shopt -s` / `shopt -u` lists options in that state (#174).
                if (!quiet and on == want)
                    try shell.stdout().print("shopt {s} {s}\n", .{ if (want) "-s" else "-u", o.name });
                continue;
            }
            switch (o.mut) {
                .mutable => {
                    if (o.ptr) |p| {
                        p.* = want;
                    } else if (want) {
                        try shell.diagnostics().print("shopt: {s}: not supported by pzish\n", .{o.name});
                        status = 1;
                    }
                },
                .readonly_silent => {}, // bash: shopt -s/-u login_shell is a no-op with status 0
                .always_on => {
                    if (!want) {
                        try shell.diagnostics().print("shopt: {s}: cannot unset (pzish history is always append-only)\n", .{o.name});
                        status = 1;
                    }
                },
            }
            continue;
        }
        if (!on and names.len > 0) status = 1;
        if (quiet) continue;
        if (print_cmd) {
            try shell.stdout().print("shopt {s} {s}\n", .{ if (on) "-s" else "-u", o.name });
        } else {
            try shell.stdout().print("{s:<20}\t{s}\n", .{ o.name, if (on) "on" else "off" });
        }
    }
    for (names) |n| {
        var known = false;
        for (opts) |o| {
            if (std.mem.eql(u8, n, o.name)) known = true;
        }
        if (!known) {
            try shell.diagnostics().print("shopt: {s}: invalid shell option name\n", .{n});
            status = 1;
        }
    }
    return status;
}

fn hash(shell: *Shell, args: []const []const u8) !u8 {
    var start: usize = 1;
    if (start < args.len and std.mem.eql(u8, args[start], "--")) start += 1;
    if (start >= args.len) {
        if (shell.path_cache.count() == 0) {
            try shell.stdout().writeAll("hash: hash table empty\n");
            return 0;
        }
        try shell.stdout().writeAll("hits\tcommand\n");
        var iter = shell.path_cache.iterator();
        while (iter.next()) |entry| {
            try shell.stdout().print("{d:>4}\t{s}\n", .{ entry.value_ptr.hits, entry.value_ptr.path });
        }
        return 0;
    }

    const arg = args[start];
    if (std.mem.eql(u8, arg, "-r")) {
        var iter = shell.path_cache.iterator();
        while (iter.next()) |entry| {
            shell.allocator.free(entry.key_ptr.*);
            shell.allocator.free(entry.value_ptr.path);
        }
        shell.path_cache.clearRetainingCapacity();
        return 0;
    }

    // `hash NAME` remembers NAME silently and fails when it is not found
    // (bash). Scripts probe with `if hash rg 2>/dev/null`: printing the path
    // to stdout, or returning 0 for a miss, breaks that idiom.
    var status: u8 = 0;
    for (args[start..]) |name| {
        if (shell.lookupCommand(name) == null) {
            try shell.diagnostics().print("hash: {s}: not found\n", .{name});
            status = 1;
        } else {
            shell.resetCommandHit(name);
        }
    }
    return status;
}

fn history(shell: *Shell, args: []const []const u8) !u8 {
    _ = args;
    const h = shell.history orelse {
        try shell.diagnostics().writeAll("history: not available\n");
        return 1;
    };

    for (h.entries.items, 1..) |entry, i| {
        const cmd = h.getCommand(entry);
        try shell.stdout().print("{d}  {s}\n", .{ i, cmd });
    }
    return 0;
}

fn help(shell: *Shell, args: []const []const u8) !u8 {
    _ = args;
    try shell.stdout().writeAll(
        \\pzish builtins:
        \\  cd, pwd, pushd, popd, dirs, .., ..., -  directory navigation
        \\  echo, printf, read, mapfile, readarray  i/o
        \\  export, unset, set, shopt, local        variables & options
        \\  declare, readonly                       variables & attributes
        \\  alias, unalias                          aliases
        \\  source, ., eval, exec, builtin, command execution
        \\  type, which, hash, history, help        info
        \\  jobs, fg, bg, wait, kill, disown, trap  job control & signals
        \\  test, [, true, :, false                 conditionals
        \\  shift, getopts, compgen                 argument & completion helpers
        \\  exit, return, break, continue           control flow
        \\  time, times                             timing
        \\  feat, session, chpw                     feats, sessions, history key
        \\
    );
    return 0;
}

// ============ job control ============

fn jobs(shell: *Shell, args: []const []const u8) !u8 {
    const verbose = args.len > 1 and std.mem.eql(u8, args[1], "-l");

    // Update job statuses first
    shell.job_table.updateJobStatuses();

    if (shell.job_table.jobs.items.len == 0) {
        return 0; // no jobs, silent success (like bash)
    }

    for (shell.job_table.jobs.items) |*job| {
        try shell.job_table.formatJob(job, shell.stdout(), verbose);
        // Mark done jobs notified here so the prompt-time notifier doesn't print
        // a second "Done" line for a job the user already saw via `jobs`.
        if (job.state == .done) job.notified = true;
    }

    // Clean up done jobs after displaying
    shell.job_table.cleanupDoneJobs();

    return 0;
}

fn fg(shell: *Shell, args: []const []const u8) !u8 {
    // Update job statuses
    shell.job_table.updateJobStatuses();

    var job: ?*@import("jobs.zig").Job = null;

    if (args.len > 1) {
        job = shell.job_table.parseJobSpec(args[1]);
        if (job == null) {
            try shell.diagnostics().print("fg: {s}: no such job\n", .{args[1]});
            return 1;
        }
    } else {
        // No args: use current job
        job = shell.job_table.getCurrentJob();
    }

    if (job == null) {
        try shell.diagnostics().writeAll("fg: no current job\n");
        return 1;
    }

    const j = job.?;
    try shell.stdout().print("{s}\n", .{j.command});
    shell.stdout().flush() catch {};

    // Same foreground discipline as launching a fresh child, through the
    // single owner (cooked tty, terminal to the job's pgroup, SIGINT-ignored
    // UNTRACED wait, reclaim, editor raw mode restored) — replaces the
    // divergent JobTable.putJobInForeground/shell_tmodes mechanism.
    const status = foreground.resumeJobForeground(shell, j, j.state == .stopped);

    // If job completed, remove it
    if (j.isCompleted()) {
        shell.job_table.removeJob(j.id);
    }

    return status;
}

fn bg(shell: *Shell, args: []const []const u8) !u8 {
    // Update job statuses
    shell.job_table.updateJobStatuses();

    var job: ?*@import("jobs.zig").Job = null;

    if (args.len > 1) {
        job = shell.job_table.parseJobSpec(args[1]);
        if (job == null) {
            try shell.diagnostics().print("bg: {s}: no such job\n", .{args[1]});
            return 1;
        }
    } else {
        job = shell.job_table.getCurrentJob();
    }

    if (job == null) {
        try shell.diagnostics().writeAll("bg: no current job\n");
        return 1;
    }

    const j = job.?;

    if (j.state != .stopped) {
        try shell.diagnostics().print("bg: job {d} already in background\n", .{j.id});
        return 0;
    }

    try shell.stdout().print("[{d}]+ {s} &\n", .{ j.id, j.command });

    // Put job in background and continue it
    shell.job_table.putJobInBackground(j, true);

    return 0;
}

fn wait(shell: *Shell, args: []const []const u8) !u8 {
    var start: usize = 1;
    if (start < args.len and std.mem.eql(u8, args[start], "--")) start += 1;
    if (start < args.len and std.mem.eql(u8, args[start], "-n")) {
        const result = compat.posix.waitpid(-1, 0);
        if (result.pid <= 0) return 127;
        shell.job_table.markProcessStatus(result.pid, result.status);
        return @import("jobs.zig").JobTable.decodeStatus(result.status).code;
    }
    if (start < args.len) {
        // Wait for each job/pid operand; bash returns the status of the last
        // one (#245).
        var last_status: u8 = 0;
        for (args[start..]) |spec| {
            var pid: compat.posix.pid_t = 0;
            if (spec.len > 0 and spec[0] == '%') {
                const job = shell.job_table.parseJobSpec(spec) orelse {
                    try shell.diagnostics().print("wait: {s}: no such job\n", .{spec});
                    return 127;
                };
                pid = job.pgid;
            } else {
                pid = std.fmt.parseInt(compat.posix.pid_t, spec, 10) catch {
                    try shell.diagnostics().print("wait: {s}: invalid pid\n", .{spec});
                    return 1;
                };
            }
            const result = compat.posix.waitpid(pid, 0);
            if (result.pid > 0) {
                shell.job_table.markProcessStatus(result.pid, result.status);
                last_status = @import("jobs.zig").JobTable.decodeStatus(result.status).code;
            } else {
                last_status = 127; // unknown pid (bash: `wait 999999` -> 127)
            }
        }
        return last_status;
    } else {
        // Wait for all background jobs
        while (true) {
            const result = compat.posix.waitpid(-1, 0);
            if (result.pid <= 0) break;
            shell.job_table.markProcessStatus(result.pid, result.status);
        }
        shell.job_table.cleanupDoneJobs();
    }
    return 0;
}

fn kill(shell: *Shell, args: []const []const u8) !u8 {
    var start: usize = 1;
    const end_of_options = start < args.len and std.mem.eql(u8, args[start], "--");
    if (end_of_options) start += 1;
    if (start >= args.len) {
        try shell.diagnostics().writeAll("kill: usage: kill [-signal] pid\n");
        return 2;
    }

    var sig: u8 = 15; // SIGTERM default
    var pid_start: usize = start;

    // -l lists signal names, derived from the one authoritative Signal enum
    // (shared with `trap`) so the list can never drift from what's accepted.
    if (args[start].len == 0) {
        try shell.diagnostics().print("kill: invalid pid: {s}\n", .{args[start]});
        return 1;
    }

    if (std.mem.eql(u8, args[start], "-l")) {
        if (start + 1 < args.len) {
            // `kill -l 15` names that signal (#182).
            const num = std.fmt.parseInt(u8, args[start + 1], 10) catch {
                try shell.diagnostics().print("kill: {s}: invalid signal specification\n", .{args[start + 1]});
                return 1;
            };
            inline for (@import("compat.zig").enumFields(Shell.TrapTable.Signal)) |f| {
                if (f.value == num) {
                    try shell.stdout().print("{s}\n", .{f.name});
                    return 0;
                }
            }
            try shell.diagnostics().print("kill: {s}: invalid signal specification\n", .{args[start + 1]});
            return 1;
        }
        inline for (@import("compat.zig").enumFields(Shell.TrapTable.Signal), 0..) |f, i| {
            if (i > 0) try shell.stdout().writeByte(' ');
            try shell.stdout().writeAll(f.name);
        }
        try shell.stdout().writeByte('\n');
        return 0;
    }
    // `kill -s TERM pid` (#182)
    if (std.mem.eql(u8, args[start], "-s")) {
        if (start + 2 >= args.len) {
            try shell.diagnostics().writeAll("kill: usage: kill -s signal pid\n");
            return 2;
        }
        const parsed = Shell.TrapTable.Signal.fromName(args[start + 1]) orelse {
            try shell.diagnostics().print("kill: {s}: invalid signal specification\n", .{args[start + 1]});
            return 1;
        };
        sig = @intFromEnum(parsed);
        pid_start = start + 2;
    }

    // -SIG / -NN: resolve through the same Signal.fromName `trap` uses, so every
    // name (USR1, WINCH, SIGHUP, …) and number works. After `--`, a leading `-`
    // is a negative pid (process group), never a signal.
    if (!end_of_options and args[start][0] == '-') {
        const sig_str = args[start][1..];
        const parsed = Shell.TrapTable.Signal.fromName(sig_str) orelse {
            try shell.diagnostics().print("kill: {s}: invalid signal specification\n", .{sig_str});
            return 1;
        };
        sig = @intFromEnum(parsed);
        // Reject pseudo-signals (EXIT/250..252) that std.posix.kill maps to
        // `.INVAL => unreachable` (#158); numeric 0 is a valid signal.
        if (sig >= 250 or std.mem.eql(u8, sig_str, "EXIT")) {
            try shell.diagnostics().print("kill: {s}: invalid signal specification\n", .{sig_str});
            return 1;
        }
        pid_start = start + 1;
    }

    if (pid_start >= args.len) {
        try shell.diagnostics().writeAll("kill: usage: kill [-signal] pid\n");
        return 2;
    }

    for (args[pid_start..]) |pid_str| {
        const pid = std.fmt.parseInt(compat.posix.pid_t, pid_str, 10) catch {
            try shell.diagnostics().print("kill: invalid pid: {s}\n", .{pid_str});
            return 1;
        };
        if (std.enums.fromInt(compat.posix.SIG, sig)) |s| {
            compat.posix.kill(pid, s) catch {
                try shell.diagnostics().print("kill: {d}: operation not permitted\n", .{pid});
                return 1;
            };
        }
    }
    return 0;
}

/// `session` — inspect and drive async agent sessions (the file/command
/// surface of the agent armor):
///   session [list [--json]]     list live and recently ended sessions
///   session answer <id> <text>  answer a session's pending question
///   session kill <id>           end a session (SIGKILL if it lingers)
///   session log <id>            print a session's transcript path
fn sessionCmd(shell: *Shell, args: []const []const u8) !u8 {
    const out = shell.stdout();
    if (args.len < 2 or std.mem.eql(u8, args[1], "list")) {
        // File-based registry: reads ~/.zish/sessions/*.meta, so it works from
        // ANY pzish process (a Claude Code / IRC front-end lists the interactive
        // shell's sessions), not just the hosting one. `--json` is one record
        // per line, for a supervisor rather than an eye.
        var json = false;
        for (args[1..]) |arg| {
            if (std.mem.eql(u8, arg, "list")) continue;
            if (std.mem.eql(u8, arg, "--json")) {
                json = true;
                continue;
            }
            try shell.diagnostics().print("session: unknown list option: {s}\n", .{arg});
            return 2;
        }
        try session_mod.listRegistry(shell, json);
        return 0;
    }

    const sub = args[1];
    if (std.mem.eql(u8, sub, "answer")) {
        if (args.len < 4) {
            try shell.diagnostics().writeAll("session: usage: session answer <id> <text>\n");
            return 1;
        }
        const id = std.fmt.parseInt(u32, args[2], 10) catch {
            try shell.diagnostics().writeAll("session: invalid session id\n");
            return 1;
        };
        // join the remaining words back into one answer string
        var text: std.ArrayListUnmanaged(u8) = .empty;
        defer text.deinit(shell.allocator);
        for (args[3..], 0..) |a, i| {
            if (i > 0) try text.append(shell.allocator, ' ');
            try text.appendSlice(shell.allocator, a);
        }
        return session_mod.answerSession(shell, id, text.items);
    }

    if (std.mem.eql(u8, sub, "kill") or std.mem.eql(u8, sub, "log")) {
        if (args.len < 3) {
            try shell.diagnostics().print("session: usage: session {s} <id>\n", .{sub});
            return 1;
        }
        const id = std.fmt.parseInt(u32, args[2], 10) catch {
            try shell.diagnostics().writeAll("session: invalid session id\n");
            return 1;
        };
        if (sub[0] == 'k') {
            // Resolves locally first, then via the registry + control FIFO —
            // killing another shell's session asks ITS host to tear it down.
            return session_mod.killSessionById(shell, id);
        }
        if (session_mod.findById(shell, id)) |idx| {
            try out.print("{s}\n", .{shell.sessions.items[idx].transcript_path});
            return 0;
        }
        // Registry fallback covers ended and remotely hosted sessions (#184).
        if (session_mod.transcriptFromRegistry(shell.allocator, id)) |path| {
            defer shell.allocator.free(path);
            try out.print("{s}\n", .{path});
            return 0;
        }
        try shell.diagnostics().print("session: no session {d}\n", .{id});
        return 1;
    }

    try shell.diagnostics().writeAll("session: usage: session [list [--json] | answer <id> <text> | kill <id> | log <id>]\n");
    return 1;
}

fn disown(shell: *Shell, args: []const []const u8) !u8 {
    // disown [-h] [-ar] [jobspec ...]
    // -h: mark jobs to not receive SIGHUP
    // -a: remove all jobs
    // -r: remove only running jobs

    var remove_all = false;
    var running_only = false;
    var job_specs_start: usize = 1;

    // Parse flags
    while (job_specs_start < args.len) {
        const arg = args[job_specs_start];
        if (std.mem.eql(u8, arg, "--")) {
            job_specs_start += 1;
            break;
        }
        if (arg.len > 0 and arg[0] == '-') {
            for (arg[1..]) |c| {
                switch (c) {
                    'a' => remove_all = true,
                    'r' => running_only = true,
                    'h' => {}, // mark to not receive SIGHUP (no-op for now)
                    else => {
                        try shell.diagnostics().print("disown: invalid option: -{c}\n", .{c});
                        return 1;
                    },
                }
            }
            job_specs_start += 1;
        } else {
            break;
        }
    }

    if (remove_all) {
        // Remove all jobs (or only running ones if -r)
        var i: usize = 0;
        while (i < shell.job_table.jobs.items.len) {
            const job = &shell.job_table.jobs.items[i];
            if (!running_only or job.state == .running) {
                var removed = shell.job_table.jobs.orderedRemove(i);
                removed.deinit(shell.allocator);
                // Don't increment i since we removed an item
            } else {
                i += 1;
            }
        }
        return 0;
    }

    // Remove specific jobs
    if (job_specs_start >= args.len) {
        // No job spec: remove current job
        if (shell.job_table.getCurrentJob()) |job| {
            shell.job_table.removeJob(job.id);
        } else {
            try shell.diagnostics().writeAll("disown: no current job\n");
            return 1;
        }
        return 0;
    }

    // Process each job spec via the shared resolver
    for (args[job_specs_start..]) |spec| {
        if (shell.job_table.parseJobSpec(spec)) |job| {
            if (!running_only or job.state == .running) {
                shell.job_table.removeJob(job.id);
            }
        } else {
            try shell.diagnostics().print("disown: {s}: no such job\n", .{spec});
            return 1;
        }
    }

    return 0;
}

fn trap(shell: *Shell, args: []const []const u8) !u8 {
    const TrapTable = Shell.TrapTable;

    // trap (no args) - list all traps
    if (args.len == 1) {
        inline for (@import("compat.zig").enumFields(TrapTable.Signal)) |field| {
            const sig: TrapTable.Signal = std.enums.fromInt(TrapTable.Signal, field.value) orelse unreachable;
            if (shell.traps.get(sig)) |cmd| {
                try shell.stdout().print("trap -- '{s}' {s}\n", .{ cmd, field.name });
            }
        }
        return 0;
    }

    // trap SIG - reset a single signal to its default (#182)
    if (args.len == 2) {
        if (TrapTable.Signal.fromName(args[1])) |sig| {
            try shell.traps.set(shell.allocator, sig, null);
            Shell.installSignalDisposition(sig, null);
            return 0;
        }
    }

    // trap -l - list real signal names (EXIT is a pseudo-signal, not listed)
    if (args.len == 2 and std.mem.eql(u8, args[1], "-l")) {
        var col: usize = 0;
        inline for (@import("compat.zig").enumFields(TrapTable.Signal)) |field| {
            if (comptime std.mem.eql(u8, field.name, "EXIT")) continue;
            try shell.stdout().print("{d:>2}) SIG{s:<8}", .{ field.value, field.name });
            col += 1;
            if (col % 4 == 0) {
                try shell.stdout().writeAll("\n");
            }
        }
        if (col % 4 != 0) try shell.stdout().writeAll("\n");
        return 0;
    }

    // trap -p [signals...] - print traps for specific signals
    if (args.len >= 2 and std.mem.eql(u8, args[1], "-p")) {
        var sig_start: usize = 2;
        if (sig_start < args.len and std.mem.eql(u8, args[sig_start], "--")) sig_start += 1;
        if (sig_start >= args.len) {
            // print all traps (same as no args)
            inline for (@import("compat.zig").enumFields(TrapTable.Signal)) |field| {
                const sig: TrapTable.Signal = std.enums.fromInt(TrapTable.Signal, field.value) orelse unreachable;
                if (shell.traps.get(sig)) |cmd| {
                    try shell.stdout().print("trap -- '{s}' {s}\n", .{ cmd, field.name });
                }
            }
        } else {
            // print specific signals
            for (args[sig_start..]) |sig_name| {
                if (TrapTable.Signal.fromName(sig_name)) |sig| {
                    if (shell.traps.get(sig)) |cmd| {
                        try shell.stdout().print("trap -- '{s}' {s}\n", .{ cmd, @tagName(sig) });
                    }
                } else {
                    try shell.diagnostics().print("trap: {s}: invalid signal\n", .{sig_name});
                    return 1;
                }
            }
        }
        return 0;
    }

    // trap [--] cmd signal [signal...]
    // trap '' signal - ignore signal
    // trap - signal - reset to default
    var cmd_start: usize = 1;
    if (cmd_start < args.len and std.mem.eql(u8, args[cmd_start], "--")) cmd_start += 1;
    if (cmd_start + 1 >= args.len) {
        try shell.diagnostics().writeAll("trap: usage: trap [-lp] [cmd] [signal ...]\n");
        return 1;
    }

    const cmd_arg = args[cmd_start];

    // handle reset case: trap - SIGNAL
    const cmd: ?[]const u8 = if (std.mem.eql(u8, cmd_arg, "-"))
        null
    else
        cmd_arg;

    // set trap for each signal
    for (args[cmd_start + 1 ..]) |sig_name| {
        if (TrapTable.Signal.fromName(sig_name)) |sig| {
            if (sig == .KILL or sig == .STOP) continue; // uncatchable (#161)
            try shell.traps.set(shell.allocator, sig, cmd);
            Shell.installSignalDisposition(sig, cmd);
        } else {
            try shell.diagnostics().print("trap: {s}: invalid signal\n", .{sig_name});
            return 1;
        }
    }

    return 0;
}

// ============ shell control ============

/// `let expr...` — evaluate each argument as arithmetic; status 1 if any is 0.
fn letBuiltin(shell: *Shell, args: []const []const u8) !u8 {
    const arith = @import("arith.zig");
    var status: u8 = 0;
    for (args[1..]) |expr| {
        const v = arith.evaluateArithSource(shell, expr) catch {
            try shell.diagnostics().print("let: {s}: arithmetic error\n", .{expr});
            return 1;
        };
        if (v == 0) status = 1;
    }
    return status;
}

/// `umask [mode]` — print or set the process file-creation mask (#183).
fn umaskBuiltin(shell: *Shell, args: []const []const u8) !u8 {
    if (args.len > 1) {
        const mode = std.fmt.parseInt(u32, args[1], 8) catch {
            try shell.diagnostics().print("umask: {s}: invalid octal mode\n", .{args[1]});
            return 1;
        };
        _ = compat.posix.umask(@intCast(mode & 0o777));
        return 0;
    }
    const old = compat.posix.umask(0);
    _ = compat.posix.umask(old);
    var buf: [16]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{o:0>4}", .{@as(u32, @intCast(old)) & 0o777}) catch "0000";
    try shell.stdout().print("{s}\n", .{s});
    return 0;
}

/// `ulimit [-n] [N]` — get/set the open-file descriptor limit (#183).
fn ulimitBuiltin(shell: *Shell, args: []const []const u8) !u8 {
    // std.posix owns the platform-correct RLIMIT_NOFILE constant (#275).
    var lim = std.posix.getrlimit(.NOFILE) catch {
        try shell.diagnostics().writeAll("ulimit: cannot query resource limit\n");
        return 1;
    };
    if (args.len > 1 and !std.mem.eql(u8, args[1], "-n")) {
        try shell.diagnostics().print("ulimit: unsupported option: {s}\n", .{args[1]});
        return 1;
    }
    if (args.len > 2) {
        const n = std.fmt.parseInt(u64, args[2], 10) catch {
            try shell.diagnostics().print("ulimit: {s}: invalid number\n", .{args[2]});
            return 1;
        };
        lim.cur = std.math.cast(std.posix.rlim_t, n) orelse {
            try shell.diagnostics().writeAll("ulimit: number too large\n");
            return 1;
        };
        std.posix.setrlimit(.NOFILE, lim) catch {
            try shell.diagnostics().writeAll("ulimit: cannot set resource limit\n");
            return 1;
        };
        return 0;
    }
    try shell.stdout().print("{d}\n", .{lim.cur});
    return 0;
}

fn exit(shell: *Shell, args: []const []const u8) !u8 {
    var arg_idx: usize = 1;
    if (arg_idx < args.len and std.mem.eql(u8, args[arg_idx], "--")) arg_idx += 1;
    const code: u8 = blk: {
        if (arg_idx < args.len) {
            break :blk parseExitStatus(args[arg_idx]) orelse {
                try shell.diagnostics().print("pzish: exit: {s}: numeric argument required\n", .{args[arg_idx]});
                break :blk 2;
            };
        }
        break :blk shell.last_exit_code;
    };

    shell.running = false;
    shell.exit_code = code;
    // Run EXIT trap before exiting; an `exit` inside the trap overrides code
    // (the guard in runExitTrap prevents further recursion).
    shell.runExitTrap();
    return error.ShellExit;
}

/// Bash exit/return statuses are taken modulo 256 (negative values wrap too).
fn parseExitStatus(s: []const u8) ?u8 {
    const n = std.fmt.parseInt(i64, s, 10) catch return null;
    return @truncate(@as(u64, @bitCast(n)));
}

fn returnCmd(shell: *Shell, args: []const []const u8) !u8 {
    if (shell.function_depth == 0 and shell.source_depth == 0) {
        try shell.diagnostics().writeAll("pzish: return: can only `return' from a function or sourced script\n");
        return 2;
    }
    const code: u8 = if (args.len > 1)
        parseExitStatus(args[1]) orelse blk: {
            try shell.diagnostics().print("pzish: return: {s}: numeric argument required\n", .{args[1]});
            break :blk 2;
        }
    else
        shell.last_exit_code; // bare `return` preserves $? (#182)
    shell.return_code = code;
    return error.FunctionReturn;
}

fn builtinCmd(shell: *Shell, args: []const []const u8) !u8 {
    // `builtin NAME [args]` runs NAME as a builtin only, bypassing any function
    // or alias of the same name. Re-dispatch through the builtin table (which is
    // exactly "builtins only, no alias/function"); error if NAME isn't a builtin.
    var start: usize = 1;
    if (start < args.len and std.mem.eql(u8, args[start], "--")) start += 1;
    if (start >= args.len) return 0;
    if (try dispatch(shell, args[start], args[start..])) |rc| return rc;
    try shell.diagnostics().print("builtin: {s}: not a shell builtin\n", .{args[start]});
    return 1;
}

fn commandCmd(shell: *Shell, args: []const []const u8) !u8 {
    // `command -v/-V NAME` — resolution query used pervasively in scripts
    // (`if command -v foo >/dev/null; then ...`). `command NAME [args]` runs NAME
    // ignoring functions/aliases; the builtin case is handled here, the external
    // case still falls through to eval (see below).
    var start: usize = 1;
    var opt: []const u8 = "";
    if (start < args.len and
        (std.mem.eql(u8, args[start], "-p") or std.mem.eql(u8, args[start], "-v") or
            std.mem.eql(u8, args[start], "-V")))
    {
        opt = args[start];
        start += 1;
    }
    if (start < args.len and std.mem.eql(u8, args[start], "--")) start += 1;
    if (start >= args.len) return 0;

    if (std.mem.eql(u8, opt, "-p")) {
        // -p executes NAME with the default PATH, ignoring shell functions.
        // Keep the PATH override on the shell until eval finishes executing
        // the external command instead of mutating and restoring shell PATH
        // before lookup (#225).
        const target = args[start];
        if (isBuiltin(target)) {
            return (try dispatch(shell, target, args[start..])) orelse 0;
        }
        shell.command_path_override = "/usr/bin:/bin";
        // External command: eval should strip "command", any option, and "--",
        // leaving the target command at expanded_args[0] (#174).
        shell.command_skip = start;
        return error.RunAsCommand;
    }

    if (std.mem.eql(u8, opt, "-v") or std.mem.eql(u8, opt, "-V")) {
        const verbose = std.mem.eql(u8, opt, "-V");
        var ret: u8 = 0;
        for (args[start..]) |name| {
            if (shell.aliases.get(name)) |val| {
                if (verbose)
                    try shell.stdout().print("{s} is aliased to `{s}'\n", .{ name, val })
                else
                    try shell.stdout().print("alias {s}='{s}'\n", .{ name, val });
            } else if (shell.functions.get(name) != null) {
                if (verbose)
                    try shell.stdout().print("{s} is a function\n", .{name})
                else
                    try shell.stdout().print("{s}\n", .{name});
            } else if (isShellKeyword(name)) {
                if (verbose)
                    try shell.stdout().print("{s} is a shell keyword\n", .{name})
                else
                    try shell.stdout().print("{s}\n", .{name});
            } else if (isBuiltin(name)) {
                if (verbose)
                    try shell.stdout().print("{s} is a shell builtin\n", .{name})
                else
                    try shell.stdout().print("{s}\n", .{name});
            } else if (shell.lookupCommand(name)) |path| {
                if (verbose)
                    try shell.stdout().print("{s} is {s}\n", .{ name, path })
                else
                    try shell.stdout().print("{s}\n", .{path});
            } else {
                if (verbose) try shell.diagnostics().print("{s}: not found\n", .{name});
                ret = 1;
            }
        }
        return ret;
    }

    // `command NAME args` where NAME is a builtin: dispatch it directly.
    if (isBuiltin(args[start])) {
        if (try dispatch(shell, args[start], args[start..])) |rc| return rc;
    }
    // External NAME: eval owns the fork/exec + foreground discipline, and the
    // function/alias-bypass belongs in its resolution order. Signal that eval
    // should run args[start..] as an external command, not treat "command" as one.
    shell.command_skip = start;
    return error.RunAsCommand;
}

// ============ time builtin - statistical benchmarking ============

// (the wait4-with-rusage wait now happens inside foreground.Session.reap,
// via its optional compat.posix.rusage argument)

const BenchSample = struct {
    wall_ns: i128,
    user_ns: i128,
    sys_ns: i128,
    maxrss_kb: isize,
    exit_code: u8,
};

fn timesCmd(shell: *Shell, _: []const []const u8) !u8 {
    try shell.stdout().writeAll("0m0.000s 0m0.000s\n0m0.000s 0m0.000s\n");
    return 0;
}

fn compgenCmd(shell: *Shell, args: []const []const u8) !u8 {
    // bash's compgen takes `-b` as an option and treats `--` as a normal word
    // (completing builtin names starting with "-b"), not an option terminator.
    if (args.len < 2 or !std.mem.eql(u8, args[1], "-b")) {
        try shell.diagnostics().writeAll("compgen: usage: compgen -b\n");
        return 2;
    }
    for (table) |b| try shell.stdout().print("{s}\n", .{b.name});
    return 0;
}

fn timeCmd(shell: *Shell, args: []const []const u8) !u8 {
    const writer = shell.stdout();

    // parse options
    var iterations: usize = 1;
    var warmup: usize = 0;
    var show_histogram = false;
    var quiet = false;
    var verbose = false;
    var cmd_start: usize = 1;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (arg.len == 0 or arg[0] != '-') break;

        if (std.mem.eql(u8, arg, "-n") or std.mem.eql(u8, arg, "--iterations")) {
            i += 1;
            if (i >= args.len) {
                try writer.writeAll("time: -n requires iteration count\n");
                return 1;
            }
            iterations = std.fmt.parseInt(usize, args[i], 10) catch {
                try writer.writeAll("time: invalid iteration count\n");
                return 1;
            };
            iterations = @max(1, @min(iterations, 10000));
        } else if (std.mem.eql(u8, arg, "-w") or std.mem.eql(u8, arg, "--warmup")) {
            i += 1;
            if (i >= args.len) {
                try writer.writeAll("time: -w requires warmup count\n");
                return 1;
            }
            warmup = std.fmt.parseInt(usize, args[i], 10) catch {
                try writer.writeAll("time: invalid warmup count\n");
                return 1;
            };
            warmup = @min(warmup, 100);
        } else if (std.mem.eql(u8, arg, "-H") or std.mem.eql(u8, arg, "--histogram")) {
            show_histogram = true;
        } else if (std.mem.eql(u8, arg, "-q") or std.mem.eql(u8, arg, "--quiet")) {
            quiet = true;
        } else if (std.mem.eql(u8, arg, "-v") or std.mem.eql(u8, arg, "--verbose")) {
            verbose = true;
        } else if (std.mem.eql(u8, arg, "--help")) {
            try writer.writeAll(
                \\time - command timing and benchmarking
                \\
                \\usage: time [options] command [args...]
                \\
                \\options:
                \\  -v, --verbose        show detailed stats (memory, etc.)
                \\  -n, --iterations N   benchmark with N iterations
                \\  -w, --warmup W       run W warmup iterations first
                \\  -H, --histogram      show timing distribution
                \\  -q, --quiet          minimal output (just time)
                \\      --help           show this help
                \\
                \\examples:
                \\  time ls              basic timing (one-line zsh-style with memory)
                \\  time -v ls           multiline bash-style timing with memory stats
                \\  time -n 100 ls       benchmark with statistics
                \\  time -n 50 -w 5 cmd  benchmark with warmup
                \\
            );
            return 0;
        } else if (std.mem.eql(u8, arg, "--")) {
            cmd_start = i + 1;
            break;
        } else {
            break;
        }
        cmd_start = i + 1;
    }

    if (cmd_start >= args.len) {
        try writer.writeAll("time: no command specified\n");
        return 1;
    }

    const cmd_args = args[cmd_start..];
    const is_benchmark = iterations > 1;

    // run warmup iterations. 148 = the timed child was Ctrl+Z'd and is now a
    // stopped job — do not fork further iterations on top of it.
    for (0..warmup) |_| {
        const s = try runTimedCommand(shell, cmd_args);
        if (s.exit_code == 148) return 148;
    }

    // collect samples on the heap — 10,000 BenchSample structs (~720 KB) on
    // the stack on every `time` call risked stack overflow (#185).
    const sample_cap = @min(iterations, 10000);
    const samples = try shell.allocator.alloc(BenchSample, sample_cap);
    defer shell.allocator.free(samples);
    var last_exit: u8 = 0;
    var collected: usize = 0;

    for (0..sample_cap) |iter| {
        samples[iter] = try runTimedCommand(shell, cmd_args);
        last_exit = samples[iter].exit_code;
        collected = iter + 1;
        if (last_exit == 148) break; // stopped by Ctrl+Z — stop benchmarking
    }

    // compute statistics
    const stats = try computeStats(shell.allocator, samples[0..collected]);

    // output results
    if (is_benchmark) {
        try printBenchmarkResults(writer, stats, collected, quiet, show_histogram, samples[0..collected]);
    } else {
        try printSingleResult(writer, samples[0], quiet, verbose);
    }

    return last_exit;
}

fn runTimedCommand(shell: *Shell, cmd_args: []const []const u8) !BenchSample {
    // Full foreground job-control discipline via the single owner: cooked
    // tty, own pgroup + terminal for the child, default signals, UNTRACED
    // wait, stopped-job registration. Before this, `time sleep 30` could not
    // be Ctrl+C'd (child inherited SIG_IGN through exec) and Ctrl+Z wedged
    // the shell (non-UNTRACED wait).
    var fg_session = foreground.Session.begin(shell);
    defer fg_session.end();

    shell.stdout().flush() catch {};

    const start = compat.monotonicNs();

    // fork and run command
    const pid = compat.posix.fork() catch return BenchSample{
        .wall_ns = 0,
        .user_ns = 0,
        .sys_ns = 0,
        .maxrss_kb = 0,
        .exit_code = 127,
    };

    if (pid == 0) {
        // child: own pgroup + terminal, then default signals, then exec
        fg_session.setupChild();
        // Sized to the command; the child execs or exits, so it is not freed.
        const argv_store = argv_mod.fromSlices(shell.allocator, cmd_args) catch compat.posix.exit(127);
        const argv = argv_store.view();
        const eval_mod = @import("eval.zig");
        const envp = eval_mod.buildEnvironment(shell) catch compat.posix.environ();
        compat.posix.execvpeZ(argv[0].?, argv, envp) catch {};
        compat.posix.exit(127);
    }

    // parent: race-avoidance setpgid, then the owned wait (routed through
    // wait4 for rusage — the `rusage` argument of Session.reap).
    fg_session.registerChild(pid);

    var cmd_buf: [512]u8 = undefined;
    var cmd_len: usize = 0;
    for (cmd_args, 0..) |a, i| {
        if (i > 0 and cmd_len < cmd_buf.len) {
            cmd_buf[cmd_len] = ' ';
            cmd_len += 1;
        }
        const n = @min(a.len, cmd_buf.len - cmd_len);
        @memcpy(cmd_buf[cmd_len .. cmd_len + n], a[0..n]);
        cmd_len += n;
        if (cmd_len >= cmd_buf.len) break;
    }

    var rusage: compat.posix.rusage = std.mem.zeroes(compat.posix.rusage);
    const out = fg_session.reap(pid, cmd_buf[0..cmd_len], &rusage);
    const end = compat.monotonicNs();

    const wall_ns = end - start;
    const user_ns = timevalToNs(rusage.utime);
    const sys_ns = timevalToNs(rusage.stime);

    return BenchSample{
        .wall_ns = wall_ns,
        .user_ns = user_ns,
        .sys_ns = sys_ns,
        .maxrss_kb = @intCast(compat.maxRssKb(rusage)),
        .exit_code = out.code,
    };
}

fn timevalToNs(tv: compat.posix.timeval) i128 {
    return @as(i128, tv.sec) * 1_000_000_000 + @as(i128, tv.usec) * 1000;
}

const BenchStats = struct {
    mean_ns: f64,
    median_ns: f64,
    stddev_ns: f64,
    min_ns: f64,
    max_ns: f64,
    p5_ns: f64,
    p95_ns: f64,
    outliers_low: usize,
    outliers_high: usize,
    mean_user_ns: f64,
    mean_sys_ns: f64,
    max_rss_kb: isize,
};

fn computeStats(alloc: std.mem.Allocator, samples: []const BenchSample) !BenchStats {
    if (samples.len == 0) {
        return std.mem.zeroes(BenchStats);
    }

    // extract wall times and sort (heap-allocated, not 80 KB on the stack)
    const times = try alloc.alloc(f64, samples.len);
    defer alloc.free(times);
    var sum: f64 = 0;
    var user_sum: f64 = 0;
    var sys_sum: f64 = 0;
    var max_rss: isize = 0;

    for (samples, 0..) |s, i| {
        times[i] = @floatFromInt(s.wall_ns);
        sum += times[i];
        user_sum += @as(f64, @floatFromInt(s.user_ns));
        sys_sum += @as(f64, @floatFromInt(s.sys_ns));
        if (s.maxrss_kb > max_rss) max_rss = s.maxrss_kb;
    }

    const n = samples.len;
    const nf: f64 = @floatFromInt(n);

    // sort for percentiles
    std.mem.sort(f64, times[0..n], {}, std.sort.asc(f64));

    const mean = sum / nf;
    const median = if (n % 2 == 0)
        (times[n / 2 - 1] + times[n / 2]) / 2.0
    else
        times[n / 2];

    // stddev
    var variance_sum: f64 = 0;
    for (times[0..n]) |t| {
        const diff = t - mean;
        variance_sum += diff * diff;
    }
    const stddev = @sqrt(variance_sum / nf);

    // percentiles
    const p5_idx = @min(n - 1, @as(usize, @intFromFloat(nf * 0.05)));
    const p95_idx = @min(n - 1, @as(usize, @intFromFloat(nf * 0.95)));

    // outlier detection using IQR
    const q1_idx = @as(usize, @intFromFloat(nf * 0.25));
    const q3_idx = @min(n - 1, @as(usize, @intFromFloat(nf * 0.75)));
    const q1 = times[q1_idx];
    const q3 = times[q3_idx];
    const iqr = q3 - q1;
    const low_fence = q1 - 1.5 * iqr;
    const high_fence = q3 + 1.5 * iqr;

    var outliers_low: usize = 0;
    var outliers_high: usize = 0;
    for (times[0..n]) |t| {
        if (t < low_fence) outliers_low += 1;
        if (t > high_fence) outliers_high += 1;
    }

    return BenchStats{
        .mean_ns = mean,
        .median_ns = median,
        .stddev_ns = stddev,
        .min_ns = times[0],
        .max_ns = times[n - 1],
        .p5_ns = times[p5_idx],
        .p95_ns = times[p95_idx],
        .outliers_low = outliers_low,
        .outliers_high = outliers_high,
        .mean_user_ns = user_sum / nf,
        .mean_sys_ns = sys_sum / nf,
        .max_rss_kb = max_rss,
    };
}

fn printSingleResult(writer: anytype, sample: BenchSample, quiet: bool, verbose: bool) !void {
    const wall_s = @max(0.0, @as(f64, @floatFromInt(sample.wall_ns)) / 1_000_000_000.0);
    const user_s = @as(f64, @floatFromInt(sample.user_ns)) / 1_000_000_000.0;
    const sys_s = @as(f64, @floatFromInt(sample.sys_ns)) / 1_000_000_000.0;

    if (quiet) {
        try writer.print("{d:.3}s\n", .{wall_s});
        return;
    }

    if (verbose) {
        // bash-style multiline
        try writer.print("\nreal\t{d}m{d:.3}s\n", .{
            @as(u32, @intFromFloat(wall_s / 60.0)),
            @mod(wall_s, 60.0),
        });
        try writer.print("user\t{d}m{d:.3}s\n", .{
            @as(u32, @intFromFloat(user_s / 60.0)),
            @mod(user_s, 60.0),
        });
        try writer.print("sys\t{d}m{d:.3}s\n", .{
            @as(u32, @intFromFloat(sys_s / 60.0)),
            @mod(sys_s, 60.0),
        });
        if (sample.maxrss_kb > 0) {
            try writer.print("mem\t{d} KB\n", .{sample.maxrss_kb});
        }
        return;
    }

    // zsh-style one-liner with memory
    try writer.print("{d:.2}s user {d:.2}s sys {d} KB {d:.3}s total\n", .{
        user_s,
        sys_s,
        sample.maxrss_kb,
        wall_s,
    });
}

fn printBenchmarkResults(writer: anytype, stats: BenchStats, n: usize, quiet: bool, show_histogram: bool, samples: []const BenchSample) !void {
    if (quiet) {
        try writer.print("{d:.3}ms ± {d:.3}ms\n", .{
            stats.mean_ns / 1_000_000.0,
            stats.stddev_ns / 1_000_000.0,
        });
        return;
    }

    try writer.writeAll("\n");
    try writer.print("  benchmark: {d} iterations\n", .{n});
    try writer.writeAll("  ─────────────────────────────────────\n");

    // main timing stats
    try writer.print("  mean:    {s}  ± {s}\n", .{
        formatDuration(stats.mean_ns),
        formatDuration(stats.stddev_ns),
    });
    try writer.print("  median:  {s}\n", .{formatDuration(stats.median_ns)});
    try writer.print("  range:   {s} ... {s}\n", .{
        formatDuration(stats.min_ns),
        formatDuration(stats.max_ns),
    });
    try writer.print("  p5/p95:  {s} ... {s}\n", .{
        formatDuration(stats.p5_ns),
        formatDuration(stats.p95_ns),
    });

    // outliers
    const total_outliers = stats.outliers_low + stats.outliers_high;
    if (total_outliers > 0) {
        const pct = @as(f64, @floatFromInt(total_outliers)) / @as(f64, @floatFromInt(n)) * 100.0;
        try writer.print("  outliers: {d} ({d:.1}%)", .{ total_outliers, pct });
        if (stats.outliers_low > 0 and stats.outliers_high > 0) {
            try writer.print(" [{d} low, {d} high]", .{ stats.outliers_low, stats.outliers_high });
        }
        try writer.writeAll("\n");
    }

    try writer.writeAll("  ─────────────────────────────────────\n");

    // resource usage
    try writer.print("  user:    {s}  (mean)\n", .{formatDuration(stats.mean_user_ns)});
    try writer.print("  sys:     {s}  (mean)\n", .{formatDuration(stats.mean_sys_ns)});
    if (stats.max_rss_kb > 0) {
        try writer.print("  mem:     {d} KB  (peak)\n", .{stats.max_rss_kb});
    }

    // throughput
    if (stats.mean_ns > 0) {
        const ops_per_sec = 1_000_000_000.0 / stats.mean_ns;
        if (ops_per_sec >= 1.0) {
            try writer.print("  throughput: {d:.2} ops/sec\n", .{ops_per_sec});
        }
    }

    // histogram
    if (show_histogram and n >= 5) {
        try writer.writeAll("\n  distribution:\n");
        try printHistogram(writer, samples);
    }

    try writer.writeAll("\n");
}

fn printHistogram(writer: anytype, samples: []const BenchSample) !void {
    if (samples.len < 2) return;

    // find min/max
    var min_ns: i128 = samples[0].wall_ns;
    var max_ns: i128 = samples[0].wall_ns;
    for (samples) |s| {
        if (s.wall_ns < min_ns) min_ns = s.wall_ns;
        if (s.wall_ns > max_ns) max_ns = s.wall_ns;
    }

    if (min_ns == max_ns) {
        try writer.writeAll("  [all samples identical]\n");
        return;
    }

    // create buckets
    const num_buckets: usize = 10;
    var buckets: [10]usize = @splat(0);
    const range: f64 = @floatFromInt(max_ns - min_ns);
    const bucket_size = range / @as(f64, @floatFromInt(num_buckets));

    for (samples) |s| {
        const offset: f64 = @floatFromInt(s.wall_ns - min_ns);
        var bucket_idx = @as(usize, @intFromFloat(offset / bucket_size));
        bucket_idx = @min(bucket_idx, num_buckets - 1);
        buckets[bucket_idx] += 1;
    }

    // find max bucket for scaling
    var max_count: usize = 1;
    for (buckets) |count| {
        if (count > max_count) max_count = count;
    }

    // print histogram
    const bar_chars = "▏▎▍▌▋▊▉█";
    const max_bar_width: usize = 30;

    for (buckets, 0..) |count, bi| {
        const bucket_start = min_ns + @as(i128, @intFromFloat(@as(f64, @floatFromInt(bi)) * bucket_size));

        // left label
        try writer.print("  {s:>8} │", .{formatDuration(@floatFromInt(bucket_start))});

        // bar
        const bar_width = (count * max_bar_width) / max_count;
        const remainder = ((count * max_bar_width * 8) / max_count) % 8;

        for (0..bar_width) |_| {
            try writer.writeAll("█");
        }
        if (remainder > 0 and bar_width < max_bar_width) {
            const partial_idx = (remainder - 1) * 3;
            try writer.writeAll(bar_chars[partial_idx .. partial_idx + 3]);
        }

        // right padding and count
        const spaces_needed = max_bar_width - bar_width - @min(@as(usize, 1), if (remainder > 0) @as(usize, 1) else @as(usize, 0));
        for (0..spaces_needed) |_| {
            try writer.writeAll(" ");
        }

        try writer.print(" {d}\n", .{count});
    }
}

fn formatDuration(ns: f64) [12]u8 {
    var buf: [12]u8 = undefined;
    @memset(&buf, ' ');

    if (ns < 1_000) {
        _ = std.fmt.bufPrint(&buf, "{d:>7.1} ns", .{ns}) catch {};
    } else if (ns < 1_000_000) {
        _ = std.fmt.bufPrint(&buf, "{d:>7.2} µs", .{ns / 1_000.0}) catch {};
    } else if (ns < 1_000_000_000) {
        _ = std.fmt.bufPrint(&buf, "{d:>7.2} ms", .{ns / 1_000_000.0}) catch {};
    } else {
        _ = std.fmt.bufPrint(&buf, "{d:>7.3} s ", .{ns / 1_000_000_000.0}) catch {};
    }
    return buf;
}

// ============ helpers ============

fn setVar(shell: *Shell, name: []const u8, value: []const u8) !void {
    if (shell.isReadonly(name)) {
        try shell.diagnostics().print("pzish: {s}: readonly variable\n", .{name});
        return error.ReadonlyVariable;
    }
    // Apply declare attributes, then delegate to the single assignment owner.
    const owned = try shell.applyVarAttrs(name, value);
    defer shell.allocator.free(owned);
    try @import("eval.zig").setShellVar(shell, name, owned);
}

fn setOptind(shell: *Shell, optind: usize) !void {
    var buf: [24]u8 = undefined;
    const str = std.fmt.bufPrint(&buf, "{d}", .{optind}) catch "1";
    try setVar(shell, "OPTIND", str);
}

test "printfCharConst, printfParseInt, and printfParseFloat" {
    try std.testing.expectEqual(@as(?u21, 'A'), printfCharConst("'A"));
    try std.testing.expectEqual(@as(?u21, 'A'), printfCharConst("\"A"));
    try std.testing.expectEqual(@as(?u21, 0x0e01), printfCharConst("'ก"));
    try std.testing.expectEqual(@as(?u21, 0x4e2d), printfCharConst("'中"));
    try std.testing.expectEqual(@as(?u21, 0x1f980), printfCharConst("\"🦀"));
    try std.testing.expectEqual(@as(?u21, 0), printfCharConst("'"));
    try std.testing.expectEqual(@as(?u21, 0), printfCharConst("\""));
    try std.testing.expectEqual(@as(?u21, 0x0e01), printfCharConst("'กข"));
    try std.testing.expectEqual(@as(?u21, null), printfCharConst(" 'A"));
    try std.testing.expectEqual(@as(?u21, null), printfCharConst("42"));
    try std.testing.expectEqual(@as(?u21, null), printfCharConst(""));
    try std.testing.expectEqual(@as(?u21, 0xff), printfCharConst("'\xff"));
    try std.testing.expectEqual(@as(?u21, 0xe0), printfCharConst("'\xe0\xb8"));
    try std.testing.expectEqual(@as(?u21, 0xed), printfCharConst("'\xed\xa0\x80"));
    try std.testing.expectEqual(@as(?u21, 0xc0), printfCharConst("'\xc0\x80"));

    try std.testing.expectEqual(@as(i64, 3585), printfParseInt("'ก", true).val);
    try std.testing.expectEqual(@as(i64, 129408), printfParseInt("\"🦀", true).val);
    try std.testing.expectEqual(@as(i64, 0), printfParseInt(" 'A", true).val);
    try std.testing.expectEqual(@as(i64, 42), printfParseInt("42", true).val);
    const big = printfParseInt("999999999999999999999", true);
    try std.testing.expect(big.range);
    try std.testing.expectEqual(std.math.maxInt(i64), big.val);
    const neg_big = printfParseInt("-999999999999999999999", true);
    try std.testing.expect(neg_big.range);
    try std.testing.expectEqual(std.math.minInt(i64), neg_big.val);
}
