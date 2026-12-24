//! The text side of `--grep --rev` and `--show --rev`: the arguments in, git's
//! output and nix's own headers out. Nothing here runs anything.

const std = @import("std");
const encoding = @import("encoding.zig");

const eql = std.mem.eql;

pub const grep_usage = "usage: nix <alias> [--no-prompt] --grep <pattern> --rev <rev> [--rev <rev>...] [-i] [-F] [-- <path>...]";
pub const show_usage = "usage: nix <alias> --show <path> --rev <rev> [--rev <rev>...] [--lines A:B]";

pub const Diag = struct { text: []const u8 = "", usage: []const u8 = "" };

pub const Fault = error{ Usage, OutOfMemory };

pub fn refuse(diag: *Diag, text: []const u8) Fault {
    diag.text = text;
    return error.Usage;
}

pub fn asked(args: []const []const u8) bool {
    for (args) |a| {
        if (eql(u8, a, "--")) return false;
        if (eql(u8, a, "--rev")) return true;
    }
    return false;
}

pub fn isGlob(rev: []const u8) bool {
    return std.mem.indexOfAny(u8, rev, "*?[") != null;
}

pub const Search = struct {
    pattern: []const u8,
    revs: []const []const u8,
    paths: []const []const u8,
    ignore_case: bool = false,
    fixed: bool = false,
};

pub const Reading = struct { path: []const u8, revs: []const []const u8, range: ?Range = null, range_text: []const u8 = "" };

pub const Range = struct { first: usize, last: ?usize };

fn lineCount(text: []const u8) ?usize {
    if (text.len == 0) return null;
    const n = std.fmt.parseInt(usize, text, 10) catch return null;
    return if (n == 0) null else n;
}

pub fn parseRange(text: []const u8) ?Range {
    const colon = std.mem.indexOfScalar(u8, text, ':') orelse return null;
    if (text.len == 1) return null;
    const first: usize = if (colon == 0) 1 else lineCount(text[0..colon]) orelse return null;
    const last = if (colon + 1 == text.len) null else lineCount(text[colon + 1 ..]) orelse return null;
    if (last != null and last.? < first) return null;
    return .{ .first = first, .last = last };
}

pub fn relative(arena: std.mem.Allocator, raw: []const u8) !?[]const u8 {
    if (raw.len == 0 or raw[0] == '/' or raw[0] == '\\' or
        (raw.len >= 2 and std.ascii.isAlphabetic(raw[0]) and raw[1] == ':') or
        std.mem.indexOfScalar(u8, raw, 0) != null) return null;
    var out: std.ArrayList(u8) = .empty;
    var parts = std.mem.tokenizeAny(u8, raw, "/\\");
    while (parts.next()) |part| {
        if (eql(u8, part, ".")) continue;
        if (eql(u8, part, "..")) return null;
        if (out.items.len > 0) try out.append(arena, '/');
        try out.appendSlice(arena, part);
    }
    return if (out.items.len == 0) null else out.items;
}

fn notUnder(arena: std.mem.Allocator, raw: []const u8, diag: *Diag) Fault {
    return refuse(diag, std.fmt.allocPrint(arena, "\"{s}\" is not a path relative to the alias dir", .{raw}) catch return error.OutOfMemory);
}

fn readRev(args: []const []const u8, at: *usize, diag: *Diag) Fault![]const u8 {
    at.* += 1;
    const rev = if (at.* < args.len) args[at.*] else "";
    if (rev.len == 0 or rev[0] == '-') return refuse(diag, "--rev needs a revision, and one that does not start with -");
    return rev;
}

