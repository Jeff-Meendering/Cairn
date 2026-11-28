const std = @import("std");
const sorting = @import("sorting.zig");

pub const Severity = enum { warning, err };

pub const Diagnostic = struct {
    severity: Severity,
    code: []const u8,
    path: []const u8,
    line: ?usize = null,
    column: ?usize = null,
    message: []const u8,
};

pub const Diagnostics = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayList(Diagnostic) = .empty,

    pub fn init(allocator: std.mem.Allocator) Diagnostics {
        return .{ .allocator = allocator };
    }

    pub fn warnFmt(self: *Diagnostics, code: []const u8, path: []const u8, line: ?usize, comptime fmt: []const u8, args: anytype) !void {
        const msg = try std.fmt.allocPrint(self.allocator, fmt, args);
        errdefer self.allocator.free(msg);
        try self.addOwned(.warning, code, path, line, null, msg);
    }

    pub fn err(self: *Diagnostics, code: []const u8, path: []const u8, line: ?usize, message: []const u8) !void {
        try self.add(.err, code, path, line, null, message);
    }

    pub fn errAt(self: *Diagnostics, code: []const u8, path: []const u8, line: ?usize, column: ?usize, message: []const u8) !void {
        try self.add(.err, code, path, line, column, message);
    }

    pub fn errFmt(self: *Diagnostics, code: []const u8, path: []const u8, line: ?usize, column: ?usize, comptime fmt: []const u8, args: anytype) !void {
        const msg = try std.fmt.allocPrint(self.allocator, fmt, args);
        errdefer self.allocator.free(msg);
        try self.addOwned(.err, code, path, line, column, msg);
    }

    fn add(self: *Diagnostics, severity: Severity, code: []const u8, path: []const u8, line: ?usize, column: ?usize, message: []const u8) !void {
        const msg = try self.allocator.dupe(u8, message);
        errdefer self.allocator.free(msg);
        try self.addOwned(severity, code, path, line, column, msg);
    }

    fn addOwned(self: *Diagnostics, severity: Severity, code: []const u8, path: []const u8, line: ?usize, column: ?usize, owned_message: []const u8) !void {
        const owned_code = try self.allocator.dupe(u8, code);
        errdefer self.allocator.free(owned_code);
        const owned_path = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned_path);
        try self.items.append(self.allocator, .{
            .severity = severity,
            .code = owned_code,
            .path = owned_path,
            .line = line,
            .column = column,
            .message = owned_message,
        });
    }

    pub fn warningCount(self: *const Diagnostics) usize {
        var count: usize = 0;
        for (self.items.items) |item| if (item.severity == .warning) {
            count += 1;
        };
        return count;
    }

    pub fn errorCount(self: *const Diagnostics) usize {
        var count: usize = 0;
        for (self.items.items) |item| if (item.severity == .err) {
            count += 1;
        };
        return count;
    }

    pub fn hasErrors(self: *const Diagnostics) bool {
        return self.errorCount() > 0;
    }

    pub fn sort(self: *Diagnostics) void {
        sorting.sort(Diagnostic, self.items.items, {}, struct {
            fn lessThan(_: void, a: Diagnostic, b: Diagnostic) bool {
                if (a.severity != b.severity) return a.severity == .err;
                const by_path = std.mem.order(u8, a.path, b.path);
                if (by_path != .eq) return by_path == .lt;
                const la = a.line orelse 0;
                const lb = b.line orelse 0;
                if (la != lb) return la < lb;
                const ca = a.column orelse 0;
                const cb = b.column orelse 0;
                if (ca != cb) return ca < cb;
                const by_code = std.mem.order(u8, a.code, b.code);
                if (by_code != .eq) return by_code == .lt;
                return std.mem.order(u8, a.message, b.message) == .lt;
            }
        }.lessThan);
    }

    pub fn absorb(self: *Diagnostics, other: *const Diagnostics) !void {
        for (other.items.items) |item| {
            try self.add(item.severity, item.code, item.path, item.line, item.column, item.message);
        }
    }

    pub fn format(self: *const Diagnostics, allocator: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        for (self.items.items) |item| {
            try appendDiagnostic(&out, allocator, item, "");
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn print(self: *const Diagnostics) void {
        if (self.items.items.len == 0) return;
        std.debug.print("\n", .{});
        for (self.items.items) |item| {
            const sev: []const u8 = if (item.severity == .warning) "warning" else "error";
            if (item.line) |line| {
                if (item.column) |col| {
                    std.debug.print("  {s}[{s}]: {s}:{d}:{d}: {s}\n", .{ sev, item.code, item.path, line, col, item.message });
                } else {
                    std.debug.print("  {s}[{s}]: {s}:{d}: {s}\n", .{ sev, item.code, item.path, line, item.message });
                }
            } else {
                std.debug.print("  {s}[{s}]: {s}: {s}\n", .{ sev, item.code, item.path, item.message });
            }
        }
    }

    fn appendDiagnostic(out: *std.ArrayList(u8), allocator: std.mem.Allocator, item: Diagnostic, prefix: []const u8) !void {
        const sev: []const u8 = if (item.severity == .warning) "warning" else "error";
        try out.print(allocator, "{s}{s}[{s}]: {s}", .{ prefix, sev, item.code, item.path });
        if (item.line) |line| {
            try out.print(allocator, ":{d}", .{line});
            if (item.column) |col| try out.print(allocator, ":{d}", .{col});
        }
        try out.print(allocator, ": {s}\n", .{item.message});
    }
};
