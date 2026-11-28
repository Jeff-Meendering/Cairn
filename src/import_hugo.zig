const std = @import("std");
const sorting = @import("sorting.zig");
const fsutil = @import("fsutil.zig");
const paths = @import("paths.zig");
const scaffold = @import("scaffold.zig");
const value_mod = @import("value.zig");
const toml = @import("toml.zig");
const yaml = @import("yaml.zig");
const json_value = @import("json_value.zig");

const Value = value_mod.Value;

pub const Report = struct {
    config_file: []const u8,
    pages: usize = 0,
    other_files: usize = 0,
    rewritten_refs: usize = 0,
    rewritten_highlights: usize = 0,
    notes: []const []const u8 = &.{},
};

const config_candidates = [_][]const u8{
    "hugo.toml",                 "hugo.yaml",                   "hugo.yml",                  "hugo.json",
    "config.toml",               "config.yaml",                 "config.yml",                "config.json",
    "config/_default/hugo.toml", "config/_default/config.toml", "config/_default/hugo.yaml", "config/_default/config.yaml",
    "config/_default/hugo.yml",  "config/_default/config.yml",  "config/_default/hugo.json", "config/_default/config.json",
};

const builtin_shortcodes = [_][]const u8{ "figure", "callout", "youtube" };

pub fn importSite(allocator: std.mem.Allocator, io: std.Io, source: []const u8, dest: []const u8) !Report {
    var src_dir = fsutil.openDirPath(io, source, .{ .iterate = true }) catch return error.SourceNotFound;
    defer src_dir.close(io);

    if (try fsutil.outputWouldClobberSource(allocator, io, source, dest)) return error.PathAlreadyExists;

    var config_name: ?[]const u8 = null;
    for (config_candidates) |name| {
        if (fsutil.pathExists(src_dir, io, name)) {
            config_name = name;
            break;
        }
    }
    const config_file = config_name orelse return error.NotAHugoSite;
    const raw_config = try fsutil.readFileAlloc(src_dir, io, config_file, allocator, 16 * 1024 * 1024);
    const hugo: Value = blk: {
        var info: value_mod.ParseErrorInfo = .{};
        const ext = std.fs.path.extension(config_file);
        if (std.mem.eql(u8, ext, ".toml")) break :blk toml.parse(allocator, raw_config, &info) catch return error.InvalidHugoConfig;
        if (std.mem.eql(u8, ext, ".json")) break :blk json_value.parse(allocator, raw_config) catch return error.InvalidHugoConfig;
        break :blk yaml.parse(allocator, raw_config, &info) catch return error.InvalidHugoConfig;
    };
    if (hugo != .map) return error.InvalidHugoConfig;

    try std.Io.Dir.cwd().createDirPath(io, dest);
    var dest_dir = try fsutil.openDirPath(io, dest, .{ .iterate = true });
    defer dest_dir.close(io);
    if (fsutil.pathExists(dest_dir, io, "cairn.toml") or fsutil.pathExists(dest_dir, io, "content")) {
        return error.PathAlreadyExists;
    }

    var report = Report{ .config_file = config_file };
    var notes: std.ArrayList([]const u8) = .empty;

    try fsutil.writeFileCreatingParents(dest_dir, io, "cairn.toml", try convertConfig(allocator, hugo, &notes));
    try fsutil.writeFileCreatingParents(dest_dir, io, ".gitignore", scaffold.default_gitignore);

    var used_shortcodes = std.StringArrayHashMapUnmanaged(usize).empty;
    if (src_dir.openDir(io, "content", .{ .iterate = true })) |content_val| {
        var content_dir = content_val;
        defer content_dir.close(io);
        const files = try listFiles(allocator, io, content_dir);
        for (files) |rel| {
            const dest_rel = try std.fs.path.join(allocator, &.{ "content", rel });
            if (!std.ascii.endsWithIgnoreCase(rel, ".md")) {
                fsutil.copyFileCreatingParents(content_dir, rel, dest_dir, dest_rel, io) catch |err| switch (err) {
                    error.IsDir => continue,
                    else => return err,
                };
                report.other_files += 1;
                continue;
            }
            const text = fsutil.readFileAlloc(content_dir, io, rel, allocator, 64 * 1024 * 1024) catch |err| switch (err) {
                error.IsDir => continue,
                else => return err,
            };
            var rewriter = Rewriter{ .allocator = allocator, .file = rel, .all_files = files, .used = &used_shortcodes };
            const converted = try rewriter.run(text);
            report.rewritten_refs += rewriter.refs;
            report.rewritten_highlights += rewriter.highlights;
            for (rewriter.unresolved.items) |target| {
                try notes.append(allocator, try std.fmt.allocPrint(allocator, "content/{s}: could not resolve ref \"{s}\"; fix the link by hand", .{ rel, target }));
            }
            try fsutil.writeFileCreatingParents(dest_dir, io, dest_rel, converted);
            report.pages += 1;
        }
    } else |_| {
        try notes.append(allocator, "No content/ directory was found (a custom contentDir is not imported).");
    }

    for ([_][]const u8{ "static", "data", "i18n" }) |name| {
        var dir = src_dir.openDir(io, name, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        for (try listFiles(allocator, io, dir)) |rel| {
            fsutil.copyFileCreatingParents(dir, rel, dest_dir, try std.fs.path.join(allocator, &.{ name, rel }), io) catch |err| switch (err) {
                error.IsDir => continue,
                else => return err,
            };
            report.other_files += 1;
        }
    }

    var custom_shortcodes: std.ArrayList(u8) = .empty;
    var sit = used_shortcodes.iterator();
    while (sit.next()) |entry| {
        const known = for (builtin_shortcodes) |b| {
            if (std.mem.eql(u8, b, entry.key_ptr.*)) break true;
        } else false;
        if (known) continue;
        if (custom_shortcodes.items.len > 0) try custom_shortcodes.appendSlice(allocator, ", ");
        try custom_shortcodes.print(allocator, "{s} ({d}×)", .{ entry.key_ptr.*, entry.value_ptr.* });
    }
    if (custom_shortcodes.items.len > 0) {
        try notes.append(allocator, try std.fmt.allocPrint(allocator, "Shortcodes without a Cairn template: {s}. Add layouts/shortcodes/<name>.html for each (until then they render as a comment and a build warning).", .{custom_shortcodes.items}));
    }
    const layout_count = countFiles(allocator, io, src_dir, "layouts");
    const theme = if (hugo.get("theme")) |t| t.asString() else null;
    if (layout_count > 0 or theme != null) {
        try notes.append(allocator, try std.fmt.allocPrint(allocator, "Hugo templates are Go templates and were not converted ({d} file(s) in layouts/{s}{s}). The site builds with Cairn's built-in theme; port the look by overriding files in layouts/.", .{
            layout_count,
            if (theme != null) ", theme: " else "",
            theme orelse "",
        }));
    }
    if (countFiles(allocator, io, src_dir, "assets") > 0) {
        try notes.append(allocator, "assets/ (Hugo Pipes) was not copied. Move plain CSS/JS/images into static/ and reference them with fingerprint('path').");
    }
    if (hugo.get("languages")) |langs| {
        if (langs == .map and langs.map.count() > 1) {
            try notes.append(allocator, "Languages were imported. Translations are matched by file name (post.fr.md) or by a per-language content_dir; check the [languages] tables in cairn.toml.");
        }
    }

    report.notes = try notes.toOwnedSlice(allocator);
    return report;
}

fn listFiles(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) ![]const []const u8 {
    var files: std.ArrayList([]const u8) = .empty;
    var walker = try dir.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory) continue;
        const rel = try paths.toUrlPath(allocator, entry.path);
        if (paths.hasAnyHiddenSegment(rel)) continue;
        try files.append(allocator, rel);
    }
    sorting.sort([]const u8, files.items, {}, sorting.lessThanString);
    return files.toOwnedSlice(allocator);
}

