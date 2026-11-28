const std = @import("std");
const cairn = @import("cairn");

const usage =
    \\Cairn - fast, single-binary static site generator written in Zig
    \\
    \\Usage:
    \\  cairn [build] [dir]               Build the site into public/
    \\  cairn serve [dir]                 Start the live-reload dev server (alias: dev)
    \\  cairn new site <dir>              Scaffold a starter site
    \\  cairn new <section/slug.md>       Create a new content page
    \\  cairn new layouts                 Copy the built-in theme into layouts/ to customise it
    \\  cairn import hugo <dir> [dest]    Convert a Hugo site (content, config, data)
    \\  cairn clean [dir]                 Remove generated output
    \\  cairn version                     Print the version
    \\
    \\Build options:
    \\  -o, --out <dir>                   Output directory (default: public)
    \\  -D, --build-drafts                Include content marked draft = true
    \\  -F, --build-future                Include content with a future publish date
    \\      --base-url <url>              Override base_url from cairn.toml
    \\      --minify                      Minify generated HTML
    \\      --force                       Rewrite every file, ignoring the build cache
    \\  -j, --jobs <n>                    Worker threads (default: one per CPU)
    \\  -q, --quiet                       Only print warnings and errors
    \\      --timings                     Show how long each build stage took
    \\
    \\Serve options:
    \\  -p, --port <port>                 Port to listen on (default: 1313)
    \\      --host <address>              Address to bind (default: 127.0.0.1; use 0.0.0.0 for LAN access)
    \\  -o, --out <dir>                   Scratch output directory (default: .cairn-dev)
    \\  -D, --build-drafts, -F, --build-future
    \\
    \\  -h, --help                        Show this help
    \\  -v, --version                     Show version
    \\
;

const Fatal = error{ InvalidArguments, BuildFailed, ShowHelp, ShowVersion };

pub fn main(init: std.process.Init) void {
    run(init) catch |err| switch (err) {
        error.InvalidArguments => std.process.exit(2),
        error.BuildFailed => std.process.exit(1),
        error.ShowHelp => printStdout(init.io, usage, .{}) catch {},
        error.ShowVersion => printStdout(init.io, "cairn {s}\n", .{cairn.version}) catch {},
        else => {
            std.debug.print("error: {s}\n", .{describeError(err)});
            std.process.exit(1);
        },
    };
}

fn describeError(err: anyerror) []const u8 {
    return switch (err) {
        error.FileNotFound => "file or directory not found",
        error.AccessDenied, error.PermissionDenied => "permission denied",
        error.AddressInUse => "that port is already in use (pick another with --port)",
        error.OutOfMemory => "out of memory",
        error.FileTooBig => "a file is too large to load",
        else => @errorName(err),
    };
}

fn run(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(allocator);
    const rest: []const []const u8 = if (args.len > 1) @ptrCast(args[1..]) else &.{};

    if (rest.len == 0) return commandBuild(allocator, io, rest);
    const command = rest[0];
    if (eql(command, "help") or eql(command, "--help") or eql(command, "-h")) return error.ShowHelp;
    if (eql(command, "version") or eql(command, "--version") or eql(command, "-v")) return error.ShowVersion;
    if (eql(command, "build")) return commandBuild(allocator, io, rest[1..]);
    if (eql(command, "serve") or eql(command, "dev")) return commandServe(allocator, io, rest[1..]);
    if (eql(command, "new")) return commandNew(allocator, io, rest[1..]);
    if (eql(command, "clean")) return commandClean(allocator, io, rest[1..]);
    if (eql(command, "import")) return commandImport(allocator, io, rest[1..]);
    return commandBuild(allocator, io, rest);
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn printStdout(io: std.Io, comptime fmt: []const u8, args: anytype) !void {
    var buffer: [4096]u8 = undefined;
    var writer = std.Io.File.stdout().writer(io, &buffer);
    try writer.interface.print(fmt, args);
    try writer.interface.flush();
}

fn fail(comptime fmt: []const u8, args: anytype) Fatal {
    if (!@import("builtin").is_test) std.debug.print("error: " ++ fmt ++ "\n", args);
    return error.InvalidArguments;
}

fn trimDir(path: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, path, "/\\");
    return if (trimmed.len > 0) trimmed else path;
}

