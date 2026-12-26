//! Configurable static file and SPA host built on `httpz` and `http_helpers`.

const std = @import("std");
const httpz = @import("httpz");
const http_helpers = @import("http_helpers");

pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

pub const Redirect = struct {
    from: []const u8,
    to: []const u8,
    status: u16 = 301,
};

/// Optional request hook invoked after method validation and `extra_headers`,
/// before redirects and static file lookup. Return `true` if the hook handled
/// the response, or `false` to continue normal static/redirect handling.
pub const OnRequestFn = *const fn (
    ctx: ?*anyopaque,
    decoded_path: []const u8,
    req: *httpz.Request,
    res: *httpz.Response,
) anyerror!bool;

pub const Config = struct {
    /// Resolved filesystem root directory to serve files from.
    /// `listen` and `Host.initResolved` canonicalize this path automatically.
    root: []const u8,
    /// Optional SPA fallback filename relative to `root` (e.g. `"app.html"` or
    /// `"index.html"`). Set to `null` for strict mode (missing paths return 404).
    spa_fallback: ?[]const u8 = null,
    /// Exact decoded-path redirects evaluated before filesystem lookup.
    redirects: []const Redirect = &.{},
    /// Extra response headers added to every allowed (`GET`/`HEAD`) request.
    extra_headers: []const Header = &.{},
    /// Default `Cache-Control` header applied when non-empty and not already set
    /// by `extra_headers` or `on_request`.
    default_cache_control: []const u8 = "no-cache",
    /// Optional custom route callback.
    on_request: ?OnRequestFn = null,
    /// Opaque user context pointer passed to `on_request`.
    on_request_ctx: ?*anyopaque = null,
    /// Maximum file size in bytes read into memory for `GET` responses.
    max_file_bytes: usize = 256 * 1024 * 1024,
    /// `httpz` server tuning used by `listen`.
    thread_pool_count: u16 = 8,
    request_timeout: u32 = 30,
    keepalive_timeout: u32 = 5,
};

