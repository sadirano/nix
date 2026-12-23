//! System clipboard access. Windows uses the Win32 clipboard API directly
//! (CF_UNICODETEXT, CF_HDROP, CF_DIB); other platforms shell out to
//! xclip/xsel/wl-copy.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const png = @import("png.zig");

const is_windows = builtin.os.tag == .windows;

/// sink_env names a file that stands in for the system clipboard: when it is
/// set, reads use its text and writes land there. The clipboard is the one piece of
/// machine state a test run shares with the person running it, and losing what
/// they had copied is not something a passing test may cost them - so nix's own
/// e2e harness sets this, the way it sets NIX_HOME to keep --sync off the real
/// PATH.
pub const sink_env = "NIX_CLIPBOARD_FILE";

/// File-drop fixture marker; ordinary sink contents remain text.
pub const sink_files = "NIX-CLIPBOARD-FILES\n";

fn sink(io: Io, env: *std.process.Environ.Map, data: []const u8) !bool {
    const path = env.get(sink_env) orelse return false;
    if (path.len == 0) return true;
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
    return true;
}

pub fn writeText(arena: std.mem.Allocator, io: Io, env: *std.process.Environ.Map, text: []const u8) !void {
    if (try sink(io, env, text)) return;
    if (is_windows) return writeTextWindows(arena, io, text);
    return writeTextUnix(arena, io, text);
}

/// writeFiles puts a list of absolute file/dir paths on the clipboard as a
/// CF_HDROP file drop (Windows), so pasting in Explorer drops the real files —
/// the inverse of readFiles. Returns error.Unsupported off Windows (the caller
/// falls back to copying the paths as text).
pub fn writeFiles(arena: std.mem.Allocator, io: Io, env: *std.process.Environ.Map, paths: []const []const u8) !void {
    if (env.get(sink_env) != null) {
        var buf: std.ArrayList(u8) = .empty;
        try buf.appendSlice(arena, sink_files);
        for (paths, 0..) |p, i| {
            if (i > 0) try buf.append(arena, '\n');
            try buf.appendSlice(arena, p);
        }
        if (try sink(io, env, buf.items)) return;
    }
    if (!is_windows) return error.Unsupported;
    return writeFilesWindows(arena, io, paths);
}

// ---- Windows ----------------------------------------------------------------

const HANDLE = *anyopaque;
const HWND = ?*anyopaque;
const BOOL = i32;
const UINT = u32;

const CF_UNICODETEXT: UINT = 13;
const GMEM_MOVEABLE: UINT = 0x0002;

// GlobalAlloc/Lock/Unlock live in kernel32, which is always in the import
// table — using them adds no startup cost. The clipboard functions live in
// user32, which a console app does NOT otherwise load. Importing them
// statically would force user32.dll (+ gdi32 …) to load on EVERY invocation,
// adding startup cost to the resolve hot path. So we load user32 lazily via
// LoadLibraryA/GetProcAddress (both kernel32) only when --yank/--paste runs
// (secret.zig and winpath.zig make the same trade-off).
extern "kernel32" fn GlobalAlloc(uFlags: UINT, dwBytes: usize) callconv(.winapi) ?HANDLE;
extern "kernel32" fn GlobalLock(hMem: HANDLE) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GlobalUnlock(hMem: HANDLE) callconv(.winapi) BOOL;
extern "kernel32" fn LoadLibraryA(lpLibFileName: [*:0]const u8) callconv(.winapi) ?HANDLE;
extern "kernel32" fn GetProcAddress(hModule: HANDLE, lpProcName: [*:0]const u8) callconv(.winapi) ?*anyopaque;

const CF_HDROP: UINT = 15;
const CF_DIB: UINT = 8;

extern "kernel32" fn GlobalSize(hMem: HANDLE) callconv(.winapi) usize;