fn takeFlagValue(args: []const []const u8, idx: *usize, inline_value: ?[]const u8, name: []const u8) Fatal![]const u8 {
    if (inline_value) |v| return v;
    if (idx.* + 1 >= args.len) return fail("{s} needs a value", .{name});
    idx.* += 1;
    return args[idx.*];
}

fn rejectInlineValue(inline_value: ?[]const u8, name: []const u8) Fatal!void {
    if (inline_value != null) return fail("{s} does not take a value", .{name});
}

const Flags = struct {
    site_root: []const u8 = ".",
    out: ?[]const u8 = null,
    base_url: ?[]const u8 = null,
    port: u16 = 1313,
    host: []const u8 = "127.0.0.1",
    jobs: usize = 0,
    build_drafts: bool = false,
    build_future: bool = false,
    minify: bool = false,
    force: bool = false,
    quiet: bool = false,
    timings: bool = false,
};

fn parseFlags(args: []const []const u8, comptime serve: bool) Fatal!Flags {
    var flags = Flags{};
    var saw_root = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        var arg = args[i];
        var inline_value: ?[]const u8 = null;
        if (std.mem.startsWith(u8, arg, "--")) {
            if (std.mem.indexOfScalar(u8, arg, '=')) |eq| {
                inline_value = arg[eq + 1 ..];
                arg = arg[0..eq];
            }
        }

        if (eql(arg, "-h") or eql(arg, "--help")) {
            try rejectInlineValue(inline_value, arg);
            return error.ShowHelp;
        } else if (eql(arg, "-v") or eql(arg, "--version")) {
            try rejectInlineValue(inline_value, arg);
            return error.ShowVersion;
        } else if (eql(arg, "-o") or eql(arg, "--out")) {
            flags.out = try takeFlagValue(args, &i, inline_value, arg);
        } else if (eql(arg, "-D") or eql(arg, "--build-drafts")) {
            try rejectInlineValue(inline_value, arg);
            flags.build_drafts = true;
        } else if (eql(arg, "-F") or eql(arg, "--build-future")) {
            try rejectInlineValue(inline_value, arg);
            flags.build_future = true;
        } else if (serve and (eql(arg, "-p") or eql(arg, "--port"))) {
            const raw = try takeFlagValue(args, &i, inline_value, arg);
            flags.port = std.fmt.parseInt(u16, raw, 10) catch return fail("'{s}' is not a valid port", .{raw});
        } else if (serve and eql(arg, "--host")) {
            flags.host = try takeFlagValue(args, &i, inline_value, arg);
        } else if (!serve and eql(arg, "--base-url")) {
            flags.base_url = try takeFlagValue(args, &i, inline_value, arg);
        } else if (!serve and eql(arg, "--minify")) {
            try rejectInlineValue(inline_value, arg);
            flags.minify = true;
        } else if (!serve and eql(arg, "--force")) {
            try rejectInlineValue(inline_value, arg);
            flags.force = true;
        } else if (!serve and eql(arg, "--timings")) {
            try rejectInlineValue(inline_value, arg);
            flags.timings = true;
        } else if (!serve and (eql(arg, "-q") or eql(arg, "--quiet"))) {
            try rejectInlineValue(inline_value, arg);
            flags.quiet = true;
        } else if (!serve and (eql(arg, "-j") or eql(arg, "--jobs"))) {
            const raw = try takeFlagValue(args, &i, inline_value, arg);
            flags.jobs = std.fmt.parseInt(usize, raw, 10) catch return fail("'{s}' is not a valid thread count", .{raw});
        } else if (std.mem.startsWith(u8, arg, "-")) {
            return fail("unknown option '{s}' (see cairn --help)", .{args[i]});
        } else {
            if (saw_root) return fail("unexpected argument '{s}'", .{arg});
            flags.site_root = arg;
            saw_root = true;
        }
    }
    return flags;
}

fn requireSite(io: std.Io, site_root: []const u8) Fatal!void {
    var dir = cairn.fsutil.openDirPath(io, site_root, .{}) catch {
        return fail("'{s}' is not a directory (and not a cairn command; see cairn --help)", .{site_root});
    };
    defer dir.close(io);
    if (cairn.fsutil.pathExists(dir, io, "cairn.toml") or cairn.fsutil.pathExists(dir, io, "content")) return;
    return fail("'{s}' does not look like a Cairn site (no cairn.toml or content/). Create one with: cairn new site <dir>", .{site_root});
}

