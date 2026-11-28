const std = @import("std");
const html = @import("../html.zig");

const Language = enum {
    plain,
    zig,
    c_like,
    rust,
    go,
    js,
    python,
    shell,
    html,
    css,
    json,
    toml,
    yaml,
    sql,
    markdown,
    ruby,
    lua,
    diff,
};

const language_map = std.StaticStringMap(Language).initComptime(.{
    .{ "zig", .zig },
    .{ "c", .c_like },
    .{ "cpp", .c_like },
    .{ "c++", .c_like },
    .{ "h", .c_like },
    .{ "hpp", .c_like },
    .{ "java", .c_like },
    .{ "csharp", .c_like },
    .{ "cs", .c_like },
    .{ "kotlin", .c_like },
    .{ "kt", .c_like },
    .{ "swift", .c_like },
    .{ "php", .c_like },
    .{ "scala", .c_like },
    .{ "dart", .c_like },
    .{ "objc", .c_like },
    .{ "rust", .rust },
    .{ "rs", .rust },
    .{ "go", .go },
    .{ "golang", .go },
    .{ "js", .js },
    .{ "javascript", .js },
    .{ "ts", .js },
    .{ "typescript", .js },
    .{ "jsx", .js },
    .{ "tsx", .js },
    .{ "py", .python },
    .{ "python", .python },
    .{ "sh", .shell },
    .{ "bash", .shell },
    .{ "shell", .shell },
    .{ "zsh", .shell },
    .{ "fish", .shell },
    .{ "console", .shell },
    .{ "dockerfile", .shell },
    .{ "docker", .shell },
    .{ "makefile", .shell },
    .{ "make", .shell },
    .{ "html", .html },
    .{ "xml", .html },
    .{ "svg", .html },
    .{ "css", .css },
    .{ "scss", .css },
    .{ "json", .json },
    .{ "jsonc", .json },
    .{ "toml", .toml },
    .{ "ini", .toml },
    .{ "conf", .toml },
    .{ "ruby", .ruby },
    .{ "rb", .ruby },
    .{ "lua", .lua },
    .{ "diff", .diff },
    .{ "patch", .diff },
    .{ "yaml", .yaml },
    .{ "yml", .yaml },
    .{ "sql", .sql },
    .{ "md", .markdown },
    .{ "markdown", .markdown },
});

fn resolveLanguage(lang_raw: []const u8) Language {
    const lang = std.mem.trim(u8, lang_raw, " \t\r\n");
    if (lang.len == 0 or lang.len > 16) return .plain;
    var buf: [16]u8 = undefined;
    return language_map.get(std.ascii.lowerString(&buf, lang)) orelse .plain;
}

pub fn highlight(allocator: std.mem.Allocator, code: []const u8, lang_name: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, code.len * 2);
    try appendHighlighted(&out, allocator, code, lang_name);
    return out.toOwnedSlice(allocator);
}

pub fn appendHighlighted(out: *std.ArrayList(u8), allocator: std.mem.Allocator, code: []const u8, lang_name: []const u8) !void {
    const lang = resolveLanguage(lang_name);
    switch (lang) {
        .plain => try html.appendEscaped(out, allocator, code),
        .html => try highlightHtml(out, allocator, code),
        .css => try highlightCss(out, allocator, code),
        .json => try highlightJson(out, allocator, code),
        .toml => try highlightToml(out, allocator, code),
        .yaml => try highlightYaml(out, allocator, code),
        .markdown => try highlightMarkdown(out, allocator, code),
        .diff => try highlightDiff(out, allocator, code),
        .zig, .c_like, .rust, .go, .js, .python, .shell, .sql, .ruby, .lua => try highlightCode(out, allocator, code, lang),
    }
}

fn emitSpan(out: *std.ArrayList(u8), allocator: std.mem.Allocator, cls: []const u8, text: []const u8) !void {
    try out.appendSlice(allocator, "<span class=\"");
    try out.appendSlice(allocator, cls);
    try out.appendSlice(allocator, "\">");
    try html.appendEscaped(out, allocator, text);
    try out.appendSlice(allocator, "</span>");
}

fn scanBlockComment(src: []const u8, start: usize) usize {
    var i = start + 2;
    while (i + 1 < src.len and !(src[i] == '*' and src[i + 1] == '/')) : (i += 1) {}
    return if (i + 1 < src.len) i + 2 else src.len;
}

