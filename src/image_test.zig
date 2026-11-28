//! Tests for src/image/. Fixtures live in tests/images/ (see generate.py
//! there) and are read at run time, so run from the repository root:
//!     zig test src/image_test.zig
//! Expected values were derived with Pillow when the fixtures were generated
//! (and, for WebP, when the encoder's output was last verified); nothing here
//! needs Python.
const std = @import("std");
const image = @import("image/image.zig");
const testing = std.testing;
const gpa = testing.allocator;
const Image = image.Image;

fn fixture(name: []const u8) ![]u8 {
    var buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "tests/images/{s}", .{name});
    return std.Io.Dir.cwd().readFileAlloc(testing.io, path, gpa, .limited(1 << 20));
}

fn decodeFixture(name: []const u8) !Image {
    const bytes = try fixture(name);
    defer gpa.free(bytes);
    return image.decode(gpa, bytes);
}

const Diff = struct { max: u32, mean: f64, psnr: f64 };

fn compare(a: Image, b: Image) !Diff {
    try testing.expectEqual(a.width, b.width);
    try testing.expectEqual(a.height, b.height);
    try testing.expectEqual(a.channels, b.channels);
    var max: u32 = 0;
    var sum: u64 = 0;
    var squares: u64 = 0;
    for (a.pixels, b.pixels) |x, y| {
        const d: u32 = @abs(@as(i32, x) - y);
        max = @max(max, d);
        sum += d;
        squares += d * d;
    }
    const n: f64 = @floatFromInt(a.pixels.len);
    const mse = @as(f64, @floatFromInt(squares)) / n;
    return .{ .max = max, .mean = @as(f64, @floatFromInt(sum)) / n, .psnr = if (mse == 0) 99 else 10 * @log10(255.0 * 255.0 / mse) };
}

/// A deterministic picture with smooth areas, edges and an alpha ramp.
fn synthetic(width: u32, height: u32, channels: u8) !Image {
    const pixels = try gpa.alloc(u8, @as(usize, width) * height * channels);
    for (0..height) |y| for (0..width) |x| {
        const fx = @as(f32, @floatFromInt(x)) / @as(f32, @floatFromInt(width));
        const fy = @as(f32, @floatFromInt(y)) / @as(f32, @floatFromInt(height));
        const inside = (fx - 0.6) * (fx - 0.6) + (fy - 0.4) * (fy - 0.4) < 0.05;
        const rgba = [4]u8{
            @intFromFloat(40 + 200 * fx),
            if (inside) 230 else @intFromFloat(60 + 150 * fy),
            @intFromFloat(127 + 100 * @sin(9 * fx + 5 * fy)),
            if (fx < 0.25) 0 else if (fx > 0.75) 255 else @intFromFloat(510 * (fx - 0.25)),
        };
        const px = pixels[(y * width + x) * channels ..][0..channels];
        if (channels == 1) px[0] = rgba[1] else @memcpy(px, rgba[0..channels]);
    };
    return .{ .width = width, .height = height, .channels = channels, .pixels = pixels };
}

// ───────────────────────────── probe ─────────────────────────────

test "probe reads dimensions from headers" {
    const cases = [_]struct { []const u8, image.Format, u32, u32 }{
        .{ "rgba8.png", .png, 32, 24 },    .{ "screenshot.png", .png, 240, 96 },
        .{ "base420.jpg", .jpeg, 37, 27 }, .{ "prog444.jpg", .jpeg, 37, 27 },
        .{ "photo.jpg", .jpeg, 240, 180 }, .{ "cmyk.jpg", .jpeg, 8, 8 },
        .{ "exif6.jpg", .jpeg, 13, 21 }, // stored 21x13, displayed rotated
        .{ "tiny.gif", .gif, 20, 14 },
        .{ "lossy.webp", .webp, 20, 14 },
        .{ "lossless.webp", .webp, 20, 14 },
        .{ "alpha.webp", .webp, 20, 14 },
        .{ "sized.svg", .svg, 120, 45 },
        .{ "viewbox.svg", .svg, 300, 150 },
    };
    for (cases) |case| {
        const bytes = try fixture(case[0]);
        defer gpa.free(bytes);
        const info = image.probe(bytes) orelse return error.ProbeFailed;
        try testing.expectEqual(case[1], info.format);
        try testing.expectEqual(case[2], info.width);
        try testing.expectEqual(case[3], info.height);
        // Any prefix is either understood or rejected, never read out of bounds.
        for (0..bytes.len) |n| _ = image.probe(bytes[0..n]);
    }
}

test "probe handles svg variants and rejects everything else" {
    const svg = struct {
        fn dims(text: []const u8) ?[2]u32 {
            const info = image.probe(text) orelse return null;
            return if (info.format == .svg) .{ info.width, info.height } else null;
        }
    }.dims;
    try testing.expectEqual([2]u32{ 24, 24 }, svg("<svg width=\"24\" height=\"24\"/>").?);
    try testing.expectEqual([2]u32{ 64, 32 }, svg("\xEF\xBB\xBF  <svg height='32' viewBox='0,0,200,100'>").?);
    try testing.expectEqual([2]u32{ 50, 100 }, svg("<svg width=\"50\" viewBox=\"0 0 1 2\" data-x=\"a>b\">").?);
    try testing.expectEqual([2]u32{ 7, 3 }, svg("<svg\n\tviewBox = \"0 0 7 3\"\n>").?);
    try testing.expectEqual(null, svg("<svg width=\"10em\" height=\"2em\">")); // not pixels, no viewBox
    try testing.expectEqual(null, svg("<svg width=\"10\">"));
    try testing.expectEqual(null, svg("<svgz width=\"10\" height=\"10\">"));
    try testing.expectEqual(null, svg("<html><svg width=\"10\" height=\"10\"/></html>"));
    try testing.expectEqual(null, svg("<svg width=\"10\" height=\"10"));
    try testing.expectEqual(null, image.probe(""));
    try testing.expectEqual(null, image.probe("plain text, not an image"));
    try testing.expectEqual(null, image.probe("\xFF\xD8\xFF\xD9"));
    try testing.expectEqual(null, image.probe("GIF89a\x00\x00\x05\x00"));
}

// ───────────────────────────── PNG ─────────────────────────────