pub const Host = struct {
    io: std.Io,
    config: Config,
    owned_root: ?[:0]u8 = null,

    /// Initializes a `Host` with an already-resolved `config.root`.
    pub fn init(io: std.Io, config: Config) Host {
        return .{
            .io = io,
            .config = config,
        };
    }

    /// Resolves `config.root` via `realPathFileAlloc` and returns a `Host`
    /// owning the canonical root path. Release it with `deinit(allocator)`.
    pub fn initResolved(allocator: std.mem.Allocator, io: std.Io, config: Config) !Host {
        const owned = try std.Io.Dir.cwd().realPathFileAlloc(io, config.root, allocator);
        var resolved = config;
        resolved.root = owned;
        return .{
            .io = io,
            .config = resolved,
            .owned_root = owned,
        };
    }

    /// Frees the canonical root path allocated by `initResolved`, if any.
    pub fn deinit(self: *Host, allocator: std.mem.Allocator) void {
        if (self.owned_root) |owned| {
            allocator.free(owned);
            self.owned_root = null;
        }
    }

    /// `httpz` handler entry point for unmatched routes.
    pub fn notFound(self: *Host, req: *httpz.Request, res: *httpz.Response) !void {
        return self.serve(req, res);
    }

    /// Serves a static file, redirect, SPA fallback, or `on_request` hook.
    pub fn serve(self: *Host, req: *httpz.Request, res: *httpz.Response) !void {
        if (req.method != .GET and req.method != .HEAD) {
            res.status = 405;
            res.header("Allow", "GET, HEAD");
            return;
        }

        const decoded = try (std.Uri.Component{ .percent_encoded = req.url.path }).toRawMaybeAlloc(res.arena);
        if (std.mem.indexOfScalar(u8, decoded, 0) != null) {
            res.status = 403;
            return;
        }

        for (self.config.extra_headers) |h| {
            res.header(h.name, h.value);
        }

        if (self.config.on_request) |callback| {
            if (try callback(self.config.on_request_ctx, decoded, req, res)) {
                self.applyDefaultCacheControl(res);
                return;
            }
        }

        self.applyDefaultCacheControl(res);

        for (self.config.redirects) |redirect| {
            if (std.mem.eql(u8, decoded, redirect.from)) {
                res.status = redirect.status;
                res.header("Location", redirect.to);
                return;
            }
        }

        const cwd = std.Io.Dir.cwd();
        const rel = std.mem.trimStart(u8, decoded, "/");
        var target = try std.fs.path.resolve(res.arena, &.{ self.config.root, rel });
        if (!http_helpers.pathWithinRoot(self.config.root, target)) {
            res.status = 403;
            return;
        }

        const stat = cwd.statFile(self.io, target, .{}) catch null;
        if (stat) |s| {
            if (s.kind == .directory) {
                const real_dir = cwd.realPathFileAlloc(self.io, target, res.arena) catch {
                    res.status = 404;
                    return;
                };
                if (!http_helpers.pathWithinRoot(self.config.root, real_dir)) {
                    res.status = 403;
                    return;
                }
                const index = try std.fs.path.join(res.arena, &.{ real_dir, "index.html" });
                if (fileExists(cwd, self.io, index)) {
                    target = index;
                } else if (self.config.spa_fallback) |fallback| {
                    target = try resolveFallback(res.arena, self.config.root, fallback);
                } else {
                    target = index;
                }
            }
        } else if (self.config.spa_fallback) |fallback| {
            if (std.mem.indexOfScalar(u8, std.fs.path.basename(target), '.') == null) {
                target = try resolveFallback(res.arena, self.config.root, fallback);
            }
        }

        if (!http_helpers.pathWithinRoot(self.config.root, target)) {
            res.status = 403;
            return;
        }

        const real = cwd.realPathFileAlloc(self.io, target, res.arena) catch {
            res.status = 404;
            return;
        };
        if (!http_helpers.pathWithinRoot(self.config.root, real)) {
            res.status = 403;
            return;
        }

        if (req.method == .HEAD) {
            const file = std.Io.Dir.openFileAbsolute(self.io, real, .{}) catch {
                res.status = 404;
                return;
            };
            defer file.close(self.io);
            const real_stat = file.stat(self.io) catch {
                res.status = 404;
                return;
            };
            if (real_stat.kind == .directory) {
                res.status = 404;
                return;
            }
            res.content_type = null;
            res.header("Content-Type", http_helpers.mimeType(real));
            res.header("Content-Length", try std.fmt.allocPrint(res.arena, "{d}", .{real_stat.size}));
            return;
        }

        res.body = cwd.readFileAlloc(self.io, real, res.arena, .limited(self.config.max_file_bytes)) catch {
            res.status = 404;
            return;
        };
        res.content_type = null;
        res.header("Content-Type", http_helpers.mimeType(real));
    }

    fn applyDefaultCacheControl(self: *const Host, res: *httpz.Response) void {
        if (self.config.default_cache_control.len == 0) return;
        if (hasHeaderCaseInsensitive(&res.headers, "Cache-Control")) return;
        res.header("Cache-Control", self.config.default_cache_control);
    }
};

/// Resolves `config.root`, binds an `httpz.Server(*Host)` on `bind:port`, and
/// serves requests until stopped.
pub fn listen(
    allocator: std.mem.Allocator,
    io: std.Io,
    bind: []const u8,
    port: u16,
    config: Config,
) !void {
    var host = try Host.initResolved(allocator, io, config);
    defer host.deinit(allocator);

    var server = try httpz.Server(*Host).init(io, allocator, .{
        .address = .{ .ip = try std.Io.net.IpAddress.parse(bind, port) },
        .thread_pool = .{ .count = config.thread_pool_count },
        .timeout = .{
            .request = config.request_timeout,
            .keepalive = config.keepalive_timeout,
        },
    }, &host);
    defer server.deinit();
    defer server.stop();
    _ = try server.router(.{});
    try server.listen();
}

fn resolveFallback(arena: std.mem.Allocator, root: []const u8, fallback: []const u8) ![]u8 {
    return std.fs.path.resolve(arena, &.{ root, std.mem.trimStart(u8, fallback, "/") });
}

