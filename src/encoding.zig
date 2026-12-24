//! Text that is not UTF-8: the legacy code page `--grep --rev` and
//! `--show --rev` read it with, and the UTF-16 files that start with a BOM.

const std = @import("std");
const builtin = @import("builtin");

const windows = builtin.os.tag == .windows;

pub const default_codepage: u32 = 1252;

// Undefined CP1252 bytes map to C1 controls.
const cp1252_high = [_]u21{
    0x20AC, 0x0081, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021,
    0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0x008D, 0x017D, 0x008F,
    0x0090, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014,
    0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0x009D, 0x017E, 0x0178,
};

fn appendCodepoint(out: *std.ArrayList(u8), arena: std.mem.Allocator, cp: u21) !void {
    var buf: [4]u8 = undefined;
    try out.appendSlice(arena, buf[0..try std.unicode.utf8Encode(cp, &buf)]);
}

fn from1252(arena: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (bytes) |b| {
        if (b < 0x80) {
            try out.append(arena, b);
        } else {
            try appendCodepoint(&out, arena, if (b < 0xA0) cp1252_high[b - 0x80] else b);
        }
    }
    return out.items;
}

fn to1252(arena: std.mem.Allocator, utf8: []const u8) !?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < utf8.len) {
        const len = std.unicode.utf8ByteSequenceLength(utf8[i]) catch return null;
        if (i + len > utf8.len) return null;
        const cp = std.unicode.utf8Decode(utf8[i .. i + len]) catch return null;
        i += len;
        if (cp < 0x80 or (cp >= 0xA0 and cp <= 0xFF)) {
            try out.append(arena, @intCast(cp));
        } else if (std.mem.indexOfScalar(u21, &cp1252_high, cp)) |at| {
            try out.append(arena, @intCast(0x80 + at));
        } else return null;
    }
    return out.items;
}

extern "kernel32" fn MultiByteToWideChar(code_page: u32, flags: u32, multi: [*]const u8, multi_len: i32, wide: ?[*]u16, wide_len: i32) callconv(.winapi) i32;
extern "kernel32" fn WideCharToMultiByte(code_page: u32, flags: u32, wide: [*]const u16, wide_len: i32, multi: ?[*]u8, multi_len: i32, default_char: ?*const u8, used_default: ?*i32) callconv(.winapi) i32;

const CPINFO = extern struct { max_char_size: u32, default_char: [2]u8, lead_byte: [12]u8 };
extern "kernel32" fn GetCPInfo(codepage: u32, info: *CPINFO) callconv(.winapi) i32;

pub const max_input = std.math.maxInt(i32);

fn windowsDecode(arena: std.mem.Allocator, bytes: []const u8, codepage: u32) ![]const u8 {
    if (bytes.len > max_input) return error.EncodingInputTooLarge;
    const n = MultiByteToWideChar(codepage, 0, bytes.ptr, @intCast(bytes.len), null, 0);
    if (n <= 0) return error.UnknownCodePage;
    const wide = try arena.alloc(u16, @intCast(n));
    if (MultiByteToWideChar(codepage, 0, bytes.ptr, @intCast(bytes.len), wide.ptr, n) != n) return error.UnknownCodePage;
    return std.unicode.wtf16LeToWtf8Alloc(arena, wide);
}

fn windowsEncode(arena: std.mem.Allocator, utf8: []const u8, codepage: u32) !?[]const u8 {
    const wide = try std.unicode.wtf8ToWtf16LeAlloc(arena, utf8);
    const n = WideCharToMultiByte(codepage, 0, wide.ptr, @intCast(wide.len), null, 0, null, null);
    if (n <= 0) return null;
    const out = try arena.alloc(u8, @intCast(n));
    if (WideCharToMultiByte(codepage, 0, wide.ptr, @intCast(wide.len), out.ptr, n, null, null) != n) return null;
    // Windows can succeed by substituting an unrelated or best-fit character.
    const decoded = windowsDecode(arena, out, codepage) catch |err| switch (err) {
        error.UnknownCodePage => return null,
        else => return err,
    };
    return if (std.mem.eql(u8, decoded, utf8)) out else null;
}

pub fn supported(codepage: u32) bool {
    if (codepage == default_codepage) return true;
    if (!windows) return false;
    var info: CPINFO = undefined;
    return GetCPInfo(codepage, &info) != 0 and info.max_char_size == 1;
}

