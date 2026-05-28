const std = @import("std");
const Diagnostics = @import("diagnostics.zig").Diagnostics;
const model = @import("model.zig");
const paths = @import("paths.zig");
const slug = @import("slug.zig");

pub fn resolve(allocator: std.mem.Allocator, notes: []model.Note, assets: []model.Asset, diagnostics: *Diagnostics) !void {
    var slug_counts = std.StringHashMap(usize).init(allocator);
    var note_keys = std.StringHashMap(usize).init(allocator);
    var asset_keys = std.StringHashMap(usize).init(allocator);

    for (assets, 0..) |asset, idx| {
        try putFirst(&asset_keys, asset.path, idx);
        try putFirst(&asset_keys, paths.basename(asset.path), idx);
    }

    for (notes, 0..) |*note, idx| {
        try putFirstNormalized(allocator, &note_keys, note.title, idx);
        try putFirstNormalized(allocator, &note_keys, note.stem, idx);
        const path_no_ext = note.path[0 .. note.path.len - std.fs.path.extension(note.path).len];
        try putFirstNormalized(allocator, &note_keys, path_no_ext, idx);

        if (!note.published) continue;
        const safe_slug_base = try routeSafeSlugBase(allocator, note.slug_base);
        if (!std.mem.eql(u8, safe_slug_base, note.slug_base)) {
            try diagnostics.warnFmt("reserved-slug", note.path, null, "Slug '{s}' adjusted to '{s}' to avoid a built-in route", .{ note.slug_base, safe_slug_base });
        }

        const get = try slug_counts.getOrPut(safe_slug_base);
        if (!get.found_existing) {
            get.value_ptr.* = 1;
            note.slug = safe_slug_base;
        } else {
            get.value_ptr.* += 1;
            note.slug = try std.fmt.allocPrint(allocator, "{s}-{d}", .{ safe_slug_base, get.value_ptr.* });
            try diagnostics.warnFmt("duplicate-slug", note.path, null, "Duplicate slug '{s}' adjusted to '{s}'", .{ safe_slug_base, note.slug });
        }
    }

    for (notes, 0..) |*note, source_idx| {
        if (!note.published) continue;

        for (note.links.items) |*link| {
            if (link.target.len == 0) continue;
            if (link.embed and looksLikeAsset(link.target)) {
                link.resolved_asset = try resolveAsset(allocator, note.path, link.target, &asset_keys);
                if (link.resolved_asset) |ai| { assets[ai].referenced = true; } else {
                    try diagnostics.warnFmt("missing-asset", note.path, link.line, "Embedded asset not found: {s}", .{link.target});
                }
                continue;
            }

            const key = try slug.normalizeKey(allocator, link.target);
            if (note_keys.get(key)) |target_idx| {
                if (notes[target_idx].published) {
                    link.resolved_note = target_idx;
                    try notes[target_idx].backlinks.append(allocator, source_idx);
                } else {
                    try diagnostics.warnFmt("unpublished-reference", note.path, link.line, "References unpublished note '{s}' ({s})", .{ link.target, notes[target_idx].unpublished_reason orelse "unpublished" });
                }
            } else if (link.embed) {
                link.resolved_asset = try resolveAsset(allocator, note.path, link.target, &asset_keys);
                if (link.resolved_asset) |ai| { assets[ai].referenced = true; } else {
                    try diagnostics.warnFmt("missing-asset", note.path, link.line, "Embedded asset not found: {s}", .{link.target});
                }
            } else {
                try diagnostics.warnFmt("broken-wikilink", note.path, link.line, "Could not resolve wikilink target '{s}'", .{link.target});
            }
        }

        for (note.asset_refs.items) |*asset_ref| {
            asset_ref.resolved_asset = try resolveAsset(allocator, note.path, asset_ref.raw, &asset_keys);
            if (asset_ref.resolved_asset) |ai| { assets[ai].referenced = true; } else {
                try diagnostics.warnFmt("missing-asset", note.path, asset_ref.line, "Asset not found: {s}", .{asset_ref.raw});
            }
        }
    }

    for (assets) |asset| {
        if (!asset.referenced) try diagnostics.warnFmt("orphaned-asset", asset.path, null, "Not referenced by any published note: {s}", .{asset.path});
    }
}

fn putFirst(map: *std.StringHashMap(usize), key: []const u8, value: usize) !void {
    const get = try map.getOrPut(key);
    if (!get.found_existing) get.value_ptr.* = value;
}

fn putFirstNormalized(allocator: std.mem.Allocator, map: *std.StringHashMap(usize), key: []const u8, value: usize) !void {
    const normalized = try slug.normalizeKey(allocator, key);
    const get = try map.getOrPut(normalized);
    if (!get.found_existing) get.value_ptr.* = value;
}

fn resolveAsset(allocator: std.mem.Allocator, note_path: []const u8, raw_target: []const u8, asset_keys: *std.StringHashMap(usize)) !?usize {
    if (isExternal(raw_target)) return null;
    const clean = std.mem.trim(u8, raw_target, " \t");
    const note_dir = paths.dirname(note_path);
    const joined = try paths.joinRelative(allocator, note_dir, clean);
    if (asset_keys.get(joined)) |idx| return idx;
    if (asset_keys.get(clean)) |idx| return idx;
    if (asset_keys.get(paths.basename(clean))) |idx| return idx;
    return null;
}

fn looksLikeAsset(target: []const u8) bool {
    return std.fs.path.extension(target).len > 0;
}

fn isExternal(value: []const u8) bool {
    return std.mem.startsWith(u8, value, "http://") or std.mem.startsWith(u8, value, "https://") or std.mem.startsWith(u8, value, "data:") or std.mem.startsWith(u8, value, "#");
}

fn routeSafeSlugBase(allocator: std.mem.Allocator, slug_base: []const u8) ![]const u8 {
    const slash = std.mem.indexOfScalar(u8, slug_base, '/');
    const first_segment = if (slash) |idx| slug_base[0..idx] else slug_base;
    if (!isReservedRoute(first_segment)) return slug_base;
    if (slash) |idx| return std.fmt.allocPrint(allocator, "{s}-note{s}", .{ first_segment, slug_base[idx..] });
    return std.fmt.allocPrint(allocator, "{s}-note", .{slug_base});
}

fn isReservedRoute(segment: []const u8) bool {
    return std.mem.eql(u8, segment, "folders") or
        std.mem.eql(u8, segment, "tags") or
        std.mem.eql(u8, segment, "search") or
        std.mem.eql(u8, segment, "graph");
}

test "reserved built-in route slugs are adjusted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var diagnostics = Diagnostics.init(allocator);

    var notes = [_]model.Note{
        .{
            .path = "Search.md",
            .stem = "Search",
            .folder = "",
            .source = "",
            .body = "",
            .body_start_line = 1,
            .title = "Search",
            .description = null,
            .slug_base = "search",
        },
    };
    var assets = [_]model.Asset{};
    try resolve(allocator, &notes, &assets, &diagnostics);

    try std.testing.expectEqualStrings("search-note", notes[0].slug);
    try std.testing.expectEqual(@as(usize, 1), diagnostics.warningCount());
}
