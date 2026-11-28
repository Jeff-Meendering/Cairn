const std = @import("std");
const fsutil = @import("fsutil.zig");
const paths = @import("paths.zig");
const defaults = @import("defaults.zig");
const template = @import("template/engine.zig");
const Diagnostics = @import("diagnostics.zig").Diagnostics;

pub const LoadedTemplates = struct {
    engine: template.Engine,
    templates_hash: u64,
};

pub fn loadAll(
    allocator: std.mem.Allocator,
    io: std.Io,
    site_root: []const u8,
    theme_name: ?[]const u8,
    base_url: []const u8,
    base_path: []const u8,
    diagnostics: *Diagnostics,
) !LoadedTemplates {
    var engine = template.Engine.init(allocator);
    engine.base_url = base_url;
    engine.base_path = base_path;

    // Collect raw template sources in override order:
    // 1. Built-in defaults
    // 2. themes/<theme>/layouts/
    // 3. layouts/
    var sources = std.StringArrayHashMapUnmanaged([]const u8).empty;

    for (defaults.default_templates) |dt| {
        try sources.put(allocator, dt.name, dt.source);
    }

    if (theme_name) |tname| {
        const theme_layouts = try std.fs.path.join(allocator, &.{ site_root, "themes", tname, "layouts" });
        try loadDirInto(allocator, io, theme_layouts, &sources);
    }

    const site_layouts = try std.fs.path.join(allocator, &.{ site_root, "layouts" });
    try loadDirInto(allocator, io, site_layouts, &sources);

    // Directory iteration order varies by filesystem; sort so the hash is stable.
    const ByName = struct {
        keys: []const []const u8,
        pub fn lessThan(ctx: @This(), a: usize, b: usize) bool {
            return std.mem.order(u8, ctx.keys[a], ctx.keys[b]) == .lt;
        }
    };
    sources.sortUnstable(ByName{ .keys = sources.keys() });

    var hasher = std.hash.Wyhash.init(0);
    var it = sources.iterator();
    while (it.next()) |entry| {
        hasher.update(entry.key_ptr.*);
        hasher.update(&.{0});
        hasher.update(entry.value_ptr.*);
        hasher.update(&.{0});

        // Report every broken template in one pass instead of stopping at the first.
        var err_info: template.ErrorInfo = .{};
        engine.addTemplate(entry.key_ptr.*, entry.value_ptr.*, &err_info) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                const display = try std.fmt.allocPrint(allocator, "layouts/{s}", .{err_info.template_name});
                try diagnostics.errAt("template-parse", display, err_info.line, err_info.column, err_info.message);
            },
        };
    }

    return .{
        .engine = engine,
        .templates_hash = hasher.final(),
    };
}

fn loadDirInto(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,
    sources: *std.StringArrayHashMapUnmanaged([]const u8),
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
        const data = try fsutil.readFileAlloc(dir, io, entry.path, allocator, 4 * 1024 * 1024);
        try sources.put(allocator, rel, data);
    }
}

pub fn resolveHome(engine: *const template.Engine) []const u8 {
    const candidates = [_][]const u8{ "index.html", "_default/index.html", "_default/list.html", "list.html" };
    for (candidates) |c| if (engine.hasTemplate(c)) return c;
    return "index.html";
}

pub fn resolveSingle(
    allocator: std.mem.Allocator,
    engine: *const template.Engine,
    section: []const u8,
    page_type: ?[]const u8,
    layout_override: ?[]const u8,
) ![]const u8 {
    const kind_name = layout_override orelse "single";
    const sec_or_type = page_type orelse section;

    if (sec_or_type.len > 0) {
        const c1 = try std.fmt.allocPrint(allocator, "{s}/{s}.html", .{ sec_or_type, kind_name });
        if (engine.hasTemplate(c1)) return c1;
    }
    if (section.len > 0 and !std.mem.eql(u8, section, sec_or_type)) {
        const c2 = try std.fmt.allocPrint(allocator, "{s}/{s}.html", .{ section, kind_name });
        if (engine.hasTemplate(c2)) return c2;
    }
    if (layout_override != null) {
        const c3 = try std.fmt.allocPrint(allocator, "_default/{s}.html", .{kind_name});
        if (engine.hasTemplate(c3)) return c3;
        const c4 = try std.fmt.allocPrint(allocator, "{s}.html", .{kind_name});
        if (engine.hasTemplate(c4)) return c4;
    }
    if (sec_or_type.len > 0) {
        const c5 = try std.fmt.allocPrint(allocator, "{s}/single.html", .{sec_or_type});
        if (engine.hasTemplate(c5)) return c5;
    }
    if (section.len > 0) {
        const c6 = try std.fmt.allocPrint(allocator, "{s}/single.html", .{section});
        if (engine.hasTemplate(c6)) return c6;
    }
    if (engine.hasTemplate("_default/single.html")) return "_default/single.html";
    return "single.html";
}