pub fn parseGrep(arena: std.mem.Allocator, args: []const []const u8, diag: *Diag) Fault!Search {
    var out = Search{ .pattern = "", .revs = &.{}, .paths = &.{} };
    var revs: std.ArrayList([]const u8) = .empty;
    var paths: std.ArrayList([]const u8) = .empty;
    var pattern: ?[]const u8 = null;
    var after_sep = false;
    var at: usize = 0;
    while (at < args.len) : (at += 1) {
        const a = args[at];
        if (after_sep) {
            const path = (try relative(arena, a)) orelse return notUnder(arena, a, diag);
            try paths.append(arena, path);
        } else if (eql(u8, a, "--")) {
            after_sep = true;
        } else if (eql(u8, a, "--rev")) {
            try revs.append(arena, try readRev(args, &at, diag));
        } else if (eql(u8, a, "-i")) {
            out.ignore_case = true;
        } else if (eql(u8, a, "-F")) {
            out.fixed = true;
        } else if (a.len > 1 and a[0] == '-') {
            return refuse(diag, try std.fmt.allocPrint(arena, "--rev search takes no flag \"{s}\"; it takes -i and -F (use \\b for word boundaries)", .{a}));
        } else if (pattern == null) {
            pattern = a;
        } else return refuse(diag, try std.fmt.allocPrint(arena, "unexpected \"{s}\"; paths go after --", .{a}));
    }
    const typed = pattern orelse "";
    if (typed.len == 0) return refuse(diag, "--grep needs a pattern");
    if (std.mem.indexOfAny(u8, typed, "\x00\r\n") != null) return refuse(diag, "--grep --rev needs a single-line pattern without NUL or a carriage return");
    if (revs.items.len == 0) return refuse(diag, "--grep needs --rev <rev> to search git revisions");
    out.pattern = typed;
    out.revs = revs.items;
    out.paths = paths.items;
    return out;
}

pub fn parseShow(arena: std.mem.Allocator, args: []const []const u8, diag: *Diag) Fault!Reading {
    var revs: std.ArrayList([]const u8) = .empty;
    var path: ?[]const u8 = null;
    var range: ?Range = null;
    var range_text: []const u8 = "";
    var verbatim = false;
    var at: usize = 0;
    while (at < args.len) : (at += 1) {
        const a = args[at];
        if (verbatim) {
            if (path != null) return refuse(diag, try std.fmt.allocPrint(arena, "unexpected \"{s}\"", .{a}));
            path = a;
        } else if (eql(u8, a, "--")) {
            verbatim = true;
        } else if (eql(u8, a, "--rev")) {
            try revs.append(arena, try readRev(args, &at, diag));
        } else if (eql(u8, a, "--lines")) {
            if (range != null) return refuse(diag, "--lines takes one range: A:B, A: or :B");
            at += 1;
            const typed = if (at < args.len) args[at] else "";
            range = parseRange(typed) orelse return refuse(diag, if (typed.len == 0)
                "--lines takes a range: A:B, A: or :B"
            else
                try std.fmt.allocPrint(arena, "--lines \"{s}\" is not a range A:B, A: or :B", .{typed}));
            range_text = typed;
        } else if (a.len > 1 and a[0] == '-') {
            return refuse(diag, try std.fmt.allocPrint(arena, "--show takes no flag \"{s}\"; it takes --rev and --lines", .{a}));
        } else if (path == null) {
            path = a;
        } else return refuse(diag, try std.fmt.allocPrint(arena, "unexpected \"{s}\"", .{a}));
    }
    const raw = path orelse "";
    if (raw.len == 0) return refuse(diag, "--show needs a path");
    const file = (try relative(arena, raw)) orelse return notUnder(arena, raw, diag);
    if (revs.items.len == 0) return refuse(diag, "--show needs --rev <rev> to read git revisions");
    return .{ .path = file, .revs = revs.items, .range = range, .range_text = range_text };
}

pub const Name = struct { name: []const u8, hash: []const u8, short: []const u8 = "", date: []const u8 = "" };

pub const RefKind = enum { commit, tag, other, symbolic };
pub const Ref = struct { name: []const u8, hash: []const u8, kind: RefKind };

fn shortName(ref: []const u8) ?[]const u8 {
    for ([_][]const u8{ "refs/heads/", "refs/remotes/", "refs/tags/" }) |prefix| {
        if (std.mem.startsWith(u8, ref, prefix)) return if (ref.len > prefix.len) ref[prefix.len..] else null;
    }
    return null;
}

