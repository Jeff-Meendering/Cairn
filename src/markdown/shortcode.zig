const std = @import("std");
const value_mod = @import("../value.zig");
const template = @import("../template/engine.zig");
const html = @import("../html.zig");
const Diagnostics = @import("../diagnostics.zig").Diagnostics;
const markdown = @import("markdown.zig");
const Value = value_mod.Value;

const max_depth = 32;

pub const MarkdownFn = *const fn (ctx: ?*anyopaque, std.mem.Allocator, []const u8, []const []const u8) anyerror![]u8;

pub const ExpandContext = struct {
    engine: *const template.Engine,
    base_context: Value,
    source_path: []const u8 = "",
    diagnostics: ?*Diagnostics = null,
    render_markdown_fn: ?MarkdownFn = null,
    render_markdown_ctx: ?*anyopaque = null,
};

pub const Expanded = struct {
    text: []const u8,
    fragments: []const []const u8,
};

/// Expand shortcodes into opaque placeholder tokens + HTML fragments so output is never re-parsed as Markdown.
pub fn expand(allocator: std.mem.Allocator, source: []const u8, ctx: ExpandContext) !Expanded {
    return expandWithDepth(allocator, source, ctx, 0);
}

fn expandWithDepth(allocator: std.mem.Allocator, source: []const u8, ctx: ExpandContext, depth: usize) !Expanded {
    if (!hasShortcode(source) or depth >= max_depth) return .{ .text = source, .fragments = &.{} };
    var fragments: std.ArrayList([]const u8) = .empty;
    errdefer fragments.deinit(allocator);
    const text = try expandImpl(allocator, source, ctx, &fragments, depth);
    return .{ .text = text, .fragments = try fragments.toOwnedSlice(allocator) };
}

fn expandShortcodes(allocator: std.mem.Allocator, source: []const u8, ctx: ExpandContext, depth: usize) ![]u8 {
    if (!hasShortcode(source) or depth >= max_depth) return allocator.dupe(u8, source);
    return expandImpl(allocator, source, ctx, null, depth);
}

fn hasShortcode(source: []const u8) bool {
    return std.mem.indexOf(u8, source, "{{<") != null or std.mem.indexOf(u8, source, "{{%") != null;
}

fn lineOf(source: []const u8, pos: usize) usize {
    return 1 + std.mem.count(u8, source[0..@min(pos, source.len)], "\n");
}

fn findCloseDelim(source: []const u8, start: usize, close_delim: []const u8) ?usize {
    var quote: u8 = 0;
    var i = start;
    while (i < source.len) : (i += 1) {
        if (quote != 0) {
            if (source[i] == '\\' and i + 1 < source.len) {
                i += 1;
                continue;
            }
            if (source[i] == quote) quote = 0;
            continue;
        }
        if (source[i] == '"' or source[i] == '\'') {
            quote = source[i];
            continue;
        }
        if (std.mem.startsWith(u8, source[i..], close_delim)) return i;
    }
    return null;
}

fn matchFenceLine(source: []const u8, line_start: usize, in_fence: ?u8, fence_len: usize) ?struct { fc: u8, flen: usize, is_close: bool } {
    var j = line_start;
    while (j < source.len and j - line_start < 3 and source[j] == ' ') : (j += 1) {}
    if (j >= source.len or (source[j] != '`' and source[j] != '~')) return null;
    const fc = source[j];
    var flen: usize = 0;
    while (j + flen < source.len and source[j + flen] == fc) : (flen += 1) {}
    if (flen < 3) return null;
    const nl = std.mem.indexOfScalarPos(u8, source, j + flen, '\n') orelse source.len;
    const rest = source[j + flen .. nl];
    if (in_fence) |open_fc| {
        if (open_fc == fc and flen >= fence_len and std.mem.trim(u8, rest, " \t\r").len == 0) {
            return .{ .fc = fc, .flen = flen, .is_close = true };
        }
        return null;
    }
    if (fc == '`' and std.mem.indexOfScalar(u8, rest, '`') != null) return null;
    return .{ .fc = fc, .flen = flen, .is_close = false };
}

fn findInlineCodeClose(source: []const u8, i: usize, ticks: usize) ?usize {
    var k = i + ticks;
    while (k < source.len) : (k += 1) {
        if (source[k] == '\n' and k + 1 < source.len and source[k + 1] == '\n') return null;
        if (source[k] == '`') {
            var cticks: usize = 0;
            while (k + cticks < source.len and source[k + cticks] == '`') : (cticks += 1) {}
            if (cticks == ticks) return k + cticks;
            k += cticks - 1;
        }
    }
    return null;
}

