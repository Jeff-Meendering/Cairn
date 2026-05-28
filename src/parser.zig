const std = @import("std");
const model = @import("model.zig");
const slug = @import("slug.zig");
const paths = @import("paths.zig");
const Diagnostics = @import("diagnostics.zig").Diagnostics;

const Frontmatter = struct {
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    slug_value: ?[]const u8 = null,
    draft: bool = false,
    private: bool = false,
    publish_false: bool = false,
    tags: std.ArrayList([]const u8) = .empty,
    date: ?model.Date = null,
    weight: ?i32 = null,
};

pub fn parseNote(allocator: std.mem.Allocator, path: []const u8, source: []const u8, diagnostics: *Diagnostics) !model.Note {
    var fm = Frontmatter{};
    const body_info = try parseFrontmatter(allocator, source, &fm);
    const body = source[body_info.offset..];

    var note = model.Note{
        .path = try allocator.dupe(u8, path),
        .stem = try allocator.dupe(u8, std.fs.path.stem(path)),
        .folder = try allocator.dupe(u8, paths.dirname(path)),
        .source = source,
        .body = body,
        .body_start_line = body_info.line,
        .title = undefined,
        .description = fm.description,
        .slug_base = undefined,
        .published = !(fm.draft or fm.private or fm.publish_false),
        .unpublished_reason = null,
        .content_hash = std.hash.Wyhash.hash(0, source),
        .tags = fm.tags,
        .date = fm.date,
        .weight = fm.weight,
    };

    if (!note.published) {
        note.unpublished_reason = if (fm.draft) "draft: true" else if (fm.private) "private: true" else "publish: false";
    }

    note.title = if (fm.title) |t| t else try findFirstHeading(allocator, body) orelse try allocator.dupe(u8, note.stem);
    note.slug_base = if (fm.slug_value) |s| try slug.slugify(allocator, s) else try slug.slugify(allocator, note.title);

    // Compute word count and reading time
    note.word_count = countWords(body);
    note.reading_time_minutes = if (note.word_count == 0) 0 else (note.word_count + 229) / 230;

    // Detect math and code blocks for conditional script loading
    note.has_math = std.mem.indexOf(u8, body, "$$") != null or std.mem.indexOf(u8, body, "$`") != null or hasDollarMath(body);
    note.has_code_blocks = std.mem.indexOf(u8, body, "```") != null;

    try scanBody(allocator, &note, diagnostics);
    return note;
}

const BodyInfo = struct { offset: usize, line: usize };

fn parseFrontmatter(allocator: std.mem.Allocator, source: []const u8, fm: *Frontmatter) !BodyInfo {
    if (!std.mem.startsWith(u8, source, "---\n") and !std.mem.startsWith(u8, source, "---\r\n"))
        return .{ .offset = 0, .line = 1 };

    var offset: usize = if (std.mem.startsWith(u8, source, "---\r\n")) 5 else 4;
    var line_number: usize = 2;
    var active_list: ?[]const u8 = null;

    while (offset < source.len) {
        const line_start = offset;
        const nl = std.mem.indexOfScalarPos(u8, source, line_start, '\n');
        const line_end = nl orelse source.len;
        const raw_line = std.mem.trimEnd(u8, source[line_start..line_end], "\r");
        offset = if (nl) |idx| idx + 1 else source.len;

        if (std.mem.eql(u8, std.mem.trim(u8, raw_line, " \t"), "---"))
            return .{ .offset = offset, .line = line_number + 1 };

        const trimmed = std.mem.trim(u8, raw_line, " \t");
        if (active_list) |key| {
            if (std.mem.startsWith(u8, trimmed, "- ")) {
                if (std.mem.eql(u8, key, "tags")) try addTag(allocator, &fm.tags, trimmed[2..]);
                line_number += 1;
                continue;
            }
            active_list = null;
        }

        if (std.mem.indexOfScalar(u8, trimmed, ':')) |colon| {
            const key = std.mem.trim(u8, trimmed[0..colon], " \t");
            const value = std.mem.trim(u8, trimmed[colon + 1 ..], " \t");
            if (value.len == 0) active_list = key;
            if (std.mem.eql(u8, key, "title")) {
                fm.title = try cleanScalar(allocator, value);
            } else if (std.mem.eql(u8, key, "description")) {
                fm.description = try cleanScalar(allocator, value);
            } else if (std.mem.eql(u8, key, "slug")) {
                fm.slug_value = try cleanScalar(allocator, value);
            } else if (std.mem.eql(u8, key, "draft")) {
                fm.draft = parseBool(value);
            } else if (std.mem.eql(u8, key, "private")) {
                fm.private = parseBool(value);
            } else if (std.mem.eql(u8, key, "publish")) {
                fm.publish_false = !parseBool(value);
            } else if (std.mem.eql(u8, key, "tags")) {
                try parseTagsValue(allocator, value, &fm.tags);
            } else if (std.mem.eql(u8, key, "date")) {
                fm.date = parseDate(value);
            } else if (std.mem.eql(u8, key, "weight") or std.mem.eql(u8, key, "order")) {
                fm.weight = std.fmt.parseInt(i32, std.mem.trim(u8, value, " \t\r\n\"'"), 10) catch null;
            }
        }
        line_number += 1;
    }
    return .{ .offset = 0, .line = 1 };
}

