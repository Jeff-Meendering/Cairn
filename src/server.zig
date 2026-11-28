const std = @import("std");
const Config = @import("config.zig").Config;
const Diagnostics = @import("diagnostics.zig").Diagnostics;
const fsutil = @import("fsutil.zig");
const paths = @import("paths.zig");
const site = @import("site.zig");

pub const ServeOptions = struct {
    site_root: []const u8 = ".",
    out_dir: []const u8 = ".cairn-dev",
    port: u16 = 1313,
    build_drafts: bool = false,
    build_future: bool = false,
};

pub fn run(allocator: std.mem.Allocator, io: std.Io, options: ServeOptions, initial_config: Config, diagnostics: *Diagnostics) !void {
    var dev_cfg = initial_config;
    const local_base = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}", .{options.port});
    dev_cfg.base_url = local_base;

    var state = DevState{
        .io = io,
        .site_root = options.site_root,
        .out_dir = options.out_dir,
        .local_base_url = local_base,
        .build_drafts = options.build_drafts,
        .build_future = options.build_future,
    };

    const start_ts = std.Io.Clock.awake.now(io);
    const summary = try site.buildSite(allocator, io, .{
        .site_root = options.site_root,
        .out_dir = options.out_dir,
        .config = dev_cfg,
        .build_drafts = options.build_drafts,
        .build_future = options.build_future,
    }, diagnostics);
    diagnostics.print();
    const end_ts = std.Io.Clock.awake.now(io);
    const elapsed_ms = elapsedMs(start_ts, end_ts);

    std.debug.print("\n  {s}\n", .{dev_cfg.title});
    std.debug.print("  Built {d} pages in {d}ms\n", .{ summary.pages_written, elapsed_ms });
    std.debug.print("  Serving at {s}/ (live reload enabled)\n\n", .{local_base});

    state.source_stamp = computeSourceStamp(std.heap.page_allocator, io, options.site_root, options.out_dir) catch 0;
    state.build_id = 1;

    var out = try fsutil.openDirPath(io, options.out_dir, .{ .iterate = true });
    defer out.close(io);

    var address: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(options.port) };
    var server = try address.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);

    while (true) {
        const stream = try server.accept(io);
        handleConnection(&state, out, stream) catch |err| {
            std.debug.print("warning: request error: {s}\n", .{@errorName(err)});
        };
    }
}

const DevState = struct {
    io: std.Io,
    site_root: []const u8,
    out_dir: []const u8,
    local_base_url: []const u8,
    build_drafts: bool,
    build_future: bool,
    source_stamp: u64 = 0,
    build_id: u64 = 0,
    last_check_ns: i96 = 0,

    const min_check_interval_ns: i96 = 250 * std.time.ns_per_ms;

    fn rebuildIfChanged(self: *DevState, force_check: bool) !void {
        const now_ns = std.Io.Clock.awake.now(self.io).nanoseconds;
        if (!force_check and self.last_check_ns != 0 and (now_ns - self.last_check_ns) < min_check_interval_ns) {
            return;
        }
        self.last_check_ns = now_ns;

        const stamp = try computeSourceStamp(std.heap.smp_allocator, self.io, self.site_root, self.out_dir);
        if (stamp == self.source_stamp) return;

        var build_arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
        defer build_arena.deinit();
        const allocator = build_arena.allocator();
        var diagnostics = Diagnostics.init(allocator);

        const start_ts = std.Io.Clock.awake.now(self.io);
        var cfg = Config.load(allocator, self.io, self.site_root, &diagnostics) catch |err| {
            diagnostics.print();
            std.debug.print("Rebuild failed (config): {s}\n", .{@errorName(err)});
            self.source_stamp = stamp;
            return;
        };
        cfg.base_url = self.local_base_url;

        const summary = site.buildSite(allocator, self.io, .{
            .site_root = self.site_root,
            .out_dir = self.out_dir,
            .config = cfg,
            .build_drafts = self.build_drafts,
            .build_future = self.build_future,
        }, &diagnostics) catch |err| {
            diagnostics.print();
            std.debug.print("Rebuild failed: {s}\n", .{@errorName(err)});
            self.source_stamp = stamp;
            return;
        };
        diagnostics.print();

        const end_ts = std.Io.Clock.awake.now(self.io);
        self.source_stamp = stamp;
        self.build_id +%= 1;
        std.debug.print("Rebuilt {d} pages ({d} skipped) in {d}ms\n", .{
            summary.pages_written,
            summary.incremental_skipped,
            elapsedMs(start_ts, end_ts),
        });
    }
};

