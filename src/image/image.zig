//! Image probing, decoding, resizing and re-encoding for PNG and JPEG, plus
//! lossy WebP output, in pure Zig. Everything returned is owned by the
//! allocator that was passed in; all internal scratch memory is released
//! before returning.
//!
//! Errors: `InvalidImage` (corrupt or truncated data), `Unsupported` (a valid
//! file using a feature this module does not implement, e.g. CMYK JPEG),
//! `ImageTooLarge` (over `max_side` per side or `max_pixels` in total) and
//! `OutOfMemory`. The first three mean "leave this image alone and copy the
//! original bytes"; they are never a reason to fail a build.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const png = @import("png.zig");
pub const jpeg = @import("jpeg.zig");
pub const webp = @import("webp.zig");
const resampler = @import("resize.zig");

pub const max_side = 16384;
pub const max_pixels = 64_000_000;

pub const Error = error{ InvalidImage, Unsupported, ImageTooLarge, OutOfMemory };

pub const Format = enum { png, jpeg, gif, webp, svg };

pub const Info = struct { format: Format, width: u32, height: u32 };

/// 8-bit pixels in row-major order: gray (1), RGB (3) or straight-alpha RGBA (4).
pub const Image = struct {
    width: u32,
    height: u32,
    channels: u8,
    pixels: []u8,

    pub fn deinit(self: Image, allocator: Allocator) void {
        allocator.free(self.pixels);
    }
};

pub const Resized = struct { bytes: []u8, width: u32, height: u32, format: Format };

/// Rejects empty and oversized dimensions before anything is allocated.
pub fn checkDims(width: u64, height: u64) Error!void {
    if (width == 0 or height == 0) return error.InvalidImage;
    if (width > max_side or height > max_side or width * height > max_pixels) return error.ImageTooLarge;
}

/// Header-only sniffing without allocation. JPEG dimensions are reported as
/// displayed, i.e. swapped when the EXIF orientation is 5-8. Null if unknown.
pub fn probe(bytes: []const u8) ?Info {
    const info: Info = if (png.probe(bytes)) |d|
        .{ .format = .png, .width = d[0], .height = d[1] }
    else if (jpeg.probe(bytes)) |h|
        .{ .format = .jpeg, .width = if (h.orientation >= 5) h.height else h.width, .height = if (h.orientation >= 5) h.width else h.height }
    else if (probeGif(bytes)) |d|
        .{ .format = .gif, .width = d[0], .height = d[1] }
    else if (probeWebp(bytes)) |d|
        .{ .format = .webp, .width = d[0], .height = d[1] }
    else if (probeSvg(bytes)) |d|
        .{ .format = .svg, .width = d[0], .height = d[1] }
    else
        return null;
    return if (info.width == 0 or info.height == 0) null else info;
}

fn le16(b: []const u8, at: usize) u32 {
    return @as(u32, b[at]) | (@as(u32, b[at + 1]) << 8);
}

fn probeGif(b: []const u8) ?[2]u32 {
    if (b.len < 10 or !(std.mem.startsWith(u8, b, "GIF87a") or std.mem.startsWith(u8, b, "GIF89a"))) return null;
    return .{ le16(b, 6), le16(b, 8) };
}

fn probeWebp(b: []const u8) ?[2]u32 {
    if (b.len < 30 or !std.mem.eql(u8, b[0..4], "RIFF") or !std.mem.eql(u8, b[8..12], "WEBP")) return null;
    const kind = b[12..16];
    if (std.mem.eql(u8, kind, "VP8 ")) {
        if (b[23] != 0x9d or b[24] != 0x01 or b[25] != 0x2a) return null;
        return .{ le16(b, 26) & 0x3fff, le16(b, 28) & 0x3fff };
    }
    if (std.mem.eql(u8, kind, "VP8L")) {
        if (b[20] != 0x2f) return null;
        const v = le16(b, 21) | (le16(b, 23) << 16);
        return .{ (v & 0x3fff) + 1, ((v >> 14) & 0x3fff) + 1 };
    }
    if (std.mem.eql(u8, kind, "VP8X")) {
        return .{ (le16(b, 24) | (@as(u32, b[26]) << 16)) + 1, (le16(b, 27) | (@as(u32, b[29]) << 16)) + 1 };
    }
    return null;
}

