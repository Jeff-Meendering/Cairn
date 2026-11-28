//! Generators for non-template outputs: feeds, sitemap, robots.txt, the
//! search index, alias redirects, and the HTML minifier.
const std = @import("std");
const Config = @import("config.zig").Config;
const value_mod = @import("value.zig");
const json_value = @import("json_value.zig");
const markdown = @import("markdown/markdown.zig");
const html = @import("html.zig");

pub const FeedItem = struct {
    title: []const u8,
    url: []const u8, // site-relative, including the base path
    description: []const u8,
    content_html: []const u8,
    date: ?value_mod.Date,
};

pub const SitemapEntry = struct {
    url: []const u8, // site-relative, including the base path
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

pub const max_feed_items = 50;

/// RSS 2.0 feed. `items` should already be in the order they are to appear
/// (newest first); only the first `max_feed_items` are written.
pub fn generateRss(
    allocator: std.mem.Allocator,
    config: Config,
    feed_title: []const u8,
    feed_url: []const u8,
    items: []const FeedItem,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    const site_link = try config.absUrl(allocator, try std.fmt.allocPrint(allocator, "{s}/", .{config.base_path}));
    const self_link = try config.absUrl(allocator, feed_url);

    try out.appendSlice(allocator, "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n");
    try out.appendSlice(allocator, "<rss version=\"2.0\" xmlns:atom=\"http://www.w3.org/2005/Atom\">\n<channel>\n");
    try out.appendSlice(allocator, "  <title>");
    try html.appendEscaped(&out, allocator, feed_title);
    try out.appendSlice(allocator, "</title>\n  <link>");
    try html.appendEscaped(&out, allocator, site_link);
    try out.appendSlice(allocator, "</link>\n  <description>");
    try html.appendEscaped(&out, allocator, if (config.description.len > 0) config.description else feed_title);
    try out.appendSlice(allocator, "</description>\n  <language>");
    try html.appendEscaped(&out, allocator, config.language);
    try out.appendSlice(allocator, "</language>\n  <generator>Cairn</generator>\n");
    // Derived from content (not the wall clock) so unchanged sites produce identical feeds.
    for (items) |item| {
        if (item.date) |d| {
            try out.appendSlice(allocator, "  <lastBuildDate>");
            try out.appendSlice(allocator, try d.toRfc822(allocator));
            try out.appendSlice(allocator, "</lastBuildDate>\n");
            break;
        }
    }
    try out.appendSlice(allocator, "  <atom:link href=\"");
    try html.appendEscaped(&out, allocator, self_link);
    try out.appendSlice(allocator, "\" rel=\"self\" type=\"application/rss+xml\" />\n");

    for (items[0..@min(items.len, max_feed_items)]) |item| {
        const abs = try config.absUrl(allocator, item.url);
        try out.appendSlice(allocator, "  <item>\n    <title>");
        try html.appendEscaped(&out, allocator, item.title);
        try out.appendSlice(allocator, "</title>\n    <link>");
        try html.appendEscaped(&out, allocator, abs);
        try out.appendSlice(allocator, "</link>\n    <guid isPermaLink=\"true\">");
        try html.appendEscaped(&out, allocator, abs);
        try out.appendSlice(allocator, "</guid>\n");
        if (item.date) |d| {
            try out.appendSlice(allocator, "    <pubDate>");
            try out.appendSlice(allocator, try d.toRfc822(allocator));
            try out.appendSlice(allocator, "</pubDate>\n");
        }
        try out.appendSlice(allocator, "    <description>");
        try html.appendEscaped(&out, allocator, if (item.description.len > 0) item.description else item.content_html);
        try out.appendSlice(allocator, "</description>\n  </item>\n");
    }

    try out.appendSlice(allocator, "</channel>\n</rss>\n");
    return out.toOwnedSlice(allocator);
}

pub fn generateSitemap(allocator: std.mem.Allocator, config: Config, entries: []const SitemapEntry) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n");
    try out.appendSlice(allocator, "<urlset xmlns=\"http://www.sitemaps.org/schemas/sitemap/0.9\">\n");
    for (entries) |entry| {
        try out.appendSlice(allocator, "  <url>\n    <loc>");
        try html.appendEscaped(&out, allocator, try config.absUrl(allocator, entry.url));
        try out.appendSlice(allocator, "</loc>\n");
        if (entry.lastmod) |d| {
            try out.appendSlice(allocator, "    <lastmod>");
            try out.appendSlice(allocator, try d.formatDate(allocator));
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
    // The Sitemap directive requires an absolute URL, so it needs a base_url.
    if (config.enable_sitemap and config.base_url.len > 0) {
        try out.print(allocator, "Sitemap: {s}/sitemap.xml\n", .{config.base_url});
    }
    return out.toOwnedSlice(allocator);
}

pub fn generateSearchIndex(allocator: std.mem.Allocator, records: []const SearchRecord) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    // Reserve once: the index is dominated by page bodies and can reach tens of megabytes.
    var estimate: usize = 2;
    for (records) |rec| estimate += rec.body.len + rec.title.len + rec.url.len + rec.description.len + 160;
    try out.ensureTotalCapacity(allocator, estimate + estimate / 16);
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
    try html.appendEscaped(&out, allocator, target_url);
    try out.appendSlice(allocator, "\">\n  <meta name=\"robots\" content=\"noindex\">\n  <meta http-equiv=\"refresh\" content=\"0; url=");
    try html.appendEscaped(&out, allocator, target_url);
    try out.appendSlice(allocator, "\">\n</head>\n<body>\n  <p>Redirecting to <a href=\"");
    try html.appendEscaped(&out, allocator, target_url);
    try out.appendSlice(allocator, "\">");
    try html.appendEscaped(&out, allocator, target_url);
    try out.appendSlice(allocator, "</a>.</p>\n</body>\n</html>\n");
    return out.toOwnedSlice(allocator);
}

/// Conservative HTML minifier.
///
/// * Runs of whitespace collapse to a single space. The space is only removed
///   entirely next to block-level tags, where it cannot affect rendering, so
///   `<b>bold</b> text` never becomes `<b>bold</b>text`.
/// * `<pre>`, `<script>`, `<style>` and `<textarea>` are copied byte-for-byte up
///   to their closing tag.
/// * Comments are dropped (conditional comments are kept).
pub fn minifyHtml(allocator: std.mem.Allocator, src: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, src.len);

    var i: usize = 0;
    // True while whitespace is insignificant (document start, right after a block tag).
    var skip_ws = true;
    // `out.items.len` right after the most recent collapsed space, if it is still last.
    var space_end: usize = std.math.maxInt(usize);

    while (i < src.len) {
        const ch = src[i];

        if (ch == '<') {
            if (std.mem.startsWith(u8, src[i..], "<!--")) {
                const end = if (std.mem.indexOfPos(u8, src, i + 4, "-->")) |e| e + 3 else src.len;
                if (std.mem.startsWith(u8, src[i..], "<!--[") or std.mem.startsWith(u8, src[i..], "<!--<![")) {
                    try out.appendSlice(allocator, src[i..end]);
                    skip_ws = false;
                }
                i = end;
                continue;
            }

            if (findTagEnd(src, i)) |gt| {
                const tag = src[i .. gt + 1];
                const name = tagName(tag);
                const closing = tag.len > 1 and tag[1] == '/';
                const block = isBlockTag(name);

                // Whitespace before a block-level tag is never rendered.
                if (block and out.items.len == space_end) out.items.len -= 1;
                try out.appendSlice(allocator, tag);
                i = gt + 1;

                if (!closing and isRawTextTag(name) and !std.mem.endsWith(u8, tag, "/>")) {
                    const close_at = indexOfClosingTag(src, i, name) orelse src.len;
                    const close_end = if (close_at < src.len)
                        (if (std.mem.indexOfScalarPos(u8, src, close_at, '>')) |e| e + 1 else src.len)
                    else
                        src.len;
                    try out.appendSlice(allocator, src[i..close_end]);
                    i = close_end;
                }
                // Invisible elements leave the surrounding whitespace state untouched.
                if (!isTransparentTag(name)) skip_ws = block;
                continue;
            }
        }

        if (std.ascii.isWhitespace(ch)) {
            while (i < src.len and std.ascii.isWhitespace(src[i])) : (i += 1) {}
            if (!skip_ws) {
                try out.append(allocator, ' ');
                space_end = out.items.len;
                skip_ws = true; // further whitespace would be redundant
            }
            continue;
        }

        try out.append(allocator, ch);
        skip_ws = false;
        i += 1;
    }

    // Trailing whitespace at the end of the document is insignificant.
    if (out.items.len == space_end) out.items.len -= 1;
    return out.toOwnedSlice(allocator);
}

