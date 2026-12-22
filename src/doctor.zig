//! `nix --doctor`: the read-only health check — build/wrapper state, which
//! picker finder will actually run and why, resolved search roots, optional
//! tools, and config/alias state. Exits non-zero if a core check fails so
//! `nix --doctor && …` works in scripts.

const std = @import("std");
const Io = std.Io;
const app_zig = @import("app.zig");
const store = @import("store.zig");
const proc = @import("proc.zig");
const config = @import("config.zig");
const snippet = @import("snippet.zig");
const picker = @import("picker.zig");
const bin_exports = @import("bin_exports.zig");
const util = @import("util.zig");
const provenance = @import("provenance.zig");
const context = @import("context.zig");
const env_zig = @import("env.zig");
const run_zig = @import("run.zig");
const compose = @import("compose.zig");
const actions = @import("actions.zig");
const jobs = @import("jobs.zig");
const hook = @import("hook.zig");

// Version baked by build.zig (git describe).
const build_version = @import("build_options").version;
const build_date = @import("build_options").build_date;

const App = app_zig.App;
const exePath = app_zig.exePath;
const absPath = app_zig.absPath;
const resolveEditor = app_zig.resolveEditor;
const lowerDup = util.lowerDup;

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
/// DocStatus tags a --doctor row. ok/note/info are healthy; warn = degraded but
/// functional; fail = a core path is broken (drives the exit code).
const DocStatus = enum { ok, warn, fail, note, info };

const Row = struct {
    status: DocStatus,
    label: []const u8,
    detail: []const u8,
    /// Wrapped continuation lines shown under the detail column ("notes" in JSON).
    conts: std.ArrayList([]const u8) = .empty,
};
const Section = struct { name: []const u8, rows: std.ArrayList(Row) = .empty };

/// Doc accumulates --doctor results; rendering happens once at the end so the
/// full report, the quiet form, and --json all read the same data.
const Doc = struct {
    app: *App,
    sections: std.ArrayList(Section) = .empty,
    warns: usize = 0,
    fails: usize = 0,

    const cont_indent = "                      "; // 22 spaces = "  " + tag(6) + " " + label(12) + " "

    fn tagText(s: DocStatus) []const u8 {
        return switch (s) {
            .ok => "[ ok ]",
            .warn => "[warn]",
            .fail => "[fail]",
            .note => "[note]",
            .info => "      ",
        };
    }
    fn row(self: *Doc, s: DocStatus, label: []const u8, detail: []const u8) !void {
        switch (s) {
            .warn => self.warns += 1,
            .fail => self.fails += 1,
            else => {},
        }
        const sec = &self.sections.items[self.sections.items.len - 1];
        try sec.rows.append(self.app.arena, .{ .status = s, .label = label, .detail = detail });
    }
    /// cont adds a wrapped detail line aligned under the last row's detail column.
    fn cont(self: *Doc, detail: []const u8) !void {
        const sec = &self.sections.items[self.sections.items.len - 1];
        const r = &sec.rows.items[sec.rows.items.len - 1];
        try r.conts.append(self.app.arena, detail);
    }
    fn section(self: *Doc, name: []const u8) !void {
        try self.sections.append(self.app.arena, .{ .name = name });
    }
};

/// checkFailed records a subsystem check that could not run as a fail row, so
/// an unreadable input fails the report instead of reading as "no findings".
/// Returns no findings for the caller to render.
fn checkFailed(comptime T: type, d: *Doc, label: []const u8, err: anyerror) ![]const T {
    try d.row(.fail, label, try std.fmt.allocPrint(d.app.arena, "check could not run: {s}", .{@errorName(err)}));
    return &.{};
}

/// readFailed is checkFailed for one input file, naming it.
fn readFailed(comptime T: type, d: *Doc, label: []const u8, path: []const u8, err: anyerror) ![]const T {
    try d.row(.fail, label, try std.fmt.allocPrint(d.app.arena, "check could not run: read {s}: {s}", .{ path, @errorName(err) }));
    return &.{};
}

fn loadAliasList(app: *App) !std.ArrayList(store.Alias) {
    return store.loadAliases(app.arena, try store.readAliasesFile(app.arena, app.io, app.home));
}

/// ScopeScans scans each jobs scope once, so an unreadable scope is one fail
/// row however many checks look into it.
const ScopeScans = struct {
    d: *Doc,
    seen: std.ArrayList(struct { scope: []const u8, list: []const jobs.Job }) = .empty,

    fn get(self: *ScopeScans, scope: []const u8) ![]const jobs.Job {
        for (self.seen.items) |s| if (store.eqlFoldAscii(s.scope, scope)) return s.list;
        const app = self.d.app;
        const list: []const jobs.Job = jobs.scan(app, scope) catch |e| try checkFailed(jobs.Job, self.d, try std.fmt.allocPrint(app.arena, "jobs/{s}", .{scope}), e);
        try self.seen.append(app.arena, .{ .scope = scope, .list = list });
        return list;
    }
};

