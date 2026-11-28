const std = @import("std");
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

const Value = value_mod.Value;
const Date = value_mod.Date;

pub const PageKind = enum { home, section, page };

pub const BundleAsset = struct {
    source_path: []const u8, // relative to content/
    dest_path: []const u8, // relative to output dir
    hash: u64,
};

pub const StaticFile = struct {
    abs_root: []const u8, // root dir (static/ or themes/<name>/static/)
    rel_path: []const u8, // relative path inside static dir
    hash: u64,
};

pub const Page = struct {
    kind: PageKind,
    source_path: []const u8, // relative to content/
    section: []const u8, // top-level section ("blog", "docs", "")
    section_path: []const u8, // full section path ("docs/guides", "blog", "")
    title: []const u8,
    slug: []const u8,
    url: []const u8, // e.g. "/blog/hello/" or "/"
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
    bundle_assets: []const BundleAsset = &.{},

    // Populated during markdown rendering pass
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

    pub fn toSummaryValue(self: *const Page, allocator: std.mem.Allocator) !Value {
        var map = Value.emptyMap();
        try map.put(allocator, "title", .{ .string = self.title });
        try map.put(allocator, "slug", .{ .string = self.slug });
        try map.put(allocator, "url", .{ .string = self.url });
        try map.put(allocator, "section", .{ .string = self.section });
        try map.put(allocator, "section_path", .{ .string = self.section_path });
        try map.put(allocator, "description", .{ .string = self.description });
        try map.put(allocator, "summary", .{ .safe_string = self.summary_override orelse self.summary_html });
        try map.put(allocator, "word_count", .{ .int_val = @intCast(self.word_count) });
        try map.put(allocator, "reading_time", .{ .int_val = @intCast(self.reading_time) });
        try map.put(allocator, "weight", .{ .int_val = self.weight });
        try map.put(allocator, "draft", .{ .bool_val = self.draft });
        if (self.date) |d| try map.put(allocator, "date", .{ .date = d });
        if (self.lastmod) |lm| try map.put(allocator, "lastmod", .{ .date = lm });
        try map.put(allocator, "params", .{ .map = self.params });

        // Expose taxonomy lists directly (e.g. page.tags, page.categories, custom taxonomies)
        var tit = self.taxonomies.iterator();
        while (tit.next()) |entry| {
            var tlist = Value.emptyList();
            for (entry.value_ptr.*) |term| try tlist.list.append(allocator, .{ .string = term });
            try map.put(allocator, entry.key_ptr.*, tlist);
        }
        return map;
    }

    pub fn toFullValue(self: *const Page, allocator: std.mem.Allocator, all_pages: []const Page) !Value {
        var map = try self.toSummaryValue(allocator);
        try map.put(allocator, "content", .{ .safe_string = self.html });
        try map.put(allocator, "plain", .{ .string = self.plain_text });

        var toc_list = Value.emptyList();
        for (self.toc) |entry| {
            var tm = Value.emptyMap();
            try tm.put(allocator, "level", .{ .int_val = entry.level });
            try tm.put(allocator, "id", .{ .string = entry.id });
            try tm.put(allocator, "text", .{ .string = entry.text });
            try toc_list.list.append(allocator, tm);
        }
        try map.put(allocator, "toc", toc_list);

        if (self.prev_in_section) |pi| {
            var pm = Value.emptyMap();
            try pm.put(allocator, "title", .{ .string = all_pages[pi].title });
            try pm.put(allocator, "url", .{ .string = all_pages[pi].url });
            try map.put(allocator, "prev", pm);
        }
        if (self.next_in_section) |ni| {
            var nm = Value.emptyMap();
            try nm.put(allocator, "title", .{ .string = all_pages[ni].title });
            try nm.put(allocator, "url", .{ .string = all_pages[ni].url });
            try map.put(allocator, "next", nm);
        }

        var rel_list = Value.emptyList();
        for (self.related) |ri| {
            var rm = Value.emptyMap();
            try rm.put(allocator, "title", .{ .string = all_pages[ri].title });
            try rm.put(allocator, "url", .{ .string = all_pages[ri].url });
            try rm.put(allocator, "section", .{ .string = all_pages[ri].section });
            if (all_pages[ri].date) |d| try rm.put(allocator, "date", .{ .date = d });
            try rel_list.list.append(allocator, rm);
        }
        try map.put(allocator, "related", rel_list);

        return map;
    }
};

