const std = @import("std");
const slug = @import("../slug.zig");
const highlighter = @import("highlighter.zig");
const template_engine = @import("../template/engine.zig");

pub const Options = struct {
    raw_html: bool = true,
    summary_length: usize = 200,
    highlight_code: bool = true,
};

pub const TocEntry = struct {
    level: u8,
    id: []const u8,
    text: []const u8,
};

pub const RenderResult = struct {
    html: []const u8,
    summary_html: []const u8,
    plain_text: []const u8,
    toc: []const TocEntry,
    word_count: usize,
    reading_time_minutes: usize,
};

const Alignment = enum { none, left, center, right };

const LinkDef = struct {
    url: []const u8,
    title: []const u8,
};

const FootnoteDef = struct {
    id: []const u8,
    body: []const u8,
    order: ?usize = null,
};

const Block = union(enum) {
    heading: struct { level: u8, text: []const u8 },
    paragraph: []const u8,
    code_block: struct { lang: []const u8, code: []const u8 },
    blockquote: []const Block,
    list: ListBlock,
    thematic_break,
    table: TableBlock,
    html_block: []const u8,
    more_marker,
};

const ListItem = struct {
    task: ?bool = null, // null = normal, false = [ ], true = [x]
    blocks: []const Block,
};

const ListBlock = struct {
    ordered: bool,
    start: usize = 1,
    tight: bool = true,
    items: []const ListItem,
};

const TableBlock = struct {
    headers: []const []const u8,
    alignments: []const Alignment,
    rows: []const []const []const u8,
};

pub fn render(allocator: std.mem.Allocator, source: []const u8, opts: Options) !RenderResult {
    // Normalize CRLF -> LF
    const normalized = try normalizeNewlines(allocator, source);

    // Pass 1: Collect link reference definitions & footnote definitions while building clean lines
    var link_defs = std.StringHashMapUnmanaged(LinkDef).empty;
    var footnotes = std.StringArrayHashMapUnmanaged(FootnoteDef).empty;
    const clean_lines = try extractDefinitions(allocator, normalized, &link_defs, &footnotes);

    // Pass 2: Parse block AST
    const blocks = try parseBlocks(allocator, clean_lines, opts.raw_html);

    // Pass 3: Render HTML + extract TOC + plain text + summary
    var renderer = HtmlRenderer{
        .allocator = allocator,
        .opts = opts,
        .link_defs = &link_defs,
        .footnotes = &footnotes,
    };

    var full_html: std.ArrayList(u8) = .empty;
    var summary_html: std.ArrayList(u8) = .empty;
    var plain_text: std.ArrayList(u8) = .empty;
    var saw_more = false;

    for (blocks) |block| {
        if (block == .more_marker) {
            saw_more = true;
            continue;
        }
        const before_len = full_html.items.len;
        try renderer.renderBlock(block, &full_html, &plain_text);
        if (!saw_more) {
            try summary_html.appendSlice(allocator, full_html.items[before_len..]);
        }
    }

    // Append rendered footnotes section if any were referenced
    if (renderer.used_footnotes.items.len > 0) {
        try full_html.appendSlice(allocator, "<section class=\"footnotes\" role=\"doc-endnotes\">\n<hr>\n<ol>\n");
        for (renderer.used_footnotes.items, 0..) |fn_id, idx| {
            const num = idx + 1;
            const def = footnotes.get(fn_id) orelse continue;
            try full_html.print(allocator, "<li id=\"fn-{d}\">", .{num});
            try renderer.renderInline(def.body, &full_html, &plain_text);
            try full_html.print(allocator, " <a href=\"#fnref-{d}\" class=\"footnote-backref\" aria-label=\"Back to reference {d}\">&#8617;</a></li>\n", .{ num, num });
        }
        try full_html.appendSlice(allocator, "</ol>\n</section>\n");
    }

    const plain_clean = try collapseSpaces(allocator, plain_text.items);
    const words = countWords(plain_clean);
    const reading_time: usize = if (words == 0) 0 else (words + 229) / 230;

    const final_summary = if (saw_more)
        try summary_html.toOwnedSlice(allocator)
    else
        try makeAutoSummaryHtml(allocator, plain_clean, opts.summary_length);

    return .{
        .html = try full_html.toOwnedSlice(allocator),
        .summary_html = final_summary,
        .plain_text = plain_clean,
        .toc = try renderer.toc.toOwnedSlice(allocator),
        .word_count = words,
        .reading_time_minutes = reading_time,
    };
}

fn normalizeNewlines(allocator: std.mem.Allocator, src: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, src, '\r') == null) return src;
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(allocator, src.len);
    var i: usize = 0;
    while (i < src.len) : (i += 1) {
        if (src[i] == '\r') {
            if (i + 1 < src.len and src[i + 1] == '\n') continue;
            try out.append(allocator, '\n');
        } else {
            try out.append(allocator, src[i]);
        }
    }
    return out.toOwnedSlice(allocator);
}

fn extractDefinitions(
    allocator: std.mem.Allocator,
    src: []const u8,
    link_defs: *std.StringHashMapUnmanaged(LinkDef),
    footnotes: *std.StringArrayHashMapUnmanaged(FootnoteDef),
) ![]const []const u8 {
    var all_lines: std.ArrayList([]const u8) = .empty;
    defer all_lines.deinit(allocator);
    var it = std.mem.splitScalar(u8, src, '\n');
    while (it.next()) |line| try all_lines.append(allocator, line);

    var kept: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    var in_fence: ?u8 = null;
    var fence_len: usize = 0;

    while (i < all_lines.items.len) {
        const line = all_lines.items[i];

        // Track fenced code blocks so definitions inside code are untouched
        if (matchFenceStart(line)) |f| {
            if (in_fence == null) {
                in_fence = f.ch;
                fence_len = f.len;
            } else if (in_fence.? == f.ch and f.len >= fence_len and std.mem.trim(u8, f.info, " \t").len == 0) {
                in_fence = null;
                fence_len = 0;
            }
            try kept.append(allocator, line);
            i += 1;
            continue;
        }
        if (in_fence != null) {
            try kept.append(allocator, line);
            i += 1;
            continue;
        }

        // Footnote definition: [^id]: body
        if (parseFootnoteDefHeader(line)) |fdef| {
            var body: std.ArrayList(u8) = .empty;
            try body.appendSlice(allocator, fdef.first_line);
            i += 1;
            while (i < all_lines.items.len) {
                const next = all_lines.items[i];
                if (std.mem.startsWith(u8, next, "    ") or std.mem.startsWith(u8, next, "\t")) {
                    try body.append(allocator, ' ');
                    try body.appendSlice(allocator, std.mem.trimStart(u8, next, " \t"));
                    i += 1;
                } else break;
            }
            try footnotes.put(allocator, fdef.id, .{
                .id = fdef.id,
                .body = try body.toOwnedSlice(allocator),
            });
            continue;
        }

        // Link reference definition: [label]: url "optional title"
        if (parseLinkDefLine(allocator, line)) |ldef| {
            if (!link_defs.contains(ldef.key)) {
                try link_defs.put(allocator, ldef.key, .{ .url = ldef.url, .title = ldef.title });
            }
            i += 1;
            continue;
        }

        try kept.append(allocator, line);
        i += 1;
    }

    return kept.toOwnedSlice(allocator);
}

fn parseFootnoteDefHeader(line: []const u8) ?struct { id: []const u8, first_line: []const u8 } {
    if (!std.mem.startsWith(u8, line, "[^")) return null;
    const close = std.mem.indexOf(u8, line[2..], "]:") orelse return null;
    const id = line[2 .. 2 + close];
    if (id.len == 0 or std.mem.indexOfAny(u8, id, " \t") != null) return null;
    const rest = std.mem.trim(u8, line[2 + close + 2 ..], " \t");
    return .{ .id = id, .first_line = rest };
}

