const std = @import("std");
const value_mod = @import("../value.zig");
const template = @import("../template/engine.zig");
const Diagnostics = @import("../diagnostics.zig").Diagnostics;
const markdown = @import("markdown.zig");
const Value = value_mod.Value;

/// Renders Markdown that may contain placeholder tokens for `fragments`.
pub const MarkdownFn = *const fn (ctx: ?*anyopaque, std.mem.Allocator, []const u8, []const []const u8) anyerror![]u8;

pub const ExpandContext = struct {
    engine: *const template.Engine,
    base_context: Value, // contains site, page, etc.
    source_path: []const u8 = "",
    diagnostics: ?*Diagnostics = null,
    /// Optional callback to render markdown for {{% ... %}} inner bodies
    render_markdown_fn: ?MarkdownFn = null,
    render_markdown_ctx: ?*anyopaque = null,
};

pub const Expanded = struct {
    /// Markdown source in which every shortcode has been replaced by a
    /// placeholder token (`markdown.placeholderToken`).
    text: []const u8,
    /// Rendered shortcode HTML, indexed by placeholder number.
    fragments: []const []const u8,
};

/// Expand shortcodes for a Markdown document.
///
/// Shortcode output is *not* spliced back into the Markdown source. It is
/// handed to the renderer as opaque fragments, so template HTML is never
/// re-interpreted as Markdown (indented lines becoming code blocks, `_` turning
/// into emphasis, ...) and keeps working when `raw_html = false`.
pub fn expand(allocator: std.mem.Allocator, source: []const u8, ctx: ExpandContext) !Expanded {
    if (!hasShortcode(source)) return .{ .text = source, .fragments = &.{} };
    var fragments: std.ArrayList([]const u8) = .empty;
    const text = try expandImpl(allocator, source, ctx, &fragments);
    return .{ .text = text, .fragments = try fragments.toOwnedSlice(allocator) };
}

/// Expand shortcodes and splice their HTML directly into the text.
/// Suitable for HTML contexts (e.g. the inner body of a `{{< ... >}}` pair).
pub fn expandShortcodes(allocator: std.mem.Allocator, source: []const u8, ctx: ExpandContext) ![]u8 {
    if (!hasShortcode(source)) return allocator.dupe(u8, source);
    return expandImpl(allocator, source, ctx, null);
}

fn hasShortcode(source: []const u8) bool {
    return std.mem.indexOf(u8, source, "{{<") != null or std.mem.indexOf(u8, source, "{{%") != null;
}

fn lineOf(source: []const u8, pos: usize) usize {
    return 1 + std.mem.count(u8, source[0..@min(pos, source.len)], "\n");
}

