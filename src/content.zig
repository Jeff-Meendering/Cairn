//! Content model: scans `content/`, `data/` and `static/`, parses front matter,
//! and organises pages into sections and taxonomies.
const std = @import("std");
const sorting = @import("sorting.zig");
const Config = @import("config.zig").Config;
const Diagnostics = @import("diagnostics.zig").Diagnostics;
const fsutil = @import("fsutil.zig");
const paths = @import("paths.zig");
const slug = @import("slug.zig");
const value_mod = @import("value.zig");
const toml = @import("toml.zig");
const yaml = @import("yaml.zig");
const json_value = @import("json_value.zig");
const frontmatter = @import("frontmatter.zig");
const markdown = @import("markdown/markdown.zig");
const pool_mod = @import("pool.zig");

const Value = value_mod.Value;
const Date = value_mod.Date;

pub const PageKind = enum { home, section, page };

/// A non-Markdown file found under `content/` and published next to its page.
pub const ContentAsset = struct {
    source_path: []const u8, // relative to content/
    dest_path: []const u8, // relative to the output dir
    url: []const u8, // site-relative URL (includes the base path)
    name: []const u8, // path relative to the owning bundle (or the file name)
    hash: u64, // size + mtime fingerprint
};

pub const StaticFile = struct {
    abs_root: []const u8, // root dir (static/ or themes/<name>/static/)
    rel_path: []const u8, // relative path inside static dir
    hash: u64,
};

pub const TermRef = struct { taxonomy: usize, term: usize };

/// The language a `Site` is built for.
pub const Lang = struct {
    code: []const u8 = "",
    name: []const u8 = "",
    /// Output directory of this language: "" for the default language, else its code.
    prefix: []const u8 = "",
    index: usize = 0,
};

/// The same page in another language.
pub const Translation = struct {
    lang: []const u8,
    name: []const u8,
    title: []const u8,
    url: []const u8,
};

pub const Page = struct {
    kind: PageKind,
    source_path: []const u8, // relative to content/
    section: []const u8, // top-level section ("blog", "docs", "")
    section_path: []const u8, // full section path ("docs/guides", "blog", "")
    title: []const u8,
    slug: []const u8,
    url: []const u8, // e.g. "/blog/hello/" or "/" (prefixed with the base path)
    output_path: []const u8, // e.g. "blog/hello/index.html" or "index.html"
    date: ?Date = null,
    lastmod: ?Date = null,
    draft: bool = false,
    description: []const u8 = "",
    summary_override: ?[]const u8 = null,
    weight: i64 = 0,
    has_weight: bool = false,
    layout: ?[]const u8 = null,
    page_type: ?[]const u8 = null,
    aliases: []const []const u8 = &.{},
    taxonomies: std.StringArrayHashMapUnmanaged([]const []const u8) = .empty,
    params: value_mod.Map = .empty,
    raw_body: []const u8 = "",
    content_hash: u64 = 0,
    /// Files that belong to this page's bundle.
    resources: []const ContentAsset = &.{},
    /// Source path without the language suffix; equal across translations of a page.
    translation_key: []const u8 = "",
    translations: []const Translation = &.{},
    term_refs: []const TermRef = &.{},

    // Populated during the Markdown rendering pass
    html: []const u8 = "",
    summary_html: []const u8 = "",
    plain_text: []const u8 = "",
    toc: []const markdown.TocEntry = &.{},
    word_count: usize = 0,
    reading_time: usize = 0,

    // Navigation & relationships (indices into Site.pages)
    prev_in_section: ?usize = null,
    next_in_section: ?usize = null,
    related: []const usize = &.{},

    /// Metadata map shared by every template context that mentions this page
    /// (`site.pages`, paginators, `page.next`, ...). Built once by `Site.buildValues`.
    value: Value = .null_val,

    /// Copy the rendered fields into the shared metadata map. The map was sized
    /// for these keys up front, so existing copies of the map observe the update.
    pub fn publishRendered(self: *Page) void {
        if (self.value != .map) return;
        const summary = self.summary_override orelse self.summary_html;
        self.value.map.getPtr("summary").?.* = .{ .safe_string = summary };
        self.value.map.getPtr("word_count").?.* = .{ .int_val = @intCast(self.word_count) };
        self.value.map.getPtr("reading_time").?.* = .{ .int_val = @intCast(self.reading_time) };
    }

    /// Full template value for rendering this page itself (metadata + body).
    pub fn fullValue(self: *const Page, allocator: std.mem.Allocator, site: *const Site) !Value {
        var map: value_mod.Map = .empty;
        const base = if (self.value == .map) self.value.map else value_mod.Map.empty;
        try map.ensureTotalCapacity(allocator, base.count() + 8);
        var it = base.iterator();
        while (it.next()) |entry| map.putAssumeCapacity(entry.key_ptr.*, entry.value_ptr.*);

        map.putAssumeCapacity("content", .{ .safe_string = self.html });
        map.putAssumeCapacity("plain", .{ .string = self.plain_text });

        var toc_list = Value.emptyList();
        try toc_list.list.ensureTotalCapacity(allocator, self.toc.len);
        for (self.toc) |entry| {
            var tm: value_mod.Map = .empty;
            try tm.ensureTotalCapacity(allocator, 3);
            tm.putAssumeCapacity("level", .{ .int_val = entry.level });
            tm.putAssumeCapacity("id", .{ .string = entry.id });
            tm.putAssumeCapacity("text", .{ .string = entry.text });
            toc_list.list.appendAssumeCapacity(.{ .map = tm });
        }
        map.putAssumeCapacity("toc", toc_list);

        if (self.prev_in_section) |pi| map.putAssumeCapacity("prev", site.pages[pi].value);
        if (self.next_in_section) |ni| map.putAssumeCapacity("next", site.pages[ni].value);

        var rel_list = Value.emptyList();
        try rel_list.list.ensureTotalCapacity(allocator, self.related.len);
        for (self.related) |ri| rel_list.list.appendAssumeCapacity(site.pages[ri].value);
        map.putAssumeCapacity("related", rel_list);

        var res_list = Value.emptyList();
        try res_list.list.ensureTotalCapacity(allocator, self.resources.len);
        for (self.resources) |asset| {
            var rm: value_mod.Map = .empty;
            try rm.ensureTotalCapacity(allocator, 2);
            rm.putAssumeCapacity("name", .{ .string = asset.name });
            rm.putAssumeCapacity("url", .{ .string = asset.url });
            res_list.list.appendAssumeCapacity(.{ .map = rm });
        }
        map.putAssumeCapacity("resources", res_list);

        return .{ .map = map };
    }
};

pub const Section = struct {
    path: []const u8, // source directory, e.g. "blog" or "docs/guides"
    url_path: []const u8, // slugified path used in URLs and output paths
    title: []const u8,
    url: []const u8,
    weight: i64 = 0,
    index_page: ?usize = null,
    /// Regular pages in this section and all of its sub-sections, sorted.
    pages: std.ArrayListUnmanaged(usize) = .empty,
    subsections: std.ArrayListUnmanaged([]const u8) = .empty,
};

pub const TaxonomyTerm = struct {
    name: []const u8,
    slug: []const u8,
    url: []const u8,
    pages: std.ArrayListUnmanaged(usize) = .empty,
};

pub const Taxonomy = struct {
    plural: []const u8,
    singular: []const u8,
    url_path: []const u8,
    url: []const u8,
    terms: std.StringArrayHashMapUnmanaged(TaxonomyTerm) = .empty,
};

