//! JPEG: baseline and progressive Huffman decoder (8-bit; gray, YCbCr or RGB;
//! any integral chroma subsampling; restart intervals; optional 1/2, 1/4, 1/8
//! DCT-domain downscaling) and a baseline 4:2:0 encoder. The IDCT, the
//! "fancy" chroma upsampling and the colour conversion follow libjpeg's
//! integer arithmetic so decoded pixels agree with it to within rounding.
const std = @import("std");
const Allocator = std.mem.Allocator;
const image = @import("image.zig");
const Image = image.Image;
const Error = image.Error;

const zigzag = [64]u8{
    0,  1,  8,  16, 9,  2,  3,  10, 17, 24, 32, 25, 18, 11, 4,  5,
    12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6,  7,  14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
};

/// A progressive file needs about ten scans; this bounds the work a hostile
/// file can demand per input byte.
const max_scans = 256;

fn be16(b: []const u8, at: usize) u32 {
    return (@as(u32, b[at]) << 8) | b[at + 1];
}

fn clamp8(v: i32) u8 {
    return @intCast(std.math.clamp(v, 0, 255));
}

// ───────────────────────────── markers ─────────────────────────────

const Segment = struct { marker: u8, data: []const u8 };

/// Iterates marker segments. Standalone markers (SOI, EOI, RSTn, TEM) yield
/// empty data; a truncated segment ends the iteration.
const Walker = struct {
    bytes: []const u8,
    pos: usize,

    fn next(w: *Walker) ?Segment {
        const b = w.bytes;
        while (true) {
            while (w.pos < b.len and b[w.pos] != 0xFF) w.pos += 1;
            while (w.pos < b.len and b[w.pos] == 0xFF) w.pos += 1;
            if (w.pos >= b.len) return null;
            const marker = b[w.pos];
            w.pos += 1;
            if (marker == 0) continue;
            if (marker == 0x01 or (marker >= 0xD0 and marker <= 0xD9)) return .{ .marker = marker, .data = &.{} };
            if (b.len - w.pos < 2) return null;
            const len = be16(b, w.pos);
            if (len < 2 or len > b.len - w.pos) return null;
            defer w.pos += len;
            return .{ .marker = marker, .data = b[w.pos + 2 .. w.pos + len] };
        }
    }
};

fn isSof(marker: u8) bool {
    return marker >= 0xC0 and marker <= 0xCF and marker != 0xC4 and marker != 0xC8 and marker != 0xCC;
}

pub const Header = struct { width: u32, height: u32, orientation: u8 };

/// Stored (unrotated) frame size plus the EXIF orientation (1 when absent).
pub fn probe(bytes: []const u8) ?Header {
    if (bytes.len < 4 or bytes[0] != 0xFF or bytes[1] != 0xD8) return null;
    var w: Walker = .{ .bytes = bytes, .pos = 2 };
    var orientation: u8 = 1;
    while (w.next()) |seg| {
        if (seg.marker == 0xE1) {
            orientation = exifOrientation(seg.data) orelse orientation;
        } else if (isSof(seg.marker)) {
            if (seg.data.len < 6) return null;
            return .{ .width = be16(seg.data, 3), .height = be16(seg.data, 1), .orientation = orientation };
        } else if (seg.marker == 0xDA or seg.marker == 0xD9) return null;
    }
    return null;
}

fn tiffInt(t: []const u8, at: u64, size: u8, little: bool) ?u32 {
    if (at > t.len or t.len - at < size) return null;
    var v: u32 = 0;
    for (0..size) |i| {
        const byte: u32 = t[@intCast(at + i)];
        v = if (little) v | (byte << @intCast(8 * i)) else (v << 8) | byte;
    }
    return v;
}

fn exifOrientation(seg: []const u8) ?u8 {
    if (seg.len < 14 or !std.mem.eql(u8, seg[0..6], "Exif\x00\x00")) return null;
    const t = seg[6..];
    const little = if (std.mem.eql(u8, t[0..2], "II")) true else if (std.mem.eql(u8, t[0..2], "MM")) false else return null;
    if (tiffInt(t, 2, 2, little) != 42) return null;
    const ifd: u64 = tiffInt(t, 4, 4, little) orelse return null;
    const count = tiffInt(t, ifd, 2, little) orelse return null;
    for (0..count) |i| {
        const entry = ifd + 2 + i * 12;
        const tag = tiffInt(t, entry, 2, little) orelse return null;
        if (tag != 0x0112) continue;
        const kind = tiffInt(t, entry + 2, 2, little) orelse return null;
        const v = tiffInt(t, entry + 8, if (kind == 4) 4 else 2, little) orelse return null;
        return if (kind == 3 or kind == 4) (if (v >= 1 and v <= 8) @intCast(v) else null) else null;
    }
    return null;
}

// ───────────────────────────── entropy decoding ─────────────────────────────

const fast_bits = 9;

const Huffman = struct {
    /// `(length << 8) | symbol` for codes of up to `fast_bits` bits, else 0.
    fast: [1 << fast_bits]u16 = @splat(0),
    /// Largest code of each length, -1 when the length is unused.
    maxcode: [17]i32 = @splat(-1),
    /// `vals` index of a code is `code + valoff[length]`.
    valoff: [17]i32 = @splat(0),
    vals: [256]u8 = @splat(0),
    defined: bool = false,

    fn build(h: *Huffman, counts: []const u8, vals: []const u8) Error!void {
        h.* = .{};
        @memcpy(h.vals[0..vals.len], vals);
        var code: u32 = 0;
        var k: u32 = 0;
        for (1..17) |len| {
            const n: u32 = counts[len - 1];
            if (code + n > @as(u32, 1) << @intCast(len)) return error.InvalidImage; // oversubscribed
            h.valoff[len] = @as(i32, @intCast(k)) - @as(i32, @intCast(code));
            if (len <= fast_bits) {
                const span = @as(u32, 1) << @intCast(fast_bits - len);
                for (0..n) |i| @memset(h.fast[(code + i) * span ..][0..span], @intCast((len << 8) | h.vals[k + i]));
            }
            code += n;
            k += n;
            if (n > 0) h.maxcode[len] = @intCast(code - 1);
            code <<= 1;
        }
        h.defined = true;
    }
};