/// name, width, height, channels, CRC-32 of the expected 8-bit pixels.
const png_cases = [_]struct { []const u8, u32, u32, u8, u32 }{
    .{ "gray1.png", 32, 24, 1, 0xab8178fb },
    .{ "gray2.png", 32, 24, 1, 0x6c3c0a04 },
    .{ "gray4.png", 32, 24, 1, 0x214feeb7 },
    .{ "gray8.png", 32, 24, 1, 0x8097e154 },
    .{ "gray16.png", 32, 24, 1, 0x8097e154 },
    .{ "gray8_key.png", 32, 24, 4, 0x4e4773cb },
    .{ "gray16_key.png", 32, 24, 4, 0x1a8e098c },
    .{ "rgb8.png", 32, 24, 3, 0x18658e74 },
    .{ "rgb8_filters.png", 32, 24, 3, 0x18658e74 },
    .{ "rgb16.png", 32, 24, 3, 0x18658e74 },
    .{ "rgb8_key.png", 32, 24, 4, 0x405e8ac5 },
    .{ "ga8.png", 32, 24, 4, 0x5861c8ae },
    .{ "ga16.png", 32, 24, 4, 0x5861c8ae },
    .{ "rgba8.png", 32, 24, 4, 0x2e733a28 },
    .{ "rgba16.png", 32, 24, 4, 0x2e733a28 },
    .{ "pal1.png", 32, 24, 3, 0x2bc8e6a7 },
    .{ "pal2.png", 32, 24, 3, 0x3bc670d6 },
    .{ "pal4.png", 32, 24, 3, 0x9bd94d0e },
    .{ "pal4_trns.png", 32, 24, 4, 0x61072cea },
    .{ "pal4_adam7.png", 32, 24, 3, 0x9bd94d0e },
    .{ "pal8.png", 32, 24, 3, 0xec1e05c1 },
    .{ "pal8_trns.png", 32, 24, 4, 0xb34b04f6 },
    .{ "rgba8_adam7.png", 32, 24, 4, 0x2e733a28 },
    .{ "gray16_adam7.png", 32, 24, 1, 0x8097e154 },
    .{ "rgb8_adam7_1x1.png", 1, 1, 3, 0xc2c1be36 },
    .{ "rgb8_adam7_3x2.png", 3, 2, 3, 0xb89ce058 },
    .{ "rgb8_adam7_2x5.png", 2, 5, 3, 0xa08d246f },
    .{ "rgb8_adam7_9x3.png", 9, 3, 3, 0x5a865362 },
    .{ "rgb8_adam7_5x8.png", 5, 8, 3, 0x9fbce13e },
    .{ "screenshot.png", 240, 96, 3, 0x330e72a2 },
};

test "png decodes every colour type, depth, filter and interlace exactly" {
    for (png_cases) |case| {
        errdefer std.debug.print("fixture: {s}\n", .{case[0]});
        const img = try decodeFixture(case[0]);
        defer img.deinit(gpa);
        try testing.expectEqual(case[1], img.width);
        try testing.expectEqual(case[2], img.height);
        try testing.expectEqual(case[3], img.channels);
        try testing.expectEqual(case[4], std.hash.Crc32.hash(img.pixels));
    }
}

test "png encode round-trips losslessly" {
    for ([_]u8{ 1, 3, 4 }) |channels| for ([_][2]u32{ .{ 67, 41 }, .{ 1, 1 }, .{ 3, 200 }, .{ 300, 2 } }) |size| {
        const src = try synthetic(size[0], size[1], channels);
        defer src.deinit(gpa);
        const bytes = try image.encodePng(gpa, src);
        defer gpa.free(bytes);
        try testing.expectEqual(image.Info{ .format = .png, .width = size[0], .height = size[1] }, image.probe(bytes).?);
        const back = try image.decode(gpa, bytes);
        defer back.deinit(gpa);
        try testing.expectEqual(channels, back.channels);
        try testing.expectEqualSlices(u8, src.pixels, back.pixels);
    };
}

// ───────────────────────────── JPEG ─────────────────────────────

const jpeg_cases = [_][]const u8{
    "base444", "base420",   "base422",    "base440",      "base411", "prog420", "prog444",
    "gray",    "gray_prog", "restart420", "restart_prog", "rgb",
};

test "jpeg decode matches the reference decoder" {
    var name: [64]u8 = undefined;
    for (jpeg_cases) |case| {
        errdefer std.debug.print("fixture: {s}\n", .{case});
        const got = try decodeFixture(try std.fmt.bufPrint(&name, "{s}.jpg", .{case}));
        defer got.deinit(gpa);
        const want = try decodeFixture(try std.fmt.bufPrint(&name, "{s}.ref.png", .{case}));
        defer want.deinit(gpa);
        const diff = try compare(got, want);
        if (verbose) std.debug.print("{s:>14}: max {d} mean {d:.3}\n", .{ case, diff.max, diff.mean });
        try testing.expect(diff.max <= 3);
        try testing.expect(diff.mean < 1.0);
    }
}

const verbose = false;

test "jpeg exif orientation is applied to the pixels" {
    const bytes = try fixture("exif6.jpg");
    defer gpa.free(bytes);
    const want = try decodeFixture("exif6.ref.png"); // stored orientation, 21x13
    defer want.deinit(gpa);
    const at = (std.mem.indexOf(u8, bytes, "\x01\x12\x00\x03\x00\x00\x00\x01") orelse return error.NoOrientationTag) + 9;
    try testing.expectEqual(6, bytes[at]);
    const w: usize = want.width;
    const h: usize = want.height;
    for (1..9) |orientation| {
        bytes[at] = @intCast(orientation);
        const got = try image.decode(gpa, bytes);
        defer got.deinit(gpa);
        const swapped = orientation >= 5;
        try testing.expectEqual(if (swapped) want.height else want.width, got.width);
        try testing.expectEqual(image.probe(bytes).?.width, got.width);
        var worst: u32 = 0;
        for (0..got.height) |y| for (0..got.width) |x| {
            // Where EXIF says this displayed pixel is stored.
            const sx, const sy = switch (orientation) {
                1 => .{ x, y },
                2 => .{ w - 1 - x, y },
                3 => .{ w - 1 - x, h - 1 - y },
                4 => .{ x, h - 1 - y },
                5 => .{ y, x },
                6 => .{ y, h - 1 - x },
                7 => .{ w - 1 - y, h - 1 - x },
                else => .{ w - 1 - y, x },
            };
            for (got.pixels[(y * got.width + x) * 3 ..][0..3], want.pixels[(sy * w + sx) * 3 ..][0..3]) |a, b| worst = @max(worst, @abs(@as(i32, a) - b));
        };
        try testing.expect(worst <= 3);
    }
}

