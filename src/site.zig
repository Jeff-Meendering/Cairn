const std = @import("std");
const Config = @import("config.zig").Config;
const Diagnostics = @import("diagnostics.zig").Diagnostics;
const fsutil = @import("fsutil.zig");
const paths = @import("paths.zig");
const incremental = @import("incremental.zig");
const value_mod = @import("value.zig");
const template = @import("template/engine.zig");
const markdown = @import("markdown/markdown.zig");
const shortcode = @import("markdown/shortcode.zig");
const defaults = @import("defaults.zig");
const layouts = @import("layouts.zig");
const content = @import("content.zig");
const outputs = @import("outputs.zig");

const Value = value_mod.Value;

pub const BuildOptions = struct {
    site_root: []const u8 = ".",
    out_dir: []const u8 = "public",
    config: Config,
    build_drafts: bool = false,
    build_future: bool = false,
    minify: bool = false,
    parallel: bool = true,
};

pub const BuildSummary = struct {
    pages_written: usize = 0,
    static_copied: usize = 0,
    bundle_assets_copied: usize = 0,
    aliases_written: usize = 0,
    incremental_skipped: usize = 0,
    warnings: usize = 0,
};

const AssetRegistry = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    /// Map clean asset path (e.g. "css/style.css") -> { fingerprinted_rel_path, bytes }
    entries: std.StringHashMapUnmanaged(Entry) = .empty,

    const Entry = struct {
        fingerprinted_rel: []const u8, // e.g. "css/style.1a2b3c4d.css"
        url: []const u8, // e.g. "/css/style.1a2b3c4d.css"
        bytes: []const u8,
        hash: u64,
    };

    fn loadFromSite(allocator: std.mem.Allocator, io: std.Io, static_files: []const content.StaticFile) !AssetRegistry {
        var reg = AssetRegistry{ .allocator = allocator, .io = io };

        // Register built-in default CSS & search JS first (site/theme static files override)
        try reg.putBytes("css/style.css", defaults.default_style_css);
        try reg.putBytes("js/search.js", defaults.default_search_js);

        for (static_files) |sf| {
            var dir = fsutil.openDirPath(io, sf.abs_root, .{}) catch continue;
            defer dir.close(io);
            const data = fsutil.readFileAlloc(dir, io, sf.rel_path, allocator, 32 * 1024 * 1024) catch continue;
            try reg.putBytes(sf.rel_path, data);
        }
        return reg;
    }

    fn putBytes(self: *AssetRegistry, rel_path: []const u8, bytes: []const u8) !void {
        const clean = std.mem.trimStart(u8, rel_path, "/");
        const h = std.hash.Wyhash.hash(0, bytes);
        const ext = std.fs.path.extension(clean);
        const stem = clean[0 .. clean.len - ext.len];
        const hash32: u32 = @truncate(h);
        const fp_rel = try std.fmt.allocPrint(self.allocator, "{s}.{x:0>8}{s}", .{ stem, hash32, ext });
        const fp_url = try std.fmt.allocPrint(self.allocator, "/{s}", .{fp_rel});
        try self.entries.put(self.allocator, try self.allocator.dupe(u8, clean), .{
            .fingerprinted_rel = fp_rel,
            .url = fp_url,
            .bytes = bytes,
            .hash = h,
        });
    }

    fn lookupFingerprint(self: *const AssetRegistry, path: []const u8) ?[]const u8 {
        const clean = std.mem.trimStart(u8, path, "/");
        const entry = self.entries.get(clean) orelse return null;
        return entry.url;
    }
};

fn templateFunctionHook(
    ctx_ptr: ?*const anyopaque,
    allocator: std.mem.Allocator,
    name: []const u8,
    args: []const Value,
) anyerror!?Value {
    if (std.mem.eql(u8, name, "fingerprint")) {
        if (args.len < 1) return .{ .string = "" };
        const raw = args[0].asString() orelse return .{ .string = "" };
        const reg: *const AssetRegistry = @ptrCast(@alignCast(ctx_ptr.?));
        if (reg.lookupFingerprint(raw)) |fp_url| {
            return .{ .string = try allocator.dupe(u8, fp_url) };
        }
        const trimmed = std.mem.trimStart(u8, raw, "/");
        return .{ .string = try std.fmt.allocPrint(allocator, "/{s}", .{trimmed}) };
    }
    return null;
}

const RenderJob = struct {
    manifest_key: []const u8,
    output_path: []const u8,
    template_name: []const u8,
    context: Value,
    dep_hash: u64,
    // Filled by worker
    rendered_html: ?[]u8 = null,
    err_info: ?template.ErrorInfo = null,
    failed: bool = false,
};