/// MSB-first bit reader over entropy-coded data. It stops at the first
/// marker; reading past that point yields zero bits and drives `count`
/// negative, which callers treat as a truncated stream.
const Bits = struct {
    data: []const u8,
    pos: usize,
    acc: u64 = 0,
    count: i32 = 0,

    inline fn fill(b: *Bits) void {
        if (b.count < 32) b.fillSlow();
    }

    fn fillSlow(b: *Bits) void {
        if (b.count < 0) return;
        if (b.data.len - b.pos >= 4) {
            const w = std.mem.readInt(u32, b.data[b.pos..][0..4], .big);
            // No 0xFF among the four bytes: take them all at once.
            if ((~w -% 0x01010101) & w & 0x80808080 == 0) {
                b.acc |= @as(u64, w) << @intCast(32 - b.count);
                b.count += 32;
                b.pos += 4;
                return;
            }
        }
        while (b.count <= 56) {
            if (b.pos >= b.data.len) return;
            const byte = b.data[b.pos];
            if (byte == 0xFF) {
                if (b.pos + 1 >= b.data.len) return;
                const next = b.data[b.pos + 1];
                if (next == 0xFF) {
                    b.pos += 1;
                    continue;
                }
                if (next != 0) return; // a marker ends the entropy-coded segment
                b.pos += 2;
            } else b.pos += 1;
            b.acc |= @as(u64, byte) << @intCast(56 - b.count);
            b.count += 8;
        }
    }

    /// Next Huffman symbol. Leaves at least 16 readable bits behind it.
    inline fn sym(b: *Bits, h: *const Huffman) Error!u8 {
        b.fill();
        const e = h.fast[@intCast(b.acc >> (64 - fast_bits))];
        if (e != 0) {
            b.skip(e >> 8);
            return @truncate(e);
        }
        return b.symSlow(h);
    }

    fn symSlow(b: *Bits, h: *const Huffman) Error!u8 {
        var len: u32 = fast_bits + 1;
        while (len <= 16) : (len += 1) {
            const code: i32 = @intCast(b.acc >> @intCast(64 - len));
            if (code <= h.maxcode[len]) {
                b.skip(len);
                return h.vals[@intCast((code + h.valoff[len]) & 255)];
            }
        }
        return error.InvalidImage;
    }

    inline fn skip(b: *Bits, n: u32) void {
        b.acc <<= @intCast(n);
        b.count -= @intCast(n);
    }

    /// `n` raw bits, 1 <= n <= 16.
    inline fn get(b: *Bits, n: u32) u32 {
        const v: u32 = @intCast(b.acc >> @intCast(64 - n));
        b.skip(n);
        return v;
    }

    inline fn bit(b: *Bits) bool {
        b.fill();
        return b.get(1) != 0;
    }
};

/// Sign-extends an `s`-bit magnitude-coded value (JPEG F.2.2.1).
inline fn extend(v: u32, s: u32) i32 {
    const half = @as(u32, 1) << @intCast(s - 1);
    return if (v < half) @as(i32, @intCast(v)) - @as(i32, @intCast(half * 2 - 1)) else @intCast(v);
}

// ───────────────────────────── inverse DCT ─────────────────────────────

// 13-bit fixed-point constants shared by the forward and inverse transforms.
const f0_298 = 2446;
const f0_390 = 3196;
const f0_541 = 4433;
const f0_765 = 6270;
const f0_899 = 7373;
const f1_175 = 9633;
const f1_306 = 10703;
const f1_501 = 12299;
const f1_847 = 15137;
const f1_961 = 16069;
const f2_053 = 16819;
const f2_562 = 20995;
const f3_072 = 25172;

/// One 8-point inverse DCT (libjpeg "islow"), outputs scaled by 2^13.
/// Wrapping arithmetic: hostile coefficients must not trap.
inline fn idct1d(v: [8]i32) [8]i32 {
    const z1 = (v[2] +% v[6]) *% f0_541;
    const t2 = z1 +% v[6] *% -f1_847;
    const t3 = z1 +% v[2] *% f0_765;
    const t0 = (v[0] +% v[4]) *% 8192;
    const t1 = (v[0] -% v[4]) *% 8192;
    const e0 = t0 +% t3;
    const e3 = t0 -% t3;
    const e1 = t1 +% t2;
    const e2 = t1 -% t2;

    const z5 = (v[7] +% v[3] +% v[5] +% v[1]) *% f1_175;
    const za = (v[7] +% v[1]) *% -f0_899;
    const zb = (v[5] +% v[3]) *% -f2_562;
    const zc = (v[7] +% v[3]) *% -f1_961 +% z5;
    const zd = (v[5] +% v[1]) *% -f0_390 +% z5;
    const o0 = v[7] *% f0_298 +% za +% zc;
    const o1 = v[5] *% f2_053 +% zb +% zd;
    const o2 = v[3] *% f3_072 +% zb +% zc;
    const o3 = v[1] *% f1_501 +% za +% zd;
    return .{ e0 +% o3, e1 +% o2, e2 +% o1, e3 +% o0, e3 -% o0, e2 -% o1, e1 -% o2, e0 -% o3 };
}

/// 4-point inverse DCT of the four lowest frequencies: the block at half size.
inline fn idct1d4(v: [4]i32) [4]i32 {
    const e0 = (v[0] +% v[2]) *% 8192;
    const e1 = (v[0] -% v[2]) *% 8192;
    const o0 = v[1] *% f1_306 +% v[3] *% f0_541;
    const o1 = v[1] *% f0_541 -% v[3] *% f1_306;
    return .{ e0 +% o0, e1 +% o1, e1 -% o1, e0 -% o0 };
}

inline fn idctN(comptime n: usize, v: [n]i32) [n]i32 {
    return switch (n) {
        8 => idct1d(v),
        4 => idct1d4(v),
        2 => .{ (v[0] +% v[1]) *% 8192, (v[0] -% v[1]) *% 8192 },
        else => .{v[0] *% 8192},
    };
}

/// Separable inverse DCT producing a `bw` x `bh` block (each 8, 4, 2 or 1)
/// from the lowest `bw` x `bh` frequencies: full size is libjpeg's "islow",
/// smaller sizes reconstruct the block already downscaled.
fn idct(comptime bw: usize, comptime bh: usize, in: *const [64]i32, out: [*]u8, stride: usize) void {
    var ws: [bh][bw]i32 = undefined;
    for (0..bw) |c| {
        var col: [bh]i32 = undefined;
        inline for (0..bh) |r| col[r] = in[r * 8 + c];
        if (bh == 8 and (col[1] | col[2] | col[3] | col[4] | col[5] | col[6] | col[7]) == 0) {
            inline for (0..bh) |r| ws[r][c] = col[0] *% 4;
            continue;
        }
        const o = idctN(bh, col);
        inline for (0..bh) |r| ws[r][c] = (o[r] +% 1024) >> 11;
    }
    for (0..bh) |r| {
        const o = idctN(bw, ws[r]);
        inline for (0..bw) |c| out[r * stride + c] = clamp8(((o[c] +% (1 << 17)) >> 18) +% 128);
    }
}

// ───────────────────────────── decoder ─────────────────────────────

