# zig-static-host

A Zig 0.17.1 library providing three cleanly separated modules for HTTP utilities, private unlinked temporary spool files, and reusable static/SPA hosting on top of `zig-http-server`.

## Modules

### `http_helpers` (zero external dependencies)

Pure `std` HTTP helpers:

- `encodeFilename(allocator, name) ![]u8`: RFC 5987 UTF-8 percent-encoder for `Content-Disposition` filenames (leaves unreserved ASCII `A-Za-z0-9-._~` intact; encodes UTF-8 bytes, spaces, quotes, semicolons, and control characters as `%XX`).
- `attachmentDisposition(allocator, filename) ![]u8`: Builds `attachment; filename="attachment"; filename*=UTF-8''<encoded>`.
- `mimeType(path) []const u8`: Maps common web/static extensions (`.html`, `.css`, `.js`, `.json`, `.wasm`, `.png`, `.svg`, `.jpg`, `.jpeg`, `.webp`, `.ico`, `.woff2`, `.woff`, `.xml`, `.txt`, `.csv`) with `"application/octet-stream"` fallback.
- `pathWithinRoot(root, candidate) bool`: Root containment check defending against prefix confusion, parent traversal (`..`), and NUL bytes.

### `spool` (zero external dependencies)

Pure `std` private seekable scratch files:

- `open(io, prefix) !std.Io.File`: Creates an exclusive `0o600` read/write seekable file in `/tmp` using `io.randomSecure` and unlinks it immediately so process exit reclaims disk space.
- `openDefault(io) !std.Io.File`: Convenience wrapper using `default_prefix` (`"zig-spool"`).

### `static_host` (depends on `zig-http-server` and `http_helpers`)

Reusable static file & SPA host for `zig-http-server`:

- `Config` sets the root, SPA fallback, redirects, extra headers, cache policy, request and response hooks, maximum file size, connection limit and timeouts.
- `OnRequestFn`: `*const fn (ctx: ?*anyopaque, decoded_path: []const u8, req: *web.Request, res: *web.Response) anyerror!bool` — invoked after method validation and `extra_headers`, before redirects and static file lookup; return `true` if handled.
- `OnResponseFn`: `*const fn (ctx: ?*anyopaque, decoded_path: []const u8, req: *web.Request, res: *web.Response) anyerror!void` — invoked after static file or SPA fallback resolution populates `res` (`res.status`, `extra_headers`, `Cache-Control`, `Content-Type`, and `res.body` on `GET` or `Content-Length` with empty `res.body` on `HEAD`), right before `Host.serve` returns. Not invoked when `on_request` handles the request, on redirects, or on `403`/`404`/`405` responses. Replacing `res.body` on `GET` updates `Content-Length` automatically; body-mutating hooks should guard on `req.method == .GET` (or `res.body.len > 0`).
- `Host`: `zig-http-server` handler (`init`, `initResolved`, `deinit`, `serve`) with `GET`/`HEAD` method enforcement (`405`), directory `index.html` resolution, pre- and post-`realPathFileAlloc` path-traversal/symlink checks (`403`), redirects, SPA fallback, custom route interception, and post-serve response transformation.
- `listen(allocator, io, bind, port, config) !void`: Resolves `config.root` and runs a `web.Service(*Host)`.

## Usage

Run this in the directory containing your application's `build.zig.zon`.

```sh
zig fetch --save=zig_static_host 'git+https://github.com/alogic0/zig-static-host.git#v0.3.0'
```

Import the modules you need in `build.zig`.

```zig
const zhost = b.dependency("zig_static_host", .{
    .target = target,
    .optimize = optimize,
});

// Pure-std modules (no zig-http-server import required):
exe.root_module.addImport("http_helpers", zhost.module("http_helpers"));
exe.root_module.addImport("spool", zhost.module("spool"));

// Static host module (uses zig-http-server):
exe.root_module.addImport("static_host", zhost.module("static_host"));
```

## Verification

```sh
zig fmt --check build.zig build.zig.zon src
zig build check test -j2
zig build check test -Doptimize=safe -j2
```

## License

MIT — see [LICENSE](LICENSE).

## Transport in 0.3.0

The manifest pins [zig-http-server 0.5.0](https://github.com/alogic0/zig-http-server/tree/7fe82a1bd97c8442787677a522579c86d0bf2091)
by Git commit and Zig package hash. Migrate hooks from `httpz` to
`static_host.web.Request` and `static_host.web.Response`. Route requests
through `Host.serve`. Replace `thread_pool_count` with `max_connections`
and choose a limit for the number of simultaneous connections. The default
is 128. Both `request_timeout` and `keepalive_timeout` remain in seconds.
Run `zig build check test --summary all` to exercise both hook boundaries,
file containment, redirects, HEAD and loopback responses.
