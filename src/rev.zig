//! `--grep --rev` and `--show --rev`: search and read the git revisions of an
//! alias dir. Both read the object database only: nothing is fetched, checked
//! out, or written to the index or the working tree.

const std = @import("std");
const app_zig = @import("app.zig");
const encoding = @import("encoding.zig");
const proc = @import("proc.zig");
const resolve = @import("resolve.zig");
const rev_text = @import("rev_text.zig");
const spawner = @import("spawn.zig");

const App = app_zig.App;
const Diag = rev_text.Diag;
const Name = rev_text.Name;
const Row = rev_text.Row;
const Search = rev_text.Search;
const eql = std.mem.eql;

test "revision Git status preserves Windows exit codes above one byte" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var child = try spawner.spawn(io, .{ .argv = &.{ "cmd.exe", "/d", "/c", "exit 256" } });
    defer child.kill(io);
    try std.testing.expectEqual(@as(u32, 256), try proc.waitStatus(io, &child));
}

pub const grep_usage = rev_text.grep_usage;
pub const show_usage = rev_text.show_usage;

// Bound git log arguments to fit the Windows command line.
const hash_batch = 96;

const Repo = struct {
    app: *App,
    git: []const u8,
    dir: []const u8,
    env: *std.process.Environ.Map,
    codepage: u32,
    names: []Name = &.{},

    fn run(self: Repo, quiet: bool, input: ?[]const u8, args: []const []const u8) !proc.FilterResult {
        return self.runAlloc(self.app.arena, quiet, input, args);
    }

    fn runAlloc(self: Repo, arena: std.mem.Allocator, quiet: bool, input: ?[]const u8, args: []const []const u8) !proc.FilterResult {
        const app = self.app;
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(arena, &.{ self.git, "--no-pager", "-c", "core.fsmonitor=false", "-c", "protocol.allow=never", "-c", "grep.fullName=false", "-c", "submodule.recurse=false", "--literal-pathspecs" });
        try argv.appendSlice(arena, args);
        try app.err.flush();
        var child = try spawner.spawn(app.io, .{
            .argv = argv.items,
            .cwd = .{ .path = self.dir },
            .stdin = if (input != null) .pipe else .ignore,
            .stdout = .pipe,
            .stderr = if (quiet) .ignore else .inherit,
            .environ_map = self.env,
        });
        var writer: ?std.Io.Future(std.Io.File.Writer.Error!void) = null;
        errdefer {
            child.kill(app.io);
            if (writer) |*task| task.await(app.io) catch {};
        }
        // Git can fill stdout before it consumes the rest of stdin.
        if (input) |data| {
            writer = try app.io.concurrent(sendInput, .{ app.io, child.stdin.?, data });
            child.stdin = null;
        }
        var buf: [4096]u8 = undefined;
        var reader = child.stdout.?.reader(app.io, &buf);
        const out = try reader.interface.allocRemaining(arena, .unlimited);
        const sent = if (writer) |*task| task.await(app.io) else {};
        writer = null;
        const status = try proc.waitStatus(app.io, &child);
        if (status <= 1) try sent;
        return .{ .output = out, .code = @intCast(@min(status, 255)) };
    }
};

fn sendInput(io: std.Io, pipe: std.Io.File, data: []const u8) std.Io.File.Writer.Error!void {
    defer pipe.close(io);
    try pipe.writeStreamingAll(io, data);
}
fn gitEnv(app: *App) !*std.process.Environ.Map {
    const env = try app.arena.create(std.process.Environ.Map);
    env.* = try app.env().clone(app.arena);
    // Under a UTF-8 locale git reads patterns as UTF-8 and rejects the legacy-encoded one.
    try env.put("LC_ALL", "C");
    try env.put("LANG", "C");
    // Git skips charset initialization if its translation directory is missing.
    try env.put("GIT_TEXTDOMAINDIR", ".");
    _ = env.orderedRemove("LANGUAGE");
    try env.put("GIT_OPTIONAL_LOCKS", "0");
    try env.put("GIT_TERMINAL_PROMPT", "0");
    try env.put("GIT_NO_LAZY_FETCH", "1");
    _ = env.orderedRemove("GIT_ALLOW_PROTOCOL");
    for ([_][]const u8{ "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY", "GIT_COMMON_DIR" }) |name| _ = env.orderedRemove(name);
    return env;
}