const Component = struct {
    id: u8 = 0,
    h: u8 = 1,
    v: u8 = 1,
    tq: u8 = 0,
    td: u8 = 0,
    ta: u8 = 0,
    pred: i32 = 0,
    /// Block grid padded to whole MCUs, and the part of it covering the image
    /// (which is what a non-interleaved scan codes).
    blocks_w: usize = 0,
    blocks_h: usize = 0,
    real_bw: usize = 0,
    real_bh: usize = 0,
    /// IDCT output size for one block (each 8, 4, 2 or 1) and the upsampling
    /// factors still needed to reach the output resolution.
    bw: usize = 8,
    bh: usize = 8,
    uh: usize = 1,
    uv: usize = 1,
    /// Meaningful samples in `plane`; anything beyond is MCU padding.
    cw: usize = 0,
    ch: usize = 0,
    stride: usize = 0,
    plane: []u8 = &.{},
    coefs: []i16 = &.{},
};

const ScanKind = enum { baseline, dc_first, dc_refine, ac_first, ac_refine };

pub const Decoded = struct { image: Image, orientation: u8 };

/// Decodes to gray or RGB in the stored orientation; the caller applies
/// `orientation`. `max_denom` (1, 2, 4 or 8; other values round down) allows
/// the image to be decoded at 1/max_denom of its size straight from the DCT
/// coefficients, which is far cheaper than decoding and then shrinking.
pub fn decode(gpa: Allocator, bytes: []const u8, max_denom: u8) Error!Decoded {
    if (bytes.len < 4 or bytes[0] != 0xFF or bytes[1] != 0xD8) return error.InvalidImage;
    var d: Decoder = .{ .gpa = gpa, .walker = .{ .bytes = bytes, .pos = 2 }, .denom = if (max_denom >= 8) 8 else if (max_denom >= 4) 4 else if (max_denom >= 2) 2 else 1 };
    defer for (&d.comps) |*c| {
        gpa.free(c.plane);
        gpa.free(c.coefs);
    };
    var ended = false;
    while (d.walker.next()) |seg| switch (seg.marker) {
        0xD9 => {
            ended = true;
            break;
        },
        0xC0, 0xC1, 0xC2 => try d.frame(seg.data, seg.marker == 0xC2),
        0xC4 => try d.huffmanTables(seg.data),
        0xDB => try d.quantTables(seg.data),
        0xDD => d.restart_interval = if (seg.data.len >= 2) be16(seg.data, 0) else return error.InvalidImage,
        0xDA => try d.scan(seg.data),
        0xE0 => d.jfif = d.jfif or std.mem.startsWith(u8, seg.data, "JFIF\x00"),
        0xE1 => if (d.ncomp == 0) {
            d.orientation = exifOrientation(seg.data) orelse d.orientation;
        },
        0xEE => if (seg.data.len >= 12 and std.mem.startsWith(u8, seg.data, "Adobe")) {
            d.adobe_transform = seg.data[11];
        },
        else => if (isSof(seg.marker)) return error.Unsupported, // lossless, differential or arithmetic
    };
    // No end-of-image marker means the file was cut short, even if every scan
    // seen so far decoded.
    if (!ended or d.scans == 0) return error.InvalidImage;
    return .{ .image = try d.finish(), .orientation = d.orientation };
}