pub const Site = struct {
    config: Config,
    data: Value = Value.emptyMap(),
    data_hash: u64 = 0,
    home_page: ?usize = null,
    pages: []Page = &.{},
    regular_pages: []usize = &.{},
    sections: std.StringArrayHashMapUnmanaged(Section) = .empty,
    taxonomies: std.StringArrayHashMapUnmanaged(Taxonomy) = .empty,
    static_files: []StaticFile = &.{},
    assets: []ContentAsset = &.{},
    lang: Lang = .{},
    /// UI strings for `t("key")`, with the default language as fallback.
    strings: Value = Value.emptyMap(),
    /// Leaf bundle directory -> index of this language's page for it.
    leaf_pages: std.StringHashMapUnmanaged(usize) = .empty,
    /// Source path relative to `content/` -> published URL, for pages and assets.
    /// Lets Markdown link to `other-post.md` or `../img/chart.png` directly.
    source_urls: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// Template value for `site`, built by `buildValues`.
    value: Value = .null_val,

    /// Build the shared template values: one metadata map per page plus `site`.
    /// Call once after loading; rendered fields are filled in later through
    /// `Page.publishRendered`.
    pub fn buildValues(self: *Site, allocator: std.mem.Allocator, all: []const Site) !void {
        for (self.pages) |*page| page.value = try buildPageValue(allocator, page, self, all);

        var site_map = try self.config.toValue(allocator);
        try site_map.map.put(allocator, "data", self.data);
        try site_map.map.put(allocator, "home_url", .{ .string = try self.homeUrl(allocator) });
        try site_map.map.put(allocator, "i18n", self.strings);
        var langs_list = Value.emptyList();
        if (all.len > 1) {
            for (all) |*other| {
                var lm = Value.emptyMap();
                try lm.map.put(allocator, "code", .{ .string = other.lang.code });
                try lm.map.put(allocator, "name", .{ .string = other.lang.name });
                try lm.map.put(allocator, "url", .{ .string = try other.homeUrl(allocator) });
                try lm.map.put(allocator, "current", .{ .bool_val = other.lang.index == self.lang.index });
                try langs_list.list.append(allocator, lm);
            }
        }
        try site_map.map.put(allocator, "languages", langs_list);
        try site_map.map.put(allocator, "pages", try self.pageList(allocator, self.regular_pages));
        if (self.home_page) |hi| try site_map.map.put(allocator, "home", self.pages[hi].value);

        // site.sections: top-level sections in navigation order
        var sections_list = Value.emptyList();
        var sit = self.sections.iterator();
        while (sit.next()) |entry| {
            const sec = entry.value_ptr;
            if (std.mem.indexOfScalar(u8, sec.path, '/') != null) continue;
            try sections_list.list.append(allocator, try self.sectionValue(allocator, sec));
        }
        try site_map.map.put(allocator, "sections", sections_list);

        // site.taxonomies.<plural> -> list of { name, slug, url, count, pages }
        var tax_map = Value.emptyMap();
        var tit = self.taxonomies.iterator();
        while (tit.next()) |entry| {
            try tax_map.map.put(allocator, entry.key_ptr.*, try self.termsValue(allocator, entry.value_ptr));
        }
        try site_map.map.put(allocator, "taxonomies", tax_map);

        self.value = site_map;
    }

    pub fn pageList(self: *const Site, allocator: std.mem.Allocator, indices: []const usize) !Value {
        var list = Value.emptyList();
        try list.list.ensureTotalCapacity(allocator, indices.len);
        for (indices) |pi| list.list.appendAssumeCapacity(self.pages[pi].value);
        return list;
    }

    fn sectionValue(self: *const Site, allocator: std.mem.Allocator, sec: *const Section) !Value {
        var sm = Value.emptyMap();
        try sm.map.put(allocator, "name", .{ .string = sec.path });
        try sm.map.put(allocator, "title", .{ .string = sec.title });
        try sm.map.put(allocator, "url", .{ .string = sec.url });
        try sm.map.put(allocator, "weight", .{ .int_val = sec.weight });
        try sm.map.put(allocator, "count", .{ .int_val = @intCast(sec.pages.items.len) });
        try sm.map.put(allocator, "pages", try self.pageList(allocator, sec.pages.items));
        var subs = Value.emptyList();
        for (sec.subsections.items) |sub_path| {
            const sub = self.sections.getPtr(sub_path) orelse continue;
            try subs.list.append(allocator, try self.sectionValue(allocator, sub));
        }
        try sm.map.put(allocator, "sections", subs);
        return sm;
    }

    pub fn termsValue(self: *const Site, allocator: std.mem.Allocator, tax: *const Taxonomy) !Value {
        var terms_list = Value.emptyList();
        var term_it = tax.terms.iterator();
        while (term_it.next()) |te| {
            const term = te.value_ptr;
            var tm = Value.emptyMap();
            try tm.map.put(allocator, "name", .{ .string = term.name });
            try tm.map.put(allocator, "slug", .{ .string = term.slug });
            try tm.map.put(allocator, "url", .{ .string = term.url });
            try tm.map.put(allocator, "count", .{ .int_val = @intCast(term.pages.items.len) });
            try tm.map.put(allocator, "pages", try self.pageList(allocator, term.pages.items));
            try terms_list.list.append(allocator, tm);
        }
        return terms_list;
    }

    /// Path relative to the output root for a path inside this language's tree
    /// ("blog/x/" -> "fr/blog/x/" for a non-default language).
    pub fn outRel(self: *const Site, allocator: std.mem.Allocator, rel: []const u8) ![]const u8 {
        if (self.lang.prefix.len == 0) return rel;
        return std.fmt.allocPrint(allocator, "{s}/{s}", .{ self.lang.prefix, rel });
    }

    /// URL of this language's home page ("/", "/fr/", "/base/fr/").
    pub fn homeUrl(self: *const Site, allocator: std.mem.Allocator) ![]u8 {
        return self.urlFor(allocator, try self.outRel(allocator, ""));
    }

    /// Site-relative URL for a path relative to the output root ("blog/x/" -> "/base/blog/x/").
    pub fn urlFor(self: *const Site, allocator: std.mem.Allocator, rel: []const u8) ![]u8 {
        return std.fmt.allocPrint(allocator, "{s}/{s}", .{ self.config.base_path, std.mem.trimStart(u8, rel, "/") });
    }
};

