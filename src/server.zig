const std = @import("std");
const Config = @import("config.zig").Config;
const Diagnostics = @import("diagnostics.zig").Diagnostics;
const fsutil = @import("fsutil.zig");
const incremental = @import("incremental.zig");
const paths = @import("paths.zig");
const site = @import("site.zig");
const html = @import("html.zig");
const watch = @import("watch.zig");

pub const ServeOptions = struct {
    site_root: []const u8 = ".",
    out_dir: []const u8 = ".cairn-dev",
    port: u16 = 1313,
    host: []const u8 = "127.0.0.1",
    build_drafts: bool = false,
    build_future: bool = false,
};

const long_poll_ms = 25_000;
const poll_rescan_interval_ns = 300 * std.time.ns_per_ms;
const max_file_bytes = 512 * 1024 * 1024;
const max_headers = 128;
const live_endpoint = "/__cairn_live";

pub fn run(allocator: std.mem.Allocator, io: std.Io, options: ServeOptions, initial_config: Config, diagnostics: *Diagnostics) !void {
    _ = diagnostics;
    const bind_host = if (std.mem.eql(u8, options.host, "localhost")) "127.0.0.1" else options.host;
    var address = std.Io.net.IpAddress.parse(bind_host, options.port) catch {
        std.debug.print("error: '{s}' is not a valid IP address for --host\n", .{options.host});
        return error.InvalidArguments;
    };

    var server = try address.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const bound_port = server.socket.address.getPort();

    const wildcard = std.mem.eql(u8, bind_host, "0.0.0.0") or std.mem.eql(u8, bind_host, "::");
    const owned_host: ?[]u8 = if (!wildcard and std.mem.indexOfScalar(u8, bind_host, ':') != null)
        try std.fmt.allocPrint(allocator, "[{s}]", .{bind_host})
    else
        null;
    defer if (owned_host) |h| allocator.free(h);
    const shown_host = if (wildcard) "localhost" else owned_host orelse bind_host;
    const local_base = try std.fmt.allocPrint(allocator, "http://{s}:{d}", .{ shown_host, bound_port });
    defer allocator.free(local_base);

    const nonce: u64 = @truncate(@as(u128, @bitCast(@as(i128, std.Io.Clock.awake.now(io).nanoseconds))));
    var state = DevState{
        .io = io,
        .site_root = options.site_root,
        .out_dir_path = options.out_dir,
        .local_base_url = local_base,
        .build_drafts = options.build_drafts,
        .build_future = options.build_future,
        .nonce = nonce,
    };
    defer state.deinit();

    std.debug.print("\n  {s}\n", .{initial_config.title});
    state.source_stamp = computeSourceStamp(io, options.site_root) catch 0;
    state.rebuild();
    std.debug.print("  Serving at {s}/ (live reload enabled, Ctrl+C to stop)\n", .{local_base});
    if (wildcard) std.debug.print("  Reachable from other devices at http://<this-machine's-address>:{d}/\n", .{bound_port});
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
        const stream = server.accept(io) catch |err| switch (err) {
            error.Canceled => return,
            else => {
                std.debug.print("warning: accept failed: {s}\n", .{@errorName(err)});
                io.sleep(.fromMilliseconds(50), .awake) catch return;
                continue;
            },
        };
        group.concurrent(io, serveConnection, .{ &state, stream, false }) catch {
            serveConnection(&state, stream, true);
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
    nonce: u64,
    watch_on_request: bool = false,

    files_lock: std.Io.RwLock = .init,
    build_mutex: std.Io.Mutex = .init,
    source_stamp: u64 = 0,
    build_id: std.atomic.Value(u64) = .init(0),
    last_poll_check_ns: std.atomic.Value(i64) = .init(0),
    error_html: ?[]u8 = null,

    fn deinit(self: *DevState) void {
        if (self.error_html) |old| std.heap.smp_allocator.free(old);
        self.error_html = null;
    }

    fn currentToken(self: *const DevState, buf: *[48]u8) []const u8 {
        return std.fmt.bufPrint(buf, "{x}-{d}", .{ self.nonce, self.build_id.load(.acquire) }) catch "0-0";
    }

    fn checkForChangesThrottled(self: *DevState) void {
        const now: i64 = @truncate(std.Io.Clock.awake.now(self.io).nanoseconds);
        const last = self.last_poll_check_ns.load(.monotonic);
        if (now - last < poll_rescan_interval_ns) return;
        if (self.last_poll_check_ns.cmpxchgWeak(last, now, .acq_rel, .monotonic) != null) return;
        self.checkForChanges();
    }

    fn checkForChanges(self: *DevState) void {
        self.build_mutex.lockUncancelable(self.io);
        defer self.build_mutex.unlock(self.io);
        const stamp = computeSourceStamp(self.io, self.site_root) catch return;
        if (stamp == self.source_stamp) return;
        self.source_stamp = stamp;
        self.rebuildLocked();
    }

    fn rebuild(self: *DevState) void {
        self.build_mutex.lockUncancelable(self.io);
        defer self.build_mutex.unlock(self.io);
        self.rebuildLocked();
    }

    fn rebuildLocked(self: *DevState) void {
        const io = self.io;
        var build_arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
        defer build_arena.deinit();
        const allocator = build_arena.allocator();
        var diagnostics = Diagnostics.init(allocator);
        const start = std.Io.Clock.awake.now(io);

        const smp = std.heap.smp_allocator;
        self.files_lock.lockUncancelable(io);
        const had_error = self.error_html != null;
        const result = self.buildOnce(allocator, &diagnostics);
        const next_id = self.build_id.load(.monotonic) + 1;
        var token_buf: [48]u8 = undefined;
        const next_token = std.fmt.bufPrint(&token_buf, "{x}-{d}", .{ self.nonce, next_id }) catch "0-0";
        var new_error: ?[]u8 = null;
        if (result) |_| {} else |err| {
            const report = diagnostics.format(allocator) catch "";
            new_error = renderErrorPage(smp, @errorName(err), report, next_token) catch null;
        }
        if (self.error_html) |old| smp.free(old);
        self.error_html = new_error;
        self.files_lock.unlock(io);

        diagnostics.print();

        var should_bump = had_error or new_error != null;
        if (result) |summary| {
            const ms = elapsedMs(start, std.Io.Clock.awake.now(io));
            if (summary.up_to_date) {
                std.debug.print("  Up to date ({d}ms)\n", .{ms});
            } else {
                should_bump = true;
                std.debug.print("  Built {d} pages: {d} written, {d} unchanged, {d} removed ({d}ms)\n", .{
                    summary.pages, summary.written, summary.unchanged, summary.removed, ms,
                });
            }
        } else |err| {
            should_bump = true;
            std.debug.print("  Build failed: {s}\n", .{@errorName(err)});
        }
        if (should_bump) _ = self.build_id.fetchAdd(1, .release);
    }

    fn buildOnce(self: *DevState, allocator: std.mem.Allocator, diagnostics: *Diagnostics) !site.BuildSummary {
        var cfg = try Config.load(allocator, self.io, self.site_root, diagnostics);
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
        state.checkForChanges();
    }
}

fn serveConnection(state: *DevState, stream: std.Io.net.Stream, inline_mode: bool) void {
    defer stream.close(state.io);
    handleConnection(state, stream, inline_mode) catch |err| switch (err) {
        error.WriteFailed, error.ReadFailed => {},
        else => std.debug.print("warning: request error: {s}\n", .{@errorName(err)}),
    };
}

fn handleConnection(state: *DevState, stream: std.Io.net.Stream, inline_mode: bool) !void {
    const io = state.io;

    var request_arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer request_arena.deinit();
    const allocator = request_arena.allocator();

    var read_buffer: [8192]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    const first_line = (reader.interface.takeDelimiter('\n') catch |err| switch (err) {
        error.StreamTooLong => return writeResponse(io, stream, "414 URI Too Long", "text/plain; charset=utf-8", "URI Too Long", true, ""),
        else => return err,
    }) orelse return;
    const request_line = try allocator.dupe(u8, first_line);

    var header_count: usize = 0;
    while (true) {
        const header = (reader.interface.takeDelimiter('\n') catch |err| switch (err) {
            error.StreamTooLong => return writeResponse(io, stream, "431 Request Header Fields Too Large", "text/plain; charset=utf-8", "Request Header Fields Too Large", true, ""),
            else => return err,
        }) orelse break;
        if (std.mem.trim(u8, header, "\r\n").len == 0) break;
        header_count += 1;
        if (header_count > max_headers) {
            return writeResponse(io, stream, "431 Request Header Fields Too Large", "text/plain; charset=utf-8", "Too Many Headers", true, "");
        }
    }

    const request = switch (parseRequest(request_line)) {
        .ok => |r| r,
        .bad_request => return writeResponse(io, stream, "400 Bad Request", "text/plain; charset=utf-8", "Bad Request", true, ""),
        .method_not_allowed => return writeResponse(io, stream, "405 Method Not Allowed", "text/plain; charset=utf-8", "Method Not Allowed", true, "Allow: GET, HEAD\r\n"),
    };
    const send_body = request.method == .get;

    if (isLiveEndpoint(request.target)) {
        return handleLivePoll(state, stream, request.target, send_body, inline_mode);
    }

    if (state.watch_on_request) state.checkForChangesThrottled();

    const file_path = routeToFile(allocator, request.target) catch |err| switch (err) {
        error.BadRequest => return writeResponse(io, stream, "400 Bad Request", "text/plain; charset=utf-8", "Bad Request", send_body, ""),
        else => |e| return e,
    };

    if (isInternalOutputFile(file_path)) {
        return writeResponse(io, stream, "404 Not Found", "text/plain; charset=utf-8", "Not Found", send_body, "");
    }

    state.files_lock.lockSharedUncancelable(io);
    var locked = true;
    defer if (locked) state.files_lock.unlockShared(io);

    var token_buf: [48]u8 = undefined;
    const token = state.currentToken(&token_buf);

    if (state.error_html) |page| {
        const ct = contentType(file_path);
        if (std.mem.startsWith(u8, ct, "text/html") or std.mem.eql(u8, ct, "application/octet-stream")) {
            const copy = try allocator.dupe(u8, page);
            state.files_lock.unlockShared(io);
            locked = false;
            return writeResponse(io, stream, "500 Internal Server Error", "text/html; charset=utf-8", copy, send_body, "");
        }
    }

    const bytes_opt = try readOutput(state, allocator, file_path);
    if (bytes_opt == null and !std.mem.endsWith(u8, file_path, "index.html")) {
        const dir_index = try std.fmt.allocPrint(allocator, "{s}/index.html", .{file_path});
        if (fsutil.pathExists(state.out_dir, io, dir_index)) {
            state.files_lock.unlockShared(io);
            locked = false;
            const query_pos = std.mem.indexOfScalar(u8, request.target, '?') orelse request.target.len;
            const path_part = std.mem.trimEnd(u8, request.target[0..query_pos], "/");
            const location = try std.fmt.allocPrint(allocator, "Location: {s}/{s}\r\n", .{ path_part, request.target[query_pos..] });
            return writeResponse(io, stream, "302 Found", "text/plain; charset=utf-8", "", send_body, location);
        }
    }
    const not_found_page: ?[]const u8 = if (bytes_opt == null) try readOutput(state, allocator, "404.html") else null;
    state.files_lock.unlockShared(io);
    locked = false;

    const bytes = bytes_opt orelse {
        const body = try injectLiveReload(allocator, not_found_page orelse "<!doctype html><html><body><h1>404 Not Found</h1></body></html>", token);
        return writeResponse(io, stream, "404 Not Found", "text/html; charset=utf-8", body, send_body, "");
    };

    const content_type = contentType(file_path);
    const body = if (std.mem.startsWith(u8, content_type, "text/html")) try injectLiveReload(allocator, bytes, token) else bytes;
    try writeResponse(io, stream, "200 OK", content_type, body, send_body, "");
}

fn isInternalOutputFile(path: []const u8) bool {
    return std.mem.eql(u8, path, fsutil.output_marker) or std.mem.eql(u8, path, incremental.manifest_file);
}

fn isLiveEndpoint(target: []const u8) bool {
    return std.mem.eql(u8, target, live_endpoint) or std.mem.startsWith(u8, target, live_endpoint ++ "?");
}

fn readOutput(state: *DevState, allocator: std.mem.Allocator, path: []const u8) !?[]const u8 {
    return fsutil.readFileAlloc(state.out_dir, state.io, path, allocator, max_file_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
}

fn parseQueryParam(target: []const u8, name: []const u8) ?[]const u8 {
    const q = std.mem.indexOfScalar(u8, target, '?') orelse return null;
    var it = std.mem.splitScalar(u8, target[q + 1 ..], '&');
    while (it.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (std.mem.eql(u8, pair[0..eq], name)) return pair[eq + 1 ..];
    }
    return null;
}

fn handleLivePoll(state: *DevState, stream: std.Io.net.Stream, target: []const u8, send_body: bool, inline_mode: bool) !void {
    const io = state.io;
    const seen = parseQueryParam(target, "v");

    var token_buf: [48]u8 = undefined;
    if (!inline_mode and seen != null) {
        var waited_ms: u64 = 0;
        while (waited_ms < long_poll_ms) : (waited_ms += 50) {
            if (!std.mem.eql(u8, state.currentToken(&token_buf), seen.?)) break;
            if (state.watch_on_request) state.checkForChangesThrottled();
            try io.sleep(.fromMilliseconds(50), .awake);
        }
    }
    const token = state.currentToken(&token_buf);
    try writeResponse(io, stream, "200 OK", "text/plain; charset=utf-8", token, send_body, "");
}

fn appendLiveReloadScript(out: *std.ArrayList(u8), allocator: std.mem.Allocator, token: []const u8) !void {
    try out.print(allocator,
        \\<script>
        \\(function(){{var v='{s}';function poll(){{
        \\fetch('/__cairn_live?v='+encodeURIComponent(v),{{cache:'no-store'}}).then(function(r){{
        \\if(!r.ok)throw new Error(r.status);return r.text();
        \\}}).then(function(t){{
        \\if(t!==v){{location.reload();return}}poll();
        \\}}).catch(function(){{setTimeout(poll,1000)}});
        \\}}poll();}})();
        \\</script>
    , .{token});
}

fn lastIndexOfBodyClose(page: []const u8) ?usize {
    const tag = "</body>";
    if (page.len < tag.len) return null;
    var i: usize = page.len - tag.len;
    while (true) {
        if (std.ascii.eqlIgnoreCase(page[i .. i + tag.len], tag)) return i;
        if (i == 0) return null;
        i -= 1;
    }
}

fn injectLiveReload(allocator: std.mem.Allocator, page: []const u8, token: []const u8) ![]const u8 {
    const insert_at = lastIndexOfBodyClose(page) orelse page.len;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, page.len + token.len + 280);
    try out.appendSlice(allocator, page[0..insert_at]);
    try appendLiveReloadScript(&out, allocator, token);
    try out.append(allocator, '\n');
    try out.appendSlice(allocator, page[insert_at..]);
    return out.toOwnedSlice(allocator);
}

fn renderErrorPage(allocator: std.mem.Allocator, err_name: []const u8, report: []const u8, token: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator,
        \\<!doctype html><html lang="en"><head><meta charset="utf-8"><title>Build failed · Cairn</title>
        \\<style>body{margin:0;padding:2rem;background:#1b1f24;color:#e6edf3;font:15px/1.6 ui-monospace,SFMono-Regular,Menlo,monospace}
        \\h1{color:#ff7b72;font-size:1.2rem}pre{white-space:pre-wrap;background:#0d1117;padding:1rem;border-radius:8px;border:1px solid #30363d}
        \\p{color:#8b949e}</style></head><body><h1>Build failed: 
    );
    try html.appendEscaped(&out, allocator, err_name);
    try out.appendSlice(allocator, "</h1><pre>");
    try html.appendEscaped(&out, allocator, if (report.len > 0) report else "No diagnostics were reported.");
    try out.appendSlice(allocator, "</pre><p>Fix the problem and save; this page reloads automatically.</p>\n");
    try appendLiveReloadScript(&out, allocator, token);
    try out.appendSlice(allocator, "\n</body></html>\n");
    return out.toOwnedSlice(allocator);
}

const Request = struct { method: enum { get, head }, target: []const u8 };
const ParseResult = union(enum) { ok: Request, bad_request, method_not_allowed };

fn parseRequest(line: []const u8) ParseResult {
    var parts = std.mem.splitScalar(u8, std.mem.trimEnd(u8, line, "\r\n"), ' ');
    const method = parts.next() orelse return .bad_request;
    const target = parts.next() orelse return .bad_request;
    if (method.len == 0 or target.len == 0 or target[0] != '/') return .bad_request;
    if (std.mem.eql(u8, method, "GET")) return .{ .ok = .{ .method = .get, .target = target } };
    if (std.mem.eql(u8, method, "HEAD")) return .{ .ok = .{ .method = .head, .target = target } };
    return .method_not_allowed;
}

pub fn routeToFile(allocator: std.mem.Allocator, target: []const u8) ![]const u8 {
    const cut = std.mem.indexOfAny(u8, target, "?#") orelse target.len;
    const clean = std.mem.trimStart(u8, target[0..cut], "/");
    const decoded = try percentDecodePath(allocator, clean);
    errdefer allocator.free(decoded);
    if (decoded.len == 0) {
        allocator.free(decoded);
        return allocator.dupe(u8, "index.html");
    }
    const trimmed = std.mem.trimEnd(u8, decoded, "/");
    if (trimmed.len == 0 or !fsutil.isSafeRelativePath(trimmed)) return error.BadRequest;
    if (std.mem.endsWith(u8, decoded, "/")) {
        const result = try std.fmt.allocPrint(allocator, "{s}/index.html", .{trimmed});
        allocator.free(decoded);
        return result;
    }
    return decoded;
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

fn writeResponse(
    io: std.Io,
    stream: std.Io.net.Stream,
    status: []const u8,
    content_type: []const u8,
    body: []const u8,
    include_body: bool,
    extra_headers: []const u8,
) !void {
    var buffer: [4096]u8 = undefined;
    var writer = stream.writer(io, &buffer);
    const w = &writer.interface;
    try w.print(
        "HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n{s}\r\n",
        .{ status, content_type, body.len, extra_headers },
    );
    if (include_body and body.len > 0) try w.writeAll(body);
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

/// Order-independent fingerprint of every source file's path, size, and mtime.
fn computeSourceStamp(io: std.Io, site_root: []const u8) !u64 {
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    var acc_xor: u64 = 0;
    var acc_sum: u64 = 0;
    var root_dir = try fsutil.openDirPath(io, site_root, .{ .iterate = true });
    defer root_dir.close(io);

    if (root_dir.statFile(io, "cairn.toml", .{})) |st| {
        const h = fsutil.hashFileStat("cairn.toml", st);
        acc_xor ^= h;
        acc_sum +%= h;
    } else |_| {}

    for (watch.source_dirs) |source_dir| {
        var sub = root_dir.openDir(io, source_dir, .{ .iterate = true }) catch continue;
        defer sub.close(io);
        var walker = sub.walk(scratch) catch continue;
        defer walker.deinit();
        while (walker.next(io) catch null) |entry| {
            if (entry.kind == .directory) continue;
            const rel = paths.toUrlPath(scratch, entry.path) catch continue;
            if (paths.hasAnyHiddenSegment(rel)) continue;
            const st = sub.statFile(io, entry.path, .{}) catch continue;
            if (st.kind == .directory) continue;
            var h = std.hash.Wyhash.init(0);
            h.update(source_dir);
            h.update(&.{0});
            var stat_buf: [8]u8 = undefined;
            std.mem.writeInt(u64, &stat_buf, fsutil.hashFileStat(rel, st), .little);
            h.update(&stat_buf);
            const digest = h.final();
            acc_xor ^= digest;
            acc_sum +%= digest;
        }
    }
    return acc_xor ^ (acc_sum *% 0x9E3779B97F4A7C15);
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
    const page = try injectLiveReload(gpa, "<html><body><p>x</p></BODY></html>", "abc-1");
    defer gpa.free(page);
    try std.testing.expect(std.mem.indexOf(u8, page, "__cairn_live").? < std.mem.indexOf(u8, page, "</BODY>").?);

    const err_page = try renderErrorPage(gpa, "BuildFailed", "error[x]: layouts/a.html:1: <oops>", "abc-1");
    defer gpa.free(err_page);
    try std.testing.expect(std.mem.indexOf(u8, err_page, "&lt;oops&gt;") != null);

    try std.testing.expect(isLiveEndpoint("/__cairn_live"));
    try std.testing.expect(isLiveEndpoint("/__cairn_live?v=1"));
    try std.testing.expect(!isLiveEndpoint("/__cairn_live_other"));
    try std.testing.expectEqualStrings("abc-2", parseQueryParam("/__cairn_live?x=1&v=abc-2&y=3", "v").?);
}
