const std = @import("std");

const needs_escape: [256]bool = blk: {
    var table = [_]bool{false} ** 256;
    table['&'] = true;
    table['<'] = true;
    table['>'] = true;
    table['"'] = true;
    table['\''] = true;
    break :blk table;
};

pub fn appendEscaped(out: *std.ArrayList(u8), allocator: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error!void {
    var start: usize = 0;
    for (text, 0..) |ch, i| {
        if (!needs_escape[ch]) continue;
        if (i > start) try out.appendSlice(allocator, text[start..i]);
        const esc: []const u8 = switch (ch) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            '"' => "&quot;",
            '\'' => "&#39;",
            else => unreachable,
        };
        try out.appendSlice(allocator, esc);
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

pub fn appendStripped(out: *std.ArrayList(u8), allocator: std.mem.Allocator, input: []const u8, space_for_tags: bool) std.mem.Allocator.Error!void {
    var i: usize = 0;
    var no_gt = false;
    while (i < input.len) {
        if (input[i] != '<' or no_gt) {
            const next_lt = if (no_gt) input.len else std.mem.indexOfScalarPos(u8, input, i + 1, '<') orelse input.len;
            try out.appendSlice(allocator, input[i..next_lt]);
            i = next_lt;
            continue;
        }
        const tag_end = findTagEnd(input, i, &no_gt) orelse {
            try out.append(allocator, '<');
            i += 1;
            continue;
        };
        const raw_tag = input[i + 1 .. tag_end];
        if (space_for_tags) try out.append(allocator, ' ');
        i = tag_end + 1;
        if (rawTextTagName(raw_tag)) |raw_name| {
            i = skipUntilClosingTag(input, i, raw_name);
        }
    }
}

fn findTagEnd(input: []const u8, start: usize, no_gt: *bool) ?usize {
    if (start + 1 >= input.len) return null;
    if (std.mem.startsWith(u8, input[start..], "<!--")) {
        if (std.mem.indexOfPos(u8, input, start + 4, "-->")) |end| return end + 2;
        return input.len - 1;
    }
    const next = input[start + 1];
    if (!std.ascii.isAlphabetic(next) and next != '/' and next != '!' and next != '?') return null;
    var quote: u8 = 0;
    var saw_gt = false;
    var i = start + 1;
    while (i < input.len) : (i += 1) {
        const ch = input[i];
        if (quote != 0) {
            if (ch == quote) {
                quote = 0;
            } else if (ch == '>') {
                saw_gt = true;
            }
        } else if (ch == '"' or ch == '\'') {
            quote = ch;
        } else if (ch == '<') {
            return null;
        } else if (ch == '>') {
            return i;
        }
    }
    if (!saw_gt) no_gt.* = true;
    return null;
}

fn rawTextTagName(raw_tag: []const u8) ?[]const u8 {
    if (raw_tag.len == 0 or raw_tag[0] == '/') return null;
    var end: usize = 0;
    while (end < raw_tag.len and std.ascii.isAlphabetic(raw_tag[end])) : (end += 1) {}
    const name = raw_tag[0..end];
    if (std.ascii.eqlIgnoreCase(name, "script")) return "script";
    if (std.ascii.eqlIgnoreCase(name, "style")) return "style";
    return null;
}

fn skipUntilClosingTag(input: []const u8, start: usize, tag_name: []const u8) usize {
    var i = start;
    while (i < input.len) : (i += 1) {
        if (input[i] != '<' or i + 2 + tag_name.len > input.len or input[i + 1] != '/') continue;
        if (!std.ascii.eqlIgnoreCase(input[i + 2 .. i + 2 + tag_name.len], tag_name)) continue;
        var j = i + 2 + tag_name.len;
        while (j < input.len and std.ascii.isWhitespace(input[j])) : (j += 1) {}
        if (j < input.len and input[j] == '>') return j + 1;
    }
    return input.len;
}

/// Percent-encode all bytes except RFC 3986 unreserved characters.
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

/// True for URLs that must not be rewritten (schemes, protocol-relative, #fragments, ?queries).
pub fn isExternalUrl(raw_url: []const u8) bool {
    const url = std.mem.trimStart(u8, raw_url, " \t\r\n");
    if (url.len == 0) return false;
    if (url[0] == '#' or url[0] == '?') return true;
    if (std.mem.startsWith(u8, url, "//")) return true;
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
