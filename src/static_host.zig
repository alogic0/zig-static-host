//! Configurable static file and SPA host built on `zig-http-server` and `http_helpers`.

const std = @import("std");
const transport = @import("http_server");
pub const web = transport.web;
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
    req: *web.Request,
    res: *web.Response,
) anyerror!bool;

/// Optional response hook invoked after static file or SPA fallback resolution
/// populates `res` (with `res.status`, `extra_headers`, `Cache-Control`,
/// `Content-Type`, and for `GET` responses `res.body`; for `HEAD` responses
/// `Content-Length` is set and `res.body` is empty), right before `Host.serve`
/// returns.
///
/// Not invoked when `on_request` handles the request, on redirects, or on
/// error responses (`403`/`404`/`405`).
///
/// Replacing `res.body` on a `GET` response automatically causes `zig-http-server` to
/// emit the updated `Content-Length`. Hooks that transform `res.body` should
/// guard on `req.method == .GET` (or `res.body.len > 0`) so `HEAD` responses
/// remain bodyless.
pub const OnResponseFn = *const fn (
    ctx: ?*anyopaque,
    decoded_path: []const u8,
    req: *web.Request,
    res: *web.Response,
) anyerror!void;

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
    /// Optional post-serve hook invoked for static file and SPA fallback
    /// responses after headers and body are populated.
    on_response: ?OnResponseFn = null,
    /// Opaque user context pointer passed to `on_response`.
    on_response_ctx: ?*anyopaque = null,
    /// Maximum file size in bytes read into memory for `GET` responses.
    max_file_bytes: usize = 256 * 1024 * 1024,
    /// `zig-http-server` server tuning used by `listen`.
    max_connections: u16 = 128,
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

    /// Serves a static file, redirect, SPA fallback, or `on_request` hook,
    /// invoking `on_response` for resolved static and SPA responses.
    pub fn serve(self: *Host, req: *web.Request, res: *web.Response) !void {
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
            try res.setHeadLength(real_stat.size);
        } else {
            res.body = cwd.readFileAlloc(self.io, real, res.arena, .limited(self.config.max_file_bytes)) catch {
                res.status = 404;
                return;
            };
            res.content_type = null;
            res.header("Content-Type", http_helpers.mimeType(real));
        }

        if (self.config.on_response) |callback| {
            try callback(self.config.on_response_ctx, decoded, req, res);
        }
    }

    fn applyDefaultCacheControl(self: *const Host, res: *web.Response) void {
        if (self.config.default_cache_control.len == 0) return;
        if (res.getHeader("Cache-Control") != null) return;
        res.header("Cache-Control", self.config.default_cache_control);
    }
};

/// Resolves `config.root`, binds a shared HTTP server on `bind:port`, and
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

    var server = web.Service(*Host){ .handler = &host };
    try server.listen(allocator, io, try std.Io.net.IpAddress.parse(bind, port), limits(config));
}

fn resolveFallback(arena: std.mem.Allocator, root: []const u8, fallback: []const u8) ![]u8 {
    return std.fs.path.resolve(arena, &.{ root, std.mem.trimStart(u8, fallback, "/") });
}

fn fileExists(dir: std.Io.Dir, io: std.Io, path: []const u8) bool {
    dir.access(io, path, .{}) catch return false;
    return true;
}

fn limits(config: Config) transport.Options {
    return .{
        .max_connections = config.max_connections,
        .header_ms = config.request_timeout *| 1000,
        .body_ms = config.request_timeout *| 1000,
        .idle_ms = config.keepalive_timeout *| 1000,
    };
}