fn buildPageValue(allocator: std.mem.Allocator, page: *const Page, site: *const Site, all: []const Site) !Value {
    var map: value_mod.Map = .empty;
    try map.ensureTotalCapacity(allocator, 24 + page.taxonomies.count());
    map.putAssumeCapacity("lang", .{ .string = site.lang.code });
    if (all.len > 1) {
        // page.translations: this page in other languages (for hreflang links).
        // page.languages: every language, pointing at the translation when there is one
        // and at that language's home page otherwise (for language switchers).
        var translations = Value.emptyList();
        var languages = Value.emptyList();
        for (all) |*other| {
            var target: ?Translation = null;
            for (page.translations) |tr| {
                if (std.mem.eql(u8, tr.lang, other.lang.code)) target = tr;
            }
            if (target) |tr| {
                var tm = Value.emptyMap();
                try tm.map.put(allocator, "lang", .{ .string = tr.lang });
                try tm.map.put(allocator, "name", .{ .string = tr.name });
                try tm.map.put(allocator, "title", .{ .string = tr.title });
                try tm.map.put(allocator, "url", .{ .string = tr.url });
                try translations.list.append(allocator, tm);
            }
            const current = other.lang.index == site.lang.index;
            var lm = Value.emptyMap();
            try lm.map.put(allocator, "code", .{ .string = other.lang.code });
            try lm.map.put(allocator, "name", .{ .string = other.lang.name });
            try lm.map.put(allocator, "url", .{ .string = if (current) page.url else if (target) |tr| tr.url else try other.homeUrl(allocator) });
            try lm.map.put(allocator, "current", .{ .bool_val = current });
            try lm.map.put(allocator, "translated", .{ .bool_val = current or target != null });
            try languages.list.append(allocator, lm);
        }
        map.putAssumeCapacity("translations", translations);
        map.putAssumeCapacity("languages", languages);
    }
    map.putAssumeCapacity("title", .{ .string = page.title });
    map.putAssumeCapacity("slug", .{ .string = page.slug });
    map.putAssumeCapacity("url", .{ .string = page.url });
    map.putAssumeCapacity("permalink", .{ .string = try site.config.absUrl(allocator, page.url) });
    map.putAssumeCapacity("kind", .{ .string = @tagName(page.kind) });
    map.putAssumeCapacity("path", .{ .string = page.source_path });
    map.putAssumeCapacity("section", .{ .string = page.section });
    map.putAssumeCapacity("section_path", .{ .string = page.section_path });
    const section_url: []const u8 = if (site.sections.get(page.section)) |sec| sec.url else "";
    map.putAssumeCapacity("section_url", .{ .string = section_url });
    map.putAssumeCapacity("description", .{ .string = page.description });
    // Rendered fields: reserved now, filled in by `Page.publishRendered`.
    map.putAssumeCapacity("summary", .{ .safe_string = page.summary_override orelse "" });
    map.putAssumeCapacity("word_count", .{ .int_val = 0 });
    map.putAssumeCapacity("reading_time", .{ .int_val = 0 });
    map.putAssumeCapacity("weight", .{ .int_val = page.weight });
    map.putAssumeCapacity("draft", .{ .bool_val = page.draft });
    if (page.date) |d| map.putAssumeCapacity("date", .{ .date = d });
    if (page.lastmod) |lm| map.putAssumeCapacity("lastmod", .{ .date = lm });
    map.putAssumeCapacity("params", .{ .map = page.params });

    // Taxonomy lists are exposed directly (page.tags, page.categories, custom taxonomies)
    var tit = page.taxonomies.iterator();
    while (tit.next()) |entry| {
        var tlist = Value.emptyList();
        try tlist.list.ensureTotalCapacity(allocator, entry.value_ptr.len);
        for (entry.value_ptr.*) |term| tlist.list.appendAssumeCapacity(.{ .string = term });
        map.putAssumeCapacity(entry.key_ptr.*, tlist);
    }
    return .{ .map = map };
}

pub const LoadOptions = struct {
    build_drafts: bool = false,
    build_future: bool = false,
};

/// Load the whole site: one `Site` per configured language (a single one for
/// sites without `[languages]`). The default language comes first and owns the
/// static files.
pub fn loadSites(
    allocator: std.mem.Allocator,
    io: std.Io,
    workers: *pool_mod.Pool,
    site_root: []const u8,
    config: Config,
    opts: LoadOptions,
    diagnostics: *Diagnostics,
) ![]Site {
    // 1. data/ files (.toml, .yaml, .yml, .json), static/ files, UI strings
    const data_res = try loadDataDir(allocator, io, site_root, "data", diagnostics);
    const strings_res = try loadDataDir(allocator, io, site_root, "i18n", diagnostics);
    const static_files = try scanStaticFiles(allocator, io, site_root, config.theme);

    const lang_count = @max(config.languages.len, 1);
    const sites = try allocator.alloc(Site, lang_count);
    for (sites, 0..) |*site, i| {
        site.* = .{
            .config = if (config.languages.len > 0) try config.forLanguage(allocator, config.languages[i]) else config,
            .data = data_res.value,
            .data_hash = data_res.hash ^ (strings_res.hash *% 0x9E3779B97F4A7C15),
        };
        site.lang = .{
            .code = site.config.language,
            .name = if (config.languages.len > 0) config.languages[i].name else site.config.language,
            .prefix = if (i == 0) "" else site.config.language,
            .index = i,
        };
        site.strings = try languageStrings(allocator, strings_res.value, sites[0].lang.code, site.lang.code);
    }
    sites[0].static_files = static_files;

    // 2. content/: read once, assemble per language
    const today = Date.nowUtc(io);
    if (try scanFiles(allocator, io, workers, site_root, config.languages)) |scan| {
        for (sites) |*site| try assemblePages(allocator, &scan, site, opts, today, diagnostics);
        try assignAssets(allocator, &scan, sites);
    }
    try linkTranslations(allocator, sites);

    // 3. sections, taxonomies, prev/next, related pages
    for (sites) |*site| try organizeSite(allocator, io, workers, site);
    return sites;
}

/// Strings for `t("key")`: the default language's table overlaid with this
/// language's. A value is either a plain string or a table with an `other`
/// key (the layout Hugo's i18n files use).
fn languageStrings(allocator: std.mem.Allocator, all: Value, default_code: []const u8, code: []const u8) !Value {
    var out = Value.emptyMap();
    for ([_][]const u8{ default_code, code }) |lang| {
        const table = all.get(lang) orelse continue;
        if (table != .map) continue;
        var it = table.map.iterator();
        while (it.next()) |entry| {
            const text: ?[]const u8 = switch (entry.value_ptr.*) {
                .string => |str| str,
                .map => if (entry.value_ptr.get("other")) |o| o.asString() else null,
                else => null,
            };
            if (text) |str| try out.map.put(allocator, entry.key_ptr.*, .{ .string = str });
        }
    }
    return out;
}

const DataLoadResult = struct {
    value: Value,
    hash: u64,
};

fn lessThanString(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// Relative paths of all visible files under `dir`, sorted so builds are
/// reproducible regardless of directory iteration order.
fn listFilesSorted(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) ![]const []const u8 {
    var files: std.ArrayList([]const u8) = .empty;
    var walker = try dir.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory) continue;
        const rel = try paths.toUrlPath(allocator, entry.path);
        if (paths.hasAnyHiddenSegment(rel)) continue;
        try files.append(allocator, rel);
    }
    sorting.sort([]const u8, files.items, {}, lessThanString);
    return files.toOwnedSlice(allocator);
}

fn loadDataDir(allocator: std.mem.Allocator, io: std.Io, site_root: []const u8, comptime dir_name: []const u8, diagnostics: *Diagnostics) !DataLoadResult {
    var root_val = Value.emptyMap();
    var hasher = std.hash.Wyhash.init(0);

    const data_path = try std.fs.path.join(allocator, &.{ site_root, dir_name });
    var dir = fsutil.openDirPath(io, data_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return .{ .value = root_val, .hash = 0 },
        else => |e| return e,
    };
    defer dir.close(io);

    for (try listFilesSorted(allocator, io, dir)) |rel| {
        const ext = std.fs.path.extension(rel);
        const is_toml = std.ascii.eqlIgnoreCase(ext, ".toml");
        const is_yaml = std.ascii.eqlIgnoreCase(ext, ".yaml") or std.ascii.eqlIgnoreCase(ext, ".yml");
        const is_json = std.ascii.eqlIgnoreCase(ext, ".json");
        if (!is_toml and !is_yaml and !is_json) continue;

        const display = try std.fmt.allocPrint(allocator, dir_name ++ "/{s}", .{rel});
        const raw = try fsutil.readFileAlloc(dir, io, rel, allocator, 64 * 1024 * 1024);
        hasher.update(rel);
        hasher.update(&.{0});
        hasher.update(raw);
        hasher.update(&.{0});

        var err_info: value_mod.ParseErrorInfo = .{};
        const parsed: Value = if (is_toml)
            toml.parse(allocator, raw, &err_info) catch {
                try diagnostics.errAt("data-parse", display, err_info.line, err_info.column, err_info.message);
                continue;
            }
        else if (is_yaml)
            yaml.parse(allocator, raw, &err_info) catch {
                try diagnostics.errAt("data-parse", display, err_info.line, err_info.column, err_info.message);
                continue;
            }
        else
            json_value.parse(allocator, raw) catch {
                try diagnostics.err("data-parse", display, null, "Invalid JSON data file");
                continue;
            };

        const no_ext = rel[0 .. rel.len - ext.len];
        try putNestedData(allocator, &root_val, no_ext, parsed);
    }

    return .{ .value = root_val, .hash = hasher.final() };
}

