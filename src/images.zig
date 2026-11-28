//! Build-time image handling: intrinsic dimensions for `<img>` tags and
//! resized copies of PNG/JPEG files.
//!
//! Workers only *register* what they need (reading a file header at most);
//! the pixel work runs afterwards as its own parallel stage and is skipped
//! entirely when the output from a previous build is still current.
const std = @import("std");
const fsutil = @import("fsutil.zig");
const image = @import("image/image.zig");
const incremental = @import("incremental.zig");
const pool_mod = @import("pool.zig");

/// Bump when resizing or encoding changes, so cached variants are regenerated.
const pipeline_version = 2;

pub const Variant = struct {
    url: []const u8,
    width: u32,
    height: u32,
};

pub const Status = enum { pending, written, unchanged, copied_original, failed };

pub const Job = struct {
    root: []const u8,
    rel: []const u8,
    dest_path: []const u8,
    /// 0 keeps the source width.
    width: u32,
    quality: u8,
    format: image.OutputFormat,
    hash: u64,
    status: Status = .pending,
    failure: ?anyerror = null,
};

const Source = struct {
    /// Directory the file lives in (static dir or content dir) and its path inside it.
    root: []const u8,
    rel: []const u8,
    /// Where the original is published, relative to the output root.
    dest_path: []const u8,
    /// Size + mtime fingerprint of the source file.
    hash: u64,
    probed: bool = false,
    info: ?image.Info = null,
};

