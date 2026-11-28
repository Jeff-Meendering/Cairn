//! PNG: decoder for every colour type and bit depth (16-bit is reduced to 8),
//! palettes, tRNS and Adam7, and an 8-bit gray / RGB / RGBA encoder.
//!
//! Inflate is implemented here rather than taken from `std.compress.flate`:
//! decoding straight into the exactly-sized scanline buffer is faster, and
//! the 0.16 std decompressor can hit a safety check on truncated streams.
const std = @import("std");
const Allocator = std.mem.Allocator;
const flate = std.compress.flate;
const image = @import("image.zig");
const Image = image.Image;
const Error = image.Error;

const signature = "\x89PNG\r\n\x1a\n";

fn be32(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .big);
}

pub fn isPng(bytes: []const u8) bool {
    return std.mem.startsWith(u8, bytes, signature);
}

/// Width and height from the IHDR chunk.
pub fn probe(bytes: []const u8) ?[2]u32 {
    if (bytes.len < 33 or !isPng(bytes) or be32(bytes, 8) != 13 or !std.mem.eql(u8, bytes[12..16], "IHDR")) return null;
    return .{ be32(bytes, 16), be32(bytes, 20) };
}

// ───────────────────────────── inflate ─────────────────────────────

const HuffTable = struct {
    /// `(length << 9) | symbol` indexed by the next 9 stream bits; 0 = longer code.
    fast: [512]u16,
    counts: [16]u16,
    symbols: [288]u16,

    fn build(t: *HuffTable, lens: []const u8) Error!void {
        @memset(&t.fast, 0);
        t.counts = @splat(0);
        for (lens) |l| t.counts[l] += 1;
        t.counts[0] = 0;
        var offs: [16]u16 = undefined;
        var left: i32 = 1;
        var total: u16 = 0;
        for (1..16) |l| {
            left = left * 2 - t.counts[l];
            if (left < 0) return error.InvalidImage; // oversubscribed
            offs[l] = total;
            total += t.counts[l];
        }
        for (lens, 0..) |l, s| if (l != 0) {
            t.symbols[offs[l]] = @intCast(s);
            offs[l] += 1;
        };
        var code: u32 = 0;
        var k: usize = 0;
        for (1..10) |l| {
            for (0..t.counts[l]) |_| {
                var i: usize = @bitReverse(@as(u16, @intCast(code))) >> @intCast(16 - l);
                while (i < 512) : (i += @as(usize, 1) << @intCast(l)) t.fast[i] = @intCast((l << 9) | t.symbols[k]);
                code += 1;
                k += 1;
            }
            code <<= 1;
        }
    }

    inline fn decode(t: *const HuffTable, s: *Inflate) Error!u32 {
        const e = t.fast[@intCast(s.acc & 511)];
        if (e == 0) return t.decodeSlow(s);
        s.drop(e >> 9);
        return e & 511;
    }

    /// Canonical decode one bit at a time, for codes longer than 9 bits.
    fn decodeSlow(t: *const HuffTable, s: *Inflate) Error!u32 {
        var code: i32 = 0;
        var first: i32 = 0;
        var index: i32 = 0;
        for (1..16) |l| {
            code |= @intCast((s.acc >> @intCast(l - 1)) & 1);
            const count: i32 = t.counts[l];
            if (code - count < first) {
                s.drop(@intCast(l));
                return t.symbols[@intCast(index + (code - first))];
            }
            index += count;
            first = (first + count) << 1;
            code <<= 1;
        }
        return error.InvalidImage;
    }
};

const len_base = [29]u16{ 3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258 };
const len_extra = [29]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0 };
const dist_base = [30]u16{ 1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577 };
const dist_extra = [30]u8{ 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13 };
const clen_order = [19]u8{ 16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15 };