const OpenClipboardFn = *const fn (HWND) callconv(.winapi) BOOL;
const EmptyClipboardFn = *const fn () callconv(.winapi) BOOL;
const SetClipboardDataFn = *const fn (UINT, ?HANDLE) callconv(.winapi) ?HANDLE;
const CloseClipboardFn = *const fn () callconv(.winapi) BOOL;
const GetClipboardDataFn = *const fn (UINT) callconv(.winapi) ?HANDLE;
const IsClipboardFormatAvailableFn = *const fn (UINT) callconv(.winapi) BOOL;
const DragQueryFileWFn = *const fn (HANDLE, UINT, ?[*]u16, UINT) callconv(.winapi) UINT;

fn proc(comptime T: type, mod: HANDLE, name: [*:0]const u8) !T {
    const p = GetProcAddress(mod, name) orelse return error.ProcNotFound;
    return @ptrCast(@alignCast(p));
}

/// openClipboardRetry: the clipboard is a global mutex, so another
/// process holding it makes OpenClipboard fail transiently — retry briefly.
fn openClipboardRetry(open: OpenClipboardFn, io: Io) bool {
    var i: usize = 0;
    while (i < 5) : (i += 1) {
        if (open(null) != 0) return true;
        io.sleep(.{ .nanoseconds = 10 * std.time.ns_per_ms }, .awake) catch {};
    }
    return false;
}

/// readFiles returns absolute paths of files/dirs copied in Explorer (CF_HDROP),
/// or null when the clipboard holds no file drop. Windows only.
pub fn readFiles(arena: std.mem.Allocator, io: Io, env: *std.process.Environ.Map) !?[][]const u8 {
    if (env.get(sink_env)) |path| {
        if (path.len == 0) return null;
        const data = Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited) catch |e| switch (e) {
            error.FileNotFound => return null,
            else => return e,
        };
        if (!std.mem.startsWith(u8, data, sink_files)) return null;
        var files: std.ArrayList([]const u8) = .empty;
        var lines = std.mem.splitScalar(u8, data[sink_files.len..], '\n');
        while (lines.next()) |line| {
            const name = std.mem.trimEnd(u8, line, "\r");
            if (name.len > 0) try files.append(arena, name);
        }
        return files.items;
    }
    if (!is_windows) return null;
    const user32 = LoadLibraryA("user32.dll") orelse return null;
    const shell32 = LoadLibraryA("shell32.dll") orelse return null;
    const avail = try proc(IsClipboardFormatAvailableFn, user32, "IsClipboardFormatAvailable");
    const open = try proc(OpenClipboardFn, user32, "OpenClipboard");
    const close = try proc(CloseClipboardFn, user32, "CloseClipboard");
    const get = try proc(GetClipboardDataFn, user32, "GetClipboardData");
    const dragQuery = try proc(DragQueryFileWFn, shell32, "DragQueryFileW");

    if (avail(CF_HDROP) == 0) return null;
    if (!openClipboardRetry(open, io)) return null;
    defer _ = close();
    const hdrop = get(CF_HDROP) orelse return null;

    const all: UINT = 0xFFFFFFFF;
    const count = dragQuery(hdrop, all, null, 0);
    var files: std.ArrayList([]const u8) = .empty;
    var i: UINT = 0;
    while (i < count) : (i += 1) {
        const n = dragQuery(hdrop, i, null, 0); // length sans NUL, in WCHARs
        if (n == 0) continue;
        const wbuf = try arena.alloc(u16, n + 1);
        _ = dragQuery(hdrop, i, wbuf.ptr, n + 1);
        const utf8 = std.unicode.utf16LeToUtf8Alloc(arena, wbuf[0..n]) catch continue;
        if (utf8.len > 0) try files.append(arena, utf8);
    }
    if (files.items.len == 0) return null;
    return files.items;
}

