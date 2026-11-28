//! CommonMark 0.31.2 conformance suite and feature tests for the new
//! Markdown renderer (`markdown/markdown.zig`).
//!
//!   zig test src/commonmark_spec_test.zig -OReleaseSafe
const std = @import("std");
const cm = @import("markdown/markdown.zig");

const spec_json = @embedFile("commonmark_spec.json");

const Example = struct {
    markdown: []const u8,
    html: []const u8,
    example: u32,
    section: []const u8,
};

/// Examples that must keep passing; raise it when the count improves.
const required_passes = 652;

test "CommonMark 0.31.2 spec examples (strict mode)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const examples = try std.json.parseFromSliceLeaky([]const Example, a, spec_json, .{ .ignore_unknown_fields = true });
    var passed: usize = 0;
    for (examples) |ex| {
        const res = try cm.render(a, ex.markdown, .{ .strict = true });
        if (std.mem.eql(u8, res.html, ex.html)) {
            passed += 1;
        } else {
            std.debug.print("FAIL example {d} ({s})\n--- markdown\n{s}\n--- expected\n{s}\n--- got\n{s}\n\n", .{ ex.example, ex.section, ex.markdown, ex.html, res.html });
        }
    }
    if (passed != examples.len) std.debug.print("{d}/{d} passed\n", .{ passed, examples.len });
    try std.testing.expect(passed >= required_passes);
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("\nexpected to find:\n{s}\nin:\n{s}\n", .{ needle, haystack });
        return error.TestExpectedContains;
    }
}

fn expectAbsent(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) != null) {
        std.debug.print("\nexpected NOT to find:\n{s}\nin:\n{s}\n", .{ needle, haystack });
        return error.TestExpectedAbsent;
    }
}

// ───────────── tests ported from markdown.zig (expectation changes are marked CHANGED) ─────────────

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

    const res = try cm.render(a, md, .{});

    // TOC & deduplicated heading IDs
    try std.testing.expectEqual(@as(usize, 3), res.toc.len);
    try std.testing.expectEqualStrings("overview", res.toc[0].id);
    try std.testing.expectEqualStrings("setup", res.toc[1].id);
    try std.testing.expectEqualStrings("setup-2", res.toc[2].id);

    // Summary stopped at <!--more-->
    try expectContains(res.summary_html, "Intro paragraph");
    try expectAbsent(res.summary_html, "Install Zig");

    // Inline formatting, task list, nested blockquote, GFM table, code highlight, footnotes, ref link, autolink
    try expectContains(res.html, "<strong>bold</strong>");
    try expectContains(res.html, "<em>italic</em>");
    try expectContains(res.html, "<del>strike</del>");
    try expectContains(res.html, "<input type=\"checkbox\" disabled checked> Install Zig");
    try expectContains(res.html, "<ul>\n<li>Nested bullet</li>\n</ul>");
    try expectContains(res.html, "<blockquote>\n<p>Outer quote</p>\n<blockquote>\n<p>Nested quote</p>\n</blockquote>\n</blockquote>");
    try expectContains(res.html, "<th style=\"text-align:center\">Status</th>");
    try expectContains(res.html, "<td style=\"text-align:right\">100</td>");
    try expectContains(res.html, "<span class=\"hl-keyword\">const</span>");
    try expectContains(res.html, "href=\"#fn-1\"");
    try expectContains(res.html, "<li id=\"fn-1\">Footnote detail with <em>emphasis</em>.");
    try expectContains(res.html, "<a href=\"https://cairn.dev/docs\" title=\"Cairn Docs\">the docs</a>");
    try expectContains(res.html, "<a href=\"https://cairn.dev\">https://cairn.dev</a>");

    // Full-text plain extraction contains body text past <!--more-->
    try expectContains(res.plain_text, "Nested bullet");
    try std.testing.expect(res.word_count >= 15);
}

