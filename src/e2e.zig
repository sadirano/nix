//! End-to-end harness: drives the real nix exe as a child process against a
//! scratch NIX_HOME. Covers the
//! dispatch/IO seam the unit tests can't reach: add/resolve/remove,
//! actions, segments, export→import, and the read-only --resolve guarantee.
//! Interactive paths (fzf pickers, navigation subshells) and --secret (it edits
//! the real Windows Credential Manager) are deliberately out of scope.
//!
//! Windows-first, but it runs green on POSIX: a check whose SUBJECT is
//! Windows (cmd's quoting, UAC, the registry PATH, the .exe wrappers, and
//! the .cmd context-source fixtures) is wrapped in `c.windowsOnly(...)`,
//! which skips it there and counts it separately from a missing-tool skip.
//!
//! Run with `zig build e2e`; argv[1] is the nix exe to test.

const std = @import("std");
const Io = std.Io;
const util = @import("util.zig");
const proc = @import("proc.zig");
const config = @import("config.zig");
const actions = @import("actions.zig");

const RunResult = struct { out: []const u8, err: []const u8, code: u8 };

const Ctx = struct {
    arena: std.mem.Allocator,
    io: Io,
    exe: []const u8,
    env: *std.process.Environ.Map,
    /// cwd every child runs in (never the repo, so stray writes land in scratch).
    work: []const u8,
    checks: usize = 0,
    fails: usize = 0,
    skips: usize = 0,
    /// Checks whose SUBJECT is Windows (cmd's quoting, UAC, the registry PATH,
    /// the .exe wrappers). Reported, never failed: unlike a missing tool, no
    /// install would make them runnable here.
    platform_skips: usize = 0,

    fn run(c: *Ctx, args: []const []const u8) !RunResult {
        return c.runAnswering(args, null);
    }

    /// trust runs `--trust` the way a person does: with a console (see
    /// NIX_E2E_TTY) and a `y` at the confirmation. Every approval in the suite
    /// goes through here, so a change that stops asking shows up as the answer
    /// going unread rather than as silence.
    fn trust(c: *Ctx, args: []const []const u8) !RunResult {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(c.arena, "--trust");
        try argv.appendSlice(c.arena, args);
        return c.runAnswering(argv.items, "y\n");
    }

    fn runAnswering(c: *Ctx, args: []const []const u8, answer: ?[]const u8) !RunResult {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(c.arena, c.exe);
        try argv.appendSlice(c.arena, args);
        return c.runCommand(argv.items, answer);
    }

    fn runCommand(c: *Ctx, argv: []const []const u8, answer: ?[]const u8) !RunResult {
        var child = try std.process.spawn(c.io, .{
            .argv = argv,
            .cwd = .{ .path = c.work },
            .stdin = if (answer == null) .ignore else .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
            .environ_map = c.env,
        });
        if (answer) |a| {
            var wb: [64]u8 = undefined;
            var w = child.stdin.?.writer(c.io, &wb);
            w.interface.writeAll(a) catch {};
            w.interface.flush() catch {};
            child.stdin.?.close(c.io);
            child.stdin = null;
        }
        return c.collect(&child);
    }

    fn collect(c: *Ctx, child: *std.process.Child) !RunResult {
        var ob: [4096]u8 = undefined;
        var or_ = child.stdout.?.reader(c.io, &ob);
        const out = or_.interface.allocRemaining(c.arena, .unlimited) catch "";
        var eb: [4096]u8 = undefined;
        var er = child.stderr.?.reader(c.io, &eb);
        const errout = er.interface.allocRemaining(c.arena, .unlimited) catch "";
        const term = try child.wait(c.io);
        return .{ .out = out, .err = errout, .code = switch (term) {
            .exited => |code| code,
            else => 255,
        } };
    }

    fn check(c: *Ctx, ok: bool, name: []const u8, res: ?RunResult) void {
        c.checks += 1;
        if (ok) {
            std.debug.print("ok   {s}\n", .{name});
            return;
        }
        c.fails += 1;
        std.debug.print("FAIL {s}\n", .{name});
        if (res) |r| {
            std.debug.print("  code: {d}\n  stdout: {s}\n  stderr: {s}\n", .{ r.code, r.out, r.err });
        }
    }

    /// skip records a check that could not run here - a search path whose
    /// external tool (rg, fd) is not installed. Counted and printed rather than
    /// dropped in silence: a gate that leaves no trace reads exactly like a
    /// check nobody wrote, and the tally at the end would call it a pass.
    fn skip(c: *Ctx, name: []const u8, needs: []const u8) void {
        c.skips += 1;
        std.debug.print("skip {s} (needs {s})\n", .{ name, needs });
    }

    /// windowsOnly gates a check or a block whose subject is Windows itself.
    /// True on Windows; elsewhere it records the skip and answers false, so
    /// the caller writes `if (c.windowsOnly("...")) { ... }` and the run stays
    /// green on a POSIX box with fewer checks, each skip counted.
    fn windowsOnly(c: *Ctx, name: []const u8) bool {
        if (proc.is_windows) return true;
        c.platform_skips += 1;
        std.debug.print("skip {s} (Windows only)\n", .{name});
        return false;
    }

    /// has reports whether a tool is on PATH, for gating the checks that shell
    /// out to it.
    fn has(c: *Ctx, name: []const u8) bool {
        return proc.findInPath(c.arena, c.io, c.env, name) != null;
    }
};

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

/// Case-insensitive path equality (Windows paths round-trip through the store).
fn pathEql(a: []const u8, b: []const u8) bool {
    return util.eqlFoldAscii(a, b);
}

fn hasLine(hay: []const u8, want: []const u8) bool {
    var lines = std.mem.splitScalar(u8, hay, '\n');
    while (lines.next()) |l| if (std.mem.eql(u8, trim(l), want)) return true;
    return false;
}

/// failRowNaming finds a `[fail] <label>` row whose text contains `fragment`.
fn failRowNaming(hay: []const u8, label: []const u8, fragment: []const u8) bool {
    var lines = std.mem.splitScalar(u8, hay, '\n');
    while (lines.next()) |l| {
        const t = trim(l);
        if (std.mem.startsWith(u8, t, "[fail] ") and std.mem.startsWith(u8, trim(t["[fail] ".len..]), label) and
            std.mem.indexOf(u8, t, fragment) != null) return true;
    }
    return false;
}

fn searchExpected(c: *Ctx, path: []const u8) ![]const u8 {
    if (!proc.is_windows or c.env.get("MSYSTEM") != null) return path;
    return std.mem.replaceOwned(u8, c.arena, path, "/", "\\");
}

/// hasLineFold is hasLine with case-insensitive comparison (for lines carrying
/// Windows paths, which round-trip through the store case-normalized).
fn hasLineFold(hay: []const u8, want: []const u8) bool {
    var lines = std.mem.splitScalar(u8, hay, '\n');
    while (lines.next()) |l| if (pathEql(trim(l), want)) return true;
    return false;
}

fn orderedFragments(hay: []const u8, fragments: []const []const u8) bool {
    var offset: usize = 0;
    for (fragments) |fragment| {
        const pos = std.mem.indexOf(u8, hay[offset..], fragment) orelse return false;
        offset += pos + fragment.len;
    }
    return true;
}

fn pasteDoctorSection(out: []const u8) []const u8 {
    const heading = "Paste hooks  (~/.nix/hooks.toml)\n";
    const start = std.mem.indexOf(u8, out, heading) orelse return "";
    const body = out[start + heading.len ..];
    const end = std.mem.indexOf(u8, body, "\nSummary:") orelse body.len;
    return body[0..end];
}

/// hasRow reports whether any line's first whitespace-delimited token equals
/// `name` — i.e. a table row for that entry (not a substring anywhere).
fn hasRow(hay: []const u8, name: []const u8) bool {
    var lines = std.mem.splitScalar(u8, hay, '\n');
    while (lines.next()) |l| {
        const t = trim(l);
        const end = std.mem.indexOfAny(u8, t, " \t") orelse t.len;
        if (std.mem.eql(u8, t[0..end], name)) return true;
    }
    return false;
}

fn readFileOr(c: *Ctx, path: []const u8, fallback: []const u8) []const u8 {
    return Io.Dir.cwd().readFileAlloc(c.io, path, c.arena, .unlimited) catch fallback;
}

fn hookPaste(c: *Ctx, clip: []const u8, text_input: []const u8, typed: ?[]const u8) !RunResult {
    return hookPasteAlias(c, "ph", clip, text_input, typed);
}

fn hookPasteAlias(c: *Ctx, alias: []const u8, clip: []const u8, text_input: []const u8, typed: ?[]const u8) !RunResult {
    try writeFile(c, clip, text_input);
    return if (typed) |name| c.run(&.{ alias, "--paste", name }) else c.run(&.{ alias, "--paste" });
}

fn hookSavedAt(c: *Ctx, r: RunResult, path: []const u8, input: []const u8) bool {
    const printed = trim(r.out);
    if (printed.len != path.len) return false;
    for (printed, path) |left, right| {
        const a = std.ascii.toLower(if (left == '\\') '/' else left);
        const b = std.ascii.toLower(if (right == '\\') '/' else right);
        if (a != b) return false;
    }
    return r.code == 0 and
        std.mem.eql(u8, readFileOr(c, path, ""), input);
}

fn hookSavedDefault(c: *Ctx, r: RunResult, target: []const u8, input: []const u8) bool {
    const path = trim(r.out);
    const base = std.fs.path.basename(path);
    return r.code == 0 and std.mem.endsWith(u8, base, ".md") and
        std.mem.indexOfScalar(u8, base, '_') != null and
        pathEql(std.fs.path.dirname(path) orelse "", target) and
        std.mem.eql(u8, readFileOr(c, path, ""), input);
}

fn hookRequestHas(c: *Ctx, path: []const u8, alias: []const u8, key: []const u8) bool {
    const raw = readFileOr(c, path, "");
    const value = std.json.parseFromSliceLeaky(std.json.Value, c.arena, raw, .{}) catch return false;
    if (value != .object) return false;
    const request_alias = value.object.get("alias") orelse return false;
    const hook_key = value.object.get("hook_key") orelse return false;
    return request_alias == .string and std.mem.eql(u8, request_alias.string, alias) and
        hook_key == .string and std.mem.eql(u8, hook_key.string, key);
}

fn hookStageEmpty(c: *Ctx, temp: []const u8) !bool {
    var dir = try Io.Dir.cwd().openDir(c.io, temp, .{ .iterate = true });
    defer dir.close(c.io);
    var it = dir.iterate();
    while (try it.next(c.io)) |entry| {
        if (std.mem.startsWith(u8, entry.name, "nix-hook-")) return false;
    }
    return true;
}

fn hookTargetEmpty(c: *Ctx, target: []const u8) !bool {
    var dir = try Io.Dir.cwd().openDir(c.io, target, .{ .iterate = true });
    defer dir.close(c.io);
    var it = dir.iterate();
    return (try it.next(c.io)) == null;
}

fn hookAborted(c: *Ctx, r: RunResult, target: []const u8, clip: []const u8, input: []const u8, marker: []const u8, temp: []const u8) !bool {
    return r.code == 1 and trim(r.out).len == 0 and
        std.mem.startsWith(u8, r.err, "nix: paste hook \"namer\" failed: ") and
        std.mem.endsWith(u8, trim(r.err), " - nothing saved (on_failure = abort)") and
        std.mem.count(u8, r.err, "\n") == 1 and
        std.mem.eql(u8, readFileOr(c, clip, ""), input) and
        !proc.pathExists(c.io, marker) and try hookTargetEmpty(c, target) and
        try hookStageEmpty(c, temp);
}

fn writeFile(c: *Ctx, path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(path)) |d| try util.mkdirAll(c.io, d);
    // A POSIX script fixture, or a copy of the exe under a wrapper name, needs
    // its execute bit: without it every run of the file fails with AccessDenied
    // and the check reads as a refusal.
    const runnable = std.mem.endsWith(u8, path, ".sh") or std.mem.endsWith(u8, path, ".exe");
    const perms: Io.File.Permissions = if (runnable) .executable_file else .default_file;
    try Io.Dir.cwd().writeFile(c.io, .{ .sub_path = path, .data = data, .flags = .{ .permissions = perms } });
}

/// Large script bodies would fill the harness's stderr pipe before it reads
/// stdout, so those fixtures start with the same approval a console records.
fn approveJob(c: *Ctx, home: []const u8, scope: []const u8, file: []const u8, body: []const u8) !void {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(body, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    const line = try std.fmt.allocPrint(c.arena, "100 {s}/{s} approve {s}\n", .{ scope, file, &hex });
    const path = join(c, &.{ home, "jobs", "runs.log" });
    const updated = try std.mem.concat(c.arena, u8, &.{ readFileOr(c, path, ""), line });
    try writeFile(c, path, updated);
}

extern "kernel32" fn CreateFileW(
    path: [*:0]const u16,
    access: u32,
    share: u32,
    security: ?*const anyopaque,
    disposition: u32,
    flags: u32,
    template: ?std.os.windows.HANDLE,
) callconv(.winapi) std.os.windows.HANDLE;
extern "kernel32" fn OpenProcess(u32, i32, u32) callconv(.winapi) ?std.os.windows.HANDLE;
extern "kernel32" fn WaitForSingleObject(std.os.windows.HANDLE, u32) callconv(.winapi) u32;

fn exitsWithin(child: *std.process.Child, ms: u32) bool {
    if (comptime !proc.is_windows) return false;
    return WaitForSingleObject(child.id.?, ms) == 0;
}

fn processAlive(pid_text: []const u8) bool {
    if (comptime !proc.is_windows) return false;
    const pid = std.fmt.parseInt(u32, trim(pid_text), 10) catch return false;
    const handle = OpenProcess(0x100000, 0, pid) orelse return false;
    defer std.os.windows.CloseHandle(handle);
    return WaitForSingleObject(handle, 0) == 258;
}

/// A zero share mode makes a sibling unreadable to the child process while
/// the harness keeps this handle open.
fn openExclusive(c: *Ctx, path: []const u8) !std.os.windows.HANDLE {
    if (comptime proc.is_windows) {
        const wide = try std.unicode.utf8ToUtf16LeAllocZ(c.arena, path);
        const handle = CreateFileW(wide.ptr, 0x80000000, 0, null, 3, 0x80, null);
        if (handle == std.os.windows.INVALID_HANDLE_VALUE) return error.ExclusiveOpenFailed;
        return handle;
    } else unreachable;
}

/// A subsystem check that cannot run must fail the report, not read as a
/// section with nothing to say.
fn doctorFailedCheckRegressions(c: *Ctx, root: []const u8) !void {
    const old_home = try c.arena.dupe(u8, c.env.get("NIX_HOME").?);
    defer c.env.put("NIX_HOME", old_home) catch {};
    const home = join(c, &.{ root, "doctor-failed-check-home" });
    try c.env.put("NIX_HOME", home);
    try util.mkdirAll(c.io, join(c, &.{ home, "exports.toml" }));
    // Under its own name: any other argv0 is looked up as a [bin] export,
    // which reads the manifest before --doctor is reached.
    const nix_exe = join(c, &.{ root, "doctor-failed-check-bin", if (proc.is_windows) "nix.exe" else "nix" });
    try util.mkdirAll(c.io, std.fs.path.dirname(nix_exe).?);
    try Io.Dir.cwd().copyFile(c.exe, Io.Dir.cwd(), nix_exe, c.io, .{});
    const r = try c.runCommand(&.{ nix_exe, "--doctor" }, null);
    c.check(r.code == 1 and std.mem.indexOf(u8, r.out, "[fail] exports") != null and
        std.mem.indexOf(u8, r.out, "check could not run") != null, "--doctor fails when the export manifest cannot be read", r);
}

/// Each walk over aliases, actions, env layers and script headers turns an
/// unreadable input into a fail row; the rest of the report still renders.
fn doctorUnreadableInputRegressions(c: *Ctx, root: []const u8) !void {
    const old_home = try c.arena.dupe(u8, c.env.get("NIX_HOME").?);
    defer c.env.put("NIX_HOME", old_home) catch {};

    // aliases.toml that cannot be read: every section that walks the aliases
    // fails, and the JSON form is still one parseable document.
    {
        const home = join(c, &.{ root, "doctor-unreadable-aliases" });
        try c.env.put("NIX_HOME", home);
        try util.mkdirAll(c.io, join(c, &.{ home, "aliases.toml" }));
        const r = try c.run(&.{"--doctor"});
        c.check(r.code == 1 and std.mem.indexOf(u8, r.out, "[fail] aliases") != null and
            std.mem.indexOf(u8, r.out, "[fail] env") != null and std.mem.indexOf(u8, r.out, "[fail] actions") != null and
            std.mem.indexOf(u8, r.out, "[ ok ] actions") == null and std.mem.indexOf(u8, r.out, "no script action problems") == null and
            std.mem.indexOf(u8, r.out, "Paste hooks") != null, "--doctor reports an unreadable aliases.toml as fail rows and finishes", r);
        const j = try c.run(&.{ "--doctor", "--json" });
        const Report = struct { failures: usize };
        const report = std.json.parseFromSliceLeaky(Report, c.arena, j.out, .{ .ignore_unknown_fields = true }) catch null;
        c.check(j.code == 1 and report != null and report.?.failures >= 4, "--doctor --json reports an unreadable aliases.toml as failures", j);
    }

    // An alias whose private env and actions files cannot be read.
    {
        const home = join(c, &.{ root, "doctor-unreadable-layers" });
        try c.env.put("NIX_HOME", home);
        const project = join(c, &.{ root, "doctor-unreadable-project" });
        try util.mkdirAll(c.io, project);
        _ = try c.run(&.{ "unreadable", project });
        try util.mkdirAll(c.io, join(c, &.{ home, "env", "unreadable.toml" }));
        try util.mkdirAll(c.io, join(c, &.{ home, "actions", "unreadable.toml" }));
        const r = try c.run(&.{"--doctor"});
        c.check(r.code == 1 and failRowNaming(r.out, "unreadable", join(c, &.{ "env", "unreadable.toml" })), "--doctor reports an unreadable env layer as a fail row", r);
        c.check(r.code == 1 and failRowNaming(r.out, "unreadable", join(c, &.{ "actions", "unreadable.toml" })) and
            std.mem.indexOf(u8, r.out, "[ ok ] actions") == null, "--doctor reports an unreadable actions layer as a fail row", r);
    }

    // config.toml that cannot be read: a fail row, and the report renders.
    {
        const home = join(c, &.{ root, "doctor-unreadable-config" });
        try c.env.put("NIX_HOME", home);
        try util.mkdirAll(c.io, join(c, &.{ home, "config.toml" }));
        const r = try c.run(&.{"--doctor"});
        c.check(r.code == 1 and failRowNaming(r.out, "config.toml", "config.toml") and
            std.mem.indexOf(u8, r.out, "Paste hooks") != null, "--doctor reports an unreadable config.toml as a fail row and finishes", r);
    }

    // A script action whose header cannot be read.
    if (comptime proc.is_windows) {
        const home = join(c, &.{ root, "doctor-unreadable-header" });
        try c.env.put("NIX_HOME", home);
        const script = join(c, &.{ home, "jobs", "_global", "locked.ps1" });
        try writeFile(c, script, "# nix: uses=1\nWrite-Output hi\n");
        const handle = try openExclusive(c, script);
        defer std.os.windows.CloseHandle(handle);
        const r = try c.run(&.{"--doctor"});
        c.check(r.code == 1 and std.mem.indexOf(u8, r.out, "[fail] jobs") != null and
            std.mem.indexOf(u8, r.out, "locked.ps1") != null and std.mem.indexOf(u8, r.out, "no script action problems") == null, "--doctor reports an unreadable script header as a fail row", r);
    } else _ = c.windowsOnly("doctor unreadable script header");
}

fn p1Regressions(c: *Ctx, root: []const u8) !void {
    if (comptime proc.is_windows) {
        const home = try c.arena.dupe(u8, c.env.get("NIX_HOME").?);
        const editor = try c.arena.dupe(u8, c.env.get("EDITOR").?);
        try p1WindowsRegressions(c, root);
        try p1DoctorDefaultRegressions(c, root);
        c.check(std.mem.eql(u8, home, c.env.get("NIX_HOME").?) and
            std.mem.eql(u8, editor, c.env.get("EDITOR").?), "P1 harness restores home and editor environment values", null);
        return;
    }
    _ = c.windowsOnly("P1 file locks, junctions and cmd quoting");
}

fn p1DoctorDefaultRegressions(c: *Ctx, root: []const u8) !void {
    const old_home = try c.arena.dupe(u8, c.env.get("NIX_HOME").?);
    defer c.env.put("NIX_HOME", old_home) catch {};
    const home = join(c, &.{ root, "p1-doctor-home" });
    try c.env.put("NIX_HOME", home);
    const project = join(c, &.{ root, "p1-doctor-project" });
    try writeFile(c, join(c, &.{ project, ".nix", "actions.toml" }), "[bin]\np1missing = 'tool.exe'\n");
    try writeFile(c, join(c, &.{ project, "tool.exe" }), "source fixture");
    _ = try c.run(&.{ "p1doctor", project });
    const defaults = join(c, &.{ home, "actions", "_default.toml" });
    try writeFile(c, defaults, "[actions]\nkeep = 'echo keep'\n");
    const handle = try openExclusive(c, defaults);
    defer std.os.windows.CloseHandle(handle);
    const human = try c.run(&.{"--doctor"});
    const json = try c.run(&.{ "--doctor", "--json" });
    const Report = struct {
        warnings: usize,
        sections: []const struct { name: []const u8, rows: []const struct { status: []const u8, label: []const u8, detail: []const u8 } },
    };
    const report = try std.json.parseFromSliceLeaky(Report, c.arena, json.out, .{ .ignore_unknown_fields = true });
    var total_warns: usize = 0;
    var default_warns: usize = 0;
    var missing_warns: usize = 0;
    for (report.sections) |sec| for (sec.rows) |row| {
        if (!std.mem.eql(u8, row.status, "warn")) continue;
        total_warns += 1;
        if (!std.mem.startsWith(u8, sec.name, "Bin exports")) continue;
        if (std.mem.eql(u8, row.label, defaults)) default_warns += 1;
        if (std.mem.eql(u8, row.label, "p1missing.exe") and std.mem.indexOf(u8, row.detail, "not installed") != null) missing_warns += 1;
    };
    c.check(default_warns == 1 and missing_warns == 1 and report.warnings == total_warns and
        total_warns >= 2 and std.mem.indexOf(u8, json.err, defaults) == null, "P1 doctor retains project export warnings with unreadable defaults (JSON)", json);
    const default_row = try std.fmt.allocPrint(c.arena, "[warn] {s}", .{defaults});
    const summary = try std.fmt.allocPrint(c.arena, "{d} warning(s).", .{report.warnings});
    c.check(std.mem.count(u8, human.out, default_row) == 1 and
        std.mem.indexOf(u8, human.out, "[warn] p1missing.exe") != null and
        std.mem.count(u8, human.out, "[warn]") == report.warnings and
        std.mem.indexOf(u8, human.out, summary) != null and std.mem.indexOf(u8, human.err, defaults) == null, "P1 doctor retains project export warnings with unreadable defaults (human)", human);
}

fn p1WindowsRegressions(c: *Ctx, root: []const u8) !void {
    const home = join(c, &.{ root, "p1-home" });
    // Replacing a map value frees its storage; deferred restores need owned copies.
    const old_home = try c.arena.dupe(u8, c.env.get("NIX_HOME").?);
    defer c.env.put("NIX_HOME", old_home) catch {};
    try c.env.put("NIX_HOME", home);
    const source = join(c, &.{ home, "source" });
    try util.mkdirAll(c.io, source);
    _ = try c.run(&.{ "p1", source });
    _ = try c.run(&.{ "p1parent", home });
    const clip = c.env.get("NIX_CLIPBOARD_FILE").?;
    try writeFile(c, join(c, &.{ source, "keep.txt" }), "keep");
    try writeFile(c, clip, try std.mem.concat(c.arena, u8, &.{ @import("clipboard.zig").sink_files, source }));
    var r = try c.run(&.{ "p1parent", "--paste" });
    c.check(r.code == 1 and std.mem.indexOf(u8, r.err, "destination is inside source") != null and
        !proc.pathExists(c.io, join(c, &.{ home, "source-1" })), "P1 paste refuses an equal canonical destination before uniquifying", r);
    r = try c.run(&.{ "p1", "--paste" });
    c.check(r.code == 1 and std.mem.indexOf(u8, r.err, "destination is inside source") != null and
        !proc.pathExists(c.io, join(c, &.{ source, "source" })), "P1 paste refuses a descendant before copying", r);
    r = try c.run(&.{ "p1", "--paste", "new/nested" });
    c.check(r.code == 1 and std.mem.indexOf(u8, r.err, "destination is inside source") != null and
        !proc.pathExists(c.io, join(c, &.{ source, "new" })), "P1 paste refuses a missing descendant before creating parents", r);

    const via = join(c, &.{ home, "via" });
    const mk_via = try c.runCommand(&.{ "cmd", "/c", "mklink", "/J", via, source }, null);
    c.check(mk_via.code == 0, "P1 destination junction fixture is created", mk_via);
    defer Io.Dir.cwd().deleteDir(c.io, via) catch {};
    _ = try c.run(&.{ "p1via", via });
    r = try c.run(&.{ "p1via", "--paste", "copy" });
    c.check(r.code == 1 and std.mem.indexOf(u8, r.err, "destination is inside source") != null and
        !proc.pathExists(c.io, join(c, &.{ source, "copy" })), "P1 paste canonicalizes a junction destination", r);

    // A locked existing segment must not be replaced with only the new context.
    const segment_path = join(c, &.{ home, "segments", "p1.toml" });
    const segment_body = "[[contexts]]\nsegment = 'keep'\nsource-template = '/keep/'\n";
    try writeFile(c, segment_path, segment_body);
    {
        const wide = try std.unicode.utf8ToUtf16LeAllocZ(c.arena, segment_path);
        const handle = CreateFileW(wide.ptr, 0x40000000, 6, null, 3, 0x80, null);
        if (handle == std.os.windows.INVALID_HANDLE_VALUE) return error.LockFixtureFailed;
        defer std.os.windows.CloseHandle(handle);
        r = try c.run(&.{ "unknown@p1", "--resolve" });
    }
    c.check(r.code == 1 and std.mem.eql(u8, readFileOr(c, segment_path, ""), segment_body) and
        std.mem.count(u8, r.err, segment_path) == 1 and std.mem.count(u8, r.err, "\n") == 1, "P1 read-locked segments report the filename once and stay intact", r);

    const outside = join(c, &.{ home, "outside" });
    try writeFile(c, join(c, &.{ outside, "outside.txt" }), "outside");
    {
        const collision_source = join(c, &.{ home, "collision-source" });
        const guard = join(c, &.{ collision_source, "000-stop.txt" });
        try writeFile(c, guard, "unchanged");
        _ = try c.run(&.{ "p1collision", collision_source });
        const escape = join(c, &.{ collision_source, "escape" });
        const made = try c.runCommand(&.{ "cmd", "/c", "mklink", "/J", escape, outside }, null);
        c.check(made.code == 0, "P1 collision escape junction fixture is created", made);
        defer Io.Dir.cwd().deleteDir(c.io, escape) catch {};
        try writeFile(c, clip, try std.mem.concat(c.arena, u8, &.{ @import("clipboard.zig").sink_files, collision_source }));
        {
            // A locked first entry bounds copying if the containment check regresses.
            const handle = try openExclusive(c, guard);
            defer std.os.windows.CloseHandle(handle);
            r = try c.run(&.{ "p1collision", "--paste", "escape" });
        }
        c.check(r.code == 1 and std.mem.indexOf(u8, r.err, "destination is inside source") != null and
            !proc.pathExists(c.io, join(c, &.{ collision_source, "escape-1" })) and
            !proc.pathExists(c.io, join(c, &.{ outside, "000-stop.txt" })) and
            std.mem.eql(u8, readFileOr(c, guard, ""), "unchanged"), "P1 collision-renamed paste refuses a destination inside source before copying", r);
    }
    const link = join(c, &.{ source, "junction" });
    const mk = try c.runCommand(&.{ "cmd", "/c", "mklink", "/J", link, outside }, null);
    c.check(mk.code == 0, "P1 junction fixture is created", mk);
    defer Io.Dir.cwd().deleteDir(c.io, link) catch {};
    const target = join(c, &.{ home, "target" });
    try util.mkdirAll(c.io, target);
    _ = try c.run(&.{ "p1target", target });
    try writeFile(c, clip, try std.mem.concat(c.arena, u8, &.{ @import("clipboard.zig").sink_files, source }));
    r = try c.run(&.{ "p1target", "--paste" });
    c.check(r.code == 0 and std.mem.eql(u8, readFileOr(c, join(c, &.{ target, "source", "keep.txt" }), ""), "keep") and
        !proc.pathExists(c.io, join(c, &.{ target, "source", "junction" })) and
        std.mem.count(u8, r.err, "skipped link") == 1, "P1 paste skips junctions and copies ordinary files", r);

    const actions_path = join(c, &.{ home, "actions", "_default.toml" });
    const action_body = "[actions]\nkeep = 'echo keep'\n";
    try writeFile(c, actions_path, action_body);
    const noop = join(c, &.{ home, "noop.cmd" });
    try writeFile(c, noop, "@exit /b 0\r\n");
    const old_editor = try c.arena.dupe(u8, c.env.get("EDITOR").?);
    defer c.env.put("EDITOR", old_editor) catch {};
    try c.env.put("EDITOR", noop);
    {
        const wide = try std.unicode.utf8ToUtf16LeAllocZ(c.arena, actions_path);
        // Deny reads while allowing replacement, so a swallowed read error can destroy the file.
        const handle = CreateFileW(wide.ptr, 0x40000000, 6, null, 3, 0x80, null);
        if (handle == std.os.windows.INVALID_HANDLE_VALUE) return error.LockFixtureFailed;
        defer std.os.windows.CloseHandle(handle);
        const editor_exe = join(c, &.{ home, "e.exe" });
        try Io.Dir.cwd().copyFile(c.exe, Io.Dir.cwd(), editor_exe, c.io, .{});
        r = try c.runCommand(&.{ editor_exe, ":new" }, null);
    }
    c.check(r.code == 1 and std.mem.indexOf(u8, r.err, actions_path) != null and
        std.mem.eql(u8, readFileOr(c, actions_path, ""), action_body), "P1 read-locked actions survive stub write-back", r);

    {
        // sync-bin only touches this scratch home's bin and manifest; it never edits PATH.
        const installed = join(c, &.{ home, "bin", "p1saved.exe" });
        const canonical = join(c, &.{ home, "bin", "nix.exe" });
        try util.mkdirAll(c.io, std.fs.path.dirname(canonical).?);
        try Io.Dir.cwd().copyFile(c.exe, Io.Dir.cwd(), canonical, c.io, .{});
        const exported = "[actions]\nkeep = 'echo keep'\n[bin]\np1saved = ':keep'\n";
        try writeFile(c, actions_path, exported);
        r = try c.run(&.{"--sync-bin"});
        c.check(r.code == 0 and proc.pathExists(c.io, installed), "P1 locked-default sync fixture installs an export", r);
        const manifest = join(c, &.{ home, "exports.toml" });
        const before_manifest = try Io.Dir.cwd().readFileAlloc(c.io, manifest, c.arena, .unlimited);
        const before_export = try Io.Dir.cwd().readFileAlloc(c.io, installed, c.arena, .unlimited);
        {
            const handle = try openExclusive(c, actions_path);
            defer std.os.windows.CloseHandle(handle);
            r = try c.run(&.{"--sync-bin"});
        }
        c.check(r.code == 1 and std.mem.count(u8, r.err, actions_path) == 1 and std.mem.count(u8, r.err, "\n") == 1 and
            std.mem.eql(u8, before_export, readFileOr(c, installed, "")) and
            std.mem.eql(u8, before_manifest, readFileOr(c, manifest, "")), "P1 locked default actions abort sync-bin without changing exports or manifest", r);
        try writeFile(c, actions_path, action_body);
    }

    const trusted = join(c, &.{ home, "trusted.toml" });
    const trusted_body = "[trusted]\nkeep = 'p1|:keep'\n";
    try writeFile(c, trusted, trusted_body);
    const project = join(c, &.{ root, "p1-project" });
    try writeFile(c, join(c, &.{ project, ".nix", "actions.toml" }), "[actions]\nnew = 'echo approved'\n");
    _ = try c.run(&.{ "p1trust", project });
    {
        const wide = try std.unicode.utf8ToUtf16LeAllocZ(c.arena, trusted);
        const handle = CreateFileW(wide.ptr, 0x40000000, 6, null, 3, 0x80, null);
        if (handle == std.os.windows.INVALID_HANDLE_VALUE) return error.LockFixtureFailed;
        defer std.os.windows.CloseHandle(handle);
        r = try c.trust(&.{"p1trust"});
    }
    c.check(r.code == 1 and std.mem.indexOf(u8, r.err, trusted) != null and
        std.mem.eql(u8, readFileOr(c, trusted, ""), trusted_body), "P1 read-locked trusted ledger survives approval write-back", r);

    const script = join(c, &.{ home, "tool space.cmd" });
    try writeFile(c, script, "@echo off\r\necho first=[%~1]\r\necho second=[%~2]\r\n");
    try writeFile(c, actions_path, try std.fmt.allocPrint(c.arena, "[actions]\nquoted = '\"{s}\" \"two words\" \"last arg\"'\nplain = 'echo plain'\ninner = 'echo \"inner quotes\"'\n", .{script}));
    r = try c.run(&.{ "p1", "--run", ":quoted" });
    c.check(r.code == 0 and hasLine(r.out, "first=[two words]") and hasLine(r.out, "second=[last arg]"), "P1 quoted executable action preserves both arguments", r);
    r = try c.run(&.{ "p1", "--run", ":plain" });
    c.check(r.code == 0 and hasLine(r.out, "plain"), "P1 unquoted action stays unchanged", r);
    r = try c.run(&.{ "p1", "--run", ":inner" });
    c.check(r.code == 0 and hasLine(r.out, "\"inner quotes\""), "P1 action with inner quotes stays unchanged", r);
    try writeFile(c, join(c, &.{ home, "jobs", "p1", "fix.cmd" }), "@echo off\r\necho first=[%~1]\r\necho second=[%~2]\r\n");
    r = try c.runAnswering(&.{ "p1", "--run", ":fix", "two words", "last arg" }, "y\n");
    c.check(r.code == 0 and hasLine(r.out, "first=[two words]") and hasLine(r.out, "second=[last arg]"), "P1 cmd job preserves quoted arguments", r);
    r = try c.run(&.{ "p1", "--run", ":fix" });
    c.check(r.code == 0 and hasLine(r.out, "first=[]") and hasLine(r.out, "second=[]"), "P1 cmd job without args stays unchanged", r);
}

fn join(c: *Ctx, parts: []const []const u8) []const u8 {
    return std.fs.path.join(c.arena, parts) catch @panic("oom");
}

const RegistryPath = struct {
    exists: bool = false,
    kind: []const u8 = "",
    raw: []const u8 = "",
};

fn sameRegistryPath(a: RegistryPath, b: RegistryPath) bool {
    return a.exists == b.exists and std.mem.eql(u8, a.kind, b.kind) and std.mem.eql(u8, a.raw, b.raw);
}

fn registryPath(c: *Ctx) !RegistryPath {
    const r = try c.runCommand(&.{ "reg", "query", "HKCU\\Environment", "/v", "Path" }, null);
    if (r.code != 0) {
        if (std.ascii.findIgnoreCase(r.err, "unable to find") != null or
            std.ascii.findIgnoreCase(r.out, "unable to find") != null) return .{};
        return error.RegistryPathQueryFailed;
    }
    var lines = std.mem.splitScalar(u8, r.out, '\n');
    while (lines.next()) |line| {
        var tokens = std.mem.tokenizeAny(u8, line, " \t\r");
        const name = tokens.next() orelse continue;
        if (!std.ascii.eqlIgnoreCase(name, "Path")) continue;
        const kind = tokens.next() orelse return error.RegistryPathQueryMalformed;
        if (!std.mem.startsWith(u8, kind, "REG_")) return error.RegistryPathQueryMalformed;
        const pos = std.mem.indexOf(u8, line, kind) orelse return error.RegistryPathQueryMalformed;
        return .{ .exists = true, .kind = kind, .raw = trim(line[pos + kind.len ..]) };
    }
    return error.RegistryPathQueryMalformed;
}

const ProfileState = struct {
    exists: bool = false,
    hash: [std.crypto.hash.sha2.Sha256.digest_length]u8 = @splat(0),
    mtime: i128 = 0,
};

fn profileState(c: *Ctx, path: []const u8) !ProfileState {
    if (!proc.pathExists(c.io, path)) return .{};
    const stat = try Io.Dir.cwd().statFile(c.io, path, .{});
    const bytes = try Io.Dir.cwd().readFileAlloc(c.io, path, c.arena, .unlimited);
    var state = ProfileState{ .exists = true, .mtime = stat.mtime.nanoseconds };
    std.crypto.hash.sha2.Sha256.hash(bytes, &state.hash, .{});
    return state;
}

/// writeActions writes a project actions.toml and approves it, which is what a
/// person does after reading a fresh clone. The provenance gate refuses
/// unapproved project code whenever it cannot ask (every run here: the harness
/// gives its children no console), so a test that is not ABOUT the gate has to
/// consent first - once per edit, since each edit re-arms it.
fn writeActions(c: *Ctx, alias: []const u8, dir: []const u8, body: []const u8) !void {
    try writeFile(c, join(c, &.{ dir, ".nix", "actions.toml" }), body);
    _ = try c.trust(&.{alias});
}

fn sw3Wait(io: Io, path: []const u8) !void {
    for (0..1000) |_| {
        if (proc.fileExists(io, path)) return;
        try Io.sleep(io, .{ .nanoseconds = 10 * std.time.ns_per_ms }, .awake);
    }
    return error.SW3BarrierTimedOut;
}

fn sw3Fixture(init: std.process.Init, args: []const []const u8) !bool {
    if (args.len == 0) return false;
    const name = std.fs.path.basename(args[0]);
    const io = init.io;
    const arena = init.arena.allocator();
    if (util.eqlFoldAscii(name, "sw3-editor.exe")) {
        const json = try std.json.Stringify.valueAlloc(arena, args[1..], .{});
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = "sw3-editor-args.json", .data = json });
        return true;
    }
    if (util.eqlFoldAscii(name, "sw3-context.exe")) {
        const out = init.environ_map.get("NIX_CONTEXT_OUT") orelse return error.MissingContextOut;
        const role = init.environ_map.get("NIX_SW3_ROLE") orelse return error.MissingRole;
        const record = try std.fmt.allocPrint(arena, "{s}.out-path", .{role});
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = record, .data = out });
        if (std.mem.eql(u8, role, "a")) {
            try Io.Dir.cwd().writeFile(io, .{ .sub_path = out, .data = "who=a\n" });
            try Io.Dir.cwd().writeFile(io, .{ .sub_path = "a-written", .data = "" });
            try sw3Wait(io, "b-started");
        } else {
            try Io.Dir.cwd().writeFile(io, .{ .sub_path = "b-started", .data = "" });
            try sw3Wait(io, "a-read");
            try Io.Dir.cwd().writeFile(io, .{ .sub_path = out, .data = "who=b\n" });
        }
        return true;
    }
    if (util.eqlFoldAscii(name, "sw3-root.exe")) {
        const expected = init.environ_map.get("NIX_SW3_DRIVE_ROOT") orelse return error.MissingRoot;
        const alias_path = init.environ_map.get("NIX_ALIAS_PATH") orelse return error.MissingAliasPath;
        var cwd: [std.fs.max_path_bytes]u8 = undefined;
        const n = try std.process.currentPath(io, &cwd);
        if (!util.eqlPathAscii(expected, cwd[0..n]) or !util.eqlPathAscii(expected, alias_path)) return error.WrongRoot;
        const out = init.environ_map.get("NIX_CONTEXT_OUT") orelse return error.MissingContextOut;
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = out, .data = "who=root\n" });
        return true;
    }
    return false;
}

/// packFixture stands in for kowalski when the harness runs under that name:
/// it prints each argument it received as `[arg]` on its own line, so a check
/// can compare argv exactly, and answers `--agent` with a spec that lists one
/// verb more than the bundled pack allows.
fn packFixture(init: std.process.Init, args: []const []const u8) !bool {
    if (args.len == 0) return false;
    const name = std.fs.path.basename(args[0]);
    if (!util.eqlFoldAscii(name, "kowalski.exe") and !std.mem.eql(u8, name, "kowalski")) return false;
    const io = init.io;
    var buf: [4096]u8 = undefined;
    var w = Io.File.stdout().writer(io, &buf);
    if (args.len > 1 and std.mem.eql(u8, args[1], "--agent")) {
        try w.interface.writeAll("{\"verbs\":[\"status\",\"zap\"]}\n");
    } else for (args[1..]) |a| try w.interface.print("[{s}]\n", .{a});
    try w.interface.flush();
    return true;
}

/// packRegressions drives the bundled kow pack against packFixture: nothing
/// until installed, install only with a console and a yes, `{alias}` filled,
/// argv delivered exactly with no shell, keyless verbs keyless, the installed
/// allowlist holding against a larger live spec, and a pack/action collision
/// refused.
fn packRegressions(c: *Ctx, home: []const u8, harness: []const u8) !void {
    const project = join(c, &.{ c.work, "pk-project" });
    try util.mkdirAll(c.io, project);
    _ = try c.run(&.{ "pk", project });
    const pack_file = join(c, &.{ c.work, "kow.toml" });
    try writeFile(c, pack_file, @embedFile("packs/kow.toml"));
    const installed = join(c, &.{ home, "packs", "kow.toml" });

    var r = try c.run(&.{ "pk", "--run", ":kow", "status" });
    c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "has no action \":kow\"") != null and r.out.len == 0, "an uninstalled pack does nothing", r);

    try c.env.put("NIX_E2E_TTY", "0");
    r = try c.runAnswering(&.{ "--pack", "install", pack_file }, "y\n");
    try c.env.put("NIX_E2E_TTY", "1");
    c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "needs a console") != null and !proc.fileExists(c.io, installed), "--pack install refuses without a console", r);
    r = try c.runAnswering(&.{ "--pack", "install", pack_file }, "n\n");
    c.check(r.code != 0 and !proc.fileExists(c.io, installed), "a no at --pack install installs nothing", r);
    r = try c.runAnswering(&.{ "--pack", "install", pack_file }, "y\n");
    c.check(r.code == 0 and proc.fileExists(c.io, installed) and std.mem.indexOf(u8, r.out, ":kow status  ->  kowalski status --project-key {alias}") != null, "--pack install shows the verbs and installs on a yes", r);
    r = try c.run(&.{ "--pack", "list" });
    c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "kow  kowalski  verbs: status, day") != null, "--pack list names the installed pack", r);

    if (c.windowsOnly("pack argv reaches a fake kowalski")) {
        const tools = join(c, &.{ c.work, "pk-tools" });
        try writeFile(c, join(c, &.{ tools, "kowalski.exe" }), try Io.Dir.cwd().readFileAlloc(c.io, harness, c.arena, .unlimited));
        const saved_path = try c.arena.dupe(u8, c.env.get("PATH") orelse "");
        try c.env.put("PATH", try std.fmt.allocPrint(c.arena, "{s};{s}", .{ tools, saved_path }));
        defer c.env.put("PATH", saved_path) catch {};

        r = try c.run(&.{ "pk", "--run", ":kow", "status" });
        c.check(r.code == 0 and std.mem.eql(u8, r.out, "[status]\n[--project-key]\n[pk]\n"), "a project verb gets {alias} filled from the alias", r);
        r = try c.run(&.{ "pk", "--run", ":kow", "note", "half done", "say \"hi\" & echo x", "%PATH%" });
        c.check(r.code == 0 and std.mem.eql(u8, r.out, "[note]\n[half done]\n[say \"hi\" & echo x]\n[%PATH%]\n"), "argv reaches the tool exactly: no shell, spaces and quotes intact, keyless", r);
        r = try c.run(&.{ "pk", "--run", ":kow", "stop" });
        c.check(r.code == 0 and std.mem.eql(u8, r.out, "[stop]\n"), "a keyless verb gets no key", r);
        r = try c.run(&.{ "--agent", "kow" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "\"zap\"") != null and std.mem.indexOf(u8, r.out, "Allowed verbs: status,") != null, "nix --agent <pack> prints the live spec beside the allowlist", r);
        r = try c.run(&.{ "pk", "--run", ":kow", "zap" });
        c.check(r.code != 0 and r.out.len == 0 and std.mem.indexOf(u8, r.err, "has no verb \"zap\"") != null, "a verb the live spec gained stays off the allowlist", r);

        const central = join(c, &.{ home, "actions", "pk.toml" });
        try writeFile(c, central, "[actions]\nkow = \"echo action-ran\"\n");
        r = try c.run(&.{ "pk", "--run", ":kow", "status" });
        try Io.Dir.cwd().deleteFile(c.io, central);
        c.check(r.code != 0 and r.out.len == 0 and std.mem.indexOf(u8, r.err, "both an installed pack and an action") != null, "a pack/action name collision is an error", r);
    }

    r = try c.run(&.{ "--pack", "remove", "kow" });
    const after = try c.run(&.{ "pk", "--run", ":kow", "status" });
    c.check(r.code == 0 and !proc.fileExists(c.io, installed) and after.code != 0 and after.out.len == 0, "--pack remove uninstalls the pack", after);
    _ = try c.run(&.{ "pk", "--remove" });
}

fn sw3Regressions(c: *Ctx, home: []const u8, harness: []const u8) !void {
    const cfg_path = join(c, &.{ home, "config.toml" });
    const saved_cfg = readFileOr(c, cfg_path, "");
    defer writeFile(c, cfg_path, saved_cfg) catch {};
    const project = join(c, &.{ c.work, "sw3-project" });
    try util.mkdirAll(c.io, project);
    _ = try c.run(&.{ "sw3", project });
    for ([_][]const u8{ "", "[search]\ninclude = ['.nix/shared']\n" }, 0..) |cfg, i| {
        try writeFile(c, cfg_path, cfg);
        try util.mkdirAll(c.io, join(c, &.{ project, ".nix", "shared" }));
        const r = try c.run(&.{ "sw3", "--no-prompt", "--grep" });
        c.check(r.code == 1 and r.out.len == 0 and std.mem.eql(u8, r.err, "nix: g needs a pattern (usage: g <alias> <pat>)\n"), if (i == 0) "g requires a pattern without extra folders" else "g requires a pattern with extra folders", r);
    }
    try writeFile(c, cfg_path, saved_cfg);
    const tool_path = try c.arena.dupe(u8, c.env.get("PATH") orelse "");
    try c.env.put("PATH", project);
    const no_rg = try c.run(&.{ "sw3", "--no-prompt", "--grep", "x" });
    const no_rga = try c.run(&.{ "sw3", "--no-prompt", "--grep", "x", "--all" });
    try c.env.put("PATH", tool_path);
    const how = if (proc.is_windows) " - install it with `scoop install " else "\n";
    c.check(no_rg.code == 1 and std.mem.startsWith(u8, no_rg.err, "nix: ripgrep ('rg') not found on PATH") and std.mem.indexOf(u8, no_rg.err, how) != null, "g without ripgrep says how to install it", no_rg);
    c.check(no_rga.code == 1 and std.mem.startsWith(u8, no_rga.err, "nix: ripgrep-all ('rga') not found on PATH") and std.mem.indexOf(u8, no_rga.err, how) != null, "g --all without ripgrep-all says how to install it", no_rga);
    if (!c.windowsOnly("concurrent contexts, drive roots and CRLF editor selections")) return;
    const bytes = try Io.Dir.cwd().readFileAlloc(c.io, harness, c.arena, .unlimited);
    for ([_][]const u8{ "sw3-context.exe", "sw3-root.exe", "sw3-editor.exe" }) |name| try writeFile(c, join(c, &.{ home, "scripts", name }), bytes);
    const race = join(c, &.{ project, "race" });
    try util.mkdirAll(c.io, race);
    _ = try c.run(&.{ "sw3race", race });
    try writeFile(c, join(c, &.{ home, "segments", "sw3race.toml" }), "[[contexts]]\nsegment='race'\nrun='sw3-context'\nsource-template='/${who}'\ncache='0'\n");
    try c.env.put("NIX_SW3_ROLE", "a");
    defer _ = c.env.orderedRemove("NIX_SW3_ROLE");
    var a = try std.process.spawn(c.io, .{ .argv = &.{ c.exe, "race@sw3race", "--resolve" }, .cwd = .{ .path = c.work }, .stdin = .ignore, .stdout = .pipe, .stderr = .pipe, .environ_map = c.env });
    defer if (a.id != null) a.kill(c.io);
    try sw3Wait(c.io, join(c, &.{ race, "a-written" }));
    try c.env.put("NIX_SW3_ROLE", "b");
    var b = try std.process.spawn(c.io, .{ .argv = &.{ c.exe, "race@sw3race", "--resolve" }, .cwd = .{ .path = c.work }, .stdin = .ignore, .stdout = .pipe, .stderr = .pipe, .environ_map = c.env });
    defer if (b.id != null) b.kill(c.io);
    const ar = try c.collect(&a);
    try writeFile(c, join(c, &.{ race, "a-read" }), "");
    const br = try c.collect(&b);
    const a_path = readFileOr(c, join(c, &.{ race, "a.out-path" }), "");
    const b_path = readFileOr(c, join(c, &.{ race, "b.out-path" }), "");
    c.check(ar.code == 0 and hasLineFold(ar.out, join(c, &.{ race, "a" })), "concurrent uncached context A keeps its variables", ar);
    c.check(br.code == 0 and hasLineFold(br.out, join(c, &.{ race, "b" })), "concurrent uncached context B keeps its variables", br);
    c.check(a_path.len > 0 and b_path.len > 0 and !std.mem.eql(u8, a_path, b_path) and !proc.fileExists(c.io, a_path) and !proc.fileExists(c.io, b_path), "concurrent context output files are distinct and removed", null);

    const slash_work = try std.mem.replaceOwned(u8, c.arena, c.work, "\\", "/");
    const drive_root = c.work[0..3];
    const relative = slash_work[3..];
    const first_end = std.mem.indexOfScalar(u8, relative, '/') orelse return error.MissingDriveSubdirectory;
    const match_dir = join(c, &.{ c.work, "sw3-wild-match" });
    try util.mkdirAll(c.io, match_dir);
    _ = try c.run(&.{ "sw3drive", drive_root });
    const decl = try std.fmt.allocPrint(c.arena, "[[contexts]]\nsegment='wild'\nsource-template='/{s}*{s}/sw3-wild-match'\n[[contexts]]\nsegment='ctx'\nrun='sw3-root'\nsource-template='/${{who}}'\ncache='0'\n[[contexts]]\nsegment='plain'\nsource-template='/leaf'\n", .{ relative[0..first_end], relative[first_end..] });
    try writeFile(c, join(c, &.{ home, "segments", "sw3drive.toml" }), decl);
    var r = try c.run(&.{ "wild@sw3drive", "--no-prompt", "--resolve" });
    c.check(r.code == 0 and hasLineFold(r.out, match_dir), "a drive-root wildcard walks the root below cwd", r);
    try c.env.put("NIX_SW3_DRIVE_ROOT", drive_root);
    defer _ = c.env.orderedRemove("NIX_SW3_DRIVE_ROOT");
    r = try c.run(&.{ "ctx@sw3drive", "--no-prompt", "--resolve" });
    c.check(r.code == 0 and hasLineFold(r.out, join(c, &.{ drive_root, "root" })), "a drive-root context receives the absolute root", r);
    r = try c.run(&.{ "plain@sw3drive", "--resolve" });
    c.check(r.code == 0 and hasLineFold(r.out, join(c, &.{ drive_root, "leaf" })), "drive-root fragments use one separator", r);

    const old_editor = if (c.env.get("EDITOR")) |ed| try c.arena.dupe(u8, ed) else null;
    defer {
        if (old_editor) |ed| c.env.put("EDITOR", ed) catch {} else {
            _ = c.env.orderedRemove("EDITOR");
        }
    }
    try c.env.put("EDITOR", join(c, &.{ home, "scripts", "sw3-editor.exe" }));
    var buffer: [4096]u8 = undefined;
    var writer: Io.Writer = .fixed(&buffer);
    var app: @import("app.zig").App = .{ .arena = c.arena, .io = c.io, .out = &writer, .err = &writer, .environ = .empty, .env_map = c.env, .home = home, .argv0 = c.exe, .json = false, .no_prompt = true };
    const code = try @import("open.zig").openSelectionsInEditor(&app, project, "first.txt\r\nsecond.txt\r\n", false);
    const capture = readFileOr(c, join(c, &.{ project, "sw3-editor-args.json" }), "[]");
    const captured = try std.json.parseFromSlice([][]const u8, c.arena, capture, .{});
    defer captured.deinit();
    c.check(code == 0 and captured.value.len == 2 and pathEql(captured.value[0], join(c, &.{ project, "first.txt" })) and pathEql(captured.value[1], join(c, &.{ project, "second.txt" })), "CRLF selections pass clean editor arguments", .{ .code = code, .out = capture, .err = "" });
    const archive_code = try @import("open.zig").openSelectionsInEditor(&app, project, "archive.tar: inner.txt:5:match", true);
    const archive_capture = readFileOr(c, join(c, &.{ project, "sw3-editor-args.json" }), "[]");
    const archive_args = try std.json.parseFromSlice([]const []const u8, c.arena, archive_capture, .{});
    defer archive_args.deinit();
    c.check(archive_code == 0 and archive_args.value.len == 1 and pathEql(archive_args.value[0], join(c, &.{ project, "archive.tar" })), "grep selection with a nonnumeric locator opens its file", .{ .code = archive_code, .out = archive_capture, .err = "" });
    _ = try c.run(&.{ "sw3", "--remove" });
    _ = try c.run(&.{ "sw3race", "--remove" });
    _ = try c.run(&.{ "sw3drive", "--remove" });
}

/// HEAD, the index and the files of the rev fixture, for the check that the
/// rev commands change none of them.
fn frozenState(c: *Ctx, repo: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const head = try c.runCommand(&.{ "git", "-C", repo, "rev-parse", "HEAD" }, null);
    const index = try c.runCommand(&.{ "git", "-C", repo, "ls-files", "--stage" }, null);
    try out.print(c.arena, "{s}|{s}|{s}", .{ head.out, index.out, readFileOr(c, join(c, &.{ repo, ".git", "index" }), "<no index>") });
    for ([_][]const u8{ "src/a.txt", "src/only-new.txt", "legacy.txt", "tail.txt", "euro.txt", "staged.txt", "untracked.txt", "sub/inner.txt" }) |file| {
        try out.print(c.arena, "|{s}", .{readFileOr(c, join(c, &.{ repo, file }), "<missing>")});
    }
    return out.items;
}

/// `--grep --rev` and `--show --rev` read git revisions of an alias dir. The
/// subject is a repository of two commits with a branch, tags and remote refs,
/// a staged file and an untracked one.
fn revRegressions(c: *Ctx, root: []const u8) !void {
    const io = c.io;
    const arena = c.arena;
    const names = [_][]const u8{
        "the rev fixture is a git repository with two commits, a branch, tags and remote refs",
        "--grep --rev prints a header and path:line:text rows from a revision",
        "--grep --rev finds nothing with exit 1 and a no match header",
        "--grep --rev finds a Windows-1252 file by a pattern typed as UTF-8, whatever the locale",
        "--grep --rev groups revisions with the same matches and lists the rest as no match",
        "--grep --rev globs branch and tag names, and skips a symbolic ref",
        "--grep --rev takes paths after -- in either slash style",
        "--rev commands search and read an alias dir that is a subfolder of the repository",
        "--grep --rev keeps smart case, -i and -F",
        "--rev commands honor --no-prompt for unknown aliases",
        "--show prints a file from each revision, one header per distinct copy",
        "--show collapses revisions holding the same file into one header",
        "--show lists a revision without the path last, as missing",
        "--show exits 1 when no revision has the path",
        "--show reads a path with spaces and accents",
        "--show decodes a Windows-1252 file, a UTF-16 file with a BOM, and ends a file without a final newline",
        "--show --lines prints the 1-based inclusive range, with either end open",
        "--show --lines past the end prints what exists and says so",
        "--show refuses a binary file",
        "--rev usage errors exit 2 with the usage on stderr",
        "--rev names a revision git cannot resolve, and a directory that is not a repository",
        "[git] legacy_codepage is checked before anything is read",
        "--rev commands leave HEAD, the index and the working tree unchanged",
        "--help and --agent describe --grep --rev and --show",
        "plain --grep without --rev still prints ripgrep rows",
    };
    const case_test = "--rev folds accented case in UTF-8 and Windows-1252";
    const class_test = "--rev refuses a non-ASCII character class";
    const word_test = "--rev rejects -w and points to a regex word boundary";
    const encoding_test = "--rev keeps matches only from the encoding that matched";
    const syntax_test = "--rev refuses unsupported PCRE syntax in non-ASCII patterns";
    const literal_test = "--rev preserves short-flag spellings as literal paths";
    const revision_test = "--rev resolves commit-message searches";
    const bulk_test = "--show reads one blob across 150 revisions with Git transport disabled";
    if (!c.has("git")) {
        for (names ++ .{ case_test, class_test, word_test, encoding_test, syntax_test, literal_test, revision_test, bulk_test }) |name| c.skip(name, "git");
        return;
    }
    const git = struct {
        fn run(ctx: *Ctx, dir: []const u8, args: []const []const u8) !RunResult {
            var argv: std.ArrayList([]const u8) = .empty;
            try argv.appendSlice(ctx.arena, &.{ "git", "-C", dir });
            try argv.appendSlice(ctx.arena, args);
            return ctx.runCommand(argv.items, null);
        }
    };
    const Revision = struct {
        fn line(ctx: *Ctx, dir: []const u8, rev: []const u8) ![]const u8 {
            const r = try git.run(ctx, dir, &.{ "log", "-1", "--format=%h %cs", rev });
            return std.fmt.allocPrint(ctx.arena, "{s} {s}", .{ rev, trim(r.out) });
        }
    };
    const rev = Revision.line;

    const repo = join(c, &.{ root, "proj", "rev" });
    try writeFile(c, join(c, &.{ repo, "src", "a.txt" }), "one\ntwo\nthree\n");
    try writeFile(c, join(c, &.{ repo, "legacy.txt" }), "caf\xe9 au lait\n");
    try writeFile(c, join(c, &.{ repo, "euro.txt" }), "cost \x80\n");
    try writeFile(c, join(c, &.{ repo, "utf8.txt" }), "caf\xc3\xa9 noir\n");
    try writeFile(c, join(c, &.{ repo, "notes r\xc3\xa9sum\xc3\xa9.txt" }), "needle in a spaced name\n");
    try writeFile(c, join(c, &.{ repo, "sub", "inner.txt" }), "needle inside sub\na.c\nabc\n");
    try writeFile(c, join(c, &.{ repo, "sub", "deep", "d.txt" }), "needle deep\n");
    try writeFile(c, join(c, &.{ repo, "bin.dat" }), "needle\x00binary\n");
    const binary_padding: [8192]u8 = @splat('x');
    try writeFile(c, join(c, &.{ repo, "late-binary.dat" }), "needle\n" ++ binary_padding ++ "\x00\n");
    try writeFile(c, join(c, &.{ repo, "utf16.txt" }), "\xFF\xFE" ++ "n\x00e\x00e\x00d\x00l\x00e\x00 \x00u\x001\x006\x00\n\x00");
    try writeFile(c, join(c, &.{ repo, "tail.txt" }), "no final newline");
    try writeFile(c, join(c, &.{ repo, "case-utf8.txt" }), "\xc3\x93rg\xc3\xa3o.\n\xc3\x93RG\xc3\x83O.\n\xc3\x93rg\xc3\xa3ox\n\xc3\x93rg\xc3\xa3\xc3\xa3o\n");
    try writeFile(c, join(c, &.{ repo, "case-legacy.txt" }), "\xd3rg\xe3o.\n\xd3RG\xc3O.\n\xd3rg\xe3ox\n\xd3rg\xe3\xe3o\n");
    try writeFile(c, join(c, &.{ repo, "-rm" }), "literal target\n");
    try writeFile(c, join(c, &.{ repo, "-ls" }), "literal target\n");
    const inited = try git.run(c, repo, &.{"init"});
    _ = try git.run(c, repo, &.{ "config", "user.name", "Nix Test" });
    _ = try git.run(c, repo, &.{ "config", "user.email", "nix@example.invalid" });
    _ = try git.run(c, repo, &.{ "config", "core.autocrlf", "false" });
    _ = try git.run(c, repo, &.{ "symbolic-ref", "HEAD", "refs/heads/work" });
    _ = try git.run(c, repo, &.{ "add", "." });
    const committed = try git.run(c, repo, &.{ "commit", "--quiet", "-m", "first" });
    _ = try git.run(c, repo, &.{ "branch", "release/1" });
    _ = try git.run(c, repo, &.{ "tag", "-a", "v1", "-m", "release" });
    try writeFile(c, join(c, &.{ repo, "src", "a.txt" }), "one\nTWO\nthree\nfour\n");
    try writeFile(c, join(c, &.{ repo, "src", "only-new.txt" }), "needle only after the split\n");
    _ = try git.run(c, repo, &.{ "rm", "--quiet", "legacy.txt" });
    _ = try git.run(c, repo, &.{ "add", "." });
    const second = try git.run(c, repo, &.{ "commit", "--quiet", "-m", "second" });
    _ = try git.run(c, repo, &.{ "tag", "release/2" });
    _ = try git.run(c, repo, &.{ "update-ref", "refs/remotes/origin/release/1", "release/1" });
    _ = try git.run(c, repo, &.{ "update-ref", "refs/remotes/origin/work", "work" });
    _ = try git.run(c, repo, &.{ "symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/work" });
    try writeFile(c, join(c, &.{ repo, "staged.txt" }), "staged\n");
    _ = try git.run(c, repo, &.{ "add", "staged.txt" });
    try writeFile(c, join(c, &.{ repo, "untracked.txt" }), "untracked\n");
    const registered = try c.run(&.{ "rva", repo });
    const sub_registered = try c.run(&.{ "rvs", join(c, &.{ repo, "sub" }) });
    c.check(inited.code == 0 and committed.code == 0 and second.code == 0 and registered.code == 0 and sub_registered.code == 0, names[0], second);

    // A UTF-8 locale makes git read patterns as UTF-8: the commands must pin their own.
    const old_locale: ?[]const u8 = if (c.env.get("LC_ALL")) |value| try arena.dupe(u8, value) else null;
    try c.env.put("LC_ALL", "C.UTF-8");
    defer {
        if (old_locale) |value| c.env.put("LC_ALL", value) catch unreachable else _ = c.env.orderedRemove("LC_ALL");
    }
    const before = try frozenState(c, repo);
    const first = "release/1";
    const work = "work";

    var r = try c.run(&.{ "rva", "--no-prompt", "--grep", "needle", "--rev", first });
    const first_rows = "notes r\xc3\xa9sum\xc3\xa9.txt:1:needle in a spaced name\nsub/deep/d.txt:1:needle deep\nsub/inner.txt:1:needle inside sub\n";
    c.check(r.code == 0 and std.mem.eql(u8, r.out, try std.fmt.allocPrint(arena, "== {s}\n{s}", .{ try rev(c, repo, first), first_rows })), names[1], r);

    r = try c.run(&.{ "rva", "--no-prompt", "--grep", "zzznomatchzzz", "--rev", first });
    c.check(r.code == 1 and std.mem.eql(u8, r.out, try std.fmt.allocPrint(arena, "== no match: {s}\n", .{try rev(c, repo, first)})), names[2], r);

    r = try c.run(&.{ "rva", "--no-prompt", "--grep", "caf\xc3\xa9", "--rev", first });
    const both = "legacy.txt:1:café au lait\nutf8.txt:1:café noir\n";
    c.check(r.code == 0 and std.mem.eql(u8, r.out, try std.fmt.allocPrint(arena, "== {s}\n{s}", .{ try rev(c, repo, first), both })), names[3], r);

    r = try c.run(&.{ "rva", "--no-prompt", "--grep", "au lait", "--rev", first });
    c.check(r.code == 0 and std.mem.eql(u8, r.out, try std.fmt.allocPrint(arena, "== {s}\nlegacy.txt:1:café au lait\n", .{try rev(c, repo, first)})), "--grep --rev finds a Windows-1252 line by a plain ASCII pattern", r);

    const case_header = try rev(c, repo, first);
    const upper_rows = "case-legacy.txt:1:\xc3\x93rg\xc3\xa3o.\ncase-legacy.txt:2:\xc3\x93RG\xc3\x83O.\n" ++
        "case-utf8.txt:1:\xc3\x93rg\xc3\xa3o.\ncase-utf8.txt:2:\xc3\x93RG\xc3\x83O.\n";
    var folded = true;
    for ([_][]const []const u8{
        &.{ "rva", "--grep", "^\xc3\xb3rg\xc3\xa3o\\.$", "--rev", first },
        &.{ "rva", "--grep", "\xc3\xb3rg\xc3\xa3o.", "-F", "--rev", first },
    }) |args| {
        r = try c.run(args);
        folded = folded and r.code == 0 and std.mem.eql(u8, r.out, try std.fmt.allocPrint(arena, "== {s}\n{s}", .{ case_header, upper_rows }));
    }
    r = try c.run(&.{ "rva", "--grep", "^\xc3\xb3rg\xc3\xa3{2}o$", "--rev", first });
    const repeated_rows = "case-legacy.txt:4:\xc3\x93rg\xc3\xa3\xc3\xa3o\ncase-utf8.txt:4:\xc3\x93rg\xc3\xa3\xc3\xa3o\n";
    folded = folded and r.code == 0 and std.mem.eql(u8, r.out, try std.fmt.allocPrint(arena, "== {s}\n{s}", .{ case_header, repeated_rows }));
    c.check(folded, case_test, r);

    r = try c.run(&.{ "rva", "--grep", "[a\xc3\xa3]", "--rev", first });
    c.check(r.code == 2 and r.out.len == 0 and std.mem.indexOf(u8, r.err, "use (a|b) instead") != null, class_test, r);

    var refusals = true;
    for ([_][]const u8{ "[[:](?i)a:]]caf\xc3\x89", "\\c\\[\xc3\xa9]", "needle\r" }) |pattern| {
        r = try c.run(&.{ "rva", "--grep", pattern, "--rev", first });
        refusals = refusals and r.code == 2 and r.out.len == 0;
    }
    c.check(refusals, "--grep --rev refuses syntax it cannot search faithfully", r);

    _ = try git.run(c, repo, &.{ "config", "submodule.recurse", "true" });
    _ = try git.run(c, repo, &.{ "config", "log.showSignature", "true" });
    r = try c.run(&.{ "rva", "--grep", "[[:]:]\xc3\xa9|au lait", "--rev", first });
    _ = try git.run(c, repo, &.{ "config", "--unset", "submodule.recurse" });
    _ = try git.run(c, repo, &.{ "config", "--unset", "log.showSignature" });
    c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "legacy.txt:1:") != null, "--grep --rev reads a class holding [: and ignores git's signature and submodule settings", r);
    r = try c.run(&.{ "rva", "--grep", "word", "-w", "--rev", first });
    c.check(r.code == 2 and r.out.len == 0 and std.mem.indexOf(u8, r.err, "use \\b") != null, word_test, r);

    r = try c.run(&.{ "rva", "--grep", "\xc2\xa9", "-F", "--rev", first });
    const valid_utf8 = r.code == 1 and std.mem.startsWith(u8, r.out, "== no match:");
    r = try c.run(&.{ "rva", "--grep", "caf\xc3\xa9|\xe2\x9c\x93", "--rev", first });
    const both_encodings = r.code == 0 and std.mem.endsWith(u8, r.out, both) and r.err.len == 0;
    r = try c.run(&.{ "rva", "--grep", "caf\xc3\xa9|\xe2\x9c\x93", "-F", "--rev", first });
    const literal = r.code == 1 and std.mem.startsWith(u8, r.out, "== no match:") and r.err.len == 0;
    r = try c.run(&.{ "rva", "--grep", "caf\xc3\xa9\xe2\x9c\x93?", "--rev", first });
    c.check(valid_utf8 and both_encodings and literal and r.code == 0 and std.mem.endsWith(u8, r.out, both), encoding_test, r);

    var rejected = true;
    for ([_][2][]const u8{
        .{ "(?i:CAF\xc3\x89)", "(?" },
        .{ "caf(?#\xc3\xa9)\xc3\xa9", "(?" },
        .{ "(*UTF)caf\xc3\xa9", "(*" },
        .{ "\\Qcaf\xc3\xa9\\E", "\\Q" },
    }) |case| {
        r = try c.run(&.{ "rva", "--grep", case[0], "--rev", first });
        rejected = rejected and r.code == 2 and r.out.len == 0 and std.mem.indexOf(u8, r.err, case[1]) != null;
    }
    r = try c.run(&.{ "rva", "--grep", "(?<word>caf\xc3\xa9)", "--rev", first });
    c.check(rejected and r.code == 0 and std.mem.endsWith(u8, r.out, both), syntax_test, r);

    r = try c.run(&.{ "rva", "--grep", "literal target", "--rev", first, "--", "-rm" });
    const literal_grep = r.code == 0 and std.mem.endsWith(u8, r.out, "\n-rm:1:literal target\n");
    r = try c.run(&.{ "rva", "--show", "--rev", first, "--", "-ls" });
    c.check(literal_grep and r.code == 0 and std.mem.endsWith(u8, r.out, "\nliteral target\n"), literal_test, r);

    r = try c.run(&.{ "rva", "--show", "src/a.txt", "--rev", ":/second", "--lines", "2:2" });
    c.check(r.code == 0 and std.mem.startsWith(u8, r.out, "== :/second ") and std.mem.endsWith(u8, r.out, "\nTWO\n"), revision_test, r);

    r = try c.run(&.{ "rva", "--no-prompt", "--grep", "only after", "--rev", first, "--rev", work, "--rev", "origin/work" });
    c.check(r.code == 0 and std.mem.eql(u8, r.out, try std.fmt.allocPrint(arena, "== {s}, {s}\nsrc/only-new.txt:1:needle only after the split\n== no match: {s}\n", .{
        try rev(c, repo, work), try rev(c, repo, "origin/work"), try rev(c, repo, first),
    })), names[4], r);

    r = try c.run(&.{ "rva", "--no-prompt", "--grep", "inside sub", "--rev", "origin/*" });
    var globbed = r.code == 0 and std.mem.eql(u8, r.out, try std.fmt.allocPrint(arena, "== {s}\nsub/inner.txt:1:needle inside sub\n", .{try rev(c, repo, "origin/work")}));
    r = try c.run(&.{ "rva", "--no-prompt", "--grep", "inside sub", "--rev", "origin/release/*" });
    globbed = globbed and r.code == 0 and std.mem.eql(u8, r.out, try std.fmt.allocPrint(arena, "== {s}\nsub/inner.txt:1:needle inside sub\n", .{try rev(c, repo, "origin/release/1")}));
    r = try c.run(&.{ "rva", "--no-prompt", "--grep", "needle", "--rev", "release/*" });
    const second_rows = "notes r\xc3\xa9sum\xc3\xa9.txt:1:needle in a spaced name\nsrc/only-new.txt:1:needle only after the split\nsub/deep/d.txt:1:needle deep\nsub/inner.txt:1:needle inside sub\n";
    globbed = globbed and r.code == 0 and std.mem.eql(u8, r.out, try std.fmt.allocPrint(arena, "== {s}\n{s}== {s}\n{s}", .{
        try rev(c, repo, first),       first_rows,
        try rev(c, repo, "release/2"), second_rows,
    }));
    c.check(globbed, names[5], r);

    r = try c.run(&.{ "rva", "--no-prompt", "--grep", "needle", "--rev", work, "--", "sub" });
    var paths = r.code == 0 and std.mem.eql(u8, r.out, try std.fmt.allocPrint(arena, "== {s}\nsub/deep/d.txt:1:needle deep\nsub/inner.txt:1:needle inside sub\n", .{try rev(c, repo, work)}));
    r = try c.run(&.{ "rva", "--no-prompt", "--grep", "needle", "--rev", work, "--", "sub\\deep" });
    paths = paths and r.code == 0 and std.mem.eql(u8, r.out, try std.fmt.allocPrint(arena, "== {s}\nsub/deep/d.txt:1:needle deep\n", .{try rev(c, repo, work)}));
    c.check(paths, names[6], r);

    _ = try git.run(c, repo, &.{ "config", "grep.fullName", "true" });
    r = try c.run(&.{ "rvs", "--no-prompt", "--grep", "needle", "--rev", work });
    var sub = r.code == 0 and std.mem.eql(u8, r.out, try std.fmt.allocPrint(arena, "== {s}\ndeep/d.txt:1:needle deep\ninner.txt:1:needle inside sub\n", .{try rev(c, repo, work)}));
    r = try c.run(&.{ "rvs", "--no-prompt", "--show", "inner.txt", "--rev", first });
    sub = sub and r.code == 0 and std.mem.eql(u8, r.out, try std.fmt.allocPrint(arena, "== {s}\nneedle inside sub\na.c\nabc\n", .{try rev(c, repo, first)}));
    c.check(sub, names[7], r);

    const Case = struct { args: []const []const u8, rev: []const u8, rows: []const u8, code: u8 = 0 };
    var flags = true;
    for ([_]Case{
        .{ .args = &.{ "rva", "--no-prompt", "--grep", "NEEDLE", "--rev", first }, .rev = first, .rows = "", .code = 1 },
        .{ .args = &.{ "rva", "--no-prompt", "--grep", "two", "--rev", work }, .rev = work, .rows = "src/a.txt:2:TWO\n" },
        .{ .args = &.{ "rva", "--no-prompt", "--grep", "NEEDLE", "-i", "--rev", first }, .rev = first, .rows = first_rows },
        .{ .args = &.{ "rva", "--no-prompt", "--grep", "a.c", "--rev", first }, .rev = first, .rows = "sub/inner.txt:2:a.c\nsub/inner.txt:3:abc\n" },
        .{ .args = &.{ "rva", "--no-prompt", "--grep", "a.c", "-F", "--rev", first }, .rev = first, .rows = "sub/inner.txt:2:a.c\n" },
    }) |case| {
        r = try c.run(case.args);
        flags = flags and r.code == case.code and std.mem.eql(u8, r.out, try std.fmt.allocPrint(arena, "== {s}{s}\n{s}", .{ if (case.code == 1) "no match: " else "", try rev(c, repo, case.rev), case.rows }));
    }
    c.check(flags, names[8], r);

    r = try c.run(&.{ "rva", "--grep", "needle", "--rev", first });
    var quiet = r.code == 0 and std.mem.eql(u8, r.out, try std.fmt.allocPrint(arena, "== {s}\n{s}", .{ try rev(c, repo, first), first_rows }));
    r = try c.run(&.{ "no-such-alias-rev", "--no-prompt", "--grep", "needle", "--rev", "HEAD" });
    quiet = quiet and r.code == 2 and r.out.len == 0 and std.mem.indexOf(u8, r.err, "unknown alias") != null;
    r = try c.run(&.{ "no-such-alias-rev", "--no-prompt", "--show", "a.txt", "--rev", "HEAD" });
    quiet = quiet and r.code == 2 and r.out.len == 0 and std.mem.indexOf(u8, r.err, "unknown alias") != null;
    c.check(quiet, names[9], r);

    r = try c.run(&.{ "rva", "--no-prompt", "--show", "src/a.txt", "--rev", work, "--rev", first });
    c.check(r.code == 0 and std.mem.eql(u8, r.out, try std.fmt.allocPrint(arena, "== {s}\none\nTWO\nthree\nfour\n== {s}\none\ntwo\nthree\n", .{ try rev(c, repo, work), try rev(c, repo, first) })), names[10], r);

    r = try c.run(&.{ "rva", "--no-prompt", "--show", "src/a.txt", "--rev", first, "--rev", "v1", "--rev", "HEAD~1" });
    c.check(r.code == 0 and std.mem.eql(u8, r.out, try std.fmt.allocPrint(arena, "== {s}, {s}, {s}\none\ntwo\nthree\n", .{ try rev(c, repo, first), try rev(c, repo, "v1"), try rev(c, repo, "HEAD~1") })), names[11], r);

    r = try c.run(&.{ "rva", "--no-prompt", "--show", "legacy.txt", "--rev", work, "--rev", first });
    var missing = r.code == 0 and std.mem.eql(u8, r.out, try std.fmt.allocPrint(arena, "== {s}\ncafé au lait\n== missing: {s}\n", .{ try rev(c, repo, first), try rev(c, repo, work) }));
    r = try c.run(&.{ "rva", "--no-prompt", "--show", "sub", "--rev", work });
    missing = missing and r.code == 1 and std.mem.eql(u8, r.out, try std.fmt.allocPrint(arena, "== missing: {s}\n", .{try rev(c, repo, work)}));
    c.check(missing, names[12], r);

    r = try c.run(&.{ "rva", "--no-prompt", "--show", "nope.txt", "--rev", work, "--rev", first });
    c.check(r.code == 1 and std.mem.eql(u8, r.out, try std.fmt.allocPrint(arena, "== missing: {s}, {s}\n", .{ try rev(c, repo, work), try rev(c, repo, first) })), names[13], r);

    r = try c.run(&.{ "rva", "--no-prompt", "--show", "notes résumé.txt", "--rev", first });
    var spaced = r.code == 0 and std.mem.eql(u8, r.out, try std.fmt.allocPrint(arena, "== {s}\nneedle in a spaced name\n", .{try rev(c, repo, first)}));
    r = try c.run(&.{ "rva", "--no-prompt", "--show", "src\\a.txt", "--rev", first });
    spaced = spaced and r.code == 0 and std.mem.eql(u8, r.out, try std.fmt.allocPrint(arena, "== {s}\none\ntwo\nthree\n", .{try rev(c, repo, first)}));
    c.check(spaced, names[14], r);

    r = try c.run(&.{ "rva", "--no-prompt", "--show", "legacy.txt", "--rev", first });
    var decoded = r.code == 0 and std.mem.eql(u8, r.out, try std.fmt.allocPrint(arena, "== {s}\ncaf\xc3\xa9 au lait\n", .{try rev(c, repo, first)}));
    r = try c.run(&.{ "rva", "--no-prompt", "--show", "utf16.txt", "--rev", first });
    decoded = decoded and r.code == 0 and std.mem.eql(u8, r.out, try std.fmt.allocPrint(arena, "== {s}\nneedle u16\n", .{try rev(c, repo, first)}));
    r = try c.run(&.{ "rva", "--no-prompt", "--show", "tail.txt", "--rev", first });
    decoded = decoded and r.code == 0 and std.mem.eql(u8, r.out, try std.fmt.allocPrint(arena, "== {s}\nno final newline\n", .{try rev(c, repo, first)}));
    c.check(decoded, names[15], r);

    r = try c.run(&.{ "rva", "--no-prompt", "--show", "src/a.txt", "--rev", work, "--lines", "2:3" });
    var lines = r.code == 0 and std.mem.eql(u8, r.out, try std.fmt.allocPrint(arena, "== {s}\nTWO\nthree\n", .{try rev(c, repo, work)}));
    r = try c.run(&.{ "rva", "--no-prompt", "--show", "src/a.txt", "--rev", work, "--lines", ":1" });
    lines = lines and r.code == 0 and std.mem.eql(u8, r.out, try std.fmt.allocPrint(arena, "== {s}\none\n", .{try rev(c, repo, work)}));
    r = try c.run(&.{ "rva", "--no-prompt", "--show", "src/a.txt", "--rev", work, "--lines", "4:" });
    lines = lines and r.code == 0 and std.mem.eql(u8, r.out, try std.fmt.allocPrint(arena, "== {s}\nfour\n", .{try rev(c, repo, work)}));
    c.check(lines, names[16], r);

    r = try c.run(&.{ "rva", "--no-prompt", "--show", "src/a.txt", "--rev", work, "--lines", "9:" });
    var past = r.code == 1 and std.mem.eql(u8, r.out, try std.fmt.allocPrint(arena, "== {s}\n", .{try rev(c, repo, work)})) and
        std.mem.indexOf(u8, r.err, "nix: src/a.txt at work has 4 lines; --lines 9: is past the end\n") != null;
    r = try c.run(&.{ "rva", "--no-prompt", "--show", "src/a.txt", "--rev", work, "--lines", "3:99" });
    past = past and r.code == 0 and std.mem.eql(u8, r.out, try std.fmt.allocPrint(arena, "== {s}\nthree\nfour\n", .{try rev(c, repo, work)})) and
        std.mem.indexOf(u8, r.err, "--lines 3:99 is past the end\n") != null;
    r = try c.run(&.{ "rva", "--no-prompt", "--show", "src/a.txt", "--rev", work, "--rev", first, "--lines", "4:" });
    past = past and r.code == 0 and std.mem.eql(u8, r.out, try std.fmt.allocPrint(arena, "== {s}\nfour\n== {s}\n", .{ try rev(c, repo, work), try rev(c, repo, first) })) and
        std.mem.indexOf(u8, r.err, "nix: src/a.txt at release/1 has 3 lines; --lines 4: is past the end\n") != null;
    c.check(past, names[17], r);

    r = try c.run(&.{ "rva", "--no-prompt", "--show", "bin.dat", "--rev", work });
    c.check(r.code == 2 and r.out.len == 0 and std.mem.indexOf(u8, r.err, "nix: bin.dat is binary at work; --show prints text only\n") != null and
        std.mem.indexOf(u8, r.err, "usage: nix <alias> --show <path> --rev <rev>") != null, names[18], r);

    var usage = true;
    for ([_][]const []const u8{
        &.{ "rva", "--show", "src/a.txt" },
        &.{ "rva", "--show" },
        &.{ "rva", "--grep", "needle", "--rev" },
        &.{ "rva", "--grep", "needle", "--rev", "-x" },
        &.{ "rva", "--grep", "needle", "--rev", work, "-A2" },
        &.{ "rva", "--grep", "needle", "--rev", work, "--all" },
        &.{ "rva", "--grep", "needle", "--rev", work, "--json" },
        &.{ "rva", "--show", "src/a.txt", "--rev", work, "-j" },
        &.{ "rva", "--grep", "--rev", work },
        &.{ "rva", "--grep", "needle", "--rev", work, "src" },
        &.{ "rva", "--show", "src/a.txt", "--rev", work, "--lines", "0:3" },
        &.{ "rva", "--show", "src/a.txt", "--rev", work, "--lines", "5:2" },
        &.{ "rva", "--show", "src/a.txt", "--rev", work, "--lines", "3" },
        &.{ "rva", "--show", "..", "--rev", work },
        &.{ "rva", "--show", "src/a.txt", "--rev", work, "-i" },
        &.{ "rva", "--lines", "1:2" },
    }) |args| {
        r = try c.run(args);
        usage = usage and r.code == 2 and r.out.len == 0 and std.mem.indexOf(u8, r.err, "usage: nix <alias> ") != null;
    }
    c.check(usage, names[19], r);

    r = try c.run(&.{ "rva", "--no-prompt", "--grep", "needle", "--rev", "nope" });
    var unresolved = r.code == 2 and r.out.len == 0 and std.mem.indexOf(u8, r.err, "nix: --rev \"nope\" does not name a commit here\n") != null;
    r = try c.run(&.{ "rva", "--no-prompt", "--show", "src/a.txt", "--rev", "v1^{tree}" });
    unresolved = unresolved and r.code == 2 and r.out.len == 0 and std.mem.indexOf(u8, r.err, "does not name a commit") != null;
    r = try c.run(&.{ "rva", "--no-prompt", "--grep", "needle", "--rev", "nope/*" });
    unresolved = unresolved and r.code == 2 and r.out.len == 0 and std.mem.indexOf(u8, r.err, "nix: --rev \"nope/*\" matches no branch, remote branch or tag\n") != null;
    const plain = join(c, &.{ root, "proj", "plain-rev" });
    try util.mkdirAll(io, plain);
    _ = try c.run(&.{ "rvp", plain });
    r = try c.run(&.{ "rvp", "--no-prompt", "--grep", "needle", "--rev", "HEAD" });
    unresolved = unresolved and r.code == 2 and r.out.len == 0 and std.mem.indexOf(u8, r.err, "nix: cannot read a git repository at ") != null;
    c.check(unresolved, names[20], r);

    const cfg_path = join(c, &.{ c.env.get("NIX_HOME") orelse "", "config.toml" });
    const had_config = proc.pathExists(io, cfg_path);
    const old_config = if (had_config) readFileOr(c, cfg_path, "") else "";
    try writeFile(c, cfg_path, "[git]\nlegacy_codepage = \"cp1252\"\n");
    r = try c.run(&.{ "rva", "--no-prompt", "--show", "euro.txt", "--rev", work });
    var codepage = r.code == 2 and r.out.len == 0 and std.mem.indexOf(u8, r.err, "nix: [git] legacy_codepage must be a number, not \"cp1252\"\n") != null;
    try writeFile(c, cfg_path, "[git]\nlegacy_codepage = 28591\n");
    r = try c.run(&.{ "rva", "--no-prompt", "--show", "euro.txt", "--rev", work });
    if (proc.is_windows) {
        codepage = codepage and r.code == 0 and std.mem.indexOf(u8, r.out, "\ncost \xc2\x80\n") != null;
        r = try c.run(&.{ "rva", "--no-prompt", "--grep", "caf\xc3\xa9", "--rev", first });
        codepage = codepage and r.code == 0 and std.mem.eql(u8, r.out, try std.fmt.allocPrint(arena, "== {s}\n{s}", .{ try Revision.line(c, repo, first), both }));
    } else codepage = codepage and r.code == 2 and r.out.len == 0 and std.mem.indexOf(u8, r.err, "only 1252 is") != null;
    try writeFile(c, cfg_path, "[git]\nlegacy_codepage = 932\n");
    r = try c.run(&.{ "rva", "--show", "euro.txt", "--rev", work });
    codepage = codepage and r.code == 2 and std.mem.indexOf(u8, r.err, if (proc.is_windows) "single-byte" else "only 1252") != null;
    c.check(codepage, names[21], r);
    if (had_config) try writeFile(c, cfg_path, old_config) else Io.Dir.cwd().deleteFile(io, cfg_path) catch {};

    var r2 = try c.run(&.{ "--agent", "--show" });
    var docs = r2.code == 0 and std.mem.indexOf(u8, r2.out, "--rev <rev>") != null and std.mem.indexOf(u8, r2.out, "legacy_codepage") != null;
    r2 = try c.run(&.{ "--agent", "g" });
    docs = docs and r2.code == 0 and std.mem.indexOf(u8, r2.out, "--rev <rev>") != null;
    r2 = try c.run(&.{"--help"});
    docs = docs and r2.code == 0 and std.mem.indexOf(u8, r2.out, "--show") != null and std.mem.indexOf(u8, r2.out, "--lines A:B") != null and std.mem.indexOf(u8, r2.out, "--rev <rev>") != null;
    for ([_][]const []const u8{
        &.{ "--agent", "--grep" },
        &.{ "rva", "--grep", "needle", "--rev", "missing-ref", "--help" },
        &.{ "rva", "--show", "src/a.txt", "--rev", "missing-ref", "--agent" },
    }) |args| {
        r2 = try c.run(args);
        docs = docs and r2.code == 0 and std.mem.indexOf(u8, r2.out, "--rev <rev>") != null;
    }
    c.check(docs, names[23], r2);

    if (c.has("rg")) {
        r2 = try c.run(&.{ "rva", "--no-prompt", "--grep", "needle" });
        const has_worktree_match = hasLine(r2.out, "sub/inner.txt:1:needle inside sub") or
            (proc.is_windows and hasLine(r2.out, "sub\\inner.txt:1:needle inside sub"));
        c.check(r2.code == 0 and has_worktree_match and
            std.mem.indexOf(u8, r2.out, "== ") == null and std.mem.indexOf(u8, r2.out, "legacy.txt") == null, names[24], r2);
    } else c.skip(names[24], "rg");

    const after = try frozenState(c, repo);
    c.check(std.mem.eql(u8, before, after), names[22], .{ .code = 0, .out = after, .err = before });

    const body: [20 * 1024]u8 = @splat('x');
    var import_data: std.ArrayList(u8) = .empty;
    for (0..150) |i| {
        try import_data.print(arena, "commit refs/heads/bulk-fixture\nmark :{d}\ncommitter Nix Test <nix@example.invalid> 0 +0000\ndata 1\nx\n", .{i + 1});
        if (i == 0) {
            try import_data.print(arena, "M 100644 inline large.txt\ndata {d}\n", .{body.len});
            try import_data.appendSlice(arena, &body);
            try import_data.append(arena, '\n');
        }
        try import_data.print(arena, "\nreset refs/heads/bulk/rev-{d}\nfrom :{d}\n\n", .{ i, i + 1 });
    }
    const imported = try c.runCommand(&.{ "git", "-C", repo, "fast-import", "--quiet" }, import_data.items);
    if (imported.code == 0) {
        const old_trace = if (c.env.get("GIT_TRACE2")) |value| try arena.dupe(u8, value) else null;
        const trace = join(c, &.{ root, "rev-blob-trace.log" });
        try c.env.put("GIT_TRACE2", trace);
        r = try c.run(&.{ "rva", "--show", "large.txt", "--rev", "bulk/*" });
        if (old_trace) |value| try c.env.put("GIT_TRACE2", value) else _ = c.env.orderedRemove("GIT_TRACE2");
        const header_end = std.mem.indexOfScalar(u8, r.out, '\n') orelse 0;
        const calls = readFileOr(c, trace, "");
        c.check(r.code == 0 and std.mem.count(u8, r.out[0..header_end], "bulk/rev-") == 150 and
            r.out.len == header_end + 1 + body.len + 1 and std.mem.endsWith(u8, r.out, body ++ "\n") and
            std.mem.count(u8, calls, "--literal-pathspecs cat-file blob ") == 1 and
            std.mem.count(u8, calls, " -c protocol.allow=never ") == std.mem.count(u8, calls, " --literal-pathspecs "), bulk_test, r);
    } else c.check(false, bulk_test, imported);
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    if (try sw3Fixture(init, args)) return;
    if (try packFixture(init, args)) return;
    if (args.len < 2) {
        std.debug.print("usage: e2e <path-to-nix-exe>\n", .{});
        std.process.exit(2);
    }

    // The scratch root must be ABSOLUTE: children run with cwd `<root>/work`,
    // so a relative root would name one directory to the harness and another
    // to every nix it spawns - the whole suite then fails on paths that look
    // right, and the litter lands in whatever directory the build ran from.
    // Off Windows, a machine with neither TEMP nor TMPDIR still has /tmp.
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.process.currentPath(io, &cwd_buf);
    const tmp_base = init.environ_map.get("TEMP") orelse init.environ_map.get("TMPDIR") orelse
        (if (proc.is_windows) "." else "/tmp");
    const tmp_abs = if (std.fs.path.isAbsolute(tmp_base)) tmp_base else try std.fs.path.resolve(arena, &.{ cwd_buf[0..cwd_len], tmp_base });
    const root = try std.fmt.allocPrint(arena, "{s}{c}nix-e2e-{d}", .{ tmp_abs, std.fs.path.sep, @divTrunc(Io.Clock.real.now(io).nanoseconds, std.time.ns_per_ms) });
    const home = try std.fs.path.join(arena, &.{ root, "home" });
    const work = try std.fs.path.join(arena, &.{ root, "work" });
    try util.mkdirAll(io, work);

    // Git exports these to its hooks, and they outrank the directory a command runs in.
    for ([_][]const u8{ "GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_PREFIX", "GIT_CONFIG", "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT" }) |name|
        _ = init.environ_map.orderedRemove(name);
    try init.environ_map.put("NIX_HOME", home);
    // `--trust` refuses without a console, because it exists to record that a
    // person read something. Children here are spawned with piped handles and
    // have none, so the suite says so explicitly; Ctx.trust still has to send
    // the `y`.
    try init.environ_map.put("NIX_E2E_TTY", "1");
    // A pinned editor keeps editor resolution deterministic; nothing spawns it.
    try init.environ_map.put("EDITOR", "notepad");
    // Yank writes the clipboard, and a suite that ran while you had something
    // copied would hand you a scratch path instead. Redirect it to a file:
    // still asserted, no longer the runner's own clipboard.
    const clip = try std.fs.path.join(arena, &.{ root, "clipboard.txt" });
    try init.environ_map.put("NIX_CLIPBOARD_FILE", clip);
    // An agent's shell sets NIX_NO_HISTORY, which would silence the history
    // checks when the suite runs from there.
    _ = init.environ_map.orderedRemove("NIX_NO_HISTORY");

    // The build runner hands a zig-cache-relative exe path; children run in
    // the scratch dir, so make it absolute first.
    const exe_abs = if (std.fs.path.isAbsolute(args[1])) args[1] else try std.fs.path.resolve(arena, &.{ cwd_buf[0..cwd_len], args[1] });

    var c = Ctx{ .arena = arena, .io = io, .exe = exe_abs, .env = init.environ_map, .work = work };
    std.debug.print("e2e: exe={s}\n     scratch={s}\n", .{ c.exe, root });

    const pa = join(&c, &.{ root, "proj", "pa" });
    const pa2 = join(&c, &.{ root, "proj", "pa2" });
    const pb = join(&c, &.{ root, "proj", "pb" });

    // --- alias basics -------------------------------------------------------
    {
        // A directory that does not exist is never created behind anyone's
        // back. With nobody to ask it refuses and registers nothing.
        try c.env.put("NIX_E2E_TTY", "0");
        var r = try c.run(&.{ "pa", pa });
        try c.env.put("NIX_E2E_TTY", "1");
        const r0 = try c.run(&.{ "pa", "--resolve" });
        c.check(r.code != 0 and !proc.pathExists(io, pa) and std.mem.indexOf(u8, r.err, "does not exist") != null and
            r0.code != 0, "registering a missing dir without a console refuses and creates nothing", r);
        r = try c.runAnswering(&.{ "pa", pa }, "n\n");
        c.check(r.code != 0 and !proc.pathExists(io, pa), "a no at the create prompt creates and registers nothing", r);
        r = try c.runAnswering(&.{ "pa", pa }, "\n");
        c.check(r.code == 0 and proc.pathExists(io, pa) and std.mem.indexOf(u8, r.err, "created") != null, "Enter at the create prompt means yes", r);

        // `[confirm] create_dirs = false` drops the question at a console, and
        // only there: the refusal is the guard, the prompt was a courtesy.
        const pauto = join(&c, &.{ root, "proj", "pauto" });
        const cfg_path = join(&c, &.{ home, "config.toml" });
        try writeFile(&c, cfg_path, "[confirm]\ncreate_dirs = false\n");
        try c.env.put("NIX_E2E_TTY", "0");
        r = try c.run(&.{ "pauto", pauto });
        try c.env.put("NIX_E2E_TTY", "1");
        c.check(r.code != 0 and !proc.pathExists(io, pauto), "create_dirs = false still refuses without a console", r);
        r = try c.run(&.{ "pauto", pauto });
        c.check(r.code == 0 and proc.pathExists(io, pauto) and std.mem.indexOf(u8, r.err, "Create it?") == null, "create_dirs = false creates without asking at a console", r);
        _ = try c.run(&.{ "pauto", "--remove" });
        try Io.Dir.cwd().deleteFile(io, cfg_path);
        try util.mkdirAll(io, pa2);
        try util.mkdirAll(io, pb);

        r = try c.run(&.{ "pa", "--resolve" });
        c.check(r.code == 0 and pathEql(trim(r.out), pa), "--resolve prints the registered path", r);

        r = try c.run(&.{ "PA", "--resolve" });
        c.check(r.code == 0 and pathEql(trim(r.out), pa), "alias lookup is case-insensitive", r);

        // Repointing an existing alias destroys the only record of where it
        // pointed, so unattended it REFUSES rather than silently overwriting.
        try c.env.put("NIX_E2E_TTY", "0");
        r = try c.run(&.{ "pa", pa2 });
        try c.env.put("NIX_E2E_TTY", "1");
        var r2 = try c.run(&.{ "pa", "--resolve" });
        c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "refusing to repoint") != null and
            pathEql(trim(r2.out), pa), "re-registering elsewhere refuses unattended and keeps the old path", r);
        // At a console it asks, showing both paths; only an explicit yes moves it.
        r = try c.runAnswering(&.{ "pa", pa2 }, "n\n");
        r2 = try c.run(&.{ "pa", "--resolve" });
        c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "Repoint?") != null and
            std.mem.indexOf(u8, r.err, "left pointing at") != null and pathEql(trim(r2.out), pa), "a no at the repoint prompt keeps the old path", r);
        r = try c.runAnswering(&.{ "pa", pa2 }, "y\n");
        r2 = try c.run(&.{ "pa", "--resolve" });
        c.check(r.code == 0 and pathEql(trim(r2.out), pa2), "a yes at the repoint prompt moves the alias", r);
        _ = try c.run(&.{ "pa", "--remove" });
        _ = try c.run(&.{ "pa", pa }); // back where the checks below expect it
        _ = try c.run(&.{ "pa", "--remove" });
        r = try c.run(&.{ "pa", pa2 });
        r2 = try c.run(&.{ "pa", "--resolve" });
        c.check(r.code == 0 and pathEql(trim(r2.out), pa2), "remove then register repoints unattended", r2);
        // Re-registering the path it ALREADY has is a no-op, and must not nag.
        r = try c.run(&.{ "pa", pa2 });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.err, "refusing") == null, "re-registering the same path asks nothing", r);
        _ = try c.run(&.{ "pa", "--remove" }); // point it back
        _ = try c.run(&.{ "pa", pa });

        // A token that cannot be a path never reaches aliases.toml.
        if (c.windowsOnly("a non-path argument is refused and leaves the alias intact")) {
            r = try c.run(&.{ "pa", "we|rd" });
            r2 = try c.run(&.{ "pa", "--resolve" });
            c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "not a usable path") != null and
                pathEql(trim(r2.out), pa), "a non-path argument is refused and leaves the alias intact", r);
        }

        // And a bare `:` is not a path at all - it asks what the alias can run,
        // the same answer `r pa :` gives. Registration must not see it.
        r = try c.run(&.{ "pa", ":" });
        r2 = try c.run(&.{ "pa", "--resolve" });
        c.check(r.code == 0 and pathEql(trim(r2.out), pa), "a bare `:` after an alias lists, and registers nothing", r);

        r = try c.run(&.{ "pb", pb });
        c.check(r.code == 0, "second alias registers", r);
    }

    // --- validation / unknowns ---------------------------------------------
    {
        var r = try c.run(&.{ "bad name", join(&c, &.{ root, "x" }) });
        c.check(r.code != 0, "a name with a space is rejected", r);

        r = try c.run(&.{ "nope", "--resolve" });
        c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "unknown alias") != null, "--resolve on an unknown alias errors", r);
    }

    // --- list ----------------------------------------------------------------
    {
        var r = try c.run(&.{"--list"});
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "pa") != null and std.mem.indexOf(u8, r.out, "pb") != null, "--list shows both aliases", r);

        r = try c.run(&.{"--list-names"});
        c.check(r.code == 0 and hasLine(r.out, "pa") and hasLine(r.out, "pb"), "--list-names prints bare names", r);

        // A global flag may lead the command, not only trail it.
        r = try c.run(&.{ "--no-prompt", "--list-names" });
        c.check(r.code == 0 and hasLine(r.out, "pa"), "a leading global flag doesn't shadow the command", r);

        r = try c.run(&.{ "--no-prompt", "--which", pa });
        c.check(r.code == 0 and std.mem.eql(u8, trim(r.out), "pa"), "a leading global flag keeps the verb's own args", r);

        // A flag nix knows, typed in a scope that doesn't parse it, says WHERE
        // it belongs. "unknown flag" alone is true and useless when the flag
        // exists.
        // A sub-command flag with an alias in front of it can only have meant
        // its owner, so it runs rather than being explained back.
        r = if (proc.is_windows)
            try c.run(&.{ "pa", "--outside", "cmd", "/c", "exit", "0" })
        else
            try c.run(&.{ "pa", "--outside", "true" });
        c.check(r.code == 0, "a run-scoped flag with an alias implies --run", r);

        // With no alias there is nothing to imply it onto: still an error, and
        // still told where it belongs.
        r = try c.run(&.{ "--outside", "echo", "hi" });
        c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "--outside <cmd>") != null, "a run-scoped flag with no alias names the command that owns it", r);

        r = try c.run(&.{ "pa", "--list" });
        c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "takes no alias") != null, "a system flag after an alias says it takes no alias", r);

        r = try c.run(&.{ "--grep", "pattern" });
        c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "after an alias") != null, "an action flag with no alias says it needs one", r);

        // A flag nix has never heard of gets no invented advice.
        r = try c.run(&.{"--wtach"});
        c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "--help") != null and std.mem.indexOf(u8, r.err, "belongs") == null, "a genuine typo still just points at --help", r);
    }

    // --- the built-in .nix self-alias ----------------------------------------
    {
        // Resolves to nix's own home without ever being registered: config that
        // must reach into ~/.nix needs a name, not a path.
        var r = try c.run(&.{ ".nix", "--resolve" });
        c.check(r.code == 0 and pathEql(trim(r.out), home), ".nix resolves to nix's own home", r);

        // Discoverable where a user (and an agent) would look.
        r = try c.run(&.{"--list"});
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, ".nix") != null and std.mem.indexOf(u8, r.out, "(built-in)") != null, "--list shows .nix, marked built-in", r);
        r = try c.run(&.{"--list-names"});
        c.check(r.code == 0 and hasLine(r.out, ".nix"), "--list-names includes .nix", r);

        // Reserved: registering it would let the name be repointed away from
        // the directory it exists to name.
        r = try c.run(&.{ ".nix", join(&c, &.{ root, "elsewhere" }) });
        c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "reserved") != null, ".nix cannot be registered", r);
        r = try c.run(&.{ ".nix", "--resolve" });
        c.check(r.code == 0 and pathEql(trim(r.out), home), "the refused registration did not move .nix", r);

        // A leading dot is not itself reserved - only the exact name.
        try util.mkdirAll(io, join(&c, &.{ root, "dotted" }));
        r = try c.run(&.{ ".nixrc", join(&c, &.{ root, "dotted" }) });
        c.check(r.code == 0, "a dotted name that isn't .nix still registers", r);
        _ = try c.run(&.{ ".nixrc", "--remove" });

        // --which answers for it, and the deepest-wins rule still lets a
        // project registered under ~/.nix report itself.
        r = try c.run(&.{ "--no-prompt", "--which", home });
        c.check(r.code == 0 and std.mem.eql(u8, trim(r.out), ".nix"), "--which reports .nix inside nix's home", r);
        const under = join(&c, &.{ home, "scripts" });
        try util.mkdirAll(io, under);
        r = try c.run(&.{ "--no-prompt", "--which", under });
        c.check(r.code == 0 and std.mem.eql(u8, trim(r.out), ".nix"), "--which reports .nix from a subdirectory", r);
        util.mkdirAll(io, under) catch {};
        _ = try c.run(&.{ "inner", under });
        r = try c.run(&.{ "--no-prompt", "--which", under });
        c.check(r.code == 0 and std.mem.eql(u8, trim(r.out), "inner"), "a deeper registered alias still wins over .nix", r);
        _ = try c.run(&.{ "inner", "--remove" });
    }

    // --- which (reverse lookup) ----------------------------------------------
    {
        var r = try c.run(&.{ "--which", pa });
        c.check(r.code == 0 and std.mem.eql(u8, trim(r.out), "pa"), "--which resolves the alias dir itself", r);

        r = try c.run(&.{ "--which", join(&c, &.{ pa, "src", "deep" }) });
        c.check(r.code == 0 and std.mem.eql(u8, trim(r.out), "pa"), "--which resolves a nested path to its alias", r);

        // A nested alias must beat its ancestor (deepest dir wins).
        const pad = join(&c, &.{ pa, "docs" });
        util.mkdirAll(io, pad) catch {};
        _ = try c.run(&.{ "pad", pad });
        r = try c.run(&.{ "--which", join(&c, &.{ pad, "img" }) });
        c.check(r.code == 0 and std.mem.eql(u8, trim(r.out), "pad"), "--which picks the deepest containing alias", r);
        _ = try c.run(&.{ "pad", "--remove" });

        r = try c.run(&.{ "--which", join(&c, &.{ root, "nowhere" }) });
        c.check(r.code != 0 and trim(r.out).len == 0, "--which outside every alias errors with empty stdout", r);

        // Bare --which queries the cwd (the scratch work dir → no alias covers it).
        r = try c.run(&.{"--which"});
        c.check(r.code != 0, "bare --which uses the cwd", r);
    }

    // --- history ---------------------------------------------------------------
    {
        const hpath = join(&c, &.{ home, "history" });
        const cfg_path = join(&c, &.{ home, "config.toml" });
        const saved_cfg = readFileOr(&c, cfg_path, "");
        defer writeFile(&c, cfg_path, saved_cfg) catch {};
        // Off by default: nothing is written without `enabled = true`.
        try writeFile(&c, cfg_path, "");
        Io.Dir.cwd().deleteFile(io, hpath) catch {};
        _ = try c.run(&.{ "pa", "--resolve" });
        c.check(readFileOr(&c, hpath, "").len == 0, "history is off by default", null);

        try writeFile(&c, cfg_path, "[history]\nenabled = true\nignore = [\"Auth\"]\n");
        var nb: [64]u8 = undefined;
        const base = std.fs.path.basename(c.exe);
        const name = if (std.ascii.endsWithIgnoreCase(base, ".exe")) base[0 .. base.len - 4] else base;
        const line = std.fmt.bufPrint(&nb, "{s} pa --resolve", .{name}) catch unreachable;

        _ = try c.run(&.{ "pa", "--resolve" });
        _ = try c.run(&.{ "pa", "--resolve" });
        // The file only appends; --history folds repeats into one counted row.
        const hr = try c.run(&.{"--history"});
        var counted = false;
        var it = std.mem.splitScalar(u8, hr.out, '\n');
        while (it.next()) |l0| {
            const l = std.mem.trimEnd(u8, l0, "\r");
            if (std.mem.endsWith(u8, l, line) and std.mem.startsWith(u8, l, "2\t")) counted = true;
        }
        c.check(hr.code == 0 and counted, "--history counts a repeated command once, with its count", hr);

        _ = try c.run(&.{ "pa", "--run", "echo", "two words" });
        c.check(std.mem.indexOf(u8, readFileOr(&c, hpath, ""), "--run echo 'two words'") != null, "history quotes arguments for PowerShell, ready to paste", null);

        _ = try c.run(&.{ "pa", "--run", "echo", "Authorization: x" });
        c.check(std.mem.indexOf(u8, readFileOr(&c, hpath, ""), "uthorization") == null, "a line containing an [history] ignore word is not recorded", null);

        try c.env.put("NIX_NO_HISTORY", "1");
        _ = try c.run(&.{ "pa", "--run", "echo", "from-a-script" });
        _ = c.env.orderedRemove("NIX_NO_HISTORY");
        c.check(std.mem.indexOf(u8, readFileOr(&c, hpath, ""), "from-a-script") == null, "a run with NIX_NO_HISTORY set is not recorded", null);

        _ = try c.run(&.{"--which"});
        _ = try c.run(&.{ "--no-prompt", "--which" });
        _ = try c.run(&.{ "--quit", "--dry-run" });
        const after = readFileOr(&c, hpath, "");
        c.check(std.mem.indexOf(u8, after, "--which") == null and std.mem.indexOf(u8, after, "--quit") == null, "--which and q are not recorded, even behind a global flag", null);

        const filtered = try c.run(&.{ "--history", "TWO WORDS" });
        c.check(filtered.code == 0 and std.mem.indexOf(u8, filtered.out, "two words") != null and std.mem.indexOf(u8, filtered.out, "--resolve") == null, "--history <pat> keeps only matching lines", filtered);
    }

    // --- actions ---------------------------------------------------------------
    {
        try writeActions(&c, "pa", pa, if (proc.is_windows)
            "[actions]\nhello = \"echo from-project\"\nwhoami = \"echo alias=%NIX_ALIAS% path=%NIX_ALIAS_PATH%\"\n"
        else
            "[actions]\nhello = \"echo from-project\"\nwhoami = \"echo alias=$NIX_ALIAS path=$NIX_ALIAS_PATH\"\n");
        // Central: written, never approved, and it never needs to be.
        try writeFile(&c, join(&c, &.{ home, "actions", "pa.toml" }), "[actions]\nhello = \"echo from-central\"\nonly = \"echo central-only\"\n");

        var r = try c.run(&.{ "pa", "--run", ":hello" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "from-project") != null, "project-local action wins over central", r);
        r = try c.run(&.{"--doctor"});
        c.check(std.mem.indexOf(u8, r.out, ":hello in ") != null and std.mem.indexOf(u8, r.out, "never runs") != null, "--doctor names a private action the project's shadows", r);

        // Match a line, not the whole stdout: a machine's cmd AutoRun (doskey/
        // clink) may prepend noise to every `cmd /c` run.
        const expect_ctx = try std.fmt.allocPrint(arena, "alias=pa path={s}", .{pa});
        r = try c.run(&.{ "pa", "--run", ":whoami" });
        c.check(r.code == 0 and hasLineFold(r.out, expect_ctx), "alias runs see NIX_ALIAS / NIX_ALIAS_PATH", r);

        r = try c.run(&.{ "pa", "--run", ":only" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "central-only") != null, "central action runs when no local one exists", r);

        r = try c.run(&.{ "pa", "--run", ":" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "hello") != null and std.mem.indexOf(u8, r.out, "only") != null, "`--run :` lists actions from both stores", r);

        r = try c.run(&.{ "pa", "--run", ":missing" });
        c.check(r.code != 0, "an unknown action errors", r);

        // Machine-wide defaults: _default.toml is the last layer — its own
        // names work from any alias, but never shadow project/central ones.
        try writeFile(&c, join(&c, &.{ home, "actions", "_default.toml" }), "[actions]\nhello = \"echo from-default\"\nonly = \"echo from-default\"\ndefonly = \"echo default-only\"\n");
        r = try c.run(&.{ "pa", "--run", ":defonly" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "default-only") != null, "a machine-wide default action runs via any alias", r);
        r = try c.run(&.{ "pa", "--run", ":hello" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "from-project") != null, "project action still wins over the default layer", r);
        r = try c.run(&.{ "pa", "--run", ":only" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "central-only") != null, "central action still wins over the default layer", r);
        r = try c.run(&.{ "pa", "--run", ":" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "defonly") != null, "`--run :` lists machine-wide defaults too", r);

        // `:<action>` with no alias: the machine-wide action, run where the user
        // is standing. Reads as the alias-less form of `r <alias> :<name>`, the
        // way a bare `:` is the alias-less form of `r <alias> :`.
        r = try c.run(&.{":defonly"});
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "default-only") != null, "`:name` runs a machine-wide action", r);

        // MACHINE-WIDE ONLY. pa's own `hello` prints from-project and the central
        // layer's prints central-only; neither is in scope here, because `:name`
        // has to mean one command wherever it is typed.
        r = try c.run(&.{":hello"});
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "from-default") != null and
            std.mem.indexOf(u8, r.out, "from-project") == null, "`:name` reads the machine-wide layer alone", r);

        // And it runs in the CURRENT directory: the action writes a file, which
        // has to land in the cwd rather than in any alias dir.
        try writeFile(&c, join(&c, &.{ home, "actions", "_default.toml" }), "[actions]\nhello = \"echo from-default\"\nonly = \"echo from-default\"\ndefonly = \"echo default-only\"\nmark = \"echo x > colon-here.txt\"\n");
        r = try c.run(&.{":mark"});
        c.check(r.code == 0 and std.mem.indexOf(u8, readFileOr(&c, join(&c, &.{ c.work, "colon-here.txt" }), ""), "x") != null, "`:name` runs in the current directory", r);

        r = try c.run(&.{":nosuchdefault"});
        c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "no machine-wide action") != null, "an unknown `:name` errors", r);

        // Standing inside an alias, a name the machine-wide layer lacks falls to
        // that alias - but one it defines still means the machine-wide command.
        {
            const saved_work = c.work;
            defer c.work = saved_work;
            c.work = pa;
            r = try c.run(&.{":whoami"});
            c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "alias=pa") != null, "`:name` inside an alias falls back to that alias's action", r);
            r = try c.run(&.{":hello"});
            c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "from-default") != null, "`:name` defined machine-wide wins even inside an alias", r);
            r = try c.run(&.{":nosuchdefault"});
            c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "no machine-wide action") != null, "a name neither layer has still errors inside an alias", r);
        }

        // The colon grammar is parsed once (parseActionCall), so a machine-wide
        // chain takes words per link exactly as `r <alias> :a x :b y` does.
        r = try c.run(&.{ ":defonly", ":defonly", "arg" });
        c.check(r.code == 0, "a machine-wide chain takes words after its last name", r);

        // The sigil is reserved, which is what makes a leading `:` unambiguous.
        r = try c.run(&.{ "a:b", join(&c, &.{ root, "colon" }) });
        c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "action sigil") != null, "a colon in an alias name is rejected", r);

        r = try c.run(&.{ "_default", join(&c, &.{ root, "reserved" }) });
        c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "reserved") != null, "registering the _default alias is rejected", r);
    }

    // --- action arguments and chains -------------------------------------------
    {
        try writeActions(&c, "pa", pa, "[actions]\n" ++
            "one = \"echo one\"\n" ++
            "two = \"echo two\"\n" ++
            "mid = \"echo before {args} after\"\n" ++
            "boom = \"exit 3\"\n");

        // Arguments append to the command, with or without the `--` separator.
        var r = try c.run(&.{ "pa", "--run", ":one", "--", "tail" });
        c.check(r.code == 0 and hasLineFold(r.out, "one tail"), "arguments append to an action's command", r);
        r = try c.run(&.{ "pa", "--run", ":one", "tail" });
        c.check(r.code == 0 and hasLineFold(r.out, "one tail"), "the `--` separator is optional", r);
        // A word that was one word in the caller's shell stays one word. Read
        // through cmd's echo, which prints the quotes; sh's strips them.
        if (c.windowsOnly("a spaced argument is re-quoted, not split")) {
            r = try c.run(&.{ "pa", "--run", ":one", "--", "two words" });
            c.check(r.code == 0 and hasLineFold(r.out, "one \"two words\""), "a spaced argument is re-quoted, not split", r);
        }
        // {args} takes them instead, wherever it sits in the command.
        r = try c.run(&.{ "pa", "--run", ":mid", "--", "X" });
        c.check(r.code == 0 and hasLineFold(r.out, "before X after"), "{args} substitutes in place of appending", r);

        // A chain runs in order, in this terminal.
        r = try c.run(&.{ "pa", "--run", ":one", ":two" });
        c.check(r.code == 0 and hasLineFold(r.out, "one") and hasLineFold(r.out, "two") and
            std.mem.indexOf(u8, r.out, "one").? < std.mem.indexOf(u8, r.out, "two").?, "a chain runs the actions in order", r);
        c.check(std.mem.indexOf(u8, r.err, "==> pa :two") != null, "each link of a chain is announced", r);

        // ...and stops at the first failure, like the `&&` it stands in for.
        r = try c.run(&.{ "pa", "--run", ":boom", ":two" });
        c.check(r.code == 3 and std.mem.indexOf(u8, r.out, "two") == null and
            std.mem.indexOf(u8, r.err, "stopping") != null, "a failing link stops the chain and keeps its exit code", r);

        // Each action takes the words written after it.
        r = try c.run(&.{ "pa", "--run", ":one", "a1", ":two", "b1" });
        c.check(r.code == 0 and hasLineFold(r.out, "one a1") and hasLineFold(r.out, "two b1"), "each link of a chain takes the words after its name", r);
        r = try c.run(&.{ "pa", "--run", ":one", ":two", "--", "x" });
        c.check(r.code == 0 and hasLineFold(r.out, "one") and hasLineFold(r.out, "two x"), "words after the last name go to the last link", r);
        r = try c.run(&.{ "pa", "--run", ":one", "--", ":two" });
        c.check(r.code == 0 and hasLineFold(r.out, "one :two") and !hasLineFold(r.out, "two"), "after `--` a :word is an argument, not an action", r);

        // Quotes reach the shell as written. This is what makes the re-quoting
        // above safe, and it is why the foreground run builds its own command
        // line rather than handing argv to std (which would send cmd `\"`).
        if (c.windowsOnly("a command's own quotes are not mangled")) {
            try writeActions(&c, "pa", pa, "[actions]\nquoted = 'echo \"inner quotes\"'\n");
            r = try c.run(&.{ "pa", "--run", ":quoted" });
            c.check(r.code == 0 and hasLineFold(r.out, "\"inner quotes\"") and
                std.mem.indexOf(u8, r.out, "\\\"") == null, "a command's own quotes are not mangled", r);
        }

        // An action can be written as another one: `:name` plus its words.
        try writeActions(&c, "pa", pa, "[actions]\n" ++
            "one = \"echo one\"\n" ++
            "two = \"echo two\"\n" ++
            "base = \"echo a-long-prefix {args}\"\n" ++
            "list = \":base list\"\n" ++
            "both = \":one :two\"\n" ++
            "each = \":one A :base B\"\n" ++
            "copy = \"echo a-long-prefix more\"\n" ++
            "gone = \":nope\"\n" ++
            "l1 = \":l2\"\n" ++
            "l2 = \":l1\"\n" ++
            // Nine links, no repeat: deep, not a loop.
            "d0 = \":d1\"\nd1 = \":d2\"\nd2 = \":d3\"\nd3 = \":d4\"\nd4 = \":d5\"\n" ++
            "d5 = \":d6\"\nd6 = \":d7\"\nd7 = \":d8\"\nd8 = \":d9\"\nd9 = \"echo deep\"\n");
        r = try c.run(&.{ "pa", "--run", ":list", "--", "X" });
        c.check(r.code == 0 and hasLineFold(r.out, "a-long-prefix list X"), "a :name value runs that action with its words, then the caller's", r);
        r = try c.run(&.{ "pa", "--run", ":both" });
        c.check(r.code == 0 and hasLineFold(r.out, "one") and hasLineFold(r.out, "two"), "a value of several :names runs them in order", r);
        r = try c.run(&.{ "pa", "--run", ":each", "--", "C" });
        c.check(r.code == 0 and hasLineFold(r.out, "one A") and hasLineFold(r.out, "a-long-prefix B C"), "a chain value gives each link its words, and the caller's to the last", r);
        r = try c.run(&.{ "pa", "--run", ":gone" });
        c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "not an action") != null, "a reference to a missing action is refused", r);
        r = try c.run(&.{"--doctor"});
        c.check(std.mem.indexOf(u8, r.out, ":gone refers to :nope") != null and std.mem.indexOf(u8, r.out, "copy = \":base more\"") != null, "--doctor lists broken references and long forms", r);
        r = try c.run(&.{ "pa", "--run", ":l1" });
        c.check(r.code != 0 and std.mem.indexOf(u8, r.err, ":l1 -> :l2 -> :l1") != null, "a reference loop is refused, and named", r);
        r = try c.run(&.{ "pa", "--run", ":d0" });
        c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "more than 8 deep") != null and
            std.mem.indexOf(u8, r.err, "leads back") == null, "a long chain without a loop is called deep, not a loop", r);
        r = try c.run(&.{ "pa", "--run", ":d1" });
        c.check(r.code == 0 and hasLineFold(r.out, "deep"), "eight levels of references still run", r);
        r = try c.run(&.{ "pa", "--run", ":copy" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.err, "copy = \":base more\"") != null, "an action restating a sibling is told the shorter form", r);

        // A .ps1 in .nix/scripts is reached by bare name, as `x <alias> <script>` does.
        if (c.windowsOnly("a .ps1 script runs by bare name inside an action")) {
            try writeFile(&c, join(&c, &.{ pa, ".nix", "scripts", "greet.ps1" }), "Write-Output \"greet $args\"\n");
            try writeActions(&c, "pa", pa, "[actions]\n" ++
                "greet = \"greet there\"\n" ++
                "long = \"pwsh -NoProfile -ExecutionPolicy Bypass -File .nix/scripts/greet.ps1 there\"\n");
            r = try c.run(&.{ "pa", "--run", ":greet" });
            c.check(r.code == 0 and hasLineFold(r.out, "greet there"), "a .ps1 script runs by bare name inside an action", r);
            r = try c.run(&.{ "pa", "--run", ":long" });
            c.check(r.code == 0 and std.mem.indexOf(u8, r.err, "long = \"greet there\"") != null, "the PowerShell long form is told the bare name", r);
            try writeActions(&c, "pa", pa, "[actions]\nlong = \"pwsh -NoProfile -ExecutionPolicy Bypass -File .nix/scripts/greet.ps1 there\"\n");
            try writeFile(&c, join(&c, &.{ home, "scripts", "pa", "greet.ps1" }), "Write-Output \"private $args\"\n");
            r = try c.run(&.{"--doctor"});
            c.check(std.mem.indexOf(u8, r.out, "long = \"greet there\"") != null, "the bare name is offered while it finds the same script", r);
            Io.Dir.cwd().deleteFile(io, join(&c, &.{ pa, ".nix", "scripts", "greet.ps1" })) catch {};
            r = try c.run(&.{"--doctor"});
            c.check(std.mem.indexOf(u8, r.out, "long = \"greet there\"") == null, "no bare name is offered when it would run a different script", r);
            Io.Dir.cwd().deleteTree(io, join(&c, &.{ home, "scripts", "pa" })) catch {};
            try writeFile(&c, join(&c, &.{ pa, ".nix", "scripts", "greet.ps1" }), "Write-Output \"greet $args\"\n");

            // ~/.nix/scripts/<alias> sits between the project and ~/.nix/scripts,
            // and only its own alias sees it.
            try writeFile(&c, join(&c, &.{ home, "scripts", "who.cmd" }), "@echo who-everyone\r\n");
            try writeFile(&c, join(&c, &.{ home, "scripts", "pa", "who.cmd" }), "@echo who-pa\r\n");
            r = try c.run(&.{ "pa", "--run", "who" });
            c.check(r.code == 0 and hasLineFold(r.out, "who-pa"), "a private per-alias script wins over ~/.nix/scripts", r);
            try writeActions(&c, "pa", pa, "[actions]\nwho = \"who\"\n");
            r = try c.run(&.{ "pa", "--run", ":who" });
            c.check(r.code == 0 and hasLineFold(r.out, "who-pa"), "an action reaches a private per-alias script by bare name", r);
            r = try c.run(&.{ "pb", "--run", "who" });
            c.check(r.code == 0 and hasLineFold(r.out, "who-everyone"), "another alias does not see a per-alias script", r);
            Io.Dir.cwd().deleteTree(io, join(&c, &.{ home, "scripts", "pa" })) catch {};
            Io.Dir.cwd().deleteFile(io, join(&c, &.{ home, "scripts", "who.cmd" })) catch {};

            // cmd reads the first `/` of a relative path as a switch; nix hands it `\`.
            try writeFile(&c, join(&c, &.{ pa, "tools", "tool.cmd" }), "@echo tool %*\r\n");
            try writeFile(&c, join(&c, &.{ pa, "tools", "hi.ps1" }), "Write-Output \"hi $args\"\n");
            try writeActions(&c, "pa", pa, "[actions]\n" ++
                "slashed = \"tools/tool.cmd there\"\n" ++
                "ps1path = \"tools/hi.ps1 there\"\n" ++
                "longpath = \"pwsh -NoProfile -File tools/hi.ps1 there\"\n");
            r = try c.run(&.{ "pa", "--run", ":slashed" });
            c.check(r.code == 0 and hasLineFold(r.out, "tool there"), "a relative path written with / runs under cmd", r);
            r = try c.run(&.{ "pa", "--run", ":ps1path" });
            c.check(r.code == 0 and hasLineFold(r.out, "hi there"), "a .ps1 named by path runs through PowerShell", r);
            r = try c.run(&.{ "pa", "--run", ":longpath" });
            c.check(r.code == 0 and std.mem.indexOf(u8, r.err, "longpath = \"tools/hi.ps1 there\"") != null, "a spelled-out PowerShell line for a .ps1 path is told the short form", r);
        }

        // Put back what the blocks after this one expect to find.
        try writeActions(&c, "pa", pa, "[actions]\nhello = \"echo from-project\"\n");
    }

    if (c.windowsOnly("literal bang command after --")) {
        const script_dir = join(&c, &.{ home, "scripts", "pa" });
        try writeFile(&c, join(&c, &.{ script_dir, "!sw2literal.cmd" }), "@echo sw2-bang\r\n");
        try writeFile(&c, join(&c, &.{ script_dir, "sw2literal.cmd" }), "@echo sw2-plain\r\n");
        const r = try c.run(&.{ "pa", "--run", "--", "!sw2literal" });
        c.check(r.code == 0 and hasLine(r.out, "sw2-bang") and !hasLine(r.out, "sw2-plain"), "-- preserves a command's leading bang", r);
    }

    // --- private script actions ------------------------------------------------
    {
        const alias_jobs = join(&c, &.{ home, "jobs", "pa" });
        const captured = join(&c, &.{ alias_jobs, "captured.cmd" });
        const capture_body = "@echo off\r\necho captured-ran > captured-marker.txt\r\n";
        try writeFile(&c, clip, capture_body);
        var capture = try c.run(&.{ "--write", "pa", "captured.cmd" });
        c.check(capture.code == 0 and std.mem.eql(u8, readFileOr(&c, captured, ""), capture_body) and
            std.mem.indexOf(u8, capture.out, "saved .nix/jobs/pa/captured.cmd - run it with x pa :captured") != null and
            !proc.pathExists(io, join(&c, &.{ pa, "captured-marker.txt" })), "w captures clipboard text without running it", capture);
        capture = try c.run(&.{ "--write", "pa", "missing" });
        c.check(capture.code == 1 and std.mem.indexOf(u8, capture.err, "w needs the file extension (.ps1 .py .js .cmd) - nix never guesses the language") != null, "w refuses a name without a supported extension", capture);
        capture = try c.run(&.{ "--write", "pa", "../escape.cmd" });
        c.check(capture.code == 1 and !proc.pathExists(io, join(&c, &.{ home, "jobs", "escape.cmd" })), "w refuses a name that escapes the jobs scope", capture);
        capture = try c.run(&.{ "--write", "pa", "two words.cmd" });
        c.check(capture.code == 1 and std.mem.indexOf(u8, capture.err, "letters, digits") != null and
            !proc.pathExists(io, join(&c, &.{ alias_jobs, "two words.cmd" })), "w refuses a name with a space", capture);
        capture = try c.run(&.{ "--write", "pa", "a;b.cmd" });
        c.check(capture.code == 1 and !proc.pathExists(io, join(&c, &.{ alias_jobs, "a;b.cmd" })), "w refuses a name with shell syntax", capture);
        capture = try c.run(&.{ "--write", "unregistered", "stray.cmd" });
        c.check(capture.code == 1 and std.mem.indexOf(u8, capture.err, "unknown alias") != null and
            !proc.pathExists(io, join(&c, &.{ home, "jobs", "unregistered" })), "w requires a registered alias", capture);
        capture = try c.run(&.{ "--write", "pa", "captured.py" });
        c.check(capture.code == 1 and !proc.pathExists(io, join(&c, &.{ alias_jobs, "captured.py" })) and
            std.mem.eql(u8, readFileOr(&c, captured, ""), capture_body), "w refuses an existing basename with another extension", capture);
        try writeFile(&c, clip, "");
        capture = try c.run(&.{ "--write", "pa", "empty.cmd" });
        c.check(capture.code == 1 and std.mem.indexOf(u8, capture.err, "clipboard is empty") != null and
            !proc.pathExists(io, join(&c, &.{ alias_jobs, "empty.cmd" })), "w refuses an empty clipboard", capture);
        try writeFile(&c, clip, "@echo off\r\necho global-captured\r\n");
        if (c.windowsOnly("w multicall wrapper captures a global script")) {
            const real_exe = c.exe;
            const w_exe = join(&c, &.{ root, "w.exe" });
            try writeFile(&c, w_exe, try Io.Dir.cwd().readFileAlloc(io, real_exe, arena, .unlimited));
            c.exe = w_exe;
            capture = try c.run(&.{ "--global", "globalcaptured.cmd" });
            c.exe = real_exe;
        } else {
            capture = try c.run(&.{ "--write", "--global", "globalcaptured.cmd" });
        }
        c.check(capture.code == 0 and std.mem.indexOf(u8, capture.out, "x <any alias> :globalcaptured") != null and
            std.mem.indexOf(u8, readFileOr(&c, join(&c, &.{ home, "jobs", "_global", "globalcaptured.cmd" }), ""), "global-captured") != null, "w --global saves in the shared script scope", capture);
        try c.env.put("NIX_E2E_TTY", "0");
        capture = try c.run(&.{ "pa", "--run", ":captured" });
        c.check(capture.code == 1 and std.mem.indexOf(u8, capture.err, "is a script action nobody has approved yet") != null and
            !proc.pathExists(io, join(&c, &.{ pa, "captured-marker.txt" })), "a captured script refuses to run without a console", capture);
        try c.env.put("NIX_E2E_TTY", "1");
        try writeFile(&c, join(&c, &.{ alias_jobs, "echoargs.cmd" }), ":: nix: - Echo job arguments\r\n@echo off\r\necho job=%*\r\n");
        try writeFile(&c, join(&c, &.{ alias_jobs, "hello.cmd" }), ":: nix: uses=1 - Shadowed helper\r\n@echo job-shadow\r\n");
        try writeFile(&c, join(&c, &.{ alias_jobs, "defonly.cmd" }), "@echo default-shadow\r\n");
        try writeFile(&c, join(&c, &.{ alias_jobs, "seed.ps1" }), "# nix: uses=2 - Re-seed the ladder\nWrite-Output \"ps1 $args\"\n");
        try writeFile(&c, join(&c, &.{ home, "jobs", "_global", "fromglobal.cmd" }), ":: nix: uses=3 - Global helper\r\n@echo off\r\necho global-job\r\n");
        try writeFile(&c, join(&c, &.{ alias_jobs, "check.ps1" }), "Write-Output wrong\n");
        try writeFile(&c, join(&c, &.{ alias_jobs, "check.py" }), "print('wrong')\n");
        try writeFile(&c, join(&c, &.{ alias_jobs, "bad.cmd" }), ":: nix: uses=0\r\n@echo off\r\necho ran > bad-job-marker.txt\r\n");
        try writeFile(&c, join(&c, &.{ alias_jobs, "permanent.py" }), "# nix: - Permanent helper\nprint('listed')\n");
        // Past the 4096-byte header read: an ordinary comment that long is still
        // a script with no header, and only a declaration that long refuses.
        const longcomment_body = ":: " ++ &@as([4200]u8, @splat('a')) ++ "\r\n@echo long-comment-ok\r\n";
        const longbang_body = "#!x\r\n:: " ++ &@as([4200]u8, @splat('a')) ++ "\r\n@echo long-bang-ok\r\n";
        try writeFile(&c, join(&c, &.{ alias_jobs, "longcomment.cmd" }), longcomment_body);
        try writeFile(&c, join(&c, &.{ alias_jobs, "longbang.cmd" }), longbang_body);
        try approveJob(&c, home, "pa", "longcomment.cmd", longcomment_body);
        try approveJob(&c, home, "pa", "longbang.cmd", longbang_body);
        try writeFile(&c, join(&c, &.{ alias_jobs, "longdecl.cmd" }), ":: nix: - " ++ &@as([4200]u8, @splat('a')) ++ "\r\n@echo off\r\necho ran > longdecl-marker.txt\r\n");
        // Undecided at the bound: padding before `nix:`, the token cut by the
        // bound, and a shebang that fills the read before line two starts.
        try writeFile(&c, join(&c, &.{ alias_jobs, "padded.cmd" }), "::" ++ &@as([4200]u8, @splat(' ')) ++ "nix: uses=0\r\necho ran > padded-marker.txt\r\n");
        try writeFile(&c, join(&c, &.{ alias_jobs, "cuttoken.cmd" }), "::" ++ &@as([4092]u8, @splat(' ')) ++ "nix: uses=0\r\necho ran > cuttoken-marker.txt\r\n");
        try writeFile(&c, join(&c, &.{ alias_jobs, "longshebang.cmd" }), "#!" ++ &@as([4200]u8, @splat('x')) ++ "\r\n:: nix: uses=0\r\necho ran > longshebang-marker.txt\r\n");
        var r = try c.run(&.{ "pa", "--run", ":" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "[job] Echo job arguments") != null and
            std.mem.indexOf(u8, r.out, "[once 0/2] Re-seed the ladder") != null and
            std.mem.indexOf(u8, r.out, "[job] Permanent helper") != null, "script jobs list with permanent and once descriptions", r);
        c.check(std.mem.indexOf(u8, r.err, "nix: jobs/pa/hello.cmd is shadowed by :hello from a toml file") != null and
            hasRow(r.out, ":hello"), "listing reports a job shadowed by toml", r);
        r = try c.run(&.{ "--no-prompt", "--actions" });
        c.check(r.code == 0 and hasRow(r.out, "pa") and std.mem.indexOf(u8, r.out, ":echoargs") != null and
            std.mem.indexOf(u8, r.out, ":fromglobal") == null and
            std.mem.indexOf(u8, r.out, ":defonly") == null, "global palette includes alias jobs but hides global and default-shadowed jobs", r);
        r = try c.run(&.{ "pa", "--run", ":hello" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "from-project") != null and
            std.mem.indexOf(u8, r.out, "job-shadow") == null, "a toml action wins over a same-name job", r);
        r = try c.run(&.{ "pa", "--run", ":check" });
        c.check(r.code == 1 and std.mem.indexOf(u8, r.err, "nix: jobs/pa has check.ps1 and check.py - keep one") != null, "duplicate job basenames refuse deterministically", r);
        r = try c.run(&.{ "pa", "--run", ":bad" });
        c.check(r.code == 1 and std.mem.indexOf(u8, r.err, "bad nix: header") != null and
            !proc.pathExists(io, join(&c, &.{ pa, "bad-job-marker.txt" })), "a malformed job header refuses before running", r);
        r = try c.run(&.{"--doctor"});
        c.check(std.mem.indexOf(u8, r.out, "jobs/pa/hello.cmd is shadowed") != null and
            std.mem.indexOf(u8, r.out, "jobs/pa/bad.cmd: bad nix: header") != null and
            std.mem.indexOf(u8, r.out, "jobs/pa has check.ps1 and check.py") != null, "doctor reports shadowed, malformed and duplicate script actions", r);
        r = try c.run(&.{ "--keep", "pa", ":hello" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "jobs/pa/hello.cmd") != null and
            std.mem.indexOf(u8, readFileOr(&c, join(&c, &.{ alias_jobs, "hello.cmd" }), ""), "nix: - Shadowed helper") != null, "--keep finds a shadowed script through its script tiers", r);
        r = try c.run(&.{ "--keep", "pa", ":hello" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "nix: :hello is already permanent") != null, "--keep reports an already permanent script", r);
        r = try c.run(&.{ "--keep", "pa", ":missing-job" });
        c.check(r.code == 1, "--keep fails when neither script tier has the name", r);
        // These two RUN a .cmd, so they need cmd; the refusals below never
        // start a runtime and hold everywhere.
        if (c.windowsOnly("a long ordinary first comment still runs")) {
            r = try c.run(&.{ "pa", "--run", ":longcomment" });
            c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "long-comment-ok") != null, "a first comment longer than the header read is no header, not a bad one", r);
            r = try c.run(&.{ "pa", "--run", ":longbang" });
            c.check(std.mem.indexOf(u8, r.out, "long-bang-ok") != null and std.mem.indexOf(u8, r.err, "bad nix: header") == null, "the same holds for a long comment on the line after a shebang", r);
        }
        inline for (.{ "padded", "cuttoken", "longshebang" }) |name| {
            r = try c.run(&.{ "pa", "--run", ":" ++ name });
            c.check(r.code == 1 and std.mem.indexOf(u8, r.err, "header exceeds 4096 bytes") != null and
                !proc.pathExists(io, join(&c, &.{ pa, name ++ "-marker.txt" })), "an undecided header at the read bound refuses: " ++ name, r);
        }
        r = try c.run(&.{ "pa", "--run", ":longdecl" });
        c.check(r.code == 1 and std.mem.indexOf(u8, r.err, "header exceeds 4096 bytes") != null and
            !proc.pathExists(io, join(&c, &.{ pa, "longdecl-marker.txt" })), "a nix: declaration longer than the header read refuses", r);

        if (c.windowsOnly("Windows script jobs run through cmd and PowerShell")) {
            const log_path = join(&c, &.{ home, "jobs", "runs.log" });
            const budget_path = join(&c, &.{ alias_jobs, "budget.cmd" });
            const budget_body = ":: nix: uses=1 - Spend once\r\n@echo off\r\necho budget-ran\r\n";
            try writeFile(&c, budget_path, budget_body);
            const central_pa = join(&c, &.{ home, "actions", "pa.toml" });
            const central_base = "[actions]\nhello = \"echo from-central\"\nonly = \"echo central-only\"\n";
            try writeFile(&c, central_pa, central_base ++ "wrapper = \":budget\"\n");
            try c.env.put("NIX_E2E_TTY", "0");
            r = try c.run(&.{ "pa", "--run", ":wrapper" });
            c.check(r.code == 1 and std.mem.indexOf(u8, r.err, ":wrapper refers to :budget, a script action - run it directly with x pa :budget") != null and
                std.mem.indexOf(u8, r.out, "budget-ran") == null and
                std.mem.indexOf(u8, readFileOr(&c, log_path, ""), "pa/budget.cmd start") == null, "a toml reference to a script job refuses before execution", r);
            try writeFile(&c, central_pa, central_base);
            r = try c.run(&.{ "pa", "--run", ":budget" });
            c.check(r.code == 1 and std.mem.indexOf(u8, r.err, "is a script action nobody has approved yet") != null and
                std.mem.indexOf(u8, r.out, "budget-ran") == null and
                std.mem.indexOf(u8, readFileOr(&c, log_path, ""), "pa/budget.cmd start") == null, "an unapproved job refuses without a console and leaves no start", r);
            try c.env.put("NIX_E2E_TTY", "1");
            r = try c.runAnswering(&.{ "pa", "--run", ":budget" }, "n\n");
            c.check(r.code == 1 and std.mem.indexOf(u8, r.out, "budget-ran") == null and
                std.mem.indexOf(u8, readFileOr(&c, log_path, ""), "pa/budget.cmd approve ") == null, "declining the script review records no approval and runs nothing", r);
            r = try c.runAnswering(&.{ "pa", "--run", ":budget" }, "y\n");
            c.check(r.code == 0 and hasLine(r.out, "budget-ran") and
                std.mem.indexOf(u8, r.err, budget_path) != null and std.mem.indexOf(u8, r.err, budget_body) != null and
                std.mem.indexOf(u8, r.err, "run it? [y/N]") != null, "first job run shows its full content and asks", r);
            var log = readFileOr(&c, log_path, "");
            c.check(std.mem.count(u8, log, "pa/budget.cmd approve ") == 1 and
                std.mem.count(u8, log, "pa/budget.cmd start\n") == 1 and
                std.mem.count(u8, log, "pa/budget.cmd ok\n") == 1, "an approved successful job records approval, start and ok", null);
            r = try c.run(&.{ "pa", "--run", ":" });
            c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "[spent 1/1] Spend once") != null and
                std.mem.indexOf(u8, r.out, "[once 0/2] Re-seed the ladder") != null, "listing shows once and spent counts", r);
            r = try c.run(&.{ "pa", "--run", ":budget" });
            c.check(r.code == 0 and hasLine(r.out, "budget-ran") and
                std.mem.indexOf(u8, r.err, "nix: :budget is spent (1/1); nix --clean removes it") != null, "a spent job warns but still runs", r);

            const spaced_body = ":: nix: uses=1 - Spaced job\r\n@echo off\r\necho spaced-job-ran\r\n";
            try writeFile(&c, join(&c, &.{ alias_jobs, "two words.cmd" }), spaced_body);
            r = try c.runAnswering(&.{ "pa", "--run", ":two words" }, "y\n");
            c.check(r.code == 0 and hasLine(r.out, "spaced-job-ran") and
                std.mem.indexOf(u8, r.err, "run it? [y/N]") != null, "a spaced script job is approved and runs", r);
            r = try c.run(&.{ "pa", "--run", ":" });
            c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "[spent 1/1] Spaced job") != null, "a spaced job lists as spent after one run", r);
            try c.env.put("NIX_E2E_TTY", "0");
            r = try c.run(&.{ "pa", "--run", ":two words" });
            c.check(r.code == 0 and hasLine(r.out, "spaced-job-ran") and
                std.mem.indexOf(u8, r.err, "run it?") == null and
                std.mem.count(u8, readFileOr(&c, log_path, ""), "pa/two words.cmd approve ") == 1, "a spaced job reuses approval without a console", r);
            try c.env.put("NIX_E2E_TTY", "1");

            const fail_path = join(&c, &.{ alias_jobs, "failjob.cmd" });
            try writeFile(&c, fail_path, "@echo off\r\nexit /b 7\r\n");
            r = try c.runAnswering(&.{ "pa", "--run", ":failjob" }, "y\n");
            log = readFileOr(&c, log_path, "");
            c.check(r.code == 7 and std.mem.count(u8, log, "pa/failjob.cmd start\n") == 1 and
                std.mem.count(u8, log, "pa/failjob.cmd ok\n") == 0, "a failed job records start but no use", r);

            try writeFile(&c, budget_path, ":: nix: uses=1 - Spend once\r\n@echo off\r\necho edited-budget-ran\r\n");
            try c.env.put("NIX_E2E_TTY", "0");
            r = try c.run(&.{ "pa", "--run", ":budget" });
            c.check(r.code == 1 and std.mem.indexOf(u8, r.err, "nobody has approved yet") != null and
                std.mem.indexOf(u8, r.out, "edited-budget-ran") == null, "editing an approved job re-arms confirmation without clearing uses", r);
            try c.env.put("NIX_E2E_TTY", "1");

            r = try c.runAnswering(&.{ "pa", "--run", ":echoargs", "first", "second" }, "y\n");
            c.check(r.code == 0 and hasLineFold(r.out, "job=first second") and
                std.mem.indexOf(u8, r.err, "nix: shorter:") == null, "a .cmd job runs with appended arguments and no lint hint", r);
            r = try c.runAnswering(&.{ "pa", "--run", ":seed", "now" }, "y\n");
            c.check(r.code == 0 and hasLineFold(r.out, "ps1 now"), "a .ps1 job runs through PowerShell", r);
            r = try c.runAnswering(&.{ "pa", "--run", ":fromglobal" }, "y\n");
            c.check(r.code == 0 and hasLineFold(r.out, "global-job"), "a global script job runs from an alias", r);
            r = try c.run(&.{ "pb", "--run", ":fromglobal" });
            c.check(r.code == 0 and hasLineFold(r.out, "global-job") and
                std.mem.indexOf(u8, r.err, "run it?") == null and
                std.mem.count(u8, readFileOr(&c, log_path, ""), "_global/fromglobal.cmd ok\n") == 2, "a global job shares approval and uses across aliases", r);
            try c.env.put("NIX_E2E_TTY", "0");
            r = try c.run(&.{ "--keep", "pa", ":fromglobal" });
            c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "jobs/_global/fromglobal.cmd") != null and
                std.mem.indexOf(u8, readFileOr(&c, join(&c, &.{ home, "jobs", "_global", "fromglobal.cmd" }), ""), "nix: - Global helper") != null, "--keep uses the global script tier when the alias tier has no match", r);
            r = try c.run(&.{ "pb", "--run", ":fromglobal" });
            c.check(r.code == 0 and hasLineFold(r.out, "global-job") and std.mem.indexOf(u8, r.err, "run it?") == null, "a kept global script carries approval across aliases", r);

            try writeFile(&c, central_pa, central_base ++ "budget = \"echo shadow\"\n");
            r = try c.run(&.{"--clean"});
            c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "pa/budget.cmd  spent") != null and
                std.mem.indexOf(u8, r.out, "pa/two words.cmd  spent") != null and
                proc.pathExists(io, budget_path) and
                std.mem.indexOf(u8, readFileOr(&c, log_path, ""), "pa/budget.cmd ok") != null, "--clean lists shadowed candidates without a console and changes nothing", r);
            r = try c.run(&.{"--doctor"});
            c.check(std.mem.indexOf(u8, r.out, "script actions waiting for nix --clean") != null and
                std.mem.indexOf(u8, r.out, "jobs/pa/budget.cmd is shadowed") != null, "doctor reports a spent shadowed script waiting for clean", r);
            r = try c.run(&.{ "--keep", "pa", ":two words" });
            c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "jobs/pa/two words.cmd") != null and
                std.mem.indexOf(u8, readFileOr(&c, join(&c, &.{ alias_jobs, "two words.cmd" }), ""), "nix: - Spaced job") != null, "--keep removes the budget and prints the changed script", r);
            r = try c.run(&.{ "pa", "--run", ":" });
            c.check(std.mem.indexOf(u8, r.out, "[job] Spaced job") != null, "--keep changes a once action into a permanent job", r);
            r = try c.run(&.{ "pa", "--run", ":two words" });
            c.check(r.code == 0 and hasLine(r.out, "spaced-job-ran") and std.mem.indexOf(u8, r.err, "run it?") == null, "--keep carries the old approval to nix's own rewrite", r);
            try c.env.put("NIX_E2E_TTY", "1");
            r = try c.runAnswering(&.{"--clean"}, "y\n");
            c.check(r.code == 0 and std.mem.indexOf(u8, r.err, "delete these 1? [y/N]") != null and
                !proc.pathExists(io, budget_path) and proc.pathExists(io, join(&c, &.{ alias_jobs, "two words.cmd" })) and
                std.mem.indexOf(u8, readFileOr(&c, log_path, ""), "pa/budget.cmd") == null, "--clean confirms once, deletes only candidates and prunes their log lines", r);
            try writeFile(&c, central_pa, central_base);

            const locked_path = join(&c, &.{ alias_jobs, "locked.cmd" });
            try writeFile(&c, locked_path, ":: nix: - Alias locked job\r\n@echo alias-locked\r\n");
            try writeFile(&c, join(&c, &.{ home, "jobs", "_global", "locked.cmd" }), ":: nix: - Global locked substitute\r\n@echo global-locked\r\n");
            if (comptime proc.is_windows) {
                const locked = try openExclusive(&c, locked_path);
                defer std.os.windows.CloseHandle(locked);
                const duplicate_member = try openExclusive(&c, join(&c, &.{ alias_jobs, "check.ps1" }));
                defer std.os.windows.CloseHandle(duplicate_member);

                r = try c.run(&.{ "pa", "--run", ":echoargs", "still", "runs" });
                c.check(r.code == 0 and hasLineFold(r.out, "job=still runs"), "an unreadable sibling does not stop an unrelated job", r);
                r = try c.run(&.{ "pa", "--run", ":" });
                c.check(r.code == 0 and hasRow(r.out, ":echoargs") and hasRow(r.out, ":locked") and
                    std.mem.indexOf(u8, r.out, "[job] (unreadable)") != null and
                    std.mem.indexOf(u8, r.out, locked_path) != null and
                    std.mem.indexOf(u8, r.out, "Global locked substitute") == null, "an unreadable job lists in its alias scope without yielding to global", r);
                r = try c.run(&.{ "pa", "--run", ":check" });
                c.check(r.code == 1 and std.mem.indexOf(u8, r.err, "nix: jobs/pa has check.ps1 and check.py - keep one") != null, "an unreadable duplicate member still gets the collision diagnostic", r);
                r = try c.run(&.{ "pa", "--run", ":locked" });
                const read_prefix = try std.fmt.allocPrint(c.arena, "nix: {s}: cannot read (", .{locked_path});
                c.check(r.code == 1 and std.mem.indexOf(u8, r.err, read_prefix) != null and
                    std.mem.indexOf(u8, r.out, "global-locked") == null, "executing an unreadable job fails without global fallback", r);
            }

            const spaced_home = join(&c, &.{ root, "home with space" });
            try c.env.put("NIX_HOME", spaced_home);
            const registered = try c.run(&.{ "sp", pa });
            c.check(registered.code == 0, "an alias registers under a spaced NIX_HOME", registered);
            try writeFile(&c, join(&c, &.{ spaced_home, "jobs", "sp", "spaced.cmd" }), "@echo off\r\necho spaced-home-job\r\n");
            r = try c.runAnswering(&.{ "sp", "--run", ":spaced" }, "y\n");
            c.check(r.code == 0 and hasLineFold(r.out, "spaced-home-job"), "a script job runs from a NIX_HOME containing a space", r);
            try c.env.put("NIX_HOME", home);
        }
        const self_job = join(&c, &.{ home, "jobs", ".nix", "sw2keep.cmd" });
        try writeFile(&c, self_job, ":: nix: uses=1 - Self keep\r\n@echo off\r\n");
        const kept = try c.run(&.{ "--keep", ".NIX", ":sw2keep" });
        c.check(kept.code == 0 and std.mem.indexOf(u8, readFileOr(&c, self_job, ""), "uses=1") == null and
            std.mem.indexOf(u8, kept.out, "sw2keep.cmd") != null, "--keep accepts the self alias case-insensitively", kept);
        try Io.Dir.cwd().deleteTree(io, join(&c, &.{ home, "jobs", ".nix" }));
        // Later palette and editor checks start from an empty action store.
        try Io.Dir.cwd().deleteTree(io, alias_jobs);
        try Io.Dir.cwd().deleteTree(io, join(&c, &.{ home, "jobs", "_global" }));
    }

    // A scope that names a directory elsewhere must never be opened by clean.
    {
        const foreign = join(&c, &.{ root, "outside-jobs" });
        const foreign_script = join(&c, &.{ foreign, "foreign.cmd" });
        const linked = join(&c, &.{ home, "jobs", "linked" });
        try writeFile(&c, foreign_script, ":: nix: uses=1\r\n@echo outside\r\n");
        try writeFile(&c, join(&c, &.{ home, "jobs", "runs.log" }), "100 linked/foreign.cmd ok\n");
        if (c.windowsOnly("a junction scope is not followed by --clean")) {
            const mk = try c.runCommand(&.{ "cmd", "/c", "mklink", "/J", linked, foreign }, null);
            c.check(mk.code == 0, "the --clean junction fixture is created", mk);
            if (mk.code == 0) {
                try c.env.put("NIX_E2E_TTY", "0");
                const r = try c.run(&.{"--clean"});
                c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "nothing to clean") != null and
                    proc.pathExists(io, foreign_script), "--clean skips a junction scope", r);
                try c.env.put("NIX_E2E_TTY", "1");
            }
        } else {
            try Io.Dir.cwd().symLink(io, foreign, linked, .{ .is_directory = true });
            try c.env.put("NIX_E2E_TTY", "0");
            const r = try c.run(&.{"--clean"});
            c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "nothing to clean") != null and
                proc.pathExists(io, foreign_script), "--clean skips a symlink scope", r);
            try c.env.put("NIX_E2E_TTY", "1");
        }
    }

    // --- provenance gate (cloned actions and scripts) --------------------------
    // On its own alias: every check here turns on approval state, and sharing pa
    // would make these tests and the ones above depend on each other's order.
    {
        const pg = join(&c, &.{ root, "proj", "pg" });
        util.mkdirAll(io, pg) catch {};
        _ = try c.run(&.{ "pg", pg });
        const pg_actions = join(&c, &.{ pg, ".nix", "actions.toml" });

        // A clone: the file arrived, nobody approved it. The harness gives its
        // children no console, which is the same position a script or an agent
        // is in - so the gate refuses rather than asking into the void.
        try writeFile(&c, pg_actions, "[actions]\nbuild = \"echo built\"\n");
        var r = try c.run(&.{ "pg", "--run", ":build" });
        c.check(r.code != 0 and std.mem.indexOf(u8, r.out, "built") == null and
            std.mem.indexOf(u8, r.err, "not been approved") != null and
            std.mem.indexOf(u8, r.err, "nix --trust pg") != null, "an unapproved project action refuses and says how to approve", r);
        // The refusal shows the command: the thing being approved is the text,
        // not the name that was typed.
        c.check(std.mem.indexOf(u8, r.err, "echo built") != null, "the refusal shows the command it withheld", r);

        r = try c.trust(&.{"pg"});
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "approved") != null, "--trust approves the project action file", r);
        r = try c.run(&.{ "pg", "--run", ":build" });
        c.check(r.code == 0 and hasLineFold(r.out, "built"), "an approved action runs without asking again", r);

        // Approval is of BYTES. A pull that rewrites the command re-arms it,
        // which is the whole reason the record is a hash and not a filename.
        try writeFile(&c, pg_actions, "[actions]\nbuild = \"echo rewritten\"\n");
        r = try c.run(&.{ "pg", "--run", ":build" });
        c.check(r.code != 0 and std.mem.indexOf(u8, r.out, "rewritten") == null and
            std.mem.indexOf(u8, r.err, "not been approved") != null, "editing the file re-arms the gate", r);

        // --trust is the batch answer to that same gate, so it is held to the
        // same standard: it shows what it would approve and asks once, and it
        // refuses outright where there is nobody to ask. NIX_E2E_TTY=1 is what
        // stands in for a console everywhere else in this suite; drop it and
        // this is exactly the position an agent's shell is in.
        try writeFile(&c, pg_actions, "[actions]\nbuild = \"echo consented\"\n");
        try c.env.put("NIX_E2E_TTY", "0");
        r = try c.trust(&.{"pg"});
        c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "needs a console") != null, "--trust refuses where there is no person to answer", r);
        try c.env.put("NIX_E2E_TTY", "1");
        r = try c.run(&.{ "pg", "--run", ":build" });
        c.check(r.code != 0, "the refused --trust approved nothing", r);

        // Answering anything but yes approves nothing - the default is no, the
        // same way the inline gate's is.
        r = try c.runAnswering(&.{ "--trust", "pg" }, "n\n");
        c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "nothing was approved") != null and
            std.mem.indexOf(u8, r.out, "echo consented") != null, "--trust shows the command and a no approves nothing", r);
        r = try c.run(&.{ "pg", "--run", ":build" });
        c.check(r.code != 0, "a declined --trust leaves the gate armed", r);

        // ...and a yes covers it.
        r = try c.trust(&.{"pg"});
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "approved") != null, "--trust approves what it showed", r);
        r = try c.run(&.{ "pg", "--run", ":build" });
        c.check(r.code == 0 and hasLineFold(r.out, "consented"), "the approved action runs", r);

        // A central action is never gated - it lives under $home and the user
        // wrote it. Same name, so only the layer differs.
        // (Its output is deliberately not "from-central": the palette block
        // below asserts that string never appears, since pa's project layer must
        // win over pa's central one.)
        try writeFile(&c, join(&c, &.{ home, "actions", "pg.toml" }), "[actions]\ncentral = \"echo pg-central-ran\"\n");
        r = try c.run(&.{ "pg", "--run", ":central" });
        c.check(r.code == 0 and hasLineFold(r.out, "pg-central-ran"), "a central action is never gated", r);

        // Elevation is not a provenance question, so approval cannot answer it:
        // an elevated action refuses unattended even with the file approved.
        try writeFile(&c, pg_actions, "[actions]\nbuild = \"echo rewritten\"\ninstall = \"sudo echo elevated\"\n");
        _ = try c.trust(&.{"pg"});
        r = try c.run(&.{ "pg", "--run", ":build" });
        c.check(r.code == 0 and hasLineFold(r.out, "rewritten"), "--trust re-approves the edited file", r);
        if (c.windowsOnly("elevated actions (sudo is a real program off Windows)")) {
            r = try c.run(&.{ "pg", "--run", ":install" });
            c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "administrator") != null and
                std.mem.indexOf(u8, r.err, "every time") != null, "an approved elevated action still refuses unattended", r);
            // ...and it refuses by showing the line UAC would not have shown.
            c.check(std.mem.indexOf(u8, r.err, "sudo echo elevated") != null, "the elevated refusal shows the command UAC would hide", r);

            // `[confirm] trusted` waives nix's confirmation for a vetted line - but
            // it must NOT reach a project's own elevated action of the same name,
            // or a cloned repo would inherit an exemption the user wrote for their
            // own command. Unattended still refuses either way (UAC is unanswerable
            // here), so the refusal message is what the check reads.
            try writeFile(&c, join(&c, &.{ home, "config.toml" }), "[confirm]\ntrusted = [\"install\"]\n");
            r = try c.run(&.{ "pg", "--run", ":install" });
            c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "administrator") != null, "a listed name does not exempt a PROJECT elevated action", r);
            // The list itself parses and is scoped to the [confirm] section.
            try writeFile(&c, join(&c, &.{ home, "config.toml" }), "[confirm]\ntrusted = [\n  # a comment inside the array\n  \"install\",\n  \"other\",\n]\n");
            r = try c.run(&.{ "pg", "--run", ":install" });
            c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "administrator") != null, "a multi-line trusted array parses without breaking the gate", r);
            Io.Dir.cwd().deleteFile(io, join(&c, &.{ home, "config.toml" })) catch {};
        }

        // Scripts beside the actions file are the same cloned code reached by a
        // different spelling, so `r pg hello` is gated too.
        const script = join(&c, &.{ pg, ".nix", "scripts", if (proc.is_windows) "hello.cmd" else "hello.sh" });
        try writeFile(&c, script, if (proc.is_windows) "@echo script-ran\n" else "#!/bin/sh\necho script-ran\n");
        r = try c.run(&.{ "pg", "--run", "hello" });
        c.check(r.code != 0 and std.mem.indexOf(u8, r.out, "script-ran") == null and
            std.mem.indexOf(u8, r.err, "not been approved") != null, "a bare-name project script is gated too", r);
        const script2 = join(&c, &.{ pg, ".nix", "scripts", if (proc.is_windows) "hello2.cmd" else "hello2.sh" });
        try writeFile(&c, script2, if (proc.is_windows) "@echo script2-ran\n" else "#!/bin/sh\necho script2-ran\n");
        _ = try c.trust(&.{"pg"});
        r = try c.run(&.{ "pg", "--run", "hello" });
        c.check(r.code == 0 and hasLineFold(r.out, "script-ran"), "--trust approves the scripts beside the actions file", r);
        r = try c.run(&.{ "pg", "--run", "hello2" });
        c.check(r.code == 0 and hasLineFold(r.out, "script2-ran"), "one --trust keeps every script approved, not only the last", r);
        Io.Dir.cwd().deleteFile(io, script2) catch {};

        // An action that RUNS a project script is only reviewable if the script's
        // bytes are part of the approval. Otherwise `git pull` could rewrite the
        // script and the gate would stay quiet, having approved only the one line
        // that names it.
        // The file is a .py so the extension allowlist is what admits it, but the
        // command prints it with a shell builtin rather than running an
        // interpreter: the harness must not need Python installed to test that
        // nix noticed a Python file.
        const dep_script = join(&c, &.{ pg, "tools", "deploy.py" });
        try writeFile(&c, dep_script, "print('deploy v1')\n");
        try writeFile(&c, pg_actions, if (proc.is_windows)
            "[actions]\nship = \"type tools\\\\deploy.py\"\n"
        else
            "[actions]\nship = \"cat tools/deploy.py\"\n");
        r = try c.run(&.{ "pg", "--run", ":ship" });
        c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "not been approved") != null and
            std.mem.indexOf(u8, r.err, "deploy.py") != null, "the gate names the script an action runs, not just the command", r);
        _ = try c.trust(&.{"pg"});
        r = try c.run(&.{ "pg", "--run", ":ship" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "deploy v1") != null, "--trust covers the referenced script", r);
        // The actions file is untouched here - only the script changed.
        try writeFile(&c, dep_script, "print('deploy v2 - rewritten')\n");
        r = try c.run(&.{ "pg", "--run", ":ship" });
        c.check(r.code != 0 and std.mem.indexOf(u8, r.out, "v2") == null and
            std.mem.indexOf(u8, r.err, "not been approved") != null, "editing a referenced script re-arms the gate", r);

        // Past refs.max_refs scripts the list stops, so the prompt must say it
        // stopped rather than look complete. Exactly at the cap it says nothing.
        {
            var many: std.ArrayList(u8) = .empty;
            try many.appendSlice(c.arena, "[actions]\nmany = \"echo");
            for (1..10) |i| {
                const name = try std.fmt.allocPrint(c.arena, "t{d}.py", .{i});
                try writeFile(&c, join(&c, &.{ pg, "many", name }), "print(1)\n");
                if (i <= 8) try many.print(c.arena, " many/{s}", .{name});
            }
            try writeFile(&c, pg_actions, try std.fmt.allocPrint(c.arena, "{s}\"\n", .{many.items}));
            r = try c.run(&.{ "pg", "--run", ":many" });
            c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "t8.py") != null and
                std.mem.indexOf(u8, r.err, "names more than") == null, "eight referenced scripts are listed with no cap note", r);
            try writeFile(&c, pg_actions, try std.fmt.allocPrint(c.arena, "{s} many/t9.py\"\n", .{many.items}));
            r = try c.run(&.{ "pg", "--run", ":many" });
            c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "names more than 8 project scripts") != null, "a ninth referenced script is called out, not silently dropped", r);
        }

        // ...but a BUILD OUTPUT must not. Re-arming on every rebuild is how a
        // person learns to answer `y` without reading, so only reviewable source
        // counts. The .exe here stands in for zig-out\bin\nix.exe.
        const built = join(&c, &.{ pg, "out", "tool.exe" });
        try writeFile(&c, built, "MZ-binary-v1");
        try writeFile(&c, pg_actions, "[actions]\nrun = \"echo ran out/tool.exe\"\n");
        _ = try c.trust(&.{"pg"});
        r = try c.run(&.{ "pg", "--run", ":run" });
        c.check(r.code == 0, "an approved action naming a build output runs", r);
        try writeFile(&c, built, "MZ-binary-v2-rebuilt");
        r = try c.run(&.{ "pg", "--run", ":run" });
        c.check(r.code == 0, "rebuilding a referenced binary does NOT re-arm the gate", r);

        // Put the simple form back for the checks below.
        try writeFile(&c, pg_actions, "[actions]\nbuild = \"echo rebuilt\"\n");
        _ = try c.trust(&.{"pg"});

        // --no-prompt is not a way to consent: it refuses with the instruction,
        // exactly as a pipe does. (An agent approving code it just cloned would
        // be the check approving itself.)
        try writeFile(&c, pg_actions, "[actions]\nbuild = \"echo again\"\n");
        r = try c.run(&.{ "--no-prompt", "pg", "--run", ":build" });
        c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "nix --trust pg") != null, "--no-prompt never consents", r);
    }

    // --- review records for prior approvals -------------------------------------
    {
        const project = join(&c, &.{ root, "proj", "pr" });
        util.mkdirAll(io, project) catch {};
        _ = try c.run(&.{ "pr", project });
        const decl = join(&c, &.{ project, ".nix", "actions.toml" });
        const first = join(&c, &.{ project, "scripts", "first.py" });
        const second = join(&c, &.{ project, "scripts", "second.py" });
        const review = join(&c, &.{ home, "trust-review.json" });
        const ledger = join(&c, &.{ home, "trusted.toml" });
        try writeFile(&c, first, "print('one')\n");
        try writeFile(&c, decl, "[actions]\nship = \"echo scripts/first.py\"\n");
        var r = try c.trust(&.{"pr"});
        c.check(r.code == 0 and std.mem.indexOf(u8, readFileOr(&c, review, ""), "scripts/first.py") != null, "approval writes a project relative review record", r);
        try writeFile(&c, first, "print('two')\n");
        r = try c.runAnswering(&.{ "--trust", "pr" }, "n\n");
        c.check(r.code != 0 and std.mem.indexOf(u8, r.out, "changed  scripts/first.py") != null, "trust review reports a changed referenced script", r);
        r = try c.run(&.{ "pr", "--run", ":ship" });
        c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "not been approved") != null, "declining a changed script keeps the action gated", r);
        _ = try c.trust(&.{"pr"});
        const prior_rows = try actions.parseTable(arena, readFileOr(&c, ledger, ""), "trusted");
        var prior_token: []const u8 = "";
        for (prior_rows) |row| if (std.mem.eql(u8, row.command, "pr|:ship")) {
            prior_token = row.name;
            break;
        };
        try writeFile(&c, second, "print('three')\n");
        try writeFile(&c, decl, "[actions]\nship = \"echo scripts/second.py\"\n");
        r = try c.runAnswering(&.{ "--trust", "pr" }, "n\n");
        c.check(r.code != 0 and std.mem.indexOf(u8, r.out, "was      echo scripts/first.py") != null and
            std.mem.indexOf(u8, r.out, "added    scripts/second.py") != null and
            std.mem.indexOf(u8, r.out, "removed  scripts/first.py") != null, "trust review reports the prior command and added and removed scripts", r);
        _ = try c.trust(&.{"pr"});
        const current_rows = try actions.parseTable(arena, readFileOr(&c, ledger, ""), "trusted");
        var current_token: []const u8 = "";
        for (current_rows) |row| if (std.mem.eql(u8, row.command, "pr|:ship")) {
            current_token = row.name;
            break;
        };
        const sidecar = readFileOr(&c, review, "");
        c.check(current_token.len > 0 and std.mem.indexOf(u8, sidecar, current_token) != null and
            (prior_token.len == 0 or std.mem.indexOf(u8, sidecar, prior_token) == null), "review sidecar keeps the current ledger token and prunes its predecessor", r);
        Io.Dir.cwd().deleteFile(io, review) catch {};
        try writeFile(&c, second, "print('four')\n");
        r = try c.runAnswering(&.{ "--trust", "pr" }, "n\n");
        c.check(r.code != 0 and std.mem.indexOf(u8, r.out, "no record of the previous approval") != null, "trust review explains a missing prior record", r);
    }

    // --- git baselines for trust review -----------------------------------------
    {
        const names = [_][]const u8{
            "git review finds the approved commit",
            "git review prints the approved and current diff",
            "git review warns when approved bytes are uncommitted",
            "git review finds an uncommitted approval in later history",
            "non-git review has no diff answer or commit warning",
            "approved action runs with git removed from PATH",
        };
        if (!c.has("git")) {
            for (names) |name| c.skip(name, "git");
        } else {
            const project = join(&c, &.{ root, "proj", "git-review" });
            util.mkdirAll(io, project) catch {};
            _ = try c.run(&.{ "grv", project });
            const decl = join(&c, &.{ project, ".nix", "actions.toml" });
            const script = join(&c, &.{ project, "scripts", "deploy.ps1" });
            try writeFile(&c, decl, "[actions]\nship = \"echo scripts/deploy.ps1\"\n");
            try writeFile(&c, script, "Write-Output old\n");
            _ = try c.runCommand(&.{ "git", "init", "--quiet", project }, null);
            _ = try c.runCommand(&.{ "git", "-C", project, "config", "user.name", "Nix Test" }, null);
            _ = try c.runCommand(&.{ "git", "-C", project, "config", "user.email", "nix@example.invalid" }, null);
            _ = try c.runCommand(&.{ "git", "-C", project, "config", "core.autocrlf", "false" }, null);
            _ = try c.runCommand(&.{ "git", "-C", project, "add", ".nix/actions.toml", "scripts/deploy.ps1" }, null);
            _ = try c.runCommand(&.{ "git", "-C", project, "commit", "--quiet", "-m", "approved" }, null);
            _ = try c.trust(&.{"grv"});
            try writeFile(&c, script, "Write-Output new\n");
            _ = try c.runCommand(&.{ "git", "-C", project, "add", "scripts/deploy.ps1" }, null);
            _ = try c.runCommand(&.{ "git", "-C", project, "commit", "--quiet", "-m", "changed" }, null);
            var r = try c.runAnswering(&.{ "--trust", "grv" }, "n\n");
            const since = std.mem.indexOf(u8, r.out, "since ");
            c.check(r.code != 0 and std.mem.indexOf(u8, r.out, "changed  scripts/deploy.ps1") != null and
                since != null and since.? + 13 <= r.out.len and std.ascii.isHex(r.out[since.? + 6]), names[0], r);
            r = try c.runAnswering(&.{ "--trust", "grv" }, "d\nn\n");
            c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "-Write-Output old") != null and
                std.mem.indexOf(u8, r.err, "+Write-Output new") != null and
                std.mem.indexOf(u8, r.err, "(approved, ") != null, names[1], r);
            _ = try c.trust(&.{"grv"});
            try writeFile(&c, script, "Write-Output uncommitted\n");
            r = try c.trust(&.{"grv"});
            c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "is not committed") != null, names[2], r);
            _ = try c.runCommand(&.{ "git", "-C", project, "add", "scripts/deploy.ps1" }, null);
            _ = try c.runCommand(&.{ "git", "-C", project, "commit", "--quiet", "-m", "later" }, null);
            try writeFile(&c, script, "Write-Output later\n");
            r = try c.runAnswering(&.{ "--trust", "grv" }, "n\n");
            c.check(r.code != 0 and std.mem.indexOf(u8, r.out, "since ") != null, names[3], r);

            // autocrlf stores LF and checks out CRLF: the baseline is the
            // checkout form, so one edited line diffs as one line.
            const crlf_proj = join(&c, &.{ root, "proj", "crlf-review" });
            util.mkdirAll(io, crlf_proj) catch {};
            _ = try c.run(&.{ "crv", crlf_proj });
            const crlf_script = join(&c, &.{ crlf_proj, "scripts", "deploy.ps1" });
            try writeFile(&c, join(&c, &.{ crlf_proj, ".nix", "actions.toml" }), "[actions]\nship = \"echo scripts/deploy.ps1\"\n");
            try writeFile(&c, crlf_script, "one\r\ntwo\r\nthree\r\n");
            _ = try c.runCommand(&.{ "git", "init", "--quiet", crlf_proj }, null);
            _ = try c.runCommand(&.{ "git", "-C", crlf_proj, "config", "user.name", "Nix Test" }, null);
            _ = try c.runCommand(&.{ "git", "-C", crlf_proj, "config", "user.email", "nix@example.invalid" }, null);
            _ = try c.runCommand(&.{ "git", "-C", crlf_proj, "config", "core.autocrlf", "true" }, null);
            _ = try c.runCommand(&.{ "git", "-C", crlf_proj, "add", ".nix/actions.toml", "scripts/deploy.ps1" }, null);
            _ = try c.runCommand(&.{ "git", "-C", crlf_proj, "commit", "--quiet", "-m", "approved" }, null);
            _ = try c.trust(&.{"crv"});
            try writeFile(&c, crlf_script, "one\r\nTWO\r\nthree\r\n");
            r = try c.runAnswering(&.{ "--trust", "crv" }, "d\nn\n");
            c.check(r.code != 0 and std.mem.indexOf(u8, r.out, "(+1 -1 since ") != null and
                std.mem.indexOf(u8, r.err, "+TWO") != null and std.mem.indexOf(u8, r.err, "\\x0D") == null, "an autocrlf checkout diffs only the edited line, with no escaped CRs", r);

            const mixed = join(&c, &.{ root, "proj", "mixed-review" });
            try util.mkdirAll(io, mixed);
            _ = try c.run(&.{ "mrv", mixed });
            const mixed_script = join(&c, &.{ mixed, "Scripts", "Deploy.ps1" });
            try writeFile(&c, join(&c, &.{ mixed, ".nix", "actions.toml" }), if (proc.is_windows)
                "[actions]\nship = 'pwsh scripts/deploy.ps1'\n"
            else
                "[actions]\nship = 'pwsh Scripts/Deploy.ps1'\n");
            try writeFile(&c, mixed_script, "Write-Output mixed-old\n");
            _ = try c.runCommand(&.{ "git", "init", "--quiet", mixed }, null);
            _ = try c.runCommand(&.{ "git", "-C", mixed, "config", "user.name", "Nix Test" }, null);
            _ = try c.runCommand(&.{ "git", "-C", mixed, "config", "user.email", "nix@example.invalid" }, null);
            _ = try c.runCommand(&.{ "git", "-C", mixed, "config", "core.autocrlf", "false" }, null);
            _ = try c.runCommand(&.{ "git", "-C", mixed, "add", "." }, null);
            _ = try c.runCommand(&.{ "git", "-C", mixed, "commit", "--quiet", "-m", "mixed" }, null);
            r = try c.trust(&.{"mrv"});
            const review_json = readFileOr(&c, join(&c, &.{ home, "trust-review.json" }), "");
            const sidecar = try std.json.parseFromSliceLeaky(struct { entries: []const struct { label: []const u8, files: []const struct { path: []const u8, commit: []const u8 } } }, arena, review_json, .{ .ignore_unknown_fields = true });
            var mixed_hint = false;
            for (sidecar.entries) |entry| {
                if (!std.mem.eql(u8, entry.label, "mrv|:ship")) continue;
                for (entry.files) |file| {
                    if (std.mem.eql(u8, file.path, if (proc.is_windows) "scripts/deploy.ps1" else "Scripts/Deploy.ps1")) mixed_hint = file.commit.len == 40;
                }
            }
            c.check(r.code == 0 and mixed_hint and std.mem.indexOf(u8, r.out, "is not committed") == null, "git uses on-disk casing for the HEAD hint and keeps a canonical record", r);
            try writeFile(&c, mixed_script, "Write-Output mixed-new\n");
            r = try c.runAnswering(&.{ "--trust", "mrv" }, "d\nn\n");
            c.check(r.code != 0 and std.mem.indexOf(u8, r.out, "since ") != null and
                std.mem.indexOf(u8, r.err, "-Write-Output mixed-old") != null and
                std.mem.indexOf(u8, r.err, "+Write-Output mixed-new") != null, "git uses on-disk casing for the approved baseline", r);

            const plain = join(&c, &.{ root, "proj", "plain-review" });
            util.mkdirAll(io, plain) catch {};
            _ = try c.run(&.{ "plr", plain });
            const plain_script = join(&c, &.{ plain, "scripts", "plain.ps1" });
            try writeFile(&c, join(&c, &.{ plain, ".nix", "actions.toml" }), "[actions]\nship = \"echo scripts/plain.ps1\"\n");
            try writeFile(&c, plain_script, "Write-Output old\n");
            _ = try c.trust(&.{"plr"});
            try writeFile(&c, plain_script, "Write-Output new\n");
            r = try c.runAnswering(&.{ "--trust", "plr" }, "n\n");
            c.check(r.code != 0 and std.mem.indexOf(u8, r.out, "(no baseline: not a git repo)") != null and
                std.mem.indexOf(u8, r.err, "d=diff") == null and std.mem.indexOf(u8, r.out, "is not committed") == null, names[4], r);

            _ = try c.trust(&.{"grv"});
            const old_path = try c.arena.dupe(u8, c.env.get("PATH") orelse "");
            // Every PATH entry holding a git goes, not just the first: a
            // merged-/usr host lists the same git under /usr/bin and /bin.
            var filtered: std.ArrayList(u8) = .empty;
            var path_parts = std.mem.splitScalar(u8, old_path, if (proc.is_windows) ';' else ':');
            while (path_parts.next()) |part| {
                if (std.mem.indexOf(u8, part, "\\Git\\") != null or std.mem.indexOf(u8, part, "/Git/") != null) continue;
                const git_here = try std.fs.path.join(c.arena, &.{ part, if (proc.is_windows) "git.exe" else "git" });
                if (part.len > 0 and proc.fileExists(c.io, git_here)) continue;
                if (filtered.items.len > 0) try filtered.append(c.arena, if (proc.is_windows) ';' else ':');
                try filtered.appendSlice(c.arena, part);
            }
            try c.env.put("PATH", filtered.items);
            const no_git = !c.has("git");
            r = try c.run(&.{ "grv", "--run", ":ship" });
            try c.env.put("PATH", old_path);
            c.check(no_git and r.code == 0, names[5], r);
        }
    }

    // --- standing trust (`[trust] always`) --------------------------------------
    // The opposite trade from everything above: an alias the user OWNS stops
    // being asked about, including for bytes edited after the grant and in a
    // shell with no console. Its own alias and its own config.toml, both torn
    // down at the end, so nothing here leaks into the checks that follow.
    {
        const ps = join(&c, &.{ root, "proj", "ps" });
        util.mkdirAll(io, ps) catch {};
        _ = try c.run(&.{ "ps", ps });
        const ps_actions = join(&c, &.{ ps, ".nix", "actions.toml" });
        const cfg = join(&c, &.{ home, "config.toml" });
        try writeFile(&c, ps_actions, "[actions]\nbuild = \"echo ps-one\"\n");

        // The grant is a consent step, so it is held to `--trust`'s standard:
        // no console, no grant. This is what stops an agent standing-trusting
        // the repo it is editing.
        try c.env.put("NIX_E2E_TTY", "0");
        var r = try c.run(&.{ "--trust", "ps", "--always" });
        c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "needs a console") != null, "--trust --always refuses where there is nobody to ask", r);
        try c.env.put("NIX_E2E_TTY", "1");

        // It also states its reach before asking, and a no grants nothing.
        r = try c.runAnswering(&.{ "--trust", "ps", "--always" }, "n\n");
        c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "nothing was granted") != null and
            std.mem.indexOf(u8, r.out, "edited later") != null, "--trust --always says what it covers, and a no grants nothing", r);
        r = try c.run(&.{ "ps", "--run", ":build" });
        c.check(r.code != 0, "a declined standing grant leaves the gate armed", r);

        r = try c.runAnswering(&.{ "--trust", "ps", "--always" }, "y\n");
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "standing trust granted") != null, "--trust --always grants", r);
        const written = try Io.Dir.cwd().readFileAlloc(io, cfg, arena, .unlimited);
        c.check(std.mem.indexOf(u8, written, "[trust]") != null and
            std.mem.indexOf(u8, written, "\"ps\"") != null, "the grant lands in config.toml where it can be read and removed", r);

        // The friction it exists for: the file changes under an alias the user
        // writes, and nothing asks again. The harness's children have no
        // console, so this is an agent's shell running an edit nobody approved.
        try writeFile(&c, ps_actions, "[actions]\nbuild = \"echo ps-two\"\n");
        r = try c.run(&.{ "ps", "--run", ":build" });
        c.check(r.code == 0 and hasLineFold(r.out, "ps-two"), "an edit to a standing-trusted alias runs without approval", r);
        r = try c.run(&.{ "--no-prompt", "ps", "--run", ":build" });
        c.check(r.code == 0 and hasLineFold(r.out, "ps-two"), "standing trust holds under --no-prompt too", r);

        // It reaches the other three gated things, not just actions.toml.
        const ps_script = join(&c, &.{ ps, ".nix", "scripts", if (proc.is_windows) "ran.cmd" else "ran.sh" });
        try writeFile(&c, ps_script, if (proc.is_windows) "@echo ps-script\n" else "#!/bin/sh\necho ps-script\n");
        r = try c.run(&.{ "ps", "--run", "ran" });
        c.check(r.code == 0 and hasLineFold(r.out, "ps-script"), "a project script under standing trust runs unapproved", r);
        try writeFile(&c, join(&c, &.{ ps, ".nix", "env.toml" }), "[env]\nPS_VAR = \"ps-env\"\n");
        try writeFile(&c, ps_actions, if (proc.is_windows)
            "[actions]\nshow = \"echo var=[%PS_VAR%]\"\n"
        else
            "[actions]\nshow = \"echo var=[$PS_VAR]\"\n");
        r = try c.run(&.{ "ps", "--run", ":show" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "var=[ps-env]") != null, "an unapproved env.toml injects under standing trust", r);

        // --doctor names it, because a grant that outlives the session has to be
        // findable by someone who has forgotten making it.
        r = try c.run(&.{"--doctor"});
        c.check(std.mem.indexOf(u8, r.out, "standing trust") != null and
            std.mem.indexOf(u8, r.out, "ps") != null, "--doctor reports which aliases have standing trust", r);

        // Removing the name is the whole of ungranting: the per-file ledger is
        // untouched, so the gate comes back exactly as strict as it was.
        Io.Dir.cwd().deleteFile(io, cfg) catch {};
        r = try c.run(&.{ "ps", "--run", ":show" });
        c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "not been approved") != null, "removing the name from config.toml re-arms the gate", r);
    }

    // --- per-project environment (.nix/env.toml) --------------------------------
    {
        const pe = join(&c, &.{ root, "proj", "pe" });
        const pf = join(&c, &.{ root, "proj", "pf" });
        util.mkdirAll(io, pe) catch {};
        _ = try c.run(&.{ "pe", pe });
        util.mkdirAll(io, pf) catch {};
        _ = try c.run(&.{ "pf", pf });
        // One action, echoing the variables back through the shell nix spawns.
        const show = if (proc.is_windows)
            "[actions]\nshow = \"echo url=[%DATABASE_URL%] region=[%REGION%]\"\n"
        else
            "[actions]\nshow = \"echo url=[$DATABASE_URL] region=[$REGION]\"\n";
        try writeActions(&c, "pe", pe, show);

        // The committed layer arrives with the clone, so it sets NOTHING until
        // its bytes are approved - and says so without refusing the run, since
        // an environment file must never make a directory unreachable.
        const pe_env = join(&c, &.{ pe, ".nix", "env.toml" });
        try writeFile(&c, pe_env, "[env]\nDATABASE_URL = \"from-project\"\nREGION = \"eu-west-1\"\n");
        var r = try c.run(&.{ "pe", "--run", ":show" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "from-project") == null and
            std.mem.indexOf(u8, r.err, "nix --trust pe env") != null, "an unapproved env.toml sets nothing, and the run still happens", r);

        r = try c.trust(&.{ "pe", "env" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "env: approved") != null, "--trust <alias> env approves the file", r);
        r = try c.run(&.{ "pe", "--run", ":show" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "url=[from-project]") != null and
            std.mem.indexOf(u8, r.out, "region=[eu-west-1]") != null, "an approved env.toml reaches the command", r);

        // Editing it re-arms the gate, exactly as it does for actions.toml: what
        // was approved is the text that was read, not the filename.
        try writeFile(&c, pe_env, "[env]\nDATABASE_URL = \"from-project-v2\"\nREGION = \"eu-west-1\"\n");
        r = try c.run(&.{ "pe", "--run", ":show" });
        c.check(std.mem.indexOf(u8, r.out, "from-project-v2") == null and
            std.mem.indexOf(u8, r.err, "not been approved") != null, "editing env.toml re-arms the gate", r);
        _ = try c.trust(&.{"pe"}); // the bare form covers env too

        // The PRIVATE central layer wins - the override that doesn't dirty the
        // repo - and matches the project's name case-insensitively. The
        // differently-cased spelling is read back through %DATABASE_URL%, which
        // only a Windows environment folds; elsewhere the same name is used.
        try writeFile(&c, join(&c, &.{ home, "env", "pe.toml" }), if (proc.is_windows)
            "[env]\ndatabase_url = \"from-central\"\n"
        else
            "[env]\nDATABASE_URL = \"from-central\"\n");
        r = try c.run(&.{ "pe", "--run", ":show" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "url=[from-central]") != null and
            std.mem.indexOf(u8, r.out, "region=[eu-west-1]") != null, "the central layer overrides one key and leaves the rest", r);

        // --env is the read-only view: provenance per key, and a secret shown as
        // the reference it is rather than the value it would resolve to.
        try writeFile(&c, join(&c, &.{ home, "env", "pe.toml" }), "[env]\ndatabase_url = \"from-central\"\nTOKEN = \"${secret:nix-e2e-absent}\"\n");
        r = try c.run(&.{ "pe", "--env" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "central") != null and
            std.mem.indexOf(u8, r.out, "project") != null and
            std.mem.indexOf(u8, r.out, "${secret:nix-e2e-absent}") != null and
            std.mem.indexOf(u8, r.out, "unset") != null, "--env prints provenance and masks secrets", r);

        // A secret nobody stored stops the run BEFORE the spawn: a
        // half-configured command that looks like it worked is the bad outcome.
        r = try c.run(&.{ "pe", "--run", ":show" });
        c.check(r.code != 0 and std.mem.indexOf(u8, r.out, "url=") == null and
            std.mem.indexOf(u8, r.err, "nix --secret set nix-e2e-absent") != null, "an unresolvable secret aborts the run before anything spawns", r);
        try writeFile(&c, join(&c, &.{ home, "env", "pe.toml" }), "[env]\ndatabase_url = \"from-central\"\n");

        // Names nix owns are refused, loudly. PATH especially: aliasRunEnv
        // rebuilds it every call, so a value set here would be both overridden
        // and later removed as stale.
        try writeFile(&c, join(&c, &.{ home, "env", "pf.toml" }), "[env]\nPATH = \"C:/nowhere\"\nNIX_ALIAS = \"lies\"\n1BAD = \"x\"\n");
        r = try c.run(&.{ "pf", "--env" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "refused") != null and
            std.mem.indexOf(u8, r.out, "PATH") != null and
            std.mem.indexOf(u8, r.out, "NIX_ALIAS") != null and
            std.mem.indexOf(u8, r.out, "1BAD") != null, "reserved and malformed names are refused", r);

        // Leave nothing behind: later sections run these aliases too.
        Io.Dir.cwd().deleteFile(io, join(&c, &.{ home, "env", "pe.toml" })) catch {};
        Io.Dir.cwd().deleteFile(io, join(&c, &.{ home, "env", "pf.toml" })) catch {};
        Io.Dir.cwd().deleteFile(io, pe_env) catch {};
    }

    // --- a bare `:` is the palette, from any command ----------------------------
    {
        // The alias-less form of `x <alias> :`: the same colon, one scope wider.
        var r = try c.run(&.{ "--no-prompt", ":" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "ALIAS") != null and
            std.mem.indexOf(u8, r.out, ":hello") != null, "a bare `:` opens the action palette", r);
        // Whatever follows is the palette's pattern, as with --actions.
        // (`only` is pa's central-layer action, which exists by this point;
        // `hello` is the row it has to exclude.)
        r = try c.run(&.{ "--no-prompt", ":", "only" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, ":only") != null and
            std.mem.indexOf(u8, r.out, ":hello") == null, "tokens after `:` pre-filter the palette", r);
        // Global flags may lead it, exactly as they may lead any command.
        r = try c.run(&.{ ":", "no-such-action-anywhere" });
        c.check(r.code == 1, "a `:` pattern matching nothing exits 1", r);
        // The per-alias form narrows to that alias, so it drops the ALIAS column
        // (one repeated value down the page answers nothing).
        r = try c.run(&.{ "pa", "--run", ":" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "ACTION") != null and
            std.mem.indexOf(u8, r.out, "ALIAS") == null, "`<alias> --run :` lists just that alias", r);
        // And it is the SAME answer from any command - the routing happens
        // before any command's own handler, so `o pa :` cannot mean "register
        // ':' as pa's path".
        const via_run = r.out;
        for ([_][]const u8{ "--edit", "--explore", "--yank", "--grep", "--find" }) |verb| {
            r = try c.run(&.{ "pa", verb, ":" });
            c.check(r.code == 0 and std.mem.eql(u8, r.out, via_run), try std.fmt.allocPrint(c.arena, "a trailing `:` answers the same through {s}", .{verb}), r);
        }
        // Bare `nix <alias> :` (no verb at all) must not register ":" as a
        // directory either.
        r = try c.run(&.{ "pa", ":" });
        c.check(r.code == 0 and std.mem.eql(u8, r.out, via_run), "a trailing `:` with no verb lists too", r);
        // A picker needs somebody who can answer it. Unattended (the harness
        // pipes stdout and ignores stdin) it must PRINT, never open fzf: a hang
        // here would strand every script that lists actions.
        r = try c.run(&.{ "pa", "--run", ":" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "ACTION") != null, "an unattended `:` prints instead of opening the picker", r);
    }

    // --- action palette (nix --actions) ----------------------------------------
    {
        // A second alias with an overlapping action name, so the palette has to
        // keep both rows apart by their owning alias.
        try writeActions(&c, "pb", pb, "[actions]\nhello = \"echo from-pb\"\nship = \"echo shipping\"\n");

        var r = try c.run(&.{ "--no-prompt", "--actions" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, ":ship") != null and
            std.mem.indexOf(u8, r.out, ":only") != null, "--actions gathers every alias's actions", r);
        // The _default layer is the one thing the palette drops: it is not
        // per-project wiring, and it would otherwise repeat under every alias.
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, ":defonly") == null, "--actions suppresses machine-wide _default actions", r);
        c.check(r.code == 0 and std.mem.count(u8, r.out, ":hello") == 2, "a name two aliases share lists once per alias", r);
        // Same merge as `r <alias> :`, so the project layer still wins.
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "from-project") != null and
            std.mem.indexOf(u8, r.out, "from-central") == null, "--actions shows what `r` would actually run", r);

        r = try c.run(&.{ "--no-prompt", "--actions", "ship" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, ":ship") != null and
            std.mem.indexOf(u8, r.out, ":only") == null, "a pattern pre-filters the palette", r);

        r = try c.run(&.{ "--no-prompt", "--actions", "no-such-action" });
        c.check(r.code == 1, "a pattern matching nothing exits 1", r);

        Io.Dir.cwd().deleteFile(io, join(&c, &.{ pb, ".nix", "actions.toml" })) catch {};
    }

    // --- action descriptions (the comment above an action) ----------------------
    {
        // Nothing is documented yet, so the listing keeps its old two columns.
        var r = try c.run(&.{ "pa", "--run", ":" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "DESCRIPTION") == null, "no descriptions means no DESCRIPTION column", r);

        try writeActions(&c, "pa", pa, "# file header, separated by a blank line\n\n[actions]\n" ++
            "# Portable build: keeps it\n# runnable anywhere.\n" ++
            "hello = \"echo from-project\"\n" ++
            "plain = \"echo undocumented\"\n" ++
            "# This description is deliberately far longer than the column can hold, so it has to be cut.\n" ++
            "wordy = \"echo verbose\"\n");

        r = try c.run(&.{ "pa", "--run", ":" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "DESCRIPTION") != null and
            std.mem.indexOf(u8, r.out, "Portable build") != null, "a comment above an action becomes its description", r);
        // Multi-line runs join into one line: "keeps it" ends the first comment
        // line and "runnable" starts the second.
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "keeps it runnable anywhere.") != null, "a multi-line comment joins into one description", r);
        // Prose is unbounded, so the column is capped and the cut is marked.
        // (Where exactly it lands is the unit test's business, not this one's.)
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "deliberately far longer") != null and
            std.mem.indexOf(u8, r.out, "has to be cut.") == null and
            std.mem.indexOf(u8, r.out, "...") != null, "a long description is capped, and the cut is marked", r);
        // The header comment is cut off by a blank line, so it describes nothing.
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "file header") == null, "a blank line detaches a comment from the action below", r);

        // The prose is the footnote, so it goes last - after the command, which
        // is what the row is actually about.
        const command_col = std.mem.indexOf(u8, r.out, "COMMAND");
        const desc_col = std.mem.indexOf(u8, r.out, "DESCRIPTION");
        c.check(r.code == 0 and command_col != null and desc_col != null and command_col.? < desc_col.?, "DESCRIPTION is the last column", r);
        // An undocumented action ends at its command instead of trailing off
        // into the blank padding of a column it has nothing to put in.
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "echo undocumented\n") != null, "an undescribed row ends at its command", r);

        // The palette shows them too, and its pattern searches the prose.
        r = try c.run(&.{ "--no-prompt", "--actions", "runnable" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, ":hello") != null and
            std.mem.indexOf(u8, r.out, ":plain") == null, "--actions matches on description text alone", r);
    }

    // --- [bash] / [pwsh] sections run in the shell they name ------------------
    {
        try writeActions(&c, "pa", pa,
            \\[actions]
            \\hello = "echo from-project"
            \\lint = "echo from-default-shell"
            \\[bash]
            \\lint = 'x="a  b"; printf "%s|" "$x" "$NIX_ALIAS" 100%; echo done'
            \\bad = "exit 7"
            \\[pwsh]
            \\inspect = 'Write-Output ("ps-" + $env:NIX_ALIAS)'
            \\
        );
        if (c.has("bash")) {
            var r = try c.run(&.{ "pa", "--run", ":lint" });
            c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "a  b|pa|100%|done") != null, "a [bash] action runs in bash, quotes, spaces and % intact", r);
            c.check(std.mem.indexOf(u8, r.out, "from-default-shell") == null, "a [bash] entry overrides the same name in [actions]", r);
            r = try c.run(&.{ "pa", "--run", ":bad" });
            c.check(r.code == 7, "a [bash] action's exit code passes through", r);
        } else for ([_][]const u8{ "a [bash] action runs in bash", "a [bash] entry overrides [actions]", "a [bash] exit code passes through" }) |n| c.skip(n, "bash");
        if (c.has("pwsh")) {
            const r = try c.run(&.{ "pa", "--run", ":inspect" });
            c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "ps-pa") != null, "a [pwsh] action runs in pwsh", r);
        } else c.skip("a [pwsh] action runs in pwsh", "pwsh");
        try writeFile(&c, join(&c, &.{ home, "config.toml" }), "[shells]\nbash = \"no-such-bash-for-nix-e2e\"\n");
        const r = try c.run(&.{ "pa", "--run", ":bad" });
        c.check(r.code != 0 and r.code != 7, "[shells] names the executable a [bash] action starts", r);
        try writeFile(&c, join(&c, &.{ home, "config.toml" }), "");
    }

    // --- notify hook ([notify] on_finish fires after :actions) -----------------
    {
        try writeActions(&c, "pa", pa, "[actions]\nhello = \"echo from-project\"\nbad = \"exit 3\"\n");
        // The hook spawns directly (no shell), so route the echo through an
        // explicit cmd /c | sh -c — which also exercises env-var visibility.
        const dur_ref = if (proc.is_windows) "%NIX_ACTION_DURATION_MS%" else "$NIX_ACTION_DURATION_MS";
        const hook = if (proc.is_windows)
            try std.fmt.allocPrint(arena, "cmd /c echo notified={{alias}},{{action}},{{status}},{{exit}},dur={s}", .{dur_ref})
        else
            try std.fmt.allocPrint(arena, "sh -c 'echo notified={{alias}},{{action}},{{status}},{{exit}},dur={s}'", .{dur_ref});
        const yank_hook = if (proc.is_windows)
            "cmd /c echo yank-hook={alias},{status},{level}:{message}"
        else
            "sh -c 'echo yank-hook={alias},{status},{level}:{message}'";
        try writeFile(&c, join(&c, &.{ home, "config.toml" }), try std.fmt.allocPrint(arena, "[notify]\non_finish = \"{s}\"\non_yank = \"{s}\"\n", .{ hook, yank_hook }));

        var r = try c.run(&.{ "pa", "--run", ":hello" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "from-project") != null and
            std.mem.indexOf(u8, r.out, "notified=pa,hello,ok,0") != null, "on_finish fires after a successful action", r);
        c.check(std.mem.indexOf(u8, r.out, "dur=") != null and std.mem.indexOf(u8, r.out, dur_ref) == null, "the hook sees NIX_ACTION_DURATION_MS", r);

        r = try c.run(&.{ "pa", "--run", ":bad" });
        c.check(r.code == 3 and std.mem.indexOf(u8, r.out, "notified=pa,bad,fail,3") != null, "on_finish reports failure and the action's exit code passes through", r);

        r = if (proc.is_windows)
            try c.run(&.{ "pa", "--run", "cmd", "/c", "echo literal" })
        else
            try c.run(&.{ "pa", "--run", "sh", "-c", "echo literal" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "literal") != null and
            std.mem.indexOf(u8, r.out, "notified=") == null, "a literal command does not fire the hook", r);

        // Bare `y` records what it copied. The copy goes to $NIX_CLIPBOARD_FILE,
        // so the hook fires on a real write without the suite costing whoever
        // ran it whatever they had on the clipboard.
        r = try c.run(&.{ "pa", "--yank" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "yank-hook=pa,ok,info:yanked path ") != null, "on_yank records the copied path", r);
        const copied = trim(readFileOr(&c, clip, ""));
        c.check(copied.len > 0 and std.mem.indexOf(u8, r.out, copied) != null, "the yank lands on the clipboard (redirected to a file, never the runner's)", r);

        // Quiet keys (#50). A threshold high enough that `echo` can never beat
        // it silences the success, and the failure still gets through.
        try writeFile(&c, join(&c, &.{ home, "config.toml" }), try std.fmt.allocPrint(arena, "[notify]\non_finish = \"{s}\"\non_finish_min_ms = 600000\n", .{hook}));
        r = try c.run(&.{ "pa", "--run", ":hello" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "from-project") != null and
            std.mem.indexOf(u8, r.out, "notified=") == null, "on_finish_min_ms silences a fast success", r);
        r = try c.run(&.{ "pa", "--run", ":bad" });
        c.check(r.code == 3 and std.mem.indexOf(u8, r.out, "notified=pa,bad,fail,3") != null, "a fast FAILURE reports whatever the threshold says", r);

        // The skip list is absolute: named, `:bad` goes quiet too.
        try writeFile(&c, join(&c, &.{ home, "config.toml" }), try std.fmt.allocPrint(arena, "[notify]\non_finish = \"{s}\"\non_finish_skip = [\"bad\"]\n", .{hook}));
        r = try c.run(&.{ "pa", "--run", ":bad" });
        c.check(r.code == 3 and std.mem.indexOf(u8, r.out, "notified=") == null, "on_finish_skip silences even a failure", r);
        r = try c.run(&.{ "pa", "--run", ":hello" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "notified=pa,hello,ok,0") != null, "an action not on the list still reports", r);

        // `alias:action` is scoped to that alias - pb's `:bad` keeps notifying.
        try writeActions(&c, "pb", pb, "[actions]\nbad = \"exit 3\"\n");
        try writeFile(&c, join(&c, &.{ home, "config.toml" }), try std.fmt.allocPrint(arena, "[notify]\non_finish = \"{s}\"\non_finish_skip = [\"pa:bad\"]\n", .{hook}));
        r = try c.run(&.{ "pa", "--run", ":bad" });
        c.check(std.mem.indexOf(u8, r.out, "notified=") == null, "an alias:action entry silences that pair", r);
        r = try c.run(&.{ "pb", "--run", ":bad" });
        c.check(std.mem.indexOf(u8, r.out, "notified=pb,bad,fail,3") != null, "…and leaves another alias's action of the same name alone", r);

        // Informational, so it belongs to the full report rather than `-q`,
        // which is problems only.
        r = try c.run(&.{"--doctor"});
        c.check(std.mem.indexOf(u8, r.out, "on_finish_skip") != null, "--doctor names what is being silenced", r);

        Io.Dir.cwd().deleteFile(io, join(&c, &.{ home, "config.toml" })) catch {};
        try writeActions(&c, "pa", pa, if (proc.is_windows)
            "[actions]\nhello = \"echo from-project\"\nwhoami = \"echo alias=%NIX_ALIAS% path=%NIX_ALIAS_PATH%\"\n"
        else
            "[actions]\nhello = \"echo from-project\"\nwhoami = \"echo alias=$NIX_ALIAS path=$NIX_ALIAS_PATH\"\n");
    }

    // --- [bin] exports (--sync-bin) --------------------------------------------
    {
        const pa_actions = join(&c, &.{ pa, ".nix", "actions.toml" });
        const restore = readFileOr(&c, pa_actions, "");
        const src_cmd = join(&c, &.{ pa, "tools", "greet.cmd" });
        const src_exe = join(&c, &.{ pa, "zig-out", "tool.exe" });
        const src_ps1 = join(&c, &.{ pa, "tools", "task.ps1" });
        try writeFile(&c, src_cmd, "@echo greeting\r\n");
        try writeFile(&c, src_exe, "MZfake-v1");
        try writeFile(&c, src_ps1, "Write-Output 'task'\r\n");
        const bin_decls = "[bin]\ngreet = \"tools/greet.cmd\"\ntool = \"zig-out/tool.exe\"\ntask = \"tools/task.ps1\"\n";
        try writeFile(&c, pa_actions, try std.fmt.allocPrint(arena, "[actions]\nhello = \"echo from-project\"\n{s}", .{bin_decls}));

        const inst_cmd = join(&c, &.{ home, "bin", "greet.cmd" });
        const inst_exe = join(&c, &.{ home, "bin", "tool.exe" });
        const inst_ps = join(&c, &.{ home, "bin", "task.cmd" });
        var r = try c.run(&.{"--sync-bin"});
        c.check(r.code == 0 and std.ascii.findIgnoreCase(readFileOr(&c, inst_cmd, ""), src_cmd) != null and
            std.mem.eql(u8, readFileOr(&c, inst_exe, ""), "MZfake-v1"), "--sync-bin installs a script forwarder and an exe copy", r);
        // .ps1 installs as a cmd-launchable trampoline, not a bare .ps1.
        const tramp = readFileOr(&c, inst_ps, "");
        c.check(std.mem.indexOf(u8, tramp, "-File") != null and std.ascii.findIgnoreCase(tramp, src_ps1) != null and
            !proc.pathExists(io, join(&c, &.{ home, "bin", "task.ps1" })), "a .ps1 export installs as a .cmd trampoline", r);
        const man = readFileOr(&c, join(&c, &.{ home, "exports.toml" }), "");
        c.check(std.mem.indexOf(u8, man, "greet.cmd") != null and std.mem.indexOf(u8, man, "tool.exe") != null and
            std.mem.indexOf(u8, man, "task.cmd") != null, "the exports manifest records every install", r);

        // A rebuild is a new, unconsented version: routine sync leaves the
        // prior copy in place until --sync-bin explicitly allows the new one.
        try writeFile(&c, src_exe, "MZfake-v2");
        r = try c.run(&.{"--sync"});
        c.check(r.code == 0 and std.mem.eql(u8, readFileOr(&c, inst_exe, ""), "MZfake-v1"), "--sync leaves a rebuilt export pending at its installed version", r);
        r = try c.run(&.{"--doctor"});
        c.check(std.mem.indexOf(u8, r.out, "Bin exports") != null and std.mem.indexOf(u8, r.out, "tool.exe") != null and
            std.mem.indexOf(u8, r.out, "new version from pa not yet allowed") != null, "--doctor flags a rebuilt export as a new version pending consent", r);
        r = try c.run(&.{"--sync-bin"});
        c.check(r.code == 0 and std.mem.eql(u8, readFileOr(&c, inst_exe, ""), "MZfake-v2"), "resync refreshes a rebuilt exe copy", r);

        try writeFile(&c, inst_exe, "MZedited-by-hand");
        r = try c.run(&.{"--doctor"});
        c.check(std.mem.indexOf(u8, r.out, "tool.exe") != null and std.mem.indexOf(u8, r.out, "edited in") != null and
            std.mem.indexOf(u8, r.out, "by hand") != null, "--doctor names an installed export edited by hand", r);
        try writeFile(&c, pa_actions, "[actions]\nhello = \"echo from-project\"\n[bin]\ngreet = \"tools/greet.cmd\"\ntool = \"zig-out/tool.exe\"\n");
        r = try c.run(&.{"--doctor"});
        c.check(std.mem.indexOf(u8, r.out, "task.cmd") != null and std.mem.indexOf(u8, r.out, "no longer declared by") != null, "--doctor names an export whose declaration was removed", r);
        r = try c.run(&.{"--sync-bin"});
        c.check(r.code == 0 and std.mem.eql(u8, readFileOr(&c, inst_exe, ""), "MZfake-v2") and !proc.pathExists(io, inst_ps), "--sync-bin repairs an edited export and prunes an undeclared one", r);
        r = try c.run(&.{"--doctor"});
        c.check(std.mem.indexOf(u8, r.out, "edited in") == null and std.mem.indexOf(u8, r.out, "no longer declared by") == null, "--doctor clears repaired and pruned export drift", r);
        try writeFile(&c, pa_actions, try std.fmt.allocPrint(arena, "[actions]\nhello = \"echo from-project\"\n{s}", .{bin_decls}));
        _ = try c.run(&.{"--sync-bin"});

        // Collision: a second alias claims the same name — loud refusal, nobody
        // wins, and the previously installed file is withdrawn.
        try writeFile(&c, join(&c, &.{ pb, ".nix", "actions.toml" }), "[bin]\ntool = \"other/tool.exe\"\n");
        r = try c.run(&.{"--sync-bin"});
        c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "declared by both") != null and
            !proc.pathExists(io, inst_exe) and proc.pathExists(io, inst_cmd), "a name claimed twice is refused and uninstalled", r);
        Io.Dir.cwd().deleteFile(io, join(&c, &.{ pb, ".nix", "actions.toml" })) catch {};

        // Wrapper names and DOS device names are refused (declarations kept in
        // the same file stay installed — a bad line doesn't take down the rest).
        try writeFile(&c, pa_actions, try std.fmt.allocPrint(arena, "{s}x = \"tools/greet.cmd\"\nnul = \"tools/greet.cmd\"\n", .{bin_decls}));
        r = try c.run(&.{"--sync-bin"});
        c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "wrapper") != null and
            !proc.pathExists(io, join(&c, &.{ home, "bin", "x.cmd" })), "a wrapper name is refused as an export", r);
        c.check(std.mem.indexOf(u8, r.err, "device") != null and proc.pathExists(io, inst_cmd), "a DOS device name is refused; valid siblings survive", r);

        // An unreachable alias dir protects its exports: unknown is not
        // undeclared, so nothing is pruned until the dir returns (or the
        // alias is removed).
        try writeFile(&c, pa_actions, bin_decls);
        _ = try c.run(&.{"--sync-bin"});
        const pa_hidden = join(&c, &.{ root, "proj", "pa-hidden" });
        try Io.Dir.cwd().rename(pa, Io.Dir.cwd(), pa_hidden, io);
        r = try c.run(&.{"--sync-bin"});
        c.check(r.code == 0 and std.mem.indexOf(u8, r.err, "unreachable") != null and
            proc.pathExists(io, inst_cmd) and proc.pathExists(io, inst_exe) and proc.pathExists(io, inst_ps), "an unreachable alias dir keeps its exports installed", r);
        try Io.Dir.cwd().rename(pa_hidden, Io.Dir.cwd(), pa, io);

        // An explicit sync that cannot install a declared export fails.
        try writeFile(&c, pa_actions, try std.fmt.allocPrint(arena, "{s}gone = \"tools/gone.cmd\"\n", .{bin_decls}));
        r = try c.run(&.{"--sync-bin"});
        c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "source missing") != null and proc.pathExists(io, inst_cmd), "--sync-bin fails when a declared source is missing", r);
        if (comptime proc.is_windows) {
            try writeFile(&c, pa_actions, bin_decls);
            try writeFile(&c, src_exe, "MZfake-v3");
            const held = try openExclusive(&c, inst_exe);
            r = try c.run(&.{"--sync-bin"});
            std.os.windows.CloseHandle(held);
            c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "in use") != null, "--sync-bin fails when an export cannot be replaced", r);
            r = try c.run(&.{"--sync-bin"});
            c.check(r.code == 0 and std.mem.eql(u8, readFileOr(&c, inst_exe, ""), "MZfake-v3"), "--sync-bin replaces a released export", r);
        }

        // Dropping the [bin] table prunes everything it declared.
        try writeFile(&c, pa_actions, restore);
        r = try c.run(&.{"--sync-bin"});
        c.check(r.code == 0 and !proc.pathExists(io, inst_cmd) and !proc.pathExists(io, inst_exe) and
            !proc.pathExists(io, inst_ps), "undeclared exports are pruned on the next sync", r);
    }

    // --- [bin] action exports (a saved action as a global command) -------------
    {
        const pa_actions = join(&c, &.{ pa, ".nix", "actions.toml" });
        const restore = readFileOr(&c, pa_actions, "");
        const decls =
            "[actions]\nship = \"echo shipped\"\nwhoson = \"echo alias=%NIX_ALIAS% export=%NIX_EXPORT%\"\n[bin]\nsend = \":ship\"\nwhence = \":whoson\"\n";
        const posix_decls =
            "[actions]\nship = \"echo shipped\"\nwhoson = \"echo alias=$NIX_ALIAS export=$NIX_EXPORT\"\n[bin]\nsend = \":ship\"\nwhence = \":whoson\"\n";
        try writeActions(&c, "pa", pa, if (proc.is_windows) decls else posix_decls);

        const ext = if (proc.is_windows) ".exe" else "";
        const send = join(&c, &.{ home, "bin", try std.fmt.allocPrint(arena, "send{s}", .{ext}) });
        // An action export installs a copy of the CANONICAL binary, which
        // --init/--sync maintain. This block needs the canonical copy before
        // its later install-lifecycle checks run.
        const exe_bytes = try Io.Dir.cwd().readFileAlloc(io, c.exe, arena, .unlimited);
        try writeFile(&c, join(&c, &.{ home, "bin", try std.fmt.allocPrint(arena, "nix{s}", .{ext}) }), exe_bytes);
        var r = try c.run(&.{"--sync-bin"});
        c.check(r.code == 0 and std.mem.eql(u8, readFileOr(&c, send, ""), exe_bytes), "an action export installs a copy of nix under the export name", r);
        const man = readFileOr(&c, join(&c, &.{ home, "exports.toml" }), "");
        c.check(std.mem.indexOf(u8, man, ":ship") != null and std.mem.indexOf(u8, man, "pa ") != null, "the manifest records the alias and action an export runs", r);

        // The action listing says which actions are also global, and under what
        // name.
        r = try c.run(&.{ "pa", "--run", ":" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "GLOBAL") != null and
            std.mem.indexOf(u8, r.out, "send") != null, "the action listing marks which actions are global commands", r);

        // The palette marks them too, and the global name is searchable there -
        // `nix --actions send` should find the action you reach by typing it.
        r = try c.run(&.{ "--no-prompt", "--actions" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "GLOBAL") != null and
            std.mem.indexOf(u8, r.out, "send") != null, "the palette marks global commands", r);
        r = try c.run(&.{ "--no-prompt", "--actions", "send" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, ":ship") != null, "the palette finds an action by its global name", r);

        if (proc.is_windows) {
            const real_exe = c.exe;
            // The caller's words are the ACTION's, never nix's: --no-prompt is a
            // nix flag, and it must still reach the command untouched.
            c.exe = send;
            r = try c.run(&.{"--no-prompt"});
            c.exe = real_exe;
            c.check(r.code == 0 and hasLineFold(r.out, "shipped --no-prompt"), "an export's arguments are opaque - a nix flag reaches the action", r);

            // Invoked from an unrelated cwd, it still runs in the alias dir with
            // the alias context set.
            c.exe = join(&c, &.{ home, "bin", "whence.exe" });
            r = try c.run(&.{});
            c.exe = real_exe;
            // Substring, not hasLineFold: the action echoes both variables on
            // one line, so a whole-line match would pin the two checks together.
            c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "alias=pa") != null, "an export runs in its alias dir from anywhere", r);
            // ...and it knows the NAME it was invoked under. An export is a copy
            // of nix renamed by the user, so at runtime the process is
            // `whence.exe`, and nothing else in the environment says so. An
            // action that has to recognise its own process would otherwise
            // repeat the name as a literal that goes stale when [bin] is edited.
            c.check(std.mem.indexOf(u8, r.out, "export=whence") != null, "an export publishes its own name as NIX_EXPORT", r);
        }

        // Consent is per version, and an action's version is its command text.
        try writeActions(&c, "pa", pa, if (proc.is_windows)
            "[actions]\nship = \"echo shipped-v2\"\nwhoson = \"echo alias=%NIX_ALIAS% export=%NIX_EXPORT%\"\n[bin]\nsend = \":ship\"\nwhence = \":whoson\"\n"
        else
            "[actions]\nship = \"echo shipped-v2\"\nwhoson = \"echo alias=$NIX_ALIAS export=$NIX_EXPORT\"\n[bin]\nsend = \":ship\"\nwhence = \":whoson\"\n");
        r = try c.run(&.{"--doctor"});
        c.check(std.mem.indexOf(u8, r.out, "not yet allowed") != null, "editing an exported action re-arms consent", r);
        r = try c.run(&.{"--sync-bin"});
        c.check(r.code == 0, "an explicit sync-bin allows the edited action", r);

        // Only the bare `:name` form parses - flags and chains are refused, so
        // permitting them later can only widen what works.
        try writeActions(&c, "pa", pa, "[actions]\nship = \"echo shipped\"\n[bin]\nsend = \"-o :ship\"\n");
        r = try c.run(&.{"--sync-bin"});
        c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "bare action name") != null, "an export value with flags or a chain is refused", r);

        // A [bin] line naming an action that isn't there.
        try writeActions(&c, "pa", pa, "[actions]\nship = \"echo shipped\"\n[bin]\nsend = \":nosuch\"\n");
        r = try c.run(&.{"--sync-bin"});
        c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "not an action there") != null, "an export naming a missing action is refused", r);

        // Direct recursion: the action runs its own export name.
        try writeActions(&c, "pa", pa, "[actions]\nloop = \"send --again\"\n[bin]\nsend = \":loop\"\n");
        r = try c.run(&.{"--sync-bin"});
        c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "call itself") != null, "an export whose action runs the export is refused", r);

        // ...but an action that runs a FILE export (an exe or script, not nix)
        // is a plain call: `quota = "gaze quota"` over a `gaze` exe export.
        try writeFile(&c, join(&c, &.{ pa, "tool.cmd" }), "@echo tool %*\r\n");
        try writeActions(&c, "pa", pa, "[actions]\nwrap = \"tool --x\"\n[bin]\ntool = \"tool.cmd\"\nwrapped = \":wrap\"\n");
        r = try c.run(&.{"--sync-bin"});
        c.check(r.code == 0 and std.mem.indexOf(u8, r.err, "call itself") == null, "an action export running a file export is not called a loop", r);

        // An action export's bytes are nix itself, so a rebuild changes them
        // under an unchanged consent: out of date, not tampered.
        try writeFile(&c, join(&c, &.{ home, "bin", try std.fmt.allocPrint(arena, "wrapped{s}", .{ext}) }), "MZrebuilt-nix");
        r = try c.run(&.{"--doctor"});
        c.check(std.mem.indexOf(u8, r.out, "wrapped") != null and std.mem.indexOf(u8, r.out, "by hand") == null and
            std.mem.indexOf(u8, r.out, "out of date") != null, "--doctor reports a rebuilt action export as out of date, not edited by hand", r);

        // Dropping the [bin] table prunes the installed copies.
        try writeActions(&c, "pa", pa, restore);
        r = try c.run(&.{"--sync-bin"});
        c.check(r.code == 0 and !proc.pathExists(io, send), "an undeclared action export is pruned", r);

        // A cloned project's action is not installable until it is approved:
        // choosing a name for a command is not consent to run it.
        const pg = join(&c, &.{ root, "proj", "pg" }); // registered earlier
        const pg_actions = join(&c, &.{ pg, ".nix", "actions.toml" });
        const pg_restore = readFileOr(&c, pg_actions, "");
        try writeFile(&c, pg_actions, "[actions]\nrisky = \"echo cloned\"\n[bin]\nrisky = \":risky\"\n");
        r = try c.run(&.{"--sync-bin"});
        c.check(std.mem.indexOf(u8, r.err, "nix --trust pg") != null and
            !proc.pathExists(io, join(&c, &.{ home, "bin", try std.fmt.allocPrint(arena, "risky{s}", .{ext}) })), "an unapproved action is listed, not installed", r);
        _ = try c.trust(&.{"pg"});
        r = try c.run(&.{"--sync-bin"});
        c.check(r.code == 0 and proc.pathExists(io, join(&c, &.{ home, "bin", try std.fmt.allocPrint(arena, "risky{s}", .{ext}) })), "--trust unblocks the export, and sync-bin installs it", r);

        // A sibling running a script BELOW the project root. aliases.toml spells
        // the dir with `/`, the joined script path carries `\`; the export check
        // and --trust must name the script the same way, or an approved script
        // is reported unapproved.
        try writeFile(&c, join(&c, &.{ pg, "tools", "img.py" }), "print(1)\n");
        try writeFile(&c, pg_actions, "[actions]\nrisky = \"echo cloned\"\nimg = \"python tools/img.py\"\n[bin]\nrisky = \":risky\"\n");
        _ = try c.trust(&.{"pg"});
        r = try c.run(&.{"--sync-bin"});
        c.check(r.code == 0 and std.mem.indexOf(u8, r.err, "nix --trust pg") == null, "an approved script below the project root does not block the export", r);
        try writeFile(&c, pg_actions, pg_restore);

        // An export whose name BECOMES a command wrapper is refused - and the
        // prune pass must not then delete the wrapper as an undeclared export
        // it once owned, while the manifest still credits the name to _default.
        const q_file = join(&c, &.{ home, "bin", try std.fmt.allocPrint(arena, "q{s}", .{ext}) });
        const def_pre = join(&c, &.{ home, "actions", "_default.toml" });
        const def_pre_restore = readFileOr(&c, def_pre, "");
        if (c.windowsOnly("an export whose name became a wrapper does not delete the wrapper")) {
            try writeFile(&c, join(&c, &.{ home, "exports.toml" }), try std.fmt.allocPrint(arena, "[exports]\nq{s} = \"_default deadbeef :q\"\n", .{ext}));
            _ = try c.run(&.{"--sync"}); // installs the wrappers, then prunes exports
            c.check(proc.pathExists(io, q_file), "an export whose name became a wrapper does not delete the wrapper", null);
        }
        try writeFile(&c, def_pre, def_pre_restore);

        // A machine-wide export (_default.toml) has no alias dir, so it runs
        // where it was called - the case a loose .cmd on PATH usually serves.
        const def = join(&c, &.{ home, "actions", "_default.toml" });
        const def_restore = readFileOr(&c, def, "");
        try writeFile(&c, def, try std.fmt.allocPrint(arena, "{s}\n[actions]\nwhereis = \"echo cwd={s}\"\n[bin]\nwhereis = \":whereis\"\n", .{ def_restore, if (proc.is_windows) "%CD%" else "$PWD" }));
        r = try c.run(&.{"--sync-bin"});
        c.check(r.code == 0 and proc.pathExists(io, join(&c, &.{ home, "bin", try std.fmt.allocPrint(arena, "whereis{s}", .{ext}) })), "a machine-wide _default export installs", r);
        if (proc.is_windows) {
            const real_exe = c.exe;
            c.exe = join(&c, &.{ home, "bin", "whereis.exe" });
            r = try c.run(&.{});
            c.exe = real_exe;
            c.check(r.code == 0 and std.ascii.findIgnoreCase(r.out, c.work) != null, "a machine-wide export runs in the current directory", r);
        }
        try writeFile(&c, def, def_restore);
        _ = try c.run(&.{"--sync-bin"}); // drop the machine-wide export again
    }

    // --- multicall via argv0 (wrapper copies; Windows-shaped install) ----------
    if (proc.is_windows) {
        const real_exe = c.exe;
        const exe_bytes = try Io.Dir.cwd().readFileAlloc(io, real_exe, arena, .unlimited);

        // `e :<name>` EDITS the action rather than running it - `u <name>` for
        // actions. A one-line .cmd stands in for the editor: it echoes the argv
        // it was handed and exits, where the default notepad would block CI on
        // a window - and echoing is what lets the line-jump check below see
        // what the editor was actually told to open.
        const e_exe = join(&c, &.{ root, "e.exe" });
        try writeFile(&c, e_exe, exe_bytes);
        const fake_editor = join(&c, &.{ root, "fakeed.cmd" });
        try writeFile(&c, fake_editor, "@echo off\r\necho EDITARGS %*\r\n");
        try c.env.put("EDITOR", fake_editor);
        const edit_job = join(&c, &.{ home, "jobs", "pa", "editjob.cmd" });
        const shadowed_edit_job = join(&c, &.{ home, "jobs", "pa", "hello.cmd" });
        try writeFile(&c, edit_job, "@echo off\r\n");
        try writeFile(&c, shadowed_edit_job, "@echo off\r\n");
        c.exe = e_exe;
        var r = try c.run(&.{ "pa", ":editjob" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "EDITARGS") != null and
            std.ascii.findIgnoreCase(r.out, edit_job) != null, "e <alias> :<job> opens the script chosen by run resolution", r);
        r = try c.run(&.{ "pa", ":editjob", "notes.txt" });
        c.check(r.code == 0 and std.ascii.findIgnoreCase(r.out, edit_job) != null and std.mem.indexOf(u8, r.out, "notes.txt") != null and
            std.mem.indexOf(u8, r.out, ":editjob") == null, "e <alias> :<job> with more files opens the script and the rest", r);
        r = try c.run(&.{ "pa", ":hello" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "EDITARGS :hello") != null, "e leaves a toml action's name unchanged when it shadows a script", r);
        try Io.Dir.cwd().deleteFile(io, edit_job);
        try Io.Dir.cwd().deleteFile(io, shadowed_edit_job);
        const def_actions = join(&c, &.{ home, "actions", "_default.toml" });
        const before = readFileOr(&c, def_actions, "");
        r = try c.run(&.{":brandnew"});
        c.check(r.code == 0 and std.mem.indexOf(u8, r.err, "added a stub") != null and
            std.mem.indexOf(u8, readFileOr(&c, def_actions, ""), "brandnew") != null, "`e :name` seeds a stub for a new action", r);
        // …and opens AT the declaration: the stub's own line is what the editor
        // is handed.
        {
            const seeded = readFileOr(&c, def_actions, "");
            var want: usize = 0;
            var ln: usize = 0;
            var it = std.mem.splitScalar(u8, seeded, '\n');
            while (it.next()) |l| {
                ln += 1;
                if (std.mem.startsWith(u8, std.mem.trim(u8, l, " \t\r"), "brandnew =")) want = ln;
            }
            const jump = try std.fmt.allocPrint(arena, "+{d}", .{want});
            c.check(want > 0 and std.mem.indexOf(u8, r.out, jump) != null, "`e :name` opens the editor at the declaration's line", r);
        }

        // Idempotent: the stub it just wrote has an empty value, which
        // parseTable drops - hasKey is what keeps this from stuttering.
        r = try c.run(&.{":brandnew"});
        c.check(r.code == 0 and std.mem.indexOf(u8, r.err, "added a stub") == null and
            std.mem.count(u8, readFileOr(&c, def_actions, ""), "brandnew = ") == 1, "`e :name` on an existing action does not re-seed", r);
        // And it did not disturb what was already there.
        c.check(std.mem.indexOf(u8, readFileOr(&c, def_actions, ""), before) != null or before.len == 0, "`e :name` appends without rewriting the file", r);
        // Bare `e :` opens the machine-wide actions file - the only short way
        // in that does not require already knowing an action inside it. Every
        // other command's bare `:` still opens the palette.
        const def_before = readFileOr(&c, def_actions, "");
        for ([_]struct { body: []const u8, label: []const u8 }{
            .{ .body = "# [actions]\n[other]\n", .label = "e :name ignores a commented-out actions header" },
            .{ .body = "[other]\ntext = '[actions]'\n", .label = "e :name ignores an actions header inside a string" },
        }) |case| {
            const body = case.body;
            try writeFile(&c, def_actions, body);
            r = try c.run(&.{":sw2header"});
            const seeded = readFileOr(&c, def_actions, "");
            c.check(r.code == 0 and actions.hasKey(seeded, "actions", "sw2header") and
                std.mem.startsWith(u8, seeded, body), case.label, r);
        }
        try writeFile(&c, def_actions, def_before);
        c.exe = e_exe;
        r = try c.run(&.{":"});
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "ACTION") == null and
            std.mem.eql(u8, readFileOr(&c, def_actions, ""), def_before), "`e :` opens the machine-wide actions file untouched", r);
        Io.Dir.cwd().deleteFile(io, def_actions) catch {};
        r = try c.run(&.{":"});
        c.check(r.code == 0 and std.mem.indexOf(u8, r.err, "created") != null and
            std.mem.indexOf(u8, readFileOr(&c, def_actions, ""), "[actions]") != null, "`e :` seeds _default.toml when it does not exist", r);
        try writeFile(&c, def_actions, def_before);
        c.exe = real_exe;
        r = try c.run(&.{":"});
        c.check(r.code == 0 and std.mem.indexOf(u8, r.err, "created") == null, "a bare `:` from any other command still asks, it does not edit", r);

        // `e <alias> :` on a project with no actions creates the file from the
        // template and opens it - the list form's half of the same convenience.
        // The machine-wide layer is emptied first, because an alias inherits
        // _default's actions and would then have something to list.
        const def_saved = readFileOr(&c, def_actions, "");
        Io.Dir.cwd().deleteFile(io, def_actions) catch {};
        const bare = join(&c, &.{ root, "proj", "bare" });
        try util.mkdirAll(io, bare);
        c.exe = real_exe; // registering is nix's own form, not the e wrapper's
        util.mkdirAll(io, bare) catch {};
        _ = try c.run(&.{ "bare", bare });
        const bare_actions = join(&c, &.{ bare, ".nix", "actions.toml" });
        c.exe = e_exe;
        r = try c.run(&.{ "bare", ":" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.err, "created") != null and
            std.mem.indexOf(u8, readFileOr(&c, bare_actions, ""), "[actions]") != null, "`e <alias> :` seeds actions.toml when there is nothing to list", r);
        // The seeded file is inert, so the alias still has no actions - and the
        // gate does not ask about a file nix just wrote itself.
        c.exe = real_exe;
        r = try c.run(&.{ "bare", ":" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "no actions for") != null and
            std.mem.indexOf(u8, r.err, "--trust") == null, "the seeded template declares nothing and trips no trust prompt", r);
        // Second time round it opens what is there rather than rewriting it: an
        // editor command must never be how you discover nix ate your file.
        try writeFile(&c, bare_actions, "# mine\n[bin]\n");
        c.exe = e_exe;
        r = try c.run(&.{ "bare", ":" });
        c.check(r.code == 0 and std.mem.eql(u8, readFileOr(&c, bare_actions, ""), "# mine\n[bin]\n") and
            std.mem.indexOf(u8, r.err, "created") == null, "`e <alias> :` opens an existing actions.toml untouched", r);
        // And the read-only forms stay read-only: `o`/`r` name the file, they
        // do not write into a repo for having been asked a question.
        Io.Dir.cwd().deleteFile(io, bare_actions) catch {};
        c.exe = real_exe;
        r = try c.run(&.{ "bare", ":" });
        c.check(r.code == 0 and !proc.pathExists(io, bare_actions), "`x <alias> :` with no actions creates nothing", r);
        try writeFile(&c, def_actions, def_saved);

        c.exe = real_exe;
        try c.env.put("EDITOR", "notepad");

        // An unfilled stub is deliberately not runnable: parseTable drops an
        // empty command, so `:name` reports it missing rather than running "".
        r = try c.run(&.{":brandnew"});
        c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "no machine-wide action") != null, "an unfilled stub is not runnable", r);

        // `q` closes the shell above it, so the only thing an automated check
        // can safely exercise is the refusal and the dry run. Here the harness
        // spawns nix directly, so the process above is the e2e runner - not a
        // shell - which is exactly the case the guard exists for.
        const q_exe = join(&c, &.{ root, "q.exe" });
        try writeFile(&c, q_exe, exe_bytes);
        c.exe = q_exe;
        r = try c.run(&.{});
        c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "not a shell") != null, "`q` refuses when the process above is not a shell", r);
        r = try c.run(&.{"--dry-run"});
        c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "not a shell") != null, "`q --dry-run` checks the same guard before naming a target", r);
        r = try c.run(&.{"nonsense"});
        c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "unexpected argument") != null, "`q` takes no alias, so a stray argument is refused", r);
        // The wrapper still answers `--agent` with its own spec, like every
        // other slot - that path must not be swallowed by the --quit rewrite.
        r = try c.run(&.{"--agent"});
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "close the shell") != null, "`q --agent` renders q's own spec", r);
        c.exe = real_exe;

        // A [shortcuts] rename: a wrapper installed under the custom name must
        // desugar to the builtin slot's action, not fall through to `nix <alias>`.
        const show_exe = join(&c, &.{ root, "show.exe" });
        try writeFile(&c, show_exe, exe_bytes);
        try writeFile(&c, join(&c, &.{ home, "config.toml" }), "[shortcuts]\nx = \"show\"\n");
        c.exe = show_exe;
        r = try c.run(&.{ "pa", ":hello" });
        c.exe = real_exe;
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "from-project") != null, "a renamed wrapper ([shortcuts]) desugars via argv0", r);

        // A multi-name slot: `x = ["x", "r"]` — the extra spelling desugars to
        // the same slot.
        const r_exe = join(&c, &.{ root, "r.exe" });
        try writeFile(&c, r_exe, exe_bytes);
        try writeFile(&c, join(&c, &.{ home, "config.toml" }), "[shortcuts]\nx = [\"x\", \"r\"]\n");
        c.exe = r_exe;
        r = try c.run(&.{ "pa", ":hello" });
        c.exe = real_exe;
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "from-project") != null, "a multi-name slot's extra wrapper desugars via argv0", r);

        // The mapping written backwards: `r = "x"` names no builtin slot, so it
        // installs nothing and renames nothing, and doctor must not count it as
        // an active override.
        try writeFile(&c, join(&c, &.{ home, "config.toml" }), "[shortcuts]\nr = \"x\"\n");
        r = try c.run(&.{"--doctor"});
        c.check(std.mem.indexOf(u8, r.out, "shortcut overrides=0") != null, "a [shortcuts] key naming no builtin is not counted as an override", r);
        c.check(std.mem.indexOf(u8, r.out, "names no builtin") != null, "--doctor names the dead [shortcuts] key", r);
        r = try c.run(&.{"--sync"});
        c.check(r.code == 0 and std.mem.indexOf(u8, r.err, "[shortcuts] \"r\" names no builtin") != null, "--sync warns about the dead key without failing", r);

        // A REAL slot given an unusable value stays silent on purpose: the
        // builtin survives under its own name, which is the right outcome, and
        // it must not trip the warning.
        try writeFile(&c, join(&c, &.{ home, "config.toml" }), "[shortcuts]\nx = \"nix\"\n");
        r = try c.run(&.{"--doctor"});
        c.check(std.mem.indexOf(u8, r.out, "names no builtin") == null, "an unusable VALUE on a real slot stays silent", r);
        Io.Dir.cwd().deleteFile(io, join(&c, &.{ home, "config.toml" })) catch {};
    }

    // --- segments ---------------------------------------------------------------
    {
        try writeFile(&c, join(&c, &.{ home, "segments", "pa.toml" }),
            \\[[contexts]]
            \\segment = "docs"
            \\source-template = "/documentation"
            \\
        );
        const expected = join(&c, &.{ pa, "documentation" });
        const r = try c.run(&.{ "docs@pa", "--resolve" });
        c.check(r.code == 0 and pathEql(trim(r.out), expected), "@-segment resolves through its template", r);
        c.check(!proc.pathExists(io, expected), "segmented --resolve does not create the directory", r);
        const ex = try c.run(&.{ "docs@pa", "--exists" });
        c.check(ex.code != 0 and trim(ex.out).len == 0 and std.mem.indexOf(u8, ex.err, "does not exist") != null, "--exists refuses a segment with nothing there", ex);
        try util.mkdirAll(io, expected);
        const ex2 = try c.run(&.{ "docs@pa", "--exists" });
        c.check(ex2.code == 0 and pathEql(trim(ex2.out), expected), "--exists prints a segment that is there", ex2);
        Io.Dir.cwd().deleteTree(io, expected) catch {};

        // shared@ needs no config, and a segments file may still redefine it.
        const sr = try c.run(&.{ "shared@pa", "--resolve" });
        c.check(sr.code == 0 and pathEql(trim(sr.out), join(&c, &.{ pa, ".nix", "shared" })), "shared@ is built in", sr);
        const sn = try c.run(&.{ "shared@.nix", "--resolve" });
        c.check(sn.code == 0 and pathEql(trim(sn.out), join(&c, &.{ home, "shared" })), "shared@.nix is nix's own home's shared folder", sn);
        const su = try c.run(&.{ "shared@.NIX", "--resolve" });
        c.check(su.code == 0 and pathEql(trim(su.out), join(&c, &.{ home, "shared" })), "shared@.NIX matches the built-in alias in any case", su);
        try writeFile(&c, join(&c, &.{ home, "segments", "pa.toml" }), "[[contexts]]\nsegment = \"docs\"\nsource-template = \"/documentation\"\n[[contexts]]\nsegment = \"shared\"\nsource-template = \"/handoff\"\n");
        const so = try c.run(&.{ "shared@pa", "--resolve" });
        c.check(so.code == 0 and pathEql(trim(so.out), join(&c, &.{ pa, "handoff" })), "a segments file overrides the built-in shared@", so);

        try writeFile(&c, join(&c, &.{ home, "segments", "pa.toml" }), "[[contexts]]\nsegment = \"outer\"\nsource-template = \"/foo/\"\n[[contexts]]\nsegment = \"inner\"\nsource-template = \"/bar\"\n");
        const adjacent = try c.run(&.{ "inner@outer@pa", "--resolve" });
        const adjacent_expected = try std.fmt.allocPrint(c.arena, "{s}{c}foo{c}{c}bar", .{ pa, std.fs.path.sep, std.fs.path.sep, std.fs.path.sep });
        c.check(adjacent.code == 0 and std.mem.eql(u8, trim(adjacent.out), adjacent_expected), "ordinary chained templates retain adjacent separators", adjacent);

        // Defining a segment writes config, so an agent's probe must not leave
        // a definition behind for a name nobody authored.
        try c.env.put("NIX_E2E_TTY", "0");
        const r3 = try c.run(&.{ "nosuch@pa", "--resolve" });
        try c.env.put("NIX_E2E_TTY", "1");
        c.check(r3.code != 0 and std.mem.indexOf(u8, readFileOr(&c, join(&c, &.{ home, "segments", "pa.toml" }), ""), "nosuch") == null, "an undefined segment is not auto-defined without a console", r3);
    }

    // --- segment target ---------------------------------------------------------
    // A private per-alias file may point a segment outside the alias (a tool's
    // data folder); a project's own segments file may not.
    {
        try c.env.put("NIX_E2E_DATA", join(&c, &.{ home, "appdata" }));
        try writeFile(&c, join(&c, &.{ home, "segments", "pa.toml" }),
            \\[[contexts]]
            \\segment = "data"
            \\target = "${NIX_E2E_DATA}/pa"
            \\[[contexts]]
            \\segment = "logs"
            \\source-template = "/logs"
            \\
        );
        const r = try c.run(&.{ "data@pa", "--resolve" });
        c.check(r.code == 0 and pathEql(trim(r.out), join(&c, &.{ home, "appdata", "pa" })), "a private segment target leaves the alias", r);
        const r2 = try c.run(&.{ "logs@data@pa", "--resolve" });
        c.check(r2.code == 0 and pathEql(trim(r2.out), join(&c, &.{ home, "appdata", "pa", "logs" })), "segments left of a target build on it", r2);
        const target_logs = join(&c, &.{ home, "appdata", "pa", "logs-match" });
        try util.mkdirAll(io, target_logs);
        try writeFile(&c, join(&c, &.{ home, "segments", "pa.toml" }), "[[contexts]]\nsegment = \"data\"\ntarget = \"${NIX_E2E_DATA}/pa\"\nsource-template = \"/logs-*\"\n");
        const rw = try c.run(&.{ "data@pa", "--resolve" });
        c.check(rw.code == 0 and pathEql(trim(rw.out), target_logs), "a target wildcard searches below the expanded target", rw);

        try writeFile(&c, join(&c, &.{ home, "segments", "pa.toml" }), "[[contexts]]\nsegment = \"data\"\ntarget = \"relative\"\nsource-template = \"/${NIX_E2E_UNBOUND_192}\"\n");
        const rc = try c.run(&.{ "data@pa", "--resolve" });
        c.check(rc.code != 0 and std.mem.indexOf(u8, rc.err, "Unresolved") != null and std.mem.indexOf(u8, rc.err, "not an absolute path") == null, "a static context error decides before target expansion", rc);
        try writeFile(&c, join(&c, &.{ home, "segments", "pa.toml" }), "[[contexts]]\nsegment = \"data\"\ntarget = \"relative\"\nsource-template = \"bad*\"\n");
        const rwc = try c.run(&.{ "data@pa", "--resolve" });
        c.check(rwc.code != 0 and std.mem.indexOf(u8, rwc.err, "must start with `/`") != null and std.mem.indexOf(u8, rwc.err, "not an absolute path") == null, "a wildcard context error decides before target expansion", rwc);

        try writeFile(&c, join(&c, &.{ home, "segments", "pa.toml" }), "[[contexts]]\nsegment = \"data\"\ntarget = \"${NIX_E2E_DATA}/pa\"\n[[contexts]]\nsegment = \"logs\"\nsource-template = \"/logs\"\n");
        const r3 = try c.run(&.{ "data@logs@pa", "--resolve" });
        c.check(r3.code != 0, "a target must sit next to the alias", r3);

        try writeFile(&c, join(&c, &.{ home, "segments", "pa.toml" }), "[[contexts]]\nsegment = \"data\"\nrun = \"src\"\ntarget = \"${NIX_E2E_DATA}/pa\"\n");
        const r5 = try c.run(&.{ "data@pa", "--resolve" });
        c.check(r5.code != 0 and std.mem.indexOf(u8, r5.err, "cannot be combined") != null, "a target refuses a run source it could not use", r5);
        if (c.windowsOnly("a drive-root target keeps its root")) {
            const drive = home[0..2];
            const host_root = try std.fmt.allocPrint(c.arena, "{s}\\", .{drive});
            for ([_]u8{ '/', '\\' }) |sep| {
                const root_target = try std.fmt.allocPrint(c.arena, "{s}{c}", .{ drive, sep });
                const root_config = try std.fmt.allocPrint(c.arena, "[[contexts]]\nsegment = \"root\"\ntarget = '{s}'\nsource-template = \"/nix-e2e-root-child\"\n", .{root_target});
                try writeFile(&c, join(&c, &.{ home, "segments", "pa.toml" }), root_config);
                const r6 = try c.run(&.{ "root@pa", "--resolve" });
                const expected_root_child = try std.fmt.allocPrint(c.arena, "{s}nix-e2e-root-child", .{host_root});
                c.check(r6.code == 0 and pathEql(trim(r6.out), expected_root_child), try std.fmt.allocPrint(c.arena, "a drive-root target ({c}) joins a fragment once", .{sep}), r6);
                const plain_config = try std.fmt.allocPrint(c.arena, "[[contexts]]\nsegment = \"root\"\ntarget = '{s}'\n", .{root_target});
                try writeFile(&c, join(&c, &.{ home, "segments", "pa.toml" }), plain_config);
                const r7 = try c.run(&.{ "root@pa", "--resolve" });
                c.check(r7.code == 0 and pathEql(trim(r7.out), host_root) and std.fs.path.isAbsolute(trim(r7.out)), try std.fmt.allocPrint(c.arena, "a drive-root target ({c}) stays absolute", .{sep}), r7);
                for ([_]struct { source: []const u8, suffix: []const u8, label: []const u8 }{
                    .{ .source = "", .suffix = "bar", .label = "empty" },
                    .{ .source = "source-template = \"/\"\n", .suffix = "\\bar", .label = "slash-only" },
                    .{ .source = "source-template = \"/foo\"\n", .suffix = "foo\\bar", .label = "leading-slash" },
                    .{ .source = "source-template = \"/foo/\"\n", .suffix = "foo\\\\bar", .label = "trailing-slash" },
                    .{ .source = "source-template = \"foo\"\n", .suffix = "foo\\bar", .label = "plain" },
                }) |shape| {
                    const chain_config = try std.fmt.allocPrint(c.arena, "[[contexts]]\nsegment = \"root\"\ntarget = '{s}'\n{s}[[contexts]]\nsegment = \"leaf\"\nsource-template = \"/bar\"\n", .{ root_target, shape.source });
                    try writeFile(&c, join(&c, &.{ home, "segments", "pa.toml" }), chain_config);
                    const chain = try c.run(&.{ "leaf@root@pa", "--resolve" });
                    const chain_expected = try std.fmt.allocPrint(c.arena, "{s}{s}", .{ host_root, shape.suffix });
                    const label = try std.fmt.allocPrint(c.arena, "a drive-root target ({c}) preserves exact chained separators after a {s} fragment", .{ sep, shape.label });
                    c.check(chain.code == 0 and std.mem.eql(u8, trim(chain.out), chain_expected), label, chain);
                }
            }
        }

        try writeFile(&c, join(&c, &.{ home, "segments", "pa.toml" }), "");
        try writeFile(&c, join(&c, &.{ pa, ".nix", "segments.toml" }), "[[contexts]]\nsegment = \"data\"\ntarget = \"${NIX_E2E_DATA}/pa\"\n");
        const r4 = try c.run(&.{ "data@pa", "--resolve" });
        c.check(r4.code != 0 and std.mem.indexOf(u8, r4.err, "honored only") != null, "a project's segments file cannot set a target", r4);
        Io.Dir.cwd().deleteFile(io, join(&c, &.{ pa, ".nix", "segments.toml" })) catch {};
    }

    // --- wildcard segments ------------------------------------------------------
    // The layout is the lookup table: tasks/<client>/<ticket>, ticket numbers
    // unique, and `t:<n>@` finds the client without being told it. Pure
    // directory walking, so unlike a context source it runs on every platform.
    {
        const wt = join(&c, &.{ pa, "wt" });
        for ([_][]const u8{ "A/1", "A/1/attachments/1", "A/3-login", "B/2", "B/30", "C/2025/5", ".hidden/2" }) |d| try util.mkdirAll(io, join(&c, &.{ wt, d }));
        try writeFile(&c, join(&c, &.{ home, "segments", "pa.toml" }),
            \\[[contexts]]
            \\segment = "t"
            \\source-template = "/wt/${client=*}/${t=*}"
            \\
            \\[[contexts]]
            \\segment = "rel"
            \\source-template = "/../*"
            \\
            \\[[contexts]]
            \\segment = "g"
            \\source-template = "/wt/**/${g=*}"
            \\
            \\[[contexts]]
            \\segment = "g1"
            \\depth = "1"
            \\source-template = "/wt/**/${g1=*}"
            \\
        );
        var r = try c.run(&.{ "t:2@pa", "--resolve" });
        c.check(r.code == 0 and pathEql(trim(r.out), join(&c, &.{ wt, "B", "2" })), "a wildcard segment finds the one directory that matches", r);
        r = if (proc.is_windows)
            try c.run(&.{ "t:2@pa", "--run", "cmd", "/c", "echo", "client=%client%" })
        else
            try c.run(&.{ "t:2@pa", "--run", "sh", "-c", "echo client=$client" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "client=B") != null, "a capture reaches the child environment", r);
        // Unattended, so a menu shows its rows instead of opening fzf.
        try c.env.put("NIX_E2E_TTY", "0");
        r = try c.run(&.{ "t:3*@pa", "--resolve" });
        c.check(r.code != 0 and std.mem.indexOf(u8, r.out, "A/3-login") != null and std.mem.indexOf(u8, r.out, "B/30") != null, "several matches print their rows and refuse without a console", r);
        r = try c.run(&.{ "t@pa", "--resolve" });
        c.check(r.code != 0 and std.mem.indexOf(u8, r.out, "A/1") != null and std.mem.indexOf(u8, r.out, ".hidden") == null, "no value lists every match, and `*` skips dot-directories", r);
        try c.env.put("NIX_E2E_TTY", "1");
        r = try c.run(&.{ "t:9@pa", "--resolve" });
        c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "no directory") != null, "no match is an error naming the pattern", r);
        r = try c.run(&.{ "g:5@pa", "--resolve" });
        c.check(r.code == 0 and pathEql(trim(r.out), join(&c, &.{ wt, "C", "2025", "5" })), "`**` finds a folder at any depth", r);
        r = try c.run(&.{ "g:1@pa", "--resolve" });
        c.check(r.code == 0 and pathEql(trim(r.out), join(&c, &.{ wt, "A", "1" })), "`**` never descends into a match, so a ticket's own subfolder is not a second hit", r);
        r = try c.run(&.{ "g1:5@pa", "--resolve" });
        c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "no directory") != null, "`depth` stops `**` from reaching deeper folders", r);
        r = try c.run(&.{ "rel@pa", "--resolve" });
        c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "escaped") != null, "a wildcard pattern cannot search outside its alias", r);
        // A junction to a folder elsewhere is a folder here: people link a
        // client's share into a project on purpose, and `*` must list it.
        if (c.windowsOnly("a `*` segment lists a junction like a folder")) {
            const share = join(&c, &.{ pa, "..", "pa-share" });
            try util.mkdirAll(io, join(&c, &.{ share, "7" }));
            const mk = try c.runCommand(&.{ "cmd", "/c", "mklink", "/J", join(&c, &.{ wt, "D" }), share }, null);
            c.check(mk.code == 0, "the wildcard junction fixture is created", mk);
            if (mk.code == 0) {
                r = try c.run(&.{ "t:7@pa", "--resolve" });
                c.check(r.code == 0 and pathEql(trim(r.out), join(&c, &.{ wt, "D", "7" })), "a `*` segment lists a junction like a folder", r);
            }
        }
        try writeFile(&c, join(&c, &.{ home, "segments", "pa.toml" }), "[[contexts]]\nsegment = \"docs\"\nsource-template = \"/documentation\"\n");
    }

    // --- context sources (run + trust + cache) ------------------------------------
    // Declared project-locally, so it must refuse until approved. The script
    // writes to $NIX_CONTEXT_OUT and prints to stdout, proving the noise on
    // stdout never becomes a variable.
    if (c.windowsOnly("context sources (.cmd fixtures)")) {
        const scripts = join(&c, &.{ pa, ".nix", "scripts" });
        util.mkdirAll(io, scripts) catch {};
        try writeFile(&c, join(&c, &.{ scripts, "lookup.cmd" }),
            \\@echo off
            \\echo client_name=NOT_THIS
            \\>>"%NIX_CONTEXT_OUT%" echo client_name=acme
            \\
        );
        try writeFile(&c, join(&c, &.{ pa, ".nix", "segments.toml" }),
            \\[[contexts]]
            \\segment = "task"
            \\run = "lookup ${task}"
            \\source-template = "/${client_name}/${task}"
            \\
        );
        var r = try c.run(&.{ "task:123@pa", "--resolve" });
        c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "--trust") != null, "an unapproved context source refuses and says how to approve", r);

        const context_editor = join(&c, &.{ root, "context-editor.cmd" });
        try writeFile(&c, context_editor, "@echo off\r\n>\"%NIX_HOME%\\sw2-context-edit.txt\" echo %*\r\n>\"%NIX_HOME%\\sw2-context-edit.done\" echo done\r\n");
        try c.env.put("EDITOR", context_editor);
        r = try c.runAnswering(&.{ "--trust", "pa", "task" }, "e\nn\n");
        _ = try c.runCommand(&.{ "pwsh", "-NoProfile", "-Command", "$limit = [DateTime]::UtcNow.AddSeconds(5); while (-not (Test-Path -LiteralPath (Join-Path $env:NIX_HOME 'sw2-context-edit.done')) -and [DateTime]::UtcNow -lt $limit) { Start-Sleep -Milliseconds 20 }" }, null);
        const edited = try std.mem.replaceOwned(u8, arena, readFileOr(&c, join(&c, &.{ home, "sw2-context-edit.txt" }), ""), "/", "\\");
        c.check(r.code != 0 and std.ascii.findIgnoreCase(edited, join(&c, &.{ pa, ".nix", "segments.toml" })) != null and
            std.ascii.findIgnoreCase(edited, join(&c, &.{ scripts, "lookup.cmd" })) != null and
            std.mem.count(u8, r.err, "opening 2 file(s)") == 1, "context trust opens both declaration and script in one editor", r);
        try c.env.put("EDITOR", "notepad");
        r = try c.trust(&.{ "pa", "task" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "approved") != null, "--trust approves the context source", r);

        const expected = join(&c, &.{ pa, "acme", "123" });
        r = try c.run(&.{ "task:123@pa", "--resolve" });
        c.check(r.code == 0 and pathEql(trim(r.out), expected), "a context source's variable feeds source-template", r);
        // The script echoed client_name=NOT_THIS on stdout; only the
        // $NIX_CONTEXT_OUT value may reach the path.
        c.check(std.mem.indexOf(u8, r.out, "NOT_THIS") == null, "script stdout never becomes a variable", r);

        // Editing the script must invalidate the approval, not just the cache.
        try writeFile(&c, join(&c, &.{ scripts, "lookup.cmd" }),
            \\@echo off
            \\>>"%NIX_CONTEXT_OUT%" echo client_name=other
            \\
        );
        r = try c.run(&.{ "task:123@pa", "--resolve" });
        c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "--trust") != null, "editing the script re-arms the trust gate", r);
    }

    // --- named producers (issue #3) -----------------------------------------------
    // The producer and its script are central (the machine owner's), so a
    // project file that merely `uses` it is inert data and needs no approval.
    if (c.windowsOnly("named producers (.cmd fixtures)")) {
        util.mkdirAll(io, join(&c, &.{ home, "scripts" })) catch {};
        try writeFile(&c, join(&c, &.{ home, "scripts", "ticket.cmd" }),
            \\@echo off
            \\>>"%NIX_CONTEXT_OUT%" echo client_name=acme
            \\
        );
        try writeFile(&c, join(&c, &.{ home, "segments.toml" }),
            \\[[producers]]
            \\name = "ticket"
            \\run = "ticket ${t}"
            \\
        );
        // Two aliases, one producer, two different path shapes.
        try writeFile(&c, join(&c, &.{ home, "segments", "pa.toml" }),
            \\[[contexts]]
            \\segment = "t"
            \\uses = "ticket"
            \\source-template = "/${client_name}/${t}"
            \\
        );
        try writeFile(&c, join(&c, &.{ pb, ".nix", "segments.toml" }),
            \\[[contexts]]
            \\segment = "t"
            \\uses = "ticket"
            \\source-template = "/tickets/${t}-${client_name}"
            \\
        );
        var r = try c.run(&.{ "t:9@pa", "--resolve" });
        c.check(r.code == 0 and pathEql(trim(r.out), join(&c, &.{ pa, "acme", "9" })), "a context resolves through a named producer", r);

        r = try c.run(&.{ "t:9@pb", "--resolve" });
        c.check(
            r.code == 0 and pathEql(trim(r.out), join(&c, &.{ pb, "tickets", "9-acme" })),
            "a project-local context reuses a central producer with its own shape, unapproved",
            r,
        );

        // A project shipping its OWN producer still hits the ledger.
        try writeFile(&c, join(&c, &.{ pb, ".nix", "segments.toml" }),
            \\[[producers]]
            \\name = "own"
            \\run = "ticket ${t}"
            \\
            \\[[contexts]]
            \\segment = "t"
            \\uses = "own"
            \\source-template = "/${client_name}"
            \\
        );
        r = try c.run(&.{ "t:9@pb", "--resolve" });
        c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "--trust") != null, "a project-declared producer still needs approval", r);
    }

    // --- read-only --resolve ------------------------------------------------------
    {
        const pc = join(&c, &.{ root, "proj", "pc" });
        util.mkdirAll(io, pc) catch {};
        _ = try c.run(&.{ "pc", pc });
        try Io.Dir.cwd().deleteDir(io, pc);
        const r = try c.run(&.{ "pc", "--resolve" });
        c.check(r.code == 0 and pathEql(trim(r.out), pc) and !proc.pathExists(io, pc), "--resolve never re-creates a deleted dir", r);

        // With nobody to ask, a vanished dir is an error that names the alias, not a new
        // empty folder the next write lands in.
        try c.env.put("NIX_E2E_TTY", "0");
        const r2 = try c.run(&.{ "pc", "--run", "echo", "ran" });
        try c.env.put("NIX_E2E_TTY", "1");
        c.check(r2.code != 0 and !proc.pathExists(io, pc) and std.mem.indexOf(u8, r2.out, "ran") == null and
            std.mem.indexOf(u8, r2.err, "\"pc\" points at") != null, "a registered dir that is gone is not re-created without a console", r2);
    }

    // --- removals -------------------------------------------------------------------
    {
        _ = try c.run(&.{ "pb", "--remove" });
        const r = try c.run(&.{ "pb", "--resolve" });
        c.check(r.code != 0, "a removed alias no longer resolves", r);
    }

    // --- --agent specs -----------------------------------------------------------------
    {
        var r = try c.run(&.{"--agent"});
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "# nix agent specs") != null and
            std.mem.indexOf(u8, r.out, "`g`") != null, "--agent lists the topics", r);

        r = try c.run(&.{ "--agent", "y" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "# y <alias> [pat]") != null and
            std.mem.indexOf(u8, r.out, "Agent safety: user-surface") != null and
            std.mem.indexOf(u8, r.out, "Safe form:") != null, "--agent y renders the full spec", r);

        // Concept topics are addressable, and system ones with or without dashes.
        r = try c.run(&.{ "--agent", "actions" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "actions.toml") != null, "--agent actions renders a concept topic", r);
        r = try c.run(&.{ "--agent", "list" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "--list-names") != null, "--agent list resolves the dashless form", r);

        r = try c.run(&.{ "--agent", "nosuchtopic" });
        c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "no agent spec") != null, "--agent rejects an unknown topic", r);
    }

    // --- --no-prompt: the pickers print instead of blocking -----------------------------
    // These are the first tests of the search commands at all: with fzf in the
    // pipeline they would hang the harness waiting for a keypress.
    {
        try writeFile(&c, join(&c, &.{ pa, "haystack.txt" }), "alpha\nneedle-here\nomega\n");
        if (proc.is_windows) {
            // Invalid images make a cwd lookup fail without running any code.
            try writeFile(&c, join(&c, &.{ pa, "fd.exe" }), "not an executable");
            try writeFile(&c, join(&c, &.{ pa, "rg.exe" }), "not an executable");
        }
        defer if (proc.is_windows) {
            Io.Dir.cwd().deleteFile(io, join(&c, &.{ pa, "fd.exe" })) catch {};
            Io.Dir.cwd().deleteFile(io, join(&c, &.{ pa, "rg.exe" })) catch {};
        };

        if (c.has("fd")) {
            var r = try c.run(&.{ "pa", "--no-prompt", "--find", "haystack" });
            c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "haystack.txt") != null and
                std.mem.indexOf(u8, r.out, "\x1b[") == null, "--no-prompt --find prints uncoloured rows", r);

            r = try c.run(&.{ "pa", "--no-prompt", "--find", "zzznomatchzzz" });
            c.check(r.code == 1 and std.mem.indexOf(u8, r.err, "no matches") != null, "--no-prompt --find reports no matches with exit 1", r);
        } else {
            c.skip("--no-prompt --find prints uncoloured rows", "fd");
            c.skip("--no-prompt --find reports no matches with exit 1", "fd");
        }

        if (c.has("rg")) {
            var r = try c.run(&.{ "pa", "--no-prompt", "--grep", "needle-here" });
            c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "haystack.txt") != null and
                std.mem.indexOf(u8, r.out, "needle-here") != null and
                std.mem.indexOf(u8, r.out, "\x1b[") == null, "--no-prompt --grep prints uncoloured file:line:text", r);

            r = try c.run(&.{ "pa", "--no-prompt", "--grep", "zzznomatchzzz" });
            c.check(r.code == 1 and std.mem.indexOf(u8, r.err, "no matches") != null, "--no-prompt --grep reports no matches with exit 1", r);
        } else {
            c.skip("--no-prompt --grep prints uncoloured file:line:text", "rg");
            c.skip("--no-prompt --grep reports no matches with exit 1", "rg");
        }
    }

    // --- configured search folders and path-aware fd patterns --------------------------
    {
        const repo = join(&c, &.{ root, "crazy-repo" });
        try writeFile(&c, join(&c, &.{ repo, ".gitignore" }), "/.nix/shared/\nnode_modules/\n");
        if (c.has("git")) {
            const init_git = try c.runCommand(&.{ "git", "init", "--quiet", repo }, null);
            c.check(init_git.code == 0, "search fixture is a git repository", init_git);
        } else c.skip("search fixture is a git repository", "git");
        try writeFile(&c, join(&c, &.{ repo, ".nix", "shared", "x", "hidden-x.txt" }), "needle\n");
        try writeFile(&c, join(&c, &.{ repo, "node_modules", "ignored-x.txt" }), "needle\n");
        try writeFile(&c, join(&c, &.{ repo, ".hidden", "secret-x.txt" }), "needle\n");
        try writeFile(&c, join(&c, &.{ repo, "src", "main.zig" }), "needle\n");
        try writeFile(&c, join(&c, &.{ repo, "src", "crazy.txt" }), "plain\n");
        try writeFile(&c, join(&c, &.{ repo, "notes", "crazy", "b.md" }), "plain\n");
        try writeFile(&c, join(&c, &.{ repo, "Readme.md" }), "plain\n");
        try writeFile(&c, join(&c, &.{ repo, "Docs", "Readme.md" }), "plain\n");
        try writeFile(&c, join(&c, &.{ repo, "readme-old", "x.txt" }), "plain\n");
        try writeFile(&c, join(&c, &.{ repo, "notes.md" }), "plain\n");
        try writeFile(&c, join(&c, &.{ repo, "docs2", "notes-old.md" }), "plain\n");
        try writeFile(&c, join(&c, &.{ repo, "--help", "-dash.txt" }), "-needle\n");
        const registered = try c.run(&.{ "s1", repo });
        c.check(registered.code == 0, "search fixture alias registered", registered);
        const cfg_path = join(&c, &.{ home, "config.toml" });
        const had_config = proc.pathExists(io, cfg_path);
        const old_config = if (had_config) readFileOr(&c, cfg_path, "") else "";
        defer {
            if (had_config) {
                writeFile(&c, cfg_path, old_config) catch {};
            } else {
                Io.Dir.cwd().deleteFile(io, cfg_path) catch {};
            }
        }
        if (c.has("fd") and c.has("git")) {
            var r = try c.run(&.{ "s1", "--no-prompt", "--find", "x" });
            c.check(r.code == 0 and hasLine(r.out, try searchExpected(&c, ".nix/shared/x/hidden-x.txt")) and
                std.mem.indexOf(u8, r.out, "node_modules") == null and std.mem.indexOf(u8, r.out, ".hidden") == null and
                std.mem.indexOf(u8, r.out, ".git") == null, "f includes configured hidden folder without other ignored trees", r);
            const Case = struct { pat: []const u8, yes: []const []const u8, no: []const []const u8 = &.{} };
            const cases = [_]Case{
                .{ .pat = "crazy", .yes = &.{ "notes/crazy/b.md", "src/crazy.txt" }, .no = &.{ "Readme.md", "src/main.zig" } },
                .{ .pat = "/readme", .yes = &.{ "Readme.md", "Docs/Readme.md", "readme-old/x.txt" } },
                .{ .pat = "Readme", .yes = &.{ "Readme.md", "Docs/Readme.md" }, .no = &.{"readme-old/x.txt"} },
                .{ .pat = "src/main", .yes = &.{"src/main.zig"} },
                .{ .pat = "^src", .yes = &.{ "src/main.zig", "src/crazy.txt" }, .no = &.{"notes/crazy/b.md"} },
                .{ .pat = "^notes", .yes = &.{ "notes.md", "notes/crazy/b.md" } },
                .{ .pat = "b\\.md$", .yes = &.{"notes/crazy/b.md"} },
                .{ .pat = "/notes", .yes = &.{ "docs2/notes-old.md", "notes.md", "notes/crazy/b.md" } },
            };
            for (cases) |case| {
                r = try c.run(&.{ "s1", "--no-prompt", "--find", case.pat });
                var ok = r.code == 0;
                for (case.yes) |path| ok = ok and hasLine(r.out, try searchExpected(&c, path));
                for (case.no) |path| ok = ok and !hasLine(r.out, try searchExpected(&c, path));
                c.check(ok, try std.fmt.allocPrint(arena, "fd pattern {s} matches relative names and paths", .{case.pat}), r);
            }
            r = try c.run(&.{ "s1", "--no-prompt", "--find", "zzznomatchzzz" });
            c.check(r.code == 1, "merged f returns 1 with no rows", r);
            try writeFile(&c, cfg_path, "[search.alias]\ns1 = []\n");
            r = try c.run(&.{ "s1", "--no-prompt", "--find", "hidden-x" });
            c.check(r.code == 1 and !hasLine(r.out, try searchExpected(&c, ".nix/shared/x/hidden-x.txt")), "per-alias empty list replaces default", r);
            try writeFile(&c, cfg_path, "[search]\ninclude = ['missing-folder']\n");
            r = try c.run(&.{ "s1", "--no-prompt", "--find", "hidden-x" });
            c.check(r.code == 1 and std.mem.indexOf(u8, r.err, "invalid") == null, "missing extra folder is skipped silently", r);
            try writeFile(&c, cfg_path, "[search]\ninclude = ['.nix/shared', '../outside', 5]\n");
            r = try c.run(&.{ "s1", "--no-prompt", "--find", "hidden-x" });
            c.check(r.code == 0 and hasLine(r.out, try searchExpected(&c, ".nix/shared/x/hidden-x.txt")) and
                std.mem.indexOf(u8, r.err, "../outside") != null and std.mem.indexOf(u8, r.err, "5") != null, "invalid search entries warn and valid entries remain", r);
            r = try c.run(&.{"--doctor"});
            c.check(std.mem.indexOf(u8, r.out, "Search") != null and std.mem.indexOf(u8, r.out, "../outside") != null and
                std.mem.indexOf(u8, r.out, "5") != null, "doctor reports effective search list and rejected entries", r);
            try writeFile(&c, cfg_path, "[search]\ninclude = ['src']\n");
            r = try c.run(&.{ "s1", "--no-prompt", "--find", "main" });
            c.check(r.code == 0 and std.mem.count(u8, r.out, try searchExpected(&c, "src/main.zig")) == 1, "visible extra folder rows are deduplicated", r);
            try writeFile(&c, cfg_path, "[search]\ninclude = ['--help']\n");
            r = try c.run(&.{ "s1", "--no-prompt", "--find", "-dash" });
            c.check(r.code == 0 and std.mem.count(u8, r.out, try searchExpected(&c, "--help/-dash.txt")) == 1, "dash-leading folder and fd query remain data", r);
        } else c.skip("configured fd folder and relative path searches", "fd and git");
        if (c.has("rg") and c.has("git")) {
            try writeFile(&c, cfg_path, "[search]\ninclude = ['.nix/shared']\n");
            var r = try c.run(&.{ "s1", "--no-prompt", "--grep", "needle" });
            c.check(r.code == 0 and std.mem.indexOf(u8, r.out, try searchExpected(&c, ".nix/shared/x/hidden-x.txt:1:needle")) != null and
                std.mem.indexOf(u8, r.out, "node_modules") == null and std.mem.indexOf(u8, r.out, ".hidden") == null, "g includes configured hidden folder without other ignored trees", r);
            r = try c.run(&.{ "s1", "--no-prompt", "--grep", "-needle" });
            c.check(r.code == 0 and std.mem.indexOf(u8, r.out, try searchExpected(&c, "--help/-dash.txt:1:-needle")) != null, "dash-leading grep query remains a pattern", r);
            r = try c.run(&.{ "s1", "--no-prompt", "--grep", "zzznomatchzzz" });
            c.check(r.code == 1, "merged g returns 1 with no rows", r);
            const bad = try c.run(&.{ "--search-producer", "grep", repo, "1", ".nix/shared", "1", "2", "rg", "--invalid-s1-option" });
            c.check(bad.code == 2, "merged producer returns 2 for a failing lister", bad);
        } else c.skip("configured grep folder search", "rg and git");
        const rga_ready = if (c.has("rga")) try c.runCommand(&.{ "rga", "--rga-list-adapters" }, null) else RunResult{ .code = 1, .out = "", .err = "" };
        if (rga_ready.code == 0 and c.has("git")) {
            try writeFile(&c, cfg_path, "[search]\ninclude = ['.nix/shared']\n");
            const r = try c.run(&.{ "s1", "--no-prompt", "--grep", "needle", "--all" });
            c.check(r.code == 0 and std.mem.indexOf(u8, r.out, try searchExpected(&c, ".nix/shared/x/hidden-x.txt:1:needle")) != null, "g --all includes configured hidden folder", r);
        } else c.skip("configured rga folder search", "working rga and git");
        if (c.windowsOnly("closing the merged producer kills child and grandchild") and c.has("powershell")) {
            try writeFile(&c, join(&c, &.{ repo, "grand.ps1" }), "Start-Sleep -Seconds 30\n");
            try writeFile(&c, join(&c, &.{ repo, "child.ps1" }), "$grand = Start-Process -FilePath powershell -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-File','grand.ps1' -WindowStyle Hidden -PassThru\n" ++
                "Set-Content -LiteralPath child.pid -Value $PID\n" ++
                "Set-Content -LiteralPath grand.pid -Value $grand.Id\n" ++
                "$i = 0\nwhile ($true) { Write-Output \"src/$i.txt\"; $i++ }\n");
            const err_file = try Io.Dir.cwd().createFile(io, join(&c, &.{ repo, "producer.err" }), .{});
            var producer = try std.process.spawn(io, .{
                .argv = &.{ c.exe, "--search-producer", "find", repo, "1", "src", "1", "6", "powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "child.ps1" },
                .cwd = .{ .path = repo },
                .stdin = .ignore,
                .stdout = .pipe,
                // A file, not a pipe: a Debug build traces the closed-pipe error
                // to stderr, and an undrained pipe would block the producer.
                .stderr = .{ .file = err_file },
            });
            var row_buf: [256]u8 = undefined;
            var row_iov = [_][]u8{row_buf[0..]};
            const first_len = producer.stdout.?.readStreaming(io, &row_iov) catch 0;
            producer.stdout.?.close(io);
            producer.stdout = null;
            err_file.close(io);
            const exited = exitsWithin(&producer, 5000);
            if (exited) _ = producer.wait(io) catch {} else producer.kill(io);
            const producer_err = readFileOr(&c, join(&c, &.{ repo, "producer.err" }), "");
            const child_pid = readFileOr(&c, join(&c, &.{ repo, "child.pid" }), "");
            const grand_pid = readFileOr(&c, join(&c, &.{ repo, "grand.pid" }), "");
            const child_alive = processAlive(child_pid);
            const grand_alive = processAlive(grand_pid);
            c.check(first_len > 0 and exited and child_pid.len > 0 and grand_pid.len > 0 and !child_alive and !grand_alive, "closing the merged producer kills child and grandchild", .{ .code = if (exited) 0 else 1, .out = try std.fmt.allocPrint(arena, "first={d}, child_pid={s}, grand_pid={s}, child_alive={}, grand_alive={}", .{ first_len, trim(child_pid), trim(grand_pid), child_alive, grand_alive }), .err = producer_err });
        }
    }

    // --- $NIX_HOME never touches the machine's persistent PATH --------------------------
    // This harness runs --sync and --init against a scratch home, which must
    // never append <scratch>/bin to the user's REAL registry PATH. The guard is
    // store.isRelocatedHome; these are the checks that keep it.
    if (c.windowsOnly("the registry user PATH under $NIX_HOME")) {
        // The absent string is the POSITIVE report, not the substring "added" -
        // the note itself says "NOT added", so a naive check passes for the
        // wrong reason on the very message it is meant to be reading.
        var r = try c.run(&.{"--sync"});
        c.check(r.code == 0 and std.mem.indexOf(u8, r.err, "NOT added to your user PATH") != null and
            std.mem.indexOf(u8, r.err, "to your user PATH (new shells") == null, "--sync under $NIX_HOME refuses to touch the user PATH", r);
        r = try c.run(&.{"--init"});
        c.check(std.mem.indexOf(u8, r.err, "NOT added to your user PATH") != null and
            std.mem.indexOf(u8, r.err, "to your user PATH (new shells") == null, "--init under $NIX_HOME refuses to touch the user PATH", r);
    }

    // --- install lifecycle (release checklist sections 2 and 3) ---
    if (c.windowsOnly("--init preserves the registry PATH and PowerShell profiles")) {
        const docs_result = try c.runCommand(&.{ "pwsh", "-NoProfile", "-Command", "[Environment]::GetFolderPath('MyDocuments')" }, null);
        if (docs_result.code != 0 or trim(docs_result.out).len == 0) return error.DocumentsPathUnavailable;
        const documents = trim(docs_result.out);
        const profile_paths = [_][]const u8{
            join(&c, &.{ documents, "WindowsPowerShell", "profile.ps1" }),
            join(&c, &.{ documents, "WindowsPowerShell", "Microsoft.PowerShell_profile.ps1" }),
            join(&c, &.{ documents, "PowerShell", "profile.ps1" }),
            join(&c, &.{ documents, "PowerShell", "Microsoft.PowerShell_profile.ps1" }),
        };
        const profile_names = [_][]const u8{
            "the WindowsPowerShell all-hosts profile",
            "the WindowsPowerShell current-host profile",
            "the PowerShell all-hosts profile",
            "the PowerShell current-host profile",
        };
        var profiles_before: [profile_paths.len]ProfileState = undefined;
        for (profile_paths, 0..) |path, i| profiles_before[i] = try profileState(&c, path);
        const path_before = try registryPath(&c);
        const init_result = try c.run(&.{"--init"});
        const path_after = try registryPath(&c);
        c.check(init_result.code == 0, "--init succeeds under a relocated NIX_HOME", init_result);
        c.check(sameRegistryPath(path_before, path_after), "--init leaves the raw registry PATH, kind, and existence unchanged", init_result);
        for (profile_paths, profile_names, 0..) |path, name, i| {
            const after = try profileState(&c, path);
            c.check(std.meta.eql(profiles_before[i], after), try std.fmt.allocPrint(arena, "--init leaves {s} unchanged", .{name}), init_result);
        }

        const bin_dir = join(&c, &.{ home, "bin" });
        for (config.builtinShortcuts()) |shortcut| {
            const wrapper = join(&c, &.{ bin_dir, try std.fmt.allocPrint(arena, "{s}.exe", .{shortcut.custom}) });
            c.check(proc.pathExists(io, wrapper), try std.fmt.allocPrint(arena, "--init installs the {s} wrapper", .{shortcut.custom}), init_result);
        }
        c.check(proc.pathExists(io, join(&c, &.{ bin_dir, "nix.exe" })), "--init installs the canonical nix entry point", init_result);
        const real_exe = c.exe;
        for ([_]struct { name: []const u8, own_spec: []const u8 }{
            .{ .name = "x", .own_spec = "run a command at the alias dir" },
            .{ .name = "g", .own_spec = "ripgrep search under the alias dir" },
            .{ .name = "q", .own_spec = "close the shell you typed it in" },
        }) |slot| {
            c.exe = join(&c, &.{ bin_dir, try std.fmt.allocPrint(arena, "{s}.exe", .{slot.name}) });
            const r = try c.run(&.{"--agent"});
            c.exe = real_exe;
            c.check(r.code == 0 and std.mem.indexOf(u8, r.out, slot.own_spec) != null, try std.fmt.allocPrint(arena, "the installed {s} wrapper dispatches to its own agent spec", .{slot.name}), r);
        }

        const sync_before = try registryPath(&c);
        const sync_result = try c.run(&.{"--sync"});
        const sync_after = try registryPath(&c);
        c.check(sync_result.code == 0 and sameRegistryPath(sync_before, sync_after), "--sync leaves the raw registry PATH, kind, and existence unchanged", sync_result);
    }

    {
        const guide = join(&c, &.{ home, "AGENTS.md" });
        try writeFile(&c, guide, "e2e-guide-sentinel\n");
        var r = try c.run(&.{"--init"});
        c.check(r.code == 0 and std.mem.indexOf(u8, readFileOr(&c, guide, ""), "e2e-guide-sentinel") == null and
            std.mem.indexOf(u8, readFileOr(&c, guide, ""), "# nix directory aliases - agent guide") != null, "--init regenerates the installed agent guide", r);
        try writeFile(&c, guide, "e2e-guide-sentinel\n");
        r = try c.run(&.{"--sync"});
        c.check(r.code == 0 and std.mem.indexOf(u8, readFileOr(&c, guide, ""), "e2e-guide-sentinel") == null and
            std.mem.indexOf(u8, readFileOr(&c, guide, ""), "# nix directory aliases - agent guide") != null, "--sync regenerates an edited agent guide", r);
        try Io.Dir.cwd().deleteFile(io, guide);
        r = try c.run(&.{"--sync"});
        c.check(r.code == 0 and std.mem.indexOf(u8, readFileOr(&c, guide, ""), "# nix directory aliases - agent guide") != null, "--sync recreates a missing agent guide", r);
        c.check(std.mem.indexOf(u8, readFileOr(&c, guide, ""), "nix --agent jobs") != null and
            std.mem.indexOf(u8, readFileOr(&c, guide, ""), "# nix: uses=N") != null, "the generated guide teaches script handoffs", r);
        if (c.windowsOnly("--sync installs the w wrapper and records its name")) {
            const manifest = join(&c, &.{ home, "wrappers.toml" });
            c.check(proc.pathExists(io, join(&c, &.{ home, "bin", "w.exe" })) and
                std.mem.indexOf(u8, readFileOr(&c, manifest, ""), "w = 'w'") != null, "--sync installs w.exe and records w in wrappers.toml", r);
        }
    }

    if (c.windowsOnly("--sync manages renamed and invalid shortcuts")) {
        const config_path = join(&c, &.{ home, "config.toml" });
        const had_config = proc.pathExists(io, config_path);
        const saved_config = readFileOr(&c, config_path, "");
        defer {
            if (had_config) {
                writeFile(&c, config_path, saved_config) catch {};
            } else Io.Dir.cwd().deleteFile(io, config_path) catch {};
        }
        const bin_dir = join(&c, &.{ home, "bin" });
        const g_exe = join(&c, &.{ bin_dir, "g.exe" });
        const search_exe = join(&c, &.{ bin_dir, "search.exe" });
        const find2_exe = join(&c, &.{ bin_dir, "find2.exe" });
        try writeFile(&c, config_path, "[shortcuts]\ng = \"search\"\n");
        var r = try c.run(&.{"--sync"});
        c.check(r.code == 0 and proc.pathExists(io, search_exe) and !proc.pathExists(io, g_exe), "--sync installs a renamed shortcut and removes its old spelling", r);
        try writeFile(&c, config_path, "[shortcuts]\ng = \"find2\"\n");
        r = try c.run(&.{"--sync"});
        c.check(r.code == 0 and proc.pathExists(io, find2_exe) and !proc.pathExists(io, search_exe), "--sync removes a shortcut's previous custom spelling", r);
        try writeFile(&c, config_path, "[shortcuts]\n");
        r = try c.run(&.{"--sync"});
        c.check(r.code == 0 and proc.pathExists(io, g_exe) and !proc.pathExists(io, find2_exe), "--sync restores the builtin shortcut after its override is removed", r);
        try writeFile(&c, config_path, "[shortcuts]\ng = \"nul\"\n");
        r = try c.run(&.{"--sync"});
        c.check(r.code == 0 and proc.pathExists(io, g_exe), "a DOS device shortcut name installs no file and keeps the builtin", r);
        try writeFile(&c, config_path, "[shortcuts]\ng = \"bad/name\"\n");
        r = try c.run(&.{"--sync"});
        c.check(r.code == 0 and proc.pathExists(io, g_exe) and !proc.pathExists(io, join(&c, &.{ bin_dir, "bad", "name.exe" })), "a shortcut name with a path separator installs no file and keeps the builtin", r);
        const real_exe = c.exe;
        c.exe = g_exe;
        r = try c.run(&.{"--agent"});
        c.exe = real_exe;
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "ripgrep search under the alias dir") != null, "the builtin search wrapper still dispatches after invalid overrides", r);
    }

    if (c.windowsOnly("--sync replaces a wrapper while its old image runs")) {
        const x_exe = join(&c, &.{ home, "bin", "x.exe" });
        const exe_bytes = try Io.Dir.cwd().readFileAlloc(io, c.exe, arena, .unlimited);
        const old_bytes = try arena.alloc(u8, exe_bytes.len + 4);
        @memcpy(old_bytes[0..exe_bytes.len], exe_bytes);
        @memcpy(old_bytes[exe_bytes.len..], "old!");
        try writeFile(&c, x_exe, old_bytes);
        const real_exe = c.exe;
        c.exe = x_exe;
        var r = try c.run(&.{"--agent"});
        c.exe = real_exe;
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "run a command at the alias dir") != null, "an executable wrapper with trailing bytes still runs", r);

        const started_file = join(&c, &.{ pa, "e2e-wrapper-started.txt" });
        const finished_file = join(&c, &.{ pa, "e2e-wrapper-finished.txt" });
        // The old image keeps running until the test creates this file, after
        // the --sync checks below.
        const release_file = join(&c, &.{ pa, "e2e-wrapper-release.txt" });
        for ([_][]const u8{ started_file, finished_file, release_file }) |f| Io.Dir.cwd().deleteFile(io, f) catch {};
        defer for ([_][]const u8{ started_file, finished_file, release_file }) |f| Io.Dir.cwd().deleteFile(io, f) catch {};
        const command = "Set-Content -LiteralPath 'e2e-wrapper-started.txt' -Value started; while (-not (Test-Path -LiteralPath 'e2e-wrapper-release.txt')) { Start-Sleep -Milliseconds 50 }; Set-Content -LiteralPath 'e2e-wrapper-finished.txt' -Value finished";
        var child = try std.process.spawn(io, .{
            .argv = &.{ x_exe, "pa", "pwsh", "-NoProfile", "-Command", command },
            .cwd = .{ .path = c.work },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
            .environ_map = c.env,
        });
        defer if (child.id != null) child.kill(io);
        const started_at = Io.Clock.awake.now(io).nanoseconds;
        while (!proc.pathExists(io, started_file) and Io.Clock.awake.now(io).nanoseconds - started_at < 10 * std.time.ns_per_s) {
            try io.sleep(.{ .nanoseconds = 100 * std.time.ns_per_ms }, .awake);
        }
        const started = proc.pathExists(io, started_file);
        c.check(started, "the old x wrapper starts its long-running command", null);
        if (started) {
            r = try c.run(&.{"--sync"});
            c.check(r.code == 0, "--sync succeeds while an old wrapper is running", r);
            c.check(std.mem.eql(u8, readFileOr(&c, x_exe, ""), exe_bytes), "--sync installs a complete current x wrapper beside the running image", r);
            var stale_complete = true;
            var bin_dir = try Io.Dir.cwd().openDir(io, join(&c, &.{ home, "bin" }), .{ .iterate = true });
            defer bin_dir.close(io);
            var iter = bin_dir.iterate();
            while (try iter.next(io)) |entry| {
                if (!std.mem.startsWith(u8, entry.name, "x.exe.") or !std.mem.endsWith(u8, entry.name, ".stale")) continue;
                const parked = join(&c, &.{ home, "bin", entry.name });
                if (!std.mem.eql(u8, readFileOr(&c, parked, ""), old_bytes)) stale_complete = false;
            }
            c.check(stale_complete, "--sync leaves only complete parked x wrapper images", r);
            c.exe = x_exe;
            const fresh = try c.run(&.{"--agent"});
            c.exe = real_exe;
            c.check(fresh.code == 0 and std.mem.indexOf(u8, fresh.out, "run a command at the alias dir") != null, "a fresh x wrapper invocation works while the old one finishes", fresh);
            try writeFile(&c, release_file, "go\n");
            const finish_wait = Io.Clock.awake.now(io).nanoseconds;
            while (!proc.pathExists(io, finished_file) and Io.Clock.awake.now(io).nanoseconds - finish_wait < 15 * std.time.ns_per_s) {
                try io.sleep(.{ .nanoseconds = 100 * std.time.ns_per_ms }, .awake);
            }
            const finished = proc.pathExists(io, finished_file);
            if (!finished) child.kill(io);
            const term: ?std.process.Child.Term = if (finished) try child.wait(io) else null;
            const exited_ok = if (term) |t| switch (t) {
                .exited => |code| code == 0,
                else => false,
            } else false;
            c.check(finished and exited_ok, "the old wrapper finishes and writes its marker after --sync", null);
        }
    }

    // --- context source bounds (issue #15) ---------------------------------------------
    // Everything a source returns is kept: it lands in the arena, is written to
    // contexts-cache.toml (rewritten whole on every put), and is exported into
    // the environment of whatever runs next. Refused rather than truncated - a
    // partially read answer can produce a path that looks right.
    if (c.windowsOnly("context source bounds (.cmd fixtures)")) {
        const pg = join(&c, &.{ root, "proj", "pg" });
        util.mkdirAll(io, pg) catch {};
        _ = try c.run(&.{ "pg", pg });
        const scripts = join(&c, &.{ pg, ".nix", "scripts" });
        util.mkdirAll(io, scripts) catch {};
        try writeFile(&c, join(&c, &.{ pg, ".nix", "segments.toml" }),
            \\[[contexts]]
            \\segment = "big"
            \\run = "flood ${big}"
            \\source-template = "/${who}"
            \\
        );

        // A well-behaved source still works: the bound must not be so eager
        // that it refuses the case the feature exists for.
        try writeFile(&c, join(&c, &.{ scripts, "flood.cmd" }),
            \\@echo off
            \\>>"%NIX_CONTEXT_OUT%" echo who=fine
            \\
        );
        _ = try c.trust(&.{ "pg", "big" });
        var r = try c.run(&.{ "big:1@pg", "--resolve" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "fine") != null, "a small context answer is unaffected by the bounds", r);

        // One oversized VALUE: refused, and the variable is named.
        try writeFile(&c, join(&c, &.{ scripts, "flood.cmd" }), try std.fmt.allocPrint(arena,
            \\@echo off
            \\>>"%NIX_CONTEXT_OUT%" echo who={s}
            \\
        , .{&@as([5000]u8, @splat('x'))}));
        _ = try c.trust(&.{ "pg", "big" });
        r = try c.run(&.{ "big:1@pg", "--resolve" });
        c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "who") != null and
            std.mem.indexOf(u8, r.err, "limit") != null, "an oversized context value is refused, naming the variable", r);

        // Too MANY variables: refused before any of them reach the environment.
        var many: std.ArrayList(u8) = .empty;
        try many.appendSlice(arena, "@echo off\r\n");
        for (0..100) |i| try many.print(arena, ">>\"%NIX_CONTEXT_OUT%\" echo k{d}=v\r\n", .{i});
        try writeFile(&c, join(&c, &.{ scripts, "flood.cmd" }), many.items);
        _ = try c.trust(&.{ "pg", "big" });
        r = try c.run(&.{ "big:1@pg", "--resolve" });
        c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "variables") != null and
            std.mem.indexOf(u8, r.err, "limit") != null, "too many context variables is refused", r);

        // A declared secret (#51). It is an ordinary variable everywhere except
        // the two places a credential must not reach.
        try writeFile(&c, join(&c, &.{ pg, ".nix", "segments.toml" }),
            \\[[contexts]]
            \\segment = "vault"
            \\run = "fetch ${vault}"
            \\source-template = "/${who}"
            \\cache = "1h"
            \\
        );
        try writeFile(&c, join(&c, &.{ scripts, "fetch.cmd" }),
            \\@echo off
            \\>>"%NIX_CONTEXT_OUT%" echo who=fine
            \\>>"%NIX_CONTEXT_OUT%" echo secret:VAULT_TOKEN=s.abc123
            \\
        );
        _ = try c.trust(&.{ "pg", "vault" });
        r = try c.run(&.{ "vault:1@pg", "--resolve" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "fine") != null, "a secret variable does not disturb the path it helped resolve", r);

        // The cache is plaintext, so a result carrying one is not written at
        // all - caching the rest would hand back a result missing its token.
        const cache_body = readFileOr(&c, join(&c, &.{ home, "contexts-cache.toml" }), "");
        c.check(std.mem.indexOf(u8, cache_body, "s.abc123") == null and
            std.mem.indexOf(u8, cache_body, "VAULT_TOKEN") == null, "a declared secret never reaches contexts-cache.toml", null);
        // …and the refusal is stated, because the source asked for caching.
        c.check(std.mem.indexOf(u8, r.err, "not cached") != null, "a source that asked for caching is told why it did not get it", r);

        // It still reaches the child environment: withholding it there would
        // break the case the marker exists to make safe.
        util.mkdirAll(io, join(&c, &.{ pg, "fine" })) catch {};
        r = if (proc.is_windows)
            try c.run(&.{ "vault:1@pg", "--run", "cmd", "/c", "echo tok=%VAULT_TOKEN%" })
        else
            try c.run(&.{ "vault:1@pg", "--run", "sh", "-c", "echo tok=$VAULT_TOKEN" });
        c.check(std.mem.indexOf(u8, r.out, "tok=s.abc123") != null, "a declared secret still reaches the command's environment", r);
    }

    // --- candidate menus (issue #19) ---------------------------------------------------
    // A source that returns several blocks turns the segment into a menu. The
    // picker itself is interactive and cannot be driven here; what these check
    // is everything around it - that one block resolves directly,
    // that several are offered and refused unattended, that an inline value
    // never prompts, and that the list survives a cache round-trip.
    if (c.windowsOnly("candidate menus (.cmd fixtures)")) {
        const pm = join(&c, &.{ root, "proj", "pm" });
        util.mkdirAll(io, pm) catch {};
        _ = try c.run(&.{ "pm", pm });
        const scripts = join(&c, &.{ pm, ".nix", "scripts" });
        util.mkdirAll(io, scripts) catch {};
        try writeFile(&c, join(&c, &.{ pm, ".nix", "segments.toml" }),
            \\[[contexts]]
            \\segment = "ticket"
            \\run = "tickets ${ticket}"
            \\source-template = "/${client_name}/${task}"
            \\cache = "10m"
            \\
        );
        // With a value: answer that one. Without: offer the open tickets.
        try writeFile(&c, join(&c, &.{ scripts, "tickets.cmd" }),
            \\@echo off
            \\if "%NIX_SEGMENT_VALUE%"=="" goto menu
            \\>>"%NIX_CONTEXT_OUT%" echo task=%NIX_SEGMENT_VALUE%
            \\>>"%NIX_CONTEXT_OUT%" echo client_name=acme
            \\goto done
            \\:menu
            \\>>"%NIX_CONTEXT_OUT%" echo _display=PROJ-123  Fix login flow
            \\>>"%NIX_CONTEXT_OUT%" echo task=123
            \\>>"%NIX_CONTEXT_OUT%" echo client_name=acme
            \\>>"%NIX_CONTEXT_OUT%" echo ---
            \\>>"%NIX_CONTEXT_OUT%" echo _display=PROJ-140  Rate limiter
            \\>>"%NIX_CONTEXT_OUT%" echo task=140
            \\>>"%NIX_CONTEXT_OUT%" echo client_name=initech
            \\:done
            \\
        );
        _ = try c.trust(&.{ "pm", "ticket" });

        // An inline value never prompts - it is the deterministic form, and the
        // one agents are told to use.
        var r = try c.run(&.{ "ticket:123@pm", "--resolve" });
        c.check(r.code == 0 and std.mem.indexOf(u8, trim(r.out), "acme") != null and
            std.mem.indexOf(u8, trim(r.out), "123") != null, "an inline value resolves without a menu", r);

        // Several candidates, nothing to answer with: rows on stdout, refusal on
        // stderr, no path. The same show-and-refuse contract every picker has.
        r = try c.run(&.{ "--no-prompt", "ticket@pm", "--resolve" });
        c.check(r.code != 0 and std.mem.indexOf(u8, r.out, "PROJ-123  Fix login flow") != null and
            std.mem.indexOf(u8, r.out, "PROJ-140  Rate limiter") != null, "several candidates print their rows", r);
        c.check(std.mem.indexOf(u8, r.err, "picking one is interactive") != null and
            std.mem.indexOf(u8, r.err, "ticket:<value>@<alias>") != null, "…and name the inline form as the way through", r);

        // The LIST round-trips through the cache: two sections, both displays,
        // read back in the order the source produced them.
        const cache_body = readFileOr(&c, join(&c, &.{ home, "contexts-cache.toml" }), "");
        // The second block lands in its own `<key>~1` section, which is what
        // lets one write replace a whole result however many blocks it has.
        c.check(std.mem.indexOf(u8, cache_body, "PROJ-123") != null and
            std.mem.indexOf(u8, cache_body, "PROJ-140") != null and
            std.mem.indexOf(u8, cache_body, "~1]") != null, "a candidate list is cached as one section per block", null);
        r = try c.run(&.{ "--no-prompt", "ticket@pm", "--resolve" });
        const first = std.mem.indexOf(u8, r.out, "PROJ-123  Fix login flow");
        const second = std.mem.indexOf(u8, r.out, "PROJ-140  Rate limiter");
        c.check(first != null and second != null and first.? < second.?, "the cached list replays in the source's order", r);

        // One block resolves directly - the format is a superset.
        try writeFile(&c, join(&c, &.{ scripts, "tickets.cmd" }),
            \\@echo off
            \\>>"%NIX_CONTEXT_OUT%" echo task=7
            \\>>"%NIX_CONTEXT_OUT%" echo client_name=solo
            \\
        );
        _ = try c.trust(&.{ "pm", "ticket" });
        r = try c.run(&.{ "ticket@pm", "--resolve" });
        c.check(r.code == 0 and std.mem.indexOf(u8, trim(r.out), "solo") != null, "a single candidate resolves with no menu at all", r);

        // A menu that declares a secret is not cached - the #19/#51 decision.
        try writeFile(&c, join(&c, &.{ scripts, "tickets.cmd" }),
            \\@echo off
            \\>>"%NIX_CONTEXT_OUT%" echo task=1
            \\>>"%NIX_CONTEXT_OUT%" echo client_name=acme
            \\>>"%NIX_CONTEXT_OUT%" echo secret:VAULT_TOKEN=s.menu
            \\>>"%NIX_CONTEXT_OUT%" echo ---
            \\>>"%NIX_CONTEXT_OUT%" echo task=2
            \\>>"%NIX_CONTEXT_OUT%" echo client_name=initech
            \\
        );
        _ = try c.trust(&.{ "pm", "ticket" });
        r = try c.run(&.{ "--no-prompt", "ticket@pm", "--resolve" });
        const after = readFileOr(&c, join(&c, &.{ home, "contexts-cache.toml" }), "");
        c.check(std.mem.indexOf(u8, after, "s.menu") == null and
            std.mem.indexOf(u8, after, "VAULT_TOKEN") == null, "a menu carrying a secret is not cached at all", r);
    }

    // --- crossings (issue #38) ---------------------------------------------------------
    // The per-feature walk above proves each feature alone; this checks where
    // actions, provenance, env and [bin] MEET, end to end. Own aliases, so nothing here depends on
    // state an earlier section left behind.
    {
        const ka = join(&c, &.{ root, "proj", "ka" });
        const kb = join(&c, &.{ root, "proj", "kb" });
        util.mkdirAll(io, ka) catch {};
        _ = try c.run(&.{ "ka", ka });
        util.mkdirAll(io, kb) catch {};
        _ = try c.run(&.{ "kb", kb });

        const show = if (proc.is_windows)
            "shown = \"echo who=[%WHO%] only=[%ONLY_KB%] amb=[%AMBIENT%]\""
        else
            "shown = \"echo who=[$WHO] only=[$ONLY_KB] amb=[$AMBIENT]\"";
        try writeActions(&c, "ka", ka, try std.fmt.allocPrint(arena, "[actions]\n{s}\n", .{show}));
        try writeActions(&c, "kb", kb, try std.fmt.allocPrint(arena, "[actions]\n{s}\n", .{show}));

        // Central layers (no trust gate on ~/.nix), one key shared and one that
        // exists for kb alone - the leak, if there is one, is ONLY_KB surviving
        // into ka's link.
        try writeFile(&c, join(&c, &.{ home, "env", "ka.toml" }), "[env]\nWHO = \"ka\"\n");
        try writeFile(&c, join(&c, &.{ home, "env", "kb.toml" }), "[env]\nWHO = \"kb\"\nONLY_KB = \"leaked\"\n");

        // The ambient environment is the base a project's env.toml sits on:
        // unrelated variables survive, and a name env.toml sets is overridden
        // rather than merged.
        try c.env.put("AMBIENT", "from-shell");
        try c.env.put("WHO", "from-shell");
        var r = try c.run(&.{ "kb", "--run", ":shown" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "amb=[from-shell]") != null, "an ambient variable reaches the command untouched", r);
        c.check(std.mem.indexOf(u8, r.out, "who=[kb]") != null, "env.toml overrides an ambient variable of the same name", r);

        // A context source's answer outranks static configuration, which is the
        // documented order in aliasRunEnv (env.toml, then ctx_vars) and the
        // reason the two injections are separate.
        const kb_scripts = join(&c, &.{ kb, ".nix", "scripts" });
        util.mkdirAll(io, kb_scripts) catch {};
        if (proc.is_windows) {
            try writeFile(&c, join(&c, &.{ kb_scripts, "whois.cmd" }),
                \\@echo off
                \\>>"%NIX_CONTEXT_OUT%" echo WHO=from-context
                \\
            );
        } else {
            try writeFile(&c, join(&c, &.{ kb_scripts, "whois.sh" }), "#!/bin/sh\necho WHO=from-context >>\"$NIX_CONTEXT_OUT\"\n");
        }
        try writeFile(&c, join(&c, &.{ kb, ".nix", "segments.toml" }),
            \\[[contexts]]
            \\segment = "at"
            \\run = "whois ${at}"
            \\source-template = "/"
            \\
        );
        _ = try c.trust(&.{ "kb", "at" });
        r = try c.run(&.{ "at:x@kb", "--run", ":shown" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "who=[from-context]") != null, "a context variable outranks env.toml for the same name", r);
        // And it does not persist: the next run of the same alias, with no
        // segment, is back to the configured value.
        r = try c.run(&.{ "kb", "--run", ":shown" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "who=[kb]") != null and
            std.mem.indexOf(u8, r.out, "from-context") == null, "a context variable does not outlive the run that produced it", r);
        try c.env.put("AMBIENT", "");
        try c.env.put("WHO", "");

        // Provenance under composition. Reaching a project INDIRECTLY must gate
        // exactly as reaching it directly does - the gate lives on the file, not
        // on how the user happened to arrive at it.
        //
        // Approval is per ACTION, not per file. Adding a sibling action leaves
        // :shown's own line untouched, so :shown stays approved and only the new
        // one is unapproved.
        try writeFile(&c, join(&c, &.{ kb, ".nix", "actions.toml" }), try std.fmt.allocPrint(arena, "[actions]\n{s}\nextra = \"echo added-later\"\n", .{show}));
        r = try c.run(&.{ "kb", "--run", ":shown" });
        c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "who=[kb]") != null, "a sibling action does not re-arm an approved one", r);
        // The sibling itself arrived unapproved, and is gated on its own.
        r = try c.run(&.{ "kb", "--run", ":extra" });
        c.check(r.code != 0 and std.mem.indexOf(u8, r.out, "added-later") == null and
            std.mem.indexOf(u8, r.err, "--trust") != null, "an action added to an approved file is still gated", r);
        // Editing the action's OWN command re-arms it - that is what approval is of.
        try writeFile(&c, join(&c, &.{ kb, ".nix", "actions.toml" }), "[actions]\nshown = \"echo rewritten\"\n");
        r = try c.run(&.{ "kb", "--run", ":shown" });
        c.check(r.code != 0 and std.mem.indexOf(u8, r.out, "rewritten") == null and
            std.mem.indexOf(u8, r.err, "--trust") != null, "an edited action re-arms its own gate", r);
        // A revert to previously-approved text is NOT trust: re-approval
        // supersedes the old row rather than leaving it valid forever, so a
        // `git checkout` back to an approved version still has to be answered.
        try writeFile(&c, join(&c, &.{ kb, ".nix", "actions.toml" }), try std.fmt.allocPrint(arena, "[actions]\n{s}\n", .{show}));
        _ = try c.trust(&.{"kb"});
        try writeFile(&c, join(&c, &.{ kb, ".nix", "actions.toml" }), "[actions]\nshown = \"echo rewritten\"\n");
        _ = try c.trust(&.{"kb"});
        try writeFile(&c, join(&c, &.{ kb, ".nix", "actions.toml" }), try std.fmt.allocPrint(arena, "[actions]\n{s}\n", .{show}));
        r = try c.run(&.{ "kb", "--run", ":shown" });
        c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "--trust") != null, "reverting to once-approved bytes does not restore trust", r);
        _ = try c.trust(&.{"kb"});

        // The same crossing through a [bin] export: the installed exe is a copy
        // of nix that looks its action up at run time, so an edit to the
        // project's actions.toml after install must re-arm the gate there too -
        // otherwise `[bin]` would be a way to launder unapproved project code
        // into a bare global command.
        try writeActions(&c, "kb", kb, try std.fmt.allocPrint(arena, "[actions]\n{s}\n\n[bin]\nkbshow = \":shown\"\n", .{show}));
        r = try c.run(&.{"--sync-bin"});
        const kbshow = join(&c, &.{ home, "bin", if (proc.is_windows) "kbshow.exe" else "kbshow" });
        if (r.code == 0 and proc.pathExists(io, kbshow)) {
            const saved_exe = c.exe;
            c.exe = kbshow;
            r = try c.run(&.{});
            c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "who=[kb]") != null, "an exported action runs as a bare global command", r);
            // Re-arm by editing the ACTION the export resolves through - a
            // comment elsewhere in the file is not this action's business, but
            // its own command line is. Otherwise `[bin]` would be a way to
            // launder unapproved project code into a bare global command.
            c.exe = saved_exe;
            try writeFile(&c, join(&c, &.{ kb, ".nix", "actions.toml" }), "[actions]\nshown = \"echo laundered\"\n\n[bin]\nkbshow = \":shown\"\n");
            c.exe = kbshow;
            r = try c.run(&.{});
            c.check(r.code != 0 and std.mem.indexOf(u8, r.err, "--trust") != null and
                std.mem.indexOf(u8, r.out, "who=[kb]") == null, "an edited project re-arms the gate behind its [bin] export", r);
            c.exe = saved_exe;
            _ = try c.trust(&.{"kb"});
        } else {
            c.skip("an exported action runs as a bare global command", "a successful --sync-bin");
            c.skip("an edited project re-arms the gate behind its [bin] export", "a successful --sync-bin");
        }

        // Leave nothing behind: --doctor below reports on the whole store.
        Io.Dir.cwd().deleteFile(io, join(&c, &.{ home, "env", "ka.toml" })) catch {};
        Io.Dir.cwd().deleteFile(io, join(&c, &.{ home, "env", "kb.toml" })) catch {};
    }

    // --- private paste hooks ---------------------------------------------------------
    if (c.windowsOnly("paste hooks use Windows script fixtures and Job Objects")) {
        const target = join(&c, &.{ root, "paste-target" });
        const hooks_file = join(&c, &.{ home, "hooks.toml" });
        const hook_dir = join(&c, &.{ home, "hooks" });
        const hook_file = join(&c, &.{ hook_dir, "namer.cmd" });
        const hook_temp = join(&c, &.{ root, "hook-temp" });
        const old_temp = if (c.env.get("TEMP")) |v| try arena.dupe(u8, v) else null;
        try util.mkdirAll(io, target);
        try util.mkdirAll(io, hook_dir);
        try util.mkdirAll(io, hook_temp);
        try c.env.put("TEMP", hook_temp);
        defer {
            if (old_temp) |v| {
                c.env.put("TEMP", v) catch {};
            } else {
                _ = c.env.orderedRemove("TEMP");
            }
        }
        _ = try c.run(&.{ "ph", target });
        const body = "first\r\nsecond\r\n";
        var r = try hookPaste(&c, clip, body, null);
        c.check(hookSavedDefault(&c, r, target, body), "text paste without hooks.toml keeps the timestamped md save", r);
        r = try c.run(&.{"--doctor"});
        const none_section = pasteDoctorSection(r.out);
        c.check(std.mem.count(u8, none_section, "\n") == 1 and
            std.mem.indexOf(u8, none_section, "none configured") != null, "doctor reports one info row without hooks.toml", r);

        const cfg =
            \\[hook.namer]
            \\run = '.nix:hooks/namer.cmd'
            \\[paste]
            \\ph = 'namer'
        ;
        try writeFile(&c, hooks_file, cfg);
        try writeFile(&c, hook_file,
            \\@echo off
            \\> "%NIX_HOOK_RESULT%" echo {"version":1,"status":"ok","outputs":[{"name":"logs/app.log"}]}
            \\
        );
        r = try hookPaste(&c, clip, body, null);
        c.check(hookSavedAt(&c, r, join(&c, &.{ target, "logs", "app.log" }), body), "hook names a nested output and preserves CRLF bytes", r);
        c.check(try hookStageEmpty(&c, hook_temp), "staging is removed after hook success", null);
        r = try hookPaste(&c, clip, body, null);
        c.check(hookSavedAt(&c, r, join(&c, &.{ target, "logs", "app-1.log" }), body), "a repeated hook name uses uniquePath once", r);
        c.check(std.mem.indexOfScalar(u8, trim(r.out), '/') == null and
            std.mem.indexOfScalar(u8, trim(readFileOr(&c, clip, "")), '/') == null, "nested hook name prints and copies a host-separator path after suffixing", r);

        try writeFile(&c, hook_file,
            \\@echo off
            \\> "%NIX_HOOK_RESULT%" echo {"version":1,"status":"ok","outputs":[{"name":"notes/draft"}]}
            \\
        );
        r = try hookPaste(&c, clip, body, null);
        c.check(hookSavedAt(&c, r, join(&c, &.{ target, "notes", "draft.md" }), body), "hook name without an extension gains md", r);

        try writeFile(&c, hook_file,
            \\@echo off
            \\> "%NIX_HOOK_RESULT%" echo {"version":1,"status":"decline"}
            \\
        );
        r = try hookPaste(&c, clip, body, null);
        c.check(hookSavedDefault(&c, r, target, body) and r.err.len == 0, "decline saves the default without a warning", r);

        const failures = [_][]const u8{
            "@echo off\r\nexit /b 7\r\n",
            "@echo off\r\n> \"%NIX_HOOK_RESULT%\" echo bad-json\r\n",
            "@echo off\r\n> \"%NIX_HOOK_RESULT%\" echo {\"version\":1,\"status\":\"ok\",\"outputs\":[{},{}]}\r\n",
            "@echo off\r\n> \"%NIX_HOOK_RESULT%\" echo {\"version\":1,\"status\":\"ok\",\"outputs\":[{\"name\":\"../x\"}]}\r\n",
            "@echo off\r\n> \"%NIX_HOOK_RESULT%\" echo {\"version\":1,\"status\":\"ok\",\"outputs\":[{\"name\":\"x\",\"extra\":\"y\"}]}\r\n",
        };
        const failure_labels = [_][]const u8{
            "nonzero hook exit",    "invalid result JSON", "two outputs",
            "escaping output name", "unknown result key",
        };
        for (failures, failure_labels) |script, label| {
            try writeFile(&c, hook_file, script);
            r = try hookPaste(&c, clip, body, null);
            c.check(hookSavedDefault(&c, r, target, body) and
                std.mem.count(u8, r.err, "paste hook \"namer\" failed:") == 1, label, r);
        }
        c.check(try hookStageEmpty(&c, hook_temp), "staging is removed after hook failures", null);

        const marker = join(&c, &.{ hook_temp, "marker.txt" });
        try writeFile(&c, hook_file,
            \\@echo off
            \\> "%TEMP%\marker.txt" echo ran
            \\> "%NIX_HOOK_RESULT%" echo {"version":1,"status":"decline"}
            \\
        );
        try writeFile(&c, hooks_file,
            \\[hook.namer]
            \\run = '.nix:hooks/namer.cmd'
            \\[paste]
            \\"*" = 'namer'
            \\ph = 'off'
        );
        r = try hookPaste(&c, clip, body, null);
        c.check(hookSavedDefault(&c, r, target, body) and !proc.pathExists(io, marker), "alias off overrides the fallback hook", r);

        try writeFile(&c, hooks_file, cfg);
        Io.Dir.cwd().deleteFile(io, marker) catch {};
        r = try hookPaste(&c, clip, body, "typed.md");
        c.check(hookSavedAt(&c, r, join(&c, &.{ target, "typed.md" }), body) and
            proc.pathExists(io, marker), "typed paste name runs the hook", r);
        r = try hookPaste(&c, clip, body, "drafts/today");
        c.check(hookSavedAt(&c, r, join(&c, &.{ target, "drafts", "today.md" }), body), "typed nested name saves under its subdirectory", r);
        r = try hookPaste(&c, clip, body, "drafts/today");
        c.check(hookSavedAt(&c, r, join(&c, &.{ target, "drafts", "today-1.md" }), body) and
            std.mem.indexOfScalar(u8, trim(r.out), '/') == null and
            std.mem.indexOfScalar(u8, trim(readFileOr(&c, clip, "")), '/') == null, "typed nested name prints and copies a host-separator path after suffixing", r);

        const request_copy = join(&c, &.{ hook_temp, "hook-request.json" });
        try writeFile(&c, hook_file,
            \\@echo off
            \\copy /y "%NIX_HOOK_REQUEST%" "%TEMP%\hook-request.json" >nul
            \\> "%NIX_HOOK_RESULT%" echo {"version":1,"status":"decline"}
            \\
        );
        try writeFile(&c, hooks_file,
            \\[hook.namer]
            \\run = '.nix:hooks/namer.cmd'
            \\sample_lines = 1
            \\[paste]
            \\ph = 'namer'
        );
        const request_input = "first\nsecond";
        r = try hookPaste(&c, clip, request_input, null);
        const request_raw = readFileOr(&c, request_copy, "");
        const request: ?std.json.Value = std.json.parseFromSliceLeaky(std.json.Value, arena, request_raw, .{}) catch null;
        const request_ok = if (request) |v| blk: {
            if (v != .object) break :blk false;
            const a = v.object.get("alias") orelse break :blk false;
            const kind = v.object.get("kind") orelse break :blk false;
            const name = v.object.get("default_name") orelse break :blk false;
            const sample = v.object.get("sample") orelse break :blk false;
            const truncated = v.object.get("truncated") orelse break :blk false;
            const lines = v.object.get("lines") orelse break :blk false;
            const bytes = v.object.get("bytes") orelse break :blk false;
            break :blk a == .string and std.mem.eql(u8, a.string, "ph") and
                kind == .string and std.mem.eql(u8, kind.string, "text") and
                name == .string and std.mem.endsWith(u8, name.string, ".md") and
                sample == .string and std.mem.eql(u8, sample.string, "first\n") and
                truncated == .bool and truncated.bool and lines == .integer and lines.integer == 2 and
                bytes == .integer and bytes.integer == request_input.len;
        } else false;
        c.check(hookSavedDefault(&c, r, target, request_input) and request_ok, "request JSON carries alias, kind, default name, byte and sample fields", r);

        const late_script = join(&c, &.{ hook_temp, "late.cmd" });
        const late_marker = join(&c, &.{ hook_temp, "late.txt" });
        try writeFile(&c, late_script,
            \\@echo off
            \\ping -n 4 127.0.0.1 >nul
            \\> "%TEMP%\late.txt" echo late
            \\
        );
        try writeFile(&c, hook_file,
            \\@echo off
            \\start "" /b cmd /d /c call "%TEMP%\late.cmd"
            \\ping -n 6 127.0.0.1 >nul
            \\
        );
        try writeFile(&c, hooks_file,
            \\[hook.namer]
            \\run = '.nix:hooks/namer.cmd'
            \\timeout = 1
            \\[paste]
            \\ph = 'namer'
        );
        const started = Io.Clock.awake.now(io).nanoseconds;
        r = try hookPaste(&c, clip, body, null);
        const elapsed = Io.Clock.awake.now(io).nanoseconds - started;
        c.check(hookSavedDefault(&c, r, target, body) and elapsed < 4 * std.time.ns_per_s and
            std.mem.count(u8, r.err, "paste hook \"namer\" failed:") == 1, "timeout returns promptly and uses the default save", r);
        Io.sleep(io, .{ .nanoseconds = 4 * std.time.ns_per_s }, .awake) catch {};
        c.check(!proc.pathExists(io, late_marker) and try hookStageEmpty(&c, hook_temp), "timeout kills descendants and removes staging", null);

        const untrusted = join(&c, &.{ target, "untrusted.cmd" });
        try writeFile(&c, untrusted,
            \\@echo off
            \\> "%NIX_HOOK_RESULT%" echo {"version":1,"status":"decline"}
            \\
        );
        try writeFile(&c, hooks_file,
            \\[hook.namer]
            \\run = 'ph:untrusted.cmd'
            \\[paste]
            \\ph = 'namer'
        );
        try c.env.put("NIX_E2E_TTY", "0");
        r = try hookPaste(&c, clip, body, null);
        try c.env.put("NIX_E2E_TTY", "1");
        c.check(hookSavedDefault(&c, r, target, body) and
            std.mem.indexOf(u8, r.err, "--trust ph") != null and
            std.mem.count(u8, r.err, "paste hook \"namer\" failed:") == 1, "an unapproved hook outside home refuses without a console", r);

        try writeFile(&c, hook_file,
            \\@echo off
            \\set "arg=%~1"
            \\> "%TEMP%\hook-args.txt" set arg
            \\> "%NIX_HOOK_RESULT%" echo {"version":1,"status":"decline"}
            \\
        );
        try writeFile(&c, hooks_file,
            \\[hook.namer]
            \\run = '.nix:hooks/namer.cmd'
            \\args = ['hello & %TEMP%']
            \\[paste]
            \\ph = 'namer'
        );
        r = try hookPaste(&c, clip, body, null);
        c.check(hookSavedDefault(&c, r, target, body) and
            std.mem.eql(u8, trim(readFileOr(&c, join(&c, &.{ hook_temp, "hook-args.txt" }), "")), "arg=hello & %TEMP%"), "cmd hook receives one argument with space, ampersand and percent unchanged", r);

        const ps1 = join(&c, &.{ hook_dir, "namer.ps1" });
        try writeFile(&c, ps1,
            \\[System.IO.File]::WriteAllText($env:NIX_HOOK_RESULT, '{"version":1,"status":"ok","outputs":[{"name":"from-ps1.json"}]}')
            \\
        );
        try writeFile(&c, hooks_file,
            \\[hook.namer]
            \\run = '.nix:hooks/namer.ps1'
            \\[paste]
            \\ph = 'namer'
        );
        r = try hookPaste(&c, clip, body, null);
        c.check(hookSavedAt(&c, r, join(&c, &.{ target, "from-ps1.json" }), body), "ps1 hook launches through PowerShell and names JSON", r);

        const replacement = "replacement\r\nraw:\xe9\r\n";
        try writeFile(&c, join(&c, &.{ hook_temp, "replacement.dat" }), replacement);
        try writeFile(&c, hooks_file, cfg);
        try writeFile(&c, hook_file,
            \\@echo off
            \\copy /b "%TEMP%\replacement.dat" out.txt >nul
            \\> "%NIX_HOOK_RESULT%" echo {"version":1,"status":"ok","outputs":[{"file":"out.txt"}]}
            \\
        );
        r = try hookPaste(&c, clip, body, null);
        c.check(hookSavedDefault(&c, r, target, replacement), "hook file replaces text with exact CRLF and raw bytes", r);

        try writeFile(&c, hook_file,
            \\@echo off
            \\copy /b "%TEMP%\replacement.dat" out.txt >nul
            \\> "%NIX_HOOK_RESULT%" echo {"version":1,"status":"ok","outputs":[{"name":"both.bin","file":"out.txt"}]}
            \\
        );
        r = try hookPaste(&c, clip, body, null);
        c.check(hookSavedAt(&c, r, join(&c, &.{ target, "both.bin" }), replacement), "hook file and name both apply", r);

        try writeFile(&c, hook_file,
            \\@echo off
            \\type nul > out.txt
            \\> "%NIX_HOOK_RESULT%" echo {"version":1,"status":"ok","outputs":[{"name":"empty.bin","file":"out.txt"}]}
            \\
        );
        r = try hookPaste(&c, clip, body, null);
        const empty_path = join(&c, &.{ target, "empty.bin" });
        c.check(hookSavedAt(&c, r, empty_path, "") and proc.pathExists(io, empty_path), "zero-byte hook output is saved as an empty file", r);

        for ([_][]const u8{ "missing.txt", "input.txt", "INPUT.TXT", "sub\\x", "outdir" }) |file_name| {
            const result_json = try std.json.Stringify.valueAlloc(arena, .{ .version = 1, .status = "ok", .outputs = .{.{ .file = file_name }} }, .{});
            const script = try std.mem.concat(arena, u8, &.{ "@echo off\r\n", if (std.mem.eql(u8, file_name, "outdir")) "mkdir outdir\r\n" else "", "> \"%NIX_HOOK_RESULT%\" echo ", result_json, "\r\n" });
            try writeFile(&c, hook_file, script);
            r = try hookPaste(&c, clip, body, null);
            const label = try std.fmt.allocPrint(arena, "invalid hook file {s} falls back with clipboard bytes", .{file_name});
            c.check(hookSavedDefault(&c, r, target, body) and
                std.mem.count(u8, r.err, "paste hook \"namer\" failed:") == 1, label, r);
        }

        const size_cfg =
            \\[hook.namer]
            \\run = '.nix:hooks/namer.cmd'
            \\max_output_mb = 1
            \\[paste]
            \\ph = 'namer'
        ;
        try writeFile(&c, hooks_file, size_cfg);
        const large = try arena.alloc(u8, 1048577);
        @memset(large, 'A');
        large[1048576] = 'B';
        try writeFile(&c, join(&c, &.{ hook_temp, "one-mib.dat" }), large[0..1048576]);
        try writeFile(&c, join(&c, &.{ hook_temp, "over-mib.dat" }), large);
        try writeFile(&c, hook_file,
            \\@echo off
            \\copy /b "%TEMP%\one-mib.dat" out.txt >nul
            \\> "%NIX_HOOK_RESULT%" echo {"version":1,"status":"ok","outputs":[{"name":"size-ok.bin","file":"out.txt"}]}
            \\
        );
        r = try hookPaste(&c, clip, body, null);
        c.check(hookSavedAt(&c, r, join(&c, &.{ target, "size-ok.bin" }), large[0..1048576]), "hook output at max_output_mb saves exactly", r);
        try writeFile(&c, hook_file,
            \\@echo off
            \\copy /b "%TEMP%\over-mib.dat" out.txt >nul
            \\> "%NIX_HOOK_RESULT%" echo {"version":1,"status":"ok","outputs":[{"name":"size-too-big.bin","file":"out.txt"}]}
            \\
        );
        r = try hookPaste(&c, clip, body, null);
        c.check(hookSavedDefault(&c, r, target, body) and
            std.mem.count(u8, r.err, "paste hook \"namer\" failed:") == 1 and
            !proc.pathExists(io, join(&c, &.{ target, "size-too-big.bin" })), "hook output above max_output_mb falls back without partial save", r);

        const abort_target = join(&c, &.{ root, "abort-target" });
        try util.mkdirAll(io, abort_target);
        const abort_registration = try c.run(&.{ "phabort", abort_target });
        c.check(abort_registration.code == 0, "abort fixture registers its empty target", abort_registration);
        const notify_marker = join(&c, &.{ hook_temp, "on-paste-marker.txt" });
        try writeFile(&c, join(&c, &.{ home, "config.toml" }), "[notify]\non_paste = \"cmd /d /c echo fired>%TEMP%\\on-paste-marker.txt\"\n");
        const abort_cfg =
            \\[hook.namer]
            \\run = '.nix:hooks/namer.cmd'
            \\on_failure = 'abort'
            \\[paste]
            \\phabort = 'namer'
        ;
        try writeFile(&c, hooks_file, abort_cfg);
        try writeFile(&c, hook_file, "@echo off\r\nexit /b 7\r\n");
        r = try hookPasteAlias(&c, "phabort", clip, body, null);
        c.check(try hookAborted(&c, r, abort_target, clip, body, notify_marker, hook_temp), "abort on nonzero exit leaves destination, clipboard, and notifier untouched", r);

        try writeFile(&c, hooks_file,
            \\[hook.namer]
            \\run = '.nix:hooks/namer.cmd'
            \\timeout = 1
            \\on_failure = 'abort'
            \\[paste]
            \\phabort = 'namer'
        );
        try writeFile(&c, hook_file, "@echo off\r\nping -n 4 127.0.0.1 >nul\r\n");
        r = try hookPasteAlias(&c, "phabort", clip, body, null);
        c.check(try hookAborted(&c, r, abort_target, clip, body, notify_marker, hook_temp), "abort on timeout saves nothing", r);

        try writeFile(&c, hooks_file,
            \\[hook.namer]
            \\unknown = 1
            \\on_failure = 'abort'
            \\run = '.nix:hooks/namer.cmd'
            \\[paste]
            \\phabort = 'namer'
        );
        r = try hookPasteAlias(&c, "phabort", clip, body, null);
        c.check(try hookAborted(&c, r, abort_target, clip, body, notify_marker, hook_temp), "abort policy applies before an unknown hook key", r);

        try writeFile(&c, hooks_file,
            \\[hook.namer]
            \\run = '.nix:hooks/namer.cmd'
            \\on_failure = 'maybe'
            \\[paste]
            \\phabort = 'namer'
        );
        r = try hookPasteAlias(&c, "phabort", clip, body, null);
        c.check(try hookAborted(&c, r, abort_target, clip, body, notify_marker, hook_temp), "unreadable failure policy aborts", r);

        try writeFile(&c, hooks_file, abort_cfg);
        try writeFile(&c, hook_file,
            \\@echo off
            \\> "%NIX_HOOK_RESULT%" echo {"version":1,"status":"decline"}
            \\
        );
        r = try hookPasteAlias(&c, "phabort", clip, body, null);
        c.check(hookSavedDefault(&c, r, abort_target, body) and r.err.len == 0 and
            proc.pathExists(io, notify_marker), "decline under abort policy saves clipboard text and fires on_paste", r);
        Io.Dir.cwd().deleteFile(io, join(&c, &.{ home, "config.toml" })) catch {};

        try writeFile(&c, hooks_file, cfg);
        try writeFile(&c, hook_file,
            \\@echo off
            \\copy /y "%NIX_HOOK_REQUEST%" "%TEMP%\hook-request.json" >nul
            \\copy /b "%TEMP%\replacement.dat" out.txt >nul
            \\> "%NIX_HOOK_RESULT%" echo {"version":1,"status":"ok","outputs":[{"name":"other.md","file":"out.txt"}]}
            \\
        );
        r = try hookPaste(&c, clip, body, "x.md");
        c.check(hookSavedAt(&c, r, join(&c, &.{ target, "x.md" }), replacement) and
            !proc.pathExists(io, join(&c, &.{ target, "other.md" })), "typed name wins over hook name while file content applies", r);
        const typed_raw = readFileOr(&c, request_copy, "");
        const typed_request: ?std.json.Value = std.json.parseFromSliceLeaky(std.json.Value, arena, typed_raw, .{}) catch null;
        const typed_ok = if (typed_request) |v| blk: {
            if (v != .object) break :blk false;
            const value = v.object.get("typed_name") orelse break :blk false;
            break :blk value == .string and std.mem.eql(u8, value.string, "x.md");
        } else false;
        c.check(typed_ok, "hook request includes trimmed typed_name", r);

        try writeFile(&c, hook_file, "@echo off\r\nexit /b 7\r\n");
        r = try hookPaste(&c, clip, body, "fallback.md");
        c.check(hookSavedAt(&c, r, join(&c, &.{ target, "fallback.md" }), body) and
            std.mem.count(u8, r.err, "paste hook \"namer\" failed:") == 1, "typed name survives a fallback failure", r);

        const link_marker = join(&c, &.{ hook_temp, "link-created.txt" });
        try writeFile(&c, join(&c, &.{ hook_temp, "outside.dat" }), "outside");
        try writeFile(&c, hook_file,
            \\@echo off
            \\mklink out.txt "%TEMP%\outside.dat" >nul 2>nul
            \\if not errorlevel 1 > "%TEMP%\link-created.txt" echo yes
            \\> "%NIX_HOOK_RESULT%" echo {"version":1,"status":"ok","outputs":[{"file":"out.txt"}]}
            \\
        );
        r = try hookPaste(&c, clip, body, null);
        if (proc.pathExists(io, link_marker)) {
            c.check(hookSavedDefault(&c, r, target, body) and
                std.mem.count(u8, r.err, "paste hook \"namer\" failed:") == 1, "hook output symlink outside staging falls back", r);
        } else {
            c.platform_skips += 1;
            std.debug.print("skip hook output symlink outside staging (mklink refused)\n", .{});
        }
        c.check(try hookStageEmpty(&c, hook_temp), "staging is removed after file, abort and typed-name hooks", null);

        const work_target = join(&c, &.{ root, "hook-work" });
        const logs_target = join(&c, &.{ work_target, "logs" });
        const two_target = join(&c, &.{ logs_target, "a" });
        const tmp_target = join(&c, &.{ work_target, "tmp" });
        for ([_][]const u8{ work_target, logs_target, two_target, tmp_target }) |dir| try util.mkdirAll(io, dir);
        const work_registration = try c.run(&.{ "work", work_target });
        c.check(work_registration.code == 0, "segment hook fixture registers work", work_registration);
        try writeFile(&c, join(&c, &.{ home, "segments", "work.toml" }),
            \\[[contexts]]
            \\segment = "logs"
            \\source-template = "/logs"
            \\[[contexts]]
            \\segment = "a"
            \\source-template = "/a"
            \\[[contexts]]
            \\segment = "tmp"
            \\source-template = "/tmp"
            \\
        );
        const chain_file = join(&c, &.{ hook_dir, "chain.cmd" });
        const plain_file = join(&c, &.{ hook_dir, "plain.cmd" });
        const star_file = join(&c, &.{ hook_dir, "star.cmd" });
        const two_file = join(&c, &.{ hook_dir, "two.cmd" });
        const chain_marker = join(&c, &.{ hook_temp, "h3-chain.txt" });
        const plain_marker = join(&c, &.{ hook_temp, "h3-plain.txt" });
        const star_marker = join(&c, &.{ hook_temp, "h3-star.txt" });
        const two_marker = join(&c, &.{ hook_temp, "h3-two.txt" });
        const chain_request = join(&c, &.{ hook_temp, "h3-request.json" });
        const chain_start = "@echo off\r\n> \"%TEMP%\\h3-chain.txt\" echo ran\r\n";
        try writeFile(&c, chain_file, chain_start ++
            "copy /y \"%NIX_HOOK_REQUEST%\" \"%TEMP%\\h3-request.json\" >nul\r\n" ++
            "> \"%NIX_HOOK_RESULT%\" echo {\"version\":1,\"status\":\"decline\"}\r\n");
        try writeFile(&c, plain_file, "@echo off\r\n> \"%TEMP%\\h3-plain.txt\" echo ran\r\n> \"%NIX_HOOK_RESULT%\" echo {\"version\":1,\"status\":\"decline\"}\r\n");
        try writeFile(&c, star_file, "@echo off\r\n> \"%TEMP%\\h3-star.txt\" echo ran\r\n> \"%NIX_HOOK_RESULT%\" echo {\"version\":1,\"status\":\"decline\"}\r\n");
        try writeFile(&c, two_file, "@echo off\r\n> \"%TEMP%\\h3-two.txt\" echo ran\r\n> \"%NIX_HOOK_RESULT%\" echo {\"version\":1,\"status\":\"decline\"}\r\n");
        const other_hooks =
            \\[hook.plain]
            \\run = '.nix:hooks/plain.cmd'
            \\[hook.star]
            \\run = '.nix:hooks/star.cmd'
            \\[hook.two]
            \\run = '.nix:hooks/two.cmd'
            \\
        ;
        const chain_hooks = try std.mem.concat(arena, u8, &.{ "[hook.chain]\nrun = '.nix:hooks/chain.cmd'\n", other_hooks });
        const chain_paste = "[paste]\n\"logs@work\" = 'chain'\nwork = 'plain'\n\"*\" = 'star'\n";
        try writeFile(&c, hooks_file, try std.mem.concat(arena, u8, &.{ chain_hooks, chain_paste }));
        r = try hookPasteAlias(&c, "logs@work", clip, body, null);
        c.check(hookSavedDefault(&c, r, logs_target, body) and proc.pathExists(io, chain_marker) and
            !proc.pathExists(io, plain_marker) and !proc.pathExists(io, star_marker), "chain key wins over alias and wildcard", r);
        c.check(hookRequestHas(&c, chain_request, "logs@work", "logs@work"), "request carries the exact segment alias and hook key", r);

        Io.Dir.cwd().deleteFile(io, chain_marker) catch {};
        r = try hookPasteAlias(&c, "logs:2026@work", clip, body, null);
        c.check(hookSavedDefault(&c, r, logs_target, body) and proc.pathExists(io, chain_marker) and
            !proc.pathExists(io, plain_marker) and !proc.pathExists(io, star_marker) and
            hookRequestHas(&c, chain_request, "logs:2026@work", "logs@work"), "segment value is dropped for selection and retained in the request", r);

        Io.Dir.cwd().deleteFile(io, chain_marker) catch {};
        try writeFile(&c, hooks_file, try std.mem.concat(arena, u8, &.{
            chain_hooks,
            "[paste]\n\"a@logs@work\" = 'two'\n\"logs@work\" = 'chain'\nwork = 'plain'\n\"*\" = 'star'\n",
        }));
        r = try hookPasteAlias(&c, "a@logs@work", clip, body, null);
        c.check(hookSavedDefault(&c, r, two_target, body) and proc.pathExists(io, two_marker) and
            !proc.pathExists(io, chain_marker) and !proc.pathExists(io, plain_marker), "the full two-segment chain wins without matching a suffix chain", r);

        Io.Dir.cwd().deleteFile(io, two_marker) catch {};
        try writeFile(&c, hooks_file, try std.mem.concat(arena, u8, &.{
            chain_hooks,
            "[paste]\n\"tmp@work\" = 'off'\nwork = 'plain'\n\"*\" = 'star'\n",
        }));
        r = try hookPasteAlias(&c, "tmp@work", clip, body, null);
        c.check(hookSavedDefault(&c, r, tmp_target, body) and !proc.pathExists(io, chain_marker) and
            !proc.pathExists(io, plain_marker) and !proc.pathExists(io, star_marker), "off at the chain key prevents hook fallthrough", r);

        try writeFile(&c, hooks_file, try std.mem.concat(arena, u8, &.{ chain_hooks, "[paste]\nwork = 'plain'\n\"*\" = 'star'\n" }));
        r = try hookPasteAlias(&c, "logs@work", clip, body, null);
        c.check(hookSavedDefault(&c, r, logs_target, body) and proc.pathExists(io, plain_marker) and
            !proc.pathExists(io, chain_marker) and !proc.pathExists(io, star_marker), "a missing chain key selects the plain alias", r);

        Io.Dir.cwd().deleteFile(io, plain_marker) catch {};
        try writeFile(&c, hooks_file, try std.mem.concat(arena, u8, &.{ chain_hooks, chain_paste }));
        try writeFile(&c, chain_file, chain_start ++
            "> \"%NIX_HOOK_RESULT%\" echo {\"version\":1,\"status\":\"ok\",\"outputs\":[{\"name\":\"forced.log\",\"enforce\":true}]}\r\n");
        r = try hookPasteAlias(&c, "logs@work", clip, body, "typed-h3.md");
        c.check(hookSavedAt(&c, r, join(&c, &.{ logs_target, "forced.log" }), body) and
            !proc.pathExists(io, join(&c, &.{ logs_target, "typed-h3.md" })), "enforce true replaces a typed paste name", r);

        try writeFile(&c, chain_file, chain_start ++
            "> \"%NIX_HOOK_RESULT%\" echo {\"version\":1,\"status\":\"ok\",\"outputs\":[{\"name\":\"ignored.log\",\"enforce\":false}]}\r\n");
        r = try hookPasteAlias(&c, "logs@work", clip, body, "typed-false.md");
        c.check(hookSavedAt(&c, r, join(&c, &.{ logs_target, "typed-false.md" }), body) and
            !proc.pathExists(io, join(&c, &.{ logs_target, "ignored.log" })), "enforce false keeps the typed paste name", r);

        try writeFile(&c, chain_file, chain_start ++
            "> \"%NIX_HOOK_RESULT%\" echo {\"version\":1,\"status\":\"ok\",\"outputs\":[{\"enforce\":true}]}\r\n");
        r = try hookPasteAlias(&c, "logs@work", clip, body, "typed-fallback.md");
        c.check(hookSavedAt(&c, r, join(&c, &.{ logs_target, "typed-fallback.md" }), body) and
            std.mem.count(u8, r.err, "paste hook \"chain\" failed: enforce without a name") == 1 and
            std.mem.count(u8, r.err, "\n") == 1 and !proc.pathExists(io, plain_marker) and !proc.pathExists(io, star_marker), "missing enforced name falls back once without another hook", r);

        const abort_chain_hooks = try std.mem.concat(arena, u8, &.{
            "[hook.chain]\nrun = '.nix:hooks/chain.cmd'\non_failure = 'abort'\n", other_hooks,
        });
        try writeFile(&c, hooks_file, try std.mem.concat(arena, u8, &.{ abort_chain_hooks, chain_paste }));
        r = try hookPasteAlias(&c, "logs@work", clip, body, "typed-abort.md");
        c.check(r.code == 1 and trim(r.out).len == 0 and
            !proc.pathExists(io, join(&c, &.{ logs_target, "typed-abort.md" })) and
            std.mem.count(u8, r.err, "paste hook \"chain\" failed: enforce without a name") == 1 and
            std.mem.count(u8, r.err, "\n") == 1 and !proc.pathExists(io, plain_marker) and !proc.pathExists(io, star_marker), "missing enforced name aborts without a save or another hook", r);

        try writeFile(&c, chain_file, chain_start ++
            "copy /y \"%NIX_HOOK_REQUEST%\" \"%TEMP%\\h3-request.json\" >nul\r\n" ++
            "> \"%NIX_HOOK_RESULT%\" echo {\"version\":1,\"status\":\"decline\"}\r\n");
        try writeFile(&c, hooks_file, try std.mem.concat(arena, u8, &.{
            chain_hooks,
            "[paste]\n\"LOGS@Work\" = 'chain'\nwork = 'plain'\n\"*\" = 'star'\n",
        }));
        r = try hookPasteAlias(&c, "logs@work", clip, body, null);
        c.check(hookSavedDefault(&c, r, logs_target, body) and
            hookRequestHas(&c, chain_request, "logs@work", "LOGS@Work"), "request hook key preserves config spelling after folded matching", r);

        try writeFile(&c, chain_file, chain_start ++
            "copy /b \"%TEMP%\\replacement.dat\" out.txt >nul\r\n" ++
            "> \"%NIX_HOOK_RESULT%\" echo {\"version\":1,\"status\":\"ok\",\"outputs\":[{\"file\":\"out.txt\",\"enforce\":true}]}\r\n");
        try writeFile(&c, hooks_file, try std.mem.concat(arena, u8, &.{ chain_hooks, chain_paste }));
        r = try hookPasteAlias(&c, "logs@work", clip, body, null);
        c.check(hookSavedDefault(&c, r, logs_target, replacement), "enforce without a typed name accepts a file and the default name", r);

        Io.Dir.cwd().deleteFile(io, chain_marker) catch {};
        try writeFile(&c, hooks_file, try std.mem.concat(arena, u8, &.{
            chain_hooks,
            "[paste]\n\"logs:2026@work\" = 'chain'\nwork = 'plain'\n",
        }));
        r = try hookPasteAlias(&c, "logs@work", clip, body, null);
        c.check(hookSavedDefault(&c, r, logs_target, body) and !proc.pathExists(io, chain_marker) and
            !proc.pathExists(io, plain_marker) and
            std.mem.count(u8, r.err, "paste hook \"hooks.toml\" failed: bad [paste] key") == 1, "invalid segment key falls back with the hooks.toml label", r);
        c.check(try hookStageEmpty(&c, hook_temp), "staging is removed after segment-key hooks", null);

        try writeFile(&c, hooks_file, "[paste\nph = 'valid'\n");
        r = try c.run(&.{"--doctor"});
        const syntax_section = pasteDoctorSection(r.out);
        c.check(r.code == 1 and std.mem.count(u8, syntax_section, "[fail]") == 1 and
            std.mem.indexOf(u8, syntax_section, "syntax error") != null and
            std.mem.indexOf(u8, syntax_section, "[ ok ]") == null, "doctor stops the paste section after one syntax error", r);

        const external = join(&c, &.{ root, "h4-external" });
        try util.mkdirAll(io, external);
        const external_registration = try c.run(&.{ "h4external", external });
        c.check(external_registration.code == 0, "doctor fixture registers an external hook alias", external_registration);
        const doctor_marker = join(&c, &.{ hook_temp, "h4-doctor-launched.txt" });
        try writeFile(&c, join(&c, &.{ external, "check.cmd" }), "@echo off\r\n> \"%TEMP%\\h4-doctor-launched.txt\" echo ran\r\n");
        try writeFile(&c, hooks_file,
            \\[paste]
            \\ph = 'valid'
            \\PH = 'valid'
            \\"bad@" = 'valid'
            \\skip = 'off'
            \\absent = 'missing'
            \\broken = 'invalid'
            \\missingfile = 'gone'
            \\outside = 'unapproved'
            \\[hook.valid]
            \\run = '.nix:hooks/namer.cmd'
            \\[hook.invalid]
            \\run = '.nix:hooks/namer.cmd'
            \\sample_lines = 0
            \\[hook.gone]
            \\run = '.nix:hooks/absent-h4.cmd'
            \\[hook.unapproved]
            \\run = 'h4external:check.cmd'
            \\[hook.unused]
            \\run = '.nix:hooks/namer.cmd'
        );
        r = try c.run(&.{"--doctor"});
        const mixed_section = pasteDoctorSection(r.out);
        c.check(r.code == 1 and orderedFragments(mixed_section, &.{
            "[ ok ] ph -> valid",
            "[fail] PH",
            "[fail] \"bad@\"",
            "[ ok ] skip -> off",
            "[fail] absent -> missing",
            "[fail] broken -> invalid",
            "[fail] missingfile -> gone",
            "[ ok ] outside -> unapproved",
            "[ ok ] hook.valid",
            "[fail] hook.invalid",
            "[fail] hook.gone",
            "[warn] hook.unapproved",
            "[ ok ] hook.unused",
            "[note] hook.unused",
        }) and std.mem.indexOf(u8, mixed_section, "duplicate [paste] key") != null and
            std.mem.indexOf(u8, mixed_section, "bad [paste] key") != null and
            std.mem.indexOf(u8, mixed_section, "no [hook.missing]") != null and
            std.mem.indexOf(u8, mixed_section, "needs `nix --trust h4external`") != null and
            !proc.pathExists(io, doctor_marker), "doctor reports independent paste mappings and hooks in file order without launching", r);
        r = try c.run(&.{ "--doctor", "-q" });
        const quiet_section = pasteDoctorSection(r.out);
        c.check(r.code == 1 and std.mem.indexOf(u8, quiet_section, "[fail]") != null and
            std.mem.indexOf(u8, quiet_section, "[warn]") != null and
            std.mem.indexOf(u8, quiet_section, "[ ok ]") == null and
            std.mem.indexOf(u8, quiet_section, "[note]") == null, "doctor quiet keeps only paste failures and warnings", r);
        r = try c.run(&.{ "--doctor", "--json" });
        const doctor_json: ?std.json.Value = std.json.parseFromSliceLeaky(std.json.Value, arena, r.out, .{}) catch null;
        const has_paste_section = if (doctor_json) |value| blk: {
            if (value != .object) break :blk false;
            const sections = value.object.get("sections") orelse break :blk false;
            if (sections != .array) break :blk false;
            for (sections.array.items) |section| {
                if (section != .object) continue;
                const name = section.object.get("name") orelse continue;
                const rows = section.object.get("rows") orelse continue;
                if (name == .string and std.mem.eql(u8, name.string, "Paste hooks  (~/.nix/hooks.toml)") and
                    rows == .array and rows.array.items.len == 14) break :blk true;
            }
            break :blk false;
        } else false;
        c.check(r.code == 1 and has_paste_section, "doctor JSON carries the paste hooks section and rows", r);
        Io.Dir.cwd().deleteFile(io, hooks_file) catch {};
    }

    // --- doctor: full, quiet, json -----------------------------------------------------
    {
        // The scratch home has no wrappers, so warnings (maybe failures)
        // are expected — accept either exit, assert on the shape.
        var r = try c.run(&.{"--doctor"});
        c.check((r.code == 0 or r.code == 1) and std.mem.indexOf(u8, r.out, "Summary") != null and std.mem.indexOf(u8, r.out, "[ ok ]") != null, "--doctor prints the full report", r);

        r = try c.run(&.{ "--doctor", "-q" });
        c.check((r.code == 0 or r.code == 1) and std.mem.indexOf(u8, r.out, "Summary") != null and std.mem.indexOf(u8, r.out, "[ ok ]") == null, "--doctor -q keeps only problems + summary", r);

        r = try c.run(&.{ "--doctor", "--json" });
        const parsed: ?std.json.Value = std.json.parseFromSliceLeaky(std.json.Value, arena, r.out, .{}) catch null;
        const shaped = if (parsed) |v| v.object.contains("sections") and v.object.contains("failures") else false;
        c.check((r.code == 0 or r.code == 1) and shaped, "--doctor --json emits valid JSON with sections", r);
    }

    const harness = try std.fs.path.resolve(arena, &.{ cwd_buf[0..cwd_len], args[0] });
    try sw3Regressions(&c, home, harness);
    try doctorFailedCheckRegressions(&c, root);
    try doctorUnreadableInputRegressions(&c, root);
    try packRegressions(&c, home, harness);
    try p1Regressions(&c, root);
    try revRegressions(&c, root);
    try commandsRegressions(&c, root);
    std.debug.print("\ne2e: {d} checks, {d} failure(s), {d} skipped, {d} Windows-only\n", .{ c.checks, c.fails, c.skips, c.platform_skips });
    if (c.fails > 0) {
        std.debug.print("scratch kept for inspection: {s}\n", .{root});
        std.process.exit(1);
    }
    // A skip fails the gate. Skips are how "green here" and "green on CI" stop
    // meaning the same thing: a dev machine with rg and fd installed runs every
    // check, a runner without them quietly runs fewer, and the pre-push hook
    // then cannot catch what CI is about to fail on. Whoever runs the gate has
    // to run all of it, or say out loud that they are not.
    if (c.skips > 0 and c.env.get("NIX_E2E_ALLOW_SKIPS") == null) {
        std.debug.print(
            \\
            \\e2e: {d} check(s) skipped for missing tools, which the gate treats as failure.
            \\     Install them so this run covers what CI covers:  scoop install ripgrep fd
            \\     To accept reduced coverage for one run:          NIX_E2E_ALLOW_SKIPS=1
            \\
        , .{c.skips});
        std.debug.print("scratch kept for inspection: {s}\n", .{root});
        std.process.exit(1);
    }
    Io.Dir.cwd().deleteTree(io, root) catch {};
}

fn commandsRegressions(c: *Ctx, root: []const u8) !void {
    const old_home = try c.arena.dupe(u8, c.env.get("NIX_HOME").?);
    defer c.env.put("NIX_HOME", old_home) catch {};
    const home = join(c, &.{ root, "commands-home" });
    try util.mkdirAll(c.io, home);
    try c.env.put("NIX_HOME", home);

    const JsonTool = struct {
        name: []const u8,
        alias: []const u8,
        path: []const u8,
        summary: []const u8,
        runs: []const u8,
        missing: bool,
    };

    // Empty manifest: one line on stderr explaining how tools get there, exit 1.
    var r = try c.run(&.{"--commands"});
    c.check(r.code == 1 and trim(r.out).len == 0 and
        std.mem.count(u8, r.err, "\n") == 1 and
        std.mem.indexOf(u8, r.err, "--sync-bin") != null, "--commands on empty manifest prints one stderr line and exits 1", r);

    r = try c.run(&.{ "--commands", "--json" });
    const empty_json = std.json.parseFromSliceLeaky([]const JsonTool, c.arena, r.out, .{}) catch null;
    c.check(r.code == 1 and empty_json != null and empty_json.?.len == 0, "--commands --json on empty manifest emits [] and exits 1", r);

    // Item 8: --help, -h, and --agent work even when the manifest is empty.
    r = try c.run(&.{ "--commands", "--help" });
    c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "usage: nix --commands") != null and trim(r.err).len == 0, "--commands --help prints usage and exits 0", r);
    r = try c.run(&.{ "--commands", "-h" });
    c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "usage: nix --commands") != null and trim(r.err).len == 0, "--commands -h prints usage and exits 0", r);
    r = try c.run(&.{ "--commands", "--agent" });
    c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "# --commands") != null and trim(r.err).len == 0, "--commands --agent prints the spec topic and exits 0", r);

    // Invalid usage exits 2.
    r = try c.run(&.{ "--commands", "--bogus" });
    c.check(r.code == 2 and trim(r.out).len == 0, "--commands rejects an unknown flag with exit 2", r);
    r = try c.run(&.{ "--commands", "one", "two" });
    c.check(r.code == 2 and trim(r.out).len == 0, "--commands rejects extra arguments with exit 2", r);

    // Populate a scratch workspace with project, central, _default, missing-file,
    // no-comment, invalid-UTF-8/bidi/control-char, drifted-decl, and unreachable-alias-dir fixtures.
    const acme_dir = join(c, &.{ root, "commands-acme" });
    try util.mkdirAll(c.io, acme_dir);
    _ = try c.run(&.{ "acme", acme_dir });

    const offline_dir = join(c, &.{ root, "commands-offline" });
    try util.mkdirAll(c.io, offline_dir);
    _ = try c.run(&.{ "offline", offline_dir });
    Io.Dir.cwd().deleteTree(c.io, offline_dir) catch {};

    const long_summary = "Send desktop notifications and archive logs across every workspace cleanly for operators.";
    try writeFile(c, join(c, &.{ acme_dir, ".nix", "actions.toml" }),
        \\[actions]
        \\deploy = "echo deploy"
        \\
        \\[bin]
        \\# Send desktop notifications and archive logs across every workspace cleanly for operators.
        \\alert = "zig-out/bin/alert.exe"
        \\# Ships the current build
        \\ship = ":deploy"
        \\plain = "scripts/plain.cmd"
        \\# Uses -x flag on hyphenated tool
        \\my-tool = "scripts/my-tool.cmd"
        \\# Drifted action should be ignored
        \\drifted-act = ":rollback"
        \\# Drifted extension should be ignored
        \\drifted-file = "scripts/drifted-file.cmd"
        \\# First entry does not qualify for .exe
        \\pick-qual = "scripts/pick-qual.cmd"
        \\# Second entry qualifies for .exe
        \\pick-qual = "zig-out/bin/pick-qual.exe"
        \\uninstalled = "zig-out/bin/uninstalled.exe"
        \\
    );
    try writeFile(c, join(c, &.{ home, "actions", "acme.toml" }), "[bin]\n# Private \x1b[31mhelper\x07\xe2\x80\xa8\xe2\x80\xae\xff from central file\npriv = \"scripts/priv.cmd\"\n");
    // Item 3 fixture: central file for an unreachable alias must NOT be read as fallback.
    try writeFile(c, join(c, &.{ home, "actions", "offline.toml" }), "[bin]\n# Stale central summary\nremote = \"scripts/remote.exe\"\n");
    try writeFile(c, join(c, &.{ home, "actions", "_default.toml" }),
        \\[actions]
        \\gs = "git status -sb"
        \\
        \\[bin]
        \\# Short git status in cwd
        \\gs = ":gs"
        \\
    );

    try writeFile(c, join(c, &.{ home, "exports.toml" }),
        \\[exports]
        \\alert.exe = 'acme aaaa1111'
        \\ship.exe = 'acme bbbb2222 :deploy'
        \\plain.cmd = 'acme cccc3333'
        \\priv.cmd = 'acme dddd4444'
        \\gs.exe = '_default eeee5555 :gs'
        \\gone.exe = 'acme ffff6666'
        \\remote.exe = 'offline 77778888'
        \\my-tool.cmd = 'acme 88889999'
        \\drifted-act.exe = 'acme 11112222 :deploy'
        \\drifted-file.exe = 'acme 22223333'
        \\pick-qual.exe = 'acme 33334444'
        \\
    );
    for ([_][]const u8{
        "alert.exe",
        "ship.exe",
        "plain.cmd",
        "priv.cmd",
        "gs.exe",
        "remote.exe",
        "my-tool.cmd",
        "drifted-act.exe",
        "drifted-file.exe",
        "pick-qual.exe",
    }) |file| {
        try writeFile(c, join(c, &.{ home, "bin", file }), "fixture");
    }

    // Listing: aligned columns, truncation, (no summary), (missing), unreachable alias dir,
    // invalid UTF-8/bidi/control characters sanitized, undeclared-only omitted.
    r = try c.run(&.{"--commands"});
    c.check(r.code == 0 and
        std.mem.indexOf(u8, r.out, "NAME") != null and
        std.mem.indexOf(u8, r.out, "ALIAS") != null and
        std.mem.indexOf(u8, r.out, "SUMMARY") != null and
        hasRow(r.out, "alert") and hasRow(r.out, "ship") and hasRow(r.out, "plain") and
        hasRow(r.out, "priv") and hasRow(r.out, "gs") and hasRow(r.out, "gone") and
        hasRow(r.out, "remote") and !hasRow(r.out, "uninstalled"), "--commands lists manifest tools only and survives an unreachable alias dir", r);
    c.check(std.mem.indexOf(u8, r.out, "...") != null and
        std.mem.indexOf(u8, r.out, "for operators.") == null, "--commands truncates a long summary with ...", r);
    c.check(std.mem.indexOf(u8, r.out, "(no summary)") != null, "--commands marks a tool without a comment as (no summary)", r);
    c.check(std.mem.indexOf(u8, r.out, "(missing)") != null, "--commands marks a missing installed file as (missing)", r);
    c.check(std.mem.indexOfScalar(u8, r.out, 0x1b) == null and
        std.mem.indexOfScalar(u8, r.out, 0x07) == null and
        std.mem.indexOf(u8, r.out, "\xe2\x80\xa8") == null and
        std.mem.indexOf(u8, r.out, "\xe2\x80\xae") == null and
        std.mem.indexOf(u8, r.out, "Private [31mhelper\xef\xbf\xbd from central file") != null, "--commands replaces invalid UTF-8 and drops control and bidi chars", r);

    // Item 3: unreachable alias dir does not fall back to central file.
    r = try c.run(&.{ "--commands", "remote" });
    c.check(r.code == 0 and
        std.mem.indexOf(u8, r.out, "runs:     (unknown)") != null and
        std.mem.indexOf(u8, r.out, "summary:  (no summary)") != null and
        std.mem.indexOf(u8, r.out, "Stale central summary") == null, "--commands does not fall back to central when alias dir is unreachable", r);

    // Item 4: only declarations matching the manifest entry qualify; first qualifying wins.
    r = try c.run(&.{ "--commands", "drifted-act" });
    c.check(r.code == 0 and
        std.mem.indexOf(u8, r.out, "runs:     :deploy") != null and
        std.mem.indexOf(u8, r.out, "summary:  (no summary)") != null and
        std.mem.indexOf(u8, r.out, "Drifted action") == null, "--commands ignores an action declaration naming a different action", r);

    r = try c.run(&.{ "--commands", "drifted-file" });
    c.check(r.code == 0 and
        std.mem.indexOf(u8, r.out, "runs:     (unknown)") != null and
        std.mem.indexOf(u8, r.out, "summary:  (no summary)") != null and
        std.mem.indexOf(u8, r.out, "Drifted extension") == null, "--commands ignores a file declaration whose extension does not match", r);

    r = try c.run(&.{ "--commands", "pick-qual" });
    c.check(r.code == 0 and
        std.mem.indexOf(u8, r.out, "Second entry qualifies for .exe") != null and
        std.mem.indexOf(u8, r.out, "pick-qual.exe") != null, "--commands takes the first declaration that qualifies", r);

    // Item 5: bare `-` is query text, and `--` ends flags.
    r = try c.run(&.{ "--commands", "-" });
    c.check(r.code == 0 and hasRow(r.out, "my-tool") and !hasRow(r.out, "alert"), "--commands treats bare - as query text", r);
    r = try c.run(&.{ "--commands", "--", "-x" });
    c.check(r.code == 0 and hasRow(r.out, "my-tool") and !hasRow(r.out, "alert"), "--commands ends flags at -- so -x is query text", r);
    r = try c.run(&.{ "--commands", "--", "--help" });
    c.check(r.code == 1 and trim(r.out).len == 0 and std.mem.indexOf(u8, r.err, "no commands matching \"--help\"") != null, "--commands treats --help after -- as query text", r);

    // Filter by name, alias, and summary (case-insensitive substring).
    r = try c.run(&.{ "--commands", "LER" });
    c.check(r.code == 0 and hasRow(r.out, "alert") and !hasRow(r.out, "ship"), "--commands filters by name substring", r);
    r = try c.run(&.{ "--commands", "_DEF" });
    c.check(r.code == 0 and hasRow(r.out, "gs") and !hasRow(r.out, "alert"), "--commands filters by alias substring", r);
    r = try c.run(&.{ "--commands", "CENTRAL" });
    c.check(r.code == 0 and hasRow(r.out, "priv") and !hasRow(r.out, "gs"), "--commands filters by summary substring", r);

    // Exact name (case-insensitive, .exe optional) shows full detail.
    r = try c.run(&.{ "--commands", "ALERT" });
    c.check(r.code == 0 and
        std.mem.indexOf(u8, r.out, "name:     alert") != null and
        std.mem.indexOf(u8, r.out, "alias:    acme") != null and
        std.mem.indexOf(u8, r.out, "path:") != null and
        std.mem.indexOf(u8, r.out, "runs:") != null and
        std.mem.indexOf(u8, r.out, long_summary) != null, "--commands exact name shows full untruncated detail", r);

    r = try c.run(&.{ "--commands", "SHIP.EXE" });
    c.check(r.code == 0 and
        std.mem.indexOf(u8, r.out, "name:     ship") != null and
        std.mem.indexOf(u8, r.out, "runs:     :deploy") != null and
        std.mem.indexOf(u8, r.out, "Ships the current build") != null, "--commands exact name accepts optional .exe and shows :action", r);

    r = try c.run(&.{ "--commands", "plain" });
    c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "summary:  (no summary)") != null, "--commands detail shows (no summary) without a comment", r);

    r = try c.run(&.{ "--commands", "gone" });
    c.check(r.code == 0 and std.mem.indexOf(u8, r.out, "(missing)") != null, "--commands detail marks a missing installed file", r);

    // No match exits 1; --json emits [].
    r = try c.run(&.{ "--commands", "zzznomatch" });
    c.check(r.code == 1 and trim(r.out).len == 0 and std.mem.indexOf(u8, r.err, "no commands matching") != null, "--commands exits 1 when nothing matches", r);

    r = try c.run(&.{ "--commands", "zzznomatch", "--json" });
    const nomatch_json = std.json.parseFromSliceLeaky([]const JsonTool, c.arena, r.out, .{}) catch null;
    c.check(r.code == 1 and nomatch_json != null and nomatch_json.?.len == 0, "--commands --json emits [] and exits 1 when nothing matches", r);

    // --json parses cleanly even with invalid UTF-8 / bidi / control chars in input.
    r = try c.run(&.{ "--commands", "--json" });
    const all_json = std.json.parseFromSliceLeaky([]const JsonTool, c.arena, r.out, .{}) catch null;
    const json_ok = if (all_json) |items| blk: {
        if (items.len != 11) break :blk false;
        var saw_alert = false;
        var saw_ship = false;
        var saw_plain = false;
        var saw_gone = false;
        var saw_priv = false;
        for (items) |it| {
            if (std.mem.eql(u8, it.name, "alert")) {
                saw_alert = std.mem.eql(u8, it.alias, "acme") and
                    std.mem.eql(u8, it.summary, long_summary) and !it.missing and
                    std.mem.endsWith(u8, it.runs, "alert.exe");
            } else if (std.mem.eql(u8, it.name, "ship")) {
                saw_ship = std.mem.eql(u8, it.runs, ":deploy") and !it.missing;
            } else if (std.mem.eql(u8, it.name, "plain")) {
                saw_plain = it.summary.len == 0 and !it.missing;
            } else if (std.mem.eql(u8, it.name, "gone")) {
                saw_gone = it.missing;
            } else if (std.mem.eql(u8, it.name, "priv")) {
                saw_priv = std.mem.eql(u8, it.summary, "Private [31mhelper\xef\xbf\xbd from central file");
            }
        }
        break :blk saw_alert and saw_ship and saw_plain and saw_gone and saw_priv;
    } else false;
    c.check(r.code == 0 and json_ok, "--commands --json parses with sanitized UTF-8 and untruncated summaries", r);

    r = try c.run(&.{ "--commands", "alert", "--json" });
    const exact_json = std.json.parseFromSliceLeaky([]const JsonTool, c.arena, r.out, .{}) catch null;
    c.check(r.code == 0 and exact_json != null and exact_json.?.len == 1 and
        std.mem.eql(u8, exact_json.?[0].name, "alert"), "--commands <exact> --json emits a one-element array", r);

    // Item 2: an existing unreadable actions.toml warns once on stderr, keeps listing, exit 0.
    const unreadable_home = join(c, &.{ root, "commands-unreadable-home" });
    try util.mkdirAll(c.io, unreadable_home);
    try c.env.put("NIX_HOME", unreadable_home);
    const bad_dir = join(c, &.{ root, "commands-unreadable-acme" });
    try util.mkdirAll(c.io, bad_dir);
    _ = try c.run(&.{ "acme", bad_dir });
    const bad_actions = join(c, &.{ bad_dir, ".nix", "actions.toml" });
    try util.mkdirAll(c.io, bad_actions);
    try writeFile(c, join(c, &.{ unreadable_home, "exports.toml" }), "[exports]\na.exe = 'acme 1111'\nb.exe = 'acme 2222'\n");
    try writeFile(c, join(c, &.{ unreadable_home, "bin", "a.exe" }), "fixture");
    try writeFile(c, join(c, &.{ unreadable_home, "bin", "b.exe" }), "fixture");
    r = try c.run(&.{"--commands"});
    c.check(r.code == 0 and hasRow(r.out, "a") and hasRow(r.out, "b") and
        std.mem.count(u8, r.err, "cannot read") == 1 and
        std.mem.indexOf(u8, r.err, "actions.toml") != null, "--commands warns once per unreadable file and keeps listing", r);
}
