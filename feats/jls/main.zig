// jls - terse JSONL operations. Kills json.loads-per-line.
//   jls FILE             count records (non-empty lines)
//   jls -k key FILE      print value of top-level key per record
// Minimal scanner (no full JSON dep): finds "key" : then captures the scalar up to , or }.
const std = @import("std");
const feat = @import("lib/feat.zig");

/// Decode a JSON string token (including inside quotes) into `out`; returns
/// false if the string is malformed.
fn decodeJsonString(s: []const u8, out: *std.ArrayListUnmanaged(u8)) bool {
    if (s.len < 2 or s[0] != '"' or s[s.len - 1] != '"') return false;
    var i: usize = 1;
    while (i < s.len - 1) {
        if (s[i] == '\\') {
            i += 1;
            if (i >= s.len - 1) return false;
            switch (s[i]) {
                'n' => out.append(std.heap.page_allocator, '\n') catch return false,
                't' => out.append(std.heap.page_allocator, '\t') catch return false,
                'r' => out.append(std.heap.page_allocator, '\r') catch return false,
                'u' => {
                    if (i + 4 >= s.len - 1) return false;
                    const cp = std.fmt.parseInt(u21, s[i + 1 .. i + 5], 16) catch return false;
                    var ub: [4]u8 = undefined;
                    const ln = std.unicode.utf8Encode(cp, &ub) catch return false;
                    out.appendSlice(std.heap.page_allocator, ub[0..ln]) catch return false;
                    i += 4;
                },
                else => out.append(std.heap.page_allocator, s[i]) catch return false,
            }
            i += 1;
        } else {
            out.append(std.heap.page_allocator, s[i]) catch return false;
            i += 1;
        }
    }
    return true;
}

/// Scan the end of a JSON value starting at `start`, respecting strings and
/// nested objects/arrays so commas and braces inside them are not delimiters.
fn valueEnd(line: []const u8, start: usize) ?usize {
    if (start >= line.len) return null;
    if (line[start] == '"') {
        var i = start + 1;
        while (i < line.len) {
            if (line[i] == '\\') {
                i += 2;
                continue;
            }
            if (line[i] == '"') return i + 1;
            i += 1;
        }
        return null;
    }
    var depth: usize = 0;
    var i = start;
    while (i < line.len) {
        const c = line[i];
        if (c == '"') {
            i += 1;
            while (i < line.len) {
                if (line[i] == '\\') {
                    i += 2;
                    continue;
                }
                if (line[i] == '"') {
                    i += 1;
                    break;
                }
                i += 1;
            }
            continue;
        }
        if (c == '{' or c == '[') {
            depth += 1;
        } else if (c == '}' or c == ']') {
            if (depth == 0) return i;
            depth -= 1;
            if (depth == 0) return i + 1;
        } else if (depth == 0 and (c == ',' or c == '\n')) {
            return i;
        }
        i += 1;
    }
    return if (depth == 0) line.len else null;
}

/// Find a top-level key's raw JSON value in an object line, handling quoted
/// strings with commas/braces and nested objects/arrays (#265).
fn findKeyValue(line: []const u8, key: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len < 2 or trimmed[0] != '{') return null;
    var i: usize = 1;
    while (i < trimmed.len) {
        while (i < trimmed.len and (trimmed[i] == ' ' or trimmed[i] == '\t')) i += 1;
        if (i >= trimmed.len or trimmed[i] == '}') break;
        if (trimmed[i] != '"') return null;
        const ks = i;
        const ke = valueEnd(trimmed, ks) orelse return null;
        var decoded: std.ArrayListUnmanaged(u8) = .empty;
        defer decoded.deinit(std.heap.page_allocator);
        if (!decodeJsonString(trimmed[ks..ke], &decoded)) return null;
        i = ke;
        while (i < trimmed.len and (trimmed[i] == ' ' or trimmed[i] == '\t')) i += 1;
        if (i >= trimmed.len or trimmed[i] != ':') return null;
        i += 1;
        while (i < trimmed.len and (trimmed[i] == ' ' or trimmed[i] == '\t')) i += 1;
        const vs = i;
        const ve = valueEnd(trimmed, vs) orelse return null;
        if (std.mem.eql(u8, decoded.items, key)) {
            return std.mem.trim(u8, trimmed[vs..ve], " \t\r");
        }
        i = ve;
        while (i < trimmed.len and (trimmed[i] == ' ' or trimmed[i] == '\t')) i += 1;
        if (i < trimmed.len and trimmed[i] == ',') i += 1 else break;
    }
    return null;
}

pub fn main(init: std.process.Init) void {
    feat.restoreSigpipe();
    const alloc = init.gpa;
    const argv = init.minimal.args.toSlice(init.arena.allocator()) catch return;
    var key: ?[]const u8 = null;
    var path: ?[]const u8 = null;
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        if (std.mem.eql(u8, a, "-k")) {
            i += 1;
            if (i >= argv.len) {
                var eb: [256]u8 = undefined;
                var ew = std.Io.File.stderr().writer(init.io, &eb);
                ew.interface.writeAll("jls: -k requires a key\n") catch {};
                ew.flush() catch {};
                std.process.exit(2);
            }
            key = argv[i];
        } else if (path == null) path = a;
    }

    const data: []const u8 = if (path) |p|
        std.Io.Dir.cwd().readFileAlloc(init.io, p, alloc, .limited(1 << 30)) catch return
    else blk: {
        // never block an agent on a terminal: no file + stdin is a tty
        if (feat.stdinIsTty(init.io)) {
            var eb: [256]u8 = undefined;
            var ew = std.Io.File.stderr().writer(init.io, &eb);
            ew.interface.writeAll("jls: no input (stdin is a terminal)\n") catch {};
            ew.flush() catch {};
            std.process.exit(2);
        }
        break :blk feat.slurpStdin(alloc, init.io) catch return;
    };
    defer alloc.free(data);

    var ob: [8192]u8 = undefined;
    var w = std.Io.File.stdout().writer(init.io, &ob);

    if (key) |k| {
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            if (findKeyValue(line, k)) |v| {
                if (v.len >= 2 and v[0] == '"' and v[v.len - 1] == '"') {
                    w.interface.writeAll(v[1 .. v.len - 1]) catch {};
                } else {
                    w.interface.writeAll(v) catch {};
                }
                w.interface.writeByte('\n') catch {};
            }
        }
    } else {
        var n: u64 = 0;
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |line| {
            if (line.len > 0) n += 1;
        }
        w.interface.print("{d}\n", .{n}) catch {};
    }
    w.flush() catch {};
}
