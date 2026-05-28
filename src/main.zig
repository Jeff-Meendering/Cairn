const std = @import("std");
const cairn = @import("cairn");

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(allocator);

    if (args.len < 2) {
        try commandBuild(allocator, io, &.{});
        return;
    }

    if (std.mem.eql(u8, args[1], "--help") or std.mem.eql(u8, args[1], "-h")) {
        printHelp();
        return;
    }

    if (std.mem.eql(u8, args[1], "--version") or std.mem.eql(u8, args[1], "-v")) {
        std.debug.print("cairn {s}\n", .{cairn.version});
        return;
    }

    const command = args[1];
    if (std.mem.eql(u8, command, "init")) {
        try commandInit(io);
    } else if (std.mem.eql(u8, command, "build")) {
        try commandBuild(allocator, io, args[2..]);
    } else if (std.mem.eql(u8, command, "dev")) {
        try commandDev(allocator, io, args[2..]);
    } else if (std.mem.eql(u8, command, "clean")) {
        try commandClean(io, args[2..]);
    } else if (std.mem.eql(u8, command, "theme")) {
        try commandTheme(allocator, io, args[2..]);
    } else {
        try commandBuild(allocator, io, args[1..]);
    }
}

fn commandInit(io: std.Io) !void {
    const cwd = std.Io.Dir.cwd();
    if (cwd.access(io, "cairn.toml", .{ .read = true })) |_| {
        std.debug.print("cairn.toml already exists\n", .{});
        return;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => |e| return e,
    }
    try cwd.writeFile(io, .{ .sub_path = "cairn.toml", .data = cairn.Config.sampleFile() });
    std.debug.print("Created cairn.toml\n\nNext steps:\n  cairn dev        Preview your vault\n  cairn            Build to public/\n", .{});
}

fn commandBuild(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8) !void {
    const start_ts = std.Io.Clock.awake.now(io);
    var vault: []const u8 = ".";
    var out_dir_override: ?[]const u8 = null;
    var cli_includes: std.ArrayList([]const u8) = .empty;
    var cli_excludes: std.ArrayList([]const u8) = .empty;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--out") or std.mem.eql(u8, args[i], "-o")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            out_dir_override = args[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--include") or std.mem.eql(u8, args[i], "-i")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            try cli_includes.append(allocator, args[i + 1]);
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--exclude") or std.mem.eql(u8, args[i], "-e")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            try cli_excludes.append(allocator, args[i + 1]);
            i += 1;
        } else if (std.mem.startsWith(u8, args[i], "-")) {
            std.debug.print("Unknown option: {s}\n", .{args[i]});
            return error.InvalidArguments;
        } else {
            vault = args[i];
        }
    }

    var cfg = try cairn.Config.load(allocator, io, vault);
    const out_dir = try resolveOutputPath(allocator, vault, out_dir_override orelse cfg.output_dir);
    if (cli_includes.items.len > 0) cfg.included_folders = cli_includes;
    for (cli_excludes.items) |folder| try cfg.excluded_folders.append(allocator, folder);

    var diagnostics = cairn.Diagnostics.init(allocator);
    const summary = cairn.buildSite(allocator, io, .{
        .vault_path = vault,
        .out_dir = out_dir,
        .config = cfg,
    }, &diagnostics) catch |err| {
        if (err == error.FileNotFound) {
            std.debug.print("Error: '{s}' is not a valid directory.\n", .{vault});
            return error.InvalidArguments;
        }
        return err;
    };
    diagnostics.print();

    std.debug.print("\n  {s}\n", .{cfg.site_title});
    std.debug.print("  {d} pages from {d}/{d} notes\n", .{ summary.pages_written, summary.notes_published, summary.notes_scanned });
    std.debug.print("  {d} assets copied\n", .{summary.assets_copied});
    if (summary.incremental_skipped > 0) std.debug.print("  {d} unchanged (incremental)\n", .{summary.incremental_skipped});
    if (summary.warnings > 0) std.debug.print("  {d} warnings\n", .{summary.warnings});
    const end_ts = std.Io.Clock.awake.now(io);
    const elapsed_ns: i96 = end_ts.nanoseconds - start_ts.nanoseconds;
    const elapsed_ms: u64 = @intCast(@max(0, @divFloor(elapsed_ns, 1_000_000)));
    if (elapsed_ms < 1000) {
        std.debug.print("  Built in {d}ms\n", .{elapsed_ms});
    } else {
        std.debug.print("  Built in {d}.{d:0>2}s\n", .{ elapsed_ms / 1000, (elapsed_ms % 1000) / 10 });
    }
    std.debug.print("  Output: {s}/\n\n", .{out_dir});
}

