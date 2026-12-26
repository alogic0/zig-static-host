//! Zero-dependency HTTP helpers: RFC 5987 Content-Disposition filename encoding,
//! static MIME type mapping, and root-bounded path containment checks.

const std = @import("std");

const hex_upper = "0123456789ABCDEF";
const attachment_prefix = "attachment; filename=\"attachment\"; filename*=UTF-8''";

/// Percent-encodes `name` for use in an RFC 5987 `UTF-8''` parameter value.
/// Unreserved ASCII characters (`A-Z`, `a-z`, `0-9`, `-`, `.`, `_`, `~`) pass
/// through unchanged; all other bytes (including UTF-8 multi-byte sequences,
/// quotes, semicolons, spaces, and control characters such as CR/LF) are
/// encoded as uppercase `%XX` sequences.
pub fn encodeFilename(allocator: std.mem.Allocator, name: []const u8) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, name.len);
    try appendEncodedFilename(allocator, &out, name);
    return out.toOwnedSlice(allocator);
}

/// Builds a safe `Content-Disposition` attachment header value combining an
/// ASCII fallback `filename="attachment"` with an RFC 5987 `filename*=UTF-8''...`
/// parameter encoded via `encodeFilename`.
pub fn attachmentDisposition(allocator: std.mem.Allocator, filename: []const u8) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, attachment_prefix.len + filename.len);
    try out.appendSlice(allocator, attachment_prefix);
    try appendEncodedFilename(allocator, &out, filename);
    return out.toOwnedSlice(allocator);
}

fn appendEncodedFilename(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    name: []const u8,
) std.mem.Allocator.Error!void {
    for (name) |byte| {
        if (isUnreserved(byte)) {
            try out.append(allocator, byte);
        } else {
            try out.appendSlice(allocator, &.{ '%', hex_upper[byte >> 4], hex_upper[byte & 0x0f] });
        }
    }
}

fn isUnreserved(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or switch (byte) {
        '-', '.', '_', '~' => true,
        else => false,
    };
}

/// Maps common static web file extensions (case-insensitively) to their
/// `Content-Type` header value, falling back to `"application/octet-stream"`.
pub fn mimeType(path: []const u8) []const u8 {
    const ext = std.fs.path.extension(path);
    const types = .{
        .{ ".html", "text/html; charset=utf-8" },
        .{ ".css", "text/css" },
        .{ ".js", "text/javascript" },
        .{ ".json", "application/json" },
        .{ ".wasm", "application/wasm" },
        .{ ".png", "image/png" },
        .{ ".svg", "image/svg+xml" },
        .{ ".jpg", "image/jpeg" },
        .{ ".jpeg", "image/jpeg" },
        .{ ".webp", "image/webp" },
        .{ ".ico", "image/vnd.microsoft.icon" },
        .{ ".woff2", "font/woff2" },
        .{ ".woff", "font/woff" },
        .{ ".xml", "application/xml" },
        .{ ".txt", "text/plain" },
        .{ ".csv", "text/csv" },
    };
    inline for (types) |pair| {
        if (std.ascii.eqlIgnoreCase(ext, pair[0])) return pair[1];
    }
    return "application/octet-stream";
}

/// Reports whether `candidate` stays within `root` without escaping via prefix
/// confusion (e.g. `/srv/www-other`), parent segments (`..`), or NUL bytes.
///
/// Callers serving from disk should pass resolved/canonical paths (e.g. from
/// `std.fs.path.resolve` and `std.Io.Dir.realPathFileAlloc`).
pub fn pathWithinRoot(root: []const u8, candidate: []const u8) bool {
    if (root.len == 0 or candidate.len == 0) return false;
    if (std.mem.indexOfScalar(u8, root, 0) != null) return false;
    if (std.mem.indexOfScalar(u8, candidate, 0) != null) return false;

    const trimmed_root = std.mem.trimEnd(u8, root, "/");
    const suffix = if (trimmed_root.len == 0) blk: {
        // `root` consists solely of '/' (filesystem root).
        if (candidate[0] != '/') return false;
        break :blk candidate[1..];
    } else blk: {
        if (std.mem.eql(u8, trimmed_root, candidate)) return true;
        if (!std.mem.startsWith(u8, candidate, trimmed_root)) return false;
        if (candidate.len <= trimmed_root.len or candidate[trimmed_root.len] != '/') return false;
        break :blk candidate[trimmed_root.len + 1 ..];
    };

    var segments = std.mem.splitScalar(u8, suffix, '/');
    while (segments.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return false;
    }
    return true;
}