pub fn buildSite(allocator: std.mem.Allocator, io: std.Io, options: BuildOptions, diagnostics: *Diagnostics) !BuildSummary {
    var summary = BuildSummary{};

    // 1. Load templates (defaults -> theme -> site layouts)
    var loaded_templates = try layouts.loadAll(
        allocator,
        io,
        options.site_root,
        options.config.theme,
        options.config.base_url,
        diagnostics,
    );

    // 2. Load content, data, static files, sections, taxonomies
    var site = try content.loadSite(allocator, io, options.site_root, options.config, .{
        .build_drafts = options.build_drafts,
        .build_future = options.build_future,
    }, diagnostics);

    // 3. Load incremental manifest & check full-site fast path BEFORE reading static assets or rendering Markdown
    var manifest = incremental.Manifest.load(allocator, io, options.out_dir);
    var out_dir = try fsutil.prepareOutputDir(io, options.out_dir);
    defer out_dir.close(io);

    const site_input_hash = computeSiteInputHash(&options, loaded_templates.templates_hash, &site);
    const total_expected_pages = countExpectedPages(&site);
    if (canSkipWholeSite(io, out_dir, &manifest, site_input_hash, &site.config)) {
        summary.pages_written = total_expected_pages;
        summary.incremental_skipped = total_expected_pages;
        summary.warnings = diagnostics.warningCount();
        return summary;
    }

    // 4. Build asset fingerprinting registry and attach function hook to template engine
    var asset_reg = try AssetRegistry.loadFromSite(allocator, io, site.static_files);
    loaded_templates.engine.fn_hook = templateFunctionHook;
    loaded_templates.engine.fn_hook_ctx = &asset_reg;

    // Compute global dependency hash for per-page incremental invalidation
    const global_hash = computeGlobalHash(&options.config, loaded_templates.templates_hash, site.data_hash, site.structure_hash, &asset_reg, options.minify);

    // 5. Render markdown + shortcodes for all pages (parallel across threads with per-task arenas & diagnostics)
    const pre_site_val = try site.buildSiteValue(allocator);
    try renderMarkdownParallel(allocator, &site, &loaded_templates.engine, pre_site_val, options.parallel, diagnostics);
    if (diagnostics.hasErrors()) return error.BuildFailed;

    // Rebuild site Value now that summaries, TOC, word counts, and HTML are populated
    const site_val = try site.buildSiteValue(allocator);

    var valid_keys = std.StringHashMap(void).init(allocator);
    defer valid_keys.deinit();

    // 6. Build list of HTML template render jobs
    var jobs: std.ArrayList(RenderJob) = .empty;
    var sitemap_entries: std.ArrayList(outputs.SitemapEntry) = .empty;

    // 6a. Regular single pages
    for (site.regular_pages) |pi| {
        const page = &site.pages[pi];
        const tmpl_name = try layouts.resolveSingle(allocator, &loaded_templates.engine, page.section, page.page_type, page.layout);
        var ctx = Value.emptyMap();
        try ctx.put(allocator, "site", site_val);
        try ctx.put(allocator, "page", try page.toFullValue(allocator, site.pages));

        const mkey = try std.fmt.allocPrint(allocator, "page:{s}", .{page.source_path});
        const job_hash = mixHash(global_hash, page.content_hash);
        try valid_keys.put(mkey, {});
        try sitemap_entries.append(allocator, .{ .url = page.url, .lastmod = page.lastmod orelse page.date });

        if (manifest.canSkip(io, out_dir, mkey, job_hash, page.output_path)) {
            summary.incremental_skipped += 1;
            summary.pages_written += 1;
        } else {
            try jobs.append(allocator, .{
                .manifest_key = mkey,
                .output_path = page.output_path,
                .template_name = tmpl_name,
                .context = ctx,
                .dep_hash = job_hash,
            });
        }
    }

    // 6b. Home page (+ pagination)
    {
        const home_tmpl = layouts.resolveHome(&loaded_templates.engine);
        const home_page_val = if (site.home_page) |hi|
            try site.pages[hi].toFullValue(allocator, site.pages)
        else blk: {
            var m = Value.emptyMap();
            try m.put(allocator, "title", .{ .string = site.config.title });
            try m.put(allocator, "url", .{ .string = "/" });
            try m.put(allocator, "description", .{ .string = site.config.description });
            try m.put(allocator, "content", .{ .safe_string = "" });
            break :blk m;
        };
        const home_extra_hash: u64 = if (site.home_page) |hi| site.pages[hi].content_hash else 0;
        try appendPaginatedJobs(
            allocator,
            io,
            out_dir,
            &manifest,
            &valid_keys,
            &jobs,
            &summary,
            site_val,
            home_page_val,
            home_tmpl,
            "",
            site.regular_pages,
            site.pages,
            site.config.paginate,
            mixHash(global_hash, home_extra_hash),
        );
        try sitemap_entries.append(allocator, .{ .url = "/", .lastmod = null });
    }

    // 6c. Section pages (+ pagination)
    var sec_it = site.sections.iterator();
    while (sec_it.next()) |entry| {
        const sec = entry.value_ptr.*;
        const layout_ovr = if (sec.index_page) |si| site.pages[si].layout else null;
        const sec_tmpl = try layouts.resolveSection(allocator, &loaded_templates.engine, sec.path, layout_ovr);
        const sec_page_val = if (sec.index_page) |si|
            try site.pages[si].toFullValue(allocator, site.pages)
        else blk: {
            var m = Value.emptyMap();
            try m.put(allocator, "title", .{ .string = sec.title });
            try m.put(allocator, "url", .{ .string = sec.url });
            try m.put(allocator, "section", .{ .string = sec.path });
            try m.put(allocator, "content", .{ .safe_string = "" });
            break :blk m;
        };
        const sec_extra_hash: u64 = if (sec.index_page) |si| site.pages[si].content_hash else 0;
        try appendPaginatedJobs(
            allocator,
            io,
            out_dir,
            &manifest,
            &valid_keys,
            &jobs,
            &summary,
            site_val,
            sec_page_val,
            sec_tmpl,
            sec.path,
            sec.pages.items,
            site.pages,
            site.config.paginate,
            mixHash(global_hash, sec_extra_hash),
        );
        try sitemap_entries.append(allocator, .{ .url = sec.url, .lastmod = null });
    }

    // 6d. Taxonomy & term pages
    var tax_it = site.taxonomies.iterator();
    while (tax_it.next()) |tentry| {
        const tax = tentry.value_ptr.*;
        const tax_tmpl = try layouts.resolveTaxonomy(allocator, &loaded_templates.engine, tax.plural);
        const term_tmpl = try layouts.resolveTerm(allocator, &loaded_templates.engine, tax.plural, tax.singular);

        var terms_val = Value.emptyList();
        var term_it = tax.terms.iterator();
        while (term_it.next()) |te| {
            var tm = Value.emptyMap();
            try tm.put(allocator, "name", .{ .string = te.value_ptr.name });
            try tm.put(allocator, "slug", .{ .string = te.value_ptr.slug });
            try tm.put(allocator, "url", .{ .string = te.value_ptr.url });
            try tm.put(allocator, "count", .{ .int_val = @intCast(te.value_ptr.pages.items.len) });
            try terms_val.list.append(allocator, tm);

            // Individual term page (+ pagination)
            var term_page = Value.emptyMap();
            try term_page.put(allocator, "title", .{ .string = te.value_ptr.name });
            try term_page.put(allocator, "url", .{ .string = te.value_ptr.url });
            try term_page.put(allocator, "taxonomy", .{ .string = tax.plural });
            try term_page.put(allocator, "content", .{ .safe_string = "" });

            const term_prefix = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ tax.plural, te.value_ptr.slug });
            try appendPaginatedJobs(
                allocator,
                io,
                out_dir,
                &manifest,
                &valid_keys,
                &jobs,
                &summary,
                site_val,
                term_page,
                term_tmpl,
                term_prefix,
                te.value_ptr.pages.items,
                site.pages,
                site.config.paginate,
                global_hash,
            );
            try sitemap_entries.append(allocator, .{ .url = te.value_ptr.url, .lastmod = null });
        }

        // Taxonomy overview page: /<plural>/index.html
        var tax_page = Value.emptyMap();
        try tax_page.put(allocator, "title", .{ .string = try content.humanizeName(allocator, tax.plural) });
        try tax_page.put(allocator, "url", .{ .string = tax.url });
        try tax_page.put(allocator, "content", .{ .safe_string = "" });

        var tctx = Value.emptyMap();
        try tctx.put(allocator, "site", site_val);
        try tctx.put(allocator, "page", tax_page);
        try tctx.put(allocator, "terms", terms_val);

        const tax_out = try std.fmt.allocPrint(allocator, "{s}/index.html", .{tax.plural});
        const tax_key = try std.fmt.allocPrint(allocator, "tax:{s}", .{tax.plural});
        try valid_keys.put(tax_key, {});
        if (manifest.canSkip(io, out_dir, tax_key, global_hash, tax_out)) {
            summary.incremental_skipped += 1;
            summary.pages_written += 1;
        } else {
            try jobs.append(allocator, .{
                .manifest_key = tax_key,
                .output_path = tax_out,
                .template_name = tax_tmpl,
                .context = tctx,
                .dep_hash = global_hash,
            });
        }
    }

    // 6e. 404.html & /search/index.html
    {
        var p404 = Value.emptyMap();
        try p404.put(allocator, "title", .{ .string = "404 Not Found" });
        try p404.put(allocator, "url", .{ .string = "/404.html" });
        var ctx404 = Value.emptyMap();
        try ctx404.put(allocator, "site", site_val);
        try ctx404.put(allocator, "page", p404);
        const k404 = "special:404";
        try valid_keys.put(k404, {});
        if (manifest.canSkip(io, out_dir, k404, global_hash, "404.html")) {
            summary.incremental_skipped += 1;
            summary.pages_written += 1;
        } else {
            try jobs.append(allocator, .{
                .manifest_key = k404,
                .output_path = "404.html",
                .template_name = layouts.resolve404(&loaded_templates.engine),
                .context = ctx404,
                .dep_hash = global_hash,
            });
        }

        if (site.config.enable_search and loaded_templates.engine.hasTemplate("search.html")) {
            var ps = Value.emptyMap();
            try ps.put(allocator, "title", .{ .string = "Search" });
            try ps.put(allocator, "url", .{ .string = "/search/" });
            var ctxs = Value.emptyMap();
            try ctxs.put(allocator, "site", site_val);
            try ctxs.put(allocator, "page", ps);
            const ks = "special:search";
            try valid_keys.put(ks, {});
            if (manifest.canSkip(io, out_dir, ks, global_hash, "search/index.html")) {
                summary.incremental_skipped += 1;
                summary.pages_written += 1;
            } else {
                try jobs.append(allocator, .{
                    .manifest_key = ks,
                    .output_path = "search/index.html",
                    .template_name = "search.html",
                    .context = ctxs,
                    .dep_hash = global_hash,
                });
            }
        }
    }

    // 7. Execute all HTML template render jobs in parallel with per-task arena allocators!
    try executeRenderJobsParallel(&loaded_templates.engine, jobs.items, options.minify, options.parallel);

    // Write rendered outputs & update manifest
    for (jobs.items) |*job| {
        if (job.failed) {
            if (job.err_info) |ei| {
                try diagnostics.errAt("template-render", ei.template_name, ei.line, ei.column, ei.message);
            } else {
                try diagnostics.err("template-render", job.template_name, null, "Template rendering failed");
            }
            continue;
        }
        if (job.rendered_html) |html| {
            defer std.heap.smp_allocator.free(html);
            try fsutil.writeFileCreatingParents(out_dir, io, job.output_path, html);
            try manifest.update(allocator, job.manifest_key, job.dep_hash, job.output_path);
            summary.pages_written += 1;
        }
    }

    if (diagnostics.hasErrors()) return error.BuildFailed;

    // 8. Write static assets + fingerprinted assets
    var asset_it = asset_reg.entries.iterator();
    while (asset_it.next()) |aentry| {
        const clean_rel = aentry.key_ptr.*;
        const entry = aentry.value_ptr.*;

        // Write normal path (e.g. css/style.css)
        const skey = try std.fmt.allocPrint(allocator, "static:{s}", .{clean_rel});
        try valid_keys.put(skey, {});
        if (!manifest.canSkip(io, out_dir, skey, entry.hash, clean_rel)) {
            try fsutil.writeFileCreatingParents(out_dir, io, clean_rel, entry.bytes);
            try manifest.update(allocator, skey, entry.hash, clean_rel);
            summary.static_copied += 1;
        }

        // Write fingerprinted path (e.g. css/style.<hash>.css)
        const fpkey = try std.fmt.allocPrint(allocator, "fp:{s}", .{clean_rel});
        try valid_keys.put(fpkey, {});
        if (!manifest.canSkip(io, out_dir, fpkey, entry.hash, entry.fingerprinted_rel)) {
            if (manifest.previousOutput(fpkey)) |old_fp| {
                if (!std.mem.eql(u8, old_fp, entry.fingerprinted_rel)) {
                    fsutil.deleteFileIfExists(out_dir, io, old_fp) catch {};
                }
            }
            try fsutil.writeFileCreatingParents(out_dir, io, entry.fingerprinted_rel, entry.bytes);
            try manifest.update(allocator, fpkey, entry.hash, entry.fingerprinted_rel);
        }
    }

    // 9. Copy colocated leaf/branch bundle assets
    const content_dir_path = try std.fs.path.join(allocator, &.{ options.site_root, "content" });
    if (fsutil.openDirPath(io, content_dir_path, .{})) |cdir_val| {
        var content_dir = cdir_val;
        defer content_dir.close(io);
        for (site.pages) |page| {
            for (page.bundle_assets) |ba| {
                const bkey = try std.fmt.allocPrint(allocator, "bundle:{s}", .{ba.source_path});
                try valid_keys.put(bkey, {});
                if (!manifest.canSkip(io, out_dir, bkey, ba.hash, ba.dest_path)) {
                    const bytes = try fsutil.readFileAlloc(content_dir, io, ba.source_path, allocator, 64 * 1024 * 1024);
                    try fsutil.writeFileCreatingParents(out_dir, io, ba.dest_path, bytes);
                    try manifest.update(allocator, bkey, ba.hash, ba.dest_path);
                    summary.bundle_assets_copied += 1;
                }
            }
        }
    } else |_| {}

    // 10. Generate alias redirect HTML pages
    for (site.pages) |page| {
        for (page.aliases) |alias_raw| {
            const clean = std.mem.trim(u8, alias_raw, "/");
            if (clean.len == 0) continue;
            const alias_out = if (std.mem.endsWith(u8, clean, ".html"))
                try allocator.dupe(u8, clean)
            else
                try std.fmt.allocPrint(allocator, "{s}/index.html", .{clean});
            const akey = try std.fmt.allocPrint(allocator, "alias:{s}", .{alias_out});
            const ahash = std.hash.Wyhash.hash(0, page.url);
            try valid_keys.put(akey, {});
            if (!manifest.canSkip(io, out_dir, akey, ahash, alias_out)) {
                const redirect_html = try outputs.generateAliasRedirect(allocator, page.url);
                try fsutil.writeFileCreatingParents(out_dir, io, alias_out, redirect_html);
                try manifest.update(allocator, akey, ahash, alias_out);
            }
            summary.aliases_written += 1;
        }
    }

    // 11. Generate RSS feeds (site + per-section), sitemap.xml, robots.txt, search-index.json
    if (site.config.enable_rss) {
        const all_items = try buildFeedItems(allocator, site.regular_pages, site.pages);
        const site_rss = try outputs.generateRss(allocator, site.config, site.config.title, "/rss.xml", all_items);
        try fsutil.writeFileCreatingParents(out_dir, io, "rss.xml", site_rss);

        var s_it = site.sections.iterator();
        while (s_it.next()) |entry| {
            const sec = entry.value_ptr.*;
            const sec_items = try buildFeedItems(allocator, sec.pages.items, site.pages);
            const feed_title = try std.fmt.allocPrint(allocator, "{s} · {s}", .{ sec.title, site.config.title });
            const feed_url = try std.fmt.allocPrint(allocator, "/{s}/rss.xml", .{sec.path});
            const feed_out = try std.fmt.allocPrint(allocator, "{s}/rss.xml", .{sec.path});
            const sec_rss = try outputs.generateRss(allocator, site.config, feed_title, feed_url, sec_items);
            try fsutil.writeFileCreatingParents(out_dir, io, feed_out, sec_rss);
        }
    }

    if (site.config.enable_sitemap) {
        const sitemap_xml = try outputs.generateSitemap(allocator, site.config, sitemap_entries.items);
        try fsutil.writeFileCreatingParents(out_dir, io, "sitemap.xml", sitemap_xml);
    }

    if (site.config.enable_robots) {
        const robots = try outputs.generateRobotsTxt(allocator, site.config);
        try fsutil.writeFileCreatingParents(out_dir, io, "robots.txt", robots);
    }

    if (site.config.enable_search) {
        var recs: std.ArrayList(outputs.SearchRecord) = .empty;
        for (site.regular_pages) |pi| {
            const p = &site.pages[pi];
            const tags = p.taxonomies.get("tags") orelse &.{};
            try recs.append(allocator, .{
                .title = p.title,
                .url = p.url,
                .section = p.section,
                .date = p.date,
                .description = p.description,
                .tags = tags,
                .toc = p.toc,
                .body = p.plain_text,
            });
        }
        const search_json = try outputs.generateSearchIndex(allocator, recs.items);
        try fsutil.writeFileCreatingParents(out_dir, io, "search-index.json", search_json);
    }

    // 12. Record global site hash, prune stale outputs & persist manifest
    try valid_keys.put("site:global", {});
    try manifest.update(allocator, "site:global", site_input_hash, "index.html");
    _ = try manifest.removeStale(allocator, io, out_dir, &valid_keys);
    try manifest.save(allocator, io, out_dir);

    summary.warnings = diagnostics.warningCount();
    return summary;
}

