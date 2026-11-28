//! Shared HTML helpers used by the template engine, Markdown renderer,
//! syntax highlighter, and feed generators.
const std = @import("std");

/// 256-entry lookup: true for bytes that must be replaced in HTML text/attributes.
const needs_escape: [256]bool = blk: {
    var table = [_]bool{false} ** 256;
    table['&'] = true;
    table['<'] = true;
    table['>'] = true;
    table['"'] = true;
    table['\''] = true;
    break :blk table;
};

fn replacement(ch: u8) []const u8 {
    return switch (ch) {
        '&' => "&amp;",
        '<' => "&lt;",
        '>' => "&gt;",
        '"' => "&quot;",
        '\'' => "&#39;",
        else => unreachable,
    };
}

/// Append `text` to `out`, escaping `& < > " '`. Copies unescaped runs in bulk.
pub fn appendEscaped(out: *std.ArrayList(u8), allocator: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error!void {
    var start: usize = 0;
    for (text, 0..) |ch, i| {
        if (!needs_escape[ch]) continue;
        if (i > start) try out.appendSlice(allocator, text[start..i]);
        try out.appendSlice(allocator, replacement(ch));
        start = i + 1;
    }
    if (start < text.len) try out.appendSlice(allocator, text[start..]);
}

pub fn escapeAlloc(allocator: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, text.len);
    try appendEscaped(&out, allocator, text);
    return out.toOwnedSlice(allocator);
}

/// Remove HTML tags, leaving text content. Tags are replaced by a single space
/// when `space_for_tags` is set so adjacent words do not run together.
pub fn appendStripped(out: *std.ArrayList(u8), allocator: std.mem.Allocator, input: []const u8, space_for_tags: bool) std.mem.Allocator.Error!void {
    var in_tag = false;
    for (input) |ch| {
        if (ch == '<') {
            in_tag = true;
            if (space_for_tags) try out.append(allocator, ' ');
        } else if (ch == '>') {
            in_tag = false;
        } else if (!in_tag) {
            try out.append(allocator, ch);
        }
    }
}

/// Percent-encode everything except RFC 3986 unreserved characters.
pub fn appendUrlEncoded(out: *std.ArrayList(u8), allocator: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error!void {
    const hex = "0123456789ABCDEF";
    for (text) |ch| {
        if (std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.' or ch == '~') {
            try out.append(allocator, ch);
        } else {
            try out.appendSlice(allocator, &.{ '%', hex[ch >> 4], hex[ch & 0x0F] });
        }
    }
}

/// True for URLs that must never be rewritten relative to the site
/// (absolute, protocol-relative, fragments, and non-hierarchical schemes).
pub fn isExternalUrl(url: []const u8) bool {
    if (url.len == 0) return false;
    if (url[0] == '#' or url[0] == '?') return true;
    if (std.mem.startsWith(u8, url, "//")) return true;
    // scheme = ALPHA *( ALPHA / DIGIT / "+" / "-" / "." ) ":"
    if (!std.ascii.isAlphabetic(url[0])) return false;
    for (url[1..]) |ch| {
        if (ch == ':') return true;
        if (!std.ascii.isAlphanumeric(ch) and ch != '+' and ch != '-' and ch != '.') return false;
    }
    return false;
}

test "escape copies clean runs and replaces specials" {
    const gpa = std.testing.allocator;
    const out = try escapeAlloc(gpa, "a < b && \"c\" > 'd'");
    defer gpa.free(out);
    try std.testing.expectEqualStrings("a &lt; b &amp;&amp; &quot;c&quot; &gt; &#39;d&#39;", out);
}

test "external url detection" {
    try std.testing.expect(isExternalUrl("https://example.com/"));
    try std.testing.expect(isExternalUrl("mailto:a@b.c"));
    try std.testing.expect(isExternalUrl("//cdn.example.com/x.js"));
    try std.testing.expect(isExternalUrl("#top"));
    try std.testing.expect(!isExternalUrl("/blog/post/"));
    try std.testing.expect(!isExternalUrl("../other.md"));
    try std.testing.expect(!isExternalUrl("a b:c"));
}
