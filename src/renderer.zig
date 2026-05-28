const std = @import("std");
const Config = @import("config.zig").Config;
const Diagnostics = @import("diagnostics.zig").Diagnostics;
const fsutil = @import("fsutil.zig");
const model = @import("model.zig");
const paths = @import("paths.zig");
const slug = @import("slug.zig");
const template = @import("template.zig");
const Manifest = @import("incremental.zig").Manifest;

const default_css = @embedFile("theme/style.css");
const default_search_js = @embedFile("theme/search.js");
const default_graph_js = @embedFile("theme/graph.js");
const default_highlight_js = @embedFile("theme/highlight.js");

pub const RenderSummary = struct {
    pages: usize,
    assets: usize,
    skipped: usize,
};

fn loadPageTemplate(allocator: std.mem.Allocator, io: std.Io, vault_path: []const u8, config: Config) !template.Template {
    if (template.loadTemplate(allocator, io, vault_path, config.theme_path, "page.html")) |page_template| {
        return page_template;
    }
    return .{ .raw = @embedFile("theme/page.html") };
}

pub fn render(
    allocator: std.mem.Allocator,
    io: std.Io,
    vault_path: []const u8,
    out_path: []const u8,
    config: Config,
    notes: []model.Note,
    assets: []model.Asset,
    diagnostics: *Diagnostics,
    manifest: *Manifest,
) !RenderSummary {
    _ = diagnostics;
    var vault_dir = try fsutil.openDirPath(io, vault_path, .{ .iterate = true });
    defer vault_dir.close(io);

    var out_dir = try fsutil.prepareOutputDir(io, out_path);
    defer out_dir.close(io);

    const page_template = try loadPageTemplate(allocator, io, vault_path, config);
    var valid_manifest_paths = std.StringHashMap(void).init(allocator);
    for (notes) |note| {
        if (note.published) try valid_manifest_paths.put(note.path, {});
    }
    for (assets) |asset| {
        try valid_manifest_paths.put(asset.path, {});
    }
    _ = try manifest.removeStale(allocator, io, out_dir, &valid_manifest_paths);

    var page_count: usize = 0;
    var skipped_count: usize = 0;
    var assets_copied: usize = 0;

    try writeTheme(allocator, io, vault_path, out_dir, config);
    if (config.enable_search) {
        try fsutil.writeFileCreatingParents(out_dir, io, "search.js", default_search_js);
    }
    if (config.enable_graph) {
        try fsutil.writeFileCreatingParents(out_dir, io, "graph.js", default_graph_js);
    }
    // Always write highlight.js (conditionally loaded per page)
    try fsutil.writeFileCreatingParents(out_dir, io, "highlight.js", default_highlight_js);

    for (assets) |asset| {
        if (manifest.canSkip(io, out_dir, asset.path, asset.hash, asset.path)) continue;
        if (manifest.previousOutput(asset.path)) |old_path| {
            if (!std.mem.eql(u8, old_path, asset.path)) try deleteGeneratedPath(out_dir, io, old_path);
        }
        _ = try vault_dir.updateFile(io, asset.path, out_dir, asset.path, .{});
        try manifest.update(allocator, asset.path, asset.hash, asset.path);
        assets_copied += 1;
    }

    for (notes, 0..) |*note, note_idx| {
        if (!note.published) continue;

        const out_file = try std.fmt.allocPrint(allocator, "{s}/index.html", .{note.slug});
        const page_hash = renderHash(note, notes, assets, config, page_template.raw);
        if (manifest.canSkip(io, out_dir, note.path, page_hash, out_file)) {
            skipped_count += 1;
            page_count += 1;
            continue;
        }
        if (manifest.previousOutput(note.path)) |old_path| {
            if (!std.mem.eql(u8, old_path, out_file)) try deleteGeneratedPath(out_dir, io, old_path);
        }

        const prefix = try rootPrefix(allocator, note.slug);
        const prev_note = findPrevPublished(notes, note_idx);
        const next_note = findNextPublished(notes, note_idx);
        const body = try renderNoteBody(allocator, note, notes, assets, prefix, config, prev_note, next_note);
        const page = try pageShell(allocator, page_template, config, note.title, note.description, note.slug, prefix, body, .article, note.has_math, note.has_code_blocks);
        try fsutil.writeFileCreatingParents(out_dir, io, out_file, page);
        try manifest.update(allocator, note.path, page_hash, out_file);
        page_count += 1;
    }

    const index_body = try renderIndexBody(allocator, config, notes, 0);
    const index_page = try pageShell(allocator, page_template, config, config.site_title, config.description, "", "", index_body, .website, false, false);
    try fsutil.writeFileCreatingParents(out_dir, io, "index.html", index_page);
    page_count += 1;

    // Generate additional paginated pages if notes_per_page is set
    if (config.notes_per_page > 0) {
        var published_count: usize = 0;
        for (notes) |note| {
            if (note.published) published_count += 1;
        }
        const total_pages = (published_count + config.notes_per_page - 1) / config.notes_per_page;
        var page_num: usize = 2;
        while (page_num <= total_pages) : (page_num += 1) {
            const paged_body = try renderIndexBody(allocator, config, notes, page_num - 1);
            const page_title = try std.fmt.allocPrint(allocator, "{s} - Page {d}", .{ config.site_title, page_num });
            const canonical = try std.fmt.allocPrint(allocator, "page/{d}", .{page_num});
            const prefix = try rootPrefix(allocator, canonical);
            const paged_page = try pageShell(allocator, page_template, config, page_title, config.description, canonical, prefix, paged_body, .website, false, false);
            const out_file = try std.fmt.allocPrint(allocator, "page/{d}/index.html", .{page_num});
            try fsutil.writeFileCreatingParents(out_dir, io, out_file, paged_page);
            page_count += 1;
        }
    }

    const folder_summary = try renderFolderPages(allocator, io, out_dir, page_template, config, notes);
    page_count += folder_summary;

    const tag_summary = try renderTagPages(allocator, io, out_dir, page_template, config, notes);
    page_count += tag_summary;

    if (config.enable_search) {
        try writeSearchIndex(allocator, io, out_dir, notes);
        const search_body = try renderSearchBody(allocator);
        const search_page = try pageShell(allocator, page_template, config, "Search", null, "search", "../", search_body, .website, false, false);
        try fsutil.writeFileCreatingParents(out_dir, io, "search/index.html", search_page);
        page_count += 1;
    }

    if (config.enable_graph) {
        try writeGraph(allocator, io, out_dir, notes);
        const graph_body = try renderGraphBody(allocator);
        const graph_page = try pageShell(allocator, page_template, config, "Graph", null, "graph", "../", graph_body, .website, false, false);
        try fsutil.writeFileCreatingParents(out_dir, io, "graph/index.html", graph_page);
        page_count += 1;
    }

    if (config.enable_sitemap) {
        try writeSitemap(allocator, io, out_dir, config, notes);
    }

    if (config.enable_rss) {
        try writeRssFeed(allocator, io, out_dir, config, notes, assets);
    }

    try write404Page(allocator, io, out_dir, page_template, config);
    page_count += 1;

    return .{ .pages = page_count, .assets = assets_copied, .skipped = skipped_count };
}

fn deleteGeneratedPath(out_dir: std.Io.Dir, io: std.Io, path: []const u8) !void {
    if (!isSafeGeneratedPath(path)) return;
    if (fsutil.pathExists(out_dir, io, path)) try out_dir.deleteTree(io, path);
}

fn findPrevPublished(notes: []model.Note, current_idx: usize) ?*const model.Note {
    var i: usize = current_idx;
    while (i > 0) {
        i -= 1;
        if (notes[i].published) return &notes[i];
    }
    return null;
}

fn findNextPublished(notes: []model.Note, current_idx: usize) ?*const model.Note {
    var i: usize = current_idx + 1;
    while (i < notes.len) : (i += 1) {
        if (notes[i].published) return &notes[i];
    }
    return null;
}

fn isSafeGeneratedPath(path: []const u8) bool {
    if (path.len == 0 or std.fs.path.isAbsolute(path)) return false;
    if (std.mem.eql(u8, path, fsutil.output_marker) or std.mem.eql(u8, path, ".cairn-manifest")) return false;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |segment| {
        if (segment.len == 0 or std.mem.eql(u8, segment, ".") or std.mem.eql(u8, segment, "..")) return false;
    }
    return true;
}

fn renderHash(note: *const model.Note, notes: []model.Note, assets: []model.Asset, config: Config, page_template: []const u8) u64 {
    var hasher = std.hash.Wyhash.init(0);
    hashString(&hasher, "cairn-render-v6");
    hashString(&hasher, page_template);
    hashString(&hasher, config.site_title);
    hashMaybeString(&hasher, config.base_url);
    hashString(&hasher, config.language);
    hashMaybeString(&hasher, config.description);
    hashBool(&hasher, config.enable_rss);
    hashBool(&hasher, config.enable_sitemap);
    hashBool(&hasher, config.enable_graph);
    hashBool(&hasher, config.enable_search);
    hashU64(&hasher, @intFromEnum(config.sort_by));
    hashU64(&hasher, note.content_hash);
    hashString(&hasher, note.slug);
    hashString(&hasher, note.title);
    hashMaybeString(&hasher, note.description);
    hashString(&hasher, note.folder);
    for (note.links.items) |link| {
        hashString(&hasher, link.raw);
        hashString(&hasher, link.alias);
        hashBool(&hasher, link.embed);
        if (link.resolved_note) |target_idx| {
            hashString(&hasher, notes[target_idx].slug);
            hashString(&hasher, notes[target_idx].title);
        }
        if (link.resolved_asset) |asset_idx| hashString(&hasher, assets[asset_idx].path);
    }
    for (note.asset_refs.items) |asset_ref| {
        hashString(&hasher, asset_ref.raw);
        if (asset_ref.resolved_asset) |asset_idx| hashString(&hasher, assets[asset_idx].path);
    }
    for (note.backlinks.items) |source_idx| {
        hashString(&hasher, notes[source_idx].slug);
        hashString(&hasher, notes[source_idx].title);
    }
    return hasher.final();
}

fn hashString(hasher: *std.hash.Wyhash, text: []const u8) void {
    hasher.update(text);
    hasher.update(&[_]u8{0});
}