fn putNestedData(allocator: std.mem.Allocator, root: *Value, rel_no_ext: []const u8, val: Value) !void {
    var segs: std.ArrayList([]const u8) = .empty;
    defer segs.deinit(allocator);
    var it = std.mem.splitScalar(u8, rel_no_ext, '/');
    while (it.next()) |s| if (s.len > 0) try segs.append(allocator, s);
    if (segs.items.len == 0) return;

    var cur = root;
    for (segs.items[0 .. segs.items.len - 1]) |seg| {
        if (cur.map.getPtr(seg)) |existing| {
            if (existing.* != .map) existing.* = Value.emptyMap();
            cur = existing;
        } else {
            const owned = try allocator.dupe(u8, seg);
            try cur.map.put(allocator, owned, Value.emptyMap());
            cur = cur.map.getPtr(owned).?;
        }
    }
    try cur.map.put(allocator, try allocator.dupe(u8, segs.items[segs.items.len - 1]), val);
}

fn scanStaticFiles(allocator: std.mem.Allocator, io: std.Io, site_root: []const u8, theme_name: ?[]const u8) ![]StaticFile {
    var files = std.StringArrayHashMapUnmanaged(StaticFile).empty;

    if (theme_name) |tn| {
        const theme_static = try std.fs.path.join(allocator, &.{ site_root, "themes", tn, "static" });
        try collectStaticDir(allocator, io, theme_static, &files);
    }

    const site_static = try std.fs.path.join(allocator, &.{ site_root, "static" });
    try collectStaticDir(allocator, io, site_static, &files);

    const out = try allocator.dupe(StaticFile, files.values());
    sorting.sort(StaticFile, out, {}, struct {
        fn lessThan(_: void, a: StaticFile, b: StaticFile) bool {
            return std.mem.order(u8, a.rel_path, b.rel_path) == .lt;
        }
    }.lessThan);
    return out;
}

fn collectStaticDir(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,
    files: *std.StringArrayHashMapUnmanaged(StaticFile),
) !void {
    var dir = fsutil.openDirPath(io, dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return,
        else => |e| return e,
    };
    defer dir.close(io);

    var walker = try dir.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory) continue;
        const rel = try paths.toUrlPath(allocator, entry.path);
        if (paths.hasAnyHiddenSegment(rel)) continue;
        const stat = try dir.statFile(io, entry.path, .{});
        try files.put(allocator, rel, .{
            .abs_root = dir_path,
            .rel_path = rel,
            .hash = fsutil.hashFileStat(rel, stat),
        });
    }
}

const RawFile = struct {
    rel_path: []const u8,
    dir_path: []const u8,
    /// File name without any language suffix ("index.fr.md" -> "index.md").
    base_name: []const u8,
    stat_hash: u64,
    /// Index into the configured languages (0 = default language).
    lang: usize = 0,
    /// Language-neutral path: `rel_path` without the language suffix or the
    /// language's content directory. Shared by all translations.
    key: []const u8 = "",
    /// True for files inside a language's own content directory; such a
    /// non-Markdown file belongs to that language only.
    owned: bool = false,

    fn lessThan(_: void, a: RawFile, b: RawFile) bool {
        return std.mem.order(u8, a.rel_path, b.rel_path) == .lt;
    }
};

/// Result of reading and parsing one Markdown file on a worker thread.
const Loaded = struct {
    source: []const u8 = "",
    hash: u64 = 0,
    fm: frontmatter.FrontmatterResult = undefined,
    ok: bool = false,
    err_code: []const u8 = "",
    err_line: ?usize = null,
    err_column: ?usize = null,
    err_message: []const u8 = "",
};

const LoadCtx = struct {
    io: std.Io,
    dir: std.Io.Dir,
    files: []const RawFile,
    loaded: []Loaded,

    fn task(self: *const LoadCtx, index: usize, worker: *pool_mod.Worker) void {
        const keep = worker.keep.allocator();
        const out = &self.loaded[index];
        const source = fsutil.readFileAlloc(self.dir, self.io, self.files[index].rel_path, keep, 64 * 1024 * 1024) catch |err| {
            out.* = .{ .err_code = "content-read", .err_message = @errorName(err) };
            return;
        };
        var fm_err: value_mod.ParseErrorInfo = .{};
        const fm = frontmatter.extract(keep, source, &fm_err) catch |err| {
            out.* = .{
                .err_code = "frontmatter-parse",
                .err_line = fm_err.line,
                .err_column = fm_err.column,
                .err_message = if (fm_err.message.len > 0) fm_err.message else @errorName(err),
            };
            return;
        };
        out.* = .{ .source = source, .hash = std.hash.Wyhash.hash(0, source), .fm = fm, .ok = true };
    }
};

fn isIndexFile(base_name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(base_name, "index.md");
}

fn isBranchFile(base_name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(base_name, "_index.md");
}

/// Front matter value as text, accepting scalars (`title: 2024`).
fn fmString(allocator: std.mem.Allocator, data: Value, key: []const u8) !?[]const u8 {
    const v = data.get(key) orelse return null;
    return v.coerceString(allocator);
}

fn fmStringAny(allocator: std.mem.Allocator, data: Value, comptime keys: []const []const u8) !?[]const u8 {
    inline for (keys) |key| {
        if (try fmString(allocator, data, key)) |s| return s;
    }
    return null;
}

/// A string or list of strings (`tags: zig` and `tags: [zig, 2024]` both work).
fn fmStringList(allocator: std.mem.Allocator, data: Value, key: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const v = data.get(key) orelse return &.{};
    if (v.asList()) |items| {
        for (items) |item| {
            const s = (try item.coerceString(allocator)) orelse continue;
            const cleaned = std.mem.trim(u8, s, " \t\r\n");
            if (cleaned.len > 0) try out.append(allocator, cleaned);
        }
    } else if (try v.coerceString(allocator)) |s| {
        const cleaned = std.mem.trim(u8, s, " \t\r\n");
        if (cleaned.len > 0) try out.append(allocator, cleaned);
    }
    return out.toOwnedSlice(allocator);
}

fn fmDate(data: Value, comptime keys: []const []const u8, source_path: []const u8, diagnostics: *Diagnostics) !?Date {
    inline for (keys) |key| {
        if (data.get(key)) |v| {
            if (v.asDate()) |d| return d;
            if (v != .null_val) {
                try diagnostics.warnFmt("invalid-date", source_path, null, "'{s}' is not a valid date (expected YYYY-MM-DD or an ISO-8601 timestamp); ignoring it", .{key});
            }
        }
    }
    return null;
}

/// Normalise a user-supplied URL path (front matter `url`, aliases) to a clean
/// relative path. Returns null when it would escape the output directory.
pub fn cleanUrlPath(allocator: std.mem.Allocator, raw: []const u8) !?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const slashy = try paths.toUrlPath(allocator, std.mem.trim(u8, raw, " \t\r\n"));
    defer allocator.free(slashy);
    var it = std.mem.splitScalar(u8, slashy, '/');
    while (it.next()) |segment| {
        if (segment.len == 0 or std.mem.eql(u8, segment, ".")) continue;
        if (std.mem.eql(u8, segment, "..")) {
            out.deinit(allocator);
            return null;
        }
        for (segment) |ch| if (ch < 0x20) {
            out.deinit(allocator);
            return null;
        };
        if (out.items.len > 0) try out.append(allocator, '/');
        try out.appendSlice(allocator, segment);
    }
    return try out.toOwnedSlice(allocator);
}

