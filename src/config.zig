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

/// One entry of `[languages.<code>]`. Sites without that table are single-language.
pub const Language = struct {
    code: []const u8,
    /// Display name for language switchers ("Français").
    name: []const u8,
    weight: i64 = 0,
    /// Directory inside content/ that holds this language's files ("fr" for
    /// content/fr/). Empty when translations are told apart by file name (post.fr.md).
    content_dir: []const u8 = "",
    /// Raw table, kept for per-language overrides (title, description, params, menus).
    table: Value = .null_val,
};

pub const Config = struct {
    title: []const u8 = "My Cairn Site",
    /// Site URL without trailing slash ("https://example.com/docs").
    base_url: []const u8 = "",
    /// Path component of `base_url` without trailing slash ("/docs"; "" at the domain root).
    /// Every generated URL is prefixed with it so sites work when deployed to a sub-path.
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
    /// Size budget for `search-index.json` in kilobytes (0 = unlimited). Small
    /// sites get full-text search; on large sites each page's body is trimmed
    /// evenly so the index stays quick to download.
    search_max_kb: usize = 2048,
    /// Markdown images wider than this are published as a resized copy
    /// (PNG and JPEG). 0 leaves every image as it is.
    image_max_width: usize = 0,
    /// JPEG quality (1-100) for resized images.
    image_quality: usize = 82,
    /// "webp" publishes JPEG photos referenced from Markdown as WebP.
    image_webp: bool = false,
    /// Add intrinsic `width`/`height` to Markdown images so pages do not shift while loading.
    image_dimensions: bool = true,
    /// Maps plural taxonomy name (e.g. "tags") -> singular name (e.g. "tag")
    taxonomies: std.StringArrayHashMapUnmanaged([]const u8) = .empty,
    /// Maps menu name (e.g. "main") -> ordered menu items
    menus: std.StringArrayHashMapUnmanaged([]MenuItem) = .empty,
    /// Arbitrary site parameters from `[params]`
    params: value_mod.Map = .empty,
    /// Configured languages, default language first. Empty for single-language sites.
    languages: []const Language = &.{},
    /// Raw TOML text hash for incremental build invalidation
    config_hash: u64 = 0,

    pub fn defaults(allocator: std.mem.Allocator) !Config {
        var cfg = Config{};
        try cfg.taxonomies.put(allocator, try allocator.dupe(u8, "tags"), try allocator.dupe(u8, "tag"));
        try cfg.taxonomies.put(allocator, try allocator.dupe(u8, "categories"), try allocator.dupe(u8, "category"));
        return cfg;
    }

    /// Set `base_url` (and the derived `base_path`) from a config value or CLI override.
    pub fn setBaseUrl(self: *Config, url: []const u8) void {
        self.base_url = std.mem.trimEnd(u8, std.mem.trim(u8, url, " \t"), "/");
        self.base_path = basePathOf(self.base_url);
    }

    /// Scheme and host of `base_url` ("https://example.com"), or "" when unset.
    pub fn origin(self: *const Config) []const u8 {
        return self.base_url[0 .. self.base_url.len - self.base_path.len];
    }

    /// Absolute URL for a site-relative URL that already includes `base_path`.
    pub fn absUrl(self: *const Config, allocator: std.mem.Allocator, rel_url: []const u8) ![]u8 {
        return std.fmt.allocPrint(allocator, "{s}{s}", .{ self.origin(), rel_url });
    }

    /// The configuration as seen by one language: `language` is its code and any
    /// `title`, `description`, `author`, `params` or `menus` set under
    /// `[languages.<code>]` override the site-wide values.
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
                var merged: value_mod.Map = .empty;
                try merged.ensureTotalCapacity(allocator, self.params.count() + overrides.count());
                var base_it = self.params.iterator();
                while (base_it.next()) |entry| merged.putAssumeCapacity(entry.key_ptr.*, entry.value_ptr.*);
                var over_it = overrides.iterator();
                while (over_it.next()) |entry| merged.putAssumeCapacity(entry.key_ptr.*, entry.value_ptr.*);
                cfg.params = merged;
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
        try map.put(allocator, "title", .{ .string = self.title });
        try map.put(allocator, "base_url", .{ .string = self.base_url });
        try map.put(allocator, "base_path", .{ .string = self.base_path });
        try map.put(allocator, "enable_sitemap", .{ .bool_val = self.enable_sitemap });
        try map.put(allocator, "language", .{ .string = self.language });
        try map.put(allocator, "description", .{ .string = self.description });
        try map.put(allocator, "author", .{ .string = self.author });
        try map.put(allocator, "paginate", .{ .int_val = @intCast(self.paginate) });
        try map.put(allocator, "enable_rss", .{ .bool_val = self.enable_rss });
        try map.put(allocator, "enable_search", .{ .bool_val = self.enable_search });
        try map.put(allocator, "params", .{ .map = self.params });

        var menus_val = Value.emptyMap();
        var mit = self.menus.iterator();
        while (mit.next()) |entry| {
            var list = Value.emptyList();
            for (entry.value_ptr.*) |item| {
                var im = Value.emptyMap();
                try im.put(allocator, "name", .{ .string = item.name });
                try im.put(allocator, "url", .{ .string = item.url });
                try im.put(allocator, "weight", .{ .int_val = item.weight });
                if (item.identifier) |id| try im.put(allocator, "identifier", .{ .string = id });
                if (item.parent) |p| try im.put(allocator, "parent", .{ .string = p });
                try list.list.append(allocator, im);
            }
            try menus_val.put(allocator, entry.key_ptr.*, list);
        }
        try map.put(allocator, "menus", menus_val);
        return map;
    }

    pub fn sampleFile(site_title: []const u8, allocator: std.mem.Allocator) ![]u8 {
        var escaped: std.ArrayList(u8) = .empty;
        for (site_title) |ch| {
            if (ch == '"' or ch == '\\') try escaped.append(allocator, '\\');
            if (ch >= 0x20) try escaped.append(allocator, ch);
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

fn basePathOf(base_url: []const u8) []const u8 {
    const after_scheme = if (std.mem.indexOf(u8, base_url, "://")) |idx| idx + 3 else 0;
    const slash = std.mem.indexOfScalarPos(u8, base_url, after_scheme, '/') orelse return "";
    return std.mem.trimEnd(u8, base_url[slash..], "/");
}

const known_keys = [_][]const u8{
    "image_max_width", "image_quality", "image_dimensions", "image_format",
    "title",           "site_title",    "base_url",         "baseURL",
    "language",        "languageCode",  "description",      "author",
    "theme",           "output_dir",    "publishDir",       "paginate",
    "summary_length",  "raw_html",      "enable_rss",       "enable_sitemap",
    "enable_robots",   "enable_search", "taxonomies",       "params",
    "menus",           "menu",          "languages",        "default_language",
    "search_max_kb",
};

const Field = enum { string, int, boolean, table };

/// Read `key` and warn (rather than silently ignore) when it has the wrong type.
fn typed(root: Value, key: []const u8, comptime want: Field, diagnostics: ?*Diagnostics) !?Value {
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

fn typedAny(root: Value, comptime keys: []const []const u8, comptime want: Field, diagnostics: ?*Diagnostics) !?Value {
    inline for (keys) |key| {
        if (try typed(root, key, want, diagnostics)) |v| return v;
    }
    return null;
}

fn parseInto(allocator: std.mem.Allocator, contents: []const u8, cfg: *Config, diagnostics: ?*Diagnostics) !void {
    var err_info: value_mod.ParseErrorInfo = .{};
    const root = toml.parse(allocator, contents, &err_info) catch |err| {
        if (diagnostics) |diag| {
            try diag.errAt("config-parse", "cairn.toml", err_info.line, err_info.column, err_info.message);
        }
        return err;
    };

    // Typos in key names are the most common config mistake; point them out.
    if (diagnostics) |diag| {
        var kit = root.map.iterator();
        outer: while (kit.next()) |entry| {
            for (known_keys) |known| if (std.mem.eql(u8, known, entry.key_ptr.*)) continue :outer;
            try diag.warnFmt("config-unknown-key", "cairn.toml", null, "Unknown setting '{s}' (custom values belong under [params])", .{entry.key_ptr.*});
        }
    }

    if (try typedAny(root, &.{ "title", "site_title" }, .string, diagnostics)) |v| cfg.title = v.string;
    if (try typedAny(root, &.{ "base_url", "baseURL" }, .string, diagnostics)) |v| cfg.setBaseUrl(v.string);
    if (try typedAny(root, &.{ "language", "languageCode" }, .string, diagnostics)) |v| {
        if (v.string.len > 0) cfg.language = v.string;
    }
    if (try typed(root, "description", .string, diagnostics)) |v| cfg.description = v.string;
    if (try typed(root, "author", .string, diagnostics)) |v| cfg.author = v.string;
    if (try typed(root, "theme", .string, diagnostics)) |v| cfg.theme = if (v.string.len == 0) null else v.string;
    if (try typedAny(root, &.{ "output_dir", "publishDir" }, .string, diagnostics)) |v| {
        if (v.string.len > 0) cfg.output_dir = v.string;
    }
    if (try typed(root, "paginate", .int, diagnostics)) |v| {
        if (v.int_val >= 0) cfg.paginate = @intCast(v.int_val);
    }
    if (try typed(root, "summary_length", .int, diagnostics)) |v| {
        if (v.int_val > 0) cfg.summary_length = @intCast(v.int_val);
    }
    if (try typed(root, "raw_html", .boolean, diagnostics)) |v| cfg.raw_html = v.bool_val;
    if (try typed(root, "enable_rss", .boolean, diagnostics)) |v| cfg.enable_rss = v.bool_val;
    if (try typed(root, "enable_sitemap", .boolean, diagnostics)) |v| cfg.enable_sitemap = v.bool_val;
    if (try typed(root, "enable_robots", .boolean, diagnostics)) |v| cfg.enable_robots = v.bool_val;
    if (try typed(root, "enable_search", .boolean, diagnostics)) |v| cfg.enable_search = v.bool_val;
    if (try typed(root, "image_max_width", .int, diagnostics)) |v| {
        if (v.int_val >= 0) cfg.image_max_width = @intCast(v.int_val);
    }
    if (try typed(root, "image_format", .string, diagnostics)) |v| {
        if (std.ascii.eqlIgnoreCase(v.string, "webp")) {
            cfg.image_webp = true;
        } else if (!std.ascii.eqlIgnoreCase(v.string, "original")) {
            if (diagnostics) |diag| try diag.warnFmt("config-type", "cairn.toml", null, "image_format must be \"original\" or \"webp\"; ignoring '{s}'", .{v.string});
        }
    }
    if (try typed(root, "image_quality", .int, diagnostics)) |v| {
        if (v.int_val >= 1 and v.int_val <= 100) cfg.image_quality = @intCast(v.int_val);
    }
    if (try typed(root, "image_dimensions", .boolean, diagnostics)) |v| cfg.image_dimensions = v.bool_val;
    if (try typed(root, "search_max_kb", .int, diagnostics)) |v| {
        if (v.int_val >= 0) cfg.search_max_kb = @intCast(v.int_val);
    }

    if (try typed(root, "taxonomies", .table, diagnostics)) |tv| {
        if (tv.asMap()) |tmap| {
            cfg.taxonomies.clearRetainingCapacity();
            var it = tmap.iterator();
            while (it.next()) |entry| {
                const singular = entry.value_ptr.asString() orelse entry.key_ptr.*;
                try cfg.taxonomies.put(allocator, entry.key_ptr.*, singular);
            }
        }
    }

    if (try typed(root, "params", .table, diagnostics)) |pv| {
        if (pv.asMap()) |pmap| {
            cfg.params = pmap;
        }
    }

    if (try typedAny(root, &.{ "menus", "menu" }, .table, diagnostics)) |mv| {
        try parseMenus(allocator, mv.map, &cfg.menus);
    }

    if (try typed(root, "languages", .table, diagnostics)) |lv| {
        var langs: std.ArrayList(Language) = .empty;
        var it = lv.map.iterator();
        while (it.next()) |entry| {
            const table = entry.value_ptr.*;
            if (table != .map) continue;
            const name = if (table.get("name")) |nv| nv.asString() orelse entry.key_ptr.* else entry.key_ptr.*;
            const weight = if (table.get("weight")) |wv| wv.asInt() orelse 0 else 0;
            var content_dir: []const u8 = "";
            if (table.get("content_dir") orelse table.get("contentDir")) |cv| {
                if (cv.asString()) |raw| {
                    // Accept both "content/fr" (Hugo's form) and "fr".
                    var dir = std.mem.trim(u8, raw, "/ ");
                    if (std.mem.startsWith(u8, dir, "content/")) dir = dir["content/".len..];
                    if (std.mem.eql(u8, dir, "content") or std.mem.indexOf(u8, dir, "..") != null) {
                        if (diagnostics) |diag| try diag.warnFmt("config-language", "cairn.toml", null, "languages.{s}.content_dir must be a directory inside content/; ignoring '{s}'", .{ entry.key_ptr.*, raw });
                    } else {
                        content_dir = dir;
                    }
                }
            }
            try langs.append(allocator, .{ .code = entry.key_ptr.*, .name = name, .weight = weight, .content_dir = content_dir, .table = table });
        }
        if (langs.items.len > 0) {
            // The default language is `default_language`, else `language` if it is
            // one of the configured codes, else the first by weight.
            const wanted: ?[]const u8 = if (try typed(root, "default_language", .string, diagnostics)) |dv| dv.string else cfg.language;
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
    }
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
