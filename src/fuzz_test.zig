//! Deterministic smoke-fuzzing: feed structured noise to every parser and
//! renderer. The only assertion is that nothing crashes, hangs, or leaks —
//! user content must never be able to take the build down.
const std = @import("std");
const markdown = @import("markdown/markdown.zig");
const highlighter = @import("markdown/highlighter.zig");
const shortcode = @import("markdown/shortcode.zig");
const template = @import("template/engine.zig");
const frontmatter = @import("frontmatter.zig");
const toml = @import("toml.zig");
const yaml = @import("yaml.zig");
const outputs = @import("outputs.zig");
const value_mod = @import("value.zig");

/// Fragments that exercise parser edge cases far more often than uniform noise would.
const markdown_atoms = [_][]const u8{
    "*",    "**",        "_",     "__",                  "`",       "```",      "~~~",       "~~",         "[",      "]",
    "(",    ")",         "![",    "](",                  "<",       ">",        "&",         "&amp;",      "\\",     "\n",
    "\n\n", "    ",      "\t",    "# ",                  "## ",     "> ",       "- ",        "1. ",        "- [ ] ", "| ",
    " | ",  "---",       "===",   ":--",                 "[^1]",    "[^1]: ",   "[a]: ",     "http://x.y", "<div>",  "</div>",
    "<!--", "-->",       "{{<",   ">}}",                 "{{%",     "%}}",      "/",         "\"",         "'",      "{#id}",
    "word", " ",         "a",
    "é",
    "日本",
    "\x00", "\x000\x00", "\r\n",  "<pre>",               "</pre>",  "<script>", "</script>", "!",          "#",      "+ ",
    "1) ",  "  \n",      "x_y_z", "https://a.b/c?d=e&f", "<a@b.c>",
};

const template_atoms = [_][]const u8{
    "{{",    "}}",    "{%",      "%}",    "{#",      "#}",     "-",        " ",        "if ",      "else",
    "elif ", "endif", "for ",    " in ",  "endfor",  "block ", "endblock", "set ",     "include ", "extends ",
    "x",     "items", ".",       "|",     "upper",   "length", "(",        ")",        "[",        "]",
    ",",     "\"s\"", "'",       "1",     "2.5",     "+",      "*",        "/",        "%",        "==",
    "not ",  " and ", " or ",    " is ",  "defined", "~",      "=",        "raw",      "endraw",   "super()",
    "\n",    "text",  "default", "where", "sort_by", "date",   "<p>",      "truncate", "safe",     "range(3)",
};

const data_atoms = [_][]const u8{
    "a",    "key", ":",  " ", "\n",   "  ",     "- ",  "[",    "]",          "{",          "}",  ",",       "\"",  "'",
    "=",    ".",   "#",  "|", ">",    "true",   "1",   "2.5",  "2026-01-02", "T10:00:00Z", "\\", "\\u00e9", "---", "+++",
    "[[",   "]]",  "\t", "~", "null", "\"\"\"", "'''", "0x1F", "_",          "-",          "e9", "\r\n",
    "é",
    "x: y",
};

fn generate(random: std.Random, buf: *std.ArrayList(u8), gpa: std.mem.Allocator, atoms: []const []const u8, max_atoms: usize) ![]const u8 {
    buf.clearRetainingCapacity();
    const count = random.uintLessThan(usize, max_atoms) + 1;
    for (0..count) |_| try buf.appendSlice(gpa, atoms[random.uintLessThan(usize, atoms.len)]);
    return buf.items;
}

test "markdown, highlighter, minifier and shortcodes survive structured noise" {
    var prng = std.Random.DefaultPrng.init(0xC41A);
    const random = prng.random();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);

    var engine = template.Engine.init(arena.allocator());
    try engine.addTemplate("shortcodes/word.html", "<b>{{ inner }}{{ arg0 }}</b>", null);
    const languages = [_][]const u8{ "zig", "c", "rust", "go", "js", "python", "sh", "html", "css", "json", "toml", "yaml", "sql", "md", "ruby", "lua", "diff", "" };

    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    for (0..4000) |round| {
        defer _ = scratch.reset(.retain_capacity);
        const a = scratch.allocator();
        const src = try generate(random, &buf, std.testing.allocator, &markdown_atoms, 60);

        const res = try markdown.render(a, src, .{
            .raw_html = round % 2 == 0,
            .summary_length = 1 + round % 80,
            .placeholders = &.{"<i>fragment</i>"},
        });
        _ = try outputs.minifyHtml(a, res.html);
        _ = try outputs.minifyHtml(a, src);
        _ = try highlighter.highlight(a, src, languages[round % languages.len]);
        const expanded = try shortcode.expand(a, src, .{ .engine = &engine, .base_context = value_mod.Value.emptyMap() });
        _ = try markdown.render(a, expanded.text, .{ .placeholders = expanded.fragments });
    }
}

test "template lexer, parser and evaluator survive structured noise" {
    var prng = std.Random.DefaultPrng.init(0x7E3);
    const random = prng.random();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);

    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    for (0..6000) |_| {
        defer _ = scratch.reset(.retain_capacity);
        const a = scratch.allocator();
        const src = try generate(random, &buf, std.testing.allocator, &template_atoms, 30);

        var engine = template.Engine.init(a);
        var info: template.ErrorInfo = .{};
        engine.addTemplate("t.html", src, &info) catch continue;

        var ctx = value_mod.Value.emptyMap();
        var items = value_mod.Value.emptyList();
        try items.list.append(a, .{ .int_val = 3 });
        try items.list.append(a, .{ .string = "s" });
        try ctx.put(a, "items", items);
        try ctx.put(a, "x", .{ .string = "<x>" });
        // Rendering may legitimately fail (unknown filter, missing include, ...); it must not crash.
        _ = engine.render(a, "t.html", ctx, &info) catch continue;
    }
}

test "front matter, TOML and YAML parsers survive structured noise" {
    var prng = std.Random.DefaultPrng.init(0xDA7A);
    const random = prng.random();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);

    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    for (0..8000) |_| {
        defer _ = scratch.reset(.retain_capacity);
        const a = scratch.allocator();
        const src = try generate(random, &buf, std.testing.allocator, &data_atoms, 40);
        var info: value_mod.ParseErrorInfo = .{};
        if (toml.parse(a, src, &info)) |_| {} else |err| if (err == error.OutOfMemory) return err;
        if (yaml.parse(a, src, &info)) |_| {} else |err| if (err == error.OutOfMemory) return err;
        if (frontmatter.extract(a, src, &info)) |_| {} else |err| if (err == error.OutOfMemory) return err;
    }
}
