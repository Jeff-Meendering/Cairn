const std = @import("std");
const fsutil = @import("fsutil.zig");

pub const SlugStrategy = enum { auto, title, path };

pub const Config = struct {
    site_title: []const u8,
    base_url: ?[]const u8,
    included_folders: std.ArrayList([]const u8),
    excluded_folders: std.ArrayList([]const u8),
    output_dir: []const u8,
    theme_path: ?[]const u8,
    slug_strategy: SlugStrategy,
    author: ?[]const u8,
    language: []const u8,
    description: ?[]const u8,
    enable_rss: bool,
    enable_sitemap: bool,
    enable_graph: bool,
    enable_search: bool,
    date_format: []const u8,
    sort_by: SortBy,
    notes_per_page: usize,

    pub const SortBy = enum { title, date, path };

    pub fn defaults(allocator: std.mem.Allocator) !Config {
        var cfg = Config{
            .site_title = "My Vault",
            .base_url = null,
            .included_folders = .empty,
            .excluded_folders = .empty,
            .output_dir = "public",
            .theme_path = null,
            .slug_strategy = .auto,
            .author = null,
            .language = "en",
            .description = null,
            .enable_rss = true,
            .enable_sitemap = true,
            .enable_graph = true,
            .enable_search = true,
            .date_format = "YYYY-MM-DD",
            .sort_by = .title,
            .notes_per_page = 0,
        };
        try cfg.excluded_folders.append(allocator, ".obsidian");
        try cfg.excluded_folders.append(allocator, ".trash");
        try cfg.excluded_folders.append(allocator, ".git");
        try cfg.excluded_folders.append(allocator, "private");
        try cfg.excluded_folders.append(allocator, "public");
        try cfg.excluded_folders.append(allocator, "node_modules");
        try cfg.excluded_folders.append(allocator, ".cairn-dev");
        return cfg;
    }

    pub fn load(allocator: std.mem.Allocator, io: std.Io, vault_path: []const u8) !Config {
        var cfg = try defaults(allocator);
        var vault_dir = fsutil.openDirPath(io, vault_path, .{}) catch return cfg;
        defer vault_dir.close(io);
        const contents = fsutil.readFileAlloc(vault_dir, io, "cairn.toml", allocator, 1024 * 1024) catch |err| switch (err) {
            error.FileNotFound => return cfg,
            else => |e| return e,
        };
        try parseInto(allocator, contents, &cfg);
        return cfg;
    }

    pub fn sampleFile() []const u8 {
        return
        \\site_title = "My Vault"
        \\base_url = ""
        \\author = ""
        \\language = "en"
        \\description = ""
        \\slug_strategy = "auto"         # auto | title | path
        \\sort_by = "title"              # title | date | path
        \\notes_per_page = 0            # 0 = no pagination
        \\included_folders = []
        \\excluded_folders = [".obsidian", ".trash", ".git", "private", "public", "node_modules", ".cairn-dev"]
        \\output_dir = "public"
        \\theme_path = ""
        \\enable_rss = true
        \\enable_sitemap = true
        \\enable_graph = true
        \\enable_search = true
        \\
        ;
    }
};

