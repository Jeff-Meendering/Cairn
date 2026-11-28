const std = @import("std");
const slug = @import("../slug.zig");
const highlighter = @import("highlighter.zig");
const html = @import("../html.zig");
const entities = @import("entities.zig");

pub const ResolvedLink = struct {
    url: []const u8,
    width: u32 = 0,
    height: u32 = 0,
};

pub const LinkResolver = *const fn (
    ctx: ?*anyopaque,
    allocator: std.mem.Allocator,
    url: []const u8,
    is_image: bool,
) anyerror!?ResolvedLink;

pub const Options = struct {
    raw_html: bool = true,
    summary_length: usize = 200,
    highlight_code: bool = true,
    placeholders: []const []const u8 = &.{},
    resolve_link: ?LinkResolver = null,
    link_ctx: ?*anyopaque = null,
    strict: bool = false,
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

const max_nesting = 64;
const max_backticks = 80;
const none: u32 = std.math.maxInt(u32);
const placeholder_mark: u8 = 0;

pub fn placeholderToken(allocator: std.mem.Allocator, index: usize) ![]u8 {
    return std.fmt.allocPrint(allocator, "\x00{d}\x00", .{index});
}

pub fn render(allocator: std.mem.Allocator, source: []const u8, opts: Options) !RenderResult {
    if (source.len >= (1 << 30)) return error.MarkdownTooLarge;
    var src = source;
    if (std.mem.indexOfScalar(u8, src, '\r') != null) src = try normalizeNewlines(allocator, src);
    if (opts.strict and std.mem.indexOfScalar(u8, src, 0) != null) {
        src = try std.mem.replaceOwned(u8, allocator, src, "\x00", "\xEF\xBF\xBD");
    }

    var doc = Node{ .kind = .document };
    var parser = Parser{ .a = allocator, .strict = opts.strict, .doc = &doc, .tip = &doc, .oldtip = &doc, .last_matched = &doc };
    try parser.content.ensureTotalCapacity(allocator, src.len + src.len / 8 + 64);
    try parser.parse(src);

    var r = Renderer{
        .a = allocator,
        .opts = opts,
        .strict = opts.strict,
        .content = parser.content.items,
        .refs = &parser.refs,
    };
    try r.out.ensureTotalCapacity(allocator, src.len + src.len / 2 + 64);
    try r.plain.ensureTotalCapacity(allocator, src.len + 16);
    for (parser.footnote_defs.items) |def| {
        try r.footnotes.put(allocator, r.content[def.aux_start..def.aux_end], .{ .start = def.start, .end = def.end });
    }

    var child = doc.first_child;
    while (child) |c| : (child = c.next) try r.renderBlock(c, false);
    try r.renderFootnotes();

    const plain_clean = try collapseSpaces(allocator, r.plain.items);
    const words = countWords(plain_clean);
    const summary = if (r.more_offset) |end|
        try allocator.dupe(u8, r.out.items[0..end])
    else
        try makeAutoSummaryHtml(allocator, plain_clean, opts.summary_length);

    return .{
        .html = try r.out.toOwnedSlice(allocator),
        .summary_html = summary,
        .plain_text = plain_clean,
        .toc = try r.toc.toOwnedSlice(allocator),
        .word_count = words,
        .reading_time_minutes = if (words == 0) 0 else (words + 229) / 230,
    };
}

fn normalizeNewlines(allocator: std.mem.Allocator, src: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(allocator, src.len);
    var i: usize = 0;
    while (i < src.len) : (i += 1) {
        if (src[i] == '\r') {
            if (i + 1 < src.len and src[i + 1] == '\n') continue;
            out.appendAssumeCapacity('\n');
        } else {
            out.appendAssumeCapacity(src[i]);
        }
    }
    return out.items;
}


fn charTable(comptime chars: []const u8) [256]bool {
    var table = [_]bool{false} ** 256;
    for (chars) |c| table[c] = true;
    return table;
}

const ascii_punct = charTable("!\"#$%&'()*+,-./:;<=>?@[\\]^_`{|}~");
/// First bytes that can open a block other than a paragraph.
const block_special_strict = charTable("#`~*+_=<>0123456789-");
const block_special_ext = charTable("#`~*+_=<>0123456789-[|:\x00");
/// Bytes that end a run of plain inline text.
const inline_special_strict = charTable("\n\\`*_[]!<&");
const inline_special_ext = charTable("\n\\`*_[]!<&~:\x00");
const email_local = charTable("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.!#$%&'*+/=?^_`{|}~-");
const url_safe = charTable("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.+!*'(),%#@?=;:/$~");
const escape_class = charTable("&<>\"'\n");

inline fn isSpaceOrTab(c: u8) bool {
    return c == ' ' or c == '\t';
}

inline fn isHtmlSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0b or c == 0x0c;
}

fn isBlank(line: []const u8) bool {
    for (line) |c| if (!isSpaceOrTab(c)) return false;
    return true;
}

fn isBlankText(text: []const u8) bool {
    for (text) |c| if (c != ' ' and c != '\t' and c != '\n') return false;
    return true;
}

/// Code point starting at `i`; "\n" past the end, U+FFFD for malformed UTF-8.
fn decodeAt(s: []const u8, i: usize) u21 {
    if (i >= s.len) return '\n';
    const b = s[i];
    if (b < 0x80) return b;
    const n: usize = if (b >= 0xF0 and b <= 0xF4) 4 else if (b >= 0xE0 and b <= 0xEF) 3 else if (b >= 0xC2 and b <= 0xDF) 2 else return 0xFFFD;
    if (i + n > s.len) return 0xFFFD;
    var cp: u21 = b & (@as(u8, 0xFF) >> @intCast(n + 1));
    for (s[i + 1 .. i + n]) |cb| {
        if (cb & 0xC0 != 0x80) return 0xFFFD;
        cp = (cp << 6) | (cb & 0x3F);
    }
    const min_cp: u21 = switch (n) {
        2 => 0x80,
        3 => 0x800,
        4 => 0x10000,
        else => 0,
    };
    if (cp < min_cp or cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF)) return 0xFFFD;
    return cp;
}

/// Code point ending just before `i`; "\n" at the start.
fn decodeBefore(s: []const u8, i: usize) u21 {
    if (i == 0) return '\n';
    var j = i - 1;
    if (s[j] < 0x80) return s[j];
    while (j > 0 and i - j < 4 and s[j] & 0xC0 == 0x80) j -= 1;
    const lead = s[j];
    const expected_len: usize = if (lead >= 0xF0 and lead <= 0xF4) 4 else if (lead >= 0xE0 and lead <= 0xEF) 3 else if (lead >= 0xC2 and lead <= 0xDF) 2 else return 0xFFFD;
    if (j + expected_len != i) return 0xFFFD;
    return decodeAt(s, j);
}

fn encodeUtf8(cp_in: u21, buf: *[4]u8) usize {
    var cp = cp_in;
    if (cp == 0 or cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF)) cp = 0xFFFD;
    if (cp < 0x80) {
        buf[0] = @intCast(cp);
        return 1;
    }
    if (cp < 0x800) {
        buf[0] = @intCast(0xC0 | (cp >> 6));
        buf[1] = @intCast(0x80 | (cp & 0x3F));
        return 2;
    }
    if (cp < 0x10000) {
        buf[0] = @intCast(0xE0 | (cp >> 12));
        buf[1] = @intCast(0x80 | ((cp >> 6) & 0x3F));
        buf[2] = @intCast(0x80 | (cp & 0x3F));
        return 3;
    }
    buf[0] = @intCast(0xF0 | (cp >> 18));
    buf[1] = @intCast(0x80 | ((cp >> 12) & 0x3F));
    buf[2] = @intCast(0x80 | ((cp >> 6) & 0x3F));
    buf[3] = @intCast(0x80 | (cp & 0x3F));
    return 4;
}

fn isUnicodeWhitespace(cp: u21) bool {
    return switch (cp) {
        ' ', '\t', '\n', 0x0c, '\r', 0xA0, 0x1680, 0x2000...0x200A, 0x202F, 0x205F, 0x3000 => true,
        else => false,
    };
}

/// Unicode general categories P and S, approximated with range tables that
/// cover the scripts and symbol blocks in common use (not the full UCD).
const punct_ranges = [_][2]u21{
    .{ 0xA1, 0xA9 },       .{ 0xAB, 0xAC },     .{ 0xAE, 0xB1 },     .{ 0xB4, 0xB4 },     .{ 0xB6, 0xB8 },
    .{ 0xBB, 0xBB },       .{ 0xBF, 0xBF },     .{ 0xD7, 0xD7 },     .{ 0xF7, 0xF7 },     .{ 0x2C2, 0x2C5 },
    .{ 0x2D2, 0x2DF },     .{ 0x2E5, 0x2EB },   .{ 0x2ED, 0x2ED },   .{ 0x2EF, 0x2FF },   .{ 0x375, 0x375 },
    .{ 0x37E, 0x37E },     .{ 0x384, 0x385 },   .{ 0x387, 0x387 },   .{ 0x3F6, 0x3F6 },   .{ 0x482, 0x482 },
    .{ 0x55A, 0x55F },     .{ 0x589, 0x58A },   .{ 0x58D, 0x58F },   .{ 0x5BE, 0x5BE },   .{ 0x5C0, 0x5C0 },
    .{ 0x5C3, 0x5C3 },     .{ 0x5C6, 0x5C6 },   .{ 0x5F3, 0x5F4 },   .{ 0x606, 0x60F },   .{ 0x61B, 0x61B },
    .{ 0x61D, 0x61F },     .{ 0x66A, 0x66D },   .{ 0x6D4, 0x6D4 },   .{ 0x6DE, 0x6DE },   .{ 0x6E9, 0x6E9 },
    .{ 0x6FD, 0x6FE },     .{ 0x700, 0x70D },   .{ 0x7F6, 0x7F9 },   .{ 0x964, 0x965 },   .{ 0x970, 0x970 },
    .{ 0x9F2, 0x9F3 },     .{ 0xE3F, 0xE3F },   .{ 0xE4F, 0xE4F },   .{ 0xE5A, 0xE5B },   .{ 0xF04, 0xF12 },
    .{ 0xF3A, 0xF3D },     .{ 0x104A, 0x104F }, .{ 0x10FB, 0x10FB }, .{ 0x1360, 0x1368 }, .{ 0x166E, 0x166E },
    .{ 0x169B, 0x169C },   .{ 0x16EB, 0x16ED }, .{ 0x17D4, 0x17D6 }, .{ 0x17D8, 0x17DB }, .{ 0x1800, 0x180A },
    .{ 0x2010, 0x2027 },   .{ 0x2030, 0x205E }, .{ 0x207A, 0x207E }, .{ 0x208A, 0x208E }, .{ 0x20A0, 0x20C0 },
    .{ 0x2100, 0x2101 },   .{ 0x2103, 0x2106 }, .{ 0x2108, 0x2109 }, .{ 0x2114, 0x2114 }, .{ 0x2116, 0x2118 },
    .{ 0x211E, 0x2123 },   .{ 0x2125, 0x2125 }, .{ 0x2127, 0x2127 }, .{ 0x2129, 0x2129 }, .{ 0x212E, 0x212E },
    .{ 0x213A, 0x213B },   .{ 0x2140, 0x2144 }, .{ 0x214A, 0x214D }, .{ 0x214F, 0x214F }, .{ 0x2190, 0x245F },
    .{ 0x249C, 0x24E9 },   .{ 0x2500, 0x2775 }, .{ 0x2794, 0x2BFF }, .{ 0x2CE5, 0x2CEA }, .{ 0x2CF9, 0x2CFC },
    .{ 0x2CFE, 0x2CFF },   .{ 0x2E00, 0x2E5D }, .{ 0x2E80, 0x2FFB }, .{ 0x3001, 0x3004 }, .{ 0x3008, 0x3020 },
    .{ 0x3030, 0x3030 },   .{ 0x3036, 0x3037 }, .{ 0x303D, 0x303F }, .{ 0x309B, 0x309C }, .{ 0x30A0, 0x30A0 },
    .{ 0x30FB, 0x30FB },   .{ 0x3190, 0x3191 }, .{ 0x3196, 0x319F }, .{ 0x31C0, 0x31E3 }, .{ 0x3200, 0x321E },
    .{ 0x322A, 0x3247 },   .{ 0x3250, 0x3250 }, .{ 0x3260, 0x327F }, .{ 0x328A, 0x32B0 }, .{ 0x32C0, 0x33FF },
    .{ 0x4DC0, 0x4DFF },   .{ 0xA490, 0xA4C6 }, .{ 0xA4FE, 0xA4FF }, .{ 0xA60D, 0xA60F }, .{ 0xA673, 0xA673 },
    .{ 0xA67E, 0xA67E },   .{ 0xA6F2, 0xA6F7 }, .{ 0xA700, 0xA716 }, .{ 0xA720, 0xA721 }, .{ 0xA789, 0xA78A },
    .{ 0xFB29, 0xFB29 },   .{ 0xFD3E, 0xFD3F }, .{ 0xFDFC, 0xFDFF }, .{ 0xFE10, 0xFE19 }, .{ 0xFE30, 0xFE52 },
    .{ 0xFE54, 0xFE66 },   .{ 0xFE68, 0xFE6B }, .{ 0xFF01, 0xFF0F }, .{ 0xFF1A, 0xFF20 }, .{ 0xFF3B, 0xFF40 },
    .{ 0xFF5B, 0xFF65 },   .{ 0xFFE0, 0xFFE6 }, .{ 0xFFE8, 0xFFEE }, .{ 0xFFFC, 0xFFFD }, .{ 0x1D100, 0x1D1FF },
    .{ 0x1F000, 0x1FAFF },
};