fn joinUrlPath(allocator: std.mem.Allocator, dir: []const u8, name: []const u8) ![]const u8 {
    if (dir.len == 0) return allocator.dupe(u8, name);
    if (name.len == 0) return allocator.dupe(u8, dir);
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir, name });
}

/// Everything found under content/, read and parsed once for all languages.
const Scan = struct {
    md_files: []const RawFile,
    loaded: []const Loaded,
    asset_files: []const RawFile,
    /// Directories that are leaf bundles (contain an `index.md` in any language).
    leaf_dirs: std.StringHashMapUnmanaged(void),
};

const LangSplit = struct { lang: usize, base_name: []const u8 };

/// "about.fr.md" with `fr` configured -> language 1, "about.md".
fn splitLanguage(allocator: std.mem.Allocator, base_name: []const u8, langs: []const @import("config.zig").Language) !LangSplit {
    const stem = std.fs.path.stem(base_name);
    const inner = std.fs.path.extension(stem);
    if (inner.len > 1) {
        for (langs, 0..) |lang, i| {
            if (!std.ascii.eqlIgnoreCase(lang.code, inner[1..])) continue;
            const logical = try std.fmt.allocPrint(allocator, "{s}{s}", .{ stem[0 .. stem.len - inner.len], std.fs.path.extension(base_name) });
            return .{ .lang = i, .base_name = logical };
        }
    }
    return .{ .lang = 0, .base_name = base_name };
}

fn scanFiles(
    allocator: std.mem.Allocator,
    io: std.Io,
    workers: *pool_mod.Pool,
    site_root: []const u8,
    langs: []const @import("config.zig").Language,
) !?Scan {
    const content_path = try std.fs.path.join(allocator, &.{ site_root, "content" });
    var content_dir = fsutil.openDirPath(io, content_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => |e| return e,
    };
    defer content_dir.close(io);

    var md_files: std.ArrayList(RawFile) = .empty;
    var asset_files: std.ArrayList(RawFile) = .empty;
    var leaf_dirs = std.StringHashMapUnmanaged(void).empty;

    var walker = try content_dir.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory) continue;
        const rel = try paths.toUrlPath(allocator, entry.path);
        if (paths.hasAnyHiddenSegment(rel)) continue;
        // A file under a language's content directory (content/fr/...) belongs to
        // that language; the rest of its path is what it shares with its translations.
        var dir_lang: ?usize = null;
        var neutral = rel;
        for (langs, 0..) |lang, i| {
            const dir = lang.content_dir;
            if (dir.len > 0 and rel.len > dir.len + 1 and std.mem.startsWith(u8, rel, dir) and rel[dir.len] == '/') {
                dir_lang = i;
                neutral = rel[dir.len + 1 ..];
                break;
            }
        }
        const dir_path = paths.dirname(neutral);
        const base_name = paths.basename(neutral);
        if (std.ascii.eqlIgnoreCase(std.fs.path.extension(rel), ".md")) {
            // Inside a language directory the directory decides; elsewhere the file name does.
            const split: LangSplit = if (dir_lang) |i| .{ .lang = i, .base_name = base_name } else try splitLanguage(allocator, base_name, langs);
            if (isIndexFile(split.base_name) and dir_path.len > 0) try leaf_dirs.put(allocator, dir_path, {});
            try md_files.append(allocator, .{
                .rel_path = rel,
                .dir_path = dir_path,
                .base_name = split.base_name,
                // Markdown is hashed by content when it is read; only copied files need a stat.
                .stat_hash = 0,
                .lang = split.lang,
                .key = if (split.base_name.ptr == base_name.ptr) neutral else try joinUrlPath(allocator, dir_path, split.base_name),
                .owned = dir_lang != null,
            });
        } else {
            try asset_files.append(allocator, .{
                .rel_path = rel,
                .dir_path = dir_path,
                .base_name = base_name,
                .stat_hash = fsutil.hashFileStat(rel, try content_dir.statFile(io, entry.path, .{})),
                .lang = dir_lang orelse 0,
                .key = neutral,
                .owned = dir_lang != null,
            });
        }
    }
    // Directory iteration order is filesystem-specific; sort for reproducible builds.
    sorting.sort(RawFile, md_files.items, {}, RawFile.lessThan);
    sorting.sort(RawFile, asset_files.items, {}, RawFile.lessThan);

    // Read + hash + parse front matter in parallel; pages are assembled sequentially.
    const loaded = try allocator.alloc(Loaded, md_files.items.len);
    @memset(loaded, .{});
    const load_ctx = LoadCtx{ .io = io, .dir = content_dir, .files = md_files.items, .loaded = loaded };
    workers.run(io, md_files.items.len, &load_ctx, LoadCtx.task);

    return .{
        .md_files = try md_files.toOwnedSlice(allocator),
        .loaded = loaded,
        .asset_files = try asset_files.toOwnedSlice(allocator),
        .leaf_dirs = leaf_dirs,
    };
}

