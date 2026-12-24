const std = @import("std");
const app_zig = @import("app.zig");
const actions = @import("actions.zig");
const bin_exports = @import("bin_exports.zig");
const exports = @import("exports.zig");
const palette = @import("palette.zig");
const proc = @import("proc.zig");
const store = @import("store.zig");
const util = @import("util.zig");

const App = app_zig.App;

const usage_line = "usage: nix --commands [text] [--json]\n";

pub const Tool = struct {
    name: []const u8,
    file: []const u8,
    alias: []const u8,
    path: []const u8,
    summary: []const u8,
    runs: []const u8,
    missing: bool,
};

const OwnerDecls = struct {
    alias: []const u8,
    dir: []const u8,
    decls: []const actions.Action,
};

pub const ParsedArgs = union(enum) {
    help,
    run: ?[]const u8,
    bad_flag: []const u8,
    extra_arg,
};

pub fn parseArgs(rest: []const []const u8) ParsedArgs {
    var query: ?[]const u8 = null;
    var after_sep = false;
    var help = false;
    for (rest) |a| {
        if (after_sep) {
            if (query != null) return .extra_arg;
            query = a;
        } else if (std.mem.eql(u8, a, "--")) {
            after_sep = true;
        } else if (app_zig.isGlobalFlag(a)) {
            continue;
        } else if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            help = true;
        } else if (a.len > 1 and a[0] == '-') {
            return .{ .bad_flag = a };
        } else {
            if (query != null) return .extra_arg;
            query = a;
        }
    }
    if (help) return .help;
    return .{ .run = query };
}

pub fn cmdCommands(app: *App, rest: [][]const u8) !u8 {
    const query = switch (parseArgs(rest)) {
        .help => {
            try app.out.writeAll(usage_line);
            return 0;
        },
        .bad_flag => |flag| {
            try app.err.print("nix: unknown flag \"{s}\" for --commands\n", .{flag});
            try app.err.writeAll(usage_line);
            return 2;
        },
        .extra_arg => {
            try app.err.writeAll(usage_line);
            return 2;
        },
        .run => |q| q,
    };

    const installed = try exports.load(app.arena, app.io, app.home);
    if (installed.len == 0) {
        if (app.json) try app.out.writeAll("[]\n");
        try app.err.writeAll("no [bin] tools installed - add [bin] entries to an actions.toml and run `nix --sync-bin`\n");
        return 1;
    }

    const tools = try collect(app, installed);

    if (query) |q| {
        if (findExact(tools, q)) |tool| {
            if (app.json) {
                const one = [_]Tool{tool};
                try app.out.writeAll(try renderJson(app.arena, &one));
            } else {
                try app.out.writeAll(try renderDetail(app.arena, tool));
            }
            return 0;
        }
        const matched = try filterTools(app.arena, tools, q);
        if (matched.len == 0) {
            if (app.json) {
                try app.out.writeAll("[]\n");
            } else {
                try app.err.print("nix: no commands matching \"{s}\"\n", .{q});
            }
            return 1;
        }
        if (app.json) {
            try app.out.writeAll(try renderJson(app.arena, matched));
        } else {
            try app.out.writeAll(try renderList(app.arena, matched));
        }
        return 0;
    }

    if (app.json) {
        try app.out.writeAll(try renderJson(app.arena, tools));
    } else {
        try app.out.writeAll(try renderList(app.arena, tools));
    }
    return 0;
}

fn warnRead(app: *App, path: []const u8, err: anyerror) !void {
    try app.err.print("nix: warning: cannot read {s}: {s}\n", .{ path, @errorName(err) });
}

fn readDeclared(app: *App, path: []const u8) ![]actions.Action {
    return bin_exports.declaredAt(app.arena, app.io, path) catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => {
            try warnRead(app, path, e);
            return &.{};
        },
    };
}