fn buildFeedItems(allocator: std.mem.Allocator, indices: []const usize, pages: []const content.Page) ![]outputs.FeedItem {
    var items: std.ArrayList(outputs.FeedItem) = .empty;
    for (indices) |pi| {
        const p = &pages[pi];
        try items.append(allocator, .{
            .title = p.title,
            .url = p.url,
            .description = if (p.description.len > 0) p.description else p.summary_html,
            .content_html = p.html,
            .date = p.date,
        });
    }
    return items.toOwnedSlice(allocator);
}

fn appendPaginatedJobs(
    allocator: std.mem.Allocator,
    io: std.Io,
    out_dir: std.Io.Dir,
    manifest: *incremental.Manifest,
    valid_keys: *std.StringHashMap(void),
    jobs: *std.ArrayList(RenderJob),
    summary: *BuildSummary,
    site_val: Value,
    base_page_val: Value,
    template_name: []const u8,
    url_prefix: []const u8, // "" for home, "blog" for blog, "tags/zig" for term
    page_indices: []const usize,
    all_pages: []const content.Page,
    paginate: usize,
    dep_hash: u64,
) !void {
    const per_page: usize = if (paginate > 0) paginate else @max(page_indices.len, 1);
    const total_pages: usize = if (page_indices.len == 0) 1 else (page_indices.len + per_page - 1) / per_page;

    for (0..total_pages) |p_idx| {
        const page_num = p_idx + 1;
        const start = p_idx * per_page;
        const end = @min(start + per_page, page_indices.len);

        var slice_val = Value.emptyList();
        if (start < end) {
            for (page_indices[start..end]) |pi| {
                try slice_val.list.append(allocator, try all_pages[pi].toSummaryValue(allocator));
            }
        }

        const prev_url: ?[]const u8 = if (page_num > 1)
            try paginatedUrl(allocator, url_prefix, page_num - 1)
        else
            null;
        const next_url: ?[]const u8 = if (page_num < total_pages)
            try paginatedUrl(allocator, url_prefix, page_num + 1)
        else
            null;

        var pag = Value.emptyMap();
        try pag.put(allocator, "pages", slice_val);
        try pag.put(allocator, "page_number", .{ .int_val = @intCast(page_num) });
        try pag.put(allocator, "total_pages", .{ .int_val = @intCast(total_pages) });
        try pag.put(allocator, "total_items", .{ .int_val = @intCast(page_indices.len) });
        try pag.put(allocator, "has_prev", .{ .bool_val = prev_url != null });
        try pag.put(allocator, "has_next", .{ .bool_val = next_url != null });
        if (prev_url) |pu| try pag.put(allocator, "prev", .{ .string = pu });
        if (next_url) |nu| try pag.put(allocator, "next", .{ .string = nu });

        var ctx = Value.emptyMap();
        try ctx.put(allocator, "site", site_val);
        try ctx.put(allocator, "page", base_page_val);
        try ctx.put(allocator, "paginator", pag);
        try ctx.put(allocator, "pages", slice_val);

        const out_path = try paginatedOutPath(allocator, url_prefix, page_num);
        const mkey = try std.fmt.allocPrint(allocator, "list:{s}:{d}", .{ url_prefix, page_num });
        try valid_keys.put(mkey, {});

        if (manifest.canSkip(io, out_dir, mkey, dep_hash, out_path)) {
            summary.incremental_skipped += 1;
            summary.pages_written += 1;
        } else {
            try jobs.append(allocator, .{
                .manifest_key = mkey,
                .output_path = out_path,
                .template_name = template_name,
                .context = ctx,
                .dep_hash = dep_hash,
            });
        }
    }
}

