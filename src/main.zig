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
    if (std.mem.eql(u8, command, "build")) {
        try commandBuild(allocator, io, args[2..]);
    } else if (std.mem.eql(u8, command, "serve") or std.mem.eql(u8, command, "dev")) {
        try commandServe(allocator, io, args[2..]);
    } else if (std.mem.eql(u8, command, "new")) {
        try commandNew(allocator, io, args[2..]);
    } else if (std.mem.eql(u8, command, "clean")) {
        try commandClean(allocator, io, args[2..]);
    } else {
        try commandBuild(allocator, io, args[1..]);
    }
}

fn commandNew(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8) !void {
    if (args.len == 0) {
        std.debug.print("Usage:\n  cairn new site <dir>\n  cairn new <section/slug.md>\n", .{});
        return error.InvalidArguments;
    }

    if (std.mem.eql(u8, args[0], "site")) {
        if (args.len < 2) {
            std.debug.print("Usage: cairn new site <dir>\n", .{});
            return error.InvalidArguments;
        }
        const target = args[1];
        try cairn.scaffold.newSite(allocator, io, target);
        std.debug.print(
            \\Created new Cairn site in {s}/
            \\
            \\Next steps:
            \\  cd {s}
            \\  cairn serve       # Start live-reload dev server
            \\  cairn build       # Build static site into public/
            \\
        , .{ target, target });
        return;
    }

    const created = cairn.scaffold.newContent(allocator, io, ".", args[0]) catch |err| switch (err) {
        error.PathAlreadyExists => {
            std.debug.print("Error: content file already exists for '{s}'.\n", .{args[0]});
            return error.InvalidArguments;
        },
        else => |e| return e,
    };
    std.debug.print("Created {s}\n", .{created});
}

fn commandBuild(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8) !void {
    const start_ts = std.Io.Clock.awake.now(io);
    var site_root: []const u8 = ".";
    var out_override: ?[]const u8 = null;
    var base_url_override: ?[]const u8 = null;
    var build_drafts = false;
    var build_future = false;
    var minify = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "-o") or std.mem.eql(u8, args[i], "--out")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            out_override = args[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, args[i], "-D") or std.mem.eql(u8, args[i], "--build-drafts")) {
            build_drafts = true;
        } else if (std.mem.eql(u8, args[i], "-F") or std.mem.eql(u8, args[i], "--build-future")) {
            build_future = true;
        } else if (std.mem.eql(u8, args[i], "--base-url")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            base_url_override = args[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--minify")) {
            minify = true;
        } else if (std.mem.startsWith(u8, args[i], "-")) {
            std.debug.print("Unknown option: {s}\n", .{args[i]});
            return error.InvalidArguments;
        } else {
            site_root = args[i];
        }
    }

    var diagnostics = cairn.Diagnostics.init(allocator);
    var cfg = cairn.Config.load(allocator, io, site_root, &diagnostics) catch |err| {
        diagnostics.print();
        return err;
    };
    if (base_url_override) |bu| cfg.base_url = std.mem.trimEnd(u8, bu, "/");

    const out_dir = try resolveOutputPath(allocator, site_root, out_override orelse cfg.output_dir);
    const summary = cairn.buildSite(allocator, io, .{
        .site_root = site_root,
        .out_dir = out_dir,
        .config = cfg,
        .build_drafts = build_drafts,
        .build_future = build_future,
        .minify = minify,
    }, &diagnostics) catch |err| {
        diagnostics.print();
        if (err == error.BuildFailed) std.process.exit(1);
        return err;
    };
    diagnostics.print();

    const end_ts = std.Io.Clock.awake.now(io);
    const elapsed_ns: i96 = end_ts.nanoseconds - start_ts.nanoseconds;
    const elapsed_ms: u64 = @intCast(@max(0, @divFloor(elapsed_ns, 1_000_000)));

    std.debug.print("\n  {s}\n", .{cfg.title});
    std.debug.print("  Pages      | {d}\n", .{summary.pages_written});
    std.debug.print("  Static     | {d}\n", .{summary.static_copied + summary.bundle_assets_copied});
    if (summary.aliases_written > 0) std.debug.print("  Aliases    | {d}\n", .{summary.aliases_written});
    if (summary.incremental_skipped > 0) std.debug.print("  Cached     | {d}\n", .{summary.incremental_skipped});
    if (summary.warnings > 0) std.debug.print("  Warnings   | {d}\n", .{summary.warnings});
    if (elapsed_ms < 1000) {
        std.debug.print("  Total time | {d}ms\n", .{elapsed_ms});
    } else {
        std.debug.print("  Total time | {d}.{d:0>2}s\n", .{ elapsed_ms / 1000, (elapsed_ms % 1000) / 10 });
    }
    std.debug.print("  Output     | {s}/\n\n", .{out_dir});
}