fn fileExists(dir: std.Io.Dir, io: std.Io, path: []const u8) bool {
    dir.access(io, path, .{}) catch return false;
    return true;
}

fn hasHeaderCaseInsensitive(headers: *const httpz.key_value.StringKeyValue, name: []const u8) bool {
    for (headers.keys[0..headers.len]) |existing| {
        if (std.ascii.eqlIgnoreCase(existing, name)) return true;
    }
    return false;
}

const TestFixture = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,

    fn create(allocator: std.mem.Allocator, io: std.Io) !TestFixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();

        try tmp.dir.createDirPath(io, "root/assets");
        try tmp.dir.createDirPath(io, "root/docs");
        try tmp.dir.createDirPath(io, "root/empty-dir");
        try tmp.dir.createDirPath(io, "outside");

        try tmp.dir.writeFile(io, .{ .sub_path = "root/index.html", .data = "<h1>root</h1>" });
        try tmp.dir.writeFile(io, .{ .sub_path = "root/app.html", .data = "<h1>spa</h1>" });
        try tmp.dir.writeFile(io, .{ .sub_path = "root/assets/app.js", .data = "console.log(1);" });
        try tmp.dir.writeFile(io, .{ .sub_path = "root/docs/index.html", .data = "<h1>docs</h1>" });
        try tmp.dir.writeFile(io, .{ .sub_path = "root/hello world.txt", .data = "space ok" });
        try tmp.dir.writeFile(io, .{ .sub_path = "outside/secret.txt", .data = "top secret" });
        try tmp.dir.writeFile(io, .{ .sub_path = "outside/index.html", .data = "outside index" });

        const outside_secret = try tmp.dir.realPathFileAlloc(io, "outside/secret.txt", allocator);
        defer allocator.free(outside_secret);
        try tmp.dir.symLink(io, outside_secret, "root/escape.txt", .{});

        const outside_dir = try tmp.dir.realPathFileAlloc(io, "outside", allocator);
        defer allocator.free(outside_dir);
        try tmp.dir.symLink(io, outside_dir, "root/escape-dir", .{ .is_directory = true });

        const root = try tmp.dir.realPathFileAlloc(io, "root", allocator);
        return .{ .tmp = tmp, .root = root };
    }

    fn deinit(self: *TestFixture, allocator: std.mem.Allocator) void {
        allocator.free(self.root);
        self.tmp.cleanup();
    }
};

test "static_host serves files, directory indexes, percent-decoded names, HEAD, and enforces methods" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    _ = &listen;

    var fx = try TestFixture.create(a, io);
    defer fx.deinit(a);

    var host = try Host.initResolved(a, io, .{
        .root = fx.root,
        .extra_headers = &.{
            .{ .name = "X-Content-Type-Options", .value = "nosniff" },
            .{ .name = "Referrer-Policy", .value = "same-origin" },
        },
    });
    defer host.deinit(a);

    // Direct asset GET
    {
        var ht = httpz.testing.init(.{});
        defer ht.deinit();
        ht.url("/assets/app.js?v=1");
        try host.notFound(ht.req, ht.res);
        try ht.expectStatus(200);
        try ht.expectHeader("Content-Type", "text/javascript");
        try ht.expectHeader("Cache-Control", "no-cache");
        try ht.expectHeader("X-Content-Type-Options", "nosniff");
        try ht.expectHeader("Referrer-Policy", "same-origin");
        try ht.expectBody("console.log(1);");
    }

    // Percent-decoded path
    {
        var ht = httpz.testing.init(.{});
        defer ht.deinit();
        ht.url("/hello%20world.txt");
        try host.notFound(ht.req, ht.res);
        try ht.expectStatus(200);
        try ht.expectHeader("Content-Type", "text/plain");
        try ht.expectBody("space ok");
    }

    // Root and nested directory index resolution
    {
        var ht = httpz.testing.init(.{});
        defer ht.deinit();
        ht.url("/");
        try host.notFound(ht.req, ht.res);
        try ht.expectStatus(200);
        try ht.expectHeader("Content-Type", "text/html; charset=utf-8");
        try ht.expectBody("<h1>root</h1>");
    }
    {
        var ht = httpz.testing.init(.{});
        defer ht.deinit();
        ht.url("/docs");
        try host.notFound(ht.req, ht.res);
        try ht.expectStatus(200);
        try ht.expectBody("<h1>docs</h1>");
    }
    {
        var ht = httpz.testing.init(.{});
        defer ht.deinit();
        ht.url("/docs/");
        try host.notFound(ht.req, ht.res);
        try ht.expectStatus(200);
        try ht.expectBody("<h1>docs</h1>");
    }

    // HEAD returns headers + Content-Length with empty body
    {
        var ht = httpz.testing.init(.{});
        defer ht.deinit();
        ht.req.method = .HEAD;
        ht.url("/assets/app.js");
        try host.notFound(ht.req, ht.res);
        try ht.expectStatus(200);
        try ht.expectHeader("Content-Type", "text/javascript");
        try ht.expectHeader("Content-Length", "15");
        try ht.expectBody("");
    }

    // Disallowed HTTP methods return 405
    for ([_]httpz.Method{ .POST, .PUT, .DELETE, .PATCH }) |method| {
        var ht = httpz.testing.init(.{});
        defer ht.deinit();
        ht.req.method = method;
        ht.url("/assets/app.js");
        try host.notFound(ht.req, ht.res);
        try ht.expectStatus(405);
        try ht.expectHeader("Allow", "GET, HEAD");
    }
}

