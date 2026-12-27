//! thai.zig — pure-Zig Thai/Lao visual cluster boundaries for the line editor.
//!
//! Adapted from ../szn/src/thai.zig's rule-based cluster integrity (leading
//! vowels, Ro Han, explicit two-consonant onset pairs, compound vowels like
//! เ-าะ, right-attaching marks), but operating on raw UTF-8 codepoints rather
//! than terminal grid Cells. Deliberately omits szn's libthai dictionary word
//! breaking (only needed for scrollback reflow) and keeps SARA AM (U+0E33 /
//! U+0EB3) as its own cluster to match bash/readline, which treats this
//! precomposed width-1 vowel as a separate cell.

const std = @import("std");
const unicode = @import("unicode.zig");

pub fn isThaiOrLao(cp: u21) bool {
    return cp >= 0x0E00 and cp <= 0x0EFF;
}

pub fn isThaiCombining(cp: u21) bool {
    return switch (cp) {
        0x0E31,
        0x0E34,
        0x0E35,
        0x0E36,
        0x0E37,
        0x0E38,
        0x0E39,
        0x0E3A,
        0x0E47,
        0x0E48,
        0x0E49,
        0x0E4A,
        0x0E4B,
        0x0E4C,
        0x0E4D,
        0x0E4E,
        0x0EB1,
        0x0EB4,
        0x0EB5,
        0x0EB6,
        0x0EB7,
        0x0EB8,
        0x0EB9,
        0x0EBA,
        0x0EBB,
        0x0EBC,
        0x0EC7,
        0x0EC8,
        0x0EC9,
        0x0ECA,
        0x0ECB,
        0x0ECC,
        0x0ECD,
        0x0ECE,
        => true,
        else => false,
    };
}

pub fn isThaiLeadingVowel(cp: u21) bool {
    return (cp >= 0x0E40 and cp <= 0x0E44) or (cp >= 0x0EC0 and cp <= 0x0EC4);
}

/// Following vowels that form part of the preceding syllable cluster.
/// SARA AM (0x0E33 / 0x0EB3) is intentionally excluded: it is a width-1
/// precomposed letter, and bash/readline move over it as a separate cell.
pub fn isThaiFollowingVowel(cp: u21) bool {
    return switch (cp) {
        0x0E30, 0x0E31, 0x0E32, 0x0E45, 0x0EB0, 0x0EB1, 0x0EB2 => true,
        else => false,
    };
}

pub fn isThaiRightAttaching(cp: u21) bool {
    return switch (cp) {
        0x0E2F, 0x0E46, 0x0EAF, 0x0EC6 => true,
        else => false,
    };
}

pub fn isThaiBase(cp: u21) bool {
    return isThaiOrLao(cp) and
        !isThaiCombining(cp) and
        !isThaiLeadingVowel(cp) and
        !isThaiFollowingVowel(cp) and
        !isThaiRightAttaching(cp) and
        unicode.charWidth(cp) == 1;
}

/// Explicit two-consonant onset cluster table (szn bugs #621/#625/#628/#631).
fn isOnsetCluster(first: u21, second: u21) bool {
    return switch (first) {
        0x0E01, 0x0E02, 0x0E03, 0x0E04 => second == 0x0E23 or second == 0x0E25 or second == 0x0E27,
        0x0E08, 0x0E0B, 0x0E15, 0x0E17, 0x0E28, 0x0E2A => second == 0x0E23,
        0x0E14 => second == 0x0E23,
        0x0E1A => second == 0x0E23 or second == 0x0E25,
        0x0E1B, 0x0E1C, 0x0E1E, 0x0E1F => second == 0x0E23 or second == 0x0E25,
        0x0E81, 0x0E82, 0x0E84 => second == 0x0EA3 or second == 0x0EA5 or second == 0x0EA7,
        0x0E8A, 0x0E95, 0x0E97, 0x0EAA => second == 0x0EA3,
        0x0E9A => second == 0x0EA3 or second == 0x0EA5,
        0x0E9B, 0x0E9C, 0x0E9E, 0x0E9F => second == 0x0EA3 or second == 0x0EA5,
        else => false,
    };
}

fn isUwaInitial(cp: u21) bool {
    return switch (cp) {
        0x0E0B, 0x0E28, 0x0E29, 0x0E2A, 0x0E8A, 0x0EAA => false,
        else => isThaiBase(cp),
    };
}