/// LSB-first bit reader. Reading past the end yields zeros and drives
/// `count` negative, which every loop checks before trusting what it read.
const Inflate = struct {
    src: []const u8,
    pos: usize,
    acc: u64 = 0,
    count: i32 = 0,

    fn refill(s: *Inflate) void {
        if (s.count < 0) return;
        if (s.src.len - s.pos >= 8) {
            s.acc |= std.mem.readInt(u64, s.src[s.pos..][0..8], .little) << @intCast(s.count);
            s.pos += @intCast((63 - s.count) >> 3);
            s.count |= 56;
        } else while (s.count <= 56 and s.pos < s.src.len) {
            s.acc |= @as(u64, s.src[s.pos]) << @intCast(s.count);
            s.pos += 1;
            s.count += 8;
        }
    }

    inline fn drop(s: *Inflate, n: u32) void {
        s.acc >>= @intCast(n);
        s.count -= @intCast(n);
    }

    inline fn bits(s: *Inflate, n: u32) u32 {
        const v: u32 = @intCast(s.acc & ((@as(u64, 1) << @intCast(n)) - 1));
        s.drop(n);
        return v;
    }

    fn dynamicTables(s: *Inflate, lit: *HuffTable, dist: *HuffTable) Error!void {
        s.refill();
        const hlit = s.bits(5) + 257;
        const hdist = s.bits(5) + 1;
        const hclen = s.bits(4) + 4;
        if (hlit > 286 or hdist > 30) return error.InvalidImage;
        var clens: [19]u8 = @splat(0);
        for (clen_order[0..hclen]) |slot| {
            s.refill();
            clens[slot] = @intCast(s.bits(3));
        }
        try lit.build(&clens); // borrowed as the code-length table for now
        var lens: [286 + 30]u8 = undefined;
        var n: usize = 0;
        while (n < hlit + hdist) {
            s.refill();
            const sym = try lit.decode(s);
            var fill: u8 = 0;
            const repeat: usize = switch (sym) {
                0...15 => blk: {
                    fill = @intCast(sym);
                    break :blk 1;
                },
                16 => blk: {
                    if (n == 0) return error.InvalidImage;
                    fill = lens[n - 1];
                    break :blk 3 + s.bits(2);
                },
                17 => 3 + s.bits(3),
                else => 11 + s.bits(7),
            };
            if (s.count < 0 or n + repeat > hlit + hdist) return error.InvalidImage;
            @memset(lens[n..][0..repeat], fill);
            n += repeat;
        }
        if (lens[256] == 0) return error.InvalidImage; // no end-of-block code
        try lit.build(lens[0..hlit]);
        try dist.build(lens[hlit..][0..hdist]);
    }

    /// Decodes one block's symbols. Returns once the block ends or `dst` is full.
    fn block(s: *Inflate, lit: *const HuffTable, dist: *const HuffTable, dst: []u8, start: usize) Error!usize {
        var out = start;
        while (out < dst.len) {
            s.refill();
            var sym = try lit.decode(s);
            if (s.count < 0) return error.InvalidImage;
            if (sym < 256) {
                dst[out] = @intCast(sym);
                out += 1;
                continue;
            }
            if (sym == 256) break;
            sym -= 257;
            if (sym >= 29) return error.InvalidImage;
            const len: usize = len_base[sym] + s.bits(len_extra[sym]);
            const dsym = try dist.decode(s);
            if (dsym >= 30) return error.InvalidImage;
            const distance: usize = dist_base[dsym] + s.bits(dist_extra[dsym]);
            if (s.count < 0 or distance > out) return error.InvalidImage;
            const n = @min(len, dst.len - out);
            if (distance >= n) {
                @memcpy(dst[out..][0..n], dst[out - distance ..][0..n]);
            } else for (dst[out..][0..n], dst[out - distance ..][0..n]) |*d, v| {
                d.* = v;
            }
            out += n;
        }
        return out;
    }
};