test "markdown placeholders, heading ids, hard breaks, link rewriting, deep nesting" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const md =
        "## Install {#setup}\n\n" ++
        "Line one  \nline two with \x000\x00 inline.\n\n" ++
        "\x001\x00\n\n" ++
        "See [the guide](guide.md) and ![logo](logo.png).\n";

    // CHANGED (API, not output): the resolver returns ?ResolvedLink instead of ?[]const u8.
    const Rewriter = struct {
        fn resolve(_: ?*anyopaque, allocator: std.mem.Allocator, url: []const u8, is_image: bool) anyerror!?cm.ResolvedLink {
            if (is_image) return null;
            return .{ .url = try std.fmt.allocPrint(allocator, "/resolved/{s}", .{url}) };
        }
    };

    const res = try cm.render(a, md, .{
        .raw_html = false,
        .placeholders = &.{ "<kbd>Ctrl</kbd>", "<div class=\"note\">\n\n    indented <b>html</b>\n</div>" },
        .resolve_link = Rewriter.resolve,
    });

    try expectContains(res.html, "<h2 id=\"setup\">Install</h2>");
    try std.testing.expectEqualStrings("setup", res.toc[0].id);
    try expectContains(res.html, "Line one<br>\nline two with <kbd>Ctrl</kbd> inline.");
    // Block placeholder: emitted verbatim (no <p>, no code block from the indented line), even with raw_html off.
    try expectContains(res.html, "<div class=\"note\">\n\n    indented <b>html</b>\n</div>\n");
    try expectAbsent(res.html, "<p><div");
    try expectContains(res.plain_text, "indented html");
    try expectContains(res.html, "<a href=\"/resolved/guide.md\">the guide</a>");
    try expectContains(res.html, "<img src=\"logo.png\"");

    // Pathologically deep containers and emphasis must not overflow the stack.
    var deep: std.ArrayList(u8) = .empty;
    try deep.appendNTimes(a, '>', 5000);
    try deep.appendSlice(a, " deep quote\n\n");
    try deep.appendNTimes(a, '*', 3);
    for (0..2000) |_| try deep.appendSlice(a, "*a ");
    const deep_res = try cm.render(a, deep.items, .{});
    try expectContains(deep_res.plain_text, "deep quote");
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

    const res = try cm.render(a, md, .{});
    // CHANGED: CommonMark ends a `<div>` HTML block (type 6) at the blank line; the next
    // line starts a second HTML block. Same markup, but the blank line itself is not copied.
    // Old expectation: "<div class=\"box\">\n  <p>First block</p>\n\n  <p>Second block after blank line</p>\n</div>"
    try expectContains(res.html, "<div class=\"box\">\n  <p>First block</p>\n  <p>Second block after blank line</p>\n</div>");
    try expectContains(res.html, "<pre>\nline 1\n\nline 2\n</pre>");
    try expectContains(res.html, "<!--\nmultiline\n\ncomment\n-->");
    try expectContains(res.html, "<em>outer <em>inner</em> outer</em>");
    try expectContains(res.html, "<strong><em>both</em></strong>");
    try expectContains(res.html, "snake_case_ident");
}

// ───────────── strict-mode behaviour the 652 examples do not pin down ─────────────

test "CommonMark corner cases found by differential testing against commonmark.js" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_][2][]const u8{
        // A failed search for a ``` closer must not hide later, shorter code spans.
        .{ "```a `` ` `` b `` ` ``\n", "<p>```a <code>`</code> b <code>`</code></p>\n" },
        .{ "`a` ``b`` ```c``` ``d` `e``\n", "<p><code>a</code> <code>b</code> <code>c</code> <code>d` `e</code></p>\n" },
        // An unterminated HTML block keeps its trailing blank lines.
        .{ "<pre>\na\n\n", "<pre>\na\n\n" },
        .{ "- <!--\n  x\n\n- b\n", "<ul>\n<li>\n<!--\nx\n\n</li>\n<li>b</li>\n</ul>\n" },
        // A paragraph of link reference definitions renders nothing but still counts as a
        // block: the item stays open across the blank line and the list is loose.
        .{ "* [a]: /u\n\n  b\n", "<ul>\n<li>\n<p>b</p>\n</li>\n</ul>\n" },
        .{ "1. [a]: /u\n\n\n    c\n", "<ol>\n<li>\n<p>c</p>\n</li>\n</ol>\n" },
        .{ "- [a]: /u\n- b\n", "<ul>\n<li></li>\n<li>b</li>\n</ul>\n" },
        // The first definition wins, in document order, and tabs may surround the destination.
        .{ "[a]: /first\n\n[a]: /second\n---\n\n[a]\n", "<hr />\n<p><a href=\"/first\">a</a></p>\n" },
        .{ "[a]:\t/u\t\n\n[a]\n", "<p><a href=\"/u\">a</a></p>\n" },
        // Astral symbols are punctuation for the flanking rules; NBSP is whitespace.
        .{ "\xF0\x9F\x98\x80_(b)_\xC3\xB7\n", "<p>\xF0\x9F\x98\x80<em>(b)</em>\xC3\xB7</p>\n" },
        .{ "*\xC2\xA0a\xC2\xA0*\n", "<p>*\xC2\xA0a\xC2\xA0*</p>\n" },
        // Image descriptions are plain text: no tags, line breaks become spaces.
        .{ "![a <b>c</b>\n*d* `e`](u)\n", "<p><img src=\"u\" alt=\"a &lt;b&gt;c&lt;/b&gt; d e\" /></p>\n" },
        // Destinations are percent-encoded once; existing escapes survive.
        .{ "[a](<b c>) [d](e%20f\xC3\xA4\\*) <http://g.h/\xC3\xB6?i=j&k>\n", "<p><a href=\"b%20c\">a</a> <a href=\"e%20f%C3%A4*\">d</a> <a href=\"http://g.h/%C3%B6?i=j&amp;k\">http://g.h/\xC3\xB6?i=j&amp;k</a></p>\n" },
    };
    for (cases) |case| {
        const res = try cm.render(a, case[0], .{ .strict = true });
        try std.testing.expectEqualStrings(case[1], res.html);
    }
}

// ───────────── Cairn extensions (default mode) ─────────────

const fragments = [_][]const u8{ "<kbd>K</kbd>", "<figure>\n\n    <img src=\"a.png\">\n</figure>" };

