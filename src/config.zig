const std = @import("std");
const sorting = @import("sorting.zig");
const fsutil = @import("fsutil.zig");
const toml = @import("toml.zig");
const value_mod = @import("value.zig");
const Value = value_mod.Value;
const Diagnostics = @import("diagnostics.zig").Diagnostics;

pub const MenuItem = struct {
    name: []const u8,
    url: []const u8,
    weight: i64 = 0,
    identifier: ?[]const u8 = null,
    parent: ?[]const u8 = null,
};

pub const Language = struct {
    code: []const u8,
    name: []const u8,
    weight: i64 = 0,
    /// Subdirectory under content/ for this language ("" if using filename suffixes).
    content_dir: []const u8 = "",
    table: Value = .null_val,
};

pub const Config = struct {
    title: []const u8 = "My Cairn Site",
    base_url: []const u8 = "",
    /// Path component of `base_url` without trailing slash ("/docs", or "" at root).
    base_path: []const u8 = "",
    language: []const u8 = "en",
    description: []const u8 = "",
    author: []const u8 = "",
    theme: ?[]const u8 = null,
    output_dir: []const u8 = "public",
    paginate: usize = 10,
    summary_length: usize = 200,
    raw_html: bool = true,
    enable_rss: bool = true,
    enable_sitemap: bool = true,
    enable_robots: bool = true,
    enable_search: bool = true,
    /// Size budget for `search-index.json` in KB (0 = unlimited).
    search_max_kb: usize = 2048,
    /// Max width for resized PNG/JPEG copies (0 = disabled).
    image_max_width: usize = 0,
    image_quality: usize = 82,
    image_webp: bool = false,
    image_dimensions: bool = true,
    taxonomies: std.StringArrayHashMapUnmanaged([]const u8) = .empty,
    menus: std.StringArrayHashMapUnmanaged([]MenuItem) = .empty,
    params: value_mod.Map = .empty,
    /// Configured languages, default first (empty for single-language sites).
    languages: []const Language = &.{},
    config_hash: u64 = 0,

    pub fn defaults(allocator: std.mem.Allocator) !Config {
        var cfg = Config{};
        try cfg.taxonomies.put(allocator, try allocator.dupe(u8, "tags"), try allocator.dupe(u8, "tag"));
        try cfg.taxonomies.put(allocator, try allocator.dupe(u8, "categories"), try allocator.dupe(u8, "category"));
        return cfg;
    }

    pub fn setBaseUrl(self: *Config, url: []const u8) void {
        self.base_url = std.mem.trimEnd(u8, std.mem.trim(u8, url, " \t"), "/");
        self.base_path = basePathOf(self.base_url);
    }

    pub fn origin(self: *const Config) []const u8 {
        return self.base_url[0 .. self.base_url.len - self.base_path.len];
    }

    pub fn absUrl(self: *const Config, allocator: std.mem.Allocator, rel_url: []const u8) ![]u8 {
        return std.fmt.allocPrint(allocator, "{s}{s}", .{ self.origin(), rel_url });
    }

    /// Copy this config with per-language overrides applied.
    pub fn forLanguage(self: *const Config, allocator: std.mem.Allocator, lang: Language) !Config {
        var cfg = self.*;
        cfg.language = lang.code;
        const table = lang.table;
        if (table != .map) return cfg;
        if (table.get("title")) |v| if (v.asString()) |str| {
            cfg.title = str;
        };
        if (table.get("description")) |v| if (v.asString()) |str| {
            cfg.description = str;
        };
        if (table.get("author")) |v| if (v.asString()) |str| {
            cfg.author = str;
        };
        if (table.get("params")) |pv| {
            if (pv.asMap()) |overrides| {
                cfg.params = try mergeMaps(allocator, self.params, overrides);
            }
        }
        if (table.get("menus") orelse table.get("menu")) |mv| {
            if (mv == .map) {
                cfg.menus = try self.menus.clone(allocator);
                try parseMenus(allocator, mv.map, &cfg.menus);
            }
        }
        return cfg;
    }

    pub fn load(allocator: std.mem.Allocator, io: std.Io, site_root: []const u8, diagnostics: ?*Diagnostics) !Config {
        var cfg = try defaults(allocator);
        var dir = try fsutil.openDirPath(io, site_root, .{});
        defer dir.close(io);
        const contents = fsutil.readFileAlloc(dir, io, "cairn.toml", allocator, 4 * 1024 * 1024) catch |err| switch (err) {
            error.FileNotFound => return cfg,
            else => |e| return e,
        };
        defer allocator.free(contents);
        cfg.config_hash = std.hash.Wyhash.hash(0, contents);
        try parseInto(allocator, contents, &cfg, diagnostics);
        return cfg;
    }

    pub fn parseFromString(allocator: std.mem.Allocator, contents: []const u8, diagnostics: ?*Diagnostics) !Config {
        var cfg = try defaults(allocator);
        cfg.config_hash = std.hash.Wyhash.hash(0, contents);
        try parseInto(allocator, contents, &cfg, diagnostics);
        return cfg;
    }

    pub fn toValue(self: *const Config, allocator: std.mem.Allocator) !Value {
        var map = Value.emptyMap();
        try map.map.put(allocator, "title", .{ .string = self.title });
        try map.map.put(allocator, "base_url", .{ .string = self.base_url });
        try map.map.put(allocator, "base_path", .{ .string = self.base_path });
        try map.map.put(allocator, "enable_sitemap", .{ .bool_val = self.enable_sitemap });
        try map.map.put(allocator, "language", .{ .string = self.language });
        try map.map.put(allocator, "description", .{ .string = self.description });
        try map.map.put(allocator, "author", .{ .string = self.author });
        try map.map.put(allocator, "paginate", .{ .int_val = std.math.cast(i64, self.paginate) orelse std.math.maxInt(i64) });
        try map.map.put(allocator, "enable_rss", .{ .bool_val = self.enable_rss });
        try map.map.put(allocator, "enable_search", .{ .bool_val = self.enable_search });
        try map.map.put(allocator, "params", .{ .map = self.params });

        var menus_val = Value.emptyMap();
        var mit = self.menus.iterator();
        while (mit.next()) |entry| {
            var list = Value.emptyList();
            for (entry.value_ptr.*) |item| {
                var im = Value.emptyMap();
                try im.map.put(allocator, "name", .{ .string = item.name });
                try im.map.put(allocator, "url", .{ .string = item.url });
                try im.map.put(allocator, "weight", .{ .int_val = item.weight });
                if (item.identifier) |id| try im.map.put(allocator, "identifier", .{ .string = id });
                if (item.parent) |p| try im.map.put(allocator, "parent", .{ .string = p });
                try list.list.append(allocator, im);
            }
            try menus_val.put(allocator, entry.key_ptr.*, list);
        }
        try map.map.put(allocator, "menus", menus_val);
        return map;
    }

    pub fn sampleFile(site_title: []const u8, allocator: std.mem.Allocator) ![]u8 {
        var escaped: std.ArrayList(u8) = .empty;
        defer escaped.deinit(allocator);
        for (site_title) |ch| {
            if (ch == '"' or ch == '\\') try escaped.append(allocator, '\\');
            if (ch >= 0x20 and ch != 0x7f) try escaped.append(allocator, ch);
        }
        return std.fmt.allocPrint(allocator,
            \\title = "{s}"
            \\base_url = "https://example.com"
            \\language = "en"
            \\description = "A fast static site built with Cairn."
            \\author = "Site Author"
            \\paginate = 10
            \\enable_rss = true
            \\enable_sitemap = true
            \\enable_robots = true
            \\enable_search = true
            \\
            \\[taxonomies]
            \\tags = "tag"
            \\categories = "category"
            \\
            \\[params]
            \\tagline = "Built with Cairn"
            \\
            \\[[menus.main]]
            \\name = "Home"
            \\url = "/"
            \\weight = 1
            \\
            \\[[menus.main]]
            \\name = "Blog"
            \\url = "/blog/"
            \\weight = 2
            \\
            \\[[menus.main]]
            \\name = "Tags"
            \\url = "/tags/"
            \\weight = 3
            \\
        , .{escaped.items});
    }
};