fn parseLinkDefLine(allocator: std.mem.Allocator, line: []const u8) ?struct { key: []const u8, url: []const u8, title: []const u8 } {
    var indent: usize = 0;
    while (indent < line.len and indent < 3 and line[indent] == ' ') : (indent += 1) {}
    const s = line[indent..];
    if (s.len < 5 or s[0] != '[') return null;
    if (s[1] == '^') return null; // footnote
    const close = std.mem.indexOf(u8, s[1..], "]:") orelse return null;
    const label_raw = s[1 .. 1 + close];
    if (label_raw.len == 0) return null;
    const rest = std.mem.trim(u8, s[1 + close + 2 ..], " \t");
    if (rest.len == 0) return null;

    var url: []const u8 = "";
    var title: []const u8 = "";
    var pos: usize = 0;
    if (rest[0] == '<') {
        const gt = std.mem.indexOfScalar(u8, rest[1..], '>') orelse return null;
        url = rest[1 .. 1 + gt];
        pos = gt + 2;
    } else {
        while (pos < rest.len and !std.ascii.isWhitespace(rest[pos])) : (pos += 1) {}
        url = rest[0..pos];
    }
    if (url.len == 0) return null;

    const after = std.mem.trim(u8, rest[pos..], " \t");
    if (after.len >= 2) {
        if ((after[0] == '"' and after[after.len - 1] == '"') or
            (after[0] == '\'' and after[after.len - 1] == '\'') or
            (after[0] == '(' and after[after.len - 1] == ')'))
        {
            title = after[1 .. after.len - 1];
        } else return null;
    } else if (after.len > 0) {
        return null;
    }

    const key = normalizeRefLabel(allocator, label_raw) catch return null;
    return .{ .key = key, .url = url, .title = title };
}

fn normalizeRefLabel(allocator: std.mem.Allocator, label: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var in_ws = false;
    for (std.mem.trim(u8, label, " \t\r\n")) |ch| {
        if (std.ascii.isWhitespace(ch)) {
            if (!in_ws) {
                try out.append(allocator, ' ');
                in_ws = true;
            }
        } else {
            in_ws = false;
            try out.append(allocator, std.ascii.toLower(ch));
        }
    }
    return out.toOwnedSlice(allocator);
}

const FenceInfo = struct { ch: u8, len: usize, indent: usize, info: []const u8 };

fn matchFenceStart(line: []const u8) ?FenceInfo {
    var indent: usize = 0;
    while (indent < line.len and indent < 3 and line[indent] == ' ') : (indent += 1) {}
    if (indent >= line.len) return null;
    const ch = line[indent];
    if (ch != '`' and ch != '~') return null;
    var len: usize = 0;
    while (indent + len < line.len and line[indent + len] == ch) : (len += 1) {}
    if (len < 3) return null;
    const info = std.mem.trim(u8, line[indent + len ..], " \t");
    // Backtick fence info string cannot contain backticks (CommonMark 4.5)
    if (ch == '`' and std.mem.indexOfScalar(u8, info, '`') != null) return null;
    return .{ .ch = ch, .len = len, .indent = indent, .info = info };
}

fn isBlank(line: []const u8) bool {
    return std.mem.trim(u8, line, " \t").len == 0;
}

fn isMoreMarker(line: []const u8) bool {
    const t = std.mem.trim(u8, line, " \t");
    return std.mem.eql(u8, t, "<!--more-->") or std.mem.eql(u8, t, "<!-- more -->");
}

fn matchAtxHeading(line: []const u8) ?struct { level: u8, text: []const u8 } {
    var indent: usize = 0;
    while (indent < line.len and indent < 3 and line[indent] == ' ') : (indent += 1) {}
    const s = line[indent..];
    var level: u8 = 0;
    while (level < s.len and level < 6 and s[level] == '#') : (level += 1) {}
    if (level == 0) return null;
    if (level < s.len and s[level] != ' ' and s[level] != '\t') return null;
    var text = std.mem.trim(u8, s[level..], " \t");
    // Strip optional closing ### sequence preceded by whitespace
    var end = text.len;
    while (end > 0 and text[end - 1] == '#') : (end -= 1) {}
    if (end < text.len and (end == 0 or text[end - 1] == ' ' or text[end - 1] == '\t')) {
        text = std.mem.trimEnd(u8, text[0..end], " \t");
    }
    return .{ .level = level, .text = text };
}

fn matchSetextUnderline(line: []const u8) ?u8 {
    var indent: usize = 0;
    while (indent < line.len and indent < 3 and line[indent] == ' ') : (indent += 1) {}
    const s = std.mem.trimEnd(u8, line[indent..], " \t");
    if (s.len == 0) return null;
    const ch = s[0];
    if (ch != '=' and ch != '-') return null;
    for (s) |c| if (c != ch) return null;
    return if (ch == '=') 1 else 2;
}

fn isThematicBreak(line: []const u8) bool {
    var indent: usize = 0;
    while (indent < line.len and indent < 3 and line[indent] == ' ') : (indent += 1) {}
    const s = line[indent..];
    var marker: u8 = 0;
    var count: usize = 0;
    for (s) |ch| {
        if (ch == ' ' or ch == '\t') continue;
        if (ch != '-' and ch != '*' and ch != '_') return false;
        if (marker == 0) marker = ch else if (marker != ch) return false;
        count += 1;
    }
    return count >= 3;
}

fn isBlockquoteLine(line: []const u8) bool {
    var indent: usize = 0;
    while (indent < line.len and indent < 3 and line[indent] == ' ') : (indent += 1) {}
    return indent < line.len and line[indent] == '>';
}

fn stripBlockquotePrefix(line: []const u8) []const u8 {
    var i: usize = 0;
    while (i < line.len and i < 3 and line[i] == ' ') : (i += 1) {}
    if (i < line.len and line[i] == '>') {
        i += 1;
        if (i < line.len and line[i] == ' ') i += 1;
    }
    return line[i..];
}

const ListMarker = struct {
    ordered: bool,
    bullet: u8, // '-', '*', '+', or '.' / ')'
    start: usize,
    content_indent: usize,
    content: []const u8,
};

fn matchListMarker(line: []const u8) ?ListMarker {
    var indent: usize = 0;
    while (indent < line.len and indent < 3 and line[indent] == ' ') : (indent += 1) {}
    if (indent >= line.len) return null;
    const ch = line[indent];

    if (ch == '-' or ch == '*' or ch == '+') {
        if (indent + 1 < line.len and (line[indent + 1] == ' ' or line[indent + 1] == '\t')) {
            return .{
                .ordered = false,
                .bullet = ch,
                .start = 1,
                .content_indent = indent + 2,
                .content = line[indent + 2 ..],
            };
        }
        return null;
    }

    if (std.ascii.isDigit(ch)) {
        var j = indent;
        while (j < line.len and std.ascii.isDigit(line[j]) and j - indent < 9) : (j += 1) {}
        if (j < line.len and (line[j] == '.' or line[j] == ')')) {
            if (j + 1 < line.len and (line[j + 1] == ' ' or line[j + 1] == '\t')) {
                const num = std.fmt.parseInt(usize, line[indent..j], 10) catch 1;
                return .{
                    .ordered = true,
                    .bullet = line[j],
                    .start = num,
                    .content_indent = j + 2,
                    .content = line[j + 2 ..],
                };
            }
        }
    }
    return null;
}

fn isHtmlBlockStart(line: []const u8) bool {
    var indent: usize = 0;
    while (indent < line.len and indent < 3 and line[indent] == ' ') : (indent += 1) {}
    const s = line[indent..];
    if (s.len < 2 or s[0] != '<') return false;
    if (std.mem.startsWith(u8, s, "<!--") or std.mem.startsWith(u8, s, "<!DOCTYPE") or std.mem.startsWith(u8, s, "<!doctype")) return true;
    var j: usize = 1;
    if (j < s.len and s[j] == '/') j += 1;
    const tag_start = j;
    while (j < s.len and (std.ascii.isAlphanumeric(s[j]) or s[j] == '-')) : (j += 1) {}
    if (j == tag_start) return false;
    if (j < s.len and s[j] != ' ' and s[j] != '\t' and s[j] != '>' and s[j] != '/') return false;
    const tag = s[tag_start..j];
    const block_tags = [_][]const u8{
        "address", "article", "aside", "blockquote", "details", "dialog", "dd", "div", "dl", "dt",
        "fieldset", "figcaption", "figure", "footer", "form", "h1", "h2", "h3", "h4", "h5", "h6",
        "header", "hgroup", "hr", "li", "main", "nav", "ol", "p", "pre", "section", "table", "ul",
        "script", "style", "iframe", "video", "audio", "picture", "source", "canvas", "svg", "noscript",
    };
    for (block_tags) |bt| {
        if (std.ascii.eqlIgnoreCase(tag, bt)) return true;
    }
    return false;
}