fn collect(app: *App, installed: []const exports.Installed) ![]Tool {
    const aliases_path = try store.aliasesPath(app.arena, app.home);
    const alias_data = store.readAliasesFile(app.arena, app.io, app.home) catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => blk: {
            try warnRead(app, aliases_path, e);
            break :blk "";
        },
    };
    const aliases = try store.loadAliases(app.arena, alias_data);
    var cache: std.ArrayList(OwnerDecls) = .empty;
    var out: std.ArrayList(Tool) = .empty;

    for (installed) |m| {
        const name = exports.nameStem(m.file);
        const installed_path = try std.fs.path.join(app.arena, &.{ app.home, "bin", m.file });
        const owner = try loadOwnerDecls(app, aliases.items, &cache, m.alias);
        const decl = findQualifyingDecl(owner.decls, owner.dir, m);
        const raw_summary = if (decl) |d| d.description else "";
        const raw_runs = try resolveRuns(app.arena, m, owner.dir, decl);
        try out.append(app.arena, .{
            .name = try sanitizeText(app.arena, name),
            .file = try sanitizeText(app.arena, m.file),
            .alias = try sanitizeText(app.arena, m.alias),
            .path = try sanitizeText(app.arena, installed_path),
            .summary = std.mem.trim(u8, try sanitizeText(app.arena, raw_summary), " "),
            .runs = try sanitizeText(app.arena, raw_runs),
            .missing = !proc.fileExists(app.io, installed_path),
        });
    }

    std.mem.sort(Tool, out.items, {}, lessThan);
    return out.items;
}

fn loadOwnerDecls(
    app: *App,
    aliases: []const store.Alias,
    cache: *std.ArrayList(OwnerDecls),
    alias: []const u8,
) !OwnerDecls {
    for (cache.items) |entry| {
        if (store.eqlFoldAscii(entry.alias, alias)) return entry;
    }

    if (store.eqlFoldAscii(alias, actions.default_owner)) {
        const decls = try readDeclared(app, try actions.defaultPath(app.arena, app.home));
        const entry: OwnerDecls = .{ .alias = alias, .dir = "", .decls = decls };
        try cache.append(app.arena, entry);
        return entry;
    }

    var dir: []const u8 = "";
    for (aliases) |a| {
        if (store.eqlFoldAscii(a.name, alias)) {
            dir = try store.fromSlash(app.arena, a.path);
            break;
        }
    }

    // Missing alias or unreachable dir means declarations are unknown; do not read central.
    if (dir.len == 0 or !proc.pathExists(app.io, dir)) {
        const entry: OwnerDecls = .{ .alias = alias, .dir = "", .decls = &.{} };
        try cache.append(app.arena, entry);
        return entry;
    }

    var decls: std.ArrayList(actions.Action) = .empty;
    try decls.appendSlice(app.arena, try readDeclared(app, try actions.projectPath(app.arena, dir)));
    try decls.appendSlice(app.arena, try readDeclared(app, try actions.centralPath(app.arena, app.home, alias)));

    const entry: OwnerDecls = .{ .alias = alias, .dir = dir, .decls = decls.items };
    try cache.append(app.arena, entry);
    return entry;
}

pub fn declMatches(d: actions.Action, dir: []const u8, m: exports.Installed) bool {
    if (!store.eqlFoldAscii(d.name, exports.nameStem(m.file))) return false;
    if (m.action.len > 0) {
        return switch (bin_exports.actionRef(d.command)) {
            .action => |action_name| store.eqlFoldAscii(action_name, m.action),
            .file, .bad => false,
        };
    }
    if (dir.len == 0) return false;
    if (bin_exports.actionRef(d.command) != .file) return false;
    if (bin_exports.kindOf(d.command) == null) return false;
    const ext = std.fs.path.extension(d.command);
    const inst_ext = if (std.ascii.eqlIgnoreCase(ext, ".ps1")) ".cmd" else ext;
    return m.file.len == d.name.len + inst_ext.len and
        store.eqlFoldAscii(m.file[0..d.name.len], d.name) and
        store.eqlFoldAscii(m.file[d.name.len..], inst_ext);
}

fn findQualifyingDecl(decls: []const actions.Action, dir: []const u8, m: exports.Installed) ?actions.Action {
    for (decls) |d| if (declMatches(d, dir, m)) return d;
    return null;
}

fn resolveRuns(
    arena: std.mem.Allocator,
    m: exports.Installed,
    dir: []const u8,
    decl: ?actions.Action,
) ![]const u8 {
    if (m.action.len > 0) return std.fmt.allocPrint(arena, ":{s}", .{m.action});
    const d = decl orelse return "";
    return std.fs.path.resolve(arena, &.{ dir, d.command });
}

