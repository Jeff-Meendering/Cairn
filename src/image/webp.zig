//! Lossy WebP encoder: one VP8 key frame (RFC 6386) in a RIFF container, plus
//! an ALPH chunk when the picture has transparency. There is no decoder.
//!
//! The frame is coded in one pass over its 16x16 macroblocks. Each is
//! predicted from the pixels the decoder will have reconstructed by then, as
//! either one 16x16 block or sixteen 4x4 blocks (whichever costs less in
//! distortion + lambda * bits), and its quantised residue is stored as a list
//! of binary decisions ("tokens") while counting how often each decision goes
//! either way. When the whole picture has been seen, the token probabilities
//! are replaced wherever that pays for itself and the tokens are replayed
//! through the boolean arithmetic coder. The loop filter is only signalled:
//! intra prediction uses unfiltered pixels, so the encoder never runs it.
//!
//! Everything is integer arithmetic, so the output is the same on every
//! platform. Working memory is a few rows of pixels plus the tokens, which
//! are capped (see `Limits`).
const std = @import("std");
const Allocator = std.mem.Allocator;
const image = @import("image.zig");
const Image = image.Image;
const Error = image.Error;

/// A VP8 frame stores each dimension in 14 bits.
pub const max_side = 16383;
/// The frame tag has 19 bits for the size of the first partition.
const partition0_max = (1 << 19) - 1;

/// Resource limits. The defaults suit any input; tests shrink them to reach
/// the fallbacks with small pictures.
pub const Limits = struct {
    /// Bytes the first partition (header and prediction modes) may grow to
    /// before 4x4 prediction, whose modes are most of it, is switched off.
    mode_budget: usize = 500_000,
    /// Tokens kept in memory. A picture that needs more is coded twice: once
    /// just to count, then again with the probabilities known, sending the
    /// tokens to the arithmetic coder in batches. Memory then stays bounded
    /// however large the output.
    token_buffer: usize = 1 << 24,
};
/// How many of the ten 4x4 modes, ranked by transformed residue, are coded for real to pick one.
const i4_candidates = 2;

/// RFC 6386 section 13.5: token probabilities at the start of every key frame,
/// indexed [block type][band][context][tree node].
const default_coeff_probs = [4][8][3][11]u8{
    .{
        .{ .{ 128, 128, 128, 128, 128, 128, 128, 128, 128, 128, 128 }, .{ 128, 128, 128, 128, 128, 128, 128, 128, 128, 128, 128 }, .{ 128, 128, 128, 128, 128, 128, 128, 128, 128, 128, 128 } },
        .{ .{ 253, 136, 254, 255, 228, 219, 128, 128, 128, 128, 128 }, .{ 189, 129, 242, 255, 227, 213, 255, 219, 128, 128, 128 }, .{ 106, 126, 227, 252, 214, 209, 255, 255, 128, 128, 128 } },
        .{ .{ 1, 98, 248, 255, 236, 226, 255, 255, 128, 128, 128 }, .{ 181, 133, 238, 254, 221, 234, 255, 154, 128, 128, 128 }, .{ 78, 134, 202, 247, 198, 180, 255, 219, 128, 128, 128 } },
        .{ .{ 1, 185, 249, 255, 243, 255, 128, 128, 128, 128, 128 }, .{ 184, 150, 247, 255, 236, 224, 128, 128, 128, 128, 128 }, .{ 77, 110, 216, 255, 236, 230, 128, 128, 128, 128, 128 } },
        .{ .{ 1, 101, 251, 255, 241, 255, 128, 128, 128, 128, 128 }, .{ 170, 139, 241, 252, 236, 209, 255, 255, 128, 128, 128 }, .{ 37, 116, 196, 243, 228, 255, 255, 255, 128, 128, 128 } },
        .{ .{ 1, 204, 254, 255, 245, 255, 128, 128, 128, 128, 128 }, .{ 207, 160, 250, 255, 238, 128, 128, 128, 128, 128, 128 }, .{ 102, 103, 231, 255, 211, 171, 128, 128, 128, 128, 128 } },
        .{ .{ 1, 152, 252, 255, 240, 255, 128, 128, 128, 128, 128 }, .{ 177, 135, 243, 255, 234, 225, 128, 128, 128, 128, 128 }, .{ 80, 129, 211, 255, 194, 224, 128, 128, 128, 128, 128 } },
        .{ .{ 1, 1, 255, 128, 128, 128, 128, 128, 128, 128, 128 }, .{ 246, 1, 255, 128, 128, 128, 128, 128, 128, 128, 128 }, .{ 255, 128, 128, 128, 128, 128, 128, 128, 128, 128, 128 } },
    },
    .{
        .{ .{ 198, 35, 237, 223, 193, 187, 162, 160, 145, 155, 62 }, .{ 131, 45, 198, 221, 172, 176, 220, 157, 252, 221, 1 }, .{ 68, 47, 146, 208, 149, 167, 221, 162, 255, 223, 128 } },
        .{ .{ 1, 149, 241, 255, 221, 224, 255, 255, 128, 128, 128 }, .{ 184, 141, 234, 253, 222, 220, 255, 199, 128, 128, 128 }, .{ 81, 99, 181, 242, 176, 190, 249, 202, 255, 255, 128 } },
        .{ .{ 1, 129, 232, 253, 214, 197, 242, 196, 255, 255, 128 }, .{ 99, 121, 210, 250, 201, 198, 255, 202, 128, 128, 128 }, .{ 23, 91, 163, 242, 170, 187, 247, 210, 255, 255, 128 } },
        .{ .{ 1, 200, 246, 255, 234, 255, 128, 128, 128, 128, 128 }, .{ 109, 178, 241, 255, 231, 245, 255, 255, 128, 128, 128 }, .{ 44, 130, 201, 253, 205, 192, 255, 255, 128, 128, 128 } },
        .{ .{ 1, 132, 239, 251, 219, 209, 255, 165, 128, 128, 128 }, .{ 94, 136, 225, 251, 218, 190, 255, 255, 128, 128, 128 }, .{ 22, 100, 174, 245, 186, 161, 255, 199, 128, 128, 128 } },
        .{ .{ 1, 182, 249, 255, 232, 235, 128, 128, 128, 128, 128 }, .{ 124, 143, 241, 255, 227, 234, 128, 128, 128, 128, 128 }, .{ 35, 77, 181, 251, 193, 211, 255, 205, 128, 128, 128 } },
        .{ .{ 1, 157, 247, 255, 236, 231, 255, 255, 128, 128, 128 }, .{ 121, 141, 235, 255, 225, 227, 255, 255, 128, 128, 128 }, .{ 45, 99, 188, 251, 195, 217, 255, 224, 128, 128, 128 } },
        .{ .{ 1, 1, 251, 255, 213, 255, 128, 128, 128, 128, 128 }, .{ 203, 1, 248, 255, 255, 128, 128, 128, 128, 128, 128 }, .{ 137, 1, 177, 255, 224, 255, 128, 128, 128, 128, 128 } },
    },
    .{
        .{ .{ 253, 9, 248, 251, 207, 208, 255, 192, 128, 128, 128 }, .{ 175, 13, 224, 243, 193, 185, 249, 198, 255, 255, 128 }, .{ 73, 17, 171, 221, 161, 179, 236, 167, 255, 234, 128 } },
        .{ .{ 1, 95, 247, 253, 212, 183, 255, 255, 128, 128, 128 }, .{ 239, 90, 244, 250, 211, 209, 255, 255, 128, 128, 128 }, .{ 155, 77, 195, 248, 188, 195, 255, 255, 128, 128, 128 } },
        .{ .{ 1, 24, 239, 251, 218, 219, 255, 205, 128, 128, 128 }, .{ 201, 51, 219, 255, 196, 186, 128, 128, 128, 128, 128 }, .{ 69, 46, 190, 239, 201, 218, 255, 228, 128, 128, 128 } },
        .{ .{ 1, 191, 251, 255, 255, 128, 128, 128, 128, 128, 128 }, .{ 223, 165, 249, 255, 213, 255, 128, 128, 128, 128, 128 }, .{ 141, 124, 248, 255, 255, 128, 128, 128, 128, 128, 128 } },
        .{ .{ 1, 16, 248, 255, 255, 128, 128, 128, 128, 128, 128 }, .{ 190, 36, 230, 255, 236, 255, 128, 128, 128, 128, 128 }, .{ 149, 1, 255, 128, 128, 128, 128, 128, 128, 128, 128 } },
        .{ .{ 1, 226, 255, 128, 128, 128, 128, 128, 128, 128, 128 }, .{ 247, 192, 255, 128, 128, 128, 128, 128, 128, 128, 128 }, .{ 240, 128, 255, 128, 128, 128, 128, 128, 128, 128, 128 } },
        .{ .{ 1, 134, 252, 255, 255, 128, 128, 128, 128, 128, 128 }, .{ 213, 62, 250, 255, 255, 128, 128, 128, 128, 128, 128 }, .{ 55, 93, 255, 128, 128, 128, 128, 128, 128, 128, 128 } },
        .{ .{ 128, 128, 128, 128, 128, 128, 128, 128, 128, 128, 128 }, .{ 128, 128, 128, 128, 128, 128, 128, 128, 128, 128, 128 }, .{ 128, 128, 128, 128, 128, 128, 128, 128, 128, 128, 128 } },
    },
    .{
        .{ .{ 202, 24, 213, 235, 186, 191, 220, 160, 240, 175, 255 }, .{ 126, 38, 182, 232, 169, 184, 228, 174, 255, 187, 128 }, .{ 61, 46, 138, 219, 151, 178, 240, 170, 255, 216, 128 } },
        .{ .{ 1, 112, 230, 250, 199, 191, 247, 159, 255, 255, 128 }, .{ 166, 109, 228, 252, 211, 215, 255, 174, 128, 128, 128 }, .{ 39, 77, 162, 232, 172, 180, 245, 178, 255, 255, 128 } },
        .{ .{ 1, 52, 220, 246, 198, 199, 249, 220, 255, 255, 128 }, .{ 124, 74, 191, 243, 183, 193, 250, 221, 255, 255, 128 }, .{ 24, 71, 130, 219, 154, 170, 243, 182, 255, 255, 128 } },
        .{ .{ 1, 182, 225, 249, 219, 240, 255, 224, 128, 128, 128 }, .{ 149, 150, 226, 252, 216, 205, 255, 171, 128, 128, 128 }, .{ 28, 108, 170, 242, 183, 194, 254, 223, 255, 255, 128 } },
        .{ .{ 1, 81, 230, 252, 204, 203, 255, 192, 128, 128, 128 }, .{ 123, 102, 209, 247, 188, 196, 255, 233, 128, 128, 128 }, .{ 20, 95, 153, 243, 164, 173, 255, 203, 128, 128, 128 } },
        .{ .{ 1, 222, 248, 255, 216, 213, 128, 128, 128, 128, 128 }, .{ 168, 175, 246, 252, 235, 205, 255, 255, 128, 128, 128 }, .{ 47, 116, 215, 255, 211, 212, 255, 255, 128, 128, 128 } },
        .{ .{ 1, 121, 236, 253, 212, 214, 255, 255, 128, 128, 128 }, .{ 141, 84, 213, 252, 201, 202, 255, 219, 128, 128, 128 }, .{ 42, 80, 160, 240, 162, 185, 255, 205, 128, 128, 128 } },
        .{ .{ 1, 1, 255, 128, 128, 128, 128, 128, 128, 128, 128 }, .{ 244, 1, 255, 128, 128, 128, 128, 128, 128, 128, 128 }, .{ 238, 1, 255, 128, 128, 128, 128, 128, 128, 128, 128 } },
    },
};

