//! Build-time image probing and parallel PNG/JPEG resizing.
const std = @import("std");
const fsutil = @import("fsutil.zig");
const image = @import("image/image.zig");
const incremental = @import("incremental.zig");
const pool_mod = @import("pool.zig");

/// Bump when resizing or encoding changes to invalidate cached variants.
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
    url: []const u8,
    /// 0 keeps the source width.
    width: u32,
    quality: u8,
    format: image.OutputFormat,
    hash: u64,
    status: Status = .pending,
    failure: ?anyerror = null,
};

const Source = struct {
    root: []const u8,
    rel: []const u8,
    dest_path: []const u8,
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
    sources: std.StringHashMapUnmanaged(Source) = .empty,
    jobs: std.StringArrayHashMapUnmanaged(Job) = .empty,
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

    /// Register a published image before worker threads start.
    pub fn addSource(self: *Pipeline, url: []const u8, root: []const u8, rel: []const u8, dest_path: []const u8, hash: u64) !void {
        if (!isImagePath(rel)) return;
        try self.sources.put(self.arena.allocator(), url, .{ .root = root, .rel = rel, .dest_path = dest_path, .hash = hash });
    }

    fn stripSuffix(path: []const u8) []const u8 {
        const cut = std.mem.indexOfAny(u8, path, "?#") orelse path.len;
        return path[0..cut];
    }

    fn findSource(self: *Pipeline, raw_path: []const u8) ?struct { url: []const u8, source: *Source } {
        const path = stripSuffix(raw_path);
        if (self.sources.getEntry(path)) |entry| return .{ .url = entry.key_ptr.*, .source = entry.value_ptr };
        const trimmed = std.mem.trimStart(u8, path, "/");
        var buf: [1024]u8 = undefined;
        if (std.fmt.bufPrint(&buf, "{s}/{s}", .{ self.base_path, trimmed })) |prefixed| {
            if (self.sources.getEntry(prefixed)) |entry| return .{ .url = entry.key_ptr.*, .source = entry.value_ptr };
        } else |_| {
            const prefixed = std.fmt.allocPrint(std.heap.smp_allocator, "{s}/{s}", .{ self.base_path, trimmed }) catch return null;
            defer std.heap.smp_allocator.free(prefixed);
            if (self.sources.getEntry(prefixed)) |entry| return .{ .url = entry.key_ptr.*, .source = entry.value_ptr };
        }
        return null;
    }

    fn probeUnlocked(self: *Pipeline, key: []const u8) ?image.Info {
        self.mutex.lockUncancelable(self.io);
        const src_ptr = self.sources.getPtr(key) orelse {
            self.mutex.unlock(self.io);
            return null;
        };
        if (src_ptr.probed) {
            const cached = src_ptr.info;
            self.mutex.unlock(self.io);
            return cached;
        }
        const root = src_ptr.root;
        const rel = src_ptr.rel;
        self.mutex.unlock(self.io);

        const probed = self.readInfo(root, rel) catch null;

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.sources.getPtr(key)) |s| {
            s.probed = true;
            s.info = probed;
        }
        return probed;
    }

    fn readInfo(self: *Pipeline, root: []const u8, rel: []const u8) !?image.Info {
        var dir = try fsutil.openDirPath(self.io, root, .{});
        defer dir.close(self.io);
        var file = try dir.openFile(self.io, rel, .{});
        defer file.close(self.io);
        const size = (try file.stat(self.io)).size;

        var scratch = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
        defer scratch.deinit();
        var reader = file.reader(self.io, &.{});
        const head_len: usize = @intCast(@min(size, 256 * 1024));
        const head = try reader.interface.readAlloc(scratch.allocator(), head_len);
        if (image.probe(head)) |found| return found;
        if (size <= head_len or size > 64 * 1024 * 1024) return null;
        const whole = try fsutil.readFileAlloc(dir, self.io, rel, scratch.allocator(), 64 * 1024 * 1024);
        return image.probe(whole);
    }

    pub fn info(self: *Pipeline, path: []const u8) ?Variant {
        self.mutex.lockUncancelable(self.io);
        const found = self.findSource(path) orelse {
            self.mutex.unlock(self.io);
            return null;
        };
        const url = found.url;
        self.mutex.unlock(self.io);
        const meta = self.probeUnlocked(url) orelse return null;
        return .{ .url = url, .width = meta.width, .height = meta.height };
    }

    pub fn resized(self: *Pipeline, path: []const u8, max_width: u32) !?Variant {
        return self.variant(path, max_width, .same);
    }

    pub fn variant(self: *Pipeline, path: []const u8, max_width: u32, format: image.OutputFormat) !?Variant {
        return self.variantImpl(path, max_width, format, true);
    }

    /// Like `variant`, but without logging missing paths as template errors.
    pub fn variantQuiet(self: *Pipeline, path: []const u8, max_width: u32, format: image.OutputFormat) !?Variant {
        return self.variantImpl(path, max_width, format, false);
    }

    fn variantImpl(self: *Pipeline, path: []const u8, max_width: u32, format: image.OutputFormat, record_unknown: bool) !?Variant {
        self.mutex.lockUncancelable(self.io);
        const found = self.findSource(path) orelse {
            if (record_unknown and !self.unknown.contains(path)) {
                const a = self.arena.allocator();
                try self.unknown.put(a, try a.dupe(u8, path), {});
            }
            self.mutex.unlock(self.io);
            return null;
        };
        const url = found.url;
        const source_copy = found.source.*;
        self.mutex.unlock(self.io);

        const meta = self.probeUnlocked(url) orelse return .{ .url = url, .width = 0, .height = 0 };
        const original = Variant{ .url = url, .width = meta.width, .height = meta.height };
        if (meta.format != .png and meta.format != .jpeg) return original;
        const shrink = max_width != 0 and meta.width > max_width;
        if (!shrink and format == .same) return original;
        image.checkDims(meta.width, meta.height) catch return original;
        const width = if (shrink) max_width else meta.width;
        if (format == .webp and (width > image.webp.max_side or meta.height > image.webp.max_side)) return original;

        const ext = std.fs.path.extension(source_copy.dest_path);
        const stem = source_copy.dest_path[0 .. source_copy.dest_path.len - ext.len];
        const out_ext = if (format == .webp) ".webp" else ext;
        var dest_buf: [1024]u8 = undefined;
        const dest_probe = (if (shrink)
            std.fmt.bufPrint(&dest_buf, "{s}.{d}w{s}", .{ stem, width, out_ext })
        else
            std.fmt.bufPrint(&dest_buf, "{s}{s}", .{ stem, out_ext })) catch null;

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const a = self.arena.allocator();
        const dest_key = dest_probe orelse if (shrink)
            try std.fmt.allocPrint(a, "{s}.{d}w{s}", .{ stem, width, out_ext })
        else
            try std.fmt.allocPrint(a, "{s}{s}", .{ stem, out_ext });
        const gop = try self.jobs.getOrPut(a, dest_key);
        if (!gop.found_existing) {
            const owned_dest = if (dest_probe != null) try a.dupe(u8, dest_key) else dest_key;
            gop.key_ptr.* = owned_dest;
            var hasher = std.hash.Wyhash.init(pipeline_version);
            hasher.update(std.mem.asBytes(&source_copy.hash));
            hasher.update(std.mem.asBytes(&width));
            hasher.update(&.{ self.quality, @intFromEnum(format) });
            gop.value_ptr.* = .{
                .root = source_copy.root,
                .rel = source_copy.rel,
                .dest_path = owned_dest,
                .url = try std.fmt.allocPrint(a, "{s}/{s}", .{ self.base_path, owned_dest }),
                .width = if (shrink) width else 0,
                .quality = self.quality,
                .format = format,
                .hash = hasher.final(),
            };
        }
        const height: u32 = if (shrink) @intCast(@max(1, (@as(u64, meta.height) * width + meta.width / 2) / meta.width)) else meta.height;
        return .{ .url = gop.value_ptr.url, .width = width, .height = height };
    }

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
        if (job.status != .pending) return;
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
        var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var dir = try fsutil.openDirPath(self.io, job.root, .{});
        defer dir.close(self.io);
        const bytes = try fsutil.readFileAlloc(dir, self.io, job.rel, a, 256 * 1024 * 1024);

        const converted = image.convert(a, bytes, job.width, job.quality, job.format) catch |err| switch (err) {
            error.OutOfMemory => return err,
            // Publish the original on unsupported/corrupt images so links keep working.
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