fn isDroppedControl(cp: u21) bool {
    return switch (cp) {
        0x00...0x1f,
        0x7f...0x9f,
        0x061c,
        0x200e,
        0x200f,
        0x2028...0x202e,
        0x2066...0x2069,
        => true,
        else => false,
    };
}

/// Replace invalid UTF-8 with U+FFFD, map tab to space, and drop terminal/bidi controls.
pub fn sanitizeText(arena: std.mem.Allocator, raw: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) {
        const b = raw[i];
        if (b == '\t') {
            try out.append(arena, ' ');
            i += 1;
            continue;
        }
        if (b < 0x80) {
            if (!isDroppedControl(b)) try out.append(arena, b);
            i += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(b) catch {
            try out.appendSlice(arena, &std.unicode.replacement_character_utf8);
            i += 1;
            continue;
        };
        if (i + seq_len > raw.len) {
            try out.appendSlice(arena, &std.unicode.replacement_character_utf8);
            i += 1;
            while (i < raw.len and (raw[i] & 0xc0) == 0x80) : (i += 1) {}
            continue;
        }
        const cp_or: ?u21 = switch (seq_len) {
            2 => std.unicode.utf8Decode2(raw[i..][0..2].*) catch null,
            3 => std.unicode.utf8Decode3(raw[i..][0..3].*) catch null,
            4 => std.unicode.utf8Decode4(raw[i..][0..4].*) catch null,
            else => unreachable,
        };
        if (cp_or) |cp| {
            if (!isDroppedControl(cp)) try out.appendSlice(arena, raw[i .. i + seq_len]);
            i += seq_len;
        } else {
            try out.appendSlice(arena, &std.unicode.replacement_character_utf8);
            i += 1;
        }
    }
    return out.items;
}

fn stripExe(s: []const u8) []const u8 {
    if (std.ascii.endsWithIgnoreCase(s, ".exe")) return s[0 .. s.len - 4];
    return s;
}

pub fn findExact(tools: []const Tool, query: []const u8) ?Tool {
    if (query.len == 0) return null;
    for (tools) |t| if (util.eqlFoldAscii(t.file, query)) return t;
    const base = stripExe(query);
    if (base.len == 0) return null;
    for (tools) |t| if (util.eqlFoldAscii(t.name, base)) return t;
    return null;
}

pub fn matchesFilter(t: Tool, query: []const u8) bool {
    if (query.len == 0) return true;
    return std.ascii.findIgnoreCase(t.name, query) != null or
        std.ascii.findIgnoreCase(t.alias, query) != null or
        std.ascii.findIgnoreCase(t.summary, query) != null;
}

pub fn filterTools(arena: std.mem.Allocator, tools: []const Tool, query: []const u8) ![]Tool {
    var out: std.ArrayList(Tool) = .empty;
    for (tools) |t| if (matchesFilter(t, query)) try out.append(arena, t);
    return out.items;
}

fn lessThan(_: void, a: Tool, b: Tool) bool {
    const fold = std.ascii.orderIgnoreCase(a.name, b.name);
    if (fold != .eq) return fold == .lt;
    const by_name = std.mem.order(u8, a.name, b.name);
    if (by_name != .eq) return by_name == .lt;
    return std.mem.lessThan(u8, a.file, b.file);
}

pub fn renderList(arena: std.mem.Allocator, tools: []const Tool) ![]const u8 {
    var name_w: usize = "NAME".len;
    var alias_w: usize = "ALIAS".len;
    for (tools) |t| {
        name_w = @max(name_w, t.name.len);
        alias_w = @max(alias_w, t.alias.len);
    }

    var buf: std.ArrayList(u8) = .empty;
    try palette.padInto(arena, &buf, "NAME", name_w + 2);
    try palette.padInto(arena, &buf, "ALIAS", alias_w + 2);
    try buf.appendSlice(arena, "SUMMARY\n");

    for (tools) |t| {
        try palette.padInto(arena, &buf, t.name, name_w + 2);
        try palette.padInto(arena, &buf, t.alias, alias_w + 2);
        if (t.summary.len > 0) {
            try buf.appendSlice(arena, app_zig.ellipsize(arena, t.summary));
        } else {
            try buf.appendSlice(arena, "(no summary)");
        }
        if (t.missing) try buf.appendSlice(arena, "  (missing)");
        try buf.append(arena, '\n');
    }
    return buf.items;
}