fn fail(comptime T: type, diag: *Diag, text: []const u8) ?T {
    diag.text = text;
    return null;
}

fn open(app: *App, alias: []const u8, revs: []const []const u8, diag: *Diag) !?Repo {
    const dir = try resolve.resolveAliasPath(app, alias);
    if (dir == null) return null;
    const cfg = try app_zig.loadConfig(app);
    if (cfg.git_legacy_codepage_bad) |bad| {
        return fail(Repo, diag, try std.fmt.allocPrint(app.arena, "[git] legacy_codepage must be a number, not \"{s}\"", .{bad}));
    }
    if (!encoding.supported(cfg.git_legacy_codepage)) {
        return fail(Repo, diag, if (@import("builtin").os.tag == .windows)
            try std.fmt.allocPrint(app.arena, "[git] legacy_codepage {d} is unsupported; use a single-byte Windows code page", .{cfg.git_legacy_codepage})
        else
            try std.fmt.allocPrint(app.arena, "[git] legacy_codepage {d} is not supported here; only 1252 is", .{cfg.git_legacy_codepage}));
    }
    const git = (try app_zig.pathTool(app, "git")) orelse return fail(Repo, diag, "git not found on PATH");
    var repo = Repo{ .app = app, .git = git, .dir = dir.?, .env = try gitEnv(app), .codepage = cfg.git_legacy_codepage };
    repo.names = (try names(repo, revs, diag)) orelse return null;
    return repo;
}

fn opened(app: *App, alias: []const u8, revs: []const []const u8, diag: *Diag) !?Repo {
    return open(app, alias, revs, diag) catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => fail(Repo, diag, try std.fmt.allocPrint(app.arena, "git could not start at {s}", .{alias})),
    };
}

fn globbed(repo: Repo, rev: []const u8) !?[]Name {
    const arena = repo.app.arena;
    const r = try repo.run(false, null, &.{
        "for-each-ref",
        "--format=%(refname)%00%(objecttype)%00%(*objecttype)%00%(objectname)%00%(*objectname)%00%(symref)",
        try std.fmt.allocPrint(arena, "refs/heads/{s}", .{rev}),
        try std.fmt.allocPrint(arena, "refs/remotes/{s}", .{rev}),
        try std.fmt.allocPrint(arena, "refs/tags/{s}", .{rev}),
    });
    if (r.code != 0) return null;
    var out: std.ArrayList(Name) = .empty;
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, r.output, "\n"), '\n');
    while (lines.next()) |line| {
        const ref = rev_text.parseRef(line) orelse continue;
        const hash = switch (ref.kind) {
            .symbolic => continue,
            .commit => ref.hash,
            .tag => try resolveCommit(repo, ref.hash),
            .other => null,
        };
        if (hash) |commit| {
            try out.append(arena, .{ .name = ref.name, .hash = commit });
        } else try repo.app.err.print("nix: skipping {s}: not a commit\n", .{ref.name});
    }
    return out.items;
}

fn describe(repo: Repo, list: []Name) !bool {
    const arena = repo.app.arena;
    var start: usize = 0;
    while (start < list.len) : (start += hash_batch) {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(arena, &.{ "log", "--no-show-signature", "--no-walk=unsorted", "--format=%H%x00%h%x00%cs" });
        const batch = list[start..@min(start + hash_batch, list.len)];
        for (batch) |name| try argv.append(arena, name.hash);
        try argv.append(arena, "--");
        const r = try repo.run(false, null, argv.items);
        if (r.code != 0) return false;
        var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, r.output, "\n"), '\n');
        while (lines.next()) |line| {
            var fields = std.mem.splitScalar(u8, line, 0);
            const full = fields.next() orelse return false;
            const short = fields.next() orelse return false;
            const date = fields.next() orelse return false;
            if (full.len == 0 or short.len == 0 or date.len == 0) return false;
            for (batch) |*name| if (eql(u8, name.hash, full)) {
                name.short = short;
                name.date = date;
            };
        }
    }
    for (list) |name| if (name.short.len == 0) return false;
    return true;
}