/// RFC 6386 section 13.4: the probability of the "this entry is replaced" flag.
const coeff_update_probs = [4][8][3][11]u8{
    .{
        .{ .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 } },
        .{ .{ 176, 246, 255, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 223, 241, 252, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 249, 253, 253, 255, 255, 255, 255, 255, 255, 255, 255 } },
        .{ .{ 255, 244, 252, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 234, 254, 254, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 253, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 } },
        .{ .{ 255, 246, 254, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 239, 253, 254, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 254, 255, 254, 255, 255, 255, 255, 255, 255, 255, 255 } },
        .{ .{ 255, 248, 254, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 251, 255, 254, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 } },
        .{ .{ 255, 253, 254, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 251, 254, 254, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 254, 255, 254, 255, 255, 255, 255, 255, 255, 255, 255 } },
        .{ .{ 255, 254, 253, 255, 254, 255, 255, 255, 255, 255, 255 }, .{ 250, 255, 254, 255, 254, 255, 255, 255, 255, 255, 255 }, .{ 254, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 } },
        .{ .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 } },
    },
    .{
        .{ .{ 217, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 225, 252, 241, 253, 255, 255, 254, 255, 255, 255, 255 }, .{ 234, 250, 241, 250, 253, 255, 253, 254, 255, 255, 255 } },
        .{ .{ 255, 254, 255, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 223, 254, 254, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 238, 253, 254, 254, 255, 255, 255, 255, 255, 255, 255 } },
        .{ .{ 255, 248, 254, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 249, 254, 255, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 } },
        .{ .{ 255, 253, 255, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 247, 254, 255, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 } },
        .{ .{ 255, 253, 254, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 252, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 } },
        .{ .{ 255, 254, 254, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 253, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 } },
        .{ .{ 255, 254, 253, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 250, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 254, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 } },
        .{ .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 } },
    },
    .{
        .{ .{ 186, 251, 250, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 234, 251, 244, 254, 255, 255, 255, 255, 255, 255, 255 }, .{ 251, 251, 243, 253, 254, 255, 254, 255, 255, 255, 255 } },
        .{ .{ 255, 253, 254, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 236, 253, 254, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 251, 253, 253, 254, 254, 255, 255, 255, 255, 255, 255 } },
        .{ .{ 255, 254, 254, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 254, 254, 254, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 } },
        .{ .{ 255, 254, 255, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 254, 254, 255, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 254, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 } },
        .{ .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 254, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 } },
        .{ .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 } },
        .{ .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 } },
        .{ .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 } },
    },
    .{
        .{ .{ 248, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 250, 254, 252, 254, 255, 255, 255, 255, 255, 255, 255 }, .{ 248, 254, 249, 253, 255, 255, 255, 255, 255, 255, 255 } },
        .{ .{ 255, 253, 253, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 246, 253, 253, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 252, 254, 251, 254, 254, 255, 255, 255, 255, 255, 255 } },
        .{ .{ 255, 254, 252, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 248, 254, 253, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 253, 255, 254, 254, 255, 255, 255, 255, 255, 255, 255 } },
        .{ .{ 255, 251, 254, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 245, 251, 254, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 253, 253, 254, 255, 255, 255, 255, 255, 255, 255, 255 } },
        .{ .{ 255, 251, 253, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 252, 253, 254, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 255, 254, 255, 255, 255, 255, 255, 255, 255, 255, 255 } },
        .{ .{ 255, 252, 255, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 249, 255, 254, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 255, 255, 254, 255, 255, 255, 255, 255, 255, 255, 255 } },
        .{ .{ 255, 255, 253, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 250, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 } },
        .{ .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 254, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 }, .{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 } },
    },
};

/// RFC 6386 section 11.5: sub-block mode tree probabilities, indexed [mode above][mode left].
const kf_bmode_probs = [10][10][9]u8{
    .{
        .{ 231, 120, 48, 89, 115, 113, 120, 152, 112 }, .{ 152, 179, 64, 126, 170, 118, 46, 70, 95 },
        .{ 175, 69, 143, 80, 85, 82, 72, 155, 103 },    .{ 56, 58, 10, 171, 218, 189, 17, 13, 152 },
        .{ 144, 71, 10, 38, 171, 213, 144, 34, 26 },    .{ 114, 26, 17, 163, 44, 195, 21, 10, 173 },
        .{ 121, 24, 80, 195, 26, 62, 44, 64, 85 },      .{ 170, 46, 55, 19, 136, 160, 33, 206, 71 },
        .{ 63, 20, 8, 114, 114, 208, 12, 9, 226 },      .{ 81, 40, 11, 96, 182, 84, 29, 16, 36 },
    },
    .{
        .{ 134, 183, 89, 137, 98, 101, 106, 165, 148 }, .{ 72, 187, 100, 130, 157, 111, 32, 75, 80 },
        .{ 66, 102, 167, 99, 74, 62, 40, 234, 128 },    .{ 41, 53, 9, 178, 241, 141, 26, 8, 107 },
        .{ 104, 79, 12, 27, 217, 255, 87, 17, 7 },      .{ 74, 43, 26, 146, 73, 166, 49, 23, 157 },
        .{ 65, 38, 105, 160, 51, 52, 31, 115, 128 },    .{ 87, 68, 71, 44, 114, 51, 15, 186, 23 },
        .{ 47, 41, 14, 110, 182, 183, 21, 17, 194 },    .{ 66, 45, 25, 102, 197, 189, 23, 18, 22 },
    },
    .{
        .{ 88, 88, 147, 150, 42, 46, 45, 196, 205 }, .{ 43, 97, 183, 117, 85, 38, 35, 179, 61 },
        .{ 39, 53, 200, 87, 26, 21, 43, 232, 171 },  .{ 56, 34, 51, 104, 114, 102, 29, 93, 77 },
        .{ 107, 54, 32, 26, 51, 1, 81, 43, 31 },     .{ 39, 28, 85, 171, 58, 165, 90, 98, 64 },
        .{ 34, 22, 116, 206, 23, 34, 43, 166, 73 },  .{ 68, 25, 106, 22, 64, 171, 36, 225, 114 },
        .{ 34, 19, 21, 102, 132, 188, 16, 76, 124 }, .{ 62, 18, 78, 95, 85, 57, 50, 48, 51 },
    },
    .{
        .{ 193, 101, 35, 159, 215, 111, 89, 46, 111 }, .{ 60, 148, 31, 172, 219, 228, 21, 18, 111 },
        .{ 112, 113, 77, 85, 179, 255, 38, 120, 114 }, .{ 40, 42, 1, 196, 245, 209, 10, 25, 109 },
        .{ 100, 80, 8, 43, 154, 1, 51, 26, 71 },       .{ 88, 43, 29, 140, 166, 213, 37, 43, 154 },
        .{ 61, 63, 30, 155, 67, 45, 68, 1, 209 },      .{ 142, 78, 78, 16, 255, 128, 34, 197, 171 },
        .{ 41, 40, 5, 102, 211, 183, 4, 1, 221 },      .{ 51, 50, 17, 168, 209, 192, 23, 25, 82 },
    },
    .{
        .{ 125, 98, 42, 88, 104, 85, 117, 175, 82 }, .{ 95, 84, 53, 89, 128, 100, 113, 101, 45 },
        .{ 75, 79, 123, 47, 51, 128, 81, 171, 1 },   .{ 57, 17, 5, 71, 102, 57, 53, 41, 49 },
        .{ 115, 21, 2, 10, 102, 255, 166, 23, 6 },   .{ 38, 33, 13, 121, 57, 73, 26, 1, 85 },
        .{ 41, 10, 67, 138, 77, 110, 90, 47, 114 },  .{ 101, 29, 16, 10, 85, 128, 101, 196, 26 },
        .{ 57, 18, 10, 102, 102, 213, 34, 20, 43 },  .{ 117, 20, 15, 36, 163, 128, 68, 1, 26 },
    },
    .{
        .{ 138, 31, 36, 171, 27, 166, 38, 44, 229 }, .{ 67, 87, 58, 169, 82, 115, 26, 59, 179 },
        .{ 63, 59, 90, 180, 59, 166, 93, 73, 154 },  .{ 40, 40, 21, 116, 143, 209, 34, 39, 175 },
        .{ 57, 46, 22, 24, 128, 1, 54, 17, 37 },     .{ 47, 15, 16, 183, 34, 223, 49, 45, 183 },
        .{ 46, 17, 33, 183, 6, 98, 15, 32, 183 },    .{ 65, 32, 73, 115, 28, 128, 23, 128, 205 },
        .{ 40, 3, 9, 115, 51, 192, 18, 6, 223 },     .{ 87, 37, 9, 115, 59, 77, 64, 21, 47 },
    },
    .{
        .{ 104, 55, 44, 218, 9, 54, 53, 130, 226 }, .{ 64, 90, 70, 205, 40, 41, 23, 26, 57 },
        .{ 54, 57, 112, 184, 5, 41, 38, 166, 213 }, .{ 30, 34, 26, 133, 152, 116, 10, 32, 134 },
        .{ 75, 32, 12, 51, 192, 255, 160, 43, 51 }, .{ 39, 19, 53, 221, 26, 114, 32, 73, 255 },
        .{ 31, 9, 65, 234, 2, 15, 1, 118, 73 },     .{ 88, 31, 35, 67, 102, 85, 55, 186, 85 },
        .{ 56, 21, 23, 111, 59, 205, 45, 37, 192 }, .{ 55, 38, 70, 124, 73, 102, 1, 34, 98 },
    },
    .{
        .{ 102, 61, 71, 37, 34, 53, 31, 243, 192 },  .{ 69, 60, 71, 38, 73, 119, 28, 222, 37 },
        .{ 68, 45, 128, 34, 1, 47, 11, 245, 171 },   .{ 62, 17, 19, 70, 146, 85, 55, 62, 70 },
        .{ 75, 15, 9, 9, 64, 255, 184, 119, 16 },    .{ 37, 43, 37, 154, 100, 163, 85, 160, 1 },
        .{ 63, 9, 92, 136, 28, 64, 32, 201, 85 },    .{ 86, 6, 28, 5, 64, 255, 25, 248, 1 },
        .{ 56, 8, 17, 132, 137, 255, 55, 116, 128 }, .{ 58, 15, 20, 82, 135, 57, 26, 121, 40 },
    },
    .{
        .{ 164, 50, 31, 137, 154, 133, 25, 35, 218 }, .{ 51, 103, 44, 131, 131, 123, 31, 6, 158 },
        .{ 86, 40, 64, 135, 148, 224, 45, 183, 128 }, .{ 22, 26, 17, 131, 240, 154, 14, 1, 209 },
        .{ 83, 12, 13, 54, 192, 255, 68, 47, 28 },    .{ 45, 16, 21, 91, 64, 222, 7, 1, 197 },
        .{ 56, 21, 39, 155, 60, 138, 23, 102, 213 },  .{ 85, 26, 85, 85, 128, 128, 32, 146, 171 },
        .{ 18, 11, 7, 63, 144, 171, 4, 4, 246 },      .{ 35, 27, 10, 146, 174, 171, 12, 26, 128 },
    },
    .{
        .{ 190, 80, 35, 99, 180, 80, 126, 54, 45 },     .{ 85, 126, 47, 87, 176, 51, 41, 20, 32 },
        .{ 101, 75, 128, 139, 118, 146, 116, 128, 85 }, .{ 56, 41, 15, 176, 236, 85, 37, 9, 62 },
        .{ 146, 36, 19, 30, 171, 255, 97, 27, 20 },     .{ 71, 30, 17, 119, 118, 255, 17, 18, 138 },
        .{ 101, 38, 60, 138, 55, 70, 43, 26, 142 },     .{ 138, 45, 61, 62, 219, 1, 81, 188, 64 },
        .{ 32, 41, 20, 117, 151, 142, 20, 21, 163 },    .{ 112, 19, 12, 61, 195, 128, 48, 4, 24 },
    },
};