test "encodeFilename preserves unreserved ASCII and encodes UTF-8 and header injection syntax" {
    const a = std.testing.allocator;

    const safe = try encodeFilename(a, "Report_2026-01.v2~final.csv");
    defer a.free(safe);
    try std.testing.expectEqualStrings("Report_2026-01.v2~final.csv", safe);

    const injected = try encodeFilename(a, "a\"; café.csv\r\n");
    defer a.free(injected);
    try std.testing.expectEqualStrings("a%22%3B%20caf%C3%A9.csv%0D%0A", injected);

    const empty = try encodeFilename(a, "");
    defer a.free(empty);
    try std.testing.expectEqualStrings("", empty);

    const controls = try encodeFilename(a, "100%\x00/\\dir");
    defer a.free(controls);
    try std.testing.expectEqualStrings("100%25%00%2F%5Cdir", controls);

    const unicode = try encodeFilename(a, "отчёт-東京.csv");
    defer a.free(unicode);
    try std.testing.expectEqualStrings(
        "%D0%BE%D1%82%D1%87%D1%91%D1%82-%E6%9D%B1%E4%BA%AC.csv",
        unicode,
    );
}

test "attachmentDisposition builds full RFC 5987 header value" {
    const a = std.testing.allocator;
    const header = try attachmentDisposition(a, "leads \"clean\"; résumé.csv\r\n");
    defer a.free(header);
    try std.testing.expectEqualStrings(
        "attachment; filename=\"attachment\"; filename*=UTF-8''leads%20%22clean%22%3B%20r%C3%A9sum%C3%A9.csv%0D%0A",
        header,
    );
}

test "mimeType maps all known static extensions and falls back to octet-stream" {
    try std.testing.expectEqualStrings("text/html; charset=utf-8", mimeType("/srv/index.html"));
    try std.testing.expectEqualStrings("text/html; charset=utf-8", mimeType("INDEX.HTML"));
    try std.testing.expectEqualStrings("text/css", mimeType("assets/site.css"));
    try std.testing.expectEqualStrings("text/javascript", mimeType("assets/app.min.js"));
    try std.testing.expectEqualStrings("application/json", mimeType("/runtime-config.json"));
    try std.testing.expectEqualStrings("application/wasm", mimeType("pkg/engine.wasm"));
    try std.testing.expectEqualStrings("image/png", mimeType("logo.png"));
    try std.testing.expectEqualStrings("image/svg+xml", mimeType("icon.svg"));
    try std.testing.expectEqualStrings("image/jpeg", mimeType("hero.jpg"));
    try std.testing.expectEqualStrings("image/jpeg", mimeType("hero.JPEG"));
    try std.testing.expectEqualStrings("image/webp", mimeType("photo.webp"));
    try std.testing.expectEqualStrings("image/vnd.microsoft.icon", mimeType("favicon.ico"));
    try std.testing.expectEqualStrings("font/woff2", mimeType("inter.woff2"));
    try std.testing.expectEqualStrings("font/woff", mimeType("inter.woff"));
    try std.testing.expectEqualStrings("application/xml", mimeType("sitemap.xml"));
    try std.testing.expectEqualStrings("text/plain", mimeType("robots.txt"));
    try std.testing.expectEqualStrings("text/csv", mimeType("export.csv"));

    try std.testing.expectEqualStrings("application/octet-stream", mimeType("archive.tar.gz"));
    try std.testing.expectEqualStrings("application/octet-stream", mimeType("README"));
    try std.testing.expectEqualStrings("application/octet-stream", mimeType(""));
    try std.testing.expectEqualStrings("application/octet-stream", mimeType("dir.html/noext"));
}

test "pathWithinRoot accepts contained paths and rejects traversals and prefix escapes" {
    // Valid containment
    try std.testing.expect(pathWithinRoot("/srv/www", "/srv/www"));
    try std.testing.expect(pathWithinRoot("/srv/www", "/srv/www/"));
    try std.testing.expect(pathWithinRoot("/srv/www/", "/srv/www"));
    try std.testing.expect(pathWithinRoot("/srv/www/", "/srv/www/index.html"));
    try std.testing.expect(pathWithinRoot("/srv/www", "/srv/www/assets/app.js"));
    try std.testing.expect(pathWithinRoot("/srv/www", "/srv/www/file..name.txt"));
    try std.testing.expect(pathWithinRoot("/", "/"));
    try std.testing.expect(pathWithinRoot("/", "/srv/www/index.html"));

    // Prefix confusion & outside paths
    try std.testing.expect(!pathWithinRoot("/srv/www", "/srv/www2"));
    try std.testing.expect(!pathWithinRoot("/srv/www", "/srv/www-secret/index.html"));
    try std.testing.expect(!pathWithinRoot("/srv/www", "/srv/ww"));
    try std.testing.expect(!pathWithinRoot("/srv/www", "/etc/passwd"));
    try std.testing.expect(!pathWithinRoot("/", "relative/path"));

    // Unnormalized traversal segments & NUL / empty inputs
    try std.testing.expect(!pathWithinRoot("/srv/www", "/srv/www/.."));
    try std.testing.expect(!pathWithinRoot("/srv/www", "/srv/www/../etc/passwd"));
    try std.testing.expect(!pathWithinRoot("/srv/www", "/srv/www/assets/../../secret"));
    try std.testing.expect(!pathWithinRoot("/", "/../etc/passwd"));
    try std.testing.expect(!pathWithinRoot("/srv/www", "/srv/www/a\x00b"));
    try std.testing.expect(!pathWithinRoot("", "/srv/www"));
    try std.testing.expect(!pathWithinRoot("/srv/www", ""));
}