fn highlightCode(out: *std.ArrayList(u8), allocator: std.mem.Allocator, src: []const u8, lang: Language) !void {
    const hash_comment = lang == .python or lang == .shell or lang == .ruby;
    const dash_comment = lang == .sql or lang == .lua;
    const slash_comment = !hash_comment and !dash_comment;
    const block_comment = (slash_comment and lang != .zig) or lang == .sql;
    const backtick_string = lang == .js or lang == .go or lang == .shell;

    var i: usize = 0;
    while (i < src.len) {
        const ch = src[i];

        if ((slash_comment and ch == '/' and i + 1 < src.len and src[i + 1] == '/') or
            (hash_comment and ch == '#') or
            (dash_comment and ch == '-' and i + 1 < src.len and src[i + 1] == '-'))
        {
            const start = i;
            while (i < src.len and src[i] != '\n') : (i += 1) {}
            try emitSpan(out, allocator, "hl-comment", src[start..i]);
            continue;
        }

        if (block_comment and ch == '/' and i + 1 < src.len and src[i + 1] == '*') {
            const start = i;
            i = scanBlockComment(src, start);
            try emitSpan(out, allocator, "hl-comment", src[start..i]);
            continue;
        }

        if (lang == .zig and ch == '\\' and i + 1 < src.len and src[i + 1] == '\\') {
            const start = i;
            while (i < src.len and src[i] != '\n') : (i += 1) {}
            try emitSpan(out, allocator, "hl-string", src[start..i]);
            continue;
        }

        if (lang == .python and (ch == '"' or ch == '\'') and i + 2 < src.len and src[i + 1] == ch and src[i + 2] == ch) {
            const start = i;
            const q = ch;
            i += 3;
            var closed = false;
            while (i + 2 < src.len) : (i += 1) {
                if (src[i] == '\\') {
                    i += 1;
                    continue;
                }
                if (src[i] == q and src[i + 1] == q and src[i + 2] == q) {
                    i += 3;
                    closed = true;
                    break;
                }
            }
            if (!closed) i = src.len;
            try emitSpan(out, allocator, "hl-string", src[start..i]);
            continue;
        }

        if (ch == '"' or ch == '\'' or (backtick_string and ch == '`')) {
            // Rust lifetimes ('a, 'static) are types, not char literals.
            if (lang == .rust and ch == '\'') {
                if (i + 1 < src.len and (std.ascii.isAlphabetic(src[i + 1]) or src[i + 1] == '_') and
                    (i + 2 >= src.len or src[i + 2] != '\''))
                {
                    const start = i;
                    i += 1;
                    while (i < src.len and (std.ascii.isAlphanumeric(src[i]) or src[i] == '_')) : (i += 1) {}
                    try emitSpan(out, allocator, "hl-type", src[start..i]);
                    continue;
                }
            }
            const start = i;
            const q = ch;
            const has_escapes = !((lang == .go and q == '`') or ((lang == .shell or lang == .sql) and q == '\''));
            i += 1;
            while (i < src.len) : (i += 1) {
                if (has_escapes and src[i] == '\\') {
                    i += 1;
                    continue;
                }
                if (src[i] == q) {
                    i += 1;
                    break;
                }
                if (q != '`' and src[i] == '\n') break;
            }
            i = @min(i, src.len);
            try emitSpan(out, allocator, "hl-string", src[start..i]);
            continue;
        }

        if (lang == .zig and ch == '@' and i + 1 < src.len and (std.ascii.isAlphabetic(src[i + 1]) or src[i + 1] == '_')) {
            const start = i;
            i += 1;
            while (i < src.len and (std.ascii.isAlphanumeric(src[i]) or src[i] == '_')) : (i += 1) {}
            try emitSpan(out, allocator, "hl-builtin", src[start..i]);
            continue;
        }

        if (std.ascii.isDigit(ch)) {
            const start = i;
            if (ch == '0' and i + 1 < src.len and (src[i + 1] == 'x' or src[i + 1] == 'X' or src[i + 1] == 'b' or src[i + 1] == 'B' or src[i + 1] == 'o' or src[i + 1] == 'O')) {
                i += 2;
                while (i < src.len and (std.ascii.isHex(src[i]) or src[i] == '_')) : (i += 1) {}
            } else {
                while (i < src.len and (std.ascii.isDigit(src[i]) or src[i] == '_')) : (i += 1) {}
                if (i + 1 < src.len and src[i] == '.' and std.ascii.isDigit(src[i + 1])) {
                    i += 1;
                    while (i < src.len and (std.ascii.isDigit(src[i]) or src[i] == '_')) : (i += 1) {}
                }
                if (i < src.len and (src[i] == 'e' or src[i] == 'E')) {
                    i += 1;
                    if (i < src.len and (src[i] == '+' or src[i] == '-')) i += 1;
                    while (i < src.len and (std.ascii.isDigit(src[i]) or src[i] == '_')) : (i += 1) {}
                }
            }
            try emitSpan(out, allocator, "hl-number", src[start..i]);
            continue;
        }

        if (std.ascii.isAlphabetic(ch) or ch == '_') {
            const start = i;
            while (i < src.len and (std.ascii.isAlphanumeric(src[i]) or src[i] == '_')) : (i += 1) {}
            const word = src[start..i];
            if (isKeyword(lang, word)) {
                try emitSpan(out, allocator, "hl-keyword", word);
            } else if (isType(lang, word)) {
                try emitSpan(out, allocator, "hl-type", word);
            } else if (isBuiltin(lang, word)) {
                try emitSpan(out, allocator, "hl-builtin", word);
            } else {
                try html.appendEscaped(out, allocator, word);
            }
            continue;
        }

        if (isOperatorChar(ch)) {
            const start = i;
            i += 1;
            while (i < src.len and isOperatorChar(src[i]) and i - start < 3) : (i += 1) {
                if (i + 1 < src.len) {
                    if (slash_comment and src[i] == '/' and src[i + 1] == '/') break;
                    if (block_comment and src[i] == '/' and src[i + 1] == '*') break;
                    if (dash_comment and src[i] == '-' and src[i + 1] == '-') break;
                }
            }
            try emitSpan(out, allocator, "hl-operator", src[start..i]);
            continue;
        }

        try html.appendEscaped(out, allocator, src[i .. i + 1]);
        i += 1;
    }
}

