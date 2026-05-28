const std = @import("std");

pub const LinkRef = struct {
    raw: []const u8,
    target: []const u8,
    alias: []const u8,
    line: usize,
    embed: bool,
    resolved_note: ?usize = null,
    resolved_asset: ?usize = null,
};

pub const AssetRef = struct {
    raw: []const u8,
    line: usize,
    resolved_asset: ?usize = null,
};

pub const Note = struct {
    path: []const u8,
    stem: []const u8,
    folder: []const u8,
    source: []const u8,
    body: []const u8,
    body_start_line: usize,
    title: []const u8,
    description: ?[]const u8,
    slug_base: []const u8,
    slug: []const u8 = "",
    tags: std.ArrayList([]const u8) = .empty,
    links: std.ArrayList(LinkRef) = .empty,
    asset_refs: std.ArrayList(AssetRef) = .empty,
    backlinks: std.ArrayList(usize) = .empty,
    published: bool = true,
    unpublished_reason: ?[]const u8 = null,
    content_hash: u64 = 0,
    date: ?Date = null,
    weight: ?i32 = null,
    word_count: usize = 0,
    reading_time_minutes: usize = 0,
    has_math: bool = false,
    has_code_blocks: bool = false,
};

pub const Date = struct {
    year: u16,
    month: u8,
    day: u8,

    pub fn format(self: Date, allocator: std.mem.Allocator) ![]const u8 {
        return std.fmt.allocPrint(allocator, "{d:0>4}-{d:0>2}-{d:0>2}", .{ self.year, self.month, self.day });
    }

    pub fn toRfc822(self: Date, allocator: std.mem.Allocator) ![]const u8 {
        const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
        const month_str = if (self.month >= 1 and self.month <= 12) months[self.month - 1] else "Jan";
        return std.fmt.allocPrint(allocator, "{d:0>2} {s} {d} 00:00:00 +0000", .{ self.day, month_str, self.year });
    }

    pub fn toIso8601(self: Date, allocator: std.mem.Allocator) ![]const u8 {
        return std.fmt.allocPrint(allocator, "{d:0>4}-{d:0>2}-{d:0>2}T00:00:00Z", .{ self.year, self.month, self.day });
    }

    pub fn compare(a: Date, b: Date) std.math.Order {
        if (a.year != b.year) return std.math.order(a.year, b.year);
        if (a.month != b.month) return std.math.order(a.month, b.month);
        return std.math.order(a.day, b.day);
    }
};

pub const Asset = struct {
    path: []const u8,
    referenced: bool = false,
    hash: u64 = 0,
};
