// types.zig - memory-safe core types and bounds

const std = @import("std");
const compat = @import("compat.zig");

// compile-time security bounds
// A single interactive/edit command or history entry is bounded at 64 KiB;
// script files, stdin scripts and `source` may be up to 16 MiB (#217).
pub const MAX_COMMAND_LENGTH = 64 * 1024;
pub const MAX_SCRIPT_LENGTH = 16 * 1024 * 1024;
pub const MAX_TOKEN_LENGTH = 1024;
pub const MAX_RECURSION_DEPTH = 32;

pub const MAX_PROMPT_LENGTH =
    std.fs.max_path_bytes +
    std.fs.max_name_bytes +
    compat.posix.HOST_NAME_MAX + 265;

// secure integer types to prevent overflow
pub const RecursionDepth = u8;

// bounds-checked operations
pub fn checkedAdd(comptime T: type, a: T, b: T) !T {
    const res = @addWithOverflow(a, b);
    if (res[1] != 0) return error.IntegerOverflow;
    return res[0];
}

// secure string validation
pub fn validateShellSafe(input: []const u8) !void {
    if (input.len > MAX_SCRIPT_LENGTH) return error.InputTooLong;

    for (input, 0..) |c, idx| {
        // reject dangerous characters; CRLF line endings are normalized by the lexer.
        switch (c) {
            0...31 => if (c != '\t' and c != '\n' and
                !(c == '\r' and idx + 1 < input.len and input[idx + 1] == '\n'))
                return error.ControlCharacter,
            127 => return error.DeleteCharacter,
            else => {},
        }
    }
}

// error types with security context
pub const SecurityError = error{
    IntegerOverflow,
    InputTooLong,
    ControlCharacter,
    DeleteCharacter,
    RecursionLimitExceeded,
    MemoryLimitExceeded,
    InsufficientCapability,
    UnsafeEnvironmentValue,
    CommandNotAllowed,
    InvalidParserState,
};

// compile-time assertions for security invariants
comptime {
    if (MAX_TOKEN_LENGTH > MAX_COMMAND_LENGTH) {
        @compileError("token length cannot exceed command length");
    }
    if (MAX_RECURSION_DEPTH > 255) {
        @compileError("recursion depth must fit in u8");
    }
}

test "checkedAdd catches overflow for unsigned and signed types (#157)" {
    try std.testing.expectEqual(@as(u8, 200), try checkedAdd(u8, 100, 100));
    try std.testing.expectError(error.IntegerOverflow, checkedAdd(u8, 200, 100));
    try std.testing.expectError(error.IntegerOverflow, checkedAdd(u64, std.math.maxInt(u64), 1));
    try std.testing.expectEqual(@as(i64, -3), try checkedAdd(i64, -5, 2));
    try std.testing.expectError(error.IntegerOverflow, checkedAdd(i64, std.math.minInt(i64), -1));
}