fn isUnicodePunct(cp: u21) bool {
    if (cp < 0x80) return ascii_punct[cp];
    for (punct_ranges) |range| {
        if (cp < range[0]) return false;
        if (cp <= range[1]) return true;
    }
    return false;
}

/// Simple case folding for the Latin, Greek, Cyrillic and Armenian blocks.
/// 0 means "folds to the two letters `ss`" (ß and ẞ).
fn foldCodepoint(cp: u21) u21 {
    return switch (cp) {
        0xC0...0xD6, 0xD8...0xDE => cp + 0x20,
        0xDF, 0x1E9E => 0,
        0x100...0x12F, 0x132...0x137, 0x14A...0x177, 0x1E00...0x1E95, 0x1EA0...0x1EFF, 0x460...0x481, 0x48A...0x4BF, 0x4D0...0x52F => cp | 1,
        0x139...0x148, 0x179...0x17E => if (cp & 1 == 1) cp + 1 else cp,
        0x178 => 0xFF,
        0x17F => 's',
        0x386 => 0x3AC,
        0x388...0x38A => cp + 0x25,
        0x38C => 0x3CC,
        0x38E, 0x38F => cp + 0x3F,
        0x391...0x3A1, 0x3A3...0x3AB, 0x410...0x42F, 0xFF21...0xFF3A => cp + 0x20,
        0x3C2 => 0x3C3,
        0x400...0x40F => cp + 0x50,
        0x531...0x556 => cp + 0x30,
        else => cp,
    };
}

/// Link label matching: trim, collapse internal whitespace, case-fold.
/// The result lives in `buf` until the next call.
fn normalizeLabel(buf: *std.ArrayList(u8), a: std.mem.Allocator, raw: []const u8) ![]const u8 {
    buf.clearRetainingCapacity();
    try buf.ensureTotalCapacity(a, raw.len * 2 + 4);
    var pending_space = false;
    var i: usize = 0;
    while (i < raw.len) {
        const c = raw[i];
        if (c == ' ' or c == '\t' or c == '\n') {
            pending_space = buf.items.len > 0;
            i += 1;
            continue;
        }
        if (pending_space) {
            buf.appendAssumeCapacity(' ');
            pending_space = false;
        }
        if (c < 0x80) {
            buf.appendAssumeCapacity(std.ascii.toLower(c));
            i += 1;
            continue;
        }
        const n: usize = if (c >= 0xF0) 4 else if (c >= 0xE0) 3 else if (c >= 0xC0) 2 else 1;
        const cp = decodeAt(raw, i);
        if (n == 1 or cp == 0xFFFD) {
            buf.appendAssumeCapacity(c);
            i += 1;
            continue;
        }
        const folded = foldCodepoint(cp);
        if (folded == 0) {
            buf.appendSliceAssumeCapacity("ss");
        } else if (folded == cp) {
            buf.appendSliceAssumeCapacity(raw[i .. i + n]);
        } else {
            var enc: [4]u8 = undefined;
            const len = encodeUtf8(folded, &enc);
            buf.appendSliceAssumeCapacity(enc[0..len]);
        }
        i += n;
    }
    return buf.items;
}


const Span = struct { start: usize, end: usize, next: usize };

/// Length of the link label (brackets included) starting at `s[pos] == '['`, or 0.
fn scanLinkLabel(s: []const u8, pos: usize) usize {
    var i = pos + 1;
    while (i < s.len and i - pos <= 1000) {
        switch (s[i]) {
            '\\' => i += 2,
            '[' => return 0,
            ']' => return i + 1 - pos,
            else => i += 1,
        }
    }
    return 0;
}

/// Spaces and tabs with at most one line ending.
fn skipSpnl(s: []const u8, pos: usize) usize {
    var i = pos;
    while (i < s.len and isSpaceOrTab(s[i])) i += 1;
    if (i < s.len and s[i] == '\n') {
        i += 1;
        while (i < s.len and isSpaceOrTab(s[i])) i += 1;
    }
    return i;
}

fn scanLinkDest(s: []const u8, pos: usize) ?Span {
    if (pos < s.len and s[pos] == '<') {
        var i = pos + 1;
        while (i < s.len) {
            switch (s[i]) {
                '>' => return .{ .start = pos + 1, .end = i, .next = i + 1 },
                '<', '\n' => return null,
                '\\' => i += if (i + 1 < s.len and ascii_punct[s[i + 1]]) 2 else 1,
                else => i += 1,
            }
        }
        return null;
    }
    var i = pos;
    var depth: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c == '\\' and i + 1 < s.len and ascii_punct[s[i + 1]]) {
            i += 2;
        } else if (c == '(') {
            depth += 1;
            if (depth > 32) return null;
            i += 1;
        } else if (c == ')') {
            if (depth == 0) break;
            depth -= 1;
            i += 1;
        } else if (c <= 0x20 or c == 0x7F) {
            break;
        } else {
            i += 1;
        }
    }
    if (i == pos and !(i < s.len and s[i] == ')')) return null;
    if (depth != 0) return null;
    return .{ .start = pos, .end = i, .next = i };
}

fn scanLinkTitle(s: []const u8, pos: usize) ?Span {
    if (pos >= s.len) return null;
    const open = s[pos];
    const close: u8 = switch (open) {
        '"', '\'' => open,
        '(' => ')',
        else => return null,
    };
    var i = pos + 1;
    while (i < s.len) {
        const c = s[i];
        if (c == '\\') {
            i += 2;
        } else if (c == close) {
            return .{ .start = pos + 1, .end = i, .next = i + 1 };
        } else if (c == '(' and open == '(') {
            return null;
        } else {
            i += 1;
        }
    }
    return null;
}

const Entity = struct { len: usize, text: []const u8 = "", cp: u21 = 0 };

/// Character reference at `s[i] == '&'`.
fn scanEntity(s: []const u8, i: usize) ?Entity {
    var j = i + 1;
    if (j >= s.len) return null;
    if (s[j] == '#') {
        j += 1;
        var cp: u32 = 0;
        const digits_start = j;
        if (j < s.len and (s[j] == 'x' or s[j] == 'X')) {
            j += 1;
            const hex_start = j;
            while (j < s.len and j - hex_start < 6 and std.ascii.isHex(s[j])) : (j += 1) {
                cp = cp * 16 + (std.fmt.charToDigit(s[j], 16) catch unreachable);
            }
            if (j == hex_start) return null;
        } else {
            while (j < s.len and j - digits_start < 7 and std.ascii.isDigit(s[j])) : (j += 1) cp = cp * 10 + (s[j] - '0');
            if (j == digits_start) return null;
        }
        if (j >= s.len or s[j] != ';') return null;
        return .{ .len = j + 1 - i, .cp = if (cp == 0 or cp > 0x10FFFF) 0xFFFD else @intCast(cp) };
    }
    if (!std.ascii.isAlphabetic(s[j])) return null;
    while (j < s.len and j - i <= entities.max_name_len + 1 and std.ascii.isAlphanumeric(s[j])) j += 1;
    if (j >= s.len or s[j] != ';') return null;
    const text = entities.lookup(s[i + 1 .. j]) orelse return null;
    return .{ .len = j + 1 - i, .text = text };
}

fn appendEntity(out: *std.ArrayList(u8), a: std.mem.Allocator, e: Entity) !void {
    if (e.text.len > 0) return out.appendSlice(a, e.text);
    var buf: [4]u8 = undefined;
    const n = encodeUtf8(e.cp, &buf);
    try out.appendSlice(a, buf[0..n]);
}

/// Resolve backslash escapes and character references (destinations, titles,
/// info strings). Returns `raw` itself when there is nothing to do, unless
/// `copy` asks for an owned string.
fn unescape(a: std.mem.Allocator, raw: []const u8, copy: bool) ![]const u8 {
    if (std.mem.indexOfAny(u8, raw, "\\&") == null) return if (copy) a.dupe(u8, raw) else raw;
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(a, raw.len);
    var i: usize = 0;
    while (i < raw.len) {
        const c = raw[i];
        if (c == '\\' and i + 1 < raw.len and ascii_punct[raw[i + 1]]) {
            try out.append(a, raw[i + 1]);
            i += 2;
        } else if (c == '&') {
            if (scanEntity(raw, i)) |e| {
                try appendEntity(&out, a, e);
                i += e.len;
            } else {
                try out.append(a, c);
                i += 1;
            }
        } else {
            try out.append(a, c);
            i += 1;
        }
    }
    return out.items;
}

/// Complete open or closing HTML tag at `s[i] == '<'`; returns the index after `>`.
fn scanOpenCloseTag(s: []const u8, i: usize) ?usize {
    var j = i + 1;
    if (j >= s.len) return null;
    if (s[j] == '/') {
        j += 1;
        if (j >= s.len or !std.ascii.isAlphabetic(s[j])) return null;
        while (j < s.len and (std.ascii.isAlphanumeric(s[j]) or s[j] == '-')) j += 1;
        while (j < s.len and isHtmlSpace(s[j])) j += 1;
        return if (j < s.len and s[j] == '>') j + 1 else null;
    }
    if (!std.ascii.isAlphabetic(s[j])) return null;
    while (j < s.len and (std.ascii.isAlphanumeric(s[j]) or s[j] == '-')) j += 1;
    while (true) {
        const ws = j;
        while (j < s.len and isHtmlSpace(s[j])) j += 1;
        if (j >= s.len) return null;
        const c = s[j];
        if (c == '>') return j + 1;
        if (c == '/') return if (j + 1 < s.len and s[j + 1] == '>') j + 2 else null;
        if (j == ws) return null; // attributes need leading whitespace
        if (!(std.ascii.isAlphabetic(c) or c == '_' or c == ':')) return null;
        j += 1;
        while (j < s.len and (std.ascii.isAlphanumeric(s[j]) or s[j] == '_' or s[j] == '.' or s[j] == ':' or s[j] == '-')) j += 1;
        var k = j;
        while (k < s.len and isHtmlSpace(s[k])) k += 1;
        if (k < s.len and s[k] == '=') {
            k += 1;
            while (k < s.len and isHtmlSpace(s[k])) k += 1;
            if (k >= s.len) return null;
            const q = s[k];
            if (q == '"' or q == '\'') {
                const close = std.mem.indexOfScalarPos(u8, s, k + 1, q) orelse return null;
                j = close + 1;
            } else {
                const value_start = k;
                while (k < s.len) : (k += 1) {
                    switch (s[k]) {
                        0...0x20, '"', '\'', '=', '<', '>', '`' => break,
                        else => {},
                    }
                }
                if (k == value_start) return null;
                j = k;
            }
        }
    }
}

const html_block_tags = std.StaticStringMap(void).initComptime(.{
    .{"address"}, .{"article"},  .{"aside"},   .{"base"},     .{"basefont"}, .{"blockquote"}, .{"body"},
    .{"caption"}, .{"center"},   .{"col"},     .{"colgroup"}, .{"dd"},       .{"details"},    .{"dialog"},
    .{"dir"},     .{"div"},      .{"dl"},      .{"dt"},       .{"fieldset"}, .{"figcaption"}, .{"figure"},
    .{"footer"},  .{"form"},     .{"frame"},   .{"frameset"}, .{"h1"},       .{"h2"},         .{"h3"},
    .{"h4"},      .{"h5"},       .{"h6"},      .{"head"},     .{"header"},   .{"hr"},         .{"html"},
    .{"iframe"},  .{"legend"},   .{"li"},      .{"link"},     .{"main"},     .{"menu"},       .{"menuitem"},
    .{"nav"},     .{"noframes"}, .{"ol"},      .{"optgroup"}, .{"option"},   .{"p"},          .{"param"},
    .{"search"},  .{"section"},  .{"summary"}, .{"table"},    .{"tbody"},    .{"td"},         .{"tfoot"},
    .{"th"},      .{"thead"},    .{"title"},   .{"tr"},       .{"track"},    .{"ul"},
});

