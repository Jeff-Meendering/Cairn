const std = @import("std");
const fsutil = @import("fsutil.zig");
const paths = @import("paths.zig");
const config_mod = @import("config.zig");
const defaults = @import("defaults.zig");
const content = @import("content.zig");
const value_mod = @import("value.zig");

pub const default_gitignore =
    \\# Cairn build output
    \\/public/
    \\/.cairn-dev/
    \\
;

pub fn newSite(allocator: std.mem.Allocator, io: std.Io, target_dir: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, target_dir);
    var dir = try fsutil.openDirPath(io, target_dir, .{ .iterate = true });
    defer dir.close(io);

    if (fsutil.pathExists(dir, io, "cairn.toml") or fsutil.pathExists(dir, io, "content")) {
        return error.PathAlreadyExists;
    }

    const base_name = std.fs.path.basename(std.mem.trimEnd(u8, target_dir, "/\\"));
    const site_title = if (base_name.len > 0 and !std.mem.eql(u8, base_name, ".") and !std.mem.eql(u8, base_name, ".."))
        try content.humanizeName(allocator, base_name)
    else
        try allocator.dupe(u8, "My Cairn Site");
    defer allocator.free(site_title);

    try dir.createDirPath(io, "content/blog");
    try dir.createDirPath(io, "static");

    const sample_cfg = try config_mod.Config.sampleFile(site_title, allocator);
    defer allocator.free(sample_cfg);
    try fsutil.writeFileCreatingParents(dir, io, "cairn.toml", sample_cfg);
    if (!fsutil.pathExists(dir, io, ".gitignore")) {
        try fsutil.writeFileCreatingParents(dir, io, ".gitignore", default_gitignore);
    }

    const today = value_mod.Date.nowUtc(io);
    const date_str = try today.formatDate(allocator);
    defer allocator.free(date_str);

    const home_md = try std.fmt.allocPrint(allocator,
        \\+++
        \\title = "Home"
        \\description = "Welcome to your new Cairn site."
        \\+++
        \\
        \\Welcome to **{s}** — built with Cairn, a fast single-binary static site generator written in Zig.
        \\
    , .{site_title});
    defer allocator.free(home_md);
    try fsutil.writeFileCreatingParents(dir, io, "content/_index.md", home_md);

    try fsutil.writeFileCreatingParents(dir, io, "content/blog/_index.md",
        \\+++
        \\title = "Blog"
        \\description = "Articles, notes, and updates."
        \\+++
        \\
    );

    const first_post = try std.fmt.allocPrint(allocator,
        \\+++
        \\title = "Hello, Cairn"
        \\date = {s}
        \\draft = false
        \\description = "Your first post built with Cairn."
        \\tags = ["cairn", "getting-started"]
        \\+++
        \\
        \\Welcome to your first post! Edit `content/blog/hello-cairn.md` or create a new post with:
        \\
        \\<!--more-->
        \\
        \\```sh
        \\cairn new blog/my-second-post.md
        \\```
        \\
        \\## Next Steps
        \\
        \\- Customize your site config in `cairn.toml`
        \\- Edit templates in `layouts/`
        \\- Run `cairn serve` for live preview
        \\
    , .{date_str});
    defer allocator.free(first_post);
    try fsutil.writeFileCreatingParents(dir, io, "content/blog/hello-cairn.md", first_post);
}

pub const EjectResult = struct { written: usize = 0, kept: usize = 0 };

/// Copy the built-in theme into `layouts/` and `static/`, keeping existing files.
pub fn ejectTheme(io: std.Io, site_root: []const u8) !EjectResult {
    var dir = try fsutil.openDirPath(io, site_root, .{ .iterate = true });
    defer dir.close(io);

    var result = EjectResult{};
    var path_buf: [256]u8 = undefined;
    for (defaults.default_templates) |tmpl| {
        const path = try std.fmt.bufPrint(&path_buf, "layouts/{s}", .{tmpl.name});
        try writeIfMissing(dir, io, path, tmpl.source, &result);
    }
    try writeIfMissing(dir, io, "static/css/style.css", defaults.default_style_css, &result);
    try writeIfMissing(dir, io, "static/js/search.js", defaults.default_search_js, &result);
    return result;
}