const dc_table = [128]u16{
    4,   5,   6,   7,   8,   9,   10,  10,  11,  12,  13,  14,  15,  16,  17,  17,
    18,  19,  20,  20,  21,  21,  22,  22,  23,  23,  24,  25,  25,  26,  27,  28,
    29,  30,  31,  32,  33,  34,  35,  36,  37,  37,  38,  39,  40,  41,  42,  43,
    44,  45,  46,  46,  47,  48,  49,  50,  51,  52,  53,  54,  55,  56,  57,  58,
    59,  60,  61,  62,  63,  64,  65,  66,  67,  68,  69,  70,  71,  72,  73,  74,
    75,  76,  76,  77,  78,  79,  80,  81,  82,  83,  84,  85,  86,  87,  88,  89,
    91,  93,  95,  96,  98,  100, 101, 102, 104, 106, 108, 110, 112, 114, 116, 118,
    122, 124, 126, 128, 130, 132, 134, 136, 138, 140, 143, 145, 148, 151, 154, 157,
};
const ac_table = [128]u16{
    4,   5,   6,   7,   8,   9,   10,  11,  12,  13,  14,  15,  16,  17,  18,  19,
    20,  21,  22,  23,  24,  25,  26,  27,  28,  29,  30,  31,  32,  33,  34,  35,
    36,  37,  38,  39,  40,  41,  42,  43,  44,  45,  46,  47,  48,  49,  50,  51,
    52,  53,  54,  55,  56,  57,  58,  60,  62,  64,  66,  68,  70,  72,  74,  76,
    78,  80,  82,  84,  86,  88,  90,  92,  94,  96,  98,  100, 102, 104, 106, 108,
    110, 112, 114, 116, 119, 122, 125, 128, 131, 134, 137, 140, 143, 146, 149, 152,
    155, 158, 161, 164, 167, 170, 173, 177, 181, 185, 189, 193, 197, 201, 205, 209,
    213, 217, 221, 225, 229, 234, 239, 245, 249, 254, 259, 264, 269, 274, 279, 284,
};

const zigzag = [16]u8{ 0, 1, 4, 8, 5, 2, 3, 6, 9, 12, 13, 10, 7, 11, 14, 15 };
/// Coefficient position -> probability band (one extra entry for "after the last").
const bands = [17]u8{ 0, 1, 2, 3, 6, 4, 5, 6, 6, 6, 6, 6, 6, 6, 6, 7, 0 };
const kf_ymode_probs = [4]u8{ 145, 156, 163, 128 };
const kf_uvmode_probs = [3]u8{ 142, 114, 183 };
/// Extra-bit probabilities of the token categories 3 to 6 (values from 11, 19, 35 and 67).
const cat_probs = [4][]const u8{
    &.{ 173, 148, 140 },
    &.{ 176, 155, 140, 135 },
    &.{ 180, 157, 141, 134, 130 },
    &.{ 254, 254, 243, 230, 196, 177, 153, 140, 133, 130, 129 },
};

/// Libwebp's quality scale: file size goes roughly with the cube of the
/// quantiser, so the index follows the cube root of the "compression".
const quality_to_qindex: [101]u8 = blk: {
    var t: [101]u8 = undefined;
    for (&t, 0..) |*o, quality| {
        const c = @as(f64, @floatFromInt(quality)) / 100.0;
        const linear = if (c < 0.75) c * (2.0 / 3.0) else 2.0 * c - 1.0;
        o.* = @intFromFloat(std.math.clamp(127.0 * (1.0 - std.math.cbrt(linear)), 0, 127));
    }
    break :blk t;
};

// ───────────────────────────── bit costs and trees ─────────────────────────────

/// Cost in 1/256 bit of an event whose probability is p/256.
const entropy_cost: [257]u16 = blk: {
    @setEvalBranchQuota(20_000);
    var t: [257]u16 = undefined;
    t[0] = 9 * 256;
    for (t[1..], 1..) |*o, p| o.* = @intFromFloat(@round(-256.0 * @log2(@as(f64, @floatFromInt(p)) / 256.0)));
    break :blk t;
};

/// `prob` is the probability, out of 256, that the bit is zero.
inline fn bitCost(bit: bool, prob: u8) u32 {
    return entropy_cost[if (bit) 256 - @as(usize, prob) else prob];
}

/// The decisions that code one symbol of a tree: which probability each uses and the bit taken.
const Path = struct { len: u8 = 0, node: [8]u8 = @splat(0), bit: [8]bool = @splat(false) };

/// Flattens a tree in the RFC's layout (pairs of entries; a positive entry is
/// the index of the next pair, anything else a negated symbol) into paths.
fn treePaths(comptime n: usize, comptime tree: [2 * (n - 1)]i8) [n]Path {
    var paths: [n]Path = undefined;
    walkTree(&tree, 0, .{}, &paths);
    return paths;
}

fn walkTree(comptime tree: []const i8, comptime at: usize, comptime prefix: Path, comptime paths: []Path) void {
    for (0..2) |bit| {
        var p = prefix;
        p.node[p.len] = @intCast(at / 2);
        p.bit[p.len] = bit == 1;
        p.len += 1;
        const next = tree[at + bit];
        if (next > 0) walkTree(tree, @intCast(next), p, paths) else paths[@intCast(-next)] = p;
    }
}

fn pathCost(path: Path, probs: []const u8) u16 {
    var cost: u16 = 0;
    for (path.node[0..path.len], path.bit[0..path.len]) |node, bit| cost += @intCast(bitCost(bit, probs[node]));
    return cost;
}

// Luma modes: DC, V (copy the row above), H (copy the column to the left), TM
// ("true motion": left + above - corner) and 4 = "sixteen 4x4 blocks".
const b_pred = 4;
const ymode_paths = treePaths(5, .{ -b_pred, 2, 4, 6, 0, -1, -2, -3 });
const uvmode_paths = treePaths(4, .{ 0, 2, -1, 4, -2, -3 });
// 4x4 modes: DC, TM, VE, HE, LD, RD, VR, VL, HD, HU.
const bmode_paths = treePaths(10, .{ 0, 2, -1, 4, -2, 6, 8, 12, -3, 10, -5, -6, -4, 14, -7, 16, -8, -9 });
/// The 4x4 mode a 16x16 mode stands for when it is the context of a neighbour.
const implied_bmode = [4]u8{ 0, 2, 3, 1 };

const ymode_cost: [5]u16 = blk: {
    var t: [5]u16 = undefined;
    for (&t, ymode_paths) |*o, path| o.* = pathCost(path, &kf_ymode_probs);
    break :blk t;
};
const uvmode_cost: [4]u16 = blk: {
    var t: [4]u16 = undefined;
    for (&t, uvmode_paths) |*o, path| o.* = pathCost(path, &kf_uvmode_probs);
    break :blk t;
};
/// Indexed [mode above][mode left][mode].
const bmode_cost: [10][10][10]u16 = blk: {
    @setEvalBranchQuota(100_000);
    var t: [10][10][10]u16 = undefined;
    for (&t, kf_bmode_probs) |*above, above_probs| for (above, above_probs) |*left, probs| {
        for (left, bmode_paths) |*o, path| o.* = pathCost(path, &probs);
    };
    break :blk t;
};

// ───────────────────────────── tokens ─────────────────────────────

// A token is one binary decision waiting for the arithmetic coder: bit 15 is
// the value; the rest is either `fixed` plus a constant probability, or the
// slot of an adaptive probability (a coefficient probability or the skip flag).
const fixed: u16 = 0x4000;
const n_coeff_probs = 4 * 8 * 3 * 11;
const skip_slot = n_coeff_probs;
const n_slots = n_coeff_probs + 1;
const max_level = 2047;
/// Upper bound on the tokens of one macroblock: 25 blocks of 16 coefficients,
/// each at most 2 + 5 tree decisions, 11 extra bits and a sign.
const max_mb_tokens = 25 * 16 * 19;

const default_probs: *const [n_coeff_probs]u8 = @ptrCast(&default_coeff_probs);
const update_probs: *const [n_coeff_probs]u8 = @ptrCast(&coeff_update_probs);

inline fn slotOf(block_type: usize, band: usize, ctx: usize) usize {
    return ((block_type * 8 + band) * 3 + ctx) * 11;
}

/// What follows "this coefficient is not zero" for a magnitude of 1 to 67:
/// tree decisions as node numbers relative to the slot, then fixed extra bits.
/// The entry for 67 lacks the eleven extra bits of the open-ended category.
const LevelCode = struct { len: u8 = 0, tokens: [10]u16 = @splat(0) };

const level_codes: [68]LevelCode = blk: {
    @setEvalBranchQuota(20_000);
    const add = struct {
        fn node(code: *LevelCode, bit: bool, n: u16) bool {
            code.tokens[code.len] = (@as(u16, @intFromBool(bit)) << 15) | n;
            code.len += 1;
            return bit;
        }
        fn extra(code: *LevelCode, bit: bool, prob: u8) void {
            _ = node(code, bit, fixed | prob);
        }
    };
    var codes: [68]LevelCode = undefined;
    codes[0] = .{};
    for (codes[1..], 1..) |*out, v| {
        var c: LevelCode = .{};
        if (add.node(&c, v > 1, 2)) {
            if (!add.node(&c, v > 4, 3)) {
                if (add.node(&c, v != 2, 4)) _ = add.node(&c, v == 4, 5);
            } else if (!add.node(&c, v > 10, 6)) {
                if (!add.node(&c, v > 6, 7)) {
                    add.extra(&c, v == 6, 159);
                } else {
                    add.extra(&c, v >= 9, 165);
                    add.extra(&c, v & 1 == 0, 145);
                }
            } else {
                const cat: usize = if (v < 19) 0 else if (v < 35) 1 else if (v < 67) 2 else 3;
                _ = add.node(&c, cat >= 2, 8);
                _ = add.node(&c, cat & 1 == 1, if (cat < 2) 9 else 10);
                if (cat < 3) {
                    const rest = v - ([3]usize{ 11, 19, 35 })[cat];
                    for (cat_probs[cat], 0..) |prob, i| add.extra(&c, (rest >> (cat + 2 - i)) & 1 == 1, prob);
                }
            }
        }
        out.* = c;
    }
    break :blk codes;
};

/// The boolean arithmetic coder of RFC 6386 section 7, writing into a list
/// whose capacity the caller has reserved (a decision never takes more than
/// one byte). `range` holds the coder's range minus one.
const BoolWriter = struct {
    out: *std.ArrayList(u8),
    start: usize,
    range: u32 = 254,
    value: u32 = 0,
    run: u32 = 0,
    pending: i32 = -8,

    inline fn put(w: *BoolWriter, bit: bool, prob: u32) void {
        const split = (w.range * prob) >> 8;
        if (bit) {
            w.value += split + 1;
            w.range -= split + 1;
        } else w.range = split;
        if (w.range < 127) {
            const shift: u5 = @clz(@as(u8, @intCast(w.range + 1)));
            w.range = ((w.range + 1) << shift) - 1;
            w.value <<= shift;
            w.pending += shift;
            if (w.pending > 0) w.flush();
        }
    }

    /// Moves one finished byte out; a run of 0xFF is held back until it is
    /// known whether a carry will ripple through it.
    fn flush(w: *BoolWriter) void {
        const s: u5 = @intCast(8 + w.pending);
        const bits = w.value >> s;
        w.value -= bits << s;
        w.pending -= 8;
        if (bits & 0xFF == 0xFF) {
            w.run += 1;
            return;
        }
        const carry = bits & 0x100 != 0;
        if (carry and w.out.items.len > w.start) w.out.items[w.out.items.len - 1] += 1;
        w.out.appendNTimesAssumeCapacity(if (carry) 0x00 else 0xFF, w.run);
        w.run = 0;
        w.out.appendAssumeCapacity(@truncate(bits));
    }

    /// An unsigned value, most significant bit first, at even odds.
    fn putBits(w: *BoolWriter, value: u32, count: u5) void {
        var i = count;
        while (i > 0) {
            i -= 1;
            w.put((value >> i) & 1 == 1, 128);
        }
    }

    fn replay(w: *BoolWriter, tokens: []const u16, probs: *const [n_slots]u8) void {
        for (tokens) |t| w.put(t & 0x8000 != 0, if (t & fixed != 0) t & 0xFF else probs[t & 0x7FF]);
    }

    fn finish(w: *BoolWriter) void {
        w.putBits(0, @intCast(9 - w.pending));
        w.pending = 0;
        w.flush();
    }
};

// ───────────────────────────── transforms ─────────────────────────────

const V16 = @Vector(16, i16);

inline fn load4x4(p: [*]const u8, stride: usize) @Vector(16, u8) {
    var b: [16]u8 = undefined;
    inline for (0..4) |r| b[r * 4 ..][0..4].* = p[r * stride ..][0..4].*;
    return b;
}

