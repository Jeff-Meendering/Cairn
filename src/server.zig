//! Development server: serves the build output, rebuilds when sources change,
//! and reloads connected browsers.
//!
//! * Every connection is handled concurrently, so an idle keep-alive or
//!   speculative browser connection can no longer freeze the server.
//! * A watcher task rebuilds as soon as a source file changes; browsers wait on a
//!   long-poll and reload the moment the new build is ready.
//! * A failed build is shown in the browser (and the terminal) instead of
//!   leaving stale pages on screen.
const std = @import("std");
const Config = @import("config.zig").Config;
const Diagnostics = @import("diagnostics.zig").Diagnostics;
const fsutil = @import("fsutil.zig");
const paths = @import("paths.zig");
const site = @import("site.zig");
const html = @import("html.zig");
const watch = @import("watch.zig");

pub const ServeOptions = struct {
    site_root: []const u8 = ".",
    out_dir: []const u8 = ".cairn-dev",
    port: u16 = 1313,
    /// Address to bind. "0.0.0.0" makes the server reachable from other devices.
    host: []const u8 = "127.0.0.1",
    build_drafts: bool = false,
    build_future: bool = false,
};

const long_poll_ms = 25_000;
const max_file_bytes = 512 * 1024 * 1024;

pub fn run(allocator: std.mem.Allocator, io: std.Io, options: ServeOptions, initial_config: Config, diagnostics: *Diagnostics) !void {
    const bind_host = if (std.mem.eql(u8, options.host, "localhost")) "127.0.0.1" else options.host;
    var address = std.Io.net.IpAddress.parse(bind_host, options.port) catch {
        std.debug.print("error: '{s}' is not a valid IP address for --host\n", .{options.host});
        return error.InvalidArguments;
    };
    // A wildcard address is not something a browser can open; show localhost instead.
    const wildcard = std.mem.eql(u8, bind_host, "0.0.0.0") or std.mem.eql(u8, bind_host, "::");
    const shown_host = if (wildcard) "localhost" else if (std.mem.indexOfScalar(u8, bind_host, ':') != null)
        try std.fmt.allocPrint(allocator, "[{s}]", .{bind_host})
    else
        bind_host;
    const local_base = try std.fmt.allocPrint(allocator, "http://{s}:{d}", .{ shown_host, options.port });

    var state = DevState{
        .io = io,
        .site_root = options.site_root,
        .out_dir_path = options.out_dir,
        .local_base_url = local_base,
        .build_drafts = options.build_drafts,
        .build_future = options.build_future,
    };

    // Bind first: a port conflict should fail fast, before any build output.
    var server = try address.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);

    std.debug.print("\n  {s}\n", .{initial_config.title});
    diagnostics.print();
    state.source_stamp = computeSourceStamp(io, options.site_root) catch 0;
    state.rebuild();
    std.debug.print("  Serving at {s}/ (live reload enabled, Ctrl+C to stop)\n", .{local_base});
    if (wildcard) std.debug.print("  Reachable from other devices at http://<this-machine's-address>:{d}/\n", .{options.port});
    std.debug.print("\n", .{});

    var out = try fsutil.prepareOutputDir(io, options.out_dir);
    defer out.close(io);
    state.out_dir = out;

    var group: std.Io.Group = .init;
    defer group.cancel(io);
    group.concurrent(io, watchLoop, .{&state}) catch {
        std.debug.print("warning: could not start the file watcher; changes are picked up on request\n", .{});
        state.watch_on_request = true;
    };

    while (true) {
        const stream = server.accept(io) catch |err| {
            std.debug.print("warning: accept failed: {s}\n", .{@errorName(err)});
            continue;
        };
        group.concurrent(io, serveConnection, .{ &state, stream }) catch {
            // No spare thread: serve inline rather than dropping the request.
            serveConnection(&state, stream);
        };
    }
}