fn expandImpl(
    allocator: std.mem.Allocator,
    source: []const u8,
    ctx: ExpandContext,
    fragments: ?*std.ArrayList([]const u8),
    depth: usize,
) anyerror![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, source.len);

    var i: usize = 0;
    var at_line_start = true;
    var in_fence: ?u8 = null;
    var fence_len: usize = 0;

    while (i < source.len) {
        if (at_line_start) {
            if (matchFenceLine(source, i, in_fence, fence_len)) |fence| {
                if (fence.is_close) {
                    in_fence = null;
                    fence_len = 0;
                } else {
                    in_fence = fence.fc;
                    fence_len = fence.flen;
                }
                const nl = std.mem.indexOfScalarPos(u8, source, i, '\n');
                const end = if (nl) |idx| idx + 1 else source.len;
                try out.appendSlice(allocator, source[i..end]);
                i = end;
                at_line_start = true;
                continue;
            }
        }

        if (in_fence != null) {
            const nl = std.mem.indexOfScalarPos(u8, source, i, '\n');
            const end = if (nl) |idx| idx + 1 else source.len;
            try out.appendSlice(allocator, source[i..end]);
            i = end;
            at_line_start = true;
            continue;
        }

        if (source[i] == '`') {
            var ticks: usize = 0;
            while (i + ticks < source.len and source[i + ticks] == '`') : (ticks += 1) {}
            if (findInlineCodeClose(source, i, ticks)) |end| {
                try out.appendSlice(allocator, source[i..end]);
                i = end;
                at_line_start = false;
                continue;
            }
            try out.appendSlice(allocator, source[i .. i + ticks]);
            i += ticks;
            at_line_start = false;
            continue;
        }

        if (i + 2 < source.len and source[i] == '{' and source[i + 1] == '{' and (source[i + 2] == '<' or source[i + 2] == '%')) {
            const is_md_inner = source[i + 2] == '%';
            const close_delim: []const u8 = if (is_md_inner) "%}}" else ">}}";
            if (findCloseDelim(source, i + 3, close_delim)) |close_pos| {
                const tag_content = std.mem.trim(u8, source[i + 3 .. close_pos], " \t\r\n");
                const after_open = close_pos + close_delim.len;

                // `{{</* name */>}}` renders shortcode syntax literally.
                if (tag_content.len >= 4 and std.mem.startsWith(u8, tag_content, "/*") and std.mem.endsWith(u8, tag_content, "*/")) {
                    const literal = std.mem.trim(u8, tag_content[2 .. tag_content.len - 2], " \t\r\n");
                    try out.appendSlice(allocator, source[i .. i + 3]);
                    try out.append(allocator, ' ');
                    try out.appendSlice(allocator, literal);
                    try out.append(allocator, ' ');
                    try out.appendSlice(allocator, close_delim);
                    i = after_open;
                    at_line_start = false;
                    continue;
                }

                if (tag_content.len > 0 and tag_content[0] != '/') {
                    const parsed = try parseShortcodeHeader(allocator, tag_content);
                    var inner_raw: []const u8 = "";
                    var next_pos = after_open;

                    if (!parsed.self_closing) {
                        if (findClosingTag(source, after_open, parsed.name, is_md_inner)) |closing| {
                            inner_raw = source[after_open..closing.inner_end];
                            next_pos = closing.after_close;
                        }
                    }

                    var final_inner: []const u8 = "";
                    if (inner_raw.len > 0) {
                        if (is_md_inner and ctx.render_markdown_fn != null) {
                            const nested = try expandWithDepth(allocator, inner_raw, ctx, depth + 1);
                            final_inner = try ctx.render_markdown_fn.?(ctx.render_markdown_ctx, allocator, nested.text, nested.fragments);
                        } else {
                            final_inner = try expandShortcodes(allocator, inner_raw, ctx, depth + 1);
                        }
                    }

                    const rendered = try renderShortcode(allocator, parsed, final_inner, ctx, lineOf(source, i));
                    if (fragments) |list| {
                        const token = try markdown.placeholderToken(allocator, list.items.len);
                        try list.append(allocator, rendered);
                        try out.appendSlice(allocator, token);
                    } else {
                        try out.appendSlice(allocator, rendered);
                    }
                    i = next_pos;
                    at_line_start = (i > 0 and source[i - 1] == '\n');
                    continue;
                }
            }
        }

        const ch = source[i];
        try out.append(allocator, ch);
        at_line_start = (ch == '\n');
        i += 1;
    }

    return out.toOwnedSlice(allocator);
}