test "placeholders: block and inline, containers, raw_html off, never re-parsed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const token = try cm.placeholderToken(a, 12);
    try std.testing.expectEqualStrings("\x0012\x00", token);

    const md = "Press \x000\x00 *now*\n\x001\x00\ntail\n\n> \x001\x00\n\n- \x000\x00\n- item \x000\x00\n\n  \x001\x00  \n\nmissing \x007\x00 and stray \x00 nul\n\n\x007\x00\n";
    for ([_]bool{ true, false }) |raw| {
        const res = try cm.render(a, md, .{ .raw_html = raw, .placeholders = &fragments });
        // Inline token: verbatim inside the paragraph.
        try expectContains(res.html, "<p>Press <kbd>K</kbd> <em>now</em></p>\n");
        // A line holding only a token is a block: it interrupts the paragraph and is not wrapped or re-parsed.
        try expectContains(res.html, "</p>\n<figure>\n\n    <img src=\"a.png\">\n</figure>\n<p>tail</p>\n");
        try expectAbsent(res.html, "<pre>");
        try expectAbsent(res.html, "&lt;");
        try expectContains(res.html, "<blockquote>\n<figure>\n\n    <img src=\"a.png\">\n</figure>\n</blockquote>\n");
        try expectContains(res.html, "<li>\n<kbd>K</kbd>\n</li>\n");
        try expectContains(res.html, "<p>item <kbd>K</kbd></p>\n<figure>");
        // Unknown index renders nothing; a stray NUL is dropped.
        try expectContains(res.html, "<p>missing  and stray  nul</p>\n");
        try expectAbsent(res.html, "\x00");
        try expectContains(res.plain_text, "Press K now");
    }

    // strict mode has no placeholders: NUL becomes U+FFFD as the spec requires.
    const strict = try cm.render(a, "a\x000\x00b\n", .{ .strict = true, .placeholders = &fragments });
    try std.testing.expectEqualStrings("<p>a\xEF\xBF\xBD0\xEF\xBF\xBDb</p>\n", strict.html);
}

test "heading ids: slugs, de-duplication, explicit {#id}, TOC, setext" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const md =
        \\# Getting *Started* `now` & <b>then</b>
        \\
        \\## API {#api}
        \\
        \\## API
        \\
        \\### API ###
        \\
        \\Setext title {#custom-id}
        \\-----------
        \\
        \\> #### In a quote
        \\
        \\###### Über uns {#not valid}
    ;
    const res = try cm.render(a, md, .{});
    try expectContains(res.html, "<h1 id=\"getting-started-now-then\">Getting <em>Started</em> <code>now</code> &amp; <b>then</b></h1>\n");
    try expectContains(res.html, "<h2 id=\"api\">API</h2>\n<h2 id=\"api-2\">API</h2>\n<h3 id=\"api-3\">API</h3>\n");
    try expectContains(res.html, "<h2 id=\"custom-id\">Setext title</h2>\n");
    try expectContains(res.html, "<blockquote>\n<h4 id=\"in-a-quote\">In a quote</h4>\n</blockquote>\n");
    try expectContains(res.html, "<h6 id=\"Über-uns-not-valid\">Über uns {#not valid}</h6>\n");
    try std.testing.expectEqual(@as(usize, 7), res.toc.len);
    try std.testing.expectEqual(@as(u8, 1), res.toc[0].level);
    try std.testing.expectEqualStrings("Getting Started now & then", res.toc[0].text);
    try std.testing.expectEqualStrings("api-3", res.toc[3].id);
    try std.testing.expectEqualStrings("Setext title", res.toc[4].text);
    try std.testing.expectEqual(@as(u8, 4), res.toc[5].level);

    const strict = try cm.render(a, "## API {#api}\n", .{ .strict = true });
    try std.testing.expectEqualStrings("<h2>API {#api}</h2>\n", strict.html);
    try std.testing.expectEqual(@as(usize, 0), strict.toc.len);
}