fn loadConfig(allocator: std.mem.Allocator, io: std.Io, site_root: []const u8, diagnostics: *cairn.Diagnostics) !cairn.Config {
    return cairn.Config.load(allocator, io, site_root, diagnostics) catch |err| {
        diagnostics.print();
        if (diagnostics.hasErrors()) return error.BuildFailed;
        return err;
    };
}

fn checkHelpArg(args: []const []const u8) Fatal!void {
    for (args) |arg| {
        if (eql(arg, "-h") or eql(arg, "--help")) return error.ShowHelp;
    }
}

fn commandNew(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8) !void {
    try checkHelpArg(args);
    if (args.len == 0) return fail("usage: cairn new site <dir>  |  cairn new <section/slug.md>  |  cairn new layouts", .{});

    if (eql(args[0], "layouts") or eql(args[0], "theme")) {
        if (args.len != 1) return fail("usage: cairn new layouts", .{});
        try requireSite(io, ".");
        const result = try cairn.scaffold.ejectTheme(io, ".");
        return printStdout(io, "Copied the built-in theme: {d} file(s) written, {d} existing file(s) left untouched.\nEdit layouts/ and static/css/style.css to change the look.\n", .{ result.written, result.kept });
    }

    if (eql(args[0], "site")) {
        if (args.len != 2) return fail("usage: cairn new site <dir>", .{});
        const target = trimDir(args[1]);
        cairn.scaffold.newSite(allocator, io, target) catch |err| switch (err) {
            error.PathAlreadyExists => return fail("'{s}' already contains a Cairn site; refusing to overwrite it", .{target}),
            else => |e| return e,
        };
        return printStdout(io,
            \\Created new Cairn site in {s}/
            \\
            \\Next steps:
            \\  cd {s}
            \\  cairn serve         # Start live-reload dev server
            \\  cairn build         # Build static site into public/
            \\  cairn new layouts   # Copy the built-in theme to customise the look
            \\
        , .{ target, target });
    }

    if (args.len != 1 or std.mem.startsWith(u8, args[0], "-")) {
        return fail("usage: cairn new site <dir>  |  cairn new <section/slug.md>  |  cairn new layouts", .{});
    }

    try requireSite(io, ".");
    const created = cairn.scaffold.newContent(allocator, io, ".", args[0]) catch |err| switch (err) {
        error.PathAlreadyExists => return fail("content file already exists for '{s}'", .{args[0]}),
        error.InvalidContentPath => return fail("'{s}' is not a valid path inside content/", .{args[0]}),
        else => |e| return e,
    };
    try printStdout(io, "Created {s}\n", .{created});
}

fn commandImport(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8) !void {
    try checkHelpArg(args);
    if (args.len < 2 or args.len > 3 or !eql(args[0], "hugo")) {
        return fail("usage: cairn import hugo <hugo-site-dir> [new-site-dir]", .{});
    }
    const source = trimDir(args[1]);
    const base = std.fs.path.basename(source);
    const default_name = if (base.len > 0 and !eql(base, ".") and !eql(base, "..")) base else "site";
    const dest = if (args.len == 3) trimDir(args[2]) else try std.fmt.allocPrint(allocator, "{s}-cairn", .{default_name});

    const report = cairn.import_hugo.importSite(allocator, io, source, dest) catch |err| switch (err) {
        error.SourceNotFound => return fail("'{s}' is not a directory", .{source}),
        error.NotAHugoSite => return fail("'{s}' has no Hugo configuration (hugo.toml, config.toml, ...)", .{source}),
        error.InvalidHugoConfig => return fail("the Hugo configuration in '{s}' could not be parsed", .{source}),
        error.PathAlreadyExists => return fail("'{s}' already contains a site or overlaps the source; choose another destination", .{dest}),
        else => |e| return e,
    };

    var out: std.ArrayList(u8) = .empty;
    try out.print(allocator, "\nImported {s}/{s} into {s}/\n", .{ source, report.config_file, dest });
    try out.print(allocator, "  Pages          | {d}\n", .{report.pages});
    try out.print(allocator, "  Other files    | {d}\n", .{report.other_files});
    if (report.rewritten_refs > 0) try out.print(allocator, "  ref/relref     | {d} rewritten as relative links\n", .{report.rewritten_refs});
    if (report.rewritten_highlights > 0) try out.print(allocator, "  highlight      | {d} rewritten as fenced code\n", .{report.rewritten_highlights});
    if (report.notes.len > 0) {
        try out.appendSlice(allocator, "\nNeeds your attention:\n");
        for (report.notes) |note| try out.print(allocator, "  - {s}\n", .{note});
    }
    try out.print(allocator, "\nNext:\n  cd {s}\n  cairn serve\n\n", .{dest});
    try printStdout(io, "{s}", .{out.items});
}

