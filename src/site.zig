const std = @import("std");
const Config = @import("config.zig").Config;
const Diagnostics = @import("diagnostics.zig").Diagnostics;
const renderer = @import("renderer.zig");
const resolver = @import("resolver.zig");
const scanner = @import("scanner.zig");
const model = @import("model.zig");
const incremental = @import("incremental.zig");
const paths = @import("paths.zig");

pub const BuildOptions = struct {
    vault_path: []const u8,
    out_dir: []const u8,
    config: Config,
};

pub const BuildSummary = struct {
    notes_scanned: usize,
    notes_published: usize,
    pages_written: usize,
    assets_copied: usize,
    warnings: usize,
    incremental_skipped: usize,
};

pub fn buildSite(allocator: std.mem.Allocator, io: std.Io, options: BuildOptions, diagnostics: *Diagnostics) !BuildSummary {
    var config = options.config;
    try addOutputDirExclusion(allocator, &config, options.vault_path, options.out_dir);

    // Load previous manifest for incremental builds
    var manifest = incremental.Manifest.load(allocator, io, options.out_dir);

    const scan_result = try scanner.scan(allocator, io, options.vault_path, config, diagnostics);
    sortNotes(scan_result.notes.items, config.sort_by);
    try resolver.resolve(allocator, scan_result.notes.items, scan_result.assets.items, diagnostics);

    const render_summary = try renderer.render(allocator, io, options.vault_path, options.out_dir, config, scan_result.notes.items, scan_result.assets.items, diagnostics, &manifest);

    // Save updated manifest
    const fsutil = @import("fsutil.zig");
    var out_dir = try fsutil.openDirPath(io, options.out_dir, .{});
    defer out_dir.close(io);
    try manifest.save(allocator, io, out_dir);

    var published: usize = 0;
    for (scan_result.notes.items) |note| if (note.published) {
        published += 1;
    };

    return .{
        .notes_scanned = scan_result.notes.items.len,
        .notes_published = published,
        .pages_written = render_summary.pages,
        .assets_copied = render_summary.assets,
        .warnings = diagnostics.warningCount(),
        .incremental_skipped = render_summary.skipped,
    };
}

fn addOutputDirExclusion(allocator: std.mem.Allocator, config: *Config, vault_path: []const u8, out_dir: []const u8) !void {
    const vault_abs = try std.fs.path.resolve(allocator, &.{vault_path});
    defer allocator.free(vault_abs);
    const out_abs = try std.fs.path.resolve(allocator, &.{out_dir});
    defer allocator.free(out_abs);
    if (!isWithinPath(out_abs, vault_abs)) return;
    const rel = std.mem.trimStart(u8, out_abs[vault_abs.len..], "/\\");
    const normalized = try paths.normalizeRelative(allocator, rel);
    if (normalized.len == 0 or std.mem.eql(u8, normalized, ".")) return;
    for (config.excluded_folders.items) |folder| {
        if (std.mem.eql(u8, paths.trimSlashes(folder), normalized)) return;
    }
    try config.excluded_folders.append(allocator, normalized);
}

fn isWithinPath(path: []const u8, parent: []const u8) bool {
    if (std.mem.eql(u8, path, parent)) return true;
    if (!std.mem.startsWith(u8, path, parent)) return false;
    if (path.len <= parent.len) return false;
    return path[parent.len] == std.fs.path.sep;
}

fn sortNotes(notes: []model.Note, sort_by: Config.SortBy) void {
    switch (sort_by) {
        .title => std.mem.sort(model.Note, notes, {}, struct {
            fn lessThan(_: void, a: model.Note, b: model.Note) bool {
                // Weight takes priority (lower weight = earlier)
                if (a.weight != null or b.weight != null) {
                    const wa = a.weight orelse std.math.maxInt(i32);
                    const wb = b.weight orelse std.math.maxInt(i32);
                    if (wa != wb) return wa < wb;
                }
                return std.ascii.orderIgnoreCase(a.title, b.title) == .lt;
            }
        }.lessThan),
        .date => std.mem.sort(model.Note, notes, {}, struct {
            fn lessThan(_: void, a: model.Note, b: model.Note) bool {
                if (a.weight != null or b.weight != null) {
                    const wa = a.weight orelse std.math.maxInt(i32);
                    const wb = b.weight orelse std.math.maxInt(i32);
                    if (wa != wb) return wa < wb;
                }
                const da = a.date orelse return false;
                const db = b.date orelse return true;
                return da.compare(db) == .gt; // newest first
            }
        }.lessThan),
        .path => std.mem.sort(model.Note, notes, {}, struct {
            fn lessThan(_: void, a: model.Note, b: model.Note) bool {
                if (a.weight != null or b.weight != null) {
                    const wa = a.weight orelse std.math.maxInt(i32);
                    const wb = b.weight orelse std.math.maxInt(i32);
                    if (wa != wb) return wa < wb;
                }
                return std.ascii.orderIgnoreCase(a.path, b.path) == .lt;
            }
        }.lessThan),
    }
}