fn highlightHtml(out: *std.ArrayList(u8), allocator: std.mem.Allocator, src: []const u8) !void {
    var i: usize = 0;
    while (i < src.len) {
        if (std.mem.startsWith(u8, src[i..], "<!--")) {
            const start = i;
            if (std.mem.indexOfPos(u8, src, i + 4, "-->")) |end| {
                i = end + 3;
            } else {
                i = src.len;
            }
            try emitSpan(out, allocator, "hl-comment", src[start..i]);
            continue;
        }
        if (src[i] == '<') {
            try emitSpan(out, allocator, "hl-punct", "<");
            i += 1;
            if (i < src.len and (src[i] == '/' or src[i] == '!')) {
                try emitSpan(out, allocator, "hl-punct", src[i .. i + 1]);
                i += 1;
            }
            const tag_start = i;
            while (i < src.len and (std.ascii.isAlphanumeric(src[i]) or src[i] == '-' or src[i] == ':' or src[i] == '_')) : (i += 1) {}
            if (i > tag_start) try emitSpan(out, allocator, "hl-tag", src[tag_start..i]);

            while (i < src.len and src[i] != '>') {
                if (std.ascii.isWhitespace(src[i])) {
                    try out.append(allocator, src[i]);
                    i += 1;
                } else if (src[i] == '/' or src[i] == '=') {
                    try emitSpan(out, allocator, "hl-punct", src[i .. i + 1]);
                    i += 1;
                } else if (src[i] == '"' or src[i] == '\'') {
                    const q = src[i];
                    const s_start = i;
                    i += 1;
                    while (i < src.len and src[i] != q) : (i += 1) {}
                    if (i < src.len) i += 1;
                    try emitSpan(out, allocator, "hl-string", src[s_start..i]);
                } else {
                    const a_start = i;
                    while (i < src.len and !std.ascii.isWhitespace(src[i]) and src[i] != '=' and src[i] != '>' and src[i] != '/') : (i += 1) {}
                    if (i > a_start) try emitSpan(out, allocator, "hl-attr", src[a_start..i]);
                }
            }
            if (i < src.len and src[i] == '>') {
                try emitSpan(out, allocator, "hl-punct", ">");
                i += 1;
            }
            continue;
        }
        try html.appendEscaped(out, allocator, src[i .. i + 1]);
        i += 1;
    }
}