fn mergeMaps(allocator: std.mem.Allocator, base: value_mod.Map, overrides: value_mod.Map) !value_mod.Map {
    var merged: value_mod.Map = .empty;
    try merged.ensureTotalCapacity(allocator, base.count() + overrides.count());
    var base_it = base.iterator();
    while (base_it.next()) |entry| merged.putAssumeCapacity(entry.key_ptr.*, entry.value_ptr.*);
    var over_it = overrides.iterator();
    while (over_it.next()) |entry| {
        if (entry.value_ptr.* == .map) {
            if (merged.get(entry.key_ptr.*)) |existing| {
                if (existing == .map) {
                    const nested = try mergeMaps(allocator, existing.map, entry.value_ptr.map);
                    merged.putAssumeCapacity(entry.key_ptr.*, .{ .map = nested });
                    continue;
                }
            }
        }
        merged.putAssumeCapacity(entry.key_ptr.*, entry.value_ptr.*);
    }
    return merged;
}

fn basePathOf(base_url: []const u8) []const u8 {
    const after_scheme = if (std.mem.indexOf(u8, base_url, "://")) |idx| idx + 3 else 0;
    const slash = std.mem.indexOfScalarPos(u8, base_url, after_scheme, '/') orelse return "";
    return std.mem.trimEnd(u8, base_url[slash..], "/");
}