fn expandImpl(
    allocator: std.mem.Allocator,
    source: []const u8,
    ctx: ExpandContext,
    fragments: ?*std.ArrayList([]const u8),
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
            // Check for fenced code block start/end
            var j = i;
            while (j < source.len and j - i < 3 and source[j] == ' ') : (j += 1) {}
            if (j < source.len and (source[j] == '`' or source[j] == '~')) {
                const fc = source[j];
                var flen: usize = 0;
                while (j + flen < source.len and source[j + flen] == fc) : (flen += 1) {}
                if (flen >= 3) {
                    if (in_fence == null) {
                        in_fence = fc;
                        fence_len = flen;
                    } else if (in_fence.? == fc and flen >= fence_len) {
                        in_fence = null;
                        fence_len = 0;
                    }
                    const nl = std.mem.indexOfScalarPos(u8, source, i, '\n');
                    const end = if (nl) |idx| idx + 1 else source.len;
                    try out.appendSlice(allocator, source[i..end]);
                    i = end;
                    at_line_start = true;
                    continue;
                }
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

        // Skip inline code spans `...`
        if (source[i] == '`') {
            var ticks: usize = 0;
            while (i + ticks < source.len and source[i + ticks] == '`') : (ticks += 1) {}
            var k = i + ticks;
            var found_close = false;
            while (k < source.len) : (k += 1) {
                if (source[k] == '`') {
                    var cticks: usize = 0;
                    while (k + cticks < source.len and source[k + cticks] == '`') : (cticks += 1) {}
                    if (cticks == ticks) {
                        try out.appendSlice(allocator, source[i .. k + cticks]);
                        i = k + cticks;
                        found_close = true;
                        at_line_start = false;
                        break;
                    }
                    k += cticks - 1;
                }
            }
            if (found_close) continue;
            try out.appendSlice(allocator, source[i .. i + ticks]);
            i += ticks;
            at_line_start = false;
            continue;
        }

        // Check for shortcode opener {{< or {{%
        if (i + 2 < source.len and source[i] == '{' and source[i + 1] == '{' and (source[i + 2] == '<' or source[i + 2] == '%')) {
            const is_md_inner = source[i + 2] == '%';
            const close_delim: []const u8 = if (is_md_inner) "%}}" else ">}}";
            if (std.mem.indexOfPos(u8, source, i + 3, close_delim)) |close_pos| {
                const tag_content = std.mem.trim(u8, source[i + 3 .. close_pos], " \t\r\n");
                const after_open = close_pos + close_delim.len;

                // `{{</* name */>}}` renders the shortcode syntax literally (for documentation).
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
                    const self_closing = parsed.self_closing;
                    var inner_raw: []const u8 = "";
                    var next_pos = after_open;

                    if (!self_closing) {
                        // Look for matching closing tag {{< /name >}} or {{% /name %}}
                        if (findClosingTag(source, after_open, parsed.name, is_md_inner)) |closing| {
                            inner_raw = source[after_open..closing.inner_end];
                            next_pos = closing.after_close;
                        }
                    }

                    // Inner body: `{{% %}}` bodies are Markdown (nested shortcodes become
                    // fragments of that render), `{{< >}}` bodies are HTML (nested output is spliced in).
                    var final_inner: []const u8 = "";
                    if (inner_raw.len > 0) {
                        if (is_md_inner and ctx.render_markdown_fn != null) {
                            const nested = try expand(allocator, inner_raw, ctx);
                            final_inner = try ctx.render_markdown_fn.?(ctx.render_markdown_ctx, allocator, nested.text, nested.fragments);
                        } else {
                            final_inner = try expandShortcodes(allocator, inner_raw, ctx);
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

fn parseShortcodeHeader(allocator: std.mem.Allocator, content: []const u8) !ParsedHeader {
    var trimmed = std.mem.trim(u8, content, " \t\r\n");
    var self_closing = false;
    if (std.mem.endsWith(u8, trimmed, "/")) {
        self_closing = true;
        trimmed = std.mem.trimEnd(u8, trimmed[0 .. trimmed.len - 1], " \t");
    }

    var pos: usize = 0;
    const name_start = pos;
    while (pos < trimmed.len and !std.ascii.isWhitespace(trimmed[pos])) : (pos += 1) {}
    const name = trimmed[name_start..pos];

    var positional: std.ArrayList([]const u8) = .empty;
    var named: std.StringArrayHashMapUnmanaged([]const u8) = .empty;

    while (pos < trimmed.len) {
        while (pos < trimmed.len and std.ascii.isWhitespace(trimmed[pos])) : (pos += 1) {}
        if (pos >= trimmed.len) break;

        if (trimmed[pos] == '"' or trimmed[pos] == '\'') {
            const val = readQuoted(trimmed, &pos);
            try positional.append(allocator, val);
            continue;
        }

        const tok_start = pos;
        while (pos < trimmed.len and !std.ascii.isWhitespace(trimmed[pos]) and trimmed[pos] != '=') : (pos += 1) {}
        const tok = trimmed[tok_start..pos];

        if (pos < trimmed.len and trimmed[pos] == '=') {
            pos += 1;
            const val = if (pos < trimmed.len and (trimmed[pos] == '"' or trimmed[pos] == '\''))
                readQuoted(trimmed, &pos)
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

fn readQuoted(s: []const u8, pos: *usize) []const u8 {
    const q = s[pos.*];
    pos.* += 1;
    const start = pos.*;
    while (pos.* < s.len) : (pos.* += 1) {
        if (s[pos.*] == '\\' and pos.* + 1 < s.len) {
            pos.* += 1;
            continue;
        }
        if (s[pos.*] == q) {
            const res = s[start..pos.*];
            pos.* += 1;
            return res;
        }
    }
    return s[start..];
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
    while (i < source.len) {
        const found = std.mem.indexOfPos(u8, source, i, open_delim) orelse return null;
        const end = std.mem.indexOfPos(u8, source, found + 3, close_delim) orelse return null;
        const inner = std.mem.trim(u8, source[found + 3 .. end], " \t\r\n");

        if (inner.len > 0 and inner[0] == '/') {
            const close_name = std.mem.trim(u8, inner[1..], " \t");
            if (std.mem.eql(u8, close_name, name)) {
                depth -= 1;
                if (depth == 0) {
                    return .{
                        .inner_end = found,
                        .after_close = end + close_delim.len,
                    };
                }
            }
        } else {
            var n_end: usize = 0;
            while (n_end < inner.len and !std.ascii.isWhitespace(inner[n_end])) : (n_end += 1) {}
            if (std.mem.eql(u8, inner[0..n_end], name) and !std.mem.endsWith(u8, inner, "/")) {
                depth += 1;
            }
        }
        i = end + close_delim.len;
    }
    return null;
}

fn renderShortcode(allocator: std.mem.Allocator, parsed: ParsedHeader, inner: []const u8, ctx: ExpandContext, line: usize) ![]const u8 {
    const tmpl_name = try std.fmt.allocPrint(allocator, "shortcodes/{s}.html", .{parsed.name});
    if (!ctx.engine.hasTemplate(tmpl_name)) {
        if (ctx.diagnostics) |diag| {
            try diag.warnFmt("unknown-shortcode", ctx.source_path, line, "Shortcode template not found: layouts/{s}", .{tmpl_name});
        }
        return std.fmt.allocPrint(allocator, "<!-- unknown shortcode: {s} -->", .{parsed.name});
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
        try params_map.map.put(allocator, entry.key_ptr.*, .{ .string = entry.value_ptr.* });
        try sc_ctx.map.put(allocator, entry.key_ptr.*, .{ .string = entry.value_ptr.* });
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
    return ctx.engine.render(allocator, tmpl_name, sc_ctx, &err_info) catch {
        if (ctx.diagnostics) |diag| {
            try diag.errFmt("shortcode-render", err_info.template_name, err_info.line, err_info.column, "{s} (shortcode '{s}' used in {s}:{d})", .{
                err_info.message, parsed.name, ctx.source_path, line,
            });
        }
        return "";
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
    });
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