fn highlightCss(out: *std.ArrayList(u8), allocator: std.mem.Allocator, src: []const u8) !void {
    var i: usize = 0;
    var brace_depth: usize = 0;
    while (i < src.len) {
        if (src[i] == '/' and i + 1 < src.len and src[i + 1] == '*') {
            const start = i;
            i = scanBlockComment(src, start);
            try emitSpan(out, allocator, "hl-comment", src[start..i]);
            continue;
        }
        if (src[i] == '{') {
            brace_depth += 1;
            try emitSpan(out, allocator, "hl-punct", "{");
            i += 1;
            continue;
        }
        if (src[i] == '}') {
            if (brace_depth > 0) brace_depth -= 1;
            try emitSpan(out, allocator, "hl-punct", "}");
            i += 1;
            continue;
        }
        if (src[i] == '"' or src[i] == '\'') {
            const q = src[i];
            const start = i;
            i += 1;
            while (i < src.len and src[i] != q) : (i += 1) {
                if (src[i] == '\\') i += 1;
            }
            if (i < src.len) i += 1;
            i = @min(i, src.len);
            try emitSpan(out, allocator, "hl-string", src[start..i]);
            continue;
        }
        const in_block = brace_depth > 0;
        if (src[i] == '#' and in_block and i + 1 < src.len and std.ascii.isHex(src[i + 1])) {
            const start = i;
            i += 1;
            while (i < src.len and std.ascii.isHex(src[i])) : (i += 1) {}
            try emitSpan(out, allocator, "hl-number", src[start..i]);
            continue;
        }
        if (std.ascii.isDigit(src[i]) and in_block) {
            const start = i;
            while (i < src.len and (std.ascii.isDigit(src[i]) or src[i] == '.')) : (i += 1) {}
            while (i < src.len and (std.ascii.isAlphabetic(src[i]) or src[i] == '%')) : (i += 1) {}
            try emitSpan(out, allocator, "hl-number", src[start..i]);
            continue;
        }
        if (src[i] == '@') {
            const start = i;
            i += 1;
            while (i < src.len and (std.ascii.isAlphanumeric(src[i]) or src[i] == '-')) : (i += 1) {}
            try emitSpan(out, allocator, "hl-keyword", src[start..i]);
            continue;
        }
        if (in_block and (std.ascii.isAlphabetic(src[i]) or src[i] == '-')) {
            const start = i;
            while (i < src.len and (std.ascii.isAlphanumeric(src[i]) or src[i] == '-')) : (i += 1) {}
            var j = i;
            while (j < src.len and (src[j] == ' ' or src[j] == '\t')) : (j += 1) {}
            if (j < src.len and src[j] == ':') {
                try emitSpan(out, allocator, "hl-attr", src[start..i]);
            } else {
                try html.appendEscaped(out, allocator, src[start..i]);
            }
            continue;
        }
        try html.appendEscaped(out, allocator, src[i .. i + 1]);
        i += 1;
    }
}

fn highlightJson(out: *std.ArrayList(u8), allocator: std.mem.Allocator, src: []const u8) !void {
    var i: usize = 0;
    while (i < src.len) {
        if (src[i] == '/' and i + 1 < src.len and src[i + 1] == '/') {
            const start = i;
            while (i < src.len and src[i] != '\n') : (i += 1) {}
            try emitSpan(out, allocator, "hl-comment", src[start..i]);
            continue;
        }
        if (src[i] == '/' and i + 1 < src.len and src[i + 1] == '*') {
            const start = i;
            i = scanBlockComment(src, start);
            try emitSpan(out, allocator, "hl-comment", src[start..i]);
            continue;
        }
        if (src[i] == '"') {
            const start = i;
            i += 1;
            while (i < src.len) : (i += 1) {
                if (src[i] == '\\') {
                    i += 1;
                    continue;
                }
                if (src[i] == '"') {
                    i += 1;
                    break;
                }
            }
            i = @min(i, src.len);
            var j = i;
            while (j < src.len and (src[j] == ' ' or src[j] == '\t')) : (j += 1) {}
            const cls = if (j < src.len and src[j] == ':') "hl-key" else "hl-string";
            try emitSpan(out, allocator, cls, src[start..i]);
            continue;
        }
        if (std.ascii.isDigit(src[i]) or (src[i] == '-' and i + 1 < src.len and std.ascii.isDigit(src[i + 1]))) {
            const start = i;
            i += 1;
            while (i < src.len and (std.ascii.isDigit(src[i]) or src[i] == '.' or src[i] == 'e' or src[i] == 'E' or src[i] == '+' or src[i] == '-')) : (i += 1) {}
            try emitSpan(out, allocator, "hl-number", src[start..i]);
            continue;
        }
        if (std.ascii.isAlphabetic(src[i])) {
            const start = i;
            while (i < src.len and std.ascii.isAlphabetic(src[i])) : (i += 1) {}
            const w = src[start..i];
            if (std.mem.eql(u8, w, "true") or std.mem.eql(u8, w, "false") or std.mem.eql(u8, w, "null")) {
                try emitSpan(out, allocator, "hl-keyword", w);
            } else {
                try html.appendEscaped(out, allocator, w);
            }
            continue;
        }
        try html.appendEscaped(out, allocator, src[i .. i + 1]);
        i += 1;
    }
}

