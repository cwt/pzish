//! budget — the conservation primitive for agent spawn trees.
//!
//! The whole design rests on one rule: **spawning is subdivision, not creation.**
//! A child agent gets a SLICE of its parent's budget, never a fresh grant, so a
//! spawn tree of arbitrary depth and fan-out can never spend more than its ROOT
//! grant. This is the fork-bomb / cost-explosion defense for recursive agents:
//! the LLM-call metering an agent goes through is
//! `budget spend`, and the act of spawning a child is `budget split`.
//!
//!   budget new   <id> <credits>              create a root pool (the grant)
//!   budget split <parent> <child> <credits>  carve a child out of the parent
//!   budget spend <id> <credits>              debit (fails closed if short)
//!   budget balance <id>                       print remaining credits
//!   budget tree  <root>                       dump the subtree + its total
//!
//! INVARIANT: at every instant, the sum of live balances in a tree <= the root
//! grant. `new` seeds the pool; `split` moves credits between existing accounts
//! (total unchanged); `spend` only decreases. Every mutation checks
//! balance >= amount BEFORE applying and refuses (nonzero exit, no state change)
//! otherwise — so total is conserved-or-decreasing by construction, never
//! minted. A whole-store flock serializes read-modify-write, so two agents
//! splitting the same parent concurrently cannot both overspend it (a lost
//! update there = minted credits = the hole this feat exists to close).

const std = @import("std");
const alloc = std.heap.page_allocator;
// Shared feat primitives. Zig confines imports to the root file's own
// directory, so this feat dir carries a `lib/feat.zig` symlink to
// ../../lib/feat.zig. build.zig is the only thing that compiles this file.
const feat = @import("lib/feat.zig");

const MAX_STATE = 16 * 1024 * 1024;

// ---------------------------------------------------------------------------
// small helpers (thin wrappers over feats/lib/feat.zig)
// ---------------------------------------------------------------------------

// Environment lookups go through `feat.env`, the shared zero-libc reader (Zig
// 0.16 dropped `std.posix.getenv`). It borrows from the startup
// `std.process.Init.environ_map`, so callers never free — the same borrow
// `std.c.getenv` used to give, without touching /proc or libc.

fn out(io: std.Io, bytes: []const u8) void {
    _ = feat.writeFd(io, 1, bytes);
}
fn warn(io: std.Io, bytes: []const u8) void {
    _ = feat.writeFd(io, 2, bytes);
}

fn fail(io: std.Io, comptime fmt: []const u8, args: anytype) u8 {
    var buf: [1024]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "budget: " ++ fmt ++ "\n", args) catch "budget: error\n";
    warn(io, msg);
    return 1;
}

/// Returns null on any error except FileNotFound; callers must fail closed so
/// an unreadable or oversized ledger is never overwritten with a partial list.
fn readFileAllocCap(io: std.Io, path: []const u8) ?[]u8 {
    return feat.readFile(alloc, io, path, MAX_STATE) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return null,
    };
}

fn writeFile600(io: std.Io, path: []const u8, bytes: []const u8) bool {
    return feat.writeFileMode(io, path, bytes, 0o600);
}

const hex = "0123456789abcdef";

fn appendJsonStr(o: *std.ArrayListUnmanaged(u8), s: []const u8) void {
    for (s) |c| switch (c) {
        '"' => o.appendSlice(alloc, "\\\"") catch {},
        '\\' => o.appendSlice(alloc, "\\\\") catch {},
        '\n' => o.appendSlice(alloc, "\\n") catch {},
        '\r' => o.appendSlice(alloc, "\\r") catch {},
        '\t' => o.appendSlice(alloc, "\\t") catch {},
        else => if (c < 0x20) {
            const esc = [_]u8{ '\\', 'u', '0', '0', hex[c >> 4], hex[c & 0xf] };
            o.appendSlice(alloc, &esc) catch {};
        } else o.append(alloc, c) catch {},
    };
}

fn objStr(v: std.json.Value, key: []const u8) ?[]const u8 {
    const o = switch (v) {
        .object => |ob| ob,
        else => return null,
    };
    return switch (o.get(key) orelse return null) {
        .string => |s| s,
        else => null,
    };
}

fn objInt(v: std.json.Value, key: []const u8) ?i64 {
    const o = switch (v) {
        .object => |ob| ob,
        else => return null,
    };
    return switch (o.get(key) orelse return null) {
        .integer => |i| i,
        else => null,
    };
}

// ---------------------------------------------------------------------------
// paths
// ---------------------------------------------------------------------------