fn countFiles(allocator: std.mem.Allocator, io: std.Io, parent: std.Io.Dir, name: []const u8) usize {
    var dir = parent.openDir(io, name, .{ .iterate = true }) catch return 0;
    defer dir.close(io);
    const files = listFiles(allocator, io, dir) catch return 0;
    return files.len;
}

fn getAny(map: Value, comptime keys: []const []const u8) ?Value {
    inline for (keys) |key| {
        if (map.get(key)) |v| return v;
    }
    return null;
}

fn convertConfig(allocator: std.mem.Allocator, hugo: Value, notes: *std.ArrayList([]const u8)) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    const params: Value = if (hugo.get("params")) |p| (if (p == .map) p else Value.emptyMap()) else Value.emptyMap();

    try out.appendSlice(allocator, "# Converted from Hugo by `cairn import hugo`.\n");
    if (getAny(hugo, &.{"title"})) |v| try writeKeyValue(&out, allocator, "title", v);
    if (getAny(hugo, &.{ "baseURL", "baseurl", "baseUrl" })) |v| try writeKeyValue(&out, allocator, "base_url", v);
    if (getAny(hugo, &.{ "languageCode", "defaultContentLanguage" })) |v| try writeKeyValue(&out, allocator, "language", v);
    if (hugo.get("defaultContentLanguage")) |v| {
        if (hugo.get("languages")) |langs| {
            if (langs == .map and langs.map.count() > 1) try writeKeyValue(&out, allocator, "default_language", v);
        }
    }
    if (params.get("description")) |v| {
        if (v == .string) try writeKeyValue(&out, allocator, "description", v);
    }
    if (params.get("author")) |v| {
        if (v == .string) {
            try writeKeyValue(&out, allocator, "author", v);
        } else if (v.get("name")) |name| {
            if (name == .string) try writeKeyValue(&out, allocator, "author", name);
        }
    }
    const pager: ?Value = if (hugo.get("pagination")) |p| p.get("pagerSize") else null;
    if (pager orelse hugo.get("paginate")) |v| {
        if (v == .int_val) try writeKeyValue(&out, allocator, "paginate", v);
    }
    if (hugo.get("disableKinds")) |kinds| {
        var no_rss = false;
        var no_sitemap = false;
        if (kinds.asList()) |list| for (list) |kind| {
            const name = kind.asString() orelse continue;
            if (!no_rss and std.ascii.eqlIgnoreCase(name, "rss")) {
                try out.appendSlice(allocator, "enable_rss = false\n");
                no_rss = true;
            }
            if (!no_sitemap and std.ascii.eqlIgnoreCase(name, "sitemap")) {
                try out.appendSlice(allocator, "enable_sitemap = false\n");
                no_sitemap = true;
            }
        };
    }
    if (hugo.getPath("markup.goldmark.renderer.unsafe")) |unsafe| {
        if (unsafe.asBool() == false) {
            try notes.append(allocator, "Hugo was configured to drop raw HTML in Markdown; Cairn keeps it. Set raw_html = false in cairn.toml to show it as text instead.");
        }
    }

    // Hugo maps singular = "plural"; Cairn maps plural = "singular".
    try out.appendSlice(allocator, "\n[taxonomies]\n");
    if (hugo.get("taxonomies")) |tax| {
        if (tax == .map) {
            var it = tax.map.iterator();
            while (it.next()) |entry| {
                const plural = entry.value_ptr.asString() orelse continue;
                try writeKey(&out, allocator, plural);
                try out.appendSlice(allocator, " = ");
                try writeString(&out, allocator, entry.key_ptr.*);
                try out.append(allocator, '\n');
            }
        }
    } else {
        try out.appendSlice(allocator, "tags = \"tag\"\ncategories = \"category\"\n");
    }

    if (params.map.count() > 0) {
        try out.append(allocator, '\n');
        try writeTable(&out, allocator, "params", params);
    }

    if (getAny(hugo, &.{ "menus", "menu" })) |menus| {
        if (menus == .map) try writeMenus(&out, allocator, "menus", menus);
    }

    if (hugo.get("languages")) |langs| {
        if (langs == .map and langs.map.count() > 1) {
            var it = langs.map.iterator();
            while (it.next()) |entry| {
                const lang = entry.value_ptr.*;
                if (lang != .map) continue;
                const lang_key = try formatKey(allocator, entry.key_ptr.*);
                try out.print(allocator, "\n[languages.{s}]\n", .{lang_key});
                if (getAny(lang, &.{ "languageName", "label" })) |v| try writeKeyValue(&out, allocator, "name", v);
                if (lang.get("title")) |v| try writeKeyValue(&out, allocator, "title", v);
                if (lang.get("weight")) |v| try writeKeyValue(&out, allocator, "weight", v);
                if (lang.get("contentDir")) |v| {
                    const dir = std.mem.trimEnd(u8, v.asString() orelse "", "/\\");
                    if (std.mem.eql(u8, dir, "content")) {
                        // Default content root needs no override.
                    } else if (std.mem.startsWith(u8, dir, "content/")) {
                        try writeKeyValue(&out, allocator, "content_dir", .{ .string = dir });
                    } else if (dir.len > 0) {
                        try notes.append(allocator, try std.fmt.allocPrint(allocator, "Language '{s}' keeps its content in {s}/, outside content/. Move it to content/{s}/ and set content_dir = \"content/{s}\" under [languages.{s}].", .{ entry.key_ptr.*, dir, entry.key_ptr.*, entry.key_ptr.*, lang_key }));
                    }
                }
                if (lang.get("params")) |p| {
                    if (p == .map and p.map.count() > 0) {
                        if (p.get("description")) |d| {
                            if (d == .string) try writeKeyValue(&out, allocator, "description", d);
                        }
                        try writeTable(&out, allocator, try std.fmt.allocPrint(allocator, "languages.{s}.params", .{lang_key}), p);
                    }
                }
                if (getAny(lang, &.{ "menus", "menu" })) |menus| {
                    if (menus == .map) try writeMenus(&out, allocator, try std.fmt.allocPrint(allocator, "languages.{s}.menus", .{lang_key}), menus);
                }
            }
        }
    }
    return out.toOwnedSlice(allocator);
}