/// Inflates a zlib stream that must produce at least `dst.len` bytes; anything
/// after that is ignored. The Adler-32 trailer is not checked.
fn inflate(src: []const u8, dst: []u8) Error!void {
    if (src.len < 2 or src[0] & 0x0F != 8 or src[1] & 0x20 != 0) return error.InvalidImage;
    var s: Inflate = .{ .src = src, .pos = 2 };
    var lit: HuffTable = undefined;
    var dist: HuffTable = undefined;
    var out: usize = 0;
    while (out < dst.len) {
        s.refill();
        const final = s.bits(1);
        const kind = s.bits(2);
        if (s.count < 0) return error.InvalidImage;
        switch (kind) {
            0 => {
                // Stored: return whole buffered bytes to the input and copy.
                s.pos -= @intCast(s.count >> 3);
                s.acc = 0;
                s.count = 0;
                if (src.len - s.pos < 4) return error.InvalidImage;
                const len: usize = std.mem.readInt(u16, src[s.pos..][0..2], .little);
                if (len != ~std.mem.readInt(u16, src[s.pos + 2 ..][0..2], .little)) return error.InvalidImage;
                s.pos += 4;
                if (len > src.len - s.pos) return error.InvalidImage;
                const n = @min(len, dst.len - out);
                @memcpy(dst[out..][0..n], src[s.pos..][0..n]);
                s.pos += len;
                out += n;
            },
            1 => {
                var lens: [288]u8 = undefined;
                @memset(lens[0..144], 8);
                @memset(lens[144..256], 9);
                @memset(lens[256..280], 7);
                @memset(lens[280..288], 8);
                try lit.build(&lens);
                try dist.build(&@as([30]u8, @splat(5)));
                out = try s.block(&lit, &dist, dst, out);
            },
            2 => {
                try s.dynamicTables(&lit, &dist);
                out = try s.block(&lit, &dist, dst, out);
            },
            else => return error.InvalidImage,
        }
        if (final != 0 and out < dst.len) return error.InvalidImage; // stream ended early
    }
}

// ───────────────────────────── decoder ─────────────────────────────

/// Adam7 passes as x origin, y origin, x step, y step.
const adam7 = [7][4]u8{ .{ 0, 0, 8, 8 }, .{ 4, 0, 8, 8 }, .{ 0, 4, 4, 8 }, .{ 2, 0, 4, 4 }, .{ 0, 2, 2, 4 }, .{ 1, 0, 2, 2 }, .{ 0, 1, 1, 2 } };

const Layout = struct {
    color: u8,
    depth: u8,
    samples: u8,
    out_channels: u8,
    has_key: bool = false,
    key: [3]u16 = @splat(0),
    palette: [256][4]u8 = @splat(.{ 0, 0, 0, 255 }),

    fn rowBytes(l: *const Layout, width: usize) usize {
        return (width * l.samples * l.depth + 7) / 8;
    }
};

