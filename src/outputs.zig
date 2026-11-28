const std = @import("std");
const Config = @import("config.zig").Config;
const value_mod = @import("value.zig");
const json_value = @import("json_value.zig");
const markdown = @import("markdown/markdown.zig");

pub const FeedItem = struct {
    title: []const u8,
    url: []const u8,
    description: []const u8,
    content_html: []const u8,
    date: ?value_mod.Date,
};

pub const SitemapEntry = struct {
    url: []const u8,
    lastmod: ?value_mod.Date,
};

pub const SearchRecord = struct {
    title: []const u8,
    url: []const u8,
    section: []const u8,
    date: ?value_mod.Date,
    description: []const u8,
    tags: []const []const u8,
    toc: []const markdown.TocEntry,
    body: []const u8,
};

pub fn generateRss(
    allocator: std.mem.Allocator,
    config: Config,
    feed_title: []const u8,
    feed_path: []const u8,
    items: []const FeedItem,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    const base = std.mem.trimEnd(u8, config.base_url, "/");
    const site_link = if (base.len > 0) try std.fmt.allocPrint(allocator, "{s}/", .{base}) else "/";
    const self_link = try makeAbsUrl(allocator, base, feed_path);

    try out.appendSlice(allocator, "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n");
    try out.appendSlice(allocator, "<rss version=\"2.0\" xmlns:atom=\"http://www.w3.org/2005/Atom\">\n<channel>\n");
    try out.appendSlice(allocator, "  <title>");
    try appendXmlEscaped(&out, allocator, feed_title);
    try out.appendSlice(allocator, "</title>\n  <link>");
    try appendXmlEscaped(&out, allocator, site_link);
    try out.appendSlice(allocator, "</link>\n  <description>");
    try appendXmlEscaped(&out, allocator, if (config.description.len > 0) config.description else feed_title);
    try out.appendSlice(allocator, "</description>\n  <language>");
    try appendXmlEscaped(&out, allocator, config.language);
    try out.appendSlice(allocator, "</language>\n  <generator>Cairn</generator>\n");
    try out.appendSlice(allocator, "  <atom:link href=\"");
    try appendXmlEscaped(&out, allocator, self_link);
    try out.appendSlice(allocator, "\" rel=\"self\" type=\"application/rss+xml\" />\n");

    const max_items = @min(items.len, 50);
    for (items[0..max_items]) |item| {
        const abs = try makeAbsUrl(allocator, base, item.url);
        try out.appendSlice(allocator, "  <item>\n    <title>");
        try appendXmlEscaped(&out, allocator, item.title);
        try out.appendSlice(allocator, "</title>\n    <link>");
        try appendXmlEscaped(&out, allocator, abs);
        try out.appendSlice(allocator, "</link>\n    <guid isPermaLink=\"true\">");
        try appendXmlEscaped(&out, allocator, abs);
        try out.appendSlice(allocator, "</guid>\n");
        if (item.date) |d| {
            const rfc = try d.toRfc822(allocator);
            try out.appendSlice(allocator, "    <pubDate>");
            try out.appendSlice(allocator, rfc);
            try out.appendSlice(allocator, "</pubDate>\n");
        }
        try out.appendSlice(allocator, "    <description>");
        try appendXmlEscaped(&out, allocator, if (item.description.len > 0) item.description else item.content_html);
        try out.appendSlice(allocator, "</description>\n  </item>\n");
    }

    try out.appendSlice(allocator, "</channel>\n</rss>\n");
    return out.toOwnedSlice(allocator);
}

