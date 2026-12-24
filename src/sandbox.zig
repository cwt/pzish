//! Session capability restriction — the platform sandbox interface.
//!
//! The shell is the fork/exec chokepoint, which makes it the only place that
//! can bound what a command may touch *without* trusting the command. An agent
//! driving pzish can therefore ask for less authority than it has, and get it
//! enforced by the kernel rather than by convention.
//!
//! **Fail closed.** If a profile asks for restriction and the target kernel
//! cannot provide it, `apply` returns an error and the caller refuses to run
//! the command. A sandbox that silently degrades to "no sandbox" is worse than
//! no sandbox, because the caller believes it is protected. This is the one
//! rule that must not be softened for convenience.
//!
//! Backends live in per-platform files so this interface stays small:
//!   - Linux:   `sandbox_linux.zig` — Landlock (unveil half) + seccomp
//!   - macOS:   `sandbox_macos.zig` — Seatbelt profile via sandbox_init
//!   - OpenBSD: `sandbox_openbsd.zig` — unveil(2) + pledge(2), read-only scope
//!   - FreeBSD/NetBSD: explicit fail-closed (`Unsupported`) until a path-write
//!     backend exists (Capsicum cannot express path-write roots for arbitrary
//!     unmodified child binaries; NetBSD has no equivalent native backend).
//!
//! Not covered here: network restriction and host-specific resource limits.

const std = @import("std");
const builtin = @import("builtin");

/// What a command is allowed to do.
pub const Profile = enum {
    /// No restriction. The default, and the only one that costs nothing.
    unrestricted,
    /// Read and execute anywhere; mutate nothing.
    read_only,
    /// Read and execute anywhere; mutate only beneath the given write roots.
    workdir,

    pub fn fromString(s: []const u8) ?Profile {
        if (std.mem.eql(u8, s, "none") or std.mem.eql(u8, s, "unrestricted")) return .unrestricted;
        if (std.mem.eql(u8, s, "readonly") or std.mem.eql(u8, s, "read-only")) return .read_only;
        if (std.mem.eql(u8, s, "workdir")) return .workdir;
        return null;
    }
};

/// Common error set across all sandbox backends. A backend returns only these
/// names so `main` can fail closed with a uniform diagnostic.
pub const Error = error{
    /// The target has no backend, the kernel lacks support, or the profile is
    /// outside what the backend can enforce faithfully.
    Unsupported,
    /// A path in the profile could not be opened or represented safely.
    BadPath,
    /// The kernel refused to install the ruleset / profile.
    RulesetFailed,
    /// The Linux seccomp syscall filter could not be installed.
    FilterFailed,
    /// Required privilege-dropping / no-new-privs setup failed.
    NoNewPrivsFailed,
    /// The platform profile compiler rejected the generated profile.
    ProfileFailed,
    /// Out of memory while building a profile.
    OutOfMemory,
};

/// Backend capability probe. Positive means supported (Linux returns the
/// Landlock ABI; other backends return 1 when compiled in); negative/zero means
/// unavailable.
pub fn probe() i64 {
    return switch (builtin.os.tag) {
        .linux => @import("sandbox_linux.zig").probe(),
        .macos => @import("sandbox_macos.zig").probe(),
        .openbsd => @import("sandbox_openbsd.zig").probe(),
        .freebsd => @import("sandbox_freebsd.zig").probe(),
        .netbsd => @import("sandbox_netbsd.zig").probe(),
        else => -1,
    };
}

/// Whether a restrictive profile can be enforced on this target right now.
pub fn available() bool {
    return switch (builtin.os.tag) {
        .linux => @import("sandbox_linux.zig").available(),
        .macos => @import("sandbox_macos.zig").available(),
        .openbsd => @import("sandbox_openbsd.zig").available(),
        .freebsd => @import("sandbox_freebsd.zig").available(),
        .netbsd => @import("sandbox_netbsd.zig").available(),
        else => false,
    };
}

/// Apply `profile` to the current process, irreversibly.
///
/// `write_roots` are the directories the profile may mutate (the cwd for
/// `workdir`, plus `--allow-write` roots); ignored by `unrestricted`. Call this
/// once at startup while single-threaded. Backends include their syscall
/// filter where applicable (Linux seccomp, OpenBSD pledge); this is the one
/// entry point `main` calls.
pub fn apply(profile: Profile, write_roots: []const [*:0]const u8) Error!void {
    if (profile == .unrestricted) return;
    return switch (builtin.os.tag) {
        .linux => @import("sandbox_linux.zig").apply(write_roots),
        .macos => @import("sandbox_macos.zig").apply(write_roots),
        .openbsd => @import("sandbox_openbsd.zig").apply(write_roots),
        .freebsd => @import("sandbox_freebsd.zig").apply(write_roots),
        .netbsd => @import("sandbox_netbsd.zig").apply(write_roots),
        else => Error.Unsupported,
    };
}

// ============================================================
// Tests
// ============================================================

test "profile names round-trip" {
    try std.testing.expectEqual(Profile.read_only, Profile.fromString("readonly").?);
    try std.testing.expectEqual(Profile.read_only, Profile.fromString("read-only").?);
    try std.testing.expectEqual(Profile.workdir, Profile.fromString("workdir").?);
    try std.testing.expectEqual(Profile.unrestricted, Profile.fromString("none").?);
    try std.testing.expect(Profile.fromString("nonsense") == null);
}

test "unrestricted never fails, even without kernel support" {
    try apply(.unrestricted, &.{});
}

test "backend availability matches target expectations" {
    switch (builtin.os.tag) {
        .linux => {
            // On Linux a kernel without Landlock can still report unavailable;
            // an available kernel must probe positive.
            if (available()) try std.testing.expect(probe() > 0);
        },
        .macos, .openbsd => try std.testing.expect(available()),
        .freebsd, .netbsd => {
            try std.testing.expect(!available());
            try std.testing.expectError(Error.Unsupported, apply(.read_only, &.{}));
            try std.testing.expectError(Error.Unsupported, apply(.workdir, &.{}));
        },
        else => {
            try std.testing.expect(!available());
            try std.testing.expectError(Error.Unsupported, apply(.read_only, &.{}));
        },
    }
}