pub fn decode(arena: std.mem.Allocator, bytes: []const u8, codepage: u32) ![]const u8 {
    if (codepage == default_codepage) return from1252(arena, bytes);
    if (bytes.len == 0) return "";
    if (!windows) return error.UnknownCodePage;
    return windowsDecode(arena, bytes, codepage);
}

pub fn text(arena: std.mem.Allocator, bytes: []const u8, codepage: u32) ![]const u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) return bytes;
    return decode(arena, bytes, codepage);
}

pub fn file(arena: std.mem.Allocator, bytes: []const u8, codepage: u32) !?[]const u8 {
    if (std.mem.startsWith(u8, bytes, "\xFF\xFE")) return utf16(arena, bytes[2..], true);
    if (std.mem.startsWith(u8, bytes, "\xFE\xFF")) return utf16(arena, bytes[2..], false);
    if (std.mem.indexOfScalar(u8, bytes, 0) != null) return null;
    return try text(arena, bytes, codepage);
}

fn utf16(arena: std.mem.Allocator, units: []const u8, little: bool) !?[]const u8 {
    if (units.len % 2 != 0) return null;
    const wide = try arena.alloc(u16, units.len / 2);
    for (wide, 0..) |*unit, i| {
        const pair = units[2 * i ..][0..2];
        unit.* = if (little) std.mem.readInt(u16, pair, .little) else std.mem.readInt(u16, pair, .big);
    }
    const out = try std.unicode.wtf16LeToWtf8Alloc(arena, wide);
    return if (std.mem.indexOfScalar(u8, out, 0) != null or !std.unicode.utf8ValidateSlice(out)) null else out;
}

pub fn legacyPattern(arena: std.mem.Allocator, utf8: []const u8, codepage: u32) !?[]const u8 {
    if (codepage == default_codepage) return to1252(arena, utf8);
    if (utf8.len == 0) return "";
    if (!windows) return error.UnknownCodePage;
    return windowsEncode(arena, utf8, codepage);
}

test "text keeps valid UTF-8 and reads the rest as the code page" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const ascii = "plain text";
    try std.testing.expectEqualStrings(ascii, try text(a, ascii, default_codepage));
    try std.testing.expectEqualStrings("plain text€ is not", try text(a, "plain text\x80 is not", default_codepage));
    const utf8 = "caf\xc3\xa9 \xe2\x82\xac r\xc3\xa9sum\xc3\xa9\n";
    try std.testing.expectEqualStrings(utf8, try text(a, utf8, default_codepage));
    try std.testing.expectEqualStrings("", try text(a, "", default_codepage));

    try std.testing.expectEqualStrings("café", try decode(a, "caf\xe9", default_codepage));
    try std.testing.expectEqualStrings("café au lait", try text(a, "caf\xe9 au lait", default_codepage));
    try std.testing.expectEqualStrings("€ “…”", try text(a, "\x80 \x93\x85\x94", default_codepage));
    try std.testing.expectEqualStrings("†—™ œ Ÿ", try text(a, "\x86\x97\x99 \x9c \x9f", default_codepage));
    // Undefined bytes are controls of the same value; 0xA0..0xFF map as they are.
    try std.testing.expectEqualStrings("\xc2\x81\xc2\x8d\xc2\x8f\xc2\x90\xc2\x9d", try text(a, "\x81\x8d\x8f\x90\x9d", default_codepage));
    try std.testing.expectEqualStrings("\xc2\xa0\xc2\xa1\xc3\xbf", try text(a, "\xa0\xa1\xff", default_codepage));
    try std.testing.expectEqualStrings("plain", try text(a, "plain", default_codepage));
}

test "file decodes UTF-16 by its BOM and refuses anything else holding NUL" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const le = "\xFF\xFE" ++ "n\x00e\x00e\x00d\x00l\x00e\x00 \x00u\x001\x006\x00\r\x00\n\x00" ++ "\x00\xd8\x00\xdc";
    try std.testing.expectEqualStrings("needle u16\r\n\xf0\x90\x80\x80", (try file(a, le, default_codepage)).?);
    const be = "\xFE\xFF" ++ "\x00r\x00\xe9\x00s\x00u\x00m\x00\xe9\x00\n";
    try std.testing.expectEqualStrings("résumé\n", (try file(a, be, default_codepage)).?);
    try std.testing.expectEqualStrings("", (try file(a, "", default_codepage)).?);
    try std.testing.expectEqualStrings("\xEF\xBB\xbfutf8", (try file(a, "\xEF\xBB\xbfutf8", default_codepage)).?);
    try std.testing.expectEqualStrings("café", (try file(a, "caf\xe9", default_codepage)).?);

    try std.testing.expect((try file(a, "text\x00with NUL", default_codepage)) == null);
    try std.testing.expect((try file(a, "needle\x00binary\n", default_codepage)) == null);
    try std.testing.expect((try file(a, "\xFF\xFE" ++ "odd", default_codepage)) == null);
    try std.testing.expect((try file(a, "\xFF\xFE" ++ "a\x00\x00\x00b\x00", default_codepage)) == null);
    try std.testing.expect((try file(a, "n\x00e\x00", default_codepage)) == null);
}

