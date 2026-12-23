//! Windows elevation and literal path transport for the elevated cmd session.

const std = @import("std");
const proc = @import("proc.zig");

// ShellExecuteExW is the only way to raise privileges: elevation is a shell
// service (it prompts through UAC and starts the process under a different
// token), not something CreateProcess can ask for. shell32 is loaded lazily,
// like the clipboard's user32 - a console app does not otherwise pull it in,
// and the resolve hot path must not pay for a DLL that only `sudo` actions use.
const SHELLEXECUTEINFOW = extern struct {
    cbSize: u32,
    fMask: u32,
    hwnd: ?*anyopaque,
    lpVerb: ?[*:0]const u16,
    lpFile: ?[*:0]const u16,
    lpParameters: ?[*:0]const u16,
    lpDirectory: ?[*:0]const u16,
    nShow: i32,
    hInstApp: ?*anyopaque,
    lpIDList: ?*anyopaque,
    lpClass: ?[*:0]const u16,
    hkeyClass: ?*anyopaque,
    dwHotKey: u32,
    hIcon: ?*anyopaque,
    hProcess: ?*anyopaque,
};
const ShellExecuteExWFn = *const fn (*SHELLEXECUTEINFOW) callconv(.winapi) i32;
extern "kernel32" fn LoadLibraryA(lpLibFileName: [*:0]const u8) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GetProcAddress(hModule: *anyopaque, lpProcName: [*:0]const u8) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;
extern "kernel32" fn GetSystemDirectoryW(buf: [*]u16, len: u32) callconv(.winapi) u32;
extern "kernel32" fn GetFullPathNameW(path: [*:0]const u16, len: u32, buf: ?[*]u16, file_part: ?*[*]u16) callconv(.winapi) u32;

/// Resolve relative, drive-relative and drive-rooted paths in the caller.
pub fn workingDirectory(arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    if (!proc.is_windows) return path;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidWorkingDirectory;
    const wide = try std.unicode.wtf8ToWtf16LeAllocZ(arena, path);
    const needed = GetFullPathNameW(wide.ptr, 0, null, null);
    if (needed == 0) return error.InvalidWorkingDirectory;
    const buf = try arena.alloc(u16, needed);
    const len = GetFullPathNameW(wide.ptr, needed, buf.ptr, null);
    if (len == 0 or len >= needed) return error.InvalidWorkingDirectory;
    return std.unicode.wtf16LeToWtf8Alloc(arena, buf[0..len]);
}

pub const ElevatedCommand = struct {
    line: []const u8,
    script_dirs: ?[]const u8 = null,
};

pub const ElevationLaunch = struct { exe: []const u8, params: []const u8 };

fn psBase64(arena: std.mem.Allocator, value: []const u8) ![]const u8 {
    const bytes = std.mem.sliceAsBytes(try std.unicode.wtf8ToWtf16LeAlloc(arena, value));
    const enc = std.base64.standard.Encoder;
    return enc.encode(try arena.alloc(u8, enc.calcSize(bytes.len)), bytes);
}

pub fn launchArgs(arena: std.mem.Allocator, command: ElevatedCommand, cwd: []const u8, comspec: []const u8, mode: proc.CmdMode) ElevateError!ElevationLaunch {
    const params = try std.fmt.allocPrint(arena, "/d /v:off {s}", .{try proc.cmdParams(arena, mode, command.line)});
    const scripts = command.script_dirs orelse return .{ .exe = comspec, .params = params };

    // Cmd expands environment references once. Supplying paths through the
    // environment keeps embedded % (including %NAME%) literal in that pass.
    // The elevated launcher carries them in memory across the UAC boundary.
    var system: [std.fs.max_path_bytes]u16 = undefined;
    const len = GetSystemDirectoryW(&system, system.len);
    if (len == 0 or len >= system.len) return error.ElevationUnsupported;
    const system_dir = try std.unicode.wtf16LeToWtf8Alloc(arena, system[0..len]);
    const powershell = try std.fs.path.join(arena, &.{ system_dir, "WindowsPowerShell", "v1.0", "powershell.exe" });
    const cmd = if (std.ascii.eqlIgnoreCase(comspec, "cmd.exe"))
        try std.fs.path.join(arena, &.{ system_dir, "cmd.exe" })
    else
        comspec;
    const script = try std.fmt.allocPrint(arena,
        \\$ErrorActionPreference = 'Stop'
        \\function Decode($s) {{ [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($s)) }}
        \\$env:NIX_ELEVATED_CWD = Decode '{s}'
        \\$env:NIX_ELEVATED_SCRIPTS = Decode '{s}'
        \\$start = [System.Diagnostics.ProcessStartInfo]::new()
        \\$start.FileName = Decode '{s}'
        \\$start.Arguments = Decode '{s}'
        \\$start.UseShellExecute = $false
        \\$child = [System.Diagnostics.Process]::Start($start)
        \\$child.WaitForExit()
        \\exit $child.ExitCode
    , .{ try psBase64(arena, cwd), try psBase64(arena, scripts), try psBase64(arena, cmd), try psBase64(arena, params) });
    const encoded = try psBase64(arena, script);
    return .{ .exe = powershell, .params = try std.fmt.allocPrint(arena, "-NoProfile -EncodedCommand {s}", .{encoded}) };
}

