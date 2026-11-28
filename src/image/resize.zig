const std = @import("std");
const Allocator = std.mem.Allocator;
const image = @import("image.zig");
const Image = image.Image;
const Error = image.Error;

const weight_bits = 14;
const half = 1 << (weight_bits - 1);

fn lanczos3(x: f64) f64 {
    const a = @abs(x);
    if (a < 1e-9) return 1;
    if (a >= 3) return 0;
    const px = std.math.pi * a;
    return 3 * @sin(px) * @sin(px / 3) / (px * px);
}

const Filter = struct {
    taps: usize,
    spans: [][2]u32,
    weights: []i16,

    fn init(gpa: Allocator, in: usize, out: usize) Error!Filter {
        const scale = @as(f64, @floatFromInt(in)) / @as(f64, @floatFromInt(out));
        const stretch = @max(scale, 1.0);
        const support = 3.0 * stretch;
        const taps = @min(in, @as(usize, @intFromFloat(@ceil(support))) * 2 + 1);
        const spans = try gpa.alloc([2]u32, out);
        errdefer gpa.free(spans);
        const weights = try gpa.alloc(i16, out * taps);
        @memset(weights, 0);
        for (spans, 0..) |*span, i| {
            const center = (@as(f64, @floatFromInt(i)) + 0.5) * scale;
            const first: usize = @intFromFloat(@max(0, @floor(center - support + 0.5)));
            const last: usize = @min(in, @as(usize, @intFromFloat(@floor(center + support + 0.5))));
            const n = @min(taps, last - @min(first, last));
            const w = weights[i * taps ..][0..n];
            var sum: f64 = 0;
            for (0..n) |k| sum += lanczos3((@as(f64, @floatFromInt(first + k)) + 0.5 - center) / stretch);
            var total: i32 = 0;
            var peak: usize = 0;
            for (w, 0..) |*o, k| {
                const v = lanczos3((@as(f64, @floatFromInt(first + k)) + 0.5 - center) / stretch);
                o.* = @intFromFloat(@round(v / sum * (1 << weight_bits)));
                total += o.*;
                if (o.* > w[peak]) peak = k;
            }
            if (n > 0) w[peak] += @intCast((1 << weight_bits) - total);
            span.* = .{ @intCast(first), @intCast(n) };
        }
        return .{ .taps = taps, .spans = spans, .weights = weights };
    }

    fn deinit(f: Filter, gpa: Allocator) void {
        gpa.free(f.spans);
        gpa.free(f.weights);
    }
};

inline fn clamp8(v: i32) u8 {
    return @intCast(std.math.clamp(v >> weight_bits, 0, 255));
}

fn horizontal(comptime C: usize, f: *const Filter, src: []const u8, dst: []u8) void {
    for (f.spans, 0..) |span, x| {
        const w = f.weights[x * f.taps ..][0..span[1]];
        const from = src[span[0] * C ..][0 .. w.len * C];
        var acc: [C]i32 = @splat(half);
        for (w, 0..) |wk, k| {
            inline for (0..C) |c| acc[c] += @as(i32, wk) * from[k * C + c];
        }
        inline for (0..C) |c| dst[x * C + c] = clamp8(acc[c]);
    }
}

fn premultiplyRow(src: []const u8, dst: []u8, width: usize) void {
    for (0..width) |x| {
        const a: u32 = src[x * 4 + 3];
        inline for (0..3) |k| dst[x * 4 + k] = @intCast((src[x * 4 + k] * a + 127) / 255);
        dst[x * 4 + 3] = @intCast(a);
    }
}

pub fn resize(gpa: Allocator, src: Image, new_width: u32, new_height: u32) Error!Image {
    try image.checkDims(src.width, src.height);
    try image.checkDims(new_width, new_height);
    const sw: usize = src.width;
    const sh: usize = src.height;
    const c: usize = src.channels;
    const dw: usize = new_width;
    const dh: usize = new_height;
    if ((c != 1 and c != 3 and c != 4) or src.pixels.len < sw * sh * c) return error.InvalidImage;

    var hf = try Filter.init(gpa, sw, dw);
    defer hf.deinit(gpa);
    var vf = try Filter.init(gpa, sh, dh);
    defer vf.deinit(gpa);

    const translucent = c == 4 and for (0..sw * sh) |i| {
        if (src.pixels[i * 4 + 3] != 255) break true;
    } else false;

    const out = try gpa.alloc(u8, dh * dw * c);
    errdefer gpa.free(out);

    if (sh * dw <= sw * dh) {
        const row_len = dw * c;
        const mid = try gpa.alloc(u8, sh * row_len);
        defer gpa.free(mid);
        const acc = try gpa.alloc(i32, row_len);
        defer gpa.free(acc);
        const premul = try gpa.alloc(u8, if (translucent) sw * 4 else 0);
        defer gpa.free(premul);

        for (0..sh) |y| {
            const row = src.pixels[y * sw * c ..][0 .. sw * c];
            const dst = mid[y * row_len ..][0..row_len];
            switch (c) {
                1 => horizontal(1, &hf, row, dst),
                3 => horizontal(3, &hf, row, dst),
                else => if (!translucent) horizontal(4, &hf, row, dst) else {
                    premultiplyRow(row, premul, sw);
                    horizontal(4, &hf, premul, dst);
                },
            }
        }
        for (vf.spans, 0..) |span, y| {
            @memset(acc, half);
            for (vf.weights[y * vf.taps ..][0..span[1]], 0..) |wk, k| {
                const row = mid[(span[0] + k) * row_len ..][0..row_len];
                for (acc, row) |*a, s| a.* += @as(i32, wk) * s;
            }
            for (out[y * row_len ..][0..row_len], acc) |*o, a| o.* = clamp8(a);
        }
    } else {
        const src_row_len = sw * c;
        const mid_row = try gpa.alloc(u8, src_row_len);
        defer gpa.free(mid_row);
        const acc = try gpa.alloc(i32, src_row_len);
        defer gpa.free(acc);
        const premul = try gpa.alloc(u8, if (translucent) src_row_len else 0);
        defer gpa.free(premul);

        for (vf.spans, 0..) |span, y| {
            @memset(acc, half);
            for (vf.weights[y * vf.taps ..][0..span[1]], 0..) |wk, k| {
                const raw_row = src.pixels[(span[0] + k) * src_row_len ..][0..src_row_len];
                const row = if (!translucent) raw_row else blk: {
                    premultiplyRow(raw_row, premul, sw);
                    break :blk premul;
                };
                for (acc, row) |*a, s| a.* += @as(i32, wk) * s;
            }
            for (mid_row, acc) |*o, a| o.* = clamp8(a);
            const dst = out[y * dw * c ..][0 .. dw * c];
            switch (c) {
                1 => horizontal(1, &hf, mid_row, dst),
                3 => horizontal(3, &hf, mid_row, dst),
                else => horizontal(4, &hf, mid_row, dst),
            }
        }
    }

    if (translucent) for (0..dw * dh) |i| {
        const px = out[i * 4 ..][0..4];
        const a: u32 = px[3];
        inline for (0..3) |k| px[k] = if (a == 0) 0 else @intCast(@min(255, (px[k] * @as(u32, 255) + a / 2) / a));
    };
    return .{ .width = new_width, .height = new_height, .channels = src.channels, .pixels = out };
}