const ParsedHeader = struct {
    name: []const u8,
    self_closing: bool,
    positional: []const []const u8,
    named: std.StringArrayHashMapUnmanaged([]const u8),
};

fn isSelfClosingTag(trimmed: []const u8) bool {
    if (trimmed.len < 2 or trimmed[trimmed.len - 1] != '/') return false;
    return std.ascii.isWhitespace(trimmed[trimmed.len - 2]) or std.mem.indexOfScalar(u8, trimmed, '=') == null;
}

fn parseShortcodeHeader(allocator: std.mem.Allocator, content: []const u8) !ParsedHeader {
    var trimmed = std.mem.trim(u8, content, " \t\r\n");
    var self_closing = false;
    if (isSelfClosingTag(trimmed)) {
        self_closing = true;
        trimmed = std.mem.trimEnd(u8, trimmed[0 .. trimmed.len - 1], " \t");
    }

    var pos: usize = 0;
    const name_start = pos;
    while (pos < trimmed.len and !std.ascii.isWhitespace(trimmed[pos])) : (pos += 1) {}
    const name = trimmed[name_start..pos];

    var positional: std.ArrayList([]const u8) = .empty;
    errdefer positional.deinit(allocator);
    var named: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
    errdefer named.deinit(allocator);

    while (pos < trimmed.len) {
        while (pos < trimmed.len and std.ascii.isWhitespace(trimmed[pos])) : (pos += 1) {}
        if (pos >= trimmed.len) break;

        if (trimmed[pos] == '"' or trimmed[pos] == '\'') {
            const val = try readQuoted(allocator, trimmed, &pos);
            try positional.append(allocator, val);
            continue;
        }

        const tok_start = pos;
        while (pos < trimmed.len and !std.ascii.isWhitespace(trimmed[pos]) and trimmed[pos] != '=') : (pos += 1) {}
        const tok = trimmed[tok_start..pos];

        if (pos < trimmed.len and trimmed[pos] == '=') {
            pos += 1;
            const val = if (pos < trimmed.len and (trimmed[pos] == '"' or trimmed[pos] == '\''))
                try readQuoted(allocator, trimmed, &pos)
            else blk: {
                const vstart = pos;
                while (pos < trimmed.len and !std.ascii.isWhitespace(trimmed[pos])) : (pos += 1) {}
                break :blk trimmed[vstart..pos];
            };
            try named.put(allocator, tok, val);
        } else if (tok.len > 0) {
            try positional.append(allocator, tok);
        }
    }

    return .{
        .name = name,
        .self_closing = self_closing,
        .positional = try positional.toOwnedSlice(allocator),
        .named = named,
    };
}

fn readQuoted(allocator: std.mem.Allocator, s: []const u8, pos: *usize) ![]const u8 {
    const q = s[pos.*];
    pos.* += 1;
    const start = pos.*;
    var has_escape = false;
    while (pos.* < s.len) : (pos.* += 1) {
        if (s[pos.*] == '\\' and pos.* + 1 < s.len) {
            has_escape = true;
            pos.* += 1;
            continue;
        }
        if (s[pos.*] == q) {
            const raw = s[start..pos.*];
            pos.* += 1;
            if (!has_escape) return raw;
            return unescapeQuoted(allocator, raw);
        }
    }
    const raw = s[start..];
    if (!has_escape) return raw;
    return unescapeQuoted(allocator, raw);
}

fn unescapeQuoted(allocator: std.mem.Allocator, raw: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, raw.len);
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (raw[i] == '\\' and i + 1 < raw.len) {
            i += 1;
        }
        out.appendAssumeCapacity(raw[i]);
    }
    return out.toOwnedSlice(allocator);
}

const ClosingMatch = struct {
    inner_end: usize,
    after_close: usize,
};