/// ElevateError is spelled out rather than inferred because off Windows the
/// function returns on its first line, and an inferred set would then hold only
/// the errors that early return can produce. Callers that name
/// error.ElevationDeclined (run.zig does, to report a refusal as a decision)
/// would stop compiling for every non-Windows target, which the linux compile
/// check catches.
pub const ElevateError = error{
    /// No elevation here: not Windows, or shell32/ShellExecuteExW is missing.
    ElevationUnsupported,
    /// "No" at the UAC prompt.
    ElevationDeclined,
    /// The shell refused for any other reason.
    SpawnFailed,
    OutOfMemory,
    /// A command string that is not valid WTF-8 cannot be handed to the wide
    /// API. Unreachable in practice - argv arrives as WTF-8 already.
    InvalidWtf8,
};

/// spawnElevated starts `command` in an ELEVATED shell of its own, after the
/// UAC prompt the user answers. It never waits: an elevated process runs under
/// a different token and cannot write into this console, so it gets its own
/// window (`/k`, so it stays up and its output can be read) and nix returns as
/// soon as it is started.
///
/// error.ElevationDeclined is the ordinary outcome of answering "No" at the UAC
/// prompt - a decision, not a fault, and callers report it as such.
///
/// There is no environment parameter because ShellExecuteEx has nowhere to put
/// one: the elevated process is built by the shell, with the invoking user's
/// own environment. Anything the command needs to inherit has to be written
/// into the command string itself (see run.zig's elevated prelude).
pub fn spawnElevated(arena: std.mem.Allocator, command: ElevatedCommand, cwd: []const u8, comspec: []const u8) ElevateError!void {
    if (!proc.is_windows) return error.ElevationUnsupported;
    const shell32 = LoadLibraryA("shell32.dll") orelse return error.ElevationUnsupported;
    const exec: ShellExecuteExWFn = @ptrCast(@alignCast(GetProcAddress(shell32, "ShellExecuteExW") orelse
        return error.ElevationUnsupported));

    // Elevation needs the working-directory guard to run before any AutoRun
    // command and to read exclamation marks in the directory literally.
    const launch = try launchArgs(arena, command, cwd, comspec, .keep);
    var info: SHELLEXECUTEINFOW = std.mem.zeroes(SHELLEXECUTEINFOW);
    info.cbSize = @sizeOf(SHELLEXECUTEINFOW);
    // NOASYNC: nix usually exits within milliseconds of this call, and without
    // it the elevation request can be abandoned with the process that made it.
    // FLAG_NO_UI: the shell must not put up its own error dialog - a modal box
    // nobody asked for blocks the terminal until someone clicks it, and nix
    // reports the failure itself. It does not touch the UAC consent prompt.
    info.fMask = 0x00000100 | 0x00000400; // SEE_MASK_NOASYNC | SEE_MASK_FLAG_NO_UI
    info.lpVerb = (try std.unicode.wtf8ToWtf16LeAllocZ(arena, "runas")).ptr;
    info.lpFile = (try std.unicode.wtf8ToWtf16LeAllocZ(arena, launch.exe)).ptr;
    info.lpParameters = (try std.unicode.wtf8ToWtf16LeAllocZ(arena, launch.params)).ptr;
    info.lpDirectory = (try std.unicode.wtf8ToWtf16LeAllocZ(arena, cwd)).ptr;
    info.nShow = 1; // SW_SHOWNORMAL
    if (exec(&info) != 0) return;
    return switch (GetLastError()) {
        1223 => error.ElevationDeclined, // ERROR_CANCELLED - "No" at the prompt
        else => error.SpawnFailed,
    };
}