test "jpeg dct-domain downscaling agrees with averaging the full decode" {
    for ([_][]const u8{ "photo.jpg", "base444.jpg", "base422.jpg", "base440.jpg", "base411.jpg", "prog420.jpg", "gray.jpg" }) |name| {
        const bytes = try fixture(name);
        defer gpa.free(bytes);
        const full = (try image.jpeg.decode(gpa, bytes, 1)).image;
        defer full.deinit(gpa);
        for ([_]u8{ 2, 4, 8 }) |denom| {
            const small = (try image.jpeg.decode(gpa, bytes, denom)).image;
            defer small.deinit(gpa);
            try testing.expectEqual((full.width + denom - 1) / denom, small.width);
            try testing.expectEqual((full.height + denom - 1) / denom, small.height);
            // Box-average the full decode down to the same grid.
            const c: usize = full.channels;
            var sum: u64 = 0;
            for (0..small.height) |y| for (0..small.width) |x| for (0..c) |k| {
                var acc: u32 = 0;
                var n: u32 = 0;
                for (y * denom..@min((y + 1) * denom, full.height)) |sy| for (x * denom..@min((x + 1) * denom, full.width)) |sx| {
                    acc += full.pixels[(sy * full.width + sx) * c + k];
                    n += 1;
                };
                sum += @abs(@as(i32, @intCast(acc / n)) - small.pixels[(y * small.width + x) * c + k]);
            };
            const mean = @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(small.pixels.len));
            if (verbose) std.debug.print("{s} 1/{d}: mean {d:.2}\n", .{ name, denom, mean });
            try testing.expect(mean < 6.0);
        }
    }
}

test "jpeg encode round-trips within quantisation error" {
    for ([_]u8{ 1, 3, 4 }) |channels| for ([_][2]u32{ .{ 96, 64 }, .{ 37, 51 }, .{ 1, 1 }, .{ 17, 2 } }) |size| {
        const src = try synthetic(size[0], size[1], channels);
        defer src.deinit(gpa);
        const bytes = try image.encodeJpeg(gpa, src, 92);
        defer gpa.free(bytes);
        try testing.expectEqual(image.Info{ .format = .jpeg, .width = size[0], .height = size[1] }, image.probe(bytes).?);
        const back = try image.decode(gpa, bytes);
        defer back.deinit(gpa);
        // What the encoder was asked to store: alpha flattened onto white.
        const want: Image = .{ .width = src.width, .height = src.height, .channels = if (channels == 1) 1 else 3, .pixels = try gpa.alloc(u8, src.pixels.len / channels * @as(usize, if (channels == 1) 1 else 3)) };
        defer want.deinit(gpa);
        for (0..src.pixels.len / channels) |i| {
            const px = src.pixels[i * channels ..][0..channels];
            if (channels == 4) {
                for (want.pixels[i * 3 ..][0..3], px[0..3]) |*o, v| o.* = @intCast((@as(u32, v) * px[3] + 255 * (255 - @as(u32, px[3])) + 127) / 255);
            } else @memcpy(want.pixels[i * channels ..][0..channels], px);
        }
        const diff = try compare(back, want);
        if (verbose) std.debug.print("jpeg roundtrip {d}ch {d}x{d}: psnr {d:.1} max {d}\n", .{ channels, size[0], size[1], diff.psnr, diff.max });
        // Tiny images are dominated by chroma subsampling across their few rows.
        try testing.expect(diff.psnr > if (size[0] * size[1] > 1000) @as(f64, 32) else 12);
    };
    // Quality must trade size for fidelity, and stay valid at the extremes.
    const src = try synthetic(160, 120, 3);
    defer src.deinit(gpa);
    var last_len: usize = 0;
    var last_psnr: f64 = 0;
    for ([_]u8{ 0, 30, 60, 85, 100, 255 }) |quality| {
        const bytes = try image.encodeJpeg(gpa, src, quality);
        defer gpa.free(bytes);
        const back = try image.decode(gpa, bytes);
        defer back.deinit(gpa);
        const diff = try compare(back, src);
        try testing.expect(bytes.len >= last_len and diff.psnr >= last_psnr);
        last_len = bytes.len;
        last_psnr = diff.psnr;
    }
    if (verbose) std.debug.print("quality 100: psnr {d:.1}\n", .{last_psnr});
    try testing.expect(last_psnr > 36);
}

test "unsupported and oversized images are reported, not decoded" {
    const cmyk = try fixture("cmyk.jpg");
    defer gpa.free(cmyk);
    try testing.expectError(error.Unsupported, image.decode(gpa, cmyk));
    try testing.expectError(error.Unsupported, image.resizeToWidth(gpa, cmyk, 4, 80));
    try testing.expectError(error.Unsupported, image.decode(gpa, "GIF89a\x01\x00\x01\x00"));

    const jpg = try fixture("base420.jpg");
    defer gpa.free(jpg);
    const sof = std.mem.indexOf(u8, jpg, "\xFF\xC0").?;
    jpg[sof + 1] = 0xC9; // arithmetic coding
    try testing.expectError(error.Unsupported, image.decode(gpa, jpg));
    jpg[sof + 1] = 0xC0;
    jpg[sof + 4] = 12; // 12-bit samples
    try testing.expectError(error.Unsupported, image.decode(gpa, jpg));
    jpg[sof + 4] = 8;
    std.mem.writeInt(u16, jpg[sof + 5 ..][0..2], 20000, .big);
    try testing.expectError(error.ImageTooLarge, image.decode(gpa, jpg));
    try testing.expectError(error.ImageTooLarge, image.resizeToWidth(gpa, jpg, 16, 80));
    std.mem.writeInt(u16, jpg[sof + 5 ..][0..2], 9000, .big);
    std.mem.writeInt(u16, jpg[sof + 7 ..][0..2], 9000, .big);
    try testing.expectError(error.ImageTooLarge, image.decode(gpa, jpg)); // 81 megapixels

    const png = try fixture("rgb8.png");
    defer gpa.free(png);
    std.mem.writeInt(u32, png[16..20], 16385, .big);
    try testing.expectError(error.ImageTooLarge, image.decode(gpa, png));
    std.mem.writeInt(u32, png[16..20], 8001, .big);
    std.mem.writeInt(u32, png[20..24], 8001, .big);
    try testing.expectError(error.ImageTooLarge, image.decode(gpa, png));
    std.mem.writeInt(u32, png[16..20], 4000, .big); // plausible size, but far more than the data holds
    try testing.expectError(error.InvalidImage, image.decode(gpa, png));
}

