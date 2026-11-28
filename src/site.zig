//! Build orchestration: load → render Markdown → render templates → write.
//!
//! Every stage that touches more than a handful of files runs on the worker
//! pool. Output files are only rewritten when their bytes actually change
//! (tracked through the manifest), so repeated builds are cheap *and* can never
//! leave stale pages behind.
const std = @import("std");
const sorting = @import("sorting.zig");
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
const html = @import("html.zig");
const pool_mod = @import("pool.zig");
const images = @import("images.zig");

const Value = value_mod.Value;
const Manifest = incremental.Manifest;

pub const version = "0.6.0";

pub const BuildOptions = struct {
    site_root: []const u8 = ".",
    out_dir: []const u8 = "public",
    config: Config,
    build_drafts: bool = false,
    build_future: bool = false,
    minify: bool = false,
    parallel: bool = true,
    /// Worker threads; 0 picks one per CPU.
    threads: usize = 0,
    /// Ignore the manifest and rewrite every output.
    force: bool = false,
    /// Print how long each build stage took (to stderr).
    timings: bool = false,
};

/// Prints per-stage wall-clock times when `--timings` is given.
const StageTimer = struct {
    io: std.Io,
    enabled: bool,
    last: std.Io.Timestamp,

    fn init(io: std.Io, enabled: bool) StageTimer {
        return .{ .io = io, .enabled = enabled, .last = std.Io.Clock.awake.now(io) };
    }

    fn mark(self: *StageTimer, stage: []const u8) void {
        if (!self.enabled) return;
        const now = std.Io.Clock.awake.now(self.io);
        const us: i96 = @divFloor(now.nanoseconds - self.last.nanoseconds, 1000);
        std.debug.print("  {s: <22} {d: >8.2} ms\n", .{ stage, @as(f64, @floatFromInt(us)) / 1000.0 });
        self.last = now;
    }
};

pub const BuildSummary = struct {
    /// HTML pages that make up the site.
    pages: usize = 0,
    /// Static files and page resources copied verbatim.
    static_files: usize = 0,
    aliases: usize = 0,
    /// Resized image variants.
    images: usize = 0,
    /// Files written during this run (pages, assets, feeds, ...).
    written: usize = 0,
    /// Files whose content was identical to the previous build and left untouched.
    unchanged: usize = 0,
    /// Files deleted because nothing produces them any more.
    removed: usize = 0,
    warnings: usize = 0,
    /// True when no input changed since the previous build and nothing had to run.
    up_to_date: bool = false,
};

// ---------------------------------------------------------------------------
// Asset fingerprinting
// ---------------------------------------------------------------------------

/// Resolves `fingerprint('css/style.css')` calls. Assets are hashed lazily, the
/// first time a template asks for them, so sites with thousands of images do not
/// pay for (or duplicate) files nobody fingerprints.
const AssetRegistry = struct {
    io: std.Io,
    arena: std.heap.ArenaAllocator,
    base_path: []const u8,
    mutex: std.Io.Mutex = .init,
    sources: std.StringHashMapUnmanaged(Source) = .empty,
    entries: std.StringArrayHashMapUnmanaged(Entry) = .empty,
    missing: std.StringArrayHashMapUnmanaged(void) = .empty,

    const Source = union(enum) {
        embedded: []const u8,
        file: struct { root: []const u8, rel: []const u8 },
    };

    const Entry = struct {
        fingerprinted_rel: []const u8, // e.g. "css/style.1a2b3c4d.css"
        url: []const u8, // e.g. "/css/style.1a2b3c4d.css"
        bytes: []const u8,
        hash: u64,
    };

    fn init(io: std.Io, base_path: []const u8, static_files: []const content.StaticFile) !AssetRegistry {
        var reg = AssetRegistry{
            .io = io,
            .arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator),
            .base_path = base_path,
        };
        errdefer reg.arena.deinit();
        const a = reg.arena.allocator();
        // Built-in theme assets; site/theme static files with the same path override them.
        try reg.sources.put(a, "css/style.css", .{ .embedded = defaults.default_style_css });
        try reg.sources.put(a, "js/search.js", .{ .embedded = defaults.default_search_js });
        for (static_files) |sf| {
            try reg.sources.put(a, sf.rel_path, .{ .file = .{ .root = sf.abs_root, .rel = sf.rel_path } });
        }
        return reg;
    }

    fn deinit(self: *AssetRegistry) void {
        self.arena.deinit();
    }

    /// Thread-safe. Returns the fingerprinted URL, or null for unknown assets.
    fn lookup(self: *AssetRegistry, path: []const u8) !?[]const u8 {
        const clean = std.mem.trimStart(u8, path, "/");
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (self.entries.get(clean)) |entry| return entry.url;
        const a = self.arena.allocator();
        const source = self.sources.get(clean) orelse {
            try self.missing.put(a, try a.dupe(u8, clean), {});
            return null;
        };

        const bytes: []const u8 = switch (source) {
            .embedded => |b| b,
            .file => |f| blk: {
                var dir = try fsutil.openDirPath(self.io, f.root, .{});
                defer dir.close(self.io);
                break :blk try fsutil.readFileAlloc(dir, self.io, f.rel, a, 256 * 1024 * 1024);
            },
        };
        const hash = std.hash.Wyhash.hash(0, bytes);
        const ext = std.fs.path.extension(clean);
        const stem = clean[0 .. clean.len - ext.len];
        const fp_rel = try std.fmt.allocPrint(a, "{s}.{x:0>8}{s}", .{ stem, @as(u32, @truncate(hash)), ext });
        const url = try std.fmt.allocPrint(a, "{s}/{s}", .{ self.base_path, fp_rel });
        try self.entries.put(a, try a.dupe(u8, clean), .{
            .fingerprinted_rel = fp_rel,
            .url = url,
            .bytes = bytes,
            .hash = hash,
        });
        return url;
    }
};

/// State behind the template functions `fingerprint()`, `image()` and `resize()`.
const HookCtx = struct {
    assets: *AssetRegistry,
    images: *images.Pipeline,
};

fn imageValue(allocator: std.mem.Allocator, variant: images.Variant) !Value {
    var map: value_mod.Map = .empty;
    try map.ensureTotalCapacity(allocator, 3);
    map.putAssumeCapacity("url", .{ .string = variant.url });
    map.putAssumeCapacity("width", .{ .int_val = variant.width });
    map.putAssumeCapacity("height", .{ .int_val = variant.height });
    return .{ .map = map };
}

fn templateFunctionHook(
    ctx_ptr: ?*anyopaque,
    allocator: std.mem.Allocator,
    name: []const u8,
    args: []const Value,
) anyerror!?Value {
    const hook: *HookCtx = @ptrCast(@alignCast(ctx_ptr.?));
    const base_path = hook.assets.base_path;

    if (std.mem.eql(u8, name, "fingerprint")) {
        if (args.len < 1) return .{ .string = "" };
        const raw = args[0].asString() orelse return .{ .string = "" };
        if (try hook.assets.lookup(raw)) |url| return .{ .string = url };
        // Unknown asset: fall back to the plain URL (a warning is reported after rendering).
        return .{ .string = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ base_path, std.mem.trimStart(u8, raw, "/") }) };
    }

    // image(path) -> { url, width, height };  resize(path, width) -> the same for a resized copy
    const is_resize = std.mem.eql(u8, name, "resize");
    if (is_resize or std.mem.eql(u8, name, "image")) {
        if (args.len < 1) return .null_val;
        const raw = args[0].asString() orelse return .null_val;
        const width: u32 = if (is_resize and args.len >= 2) std.math.cast(u32, args[1].asInt() orelse 0) orelse 0 else 0;
        // resize(path, width, "webp")
        const as_webp = is_resize and args.len >= 3 and std.ascii.eqlIgnoreCase(args[2].asString() orelse "", "webp");
        if (try hook.images.variant(raw, width, if (as_webp) .webp else .same)) |variant| return try imageValue(allocator, variant);
        // Not an image of this site: still hand back something usable in `src`.
        const url = if (html.isExternalUrl(raw)) raw else try std.fmt.allocPrint(allocator, "{s}/{s}", .{ base_path, std.mem.trimStart(u8, raw, "/") });
        return try imageValue(allocator, .{ .url = url, .width = 0, .height = 0 });
    }
    return null;
}

// ---------------------------------------------------------------------------
// Output bookkeeping
// ---------------------------------------------------------------------------

/// Tracks which source produces each output path. Two sources mapping to the
/// same file is always a mistake, and silently letting one win hides content.
const Outputs = struct {
    allocator: std.mem.Allocator,
    diagnostics: *Diagnostics,
    owners: std.StringHashMapUnmanaged([]const u8) = .empty,

    /// Claim `path` for `owner`. Reports an error and returns false on conflict.
    fn claim(self: *Outputs, path: []const u8, owner: []const u8) !bool {
        if (!fsutil.isSafeRelativePath(path)) {
            try self.diagnostics.errFmt("invalid-output", owner, null, null, "Refusing to write '{s}': not a valid path inside the output directory", .{path});
            return false;
        }
        const gop = try self.owners.getOrPut(self.allocator, path);
        if (gop.found_existing) {
            try self.diagnostics.errFmt("output-conflict", owner, null, null, "'{s}' is already produced by {s}; change the slug/url of one of them", .{ path, gop.value_ptr.* });
            return false;
        }
        gop.value_ptr.* = owner;
        return true;
    }

    /// Claim `path` unless something else already produces it (no diagnostic).
    fn claimIfFree(self: *Outputs, path: []const u8, owner: []const u8) !bool {
        if (!fsutil.isSafeRelativePath(path)) return false;
        const gop = try self.owners.getOrPut(self.allocator, path);
        if (gop.found_existing) return false;
        gop.value_ptr.* = owner;
        return true;
    }
};