fn highlightConfigValue(out: *std.ArrayList(u8), allocator: std.mem.Allocator, src: []const u8) !void {
    var i: usize = 0;
    while (i < src.len) {
        const ch = src[i];
        if (ch == '#' and (i == 0 or src[i - 1] == ' ' or src[i - 1] == '\t')) {
            try emitSpan(out, allocator, "hl-comment", src[i..]);
            return;
        }
        if ((ch == '"' or ch == '\'') and (i == 0 or src[i - 1] == ' ' or src[i - 1] == '\t' or src[i - 1] == '[' or src[i - 1] == '{' or src[i - 1] == ',' or src[i - 1] == '=')) {
            const start = i;
            const q = ch;
            i += 1;
            while (i < src.len) : (i += 1) {
                if (q == '"' and src[i] == '\\') {
                    i += 1;
                    continue;
                }
                if (src[i] == q) {
                    i += 1;
                    break;
                }
            }
            i = @min(i, src.len);
            try emitSpan(out, allocator, "hl-string", src[start..i]);
            continue;
        }
        if (std.ascii.isDigit(ch) and (i == 0 or !std.ascii.isAlphanumeric(src[i - 1]))) {
            const start = i;
            while (i < src.len and (std.ascii.isAlphanumeric(src[i]) or src[i] == '_' or src[i] == '.' or src[i] == '-' or src[i] == ':')) : (i += 1) {}
            try emitSpan(out, allocator, "hl-number", src[start..i]);
            continue;
        }
        if (std.ascii.isAlphabetic(ch)) {
            const start = i;
            while (i < src.len and (std.ascii.isAlphanumeric(src[i]) or src[i] == '_')) : (i += 1) {}
            const word = src[start..i];
            if (inList(word, &.{ "true", "false", "null", "True", "False", "Null", "TRUE", "FALSE", "NULL" })) {
                try emitSpan(out, allocator, "hl-keyword", word);
            } else {
                try html.appendEscaped(out, allocator, word);
            }
            continue;
        }
        try html.appendEscaped(out, allocator, src[i .. i + 1]);
        i += 1;
    }
}

fn highlightToml(out: *std.ArrayList(u8), allocator: std.mem.Allocator, src: []const u8) !void {
    var it = std.mem.splitScalar(u8, src, '\n');
    var first = true;
    while (it.next()) |line| {
        if (!first) try out.append(allocator, '\n');
        first = false;
        const trimmed = std.mem.trimStart(u8, line, " \t");
        if (std.mem.startsWith(u8, trimmed, "#")) {
            try emitSpan(out, allocator, "hl-comment", line);
            continue;
        }
        if (std.mem.startsWith(u8, trimmed, "[")) {
            const hash = std.mem.indexOfScalar(u8, line, '#');
            const header_part = std.mem.trimEnd(u8, if (hash) |h| line[0..h] else line, " \t\r");
            if (std.mem.endsWith(u8, header_part, "]")) {
                try emitSpan(out, allocator, "hl-keyword", if (hash) |h| line[0..h] else line);
                if (hash) |h| try emitSpan(out, allocator, "hl-comment", line[h..]);
                continue;
            }
        }
        if (std.mem.indexOfScalar(u8, line, '=')) |eq| {
            const key_part = std.mem.trim(u8, line[0..eq], " \t");
            if (key_part.len > 0 and key_part[0] != '#') {
                try emitSpan(out, allocator, "hl-key", line[0..eq]);
                try emitSpan(out, allocator, "hl-operator", "=");
                try highlightConfigValue(out, allocator, line[eq + 1 ..]);
                continue;
            }
        }
        try highlightConfigValue(out, allocator, line);
    }
}

fn highlightYaml(out: *std.ArrayList(u8), allocator: std.mem.Allocator, src: []const u8) !void {
    var it = std.mem.splitScalar(u8, src, '\n');
    var first = true;
    while (it.next()) |line| {
        if (!first) try out.append(allocator, '\n');
        first = false;
        const trimmed = std.mem.trimStart(u8, line, " \t");
        if (std.mem.startsWith(u8, trimmed, "#")) {
            try emitSpan(out, allocator, "hl-comment", line);
            continue;
        }
        const colon_pos: ?usize = std.mem.indexOf(u8, line, ": ") orelse
            if (std.mem.endsWith(u8, trimmed, ":")) std.mem.lastIndexOfScalar(u8, line, ':') else null;
        if (colon_pos) |colon| {
            try emitSpan(out, allocator, "hl-key", line[0..colon]);
            try emitSpan(out, allocator, "hl-punct", ":");
            if (colon + 1 < line.len) {
                try highlightConfigValue(out, allocator, line[colon + 1 ..]);
            }
            continue;
        }
        try highlightConfigValue(out, allocator, line);
    }
}

