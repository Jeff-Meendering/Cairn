const std = @import("std");
const value_mod = @import("value.zig");
const Value = value_mod.Value;
const ErrorInfo = value_mod.ParseErrorInfo;
const toml = @import("toml.zig");
const yaml = @import("yaml.zig");
const json_value = @import("json_value.zig");

pub const Format = enum { none, toml, yaml, json };

pub const FrontmatterResult = struct {
    data: Value, // always .map
    body: []const u8,
    body_start_line: usize,
    format: Format,
};

pub fn extract(allocator: std.mem.Allocator, source: []const u8, err_info: ?*ErrorInfo) !FrontmatterResult {
    const clean = if (std.mem.startsWith(u8, source, "\xEF\xBB\xBF")) source[3..] else source;

    if (startsWithDelimLine(clean, "+++")) |start_offset| {
        if (findClosingDelim(clean, start_offset, "+++")) |closing| {
            const fm_slice = clean[start_offset..closing.content_end];
            var local_err: ErrorInfo = .{};
            const parsed = toml.parse(allocator, fm_slice, &local_err) catch |e| {
                if (err_info) |info| {
                    info.* = .{
                        .line = local_err.line + 1,
                        .column = local_err.column,
                        .message = local_err.message,
                    };
                }
                return e;
            };
            return .{
                .data = if (parsed == .map) parsed else Value.emptyMap(),
                .body = clean[closing.body_start..],
                .body_start_line = closing.body_line,
                .format = .toml,
            };
        }
        if (err_info) |info| info.* = .{ .line = 1, .column = 1, .message = "Unterminated TOML front matter (missing closing '+++')" };
        return error.UnterminatedFrontmatter;
    }

    if (startsWithDelimLine(clean, "---")) |start_offset| {
        if (findClosingDelim(clean, start_offset, "---")) |closing| {
            const fm_slice = clean[start_offset..closing.content_end];
            var local_err: ErrorInfo = .{};
            const parsed = yaml.parse(allocator, fm_slice, &local_err) catch |e| {
                if (err_info) |info| {
                    info.* = .{
                        .line = local_err.line + 1,
                        .column = local_err.column,
                        .message = local_err.message,
                    };
                }
                return e;
            };
            return .{
                .data = if (parsed == .map) parsed else Value.emptyMap(),
                .body = clean[closing.body_start..],
                .body_start_line = closing.body_line,
                .format = .yaml,
            };
        }
        if (err_info) |info| info.* = .{ .line = 1, .column = 1, .message = "Unterminated YAML front matter (missing closing '---')" };
        return error.UnterminatedFrontmatter;
    }

    // JSON frontmatter starting with `{`
    // (a body that opens with `{{< shortcode >}}` or `{{ ... }}` is not front matter)
    if (clean.len > 1 and clean[0] == '{' and clean[1] != '{') {
        if (findJsonObjectEnd(clean)) |end_idx| {
            const fm_slice = clean[0..end_idx];
            const parsed = json_value.parse(allocator, fm_slice) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    if (err_info) |info| info.* = .{ .line = 1, .column = 1, .message = "Invalid JSON front matter" };
                    return error.InvalidJsonFrontmatter;
                },
            };
            var body_start = end_idx;
            var body_line: usize = 1 + countNewlines(fm_slice);
            if (body_start < clean.len and clean[body_start] == '\r') body_start += 1;
            if (body_start < clean.len and clean[body_start] == '\n') {
                body_start += 1;
                body_line += 1;
            }
            return .{
                .data = if (parsed == .map) parsed else Value.emptyMap(),
                .body = clean[body_start..],
                .body_start_line = body_line,
                .format = .json,
            };
        }
    }

    return .{
        .data = Value.emptyMap(),
        .body = clean,
        .body_start_line = 1,
        .format = .none,
    };
}

fn startsWithDelimLine(source: []const u8, delim: []const u8) ?usize {
    if (!std.mem.startsWith(u8, source, delim)) return null;
    var i = delim.len;
    while (i < source.len and (source[i] == ' ' or source[i] == '\t')) : (i += 1) {}
    if (i < source.len and source[i] == '\r') i += 1;
    if (i < source.len and source[i] == '\n') return i + 1;
    return null;
}