fn writeIfMissing(dir: std.Io.Dir, io: std.Io, path: []const u8, data: []const u8, result: *EjectResult) !void {
    if (fsutil.pathExists(dir, io, path)) {
        result.kept += 1;
        return;
    }
    try fsutil.writeFileCreatingParents(dir, io, path, data);
    result.written += 1;
}

pub fn newContent(allocator: std.mem.Allocator, io: std.Io, site_root: []const u8, raw_path: []const u8) ![]u8 {
    const slashy = try paths.toUrlPath(allocator, raw_path);
    defer allocator.free(slashy);
    var clean = std.mem.trimStart(u8, slashy, "/");
    if (std.mem.startsWith(u8, clean, "content/")) clean = clean["content/".len..];

    const normalized = (try content.cleanUrlPath(allocator, clean)) orelse return error.InvalidContentPath;
    defer allocator.free(normalized);
    if (normalized.len == 0 or paths.hasAnyHiddenSegment(normalized)) return error.InvalidContentPath;

    const full_rel = if (std.ascii.endsWithIgnoreCase(normalized, ".md"))
        try std.fmt.allocPrint(allocator, "content/{s}", .{normalized})
    else
        try std.fmt.allocPrint(allocator, "content/{s}.md", .{normalized});
    errdefer allocator.free(full_rel);

    var root_dir = try fsutil.openDirPath(io, site_root, .{ .iterate = true });
    defer root_dir.close(io);
    if (fsutil.pathExists(root_dir, io, full_rel)) return error.PathAlreadyExists;

    const rel_in_content = full_rel["content/".len..];
    const stem = std.fs.path.stem(rel_in_content);
    const title_src = if (std.ascii.eqlIgnoreCase(stem, "index") or std.ascii.eqlIgnoreCase(stem, "_index"))
        std.fs.path.basename(std.fs.path.dirname(rel_in_content) orelse "untitled")
    else
        stem;
    const title = try content.humanizeName(allocator, title_src);
    defer allocator.free(title);

    var escaped_title: std.ArrayList(u8) = .empty;
    defer escaped_title.deinit(allocator);
    for (title) |ch| {
        if (ch == '"' or ch == '\\') try escaped_title.append(allocator, '\\');
        try escaped_title.append(allocator, ch);
    }

    const today = value_mod.Date.nowUtc(io);
    const date_str = try today.formatDate(allocator);
    defer allocator.free(date_str);

    const body = try std.fmt.allocPrint(allocator,
        \\+++
        \\title = "{s}"
        \\date = {s}
        \\draft = true
        \\description = ""
        \\tags = []
        \\+++
        \\
        \\Write your content here.
        \\
    , .{ escaped_title.items, date_str });
    defer allocator.free(body);

    try fsutil.writeFileCreatingParents(root_dir, io, full_rel, body);
    return full_rel;
}

test "scaffold new site and new content" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const base_path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/my-blog", .{&tmp.sub_path});
    defer gpa.free(base_path);
    try newSite(gpa, io, base_path);

    const created = try newContent(gpa, io, base_path, "blog/second-article.md");
    defer gpa.free(created);
    try std.testing.expectEqualStrings("content/blog/second-article.md", created);

    var site_dir = try fsutil.openDirPath(io, base_path, .{});
    defer site_dir.close(io);
    try site_dir.access(io, "cairn.toml", .{});
    try site_dir.access(io, ".gitignore", .{});
    try site_dir.access(io, "content/blog/second-article.md", .{});
    try std.testing.expect(!fsutil.pathExists(site_dir, io, "layouts"));

    const first = try ejectTheme(io, base_path);
    try std.testing.expect(first.written >= 10 and first.kept == 0);
    try site_dir.access(io, "layouts/baseof.html", .{});
    try site_dir.access(io, "layouts/shortcodes/figure.html", .{});
    try site_dir.access(io, "static/css/style.css", .{});
    const second = try ejectTheme(io, base_path);
    try std.testing.expectEqual(@as(usize, 0), second.written);
    try std.testing.expectEqual(first.written, second.kept);

    try std.testing.expectError(error.PathAlreadyExists, newSite(gpa, io, base_path));
    try std.testing.expectError(error.PathAlreadyExists, newContent(gpa, io, base_path, "blog/second-article"));
    try std.testing.expectError(error.InvalidContentPath, newContent(gpa, io, base_path, "../../escape.md"));
    try std.testing.expectError(error.InvalidContentPath, newContent(gpa, io, base_path, ".hidden/post.md"));
}
