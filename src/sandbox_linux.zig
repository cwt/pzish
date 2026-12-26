//! Linux sandbox backend: Landlock (the "unveil" half) + seccomp (the
//! "pledge" half). Applied once at startup while single-threaded; both
//! restrictions are inherited across fork/exec and cannot be lifted.
//!
//! Fail closed: if the kernel lacks Landlock or refuses the ruleset/filter,
//! `apply` returns an error and the caller refuses to run the command.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const seccomp = @import("seccomp.zig");

/// Landlock filesystem access rights, ABI 1 unless noted.
pub const Access = struct {
    pub const execute: u64 = 1 << 0;
    pub const write_file: u64 = 1 << 1;
    pub const read_file: u64 = 1 << 2;
    pub const read_dir: u64 = 1 << 3;
    pub const remove_dir: u64 = 1 << 4;
    pub const remove_file: u64 = 1 << 5;
    pub const make_char: u64 = 1 << 6;
    pub const make_dir: u64 = 1 << 7;
    pub const make_reg: u64 = 1 << 8;
    pub const make_sock: u64 = 1 << 9;
    pub const make_fifo: u64 = 1 << 10;
    pub const make_block: u64 = 1 << 11;
    pub const make_sym: u64 = 1 << 12;
    pub const refer: u64 = 1 << 13; // ABI 2
    pub const truncate: u64 = 1 << 14; // ABI 3
    pub const ioctl_dev: u64 = 1 << 15; // ABI 5

    /// Everything an ABI-1 kernel understands.
    pub const all_v1: u64 = 0x1fff;

    /// Reading and traversing, but changing nothing.
    pub const read_only: u64 = execute | read_file | read_dir;

    /// Everything that mutates the filesystem.
    pub const write_all: u64 = write_file | remove_dir | remove_file |
        make_char | make_dir | make_reg | make_sock | make_fifo |
        make_block | make_sym | refer | truncate | ioctl_dev;
};

/// Character devices a restricted process may still write to. None of them can
/// be used to persist data, which is why granting them does not weaken the
/// profile.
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

/// Highest access bit the running kernel understands, given its ABI version.
/// Requesting a bit the kernel does not know is EINVAL, so the mask matters.
pub fn maskForAbi(abi: i64) u64 {
    var m: u64 = Access.all_v1;
    if (abi >= 2) m |= Access.refer;
    if (abi >= 3) m |= Access.truncate;
    if (abi >= 5) m |= Access.ioctl_dev;
    return m;
}

/// Landlock ABI version, or a negative errno if unsupported.
pub fn probe() i64 {
    if (builtin.os.tag != .linux) return -1;
    const rc = linux.syscall3(.landlock_create_ruleset, 0, 0, 1); // VERSION
    return @bitCast(rc);
}

pub fn available() bool {
    if (builtin.os.tag != .linux) return false;
    if (probe() <= 0) return false;
    // seccomp needs the arch guard; only the two shipped Linux arches are
    // covered. Other arches fail closed instead of installing a partial sandbox.
    return builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64;
}

/// How to interpret the opened path's file type before granting Landlock rights.
const RuleKind = enum {
    /// Grant `allowed` as given (used for "/" read-only traversal).
    any,
    /// Grant only if the resolved inode is a character device (/dev/* sinks).
    /// Symlinks like /dev/stdout -> /proc/self/fd/1 must never grant write_file
    /// on a redirected regular file or directory.
    char_dev,
    /// Directories get the full `allowed`; regular files get only file-valid
    /// bits so --allow-write FILE does not fail EINVAL with directory-only bits.
    dir_or_file,
};

const S_IFMT: u32 = 0o170000;
const S_IFCHR: u32 = 0o020000;
const S_IFDIR: u32 = 0o040000;
const file_valid_bits: u64 = Access.execute | Access.write_file |
    Access.read_file | Access.truncate | Access.ioctl_dev;

/// Add a `path beneath` rule granting `allowed` under `path`.
fn addPathRule(ruleset_fd: i32, path: [*:0]const u8, allowed: u64, kind: RuleKind) error{BadPath}!void {
    // O_PATH is enough: Landlock only needs to identify the directory, and
    // opening with it avoids needing read permission on the path itself.
    //
    // openat, not open: aarch64 (and other newer arches) have no `open`
    // syscall at all, only `openat`. AT_FDCWD makes it resolve `path` relative
    // to the cwd, identical to open. Using `.open` compiled on x86_64 but broke
    // the aarch64 release build.
    const O_PATH = 0o10000000;
    const O_CLOEXEC = 0o2000000;
    const AT_FDCWD: usize = @bitCast(@as(isize, -100));
    const fd_rc = linux.syscall4(.openat, AT_FDCWD, @intFromPtr(path), O_PATH | O_CLOEXEC, 0);
    const fd: i32 = @intCast(@as(isize, @bitCast(fd_rc)));
    if (fd < 0) return error.BadPath;
    defer _ = linux.syscall1(.close, @intCast(fd));

    var effective = allowed;
    if (kind != .any) {
        // statx with AT_EMPTY_PATH on the O_PATH fd: avoids libc struct stat
        // layout differences (Zig 0.16 std.posix.Stat is void on Linux).
        var stx: linux.Statx = std.mem.zeroes(linux.Statx);
        const stx_rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, linux.STATX.BASIC_STATS, &stx);
        if (@as(isize, @bitCast(stx_rc)) < 0) return error.BadPath;
        const mode: u32 = stx.mode & S_IFMT;
        switch (kind) {
            .any => {},
            .char_dev => {
                if (mode != S_IFCHR) return; // fail closed: no rule for non-char devices
            },
            .dir_or_file => {
                if (mode != S_IFDIR) effective &= file_valid_bits;
            },
        }
    }
    if (effective == 0) return;

    // struct landlock_path_beneath_attr is __packed__ in the kernel headers:
    // u64 followed by s32, 12 bytes with no tail padding. A Zig extern struct
    // would pad to 16 and the kernel would reject the size, so it is built by
    // hand.
    var attr: [12]u8 = undefined;
    std.mem.writeInt(u64, attr[0..8], effective, .little);
    std.mem.writeInt(i32, attr[8..12], fd, .little);

    const rc = linux.syscall4(.landlock_add_rule, @intCast(ruleset_fd), 1, // RULE_PATH_BENEATH
        @intFromPtr(&attr), 0);
    if (@as(isize, @bitCast(rc)) != 0) return error.BadPath;
}