const test_page_html = "<!doctype html><html><head><title>Page</title></head><body>page</body></html>";
const test_spa_html = "<!doctype html><html><head><title>SPA</title></head><body>spa</body></html>";
const test_app_js = "console.log(1);";
const test_site_css = "body { color: #111; }";
const TestRequest = struct {
    arena: std.heap.ArenaAllocator = .init(std.testing.allocator),
    req: web.Request = undefined,
    res: web.Response = undefined,

    fn deinit(self: *TestRequest) void {
        self.arena.deinit();
    }
    fn url(self: *TestRequest, target: []const u8) void {
        self.req = .{ .method = .GET, .address = .{ .ip4 = .loopback(0) }, .arena = self.arena.allocator(), .url = .{ .raw = target, .path = target[0 .. std.mem.indexOfScalar(u8, target, '?') orelse target.len] } };
        self.res = .{ .arena = self.arena.allocator() };
    }
    fn expectStatus(self: *TestRequest, code: u16) !void {
        try std.testing.expectEqual(code, self.res.status);
    }
    fn expectHeader(self: *TestRequest, name: []const u8, value: ?[]const u8) !void {
        const actual = self.res.getHeader(name);
        if (value) |v| try std.testing.expectEqualStrings(v, actual orelse return error.MissingHeader) else try std.testing.expect(actual == null);
    }
    fn expectBody(self: *TestRequest, body: []const u8) !void {
        try std.testing.expectEqualStrings(body, self.res.body);
    }
    fn expectJson(self: *TestRequest, value: anytype) !void {
        try self.expectBody(try std.json.Stringify.valueAlloc(self.res.arena, value, .{}));
    }
};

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
        try tmp.dir.writeFile(io, .{ .sub_path = "root/page.html", .data = test_page_html });
        try tmp.dir.writeFile(io, .{ .sub_path = "root/spa.html", .data = test_spa_html });
        try tmp.dir.writeFile(io, .{ .sub_path = "root/assets/app.js", .data = test_app_js });
        try tmp.dir.writeFile(io, .{ .sub_path = "root/assets/site.css", .data = test_site_css });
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
        var ht = TestRequest{};
        defer ht.deinit();
        ht.url("/assets/app.js?v=1");
        try host.serve(&ht.req, &ht.res);
        try ht.expectStatus(200);
        try ht.expectHeader("Content-Type", "text/javascript");
        try ht.expectHeader("Cache-Control", "no-cache");
        try ht.expectHeader("X-Content-Type-Options", "nosniff");
        try ht.expectHeader("Referrer-Policy", "same-origin");
        try ht.expectBody("console.log(1);");
    }

    // Percent-decoded path
    {
        var ht = TestRequest{};
        defer ht.deinit();
        ht.url("/hello%20world.txt");
        try host.serve(&ht.req, &ht.res);
        try ht.expectStatus(200);
        try ht.expectHeader("Content-Type", "text/plain");
        try ht.expectBody("space ok");
    }

    // Root and nested directory index resolution
    {
        var ht = TestRequest{};
        defer ht.deinit();
        ht.url("/");
        try host.serve(&ht.req, &ht.res);
        try ht.expectStatus(200);
        try ht.expectHeader("Content-Type", "text/html; charset=utf-8");
        try ht.expectBody("<h1>root</h1>");
    }
    {
        var ht = TestRequest{};
        defer ht.deinit();
        ht.url("/docs");
        try host.serve(&ht.req, &ht.res);
        try ht.expectStatus(200);
        try ht.expectBody("<h1>docs</h1>");
    }
    {
        var ht = TestRequest{};
        defer ht.deinit();
        ht.url("/docs/");
        try host.serve(&ht.req, &ht.res);
        try ht.expectStatus(200);
        try ht.expectBody("<h1>docs</h1>");
    }

    // HEAD returns headers + Content-Length with empty body
    {
        var ht = TestRequest{};
        defer ht.deinit();
        ht.url("/assets/app.js");
        ht.req.method = .HEAD;
        try host.serve(&ht.req, &ht.res);
        try ht.expectStatus(200);
        try ht.expectHeader("Content-Type", "text/javascript");
        try ht.expectHeader("Content-Length", "15");
        try ht.expectBody("");
    }

    // Disallowed HTTP methods return 405
    for ([_]std.http.Method{ .POST, .PUT, .DELETE, .PATCH }) |method| {
        var ht = TestRequest{};
        defer ht.deinit();
        ht.url("/assets/app.js");
        ht.req.method = method;
        try host.serve(&ht.req, &ht.res);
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
        var ht = TestRequest{};
        defer ht.deinit();
        ht.url("/dashboard/settings");
        try strict_host.serve(&ht.req, &ht.res);
        try ht.expectStatus(404);
    }
    {
        var ht = TestRequest{};
        defer ht.deinit();
        ht.url("/empty-dir");
        try strict_host.serve(&ht.req, &ht.res);
        try ht.expectStatus(404);
    }

    // SPA mode (spa_fallback == "app.html")
    var spa_host: Host = .init(io, .{
        .root = fx.root,
        .spa_fallback = "app.html",
    });
    // Extensionless missing route falls back to app.html
    {
        var ht = TestRequest{};
        defer ht.deinit();
        ht.url("/dashboard/settings");
        try spa_host.serve(&ht.req, &ht.res);
        try ht.expectStatus(200);
        try ht.expectHeader("Content-Type", "text/html; charset=utf-8");
        try ht.expectBody("<h1>spa</h1>");
    }
    // Directory without index.html falls back to app.html
    {
        var ht = TestRequest{};
        defer ht.deinit();
        ht.url("/empty-dir");
        try spa_host.serve(&ht.req, &ht.res);
        try ht.expectStatus(200);
        try ht.expectBody("<h1>spa</h1>");
    }
    // Directory WITH index.html still serves its index.html
    {
        var ht = TestRequest{};
        defer ht.deinit();
        ht.url("/docs");
        try spa_host.serve(&ht.req, &ht.res);
        try ht.expectStatus(200);
        try ht.expectBody("<h1>docs</h1>");
    }
    // Missing path with a file extension still returns 404
    {
        var ht = TestRequest{};
        defer ht.deinit();
        ht.url("/assets/missing.js");
        try spa_host.serve(&ht.req, &ht.res);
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
        var ht = TestRequest{};
        defer ht.deinit();
        ht.url("/v2");
        try host.serve(&ht.req, &ht.res);
        try ht.expectStatus(301);
        try ht.expectHeader("Location", "/v2/homepage-a");
        try ht.expectHeader("Cache-Control", "public, max-age=60");
    }

    // Custom 302 redirect
    {
        var ht = TestRequest{};
        defer ht.deinit();
        ht.url("/temp");
        try host.serve(&ht.req, &ht.res);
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
        var ht = TestRequest{};
        defer ht.deinit();
        ht.url(path);
        try host.serve(&ht.req, &ht.res);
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
            req: *web.Request,
            res: *web.Response,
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
        var ht = TestRequest{};
        defer ht.deinit();
        ht.url("/runtime-config.json");
        try host.serve(&ht.req, &ht.res);
        try ht.expectStatus(200);
        try ht.expectJson(.{ .apiBaseUrl = "http://localhost:8081" });
        try ht.expectHeader("Cache-Control", "no-store");
        try ht.expectHeader("X-Content-Type-Options", "nosniff");

        // Ensure Cache-Control was not emitted twice.
        var cc_count: usize = 0;
        for (ht.res.headers.items) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "Cache-Control")) cc_count += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), cc_count);
    }

    // Unhandled route falls through to static serving
    {
        var ht = TestRequest{};
        defer ht.deinit();
        ht.url("/assets/app.js");
        try host.serve(&ht.req, &ht.res);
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
        var ht = TestRequest{};
        defer ht.deinit();
        ht.url("/assets/app.js");
        try no_cc_host.serve(&ht.req, &ht.res);
        try ht.expectStatus(200);
        try ht.expectHeader("Cache-Control", null);
    }
}