/// readImage returns the clipboard image (CF_DIB) re-encoded as PNG bytes, or
/// null if there is no (supported) image. Windows only.
pub fn readImage(arena: std.mem.Allocator, io: Io, env: *std.process.Environ.Map) !?[]const u8 {
    if (env.get(sink_env) != null) return null;
    if (!is_windows) return null;
    const user32 = LoadLibraryA("user32.dll") orelse return null;
    const avail = try proc(IsClipboardFormatAvailableFn, user32, "IsClipboardFormatAvailable");
    const open = try proc(OpenClipboardFn, user32, "OpenClipboard");
    const close = try proc(CloseClipboardFn, user32, "CloseClipboard");
    const get = try proc(GetClipboardDataFn, user32, "GetClipboardData");

    if (avail(CF_DIB) == 0) return null;
    if (!openClipboardRetry(open, io)) return null;
    defer _ = close();
    const h = get(CF_DIB) orelse return null;
    const sz = GlobalSize(h);
    if (sz == 0) return null;
    const raw = GlobalLock(h) orelse return null;
    defer _ = GlobalUnlock(h);
    const ptr: [*]const u8 = @ptrCast(raw);
    return png.encodeDibToPng(arena, ptr[0..sz]) catch null;
}

/// readText returns the clipboard's Unicode text as UTF-8, or null if absent.
/// The test sink is also the read source, so captures never inspect the user's
/// clipboard while the harness is running.
pub fn readText(arena: std.mem.Allocator, io: Io, env: *std.process.Environ.Map) !?[]const u8 {
    if (env.get(sink_env)) |path| {
        if (path.len == 0) return null;
        const data = Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited) catch |e| switch (e) {
            error.FileNotFound => return null,
            else => return e,
        };
        return if (data.len == 0) null else data;
    }
    if (!is_windows) return null;
    const user32 = LoadLibraryA("user32.dll") orelse return null;
    const avail = try proc(IsClipboardFormatAvailableFn, user32, "IsClipboardFormatAvailable");
    const open = try proc(OpenClipboardFn, user32, "OpenClipboard");
    const close = try proc(CloseClipboardFn, user32, "CloseClipboard");
    const get = try proc(GetClipboardDataFn, user32, "GetClipboardData");

    if (avail(CF_UNICODETEXT) == 0) return null;
    if (!openClipboardRetry(open, io)) return null;
    defer _ = close();
    const h = get(CF_UNICODETEXT) orelse return null;
    const units = GlobalSize(h) / @sizeOf(u16);
    if (units == 0) return null;
    const raw = GlobalLock(h) orelse return null;
    defer _ = GlobalUnlock(h);
    const ptr: [*]const u16 = @ptrCast(@alignCast(raw));
    return decodeText(arena, ptr[0..units]);
}

fn decodeText(arena: std.mem.Allocator, units: []const u16) ?[]const u8 {
    const len = std.mem.indexOfScalar(u16, units, 0) orelse units.len;
    if (len == 0) return null;
    return std.unicode.utf16LeToUtf8Alloc(arena, units[0..len]) catch null;
}

test "clipboard text stops at the allocation boundary or the terminator" {
    const a = std.testing.allocator;
    const backing = [_]u16{ 'o', 'k', 'x', 0, 'y' };
    const bounded = decodeText(a, backing[0..2]).?;
    defer a.free(bounded);
    try std.testing.expectEqualStrings("ok", bounded);
    const terminated = decodeText(a, &backing).?;
    defer a.free(terminated);
    try std.testing.expectEqualStrings("okx", terminated);
    try std.testing.expect(decodeText(a, backing[3..]) == null);
}

test "empty clipboard sink consumes writes without IO" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put(sink_env, "");
    try std.testing.expect(try sink(undefined, &env, "isolated"));
    try writeText(arena.allocator(), undefined, &env, "isolated");
    try writeFiles(arena.allocator(), undefined, &env, &.{"isolated.txt"});
}

test "clipboard text fixture suppresses file and image reads" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put(sink_env, "fixture.txt");
    try std.testing.expect(try readFiles(std.testing.allocator, std.testing.io, &env) == null);
    try std.testing.expect(try readImage(std.testing.allocator, undefined, &env) == null);

    try env.put(sink_env, "");
    try std.testing.expect(try readFiles(std.testing.allocator, undefined, &env) == null);
    try std.testing.expect(try readImage(std.testing.allocator, undefined, &env) == null);
    try std.testing.expect(try readText(std.testing.allocator, undefined, &env) == null);
}