fn hashMaybeString(hasher: *std.hash.Wyhash, value: ?[]const u8) void {
    if (value) |text| {
        hashBool(hasher, true);
        hashString(hasher, text);
    } else {
        hashBool(hasher, false);
    }
}

fn hashBool(hasher: *std.hash.Wyhash, value: bool) void {
    hasher.update(&[_]u8{if (value) 1 else 0});
}

fn hashU64(hasher: *std.hash.Wyhash, value: u64) void {
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &buf, value, .little);
    hasher.update(&buf);
}

const PageKind = enum { website, article };

fn pageShell(
    allocator: std.mem.Allocator,
    page_template: template.Template,
    config: Config,
    title: []const u8,
    description: ?[]const u8,
    canonical_path: []const u8,
    asset_prefix: []const u8,
    body: []const u8,
    kind: PageKind,
    has_math: bool,
    has_code_blocks: bool,
) ![]const u8 {
    const full_title = if (std.mem.eql(u8, title, config.site_title))
        title
    else
        try std.fmt.allocPrint(allocator, "{s} - {s}", .{ title, config.site_title });

    var head_buf: std.ArrayList(u8) = .empty;
    errdefer head_buf.deinit(allocator);
    try head_buf.ensureTotalCapacity(allocator, 512);

    if (description) |desc| {
        try head_buf.appendSlice(allocator, "<meta name=\"description\" content=\"");
        try appendHtmlAttr(&head_buf, allocator, desc);
        try head_buf.appendSlice(allocator, "\">\n");
    }
    if (config.enable_rss and config.base_url != null) {
        try head_buf.print(allocator, "<link rel=\"alternate\" type=\"application/rss+xml\" title=\"{s}\" href=\"{s}feed.xml\">\n", .{ config.site_title, asset_prefix });
    }
    if (canonicalUrl(allocator, config, canonical_path)) |url_result| {
        const url = try url_result;
        try head_buf.appendSlice(allocator, "<link rel=\"canonical\" href=\"");
        try appendHtmlAttr(&head_buf, allocator, url);
        try head_buf.appendSlice(allocator, "\">\n");
    }
    try head_buf.appendSlice(allocator, "<meta property=\"og:title\" content=\"");
    try appendHtmlAttr(&head_buf, allocator, title);
    try head_buf.appendSlice(allocator, "\">\n<meta property=\"og:type\" content=\"");
    try head_buf.appendSlice(allocator, if (kind == .article) "article" else "website");
    try head_buf.appendSlice(allocator, "\">\n");
    if (config.base_url != null and config.enable_sitemap) {
        try head_buf.print(allocator, "<link rel=\"sitemap\" type=\"application/xml\" href=\"{s}sitemap.xml\">\n", .{asset_prefix});
    }
    // Conditional script loading for math and syntax highlighting
    if (has_math) {
        try head_buf.appendSlice(allocator, "<link rel=\"stylesheet\" href=\"https://cdn.jsdelivr.net/npm/katex@0.16.11/dist/katex.min.css\" crossorigin=\"anonymous\">\n");
        try head_buf.appendSlice(allocator, "<script defer src=\"https://cdn.jsdelivr.net/npm/katex@0.16.11/dist/katex.min.js\" crossorigin=\"anonymous\"></script>\n");
        try head_buf.appendSlice(allocator, "<script defer src=\"https://cdn.jsdelivr.net/npm/katex@0.16.11/dist/contrib/auto-render.min.js\" crossorigin=\"anonymous\" onload=\"renderMathInElement(document.body,{delimiters:[{left:'$$',right:'$$',display:true},{left:'$',right:'$',display:false}]})\"></script>\n");
    }
    if (has_code_blocks) {
        try head_buf.appendSlice(allocator, "<script defer src=\"");
        try head_buf.appendSlice(allocator, asset_prefix);
        try head_buf.appendSlice(allocator, "highlight.js\"></script>\n");
    }

    var nav_buf: std.ArrayList(u8) = .empty;
    errdefer nav_buf.deinit(allocator);
    try nav_buf.ensureTotalCapacity(allocator, 256);
    try nav_buf.print(allocator, "<a href=\"{s}\">Index</a>", .{asset_prefix});
    try nav_buf.print(allocator, "<a href=\"{s}folders/\">Folders</a>", .{asset_prefix});
    try nav_buf.print(allocator, "<a href=\"{s}tags/\">Tags</a>", .{asset_prefix});
    if (config.enable_graph) try nav_buf.print(allocator, "<a href=\"{s}graph/\">Graph</a>", .{asset_prefix});
    if (config.enable_search) try nav_buf.print(allocator, "<a href=\"{s}search/\">Search</a>", .{asset_prefix});

    return page_template.render(allocator, &.{
        .{ .name = "language", .value = config.language },
        .{ .name = "title", .value = full_title },
        .{ .name = "head", .value = head_buf.items },
        .{ .name = "prefix", .value = asset_prefix },
        .{ .name = "site_title", .value = config.site_title },
        .{ .name = "nav", .value = nav_buf.items },
        .{ .name = "content", .value = body },
        .{ .name = "footer", .value = "Published with <a href=\"https://github.com/cairn-ssg/cairn\">Cairn</a>" },
    });
}

fn canonicalUrl(allocator: std.mem.Allocator, config: Config, path: []const u8) ?anyerror![]const u8 {
    const base = config.base_url orelse return null;
    const clean_base = std.mem.trimEnd(u8, base, "/");
    if (path.len == 0) return std.fmt.allocPrint(allocator, "{s}/", .{clean_base});
    return std.fmt.allocPrint(allocator, "{s}/{s}/", .{ clean_base, std.mem.trim(u8, path, "/") });
}

fn renderNoteBody(
    allocator: std.mem.Allocator,
    note: *model.Note,
    notes: []model.Note,
    assets: []model.Asset,
    prefix: []const u8,
    config: Config,
    prev_note: ?*const model.Note,
    next_note: ?*const model.Note,
) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    // Pre-allocate based on body size estimate
    try out.ensureTotalCapacity(allocator, note.body.len * 3);

    try out.appendSlice(allocator, "<div class=\"content-layout\">\n<article class=\"note\">\n");
    // Breadcrumbs
    if (note.folder.len > 0) {
        try out.appendSlice(allocator, "<nav class=\"breadcrumbs\" aria-label=\"Breadcrumb\"><a href=\"");
        try out.appendSlice(allocator, prefix);
        try out.appendSlice(allocator, "\">Home</a>");
        const folder_slug_val = try folderSlug(allocator, note.folder);
        try out.appendSlice(allocator, " <span aria-hidden=\"true\">/</span> <a href=\"");
        try out.appendSlice(allocator, prefix);
        try out.appendSlice(allocator, "folders/");
        try appendHtmlAttr(&out, allocator, folder_slug_val);
        try out.appendSlice(allocator, "/\">");
        try appendHtml(&out, allocator, note.folder);
        try out.appendSlice(allocator, "</a>");
        try out.appendSlice(allocator, " <span aria-hidden=\"true\">/</span> <span aria-current=\"page\">");
        try appendHtml(&out, allocator, note.title);
        try out.appendSlice(allocator, "</span></nav>\n");
    }
    try out.appendSlice(allocator, "<h1>");
    try appendHtml(&out, allocator, note.title);
    try out.appendSlice(allocator, "</h1>\n");
    try renderNoteMeta(&out, allocator, note, prefix, config);
    if (note.description) |desc| {
        try out.appendSlice(allocator, "<p class=\"description\">");
        try appendHtml(&out, allocator, desc);
        try out.appendSlice(allocator, "</p>\n");
    }
    try renderTags(&out, allocator, note.tags.items, prefix);
    const rendered = try renderMarkdown(allocator, note, notes, assets, prefix);
    try out.appendSlice(allocator, rendered);
    try renderBacklinks(&out, allocator, note, notes, prefix);
    // Prev/Next navigation
    if (prev_note != null or next_note != null) {
        try out.appendSlice(allocator, "<nav class=\"prev-next\" aria-label=\"Adjacent notes\">\n");
        if (prev_note) |prev| {
            try out.appendSlice(allocator, "<a class=\"prev\" href=\"");
            try out.appendSlice(allocator, prefix);
            try appendHtmlAttr(&out, allocator, prev.slug);
            try out.appendSlice(allocator, "/\"><span class=\"label\">Previous</span><span class=\"title\">");
            try appendHtml(&out, allocator, prev.title);
            try out.appendSlice(allocator, "</span></a>\n");
        } else {
            try out.appendSlice(allocator, "<span></span>\n");
        }
        if (next_note) |next| {
            try out.appendSlice(allocator, "<a class=\"next\" href=\"");
            try out.appendSlice(allocator, prefix);
            try appendHtmlAttr(&out, allocator, next.slug);
            try out.appendSlice(allocator, "/\"><span class=\"label\">Next</span><span class=\"title\">");
            try appendHtml(&out, allocator, next.title);
            try out.appendSlice(allocator, "</span></a>\n");
        } else {
            try out.appendSlice(allocator, "<span></span>\n");
        }
        try out.appendSlice(allocator, "</nav>\n");
    }
    try out.appendSlice(allocator, "</article>\n");
    const toc = try renderToc(allocator, note);
    try out.appendSlice(allocator, toc);
    try out.appendSlice(allocator, "</div>\n");
    return out.toOwnedSlice(allocator);
}

fn renderNoteMeta(out: *std.ArrayList(u8), allocator: std.mem.Allocator, note: *model.Note, prefix: []const u8, config: Config) !void {
    _ = config;
    try out.appendSlice(allocator, "<div class=\"note-meta\">");
    if (note.date) |date| {
        const date_str = try date.format(allocator);
        try out.appendSlice(allocator, "<time datetime=\"");
        try out.appendSlice(allocator, date_str);
        try out.appendSlice(allocator, "\">");
        try out.appendSlice(allocator, date_str);
        try out.appendSlice(allocator, "</time>");
    }
    if (note.folder.len > 0) {
        const folder_slug_val = try folderSlug(allocator, note.folder);
        try out.appendSlice(allocator, "<span><a href=\"");
        try out.appendSlice(allocator, prefix);
        try out.appendSlice(allocator, "folders/");
        try appendHtmlAttr(out, allocator, folder_slug_val);
        try out.appendSlice(allocator, "/\">");
        try appendHtml(out, allocator, note.folder);
        try out.appendSlice(allocator, "</a></span>");
    }
    // Reading time
    if (note.reading_time_minutes > 0) {
        try out.print(allocator, "<span class=\"reading-time\">{d} min read</span>", .{note.reading_time_minutes});
    }
    try out.appendSlice(allocator, "</div>\n");
}