fn commandServe(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8) !void {
    var site_root: []const u8 = ".";
    var out_override: ?[]const u8 = null;
    var port: u16 = 1313;
    var build_drafts = false;
    var build_future = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "-p") or std.mem.eql(u8, args[i], "--port")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            port = try std.fmt.parseInt(u16, args[i + 1], 10);
            i += 1;
        } else if (std.mem.eql(u8, args[i], "-o") or std.mem.eql(u8, args[i], "--out")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            out_override = args[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, args[i], "-D") or std.mem.eql(u8, args[i], "--build-drafts")) {
            build_drafts = true;
        } else if (std.mem.eql(u8, args[i], "-F") or std.mem.eql(u8, args[i], "--build-future")) {
            build_future = true;
        } else if (std.mem.startsWith(u8, args[i], "-")) {
            std.debug.print("Unknown option: {s}\n", .{args[i]});
            return error.InvalidArguments;
        } else {
            site_root = args[i];
        }
    }

    var diagnostics = cairn.Diagnostics.init(allocator);
    const cfg = cairn.Config.load(allocator, io, site_root, &diagnostics) catch |err| {
        diagnostics.print();
        return err;
    };
    const out_dir = try resolveOutputPath(allocator, site_root, out_override orelse ".cairn-dev");
    try cairn.runDevServer(allocator, io, .{
        .site_root = site_root,
        .out_dir = out_dir,
        .port = port,
        .build_drafts = build_drafts,
        .build_future = build_future,
    }, cfg, &diagnostics);
}

fn commandClean(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8) !void {
    const raw = if (args.len > 0) args[0] else "public";
    const cwd = std.Io.Dir.cwd();

    // If user passed a site directory containing public/, clean <dir>/public; otherwise clean <target>
    const target = blk: {
        var d = cwd.openDir(io, raw, .{ .iterate = true }) catch break :blk raw;
        defer d.close(io);
        if (d.access(io, cairn.fsutil.output_marker, .{ .read = true })) |_| {
            break :blk raw;
        } else |_| {
            const sub = try std.fs.path.join(allocator, &.{ raw, "public" });
            break :blk sub;
        }
    };

    var dir = cwd.openDir(io, target, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => {
            std.debug.print("Directory '{s}' does not exist.\n", .{target});
            return;
        },
        else => |e| return e,
    };
    defer dir.close(io);

    dir.access(io, cairn.fsutil.output_marker, .{ .read = true }) catch {
        std.debug.print("Refusing to clean '{s}': not a Cairn output directory.\n", .{target});
        return;
    };

    try cwd.deleteTree(io, target);
    std.debug.print("Cleaned {s}/\n", .{target});
}

fn resolveOutputPath(allocator: std.mem.Allocator, site_root: []const u8, out_dir: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(out_dir)) return out_dir;
    if (std.mem.eql(u8, site_root, ".") or site_root.len == 0) return out_dir;
    return std.fs.path.join(allocator, &.{ site_root, out_dir });
}

fn printHelp() void {
    std.debug.print(
        \\Cairn - fast, single-binary static site generator written in Zig
        \\
        \\Usage:
        \\  cairn [build] [dir]               Build site into public/ (default)
        \\  cairn serve|dev [dir]             Start live-reload dev server
        \\  cairn new site <dir>              Scaffold a starter Cairn site
        \\  cairn new <section/slug.md>       Create a new content page
        \\  cairn clean [dir]                 Safely remove generated output
        \\
        \\Build & Serve Options:
        \\  -o, --out <dir>                   Output directory (default: public)
        \\  -D, --build-drafts                Include content marked draft = true
        \\  -F, --build-future                Include content with future publish dates
        \\  --base-url <url>                  Override site base_url
        \\  --minify                          Minify generated HTML output
        \\  -p, --port <port>                 Dev server port (default: 1313)
        \\  -h, --help                        Show this help
        \\  -v, --version                     Show version
        \\
    , .{});
}
