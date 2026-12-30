//! Zig 0.16/0.17 compatibility layer.
//!
//! Zig moved file/dir APIs behind an explicit `std.Io` parameter and removed
//! most process-level functions from `std.posix`. pzish is a synchronous POSIX
//! shell that does raw fd work for job control, so:
//!
//! - `compat.io()` exposes one global `std.Io` for the whole process,
//!   wired from `std.process.Init` in main (`std.testing.io` in unit tests,
//!   lazy `Io.Threaded` fallback for pre-init paths).
//! - `compat.posix` re-exports what survives in `std.posix` and lifts the
//!   removed functions from the 0.15.2 stdlib (libc-backed, with Linux
//!   raw-syscall fast paths where the platform supports them), keeping the
//!   old error-union signatures so call sites stay unchanged.

const std = @import("std");
const builtin = @import("builtin");
const mem = std.mem;

/// Canonical optimize-mode label normalized across Zig 0.16 and 0.17 by enum
/// ordinal (`Debug`, `ReleaseSafe`, `ReleaseFast`, `ReleaseSmall`).
pub const optimize_mode_name: []const u8 = switch (@intFromEnum(builtin.mode)) {
    0 => "Debug",
    1 => "ReleaseSafe",
    2 => "ReleaseFast",
    3 => "ReleaseSmall",
};

// ---------------------------------------------------------------------------
// Global Io
// ---------------------------------------------------------------------------

var io_instance: std.Io = undefined;
var io_initialized = false;
var threaded_fallback: std.Io.Threaded = undefined;

/// Called once from main() with std.process.Init.io before anything else runs.
pub fn setIo(io_: std.Io) void {
    io_instance = io_;
    io_initialized = true;
}

/// Global Io accessor. Uses std.testing.io in unit tests; lazy Threaded
/// fallback covers any code path that runs before main calls setIo().
pub fn io() std.Io {
    // The test runner's Io carries argv0/environ, which OpenBSD's
    // processExecutablePath needs; the lazy fallback below has neither.
    if (builtin.is_test) return std.testing.io;
    if (!io_initialized) {
        threaded_fallback = std.Io.Threaded.init_single_threaded;
        io_instance = threaded_fallback.io();
        io_initialized = true;
    }
    return io_instance;
}

// ---------------------------------------------------------------------------
// Time (std.time.timestamp/milliTimestamp/nanoTimestamp, Thread.sleep, Timer
// were removed in 0.16 — clocks now live behind Io)
// ---------------------------------------------------------------------------

fn nowNs(clock: std.Io.Clock) i96 {
    return std.Io.Clock.now(clock, io()).nanoseconds;
}

/// std.time.timestamp() — seconds since epoch.
pub fn timestamp() i64 {
    return @intCast(@divFloor(nowNs(.real), std.time.ns_per_s));
}

/// `ru_maxrss` is bytes on Darwin and KiB on Linux/BSD; always return KiB (#162).
pub fn maxRssKb(ru: posix.rusage) i64 {
    if (builtin.os.tag.isDarwin()) return @divTrunc(ru.maxrss, 1024);
    return ru.maxrss;
}

/// std.time.milliTimestamp().
pub fn milliTimestamp() i64 {
    return @intCast(@divFloor(nowNs(.real), std.time.ns_per_ms));
}

/// Monotonic milliseconds for elapsed durations (unaffected by clock steps).
pub fn monotonicMs() i64 {
    return @intCast(@divFloor(nowNs(.awake), std.time.ns_per_ms));
}

/// Monotonic nanoseconds for high-resolution elapsed timing.
pub fn monotonicNs() i128 {
    return @intCast(nowNs(.awake));
}

/// std.time.nanoTimestamp().
pub fn nanoTimestamp() i128 {
    return @intCast(nowNs(.real));
}

/// std.Thread.sleep(ns).
pub fn sleep(ns: u64) void {
    const dur: std.Io.Clock.Duration = .{
        .raw = .fromNanoseconds(@intCast(ns)),
        .clock = .awake,
    };
    dur.sleep(io()) catch {};
}

// ---------------------------------------------------------------------------
// 0.15 File.readAll / File.writeAll replacements (sequential, work on pipes
// and regular files alike)
// ---------------------------------------------------------------------------