/// Sum of absolute Hadamard-transformed differences: a cheap stand-in for
/// what a 4x4 residue will cost after the real transform.
inline fn satd(a: @Vector(16, u8), b: @Vector(16, u8)) u32 {
    var v = @as(V16, a) - @as(V16, b);
    inline for (.{ 1, 2, 4, 8 }) |step| {
        comptime var partner: [16]i32 = undefined;
        comptime var sign: [16]i16 = undefined;
        comptime for (0..16) |i| {
            partner[i] = i ^ step;
            sign[i] = if (i & step == 0) 1 else -1;
        };
        v = @shuffle(i16, v, undefined, partner) + v * @as(V16, sign);
    }
    return @reduce(.Add, @as(@Vector(16, u32), @abs(v)));
}

fn sse(comptime n: usize, a: [*]const u8, a_stride: usize, b: [*]const u8, b_stride: usize) u32 {
    var sum: u32 = 0;
    for (0..n) |y| {
        const va: @Vector(n, u8) = a[y * a_stride ..][0..n].*;
        const vb: @Vector(n, u8) = b[y * b_stride ..][0..n].*;
        const d = @as(@Vector(n, i32), va) - @as(@Vector(n, i32), vb);
        sum += @intCast(@reduce(.Add, d * d));
    }
    return sum;
}

/// Forward 4x4 DCT of `src - ref`, scaled like the decoder's inverse expects.
fn fdct(src: [*]const u8, src_stride: usize, ref: [*]const u8, ref_stride: usize, out: *[16]i16) void {
    var tmp: [16]i32 = undefined;
    for (0..4) |i| {
        const s = src[i * src_stride ..][0..4];
        const r = ref[i * ref_stride ..][0..4];
        const d0 = @as(i32, s[0]) - r[0];
        const d1 = @as(i32, s[1]) - r[1];
        const d2 = @as(i32, s[2]) - r[2];
        const d3 = @as(i32, s[3]) - r[3];
        const a0 = d0 + d3;
        const a1 = d1 + d2;
        const a2 = d1 - d2;
        const a3 = d0 - d3;
        tmp[i * 4] = (a0 + a1) * 8;
        tmp[i * 4 + 1] = (a2 * 2217 + a3 * 5352 + 1812) >> 9;
        tmp[i * 4 + 2] = (a0 - a1) * 8;
        tmp[i * 4 + 3] = (a3 * 2217 - a2 * 5352 + 937) >> 9;
    }
    for (0..4) |i| {
        const a0 = tmp[i] + tmp[12 + i];
        const a1 = tmp[4 + i] + tmp[8 + i];
        const a2 = tmp[4 + i] - tmp[8 + i];
        const a3 = tmp[i] - tmp[12 + i];
        out[i] = @intCast((a0 + a1 + 7) >> 4);
        out[4 + i] = @intCast(((a2 * 2217 + a3 * 5352 + 12000) >> 16) + @intFromBool(a3 != 0));
        out[8 + i] = @intCast((a0 - a1 + 7) >> 4);
        out[12 + i] = @intCast((a3 * 2217 - a2 * 5352 + 51000) >> 16);
    }
}

inline fn mul1(a: i32) i32 {
    return ((a * 20091) >> 16) + a;
}

inline fn mul2(a: i32) i32 {
    return (a * 35468) >> 16;
}

/// The decoder's inverse DCT (RFC 6386 section 14.4), bit for bit, added to
/// `ref` and clamped into `dst`.
fn idctAdd(in: *const [16]i16, ref: [*]const u8, ref_stride: usize, dst: [*]u8, dst_stride: usize) void {
    var tmp: [16]i32 = undefined;
    for (0..4) |i| {
        const a = @as(i32, in[i]) + in[8 + i];
        const b = @as(i32, in[i]) - in[8 + i];
        const c = mul2(in[4 + i]) - mul1(in[12 + i]);
        const d = mul1(in[4 + i]) + mul2(in[12 + i]);
        tmp[i * 4] = a + d;
        tmp[i * 4 + 1] = b + c;
        tmp[i * 4 + 2] = b - c;
        tmp[i * 4 + 3] = a - d;
    }
    for (0..4) |y| {
        const dc = tmp[y] + 4;
        const a = dc + tmp[8 + y];
        const b = dc - tmp[8 + y];
        const c = mul2(tmp[4 + y]) - mul1(tmp[12 + y]);
        const d = mul1(tmp[4 + y]) + mul2(tmp[12 + y]);
        const r = ref[y * ref_stride ..][0..4];
        const o = dst[y * dst_stride ..][0..4];
        o[0] = clamp8(r[0] + ((a + d) >> 3));
        o[1] = clamp8(r[1] + ((b + c) >> 3));
        o[2] = clamp8(r[2] + ((b - c) >> 3));
        o[3] = clamp8(r[3] + ((a - d) >> 3));
    }
}

inline fn clamp8(v: i32) u8 {
    return @intCast(std.math.clamp(v, 0, 255));
}

/// Forward Walsh-Hadamard transform of the sixteen DC values of a 16x16 macroblock, in place.
fn fwht(dc: *[16]i16) void {
    var tmp: [16]i32 = undefined;
    for (0..4) |i| {
        const a0 = @as(i32, dc[i * 4]) + dc[i * 4 + 2];
        const a1 = @as(i32, dc[i * 4 + 1]) + dc[i * 4 + 3];
        const a2 = @as(i32, dc[i * 4 + 1]) - dc[i * 4 + 3];
        const a3 = @as(i32, dc[i * 4]) - dc[i * 4 + 2];
        tmp[i * 4] = a0 + a1;
        tmp[i * 4 + 1] = a3 + a2;
        tmp[i * 4 + 2] = a3 - a2;
        tmp[i * 4 + 3] = a0 - a1;
    }
    for (0..4) |i| {
        const a0 = tmp[i] + tmp[8 + i];
        const a1 = tmp[4 + i] + tmp[12 + i];
        const a2 = tmp[4 + i] - tmp[12 + i];
        const a3 = tmp[i] - tmp[8 + i];
        dc[i] = @intCast((a0 + a1) >> 1);
        dc[4 + i] = @intCast((a3 + a2) >> 1);
        dc[8 + i] = @intCast((a3 - a2) >> 1);
        dc[12 + i] = @intCast((a0 - a1) >> 1);
    }
}

/// The decoder's inverse WHT (RFC 6386 section 14.3), in place.
fn iwht(c: *[16]i16) void {
    var tmp: [16]i32 = undefined;
    for (0..4) |i| {
        const a0 = @as(i32, c[i]) + c[12 + i];
        const a1 = @as(i32, c[4 + i]) + c[8 + i];
        const a2 = @as(i32, c[4 + i]) - c[8 + i];
        const a3 = @as(i32, c[i]) - c[12 + i];
        tmp[i] = a0 + a1;
        tmp[8 + i] = a0 - a1;
        tmp[4 + i] = a3 + a2;
        tmp[12 + i] = a3 - a2;
    }
    for (0..4) |i| {
        const dc = tmp[i * 4] + 3;
        const a0 = dc + tmp[i * 4 + 3];
        const a1 = tmp[i * 4 + 1] + tmp[i * 4 + 2];
        const a2 = tmp[i * 4 + 1] - tmp[i * 4 + 2];
        const a3 = dc - tmp[i * 4 + 3];
        c[i * 4] = @intCast((a0 + a1) >> 3);
        c[i * 4 + 1] = @intCast((a3 + a2) >> 3);
        c[i * 4 + 2] = @intCast((a0 - a1) >> 3);
        c[i * 4 + 3] = @intCast((a3 - a2) >> 3);
    }
}

/// One quantiser (DC step for position 0, AC step for the rest) with its
/// fixed-point reciprocal and a rounding bias below one half, which zeroes
/// borderline coefficients: they cost more bits than they repair.
const Quant = struct {
    q: @Vector(16, i32),
    iq: @Vector(16, u32),
    bias: @Vector(16, u32),

    fn init(dc: u32, ac: u32, bias_dc: u32, bias_ac: u32) Quant {
        var q: [16]i32 = @splat(@intCast(ac));
        var iq: [16]u32 = @splat((1 << 17) / ac);
        var bias: [16]u32 = @splat(bias_ac << 9);
        q[0] = @intCast(dc);
        iq[0] = (1 << 17) / dc;
        bias[0] = bias_dc << 9;
        return .{ .q = q, .iq = iq, .bias = bias };
    }
};

/// Quantises raster-order coefficients, skipping the DC when `first` is 1.
/// `coef` is left holding what the decoder will dequantise to and `levels`
/// the quantised values in zigzag order. Returns 1 if any level is non-zero.
fn quantize(coef: *[16]i16, levels: *[16]i16, first: usize, m: *const Quant) u8 {
    const c: @Vector(16, i32) = @as(V16, coef.*);
    const magnitude = @min((@abs(c) * m.iq + m.bias) >> @splat(17), @as(@Vector(16, u32), @splat(max_level)));
    var level: @Vector(16, i32) = @intCast(magnitude);
    level = @select(i32, c < @as(@Vector(16, i32), @splat(0)), -level, level);
    if (first == 1) level[0] = 0;
    coef.* = @as(V16, @intCast(level * m.q));
    levels.* = @shuffle(i16, @as(V16, @intCast(level)), undefined, @as(@Vector(16, i32), zigzag));
    return @intFromBool(@reduce(.Or, level != @as(@Vector(16, i32), @splat(0))));
}

/// Zigzag index of the last non-zero level, or -1.
inline fn lastNonZero(levels: *const [16]i16) i32 {
    const mask: u16 = @bitCast(@as(V16, levels.*) != @as(V16, @splat(0)));
    return 15 - @as(i32, @clz(mask));
}

// ───────────────────────────── prediction ─────────────────────────────

/// Whole-block prediction (16x16 luma, 8x8 chroma) from the row above and the
/// column to the left of `rec`, which lie in a buffer whose out-of-frame
/// border already holds the values the decoder assumes (127 above, 129 left).
fn predict(comptime n: usize, mode: usize, rec: [*]const u8, stride: usize, has_top: bool, has_left: bool, out: *[n * n]u8) void {
    const top = rec - stride;
    switch (mode) {
        0 => {
            var sum: u32 = 0;
            var count: u32 = 0;
            if (has_top) {
                for (top[0..n]) |v| sum += v;
                count += n;
            }
            if (has_left) {
                for (0..n) |y| sum += (rec + y * stride - 1)[0];
                count += n;
            }
            @memset(out, if (count == 0) 128 else @intCast((sum + count / 2) / count));
        },
        1 => for (0..n) |y| @memcpy(out[y * n ..][0..n], top[0..n]),
        2 => for (0..n) |y| @memset(out[y * n ..][0..n], (rec + y * stride - 1)[0]),
        else => {
            const corner: i32 = (top - 1)[0];
            for (0..n) |y| {
                const base = @as(i32, (rec + y * stride - 1)[0]) - corner;
                for (out[y * n ..][0..n], top[0..n]) |*o, t| o.* = clamp8(base + t);
            }
        },
    }
}

/// For the eight directional 4x4 modes (VE, HE, LD, RD, VR, VL, HD, HU):
/// which smoothed edge sample each of the 16 pixels copies. With the edge `e`
/// running from the bottom of the left column, over the corner, to the end
/// of the row above (13 samples), entry i < 13 is the 1-2-1 average centred
/// on e[i], 13 + i the average of e[i] and e[i + 1], and 25 is e[0] itself.
const directional = [8][16]u8{
    .{ 5, 6, 7, 8, 5, 6, 7, 8, 5, 6, 7, 8, 5, 6, 7, 8 },
    .{ 3, 3, 3, 3, 2, 2, 2, 2, 1, 1, 1, 1, 0, 0, 0, 0 },
    .{ 6, 7, 8, 9, 7, 8, 9, 10, 8, 9, 10, 11, 9, 10, 11, 12 },
    .{ 4, 5, 6, 7, 3, 4, 5, 6, 2, 3, 4, 5, 1, 2, 3, 4 },
    .{ 17, 18, 19, 20, 4, 5, 6, 7, 3, 17, 18, 19, 2, 4, 5, 6 },
    .{ 18, 19, 20, 21, 6, 7, 8, 9, 19, 20, 21, 10, 7, 8, 9, 11 },
    .{ 16, 4, 5, 6, 15, 3, 16, 4, 14, 2, 15, 3, 13, 1, 14, 2 },
    .{ 15, 2, 14, 1, 14, 1, 13, 0, 13, 0, 25, 25, 25, 25, 25, 25 },
};