/// Finds the root `<svg>` element (after an optional BOM, XML declaration,
/// comments and DOCTYPE) and reads `width`/`height` in px or unitless, falling
/// back to the `viewBox` size for whichever of the two is missing.
fn probeSvg(bytes: []const u8) ?[2]u32 {
    const t = bytes[0..@min(bytes.len, 64 * 1024)];
    var i: usize = if (std.mem.startsWith(u8, t, "\xEF\xBB\xBF")) 3 else 0;
    while (true) {
        i = skipSpace(t, i);
        const rest = t[i..];
        if (std.mem.startsWith(u8, rest, "<?")) {
            i = (std.mem.indexOfPos(u8, t, i, "?>") orelse return null) + 2;
        } else if (std.mem.startsWith(u8, rest, "<!--")) {
            i = (std.mem.indexOfPos(u8, t, i, "-->") orelse return null) + 3;
        } else if (std.mem.startsWith(u8, rest, "<!")) {
            const close = std.mem.indexOfScalarPos(u8, t, i, '>') orelse return null;
            const subset = std.mem.indexOfScalarPos(u8, t, i, '[') orelse close;
            i = if (subset < close) (std.mem.indexOfPos(u8, t, subset, "]>") orelse return null) + 2 else close + 1;
        } else break;
    }
    if (!std.mem.startsWith(u8, t[i..], "<svg")) return null;
    i += 4;
    if (i < t.len and !isSpace(t[i]) and t[i] != '>' and t[i] != '/') return null;

    var width: ?f64 = null;
    var height: ?f64 = null;
    var view: ?[2]f64 = null;
    while (true) {
        i = skipSpace(t, i);
        if (i >= t.len or t[i] == '>' or t[i] == '/') break;
        const name_start = i;
        while (i < t.len and !isSpace(t[i]) and t[i] != '=' and t[i] != '>' and t[i] != '/') i += 1;
        const name = t[name_start..i];
        i = skipSpace(t, i);
        if (i >= t.len or t[i] != '=') continue;
        i = skipSpace(t, i + 1);
        if (i >= t.len or (t[i] != '"' and t[i] != '\'')) return null;
        const end = std.mem.indexOfScalarPos(u8, t, i + 1, t[i]) orelse return null;
        const value = t[i + 1 .. end];
        i = end + 1;
        if (std.mem.eql(u8, name, "width")) {
            width = svgLength(value);
        } else if (std.mem.eql(u8, name, "height")) {
            height = svgLength(value);
        } else if (std.mem.eql(u8, name, "viewBox")) {
            var it = std.mem.tokenizeAny(u8, value, " ,\t\r\n");
            var nums: [4]f64 = undefined;
            var n: usize = 0;
            while (it.next()) |tok| : (n += 1) {
                if (n == 4) break;
                nums[n] = std.fmt.parseFloat(f64, tok) catch break;
            }
            if (n == 4 and it.next() == null and nums[2] > 0 and nums[3] > 0) view = .{ nums[2], nums[3] };
        }
    }
    if (view) |v| {
        if (width == null and height == null) {
            width = v[0];
            height = v[1];
        } else if (height == null) {
            height = width.? * v[1] / v[0];
        } else if (width == null) {
            width = height.? * v[0] / v[1];
        }
    }
    return .{ svgPixels(width orelse return null) orelse return null, svgPixels(height orelse return null) orelse return null };
}

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r';
}

fn skipSpace(t: []const u8, from: usize) usize {
    var i = from;
    while (i < t.len and isSpace(t[i])) i += 1;
    return i;
}

fn svgLength(value: []const u8) ?f64 {
    var v = std.mem.trim(u8, value, " \t\r\n");
    if (std.ascii.endsWithIgnoreCase(v, "px")) v = v[0 .. v.len - 2];
    const n = std.fmt.parseFloat(f64, v) catch return null;
    return if (n > 0) n else null;
}

fn svgPixels(v: f64) ?u32 {
    if (!(v > 0) or v > 1e9) return null;
    return @max(1, @as(u32, @intFromFloat(@round(v))));
}

/// Decodes a PNG or JPEG to 8-bit pixels. JPEG EXIF orientation is applied,
/// so the result is always upright.
pub fn decode(allocator: Allocator, bytes: []const u8) Error!Image {
    if (png.isPng(bytes)) return png.decode(allocator, bytes);
    if (bytes.len >= 2 and bytes[0] == 0xFF and bytes[1] == 0xD8) {
        const d = try jpeg.decode(allocator, bytes, 1);
        return orient(allocator, d.image, d.orientation);
    }
    return error.Unsupported;
}

/// Lanczos3 resample to exactly `new_width` x `new_height` (either direction).
pub fn resize(allocator: Allocator, src: Image, new_width: u32, new_height: u32) Error!Image {
    return resampler.resize(allocator, src, new_width, new_height);
}

/// Baseline JPEG, 4:2:0 for colour, standard Huffman tables. RGBA is
/// flattened onto white. `quality` is clamped to 1-100.
pub fn encodeJpeg(allocator: Allocator, img: Image, quality: u8) Error![]u8 {
    return jpeg.encode(allocator, img, quality, null);
}

/// 8-bit gray / RGB / RGBA PNG with per-row adaptive filtering.
pub fn encodePng(allocator: Allocator, img: Image) Error![]u8 {
    return png.encode(allocator, img, null);
}

/// Lossy WebP (VP8) in a RIFF container; `quality` is 0-100 on libwebp's
/// scale. Gray and RGB are encoded directly. RGBA keeps its transparency in
/// an extended (VP8X) container with an ALPH chunk, unless every pixel is
/// opaque. At most 16383 pixels per side.
pub fn encodeWebp(allocator: Allocator, img: Image, quality: u8) Error![]u8 {
    return webp.encode(allocator, img, quality);
}

pub const OutputFormat = enum { same, webp };

