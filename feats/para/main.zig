// para - run a command over many inputs in parallel, N at a time.
//
//   para [-j N] CMD [ARG...] ::: item1 item2 ...     # items from args
//   printf '%s\n' a b c | para [-j N] CMD [ARG...]    # items from stdin
//
//   seq 1 100 | para -j8 gzip {}
//   para grep ERROR {} ::: *.log
//   ls *.jpg | para convert {} {}.png
//
// Why this is a feat, not a shell builtin: it is pure process orchestration —
// spawn, wait, across N slots. It needs nothing from the shell's internal
// state, and as a separate process a bug in it cannot corrupt the shell. It
// also inherits whatever sandbox the shell was started under (Landlock,
// seccomp), so every job it fans out is contained for free.
//
// Decisions, fixed once:
//   - {} in the command is replaced by the item; {#} by the 1-based job number.
//     With no {}, the item is appended (like xargs).
//   - The command is exec'd directly as argv — NO shell — so an item with
//     spaces or metacharacters is one argument and cannot inject. For a shell
//     command per job, write `para sh -c 'CMD {}' ::: ...` and quote it
//     yourself, deliberately.
//   - Output is GROUPED, not interleaved: each job's stdout+stderr goes to its
//     own temp file, copied out atomically when the job finishes, in input
//     order. Concurrent jobs never scramble each other's lines — the whole
//     reason to prefer this over a bare `cmd & cmd & wait` loop.
//   - -n K passes up to K items per command (xargs -n; default 1). {} is a
//     single-item placeholder, so it is rejected with -n>1.
//   - Default parallelism is the CPU count; -j0 is unbounded.
//   - Exit status is the number of failed jobs, clamped to 125 (0 = all ok).
//
// Not in v1: {.}/{/}/{//} replacements, completion-order output, retries,
// remote execution, --halt-on-error. Each is a real feature; none is needed to
// be useful. PATH resolution and environment come from std.process.spawn.

const std = @import("std");
const builtin = @import("builtin");
const feat = @import("lib/feat.zig");

const STDOUT = 1;
const STDERR = 2;

var g_io: std.Io = undefined;

const Job = struct {
    child: ?std.process.Child = null,
    out_file: ?std.Io.File = null,
    failed: bool = false,
    done: bool = false,
};

// Whether per-job output grouping is available. It needs a writable temp file;
// under a read-only sandbox (`pzish --profile readonly`) /tmp is not writable, so
// grouping is impossible. Rather than fail, degrade: jobs inherit stdout/stderr
// directly and their output interleaves, but parallelism still works.
var group = true;

fn writeStr(fd: i32, s: []const u8) void {
    _ = feat.writeFd(g_io, fd, s);
}

fn die(msg: []const u8) noreturn {
    writeStr(STDERR, "para: ");
    writeStr(STDERR, msg);
    writeStr(STDERR, "\n");
    std.process.exit(2);
}

/// Build argv for one job. `chunk` is the batch of items for this job (a single
/// item unless -n>1). {} substitution applies only when the chunk is exactly
/// one item; with a larger batch the whole chunk is appended as arguments, the
/// way `xargs -n N` does. {#} (job number) is replaced regardless.
fn buildArgv(
    arena: std.mem.Allocator,
    template: []const []const u8,
    chunk: []const []const u8,
    job_no: usize,
) ![]const []const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    var saw_item_brace = false;
    var num_buf: [20]u8 = undefined;
    const num_str = std.fmt.bufPrint(&num_buf, "{d}", .{job_no}) catch "0";
    const item: []const u8 = if (chunk.len == 1) chunk[0] else "";

    for (template) |tok| {
        const has_item = std.mem.indexOf(u8, tok, "{}") != null;
        const has_num = std.mem.indexOf(u8, tok, "{#}") != null;
        if (has_item or has_num) {
            if (has_item) saw_item_brace = true;
            var acc: std.ArrayListUnmanaged(u8) = .empty;
            var i: usize = 0;
            while (i < tok.len) {
                if (i + 1 < tok.len and tok[i] == '{' and tok[i + 1] == '}') {
                    try acc.appendSlice(arena, item);
                    i += 2;
                } else if (i + 2 < tok.len and tok[i] == '{' and tok[i + 1] == '#' and tok[i + 2] == '}') {
                    try acc.appendSlice(arena, num_str);
                    i += 3;
                } else {
                    try acc.append(arena, tok[i]);
                    i += 1;
                }
            }
            try out.append(arena, try acc.toOwnedSlice(arena));
        } else {
            try out.append(arena, tok);
        }
    }
    if (!saw_item_brace) {
        for (chunk) |it| try out.append(arena, it);
    }
    return out.toOwnedSlice(arena);
}

