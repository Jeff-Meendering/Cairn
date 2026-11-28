//! Sorting helpers chosen for code size.
//!
//! `std.mem.sort` (a stable block sort) costs 30-80 KB of machine code per
//! element type; with a dozen call sites it made up almost a third of the
//! binary. Nearly every sort in Cairn has a total order (ties are broken by a
//! unique path), so an unstable heap sort gives the same result at a fraction
//! of the size. The one place where the input order must be preserved for equal
//! keys uses the merge sort below.
const std = @import("std");

/// Unstable O(n log n) sort. Use only when `lessThan` is a total order.
pub fn sort(comptime T: type, items: []T, context: anytype, comptime lessThan: fn (@TypeOf(context), T, T) bool) void {
    std.sort.heap(T, items, context, lessThan);
}

/// Stable O(n log n) merge sort; `scratch` supplies a temporary buffer of the same length.
pub fn stableSort(comptime T: type, scratch: std.mem.Allocator, items: []T, context: anytype, comptime lessThan: fn (@TypeOf(context), T, T) bool) !void {
    if (items.len < 2) return;
    const buffer = try scratch.alloc(T, items.len);
    defer scratch.free(buffer);

    // Bottom-up: sort short runs by insertion, then merge runs of doubling width.
    const run = 8;
    var start: usize = 0;
    while (start < items.len) : (start += run) {
        std.sort.insertion(T, items[start..@min(start + run, items.len)], context, lessThan);
    }
    var src = items;
    var dst = buffer;
    var width: usize = run;
    while (width < items.len) : (width *= 2) {
        var lo: usize = 0;
        while (lo < src.len) : (lo += 2 * width) {
            const mid = @min(lo + width, src.len);
            const hi = @min(lo + 2 * width, src.len);
            var a = lo;
            var b = mid;
            var out = lo;
            while (a < mid and b < hi) : (out += 1) {
                // Take from the right run only when it is strictly smaller: equal keys keep their order.
                if (lessThan(context, src[b], src[a])) {
                    dst[out] = src[b];
                    b += 1;
                } else {
                    dst[out] = src[a];
                    a += 1;
                }
            }
            @memcpy(dst[out..][0 .. mid - a], src[a..mid]);
            out += mid - a;
            @memcpy(dst[out..][0 .. hi - b], src[b..hi]);
        }
        std.mem.swap([]T, &src, &dst);
    }
    if (src.ptr != items.ptr) @memcpy(items, src);
}

test "heap sort orders, merge sort is stable" {
    var prng = std.Random.DefaultPrng.init(42);
    const random = prng.random();
    const gpa = std.testing.allocator;

    const Pair = struct { key: u8, seq: u32 };
    const byKey = struct {
        fn lessThan(_: void, a: Pair, b: Pair) bool {
            return a.key < b.key;
        }
    }.lessThan;

    for ([_]usize{ 0, 1, 2, 7, 8, 9, 100, 1000, 4097 }) |n| {
        const items = try gpa.alloc(Pair, n);
        defer gpa.free(items);
        for (items, 0..) |*item, i| item.* = .{ .key = random.uintLessThan(u8, 10), .seq = @intCast(i) };

        const copy = try gpa.dupe(Pair, items);
        defer gpa.free(copy);
        sort(Pair, copy, {}, byKey);
        for (1..@max(n, 1)) |i| try std.testing.expect(copy[i - 1].key <= copy[i].key);

        try stableSort(Pair, gpa, items, {}, byKey);
        for (1..@max(n, 1)) |i| {
            try std.testing.expect(items[i - 1].key <= items[i].key);
            if (items[i - 1].key == items[i].key) try std.testing.expect(items[i - 1].seq < items[i].seq);
        }
    }
}