pub const Section = struct {
    path: []const u8, // e.g. "blog" or "docs/guides"
    title: []const u8,
    url: []const u8,
    index_page: ?usize = null,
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
    structure_hash: u64 = 0,

    pub fn buildSiteValue(self: *const Site, allocator: std.mem.Allocator) !Value {
        var site_map = try self.config.toValue(allocator);
        try site_map.put(allocator, "data", self.data);

        // site.pages (regular published pages, sorted)
        var pages_list = Value.emptyList();
        for (self.regular_pages) |pi| {
            try pages_list.list.append(allocator, try self.pages[pi].toSummaryValue(allocator));
        }
        try site_map.put(allocator, "pages", pages_list);

        // site.sections (list of top-level sections)
        var sections_list = Value.emptyList();
        var sit = self.sections.iterator();
        while (sit.next()) |entry| {
            const sec = entry.value_ptr.*;
            if (std.mem.indexOfScalar(u8, sec.path, '/') != null) continue;
            var sm = Value.emptyMap();
            try sm.put(allocator, "name", .{ .string = sec.path });
            try sm.put(allocator, "title", .{ .string = sec.title });
            try sm.put(allocator, "url", .{ .string = sec.url });
            try sm.put(allocator, "count", .{ .int_val = @intCast(sec.pages.items.len) });
            try sections_list.list.append(allocator, sm);
        }
        try site_map.put(allocator, "sections", sections_list);

        // site.taxonomies.<plural> -> list of { name, slug, url, count }
        var tax_map = Value.emptyMap();
        var tit = self.taxonomies.iterator();
        while (tit.next()) |entry| {
            var terms_list = Value.emptyList();
            var term_it = entry.value_ptr.terms.iterator();
            while (term_it.next()) |te| {
                var tm = Value.emptyMap();
                try tm.put(allocator, "name", .{ .string = te.value_ptr.name });
                try tm.put(allocator, "slug", .{ .string = te.value_ptr.slug });
                try tm.put(allocator, "url", .{ .string = te.value_ptr.url });
                try tm.put(allocator, "count", .{ .int_val = @intCast(te.value_ptr.pages.items.len) });
                try terms_list.list.append(allocator, tm);
            }
            try tax_map.put(allocator, entry.key_ptr.*, terms_list);
        }
        try site_map.put(allocator, "taxonomies", tax_map);

        return site_map;
    }
};

pub const LoadOptions = struct {
    build_drafts: bool = false,
    build_future: bool = false,
};

pub fn loadSite(
    allocator: std.mem.Allocator,
    io: std.Io,
    site_root: []const u8,
    config: Config,
    opts: LoadOptions,
    diagnostics: *Diagnostics,
) !Site {
    var site = Site{ .config = config };

    // 1. Load data/ files (.toml, .yaml, .yml, .json)
    const data_res = try loadDataDir(allocator, io, site_root, diagnostics);
    site.data = data_res.value;
    site.data_hash = data_res.hash;

    // 2. Load static/ files (theme static first, site static overrides)
    site.static_files = try scanStaticFiles(allocator, io, site_root, config.theme);

    // 3. Scan content/ directory
    const today = Date.nowUtc(io);
    try scanContent(allocator, io, site_root, &site, opts, today, diagnostics);

    // 4. Organize sections, taxonomies, prev/next, related pages
    try organizeSite(allocator, &site);

    return site;
}

const DataLoadResult = struct {
    value: Value,
    hash: u64,
};