/// localTimestamp formats the current local time as YYYY-MM-DD_HHMMSS (matches
/// pasteFilename's fallback). Windows uses GetLocalTime; elsewhere falls back
/// to a UTC stamp from the epoch.
pub fn localTimestamp(arena: std.mem.Allocator, io: Io) ![]const u8 {
    if (is_windows) {
        var st: SystemTime = undefined;
        GetLocalTime(&st);
        return std.fmt.allocPrint(arena, "{d:0>4}-{d:0>2}-{d:0>2}_{d:0>2}{d:0>2}{d:0>2}", .{
            st.wYear, st.wMonth, st.wDay, st.wHour, st.wMinute, st.wSecond,
        });
    }
    const secs: u64 = @intCast(@max(0, @divTrunc(Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s)));
    const es: std.time.epoch.EpochSeconds = .{ .secs = secs };
    const day = es.getEpochDay();
    const yd = day.calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.allocPrint(arena, "{d:0>4}-{d:0>2}-{d:0>2}_{d:0>2}{d:0>2}{d:0>2}", .{
        yd.year, md.month.numeric(), md.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(),
    });
}

const SystemTime = extern struct {
    wYear: u16,
    wMonth: u16,
    wDayOfWeek: u16,
    wDay: u16,
    wHour: u16,
    wMinute: u16,
    wSecond: u16,
    wMilliseconds: u16,
};
extern "kernel32" fn GetLocalTime(lpSystemTime: *SystemTime) callconv(.winapi) void;

fn writeTextWindows(arena: std.mem.Allocator, io: Io, text: []const u8) !void {
    const user32 = LoadLibraryA("user32.dll") orelse return error.NoUser32;
    const openClipboard = try proc(OpenClipboardFn, user32, "OpenClipboard");
    const emptyClipboard = try proc(EmptyClipboardFn, user32, "EmptyClipboard");
    const setClipboardData = try proc(SetClipboardDataFn, user32, "SetClipboardData");
    const closeClipboard = try proc(CloseClipboardFn, user32, "CloseClipboard");

    const w16 = try std.unicode.utf8ToUtf16LeAllocZ(arena, text); // len excludes NUL
    const total = w16.len + 1; // include NUL terminator
    // The clipboard is a global mutex; another app holding it makes OpenClipboard
    // fail transiently — retry briefly, matching the read paths.
    if (!openClipboardRetry(openClipboard, io)) return error.OpenClipboard;
    defer _ = closeClipboard();
    _ = emptyClipboard();
    const h = GlobalAlloc(GMEM_MOVEABLE, total * 2) orelse return error.GlobalAlloc;
    const raw = GlobalLock(h) orelse return error.GlobalLock;
    const dst: [*]u16 = @ptrCast(@alignCast(raw));
    @memcpy(dst[0..w16.len], w16[0..w16.len]);
    dst[w16.len] = 0;
    _ = GlobalUnlock(h);
    // On success the clipboard owns the global memory; we must not free it.
    if (setClipboardData(CF_UNICODETEXT, h) == null) return error.SetClipboardData;
}

// sizeof(DROPFILES): pFiles(DWORD,4) + pt(POINT,8) + fNC(BOOL,4) + fWide(BOOL,4).
const dropfiles_header = 20;

/// dropfilesBuffer builds a CF_HDROP payload: a DROPFILES header (pFiles=20 so the
/// path list begins right after it; fWide=1 for UTF-16 paths) followed by each
/// path as UTF-16LE NUL-terminated, then a final extra NUL ending the list. Pure
/// and byte-explicit (no struct cast), so it's unit-tested without touching the
/// real clipboard.
fn dropfilesBuffer(arena: std.mem.Allocator, paths: []const []const u8) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    var hdr = @as([dropfiles_header]u8, @splat(0));
    std.mem.writeInt(u32, hdr[0..4], dropfiles_header, .little); // pFiles = offset to list
    std.mem.writeInt(i32, hdr[16..20], 1, .little); // fWide = TRUE
    try buf.appendSlice(arena, &hdr);
    for (paths) |p| {
        const w16 = try std.unicode.utf8ToUtf16LeAlloc(arena, p);
        for (w16) |u| try appendU16Le(arena, &buf, u);
        try appendU16Le(arena, &buf, 0); // terminate this path
    }
    try appendU16Le(arena, &buf, 0); // double-NUL terminates the list
    return buf.items;
}