/// All ten 4x4 predictions (RFC 6386 section 12.3) from the block's edge:
/// e[0..4] is the left column bottom-up, e[4] the corner, e[5..13] the row
/// above continued four pixels to the right.
fn predict4(e: *const [13]u8) [10]@Vector(16, u8) {
    var out: [10]@Vector(16, u8) = undefined;
    var dc: u32 = 4;
    for (e[0..4], e[5..9]) |l, a| dc += @as(u32, l) + a;
    out[0] = @splat(@intCast(dc >> 3));
    var tm: [16]u8 = undefined;
    for (0..4) |y| {
        const base = @as(i32, e[3 - y]) - e[4];
        for (tm[y * 4 ..][0..4], e[5..9]) |*o, a| o.* = clamp8(base + a);
    }
    out[1] = tm;
    var smooth: [32]u8 = @splat(0);
    for (0..13) |i| {
        const before: u32 = e[if (i == 0) 0 else i - 1];
        const after: u32 = e[@min(i + 1, 12)];
        smooth[i] = @intCast((before + 2 * @as(u32, e[i]) + after + 2) >> 2);
        smooth[13 + i] = @intCast((e[i] + after + 1) >> 1);
    }
    smooth[25] = e[0];
    const samples: @Vector(32, u8) = smooth;
    inline for (directional, 2..) |from, mode| out[mode] = @shuffle(u8, samples, undefined, @as(@Vector(16, i32), from));
    return out;
}

// ───────────────────────────── the encoder ─────────────────────────────