pub fn generateSitemap(allocator: std.mem.Allocator, config: Config, entries: []const SitemapEntry) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    const base = std.mem.trimEnd(u8, config.base_url, "/");
    try out.appendSlice(allocator, "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n");
    try out.appendSlice(allocator, "<urlset xmlns=\"http://www.sitemaps.org/schemas/sitemap/0.9\">\n");
    for (entries) |entry| {
        const abs = try makeAbsUrl(allocator, base, entry.url);
        try out.appendSlice(allocator, "  <url>\n    <loc>");
        try appendXmlEscaped(&out, allocator, abs);
        try out.appendSlice(allocator, "</loc>\n");
        if (entry.lastmod) |d| {
            const iso = try d.formatDate(allocator);
            try out.appendSlice(allocator, "    <lastmod>");
            try out.appendSlice(allocator, iso);
            try out.appendSlice(allocator, "</lastmod>\n");
        }
        try out.appendSlice(allocator, "  </url>\n");
    }
    try out.appendSlice(allocator, "</urlset>\n");
    return out.toOwnedSlice(allocator);
}

pub fn generateRobotsTxt(allocator: std.mem.Allocator, config: Config) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "User-agent: *\nAllow: /\n");
    if (config.enable_sitemap) {
        const base = std.mem.trimEnd(u8, config.base_url, "/");
        if (base.len > 0) {
            try out.print(allocator, "Sitemap: {s}/sitemap.xml\n", .{base});
        } else {
            try out.appendSlice(allocator, "Sitemap: /sitemap.xml\n");
        }
    }
    return out.toOwnedSlice(allocator);
}

pub fn generateSearchIndex(allocator: std.mem.Allocator, records: []const SearchRecord) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, '[');
    for (records, 0..) |rec, idx| {
        if (idx > 0) try out.append(allocator, ',');
        try out.appendSlice(allocator, "{\"title\":");
        try json_value.appendJsonString(&out, allocator, rec.title);
        try out.appendSlice(allocator, ",\"url\":");
        try json_value.appendJsonString(&out, allocator, rec.url);
        try out.appendSlice(allocator, ",\"section\":");
        try json_value.appendJsonString(&out, allocator, rec.section);
        try out.appendSlice(allocator, ",\"date\":");
        if (rec.date) |d| {
            const ds = try d.formatDate(allocator);
            try json_value.appendJsonString(&out, allocator, ds);
        } else {
            try out.appendSlice(allocator, "\"\"");
        }
        try out.appendSlice(allocator, ",\"description\":");
        try json_value.appendJsonString(&out, allocator, rec.description);
        try out.appendSlice(allocator, ",\"tags\":[");
        for (rec.tags, 0..) |t, ti| {
            if (ti > 0) try out.append(allocator, ',');
            try json_value.appendJsonString(&out, allocator, t);
        }
        try out.appendSlice(allocator, "],\"headings\":[");
        for (rec.toc, 0..) |h, hi| {
            if (hi > 0) try out.append(allocator, ',');
            try json_value.appendJsonString(&out, allocator, h.text);
        }
        try out.appendSlice(allocator, "],\"body\":");
        try json_value.appendJsonString(&out, allocator, rec.body);
        try out.append(allocator, '}');
    }
    try out.append(allocator, ']');
    return out.toOwnedSlice(allocator);
}

pub fn generateAliasRedirect(allocator: std.mem.Allocator, target_url: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "<!doctype html>\n<html>\n<head>\n  <meta charset=\"utf-8\">\n  <title>Redirecting...</title>\n  <link rel=\"canonical\" href=\"");
    try appendXmlEscaped(&out, allocator, target_url);
    try out.appendSlice(allocator, "\">\n  <meta http-equiv=\"refresh\" content=\"0; url=");
    try appendXmlEscaped(&out, allocator, target_url);
    try out.appendSlice(allocator, "\">\n</head>\n<body>\n  <p>Redirecting to <a href=\"");
    try appendXmlEscaped(&out, allocator, target_url);
    try out.appendSlice(allocator, "\">");
    try appendXmlEscaped(&out, allocator, target_url);
    try out.appendSlice(allocator, "</a>.</p>\n</body>\n</html>\n");
    return out.toOwnedSlice(allocator);
}