fn budgetDir(init: std.process.Init, buf: []u8) ?[]const u8 {
    if (feat.env(init.environ_map, "ZISH_BUDGET_DIR")) |d| return d;
    const home = feat.env(init.environ_map, "HOME") orelse return null;
    return std.fmt.bufPrint(buf, "{s}/.zish/budget", .{home}) catch null;
}

fn ensureDirs(init: std.process.Init) void {
    const home = feat.env(init.environ_map, "HOME") orelse return;
    var zb: [4096]u8 = undefined;
    if (std.fmt.bufPrint(&zb, "{s}/.zish", .{home})) |p| {
        feat.ensureDir(init.io, p);
    } else |_| {}
    var db: [4096]u8 = undefined;
    if (budgetDir(init, &db)) |d| {
        feat.ensureDir(init.io, d);
    }
}

fn statePath(init: std.process.Init, buf: []u8) ?[]const u8 {
    var db: [4096]u8 = undefined;
    const d = budgetDir(init, &db) orelse return null;
    return std.fmt.bufPrint(buf, "{s}/ledger", .{d}) catch null;
}

/// Acquire the whole-store lock (a sibling .lock file). Held for the op's
/// duration so read-modify-write is atomic across concurrent invocations.
fn acquire(init: std.process.Init, shared: bool) ?std.Io.File {
    ensureDirs(init);
    var db: [4096]u8 = undefined;
    const d = budgetDir(init, &db) orelse return null;
    var lb: [4096]u8 = undefined;
    const lp = std.fmt.bufPrint(&lb, "{s}/.lock", .{d}) catch return null;
    const file = std.Io.Dir.cwd().createFile(init.io, lp, .{
        .truncate = false,
        .permissions = .fromMode(0o600),
        .read = true,
    }) catch return null;
    file.lock(init.io, if (shared) .shared else .exclusive) catch {
        file.close(init.io);
        return null;
    };
    return file;
}

fn release(io: std.Io, file: std.Io.File) void {
    file.unlock(io);
    file.close(io);
}

// ---------------------------------------------------------------------------
// the account store
// ---------------------------------------------------------------------------

const Account = struct { id: []const u8, bal: u64, parent: []const u8 };

fn dupe(s: []const u8) []const u8 {
    return alloc.dupe(u8, s) catch "";
}

/// Fail closed: returns false on any read, cap or parse error so persist()
/// never rewrites the ledger from a partial account list (#258).
fn load(init: std.process.Init, list: *std.ArrayListUnmanaged(Account)) bool {
    var sb: [4096]u8 = undefined;
    const sp = statePath(init, &sb) orelse return false;
    const content = readFileAllocCap(init.io, sp) orelse return false;
    defer if (content.len > 0) alloc.free(content);
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |ln| {
        const line = std.mem.trim(u8, ln, " \t\r");
        if (line.len == 0) continue;
        const parsed = std.json.parseFromSlice(std.json.Value, alloc, line, .{}) catch return false;
        defer parsed.deinit();
        const id = objStr(parsed.value, "id") orelse return false;
        const bal = objInt(parsed.value, "bal") orelse return false;
        if (bal < 0) return false;
        const parent = objStr(parsed.value, "parent") orelse return false;
        // dupe BEFORE parsed.deinit() frees the json backing store
        list.append(alloc, .{ .id = dupe(id), .bal = @intCast(bal), .parent = dupe(parent) }) catch return false;
    }
    return true;
}

fn findIdx(list: *std.ArrayListUnmanaged(Account), id: []const u8) ?usize {
    for (list.items, 0..) |a, i| if (std.mem.eql(u8, a.id, id)) return i;
    return null;
}

fn persist(init: std.process.Init, list: *std.ArrayListUnmanaged(Account)) bool {
    var b: std.ArrayListUnmanaged(u8) = .empty;
    defer b.deinit(alloc);
    for (list.items) |a| {
        b.appendSlice(alloc, "{\"id\":\"") catch return false;
        appendJsonStr(&b, a.id);
        b.appendSlice(alloc, "\",\"bal\":") catch return false;
        var nb: [24]u8 = undefined;
        b.appendSlice(alloc, std.fmt.bufPrint(&nb, "{d}", .{a.bal}) catch return false) catch return false;
        b.appendSlice(alloc, ",\"parent\":\"") catch return false;
        appendJsonStr(&b, a.parent);
        b.appendSlice(alloc, "\"}\n") catch return false;
    }
    var sb: [4096]u8 = undefined;
    const sp = statePath(init, &sb) orelse return false;
    return writeFile600(init.io, sp, b.items);
}