/// Build `site.pages` from the files that belong to the site's language.
fn assemblePages(
    allocator: std.mem.Allocator,
    scan: *const Scan,
    site: *Site,
    opts: LoadOptions,
    today: Date,
    diagnostics: *Diagnostics,
) !void {
    var pages: std.ArrayList(Page) = .empty;
    var home_source: ?[]const u8 = null;

    for (scan.md_files, scan.loaded) |mf, ld| {
        if (mf.lang != site.lang.index) continue;
        const display = try std.fmt.allocPrint(allocator, "content/{s}", .{mf.rel_path});
        if (!ld.ok) {
            try diagnostics.errAt(ld.err_code, display, ld.err_line, ld.err_column, ld.err_message);
            continue;
        }
        const is_index = isIndexFile(mf.base_name);
        // Markdown nested inside a leaf bundle belongs to that bundle, not to the site tree.
        if (!is_index and outermostLeafDir(mf.dir_path, &scan.leaf_dirs) != null) continue;
        if (is_index and mf.dir_path.len > 0 and outermostLeafDir(paths.dirname(mf.dir_path), &scan.leaf_dirs) != null) continue;

        const fm = ld.fm;
        const is_branch = isBranchFile(mf.base_name);
        const is_leaf = is_index and mf.dir_path.len > 0;
        const is_home = (is_branch or is_index) and mf.dir_path.len == 0;
        const kind: PageKind = if (is_home) .home else if (is_branch) .section else .page;
        if (kind == .home) {
            if (home_source) |first| {
                try diagnostics.warnFmt("duplicate-home", display, null, "Ignored: the home page is already defined by content/{s}", .{first});
                continue;
            }
            home_source = mf.rel_path;
        }

        const draft = if (fm.data.get("draft")) |v| v.asBool() orelse false else false;
        if (draft and !opts.build_drafts) continue;

        const date = try fmDate(fm.data, &.{"date"}, display, diagnostics);
        const publish_date = (try fmDate(fm.data, &.{ "publish_date", "publishDate" }, display, diagnostics)) orelse date;
        if (!opts.build_future) {
            if (publish_date) |d| if (d.compare(today) == .gt) continue;
        }
        if (try fmDate(fm.data, &.{ "expiry_date", "expiryDate" }, display, diagnostics)) |expiry| {
            if (expiry.compare(today) != .gt) continue;
        }
        const lastmod = (try fmDate(fm.data, &.{"lastmod"}, display, diagnostics)) orelse date;

        // Section, slug, and URL path (relative to this language's root, no leading slash)
        var section_path: []const u8 = "";
        var page_slug: []const u8 = "";
        var rel_url: []const u8 = "";
        const raw_slug = try fmString(allocator, fm.data, "slug");

        if (kind == .section) {
            section_path = mf.dir_path;
            page_slug = try slug.slugify(allocator, paths.basename(section_path));
            rel_url = try slug.urlizePath(allocator, section_path);
        } else if (kind == .page) {
            // content/blog/my-post/index.md -> section "blog", slug "my-post"
            // content/blog/hello.md         -> section "blog", slug "hello"
            section_path = if (is_leaf) paths.dirname(mf.dir_path) else mf.dir_path;
            const default_slug = if (is_leaf) paths.basename(mf.dir_path) else std.fs.path.stem(mf.base_name);
            page_slug = try slug.slugify(allocator, raw_slug orelse default_slug);
            rel_url = try joinUrlPath(allocator, try slug.urlizePath(allocator, section_path), page_slug);
        }
        const top_section = firstSegment(section_path);

        var output_path: []const u8 = if (rel_url.len == 0)
            "index.html"
        else
            try std.fmt.allocPrint(allocator, "{s}/index.html", .{rel_url});
        var url_tail: []const u8 = if (rel_url.len == 0) "" else try std.fmt.allocPrint(allocator, "{s}/", .{rel_url});

        // Front matter `url` override
        if (try fmString(allocator, fm.data, "url")) |custom_url| {
            if (custom_url.len > 0) {
                if (try cleanUrlPath(allocator, custom_url)) |cleaned| {
                    if (cleaned.len == 0) {
                        url_tail = "";
                        output_path = "index.html";
                    } else if (std.mem.endsWith(u8, cleaned, ".html")) {
                        url_tail = cleaned;
                        output_path = cleaned;
                    } else {
                        url_tail = try std.fmt.allocPrint(allocator, "{s}/", .{cleaned});
                        output_path = try std.fmt.allocPrint(allocator, "{s}/index.html", .{cleaned});
                    }
                } else {
                    try diagnostics.warnFmt("invalid-url", display, null, "Ignoring url '{s}': it must stay inside the site", .{custom_url});
                }
            }
        }
        output_path = try site.outRel(allocator, output_path);
        const url = try site.urlFor(allocator, try site.outRel(allocator, url_tail));

        // Title fallback chain: front matter -> first # heading -> humanized slug/section
        const title = blk: {
            if (try fmString(allocator, fm.data, "title")) |s| if (s.len > 0) break :blk s;
            if (findFirstH1(fm.body)) |h1| break :blk try allocator.dupe(u8, h1);
            if (kind == .home) break :blk site.config.title;
            break :blk try humanizeName(allocator, if (page_slug.len > 0) page_slug else paths.basename(mf.dir_path));
        };

        const weight_val = if (fm.data.get("weight")) |v| v.asInt() else null;

        var aliases: std.ArrayList([]const u8) = .empty;
        for (try fmStringList(allocator, fm.data, "aliases")) |alias| {
            if (try cleanUrlPath(allocator, alias)) |cleaned| {
                if (cleaned.len > 0) try aliases.append(allocator, cleaned);
            } else {
                try diagnostics.warnFmt("invalid-url", display, null, "Ignoring alias '{s}': it must stay inside the site", .{alias});
            }
        }

        // Taxonomies configured in cairn.toml
        var page_tax: std.StringArrayHashMapUnmanaged([]const []const u8) = .empty;
        var tax_it = site.config.taxonomies.iterator();
        while (tax_it.next()) |tentry| {
            const terms = try fmStringList(allocator, fm.data, tentry.key_ptr.*);
            if (terms.len > 0) try page_tax.put(allocator, tentry.key_ptr.*, terms);
        }

        // page.params: every front matter key, with an explicit [params] table taking precedence
        var params_map: value_mod.Map = .empty;
        if (fm.data == .map) {
            try params_map.ensureTotalCapacity(allocator, fm.data.map.count());
            var fit = fm.data.map.iterator();
            while (fit.next()) |fe| {
                if (std.mem.eql(u8, fe.key_ptr.*, "params")) continue;
                params_map.putAssumeCapacity(fe.key_ptr.*, fe.value_ptr.*);
            }
            if (fm.data.get("params")) |pv| {
                if (pv.asMap()) |pm| {
                    var pit = pm.iterator();
                    while (pit.next()) |pe| try params_map.put(allocator, pe.key_ptr.*, pe.value_ptr.*);
                }
            }
        }

        if (is_leaf) try site.leaf_pages.put(allocator, mf.dir_path, pages.items.len);

        try pages.append(allocator, .{
            .kind = kind,
            .source_path = mf.rel_path,
            .translation_key = mf.key,
            .section = top_section,
            .section_path = section_path,
            .title = title,
            .slug = page_slug,
            .url = url,
            .output_path = output_path,
            .date = date,
            .lastmod = lastmod,
            .draft = draft,
            .description = (try fmString(allocator, fm.data, "description")) orelse "",
            .summary_override = try fmString(allocator, fm.data, "summary"),
            .weight = weight_val orelse 0,
            .has_weight = weight_val != null,
            .layout = try fmString(allocator, fm.data, "layout"),
            .page_type = try fmString(allocator, fm.data, "type"),
            .aliases = try aliases.toOwnedSlice(allocator),
            .taxonomies = page_tax,
            .params = params_map,
            .raw_body = fm.body,
            .content_hash = ld.hash,
        });
    }

    site.pages = try pages.toOwnedSlice(allocator);
}

/// Publish non-Markdown files. Files inside a leaf bundle travel with the
/// bundle's page (the default language's when it exists) and are listed as
/// `page.resources` in every language; everything else keeps its directory.
fn assignAssets(allocator: std.mem.Allocator, scan: *const Scan, sites: []Site) !void {
    const site_assets = try allocator.alloc(std.ArrayList(ContentAsset), sites.len);
    @memset(site_assets, .empty);
    const resources = try allocator.alloc([]std.ArrayList(ContentAsset), sites.len);
    for (sites, resources) |*site, *lists| {
        lists.* = try allocator.alloc(std.ArrayList(ContentAsset), site.pages.len);
        @memset(lists.*, .empty);
    }

    for (scan.asset_files) |af| {
        var asset: ContentAsset = undefined;
        if (af.owned) {
            // A file in a language's own content directory is published in that language's tree only.
            const site = &sites[af.lang];
            var name: []const u8 = af.base_name;
            var dest: []const u8 = undefined;
            var page_index: ?usize = null;
            if (outermostLeafDir(af.dir_path, &scan.leaf_dirs)) |bundle_dir| {
                page_index = site.leaf_pages.get(bundle_dir) orelse continue;
                name = af.key[bundle_dir.len + 1 ..];
                dest = try joinUrlPath(allocator, paths.dirname(site.pages[page_index.?].output_path), name);
            } else {
                dest = try site.outRel(allocator, try joinUrlPath(allocator, try slug.urlizePath(allocator, af.dir_path), af.base_name));
            }
            asset = .{ .source_path = af.rel_path, .dest_path = dest, .url = try site.urlFor(allocator, dest), .name = name, .hash = af.stat_hash };
            try site_assets[af.lang].append(allocator, asset);
            if (page_index) |pi| try resources[af.lang][pi].append(allocator, asset);
        } else if (outermostLeafDir(af.dir_path, &scan.leaf_dirs)) |bundle_dir| {
            const owner: usize = for (sites, 0..) |*site, si| {
                if (site.leaf_pages.contains(bundle_dir)) break si;
            } else continue; // the bundle's page was skipped in every language (draft, future, expired)
            const owner_page = &sites[owner].pages[sites[owner].leaf_pages.get(bundle_dir).?];
            const name = af.rel_path[bundle_dir.len + 1 ..];
            const dest = try joinUrlPath(allocator, paths.dirname(owner_page.output_path), name);
            asset = .{ .source_path = af.rel_path, .dest_path = dest, .url = try sites[0].urlFor(allocator, dest), .name = name, .hash = af.stat_hash };
            try site_assets[owner].append(allocator, asset);
            for (sites, resources) |*site, lists| {
                if (site.leaf_pages.get(bundle_dir)) |pi| try lists[pi].append(allocator, asset);
            }
        } else {
            const dest = try joinUrlPath(allocator, try slug.urlizePath(allocator, af.dir_path), af.base_name);
            asset = .{ .source_path = af.rel_path, .dest_path = dest, .url = try sites[0].urlFor(allocator, dest), .name = af.base_name, .hash = af.stat_hash };
            try site_assets[0].append(allocator, asset);
        }
        for (sites) |*site| try site.source_urls.put(allocator, af.rel_path, asset.url);
    }

    for (sites, site_assets, resources) |*site, *assets, lists| {
        site.assets = try assets.toOwnedSlice(allocator);
        for (site.pages, lists) |*page, *list| page.resources = try list.toOwnedSlice(allocator);
    }
}