const DevState = struct {
    io: std.Io,
    site_root: []const u8,
    out_dir_path: []const u8,
    out_dir: std.Io.Dir = undefined,
    local_base_url: []const u8,
    build_drafts: bool,
    build_future: bool,
    watch_on_request: bool = false,

    /// Readers (requests) share the lock; a rebuild takes it exclusively so a
    /// request never observes a half-written site.
    files: std.Io.RwLock = .init,
    /// Serialises rebuilds and guards `source_stamp` / `error_html`.
    build_mutex: std.Io.Mutex = .init,
    source_stamp: u64 = 0,
    build_id: std.atomic.Value(u64) = .init(0),
    /// Rendered error page for the most recent failed build (smp-allocated), or null.
    error_html: ?[]u8 = null,

    fn checkForChanges(self: *DevState) void {
        const stamp = computeSourceStamp(self.io, self.site_root) catch return;
        self.build_mutex.lockUncancelable(self.io);
        const changed = stamp != self.source_stamp;
        if (changed) self.source_stamp = stamp;
        self.build_mutex.unlock(self.io);
        if (changed) self.rebuild();
    }

    fn rebuild(self: *DevState) void {
        const io = self.io;
        self.build_mutex.lockUncancelable(io);
        defer self.build_mutex.unlock(io);

        var build_arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
        defer build_arena.deinit();
        const allocator = build_arena.allocator();
        var diagnostics = Diagnostics.init(allocator);
        const start = std.Io.Clock.awake.now(io);

        // Requests read `error_html` and the output files under the shared lock,
        // so both change together under the exclusive one.
        const smp = std.heap.smp_allocator;
        self.files.lockUncancelable(io);
        const result = self.buildOnce(allocator, &diagnostics);
        var new_error: ?[]u8 = null;
        if (result) |_| {} else |err| {
            const report = diagnostics.format(allocator) catch "";
            new_error = renderErrorPage(smp, @errorName(err), report) catch null;
        }
        if (self.error_html) |old| smp.free(old);
        self.error_html = new_error;
        self.files.unlock(io);

        diagnostics.print();

        if (result) |summary| {
            const ms = elapsedMs(start, std.Io.Clock.awake.now(io));
            if (summary.up_to_date) {
                std.debug.print("  Up to date ({d}ms)\n", .{ms});
            } else {
                std.debug.print("  Built {d} pages: {d} written, {d} unchanged, {d} removed ({d}ms)\n", .{
                    summary.pages, summary.written, summary.unchanged, summary.removed, ms,
                });
            }
        } else |err| {
            std.debug.print("  Build failed: {s}\n", .{@errorName(err)});
        }
        _ = self.build_id.fetchAdd(1, .release);
    }

    fn buildOnce(self: *DevState, allocator: std.mem.Allocator, diagnostics: *Diagnostics) !site.BuildSummary {
        var cfg = try Config.load(allocator, self.io, self.site_root, diagnostics);
        // Links must point at the dev server, not the production host.
        cfg.setBaseUrl(self.local_base_url);
        return site.buildSite(allocator, self.io, .{
            .site_root = self.site_root,
            .out_dir = self.out_dir_path,
            .config = cfg,
            .build_drafts = self.build_drafts,
            .build_future = self.build_future,
        }, diagnostics);
    }
};

fn watchLoop(state: *DevState) std.Io.Cancelable!void {
    var watcher = watch.Watcher.init();
    defer watcher.deinit();
    watcher.watchTree(state.io, state.site_root);
    while (true) {
        const event = try watcher.wait(state.io);
        if (event.rescan) watcher.watchTree(state.io, state.site_root);
        // File stamps decide whether anything really changed; events only say "look now".
        state.checkForChanges();
    }
}

fn serveConnection(state: *DevState, stream: std.Io.net.Stream) void {
    defer stream.close(state.io);
    handleConnection(state, stream) catch |err| switch (err) {
        // The browser going away mid-response is routine, not worth a warning.
        error.WriteFailed, error.ReadFailed => {},
        else => std.debug.print("warning: request error: {s}\n", .{@errorName(err)}),
    };
}

