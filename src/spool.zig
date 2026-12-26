//! Private, seekable scratch files in `/tmp`.
//! Files are created exclusively with `0o600` permissions using cryptographic
//! randomness and unlinked immediately so process exit reclaims disk space.

const std = @import("std");

pub const default_prefix = "zig-spool";
const max_prefix_len = 128;
const max_create_attempts = 4;

pub const OpenError = error{InvalidPrefix} ||
    std.Io.RandomSecureError ||
    std.Io.File.OpenError ||
    std.Io.Dir.DeleteFileError ||
    std.fmt.BufPrintError;

/// Creates an exclusive `0o600` read/write seekable temporary file under `/tmp`
/// named `/tmp/<prefix>-<32 hex chars>` using `io.randomSecure`, then unlinks
/// it immediately so the OS reclaims its storage when the file is closed or the
/// process exits.
pub fn open(io: std.Io, prefix: []const u8) OpenError!std.Io.File {
    if (!isValidPrefix(prefix)) return error.InvalidPrefix;

    var buf: [256]u8 = undefined;
    var attempt: usize = 0;
    while (attempt < max_create_attempts) : (attempt += 1) {
        var random: [16]u8 = undefined;
        try io.randomSecure(&random);
        const path = try std.fmt.bufPrint(&buf, "/tmp/{s}-{s}", .{
            prefix,
            std.fmt.bytesToHex(random, .lower),
        });
        const file = std.Io.Dir.createFileAbsolute(io, path, .{
            .read = true,
            .exclusive = true,
            .permissions = .fromMode(0o600),
        }) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
        errdefer file.close(io);
        try std.Io.Dir.deleteFileAbsolute(io, path);
        return file;
    }
    return error.PathAlreadyExists;
}

/// Opens a private unlinked spool file using `default_prefix`.
pub fn openDefault(io: std.Io) OpenError!std.Io.File {
    return open(io, default_prefix);
}

fn isValidPrefix(prefix: []const u8) bool {
    if (prefix.len == 0 or prefix.len > max_prefix_len) return false;
    if (std.mem.eql(u8, prefix, ".") or std.mem.eql(u8, prefix, "..")) return false;
    for (prefix) |byte| {
        if (byte == '/' or byte == 0) return false;
    }
    return true;
}

test "open creates a private 0o600 unlinked seekable scratch file" {
    const io = std.testing.io;

    var rand_tag: [8]u8 = undefined;
    try io.randomSecure(&rand_tag);
    var prefix_buf: [64]u8 = undefined;
    const unique_prefix = try std.fmt.bufPrint(
        &prefix_buf,
        "zig-static-host-spool-{s}",
        .{std.fmt.bytesToHex(rand_tag, .lower)},
    );

    const file = try open(io, unique_prefix);
    defer file.close(io);

    // Verify file is immediately unlinked and owner-only 0o600.
    const initial_stat = try file.stat(io);
    try std.testing.expectEqual(@as(@TypeOf(initial_stat.nlink), 0), initial_stat.nlink);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), initial_stat.permissions.toMode() & 0o777);

    // Confirm no directory entry with the unique prefix exists in /tmp.
    var tmp_dir = try std.Io.Dir.openDirAbsolute(io, "/tmp", .{ .iterate = true });
    defer tmp_dir.close(io);
    var it = tmp_dir.iterate();
    while (try it.next(io)) |entry| {
        try std.testing.expect(!std.mem.startsWith(u8, entry.name, unique_prefix));
    }

    // Write, overwrite at an offset, seek, and read back.
    const payload = "hello spool world!";
    try file.writePositionalAll(io, payload, 0);
    try file.writePositionalAll(io, "SPOOL", 6);

    const after_write = try file.stat(io);
    try std.testing.expectEqual(@as(u64, payload.len), after_write.size);

    var read_buf: [32]u8 = undefined;
    const n = try file.readPositionalAll(io, read_buf[0..payload.len], 0);
    try std.testing.expectEqual(payload.len, n);
    try std.testing.expectEqualStrings("hello SPOOL world!", read_buf[0..n]);

    // Verify seeking through File.Reader.
    var reader_buf: [64]u8 = undefined;
    var reader = file.reader(io, &reader_buf);
    try reader.seekTo(6);
    var tail: [12]u8 = undefined;
    try reader.interface.readSliceAll(&tail);
    try std.testing.expectEqualStrings("SPOOL world!", &tail);

    try reader.seekTo(0);
    var head: [5]u8 = undefined;
    try reader.interface.readSliceAll(&head);
    try std.testing.expectEqualStrings("hello", &head);
}

test "openDefault creates a working unlinked spool file" {
    const io = std.testing.io;
    const file = try openDefault(io);
    defer file.close(io);

    const stat = try file.stat(io);
    try std.testing.expectEqual(@as(@TypeOf(stat.nlink), 0), stat.nlink);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);

    try file.writePositionalAll(io, "default-spool", 0);
    var buf: [13]u8 = undefined;
    const n = try file.readPositionalAll(io, &buf, 0);
    try std.testing.expectEqualStrings("default-spool", buf[0..n]);
}

test "open rejects invalid prefixes" {
    const io = std.testing.io;
    try std.testing.expectError(error.InvalidPrefix, open(io, ""));
    try std.testing.expectError(error.InvalidPrefix, open(io, "."));
    try std.testing.expectError(error.InvalidPrefix, open(io, ".."));
    try std.testing.expectError(error.InvalidPrefix, open(io, "a/b"));
    try std.testing.expectError(error.InvalidPrefix, open(io, "bad\x00prefix"));
    const too_long: [max_prefix_len + 1]u8 = @splat('a');
    try std.testing.expectError(error.InvalidPrefix, open(io, &too_long));
}