fn isClusterPair(first: u21, second: u21, after: ?u21, _: ?u21) bool {
    if (isOnsetCluster(first, second)) {
        const gated_bo_ro = (first == 0x0E1A and second == 0x0E23) or
            (first == 0x0E9A and second == 0x0EA3);
        if (!gated_bo_ro) return true;
        return if (after) |a| isThaiFollowingVowel(a) else false;
    }
    // ัว nucleus in raw UTF-8: ต + ั + ว (ตัว, มัว), optionally with a tone
    // mark between ั and ว (ตั้ว). Lao: ຕ + ັ + ວ.
    if (isUwaInitial(first)) {
        if ((second == 0x0E31 or (second >= 0x0E48 and second <= 0x0E4B)) and after == 0x0E27) return true;
        if ((second == 0x0EB1 or (second >= 0x0EC8 and second <= 0x0ECB)) and after == 0x0EA7) return true;
    }
    return false;
}

fn cpAt(text: []const u8, pos: usize) ?u21 {
    if (pos >= text.len) return null;
    const len = unicode.utf8CharLen(text, pos);
    if (len == 0) return null;
    return std.unicode.utf8Decode(text[pos .. pos + len]) catch null;
}

/// Byte length of the Thai/Lao visual cluster starting at `pos`. For non-Tai
/// codepoints returns the single UTF-8 character length.
pub fn clusterLen(text: []const u8, pos: usize) usize {
    if (pos >= text.len) return 0;
    const first_clen = unicode.utf8CharLen(text, pos);
    const first_cp = cpAt(text, pos) orelse return first_clen;
    if (!isThaiOrLao(first_cp)) return first_clen;

    var cur = pos;
    // Optional leading vowel (เ, แ, โ, ใ, ไ) before the base.
    if (isThaiLeadingVowel(first_cp)) {
        cur += first_clen;
        const next = cpAt(text, cur) orelse return cur - pos;
        if (!isThaiBase(next)) return cur - pos;
    }

    const base_cp = cpAt(text, cur) orelse return cur - pos;
    if (!isThaiBase(base_cp)) {
        return if (cur > pos) cur - pos else first_clen;
    }

    // Ro Han (รร) or an explicit two-consonant onset pair.
    const l0 = unicode.utf8CharLen(text, cur);
    const p1 = cur + l0;
    const l1 = if (p1 < text.len) unicode.utf8CharLen(text, p1) else 0;
    const c1 = cpAt(text, p1);
    const p2 = p1 + l1;
    const c2 = cpAt(text, p2);
    const p3 = if (c2 != null) p2 + unicode.utf8CharLen(text, p2) else p2;
    const c3 = cpAt(text, p3);
    if (c1 == 0x0E23 and c2 == 0x0E23) {
        cur = p2 + unicode.utf8CharLen(text, p2);
    } else {
        cur = p1;
        if (c1) |second| {
            if (isClusterPair(base_cp, second, c2, c3)) cur = p2;
        }
    }

    // Combining marks, following vowels (including compound เ-าะ), and
    // right-attaching marks (ๆ, ฯ).
    while (cur < text.len) {
        if (text[cur] < 0x80) break; // never swallow ASCII/ANSI control bytes
        const l = unicode.utf8CharLen(text, cur);
        const cp = std.unicode.utf8Decode(text[cur .. cur + l]) catch break;
        if (isThaiCombining(cp) or (l > 1 and unicode.charWidth(cp) == 0 and (cp < 0x80 or cp > 0x9f)) or
            isThaiFollowingVowel(cp) or isThaiRightAttaching(cp))
        {
            cur += l;
        } else break;
    }
    return cur - pos;
}

test "Thai clusters keep combining marks and compound vowels together" {
    try std.testing.expectEqual(@as(usize, 6), clusterLen("กั", 0)); // ก + U+0E31
    try std.testing.expectEqual(@as(usize, 3), clusterLen("ำ", 0)); // SARA AM stays its own cluster
    try std.testing.expectEqual(@as(usize, 12), clusterLen("เกาะ", 0)); // เ + ก + า + ะ
    try std.testing.expectEqual(@as(usize, 6), clusterLen("กร", 0)); // onset pair กร
    try std.testing.expectEqual(@as(usize, 9), clusterLen("กัๆ", 0)); // including ๆ
}