fn commandDev(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8) !void {
    var vault: []const u8 = ".";
    var out_dir: []const u8 = ".cairn-dev";
    var port: u16 = 8080;
    var cli_includes: std.ArrayList([]const u8) = .empty;
    var cli_excludes: std.ArrayList([]const u8) = .empty;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--out") or std.mem.eql(u8, args[i], "-o")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            out_dir = args[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--port") or std.mem.eql(u8, args[i], "-p")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            port = try std.fmt.parseInt(u16, args[i + 1], 10);
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--include") or std.mem.eql(u8, args[i], "-i")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            try cli_includes.append(allocator, args[i + 1]);
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--exclude") or std.mem.eql(u8, args[i], "-e")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            try cli_excludes.append(allocator, args[i + 1]);
            i += 1;
        } else if (std.mem.startsWith(u8, args[i], "-")) {
            std.debug.print("Unknown option: {s}\n", .{args[i]});
            return error.InvalidArguments;
        } else {
            vault = args[i];
        }
    }

    var cfg = try cairn.Config.load(allocator, io, vault);
    out_dir = try resolveOutputPath(allocator, vault, out_dir);
    if (cli_includes.items.len > 0) cfg.included_folders = cli_includes;
    for (cli_excludes.items) |folder| try cfg.excluded_folders.append(allocator, folder);

    var diagnostics = cairn.Diagnostics.init(allocator);
    try cairn.runDevServer(allocator, io, vault, out_dir, cfg, port, &diagnostics);
}

fn commandClean(io: std.Io, args: []const []const u8) !void {
    const target = if (args.len > 0) args[0] else "public";
    const cwd = std.Io.Dir.cwd();

    var dir = cwd.openDir(io, target, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => {
            std.debug.print("Directory '{s}' does not exist.\n", .{target});
            return;
        },
        else => |e| return e,
    };
    defer dir.close(io);

    dir.access(io, ".cairn-output", .{ .read = true }) catch {
        std.debug.print("Refusing to clean '{s}': not a Cairn output directory.\n", .{target});
        return;
    };

    cwd.deleteTree(io, target) catch |err| {
        std.debug.print("Failed to clean '{s}': {s}\n", .{ target, @errorName(err) });
        return err;
    };
    std.debug.print("Cleaned {s}/\n", .{target});
}

fn commandTheme(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const dir_name = if (args.len >= 2) args[1] else "theme";

    // If a URL or path is provided, fetch/copy the theme
    if (args.len >= 1 and args[0].len > 0) {
        const source = args[0];

        if (std.mem.startsWith(u8, source, "https://") or std.mem.startsWith(u8, source, "http://")) {
            // Git clone the theme
            try fetchThemeFromUrl(allocator, io, cwd, source, dir_name);
            return;
        }

        // Local path — copy the directory
        try copyLocalTheme(allocator, io, cwd, source, dir_name);
        return;
    }

    // No args — export the default theme
    cwd.access(io, dir_name, .{ .read = true }) catch |err| switch (err) {
        error.FileNotFound => {
            try cwd.createDirPath(io, dir_name);
            try cwd.writeFile(io, .{ .sub_path = "theme/style.css", .data = @import("cairn").default_css });
            try cwd.writeFile(io, .{ .sub_path = "theme/page.html", .data = @import("cairn").default_page_template });
            try cwd.writeFile(io, .{ .sub_path = "theme/highlight.js", .data = @import("cairn").default_highlight_js });
            std.debug.print(
                \\Created theme/ directory:
                \\  theme/style.css      — All styles (colors, layout, typography)
                \\  theme/page.html      — HTML template with {{variable}} placeholders
                \\  theme/highlight.js   — Syntax highlighting for code blocks
                \\
                \\To activate: set theme_path = "theme" in cairn.toml
                \\
                \\Share your theme: zip the theme/ folder and others can drop it in.
                \\
            , .{});
            return;
        },
        else => |e| return e,
    };
    std.debug.print("theme/ already exists. Delete it first to re-export the default.\n", .{});
}