pub fn parseRef(line: []const u8) ?Ref {
    var fields = std.mem.splitScalar(u8, line, 0);
    const ref = fields.next() orelse return null;
    const kind = fields.next() orelse return null;
    const peeled_kind = fields.next() orelse return null;
    const object = fields.next() orelse return null;
    const peeled = fields.next() orelse return null;
    const symref = fields.next() orelse return null;
    const name = shortName(ref) orelse return null;
    if (symref.len > 0) return .{ .name = name, .hash = object, .kind = .symbolic };
    if (eql(u8, kind, "commit")) return .{ .name = name, .hash = object, .kind = .commit };
    if (eql(u8, peeled_kind, "commit")) return .{ .name = name, .hash = peeled, .kind = .commit };
    return .{ .name = name, .hash = object, .kind = if (eql(u8, peeled_kind, "tag")) .tag else .other };
}

pub const Row = struct { path: []const u8, line: usize, text: []const u8 };

// git grep -z separates the path and line number with NUL and ends each row with LF.
pub fn parseRows(arena: std.mem.Allocator, out: []const u8, tree: []const u8) !?[]Row {
    var rows: std.ArrayList(Row) = .empty;
    var at: usize = 0;
    while (at < out.len) {
        const head_end = std.mem.indexOfScalarPos(u8, out, at, 0) orelse return null;
        const head = out[at..head_end];
        if (head.len <= tree.len or !std.mem.startsWith(u8, head, tree) or head[tree.len] != ':') return null;
        const line_end = std.mem.indexOfScalarPos(u8, out, head_end + 1, 0) orelse return null;
        const line = std.fmt.parseInt(usize, out[head_end + 1 .. line_end], 10) catch return null;
        const text_end = std.mem.indexOfScalarPos(u8, out, line_end + 1, '\n') orelse out.len;
        const text = out[line_end + 1 .. text_end];
        at = @min(text_end + 1, out.len);
        if (std.mem.indexOfScalar(u8, text, 0) != null) continue;
        try rows.append(arena, .{ .path = head[tree.len + 1 ..], .line = line, .text = text });
    }
    std.mem.sort(Row, rows.items, {}, rowBefore);
    return rows.items;
}

pub fn rowBefore(_: void, a: Row, b: Row) bool {
    return switch (std.mem.order(u8, a.path, b.path)) {
        .lt => true,
        .gt => false,
        .eq => a.line < b.line,
    };
}

pub fn renderRows(arena: std.mem.Allocator, rows: []const Row, codepage: u32) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (rows) |row| {
        try out.print(arena, "{s}:{d}:", .{ try encoding.text(arena, row.path, codepage), row.line });
        try out.appendSlice(arena, try encoding.text(arena, row.text, codepage));
        try out.append(arena, '\n');
    }
    return out.items;
}

pub const Lines = struct { text: []const u8, total: usize };

pub fn selectLines(arena: std.mem.Allocator, text: []const u8, range: Range) !Lines {
    if (text.len == 0) return .{ .text = "", .total = 0 };
    const body = if (text[text.len - 1] == '\n') text[0 .. text.len - 1] else text;
    var out: std.ArrayList(u8) = .empty;
    var total: usize = 0;
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |line| {
        total += 1;
        if (total < range.first or (range.last != null and total > range.last.?)) continue;
        try out.appendSlice(arena, line);
        try out.append(arena, '\n');
    }
    return .{ .text = out.items, .total = total };
}

pub fn rowKey(arena: std.mem.Allocator, rows: []const Row, codepage: u32) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (rows) |row| {
        const path = try encoding.text(arena, row.path, codepage);
        const text = try encoding.text(arena, row.text, codepage);
        try out.print(arena, "{d}:{s}{d}:{d}:{s}", .{ path.len, path, row.line, text.len, text });
    }
    return out.items;
}

pub fn groupOf(arena: std.mem.Allocator, keys: []const ?[]const u8) ![]usize {
    const group = try arena.alloc(usize, keys.len);
    for (keys, 0..) |key, i| {
        group[i] = i;
        if (key == null) continue;
        for (keys[0..i], 0..) |other, j| if (other != null and eql(u8, other.?, key.?)) {
            group[i] = group[j];
            break;
        };
    }
    return group;
}