test "GFM tables" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const md =
        \\Lead-in text
        \\| Left | Center | Right | Plain |
        \\| :--- | :----: | ----: | ----- |
        \\| *a*  | `x\|y` | 1 \| 2 | [l](u) |
        \\| short |
        \\| a | b | c | d | extra |
        \\not a row
        \\
        \\a | b
        \\- | -
        \\1 | 2
        \\> quote ends | the table
        \\
        \\| not | a table |
        \\| --- |
        \\
        \\    | code | block |
        \\    | ---- | ----- |
    ;
    const res = try cm.render(a, md, .{});
    try expectContains(res.html, "<p>Lead-in text</p>\n<table>\n<thead>\n<tr>\n" ++
        "<th style=\"text-align:left\">Left</th>\n<th style=\"text-align:center\">Center</th>\n" ++
        "<th style=\"text-align:right\">Right</th>\n<th>Plain</th>\n</tr>\n</thead>\n<tbody>\n");
    try expectContains(res.html, "<tr>\n<td style=\"text-align:left\"><em>a</em></td>\n<td style=\"text-align:center\"><code>x|y</code></td>\n" ++
        "<td style=\"text-align:right\">1 | 2</td>\n<td><a href=\"u\">l</a></td>\n</tr>\n");
    // Short rows are padded, long rows truncated to the header width.
    try expectContains(res.html, "<td style=\"text-align:left\">short</td>\n<td style=\"text-align:center\"></td>\n<td style=\"text-align:right\"></td>\n<td></td>\n");
    try expectContains(res.html, "<td>d</td>\n</tr>\n</tbody>\n</table>\n<p>not a row</p>\n");
    try expectAbsent(res.html, "extra");
    // Pipe-less outer edges, table interrupted by another block.
    try expectContains(res.html, "<table>\n<thead>\n<tr>\n<th>a</th>\n<th>b</th>\n</tr>\n</thead>\n<tbody>\n<tr>\n<td>1</td>\n<td>2</td>\n</tr>\n</tbody>\n</table>\n<blockquote>\n<p>quote ends | the table</p>\n</blockquote>\n");
    // Column count mismatch: stays a paragraph. Indented: code.
    try expectContains(res.html, "<p>| not | a table |\n| --- |</p>\n");
    try expectContains(res.html, "<pre><code>| code | block |\n| ---- | ----- |\n</code></pre>\n");
    try expectContains(res.plain_text, "Left Center Right Plain a x|y 1 | 2 l short");

    const strict = try cm.render(a, "| a |\n|---|\n", .{ .strict = true });
    try std.testing.expectEqualStrings("<p>| a |\n|---|</p>\n", strict.html);
}

test "task lists, strikethrough, bare URL autolinks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const tight = try cm.render(a, "- [ ] todo ~~old~~\n- [x] done\n- [X] also\n- [y] no\n- plain\n1. [ ] ordered\n", .{});
    try std.testing.expectEqualStrings(
        "<ul>\n" ++
            "<li class=\"task-list-item\"><input type=\"checkbox\" disabled> todo <del>old</del></li>\n" ++
            "<li class=\"task-list-item\"><input type=\"checkbox\" disabled checked> done</li>\n" ++
            "<li class=\"task-list-item\"><input type=\"checkbox\" disabled checked> also</li>\n" ++
            "<li>[y] no</li>\n<li>plain</li>\n</ul>\n" ++
            "<ol>\n<li class=\"task-list-item\"><input type=\"checkbox\" disabled> ordered</li>\n</ol>\n",
        tight.html,
    );
    const loose = try cm.render(a, "- [x] one\n\n- [ ] two\n  - [ ] sub\n", .{});
    try std.testing.expectEqualStrings(
        "<ul>\n<li class=\"task-list-item\">\n<p><input type=\"checkbox\" disabled checked> one</p>\n</li>\n" ++
            "<li class=\"task-list-item\">\n<p><input type=\"checkbox\" disabled> two</p>\n" ++
            "<ul>\n<li class=\"task-list-item\"><input type=\"checkbox\" disabled> sub</li>\n</ul>\n</li>\n</ul>\n",
        loose.html,
    );

    const strike = try cm.render(a, "~~gone~~ ~single~ ~~~three~~~ a~~b~~c ~~*x*~~ **~~y~~** ~~ spaced ~~ ~~open\n", .{});
    try std.testing.expectEqualStrings(
        "<p><del>gone</del> ~single~ ~~~three~~~ a<del>b</del>c <del><em>x</em></del> <strong><del>y</del></strong> ~~ spaced ~~ ~~open</p>\n",
        strike.html,
    );

    const urls = try cm.render(a,
        \\See https://cairn.dev/docs?a=1&b=2. Also (http://x.y/z), https://en.wikipedia.org/wiki/Zig_(language)!
        \\**https://a.b/c** xhttps://no.link http://  [https://in.link](dest) [see https://x.y/]
        \\`https://code.span` <https://angle.link> "https://quoted.example/path"
    , .{});
    try expectContains(urls.html, "See <a href=\"https://cairn.dev/docs?a=1&amp;b=2\">https://cairn.dev/docs?a=1&amp;b=2</a>. Also (<a href=\"http://x.y/z\">http://x.y/z</a>), ");
    try expectContains(urls.html, "<a href=\"https://en.wikipedia.org/wiki/Zig_(language)\">https://en.wikipedia.org/wiki/Zig_(language)</a>!");
    try expectContains(urls.html, "<strong><a href=\"https://a.b/c\">https://a.b/c</a></strong> xhttps://no.link http:// ");
    // No link inside a link; a bracketed URL stops at the bracket.
    try expectContains(urls.html, "<a href=\"dest\">https://in.link</a> [see <a href=\"https://x.y/\">https://x.y/</a>]");
    try expectContains(urls.html, "<code>https://code.span</code> <a href=\"https://angle.link\">https://angle.link</a> &quot;<a href=\"https://quoted.example/path\">https://quoted.example/path</a>&quot;");

    const strict = try cm.render(a, "- [x] ~~a~~ https://x.y\n", .{ .strict = true });
    try std.testing.expectEqualStrings("<ul>\n<li>[x] ~~a~~ https://x.y</li>\n</ul>\n", strict.html);
}