fn atDir(repo: Repo, what: []const u8) ![]const u8 {
    return std.fmt.allocPrint(repo.app.arena, "{s} at {s}", .{ what, repo.dir });
}

fn resolveCommit(repo: Repo, rev: []const u8) !?[]const u8 {
    const obj = try repo.run(true, null, &.{ "rev-parse", "--verify", "--quiet", "--end-of-options", rev });
    if (obj.code != 0) return null;
    const oid = std.mem.trimEnd(u8, obj.output, "\r\n");
    const expr = try std.fmt.allocPrint(repo.app.arena, "{s}^{{commit}}", .{oid});
    const r = try repo.run(true, null, &.{ "rev-parse", "--verify", "--quiet", "--end-of-options", expr });
    return if (r.code == 0) std.mem.trim(u8, r.output, " \r\n") else null;
}

fn names(repo: Repo, revs: []const []const u8, diag: *Diag) !?[]Name {
    const arena = repo.app.arena;
    var list: std.ArrayList(Name) = .empty;
    for (revs) |rev| {
        if (rev_text.isGlob(rev)) {
            const hits = (try globbed(repo, rev)) orelse return fail([]Name, diag, try atDir(repo, "cannot read a git repository"));
            if (hits.len == 0) return fail([]Name, diag, try std.fmt.allocPrint(arena, "--rev \"{s}\" matches no branch, remote branch or tag", .{rev}));
            try list.appendSlice(arena, hits);
            continue;
        }
        const hash = (try resolveCommit(repo, rev)) orelse {
            // Quiet above; this run lets git say why when the repository itself is the problem.
            const probe = try repo.run(false, null, &.{ "rev-parse", "--git-dir" });
            if (probe.code != 0) return fail([]Name, diag, try atDir(repo, "cannot read a git repository"));
            return fail([]Name, diag, try std.fmt.allocPrint(arena, "--rev \"{s}\" does not name a commit here", .{rev}));
        };
        try list.append(arena, .{ .name = rev, .hash = hash });
    }
    var kept: usize = 0;
    for (list.items) |name| {
        var seen = false;
        for (list.items[0..kept]) |other| if (eql(u8, other.name, name.name) and eql(u8, other.hash, name.hash)) {
            seen = true;
        };
        if (!seen) {
            list.items[kept] = name;
            kept += 1;
        }
    }
    const out = list.items[0..kept];
    if (!try describe(repo, out)) return fail([]Name, diag, try atDir(repo, "git could not read the commits"));
    return out;
}

const Blob = struct { oid: []const u8, size: usize };

fn gitRead(repo: Repo, arena: std.mem.Allocator, input: ?[]const u8, args: []const []const u8, diag: *Diag) ![]const u8 {
    const r = repo.runAlloc(arena, false, input, args) catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => return rev_text.refuse(diag, "could not read git cat-file output"),
    };
    if (r.code != 0) return rev_text.refuse(diag, "git cat-file failed");
    return r.output;
}

fn blobIds(repo: Repo, arena: std.mem.Allocator, specs: []const []const u8, diag: *Diag) ![]?Blob {
    const sep: u8 = for (specs) |spec| {
        if (std.mem.indexOfAny(u8, spec, "\r\n") != null) break 0;
    } else '\n';
    var input: std.ArrayList(u8) = .empty;
    for (specs) |spec| {
        try input.appendSlice(arena, spec);
        try input.append(arena, sep);
    }
    const args: []const []const u8 = if (sep == 0) &.{ "cat-file", "--batch-check", "-Z" } else &.{ "cat-file", "--batch-check" };
    const output = try gitRead(repo, arena, input.items, args, diag);
    const bad = "invalid git cat-file --batch-check output";
    const blobs = try arena.alloc(?Blob, specs.len);
    var lines = std.mem.splitScalar(u8, output, sep);
    for (blobs, specs) |*blob, spec| {
        const line = lines.next() orelse return rev_text.refuse(diag, bad);
        blob.* = null;
        if (std.mem.startsWith(u8, line, spec) and eql(u8, line[spec.len..], " missing")) continue;
        var fields = std.mem.splitScalar(u8, line, ' ');
        const oid = fields.next() orelse return rev_text.refuse(diag, bad);
        const kind = fields.next() orelse return rev_text.refuse(diag, bad);
        const size = std.fmt.parseInt(usize, fields.rest(), 10) catch return rev_text.refuse(diag, bad);
        if (eql(u8, kind, "blob")) blob.* = .{ .oid = oid, .size = size };
    }
    if ((lines.next() orelse return rev_text.refuse(diag, bad)).len != 0 or lines.next() != null) return rev_text.refuse(diag, bad);
    return blobs;
}