pub fn main(init: std.process.Init) void {
    g_io = init.io;
    const alloc = init.gpa;
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch die("out of memory");

    // options
    var jobs: usize = 0;
    var jobs_set = false;
    var batch: usize = 1; // items per command; -n N raises it (xargs -n)
    var idx: usize = 1;
    while (idx < args.len) : (idx += 1) {
        const a = args[idx];
        if (std.mem.eql(u8, a, "--")) {
            idx += 1;
            break;
        } else if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            writeStr(STDOUT, help_text);
            return;
        } else if (std.mem.eql(u8, a, "-j")) {
            idx += 1;
            if (idx >= args.len) die("-j needs a number");
            jobs = std.fmt.parseInt(usize, args[idx], 10) catch die("-j needs a number");
            jobs_set = true;
        } else if (std.mem.startsWith(u8, a, "-j")) {
            jobs = std.fmt.parseInt(usize, a[2..], 10) catch die("-j needs a number");
            jobs_set = true;
        } else if (std.mem.eql(u8, a, "-n")) {
            idx += 1;
            if (idx >= args.len) die("-n needs a number");
            batch = std.fmt.parseInt(usize, args[idx], 10) catch die("-n needs a number");
            if (batch == 0) die("-n needs a positive number");
        } else if (std.mem.startsWith(u8, a, "-n")) {
            batch = std.fmt.parseInt(usize, a[2..], 10) catch die("-n needs a number");
            if (batch == 0) die("-n needs a positive number");
        } else if (a.len > 1 and a[0] == '-' and a[1] != '-') {
            die("unknown option (supported: -j N, -n N, --)");
        } else break;
    }

    var template = std.ArrayList([]const u8).empty;
    var arg_items = std.ArrayList([]const u8).empty;
    var in_items = false;
    while (idx < args.len) : (idx += 1) {
        if (!in_items and std.mem.eql(u8, args[idx], ":::")) {
            in_items = true;
            continue;
        }
        (if (in_items) &arg_items else &template).append(alloc, args[idx]) catch die("out of memory");
    }
    if (template.items.len == 0) die("no command given");

    // {} names a single item, so it is incompatible with batching (-n>1) —
    // which item would it be? xargs draws the same line (-I implies -n1).
    if (batch > 1) {
        for (template.items) |tok| {
            if (std.mem.indexOf(u8, tok, "{}") != null)
                die("{} cannot be combined with -n greater than 1 (drop {} to append the batch)");
        }
    }

    if (!jobs_set) jobs = std.Thread.getCpuCount() catch 4;
    if (jobs == 0) jobs = std.math.maxInt(usize);

    var items = std.ArrayList([]const u8).empty;
    if (in_items or arg_items.items.len > 0) {
        items.appendSlice(alloc, arg_items.items) catch die("out of memory");
    } else {
        // No ::: items: read them from stdin. But if stdin is the terminal
        // there is nothing to pipe in, and a blocking read would hang the shell
        // (`para ls` with no input) — so refuse instead of waiting forever.
        if (feat.stdinIsTty(init.io))
            die("no items — pipe them in (`ls | para gzip {}`) or pass them after ':::'");
        readStdinItems(init.io, alloc, &items) catch die("reading stdin");
    }
    if (items.items.len == 0) return;

    // Probe once whether we can create a scratch temp file. If not (read-only
    // sandbox), run ungrouped rather than failing.
    if (feat.openUnlinkedTemp(init.io, "para")) |f| {
        f.close(init.io);
    } else {
        group = false;
    }

    const failures = runAll(init.io, alloc, template.items, items.items, jobs, batch) catch die("out of memory");
    std.process.exit(@intCast(@min(failures, 125)));
}

fn readStdinItems(io: std.Io, alloc: std.mem.Allocator, items: *std.ArrayList([]const u8)) !void {
    var buf: std.ArrayList(u8) = .empty;
    var chunk: [4096]u8 = undefined;
    while (true) {
        const n = feat.readStdin(io, &chunk);
        if (n == 0) break;
        try buf.appendSlice(alloc, chunk[0..n]);
    }
    var it = std.mem.splitScalar(u8, buf.items, '\n');
    while (it.next()) |line| {
        const t = std.mem.trimEnd(u8, line, "\r");
        if (t.len == 0) continue;
        try items.append(alloc, t);
    }
}