const Status = enum { pending, written, unchanged, failed };

/// One HTML page to render. The template context is assembled on the worker
/// that renders it, so nothing page-sized is ever held for the whole build.
const Job = struct {
    /// The language tree this page belongs to.
    site: *const content.Site,
    output_path: []const u8,
    template_name: []const u8,
    kind: Kind,
    // Filled in by the worker
    status: Status = .pending,
    hash: u64 = 0,
    err_info: ?template.ErrorInfo = null,
    io_error: ?anyerror = null,

    const Kind = union(enum) {
        page: usize,
        list: List,
        taxonomy: struct { page: Value, terms: Value },
        simple: Value,
    };

    const List = struct {
        page: Value,
        indices: []const usize,
        page_number: usize,
        total_pages: usize,
        total_items: usize,
        prev: ?[]const u8,
        next: ?[]const u8,
    };
};

const RenderCtx = struct {
    io: std.Io,
    engine: *const template.Engine,
    manifest: *const Manifest,
    out_dir: std.Io.Dir,
    jobs: []Job,
    minify: bool,
    force: bool,

    fn task(self: *const RenderCtx, index: usize, worker: *pool_mod.Worker) void {
        const job = &self.jobs[index];
        self.renderOne(job, worker) catch |err| {
            job.status = .failed;
            if (job.err_info == null) job.io_error = err;
        };
    }

    fn renderOne(self: *const RenderCtx, job: *Job, worker: *pool_mod.Worker) !void {
        const sa = worker.scratch.allocator();

        var ctx: value_mod.Map = .empty;
        try ctx.ensureTotalCapacity(sa, 4);
        const site = job.site;
        ctx.putAssumeCapacity("site", site.value);
        switch (job.kind) {
            .page => |pi| ctx.putAssumeCapacity("page", try site.pages[pi].fullValue(sa, site)),
            .simple => |page| ctx.putAssumeCapacity("page", page),
            .taxonomy => |t| {
                ctx.putAssumeCapacity("page", t.page);
                ctx.putAssumeCapacity("terms", t.terms);
            },
            .list => |l| {
                const items = try site.pageList(sa, l.indices);
                var pag: value_mod.Map = .empty;
                try pag.ensureTotalCapacity(sa, 8);
                pag.putAssumeCapacity("pages", items);
                pag.putAssumeCapacity("page_number", .{ .int_val = @intCast(l.page_number) });
                pag.putAssumeCapacity("total_pages", .{ .int_val = @intCast(l.total_pages) });
                pag.putAssumeCapacity("total_items", .{ .int_val = @intCast(l.total_items) });
                pag.putAssumeCapacity("has_prev", .{ .bool_val = l.prev != null });
                pag.putAssumeCapacity("has_next", .{ .bool_val = l.next != null });
                if (l.prev) |u| pag.putAssumeCapacity("prev", .{ .string = u });
                if (l.next) |u| pag.putAssumeCapacity("next", .{ .string = u });
                ctx.putAssumeCapacity("page", l.page);
                ctx.putAssumeCapacity("paginator", .{ .map = pag });
                ctx.putAssumeCapacity("pages", items);
            },
        }

        var err_info: template.ErrorInfo = .{};
        const rendered = self.engine.render(sa, job.template_name, .{ .map = ctx }, &err_info) catch |err| {
            // Template names and messages outlive the scratch arena (engine-owned / static).
            job.err_info = err_info;
            return err;
        };
        const final = if (self.minify) try outputs.minifyHtml(sa, rendered) else rendered;

        job.hash = std.hash.Wyhash.hash(0, final);
        if (!self.force and self.manifest.isCurrent(self.io, self.out_dir, job.output_path, job.hash)) {
            job.status = .unchanged;
            return;
        }
        try fsutil.writeFileCreatingParents(self.out_dir, self.io, job.output_path, final);
        job.status = .written;
    }
};

/// A file copied verbatim (static file or page resource).
const CopyJob = struct {
    src_dir: usize, // index into CopyCtx.dirs
    src_path: []const u8,
    dest_path: []const u8,
    hash: u64,
    status: Status = .pending,
    io_error: ?anyerror = null,
};

const CopyCtx = struct {
    io: std.Io,
    out_dir: std.Io.Dir,
    manifest: *const Manifest,
    dirs: []const std.Io.Dir,
    jobs: []CopyJob,
    force: bool,

    fn task(self: *const CopyCtx, index: usize, _: *pool_mod.Worker) void {
        const job = &self.jobs[index];
        if (!self.force and self.manifest.isCurrent(self.io, self.out_dir, job.dest_path, job.hash)) {
            job.status = .unchanged;
            return;
        }
        fsutil.copyFileCreatingParents(self.dirs[job.src_dir], job.src_path, self.out_dir, job.dest_path, self.io) catch |err| {
            job.status = .failed;
            job.io_error = err;
            return;
        };
        job.status = .written;
    }
};

// ---------------------------------------------------------------------------
// Markdown stage
// ---------------------------------------------------------------------------

/// Per-page state for rewriting link and image destinations.
const LinkState = struct {
    images: *images.Pipeline,
    site: *const content.Site,
    page: *const content.Page,
    diag: *Diagnostics,
    display_path: []const u8,
};

/// Rewrites link and image destinations found in Markdown:
///   * `/root/relative`     gains the site's base path (sub-path deployments)
///   * `other.md`, `../x.png` resolve relative to the *source* file to the
///     published URL of that page or asset
/// A relative `.md` link that matches nothing is reported as a broken link.
/// Images additionally get their intrinsic size and, when `image_max_width`
/// is set, are swapped for a resized copy.
fn resolveLink(ctx: ?*anyopaque, allocator: std.mem.Allocator, url: []const u8, is_image: bool) anyerror!?markdown.ResolvedLink {
    const state: *LinkState = @ptrCast(@alignCast(ctx.?));
    if (url.len == 0 or html.isExternalUrl(url)) return null;
    const rewritten = try resolveUrl(state, allocator, url, is_image);
    if (!is_image) return if (rewritten) |u| .{ .url = u } else null;

    const config = &state.site.config;
    const published = rewritten orelse url;
    // Photos become WebP when asked; PNG stays lossless.
    const as_webp = config.image_webp and (std.ascii.endsWithIgnoreCase(published, ".jpg") or std.ascii.endsWithIgnoreCase(published, ".jpeg"));
    const variant: ?images.Variant = if (config.image_max_width > 0 or as_webp)
        try state.images.variant(published, std.math.cast(u32, config.image_max_width) orelse std.math.maxInt(u32), if (as_webp) .webp else .same)
    else
        state.images.info(published);
    if (variant) |v| {
        // Fixed dimensions would distort an SVG that is meant to scale with its container.
        const sized = config.image_dimensions and !std.ascii.endsWithIgnoreCase(v.url, ".svg");
        return .{ .url = if (rewritten == null and v.url.ptr == published.ptr) url else v.url, .width = if (sized) v.width else 0, .height = if (sized) v.height else 0 };
    }
    return if (rewritten) |u| .{ .url = u } else null;
}

/// The published URL for a link written in Markdown, or null to keep it as written.
fn resolveUrl(state: *LinkState, allocator: std.mem.Allocator, url: []const u8, is_image: bool) !?[]const u8 {
    const base_path = state.site.config.base_path;
    if (url[0] == '/') {
        if (base_path.len == 0) return null;
        const prefixed = std.mem.startsWith(u8, url, base_path) and (url.len == base_path.len or url[base_path.len] == '/');
        if (prefixed) return null;
        return try std.fmt.allocPrint(allocator, "{s}{s}", .{ base_path, url });
    }

    const cut = std.mem.indexOfAny(u8, url, "?#") orelse url.len;
    const path_part = url[0..cut];
    if (path_part.len == 0) return null;

    const source_dir = paths.dirname(state.page.source_path);
    const joined = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ source_dir, path_part });
    const target_source = try paths.normalizeRelative(allocator, joined);
    if (state.site.source_urls.get(target_source)) |target_url| {
        return try std.fmt.allocPrint(allocator, "{s}{s}", .{ target_url, url[cut..] });
    }

    if (!is_image and std.ascii.endsWithIgnoreCase(path_part, ".md")) {
        try state.diag.warnFmt("broken-link", state.display_path, null, "Link to '{s}' does not match any published page", .{url});
    }
    return null;
}

fn renderInnerMarkdown(ctx: ?*anyopaque, allocator: std.mem.Allocator, text: []const u8, fragments: []const []const u8) anyerror![]u8 {
    const state: *const MarkdownTaskState = @ptrCast(@alignCast(ctx.?));
    const res = try markdown.render(allocator, text, .{
        .raw_html = state.raw_html,
        .placeholders = fragments,
        .resolve_link = resolveLink,
        .link_ctx = state.link,
    });
    return @constCast(res.html);
}

const MarkdownTaskState = struct {
    raw_html: bool,
    link: *LinkState,
};