fn parseTableDelimiterRow(allocator: std.mem.Allocator, line: []const u8) !?[]Alignment {
    if (std.mem.indexOfScalar(u8, line, '|') == null and std.mem.indexOfScalar(u8, line, '-') == null) return null;
    const cells = try splitTableRow(allocator, line);
    defer allocator.free(cells);
    if (cells.len == 0) return null;

    var aligns: std.ArrayList(Alignment) = .empty;
    errdefer aligns.deinit(allocator);
    for (cells) |cell| {
        const c = std.mem.trim(u8, cell, " \t");
        if (c.len == 0) return null;
        const left = c[0] == ':';
        const right = c[c.len - 1] == ':';
        const start: usize = if (left) 1 else 0;
        const end: usize = if (right and c.len > start) c.len - 1 else c.len;
        if (end <= start) return null;
        for (c[start..end]) |ch| if (ch != '-') return null;
        const a: Alignment = if (left and right) .center else if (left) .left else if (right) .right else .none;
        try aligns.append(allocator, a);
    }
    return try aligns.toOwnedSlice(allocator);
}

fn splitTableRow(allocator: std.mem.Allocator, line: []const u8) ![]const []const u8 {
    var s = std.mem.trim(u8, line, " \t");
    if (s.len > 0 and s[0] == '|') s = s[1..];
    if (s.len > 0 and s[s.len - 1] == '|' and (s.len < 2 or s[s.len - 2] != '\\')) {
        s = s[0 .. s.len - 1];
    }
    var cells: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    var i: usize = 0;
    var in_code = false;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\' and i + 1 < s.len) {
            i += 1;
            continue;
        }
        if (s[i] == '`') in_code = !in_code;
        if (!in_code and s[i] == '|') {
            try cells.append(allocator, std.mem.trim(u8, s[start..i], " \t"));
            start = i + 1;
        }
    }
    try cells.append(allocator, std.mem.trim(u8, s[start..], " \t"));
    return cells.toOwnedSlice(allocator);
}

fn parseBlocks(allocator: std.mem.Allocator, lines: []const []const u8, raw_html: bool) ![]const Block {
    var blocks: std.ArrayList(Block) = .empty;
    var i: usize = 0;

    while (i < lines.len) {
        const line = lines[i];

        if (isBlank(line)) {
            i += 1;
            continue;
        }

        if (isMoreMarker(line)) {
            try blocks.append(allocator, .more_marker);
            i += 1;
            continue;
        }

        // Fenced code block
        if (matchFenceStart(line)) |fence| {
            var code: std.ArrayList(u8) = .empty;
            i += 1;
            while (i < lines.len) {
                const cl = lines[i];
                if (matchFenceStart(cl)) |cf| {
                    if (cf.ch == fence.ch and cf.len >= fence.len and std.mem.trim(u8, cf.info, " \t").len == 0) {
                        i += 1;
                        break;
                    }
                }
                const stripped = stripIndent(cl, fence.indent);
                try code.appendSlice(allocator, stripped);
                try code.append(allocator, '\n');
                i += 1;
            }
            // Extract first word of info string as language
            const lang = blk: {
                const sp = std.mem.indexOfAny(u8, fence.info, " \t");
                break :blk if (sp) |idx| fence.info[0..idx] else fence.info;
            };
            try blocks.append(allocator, .{ .code_block = .{
                .lang = lang,
                .code = try code.toOwnedSlice(allocator),
            } });
            continue;
        }

        // Indented code block (4 spaces or leading tab)
        if (std.mem.startsWith(u8, line, "    ") or std.mem.startsWith(u8, line, "\t")) {
            var code: std.ArrayList(u8) = .empty;
            while (i < lines.len) {
                const cl = lines[i];
                if (std.mem.startsWith(u8, cl, "    ")) {
                    try code.appendSlice(allocator, cl[4..]);
                    try code.append(allocator, '\n');
                    i += 1;
                } else if (std.mem.startsWith(u8, cl, "\t")) {
                    try code.appendSlice(allocator, cl[1..]);
                    try code.append(allocator, '\n');
                    i += 1;
                } else if (isBlank(cl)) {
                    // Only include blank line if followed by more indented code
                    var look = i + 1;
                    while (look < lines.len and isBlank(lines[look])) : (look += 1) {}
                    if (look < lines.len and (std.mem.startsWith(u8, lines[look], "    ") or std.mem.startsWith(u8, lines[look], "\t"))) {
                        try code.append(allocator, '\n');
                        i += 1;
                    } else break;
                } else break;
            }
            try blocks.append(allocator, .{ .code_block = .{
                .lang = "",
                .code = try code.toOwnedSlice(allocator),
            } });
            continue;
        }

        // ATX Heading
        if (matchAtxHeading(line)) |h| {
            try blocks.append(allocator, .{ .heading = .{ .level = h.level, .text = h.text } });
            i += 1;
            continue;
        }

        // Thematic break (must check before list since `- - -` starts with `- `)
        if (isThematicBreak(line)) {
            try blocks.append(allocator, .thematic_break);
            i += 1;
            continue;
        }

        // Blockquote
        if (isBlockquoteLine(line)) {
            var inner_lines: std.ArrayList([]const u8) = .empty;
            while (i < lines.len and isBlockquoteLine(lines[i])) {
                try inner_lines.append(allocator, stripBlockquotePrefix(lines[i]));
                i += 1;
            }
            const inner_blocks = try parseBlocks(allocator, inner_lines.items, raw_html);
            try blocks.append(allocator, .{ .blockquote = inner_blocks });
            continue;
        }

        // List (ordered or unordered)
        if (matchListMarker(line)) |first_marker| {
            var items: std.ArrayList(ListItem) = .empty;
            var tight = true;

            while (i < lines.len) {
                const lm = matchListMarker(lines[i]) orelse break;
                if (lm.ordered != first_marker.ordered) break;
                if (!lm.ordered and lm.bullet != first_marker.bullet) break;

                var item_lines: std.ArrayList([]const u8) = .empty;
                var first_content = lm.content;
                var task: ?bool = null;

                // GFM task list detection
                if (std.mem.startsWith(u8, first_content, "[ ] ")) {
                    task = false;
                    first_content = first_content[4..];
                } else if (std.mem.startsWith(u8, first_content, "[x] ") or std.mem.startsWith(u8, first_content, "[X] ")) {
                    task = true;
                    first_content = first_content[4..];
                }

                try item_lines.append(allocator, first_content);
                i += 1;

                while (i < lines.len) {
                    const next = lines[i];
                    if (isBlank(next)) {
                        var look = i + 1;
                        while (look < lines.len and isBlank(lines[look])) : (look += 1) {}
                        if (look < lines.len and countLeadingSpaces(lines[look]) >= lm.content_indent) {
                            try item_lines.append(allocator, "");
                            tight = false;
                            i += 1;
                            continue;
                        }
                        if (look < lines.len) {
                            if (matchListMarker(lines[look])) |next_lm| {
                                if (next_lm.ordered == first_marker.ordered and (next_lm.ordered or next_lm.bullet == first_marker.bullet)) {
                                    tight = false;
                                    i = look;
                                    break;
                                }
                            }
                        }
                        break;
                    }
                    const sp = countLeadingSpaces(next);
                    if (sp >= lm.content_indent) {
                        try item_lines.append(allocator, stripIndent(next, lm.content_indent));
                        i += 1;
                        continue;
                    }
                    if (matchListMarker(next) != null or isThematicBreak(next) or matchAtxHeading(next) != null or matchFenceStart(next) != null or isBlockquoteLine(next)) {
                        break;
                    }
                    // Lazy continuation line
                    try item_lines.append(allocator, std.mem.trimStart(u8, next, " \t"));
                    i += 1;
                }

                const sub_blocks = try parseBlocks(allocator, item_lines.items, raw_html);
                try items.append(allocator, .{ .task = task, .blocks = sub_blocks });
            }

            try blocks.append(allocator, .{ .list = .{
                .ordered = first_marker.ordered,
                .start = first_marker.start,
                .tight = tight,
                .items = try items.toOwnedSlice(allocator),
            } });
            continue;
        }

        // GFM Table: header row + delimiter row
        if (i + 1 < lines.len and std.mem.indexOfScalar(u8, line, '|') != null) {
            if (try parseTableDelimiterRow(allocator, lines[i + 1])) |aligns| {
                const headers = try splitTableRow(allocator, line);
                if (headers.len == aligns.len) {
                    i += 2;
                    var rows: std.ArrayList([]const []const u8) = .empty;
                    while (i < lines.len and !isBlank(lines[i]) and std.mem.indexOfScalar(u8, lines[i], '|') != null) {
                        if (matchFenceStart(lines[i]) != null or matchAtxHeading(lines[i]) != null) break;
                        const row = try splitTableRow(allocator, lines[i]);
                        try rows.append(allocator, row);
                        i += 1;
                    }
                    try blocks.append(allocator, .{ .table = .{
                        .headers = headers,
                        .alignments = aligns,
                        .rows = try rows.toOwnedSlice(allocator),
                    } });
                    continue;
                }
            }
        }

        // Raw HTML block (CommonMark types 1-6: preserves blank lines inside <pre>/<script>/<style>/<textarea>, <!-- -->, and paired containers)
        if (isHtmlBlockStart(line)) {
            var html: std.ArrayList(u8) = .empty;
            const kind = classifyHtmlBlock(line);
            switch (kind) {
                .comment => {
                    while (i < lines.len) {
                        const cl = lines[i];
                        try html.appendSlice(allocator, cl);
                        try html.append(allocator, '\n');
                        i += 1;
                        if (std.mem.indexOf(u8, cl, "-->") != null) break;
                    }
                },
                .raw_tag => |tag_name| {
                    const close_pat = try std.fmt.allocPrint(allocator, "</{s}>", .{tag_name});
                    while (i < lines.len) {
                        const cl = lines[i];
                        try html.appendSlice(allocator, cl);
                        try html.append(allocator, '\n');
                        i += 1;
                        if (containsIgnoreCase(cl, close_pat)) break;
                    }
                },
                .paired_container => |tag_name| {
                    var depth: i32 = 0;
                    while (i < lines.len) {
                        const cl = lines[i];
                        try html.appendSlice(allocator, cl);
                        try html.append(allocator, '\n');
                        depth += countTagDelta(cl, tag_name);
                        i += 1;
                        if (depth <= 0) break;
                    }
                },
                .until_blank => {
                    while (i < lines.len and !isBlank(lines[i])) {
                        try html.appendSlice(allocator, lines[i]);
                        try html.append(allocator, '\n');
                        i += 1;
                    }
                },
            }
            try blocks.append(allocator, .{ .html_block = try html.toOwnedSlice(allocator) });
            continue;
        }

        // Paragraph (or Setext heading)
        var para: std.ArrayList(u8) = .empty;
        var setext_level: ?u8 = null;
        while (i < lines.len) {
            const cur = lines[i];
            if (isBlank(cur) or isMoreMarker(cur)) break;
            if (para.items.len > 0) {
                if (matchSetextUnderline(cur)) |lvl| {
                    setext_level = lvl;
                    i += 1;
                    break;
                }
                if (matchAtxHeading(cur) != null or matchFenceStart(cur) != null or
                    isThematicBreak(cur) or isBlockquoteLine(cur) or matchListMarker(cur) != null or
                    isHtmlBlockStart(cur))
                {
                    break;
                }
                // Check if next line starts a table
                if (i + 1 < lines.len and std.mem.indexOfScalar(u8, cur, '|') != null) {
                    if ((try parseTableDelimiterRow(allocator, lines[i + 1])) != null) break;
                }
                try para.append(allocator, '\n');
            }
            try para.appendSlice(allocator, std.mem.trimStart(u8, cur, " \t"));
            i += 1;
        }

        const text = try para.toOwnedSlice(allocator);
        if (setext_level) |lvl| {
            try blocks.append(allocator, .{ .heading = .{ .level = lvl, .text = text } });
        } else if (text.len > 0) {
            try blocks.append(allocator, .{ .paragraph = text });
        }
    }

    return blocks.toOwnedSlice(allocator);
}