fn loadDataDir(allocator: std.mem.Allocator, io: std.Io, site_root: []const u8, diagnostics: *Diagnostics) !DataLoadResult {
    var root_val = Value.emptyMap();
    var hasher = std.hash.Wyhash.init(0);

    const data_path = try std.fs.path.join(allocator, &.{ site_root, "data" });
    var dir = fsutil.openDirPath(io, data_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return .{ .value = root_val, .hash = 0 },
        else => |e| return e,
    };
    defer dir.close(io);

    var walker = try dir.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory) continue;
        const rel = try paths.toUrlPath(allocator, entry.path);
        if (paths.hasAnyHiddenSegment(rel)) continue;
        const ext = std.fs.path.extension(rel);
        const is_toml = std.ascii.eqlIgnoreCase(ext, ".toml");
        const is_yaml = std.ascii.eqlIgnoreCase(ext, ".yaml") or std.ascii.eqlIgnoreCase(ext, ".yml");
        const is_json = std.ascii.eqlIgnoreCase(ext, ".json");
        if (!is_toml and !is_yaml and !is_json) continue;

        const raw = try fsutil.readFileAlloc(dir, io, entry.path, allocator, 8 * 1024 * 1024);
        hasher.update(rel);
        hasher.update(&.{0});
        hasher.update(raw);
        hasher.update(&.{0});

        var err_info: value_mod.ParseErrorInfo = .{};
        const parsed: Value = if (is_toml)
            toml.parse(allocator, raw, &err_info) catch |e| {
                try diagnostics.errAt("data-parse", rel, err_info.line, err_info.column, err_info.message);
                return e;
            }
        else if (is_yaml)
            yaml.parse(allocator, raw, &err_info) catch |e| {
                try diagnostics.errAt("data-parse", rel, err_info.line, err_info.column, err_info.message);
                return e;
            }
        else
            json_value.parse(allocator, raw) catch |e| {
                try diagnostics.err("data-parse", rel, null, "Invalid JSON data file");
                return e;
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

    var out: std.ArrayList(StaticFile) = .empty;
    var it = files.iterator();
    while (it.next()) |entry| {
        try out.append(allocator, entry.value_ptr.*);
    }
    return out.toOwnedSlice(allocator);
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
            .hash = hashFileStat(rel, stat),
        });
    }
}

fn hashFileStat(rel: []const u8, stat: std.Io.File.Stat) u64 {
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(rel);
    var sbuf: [8]u8 = undefined;
    var tbuf: [16]u8 = undefined;
    std.mem.writeInt(u64, &sbuf, stat.size, .little);
    std.mem.writeInt(i128, &tbuf, @intCast(stat.mtime.nanoseconds), .little);
    hasher.update(&sbuf);
    hasher.update(&tbuf);
    return hasher.final();
}

const RawFile = struct {
    rel_path: []const u8,
    dir_path: []const u8,
    base_name: []const u8,
    stat: std.Io.File.Stat,
};