const Encoder = struct {
    img: Image,
    mbw: usize,
    mbh: usize,
    slab: []u8,
    /// The macroblock row being coded, as YUV 4:2:0 padded to whole macroblocks.
    y: []u8,
    u: []u8,
    v: []u8,
    y_stride: usize,
    c_stride: usize,
    /// Reconstruction of the macroblock row being coded: line 0 is the last
    /// line of the row above, column 0 the border left of the frame, and luma
    /// has four more columns on the right for the last block's "above right".
    rec_y: []u8,
    rec_u: []u8,
    rec_v: []u8,
    rec_y_stride: usize,
    rec_c_stride: usize,
    /// "Had non-zero coefficients" for the blocks above and to the left:
    /// four luma columns/rows, two each for U and V, then the DC (Y2) block.
    top_nz: [][9]u8,
    left_nz: [9]u8 = @splat(0),
    /// 4x4 modes of the blocks above and to the left, the context for coding modes.
    top_modes: []u8,
    left_modes: [4]u8 = @splat(0),
    /// Chroma DC rounding errors (halved) still to be diffused, per plane.
    top_dc_error: [][2][2]i8,
    left_dc_error: [2][2]i8 = @splat(@splat(0)),

    qindex: u8,
    uv_delta: u8,
    quant: [3]Quant, // luma, luma DC (Y2), chroma
    lambda: u64, // distortion per bit, times 16
    lambda_satd: u32,
    limits: Limits,
    mode_budget: u64 = 0, // 1/256 bits left for 4x4 modes in the first partition
    /// Set when the tokens outgrew their buffer and were dropped: this pass only counts.
    overflowed: bool = false,
    /// Set once tokens have been coded with `probs`, which must then stay as they are.
    settled: bool = false,
    /// The token partition so far, and the coder writing it.
    coded: std.ArrayList(u8) = .empty,
    second: BoolWriter = .{ .out = undefined, .start = 0 },
    probs: [n_slots]u8 = undefined,
    stats: [n_slots][2]u32 = @splat(.{ 0, 0 }),
    /// Cost of a level (0 to 67 and beyond) at [block type][band][context],
    /// including the "not the end of the block" decision that precedes it
    /// whenever the context is not zero.
    level_cost: [4][8][3][68]u16 = undefined,
    eob_cost: [4][8][3]u16 = undefined,
    more_cost: [4][8][3]u16 = undefined,
    tokens: std.ArrayList(u16) = .empty,
    mode_tokens: std.ArrayList(u16) = .empty,

    fn init(gpa: Allocator, img: Image, quality: u8, limits: Limits) Error!Encoder {
        const mbw = (@as(usize, img.width) + 15) / 16;
        const mbh = (@as(usize, img.height) + 15) / 16;
        const y_stride = mbw * 16;
        const c_stride = mbw * 8;
        const y_size = y_stride * 16;
        const c_size = c_stride * 8;
        const rec_y_size = (y_stride + 5) * 17;
        const rec_c_size = (c_stride + 1) * 9;
        const slab = try gpa.alloc(u8, y_size + 2 * c_size + rec_y_size + 2 * rec_c_size + mbw * (9 + 4 + 4));
        var rest = slab;
        const take = struct {
            fn take(from: *[]u8, n: usize) []u8 {
                defer from.* = from.*[n..];
                return from.*[0..n];
            }
        }.take;

        const qindex = quality_to_qindex[@min(quality, 100)];
        const dc: u32 = dc_table[qindex];
        const ac: u32 = ac_table[qindex];
        // Chroma gets a slightly finer quantiser: its errors are spread over
        // 2x2 pixels and amplified on the way back to RGB.
        const uv_delta: u8 = @intCast(@min(8, @as(u32, qindex) * 3 / 8));
        var e: Encoder = .{
            .img = img,
            .mbw = mbw,
            .mbh = mbh,
            .slab = slab,
            .y = take(&rest, y_size),
            .u = take(&rest, c_size),
            .v = take(&rest, c_size),
            .y_stride = y_stride,
            .c_stride = c_stride,
            .rec_y = take(&rest, rec_y_size),
            .rec_u = take(&rest, rec_c_size),
            .rec_v = take(&rest, rec_c_size),
            .rec_y_stride = y_stride + 5,
            .rec_c_stride = c_stride + 1,
            .top_nz = @ptrCast(take(&rest, mbw * 9)),
            .top_modes = take(&rest, mbw * 4),
            .top_dc_error = @ptrCast(take(&rest, mbw * 4)),
            .qindex = qindex,
            .quant = .{
                .init(dc, ac, 96, 110),
                .init(dc * 2, @max(8, ac * 155 / 100), 96, 108),
                .init(@min(dc_table[qindex - uv_delta], 132), ac_table[qindex - uv_delta], 110, 115),
            },
            .uv_delta = uv_delta,
            .lambda = ac * ac / 4,
            .lambda_satd = ac * 2,
            .limits = limits,
        };
        e.probs[0..n_coeff_probs].* = default_probs.*;
        e.probs[skip_slot] = 255;
        e.updateCosts();
        e.restart();
        return e;
    }

    /// Back to "no macroblock coded yet", keeping statistics and probabilities.
    fn restart(e: *Encoder) void {
        for ([_][]u8{ e.rec_y, e.rec_u, e.rec_v }, [_]usize{ e.rec_y_stride, e.rec_c_stride, e.rec_c_stride }) |plane, stride| {
            @memset(plane[0..stride], 127);
            var at = stride;
            while (at < plane.len) : (at += stride) plane[at] = 129;
        }
        @memset(std.mem.sliceAsBytes(e.top_nz), 0);
        @memset(e.top_modes, 0);
        @memset(std.mem.sliceAsBytes(e.top_dc_error), 0);
        e.tokens.clearRetainingCapacity();
        e.mode_tokens.clearRetainingCapacity();
        e.mode_budget = @as(u64, e.limits.mode_budget) * 8 * 256;
    }

    fn deinit(e: *Encoder, gpa: Allocator) void {
        e.tokens.deinit(gpa);
        e.coded.deinit(gpa);
        e.mode_tokens.deinit(gpa);
        gpa.free(e.slab);
    }

    /// Converts one row of macroblocks to YUV 4:2:0 with the BT.601
    /// studio-range matrix libwebp uses; chroma is the average of each 2x2
    /// block. Edge pixels are repeated out to whole macroblocks.
    fn importRow(e: *Encoder, mby: usize) void {
        const w: usize = e.img.width;
        const h: usize = e.img.height;
        const nch: usize = e.img.channels;
        for (0..16) |r| {
            const src = e.img.pixels[@min(mby * 16 + r, h - 1) * w * nch ..][0 .. w * nch];
            const row = e.y[r * e.y_stride ..][0..e.y_stride];
            if (nch == 1) {
                for (row[0..w], src) |*o, g| o.* = @intCast((56318 * @as(u32, g) + (16 << 16) + 32768) >> 16);
            } else for (row[0..w], 0..) |*o, x| {
                const p = src[x * nch ..][0..3];
                o.* = @intCast((16839 * @as(u32, p[0]) + 33059 * @as(u32, p[1]) + 6420 * @as(u32, p[2]) + (16 << 16) + 32768) >> 16);
            }
            @memset(row[w..], row[w - 1]);
        }
        if (nch == 1) {
            @memset(e.u, 128);
            @memset(e.v, 128);
            return;
        }
        const cw = (w + 1) / 2;
        for (0..8) |r| {
            const y = @min(mby * 8 + r, (h - 1) / 2) * 2;
            const rows = [2][]const u8{ e.img.pixels[y * w * nch ..][0 .. w * nch], e.img.pixels[@min(y + 1, h - 1) * w * nch ..][0 .. w * nch] };
            const u_row = e.u[r * e.c_stride ..][0..e.c_stride];
            const v_row = e.v[r * e.c_stride ..][0..e.c_stride];
            for (0..cw) |x| {
                var sum: [3]i32 = .{ 0, 0, 0 };
                for (rows) |src| for ([2]usize{ x * 2, @min(x * 2 + 1, w - 1) }) |sx| {
                    inline for (0..3) |k| sum[k] += src[sx * nch + k];
                };
                const bias = (128 << 18) + (1 << 17);
                u_row[x] = clamp8((-9719 * sum[0] - 19081 * sum[1] + 28800 * sum[2] + bias) >> 18);
                v_row[x] = clamp8((28800 * sum[0] - 24116 * sum[1] - 4684 * sum[2] + bias) >> 18);
            }
            @memset(u_row[cw..], u_row[cw - 1]);
            @memset(v_row[cw..], v_row[cw - 1]);
        }
    }

    // ── probabilities and costs ──

    /// Sets every probability to what the statistics so far suggest, wherever
    /// that saves more bits than signalling the change in the header costs.
    fn adaptProbs(e: *Encoder) void {
        for (e.probs[0..n_coeff_probs], e.stats[0..n_coeff_probs], default_probs, update_probs) |*prob, counts, old, update| {
            const zeros: u64 = counts[0];
            const ones: u64 = counts[1];
            prob.* = old;
            if (zeros + ones == 0) continue;
            const new = estimate(zeros, ones);
            const keep = zeros * bitCost(false, old) + ones * bitCost(true, old) + bitCost(false, update);
            const change = zeros * bitCost(false, new) + ones * bitCost(true, new) + bitCost(true, update) + 8 * 256;
            if (change < keep) prob.* = new;
        }
        e.probs[skip_slot] = estimate(e.stats[skip_slot][0], e.stats[skip_slot][1]);
    }

    fn estimate(zeros: u64, ones: u64) u8 {
        const total = zeros + ones;
        return if (total == 0) 255 else @intCast(std.math.clamp((zeros * 256 + total / 2) / total, 1, 255));
    }

    fn updateCosts(e: *Encoder) void {
        for (0..4) |t| for (0..8) |band| for (0..3) |ctx| {
            const p = e.probs[slotOf(t, band, ctx)..][0..11];
            e.eob_cost[t][band][ctx] = @intCast(bitCost(false, p[0]));
            e.more_cost[t][band][ctx] = @intCast(bitCost(true, p[0]));
            const table = &e.level_cost[t][band][ctx];
            const more = if (ctx > 0) bitCost(true, p[0]) else 0;
            table[0] = @intCast(more + bitCost(false, p[1]));
            for (table[1..], level_codes[1..]) |*o, code| {
                var cost = more + bitCost(true, p[1]) + 256; // the sign
                for (code.tokens[0..code.len]) |tk| {
                    cost += bitCost(tk & 0x8000 != 0, if (tk & fixed != 0) @truncate(tk) else p[tk & 0xF]);
                }
                o.* = @intCast(@min(cost, 65535));
            }
            table[67] +|= 11 * 256; // roughly, the open-ended category's extra bits
        };
    }

    /// Estimated size in 1/256 bit of a block's tokens (see `putCoeffs`).
    fn blockCost(e: *const Encoder, levels: *const [16]i16, first: usize, block_type: usize, ctx0: usize) u32 {
        const last = lastNonZero(levels);
        if (last < first) return e.eob_cost[block_type][bands[first]][ctx0];
        const costs = &e.level_cost[block_type];
        var cost: u32 = if (ctx0 == 0) e.more_cost[block_type][bands[first]][0] else 0;
        var ctx = ctx0;
        var n = first;
        while (n <= last) : (n += 1) {
            const v: usize = @min(@abs(levels[n]), 67);
            cost += costs[bands[n]][ctx][v];
            ctx = @min(v, 2);
        }
        if (last < 15) cost += e.eob_cost[block_type][bands[n]][ctx];
        return cost;
    }

    /// Quantises a block (see `quantize`), then drops trailing +-1 levels for
    /// as long as the bits that saves outweigh the error it adds. Returns the
    /// estimated rate; `nz` receives 1 if any level is left.
    fn quantizeBlock(e: *const Encoder, coef: *[16]i16, levels: *[16]i16, first: usize, block_type: usize, ctx: usize, nz: *u8) u32 {
        const wanted = coef.*;
        _ = quantize(coef, levels, first, &e.quant[([4]usize{ 0, 1, 2, 0 })[block_type]]);
        var rate = e.blockCost(levels, first, block_type, ctx);
        var last = lastNonZero(levels);
        // A coefficient error of 1 is a pixel error of 1/2 (1/4 through the second transform).
        const weight: u64 = ([4]u64{ 1024, 256, 4096, 1024 })[block_type];
        while (last >= first and @abs(levels[@intCast(last)]) == 1) : (last = lastNonZero(levels)) {
            const n: usize = @intCast(last);
            const j = zigzag[n];
            const level = levels[n];
            levels[n] = 0;
            const trimmed = e.blockCost(levels, first, block_type, ctx);
            const kept = @as(i32, wanted[j]) - coef[j];
            const added: u64 = @intCast(@max(0, @as(i32, wanted[j]) * wanted[j] - kept * kept));
            if (trimmed >= rate or added * weight >= (rate - trimmed) * e.lambda) {
                levels[n] = level;
                break;
            }
            coef[j] = 0;
            rate = trimmed;
        }
        nz.* = @intFromBool(last >= first);
        return rate;
    }

    // ── token output ──

    inline fn token(e: *Encoder, list: *std.ArrayList(u16), bit: bool, slot: usize) bool {
        e.stats[slot][@intFromBool(bit)] +|= 1;
        list.appendAssumeCapacity(@intCast((@as(usize, @intFromBool(bit)) << 15) | slot));
        return bit;
    }

    /// Records one block's coefficients (RFC 6386 section 13): for each
    /// position "more to come?" (unless the previous level was zero), "non
    /// zero?", then the magnitude and sign. Returns 1 if anything was non-zero.
    fn putCoeffs(e: *Encoder, levels: *const [16]i16, first: usize, block_type: usize, ctx0: usize) u8 {
        const last = lastNonZero(levels);
        var n = first;
        var slot = slotOf(block_type, bands[n], ctx0);
        if (!e.token(&e.tokens, last >= first, slot)) return 0;
        while (true) {
            const level = levels[n];
            n += 1;
            const v: u32 = @abs(level);
            if (!e.token(&e.tokens, v != 0, slot + 1)) {
                slot = slotOf(block_type, bands[n], 0);
                continue;
            }
            const code = &level_codes[@min(v, 67)];
            for (code.tokens[0..code.len]) |tk| {
                if (tk & fixed == 0) e.stats[slot + (tk & 0xF)][tk >> 15] +|= 1;
                e.tokens.appendAssumeCapacity(if (tk & fixed == 0) tk + @as(u16, @intCast(slot)) else tk);
            }
            if (v >= 67) for (cat_probs[3], 0..) |prob, i| {
                e.tokens.appendAssumeCapacity(@intCast((((v - 67) >> @intCast(10 - i)) & 1) << 15 | fixed | prob));
            };
            e.tokens.appendAssumeCapacity(@as(u16, @intFromBool(level < 0)) << 15 | fixed | 128);
            slot = slotOf(block_type, bands[n], if (v == 1) 1 else 2);
            if (n == 16 or !e.token(&e.tokens, n <= last, slot)) return 1;
        }
    }

    fn putMode(e: *Encoder, path: Path, probs: []const u8) void {
        for (path.node[0..path.len], path.bit[0..path.len]) |node, bit| {
            e.mode_tokens.appendAssumeCapacity(@as(u16, @intFromBool(bit)) << 15 | fixed | probs[node]);
        }
    }

    // ── macroblocks ──

    inline fn score(e: *const Encoder, distortion: u32, rate: u32) u64 {
        return @as(u64, distortion) * (256 * 16) + rate * e.lambda;
    }

    /// Codes the luma of one macroblock as a single 16x16 prediction: the
    /// sixteen DCs go through a second (Walsh-Hadamard) transform as the Y2
    /// block. Returns the estimated rate; the reconstruction lands in `rec`.
    fn code16(e: *const Encoder, src: [*]const u8, pred: *const [256]u8, rec: *[256]u8, y2: *[16]i16, levels: *[16][16]i16, top_nz: *const [9]u8) u32 {
        var coef: [16][16]i16 = undefined;
        var dc: [16]i16 = undefined;
        for (&coef, &dc, 0..) |*c, *d, b| {
            const at = (b >> 2) * 4 * 16 + (b & 3) * 4;
            fdct(src + (b >> 2) * 4 * e.y_stride + (b & 3) * 4, e.y_stride, pred[at..].ptr, 16, c);
            d.* = c[0];
        }
        fwht(&dc);
        var nz: u8 = 0;
        var rate = e.quantizeBlock(&dc, y2, 0, 1, top_nz[8] + e.left_nz[8], &nz);
        iwht(&dc);
        var above = top_nz[0..4].*;
        var left = e.left_nz[0..4].*;
        for (&coef, levels, dc, 0..) |*c, *lv, d, b| {
            rate += e.quantizeBlock(c, lv, 1, 0, above[b & 3] + left[b >> 2], &nz);
            above[b & 3] = nz;
            left[b >> 2] = nz;
            c[0] = d;
            const at = (b >> 2) * 4 * 16 + (b & 3) * 4;
            idctAdd(c, pred[at..].ptr, 16, rec[at..].ptr, 16);
        }
        return rate;
    }

    /// Codes the luma as sixteen 4x4 blocks, each with the best of the ten
    /// modes, reconstructing in place because every block predicts from the
    /// ones before it. Returns null as soon as the score passes `limit`.
    fn code4(e: *const Encoder, src: [*]const u8, rec: [*]u8, modes: *[16]u8, levels: *[16][16]i16, top_nz: *const [9]u8, top_modes: *const [4]u8, limit: u64) ?u64 {
        const stride = e.rec_y_stride;
        var rate: u32 = ymode_cost[b_pred];
        var distortion: u32 = 0;
        var above_nz = top_nz[0..4].*;
        var left_nz = e.left_nz[0..4].*;
        var above_modes = top_modes.*;
        var left_modes = e.left_modes;
        for (modes, levels, 0..) |*mode, *lv, b| {
            const bx = b & 3;
            const by = b >> 2;
            const s = src + by * 4 * e.y_stride + bx * 4;
            const p = rec + by * 4 * stride + bx * 4;
            var edge: [13]u8 = undefined;
            inline for (0..4) |i| edge[i] = (p + (3 - i) * stride - 1)[0];
            edge[4..9].* = (p - stride - 1)[0..5].*;
            // Blocks below the top right one cannot see the next macroblock
            // either: they reuse the pixels above the macroblock's corner.
            edge[9..13].* = if (bx == 3 and by > 0) (rec - stride + 16)[0..4].* else (p - stride + 4)[0..4].*;
            const preds = predict4(&edge);
            const pixels = load4x4(s, e.y_stride);
            const mode_costs = &bmode_cost[above_modes[bx]][left_modes[by]];
            var costs: [10]u32 = undefined;
            for (&costs, preds, mode_costs) |*cost, pred, mode_cost| cost.* = satd(pixels, pred) * 4 + ((mode_cost * e.lambda_satd) >> 8);
            var best: u64 = std.math.maxInt(u64);
            var best_rate: u32 = 0;
            var best_distortion: u32 = 0;
            var nz: u8 = 0;
            var best_rec: [16]u8 = undefined;
            for (0..i4_candidates) |_| {
                const m = std.mem.indexOfMin(u32, &costs);
                costs[m] = std.math.maxInt(u32);
                const pred: [16]u8 = preds[m];
                var coef: [16]i16 = undefined;
                var try_levels: [16]i16 = undefined;
                var try_rec: [16]u8 = undefined;
                fdct(s, e.y_stride, &pred, 4, &coef);
                var try_nz: u8 = 0;
                const try_rate = mode_costs[m] + e.quantizeBlock(&coef, &try_levels, 0, 3, above_nz[bx] + left_nz[by], &try_nz);
                idctAdd(&coef, &pred, 4, &try_rec, 4);
                const try_distortion = sse(4, s, e.y_stride, &try_rec, 4);
                const total = e.score(try_distortion, try_rate);
                if (total < best) {
                    best = total;
                    best_rate = try_rate;
                    best_distortion = try_distortion;
                    nz = try_nz;
                    best_rec = try_rec;
                    mode.* = @intCast(m);
                    lv.* = try_levels;
                }
            }
            inline for (0..4) |r| (p + r * stride)[0..4].* = best_rec[r * 4 ..][0..4].*;
            rate += best_rate;
            distortion += best_distortion;
            if (e.score(distortion, rate) >= limit) return null;
            above_nz[bx] = nz;
            left_nz[by] = nz;
            above_modes[bx] = mode.*;
            left_modes[by] = mode.*;
        }
        return e.score(distortion, rate);
    }

    fn encodeMacroblock(e: *Encoder, mbx: usize, mby: usize) void {
        const has_top = mby > 0;
        const has_left = mbx > 0;
        const src = e.y.ptr + mbx * 16;
        const rec = e.rec_y.ptr + e.rec_y_stride + 1 + mbx * 16;
        const top_nz = &e.top_nz[mbx];
        const top_modes = e.top_modes[mbx * 4 ..][0..4];

        // Luma as one 16x16 block: the mode with the smallest transformed residue.
        var pred16: [256]u8 = undefined;
        var ymode: usize = 0;
        var best: u32 = std.math.maxInt(u32);
        for (0..4) |m| {
            var pred: [256]u8 = undefined;
            predict(16, m, rec, e.rec_y_stride, has_top, has_left, &pred);
            var cost = (ymode_cost[m] * e.lambda_satd) >> 8;
            for (0..16) |b| {
                const at = (b >> 2) * 4 * 16 + (b & 3) * 4;
                cost += 4 * satd(load4x4(src + (b >> 2) * 4 * e.y_stride + (b & 3) * 4, e.y_stride), load4x4(pred[at..].ptr, 16));
            }
            if (cost < best) {
                best = cost;
                ymode = m;
                pred16 = pred;
            }
        }
        var rec16: [256]u8 = undefined;
        var y2: [16]i16 = undefined;
        var y_levels: [16][16]i16 = undefined;
        const rate16 = e.code16(src, &pred16, &rec16, &y2, &y_levels, top_nz) + ymode_cost[ymode];
        const score16 = e.score(sse(16, src, e.y_stride, &rec16, 16), rate16);

        // Luma as sixteen 4x4 blocks, if the first partition has room for their modes.
        var modes: [16]u8 = undefined;
        var levels4: [16][16]i16 = undefined;
        const room = e.mode_budget > (e.mbw * e.mbh - (mby * e.mbw + mbx)) * (8 * 256) + 16 * 9 * 256;
        if (room and e.code4(src, rec, &modes, &levels4, top_nz, top_modes, score16) != null) {
            ymode = b_pred;
            y_levels = levels4;
        } else {
            for (0..16) |y| (rec + y * e.rec_y_stride)[0..16].* = rec16[y * 16 ..][0..16].*;
            @memset(&modes, implied_bmode[ymode]);
        }

        // Chroma: one mode for both planes.
        const csrc = [2][*]const u8{ e.u.ptr + mbx * 8, e.v.ptr + mbx * 8 };
        const crec = [2][*]u8{ e.rec_u.ptr + e.rec_c_stride + 1 + mbx * 8, e.rec_v.ptr + e.rec_c_stride + 1 + mbx * 8 };
        var cpred: [2][64]u8 = undefined;
        var uvmode: usize = 0;
        best = std.math.maxInt(u32);
        for (0..4) |m| {
            var pred: [2][64]u8 = undefined;
            var cost = (uvmode_cost[m] * e.lambda_satd) >> 8;
            for (&pred, csrc, crec) |*p, s, r| {
                predict(8, m, r, e.rec_c_stride, has_top, has_left, p);
                for (0..4) |b| {
                    const at = (b >> 1) * 4 * 8 + (b & 1) * 4;
                    cost += 4 * satd(load4x4(s + (b >> 1) * 4 * e.c_stride + (b & 1) * 4, e.c_stride), load4x4(p[at..].ptr, 8));
                }
            }
            if (cost < best) {
                best = cost;
                uvmode = m;
                cpred = pred;
            }
        }
        // The DC rounding error of each chroma block is passed on to the
        // blocks to its right and below (as libwebp does, 8/16 and 7/16), or
        // flat areas would keep whatever tint the first block rounded to.
        var uv_levels: [8][16]i16 = undefined;
        var uv_above = top_nz[4..8].*;
        var uv_left = e.left_nz[4..8].*;
        var dc_error: [4]i32 = undefined;
        for (&uv_levels, 0..) |*lv, i| {
            const plane = i >> 2;
            const b = i & 3;
            const top_error = &e.top_dc_error[mbx][plane];
            const left_error = &e.left_dc_error[plane];
            const at = (b >> 1) * 4 * 8 + (b & 1) * 4;
            const offset = (b >> 1) * 4 * e.rec_c_stride + (b & 1) * 4;
            var coef: [16]i16 = undefined;
            fdct(csrc[plane] + (b >> 1) * 4 * e.c_stride + (b & 1) * 4, e.c_stride, cpred[plane][at..].ptr, 8, &coef);
            const from_above = if (b < 2) top_error[b] else dc_error[b - 2];
            const from_left = if (b & 1 == 0) left_error[b >> 1] else dc_error[b - 1];
            coef[0] += @intCast((7 * from_above + 8 * from_left) >> 3);
            const wanted = coef[0];
            var nz: u8 = 0;
            _ = e.quantizeBlock(&coef, lv, 0, 2, uv_above[plane * 2 + (b & 1)] + uv_left[plane * 2 + (b >> 1)], &nz);
            dc_error[b] = std.math.clamp((@as(i32, wanted) - coef[0]) >> 1, -127, 127);
            if (b == 3) {
                top_error.* = .{ @intCast(dc_error[2]), @intCast(dc_error[3]) };
                left_error.* = .{ @intCast(dc_error[1]), @intCast(dc_error[3]) };
            }
            uv_above[plane * 2 + (b & 1)] = nz;
            uv_left[plane * 2 + (b >> 1)] = nz;
            idctAdd(&coef, cpred[plane][at..].ptr, 8, crec[plane] + offset, e.rec_c_stride);
        }

        // Prediction modes go to the first partition...
        const zero: V16 = @splat(0);
        var any = if (ymode != b_pred) @reduce(.Or, @as(V16, y2) != zero) else false;
        for (y_levels) |lv| any = any or @reduce(.Or, @as(V16, lv) != zero);
        for (uv_levels) |lv| any = any or @reduce(.Or, @as(V16, lv) != zero);
        _ = e.token(&e.mode_tokens, !any, skip_slot);
        e.putMode(ymode_paths[ymode], &kf_ymode_probs);
        var mode_bits: u64 = ymode_cost[ymode] + uvmode_cost[uvmode] + 256;
        if (ymode == b_pred) for (modes, 0..) |mode, b| {
            const above = if (b < 4) top_modes[b] else modes[b - 4];
            const left = if (b & 3 == 0) e.left_modes[b >> 2] else modes[b - 1];
            e.putMode(bmode_paths[mode], &kf_bmode_probs[above][left]);
            mode_bits += bmode_cost[above][left][mode];
        };
        e.putMode(uvmode_paths[uvmode], &kf_uvmode_probs);
        e.mode_budget -|= mode_bits;
        top_modes.* = modes[12..16].*;
        e.left_modes = .{ modes[3], modes[7], modes[11], modes[15] };

        // ... and the residue to the second, unless there is none.
        if (!any) {
            const dc_nz = [2]u8{ top_nz[8], e.left_nz[8] };
            top_nz.* = @splat(0);
            e.left_nz = @splat(0);
            if (ymode == b_pred) {
                top_nz[8] = dc_nz[0];
                e.left_nz[8] = dc_nz[1];
            }
            return;
        }
        if (ymode != b_pred) {
            const nz = e.putCoeffs(&y2, 0, 1, top_nz[8] + e.left_nz[8]);
            top_nz[8] = nz;
            e.left_nz[8] = nz;
        }
        const first: usize = @intFromBool(ymode != b_pred);
        for (&y_levels, 0..) |*lv, b| {
            const nz = e.putCoeffs(lv, first, if (first == 1) 0 else 3, top_nz[b & 3] + e.left_nz[b >> 2]);
            top_nz[b & 3] = nz;
            e.left_nz[b >> 2] = nz;
        }
        for (&uv_levels, 0..) |*lv, i| {
            const column = 4 + (i >> 2) * 2 + (i & 1);
            const row = 4 + (i >> 2) * 2 + ((i >> 1) & 1);
            const nz = e.putCoeffs(lv, 0, 2, top_nz[column] + e.left_nz[row]);
            top_nz[column] = nz;
            e.left_nz[row] = nz;
        }
    }

    /// Codes every macroblock; and once more if the tokens did not fit in memory.
    fn encodeFrame(e: *Encoder, gpa: Allocator) Error!void {
        try e.pass(gpa);
        if (!e.overflowed) return;
        e.adaptProbs();
        e.updateCosts();
        e.settled = true;
        e.restart();
        try e.pass(gpa);
    }

    fn pass(e: *Encoder, gpa: Allocator) Error!void {
        const refresh = @max(64, e.mbw * e.mbh / 8);
        var until_refresh = refresh;
        for (0..e.mbh) |mby| {
            e.left_nz = @splat(0);
            e.left_modes = @splat(0);
            e.left_dc_error = @splat(@splat(0));
            e.importRow(mby);
            for (0..e.mbw) |mbx| {
                try e.tokens.ensureUnusedCapacity(gpa, max_mb_tokens);
                try e.mode_tokens.ensureUnusedCapacity(gpa, 128);
                e.encodeMacroblock(mbx, mby);
                if (e.tokens.items.len >= e.limits.token_buffer) {
                    if (e.settled) try e.flushTokens(gpa) else {
                        // Too many to keep: go on counting, and code the picture again afterwards.
                        e.overflowed = true;
                        e.tokens.clearRetainingCapacity();
                        e.mode_tokens.clearRetainingCapacity();
                    }
                }
                until_refresh -= 1;
                if (until_refresh == 0) {
                    // Cost the rest of the picture with what its start looked like.
                    until_refresh = refresh;
                    if (!e.settled) e.adaptProbs();
                    e.updateCosts();
                }
            }
            // The last line becomes "the row above", borders included: its
            // left border (129) is the next row's corner, and the pixels past
            // the right edge repeat the last one.
            const luma_width = e.rec_y_stride - 4;
            @memcpy(e.rec_y[0..luma_width], e.rec_y[16 * e.rec_y_stride ..][0..luma_width]);
            @memset(e.rec_y[luma_width..e.rec_y_stride], e.rec_y[luma_width - 1]);
            @memcpy(e.rec_u[0..e.rec_c_stride], e.rec_u[8 * e.rec_c_stride ..][0..e.rec_c_stride]);
            @memcpy(e.rec_v[0..e.rec_c_stride], e.rec_v[8 * e.rec_c_stride ..][0..e.rec_c_stride]);
        }
    }

    /// Runs the pending tokens through the arithmetic coder, fixing the
    /// probabilities first if this is the first batch.
    fn flushTokens(e: *Encoder, gpa: Allocator) Error!void {
        if (!e.settled) e.adaptProbs();
        e.settled = true;
        try e.coded.ensureUnusedCapacity(gpa, e.tokens.items.len + e.second.run + 16);
        e.second.out = &e.coded;
        e.second.replay(e.tokens.items, &e.probs);
        e.tokens.clearRetainingCapacity();
    }

    /// Appends the VP8 frame: tag, start code and size, then the first
    /// partition (header and modes) and the token partition.
    fn writeFrame(e: *Encoder, gpa: Allocator, out: *std.ArrayList(u8), width: usize, height: usize) Error!void {
        try e.flushTokens(gpa);
        e.second.finish();
        const tag_at = out.items.len;
        try out.ensureUnusedCapacity(gpa, 10 + 2400 + e.mode_tokens.items.len + 16 + e.coded.items.len);
        out.appendSliceAssumeCapacity(&.{ 0, 0, 0, 0x9D, 0x01, 0x2A, @truncate(width), @intCast(width >> 8), @truncate(height), @intCast(height >> 8) });
        var first: BoolWriter = .{ .out = out, .start = out.items.len };
        first.putBits(0, 2); // colour space, pixel clamping needed
        first.putBits(0, 1); // no segmentation
        first.putBits(0, 1); // the normal loop filter
        first.putBits(filterLevel(e.qindex), 6);
        first.putBits(0, 3); // sharpness
        first.putBits(0, 1); // no per-mode filter adjustment
        first.putBits(0, 2); // one token partition
        first.putBits(e.qindex, 7);
        first.putBits(0, 3); // luma DC and both Y2 quantisers follow the index
        for (0..2) |_| { // chroma DC and AC sit `uv_delta` below it
            first.putBits(@intFromBool(e.uv_delta != 0), 1);
            if (e.uv_delta != 0) first.putBits(@as(u32, e.uv_delta) << 1 | 1, 5);
        }
        first.putBits(0, 1); // do not keep the probabilities for later frames
        for (e.probs[0..n_coeff_probs], default_probs, update_probs) |prob, old, update| {
            first.put(prob != old, update);
            if (prob != old) first.putBits(prob, 8);
        }
        first.putBits(1, 1); // macroblocks without coefficients are flagged...
        first.putBits(e.probs[skip_slot], 8); // ... with this probability of not being one
        first.replay(e.mode_tokens.items, &e.probs);
        first.finish();
        const size = out.items.len - first.start;
        if (size > partition0_max) return error.ImageTooLarge;
        const tag: u32 = @intCast(size << 5 | 1 << 4); // key frame, version 0, shown
        out.items[tag_at..][0..3].* = .{ @truncate(tag), @truncate(tag >> 8), @truncate(tag >> 16) };
        out.appendSliceAssumeCapacity(e.coded.items);
    }
};