const MarkdownCtx = struct {
    images: *images.Pipeline,
    site: *content.Site,
    engine: *const template.Engine,
    /// One collection per worker; merged (and sorted) after the stage.
    diags: []Diagnostics,

    fn task(self: *const MarkdownCtx, index: usize, worker: *pool_mod.Worker) void {
        const diag = &self.diags[worker.index];
        const page = &self.site.pages[index];
        self.renderPage(page, worker, diag) catch |err| {
            diag.errFmt("markdown-render", page.source_path, null, null, "content/{s}: {s}", .{ page.source_path, @errorName(err) }) catch {};
        };
    }

    fn renderPage(self: *const MarkdownCtx, page: *content.Page, worker: *pool_mod.Worker, diag: *Diagnostics) !void {
        const sa = worker.scratch.allocator();
        const keep = worker.keep.allocator();
        const config = &self.site.config;
        const display_path = try std.fmt.allocPrint(sa, "content/{s}", .{page.source_path});

        var link_state = LinkState{ .images = self.images, .site = self.site, .page = page, .diag = diag, .display_path = display_path };
        var task_state = MarkdownTaskState{ .raw_html = config.raw_html, .link = &link_state };

        var base_ctx: value_mod.Map = .empty;
        try base_ctx.ensureTotalCapacity(sa, 2);
        base_ctx.putAssumeCapacity("site", self.site.value);
        base_ctx.putAssumeCapacity("page", page.value);

        const expanded = try shortcode.expand(sa, page.raw_body, .{
            .engine = self.engine,
            .base_context = .{ .map = base_ctx },
            .source_path = display_path,
            .diagnostics = diag,
            .render_markdown_fn = renderInnerMarkdown,
            .render_markdown_ctx = &task_state,
        });

        const res = try markdown.render(sa, expanded.text, .{
            .raw_html = config.raw_html,
            .summary_length = config.summary_length,
            .highlight_code = true,
            .placeholders = expanded.fragments,
            .resolve_link = resolveLink,
            .link_ctx = &link_state,
        });

        // Only the results move to the long-lived arena; parser state dies with the task.
        const toc = try keep.alloc(markdown.TocEntry, res.toc.len);
        for (res.toc, toc) |src, *dst| {
            dst.* = .{ .level = src.level, .id = try keep.dupe(u8, src.id), .text = try keep.dupe(u8, src.text) };
        }
        page.html = try keep.dupe(u8, res.html);
        page.summary_html = try keep.dupe(u8, res.summary_html);
        page.plain_text = try keep.dupe(u8, res.plain_text);
        page.toc = toc;
        page.word_count = res.word_count;
        page.reading_time = res.reading_time_minutes;
    }
};

// ---------------------------------------------------------------------------
// Build
// ---------------------------------------------------------------------------