fn handleConnection(state: *DevState, stream: std.Io.net.Stream) !void {
    const io = state.io;

    var request_arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer request_arena.deinit();
    const allocator = request_arena.allocator();

    var read_buffer: [8192]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    const first_line = (try reader.interface.takeDelimiter('\n')) orelse return;
    const request_line = try allocator.dupe(u8, first_line);
    while (try reader.interface.takeDelimiter('\n')) |header| {
        if (std.mem.trim(u8, header, "\r\n").len == 0) break;
    }

    const request = parseRequest(request_line) orelse {
        return writeResponse(io, stream, "405 Method Not Allowed", "text/plain; charset=utf-8", "Method Not Allowed", true);
    };
    const send_body = request.method == .get;

    if (std.mem.startsWith(u8, request.target, live_endpoint)) {
        return handleLivePoll(state, stream, allocator, request.target, send_body);
    }

    if (state.watch_on_request) state.checkForChanges();

    const file_path = routeToFile(allocator, request.target) catch |err| switch (err) {
        error.BadRequest => return writeResponse(io, stream, "400 Bad Request", "text/plain; charset=utf-8", "Bad Request", send_body),
        else => |e| return e,
    };

    state.files.lockSharedUncancelable(io);
    var locked = true;
    defer if (locked) state.files.unlockShared(io);

    // While the build is broken, every page shows what went wrong.
    if (state.error_html) |page| {
        if (std.mem.startsWith(u8, contentType(file_path), "text/html") or std.fs.path.extension(file_path).len == 0) {
            const copy = try allocator.dupe(u8, page);
            state.files.unlockShared(io);
            locked = false;
            return writeResponse(io, stream, "500 Internal Server Error", "text/html; charset=utf-8", copy, send_body);
        }
    }

    var served_path = file_path;
    var bytes_opt = readOutput(state, allocator, served_path);
    // Clean URL fallback: `/blog/post` -> `blog/post/index.html`
    if (bytes_opt == null and !std.mem.endsWith(u8, file_path, "index.html")) {
        served_path = try std.fmt.allocPrint(allocator, "{s}/index.html", .{file_path});
        bytes_opt = readOutput(state, allocator, served_path);
    }
    const not_found_page: ?[]const u8 = if (bytes_opt == null) readOutput(state, allocator, "404.html") else null;
    state.files.unlockShared(io);
    locked = false;

    const bytes = bytes_opt orelse {
        const body = try injectLiveReload(allocator, not_found_page orelse "<!doctype html><html><body><h1>404 Not Found</h1></body></html>");
        return writeResponse(io, stream, "404 Not Found", "text/html; charset=utf-8", body, send_body);
    };

    const ct = contentType(served_path);
    const body = if (std.mem.startsWith(u8, ct, "text/html")) try injectLiveReload(allocator, bytes) else bytes;
    try writeResponse(io, stream, "200 OK", ct, body, send_body);
}

fn readOutput(state: *DevState, allocator: std.mem.Allocator, path: []const u8) ?[]const u8 {
    return fsutil.readFileAlloc(state.out_dir, state.io, path, allocator, max_file_bytes) catch null;
}

const live_endpoint = "/__cairn_live";

/// `GET /__cairn_live?v=<id>` answers immediately when the site has been rebuilt
/// since `<id>` (or when no id is given), and otherwise waits for the next build.
fn handleLivePoll(state: *DevState, stream: std.Io.net.Stream, allocator: std.mem.Allocator, target: []const u8, send_body: bool) !void {
    const io = state.io;
    const seen: ?u64 = if (std.mem.indexOf(u8, target, "v=")) |idx|
        std.fmt.parseInt(u64, std.mem.trim(u8, target[idx + 2 ..], " \r\n&"), 10) catch null
    else
        null;

    var waited_ms: u64 = 0;
    while (seen != null and state.build_id.load(.acquire) == seen.? and waited_ms < long_poll_ms) : (waited_ms += 50) {
        if (state.watch_on_request) state.checkForChanges();
        try io.sleep(.fromMilliseconds(50), .awake);
    }
    const body = try std.fmt.allocPrint(allocator, "{d}", .{state.build_id.load(.acquire)});
    try writeResponse(io, stream, "200 OK", "text/plain; charset=utf-8", body, send_body);
}

