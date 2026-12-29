// mcpc - call one MCP tool and get its result, once, from any pzish script.
//   mcpc [-t SECS] [-q] TOOL [JSON] -- CMD [ARGS...]
//
//   mcpc dex_tools_quote '{"params":{"input":"200000transfer/channel-18/erc20:0xa00C...","into":"penumbra"}}' \
//        -- penumbra-mcp --home /data/mcp serve --pcli-home /data/none --account 0
//   → {"height":...,"output":"75.5798penumbra","price":0.0003779,...}
//
// The result object is printed as one line of JSON, so `mcpc ... | jget price`
// composes; `-q` prints nothing and leaves the answer in the exit status.
//
// Why a feat: an MCP server is a *session* — stdin in, stdout out, one JSON-RPC
// object per line — and a shell cannot hold that. Piping a hand-written
// initialize + tools/call at a server and hoping the replies flush before stdin
// closes is what this replaces: the write end stays open until the matching
// response arrives, so a tool that takes 30 s (a cold liquidity-graph rebuild,
// say) is answered rather than truncated. `-t` bounds that wait.
//
const std = @import("std");
const feat = @import("lib/feat.zig");

fn nowMs(io: std.Io) i64 {
    return feat.monotonicMs(io);
}

const MAX_LINE = 16 * 1024 * 1024;

/// End index (exclusive) of the JSON value starting at s[i], by bracket
/// matching that respects strings.
fn valueEnd(s: []const u8, i: usize) ?usize {
    if (i >= s.len) return null;
    switch (s[i]) {
        '"' => {
            var j = i + 1;
            while (j < s.len) : (j += 1) {
                if (s[j] == '\\') {
                    j += 1;
                    continue;
                }
                if (s[j] == '"') return j + 1;
            }
            return null;
        },
        '{', '[' => {
            const close: u8 = if (s[i] == '{') '}' else ']';
            var depth: usize = 0;
            var in_str = false;
            var j = i;
            while (j < s.len) : (j += 1) {
                const c = s[j];
                if (in_str) {
                    if (c == '\\') {
                        j += 1;
                        continue;
                    }
                    if (c == '"') in_str = false;
                    continue;
                }
                if (c == '"') in_str = true else if (c == s[i]) depth += 1 else if (c == close) {
                    depth -= 1;
                    if (depth == 0) return j + 1;
                }
            }
            return null;
        },
        else => {
            var j = i;
            while (j < s.len and s[j] != ',' and s[j] != '}' and s[j] != ']' and s[j] != '\n') j += 1;
            return j;
        },
    }
}

/// The JSON value following object key `key` (quoted, e.g. "\"result\"") with
/// optional whitespace around the colon. Returns the slice of the value text.
const ValueSpan = struct { start: usize, end: usize };

fn keyValueSpan(s: []const u8, key: []const u8, from: usize) ?ValueSpan {
    var at = from;
    while (std.mem.indexOfPos(u8, s, at, key)) |i| {
        var j = i + key.len;
        while (j < s.len and (s[j] == ' ' or s[j] == '\t')) j += 1;
        if (j < s.len and s[j] == ':') {
            j += 1;
            while (j < s.len and (s[j] == ' ' or s[j] == '\t')) j += 1;
            const end = valueEnd(s, j) orelse return null;
            return .{ .start = j, .end = end };
        }
        at = i + key.len;
    }
    return null;
}

/// The `result` value of a response line that carries `"id":ID`.
fn resultOf(line: []const u8, id: usize) ?[]const u8 {
    // Match `"id" : <id>` with optional JSON whitespace; don't accept a prefix
    // like `"id":20` for id 2.
    var matched_id = false;
    var search_at: usize = 0;
    while (std.mem.indexOfPos(u8, line, search_at, "\"id\"")) |i| {
        var j = i + 4;
        while (j < line.len and (line[j] == ' ' or line[j] == '\t')) j += 1;
        if (j < line.len and line[j] == ':') {
            j += 1;
            while (j < line.len and (line[j] == ' ' or line[j] == '\t')) j += 1;
            const ds = j;
            while (j < line.len and line[j] >= '0' and line[j] <= '9') j += 1;
            if (j > ds) {
                if (std.fmt.parseInt(usize, line[ds..j], 10)) |v| {
                    if (v == id) {
                        matched_id = true;
                        break;
                    }
                } else |_| {}
            }
        }
        search_at = i + 4;
    }
    if (!matched_id) return null;
    if (keyValueSpan(line, "\"result\"", 0)) |sp| return line[sp.start..sp.end];
    if (keyValueSpan(line, "\"error\"", 0)) |sp| return line[sp.start..sp.end];
    return null;
}
/// Unescape the JSON string body at s (between the quotes) into `out`.
fn unescape(alloc: std.mem.Allocator, s: []const u8) []const u8 {
    var b: std.ArrayListUnmanaged(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\' and i + 1 < s.len) {
            i += 1;
            const c: u8 = switch (s[i]) {
                'n' => '\n',
                't' => '\t',
                'r' => '\r',
                'b' => 8,
                'f' => 12,
                else => s[i],
            };
            b.append(alloc, c) catch {};
        } else {
            b.append(alloc, s[i]) catch {};
        }
    }
    return b.items;
}