/// Safe HTML minifier preserving <pre>, <code>, <script>, <style>, <textarea> verbatim.
pub fn minifyHtml(allocator: std.mem.Allocator, html: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, html.len);

    var i: usize = 0;
    var preserve_depth: usize = 0;
    var last_was_space = false;

    while (i < html.len) {
        // Strip HTML comments when not in preserved blocks
        if (preserve_depth == 0 and std.mem.startsWith(u8, html[i..], "<!--")) {
            if (std.mem.indexOfPos(u8, html, i + 4, "-->")) |end| {
                i = end + 3;
                continue;
            }
        }

        if (html[i] == '<') {
            const gt = std.mem.indexOfScalarPos(u8, html, i + 1, '>') orelse html.len - 1;
            const tag_slice = html[i .. gt + 1];
            const tag_name = extractTagName(tag_slice);
            if (isPreserveTag(tag_name)) {
                if (tag_slice.len > 1 and tag_slice[1] == '/') {
                    if (preserve_depth > 0) preserve_depth -= 1;
                } else if (!std.mem.endsWith(u8, tag_slice, "/>")) {
                    preserve_depth += 1;
                }
            }
            try out.appendSlice(allocator, tag_slice);
            last_was_space = false;
            i = gt + 1;
            continue;
        }

        if (preserve_depth > 0) {
            try out.append(allocator, html[i]);
            i += 1;
            continue;
        }

        if (std.ascii.isWhitespace(html[i])) {
            if (!last_was_space and out.items.len > 0 and out.items[out.items.len - 1] != '>') {
                try out.append(allocator, ' ');
                last_was_space = true;
            }
            i += 1;
            continue;
        }

        try out.append(allocator, html[i]);
        last_was_space = false;
        i += 1;
    }

    return out.toOwnedSlice(allocator);
}

fn extractTagName(tag: []const u8) []const u8 {
    if (tag.len < 2 or tag[0] != '<') return "";
    var start: usize = 1;
    if (tag[start] == '/') start += 1;
    var end = start;
    while (end < tag.len and (std.ascii.isAlphanumeric(tag[end]) or tag[end] == '-')) : (end += 1) {}
    return tag[start..end];
}

fn isPreserveTag(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "pre") or
        std.ascii.eqlIgnoreCase(name, "code") or
        std.ascii.eqlIgnoreCase(name, "script") or
        std.ascii.eqlIgnoreCase(name, "style") or
        std.ascii.eqlIgnoreCase(name, "textarea");
}

fn makeAbsUrl(allocator: std.mem.Allocator, base: []const u8, url: []const u8) ![]u8 {
    const clean = std.mem.trimStart(u8, url, "/");
    if (base.len == 0) {
        if (clean.len == 0) return allocator.dupe(u8, "/");
        return std.fmt.allocPrint(allocator, "/{s}", .{clean});
    }
    if (clean.len == 0) return std.fmt.allocPrint(allocator, "{s}/", .{base});
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ base, clean });
}

fn appendXmlEscaped(out: *std.ArrayList(u8), allocator: std.mem.Allocator, text: []const u8) !void {
    for (text) |ch| {
        switch (ch) {
            '&' => try out.appendSlice(allocator, "&amp;"),
            '<' => try out.appendSlice(allocator, "&lt;"),
            '>' => try out.appendSlice(allocator, "&gt;"),
            '"' => try out.appendSlice(allocator, "&quot;"),
            '\'' => try out.appendSlice(allocator, "&apos;"),
            else => try out.append(allocator, ch),
        }
    }
}

test "html minifier preserves pre/code blocks and strips comments" {
    const gpa = std.testing.allocator;
    const raw = "<div>  <!-- comment -->  <p>Hello   world</p>  <pre>  a   b\n  c</pre>  </div>";
    const min = try minifyHtml(gpa, raw);
    defer gpa.free(min);
    try std.testing.expectEqualStrings("<div><p>Hello world</p><pre>  a   b\n  c</pre></div>", min);
}
