const std = @import("std");

pub fn slugify(allocator: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var last_dash = true;
    for (text) |raw| {
        const ch = std.ascii.toLower(raw);
        if (std.ascii.isAlphanumeric(ch)) {
            try out.append(allocator, ch);
            last_dash = false;
        } else if (ch == '-' or ch == '_' or ch == '/' or std.ascii.isWhitespace(ch)) {
            if (!last_dash and out.items.len > 0) { try out.append(allocator, '-'); last_dash = true; }
        }
    }
    while (out.items.len > 0 and out.items[out.items.len - 1] == '-') out.items.len -= 1;
    if (out.items.len == 0) try out.appendSlice(allocator, "untitled");
    return out.toOwnedSlice(allocator);
}

pub fn normalizeKey(allocator: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var pending_space = false;
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    for (trimmed) |raw| {
        const ch = std.ascii.toLower(raw);
        if (std.ascii.isWhitespace(ch) or ch == '-' or ch == '_') {
            pending_space = out.items.len > 0;
        } else {
            if (pending_space) { try out.append(allocator, ' '); pending_space = false; }
            try out.append(allocator, ch);
        }
    }
    return out.toOwnedSlice(allocator);
}

pub fn pathSlug(allocator: std.mem.Allocator, rel_path: []const u8) ![]const u8 {
    const no_ext = rel_path[0 .. rel_path.len - std.fs.path.extension(rel_path).len];
    var segments: std.ArrayList([]const u8) = .empty;
    defer segments.deinit(allocator);
    var it = std.mem.splitScalar(u8, no_ext, '/');
    while (it.next()) |segment| { if (segment.len == 0) continue; try segments.append(allocator, segment); }
    if (segments.items.len > 0) {
        const last = segments.items[segments.items.len - 1];
        if (std.ascii.eqlIgnoreCase(last, "index") or std.ascii.eqlIgnoreCase(last, "readme")) _ = segments.pop();
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (segments.items, 0..) |segment, i| {
        const s = try slugify(allocator, segment);
        defer allocator.free(s);
        if (i > 0) try out.append(allocator, '/');
        try out.appendSlice(allocator, s);
    }
    if (out.items.len == 0) try out.appendSlice(allocator, "home");
    return out.toOwnedSlice(allocator);
}

test "slugify" {
    const gpa = std.testing.allocator;
    const got = try slugify(gpa, "My First Note!");
    defer gpa.free(got);
    try std.testing.expectEqualStrings("my-first-note", got);

    const nested_tag = try slugify(gpa, "Zig/Build");
    defer gpa.free(nested_tag);
    try std.testing.expectEqualStrings("zig-build", nested_tag);
}

test "path slugs" {
    const gpa = std.testing.allocator;
    const got = try pathSlug(gpa, "docs/Getting Started.md");
    defer gpa.free(got);
    try std.testing.expectEqualStrings("docs/getting-started", got);
}