const HtmlBlockKind = union(enum) {
    comment,
    raw_tag: []const u8,
    paired_container: []const u8,
    until_blank,
};

fn classifyHtmlBlock(line: []const u8) HtmlBlockKind {
    var indent: usize = 0;
    while (indent < line.len and indent < 3 and line[indent] == ' ') : (indent += 1) {}
    const s = line[indent..];
    if (std.mem.startsWith(u8, s, "<!--")) return .comment;
    if (s.len < 2 or s[0] != '<' or s[1] == '/' or s[1] == '!') return .until_blank;

    var j: usize = 1;
    while (j < s.len and (std.ascii.isAlphanumeric(s[j]) or s[j] == '-')) : (j += 1) {}
    const tag = s[1..j];

    if (std.ascii.eqlIgnoreCase(tag, "pre") or std.ascii.eqlIgnoreCase(tag, "script") or
        std.ascii.eqlIgnoreCase(tag, "style") or std.ascii.eqlIgnoreCase(tag, "textarea"))
    {
        return .{ .raw_tag = tag };
    }

    const containers = [_][]const u8{
        "div", "section", "article", "aside", "details", "figure", "table", "form", "nav", "header", "footer", "main", "svg",
    };
    for (containers) |ct| {
        if (std.ascii.eqlIgnoreCase(tag, ct)) {
            // Only track across blank lines if not self-closing and not closed on the first line
            if (countTagDelta(s, tag) > 0) return .{ .paired_container = tag };
            return .until_blank;
        }
    }
    return .until_blank;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn countTagDelta(line: []const u8, tag: []const u8) i32 {
    var delta: i32 = 0;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        if (line[i] != '<') continue;
        const is_close = i + 1 < line.len and line[i + 1] == '/';
        const name_start = i + (if (is_close) @as(usize, 2) else @as(usize, 1));
        if (name_start + tag.len > line.len) continue;
        if (!std.ascii.eqlIgnoreCase(line[name_start .. name_start + tag.len], tag)) continue;
        const after = name_start + tag.len;
        if (after < line.len and (std.ascii.isAlphanumeric(line[after]) or line[after] == '-')) continue;
        if (is_close) {
            delta -= 1;
        } else {
            // Check for self-closing `/>` before `>`
            const gt = std.mem.indexOfScalarPos(u8, line, after, '>') orelse line.len;
            const self_close = gt > after and gt < line.len and line[gt - 1] == '/';
            if (!self_close) delta += 1;
        }
    }
    return delta;
}

fn countLeadingSpaces(line: []const u8) usize {
    var count: usize = 0;
    for (line) |ch| {
        if (ch == ' ') {
            count += 1;
        } else if (ch == '\t') {
            count += 4;
        } else break;
    }
    return count;
}

fn stripIndent(line: []const u8, max_spaces: usize) []const u8 {
    var removed: usize = 0;
    var idx: usize = 0;
    while (idx < line.len and removed < max_spaces) {
        if (line[idx] == ' ') {
            removed += 1;
            idx += 1;
        } else if (line[idx] == '\t') {
            removed += 4;
            idx += 1;
        } else break;
    }
    return line[idx..];
}