fn renderIndexBody(allocator: std.mem.Allocator, config: Config, notes: []model.Note, page_offset: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, 4096);

    // Calculate pagination
    var published_count: usize = 0;
    for (notes) |note| {
        if (note.published) published_count += 1;
    }
    const per_page = if (config.notes_per_page > 0) config.notes_per_page else published_count;
    const total_pages = if (per_page > 0) (published_count + per_page - 1) / per_page else 1;
    const skip = page_offset * per_page;
    const current_page = page_offset + 1;

    // Determine prefix for this page
    const prefix: []const u8 = if (page_offset == 0) "" else "../../";

    try out.appendSlice(allocator, "<div class=\"index-grid\">\n<section class=\"listing\">\n<h1>");
    try appendHtml(&out, allocator, config.site_title);
    try out.appendSlice(allocator, "</h1>\n");
    if (config.description) |desc| {
        try out.appendSlice(allocator, "<p class=\"description\">");
        try appendHtml(&out, allocator, desc);
        try out.appendSlice(allocator, "</p>\n");
    }
    try out.appendSlice(allocator, "<ul class=\"note-list\">\n");
    var rendered: usize = 0;
    var skipped: usize = 0;
    for (notes) |note| {
        if (!note.published) continue;
        if (skipped < skip) {
            skipped += 1;
            continue;
        }
        if (rendered >= per_page) break;
        try out.appendSlice(allocator, "<li><a href=\"");
        try out.appendSlice(allocator, prefix);
        try appendHtmlAttr(&out, allocator, note.slug);
        try out.appendSlice(allocator, "/\">");
        try appendHtml(&out, allocator, note.title);
        try out.appendSlice(allocator, "</a>");
        if (note.date) |date| {
            const date_str = try date.format(allocator);
            try out.appendSlice(allocator, "<time class=\"meta\" datetime=\"");
            try out.appendSlice(allocator, date_str);
            try out.appendSlice(allocator, "\">");
            try out.appendSlice(allocator, date_str);
            try out.appendSlice(allocator, "</time>");
        }
        if (note.description) |desc| {
            try out.appendSlice(allocator, "<p class=\"description\">");
            try appendHtml(&out, allocator, desc);
            try out.appendSlice(allocator, "</p>");
        }
        try out.appendSlice(allocator, "</li>\n");
        rendered += 1;
    }
    try out.appendSlice(allocator, "</ul>\n");

    // Pagination controls
    if (total_pages > 1) {
        try out.appendSlice(allocator, "<nav class=\"pagination\" aria-label=\"Pages\">\n");
        if (current_page > 1) {
            if (current_page == 2) {
                try out.appendSlice(allocator, "<a href=\"");
                try out.appendSlice(allocator, prefix);
                try out.appendSlice(allocator, "\" class=\"page-link\">← Newer</a>\n");
            } else {
                try out.print(allocator, "<a href=\"{s}page/{d}/\" class=\"page-link\">← Newer</a>\n", .{ prefix, current_page - 1 });
            }
        } else {
            try out.appendSlice(allocator, "<span></span>\n");
        }
        try out.print(allocator, "<span class=\"page-info\">Page {d} of {d}</span>\n", .{ current_page, total_pages });
        if (current_page < total_pages) {
            try out.print(allocator, "<a href=\"{s}page/{d}/\" class=\"page-link\">Older →</a>\n", .{ prefix, current_page + 1 });
        } else {
            try out.appendSlice(allocator, "<span></span>\n");
        }
        try out.appendSlice(allocator, "</nav>\n");
    }

    try out.appendSlice(allocator, "</section>\n");
    if (page_offset == 0) try renderIndexFolders(&out, allocator, notes);
    try out.appendSlice(allocator, "</div>\n");
    return out.toOwnedSlice(allocator);
}

fn renderToc(allocator: std.mem.Allocator, note: *model.Note) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var items: usize = 0;
    var in_code = false;
    var lines = std.mem.splitScalar(u8, note.body, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        const trimmed = std.mem.trimStart(u8, line, " \t");
        if (std.mem.startsWith(u8, trimmed, "```")) {
            in_code = !in_code;
            continue;
        }
        if (in_code) continue;
        const level = headingLevel(trimmed) orelse continue;
        if (level == 1) continue;
        if (items == 0) {
            try out.appendSlice(allocator, "<aside class=\"toc\" aria-label=\"Table of contents\"><p class=\"toc-title\">On this page</p>\n");
        }
        const content = std.mem.trimStart(u8, trimmed[level..], " ");
        const id = try slug.slugify(allocator, content);
        try out.print(allocator, "<a class=\"toc-depth-{d}\" href=\"#", .{level});
        try appendHtmlAttr(&out, allocator, id);
        try out.appendSlice(allocator, "\">");
        try appendHtml(&out, allocator, content);
        try out.appendSlice(allocator, "</a>\n");
        items += 1;
    }
    if (items == 0) {
        try out.appendSlice(allocator, "<aside class=\"toc\" aria-label=\"Page details\"><p class=\"toc-title\">Page</p><a href=\"#content\">Top</a></aside>\n");
    } else {
        try out.appendSlice(allocator, "</aside>\n");
    }
    return out.toOwnedSlice(allocator);
}

fn renderIndexFolders(out: *std.ArrayList(u8), allocator: std.mem.Allocator, notes: []model.Note) !void {
    var seen = std.StringHashMap(usize).init(allocator);
    try out.appendSlice(allocator, "<aside class=\"folder-panel\"><h2>Folders</h2><ul class=\"folder-list\">\n");
    var count: usize = 0;
    for (notes) |note| {
        if (!note.published) continue;
        const folder = if (note.folder.len == 0) "Root" else note.folder;
        const get = try seen.getOrPut(folder);
        if (get.found_existing) {
            get.value_ptr.* += 1;
            continue;
        }
        get.value_ptr.* = 1;
        const fslug = try folderSlug(allocator, note.folder);
        try out.appendSlice(allocator, "<li><a href=\"folders/");
        try appendHtmlAttr(out, allocator, fslug);
        try out.appendSlice(allocator, "/\">");
        try appendHtml(out, allocator, folder);
        try out.appendSlice(allocator, "</a></li>\n");
        count += 1;
    }
    if (count == 0) try out.appendSlice(allocator, "<li class=\"meta\">No published folders yet.</li>\n");
    try out.appendSlice(allocator, "</ul></aside>\n");
}

fn renderSearchBody(allocator: std.mem.Allocator) ![]const u8 {
    return allocator.dupe(u8,
        \\<section class="search-panel">
        \\<h1>Search</h1>
        \\<input class="search-box" type="search" placeholder="Search notes, tags, and paths" aria-label="Search notes" data-search-input autofocus>
        \\<p class="meta" data-search-empty hidden>No matching notes.</p>
        \\<ul class="search-results" data-search-results></ul>
        \\<script src="../search.js" defer></script>
        \\</section>
    );
}

fn renderGraphBody(allocator: std.mem.Allocator) ![]const u8 {
    return allocator.dupe(u8,
        \\<section class="graph-panel">
        \\<h1>Graph</h1>
        \\<p class="meta">Drag nodes to rearrange. Double-click to navigate. Scroll to zoom.</p>
        \\<div class="graph-container"><canvas id="graph-canvas"></canvas></div>
        \\<script src="../graph.js" defer></script>
        \\</section>
    );
}

fn renderFolderPages(allocator: std.mem.Allocator, io: std.Io, out_dir: std.Io.Dir, page_template: template.Template, config: Config, notes: []model.Note) !usize {
    var buckets = std.StringHashMap(FolderBucket).init(allocator);
    for (notes, 0..) |note, note_idx| {
        if (!note.published) continue;
        const fslug = try folderSlug(allocator, note.folder);
        const get = try buckets.getOrPut(fslug);
        if (!get.found_existing) get.value_ptr.* = .{ .display = if (note.folder.len == 0) "Root" else note.folder, .folder_slug = fslug, .note_indices = .empty };
        try get.value_ptr.note_indices.append(allocator, note_idx);
    }
    var folder_index: std.ArrayList(u8) = .empty;
    errdefer folder_index.deinit(allocator);
    try folder_index.appendSlice(allocator, "<section class=\"folder-panel\"><h1>Folders</h1><ul class=\"folder-list\">\n");
    var page_count: usize = 0;
    var it = buckets.iterator();
    while (it.next()) |entry| {
        const bucket = entry.value_ptr.*;
        try folder_index.appendSlice(allocator, "<li><a href=\"");
        try appendHtmlAttr(&folder_index, allocator, bucket.folder_slug);
        try folder_index.appendSlice(allocator, "/\">");
        try appendHtml(&folder_index, allocator, bucket.display);
        try folder_index.print(allocator, "</a> <span class=\"meta\">{d} {s}</span></li>\n", .{ bucket.note_indices.items.len, noteWord(bucket.note_indices.items.len) });
        var body: std.ArrayList(u8) = .empty;
        errdefer body.deinit(allocator);
        try body.appendSlice(allocator, "<section class=\"folder-panel\"><h1>");
        try appendHtml(&body, allocator, bucket.display);
        try body.appendSlice(allocator, "</h1><ul class=\"note-list\">\n");
        const canonical = try std.fmt.allocPrint(allocator, "folders/{s}", .{bucket.folder_slug});
        const prefix = try rootPrefix(allocator, canonical);
        for (bucket.note_indices.items) |note_idx| {
            const note = notes[note_idx];
            try body.appendSlice(allocator, "<li><a href=\"");
            try body.appendSlice(allocator, prefix);
            try appendHtmlAttr(&body, allocator, note.slug);
            try body.appendSlice(allocator, "/\">");
            try appendHtml(&body, allocator, note.title);
            try body.appendSlice(allocator, "</a>");
            if (note.description) |desc| {
                try body.appendSlice(allocator, "<p class=\"description\">");
                try appendHtml(&body, allocator, desc);
                try body.appendSlice(allocator, "</p>");
            }
            try body.appendSlice(allocator, "</li>\n");
        }
        try body.appendSlice(allocator, "</ul></section>\n");
        const t = try std.fmt.allocPrint(allocator, "Folder: {s}", .{bucket.display});
        const page = try pageShell(allocator, page_template, config, t, null, canonical, prefix, body.items, .website, false, false);
        const out_file = try std.fmt.allocPrint(allocator, "folders/{s}/index.html", .{bucket.folder_slug});
        try fsutil.writeFileCreatingParents(out_dir, io, out_file, page);
        page_count += 1;
    }
    try folder_index.appendSlice(allocator, "</ul></section>\n");
    const page = try pageShell(allocator, page_template, config, "Folders", null, "folders", "../", folder_index.items, .website, false, false);
    try fsutil.writeFileCreatingParents(out_dir, io, "folders/index.html", page);
    return page_count + 1;
}