pub fn decode(gpa: Allocator, bytes: []const u8) Error!Image {
    const dims = probe(bytes) orelse return error.InvalidImage;
    try image.checkDims(dims[0], dims[1]);
    const w: usize = dims[0];
    const h: usize = dims[1];
    const depth = bytes[24];
    const color = bytes[25];
    const depth_ok = switch (color) {
        0 => depth == 1 or depth == 2 or depth == 4 or depth == 8 or depth == 16,
        2, 4, 6 => depth == 8 or depth == 16,
        3 => depth == 1 or depth == 2 or depth == 4 or depth == 8,
        else => false,
    };
    if (!depth_ok or bytes[26] != 0 or bytes[27] != 0 or bytes[28] > 1) return error.InvalidImage;
    const interlaced = bytes[28] == 1;
    var l: Layout = .{ .color = color, .depth = depth, .samples = switch (color) {
        0, 3 => 1,
        2 => 3,
        4 => 2,
        else => 4,
    }, .out_channels = 4 };

    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(gpa);
    var has_palette = false;
    var has_trns = false;
    var pos: usize = 33;
    while (bytes.len - pos >= 12) {
        const len: usize = be32(bytes, pos);
        if (len > bytes.len - pos - 12) return error.InvalidImage;
        const kind = bytes[pos + 4 ..][0..4];
        const data = bytes[pos + 8 ..][0..len];
        pos += 12 + len;
        if (std.mem.eql(u8, kind, "IDAT")) {
            try idat.appendSlice(gpa, data);
        } else if (std.mem.eql(u8, kind, "PLTE")) {
            if (len % 3 != 0 or len > 768) return error.InvalidImage;
            for (0..len / 3) |i| l.palette[i][0..3].* = data[i * 3 ..][0..3].*;
            has_palette = true;
        } else if (std.mem.eql(u8, kind, "tRNS")) {
            if (color == 3) {
                for (data[0..@min(len, 256)], 0..) |a, i| l.palette[i][3] = a;
                has_trns = true;
            } else if ((color == 0 and len >= 2) or (color == 2 and len >= 6)) {
                for (0..l.samples) |i| l.key[i] = std.mem.readInt(u16, data[i * 2 ..][0..2], .big);
                l.has_key = true;
                has_trns = true;
            }
        } else if (std.mem.eql(u8, kind, "acTL")) {
            return error.Unsupported; // animated: flattening it to one frame would lose the animation
        } else if (std.mem.eql(u8, kind, "IEND")) break;
    }
    if (idat.items.len == 0 or (color == 3 and !has_palette)) return error.InvalidImage;
    if (!has_trns and color != 4 and color != 6) l.out_channels = if (color == 0) 1 else 3;

    // Size of the filtered scanline stream, pass by pass when interlaced.
    var raw_len: usize = h * (1 + l.rowBytes(w));
    if (interlaced) {
        raw_len = 0;
        for (adam7) |p| {
            const pw = (w + p[2] - 1 - p[0]) / p[2];
            const ph = (h + p[3] - 1 - p[1]) / p[3];
            if (pw != 0) raw_len += ph * (1 + l.rowBytes(pw));
        }
    }
    // Deflate cannot expand by more than about 1032:1, so a tiny file may not
    // claim (and make us allocate) a huge image.
    if (raw_len / 1032 > idat.items.len) return error.InvalidImage;
    const raw = try gpa.alloc(u8, raw_len);
    defer gpa.free(raw);
    try inflate(idat.items, raw);
    idat.clearAndFree(gpa);

    const oc: usize = l.out_channels;
    const pixels = try gpa.alloc(u8, w * h * oc);
    errdefer gpa.free(pixels);
    const bpp = @max(1, @as(usize, l.samples) * depth / 8);
    if (!interlaced) {
        var prev: ?[]const u8 = null;
        for (0..h) |y| {
            const line = raw[y * (1 + l.rowBytes(w)) ..][0 .. 1 + l.rowBytes(w)];
            try unfilter(line[0], line[1..], prev, bpp);
            convertRow(&l, line[1..], w, pixels[y * w * oc ..][0 .. w * oc]);
            prev = line[1..];
        }
        return .{ .width = dims[0], .height = dims[1], .channels = l.out_channels, .pixels = pixels };
    }
    const tmp = try gpa.alloc(u8, w * oc);
    defer gpa.free(tmp);
    var at: usize = 0;
    for (adam7) |p| {
        const pw = (w + p[2] - 1 - p[0]) / p[2];
        const ph = (h + p[3] - 1 - p[1]) / p[3];
        if (pw == 0) continue;
        const line_len = 1 + l.rowBytes(pw);
        var prev: ?[]const u8 = null;
        for (0..ph) |py| {
            const line = raw[at..][0..line_len];
            at += line_len;
            try unfilter(line[0], line[1..], prev, bpp);
            prev = line[1..];
            convertRow(&l, line[1..], pw, tmp[0 .. pw * oc]);
            const dst = pixels[(p[1] + py * p[3]) * w * oc ..][0 .. w * oc];
            for (0..pw) |px| @memcpy(dst[(p[0] + px * p[2]) * oc ..][0..oc], tmp[px * oc ..][0..oc]);
        }
    }
    return .{ .width = dims[0], .height = dims[1], .channels = l.out_channels, .pixels = pixels };
}

inline fn paeth(a: u8, b: u8, c: u8) u8 {
    const p = @as(i32, a) + b - c;
    const pa = @abs(p - a);
    const pb = @abs(p - b);
    const pc = @abs(p - c);
    return if (pa <= pb and pa <= pc) a else if (pb <= pc) b else c;
}