test "footnotes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const md =
        \\First[^b], second[^a], first again[^b], unknown[^nope].
        \\[^a]: Alpha *note*
        \\    continued line
        \\[^b]: Beta, see [^c]
        \\
        \\[^c]: Gamma
        \\[^unused]: Never referenced
        \\
        \\```
        \\[^a]: inside code
        \\```
    ;
    const res = try cm.render(a, md, .{});
    try expectContains(res.html, "<p>First<sup id=\"fnref-1\"><a href=\"#fn-1\" class=\"footnote-ref\">1</a></sup>, " ++
        "second<sup id=\"fnref-2\"><a href=\"#fn-2\" class=\"footnote-ref\">2</a></sup>, " ++
        "first again<sup id=\"fnref-1\"><a href=\"#fn-1\" class=\"footnote-ref\">1</a></sup>, unknown[^nope].</p>\n");
    try expectContains(res.html, "<pre><code>[^a]: inside code\n</code></pre>\n" ++
        "<section class=\"footnotes\" role=\"doc-endnotes\">\n<hr>\n<ol>\n" ++
        "<li id=\"fn-1\">Beta, see <sup id=\"fnref-3\"><a href=\"#fn-3\" class=\"footnote-ref\">3</a></sup> " ++
        "<a href=\"#fnref-1\" class=\"footnote-backref\" aria-label=\"Back to reference 1\">&#8617;</a></li>\n" ++
        "<li id=\"fn-2\">Alpha <em>note</em> continued line <a href=\"#fnref-2\" class=\"footnote-backref\" aria-label=\"Back to reference 2\">&#8617;</a></li>\n" ++
        "<li id=\"fn-3\">Gamma <a href=\"#fnref-3\" class=\"footnote-backref\" aria-label=\"Back to reference 3\">&#8617;</a></li>\n" ++
        "</ol>\n</section>\n");
    try expectAbsent(res.html, "Never referenced");
    try expectContains(res.plain_text, "Alpha note continued line");

    const strict = try cm.render(a, "x[^a]\n\n[^a]: y\n", .{ .strict = true });
    try std.testing.expectEqualStrings("<p>x<a href=\"y\">^a</a></p>\n", strict.html);
}

test "<!--more--> summary split and automatic summary" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    for ([_][]const u8{ "<!--more-->", "<!-- more -->", "  <!--more-->  " }) |marker| {
        const md = try std.fmt.allocPrint(a, "# Title\n\nIntro *text*\n{s}\nRest of the post.\n\n> <!--more-->\n\n<!--more-->\n", .{marker});
        for ([_]bool{ true, false }) |raw| {
            const res = try cm.render(a, md, .{ .raw_html = raw });
            try std.testing.expectEqualStrings("<h1 id=\"title\">Title</h1>\n<p>Intro <em>text</em></p>\n", res.summary_html);
            try std.testing.expectEqualStrings("<h1 id=\"title\">Title</h1>\n<p>Intro <em>text</em></p>\n<p>Rest of the post.</p>\n<blockquote>\n</blockquote>\n", res.html);
        }
    }

    // Not a marker: stays an ordinary HTML comment / code.
    const kept = try cm.render(a, "<!--more--> trailing\n\n    <!--more-->x\n\n```\n<!--more-->\n```\n", .{});
    try expectContains(kept.html, "<!--more--> trailing\n<pre><code>&lt;!--more--&gt;x\n</code></pre>\n<pre><code>&lt;!--more--&gt;\n</code></pre>\n");
    try expectContains(kept.summary_html, "<p>");

    // Without a marker: escaped plain text, cut at a word boundary.
    const auto = try cm.render(a, "Alpha <b>beta</b> & gamma delta epsilon zeta eta theta iota kappa.\n", .{ .summary_length = 30 });
    try std.testing.expectEqualStrings("<p>Alpha beta &amp; gamma delta...</p>", auto.summary_html);
    const short = try cm.render(a, "Tiny *post*.\n", .{});
    try std.testing.expectEqualStrings("<p>Tiny post.</p>", short.summary_html);
    try std.testing.expectEqualStrings("Tiny post.", short.plain_text);
    try std.testing.expectEqual(@as(usize, 2), short.word_count);
    try std.testing.expectEqual(@as(usize, 1), short.reading_time_minutes);
    const empty = try cm.render(a, "", .{});
    try std.testing.expectEqualStrings("", empty.summary_html);
    try std.testing.expectEqual(@as(usize, 0), empty.reading_time_minutes);

    var long: std.ArrayList(u8) = .empty;
    for (0..231) |_| try long.appendSlice(a, "word ");
    const timed = try cm.render(a, long.items, .{});
    try std.testing.expectEqual(@as(usize, 231), timed.word_count);
    try std.testing.expectEqual(@as(usize, 2), timed.reading_time_minutes);

    const strict = try cm.render(a, "a\n\n<!--more-->\n\nb\n", .{ .strict = true });
    try std.testing.expectEqualStrings("<p>a</p>\n<!--more-->\n<p>b</p>\n", strict.html);
}

