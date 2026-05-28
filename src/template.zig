const std = @import("std");
const fsutil = @import("fsutil.zig");

pub const Template = struct {
    raw: []const u8,

    pub fn render(self: Template, allocator: std.mem.Allocator, vars: []const Var) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.ensureTotalCapacity(allocator, self.raw.len);

        var i: usize = 0;
        while (i < self.raw.len) {
            if (i + 1 < self.raw.len and self.raw[i] == '{' and self.raw[i + 1] == '{') {
                const close = std.mem.indexOfPos(u8, self.raw, i + 2, "}}") orelse {
                    try out.append(allocator, self.raw[i]);
                    i += 1;
                    continue;
                };
                const key = std.mem.trim(u8, self.raw[i + 2 .. close], " \t");
                var found = false;
                for (vars) |v| {
                    if (std.mem.eql(u8, v.name, key)) {
                        try out.appendSlice(allocator, v.value);
                        found = true;
                        break;
                    }
                }
                if (!found) try out.appendSlice(allocator, self.raw[i .. close + 2]);
                i = close + 2;
            } else {
                try out.append(allocator, self.raw[i]);
                i += 1;
            }
        }
        return out.toOwnedSlice(allocator);
    }
};

pub const Var = struct {
    name: []const u8,
    value: []const u8,
};

pub fn loadTemplate(allocator: std.mem.Allocator, io: std.Io, vault_path: []const u8, theme_path: ?[]const u8, name: []const u8) ?Template {
    if (theme_path) |tp| {
        if (std.fs.path.isAbsolute(tp)) {
            if (loadFromDir(allocator, io, tp, name)) |t| return t;
        } else {
            if (loadFromVault(allocator, io, vault_path, tp, name)) |t| return t;
            if (loadFromDir(allocator, io, tp, name)) |t| return t;
        }
    }
    if (loadFromVault(allocator, io, vault_path, "cairn-theme", name)) |t| return t;
    return null;
}

fn loadFromDir(allocator: std.mem.Allocator, io: std.Io, dir_path: []const u8, name: []const u8) ?Template {
    var dir = fsutil.openDirPath(io, dir_path, .{}) catch return null;
    defer dir.close(io);
    const raw = fsutil.readFileAlloc(dir, io, name, allocator, 1024 * 1024) catch return null;
    return .{ .raw = raw };
}

fn loadFromVault(allocator: std.mem.Allocator, io: std.Io, vault_path: []const u8, subdir: []const u8, name: []const u8) ?Template {
    var vault_dir = fsutil.openDirPath(io, vault_path, .{}) catch return null;
    defer vault_dir.close(io);
    var theme_dir = vault_dir.openDir(io, subdir, .{}) catch return null;
    defer theme_dir.close(io);
    const raw = fsutil.readFileAlloc(theme_dir, io, name, allocator, 1024 * 1024) catch return null;
    return .{ .raw = raw };
}