pub fn renderDetail(arena: std.mem.Allocator, t: Tool) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    try buf.print(arena, "name:     {s}\n", .{t.name});
    try buf.print(arena, "alias:    {s}\n", .{t.alias});
    if (t.missing) {
        try buf.print(arena, "path:     {s}  (missing)\n", .{t.path});
    } else {
        try buf.print(arena, "path:     {s}\n", .{t.path});
    }
    try buf.print(arena, "runs:     {s}\n", .{if (t.runs.len > 0) t.runs else "(unknown)"});
    try buf.print(arena, "summary:  {s}\n", .{if (t.summary.len > 0) t.summary else "(no summary)"});
    return buf.items;
}

pub fn renderJson(arena: std.mem.Allocator, tools: []const Tool) ![]const u8 {
    if (tools.len == 0) return "[]\n";
    var b: std.ArrayList(u8) = .empty;
    try b.appendSlice(arena, "[");
    for (tools, 0..) |t, i| {
        if (i > 0) try b.append(arena, ',');
        try b.appendSlice(arena, "\n  {\n    \"name\": ");
        try util.appendJsonString(arena, &b, t.name);
        try b.appendSlice(arena, ",\n    \"alias\": ");
        try util.appendJsonString(arena, &b, t.alias);
        try b.appendSlice(arena, ",\n    \"path\": ");
        try util.appendJsonString(arena, &b, t.path);
        try b.appendSlice(arena, ",\n    \"summary\": ");
        try util.appendJsonString(arena, &b, t.summary);
        try b.appendSlice(arena, ",\n    \"runs\": ");
        try util.appendJsonString(arena, &b, t.runs);
        try b.print(arena, ",\n    \"missing\": {s}\n  }}", .{if (t.missing) "true" else "false"});
    }
    try b.appendSlice(arena, "\n]\n");
    return b.items;
}

// ---- tests ------------------------------------------------------------------

test "parseArgs handles --, bare -, --help/-h, and rejects unknown flags" {
    try std.testing.expect(parseArgs(&.{"--help"}) == .help);
    try std.testing.expect(parseArgs(&.{"-h"}) == .help);
    try std.testing.expectEqualStrings("-", parseArgs(&.{"-"}).run.?);
    try std.testing.expectEqualStrings("--help", parseArgs(&.{ "--", "--help" }).run.?);
    try std.testing.expectEqualStrings("-x", parseArgs(&.{ "--", "-x" }).run.?);
    try std.testing.expect(parseArgs(&.{"--"}).run == null);
    try std.testing.expectEqualStrings("--bogus", parseArgs(&.{"--bogus"}).bad_flag);
    try std.testing.expect(parseArgs(&.{ "a", "b" }) == .extra_arg);
    try std.testing.expect(parseArgs(&.{ "--", "a", "b" }) == .extra_arg);
}

test "sanitizeText replaces invalid UTF-8 and drops control and bidi codepoints" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    try std.testing.expectEqualStrings("hello world", try sanitizeText(a, "hello\tworld"));
    try std.testing.expectEqualStrings("[31mred", try sanitizeText(a, "\x1b[31mred\x07\x00\x7f"));
    try std.testing.expectEqualStrings("ab", try sanitizeText(a, "a\xc2\x9bb"));
    try std.testing.expectEqualStrings("ab", try sanitizeText(a, "a\xe2\x80\xa8\xe2\x80\xa9b"));
    try std.testing.expectEqualStrings(
        "ab",
        try sanitizeText(a, "a\xd8\x9c\xe2\x80\x8e\xe2\x80\x8f\xe2\x80\xaa\xe2\x80\xae\xe2\x81\xa6\xe2\x81\xa9b"),
    );
    try std.testing.expectEqualStrings("caf\xc3\xa9", try sanitizeText(a, "caf\xc3\xa9"));
    try std.testing.expectEqualStrings("a\xef\xbf\xbdb\xef\xbf\xbd", try sanitizeText(a, "a\xffb\xe2\x80"));
    try std.testing.expect(std.unicode.utf8ValidateSlice(try sanitizeText(a, "x\xc0\xaf\xed\xa0\x80\x80y")));
}