// ───────────────────────────── resize ─────────────────────────────

test "resize keeps flat colour, dimensions and transparency intact" {
    for ([_]u8{ 1, 3, 4 }) |channels| {
        const flat: Image = .{ .width = 50, .height = 31, .channels = channels, .pixels = try gpa.alloc(u8, 50 * 31 * @as(usize, channels)) };
        defer flat.deinit(gpa);
        for (flat.pixels, 0..) |*p, i| p.* = if (i % channels == 3) 255 else @intCast(60 + 50 * (i % channels));
        for ([_][2]u32{ .{ 7, 5 }, .{ 50, 31 }, .{ 49, 30 }, .{ 120, 77 }, .{ 1, 1 }, .{ 50, 3 } }) |size| {
            const out = try image.resize(gpa, flat, size[0], size[1]);
            defer out.deinit(gpa);
            try testing.expectEqual(size[0], out.width);
            try testing.expectEqual(size[1], out.height);
            try testing.expectEqual(@as(usize, size[0]) * size[1] * channels, out.pixels.len);
            for (out.pixels, 0..) |p, i| try testing.expectEqual(flat.pixels[i % channels], p);
        }
    }
    try testing.expectError(error.ImageTooLarge, image.resize(gpa, .{ .width = 1, .height = 1, .channels = 1, .pixels = @constCast("x") }, 20000, 1));
    try testing.expectError(error.InvalidImage, image.resize(gpa, .{ .width = 1, .height = 1, .channels = 1, .pixels = @constCast("x") }, 0, 1));

    // Fully transparent red beside opaque blue: premultiplied filtering must
    // not let the invisible red leak into the visible pixels.
    const src: Image = .{ .width = 16, .height = 4, .channels = 4, .pixels = try gpa.alloc(u8, 16 * 4 * 4) };
    defer src.deinit(gpa);
    for (0..64) |i| src.pixels[i * 4 ..][0..4].* = if (i % 16 < 8) .{ 255, 0, 0, 0 } else .{ 0, 0, 255, 255 };
    const out = try image.resize(gpa, src, 6, 2);
    defer out.deinit(gpa);
    for (0..12) |i| {
        const px = out.pixels[i * 4 ..][0..4];
        if (px[3] > 8) try testing.expect(px[0] < 8 and px[2] > 247);
    }
    try testing.expect(out.pixels[3] <= 2 and out.pixels[5 * 4 + 3] >= 253); // Lanczos rings a little
}

test "resize downscales like a band-limited filter" {
    // A one-pixel checkerboard is all high frequency: it must average out to
    // mid-gray rather than alias, and a smooth ramp must stay a ramp.
    const src: Image = .{ .width = 256, .height = 64, .channels = 1, .pixels = try gpa.alloc(u8, 256 * 64) };
    defer src.deinit(gpa);
    for (0..64) |y| for (0..256) |x| {
        src.pixels[y * 256 + x] = if (y < 32) (if ((x + y) & 1 == 0) 0 else 255) else @intCast(x);
    };
    const out = try image.resize(gpa, src, 64, 16);
    defer out.deinit(gpa);
    for (0..6) |y| for (2..62) |x| try testing.expect(@abs(@as(i32, out.pixels[y * 64 + x]) - 128) <= 3);
    for (10..16) |y| for (2..62) |x| try testing.expect(@abs(@as(i32, out.pixels[y * 64 + x]) - @as(i32, @intCast(x * 4 + 2))) <= 2);
}

test "resizeToWidth matches a Lanczos reference" {
    const bytes = try fixture("photo.jpg");
    defer gpa.free(bytes);
    const want = try decodeFixture("photo.lanczos96.png"); // Pillow: decode, resize((96, 72), LANCZOS)
    defer want.deinit(gpa);
    const out = (try image.resizeToWidth(gpa, bytes, 96, 85)).?;
    defer gpa.free(out.bytes);
    try testing.expectEqual(image.Format.jpeg, out.format);
    try testing.expectEqual(96, out.width);
    try testing.expectEqual(72, out.height);
    try testing.expect(out.bytes.len < bytes.len);
    const got = try image.decode(gpa, out.bytes);
    defer got.deinit(gpa);
    const diff = try compare(got, want);
    if (verbose) std.debug.print("resizeToWidth photo 240->96 q85: psnr {d:.2} dB, {d} bytes\n", .{ diff.psnr, out.bytes.len });
    try testing.expect(diff.psnr >= 33.0);

    // The resampler alone, without JPEG loss on the way out.
    const full = try image.decode(gpa, bytes);
    defer full.deinit(gpa);
    const direct = try image.resize(gpa, full, 96, 72);
    defer direct.deinit(gpa);
    const exact = try compare(direct, want);
    if (verbose) std.debug.print("resize alone vs Pillow LANCZOS: psnr {d:.2} dB, max {d}\n", .{ exact.psnr, exact.max });
    try testing.expect(exact.psnr >= 45.0);
}

