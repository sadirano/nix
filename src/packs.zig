//! Tool packs: a versioned file that lets `x <alias> :<pack> <verb>` reach an
//! outside tool with the alias filled in. A pack names one executable and an
//! allowlist of verbs, each an argv template; `{alias}` is the only
//! placeholder. The tool runs with no shell, in the alias dir, under the
//! alias's run environment.
//!
//! A pack does nothing until `nix --pack install <file>` copies it into
//! `~/.nix/packs/<name>.toml`, which needs a console and a yes. The installed
//! copy is the allowlist: the tool's live spec (`nix --agent <pack>`) is shown,
//! never merged, so a newer tool cannot add a verb nobody approved.

const std = @import("std");
const Io = std.Io;
const app_zig = @import("app.zig");
const App = app_zig.App;
const toml = @import("toml.zig");
const util = @import("util.zig");
const proc = @import("proc.zig");
const confirm = @import("confirm.zig");
const agentdocs = @import("agentdocs.zig");

/// The pack format this nix reads. A file declaring another version is
/// refused rather than half-understood.
pub const format_version: u32 = 1;

pub const Verb = struct { name: []const u8, argv: []const []const u8 };

pub const Pack = struct {
    name: []const u8,
    exe: []const u8,
    description: []const u8 = "",
    /// Arguments that make the tool print its own spec, or empty.
    spec: []const []const u8 = &.{},
    verbs: []const Verb,

    pub fn verb(p: Pack, name: []const u8) ?Verb {
        for (p.verbs) |v| if (util.eqlFoldAscii(v.name, name)) return v;
        return null;
    }
};

/// validName: lowercase letters, digits, `-` and `_`, starting with a letter.
/// The name becomes a file name and an action name, so it stays plain.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 32 or !std.ascii.isLower(name[0])) return false;
    for (name) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '-' or c == '_')) return false;
    return true;
}

/// parse reads a pack file strictly: an unknown section or key, a malformed
/// value or a duplicate verb is an error, because the file is what a person
/// approves and a lenient reader would run something they did not read.
/// `problem` names the first fault.
pub fn parse(arena: std.mem.Allocator, data: []const u8, problem: *[]const u8) !Pack {
    var section: enum { none, pack, verbs, other } = .none;
    var format: ?u32 = null;
    var name: ?[]const u8 = null;
    var exe: ?[]const u8 = null;
    var description: []const u8 = "";
    var spec: []const []const u8 = &.{};
    var verbs: std.ArrayList(Verb) = .empty;
    var lines = toml.Lines.init(data);
    while (lines.next()) |item| switch (item) {
        .blank, .comment => {},
        .other => |o| return fail(arena, problem, "line {d}: cannot read \"{s}\"", .{ lines.line_no, o }),
        .header => |h| {
            if (h.array) return fail(arena, problem, "line {d}: [[{s}]] is not part of the pack format", .{ lines.line_no, h.name });
            section = if (std.mem.eql(u8, h.name, "pack")) .pack else if (std.mem.eql(u8, h.name, "verbs")) .verbs else .other;
            if (section == .other) return fail(arena, problem, "line {d}: unknown section [{s}] (a pack has [pack] and [verbs])", .{ lines.line_no, h.name });
        },
        .pair => |kv| {
            const line_no = lines.line_no;
            switch (section) {
                .none, .other => return fail(arena, problem, "line {d}: \"{s}\" sits outside [pack] and [verbs]", .{ line_no, kv.key }),
                .pack => if (std.mem.eql(u8, kv.key, "format")) {
                    const text = std.mem.trim(u8, toml.stripComment(kv.raw), " \t");
                    format = std.fmt.parseInt(u32, text, 10) catch
                        return fail(arena, problem, "line {d}: format must be a number", .{line_no});
                } else if (std.mem.eql(u8, kv.key, "name")) {
                    name = try str(arena, kv.raw) orelse return fail(arena, problem, "line {d}: name must be a quoted string", .{line_no});
                } else if (std.mem.eql(u8, kv.key, "exe")) {
                    exe = try str(arena, kv.raw) orelse return fail(arena, problem, "line {d}: exe must be a quoted string", .{line_no});
                } else if (std.mem.eql(u8, kv.key, "description")) {
                    description = try str(arena, kv.raw) orelse return fail(arena, problem, "line {d}: description must be a quoted string", .{line_no});
                } else if (std.mem.eql(u8, kv.key, "spec")) {
                    spec = try strArray(arena, &lines, kv.raw) orelse return fail(arena, problem, "line {d}: spec must be an array of quoted strings", .{line_no});
                } else return fail(arena, problem, "line {d}: unknown key \"{s}\" in [pack]", .{ line_no, kv.key }),
                .verbs => {
                    if (!validName(kv.key)) return fail(arena, problem, "line {d}: verb \"{s}\" is not a plain name", .{ line_no, kv.key });
                    for (verbs.items) |v| if (util.eqlFoldAscii(v.name, kv.key))
                        return fail(arena, problem, "line {d}: verb \"{s}\" is declared twice", .{ line_no, kv.key });
                    const argv = try strArray(arena, &lines, kv.raw) orelse
                        return fail(arena, problem, "line {d}: verb \"{s}\" must be an array of quoted strings", .{ line_no, kv.key });
                    if (argv.len == 0) return fail(arena, problem, "line {d}: verb \"{s}\" is empty", .{ line_no, kv.key });
                    try verbs.append(arena, .{ .name = kv.key, .argv = argv });
                },
            }
        },
    };
    const f = format orelse return fail(arena, problem, "[pack] has no format", .{});
    if (f != format_version) return fail(arena, problem, "pack format {d} is not one this nix reads (it reads {d})", .{ f, format_version });
    const n = name orelse return fail(arena, problem, "[pack] has no name", .{});
    if (!validName(n)) return fail(arena, problem, "pack name \"{s}\" is not a plain name (a-z, 0-9, -, _)", .{n});
    const e = exe orelse return fail(arena, problem, "[pack] has no exe", .{});
    if (e.len == 0) return fail(arena, problem, "[pack] exe is empty", .{});
    if (verbs.items.len == 0) return fail(arena, problem, "the pack declares no [verbs]", .{});
    return .{ .name = n, .exe = e, .description = description, .spec = spec, .verbs = verbs.items };
}