test "link resolver: rewriting and intrinsic image dimensions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const Resolver = struct {
        calls: usize = 0,

        fn resolve(ctx: ?*anyopaque, allocator: std.mem.Allocator, url: []const u8, is_image: bool) anyerror!?cm.ResolvedLink {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            if (std.mem.startsWith(u8, url, "http")) return null;
            if (!is_image) return .{ .url = try std.fmt.allocPrint(allocator, "/site/{s}", .{url}) };
            if (std.mem.eql(u8, url, "nosize.png")) return .{ .url = "/img/nosize.png" };
            return .{ .url = try std.fmt.allocPrint(allocator, "/img/{s}", .{url}), .width = 640, .height = 480 };
        }
    };
    var state = Resolver{};
    const md =
        \\![A *cat* & dog](cat.png "The \"cat\"") ![n](nosize.png) ![ext](https://x.y/z.png)
        \\[page](other.md#frag) [ref][r] [ext](https://x.y/) <https://auto.link>
        \\
        \\[r]: <my page.md> 'T'
    ;
    const res = try cm.render(a, md, .{ .resolve_link = Resolver.resolve, .link_ctx = &state });
    try expectContains(res.html, "<img src=\"/img/cat.png\" alt=\"A cat &amp; dog\" title=\"The &quot;cat&quot;\" width=\"640\" style=\"aspect-ratio:640/480\" loading=\"lazy\" decoding=\"async\">");
    try expectContains(res.html, "<img src=\"/img/nosize.png\" alt=\"n\" loading=\"lazy\" decoding=\"async\">");
    try expectContains(res.html, "<img src=\"https://x.y/z.png\" alt=\"ext\" loading=\"lazy\" decoding=\"async\">");
    try expectContains(res.html, "<a href=\"/site/other.md#frag\">page</a> <a href=\"/site/my%20page.md\" title=\"T\">ref</a> <a href=\"https://x.y/\">ext</a> <a href=\"https://auto.link\">https://auto.link</a>");
    // The resolver sees destinations of links and images, not autolinks.
    try std.testing.expectEqual(@as(usize, 6), state.calls);
    try expectContains(res.plain_text, "A cat & dog n ext page ref ext https://auto.link");

    const strict = try cm.render(a, "![a](cat.png)\n", .{ .strict = true, .resolve_link = Resolver.resolve, .link_ctx = &state });
    try std.testing.expectEqualStrings("<p><img src=\"/img/cat.png\" alt=\"a\" width=\"640\" style=\"aspect-ratio:640/480\" /></p>\n", strict.html);
}

test "raw_html = false escapes HTML blocks and inline HTML" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const md =
        \\<script>alert("x")</script>
        \\
        \\<div onclick="evil()">
        \\*not markdown*
        \\</div>
        \\
        \\Inline <b onmouseover="x">bold *em*</b> <!-- c --> <?pi?> and <https://ok.link> & 'q'
    ;
    const off = try cm.render(a, md, .{ .raw_html = false });
    try std.testing.expectEqualStrings(
        "&lt;script&gt;alert(&quot;x&quot;)&lt;/script&gt;\n" ++
            "&lt;div onclick=&quot;evil()&quot;&gt;\n*not markdown*\n&lt;/div&gt;\n" ++
            "<p>Inline &lt;b onmouseover=&quot;x&quot;&gt;bold <em>em</em>&lt;/b&gt; &lt;!-- c --&gt; &lt;?pi?&gt; and " ++
            "<a href=\"https://ok.link\">https://ok.link</a> &amp; &#39;q&#39;</p>\n",
        off.html,
    );
    try expectAbsent(off.html, "<script");
    try expectAbsent(off.html, "<b ");

    const on = try cm.render(a, md, .{});
    try expectContains(on.html, "<script>alert(\"x\")</script>\n<div onclick=\"evil()\">\n*not markdown*\n</div>\n");
    try expectContains(on.html, "Inline <b onmouseover=\"x\">bold <em>em</em></b> <!-- c --> <?pi?> and ");
    // Tags are stripped from plain text either way.
    try expectContains(on.plain_text, "Inline bold em and https://ok.link & 'q'");
}

test "default-mode HTML flavour: void tags, lazy images, code blocks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const md = "a  \nb\\\nc\n\n---\n\n![i](p.png)\n\n```c++ title=\"x\"\nint a;\n```\n\n    indented <tag>\n";
    const res = try cm.render(a, md, .{ .highlight_code = false });
    try std.testing.expectEqualStrings(
        "<p>a<br>\nb<br>\nc</p>\n<hr>\n<p><img src=\"p.png\" alt=\"i\" loading=\"lazy\" decoding=\"async\"></p>\n" ++
            "<pre><code class=\"language-c++\">int a;\n</code></pre>\n<pre><code>indented &lt;tag&gt;\n</code></pre>\n",
        res.html,
    );
    const strict = try cm.render(a, md, .{ .strict = true });
    try std.testing.expectEqualStrings(
        "<p>a<br />\nb<br />\nc</p>\n<hr />\n<p><img src=\"p.png\" alt=\"i\" /></p>\n" ++
            "<pre><code class=\"language-c++\">int a;\n</code></pre>\n<pre><code>indented &lt;tag&gt;\n</code></pre>\n",
        strict.html,
    );
    try expectContains(res.plain_text, "a b c i int a; indented <tag>");

    // CRLF and lone CR line endings.
    const crlf = try cm.render(a, "# T\r\n\r\npara\rmore\r\n", .{ .strict = true });
    try std.testing.expectEqualStrings("<h1>T</h1>\n<p>para\nmore</p>\n", crlf.html);
}