fn paginatedUrl(allocator: std.mem.Allocator, prefix: []const u8, page_num: usize) ![]u8 {
    if (page_num <= 1) {
        if (prefix.len == 0) return allocator.dupe(u8, "/");
        return std.fmt.allocPrint(allocator, "/{s}/", .{prefix});
    }
    if (prefix.len == 0) return std.fmt.allocPrint(allocator, "/page/{d}/", .{page_num});
    return std.fmt.allocPrint(allocator, "/{s}/page/{d}/", .{ prefix, page_num });
}

fn paginatedOutPath(allocator: std.mem.Allocator, prefix: []const u8, page_num: usize) ![]u8 {
    if (page_num <= 1) {
        if (prefix.len == 0) return allocator.dupe(u8, "index.html");
        return std.fmt.allocPrint(allocator, "{s}/index.html", .{prefix});
    }
    if (prefix.len == 0) return std.fmt.allocPrint(allocator, "page/{d}/index.html", .{page_num});
    return std.fmt.allocPrint(allocator, "{s}/page/{d}/index.html", .{ prefix, page_num });
}

fn renderMarkdownInnerCb(allocator: std.mem.Allocator, raw: []const u8) anyerror![]u8 {
    const r = try markdown.render(allocator, raw, .{});
    return allocator.dupe(u8, r.html);
}