/// `convert` that keeps the source format: null when the source is already
/// narrow enough (or `max_width` is 0) or is not a PNG/JPEG.
pub fn resizeToWidth(allocator: Allocator, bytes: []const u8, max_width: u32, quality: u8) Error!?Resized {
    return convert(allocator, bytes, max_width, quality, .same);
}

/// Decode -> scale down so the displayed width is at most `max_width`
/// (keeping the aspect ratio; 0 keeps the size; never upscaling) -> encode as
/// `format`. Returns null when there is nothing to do (`.same` and already
/// narrow enough) or the source is not a PNG/JPEG.
/// The output is upright (EXIF orientation baked in). In the source format it
/// keeps the colour profile (JPEG ICC; PNG iCCP/sRGB/gAMA/cHRM); WebP output
/// carries no profile. Other metadata is dropped.
pub fn convert(allocator: Allocator, bytes: []const u8, max_width: u32, quality: u8, format: OutputFormat) Error!?Resized {
    const info = probe(bytes) orelse return null;
    if (info.format != .png and info.format != .jpeg) return null;
    const shrink = max_width != 0 and info.width > max_width;
    if (!shrink and format == .same) return null;
    try checkDims(info.width, info.height);
    const new_width = if (shrink) max_width else info.width;
    const new_height: u32 = if (shrink) @intCast(@max(1, (@as(u64, info.height) * max_width + info.width / 2) / info.width)) else info.height;
    if (format == .webp and (new_width > webp.max_side or new_height > webp.max_side)) return error.ImageTooLarge;

    var orientation: u8 = 1;
    var img: Image = undefined;
    if (info.format == .png) {
        img = try png.decode(allocator, bytes);
    } else {
        // Let the decoder shed whole octaves in the DCT domain; what is left
        // for the resampler is a reduction of less than 2x.
        const d = try jpeg.decode(allocator, bytes, @intCast(@min(8, info.width / new_width)));
        img = d.image;
        orientation = d.orientation;
    }
    // The resize happens in the stored frame, before the image is turned upright.
    const tw = if (orientation >= 5) new_height else new_width;
    const th = if (orientation >= 5) new_width else new_height;
    if (img.width != tw or img.height != th) {
        const scaled = resampler.resize(allocator, img, tw, th);
        img.deinit(allocator);
        img = try scaled;
    }
    img = try orient(allocator, img, orientation);
    defer img.deinit(allocator);

    const out = if (format == .webp)
        try webp.encode(allocator, dropOpaqueAlpha(img), quality)
    else if (info.format == .png)
        try png.encode(allocator, dropOpaqueAlpha(img), bytes)
    else
        try jpeg.encode(allocator, img, quality, bytes);
    return .{ .bytes = out, .width = new_width, .height = new_height, .format = if (format == .webp) .webp else info.format };
}

/// A view of `img` without its alpha channel when every pixel is opaque
/// (compacted in place; the caller still frees the original slice).
fn dropOpaqueAlpha(img: Image) Image {
    if (img.channels != 4) return img;
    const n = img.pixels.len / 4;
    for (0..n) |i| if (img.pixels[i * 4 + 3] != 255) return img;
    for (0..n) |i| {
        img.pixels[i * 3] = img.pixels[i * 4];
        img.pixels[i * 3 + 1] = img.pixels[i * 4 + 1];
        img.pixels[i * 3 + 2] = img.pixels[i * 4 + 2];
    }
    return .{ .width = img.width, .height = img.height, .channels = 3, .pixels = img.pixels[0 .. n * 3] };
}

/// Applies an EXIF orientation (1-8), consuming `img`.
pub fn orient(allocator: Allocator, img: Image, orientation: u8) Error!Image {
    if (orientation < 2 or orientation > 8) return img;
    defer img.deinit(allocator);
    const w: usize = img.width;
    const h: usize = img.height;
    const c: usize = img.channels;
    const transposed = orientation >= 5;
    const dw = if (transposed) h else w;
    const dh = if (transposed) w else h;
    const out = try allocator.alloc(u8, dw * dh * c);
    for (0..dh) |y| {
        // Source position of the first pixel of this output row, and the
        // source step for each pixel to its right.
        const sx: usize, const sy: usize, const step: isize = switch (orientation) {
            2 => .{ w - 1, y, -1 },
            3 => .{ w - 1, h - 1 - y, -1 },
            4 => .{ 0, h - 1 - y, 1 },
            5 => .{ y, 0, @intCast(w) },
            6 => .{ y, h - 1, -@as(isize, @intCast(w)) },
            7 => .{ w - 1 - y, h - 1, -@as(isize, @intCast(w)) },
            else => .{ w - 1 - y, 0, @intCast(w) },
        };
        var s: isize = @intCast(sy * w + sx);
        const row = out[y * dw * c ..][0 .. dw * c];
        for (0..dw) |x| {
            const from = img.pixels[@as(usize, @intCast(s)) * c ..][0..c];
            @memcpy(row[x * c ..][0..c], from);
            s += step;
        }
    }
    return .{ .width = @intCast(dw), .height = @intCast(dh), .channels = img.channels, .pixels = out };
}