/// Reverses a scanline filter in place. A missing previous row counts as zeros.
fn unfilter(kind: u8, row: []u8, prev: ?[]const u8, bpp: usize) Error!void {
    const n = row.len;
    switch (kind) {
        0 => {},
        1 => for (bpp..n) |i| {
            row[i] +%= row[i - bpp];
        },
        2 => if (prev) |up| {
            for (row, up) |*r, u| r.* +%= u;
        },
        3 => {
            for (0..@min(bpp, n)) |i| row[i] +%= if (prev) |up| up[i] >> 1 else 0;
            for (bpp..n) |i| {
                const up: u32 = if (prev) |u| u[i] else 0;
                row[i] +%= @intCast((row[i - bpp] + up) >> 1);
            }
        },
        4 => if (prev) |up| {
            for (0..@min(bpp, n)) |i| row[i] +%= up[i];
            for (bpp..n) |i| row[i] +%= paeth(row[i - bpp], up[i], up[i - bpp]);
        } else for (bpp..n) |i| {
            row[i] +%= row[i - bpp];
        },
        else => return error.InvalidImage,
    }
}

/// Expands `width` pixels of an unfiltered scanline to 8-bit gray/RGB/RGBA.
fn convertRow(l: *const Layout, row: []const u8, width: usize, dst: []u8) void {
    if (l.depth == 8 and l.out_channels == l.samples and l.color != 3) {
        @memcpy(dst, row[0..dst.len]);
        return;
    }
    const oc: usize = l.out_channels;
    const depth: usize = l.depth;
    const scale: u16 = switch (l.depth) {
        1 => 255,
        2 => 85,
        4 => 17,
        else => 1,
    };
    for (0..width) |x| {
        var s: [4]u16 = undefined;
        var v: [4]u8 = undefined;
        for (0..l.samples) |k| {
            const i = x * l.samples + k;
            s[k] = switch (l.depth) {
                16 => std.mem.readInt(u16, row[i * 2 ..][0..2], .big),
                8 => row[i],
                else => (row[i * depth / 8] >> @intCast(8 - depth - (i * depth) % 8)) & ((@as(u8, 1) << @intCast(depth)) - 1),
            };
            v[k] = if (l.depth == 16) @intCast(s[k] >> 8) else @intCast(s[k] * scale);
        }
        const px: [4]u8 = switch (l.color) {
            0 => .{ v[0], v[0], v[0], if (l.has_key and s[0] == l.key[0]) 0 else 255 },
            2 => .{ v[0], v[1], v[2], if (l.has_key and s[0] == l.key[0] and s[1] == l.key[1] and s[2] == l.key[2]) 0 else 255 },
            3 => l.palette[s[0] & 255],
            4 => .{ v[0], v[0], v[0], v[1] },
            else => v,
        };
        if (oc == 1) dst[x] = px[0] else @memcpy(dst[x * oc ..][0..oc], px[0..oc]);
    }
}

// ───────────────────────────── encoder ─────────────────────────────

fn putChunk(out: *std.ArrayList(u8), gpa: Allocator, kind: *const [4]u8, data: []const u8) Error!void {
    try out.ensureUnusedCapacity(gpa, data.len + 12);
    var word: [4]u8 = undefined;
    std.mem.writeInt(u32, &word, @intCast(data.len), .big);
    out.appendSliceAssumeCapacity(&word);
    out.appendSliceAssumeCapacity(kind);
    out.appendSliceAssumeCapacity(data);
    var crc = std.hash.Crc32.init();
    crc.update(kind);
    crc.update(data);
    std.mem.writeInt(u32, &word, crc.final(), .big);
    out.appendSliceAssumeCapacity(&word);
}