fn highlightMarkdown(out: *std.ArrayList(u8), allocator: std.mem.Allocator, src: []const u8) !void {
    var it = std.mem.splitScalar(u8, src, '\n');
    var first = true;
    while (it.next()) |line| {
        if (!first) try out.append(allocator, '\n');
        first = false;
        const trimmed = std.mem.trimStart(u8, line, " \t");
        if (std.mem.startsWith(u8, trimmed, "#")) {
            try emitSpan(out, allocator, "hl-keyword", line);
        } else if (std.mem.startsWith(u8, trimmed, ">")) {
            try emitSpan(out, allocator, "hl-comment", line);
        } else {
            try html.appendEscaped(out, allocator, line);
        }
    }
}

fn isOperatorChar(ch: u8) bool {
    return switch (ch) {
        '+', '-', '*', '/', '%', '=', '!', '<', '>', '&', '|', '^', '~', '?' => true,
        else => false,
    };
}

fn wordSet(comptime list: []const []const u8) std.StaticStringMap(void) {
    comptime {
        var kvs: [list.len]struct { []const u8 } = undefined;
        for (list, 0..) |w, i| kvs[i] = .{w};
        return std.StaticStringMap(void).initComptime(kvs);
    }
}

/// Keyword lookup through a comptime-built string set (no per-identifier linear scan).
fn inList(word: []const u8, comptime list: []const []const u8) bool {
    const set = comptime wordSet(list);
    return set.has(word);
}

fn inListIgnoreCase(word: []const u8, comptime list: []const []const u8) bool {
    var buf: [24]u8 = undefined;
    if (word.len > buf.len) return false;
    return inList(std.ascii.upperString(&buf, word), list);
}

fn highlightDiff(out: *std.ArrayList(u8), allocator: std.mem.Allocator, src: []const u8) !void {
    var it = std.mem.splitScalar(u8, src, '\n');
    var first = true;
    while (it.next()) |line| {
        if (!first) try out.append(allocator, '\n');
        first = false;
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, "@@")) {
            try emitSpan(out, allocator, "hl-keyword", line);
        } else if (std.mem.startsWith(u8, line, "+++") or std.mem.startsWith(u8, line, "---") or std.mem.startsWith(u8, line, "diff ") or std.mem.startsWith(u8, line, "index ")) {
            try emitSpan(out, allocator, "hl-comment", line);
        } else if (line[0] == '+') {
            try emitSpan(out, allocator, "hl-inserted", line);
        } else if (line[0] == '-') {
            try emitSpan(out, allocator, "hl-deleted", line);
        } else {
            try html.appendEscaped(out, allocator, line);
        }
    }
}