const raw_text_tags = [_][]const u8{ "script", "pre", "textarea", "style" };

/// HTML block start condition 1-6 for a line beginning with `<` (0 = none).
fn htmlBlockStart(s: []const u8) u8 {
    if (s.len < 2) return 0;
    const c1 = s[1];
    if (c1 == '!') {
        if (std.mem.startsWith(u8, s, "<!--")) return 2;
        if (std.mem.startsWith(u8, s, "<![CDATA[")) return 5;
        return if (s.len > 2 and std.ascii.isAlphabetic(s[2])) 4 else 0;
    }
    if (c1 == '?') return 3;
    const name_start: usize = if (c1 == '/') 2 else 1;
    var j = name_start;
    while (j < s.len and std.ascii.isAlphanumeric(s[j])) j += 1;
    const len = j - name_start;
    if (len == 0 or len > 10) return 0;
    var lower_buf: [10]u8 = undefined;
    const name = std.ascii.lowerString(&lower_buf, s[name_start..j]);
    if (c1 != '/' and (j == s.len or isHtmlSpace(s[j]) or s[j] == '>')) {
        for (raw_text_tags) |tag| if (std.mem.eql(u8, name, tag)) return 1;
    }
    if (html_block_tags.has(name)) {
        if (j == s.len or isSpaceOrTab(s[j]) or s[j] == '>') return 6;
        if (s[j] == '/' and j + 1 < s.len and s[j + 1] == '>') return 6;
    }
    return 0;
}

/// End condition for HTML block types 1-5.
fn htmlBlockEnds(kind: u8, line: []const u8) bool {
    switch (kind) {
        1 => {
            var i: usize = 0;
            while (std.mem.indexOfPos(u8, line, i, "</")) |at| : (i = at + 2) {
                const rest = line[at + 2 ..];
                for (raw_text_tags) |tag| {
                    if (rest.len > tag.len and rest[tag.len] == '>' and std.ascii.eqlIgnoreCase(rest[0..tag.len], tag)) return true;
                }
            }
            return false;
        },
        2 => return std.mem.indexOf(u8, line, "-->") != null,
        3 => return std.mem.indexOf(u8, line, "?>") != null,
        4 => return std.mem.indexOfScalar(u8, line, '>') != null,
        5 => return std.mem.indexOf(u8, line, "]]>") != null,
        else => return false,
    }
}

fn isThematicBreak(s: []const u8) bool {
    var count: usize = 0;
    for (s) |ch| {
        if (isSpaceOrTab(ch)) continue;
        if (ch != s[0]) return false;
        count += 1;
    }
    return count >= 3;
}


const PlaceholderRef = struct { index: usize, len: usize };

fn matchPlaceholder(text: []const u8) ?PlaceholderRef {
    if (text.len < 3 or text[0] != placeholder_mark) return null;
    var i: usize = 1;
    while (i < text.len and std.ascii.isDigit(text[i])) : (i += 1) {}
    if (i == 1 or i >= text.len or text[i] != placeholder_mark) return null;
    const index = std.fmt.parseInt(usize, text[1..i], 10) catch return null;
    return .{ .index = index, .len = i + 1 };
}

/// A line that consists of nothing but one placeholder is a block of its own.
fn solePlaceholder(line: []const u8) ?usize {
    const t = std.mem.trimEnd(u8, line, " \t");
    const ref = matchPlaceholder(t) orelse return null;
    return if (ref.len == t.len) ref.index else null;
}

fn isMoreMarker(line: []const u8) bool {
    const t = std.mem.trimEnd(u8, line, " \t");
    return std.mem.eql(u8, t, "<!--more-->") or std.mem.eql(u8, t, "<!-- more -->");
}

const HeadingAttr = struct { text: []const u8, id: ?[]const u8 };

/// Split a trailing `{#custom-id}` attribute off a heading.
fn splitHeadingId(text: []const u8) HeadingAttr {
    const t = std.mem.trimEnd(u8, text, " \t");
    if (t.len < 4 or t[t.len - 1] != '}') return .{ .text = text, .id = null };
    const open = std.mem.lastIndexOf(u8, t, "{#") orelse return .{ .text = text, .id = null };
    const id = t[open + 2 .. t.len - 1];
    if (id.len == 0) return .{ .text = text, .id = null };
    for (id) |c| {
        if (c < 0x80 and !std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != ':' and c != '.') {
            return .{ .text = text, .id = null };
        }
    }
    return .{ .text = std.mem.trimEnd(u8, t[0..open], " \t"), .id = id };
}

const Alignment = enum(u8) { none, left, center, right };

const CellIter = struct {
    s: []const u8,
    pos: usize = 0,
    done: bool = false,
    bt_scanned: bool = false,
    bt_pos: [max_backticks + 1]usize = @splat(0),

    fn init(line: []const u8) CellIter {
        var s = std.mem.trim(u8, line, " \t");
        if (s.len > 0 and s[0] == '|') s = s[1..];
        if (s.len > 0 and s[s.len - 1] == '|') {
            var bs: usize = 0;
            while (bs + 1 < s.len and s[s.len - 2 - bs] == '\\') : (bs += 1) {}
            if (bs % 2 == 0) s = s[0 .. s.len - 1];
        }
        return .{ .s = s };
    }

    fn next(it: *CellIter) ?[]const u8 {
        if (it.done) return null;
        const s = it.s;
        const start = it.pos;
        var i = start;
        while (i < s.len) {
            const c = s[i];
            if (c == '\\' and i + 1 < s.len) {
                i += 2;
            } else if (c == '`') {
                var ticks: usize = 0;
                while (i + ticks < s.len and s[i + ticks] == '`') : (ticks += 1) {}
                if (ticks > max_backticks or (it.bt_scanned and it.bt_pos[ticks] <= i)) {
                    i += ticks;
                    continue;
                }
                var k = i + ticks;
                var closed = false;
                while (k < s.len) {
                    if (s[k] == '`') {
                        var ct: usize = 0;
                        while (k + ct < s.len and s[k + ct] == '`') : (ct += 1) {}
                        if (ct == ticks) {
                            i = k + ct;
                            closed = true;
                            break;
                        }
                        if (!it.bt_scanned and ct <= max_backticks) it.bt_pos[ct] = k;
                        k += ct;
                    } else {
                        k += 1;
                    }
                }
                if (!closed) {
                    it.bt_scanned = true;
                    i += ticks;
                }
            } else if (c == '|') {
                it.pos = i + 1;
                return std.mem.trim(u8, s[start..i], " \t");
            } else {
                i += 1;
            }
        }
        it.done = true;
        return std.mem.trim(u8, s[start..], " \t");
    }
};

fn cellAlignment(cell: []const u8) ?Alignment {
    if (cell.len == 0) return null;
    const left = cell[0] == ':';
    const right = cell[cell.len - 1] == ':';
    const start: usize = if (left) 1 else 0;
    const end: usize = if (right and cell.len > start) cell.len - 1 else cell.len;
    if (end <= start) return null;
    for (cell[start..end]) |ch| if (ch != '-') return null;
    return if (left and right) .center else if (left) .left else if (right) .right else .none;
}

/// Number of columns if `line` is a table delimiter row (`| :-- | --: |`).
fn delimiterRowColumns(line: []const u8) ?usize {
    for (line) |c| {
        switch (c) {
            '|', '-', ':', ' ', '\t' => {},
            else => return null,
        }
    }
    var it = CellIter.init(line);
    var n: usize = 0;
    while (it.next()) |cell| : (n += 1) {
        if (cellAlignment(cell) == null) return null;
    }
    return n;
}

fn countCells(line: []const u8) usize {
    var it = CellIter.init(line);
    var n: usize = 0;
    while (it.next()) |_| n += 1;
    return n;
}

const FootnoteHeader = struct { id: []const u8, rest: []const u8 };

/// `[^id]: text` at the start of `s`.
fn parseFootnoteDefHeader(s: []const u8) ?FootnoteHeader {
    if (!std.mem.startsWith(u8, s, "[^")) return null;
    const close = std.mem.indexOf(u8, s[2..], "]:") orelse return null;
    const id = s[2 .. 2 + close];
    if (id.len == 0 or std.mem.indexOfAny(u8, id, " \t") != null) return null;
    return .{ .id = id, .rest = std.mem.trim(u8, s[2 + close + 2 ..], " \t") };
}

const UrlSpan = struct { start: usize, end: usize };

/// Bare `http://` / `https://` URL whose scheme colon sits at `colon`. The
/// scheme has to lie inside the pending text run so it has not been emitted.
/// Inside `[...]` the URL also ends at `]` so it cannot swallow the link syntax.
fn bareUrlAt(s: []const u8, run_start: usize, colon: usize, in_brackets: bool) ?UrlSpan {
    const body = colon + 3;
    if (body >= s.len or s[colon + 1] != '/' or s[colon + 2] != '/') return null;
    const start = if (colon >= run_start + 5 and std.mem.eql(u8, s[colon - 5 .. colon], "https"))
        colon - 5
    else if (colon >= run_start + 4 and std.mem.eql(u8, s[colon - 4 .. colon], "http"))
        colon - 4
    else
        return null;
    if (start > 0 and std.ascii.isAlphanumeric(s[start - 1])) return null;
    var end = body;
    var open_parens: usize = 0;
    var close_parens: usize = 0;
    while (end < s.len) : (end += 1) {
        const c = s[end];
        if (c <= 0x20 or c == '<' or c == '>' or c == 0x7F or (c == ']' and in_brackets)) break;
        if (c == '(') open_parens += 1 else if (c == ')') close_parens += 1;
    }
    // Trailing sentence punctuation and unbalanced `)` belong to the prose.
    while (end > body) {
        switch (s[end - 1]) {
            '?', '!', '.', ',', ':', ';', '*', '_', '~', '\'', '"' => end -= 1,
            ')' => {
                if (close_parens <= open_parens) break;
                close_parens -= 1;
                end -= 1;
            },
            else => break,
        }
    }
    if (end <= body) return null;
    return .{ .start = start, .end = end };
}


const Kind = enum(u8) {
    document,
    block_quote,
    list,
    item,
    paragraph,
    heading,
    thematic_break,
    code_block,
    html_block,
    table,
    placeholder,
    more_marker,
    footnote_def,

    fn acceptsLines(k: Kind) bool {
        return switch (k) {
            .paragraph, .code_block, .html_block, .table => true,
            else => false,
        };
    }

    fn canContain(parent: Kind, child: Kind) bool {
        return switch (parent) {
            .document, .block_quote, .item => child != .item,
            .list => child == .item,
            else => false,
        };
    }
};

const Node = struct {
    kind: Kind,
    open: bool = true,
    depth: u8 = 0,
    /// Heading level, or HTML block type (1-7).
    level: u8 = 0,
    fenced: bool = false,
    fence_char: u8 = 0,
    fence_offset: u8 = 0,
    ordered: bool = false,
    tight: bool = true,
    /// Bullet character or ordered-list delimiter.
    list_char: u8 = 0,
    fence_len: u32 = 0,
    /// Ordered list start number; placeholder index; table column count.
    num: u32 = 0,
    /// List item: marker indentation and content offset. Table: offset of the
    /// per-column alignment bytes in `content`.
    marker_offset: u32 = 0,
    padding: u32 = 0,
    start_line: u32 = 0,
    end_line: u32 = 0,
    /// Leaf text: `content[start..end]`.
    start: u32 = 0,
    end: u32 = 0,
    /// Fence info string / table header row / footnote id: `content[aux_start..aux_end]`.
    aux_start: u32 = 0,
    aux_end: u32 = 0,
    parent: ?*Node = null,
    first_child: ?*Node = null,
    last_child: ?*Node = null,
    prev: ?*Node = null,
    next: ?*Node = null,

    fn unlink(n: *Node) void {
        const parent = n.parent orelse return;
        if (n.prev) |pv| pv.next = n.next else parent.first_child = n.next;
        if (n.next) |nx| nx.prev = n.prev else parent.last_child = n.prev;
        n.parent = null;
        n.prev = null;
        n.next = null;
    }

    /// A blank line separates this block from its next sibling.
    fn endsWithBlankLine(n: *const Node) bool {
        const nx = n.next orelse return false;
        return n.end_line + 1 != nx.start_line;
    }
};