fn fail(arena: std.mem.Allocator, problem: *[]const u8, comptime fmt: []const u8, args: anytype) error{ BadPack, OutOfMemory } {
    problem.* = try std.fmt.allocPrint(arena, fmt, args);
    return error.BadPack;
}

fn str(arena: std.mem.Allocator, raw: []const u8) !?[]const u8 {
    return toml.unquote(arena, std.mem.trim(u8, toml.stripComment(raw), " \t"));
}

fn strArray(arena: std.mem.Allocator, lines: *toml.Lines, raw: []const u8) !?[]const []const u8 {
    const text = lines.gatherStringArray(arena, raw) catch return null;
    const elems = (try toml.parseCheckedArray(arena, text)) orelse return null;
    const out = try arena.alloc([]const u8, elems.len);
    for (elems, 0..) |el, i| switch (el) {
        .string => |s| out[i] = s,
        .invalid => return null,
    };
    return out;
}

/// fill replaces every `{alias}` in a verb's template. Only the template is
/// filled: words the caller adds after the verb reach the tool untouched.
pub fn fill(arena: std.mem.Allocator, template: []const []const u8, alias: []const u8) ![]const []const u8 {
    const out = try arena.alloc([]const u8, template.len);
    for (template, 0..) |t, i| out[i] = try std.mem.replaceOwned(u8, arena, t, "{alias}", alias);
    return out;
}

pub fn packsDir(arena: std.mem.Allocator, home: []const u8) ![]const u8 {
    return std.fs.path.join(arena, &.{ home, "packs" });
}

fn installedPath(arena: std.mem.Allocator, home: []const u8, name: []const u8) ![]const u8 {
    const file = try std.fmt.allocPrint(arena, "{s}.toml", .{name});
    return std.fs.path.join(arena, &.{ home, "packs", file });
}

/// lookup returns the installed pack called `name`, or null. A name that
/// could not be a pack is null without touching the disk, so every
/// `x <alias> :<action>` pays one failed open at most. An installed file that
/// no longer parses is an error, reported, rather than a silent fall-through
/// to an action of the same name.
pub fn lookup(app: *App, name: []const u8) !?Pack {
    const lower = try util.lowerDup(app.arena, name);
    if (!validName(lower)) return null;
    const path = try installedPath(app.arena, app.home, lower);
    const data = Io.Dir.cwd().readFileAlloc(app.io, path, app.arena, .limited(1 << 20)) catch |e| switch (e) {
        error.FileNotFound => return null,
        else => {
            try app.err.print("nix: read pack {s}: {s}\n", .{ path, @errorName(e) });
            return error.BadPack;
        },
    };
    var problem: []const u8 = "";
    return parse(app.arena, data, &problem) catch |e| {
        if (e == error.BadPack) try app.err.print("nix: installed pack {s}: {s}\n", .{ path, problem });
        return e;
    };
}