fn parseDate(raw: []const u8) ?model.Date {
    const v = std.mem.trim(u8, raw, " \t\r\n\"'");
    if (v.len < 10) return null;
    const year = std.fmt.parseInt(u16, v[0..4], 10) catch return null;
    if (v[4] != '-') return null;
    const month = std.fmt.parseInt(u8, v[5..7], 10) catch return null;
    if (v[7] != '-') return null;
    const day = std.fmt.parseInt(u8, v[8..10], 10) catch return null;
    if (month < 1 or month > 12 or day < 1 or day > daysInMonth(year, month)) return null;
    return .{ .year = year, .month = month, .day = day };
}

fn daysInMonth(year: u16, month: u8) u8 {
    return switch (month) {
        1, 3, 5, 7, 8, 10, 12 => 31,
        4, 6, 9, 11 => 30,
        2 => if (isLeapYear(year)) 29 else 28,
        else => 0,
    };
}

fn isLeapYear(year: u16) bool {
    return (year % 4 == 0 and year % 100 != 0) or (year % 400 == 0);
}

fn cleanScalar(allocator: std.mem.Allocator, raw: []const u8) ![]const u8 {
    var value = std.mem.trim(u8, raw, " \t\r\n");
    if (value.len >= 2 and ((value[0] == '"' and value[value.len - 1] == '"') or (value[0] == '\'' and value[value.len - 1] == '\'')))
        value = value[1 .. value.len - 1];
    return allocator.dupe(u8, value);
}

fn parseBool(raw: []const u8) bool {
    const v = std.mem.trim(u8, raw, " \t\r\n\"'");
    return std.ascii.eqlIgnoreCase(v, "true") or std.ascii.eqlIgnoreCase(v, "yes") or std.mem.eql(u8, v, "1");
}

fn parseTagsValue(allocator: std.mem.Allocator, raw: []const u8, tags: *std.ArrayList([]const u8)) !void {
    var value = std.mem.trim(u8, raw, " \t\r\n");
    if (value.len == 0) return;
    if (value.len >= 2 and value[0] == '[' and value[value.len - 1] == ']') value = value[1 .. value.len - 1];
    var it = std.mem.splitScalar(u8, value, ',');
    while (it.next()) |entry| try addTag(allocator, tags, entry);
}

fn cleanTag(allocator: std.mem.Allocator, raw: []const u8) ![]const u8 {
    const value = std.mem.trim(u8, raw, " \t\r\n\"'#");
    if (value.len == 0) return allocator.dupe(u8, "");
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (value) |ch| {
        if (std.ascii.isWhitespace(ch)) {
            try out.append(allocator, '-');
        } else {
            try out.append(allocator, std.ascii.toLower(ch));
        }
    }
    return out.toOwnedSlice(allocator);
}

fn findFirstHeading(allocator: std.mem.Allocator, body: []const u8) !?[]const u8 {
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trimStart(u8, line, " \t");
        if (std.mem.startsWith(u8, trimmed, "# ")) return try cleanScalar(allocator, trimmed[2..]);
    }
    return null;
}