test "declMatches accepts only declarations matching the manifest entry" {
    const action_m: exports.Installed = .{ .file = "ship.exe", .alias = "acme", .hash = "h", .action = "deploy" };
    try std.testing.expect(declMatches(.{ .name = "ship", .command = ":deploy" }, "D", action_m));
    try std.testing.expect(declMatches(.{ .name = "SHIP", .command = ":DEPLOY" }, "", action_m));
    try std.testing.expect(!declMatches(.{ .name = "ship", .command = ":rollback" }, "D", action_m));
    try std.testing.expect(!declMatches(.{ .name = "ship", .command = "bin/ship.exe" }, "D", action_m));

    const exe_m: exports.Installed = .{ .file = "tool.exe", .alias = "acme", .hash = "h" };
    try std.testing.expect(declMatches(.{ .name = "tool", .command = "zig-out/bin/tool.exe" }, "D", exe_m));
    try std.testing.expect(!declMatches(.{ .name = "tool", .command = "scripts/tool.cmd" }, "D", exe_m));
    try std.testing.expect(!declMatches(.{ .name = "tool", .command = ":run" }, "D", exe_m));
    try std.testing.expect(!declMatches(.{ .name = "tool", .command = "zig-out/bin/tool.exe" }, "", exe_m));

    const ps1_m: exports.Installed = .{ .file = "fmt.cmd", .alias = "acme", .hash = "h" };
    try std.testing.expect(declMatches(.{ .name = "fmt", .command = "scripts/fmt.ps1" }, "D", ps1_m));
    try std.testing.expect(declMatches(.{ .name = "fmt", .command = "scripts/fmt.cmd" }, "D", ps1_m));
    try std.testing.expect(!declMatches(.{ .name = "fmt", .command = "scripts/fmt.bat" }, "D", ps1_m));
}

test "findExact matches tool names case-insensitively with optional .exe" {
    const tools = [_]Tool{
        .{ .name = "go", .file = "go.cmd", .alias = "acme", .path = "p/go.cmd", .summary = "run wrapper", .runs = "s/go.cmd", .missing = false },
        .{ .name = "gopher", .file = "gopher.exe", .alias = "acme", .path = "p/gopher.exe", .summary = "server tool", .runs = "s/gopher.exe", .missing = false },
    };

    try std.testing.expectEqualStrings("go", findExact(&tools, "go").?.name);
    try std.testing.expectEqualStrings("go", findExact(&tools, "GO").?.name);
    try std.testing.expectEqualStrings("go", findExact(&tools, "go.cmd").?.name);
    try std.testing.expectEqualStrings("gopher", findExact(&tools, "GOPHER.EXE").?.name);
    try std.testing.expectEqualStrings("gopher", findExact(&tools, "gopher").?.name);
    try std.testing.expect(findExact(&tools, "goph") == null);
    try std.testing.expect(findExact(&tools, ".exe") == null);
    try std.testing.expect(findExact(&tools, "") == null);
}

test "filterTools matches name, alias, and summary case-insensitively" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const tools = [_]Tool{
        .{ .name = "ship", .file = "ship.exe", .alias = "acme", .path = "p/ship.exe", .summary = "Deploy release builds", .runs = ":deploy", .missing = false },
        .{ .name = "lint", .file = "lint.cmd", .alias = "beta", .path = "p/lint.cmd", .summary = "", .runs = "s/lint.cmd", .missing = false },
    };

    try std.testing.expectEqual(@as(usize, 2), (try filterTools(a, &tools, "")).len);
    const by_name = try filterTools(a, &tools, "SHI");
    try std.testing.expectEqual(@as(usize, 1), by_name.len);
    try std.testing.expectEqualStrings("ship", by_name[0].name);

    const by_alias = try filterTools(a, &tools, "BETA");
    try std.testing.expectEqual(@as(usize, 1), by_alias.len);
    try std.testing.expectEqualStrings("lint", by_alias[0].name);

    const by_summary = try filterTools(a, &tools, "release");
    try std.testing.expectEqual(@as(usize, 1), by_summary.len);
    try std.testing.expectEqualStrings("ship", by_summary[0].name);

    try std.testing.expectEqual(@as(usize, 0), (try filterTools(a, &tools, "no summary")).len);
    try std.testing.expectEqual(@as(usize, 0), (try filterTools(a, &tools, "nothing")).len);
}