const ClosingInfo = struct {
    content_end: usize,
    body_start: usize,
    body_line: usize,
};

fn findClosingDelim(source: []const u8, start: usize, delim: []const u8) ?ClosingInfo {
    var pos = start;
    var line_num: usize = 2;
    while (pos <= source.len) {
        const nl = std.mem.indexOfScalarPos(u8, source, pos, '\n');
        const line_end = nl orelse source.len;
        const line = std.mem.trim(u8, std.mem.trimEnd(u8, source[pos..line_end], "\r"), " \t");
        if (std.mem.eql(u8, line, delim)) {
            const body_start = if (nl) |idx| idx + 1 else source.len;
            return .{
                .content_end = pos,
                .body_start = body_start,
                .body_line = line_num + 1,
            };
        }
        if (nl) |idx| {
            pos = idx + 1;
            line_num += 1;
        } else break;
    }
    return null;
}

fn findJsonObjectEnd(s: []const u8) ?usize {
    var depth: usize = 0;
    var in_str = false;
    var escaped = false;
    for (s, 0..) |ch, i| {
        if (escaped) {
            escaped = false;
            continue;
        }
        if (in_str) {
            if (ch == '\\') escaped = true else if (ch == '"') in_str = false;
            continue;
        }
        if (ch == '"') {
            in_str = true;
        } else if (ch == '{') {
            depth += 1;
        } else if (ch == '}') {
            depth -= 1;
            if (depth == 0) return i + 1;
        }
    }
    return null;
}

fn countNewlines(s: []const u8) usize {
    var count: usize = 0;
    for (s) |ch| if (ch == '\n') {
        count += 1;
    };
    return count;
}

test "extract TOML, YAML, JSON, and no frontmatter" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const r_toml = try extract(a, "+++\ntitle = \"TOML Post\"\n[params]\nhero = \"a.png\"\n+++\nBody text.\n", null);
    try std.testing.expectEqual(Format.toml, r_toml.format);
    try std.testing.expectEqualStrings("TOML Post", r_toml.data.get("title").?.asString().?);
    try std.testing.expectEqualStrings("a.png", r_toml.data.getPath("params.hero").?.asString().?);
    try std.testing.expectEqualStrings("Body text.\n", r_toml.body);
    try std.testing.expectEqual(@as(usize, 6), r_toml.body_start_line);

    const r_yaml = try extract(a, "---\ntitle: YAML Post\ntags: [zig, ssg]\n---\nHello.\n", null);
    try std.testing.expectEqual(Format.yaml, r_yaml.format);
    try std.testing.expectEqualStrings("YAML Post", r_yaml.data.get("title").?.asString().?);
    try std.testing.expectEqual(@as(usize, 2), r_yaml.data.get("tags").?.asList().?.len);
    try std.testing.expectEqualStrings("Hello.\n", r_yaml.body);

    const r_json = try extract(a, "{\n  \"title\": \"JSON Post\"\n}\nContent.\n", null);
    try std.testing.expectEqual(Format.json, r_json.format);
    try std.testing.expectEqualStrings("JSON Post", r_json.data.get("title").?.asString().?);
    try std.testing.expectEqualStrings("Content.\n", r_json.body);

    const r_none = try extract(a, "# Just Markdown\n", null);
    try std.testing.expectEqual(Format.none, r_none.format);
    try std.testing.expectEqualStrings("# Just Markdown\n", r_none.body);
}

test "front matter edge cases: leading shortcode, unterminated block, bad indentation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // A body that starts with a shortcode is not JSON front matter.
    const sc = try extract(a, "{{< figure src=\"a.png\" >}}\nBody\n", null);
    try std.testing.expectEqual(Format.none, sc.format);

    // Missing closing delimiter is reported instead of rendering the metadata as body text.
    var info: ErrorInfo = .{};
    try std.testing.expectError(error.UnterminatedFrontmatter, extract(a, "---\ntitle: Oops\n\nBody\n", &info));
    try std.testing.expect(info.message.len > 0);

    // Mis-indented YAML must not silently drop the keys that follow it.
    try std.testing.expectError(error.InvalidSyntax, extract(a, "---\ntitle: A\n  bad: x\ndate: 2026-01-01\n---\n", &info));
    try std.testing.expectEqual(@as(usize, 3), info.line);
}