pub fn buildSite(allocator: std.mem.Allocator, io: std.Io, options: BuildOptions, diagnostics: *Diagnostics) !BuildSummary {
    var summary = BuildSummary{};
    const config = &options.config;

    if (try fsutil.outputWouldClobberSource(allocator, io, options.site_root, options.out_dir)) {
        try diagnostics.errFmt("unsafe-output", options.out_dir, null, null, "The output directory must not be the site directory or one of its parents", .{});
        return error.BuildFailed;
    }

    var workers = try pool_mod.Pool.init(std.heap.smp_allocator, if (!options.parallel) 1 else options.threads);
    defer workers.deinit();
    var timer = StageTimer.init(io, options.timings);

    // 1. Templates (defaults -> theme -> site layouts)
    var loaded_templates = try layouts.loadAll(
        allocator,
        io,
        options.site_root,
        config.theme,
        config.base_url,
        config.base_path,
        diagnostics,
    );
    const engine = &loaded_templates.engine;
    timer.mark("load templates");

    // 2. Content, data, static files, sections, taxonomies: one site per language
    const sites = try content.loadSites(allocator, io, &workers, options.site_root, options.config, .{
        .build_drafts = options.build_drafts,
        .build_future = options.build_future,
    }, diagnostics);
    if (diagnostics.hasErrors()) return error.BuildFailed;
    timer.mark("load content");

    // 3. Nothing changed since the last build? Then there is nothing to do.
    const manifest = Manifest.load(allocator, io, options.out_dir);
    var out_dir = try fsutil.prepareOutputDir(io, options.out_dir);
    defer out_dir.close(io);

    const input_hash = computeInputHash(&options, loaded_templates.templates_hash, sites);
    timer.mark("check cache");
    if (!options.force and manifest.input_hash != null and manifest.input_hash.? == input_hash and
        fsutil.pathExists(out_dir, io, "index.html"))
    {
        summary.up_to_date = true;
        summary.unchanged = manifest.entries.count();
        summary.warnings = diagnostics.warningCount();
        return summary;
    }

    var next = Manifest{};
    var registry = Outputs{ .allocator = allocator, .diagnostics = diagnostics };

    var asset_reg = try AssetRegistry.init(io, config.base_path, sites[0].static_files);
    defer asset_reg.deinit();
    // Every published image, by URL, so Markdown and templates can ask for its size or a resized copy.
    var image_pipeline = images.Pipeline.init(io, config.base_path, @intCast(config.image_quality));
    defer image_pipeline.deinit();
    for (sites[0].static_files) |sf| {
        if (!images.Pipeline.isImagePath(sf.rel_path)) continue;
        try image_pipeline.addSource(try sites[0].urlFor(allocator, sf.rel_path), sf.abs_root, sf.rel_path, sf.rel_path, sf.hash);
    }
    const content_root = try std.fs.path.join(allocator, &.{ options.site_root, "content" });
    for (sites) |*site| {
        for (site.assets) |asset| try image_pipeline.addSource(asset.url, content_root, asset.source_path, asset.dest_path, asset.hash);
    }

    var hook_ctx = HookCtx{ .assets = &asset_reg, .images = &image_pipeline };
    engine.fn_hook = templateFunctionHook;
    engine.fn_hook_ctx = &hook_ctx;

    // 4. Shared template values, then Markdown + shortcodes for every page in parallel
    for (sites) |*site| try site.buildValues(allocator, sites);
    {
        const diags = try allocator.alloc(Diagnostics, workers.workers.len);
        for (diags, workers.workers) |*d, *w| d.* = Diagnostics.init(w.keep.allocator());
        for (sites) |*site| {
            const md_ctx = MarkdownCtx{ .images = &image_pipeline, .site = site, .engine = engine, .diags = diags };
            workers.run(io, site.pages.len, &md_ctx, MarkdownCtx.task);
        }
        for (diags) |*d| try diagnostics.absorb(d);
        diagnostics.sort();
    }
    if (diagnostics.hasErrors()) return error.BuildFailed;
    for (sites) |*site| {
        for (site.pages) |*page| page.publishRendered();
    }
    timer.mark("render markdown");

    // 5. Plan every HTML page
    var plan = Plan{ .allocator = allocator, .engine = engine, .registry = &registry };
    for (sites) |*site| try plan.addSite(site);

    // 5e. Static files and page resources. Claimed before the generated extras so a
    // hand-written static/robots.txt or static/404.html replaces the built-in one.
    var dirs: std.ArrayList(std.Io.Dir) = .empty;
    defer for (dirs.items) |*d| d.close(io);
    var copy_jobs: std.ArrayList(CopyJob) = .empty;
    {
        var root_index = std.StringHashMapUnmanaged(usize).empty;
        for (sites[0].static_files) |sf| {
            const gop = try root_index.getOrPut(allocator, sf.abs_root);
            if (!gop.found_existing) {
                gop.value_ptr.* = dirs.items.len;
                try dirs.append(allocator, try fsutil.openDirPath(io, sf.abs_root, .{}));
            }
            const owner = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ sf.abs_root, sf.rel_path });
            if (!try registry.claim(sf.rel_path, owner)) continue;
            try copy_jobs.append(allocator, .{ .src_dir = gop.value_ptr.*, .src_path = sf.rel_path, .dest_path = sf.rel_path, .hash = sf.hash });
        }
        var content_index: ?usize = null;
        for (sites) |*site| {
            for (site.assets) |asset| {
                if (content_index == null) {
                    content_index = dirs.items.len;
                    try dirs.append(allocator, try fsutil.openDirPath(io, try std.fs.path.join(allocator, &.{ options.site_root, "content" }), .{}));
                }
                const owner = try std.fmt.allocPrint(allocator, "content/{s}", .{asset.source_path});
                if (!try registry.claim(asset.dest_path, owner)) continue;
                try copy_jobs.append(allocator, .{ .src_dir = content_index.?, .src_path = asset.source_path, .dest_path = asset.dest_path, .hash = asset.hash });
            }
        }
    }

    // 5f. 404 page (one for the whole site) and a search page per language
    if (try registry.claimIfFree("404.html", "the 404 page")) {
        var p404 = Value.emptyMap();
        try p404.map.put(allocator, "title", .{ .string = "404 Not Found" });
        try p404.map.put(allocator, "url", .{ .string = try sites[0].urlFor(allocator, "404.html") });
        try p404.map.put(allocator, "kind", .{ .string = "404" });
        try plan.jobs.append(allocator, .{ .site = &sites[0], .output_path = "404.html", .template_name = layouts.resolve404(engine), .kind = .{ .simple = p404 } });
    }
    for (sites) |*site| {
        if (!site.config.enable_search or !engine.hasTemplate("search.html")) continue;
        const search_out = try site.outRel(allocator, "search/index.html");
        if (!try registry.claimIfFree(search_out, "the search page")) continue;
        var ps = Value.emptyMap();
        try ps.map.put(allocator, "title", .{ .string = "Search" });
        try ps.map.put(allocator, "url", .{ .string = try site.urlFor(allocator, try site.outRel(allocator, "search/")) });
        try ps.map.put(allocator, "kind", .{ .string = "search" });
        try plan.jobs.append(allocator, .{ .site = site, .output_path = search_out, .template_name = "search.html", .kind = .{ .simple = ps } });
    }
    if (diagnostics.hasErrors()) return error.BuildFailed;
    const jobs = plan.jobs.items;

    // 6. Render and write every page in parallel
    const render_ctx = RenderCtx{
        .io = io,
        .engine = engine,
        .manifest = &manifest,
        .out_dir = out_dir,
        .jobs = jobs,
        .minify = options.minify,
        .force = options.force,
    };
    timer.mark("plan pages");
    workers.run(io, jobs.len, &render_ctx, RenderCtx.task);
    timer.mark("render + write pages");

    for (jobs) |*job| {
        switch (job.status) {
            .written => summary.written += 1,
            .unchanged => summary.unchanged += 1,
            .pending, .failed => {
                if (job.err_info) |ei| {
                    const tmpl_path = try std.fmt.allocPrint(allocator, "layouts/{s}", .{ei.template_name});
                    try diagnostics.errFmt("template-render", tmpl_path, ei.line, ei.column, "{s} (while rendering {s})", .{ ei.message, job.output_path });
                } else {
                    const err = job.io_error orelse error.Unexpected;
                    try diagnostics.errFmt("write-failed", job.output_path, null, null, "{s}", .{@errorName(err)});
                }
                continue;
            },
        }
        try next.entries.put(allocator, job.output_path, job.hash);
    }
    summary.pages = jobs.len;

    // 7. Copy static files and page resources in parallel
    const copy_ctx = CopyCtx{ .io = io, .out_dir = out_dir, .manifest = &manifest, .dirs = dirs.items, .jobs = copy_jobs.items, .force = options.force };
    workers.run(io, copy_jobs.items.len, &copy_ctx, CopyCtx.task);
    for (copy_jobs.items) |*job| {
        switch (job.status) {
            .written => summary.written += 1,
            .unchanged => summary.unchanged += 1,
            .pending, .failed => {
                try diagnostics.errFmt("copy-failed", job.src_path, null, null, "Could not copy to {s}: {s}", .{ job.dest_path, @errorName(job.io_error orelse error.Unexpected) });
                continue;
            },
        }
        try next.entries.put(allocator, job.dest_path, job.hash);
    }
    summary.static_files = copy_jobs.items.len;
    timer.mark("copy static files");

    // 7b. Resized images requested by Markdown (`image_max_width`) and templates (`resize()`)
    for (image_pipeline.unknown.keys()) |name| {
        try diagnostics.warnFmt("unknown-image", name, null, "image()/resize() was given '{s}', which is not an image in static/ or a page bundle", .{name});
    }
    for (image_pipeline.jobs.values()) |*job| {
        if (!try registry.claimIfFree(job.dest_path, "a resized image")) job.status = .unchanged;
    }
    image_pipeline.run(&workers, out_dir, &manifest, options.force);
    for (image_pipeline.jobs.values()) |*job| {
        switch (job.status) {
            .written => summary.written += 1,
            .unchanged => summary.unchanged += 1,
            .copied_original => {
                summary.written += 1;
                try diagnostics.warnFmt("image-not-resized", job.rel, null, "Could not be resized (unsupported or damaged file); the original was published instead", .{});
            },
            .pending, .failed => {
                try diagnostics.errFmt("image-failed", job.rel, null, null, "Could not write {s}: {s}", .{ job.dest_path, @errorName(job.failure orelse error.Unexpected) });
                continue;
            },
        }
        if (registry.owners.get(job.dest_path)) |owner| {
            if (std.mem.eql(u8, owner, "a resized image")) try next.entries.put(allocator, job.dest_path, job.hash);
        }
    }
    summary.images = image_pipeline.jobs.count();
    if (image_pipeline.jobs.count() > 0) timer.mark("resize images");

    var emitter = Emitter{
        .allocator = allocator,
        .io = io,
        .out_dir = out_dir,
        .manifest = &manifest,
        .next = &next,
        .summary = &summary,
        .force = options.force,
    };

    // 8. Fingerprinted copies of the assets templates asked for
    for (asset_reg.missing.keys()) |name| {
        try diagnostics.warnFmt("unknown-asset", name, null, "fingerprint('{s}') does not match any file in static/", .{name});
    }
    for (asset_reg.entries.values()) |entry| {
        if (!try registry.claimIfFree(entry.fingerprinted_rel, "fingerprint()")) continue;
        try emitter.emit(entry.fingerprinted_rel, entry.bytes);
    }

    // 9. Alias redirects
    for (sites) |*site| {
        for (site.pages) |page| {
            for (page.aliases) |alias| {
                const alias_out = if (std.mem.endsWith(u8, alias, ".html"))
                    alias
                else
                    try std.fmt.allocPrint(allocator, "{s}/index.html", .{alias});
                if (!try registry.claimIfFree(alias_out, "an alias")) {
                    try diagnostics.warnFmt("alias-conflict", page.source_path, null, "Alias '{s}' is ignored: {s} is already produced by {s}", .{
                        alias, alias_out, registry.owners.get(alias_out) orelse "another page",
                    });
                    continue;
                }
                try emitter.emit(alias_out, try outputs.generateAliasRedirect(allocator, page.url));
                summary.aliases += 1;
            }
        }
    }

    // 10. Feeds and search index per language; one sitemap and robots.txt for the
    // whole site (a static file of the same name wins).
    for (sites) |*site| {
        if (site.config.enable_rss) {
            const site_feed = try site.outRel(allocator, "rss.xml");
            if (try registry.claimIfFree(site_feed, "the site feed")) {
                const items = try buildFeedItems(allocator, site.regular_pages, site.pages);
                try emitter.emit(site_feed, try outputs.generateRss(allocator, site.config, site.config.title, try site.urlFor(allocator, site_feed), items));
            }
            for (site.sections.values()) |*sec| {
                const feed_out = try std.fmt.allocPrint(allocator, "{s}/rss.xml", .{sec.url_path});
                if (!try registry.claimIfFree(feed_out, "a section feed")) continue;
                const items = try buildFeedItems(allocator, sec.pages.items, site.pages);
                const feed_title = try std.fmt.allocPrint(allocator, "{s} · {s}", .{ sec.title, site.config.title });
                try emitter.emit(feed_out, try outputs.generateRss(allocator, site.config, feed_title, try site.urlFor(allocator, feed_out), items));
            }
        }
        if (site.config.enable_search) {
            const index_out = try site.outRel(allocator, "search-index.json");
            if (!try registry.claimIfFree(index_out, "the search index")) continue;
            var recs: std.ArrayList(outputs.SearchRecord) = .empty;
            try recs.ensureTotalCapacity(allocator, site.regular_pages.len);
            const body_limit = searchBodyLimit(site);
            for (site.regular_pages) |pi| {
                const p = &site.pages[pi];
                recs.appendAssumeCapacity(.{
                    .title = p.title,
                    .url = p.url,
                    .section = p.section,
                    .date = p.date,
                    .description = p.description,
                    .tags = p.taxonomies.get("tags") orelse &.{},
                    .toc = p.toc,
                    .body = truncateText(p.plain_text, body_limit),
                });
            }
            try emitter.emit(index_out, try outputs.generateSearchIndex(allocator, recs.items));
        }
    }
    if (config.enable_sitemap and try registry.claimIfFree("sitemap.xml", "the sitemap")) {
        try emitter.emit("sitemap.xml", try outputs.generateSitemap(allocator, sites[0].config, plan.sitemap.items));
    }
    if (config.enable_robots and try registry.claimIfFree("robots.txt", "robots.txt")) {
        try emitter.emit("robots.txt", try outputs.generateRobotsTxt(allocator, sites[0].config));
    }
    timer.mark("feeds + search index");

    // 11. Remove outputs nothing produces any more, then record what this build made.
    const failed = diagnostics.hasErrors();
    var old_it = manifest.entries.iterator();
    while (old_it.next()) |entry| {
        if (registry.owners.contains(entry.key_ptr.*)) continue;
        if (failed) {
            // Keep tracking it; a failed build must not lose track of (or delete) anything.
            try next.entries.put(allocator, entry.key_ptr.*, entry.value_ptr.*);
            continue;
        }
        fsutil.deleteFileAndEmptyParents(out_dir, io, entry.key_ptr.*);
        summary.removed += 1;
    }
    next.input_hash = if (failed) null else input_hash;
    try next.save(allocator, io, out_dir);
    timer.mark("cleanup + manifest");

    summary.warnings = diagnostics.warningCount();
    if (failed) return error.BuildFailed;
    return summary;
}

