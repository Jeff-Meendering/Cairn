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

const SourceEntry = struct {
    data: []const u8,
    display_prefix: []const u8,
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

    // Override order: built-in defaults -> theme -> site layouts.
    var sources = std.StringArrayHashMapUnmanaged(SourceEntry).empty;
    defer sources.deinit(allocator);

    for (defaults.default_templates) |dt| {
        try sources.put(allocator, dt.name, .{ .data = dt.source, .display_prefix = "layouts/" });
    }

    if (theme_name) |tname| {
        const theme_layouts = try std.fs.path.join(allocator, &.{ site_root, "themes", tname, "layouts" });
        defer allocator.free(theme_layouts);
        const prefix = try std.fmt.allocPrint(allocator, "themes/{s}/layouts/", .{tname});
        defer allocator.free(prefix);
        try loadDirInto(allocator, io, theme_layouts, prefix, &sources);
    }

    const site_layouts = try std.fs.path.join(allocator, &.{ site_root, "layouts" });
    defer allocator.free(site_layouts);
    try loadDirInto(allocator, io, site_layouts, "layouts/", &sources);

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
        hasher.update(entry.value_ptr.data);
        hasher.update(&.{0});

        var err_info: template.ErrorInfo = .{};
        engine.addTemplate(entry.key_ptr.*, entry.value_ptr.data, &err_info) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                const display = try std.fmt.allocPrint(allocator, "{s}{s}", .{ entry.value_ptr.display_prefix, err_info.template_name });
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
    display_prefix: []const u8,
    sources: *std.StringArrayHashMapUnmanaged(SourceEntry),
) !void {
    var dir = fsutil.openDirPath(io, dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return,
        else => |e| return e,
    };
    defer dir.close(io);

    const owned_prefix = try allocator.dupe(u8, display_prefix);
    var walker = try dir.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory) continue;
        const rel = try paths.toUrlPath(allocator, entry.path);
        if (paths.hasAnyHiddenSegment(rel)) continue;
        const data = fsutil.readFileAlloc(dir, io, entry.path, allocator, 4 * 1024 * 1024) catch |err| switch (err) {
            error.IsDir => continue,
            else => |e| return e,
        };
        try sources.put(allocator, rel, .{ .data = data, .display_prefix = owned_prefix });
    }
}

fn findFmt(allocator: std.mem.Allocator, engine: *const template.Engine, lang: []const u8, comptime fmt: []const u8, args: anytype) !?[]const u8 {
    var stack_buf: [512]u8 = undefined;
    if (std.fmt.bufPrint(&stack_buf, fmt, args)) |cand| {
        if (engine.hasTemplateForLang(cand, lang)) return try allocator.dupe(u8, cand);
        return null;
    } else |_| {}
    const cand = try std.fmt.allocPrint(allocator, fmt, args);
    if (engine.hasTemplateForLang(cand, lang)) return cand;
    allocator.free(cand);
    return null;
}

pub fn resolveHome(engine: *const template.Engine, lang: []const u8) []const u8 {
    const candidates = [_][]const u8{ "_default/index.html", "index.html", "_default/list.html", "list.html" };
    for (candidates) |c| if (engine.hasTemplateForLang(c, lang)) return c;
    return "index.html";
}