fn scanContent(
    allocator: std.mem.Allocator,
    io: std.Io,
    site_root: []const u8,
    site: *Site,
    opts: LoadOptions,
    today: Date,
    diagnostics: *Diagnostics,
) !void {
    const content_path = try std.fs.path.join(allocator, &.{ site_root, "content" });
    var content_dir = fsutil.openDirPath(io, content_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return,
        else => |e| return e,
    };
    defer content_dir.close(io);

    var md_files: std.ArrayList(RawFile) = .empty;
    var asset_files: std.ArrayList(RawFile) = .empty;
    var leaf_bundle_dirs = std.StringHashMapUnmanaged(void).empty;

    var walker = try content_dir.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory) continue;
        const rel = try paths.toUrlPath(allocator, entry.path);
        if (paths.hasAnyHiddenSegment(rel)) continue;
        const stat = try content_dir.statFile(io, entry.path, .{});
        const dir_p = paths.dirname(rel);
        const base = paths.basename(rel);
        if (std.ascii.eqlIgnoreCase(std.fs.path.extension(rel), ".md")) {
            if (std.ascii.eqlIgnoreCase(base, "index.md") and dir_p.len > 0) {
                try leaf_bundle_dirs.put(allocator, dir_p, {});
            }
            try md_files.append(allocator, .{ .rel_path = rel, .dir_path = dir_p, .base_name = base, .stat = stat });
        } else {
            try asset_files.append(allocator, .{ .rel_path = rel, .dir_path = dir_p, .base_name = base, .stat = stat });
        }
    }

    // Group non-markdown assets by directory for leaf/branch bundle colocation
    var dir_assets = std.StringHashMapUnmanaged(std.ArrayList(RawFile)).empty;
    for (asset_files.items) |af| {
        const gop = try dir_assets.getOrPut(allocator, af.dir_path);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(allocator, af);
    }

    var pages: std.ArrayList(Page) = .empty;

    for (md_files.items) |mf| {
        // Ignore markdown files nested inside a leaf bundle directory (except the leaf's index.md itself)
        if (!std.ascii.eqlIgnoreCase(mf.base_name, "index.md") and isInsideLeafBundle(mf.dir_path, &leaf_bundle_dirs)) {
            continue;
        }

        const source = try fsutil.readFileAlloc(content_dir, io, mf.rel_path, allocator, 32 * 1024 * 1024);
        var fm_err: value_mod.ParseErrorInfo = .{};
        const fm = frontmatter.extract(allocator, source, &fm_err) catch |e| {
            try diagnostics.errAt("frontmatter-parse", mf.rel_path, fm_err.line, fm_err.column, fm_err.message);
            return e;
        };

        const is_branch = std.ascii.eqlIgnoreCase(mf.base_name, "_index.md");
        const is_leaf = std.ascii.eqlIgnoreCase(mf.base_name, "index.md") and mf.dir_path.len > 0;
        const is_home = (is_branch or std.ascii.eqlIgnoreCase(mf.base_name, "index.md")) and mf.dir_path.len == 0;

        const kind: PageKind = if (is_home) .home else if (is_branch) .section else .page;

        const draft = if (fm.data.get("draft")) |v| v.asBool() orelse false else false;
        if (draft and !opts.build_drafts) continue;

        const date = if (fm.data.get("date")) |v| v.asDate() else null;
        if (!opts.build_future) {
            if (date) |d| {
                if (d.compare(today) == .gt) continue;
            }
        }
        const lastmod = if (fm.data.get("lastmod")) |v| v.asDate() else date;

        // Compute section & URL
        var section_path: []const u8 = "";
        var top_section: []const u8 = "";
        var page_slug: []const u8 = "";
        var url: []const u8 = "/";
        var output_path: []const u8 = "index.html";

        if (kind == .home) {
            url = "/";
            output_path = "index.html";
        } else if (kind == .section) {
            section_path = mf.dir_path;
            top_section = firstSegment(section_path);
            page_slug = try slug.slugify(allocator, paths.basename(section_path));
            url = try std.fmt.allocPrint(allocator, "/{s}/", .{section_path});
            output_path = try std.fmt.allocPrint(allocator, "{s}/index.html", .{section_path});
        } else if (is_leaf) {
            // content/blog/my-post/index.md -> section_path = "blog", slug = "my-post"
            section_path = paths.dirname(mf.dir_path);
            top_section = firstSegment(section_path);
            const raw_slug = if (fm.data.get("slug")) |v| v.asString() else null;
            page_slug = try slug.slugify(allocator, raw_slug orelse paths.basename(mf.dir_path));
            if (section_path.len > 0) {
                url = try std.fmt.allocPrint(allocator, "/{s}/{s}/", .{ section_path, page_slug });
                output_path = try std.fmt.allocPrint(allocator, "{s}/{s}/index.html", .{ section_path, page_slug });
            } else {
                url = try std.fmt.allocPrint(allocator, "/{s}/", .{page_slug});
                output_path = try std.fmt.allocPrint(allocator, "{s}/index.html", .{page_slug});
            }
        } else {
            // Standalone file: content/blog/hello.md -> /blog/hello/
            section_path = mf.dir_path;
            top_section = firstSegment(section_path);
            const stem = std.fs.path.stem(mf.base_name);
            const raw_slug = if (fm.data.get("slug")) |v| v.asString() else null;
            page_slug = try slug.slugify(allocator, raw_slug orelse stem);
            if (section_path.len > 0) {
                url = try std.fmt.allocPrint(allocator, "/{s}/{s}/", .{ section_path, page_slug });
                output_path = try std.fmt.allocPrint(allocator, "{s}/{s}/index.html", .{ section_path, page_slug });
            } else {
                url = try std.fmt.allocPrint(allocator, "/{s}/", .{page_slug});
                output_path = try std.fmt.allocPrint(allocator, "{s}/index.html", .{page_slug});
            }
        }

        // Frontmatter `url` override
        if (fm.data.get("url")) |uv| {
            if (uv.asString()) |custom_url| {
                if (custom_url.len > 0) {
                    const trimmed = std.mem.trim(u8, custom_url, "/");
                    if (trimmed.len == 0) {
                        url = "/";
                        output_path = "index.html";
                    } else if (std.mem.endsWith(u8, trimmed, ".html")) {
                        url = try std.fmt.allocPrint(allocator, "/{s}", .{trimmed});
                        output_path = try allocator.dupe(u8, trimmed);
                    } else {
                        url = try std.fmt.allocPrint(allocator, "/{s}/", .{trimmed});
                        output_path = try std.fmt.allocPrint(allocator, "{s}/index.html", .{trimmed});
                    }
                }
            }
        }

        // Title fallback chain: frontmatter.title -> first # heading -> humanized slug/section
        const title = blk: {
            if (fm.data.get("title")) |tv| {
                if (tv.asString()) |s| if (s.len > 0) break :blk s;
            }
            if (findFirstH1(fm.body)) |h1| break :blk try allocator.dupe(u8, h1);
            if (kind == .home) break :blk site.config.title;
            break :blk try humanizeName(allocator, if (page_slug.len > 0) page_slug else paths.basename(mf.dir_path));
        };

        const description = if (fm.data.get("description")) |v| v.asString() orelse "" else "";
        const summary_override = if (fm.data.get("summary")) |v| v.asString() else null;
        const weight_val = if (fm.data.get("weight")) |v| v.asInt() else null;
        const layout_override = if (fm.data.get("layout")) |v| v.asString() else null;
        const type_override = if (fm.data.get("type")) |v| v.asString() else null;

        var aliases: std.ArrayList([]const u8) = .empty;
        if (fm.data.get("aliases")) |av| {
            if (av.asList()) |alist| {
                for (alist) |item| {
                    if (item.asString()) |s| if (s.len > 0) try aliases.append(allocator, s);
                }
            } else if (av.asString()) |s| {
                if (s.len > 0) try aliases.append(allocator, s);
            }
        }

        // Extract taxonomies configured in site.config.taxonomies
        var page_tax: std.StringArrayHashMapUnmanaged([]const []const u8) = .empty;
        var tax_it = site.config.taxonomies.iterator();
        while (tax_it.next()) |tentry| {
            const plural = tentry.key_ptr.*;
            var terms: std.ArrayList([]const u8) = .empty;
            if (fm.data.get(plural)) |tv| {
                if (tv.asList()) |tlist| {
                    for (tlist) |item| {
                        if (item.asString()) |s| {
                            const cleaned = std.mem.trim(u8, s, " \t\r\n");
                            if (cleaned.len > 0) try terms.append(allocator, cleaned);
                        }
                    }
                } else if (tv.asString()) |s| {
                    const cleaned = std.mem.trim(u8, s, " \t\r\n");
                    if (cleaned.len > 0) try terms.append(allocator, cleaned);
                }
            }
            if (terms.items.len > 0) {
                try page_tax.put(allocator, plural, try terms.toOwnedSlice(allocator));
            }
        }

        // Build params map (include explicit [params] table AND extra frontmatter keys)
        var params_map: value_mod.Map = .empty;
        if (fm.data == .map) {
            var fit = fm.data.map.iterator();
            while (fit.next()) |fe| {
                if (std.mem.eql(u8, fe.key_ptr.*, "params")) continue;
                try params_map.put(allocator, fe.key_ptr.*, fe.value_ptr.*);
            }
            if (fm.data.get("params")) |pv| {
                if (pv.asMap()) |pm| {
                    var pit = pm.iterator();
                    while (pit.next()) |pe| {
                        try params_map.put(allocator, pe.key_ptr.*, pe.value_ptr.*);
                    }
                }
            }
        }

        // Collect colocated bundle assets for leaf bundles (including subdirectories inside the leaf bundle)
        // or direct sibling assets for branch bundles
        var bundle_assets: std.ArrayList(BundleAsset) = .empty;
        const page_out_dir = paths.dirname(output_path);
        if (is_leaf) {
            const prefix = try std.fmt.allocPrint(allocator, "{s}/", .{mf.dir_path});
            for (asset_files.items) |af| {
                if (std.mem.startsWith(u8, af.rel_path, prefix)) {
                    const sub_rel = af.rel_path[prefix.len..];
                    const dest = if (page_out_dir.len > 0)
                        try std.fmt.allocPrint(allocator, "{s}/{s}", .{ page_out_dir, sub_rel })
                    else
                        try allocator.dupe(u8, sub_rel);
                    try bundle_assets.append(allocator, .{
                        .source_path = af.rel_path,
                        .dest_path = dest,
                        .hash = hashFileStat(af.rel_path, af.stat),
                    });
                }
            }
        } else if (is_branch or is_home) {
            if (dir_assets.get(mf.dir_path)) |list| {
                for (list.items) |af| {
                    const dest = if (page_out_dir.len > 0)
                        try std.fmt.allocPrint(allocator, "{s}/{s}", .{ page_out_dir, af.base_name })
                    else
                        try allocator.dupe(u8, af.base_name);
                    try bundle_assets.append(allocator, .{
                        .source_path = af.rel_path,
                        .dest_path = dest,
                        .hash = hashFileStat(af.rel_path, af.stat),
                    });
                }
            }
        }

        try pages.append(allocator, .{
            .kind = kind,
            .source_path = mf.rel_path,
            .section = top_section,
            .section_path = section_path,
            .title = title,
            .slug = page_slug,
            .url = url,
            .output_path = output_path,
            .date = date,
            .lastmod = lastmod,
            .draft = draft,
            .description = description,
            .summary_override = summary_override,
            .weight = weight_val orelse 0,
            .has_weight = weight_val != null,
            .layout = layout_override,
            .page_type = type_override,
            .aliases = try aliases.toOwnedSlice(allocator),
            .taxonomies = page_tax,
            .params = params_map,
            .raw_body = fm.body,
            .content_hash = std.hash.Wyhash.hash(0, source),
            .bundle_assets = try bundle_assets.toOwnedSlice(allocator),
        });
    }

    site.pages = try pages.toOwnedSlice(allocator);
}

