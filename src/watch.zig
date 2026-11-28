//! Waits for source files to change.
//!
//! Each platform uses its native notification mechanism, so an idle dev server
//! costs nothing and a save is noticed within milliseconds:
//!
//!   * Linux   – inotify, one watch per source directory
//!   * macOS   – kqueue, one descriptor per source file and directory
//!   * Windows – ReadDirectoryChangesW on the site directory (recursive)
//!
//! Whenever the native mechanism is unavailable (another OS, descriptor limits,
//! an unusual filesystem) the watcher wakes up on a short timer instead. In
//! every case the caller compares file stamps afterwards; that comparison, not
//! the event, decides whether anything is rebuilt.
const std = @import("std");
const builtin = @import("builtin");
const fsutil = @import("fsutil.zig");
const paths = @import("paths.zig");

/// Directories (relative to the site root) whose contents trigger a rebuild.
pub const source_dirs = [_][]const u8{ "content", "layouts", "static", "data", "themes", "i18n" };

const poll_interval_ms = 200;
/// Even with native events, re-check occasionally: network and virtual filesystems drop them.
const safety_interval_ms = 2000;
/// Editors write in bursts (temp file, rename, chmod); wait for the burst to finish.
const debounce_ms = 30;

pub const Event = struct {
    /// Files or directories may have appeared: call `watchTree` again.
    rescan: bool = false,
};

const Impl = switch (builtin.os.tag) {
    .linux => Inotify,
    .macos => Kqueue,
    .windows => Windows,
    else => Polling,
};

pub const Watcher = struct {
    impl: Impl = .{},

    /// The watcher must stay at a fixed address from the first `watchTree` call on.
    pub fn init() Watcher {
        return .{};
    }

    pub fn deinit(self: *Watcher) void {
        self.impl.deinit();
    }

    pub fn isEventDriven(self: *const Watcher) bool {
        return self.impl.active();
    }

    /// (Re)register the site's sources. Safe to call repeatedly; this is also
    /// how files and directories created later are picked up.
    pub fn watchTree(self: *Watcher, io: std.Io, site_root: []const u8) void {
        self.impl.watchTree(io, site_root);
    }

    /// Block until the sources may have changed (or a safety interval passed).
    pub fn wait(self: *Watcher, io: std.Io) std.Io.Cancelable!Event {
        if (!self.impl.active()) {
            try io.sleep(.fromMilliseconds(poll_interval_ms), .awake);
            return .{};
        }
        return self.impl.wait(io);
    }
};