fn testReplaceOnce(
    arena: std.mem.Allocator,
    haystack: []const u8,
    needle: []const u8,
    replacement: []const u8,
) ![]u8 {
    const idx = std.mem.indexOf(u8, haystack, needle) orelse return try arena.dupe(u8, haystack);
    return std.mem.concat(arena, u8, &.{
        haystack[0..idx],
        replacement,
        haystack[idx + needle.len ..],
    });
}

const TestResponseHook = struct {
    calls: std.atomic.Value(usize) = .init(0),
    snippet: []const u8,

    fn handle(
        raw_ctx: ?*anyopaque,
        decoded_path: []const u8,
        req: *web.Request,
        res: *web.Response,
    ) anyerror!void {
        const ctx: *@This() = @ptrCast(@alignCast(raw_ctx.?));
        _ = ctx.calls.fetchAdd(1, .monotonic);
        res.header("X-Hook-Ran", "1");
        res.header("X-Hook-Path", decoded_path);
        if (req.method != .GET or res.status != 200 or res.body.len == 0) return;
        const content_type = res.getHeader("Content-Type") orelse return;
        if (!std.mem.startsWith(u8, content_type, "text/html")) return;
        res.body = try testReplaceOnce(res.arena, res.body, "</head>", ctx.snippet);
    }
};

