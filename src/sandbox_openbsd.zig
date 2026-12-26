//! OpenBSD pledge(2) + unveil(2) backend.
//!
//! OpenBSD's unveil(2) bounds the current process's filesystem view, but the
//! kernel deliberately resets unveils on execve(2) — an unmodified child
//! program cannot inherit a path-level restriction. Pledge's execpromises DO
//! survive exec, and can remove the whole write-capability class after exec.
//!
//! Therefore this backend faithfully supports **read-only** profiles (the
//! common wrapper case):
//!   - pzish itself is unveil'd to read/execute anywhere and write only the
//!     non-persistent device sinks; then unveil is locked.
//!   - pledge() runs pzish with its normal broad promises, and sets exec
//!     promises without wpath/cpath/dpath/fattr/chown so every child exec'd by
//!     the shell also cannot open/create/modify filesystem paths for writing.
//!     A pledge violation returns ENOSYS because `error` is included (graceful
//!     denial instead of SIGABRT).
//!
//! `workdir` and `--allow-write` require granting path-scoped writes across
//! exec, which unveil cannot do and pledge cannot express. Those profiles fail
//! closed with `Unsupported` rather than pretending to enforce a weaker rule.

const std = @import("std");
const builtin = @import("builtin");
const posix = @import("compat.zig").posix;

const dev_writable = [_][*:0]const u8{
    "/dev/null",
    "/dev/zero",
    "/dev/full",
    "/dev/random",
    "/dev/urandom",
    "/dev/tty",
    "/dev/stdout",
    "/dev/stderr",
    "/dev/ptmx",
};

/// Parent pzish needs enough of POSIX to parse/expand/fork/exec/run sessions
/// and interact with its tty, minus anything a read-only wrapper should not
/// need. The filesystem boundary is primarily enforced by unveil for this
/// process and by execpromises for children.
// Omit cpath/dpath/fattr/chown/tape: on OpenBSD fattr+chown allow fd-based
// metadata mutations (fchmod/futimens/fchown) on read-only fds without
// consulting unveil, which would weaken `readonly` (#140).
const parent_promises: [*:0]const u8 =
    "stdio rpath wpath flock unix inet mcast dns " ++
    "getpw recvfd sendfd tty proc exec prot_exec id ps vminfo route error";

/// Promises inherited after execve. Omit every filesystem-mutating class:
/// wpath (open for write), cpath (create/remove), dpath (special files),
/// fattr/chown (metadata), settime, wroute, tape. `error` makes violations
/// return ENOSYS instead of killing the child.
const exec_promises: [*:0]const u8 =
    "stdio rpath flock unix inet mcast dns getpw recvfd sendfd tty proc " ++
    "exec prot_exec id ps vminfo route error";

pub fn probe() i64 {
    return if (builtin.os.tag == .openbsd) 1 else -1;
}

pub fn available() bool {
    return builtin.os.tag == .openbsd;
}

pub fn apply(write_roots: []const [*:0]const u8) error{ Unsupported, RulesetFailed, ProfileFailed }!void {
    if (builtin.os.tag != .openbsd) return error.Unsupported;

    // Unveiling cannot follow an exec'd child on OpenBSD, so a profile that
    // grants path-scoped writes cannot be enforced faithfully. Fail closed.
    if (write_roots.len > 0) return error.Unsupported;

    // Read + execute anywhere, then re-add write permission only for the
    // pass-through character devices that cannot persist data.
    if (posix.unveil("/", "rx") != 0) return error.RulesetFailed;
    for (dev_writable) |dev| {
        _ = posix.unveil(dev, "rw"); // absent device: skip, like Linux
    }
    if (posix.unveil(null, null) != 0) return error.RulesetFailed;

    // Lock promises and pass a write-free execpromise set to every child.
    if (posix.pledge(parent_promises, exec_promises) != 0) return error.ProfileFailed;
}

test "OpenBSD backend advertises only on OpenBSD and fails closed on paths" {
    if (builtin.os.tag == .openbsd) {
        try std.testing.expect(available());
        try std.testing.expectError(error.Unsupported, apply(&.{"."}));
    } else {
        try std.testing.expect(!available());
    }
}