fn isInsideLeafBundle(dir_path: []const u8, leaf_dirs: *const std.StringHashMapUnmanaged(void)) bool {
    var cur = dir_path;
    while (cur.len > 0) {
        if (leaf_dirs.contains(cur)) return true;
        cur = paths.dirname(cur);
    }
    return false;
}

fn organizeSite(allocator: std.mem.Allocator, site: *Site) !void {
    // Initialize configured taxonomies
    var cfg_tax_it = site.config.taxonomies.iterator();
    while (cfg_tax_it.next()) |te| {
        const plural = te.key_ptr.*;
        const singular = te.value_ptr.*;
        try site.taxonomies.put(allocator, plural, .{
            .plural = plural,
            .singular = singular,
            .url = try std.fmt.allocPrint(allocator, "/{s}/", .{plural}),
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
            },
            .page => {
                try regular.append(allocator, idx);
                if (page.section_path.len > 0) {
                    // Add to immediate section and any ancestor sections
                    var cur_sec = page.section_path;
                    while (cur_sec.len > 0) {
                        const sec = try ensureSection(allocator, site, cur_sec);
                        try sec.pages.append(allocator, idx);
                        const parent = paths.dirname(cur_sec);
                        if (parent.len > 0) {
                            const psec = try ensureSection(allocator, site, parent);
                            try appendUniqueStr(allocator, &psec.subsections, cur_sec);
                        }
                        cur_sec = parent;
                    }
                }
            },
        }
    }

    // Sort regular pages: weight asc (if specified), then date desc, then title asc
    sortPageIndices(regular.items, site.pages);
    site.regular_pages = try regular.toOwnedSlice(allocator);

    // Sort each section's pages and wire prev/next within each page's immediate section
    var sec_it = site.sections.iterator();
    while (sec_it.next()) |entry| {
        const sec = entry.value_ptr;
        sortPageIndices(sec.pages.items, site.pages);
    }

    // Wire prev_in_section / next_in_section using immediate section membership
    sec_it = site.sections.iterator();
    while (sec_it.next()) |entry| {
        const sec = entry.value_ptr;
        // Collect pages whose direct section_path == sec.path
        var direct: std.ArrayList(usize) = .empty;
        defer direct.deinit(allocator);
        for (sec.pages.items) |pi| {
            if (std.mem.eql(u8, site.pages[pi].section_path, sec.path)) {
                try direct.append(allocator, pi);
            }
        }
        for (direct.items, 0..) |pi, pos| {
            if (pos > 0) site.pages[pi].prev_in_section = direct.items[pos - 1];
            if (pos + 1 < direct.items.len) site.pages[pi].next_in_section = direct.items[pos + 1];
        }
    }

    // Index taxonomies in sorted page order
    for (site.regular_pages) |pi| {
        const page = &site.pages[pi];
        var ptit = page.taxonomies.iterator();
        while (ptit.next()) |entry| {
            const tax = site.taxonomies.getPtr(entry.key_ptr.*) orelse continue;
            for (entry.value_ptr.*) |raw_term| {
                const tslug = try slug.slugify(allocator, raw_term);
                const gop = try tax.terms.getOrPut(allocator, tslug);
                if (!gop.found_existing) {
                    gop.value_ptr.* = .{
                        .name = raw_term,
                        .slug = tslug,
                        .url = try std.fmt.allocPrint(allocator, "/{s}/{s}/", .{ tax.plural, tslug }),
                    };
                }
                try gop.value_ptr.pages.append(allocator, pi);
            }
        }
    }

    // Compute related pages using taxonomy inverted index (O(N * shared) instead of O(N^2))
    {
        const Score = struct { idx: usize, score: usize };
        var score_map = std.AutoHashMapUnmanaged(usize, usize).empty;
        defer score_map.deinit(allocator);
        var candidates: std.ArrayList(Score) = .empty;
        defer candidates.deinit(allocator);

        for (site.regular_pages) |pi| {
            score_map.clearRetainingCapacity();
            candidates.clearRetainingCapacity();
            const page = &site.pages[pi];

            // Accumulate +4 for every shared taxonomy term
            var ptit = page.taxonomies.iterator();
            while (ptit.next()) |te| {
                const tax = site.taxonomies.get(te.key_ptr.*) orelse continue;
                for (te.value_ptr.*) |raw_term| {
                    const tslug = try slug.slugify(allocator, raw_term);
                    const term_entry = tax.terms.get(tslug) orelse continue;
                    // Cap huge catch-all tags at 200 neighbors to keep scaling linear
                    const limit = @min(term_entry.pages.items.len, 200);
                    for (term_entry.pages.items[0..limit]) |other_idx| {
                        if (other_idx == pi) continue;
                        const gop = try score_map.getOrPut(allocator, other_idx);
                        if (!gop.found_existing) {
                            const same_sec: usize = if (page.section.len > 0 and std.mem.eql(u8, page.section, site.pages[other_idx].section)) 1 else 0;
                            gop.value_ptr.* = 4 + same_sec;
                        } else {
                            gop.value_ptr.* += 4;
                        }
                    }
                }
            }

            var sit = score_map.iterator();
            while (sit.next()) |se| {
                if (se.value_ptr.* >= 2) {
                    try candidates.append(allocator, .{ .idx = se.key_ptr.*, .score = se.value_ptr.* });
                }
            }

            std.mem.sort(Score, candidates.items, {}, struct {
                fn lessThan(_: void, a: Score, b: Score) bool {
                    if (a.score != b.score) return a.score > b.score;
                    return a.idx < b.idx;
                }
            }.lessThan);

            const max_rel = @min(candidates.items.len, 5);
            if (max_rel > 0) {
                const rel = try allocator.alloc(usize, max_rel);
                for (0..max_rel) |k| rel[k] = candidates.items[k].idx;
                site.pages[pi].related = rel;
            }
        }
    }

    // Compute site structure hash (used by incremental builds when nav/prev/next/taxonomies shift)
    var hasher = std.hash.Wyhash.init(0);
    for (site.regular_pages) |pi| {
        const p = &site.pages[pi];
        hasher.update(p.url);
        hasher.update(&.{0});
        hasher.update(p.title);
        hasher.update(&.{0});
        hasher.update(p.section_path);
        hasher.update(&.{0});
    }
    site.structure_hash = hasher.final();
}

