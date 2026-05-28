const std = @import("std");
const fsutil = @import("fsutil.zig");

const manifest_file = ".cairn-manifest";

pub const Manifest = struct {
    entries: std.StringHashMap(Entry),
    allocator: std.mem.Allocator,

    pub const Entry = struct {
        hash: u64,
        output_path: []const u8 = "",
    };

    pub fn init(allocator: std.mem.Allocator) Manifest {
        return .{ .entries = std.StringHashMap(Entry).init(allocator), .allocator = allocator };
    }

    pub fn load(allocator: std.mem.Allocator, io: std.Io, out_dir_path: []const u8) Manifest {
        var self = init(allocator);
        var dir = fsutil.openDirPath(io, out_dir_path, .{}) catch return self;
        defer dir.close(io);
        const contents = fsutil.readFileAlloc(dir, io, manifest_file, allocator, 4 * 1024 * 1024) catch return self;
        var lines = std.mem.splitScalar(u8, contents, '\n');
        while (lines.next()) |line| {
            const parsed = parseLine(line) orelse continue;
            const path = parsed.path;
            if (path.len == 0) continue;
            const owned_path = allocator.dupe(u8, path) catch continue;
            const owned_output = allocator.dupe(u8, parsed.output_path) catch continue;
            self.entries.put(owned_path, .{ .hash = parsed.hash, .output_path = owned_output }) catch continue;
        }
        return self;
    }

    pub fn save(self: *Manifest, allocator: std.mem.Allocator, io: std.Io, out_dir: std.Io.Dir) !void {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.ensureTotalCapacity(allocator, self.entries.count() * 96);
        var it = self.entries.iterator();
        while (it.next()) |entry| {
            try out.print(allocator, "{x:0>16}\t{s}\t{s}\n", .{ entry.value_ptr.hash, entry.value_ptr.output_path, entry.key_ptr.* });
        }
        try out_dir.writeFile(io, .{ .sub_path = manifest_file, .data = out.items });
    }

    pub fn isChanged(self: *const Manifest, path: []const u8, current_hash: u64) bool {
        const prev = self.entries.get(path) orelse return true;
        return prev.hash != current_hash;
    }

    pub fn canSkip(self: *const Manifest, io: std.Io, out_dir: std.Io.Dir, path: []const u8, current_hash: u64, output_path: []const u8) bool {
        const prev = self.entries.get(path) orelse return false;
        if (prev.hash != current_hash) return false;
        if (prev.output_path.len > 0 and !std.mem.eql(u8, prev.output_path, output_path)) return false;
        return fsutil.pathExists(out_dir, io, output_path);
    }

    pub fn previousOutput(self: *const Manifest, path: []const u8) ?[]const u8 {
        const prev = self.entries.get(path) orelse return null;
        return if (prev.output_path.len == 0) null else prev.output_path;
    }

    pub fn update(self: *Manifest, allocator: std.mem.Allocator, path: []const u8, hash: u64, output_path: []const u8) !void {
        const owned_output = try allocator.dupe(u8, output_path);
        if (self.entries.getPtr(path)) |entry| {
            entry.* = .{ .hash = hash, .output_path = owned_output };
            return;
        }
        try self.entries.put(try allocator.dupe(u8, path), .{ .hash = hash, .output_path = owned_output });
    }

    pub fn removeStale(self: *Manifest, allocator: std.mem.Allocator, io: std.Io, out_dir: std.Io.Dir, valid_paths: *const std.StringHashMap(void)) !usize {
        var to_remove: std.ArrayList([]const u8) = .empty;
        defer to_remove.deinit(allocator);
        var removed: usize = 0;

        var it = self.entries.iterator();
        while (it.next()) |entry| {
            if (valid_paths.get(entry.key_ptr.*) != null) continue;
            if (entry.value_ptr.output_path.len > 0 and isSafeOutputPath(entry.value_ptr.output_path)) {
                if (fsutil.pathExists(out_dir, io, entry.value_ptr.output_path)) {
                    try out_dir.deleteTree(io, entry.value_ptr.output_path);
                    removed += 1;
                }
            }
            try to_remove.append(allocator, entry.key_ptr.*);
        }
        for (to_remove.items) |key| {
            _ = self.entries.remove(key);
        }
        return removed;
    }

    pub fn prune(self: *Manifest, valid_paths: []const []const u8) void {
        // Build a lookup set for O(1) membership checks instead of O(n*m) nested loop
        var valid_set = std.StringHashMap(void).init(self.allocator);
        defer valid_set.deinit();
        for (valid_paths) |p| {
            valid_set.put(p, {}) catch continue;
        }
        var to_remove: std.ArrayList([]const u8) = .empty;
        defer to_remove.deinit(self.allocator);
        var it = self.entries.iterator();
        while (it.next()) |entry| {
            if (valid_set.get(entry.key_ptr.*) == null) {
                to_remove.append(self.allocator, entry.key_ptr.*) catch continue;
            }
        }
        for (to_remove.items) |key| {
            _ = self.entries.remove(key);
        }
    }
};

const ParsedLine = struct {
    hash: u64,
    output_path: []const u8,
    path: []const u8,
};

fn parseLine(raw: []const u8) ?ParsedLine {
    const line = std.mem.trimEnd(u8, raw, "\r");
    if (line.len == 0) return null;

    if (std.mem.indexOfScalar(u8, line, '\t')) |first_tab| {
        const second_tab = std.mem.indexOfScalarPos(u8, line, first_tab + 1, '\t') orelse return null;
        const hash = std.fmt.parseInt(u64, line[0..first_tab], 16) catch return null;
        return .{
            .hash = hash,
            .output_path = line[first_tab + 1 .. second_tab],
            .path = line[second_tab + 1 ..],
        };
    }

    const space = std.mem.indexOfScalar(u8, line, ' ') orelse return null;
    const hash = std.fmt.parseInt(u64, line[0..space], 16) catch return null;
    return .{
        .hash = hash,
        .output_path = "",
        .path = line[space + 1 ..],
    };
}

fn isSafeOutputPath(path: []const u8) bool {
    if (path.len == 0 or std.fs.path.isAbsolute(path)) return false;
    if (std.mem.eql(u8, path, fsutil.output_marker) or std.mem.eql(u8, path, manifest_file)) return false;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |segment| {
        if (segment.len == 0 or std.mem.eql(u8, segment, ".") or std.mem.eql(u8, segment, "..")) return false;
    }
    return true;
}