const known_keys = [_][]const u8{
    "author",         "base_url",         "baseURL",      "default_language",
    "description",    "enable_robots",    "enable_rss",   "enable_search",
    "enable_sitemap", "image_dimensions", "image_format", "image_max_width",
    "image_quality",  "language",         "languageCode", "languages",
    "menu",           "menus",            "output_dir",   "paginate",
    "params",         "publishDir",       "raw_html",     "search_max_kb",
    "site_title",     "summary_length",   "taxonomies",   "theme",
    "title",
};

const Field = enum { string, int, boolean, table };

fn getTyped(root: Value, key: []const u8, comptime want: Field, diagnostics: ?*Diagnostics) !?Value {
    const v = root.get(key) orelse return null;
    const ok = switch (want) {
        .string => v == .string,
        .int => v == .int_val,
        .boolean => v == .bool_val,
        .table => v == .map,
    };
    if (ok) return v;
    if (diagnostics) |diag| {
        try diag.warnFmt("config-type", "cairn.toml", null, "'{s}' should be {s}; the value was ignored", .{
            key,
            switch (want) {
                .string => "a string",
                .int => "an integer",
                .boolean => "true or false",
                .table => "a table",
            },
        });
    }
    return null;
}

fn getTypedAny(root: Value, comptime keys: []const []const u8, comptime want: Field, diagnostics: ?*Diagnostics) !?Value {
    inline for (keys) |key| {
        if (try getTyped(root, key, want, diagnostics)) |v| return v;
    }
    return null;
}

fn parseIntRange(root: Value, key: []const u8, min_val: i64, max_val: i64, target: *usize, diagnostics: ?*Diagnostics) !void {
    const v = (try getTyped(root, key, .int, diagnostics)) orelse return;
    if (v.int_val >= min_val and v.int_val <= max_val) {
        if (std.math.cast(usize, v.int_val)) |n| {
            target.* = n;
            return;
        }
    }
    if (diagnostics) |diag| {
        try diag.warnFmt("config-value", "cairn.toml", null, "'{s}' value {d} is out of range; the default was kept", .{ key, v.int_val });
    }
}

