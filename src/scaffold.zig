const std = @import("std");
const fsutil = @import("fsutil.zig");
const config_mod = @import("config.zig");
const defaults = @import("defaults.zig");
const content = @import("content.zig");
const value_mod = @import("value.zig");

pub fn newSite(allocator: std.mem.Allocator, io: std.Io, target_dir: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, target_dir);
    var dir = try fsutil.openDirPath(io, target_dir, .{ .iterate = true });
    defer dir.close(io);

    const base_name = std.fs.path.basename(std.mem.trimEnd(u8, target_dir, "/\\"));
    const site_title = if (base_name.len > 0 and !std.mem.eql(u8, base_name, "."))
        try content.humanizeName(allocator, base_name)
    else
        try allocator.dupe(u8, "My Cairn Site");

    try dir.createDirPath(io, "content/blog");
    try dir.createDirPath(io, "layouts/partials");
    try dir.createDirPath(io, "layouts/shortcodes");
    try dir.createDirPath(io, "static/css");
    try dir.createDirPath(io, "data");
    try dir.createDirPath(io, "themes");

    const sample_cfg = try config_mod.Config.sampleFile(site_title, allocator);
    try fsutil.writeFileCreatingParents(dir, io, "cairn.toml", sample_cfg);

    const today = value_mod.Date.nowUtc(io);
    const date_str = try today.formatDate(allocator);

    const home_md = try std.fmt.allocPrint(allocator,
        \\+++
        \\title = "{s}"
        \\description = "Welcome to your new Cairn site."
        \\+++
        \\
        \\Welcome to **{s}** — built with Cairn, a fast single-binary static site generator written in Zig.
        \\
    , .{ site_title, site_title });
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
    try fsutil.writeFileCreatingParents(dir, io, "content/blog/hello-cairn.md", first_post);

    // Write clean starter layouts so users can immediately customize them
    try fsutil.writeFileCreatingParents(dir, io, "layouts/baseof.html", defaults.baseof_html);
    try fsutil.writeFileCreatingParents(dir, io, "layouts/index.html", defaults.index_html);
    try fsutil.writeFileCreatingParents(dir, io, "layouts/list.html", defaults.list_html);
    try fsutil.writeFileCreatingParents(dir, io, "layouts/single.html", defaults.single_html);
    try fsutil.writeFileCreatingParents(dir, io, "layouts/partials/header.html", defaults.header_html);
    try fsutil.writeFileCreatingParents(dir, io, "layouts/partials/footer.html", defaults.footer_html);
    try fsutil.writeFileCreatingParents(dir, io, "static/css/style.css", defaults.default_style_css);
}

pub fn newContent(allocator: std.mem.Allocator, io: std.Io, site_root: []const u8, raw_path: []const u8) ![]u8 {
    var clean = std.mem.trimStart(u8, raw_path, "/\\");
    if (std.mem.startsWith(u8, clean, "content/")) {
        clean = clean["content/".len..];
    }
    const rel_in_content = if (std.mem.endsWith(u8, clean, ".md"))
        try allocator.dupe(u8, clean)
    else
        try std.fmt.allocPrint(allocator, "{s}.md", .{clean});

    const full_rel = try std.fs.path.join(allocator, &.{ "content", rel_in_content });
    var root_dir = try fsutil.openDirPath(io, site_root, .{ .iterate = true });
    defer root_dir.close(io);

    if (fsutil.pathExists(root_dir, io, full_rel)) {
        return error.PathAlreadyExists;
    }

    const stem = std.fs.path.stem(rel_in_content);
    const title_src = if (std.ascii.eqlIgnoreCase(stem, "index") or std.ascii.eqlIgnoreCase(stem, "_index"))
        std.fs.path.basename(std.fs.path.dirname(rel_in_content) orelse "untitled")
    else
        stem;
    const title = try content.humanizeName(allocator, title_src);
    const today = value_mod.Date.nowUtc(io);
    const date_str = try today.formatDate(allocator);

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
    , .{ title, date_str });

    try fsutil.writeFileCreatingParents(root_dir, io, full_rel, body);
    return full_rel;
}

test "scaffold new site and new content" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const base_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/my-blog", .{&tmp.sub_path});
    try newSite(a, io, base_path);

    const created = try newContent(a, io, base_path, "blog/second-article.md");
    try std.testing.expectEqualStrings("content/blog/second-article.md", created);

    var site_dir = try fsutil.openDirPath(io, base_path, .{});
    defer site_dir.close(io);
    try site_dir.access(io, "cairn.toml", .{ .read = true });
    try site_dir.access(io, "content/blog/second-article.md", .{ .read = true });
    try site_dir.access(io, "layouts/baseof.html", .{ .read = true });
}