/// Collects the render jobs and sitemap entries for every language tree.
const Plan = struct {
    allocator: std.mem.Allocator,
    engine: *const template.Engine,
    registry: *Outputs,
    jobs: std.ArrayList(Job) = .empty,
    sitemap: std.ArrayList(outputs.SitemapEntry) = .empty,

    fn addSite(self: *Plan, site: *const content.Site) !void {
        const allocator = self.allocator;
        const engine = self.engine;
        const config = &site.config;

        // Regular pages
        for (site.regular_pages) |pi| {
            const page = &site.pages[pi];
            const owner = try std.fmt.allocPrint(allocator, "content/{s}", .{page.source_path});
            if (!try self.registry.claim(page.output_path, owner)) continue;
            try self.jobs.append(allocator, .{
                .site = site,
                .output_path = page.output_path,
                .template_name = try layouts.resolveSingle(allocator, engine, page.section, page.page_type, page.layout),
                .kind = .{ .page = pi },
            });
            try self.sitemap.append(allocator, .{ .url = page.url, .lastmod = page.lastmod orelse page.date });
        }

        // Home page (+ pagination)
        {
            const home_url = try site.homeUrl(allocator);
            const home_val = if (site.home_page) |hi| try site.pages[hi].fullValue(allocator, site) else blk: {
                var m = Value.emptyMap();
                try m.map.put(allocator, "title", .{ .string = config.title });
                try m.map.put(allocator, "url", .{ .string = home_url });
                try m.map.put(allocator, "kind", .{ .string = "home" });
                try m.map.put(allocator, "lang", .{ .string = site.lang.code });
                try m.map.put(allocator, "description", .{ .string = config.description });
                try m.map.put(allocator, "content", .{ .safe_string = "" });
                break :blk m;
            };
            const owner = if (site.home_page) |hi| try std.fmt.allocPrint(allocator, "content/{s}", .{site.pages[hi].source_path}) else "the home page";
            try appendListJobs(allocator, site, self.registry, &self.jobs, owner, home_val, layouts.resolveHome(engine), site.lang.prefix, site.regular_pages);
            try self.sitemap.append(allocator, .{ .url = home_url, .lastmod = null });
        }

        // Section pages (+ pagination)
        for (site.sections.values()) |*sec| {
            const layout_ovr = if (sec.index_page) |si| site.pages[si].layout else null;
            const sec_val = if (sec.index_page) |si| try site.pages[si].fullValue(allocator, site) else blk: {
                var m = Value.emptyMap();
                try m.map.put(allocator, "title", .{ .string = sec.title });
                try m.map.put(allocator, "url", .{ .string = sec.url });
                try m.map.put(allocator, "kind", .{ .string = "section" });
                try m.map.put(allocator, "lang", .{ .string = site.lang.code });
                try m.map.put(allocator, "section", .{ .string = sec.path });
                try m.map.put(allocator, "content", .{ .safe_string = "" });
                break :blk m;
            };
            // A front matter `url` on the section's _index.md moves the whole listing.
            const url_prefix = if (sec.index_page) |si| blk: {
                const dir = paths.dirname(site.pages[si].output_path);
                break :blk if (dir.len > 0) dir else sec.url_path;
            } else sec.url_path;
            const owner = try std.fmt.allocPrint(allocator, "section content/{s}/", .{sec.path});
            try appendListJobs(allocator, site, self.registry, &self.jobs, owner, sec_val, try layouts.resolveSection(allocator, engine, sec.path, layout_ovr), url_prefix, sec.pages.items);
            try self.sitemap.append(allocator, .{ .url = sec.url, .lastmod = null });
        }

        // Taxonomy overview & term pages
        for (site.taxonomies.values()) |*tax| {
            const owner = try std.fmt.allocPrint(allocator, "taxonomy '{s}'", .{tax.plural});
            const term_tmpl = try layouts.resolveTerm(allocator, engine, tax.plural, tax.singular);
            for (tax.terms.values()) |*term| {
                var term_page = Value.emptyMap();
                try term_page.map.put(allocator, "title", .{ .string = term.name });
                try term_page.map.put(allocator, "url", .{ .string = term.url });
                try term_page.map.put(allocator, "kind", .{ .string = "term" });
                try term_page.map.put(allocator, "lang", .{ .string = site.lang.code });
                try term_page.map.put(allocator, "taxonomy", .{ .string = tax.plural });
                try term_page.map.put(allocator, "content", .{ .safe_string = "" });
                const prefix = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ tax.url_path, term.slug });
                try appendListJobs(allocator, site, self.registry, &self.jobs, owner, term_page, term_tmpl, prefix, term.pages.items);
                try self.sitemap.append(allocator, .{ .url = term.url, .lastmod = null });
            }

            var tax_page = Value.emptyMap();
            try tax_page.map.put(allocator, "title", .{ .string = try content.humanizeName(allocator, tax.plural) });
            try tax_page.map.put(allocator, "url", .{ .string = tax.url });
            try tax_page.map.put(allocator, "kind", .{ .string = "taxonomy" });
            try tax_page.map.put(allocator, "lang", .{ .string = site.lang.code });
            try tax_page.map.put(allocator, "taxonomy", .{ .string = tax.plural });
            try tax_page.map.put(allocator, "content", .{ .safe_string = "" });
            const tax_out = try std.fmt.allocPrint(allocator, "{s}/index.html", .{tax.url_path});
            if (try self.registry.claim(tax_out, owner)) {
                try self.jobs.append(allocator, .{
                    .site = site,
                    .output_path = tax_out,
                    .template_name = try layouts.resolveTaxonomy(allocator, engine, tax.plural),
                    .kind = .{ .taxonomy = .{ .page = tax_page, .terms = try site.termsValue(allocator, tax) } },
                });
                try self.sitemap.append(allocator, .{ .url = tax.url, .lastmod = null });
            }
        }
    }
};

/// Per-page body length that keeps the search index inside `search_max_kb`.
/// Titles, headings, tags and descriptions are always indexed in full.
fn searchBodyLimit(site: *const content.Site) usize {
    const budget = site.config.search_max_kb * 1024;
    if (budget == 0 or site.regular_pages.len == 0) return std.math.maxInt(usize);
    var total: usize = 0;
    var metadata: usize = 0;
    for (site.regular_pages) |pi| {
        const p = &site.pages[pi];
        total += p.plain_text.len;
        metadata += p.title.len + p.url.len + p.description.len + 120;
        for (p.toc) |h| metadata += h.text.len + 3;
    }
    if (total + metadata <= budget) return std.math.maxInt(usize);
    const for_bodies = if (budget > metadata) budget - metadata else 0;
    return @max(240, for_bodies / site.regular_pages.len);
}

/// Cut `text` to at most `limit` bytes at a word boundary, never inside a UTF-8 sequence.
fn truncateText(text: []const u8, limit: usize) []const u8 {
    if (text.len <= limit) return text;
    var cut = limit;
    while (cut > 0 and (text[cut] & 0xC0) == 0x80) : (cut -= 1) {}
    const floor = cut - @min(cut, 40);
    var word = cut;
    while (word > floor and text[word] != ' ') : (word -= 1) {}
    return std.mem.trimEnd(u8, text[0..if (word > floor) word else cut], " ");
}

/// Writes generated (non-template) files, skipping ones whose bytes are unchanged.
const Emitter = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    out_dir: std.Io.Dir,
    manifest: *const Manifest,
    next: *Manifest,
    summary: *BuildSummary,
    force: bool,

    fn emit(self: *Emitter, path: []const u8, bytes: []const u8) !void {
        const hash = std.hash.Wyhash.hash(0, bytes);
        if (!self.force and self.manifest.isCurrent(self.io, self.out_dir, path, hash)) {
            self.summary.unchanged += 1;
        } else {
            try fsutil.writeFileCreatingParents(self.out_dir, self.io, path, bytes);
            self.summary.written += 1;
        }
        try self.next.entries.put(self.allocator, path, hash);
    }
};

/// Feed items newest-first, regardless of the weight-based order used for listings.
fn buildFeedItems(allocator: std.mem.Allocator, indices: []const usize, pages: []const content.Page) ![]outputs.FeedItem {
    const sorted = try allocator.dupe(usize, indices);
    const Ctx = struct { pages: []const content.Page };
    sorting.sort(usize, sorted, Ctx{ .pages = pages }, struct {
        fn lessThan(ctx: Ctx, a: usize, b: usize) bool {
            const da = ctx.pages[a].date;
            const db = ctx.pages[b].date;
            if (da != null and db != null) {
                const order = da.?.compare(db.?);
                if (order != .eq) return order == .gt;
            } else if (da != null or db != null) {
                return da != null;
            }
            return std.mem.order(u8, ctx.pages[a].source_path, ctx.pages[b].source_path) == .lt;
        }
    }.lessThan);

    const count = @min(sorted.len, outputs.max_feed_items);
    const items = try allocator.alloc(outputs.FeedItem, count);
    for (sorted[0..count], items) |pi, *item| {
        const p = &pages[pi];
        item.* = .{
            .title = p.title,
            .url = p.url,
            .description = if (p.description.len > 0) p.description else (p.summary_override orelse p.summary_html),
            .content_html = p.html,
            .date = p.date,
        };
    }
    return items;
}

fn appendListJobs(
    allocator: std.mem.Allocator,
    site: *const content.Site,
    registry: *Outputs,
    jobs: *std.ArrayList(Job),
    owner: []const u8,
    page_val: Value,
    template_name: []const u8,
    url_prefix: []const u8, // "" for home, "blog" for a section, "tags/zig" for a term
    page_indices: []const usize,
) !void {
    const paginate = site.config.paginate;
    const per_page: usize = if (paginate > 0) paginate else @max(page_indices.len, 1);
    const total_pages: usize = if (page_indices.len == 0) 1 else (page_indices.len + per_page - 1) / per_page;

    for (0..total_pages) |p_idx| {
        const page_num = p_idx + 1;
        const start = p_idx * per_page;
        const end = @min(start + per_page, page_indices.len);
        const out_path = try paginatedPath(allocator, url_prefix, page_num, "index.html");
        if (!try registry.claim(out_path, owner)) continue;

        try jobs.append(allocator, .{
            .site = site,
            .output_path = out_path,
            .template_name = template_name,
            .kind = .{ .list = .{
                .page = page_val,
                .indices = page_indices[start..end],
                .page_number = page_num,
                .total_pages = total_pages,
                .total_items = page_indices.len,
                .prev = if (page_num > 1) try site.urlFor(allocator, try paginatedPath(allocator, url_prefix, page_num - 1, "")) else null,
                .next = if (page_num < total_pages) try site.urlFor(allocator, try paginatedPath(allocator, url_prefix, page_num + 1, "")) else null,
            } },
        });
    }
}