fn testDynamicPingHook(
    _: ?*anyopaque,
    decoded_path: []const u8,
    _: *web.Request,
    res: *web.Response,
) anyerror!bool {
    if (!std.mem.eql(u8, decoded_path, "/api/ping")) return false;
    res.header("Content-Type", "text/html; charset=utf-8");
    res.body = "<head></head>pong";
    return true;
}

test "static_host on_response transforms HTML static and SPA responses and skips non-static paths" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    var fx = try TestFixture.create(a, io);
    defer fx.deinit(a);

    const snippet = "<script defer src=\"/__reload.js\"></script></head>";
    var hook: TestResponseHook = .{ .snippet = snippet };
    const on_response_fn: OnResponseFn = TestResponseHook.handle;

    var host: Host = .init(io, .{
        .root = fx.root,
        .spa_fallback = "spa.html",
        .redirects = &.{
            .{ .from = "/old", .to = "/page.html" },
        },
        .on_request = testDynamicPingHook,
        .on_response = on_response_fn,
        .on_response_ctx = @ptrCast(&hook),
    });

    // GET 200 static text/html file is transformed
    {
        var ht = TestRequest{};
        defer ht.deinit();
        ht.url("/page.html");
        try host.serve(&ht.req, &ht.res);
        try ht.expectStatus(200);
        try ht.expectHeader("Content-Type", "text/html; charset=utf-8");
        try ht.expectHeader("X-Hook-Ran", "1");
        try ht.expectHeader("X-Hook-Path", "/page.html");
        try ht.expectBody(
            "<!doctype html><html><head><title>Page</title><script defer src=\"/__reload.js\"></script></head><body>page</body></html>",
        );
        try std.testing.expectEqual(@as(usize, 1), hook.calls.load(.monotonic));
    }

    // GET 200 SPA fallback HTML (extensionless route) is transformed
    {
        var ht = TestRequest{};
        defer ht.deinit();
        ht.url("/dashboard/settings");
        try host.serve(&ht.req, &ht.res);
        try ht.expectStatus(200);
        try ht.expectHeader("Content-Type", "text/html; charset=utf-8");
        try ht.expectHeader("X-Hook-Ran", "1");
        try ht.expectHeader("X-Hook-Path", "/dashboard/settings");
        try ht.expectBody(
            "<!doctype html><html><head><title>SPA</title><script defer src=\"/__reload.js\"></script></head><body>spa</body></html>",
        );
        try std.testing.expectEqual(@as(usize, 2), hook.calls.load(.monotonic));
    }

    // GET 200 SPA fallback HTML (directory without index.html) is transformed
    {
        var ht = TestRequest{};
        defer ht.deinit();
        ht.url("/empty-dir");
        try host.serve(&ht.req, &ht.res);
        try ht.expectStatus(200);
        try ht.expectHeader("Content-Type", "text/html; charset=utf-8");
        try ht.expectBody(
            "<!doctype html><html><head><title>SPA</title><script defer src=\"/__reload.js\"></script></head><body>spa</body></html>",
        );
        try std.testing.expectEqual(@as(usize, 3), hook.calls.load(.monotonic));
    }

    // Non-HTML assets (.js and .css) are not corrupted
    {
        var ht = TestRequest{};
        defer ht.deinit();
        ht.url("/assets/app.js");
        try host.serve(&ht.req, &ht.res);
        try ht.expectStatus(200);
        try ht.expectHeader("Content-Type", "text/javascript");
        try ht.expectHeader("X-Hook-Ran", "1");
        try ht.expectBody("console.log(1);");
        try std.testing.expectEqual(@as(usize, 4), hook.calls.load(.monotonic));
    }
    {
        var ht = TestRequest{};
        defer ht.deinit();
        ht.url("/assets/site.css");
        try host.serve(&ht.req, &ht.res);
        try ht.expectStatus(200);
        try ht.expectHeader("Content-Type", "text/css");
        try ht.expectHeader("X-Hook-Ran", "1");
        try ht.expectBody("body { color: #111; }");
        try std.testing.expectEqual(@as(usize, 5), hook.calls.load(.monotonic));
    }

    // HEAD sees the hook for headers without mutating body or Content-Length
    {
        var ht = TestRequest{};
        defer ht.deinit();
        ht.url("/page.html");
        ht.req.method = .HEAD;
        try host.serve(&ht.req, &ht.res);
        try ht.expectStatus(200);
        try ht.expectHeader("Content-Type", "text/html; charset=utf-8");
        try ht.expectHeader("Content-Length", std.fmt.comptimePrint("{d}", .{test_page_html.len}));
        try ht.expectHeader("X-Hook-Ran", "1");
        try ht.expectBody("");
        try std.testing.expectEqual(@as(usize, 6), hook.calls.load(.monotonic));
    }

    // Percent-decoded path is forwarded to on_response
    {
        var ht = TestRequest{};
        defer ht.deinit();
        ht.url("/hello%20world.txt");
        try host.serve(&ht.req, &ht.res);
        try ht.expectStatus(200);
        try ht.expectHeader("X-Hook-Path", "/hello world.txt");
        try ht.expectBody("space ok");
        try std.testing.expectEqual(@as(usize, 7), hook.calls.load(.monotonic));
    }

    // on_request handled route does NOT invoke on_response
    {
        var ht = TestRequest{};
        defer ht.deinit();
        ht.url("/api/ping");
        try host.serve(&ht.req, &ht.res);
        try ht.expectStatus(200);
        try ht.expectHeader("X-Hook-Ran", null);
        try ht.expectBody("<head></head>pong");
        try std.testing.expectEqual(@as(usize, 7), hook.calls.load(.monotonic));
    }

    // Redirects, 403, 404, and 405 do NOT invoke on_response
    {
        var ht = TestRequest{};
        defer ht.deinit();
        ht.url("/old");
        try host.serve(&ht.req, &ht.res);
        try ht.expectStatus(301);
        try ht.expectHeader("Location", "/page.html");
        try ht.expectHeader("X-Hook-Ran", null);
    }
    {
        var ht = TestRequest{};
        defer ht.deinit();
        ht.url("/escape.txt");
        try host.serve(&ht.req, &ht.res);
        try ht.expectStatus(403);
        try ht.expectHeader("X-Hook-Ran", null);
    }
    {
        var ht = TestRequest{};
        defer ht.deinit();
        ht.url("/assets/missing.js");
        try host.serve(&ht.req, &ht.res);
        try ht.expectStatus(404);
        try ht.expectHeader("X-Hook-Ran", null);
    }
    {
        var ht = TestRequest{};
        defer ht.deinit();
        ht.url("/page.html");
        ht.req.method = .POST;
        try host.serve(&ht.req, &ht.res);
        try ht.expectStatus(405);
        try ht.expectHeader("X-Hook-Ran", null);
    }
    try std.testing.expectEqual(@as(usize, 7), hook.calls.load(.monotonic));

    // Errors returned by on_response propagate out of Host.serve
    const FailingHook = struct {
        fn handle(_: ?*anyopaque, _: []const u8, _: *web.Request, _: *web.Response) anyerror!void {
            return error.ResponseTransformFailed;
        }
    };
    var failing_host: Host = .init(io, .{
        .root = fx.root,
        .on_response = FailingHook.handle,
    });
    {
        var ht = TestRequest{};
        defer ht.deinit();
        ht.url("/page.html");
        try std.testing.expectError(error.ResponseTransformFailed, failing_host.serve(&ht.req, &ht.res));
    }
}