fn appendU16Le(arena: std.mem.Allocator, buf: *std.ArrayList(u8), v: u16) !void {
    var b: [2]u8 = undefined;
    std.mem.writeInt(u16, &b, v, .little);
    try buf.appendSlice(arena, &b);
}

fn writeFilesWindows(arena: std.mem.Allocator, io: Io, paths: []const []const u8) !void {
    const user32 = LoadLibraryA("user32.dll") orelse return error.NoUser32;
    const openClipboard = try proc(OpenClipboardFn, user32, "OpenClipboard");
    const emptyClipboard = try proc(EmptyClipboardFn, user32, "EmptyClipboard");
    const setClipboardData = try proc(SetClipboardDataFn, user32, "SetClipboardData");
    const closeClipboard = try proc(CloseClipboardFn, user32, "CloseClipboard");

    const buf = try dropfilesBuffer(arena, paths);
    if (!openClipboardRetry(openClipboard, io)) return error.OpenClipboard;
    defer _ = closeClipboard();
    _ = emptyClipboard();
    const h = GlobalAlloc(GMEM_MOVEABLE, buf.len) orelse return error.GlobalAlloc;
    const raw = GlobalLock(h) orelse return error.GlobalLock;
    const dst: [*]u8 = @ptrCast(raw);
    @memcpy(dst[0..buf.len], buf);
    _ = GlobalUnlock(h);
    // On success the clipboard owns the global memory; we must not free it.
    if (setClipboardData(CF_HDROP, h) == null) return error.SetClipboardData;
}

test "dropfilesBuffer: DROPFILES header + double-NUL-terminated wide list" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const p0 = "C:\\a.txt";
    const p1 = "C:\\bb.txt";
    const buf = try dropfilesBuffer(a, &.{ p0, p1 });
    // Header: pFiles == 20, fWide == 1 (at offset 16).
    try std.testing.expectEqual(@as(u32, 20), std.mem.readInt(u32, buf[0..4], .little));
    try std.testing.expectEqual(@as(i32, 1), std.mem.readInt(i32, buf[16..20], .little));
    // Length: header + ((len0+1) + (len1+1) + 1) wchars (ASCII → 1 wchar/byte) * 2.
    const expected = dropfiles_header + ((p0.len + 1) + (p1.len + 1) + 1) * 2;
    try std.testing.expectEqual(expected, buf.len);
    // First path's first wide char is 'C' little-endian.
    try std.testing.expectEqual(@as(u8, 'C'), buf[dropfiles_header]);
    try std.testing.expectEqual(@as(u8, 0), buf[dropfiles_header + 1]);
    // Ends with the path's NUL and the extra list NUL (4 zero bytes).
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, buf[buf.len - 4 ..]);
}

// ---- Unix -------------------------------------------------------------------

fn writeTextUnix(arena: std.mem.Allocator, io: Io, text: []const u8) !void {
    const tools = [_][]const []const u8{
        &.{"wl-copy"},
        &.{ "xclip", "-selection", "clipboard" },
        &.{ "xsel", "--clipboard", "--input" },
    };
    for (tools) |argv| {
        var child = std.process.spawn(io, .{
            .argv = argv,
            .stdin = .pipe,
            .stdout = .ignore,
            .stderr = .ignore,
        }) catch continue;
        if (child.stdin) |in| {
            in.writeStreamingAll(io, text) catch {};
            in.close(io);
            child.stdin = null;
        }
        _ = child.wait(io) catch {};
        return;
    }
    _ = arena;
    return error.NoClipboardTool;
}