/// Cap credits at i64::MAX: objInt parses balances as i64, so larger values
/// would write successfully but never load (#258).
fn parseCredits(s: []const u8) ?u64 {
    const v = std.fmt.parseInt(u64, s, 10) catch return null;
    if (v > std.math.maxInt(i64)) return null;
    return v;
}

// ---------------------------------------------------------------------------
// operations
// ---------------------------------------------------------------------------

fn cmdNew(init: std.process.Init, id: []const u8, credits: u64) u8 {
    const fd = acquire(init, false) orelse return fail(init.io, "could not lock the budget store", .{});
    defer release(init.io, fd);
    var list: std.ArrayListUnmanaged(Account) = .empty;
    if (!load(init, &list)) return fail(init.io, "could not read the budget store", .{});
    if (findIdx(&list, id) != null) return fail(init.io, "account '{s}' already exists", .{id});
    list.append(alloc, .{ .id = dupe(id), .bal = credits, .parent = dupe("") }) catch return fail(init.io, "oom", .{});
    if (!persist(init, &list)) return fail(init.io, "could not write the budget store", .{});
    return 0;
}

fn cmdSplit(init: std.process.Init, parent: []const u8, child: []const u8, credits: u64) u8 {
    const fd = acquire(init, false) orelse return fail(init.io, "could not lock the budget store", .{});
    defer release(init.io, fd);
    var list: std.ArrayListUnmanaged(Account) = .empty;
    if (!load(init, &list)) return fail(init.io, "could not read the budget store", .{});
    const pi = findIdx(&list, parent) orelse return fail(init.io, "no such parent '{s}'", .{parent});
    if (findIdx(&list, child) != null) return fail(init.io, "account '{s}' already exists", .{child});
    // subdivision, not creation: refuse to carve out more than the parent holds
    if (list.items[pi].bal < credits)
        return fail(init.io, "insufficient: '{s}' has {d}, cannot split {d} (conservation)", .{ parent, list.items[pi].bal, credits });
    list.items[pi].bal -= credits;
    list.append(alloc, .{ .id = dupe(child), .bal = credits, .parent = dupe(parent) }) catch return fail(init.io, "oom", .{});
    if (!persist(init, &list)) return fail(init.io, "could not write the budget store", .{});
    return 0;
}

fn cmdSpend(init: std.process.Init, id: []const u8, credits: u64) u8 {
    const fd = acquire(init, false) orelse return fail(init.io, "could not lock the budget store", .{});
    defer release(init.io, fd);
    var list: std.ArrayListUnmanaged(Account) = .empty;
    if (!load(init, &list)) return fail(init.io, "could not read the budget store", .{});
    const i = findIdx(&list, id) orelse return fail(init.io, "no such account '{s}'", .{id});
    if (list.items[i].bal < credits)
        return fail(init.io, "insufficient: '{s}' has {d}, cannot spend {d}", .{ id, list.items[i].bal, credits });
    list.items[i].bal -= credits;
    if (!persist(init, &list)) return fail(init.io, "could not write the budget store", .{});
    return 0;
}

fn cmdBalance(init: std.process.Init, id: []const u8) u8 {
    const fd = acquire(init, true) orelse return fail(init.io, "could not lock the budget store", .{});
    defer release(init.io, fd);
    var list: std.ArrayListUnmanaged(Account) = .empty;
    if (!load(init, &list)) return fail(init.io, "could not read the budget store", .{});
    const i = findIdx(&list, id) orelse return fail(init.io, "no such account '{s}'", .{id});
    var nb: [32]u8 = undefined;
    out(init.io, std.fmt.bufPrint(&nb, "{d}\n", .{list.items[i].bal}) catch "0\n");
    return 0;
}

/// Is `id` in the subtree rooted at `root` (root itself, or any descendant)?
fn inSubtree(list: *std.ArrayListUnmanaged(Account), idx: usize, root: []const u8) bool {
    var cur = idx;
    var guard: usize = 0;
    while (guard < list.items.len + 1) : (guard += 1) {
        if (std.mem.eql(u8, list.items[cur].id, root)) return true;
        const p = list.items[cur].parent;
        if (p.len == 0) return false;
        cur = findIdx(list, p) orelse return false;
    }
    return false; // cycle guard
}