fn isKeyword(lang: Language, w: []const u8) bool {
    return switch (lang) {
        .zig => inList(w, &.{
            "const",     "var",         "fn",        "pub",   "return",   "if",       "else",   "while",  "for",    "switch",
            "try",       "catch",       "orelse",    "defer", "errdefer", "comptime", "struct", "enum",   "union",  "error",
            "test",      "break",       "continue",  "and",   "or",       "inline",   "export", "extern", "packed", "volatile",
            "align",     "unreachable", "undefined", "null",  "true",     "false",    "async",  "await",  "resume", "suspend",
            "nosuspend", "threadlocal",
        }),
        .c_like => inList(w, &.{
            "if",       "else",     "for",      "while",  "do",        "switch",    "case",      "default",    "break",
            "continue", "return",   "struct",   "enum",   "union",     "typedef",   "const",     "static",     "extern",
            "inline",   "sizeof",   "class",    "public", "private",   "protected", "virtual",   "override",   "namespace",
            "using",    "template", "typename", "new",    "delete",    "try",       "catch",     "throw",      "true",
            "false",    "nullptr",  "NULL",     "auto",   "import",    "package",   "interface", "implements", "extends",
            "final",    "abstract", "fun",      "func",   "val",       "var",       "let",       "when",       "is",
            "in",       "as",       "null",     "nil",    "this",      "super",     "throws",    "finally",    "function",
            "echo",     "guard",    "defer",    "object", "companion", "data",      "sealed",    "open",       "internal",
            "async",    "await",
        }),
        .rust => inList(w, &.{
            "fn",     "let",    "mut",  "const", "pub",   "struct", "enum",   "impl",  "trait",    "for",
            "in",     "while",  "loop", "if",    "else",  "match",  "return", "break", "continue", "use",
            "mod",    "crate",  "self", "Self",  "super", "where",  "async",  "await", "move",     "ref",
            "unsafe", "extern", "type", "as",    "dyn",   "true",   "false",
        }),
        .go => inList(w, &.{
            "package", "import", "func", "var",   "const",  "type",  "struct",   "interface",
            "map",     "chan",   "if",   "else",  "for",    "range", "switch",   "case",
            "default", "select", "go",   "defer", "return", "break", "continue", "fallthrough",
            "true",    "false",  "nil",
        }),
        .js => inList(w, &.{
            "const",   "let",        "var",     "function", "return",   "if",        "else",    "for",   "while",    "do",
            "switch",  "case",       "default", "break",    "continue", "class",     "extends", "new",   "this",     "super",
            "import",  "export",     "from",    "as",       "async",    "await",     "try",     "catch", "finally",  "throw",
            "typeof",  "instanceof", "in",      "of",       "yield",    "interface", "type",    "enum",  "readonly", "public",
            "private", "protected",  "true",    "false",    "null",     "undefined",
        }),
        .python => inList(w, &.{
            "def",   "class", "return", "if",     "elif",  "else",     "for",    "while",    "in",      "not",
            "and",   "or",    "is",     "import", "from",  "as",       "try",    "except",   "finally", "raise",
            "with",  "yield", "lambda", "pass",   "break", "continue", "global", "nonlocal", "assert",  "del",
            "async", "await", "True",   "False",  "None",
        }),
        .shell => inList(w, &.{
            "if",   "then", "else",  "elif",     "fi",     "for",   "while",  "until",    "do",  "done",
            "case", "esac", "in",    "function", "return", "local", "export", "readonly", "set", "unset",
            "exit", "true", "false",
        }),
        .ruby => inList(w, &.{
            "def",     "end",       "class",   "module",           "if",      "elsif",  "else",        "unless",      "while",         "until",
            "for",     "in",        "do",      "begin",            "rescue",  "ensure", "raise",       "return",      "yield",         "then",
            "case",    "when",      "require", "require_relative", "include", "extend", "attr_reader", "attr_writer", "attr_accessor", "self",
            "super",   "nil",       "true",    "false",            "and",     "or",     "not",         "lambda",      "proc",
            "private", "protected", "public",  "next",             "break",
        }),
        .lua => inList(w, &.{
            "and",   "break", "do",    "else", "elseif", "end", "false",  "for",    "function", "goto",
            "if",    "in",    "local", "nil",  "not",    "or",  "repeat", "return", "then",     "true",
            "until", "while",
        }),
        .sql => inListIgnoreCase(w, &.{
            "SELECT",  "FROM",   "WHERE",   "INSERT",     "INTO",     "VALUES", "UPDATE", "SET",
            "DELETE",  "CREATE", "TABLE",   "INDEX",      "VIEW",     "DROP",   "ALTER",  "JOIN",
            "LEFT",    "RIGHT",  "INNER",   "OUTER",      "ON",       "GROUP",  "BY",     "ORDER",
            "ASC",     "DESC",   "LIMIT",   "OFFSET",     "AS",       "AND",    "OR",     "NOT",
            "NULL",    "IS",     "IN",      "EXISTS",     "DISTINCT", "HAVING", "UNION",  "ALL",
            "PRIMARY", "KEY",    "FOREIGN", "REFERENCES", "DEFAULT",  "TRUE",   "FALSE",  "CASE",
            "WHEN",    "THEN",   "ELSE",    "END",
        }),
        else => false,
    };
}

fn isType(lang: Language, w: []const u8) bool {
    return switch (lang) {
        .zig => blk: {
            if (inList(w, &.{ "void", "bool", "usize", "isize", "anyerror", "anytype", "type", "noreturn", "f16", "f32", "f64", "f128", "c_int", "c_char" })) break :blk true;
            if (w.len >= 2 and (w[0] == 'u' or w[0] == 'i')) {
                for (w[1..]) |c| if (!std.ascii.isDigit(c)) break :blk false;
                break :blk true;
            }
            break :blk false;
        },
        .c_like => inList(w, &.{ "void", "int", "char", "short", "long", "float", "double", "bool", "size_t", "uint8_t", "uint16_t", "uint32_t", "uint64_t", "int32_t", "int64_t", "string" }),
        .rust => inList(w, &.{ "u8", "u16", "u32", "u64", "u128", "usize", "i8", "i16", "i32", "i64", "i128", "isize", "f32", "f64", "bool", "char", "str", "String", "Vec", "Option", "Result", "Box" }),
        .go => inList(w, &.{ "int", "int8", "int16", "int32", "int64", "uint", "uint8", "uint16", "uint32", "uint64", "uintptr", "float32", "float64", "bool", "byte", "rune", "string", "error", "any" }),
        .js => inList(w, &.{ "string", "number", "boolean", "void", "any", "unknown", "never", "object", "Array", "Promise", "Map", "Set", "Record" }),
        .python => inList(w, &.{ "int", "float", "str", "bool", "list", "dict", "set", "tuple", "bytes", "object" }),
        .sql => inListIgnoreCase(w, &.{ "INT", "INTEGER", "BIGINT", "TEXT", "VARCHAR", "BOOLEAN", "FLOAT", "DOUBLE", "NUMERIC", "TIMESTAMP", "DATE", "JSON", "JSONB", "UUID" }),
        else => false,
    };
}