fn writeMenus(out: *std.ArrayList(u8), allocator: std.mem.Allocator, prefix: []const u8, menus: Value) !void {
    var it = menus.map.iterator();
    while (it.next()) |entry| {
        const items = entry.value_ptr.asList() orelse continue;
        for (items) |item| {
            if (item != .map) continue;
            try out.print(allocator, "\n[[{s}.", .{prefix});
            try writeKey(out, allocator, entry.key_ptr.*);
            try out.appendSlice(allocator, "]]\n");
            if (getAny(item, &.{ "name", "title", "identifier" })) |v| try writeKeyValue(out, allocator, "name", v);
            if (getAny(item, &.{ "url", "pageRef" })) |v| try writeKeyValue(out, allocator, "url", v);
            if (item.get("weight")) |v| try writeKeyValue(out, allocator, "weight", v);
            if (item.get("identifier")) |v| try writeKeyValue(out, allocator, "identifier", v);
            if (item.get("parent")) |v| try writeKeyValue(out, allocator, "parent", v);
        }
    }
}

fn isBareKey(key: []const u8) bool {
    if (key.len == 0) return false;
    for (key) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return false;
    return true;
}

fn formatKey(allocator: std.mem.Allocator, key: []const u8) ![]const u8 {
    if (isBareKey(key)) return key;
    var buf: std.ArrayList(u8) = .empty;
    try writeString(&buf, allocator, key);
    return buf.toOwnedSlice(allocator);
}