pub fn members(arena: std.mem.Allocator, revisions: []const Name, group: []const usize, of: usize) ![]const Name {
    var out: std.ArrayList(Name) = .empty;
    for (revisions, group) |name, g| if (g == of) try out.append(arena, name);
    return out.items;
}

pub fn header(arena: std.mem.Allocator, revisions: []const Name, label: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "== ");
    if (label.len > 0) try out.print(arena, "{s} ", .{label});
    for (revisions, 0..) |name, i| try out.print(arena, "{s}{s} {s} {s}", .{ if (i == 0) "" else ", ", name.name, name.short, name.date });
    try out.append(arena, '\n');
    return out.items;
}

pub fn joined(arena: std.mem.Allocator, revisions: []const Name) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (revisions, 0..) |name, i| try out.print(arena, "{s}{s}", .{ if (i == 0) "" else ", ", name.name });
    return out.items;
}

test "asked: a --rev before -- makes the search one of git revisions" {
    try std.testing.expect(!asked(&.{}));
    try std.testing.expect(!asked(&.{"needle"}));
    try std.testing.expect(asked(&.{ "needle", "--rev", "release/1" }));
    try std.testing.expect(asked(&.{"--rev"}));
    try std.testing.expect(!asked(&.{ "needle", "--", "--rev" }));
}

test "isGlob: a wildcard makes a revision a pattern over ref names" {
    for ([_][]const u8{ "release/*", "v?", "v[12]", "origin/*" }) |rev| try std.testing.expect(isGlob(rev));
    for ([_][]const u8{ "HEAD", "HEAD~2", "origin/main", "v1.0", "main@{1}", "abc" }) |rev| try std.testing.expect(!isGlob(rev));
}

const Kind = enum { grep, show };

fn parse(arena: std.mem.Allocator, kind: Kind, args: []const []const u8, diag: *Diag) Fault!void {
    switch (kind) {
        .grep => _ = try parseGrep(arena, args, diag),
        .show => _ = try parseShow(arena, args, diag),
    }
}

fn parseFail(kind: Kind, args: []const []const u8, fragment: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var diag = Diag{};
    try std.testing.expectError(error.Usage, parse(arena_state.allocator(), kind, args, &diag));
    try std.testing.expect(std.mem.indexOf(u8, diag.text, fragment) != null);
    try std.testing.expect(std.mem.indexOf(u8, diag.text, "usage:") == null);
}

test "--grep --rev arguments: a pattern, revisions, three flags, paths after --" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var diag = Diag{};
    const s = try parseGrep(a, &.{ "needle", "--rev", "release/1", "--rev", "origin/main", "-i", "-F", "--", "src\\a.txt", "./b" }, &diag);
    try std.testing.expectEqualStrings("needle", s.pattern);
    try std.testing.expectEqual(@as(usize, 2), s.revs.len);
    try std.testing.expectEqualStrings("release/1", s.revs[0]);
    try std.testing.expectEqualStrings("origin/main", s.revs[1]);
    try std.testing.expect(s.ignore_case and s.fixed);
    try std.testing.expectEqual(@as(usize, 2), s.paths.len);
    try std.testing.expectEqualStrings("src/a.txt", s.paths[0]);
    try std.testing.expectEqualStrings("b", s.paths[1]);
    const bare = try parseGrep(a, &.{ "-i", "--rev", "HEAD", "needle" }, &diag);
    try std.testing.expectEqualStrings("needle", bare.pattern);
    try std.testing.expect(bare.ignore_case and !bare.fixed and bare.paths.len == 0);
    try std.testing.expectEqualStrings("-", (try parseGrep(a, &.{ "-", "--rev", "HEAD" }, &diag)).pattern);
    try std.testing.expectEqualStrings("-x.txt", (try parseGrep(a, &.{ "p", "--rev", "HEAD", "--", "-x.txt" }, &diag)).paths[0]);
}