// ───────────── robustness ─────────────

fn repeat(a: std.mem.Allocator, chunk: []const u8, n: usize) ![]u8 {
    const out = try a.alloc(u8, chunk.len * n);
    for (0..n) |i| @memcpy(out[i * chunk.len ..][0..chunk.len], chunk);
    return out;
}

fn nowNs() i96 {
    return std.Io.Clock.awake.now(std.testing.io).toNanoseconds();
}

test "pathological inputs stay linear and never overflow the stack" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const n = 20_000;

    var cases: std.ArrayList(struct { name: []const u8, src: []const u8 }) = .empty;
    const simple = [_][]const u8{
        "*a **a ",   "a_ ",      "_a ",      "a]",           "[a",        "*a_ ",          "c* ",       "[ a_",     "[ (](",
        "![[]()",    "[",        "]",        "> ",           ">",         "`",             "`a",        "``a`",     "[a](<b",
        "[a](b",     "[a](b \"", "[a](b (",  "<!--",         "<?",        "<!A",           "<![CDATA[", "<a ",      "<a b=\"",
        "<a b='c' ", "</a ",     "&",        "&a",           "&#",        "[^",            "[^a]",      "![",       "\\",
        "* ",        "- ",       "1. ",      "+ - ",         "|",         "| a ",          "~~",        "~~a ",     "https://",
        "http://x)", ":",        "<a@b",     "<a:",          "\x00",      "\x001",         "\t",        "\t>",      "=",
        "[a]: <",    "[a]:\n",   "[a]: b\n", "[a]\n",        "- a\n\n",   "    a\n\n",     "```\n",     "~~~ a\n",  "<div>\n\n",
        "# ",        "a\n===\n", "a\n---\n", "| a |\n|-|\n", "\n",        " \n",           "\xff",      "\xe2\x82",
        "é*",
        "**a* ",     "*a** ",    "***",      "_*_ ",         "[![",       "]]](",          "[a][",      "[a][b]",   "![a](b)",
        "[a](b)",    "[[a](b)",  "{#a}",     "[ ] ",         "- [ ] a\n", "<!--more-->\n", "a  \n",     "a\\\n",
    };
    for (simple) |chunk| try cases.append(a, .{ .name = chunk, .src = try repeat(a, chunk, n) });

    // Classic cmark / commonmark.js stress cases.
    try cases.append(a, .{ .name = "nested strong emph", .src = try std.mem.concat(a, u8, &.{ try repeat(a, "*a **a ", n), "b", try repeat(a, " a** a*", n) }) });
    try cases.append(a, .{ .name = "openers and closers multiple of 3", .src = try std.mem.concat(a, u8, &.{ "a**b", try repeat(a, "c* ", n) }) });
    try cases.append(a, .{ .name = "nested brackets", .src = try std.mem.concat(a, u8, &.{ try repeat(a, "[", n), "a", try repeat(a, "]", n) }) });
    try cases.append(a, .{ .name = "nested images then links", .src = try std.mem.concat(a, u8, &.{ try repeat(a, "![", n), try repeat(a, "[a](b)", n) }) });
    try cases.append(a, .{ .name = "open emphasis then links", .src = try std.mem.concat(a, u8, &.{ try repeat(a, "*a ", n), try repeat(a, "[a](b)", n) }) });
    try cases.append(a, .{ .name = "brackets with reference defs", .src = try std.mem.concat(a, u8, &.{ "[a]: /u\n\n", try repeat(a, "[", n), try repeat(a, "a]", n), try repeat(a, "[a][x]", n) }) });
    try cases.append(a, .{ .name = "footnote refs", .src = try std.mem.concat(a, u8, &.{ "[^a]: note\n\n", try repeat(a, "[^a][^", n) }) });
    try cases.append(a, .{ .name = "long unterminated title in definition", .src = try std.mem.concat(a, u8, &.{ "[a]: /u \"", try repeat(a, "x\n", n) }) });
    try cases.append(a, .{ .name = "table with many cells", .src = try std.mem.concat(a, u8, &.{ try repeat(a, "|a", 2000), "\n", try repeat(a, "|-", 2000), "\n", try repeat(a, try std.mem.concat(a, u8, &.{ try repeat(a, "|`x`", 200), "\n" }), 200) }) });
    {
        var ticks: std.ArrayList(u8) = .empty;
        for (1..1500) |i| {
            try ticks.append(a, 'e');
            try ticks.appendNTimes(a, '`', i);
        }
        try cases.append(a, .{ .name = "backtick runs of growing length", .src = ticks.items });
        var lists: std.ArrayList(u8) = .empty;
        for (0..600) |i| {
            try lists.appendNTimes(a, ' ', i * 2);
            try lists.appendSlice(a, "* a\n");
        }
        try cases.append(a, .{ .name = "deeply nested lists", .src = lists.items });
        var quotes: std.ArrayList(u8) = .empty;
        for (0..400) |i| {
            try quotes.appendNTimes(a, '>', i);
            try quotes.appendSlice(a, " a\n");
        }
        try cases.append(a, .{ .name = "staircase of block quotes", .src = quotes.items });
    }

    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    var worst_ns: i96 = 0;
    var worst: []const u8 = "";
    var total_ns: i96 = 0;
    for (cases.items) |case| {
        for ([_]cm.Options{ .{}, .{ .strict = true }, .{ .raw_html = false, .placeholders = &fragments } }) |opts| {
            _ = scratch.reset(.retain_capacity);
            const start = nowNs();
            const res = try cm.render(scratch.allocator(), case.src, opts);
            const elapsed = nowNs() - start;
            total_ns += elapsed;
            if (elapsed > worst_ns) {
                worst_ns = elapsed;
                worst = case.name;
            }
            try std.testing.expect(res.html.len < 64 * case.src.len + 4096);
        }
    }
    // Quadratic behaviour on any of these would take minutes; linear takes milliseconds.
    try std.testing.expect(worst_ns < 5 * std.time.ns_per_s);

    // Container nesting is capped; the surplus markers stay text.
    const deep = try cm.render(a, try std.mem.concat(a, u8, &.{ try repeat(a, ">", 5000), " deep\n" }), .{ .strict = true });
    try std.testing.expectEqual(@as(usize, 64), std.mem.count(u8, deep.html, "<blockquote>"));
    try expectContains(deep.html, "&gt;&gt;&gt; deep</p>");
}