fn readBlob(repo: Repo, arena: std.mem.Allocator, blob: Blob, diag: *Diag) ![]const u8 {
    if (blob.size > encoding.max_input) return rev_text.refuse(diag, std.fmt.comptimePrint("revision text exceeds the {d}-byte limit", .{encoding.max_input}));
    const content = try gitRead(repo, arena, null, &.{ "cat-file", "blob", blob.oid }, diag);
    if (content.len != blob.size) return rev_text.refuse(diag, "git cat-file returned an incomplete blob");
    return content;
}

fn textRows(repo: Repo, arena: std.mem.Allocator, hash: []const u8, rows: []Row, cache: *std.StringHashMap(bool), diag: *Diag) ![]const Row {
    if (rows.len == 0) return rows;
    var specs: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    while (start < rows.len) {
        const path = rows[start].path;
        try specs.append(arena, try std.fmt.allocPrint(arena, "{s}:./{s}", .{ hash, path }));
        while (start < rows.len and eql(u8, rows[start].path, path)) : (start += 1) {}
    }
    const blobs = try blobIds(repo, arena, specs.items, diag);
    var kept: usize = 0;
    start = 0;
    for (blobs) |content| {
        const blob = content orelse return rev_text.refuse(diag, "git could not read a matched file");
        const path = rows[start].path;
        const entry = try cache.getOrPut(blob.oid);
        if (!entry.found_existing) {
            entry.key_ptr.* = try repo.app.arena.dupe(u8, blob.oid);
            var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer scratch.deinit();
            const bytes = try readBlob(repo, scratch.allocator(), blob, diag);
            entry.value_ptr.* = std.mem.indexOfScalar(u8, bytes, 0) == null;
        }
        while (start < rows.len and eql(u8, rows[start].path, path)) : (start += 1) {
            if (entry.value_ptr.*) {
                rows[kept] = rows[start];
                kept += 1;
            }
        }
    }
    return rows[0..kept];
}

fn search(repo: Repo, arena: std.mem.Allocator, s: Search, name: Name, patterns: Patterns, legacy: bool, diag: *Diag) ![]const Row {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ "grep", "-a", "-n", "-z", "--no-column", "--no-heading", "--no-break", "--no-color", "--no-textconv" });
    if (patterns.ignore_case) try argv.append(arena, "-i");
    try argv.append(arena, if (patterns.fixed) "-F" else "-P");
    try argv.appendSlice(arena, &.{ "-f", "-", name.hash, "--" });
    try argv.appendSlice(arena, s.paths);
    const input = if (legacy) patterns.legacy orelse return &.{} else patterns.utf8;
    const r = repo.runAlloc(arena, false, input, argv.items) catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => return rev_text.refuse(diag, "could not read git grep output"),
    };
    if (r.code <= 1) {
        if (try rev_text.parseRows(arena, r.output, name.hash)) |rows| {
            var kept: usize = 0;
            for (rows) |row| {
                if (patterns.per_encoding and std.unicode.utf8ValidateSlice(row.text) == legacy) continue;
                rows[kept] = row;
                kept += 1;
            }
            return rows[0..kept];
        }
    }
    return rev_text.refuse(diag, try std.fmt.allocPrint(repo.app.arena, "git grep failed (exit {d}) for --rev \"{s}\"", .{ r.code, name.name }));
}

const Patterns = struct {
    utf8: []const u8,
    legacy: ?[]const u8 = null,
    per_encoding: bool = true,
    ignore_case: bool,
    fixed: bool,
};