fn cmdTree(init: std.process.Init, root: []const u8) u8 {
    const fd = acquire(init, true) orelse return fail(init.io, "could not lock the budget store", .{});
    defer release(init.io, fd);
    var list: std.ArrayListUnmanaged(Account) = .empty;
    if (!load(init, &list)) return fail(init.io, "could not read the budget store", .{});
    if (findIdx(&list, root) == null) return fail(init.io, "no such account '{s}'", .{root});
    var total: u64 = 0;
    var b: std.ArrayListUnmanaged(u8) = .empty;
    defer b.deinit(alloc);
    for (list.items, 0..) |a, i| {
        if (!inSubtree(&list, i, root)) continue;
        total += a.bal;
        const parent = if (a.parent.len == 0) "-" else a.parent;
        // Appended piecewise rather than through a fixed row buffer: a
        // `[512]u8` here made `bufPrint` fail for a long id and the `catch ""`
        // then appended *nothing*, so the child vanished from the tree with
        // exit 0. Only the balance needs a buffer, and u64 always fits one.
        var nb: [24]u8 = undefined;
        b.appendSlice(alloc, a.id) catch continue;
        b.append(alloc, '\t') catch continue;
        b.appendSlice(alloc, std.fmt.bufPrint(&nb, "{d}", .{a.bal}) catch "0") catch continue;
        b.append(alloc, '\t') catch continue;
        b.appendSlice(alloc, parent) catch continue;
        b.append(alloc, '\n') catch continue;
    }
    var tb: [32]u8 = undefined;
    b.appendSlice(alloc, "total\t") catch {};
    b.appendSlice(alloc, std.fmt.bufPrint(&tb, "{d}", .{total}) catch "0") catch {};
    b.append(alloc, '\n') catch {};
    out(init.io, b.items);
    return 0;
}

// ---------------------------------------------------------------------------
// main
// ---------------------------------------------------------------------------

fn usage(io: std.Io) u8 {
    out(io,
        \\budget — conservation ledger for agent spawn trees (spawn = subdivide).
        \\
        \\  budget new   <id> <credits>              create a root pool
        \\  budget split <parent> <child> <credits>  carve a child out of the parent
        \\  budget spend <id> <credits>              debit (fails closed if short)
        \\  budget balance <id>                       print remaining credits
        \\  budget tree  <root>                       dump the subtree and its total
        \\
    );
    return 1;
}

pub fn main(init: std.process.Init) u8 {
    // Full Init installs a no-op SIGPIPE handler; a filter must die on a closed
    // stdout like every other CLI, so restore the default before doing anything.
    feat.restoreSigpipe();

    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.next(); // argv0
    const verb = args.next() orelse return usage(init.io);

    if (std.mem.eql(u8, verb, "-h") or std.mem.eql(u8, verb, "--help")) {
        _ = usage(init.io);
        return 0;
    }

    if (std.mem.eql(u8, verb, "new")) {
        const id = args.next() orelse return fail(init.io, "usage: budget new <id> <credits>", .{});
        const cs = args.next() orelse return fail(init.io, "usage: budget new <id> <credits>", .{});
        if (args.next() != null) return fail(init.io, "unexpected extra argument", .{});
        const c = parseCredits(cs) orelse return fail(init.io, "credits must be a non-negative integer", .{});
        return cmdNew(init, id, c);
    }
    if (std.mem.eql(u8, verb, "split")) {
        const parent = args.next() orelse return fail(init.io, "usage: budget split <parent> <child> <credits>", .{});
        const child = args.next() orelse return fail(init.io, "usage: budget split <parent> <child> <credits>", .{});
        const cs = args.next() orelse return fail(init.io, "usage: budget split <parent> <child> <credits>", .{});
        if (args.next() != null) return fail(init.io, "unexpected extra argument", .{});
        const c = parseCredits(cs) orelse return fail(init.io, "credits must be a non-negative integer", .{});
        return cmdSplit(init, parent, child, c);
    }
    if (std.mem.eql(u8, verb, "spend")) {
        const id = args.next() orelse return fail(init.io, "usage: budget spend <id> <credits>", .{});
        const cs = args.next() orelse return fail(init.io, "usage: budget spend <id> <credits>", .{});
        if (args.next() != null) return fail(init.io, "unexpected extra argument", .{});
        const c = parseCredits(cs) orelse return fail(init.io, "credits must be a non-negative integer", .{});
        return cmdSpend(init, id, c);
    }
    if (std.mem.eql(u8, verb, "balance")) {
        const id = args.next() orelse return fail(init.io, "usage: budget balance <id>", .{});
        if (args.next() != null) return fail(init.io, "unexpected extra argument", .{});
        return cmdBalance(init, id);
    }
    if (std.mem.eql(u8, verb, "tree")) {
        const root = args.next() orelse return fail(init.io, "usage: budget tree <root>", .{});
        if (args.next() != null) return fail(init.io, "unexpected extra argument", .{});
        return cmdTree(init, root);
    }
    return fail(init.io, "unknown verb '{s}'", .{verb});
}