test "--grep --rev refuses what is outside its syntax, naming what works" {
    try parseFail(.grep, &.{ "--rev", "HEAD" }, "needs a pattern");
    try parseFail(.grep, &.{ "", "--rev", "HEAD" }, "needs a pattern");
    try parseFail(.grep, &.{"needle"}, "needs --rev");
    try parseFail(.grep, &.{ "needle", "--rev" }, "needs a revision");
    try parseFail(.grep, &.{ "needle", "--rev", "-x" }, "needs a revision");
    try parseFail(.grep, &.{ "needle", "--rev", "HEAD", "-A2" }, "takes no flag \"-A2\"; it takes -i and -F");
    try parseFail(.grep, &.{ "needle", "--rev", "HEAD", "--all" }, "takes no flag \"--all\"");
    try parseFail(.grep, &.{ "needle", "--rev", "HEAD", "--lines", "1:2" }, "takes no flag \"--lines\"");
    try parseFail(.grep, &.{ "needle", "--rev", "HEAD", "src" }, "paths go after --");
    try parseFail(.grep, &.{ "needle", "--rev", "HEAD", "--", ".." }, "not a path relative to the alias dir");
}

test "--show arguments: a path, revisions, one range" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var diag = Diag{};
    const r = try parseShow(a, &.{ "src\\a.txt", "--rev", "release/1", "--rev", "main", "--lines", "2:" }, &diag);
    try std.testing.expectEqualStrings("src/a.txt", r.path);
    try std.testing.expectEqual(@as(usize, 2), r.revs.len);
    try std.testing.expectEqualStrings("main", r.revs[1]);
    try std.testing.expectEqual(@as(usize, 2), r.range.?.first);
    try std.testing.expect(r.range.?.last == null);
    try std.testing.expectEqualStrings("2:", r.range_text);
    const dash = try parseShow(a, &.{ "--lines", ":3", "--rev", "main", "--", "-dash.txt" }, &diag);
    try std.testing.expectEqualStrings("-dash.txt", dash.path);
    try std.testing.expectEqual(@as(usize, 1), dash.range.?.first);
    try std.testing.expectEqual(@as(?usize, 3), dash.range.?.last);
    try std.testing.expect((try parseShow(a, &.{ "a.txt", "--rev", "main" }, &diag)).range == null);
}

test "--show without --rev, and every other malformed form, is a usage error" {
    try parseFail(.show, &.{"a.txt"}, "needs --rev <rev>");
    try parseFail(.show, &.{}, "needs a path");
    try parseFail(.show, &.{ "--rev", "main" }, "needs a path");
    try parseFail(.show, &.{ "--rev", "main", "--", ".." }, "not a path relative to the alias dir");
    try parseFail(.show, &.{ "a.txt", "--rev" }, "needs a revision");
    try parseFail(.show, &.{ "a.txt", "--rev", "main", "--lines" }, "takes a range");
    for ([_][]const u8{ "3", ":", "0:3", "3:1", "a:b", "1:2:3", "99999999999999999999999999:2" }) |bad| {
        try parseFail(.show, &.{ "a.txt", "--rev", "main", "--lines", bad }, "is not a range");
    }
    try parseFail(.show, &.{ "a.txt", "--rev", "main", "--lines", "1:2", "--lines", "3:4" }, "takes one range");
    try parseFail(.show, &.{ "a.txt", "--rev", "main", "-i" }, "takes no flag \"-i\"; it takes --rev and --lines");
    try parseFail(.show, &.{ "a.txt", "b.txt", "--rev", "main" }, "unexpected \"b.txt\"");
    try parseFail(.show, &.{ "--", "a.txt", "b.txt", "--rev", "main" }, "unexpected \"b.txt\"");
}