fn commandBuild(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8) !void {
    const start_ts = std.Io.Clock.awake.now(io);
    const flags = try parseFlags(args, false);
    try requireSite(io, flags.site_root);

    var diagnostics = cairn.Diagnostics.init(allocator);
    var cfg = try loadConfig(allocator, io, flags.site_root, &diagnostics);
    if (flags.base_url) |bu| cfg.setBaseUrl(bu);

    const out_dir = try resolveOutputPath(allocator, flags.site_root, flags.out orelse cfg.output_dir);
    const summary = cairn.buildSite(allocator, io, .{
        .site_root = flags.site_root,
        .out_dir = out_dir,
        .config = cfg,
        .build_drafts = flags.build_drafts,
        .build_future = flags.build_future,
        .minify = flags.minify,
        .force = flags.force,
        .threads = flags.jobs,
        .timings = flags.timings,
    }, &diagnostics) catch |err| {
        diagnostics.print();
        if (err == error.BuildFailed) {
            std.debug.print("\n  Build failed with {d} error(s).\n\n", .{diagnostics.errorCount()});
        }
        return err;
    };
    diagnostics.print();
    if (flags.quiet) return;

    const elapsed_ns: i96 = std.Io.Clock.awake.now(io).nanoseconds - start_ts.nanoseconds;
    const elapsed_ms: u64 = @intCast(@max(0, @divFloor(elapsed_ns, 1_000_000)));

    var out: std.ArrayList(u8) = .empty;
    try out.print(allocator, "\n  {s}\n", .{cfg.title});
    if (summary.up_to_date) {
        try out.print(allocator, "  Up to date | {d} files unchanged\n", .{summary.unchanged});
    } else {
        try out.print(allocator, "  Pages      | {d}\n", .{summary.pages});
        try out.print(allocator, "  Static     | {d}\n", .{summary.static_files});
        if (summary.aliases > 0) try out.print(allocator, "  Aliases    | {d}\n", .{summary.aliases});
        if (summary.images > 0) try out.print(allocator, "  Images     | {d} resized copies\n", .{summary.images});
        try out.print(allocator, "  Written    | {d}\n", .{summary.written});
        if (summary.unchanged > 0) try out.print(allocator, "  Unchanged  | {d}\n", .{summary.unchanged});
        if (summary.removed > 0) try out.print(allocator, "  Removed    | {d}\n", .{summary.removed});
    }
    if (summary.warnings > 0) try out.print(allocator, "  Warnings   | {d}\n", .{summary.warnings});
    if (elapsed_ms < 1000) {
        try out.print(allocator, "  Total time | {d}ms\n", .{elapsed_ms});
    } else {
        try out.print(allocator, "  Total time | {d}.{d:0>2}s\n", .{ elapsed_ms / 1000, (elapsed_ms % 1000) / 10 });
    }
    try out.print(allocator, "  Output     | {s}/\n\n", .{trimDir(out_dir)});
    try printStdout(io, "{s}", .{out.items});
}