/// The tool's *answer* out of the MCP envelope: structuredContent when the
/// server sends it, else the first content[].text (unescaped, so a JSON payload
/// stays JSON and a plain message stays a message). Falls back to the envelope
/// itself when neither is present.
fn payload(alloc: std.mem.Allocator, result: []const u8) []const u8 {
    if (keyValueSpan(result, "\"structuredContent\"", 0)) |sp| {
        return result[sp.start..sp.end];
    }
    if (keyValueSpan(result, "\"text\"", 0)) |sp| {
        if (sp.end >= sp.start + 2 and result[sp.start] == '"' and result[sp.end - 1] == '"')
            return unescape(alloc, result[sp.start + 1 .. sp.end - 1]);
    }
    return result;
}

pub fn main(init: std.process.Init) void {
    feat.restoreSigpipe();
    const alloc = std.heap.page_allocator;
    const arena = init.arena.allocator();
    const argv = init.minimal.args.toSlice(arena) catch return;

    var timeout_s: u32 = 90;
    var quiet = false;
    var tool: ?[]const u8 = null;
    var json: ?[]const u8 = null;
    var cmd_at: ?usize = null;
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        if (std.mem.eql(u8, a, "--") and cmd_at == null and tool != null) {
            cmd_at = i + 1;
            break;
        } else if (std.mem.eql(u8, a, "-t")) {
            i += 1;
            timeout_s = if (i < argv.len) (std.fmt.parseInt(u32, argv[i], 10) catch 90) else 90;
            // Clamp to a value whose millisecond conversion fits i32 for poll(2).
            if (timeout_s > 2_000_000) timeout_s = 2_000_000;
        } else if (std.mem.eql(u8, a, "-q")) {
            quiet = true;
        } else if (tool == null) {
            tool = a;
        } else if (json == null) {
            json = a;
        }
    }
    const t = tool orelse {
        _ = feat.err(init.io, "usage: mcpc [-t SECS] [-q] TOOL [JSON] -- CMD [ARGS...]\n");
        std.process.exit(feat.EXIT_USAGE);
    };
    const ca = cmd_at orelse {
        _ = feat.err(init.io, "mcpc: missing '-- CMD' (the MCP server to run)\n");
        std.process.exit(feat.EXIT_USAGE);
    };
    if (ca >= argv.len) {
        _ = feat.err(init.io, "mcpc: no command after '--'\n");
        std.process.exit(feat.EXIT_USAGE);
    }

    // Spawn the MCP server with pipes on stdin/stdout; stderr inherits.
    var child = std.process.spawn(init.io, .{
        .argv = argv[ca..],
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .inherit,
    }) catch return;
    const in_file = child.stdin orelse {
        child.kill(init.io);
        return;
    };
    const out_file = child.stdout orelse {
        child.kill(init.io);
        return;
    };

    // requests: initialize (id 1), then the tool call (id 2)
    var req: std.ArrayListUnmanaged(u8) = .empty;
    defer req.deinit(alloc);
    req.appendSlice(alloc, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2024-11-05\",\"capabilities\":{},\"clientInfo\":{\"name\":\"mcpc\",\"version\":\"1\"}}}\n") catch {};
    req.appendSlice(alloc, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"") catch {};
    feat.jsonEscape(&req, alloc, t) catch {};
    req.appendSlice(alloc, "\",\"arguments\":") catch {};
    req.appendSlice(alloc, json orelse "{}") catch {};
    req.appendSlice(alloc, "}}\n") catch {};
    in_file.writeStreamingAll(init.io, req.items) catch {};

    // read until the id:2 response arrives, or the deadline passes
    var line: std.ArrayListUnmanaged(u8) = .empty;
    defer line.deinit(alloc);
    var answer: ?[]const u8 = null;
    const start_ms = nowMs(init.io);
    var fds = [_]std.posix.pollfd{.{ .fd = out_file.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    var fbuf: [65536]u8 = undefined;
    while (answer == null) {
        const elapsed = nowMs(init.io) - start_ms;
        if (elapsed > @as(i64, timeout_s) * 1000) break;
        const remaining: i32 = @intCast(@min(@as(i64, timeout_s) * 1000 - elapsed, std.math.maxInt(i32)));
        fds[0].revents = 0;
        const pr = std.posix.poll(&fds, remaining) catch break;
        if (pr == 0) break;
        const nr = out_file.readStreaming(init.io, &.{fbuf[0..]}) catch break;
        if (nr == 0) break;
        var chunk: []const u8 = fbuf[0..nr];
        while (chunk.len > 0) {
            if (std.mem.indexOfScalar(u8, chunk, '\n')) |nl| {
                line.appendSlice(alloc, chunk[0..nl]) catch {};
                if (resultOf(line.items, 2)) |res| answer = alloc.dupe(u8, res) catch null;
                line.clearRetainingCapacity();
                chunk = chunk[nl + 1 ..];
            } else {
                line.appendSlice(alloc, chunk) catch {};
                if (line.items.len > MAX_LINE) break;
                break;
            }
        }
    }

    // the server has answered (or not): it is a one-shot session, so end it
    if (child.stdin) |s| {
        s.close(init.io);
        child.stdin = null;
    }
    if (child.stdout) |s| {
        s.close(init.io);
        child.stdout = null;
    }
    child.kill(init.io);

    const raw_answer = answer orelse {
        _ = feat.eprint(init.io, "mcpc: no response for tool {s} within {d}s\n", .{ t, timeout_s });
        std.process.exit(feat.EXIT_FAIL);
    };
    const res = payload(alloc, raw_answer);
    if (!quiet) {
        _ = feat.out(init.io, res);
        _ = feat.out(init.io, "\n");
    }
    if (std.mem.indexOf(u8, res, "\"isError\":true") != null or
        std.mem.startsWith(u8, res, "{\"code\":") or std.mem.startsWith(u8, res, "{\"message\":"))
    {
        std.process.exit(feat.EXIT_FAIL);
    }
}