test "--lines is a 1-based inclusive range, open at whichever end lacks a number" {
    const closed = parseRange("3:5").?;
    try std.testing.expectEqual(@as(usize, 3), closed.first);
    try std.testing.expectEqual(@as(?usize, 5), closed.last);
    const tail = parseRange("3:").?;
    try std.testing.expectEqual(@as(usize, 3), tail.first);
    try std.testing.expect(tail.last == null);
    const head = parseRange(":5").?;
    try std.testing.expectEqual(@as(usize, 1), head.first);
    try std.testing.expectEqual(@as(?usize, 5), head.last);
    try std.testing.expectEqual(@as(usize, 5), parseRange("5:5").?.first);
    for ([_][]const u8{ "", "5", ":", "0:5", "5:0", "5:4", "a:5", "5:b", " 1:2", "1 :2", "-1:2", "1:2:3", "99999999999999999999999999:2" }) |bad| {
        try std.testing.expect(parseRange(bad) == null);
    }
}

test "a path normalizes either slash style and refuses to leave the alias dir" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expectEqualStrings("src/a.txt", (try relative(a, "src\\a.txt")).?);
    try std.testing.expectEqualStrings("src/a.txt", (try relative(a, "./src//a.txt")).?);
    try std.testing.expectEqualStrings("a.txt", (try relative(a, "a.txt")).?);
    try std.testing.expectEqualStrings("-dash.txt", (try relative(a, "-dash.txt")).?);
    try std.testing.expectEqualStrings("notes r\xc3\xa9sum\xc3\xa9.txt", (try relative(a, "notes r\xc3\xa9sum\xc3\xa9.txt")).?);
    for ([_][]const u8{ "", ".", "/", "\\", "..", "a/..", "a/../b", "..\\a", "C:\\x", "c:x", "\\\\server\\share", "a\x00b" }) |bad| {
        try std.testing.expect((try relative(a, bad)) == null);
    }
}

test "groupOf gives equal results one number, by first appearance" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const group = try groupOf(a, &.{ "b", "a", "b", "", "a", "b", "" });
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 0, 3, 1, 0, 3 }, group);
    try std.testing.expectEqual(@as(usize, 0), (try groupOf(a, &.{})).len);
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 0, 1, 4 }, try groupOf(a, &.{ "x", "y", "x", "y", "z" }));
}

test "header names each revision with its short hash and date" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const revs = [_]Name{
        .{ .name = "origin/release/1", .hash = "b", .short = "b456d66", .date = "d1" },
        .{ .name = "origin/release/2", .hash = "b", .short = "b456d66", .date = "d1" },
    };
    try std.testing.expectEqualStrings("== origin/release/1 b456d66 d1, origin/release/2 b456d66 d1\n", try header(a, &revs, ""));
    try std.testing.expectEqualStrings("== no match: origin/release/1 b456d66 d1\n", try header(a, revs[0..1], "no match:"));
    try std.testing.expectEqualStrings("== missing: origin/release/1 b456d66 d1\n", try header(a, revs[0..1], "missing:"));
    try std.testing.expectEqualStrings("origin/release/1, origin/release/2", try joined(a, &revs));
    const three = revs ++ [_]Name{.{ .name = "c", .hash = "c" }};
    const group = try groupOf(a, &.{ "k", "k", "l" });
    const same = try members(a, &three, group, 0);
    try std.testing.expectEqual(@as(usize, 2), same.len);
    try std.testing.expectEqualStrings("origin/release/2", same[1].name);
}