/// Sequential read until buffer full or EOF; returns bytes read.
pub fn readAll(file: std.Io.File, buf: []u8) !usize {
    var n: usize = 0;
    while (n < buf.len) {
        const r = file.readStreaming(io(), &.{buf[n..]}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (r == 0) break;
        n += r;
    }
    return n;
}

/// Sequential write of all bytes.
pub fn writeAll(file: std.Io.File, bytes: []const u8) !void {
    return file.writeStreamingAll(io(), bytes);
}

// ---------------------------------------------------------------------------
// Env access (std.posix.getenv / std.process.getEnvVarOwned replacements)
// ---------------------------------------------------------------------------

pub const GetEnvVarOwnedError = error{ OutOfMemory, EnvironmentVariableNotFound, InvalidWtf8 };

pub fn getEnvVarOwned(allocator: mem.Allocator, key: []const u8) GetEnvVarOwnedError![]u8 {
    const v = posix.getenv(key) orelse return error.EnvironmentVariableNotFound;
    return allocator.dupe(u8, v);
}

// ---------------------------------------------------------------------------
// posix compatibility namespace
// ---------------------------------------------------------------------------

pub const posix = struct {
    // This namespace is the single owner of platform shims. Direct libc calls
    // are deliberate where Zig 0.16/0.17 lacks a portable std/posix wrapper:
    // environ, mkfifo, getsid, getpgid, fsync, mkdir, getpwnam, wait4/rusage,
    // exit, getcwd/_errno (pointer-return API), lseek (non-Linux), and
    // fstat/fstatat on non-Linux targets.
    const system = std.c;

    // --- re-exports still present in 0.16 std.posix ---
    pub const fd_t = std.posix.fd_t;
    pub const pid_t = std.posix.pid_t;
    pub const mode_t = std.posix.mode_t;
    pub const O = std.posix.O;
    pub const F = system.F;
    pub const FD_CLOEXEC = system.FD_CLOEXEC;
    pub const SIG = std.posix.SIG;
    // Zig 0.16/0.17's std.c.W for NetBSD uses the wait *option* bit
    // (`UNTRACED == 2`) where the wait *status* sentinel (`_WSTOPPED == 0177`)
    // belongs, so a child killed by SIGINT(2) is misread as stopped and
    // reports 128 instead of 130. Keep the target's own W elsewhere; this
    // NetBSD table follows sys/wait.h.
    pub const W = if (builtin.os.tag == .netbsd) struct {
        pub const NOHANG = 0x00000001;
        pub const UNTRACED = 0x00000002;

        pub fn EXITSTATUS(s: u32) u8 {
            return @as(u8, @intCast((s >> 8) & 0xff));
        }
        pub fn TERMSIG(s: u32) SIG {
            return std.enums.fromInt(SIG, s & 0x7f) orelse .HUP;
        }
        pub fn STOPSIG(s: u32) SIG {
            return std.enums.fromInt(SIG, EXITSTATUS(s)) orelse .HUP;
        }
        pub fn IFEXITED(s: u32) bool {
            return (s & 0x7f) == 0;
        }
        pub fn IFCONTINUED(s: u32) bool {
            return s == 0xffff;
        }
        pub fn IFSTOPPED(s: u32) bool {
            return (s & 0x7f) == 0x7f and !IFCONTINUED(s);
        }
        pub fn IFSIGNALED(s: u32) bool {
            return !IFSTOPPED(s) and !IFCONTINUED(s) and !IFEXITED(s);
        }
    } else std.posix.W;
    pub const POLL = std.posix.POLL;
    pub const pollfd = std.posix.pollfd;
    pub const poll = std.posix.poll;
    /// One raw libc poll() call: returns the ready count, 0 on timeout, or -1
    /// (including EINTR) so callers can decide whether to retry.
    pub fn pollRaw(fds: []pollfd, timeout_ms: i32) i32 {
        return system.poll(fds.ptr, @intCast(fds.len), timeout_ms);
    }
    pub const sigset_t = std.posix.sigset_t;
    pub const Sigaction = std.posix.Sigaction;
    pub const sigaction = std.posix.sigaction;
    pub const sigprocmask = std.posix.sigprocmask;
    pub const sigemptyset = std.posix.sigemptyset;
    pub const termios = std.posix.termios;
    // `std.posix.V` (std.c.V) has no DragonFly arm in Zig 0.16/0.17 and
    // resolves to void there; DragonFly's <sys/_termios.h> defines VMIN=16
    // and VTIME=17 (same positions as FreeBSD/OpenBSD).
    pub const VMIN: usize = if (builtin.os.tag == .dragonfly) 16 else @intFromEnum(std.posix.V.MIN);
    pub const VTIME: usize = if (builtin.os.tag == .dragonfly) 17 else @intFromEnum(std.posix.V.TIME);
    // Terminal attributes: raw TCGETS/TCSETS ioctls on Linux (never glibc), libc tcgetattr/tcsetattr elsewhere.
    // Zig 0.17's std.c.termios on Linux is the 44-byte *kernel* struct, but
    // glibc's tcgetattr fills its own 60-byte struct termios: linking libc
    // and calling it smashed the caller's stack (the interactive shell died
    // with SIGILL at startup). The ioctls take exactly the kernel layout that
    // std.os.linux.termios declares, on 0.16 and 0.17 alike.
    comptime {
        if (builtin.os.tag == .linux) {
            std.debug.assert(std.posix.termios == std.os.linux.termios);
        }
    }

    pub fn tcgetattr(handle: fd_t) std.posix.TermiosGetError!std.posix.termios {
        if (builtin.os.tag != .linux) {
            // libc directly: Zig std.posix maps only ENOTTY, but macOS returns
            // ENODEV for tcgetattr(/dev/null), which std turns into Unexpected.
            // Both mean "not a terminal" for our callers.
            while (true) {
                var term: termios = undefined;
                switch (errno(system.tcgetattr(handle, &term))) {
                    .SUCCESS => return term,
                    .INTR => continue,
                    .NOTTY, .NODEV, .BADF, .OPNOTSUPP => return error.NotATerminal,
                    else => |err| return std.posix.unexpectedErrno(err),
                }
            }
        }
        const linux = std.os.linux;
        while (true) {
            var term: linux.termios = undefined;
            switch (linux.errno(linux.tcgetattr(handle, &term))) {
                .SUCCESS => return term,
                .INTR => continue,
                // A closed fd is not a terminal; fail like one instead of
                // tripping std's `unreachable`.
                .NOTTY, .BADF => return error.NotATerminal,
                else => |err| return std.posix.unexpectedErrno(err),
            }
        }
    }

    pub fn tcsetattr(handle: fd_t, optional_action: std.posix.TCSA, termios_p: std.posix.termios) std.posix.TermiosSetError!void {
        if (builtin.os.tag != .linux) {
            while (true) {
                switch (errno(system.tcsetattr(handle, optional_action, &termios_p))) {
                    .SUCCESS => return,
                    .INTR => continue,
                    .NOTTY, .NODEV, .BADF, .OPNOTSUPP => return error.NotATerminal,
                    .IO => return error.ProcessOrphaned,
                    else => |err| return std.posix.unexpectedErrno(err),
                }
            }
        }
        const linux = std.os.linux;
        const action: linux.TCSA = optional_action;
        while (true) {
            switch (linux.errno(linux.tcsetattr(handle, action, &termios_p))) {
                .SUCCESS => return,
                .INTR => continue,
                .NOTTY, .BADF => return error.NotATerminal,
                .IO => return error.ProcessOrphaned,
                else => |err| return std.posix.unexpectedErrno(err),
            }
        }
    }
    /// libc `ioctl(int, unsigned long, ...)` with the true unsigned request
    /// type and variadic third argument. Zig's std.c declares `c_int`, which
    /// would sign-extend 0x80047476 on 64-bit ABIs (#162); a non-variadic 3-arg
    /// extern passed the arg pointer wrongly on macOS arm64/Darwin 27 (EFAULT
    /// for TIOCSPGRP in #190, garbage winsize for TIOCGWINSZ), so declare
    /// ioctl variadic like libc does.
    pub const libcIoctl = @extern(*const fn (c_int, c_ulong, ...) callconv(.c) c_int, .{ .name = "ioctl" });

    pub const tcgetpgrp = std.posix.tcgetpgrp;
    pub const tcsetpgrp = std.posix.tcsetpgrp;
    pub const TermioSetPgrpError = std.posix.TermioSetPgrpError;
    pub const T = std.posix.T;
    pub const V = std.posix.V;
    pub const winsize = std.posix.winsize;
    /// Query terminal dimensions through the target's TIOCGWINSZ ioctl table.
    pub fn ioctlWinsize(fd: fd_t) ?winsize {
        var ws: winsize = undefined;
        if (libcIoctl(fd, @intCast(T.IOCGWINSZ), &ws) != 0) return null;
        return ws;
    }
    pub const timeval = std.posix.timeval;
    pub const STDIN_FILENO = std.posix.STDIN_FILENO;
    pub const STDOUT_FILENO = std.posix.STDOUT_FILENO;
    pub const STDERR_FILENO = std.posix.STDERR_FILENO;
    pub const PATH_MAX = std.posix.PATH_MAX;
    pub const HOST_NAME_MAX = std.posix.HOST_NAME_MAX;
    pub const gethostname = std.posix.gethostname;
    pub const kill = std.posix.kill;
    pub const read = std.posix.read;
    pub const errno = std.posix.errno;
    pub const unexpectedErrno = std.posix.unexpectedErrno;
    pub const E = std.posix.E;
    pub const ReadError = std.posix.ReadError;

    /// The process environment block. Callers outside this file use this
    /// accessor instead of naming `std.c.environ` directly.
    pub fn environ() [*:null]const ?[*:0]const u8 {
        return @ptrCast(system.environ);
    }

    /// POSIX getsid(2) — session id of `pid` (0 = calling process). Zig
    /// 0.16/0.17 do not expose a std.c binding for it on every target, so the
    /// libc symbol lives here, where platform shims belong.
    pub extern "c" fn getsid(pid: pid_t) pid_t;

    /// macOS Seatbelt entry points (libSystem). Declared here like every other
    /// platform shim; only referenced by src/sandbox_macos.zig on macOS.
    pub extern "c" fn sandbox_init(profile: [*:0]const u8, flags: u64, errorbuf: *?[*:0]u8) c_int;
    pub extern "c" fn sandbox_free_error(errorbuf: [*:0]u8) void;

    /// OpenBSD pledge(2)/unveil(2). Declared here like every other platform
    /// shim; only referenced by src/sandbox_openbsd.zig on OpenBSD.
    pub extern "c" fn unveil(path: ?[*:0]const u8, permissions: ?[*:0]const u8) c_int;
    pub extern "c" fn pledge(promises: [*:0]const u8, execpromises: ?[*:0]const u8) c_int;

    /// True if `pid` currently exists. signal 0 performs existence/permission
    /// checking without delivering a signal: success or EPERM (exists, not
    /// ours) means alive; ESRCH (or any other error) means gone.
    const libc_kill = @extern(*const fn (c_int, c_int) callconv(.c) c_int, .{ .name = "kill" });
    pub fn pidAlive(pid: pid_t) bool {
        // Signal 0 is a liveness probe, not a valid SIG enum value in Zig 0.17.
        // errno() expects a -1 syscall return, NOT an errno value (#252).
        const rc = libc_kill(pid, 0);
        return rc == 0 or (rc < 0 and std.c._errno().* == @intFromEnum(std.posix.E.PERM));
    }

    /// Flush `fd` to storage. std.posix has no fsync binding in 0.16/0.17;
    /// libc fsync(3) is the portable call and lives here as a deliberate shim.
    pub fn fsync(fd: fd_t) void {
        _ = system.fsync(fd);
    }

    /// Process file-creation mask (umask(2)); the argument/return type is the
    /// platform mode_t so macOS/BSD u16 ABIs stay correct (#275).
    pub fn umask(mode: std.c.mode_t) std.c.mode_t {
        return std.c.umask(mode);
    }

    /// Create a directory with mode `mode` (mkdir(2)); existing directories and
    /// other failures return false, matching the ignored-result call sites.
    pub fn mkdir(pathz: [*:0]const u8, mode: mode_t) bool {
        return system.mkdir(pathz, mode) == 0;
    }

    /// Home directory for `name` from getpwnam(3). Wrapped here so callers
    /// never touch std.c.passwd/getpwnam directly (std.c.getpwnam is the
    /// portable libc binding shared by Zig 0.16/0.17).
    pub fn homeDirForUser(name: [*:0]const u8) ?[:0]const u8 {
        const pw = system.getpwnam(name) orelse return null;
        const dir = pw.dir orelse return null;
        return mem.sliceTo(dir, 0);
    }

    // --- lifted from zig 0.15.2 std.posix (libc-backed, with Linux raw-syscall paths) ---

    pub fn getenv(key: []const u8) ?[:0]const u8 {
        if (mem.indexOfScalar(u8, key, '=') != null) return null;
        var ptr = std.c.environ;
        while (ptr[0]) |line| : (ptr += 1) {
            var line_i: usize = 0;
            while (line[line_i] != 0) : (line_i += 1) {
                if (line_i == key.len) break;
                if (line[line_i] != key[line_i]) break;
            }
            if ((line_i != key.len) or (line[line_i] != '=')) continue;
            return mem.sliceTo(line + line_i + 1, 0);
        }
        return null;
    }

    pub fn getenvZ(key: [*:0]const u8) ?[:0]const u8 {
        const value = system.getenv(key) orelse return null;
        return mem.sliceTo(value, 0);
    }

    pub fn close(fd: fd_t) void {
        // EBADF can occur from a racing close; close errors never abort the shell.
        _ = system.close(fd);
    }

    /// Reposition the file offset. `whence` is SEEK_SET(0)/CUR(1)/END(2).
    /// Returns the resulting offset. Used to rewind a capture temp file after
    /// a command has written to it, before reading it back.
    pub fn lseek(fd: fd_t, offset: i64, whence: u32) !i64 {
        if (builtin.os.tag == .linux) {
            const rc = std.os.linux.lseek(fd, offset, whence);
            if (@as(isize, @bitCast(rc)) < 0) return error.SeekFailed;
            return @intCast(rc);
        } else {
            const rc = std.c.lseek(fd, @intCast(offset), @intCast(whence));
            if (rc < 0) return error.SeekFailed;
            return @intCast(rc);
        }
    }

    pub fn dup2(old_fd: fd_t, new_fd: fd_t) !void {
        while (true) {
            switch (errno(system.dup2(old_fd, new_fd))) {
                .SUCCESS => return,
                .BUSY, .INTR => continue,
                .MFILE => return error.ProcessFdQuotaExceeded,
                // A user redirect supplies these fds — `echo hi >&9` dup2s a fd
                // that was never opened (EBADF), and `n>&m` can pass a bad/large
                // fd (EINVAL). These are user error, NOT a shell bug: return an
                // error so the redirect fails cleanly instead of aborting the
                // whole shell on `unreachable`.
                .INVAL, .BADF => return error.BadFileDescriptor,
                else => |err| return unexpectedErrno(err),
            }
        }
    }

    pub const WriteError = error{
        DiskQuota,
        FileTooBig,
        InputOutput,
        NoSpaceLeft,
        DeviceBusy,
        InvalidArgument,
        AccessDenied,
        PermissionDenied,
        BrokenPipe,
        SystemResources,
        OperationAborted,
        NotOpenForWriting,
        LockViolation,
        WouldBlock,
        ConnectionResetByPeer,
        ProcessNotFound,
        NoDevice,
        MessageTooBig,
        Unexpected,
    };

    pub fn write(fd: fd_t, bytes: []const u8) WriteError!usize {
        if (bytes.len == 0) return 0;
        while (true) {
            const rc = system.write(fd, bytes.ptr, @min(bytes.len, std.math.maxInt(isize)));
            switch (errno(rc)) {
                .SUCCESS => return @intCast(rc),
                .INTR => continue,
                .INVAL => return error.InvalidArgument,
                .FAULT => unreachable,
                .AGAIN => return error.WouldBlock,
                .BADF => return error.NotOpenForWriting,
                .DESTADDRREQ => unreachable,
                .DQUOT => return error.DiskQuota,
                .FBIG => return error.FileTooBig,
                .IO => return error.InputOutput,
                .NOSPC => return error.NoSpaceLeft,
                .ACCES => return error.AccessDenied,
                .PERM => return error.PermissionDenied,
                .PIPE => return error.BrokenPipe,
                .NXIO => return error.NoDevice,
                .NODEV => return error.NoDevice,
                .SRCH => return error.ProcessNotFound,
                .CONNRESET => return error.ConnectionResetByPeer,
                .BUSY => return error.DeviceBusy,
                else => |err| return unexpectedErrno(err),
            }
        }
    }

    pub const OpenError = error{
        AccessDenied,
        PermissionDenied,
        FileTooBig,
        IsDir,
        SymLinkLoop,
        ProcessFdQuotaExceeded,
        NameTooLong,
        SystemFdQuotaExceeded,
        NoDevice,
        FileNotFound,
        ProcessNotFound,
        SystemResources,
        NoSpaceLeft,
        NotDir,
        PathAlreadyExists,
        DeviceBusy,
        BadPathName,
        Unexpected,
    };

    pub fn open(file_path: []const u8, flags: O, perm: mode_t) OpenError!fd_t {
        const file_path_c = toPosixPath(file_path) catch return error.NameTooLong;
        return openZ(&file_path_c, flags, perm);
    }

    pub fn openZ(file_path: [*:0]const u8, flags: O, perm: mode_t) OpenError!fd_t {
        while (true) {
            const rc = system.open(file_path, flags, perm);
            switch (errno(rc)) {
                .SUCCESS => return @intCast(rc),
                .INTR => continue,
                .FAULT => unreachable,
                .INVAL => return error.BadPathName,
                .ACCES => return error.AccessDenied,
                .FBIG => return error.FileTooBig,
                .OVERFLOW => return error.FileTooBig,
                .ISDIR => return error.IsDir,
                .LOOP => return error.SymLinkLoop,
                .MFILE => return error.ProcessFdQuotaExceeded,
                .NAMETOOLONG => return error.NameTooLong,
                .NFILE => return error.SystemFdQuotaExceeded,
                .NXIO => return error.NoDevice,
                .NODEV => return error.NoDevice,
                .NOENT => return error.FileNotFound,
                .SRCH => return error.ProcessNotFound,
                .NOMEM => return error.SystemResources,
                .NOSPC => return error.NoSpaceLeft,
                .NOTDIR => return error.NotDir,
                .PERM => return error.PermissionDenied,
                .EXIST => return error.PathAlreadyExists,
                .BUSY => return error.DeviceBusy,
                else => |err| return unexpectedErrno(err),
            }
        }
    }

    pub const PipeError = error{
        SystemFdQuotaExceeded,
        ProcessFdQuotaExceeded,
        Unexpected,
    };

    pub fn pipe() PipeError![2]fd_t {
        var fds: [2]fd_t = undefined;
        switch (errno(system.pipe(&fds))) {
            .SUCCESS => return fds,
            .INVAL => unreachable,
            .FAULT => unreachable,
            .NFILE => return error.SystemFdQuotaExceeded,
            .MFILE => return error.ProcessFdQuotaExceeded,
            else => |err| return unexpectedErrno(err),
        }
    }

    const mkfifo_libc = struct {
        extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
    };

    /// Create a FIFO (mkfifo(3)); portable POSIX wrapper around libc.
    pub fn mkfifo(path: [*:0]const u8, mode: mode_t) bool {
        return mkfifo_libc.mkfifo(path, mode) == 0;
    }

    pub const FcntlError = error{
        BadFileDescriptor,
        InvalidArgument,
        NotDirectory,
        Locked,
        FileBusy,
        PermissionDenied,
        ProcessFdQuotaExceeded,
        DeadLock,
        LockedRegionLimitExceeded,
        Unexpected,
    };

    /// Set O_NONBLOCK on `fd`, ignoring failures. Shared by session/trace (#284).
    pub fn setNonblock(fd: fd_t) void {
        const flags = fcntl(fd, @intCast(F.GETFL), 0) catch return;
        const nb: usize = @as(u32, @bitCast(O{ .NONBLOCK = true }));
        _ = fcntl(fd, @intCast(F.SETFL), flags | nb) catch {};
    }

    pub fn fcntl(fd: fd_t, cmd: i32, arg: usize) FcntlError!usize {
        while (true) {
            const rc = system.fcntl(fd, cmd, arg);
            switch (errno(rc)) {
                .SUCCESS => return @intCast(rc),
                .INTR => continue,
                .AGAIN, .ACCES => return error.Locked,
                .BADF => return error.BadFileDescriptor,
                .BUSY => return error.FileBusy,
                .INVAL => return error.InvalidArgument,
                .PERM => return error.PermissionDenied,
                .MFILE => return error.ProcessFdQuotaExceeded,
                .NOTDIR => return error.NotDirectory,
                .DEADLK => return error.DeadLock,
                .NOLCK => return error.LockedRegionLimitExceeded,
                else => |err| return unexpectedErrno(err),
            }
        }
    }

    /// Mark `fd` close-on-exec (FD_CLOEXEC).
    pub fn setCloexec(fd: fd_t) FcntlError!void {
        _ = try fcntl(fd, @intCast(system.F.SETFD), @intCast(system.FD_CLOEXEC));
    }

    /// Duplicate `fd` to a descriptor >= 10 with close-on-exec set.
    ///
    /// Used for the shell's internal fd bookkeeping (redirect backups, capture
    /// backups, the trace channel): user redirects can only target fds 0-9, so
    /// a backup parked at >=10 can never be clobbered by `3>file`, and CLOEXEC
    /// keeps it from leaking into any child the shell execs.
    pub fn dupHighCloexec(fd: fd_t) FcntlError!fd_t {
        if (@hasDecl(system.F, "DUPFD_CLOEXEC")) {
            return @intCast(try fcntl(fd, @intCast(system.F.DUPFD_CLOEXEC), 10));
        }
        // POSIX fallback when a target's libc lacks F_DUPFD_CLOEXEC.
        const copy = try fcntl(fd, @intCast(system.F.DUPFD), 10);
        const copy_fd: fd_t = @intCast(copy);
        setCloexec(copy_fd) catch |err| {
            close(copy_fd);
            return err;
        };
        return copy_fd;
    }

    pub const FStatError = error{ SystemResources, AccessDenied, BadFileDescriptor, Unexpected };

    /// The subset of stat(2) the shell's file-test operators need, in a shape
    /// that does not depend on the platform's struct layout.
    ///
    /// Necessary because the two sides disagree: 0.16 dropped std.posix.Stat on
    /// linux in favour of statx, while statx does not exist anywhere else.
    /// Callers ([ -O ], [ -G ], [ -ef ], [ -nt ], [ -ot ], [ -L ]) should not
    /// have to care which one they are compiled against.
    pub const FileStat = struct {
        dev: u64,
        ino: u64,
        uid: u32,
        gid: u32,
        mode: u32,
        mtime_ns: i128,
    };

    /// Convert an integer stat field to u64 without assuming it is signed or
    /// unsigned on the target: FreeBSD/NetBSD make dev_t/ino_t unsigned while
    /// Darwin's dev_t is a signed i32. Bit-preserving conversion for signed
    /// fields keeps -ef comparisons consistent even if the high bit is set.
    fn toU64(value: anytype) u64 {
        const ValueT = @TypeOf(value);
        return switch (@typeInfo(ValueT).int.signedness) {
            .signed => @as(u64, @bitCast(@as(i64, @intCast(value)))),
            .unsigned => @as(u64, @intCast(value)),
        };
    }

    fn fileStatFromStatx(st: anytype) FileStat {
        return .{
            // statx splits the device into major/minor; recombine so the
            // field means the same thing as st_dev does elsewhere.
            .dev = (@as(u64, st.dev_major) << 32) | @as(u64, st.dev_minor),
            .ino = st.ino,
            .uid = st.uid,
            .gid = st.gid,
            .mode = st.mode,
            .mtime_ns = @as(i128, st.mtime.sec) * std.time.ns_per_s + @as(i128, st.mtime.nsec),
        };
    }

    fn fileStatFromLibc(st: anytype) FileStat {
        const ts = st.mtime();
        return .{
            .dev = toU64(st.dev),
            .ino = toU64(st.ino),
            .uid = @intCast(st.uid),
            .gid = @intCast(st.gid),
            .mode = @intCast(st.mode),
            .mtime_ns = @as(i128, ts.sec) * std.time.ns_per_s + @as(i128, ts.nsec),
        };
    }

    pub fn fstat(fd: fd_t) FStatError!FileStat {
        if (builtin.os.tag == .linux) {
            const linux = std.os.linux;
            var stat = mem.zeroes(linux.Statx);
            switch (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, linux.STATX.BASIC_STATS, &stat))) {
                .SUCCESS => return fileStatFromStatx(&stat),
                .INVAL => unreachable,
                // Not "always a race condition": fstat on a descriptor that was
                // never opened is how you *probe* for one, which is exactly what
                // the session trace does for fd 3. Asserting here turned "no
                // harness attached" into a panic on every plain `pzish -c`.
                .BADF => return error.BadFileDescriptor,
                .NOMEM => return error.SystemResources,
                .ACCES => return error.AccessDenied,
                else => |err| return unexpectedErrno(err),
            }
        } else {
            var stat = mem.zeroes(system.Stat);
            switch (std.posix.errno(system.fstat(fd, &stat))) {
                .SUCCESS => return fileStatFromLibc(&stat),
                .BADF => return error.BadFileDescriptor,
                .NOMEM => return error.SystemResources,
                .ACCES => return error.AccessDenied,
                else => |err| return unexpectedErrno(err),
            }
        }
    }

    pub fn isatty(handle: fd_t) bool {
        return system.isatty(handle) != 0;
    }

    /// stat a path. `follow` = false is lstat (do not follow symlinks).
    /// Returns null when the path cannot be stat'd, for any reason.
    pub fn statPath(pathz: [*:0]const u8, follow: bool) ?FileStat {
        if (builtin.os.tag == .linux) {
            const linux = std.os.linux;
            var st: linux.Statx = undefined;
            const mask: linux.STATX = .{ .TYPE = true, .MODE = true, .UID = true, .GID = true, .INO = true, .MTIME = true };
            const flags: u32 = if (follow) 0 else linux.AT.SYMLINK_NOFOLLOW;
            if (linux.statx(linux.AT.FDCWD, pathz, flags, mask, &st) != 0) return null;
            return fileStatFromStatx(&st);
        } else {
            // Use Zig's target-aware libc binding: on Darwin x86_64 this is
            // fstatat$INODE64 on Darwin, and plain fstatat on NetBSD
            // (Zig 0.16 maps NetBSD fstat to __fstat50), so the kernel fills
            // the struct layout Zig declares. AT_FDCWD/AT_SYMLINK_NOFOLLOW
            // come from the target's table, not a Linux number.
            var cst: system.Stat = undefined;
            const flags: u32 = if (follow) 0 else @intCast(system.AT.SYMLINK_NOFOLLOW);
            if (system.fstatat(system.AT.FDCWD, pathz, &cst, flags) != 0) return null;
            return fileStatFromLibc(&cst);
        }
    }

    /// True when `pathz` resolves to the same directory as ".".
    pub fn pathIsCwd(pathz: [*:0]const u8) bool {
        const ps = statPath(pathz, true) orelse return false;
        const dot = statPath(".", true) orelse return false;
        return ps.dev == dot.dev and ps.ino == dot.ino;
    }

    pub fn getpid() pid_t {
        return system.getpid();
    }

    /// PID file descriptor for child-exit polling on Linux; -1 elsewhere so
    /// callers fall back to waitpid without issuing a Linux-only syscall.
    pub fn pidfdOpen(pid: pid_t) fd_t {
        if (builtin.os.tag != .linux) return -1;
        // Test seam: force the non-pidfd fallback on Linux so the async
        // session host's degraded path is exercised in CI without a macOS/BSD
        // runner. Disabling an optimization never weakens isolation.
        if (getenv("ZISH_NO_PIDFD")) |v| {
            if (mem.eql(u8, v, "1")) return -1;
        }
        const rc = std.os.linux.pidfd_open(pid, 0);
        const signed: isize = @bitCast(rc);
        if (signed < 0) return -1;
        return @intCast(rc);
    }

    /// Fill `buf` with cryptographically-strong random bytes. Used to make
    /// temp-file names unguessable so an attacker cannot pre-create or
    /// pre-symlink one (the security against a symlink clobber comes from
    /// O_EXCL; this closes the pre-creation DoS and any guessing). Best-effort:
    /// on failure the buffer is left as-is, and the O_EXCL create still fails
    /// closed on a collision.
    pub fn randomBytes(buf: []u8) void {
        @memset(buf, 0); // callers pass undefined stack arrays; never leak them (#252)
        if (builtin.os.tag == .linux) {
            var off: usize = 0;
            while (off < buf.len) {
                const rc = std.os.linux.getrandom(buf[off..].ptr, buf.len - off, 0);
                const n: isize = @bitCast(rc);
                if (n == -@as(isize, @intFromEnum(std.os.linux.E.INTR))) continue; // retry EINTR
                if (n <= 0) {
                    io().random(buf); // fall back to std.Io entropy source
                    return;
                }
                off += @intCast(n);
            }
        } else {
            io().random(buf);
        }
    }

    // libc-backed and therefore portable. A raw `syscall1(.getpgid, 0)` compiles
    // for any target but emits a Linux syscall, so it is wrong at runtime
    // everywhere else rather than failing to build.

    // Zig 0.16/0.17 std.c has no getpgid binding on every target, so declare
    // the libc symbol here. Going through libc rather than a raw syscall is
    // what makes it portable: a std.os.linux.syscall1 compiles for any target
    // but emits a Linux syscall, so it is silently wrong elsewhere instead of
    // failing to build.
    extern "c" fn getpgid(pid: pid_t) pid_t;

    /// rusage layout for wait4 on this target; std.c handles NetBSD's
    /// __wait450 symbol and Darwin's struct layout.
    pub const rusage = system.rusage;

    pub fn getProcessGroup(pid: pid_t) pid_t {
        return getpgid(pid);
    }

    pub fn getuid() std.posix.uid_t {
        return system.getuid();
    }

    pub fn geteuid() std.posix.uid_t {
        return system.geteuid();
    }

    pub fn getppid() std.posix.pid_t {
        return std.c.getppid();
    }

    pub fn getegid() std.posix.gid_t {
        return system.getegid();
    }

    /// waitpidRusage shares waitpid's EINTR retry policy and result shape.
    pub fn waitpidRusage(pid: pid_t, flags: u32, usage: ?*rusage) WaitPidResult {
        var status: u32 = 0;
        while (true) {
            const rc = system.wait4(pid, @ptrCast(&status), @intCast(flags), usage);
            switch (errno(rc)) {
                .SUCCESS => return .{ .pid = @intCast(rc), .status = status },
                .INTR => continue,
                .CHILD => return .{ .pid = -1, .status = 0 },
                else => return .{ .pid = -1, .status = 0 },
            }
        }
    }

    pub fn exit(status: u8) noreturn {
        std.c.exit(status);
    }

    pub const ForkError = error{ SystemResources, Unexpected };

    pub fn fork() ForkError!pid_t {
        const rc = system.fork();
        switch (errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .AGAIN => return error.SystemResources,
            .NOMEM => return error.SystemResources,
            else => |err| return unexpectedErrno(err),
        }
    }

    pub const WaitPidResult = struct {
        pid: pid_t,
        status: u32,
    };

    pub fn waitpid(pid: pid_t, flags: u32) WaitPidResult {
        // POSIX does not write `status` when WNOHANG finds a running child;
        // initialize it so callers never read uninitialized stack memory (#162).
        var status: c_int = 0;
        while (true) {
            const rc = system.waitpid(pid, &status, @intCast(flags));
            switch (errno(rc)) {
                .SUCCESS => return .{ .pid = @intCast(rc), .status = @bitCast(status) },
                .INTR => continue,
                // No (more) children. Callers signal this via pid <= 0 (e.g. the
                // `wait` builtin's reap loop); crashing here aborted the whole
                // shell on `sleep 0.1 & wait`.
                .CHILD => return .{ .pid = -1, .status = 0 },
                .INVAL => unreachable, // invalid flags (we only pass 0 / NOHANG / UNTRACED)
                else => return .{ .pid = -1, .status = 0 },
            }
        }
    }

    pub const GetCwdError = error{ CurrentWorkingDirectoryUnlinked, NameTooLong, Unexpected };

    pub fn getcwd(out_buffer: []u8) GetCwdError![]u8 {
        // libc getcwd returns a pointer (NULL on failure), not the -1 sentinel
        // std.posix.errno expects, so read errno via the libc accessor here.
        if (std.c.getcwd(out_buffer.ptr, out_buffer.len)) |_| {
            return mem.sliceTo(out_buffer, 0);
        }
        const c_err = std.c._errno().*;
        const err: E = std.enums.fromInt(E, c_err) orelse return error.Unexpected;
        switch (err) {
            .SUCCESS => return error.Unexpected, // NULL pointer is never success
            .FAULT => unreachable,
            .INVAL => unreachable,
            .NOENT => return error.CurrentWorkingDirectoryUnlinked,
            .RANGE => return error.NameTooLong,
            else => return unexpectedErrno(err),
        }
    }

    pub const ChangeCurDirError = error{
        AccessDenied,
        FileSystem,
        SymLinkLoop,
        NameTooLong,
        FileNotFound,
        SystemResources,
        NotDir,
        BadPathName,
        Unexpected,
    };

    pub fn chdir(dir_path: []const u8) ChangeCurDirError!void {
        const dir_path_c = toPosixPath(dir_path) catch return error.NameTooLong;
        return chdirZ(&dir_path_c);
    }

    pub fn chdirZ(dir_path: [*:0]const u8) ChangeCurDirError!void {
        switch (errno(system.chdir(dir_path))) {
            .SUCCESS => return,
            .ACCES => return error.AccessDenied,
            .FAULT => unreachable,
            .IO => return error.FileSystem,
            .LOOP => return error.SymLinkLoop,
            .NAMETOOLONG => return error.NameTooLong,
            .NOENT => return error.FileNotFound,
            .NOMEM => return error.SystemResources,
            .NOTDIR => return error.NotDir,
            else => |err| return unexpectedErrno(err),
        }
    }

    pub const SetPgidError = error{
        ProcessAlreadyExec,
        InvalidProcessGroupId,
        PermissionDenied,
        ProcessNotFound,
        Unexpected,
    };

    pub fn setpgid(pid: pid_t, pgid: pid_t) SetPgidError!void {
        switch (errno(system.setpgid(pid, pgid))) {
            .SUCCESS => return,
            .ACCES => return error.ProcessAlreadyExec,
            .INVAL => return error.InvalidProcessGroupId,
            .PERM => return error.PermissionDenied,
            .SRCH => return error.ProcessNotFound,
            else => |err| return unexpectedErrno(err),
        }
    }

    pub const ExecveError = error{
        SystemResources,
        AccessDenied,
        PermissionDenied,
        InvalidExe,
        FileSystem,
        IsDir,
        FileNotFound,
        NotDir,
        FileBusy,
        ProcessFdQuotaExceeded,
        SystemFdQuotaExceeded,
        NameTooLong,
        Unexpected,
    };

    pub fn execveZ(
        path: [*:0]const u8,
        child_argv: [*:null]const ?[*:0]const u8,
        envp: [*:null]const ?[*:0]const u8,
    ) ExecveError {
        switch (errno(system.execve(path, child_argv, envp))) {
            .SUCCESS => unreachable,
            .FAULT => unreachable,
            .@"2BIG" => return error.SystemResources,
            .MFILE => return error.ProcessFdQuotaExceeded,
            .NAMETOOLONG => return error.NameTooLong,
            .NFILE => return error.SystemFdQuotaExceeded,
            .NOMEM => return error.SystemResources,
            .ACCES => return error.AccessDenied,
            .PERM => return error.PermissionDenied,
            .INVAL => return error.InvalidExe,
            .NOEXEC => return error.InvalidExe,
            .IO => return error.FileSystem,
            .LOOP => return error.FileSystem,
            .ISDIR => return error.IsDir,
            .NOENT => return error.FileNotFound,
            .NOTDIR => return error.NotDir,
            .TXTBSY => return error.FileBusy,
            else => |err| {
                // ELIBBAD is Linux-only. Looked up by name rather than written
                // as `.LIBBAD` so this compiles on platforms whose errno enum
                // does not define it.
                const ErrT = @TypeOf(err);
                if (comptime @hasField(ErrT, "LIBBAD")) {
                    if (err == @field(ErrT, "LIBBAD")) return error.InvalidExe;
                }
                return unexpectedErrno(err);
            },
        }
    }

    pub fn execvpeZ(
        file: [*:0]const u8,
        argv_ptr: [*:null]const ?[*:0]const u8,
        envp: [*:null]const ?[*:0]const u8,
    ) ExecveError {
        return execvpeWithPathZ(file, argv_ptr, envp, getenvZ("PATH") orelse "/usr/local/bin:/bin/:/usr/bin");
    }

    /// PATH-aware exec: `path` is the shell's PATH (not the process environ's),
    /// empty components mean cwd (POSIX), and an overlong entry is skipped
    /// rather than aborting the search (#225).
    pub fn execvpeWithPathZ(
        file: [*:0]const u8,
        argv_ptr: [*:null]const ?[*:0]const u8,
        envp: [*:null]const ?[*:0]const u8,
        path: []const u8,
    ) ExecveError {
        const file_slice = mem.sliceTo(file, 0);
        if (mem.indexOfScalar(u8, file_slice, '/') != null) return execveZ(file, argv_ptr, envp);

        var path_buf: [PATH_MAX]u8 = undefined;
        var it = mem.splitScalar(u8, path, ':');
        var seen_eacces = false;
        var err: ExecveError = error.FileNotFound;

        while (it.next()) |search_path| {
            const dir = if (search_path.len == 0) "." else search_path;
            const path_len = dir.len + file_slice.len + 1;
            if (path_buf.len < path_len + 1) continue;
            @memcpy(path_buf[0..dir.len], dir);
            path_buf[dir.len] = '/';
            @memcpy(path_buf[dir.len + 1 ..][0..file_slice.len], file_slice);
            path_buf[path_len] = 0;
            const full_path = path_buf[0..path_len :0].ptr;
            err = execveZ(full_path, argv_ptr, envp);
            switch (err) {
                error.AccessDenied => seen_eacces = true,
                error.FileNotFound, error.NotDir => {},
                else => |e| return e,
            }
        }
        if (seen_eacces) return error.AccessDenied;
        return err;
    }

    pub fn toPosixPath(file_path: []const u8) error{ NameTooLong, InvalidCharacter }![PATH_MAX - 1:0]u8 {
        var path_with_null: [PATH_MAX - 1:0]u8 = undefined;
        if (mem.indexOfScalar(u8, file_path, 0) != null) return error.InvalidCharacter;
        if (file_path.len >= PATH_MAX) return error.NameTooLong;
        @memcpy(path_with_null[0..file_path.len], file_path);
        path_with_null[file_path.len] = 0;
        return path_with_null;
    }
};