pub fn apply(write_roots: []const [*:0]const u8) error{
    Unsupported,
    BadPath,
    RulesetFailed,
    FilterFailed,
    NoNewPrivsFailed,
}!void {
    if (builtin.os.tag != .linux) return error.Unsupported;

    const abi = probe();
    if (abi <= 0) return error.Unsupported;
    const handled = maskForAbi(abi);

    // Only handled_access_fs is declared, and the size is 8, which every ABI
    // accepts. Newer kernels take a larger struct for network and scoping
    // rules; declaring only what is used keeps this working on both.
    var ruleset_attr: [8]u8 = undefined;
    std.mem.writeInt(u64, ruleset_attr[0..8], handled, .little);

    const rs_rc = linux.syscall3(.landlock_create_ruleset, @intFromPtr(&ruleset_attr), 8, 0);
    const ruleset_fd: i32 = @intCast(@as(isize, @bitCast(rs_rc)));
    if (ruleset_fd < 0) return error.RulesetFailed;
    defer _ = linux.syscall1(.close, @intCast(ruleset_fd));

    // Read and execute everywhere. Landlock is deny-by-default over the rights
    // named in `handled`, so granting read beneath "/" and nothing else yields
    // a filesystem that can be read and traversed but not modified.
    try addPathRule(ruleset_fd, "/", Access.read_only & handled, .any);

    // Character-device sinks only: `>/dev/null` is a write, and so are the tty
    // devices every interactive program touches. fstat in addPathRule ensures
    // /dev/stdout & /dev/stderr cannot become a write grant on a regular file
    // or directory redirected onto fd 1/2 at startup.
    for (dev_writable) |dev| {
        addPathRule(ruleset_fd, dev, (Access.write_file | Access.read_file | Access.ioctl_dev) & handled, .char_dev) catch continue;
    }

    // Write roots apply to every restrictive profile: `readonly` plus an
    // explicit root is "read anywhere, write only here". With no roots —
    // plain `readonly` — the loop does nothing and the behaviour is unchanged.
    for (write_roots) |root| {
        try addPathRule(ruleset_fd, root, handled, .dir_or_file);
    }

    // Landlock requires no_new_privs so a restricted process cannot regain
    // authority through a setuid binary.
    const PR_SET_NO_NEW_PRIVS = 38;
    const pr = linux.syscall5(.prctl, PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0);
    if (@as(isize, @bitCast(pr)) != 0) return error.NoNewPrivsFailed;

    const rc = linux.syscall2(.landlock_restrict_self, @intCast(ruleset_fd), 0);
    if (@as(isize, @bitCast(rc)) != 0) return error.RulesetFailed;

    // Second half: the syscall denylist. Apply it after Landlock so the filter
    // need not permit the Landlock syscalls, and while still single-threaded.
    seccomp.apply() catch |err| switch (err) {
        error.Unsupported => return error.Unsupported,
        error.InstallFailed => return error.FilterFailed,
        error.NoNewPrivsFailed => return error.NoNewPrivsFailed,
    };
}

// ============================================================
// Tests
// ============================================================

test "abi mask grows with version and never exceeds it" {
    try std.testing.expectEqual(Access.all_v1, maskForAbi(1));
    try std.testing.expect(maskForAbi(3) & Access.truncate != 0);
    try std.testing.expect(maskForAbi(1) & Access.truncate == 0);
    try std.testing.expect(maskForAbi(5) & Access.ioctl_dev != 0);
    try std.testing.expect(maskForAbi(4) & Access.ioctl_dev == 0);
}

test "read_only and write_all partition the v1 rights" {
    // Every ABI-1 right is either a read/traverse right or a mutation right;
    // if a new bit is added to one set and not the other, this catches it.
    const union_bits = (Access.read_only | Access.write_all) & Access.all_v1;
    try std.testing.expectEqual(Access.all_v1, union_bits);
    try std.testing.expectEqual(@as(u64, 0), Access.read_only & Access.write_all);
}