const RawHttpResponse = struct {
    raw: []u8,
    status: u16,
    headers: []const u8,
    body: []const u8,

    fn deinit(self: *RawHttpResponse, allocator: std.mem.Allocator) void {
        allocator.free(self.raw);
    }

    fn header(self: RawHttpResponse, name: []const u8) ?[]const u8 {
        var lines = std.mem.splitSequence(u8, self.headers, "\r\n");
        _ = lines.next();
        while (lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (std.ascii.eqlIgnoreCase(line[0..colon], name)) {
                return std.mem.trim(u8, line[colon + 1 ..], " \t");
            }
        }
        return null;
    }

    fn headerCount(self: RawHttpResponse, name: []const u8) usize {
        var count: usize = 0;
        var lines = std.mem.splitSequence(u8, self.headers, "\r\n");
        _ = lines.next();
        while (lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (std.ascii.eqlIgnoreCase(line[0..colon], name)) count += 1;
        }
        return count;
    }
};

fn sendLoopbackRequest(
    allocator: std.mem.Allocator,
    io: std.Io,
    port: u16,
    method: []const u8,
    target: []const u8,
) !RawHttpResponse {
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", port);
    var stream = try addr.connect(io, .{ .mode = .stream });
    defer stream.close(io);

    var write_buf: [512]u8 = undefined;
    var w = stream.writer(io, &write_buf);
    try w.interface.print("{s} {s} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n", .{ method, target });
    try w.interface.flush();

    var read_buf: [4096]u8 = undefined;
    var r = stream.reader(io, &read_buf);
    const raw = try r.interface.allocRemaining(allocator, .limited(1024 * 1024));
    errdefer allocator.free(raw);

    const sep = std.mem.indexOf(u8, raw, "\r\n\r\n") orelse return error.InvalidHttpResponse;
    const header_block = raw[0..sep];
    const body = raw[sep + 4 ..];

    const first_crlf = std.mem.indexOf(u8, header_block, "\r\n") orelse header_block.len;
    const status_line = header_block[0..first_crlf];
    const sp1 = std.mem.indexOfScalar(u8, status_line, ' ') orelse return error.InvalidHttpResponse;
    const after_sp1 = status_line[sp1 + 1 ..];
    const sp2 = std.mem.indexOfScalar(u8, after_sp1, ' ') orelse after_sp1.len;
    const status = try std.fmt.parseInt(u16, after_sp1[0..sp2], 10);

    return .{
        .raw = raw,
        .status = status,
        .headers = header_block,
        .body = body,
    };
}