test "legacyPattern writes a pattern in the code page, or gives up on a character it lacks" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    try std.testing.expectEqualStrings("TODO\\b(\\w+)", (try legacyPattern(a, "TODO\\b(\\w+)", default_codepage)).?);
    try std.testing.expectEqualStrings("caf\xe9", (try legacyPattern(a, "café", default_codepage)).?);
    try std.testing.expectEqualStrings("\x80uro=\x85", (try legacyPattern(a, "€uro=…", default_codepage)).?);
    try std.testing.expectEqualStrings("na\xefve \xff", (try legacyPattern(a, "naïve ÿ", default_codepage)).?);
    try std.testing.expectEqualStrings("", (try legacyPattern(a, "", default_codepage)).?);

    try std.testing.expect((try legacyPattern(a, "caf\xc3\xa9 \xe2\x9c\x93", default_codepage)) == null);
    try std.testing.expect((try legacyPattern(a, "日本語", default_codepage)) == null);
    try std.testing.expect((try legacyPattern(a, "\xed\xa0\x80", default_codepage)) == null);
    try std.testing.expect((try legacyPattern(a, "\xc3", default_codepage)) == null);
}

test "supported: 1252 everywhere, another code page on Windows only" {
    try std.testing.expect(supported(default_codepage));
    if (windows) {
        try std.testing.expect(supported(28591));
        try std.testing.expect(!supported(936));
        try std.testing.expect(!supported(65001));
        try std.testing.expect(!supported(12345678));
    } else {
        try std.testing.expect(!supported(28591));
        try std.testing.expectError(error.UnknownCodePage, decode(std.testing.allocator, "x\xe9", 28591));
    }
}