/// Fragments that exercise parser edge cases far more often than uniform noise would
/// (same set as src/fuzz_test.zig).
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

fn generate(random: std.Random, buf: *std.ArrayList(u8), gpa: std.mem.Allocator, atoms: []const []const u8, max_atoms: usize) ![]const u8 {
    buf.clearRetainingCapacity();
    const count = random.uintLessThan(usize, max_atoms) + 1;
    for (0..count) |_| try buf.appendSlice(gpa, atoms[random.uintLessThan(usize, atoms.len)]);
    return buf.items;
}

/// Extra fragments aimed at the CommonMark block and inline machinery.
const commonmark_atoms = [_][]const u8{
    "  ",         "   ",         "\t- ",          "* ",            "+ ",          "2. ",   "10) ",        "-\n",     "> > ",      ">\t",
    "***",        "___",         "* * *",         "- - -",         "=",           "-",     "#",           "###### ", "####### ",  " #\n",
    "```zig\n",   "````",        "~~~~\n",        "`` ` ``",       "<a b=\"c\">", "</a>",  "<b>",         "<br/>",   "<?x",       "?>",
    "<!X",        "<![CDATA[",   "]]>",           "<a:b>",         "<https://x>", "[a]",   "[a][]",       "[a][a]",  "[a]: /u\n", "[a]: </u> \"t\"\n",
    "[a]: /u 't", "(/u)",        "(<u> (t))",     "(u \"t\")",     "![a]",        "&#35;", "&#x1F600;",   "&nbsp;",  "&bogus;",   "\\*",
    "\\\n",
    "ẞ",
    "£",
    "\u{a0}",     "|",           "|-|-|\n",       "| a | b |\n",   ":-:",         "\\|",   "[ ] ",        "[x] ",    "[^a]",      "[^a]: n\n",
    "    c\n",    "\x001\x00\n", "<!--more-->\n", "<!-- more -->", "{#x}",        "://",   "http://a.b)", "\r",      "\n\n\n",    " \n",
    "x",          "y z",
};

/// Kept small for routine runs; raise to 200_000+ for a soak (done once before hand-off).
const fuzz_rounds = 5_000;

test "renderer survives structured noise" {
    var prng = std.Random.DefaultPrng.init(0xC41A);
    const random = prng.random();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();

    for (0..fuzz_rounds) |round| {
        defer _ = scratch.reset(.retain_capacity);
        const a = scratch.allocator();
        const atoms: []const []const u8 = if (round % 3 == 2) &(markdown_atoms ++ commonmark_atoms) else &markdown_atoms;
        const src = try generate(random, &buf, std.testing.allocator, atoms, 60);
        const res = try cm.render(a, src, .{
            .raw_html = round % 2 == 0,
            .summary_length = 1 + round % 80,
            .placeholders = &.{"<i>fragment</i>"},
            .highlight_code = round % 3 == 0,
        });
        try std.testing.expect(res.plain_text.len <= src.len + 64 * 16);
        const strict = try cm.render(a, src, .{ .strict = true, .raw_html = round % 4 != 0 });
        try std.testing.expect(std.mem.indexOfScalar(u8, strict.html, 0) == null);
    }
}