test "incremental build keeps skipped note output" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "Home.md", .data = "# Home\n\nHello from Cairn.\n" });

    const vault_path = try tmpVaultPath(allocator, &tmp);
    const out_path = try std.fs.path.join(allocator, &.{ vault_path, "public" });
    var cfg = try Config.defaults(allocator);
    cfg.enable_search = false;
    cfg.enable_graph = false;

    var first_diagnostics = Diagnostics.init(allocator);
    _ = try buildSite(allocator, io, .{ .vault_path = vault_path, .out_dir = out_path, .config = cfg }, &first_diagnostics);

    var second_diagnostics = Diagnostics.init(allocator);
    const second = try buildSite(allocator, io, .{ .vault_path = vault_path, .out_dir = out_path, .config = cfg }, &second_diagnostics);
    try std.testing.expect(second.incremental_skipped >= 1);

    const fsutil = @import("fsutil.zig");
    var out_dir = try fsutil.openDirPath(io, out_path, .{});
    defer out_dir.close(io);
    try out_dir.access(io, "home/index.html", .{ .read = true });
}

test "custom page template is rendered" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "Home.md", .data = "# Home\n\nCustom shell.\n" });
    try tmp.dir.createDirPath(io, "theme");
    try tmp.dir.writeFile(io, .{ .sub_path = "theme/style.css", .data = "body { font-family: system-ui; }\n" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "theme/page.html",
        .data =
        \\<!doctype html><html lang="{{language}}"><head><title>{{title}}</title><meta name="cairn-template" content="custom"></head><body>{{content}}</body></html>
        ,
    });

    const vault_path = try tmpVaultPath(allocator, &tmp);
    const out_path = try std.fs.path.join(allocator, &.{ vault_path, "public" });
    var cfg = try Config.defaults(allocator);
    cfg.theme_path = "theme";
    cfg.enable_search = false;
    cfg.enable_graph = false;

    var diagnostics = Diagnostics.init(allocator);
    _ = try buildSite(allocator, io, .{ .vault_path = vault_path, .out_dir = out_path, .config = cfg }, &diagnostics);

    const fsutil = @import("fsutil.zig");
    var out_dir = try fsutil.openDirPath(io, out_path, .{});
    defer out_dir.close(io);
    const html = try fsutil.readFileAlloc(out_dir, io, "index.html", allocator, 1024 * 1024);
    try std.testing.expect(std.mem.indexOf(u8, html, "cairn-template") != null);
}

test "output directory inside vault is not rescanned" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "Home.md", .data = "# Home\n\nOutput folders should stay invisible to the scanner.\n" });

    const vault_path = try tmpVaultPath(allocator, &tmp);
    const out_path = try std.fs.path.join(allocator, &.{ vault_path, "site" });
    var cfg = try Config.defaults(allocator);
    cfg.enable_search = false;
    cfg.enable_graph = false;

    var first_diagnostics = Diagnostics.init(allocator);
    _ = try buildSite(allocator, io, .{ .vault_path = vault_path, .out_dir = out_path, .config = cfg }, &first_diagnostics);

    var second_diagnostics = Diagnostics.init(allocator);
    const second = try buildSite(allocator, io, .{ .vault_path = vault_path, .out_dir = out_path, .config = cfg }, &second_diagnostics);
    try std.testing.expectEqual(@as(usize, 1), second.notes_scanned);
    try std.testing.expectEqual(@as(usize, 0), second.assets_copied);
}

fn tmpVaultPath(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]const u8 {
    return std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
}