fn commandServe(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8) !void {
    const flags = try parseFlags(args, true);
    try requireSite(io, flags.site_root);

    var diagnostics = cairn.Diagnostics.init(allocator);
    const cfg = try loadConfig(allocator, io, flags.site_root, &diagnostics);
    const out_dir = try resolveOutputPath(allocator, flags.site_root, flags.out orelse ".cairn-dev");
    if (try cairn.fsutil.outputWouldClobberSource(allocator, io, flags.site_root, out_dir)) {
        return fail("the output directory must not be the site directory or one of its parents", .{});
    }
    try cairn.runDevServer(allocator, io, .{
        .site_root = flags.site_root,
        .out_dir = out_dir,
        .port = flags.port,
        .host = flags.host,
        .build_drafts = flags.build_drafts,
        .build_future = flags.build_future,
    }, cfg, &diagnostics);
}

fn commandClean(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8) !void {
    try checkHelpArg(args);
    if (args.len > 1 or (args.len == 1 and std.mem.startsWith(u8, args[0], "-"))) {
        return fail("usage: cairn clean [dir]", .{});
    }
    const target: []const u8 = if (args.len == 1) trimDir(args[0]) else ".";

    var dir = cairn.fsutil.openDirPath(io, target, .{}) catch {
        return fail("'{s}' is not a directory", .{target});
    };
    const is_output = cairn.fsutil.pathExists(dir, io, cairn.fsutil.output_marker);
    const is_site = cairn.fsutil.pathExists(dir, io, "cairn.toml") or cairn.fsutil.pathExists(dir, io, "content");
    dir.close(io);

    if (is_output and !is_site) {
        if (try cairn.fsutil.outputWouldClobberSource(allocator, io, ".", target)) {
            return fail("refusing to delete '{s}': it contains the current directory", .{target});
        }
        try std.Io.Dir.cwd().deleteTree(io, target);
        return printStdout(io, "Removed {s}/\n", .{target});
    }
    if (!is_site) return fail("'{s}' is neither a Cairn site nor a Cairn output directory; nothing was deleted", .{target});

    var scratch_diag = cairn.Diagnostics.init(allocator);
    const output_name = if (cairn.Config.load(allocator, io, target, &scratch_diag)) |cfg| cfg.output_dir else |_| "public";

    var removed: usize = 0;
    for ([_][]const u8{ output_name, ".cairn-dev" }) |name| {
        const path = try resolveOutputPath(allocator, target, name);
        if (try cairn.fsutil.outputWouldClobberSource(allocator, io, target, path)) continue;
        var out = cairn.fsutil.openDirPath(io, path, .{}) catch continue;
        const generated = cairn.fsutil.pathExists(out, io, cairn.fsutil.output_marker);
        out.close(io);
        if (!generated) {
            std.debug.print("Skipping {s}/: it was not generated by Cairn\n", .{trimDir(path)});
            continue;
        }
        try std.Io.Dir.cwd().deleteTree(io, path);
        try printStdout(io, "Removed {s}/\n", .{trimDir(path)});
        removed += 1;
    }
    if (removed == 0) try printStdout(io, "Nothing to clean.\n", .{});
}

fn resolveOutputPath(allocator: std.mem.Allocator, site_root: []const u8, out_dir: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(out_dir)) return out_dir;
    if (eql(site_root, ".") or site_root.len == 0) return out_dir;
    return std.fs.path.join(allocator, &.{ site_root, out_dir });
}

test "flag parsing" {
    const f = try parseFlags(&.{ "site", "--out=dist", "-D", "--minify", "-j", "4" }, false);
    try std.testing.expectEqualStrings("site", f.site_root);
    try std.testing.expectEqualStrings("dist", f.out.?);
    try std.testing.expect(f.build_drafts and f.minify);
    try std.testing.expectEqual(@as(usize, 4), f.jobs);

    const s = try parseFlags(&.{ "-p", "8080" }, true);
    try std.testing.expectEqual(@as(u16, 8080), s.port);

    try std.testing.expectError(error.InvalidArguments, parseFlags(&.{"--minify=false"}, false));
    try std.testing.expectError(error.ShowHelp, parseFlags(&.{"--help"}, false));

    const rel = try resolveOutputPath(std.testing.allocator, "examples/starter-site", "ci-out");
    defer std.testing.allocator.free(rel);
    try std.testing.expectEqualStrings("examples/starter-site" ++ std.fs.path.sep_str ++ "ci-out", rel);
    try std.testing.expectEqualStrings("ci-out", try resolveOutputPath(std.testing.allocator, ".", "ci-out"));
}
