//! Tests for proc.zig's spawn-and-read primitives, which need a REAL child to
//! mean anything: how a producer's output ends, and whether a consumer that
//! stops early leaves a process behind. They live beside proc.zig rather than
//! inside it because they are small integration tests.

const std = @import("std");
const proc = @import("proc.zig");
const interrupt = @import("interrupt.zig");

/// Collector drives pumpLines through forEachLine against a REAL child, the
/// only way to exercise how a child's output actually ends, including its last
/// line.
const Collector = struct {
    arena: std.mem.Allocator,
    lines: std.ArrayList([]const u8) = .empty,

    fn onLine(ctx: *anyopaque, line: []const u8) anyerror!void {
        const self: *Collector = @ptrCast(@alignCast(ctx));
        try self.lines.append(self.arena, try self.arena.dupe(u8, line));
    }
};

test "forEachLine delivers every line, including a last one with no newline" {
    if (!proc.is_windows) return error.SkipZigTest; // the fixture below is cmd
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const io = std.testing.io;

    var c = Collector{ .arena = a };
    // `echo` writes CRLF; `set /p` writes its text with NO newline after it,
    // and on Windows that end arrives as a read error rather than a zero-length
    // read - so a pump that returns on the error loses "three" entirely.
    try proc.forEachLine(a, io, &.{ "cmd", "/c", "echo one& echo two& <NUL set /p=three" }, ".", .{ .ctx = &c, .func = Collector.onLine });
    try std.testing.expectEqual(@as(usize, 3), c.lines.items.len);
    try std.testing.expectEqualStrings("one", c.lines.items[0]); // CR trimmed
    try std.testing.expectEqualStrings("two", c.lines.items[1]);
    try std.testing.expectEqualStrings("three", c.lines.items[2]);
}

/// KeepAll is a LineTransform that forwards every line untouched - enough to
/// drive the pipeline end to end without an interactive consumer.
const KeepAll = struct {
    fn keep(_: *anyopaque, line: []const u8) ?[]const u8 {
        return line;
    }
};

test "runPipelineFiltered forwards the producer's lines and reports the count" {
    if (!proc.is_windows) return error.SkipZigTest; // cmd fixtures
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var unused: u8 = 0;

    // `sort` stands in for fzf: it reads stdin to EOF, writes stdout, and exits
    // on its own, so the spawn/pump/reap sequence runs exactly as it does under
    // fzf - without a TUI that a test cannot answer.
    const res = try proc.runPipelineFiltered(
        a,
        std.testing.io,
        &.{ "cmd", "/c", "echo beta& echo alpha& echo gamma" },
        &.{ "cmd", "/c", "sort" },
        ".",
        null,
        .{ .ctx = &unused, .func = KeepAll.keep },
        0,
        true,
    );
    try std.testing.expectEqual(@as(usize, 3), res.forwarded);
    try std.testing.expect(std.mem.indexOf(u8, res.output, "alpha") != null);

    // The cap stops the pump early, which is the path that must KILL the
    // producer rather than wait on it.
    const capped = try proc.runPipelineFiltered(
        a,
        std.testing.io,
        &.{ "cmd", "/c", "echo beta& echo alpha& echo gamma" },
        &.{ "cmd", "/c", "sort" },
        ".",
        null,
        .{ .ctx = &unused, .func = KeepAll.keep },
        2,
        true,
    );
    try std.testing.expectEqual(@as(usize, 2), capped.forwarded);
}

// ---- a producer that fails to start must not strand the filter (NIX-004) ----

const PROCESSENTRY32W = extern struct {
    dwSize: u32,
    cntUsage: u32,
    th32ProcessID: u32,
    th32DefaultHeapID: usize,
    th32ModuleID: u32,
    cntThreads: u32,
    th32ParentProcessID: u32,
    pcPriClassBase: i32,
    dwFlags: u32,
    szExeFile: [260]u16,
};
extern "kernel32" fn CreateToolhelp32Snapshot(flags: u32, pid: u32) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn Process32FirstW(snap: ?*anyopaque, entry: *PROCESSENTRY32W) callconv(.winapi) i32;
extern "kernel32" fn Process32NextW(snap: ?*anyopaque, entry: *PROCESSENTRY32W) callconv(.winapi) i32;
extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;
extern "kernel32" fn CloseHandle(h: ?*anyopaque) callconv(.winapi) i32;

/// liveChildren counts this process's live children named `exe`. The pipeline
/// hides its Child structs, so the process table is the only witness to one
/// left behind. A listing that cannot be taken is an error, never zero: "no
/// evidence" must not read as "nothing left behind".
fn liveChildren(comptime exe: []const u8) !usize {
    const snap = CreateToolhelp32Snapshot(2, 0); // TH32CS_SNAPPROCESS
    if (snap == null or @intFromPtr(snap) == std.math.maxInt(usize)) return error.NoProcessSnapshot; // INVALID_HANDLE_VALUE
    defer _ = CloseHandle(snap);
    const me = GetCurrentProcessId();
    var e: PROCESSENTRY32W = undefined;
    e.dwSize = @sizeOf(PROCESSENTRY32W);
    var n: usize = 0;
    var ok = Process32FirstW(snap, &e);
    if (ok == 0) return error.NoProcessSnapshot; // a real listing always has entries
    while (ok != 0) : (ok = Process32NextW(snap, &e)) {
        if (e.th32ParentProcessID != me) continue;
        const name = std.mem.sliceTo(&e.szExeFile, 0);
        if (name.len != exe.len) continue;
        var same = true;
        for (name, exe) |w, c| if (w > 0x7f or std.ascii.toLower(@intCast(w)) != c) {
            same = false;
        };
        if (same) n += 1;
    }
    return n;
}

