// history_log.zig - append-only encrypted log for history persistence
const std = @import("std");
const compat = @import("compat.zig");
const crypto_mod = @import("crypto.zig");
const fs = std.Io.Dir;
const posix = compat.posix;

const CryptoContext = crypto_mod.CryptoContext;

// log entry header (unencrypted). Wire format is a fixed 40-byte LE layout,
// byte-compatible with the former 64-bit extern struct but identical on 32-bit
// and big-endian targets (#154).
const MAGIC = "ZENT"; // pzish entry
const VERSION: u8 = 1;
pub const HEADER_SIZE = 40;

pub const EntryHeader = struct {
    magic: [4]u8,
    version: u8,
    reserved: u8,
    entry_len: u16, // length of encrypted data
    instance: u8,
    sequence: u64,
    timestamp: u64,

    pub fn toBytes(self: EntryHeader) [HEADER_SIZE]u8 {
        var buf = std.mem.zeroes([HEADER_SIZE]u8);
        @memcpy(buf[0..4], &self.magic);
        buf[4] = self.version;
        buf[5] = self.reserved;
        std.mem.writeInt(u16, buf[6..8], self.entry_len, .little);
        buf[8] = self.instance;
        std.mem.writeInt(u64, buf[16..24], self.sequence, .little);
        std.mem.writeInt(u64, buf[24..32], self.timestamp, .little);
        return buf;
    }

    pub fn fromBytes(buf: [HEADER_SIZE]u8) EntryHeader {
        return .{
            .magic = buf[0..4].*,
            .version = buf[4],
            .reserved = buf[5],
            .entry_len = std.mem.readInt(u16, buf[6..8], .little),
            .instance = buf[8],
            .sequence = std.mem.readInt(u64, buf[16..24], .little),
            .timestamp = std.mem.readInt(u64, buf[24..32], .little),
        };
    }

    pub fn validate(self: EntryHeader) !void {
        if (!std.mem.eql(u8, &self.magic, MAGIC)) {
            return error.InvalidMagic;
        }
        if (self.version != VERSION) {
            return error.UnsupportedVersion;
        }
    }

    /// AAD (additional authenticated data) for encrypt/decrypt: the header
    /// minus entry_len (which changes after encryption and isn't known yet
    /// at encrypt time), manually serialized to avoid extern-struct padding
    /// bytes leaking into the authenticated data. This is the ONE owner of
    /// the 24-byte layout — every encrypt/decrypt site must call this so
    /// they can never drift apart (drift = silent auth failure = dropped
    /// history entries).
    pub fn aad(self: EntryHeader) [24]u8 {
        var buf: [24]u8 = undefined;
        @memcpy(buf[0..4], &self.magic);
        buf[4] = self.version;
        buf[5] = self.reserved;
        // skip entry_len (bytes 6-7)
        buf[6] = self.instance;
        buf[7] = 0; // padding
        std.mem.writeInt(u64, buf[8..16], self.sequence, .little);
        std.mem.writeInt(u64, buf[16..24], self.timestamp, .little);
        return buf;
    }
};