fn parseInto(allocator: std.mem.Allocator, contents: []const u8, cfg: *Config, diagnostics: ?*Diagnostics) !void {
    var err_info: value_mod.ParseErrorInfo = .{};
    const root = toml.parse(allocator, contents, &err_info) catch |err| {
        if (diagnostics) |diag| {
            try diag.errAt("config-parse", "cairn.toml", err_info.line, err_info.column, err_info.message);
        }
        return err;
    };

    if (diagnostics) |diag| {
        var kit = root.map.iterator();
        outer: while (kit.next()) |entry| {
            for (known_keys) |known| if (std.mem.eql(u8, known, entry.key_ptr.*)) continue :outer;
            try diag.warnFmt("config-unknown-key", "cairn.toml", null, "Unknown setting '{s}' (custom values belong under [params])", .{entry.key_ptr.*});
        }
    }

    if (try getTypedAny(root, &.{ "title", "site_title" }, .string, diagnostics)) |v| cfg.title = v.string;
    if (try getTypedAny(root, &.{ "base_url", "baseURL" }, .string, diagnostics)) |v| cfg.setBaseUrl(v.string);
    if (try getTypedAny(root, &.{ "language", "languageCode" }, .string, diagnostics)) |v| {
        if (v.string.len > 0) cfg.language = v.string;
    }
    if (try getTyped(root, "description", .string, diagnostics)) |v| cfg.description = v.string;
    if (try getTyped(root, "author", .string, diagnostics)) |v| cfg.author = v.string;
    if (try getTyped(root, "theme", .string, diagnostics)) |v| cfg.theme = if (v.string.len == 0) null else v.string;
    if (try getTypedAny(root, &.{ "output_dir", "publishDir" }, .string, diagnostics)) |v| {
        if (v.string.len > 0) cfg.output_dir = v.string;
    }
    try parseIntRange(root, "paginate", 0, std.math.maxInt(i64), &cfg.paginate, diagnostics);
    try parseIntRange(root, "summary_length", 1, std.math.maxInt(i64), &cfg.summary_length, diagnostics);
    if (try getTyped(root, "raw_html", .boolean, diagnostics)) |v| cfg.raw_html = v.bool_val;
    if (try getTyped(root, "enable_rss", .boolean, diagnostics)) |v| cfg.enable_rss = v.bool_val;
    if (try getTyped(root, "enable_sitemap", .boolean, diagnostics)) |v| cfg.enable_sitemap = v.bool_val;
    if (try getTyped(root, "enable_robots", .boolean, diagnostics)) |v| cfg.enable_robots = v.bool_val;
    if (try getTyped(root, "enable_search", .boolean, diagnostics)) |v| cfg.enable_search = v.bool_val;
    try parseIntRange(root, "image_max_width", 0, std.math.maxInt(u32), &cfg.image_max_width, diagnostics);
    if (try getTyped(root, "image_format", .string, diagnostics)) |v| {
        if (std.ascii.eqlIgnoreCase(v.string, "webp")) {
            cfg.image_webp = true;
        } else if (!std.ascii.eqlIgnoreCase(v.string, "original")) {
            if (diagnostics) |diag| try diag.warnFmt("config-type", "cairn.toml", null, "image_format must be \"original\" or \"webp\"; ignoring '{s}'", .{v.string});
        }
    }
    try parseIntRange(root, "image_quality", 1, 100, &cfg.image_quality, diagnostics);
    if (try getTyped(root, "image_dimensions", .boolean, diagnostics)) |v| cfg.image_dimensions = v.bool_val;
    try parseIntRange(root, "search_max_kb", 0, std.math.maxInt(i64) / 1024, &cfg.search_max_kb, diagnostics);

    if (try getTyped(root, "taxonomies", .table, diagnostics)) |tv| {
        cfg.taxonomies.clearRetainingCapacity();
        var it = tv.map.iterator();
        while (it.next()) |entry| {
            const singular = entry.value_ptr.asString() orelse entry.key_ptr.*;
            try cfg.taxonomies.put(allocator, entry.key_ptr.*, singular);
        }
    }

    if (try getTyped(root, "params", .table, diagnostics)) |pv| cfg.params = pv.map;

    if (try getTypedAny(root, &.{ "menus", "menu" }, .table, diagnostics)) |mv| {
        try parseMenus(allocator, mv.map, &cfg.menus);
    }

    if (try getTyped(root, "languages", .table, diagnostics)) |lv| {
        try parseLanguages(allocator, root, lv.map, cfg, diagnostics);
    }
}