const Decoder = struct {
    gpa: Allocator,
    walker: Walker,
    denom: usize,
    width: usize = 0,
    height: usize = 0,
    out_w: usize = 0,
    out_h: usize = 0,
    ncomp: usize = 0,
    progressive: bool = false,
    comps: [3]Component = @splat(.{}),
    mcus_x: usize = 0,
    mcus_y: usize = 0,
    /// Quantisation tables in natural (row-major) order.
    qt: [4][64]u16 = @splat(@splat(0)),
    qt_defined: [4]bool = @splat(false),
    huff: [2][4]Huffman = @splat(@splat(.{})),
    restart_interval: usize = 0,
    orientation: u8 = 1,
    jfif: bool = false,
    adobe_transform: ?u8 = null,
    scans: u32 = 0,
    bits: Bits = .{ .data = &.{}, .pos = 0 },
    eobrun: u32 = 0,
    ss: u32 = 0,
    se: u32 = 63,
    al: u5 = 0,

    fn frame(d: *Decoder, seg: []const u8, progressive: bool) Error!void {
        if (d.ncomp != 0 or seg.len < 6) return error.InvalidImage;
        if (seg[0] != 8) return error.Unsupported; // 12-bit samples
        d.height = be16(seg, 1);
        d.width = be16(seg, 3);
        try image.checkDims(d.width, d.height);
        const n: usize = seg[5];
        if (n != 1 and n != 3) return error.Unsupported; // CMYK / YCCK and other oddities
        if (seg.len < 6 + 3 * n) return error.InvalidImage;
        var hmax: usize = 1;
        var vmax: usize = 1;
        for (d.comps[0..n], 0..) |*c, i| {
            const hv = seg[7 + 3 * i];
            c.* = .{ .id = seg[6 + 3 * i], .h = hv >> 4, .v = hv & 15, .tq = seg[8 + 3 * i] };
            if (n == 1) {
                // Sampling factors mean nothing for a single component.
                c.h = 1;
                c.v = 1;
            }
            if (c.h < 1 or c.h > 4 or c.v < 1 or c.v > 4 or c.tq > 3) return error.InvalidImage;
            hmax = @max(hmax, c.h);
            vmax = @max(vmax, c.v);
        }
        d.mcus_x = (d.width + 8 * hmax - 1) / (8 * hmax);
        d.mcus_y = (d.height + 8 * vmax - 1) / (8 * vmax);
        d.out_w = (d.width + d.denom - 1) / d.denom;
        d.out_h = (d.height + d.denom - 1) / d.denom;
        const base = 8 / d.denom;
        var total_blocks: usize = 0;
        for (d.comps[0..n]) |*c| {
            if (hmax % c.h != 0 or vmax % c.v != 0) return error.Unsupported; // fractional subsampling
            const rh = hmax / c.h;
            const rv = vmax / c.v;
            // When downscaling, a subsampled component gets a larger IDCT in
            // that direction instead of being shrunk and then upsampled again.
            c.bw = if (rh == 3) base else @min(8, base * rh);
            c.bh = if (rv == 3) base else @min(8, base * rv);
            c.uh = base * rh / c.bw;
            c.uv = base * rv / c.bh;
            c.blocks_w = d.mcus_x * c.h;
            c.blocks_h = d.mcus_y * c.v;
            c.real_bw = (d.width * c.h + hmax * 8 - 1) / (hmax * 8);
            c.real_bh = (d.height * c.v + vmax * 8 - 1) / (vmax * 8);
            c.cw = (d.width * c.h * c.bw + hmax * 8 - 1) / (hmax * 8);
            c.ch = (d.height * c.v * c.bh + vmax * 8 - 1) / (vmax * 8);
            c.stride = c.blocks_w * c.bw;
            total_blocks += c.blocks_w * c.blocks_h;
        }
        // Every block costs at least one bit of entropy-coded data, so a small
        // file cannot make us allocate for a huge frame.
        if (total_blocks > d.walker.bytes.len * 8) return error.InvalidImage;
        for (d.comps[0..n]) |*c| {
            if (progressive) {
                c.coefs = try d.gpa.alloc(i16, c.blocks_w * c.blocks_h * 64);
                @memset(c.coefs, 0);
            }
            c.plane = try d.gpa.alloc(u8, c.stride * c.blocks_h * c.bh);
            @memset(c.plane, 128);
        }
        d.progressive = progressive;
        d.ncomp = n;
    }

    fn quantTables(d: *Decoder, seg_in: []const u8) Error!void {
        var seg = seg_in;
        while (seg.len > 0) {
            const wide = seg[0] >> 4;
            const id = seg[0] & 15;
            const size: usize = if (wide == 0) 64 else 128;
            if (wide > 1 or id > 3 or seg.len < 1 + size) return error.InvalidImage;
            for (0..64) |k| d.qt[id][zigzag[k]] = @intCast(if (wide == 0) seg[1 + k] else be16(seg, 1 + 2 * k));
            d.qt_defined[id] = true;
            seg = seg[1 + size ..];
        }
    }

    fn huffmanTables(d: *Decoder, seg_in: []const u8) Error!void {
        var seg = seg_in;
        while (seg.len > 0) {
            if (seg.len < 17) return error.InvalidImage;
            const class = seg[0] >> 4;
            const id = seg[0] & 15;
            var total: usize = 0;
            for (seg[1..17]) |n| total += n;
            if (class > 1 or id > 3 or total > 256 or seg.len < 17 + total) return error.InvalidImage;
            try d.huff[class][id].build(seg[1..17], seg[17 .. 17 + total]);
            seg = seg[17 + total ..];
        }
    }

    fn scan(d: *Decoder, seg: []const u8) Error!void {
        if (d.ncomp == 0 or seg.len < 1) return error.InvalidImage;
        const n: usize = seg[0];
        if (n < 1 or n > d.ncomp or seg.len < 4 + 2 * n) return error.InvalidImage;
        var order: [3]usize = undefined;
        for (0..n) |i| {
            const index = for (d.comps[0..d.ncomp], 0..) |c, ci| {
                if (c.id == seg[1 + 2 * i]) break ci;
            } else return error.InvalidImage;
            const c = &d.comps[index];
            c.td = seg[2 + 2 * i] >> 4;
            c.ta = seg[2 + 2 * i] & 15;
            c.pred = 0;
            if (c.td > 3 or c.ta > 3 or !d.qt_defined[c.tq]) return error.InvalidImage;
            order[i] = index;
        }
        var kind: ScanKind = .baseline;
        if (d.progressive) {
            d.ss = seg[1 + 2 * n];
            d.se = seg[2 + 2 * n];
            const ah = seg[3 + 2 * n] >> 4;
            const al = seg[3 + 2 * n] & 15;
            if (d.ss > d.se or d.se > 63 or ah > 13 or al > 13) return error.InvalidImage;
            if (d.ss == 0 and d.se != 0) return error.InvalidImage;
            if (d.ss != 0 and n != 1) return error.InvalidImage;
            d.al = @intCast(al);
            kind = if (d.ss == 0) (if (ah == 0) .dc_first else .dc_refine) else if (ah == 0) .ac_first else .ac_refine;
        }
        for (order[0..n]) |ci| {
            const c = &d.comps[ci];
            if ((kind == .baseline or kind == .dc_first) and !d.huff[0][c.td].defined) return error.InvalidImage;
            if (kind != .dc_first and kind != .dc_refine and !d.huff[1][c.ta].defined) return error.InvalidImage;
        }
        d.scans += 1;
        if (d.scans > max_scans) return error.Unsupported;

        d.bits = .{ .data = d.walker.bytes, .pos = d.walker.pos };
        d.eobrun = 0;
        const first = &d.comps[order[0]];
        const cols = if (n == 1) first.real_bw else d.mcus_x;
        const rows = if (n == 1) first.real_bh else d.mcus_y;
        var until_restart = d.restart_interval;
        for (0..rows) |my| for (0..cols) |mx| {
            if (d.restart_interval != 0) {
                if (until_restart == 0) {
                    try d.restart(order[0..n]);
                    until_restart = d.restart_interval;
                }
                until_restart -= 1;
            }
            if (n == 1) {
                try d.block(kind, first, mx, my);
            } else for (order[0..n]) |ci| {
                const c = &d.comps[ci];
                for (0..c.v) |by| for (0..c.h) |bx| try d.block(kind, c, mx * c.h + bx, my * c.v + by);
            }
            if (d.bits.count < 0) return error.InvalidImage; // ran off the end of the data
        };
        d.walker.pos = d.bits.pos;
    }

    /// Byte-aligns, consumes the expected RSTn marker and resets predictions.
    fn restart(d: *Decoder, order: []const usize) Error!void {
        const data = d.bits.data;
        var p = d.bits.pos;
        while (p + 1 < data.len and !(data[p] == 0xFF and data[p + 1] != 0 and data[p + 1] != 0xFF)) p += 1;
        if (p + 1 >= data.len or data[p + 1] < 0xD0 or data[p + 1] > 0xD7) return error.InvalidImage;
        d.bits = .{ .data = data, .pos = p + 2 };
        d.eobrun = 0;
        for (order) |ci| d.comps[ci].pred = 0;
    }

    inline fn block(d: *Decoder, kind: ScanKind, c: *Component, bx: usize, by: usize) Error!void {
        if (kind == .baseline) return d.baselineBlock(c, bx, by);
        const coef = c.coefs[(by * c.blocks_w + bx) * 64 ..][0..64];
        switch (kind) {
            .dc_first => {
                const t = try d.bits.sym(&d.huff[0][c.td]);
                if (t > 15) return error.InvalidImage;
                if (t != 0) c.pred +%= extend(d.bits.get(t), t);
                coef[0] = @truncate(c.pred << d.al);
            },
            .dc_refine => if (d.bits.bit()) {
                coef[0] |= @as(i16, 1) << @intCast(d.al);
            },
            .ac_first => try d.acFirst(c, coef),
            else => try d.acRefine(c, coef),
        }
    }

    /// Decodes one sequential block and writes its pixels straight into the
    /// component plane; baseline needs no coefficient storage.
    fn baselineBlock(d: *Decoder, c: *Component, bx: usize, by: usize) Error!void {
        const b = &d.bits;
        const q = &d.qt[c.tq];
        var blk: [64]i32 = @splat(0);
        const t = try b.sym(&d.huff[0][c.td]);
        if (t > 15) return error.InvalidImage;
        if (t != 0) c.pred +%= extend(b.get(t), t);
        blk[0] = c.pred *% q[0];
        const ac = &d.huff[1][c.ta];
        var k: u32 = 1;
        var last: u32 = 0;
        while (k < 64) {
            const rs = try b.sym(ac);
            const s = rs & 15;
            if (s == 0) {
                if (rs != 0xF0) break;
                k += 16;
                continue;
            }
            k += rs >> 4;
            if (k > 63) return error.InvalidImage;
            const z = zigzag[k];
            blk[z] = extend(b.get(s), s) *% q[z];
            last = k;
            k += 1;
        }
        emit(c, &blk, bx, by, last == 0);
    }

    fn acFirst(d: *Decoder, c: *Component, coef: *[64]i16) Error!void {
        if (d.eobrun > 0) {
            d.eobrun -= 1;
            return;
        }
        const b = &d.bits;
        const ac = &d.huff[1][c.ta];
        var k = d.ss;
        while (k <= d.se) {
            const rs = try b.sym(ac);
            const r = rs >> 4;
            const s = rs & 15;
            if (s == 0) {
                if (r < 15) {
                    d.eobrun = (@as(u32, 1) << @intCast(r)) - 1;
                    if (r != 0) d.eobrun += b.get(r);
                    break;
                }
                k += 16;
            } else {
                k += r;
                if (k > 63) return error.InvalidImage;
                coef[zigzag[k]] = @truncate(extend(b.get(s), s) << d.al);
                k += 1;
            }
        }
    }

    fn acRefine(d: *Decoder, c: *Component, coef: *[64]i16) Error!void {
        const b = &d.bits;
        const ac = &d.huff[1][c.ta];
        const p1 = @as(i16, 1) << @intCast(d.al);
        const m1 = -p1;
        var k = d.ss;
        if (d.eobrun == 0) {
            while (k <= d.se) : (k += 1) {
                const rs = try b.sym(ac);
                var r: i32 = rs >> 4;
                var value: i16 = 0;
                if (rs & 15 != 0) {
                    if (rs & 15 != 1) return error.InvalidImage;
                    value = if (b.get(1) != 0) p1 else m1;
                } else if (r != 15) {
                    d.eobrun = @as(u32, 1) << @intCast(r);
                    if (r != 0) d.eobrun += b.get(@intCast(r));
                    break;
                }
                // Skip `r` still-zero coefficients, refining the nonzero ones passed on the way.
                while (k <= d.se) : (k += 1) {
                    const p = &coef[zigzag[k]];
                    if (p.* != 0) {
                        refine(b, p, p1, m1);
                    } else {
                        r -= 1;
                        if (r < 0) break;
                    }
                }
                if (value != 0 and k <= d.se) coef[zigzag[k]] = value;
            }
        }
        if (d.eobrun > 0) {
            while (k <= d.se) : (k += 1) {
                const p = &coef[zigzag[k]];
                if (p.* != 0) refine(b, p, p1, m1);
            }
            d.eobrun -= 1;
        }
    }

    inline fn refine(b: *Bits, p: *i16, p1: i16, m1: i16) void {
        if (b.bit() and (p.* & p1) == 0) p.* +%= if (p.* >= 0) p1 else m1;
    }

    /// Inverse-transforms one dequantised block into its place in the plane.
    inline fn emit(c: *const Component, blk: *const [64]i32, bx: usize, by: usize, dc_only: bool) void {
        const out = c.plane[by * c.bh * c.stride + bx * c.bw ..];
        if (dc_only) {
            const v = clamp8(((blk[0] +% 4) >> 3) +% 128);
            for (0..c.bh) |r| @memset(out[r * c.stride ..][0..c.bw], v);
        } else switch (@as(u8, @ctz(c.bw)) * 4 + @ctz(c.bh)) {
            inline 0...15 => |shape| idct(1 << (shape / 4), 1 << (shape % 4), blk, out.ptr, c.stride),
            else => unreachable,
        }
    }

    /// Runs the IDCT for progressive files, then upsamples and colour-converts.
    fn finish(d: *Decoder) Error!Image {
        if (d.progressive) for (d.comps[0..d.ncomp]) |*c| {
            const q = &d.qt[c.tq];
            for (0..c.blocks_h) |by| for (0..c.blocks_w) |bx| {
                const coef = c.coefs[(by * c.blocks_w + bx) * 64 ..][0..64];
                var blk: [64]i32 = undefined;
                for (&blk, coef, q) |*o, v, qv| o.* = @as(i32, v) *% qv;
                emit(c, &blk, bx, by, false);
            };
        };
        const w = d.out_w;
        const h = d.out_h;
        const nch: usize = if (d.ncomp == 1) 1 else 3;
        var row_len: usize = w;
        for (d.comps[0..d.ncomp]) |c| row_len = @max(row_len, c.cw * c.uh);
        const scratch = try d.gpa.alloc(u8, row_len * 3);
        defer d.gpa.free(scratch);
        const pixels = try d.gpa.alloc(u8, w * h * nch);
        const ids = [3]u8{ d.comps[0].id, d.comps[1].id, d.comps[2].id };
        const is_rgb = if (d.adobe_transform) |t| t == 0 else !d.jfif and std.mem.eql(u8, &ids, "RGB");
        for (0..h) |y| {
            var rows: [3][]const u8 = undefined;
            for (d.comps[0..d.ncomp], 0..) |*c, i| {
                rows[i] = if (c.uh == 1 and c.uv == 1) c.plane[y * c.stride ..][0..w] else blk: {
                    const buf = scratch[i * row_len ..][0 .. c.cw * c.uh];
                    upsampleRow(c, y, buf);
                    break :blk buf[0..w];
                };
            }
            const dst = pixels[y * w * nch ..][0 .. w * nch];
            if (nch == 1) {
                @memcpy(dst, rows[0]);
            } else if (is_rgb) {
                for (0..w) |x| dst[x * 3 ..][0..3].* = .{ rows[0][x], rows[1][x], rows[2][x] };
            } else yccToRgb(dst, rows[0], rows[1], rows[2]);
        }
        return .{ .width = @intCast(w), .height = @intCast(h), .channels = @intCast(nch), .pixels = pixels };
    }
};