/// Index of the `>` that closes the tag starting at `start`, honouring quoted
/// attribute values. Returns null when `<` does not begin a tag.
fn findTagEnd(src: []const u8, start: usize) ?usize {
    if (start + 1 >= src.len) return null;
    const next = src[start + 1];
    if (!std.ascii.isAlphabetic(next) and next != '/' and next != '!' and next != '?') return null;
    var quote: u8 = 0;
    var i = start + 1;
    while (i < src.len) : (i += 1) {
        const c = src[i];
        if (quote != 0) {
            if (c == quote) quote = 0;
        } else if (c == '"' or c == '\'') {
            quote = c;
        } else if (c == '>') {
            return i;
        }
    }
    return null;
}

fn tagName(tag: []const u8) []const u8 {
    var start: usize = 1;
    if (start < tag.len and (tag[start] == '/' or tag[start] == '!')) start += 1;
    var end = start;
    while (end < tag.len and (std.ascii.isAlphanumeric(tag[end]) or tag[end] == '-')) : (end += 1) {}
    return tag[start..end];
}

fn nameIn(name: []const u8, comptime list: []const []const u8) bool {
    inline for (list) |candidate| {
        if (std.ascii.eqlIgnoreCase(name, candidate)) return true;
    }
    return false;
}

fn isRawTextTag(name: []const u8) bool {
    return nameIn(name, &.{ "pre", "script", "style", "textarea" });
}