/// "blog", 1 -> "blog/<leaf>"; "blog", 3 -> "blog/page/3/<leaf>"; "", 2 -> "page/2/<leaf>".
fn paginatedPath(allocator: std.mem.Allocator, prefix: []const u8, page_num: usize, leaf: []const u8) ![]u8 {
    const sep: []const u8 = if (prefix.len > 0) "/" else "";
    if (page_num <= 1) return std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ prefix, sep, leaf });
    return std.fmt.allocPrint(allocator, "{s}{s}page/{d}/{s}", .{ prefix, sep, page_num, leaf });
}

/// Hash of everything a build depends on. Equal hashes mean identical output.
fn computeInputHash(options: *const BuildOptions, templates_hash: u64, sites: []const content.Site) u64 {
    var hasher = std.hash.Wyhash.init(0);
    hasher.update("cairn-inputs " ++ version);
    hashU64(&hasher, options.config.config_hash);
    hashU64(&hasher, templates_hash);
    hasher.update(options.config.base_url);
    hasher.update(&.{
        0,
        @intFromBool(options.minify),
        @intFromBool(options.build_drafts),
        @intFromBool(options.build_future),
    });
    for (sites) |*site| {
        hasher.update(site.lang.code);
        hashU64(&hasher, site.data_hash);
        hashU64(&hasher, site.pages.len);
        for (site.pages) |p| {
            hasher.update(p.source_path);
            hasher.update(&.{0});
            hashU64(&hasher, p.content_hash);
        }
        hashU64(&hasher, site.assets.len);
        for (site.assets) |asset| {
            hasher.update(asset.dest_path);
            hasher.update(&.{0});
            hashU64(&hasher, asset.hash);
        }
        hashU64(&hasher, site.static_files.len);
        for (site.static_files) |sf| {
            hasher.update(sf.abs_root);
            hasher.update(&.{0});
            hasher.update(sf.rel_path);
            hasher.update(&.{0});
            hashU64(&hasher, sf.hash);
        }
    }
    return hasher.final();
}

fn hashU64(hasher: *std.hash.Wyhash, v: u64) void {
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &buf, v, .little);
    hasher.update(&buf);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const TestSite = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    root: []const u8,
    out_path: []const u8,

    fn init() !TestSite {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        errdefer arena.deinit();
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        const root = try std.fmt.allocPrint(arena.allocator(), ".zig-cache/tmp/{s}", .{&tmp.sub_path});
        return .{
            .arena = arena,
            .tmp = tmp,
            .root = root,
            .out_path = try std.fs.path.join(arena.allocator(), &.{ root, "public" }),
        };
    }

    fn deinit(self: *TestSite) void {
        self.tmp.cleanup();
        self.arena.deinit();
    }

    fn write(self: *TestSite, sub_path: []const u8, data: []const u8) !void {
        try fsutil.writeFileCreatingParents(self.tmp.dir, std.testing.io, sub_path, data);
    }

    fn build(self: *TestSite, diag: *Diagnostics, overrides: struct { minify: bool = false, base_url: ?[]const u8 = null, parallel: bool = true }) !BuildSummary {
        const a = self.arena.allocator();
        var cfg = try Config.load(a, std.testing.io, self.root, diag);
        if (overrides.base_url) |bu| cfg.setBaseUrl(bu);
        return buildSite(a, std.testing.io, .{
            .site_root = self.root,
            .out_dir = self.out_path,
            .config = cfg,
            .minify = overrides.minify,
            .parallel = overrides.parallel,
        }, diag);
    }

    fn read(self: *TestSite, sub_path: []const u8) ![]u8 {
        const a = self.arena.allocator();
        var out_dir = try fsutil.openDirPath(std.testing.io, self.out_path, .{});
        defer out_dir.close(std.testing.io);
        return fsutil.readFileAlloc(out_dir, std.testing.io, sub_path, a, 16 * 1024 * 1024);
    }

    fn exists(self: *TestSite, sub_path: []const u8) bool {
        var out_dir = fsutil.openDirPath(std.testing.io, self.out_path, .{}) catch return false;
        defer out_dir.close(std.testing.io);
        return fsutil.pathExists(out_dir, std.testing.io, sub_path);
    }
};

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("\nexpected to find:\n  {s}\nin:\n{s}\n", .{ needle, haystack });
        return error.TestExpectedContains;
    }
}