fn parseLanguages(allocator: std.mem.Allocator, root: Value, lmap: value_mod.Map, cfg: *Config, diagnostics: ?*Diagnostics) !void {
    var langs: std.ArrayList(Language) = .empty;
    var it = lmap.iterator();
    while (it.next()) |entry| {
        const table = entry.value_ptr.*;
        if (table != .map) continue;
        const name = if (table.get("name")) |nv| nv.asString() orelse entry.key_ptr.* else entry.key_ptr.*;
        const weight = if (table.get("weight")) |wv| wv.asInt() orelse 0 else 0;
        var content_dir: []const u8 = "";
        if (table.get("content_dir") orelse table.get("contentDir")) |cv| {
            if (cv.asString()) |raw| {
                const normalized = try @import("paths.zig").toUrlPath(allocator, raw);
                var dir = std.mem.trim(u8, normalized, "/ ");
                if (std.mem.startsWith(u8, dir, "content/")) dir = std.mem.trimStart(u8, dir["content/".len..], "/");
                if (std.mem.eql(u8, dir, "content") or (dir.len > 0 and !fsutil.isSafeRelativePath(dir))) {
                    if (diagnostics) |diag| try diag.warnFmt("config-language", "cairn.toml", null, "languages.{s}.content_dir must be a directory inside content/; ignoring '{s}'", .{ entry.key_ptr.*, raw });
                } else {
                    content_dir = dir;
                }
            }
        }
        try langs.append(allocator, .{ .code = entry.key_ptr.*, .name = name, .weight = weight, .content_dir = content_dir, .table = table });
    }
    if (langs.items.len == 0) return;

    // Default language: `default_language`, else `language` if present, else lowest weight.
    const wanted: ?[]const u8 = if (try getTyped(root, "default_language", .string, diagnostics)) |dv| dv.string else cfg.language;
    const Order = struct {
        default: ?[]const u8,
        fn isDefault(ctx: @This(), lang: Language) bool {
            return ctx.default != null and std.mem.eql(u8, ctx.default.?, lang.code);
        }
        fn lessThan(ctx: @This(), x: Language, y: Language) bool {
            if (ctx.isDefault(x) != ctx.isDefault(y)) return ctx.isDefault(x);
            if (x.weight != y.weight) return x.weight < y.weight;
            return std.mem.order(u8, x.code, y.code) == .lt;
        }
    };
    sorting.sort(Language, langs.items, Order{ .default = wanted }, Order.lessThan);
    cfg.languages = try langs.toOwnedSlice(allocator);
    cfg.language = cfg.languages[0].code;
}

fn parseMenus(allocator: std.mem.Allocator, mmap: value_mod.Map, menus: *std.StringArrayHashMapUnmanaged([]MenuItem)) !void {
    var it = mmap.iterator();
    while (it.next()) |entry| {
        const list = entry.value_ptr.asList() orelse continue;
        var items: std.ArrayList(MenuItem) = .empty;
        for (list) |elem| {
            if (elem != .map) continue;
            try items.append(allocator, .{
                .name = if (elem.get("name")) |nv| nv.asString() orelse "" else "",
                .url = if (elem.get("url")) |uv| uv.asString() orelse "/" else "/",
                .weight = if (elem.get("weight")) |wv| wv.asInt() orelse 0 else 0,
                .identifier = if (elem.get("identifier")) |iv| iv.asString() else null,
                .parent = if (elem.get("parent")) |pv| pv.asString() else null,
            });
        }
        // Stable: items with the same weight and name keep the order they were written in.
        std.sort.insertion(MenuItem, items.items, {}, struct {
            fn lessThan(_: void, x: MenuItem, y: MenuItem) bool {
                if (x.weight != y.weight) return x.weight < y.weight;
                return std.mem.order(u8, x.name, y.name) == .lt;
            }
        }.lessThan);
        try menus.put(allocator, entry.key_ptr.*, try items.toOwnedSlice(allocator));
    }
}