pub fn resolveSection(
    allocator: std.mem.Allocator,
    engine: *const template.Engine,
    section: []const u8,
    layout_override: ?[]const u8,
) ![]const u8 {
    if (layout_override) |lo| {
        if (section.len > 0) {
            const c1 = try std.fmt.allocPrint(allocator, "{s}/{s}.html", .{ section, lo });
            if (engine.hasTemplate(c1)) return c1;
        }
        const c2 = try std.fmt.allocPrint(allocator, "_default/{s}.html", .{lo});
        if (engine.hasTemplate(c2)) return c2;
        const c3 = try std.fmt.allocPrint(allocator, "{s}.html", .{lo});
        if (engine.hasTemplate(c3)) return c3;
    }
    if (section.len > 0) {
        const c4 = try std.fmt.allocPrint(allocator, "{s}/list.html", .{section});
        if (engine.hasTemplate(c4)) return c4;
        // Also check top-level section if nested (e.g. docs/guides -> docs/list.html)
        if (std.mem.indexOfScalar(u8, section, '/')) |slash| {
            const top = section[0..slash];
            const c5 = try std.fmt.allocPrint(allocator, "{s}/list.html", .{top});
            if (engine.hasTemplate(c5)) return c5;
        }
    }
    if (engine.hasTemplate("_default/list.html")) return "_default/list.html";
    return "list.html";
}

pub fn resolveTaxonomy(allocator: std.mem.Allocator, engine: *const template.Engine, plural: []const u8) ![]const u8 {
    const c1 = try std.fmt.allocPrint(allocator, "{s}/taxonomy.html", .{plural});
    if (engine.hasTemplate(c1)) return c1;
    if (engine.hasTemplate("_default/taxonomy.html")) return "_default/taxonomy.html";
    if (engine.hasTemplate("taxonomy.html")) return "taxonomy.html";
    return "list.html";
}

pub fn resolveTerm(allocator: std.mem.Allocator, engine: *const template.Engine, plural: []const u8, singular: []const u8) ![]const u8 {
    const c1 = try std.fmt.allocPrint(allocator, "{s}/term.html", .{plural});
    if (engine.hasTemplate(c1)) return c1;
    const c2 = try std.fmt.allocPrint(allocator, "{s}/term.html", .{singular});
    if (engine.hasTemplate(c2)) return c2;
    if (engine.hasTemplate("_default/term.html")) return "_default/term.html";
    if (engine.hasTemplate("term.html")) return "term.html";
    return "list.html";
}

pub fn resolve404(engine: *const template.Engine) []const u8 {
    if (engine.hasTemplate("404.html")) return "404.html";
    if (engine.hasTemplate("_default/404.html")) return "_default/404.html";
    return "404.html";
}

test "layout lookup prefers section override over default" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var engine = template.Engine.init(a);
    try engine.addTemplate("single.html", "default", null);
    try engine.addTemplate("blog/single.html", "blog", null);
    try engine.addTemplate("docs/custom.html", "custom", null);

    try std.testing.expectEqualStrings("blog/single.html", try resolveSingle(a, &engine, "blog", null, null));
    try std.testing.expectEqualStrings("single.html", try resolveSingle(a, &engine, "notes", null, null));
    try std.testing.expectEqualStrings("docs/custom.html", try resolveSingle(a, &engine, "docs", null, "custom"));
}