/// One output row of an upsampled component: libjpeg's triangle ("fancy")
/// filters for 2x factors, sample replication for anything else.
fn upsampleRow(c: *const Component, y: usize, out: []u8) void {
    const ny = @min(y / c.uv, c.ch - 1);
    const near = c.plane[ny * c.stride ..][0..c.cw];
    if (c.uv != 2 or c.uh > 2) {
        if (c.uh == 2) {
            var prev: u32 = near[0];
            var cur: u32 = near[0];
            for (0..c.cw) |i| {
                const next: u32 = if (i + 1 < c.cw) near[i + 1] else cur;
                out[2 * i] = @intCast((3 * cur + prev + 1) >> 2);
                out[2 * i + 1] = @intCast((3 * cur + next + 2) >> 2);
                prev = cur;
                cur = next;
            }
        } else for (out, 0..) |*o, x| {
            o.* = near[x / c.uh];
        }
        return;
    }
    // Vertical 2x: blend with the row above (even output rows) or below (odd).
    const fy = if (y & 1 == 0) ny -| 1 else @min(ny + 1, c.ch - 1);
    const far = c.plane[fy * c.stride ..][0..c.cw];
    if (c.uh == 1) {
        const bias: u32 = if (y & 1 == 0) 1 else 2;
        for (out, near, far) |*o, n, f| o.* = @intCast((3 * @as(u32, n) + f + bias) >> 2);
        return;
    }
    var prev: u32 = 3 * @as(u32, near[0]) + far[0];
    var cur = prev;
    for (0..c.cw) |i| {
        const next: u32 = if (i + 1 < c.cw) 3 * @as(u32, near[i + 1]) + far[i + 1] else cur;
        out[2 * i] = @intCast((3 * cur + prev + 8) >> 4);
        out[2 * i + 1] = @intCast((3 * cur + next + 7) >> 4);
        prev = cur;
        cur = next;
    }
}