fn renderMarkdownParallel(
    allocator: std.mem.Allocator,
    site: *content.Site,
    engine: *const template.Engine,
    site_val: Value,
    parallel: bool,
    diagnostics: *Diagnostics,
) !void {
    if (site.pages.len == 0) return;

    const WorkerCtx = struct {
        pages: []content.Page,
        engine: *const template.Engine,
        site_val: Value,
        raw_html: bool,
        summary_length: usize,
        next_idx: std.atomic.Value(usize),
        results: []MarkdownOut,

        const DiagCopy = struct {
            is_err: bool,
            code: []const u8,
            path: []const u8,
            line: ?usize,
            column: ?usize,
            message: []const u8,
        };

        const MarkdownOut = struct {
            html: []const u8 = "",
            summary_html: []const u8 = "",
            plain_text: []const u8 = "",
            toc: []const markdown.TocEntry = &.{},
            word_count: usize = 0,
            reading_time: usize = 0,
            diags: []const DiagCopy = &.{},
            failed: bool = false,
        };

        fn worker(self: *@This()) void {
            const smp = std.heap.smp_allocator;
            while (true) {
                const idx = self.next_idx.fetchAdd(1, .monotonic);
                if (idx >= self.pages.len) break;

                var task_arena = std.heap.ArenaAllocator.init(smp);
                defer task_arena.deinit();
                const ta = task_arena.allocator();

                const page = &self.pages[idx];
                var local_diag = Diagnostics.init(ta);

                var base_ctx = Value.emptyMap();
                base_ctx.map.put(ta, "site", self.site_val) catch {
                    self.results[idx].failed = true;
                    continue;
                };
                const p_summary = page.toSummaryValue(ta) catch {
                    self.results[idx].failed = true;
                    continue;
                };
                base_ctx.map.put(ta, "page", p_summary) catch {
                    self.results[idx].failed = true;
                    continue;
                };

                const expanded = shortcode.expandShortcodes(ta, page.raw_body, .{
                    .engine = self.engine,
                    .base_context = base_ctx,
                    .source_path = page.source_path,
                    .diagnostics = &local_diag,
                    .render_markdown_fn = renderMarkdownInnerCb,
                }) catch |err| blk: {
                    local_diag.err("shortcode-expand", page.source_path, null, @errorName(err)) catch {};
                    self.results[idx].failed = true;
                    break :blk page.raw_body;
                };

                const md_res = markdown.render(ta, expanded, .{
                    .raw_html = self.raw_html,
                    .summary_length = self.summary_length,
                    .highlight_code = true,
                }) catch |err| {
                    local_diag.err("markdown-render", page.source_path, null, @errorName(err)) catch {};
                    self.results[idx].failed = true;
                    self.results[idx].diags = copyDiags(smp, &local_diag);
                    continue;
                };

                const toc_copy = smp.alloc(markdown.TocEntry, md_res.toc.len) catch {
                    self.results[idx].failed = true;
                    continue;
                };
                for (md_res.toc, 0..) |t, ti| {
                    toc_copy[ti] = .{
                        .level = t.level,
                        .id = smp.dupe(u8, t.id) catch "",
                        .text = smp.dupe(u8, t.text) catch "",
                    };
                }
                self.results[idx] = .{
                    .html = smp.dupe(u8, md_res.html) catch "",
                    .summary_html = smp.dupe(u8, md_res.summary_html) catch "",
                    .plain_text = smp.dupe(u8, md_res.plain_text) catch "",
                    .toc = toc_copy,
                    .word_count = md_res.word_count,
                    .reading_time = md_res.reading_time_minutes,
                    .diags = copyDiags(smp, &local_diag),
                    .failed = self.results[idx].failed or local_diag.hasErrors(),
                };
            }
        }

        fn copyDiags(smp: std.mem.Allocator, diag: *const Diagnostics) []const DiagCopy {
            if (diag.items.items.len == 0) return &.{};
            const out = smp.alloc(DiagCopy, diag.items.items.len) catch return &.{};
            for (diag.items.items, 0..) |d, i| {
                out[i] = .{
                    .is_err = d.severity == .err,
                    .code = smp.dupe(u8, d.code) catch "",
                    .path = smp.dupe(u8, d.path) catch "",
                    .line = d.line,
                    .column = d.column,
                    .message = smp.dupe(u8, d.message) catch "",
                };
            }
            return out;
        }
    };

    const results = try allocator.alloc(WorkerCtx.MarkdownOut, site.pages.len);
    for (results) |*r| r.* = .{};

    var ctx = WorkerCtx{
        .pages = site.pages,
        .engine = engine,
        .site_val = site_val,
        .raw_html = site.config.raw_html,
        .summary_length = site.config.summary_length,
        .next_idx = std.atomic.Value(usize).init(0),
        .results = results,
    };

    const thread_count = computeThreadCount(site.pages.len, parallel);
    if (thread_count <= 1) {
        ctx.worker();
    } else {
        var threads: [32]std.Thread = undefined;
        const spawned_count = @min(thread_count - 1, threads.len);
        var actual_spawned: usize = 0;
        for (0..spawned_count) |t| {
            threads[t] = std.Thread.spawn(.{}, WorkerCtx.worker, .{&ctx}) catch break;
            actual_spawned += 1;
        }
        ctx.worker();
        for (0..actual_spawned) |t| threads[t].join();
    }

    // Merge worker diagnostics and copy results into build allocator
    const smp = std.heap.smp_allocator;
    for (site.pages, 0..) |*page, idx| {
        const r = results[idx];
        for (r.diags) |d| {
            if (d.is_err) {
                try diagnostics.errAt(d.code, d.path, d.line, d.column, d.message);
            } else {
                try diagnostics.warn(d.code, d.path, d.line, d.message);
            }
            if (d.code.len > 0) smp.free(d.code);
            if (d.path.len > 0) smp.free(d.path);
            if (d.message.len > 0) smp.free(d.message);
        }
        if (r.diags.len > 0) smp.free(r.diags);
        if (r.failed and !diagnostics.hasErrors()) {
            try diagnostics.err("markdown-render", page.source_path, null, "Failed to render page markdown");
        }

        page.html = try allocator.dupe(u8, r.html);
        page.summary_html = try allocator.dupe(u8, r.summary_html);
        page.plain_text = try allocator.dupe(u8, r.plain_text);
        const toc_owned = try allocator.alloc(markdown.TocEntry, r.toc.len);
        for (r.toc, 0..) |t, ti| {
            toc_owned[ti] = .{
                .level = t.level,
                .id = try allocator.dupe(u8, t.id),
                .text = try allocator.dupe(u8, t.text),
            };
            if (t.id.len > 0) smp.free(t.id);
            if (t.text.len > 0) smp.free(t.text);
        }
        if (r.toc.len > 0) smp.free(r.toc);
        if (r.html.len > 0) smp.free(r.html);
        if (r.summary_html.len > 0) smp.free(r.summary_html);
        if (r.plain_text.len > 0) smp.free(r.plain_text);
        page.toc = toc_owned;
        page.word_count = r.word_count;
        page.reading_time = r.reading_time;
    }
}