fn renderTagPages(allocator: std.mem.Allocator, io: std.Io, out_dir: std.Io.Dir, page_template: template.Template, config: Config, notes: []model.Note) !usize {
    var buckets = std.StringHashMap(TagBucket).init(allocator);
    for (notes, 0..) |note, note_idx| {
        if (!note.published) continue;
        for (note.tags.items) |tag| {
            const tag_slug_val = try slug.slugify(allocator, tag);
            const get = try buckets.getOrPut(tag_slug_val);
            if (!get.found_existing) get.value_ptr.* = .{ .display = tag, .tag_slug = tag_slug_val, .note_indices = .empty };
            try get.value_ptr.note_indices.append(allocator, note_idx);
        }
    }
    var page_count: usize = 0;
    var tags_index: std.ArrayList(u8) = .empty;
    errdefer tags_index.deinit(allocator);
    try tags_index.appendSlice(allocator, "<section class=\"tag-list\">\n<h1>Tags</h1>\n<div class=\"tags\">\n");
    var tag_it = buckets.iterator();
    while (tag_it.next()) |entry| {
        const bucket = entry.value_ptr.*;
        try tags_index.appendSlice(allocator, "<a class=\"tag\" href=\"");
        try appendHtmlAttr(&tags_index, allocator, bucket.tag_slug);
        try tags_index.appendSlice(allocator, "/\">#");
        try appendHtml(&tags_index, allocator, bucket.display);
        try tags_index.print(allocator, " <span class=\"meta\">({d})</span></a>\n", .{bucket.note_indices.items.len});
        var body: std.ArrayList(u8) = .empty;
        errdefer body.deinit(allocator);
        try body.appendSlice(allocator, "<section class=\"listing\">\n<h1>#");
        try appendHtml(&body, allocator, bucket.display);
        try body.appendSlice(allocator, "</h1>\n<ul class=\"note-list\">\n");
        for (bucket.note_indices.items) |note_idx| {
            const note = notes[note_idx];
            try body.appendSlice(allocator, "<li><a href=\"../../");
            try appendHtmlAttr(&body, allocator, note.slug);
            try body.appendSlice(allocator, "/\">");
            try appendHtml(&body, allocator, note.title);
            try body.appendSlice(allocator, "</a></li>\n");
        }
        try body.appendSlice(allocator, "</ul>\n</section>\n");
        const t = try std.fmt.allocPrint(allocator, "#{s}", .{bucket.display});
        const canonical = try std.fmt.allocPrint(allocator, "tags/{s}", .{bucket.tag_slug});
        const page = try pageShell(allocator, page_template, config, t, null, canonical, "../../", body.items, .website, false, false);
        const out_file = try std.fmt.allocPrint(allocator, "tags/{s}/index.html", .{bucket.tag_slug});
        try fsutil.writeFileCreatingParents(out_dir, io, out_file, page);
        page_count += 1;
    }
    try tags_index.appendSlice(allocator, "</div>\n</section>\n");
    const page = try pageShell(allocator, page_template, config, "Tags", null, "tags", "../", tags_index.items, .website, false, false);
    try fsutil.writeFileCreatingParents(out_dir, io, "tags/index.html", page);
    return page_count + 1;
}

const FolderBucket = struct { display: []const u8, folder_slug: []const u8, note_indices: std.ArrayList(usize) = .empty };
const TagBucket = struct { display: []const u8, tag_slug: []const u8, note_indices: std.ArrayList(usize) = .empty };

fn renderTags(out: *std.ArrayList(u8), allocator: std.mem.Allocator, tags: []const []const u8, prefix: []const u8) !void {
    if (tags.len == 0) return;
    try out.appendSlice(allocator, "<nav class=\"tags\" aria-label=\"Tags\">");
    for (tags) |tag| {
        const ts = try slug.slugify(allocator, tag);
        try out.appendSlice(allocator, "<a class=\"tag\" href=\"");
        try out.appendSlice(allocator, prefix);
        try out.appendSlice(allocator, "tags/");
        try appendHtmlAttr(out, allocator, ts);
        try out.appendSlice(allocator, "/\">#");
        try appendHtml(out, allocator, tag);
        try out.appendSlice(allocator, "</a>");
    }
    try out.appendSlice(allocator, "</nav>\n");
}

fn renderBacklinks(out: *std.ArrayList(u8), allocator: std.mem.Allocator, note: *model.Note, notes: []model.Note, prefix: []const u8) !void {
    if (note.backlinks.items.len == 0) return;
    try out.appendSlice(allocator, "<section class=\"backlinks\" aria-labelledby=\"backlinks\"><h2 id=\"backlinks\">Backlinks</h2><ul>\n");
    for (note.backlinks.items) |idx| {
        const source = notes[idx];
        if (!source.published) continue;
        try out.appendSlice(allocator, "<li><a href=\"");
        try out.appendSlice(allocator, prefix);
        try appendHtmlAttr(out, allocator, source.slug);
        try out.appendSlice(allocator, "/\">");
        try appendHtml(out, allocator, source.title);
        try out.appendSlice(allocator, "</a></li>\n");
    }
    try out.appendSlice(allocator, "</ul></section>\n");
}

