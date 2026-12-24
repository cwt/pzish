//! macOS Seatbelt backend.
//!
//! A Seatbelt profile starts permissive and denies filesystem writes, then
//! re-allows writes only under the granted roots and the non-persistent device
//! sinks. Seatbelt restrictions are inherited across fork/exec and cannot be
//! lifted by the sandboxed process, matching the Landlock profile's semantics
//! (reads/exec/network remain available, matching Linux).
//!
//! Fail closed: profile compilation/application failure returns an error and
//! main refuses to run the command.

const std = @import("std");
const builtin = @import("builtin");
const compat = @import("compat.zig");
const posix = compat.posix;

const alloc = std.heap.page_allocator;

const dev_writable = [_][]const u8{
    "/dev/null",
    "/dev/zero",
    "/dev/full",
    "/dev/random",
    "/dev/urandom",
    "/dev/tty",
    "/dev/stdout",
    "/dev/stderr",
    "/dev/stdin",
    "/dev/ptmx",
};

pub fn probe() i64 {
    return if (builtin.os.tag == .macos) 1 else -1;
}

pub fn available() bool {
    return builtin.os.tag == .macos;
}

fn appendSbplString(list: *std.ArrayListUnmanaged(u8), path: []const u8) error{ OutOfMemory, BadPath }!void {
    for (path) |c| {
        // Control bytes cannot be escaped safely in a Seatbelt string and NUL
        // cannot appear in a path; refuse rather than build an injectable
        // profile.
        if (c < 0x20 or c == 0x7f) return error.BadPath;
        switch (c) {
            '"', '\\' => {
                try list.append(alloc, '\\');
                try list.append(alloc, c);
            },
            else => try list.append(alloc, c),
        }
    }
}

fn buildProfile(roots: []const [*:0]const u8) error{ OutOfMemory, BadPath }![:0]u8 {
    var list: std.ArrayListUnmanaged(u8) = .empty;
    errdefer list.deinit(alloc);

    try list.appendSlice(alloc,
        \\(version 1)
        \\(allow default)
        \\(deny file-write*)
        \\
    );

    for (dev_writable) |dev| {
        try list.appendSlice(alloc, "(allow file-write* (literal \"");
        try appendSbplString(&list, dev);
        try list.appendSlice(alloc, "\"))\n");
    }
    for (roots) |root| {
        const p = std.mem.span(root);
        if (p.len == 0) return error.BadPath;
        try list.appendSlice(alloc, "(allow file-write* (subpath \"");
        try appendSbplString(&list, p);
        try list.appendSlice(alloc, "\"))\n");
    }
    return list.toOwnedSliceSentinel(alloc, 0) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
    };
}

pub fn apply(write_roots: []const [*:0]const u8) error{ OutOfMemory, BadPath, ProfileFailed, Unsupported }!void {
    if (builtin.os.tag != .macos) return error.Unsupported;

    // Seatbelt matches canonical vnode paths. A root like /var/... or
    // /tmp/... must be resolved before it enters the profile, or a write
    // through the symlinked TMPDIR path never matches the grant.
    var resolved: std.ArrayListUnmanaged([:0]u8) = .empty;
    defer {
        for (resolved.items) |p| alloc.free(p);
        resolved.deinit(alloc);
    }
    for (write_roots) |root| {
        const p = std.Io.Dir.realPathFileAbsoluteAlloc(compat.io(), std.mem.span(root), alloc) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.BadPath,
        };
        resolved.append(alloc, p) catch |err| {
            alloc.free(p);
            return err;
        };
    }
    var paths: std.ArrayListUnmanaged([*:0]const u8) = .empty;
    defer paths.deinit(alloc);
    for (resolved.items) |p| try paths.append(alloc, p.ptr);

    const profile = try buildProfile(paths.items);
    defer alloc.free(profile);

    var errbuf: ?[*:0]u8 = null;
    const rc = posix.sandbox_init(profile.ptr, 0, &errbuf);
    if (errbuf) |e| posix.sandbox_free_error(e);
    if (rc != 0) return error.ProfileFailed;
}

test "Seatbelt profile denies writes by default and grants exact roots" {
    const profile = try buildProfile(&.{ "/work/project", "/tmp/with\"quote" });
    defer alloc.free(profile);
    const text = std.mem.span(profile.ptr);
    try std.testing.expect(std.mem.indexOf(u8, text, "(version 1)\n(allow default)\n(deny file-write*)\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "(allow file-write* (subpath \"/work/project\"))") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "(allow file-write* (subpath \"/tmp/with\\\"quote\"))") != null);
}

test "Seatbelt profile rejects injectable control bytes" {
    try std.testing.expectError(error.BadPath, buildProfile(&.{"bad\npath"}));
    try std.testing.expectError(error.BadPath, buildProfile(&.{""}));
}