/// Fill in `source_urls` (used to resolve Markdown links) and connect the
/// translations of each page.
fn linkTranslations(allocator: std.mem.Allocator, sites: []Site) !void {
    // Any page can be linked by its real path from any language...
    for (sites) |*target| {
        for (sites) |*source| {
            for (source.pages) |page| try target.source_urls.put(allocator, page.source_path, page.url);
        }
    }
    // ...and a link to "post.md" from a French page prefers "post.fr.md".
    for (sites) |*site| {
        for (site.pages) |page| try site.source_urls.put(allocator, page.translation_key, page.url);
    }
    if (sites.len < 2) return;

    const Member = struct { site: usize, page: usize };
    var groups = std.StringHashMapUnmanaged(std.ArrayList(Member)).empty;
    for (sites, 0..) |*site, si| {
        for (site.pages, 0..) |page, pi| {
            const gop = try groups.getOrPut(allocator, page.translation_key);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(allocator, .{ .site = si, .page = pi });
        }
    }
    var it = groups.valueIterator();
    while (it.next()) |members| {
        if (members.items.len < 2) continue;
        for (members.items) |self_ref| {
            const list = try allocator.alloc(Translation, members.items.len - 1);
            var n: usize = 0;
            for (members.items) |other| {
                if (other.site == self_ref.site) continue;
                const page = &sites[other.site].pages[other.page];
                list[n] = .{ .lang = sites[other.site].lang.code, .name = sites[other.site].lang.name, .title = page.title, .url = page.url };
                n += 1;
            }
            sites[self_ref.site].pages[self_ref.page].translations = list[0..n];
        }
    }
}

/// The outermost leaf bundle directory containing `dir_path`, so nested
/// `index.md` files stay resources of the outer bundle.
fn outermostLeafDir(dir_path: []const u8, leaf_dirs: *const std.StringHashMapUnmanaged(void)) ?[]const u8 {
    var cur = dir_path;
    var found: ?[]const u8 = null;
    while (cur.len > 0) : (cur = paths.dirname(cur)) {
        if (leaf_dirs.getKey(cur)) |key| found = key;
    }
    return found;
}

fn organizeSite(allocator: std.mem.Allocator, io: std.Io, workers: *pool_mod.Pool, site: *Site) !void {
    // Initialize configured taxonomies
    var cfg_tax_it = site.config.taxonomies.iterator();
    while (cfg_tax_it.next()) |te| {
        const plural = te.key_ptr.*;
        const url_path = try joinUrlPath(allocator, site.lang.prefix, try slug.urlizePath(allocator, plural));
        try site.taxonomies.put(allocator, plural, .{
            .plural = plural,
            .singular = te.value_ptr.*,
            .url_path = url_path,
            .url = try site.urlFor(allocator, try std.fmt.allocPrint(allocator, "{s}/", .{url_path})),
        });
    }

    var regular: std.ArrayList(usize) = .empty;

    for (site.pages, 0..) |*page, idx| {
        switch (page.kind) {
            .home => site.home_page = idx,
            .section => {
                const sec = try ensureSection(allocator, site, page.section_path);
                sec.index_page = idx;
                sec.title = page.title;
                sec.weight = page.weight;
                sec.url = page.url;
            },
            .page => {
                try regular.append(allocator, idx);
                // Add to the immediate section and every ancestor section
                var cur_sec = page.section_path;
                while (cur_sec.len > 0) : (cur_sec = paths.dirname(cur_sec)) {
                    const sec = try ensureSection(allocator, site, cur_sec);
                    try sec.pages.append(allocator, idx);
                }
            },
        }
    }

    // Sort regular pages: weight asc (if specified), then date desc, then title asc.
    // Every listing uses this same order, so it is computed once and the other
    // lists are ordered by each page's rank (a dense integer array).
    try sortPageIndices(allocator, regular.items, site.pages);
    site.regular_pages = try regular.toOwnedSlice(allocator);
    const rank = try allocator.alloc(u32, site.pages.len);
    defer allocator.free(rank);
    @memset(rank, 0);
    for (site.regular_pages, 0..) |pi, position| rank[pi] = @intCast(position);

    // Sections in navigation order: weight, then path (never filesystem order)
    const SectionOrder = struct {
        sections: []const Section,
        pub fn lessThan(ctx: @This(), a: usize, b: usize) bool {
            const sa = ctx.sections[a];
            const sb = ctx.sections[b];
            if (sa.weight != sb.weight) return sa.weight < sb.weight;
            return std.mem.order(u8, sa.path, sb.path) == .lt;
        }
    };
    site.sections.sortUnstable(SectionOrder{ .sections = site.sections.values() });

    var sec_it = site.sections.iterator();
    while (sec_it.next()) |entry| {
        const sec = entry.value_ptr;
        sorting.sort(usize, sec.pages.items, rank, struct {
            fn lessThan(r: []const u32, a: usize, b: usize) bool {
                return r[a] < r[b];
            }
        }.lessThan);
        const parent = paths.dirname(sec.path);
        if (parent.len > 0) {
            if (site.sections.getPtr(parent)) |psec| try psec.subsections.append(allocator, sec.path);
        }

        // prev/next among pages that live directly in this section
        var prev: ?usize = null;
        for (sec.pages.items) |pi| {
            if (!std.mem.eql(u8, site.pages[pi].section_path, sec.path)) continue;
            if (prev) |pv| {
                site.pages[pi].prev_in_section = pv;
                site.pages[pv].next_in_section = pi;
            }
            prev = pi;
        }
    }

    // Index taxonomies in sorted page order
    for (site.regular_pages) |pi| {
        const page = &site.pages[pi];
        var refs: std.ArrayList(TermRef) = .empty;
        var ptit = page.taxonomies.iterator();
        while (ptit.next()) |entry| {
            const tax_index = site.taxonomies.getIndex(entry.key_ptr.*) orelse continue;
            const tax = &site.taxonomies.values()[tax_index];
            for (entry.value_ptr.*) |raw_term| {
                const tslug = try slug.slugify(allocator, raw_term);
                const gop = try tax.terms.getOrPut(allocator, tslug);
                if (!gop.found_existing) {
                    gop.value_ptr.* = .{
                        .name = raw_term,
                        .slug = tslug,
                        .url = try site.urlFor(allocator, try std.fmt.allocPrint(allocator, "{s}/{s}/", .{ tax.url_path, tslug })),
                    };
                }
                // A page listing the same term twice ("Zig", "zig") counts once.
                const term_pages = &gop.value_ptr.pages;
                if (term_pages.items.len == 0 or term_pages.items[term_pages.items.len - 1] != pi) {
                    try term_pages.append(allocator, pi);
                    try refs.append(allocator, .{ .taxonomy = tax_index, .term = gop.index });
                }
            }
        }
        page.term_refs = try refs.toOwnedSlice(allocator);
    }

    // Terms alphabetically, so tag clouds and taxonomy pages are stable. Sorting
    // moves terms around, so the pages' term references are remapped afterwards.
    const TermOrder = struct {
        terms: []const TaxonomyTerm,
        pub fn lessThan(ctx: @This(), a: usize, b: usize) bool {
            const order = std.ascii.orderIgnoreCase(ctx.terms[a].name, ctx.terms[b].name);
            if (order != .eq) return order == .lt;
            return std.mem.order(u8, ctx.terms[a].slug, ctx.terms[b].slug) == .lt;
        }
    };
    const remaps = try allocator.alloc([]usize, site.taxonomies.count());
    for (site.taxonomies.values(), remaps) |*tax, *remap| {
        const old_keys = try allocator.dupe([]const u8, tax.terms.keys());
        tax.terms.sortUnstable(TermOrder{ .terms = tax.terms.values() });
        remap.* = try allocator.alloc(usize, old_keys.len);
        for (old_keys, remap.*) |key, *new_index| new_index.* = tax.terms.getIndex(key).?;
    }
    for (site.regular_pages) |pi| {
        for (@constCast(site.pages[pi].term_refs)) |*ref| ref.term = remaps[ref.taxonomy][ref.term];
    }

    // Related pages via the taxonomy inverted index, one page per task.
    var related_ctx = RelatedCtx{ .site = site, .section_ids = try allocator.alloc(u32, site.pages.len) };
    for (site.pages, related_ctx.section_ids) |p, *id| {
        id.* = if (site.sections.getIndex(p.section)) |idx| @intCast(idx + 1) else 0;
    }
    workers.run(io, site.regular_pages.len, &related_ctx, RelatedCtx.task);
}