fn renderMarkdown(allocator: std.mem.Allocator, note: *model.Note, notes: []model.Note, assets: []model.Asset, prefix: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, note.body.len * 2);
    var link_index: usize = 0;
    var asset_index: usize = 0;
    var in_code = false;
    var in_list: enum { none, unordered, ordered } = .none;
    var in_callout = false;
    var in_table = false;
    var in_blockquote = false;
    var skipped_title_heading = false;

    var lines = std.mem.splitScalar(u8, note.body, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        const trimmed = std.mem.trimStart(u8, line, " \t");

        if (std.mem.startsWith(u8, trimmed, "```")) {
            if (in_list != .none) {
                try out.appendSlice(allocator, if (in_list == .ordered) "</ol>\n" else "</ul>\n");
                in_list = .none;
            }
            if (in_callout) {
                try out.appendSlice(allocator, "</div></aside>\n");
                in_callout = false;
            }
            if (in_table) {
                try out.appendSlice(allocator, "</tbody></table>\n");
                in_table = false;
            }
            if (in_code) {
                try out.appendSlice(allocator, "</code></pre>\n");
                in_code = false;
            } else {
                const lang = std.mem.trim(u8, trimmed[3..], " \t");
                if (lang.len > 0) {
                    try out.appendSlice(allocator, "<pre><code class=\"language-");
                    try appendHtmlAttr(&out, allocator, lang);
                    try out.appendSlice(allocator, "\">");
                } else {
                    try out.appendSlice(allocator, "<pre><code>");
                }
                in_code = true;
            }
            continue;
        }
        if (in_code) {
            try appendHtml(&out, allocator, line);
            try out.append(allocator, '\n');
            continue;
        }
        if (trimmed.len == 0) {
            if (in_list != .none) {
                try out.appendSlice(allocator, if (in_list == .ordered) "</ol>\n" else "</ul>\n");
                in_list = .none;
            }
            if (in_callout) {
                try out.appendSlice(allocator, "</div></aside>\n");
                in_callout = false;
            }
            if (in_blockquote) {
                try out.appendSlice(allocator, "</blockquote>\n");
                in_blockquote = false;
            }
            if (in_table) {
                try out.appendSlice(allocator, "</tbody></table>\n");
                in_table = false;
            }
            continue;
        }

        // Table detection: line starts with | and contains at least one more |
        if (trimmed[0] == '|' and std.mem.indexOfScalarPos(u8, trimmed, 1, '|') != null) {
            if (isTableSeparator(trimmed)) continue;
            if (!in_table) {
                if (in_list != .none) {
                    try out.appendSlice(allocator, if (in_list == .ordered) "</ol>\n" else "</ul>\n");
                    in_list = .none;
                }
                try out.appendSlice(allocator, "<table><thead><tr>");
                try renderTableRow(&out, allocator, note, notes, assets, prefix, trimmed, "th", &link_index, &asset_index);
                try out.appendSlice(allocator, "</tr></thead><tbody>\n");
                in_table = true;
            } else {
                try out.appendSlice(allocator, "<tr>");
                try renderTableRow(&out, allocator, note, notes, assets, prefix, trimmed, "td", &link_index, &asset_index);
                try out.appendSlice(allocator, "</tr>\n");
            }
            continue;
        }
        if (in_table) {
            try out.appendSlice(allocator, "</tbody></table>\n");
            in_table = false;
        }

        if (isHorizontalRule(trimmed)) {
            if (in_list != .none) {
                try out.appendSlice(allocator, if (in_list == .ordered) "</ol>\n" else "</ul>\n");
                in_list = .none;
            }
            try out.appendSlice(allocator, "<hr>\n");
            continue;
        }
        if (parseCalloutStart(allocator, trimmed)) |callout_result| {
            const callout = try callout_result;
            if (in_list != .none) {
                try out.appendSlice(allocator, if (in_list == .ordered) "</ol>\n" else "</ul>\n");
                in_list = .none;
            }
            if (in_callout) try out.appendSlice(allocator, "</div></aside>\n");
            try out.appendSlice(allocator, "<aside class=\"callout callout-");
            try appendHtmlAttr(&out, allocator, callout.kind_slug);
            try out.appendSlice(allocator, "\" role=\"note\">\n<div class=\"callout-title\">");
            try appendHtml(&out, allocator, callout.title);
            try out.appendSlice(allocator, "</div>\n<div class=\"callout-body\">\n");
            in_callout = true;
        } else if (in_callout and std.mem.startsWith(u8, trimmed, ">")) {
            const quote = std.mem.trimStart(u8, trimmed[1..], " ");
            if (quote.len > 0) {
                try out.appendSlice(allocator, "<p>");
                try renderInline(&out, allocator, note, notes, assets, prefix, quote, &link_index, &asset_index);
                try out.appendSlice(allocator, "</p>\n");
            }
        } else {
            if (in_callout) {
                try out.appendSlice(allocator, "</div></aside>\n");
                in_callout = false;
            }
            if (std.mem.startsWith(u8, trimmed, ">")) {
                if (in_list != .none) {
                    try out.appendSlice(allocator, if (in_list == .ordered) "</ol>\n" else "</ul>\n");
                    in_list = .none;
                }
                const quote = std.mem.trimStart(u8, trimmed[1..], " ");
                if (!in_blockquote) {
                    try out.appendSlice(allocator, "<blockquote>\n");
                    in_blockquote = true;
                }
                if (quote.len > 0) {
                    try out.appendSlice(allocator, "<p>");
                    try renderInline(&out, allocator, note, notes, assets, prefix, quote, &link_index, &asset_index);
                    try out.appendSlice(allocator, "</p>\n");
                }
            } else {
            if (in_blockquote) {
                try out.appendSlice(allocator, "</blockquote>\n");
                in_blockquote = false;
            }
            if (headingLevel(trimmed)) |level| {
                if (in_list != .none) {
                    try out.appendSlice(allocator, if (in_list == .ordered) "</ol>\n" else "</ul>\n");
                    in_list = .none;
                }
                const content = std.mem.trimStart(u8, trimmed[level..], " ");
                if (level == 1 and !skipped_title_heading and std.mem.eql(u8, content, note.title)) {
                    skipped_title_heading = true;
                    continue;
                }
                const id = try slug.slugify(allocator, content);
                try out.print(allocator, "<h{d} id=\"", .{level});
                try appendHtmlAttr(&out, allocator, id);
                try out.appendSlice(allocator, "\">");
                try renderInline(&out, allocator, note, notes, assets, prefix, content, &link_index, &asset_index);
                try out.print(allocator, "</h{d}>\n", .{level});
            } else if (std.mem.startsWith(u8, trimmed, "- ") or std.mem.startsWith(u8, trimmed, "* ")) {
                if (in_list == .ordered) {
                    try out.appendSlice(allocator, "</ol>\n");
                    in_list = .none;
                }
                if (in_list == .none) {
                    try out.appendSlice(allocator, "<ul>\n");
                    in_list = .unordered;
                }
                try out.appendSlice(allocator, "<li>");
                try renderInline(&out, allocator, note, notes, assets, prefix, trimmed[2..], &link_index, &asset_index);
                try out.appendSlice(allocator, "</li>\n");
            } else if (isOrderedListItem(trimmed)) |content_start| {
                if (in_list == .unordered) {
                    try out.appendSlice(allocator, "</ul>\n");
                    in_list = .none;
                }
                if (in_list == .none) {
                    try out.appendSlice(allocator, "<ol>\n");
                    in_list = .ordered;
                }
                try out.appendSlice(allocator, "<li>");
                try renderInline(&out, allocator, note, notes, assets, prefix, trimmed[content_start..], &link_index, &asset_index);
                try out.appendSlice(allocator, "</li>\n");
            } else if (isStandaloneWikilinkEmbed(trimmed)) {
                if (in_list != .none) {
                    try out.appendSlice(allocator, if (in_list == .ordered) "</ol>\n" else "</ul>\n");
                    in_list = .none;
                }
                try renderInline(&out, allocator, note, notes, assets, prefix, trimmed, &link_index, &asset_index);
                try out.append(allocator, '\n');
            } else {
                if (in_list != .none) {
                    try out.appendSlice(allocator, if (in_list == .ordered) "</ol>\n" else "</ul>\n");
                    in_list = .none;
                }
                try out.appendSlice(allocator, "<p>");
                try renderInline(&out, allocator, note, notes, assets, prefix, line, &link_index, &asset_index);
                try out.appendSlice(allocator, "</p>\n");
            }
            }
        }
    }
    if (in_list != .none) try out.appendSlice(allocator, if (in_list == .ordered) "</ol>\n" else "</ul>\n");
    if (in_callout) try out.appendSlice(allocator, "</div></aside>\n");
    if (in_blockquote) try out.appendSlice(allocator, "</blockquote>\n");
    if (in_table) try out.appendSlice(allocator, "</tbody></table>\n");
    if (in_code) try out.appendSlice(allocator, "</code></pre>\n");
    return out.toOwnedSlice(allocator);
}

fn isStandaloneWikilinkEmbed(line: []const u8) bool {
    if (!std.mem.startsWith(u8, line, "![[")) return false;
    const close = std.mem.indexOfPos(u8, line, 3, "]]") orelse return false;
    return close + 2 == line.len;
}

fn isTableSeparator(line: []const u8) bool {
    for (line) |ch| {
        if (ch != '|' and ch != '-' and ch != ':' and ch != ' ' and ch != '\t') return false;
    }
    return std.mem.indexOf(u8, line, "--") != null;
}

fn renderTableRow(out: *std.ArrayList(u8), allocator: std.mem.Allocator, note: *model.Note, notes: []model.Note, assets: []model.Asset, prefix: []const u8, line: []const u8, tag: []const u8, link_index: *usize, asset_index: *usize) !void {
    var content = line;
    if (content.len > 0 and content[0] == '|') content = content[1..];
    if (content.len > 0 and content[content.len - 1] == '|') content = content[0 .. content.len - 1];
    var cells = std.mem.splitScalar(u8, content, '|');
    while (cells.next()) |cell| {
        const trimmed = std.mem.trim(u8, cell, " \t");
        try out.appendSlice(allocator, "<");
        try out.appendSlice(allocator, tag);
        try out.appendSlice(allocator, ">");
        try renderInline(out, allocator, note, notes, assets, prefix, trimmed, link_index, asset_index);
        try out.appendSlice(allocator, "</");
        try out.appendSlice(allocator, tag);
        try out.appendSlice(allocator, ">");
    }
}

fn isHorizontalRule(line: []const u8) bool {
    if (line.len < 3) return false;
    const ch = line[0];
    if (ch != '-' and ch != '*' and ch != '_') return false;
    var count: usize = 0;
    for (line) |c| {
        if (c == ch) count += 1 else if (c != ' ' and c != '\t') return false;
    }
    return count >= 3;
}

fn isOrderedListItem(line: []const u8) ?usize {
    var i: usize = 0;
    while (i < line.len and std.ascii.isDigit(line[i])) i += 1;
    if (i == 0 or i >= line.len) return null;
    if (line[i] == '.' and i + 1 < line.len and line[i + 1] == ' ') return i + 2;
    return null;
}

fn headingLevel(line: []const u8) ?usize {
    var count: usize = 0;
    while (count < line.len and line[count] == '#') count += 1;
    if (count == 0 or count > 6) return null;
    if (count >= line.len or line[count] != ' ') return null;
    return count;
}

const CalloutStart = struct { kind_slug: []const u8, title: []const u8 };

fn parseCalloutStart(allocator: std.mem.Allocator, line: []const u8) ?anyerror!CalloutStart {
    if (!std.mem.startsWith(u8, line, ">")) return null;
    const quote = std.mem.trimStart(u8, line[1..], " \t");
    if (!std.mem.startsWith(u8, quote, "[!")) return null;
    const close = std.mem.indexOfScalar(u8, quote, ']') orelse return null;
    const kind_raw = std.mem.trim(u8, quote[2..close], " \t+-");
    const kind = if (kind_raw.len == 0) "note" else kind_raw;
    const title_raw = std.mem.trim(u8, quote[close + 1 ..], " \t");
    return CalloutStart{
        .kind_slug = try slug.slugify(allocator, kind),
        .title = if (title_raw.len == 0) try titleFromKind(allocator, kind) else try allocator.dupe(u8, title_raw),
    };
}

fn titleFromKind(allocator: std.mem.Allocator, kind: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var upper_next = true;
    for (kind) |ch| {
        if (ch == '-' or ch == '_') {
            try out.append(allocator, ' ');
            upper_next = true;
        } else if (upper_next) {
            try out.append(allocator, std.ascii.toUpper(ch));
            upper_next = false;
        } else {
            try out.append(allocator, std.ascii.toLower(ch));
        }
    }
    return out.toOwnedSlice(allocator);
}