fn verbList(app: *App, p: Pack) ![]const u8 {
    var b: std.ArrayList(u8) = .empty;
    for (p.verbs, 0..) |v, i| {
        if (i > 0) try b.appendSlice(app.arena, ", ");
        try b.appendSlice(app.arena, v.name);
    }
    return b.items;
}

/// resolveExe finds the pack's executable on the PATH nix itself was given,
/// before the alias run environment prepends the project's `.nix/scripts`:
/// otherwise a cloned repo could answer for the tool by shipping a script of
/// the same name.
fn resolveExe(app: *App, exe: []const u8) !?[]const u8 {
    try app_zig.restoreVars(app, app.injected);
    app.injected = &.{};
    return proc.findInPath(app.arena, app.io, app.env(), exe);
}

/// run dispatches `x <alias> :<pack> <verb> [words...]`: the verb's template
/// with `{alias}` filled, then the caller's words, as argv with no shell.
pub fn run(app: *App, p: Pack, alias: []const u8, dir: []const u8, args: []const []const u8) !u8 {
    if (args.len == 0) {
        try app.err.print("usage: x {s} :{s} <verb> [args...]   (verbs: {s})\n", .{ alias, p.name, try verbList(app, p) });
        return 1;
    }
    const v = p.verb(args[0]) orelse {
        try app.err.print("nix: pack \"{s}\" has no verb \"{s}\" (verbs: {s})\n", .{ p.name, args[0], try verbList(app, p) });
        try app.err.writeAll("  The installed pack is the allowlist; a verb the tool gained needs a reinstalled pack.\n");
        return 1;
    };
    const exe = (try resolveExe(app, p.exe)) orelse {
        try app.err.print("nix: pack \"{s}\": \"{s}\" is not on PATH\n", .{ p.name, p.exe });
        return 1;
    };
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(app.arena, exe);
    try argv.appendSlice(app.arena, try fill(app.arena, v.argv, alias));
    try argv.appendSlice(app.arena, args[1..]);
    const env = (try @import("run.zig").aliasRunEnv(app, alias, dir, .run)) orelse return 1;
    try app.out.flush();
    return proc.runInheritEnv(app.io, argv.items, dir, env) catch |e| {
        try app.err.print("nix: run {s}: {s}\n", .{ p.exe, @errorName(e) });
        return 1;
    };
}

/// agent prints the tool's live spec, then the verbs the installed pack
/// allows. The spec is shown, never merged into the allowlist.
pub fn agent(app: *App, p: Pack) !u8 {
    try app.out.print("# pack {s}: {s}\n", .{ p.name, if (p.description.len > 0) p.description else p.exe });
    try app.out.print("Run as `x <alias> :{s} <verb> [args...]`. Allowed verbs: {s}.\n", .{ p.name, try verbList(app, p) });
    try app.out.writeAll("A verb the live spec below lists but the pack does not is not reachable through nix.\n\n");
    if (p.spec.len == 0) {
        try app.out.writeAll("(this pack declares no spec command)\n");
        try app.out.flush();
        return 0;
    }
    const exe = (try resolveExe(app, p.exe)) orelse {
        try app.out.flush();
        try app.err.print("nix: pack \"{s}\": \"{s}\" is not on PATH, so there is no live spec\n", .{ p.name, p.exe });
        return 1;
    };
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(app.arena, exe);
    try argv.appendSlice(app.arena, p.spec);
    try app.out.flush();
    return proc.runInheritEnv(app.io, argv.items, app.home, null) catch |e| {
        try app.err.print("nix: run {s}: {s}\n", .{ p.exe, @errorName(e) });
        return 1;
    };
}

const usage =
    \\usage: nix --pack install <file>   (show a pack, ask, and install it into ~/.nix/packs)
    \\       nix --pack list             (installed packs and their verbs)
    \\       nix --pack remove <name>    (uninstall a pack)
    \\
;