test "compat getenv finds PATH" {
    try std.testing.expect(posix.getenv("PATH") != null);
    try std.testing.expect(posix.getenv("ZISH_DEFINITELY_NOT_SET_12345") == null);
}

test "compat getcwd works" {
    var buf: [4096]u8 = undefined;
    const cwd = try posix.getcwd(&buf);
    try std.testing.expect(cwd.len > 0);
}

/// Path to a file inside std.testing.tmpDir's directory. tmpDir always lives
/// under `.zig-cache/tmp/<sub_path>` relative to the process cwd in both Zig
/// 0.16 and 0.17, which lets tests exercise the path-based compat helpers.
fn tmpPath(buf: []u8, tmp: *std.testing.TmpDir, name: []const u8) ![:0]u8 {
    return std.fmt.bufPrintSentinel(buf, ".zig-cache/tmp/{s}/{s}", .{ tmp.sub_path[0..], name }, 0);
}

test "compat fstat and statPath agree on a regular file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const file = try tmp.dir.createFile(io(), "statfile", .{ .read = true, .truncate = true });
    defer file.close(io());
    try writeAll(file, "payload");

    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const pathz = try tmpPath(&pbuf, &tmp, "statfile");

    const by_fd = try posix.fstat(file.handle);
    const by_path = posix.statPath(pathz, true) orelse return error.TestUnexpectedResult;

    try std.testing.expectEqual(by_fd.dev, by_path.dev);
    try std.testing.expectEqual(by_fd.ino, by_path.ino);
    try std.testing.expectEqual(by_fd.uid, by_path.uid);
    try std.testing.expectEqual(by_fd.gid, by_path.gid);
    try std.testing.expectEqual(by_fd.mode, by_path.mode);
    try std.testing.expectEqual(by_fd.mtime_ns, by_path.mtime_ns);
    try std.testing.expect((by_fd.mode & 0o170000) == 0o100000);
    try std.testing.expectEqual(@as(u32, @intCast(posix.geteuid())), by_fd.uid);
    // The temp directory was created by this process, so its group is either
    // the process egid or the group inherited from a setgid CI workspace.
    // A file created inside it must carry that directory group.
    const parent = try posix.fstat(tmp.dir.handle);
    try std.testing.expectEqual(parent.gid, by_fd.gid);
    try std.testing.expect(by_path.mtime_ns > 0);

    const fds = try posix.pipe();
    posix.close(fds[0]);
    try std.testing.expectError(error.BadFileDescriptor, posix.fstat(fds[0]));
    posix.close(fds[1]);
}