fn yccToRgb(dst: []u8, y_row: []const u8, cb_row: []const u8, cr_row: []const u8) void {
    for (y_row, cb_row, cr_row, 0..) |yv, cbv, crv, x| {
        const yy: i32 = yv;
        const cb = @as(i32, cbv) - 128;
        const cr = @as(i32, crv) - 128;
        dst[x * 3 ..][0..3].* = .{
            clamp8(yy + ((91881 * cr + 32768) >> 16)),
            clamp8(yy + ((-22554 * cb - 46802 * cr + 32768) >> 16)),
            clamp8(yy + ((116130 * cb + 32768) >> 16)),
        };
    }
}

// ───────────────────────────── encoder ─────────────────────────────

const std_luma_q = [64]u8{
    16, 11, 10, 16, 24,  40,  51,  61,  12, 12, 14, 19, 26,  58,  60,  55,
    14, 13, 16, 24, 40,  57,  69,  56,  14, 17, 22, 29, 51,  87,  80,  62,
    18, 22, 37, 56, 68,  109, 103, 77,  24, 35, 55, 64, 81,  104, 113, 92,
    49, 64, 78, 87, 103, 121, 120, 101, 72, 92, 95, 98, 112, 100, 103, 99,
};
const std_chroma_q = [64]u8{
    17, 18, 24, 47, 99, 99, 99, 99, 18, 21, 26, 66, 99, 99, 99, 99,
    24, 26, 56, 99, 99, 99, 99, 99, 47, 66, 99, 99, 99, 99, 99, 99,
    99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99,
    99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99,
};

// The standard Huffman tables of JPEG Annex K.3.
const dc_vals = [12]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11 };
const dc_luma_bits = [16]u8{ 0, 1, 5, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0 };
const dc_chroma_bits = [16]u8{ 0, 3, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0 };
const ac_luma_bits = [16]u8{ 0, 2, 1, 3, 3, 2, 4, 3, 5, 5, 4, 4, 0, 0, 1, 0x7d };
const ac_luma_vals = [162]u8{
    0x01, 0x02, 0x03, 0x00, 0x04, 0x11, 0x05, 0x12, 0x21, 0x31, 0x41, 0x06, 0x13, 0x51, 0x61, 0x07, 0x22, 0x71,
    0x14, 0x32, 0x81, 0x91, 0xa1, 0x08, 0x23, 0x42, 0xb1, 0xc1, 0x15, 0x52, 0xd1, 0xf0, 0x24, 0x33, 0x62, 0x72,
    0x82, 0x09, 0x0a, 0x16, 0x17, 0x18, 0x19, 0x1a, 0x25, 0x26, 0x27, 0x28, 0x29, 0x2a, 0x34, 0x35, 0x36, 0x37,
    0x38, 0x39, 0x3a, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x49, 0x4a, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59,
    0x5a, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69, 0x6a, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7a, 0x83,
    0x84, 0x85, 0x86, 0x87, 0x88, 0x89, 0x8a, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9a, 0xa2, 0xa3,
    0xa4, 0xa5, 0xa6, 0xa7, 0xa8, 0xa9, 0xaa, 0xb2, 0xb3, 0xb4, 0xb5, 0xb6, 0xb7, 0xb8, 0xb9, 0xba, 0xc2, 0xc3,
    0xc4, 0xc5, 0xc6, 0xc7, 0xc8, 0xc9, 0xca, 0xd2, 0xd3, 0xd4, 0xd5, 0xd6, 0xd7, 0xd8, 0xd9, 0xda, 0xe1, 0xe2,
    0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9, 0xea, 0xf1, 0xf2, 0xf3, 0xf4, 0xf5, 0xf6, 0xf7, 0xf8, 0xf9, 0xfa,
};
const ac_chroma_bits = [16]u8{ 0, 2, 1, 2, 4, 4, 3, 4, 7, 5, 4, 4, 0, 1, 2, 0x77 };
const ac_chroma_vals = [162]u8{
    0x00, 0x01, 0x02, 0x03, 0x11, 0x04, 0x05, 0x21, 0x31, 0x06, 0x12, 0x41, 0x51, 0x07, 0x61, 0x71, 0x13, 0x22,
    0x32, 0x81, 0x08, 0x14, 0x42, 0x91, 0xa1, 0xb1, 0xc1, 0x09, 0x23, 0x33, 0x52, 0xf0, 0x15, 0x62, 0x72, 0xd1,
    0x0a, 0x16, 0x24, 0x34, 0xe1, 0x25, 0xf1, 0x17, 0x18, 0x19, 0x1a, 0x26, 0x27, 0x28, 0x29, 0x2a, 0x35, 0x36,
    0x37, 0x38, 0x39, 0x3a, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x49, 0x4a, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58,
    0x59, 0x5a, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69, 0x6a, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7a,
    0x82, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89, 0x8a, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9a,
    0xa2, 0xa3, 0xa4, 0xa5, 0xa6, 0xa7, 0xa8, 0xa9, 0xaa, 0xb2, 0xb3, 0xb4, 0xb5, 0xb6, 0xb7, 0xb8, 0xb9, 0xba,
    0xc2, 0xc3, 0xc4, 0xc5, 0xc6, 0xc7, 0xc8, 0xc9, 0xca, 0xd2, 0xd3, 0xd4, 0xd5, 0xd6, 0xd7, 0xd8, 0xd9, 0xda,
    0xe2, 0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9, 0xea, 0xf2, 0xf3, 0xf4, 0xf5, 0xf6, 0xf7, 0xf8, 0xf9, 0xfa,
};

const Codes = struct { code: [256]u16, size: [256]u8 };

fn buildCodes(comptime bits: [16]u8, comptime vals: []const u8) Codes {
    @setEvalBranchQuota(20_000);
    var t: Codes = .{ .code = @splat(0), .size = @splat(0) };
    var code: u32 = 0;
    var k: usize = 0;
    for (bits, 1..) |n, len| {
        for (0..n) |_| {
            t.code[vals[k]] = @intCast(code);
            t.size[vals[k]] = len;
            code += 1;
            k += 1;
        }
        code <<= 1;
    }
    return t;
}