test "resizeToWidth keeps the format and only ever shrinks" {
    const jpg = try fixture("photo.jpg");
    defer gpa.free(jpg);
    try testing.expectEqual(null, try image.resizeToWidth(gpa, jpg, 240, 85));
    try testing.expectEqual(null, try image.resizeToWidth(gpa, jpg, 4000, 85));
    try testing.expectEqual(null, try image.resizeToWidth(gpa, jpg, 0, 85));
    try testing.expectEqual(null, try image.resizeToWidth(gpa, "not an image", 10, 85));
    for ([_][]const u8{ "tiny.gif", "lossy.webp", "sized.svg" }) |name| {
        const other = try fixture(name);
        defer gpa.free(other);
        try testing.expectEqual(null, try image.resizeToWidth(gpa, other, 4, 85));
    }
    for ([_]u32{ 239, 150, 120, 61, 60, 30, 29, 7, 1 }) |width| { // every DCT scale, with and without resampling
        const out = (try image.resizeToWidth(gpa, jpg, width, 80)).?;
        defer gpa.free(out.bytes);
        const info = image.probe(out.bytes).?;
        try testing.expectEqual(image.Info{ .format = .jpeg, .width = width, .height = out.height }, info);
        try testing.expectEqual(@max(1, (180 * width + 120) / 240), out.height);
    }

    // PNG stays PNG; an opaque RGBA source comes back as plain RGB.
    const png = try fixture("wide.png");
    defer gpa.free(png);
    const out = (try image.resizeToWidth(gpa, png, 20, 85)).?;
    defer gpa.free(out.bytes);
    try testing.expectEqual(image.Format.png, out.format);
    const small = try image.decode(gpa, out.bytes);
    defer small.deinit(gpa);
    try testing.expectEqual(20, small.width);
    try testing.expectEqual(15, small.height);
    try testing.expectEqual(3, small.channels);
    const translucent = try fixture("rgba8.png");
    defer gpa.free(translucent);
    const out2 = (try image.resizeToWidth(gpa, translucent, 16, 85)).?;
    defer gpa.free(out2.bytes);
    const small2 = try image.decode(gpa, out2.bytes);
    defer small2.deinit(gpa);
    try testing.expectEqual(4, small2.channels);

    // A rotated JPEG is measured as displayed and comes out upright.
    const rotated = try fixture("exif6.jpg");
    defer gpa.free(rotated);
    try testing.expectEqual(null, try image.resizeToWidth(gpa, rotated, 13, 85));
    const out3 = (try image.resizeToWidth(gpa, rotated, 6, 85)).?;
    defer gpa.free(out3.bytes);
    try testing.expectEqual(image.Info{ .format = .jpeg, .width = 6, .height = 10 }, image.probe(out3.bytes).?);
    const upright = try image.decode(gpa, rotated);
    defer upright.deinit(gpa);
    const want = try image.resize(gpa, upright, 6, 10);
    defer want.deinit(gpa);
    const got = try image.decode(gpa, out3.bytes);
    defer got.deinit(gpa);
    try testing.expect((try compare(got, want)).psnr > 24);
}

// ───────────────────────────── robustness ─────────────────────────────

const all_fixtures = [_][]const u8{
    "gray1.png",          "gray2.png",          "gray4.png",          "gray8.png",          "gray16.png",         "gray8_key.png",
    "gray16_key.png",     "rgb8.png",           "rgb8_filters.png",   "rgb16.png",          "rgb8_key.png",       "ga8.png",
    "ga16.png",           "rgba8.png",          "rgba16.png",         "pal1.png",           "pal2.png",           "pal4.png",
    "pal4_trns.png",      "pal4_adam7.png",     "pal8.png",           "pal8_trns.png",      "rgba8_adam7.png",    "gray16_adam7.png",
    "rgb8_adam7_1x1.png", "rgb8_adam7_3x2.png", "rgb8_adam7_2x5.png", "rgb8_adam7_9x3.png", "rgb8_adam7_5x8.png", "screenshot.png",
    "base444.jpg",        "base420.jpg",        "base422.jpg",        "base440.jpg",        "base411.jpg",        "prog420.jpg",
    "prog444.jpg",        "gray.jpg",           "gray_prog.jpg",      "restart420.jpg",     "restart_prog.jpg",   "rgb.jpg",
    "exif6.jpg",          "cmyk.jpg",           "tiny.gif",           "lossy.webp",         "lossless.webp",      "alpha.webp",
    "sized.svg",          "viewbox.svg",
};

/// Exercises every entry point on possibly hostile bytes. Any error is fine;
/// crashing, hanging or leaking is not.
fn consume(bytes: []const u8) void {
    _ = image.probe(bytes);
    if (image.decode(gpa, bytes)) |img| img.deinit(gpa) else |_| {}
    for ([_]image.OutputFormat{ .same, .webp }) |format| {
        if (image.convert(gpa, bytes, 9, 70, format)) |out| {
            if (out) |r| gpa.free(r.bytes);
        } else |_| {}
    }
}

test "truncated files are rejected cleanly" {
    for (all_fixtures) |name| {
        const bytes = try fixture(name);
        defer gpa.free(bytes);
        for (0..bytes.len) |n| consume(bytes[0..n]);
        if (image.probe(bytes)) |info| if (info.format == .png or info.format == .jpeg) {
            const half = bytes[0 .. bytes.len / 2];
            if (image.decode(gpa, half)) |img| {
                img.deinit(gpa);
                std.debug.print("{s}: half a file decoded\n", .{name});
                return error.TruncationAccepted;
            } else |_| {}
        };
    }
}

/// Deterministic mutation fuzzing; `rounds` mutants per fixture.
pub fn fuzz(seed: u64, rounds: usize) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    for (all_fixtures) |name| {
        const original = try fixture(name);
        defer gpa.free(original);
        for (0..rounds) |_| {
            buf.clearRetainingCapacity();
            try buf.appendSlice(gpa, original);
            const b = buf.items;
            for (0..random.uintLessThan(usize, 4) + 1) |_| switch (random.uintLessThan(u8, 8)) {
                0, 1, 2 => b[random.uintLessThan(usize, b.len)] = random.int(u8),
                3 => b[random.uintLessThan(usize, b.len)] ^= @as(u8, 1) << random.int(u3),
                4 => b[random.uintLessThan(usize, b.len)] = if (random.boolean()) 0xFF else 0,
                5 => { // overwrite a short run
                    const at = random.uintLessThan(usize, b.len);
                    random.bytes(b[at..@min(b.len, at + 8)]);
                },
                6 => { // splice one region over another
                    const n = random.uintLessThan(usize, @min(b.len, 64));
                    const from = random.uintLessThan(usize, b.len - n + 1);
                    const to = random.uintLessThan(usize, b.len - n + 1);
                    std.mem.copyForwards(u8, b[to..][0..n], original[from..][0..n]);
                },
                else => buf.shrinkRetainingCapacity(@max(1, random.uintLessThan(usize, buf.items.len + 1))),
            };
            consume(buf.items);
        }
    }
}

test "mutated files never crash, hang or leak" {
    try fuzz(0xCA1A, 60);
}

fn decodeAndResize(allocator: std.mem.Allocator, bytes: []const u8) !void {
    const img = try image.decode(allocator, bytes);
    img.deinit(allocator);
    if (try image.resizeToWidth(allocator, bytes, 10, 80)) |out| allocator.free(out.bytes);
    if (try image.convert(allocator, bytes, 10, 80, .webp)) |out| allocator.free(out.bytes);
}