fn executeRenderJobsParallel(
    engine: *const template.Engine,
    jobs: []RenderJob,
    minify: bool,
    parallel: bool,
) !void {
    if (jobs.len == 0) return;

    const WorkerCtx = struct {
        engine: *const template.Engine,
        jobs: []RenderJob,
        minify: bool,
        next_idx: std.atomic.Value(usize),

        fn worker(self: *@This()) void {
            const smp = std.heap.smp_allocator;
            while (true) {
                const idx = self.next_idx.fetchAdd(1, .monotonic);
                if (idx >= self.jobs.len) break;

                var task_arena = std.heap.ArenaAllocator.init(smp);
                defer task_arena.deinit();
                const ta = task_arena.allocator();

                const job = &self.jobs[idx];
                var err_info: template.ErrorInfo = .{};
                const raw_html = self.engine.render(ta, job.template_name, job.context, &err_info) catch {
                    job.failed = true;
                    job.err_info = err_info;
                    continue;
                };

                const final_html = if (self.minify)
                    outputs.minifyHtml(ta, raw_html) catch raw_html
                else
                    raw_html;

                job.rendered_html = smp.dupe(u8, final_html) catch {
                    job.failed = true;
                    continue;
                };
            }
        }
    };

    var ctx = WorkerCtx{
        .engine = engine,
        .jobs = jobs,
        .minify = minify,
        .next_idx = std.atomic.Value(usize).init(0),
    };

    const thread_count = computeThreadCount(jobs.len, parallel);
    if (thread_count <= 1) {
        ctx.worker();
    } else {
        var threads: [32]std.Thread = undefined;
        const spawned_count = @min(thread_count - 1, threads.len);
        var actual_spawned: usize = 0;
        for (0..spawned_count) |t| {
            threads[t] = std.Thread.spawn(.{}, WorkerCtx.worker, .{&ctx}) catch break;
            actual_spawned += 1;
        }
        ctx.worker();
        for (0..actual_spawned) |t| threads[t].join();
    }
}

