const std = @import("std");

pub fn toUrlPath(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    const out = try allocator.dupe(u8, path);
    for (out) |*ch| { if (ch.* == '\\') ch.* = '/'; }
    return out;
}

pub fn trimSlashes(path: []const u8) []const u8 {
    return std.mem.trim(u8, path, "/\\");
}

pub fn dirname(path: []const u8) []const u8 {
    return std.fs.path.dirname(std.mem.trimEnd(u8, path, "/")) orelse "";
}

pub fn basename(path: []const u8) []const u8 {
    return std.fs.path.basename(path);
}

pub fn hasAnyHiddenSegment(path: []const u8) bool {
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |segment| { if (segment.len > 0 and segment[0] == '.') return true; }
    return false;
}

pub fn startsWithPath(path: []const u8, prefix: []const u8) bool {
    const clean = trimSlashes(prefix);
    if (clean.len == 0) return true;
    if (std.mem.eql(u8, path, clean)) return true;
    return std.mem.startsWith(u8, path, clean) and path.len > clean.len and path[clean.len] == '/';
}

pub fn normalizeRelative(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(allocator);
    const slashy = try toUrlPath(allocator, path);
    defer allocator.free(slashy);
    var it = std.mem.splitScalar(u8, slashy, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) { if (parts.items.len > 0) _ = parts.pop(); continue; }
        try parts.append(allocator, part);
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (parts.items, 0..) |part, i| {
        if (i > 0) try out.append(allocator, '/');
        try out.appendSlice(allocator, part);
    }
    return out.toOwnedSlice(allocator);
}

pub fn joinRelative(allocator: std.mem.Allocator, base_dir: []const u8, rel_path: []const u8) ![]const u8 {
    if (std.mem.startsWith(u8, rel_path, "http://") or std.mem.startsWith(u8, rel_path, "https://") or std.mem.startsWith(u8, rel_path, "mailto:") or std.mem.startsWith(u8, rel_path, "#"))
        return allocator.dupe(u8, rel_path);
    const clean_rel = std.mem.trimStart(u8, rel_path, "/");
    if (base_dir.len == 0) return normalizeRelative(allocator, clean_rel);
    const joined = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ base_dir, clean_rel });
    defer allocator.free(joined);
    return normalizeRelative(allocator, joined);
}

test "normalize relative paths" {
    const gpa = std.testing.allocator;
    const value = try normalizeRelative(gpa, "notes/../assets/./image.png");
    defer gpa.free(value);
    try std.testing.expectEqualStrings("assets/image.png", value);

    const win = try normalizeRelative(gpa, "blog\\2026\\..\\hello\\image.png");
    defer gpa.free(win);
    try std.testing.expectEqualStrings("blog/hello/image.png", win);
}