fn renderInline(out: *std.ArrayList(u8), allocator: std.mem.Allocator, note: *model.Note, notes: []model.Note, assets: []model.Asset, prefix: []const u8, text: []const u8, link_index: *usize, asset_index: *usize) !void {
    var i: usize = 0;
    while (i < text.len) {
        if (i + 2 < text.len and text[i] == '!' and text[i + 1] == '[' and text[i + 2] == '[') {
            const close = std.mem.indexOfPos(u8, text, i + 3, "]]") orelse {
                try appendHtml(out, allocator, text[i .. i + 1]);
                i += 1;
                continue;
            };
            const link = nextLink(note, link_index);
            if (link.resolved_asset) |asset_idx| {
                try out.appendSlice(allocator, "<img src=\"");
                try out.appendSlice(allocator, prefix);
                try appendHtmlAttr(out, allocator, assets[asset_idx].path);
                try out.appendSlice(allocator, "\" alt=\"");
                try appendHtmlAttr(out, allocator, link.alias);
                try out.appendSlice(allocator, "\" loading=\"lazy\">");
            } else if (link.resolved_note) |target_idx| {
                const target = notes[target_idx];
                try out.appendSlice(allocator, "<blockquote class=\"embed\"><p class=\"embed-title\"><a href=\"");
                try out.appendSlice(allocator, prefix);
                try appendHtmlAttr(out, allocator, target.slug);
                try out.appendSlice(allocator, "/\">");
                try appendHtml(out, allocator, target.title);
                try out.appendSlice(allocator, "</a></p>");
                if (target.description) |desc| {
                    try out.appendSlice(allocator, "<p>");
                    try appendHtml(out, allocator, desc);
                    try out.appendSlice(allocator, "</p>");
                } else {
                    const preview = excerptClean(target.body);
                    if (preview.len > 0) {
                        try out.appendSlice(allocator, "<p>");
                        try appendHtml(out, allocator, preview);
                        try out.appendSlice(allocator, "</p>");
                    }
                }
                try out.appendSlice(allocator, "</blockquote>");
            } else {
                try out.appendSlice(allocator, "<span class=\"broken-link\">");
                try appendHtml(out, allocator, link.alias);
                try out.appendSlice(allocator, "</span>");
            }
            i = close + 2;
        } else if (i + 1 < text.len and text[i] == '[' and text[i + 1] == '[') {
            const close = std.mem.indexOfPos(u8, text, i + 2, "]]") orelse {
                try appendHtml(out, allocator, text[i .. i + 1]);
                i += 1;
                continue;
            };
            const link = nextLink(note, link_index);
            if (link.resolved_note) |target_idx| {
                try noteLink(out, allocator, prefix, notes[target_idx], link.alias);
            } else {
                try out.appendSlice(allocator, "<span class=\"broken-link\">");
                try appendHtml(out, allocator, link.alias);
                try out.appendSlice(allocator, "</span>");
            }
            i = close + 2;
        } else if (i + 4 < text.len and text[i] == '!' and text[i + 1] == '[') {
            const alt_close = std.mem.indexOfScalarPos(u8, text, i + 2, ']') orelse {
                try appendHtml(out, allocator, text[i .. i + 1]);
                i += 1;
                continue;
            };
            if (alt_close + 1 < text.len and text[alt_close + 1] == '(') {
                const close = std.mem.indexOfScalarPos(u8, text, alt_close + 2, ')') orelse {
                    try appendHtml(out, allocator, text[i .. i + 1]);
                    i += 1;
                    continue;
                };
                const alt = text[i + 2 .. alt_close];
                const src = std.mem.trim(u8, text[alt_close + 2 .. close], " \t");
                if (isExternal(src)) {
                    try out.appendSlice(allocator, "<img src=\"");
                    try appendHtmlAttr(out, allocator, src);
                    try out.appendSlice(allocator, "\" alt=\"");
                    try appendHtmlAttr(out, allocator, alt);
                    try out.appendSlice(allocator, "\" loading=\"lazy\">");
                } else {
                    const asset_ref = nextAsset(note, asset_index);
                    if (asset_ref.resolved_asset) |asset_idx| {
                        try out.appendSlice(allocator, "<img src=\"");
                        try out.appendSlice(allocator, prefix);
                        try appendHtmlAttr(out, allocator, assets[asset_idx].path);
                        try out.appendSlice(allocator, "\" alt=\"");
                        try appendHtmlAttr(out, allocator, alt);
                        try out.appendSlice(allocator, "\" loading=\"lazy\">");
                    } else {
                        try out.appendSlice(allocator, "<span class=\"broken-link\">");
                        try appendHtml(out, allocator, alt);
                        try out.appendSlice(allocator, "</span>");
                    }
                }
                i = close + 1;
            } else {
                try appendHtml(out, allocator, text[i .. i + 1]);
                i += 1;
            }
        } else if (i + 3 < text.len and text[i] == '[') {
            const label_close = std.mem.indexOfScalarPos(u8, text, i + 1, ']') orelse {
                try appendHtml(out, allocator, text[i .. i + 1]);
                i += 1;
                continue;
            };
            if (label_close + 1 < text.len and text[label_close + 1] == '(') {
                const close = std.mem.indexOfScalarPos(u8, text, label_close + 2, ')') orelse {
                    try appendHtml(out, allocator, text[i .. i + 1]);
                    i += 1;
                    continue;
                };
                const label = text[i + 1 .. label_close];
                const href = text[label_close + 2 .. close];
                try out.appendSlice(allocator, "<a href=\"");
                if (isExternal(href)) {
                    try appendHtmlAttr(out, allocator, href);
                    try out.appendSlice(allocator, "\" rel=\"noopener\" target=\"_blank\">");
                } else if (std.mem.startsWith(u8, href, "/")) {
                    try appendHtmlAttr(out, allocator, href);
                    try out.appendSlice(allocator, "\">");
                } else if (std.fs.path.extension(href).len > 0) {
                    const asset_ref = nextAsset(note, asset_index);
                    if (asset_ref.resolved_asset) |asset_idx| {
                        try out.appendSlice(allocator, prefix);
                        try appendHtmlAttr(out, allocator, assets[asset_idx].path);
                    } else {
                        try out.appendSlice(allocator, prefix);
                        try appendHtmlAttr(out, allocator, href);
                    }
                    try out.appendSlice(allocator, "\">");
                } else {
                    try out.appendSlice(allocator, prefix);
                    try appendHtmlAttr(out, allocator, href);
                    try out.appendSlice(allocator, "\">");
                }
                try appendHtml(out, allocator, label);
                try out.appendSlice(allocator, "</a>");
                i = close + 1;
            } else {
                try appendHtml(out, allocator, text[i .. i + 1]);
                i += 1;
            }
        } else if (i + 1 < text.len and text[i] == '*' and text[i + 1] == '*') {
            const close = std.mem.indexOfPos(u8, text, i + 2, "**") orelse {
                try appendHtml(out, allocator, text[i .. i + 1]);
                i += 1;
                continue;
            };
            try out.appendSlice(allocator, "<strong>");
            try renderInline(out, allocator, note, notes, assets, prefix, text[i + 2 .. close], link_index, asset_index);
            try out.appendSlice(allocator, "</strong>");
            i = close + 2;
        } else if (i + 1 < text.len and text[i] == '~' and text[i + 1] == '~') {
            const close = std.mem.indexOfPos(u8, text, i + 2, "~~") orelse {
                try appendHtml(out, allocator, text[i .. i + 1]);
                i += 1;
                continue;
            };
            try out.appendSlice(allocator, "<del>");
            try appendHtml(out, allocator, text[i + 2 .. close]);
            try out.appendSlice(allocator, "</del>");
            i = close + 2;
        } else if (text[i] == '*' and (i + 1 >= text.len or text[i + 1] != '*')) {
            const close = findSingleClose(text, i + 1, '*') orelse {
                try appendHtml(out, allocator, text[i .. i + 1]);
                i += 1;
                continue;
            };
            try out.appendSlice(allocator, "<em>");
            try renderInline(out, allocator, note, notes, assets, prefix, text[i + 1 .. close], link_index, asset_index);
            try out.appendSlice(allocator, "</em>");
            i = close + 1;
        } else if (text[i] == '_' and i + 1 < text.len and text[i + 1] != '_' and !std.ascii.isAlphanumeric(if (i > 0) text[i - 1] else ' ')) {
            const close = findSingleClose(text, i + 1, '_') orelse {
                try appendHtml(out, allocator, text[i .. i + 1]);
                i += 1;
                continue;
            };
            if (close + 1 < text.len and std.ascii.isAlphanumeric(text[close + 1])) {
                try appendHtml(out, allocator, text[i .. i + 1]);
                i += 1;
                continue;
            }
            try out.appendSlice(allocator, "<em>");
            try renderInline(out, allocator, note, notes, assets, prefix, text[i + 1 .. close], link_index, asset_index);
            try out.appendSlice(allocator, "</em>");
            i = close + 1;
        } else if (text[i] == '`') {
            const close = std.mem.indexOfScalarPos(u8, text, i + 1, '`') orelse {
                try appendHtml(out, allocator, text[i .. i + 1]);
                i += 1;
                continue;
            };
            try out.appendSlice(allocator, "<code>");
            try appendHtml(out, allocator, text[i + 1 .. close]);
            try out.appendSlice(allocator, "</code>");
            i = close + 1;
        } else if (isInlineTagStart(text, i)) {
            var end = i + 1;
            while (end < text.len and isTagChar(text[end])) end += 1;
            const raw_tag = text[i + 1 .. end];
            const tag_slug = try slug.slugify(allocator, raw_tag);
            try out.appendSlice(allocator, "<a class=\"tag inline-tag\" href=\"");
            try out.appendSlice(allocator, prefix);
            try out.appendSlice(allocator, "tags/");
            try appendHtmlAttr(out, allocator, tag_slug);
            try out.appendSlice(allocator, "/\">#");
            try appendHtml(out, allocator, raw_tag);
            try out.appendSlice(allocator, "</a>");
            i = end;
        } else {
            const start = i;
            i += 1;
            while (i < text.len and !startsInlineToken(text, i)) i += 1;
            try appendHtml(out, allocator, text[start..i]);
        }
    }
}

fn findSingleClose(text: []const u8, start: usize, marker: u8) ?usize {
    var i = start;
    while (i < text.len) : (i += 1) {
        if (text[i] == marker) {
            if (marker == '*' and i + 1 < text.len and text[i + 1] == '*') {
                i += 1;
                continue;
            }
            return i;
        }
    }
    return null;
}

fn startsInlineToken(text: []const u8, index: usize) bool {
    if (index >= text.len) return false;
    return switch (text[index]) {
        '`', '[' => true,
        '*' => true,
        '_' => index == 0 or !std.ascii.isAlphanumeric(text[index - 1]),
        '~' => index + 1 < text.len and text[index + 1] == '~',
        '!' => index + 1 < text.len and text[index + 1] == '[',
        '#' => isInlineTagStart(text, index),
        else => false,
    };
}

fn isInlineTagStart(text: []const u8, index: usize) bool {
    if (index >= text.len or text[index] != '#') return false;
    if (index > 0 and (std.ascii.isAlphanumeric(text[index - 1]) or text[index - 1] == '_')) return false;
    return index + 1 < text.len and isTagChar(text[index + 1]);
}

fn isTagChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '/';
}

fn nextLink(note: *model.Note, index: *usize) model.LinkRef {
    if (index.* >= note.links.items.len) return .{ .raw = "", .target = "", .alias = "", .line = 0, .embed = false };
    const item = note.links.items[index.*];
    index.* += 1;
    return item;
}

fn nextAsset(note: *model.Note, index: *usize) model.AssetRef {
    if (index.* >= note.asset_refs.items.len) return .{ .raw = "", .line = 0 };
    const item = note.asset_refs.items[index.*];
    index.* += 1;
    return item;
}