// entry data (encrypted)
pub const EntryData = struct {
    command_hash: u64,
    command: []const u8,
    exit_code: u8,
    flags: u8,
    frequency: u16,
    timestamp: u64, // from log header, 0 = not set

    pub fn serialize(self: EntryData, allocator: std.mem.Allocator) ![]u8 {
        // format: hash(8) + cmd_len(2) + cmd + exit(1) + flags(1) + freq(2)
        const total_len = 8 + 2 + self.command.len + 1 + 1 + 2;
        var buf = try allocator.alloc(u8, total_len);
        errdefer allocator.free(buf);

        var pos: usize = 0;

        // hash
        std.mem.writeInt(u64, buf[pos..][0..8], self.command_hash, .little);
        pos += 8;

        // command length (u16 on disk) — fail closed rather than @intCast-panic
        if (self.command.len > std.math.maxInt(u16)) return error.CommandTooLong;
        std.mem.writeInt(u16, buf[pos..][0..2], @intCast(self.command.len), .little);
        pos += 2;

        // command
        @memcpy(buf[pos .. pos + self.command.len], self.command);
        pos += self.command.len;

        // exit code
        buf[pos] = self.exit_code;
        pos += 1;

        // flags
        buf[pos] = self.flags;
        pos += 1;

        // frequency
        std.mem.writeInt(u16, buf[pos..][0..2], self.frequency, .little);

        return buf;
    }

    pub fn deserialize(data: []const u8, allocator: std.mem.Allocator) !EntryData {
        if (data.len < 14) return error.InvalidEntryData; // min: 8+2+0+1+1+2

        var pos: usize = 0;

        const command_hash = std.mem.readInt(u64, data[pos..][0..8], .little);
        pos += 8;

        const command_len = std.mem.readInt(u16, data[pos..][0..2], .little);
        pos += 2;

        if (pos + command_len + 4 > data.len) return error.InvalidEntryData;

        const command = try allocator.dupe(u8, data[pos .. pos + command_len]);
        errdefer allocator.free(command);
        pos += command_len;

        const exit_code = data[pos];
        pos += 1;

        const flags = data[pos];
        pos += 1;

        const frequency = std.mem.readInt(u16, data[pos..][0..2], .little);

        return EntryData{
            .command_hash = command_hash,
            .command = command,
            .exit_code = exit_code,
            .flags = flags,
            .frequency = frequency,
            .timestamp = 0, // filled from header after deserialize
        };
    }
};

/// append-only log writer
pub const LogWriter = struct {
    crypto: *CryptoContext,
    log_dir: []const u8,
    allocator: std.mem.Allocator,
    instance_id: u8,
    sequence: u64,

    pub fn init(
        allocator: std.mem.Allocator,
        crypto: *CryptoContext,
    ) !LogWriter {
        const log_dir = try getLogDir(allocator);
        errdefer allocator.free(log_dir);

        // ensure directory chain exists (fresh HOME may lack ~/.config)
        try fs.cwd().createDirPath(compat.io(), log_dir);

        // generate instance id
        const instance_id = generateInstanceId();

        return LogWriter{
            .crypto = crypto,
            .log_dir = log_dir,
            .allocator = allocator,
            .instance_id = instance_id,
            .sequence = 0,
        };
    }

    pub fn deinit(self: *LogWriter) void {
        self.allocator.free(self.log_dir);
    }

    /// append entry to log atomically
    pub fn append(self: *LogWriter, entry: EntryData) !void {
        // serialize entry data
        const plaintext = try entry.serialize(self.allocator);
        defer self.allocator.free(plaintext);

        // create header (entry_len will be set after encryption)
        // zero-initialize so implicit extern-struct padding bytes are not
        // undefined stack garbage written to disk
        var header = std.mem.zeroes(EntryHeader);
        header.magic = MAGIC[0..4].*;
        header.version = VERSION;
        header.reserved = 0;
        header.entry_len = 0; // placeholder
        header.instance = self.instance_id;
        header.sequence = self.sequence;
        header.timestamp = if (entry.timestamp > 0) entry.timestamp else @intCast(@max(0, @min(compat.timestamp(), std.math.maxInt(u64))));

        // AAD from metadata fields (shared owner: EntryHeader.aad())
        const aad_buf = header.aad();

        // encrypt entry
        const encrypted = try self.crypto.encrypt(plaintext, &aad_buf);
        defer self.allocator.free(encrypted);

        // update header with actual encrypted length (u16) — fail closed
        if (encrypted.len > std.math.maxInt(u16)) return error.CommandTooLong;
        header.entry_len = @intCast(encrypted.len);

        // get log file path
        const log_path = try std.fmt.allocPrint(self.allocator, "{s}/current.log.enc", .{self.log_dir});
        defer self.allocator.free(log_path);

        // Build the whole record (header + ciphertext) contiguously and append
        // it with a SINGLE O_APPEND write. file.length() then writePositionalAll
        // at that offset is a TOCTOU race: two shells sharing the history read
        // the same end offset and overwrite each other's entries (concurrent-
        // write data loss). With O_APPEND the kernel does
        // seek-to-end + write as one atomic step, and a single write of a small
        // (<PIPE_BUF) record is not interleaved with other appenders.
        const header_bytes = header.toBytes();
        const record = try self.allocator.alloc(u8, header_bytes.len + encrypted.len);
        defer self.allocator.free(record);
        @memcpy(record[0..header_bytes.len], &header_bytes);
        @memcpy(record[header_bytes.len..], encrypted);

        const fd = try compat.posix.open(log_path, .{
            .ACCMODE = .WRONLY,
            .APPEND = true,
            .CREAT = true,
        }, 0o600);
        defer compat.posix.close(fd);

        var written: usize = 0;
        while (written < record.len) {
            written += try compat.posix.write(fd, record[written..]);
        }
        // No per-command fsync: interactive history is a best-effort UI log,
        // and syncing on every prompt adds measurable latency (#257). The
        // O_APPEND write is atomic; the OS flushes the page cache on its own.

        // increment sequence
        self.sequence += 1;
    }
};