const LinkDef = struct { url: []const u8, title: []const u8 };

const Start = enum { none, container, leaf, done };
const Cont = enum { matched, failed, done };

/// The block phase of the CommonMark parsing strategy: each line is matched
/// against the open containers, may open new blocks, and what remains is
/// added to the deepest open leaf.
const Parser = struct {
    a: std.mem.Allocator,
    strict: bool,
    doc: *Node,
    tip: *Node,
    oldtip: *Node,
    last_matched: *Node,
    content: std.ArrayList(u8) = .empty,
    refs: std.StringHashMapUnmanaged(LinkDef) = .empty,
    footnote_defs: std.ArrayList(*Node) = .empty,
    label_buf: std.ArrayList(u8) = .empty,
    line: []const u8 = "",
    line_no: u32 = 0,
    offset: usize = 0,
    column: usize = 0,
    next_nonspace: usize = 0,
    next_nonspace_column: usize = 0,
    indent: usize = 0,
    indented: bool = false,
    blank: bool = false,
    partially_consumed_tab: bool = false,
    all_closed: bool = true,

    fn parse(p: *Parser, src: []const u8) !void {
        var pos: usize = 0;
        while (pos < src.len) {
            const end = std.mem.indexOfScalarPos(u8, src, pos, '\n') orelse src.len;
            p.line_no += 1;
            try p.incorporateLine(src[pos..end]);
            pos = end + 1;
        }
        var n = p.tip;
        while (true) {
            const parent = n.parent;
            try p.finalize(n, p.line_no);
            n = parent orelse break;
        }
    }

    fn contentLen(p: *const Parser) u32 {
        return @intCast(p.content.items.len);
    }

    fn peek(p: *const Parser) u8 {
        return if (p.offset < p.line.len) p.line[p.offset] else 0xFF;
    }

    fn findNextNonspace(p: *Parser) void {
        const ln = p.line;
        var i = p.offset;
        var cols = p.column;
        while (i < ln.len) : (i += 1) {
            const c = ln[i];
            if (c == ' ') cols += 1 else if (c == '\t') cols += 4 - (cols % 4) else break;
        }
        p.blank = i >= ln.len;
        p.next_nonspace = i;
        p.next_nonspace_column = cols;
        p.indent = cols - p.column;
        p.indented = p.indent >= 4;
    }

    fn advanceNextNonspace(p: *Parser) void {
        p.offset = p.next_nonspace;
        p.column = p.next_nonspace_column;
        p.partially_consumed_tab = false;
    }

    /// Advance by `count` bytes, or by `count` columns (tabs may be split).
    fn advanceOffset(p: *Parser, count_in: usize, columns: bool) void {
        var count = count_in;
        const ln = p.line;
        while (count > 0 and p.offset < ln.len) {
            if (ln[p.offset] == '\t') {
                const to_tab = 4 - (p.column % 4);
                if (columns) {
                    p.partially_consumed_tab = to_tab > count;
                    const step = @min(to_tab, count);
                    p.column += step;
                    if (!p.partially_consumed_tab) p.offset += 1;
                    count -= step;
                } else {
                    p.partially_consumed_tab = false;
                    p.column += to_tab;
                    p.offset += 1;
                    count -= 1;
                }
            } else {
                p.partially_consumed_tab = false;
                p.offset += 1;
                p.column += 1;
                count -= 1;
            }
        }
    }

    fn incorporateLine(p: *Parser, ln: []const u8) !void {
        p.line = ln;
        p.offset = 0;
        p.column = 0;
        p.blank = false;
        p.partially_consumed_tab = false;
        p.oldtip = p.tip;

        // Match the line against every open container, outermost first.
        var container = p.doc;
        while (container.last_child) |lc| {
            if (!lc.open) break;
            p.findNextNonspace();
            switch (try p.continueBlock(lc)) {
                .matched => container = lc,
                .failed => break,
                .done => return,
            }
        }
        p.all_closed = container == p.oldtip;
        p.last_matched = container;

        // Open new blocks unless the line belongs to a verbatim leaf.
        var matched_leaf = container.kind != .paragraph and container.kind.acceptsLines();
        const special: *const [256]bool = if (p.strict) &block_special_strict else &block_special_ext;
        while (!matched_leaf) {
            p.findNextNonspace();
            if (p.blank or (!p.indented and !special[ln[p.next_nonspace]])) {
                p.advanceNextNonspace();
                break;
            }
            switch (try p.tryBlockStart(container)) {
                .none => {
                    p.advanceNextNonspace();
                    break;
                },
                .container => container = p.tip,
                .leaf => {
                    container = p.tip;
                    matched_leaf = true;
                },
                .done => return,
            }
        }

        // What remains is text for the tip.
        if (!p.all_closed and !p.blank and p.tip.kind == .paragraph) {
            try p.addLine(); // lazy paragraph continuation
            return;
        }
        try p.closeUnmatchedBlocks();
        if (container.kind.acceptsLines()) {
            try p.addLine();
            if (container.kind == .html_block and container.level >= 1 and container.level <= 5 and
                htmlBlockEnds(container.level, ln[@min(p.offset, ln.len)..]))
            {
                try p.finalize(container, p.line_no);
            }
        } else if (p.offset < ln.len and !p.blank) {
            _ = try p.addChild(.paragraph);
            p.advanceNextNonspace();
            try p.addLine();
        }
    }

    fn continueBlock(p: *Parser, n: *Node) !Cont {
        const ln = p.line;
        switch (n.kind) {
            .document, .list => return .matched,
            .block_quote => {
                if (p.indented or p.blank or ln[p.next_nonspace] != '>') return .failed;
                p.advanceNextNonspace();
                p.advanceOffset(1, false);
                if (isSpaceOrTab(p.peek())) p.advanceOffset(1, true);
                return .matched;
            },
            .item => {
                if (p.blank) {
                    if (n.first_child == null) return .failed; // blank line after an empty item
                    p.advanceNextNonspace();
                } else if (p.indent >= n.marker_offset + n.padding) {
                    p.advanceOffset(n.marker_offset + n.padding, true);
                } else {
                    return .failed;
                }
                return .matched;
            },
            .paragraph => return if (p.blank) .failed else .matched,
            .code_block => {
                if (!n.fenced) {
                    if (p.indent >= 4) {
                        p.advanceOffset(4, true);
                    } else if (p.blank) {
                        p.advanceNextNonspace();
                    } else {
                        return .failed;
                    }
                    return .matched;
                }
                if (p.indent <= 3 and !p.blank and ln[p.next_nonspace] == n.fence_char) {
                    var i = p.next_nonspace;
                    while (i < ln.len and ln[i] == n.fence_char) i += 1;
                    if (i - p.next_nonspace >= n.fence_len and isBlank(ln[i..])) {
                        try p.finalize(n, p.line_no);
                        return .done;
                    }
                }
                var skip = n.fence_offset;
                while (skip > 0 and isSpaceOrTab(p.peek())) : (skip -= 1) p.advanceOffset(1, true);
                return .matched;
            },
            .html_block => return if (p.blank and n.level >= 6) .failed else .matched,
            .table => {
                if (p.blank) return .failed;
                const rest = ln[p.next_nonspace..];
                if (std.mem.indexOfScalar(u8, rest, '|') == null) return .failed;
                if (!p.indented and startsOtherBlock(rest)) return .failed;
                return .matched;
            },
            .footnote_def => {
                // Only indented lines continue a footnote; they are folded into one line.
                if (p.blank or !p.indented) return .failed;
                try p.content.append(p.a, ' ');
                try p.content.appendSlice(p.a, std.mem.trimEnd(u8, ln[p.next_nonspace..], " \t"));
                n.end = p.contentLen();
                return .done;
            },
            .heading, .thematic_break, .placeholder, .more_marker => return .failed,
        }
    }

    /// Lines that end a table even though they contain a `|`.
    fn startsOtherBlock(rest: []const u8) bool {
        return switch (rest[0]) {
            '>' => true,
            '#' => atxLevel(rest) != 0,
            '`', '~' => rest.len >= 3 and rest[1] == rest[0] and rest[2] == rest[0],
            '-', '*', '_' => isThematicBreak(rest),
            else => false,
        };
    }

    fn atxLevel(rest: []const u8) u8 {
        var level: u8 = 0;
        while (level < rest.len and level < 7 and rest[level] == '#') level += 1;
        if (level > 6) return 0;
        if (level < rest.len and !isSpaceOrTab(rest[level])) return 0;
        return level;
    }

    fn tryBlockStart(p: *Parser, container: *Node) !Start {
        const ln = p.line;
        const nn = p.next_nonspace;
        const rest = ln[nn..];
        const c = rest[0];

        if (!p.strict) {
            if (c == placeholder_mark) {
                if (solePlaceholder(rest)) |index| {
                    try p.closeUnmatchedBlocks();
                    const n = try p.addChild(.placeholder);
                    n.num = std.math.cast(u32, index) orelse none;
                    return .done;
                }
            } else if (c == '<' and isMoreMarker(rest)) {
                try p.closeUnmatchedBlocks();
                _ = try p.addChild(.more_marker);
                return .done;
            }
        }

        if (p.indented) {
            if (p.tip.kind == .paragraph) return .none;
            p.advanceOffset(4, true);
            try p.closeUnmatchedBlocks();
            _ = try p.addChild(.code_block);
            return .leaf;
        }

        switch (c) {
            '>' => {
                if (container.depth >= max_nesting) return .none;
                p.advanceNextNonspace();
                p.advanceOffset(1, false);
                if (isSpaceOrTab(p.peek())) p.advanceOffset(1, true);
                try p.closeUnmatchedBlocks();
                _ = try p.addChild(.block_quote);
                return .container;
            },
            '#' => {
                const level = atxLevel(rest);
                if (level == 0) return .none;
                var text = std.mem.trim(u8, rest[level..], " \t");
                var e = text.len;
                while (e > 0 and text[e - 1] == '#') e -= 1;
                if (e == 0) {
                    text = "";
                } else if (e < text.len and isSpaceOrTab(text[e - 1])) {
                    text = std.mem.trimEnd(u8, text[0..e], " \t");
                }
                try p.closeUnmatchedBlocks();
                const n = try p.addChild(.heading);
                n.level = level;
                try p.content.appendSlice(p.a, text);
                n.end = p.contentLen();
                return .done;
            },
            '`', '~' => {
                var len: usize = 1;
                while (len < rest.len and rest[len] == c) len += 1;
                if (len < 3) return .none;
                const info = std.mem.trim(u8, rest[len..], " \t");
                if (c == '`' and std.mem.indexOfScalar(u8, info, '`') != null) return .none;
                try p.closeUnmatchedBlocks();
                const n = try p.addChild(.code_block);
                n.fenced = true;
                n.fence_char = c;
                n.fence_len = @intCast(len);
                n.fence_offset = @intCast(p.indent);
                try p.content.appendSlice(p.a, info);
                n.aux_end = p.contentLen();
                n.start = n.aux_end;
                n.end = n.aux_end;
                return .done;
            },
            '<' => {
                var kind = htmlBlockStart(rest);
                if (kind == 0) {
                    // Type 7 cannot interrupt a paragraph (nor steal a lazy continuation line).
                    if (container.kind == .paragraph) return .none;
                    if (!p.all_closed and p.tip.kind == .paragraph) return .none;
                    const end = scanOpenCloseTag(rest, 0) orelse return .none;
                    for (rest[end..]) |ch| if (!isHtmlSpace(ch)) return .none;
                    kind = 7;
                }
                try p.closeUnmatchedBlocks();
                const n = try p.addChild(.html_block);
                n.level = kind;
                return .leaf;
            },
            '=' => return p.trySetext(container, rest),
            '-' => {
                if (!p.strict and container.kind == .paragraph) {
                    const t = try p.tryTable(container, rest);
                    if (t != .none) return t;
                }
                const s = try p.trySetext(container, rest);
                if (s != .none) return s;
                if (isThematicBreak(rest)) return p.thematicBreak();
                return p.tryListItem(container);
            },
            '*' => {
                if (isThematicBreak(rest)) return p.thematicBreak();
                return p.tryListItem(container);
            },
            '_' => return if (isThematicBreak(rest)) p.thematicBreak() else .none,
            '+', '0'...'9' => return p.tryListItem(container),
            // Extensions; these bytes are only "special" outside strict mode.
            '|', ':' => return if (!p.strict and container.kind == .paragraph) p.tryTable(container, rest) else .none,
            '[' => {
                if (p.strict) return .none;
                const header = parseFootnoteDefHeader(rest) orelse return .none;
                try p.closeUnmatchedBlocks();
                const n = try p.addChild(.footnote_def);
                try p.content.appendSlice(p.a, header.id);
                n.aux_end = p.contentLen();
                n.start = n.aux_end;
                try p.content.appendSlice(p.a, header.rest);
                n.end = p.contentLen();
                try p.footnote_defs.append(p.a, n);
                return .done;
            },
            else => return .none,
        }
    }

    fn thematicBreak(p: *Parser) !Start {
        try p.closeUnmatchedBlocks();
        _ = try p.addChild(.thematic_break);
        return .done;
    }

    fn trySetext(p: *Parser, para: *Node, rest: []const u8) !Start {
        if (para.kind != .paragraph) return .none;
        var i: usize = 1;
        while (i < rest.len and rest[i] == rest[0]) i += 1;
        if (!isBlank(rest[i..])) return .none;
        try p.closeUnmatchedBlocks();
        try p.extractRefDefs(para);
        if (para.start >= para.end) return .none;
        para.kind = .heading;
        para.level = if (rest[0] == '=') 1 else 2;
        try p.finalize(para, p.line_no);
        return .done;
    }

    fn tryListItem(p: *Parser, container: *Node) !Start {
        const depth = if (container.kind == .list) container.depth - 1 else container.depth;
        if (depth >= max_nesting) return .none;
        const ln = p.line;
        const nn = p.next_nonspace;
        const marker_offset = p.indent;
        var ordered = false;
        var number: u32 = 0;
        var list_char = ln[nn];
        var marker_len: usize = 1;
        if (std.ascii.isDigit(list_char)) {
            var j = nn;
            while (j < ln.len and j - nn < 9 and std.ascii.isDigit(ln[j])) : (j += 1) number = number * 10 + (ln[j] - '0');
            if (j >= ln.len or (ln[j] != '.' and ln[j] != ')')) return .none;
            if (container.kind == .paragraph and number != 1) return .none;
            ordered = true;
            list_char = ln[j];
            marker_len = j + 1 - nn;
        }
        const after = nn + marker_len;
        if (after < ln.len and !isSpaceOrTab(ln[after])) return .none;
        // An empty item cannot interrupt a paragraph.
        if (container.kind == .paragraph and isBlank(ln[after..])) return .none;

        p.advanceNextNonspace();
        p.advanceOffset(marker_len, true);
        const spaces_col = p.column;
        const spaces_off = p.offset;
        while (true) {
            p.advanceOffset(1, true);
            if (!(p.column - spaces_col < 5 and isSpaceOrTab(p.peek()))) break;
        }
        const blank_item = p.offset >= ln.len;
        const spaces_after = p.column - spaces_col;
        var padding = marker_len + spaces_after;
        if (spaces_after >= 5 or spaces_after < 1 or blank_item) {
            padding = marker_len + 1;
            p.column = spaces_col;
            p.offset = spaces_off;
            p.partially_consumed_tab = false;
            if (isSpaceOrTab(p.peek())) p.advanceOffset(1, true);
        }

        try p.closeUnmatchedBlocks();
        if (p.tip.kind != .list or container.ordered != ordered or container.list_char != list_char) {
            const list = try p.addChild(.list);
            list.ordered = ordered;
            list.list_char = list_char;
            list.num = number;
        }
        const item = try p.addChild(.item);
        item.marker_offset = @intCast(marker_offset);
        item.padding = @intCast(padding);
        return .container;
    }

    /// GFM table: `rest` is a delimiter row and the paragraph's last line a
    /// header row with the same number of cells.
    fn tryTable(p: *Parser, para: *Node, rest: []const u8) !Start {
        const columns = delimiterRowColumns(rest) orelse return .none;
        if (para.end <= para.start) return .none;
        const buf = p.content.items;
        const old_end = para.end;
        var header_start = old_end - 1;
        while (header_start > para.start and buf[header_start - 1] != '\n') header_start -= 1;
        const header = buf[header_start .. old_end - 1];
        if (std.mem.indexOfScalar(u8, header, '|') == null or countCells(header) != columns) return .none;

        try p.closeUnmatchedBlocks();
        para.end = header_start;
        try p.finalize(para, p.line_no -| 2);
        if (header_start == para.start) para.unlink(); // the header was the whole paragraph
        const table = try p.addChild(.table);
        table.start_line = p.line_no - 1;
        table.aux_start = header_start;
        table.aux_end = old_end - 1;
        table.marker_offset = p.contentLen();
        table.num = @intCast(columns);
        var it = CellIter.init(rest);
        while (it.next()) |cell| try p.content.append(p.a, @intFromEnum(cellAlignment(cell).?));
        table.start = p.contentLen();
        table.end = table.start;
        return .done;
    }

    fn addLine(p: *Parser) !void {
        if (p.partially_consumed_tab) {
            p.offset += 1; // skip the tab, keep the columns it still covers
            try p.content.appendNTimes(p.a, ' ', 4 - (p.column % 4));
        }
        if (p.offset < p.line.len) try p.content.appendSlice(p.a, p.line[p.offset..]);
        try p.content.append(p.a, '\n');
        p.tip.end = p.contentLen();
    }

    fn addChild(p: *Parser, kind: Kind) !*Node {
        while (!p.tip.kind.canContain(kind)) try p.finalize(p.tip, p.line_no - 1);
        const parent = p.tip;
        const n = try p.a.create(Node);
        const at = p.contentLen();
        n.* = .{
            .kind = kind,
            .depth = parent.depth + 1,
            .parent = parent,
            .prev = parent.last_child,
            .start_line = p.line_no,
            .end_line = p.line_no,
            .start = at,
            .end = at,
            .aux_start = at,
            .aux_end = at,
        };
        if (parent.last_child) |lc| lc.next = n else parent.first_child = n;
        parent.last_child = n;
        p.tip = n;
        return n;
    }

    fn closeUnmatchedBlocks(p: *Parser) !void {
        if (p.all_closed) return;
        while (p.oldtip != p.last_matched) {
            const parent = p.oldtip.parent.?;
            try p.finalize(p.oldtip, p.line_no - 1);
            p.oldtip = parent;
        }
        p.all_closed = true;
    }

    fn finalize(p: *Parser, n: *Node, line: u32) !void {
        const above = n.parent;
        n.open = false;
        n.end_line = line;
        switch (n.kind) {
            // A paragraph that held nothing but definitions stays in the tree (it
            // still counts as a block when list tightness is decided, as in
            // commonmark.js) and is skipped when rendering.
            .paragraph => try p.extractRefDefs(n),
            .code_block => if (!n.fenced) {
                // Trailing blank lines are not part of an indented code block.
                const buf = p.content.items;
                var e = n.end;
                while (e > n.start) {
                    var line_start = e - 1;
                    while (line_start > n.start and buf[line_start - 1] != '\n') line_start -= 1;
                    if (!isBlank(buf[line_start .. e - 1])) break;
                    e = line_start;
                }
                n.end = e;
                const lines: u32 = @intCast(std.mem.count(u8, buf[n.start..e], "\n"));
                n.end_line = n.start_line + lines -| 1;
            },
            .list => {
                n.end_line = n.last_child.?.end_line;
                var item = n.first_child;
                outer: while (item) |it| : (item = it.next) {
                    if (it.endsWithBlankLine()) {
                        n.tight = false;
                        break;
                    }
                    var sub = it.first_child;
                    while (sub) |s| : (sub = s.next) {
                        if (s.endsWithBlankLine()) {
                            n.tight = false;
                            break :outer;
                        }
                    }
                }
            },
            .item => n.end_line = if (n.last_child) |lc| lc.end_line else n.start_line,
            else => {},
        }
        if (above) |parent| p.tip = parent;
    }

    /// Strip leading link reference definitions off a paragraph.
    fn extractRefDefs(p: *Parser, n: *Node) !void {
        while (n.start < n.end and p.content.items[n.start] == '[') {
            const consumed = try p.parseReference(p.content.items[n.start..n.end]);
            if (consumed == 0) break;
            n.start += @intCast(consumed);
        }
    }

    fn parseReference(p: *Parser, s: []const u8) !usize {
        const label_len = scanLinkLabel(s, 0);
        if (label_len == 0 or label_len >= s.len or s[label_len] != ':') return 0;
        var pos = skipSpnl(s, label_len + 1);
        const dest = scanLinkDest(s, pos) orelse return 0;
        if (dest.end == dest.start and dest.next == pos) return 0; // nothing but `)`
        pos = dest.next;
        const before_title = pos;
        pos = skipSpnl(s, pos);
        var title: ?Span = null;
        if (pos != before_title) title = scanLinkTitle(s, pos);
        if (title) |t| pos = t.next else pos = before_title;
        var line_end = spaceToLineEnd(s, pos);
        if (line_end == null and title != null) {
            // The would-be title is ordinary text on the next line.
            title = null;
            line_end = spaceToLineEnd(s, before_title);
        }
        const end = line_end orelse return 0;

        const key = try normalizeLabel(&p.label_buf, p.a, s[1 .. label_len - 1]);
        if (key.len == 0) return 0;
        const gop = try p.refs.getOrPut(p.a, key);
        if (!gop.found_existing) {
            gop.key_ptr.* = try p.a.dupe(u8, key);
            gop.value_ptr.* = .{
                .url = try unescape(p.a, s[dest.start..dest.end], true),
                .title = if (title) |t| try unescape(p.a, s[t.start..t.end], true) else "",
            };
        }
        return end;
    }

    fn spaceToLineEnd(s: []const u8, pos: usize) ?usize {
        var i = pos;
        while (i < s.len and isSpaceOrTab(s[i])) i += 1;
        if (i >= s.len) return i;
        return if (s[i] == '\n') i + 1 else null;
    }
};