test "allocation failures propagate without leaking" {
    for ([_][]const u8{ "base420.jpg", "prog444.jpg", "exif6.jpg", "gray.jpg", "rgba8.png", "pal4_adam7.png", "gray16.png" }) |name| {
        const bytes = try fixture(name);
        defer gpa.free(bytes);
        try testing.checkAllAllocationFailures(gpa, decodeAndResize, .{bytes});
    }
}

// ───────────────────────────── WebP ─────────────────────────────

/// The payload of the first chunk of this kind in a RIFF/WEBP file, after
/// checking that the RIFF size is right and every chunk is in bounds and
/// padded to an even length.
fn webpChunk(bytes: []const u8, kind: *const [4]u8) !?[]const u8 {
    try testing.expect(bytes.len >= 12 and bytes.len % 2 == 0);
    try testing.expectEqualStrings("RIFF", bytes[0..4]);
    try testing.expectEqual(bytes.len - 8, std.mem.readInt(u32, bytes[4..8], .little));
    try testing.expectEqualStrings("WEBP", bytes[8..12]);
    var found: ?[]const u8 = null;
    var at: usize = 12;
    while (at < bytes.len) {
        try testing.expect(at + 8 <= bytes.len);
        const size = std.mem.readInt(u32, bytes[at + 4 ..][0..4], .little);
        try testing.expect(at + 8 + size <= bytes.len);
        if (found == null and std.mem.eql(u8, bytes[at..][0..4], kind)) found = bytes[at + 8 ..][0..size];
        at += 8 + size + (size & 1);
    }
    try testing.expectEqual(bytes.len, at);
    return found;
}

/// Parses the container and the VP8 frame header back out of an encoding.
fn expectWebp(bytes: []const u8, width: u32, height: u32, alpha: bool) !void {
    try testing.expectEqual(image.Info{ .format = .webp, .width = width, .height = height }, image.probe(bytes).?);
    const frame = (try webpChunk(bytes, "VP8 ")).?;
    const tag = std.mem.readInt(u24, frame[0..3], .little);
    try testing.expectEqual(0b10000, tag & 0b11111); // key frame, version 0, shown
    try testing.expect(tag >> 5 > 0 and 10 + (tag >> 5) < frame.len); // the first partition, then tokens
    try testing.expectEqualSlices(u8, "\x9D\x01\x2A", frame[3..6]);
    try testing.expectEqual(width, std.mem.readInt(u16, frame[6..8], .little)); // 14 bits; no upscaling
    try testing.expectEqual(height, std.mem.readInt(u16, frame[8..10], .little));
    const extended = try webpChunk(bytes, "VP8X");
    const alph = try webpChunk(bytes, "ALPH");
    try testing.expectEqual(alpha, extended != null);
    try testing.expectEqual(alpha, alph != null);
    if (!alpha) return testing.expectEqualStrings("VP8 ", bytes[12..16]);
    try testing.expectEqualStrings("VP8X", bytes[12..16]);
    try testing.expectEqual(10, extended.?.len);
    try testing.expectEqual(0x10, std.mem.readInt(u32, extended.?[0..4], .little)); // just the alpha flag
    try testing.expectEqual(width - 1, std.mem.readInt(u24, extended.?[4..7], .little));
    try testing.expectEqual(height - 1, std.mem.readInt(u24, extended.?[7..10], .little));
    try testing.expect(@intFromPtr(alph.?.ptr) < @intFromPtr(frame.ptr));
    const header = alph.?[0]; // reserved, pre-processing, filter, compression: two bits each
    try testing.expect(header & 0xF0 == 0 and header & 3 <= 1);
    if (header & 3 == 0) try testing.expectEqual(1 + @as(usize, width) * height, alph.?.len);
}

test "webp output is a well-formed riff file around a vp8 key frame" {
    for ([_]u8{ 1, 3, 4 }) |channels| for ([_][2]u32{ .{ 1, 1 }, .{ 16, 16 }, .{ 17, 33 }, .{ 67, 41 }, .{ 300, 2 }, .{ 5, 130 } }) |size| {
        const src = try synthetic(size[0], size[1], channels);
        defer src.deinit(gpa);
        for ([_]u8{ 0, 75, 100 }) |quality| {
            const bytes = try image.encodeWebp(gpa, src, quality);
            defer gpa.free(bytes);
            try expectWebp(bytes, size[0], size[1], channels == 4); // the synthetic alpha is never all opaque
        }
    };

    // Opaque RGBA needs no alpha: it is written exactly like RGB.
    const rgb = try synthetic(40, 30, 3);
    defer rgb.deinit(gpa);
    const rgba: Image = .{ .width = 40, .height = 30, .channels = 4, .pixels = try gpa.alloc(u8, 40 * 30 * 4) };
    defer rgba.deinit(gpa);
    for (0..40 * 30) |i| rgba.pixels[i * 4 ..][0..4].* = rgb.pixels[i * 3 ..][0..3].* ++ .{255};
    const plain = try image.encodeWebp(gpa, rgb, 80);
    defer gpa.free(plain);
    const opaque_alpha = try image.encodeWebp(gpa, rgba, 80);
    defer gpa.free(opaque_alpha);
    try testing.expectEqualSlices(u8, plain, opaque_alpha);
    const clamped = try image.encodeWebp(gpa, rgb, 255); // quality stops at 100
    defer gpa.free(clamped);
    const best = try image.encodeWebp(gpa, rgb, 100);
    defer gpa.free(best);
    try testing.expectEqualSlices(u8, best, clamped);

    // The largest sides a VP8 frame can have.
    const line = try gpa.alloc(u8, 16383);
    defer gpa.free(line);
    for (line, 0..) |*p, i| p.* = @truncate(i * 7);
    for ([_][2]u32{ .{ 16383, 1 }, .{ 1, 16383 } }) |size| {
        const bytes = try image.encodeWebp(gpa, .{ .width = size[0], .height = size[1], .channels = 1, .pixels = line }, 60);
        defer gpa.free(bytes);
        try expectWebp(bytes, size[0], size[1], false);
    }
}

const WebpVariant = enum {
    plain,
    /// No room for 4x4 prediction modes in the first partition.
    no_4x4,
    /// Tokens do not fit in memory: count first, then code in batches.
    small_buffer,

    fn limits(v: WebpVariant) image.webp.Limits {
        return switch (v) {
            .plain => .{},
            .no_4x4 => .{ .mode_budget = 0 },
            .small_buffer => .{ .token_buffer = 500 },
        };
    }
};