fn writeKey(out: *std.ArrayList(u8), allocator: std.mem.Allocator, key: []const u8) !void {
    if (isBareKey(key)) return out.appendSlice(allocator, key);
    try writeString(out, allocator, key);
}

fn writeString(out: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    try json_value.appendJsonString(out, allocator, s);
}

fn writeKeyValue(out: *std.ArrayList(u8), allocator: std.mem.Allocator, key: []const u8, value: Value) !void {
    if (value == .null_val) return;
    try writeKey(out, allocator, key);
    try out.appendSlice(allocator, " = ");
    try writeInline(out, allocator, value);
    try out.append(allocator, '\n');
}

fn writeInline(out: *std.ArrayList(u8), allocator: std.mem.Allocator, value: Value) !void {
    switch (value) {
        .null_val => try out.appendSlice(allocator, "\"\""),
        .bool_val => |b| try out.appendSlice(allocator, if (b) "true" else "false"),
        .int_val => |i| try out.print(allocator, "{d}", .{i}),
        .float_val => |f| {
            if (std.math.isNan(f) or std.math.isInf(f)) {
                try out.appendSlice(allocator, if (std.math.isNan(f)) "nan" else if (f > 0) "inf" else "-inf");
            } else {
                const start = out.items.len;
                try out.print(allocator, "{d}", .{f});
                if (std.mem.indexOfAny(u8, out.items[start..], ".eE") == null) {
                    try out.appendSlice(allocator, ".0");
                }
            }
        },
        .string, .safe_string => |s| try writeString(out, allocator, s),
        .date => |d| try out.appendSlice(allocator, try d.toIso8601(allocator)),
        .list => |l| {
            try out.append(allocator, '[');
            for (l.items, 0..) |item, i| {
                if (i > 0) try out.appendSlice(allocator, ", ");
                try writeInline(out, allocator, item);
            }
            try out.append(allocator, ']');
        },
        .map => |m| {
            try out.appendSlice(allocator, "{ ");
            var it = m.iterator();
            var i: usize = 0;
            while (it.next()) |entry| {
                if (entry.value_ptr.* == .null_val) continue;
                if (i > 0) try out.appendSlice(allocator, ", ");
                try writeKey(out, allocator, entry.key_ptr.*);
                try out.appendSlice(allocator, " = ");
                try writeInline(out, allocator, entry.value_ptr.*);
                i += 1;
            }
            try out.appendSlice(allocator, " }");
        },
    }
}