fn computeThreadCount(job_count: usize, parallel: bool) usize {
    if (!parallel or job_count < 4) return 1;
    const cpus = std.Thread.getCpuCount() catch 1;
    return @min(@min(cpus, 16), job_count);
}

fn computeSiteInputHash(options: *const BuildOptions, templates_hash: u64, site: *const content.Site) u64 {
    var hasher = std.hash.Wyhash.init(0);
    hasher.update("cairn-site-v2");
    hashU64(&hasher, options.config.config_hash);
    hashU64(&hasher, templates_hash);
    hashU64(&hasher, site.data_hash);
    hashU64(&hasher, site.structure_hash);
    hasher.update(options.config.base_url);
    hasher.update(&.{
        if (options.minify) 1 else 0,
        if (options.build_drafts) 1 else 0,
        if (options.build_future) 1 else 0,
    });
    hashU64(&hasher, site.pages.len);
    for (site.pages) |p| {
        hasher.update(p.source_path);
        hasher.update(&.{0});
        hashU64(&hasher, p.content_hash);
        for (p.bundle_assets) |ba| {
            hasher.update(ba.dest_path);
            hashU64(&hasher, ba.hash);
        }
    }
    for (site.static_files) |sf| {
        hasher.update(sf.rel_path);
        hasher.update(&.{0});
        hashU64(&hasher, sf.hash);
    }
    return hasher.final();
}

fn canSkipWholeSite(io: std.Io, out_dir: std.Io.Dir, manifest: *const incremental.Manifest, site_input_hash: u64, config: *const Config) bool {
    if (!manifest.canSkip(io, out_dir, "site:global", site_input_hash, "index.html")) return false;
    if (!fsutil.pathExists(out_dir, io, "404.html")) return false;
    if (config.enable_rss and !fsutil.pathExists(out_dir, io, "rss.xml")) return false;
    if (config.enable_sitemap and !fsutil.pathExists(out_dir, io, "sitemap.xml")) return false;
    if (config.enable_robots and !fsutil.pathExists(out_dir, io, "robots.txt")) return false;
    if (config.enable_search and !fsutil.pathExists(out_dir, io, "search-index.json")) return false;
    return true;
}

fn countExpectedPages(site: *const content.Site) usize {
    const paginate = site.config.paginate;
    var count: usize = site.regular_pages.len;
    count += pageSliceCount(site.regular_pages.len, paginate); // home
    var sec_it = site.sections.iterator();
    while (sec_it.next()) |e| {
        count += pageSliceCount(e.value_ptr.pages.items.len, paginate);
    }
    var tax_it = site.taxonomies.iterator();
    while (tax_it.next()) |te| {
        count += 1; // taxonomy overview
        var term_it = te.value_ptr.terms.iterator();
        while (term_it.next()) |t| {
            count += pageSliceCount(t.value_ptr.pages.items.len, paginate);
        }
    }
    count += 1; // 404.html
    if (site.config.enable_search) count += 1; // search/index.html
    return count;
}

fn pageSliceCount(items: usize, paginate: usize) usize {
    if (paginate == 0 or items == 0) return 1;
    return (items + paginate - 1) / paginate;
}

fn computeGlobalHash(
    config: *const Config,
    templates_hash: u64,
    data_hash: u64,
    structure_hash: u64,
    asset_reg: *const AssetRegistry,
    minify: bool,
) u64 {
    var hasher = std.hash.Wyhash.init(0);
    hasher.update("cairn-v1");
    hashU64(&hasher, config.config_hash);
    hashU64(&hasher, templates_hash);
    hashU64(&hasher, data_hash);
    hashU64(&hasher, structure_hash);
    hasher.update(config.base_url);
    hasher.update(&.{if (minify) 1 else 0});
    var it = asset_reg.entries.iterator();
    while (it.next()) |e| {
        hasher.update(e.key_ptr.*);
        hashU64(&hasher, e.value_ptr.hash);
    }
    return hasher.final();
}

fn mixHash(a: u64, b: u64) u64 {
    var hasher = std.hash.Wyhash.init(a);
    hashU64(&hasher, b);
    return hasher.final();
}

fn hashU64(hasher: *std.hash.Wyhash, v: u64) void {
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &buf, v, .little);
    hasher.update(&buf);
}