fn runAll(io: std.Io, alloc: std.mem.Allocator, template: []const []const u8, items: []const []const u8, max_jobs: usize, batch: usize) !usize {
    const num_jobs = (items.len + batch - 1) / batch;
    const jobs = try alloc.alloc(Job, num_jobs);
    for (jobs) |*j| j.* = .{};

    var launched: usize = 0;
    var finished: usize = 0;
    var active: usize = 0;
    var failures: usize = 0;

    while (finished < num_jobs) {
        while (active < max_jobs and launched < num_jobs) {
            const start = launched * batch;
            const end = @min(start + batch, items.len);
            if (!launchJob(io, alloc, &jobs[launched], template, items[start..end], launched + 1))
                jobs[launched].failed = true;
            launched += 1;
            active += 1;
        }
        if (launched == finished) break;
        if (builtin.os.tag == .linux) {
            // Reap whichever child finished, not head-of-line in launch order,
            // so a slow early job never leaves later children as zombies (#265).
            const w = std.os.linux;
            var reaped_any = false;
            while (true) {
                var status: u32 = 0;
                const rc: isize = @bitCast(w.waitpid(-1, @ptrCast(&status), w.W.NOHANG));
                if (rc <= 0) break;
                const pid: std.posix.pid_t = @intCast(rc);
                var idx: usize = 0;
                while (idx < launched) : (idx += 1) {
                    if (jobs[idx].child) |c| if (c.id == pid) break;
                }
                if (idx >= launched) continue;
                var j = &jobs[idx];
                const st: u32 = @bitCast(status);
                j.failed = (st & 0x7f) != 0 or ((st >> 8) & 0xff) != 0;
                if (j.child) |*c| c.id = null; // already reaped above
                j.child = null;
                if (j.failed) failures += 1;
                flushJob(io, j);
                j.done = true;
                finished += 1;
                active -= 1;
                reaped_any = true;
            }
            if (!reaped_any and finished < num_jobs and active > 0) {
                const dur: std.Io.Clock.Duration = .{
                    .raw = .fromNanoseconds(5 * std.time.ns_per_ms),
                    .clock = .awake,
                };
                dur.sleep(io) catch {};
            }
            continue;
        }
        const j = &jobs[finished];
        if (j.child) |*child| {
            const term = child.wait(io) catch null;
            if (term) |t| {
                j.failed = switch (t) {
                    .exited => |code| code != 0,
                    else => true,
                };
            } else {
                j.failed = true;
            }
            j.child = null;
            if (j.failed) failures += 1;
        } else if (j.failed) {
            failures += 1;
        }
        flushJob(io, j);
        finished += 1;
        active -= 1;
    }
    return failures;
}

fn launchJob(io: std.Io, alloc: std.mem.Allocator, job: *Job, template: []const []const u8, chunk: []const []const u8, job_no: usize) bool {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const argv = buildArgv(arena.allocator(), template, chunk, job_no) catch return false;

    var tmp_file: ?std.Io.File = null;
    if (group) {
        tmp_file = feat.openUnlinkedTemp(io, "para");
    }
    const stdout_arg: std.process.SpawnOptions.StdIo = if (tmp_file) |f| .{ .file = f } else .inherit;
    const child = std.process.spawn(io, .{
        .argv = argv,
        .stdin = .inherit,
        .stdout = stdout_arg,
        .stderr = stdout_arg,
    }) catch {
        if (tmp_file) |f| f.close(io);
        return false;
    };
    job.* = .{ .child = child, .out_file = tmp_file };
    return true;
}

fn flushJob(io: std.Io, job: *Job) void {
    const f = job.out_file orelse return;
    defer {
        f.close(io);
        job.out_file = null;
    }
    const len = f.length(io) catch return;
    var off: u64 = 0;
    var buf: [8192]u8 = undefined;
    while (off < len) {
        const n = f.readPositional(io, &.{buf[0..]}, off) catch break;
        if (n == 0) break;
        _ = feat.writeFd(io, STDOUT, buf[0..n]);
        off += n;
    }
}

const help_text =
    \\usage: para [-j N] CMD [ARG...] ::: item...
    \\       ... | para [-j N] CMD [ARG...]
    \\
    \\Run CMD over the items, up to -j N at a time (default: CPU count; -j0 = unbounded).
    \\-n K passes up to K items per command (xargs -n; default 1). {} in CMD is
    \\replaced by the item, {#} by the job number; with no {} the items are appended.
    \\CMD is exec'd directly (no shell): an item is always one argument.
    \\Output is grouped per job, in input order. Exit status = number of failed jobs.
    \\
    \\  seq 1 100 | para -j8 gzip {}
    \\  para grep ERROR {} ::: *.log
    \\
;
