const std = @import("std");
const Config = @import("config.zig").Config;
const Diagnostics = @import("diagnostics.zig").Diagnostics;
const fsutil = @import("fsutil.zig");
const paths = @import("paths.zig");
const site = @import("site.zig");

pub fn run(allocator: std.mem.Allocator, io: std.Io, vault_path: []const u8, out_dir: []const u8, config: Config, port: u16, diagnostics: *Diagnostics) !void {
    var state = DevState{
        .io = io,
        .vault_path = vault_path,
        .out_dir = out_dir,
        .config = config,
    };

    const summary = try site.buildSite(allocator, io, .{ .vault_path = vault_path, .out_dir = out_dir, .config = config }, diagnostics);
    diagnostics.print();
    std.debug.print("Built {d} pages from {d} published notes into {s}\n", .{ summary.pages_written, summary.notes_published, out_dir });
    if (summary.incremental_skipped > 0) {
        std.debug.print("  ({d} unchanged, skipped)\n", .{summary.incremental_skipped});
    }
    state.source_stamp = computeSourceStamp(std.heap.page_allocator, io, vault_path, out_dir, config) catch 0;
    state.build_id = 1;

    var out = try fsutil.openDirPath(io, out_dir, .{ .iterate = true });
    defer out.close(io);

    var address: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(port) };
    var server = try address.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);

    std.debug.print("Serving at http://127.0.0.1:{d}/\n", .{port});
    while (true) {
        const stream = try server.accept(io);
        handleConnection(&state, out, stream) catch |err| {
            std.debug.print("warning: {s}\n", .{@errorName(err)});
        };
    }
}

const DevState = struct {
    io: std.Io,
    vault_path: []const u8,
    out_dir: []const u8,
    config: Config,
    source_stamp: u64 = 0,
    build_id: u64 = 0,

    fn rebuildIfChanged(self: *DevState) !void {
        const stamp = try computeSourceStamp(std.heap.page_allocator, self.io, self.vault_path, self.out_dir, self.config);
        if (stamp == self.source_stamp) return;

        var build_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer build_arena.deinit();
        const allocator = build_arena.allocator();
        var diagnostics = Diagnostics.init(allocator);
        const summary = try site.buildSite(allocator, self.io, .{
            .vault_path = self.vault_path,
            .out_dir = self.out_dir,
            .config = self.config,
        }, &diagnostics);
        diagnostics.print();
        self.source_stamp = stamp;
        self.build_id +%= 1;
        std.debug.print("Rebuilt {d} pages from {d} published notes\n", .{ summary.pages_written, summary.notes_published });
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
        try state.rebuildIfChanged();
        const body = try std.fmt.allocPrint(allocator, "{d}\n", .{state.build_id});
        try writeResponse(io, stream, "200 OK", "text/plain; charset=utf-8", body, request.method == .get);
        return;
    }

    try state.rebuildIfChanged();

    const file_path = routeToFile(allocator, request.target) catch |err| switch (err) {
        error.BadRequest => {
            try writeResponse(io, stream, "400 Bad Request", "text/plain; charset=utf-8", "Bad Request", request.method == .get);
            return;
        },
        else => |e| return e,
    };

    const bytes = fsutil.readFileAlloc(out_dir, io, file_path, allocator, 64 * 1024 * 1024) catch |err| switch (err) {
        error.FileNotFound => {
            const body = fsutil.readFileAlloc(out_dir, io, "404.html", allocator, 64 * 1024 * 1024) catch "Not Found";
            try writeResponse(io, stream, "404 Not Found", "text/html; charset=utf-8", body, request.method == .get);
            return;
        },
        else => |e| return e,
    };

    // Inject live reload script for HTML pages in dev mode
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
        \\}setInterval(check,1000);check();})();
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

fn routeToFile(allocator: std.mem.Allocator, target: []const u8) ![]const u8 {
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
        if (std.mem.eql(u8, segment, "..")) return true;
        if (std.mem.eql(u8, segment, ".")) return true;
        // Block null bytes and other control characters
        for (segment) |ch| {
            if (ch < 0x20) return true;
        }
    }
    return false;
}