fn isTransparentTag(name: []const u8) bool {
    return nameIn(name, &.{ "script", "style", "template", "noscript" });
}

fn isBlockTag(name: []const u8) bool {
    return nameIn(name, &.{
        "html",     "head",    "body",    "title",    "meta",     "link",       "base",   "doctype",
        "div",      "p",       "ul",      "ol",       "li",       "dl",         "dt",     "dd",
        "h1",       "h2",      "h3",      "h4",       "h5",       "h6",         "header", "footer",
        "main",     "nav",     "section", "article",  "aside",    "blockquote", "figure", "figcaption",
        "table",    "thead",   "tbody",   "tfoot",    "tr",       "td",         "th",     "caption",
        "colgroup", "col",     "form",    "fieldset", "legend",   "hr",         "br",     "pre",
        "details",  "summary", "address", "option",   "optgroup",
    });
}

fn indexOfClosingTag(src: []const u8, start: usize, name: []const u8) ?usize {
    var i = start;
    while (std.mem.indexOfPos(u8, src, i, "</")) |pos| {
        const rest = src[pos + 2 ..];
        if (rest.len >= name.len and std.ascii.eqlIgnoreCase(rest[0..name.len], name)) return pos;
        i = pos + 2;
    }
    return null;
}

test "minifier keeps significant whitespace between inline elements" {
    const gpa = std.testing.allocator;
    const cases = [_][2][]const u8{
        // Block boundaries: whitespace removed. Preformatted text: untouched.
        .{
            "<div>  <!-- comment -->  <p>Hello   world</p>  <pre>  a   b\n  c</pre>  </div>",
            "<div><p>Hello world</p><pre>  a   b\n  c</pre></div>",
        },
        // The original minifier glued these words together.
        .{
            "<p>Some <strong>bold</strong> and <em>italic</em>\n   text, <a href=\"/x\">a link</a> here.</p>",
            "<p>Some <strong>bold</strong> and <em>italic</em> text, <a href=\"/x\">a link</a> here.</p>",
        },
        .{ "<nav><a href=\"/\">Home</a>\n  <a href=\"/blog/\">Blog</a></nav>", "<nav><a href=\"/\">Home</a> <a href=\"/blog/\">Blog</a></nav>" },
        // Scripts containing tag-like text are copied verbatim.
        .{
            "<script>\n  // note\n  const s = \"</pre> <code>\";  if (a < b) go();\n</script>\n<p> x </p>",
            "<script>\n  // note\n  const s = \"</pre> <code>\";  if (a < b) go();\n</script><p>x</p>",
        },
        .{ "<p title=\"a > b\">  x  </p>", "<p title=\"a > b\">x</p>" },
        .{ "a < b   and  c", "a < b and c" },
        .{ "<!--[if IE]><p>old</p><![endif]-->  <p>x</p>", "<!--[if IE]><p>old</p><![endif]--><p>x</p>" },
    };
    for (cases) |case| {
        const min = try minifyHtml(gpa, case[0]);
        defer gpa.free(min);
        try std.testing.expectEqualStrings(case[1], min);
    }
}

test "feeds and sitemap use absolute URLs under a sub-path" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var cfg = try Config.defaults(a);
    cfg.setBaseUrl("https://example.com/docs/");
    const rss = try generateRss(a, cfg, "Feed", "/docs/rss.xml", &.{.{
        .title = "Post",
        .url = "/docs/blog/post/",
        .description = "About <things>",
        .content_html = "",
        .date = value_mod.Date.parseIso8601("2026-01-15"),
    }});
    try std.testing.expect(std.mem.indexOf(u8, rss, "<link>https://example.com/docs/blog/post/</link>") != null);
    try std.testing.expect(std.mem.indexOf(u8, rss, "href=\"https://example.com/docs/rss.xml\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, rss, "About &lt;things&gt;") != null);

    const sitemap = try generateSitemap(a, cfg, &.{.{ .url = "/docs/", .lastmod = null }});
    try std.testing.expect(std.mem.indexOf(u8, sitemap, "<loc>https://example.com/docs/</loc>") != null);

    const robots = try generateRobotsTxt(a, cfg);
    try std.testing.expect(std.mem.indexOf(u8, robots, "Sitemap: https://example.com/docs/sitemap.xml") != null);
}