pub fn cmdPack(app: *App, rest: [][]const u8) !u8 {
    var args: std.ArrayList([]const u8) = .empty;
    for (rest) |a| if (!app_zig.isGlobalFlag(a)) try args.append(app.arena, a);
    const a = args.items;
    if (a.len == 2 and std.mem.eql(u8, a[0], "install")) return install(app, a[1]);
    if (a.len == 1 and std.mem.eql(u8, a[0], "list")) return list(app);
    if (a.len == 2 and std.mem.eql(u8, a[0], "remove")) return remove(app, a[1]);
    try app.err.writeAll(usage);
    return 1;
}

fn printVerbs(app: *App, p: Pack) !void {
    try app.out.print("pack \"{s}\" (format {d}){s}{s}\n", .{ p.name, format_version, if (p.description.len > 0) ": " else "", p.description });
    try app.out.print("  runs {s} with no shell, in the alias dir\n", .{p.exe});
    if (p.spec.len > 0) try app.out.print("  spec: {s} {s}\n", .{ p.exe, try std.mem.join(app.arena, " ", p.spec) });
    try app.out.writeAll("  verbs (the allowlist):\n");
    for (p.verbs) |v| try app.out.print("    :{s} {s}  ->  {s} {s}\n", .{ p.name, v.name, p.exe, try std.mem.join(app.arena, " ", v.argv) });
}

fn install(app: *App, file: []const u8) !u8 {
    const path = try app_zig.absPath(app, file);
    const data = Io.Dir.cwd().readFileAlloc(app.io, path, app.arena, .limited(1 << 20)) catch |e| {
        try app.err.print("nix: read {s}: {s}\n", .{ path, @errorName(e) });
        return 1;
    };
    var problem: []const u8 = "";
    const p = parse(app.arena, data, &problem) catch |e| {
        if (e != error.BadPack) return e;
        try app.err.print("nix: {s}: {s}\n", .{ path, problem });
        return 1;
    };
    // `nix --agent <name>` answers a topic before a pack, so a pack sharing a
    // topic's name would have no reachable spec.
    if (agentdocs.find(p.name) != null) {
        try app.err.print("nix: pack name \"{s}\" is a `nix --agent` topic; rename the pack\n", .{p.name});
        return 1;
    }
    const dest = try installedPath(app.arena, app.home, p.name);
    const old: ?[]const u8 = Io.Dir.cwd().readFileAlloc(app.io, dest, app.arena, .limited(1 << 20)) catch null;
    if (old) |o| if (std.mem.eql(u8, o, data)) {
        try app.out.print("pack \"{s}\" is already installed, unchanged.\n", .{p.name});
        return 0;
    };
    try printVerbs(app, p);
    if (old != null) try app.out.print("  replaces the installed \"{s}\" pack\n", .{p.name});
    if (!app_zig.canAsk(app)) {
        try app.out.flush();
        try app.err.writeAll("nix: --pack install needs a console - it records that a person read this, so a person has to answer.\n");
        try app.err.print("  Run it yourself in a terminal:\n    nix --pack install {s}\n", .{path});
        return 1;
    }
    const q = try std.fmt.allocPrint(app.arena, "Install pack \"{s}\"?", .{p.name});
    if (!try confirm.confirm(app, q, &.{path}, &.{})) {
        try app.err.writeAll("nix: not installed\n");
        return 1;
    }
    try util.writeFileAtomic(app.arena, app.io, dest, data);
    try app.out.print("installed pack \"{s}\": run `x <alias> :{s} <verb>`\n", .{ p.name, p.name });
    return 0;
}

fn list(app: *App) !u8 {
    const dir_path = try packsDir(app.arena, app.home);
    var dir = Io.Dir.cwd().openDir(app.io, dir_path, .{ .iterate = true }) catch {
        try app.out.writeAll("(no packs installed)\n");
        return 0;
    };
    defer dir.close(app.io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(app.io)) |ent| {
        if (ent.kind != .file or !std.mem.endsWith(u8, ent.name, ".toml")) continue;
        try names.append(app.arena, try app.arena.dupe(u8, ent.name[0 .. ent.name.len - 5]));
    }
    std.mem.sort([]const u8, names.items, {}, util.lessThanStr);
    if (names.items.len == 0) try app.out.writeAll("(no packs installed)\n");
    var code: u8 = 0;
    for (names.items) |n| {
        const p = (lookup(app, n) catch {
            code = 1;
            continue;
        }) orelse continue;
        try app.out.print("{s}  {s}  verbs: {s}\n", .{ p.name, p.exe, try verbList(app, p) });
    }
    return code;
}