fn handleConnection(state: *DevState, out_dir: std.Io.Dir, stream: std.Io.net.Stream) !void {
    const io = state.io;
    defer stream.close(io);

    var request_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer request_arena.deinit();
    const allocator = request_arena.allocator();

    var read_buffer: [4096]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    const request_line = (try reader.interface.takeDelimiter('\n')) orelse return;
    while (try reader.interface.takeDelimiter('\n')) |header| {
        if (std.mem.eql(u8, std.mem.trim(u8, header, "\r\n"), "")) break;
    }

    const request = parseRequest(request_line) orelse {
        try writeResponse(io, stream, "405 Method Not Allowed", "text/plain; charset=utf-8", "Method Not Allowed", true);
        return;
    };

    if (std.mem.startsWith(u8, request.target, "/__cairn_version")) {
        try state.rebuildIfChanged(true);
        const body = try std.fmt.allocPrint(allocator, "{d}\n", .{state.build_id});
        try writeResponse(io, stream, "200 OK", "text/plain; charset=utf-8", body, request.method == .get);
        return;
    }

    try state.rebuildIfChanged(false);

    var file_path = routeToFile(allocator, request.target) catch |err| switch (err) {
        error.BadRequest => {
            try writeResponse(io, stream, "400 Bad Request", "text/plain; charset=utf-8", "Bad Request", request.method == .get);
            return;
        },
        else => |e| return e,
    };

    var bytes_opt = fsutil.readFileAlloc(out_dir, io, file_path, allocator, 64 * 1024 * 1024) catch |err| switch (err) {
        error.FileNotFound, error.IsDir => null,
        else => |e| return e,
    };

    // Clean URL fallback: `/blog/post` -> `blog/post/index.html`
    if (bytes_opt == null and !std.mem.endsWith(u8, file_path, "/index.html") and !std.mem.eql(u8, file_path, "index.html")) {
        const alt = try std.fmt.allocPrint(allocator, "{s}/index.html", .{file_path});
        if (fsutil.readFileAlloc(out_dir, io, alt, allocator, 64 * 1024 * 1024)) |b| {
            file_path = alt;
            bytes_opt = b;
        } else |_| {}
    }

    const bytes = bytes_opt orelse {
        const body404 = fsutil.readFileAlloc(out_dir, io, "404.html", allocator, 64 * 1024 * 1024) catch "Not Found";
        const injected404 = injectLiveReload(allocator, body404) catch body404;
        try writeResponse(io, stream, "404 Not Found", "text/html; charset=utf-8", injected404, request.method == .get);
        return;
    };

    const ct = contentType(file_path);
    if (std.mem.startsWith(u8, ct, "text/html")) {
        const injected = injectLiveReload(allocator, bytes) catch bytes;
        try writeResponse(io, stream, "200 OK", ct, injected, request.method == .get);
    } else {
        try writeResponse(io, stream, "200 OK", ct, bytes, request.method == .get);
    }
}

fn injectLiveReload(allocator: std.mem.Allocator, html: []const u8) ![]const u8 {
    const script =
        \\<script>
        \\(function(){var v=null;function check(){
        \\fetch('/__cairn_version',{cache:'no-store'}).then(function(r){return r.text()}).then(function(t){
        \\if(v===null){v=t;return}if(t!==v)location.reload();
        \\}).catch(function(){});
        \\}setInterval(check,800);check();})();
        \\</script>
    ;
    const close_body = std.mem.lastIndexOf(u8, html, "</body>") orelse return html;
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(allocator, html.len + script.len + 1);
    try out.appendSlice(allocator, html[0..close_body]);
    try out.appendSlice(allocator, script);
    try out.append(allocator, '\n');
    try out.appendSlice(allocator, html[close_body..]);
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
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |segment| {
        if (std.mem.eql(u8, segment, "..") or std.mem.eql(u8, segment, ".")) return true;
        for (segment) |ch| if (ch < 0x20) return true;
    }
    return false;
}