const HtmlRenderer = struct {
    allocator: std.mem.Allocator,
    opts: Options,
    link_defs: *const std.StringHashMapUnmanaged(LinkDef),
    footnotes: *const std.StringArrayHashMapUnmanaged(FootnoteDef),
    toc: std.ArrayList(TocEntry) = .empty,
    heading_id_counts: std.StringHashMapUnmanaged(usize) = .empty,
    used_footnotes: std.ArrayList([]const u8) = .empty,
    used_footnote_map: std.StringHashMapUnmanaged(usize) = .empty,

    fn nextHeadingId(self: *HtmlRenderer, text: []const u8) ![]const u8 {
        const base = try slug.slugify(self.allocator, text);
        const gop = try self.heading_id_counts.getOrPut(self.allocator, base);
        if (!gop.found_existing) {
            gop.value_ptr.* = 1;
            return base;
        }
        gop.value_ptr.* += 1;
        return std.fmt.allocPrint(self.allocator, "{s}-{d}", .{ base, gop.value_ptr.* });
    }

    fn getFootnoteOrder(self: *HtmlRenderer, id: []const u8) !?usize {
        if (!self.footnotes.contains(id)) return null;
        if (self.used_footnote_map.get(id)) |ord| return ord;
        const ord = self.used_footnotes.items.len + 1;
        try self.used_footnotes.append(self.allocator, id);
        try self.used_footnote_map.put(self.allocator, id, ord);
        return ord;
    }

    fn renderBlock(self: *HtmlRenderer, block: Block, out: *std.ArrayList(u8), plain: *std.ArrayList(u8)) anyerror!void {
        switch (block) {
            .more_marker => {},
            .thematic_break => try out.appendSlice(self.allocator, "<hr>\n"),
            .heading => |h| {
                var heading_html: std.ArrayList(u8) = .empty;
                var heading_plain: std.ArrayList(u8) = .empty;
                try self.renderInline(h.text, &heading_html, &heading_plain);
                const plain_str = std.mem.trim(u8, heading_plain.items, " \t\r\n");
                const id = try self.nextHeadingId(plain_str);
                try self.toc.append(self.allocator, .{
                    .level = h.level,
                    .id = id,
                    .text = try self.allocator.dupe(u8, plain_str),
                });
                try out.print(self.allocator, "<h{d} id=\"{s}\">", .{ h.level, id });
                try out.appendSlice(self.allocator, heading_html.items);
                try out.print(self.allocator, "</h{d}>\n", .{h.level});
                try plain.appendSlice(self.allocator, plain_str);
                try plain.append(self.allocator, ' ');
            },
            .paragraph => |text| {
                try out.appendSlice(self.allocator, "<p>");
                try self.renderInline(text, out, plain);
                try out.appendSlice(self.allocator, "</p>\n");
                try plain.append(self.allocator, ' ');
            },
            .code_block => |cb| {
                if (cb.lang.len > 0) {
                    try out.appendSlice(self.allocator, "<pre><code class=\"language-");
                    try template_engine.appendEscapedHtml(out, self.allocator, cb.lang);
                    try out.appendSlice(self.allocator, "\">");
                } else {
                    try out.appendSlice(self.allocator, "<pre><code>");
                }
                if (self.opts.highlight_code and cb.lang.len > 0) {
                    const hl = try highlighter.highlight(self.allocator, cb.code, cb.lang);
                    try out.appendSlice(self.allocator, hl);
                } else {
                    try template_engine.appendEscapedHtml(out, self.allocator, cb.code);
                }
                try out.appendSlice(self.allocator, "</code></pre>\n");
                try plain.appendSlice(self.allocator, cb.code);
                try plain.append(self.allocator, ' ');
            },
            .blockquote => |inner| {
                try out.appendSlice(self.allocator, "<blockquote>\n");
                for (inner) |b| try self.renderBlock(b, out, plain);
                try out.appendSlice(self.allocator, "</blockquote>\n");
            },
            .list => |lb| {
                if (lb.ordered) {
                    if (lb.start != 1) {
                        try out.print(self.allocator, "<ol start=\"{d}\">\n", .{lb.start});
                    } else {
                        try out.appendSlice(self.allocator, "<ol>\n");
                    }
                } else {
                    try out.appendSlice(self.allocator, "<ul>\n");
                }
                for (lb.items) |item| {
                    if (item.task != null) {
                        try out.appendSlice(self.allocator, "<li class=\"task-list-item\">");
                    } else {
                        try out.appendSlice(self.allocator, "<li>");
                    }
                    const checkbox: []const u8 = if (item.task) |checked|
                        (if (checked) "<input type=\"checkbox\" disabled checked> " else "<input type=\"checkbox\" disabled> ")
                    else
                        "";

                    if (lb.tight and item.blocks.len == 1 and item.blocks[0] == .paragraph) {
                        try out.appendSlice(self.allocator, checkbox);
                        try self.renderInline(item.blocks[0].paragraph, out, plain);
                        try plain.append(self.allocator, ' ');
                    } else if (lb.tight and item.blocks.len >= 1 and item.blocks[0] == .paragraph) {
                        try out.appendSlice(self.allocator, checkbox);
                        try self.renderInline(item.blocks[0].paragraph, out, plain);
                        try plain.append(self.allocator, ' ');
                        try out.append(self.allocator, '\n');
                        for (item.blocks[1..]) |sb| try self.renderBlock(sb, out, plain);
                    } else {
                        if (checkbox.len > 0) try out.appendSlice(self.allocator, checkbox);
                        for (item.blocks) |sb| try self.renderBlock(sb, out, plain);
                    }
                    try out.appendSlice(self.allocator, "</li>\n");
                }
                try out.appendSlice(self.allocator, if (lb.ordered) "</ol>\n" else "</ul>\n");
            },
            .table => |tb| {
                try out.appendSlice(self.allocator, "<table>\n<thead>\n<tr>\n");
                for (tb.headers, 0..) |cell, col_idx| {
                    try out.appendSlice(self.allocator, "<th");
                    try appendAlignAttr(out, self.allocator, if (col_idx < tb.alignments.len) tb.alignments[col_idx] else .none);
                    try out.append(self.allocator, '>');
                    try self.renderInline(cell, out, plain);
                    try out.appendSlice(self.allocator, "</th>\n");
                    try plain.append(self.allocator, ' ');
                }
                try out.appendSlice(self.allocator, "</tr>\n</thead>\n");
                if (tb.rows.len > 0) {
                    try out.appendSlice(self.allocator, "<tbody>\n");
                    for (tb.rows) |row| {
                        try out.appendSlice(self.allocator, "<tr>\n");
                        for (0..tb.headers.len) |col_idx| {
                            const cell = if (col_idx < row.len) row[col_idx] else "";
                            try out.appendSlice(self.allocator, "<td");
                            try appendAlignAttr(out, self.allocator, if (col_idx < tb.alignments.len) tb.alignments[col_idx] else .none);
                            try out.append(self.allocator, '>');
                            try self.renderInline(cell, out, plain);
                            try out.appendSlice(self.allocator, "</td>\n");
                            try plain.append(self.allocator, ' ');
                        }
                        try out.appendSlice(self.allocator, "</tr>\n");
                    }
                    try out.appendSlice(self.allocator, "</tbody>\n");
                }
                try out.appendSlice(self.allocator, "</table>\n");
            },
            .html_block => |raw| {
                if (self.opts.raw_html) {
                    try out.appendSlice(self.allocator, raw);
                } else {
                    try template_engine.appendEscapedHtml(out, self.allocator, raw);
                }
                // Extract visible text from HTML blocks (e.g. expanded shortcodes) into plain text
                var in_tag = false;
                for (raw) |ch| {
                    if (ch == '<') {
                        in_tag = true;
                        try plain.append(self.allocator, ' ');
                    } else if (ch == '>') {
                        in_tag = false;
                    } else if (!in_tag) {
                        try plain.append(self.allocator, ch);
                    }
                }
                try plain.append(self.allocator, ' ');
            },
        }
    }

    fn renderInline(self: *HtmlRenderer, text: []const u8, out: *std.ArrayList(u8), plain: *std.ArrayList(u8)) anyerror!void {
        var i: usize = 0;
        while (i < text.len) {
            const ch = text[i];

            // Backslash escape
            if (ch == '\\' and i + 1 < text.len) {
                if (text[i + 1] == '\n') {
                    try out.appendSlice(self.allocator, "<br>\n");
                    try plain.append(self.allocator, ' ');
                    i += 2;
                    continue;
                }
                if (isAsciiPunct(text[i + 1])) {
                    try template_engine.appendEscapedHtml(out, self.allocator, text[i + 1 .. i + 2]);
                    try plain.append(self.allocator, text[i + 1]);
                    i += 2;
                    continue;
                }
            }

            // Hard line break (2+ spaces before \n)
            if (ch == ' ' and i + 2 < text.len) {
                var j = i;
                while (j < text.len and text[j] == ' ') : (j += 1) {}
                if (j - i >= 2 and j < text.len and text[j] == '\n') {
                    try out.appendSlice(self.allocator, "<br>\n");
                    try plain.append(self.allocator, ' ');
                    i = j + 1;
                    continue;
                }
            }
            if (ch == '\n') {
                try out.append(self.allocator, '\n');
                try plain.append(self.allocator, ' ');
                i += 1;
                continue;
            }

            // Inline code span
            if (ch == '`') {
                var ticks: usize = 0;
                while (i + ticks < text.len and text[i + ticks] == '`') : (ticks += 1) {}
                if (findClosingTicks(text, i + ticks, ticks)) |close_pos| {
                    var code = text[i + ticks .. close_pos];
                    if (code.len >= 2 and code[0] == ' ' and code[code.len - 1] == ' ' and
                        std.mem.trim(u8, code, " ").len > 0)
                    {
                        code = code[1 .. code.len - 1];
                    }
                    try out.appendSlice(self.allocator, "<code>");
                    try template_engine.appendEscapedHtml(out, self.allocator, code);
                    try out.appendSlice(self.allocator, "</code>");
                    try plain.appendSlice(self.allocator, code);
                    i = close_pos + ticks;
                    continue;
                }
                try out.appendSlice(self.allocator, text[i .. i + ticks]);
                try plain.appendSlice(self.allocator, text[i .. i + ticks]);
                i += ticks;
                continue;
            }

            // Image: ![alt](url "title") or ![alt][ref]
            if (ch == '!' and i + 1 < text.len and text[i + 1] == '[') {
                if (try self.tryRenderLinkOrImage(text, i + 1, true, out, plain)) |next_i| {
                    i = next_i;
                    continue;
                }
            }

            // Footnote reference: [^id]
            if (ch == '[' and i + 1 < text.len and text[i + 1] == '^') {
                if (std.mem.indexOfScalarPos(u8, text, i + 2, ']')) |close| {
                    const fn_id = text[i + 2 .. close];
                    if (fn_id.len > 0 and std.mem.indexOfAny(u8, fn_id, " \t\n") == null) {
                        if (try self.getFootnoteOrder(fn_id)) |ord| {
                            try out.print(self.allocator, "<sup id=\"fnref-{d}\"><a href=\"#fn-{d}\" class=\"footnote-ref\">{d}</a></sup>", .{ ord, ord, ord });
                            i = close + 1;
                            continue;
                        }
                    }
                }
            }

            // Link: [text](url "title") or [text][ref]
            if (ch == '[') {
                if (try self.tryRenderLinkOrImage(text, i, false, out, plain)) |next_i| {
                    i = next_i;
                    continue;
                }
            }

            // Strikethrough: ~~text~~
            if (ch == '~' and i + 1 < text.len and text[i + 1] == '~') {
                if (std.mem.indexOfPos(u8, text, i + 2, "~~")) |close| {
                    if (close > i + 2) {
                        try out.appendSlice(self.allocator, "<del>");
                        try self.renderInline(text[i + 2 .. close], out, plain);
                        try out.appendSlice(self.allocator, "</del>");
                        i = close + 2;
                        continue;
                    }
                }
            }

            // Emphasis / Strong: ***, **, *, ___, __, _
            if (ch == '*' or ch == '_') {
                // Intraword underscores should not trigger emphasis (CommonMark 6.2)
                const prev_alnum = i > 0 and std.ascii.isAlphanumeric(text[i - 1]);
                if (!(ch == '_' and prev_alnum)) {
                    var count: usize = 0;
                    while (i + count < text.len and text[i + count] == ch and count < 3) : (count += 1) {}
                    if (findClosingDelim(text, i + count, ch, count)) |close| {
                        const inner = text[i + count .. close];
                        if (count == 3) {
                            try out.appendSlice(self.allocator, "<em><strong>");
                            try self.renderInline(inner, out, plain);
                            try out.appendSlice(self.allocator, "</strong></em>");
                        } else if (count == 2) {
                            try out.appendSlice(self.allocator, "<strong>");
                            try self.renderInline(inner, out, plain);
                            try out.appendSlice(self.allocator, "</strong>");
                        } else {
                            try out.appendSlice(self.allocator, "<em>");
                            try self.renderInline(inner, out, plain);
                            try out.appendSlice(self.allocator, "</em>");
                        }
                        i = close + count;
                        continue;
                    }
                }
            }

            // Autolinks (<https://...>, <email@host>) or inline raw HTML
            if (ch == '<') {
                if (std.mem.indexOfScalarPos(u8, text, i + 1, '>')) |gt| {
                    const inner = text[i + 1 .. gt];
                    if (isUriAutolink(inner)) {
                        try out.appendSlice(self.allocator, "<a href=\"");
                        try template_engine.appendEscapedHtml(out, self.allocator, inner);
                        try out.appendSlice(self.allocator, "\">");
                        try template_engine.appendEscapedHtml(out, self.allocator, inner);
                        try out.appendSlice(self.allocator, "</a>");
                        try plain.appendSlice(self.allocator, inner);
                        i = gt + 1;
                        continue;
                    }
                    if (isEmailAutolink(inner)) {
                        try out.appendSlice(self.allocator, "<a href=\"mailto:");
                        try template_engine.appendEscapedHtml(out, self.allocator, inner);
                        try out.appendSlice(self.allocator, "\">");
                        try template_engine.appendEscapedHtml(out, self.allocator, inner);
                        try out.appendSlice(self.allocator, "</a>");
                        try plain.appendSlice(self.allocator, inner);
                        i = gt + 1;
                        continue;
                    }
                    if (self.opts.raw_html and looksLikeInlineHtmlTag(inner)) {
                        try out.appendSlice(self.allocator, text[i .. gt + 1]);
                        i = gt + 1;
                        continue;
                    }
                }
            }

            // GFM bare URL autolink (http:// or https://)
            if ((std.mem.startsWith(u8, text[i..], "https://") or std.mem.startsWith(u8, text[i..], "http://")) and
                (i == 0 or !std.ascii.isAlphanumeric(text[i - 1])))
            {
                var end = i;
                while (end < text.len and !std.ascii.isWhitespace(text[end]) and text[end] != '<' and text[end] != '>') : (end += 1) {}
                // Trim trailing sentence punctuation
                while (end > i and (text[end - 1] == '.' or text[end - 1] == ',' or text[end - 1] == ';' or text[end - 1] == ':' or text[end - 1] == '!' or text[end - 1] == '?' or text[end - 1] == ')')) : (end -= 1) {}
                const url = text[i..end];
                if (url.len > 8) {
                    try out.appendSlice(self.allocator, "<a href=\"");
                    try template_engine.appendEscapedHtml(out, self.allocator, url);
                    try out.appendSlice(self.allocator, "\">");
                    try template_engine.appendEscapedHtml(out, self.allocator, url);
                    try out.appendSlice(self.allocator, "</a>");
                    try plain.appendSlice(self.allocator, url);
                    i = end;
                    continue;
                }
            }

            // HTML entity passthrough: &name; or &#123; or &#x1F;
            if (ch == '&') {
                if (matchHtmlEntity(text[i..])) |elen| {
                    try out.appendSlice(self.allocator, text[i .. i + elen]);
                    try plain.appendSlice(self.allocator, text[i .. i + elen]);
                    i += elen;
                    continue;
                }
            }

            // Regular character (HTML-escaped)
            try template_engine.appendEscapedHtml(out, self.allocator, text[i .. i + 1]);
            try plain.append(self.allocator, ch);
            i += 1;
        }
    }

    fn tryRenderLinkOrImage(
        self: *HtmlRenderer,
        text: []const u8,
        bracket_pos: usize,
        is_image: bool,
        out: *std.ArrayList(u8),
        plain: *std.ArrayList(u8),
    ) !?usize {
        const close_bracket = findMatchingBracket(text, bracket_pos) orelse return null;
        const label = text[bracket_pos + 1 .. close_bracket];
        const after = close_bracket + 1;

        var url: []const u8 = "";
        var title: []const u8 = "";
        var end_pos: usize = 0;

        if (after < text.len and text[after] == '(') {
            const parsed = parseInlineDest(text, after) orelse return null;
            url = parsed.url;
            title = parsed.title;
            end_pos = parsed.end_pos;
        } else if (after < text.len and text[after] == '[') {
            const ref_close = std.mem.indexOfScalarPos(u8, text, after + 1, ']') orelse return null;
            const ref_raw = if (ref_close == after + 1) label else text[after + 1 .. ref_close];
            const key = try normalizeRefLabel(self.allocator, ref_raw);
            const def = self.link_defs.get(key) orelse return null;
            url = def.url;
            title = def.title;
            end_pos = ref_close + 1;
        } else {
            // Shortcut reference link [label]
            const key = try normalizeRefLabel(self.allocator, label);
            const def = self.link_defs.get(key) orelse return null;
            url = def.url;
            title = def.title;
            end_pos = after;
        }

        if (is_image) {
            var alt_plain: std.ArrayList(u8) = .empty;
            var alt_dummy: std.ArrayList(u8) = .empty;
            try self.renderInline(label, &alt_dummy, &alt_plain);

            try out.appendSlice(self.allocator, "<img src=\"");
            try template_engine.appendEscapedHtml(out, self.allocator, url);
            try out.appendSlice(self.allocator, "\" alt=\"");
            try template_engine.appendEscapedHtml(out, self.allocator, alt_plain.items);
            try out.append(self.allocator, '"');
            if (title.len > 0) {
                try out.appendSlice(self.allocator, " title=\"");
                try template_engine.appendEscapedHtml(out, self.allocator, title);
                try out.append(self.allocator, '"');
            }
            try out.appendSlice(self.allocator, " loading=\"lazy\">");
            try plain.appendSlice(self.allocator, alt_plain.items);
        } else {
            try out.appendSlice(self.allocator, "<a href=\"");
            try template_engine.appendEscapedHtml(out, self.allocator, url);
            try out.append(self.allocator, '"');
            if (title.len > 0) {
                try out.appendSlice(self.allocator, " title=\"");
                try template_engine.appendEscapedHtml(out, self.allocator, title);
                try out.append(self.allocator, '"');
            }
            try out.append(self.allocator, '>');
            try self.renderInline(label, out, plain);
            try out.appendSlice(self.allocator, "</a>");
        }
        return end_pos;
    }
};