test "end-to-end build: sections, bundles, taxonomies, data, shortcodes, pagination, aliases, RSS, sitemap, search" {
    var t = try TestSite.init();
    defer t.deinit();
    const a = t.arena.allocator();

    try t.write("cairn.toml",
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
    );
    try t.write("data/team.toml", "lead = \"Ada Lovelace\"\n");
    try t.write("themes/base/layouts/partials/footer.html", "<footer>Theme Footer: {{ site.data.team.lead }}</footer>");
    try t.write("content/_index.md", "---\ntitle: Welcome Home\n---\nHello from Cairn.\n");
    try t.write("content/blog/_index.md", "---\ntitle: Engineering Blog\n---\nStories and releases.\n");
    try t.write("content/blog/first-post/index.md",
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
        \\Full body needle: quantum-cairn-token. See [the second post](../second-post.md#top)
        \\and ![the diagram](diagram.svg).
        \\
    );
    try t.write("content/blog/first-post/diagram.svg", "<svg></svg>");
    try t.write("content/blog/second-post.md",
        \\---
        \\title: Second Post
        \\date: 2026-02-20
        \\tags: [zig]
        \\---
        \\Second body text.
        \\
    );
    try t.write("content/blog/draft-post.md", "---\ntitle: Secret Draft\ndraft: true\n---\nShould be excluded by default.\n");

    var diag1 = Diagnostics.init(a);
    const s1 = try t.build(&diag1, .{});
    try std.testing.expect(!diag1.hasErrors());
    try std.testing.expect(s1.pages >= 8);
    try std.testing.expectEqual(@as(usize, 1), s1.static_files);
    try std.testing.expectEqual(@as(usize, 1), s1.aliases);
    try std.testing.expect(!s1.up_to_date);

    // Rendered single page: shortcode, theme footer with data file, fingerprinted CSS, TOC anchor
    const post1 = try t.read("blog/first-post/index.html");
    try expectContains(post1, "Theme Footer: Ada Lovelace");
    try expectContains(post1, "<figcaption>System diagram</figcaption>");
    try expectContains(post1, "id=\"architecture\"");
    try expectContains(post1, "/css/style.");
    // Source-relative links resolve to published URLs
    try expectContains(post1, "<a href=\"/blog/second-post/#top\">the second post</a>");
    try expectContains(post1, "<img src=\"/blog/first-post/diagram.svg\"");

    // Only assets that templates fingerprint are emitted, and only once
    try std.testing.expect(!t.exists("css/style.css"));
    try std.testing.expect(t.exists("blog/first-post/diagram.svg"));
    try std.testing.expect(!t.exists("blog/draft-post/index.html"));
    try std.testing.expect(t.exists("page/2/index.html"));
    try std.testing.expect(t.exists("blog/page/2/index.html"));
    try std.testing.expect(t.exists("series/launch/index.html"));
    try std.testing.expect(t.exists("tags/index.html"));

    try expectContains(try t.read("old-first/index.html"), "url=/blog/first-post/");

    const rss = try t.read("rss.xml");
    try expectContains(rss, "<title>First Post</title>");
    // Newest first, independent of listing order
    try std.testing.expect(std.mem.indexOf(u8, rss, "Second Post").? < std.mem.indexOf(u8, rss, "First Post").?);
    try std.testing.expect(t.exists("blog/rss.xml"));
    try expectContains(try t.read("sitemap.xml"), "<loc>https://example.com/tags/</loc>");
    try std.testing.expect(t.exists("robots.txt"));
    try expectContains(try t.read("search-index.json"), "quantum-cairn-token");

    // Nothing changed: the whole build is skipped
    var diag2 = Diagnostics.init(a);
    const s2 = try t.build(&diag2, .{});
    try std.testing.expect(s2.up_to_date);
    try std.testing.expectEqual(@as(usize, 0), s2.written);

    // A site layout overrides the theme layout; every page that uses it is rewritten
    try t.write("layouts/partials/footer.html", "<footer>Site Override Footer</footer>");
    var diag3 = Diagnostics.init(a);
    const s3 = try t.build(&diag3, .{});
    try std.testing.expect(s3.written >= s1.pages);
    try expectContains(try t.read("blog/first-post/index.html"), "Site Override Footer");
}

test "editing one page updates every page that shows it, and only those" {
    var t = try TestSite.init();
    defer t.deinit();
    const a = t.arena.allocator();

    try t.write("cairn.toml", "title = \"T\"\nbase_url = \"https://example.com\"\n");
    // `site.pages` is assembled before Markdown is rendered; it must still expose rendered fields.
    try t.write("layouts/partials/footer.html", "<footer>{% for p in site.pages %}[{{ p.title }}:{{ p.word_count }}:{{ p.summary }}]{% endfor %}</footer>");
    try t.write("content/blog/alpha.md", "---\ntitle: Alpha\ndate: 2026-01-01\ntags: [one]\n---\nAlpha summary original.\n");
    try t.write("content/blog/beta.md", "---\ntitle: Beta\ndate: 2026-01-02\n---\nBeta body.\n");
    try t.write("content/about.md", "---\ntitle: About\n---\nAbout body.\n");

    var d1 = Diagnostics.init(a);
    _ = try t.build(&d1, .{});
    try expectContains(try t.read("index.html"), "Alpha summary original.");
    try expectContains(try t.read("about/index.html"), "[Alpha:3:<p>Alpha summary original.</p>]");

    // Change Alpha's body (and therefore its summary) and its tags.
    try t.write("content/blog/alpha.md", "---\ntitle: Alpha\ndate: 2026-01-01\ntags: [two]\n---\nAlpha summary EDITED.\n");
    var d2 = Diagnostics.init(a);
    const s2 = try t.build(&d2, .{});

    // The listing pages used to keep the stale summary.
    try expectContains(try t.read("index.html"), "Alpha summary EDITED.");
    try expectContains(try t.read("blog/index.html"), "Alpha summary EDITED.");
    try expectContains(try t.read("rss.xml"), "Alpha summary EDITED.");
    // Old term page is gone (with its now-empty directory); the new one exists.
    try std.testing.expect(!t.exists("tags/one/index.html"));
    try std.testing.expect(!t.exists("tags/one"));
    try std.testing.expect(t.exists("tags/two/index.html"));
    try std.testing.expect(s2.removed >= 1);
    // Pages that do not show Alpha were left untouched on disk.
    try std.testing.expect(s2.unchanged >= 2);
    try std.testing.expect(s2.written < s2.written + s2.unchanged);

    // Turning a file into a bundle keeps its URL; the output must survive the cleanup.
    try t.tmp.dir.deleteFile(std.testing.io, "content/about.md");
    try t.write("content/about/index.md", "---\ntitle: About\n---\nAbout body.\n");
    var d3 = Diagnostics.init(a);
    _ = try t.build(&d3, .{});
    try std.testing.expect(t.exists("about/index.html"));
}

test "conflicting outputs and unsafe paths are reported instead of silently overwritten" {
    var t = try TestSite.init();
    defer t.deinit();
    const a = t.arena.allocator();

    try t.write("content/blog/hello.md", "---\ntitle: File\n---\nA\n");
    try t.write("content/blog/hello/index.md", "---\ntitle: Bundle\n---\nB\n");
    var d1 = Diagnostics.init(a);
    try std.testing.expectError(error.BuildFailed, t.build(&d1, .{}));
    try expectContains(try d1.format(a), "output-conflict");

    try t.tmp.dir.deleteFile(std.testing.io, "content/blog/hello.md");
    try t.write("content/blog/escape.md", "---\ntitle: Escape\nurl: ../../outside/\naliases: [\"../../../also-outside\"]\n---\nC\n");
    var d2 = Diagnostics.init(a);
    _ = try t.build(&d2, .{});
    try std.testing.expectEqual(@as(usize, 2), d2.warningCount());
    try std.testing.expect(t.exists("blog/escape/index.html"));
    try std.testing.expect(!fsutil.pathExists(t.tmp.dir, std.testing.io, "outside"));

    // The output directory may never be the site itself.
    var d3 = Diagnostics.init(a);
    const cfg = try Config.defaults(a);
    try std.testing.expectError(error.BuildFailed, buildSite(a, std.testing.io, .{ .site_root = t.root, .out_dir = t.root, .config = cfg }, &d3));
}

test "sub-path deployments prefix every generated URL" {
    var t = try TestSite.init();
    defer t.deinit();
    const a = t.arena.allocator();

    try t.write("cairn.toml", "title = \"Docs\"\nbase_url = \"https://user.github.io/project/\"\n");
    try t.write("content/guide/intro.md", "---\ntitle: Intro\ntags: [start]\n---\nSee [setup](setup.md) and [home](/).\n");
    try t.write("content/guide/setup.md", "---\ntitle: Setup\n---\nBody.\n");

    var d = Diagnostics.init(a);
    _ = try t.build(&d, .{ .minify = true });
    try std.testing.expect(!d.hasErrors());

    const intro = try t.read("guide/intro/index.html");
    try expectContains(intro, "href=\"/project/guide/setup/\"");
    try expectContains(intro, "<a href=\"/project/\">home</a>");
    try expectContains(intro, "href=\"/project/css/style.");
    try expectContains(intro, "rel=\"canonical\" href=\"https://user.github.io/project/guide/intro/\"");
    try expectContains(intro, "href=\"/project/tags/start/\"");
    // Files are still written relative to the output root.
    try std.testing.expect(t.exists("guide/setup/index.html"));
    try expectContains(try t.read("sitemap.xml"), "<loc>https://user.github.io/project/guide/intro/</loc>");
    // Minified output keeps the space between inline elements.
    try expectContains(intro, "See <a href=\"/project/guide/setup/\">setup</a> and <a");
}

test "broken templates, broken links and unknown shortcodes are diagnosed" {
    var t = try TestSite.init();
    defer t.deinit();
    const a = t.arena.allocator();

    // Enough pages for the worker pool to spread across threads.
    for (0..8) |idx| {
        const sub = try std.fmt.allocPrint(a, "content/blog/p-{d}.md", .{idx});
        const body = if (idx == 0)
            "---\ntitle: P0\n---\n{{< does_not_exist >}}\n\n[gone](missing.md)\n"
        else
            "---\ntitle: Post\n---\nHello.\n";
        try t.write(sub, body);
    }

    var diag_warn = Diagnostics.init(a);
    const s = try t.build(&diag_warn, .{});
    try std.testing.expectEqual(@as(usize, 2), s.warnings);
    const report = try diag_warn.format(a);
    try expectContains(report, "unknown-shortcode");
    try expectContains(report, "broken-link");

    try t.write("layouts/single.html", "<h1>{{ page.title | nonexistent_filter }}</h1>");
    var diag_err = Diagnostics.init(a);
    try std.testing.expectError(error.BuildFailed, t.build(&diag_err, .{}));
    try expectContains(try diag_err.format(a), "layouts/single.html:1");

    // Fixing the template recovers, single-threaded this time.
    try t.write("layouts/single.html", "<h1>{{ page.title }}</h1>");
    var diag_ok = Diagnostics.init(a);
    _ = try t.build(&diag_ok, .{ .parallel = false });
    try expectContains(try t.read("blog/p-1/index.html"), "<h1>Post</h1>");
}

test "search bodies are trimmed at word and UTF-8 boundaries" {
    try std.testing.expectEqualStrings("short", truncateText("short", 100));
    try std.testing.expectEqualStrings("alpha beta", truncateText("alpha beta gamma delta", 13));
    const cut = truncateText("ééééééééé", 5);
    try std.testing.expect(std.unicode.utf8ValidateSlice(cut));
    try std.testing.expect(cut.len <= 5);
}

test "multilingual: per-language trees, translations, i18n strings, shared resources" {
    var t = try TestSite.init();
    defer t.deinit();
    const a = t.arena.allocator();

    try t.write("cairn.toml",
        \\title = "Site"
        \\base_url = "https://example.com"
        \\default_language = "en"
        \\[languages.en]
        \\name = "English"
        \\[languages.fr]
        \\name = "Français"
        \\title = "Le Site"
        \\
    );
    try t.write("i18n/en.toml", "home = \"Home\"\nread = \"Read more\"\n");
    try t.write("i18n/fr.toml", "home = \"Accueil\"\n");
    try t.write("layouts/partials/footer.html", "<footer>{{ t(\"read\") }}|{{ t(\"missing\", \"fallback\") }}|{{ site.language }}</footer>");
    try t.write("content/_index.md", "---\ntitle: Welcome\n---\nHello.\n");
    try t.write("content/_index.fr.md", "---\ntitle: Bienvenue\n---\nBonjour.\n");
    try t.write("content/blog/post/index.md", "---\ntitle: Post\ntags: [news]\n---\nSee [other](../other.md) ![pic](pic.png)\n");
    try t.write("content/blog/post/index.fr.md", "---\ntitle: Article\ntags: [actus]\n---\nVoir [autre](../other.md) ![image](pic.png)\n");
    try t.write("content/blog/post/pic.png", "PNG");
    try t.write("content/blog/other.md", "---\ntitle: Other\n---\nEnglish only? No.\n");
    try t.write("content/blog/other.fr.md", "---\ntitle: Autre\n---\nFrançais.\n");
    try t.write("content/blog/english-only.md", "---\ntitle: English Only\n---\nNo translation.\n");

    var d = Diagnostics.init(a);
    _ = try t.build(&d, .{});
    try std.testing.expectEqualStrings("", try d.format(a));

    // Default language at the root, the other one under /fr/.
    const en = try t.read("blog/post/index.html");
    const fr = try t.read("fr/blog/post/index.html");
    try expectContains(en, "<html lang=\"en\">");
    try expectContains(fr, "<html lang=\"fr\">");
    try expectContains(fr, "<title>Article · Le Site</title>");
    // hreflang alternates and a switcher that lands on the translated page.
    try expectContains(en, "<link rel=\"alternate\" hreflang=\"fr\" href=\"https://example.com/fr/blog/post/\">");
    try expectContains(en, "<a class=\"lang\" href=\"/fr/blog/post/\" hreflang=\"fr\">Français</a>");
    try expectContains(fr, "<a class=\"lang\" href=\"/blog/post/\" hreflang=\"en\">English</a>");
    // Links resolve inside the reader's language; bundle files are published once and shared.
    try expectContains(en, "<a href=\"/blog/other/\">other</a>");
    try expectContains(fr, "<a href=\"/fr/blog/other/\">autre</a>");
    try expectContains(fr, "<img src=\"/blog/post/pic.png\"");
    try std.testing.expect(t.exists("blog/post/pic.png"));
    try std.testing.expect(!t.exists("fr/blog/post/pic.png"));
    // UI strings fall back to the default language, then to the given text.
    try expectContains(en, "<footer>Read more|fallback|en</footer>");
    try expectContains(fr, "<footer>Read more|fallback|fr</footer>");
    try expectContains(fr, ">Accueil</a>");
    // Each language has its own lists, taxonomies, feed and search index.
    try std.testing.expect(t.exists("fr/tags/actus/index.html"));
    try std.testing.expect(!t.exists("fr/tags/news/index.html"));
    try std.testing.expect(t.exists("fr/rss.xml"));
    try std.testing.expect(t.exists("fr/search-index.json"));
    try std.testing.expect(!t.exists("fr/blog/english-only/index.html"));
    try expectContains(try t.read("fr/index.html"), "Bienvenue");
    // An untranslated page points the switcher at the other language's home page.
    try expectContains(try t.read("blog/english-only/index.html"), "<a class=\"lang\" href=\"/fr/\" hreflang=\"fr\">Français</a>");
    const sitemap = try t.read("sitemap.xml");
    try expectContains(sitemap, "<loc>https://example.com/fr/blog/post/</loc>");
    try expectContains(sitemap, "<loc>https://example.com/blog/post/</loc>");
}

test "images: intrinsic dimensions, automatic resizing, resize() in templates" {
    var t = try TestSite.init();
    defer t.deinit();
    const a = t.arena.allocator();
    const image = @import("image/image.zig");

    // A 96x48 PNG and a 300x150 JPEG made with the built-in encoders.
    const wide = try a.alloc(u8, 300 * 150 * 3);
    for (wide, 0..) |*p, i| p.* = @truncate((i / 3) % 251);
    const small = try a.alloc(u8, 96 * 48 * 3);
    for (small, 0..) |*p, i| p.* = @truncate(i * 5);
    try t.write("content/post/photo.jpg", try image.encodeJpeg(a, .{ .width = 300, .height = 150, .channels = 3, .pixels = wide }, 90));
    try t.write("static/img/logo.png", try image.encodePng(a, .{ .width = 96, .height = 48, .channels = 3, .pixels = small }));
    try t.write("content/post/index.md", "---\ntitle: Post\n---\n![Photo](photo.jpg)\n\n![Logo](/img/logo.png)\n");
    try t.write("layouts/partials/footer.html",
        \\{% set thumb = resize("img/logo.png", 32) %}<img class="thumb" src="{{ thumb.url }}" width="{{ thumb.width }}" height="{{ thumb.height }}">
        \\{% set full = image("/img/logo.png") %}<i>{{ full.width }}x{{ full.height }}</i>
    );

    // Default: images keep their file and gain intrinsic dimensions.
    try t.write("cairn.toml", "title = \"T\"\n");
    var d1 = Diagnostics.init(a);
    const s1 = try t.build(&d1, .{});
    try std.testing.expectEqualStrings("", try d1.format(a));
    const page1 = try t.read("post/index.html");
    try expectContains(page1, "<img src=\"/post/photo.jpg\" alt=\"Photo\" width=\"300\" style=\"aspect-ratio:300/150\" loading=\"lazy\" decoding=\"async\">");
    try expectContains(page1, "<img src=\"/img/logo.png\" alt=\"Logo\" width=\"96\" style=\"aspect-ratio:96/48\"");
    try expectContains(page1, "<img class=\"thumb\" src=\"/img/logo.32w.png\" width=\"32\" height=\"16\">");
    try expectContains(page1, "<i>96x48</i>");
    try std.testing.expectEqual(@as(usize, 1), s1.images);
    try std.testing.expectEqual(@as(u32, 32), image.probe(try t.read("img/logo.32w.png")).?.width);

    // image_max_width: wide Markdown images are replaced by a resized copy.
    try t.write("cairn.toml", "title = \"T\"\nimage_max_width = 120\n");
    var d2 = Diagnostics.init(a);
    const s2 = try t.build(&d2, .{});
    const page2 = try t.read("post/index.html");
    try expectContains(page2, "<img src=\"/post/photo.120w.jpg\" alt=\"Photo\" width=\"120\" style=\"aspect-ratio:120/60\"");
    try expectContains(page2, "<img src=\"/img/logo.png\" alt=\"Logo\" width=\"96\" style=\"aspect-ratio:96/48\"");
    const resized = image.probe(try t.read("post/photo.120w.jpg")).?;
    try std.testing.expectEqual(@as(u32, 120), resized.width);
    try std.testing.expectEqual(@as(u32, 60), resized.height);
    try std.testing.expect(t.exists("post/photo.jpg")); // the original stays available
    try std.testing.expectEqual(@as(usize, 2), s2.images);

    // image_format = "webp": JPEG photos are published as WebP, PNG stays PNG.
    try t.write("cairn.toml", "title = \"T\"\nimage_format = \"webp\"\n");
    var d4 = Diagnostics.init(a);
    _ = try t.build(&d4, .{});
    try std.testing.expectEqualStrings("", try d4.format(a));
    const page4 = try t.read("post/index.html");
    try expectContains(page4, "<img src=\"/post/photo.webp\" alt=\"Photo\" width=\"300\" style=\"aspect-ratio:300/150\"");
    try expectContains(page4, "<img src=\"/img/logo.png\" alt=\"Logo\"");
    const webp_meta = image.probe(try t.read("post/photo.webp")).?;
    try std.testing.expectEqual(image.Format.webp, webp_meta.format);
    try std.testing.expectEqual(@as(u32, 300), webp_meta.width);
    try std.testing.expect(!t.exists("post/photo.120w.jpg")); // the previous variant is cleaned up

    try t.write("cairn.toml", "title = \"T\"\nimage_max_width = 120\n");
    var d5 = Diagnostics.init(a);
    _ = try t.build(&d5, .{});

    // Touching only text reuses the resized files instead of re-encoding them.
    try t.write("content/post/index.md", "---\ntitle: Post\n---\n![Photo](photo.jpg)\n\n![Logo](/img/logo.png)\n\nMore text.\n");
    var d3 = Diagnostics.init(a);
    const s3 = try t.build(&d3, .{});
    try std.testing.expect(s3.unchanged >= 2);
    try std.testing.expect(t.exists("post/photo.120w.jpg"));
    try std.testing.expect(t.exists("img/logo.32w.png"));
}

test "multilingual: one content directory per language" {
    var t = try TestSite.init();
    defer t.deinit();
    const a = t.arena.allocator();

    try t.write("cairn.toml",
        \\title = "Site"
        \\[languages.en]
        \\name = "English"
        \\content_dir = "content/en"
        \\[languages.de]
        \\name = "Deutsch"
        \\content_dir = "de"
        \\
    );
    try t.write("content/en/_index.md", "---\ntitle: Home\n---\nHi.\n");
    try t.write("content/de/_index.md", "---\ntitle: Start\n---\nHallo.\n");
    try t.write("content/en/docs/guide/index.md", "---\ntitle: Guide\n---\n![shot](shot.png) and [setup](../setup.md)\n");
    try t.write("content/en/docs/guide/shot.png", "EN");
    try t.write("content/de/docs/guide/index.md", "---\ntitle: Anleitung\n---\n![bild](shot.png) und [setup](../setup.md)\n");
    try t.write("content/de/docs/guide/shot.png", "DE");
    try t.write("content/en/docs/setup.md", "---\ntitle: Setup\n---\nx\n");
    try t.write("content/de/docs/setup.md", "---\ntitle: Einrichtung\n---\nx\n");
    // A layout variant for one language.
    try t.write("layouts/partials/footer.de.html", "<footer>Impressum</footer>");

    var d = Diagnostics.init(a);
    _ = try t.build(&d, .{});
    try std.testing.expectEqualStrings("", try d.format(a));

    // The language directory is not part of the URL; the default language sits at the root.
    const en = try t.read("docs/guide/index.html");
    const de = try t.read("de/docs/guide/index.html");
    try std.testing.expect(!t.exists("en/docs/guide/index.html"));
    try expectContains(en, "<a href=\"/docs/setup/\">setup</a>");
    try expectContains(de, "<a href=\"/de/docs/setup/\">setup</a>");
    // Each language keeps its own copy of a file that exists in both directories.
    try expectContains(en, "<img src=\"/docs/guide/shot.png\"");
    try expectContains(de, "<img src=\"/de/docs/guide/shot.png\"");
    try std.testing.expectEqualStrings("EN", try t.read("docs/guide/shot.png"));
    try std.testing.expectEqualStrings("DE", try t.read("de/docs/guide/shot.png"));
    // Pages are still paired as translations, and the German footer variant is used.
    try expectContains(en, "hreflang=\"de\" href=\"/de/docs/guide/\"");
    try expectContains(de, "<footer>Impressum</footer>");
    try std.testing.expect(std.mem.indexOf(u8, en, "Impressum") == null);
    try expectContains(try t.read("de/index.html"), "Start");
}