pub fn resolveSingle(
    allocator: std.mem.Allocator,
    engine: *const template.Engine,
    section: []const u8,
    page_type: ?[]const u8,
    layout_override: ?[]const u8,
    lang: []const u8,
) ![]const u8 {
    const kind_name = layout_override orelse "single";
    const sec_or_type = page_type orelse section;

    if (sec_or_type.len > 0) {
        if (try findFmt(allocator, engine, lang, "{s}/{s}.html", .{ sec_or_type, kind_name })) |found| return found;
    }
    if (section.len > 0 and !std.mem.eql(u8, section, sec_or_type)) {
        if (try findFmt(allocator, engine, lang, "{s}/{s}.html", .{ section, kind_name })) |found| return found;
    }
    if (layout_override != null) {
        if (try findFmt(allocator, engine, lang, "_default/{s}.html", .{kind_name})) |found| return found;
        if (try findFmt(allocator, engine, lang, "{s}.html", .{kind_name})) |found| return found;
        if (sec_or_type.len > 0) {
            if (try findFmt(allocator, engine, lang, "{s}/single.html", .{sec_or_type})) |found| return found;
        }
        if (section.len > 0 and !std.mem.eql(u8, section, sec_or_type)) {
            if (try findFmt(allocator, engine, lang, "{s}/single.html", .{section})) |found| return found;
        }
    }
    // Also check ancestor sections for nested paths (e.g. docs/guides -> docs/single.html).
    var cur = section;
    while (std.mem.lastIndexOfScalar(u8, cur, '/')) |slash| {
        cur = cur[0..slash];
        if (try findFmt(allocator, engine, lang, "{s}/{s}.html", .{ cur, kind_name })) |found| return found;
        if (layout_override != null) {
            if (try findFmt(allocator, engine, lang, "{s}/single.html", .{cur})) |found| return found;
        }
    }
    if (engine.hasTemplateForLang("_default/single.html", lang)) return "_default/single.html";
    return "single.html";
}

pub fn resolveSection(
    allocator: std.mem.Allocator,
    engine: *const template.Engine,
    section: []const u8,
    layout_override: ?[]const u8,
    lang: []const u8,
) ![]const u8 {
    if (layout_override) |lo| {
        if (section.len > 0) {
            if (try findFmt(allocator, engine, lang, "{s}/{s}.html", .{ section, lo })) |found| return found;
        }
        if (try findFmt(allocator, engine, lang, "_default/{s}.html", .{lo})) |found| return found;
        if (try findFmt(allocator, engine, lang, "{s}.html", .{lo})) |found| return found;
    }
    var cur = section;
    while (cur.len > 0) {
        if (try findFmt(allocator, engine, lang, "{s}/list.html", .{cur})) |found| return found;
        const slash = std.mem.lastIndexOfScalar(u8, cur, '/') orelse break;
        cur = cur[0..slash];
    }
    if (engine.hasTemplateForLang("_default/list.html", lang)) return "_default/list.html";
    return "list.html";
}

pub fn resolveTaxonomy(allocator: std.mem.Allocator, engine: *const template.Engine, plural: []const u8, lang: []const u8) ![]const u8 {
    if (try findFmt(allocator, engine, lang, "{s}/taxonomy.html", .{plural})) |found| return found;
    if (engine.hasTemplateForLang("_default/taxonomy.html", lang)) return "_default/taxonomy.html";
    if (engine.hasTemplateForLang("taxonomy.html", lang)) return "taxonomy.html";
    return "list.html";
}

pub fn resolveTerm(allocator: std.mem.Allocator, engine: *const template.Engine, plural: []const u8, singular: []const u8, lang: []const u8) ![]const u8 {
    if (try findFmt(allocator, engine, lang, "{s}/term.html", .{plural})) |found| return found;
    if (try findFmt(allocator, engine, lang, "{s}/term.html", .{singular})) |found| return found;
    if (engine.hasTemplateForLang("_default/term.html", lang)) return "_default/term.html";
    if (engine.hasTemplateForLang("term.html", lang)) return "term.html";
    return "list.html";
}

pub fn resolve404(engine: *const template.Engine, lang: []const u8) []const u8 {
    if (engine.hasTemplateForLang("_default/404.html", lang)) return "_default/404.html";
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

    try std.testing.expectEqualStrings("blog/single.html", try resolveSingle(a, &engine, "blog", null, null, "en"));
    try std.testing.expectEqualStrings("single.html", try resolveSingle(a, &engine, "notes", null, null, "en"));
    try std.testing.expectEqualStrings("docs/custom.html", try resolveSingle(a, &engine, "docs", null, "custom", "en"));
}