/// A killed and waited child can stay in the snapshot briefly; a stranded one
/// blocks on stdin and stays for the whole 2 s.
fn settledChildren(comptime exe: []const u8, want: usize) !usize {
    var n = try liveChildren(exe);
    var tries: usize = 0;
    while (n > want and tries < 40) : (tries += 1) {
        try std.testing.io.sleep(.{ .nanoseconds = 50 * std.time.ns_per_ms }, .awake);
        n = try liveChildren(exe);
    }
    return n;
}

test "a producer that cannot start leaves no filter process behind" {
    if (!proc.is_windows) return error.SkipZigTest; // findstr + toolhelp
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var unused: u8 = 0;

    // findstr stands in for fzf: it blocks reading stdin until the pipe closes,
    // so if the pipeline forgets it - handle open, never killed - it is still
    // there after the call returns, exactly like a stranded fzf in a terminal.
    const missing = &.{"nix-test-no-such-producer"};
    const before = try liveChildren("findstr.exe");
    try std.testing.expectError(error.FileNotFound, proc.runPipeline(a, std.testing.io, missing, &.{ "findstr", "x" }, ".", null));
    try std.testing.expectEqual(before, try settledChildren("findstr.exe", before));

    try std.testing.expectError(error.FileNotFound, proc.runPipelineFiltered(
        a,
        std.testing.io,
        missing,
        &.{ "findstr", "x" },
        ".",
        null,
        .{ .ctx = &unused, .func = KeepAll.keep },
        0,
        true,
    ));
    try std.testing.expectEqual(before, try settledChildren("findstr.exe", before));
}

test "an interactive run ignores the double-press escape that stops a foreground run" {
    if (!proc.is_windows) return error.SkipZigTest;
    const io = std.testing.io;
    const argv = &[_][]const u8{ "cmd", "/d", "/c", "ping", "-n", "3", "127.0.0.1", ">nul" };
    const press = struct {
        fn twice() void {
            std.Io.sleep(std.testing.io, .{ .nanoseconds = 300 * std.time.ns_per_ms }, .awake) catch {};
            _ = interrupt.testConsoleEvent(0);
            _ = interrupt.testConsoleEvent(1);
        }
    };
    {
        const presser = try std.Thread.spawn(.{}, press.twice, .{});
        const code = try proc.runInteractive(io, argv, ".", null);
        presser.join();
        try std.testing.expectEqual(@as(u8, 0), code);
        try std.testing.expect(!interrupt.didEscape());
    }
    const presser = try std.Thread.spawn(.{}, press.twice, .{});
    const code = try proc.runInheritEnv(io, argv, ".", null);
    presser.join();
    try std.testing.expectEqual(interrupt.code, code);
    try std.testing.expect(interrupt.didEscape());
}

test "a single interrupt stops a foreground run whose child exits 0" {
    if (!proc.is_windows) return error.SkipZigTest;
    const io = std.testing.io;
    const argv = &[_][]const u8{ "cmd", "/d", "/c", "ping", "-n", "2", "127.0.0.1", ">nul" };
    const press = struct {
        fn once() void {
            std.Io.sleep(std.testing.io, .{ .nanoseconds = 300 * std.time.ns_per_ms }, .awake) catch {};
            _ = interrupt.testConsoleEvent(0);
        }
    };
    const presser = try std.Thread.spawn(.{}, press.once, .{});
    const code = try proc.runInheritEnv(io, argv, ".", null);
    presser.join();
    try std.testing.expectEqual(interrupt.code, code);
}

test "the full Windows status survives a foreground run" {
    if (!proc.is_windows) return error.SkipZigTest;
    const io = std.testing.io;
    try std.testing.expectEqual(@as(u8, 1), try proc.runInheritEnv(io, &.{ "cmd", "/d", "/c", "exit 256" }, ".", null));
    try std.testing.expectEqual(interrupt.code, try proc.runInheritEnv(io, &.{ "cmd", "/d", "/c", "exit -1073741510" }, ".", null));
}

test "statusByte maps the Ctrl+C status and never truncates to success" {
    try std.testing.expectEqual(interrupt.code, interrupt.statusByte(0xC000013A));
    try std.testing.expectEqual(@as(u8, 1), interrupt.statusByte(0x100));
    try std.testing.expectEqual(@as(u8, 1), interrupt.statusByte(0xC0000100));
    try std.testing.expectEqual(@as(u8, 3), interrupt.statusByte(3));
    try std.testing.expectEqual(@as(u8, 0), interrupt.statusByte(0));
}
