const std = @import("std");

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

    pub fn warn(self: *Diagnostics, code: []const u8, path: []const u8, line: ?usize, message: []const u8) !void {
        try self.add(.warning, code, path, line, null, message);
    }

    pub fn warnFmt(self: *Diagnostics, code: []const u8, path: []const u8, line: ?usize, comptime fmt: []const u8, args: anytype) !void {
        const msg = try std.fmt.allocPrint(self.allocator, fmt, args);
        try self.items.append(self.allocator, .{
            .severity = .warning,
            .code = try self.allocator.dupe(u8, code),
            .path = try self.allocator.dupe(u8, path),
            .line = line,
            .column = null,
            .message = msg,
        });
    }

    pub fn err(self: *Diagnostics, code: []const u8, path: []const u8, line: ?usize, message: []const u8) !void {
        try self.add(.err, code, path, line, null, message);
    }

    pub fn errAt(self: *Diagnostics, code: []const u8, path: []const u8, line: ?usize, column: ?usize, message: []const u8) !void {
        try self.add(.err, code, path, line, column, message);
    }

    pub fn errFmt(self: *Diagnostics, code: []const u8, path: []const u8, line: ?usize, column: ?usize, comptime fmt: []const u8, args: anytype) !void {
        const msg = try std.fmt.allocPrint(self.allocator, fmt, args);
        try self.items.append(self.allocator, .{
            .severity = .err,
            .code = try self.allocator.dupe(u8, code),
            .path = try self.allocator.dupe(u8, path),
            .line = line,
            .column = column,
            .message = msg,
        });
    }

    fn add(self: *Diagnostics, severity: Severity, code: []const u8, path: []const u8, line: ?usize, column: ?usize, message: []const u8) !void {
        try self.items.append(self.allocator, .{
            .severity = severity,
            .code = try self.allocator.dupe(u8, code),
            .path = try self.allocator.dupe(u8, path),
            .line = line,
            .column = column,
            .message = try self.allocator.dupe(u8, message),
        });
    }

    pub fn warningCount(self: Diagnostics) usize {
        var count: usize = 0;
        for (self.items.items) |item| if (item.severity == .warning) {
            count += 1;
        };
        return count;
    }

    pub fn errorCount(self: Diagnostics) usize {
        var count: usize = 0;
        for (self.items.items) |item| if (item.severity == .err) {
            count += 1;
        };
        return count;
    }

    pub fn hasErrors(self: Diagnostics) bool {
        return self.errorCount() > 0;
    }

    pub fn print(self: Diagnostics) void {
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
};
