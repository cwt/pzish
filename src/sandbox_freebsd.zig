//! FreeBSD sandbox backend — evaluated, currently fail-closed.
//!
//! Capsicum capabilities-mode only restricts operations on *capability file
//! descriptors*; it cannot express "read anywhere, write only under these
//! roots" for arbitrary unmodified child binaries that open paths by name.
//! Entering capability mode inside pzish would instead block path-based
//! lookups for the shell itself and every exec'd tool. A transparent
//! write-root profile therefore needs a capability-fd-aware execution path,
//! not a thin cap_enter() wrapper.
//!
//! Until that design lands, restrictive profiles refuse to start with
//! `Unsupported` (fail closed) rather than claiming an unenforced sandbox.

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