fn appendAlignAttr(out: *std.ArrayList(u8), allocator: std.mem.Allocator, a: Alignment) !void {
    switch (a) {
        .none => {},
        .left => try out.appendSlice(allocator, " style=\"text-align:left\""),
        .center => try out.appendSlice(allocator, " style=\"text-align:center\""),
        .right => try out.appendSlice(allocator, " style=\"text-align:right\""),
    }
}

fn findClosingTicks(text: []const u8, start: usize, count: usize) ?usize {
    var i = start;
    while (i < text.len) : (i += 1) {
        if (text[i] == '`') {
            var c: usize = 0;
            while (i + c < text.len and text[i + c] == '`') : (c += 1) {}
            if (c == count) return i;
            i += c - 1;
        }
    }
    return null;
}

fn findClosingDelim(text: []const u8, start: usize, delim: u8, count: usize) ?usize {
    if (start >= text.len or std.ascii.isWhitespace(text[start])) return null;
    var i = start;
    var inner_depth: usize = 0;
    while (i + count <= text.len) : (i += 1) {
        if (text[i] == '\\') {
            i += 1;
            continue;
        }
        if (text[i] == '`') {
            var t: usize = 0;
            while (i + t < text.len and text[i + t] == '`') : (t += 1) {}
            if (findClosingTicks(text, i + t, t)) |close| {
                i = close + t - 1;
                continue;
            }
        }
        if (text[i] == delim) {
            var run: usize = 0;
            while (i + run < text.len and text[i + run] == delim) : (run += 1) {}
            const prev_ws = i == start or std.ascii.isWhitespace(text[i - 1]);
            const next_ws = i + run >= text.len or std.ascii.isWhitespace(text[i + run]);
            const prev_alnum = i > start and std.ascii.isAlphanumeric(text[i - 1]);
            const next_alnum = i + run < text.len and std.ascii.isAlphanumeric(text[i + run]);

            // Intraword underscore is neither opener nor closer (CommonMark 6.2)
            if (delim == '_' and prev_alnum and next_alnum) {
                i += run - 1;
                continue;
            }

            // Can close if right-flanking (not preceded by whitespace)
            const can_close = !prev_ws and (delim == '*' or !next_alnum);
            // Can open if left-flanking (not followed by whitespace)
            const can_open = !next_ws and (delim == '*' or !prev_alnum);

            if (run == count) {
                if (can_close) {
                    if (inner_depth == 0) return i;
                    inner_depth -= 1;
                } else if (can_open) {
                    inner_depth += 1;
                }
            } else if (run > count and can_close and inner_depth == 0) {
                // Allow closing e.g. `***bold italic***` or `**bold *italic***`
                return i + (run - count);
            }
            i += run - 1;
        }
    }
    return null;
}