fn percentDecodePath(allocator: std.mem.Allocator, input: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, input.len);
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
            // Block null bytes and path separators encoded as %2F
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
    if (std.mem.eql(u8, ext, ".ttf")) return "font/ttf";
    if (std.mem.eql(u8, ext, ".otf")) return "font/otf";
    if (std.mem.eql(u8, ext, ".pdf")) return "application/pdf";
    if (std.mem.eql(u8, ext, ".txt")) return "text/plain; charset=utf-8";
    if (std.mem.eql(u8, ext, ".md")) return "text/plain; charset=utf-8";
    if (std.mem.eql(u8, ext, ".mp4")) return "video/mp4";
    if (std.mem.eql(u8, ext, ".webm")) return "video/webm";
    if (std.mem.eql(u8, ext, ".mp3")) return "audio/mpeg";
    if (std.mem.eql(u8, ext, ".ogg")) return "audio/ogg";
    if (std.mem.eql(u8, ext, ".wav")) return "audio/wav";
    if (std.mem.eql(u8, ext, ".zip")) return "application/zip";
    if (std.mem.eql(u8, ext, ".wasm")) return "application/wasm";
    return "application/octet-stream";
}

fn computeSourceStamp(allocator: std.mem.Allocator, io: std.Io, vault_path: []const u8, out_dir: []const u8, config: Config) !u64 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    var vault_dir = try fsutil.openDirPath(io, vault_path, .{ .iterate = true });
    defer vault_dir.close(io);

    const output_rel = try outputPathRelativeToVault(scratch, vault_path, out_dir);
    var hasher = std.hash.Wyhash.init(0);
    var walker = try vault_dir.walk(scratch);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory) continue;
        const rel_path = try paths.toUrlPath(scratch, entry.path);
        if (shouldIgnoreForDevStamp(rel_path, config, output_rel)) continue;
        const stat = try vault_dir.statFile(io, rel_path, .{});
        hashString(&hasher, rel_path);
        hashU64(&hasher, stat.size);
        hashU64(&hasher, @intCast(stat.mtime.nanoseconds));
    }
    return hasher.final();
}

fn outputPathRelativeToVault(allocator: std.mem.Allocator, vault_path: []const u8, out_dir: []const u8) !?[]const u8 {
    const vault_abs = try std.fs.path.resolve(allocator, &.{vault_path});
    const out_abs = try std.fs.path.resolve(allocator, &.{out_dir});
    if (!isWithinPath(out_abs, vault_abs)) return null;
    const rel = std.mem.trimStart(u8, out_abs[vault_abs.len..], "/\\");
    if (rel.len == 0) return null;
    const normalized = try paths.normalizeRelative(allocator, rel);
    return normalized;
}

fn shouldIgnoreForDevStamp(path: []const u8, config: Config, output_rel: ?[]const u8) bool {
    if (paths.hasAnyHiddenSegment(path)) return true;
    if (output_rel) |out| {
        if (paths.startsWithPath(path, out)) return true;
    }
    for (config.excluded_folders.items) |folder| {
        if (paths.startsWithPath(path, folder)) return true;
    }
    if (config.included_folders.items.len == 0) return false;
    for (config.included_folders.items) |folder| {
        if (paths.startsWithPath(path, folder)) return false;
    }
    return true;
}

fn isWithinPath(path: []const u8, parent: []const u8) bool {
    if (std.mem.eql(u8, path, parent)) return true;
    if (!std.mem.startsWith(u8, path, parent)) return false;
    if (path.len <= parent.len) return false;
    return path[parent.len] == std.fs.path.sep;
}

fn hashString(hasher: *std.hash.Wyhash, text: []const u8) void {
    hasher.update(text);
    hasher.update(&[_]u8{0});
}

fn hashU64(hasher: *std.hash.Wyhash, value: u64) void {
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &buf, value, .little);
    hasher.update(&buf);
}

test "route to file" {
    const gpa = std.testing.allocator;
    const r1 = try routeToFile(gpa, "/");
    defer gpa.free(r1);
    try std.testing.expectEqualStrings("index.html", r1);

    const r2 = try routeToFile(gpa, "/notes/hello/");
    defer gpa.free(r2);
    try std.testing.expectEqualStrings("notes/hello/index.html", r2);
}

test "reject path traversal" {
    const gpa = std.testing.allocator;
    const result = routeToFile(gpa, "/../etc/passwd");
    try std.testing.expectError(error.BadRequest, result);
}