fn classEnd(pattern: []const u8, diag: *Diag) !usize {
    var at: usize = 1;
    if (at < pattern.len and pattern[at] == '^') at += 1;
    if (at < pattern.len and pattern[at] == ']') at += 1;
    const message = "non-ASCII characters in [...] are unsupported; use (a|b) instead";
    while (at < pattern.len) : (at += 1) {
        if (pattern[at] >= 128) return rev_text.refuse(diag, message);
        if (pattern[at] == ']') return at + 1;
        if (pattern[at] == '\\' and at + 1 < pattern.len) {
            at += 1;
            if (pattern[at] >= 128) return rev_text.refuse(diag, message);
            if (pattern[at] == 'c') return rev_text.refuse(diag, "\\c is unsupported in a non-ASCII regex");
            if (pattern[at] == 'Q') return rev_text.refuse(diag, "\\Q is unsupported in a non-ASCII regex");
        } else if (std.mem.startsWith(u8, pattern[at..], "[:")) {
            var end = at + 2;
            if (end < pattern.len and pattern[end] == '^') end += 1;
            while (end < pattern.len and std.ascii.isAlphanumeric(pattern[end])) end += 1;
            if (std.mem.startsWith(u8, pattern[end..], ":]")) at = end + 1;
        }
    }
    return at;
}

fn regexToken(rest: []const u8, diag: *Diag) !usize {
    if (std.mem.startsWith(u8, rest, "(*")) return rev_text.refuse(diag, "(* directives are unsupported in a non-ASCII regex");
    if (std.mem.startsWith(u8, rest, "\\c")) return rev_text.refuse(diag, "\\c is unsupported in a non-ASCII regex");
    if (std.mem.startsWith(u8, rest, "\\Q")) return rev_text.refuse(diag, "\\Q is unsupported in a non-ASCII regex");
    if (rest[0] == '[') return classEnd(rest, diag);
    if (rest[0] == '\\' and rest.len > 1 and rest[1] < 128) return 2;
    if (!std.mem.startsWith(u8, rest, "(?")) return 0;
    for ([_][]const u8{ "(?:", "(?=", "(?!", "(?<=", "(?<!" }) |prefix| {
        if (std.mem.startsWith(u8, rest, prefix)) return prefix.len;
    }
    for ([_][]const u8{ "(?<", "(?'", "(?P<" }) |prefix| {
        if (!std.mem.startsWith(u8, rest, prefix)) continue;
        const end = std.mem.indexOfScalarPos(u8, rest, prefix.len, if (prefix[2] == '\'') '\'' else '>') orelse
            return rev_text.refuse(diag, "unterminated named group in a non-ASCII regex");
        for (rest[prefix.len..end]) |c| if (c >= 128)
            return rev_text.refuse(diag, "non-ASCII named groups are unsupported");
        return end + 1;
    }
    return rev_text.refuse(diag, "inline (? options and comments are unsupported in a non-ASCII regex");
}

fn bytePattern(arena: std.mem.Allocator, s: Search, codepage: ?u32, ignore_case: bool, diag: *Diag) !?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    while (at < s.pattern.len) {
        const rest = s.pattern[at..];
        const token = if (s.fixed) 0 else try regexToken(rest, diag);
        if (token != 0) {
            try out.appendSlice(arena, rest[0..token]);
            at += token;
            continue;
        }
        if (!s.fixed and rest[0] == '\\' and rest.len > 1) at += 1;
        if (s.pattern[at] < 128) {
            if (s.fixed) {
                try out.print(arena, "\\x{x:0>2}", .{s.pattern[at]});
            } else try out.append(arena, s.pattern[at]);
            at += 1;
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(s.pattern[at]) catch unreachable;
        const cp = std.unicode.utf8Decode(s.pattern[at..][0..len]) catch unreachable;
        at += len;
        var variants: [2]u21 = undefined;
        const forms = if (ignore_case) encoding.caseForms(cp, &variants) else &.{cp};
        try out.appendSlice(arena, "(?:");
        var wrote = false;
        for (forms) |form| {
            var utf8: [4]u8 = undefined;
            const encoded = utf8[0..try std.unicode.utf8Encode(form, &utf8)];
            const bytes = if (codepage) |page| (try encoding.legacyPattern(arena, encoded, page)) orelse continue else encoded;
            if (wrote) try out.append(arena, '|');
            for (bytes) |b| try out.print(arena, "\\x{x:0>2}", .{b});
            wrote = true;
        }
        if (!wrote) {
            if (s.fixed) return null;
            try out.appendSlice(arena, "(?!)");
        }
        try out.append(arena, ')');
    }
    try out.append(arena, '\n');
    return out.items;
}