fn percentDecodePath(allocator: std.mem.Allocator, input: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < input.len) {
        if (input[i] == '%' and i + 2 < input.len) {
            const high = hexVal(input[i + 1]) orelse {
                try out.append(allocator, input[i]);
                i += 1;
                continue;
            };
            const low = hexVal(input[i + 2]) orelse {
                try out.append(allocator, input[i]);
                i += 1;
                continue;
            };
            const decoded_byte = (high << 4) | low;
            if (decoded_byte == 0) return error.BadRequest;
            try out.append(allocator, decoded_byte);
            i += 3;
        } else {
            try out.append(allocator, input[i]);
            i += 1;
        }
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
    var header_buf: [512]u8 = undefined;
    const header = std.fmt.bufPrint(&header_buf, "HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\nCache-Control: no-cache\r\nX-Content-Type-Options: nosniff\r\n\r\n", .{ status, content_type, body.len }) catch return;
    var writer = stream.writer(io, &.{});
    _ = try writer.interface.write(header);
    if (include_body and body.len > 0) _ = try writer.interface.write(body);
}

fn contentType(path: []const u8) []const u8 {
    const ext = std.fs.path.extension(path);
    if (std.mem.eql(u8, ext, ".html")) return "text/html; charset=utf-8";
    if (std.mem.eql(u8, ext, ".css")) return "text/css; charset=utf-8";
    if (std.mem.eql(u8, ext, ".js")) return "text/javascript; charset=utf-8";
    if (std.mem.eql(u8, ext, ".json")) return "application/json; charset=utf-8";
    if (std.mem.eql(u8, ext, ".xml")) return "application/xml; charset=utf-8";
    if (std.mem.eql(u8, ext, ".svg")) return "image/svg+xml";
    if (std.mem.eql(u8, ext, ".png")) return "image/png";
    if (std.mem.eql(u8, ext, ".jpg") or std.mem.eql(u8, ext, ".jpeg")) return "image/jpeg";
    if (std.mem.eql(u8, ext, ".gif")) return "image/gif";
    if (std.mem.eql(u8, ext, ".webp")) return "image/webp";
    if (std.mem.eql(u8, ext, ".avif")) return "image/avif";
    if (std.mem.eql(u8, ext, ".ico")) return "image/x-icon";
    if (std.mem.eql(u8, ext, ".woff2")) return "font/woff2";
    if (std.mem.eql(u8, ext, ".woff")) return "font/woff";
    if (std.mem.eql(u8, ext, ".txt")) return "text/plain; charset=utf-8";
    if (std.mem.eql(u8, ext, ".wasm")) return "application/wasm";
    return "application/octet-stream";
}

fn computeSourceStamp(allocator: std.mem.Allocator, io: std.Io, site_root: []const u8, out_dir: []const u8) !u64 {
    _ = out_dir;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    var hasher = std.hash.Wyhash.init(0);
    var root_dir = try fsutil.openDirPath(io, site_root, .{ .iterate = true });
    defer root_dir.close(io);

    // Hash cairn.toml
    if (root_dir.statFile(io, "cairn.toml", .{})) |st| {
        hashEntry(&hasher, "cairn.toml", st);
    } else |_| {}

    // Hash all standard Cairn source directories
    const watch_dirs = [_][]const u8{ "content", "layouts", "static", "data", "themes" };
    for (watch_dirs) |wd| {
        var sub = root_dir.openDir(io, wd, .{ .iterate = true }) catch continue;
        defer sub.close(io);
        var walker = sub.walk(scratch) catch continue;
        defer walker.deinit();
        while (walker.next(io) catch null) |entry| {
            if (entry.kind == .directory) continue;
            const rel = paths.toUrlPath(scratch, entry.path) catch continue;
            if (paths.hasAnyHiddenSegment(rel)) continue;
            const st = sub.statFile(io, entry.path, .{}) catch continue;
            hasher.update(wd);
            hasher.update("/");
            hashEntry(&hasher, rel, st);
        }
    }

    return hasher.final();
}

fn hashEntry(hasher: *std.hash.Wyhash, rel: []const u8, st: std.Io.File.Stat) void {
    hasher.update(rel);
    hasher.update(&.{0});
    var sbuf: [8]u8 = undefined;
    var tbuf: [16]u8 = undefined;
    std.mem.writeInt(u64, &sbuf, st.size, .little);
    std.mem.writeInt(i128, &tbuf, @intCast(st.mtime.nanoseconds), .little);
    hasher.update(&sbuf);
    hasher.update(&tbuf);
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

    try std.testing.expectError(error.BadRequest, routeToFile(gpa, "/../etc/passwd"));
    try std.testing.expectError(error.BadRequest, routeToFile(gpa, "/%2e%2e/secret"));
    try std.testing.expectError(error.BadRequest, routeToFile(gpa, "/foo%00bar"));
}