/// Scores the pages that share taxonomy terms with one page and keeps the best few.
const RelatedCtx = struct {
    site: *Site,
    /// Dense section ids: the scoring loop compares integers instead of chasing
    /// strings through the (much larger, cache-unfriendly) page array.
    section_ids: []u32,

    const max_related = 5;

    fn task(self: *const RelatedCtx, index: usize, worker: *pool_mod.Worker) void {
        const site = self.site;
        const pi = site.regular_pages[index];
        const page = &site.pages[pi];
        if (page.term_refs.len == 0) return;

        // Scores live in a dense array; `touched` remembers which entries to read back.
        const scratch = worker.scratch.allocator();
        const scores = scratch.alloc(u32, site.pages.len) catch return;
        @memset(scores, 0);
        var touched: std.ArrayList(usize) = .empty;

        for (page.term_refs) |ref| {
            const term_entry = site.taxonomies.values()[ref.taxonomy].terms.values()[ref.term];
            // Cap huge catch-all terms at 200 neighbours to keep scaling linear
            const limit = @min(term_entry.pages.items.len, 200);
            for (term_entry.pages.items[0..limit]) |other_idx| {
                if (other_idx == pi) continue;
                if (scores[other_idx] == 0) {
                    touched.append(scratch, other_idx) catch return;
                    const same_sec = self.section_ids[pi] != 0 and self.section_ids[pi] == self.section_ids[other_idx];
                    scores[other_idx] = @intFromBool(same_sec);
                }
                scores[other_idx] += 4;
            }
        }

        // Keep the best `max_related`: higher score first, then lower page index.
        var best: [max_related]usize = undefined;
        var best_len: usize = 0;
        for (touched.items) |cand| {
            var pos = best_len;
            while (pos > 0) : (pos -= 1) {
                const other = best[pos - 1];
                const better = scores[cand] > scores[other] or (scores[cand] == scores[other] and cand < other);
                if (!better) break;
            }
            if (pos >= max_related) continue;
            var k = @min(best_len, max_related - 1);
            while (k > pos) : (k -= 1) best[k] = best[k - 1];
            best[pos] = cand;
            if (best_len < max_related) best_len += 1;
        }
        if (best_len > 0) page.related = worker.keep.allocator().dupe(usize, best[0..best_len]) catch return;
    }
};

fn ensureSection(allocator: std.mem.Allocator, site: *Site, sec_path: []const u8) !*Section {
    const gop = try site.sections.getOrPut(allocator, sec_path);
    if (!gop.found_existing) {
        const url_path = try joinUrlPath(allocator, site.lang.prefix, try slug.urlizePath(allocator, sec_path));
        gop.value_ptr.* = .{
            .path = sec_path,
            .url_path = url_path,
            .title = try humanizeName(allocator, paths.basename(sec_path)),
            .url = try site.urlFor(allocator, try std.fmt.allocPrint(allocator, "{s}/", .{url_path})),
        };
    }
    return gop.value_ptr;
}

/// Sort page indices in listing order. Compact keys keep the comparator off the
/// large `Page` structs except to break exact ties.
fn sortPageIndices(allocator: std.mem.Allocator, indices: []usize, pages: []const Page) !void {
    const Key = struct { weight: i64, epoch: i64, dated: bool, idx: usize };
    const keys = try allocator.alloc(Key, indices.len);
    defer allocator.free(keys);
    for (indices, keys) |pi, *key| {
        const p = &pages[pi];
        key.* = .{
            .weight = if (p.has_weight) p.weight else std.math.maxInt(i64),
            .epoch = if (p.date) |d| d.toEpochSeconds() else 0,
            .dated = p.date != null,
            .idx = pi,
        };
    }
    sorting.sort(Key, keys, pages, struct {
        fn lessThan(all: []const Page, a: Key, b: Key) bool {
            if (a.weight != b.weight) return a.weight < b.weight;
            if (a.dated != b.dated) return a.dated; // dated pages before undated ones
            if (a.epoch != b.epoch) return a.epoch > b.epoch; // newest first
            const by_title = std.ascii.orderIgnoreCase(all[a.idx].title, all[b.idx].title);
            if (by_title != .eq) return by_title == .lt;
            // Final tie-break keeps output identical across machines and filesystems.
            return std.mem.order(u8, all[a.idx].source_path, all[b.idx].source_path) == .lt;
        }
    }.lessThan);
    for (keys, indices) |key, *slot| slot.* = key.idx;
}

fn firstSegment(path: []const u8) []const u8 {
    if (path.len == 0) return "";
    if (std.mem.indexOfScalar(u8, path, '/')) |idx| return path[0..idx];
    return path;
}

/// First level-1 ATX heading outside of fenced code blocks.
fn findFirstH1(body: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, body, '\n');
    var fence: ?u8 = null;
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.startsWith(u8, line, "```") or std.mem.startsWith(u8, line, "~~~")) {
            if (fence == null) fence = line[0] else if (fence.? == line[0]) fence = null;
            continue;
        }
        if (fence != null) continue;
        if (std.mem.startsWith(u8, line, "# ")) {
            const rest = std.mem.trim(u8, line[2..], " \t#");
            if (rest.len > 0) return rest;
        }
    }
    return null;
}

pub fn humanizeName(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var cap = true;
    for (raw) |ch| {
        if (ch == '-' or ch == '_' or ch == '/') {
            try out.append(allocator, ' ');
            cap = true;
        } else if (cap) {
            try out.append(allocator, std.ascii.toUpper(ch));
            cap = false;
        } else {
            try out.append(allocator, ch);
        }
    }
    return out.toOwnedSlice(allocator);
}

test "first H1 ignores headings inside code fences" {
    try std.testing.expectEqualStrings("Real Title", findFirstH1("```sh\n# not a title\n```\n\n# Real Title\n").?);
    try std.testing.expect(findFirstH1("```sh\n# only a comment\n```\n") == null);
}

test "url paths cannot escape the output directory" {
    const gpa = std.testing.allocator;
    const ok = (try cleanUrlPath(gpa, "/old//posts/./first/")).?;
    defer gpa.free(ok);
    try std.testing.expectEqualStrings("old/posts/first", ok);
    try std.testing.expect((try cleanUrlPath(gpa, "../../etc/passwd")) == null);
    try std.testing.expect((try cleanUrlPath(gpa, "a/../../b")) == null);
}