fn patternInput(repo: Repo, s: Search, diag: *Diag) !Patterns {
    const arena = repo.app.arena;
    const view = std.unicode.Utf8View.init(s.pattern) catch return rev_text.refuse(diag, "the pattern must be UTF-8");
    var it = view.iterator();
    var upper = false;
    var non_ascii = false;
    while (it.nextCodepoint()) |cp| {
        upper = upper or encoding.isUpperCase(cp);
        non_ascii = non_ascii or cp >= 128;
    }
    const ignore_case = s.ignore_case or !upper;
    if (!non_ascii) return .{
        .utf8 = try std.fmt.allocPrint(arena, "{s}\n", .{s.pattern}),
        .per_encoding = false,
        .ignore_case = ignore_case,
        .fixed = s.fixed,
    };
    return .{
        .utf8 = (try bytePattern(arena, s, null, ignore_case, diag)).?,
        .legacy = try bytePattern(arena, s, repo.codepage, ignore_case, diag),
        .ignore_case = ignore_case,
        .fixed = false,
    };
}

const Part = struct { key: []const u8 = "", body: []const u8 = "", total: usize = 0, present: bool = false, binary: bool = false, past_end: bool = false };

fn refused(app: *App, e: anyerror, diag: Diag) !u8 {
    if (e != error.Usage) return e;
    if (diag.text.len > 0) try app.err.print("nix: {s}\n", .{diag.text});
    try app.err.print("{s}\n", .{diag.usage});
    try app.err.flush();
    return 2;
}

pub const asked = rev_text.asked;

pub fn grep(app: *App, alias: []const u8, args: []const []const u8) !u8 {
    var diag = Diag{ .usage = grep_usage };
    const s = rev_text.parseGrep(app.arena, args, &diag) catch |e| return refused(app, e, diag);
    const repo = (try opened(app, alias, s.revs, &diag)) orelse return refused(app, error.Usage, diag);
    const arena = app.arena;

    const patterns = patternInput(repo, s, &diag) catch |e| return refused(app, e, diag);
    const group = try arena.alloc(usize, repo.names.len);
    const rendered = try arena.alloc([]const u8, repo.names.len);
    var commits: std.StringHashMap(usize) = .init(arena);
    var results: std.StringHashMap(usize) = .init(arena);
    var text_cache: std.StringHashMap(bool) = .init(arena);
    for (repo.names, 0..) |name, i| {
        rendered[i] = "";
        const commit = try commits.getOrPut(name.hash);
        if (commit.found_existing) {
            group[i] = commit.value_ptr.*;
            continue;
        }
        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch.deinit();
        const tmp = scratch.allocator();
        const utf8 = search(repo, tmp, s, name, patterns, false, &diag) catch |e| return refused(app, e, diag);
        const legacy = search(repo, tmp, s, name, patterns, true, &diag) catch |e| return refused(app, e, diag);
        const merged = try std.mem.concat(tmp, Row, &.{ utf8, legacy });
        std.mem.sort(Row, merged, {}, rev_text.rowBefore);
        const rows = textRows(repo, tmp, name.hash, merged, &text_cache, &diag) catch |e| return refused(app, e, diag);
        if (rows.len == 0) {
            group[i] = repo.names.len;
        } else {
            const key = try rev_text.rowKey(tmp, rows, repo.codepage);
            const result = try results.getOrPut(key);
            if (!result.found_existing) {
                result.key_ptr.* = try arena.dupe(u8, key);
                result.value_ptr.* = i;
                rendered[i] = try rev_text.renderRows(arena, rows, repo.codepage);
            }
            group[i] = result.value_ptr.*;
        }
        commit.value_ptr.* = group[i];
    }

    var out: std.ArrayList(u8) = .empty;
    var misses: std.ArrayList(Name) = .empty;
    var matched = false;
    for (0..repo.names.len) |head| {
        if (group[head] == repo.names.len) {
            try misses.append(arena, repo.names[head]);
            continue;
        }
        if (group[head] != head) continue;
        try out.appendSlice(arena, try rev_text.header(arena, try rev_text.members(arena, repo.names, group, head), ""));
        try out.appendSlice(arena, rendered[head]);
        matched = true;
    }
    if (misses.items.len > 0) try out.appendSlice(arena, try rev_text.header(arena, misses.items, "no match:"));
    try app.out.writeAll(out.items);
    try app.out.flush();
    return if (matched) 0 else 1;
}