/// Applies filter `kind` to `cur` (with `up` the previous row or zeros) into
/// `out` and returns the sum of absolute residuals, the usual cost heuristic.
fn filterRow(kind: u8, out: []u8, cur: []const u8, up: []const u8, bpp: usize) u32 {
    for (0..bpp) |i| out[i] = switch (kind) {
        2, 4 => cur[i] -% up[i],
        3 => cur[i] -% (up[i] >> 1),
        else => cur[i],
    };
    const left = cur[0 .. cur.len - bpp];
    const corner = up[0 .. up.len - bpp];
    switch (kind) {
        0 => @memcpy(out[bpp..], cur[bpp..]),
        1 => for (out[bpp..], cur[bpp..], left) |*o, c, a| {
            o.* = c -% a;
        },
        2 => for (out[bpp..], cur[bpp..], up[bpp..]) |*o, c, b| {
            o.* = c -% b;
        },
        3 => for (out[bpp..], cur[bpp..], left, up[bpp..]) |*o, c, a, b| {
            o.* = c -% @as(u8, @intCast((@as(u16, a) + b) >> 1));
        },
        else => for (out[bpp..], cur[bpp..], left, up[bpp..], corner) |*o, c, a, b, d| {
            o.* = c -% paeth(a, b, d);
        },
    }
    var cost: u32 = 0;
    for (out) |v| cost += @abs(@as(i8, @bitCast(v)));
    return cost;
}

/// Encodes 8-bit gray, RGB or RGBA. When `color_from` is a PNG, its colour
/// space chunks (iCCP, sRGB, gAMA, cHRM) are carried over.
pub fn encode(gpa: Allocator, img: Image, color_from: ?[]const u8) Error![]u8 {
    const w: usize = img.width;
    const h: usize = img.height;
    const bpp: usize = img.channels;
    if (w == 0 or h == 0 or (bpp != 1 and bpp != 3 and bpp != 4) or img.pixels.len < w * h * bpp) return error.InvalidImage;
    const row_len = w * bpp;

    var zdata: std.Io.Writer.Allocating = try .initCapacity(gpa, 4096 + (h * row_len) / 3);
    defer zdata.deinit();
    const State = struct { compress: flate.Compress, window: [flate.max_window_len]u8 };
    const state = try gpa.create(State);
    defer gpa.destroy(state);
    // candidates: the best filtered line so far, a trial line, and a zero row.
    const scratch = try gpa.alloc(u8, 2 * (row_len + 1) + row_len);
    defer gpa.free(scratch);
    var best = scratch[0 .. row_len + 1];
    var trial = scratch[row_len + 1 ..][0 .. row_len + 1];
    const zeros = scratch[2 * (row_len + 1) ..];
    @memset(zeros, 0);

    state.compress = flate.Compress.init(&zdata.writer, &state.window, .zlib, .level_6) catch return error.OutOfMemory;
    for (0..h) |y| {
        const cur = img.pixels[y * row_len ..][0..row_len];
        const up: []const u8 = if (y == 0) zeros else img.pixels[(y - 1) * row_len ..][0..row_len];
        var best_cost: u32 = std.math.maxInt(u32);
        for (0..5) |kind| {
            const cost = filterRow(@intCast(kind), trial[1..], cur, up, bpp);
            if (cost < best_cost) {
                best_cost = cost;
                trial[0] = @intCast(kind);
                std.mem.swap([]u8, &best, &trial);
            }
        }
        state.compress.writer.writeAll(best) catch return error.OutOfMemory;
    }
    state.compress.finish() catch return error.OutOfMemory;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, zdata.written().len + 64);
    out.appendSliceAssumeCapacity(signature);
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], img.width, .big);
    std.mem.writeInt(u32, ihdr[4..8], img.height, .big);
    ihdr[8..13].* = .{ 8, switch (bpp) {
        1 => 0,
        3 => 2,
        else => 6,
    }, 0, 0, 0 };
    try putChunk(&out, gpa, "IHDR", &ihdr);
    if (color_from) |source| if (probe(source) != null) {
        var pos: usize = 33;
        while (source.len - pos >= 12) {
            const len: usize = be32(source, pos);
            if (len > source.len - pos - 12) break;
            const kind = source[pos + 4 ..][0..4];
            if (std.mem.eql(u8, kind, "IDAT")) break;
            inline for (.{ "iCCP", "sRGB", "gAMA", "cHRM" }) |keep| {
                if (std.mem.eql(u8, kind, keep)) try putChunk(&out, gpa, keep, source[pos + 8 ..][0..len]);
            }
            pos += 12 + len;
        }
    };
    try putChunk(&out, gpa, "IDAT", zdata.written());
    try putChunk(&out, gpa, "IEND", "");
    return out.toOwnedSlice(gpa);
}