const ItemKind = enum(u8) {
    text,
    code,
    softbreak,
    hardbreak,
    html,
    /// Run of `*`, `_` or `~`: closing tags, leftover literal characters, opening tags.
    delim,
    link_open,
    link_close,
    image_open,
    image_close,
    autolink,
    email,
    bare_url,
    placeholder,
    footnote_ref,
};

const Item = struct {
    kind: ItemKind,
    text: []const u8 = "",
    /// delim: literal characters left; link/image: index into `links`;
    /// placeholder: fragment index; footnote_ref: ordinal.
    n: u32 = 0,
    /// delim: head of the opening tag list; image_open: index of its image_close.
    x: u32 = none,
    /// delim: head of the closing tag list.
    y: u32 = none,
};

const Delim = struct {
    item: u32,
    count: u32,
    orig: u32,
    ch: u8,
    can_open: bool,
    can_close: bool,
    prev: u32,
    next: u32 = none,
    close_tail: u32 = none,
};

const Bracket = struct {
    item: u32,
    /// Index of the first byte after `[`.
    pos: usize,
    image: bool,
    /// Another bracket follows: this one cannot be a shortcut reference.
    bracket_after: bool = false,
    /// Top of the delimiter stack when the bracket was opened.
    delim_bottom: u32,
};

const TagKind = enum(u8) { em = 1, strong = 2, del = 3 };
const Tag = struct { kind: TagKind, next: u32 };
const LinkInfo = struct { url: []const u8, title: []const u8, width: u32 = 0, height: u32 = 0 };
const Footnote = struct { start: u32, end: u32, order: u32 = 0 };