const live_reload_script =
    \\<script>
    \\(function(){var v=null;function poll(){
    \\fetch('/__cairn_live?v='+(v===null?'':v),{cache:'no-store'}).then(function(r){return r.text()}).then(function(t){
    \\if(v===null){v=t}else if(t!==v){location.reload();return}poll();
    \\}).catch(function(){setTimeout(poll,1000)});
    \\}poll();})();
    \\</script>
;

fn injectLiveReload(allocator: std.mem.Allocator, page: []const u8) ![]const u8 {
    const insert_at = std.mem.lastIndexOf(u8, page, "</body>") orelse page.len;
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(allocator, page.len + live_reload_script.len + 1);
    out.appendSliceAssumeCapacity(page[0..insert_at]);
    out.appendSliceAssumeCapacity(live_reload_script);
    out.appendAssumeCapacity('\n');
    out.appendSliceAssumeCapacity(page[insert_at..]);
    return out.toOwnedSlice(allocator);
}

fn renderErrorPage(allocator: std.mem.Allocator, err_name: []const u8, report: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator,
        \\<!doctype html><html lang="en"><head><meta charset="utf-8"><title>Build failed · Cairn</title>
        \\<style>body{margin:0;padding:2rem;background:#1b1f24;color:#e6edf3;font:15px/1.6 ui-monospace,SFMono-Regular,Menlo,monospace}
        \\h1{color:#ff7b72;font-size:1.2rem}pre{white-space:pre-wrap;background:#0d1117;padding:1rem;border-radius:8px;border:1px solid #30363d}
        \\p{color:#8b949e}</style></head><body><h1>Build failed:
    );
    try out.append(allocator, ' ');
    try html.appendEscaped(&out, allocator, err_name);
    try out.appendSlice(allocator, "</h1><pre>");
    try html.appendEscaped(&out, allocator, if (report.len > 0) report else "No diagnostics were reported.");
    try out.appendSlice(allocator, "</pre><p>Fix the problem and save; this page reloads automatically.</p>\n");
    try out.appendSlice(allocator, live_reload_script);
    try out.appendSlice(allocator, "\n</body></html>\n");
    return out.toOwnedSlice(allocator);
}

const Request = struct { method: enum { get, head }, target: []const u8 };

fn parseRequest(line: []const u8) ?Request {
    var parts = std.mem.splitScalar(u8, std.mem.trimEnd(u8, line, "\r\n"), ' ');
    const method = parts.next() orelse return null;
    const target = parts.next() orelse return null;
    if (std.mem.eql(u8, method, "GET")) return .{ .method = .get, .target = target };
    if (std.mem.eql(u8, method, "HEAD")) return .{ .method = .head, .target = target };
    return null;
}

pub fn routeToFile(allocator: std.mem.Allocator, target: []const u8) ![]const u8 {
    const no_query = if (std.mem.indexOfScalar(u8, target, '?')) |idx| target[0..idx] else target;
    const no_fragment = if (std.mem.indexOfScalar(u8, no_query, '#')) |idx| no_query[0..idx] else no_query;
    const clean = std.mem.trimStart(u8, no_fragment, "/");
    const decoded = percentDecodePath(allocator, clean) catch return error.BadRequest;
    if (hasUnsafePathSegment(decoded)) {
        allocator.free(decoded);
        return error.BadRequest;
    }
    if (decoded.len == 0) {
        allocator.free(decoded);
        return allocator.dupe(u8, "index.html");
    }
    if (std.mem.endsWith(u8, decoded, "/")) {
        const result = try std.fmt.allocPrint(allocator, "{s}index.html", .{decoded});
        allocator.free(decoded);
        return result;
    }
    return decoded;
}

fn hasUnsafePathSegment(path: []const u8) bool {
    if (std.fs.path.isAbsolute(path)) return true;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |segment| {
        if (std.mem.eql(u8, segment, "..") or std.mem.eql(u8, segment, ".")) return true;
        for (segment) |ch| if (ch < 0x20 or ch == '\\') return true;
    }
    return false;
}

fn percentDecodePath(allocator: std.mem.Allocator, input: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < input.len) {
        if (input[i] == '%' and i + 2 < input.len) {
            const high = hexVal(input[i + 1]);
            const low = hexVal(input[i + 2]);
            if (high != null and low != null) {
                const decoded_byte = (high.? << 4) | low.?;
                if (decoded_byte == 0) return error.BadRequest;
                try out.append(allocator, decoded_byte);
                i += 3;
                continue;
            }
        }
        try out.append(allocator, input[i]);
        i += 1;
    }
    return out.toOwnedSlice(allocator);
}

fn hexVal(ch: u8) ?u8 {
    if (ch >= '0' and ch <= '9') return ch - '0';
    if (ch >= 'a' and ch <= 'f') return ch - 'a' + 10;
    if (ch >= 'A' and ch <= 'F') return ch - 'A' + 10;
    return null;
}

fn writeResponse(io: std.Io, stream: std.Io.net.Stream, status: []const u8, content_type: []const u8, body: []const u8, include_body: bool) !void {
    var buffer: [4096]u8 = undefined;
    var writer = stream.writer(io, &buffer);
    const w = &writer.interface;
    try w.print("HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n\r\n", .{ status, content_type, body.len });
    // writeAll: a single write() may send only part of a large body.
    if (include_body) try w.writeAll(body);
    try w.flush();
}

fn contentType(path: []const u8) []const u8 {
    const types = std.StaticStringMap([]const u8).initComptime(.{
        .{ ".html", "text/html; charset=utf-8" },
        .{ ".htm", "text/html; charset=utf-8" },
        .{ ".css", "text/css; charset=utf-8" },
        .{ ".js", "text/javascript; charset=utf-8" },
        .{ ".mjs", "text/javascript; charset=utf-8" },
        .{ ".json", "application/json; charset=utf-8" },
        .{ ".map", "application/json; charset=utf-8" },
        .{ ".webmanifest", "application/manifest+json" },
        .{ ".xml", "application/xml; charset=utf-8" },
        .{ ".txt", "text/plain; charset=utf-8" },
        .{ ".md", "text/markdown; charset=utf-8" },
        .{ ".csv", "text/csv; charset=utf-8" },
        .{ ".svg", "image/svg+xml" },
        .{ ".png", "image/png" },
        .{ ".jpg", "image/jpeg" },
        .{ ".jpeg", "image/jpeg" },
        .{ ".gif", "image/gif" },
        .{ ".webp", "image/webp" },
        .{ ".avif", "image/avif" },
        .{ ".ico", "image/x-icon" },
        .{ ".woff2", "font/woff2" },
        .{ ".woff", "font/woff" },
        .{ ".ttf", "font/ttf" },
        .{ ".otf", "font/otf" },
        .{ ".mp4", "video/mp4" },
        .{ ".webm", "video/webm" },
        .{ ".mp3", "audio/mpeg" },
        .{ ".ogg", "audio/ogg" },
        .{ ".wav", "audio/wav" },
        .{ ".pdf", "application/pdf" },
        .{ ".zip", "application/zip" },
        .{ ".wasm", "application/wasm" },
    });
    var lower_buf: [16]u8 = undefined;
    const ext = std.fs.path.extension(path);
    if (ext.len == 0 or ext.len > lower_buf.len) return "application/octet-stream";
    return types.get(std.ascii.lowerString(&lower_buf, ext)) orelse "application/octet-stream";
}

/// Fingerprint of every source file's path, size and mtime.
fn computeSourceStamp(io: std.Io, site_root: []const u8) !u64 {
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    var hasher = std.hash.Wyhash.init(0);
    var root_dir = try fsutil.openDirPath(io, site_root, .{ .iterate = true });
    defer root_dir.close(io);

    if (root_dir.statFile(io, "cairn.toml", .{})) |st| {
        hashU64(&hasher, fsutil.hashFileStat("cairn.toml", st));
    } else |_| {}

    for (watch.source_dirs) |wd| {
        var sub = root_dir.openDir(io, wd, .{ .iterate = true }) catch continue;
        defer sub.close(io);
        var walker = sub.walk(scratch) catch continue;
        defer walker.deinit();
        // The walk order is stable for an unchanged directory, which is all a change detector needs.
        while (walker.next(io) catch null) |entry| {
            if (entry.kind == .directory) continue;
            const rel = paths.toUrlPath(scratch, entry.path) catch continue;
            if (paths.hasAnyHiddenSegment(rel)) continue;
            const st = sub.statFile(io, entry.path, .{}) catch continue;
            hasher.update(wd);
            hashU64(&hasher, fsutil.hashFileStat(rel, st));
        }
    }
    return hasher.final();
}

fn hashU64(hasher: *std.hash.Wyhash, v: u64) void {
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &buf, v, .little);
    hasher.update(&buf);
}