/// Calls `visit(ctx, path, is_dir)` for the site root and everything below the
/// source directories. Paths are valid only during the call.
fn walkSources(io: std.Io, site_root: []const u8, comptime want_files: bool, ctx: anytype, comptime visit: fn (@TypeOf(ctx), [:0]const u8, bool) void) void {
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const a = arena.allocator();

    visit(ctx, a.dupeZ(u8, site_root) catch return, true); // cairn.toml lives here
    var root = fsutil.openDirPath(io, site_root, .{ .iterate = true }) catch return;
    defer root.close(io);
    if (want_files) visit(ctx, std.fs.path.joinZ(a, &.{ site_root, "cairn.toml" }) catch return, false);

    for (source_dirs) |name| {
        const top = std.fs.path.join(a, &.{ site_root, name }) catch continue;
        var dir = root.openDir(io, name, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        visit(ctx, a.dupeZ(u8, top) catch continue, true);
        var walker = dir.walk(a) catch continue;
        defer walker.deinit();
        while (walker.next(io) catch null) |entry| {
            const is_dir = entry.kind == .directory;
            if (!is_dir and !want_files) continue;
            if (paths.hasAnyHiddenSegment(entry.path)) continue;
            visit(ctx, std.fs.path.joinZ(a, &.{ top, entry.path }) catch continue, is_dir);
        }
    }
}

// ---------------------------------------------------------------------------
// Timer fallback
// ---------------------------------------------------------------------------

const Polling = struct {
    fn deinit(_: *Polling) void {}
    fn active(_: *const Polling) bool {
        return false;
    }
    fn watchTree(_: *Polling, _: std.Io, _: []const u8) void {}
    fn wait(_: *Polling, _: std.Io) std.Io.Cancelable!Event {
        return .{};
    }
};

// ---------------------------------------------------------------------------
// Linux: inotify
// ---------------------------------------------------------------------------

const Inotify = struct {
    fd: i32 = -1,
    failed: bool = false,

    const linux = std.os.linux;
    const in_isdir: u32 = 0x40000000;

    fn deinit(self: *Inotify) void {
        if (self.fd >= 0) _ = linux.close(self.fd);
        self.fd = -1;
    }

    fn active(self: *const Inotify) bool {
        return self.fd >= 0;
    }

    fn watchTree(self: *Inotify, io: std.Io, site_root: []const u8) void {
        if (self.failed) return;
        if (self.fd < 0) {
            const rc = linux.inotify_init1(linux.IN.CLOEXEC | linux.IN.NONBLOCK);
            if (linux.errno(rc) != .SUCCESS) {
                self.failed = true;
                return;
            }
            self.fd = @intCast(rc);
        }
        walkSources(io, site_root, false, self, add);
    }

    fn add(self: *Inotify, path: [:0]const u8, _: bool) void {
        const mask = linux.IN.CLOSE_WRITE | linux.IN.CREATE | linux.IN.DELETE | linux.IN.MOVE | linux.IN.DELETE_SELF;
        _ = linux.inotify_add_watch(self.fd, path.ptr, mask);
    }

    fn wait(self: *Inotify, io: std.Io) std.Io.Cancelable!Event {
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

// ---------------------------------------------------------------------------
// macOS: kqueue
// ---------------------------------------------------------------------------

/// kqueue reports changes per open descriptor, so every source file and
/// directory gets one (opened event-only, which does not block unmounting).
/// Sites with more files than the descriptor limit allows fall back to the timer.
const Kqueue = struct {
    kq: c_int = -1,
    failed: bool = false,
    limit: usize = 0,
    by_path: std.StringHashMapUnmanaged(c_int) = .empty,
    by_fd: std.AutoHashMapUnmanaged(c_int, []const u8) = .empty,

    const c = std.c;
    const gpa = std.heap.smp_allocator;
    const evfilt_vnode: i16 = -4;
    const ev_add: u16 = 0x0001;
    const ev_clear: u16 = 0x0020;
    const note_delete: u32 = 0x01;
    const note_write: u32 = 0x02;
    const note_extend: u32 = 0x04;
    const note_attrib: u32 = 0x08;
    const note_rename: u32 = 0x20;
    /// Descriptors left for the rest of the program (sockets, builds).
    const reserved_fds = 256;

    fn deinit(self: *Kqueue) void {
        self.closeAll();
        if (self.kq >= 0) _ = c.close(self.kq);
        self.kq = -1;
    }

    fn closeAll(self: *Kqueue) void {
        var it = self.by_path.iterator();
        while (it.next()) |entry| {
            _ = c.close(entry.value_ptr.*);
            gpa.free(entry.key_ptr.*);
        }
        self.by_path.clearAndFree(gpa);
        self.by_fd.clearAndFree(gpa);
    }

    fn active(self: *const Kqueue) bool {
        return self.kq >= 0 and !self.failed;
    }

    fn watchTree(self: *Kqueue, io: std.Io, site_root: []const u8) void {
        if (self.failed) return;
        if (self.kq < 0) {
            self.kq = c.kqueue();
            if (self.kq < 0) {
                self.failed = true;
                return;
            }
            // Raise the soft descriptor limit as far as the system allows.
            var lim: c.rlimit = undefined;
            if (c.getrlimit(.NOFILE, &lim) == 0) {
                const wanted: @TypeOf(lim.cur) = @min(lim.max, 65536);
                if (lim.cur < wanted) {
                    var raised = lim;
                    raised.cur = wanted;
                    if (c.setrlimit(.NOFILE, &raised) == 0) lim = raised;
                }
                const soft: usize = std.math.cast(usize, lim.cur) orelse 65536;
                self.limit = if (soft > reserved_fds) soft - reserved_fds else 0;
            }
        }
        walkSources(io, site_root, true, self, add);
        if (self.failed) self.closeAll();
    }

    fn add(self: *Kqueue, path: [:0]const u8, is_dir: bool) void {
        if (self.failed or self.by_path.contains(path)) return;
        if (self.by_path.count() >= self.limit) {
            self.failed = true; // too many files for kqueue: use the timer instead
            return;
        }
        const fd = c.open(path.ptr, .{ .EVTONLY = true });
        if (fd < 0) return;
        const change = [_]c.Kevent{.{
            .ident = @intCast(fd),
            .filter = evfilt_vnode,
            .flags = ev_add | ev_clear,
            .fflags = note_write | note_extend | note_attrib | note_delete | note_rename,
            .data = 0,
            .udata = @intFromBool(is_dir),
        }};
        var none: [1]c.Kevent = undefined;
        if (c.kevent(self.kq, &change, 1, &none, 0, null) < 0) {
            _ = c.close(fd);
            return;
        }
        const owned = gpa.dupe(u8, path) catch {
            _ = c.close(fd);
            return;
        };
        self.by_path.put(gpa, owned, fd) catch {
            gpa.free(owned);
            _ = c.close(fd);
            return;
        };
        self.by_fd.put(gpa, fd, owned) catch {};
    }

    fn forget(self: *Kqueue, fd: c_int) void {
        const path = self.by_fd.get(fd) orelse return;
        _ = self.by_fd.remove(fd);
        _ = self.by_path.remove(path);
        gpa.free(path);
        _ = c.close(fd);
    }

    fn wait(self: *Kqueue, io: std.Io) std.Io.Cancelable!Event {
        var events: [64]c.Kevent = undefined;
        var none: [1]c.Kevent = undefined;
        const first_timeout = c.timespec{ .sec = safety_interval_ms / 1000, .nsec = 0 };
        var n = c.kevent(self.kq, &none, 0, &events, events.len, &first_timeout);
        if (n <= 0) return .{};

        try io.sleep(.fromMilliseconds(debounce_ms), .awake);

        var event = Event{};
        const no_wait = c.timespec{ .sec = 0, .nsec = 0 };
        while (n > 0) {
            for (events[0..@intCast(n)]) |ev| {
                const gone = ev.fflags & (note_delete | note_rename) != 0;
                // A directory changed (entries added or removed), or a file was replaced
                // by a new one (how most editors save): look for paths not yet watched.
                if (gone or ev.udata == 1) event.rescan = true;
                if (gone) self.forget(@intCast(ev.ident));
            }
            n = c.kevent(self.kq, &none, 0, &events, events.len, &no_wait);
        }
        return event;
    }
};

// ---------------------------------------------------------------------------
// Windows: ReadDirectoryChangesW
// ---------------------------------------------------------------------------

/// One recursive watch on the site directory, read with overlapped I/O so that
/// nothing is missed between calls and the wait can time out. Changes outside
/// the source directories (the build output, mostly) are ignored.
const Windows = struct {
    dir: ?HANDLE = null,
    signal: ?HANDLE = null,
    overlapped: OVERLAPPED = std.mem.zeroes(OVERLAPPED),
    buffer: [32 * 1024]u8 align(4) = undefined,
    failed: bool = false,

    const HANDLE = *anyopaque;
    const OVERLAPPED = extern struct {
        Internal: usize,
        InternalHigh: usize,
        Offset: u32,
        OffsetHigh: u32,
        hEvent: ?HANDLE,
    };
    const invalid_handle: usize = std.math.maxInt(usize);
    const wait_object_0: u32 = 0;
    const notify_filter: u32 = 0x1 | 0x2 | 0x8 | 0x10; // file name, dir name, size, last write

    extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, security: ?*anyopaque, disposition: u32, flags: u32, template: ?HANDLE) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn CreateEventW(security: ?*anyopaque, manual_reset: c_int, initial_state: c_int, name: ?[*:0]const u16) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn ReadDirectoryChangesW(dir: HANDLE, buffer: [*]u8, len: u32, subtree: c_int, filter: u32, returned: ?*u32, overlapped: ?*OVERLAPPED, completion: ?*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn GetOverlappedResult(file: HANDLE, overlapped: *OVERLAPPED, transferred: *u32, wait: c_int) callconv(.winapi) c_int;
    extern "kernel32" fn WaitForSingleObject(handle: HANDLE, milliseconds: u32) callconv(.winapi) u32;
    extern "kernel32" fn ResetEvent(handle: HANDLE) callconv(.winapi) c_int;
    extern "kernel32" fn CancelIo(handle: HANDLE) callconv(.winapi) c_int;
    extern "kernel32" fn CloseHandle(handle: HANDLE) callconv(.winapi) c_int;

    fn deinit(self: *Windows) void {
        if (self.dir) |dir| {
            _ = CancelIo(dir);
            _ = CloseHandle(dir);
        }
        if (self.signal) |signal| _ = CloseHandle(signal);
        self.dir = null;
        self.signal = null;
    }

    fn active(self: *const Windows) bool {
        return self.dir != null and !self.failed;
    }

    fn watchTree(self: *Windows, _: std.Io, site_root: []const u8) void {
        // The watch is recursive, so there is nothing to add after the first call.
        if (self.failed or self.dir != null) return;
        const wide = std.unicode.wtf8ToWtf16LeAllocZ(std.heap.smp_allocator, site_root) catch {
            self.failed = true;
            return;
        };
        defer std.heap.smp_allocator.free(wide);

        // FILE_LIST_DIRECTORY; share read/write/delete; OPEN_EXISTING; BACKUP_SEMANTICS | OVERLAPPED
        const dir = CreateFileW(wide.ptr, 0x0001, 0x1 | 0x2 | 0x4, null, 3, 0x02000000 | 0x40000000, null);
        if (dir == null or @intFromPtr(dir.?) == invalid_handle) {
            self.failed = true;
            return;
        }
        self.dir = dir;
        self.signal = CreateEventW(null, 1, 0, null);
        if (self.signal == null) {
            self.failed = true;
            return;
        }
        self.listen();
    }

    /// Start (or restart) the asynchronous read. The kernel keeps recording
    /// changes for this handle between reads.
    fn listen(self: *Windows) void {
        _ = ResetEvent(self.signal.?);
        self.overlapped = std.mem.zeroes(OVERLAPPED);
        self.overlapped.hEvent = self.signal;
        if (ReadDirectoryChangesW(self.dir.?, &self.buffer, self.buffer.len, 1, notify_filter, null, &self.overlapped, null) == 0) {
            self.failed = true;
        }
    }

    fn wait(self: *Windows, io: std.Io) std.Io.Cancelable!Event {
        if (WaitForSingleObject(self.signal.?, safety_interval_ms) != wait_object_0) return .{}; // timeout
        var bytes: u32 = 0;
        const ok = GetOverlappedResult(self.dir.?, &self.overlapped, &bytes, 0) != 0;
        // Zero bytes means the buffer overflowed: something changed, we just do not know what.
        const relevant = !ok or bytes == 0 or touchesSources(self.buffer[0..bytes]);
        self.listen();
        if (relevant) try io.sleep(.fromMilliseconds(debounce_ms), .awake);
        return .{};
    }

    /// True when any reported path is `cairn.toml` or lies in a source directory.
    fn touchesSources(records: []const u8) bool {
        var offset: usize = 0;
        while (offset + 12 <= records.len) {
            const next = std.mem.readInt(u32, records[offset..][0..4], .little);
            const name_len = std.mem.readInt(u32, records[offset + 8 ..][0..4], .little);
            const name_bytes = records[offset + 12 .. @min(records.len, offset + 12 + name_len)];
            if (isSourcePath(name_bytes)) return true;
            if (next == 0) break;
            offset += next;
        }
        return false;
    }

    /// `name` is UTF-16LE, relative to the site root.
    fn isSourcePath(name: []const u8) bool {
        var first: [16]u8 = undefined;
        var len: usize = 0;
        var i: usize = 0;
        while (i + 1 < name.len and len < first.len) : (i += 2) {
            const unit = std.mem.readInt(u16, name[i..][0..2], .little);
            if (unit == '\\' or unit == '/') break;
            if (unit > 0x7f) return false;
            first[len] = std.ascii.toLower(@intCast(unit));
            len += 1;
        }
        const segment = first[0..len];
        if (std.mem.eql(u8, segment, "cairn.toml")) return true;
        for (source_dirs) |dir| {
            if (std.mem.eql(u8, segment, dir)) return true;
        }
        return false;
    }
};

test "watcher reports changes made inside a watched tree" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "content/blog");
    try tmp.dir.writeFile(io, .{ .sub_path = "content/blog/post.md", .data = "hello" });

    var path_buf: [128]u8 = undefined;
    const root = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}", .{&tmp.sub_path});

    var watcher = Watcher.init();
    defer watcher.deinit();
    watcher.watchTree(io, root);
    // macOS and Windows always provide their notification API, so falling back there is a bug.
    // On Linux inotify can legitimately be unavailable (instance limits in containers).
    if (builtin.os.tag == .macos or builtin.os.tag == .windows) try std.testing.expect(watcher.isEventDriven());
    if (!watcher.isEventDriven()) return;

    // A change that happened after registration must wake the watcher well before the safety interval.
    const start = std.Io.Clock.awake.now(io);
    try tmp.dir.writeFile(io, .{ .sub_path = "content/blog/post.md", .data = "hello again" });
    try tmp.dir.createDirPath(io, "content/new-section");
    try tmp.dir.writeFile(io, .{ .sub_path = "content/new-section/page.md", .data = "new" });
    const event = try watcher.wait(io);
    const elapsed_ms = @divFloor(std.Io.Clock.awake.now(io).nanoseconds - start.nanoseconds, std.time.ns_per_ms);
    try std.testing.expect(elapsed_ms < safety_interval_ms - 200);

    // After a rescan the new directory is covered too (Windows watches recursively from the start).
    if (event.rescan) watcher.watchTree(io, root);
    try tmp.dir.writeFile(io, .{ .sub_path = "content/new-section/page.md", .data = "edited" });
    const again_start = std.Io.Clock.awake.now(io);
    _ = try watcher.wait(io);
    const again_ms = @divFloor(std.Io.Clock.awake.now(io).nanoseconds - again_start.nanoseconds, std.time.ns_per_ms);
    try std.testing.expect(again_ms < safety_interval_ms - 200);
}

test "windows change records are filtered to source paths" {
    const utf16 = std.unicode.utf8ToUtf16LeStringLiteral;
    const asBytes = std.mem.sliceAsBytes;
    try std.testing.expect(Windows.isSourcePath(asBytes(utf16("content\\blog\\post.md"))));
    try std.testing.expect(Windows.isSourcePath(asBytes(utf16("Layouts\\single.html"))));
    try std.testing.expect(Windows.isSourcePath(asBytes(utf16("cairn.toml"))));
    try std.testing.expect(!Windows.isSourcePath(asBytes(utf16(".cairn-dev\\index.html"))));
    try std.testing.expect(!Windows.isSourcePath(asBytes(utf16("public\\content\\x"))));
}
