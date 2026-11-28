//! Waits for source files to change.
//!
//! On Linux this uses inotify, so an idle dev server costs nothing and a save
//! is noticed within milliseconds. Elsewhere (and whenever inotify is
//! unavailable) it falls back to waking up on a short timer; the caller then
//! compares file stamps, which is what decides whether anything really changed.
const std = @import("std");
const builtin = @import("builtin");
const fsutil = @import("fsutil.zig");
const paths = @import("paths.zig");

const linux = std.os.linux;
const use_inotify = builtin.os.tag == .linux;

/// Directories (relative to the site root) whose contents trigger a rebuild.
pub const source_dirs = [_][]const u8{ "content", "layouts", "static", "data", "themes", "i18n" };

const poll_interval_ms = 200;
/// Even with inotify, re-check occasionally: network and virtual filesystems drop events.
const safety_interval_ms = 2000;
/// Editors write in bursts (temp file, rename, chmod); wait for the burst to finish.
const debounce_ms = 30;

const in_isdir: u32 = 0x40000000;

pub const Watcher = struct {
    fd: i32 = -1,

    pub fn init() Watcher {
        if (!use_inotify) return .{};
        const rc = linux.inotify_init1(linux.IN.CLOEXEC | linux.IN.NONBLOCK);
        if (linux.errno(rc) != .SUCCESS) return .{};
        return .{ .fd = @intCast(rc) };
    }

    pub fn deinit(self: *Watcher) void {
        if (use_inotify and self.fd >= 0) _ = linux.close(self.fd);
        self.fd = -1;
    }

    pub fn isEventDriven(self: *const Watcher) bool {
        return self.fd >= 0;
    }

    /// (Re)register the site root and every directory below the source dirs.
    /// Adding a path twice is harmless, so this is also how new directories are picked up.
    pub fn watchTree(self: *Watcher, io: std.Io, site_root: []const u8) void {
        if (!use_inotify or self.fd < 0) return;
        var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
        defer arena.deinit();
        const a = arena.allocator();

        self.add(a, site_root); // cairn.toml lives here
        var root = fsutil.openDirPath(io, site_root, .{ .iterate = true }) catch return;
        defer root.close(io);
        for (source_dirs) |name| {
            const top = std.fs.path.join(a, &.{ site_root, name }) catch continue;
            var dir = root.openDir(io, name, .{ .iterate = true }) catch continue;
            defer dir.close(io);
            self.add(a, top);
            var walker = dir.walk(a) catch continue;
            defer walker.deinit();
            while (walker.next(io) catch null) |entry| {
                if (entry.kind != .directory) continue;
                if (paths.hasAnyHiddenSegment(entry.path)) continue;
                self.add(a, std.fs.path.join(a, &.{ top, entry.path }) catch continue);
            }
        }
    }

    fn add(self: *Watcher, allocator: std.mem.Allocator, path: []const u8) void {
        if (!use_inotify) return;
        const z = allocator.dupeZ(u8, path) catch return;
        const mask = linux.IN.CLOSE_WRITE | linux.IN.CREATE | linux.IN.DELETE | linux.IN.MOVE | linux.IN.DELETE_SELF;
        _ = linux.inotify_add_watch(self.fd, z.ptr, mask);
    }

    pub const Event = struct {
        /// A directory appeared or the kernel queue overflowed: call `watchTree` again.
        rescan: bool = false,
    };

    /// Block until the sources may have changed.
    pub fn wait(self: *Watcher, io: std.Io) std.Io.Cancelable!Event {
        if (!use_inotify or self.fd < 0) {
            try io.sleep(.fromMilliseconds(poll_interval_ms), .awake);
            return .{};
        }

        var fds = [_]linux.pollfd{.{ .fd = self.fd, .events = linux.POLL.IN, .revents = 0 }};
        const ready = linux.poll(&fds, 1, safety_interval_ms);
        if (linux.errno(ready) != .SUCCESS or ready == 0) return .{};

        try io.sleep(.fromMilliseconds(debounce_ms), .awake);

        var event = Event{};
        var buffer: [4096]u8 align(@alignOf(linux.inotify_event)) = undefined;
        while (true) {
            const n = linux.read(self.fd, &buffer, buffer.len);
            if (linux.errno(n) != .SUCCESS or n == 0) break; // EAGAIN: queue drained
            var offset: usize = 0;
            while (offset + @sizeOf(linux.inotify_event) <= n) {
                const ev: *const linux.inotify_event = @ptrCast(@alignCast(&buffer[offset]));
                if (ev.mask & linux.IN.Q_OVERFLOW != 0) event.rescan = true;
                if (ev.mask & in_isdir != 0 and ev.mask & (linux.IN.CREATE | linux.IN.MOVED_TO) != 0) event.rescan = true;
                offset += @sizeOf(linux.inotify_event) + ev.len;
            }
        }
        return event;
    }
};

test "watcher reports a change made inside a watched tree" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "content/blog");

    var path_buf: [128]u8 = undefined;
    const root = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}", .{&tmp.sub_path});

    var watcher = Watcher.init();
    defer watcher.deinit();
    watcher.watchTree(io, root);

    try tmp.dir.writeFile(io, .{ .sub_path = "content/blog/post.md", .data = "hello" });
    try tmp.dir.createDirPath(io, "content/new-section");
    const event = try watcher.wait(io);
    // Event-driven watchers notice the new directory; the polling fallback just returns.
    if (watcher.isEventDriven()) try std.testing.expect(event.rescan);
}