test "static_host strict mode vs SPA fallback" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    var fx = try TestFixture.create(a, io);
    defer fx.deinit(a);

    // Strict mode (spa_fallback == null)
    var strict_host: Host = .init(io, .{
        .root = fx.root,
        .spa_fallback = null,
    });
    {
        var ht = httpz.testing.init(.{});
        defer ht.deinit();
        ht.url("/dashboard/settings");
        try strict_host.notFound(ht.req, ht.res);
        try ht.expectStatus(404);
    }
    {
        var ht = httpz.testing.init(.{});
        defer ht.deinit();
        ht.url("/empty-dir");
        try strict_host.notFound(ht.req, ht.res);
        try ht.expectStatus(404);
    }

    // SPA mode (spa_fallback == "app.html")
    var spa_host: Host = .init(io, .{
        .root = fx.root,
        .spa_fallback = "app.html",
    });
    // Extensionless missing route falls back to app.html
    {
        var ht = httpz.testing.init(.{});
        defer ht.deinit();
        ht.url("/dashboard/settings");
        try spa_host.notFound(ht.req, ht.res);
        try ht.expectStatus(200);
        try ht.expectHeader("Content-Type", "text/html; charset=utf-8");
        try ht.expectBody("<h1>spa</h1>");
    }
    // Directory without index.html falls back to app.html
    {
        var ht = httpz.testing.init(.{});
        defer ht.deinit();
        ht.url("/empty-dir");
        try spa_host.notFound(ht.req, ht.res);
        try ht.expectStatus(200);
        try ht.expectBody("<h1>spa</h1>");
    }
    // Directory WITH index.html still serves its index.html
    {
        var ht = httpz.testing.init(.{});
        defer ht.deinit();
        ht.url("/docs");
        try spa_host.notFound(ht.req, ht.res);
        try ht.expectStatus(200);
        try ht.expectBody("<h1>docs</h1>");
    }
    // Missing path with a file extension still returns 404
    {
        var ht = httpz.testing.init(.{});
        defer ht.deinit();
        ht.url("/assets/missing.js");
        try spa_host.notFound(ht.req, ht.res);
        try ht.expectStatus(404);
    }
}