fn parseInto(allocator: std.mem.Allocator, contents: []const u8, cfg: *Config) !void {
    var lines = std.mem.splitScalar(u8, contents, '\n');
    while (lines.next()) |raw_line| {
        const no_comment = stripComment(raw_line);
        const line = std.mem.trim(u8, no_comment, " \t\r\n");
        if (line.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const value = std.mem.trim(u8, line[eq + 1 ..], " \t");

        if (std.mem.eql(u8, key, "site_title")) { cfg.site_title = try parseString(allocator, value); }
        else if (std.mem.eql(u8, key, "base_url")) { const p = try parseString(allocator, value); cfg.base_url = if (p.len == 0) null else p; }
        else if (std.mem.eql(u8, key, "included_folders")) { cfg.included_folders = try parseStringList(allocator, value); }
        else if (std.mem.eql(u8, key, "excluded_folders")) { cfg.excluded_folders = try parseStringList(allocator, value); }
        else if (std.mem.eql(u8, key, "output_dir")) { cfg.output_dir = try parseString(allocator, value); }
        else if (std.mem.eql(u8, key, "theme_path")) { const p = try parseString(allocator, value); cfg.theme_path = if (p.len == 0) null else p; }
        else if (std.mem.eql(u8, key, "slug_strategy")) { cfg.slug_strategy = parseSlugStrategy(value); }
        else if (std.mem.eql(u8, key, "author")) { const p = try parseString(allocator, value); cfg.author = if (p.len == 0) null else p; }
        else if (std.mem.eql(u8, key, "language")) { const p = try parseString(allocator, value); if (p.len > 0) cfg.language = p; }
        else if (std.mem.eql(u8, key, "description")) { const p = try parseString(allocator, value); cfg.description = if (p.len == 0) null else p; }
        else if (std.mem.eql(u8, key, "enable_rss")) { cfg.enable_rss = parseBool(value); }
        else if (std.mem.eql(u8, key, "enable_sitemap")) { cfg.enable_sitemap = parseBool(value); }
        else if (std.mem.eql(u8, key, "enable_graph")) { cfg.enable_graph = parseBool(value); }
        else if (std.mem.eql(u8, key, "enable_search")) { cfg.enable_search = parseBool(value); }
        else if (std.mem.eql(u8, key, "sort_by")) { cfg.sort_by = parseSortBy(value); }
        else if (std.mem.eql(u8, key, "notes_per_page")) { cfg.notes_per_page = std.fmt.parseInt(usize, try parseString(allocator, value), 10) catch 0; }
    }
}

fn parseString(allocator: std.mem.Allocator, raw: []const u8) ![]const u8 {
    var value = std.mem.trim(u8, raw, " \t\r\n");
    if (value.len >= 2 and ((value[0] == '"' and value[value.len - 1] == '"') or (value[0] == '\'' and value[value.len - 1] == '\'')))
        value = value[1 .. value.len - 1];
    return allocator.dupe(u8, value);
}

fn stripComment(line: []const u8) []const u8 {
    var quote: ?u8 = null;
    var escaped = false;
    for (line, 0..) |ch, idx| {
        if (escaped) { escaped = false; continue; }
        if (quote) |q| { if (q == '"' and ch == '\\') { escaped = true; continue; } if (ch == q) quote = null; continue; }
        if (ch == '"' or ch == '\'') { quote = ch; continue; }
        if (ch == '#') return line[0..idx];
    }
    return line;
}

fn parseStringList(allocator: std.mem.Allocator, raw: []const u8) !std.ArrayList([]const u8) {
    var list: std.ArrayList([]const u8) = .empty;
    var value = std.mem.trim(u8, raw, " \t\r\n");
    if (value.len >= 2 and value[0] == '[' and value[value.len - 1] == ']') value = value[1 .. value.len - 1];
    var it = std.mem.splitScalar(u8, value, ',');
    while (it.next()) |entry| {
        const trimmed = std.mem.trim(u8, entry, " \t\r\n\"'");
        if (trimmed.len == 0) continue;
        try list.append(allocator, try allocator.dupe(u8, trimmed));
    }
    return list;
}

fn parseBool(raw: []const u8) bool {
    const v = std.mem.trim(u8, raw, " \t\r\n\"'");
    return std.ascii.eqlIgnoreCase(v, "true") or std.ascii.eqlIgnoreCase(v, "yes") or std.mem.eql(u8, v, "1");
}

fn parseSlugStrategy(raw: []const u8) SlugStrategy {
    const v = std.mem.trim(u8, raw, " \t\r\n\"'");
    if (std.ascii.eqlIgnoreCase(v, "title")) return .title;
    if (std.ascii.eqlIgnoreCase(v, "path")) return .path;
    return .auto;
}

fn parseSortBy(raw: []const u8) Config.SortBy {
    const v = std.mem.trim(u8, raw, " \t\r\n\"'");
    if (std.ascii.eqlIgnoreCase(v, "date")) return .date;
    if (std.ascii.eqlIgnoreCase(v, "path")) return .path;
    return .title;
}

test "config comments ignore hashes inside strings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var cfg = try Config.defaults(allocator);
    try parseInto(allocator,
        \\site_title = "Docs #1" # real comment
        \\base_url = "https://example.com/#docs"
        \\theme_path = 'themes/main # light'
        \\
    , &cfg);
    try std.testing.expectEqualStrings("Docs #1", cfg.site_title);
    try std.testing.expectEqualStrings("https://example.com/#docs", cfg.base_url.?);
    try std.testing.expectEqualStrings("themes/main # light", cfg.theme_path.?);
}