pub const Pipeline = struct {
    io: std.Io,
    arena: std.heap.ArenaAllocator,
    base_path: []const u8,
    quality: u8,
    mutex: std.Io.Mutex = .init,
    /// Published URL -> source file, for every image the site ships.
    sources: std.StringHashMapUnmanaged(Source) = .empty,
    /// Output path -> resize job.
    jobs: std.StringArrayHashMapUnmanaged(Job) = .empty,
    /// Paths templates asked for that are not images of this site.
    unknown: std.StringArrayHashMapUnmanaged(void) = .empty,

    pub fn init(io: std.Io, base_path: []const u8, quality: u8) Pipeline {
        return .{
            .io = io,
            .arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator),
            .base_path = base_path,
            .quality = std.math.clamp(quality, 1, 100),
        };
    }

    pub fn deinit(self: *Pipeline) void {
        self.arena.deinit();
    }

    pub fn isImagePath(path: []const u8) bool {
        const ext = std.fs.path.extension(path);
        inline for (.{ ".png", ".jpg", ".jpeg", ".gif", ".webp", ".svg" }) |known| {
            if (std.ascii.eqlIgnoreCase(ext, known)) return true;
        }
        return false;
    }

    /// Register a published image. Not thread-safe: call before any worker starts.
    pub fn addSource(self: *Pipeline, url: []const u8, root: []const u8, rel: []const u8, dest_path: []const u8, hash: u64) !void {
        if (!isImagePath(rel)) return;
        try self.sources.put(self.arena.allocator(), url, .{ .root = root, .rel = rel, .dest_path = dest_path, .hash = hash });
    }

    /// Accepts a published URL ("/img/a.jpg", a resource's `url`) or a path
    /// relative to static/ ("img/a.jpg").
    fn findSource(self: *Pipeline, path: []const u8) ?struct { url: []const u8, source: *Source } {
        if (self.sources.getEntry(path)) |entry| return .{ .url = entry.key_ptr.*, .source = entry.value_ptr };
        var buf: [1024]u8 = undefined;
        const prefixed = std.fmt.bufPrint(&buf, "{s}/{s}", .{ self.base_path, std.mem.trimStart(u8, path, "/") }) catch return null;
        if (self.sources.getEntry(prefixed)) |entry| return .{ .url = entry.key_ptr.*, .source = entry.value_ptr };
        return null;
    }

    fn probe(self: *Pipeline, source: *Source) ?image.Info {
        if (source.probed) return source.info;
        source.probed = true;
        source.info = self.readInfo(source) catch null;
        return source.info;
    }

    fn readInfo(self: *Pipeline, source: *const Source) !?image.Info {
        var dir = try fsutil.openDirPath(self.io, source.root, .{});
        defer dir.close(self.io);
        var file = try dir.openFile(self.io, source.rel, .{});
        defer file.close(self.io);
        const size = (try file.stat(self.io)).size;

        // Dimensions sit near the start; only unusually large metadata needs a second, bigger read.
        var scratch = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
        defer scratch.deinit();
        var reader = file.reader(self.io, &.{});
        const head_len: usize = @intCast(@min(size, 256 * 1024));
        const head = try reader.interface.readAlloc(scratch.allocator(), head_len);
        if (image.probe(head)) |found| return found;
        if (size <= head_len or size > 64 * 1024 * 1024) return null;
        const whole = try fsutil.readFileAlloc(dir, self.io, source.rel, scratch.allocator(), 64 * 1024 * 1024);
        return image.probe(whole);
    }

    /// Dimensions of a published image, or null when unknown. Thread-safe.
    /// SVG is reported too; callers decide whether fixed dimensions make sense.
    pub fn info(self: *Pipeline, path: []const u8) ?Variant {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const found = self.findSource(path) orelse return null;
        const meta = self.probe(found.source) orelse return null;
        return .{ .url = found.url, .width = meta.width, .height = meta.height };
    }

    /// A copy of the image no wider than `max_width`. Returns the original when
    /// it is already narrow enough or cannot be resized (GIF, WebP, SVG), and
    /// null when `path` is not an image of this site. Thread-safe.
    pub fn resized(self: *Pipeline, path: []const u8, max_width: u32) !?Variant {
        return self.variant(path, max_width, .same);
    }

    /// Like `resized`, optionally re-encoding as WebP (`max_width` 0 keeps the size).
    pub fn variant(self: *Pipeline, path: []const u8, max_width: u32, format: image.OutputFormat) !?Variant {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const found = self.findSource(path) orelse {
            const a = self.arena.allocator();
            try self.unknown.put(a, try a.dupe(u8, path), {});
            return null;
        };
        const meta = self.probe(found.source) orelse return .{ .url = found.url, .width = 0, .height = 0 };
        const original = Variant{ .url = found.url, .width = meta.width, .height = meta.height };
        if (meta.format != .png and meta.format != .jpeg) return original;
        const shrink = max_width != 0 and meta.width > max_width;
        if (!shrink and format == .same) return original;
        image.checkDims(meta.width, meta.height) catch return original;
        const width = if (shrink) max_width else meta.width;
        if (format == .webp and (width > image.webp.max_side or meta.height > image.webp.max_side)) return original;

        const a = self.arena.allocator();
        const source = found.source;
        const ext = std.fs.path.extension(source.dest_path);
        const stem = source.dest_path[0 .. source.dest_path.len - ext.len];
        const out_ext = if (format == .webp) ".webp" else ext;
        const dest = if (shrink)
            try std.fmt.allocPrint(a, "{s}.{d}w{s}", .{ stem, width, out_ext })
        else
            try std.fmt.allocPrint(a, "{s}{s}", .{ stem, out_ext });
        const gop = try self.jobs.getOrPut(a, dest);
        if (!gop.found_existing) {
            var hasher = std.hash.Wyhash.init(pipeline_version);
            hasher.update(std.mem.asBytes(&source.hash));
            hasher.update(std.mem.asBytes(&width));
            hasher.update(&.{ self.quality, @intFromEnum(format) });
            gop.value_ptr.* = .{
                .root = source.root,
                .rel = source.rel,
                .dest_path = dest,
                .width = if (shrink) width else 0,
                .quality = self.quality,
                .format = format,
                .hash = hasher.final(),
            };
        }
        // Same rounding as `image.convert`.
        const height: u32 = if (shrink) @intCast(@max(1, (@as(u64, meta.height) * width + meta.width / 2) / meta.width)) else meta.height;
        return .{ .url = try std.fmt.allocPrint(a, "{s}/{s}", .{ self.base_path, dest }), .width = width, .height = height };
    }

    /// Produce every registered variant. Decoding a large photo needs tens of
    /// megabytes, so fewer workers run at once than for text rendering.
    pub fn run(self: *Pipeline, workers: *pool_mod.Pool, out_dir: std.Io.Dir, manifest: *const incremental.Manifest, force: bool) void {
        const ctx = RunCtx{ .io = self.io, .out_dir = out_dir, .manifest = manifest, .jobs = self.jobs.values(), .force = force };
        workers.runLimited(self.io, ctx.jobs.len, 8, &ctx, RunCtx.task);
    }
};

