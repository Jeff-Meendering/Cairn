const std = @import("std");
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

pub const Config = struct {
    title: []const u8 = "My Cairn Site",
    base_url: []const u8 = "",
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
    /// Maps plural taxonomy name (e.g. "tags") -> singular name (e.g. "tag")
    taxonomies: std.StringArrayHashMapUnmanaged([]const u8) = .empty,
    /// Maps menu name (e.g. "main") -> ordered menu items
    menus: std.StringArrayHashMapUnmanaged([]MenuItem) = .empty,
    /// Arbitrary site parameters from `[params]`
    params: value_mod.Map = .empty,
    /// Raw TOML text hash for incremental build invalidation
    config_hash: u64 = 0,

    pub fn defaults(allocator: std.mem.Allocator) !Config {
        var cfg = Config{};
        try cfg.taxonomies.put(allocator, try allocator.dupe(u8, "tags"), try allocator.dupe(u8, "tag"));
        try cfg.taxonomies.put(allocator, try allocator.dupe(u8, "categories"), try allocator.dupe(u8, "category"));
        return cfg;
    }

    pub fn load(allocator: std.mem.Allocator, io: std.Io, site_root: []const u8, diagnostics: ?*Diagnostics) !Config {
        var cfg = try defaults(allocator);
        var dir = fsutil.openDirPath(io, site_root, .{}) catch return cfg;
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
        , .{site_title});
    }
};

fn parseInto(allocator: std.mem.Allocator, contents: []const u8, cfg: *Config, diagnostics: ?*Diagnostics) !void {
    var err_info: value_mod.ParseErrorInfo = .{};
    const root = toml.parse(allocator, contents, &err_info) catch |err| {
        if (diagnostics) |diag| {
            try diag.errAt("config-parse", "cairn.toml", err_info.line, err_info.column, err_info.message);
        }
        return err;
    };

    if (root.get("title") orelse root.get("site_title")) |v| {
        if (v.asString()) |s| cfg.title = s;
    }
    if (root.get("base_url") orelse root.get("baseURL")) |v| {
        if (v.asString()) |s| cfg.base_url = std.mem.trimEnd(u8, s, "/");
    }
    if (root.get("language") orelse root.get("languageCode")) |v| {
        if (v.asString()) |s| if (s.len > 0) {
            cfg.language = s;
        };
    }
    if (root.get("description")) |v| {
        if (v.asString()) |s| cfg.description = s;
    }
    if (root.get("author")) |v| {
        if (v.asString()) |s| cfg.author = s;
    }
    if (root.get("theme")) |v| {
        if (v.asString()) |s| cfg.theme = if (s.len == 0) null else s;
    }
    if (root.get("output_dir") orelse root.get("publishDir")) |v| {
        if (v.asString()) |s| if (s.len > 0) {
            cfg.output_dir = s;
        };
    }
    if (root.get("paginate")) |v| {
        if (v.asInt()) |n| if (n >= 0) {
            cfg.paginate = @intCast(n);
        };
    }
    if (root.get("summary_length")) |v| {
        if (v.asInt()) |n| if (n > 0) {
            cfg.summary_length = @intCast(n);
        };
    }
    if (root.get("raw_html")) |v| {
        if (v.asBool()) |b| cfg.raw_html = b;
    }
    if (root.get("enable_rss")) |v| {
        if (v.asBool()) |b| cfg.enable_rss = b;
    }
    if (root.get("enable_sitemap")) |v| {
        if (v.asBool()) |b| cfg.enable_sitemap = b;
    }
    if (root.get("enable_robots")) |v| {
        if (v.asBool()) |b| cfg.enable_robots = b;
    }
    if (root.get("enable_search")) |v| {
        if (v.asBool()) |b| cfg.enable_search = b;
    }

    if (root.get("taxonomies")) |tv| {
        if (tv.asMap()) |tmap| {
            cfg.taxonomies.clearRetainingCapacity();
            var it = tmap.iterator();
            while (it.next()) |entry| {
                const singular = entry.value_ptr.asString() orelse entry.key_ptr.*;
                try cfg.taxonomies.put(allocator, entry.key_ptr.*, singular);
            }
        }
    }

    if (root.get("params")) |pv| {
        if (pv.asMap()) |pmap| {
            cfg.params = pmap;
        }
    }

    if (root.get("menus")) |mv| {
        if (mv.asMap()) |mmap| {
            var it = mmap.iterator();
            while (it.next()) |entry| {
                const list = entry.value_ptr.asList() orelse continue;
                var items: std.ArrayList(MenuItem) = .empty;
                for (list) |elem| {
                    if (elem != .map) continue;
                    const name = if (elem.get("name")) |nv| nv.asString() orelse "" else "";
                    const url = if (elem.get("url")) |uv| uv.asString() orelse "/" else "/";
                    const weight = if (elem.get("weight")) |wv| wv.asInt() orelse 0 else 0;
                    const id = if (elem.get("identifier")) |iv| iv.asString() else null;
                    const parent = if (elem.get("parent")) |pv| pv.asString() else null;
                    try items.append(allocator, .{
                        .name = name,
                        .url = url,
                        .weight = weight,
                        .identifier = id,
                        .parent = parent,
                    });
                }
                std.mem.sort(MenuItem, items.items, {}, struct {
                    fn lessThan(_: void, a: MenuItem, b: MenuItem) bool {
                        if (a.weight != b.weight) return a.weight < b.weight;
                        return std.mem.order(u8, a.name, b.name) == .lt;
                    }
                }.lessThan);
                try cfg.menus.put(allocator, entry.key_ptr.*, try items.toOwnedSlice(allocator));
            }
        }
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
