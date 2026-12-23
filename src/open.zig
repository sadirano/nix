//! Shared picker-output plumbing: turning fzf selections into opened files.
//! Selections open in the editor at the matched line or with the OS default
//! app, and `--preview` renders the picker preview pane.

const std = @import("std");
const Io = std.Io;
const app_zig = @import("app.zig");
const editor = @import("editor.zig");
const proc = @import("proc.zig");
const store = @import("store.zig");

const App = app_zig.App;
const resolveEditor = app_zig.resolveEditor;
const exePath = app_zig.exePath;

/// printProducerRows runs a picker's row producer WITHOUT the picker, writing
/// its rows to stdout — the `--no-prompt` form of every fzf command. Rows keep
/// the picker's shape, so what prints is exactly what would have been offered to
/// pick from.
///
/// The producer runs with stdin ignored (runCaptured), so a tool that would
/// prompt gets EOF instead of hanging the caller. Returns 0 when anything
/// printed, 1 when nothing matched — a search that found nothing is a failed
/// query, not a failed command, but callers script on the code either way.
/// A producer that failed keeps its own code: rg and fd use 1 for no match or
/// an error, and above 1 only for an error, so a nonzero exit after rows, or
/// any exit above 1, is passed on rather than read as success or no match.
pub fn printProducerRows(app: *App, dir: []const u8, argv: []const []const u8) !u8 {
    const res = try proc.runCaptured(app.arena, app.io, argv, dir, null);
    return printRows(app, argv[0], res.output, res.code);
}

fn printRows(app: *App, tool: []const u8, output: []const u8, code: u8) !u8 {
    var any = false;
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line0| {
        const line = std.mem.trimEnd(u8, line0, "\r");
        if (line.len == 0) continue;
        // POSIX find emits "./rel"; drop it so rows read like the picker's.
        const row = if (std.mem.startsWith(u8, line, "./")) line[2..] else line;
        try app.out.print("{s}\n", .{row});
        any = true;
    }
    try app.out.flush();
    if (code > 1 or (any and code != 0)) {
        try app.err.print("nix: {s} failed (exit {d})\n", .{ std.fs.path.basename(tool), code });
        return code;
    }
    if (!any) {
        try app.err.writeAll("nix: no matches\n");
        return 1;
    }
    return 0;
}

test "printRows passes a producer's failure code on" {
    var output: [512]u8 = undefined;
    var writer: Io.Writer = .fixed(&output);
    var app: App = .{ .arena = std.testing.allocator, .io = std.testing.io, .out = &writer, .err = &writer, .environ = .empty, .home = ".", .argv0 = "nix", .json = false, .no_prompt = true };
    try std.testing.expectEqual(@as(u8, 0), try printRows(&app, "rg", "a.zig:1:x\n", 0));
    try std.testing.expectEqual(@as(u8, 1), try printRows(&app, "rg", "", 1));
    try std.testing.expectEqual(@as(u8, 2), try printRows(&app, "rg", "", 2));
    try std.testing.expectEqual(@as(u8, 2), try printRows(&app, "C:/bin/rg.exe", "a.zig:1:x\n", 2));
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "nix: rg.exe failed (exit 2)") != null);
}

/// A grep picker row, as `g` emits it and fzf hands it back:
///
///     <path>[:<line>[:<text>]]
pub const Row = struct {
    /// The path. Never empty.
    path: []const u8,
    /// Everything after the path, verbatim (":42:  const x = 1").
    tail: []const u8,
};

/// splitRow parses one grep row. A Windows drive prefix (`C:\`) is part of the
/// path, not a field separator: splitting on the drive colon would hand `C` to
/// bat or the editor as the "file".
pub fn splitRow(row: []const u8) Row {
    const start: usize = if (row.len >= 3 and std.ascii.isAlphabetic(row[0]) and row[1] == ':' and (row[2] == '\\' or row[2] == '/')) 2 else 0;
    const c1 = std.mem.indexOfScalarPos(u8, row, start, ':') orelse return .{ .path = row, .tail = "" };
    return .{ .path = row[0..c1], .tail = row[c1..] };
}

/// lineOf reads the line number out of a row's `:line:text` tail, or "" when it
/// carries none.
pub fn lineOf(tail: []const u8) []const u8 {
    if (tail.len == 0 or tail[0] != ':') return "";
    const after = tail[1..];
    const c2 = std.mem.indexOfScalar(u8, after, ':') orelse after.len;
    for (after[0..c2]) |c| if (!std.ascii.isDigit(c)) return "";
    return after[0..c2];
}

/// stripCmdCarets undoes fzf's cmd.exe caret-escaping of the {} substitution:
/// `^X` becomes X (so `^^` is a literal caret); a trailing lone `^` is dropped.
/// Deleting every caret outright would also destroy legitimate carets in the
/// row (a path or match text containing `^` arrives as `^^`).
pub fn stripCmdCarets(arena: std.mem.Allocator, raw: []const u8) ![]const u8 {
    var b: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (raw[i] == '^') {
            i += 1;
            if (i >= raw.len) break;
        }
        try b.append(arena, raw[i]);
    }
    return b.items;
}