const RunCtx = struct {
    io: std.Io,
    out_dir: std.Io.Dir,
    manifest: *const incremental.Manifest,
    jobs: []Job,
    force: bool,

    fn task(self: *const RunCtx, index: usize, _: *pool_mod.Worker) void {
        const job = &self.jobs[index];
        if (!self.force and self.manifest.isCurrent(self.io, self.out_dir, job.dest_path, job.hash)) {
            job.status = .unchanged;
            return;
        }
        self.produce(job) catch |err| {
            job.status = .failed;
            job.failure = err;
        };
    }

    fn produce(self: *const RunCtx, job: *Job) !void {
        // A private arena per image: the memory goes back as soon as the file is written.
        var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var dir = try fsutil.openDirPath(self.io, job.root, .{});
        defer dir.close(self.io);
        const bytes = try fsutil.readFileAlloc(dir, self.io, job.rel, a, 256 * 1024 * 1024);

        const converted = image.convert(a, bytes, job.width, job.quality, job.format) catch |err| switch (err) {
            error.OutOfMemory => return err,
            // A valid image this decoder does not handle (CMYK, ...), or a damaged
            // file: publish the original under the variant's name so links keep working.
            error.InvalidImage, error.Unsupported, error.ImageTooLarge => null,
        };
        if (converted) |out| {
            try fsutil.writeFileCreatingParents(self.out_dir, self.io, job.dest_path, out.bytes);
            job.status = .written;
        } else {
            try fsutil.writeFileCreatingParents(self.out_dir, self.io, job.dest_path, bytes);
            job.status = .copied_original;
        }
    }
};

test "pipeline registers variants and reports dimensions" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [128]u8 = undefined;
    const root = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}", .{&tmp.sub_path});

    // A 64x32 RGB PNG produced by the encoder itself.
    const gpa = std.testing.allocator;
    const pixels = try gpa.alloc(u8, 64 * 32 * 3);
    defer gpa.free(pixels);
    for (pixels, 0..) |*p, i| p.* = @truncate(i * 7);
    const png = try image.encodePng(gpa, .{ .width = 64, .height = 32, .channels = 3, .pixels = pixels });
    defer gpa.free(png);
    try tmp.dir.writeFile(io, .{ .sub_path = "wide.png", .data = png });
    try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "x" });

    var pipeline = Pipeline.init(io, "/base", 80);
    defer pipeline.deinit();
    try pipeline.addSource("/base/img/wide.png", root, "wide.png", "img/wide.png", 1);
    try pipeline.addSource("/base/notes.txt", root, "notes.txt", "notes.txt", 2);

    // Lookup by URL and by static-relative path.
    const by_url = pipeline.info("/base/img/wide.png").?;
    try std.testing.expectEqual(@as(u32, 64), by_url.width);
    try std.testing.expectEqual(@as(u32, 32), pipeline.info("img/wide.png").?.height);
    try std.testing.expect(pipeline.info("notes.txt") == null);

    // Narrow enough: the original. Too wide: a registered variant with the right size.
    try std.testing.expectEqualStrings("/base/img/wide.png", (try pipeline.resized("img/wide.png", 100)).?.url);
    const small = (try pipeline.resized("img/wide.png", 16)).?;
    try std.testing.expectEqualStrings("/base/img/wide.16w.png", small.url);
    try std.testing.expectEqual(@as(u32, 8), small.height);
    _ = try pipeline.resized("img/wide.png", 16); // asking twice registers once
    try std.testing.expectEqual(@as(usize, 1), pipeline.jobs.count());
    try std.testing.expect((try pipeline.resized("missing.png", 16)) == null);
    try std.testing.expectEqual(@as(usize, 1), pipeline.unknown.count());

    // WebP: converted even when no resize is needed.
    const webp_same = (try pipeline.variant("img/wide.png", 0, .webp)).?;
    try std.testing.expectEqualStrings("/base/img/wide.webp", webp_same.url);
    try std.testing.expectEqual(@as(u32, 64), webp_same.width);
    const webp_small = (try pipeline.variant("img/wide.png", 20, .webp)).?;
    try std.testing.expectEqualStrings("/base/img/wide.20w.webp", webp_small.url);
    try std.testing.expectEqual(@as(u32, 10), webp_small.height);
    try std.testing.expectEqual(@as(usize, 3), pipeline.jobs.count());

    // Running the job writes a real, smaller image.
    var workers = try pool_mod.Pool.init(gpa, 2);
    defer workers.deinit();
    const manifest = incremental.Manifest{};
    pipeline.run(&workers, tmp.dir, &manifest, false);
    for (pipeline.jobs.values()) |job| try std.testing.expectEqual(Status.written, job.status);
    const written = try fsutil.readFileAlloc(tmp.dir, io, "img/wide.16w.png", gpa, 1 << 20);
    defer gpa.free(written);
    const meta = image.probe(written).?;
    try std.testing.expectEqual(@as(u32, 16), meta.width);
    try std.testing.expectEqual(@as(u32, 8), meta.height);

    const webp_bytes = try fsutil.readFileAlloc(tmp.dir, io, "img/wide.20w.webp", gpa, 1 << 20);
    defer gpa.free(webp_bytes);
    const webp_meta = image.probe(webp_bytes).?;
    try std.testing.expectEqual(image.Format.webp, webp_meta.format);
    try std.testing.expectEqual(@as(u32, 20), webp_meta.width);
}