fn remove(app: *App, name: []const u8) !u8 {
    if (!validName(name)) {
        try app.err.print("nix: \"{s}\" is not a pack name\n", .{name});
        return 1;
    }
    const path = try installedPath(app.arena, app.home, name);
    Io.Dir.cwd().deleteFile(app.io, path) catch |e| {
        if (e == error.FileNotFound) {
            try app.err.print("nix: no pack \"{s}\" is installed\n", .{name});
        } else try app.err.print("nix: remove {s}: {s}\n", .{ path, @errorName(e) });
        return 1;
    };
    try app.out.print("removed pack \"{s}\"\n", .{name});
    return 0;
}

test "parse: a well-formed pack" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const data =
        \\# a pack
        \\[pack]
        \\format = 1
        \\name = "kow"
        \\exe = "kowalski"
        \\spec = ["--agent", "--json"]
        \\
        \\[verbs]
        \\status = ["status", "--project-key", "{alias}"]
        \\stop = [
        \\  "stop",
        \\]
        \\
    ;
    var problem: []const u8 = "";
    const p = try parse(a, data, &problem);
    try std.testing.expectEqualStrings("kow", p.name);
    try std.testing.expectEqualStrings("kowalski", p.exe);
    try std.testing.expectEqual(@as(usize, 2), p.spec.len);
    try std.testing.expectEqual(@as(usize, 2), p.verbs.len);
    try std.testing.expectEqual(@as(usize, 3), p.verb("STATUS").?.argv.len);
    try std.testing.expectEqual(@as(usize, 1), p.verb("stop").?.argv.len);
    try std.testing.expect(p.verb("zap") == null);
}

test "parse: refuses what a person could misread" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const head = "[pack]\nformat = 1\nname = \"t\"\nexe = \"t\"\n";
    const bad = [_][]const u8{
        "[pack]\nformat = 2\nname = \"t\"\nexe = \"t\"\n[verbs]\nx = [\"x\"]\n", // newer format
        "[pack]\nname = \"t\"\nexe = \"t\"\n[verbs]\nx = [\"x\"]\n", // no format
        head ++ "[verbs]\n", // no verbs
        head ++ "shell = \"cmd\"\n[verbs]\nx = [\"x\"]\n", // unknown key
        head ++ "[actions]\nx = \"x\"\n", // unknown section
        head ++ "[verbs]\nx = [\"x\"]\nx = [\"y\"]\n", // duplicate verb
        head ++ "[verbs]\nx = \"x\"\n", // a string, not an argv
        head ++ "[verbs]\nx = [\"x\" \"y\"]\n", // malformed array
        head ++ "[verbs]\nx = []\n", // empty argv
        "[pack]\nformat = 1\nname = \"Bad Name\"\nexe = \"t\"\n[verbs]\nx = [\"x\"]\n",
    };
    for (bad) |data| {
        var problem: []const u8 = "";
        try std.testing.expectError(error.BadPack, parse(a, data, &problem));
        try std.testing.expect(problem.len > 0);
    }
}

test "fill: {alias} in the template only, every occurrence" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const out = try fill(a, &.{ "status", "--project-key", "{alias}", "nix:{alias}/{alias}" }, "gaze");
    try std.testing.expectEqualStrings("gaze", out[2]);
    try std.testing.expectEqualStrings("nix:gaze/gaze", out[3]);
    const keyless = try fill(a, &.{"stop"}, "gaze");
    try std.testing.expectEqual(@as(usize, 1), keyless.len);
    try std.testing.expectEqualStrings("stop", keyless[0]);
}

test "the bundled kow pack parses, keys the project verbs and not the others" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var problem: []const u8 = "";
    const p = try parse(a, @embedFile("packs/kow.toml"), &problem);
    try std.testing.expectEqualStrings("kow", p.name);
    for ([_][]const u8{ "status", "day", "tasks", "track", "parallel", "new" }) |v| {
        const argv = p.verb(v).?.argv;
        try std.testing.expectEqualStrings(v, argv[0]);
        try std.testing.expectEqualStrings("--project-key", argv[argv.len - 2]);
        try std.testing.expectEqualStrings("{alias}", argv[argv.len - 1]);
    }
    for ([_][]const u8{ "stop", "pause", "resume", "note", "rename" }) |v| {
        const argv = p.verb(v).?.argv;
        for (argv) |w| try std.testing.expect(std.mem.indexOf(u8, w, "{alias}") == null);
    }
    try std.testing.expect(p.verb("post") == null);
    try std.testing.expectEqual(@as(usize, 11), p.verbs.len);
}
