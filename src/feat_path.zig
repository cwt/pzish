//! Portable executable-relative feat path discovery.
//!
//! One owner for the shipped system feat root: eval/pzish feat resolution and
//! completion must derive the same `<prefix>/share/pzish/feats` path from the
//! running binary. `std.process.executableDirPath` resolves the executable
//! portably (Linux procfs, macOS `_NSGetExecutablePath`, BSD sysctl) instead of
//! a Linux-only `/proc/self/exe` readlink, and follows symlinks to the real
//! binary so a symlinked install still finds its shipped feats.

const std = @import("std");
const compat = @import("compat.zig");

/// Derive `<prefix>/share/pzish/feats` from the executable directory
/// (`<prefix>/bin`). Split out so the path rule is unit-testable without
/// depending on where the test binary itself lives.
fn featDirFromExeDir(exe_dir: []const u8, out_buf: []u8) ?[]const u8 {
    const prefix = std.fs.path.dirname(exe_dir) orelse return null;
    // dirname("/bin") is "/": avoid producing "//share/pzish/feats" (#188).
    const clean = std.mem.trimEnd(u8, prefix, "/");
    return std.fmt.bufPrint(out_buf, "{s}/share/pzish/feats", .{clean}) catch null;
}

/// The read-only feat set shipped beside the binary:
/// `<prefix>/share/pzish/feats`, e.g. `/usr/bin/pzish` -> `/usr/share/pzish/feats`.
/// Returns null if the executable path or directory layout cannot be resolved
/// (or the result does not fit `out_buf`).
pub fn systemFeatDir(out_buf: []u8) ?[]const u8 {
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = std.process.executableDirPath(compat.io(), &dir_buf) catch return null;
    return featDirFromExeDir(dir_buf[0..n], out_buf);
}

test "systemFeatDir path derivation" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(
        "/usr/share/pzish/feats",
        featDirFromExeDir("/usr/bin", &buf) orelse return error.TestUnexpectedResult,
    );
    try std.testing.expect(featDirFromExeDir("/", &buf) == null);
    try std.testing.expect(featDirFromExeDir("", &buf) == null);
    var tiny: [8]u8 = undefined;
    try std.testing.expect(featDirFromExeDir("/usr/bin", &tiny) == null);

    var full: [std.fs.max_path_bytes]u8 = undefined;
    const got = systemFeatDir(&full) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.endsWith(u8, got, "/share/pzish/feats"));
}

test "featDirFromExeDir avoids double slash for root prefix (#188)" {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("/share/pzish/feats", featDirFromExeDir("/bin", &buf).?);
    try std.testing.expectEqualStrings("/usr/share/pzish/feats", featDirFromExeDir("/usr/bin", &buf).?);
}
