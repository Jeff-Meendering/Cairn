#!/usr/bin/env python3
"""Regenerates the image fixtures in this directory (needs Pillow and ImageMagick).

Everything is derived from one synthetic, photograph-like picture drawn with a
fixed seed. Running it prints the table of expected values that
src/image_test.zig carries: PNG pixels are checked exactly (CRC-32 of what the
PNG specification says the samples decode to, cross-checked against Pillow),
JPEG pixels against `*.ref.png`, which hold Pillow's own decode.

    generate.py verify-webp DIR

instead checks the WebP encoder, for which the tests can only pin bytes: it
decodes the files that the "webp helper" test of src/image_test.zig wrote to
DIR and compares them with their sources (see `verify_webp` below).
"""
import io, math, os, random, struct, subprocess, sys, zlib
from PIL import Image, ImageChops, ImageDraw, ImageFilter, ImageOps, ImageStat

HERE = os.path.dirname(os.path.abspath(__file__))


def photo(w, h, seed=7, finest=2):
    """A stand-in for a photograph: 1/f "cloud" detail in luminance, smooth
    low-frequency colour, a few soft-edged objects and a little sensor grain."""
    rng = random.Random(seed)

    def noise(size):
        return Image.frombytes("L", size, bytes(rng.randrange(256) for _ in range(size[0] * size[1])))

    def clouds(octaves, finest):
        acc, total = None, 0.0
        for k in range(octaves):
            cell = finest << (octaves - 1 - k)
            layer = noise((max(2, w // cell + 1), max(2, h // cell + 1))).resize((w, h), Image.BICUBIC)
            amp = 0.5 ** k
            total += amp
            acc = layer if acc is None else Image.blend(acc, layer, amp / total)
        return ImageOps.autocontrast(acc)

    luma = clouds(6, finest)
    cb = clouds(3, 12).point(lambda v: 128 + (v - 128) * 2 // 5)
    cr = clouds(3, 12).point(lambda v: 128 + (v - 128) * 2 // 5)
    img = Image.merge("YCbCr", [luma, cb, cr]).convert("RGB")
    s = 4
    layer = Image.new("RGBA", (w * s, h * s), (0, 0, 0, 0))
    d = ImageDraw.Draw(layer)
    for _ in range(7):
        x, y = rng.randrange(w * s), rng.randrange(h * s)
        r = rng.randrange(max(2, h * s // 12), max(3, h * s // 4))
        col = tuple(rng.randrange(40, 220) for _ in range(3)) + (rng.randrange(120, 230),)
        if rng.randrange(2):
            d.ellipse([x - r, y - r, x + r, y + r], fill=col)
        else:
            d.polygon([(x - r, y + r // 2), (x + r, y + r), (x + r // 3, y - r)], fill=col)
    layer = layer.resize((w, h), Image.LANCZOS)
    img.paste(layer, (0, 0), layer)
    grain = noise((w, h)).filter(ImageFilter.GaussianBlur(0.6)).point(lambda v: 128 + (v - 128) // 14)
    return ImageChops.add(img, Image.merge("RGB", [grain] * 3), 1, -128)


# ───────────── a tiny PNG writer with full control over the encoding ─────────────

def chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))


def paeth(a, b, c):
    p = a + b - c
    pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
    return a if pa <= pb and pa <= pc else b if pb <= pc else c


def filter_row(kind, row, prev, bpp):
    out = bytearray([kind])
    for i, v in enumerate(row):
        a = row[i - bpp] if i >= bpp else 0
        b = prev[i]
        c = prev[i - bpp] if i >= bpp else 0
        pred = (0, a, b, (a + b) // 2, paeth(a, b, c))[kind]
        out.append((v - pred) & 255)
    return out


def pack_rows(samples, w, h, per_pixel, depth):
    """samples: flat list of integer samples, row-major. Returns packed scanlines."""
    rows = []
    for y in range(h):
        vals = samples[y * w * per_pixel:(y + 1) * w * per_pixel]
        if depth == 16:
            rows.append(b"".join(struct.pack(">H", v) for v in vals))
        elif depth == 8:
            rows.append(bytes(vals))
        else:
            bits = "".join(format(v, "0%db" % depth) for v in vals)
            bits += "0" * (-len(bits) % 8)
            rows.append(bytes(int(bits[i:i + 8], 2) for i in range(0, len(bits), 8)))
    return rows


ADAM7 = [(0, 0, 8, 8), (4, 0, 8, 8), (0, 4, 4, 8), (2, 0, 4, 4), (0, 2, 2, 4), (1, 0, 2, 2), (0, 1, 1, 2)]


def write_png(name, w, h, color, depth, samples, palette=None, trns=None, interlace=False,
              filters=(0, 1, 2, 3, 4), level=9, strategy=zlib.Z_DEFAULT_STRATEGY, idat_size=None):
    per_pixel = {0: 1, 2: 3, 3: 1, 4: 2, 6: 4}[color]
    bpp = max(1, per_pixel * depth // 8)
    passes = []
    if interlace:
        for x0, y0, dx, dy in ADAM7:
            xs, ys = range(x0, w, dx), range(y0, h, dy)
            if len(xs) and len(ys):
                sub = [samples[(y * w + x) * per_pixel + k] for y in ys for x in xs for k in range(per_pixel)]
                passes.append((sub, len(xs), len(ys)))
    else:
        passes.append((samples, w, h))
    raw = bytearray()
    n = 0
    for sub, pw, ph in passes:
        prev = None
        for row in pack_rows(sub, pw, ph, per_pixel, depth):
            raw += filter_row(filters[n % len(filters)], row, prev or bytes(len(row)), bpp)
            prev = row
            n += 1
    co = zlib.compressobj(level, zlib.DEFLATED, 15, 9, strategy)
    z = co.compress(bytes(raw)) + co.flush()
    out = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, depth, color, 0, 0, int(interlace)))
    if palette:
        out += chunk(b"PLTE", bytes(v for rgb in palette for v in rgb))
    if trns is not None:
        out += chunk(b"tRNS", bytes(trns))
    if idat_size:
        out += chunk(b"IDAT", b"")
        for i in range(0, len(z), idat_size):
            out += chunk(b"IDAT", z[i:i + idat_size])
    else:
        out += chunk(b"IDAT", z)
    out += chunk(b"IEND", b"")
    open(os.path.join(HERE, name), "wb").write(out)


def expected(color, depth, samples, palette=None, trns=None):
    """What the PNG specification says the samples mean, as 8-bit gray/RGB/RGBA."""
    per_pixel = {0: 1, 2: 3, 3: 1, 4: 2, 6: 4}[color]
    to8 = (lambda v: v >> 8) if depth == 16 else (lambda v: v * (255 // ((1 << depth) - 1)))
    key = None
    if trns is not None and color in (0, 2):
        key = [struct.unpack(">H", bytes(trns[i * 2:i * 2 + 2]))[0] for i in range(per_pixel)]
    out = bytearray()
    for i in range(0, len(samples), per_pixel):
        s = samples[i:i + per_pixel]
        if color == 3:
            out += bytes(palette[s[0]] if s[0] < len(palette) else (0, 0, 0))
            if trns is not None:
                out.append(trns[s[0]] if s[0] < len(trns) else 255)
        elif color == 0:
            out += bytes([to8(s[0])] * (3 if key else 1))
        elif color == 2:
            out += bytes(to8(v) for v in s)
        elif color == 4:
            out += bytes([to8(s[0])] * 3 + [to8(s[1])])
        else:
            out += bytes(to8(v) for v in s)
        if key:
            out.append(0 if s == key else 255)
    return bytes(out)


TABLE = []


def png_case(name, w, h, color, depth, samples, pil_mode=None, **kw):
    write_png(name, w, h, color, depth, samples, **kw)
    want = expected(color, depth, samples, kw.get("palette"), kw.get("trns"))
    channels = len(want) // (w * h)
    if pil_mode:  # cross-check the expectation against Pillow wherever Pillow agrees with the spec
        got = Image.open(os.path.join(HERE, name)).convert(pil_mode).tobytes()
        assert got == want, name
    TABLE.append('    .{ "%s", %d, %d, %d, 0x%08x },' % (name, w, h, channels, zlib.crc32(want)))


def main():
    W, H = 32, 24
    src = photo(W, H).convert("RGBA")
    alpha = Image.linear_gradient("L").rotate(90).resize((W, H))
    alpha = alpha.point(lambda v: 0 if v < 40 else 255 if v > 215 else v)
    src.putalpha(alpha)
    rgba = list(src.tobytes())
    rgb = [v for i in range(W * H) for v in rgba[i * 4:i * 4 + 3]]
    gray = list(src.convert("L").tobytes())
    al = rgba[3::4]
    lo = lambda i: (i * 37 + 11) & 255  # low bytes for 16-bit samples, so they differ from the high byte

    png_case("gray1.png", W, H, 0, 1, [v >> 7 for v in gray], "L")
    png_case("gray2.png", W, H, 0, 2, [v >> 6 for v in gray], "L", filters=(1, 2, 3, 4))
    png_case("gray4.png", W, H, 0, 4, [v >> 4 for v in gray], "L", filters=(4, 3, 1))
    png_case("gray8.png", W, H, 0, 8, gray, "L", level=0)  # stored deflate blocks
    png_case("gray16.png", W, H, 0, 16, [(v << 8) | lo(i) for i, v in enumerate(gray)])
    png_case("gray8_key.png", W, H, 0, 8, gray, "RGBA", trns=[0, gray[5]])
    g16 = [(v << 8) | lo(i) for i, v in enumerate(gray)]
    g16[1] = g16[0] ^ 1  # same high byte as the key, different low byte: must stay opaque
    png_case("gray16_key.png", W, H, 0, 16, g16, trns=list(struct.pack(">H", g16[0])))
    png_case("rgb8.png", W, H, 2, 8, rgb, "RGB", strategy=zlib.Z_FIXED)  # fixed Huffman blocks
    png_case("rgb8_filters.png", W, H, 2, 8, rgb, "RGB", filters=(0, 1, 2, 3, 4), idat_size=97)
    png_case("rgb16.png", W, H, 2, 16, [(v << 8) | lo(i) for i, v in enumerate(rgb)], "RGB")
    png_case("rgb8_key.png", W, H, 2, 8, rgb, "RGBA", trns=[0, rgb[30], 0, rgb[31], 0, rgb[32]])
    png_case("ga8.png", W, H, 4, 8, [v for p in zip(gray, al) for v in p], "RGBA")
    png_case("ga16.png", W, H, 4, 16, [(v << 8) | lo(i) for i, v in enumerate(v for p in zip(gray, al) for v in p)], "RGBA")
    png_case("rgba8.png", W, H, 6, 8, rgba, "RGBA")
    png_case("rgba16.png", W, H, 6, 16, [(v << 8) | lo(i) for i, v in enumerate(rgba)], "RGBA")
    for colors, depth in ((2, 1), (4, 2), (16, 4), (256, 8)):
        q = src.convert("RGB").quantize(colors, method=Image.MEDIANCUT, dither=Image.NONE)
        flat = q.getpalette()[:colors * 3]
        pal = [tuple(flat[i:i + 3]) for i in range(0, len(flat), 3)]
        idx = list(q.tobytes())
        png_case("pal%d.png" % depth, W, H, 3, depth, idx, "RGB", palette=pal)
        if depth in (4, 8):  # fewer tRNS entries than palette entries: the rest are opaque
            png_case("pal%d_trns.png" % depth, W, H, 3, depth, idx, "RGBA", palette=pal,
                     trns=[(i * 53) & 255 for i in range(len(pal) // 2)])
        if depth == 4:
            png_case("pal4_adam7.png", W, H, 3, 4, idx, "RGB", palette=pal, interlace=True)
    png_case("rgba8_adam7.png", W, H, 6, 8, rgba, "RGBA", interlace=True)
    png_case("gray16_adam7.png", W, H, 0, 16, [(v << 8) | lo(i) for i, v in enumerate(gray)], interlace=True)
    for w, h in ((1, 1), (3, 2), (2, 5), (9, 3), (5, 8)):  # sizes that leave Adam7 passes empty
        crop = list(src.convert("RGB").crop((0, 0, w, h)).tobytes())
        png_case("rgb8_adam7_%dx%d.png" % (w, h), w, h, 2, 8, crop, "RGB", interlace=True)
    # A flat-colour "screenshot": long matches and distances for the inflate window.
    shot = Image.new("P", (240, 96), 0)
    d = ImageDraw.Draw(shot)
    rng = random.Random(3)
    for i in range(60):
        x, y = rng.randrange(240), rng.randrange(96)
        d.rectangle([x, y, x + rng.randrange(60), y + rng.randrange(20)], fill=rng.randrange(7))
    for y in range(0, 96, 12):
        d.text((4, y), "cairn stacks stones 0123456789", fill=7)
    pal = [(250, 250, 250), (30, 30, 40), (200, 60, 50), (60, 140, 220), (240, 200, 80), (90, 180, 110), (120, 90, 160), (0, 0, 0)]
    png_case("screenshot.png", 240, 96, 3, 4, list(shot.tobytes()), "RGB", palette=pal)

    # ───────────── JPEG ─────────────
    def jpeg_case(name, im, magick=None, **kw):
        path = os.path.join(HERE, name)
        if magick:
            tmp = io.BytesIO()
            im.save(tmp, "PNG")
            subprocess.run(["magick", "png:-", "-strip"] + magick + ["jpeg:" + path], input=tmp.getvalue(), check=True)
        else:
            im.save(path, "JPEG", **kw)
        ref = Image.open(path)
        ref.load()
        mode = "L" if ref.mode == "L" else "RGB"
        ref.convert(mode).save(os.path.splitext(path)[0] + ".ref.png", optimize=True)
        TABLE.append('    .{ "%s", %d, %d, %d },' % (name, ref.width, ref.height, len(mode)))

    TABLE.append("")
    small = photo(37, 27, seed=11)
    jpeg_case("base444.jpg", small, quality=90, subsampling=0)
    jpeg_case("base420.jpg", small, quality=85, subsampling=2)
    jpeg_case("base422.jpg", small, quality=85, subsampling=1, optimize=True)
    jpeg_case("base440.jpg", small, magick=["-quality", "88", "-sampling-factor", "1x2"])
    jpeg_case("base411.jpg", small, magick=["-quality", "88", "-sampling-factor", "4x1"])
    jpeg_case("prog420.jpg", small, quality=85, subsampling=2, progressive=True)
    jpeg_case("prog444.jpg", small, quality=93, subsampling=0, progressive=True)
    jpeg_case("gray.jpg", small.convert("L"), quality=85)
    jpeg_case("gray_prog.jpg", small.convert("L"), quality=85, progressive=True)
    jpeg_case("restart420.jpg", small, quality=85, subsampling=2, restart_marker_blocks=2)
    jpeg_case("restart_prog.jpg", small, quality=85, subsampling=1, progressive=True, restart_marker_rows=1)
    jpeg_case("rgb.jpg", small, quality=90, subsampling=0, keep_rgb=True)
    exif = Image.Exif()
    exif[0x0112] = 6
    jpeg_case("exif6.jpg", small.crop((0, 0, 21, 13)), quality=85, subsampling=2, exif=exif)
    Image.new("CMYK", (8, 8), (10, 200, 30, 0)).save(os.path.join(HERE, "cmyk.jpg"), quality=50)

    # The resize benchmark: a larger photo and Pillow's own Lanczos reduction of it.
    big = photo(240, 180, seed=5, finest=4)
    big.save(os.path.join(HERE, "photo.jpg"), quality=90, subsampling=2)
    decoded = Image.open(os.path.join(HERE, "photo.jpg")).convert("RGB")
    decoded.resize((96, 72), Image.LANCZOS).save(os.path.join(HERE, "photo.lanczos96.png"), optimize=True)
    photo(64, 48, seed=9).convert("RGBA").save(os.path.join(HERE, "wide.png"), optimize=True)

    # ───────────── probe-only formats ─────────────
    tiny = photo(20, 14, seed=2)
    tiny.quantize(16).save(os.path.join(HERE, "tiny.gif"))
    tiny.save(os.path.join(HERE, "lossy.webp"), quality=40)
    tiny.save(os.path.join(HERE, "lossless.webp"), lossless=True)
    rgba_tiny = tiny.convert("RGBA")
    rgba_tiny.putalpha(128)
    rgba_tiny.save(os.path.join(HERE, "alpha.webp"), quality=40)  # extended (VP8X) container
    open(os.path.join(HERE, "sized.svg"), "w").write(
        '<?xml version="1.0"?>\n<!-- a comment with <svg width="1"> inside -->\n'
        '<svg xmlns="http://www.w3.org/2000/svg" width="120px" height=\'45.4\' viewBox="0 0 10 10"><rect width="5" height="5"/></svg>\n')
    open(os.path.join(HERE, "viewbox.svg"), "w").write(
        '<!DOCTYPE svg PUBLIC "-//W3C//DTD SVG 1.1//EN" "http://www.w3.org/Graphics/SVG/1.1/DTD/svg11.dtd">\n'
        '<svg viewBox="0 0 300 150.2" width="100%" xmlns="http://www.w3.org/2000/svg"><circle r="4"/></svg>\n')
    print("\n".join(TABLE))
    total = sum(os.path.getsize(os.path.join(HERE, f)) for f in os.listdir(HERE))
    print("total bytes:", total, file=sys.stderr)


def verify_webp(directory):
    """Decodes every `<source>.q<quality>.<variant>.webp` in `directory` with
    Pillow (that is, libwebp) and ImageMagick and compares it with <source>:
    a fixture of this directory, or the PNG the helper wrote beside it. The
    size must match, a translucent source must keep its alpha channel exactly
    (and an opaque one must gain none), and the colour must be close: a
    bitstream or reconstruction bug shows up as a PSNR far below the table's
    other rows, long before it reaches the 20 dB floor checked here."""
    failed = 0
    for name in sorted(os.listdir(directory)):
        if not name.endswith(".webp"):
            continue
        source = name[:name.rindex(".q")]
        beside = os.path.join(directory, source)
        want = Image.open(beside if os.path.exists(beside) else os.path.join(HERE, source)).convert("RGBA")
        path = os.path.join(directory, name)
        problems = []
        try:
            got = Image.open(path)
            got.load()
        except Exception as error:
            print("%-46s FAILED: Pillow cannot decode it: %s" % (name, error))
            failed += 1
            continue
        magick = subprocess.run(["magick", "identify", "-format", "%wx%h", path], capture_output=True, text=True).stdout
        if got.size != want.size or magick != "%dx%d" % want.size:
            problems.append("size is %dx%d (ImageMagick: %s)" % (got.width, got.height, magick or "unreadable"))
        translucent = want.getchannel("A").getextrema()[0] < 255
        if (got.mode == "RGBA") != translucent:
            problems.append("decodes as " + got.mode)
        elif translucent and got.getchannel("A").tobytes() != want.getchannel("A").tobytes():
            problems.append("alpha differs")
        psnr = 0.0
        if got.size == want.size:
            squares = ImageStat.Stat(ImageChops.difference(got.convert("RGB"), want.convert("RGB"))).sum2
            mse = sum(squares) / (3 * want.width * want.height)
            psnr = 99.0 if mse == 0 else 10 * math.log10(255 * 255 / mse)
            if psnr < 20:
                problems.append("far from the source")
        failed += bool(problems)
        print("%-46s %5dx%-5d %8d bytes %6.2f dB  %-11s %s" % (
            name, want.width, want.height, os.path.getsize(path), psnr,
            "alpha exact" if translucent and not problems else "",
            "FAILED: " + "; ".join(problems) if problems else "ok"))
    print("%d file(s) failed" % failed if failed else "all files decode correctly")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "verify-webp":
        verify_webp(sys.argv[2])
    main()