fn findClosingTag(source: []const u8, start: usize, name: []const u8, is_md: bool) ?ClosingMatch {
    const open_delim: []const u8 = if (is_md) "{{%" else "{{<";
    const close_delim: []const u8 = if (is_md) "%}}" else ">}}";

    var depth: usize = 1;
    var i = start;
    var at_line_start = (start > 0 and source[start - 1] == '\n');
    var in_fence: ?u8 = null;
    var fence_len: usize = 0;

    while (i < source.len) {
        if (at_line_start) {
            if (matchFenceLine(source, i, in_fence, fence_len)) |fence| {
                if (fence.is_close) {
                    in_fence = null;
                    fence_len = 0;
                } else {
                    in_fence = fence.fc;
                    fence_len = fence.flen;
                }
                const nl = std.mem.indexOfScalarPos(u8, source, i, '\n');
                i = if (nl) |idx| idx + 1 else source.len;
                at_line_start = true;
                continue;
            }
        }
        if (in_fence != null) {
            const nl = std.mem.indexOfScalarPos(u8, source, i, '\n');
            i = if (nl) |idx| idx + 1 else source.len;
            at_line_start = true;
            continue;
        }
        if (source[i] == '`') {
            var ticks: usize = 0;
            while (i + ticks < source.len and source[i + ticks] == '`') : (ticks += 1) {}
            if (findInlineCodeClose(source, i, ticks)) |end| {
                i = end;
            } else {
                i += ticks;
            }
            at_line_start = false;
            continue;
        }
        if (std.mem.startsWith(u8, source[i..], open_delim)) {
            const end = findCloseDelim(source, i + 3, close_delim) orelse return null;
            const inner = std.mem.trim(u8, source[i + 3 .. end], " \t\r\n");
            if (!(inner.len >= 4 and std.mem.startsWith(u8, inner, "/*") and std.mem.endsWith(u8, inner, "*/"))) {
                if (inner.len > 0 and inner[0] == '/') {
                    const close_name = std.mem.trim(u8, inner[1..], " \t");
                    if (std.mem.eql(u8, close_name, name)) {
                        depth -= 1;
                        if (depth == 0) return .{ .inner_end = i, .after_close = end + close_delim.len };
                    }
                } else {
                    var n_end: usize = 0;
                    while (n_end < inner.len and !std.ascii.isWhitespace(inner[n_end])) : (n_end += 1) {}
                    if (std.mem.eql(u8, inner[0..n_end], name) and !isSelfClosingTag(inner)) {
                        depth += 1;
                    }
                }
            }
            i = end + close_delim.len;
            at_line_start = (i > 0 and source[i - 1] == '\n');
            continue;
        }
        at_line_start = (source[i] == '\n');
        i += 1;
    }
    return null;
}

fn sanitizeCommentText(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (text) |ch| {
        if (ch == '-' or ch == '<' or ch == '>' or ch < 0x20) {
            try out.append(allocator, '_');
        } else {
            try out.append(allocator, ch);
        }
    }
    return out.toOwnedSlice(allocator);
}

fn renderShortcode(allocator: std.mem.Allocator, parsed: ParsedHeader, inner: []const u8, ctx: ExpandContext, line: usize) ![]const u8 {
    const tmpl_name = try std.fmt.allocPrint(allocator, "shortcodes/{s}.html", .{parsed.name});
    const site_val: Value = ctx.base_context.get("site") orelse .null_val;
    const lang_val: Value = site_val.get("language") orelse .null_val;
    const lang = lang_val.asString() orelse "";

    if (!ctx.engine.hasTemplateForLang(tmpl_name, lang)) {
        if (ctx.diagnostics) |diag| {
            try diag.warnFmt("unknown-shortcode", ctx.source_path, line, "Shortcode template not found: layouts/{s}", .{tmpl_name});
        }
        const safe_name = try sanitizeCommentText(allocator, parsed.name);
        return std.fmt.allocPrint(allocator, "<!-- unknown shortcode: {s} -->", .{safe_name});
    }

    var sc_ctx = Value.emptyMap();
    if (ctx.base_context == .map) {
        var bit = ctx.base_context.map.iterator();
        while (bit.next()) |entry| {
            try sc_ctx.map.put(allocator, entry.key_ptr.*, entry.value_ptr.*);
        }
    }

    var params_map = Value.emptyMap();
    var nit = parsed.named.iterator();
    while (nit.next()) |entry| {
        const key = entry.key_ptr.*;
        const val: Value = .{ .string = entry.value_ptr.* };
        try params_map.map.put(allocator, key, val);
        if (!std.mem.eql(u8, key, "site") and !std.mem.eql(u8, key, "page")) {
            try sc_ctx.map.put(allocator, key, val);
        }
    }
    try sc_ctx.map.put(allocator, "params", params_map);

    var args_list = Value.emptyList();
    for (parsed.positional, 0..) |arg, idx| {
        try args_list.list.append(allocator, .{ .string = arg });
        const arg_key = try std.fmt.allocPrint(allocator, "arg{d}", .{idx});
        try sc_ctx.map.put(allocator, arg_key, .{ .string = arg });
    }
    try sc_ctx.map.put(allocator, "args", args_list);
    try sc_ctx.map.put(allocator, "inner", .{ .safe_string = std.mem.trim(u8, inner, "\r\n") });

    var err_info: template.ErrorInfo = .{};
    return ctx.engine.render(allocator, tmpl_name, sc_ctx, &err_info) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            if (ctx.diagnostics) |diag| {
                try diag.errFmt("shortcode-render", err_info.template_name, err_info.line, err_info.column, "{s} (shortcode '{s}' used in {s}:{d})", .{
                    err_info.message, parsed.name, ctx.source_path, line,
                });
            }
            return "";
        },
    };
}