/// Encodings pinned byte for byte: fixture, quality, variant, length, CRC-32.
/// There is no WebP decoder here, so each of these was decoded with libwebp
/// (through Pillow) and ImageMagick and compared with its source. After any
/// change to the encoder, verify the new output the same way before pinning it:
///     mkdir -p /tmp/webp && WEBP_OUT=/tmp/webp zig test src/image_test.zig --test-filter "webp helper"
///     python3 tests/images/generate.py verify-webp /tmp/webp
/// The helper prints this table; the script decodes every file it wrote.
const webp_golden = [_]struct { []const u8, u8, WebpVariant, usize, u32 }{
    .{ "photo.lanczos96.png", 75, .plain, 930, 0x0d5c803e },
    .{ "photo.lanczos96.png", 30, .plain, 536, 0x84404701 },
    .{ "photo.lanczos96.png", 100, .plain, 3916, 0x51423b04 },
    .{ "photo.lanczos96.png", 75, .no_4x4, 1116, 0x54f441cf },
    .{ "photo.lanczos96.png", 75, .small_buffer, 932, 0x745a4273 },
    .{ "rgb8.png", 90, .plain, 468, 0x82e95e8d },
    .{ "rgba8.png", 60, .plain, 272, 0xeff3cbe2 },
    .{ "ga8.png", 85, .small_buffer, 282, 0x097a425b },
    .{ "gray8.png", 50, .plain, 136, 0x6bdec68e },
    .{ "screenshot.png", 80, .plain, 11072, 0x567c99e3 },
    .{ "rgb8_adam7_1x1.png", 75, .plain, 60, 0x50fe80e0 },
    .{ "rgb8_adam7_9x3.png", 0, .plain, 50, 0x9a8e92d5 },
};

test "webp encoding is deterministic and matches the verified output" {
    var plain_partition: usize = 0;
    for (webp_golden) |case| {
        errdefer std.debug.print("{s} at quality {d} ({s}): see the comment on webp_golden\n", .{ case[0], case[1], @tagName(case[2]) });
        const src = try decodeFixture(case[0]);
        defer src.deinit(gpa);
        const bytes = try image.webp.encodeWith(gpa, src, case[1], case[2].limits());
        defer gpa.free(bytes);
        try expectWebp(bytes, src.width, src.height, src.channels == 4);
        try testing.expectEqual(case[3], bytes.len);
        try testing.expectEqual(case[4], std.hash.Crc32.hash(bytes));
        if (case[2] == .plain) {
            const again = try image.encodeWebp(gpa, src, case[1]);
            defer gpa.free(again);
            try testing.expectEqualSlices(u8, bytes, again);
        }
        // Without 4x4 modes the first partition shrinks (and the tokens grow).
        const partition = std.mem.readInt(u24, (try webpChunk(bytes, "VP8 ")).?[0..3], .little) >> 5;
        if (case[1] == 75 and case[2] == .plain) plain_partition = partition;
        if (case[2] == .no_4x4) try testing.expect(partition < plain_partition);
    }
}

test "webp size follows quality and undercuts jpeg" {
    const photo = try decodeFixture("photo.jpg");
    defer photo.deinit(gpa);
    var last: usize = 0;
    for ([_]u8{ 0, 20, 40, 60, 75, 90, 100 }) |quality| {
        const bytes = try image.encodeWebp(gpa, photo, quality);
        defer gpa.free(bytes);
        try expectWebp(bytes, 240, 180, false);
        try testing.expect(bytes.len > last);
        last = bytes.len;
        const jpg = try image.encodeJpeg(gpa, photo, quality);
        defer gpa.free(jpg);
        if (verbose) std.debug.print("photo q{d}: webp {d} bytes, jpeg {d} bytes\n", .{ quality, bytes.len, jpg.len });
        if (quality == 75) try testing.expect(bytes.len * 3 < jpg.len * 2);
    }

    // One flat colour: nearly nothing but headers and skipped macroblocks.
    const flat: Image = .{ .width = 640, .height = 480, .channels = 3, .pixels = try gpa.alloc(u8, 640 * 480 * 3) };
    defer flat.deinit(gpa);
    for (0..640 * 480) |i| flat.pixels[i * 3 ..][0..3].* = .{ 37, 99, 235 };
    const bytes = try image.encodeWebp(gpa, flat, 75);
    defer gpa.free(bytes);
    try expectWebp(bytes, 640, 480, false);
    try testing.expect(bytes.len < 800);
}

test "convert re-encodes png and jpeg as webp" {
    // JPEG -> WebP with a downscale, against the same resize kept as JPEG.
    const jpg = try fixture("photo.jpg");
    defer gpa.free(jpg);
    const small = (try image.convert(gpa, jpg, 96, 80, .webp)).?;
    defer gpa.free(small.bytes);
    try testing.expectEqual(image.Format.webp, small.format);
    try testing.expectEqual(96, small.width);
    try testing.expectEqual(72, small.height);
    try expectWebp(small.bytes, 96, 72, false);
    const as_jpeg = (try image.resizeToWidth(gpa, jpg, 96, 80)).?;
    defer gpa.free(as_jpeg.bytes);
    try testing.expect(small.bytes.len < as_jpeg.bytes.len);
    // Unlike a same-format resize, a conversion happens even when nothing shrinks.
    for ([_]u32{ 0, 240, 5000 }) |max_width| {
        const full = (try image.convert(gpa, jpg, max_width, 80, .webp)).?;
        defer gpa.free(full.bytes);
        try testing.expectEqual(image.Format.webp, full.format);
        try expectWebp(full.bytes, 240, 180, false);
        try testing.expectEqual(null, try image.convert(gpa, jpg, max_width, 80, .same));
    }
    // `.same` is resizeToWidth.
    const same = (try image.convert(gpa, jpg, 96, 80, .same)).?;
    defer gpa.free(same.bytes);
    try testing.expectEqual(image.Format.jpeg, same.format);
    try testing.expectEqualSlices(u8, as_jpeg.bytes, same.bytes);

    // Transparency survives in an ALPH chunk; an opaque RGBA source needs none.
    const translucent = try fixture("rgba8.png");
    defer gpa.free(translucent);
    for ([_]u32{ 0, 16 }) |max_width| {
        const out = (try image.convert(gpa, translucent, max_width, 80, .webp)).?;
        defer gpa.free(out.bytes);
        try testing.expectEqual(@as(u32, if (max_width == 0) 32 else 16), out.width);
        try expectWebp(out.bytes, out.width, out.height, true);
    }
    const opaque_png = try fixture("wide.png");
    defer gpa.free(opaque_png);
    const out = (try image.convert(gpa, opaque_png, 20, 80, .webp)).?;
    defer gpa.free(out.bytes);
    try expectWebp(out.bytes, 20, 15, false);

    // A rotated JPEG is measured as displayed and comes out upright.
    const rotated = try fixture("exif6.jpg");
    defer gpa.free(rotated);
    for ([_][3]u32{ .{ 0, 13, 21 }, .{ 6, 6, 10 } }) |want| {
        const upright = (try image.convert(gpa, rotated, want[0], 85, .webp)).?;
        defer gpa.free(upright.bytes);
        try testing.expectEqual(want[1], upright.width);
        try expectWebp(upright.bytes, want[1], want[2], false);
    }

    // Other formats are left alone.
    try testing.expectEqual(null, try image.convert(gpa, "not an image", 10, 85, .webp));
    for ([_][]const u8{ "tiny.gif", "lossy.webp", "sized.svg" }) |name| {
        const other = try fixture(name);
        defer gpa.free(other);
        try testing.expectEqual(null, try image.convert(gpa, other, 4, 85, .webp));
    }
}

