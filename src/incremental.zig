//! Output manifest: remembers what every generated file was built from so the
//! next build can skip unchanged writes and delete files that are no longer
//! produced.
//!
//! Entries are keyed by *output path*. A file is rewritten only when the hash of
//! what would be written differs from the recorded one, which makes skipping
//! correct by construction: no dependency tracking can go stale.
const std = @import("std");
const sorting = @import("sorting.zig");
const fsutil = @import("fsutil.zig");

pub const manifest_file = ".cairn-manifest";
const format_header = "#cairn-manifest v3";

pub const Manifest = struct {
    /// output path -> hash of the bytes (or source fingerprint) written there
    entries: std.StringHashMapUnmanaged(u64) = .empty,
    /// Hash of every build input from the run that produced this manifest.
    input_hash: ?u64 = null,

    pub fn load(allocator: std.mem.Allocator, io: std.Io, out_dir_path: []const u8) Manifest {
        var self = Manifest{};
        var dir = fsutil.openDirPath(io, out_dir_path, .{}) catch return self;
        defer dir.close(io);
        const contents = fsutil.readFileAlloc(dir, io, manifest_file, allocator, 256 * 1024 * 1024) catch return self;

        var lines = std.mem.splitScalar(u8, contents, '\n');
        const header = std.mem.trimEnd(u8, lines.next() orelse return self, "\r");
        // Older formats tracked different things; start clean rather than misread them.
        if (!std.mem.eql(u8, header, format_header)) return self;

        while (lines.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (line.len == 0) continue;
            const tab = std.mem.indexOfScalar(u8, line, '\t') orelse continue;
            const hash = std.fmt.parseInt(u64, line[0..tab], 16) catch continue;
            const path = line[tab + 1 ..];
            if (std.mem.eql(u8, path, "#input")) {
                self.input_hash = hash;
            } else if (fsutil.isSafeRelativePath(path)) {
                self.entries.put(allocator, path, hash) catch continue;
            }
        }
        return self;
    }

    /// True when `output_path` already holds content with this hash.
    /// Safe to call from several threads while nobody mutates the manifest.
    pub fn isCurrent(self: *const Manifest, io: std.Io, out_dir: std.Io.Dir, output_path: []const u8, hash: u64) bool {
        const prev = self.entries.get(output_path) orelse return false;
        return prev == hash and fsutil.pathExists(out_dir, io, output_path);
    }

    pub fn save(self: *const Manifest, allocator: std.mem.Allocator, io: std.Io, out_dir: std.Io.Dir) !void {
        const paths = try allocator.alloc([]const u8, self.entries.count());
        defer allocator.free(paths);
        var it = self.entries.keyIterator();
        var n: usize = 0;
        while (it.next()) |key| : (n += 1) paths[n] = key.*;
        sorting.sort([]const u8, paths, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lessThan);

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);
        try out.ensureTotalCapacity(allocator, 64 + paths.len * 64);
        try out.appendSlice(allocator, format_header ++ "\n");
        if (self.input_hash) |h| try out.print(allocator, "{x:0>16}\t#input\n", .{h});
        for (paths) |path| try out.print(allocator, "{x:0>16}\t{s}\n", .{ self.entries.get(path).?, path });
        try out_dir.writeFile(io, .{ .sub_path = manifest_file, .data = out.items });
    }
};

test "manifest round-trips and ignores unsafe or foreign content" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{&tmp.sub_path});

    var m = Manifest{ .input_hash = 0xabc };
    try m.entries.put(a, "blog/post/index.html", 42);
    try m.entries.put(a, "index.html", 7);
    try m.save(a, io, tmp.dir);

    const loaded = Manifest.load(a, io, dir_path);
    try std.testing.expectEqual(@as(?u64, 0xabc), loaded.input_hash);
    try std.testing.expectEqual(@as(u32, 2), loaded.entries.count());
    try std.testing.expectEqual(@as(u64, 42), loaded.entries.get("blog/post/index.html").?);
    try std.testing.expect(!loaded.isCurrent(io, tmp.dir, "index.html", 7)); // file itself is missing

    // A hand-edited or legacy manifest can never point outside the output directory.
    try tmp.dir.writeFile(io, .{ .sub_path = manifest_file, .data = format_header ++ "\n0000000000000001\t../../etc/passwd\n0000000000000002\tok.html\n" });
    const hostile = Manifest.load(a, io, dir_path);
    try std.testing.expectEqual(@as(u32, 1), hostile.entries.count());

    try tmp.dir.writeFile(io, .{ .sub_path = manifest_file, .data = "deadbeef\tindex.html\tpage:index.md\n" });
    try std.testing.expectEqual(@as(u32, 0), Manifest.load(a, io, dir_path).entries.count());
}