/// The deblocking strength the decoder applies, growing with the quantiser.
fn filterLevel(qindex: u8) u8 {
    const level = ac_table[qindex] / 4;
    return if (level < 2) 0 else @intCast(@min(level, 63));
}

// ───────────────────────────── alpha ─────────────────────────────
//
// The ALPH chunk holds the alpha plane, optionally as the difference from a
// prediction, either raw or as a headerless WebP-lossless (VP8L) stream that
// carries it in the green channel. The stream written here uses no
// transforms and no colour cache: just prefix-coded literals and copies of
// whatever the pixel to the left or the pixel above started.

/// Bits are packed starting at the least significant end of each byte. The
/// caller reserves the output's capacity.
const BitWriter = struct {
    out: *std.ArrayList(u8),
    acc: u64 = 0,
    count: u6 = 0,

    fn put(w: *BitWriter, value: u32, bits: u6) void {
        w.acc |= @as(u64, value) << w.count;
        w.count += bits;
        while (w.count >= 8) : (w.count -= 8) {
            w.out.appendAssumeCapacity(@truncate(w.acc));
            w.acc >>= 8;
        }
    }
};

/// A canonical prefix code over `n` symbols, built from their frequencies.
fn PrefixCode(comptime n: usize) type {
    return struct {
        /// As announced in the stream; a lone symbol is announced with length 1...
        lengths: [n]u8 = @splat(0),
        /// ... but then costs no bits at all.
        widths: [n]u6 = @splat(0),
        codes: [n]u16 = @splat(0),

        fn init(counts: *const [n]u32, limit: u8) @This() {
            var code: @This() = .{};
            var used: usize = 0;
            for (counts) |c| used += @intFromBool(c != 0);
            if (used < 2) {
                for (counts, &code.lengths) |c, *l| l.* = @intFromBool(c != 0);
                return code;
            }
            // Huffman's algorithm; if the tree comes out deeper than the
            // format allows, flatten it by raising the rarest counts and retry.
            var floor: u64 = 1;
            while (true) : (floor *= 2) {
                var weight: [2 * n]u64 = @splat(0);
                var parent: [2 * n]u16 = undefined;
                for (counts, weight[0..n]) |c, *w| w.* = if (c == 0) 0 else @max(c, floor);
                var nodes = n;
                for (1..used) |_| {
                    var low = [2]usize{ 0, 0 }; // the two lightest live nodes
                    var low_weight = [2]u64{ std.math.maxInt(u64), std.math.maxInt(u64) };
                    for (weight[0..nodes], 0..) |w, i| {
                        if (w == 0 or w >= low_weight[1]) continue;
                        const slot: usize = @intFromBool(w >= low_weight[0]);
                        if (slot == 0) {
                            low[1] = low[0];
                            low_weight[1] = low_weight[0];
                        }
                        low[slot] = i;
                        low_weight[slot] = w;
                    }
                    weight[nodes] = low_weight[0] + low_weight[1];
                    for (low) |i| {
                        weight[i] = 0;
                        parent[i] = @intCast(nodes);
                    }
                    nodes += 1;
                }
                var deepest: u8 = 0;
                for (counts, &code.lengths, 0..) |c, *l, i| {
                    l.* = 0;
                    var at = i;
                    while (c != 0 and at != nodes - 1) : (at = parent[at]) l.* += 1;
                    deepest = @max(deepest, l.*);
                }
                if (deepest <= limit) break;
            }
            // Codes count up through the symbols of each length in turn, and
            // are sent most significant bit first.
            var next: [17]u16 = @splat(0);
            for (code.lengths) |l| next[l + 1] += @intFromBool(l != 0);
            for (1..17) |l| next[l] = (next[l - 1] + next[l]) << 1;
            for (code.lengths, &code.widths, &code.codes) |l, *width, *bits| {
                if (l == 0) continue;
                width.* = @intCast(l);
                bits.* = @bitReverse(next[l]) >> @intCast(16 - @as(u32, l));
                next[l] += 1;
            }
            return code;
        }

        inline fn put(code: *const @This(), w: *BitWriter, symbol: usize) void {
            w.put(code.codes[symbol], code.widths[symbol]);
        }

        /// Announces the code: its lengths, themselves prefix-coded, with
        /// runs of zeros collapsed (symbols 17 and 18).
        fn describe(code: *const @This(), w: *BitWriter) void {
            var tokens: [n][2]u8 = undefined;
            var count: usize = 0;
            var i: usize = 0;
            while (i < n) : (count += 1) {
                var run: usize = 0;
                while (i + run < n and run < 138 and code.lengths[i + run] == 0) run += 1;
                tokens[count] = if (run < 3) .{ code.lengths[i], 0 } else if (run < 11) .{ 17, @intCast(run - 3) } else .{ 18, @intCast(run - 11) };
                i += if (run < 3) 1 else run;
            }
            var counts: [19]u32 = @splat(0);
            for (tokens[0..count]) |t| counts[t[0]] += 1;
            const meta: PrefixCode(19) = .init(&counts, 7);
            w.put(0, 1); // not one of the short forms
            w.put(19 - 4, 4); // all nineteen length-code lengths follow, in this fixed order
            for ([19]u8{ 17, 18, 0, 1, 2, 3, 4, 5, 16, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 }) |symbol| w.put(meta.lengths[symbol], 3);
            w.put(0, 1); // lengths for the whole alphabet
            for (tokens[0..count]) |t| {
                meta.put(w, t[0]);
                if (t[0] >= 17) w.put(t[1], if (t[0] == 17) 3 else 7);
            }
        }
    };
}