const Renderer = struct {
    a: std.mem.Allocator,
    opts: Options,
    strict: bool,
    /// Frozen leaf text produced by the block parser.
    content: []const u8,
    refs: *const std.StringHashMapUnmanaged(LinkDef),
    footnotes: std.StringHashMapUnmanaged(Footnote) = .empty,
    used_footnotes: std.ArrayList([]const u8) = .empty,
    out: std.ArrayList(u8) = .empty,
    plain: std.ArrayList(u8) = .empty,
    scratch: std.ArrayList(u8) = .empty,
    label_buf: std.ArrayList(u8) = .empty,
    toc: std.ArrayList(TocEntry) = .empty,
    heading_ids: std.StringHashMapUnmanaged(usize) = .empty,
    more_offset: ?usize = null,

    // Inline state, reused for every leaf.
    items: std.ArrayList(Item) = .empty,
    delims: std.ArrayList(Delim) = .empty,
    brackets: std.ArrayList(Bracket) = .empty,
    tags: std.ArrayList(Tag) = .empty,
    links: std.ArrayList(LinkInfo) = .empty,
    delim_top: u32 = none,
    /// `[` brackets below this stack index precede a completed link and may
    /// no longer open one themselves (no links inside links).
    link_floor: usize = 0,
    has_bare_url: bool = false,
    bt_ready: bool = false,
    bt_scanned: bool = false,
    bt_pos: [max_backticks + 1]usize = undefined,
    // "No terminator after this point" memos keep raw HTML scanning linear.
    no_comment: bool = false,
    no_pi: bool = false,
    no_cdata: bool = false,
    no_decl: bool = false,

    // ── blocks ──

    fn cr(r: *Renderer) !void {
        const items = r.out.items;
        if (items.len > 0 and items[items.len - 1] != '\n') try r.out.append(r.a, '\n');
    }

    fn lit(r: *Renderer, text: []const u8) !void {
        try r.out.appendSlice(r.a, text);
    }

    fn esc(r: *Renderer, out: *std.ArrayList(u8), text: []const u8) !void {
        try appendEscaped(out, r.a, text, !r.strict, false);
    }

    fn renderBlock(r: *Renderer, n: *Node, tight: bool) anyerror!void {
        const a = r.a;
        switch (n.kind) {
            .document, .footnote_def => {},
            .more_marker => {
                if (r.more_offset == null and n.parent.?.kind == .document) r.more_offset = r.out.items.len;
            },
            .placeholder => {
                const fragment = r.placeholderHtml(n.num);
                try r.cr();
                try r.lit(fragment);
                try r.cr();
                try html.appendStripped(&r.plain, a, fragment, true);
                try r.plain.append(a, ' ');
            },
            .thematic_break => {
                try r.cr();
                try r.lit(if (r.strict) "<hr />\n" else "<hr>\n");
            },
            .block_quote => {
                try r.cr();
                try r.lit("<blockquote>\n");
                var child = n.first_child;
                while (child) |c| : (child = c.next) try r.renderBlock(c, false);
                try r.cr();
                try r.lit("</blockquote>\n");
            },
            .list => {
                try r.cr();
                if (!n.ordered) {
                    try r.lit("<ul>\n");
                } else if (n.num != 1) {
                    try r.out.print(a, "<ol start=\"{d}\">\n", .{n.num});
                } else {
                    try r.lit("<ol>\n");
                }
                var item = n.first_child;
                while (item) |it| : (item = it.next) try r.renderItem(it, n.tight);
                try r.cr();
                try r.lit(if (n.ordered) "</ol>\n" else "</ul>\n");
            },
            .item => try r.renderItem(n, tight),
            .paragraph => {
                const text = r.content[n.start..n.end];
                if (!isBlankText(text)) try r.renderParagraph(text, tight, "");
            },
            .heading => try r.renderHeading(n),
            .code_block => {
                try r.cr();
                const code = r.content[n.start..n.end];
                var lang = try unescape(a, r.content[n.aux_start..n.aux_end], false);
                if (std.mem.indexOfAny(u8, lang, " \t")) |sp| lang = lang[0..sp];
                if (lang.len > 0) {
                    try r.lit("<pre><code class=\"language-");
                    try r.esc(&r.out, lang);
                    try r.lit("\">");
                } else {
                    try r.lit("<pre><code>");
                }
                if (!r.strict and r.opts.highlight_code and lang.len > 0) {
                    try highlighter.appendHighlighted(&r.out, a, code, lang);
                } else {
                    try r.esc(&r.out, code);
                }
                try r.lit("</code></pre>\n");
                try r.plain.appendSlice(a, code);
                try r.plain.append(a, ' ');
            },
            .html_block => {
                try r.cr();
                const raw = r.content[n.start..n.end];
                if (r.opts.raw_html) try r.lit(raw) else try r.esc(&r.out, raw);
                try r.cr();
                // Visible text of raw HTML still counts towards search and word counts.
                try html.appendStripped(&r.plain, a, raw, true);
                try r.plain.append(a, ' ');
            },
            .table => try r.renderTable(n),
        }
    }

    fn renderItem(r: *Renderer, n: *Node, tight: bool) anyerror!void {
        var child = n.first_child;
        var task: ?bool = null;
        if (!r.strict) {
            if (child) |first| {
                if (first.kind == .paragraph) {
                    const text = r.content[first.start..first.end];
                    if (text.len >= 4 and text[0] == '[' and text[2] == ']' and isSpaceOrTab(text[3])) {
                        if (text[1] == ' ') {
                            task = false;
                        } else if (text[1] == 'x' or text[1] == 'X') {
                            task = true;
                        }
                    }
                }
            }
        }
        if (task) |checked| {
            const first = child.?;
            try r.lit("<li class=\"task-list-item\">");
            const box: []const u8 = if (checked) "<input type=\"checkbox\" disabled checked> " else "<input type=\"checkbox\" disabled> ";
            try r.renderParagraph(r.content[first.start + 4 .. first.end], tight, box);
            child = first.next;
        } else {
            try r.lit("<li>");
        }
        while (child) |c| : (child = c.next) try r.renderBlock(c, tight);
        try r.lit("</li>\n");
    }

    fn renderParagraph(r: *Renderer, text: []const u8, tight: bool, prefix: []const u8) !void {
        if (!tight) {
            try r.cr();
            try r.lit("<p>");
        }
        try r.lit(prefix);
        try r.parseInlines(text);
        try r.renderItems(&r.out);
        if (!tight) try r.lit("</p>\n");
        try r.plain.append(r.a, ' ');
    }

    fn renderHeading(r: *Renderer, n: *Node) !void {
        const a = r.a;
        const text = r.content[n.start..n.end];
        const open_tag = [_]u8{ '<', 'h', '0' + n.level };
        const close_tag = [_]u8{ '<', '/', 'h', '0' + n.level, '>', '\n' };
        try r.cr();
        if (r.strict) {
            try r.lit(&open_tag);
            try r.lit(">");
            try r.parseInlines(text);
            try r.renderItems(&r.out);
            try r.lit(&close_tag);
            try r.plain.append(a, ' ');
            return;
        }
        const attr = splitHeadingId(std.mem.trim(u8, text, " \t\n"));
        r.scratch.clearRetainingCapacity();
        const plain_start = r.plain.items.len;
        try r.parseInlines(attr.text);
        try r.renderItems(&r.scratch);
        const plain_str = std.mem.trim(u8, r.plain.items[plain_start..], " \t\r\n");
        const id = if (attr.id) |explicit| blk: {
            // Reserve it so later auto-generated ids do not collide.
            const gop = try r.heading_ids.getOrPut(a, explicit);
            if (!gop.found_existing) gop.value_ptr.* = 1;
            break :blk explicit;
        } else try r.nextHeadingId(plain_str);
        try r.toc.append(a, .{ .level = n.level, .id = id, .text = try a.dupe(u8, plain_str) });
        try r.lit(&open_tag);
        try r.lit(" id=\"");
        try r.esc(&r.out, id);
        try r.lit("\">");
        try r.lit(r.scratch.items);
        try r.lit(&close_tag);
        try r.plain.append(a, ' ');
    }

    fn nextHeadingId(r: *Renderer, text: []const u8) ![]const u8 {
        const base = try slug.slugify(r.a, text);
        const gop = try r.heading_ids.getOrPut(r.a, base);
        if (!gop.found_existing) {
            gop.value_ptr.* = 1;
            return base;
        }
        var suffix = gop.value_ptr.* + 1;
        while (true) : (suffix += 1) {
            const candidate = try std.fmt.allocPrint(r.a, "{s}-{d}", .{ base, suffix });
            const cand_gop = try r.heading_ids.getOrPut(r.a, candidate);
            if (!cand_gop.found_existing) {
                cand_gop.value_ptr.* = 1;
                if (r.heading_ids.getPtr(base)) |ptr| ptr.* = suffix;
                return candidate;
            }
        }
    }

    fn renderTable(r: *Renderer, n: *Node) !void {
        const aligns = r.content[n.marker_offset .. n.marker_offset + n.num];
        try r.cr();
        try r.lit("<table>\n<thead>\n<tr>\n");
        try r.renderTableRow(r.content[n.aux_start..n.aux_end], aligns, "th");
        try r.lit("</tr>\n</thead>\n");
        if (n.end > n.start) {
            try r.lit("<tbody>\n");
            var rows = std.mem.splitScalar(u8, r.content[n.start .. n.end - 1], '\n');
            while (rows.next()) |row| {
                try r.lit("<tr>\n");
                try r.renderTableRow(row, aligns, "td");
                try r.lit("</tr>\n");
            }
            try r.lit("</tbody>\n");
        }
        try r.lit("</table>\n");
    }

    fn renderTableRow(r: *Renderer, row: []const u8, aligns: []const u8, tag: []const u8) !void {
        const a = r.a;
        var cells = CellIter.init(row);
        for (aligns) |al| {
            var cell: []const u8 = cells.next() orelse "";
            // `\|` is how a cell spells a literal pipe, code spans included.
            if (std.mem.indexOf(u8, cell, "\\|") != null) cell = try std.mem.replaceOwned(u8, a, cell, "\\|", "|");
            try r.out.append(a, '<');
            try r.lit(tag);
            try r.lit(switch (@as(Alignment, @enumFromInt(al))) {
                .none => "",
                .left => " style=\"text-align:left\"",
                .center => " style=\"text-align:center\"",
                .right => " style=\"text-align:right\"",
            });
            try r.out.append(a, '>');
            try r.parseInlines(cell);
            try r.renderItems(&r.out);
            try r.lit("</");
            try r.lit(tag);
            try r.lit(">\n");
            try r.plain.append(a, ' ');
        }
    }

    fn renderFootnotes(r: *Renderer) !void {
        if (r.used_footnotes.items.len == 0) return;
        const a = r.a;
        try r.cr();
        try r.lit("<section class=\"footnotes\" role=\"doc-endnotes\">\n<hr>\n<ol>\n");
        // Index loop: a footnote body may reference further footnotes.
        var idx: usize = 0;
        while (idx < r.used_footnotes.items.len) : (idx += 1) {
            const def = r.footnotes.get(r.used_footnotes.items[idx]) orelse continue;
            const num = idx + 1;
            try r.out.print(a, "<li id=\"fn-{d}\">", .{num});
            try r.parseInlines(r.content[def.start..def.end]);
            try r.renderItems(&r.out);
            try r.out.print(a, " <a href=\"#fnref-{d}\" class=\"footnote-backref\" aria-label=\"Back to reference {d}\">&#8617;</a></li>\n", .{ num, num });
            try r.plain.append(a, ' ');
        }
        try r.lit("</ol>\n</section>\n");
    }

    fn placeholderHtml(r: *const Renderer, index: u32) []const u8 {
        return if (index < r.opts.placeholders.len) r.opts.placeholders[index] else "";
    }

    // ── inline scanning ──

    fn push(r: *Renderer, item: Item) !void {
        try r.items.append(r.a, item);
    }

    /// Scan `raw` into `r.items`. Call `renderItems` before the next scan.
    fn parseInlines(r: *Renderer, raw: []const u8) !void {
        const s = std.mem.trim(u8, raw, " \t\n");
        r.items.clearRetainingCapacity();
        r.delims.clearRetainingCapacity();
        r.brackets.clearRetainingCapacity();
        r.tags.clearRetainingCapacity();
        r.links.clearRetainingCapacity();
        r.delim_top = none;
        r.link_floor = 0;
        r.has_bare_url = false;
        r.bt_ready = false;
        r.bt_scanned = false;
        r.no_comment = false;
        r.no_pi = false;
        r.no_cdata = false;
        r.no_decl = false;

        const special: *const [256]bool = if (r.strict) &inline_special_strict else &inline_special_ext;
        var i: usize = 0;
        while (i < s.len) {
            // Fast path: one item for the whole run of ordinary characters.
            const run_start = i;
            var url: ?UrlSpan = null;
            while (true) {
                while (i < s.len and !special[s[i]]) i += 1;
                if (i >= s.len) break;
                const c = s[i];
                if (c == '!') {
                    if (i + 1 < s.len and s[i + 1] == '[') break;
                } else if (c == ':') {
                    url = bareUrlAt(s, run_start, i, r.brackets.items.len > 0);
                    if (url != null) break;
                } else break;
                i += 1;
            }
            var text_end = if (url) |u| u.start else i;
            if (i < s.len and s[i] == '\n') {
                while (text_end > run_start and s[text_end - 1] == ' ') text_end -= 1;
            }
            if (text_end > run_start) try r.push(.{ .kind = .text, .text = s[run_start..text_end] });
            if (i >= s.len) break;

            const c = s[i];
            switch (c) {
                '\n' => {
                    const hard = i >= 2 and s[i - 1] == ' ' and s[i - 2] == ' ';
                    try r.push(.{ .kind = if (hard) .hardbreak else .softbreak });
                    i += 1;
                    while (i < s.len and s[i] == ' ') i += 1;
                },
                '\\' => {
                    if (i + 1 < s.len and s[i + 1] == '\n') {
                        try r.push(.{ .kind = .hardbreak });
                        i += 2;
                        while (i < s.len and s[i] == ' ') i += 1;
                    } else if (i + 1 < s.len and ascii_punct[s[i + 1]]) {
                        try r.push(.{ .kind = .text, .text = s[i + 1 .. i + 2] });
                        i += 2;
                    } else {
                        try r.push(.{ .kind = .text, .text = s[i .. i + 1] });
                        i += 1;
                    }
                },
                '`' => {
                    var ticks: usize = 1;
                    while (i + ticks < s.len and s[i + ticks] == '`') ticks += 1;
                    if (r.findBacktickClose(s, i + ticks, ticks)) |close| {
                        var code = s[i + ticks .. close];
                        if (code.len >= 2 and isCodePad(code[0]) and isCodePad(code[code.len - 1])) {
                            for (code) |ch| {
                                if (!isCodePad(ch)) {
                                    code = code[1 .. code.len - 1];
                                    break;
                                }
                            }
                        }
                        try r.push(.{ .kind = .code, .text = code });
                        i = close + ticks;
                    } else {
                        try r.push(.{ .kind = .text, .text = s[i .. i + ticks] });
                        i += ticks;
                    }
                },
                '*', '_', '~' => {
                    var n: usize = 1;
                    while (i + n < s.len and s[i + n] == c) n += 1;
                    const run = s[i .. i + n];
                    const flank = if (c == '~' and n != 2) Flanking{} else flanking(s, i, i + n, c);
                    if (flank.can_open or flank.can_close) {
                        const item_index: u32 = @intCast(r.items.items.len);
                        try r.push(.{ .kind = .delim, .text = run, .n = @intCast(n) });
                        const index: u32 = @intCast(r.delims.items.len);
                        try r.delims.append(r.a, .{
                            .item = item_index,
                            .count = @intCast(n),
                            .orig = @intCast(n),
                            .ch = c,
                            .can_open = flank.can_open,
                            .can_close = flank.can_close,
                            .prev = r.delim_top,
                        });
                        if (r.delim_top != none) r.delims.items[r.delim_top].next = index;
                        r.delim_top = index;
                    } else {
                        try r.push(.{ .kind = .text, .text = run });
                    }
                    i += n;
                },
                '[', '!' => {
                    if (c == '[' and !r.strict and i + 1 < s.len and s[i + 1] == '^') {
                        if (try r.footnoteRef(s, i)) |next| {
                            i = next;
                            continue;
                        }
                    }
                    const len: usize = if (c == '!') 2 else 1;
                    if (r.brackets.items.len > 0) r.brackets.items[r.brackets.items.len - 1].bracket_after = true;
                    try r.brackets.append(r.a, .{
                        .item = @intCast(r.items.items.len),
                        .pos = i + len,
                        .image = c == '!',
                        .delim_bottom = r.delim_top,
                    });
                    try r.push(.{ .kind = .text, .text = s[i .. i + len] });
                    i += len;
                },
                ']' => i = try r.closeBracket(s, i),
                '<' => {
                    if (scanAutolink(s, i)) |link| {
                        try r.push(.{ .kind = if (link.email) .email else .autolink, .text = s[i + 1 .. link.end - 1] });
                        i = link.end;
                    } else if (if (r.opts.raw_html) r.scanHtmlTag(s, i) else null) |end| {
                        try r.push(.{ .kind = .html, .text = s[i..end] });
                        i = end;
                    } else {
                        try r.push(.{ .kind = .text, .text = s[i .. i + 1] });
                        i += 1;
                    }
                },
                '&' => {
                    if (scanEntity(s, i)) |e| {
                        var text = e.text;
                        if (text.len == 0) {
                            var buf: [4]u8 = undefined;
                            const len = encodeUtf8(e.cp, &buf);
                            text = try r.a.dupe(u8, buf[0..len]);
                        }
                        try r.push(.{ .kind = .text, .text = text });
                        i += e.len;
                    } else {
                        try r.push(.{ .kind = .text, .text = s[i .. i + 1] });
                        i += 1;
                    }
                },
                ':' => {
                    const u = url.?;
                    try r.push(.{ .kind = .bare_url, .text = s[u.start..u.end] });
                    r.has_bare_url = true;
                    i = u.end;
                },
                placeholder_mark => {
                    if (matchPlaceholder(s[i..])) |ref| {
                        try r.push(.{ .kind = .placeholder, .n = std.math.cast(u32, ref.index) orelse none });
                        i += ref.len;
                    } else {
                        i += 1; // stray NUL: drop it
                    }
                },
                else => unreachable,
            }
        }
        try r.processEmphasis(none);
    }

    fn isCodePad(c: u8) bool {
        return c == ' ' or c == '\n';
    }

    /// Position of the closing backtick run of exactly `len` ticks, searching from `from`.
    fn findBacktickClose(r: *Renderer, s: []const u8, from: usize, len: usize) ?usize {
        if (len > max_backticks) return null;
        if (!r.bt_ready) {
            @memset(&r.bt_pos, 0);
            r.bt_ready = true;
        }
        // The first search that fails runs to the end of the text and leaves the
        // position of the last run of every length in `bt_pos`; from then on a
        // search either fails in O(1) or is certain to find its closer.
        if (r.bt_scanned and r.bt_pos[len] < from) return null;
        var i = from;
        while (std.mem.indexOfScalarPos(u8, s, i, '`')) |at| {
            var end = at + 1;
            while (end < s.len and s[end] == '`') end += 1;
            const n = end - at;
            if (!r.bt_scanned and n <= max_backticks) r.bt_pos[n] = at;
            if (n == len) return at;
            i = end;
        }
        r.bt_scanned = true;
        return null;
    }

    const Flanking = struct { can_open: bool = false, can_close: bool = false };

    fn flanking(s: []const u8, start: usize, end: usize, c: u8) Flanking {
        const before = decodeBefore(s, start);
        const after = decodeAt(s, end);
        const before_ws = isUnicodeWhitespace(before);
        const after_ws = isUnicodeWhitespace(after);
        const before_punct = isUnicodePunct(before);
        const after_punct = isUnicodePunct(after);
        const left = !after_ws and (!after_punct or before_ws or before_punct);
        const right = !before_ws and (!before_punct or after_ws or after_punct);
        if (c == '_') return .{
            .can_open = left and (!right or before_punct),
            .can_close = right and (!left or after_punct),
        };
        return .{ .can_open = left, .can_close = right };
    }

    fn removeDelim(r: *Renderer, index: u32) void {
        const d = r.delims.items[index];
        if (d.prev != none) r.delims.items[d.prev].next = d.next;
        if (d.next != none) r.delims.items[d.next].prev = d.prev else r.delim_top = d.prev;
    }

    /// The spec's "process emphasis" over the delimiters above `bottom`.
    /// Matches are recorded as tag lists on the delimiter items.
    fn processEmphasis(r: *Renderer, bottom: u32) !void {
        if (r.delim_top == bottom) return;
        const delims = r.delims.items;
        const items = r.items.items;
        var openers_bottom: [14]u32 = @splat(bottom);

        var closer = r.delim_top;
        while (delims[closer].prev != bottom) closer = delims[closer].prev;

        while (closer != none) {
            const cl = &delims[closer];
            if (!cl.can_close) {
                closer = cl.next;
                continue;
            }
            const bucket: usize = switch (cl.ch) {
                '_' => @as(usize, if (cl.can_open) 3 else 0) + cl.orig % 3,
                '*' => @as(usize, if (cl.can_open) 9 else 6) + cl.orig % 3,
                else => @as(usize, if (cl.can_open) 13 else 12),
            };
            var opener = cl.prev;
            var found = false;
            while (opener != none and opener != bottom and opener != openers_bottom[bucket]) {
                const op = &delims[opener];
                if (op.ch == cl.ch and op.can_open) {
                    const odd = (cl.can_open or op.can_close) and cl.orig % 3 != 0 and (op.orig + cl.orig) % 3 == 0;
                    if (!odd) {
                        found = true;
                        break;
                    }
                }
                opener = op.prev;
            }
            if (!found) {
                // No opener for this kind of closer below here, ever.
                openers_bottom[bucket] = cl.prev;
                const next = cl.next;
                if (!cl.can_open) r.removeDelim(closer);
                closer = next;
                continue;
            }

            const op = &delims[opener];
            const use: u32 = if (cl.count >= 2 and op.count >= 2) 2 else 1;
            const kind: TagKind = if (cl.ch == '~') .del else if (use == 2) .strong else .em;
            op.count -= use;
            cl.count -= use;
            items[op.item].n = op.count;
            items[cl.item].n = cl.count;
            // Opening tags are emitted outermost first (prepend); closing tags innermost first (append).
            const open_tag: u32 = @intCast(r.tags.items.len);
            try r.tags.append(r.a, .{ .kind = kind, .next = items[op.item].x });
            items[op.item].x = open_tag;
            const close_tag: u32 = @intCast(r.tags.items.len);
            try r.tags.append(r.a, .{ .kind = kind, .next = none });
            if (cl.close_tail == none) items[cl.item].y = close_tag else r.tags.items[cl.close_tail].next = close_tag;
            cl.close_tail = close_tag;

            // Delimiters between the pair can no longer match anything.
            op.next = closer;
            cl.prev = opener;
            if (op.count == 0) r.removeDelim(opener);
            if (cl.count == 0) {
                const next = cl.next;
                r.removeDelim(closer);
                closer = next;
            }
        }

        // Everything above `bottom` is spent.
        r.delim_top = bottom;
        if (bottom == none) {
            r.delims.items.len = 0;
        } else {
            r.delims.items[bottom].next = none;
            r.delims.items.len = bottom + 1;
        }
    }

    fn lookupRef(r: *Renderer, label: []const u8) !?LinkDef {
        if (r.refs.count() == 0 or label.len > 999) return null;
        const key = try normalizeLabel(&r.label_buf, r.a, label);
        if (key.len == 0) return null;
        return r.refs.get(key);
    }

    /// Handle `]` at `s[i]`; returns the index to continue from.
    fn closeBracket(r: *Renderer, s: []const u8, i: usize) !usize {
        const a = r.a;
        const start = i + 1;
        const literal = Item{ .kind = .text, .text = s[i..start] };
        if (r.brackets.items.len == 0) {
            try r.push(literal);
            return start;
        }
        const index = r.brackets.items.len - 1;
        const opener = r.brackets.items[index];
        if (!opener.image and index < r.link_floor) {
            r.popBracket();
            try r.push(literal);
            return start;
        }

        var matched = false;
        var url: []const u8 = "";
        var title: []const u8 = "";
        var pos = start;

        // Inline link: `(destination "title")`.
        if (start < s.len and s[start] == '(') inline_link: {
            var q = skipSpnl(s, start + 1);
            const dest = scanLinkDest(s, q) orelse break :inline_link;
            q = dest.next;
            const before_title = q;
            q = skipSpnl(s, q);
            var title_span: ?Span = null;
            if (q > before_title) {
                if (scanLinkTitle(s, q)) |t| {
                    title_span = t;
                    q = skipSpnl(s, t.next);
                }
            }
            if (q >= s.len or s[q] != ')') break :inline_link;
            url = try unescape(a, s[dest.start..dest.end], false);
            if (title_span) |t| title = try unescape(a, s[t.start..t.end], false);
            pos = q + 1;
            matched = true;
        }

        // Reference link: `[label]`, `[]`, or the bracket text itself.
        if (!matched) {
            const n = if (start < s.len and s[start] == '[') scanLinkLabel(s, start) else 0;
            var label: ?[]const u8 = null;
            if (n > 2) {
                label = s[start + 1 .. start + n - 1];
            } else if (!opener.bracket_after) {
                label = s[opener.pos..i];
            }
            if (label) |lb| {
                if (try r.lookupRef(lb)) |def| {
                    url = def.url;
                    title = def.title;
                    pos = start + n;
                    matched = true;
                }
            }
        }

        if (!matched) {
            r.popBracket();
            try r.push(literal);
            return start;
        }

        var info = LinkInfo{ .url = url, .title = title };
        if (r.opts.resolve_link) |resolve| {
            if (try resolve(r.opts.link_ctx, a, url, opener.image)) |res| {
                info.url = res.url;
                info.width = res.width;
                info.height = res.height;
            }
        }
        const link_index: u32 = @intCast(r.links.items.len);
        try r.links.append(a, info);
        try r.processEmphasis(opener.delim_bottom);
        const close_index: u32 = @intCast(r.items.items.len);
        r.items.items[opener.item] = .{ .kind = if (opener.image) .image_open else .link_open, .n = link_index, .x = close_index };
        try r.push(.{ .kind = if (opener.image) .image_close else .link_close });
        r.popBracket();
        if (!opener.image) {
            // No links inside links: earlier `[` openers are dead, and bare URLs in the text stay text.
            r.link_floor = r.brackets.items.len;
            if (r.has_bare_url) {
                for (r.items.items[opener.item + 1 .. close_index]) |*it| {
                    if (it.kind == .bare_url) it.kind = .text;
                }
            }
        }
        return pos;
    }

    fn popBracket(r: *Renderer) void {
        r.brackets.items.len -= 1;
        if (r.link_floor > r.brackets.items.len) r.link_floor = r.brackets.items.len;
    }

    /// `[^id]` at `s[i]` when a matching definition exists.
    fn footnoteRef(r: *Renderer, s: []const u8, i: usize) !?usize {
        if (r.footnotes.count() == 0) return null;
        var j = i + 2;
        while (j < s.len and j - i < 256) : (j += 1) {
            switch (s[j]) {
                ']' => break,
                ' ', '\t', '\n', '[' => return null,
                else => {},
            }
        } else return null;
        if (j == i + 2) return null;
        const def = r.footnotes.getPtr(s[i + 2 .. j]) orelse return null;
        if (def.order == 0) {
            try r.used_footnotes.append(r.a, s[i + 2 .. j]);
            def.order = @intCast(r.used_footnotes.items.len);
        }
        try r.push(.{ .kind = .footnote_ref, .n = def.order });
        return j + 1;
    }

    /// Raw inline HTML at `s[i] == '<'`; returns the index after it.
    fn scanHtmlTag(r: *Renderer, s: []const u8, i: usize) ?usize {
        if (i + 1 >= s.len) return null;
        switch (s[i + 1]) {
            '!' => {
                const rest = s[i + 2 ..];
                if (std.mem.startsWith(u8, rest, "--")) {
                    if (std.mem.startsWith(u8, rest[2..], ">")) return i + 5;
                    if (std.mem.startsWith(u8, rest[2..], "->")) return i + 6;
                    return r.findTerminator(s, i + 4, "-->", &r.no_comment);
                }
                if (std.mem.startsWith(u8, rest, "[CDATA[")) return r.findTerminator(s, i + 9, "]]>", &r.no_cdata);
                if (rest.len > 0 and std.ascii.isAlphabetic(rest[0])) return r.findTerminator(s, i + 3, ">", &r.no_decl);
                return null;
            },
            '?' => return r.findTerminator(s, i + 2, "?>", &r.no_pi),
            else => return scanOpenCloseTag(s, i),
        }
    }

    fn findTerminator(_: *Renderer, s: []const u8, from: usize, needle: []const u8, exhausted: *bool) ?usize {
        if (exhausted.*) return null;
        if (std.mem.indexOfPos(u8, s, from, needle)) |at| return at + needle.len;
        exhausted.* = true;
        return null;
    }

    // ── inline output ──

    /// Write the scanned items as HTML to `out` and their visible text to `r.plain`.
    fn renderItems(r: *Renderer, out: *std.ArrayList(u8)) !void {
        const a = r.a;
        const items = r.items.items;
        const plain = &r.plain;
        var i: usize = 0;
        while (i < items.len) : (i += 1) {
            const it = items[i];
            switch (it.kind) {
                .text => {
                    try r.esc(out, it.text);
                    try plain.appendSlice(a, it.text);
                },
                .softbreak => {
                    try out.append(a, '\n');
                    try plain.append(a, ' ');
                },
                .hardbreak => {
                    try out.appendSlice(a, if (r.strict) "<br />\n" else "<br>\n");
                    try plain.append(a, ' ');
                },
                .code => {
                    try out.appendSlice(a, "<code>");
                    try appendEscaped(out, a, it.text, !r.strict, true);
                    try out.appendSlice(a, "</code>");
                    try plain.appendSlice(a, it.text);
                },
                .html => try out.appendSlice(a, it.text),
                .delim => {
                    var t = it.y;
                    while (t != none) : (t = r.tags.items[t].next) {
                        try out.appendSlice(a, switch (r.tags.items[t].kind) {
                            .em => "</em>",
                            .strong => "</strong>",
                            .del => "</del>",
                        });
                    }
                    if (it.n > 0) {
                        try out.appendSlice(a, it.text[0..it.n]);
                        try plain.appendSlice(a, it.text[0..it.n]);
                    }
                    t = it.x;
                    while (t != none) : (t = r.tags.items[t].next) {
                        try out.appendSlice(a, switch (r.tags.items[t].kind) {
                            .em => "<em>",
                            .strong => "<strong>",
                            .del => "<del>",
                        });
                    }
                },
                .link_open => {
                    const link = r.links.items[it.n];
                    try out.appendSlice(a, "<a href=\"");
                    try appendUrl(out, a, link.url);
                    try out.append(a, '"');
                    if (link.title.len > 0) {
                        try out.appendSlice(a, " title=\"");
                        try r.esc(out, link.title);
                        try out.append(a, '"');
                    }
                    try out.append(a, '>');
                },
                .link_close => try out.appendSlice(a, "</a>"),
                .image_open => {
                    const link = r.links.items[it.n];
                    try out.appendSlice(a, "<img src=\"");
                    try appendUrl(out, a, link.url);
                    try out.appendSlice(a, "\" alt=\"");
                    try r.renderAltText(out, i + 1, it.x);
                    try out.append(a, '"');
                    if (link.title.len > 0) {
                        try out.appendSlice(a, " title=\"");
                        try r.esc(out, link.title);
                        try out.append(a, '"');
                    }
                    if (link.width != 0 and link.height != 0) {
                        // `width` plus an aspect ratio reserves the right space while the image
                        // loads and stays undistorted when CSS narrows it (`max-width: 100%`),
                        // whether or not the stylesheet also says `height: auto`. A `height`
                        // attribute would pin the height in that case.
                        try out.print(a, " width=\"{d}\" style=\"aspect-ratio:{d}/{d}\"", .{ link.width, link.width, link.height });
                    }
                    try out.appendSlice(a, if (r.strict) " />" else " loading=\"lazy\" decoding=\"async\">");
                    i = it.x; // skip the description up to image_close
                },
                .image_close => {},
                .autolink, .email, .bare_url => {
                    try out.appendSlice(a, if (it.kind == .email) "<a href=\"mailto:" else "<a href=\"");
                    try appendUrl(out, a, it.text);
                    try out.appendSlice(a, "\">");
                    try r.esc(out, it.text);
                    try out.appendSlice(a, "</a>");
                    try plain.appendSlice(a, it.text);
                },
                .placeholder => {
                    const fragment = r.placeholderHtml(it.n);
                    try out.appendSlice(a, fragment);
                    try html.appendStripped(plain, a, fragment, true);
                },
                .footnote_ref => {
                    try out.print(a, "<sup id=\"fnref-{d}\"><a href=\"#fn-{d}\" class=\"footnote-ref\">{d}</a></sup>", .{ it.n, it.n, it.n });
                },
            }
        }
    }

    /// Image description: the text content of `items[from..to]`, no markup.
    fn renderAltText(r: *Renderer, out: *std.ArrayList(u8), from: usize, to: usize) !void {
        const a = r.a;
        for (r.items.items[from..to]) |it| {
            switch (it.kind) {
                .text, .code, .html, .autolink, .email, .bare_url => {
                    try appendEscaped(out, a, it.text, !r.strict, true);
                    if (it.kind != .html) try r.plain.appendSlice(a, it.text);
                },
                .softbreak, .hardbreak => {
                    try out.append(a, ' ');
                    try r.plain.append(a, ' ');
                },
                .delim => if (it.n > 0) {
                    try out.appendSlice(a, it.text[0..it.n]);
                    try r.plain.appendSlice(a, it.text[0..it.n]);
                },
                else => {},
            }
        }
    }
};