test "load full cairn.toml with taxonomies, menus, and params" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cfg = try Config.parseFromString(a,
        \\title = "Cairn Press"
        \\base_url = "https://cairn.dev/"
        \\language = "en-US"
        \\paginate = 5
        \\theme = "minimal"
        \\
        \\[taxonomies]
        \\tags = "tag"
        \\series = "series"
        \\
        \\[params]
        \\github = "https://github.com/cairn"
        \\show_toc = true
        \\
        \\[[menus.main]]
        \\name = "Docs"
        \\url = "/docs/"
        \\weight = 20
        \\
        \\[[menus.main]]
        \\name = "Home"
        \\url = "/"
        \\weight = 10
        \\
    , null);

    try std.testing.expectEqualStrings("Cairn Press", cfg.title);
    try std.testing.expectEqualStrings("https://cairn.dev", cfg.base_url);
    try std.testing.expectEqual(@as(usize, 5), cfg.paginate);
    try std.testing.expectEqualStrings("minimal", cfg.theme.?);
    try std.testing.expectEqualStrings("series", cfg.taxonomies.get("series").?);
    try std.testing.expectEqual(true, cfg.params.get("show_toc").?.asBool().?);

    const main_menu = cfg.menus.get("main").?;
    try std.testing.expectEqual(@as(usize, 2), main_menu.len);
    try std.testing.expectEqualStrings("Home", main_menu[0].name);
    try std.testing.expectEqualStrings("Docs", main_menu[1].name);
}

test "config derives base path and warns about typos and wrong types" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var diag = Diagnostics.init(a);
    const cfg = try Config.parseFromString(a,
        \\base_url = "https://user.github.io/project/"
        \\paginate = "ten"
        \\tittle = "Typo"
        \\
    , &diag);
    try std.testing.expectEqualStrings("https://user.github.io/project", cfg.base_url);
    try std.testing.expectEqualStrings("/project", cfg.base_path);
    try std.testing.expectEqualStrings("https://user.github.io", cfg.origin());
    try std.testing.expectEqual(@as(usize, 10), cfg.paginate); // default kept
    try std.testing.expectEqual(@as(usize, 2), diag.warningCount());

    var root_cfg = try Config.defaults(a);
    root_cfg.setBaseUrl("https://example.com/");
    try std.testing.expectEqualStrings("", root_cfg.base_path);
    try std.testing.expectEqualStrings("https://example.com/blog/", try root_cfg.absUrl(a, "/blog/"));
}

test "languages: default first, per-language overrides" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var diag = Diagnostics.init(a);
    const cfg = try Config.parseFromString(a,
        \\title = "Site"
        \\default_language = "en"
        \\[params]
        \\tagline = "Hello"
        \\color = "blue"
        \\[languages.fr]
        \\name = "Français"
        \\title = "Le site"
        \\[languages.fr.params]
        \\tagline = "Bonjour"
        \\[[languages.fr.menus.main]]
        \\name = "Accueil"
        \\url = "/"
        \\[languages.en]
        \\name = "English"
        \\
    , &diag);
    try std.testing.expectEqual(@as(usize, 0), diag.items.items.len);
    try std.testing.expectEqual(@as(usize, 2), cfg.languages.len);
    try std.testing.expectEqualStrings("en", cfg.languages[0].code);
    try std.testing.expectEqualStrings("en", cfg.language);

    const fr = try cfg.forLanguage(a, cfg.languages[1]);
    try std.testing.expectEqualStrings("fr", fr.language);
    try std.testing.expectEqualStrings("Le site", fr.title);
    try std.testing.expectEqualStrings("Bonjour", fr.params.get("tagline").?.asString().?);
    try std.testing.expectEqualStrings("blue", fr.params.get("color").?.asString().?);
    try std.testing.expectEqualStrings("Accueil", fr.menus.get("main").?[0].name);
    try std.testing.expectEqualStrings("Site", (try cfg.forLanguage(a, cfg.languages[0])).title);
}