fn writeTable(out: *std.ArrayList(u8), allocator: std.mem.Allocator, path: []const u8, table: Value) !void {
    try out.print(allocator, "[{s}]\n", .{path});
    var it = table.map.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* == .map) continue;
        try writeKeyValue(out, allocator, entry.key_ptr.*, entry.value_ptr.*);
    }
    it = table.map.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* != .map) continue;
        var child: std.ArrayList(u8) = .empty;
        try child.appendSlice(allocator, path);
        try child.append(allocator, '.');
        try writeKey(&child, allocator, entry.key_ptr.*);
        try out.append(allocator, '\n');
        try writeTable(out, allocator, child.items, entry.value_ptr.*);
    }
}

const Rewriter = struct {
    allocator: std.mem.Allocator,
    file: []const u8,
    all_files: []const []const u8,
    used: *std.StringArrayHashMapUnmanaged(usize),
    refs: usize = 0,
    highlights: usize = 0,
    unresolved: std.ArrayList([]const u8) = .empty,

    fn run(self: *Rewriter, text: []const u8) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.ensureTotalCapacity(self.allocator, text.len);
        var i: usize = 0;
        var at_line_start = true;
        var fence_char: u8 = 0;
        var fence_len: usize = 0;

        while (i < text.len) {
            if (at_line_start) {
                var p = i;
                var spaces: usize = 0;
                while (p < text.len and text[p] == ' ' and spaces < 3) : (p += 1) spaces += 1;
                if (p < text.len and (text[p] == '`' or text[p] == '~')) {
                    const ch = text[p];
                    var run_len: usize = 0;
                    while (p + run_len < text.len and text[p + run_len] == ch) : (run_len += 1) {}
                    if (run_len >= 3) {
                        const line_end = std.mem.indexOfScalarPos(u8, text, p + run_len, '\n') orelse text.len;
                        const rest = std.mem.trim(u8, text[p + run_len .. line_end], " \t\r");
                        if (fence_char == 0) {
                            if (ch == '~' or std.mem.indexOfScalar(u8, rest, '`') == null) {
                                fence_char = ch;
                                fence_len = run_len;
                            }
                        } else if (fence_char == ch and run_len >= fence_len and rest.len == 0) {
                            fence_char = 0;
                            fence_len = 0;
                        }
                        const next_i = if (line_end < text.len) line_end + 1 else text.len;
                        try out.appendSlice(self.allocator, text[i..next_i]);
                        i = next_i;
                        at_line_start = true;
                        continue;
                    }
                }
                at_line_start = false;
            }

            if (fence_char != 0) {
                const line_end = std.mem.indexOfScalarPos(u8, text, i, '\n') orelse text.len;
                const next_i = if (line_end < text.len) line_end + 1 else text.len;
                try out.appendSlice(self.allocator, text[i..next_i]);
                i = next_i;
                at_line_start = true;
                continue;
            }

            if (text[i] == '\n') {
                try out.append(self.allocator, '\n');
                i += 1;
                at_line_start = true;
                continue;
            }

            if (text[i] == '`') {
                const tick_start = i;
                var ticks: usize = 0;
                while (i < text.len and text[i] == '`') : (i += 1) ticks += 1;
                const span_end = findClosingBackticks(text, i, ticks) orelse i;
                try out.appendSlice(self.allocator, text[tick_start..span_end]);
                i = span_end;
                continue;
            }

            if (i + 2 < text.len and text[i] == '{' and text[i + 1] == '{' and (text[i + 2] == '<' or text[i + 2] == '%')) {
                const open = i;
                const close_delim: []const u8 = if (text[open + 2] == '%') "%}}" else ">}}";
                const close = std.mem.indexOfPos(u8, text, open + 3, close_delim) orelse {
                    try out.appendSlice(self.allocator, text[open .. open + 3]);
                    i = open + 3;
                    continue;
                };
                const inner = std.mem.trim(u8, text[open + 3 .. close], " \t\r\n");
                const after = close + close_delim.len;
                i = after;

                if (inner.len == 0 or inner[0] == '/') {
                    try out.appendSlice(self.allocator, text[open..after]);
                    continue;
                }
                var name_end: usize = 0;
                while (name_end < inner.len and !std.ascii.isWhitespace(inner[name_end])) : (name_end += 1) {}
                const name = inner[0..name_end];
                const args = std.mem.trim(u8, inner[name_end..], " \t\r\n/");

                if (std.mem.eql(u8, name, "ref") or std.mem.eql(u8, name, "relref")) {
                    const target = extractRefTarget(args);
                    if (try self.resolveRef(target)) |link| {
                        try out.appendSlice(self.allocator, link);
                        self.refs += 1;
                    } else {
                        try out.appendSlice(self.allocator, target);
                        try self.unresolved.append(self.allocator, target);
                    }
                    continue;
                }
                if (std.mem.eql(u8, name, "highlight")) {
                    const closing_open: []const u8 = if (text[open + 2] == '%') "{{%" else "{{<";
                    if (findClosing(text, after, closing_open, close_delim, "highlight")) |end| {
                        const lang = extractHighlightLang(args);
                        const body = std.mem.trim(u8, text[after..end.body_end], "\r\n");
                        const fence = @max(@as(usize, 3), maxBacktickRun(body) + 1);
                        try out.appendNTimes(self.allocator, '`', fence);
                        try out.appendSlice(self.allocator, lang);
                        try out.append(self.allocator, '\n');
                        try out.appendSlice(self.allocator, body);
                        try out.append(self.allocator, '\n');
                        try out.appendNTimes(self.allocator, '`', fence);
                        i = end.after;
                        self.highlights += 1;
                        continue;
                    }
                }

                const gop = try self.used.getOrPut(self.allocator, name);
                if (!gop.found_existing) {
                    gop.key_ptr.* = try self.allocator.dupe(u8, name);
                    gop.value_ptr.* = 0;
                }
                gop.value_ptr.* += 1;
                try out.appendSlice(self.allocator, text[open..after]);
                continue;
            }

            try out.append(self.allocator, text[i]);
            i += 1;
        }
        return out.toOwnedSlice(self.allocator);
    }

    fn resolveRef(self: *Rewriter, raw: []const u8) !?[]const u8 {
        const cut = std.mem.indexOfAny(u8, raw, "?#") orelse raw.len;
        const suffix_tail = raw[cut..];
        const path_part = raw[0..cut];
        if (path_part.len == 0) return if (suffix_tail.len > 0) suffix_tail else null;

        const wanted = if (std.mem.startsWith(u8, path_part, "./") or std.mem.startsWith(u8, path_part, "../")) blk: {
            const joined = try std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ paths.dirname(self.file), path_part });
            break :blk try paths.normalizeRelative(self.allocator, joined);
        } else std.mem.trim(u8, path_part, "/");
        if (wanted.len == 0) return if (suffix_tail.len > 0) suffix_tail else null;

        const suffixes = [_][]const u8{ "", ".md", "/index.md", "/_index.md" };
        const target: []const u8 = found: {
            // Prefer exact matches across all files before suffix matches.
            for (suffixes) |suffix| {
                const candidate = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ wanted, suffix });
                for (self.all_files) |file| {
                    if (std.ascii.endsWithIgnoreCase(file, ".md") and std.mem.eql(u8, file, candidate)) break :found file;
                }
            }
            for (suffixes) |suffix| {
                const candidate = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ wanted, suffix });
                for (self.all_files) |file| {
                    if (!std.ascii.endsWithIgnoreCase(file, ".md")) continue;
                    if (file.len > candidate.len and std.mem.endsWith(u8, file, candidate) and file[file.len - candidate.len - 1] == '/') {
                        break :found file;
                    }
                }
            }
            return null;
        };

        const from_dir = paths.dirname(self.file);
        var common: usize = 0;
        var from_it = std.mem.splitScalar(u8, from_dir, '/');
        var to_it = std.mem.splitScalar(u8, paths.dirname(target), '/');
        var ups: usize = 0;
        var diverged = false;
        while (from_it.next()) |seg| {
            if (seg.len == 0) continue;
            const other = if (diverged) null else to_it.next();
            if (!diverged and other != null and std.mem.eql(u8, other.?, seg)) {
                common += seg.len + 1;
            } else {
                diverged = true;
                ups += 1;
            }
        }
        var link: std.ArrayList(u8) = .empty;
        for (0..ups) |_| try link.appendSlice(self.allocator, "../");
        try link.appendSlice(self.allocator, target[@min(common, target.len)..]);
        try link.appendSlice(self.allocator, suffix_tail);
        return try link.toOwnedSlice(self.allocator);
    }
};

