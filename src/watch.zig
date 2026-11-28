const std = @import("std");
const builtin = @import("builtin");
const fsutil = @import("fsutil.zig");
const paths = @import("paths.zig");

pub const source_dirs = [_][]const u8{ "content", "layouts", "static", "data", "themes", "i18n" };

const poll_interval_ms = 200;
const safety_interval_ms = 2000;
const debounce_ms = 30;

pub const Event = struct {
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

    /// Must stay at a fixed address from the first `watchTree` call on.
    pub fn init() Watcher {
        return .{};
    }

    pub fn deinit(self: *Watcher) void {
        self.impl.deinit();
    }

    pub fn isEventDriven(self: *const Watcher) bool {
        return self.impl.active();
    }

    pub fn watchTree(self: *Watcher, io: std.Io, site_root: []const u8) void {
        self.impl.watchTree(io, site_root);
    }

    pub fn wait(self: *Watcher, io: std.Io) std.Io.Cancelable!Event {
        if (!self.impl.active()) {
            try io.sleep(.fromMilliseconds(poll_interval_ms), .awake);
            return .{};
        }
        return self.impl.wait(io);
    }
};

fn walkSources(io: std.Io, site_root: []const u8, comptime want_files: bool, ctx: anytype, comptime visit: fn (@TypeOf(ctx), [:0]const u8, bool) void) void {
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const a = arena.allocator();

    visit(ctx, a.dupeZ(u8, site_root) catch return, true);
    var root = fsutil.openDirPath(io, site_root, .{ .iterate = true }) catch return;
    defer root.close(io);
    if (want_files) {
        if (std.fs.path.joinZ(a, &.{ site_root, "cairn.toml" })) |cfg| visit(ctx, cfg, false) else |_| {}
    }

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

const Inotify = struct {
    fd: i32 = -1,
    failed: bool = false,

    const linux = std.os.linux;

    fn deinit(self: *Inotify) void {
        if (self.fd >= 0) _ = linux.close(self.fd);
        self.fd = -1;
    }

    fn active(self: *const Inotify) bool {
        return self.fd >= 0 and !self.failed;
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
        if (self.failed) self.deinit();
    }

    fn add(self: *Inotify, path: [:0]const u8, _: bool) void {
        if (self.failed) return;
        const mask = linux.IN.MODIFY | linux.IN.CLOSE_WRITE | linux.IN.CREATE | linux.IN.DELETE | linux.IN.MOVE | linux.IN.DELETE_SELF;
        const rc = linux.inotify_add_watch(self.fd, path.ptr, mask);
        switch (linux.errno(rc)) {
            .SUCCESS, .NOENT, .ACCES, .NOTDIR => {},
            else => self.failed = true,
        }
    }

    fn wait(self: *Inotify, io: std.Io) std.Io.Cancelable!Event {
        var fds = [_]linux.pollfd{.{ .fd = self.fd, .events = linux.POLL.IN, .revents = 0 }};
        const ready = linux.poll(&fds, 1, safety_interval_ms);
        try io.checkCancel();
        if (linux.errno(ready) != .SUCCESS or ready == 0) return .{};
        if (fds[0].revents & (linux.POLL.ERR | linux.POLL.NVAL) != 0) {
            self.failed = true;
            self.deinit();
            return .{};
        }
        if (fds[0].revents & linux.POLL.IN == 0) return .{};

        try io.sleep(.fromMilliseconds(debounce_ms), .awake);

        var event = Event{};
        var buffer: [4096]u8 align(@alignOf(linux.inotify_event)) = undefined;
        while (true) {
            const n = linux.read(self.fd, &buffer, buffer.len);
            switch (linux.errno(n)) {
                .INTR => continue,
                .SUCCESS => if (n == 0) break,
                else => break,
            }
            var offset: usize = 0;
            while (offset + @sizeOf(linux.inotify_event) <= n) {
                const ev: *const linux.inotify_event = @ptrCast(@alignCast(&buffer[offset]));
                if (ev.mask & linux.IN.Q_OVERFLOW != 0) event.rescan = true;
                if (ev.mask & linux.IN.ISDIR != 0 and ev.mask & (linux.IN.CREATE | linux.IN.MOVED_TO) != 0) event.rescan = true;
                offset += @sizeOf(linux.inotify_event) + ev.len;
            }
        }
        return event;
    }
};

const Kqueue = struct {
    kq: c_int = -1,
    failed: bool = false,
    limit: usize = 0,
    by_path: std.StringHashMapUnmanaged(c_int) = .empty,
    by_fd: std.AutoHashMapUnmanaged(c_int, Entry) = .empty,

    const Entry = struct { path: []const u8, is_dir: bool };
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
    const note_revoke: u32 = 0x40;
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
            var lim: c.rlimit = undefined;
            if (c.getrlimit(.NOFILE, &lim) == 0) {
                for ([_]u64{ 65536, 10240, 4096 }) |target| {
                    const wanted: @TypeOf(lim.cur) = @min(lim.max, @as(@TypeOf(lim.cur), @intCast(target)));
                    if (lim.cur >= wanted) break;
                    var raised = lim;
                    raised.cur = wanted;
                    if (c.setrlimit(.NOFILE, &raised) == 0) {
                        lim = raised;
                        break;
                    }
                }
                const soft: usize = std.math.cast(usize, lim.cur) orelse 65536;
                self.limit = if (soft > reserved_fds) soft - reserved_fds else 0;
            } else {
                self.failed = true;
                self.deinit();
                return;
            }
        }
        walkSources(io, site_root, true, self, add);
        if (self.failed) self.deinit();
    }

    fn add(self: *Kqueue, path: [:0]const u8, is_dir: bool) void {
        if (self.failed or self.by_path.contains(path)) return;
        if (self.by_path.count() >= self.limit) {
            self.failed = true;
            return;
        }
        const fd = c.open(path.ptr, .{ .EVTONLY = true, .CLOEXEC = true });
        if (fd < 0) return;
        const change = [_]c.Kevent{.{
            .ident = @intCast(fd),
            .filter = evfilt_vnode,
            .flags = ev_add | ev_clear,
            .fflags = note_write | note_extend | note_attrib | note_delete | note_rename | note_revoke,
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
        self.by_fd.put(gpa, fd, .{ .path = owned, .is_dir = is_dir }) catch {
            _ = self.by_path.remove(owned);
            gpa.free(owned);
            _ = c.close(fd);
        };
    }

    fn forget(self: *Kqueue, fd: c_int) void {
        const entry = self.by_fd.get(fd) orelse return;
        _ = self.by_fd.remove(fd);
        _ = self.by_path.remove(entry.path);
        _ = c.close(fd);

        if (entry.is_dir) {
            var stale: std.ArrayList(c_int) = .empty;
            defer stale.deinit(gpa);
            var it = self.by_fd.iterator();
            while (it.next()) |kv| {
                const p = kv.value_ptr.path;
                if (p.len > entry.path.len and std.mem.startsWith(u8, p, entry.path) and p[entry.path.len] == '/') {
                    stale.append(gpa, kv.key_ptr.*) catch break;
                }
            }
            for (stale.items) |child_fd| {
                if (self.by_fd.fetchRemove(child_fd)) |removed| {
                    _ = self.by_path.remove(removed.value.path);
                    gpa.free(removed.value.path);
                    _ = c.close(child_fd);
                }
            }
        }
        gpa.free(entry.path);
    }

    fn wait(self: *Kqueue, io: std.Io) std.Io.Cancelable!Event {
        var events: [64]c.Kevent = undefined;
        var none: [1]c.Kevent = undefined;
        const first_timeout = c.timespec{
            .sec = safety_interval_ms / 1000,
            .nsec = (safety_interval_ms % 1000) * std.time.ns_per_ms,
        };
        var n = c.kevent(self.kq, &none, 0, &events, events.len, &first_timeout);
        try io.checkCancel();
        if (n <= 0) return .{};

        try io.sleep(.fromMilliseconds(debounce_ms), .awake);

        var event = Event{};
        const no_wait = c.timespec{ .sec = 0, .nsec = 0 };
        while (n > 0) {
            for (events[0..@intCast(n)]) |ev| {
                const gone = ev.fflags & (note_delete | note_rename | note_revoke) != 0;
                if (gone or ev.udata == 1) event.rescan = true;
                if (gone) self.forget(@intCast(ev.ident));
            }
            n = c.kevent(self.kq, &none, 0, &events, events.len, &no_wait);
        }
        return event;
    }
};

const Windows = struct {
    dir: ?HANDLE = null,
    io_event: ?HANDLE = null,
    overlapped: OVERLAPPED = std.mem.zeroes(OVERLAPPED),
    buffer: [32 * 1024]u8 align(4) = undefined,
    pending: bool = false,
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
    const notify_filter: u32 = 0x1 | 0x2 | 0x8 | 0x10;

    extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, security: ?*anyopaque, disposition: u32, flags: u32, template: ?HANDLE) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn CreateEventW(security: ?*anyopaque, manual_reset: c_int, initial_state: c_int, name: ?[*:0]const u16) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn ReadDirectoryChangesW(dir: HANDLE, buffer: [*]u8, len: u32, subtree: c_int, filter: u32, returned: ?*u32, overlapped: ?*OVERLAPPED, completion: ?*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn GetOverlappedResult(file: HANDLE, overlapped: *OVERLAPPED, transferred: *u32, wait: c_int) callconv(.winapi) c_int;
    extern "kernel32" fn WaitForSingleObject(handle: HANDLE, milliseconds: u32) callconv(.winapi) u32;
    extern "kernel32" fn ResetEvent(handle: HANDLE) callconv(.winapi) c_int;
    extern "kernel32" fn CancelIoEx(file: HANDLE, overlapped: ?*OVERLAPPED) callconv(.winapi) c_int;
    extern "kernel32" fn CloseHandle(handle: HANDLE) callconv(.winapi) c_int;

    fn deinit(self: *Windows) void {
        if (self.dir) |dir| {
            if (self.pending) {
                _ = CancelIoEx(dir, &self.overlapped);
                var unused: u32 = 0;
                _ = GetOverlappedResult(dir, &self.overlapped, &unused, 1);
                self.pending = false;
            }
            _ = CloseHandle(dir);
        }
        if (self.io_event) |ev| _ = CloseHandle(ev);
        self.dir = null;
        self.io_event = null;
    }

    fn active(self: *const Windows) bool {
        return self.dir != null and !self.failed;
    }

    fn watchTree(self: *Windows, _: std.Io, site_root: []const u8) void {
        if (self.failed or self.dir != null) return;
        const wide = std.unicode.wtf8ToWtf16LeAllocZ(std.heap.smp_allocator, site_root) catch {
            self.failed = true;
            return;
        };
        defer std.heap.smp_allocator.free(wide);

        const dir = CreateFileW(wide.ptr, 0x0001, 0x1 | 0x2 | 0x4, null, 3, 0x02000000 | 0x40000000, null);
        if (dir == null or @intFromPtr(dir.?) == invalid_handle) {
            self.failed = true;
            return;
        }
        self.dir = dir;
        self.io_event = CreateEventW(null, 1, 0, null);
        if (self.io_event == null) {
            self.failed = true;
            self.deinit();
            return;
        }
        self.startRead();
    }

    fn startRead(self: *Windows) void {
        _ = ResetEvent(self.io_event.?);
        self.overlapped = std.mem.zeroes(OVERLAPPED);
        self.overlapped.hEvent = self.io_event;
        if (ReadDirectoryChangesW(self.dir.?, &self.buffer, self.buffer.len, 1, notify_filter, null, &self.overlapped, null) == 0) {
            self.pending = false;
            self.failed = true;
        } else {
            self.pending = true;
        }
    }

    fn wait(self: *Windows, io: std.Io) std.Io.Cancelable!Event {
        while (true) {
            if (WaitForSingleObject(self.io_event.?, safety_interval_ms) != wait_object_0) {
                try io.checkCancel();
                return .{};
            }
            try io.checkCancel();
            self.pending = false;
            var bytes: u32 = 0;
            const ok = GetOverlappedResult(self.dir.?, &self.overlapped, &bytes, 0) != 0;
            // Zero bytes means the kernel buffer overflowed.
            const relevant = !ok or bytes == 0 or touchesSources(self.buffer[0..bytes]);
            if (relevant) {
                try io.sleep(.fromMilliseconds(debounce_ms), .awake);
                self.startRead();
                return .{};
            }
            self.startRead();
            if (self.failed) return .{};
        }
    }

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
    if (builtin.os.tag == .macos or builtin.os.tag == .windows) try std.testing.expect(watcher.isEventDriven());
    if (!watcher.isEventDriven()) return;

    const start = std.Io.Clock.awake.now(io);
    try tmp.dir.writeFile(io, .{ .sub_path = "content/blog/post.md", .data = "hello again" });
    try tmp.dir.createDirPath(io, "content/new-section");
    try tmp.dir.writeFile(io, .{ .sub_path = "content/new-section/page.md", .data = "new" });
    const event = try watcher.wait(io);
    const elapsed_ms = @divFloor(std.Io.Clock.awake.now(io).nanoseconds - start.nanoseconds, std.time.ns_per_ms);
    try std.testing.expect(elapsed_ms < safety_interval_ms - 200);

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