fn findMatchingBracket(text: []const u8, open_pos: usize) ?usize {
    var depth: usize = 0;
    var i = open_pos;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\\') {
            i += 1;
            continue;
        }
        if (text[i] == '`') {
            var t: usize = 0;
            while (i + t < text.len and text[i + t] == '`') : (t += 1) {}
            if (findClosingTicks(text, i + t, t)) |c| {
                i = c + t - 1;
                continue;
            }
        }
        if (text[i] == '[') {
            depth += 1;
        } else if (text[i] == ']') {
            depth -= 1;
            if (depth == 0) return i;
        }
    }
    return null;
}

fn parseInlineDest(text: []const u8, lparen: usize) ?struct { url: []const u8, title: []const u8, end_pos: usize } {
    var i = lparen + 1;
    while (i < text.len and std.ascii.isWhitespace(text[i])) : (i += 1) {}
    if (i >= text.len) return null;
    if (text[i] == ')') return .{ .url = "", .title = "", .end_pos = i + 1 };

    var url: []const u8 = "";
    if (text[i] == '<') {
        const gt = std.mem.indexOfScalarPos(u8, text, i + 1, '>') orelse return null;
        url = text[i + 1 .. gt];
        i = gt + 1;
    } else {
        const u_start = i;
        var paren_depth: usize = 0;
        while (i < text.len) : (i += 1) {
            if (text[i] == '\\' and i + 1 < text.len) {
                i += 1;
                continue;
            }
            if (std.ascii.isWhitespace(text[i])) break;
            if (text[i] == '(') {
                paren_depth += 1;
            } else if (text[i] == ')') {
                if (paren_depth == 0) break;
                paren_depth -= 1;
            }
        }
        url = text[u_start..i];
    }

    while (i < text.len and std.ascii.isWhitespace(text[i])) : (i += 1) {}
    var title: []const u8 = "";
    if (i < text.len and (text[i] == '"' or text[i] == '\'')) {
        const q = text[i];
        i += 1;
        const t_start = i;
        while (i < text.len and text[i] != q) : (i += 1) {
            if (text[i] == '\\' and i + 1 < text.len) i += 1;
        }
        if (i >= text.len) return null;
        title = text[t_start..i];
        i += 1;
        while (i < text.len and std.ascii.isWhitespace(text[i])) : (i += 1) {}
    }

    if (i >= text.len or text[i] != ')') return null;
    return .{ .url = url, .title = title, .end_pos = i + 1 };
}