const Autolink = struct { end: usize, email: bool };

/// `<scheme:...>` or `<user@host>` at `s[i] == '<'`.
fn scanAutolink(s: []const u8, i: usize) ?Autolink {
    var j = i + 1;
    if (j >= s.len) return null;
    if (std.ascii.isAlphabetic(s[j])) uri: {
        j += 1;
        while (j < s.len and j - i <= 32 and (std.ascii.isAlphanumeric(s[j]) or s[j] == '+' or s[j] == '.' or s[j] == '-')) j += 1;
        if (j - i < 3 or j >= s.len or s[j] != ':') break :uri;
        j += 1;
        while (j < s.len) : (j += 1) {
            const c = s[j];
            if (c == '>') return .{ .end = j + 1, .email = false };
            if (c <= 0x20 or c == '<') break;
        }
    }
    j = i + 1;
    while (j < s.len and email_local[s[j]]) j += 1;
    if (j == i + 1 or j >= s.len or s[j] != '@') return null;
    j += 1;
    while (true) {
        const label_start = j;
        if (j >= s.len or !std.ascii.isAlphanumeric(s[j])) return null;
        while (j < s.len and (std.ascii.isAlphanumeric(s[j]) or s[j] == '-')) j += 1;
        if (s[j - 1] == '-' or j - label_start > 63) return null;
        if (j < s.len and s[j] == '.') {
            j += 1;
            continue;
        }
        break;
    }
    return if (j < s.len and s[j] == '>') .{ .end = j + 1, .email = true } else null;
}

