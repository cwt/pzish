// rand - a uniform integer draw, and a percentage jitter draw.
//   rand MIN MAX        uniform integer in [MIN, MAX] inclusive
//   rand -j PCT         uniform integer in [-PCT, +PCT] (size jitter)
//   rand -p PCT         true with probability PCT% (exit 0) else false (exit 1)
//
// Why a feat: uniform draws in an arbitrary range, percentage jitter, and a
// probability gate without modulo bias or leaning on the clock — uses
// std.Random.DefaultPrng seeded from fresh OS entropy via std.Io.randomSecure.
const std = @import("std");
const feat = @import("lib/feat.zig");

/// A seeded xoshiro, seeded from fresh OS entropy so two feats started in the
/// same millisecond do not draw the same sequence.
fn rng(io: std.Io) std.Random {
    var seed: [8]u8 = undefined;
    std.Io.randomSecure(io, &seed) catch {
        @memset(&seed, 0);
    };
    const prng = struct {
        var p: std.Random.DefaultPrng = undefined;
    };
    prng.p = std.Random.DefaultPrng.init(std.mem.readInt(u64, &seed, .little) ^
        (@as(u64, @intCast(feat.realMs(io))) << 20));
    return prng.p.random();
}

pub fn main(init: std.process.Init) void {
    feat.restoreSigpipe();
    const alloc = init.arena.allocator();
    const argv = init.minimal.args.toSlice(alloc) catch return;

    if (argv.len < 2) {
        _ = feat.err(init.io, "usage: rand MIN MAX | rand -j PCT | rand -p PCT\n");
        std.process.exit(feat.EXIT_USAGE);
    }

    const r = rng(init.io);

    if (std.mem.eql(u8, argv[1], "-j") or std.mem.eql(u8, argv[1], "-p")) {
        const pct = std.fmt.parseInt(u32, if (argv.len > 2) argv[2] else "0", 10) catch {
            _ = feat.err(init.io, "rand: PCT must be an integer\n");
            std.process.exit(feat.EXIT_USAGE);
        };
        if (pct > 100) {
            _ = feat.err(init.io, "rand: PCT must be 0..100\n");
            std.process.exit(feat.EXIT_USAGE);
        }
        if (std.mem.eql(u8, argv[1], "-p")) {
            // probability gate: the exit status IS the answer
            const roll = r.intRangeAtMost(u32, 0, 99);
            if (roll < pct) std.process.exit(feat.EXIT_OK);
            std.process.exit(feat.EXIT_FAIL);
        }
        const v = r.intRangeAtMost(i64, -@as(i64, pct), pct);
        _ = feat.print(init.io, "{d}\n", .{v});
        return;
    }

    const lo = std.fmt.parseInt(i64, argv[1], 10) catch {
        _ = feat.err(init.io, "rand: MIN must be an integer\n");
        std.process.exit(feat.EXIT_USAGE);
    };
    const hi = std.fmt.parseInt(i64, if (argv.len > 2) argv[2] else "99", 10) catch {
        _ = feat.err(init.io, "rand: MAX must be an integer\n");
        std.process.exit(feat.EXIT_USAGE);
    };
    if (hi < lo) {
        _ = feat.err(init.io, "rand: MAX must be >= MIN\n");
        std.process.exit(feat.EXIT_USAGE);
    }
    const v = r.intRangeAtMost(i64, lo, hi);
    _ = feat.print(init.io, "{d}\n", .{v});
}