/// cmdPreview renders one fzf preview row (find's --preview target): a dir
/// listing for directories, bat/raw contents for files. Never fails the picker.
pub fn cmdPreview(app: *App, raw: []const u8) !u8 {
    var p = raw;
    if (proc.is_windows) {
        // fzf escapes {} with carets for cmd.exe on Windows; undo that.
        p = try stripCmdCarets(app.arena, raw);
    }
    // Directory? list entries.
    if (Io.Dir.cwd().openDir(app.io, p, .{ .iterate = true })) |dir| {
        var d = dir;
        defer d.close(app.io);
        var it = d.iterate();
        while (it.next(app.io) catch null) |ent| {
            try app.out.writeAll(ent.name);
            if (ent.kind == .directory) try app.out.writeByte(store.sep);
            try app.out.writeByte('\n');
        }
        return 0;
    } else |_| {}
    if (app_zig.batPath(app)) |bat| {
        try app.out.flush();
        // A bat that fails falls through to the raw text rather than an
        // empty pane.
        const code = proc.runInherit(app.io, &.{ bat, "--style=numbers", "--color=always", p }, ".") catch 1;
        if (code == 0) return 0;
    }
    // A pane shows a screenful: read the head of the file, never all of it.
    const data = readHead(app, p, preview_head_bytes) catch |err| {
        try app.out.print("preview: {s}\n", .{@errorName(err)});
        return 0;
    };
    try app.out.writeAll(data);
    return 0;
}

const preview_head_bytes = 1024 * 1024;

fn readHead(app: *App, path: []const u8, limit: usize) ![]const u8 {
    const file = try Io.Dir.cwd().openFile(app.io, path, .{});
    defer file.close(app.io);
    var reader = file.reader(app.io, &.{});
    const buffer = try app.arena.alloc(u8, limit);
    return buffer[0..try reader.interface.readSliceShort(buffer)];
}

pub const default_app_exts = [_][]const u8{
    ".pdf", ".doc", ".docx", ".xls", ".xlsx", ".ppt", ".pptx", ".odt", ".rtf",
    ".png", ".jpg", ".jpeg", ".gif", ".bmp",  ".svg", ".webp", ".zip", ".7z",
    ".rar", ".mp4", ".mkv",  ".mov", ".mp3",  ".wav", ".avi",
};

pub fn opensWithDefaultApp(app: *App, abs: []const u8) bool {
    if (Io.Dir.cwd().openDir(app.io, abs, .{})) |dir| {
        var d = dir;
        d.close(app.io);
        return true;
    } else |_| {}
    const ext = std.fs.path.extension(abs);
    var lb: [16]u8 = undefined;
    if (ext.len == 0 or ext.len > lb.len) return false;
    const lower = std.ascii.lowerString(lb[0..ext.len], ext);
    for (default_app_exts) |e| if (std.mem.eql(u8, lower, e)) return true;
    return false;
}

/// absUnder resolves a picker selection (relative to the search dir `target`)
/// into an absolute path. We MUST hand the editor absolute paths: VS Code's CLI
/// fails to resolve relative paths when opening multiple files with `--goto` on
/// a cold start (no running instance), silently opening nothing. Absolute paths
/// are also correct regardless of where the editor process ends up running.
pub fn absUnder(app: *App, target: []const u8, file: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(file)) return file;
    return std.fs.path.join(app.arena, &.{ target, file });
}

/// splitGrepRow splits a grep picker row `file[:line[:text]]` into file and
/// line.
pub fn splitGrepRow(row: []const u8) struct { file: []const u8, line: []const u8 } {
    const r = splitRow(row);
    return .{ .file = r.path, .line = lineOf(r.tail) };
}

/// openSelectionsInEditor opens fzf selections in $EDITOR. grep lines are
/// file:line:text; find lines are bare paths (has_lines=false).
pub fn openSelectionsInEditor(app: *App, target: []const u8, selection: []const u8, has_lines: bool) !u8 {
    const ed = resolveEditor(app) orelse {
        try app.err.writeAll("nix: no editor found (set $EDITOR or install nvim/vim/code/nano/notepad)\n");
        return 1;
    };
    var targets: std.ArrayList(editor.Target) = .empty;
    var lines = std.mem.splitScalar(u8, std.mem.trim(u8, selection, " \t\r\n"), '\n');
    while (lines.next()) |row| {
        const line = std.mem.trimEnd(u8, row, "\r");
        if (line.len == 0) continue;
        if (has_lines) {
            const fl = splitGrepRow(line);
            try targets.append(app.arena, .{ .file = try absUnder(app, target, fl.file), .line = fl.line });
        } else {
            try targets.append(app.arena, .{ .file = try absUnder(app, target, line), .line = "" });
        }
    }
    if (targets.items.len == 0) return 0;
    // VS Code (goto family) only applies the line jump to the FIRST file when
    // several are passed in one invocation — the rest land on line 1. So spawn
    // once per file for that family: runInteractive waits for each call to return,
    // so the first brings the editor up and the rest reuse it, each landing on
    // its own line. Other families (vim's buffer list, plus) open all at once.
    if (editor.classify(ed) == .goto) {
        for (targets.items) |t| {
            const code = try spawnEditor(app, ed, &.{t}, target);
            if (code != 0) return code;
        }
        return 0;
    }
    return spawnEditor(app, ed, targets.items, target);
}

