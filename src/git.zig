// git.zig - git integration for tab completion
const std = @import("std");
const compat = @import("compat.zig");

pub const GitStatus = struct {
    modified: std.ArrayListUnmanaged([]const u8),
    deleted: std.ArrayListUnmanaged([]const u8),
    untracked: std.ArrayListUnmanaged([]const u8),
    staged: std.ArrayListUnmanaged([]const u8),
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) GitStatus {
        return .{
            .modified = .empty,
            .deleted = .empty,
            .untracked = .empty,
            .staged = .empty,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *GitStatus) void {
        for (self.modified.items) |item| self.allocator.free(item);
        for (self.deleted.items) |item| self.allocator.free(item);
        for (self.untracked.items) |item| self.allocator.free(item);
        for (self.staged.items) |item| self.allocator.free(item);
        self.modified.deinit(self.allocator);
        self.deleted.deinit(self.allocator);
        self.untracked.deinit(self.allocator);
        self.staged.deinit(self.allocator);
    }
};

/// get git status for completion (modified, deleted, untracked files)
pub fn getStatus(allocator: std.mem.Allocator) ?GitStatus {
    // run git status --porcelain; `.stdin = .ignore` keeps raw tty keystrokes
    // away from a completion probe, and the child is always reaped (#152).
    var child = std.process.spawn(compat.io(), .{
        .argv = &.{ "git", "status", "--porcelain" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch return null;
    defer {
        if (child.stdout) |s| {
            s.close(compat.io());
            child.stdout = null;
        }
        child.kill(compat.io()); // no-op after wait
    }
    const stdout = child.stdout orelse return null;

    var status = GitStatus.init(allocator);
    var ok = false;
    defer if (!ok) status.deinit();

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);
    var tmp: [4096]u8 = undefined;
    while (true) {
        const n = compat.readAll(stdout, &tmp) catch return null;
        if (n == 0) break;
        if (out.items.len + n > 256 * 1024) return null;
        out.appendSlice(allocator, tmp[0..n]) catch return null;
    }

    // Close pipe before wait — prevents deadlock on large status output.
    stdout.close(compat.io());
    child.stdout = null;
    const term = child.wait(compat.io()) catch return null;
    switch (term) {
        .exited => |code| if (code != 0) return null,
        else => return null,
    }

    // parse porcelain output
    var lines = std.mem.splitScalar(u8, out.items, '\n');
    while (lines.next()) |line| {
        if (line.len < 3) continue;
        const status_code = line[0..2];
        const file = std.mem.trim(u8, line[3..], " ");
        if (file.len == 0) continue;

        const file_copy = allocator.dupe(u8, file) catch return null;
        var took = false;
        errdefer if (!took) allocator.free(file_copy);
        const list = if (status_code[0] == '?')
            &status.untracked
        else if (status_code[0] == 'D' or status_code[1] == 'D')
            &status.deleted
        else if (status_code[0] == 'M' or status_code[1] == 'M')
            &status.modified
        else if (status_code[0] == 'A')
            &status.staged
        else {
            allocator.free(file_copy);
            continue;
        };
        list.append(allocator, file_copy) catch {
            allocator.free(file_copy);
            return null;
        };
        took = true;
    }

    ok = true;
    return status;
}

/// check if in a git repo
pub fn isRepo() bool {
    const dir = std.Io.Dir.cwd().openDir(compat.io(), ".git", .{}) catch return false;
    dir.close(compat.io());
    return true;
}

test "getStatus returns null outside a repository without leaking (#152)" {
    const alloc = std.testing.allocator;
    // /tmp is not a git worktree; getStatus must reap its child and return null.
    var prev_buf: [std.fs.max_path_bytes]u8 = undefined;
    const prev = try compat.posix.getcwd(&prev_buf);
    try compat.posix.chdir("/tmp");
    defer compat.posix.chdir(prev) catch {};
    try std.testing.expect(getStatus(alloc) == null);
}