const dc_luma_codes = buildCodes(dc_luma_bits, &dc_vals);
const dc_chroma_codes = buildCodes(dc_chroma_bits, &dc_vals);
const ac_luma_codes = buildCodes(ac_luma_bits, &ac_luma_vals);
const ac_chroma_codes = buildCodes(ac_chroma_bits, &ac_chroma_vals);

/// One forward 8-point DCT (libjpeg "islow"): the two even outputs unscaled
/// in slots 0 and 4, the rest scaled by 2^13.
inline fn fdct1d(d: [8]i32) [8]i32 {
    const t0 = d[0] + d[7];
    const t7 = d[0] - d[7];
    const t1 = d[1] + d[6];
    const t6 = d[1] - d[6];
    const t2 = d[2] + d[5];
    const t5 = d[2] - d[5];
    const t3 = d[3] + d[4];
    const t4 = d[3] - d[4];
    const e0 = t0 + t3;
    const e3 = t0 - t3;
    const e1 = t1 + t2;
    const e2 = t1 - t2;
    const z1 = (e2 + e3) * f0_541;
    const z5 = (t4 + t6 + t5 + t7) * f1_175;
    const za = (t4 + t7) * -f0_899;
    const zb = (t5 + t6) * -f2_562;
    const zc = (t4 + t6) * -f1_961 + z5;
    const zd = (t5 + t7) * -f0_390 + z5;
    return .{
        e0 + e1, t7 * f1_501 + za + zd, z1 + e3 * f0_765,  t6 * f3_072 + zb + zc,
        e0 - e1, t5 * f2_053 + zb + zd, z1 + e2 * -f1_847, t4 * f0_298 + za + zc,
    };
}

/// In-place 8x8 forward DCT; the result is scaled up by 8.
fn fdct(blk: *[64]i32) void {
    for (0..8) |r| {
        const row = blk[r * 8 ..][0..8];
        const o = fdct1d(row.*);
        inline for (0..8) |c| row[c] = if (c & 3 == 0) o[c] * 4 else (o[c] + 1024) >> 11;
    }
    for (0..8) |c| {
        const o = fdct1d(.{ blk[c], blk[c + 8], blk[c + 16], blk[c + 24], blk[c + 32], blk[c + 40], blk[c + 48], blk[c + 56] });
        inline for (0..8) |r| blk[r * 8 + c] = if (r & 3 == 0) (o[r] + 2) >> 2 else (o[r] + (1 << 14)) >> 15;
    }
}

const BitWriter = struct {
    out: *std.ArrayList(u8),
    acc: u64 = 0,
    n: u32 = 0,

    /// Appends up to 32 bits. The caller has reserved output capacity.
    inline fn put(w: *BitWriter, code: u32, size: u32) void {
        w.acc = (w.acc << @intCast(size)) | code;
        w.n += size;
        while (w.n >= 8) {
            w.n -= 8;
            const byte: u8 = @truncate(w.acc >> @intCast(w.n));
            w.out.appendAssumeCapacity(byte);
            if (byte == 0xFF) w.out.appendAssumeCapacity(0);
        }
    }
};

const Channel = struct { plane: []const u8, stride: usize, recip: [64]f32, dc: *const Codes, ac: *const Codes, pred: i32 = 0 };

/// Transforms, quantises and entropy-codes the 8x8 block at (x0, y0).
fn encodeBlock(w: *BitWriter, ch: *Channel, x0: usize, y0: usize) void {
    var blk: [64]i32 = undefined;
    for (0..8) |r| {
        const src = ch.plane[(y0 + r) * ch.stride + x0 ..][0..8];
        inline for (0..8) |c| blk[r * 8 + c] = @as(i32, src[c]) - 128;
    }
    fdct(&blk);
    var zz: [64]i32 = undefined;
    for (&zz, zigzag, ch.recip) |*o, z, recip| {
        const v = @as(f32, @floatFromInt(blk[z])) * recip;
        o.* = std.math.clamp(@as(i32, @intFromFloat(v + std.math.copysign(@as(f32, 0.5), v))), -1023, 1023);
    }
    const diff = zz[0] - ch.pred;
    ch.pred = zz[0];
    putValue(w, ch.dc, 0, diff);
    var run: u32 = 0;
    for (zz[1..]) |v| {
        if (v == 0) {
            run += 1;
            continue;
        }
        while (run > 15) : (run -= 16) w.put(ch.ac.code[0xF0], ch.ac.size[0xF0]);
        putValue(w, ch.ac, run << 4, v);
        run = 0;
    }
    if (run > 0) w.put(ch.ac.code[0], ch.ac.size[0]);
}

/// Emits the Huffman code for `prefix | bit_length(v)` followed by v's bits.
inline fn putValue(w: *BitWriter, codes: *const Codes, prefix: u32, v: i32) void {
    const nbits: u32 = 32 - @clz(@abs(v));
    const symbol = prefix | nbits;
    const raw: u32 = @bitCast(if (v < 0) v - 1 else v);
    w.put((@as(u32, codes.code[symbol]) << @intCast(nbits)) | (raw & ((@as(u32, 1) << @intCast(nbits)) - 1)), codes.size[symbol] + nbits);
}

fn scaledQuant(base: [64]u8, quality: u8) [64]u8 {
    const q: u32 = std.math.clamp(quality, 1, 100);
    const scale = if (q < 50) 5000 / q else 200 - 2 * q;
    var out: [64]u8 = undefined;
    for (&out, base) |*o, b| o.* = @intCast(std.math.clamp((b * scale + 50) / 100, 1, 255));
    return out;
}

fn putSegment(out: *std.ArrayList(u8), gpa: Allocator, marker: u8, parts: []const []const u8) Error!void {
    var len: usize = 2;
    for (parts) |p| len += p.len;
    try out.appendSlice(gpa, &.{ 0xFF, marker, @intCast(len >> 8), @intCast(len & 255) });
    for (parts) |p| try out.appendSlice(gpa, p);
}

