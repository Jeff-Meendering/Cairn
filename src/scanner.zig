const std = @import("std");
const config_mod = @import("config.zig");
const Config = config_mod.Config;
const Diagnostics = @import("diagnostics.zig").Diagnostics;
const fsutil = @import("fsutil.zig");
const model = @import("model.zig");
const parser = @import("parser.zig");
const paths = @import("paths.zig");
const slug = @import("slug.zig");

pub const ScanResult = struct {
    notes: std.ArrayList(model.Note) = .empty,
    assets: std.ArrayList(model.Asset) = .empty,
};

pub fn scan(allocator: std.mem.Allocator, io: std.Io, vault_path: []const u8, config: Config, diagnostics: *Diagnostics) !ScanResult {
    var result = ScanResult{};
    var vault_dir = try fsutil.openDirPath(io, vault_path, .{ .iterate = true });
    defer vault_dir.close(io);
    const use_path_slugs = config.slug_strategy == .path;

    var walker = try vault_dir.walk(allocator);
    defer walker.deinit();

    while (try walker.next(io)) |entry| {
        const rel_path = try paths.toUrlPath(allocator, entry.path);
        if (entry.kind == .directory) continue;
        if (shouldExclude(rel_path, config)) continue;
        if (!shouldInclude(rel_path, config)) continue;
        if (std.mem.eql(u8, rel_path, "cairn.toml")) continue;

        if (std.mem.eql(u8, std.fs.path.extension(rel_path), ".md")) {
            const source = try fsutil.readFileAlloc(vault_dir, io, rel_path, allocator, 32 * 1024 * 1024);
            var note = try parser.parseNote(allocator, rel_path, source, diagnostics);
            if (use_path_slugs) note.slug_base = try slug.pathSlug(allocator, rel_path);
            try result.notes.append(allocator, note);
        } else {
            const stat = try vault_dir.statFile(io, rel_path, .{});
            try result.assets.append(allocator, .{ .path = rel_path, .hash = hashAssetStat(rel_path, stat) });
        }
    }
    return result;
}

fn hashAssetStat(path: []const u8, stat: std.Io.File.Stat) u64 {
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(path);
    var size_buf: [8]u8 = undefined;
    var time_buf: [16]u8 = undefined;
    std.mem.writeInt(u64, &size_buf, stat.size, .little);
    std.mem.writeInt(i128, &time_buf, @intCast(stat.mtime.nanoseconds), .little);
    hasher.update(&size_buf);
    hasher.update(&time_buf);
    return hasher.final();
}

fn shouldInclude(path: []const u8, config: Config) bool {
    if (config.included_folders.items.len == 0) return true;
    for (config.included_folders.items) |folder| { if (paths.startsWithPath(path, folder)) return true; }
    return false;
}

fn shouldExclude(path: []const u8, config: Config) bool {
    if (paths.hasAnyHiddenSegment(path)) return true;
    for (config.excluded_folders.items) |folder| { if (paths.startsWithPath(path, folder)) return true; }
    return false;
}