test "compat statPath follows symlinks only when asked" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const file = try tmp.dir.createFile(io(), "target", .{ .truncate = true });
    try writeAll(file, "x");
    file.close(io());
    try tmp.dir.symLink(io(), "target", "link", .{});

    var tbuf: [std.fs.max_path_bytes]u8 = undefined;
    const target_z = try tmpPath(&tbuf, &tmp, "target");
    var lbuf: [std.fs.max_path_bytes]u8 = undefined;
    const link_z = try tmpPath(&lbuf, &tmp, "link");

    const direct = posix.statPath(target_z, true) orelse return error.TestUnexpectedResult;
    const followed = posix.statPath(link_z, true) orelse return error.TestUnexpectedResult;
    const nofollow = posix.statPath(link_z, false) orelse return error.TestUnexpectedResult;

    try std.testing.expect((direct.mode & 0o170000) == 0o100000);
    try std.testing.expect((followed.mode & 0o170000) == 0o100000);
    try std.testing.expect((nofollow.mode & 0o170000) == 0o120000);
    try std.testing.expectEqual(direct.dev, followed.dev);
    try std.testing.expectEqual(direct.ino, followed.ino);

    var mbuf: [std.fs.max_path_bytes]u8 = undefined;
    const missing_z = try tmpPath(&mbuf, &tmp, "missing");
    try std.testing.expect(posix.statPath(missing_z, true) == null);
}