test "renderList aligns columns, truncates long summaries, and marks missing tools" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const long_summary = "Portable release tool that validates all artifacts before uploading to the staging bucket.";
    const tools = [_]Tool{
        .{ .name = "a", .file = "a.exe", .alias = "acme", .path = "p/a.exe", .summary = long_summary, .runs = "s/a.exe", .missing = false },
        .{ .name = "longer", .file = "longer.exe", .alias = "_default", .path = "p/longer.exe", .summary = "", .runs = ":check", .missing = true },
    };

    const out = try renderList(a, &tools);
    var lines = std.mem.splitScalar(u8, out, '\n');
    const header = lines.next().?;
    const row0 = lines.next().?;
    const row1 = lines.next().?;

    try std.testing.expectEqual(std.mem.indexOf(u8, header, "ALIAS").?, std.mem.indexOf(u8, row0, "acme").?);
    try std.testing.expectEqual(std.mem.indexOf(u8, header, "ALIAS").?, std.mem.indexOf(u8, row1, "_default").?);
    try std.testing.expectEqual(std.mem.indexOf(u8, header, "SUMMARY").?, std.mem.indexOf(u8, row1, "(no summary)").?);
    try std.testing.expect(std.mem.endsWith(u8, row0, "..."));
    try std.testing.expect(std.mem.indexOf(u8, row0, "staging bucket") == null);
    try std.testing.expect(std.mem.endsWith(u8, row1, "(no summary)  (missing)"));
}

test "renderDetail prints full summary and all fields" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const long_summary = "Portable release tool that validates all artifacts before uploading to the staging bucket.";
    const present = try renderDetail(a, .{
        .name = "ship",
        .file = "ship.exe",
        .alias = "acme",
        .path = "C:\\home\\bin\\ship.exe",
        .summary = long_summary,
        .runs = ":deploy",
        .missing = false,
    });
    try std.testing.expect(std.mem.indexOf(u8, present, "name:     ship\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, present, "alias:    acme\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, present, "path:     C:\\home\\bin\\ship.exe\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, present, "runs:     :deploy\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, present, long_summary) != null);

    const gone = try renderDetail(a, .{
        .name = "old",
        .file = "old.exe",
        .alias = "acme",
        .path = "C:\\home\\bin\\old.exe",
        .summary = "",
        .runs = "",
        .missing = true,
    });
    try std.testing.expect(std.mem.indexOf(u8, gone, "path:     C:\\home\\bin\\old.exe  (missing)\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, gone, "runs:     (unknown)\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, gone, "summary:  (no summary)\n") != null);
}

test "renderJson emits valid untruncated JSON array and empty array" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    try std.testing.expectEqualStrings("[]\n", try renderJson(a, &.{}));

    const long_summary = "Quote \"here\" and a long description that must never be truncated in JSON output.";
    const tools = [_]Tool{
        .{
            .name = "tool",
            .file = "tool.exe",
            .alias = "acme",
            .path = "C:\\nix\\bin\\tool.exe",
            .summary = long_summary,
            .runs = "C:\\code\\acme\\tool.exe",
            .missing = true,
        },
    };
    const json_text = try renderJson(a, &tools);
    const Entry = struct {
        name: []const u8,
        alias: []const u8,
        path: []const u8,
        summary: []const u8,
        runs: []const u8,
        missing: bool,
    };
    const parsed = try std.json.parseFromSliceLeaky([]const Entry, a, json_text, .{});
    try std.testing.expectEqual(@as(usize, 1), parsed.len);
    try std.testing.expectEqualStrings("tool", parsed[0].name);
    try std.testing.expectEqualStrings("acme", parsed[0].alias);
    try std.testing.expectEqualStrings("C:\\nix\\bin\\tool.exe", parsed[0].path);
    try std.testing.expectEqualStrings(long_summary, parsed[0].summary);
    try std.testing.expectEqualStrings("C:\\code\\acme\\tool.exe", parsed[0].runs);
    try std.testing.expect(parsed[0].missing);
}
