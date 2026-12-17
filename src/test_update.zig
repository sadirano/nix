//! Shared real-file lock fixture for write-back regression tests.
const std = @import("std");
const App = @import("app.zig").App;
const Io = std.Io;

extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, ?*const anyopaque, u32, u32, ?std.os.windows.HANDLE) callconv(.winapi) std.os.windows.HANDLE;

pub fn preserves(file: []const u8, comptime update: fn (*App) anyerror!void) !void {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", a);
    const path = try @import("store.zig").fromSlash(a, try std.fs.path.join(a, &.{ home, file }));
    try Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?);
    const original = "[trusted]\nkeep = 'other|:keep'\n";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = original });
    var env: std.process.Environ.Map = .init(a);
    var buffer: [4096]u8 = undefined;
    var writer: Io.Writer = .fixed(&buffer);
    var app: App = .{ .arena = a, .io = io, .out = &writer, .err = &writer, .environ = .empty, .env_map = &env, .home = home, .argv0 = "nix", .json = false, .no_prompt = true };
    {
        const wide = try std.unicode.wtf8ToWtf16LeAllocZ(a, path);
        // Deny read sharing but permit replacing the name, reproducing destructive write-back.
        const handle = CreateFileW(wide.ptr, 0x40000000, 6, null, 3, 0x80, null);
        if (handle == std.os.windows.INVALID_HANDLE_VALUE) return error.LockFixtureFailed;
        defer std.os.windows.CloseHandle(handle);
        const read_error = if (Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited)) |_| return error.LockDidNotBlockRead else |e| e;
        try std.testing.expectError(read_error, update(&app));
    }
    try std.testing.expectEqualStrings(original, try Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited));
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), path) != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, writer.buffered(), "\n"));
}