fn fetchThemeFromUrl(allocator: std.mem.Allocator, io: std.Io, cwd: std.Io.Dir, url: []const u8, dest: []const u8) !void {
    _ = cwd;
    // Check if destination already exists
    const cwd_dir = std.Io.Dir.cwd();
    if (cwd_dir.access(io, dest, .{ .read = true })) |_| {
        std.debug.print("Directory '{s}' already exists. Remove it first or specify a name:\n  cairn theme {s} my-theme\n", .{ dest, url });
        return;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => |e| return e,
    }

    std.debug.print("Fetching theme from {s}...\n", .{url});

    // Normalize GitHub URLs to add .git if needed
    const git_url = normalizeGitUrl(allocator, url) catch url;

    const result = std.process.run(allocator, io, .{
        .argv = &.{ "git", "clone", "--depth", "1", git_url, dest },
    }) catch {
        std.debug.print("Failed to run git. Make sure git is installed.\n", .{});
        return;
    };

    if (result.term == .exited and result.term.exited == 0) {
        // Remove .git directory from cloned theme
        const git_dir = std.fmt.allocPrint(allocator, "{s}/.git", .{dest}) catch dest;
        cwd_dir.deleteTree(io, git_dir) catch {};
        std.debug.print("Theme installed to {s}/\n\nTo activate: set theme_path = \"{s}\" in cairn.toml\n", .{ dest, dest });
    } else {
        std.debug.print("Failed to fetch theme.\n", .{});
        if (result.stderr.len > 0) {
            std.debug.print("  {s}\n", .{result.stderr});
        }
    }
}

fn normalizeGitUrl(allocator: std.mem.Allocator, url: []const u8) ![]const u8 {
    // If it's a GitHub URL without .git, add it
    if (std.mem.startsWith(u8, url, "https://github.com/") and !std.mem.endsWith(u8, url, ".git")) {
        const trimmed = std.mem.trimEnd(u8, url, "/");
        return std.fmt.allocPrint(allocator, "{s}.git", .{trimmed});
    }
    return allocator.dupe(u8, url);
}

fn copyLocalTheme(allocator: std.mem.Allocator, io: std.Io, cwd: std.Io.Dir, source: []const u8, dest: []const u8) !void {
    // Check source exists
    var src_dir = cwd.openDir(io, source, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => {
            // Try as absolute path
            if (std.fs.path.isAbsolute(source)) {
                var abs_dir = std.Io.Dir.openDirAbsolute(io, source, .{ .iterate = true }) catch {
                    std.debug.print("Theme source not found: {s}\n", .{source});
                    return;
                };
                defer abs_dir.close(io);
                try copyThemeDir(allocator, io, abs_dir, cwd, dest);
                return;
            }
            std.debug.print("Theme source not found: {s}\n", .{source});
            return;
        },
        else => |e| return e,
    };
    defer src_dir.close(io);
    try copyThemeDir(allocator, io, src_dir, cwd, dest);
}

fn copyThemeDir(allocator: std.mem.Allocator, io: std.Io, src_dir: std.Io.Dir, cwd: std.Io.Dir, dest: []const u8) !void {
    try cwd.createDirPath(io, dest);
    var walker = try src_dir.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory) continue;
        // Skip .git files
        if (std.mem.startsWith(u8, entry.path, ".git")) continue;
        const out_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dest, entry.path });
        if (std.fs.path.dirname(out_path)) |parent| {
            if (parent.len > 0) try cwd.createDirPath(io, parent);
        }
        _ = try src_dir.updateFile(io, entry.path, cwd, out_path, .{});
    }
    std.debug.print("Theme copied to {s}/\n\nTo activate: set theme_path = \"{s}\" in cairn.toml\n", .{ dest, dest });
}

fn resolveOutputPath(allocator: std.mem.Allocator, vault: []const u8, out_dir: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(out_dir)) return out_dir;
    if (std.mem.eql(u8, vault, ".") or vault.len == 0) return out_dir;
    return std.fs.path.join(allocator, &.{ vault, out_dir });
}

fn printHelp() void {
    std.debug.print(
        \\Cairn - turn your Obsidian vault into a website
        \\
        \\Usage:
        \\  cairn                              Build current vault → public/
        \\  cairn [path]                       Build a vault by path
        \\  cairn dev [path]                   Serve with live reload
        \\  cairn init                         Create optional cairn.toml
        \\  cairn theme                        Export default theme for customization
        \\  cairn theme <url> [name]           Install a theme from a git URL
        \\  cairn clean [dir]                  Remove generated output
        \\
        \\Options:
        \\  -o, --out <dir>                    Output directory (default: public)
        \\  -i, --include <folder>             Only publish this folder (repeatable)
        \\  -e, --exclude <folder>             Skip this folder (repeatable)
        \\  -p, --port <port>                  Dev server port (default: 8080)
        \\  -h, --help                         Show this help
        \\  -v, --version                      Show version
        \\
        \\Examples:
        \\  cairn                              Publish current vault
        \\  cairn ~/my-vault                   Publish a vault by path
        \\  cairn ~/my-vault -i blog           Only the blog/ folder
        \\  cairn . -e drafts -e private       Exclude folders
        \\  cairn dev                          Preview at localhost:8080
        \\  cairn theme                        Export default theme
        \\  cairn theme https://github.com/user/cairn-theme-minimal
        \\
    , .{});
}