/// spawnEditor builds the argv for `ed` opening `targets` and runs it in `cwd`,
/// surfacing spawn failures rather than swallowing them: a silent `catch 1` is
/// indistinguishable from "the editor opened in a background window" and makes
/// editor problems nearly impossible to diagnose.
pub fn spawnEditor(app: *App, ed: []const u8, targets: []const editor.Target, cwd: []const u8) !u8 {
    const tail = try editor.editorArgs(app.arena, ed, targets);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(app.arena, ed);
    for (tail) |a| try argv.append(app.arena, a);
    return proc.runInteractive(app.io, argv.items, cwd, null) catch |e| {
        try app.err.print("nix: editor {s}: {s}\n", .{ ed, @errorName(e) });
        return 1;
    };
}

/// exploreSelections opens every picker selection with the OS handler,
/// resolving relative rows against `base`.
pub fn exploreSelections(app: *App, base: []const u8, selection: []const u8) !u8 {
    var rc: u8 = 0;
    var lines = std.mem.splitScalar(u8, std.mem.trim(u8, selection, " \t\r\n"), '\n');
    while (lines.next()) |ln| {
        const s = std.mem.trim(u8, ln, " \t\r");
        if (s.len == 0) continue;
        if (try exploreTarget(app, try absUnder(app, base, s)) != 0) rc = 1;
    }
    return rc;
}

/// exploreTarget opens one path with the OS handler: a dir lands in the file
/// manager, a file in its registered default app.
pub fn exploreTarget(app: *App, target: []const u8) !u8 {
    if (proc.is_windows) {
        proc.runDetached(app.io, &.{ "explorer.exe", target }, null, true) catch {};
        return 0;
    }
    proc.runDetached(app.io, &.{ "xdg-open", target }, null, false) catch |e| {
        try app.err.print("nix: xdg-open: {s}\n", .{@errorName(e)});
        return 1;
    };
    return 0;
}

test "grep locators must be numeric to become editor line arguments" {
    const archive = splitGrepRow("archive.tar: inner.txt:5:match");
    try std.testing.expectEqualStrings("archive.tar", archive.file);
    try std.testing.expectEqualStrings("", archive.line);
    try std.testing.expectEqualStrings("", lineOf("::match"));
    try std.testing.expectEqualStrings("", lineOf(":5a:match"));
    try std.testing.expectEqualStrings("42", lineOf(":42:match"));
}

test "stripCmdCarets: unescapes ^X, keeps ^^ as a literal caret" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expectEqualStrings("plain", try stripCmdCarets(a, "plain"));
    try std.testing.expectEqualStrings("a&b", try stripCmdCarets(a, "a^&b"));
    try std.testing.expectEqualStrings("a^b", try stripCmdCarets(a, "a^^b"));
    // A trailing lone caret is dropped, not kept.
    try std.testing.expectEqualStrings("ab", try stripCmdCarets(a, "ab^"));
}

test "splitGrepRow: drive-letter prefix is part of the file, not a separator" {
    // Absolute Windows paths keep their drive colon.
    const abs = splitGrepRow("C:\\repo\\src\\main.ts:604:function hitTest() {");
    try std.testing.expectEqualStrings("C:\\repo\\src\\main.ts", abs.file);
    try std.testing.expectEqualStrings("604", abs.line);
    // Rows are usually cwd-relative.
    const rel = splitGrepRow("src/main.ts:12:text");
    try std.testing.expectEqualStrings("src/main.ts", rel.file);
    try std.testing.expectEqualStrings("12", rel.line);
    // UNC paths have no drive colon — first colon is the line separator.
    const unc = splitGrepRow("\\\\server\\share\\a.txt:7:x");
    try std.testing.expectEqualStrings("\\\\server\\share\\a.txt", unc.file);
    try std.testing.expectEqualStrings("7", unc.line);
    // A bare absolute path (no :line) is all file.
    const bare = splitGrepRow("C:\\repo\\a.txt");
    try std.testing.expectEqualStrings("C:\\repo\\a.txt", bare.file);
    try std.testing.expectEqualStrings("", bare.line);
}