test "compat dupHighCloexec duplicates to a high close-on-exec fd" {
    const fds = try posix.pipe();
    defer posix.close(fds[0]);
    defer posix.close(fds[1]);
    const high = try posix.dupHighCloexec(fds[0]);
    defer posix.close(high);

    try std.testing.expect(high >= 10);
    const flags = try posix.fcntl(high, @intCast(posix.F.GETFD), 0);
    try std.testing.expect((flags & @as(usize, @intCast(posix.FD_CLOEXEC))) != 0);
    _ = try posix.write(fds[1], "x");
    var buf: [1]u8 = undefined;
    const n = try posix.read(high, &buf);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqual(@as(u8, 'x'), buf[0]);
}

test "compat randomBytes fills entropy" {
    var a: [32]u8 = @splat(0);
    var b: [32]u8 = @splat(0);
    const zeros: [32]u8 = @splat(0);
    posix.randomBytes(&a);
    posix.randomBytes(&b);
    try std.testing.expect(!std.mem.eql(u8, &a, &zeros));
    try std.testing.expect(!std.mem.eql(u8, &a, &b));
}

test "compat pidAlive distinguishes live and dead pids (#252)" {
    try std.testing.expect(posix.pidAlive(posix.getpid()));
    try std.testing.expect(!posix.pidAlive(999_999));
}