/// AliasActions loads an alias's project and central action files once, on
/// first use, reporting an unreadable one as a fail row.
const AliasActions = struct {
    d: *Doc,
    loaded: std.ArrayList(struct { name: []const u8, acts: []const actions.Action }) = .empty,

    fn get(self: *AliasActions, a: store.Alias) ![]const actions.Action {
        for (self.loaded.items) |l| if (std.mem.eql(u8, l.name, a.name)) return l.acts;
        const app = self.d.app;
        const paths = try run_zig.actionPaths(app, a.name, a.path);
        var acts: std.ArrayList(actions.Action) = .empty;
        for (paths[0..2]) |p| try acts.appendSlice(app.arena, actions.loadFile(app.arena, app.io, p) catch |e| try readFailed(actions.Action, self.d, "jobs", p, e));
        try self.loaded.append(app.arena, .{ .name = a.name, .acts = acts.items });
        return acts.items;
    }
};

/// renderHuman prints the aligned status report. Quiet keeps only warn/fail
/// rows (and their sections) plus the summary — silence means healthy.
fn renderHuman(app: *App, d: *Doc, quiet: bool) !void {
    if (!quiet) try app.out.print("nix --doctor   ({s}, built {s})\n", .{ build_version, build_date });
    for (d.sections.items) |sec| {
        if (quiet) {
            var relevant = false;
            for (sec.rows.items) |r| {
                if (r.status == .warn or r.status == .fail) relevant = true;
            }
            if (!relevant) continue;
        }
        try app.out.print("\n{s}\n", .{sec.name});
        for (sec.rows.items) |r| {
            if (quiet and r.status != .warn and r.status != .fail) continue;
            try app.out.print("  {s} {s: <12} {s}\n", .{ Doc.tagText(r.status), r.label, r.detail });
            for (r.conts.items) |c| try app.out.print("{s}{s}\n", .{ Doc.cont_indent, c });
        }
    }
    try app.out.print("\nSummary: {d} failure(s), {d} warning(s).\n", .{ d.fails, d.warns });
}

/// appendJsonString appends `s` as a JSON string literal, quotes included.
fn appendJsonString(arena: std.mem.Allocator, b: *std.ArrayList(u8), s: []const u8) !void {
    try b.append(arena, '"');
    for (s) |ch| switch (ch) {
        '"' => try b.appendSlice(arena, "\\\""),
        '\\' => try b.appendSlice(arena, "\\\\"),
        '\n' => try b.appendSlice(arena, "\\n"),
        '\r' => try b.appendSlice(arena, "\\r"),
        '\t' => try b.appendSlice(arena, "\\t"),
        else => if (ch < 0x20)
            try b.appendSlice(arena, try std.fmt.allocPrint(arena, "\\u{x:0>4}", .{ch}))
        else
            try b.append(arena, ch),
    };
    try b.append(arena, '"');
}

/// renderJson emits the whole report as one JSON document: version/build info,
/// failure/warning counts, and sections[].rows[] with status/label/detail/notes
/// mirroring the human rows one-to-one.
fn renderJson(app: *App, d: *Doc) !void {
    const arena = app.arena;
    var b: std.ArrayList(u8) = .empty;
    try b.appendSlice(arena, "{\n  \"version\": ");
    try appendJsonString(arena, &b, build_version);
    try b.appendSlice(arena, ",\n  \"built\": ");
    try appendJsonString(arena, &b, build_date);
    try b.appendSlice(arena, try std.fmt.allocPrint(arena, ",\n  \"failures\": {d},\n  \"warnings\": {d},\n  \"sections\": [", .{ d.fails, d.warns }));
    for (d.sections.items, 0..) |sec, si| {
        if (si > 0) try b.append(arena, ',');
        try b.appendSlice(arena, "\n    {\n      \"name\": ");
        try appendJsonString(arena, &b, sec.name);
        try b.appendSlice(arena, ",\n      \"rows\": [");
        for (sec.rows.items, 0..) |r, ri| {
            if (ri > 0) try b.append(arena, ',');
            try b.appendSlice(arena, "\n        {\"status\": ");
            try appendJsonString(arena, &b, @tagName(r.status));
            try b.appendSlice(arena, ", \"label\": ");
            try appendJsonString(arena, &b, r.label);
            try b.appendSlice(arena, ", \"detail\": ");
            try appendJsonString(arena, &b, r.detail);
            try b.appendSlice(arena, ", \"notes\": [");
            for (r.conts.items, 0..) |c, ci| {
                if (ci > 0) try b.appendSlice(arena, ", ");
                try appendJsonString(arena, &b, c);
            }
            try b.appendSlice(arena, "]}");
        }
        try b.appendSlice(arena, "\n      ]\n    }");
    }
    try b.appendSlice(arena, "\n  ]\n}\n");
    try app.out.writeAll(b.items);
}

fn firstLine(s: []const u8) []const u8 {
    return if (std.mem.indexOfScalar(u8, s, '\n')) |i| s[0..i] else s;
}

const readFileMaybe = app_zig.readFileMaybe;

/// normDir strips trailing path separators so PATH-membership comparisons treat
/// "C:\x" and "C:\x\" as equal.
fn normDir(s: []const u8) []const u8 {
    return std.mem.trimEnd(u8, s, "\\/");
}