test "static_host handles redirects and rejects path traversal and symlink escapes" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    var fx = try TestFixture.create(a, io);
    defer fx.deinit(a);

    var host: Host = .init(io, .{
        .root = fx.root,
        .spa_fallback = "app.html",
        .redirects = &.{
            .{ .from = "/v2", .to = "/v2/homepage-a" },
            .{ .from = "/temp", .to = "/new-location", .status = 302 },
        },
        .default_cache_control = "public, max-age=60",
    });

    // Default 301 redirect
    {
        var ht = httpz.testing.init(.{});
        defer ht.deinit();
        ht.url("/v2");
        try host.notFound(ht.req, ht.res);
        try ht.expectStatus(301);
        try ht.expectHeader("Location", "/v2/homepage-a");
        try ht.expectHeader("Cache-Control", "public, max-age=60");
    }

    // Custom 302 redirect
    {
        var ht = httpz.testing.init(.{});
        defer ht.deinit();
        ht.url("/temp");
        try host.notFound(ht.req, ht.res);
        try ht.expectStatus(302);
        try ht.expectHeader("Location", "/new-location");
    }

    // Path traversal, percent-encoded traversal, NUL byte, and symlink escapes
    const forbidden_paths = [_][]const u8{
        "/../outside/secret.txt",
        "/%2e%2e/outside/secret.txt",
        "/assets/../../outside/secret.txt",
        "/escape.txt",
        "/escape-dir",
        "/escape-dir/secret.txt",
        "/assets/app.js%00.html",
    };
    for (forbidden_paths) |path| {
        var ht = httpz.testing.init(.{});
        defer ht.deinit();
        ht.url(path);
        try host.notFound(ht.req, ht.res);
        try ht.expectStatus(403);
    }
}

test "static_host on_request hook intercepts dynamic routes without duplicating Cache-Control" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    var fx = try TestFixture.create(a, io);
    defer fx.deinit(a);

    const HookCtx = struct {
        api_base_url: []const u8,

        fn handle(
            raw_ctx: ?*anyopaque,
            decoded_path: []const u8,
            req: *httpz.Request,
            res: *httpz.Response,
        ) anyerror!bool {
            _ = req;
            if (!std.mem.eql(u8, decoded_path, "/runtime-config.json")) return false;
            const ctx: *const @This() = @ptrCast(@alignCast(raw_ctx.?));
            res.header("Cache-Control", "no-store");
            try res.json(.{ .apiBaseUrl = ctx.api_base_url }, .{});
            return true;
        }
    };

    var ctx: HookCtx = .{ .api_base_url = "http://localhost:8081" };
    var host: Host = .init(io, .{
        .root = fx.root,
        .extra_headers = &.{
            .{ .name = "X-Content-Type-Options", .value = "nosniff" },
        },
        .default_cache_control = "no-cache",
        .on_request = HookCtx.handle,
        .on_request_ctx = @ptrCast(&ctx),
    });

    // Dynamic route handled by hook
    {
        var ht = httpz.testing.init(.{});
        defer ht.deinit();
        ht.url("/runtime-config.json");
        try host.notFound(ht.req, ht.res);
        try ht.expectStatus(200);
        try ht.expectJson(.{ .apiBaseUrl = "http://localhost:8081" });
        try ht.expectHeader("Cache-Control", "no-store");
        try ht.expectHeader("X-Content-Type-Options", "nosniff");

        // Ensure Cache-Control was not emitted twice.
        var cc_count: usize = 0;
        var it = ht.res.headers.getAll("Cache-Control");
        while (it.next()) |_| cc_count += 1;
        try std.testing.expectEqual(@as(usize, 1), cc_count);
    }

    // Unhandled route falls through to static serving
    {
        var ht = httpz.testing.init(.{});
        defer ht.deinit();
        ht.url("/assets/app.js");
        try host.notFound(ht.req, ht.res);
        try ht.expectStatus(200);
        try ht.expectHeader("Cache-Control", "no-cache");
        try ht.expectBody("console.log(1);");
    }

    // Empty default_cache_control omits the Cache-Control header
    var no_cc_host: Host = .init(io, .{
        .root = fx.root,
        .default_cache_control = "",
    });
    {
        var ht = httpz.testing.init(.{});
        defer ht.deinit();
        ht.url("/assets/app.js");
        try no_cc_host.notFound(ht.req, ht.res);
        try ht.expectStatus(200);
        try ht.expectHeader("Cache-Control", null);
    }
}