test "compat lseek repositions and reads back" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io(), "seek", .{ .read = true, .truncate = true });
    defer file.close(io());

    _ = try posix.write(file.handle, "abcdef");
    try std.testing.expectEqual(@as(i64, 0), try posix.lseek(file.handle, 0, 0));
    var buf: [6]u8 = undefined;
    var n: usize = 0;
    while (n < buf.len) n += try posix.read(file.handle, buf[n..]);
    try std.testing.expectEqualStrings("abcdef", buf[0..n]);
    try std.testing.expectEqual(@as(i64, 3), try posix.lseek(file.handle, 3, 0));
    try std.testing.expectEqual(@as(i64, 6), try posix.lseek(file.handle, 0, 2));
}

test "compat terminal helpers reject non-ttys and work on /dev/tty when present" {
    const null_fd = try posix.openZ("/dev/null", .{ .ACCMODE = .RDONLY }, 0);
    defer posix.close(null_fd);
    try std.testing.expect(!posix.isatty(null_fd));
    try std.testing.expect(posix.ioctlWinsize(null_fd) == null);
    try std.testing.expectError(error.NotATerminal, posix.tcgetattr(null_fd));
    const zero_tio = std.mem.zeroes(posix.termios);
    try std.testing.expectError(error.NotATerminal, posix.tcsetattr(null_fd, .NOW, zero_tio));

    // A controlling tty may not exist under CI; when it does, exercise the
    // real ioctl paths (attrs round-trip and winsize query).
    const tty_fd = posix.openZ("/dev/tty", .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0) catch return;
    defer posix.close(tty_fd);
    const original = try posix.tcgetattr(tty_fd);
    try posix.tcsetattr(tty_fd, .NOW, original);
    try std.testing.expect(posix.ioctlWinsize(tty_fd) != null);
}