test "webp reports what it cannot encode" {
    const px = [_]u8{ 1, 2, 3, 4 } ** 4;
    try testing.expectError(error.InvalidImage, image.encodeWebp(gpa, .{ .width = 0, .height = 4, .channels = 1, .pixels = @constCast(&px) }, 75));
    try testing.expectError(error.InvalidImage, image.encodeWebp(gpa, .{ .width = 2, .height = 2, .channels = 2, .pixels = @constCast(&px) }, 75));
    try testing.expectError(error.InvalidImage, image.encodeWebp(gpa, .{ .width = 3, .height = 2, .channels = 3, .pixels = @constCast(&px) }, 75));
    try testing.expectError(error.ImageTooLarge, image.encodeWebp(gpa, .{ .width = 16384, .height = 1, .channels = 1, .pixels = @constCast(&([_]u8{0} ** 16384)) }, 75));

    const cmyk = try fixture("cmyk.jpg");
    defer gpa.free(cmyk);
    try testing.expectError(error.Unsupported, image.convert(gpa, cmyk, 4, 80, .webp));
    const jpg = try fixture("base420.jpg");
    defer gpa.free(jpg);
    const sof = std.mem.indexOf(u8, jpg, "\xFF\xC0").?;
    std.mem.writeInt(u16, jpg[sof + 5 ..][0..2], 20000, .big);
    try testing.expectError(error.ImageTooLarge, image.convert(gpa, jpg, 16, 80, .webp));
    // 16384 pixels is one more than a VP8 frame can be wide: refused before
    // decoding when the size is kept, and decoded (here: found truncated) when it shrinks.
    const png = try fixture("rgb8.png");
    defer gpa.free(png);
    std.mem.writeInt(u32, png[16..20], 16384, .big);
    try testing.expectError(error.ImageTooLarge, image.convert(gpa, png, 0, 80, .webp));
    try testing.expectError(error.InvalidImage, image.convert(gpa, png, 100, 80, .webp));
}

fn encodeWebpWith(allocator: std.mem.Allocator, img: Image, limits: image.webp.Limits) !void {
    allocator.free(try image.webp.encodeWith(allocator, img, 70, limits));
}

test "webp allocation failures propagate without leaking" {
    for ([_][]const u8{ "rgb8.png", "rgba8.png", "gray8.png" }) |name| {
        const img = try decodeFixture(name);
        defer img.deinit(gpa);
        for (std.enums.values(WebpVariant)) |variant| try testing.checkAllAllocationFailures(gpa, encodeWebpWith, .{ img, variant.limits() });
    }
}

// Not a test: writes files for tests/images/generate.py verify-webp to decode
// (see webp_golden), into the directory named by WEBP_OUT. With WEBP_IN set
// to a PNG or JPEG of any size it also encodes that at qualities 60, 75 and
// 90, reporting sizes and encoding times.
test "webp helper" {
    const dir_name = testing.environ.getAlloc(gpa, "WEBP_OUT") catch return;
    defer gpa.free(dir_name);
    const dir = try std.Io.Dir.cwd().openDir(testing.io, dir_name, .{});
    var name: [128]u8 = undefined;
    for (webp_golden) |case| {
        const src = try decodeFixture(case[0]);
        defer src.deinit(gpa);
        const bytes = try image.webp.encodeWith(gpa, src, case[1], case[2].limits());
        defer gpa.free(bytes);
        std.debug.print("    .{{ \"{s}\", {d}, .{s}, {d}, 0x{x:0>8} }},\n", .{ case[0], case[1], @tagName(case[2]), bytes.len, std.hash.Crc32.hash(bytes) });
        try dir.writeFile(testing.io, .{ .sub_path = try std.fmt.bufPrint(&name, "{s}.q{d}.{s}.webp", .{ case[0], case[1], @tagName(case[2]) }), .data = bytes });
    }
    const in_name = testing.environ.getAlloc(gpa, "WEBP_IN") catch return;
    defer gpa.free(in_name);
    const input = try std.Io.Dir.cwd().readFileAlloc(testing.io, in_name, gpa, .limited(1 << 30));
    defer gpa.free(input);
    const img = try image.decode(gpa, input);
    defer img.deinit(gpa);
    const png = try image.encodePng(gpa, img); // exactly the pixels that get encoded
    defer gpa.free(png);
    try dir.writeFile(testing.io, .{ .sub_path = "input.png", .data = png });
    for ([_]u8{ 60, 75, 90 }) |quality| {
        const start = std.Io.Timestamp.now(testing.io, .awake);
        const bytes = try image.encodeWebp(gpa, img, quality);
        defer gpa.free(bytes);
        const ms = @as(f64, @floatFromInt(start.untilNow(testing.io, .awake).toMicroseconds())) / 1000.0;
        const jpg = try image.encodeJpeg(gpa, img, quality);
        defer gpa.free(jpg);
        std.debug.print("quality {d}: {d} bytes in {d:.1} ms (jpeg at the same setting: {d} bytes)\n", .{ quality, bytes.len, ms, jpg.len });
        try dir.writeFile(testing.io, .{ .sub_path = try std.fmt.bufPrint(&name, "input.png.q{d}.plain.webp", .{quality}), .data = bytes });
    }
}