fn isBuiltin(lang: Language, w: []const u8) bool {
    return switch (lang) {
        .zig => inList(w, &.{ "std", "builtin" }),
        .python => inList(w, &.{ "print", "len", "range", "enumerate", "zip", "map", "filter", "sorted", "sum", "min", "max", "open", "isinstance", "type", "super" }),
        .go => inList(w, &.{ "make", "new", "len", "cap", "append", "copy", "delete", "close", "panic", "recover", "print", "println" }),
        .js => inList(w, &.{ "console", "Math", "JSON", "Object", "Date", "Error", "RegExp", "window", "document", "fetch" }),
        .shell => inList(w, &.{ "echo", "printf", "cd", "pwd", "ls", "cp", "mv", "rm", "mkdir", "cat", "grep", "sed", "awk", "curl", "git" }),
        .ruby => inList(w, &.{ "puts", "print", "p", "raise", "attr_reader", "attr_writer", "attr_accessor" }),
        else => false,
    };
}

test "highlighter never reads past the end on unterminated strings" {
    const gpa = std.testing.allocator;
    // Each of these used to index one past the end of the buffer.
    const cases = [_][2][]const u8{
        .{ "path = \"C:\\", "toml" },
        .{ "key: 'abc\\", "yaml" },
        .{ "a { content: \"x\\", "css" },
        .{ "{\"a\": \"b\\", "json" },
        .{ "x = \"abc\\", "js" },
        .{ "s = \"\"\"never closed", "python" },
        .{ "<div class=\"x", "html" },
    };
    for (cases) |c| {
        const out = try highlight(gpa, c[0], c[1]);
        gpa.free(out);
    }
}

test "highlighter covers extra languages" {
    const gpa = std.testing.allocator;
    const rb = try highlight(gpa, "def hi # greet\nend\n", "ruby");
    defer gpa.free(rb);
    try std.testing.expect(std.mem.indexOf(u8, rb, "<span class=\"hl-keyword\">def</span>") != null);
    try std.testing.expect(std.mem.indexOf(u8, rb, "<span class=\"hl-comment\"># greet</span>") != null);

    const sql = try highlight(gpa, "select 1 from t", "sql");
    defer gpa.free(sql);
    try std.testing.expect(std.mem.indexOf(u8, sql, "<span class=\"hl-keyword\">select</span>") != null);

    const diff = try highlight(gpa, "@@ -1 +1 @@\n-old\n+new\n", "diff");
    defer gpa.free(diff);
    try std.testing.expect(std.mem.indexOf(u8, diff, "<span class=\"hl-inserted\">+new</span>") != null);
    try std.testing.expect(std.mem.indexOf(u8, diff, "<span class=\"hl-deleted\">-old</span>") != null);
}

test "build-time syntax highlighter emits clean escaped tokens" {
    const gpa = std.testing.allocator;
    const zig_html = try highlight(gpa, "const x: u32 = @as(u32, 42); // a < b\n", "zig");
    defer gpa.free(zig_html);
    try std.testing.expect(std.mem.indexOf(u8, zig_html, "<span class=\"hl-keyword\">const</span>") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_html, "<span class=\"hl-type\">u32</span>") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_html, "<span class=\"hl-builtin\">@as</span>") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_html, "<span class=\"hl-number\">42</span>") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_html, "<span class=\"hl-comment\">// a &lt; b</span>") != null);

    const html_code = try highlight(gpa, "<div class=\"hero\">Hi</div>", "html");
    defer gpa.free(html_code);
    try std.testing.expect(std.mem.indexOf(u8, html_code, "<span class=\"hl-tag\">div</span>") != null);
    try std.testing.expect(std.mem.indexOf(u8, html_code, "<span class=\"hl-attr\">class</span>") != null);
    try std.testing.expect(std.mem.indexOf(u8, html_code, "<span class=\"hl-string\">&quot;hero&quot;</span>") != null);
}