/// Splits the plane into literals and runs that repeat the pixel to the left
/// or continue the row above, calling `sink.literal` or `sink.copy` for each.
fn scanAlpha(plane: []const u8, width: usize, sink: anytype) void {
    var i: usize = 0;
    while (i < plane.len) {
        var best: usize = 0;
        var above = false;
        for ([2]usize{ 1, width }, 0..) |distance, k| {
            if (i < distance) continue;
            var n: usize = 0;
            while (i + n < plane.len and n < 4096 and plane[i + n] == plane[i + n - distance]) n += 1;
            if (n > best) {
                best = n;
                above = k == 1;
            }
        }
        if (best >= 3) sink.copy(best, above) else sink.literal(plane[i]);
        i += if (best >= 3) best else 1;
    }
}

const AlphaCounts = struct {
    green: [280]u32 = @splat(0),
    distance: [2]u32 = @splat(0),

    fn literal(c: *AlphaCounts, value: u8) void {
        c.green[value] += 1;
    }
    fn copy(c: *AlphaCounts, length: usize, above: bool) void {
        c.green[256 + lengthCode(length)[0]] += 1;
        c.distance[@intFromBool(!above)] += 1;
    }
};

const AlphaOutput = struct {
    w: *BitWriter,
    green: *const PrefixCode(280),
    both_distances: bool,

    fn literal(o: AlphaOutput, value: u8) void {
        o.green.put(o.w, value);
    }
    fn copy(o: AlphaOutput, length: usize, above: bool) void {
        const symbol, const bits, const extra = lengthCode(length);
        o.green.put(o.w, 256 + symbol);
        o.w.put(extra, bits);
        // "Above" is distance code 1 and "left" is 2, coded as symbols 0 and 1.
        if (o.both_distances) o.w.put(@intFromBool(!above), 1);
    }
};

/// A copy length as its prefix symbol, number of extra bits and their value.
fn lengthCode(length: usize) struct { usize, u6, u32 } {
    if (length <= 2) return .{ length - 1, 0, 0 };
    const d: u32 = @intCast(length - 1);
    const top: u5 = std.math.log2_int(u32, d);
    return .{ 2 * @as(usize, top) + ((d >> (top - 1)) & 1), top - 1, d & ((@as(u32, 1) << (top - 1)) - 1) };
}

/// Appends the lossless stream for a (filtered) alpha plane.
fn compressAlpha(plane: []const u8, width: usize, out: *std.ArrayList(u8)) void {
    var counts: AlphaCounts = .{};
    scanAlpha(plane, width, &counts);
    const green: PrefixCode(280) = .init(&counts.green, 15);
    var w: BitWriter = .{ .out = out };
    w.put(0, 3); // no transform, no colour cache, one set of prefix codes
    green.describe(&w);
    // Red, blue and alpha are always 0: the short form for "only symbol 0".
    w.put(0b0001_0001_0001, 12);
    // Distances: only the codes for "above" (symbol 0) and "left" (symbol 1) occur.
    const both = counts.distance[0] != 0 and counts.distance[1] != 0;
    if (both) w.put(0b1_0_0_1_1, 4 + 8) else w.put(@as(u32, @intFromBool(counts.distance[1] != 0)) << 3 | 1, 4);
    scanAlpha(plane, width, AlphaOutput{ .w = &w, .green = &green, .both_distances = both });
    w.put(0, 7); // flush
}

/// Appends the ALPH chunk: the smallest of the raw plane and the lossless
/// streams for no, horizontal and gradient prediction.
fn writeAlpha(gpa: Allocator, out: *std.ArrayList(u8), img: Image) Error!void {
    const w: usize = img.width;
    const n = w * img.height;
    const plane = try gpa.alloc(u8, n);
    defer gpa.free(plane);
    var trial: std.ArrayList(u8) = .empty;
    defer trial.deinit(gpa);
    try trial.ensureTotalCapacity(gpa, 2 * n + 1024); // a literal is at most 15 bits
    try out.ensureUnusedCapacity(gpa, 8 + 1 + n + 1);
    out.appendSliceAssumeCapacity("ALPH\x00\x00\x00\x00");
    const at = out.items.len;
    out.appendAssumeCapacity(0); // raw: no pre-processing, no filter, no compression
    for (0..n) |i| out.appendAssumeCapacity(img.pixels[i * 4 + 3]);
    for ([_]u8{ 0, 1, 3 }) |filter| {
        for (plane, 0..) |*o, i| {
            const x = i % w;
            const a: [*]const u8 = img.pixels.ptr + i * 4 + 3;
            const left: i32 = if (x > 0) (a - 4)[0] else if (i > 0) (a - w * 4)[0] else 0;
            const up: i32 = if (i >= w) (a - w * 4)[0] else left;
            const prediction = switch (filter) {
                0 => 0,
                1 => left,
                else => if (x > 0 and i >= w) std.math.clamp(left + up - (a - w * 4 - 4)[0], 0, 255) else if (x > 0) left else up,
            };
            o.* = @truncate(@as(u32, @bitCast(@as(i32, a[0]) - prediction)));
        }
        trial.clearRetainingCapacity();
        trial.appendAssumeCapacity(filter << 2 | 1); // this filter, lossless compression
        compressAlpha(plane, w, &trial);
        if (trial.items.len < out.items.len - at) {
            out.shrinkRetainingCapacity(at);
            out.appendSliceAssumeCapacity(trial.items);
        }
    }
    std.mem.writeInt(u32, out.items[at - 4 ..][0..4], @intCast(out.items.len - at), .little);
    if ((out.items.len - at) & 1 == 1) out.appendAssumeCapacity(0); // chunks are padded to an even size
}

/// Encodes gray, RGB or RGBA pixels. `quality` runs from 0 to 100 on
/// libwebp's scale. Transparency is kept in an ALPH chunk; a fully opaque
/// RGBA image is written like RGB.
pub fn encode(gpa: Allocator, img: Image, quality: u8) Error![]u8 {
    return encodeWith(gpa, img, quality, .{});
}

/// `encode` with explicit resource limits.
pub fn encodeWith(gpa: Allocator, img: Image, quality: u8, limits: Limits) Error![]u8 {
    const w: usize = img.width;
    const h: usize = img.height;
    const nch: usize = img.channels;
    if (w == 0 or h == 0 or (nch != 1 and nch != 3 and nch != 4) or img.pixels.len < w * h * nch) return error.InvalidImage;
    if (w > max_side or h > max_side) return error.ImageTooLarge;
    var translucent = false;
    if (nch == 4) for (0..w * h) |i| {
        if (img.pixels[i * 4 + 3] != 255) {
            translucent = true;
            break;
        }
    };

    var e = try Encoder.init(gpa, img, quality, limits);
    defer e.deinit(gpa);
    try e.encodeFrame(gpa);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "RIFF\x00\x00\x00\x00WEBP");
    if (translucent) {
        // Extended format: a VP8X header announcing alpha, then the alpha plane.
        try out.appendSlice(gpa, "VP8X\x0A\x00\x00\x00\x10\x00\x00\x00");
        try out.appendSlice(gpa, &.{ @truncate(w - 1), @truncate((w - 1) >> 8), 0, @truncate(h - 1), @truncate((h - 1) >> 8), 0 });
        try writeAlpha(gpa, &out, img);
    }
    try out.appendSlice(gpa, "VP8 \x00\x00\x00\x00");
    const frame_at = out.items.len;
    try e.writeFrame(gpa, &out, w, h);
    const frame_size = out.items.len - frame_at;
    if (frame_size & 1 == 1) try out.append(gpa, 0);
    std.mem.writeInt(u32, out.items[frame_at - 4 ..][0..4], @intCast(frame_size), .little);
    std.mem.writeInt(u32, out.items[4..8], @intCast(out.items.len - 8), .little);
    return out.toOwnedSlice(gpa);
}