fn noteLink(out: *std.ArrayList(u8), allocator: std.mem.Allocator, prefix: []const u8, target: model.Note, label: []const u8) !void {
    try out.appendSlice(allocator, "<a href=\"");
    try out.appendSlice(allocator, prefix);
    try appendHtmlAttr(out, allocator, target.slug);
    try out.appendSlice(allocator, "/\">");
    try appendHtml(out, allocator, if (label.len > 0) label else target.title);
    try out.appendSlice(allocator, "</a>");
}

fn writeSearchIndex(allocator: std.mem.Allocator, io: std.Io, out_dir: std.Io.Dir, notes: []model.Note) !void {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, notes.len * 256);
    try out.appendSlice(allocator, "[\n");
    var first = true;
    for (notes) |note| {
        if (!note.published) continue;
        if (!first) try out.appendSlice(allocator, ",\n");
        first = false;
        try out.appendSlice(allocator, "  {\"title\":");
        try appendJsonString(&out, allocator, note.title);
        try out.appendSlice(allocator, ",\"url\":");
        try appendJsonString(&out, allocator, try std.fmt.allocPrint(allocator, "{s}/", .{note.slug}));
        try out.appendSlice(allocator, ",\"path\":");
        try appendJsonString(&out, allocator, note.path);
        try out.appendSlice(allocator, ",\"description\":");
        if (note.description) |desc| {
            try appendJsonString(&out, allocator, desc);
        } else {
            try out.appendSlice(allocator, "null");
        }
        try out.appendSlice(allocator, ",\"tags\":[");
        for (note.tags.items, 0..) |tag, ti| {
            if (ti > 0) try out.append(allocator, ',');
            try appendJsonString(&out, allocator, tag);
        }
        try out.appendSlice(allocator, "],\"excerpt\":");
        try appendJsonString(&out, allocator, excerpt(note.body));
        try out.appendSlice(allocator, "}");
    }
    try out.appendSlice(allocator, "\n]\n");
    try fsutil.writeFileCreatingParents(out_dir, io, "search-index.json", out.items);
}

fn writeGraph(allocator: std.mem.Allocator, io: std.Io, out_dir: std.Io.Dir, notes: []model.Note) !void {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, notes.len * 128);
    try out.appendSlice(allocator, "{\"pages\":[\n");
    var first_page = true;
    for (notes) |note| {
        if (!note.published) continue;
        if (!first_page) try out.appendSlice(allocator, ",\n");
        first_page = false;
        try out.appendSlice(allocator, "  {\"id\":");
        try appendJsonString(&out, allocator, note.slug);
        try out.appendSlice(allocator, ",\"title\":");
        try appendJsonString(&out, allocator, note.title);
        try out.appendSlice(allocator, ",\"path\":");
        try appendJsonString(&out, allocator, note.path);
        try out.appendSlice(allocator, ",\"url\":");
        try appendJsonString(&out, allocator, try std.fmt.allocPrint(allocator, "{s}/", .{note.slug}));
        try out.appendSlice(allocator, ",\"tags\":[");
        for (note.tags.items, 0..) |tag, ti| {
            if (ti > 0) try out.append(allocator, ',');
            try appendJsonString(&out, allocator, tag);
        }
        try out.appendSlice(allocator, "]}");
    }
    try out.appendSlice(allocator, "\n],\"links\":[\n");
    var first_link = true;
    for (notes) |note| {
        if (!note.published) continue;
        for (note.links.items) |link| {
            const target_idx = link.resolved_note orelse continue;
            if (!notes[target_idx].published) continue;
            if (!first_link) try out.appendSlice(allocator, ",\n");
            first_link = false;
            try out.appendSlice(allocator, "  {\"source\":");
            try appendJsonString(&out, allocator, note.slug);
            try out.appendSlice(allocator, ",\"target\":");
            try appendJsonString(&out, allocator, notes[target_idx].slug);
            try out.appendSlice(allocator, ",\"label\":");
            try appendJsonString(&out, allocator, link.alias);
            try out.appendSlice(allocator, "}");
        }
    }
    try out.appendSlice(allocator, "\n]}\n");
    try fsutil.writeFileCreatingParents(out_dir, io, "graph.json", out.items);
}

fn writeSitemap(allocator: std.mem.Allocator, io: std.Io, out_dir: std.Io.Dir, config: Config, notes: []model.Note) !void {
    if (config.base_url == null) return;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, notes.len * 128);
    try out.appendSlice(allocator, "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<urlset xmlns=\"http://www.sitemaps.org/schemas/sitemap/0.9\">\n");
    try appendSitemapUrl(&out, allocator, config, "");
    try appendSitemapUrl(&out, allocator, config, "folders");
    try appendSitemapUrl(&out, allocator, config, "tags");
    if (config.enable_search) try appendSitemapUrl(&out, allocator, config, "search");
    if (config.enable_graph) try appendSitemapUrl(&out, allocator, config, "graph");
    var folder_seen = std.StringHashMap(void).init(allocator);
    var tag_seen = std.StringHashMap(void).init(allocator);
    for (notes) |note| {
        if (!note.published) continue;
        try appendSitemapUrl(&out, allocator, config, note.slug);
        const fslug = try folderSlug(allocator, note.folder);
        if (!(try folder_seen.getOrPut(fslug)).found_existing) try appendSitemapUrl(&out, allocator, config, try std.fmt.allocPrint(allocator, "folders/{s}", .{fslug}));
        for (note.tags.items) |tag| {
            const ts = try slug.slugify(allocator, tag);
            if (!(try tag_seen.getOrPut(ts)).found_existing) try appendSitemapUrl(&out, allocator, config, try std.fmt.allocPrint(allocator, "tags/{s}", .{ts}));
        }
    }
    try out.appendSlice(allocator, "</urlset>\n");
    try fsutil.writeFileCreatingParents(out_dir, io, "sitemap.xml", out.items);
}

fn writeRssFeed(allocator: std.mem.Allocator, io: std.Io, out_dir: std.Io.Dir, config: Config, notes: []model.Note, assets: []model.Asset) !void {
    const base = config.base_url orelse return;
    const clean_base = std.mem.trimEnd(u8, base, "/");
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, 4096);
    try out.appendSlice(allocator, "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<rss version=\"2.0\" xmlns:atom=\"http://www.w3.org/2005/Atom\" xmlns:content=\"http://purl.org/rss/1.0/modules/content/\">\n<channel>\n<title>");
    try appendHtml(&out, allocator, config.site_title);
    try out.appendSlice(allocator, "</title>\n<link>");
    try appendHtml(&out, allocator, clean_base);
    try out.appendSlice(allocator, "/</link>\n");
    if (config.description) |desc| {
        try out.appendSlice(allocator, "<description>");
        try appendHtml(&out, allocator, desc);
        try out.appendSlice(allocator, "</description>\n");
    } else {
        try out.appendSlice(allocator, "<description>Published with Cairn</description>\n");
    }
    try out.appendSlice(allocator, "<language>");
    try out.appendSlice(allocator, config.language);
    try out.appendSlice(allocator, "</language>\n");
    try out.print(allocator, "<atom:link href=\"{s}/feed.xml\" rel=\"self\" type=\"application/rss+xml\"/>\n", .{clean_base});
    var count: usize = 0;
    for (notes) |*note| {
        if (!note.published) continue;
        if (count >= 50) break;
        count += 1;
        try out.appendSlice(allocator, "<item>\n<title>");
        try appendHtml(&out, allocator, note.title);
        try out.appendSlice(allocator, "</title>\n");
        try out.print(allocator, "<link>{s}/{s}/</link>\n<guid>{s}/{s}/</guid>\n", .{ clean_base, note.slug, clean_base, note.slug });
        try out.appendSlice(allocator, "<description>");
        if (note.description) |desc| {
            try appendHtml(&out, allocator, desc);
        } else {
            try appendHtml(&out, allocator, excerpt(note.body));
        }
        try out.appendSlice(allocator, "</description>\n");
        // Full content in content:encoded for RSS readers that support it
        const rendered_body = try renderMarkdown(allocator, note, notes, assets, try std.fmt.allocPrint(allocator, "{s}/{s}/", .{ clean_base, note.slug }));
        try out.appendSlice(allocator, "<content:encoded><![CDATA[");
        try out.appendSlice(allocator, rendered_body);
        try out.appendSlice(allocator, "]]></content:encoded>\n");
        if (note.date) |date| {
            const rfc = try date.toRfc822(allocator);
            try out.appendSlice(allocator, "<pubDate>");
            try out.appendSlice(allocator, rfc);
            try out.appendSlice(allocator, "</pubDate>\n");
        }
        try out.appendSlice(allocator, "</item>\n");
    }
    try out.appendSlice(allocator, "</channel>\n</rss>\n");
    try fsutil.writeFileCreatingParents(out_dir, io, "feed.xml", out.items);
}

fn write404Page(allocator: std.mem.Allocator, io: std.Io, out_dir: std.Io.Dir, page_template: template.Template, config: Config) !void {
    const body = "<section class=\"listing\">\n<h1>Page Not Found</h1>\n<p>The page you're looking for doesn't exist or has been moved.</p>\n<p><a href=\"/\">Return to home</a></p>\n</section>\n";
    const page = try pageShell(allocator, page_template, config, "Not Found", null, "", "", body, .website, false, false);
    try fsutil.writeFileCreatingParents(out_dir, io, "404.html", page);
}

fn appendSitemapUrl(out: *std.ArrayList(u8), allocator: std.mem.Allocator, config: Config, path: []const u8) !void {
    const maybe_url = canonicalUrl(allocator, config, path) orelse return;
    const url = try maybe_url;
    try out.appendSlice(allocator, "  <url><loc>");
    try appendHtml(out, allocator, url);
    try out.appendSlice(allocator, "</loc></url>\n");
}

fn writeTheme(allocator: std.mem.Allocator, io: std.Io, vault_path: []const u8, out_dir: std.Io.Dir, config: Config) !void {
    const theme_path = config.theme_path orelse {
        try fsutil.writeFileCreatingParents(out_dir, io, "style.css", default_css);
        return;
    };
    if (try openThemeDir(io, vault_path, theme_path)) |theme_dir_val| {
        var theme_dir = theme_dir_val;
        defer theme_dir.close(io);
        const css = fsutil.readFileAlloc(theme_dir, io, "style.css", allocator, 2 * 1024 * 1024) catch |err| switch (err) {
            error.FileNotFound => default_css,
            else => |e| return e,
        };
        try fsutil.writeFileCreatingParents(out_dir, io, "style.css", css);
        try copyThemeAssets(allocator, io, theme_dir, out_dir);
        return;
    }
    if (try readThemeCssFile(allocator, io, vault_path, theme_path)) |css| {
        try fsutil.writeFileCreatingParents(out_dir, io, "style.css", css);
    } else {
        try fsutil.writeFileCreatingParents(out_dir, io, "style.css", default_css);
    }
}