/// Count words in markdown body (skipping code blocks and frontmatter)
fn countWords(body: []const u8) usize {
    var count: usize = 0;
    var in_code = false;
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        const trimmed = std.mem.trimStart(u8, line, " \t");
        if (std.mem.startsWith(u8, trimmed, "```")) {
            in_code = !in_code;
            continue;
        }
        if (in_code) continue;
        // Count whitespace-separated tokens
        var in_word = false;
        for (trimmed) |ch| {
            if (std.ascii.isWhitespace(ch)) {
                in_word = false;
            } else {
                if (!in_word) count += 1;
                in_word = true;
            }
        }
    }
    return count;
}

fn scanBody(allocator: std.mem.Allocator, note: *model.Note, diagnostics: *Diagnostics) !void {
    _ = diagnostics;
    var i: usize = 0;
    var in_code = false;
    var line_number = note.body_start_line;
    while (i < note.body.len) {
        const line_start = i;
        const nl = std.mem.indexOfScalarPos(u8, note.body, i, '\n');
        const line_end = nl orelse note.body.len;
        const raw_line = std.mem.trimEnd(u8, note.body[line_start..line_end], "\r");
        const trimmed = std.mem.trimStart(u8, raw_line, " \t");
        if (std.mem.startsWith(u8, trimmed, "```")) in_code = !in_code;
        if (!in_code) {
            try scanLineTags(allocator, raw_line, &note.tags);
            try scanLineLinks(allocator, raw_line, line_number, note);
            try scanLineMarkdownAssetRefs(allocator, raw_line, line_number, note);
        }
        i = if (nl) |idx| idx + 1 else note.body.len;
        line_number += 1;
    }
}

fn scanLineTags(allocator: std.mem.Allocator, line: []const u8, tags: *std.ArrayList([]const u8)) !void {
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        if (line[i] != '#') continue;
        if (i > 0 and (std.ascii.isAlphanumeric(line[i - 1]) or line[i - 1] == '_')) continue;
        if (i + 1 >= line.len or !isTagChar(line[i + 1])) continue;
        var end = i + 1;
        while (end < line.len and isTagChar(line[end])) end += 1;
        try addTag(allocator, tags, line[i + 1 .. end]);
        i = end;
    }
}

fn scanLineLinks(allocator: std.mem.Allocator, line: []const u8, line_number: usize, note: *model.Note) !void {
    var i: usize = 0;
    while (i + 1 < line.len) : (i += 1) {
        const embed = line[i] == '!' and i + 2 < line.len and line[i + 1] == '[' and line[i + 2] == '[';
        const start = if (embed) i + 3 else if (line[i] == '[' and line[i + 1] == '[') i + 2 else continue;
        const close = std.mem.indexOfPos(u8, line, start, "]]") orelse {
            i = start;
            continue;
        };
        const raw = line[start..close];
        const pipe = std.mem.indexOfScalar(u8, raw, '|');
        const target_raw = if (pipe) |p| raw[0..p] else raw;
        const alias_raw = if (pipe) |p| raw[p + 1 ..] else raw;
        const hash = std.mem.indexOfScalar(u8, target_raw, '#');
        const target = std.mem.trim(u8, if (hash) |h| target_raw[0..h] else target_raw, " \t");
        const alias = std.mem.trim(u8, alias_raw, " \t");
        try note.links.append(allocator, .{
            .raw = try allocator.dupe(u8, raw),
            .target = try allocator.dupe(u8, target),
            .alias = try allocator.dupe(u8, alias),
            .line = line_number,
            .embed = embed,
        });
        i = close + 1;
    }
}

fn scanLineMarkdownAssetRefs(allocator: std.mem.Allocator, line: []const u8, line_number: usize, note: *model.Note) !void {
    var i: usize = 0;
    while (i + 3 < line.len) : (i += 1) {
        const is_image = line[i] == '!' and i + 1 < line.len and line[i + 1] == '[';
        const is_link = line[i] == '[' and (i == 0 or line[i - 1] != '!') and (i + 1 >= line.len or line[i + 1] != '[');
        if (!is_image and !is_link) continue;

        const label_start = if (is_image) i + 2 else i + 1;
        const label_close = std.mem.indexOfScalarPos(u8, line, label_start, ']') orelse continue;
        if (label_close + 1 >= line.len or line[label_close + 1] != '(') continue;
        const close = std.mem.indexOfScalarPos(u8, line, label_close + 2, ')') orelse continue;
        const raw = std.mem.trim(u8, line[label_close + 2 .. close], " \t");
        if (raw.len > 0 and !isExternal(raw) and (is_image or std.fs.path.extension(raw).len > 0)) {
            try note.asset_refs.append(allocator, .{ .raw = try allocator.dupe(u8, raw), .line = line_number });
        }
        i = close;
    }
}

