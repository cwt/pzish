//! NetBSD sandbox backend — no native path-write restriction backend yet.
//!
//! NetBSD's kauth(9)/secmodel hooks are kernel-side policy interfaces, not a
//! userspace path-write sandbox comparable to Landlock/Seatbelt; claiming a
//! restrictive profile here would be dishonest. Keep fail-closed explicit
//! `Unsupported` until a native backend is evaluated and tested.

const builtin = @import("builtin");

pub fn probe() i64 {
    return -1;
}

pub fn available() bool {
    return false;
}

pub fn apply(_: []const [*:0]const u8) error{Unsupported}!void {
    _ = builtin.os.tag;
    return error.Unsupported;
}