fn elapsedMs(start_ts: std.Io.Timestamp, end_ts: std.Io.Timestamp) u64 {
    const ns: i96 = end_ts.nanoseconds - start_ts.nanoseconds;
    return @intCast(@max(0, @divFloor(ns, 1_000_000)));
}

test "route to file and reject traversal" {
    const gpa = std.testing.allocator;
    const r1 = try routeToFile(gpa, "/");
    defer gpa.free(r1);
    try std.testing.expectEqualStrings("index.html", r1);

    const r2 = try routeToFile(gpa, "/blog/hello/?ref=home#top");
    defer gpa.free(r2);
    try std.testing.expectEqualStrings("blog/hello/index.html", r2);

    const r3 = try routeToFile(gpa, "/docs/my%20guide/");
    defer gpa.free(r3);
    try std.testing.expectEqualStrings("docs/my guide/index.html", r3);

    const r4 = try routeToFile(gpa, "/a%2");
    defer gpa.free(r4);
    try std.testing.expectEqualStrings("a%2", r4);

    try std.testing.expectError(error.BadRequest, routeToFile(gpa, "/../etc/passwd"));
    try std.testing.expectError(error.BadRequest, routeToFile(gpa, "/%2e%2e/secret"));
    try std.testing.expectError(error.BadRequest, routeToFile(gpa, "/foo%00bar"));
    try std.testing.expectError(error.BadRequest, routeToFile(gpa, "/a/..%5c..%5cwin.ini"));
}

test "content types and live reload injection" {
    try std.testing.expectEqualStrings("text/html; charset=utf-8", contentType("blog/index.html"));
    try std.testing.expectEqualStrings("image/png", contentType("img/LOGO.PNG"));
    try std.testing.expectEqualStrings("video/mp4", contentType("clip.mp4"));
    try std.testing.expectEqualStrings("application/octet-stream", contentType("LICENSE"));

    const gpa = std.testing.allocator;
    const page = try injectLiveReload(gpa, "<html><body><p>x</p></body></html>");
    defer gpa.free(page);
    try std.testing.expect(std.mem.indexOf(u8, page, "__cairn_live").? < std.mem.indexOf(u8, page, "</body>").?);

    const err_page = try renderErrorPage(gpa, "BuildFailed", "error[x]: layouts/a.html:1: <oops>");
    defer gpa.free(err_page);
    try std.testing.expect(std.mem.indexOf(u8, err_page, "&lt;oops&gt;") != null);
}