test "parseRows reads git grep -z rows in path and line order, skipping a binary line" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const tree = "abc123";
    const out = "abc123:b.txt\x002\x00two: with colons\n" ++
        "abc123:caf\xe9.txt\x001\x00caf\xe9\r\n" ++
        "abc123:a.txt\x0010\x00ten\n" ++
        "abc123:a.txt\x002\x00nul\x00here\n" ++
        "abc123:a.txt\x002\x00last without newline";
    const rows = (try parseRows(a, out, tree)).?;
    try std.testing.expectEqual(@as(usize, 4), rows.len);
    try std.testing.expectEqualStrings("a.txt", rows[0].path);
    try std.testing.expectEqual(@as(usize, 2), rows[0].line);
    try std.testing.expectEqualStrings("last without newline", rows[0].text);
    try std.testing.expectEqual(@as(usize, 10), rows[1].line);
    try std.testing.expectEqualStrings("ten", rows[1].text);
    try std.testing.expectEqualStrings("b.txt", rows[2].path);
    try std.testing.expectEqualStrings("two: with colons", rows[2].text);
    try std.testing.expectEqualStrings("caf\xe9.txt", rows[3].path);
    try std.testing.expectEqualStrings("caf\xe9\r", rows[3].text);
    try std.testing.expectEqual(@as(usize, 0), (try parseRows(a, "", tree)).?.len);
    for ([_][]const u8{ "abc123:a.txt:1:text", "other:a.txt\x001\x00text\n", "abc123:a.txt\x00x\x00text\n" }) |bad| {
        try std.testing.expect((try parseRows(a, bad, tree)) == null);
    }
    try std.testing.expectEqualStrings(
        "a.txt:2:last without newline\n" ++
            "a.txt:10:ten\n" ++
            "b.txt:2:two: with colons\n" ++
            "caf\xc3\xa9.txt:1:café\r\n",
        try renderRows(a, rows, 1252),
    );
}

test "row keys keep fields distinct when two rows print identically" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const a = &.{Row{ .path = "a", .line = 1, .text = "b:2:needle" }};
    const b = &.{Row{ .path = "a:1:b", .line = 2, .text = "needle" }};
    try std.testing.expectEqualStrings(try renderRows(arena, a, 1252), try renderRows(arena, b, 1252));
    try std.testing.expect(!eql(u8, try rowKey(arena, a, 1252), try rowKey(arena, b, 1252)));
}

test "selectLines keeps line ends and counts a last line without one" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const text = "one\r\ntwo\r\nthree\nfour";
    const middle = try selectLines(a, text, .{ .first = 2, .last = 3 });
    try std.testing.expectEqualStrings("two\r\nthree\n", middle.text);
    try std.testing.expectEqual(@as(usize, 4), middle.total);
    try std.testing.expectEqualStrings("four\n", (try selectLines(a, text, .{ .first = 4, .last = null })).text);
    try std.testing.expectEqualStrings("one\r\n", (try selectLines(a, text, .{ .first = 1, .last = 1 })).text);
    const past = try selectLines(a, text, .{ .first = 9, .last = 99 });
    try std.testing.expectEqualStrings("", past.text);
    try std.testing.expectEqual(@as(usize, 4), past.total);
    try std.testing.expectEqual(@as(usize, 0), (try selectLines(a, "", .{ .first = 1, .last = null })).total);
    try std.testing.expectEqual(@as(usize, 1), (try selectLines(a, "\n", .{ .first = 1, .last = null })).total);
}

test "parseRef: short names, peeled tags, symbolic refs skipped" {
    const branch = parseRef("refs/heads/release/1\x00commit\x00\x003167eb9\x00\x00").?;
    try std.testing.expectEqualStrings("release/1", branch.name);
    try std.testing.expectEqualStrings("3167eb9", branch.hash);
    try std.testing.expectEqual(RefKind.commit, branch.kind);
    try std.testing.expectEqualStrings("origin/main", parseRef("refs/remotes/origin/main\x00commit\x00\x00ef3c5db\x00\x00").?.name);
    const tag = parseRef("refs/tags/v1\x00tag\x00commit\x00ace3119\x00d6eb18c\x00").?;
    try std.testing.expectEqualStrings("v1", tag.name);
    try std.testing.expectEqualStrings("d6eb18c", tag.hash);
    try std.testing.expectEqual(RefKind.commit, tag.kind);
    try std.testing.expectEqual(RefKind.symbolic, parseRef("refs/remotes/origin/HEAD\x00commit\x00\x00ef3c5db\x00\x00refs/remotes/origin/main").?.kind);
    try std.testing.expectEqual(RefKind.other, parseRef("refs/tags/data\x00tag\x00blob\x00ace3119\x00d6eb18c\x00").?.kind);
    try std.testing.expect(parseRef("") == null);
    try std.testing.expect(parseRef("refs/prefetch/main\x00commit\x00\x00ef3c5db\x00\x00") == null);
}
