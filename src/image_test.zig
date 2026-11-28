//! Tests for src/image/. Fixtures live in tests/images/ (see generate.py
//! there) and are read at run time, so run from the repository root:
//!     zig test src/image_test.zig
//! Expected values were derived with Pillow when the fixtures were generated;
//! nothing here needs Python.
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
    if (image.resizeToWidth(gpa, bytes, 9, 70)) |out| {
        if (out) |r| gpa.free(r.bytes);
    } else |_| {}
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
}

test "allocation failures propagate without leaking" {
    for ([_][]const u8{ "base420.jpg", "prog444.jpg", "exif6.jpg", "gray.jpg", "rgba8.png", "pal4_adam7.png", "gray16.png" }) |name| {
        const bytes = try fixture(name);
        defer gpa.free(bytes);
        try testing.checkAllAllocationFailures(gpa, decodeAndResize, .{bytes});
    }
}
