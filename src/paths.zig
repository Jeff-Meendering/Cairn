const std = @import("std");

pub fn toUrlPath(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    const out = try allocator.dupe(u8, path);
    for (out) |*ch| {
        if (ch.* == '\\') ch.* = '/';
    }
    return out;
}

pub fn dirname(path: []const u8) []const u8 {
    return std.fs.path.dirname(std.mem.trimEnd(u8, path, "/")) orelse "";
}

pub fn basename(path: []const u8) []const u8 {
    return std.fs.path.basename(path);
}

pub fn hasAnyHiddenSegment(path: []const u8) bool {
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |segment| {
        if (segment.len > 0 and segment[0] == '.') return true;
    }
    return false;
}

pub fn normalizeRelative(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(allocator);
    const slashy = try toUrlPath(allocator, path);
    defer allocator.free(slashy);
    var it = std.mem.splitScalar(u8, slashy, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (parts.items.len > 0) _ = parts.pop();
            continue;
        }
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

test "normalize relative paths" {
    const gpa = std.testing.allocator;
    const value = try normalizeRelative(gpa, "notes/../assets/./image.png");
    defer gpa.free(value);
    try std.testing.expectEqualStrings("assets/image.png", value);

    const win = try normalizeRelative(gpa, "blog\\2026\\..\\hello\\image.png");
    defer gpa.free(win);
    try std.testing.expectEqualStrings("blog/hello/image.png", win);
}