pub fn show(app: *App, alias: []const u8, args: []const []const u8) !u8 {
    var diag = Diag{ .usage = show_usage };
    const reading = rev_text.parseShow(app.arena, args, &diag) catch |e| return refused(app, e, diag);
    const repo = (try opened(app, alias, reading.revs, &diag)) orelse return refused(app, error.Usage, diag);
    const arena = app.arena;

    const specs = try arena.alloc([]const u8, repo.names.len);
    for (repo.names, specs) |name, *spec| spec.* = try std.fmt.allocPrint(arena, "{s}:./{s}", .{ name.hash, reading.path });
    const blobs = blobIds(repo, arena, specs, &diag) catch |e| return refused(app, e, diag);
    const part = try arena.alloc(Part, repo.names.len);
    var read: std.StringHashMap(Part) = .init(arena);
    var selections: std.StringHashMap(void) = .init(arena);
    for (blobs, part) |item, *p| {
        const blob = item orelse {
            p.* = .{};
            continue;
        };
        const entry = try read.getOrPut(blob.oid);
        if (!entry.found_existing) {
            var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer scratch.deinit();
            const tmp = scratch.allocator();
            const content = readBlob(repo, tmp, blob, &diag) catch |e| return refused(app, e, diag);
            const decoded = try encoding.file(tmp, content, repo.codepage);
            var value: Part = .{ .present = true, .binary = decoded == null, .key = blob.oid };
            if (decoded) |text| {
                if (reading.range) |range| {
                    const picked = try rev_text.selectLines(tmp, text, range);
                    const selection = try selections.getOrPut(picked.text);
                    if (!selection.found_existing) selection.key_ptr.* = try arena.dupe(u8, picked.text);
                    value.body = selection.key_ptr.*;
                    value.key = value.body;
                    value.total = picked.total;
                    value.past_end = range.first > picked.total or (range.last != null and range.last.? > picked.total);
                } else value.body = try arena.dupe(u8, text);
            }
            entry.value_ptr.* = value;
        }
        p.* = entry.value_ptr.*;
    }
    const keys = try arena.alloc(?[]const u8, part.len);
    for (part, keys) |p, *key| key.* = if (p.present) p.key else null;
    const group = try rev_text.groupOf(arena, keys);
    for (part, group, 0..) |p, *head, i| {
        if (part[head.*].binary == p.binary) continue;
        head.* = for (part[0..i], 0..) |other, j| {
            if (p.binary == other.binary and other.present and eql(u8, p.key, other.key)) break j;
        } else i;
    }

    var out: std.ArrayList(u8) = .empty;
    var misses: std.ArrayList(Name) = .empty;
    var text_found = false;
    var printed = false;
    for (0..repo.names.len) |head| {
        const p = part[head];
        if (!p.present) {
            try misses.append(arena, repo.names[head]);
            continue;
        }
        if (group[head] != head) continue;
        const who = try rev_text.members(arena, repo.names, group, head);
        if (p.binary) {
            try app.err.print("nix: {s} is binary at {s}; --show prints text only\n", .{ reading.path, try rev_text.joined(arena, who) });
            continue;
        }
        text_found = true;
        try out.appendSlice(arena, try rev_text.header(arena, who, ""));
        try out.appendSlice(arena, p.body);
        if (p.body.len > 0) {
            if (p.body[p.body.len - 1] != '\n') try out.append(arena, '\n');
            printed = true;
        }
    }
    for (repo.names, part) |name, p| {
        if (p.past_end) try app.err.print("nix: {s} at {s} has {d} lines; --lines {s} is past the end\n", .{ reading.path, name.name, p.total, reading.range_text });
    }
    if (misses.items.len > 0) try out.appendSlice(arena, try rev_text.header(arena, misses.items, "missing:"));
    try app.out.writeAll(out.items);
    try app.out.flush();
    if (printed or (reading.range == null and text_found)) return 0;
    if (text_found or misses.items.len == repo.names.len) return 1;
    return refused(app, error.Usage, diag);
}