// ---------------------------------------------------------------------------
// std.process.spawn probe — the SpawnOptions surface Phase 6 relies on:
// .stdin/.stdout/.stderr pipe/ignore/file/inherit, .environ_map, .cwd
// (.path/.dir), .pgid, request_resource_usage_statistics, Child.wait/kill.
// Runs natively wherever this test suite runs; cross-compiles for non-Linux.
// ---------------------------------------------------------------------------

test "compat toPosixPath rejects embedded NUL (#284)" {
    try std.testing.expectError(error.InvalidCharacter, posix.toPosixPath("a\x00b"));
}

test "compat spawn probe: pipe, ignore, file and inherit stdio" {
    const io_ = io();

    // All three stdio pipes, with a round-trip through stdin/stdout/stderr.
    var c1 = try std.process.spawn(io_, .{
        .argv = &.{ "/bin/sh", "-c", "cat; printf err >&2" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    const in1 = c1.stdin orelse return error.TestUnexpectedResult;
    try writeAll(in1, "hello");
    in1.close(io_);
    c1.stdin = null;

    var out1: [64]u8 = undefined;
    const nout1 = try readAll(c1.stdout.?, &out1);
    const stdout1 = c1.stdout.?;
    stdout1.close(io_);
    c1.stdout = null;
    var err1: [64]u8 = undefined;
    const nerr1 = try readAll(c1.stderr.?, &err1);
    const stderr1 = c1.stderr.?;
    stderr1.close(io_);
    c1.stderr = null;
    const term1 = try c1.wait(io_);
    try std.testing.expect(term1 == .exited);
    try std.testing.expectEqual(@as(u8, 0), term1.exited);
    try std.testing.expectEqualStrings("hello", out1[0..nout1]);
    try std.testing.expectEqualStrings("err", err1[0..nerr1]);

    // stdin .ignore is /dev/null: cat sees EOF immediately and writes nothing.
    var c2 = try std.process.spawn(io_, .{
        .argv = &.{ "/bin/sh", "-c", "cat" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    var out2: [16]u8 = undefined;
    const nout2 = try readAll(c2.stdout.?, &out2);
    const stdout2 = c2.stdout.?;
    stdout2.close(io_);
    c2.stdout = null;
    const term2 = try c2.wait(io_);
    try std.testing.expect(term2 == .exited);
    try std.testing.expectEqual(@as(u8, 0), term2.exited);
    try std.testing.expectEqual(@as(usize, 0), nout2);

    // stdout .file lands in the supplied handle.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const out_file = try tmp.dir.createFile(io_, "spawn-file.out", .{ .read = true, .truncate = true });
    defer out_file.close(io_);
    var c3 = try std.process.spawn(io_, .{
        .argv = &.{ "/bin/sh", "-c", "printf filed" },
        .stdin = .ignore,
        .stdout = .{ .file = out_file },
        .stderr = .ignore,
    });
    const term3 = try c3.wait(io_);
    try std.testing.expect(term3 == .exited);
    try std.testing.expectEqual(@as(u8, 0), term3.exited);
    _ = try posix.lseek(out_file.handle, 0, 0);
    var file_buf: [16]u8 = undefined;
    const nfile = try readAll(out_file, &file_buf);
    try std.testing.expectEqualStrings("filed", file_buf[0..nfile]);

    // .inherit on all three is accepted and preserves the exit status.
    var c4 = try std.process.spawn(io_, .{
        .argv = &.{ "/bin/sh", "-c", "exit 0" },
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    });
    const term4 = try c4.wait(io_);
    try std.testing.expect(term4 == .exited);
    try std.testing.expectEqual(@as(u8, 0), term4.exited);
}

test "compat spawn probe: environ_map replaces the child environment" {
    const io_ = io();
    var map = std.process.Environ.Map.init(std.testing.allocator);
    defer map.deinit();
    try map.put("SPAWN_PROBE_ENV", "from-map");
    var child = try std.process.spawn(io_, .{
        .argv = &.{ "/bin/sh", "-c", "printf '%s|%s' \"$SPAWN_PROBE_ENV\" \"${HOME-unset}\"" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
        .environ_map = &map,
    });
    var buf: [64]u8 = undefined;
    const n = try readAll(child.stdout.?, &buf);
    const stdout = child.stdout.?;
    stdout.close(io_);
    child.stdout = null;
    const term = try child.wait(io_);
    try std.testing.expect(term == .exited);
    try std.testing.expectEqual(@as(u8, 0), term.exited);
    try std.testing.expectEqualStrings("from-map|unset", buf[0..n]);
}

test "compat spawn probe: cwd accepts both path and directory handle" {
    const io_ = io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const marker = try tmp.dir.createFile(io_, "marker", .{ .truncate = true });
    marker.close(io_);

    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = try std.fmt.bufPrint(&pbuf, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});

    var by_path = try std.process.spawn(io_, .{
        .argv = &.{ "/bin/sh", "-c", "test -f marker && printf path-ok" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
        .cwd = .{ .path = dir_path },
    });
    var pout: [32]u8 = undefined;
    const pn = try readAll(by_path.stdout.?, &pout);
    const pfile = by_path.stdout.?;
    pfile.close(io_);
    by_path.stdout = null;
    const pterm = try by_path.wait(io_);
    try std.testing.expect(pterm == .exited);
    try std.testing.expectEqual(@as(u8, 0), pterm.exited);
    try std.testing.expectEqualStrings("path-ok", pout[0..pn]);

    var by_dir = try std.process.spawn(io_, .{
        .argv = &.{ "/bin/sh", "-c", "test -f marker && printf dir-ok" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
        .cwd = .{ .dir = tmp.dir },
    });
    var dout: [32]u8 = undefined;
    const dn = try readAll(by_dir.stdout.?, &dout);
    const dfile = by_dir.stdout.?;
    dfile.close(io_);
    by_dir.stdout = null;
    const dterm = try by_dir.wait(io_);
    try std.testing.expect(dterm == .exited);
    try std.testing.expectEqual(@as(u8, 0), dterm.exited);
    try std.testing.expectEqualStrings("dir-ok", dout[0..dn]);
}

test "compat spawn probe: pgid, request_resource_usage_statistics and kill" {
    const io_ = io();

    // .pgid = 0 puts the child in its own process group (leader = pid).
    var grouped = try std.process.spawn(io_, .{
        .argv = &.{ "/bin/sh", "-c", "read x || true" },
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    });
    const gpid = grouped.id orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(gpid, posix.getProcessGroup(gpid));
    if (grouped.stdin) |s| {
        s.close(io_);
        grouped.stdin = null;
    }
    const gterm = try grouped.wait(io_);
    try std.testing.expect(gterm == .exited);
    try std.testing.expectEqual(@as(u8, 0), gterm.exited);

    // rusage is populated when requested.
    var measured = try std.process.spawn(io_, .{
        .argv = &.{ "/bin/sh", "-c", "exit 0" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .request_resource_usage_statistics = true,
    });
    const mterm = try measured.wait(io_);
    try std.testing.expect(mterm == .exited);
    try std.testing.expectEqual(@as(u8, 0), mterm.exited);
    const rss = measured.resource_usage_statistics.getMaxRss() orelse return error.TestUnexpectedResult;
    // A non-null rusage above already proves wait4 filled it. Some BSD VMs
    // have been seen returning ru_maxrss == 0 for a trivial exiting child;
    // assert the count only where the kernel accounting is stable.
    if (builtin.os.tag != .freebsd and builtin.os.tag != .netbsd and builtin.os.tag != .openbsd and builtin.os.tag != .dragonfly) {
        try std.testing.expect(rss > 0);
    }

    // Child.kill terminates a blocked child, reaps it, and cleans its pipes.
    // Wait for a readiness byte before killing: spawn returns when the child
    // closes its exec error pipe, which on NetBSD happens inside execve just
    // before the new image takes over. A SIGTERM landing in that window is
    // dropped, so the child never dies and Child.kill blocks in wait4 forever.
    var killer = try std.process.spawn(io_, .{
        .argv = &.{ "/bin/sh", "-c", "printf r; read x" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    var ready: [1]u8 = undefined;
    const ready_n = try readAll(killer.stdout.?, &ready);
    try std.testing.expectEqual(@as(usize, 1), ready_n);
    try std.testing.expectEqual(@as(u8, 'r'), ready[0]);
    killer.kill(io_);
    try std.testing.expect(killer.id == null);
    try std.testing.expect(killer.stdin == null);
    try std.testing.expect(killer.stdout == null);
    try std.testing.expect(killer.stderr == null);
}

test "compat waitRusage reaps a child with rusage (time builtin path)" {
    var status: u32 = 0;
    var ru: posix.rusage = std.mem.zeroes(posix.rusage);
    const pid = try posix.fork();
    if (pid == 0) {
        const argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", "exit 7", null };
        posix.execveZ("/bin/sh", &argv, posix.environ()) catch {};
        posix.exit(127);
    }
    const res = posix.waitpidRusage(pid, 0, &ru);
    if (res.pid != pid) return error.TestUnexpectedResult;
    status = res.status;
    try std.testing.expect(posix.W.IFEXITED(status));
    try std.testing.expectEqual(@as(u8, 7), posix.W.EXITSTATUS(status));
    try std.testing.expect(ru.maxrss >= 0);
}

/// One enum member. Zig 0.16 stores enums as `@typeInfo(T).@"enum".fields`
/// (`{ name, value }`); Zig 0.17 split that into parallel `field_names` and
/// `field_values`. This returns the same name/value pairs on both.
pub const EnumField = struct { name: [:0]const u8, value: comptime_int };

/// Every member of enum `T`, in declaration order, for `inline for`.
pub fn enumFields(comptime T: type) [std.meta.fieldNames(T).len]EnumField {
    comptime {
        const info = @typeInfo(T).@"enum";
        var out: [std.meta.fieldNames(T).len]EnumField = undefined;
        if (@hasField(@TypeOf(info), "field_names")) {
            for (info.field_names, info.field_values, 0..) |name, value, i| out[i] = .{ .name = name, .value = value };
        } else {
            for (info.fields, 0..) |field, i| out[i] = .{ .name = field.name, .value = field.value };
        }
        return out;
    }
}