test "static_host live HTTP server serves transformed HTML with updated Content-Length" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    var fx = try TestFixture.create(a, io);
    defer fx.deinit(a);

    const probe_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var probe = try probe_addr.listen(io, .{ .reuse_address = true });
    const port = probe.socket.address.getPort();
    defer probe.deinit(io);

    const snippet = "<script defer src=\"/__reload.js\"></script></head>";
    var hook: TestResponseHook = .{ .snippet = snippet };

    var host = try Host.initResolved(a, io, .{
        .root = fx.root,
        .spa_fallback = "spa.html",
        .redirects = &.{
            .{ .from = "/old", .to = "/page.html" },
        },
        .on_request = testDynamicPingHook,
        .on_response = TestResponseHook.handle,
        .on_response_ctx = @ptrCast(&hook),
        .max_connections = 2,
        .request_timeout = 5,
        .keepalive_timeout = 5,
    });
    defer host.deinit(a);

    var server = web.Service(*Host){ .handler = &host };
    var task = try io.concurrent(web.Service(*Host).serve, .{ &server, a, io, &probe, limits(host.config) });
    defer task.cancel(io) catch |err| if (err != error.Canceled) @panic(@errorName(err));

    // 1. Static HTML GET receives transformed body + updated wire Content-Length
    {
        const expected =
            "<!doctype html><html><head><title>Page</title><script defer src=\"/__reload.js\"></script></head><body>page</body></html>";
        var res = try sendLoopbackRequest(a, io, port, "GET", "/page.html");
        defer res.deinit(a);
        try std.testing.expectEqual(@as(u16, 200), res.status);
        try std.testing.expectEqualStrings("text/html; charset=utf-8", res.header("Content-Type").?);
        try std.testing.expectEqualStrings("1", res.header("X-Hook-Ran").?);
        try std.testing.expectEqual(@as(usize, 1), res.headerCount("Content-Length"));
        var len_buf: [32]u8 = undefined;
        const expected_len = try std.fmt.bufPrint(&len_buf, "{d}", .{expected.len});
        try std.testing.expectEqualStrings(expected_len, res.header("Content-Length").?);
        try std.testing.expectEqualStrings(expected, res.body);
    }

    // 2. SPA fallback HTML GET receives transformed body + updated wire Content-Length
    {
        const expected =
            "<!doctype html><html><head><title>SPA</title><script defer src=\"/__reload.js\"></script></head><body>spa</body></html>";
        var res = try sendLoopbackRequest(a, io, port, "GET", "/app/dashboard");
        defer res.deinit(a);
        try std.testing.expectEqual(@as(u16, 200), res.status);
        try std.testing.expectEqualStrings("text/html; charset=utf-8", res.header("Content-Type").?);
        try std.testing.expectEqualStrings("/app/dashboard", res.header("X-Hook-Path").?);
        try std.testing.expectEqual(@as(usize, 1), res.headerCount("Content-Length"));
        var len_buf: [32]u8 = undefined;
        const expected_len = try std.fmt.bufPrint(&len_buf, "{d}", .{expected.len});
        try std.testing.expectEqualStrings(expected_len, res.header("Content-Length").?);
        try std.testing.expectEqualStrings(expected, res.body);
    }

    // 3. Non-HTML static assets (.js and .css) are served unmodified
    {
        var res = try sendLoopbackRequest(a, io, port, "GET", "/assets/app.js");
        defer res.deinit(a);
        try std.testing.expectEqual(@as(u16, 200), res.status);
        try std.testing.expectEqualStrings("text/javascript", res.header("Content-Type").?);
        try std.testing.expectEqualStrings(std.fmt.comptimePrint("{d}", .{test_app_js.len}), res.header("Content-Length").?);
        try std.testing.expectEqualStrings(test_app_js, res.body);
    }
    {
        var res = try sendLoopbackRequest(a, io, port, "GET", "/assets/site.css");
        defer res.deinit(a);
        try std.testing.expectEqual(@as(u16, 200), res.status);
        try std.testing.expectEqualStrings("text/css", res.header("Content-Type").?);
        try std.testing.expectEqualStrings(std.fmt.comptimePrint("{d}", .{test_site_css.len}), res.header("Content-Length").?);
        try std.testing.expectEqualStrings(test_site_css, res.body);
    }

    // 4. HEAD returns original Content-Length, hook header, and zero body bytes on the wire
    {
        var res = try sendLoopbackRequest(a, io, port, "HEAD", "/page.html");
        defer res.deinit(a);
        try std.testing.expectEqual(@as(u16, 200), res.status);
        try std.testing.expectEqualStrings("text/html; charset=utf-8", res.header("Content-Type").?);
        try std.testing.expectEqualStrings(std.fmt.comptimePrint("{d}", .{test_page_html.len}), res.header("Content-Length").?);
        try std.testing.expectEqual(@as(usize, 1), res.headerCount("Content-Length"));
        try std.testing.expectEqualStrings("1", res.header("X-Hook-Ran").?);
        try std.testing.expectEqualStrings("", res.body);
    }

    const calls_after_static = hook.calls.load(.monotonic);
    try std.testing.expectEqual(@as(usize, 5), calls_after_static);

    // 5. on_request, redirect, 403, 404, and 405 bypass on_response over live HTTP
    {
        var res = try sendLoopbackRequest(a, io, port, "GET", "/api/ping");
        defer res.deinit(a);
        try std.testing.expectEqual(@as(u16, 200), res.status);
        try std.testing.expect(res.header("X-Hook-Ran") == null);
        try std.testing.expectEqualStrings("<head></head>pong", res.body);
    }
    {
        var res = try sendLoopbackRequest(a, io, port, "GET", "/old");
        defer res.deinit(a);
        try std.testing.expectEqual(@as(u16, 301), res.status);
        try std.testing.expectEqualStrings("/page.html", res.header("Location").?);
        try std.testing.expect(res.header("X-Hook-Ran") == null);
    }
    {
        var res = try sendLoopbackRequest(a, io, port, "GET", "/escape.txt");
        defer res.deinit(a);
        try std.testing.expectEqual(@as(u16, 403), res.status);
        try std.testing.expect(res.header("X-Hook-Ran") == null);
    }
    {
        var res = try sendLoopbackRequest(a, io, port, "GET", "/assets/missing.js");
        defer res.deinit(a);
        try std.testing.expectEqual(@as(u16, 404), res.status);
        try std.testing.expect(res.header("X-Hook-Ran") == null);
    }
    {
        var res = try sendLoopbackRequest(a, io, port, "POST", "/page.html");
        defer res.deinit(a);
        try std.testing.expectEqual(@as(u16, 405), res.status);
        try std.testing.expect(res.header("X-Hook-Ran") == null);
    }
    try std.testing.expectEqual(calls_after_static, hook.calls.load(.monotonic));
}