/// log reader
pub const LogReader = struct {
    crypto: *CryptoContext,
    log_dir: []const u8,
    allocator: std.mem.Allocator,

    pub fn init(
        allocator: std.mem.Allocator,
        crypto: *CryptoContext,
    ) !LogReader {
        const log_dir = try getLogDir(allocator);

        return LogReader{
            .crypto = crypto,
            .log_dir = log_dir,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *LogReader) void {
        self.allocator.free(self.log_dir);
    }

    /// read all entries from current.log.enc
    pub fn readAll(self: *LogReader) ![]EntryData {
        var end_offset: u64 = 0;
        return self.readAllTracked(&end_offset);
    }

    /// read all entries and report final file offset
    pub fn readAllTracked(self: *LogReader, end_offset: *u64) ![]EntryData {
        return self.readAllImpl(end_offset, false);
    }

    /// Strict variant used for password verification: propagate decryption
    /// failures as `AuthenticationFailed` instead of silently skipping entries
    /// (which made `chpw` accept any wrong old password, #144).
    pub fn readAllStrict(self: *LogReader) ![]EntryData {
        var end_offset: u64 = 0;
        return self.readAllImpl(&end_offset, true);
    }

    fn readAllImpl(self: *LogReader, end_offset: *u64, strict: bool) ![]EntryData {
        var entries = try std.ArrayList(EntryData).initCapacity(self.allocator, 100);
        errdefer {
            for (entries.items) |entry| {
                self.allocator.free(entry.command);
            }
            entries.deinit(self.allocator);
        }

        // read current.log.enc
        const log_path = try std.fmt.allocPrint(self.allocator, "{s}/current.log.enc", .{self.log_dir});
        defer self.allocator.free(log_path);

        if (strict) {
            self.readFileFromStrict(log_path, &entries, 0, end_offset) catch |err| {
                if (err == error.FileNotFound) return entries.toOwnedSlice(self.allocator);
                return err;
            };
        } else {
            self.readFileFrom(log_path, &entries, 0, end_offset) catch |err| {
                // Missing/corrupt history is tolerated; resource errors are not.
                if (err == error.OutOfMemory) return err;
                if (err == error.AccessDenied) return err;
            };
        }

        return entries.toOwnedSlice(self.allocator);
    }

    /// read entries appended after the given offset
    pub fn readFrom(self: *LogReader, offset: u64, end_offset: *u64) ![]EntryData {
        var entries = try std.ArrayList(EntryData).initCapacity(self.allocator, 16);
        errdefer {
            for (entries.items) |entry| {
                self.allocator.free(entry.command);
            }
            entries.deinit(self.allocator);
        }

        const log_path = try std.fmt.allocPrint(self.allocator, "{s}/current.log.enc", .{self.log_dir});
        defer self.allocator.free(log_path);

        self.readFileFrom(log_path, &entries, offset, end_offset) catch |err| {
            if (err == error.OutOfMemory) return err;
            if (err == error.AccessDenied) return err;
        };

        return entries.toOwnedSlice(self.allocator);
    }

    fn readFileFrom(self: *LogReader, path: []const u8, entries: *std.ArrayList(EntryData), start_offset: u64, end_offset: *u64) !void {
        return self.readFileFromImpl(path, entries, start_offset, end_offset, false);
    }

    fn readFileFromStrict(self: *LogReader, path: []const u8, entries: *std.ArrayList(EntryData), start_offset: u64, end_offset: *u64) !void {
        return self.readFileFromImpl(path, entries, start_offset, end_offset, true);
    }

    fn readFileFromImpl(self: *LogReader, path: []const u8, entries: *std.ArrayList(EntryData), start_offset: u64, end_offset: *u64, strict: bool) !void {
        const file = try fs.openFileAbsolute(compat.io(), path, .{});
        defer file.close(compat.io());

        var pos: u64 = start_offset;
        var valid_end: u64 = start_offset;

        while (true) {
            // read header into a local buffer; only advance `pos` once the
            // whole record is valid so a truncated tail cannot corrupt the
            // committed end_offset (#154).
            var header_bytes: [HEADER_SIZE]u8 = undefined;
            const n = file.readPositionalAll(compat.io(), &header_bytes, pos) catch |err| {
                if (err == error.EndOfStream) break;
                return err;
            };
            if (n < HEADER_SIZE) break; // eof or truncated header
            const header = EntryHeader.fromBytes(header_bytes);
            header.validate() catch break; // corrupted/old format
            if (header.entry_len > 1024 * 1024) break; // implausible record
            const record_end = pos + HEADER_SIZE + header.entry_len;

            // read encrypted data
            const encrypted = try self.allocator.alloc(u8, header.entry_len);
            defer self.allocator.free(encrypted);

            const data_read = file.readPositionalAll(compat.io(), encrypted, pos + HEADER_SIZE) catch |err| {
                if (err == error.EndOfStream) break;
                return err;
            };
            if (data_read < header.entry_len) break; // truncated entry
            pos = record_end;
            valid_end = record_end;

            // AAD same as during encryption (shared owner: EntryHeader.aad())
            const aad_buf = header.aad();

            // decrypt (silently skip entries from old keys in normal reads;
            // strict verification fails closed with AuthenticationFailed)
            const plaintext = self.crypto.decrypt(encrypted, &aad_buf) catch {
                if (strict) return error.AuthenticationFailed;
                continue;
            };
            defer self.allocator.free(plaintext);

            // deserialize (silently skip malformed entries)
            var entry = EntryData.deserialize(plaintext, self.allocator) catch {
                continue;
            };
            entry.timestamp = header.timestamp;

            try entries.append(self.allocator, entry);
        }

        end_offset.* = valid_end;
    }
};

fn getLogDir(allocator: std.mem.Allocator) ![]u8 {
    const home = posix.getenv("HOME") orelse return error.NoHomeDir;
    return std.fmt.allocPrint(allocator, "{s}/.config/zish/history.d", .{home});
}

/// read all entries with a specific key (for password change)
pub fn readAllWithKey(allocator: std.mem.Allocator, key: [32]u8) ![]EntryData {
    var temp_crypto = try CryptoContext.initWithKey(allocator, key);
    defer temp_crypto.deinit();

    var reader = try LogReader.init(allocator, &temp_crypto);
    defer reader.deinit();

    return reader.readAllStrict();
}

fn generateInstanceId() u8 {
    const pid = compat.posix.getpid();
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(std.mem.asBytes(&pid));
    var hostname_buf: [posix.HOST_NAME_MAX]u8 = undefined;
    if (posix.gethostname(&hostname_buf)) |hostname| {
        hasher.update(hostname);
    } else |_| {}
    return @truncate(hasher.final());
}

// tests
test "serialize and deserialize entry" {
    const allocator = std.testing.allocator;

    const original = EntryData{
        .command_hash = 12345,
        .command = "echo test",
        .exit_code = 0,
        .flags = 1,
        .frequency = 5,
        .timestamp = 0,
    };

    const serialized = try original.serialize(allocator);
    defer allocator.free(serialized);

    const deserialized = try EntryData.deserialize(serialized, allocator);
    defer allocator.free(deserialized.command);

    try std.testing.expectEqual(original.command_hash, deserialized.command_hash);
    try std.testing.expectEqualStrings(original.command, deserialized.command);
    try std.testing.expectEqual(original.exit_code, deserialized.exit_code);
    try std.testing.expectEqual(original.flags, deserialized.flags);
    try std.testing.expectEqual(original.frequency, deserialized.frequency);
}

test "serialize fails closed on a command too long for the u16 length field" {
    const allocator = std.testing.allocator;
    // Before the guard, @intCast of a >65535-byte command aborted the shell
    // under release=safe. Now it returns an error and the entry is skipped.
    const big = try allocator.alloc(u8, 70000);
    defer allocator.free(big);
    @memset(big, 'a');
    const entry = EntryData{
        .command_hash = 1,
        .command = big,
        .exit_code = 0,
        .flags = 0,
        .frequency = 1,
        .timestamp = 0,
    };
    try std.testing.expectError(error.CommandTooLong, entry.serialize(allocator));
}

test "EntryHeader.aad is stable and matches across independently-built headers" {
    // Two headers built with the same field values (as encrypt/decrypt sites
    // do independently — one from a freshly-constructed header when writing,
    // one from a header read back off disk) must produce byte-identical AAD.
    var h1 = std.mem.zeroes(EntryHeader);
    h1.magic = MAGIC[0..4].*;
    h1.version = VERSION;
    h1.reserved = 0;
    h1.entry_len = 999; // must NOT affect the AAD
    h1.instance = 42;
    h1.sequence = 7;
    h1.timestamp = 1234567890;
    var h2 = std.mem.zeroes(EntryHeader);
    h2.magic = MAGIC[0..4].*;
    h2.version = VERSION;
    h2.reserved = 0;
    h2.entry_len = 0; // different entry_len than h1
    h2.instance = 42;
    h2.sequence = 7;
    h2.timestamp = 1234567890;
    const bytes = h1.toBytes();
    const decoded = EntryHeader.fromBytes(bytes);
    try std.testing.expectEqual(h1.sequence, decoded.sequence);
    try std.testing.expectEqual(h1.timestamp, decoded.timestamp);
    try std.testing.expectEqual(h1.entry_len, decoded.entry_len);
    try std.testing.expectEqualSlices(u8, &h1.aad(), &h2.aad());

    // spot-check the layout: magic, version, reserved, instance, 0-pad,
    // sequence (LE u64), timestamp (LE u64) = 24 bytes.
    const a = h1.aad();
    try std.testing.expectEqual(@as(usize, 24), a.len);
    try std.testing.expectEqualSlices(u8, MAGIC, a[0..4]);
    try std.testing.expectEqual(VERSION, a[4]);
    try std.testing.expectEqual(@as(u8, 0), a[5]);
    try std.testing.expectEqual(@as(u8, 42), a[6]);
    try std.testing.expectEqual(@as(u8, 0), a[7]);
    try std.testing.expectEqual(@as(u64, 7), std.mem.readInt(u64, a[8..16], .little));
    try std.testing.expectEqual(@as(u64, 1234567890), std.mem.readInt(u64, a[16..24], .little));
}

test "encrypt/decrypt roundtrip using shared EntryHeader.aad()" {
    // Proves the single aad() owner produces AAD that authenticates
    // correctly on both the encrypt side and the decrypt side, exercising
    // exactly the mechanism the four call sites depend on.
    const allocator = std.testing.allocator;

    var ctx = try CryptoContext.init(allocator);
    defer ctx.deinit();

    var header = std.mem.zeroes(EntryHeader);
    header.magic = MAGIC[0..4].*;
    header.version = VERSION;
    header.reserved = 0;
    header.instance = 3;
    header.sequence = 99;
    header.timestamp = 42;

    const entry = EntryData{
        .command_hash = 555,
        .command = "ls -la",
        .exit_code = 0,
        .flags = 0,
        .frequency = 1,
        .timestamp = header.timestamp,
    };
    const plaintext = try entry.serialize(allocator);
    defer allocator.free(plaintext);

    // encrypt side builds AAD from the header it just constructed
    const encrypt_aad = header.aad();
    const encrypted = try ctx.encrypt(plaintext, &encrypt_aad);
    defer allocator.free(encrypted);

    // decrypt side rebuilds an equivalent header (as if read back off disk)
    // and independently derives AAD from it
    var header_from_disk = std.mem.zeroes(EntryHeader);
    header_from_disk.magic = header.magic;
    header_from_disk.version = header.version;
    header_from_disk.reserved = header.reserved;
    header_from_disk.entry_len = @intCast(encrypted.len); // set post-encryption, as on disk
    header_from_disk.instance = header.instance;
    header_from_disk.sequence = header.sequence;
    header_from_disk.timestamp = header.timestamp;

    const decrypt_aad = header_from_disk.aad();
    const decrypted = try ctx.decrypt(encrypted, &decrypt_aad);
    defer allocator.free(decrypted);

    const roundtripped = try EntryData.deserialize(decrypted, allocator);
    defer allocator.free(roundtripped.command);

    try std.testing.expectEqual(entry.command_hash, roundtripped.command_hash);
    try std.testing.expectEqualStrings(entry.command, roundtripped.command);
    try std.testing.expectEqual(entry.exit_code, roundtripped.exit_code);
    try std.testing.expectEqual(entry.flags, roundtripped.flags);
    try std.testing.expectEqual(entry.frequency, roundtripped.frequency);
}

// test disabled: uses real ~/.config/zish/history.d path, not isolated
// TODO: refactor to use temp directory for test isolation

test "readAllStrict fails closed on wrong password key (#144)" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // tmpDir lives under .zig-cache/tmp/<sub_path> relative to cwd; build an
    // absolute path portably (Dir.realPath is unsupported on NetBSD/OpenBSD).
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = try posix.getcwd(&cwd_buf);
    const log_dir = try std.fmt.allocPrint(allocator, "{s}/.zig-cache/tmp/{s}/history.d", .{ cwd, tmp.sub_path[0..] });
    defer allocator.free(log_dir);
    try tmp.dir.createDirPath(compat.io(), "history.d");

    var key_a: [32]u8 = undefined;
    var key_b: [32]u8 = undefined;
    @memset(&key_a, 0x11);
    @memset(&key_b, 0x22);
    var ctx_a = try CryptoContext.initWithKey(allocator, key_a);
    defer ctx_a.deinit();
    var reader_a = try LogReader.init(allocator, &ctx_a);
    defer reader_a.deinit();

    var header = std.mem.zeroes(EntryHeader);
    header.magic = MAGIC[0..4].*;
    header.version = VERSION;
    header.entry_len = 32;
    header.sequence = 1;
    const plaintext = try allocator.alloc(u8, 32);
    defer allocator.free(plaintext);
    @memset(plaintext, 'x');
    const encrypted = try ctx_a.encrypt(plaintext, &header.aad());
    defer allocator.free(encrypted);
    header.entry_len = @intCast(encrypted.len);

    const log_path = try std.fmt.allocPrint(allocator, "{s}/current.log.enc", .{log_dir});
    defer allocator.free(log_path);
    var pz: [std.fs.max_path_bytes:0]u8 = undefined;
    const pathz = std.fmt.bufPrintSentinel(&pz, "{s}", .{log_path}, 0) catch return;
    const file = try fs.createFileAbsolute(compat.io(), log_path, .{ .truncate = true });
    defer file.close(compat.io());
    const header_bytes = header.toBytes();
    try compat.writeAll(file, &header_bytes);
    try compat.writeAll(file, encrypted);
    try tmp.dir.access(compat.io(), "history.d/current.log.enc", .{});
    _ = pathz;

    // Read with a wrong key through an isolated LogReader: strict mode must
    // reject it, while tolerant reads skip undecryptable entries.
    var ctx_b = try CryptoContext.initWithKey(allocator, key_b);
    defer ctx_b.deinit();
    var reader_b = LogReader{
        .crypto = &ctx_b,
        .log_dir = try allocator.dupe(u8, log_dir),
        .allocator = allocator,
    };
    defer reader_b.deinit();
    try std.testing.expectError(error.AuthenticationFailed, reader_b.readAllStrict());
    const tolerated = try reader_b.readAll();
    defer allocator.free(tolerated);
    try std.testing.expectEqual(@as(usize, 0), tolerated.len);
}