fn ensureSection(allocator: std.mem.Allocator, site: *Site, sec_path: []const u8) !*Section {
    const gop = try site.sections.getOrPut(allocator, sec_path);
    if (!gop.found_existing) {
        gop.value_ptr.* = .{
            .path = sec_path,
            .title = try humanizeName(allocator, paths.basename(sec_path)),
            .url = try std.fmt.allocPrint(allocator, "/{s}/", .{sec_path}),
        };
    }
    return gop.value_ptr;
}

fn appendUniqueStr(allocator: std.mem.Allocator, list: *std.ArrayListUnmanaged([]const u8), item: []const u8) !void {
    for (list.items) |existing| if (std.mem.eql(u8, existing, item)) return;
    try list.append(allocator, item);
}

fn sortPageIndices(indices: []usize, pages: []const Page) void {
    const Ctx = struct { pages: []const Page };
    std.mem.sort(usize, indices, Ctx{ .pages = pages }, struct {
        fn lessThan(ctx: Ctx, a_idx: usize, b_idx: usize) bool {
            const a = &ctx.pages[a_idx];
            const b = &ctx.pages[b_idx];
            if (a.has_weight or b.has_weight) {
                const wa = if (a.has_weight) a.weight else std.math.maxInt(i64);
                const wb = if (b.has_weight) b.weight else std.math.maxInt(i64);
                if (wa != wb) return wa < wb;
            }
            if (a.date != null or b.date != null) {
                const da = a.date orelse return false;
                const db = b.date orelse return true;
                const ord = da.compare(db);
                if (ord != .eq) return ord == .gt; // newest first
            }
            return std.ascii.orderIgnoreCase(a.title, b.title) == .lt;
        }
    }.lessThan);
}

fn firstSegment(path: []const u8) []const u8 {
    if (path.len == 0) return "";
    if (std.mem.indexOfScalar(u8, path, '/')) |idx| return path[0..idx];
    return path;
}

fn findFirstH1(body: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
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
