const std = @import("std");

/// Turn arbitrary text into a URL-safe slug.
///
/// ASCII letters are lowercased, runs of separators collapse to a single `-`,
/// and other ASCII punctuation is dropped. Non-ASCII UTF-8 sequences are kept
/// verbatim so titles such as "Über uns" or "日本語" produce meaningful,
/// distinct slugs instead of collapsing to nothing.
pub fn slugify(allocator: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, text.len);
    var last_dash = true;
    var i: usize = 0;
    while (i < text.len) {
        const raw = text[i];
        if (raw >= 0x80) {
            // Copy one well-formed UTF-8 sequence; skip stray/invalid bytes.
            const len = std.unicode.utf8ByteSequenceLength(raw) catch {
                i += 1;
                continue;
            };
            if (i + len > text.len or !std.unicode.utf8ValidateSlice(text[i .. i + len])) {
                i += 1;
                continue;
            }
            out.appendSliceAssumeCapacity(text[i .. i + len]);
            last_dash = false;
            i += len;
            continue;
        }
        const ch = std.ascii.toLower(raw);
        if (std.ascii.isAlphanumeric(ch)) {
            out.appendAssumeCapacity(ch);
            last_dash = false;
        } else if (ch == '-' or ch == '_' or ch == '/' or ch == '.' or std.ascii.isWhitespace(ch)) {
            if (!last_dash) {
                out.appendAssumeCapacity('-');
                last_dash = true;
            }
        }
        i += 1;
    }
    while (out.items.len > 0 and out.items[out.items.len - 1] == '-') out.items.len -= 1;
    if (out.items.len == 0) try out.appendSlice(allocator, "untitled");
    return out.toOwnedSlice(allocator);
}

/// Slugify every segment of a `/`-separated relative path ("My Docs/API v2" -> "my-docs/api-v2").
pub fn urlizePath(allocator: std.mem.Allocator, rel_path: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var it = std.mem.splitScalar(u8, rel_path, '/');
    while (it.next()) |segment| {
        if (segment.len == 0) continue;
        const s = try slugify(allocator, segment);
        defer allocator.free(s);
        if (out.items.len > 0) try out.append(allocator, '/');
        try out.appendSlice(allocator, s);
    }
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

    const dotted = try slugify(gpa, "v1.2 release_notes");
    defer gpa.free(dotted);
    try std.testing.expectEqualStrings("v1-2-release-notes", dotted);
}

test "slugify keeps non-ASCII text distinct" {
    const gpa = std.testing.allocator;
    const de = try slugify(gpa, "Über uns");
    defer gpa.free(de);
    try std.testing.expectEqualStrings("Über-uns", de);

    const ja = try slugify(gpa, "日本語 ガイド");
    defer gpa.free(ja);
    try std.testing.expectEqualStrings("日本語-ガイド", ja);

    const bad = try slugify(gpa, "a\xffb");
    defer gpa.free(bad);
    try std.testing.expectEqualStrings("ab", bad);
}

test "urlize path" {
    const gpa = std.testing.allocator;
    const got = try urlizePath(gpa, "My Docs/Getting Started");
    defer gpa.free(got);
    try std.testing.expectEqualStrings("my-docs/getting-started", got);
}