test "end-to-end build: sections, bundles, taxonomies, data, shortcodes, pagination, aliases, RSS, sitemap, search, incremental invalidation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    // cairn.toml
    try tmp.dir.writeFile(io, .{
        .sub_path = "cairn.toml",
        .data =
        \\title = "Cairn Test Site"
        \\base_url = "https://example.com"
        \\paginate = 1
        \\theme = "base"
        \\
        \\[taxonomies]
        \\tags = "tag"
        \\series = "series"
        \\
        \\[params]
        \\tagline = "Fast & Clean"
        \\
    });

    // data/team.toml
    try tmp.dir.createDirPath(io, "data");
    try tmp.dir.writeFile(io, .{
        .sub_path = "data/team.toml",
        .data = "lead = \"Ada Lovelace\"\n",
    });

    // theme fallback layout + site override
    try tmp.dir.createDirPath(io, "themes/base/layouts/partials");
    try tmp.dir.writeFile(io, .{
        .sub_path = "themes/base/layouts/partials/footer.html",
        .data = "<footer>Theme Footer: {{ site.data.team.lead }}</footer>",
    });

    // content/
    try tmp.dir.createDirPath(io, "content/blog/first-post");
    try tmp.dir.writeFile(io, .{
        .sub_path = "content/_index.md",
        .data = "---\ntitle: Welcome Home\n---\nHello from Cairn.\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "content/blog/_index.md",
        .data = "---\ntitle: Engineering Blog\n---\nStories and releases.\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "content/blog/first-post/index.md",
        .data =
        \\+++
        \\title = "First Post"
        \\date = 2026-01-15
        \\tags = ["zig", "ssg"]
        \\series = ["launch"]
        \\aliases = ["/old-first/"]
        \\+++
        \\Intro summary.
        \\
        \\<!--more-->
        \\
        \\## Architecture
        \\
        \\{{< figure src="diagram.svg" caption="System diagram" >}}
        \\
        \\Full body needle: quantum-cairn-token.
        \\
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "content/blog/first-post/diagram.svg",
        .data = "<svg></svg>",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "content/blog/second-post.md",
        .data =
        \\---
        \\title: Second Post
        \\date: 2026-02-20
        \\tags: [zig]
        \\---
        \\Second body text.
        \\
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "content/blog/draft-post.md",
        .data =
        \\---
        \\title: Secret Draft
        \\draft: true
        \\---
        \\Should be excluded by default.
        \\
    });

    const site_root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    const out_dir_path = try std.fs.path.join(a, &.{ site_root, "public" });

    var diag1 = Diagnostics.init(a);
    const cfg = try Config.load(a, io, site_root, &diag1);
    const s1 = try buildSite(a, io, .{
        .site_root = site_root,
        .out_dir = out_dir_path,
        .config = cfg,
    }, &diag1);
    try std.testing.expect(!diag1.hasErrors());
    try std.testing.expect(s1.pages_written >= 8);
    try std.testing.expectEqual(@as(usize, 1), s1.bundle_assets_copied);
    try std.testing.expectEqual(@as(usize, 1), s1.aliases_written);

    var out_dir = try fsutil.openDirPath(io, out_dir_path, .{});
    defer out_dir.close(io);

    // Check rendered single page (shortcodes, theme footer with data file, fingerprinted CSS, TOC)
    const post1 = try fsutil.readFileAlloc(out_dir, io, "blog/first-post/index.html", a, 1024 * 1024);
    try std.testing.expect(std.mem.indexOf(u8, post1, "Theme Footer: Ada Lovelace") != null);
    try std.testing.expect(std.mem.indexOf(u8, post1, "<figcaption>System diagram</figcaption>") != null);
    try std.testing.expect(std.mem.indexOf(u8, post1, "id=\"architecture\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, post1, "/css/style.") != null);

    // Colocated bundle asset copied alongside index.html
    try out_dir.access(io, "blog/first-post/diagram.svg", .{ .read = true });

    // Draft excluded by default
    try std.testing.expect(!fsutil.pathExists(out_dir, io, "blog/draft-post/index.html"));

    // Pagination page 2 generated (paginate = 1, 2 posts)
    try out_dir.access(io, "page/2/index.html", .{ .read = true });
    try out_dir.access(io, "blog/page/2/index.html", .{ .read = true });

    // Custom taxonomy generated
    try out_dir.access(io, "series/launch/index.html", .{ .read = true });

    // Alias redirect generated
    const alias_html = try fsutil.readFileAlloc(out_dir, io, "old-first/index.html", a, 64 * 1024);
    try std.testing.expect(std.mem.indexOf(u8, alias_html, "url=/blog/first-post/") != null);

    // RSS (site + section), sitemap, robots, full-text search index (full body!)
    const rss = try fsutil.readFileAlloc(out_dir, io, "rss.xml", a, 256 * 1024);
    try std.testing.expect(std.mem.indexOf(u8, rss, "<title>First Post</title>") != null);
    try out_dir.access(io, "blog/rss.xml", .{ .read = true });
    try out_dir.access(io, "sitemap.xml", .{ .read = true });
    try out_dir.access(io, "robots.txt", .{ .read = true });
    const search_idx = try fsutil.readFileAlloc(out_dir, io, "search-index.json", a, 1024 * 1024);
    try std.testing.expect(std.mem.indexOf(u8, search_idx, "quantum-cairn-token") != null);

    // Incremental build skips unchanged pages
    var diag2 = Diagnostics.init(a);
    const s2 = try buildSite(a, io, .{
        .site_root = site_root,
        .out_dir = out_dir_path,
        .config = cfg,
    }, &diag2);
    try std.testing.expect(s2.incremental_skipped >= 8);

    // Site layout overrides theme layout AND invalidates incremental cache!
    try tmp.dir.createDirPath(io, "layouts/partials");
    try tmp.dir.writeFile(io, .{
        .sub_path = "layouts/partials/footer.html",
        .data = "<footer>Site Override Footer</footer>",
    });
    var diag3 = Diagnostics.init(a);
    const s3 = try buildSite(a, io, .{
        .site_root = site_root,
        .out_dir = out_dir_path,
        .config = cfg,
    }, &diag3);
    try std.testing.expectEqual(@as(usize, 0), s3.incremental_skipped);
    const post1_updated = try fsutil.readFileAlloc(out_dir, io, "blog/first-post/index.html", a, 1024 * 1024);
    try std.testing.expect(std.mem.indexOf(u8, post1_updated, "Site Override Footer") != null);
}

test "broken template returns BuildFailed and unknown shortcode emits warning in parallel mode" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "content/blog");
    // 4 pages so parallel worker pool spawns threads
    for (0..4) |idx| {
        const sub = try std.fmt.allocPrint(a, "content/blog/p-{d}.md", .{idx});
        const body = if (idx == 0)
            "---\ntitle: P0\n---\n{{< does_not_exist >}}\n"
        else
            "---\ntitle: Post\n---\nHello.\n";
        try tmp.dir.writeFile(io, .{ .sub_path = sub, .data = body });
    }

    const site_root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    const out_dir_path = try std.fs.path.join(a, &.{ site_root, "public" });
    const cfg = try Config.defaults(a);

    var diag_warn = Diagnostics.init(a);
    const s = try buildSite(a, io, .{
        .site_root = site_root,
        .out_dir = out_dir_path,
        .config = cfg,
        .parallel = true,
    }, &diag_warn);
    try std.testing.expect(s.warnings >= 1);

    // Now introduce a broken template filter and verify buildSite returns error.BuildFailed
    try tmp.dir.createDirPath(io, "layouts");
    try tmp.dir.writeFile(io, .{
        .sub_path = "layouts/single.html",
        .data = "<h1>{{ page.title | nonexistent_filter }}</h1>",
    });

    var diag_err = Diagnostics.init(a);
    const res = buildSite(a, io, .{
        .site_root = site_root,
        .out_dir = out_dir_path,
        .config = cfg,
        .parallel = true,
    }, &diag_err);
    try std.testing.expectError(error.BuildFailed, res);
    try std.testing.expect(diag_err.hasErrors());
}