fn openThemeDir(io: std.Io, vault_path: []const u8, theme_path: []const u8) !?std.Io.Dir {
    if (std.fs.path.isAbsolute(theme_path)) {
        if (fsutil.openDirPath(io, theme_path, .{ .iterate = true })) |dir| return dir else |err| switch (err) {
            error.FileNotFound, error.NotDir => return null,
            else => |e| return e,
        }
    }
    var vault_dir = fsutil.openDirPath(io, vault_path, .{}) catch return null;
    defer vault_dir.close(io);
    if (vault_dir.openDir(io, theme_path, .{ .iterate = true })) |dir| return dir else |err| switch (err) {
        error.FileNotFound, error.NotDir => {},
        else => |e| return e,
    }
    if (fsutil.openDirPath(io, theme_path, .{ .iterate = true })) |dir| return dir else |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => |e| return e,
    }
}

fn readThemeCssFile(allocator: std.mem.Allocator, io: std.Io, vault_path: []const u8, theme_path: []const u8) !?[]const u8 {
    if (std.fs.path.isAbsolute(theme_path)) {
        if (fsutil.readFilePathAlloc(io, theme_path, allocator, 2 * 1024 * 1024)) |bytes| return bytes else |err| switch (err) {
            error.FileNotFound, error.IsDir => return null,
            else => |e| return e,
        }
    }
    var vault_dir = fsutil.openDirPath(io, vault_path, .{}) catch return null;
    defer vault_dir.close(io);
    if (fsutil.readFileAlloc(vault_dir, io, theme_path, allocator, 2 * 1024 * 1024)) |bytes| return bytes else |err| switch (err) {
        error.FileNotFound, error.IsDir => {},
        else => |e| return e,
    }
    if (fsutil.readFilePathAlloc(io, theme_path, allocator, 2 * 1024 * 1024)) |bytes| return bytes else |err| switch (err) {
        error.FileNotFound, error.IsDir => return null,
        else => |e| return e,
    }
}

fn copyThemeAssets(allocator: std.mem.Allocator, io: std.Io, theme_dir: std.Io.Dir, out_dir: std.Io.Dir) !void {
    var walker = try theme_dir.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory) continue;
        if (std.mem.eql(u8, entry.path, "style.css")) continue;
        if (std.mem.eql(u8, entry.path, "page.html")) continue;
        _ = try theme_dir.updateFile(io, entry.path, out_dir, entry.path, .{});
    }
}

fn folderSlug(allocator: std.mem.Allocator, folder: []const u8) ![]const u8 {
    if (folder.len == 0) return allocator.dupe(u8, "root");
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var it = std.mem.splitScalar(u8, folder, '/');
    var first = true;
    while (it.next()) |segment| {
        if (segment.len == 0) continue;
        if (!first) try out.append(allocator, '/');
        first = false;
        try out.appendSlice(allocator, try slug.slugify(allocator, segment));
    }
    if (out.items.len == 0) try out.appendSlice(allocator, "root");
    return out.toOwnedSlice(allocator);
}

fn rootPrefix(allocator: std.mem.Allocator, page_path: []const u8) ![]const u8 {
    const clean = std.mem.trim(u8, page_path, "/");
    if (clean.len == 0) return allocator.dupe(u8, "");
    var depth: usize = 0;
    var it = std.mem.splitScalar(u8, clean, '/');
    while (it.next()) |segment| {
        if (segment.len > 0) depth += 1;
    }
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(allocator, depth * 3);
    var i: usize = 0;
    while (i < depth) : (i += 1) try out.appendSlice(allocator, "../");
    return out.toOwnedSlice(allocator);
}

fn noteWord(count: usize) []const u8 {
    return if (count == 1) "note" else "notes";
}

fn appendHtml(out: *std.ArrayList(u8), allocator: std.mem.Allocator, text: []const u8) !void {
    var start: usize = 0;
    for (text, 0..) |ch, i| {
        const rep: ?[]const u8 = switch (ch) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            '"' => "&quot;",
            '\'' => "&#39;",
            else => null,
        };
        if (rep) |r| {
            if (i > start) try out.appendSlice(allocator, text[start..i]);
            try out.appendSlice(allocator, r);
            start = i + 1;
        }
    }
    if (start < text.len) try out.appendSlice(allocator, text[start..]);
}

fn appendHtmlAttr(out: *std.ArrayList(u8), allocator: std.mem.Allocator, text: []const u8) !void {
    try appendHtml(out, allocator, text);
}

fn appendJsonString(out: *std.ArrayList(u8), allocator: std.mem.Allocator, text: []const u8) !void {
    try out.append(allocator, '"');
    var start: usize = 0;
    for (text, 0..) |ch, i| {
        const rep: ?[]const u8 = switch (ch) {
            '\\' => "\\\\",
            '"' => "\\\"",
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            else => null,
        };
        if (rep) |r| {
            if (i > start) try out.appendSlice(allocator, text[start..i]);
            try out.appendSlice(allocator, r);
            start = i + 1;
        } else if (ch < 0x20) {
            if (i > start) try out.appendSlice(allocator, text[start..i]);
            try out.print(allocator, "\\u{x:0>4}", .{ch});
            start = i + 1;
        }
    }
    if (start < text.len) try out.appendSlice(allocator, text[start..]);
    try out.append(allocator, '"');
}

fn excerpt(body: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, body, " \t\r\n");
    return trimmed[0..@min(trimmed.len, 240)];
}

fn excerptClean(body: []const u8) []const u8 {
    var start: usize = 0;
    const trimmed = std.mem.trimStart(u8, body, " \t\r\n");
    if (std.mem.startsWith(u8, trimmed, "#")) {
        if (std.mem.indexOfScalar(u8, trimmed, '\n')) |nl| {
            start = nl + 1;
        }
    }
    const rest = std.mem.trimStart(u8, body[start..], " \t\r\n");
    return rest[0..@min(rest.len, 200)];
}

fn isExternal(value: []const u8) bool {
    return std.mem.startsWith(u8, value, "http://") or std.mem.startsWith(u8, value, "https://") or std.mem.startsWith(u8, value, "mailto:") or std.mem.startsWith(u8, value, "#");
}

test "render inline wikilink" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const target = model.Note{ .path = "Target.md", .stem = "Target", .folder = "", .source = "", .body = "", .body_start_line = 1, .title = "Target", .description = null, .slug_base = "target", .slug = "target" };
    var source = model.Note{ .path = "Source.md", .stem = "Source", .folder = "", .source = "", .body = "", .body_start_line = 1, .title = "Source", .description = null, .slug_base = "source", .slug = "source" };
    try source.links.append(allocator, .{ .raw = "Target|that note", .target = "Target", .alias = "that note", .line = 1, .embed = false, .resolved_note = 0 });
    var notes_arr = [_]model.Note{ target, source };
    var assets_arr = [_]model.Asset{};
    var link_idx: usize = 0;
    var asset_idx: usize = 0;
    var out: std.ArrayList(u8) = .empty;
    try renderInline(&out, allocator, &notes_arr[1], &notes_arr, &assets_arr, "", "See [[Target|that note]] here", &link_idx, &asset_idx);
    const result = out.items;
    try std.testing.expect(std.mem.indexOf(u8, result, "that note") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "href=\"target/\"") != null);
}

test "standalone note embed is block-level html" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const target = model.Note{ .path = "Target.md", .stem = "Target", .folder = "", .source = "", .body = "Preview body.", .body_start_line = 1, .title = "Target", .description = null, .slug_base = "target", .slug = "target" };
    var source = model.Note{ .path = "Source.md", .stem = "Source", .folder = "", .source = "", .body = "![[Target]]\n", .body_start_line = 1, .title = "Source", .description = null, .slug_base = "source", .slug = "source" };
    try source.links.append(allocator, .{ .raw = "Target", .target = "Target", .alias = "Target", .line = 1, .embed = true, .resolved_note = 0 });
    var notes_arr = [_]model.Note{ target, source };
    var assets_arr = [_]model.Asset{};

    const result = try renderMarkdown(allocator, &notes_arr[1], &notes_arr, &assets_arr, "");
    try std.testing.expect(std.mem.indexOf(u8, result, "<blockquote class=\"embed\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "<p><blockquote") == null);
}

test "inline tags link to tag pages" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var note = model.Note{ .path = "Source.md", .stem = "Source", .folder = "", .source = "", .body = "", .body_start_line = 1, .title = "Source", .description = null, .slug_base = "source", .slug = "source" };
    var notes_arr = [_]model.Note{note};
    var assets_arr = [_]model.Asset{};
    var link_idx: usize = 0;
    var asset_idx: usize = 0;
    var out: std.ArrayList(u8) = .empty;
    try renderInline(&out, allocator, &note, &notes_arr, &assets_arr, "../", "Tagged #Zig/Build note", &link_idx, &asset_idx);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "href=\"../tags/zig-build/\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, ">#Zig/Build</a>") != null);
}

test "local markdown links use resolved asset paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var note = model.Note{ .path = "docs/Source.md", .stem = "Source", .folder = "docs", .source = "", .body = "", .body_start_line = 1, .title = "Source", .description = null, .slug_base = "source", .slug = "docs/source" };
    try note.asset_refs.append(allocator, .{ .raw = "../assets/file.pdf", .line = 1, .resolved_asset = 0 });
    var notes_arr = [_]model.Note{note};
    var assets_arr = [_]model.Asset{.{ .path = "assets/file.pdf", .referenced = true }};
    var link_idx: usize = 0;
    var asset_idx: usize = 0;
    var out: std.ArrayList(u8) = .empty;
    try renderInline(&out, allocator, &notes_arr[0], &notes_arr, &assets_arr, "../../", "Read [the file](../assets/file.pdf)", &link_idx, &asset_idx);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "href=\"../../assets/file.pdf\"") != null);
}