fn findClosingBackticks(text: []const u8, start: usize, count: usize) ?usize {
    var i = start;
    while (i < text.len) {
        if (text[i] == '`') {
            var n: usize = 0;
            while (i + n < text.len and text[i + n] == '`') : (n += 1) {}
            if (n == count) return i + n;
            i += n;
            continue;
        }
        i += 1;
    }
    return null;
}

fn maxBacktickRun(text: []const u8) usize {
    var max_run: usize = 0;
    var cur: usize = 0;
    for (text) |c| {
        if (c == '`') {
            cur += 1;
            if (cur > max_run) max_run = cur;
        } else cur = 0;
    }
    return max_run;
}

fn extractHighlightLang(args: []const u8) []const u8 {
    const s = std.mem.trim(u8, args, " \t");
    if (s.len >= 2 and (s[0] == '"' or s[0] == '\'' or s[0] == '`')) {
        if (std.mem.indexOfScalarPos(u8, s, 1, s[0])) |end| return s[1..end];
    }
    var end: usize = 0;
    while (end < s.len and !std.ascii.isWhitespace(s[end])) : (end += 1) {}
    return s[0..end];
}

fn extractRefTarget(args: []const u8) []const u8 {
    var i: usize = 0;
    var first_positional: ?[]const u8 = null;
    while (i < args.len) {
        while (i < args.len and std.ascii.isWhitespace(args[i])) : (i += 1) {}
        if (i >= args.len) break;
        const start = i;
        if (args[i] == '"' or args[i] == '\'' or args[i] == '`') {
            const q = args[i];
            const end = std.mem.indexOfScalarPos(u8, args, i + 1, q) orelse args.len;
            const val = args[i + 1 .. end];
            if (first_positional == null) first_positional = val;
            i = if (end < args.len) end + 1 else args.len;
            continue;
        }
        while (i < args.len and !std.ascii.isWhitespace(args[i]) and args[i] != '=') : (i += 1) {}
        if (i < args.len and args[i] == '=') {
            const key = args[start..i];
            i += 1;
            while (i < args.len and std.ascii.isWhitespace(args[i])) : (i += 1) {}
            var val: []const u8 = "";
            if (i < args.len and (args[i] == '"' or args[i] == '\'' or args[i] == '`')) {
                const q = args[i];
                const end = std.mem.indexOfScalarPos(u8, args, i + 1, q) orelse args.len;
                val = args[i + 1 .. end];
                i = if (end < args.len) end + 1 else args.len;
            } else {
                const vstart = i;
                while (i < args.len and !std.ascii.isWhitespace(args[i])) : (i += 1) {}
                val = args[vstart..i];
            }
            if (std.mem.eql(u8, key, "path")) return val;
            if (first_positional == null) first_positional = val;
        } else {
            if (first_positional == null) first_positional = args[start..i];
        }
    }
    return first_positional orelse "";
}