fn testApp(a: std.mem.Allocator, out: *std.Io.Writer, err: *std.Io.Writer, env: *std.process.Environ.Map) App {
    return .{ .arena = a, .io = std.testing.io, .out = out, .err = err, .environ = .empty, .home = ".", .argv0 = "nix", .json = false, .no_prompt = true, .env_map = env };
}

test "git runs with a byte locale, no locks, and no environment naming another repository" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var env_m: std.process.Environ.Map = .init(a);
    try env_m.put("GIT_DIR", "elsewhere/.git");
    try env_m.put("GIT_ALLOW_PROTOCOL", "file");
    try env_m.put("LC_ALL", "C.UTF-8");
    try env_m.put("PATH", "keep");
    var out_buf: [64]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var err_buf: [64]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    var app = testApp(a, &out, &err, &env_m);
    const env = try gitEnv(&app);
    for ([_][2][]const u8{
        .{ "LC_ALL", "C" },
        .{ "LANG", "C" },
        .{ "GIT_TEXTDOMAINDIR", "." },
        .{ "GIT_OPTIONAL_LOCKS", "0" },
        .{ "GIT_TERMINAL_PROMPT", "0" },
        .{ "GIT_NO_LAZY_FETCH", "1" },
        .{ "PATH", "keep" },
    }) |pair| try std.testing.expectEqualStrings(pair[1], env.get(pair[0]).?);
    for ([_][]const u8{ "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY", "GIT_COMMON_DIR" }) |name| {
        try std.testing.expect(env.get(name) == null);
    }
    try std.testing.expect(env.get("GIT_ALLOW_PROTOCOL") == null);
    try std.testing.expectEqualStrings("elsewhere/.git", app.getEnv("GIT_DIR").?);
    try std.testing.expectEqualStrings("C.UTF-8", app.getEnv("LC_ALL").?);
}

test "a usage error names the reason and the usage, and exits 2" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var env_m: std.process.Environ.Map = .init(a);
    var out_buf: [64]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var err_buf: [512]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    var app = testApp(a, &out, &err, &env_m);
    var diag = Diag{ .usage = show_usage };
    try std.testing.expectError(error.Usage, rev_text.parseShow(a, &.{"a.txt"}, &diag));
    try std.testing.expectEqual(@as(u8, 2), try refused(&app, error.Usage, diag));
    try std.testing.expectEqualStrings("nix: --show needs --rev <rev> to read git revisions\n" ++ show_usage ++ "\n", err.buffered());
    const said = Diag{ .usage = grep_usage };
    try std.testing.expectEqual(@as(u8, 2), try refused(&app, error.Usage, said));
    try std.testing.expect(std.mem.endsWith(u8, err.buffered(), "\n" ++ grep_usage ++ "\n"));
    try std.testing.expectEqual(@as(usize, 0), out.buffered().len);
}

test "oversized revision blobs are refused before reading content" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var env: std.process.Environ.Map = .init(arena);
    var out: std.Io.Writer = .fixed(&.{});
    var app = testApp(arena, &out, &out, &env);
    const repo: Repo = .{ .app = &app, .git = "", .dir = ".", .env = &env, .codepage = 1252 };
    var diag: Diag = .{};
    try std.testing.expectError(error.Usage, readBlob(repo, arena, .{ .oid = "", .size = @as(usize, encoding.max_input) + 1 }, &diag));
    try std.testing.expectEqualStrings("revision text exceeds the 2147483647-byte limit", diag.text);
}