test "shortcode expansion skips code blocks and expands self-closing and paired shortcodes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var eng = template.Engine.init(a);
    try eng.addTemplate("shortcodes/figure.html",
        \\<figure><img src="{{ src }}" alt="{{ alt | default(caption) }}">{% if caption %}<figcaption>{{ caption }}</figcaption>{% endif %}</figure>
    , null);
    try eng.addTemplate("shortcodes/callout.html",
        \\<aside class="callout callout-{{ type | default('note') }}">{{ inner }}</aside>
    , null);

    const input =
        \\Before
        \\{{< figure src="hero.png" caption="Architecture" >}}
        \\
        \\```markdown
        \\{{< figure src="ignored.png" >}}
        \\```
        \\
        \\Inline `{{< figure src="also-ignored.png" >}}`
        \\
        \\{{< callout type="tip" >}}Remember to benchmark!{{< /callout >}}
    ;

    const out = try expandShortcodes(a, input, .{
        .engine = &eng,
        .base_context = Value.emptyMap(),
    }, 0);
    try std.testing.expect(std.mem.indexOf(u8, out, "<figure><img src=\"hero.png\" alt=\"Architecture\"><figcaption>Architecture</figcaption></figure>") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "{{< figure src=\"ignored.png\" >}}") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "`{{< figure src=\"also-ignored.png\" >}}`") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "<aside class=\"callout callout-tip\">Remember to benchmark!</aside>") != null);
}

test "shortcodes become opaque fragments for the Markdown renderer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var eng = template.Engine.init(a);
    try eng.addTemplate("shortcodes/box.html", "<div class=\"box\">\n\n    <span>{{ inner }}</span>\n</div>", null);
    try eng.addTemplate("shortcodes/kbd.html", "<kbd>{{ arg0 }}</kbd>", null);

    const Md = struct {
        fn render(_: ?*anyopaque, allocator: std.mem.Allocator, text: []const u8, fragments: []const []const u8) anyerror![]u8 {
            const r = try markdown.render(allocator, text, .{ .placeholders = fragments });
            return allocator.dupe(u8, r.html);
        }
    };
    const ctx = ExpandContext{ .engine = &eng, .base_context = Value.emptyMap(), .render_markdown_fn = Md.render };

    const input =
        \\Press {{< kbd Ctrl >}} to continue.
        \\
        \\{{% box %}}Some *markdown* and {{< kbd X >}}{{% /box %}}
        \\
        \\Literal: {{</* kbd Y */>}}
    ;
    const expanded = try expand(a, input, ctx);
    try std.testing.expectEqual(@as(usize, 2), expanded.fragments.len);

    // raw_html = false must not escape shortcode output.
    const res = try markdown.render(a, expanded.text, .{ .raw_html = false, .placeholders = expanded.fragments });
    try std.testing.expect(std.mem.indexOf(u8, res.html, "<p>Press <kbd>Ctrl</kbd> to continue.</p>") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.html, "<div class=\"box\">\n\n    <span><p>Some <em>markdown</em> and <kbd>X</kbd></p></span>\n</div>") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.html, "<pre>") == null);
    try std.testing.expect(std.mem.indexOf(u8, res.html, "Literal: {{&lt; kbd Y &gt;}}") != null);
}