const Closing = struct { body_end: usize, after: usize };

fn findClosing(text: []const u8, start: usize, open_delim: []const u8, close_delim: []const u8, name: []const u8) ?Closing {
    var i = start;
    while (std.mem.indexOfPos(u8, text, i, open_delim)) |open| {
        const close = std.mem.indexOfPos(u8, text, open + 3, close_delim) orelse return null;
        const inner = std.mem.trim(u8, text[open + 3 .. close], " \t\r\n");
        if (inner.len > 1 and inner[0] == '/' and std.mem.eql(u8, std.mem.trim(u8, inner[1..], " \t"), name)) {
            return .{ .body_end = open, .after = close + close_delim.len };
        }
        i = close + close_delim.len;
    }
    return null;
}

test "import a Hugo site: config, refs, highlight, report" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{&tmp.sub_path});

    const hugo_files = [_][2][]const u8{
        .{
            "hugo/hugo.toml",
            \\baseURL = "https://example.org/"
            \\title = "My \"Hugo\" Site"
            \\languageCode = "en-us"
            \\theme = "ananke"
            \\[pagination]
            \\pagerSize = 7
            \\[taxonomies]
            \\tag = "tags"
            \\series = "series"
            \\[params]
            \\description = "A site"
            \\[params.social]
            \\github = "me"
            \\[[menus.main]]
            \\name = "Posts"
            \\pageRef = "/posts"
            \\weight = 10
            \\
        },
        .{ "hugo/content/posts/first.md", "---\ntitle: First\n---\nSee [second]({{< ref \"second.md#part\" >}}) and [about]({{< relref \"/about\" >}}).\n\n{{< highlight \"go\" \"linenos=table\" >}}\nfmt.Println(1)\n{{< /highlight >}}\n\n{{< tweet user=\"x\" id=\"1\" >}}\n" },
        .{ "hugo/content/posts/second.md", "---\ntitle: Second\n---\nBody.\n" },
        .{ "hugo/content/about/index.md", "---\ntitle: About\n---\n{{< figure src=\"me.png\" >}}\n" },
        .{ "hugo/content/about/me.png", "PNG" },
        .{ "hugo/static/robots.txt", "User-agent: *\n" },
        .{ "hugo/layouts/_default/single.html", "{{ .Content }}" },
    };
    for (hugo_files) |f| try fsutil.writeFileCreatingParents(tmp.dir, io, f[0], f[1]);

    const src = try std.fs.path.join(a, &.{ root, "hugo" });
    const dest = try std.fs.path.join(a, &.{ root, "cairn" });
    const report = try importSite(a, io, src, dest);
    try std.testing.expectEqual(@as(usize, 3), report.pages);
    try std.testing.expectEqual(@as(usize, 2), report.other_files);
    try std.testing.expectEqual(@as(usize, 2), report.rewritten_refs);
    try std.testing.expectEqual(@as(usize, 1), report.rewritten_highlights);
    try std.testing.expectEqual(@as(usize, 2), report.notes.len);

    var out = try fsutil.openDirPath(io, dest, .{});
    defer out.close(io);
    const first = try fsutil.readFileAlloc(out, io, "content/posts/first.md", a, 1 << 20);
    try std.testing.expect(std.mem.indexOf(u8, first, "[second](second.md#part)") != null);
    try std.testing.expect(std.mem.indexOf(u8, first, "[about](../about/index.md)") != null);
    try std.testing.expect(std.mem.indexOf(u8, first, "```go\nfmt.Println(1)\n```") != null);
    try std.testing.expect(std.mem.indexOf(u8, first, "{{< tweet user=\"x\" id=\"1\" >}}") != null);

    const Config = @import("config.zig").Config;
    const Diagnostics = @import("diagnostics.zig").Diagnostics;
    var diag = Diagnostics.init(a);
    const cfg = try Config.load(a, io, dest, &diag);
    try std.testing.expectEqual(@as(usize, 0), diag.items.items.len);
    try std.testing.expectEqualStrings("My \"Hugo\" Site", cfg.title);
    try std.testing.expectEqualStrings("https://example.org", cfg.base_url);
    try std.testing.expectEqual(@as(usize, 7), cfg.paginate);
    try std.testing.expectEqualStrings("tag", cfg.taxonomies.get("tags").?);
    try std.testing.expectEqualStrings("me", cfg.params.get("social").?.get("github").?.asString().?);
    try std.testing.expectEqualStrings("/posts", cfg.menus.get("main").?[0].url);

    try std.testing.expectError(error.PathAlreadyExists, importSite(a, io, src, dest));
    try std.testing.expectError(error.NotAHugoSite, importSite(a, io, dest, try std.fs.path.join(a, &.{ root, "x" })));
}