/// pathContains reports whether `dir` is one of the PATH entries (case-insensitive
/// on Windows, trailing-separator-insensitive everywhere).
fn pathContains(app: *App, dir: []const u8) bool {
    const path = app.getEnv("PATH") orelse return false;
    const sep: u8 = if (proc.is_windows) ';' else ':';
    const target = normDir(dir);
    var it = std.mem.splitScalar(u8, path, sep);
    while (it.next()) |p| {
        const entry = normDir(std.mem.trim(u8, p, " \t\""));
        if (entry.len == 0) continue;
        const same = if (proc.is_windows) std.ascii.eqlIgnoreCase(entry, target) else std.mem.eql(u8, entry, target);
        if (same) return true;
    }
    return false;
}

fn pasteHooks(d: *Doc) !void {
    const app = d.app;
    const arena = app.arena;
    try d.section("Paste hooks  (~/.nix/hooks.toml)");
    const path = try std.fs.path.join(arena, &.{ app.home, "hooks.toml" });
    const data = Io.Dir.cwd().readFileAlloc(app.io, path, arena, .unlimited) catch |e| {
        if (e == error.FileNotFound) {
            try d.row(.info, "hooks.toml", "none configured");
        } else try d.row(.fail, "hooks.toml", hook.errorText(e));
        return;
    };
    const sections = hook.parseSections(arena, data) catch |e| {
        try d.row(.fail, "hooks.toml", hook.errorText(e));
        return;
    };

    var seen: std.ArrayList([]const u8) = .empty;
    var referenced: std.ArrayList([]const u8) = .empty;
    for (sections) |section| {
        if (!eql(section.name, "paste")) continue;
        for (section.pairs.items) |pair| {
            // The key is registered before its value is checked, so a later
            // duplicate of an entry with a bad value is still caught.
            const key = hook.pasteKey(arena, pair) catch |e| {
                try d.row(.fail, pair.key, hook.errorText(e));
                continue;
            };
            var duplicate = false;
            for (seen.items) |prior| if (std.ascii.eqlIgnoreCase(prior, key)) {
                duplicate = true;
                break;
            };
            if (duplicate) {
                try d.row(.fail, key, hook.errorText(error.DuplicatePasteKey));
                continue;
            }
            try seen.append(arena, key);
            const entry = hook.validatePasteEntry(arena, pair) catch |e| {
                try d.row(.fail, key, hook.errorText(e));
                continue;
            };
            const label = try std.fmt.allocPrint(arena, "{s} -> {s}", .{ entry.key, entry.hook_name });
            if (eql(entry.hook_name, "off")) {
                try d.row(.ok, label, "");
                continue;
            }
            if (entry.hook_name.len == 0) {
                try d.row(.fail, label, hook.errorText(error.BadHookName));
                continue;
            }
            try referenced.append(arena, entry.hook_name);
            const table_name = try std.fmt.allocPrint(arena, "hook.{s}", .{entry.hook_name});
            var exists = false;
            for (sections) |candidate| if (eql(candidate.name, table_name)) {
                exists = true;
                break;
            };
            if (!exists) {
                try d.row(.fail, label, try std.fmt.allocPrint(arena, "no [hook.{s}]", .{entry.hook_name}));
                continue;
            }
            var policy: hook.OnFailure = .fallback;
            const mapped_cfg = hook.validateHookTable(arena, sections, entry.hook_name, entry.key, &policy) catch {
                try d.row(.fail, label, "invalid hook");
                continue;
            };
            const mapped_program = hook.resolveProgram(app, mapped_cfg.run) catch {
                try d.row(.fail, label, "invalid hook");
                continue;
            };
            _ = provenance.evaluateScript(app, mapped_program.owner, mapped_program.path) catch {
                try d.row(.fail, label, "invalid hook");
                continue;
            };
            try d.row(.ok, label, "");
        }
    }

    for (sections) |section| {
        if (!std.mem.startsWith(u8, section.name, "hook.")) continue;
        const name = section.name["hook.".len..];
        const label = section.name;
        var policy: hook.OnFailure = .fallback;
        const cfg = hook.validateHookTable(arena, sections, name, "", &policy) catch |e| {
            try d.row(.fail, label, hook.errorText(e));
            try unusedHook(d, label, name, referenced.items);
            continue;
        };
        const program = hook.resolveProgram(app, cfg.run) catch |e| {
            try d.row(.fail, label, hook.errorText(e));
            try unusedHook(d, label, name, referenced.items);
            continue;
        };
        const approval = provenance.evaluateScript(app, program.owner, program.path) catch |e| {
            try d.row(.fail, label, hook.errorText(e));
            try unusedHook(d, label, name, referenced.items);
            continue;
        };
        switch (approval) {
            .approved => try d.row(.ok, label, try store.toSlash(arena, program.path)),
            .unapproved => try d.row(.warn, label, try std.fmt.allocPrint(arena, "needs `nix --trust {s}`", .{program.owner})),
        }
        try unusedHook(d, label, name, referenced.items);
    }
}

fn unusedHook(d: *Doc, label: []const u8, name: []const u8, referenced: []const []const u8) !void {
    for (referenced) |ref| if (eql(ref, name)) return;
    try d.row(.note, label, "unused");
}