/// Baseline JPEG: one channel stays grayscale, colour becomes YCbCr 4:2:0 and
/// alpha is flattened onto white. When `icc_from` is a JPEG, its ICC profile
/// is carried over so wide-gamut photos keep their colours.
pub fn encode(gpa: Allocator, img: Image, quality: u8, icc_from: ?[]const u8) Error![]u8 {
    const w: usize = img.width;
    const h: usize = img.height;
    const nch: usize = img.channels;
    if (w == 0 or h == 0 or w > 65535 or h > 65535 or (nch != 1 and nch != 3 and nch != 4) or img.pixels.len < w * h * nch) return error.InvalidImage;
    const color = nch != 1;
    const mcu: usize = if (color) 16 else 8;
    const pw = std.mem.alignForward(usize, w, mcu);
    const ph = std.mem.alignForward(usize, h, mcu);
    const cw = pw / 2;
    const y_size = pw * ph;
    const planes = try gpa.alloc(u8, if (color) y_size + 2 * (y_size / 4) + 2 * pw else y_size);
    defer gpa.free(planes);
    const cb_plane = planes[y_size..][0 .. y_size / 4 * @intFromBool(color)];
    const cr_plane = planes[y_size + cb_plane.len ..][0..cb_plane.len];
    const sums = try gpa.alloc(u16, if (color) pw else 0);
    defer gpa.free(sums);

    // Colour conversion with edge replication out to whole MCUs; chroma is
    // box-averaged over each 2x2 block.
    for (0..ph) |y| {
        const src = img.pixels[@min(y, h - 1) * w * nch ..][0 .. w * nch];
        const y_row = planes[y * pw ..][0..pw];
        if (!color) {
            @memcpy(y_row[0..w], src);
            @memset(y_row[w..], src[w - 1]);
            continue;
        }
        const cb_row = planes[planes.len - 2 * pw ..][0..pw];
        const cr_row = planes[planes.len - pw ..][0..pw];
        for (0..w) |x| {
            var r: i32 = src[x * nch];
            var g: i32 = src[x * nch + 1];
            var b: i32 = src[x * nch + 2];
            if (nch == 4) {
                const a: i32 = src[x * 4 + 3];
                const white = 255 * (255 - a) + 127;
                r = @divTrunc(r * a + white, 255);
                g = @divTrunc(g * a + white, 255);
                b = @divTrunc(b * a + white, 255);
            }
            y_row[x] = @intCast((19595 * r + 38470 * g + 7471 * b + 32768) >> 16);
            cb_row[x] = @intCast((-11059 * r - 21709 * g + 32768 * b + (128 << 16) + 32767) >> 16);
            cr_row[x] = @intCast((32768 * r - 27439 * g - 5329 * b + (128 << 16) + 32767) >> 16);
        }
        @memset(y_row[w..], y_row[w - 1]);
        @memset(cb_row[w..], cb_row[w - 1]);
        @memset(cr_row[w..], cr_row[w - 1]);
        const first = y & 1 == 0;
        for (0..cw) |x| {
            const cb = @as(u16, cb_row[2 * x]) + cb_row[2 * x + 1];
            const cr = @as(u16, cr_row[2 * x]) + cr_row[2 * x + 1];
            if (first) {
                sums[2 * x] = cb;
                sums[2 * x + 1] = cr;
            } else {
                cb_plane[(y / 2) * cw + x] = @intCast((sums[2 * x] + cb + 2) >> 2);
                cr_plane[(y / 2) * cw + x] = @intCast((sums[2 * x + 1] + cr + 2) >> 2);
            }
        }
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, 1024 + w * h / 4);
    try out.appendSlice(gpa, &.{ 0xFF, 0xD8 });
    try putSegment(&out, gpa, 0xE0, &.{"JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00"});
    if (icc_from) |source| {
        var walker: Walker = .{ .bytes = source, .pos = @min(2, source.len) };
        while (walker.next()) |seg| {
            if (seg.marker == 0xDA or seg.marker == 0xD9) break;
            if (seg.marker == 0xE2 and std.mem.startsWith(u8, seg.data, "ICC_PROFILE\x00")) try putSegment(&out, gpa, 0xE2, &.{seg.data});
        }
    }
    const tables = [2][64]u8{ scaledQuant(std_luma_q, quality), scaledQuant(std_chroma_q, quality) };
    var channels: [3]Channel = undefined;
    for (0..if (color) 3 else 1) |i| {
        const t = @min(i, 1);
        channels[i] = .{
            .plane = if (i == 0) planes[0..y_size] else if (i == 1) cb_plane else cr_plane,
            .stride = if (i == 0) pw else cw,
            .recip = undefined,
            .dc = if (t == 0) &dc_luma_codes else &dc_chroma_codes,
            .ac = if (t == 0) &ac_luma_codes else &ac_chroma_codes,
        };
        for (&channels[i].recip, zigzag) |*r, z| r.* = 1.0 / (8.0 * @as(f32, @floatFromInt(tables[t][z])));
    }
    for (tables[0..if (color) 2 else 1], 0..) |table, id| {
        var zz: [64]u8 = undefined;
        for (&zz, zigzag) |*o, z| o.* = table[z];
        try putSegment(&out, gpa, 0xDB, &.{ &.{@intCast(id)}, &zz });
    }
    const size = [4]u8{ @intCast(h >> 8), @intCast(h & 255), @intCast(w >> 8), @intCast(w & 255) };
    if (color) {
        try putSegment(&out, gpa, 0xC0, &.{ &.{8}, &size, &.{ 3, 1, 0x22, 0, 2, 0x11, 1, 3, 0x11, 1 } });
    } else try putSegment(&out, gpa, 0xC0, &.{ &.{8}, &size, &.{ 1, 1, 0x11, 0 } });
    try putSegment(&out, gpa, 0xC4, &.{ &.{0x00}, &dc_luma_bits, &dc_vals });
    try putSegment(&out, gpa, 0xC4, &.{ &.{0x10}, &ac_luma_bits, &ac_luma_vals });
    if (color) {
        try putSegment(&out, gpa, 0xC4, &.{ &.{0x01}, &dc_chroma_bits, &dc_vals });
        try putSegment(&out, gpa, 0xC4, &.{ &.{0x11}, &ac_chroma_bits, &ac_chroma_vals });
        try putSegment(&out, gpa, 0xDA, &.{&.{ 3, 1, 0x00, 2, 0x11, 3, 0x11, 0, 63, 0 }});
    } else try putSegment(&out, gpa, 0xDA, &.{&.{ 1, 1, 0x00, 0, 63, 0 }});

    var bw: BitWriter = .{ .out = &out };
    var my: usize = 0;
    while (my < ph) : (my += mcu) {
        var mx: usize = 0;
        while (mx < pw) : (mx += mcu) {
            // Worst case is under 32 bits per coefficient, doubled by byte stuffing.
            try out.ensureUnusedCapacity(gpa, 6 * 64 * 8 + 16);
            if (color) {
                inline for (.{ 0, 8 }) |dy| inline for (.{ 0, 8 }) |dx| encodeBlock(&bw, &channels[0], mx + dx, my + dy);
                encodeBlock(&bw, &channels[1], mx / 2, my / 2);
                encodeBlock(&bw, &channels[2], mx / 2, my / 2);
            } else encodeBlock(&bw, &channels[0], mx, my);
        }
    }
    bw.put(0x7F, 7); // pad the final byte with one bits
    try out.appendSlice(gpa, &.{ 0xFF, 0xD9 });
    return out.toOwnedSlice(gpa);
}