fn addTag(allocator: std.mem.Allocator, tags: *std.ArrayList([]const u8), raw: []const u8) !void {
    const tag = try cleanTag(allocator, raw);
    if (tag.len == 0) {
        allocator.free(tag);
        return;
    }
    for (tags.items) |existing| {
        if (std.mem.eql(u8, existing, tag)) {
            allocator.free(tag);
            return;
        }
    }
    try tags.append(allocator, tag);
}

fn isTagChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '/';
}

fn isExternal(value: []const u8) bool {
    return std.mem.startsWith(u8, value, "http://") or std.mem.startsWith(u8, value, "https://") or std.mem.startsWith(u8, value, "data:") or std.mem.startsWith(u8, value, "#");
}

fn hasDollarMath(body: []const u8) bool {
    // Look for $...$ inline math (single dollar signs with content between)
    var i: usize = 0;
    while (i < body.len) : (i += 1) {
        if (body[i] == '$' and (i == 0 or body[i - 1] != '\\') and (i == 0 or body[i - 1] != '$')) {
            if (i + 1 < body.len and body[i + 1] != '$' and body[i + 1] != ' ') {
                // Found potential start of inline math
                const close = std.mem.indexOfScalarPos(u8, body, i + 1, '$');
                if (close) |c| {
                    if (c > i + 1 and body[c - 1] != ' ') return true;
                    i = c;
                }
            }
        }
    }
    return false;
}

test "parse frontmatter" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var diagnostics = @import("diagnostics.zig").Diagnostics.init(allocator);
    const source = "---\ntitle: Home\ntags: [docs, Zig]\n---\n# Home\nSee [[Second Note|the second note]] and #garden.\n";
    const owned = try allocator.dupe(u8, source);
    const note = try parseNote(allocator, "Home.md", owned, &diagnostics);
    try std.testing.expect(note.published);
    try std.testing.expectEqualStrings("Home", note.title);
    try std.testing.expectEqual(@as(usize, 3), note.tags.items.len);
    try std.testing.expectEqual(@as(usize, 1), note.links.items.len);
    try std.testing.expectEqualStrings("Second Note", note.links.items[0].target);
}

test "parse date" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var diagnostics = @import("diagnostics.zig").Diagnostics.init(allocator);
    const source = "---\ntitle: Dated\ndate: 2024-03-15\n---\nContent.\n";
    const note = try parseNote(allocator, "dated.md", try allocator.dupe(u8, source), &diagnostics);
    try std.testing.expect(note.date != null);
    try std.testing.expectEqual(@as(u16, 2024), note.date.?.year);
}

test "word count" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var diagnostics = @import("diagnostics.zig").Diagnostics.init(allocator);
    const source = "---\ntitle: Test\n---\nHello world this is a test.\n\n```\nskipped code\n```\n\nMore words here.\n";
    const note = try parseNote(allocator, "test.md", try allocator.dupe(u8, source), &diagnostics);
    try std.testing.expect(note.word_count > 0);
    try std.testing.expect(note.reading_time_minutes >= 1);
}

test "markdown asset links are tracked in source order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var diagnostics = @import("diagnostics.zig").Diagnostics.init(allocator);
    const source = "# Assets\nRead [the PDF](assets/file.pdf) and view ![diagram](assets/diagram.svg).\n";
    const note = try parseNote(allocator, "assets.md", try allocator.dupe(u8, source), &diagnostics);
    try std.testing.expectEqual(@as(usize, 2), note.asset_refs.items.len);
    try std.testing.expectEqualStrings("assets/file.pdf", note.asset_refs.items[0].raw);
    try std.testing.expectEqualStrings("assets/diagram.svg", note.asset_refs.items[1].raw);
}