test "another Windows code page decodes and encodes through the OS" {
    if (!windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    try std.testing.expectEqualStrings("café", try decode(a, "caf\xe9", 28591));
    try std.testing.expectEqualStrings("€", try decode(a, "\x80", 1252));
    try std.testing.expectEqualStrings("\xc2\x80", try decode(a, "\x80", 28591));
    try std.testing.expectEqualStrings("caf\xe9", (try legacyPattern(a, "café", 28591)).?);
    try std.testing.expect((try legacyPattern(a, "€", 28591)) == null);
    try std.testing.expectEqualStrings("\xc3\xa2\xc2\x82\xc2\xac", try decode(a, "\xe2\x82\xac", 28591));
}

// Single-code-point case mappings for Latin-1, Latin Extended-A, Greek and Cyrillic.
pub fn caseForms(cp: u21, buffer: *[2]u21) []const u21 {
    for (extra_forms) |group| {
        if (std.mem.indexOfScalar(u21, group, cp) != null) return group;
    }
    for (pairs) |run| {
        const first, const second, const count, const step = run;
        if (cp >= first and cp - first < count * step and (cp - first) % step == 0) {
            buffer.* = .{ cp, second + cp - first };
            return buffer;
        }
        if (cp >= second and cp - second < count * step and (cp - second) % step == 0) {
            buffer.* = .{ cp, first + cp - second };
            return buffer;
        }
    }
    buffer[0] = cp;
    return buffer[0..1];
}

pub fn isUpperCase(cp: u21) bool {
    if (cp < 128) return cp >= 'A' and cp <= 'Z';
    for (uppercase) |run| {
        if (cp < run[0]) break;
        if (cp <= run[1]) return (cp - run[0]) % run[2] == 0;
    }
    return false;
}

const pairs = [_][4]u21{
    .{ 0xc0, 0xe0, 23, 1 },
    .{ 0xd8, 0xf8, 7, 1 },
    .{ 0xff, 0x178, 1, 1 },
    .{ 0x100, 0x101, 24, 2 },
    .{ 0x132, 0x133, 3, 2 },
    .{ 0x139, 0x13a, 8, 2 },
    .{ 0x14a, 0x14b, 23, 2 },
    .{ 0x179, 0x17a, 3, 2 },
    .{ 0x370, 0x371, 2, 2 },
    .{ 0x376, 0x377, 1, 1 },
    .{ 0x37b, 0x3fd, 3, 1 },
    .{ 0x37f, 0x3f3, 1, 1 },
    .{ 0x386, 0x3ac, 1, 1 },
    .{ 0x388, 0x3ad, 3, 1 },
    .{ 0x38c, 0x3cc, 1, 1 },
    .{ 0x38e, 0x3cd, 2, 1 },
    .{ 0x391, 0x3b1, 2, 2 },
    .{ 0x394, 0x3b4, 2, 2 },
    .{ 0x397, 0x3b7, 3, 2 },
    .{ 0x39c, 0x3bc, 4, 1 },
    .{ 0x3a4, 0x3c4, 2, 1 },
    .{ 0x3a7, 0x3c7, 5, 1 },
    .{ 0x3cf, 0x3d7, 1, 1 },
    .{ 0x3d8, 0x3d9, 12, 2 },
    .{ 0x3f2, 0x3f9, 1, 1 },
    .{ 0x3f7, 0x3f8, 1, 1 },
    .{ 0x3fa, 0x3fb, 1, 1 },
    .{ 0x400, 0x450, 16, 1 },
    .{ 0x410, 0x430, 32, 1 },
    .{ 0x460, 0x461, 17, 2 },
    .{ 0x48a, 0x48b, 27, 2 },
    .{ 0x4c0, 0x4cf, 1, 1 },
    .{ 0x4c1, 0x4c2, 7, 2 },
    .{ 0x4d0, 0x4d1, 48, 2 },
};
const extra_forms = [_][]const u21{
    &.{ 0x392, 0x3b2, 0x3d0 },
    &.{ 0x395, 0x3b5, 0x3f5 },
    &.{ 0x398, 0x3b8, 0x3d1, 0x3f4 },
    &.{ 0x39a, 0x3ba, 0x3f0 },
    &.{ 0x3a0, 0x3c0, 0x3d6 },
    &.{ 0x3a1, 0x3c1, 0x3f1 },
    &.{ 0x3a3, 0x3c2, 0x3c3 },
    &.{ 0x3a6, 0x3c6, 0x3d5 },
};
const uppercase = [_][3]u21{
    .{ 0xc0, 0xd6, 1 },
    .{ 0xd8, 0xde, 1 },
    .{ 0x100, 0x136, 2 },
    .{ 0x139, 0x147, 2 },
    .{ 0x14a, 0x178, 2 },
    .{ 0x179, 0x17d, 2 },
    .{ 0x370, 0x372, 2 },
    .{ 0x376, 0x376, 1 },
    .{ 0x37f, 0x37f, 1 },
    .{ 0x386, 0x388, 2 },
    .{ 0x389, 0x38a, 1 },
    .{ 0x38c, 0x38e, 2 },
    .{ 0x38f, 0x391, 2 },
    .{ 0x392, 0x3a1, 1 },
    .{ 0x3a3, 0x3ab, 1 },
    .{ 0x3cf, 0x3cf, 1 },
    .{ 0x3d2, 0x3d4, 1 },
    .{ 0x3d8, 0x3ee, 2 },
    .{ 0x3f4, 0x3f4, 1 },
    .{ 0x3f7, 0x3f9, 2 },
    .{ 0x3fa, 0x3fa, 1 },
    .{ 0x3fd, 0x42f, 1 },
    .{ 0x460, 0x480, 2 },
    .{ 0x48a, 0x4c0, 2 },
    .{ 0x4c1, 0x4cd, 2 },
    .{ 0x4d0, 0x52e, 2 },
};

test "revision case folding covers the supported letter groups" {
    var buffer: [2]u21 = undefined;
    for ([_][2]u21{ .{ 0xe3, 0xc3 }, .{ 0x17e, 0x17d }, .{ 0x3c2, 0x3a3 }, .{ 0x451, 0x401 } }) |pair| {
        try std.testing.expect(std.mem.indexOfScalar(u21, caseForms(pair[0], &buffer), pair[1]) != null);
        try std.testing.expect(isUpperCase(pair[1]) and !isUpperCase(pair[0]));
    }
    try std.testing.expectEqualSlices(u21, &.{0x561}, caseForms(0x561, &buffer));
}