/// cmdDoctor runs read-only environment health checks and reports what the
/// unknown-alias picker will actually do. Exit 1 if any check fails (a core path
/// is broken), else 0. Safe to run on locked-down machines: every probe is
/// non-interactive (stdin/stderr discarded) and shims are detected by path, never
/// executed. Sections: Build, Picker, Search scope, Optional tools, Config & data.
/// Output modes: full report (default), `-q`/`--quiet` (warn/fail rows + summary
/// only), `--json`/`-j` (the structured mirror, for tooling).
pub fn cmdDoctor(app: *App, rest: [][]const u8) !u8 {
    var json = false;
    var quiet = false;
    for (rest) |a| {
        if (eql(a, "--json") or eql(a, "-j")) {
            json = true; // structured report; takes precedence over -q
        } else if (eql(a, "-q") or eql(a, "--quiet")) {
            quiet = true;
        } else {
            try app.err.print("nix: unknown flag for --doctor: \"{s}\"\n", .{a});
            return 1;
        }
    }

    var d = Doc{ .app = app };
    // An unusable config.toml is a fail row under Config & data; the other
    // sections check against the built-in defaults so the report still renders.
    const cfg_or = app_zig.loadConfig(app);
    const cfg = cfg_or catch config.Config{};

    try d.section("Build");
    try d.row(.info, "binary", exePath(app));
    // Wrappers: o/e/s/... are copies of nix.exe in ~/.nix/bin. installExeWrappers
    // skips any wrapper that's running (can't replace an open exe on Windows), so
    // one can drift stale relative to the canonical nix.exe after a --sync.
    const bin = try std.fs.path.join(app.arena, &.{ app.home, "bin" });
    const ext = if (proc.is_windows) ".exe" else "";
    const canonical = try std.fmt.allocPrint(app.arena, "{s}{c}nix{s}", .{ bin, std.fs.path.sep, ext });
    if (readFileMaybe(app, canonical)) |canon| {
        const names = try config.resolvedShortcutNames(app.arena, cfg);
        var total: usize = 0;
        var stale: std.ArrayList([]const u8) = .empty;
        for (names) |n| {
            const w = try std.fmt.allocPrint(app.arena, "{s}{c}{s}{s}", .{ bin, std.fs.path.sep, n, ext });
            const wb = readFileMaybe(app, w) orelse continue;
            total += 1;
            if (!std.mem.eql(u8, wb, canon)) try stale.append(app.arena, n);
        }
        if (stale.items.len == 0) {
            try d.row(.ok, "wrappers", try std.fmt.allocPrint(app.arena, "{d} in {s}, all current", .{ total, bin }));
        } else {
            try d.row(.warn, "wrappers", try std.fmt.allocPrint(app.arena, "stale: {s}", .{try std.mem.join(app.arena, ", ", stale.items)}));
            try d.cont("a wrapper in use couldn't be replaced; run `nix --sync` from a fresh shell");
        }
    } else {
        try d.row(.warn, "wrappers", try std.fmt.allocPrint(app.arena, "none installed at {s} - run `nix --init`", .{bin}));
    }
    if (pathContains(app, bin)) {
        try d.row(.ok, "PATH", try std.fmt.allocPrint(app.arena, "{s} on PATH", .{bin}));
    } else {
        try d.row(.warn, "PATH", try std.fmt.allocPrint(app.arena, "{s} not on PATH", .{bin}));
        try d.cont("restart the shell; run `nix --sync` if it never appears");
    }

    try d.section("Picker  (unknown-alias 'o <name>')");

    // The engine decides whether fzf is needed at all: the native one is
    // compiled in, and fzf is then only what `engine = "fzf"` would use.
    const native = @import("glean_pick.zig").enabled(app);
    try d.row(.ok, "engine", if (native) "native (glean, compiled in)" else "fzf");
    if (proc.findInPath(app.arena, app.io, app.env(), "fzf")) |p| {
        try d.row(.ok, "fzf", p);
    } else if (native) {
        try d.row(.info, "fzf", "not found - not needed by the native engine");
    } else {
        try d.row(.fail, "fzf", "not found - the picker can't run (install fzf, or set [picker] engine = \"native\")");
    }

    // Every verdict below is ASKED of picker.zig rather than re-derived here,
    // so the report cannot disagree with the picker. See the note above
    // ToolState.
    const es = picker.esTool(app);
    const fd = picker.fdTool(app);
    const find = picker.findTool(app);

    switch (es.state) {
        .ok => try d.row(.ok, "es", try std.fmt.allocPrint(app.arena, "Everything index working  ({s})", .{es.path})),
        .broken => {
            try d.row(.warn, "es", try std.fmt.allocPrint(app.arena, "present but Everything service not running  ({s})", .{es.path}));
            try d.cont("-> picker can't use es; falling back to fd/find");
        },
        else => try d.row(.note, "es", "not installed (optional - gives instant whole-system reach)"),
    }

    switch (fd.state) {
        .ok => try d.row(.ok, "fd", try std.fmt.allocPrint(app.arena, "real {s}  ({s})", .{ firstLine(fd.detail), fd.path })),
        .shim => {
            try d.row(.fail, "fd", try std.fmt.allocPrint(app.arena, "NOT real fd - resolves to a script: {s}", .{fd.path}));
            try d.cont("a shim shadows the real fd.exe; fix PATH or rename the shim");
        },
        .broken => try d.row(.warn, "fd", try std.fmt.allocPrint(app.arena, "found but did not report an fd version  ({s})", .{fd.path})),
        .missing => try d.row(.fail, "fd", "not found - install fd (the picker's fallback finder)"),
    }

    if (find.state == .ok) {
        try d.row(.info, "find", try std.fmt.allocPrint(app.arena, "POSIX find fallback  ({s})", .{find.path}));
    }

    // The bottom line of the section, and the same call the picker makes.
    const chosen = picker.chooseFinder(es.state, fd.state, find.state);
    const roots = try picker.resolveRoots(app, cfg);
    switch (chosen) {
        .es => try d.row(.ok, "=> uses", "es - Everything's instant, whole-system index"),
        .fd => try d.row(.ok, "=> uses", "fd - walks the search roots below"),
        .find => try d.row(.ok, "=> uses", "find - walks the search roots below"),
        .none => try d.row(.fail, "=> uses", "NONE - no working finder; the picker will fail"),
    }
    // A walking finder with nothing to walk fails exactly as hard as no finder.
    if (chosen != .es and chosen != .none and roots.existing.len == 0) {
        try d.row(.fail, "=> uses", "...but no search root exists, so the picker will find nothing");
    }

    try d.row(.info, "Search", try std.fmt.allocPrint(app.arena, "include = [{s}]", .{try std.mem.join(app.arena, ", ", cfg.search.include)}));
    for (cfg.search.rejected) |entry| try d.row(.warn, "Search", entry);
    var search_aliases: std.ArrayList([]const u8) = .empty;
    for (cfg.search.aliases) |entry| {
        if (!entry.valid) continue;
        try search_aliases.append(app.arena, try std.fmt.allocPrint(app.arena, "{s}=[{s}]", .{ entry.name, try std.mem.join(app.arena, ", ", entry.include) }));
    }
    if (search_aliases.items.len > 0) try d.row(.note, "Search", try std.fmt.allocPrint(app.arena, "alias overrides: {s}", .{try std.mem.join(app.arena, "; ", search_aliases.items)}));

    try d.section("Search scope  (used only when the picker falls back to fd/find)");
    {
        switch (roots.origin) {
            .configured => try d.row(.info, "roots", "configured via [picker] search_roots"),
            .fixed_drives => try d.row(.info, "roots", "default: every fixed drive"),
            .home => try d.row(.info, "roots", "default: home directory"),
        }
        if (roots.all.len == 0) {
            try d.row(.warn, "", "no roots resolved - the fd/find fallback has nothing to walk");
        }
        for (roots.all) |r| {
            // A configured root that doesn't exist is a misconfiguration worth a
            // warn; default fixed drives are pre-filtered to existing ones.
            if (proc.pathExists(app.io, r)) try d.row(.ok, "", r) else try d.row(.warn, "", try std.fmt.allocPrint(app.arena, "{s}  (does not exist)", .{r}));
        }
        try d.row(.info, "prune", try std.fmt.allocPrint(app.arena, "{d} OS trees skipped: {s}", .{ picker.picker_prune_globs.len, try std.mem.join(app.arena, ", ", &picker.picker_prune_globs) }));
    }

    try d.section("Optional tools");
    {
        const Tool = struct { name: []const u8, feature: []const u8 };
        const tools = [_]Tool{
            .{ .name = "bat", .feature = "syntax-highlighted preview (f/g)" },
            .{ .name = "rg", .feature = "g search" },
            .{ .name = "rga", .feature = "g --all (search PDFs/office docs/archives)" },
        };
        for (tools) |t| {
            if (proc.findInPath(app.arena, app.io, app.env(), t.name)) |p| {
                try d.row(.ok, t.name, try std.fmt.allocPrint(app.arena, "{s}  ({s})", .{ t.feature, p }));
            } else {
                try d.row(.warn, t.name, try std.fmt.allocPrint(app.arena, "not found - {s} unavailable", .{t.feature}));
            }
        }
        // editor backs `e`/`s`: $EDITOR, $VISUAL, then nvim/vim/code/nano/notepad.
        if (resolveEditor(app)) |ed| {
            try d.row(.ok, "editor", try std.fmt.allocPrint(app.arena, "e / s open files  ({s})", .{ed}));
        } else {
            try d.row(.warn, "editor", "no $EDITOR and none of nvim/vim/code/nano/notepad found");
        }
    }

    // One read serves every section that walks the aliases; a failure is a
    // fail row in each of them.
    const aliases_or = loadAliasList(app);

    try d.section("Config & data");
    {
        try d.row(.ok, "home", app.home);

        const cfg_path = try std.fs.path.join(app.arena, &.{ app.home, "config.toml" });
        if (cfg_or) |_| {
            if (proc.pathExists(app.io, cfg_path)) {
                try d.row(.ok, "config.toml", cfg_path);
                // Overrides counted by RESOLVED slot, not by raw entry: an entry
                // whose key names no slot changes nothing and is not an override.
                try d.cont(try std.fmt.allocPrint(app.arena, "grep_all={}, shortcut overrides={d}, search_roots={d}", .{ cfg.grep_all, config.shortcutSlotOverrides(cfg), cfg.picker_search_roots.len }));
            } else {
                try d.row(.note, "config.toml", "none - using built-in defaults");
            }
        } else |e| {
            try d.row(.fail, "config.toml", try std.fmt.allocPrint(app.arena, "check could not run: {s}: {s}", .{ cfg_path, @errorName(e) }));
        }
        {
            const unknown = try config.unknownShortcutSlots(app.arena, cfg);
            if (unknown.len > 0) {
                try d.row(.warn, "shortcuts", try std.fmt.allocPrint(app.arena, "{s} name{s} no builtin - ignored, no wrapper installed", .{
                    try std.mem.join(app.arena, ", ", unknown),
                    if (unknown.len == 1) "s" else "",
                }));
                try d.cont(try std.fmt.allocPrint(app.arena, "the KEY is the builtin slot, the VALUE the new name: {s}", .{try config.slotList(app.arena)}));
            }
        }
        {
            const hooks = [_]struct { key: []const u8, template: []const u8 }{
                .{ .key = "on_finish", .template = cfg.notify_on_finish },
                .{ .key = "on_paste", .template = cfg.notify_on_paste },
                .{ .key = "on_yank", .template = cfg.notify_on_yank },
            };
            var any = false;
            for (hooks) |h| {
                if (h.template.len == 0) continue;
                any = true;
                // The template spawns its first token directly: is the notifier
                // itself findable?
                const end = std.mem.indexOfAny(u8, h.template, " \t") orelse h.template.len;
                const exe = h.template[0..end];
                if (proc.findInPath(app.arena, app.io, app.env(), exe)) |p| {
                    try d.row(.ok, "notify hook", try std.fmt.allocPrint(app.arena, "{s} reports via {s}  ({s})", .{ h.key, exe, p }));
                } else {
                    try d.row(.warn, "notify hook", try std.fmt.allocPrint(app.arena, "[notify] {s}: \"{s}\" not found - the hook will fail every time it fires", .{ h.key, exe }));
                }
            }
            if (!any) try d.row(.note, "notify hook", "unset - set [notify] on_finish/on_paste/on_yank to record outcomes (e.g. hoot)");
            // What is NOT being reported, and why. A hook that is firing less
            // than the user expects looks identical to a broken notifier from
            // the outside, and this is the only place that can tell them apart.
            if (cfg.notify_on_finish_min_ms > 0) {
                try d.row(.ok, "notify quiet", try std.fmt.allocPrint(app.arena, "on_finish_min_ms = {d} - actions that succeed faster stay quiet (failures always report)", .{cfg.notify_on_finish_min_ms}));
            }
            if (cfg.notify_on_finish_skip.len > 0) {
                try d.row(.ok, "notify quiet", try std.fmt.allocPrint(app.arena, "on_finish_skip = {s} - never reported, failures included", .{try std.mem.join(app.arena, ", ", cfg.notify_on_finish_skip)}));
            }
        }

        const aliases: std.ArrayList(store.Alias) = if (aliases_or) |al| blk: {
            try d.row(.ok, "aliases", try std.fmt.allocPrint(app.arena, "{d} registered  ({s})", .{ al.items.len, try store.aliasesPath(app.arena, app.home) }));
            break :blk al;
        } else |e| blk: {
            _ = try readFailed(u8, &d, "aliases", try store.aliasesPath(app.arena, app.home), e);
            break :blk .empty;
        };
        // A stored `.nix` alias is shadowed by the built-in and does nothing;
        // if it points somewhere else it misleads, so report it.
        for (aliases.items) |a| if (store.isSelfAlias(a.name)) {
            const host = store.fromSlash(app.arena, a.path) catch a.path;
            try d.row(.warn, "aliases", try std.fmt.allocPrint(app.arena, "\"{s}\" is registered but shadowed - it is built in now", .{store.self_alias}));
            try d.cont(try std.fmt.allocPrint(app.arena, "the entry points at {s}; drop it with `nix {s} --remove`", .{ host, store.self_alias }));
            break;
        };

        // Duplicate [sections] (hand-edits) silently shadow each other: resolve
        // reads the first, the add form updates only the first. Surface them.
        var dups: std.ArrayList([]const u8) = .empty;
        for (aliases.items, 0..) |a1, i| {
            var is_dup = false;
            for (aliases.items[0..i]) |a0| if (std.mem.eql(u8, a0.name, a1.name)) {
                is_dup = true;
                break;
            };
            if (!is_dup) continue;
            var noted = false;
            for (dups.items) |n| if (std.mem.eql(u8, n, a1.name)) {
                noted = true;
                break;
            };
            if (!noted) try dups.append(app.arena, a1.name);
        }
        if (dups.items.len > 0) {
            try d.row(.warn, "duplicates", try std.fmt.allocPrint(app.arena, "defined more than once: {s}", .{try std.mem.join(app.arena, ", ", dups.items)}));
            try d.cont("hand-edited aliases.toml? the first entry wins - remove the extras");
        }

        // Project actions awaiting approval. Not a problem to fix - a fresh
        // clone is supposed to look like this - but it is the answer to "why
        // did :build refuse", and it names the aliases to review.
        {
            var pending: std.ArrayList([]const u8) = .empty;
            for (aliases.items) |a| {
                if (provenance.unapproved(app, a.name, a.path)) try pending.append(app.arena, a.name);
            }
            if (pending.items.len > 0) {
                try d.row(.note, "unapproved", try std.fmt.allocPrint(app.arena, "project actions awaiting review: {s}", .{try std.mem.join(app.arena, ", ", pending.items)}));
                try d.cont("read the file, then `nix --trust <alias>` (an edit re-arms it)");
            }
        }

        // Standing trust is a grant that outlives the session that made it, so
        // it has to be visible somewhere the user already looks - otherwise the
        // only evidence an alias stopped asking is that it stopped asking.
        {
            var always: std.ArrayList([]const u8) = .empty;
            for (aliases.items) |a| {
                if (context.standing(app, a.name)) try always.append(app.arena, a.name);
            }
            if (always.items.len > 0) {
                try d.row(.note, "trust", try std.fmt.allocPrint(app.arena, "standing trust, never asks: {s}", .{try std.mem.join(app.arena, ", ", always.items)}));
                try d.cont("granted in config.toml `[trust] always` - remove a name there to re-arm the gate");
            }
        }

        // Windows needs no snippet — the wrappers/PATH rows above cover it.
        if (!proc.is_windows) {
            const snip = try snippet.bashPath(app.arena, app.home);
            if (proc.pathExists(app.io, snip)) {
                try d.row(.ok, "shell", try std.fmt.allocPrint(app.arena, "integration snippet present  ({s})", .{snip}));
            } else {
                try d.row(.warn, "shell", try std.fmt.allocPrint(app.arena, "snippet missing ({s}) - run `nix --init`", .{snip}));
            }
        }
    }

    try d.section("Env  (.nix/env.toml + ~/.nix/env/<alias>.toml)");
    {
        // Same read-only load the injector uses, so the report cannot describe
        // an environment other than the one a command would actually get.
        const findings: []const env_zig.Finding = blk: {
            const al = aliases_or catch |e| break :blk try checkFailed(env_zig.Finding, &d, "env", e);
            break :blk env_zig.doctorFindings(app, al.items) catch |e| try checkFailed(env_zig.Finding, &d, "env", e);
        };
        for (findings) |f| {
            try d.row(switch (f.status) {
                .ok => .ok,
                .warn => .warn,
                .note => .note,
                .fail => .fail,
            }, f.label, f.detail);
        }
    }

    try d.section("Bin exports  ([bin] -> ~/.nix/bin)");
    {
        // The drift logic lives with the sync (bin_exports.zig) so the report
        // and `--sync-bin` can never disagree about what counts as current.
        const findings = bin_exports.doctorFindings(app) catch |e| try checkFailed(bin_exports.Finding, &d, "exports", e);
        for (findings) |f| {
            try d.row(switch (f.status) {
                .ok => .ok,
                .warn => .warn,
                .note => .note,
            }, f.label, f.detail);
        }
    }

    try d.section("Actions  (references, and forms nix can shorten)");
    {
        // The same check a run prints before it starts, over every alias at
        // once, so a whole file can be fixed in one pass instead of one run at
        // a time.
        const fails_before = d.fails;
        var any = false;
        const aliases = aliases_or catch |e| blk: {
            _ = try checkFailed(u8, &d, "actions", e);
            break :blk std.ArrayList(store.Alias).empty;
        };
        for (aliases.items) |a| {
            const paths = try run_zig.actionPaths(app, a.name, a.path);
            const project = actions.loadFile(app.arena, app.io, paths[0]) catch |e| try readFailed(actions.Action, &d, a.name, paths[0], e);
            const private = actions.loadFile(app.arena, app.io, paths[1]) catch |e| try readFailed(actions.Action, &d, a.name, paths[1], e);
            for (private) |priv| {
                if (actions.find(project, priv.name) == null) continue;
                try d.row(.warn, a.name, try std.fmt.allocPrint(app.arena, ":{s} in {s} never runs - the project's .nix/actions.toml defines it too and wins; rename one", .{ priv.name, paths[1] }));
                any = true;
            }
            // mergedActions skips an unreadable layer; the reads above have
            // already failed the report for it.
            const merged = run_zig.mergedActions(app, a.name, a.path, false, false) catch |e| try checkFailed(actions.Action, &d, a.name, e);
            for (merged) |act| {
                const why = compose.referenceProblem(app, a.name, a.path, act) catch |e| blk: {
                    _ = try checkFailed(u8, &d, a.name, e);
                    break :blk null;
                };
                if (why) |w| {
                    try d.row(.warn, a.name, w);
                    any = true;
                }
                const hint = compose.shorterForm(app, a.name, a.path, act.name, act.command) catch |e| blk: {
                    _ = try checkFailed(u8, &d, a.name, e);
                    break :blk null;
                };
                if (hint) |h| {
                    try d.row(.warn, a.name, h);
                    any = true;
                }
            }
        }
        const defaults_path = try actions.defaultPath(app.arena, app.home);
        const defaults = actions.loadFile(app.arena, app.io, defaults_path) catch |e| try readFailed(actions.Action, &d, actions.default_owner, defaults_path, e);
        for (defaults) |act| {
            const hint = compose.shorterForm(app, actions.default_owner, "", act.name, act.command) catch |e| blk: {
                _ = try checkFailed(u8, &d, actions.default_owner, e);
                break :blk null;
            };
            if (hint) |h| {
                try d.row(.warn, actions.default_owner, h);
                any = true;
            }
        }
        if (!any and d.fails == fails_before) try d.row(.ok, "actions", "none - every action is as short as nix can make it, and every reference resolves");
    }

    try d.section("Script actions  (~/.nix/jobs)");
    {
        const fails_before = d.fails;
        const aliases = aliases_or catch |e| blk: {
            _ = try checkFailed(u8, &d, "jobs", e);
            break :blk std.ArrayList(store.Alias).empty;
        };
        const defaults_path = try actions.defaultPath(app.arena, app.home);
        const defaults = actions.loadFile(app.arena, app.io, defaults_path) catch |e| try readFailed(actions.Action, &d, "jobs", defaults_path, e);
        var scans: ScopeScans = .{ .d = &d };
        var alias_actions: AliasActions = .{ .d = &d };
        var any = false;
        const scopes = jobs.scopes(app) catch |e| try checkFailed([]const u8, &d, "jobs", e);
        var scope_lists: std.ArrayList([]const jobs.Job) = .empty;
        for (scopes) |scope| {
            const list = try scans.get(scope);
            try scope_lists.append(app.arena, list);
            for (list, 0..) |job, i| {
                var duplicate = false;
                for (list[0..i]) |earlier| if (store.eqlFoldAscii(earlier.name, job.name)) {
                    duplicate = true;
                    break;
                };
                if (!duplicate) if (jobs.collision(list, job.name)) |pair| {
                    try d.row(.warn, "jobs", try std.fmt.allocPrint(app.arena, "jobs/{s} has {s} and {s} - keep one", .{ scope, pair.first.file, pair.second.file }));
                    any = true;
                };
                const header = jobs.readHeader(app, job) catch |e| blk: {
                    _ = try readFailed(u8, &d, "jobs", job.path, e);
                    break :blk null;
                };
                if (header) |h| if (h.bad) |why| {
                    try d.row(.warn, "jobs", try std.fmt.allocPrint(app.arena, "jobs/{s}/{s}: bad nix: header ({s})", .{ scope, job.file, why }));
                    any = true;
                };
                var shadowed_by: ?[]const u8 = null;
                for (aliases.items) |alias| {
                    if (!std.mem.eql(u8, scope, "_global") and !store.eqlFoldAscii(scope, alias.name)) continue;
                    for (try alias_actions.get(alias)) |act| if (store.eqlFoldAscii(act.name, job.name)) {
                        shadowed_by = alias.name;
                        break;
                    };
                    if (shadowed_by == null) for (defaults) |act| {
                        if (store.eqlFoldAscii(act.name, job.name)) {
                            shadowed_by = alias.name;
                            break;
                        }
                    };
                    if (shadowed_by == null and std.mem.eql(u8, scope, "_global")) {
                        for (try scans.get(alias.name)) |local| if (store.eqlFoldAscii(local.name, job.name)) {
                            shadowed_by = alias.name;
                            break;
                        };
                    }
                    if (shadowed_by != null) break;
                }
                if (shadowed_by) |alias| {
                    try d.row(.warn, "jobs", try std.fmt.allocPrint(app.arena, "jobs/{s}/{s} is shadowed for {s}", .{ scope, job.file, alias }));
                    any = true;
                }
            }
        }
        const waiting = (jobs.candidatesIn(app, scope_lists.items) catch |e| try checkFailed(jobs.Candidate, &d, "jobs", e)).len;
        if (waiting > 0) try d.row(.info, "jobs", try std.fmt.allocPrint(app.arena, "{d} script actions waiting for nix --clean", .{waiting}));
        if (!any and waiting == 0 and d.fails == fails_before) try d.row(.ok, "jobs", "no script action problems");
    }

    try pasteHooks(&d);

    if (json) try renderJson(app, &d) else try renderHuman(app, &d, quiet);
    try app.out.flush();
    return if (d.fails > 0) 1 else 0;
}

test "appendJsonString: quotes, backslashes (Windows paths), control chars" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var b: std.ArrayList(u8) = .empty;
    try appendJsonString(a, &b, "C:\\x\\y \"q\"\n\x01");
    try std.testing.expectEqualStrings("\"C:\\\\x\\\\y \\\"q\\\"\\n\\u0001\"", b.items);
}

test "firstLine: up to first newline, else whole string" {
    try std.testing.expectEqualStrings("fd 10.4.2", firstLine("fd 10.4.2\nextra"));
    try std.testing.expectEqualStrings("fd 10.4.2", firstLine("fd 10.4.2"));
    try std.testing.expectEqualStrings("", firstLine("\nx"));
}
