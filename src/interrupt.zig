//! Console interrupts reach the wrapper and the foreground child independently.
//! The wrapper waits through the first press and stops the Windows job on a
//! second press within the escape window. Interactive sessions own the console,
//! so their wrapper only survives every press and never stops the child.

const std = @import("std");
const is_windows = @import("builtin").os.tag == .windows;

const escape_ms = 3000;
pub const code: u8 = 130;

extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
extern "kernel32" fn WaitForMultipleObjects(count: u32, handles: [*]const *anyopaque, wait_all: i32, ms: u32) callconv(.winapi) u32;
extern "kernel32" fn SetConsoleCtrlHandler(handler: ?*const fn (u32) callconv(.winapi) i32, add: i32) callconv(.winapi) i32;
extern "kernel32" fn CreateEventW(attrs: ?*anyopaque, manual_reset: i32, initial: i32, name: ?[*:0]const u16) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn SetEvent(h: *anyopaque) callconv(.winapi) i32;
extern "kernel32" fn WaitForSingleObject(h: *anyopaque, ms: u32) callconv(.winapi) u32;
extern "kernel32" fn ResetEvent(h: *anyopaque) callconv(.winapi) i32;

var event: ?*anyopaque = null;
var last_press: std.atomic.Value(u64) = .init(0);
var escaped: bool = false;

pub const Mode = enum { foreground, interactive };
var mode: Mode = .foreground;

pub fn recordEscape() void {
    escaped = true;
}

pub fn didEscape() bool {
    return escaped;
}

fn forcedPress(kind: u32, tick: u64) bool {
    if (kind > 1) return false; // Ctrl+C and Ctrl+Break
    const previous = last_press.swap(tick, .monotonic);
    return previous != 0 and tick -| previous <= escape_ms;
}

fn onConsoleEvent(kind: u32) callconv(.winapi) i32 {
    if (kind > 1) return 0;
    if (mode == .interactive) return 1;
    if (forcedPress(kind, GetTickCount64() + 1)) _ = SetEvent(event.?);
    return 1;
}

pub const testConsoleEvent = if (@import("builtin").is_test) onConsoleEvent else {};

/// The event is retained so an in-flight handler always has a valid handle.
/// Interactive mode returns the event too, but the handler never signals it.
pub fn arm(wanted: Mode) !?*anyopaque {
    if (!is_windows) return null;
    mode = wanted;
    if (event == null) event = CreateEventW(null, 1, 0, null) orelse return error.InterruptSetupFailed;
    if (ResetEvent(event.?) == 0) return error.InterruptSetupFailed;
    last_press.store(0, .monotonic);
    if (SetConsoleCtrlHandler(&onConsoleEvent, 1) == 0) return error.InterruptSetupFailed;
    return event;
}

pub fn disarm() void {
    if (!is_windows) return;
    _ = SetConsoleCtrlHandler(&onConsoleEvent, 0);
}

/// The child takes precedence if both handles are signalled.
pub fn waitForEscape(child: *anyopaque, escape: *anyopaque) !bool {
    const handles = [_]*anyopaque{ child, escape };
    return switch (WaitForMultipleObjects(handles.len, &handles, 0, 0xFFFFFFFF)) {
        0 => false,
        1 => true,
        else => error.InterruptWaitFailed,
    };
}

/// statusByte maps a Windows exit status onto nix's byte-wide exit codes: a
/// console interrupt reads as the interrupt code, and a status that truncates
/// to zero never reads as success.
pub fn statusByte(raw: u32) u8 {
    if (raw == 0xC000013A) return code; // STATUS_CONTROL_C_EXIT
    const low: u8 = @truncate(raw);
    return if (low == 0 and raw != 0) 1 else low;
}

pub fn fired() bool {
    return last_press.load(.monotonic) != 0;
}

test "interactive mode consumes every interrupt without arming the escape" {
    if (!is_windows) return error.SkipZigTest;
    const escape = (try arm(.interactive)).?;
    defer disarm();
    try std.testing.expectEqual(@as(i32, 1), onConsoleEvent(0));
    try std.testing.expectEqual(@as(i32, 1), onConsoleEvent(1));
    try std.testing.expectEqual(@as(i32, 0), onConsoleEvent(2)); // console close
    try std.testing.expectEqual(@as(u32, 258), WaitForSingleObject(escape, 0)); // WAIT_TIMEOUT
    try std.testing.expect(!fired());
}

test "a second console interrupt forces escape only within the window" {
    last_press.store(0, .monotonic);
    defer last_press.store(0, .monotonic);
    try std.testing.expect(!forcedPress(0, 10));
    try std.testing.expect(!forcedPress(2, 3000)); // console close
    try std.testing.expect(!forcedPress(1, 10 + escape_ms + 1));
    try std.testing.expect(forcedPress(0, 10 + escape_ms + 2));
}