/// HTML-escape `text`. `apos` also escapes `'` (Cairn's house style);
/// `nl_to_space` turns line endings into spaces (code spans, alt text).
fn appendEscaped(out: *std.ArrayList(u8), a: std.mem.Allocator, text: []const u8, apos: bool, nl_to_space: bool) !void {
    var start: usize = 0;
    for (text, 0..) |c, i| {
        if (!escape_class[c]) continue;
        const replacement: []const u8 = switch (c) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            '"' => "&quot;",
            '\'' => if (apos) "&#39;" else continue,
            else => if (nl_to_space) " " else continue,
        };
        if (i > start) try out.appendSlice(a, text[start..i]);
        try out.appendSlice(a, replacement);
        start = i + 1;
    }
    if (start < text.len) try out.appendSlice(a, text[start..]);
}

/// Percent-encode a destination for an `href`/`src` attribute; existing
/// `%XX` escapes are kept and `&` becomes `&amp;`.
fn appendUrl(out: *std.ArrayList(u8), a: std.mem.Allocator, url: []const u8) !void {
    const hex = "0123456789ABCDEF";
    var start: usize = 0;
    for (url, 0..) |c, i| {
        if (c == '%') {
            if (i + 2 < url.len and std.ascii.isHex(url[i + 1]) and std.ascii.isHex(url[i + 2])) continue;
        } else if (url_safe[c]) {
            continue;
        }
        if (i > start) try out.appendSlice(a, url[start..i]);
        if (c == '&') {
            try out.appendSlice(a, "&amp;");
        } else {
            try out.appendSlice(a, &.{ '%', hex[c >> 4], hex[c & 0x0F] });
        }
        start = i + 1;
    }
    if (start < url.len) try out.appendSlice(a, url[start..]);
}


fn collapseSpaces(allocator: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(allocator, text.len);
    var in_ws = true;
    for (text) |ch| {
        if (std.ascii.isWhitespace(ch)) {
            if (!in_ws) {
                out.appendAssumeCapacity(' ');
                in_ws = true;
            }
        } else {
            in_ws = false;
            out.appendAssumeCapacity(ch);
        }
    }
    while (out.items.len > 0 and out.items[out.items.len - 1] == ' ') out.items.len -= 1;
    return out.items;
}

fn countWords(plain: []const u8) usize {
    var count: usize = 0;
    var in_word = false;
    for (plain) |ch| {
        if (ch == ' ') {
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
        try html.appendEscaped(&out, allocator, plain);
    } else {
        var cut = max_len;
        while (cut > 0 and (plain[cut] & 0xC0) == 0x80) : (cut -= 1) {}
        var word_cut = cut;
        while (word_cut > max_len / 2 and plain[word_cut] != ' ') : (word_cut -= 1) {}
        if (word_cut > max_len / 2 and plain[word_cut] == ' ') cut = word_cut;
        try html.appendEscaped(&out, allocator, std.mem.trimEnd(u8, plain[0..cut], " \t"));
        try out.appendSlice(allocator, "...");
    }
    try out.appendSlice(allocator, "</p>");
    return out.toOwnedSlice(allocator);
}