fn isAsciiPunct(c: u8) bool {
    return switch (c) {
        '!', '"', '#', '$', '%', '&', '\'', '(', ')', '*', '+', ',', '-', '.', '/',
        ':', ';', '<', '=', '>', '?', '@', '[', '\\', ']', '^', '_', '`', '{', '|', '}', '~',
        => true,
        else => false,
    };
}

fn isUriAutolink(s: []const u8) bool {
    const colon = std.mem.indexOfScalar(u8, s, ':') orelse return false;
    if (colon < 2 or colon > 32) return false;
    if (!std.ascii.isAlphabetic(s[0])) return false;
    for (s[0..colon]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '+' and c != '.' and c != '-') return false;
    }
    for (s[colon + 1 ..]) |c| {
        if (std.ascii.isWhitespace(c) or c == '<' or c == '>') return false;
    }
    return colon + 1 < s.len;
}

fn isEmailAutolink(s: []const u8) bool {
    const at = std.mem.indexOfScalar(u8, s, '@') orelse return false;
    if (at == 0 or at + 3 >= s.len) return false;
    if (std.mem.indexOfAny(u8, s, " \t\n<>") != null) return false;
    return std.mem.indexOfScalar(u8, s[at + 1 ..], '.') != null;
}

fn looksLikeInlineHtmlTag(inner: []const u8) bool {
    if (inner.len == 0) return false;
    if (std.mem.startsWith(u8, inner, "!--")) return true;
    var i: usize = 0;
    if (inner[0] == '/') i = 1;
    if (i >= inner.len or !std.ascii.isAlphabetic(inner[i])) return false;
    while (i < inner.len and (std.ascii.isAlphanumeric(inner[i]) or inner[i] == '-')) : (i += 1) {}
    return i == inner.len or inner[i] == ' ' or inner[i] == '/' or inner[i] == '\t';
}

fn matchHtmlEntity(s: []const u8) ?usize {
    if (s.len < 3 or s[0] != '&') return null;
    const semi = std.mem.indexOfScalar(u8, s[1..@min(s.len, 16)], ';') orelse return null;
    if (semi == 0) return null;
    const body = s[1 .. 1 + semi];
    if (body[0] == '#') {
        if (body.len < 2) return null;
        if (body[1] == 'x' or body[1] == 'X') {
            if (body.len < 3) return null;
            for (body[2..]) |c| if (!std.ascii.isHex(c)) return null;
            return semi + 2;
        }
        for (body[1..]) |c| if (!std.ascii.isDigit(c)) return null;
        return semi + 2;
    }
    for (body) |c| if (!std.ascii.isAlphanumeric(c)) return null;
    return semi + 2;
}

fn collapseSpaces(allocator: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var in_ws = true;
    for (text) |ch| {
        if (std.ascii.isWhitespace(ch)) {
            if (!in_ws) {
                try out.append(allocator, ' ');
                in_ws = true;
            }
        } else {
            in_ws = false;
            try out.append(allocator, ch);
        }
    }
    while (out.items.len > 0 and out.items[out.items.len - 1] == ' ') out.items.len -= 1;
    return out.toOwnedSlice(allocator);
}

fn countWords(plain: []const u8) usize {
    var count: usize = 0;
    var in_word = false;
    for (plain) |ch| {
        if (std.ascii.isWhitespace(ch)) {
            in_word = false;
        } else {
            if (!in_word) count += 1;
            in_word = true;
        }
    }
    return count;
}

fn makeAutoSummaryHtml(allocator: std.mem.Allocator, plain: []const u8, max_len: usize) ![]const u8 {
    if (plain.len == 0) return allocator.dupe(u8, "");
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(allocator, "<p>");
    if (plain.len <= max_len) {
        try template_engine.appendEscapedHtml(&out, allocator, plain);
    } else {
        var cut = max_len;
        while (cut > 0 and (plain[cut] & 0xC0) == 0x80) : (cut -= 1) {}
        while (cut > max_len / 2 and plain[cut] != ' ') : (cut -= 1) {}
        try template_engine.appendEscapedHtml(&out, allocator, std.mem.trimEnd(u8, plain[0..cut], " \t"));
        try out.appendSlice(allocator, "...");
    }
    try out.appendSlice(allocator, "</p>");
    return out.toOwnedSlice(allocator);
}

test "markdown headings, TOC deduplication, nested lists, task lists, tables, footnotes, more split" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const md =
        \\# Overview
        \\
        \\Intro paragraph with **bold**, *italic*, ~~strike~~, `code`, and a footnote[^1].
        \\
        \\<!--more-->
        \\
        \\## Setup
        \\
        \\- [x] Install Zig
        \\- [ ] Build site
        \\  - Nested bullet
        \\
        \\## Setup
        \\
        \\> Outer quote
        \\> > Nested quote
        \\
        \\| Feature | Status | Score |
        \\| :--- | :---: | ---: |
        \\| Tables | Ready | 100 |
        \\
        \\```zig
        \\const answer: u32 = 42;
        \\```
        \\
        \\Visit https://cairn.dev for more or [the docs][docs].
        \\
        \\[docs]: https://cairn.dev/docs "Cairn Docs"
        \\[^1]: Footnote detail with *emphasis*.
    ;

    const res = try render(a, md, .{});

    // TOC & deduplicated heading IDs
    try std.testing.expectEqual(@as(usize, 3), res.toc.len);
    try std.testing.expectEqualStrings("overview", res.toc[0].id);
    try std.testing.expectEqualStrings("setup", res.toc[1].id);
    try std.testing.expectEqualStrings("setup-2", res.toc[2].id);

    // Summary stopped at <!--more-->
    try std.testing.expect(std.mem.indexOf(u8, res.summary_html, "Intro paragraph") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.summary_html, "Install Zig") == null);

    // Inline formatting, task list, nested blockquote, GFM table, code highlight, footnotes, ref link, autolink
    try std.testing.expect(std.mem.indexOf(u8, res.html, "<strong>bold</strong>") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.html, "<em>italic</em>") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.html, "<del>strike</del>") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.html, "<input type=\"checkbox\" disabled checked> Install Zig") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.html, "<ul>\n<li>Nested bullet</li>\n</ul>") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.html, "<blockquote>\n<p>Outer quote</p>\n<blockquote>\n<p>Nested quote</p>\n</blockquote>\n</blockquote>") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.html, "<th style=\"text-align:center\">Status</th>") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.html, "<td style=\"text-align:right\">100</td>") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.html, "<span class=\"hl-keyword\">const</span>") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.html, "href=\"#fn-1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.html, "<li id=\"fn-1\">Footnote detail with <em>emphasis</em>.") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.html, "<a href=\"https://cairn.dev/docs\" title=\"Cairn Docs\">the docs</a>") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.html, "<a href=\"https://cairn.dev\">https://cairn.dev</a>") != null);

    // Full-text plain extraction contains body text past <!--more-->
    try std.testing.expect(std.mem.indexOf(u8, res.plain_text, "Nested bullet") != null);
    try std.testing.expect(res.word_count >= 15);
}

test "markdown multiline HTML blocks with blank lines and nested emphasis" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const md =
        \\<div class="box">
        \\  <p>First block</p>
        \\
        \\  <p>Second block after blank line</p>
        \\</div>
        \\
        \\<pre>
        \\line 1
        \\
        \\line 2
        \\</pre>
        \\
        \\<!--
        \\multiline
        \\
        \\comment
        \\-->
        \\
        \\Nested *outer *inner* outer*, mixed **_both_**, and snake_case_ident.
    ;

    const res = try render(a, md, .{});
    try std.testing.expect(std.mem.indexOf(u8, res.html, "<div class=\"box\">\n  <p>First block</p>\n\n  <p>Second block after blank line</p>\n</div>") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.html, "<pre>\nline 1\n\nline 2\n</pre>") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.html, "<!--\nmultiline\n\ncomment\n-->") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.html, "<em>outer <em>inner</em> outer</em>") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.html, "<strong><em>both</em></strong>") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.html, "snake_case_ident") != null);
}
