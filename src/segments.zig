//! Segmented-alias support: parse `seg@alias`,
//! read [[contexts]] files, expand source-templates, and guard the result
//! against escaping the alias directory.

const std = @import("std");
const Io = std.Io;
const eqlFold = @import("util.zig").eqlFoldAscii;
const centralFile = @import("util.zig").centralFile;
const toml = @import("toml.zig");

/// One variable, from a `[contexts.vars]` default or a wildcard capture.
///
/// `secret` marks a value that must stay off an elevated command line.
/// Static `[contexts.vars]` defaults are never secret: they sit in a config
/// file in plaintext already.
pub const Var = struct { key: []const u8, value: []const u8, secret: bool = false };

/// One directory a wildcard segment matched. One match resolves directly;
/// several make the segment a menu.
///
/// `display` is the row a person picks by. It is never a template variable:
/// it exists to be read, and a menu whose rows were also environment variables
/// would make presentation load-bearing.
pub const Candidate = struct { display: []const u8, vars: []Var };

pub const ContextDef = struct {
    segment: []const u8 = "",
    scope: []const u8 = "",
    param: []const u8 = "",
    source_template: []const u8 = "",
    /// Static `${}` defaults from the block's `[contexts.vars]` sub-table.
    /// These are TEMPLATE variables, not environment variables: they feed
    /// source-template and never reach a child process.
    /// Lowest precedence of all sources, so a same-named environment variable
    /// overrides one without editing config.
    vars: std.ArrayList(Var) = .empty,
    /// `removed` names a key this block set that nix no longer runs (`run`
    /// or `uses`, from context sources). Resolution refuses the segment and
    /// names the key rather than landing somewhere the block did not mean.
    removed: []const u8 = "",
    /// `depth` bounds how many levels a `**` in source-template may descend
    /// (segwalk.zig). Empty means the default.
    depth: []const u8 = "",
    /// `target` replaces the alias directory as the base this segment and the
    /// ones to its left build on, so a project's data, logs or config outside
    /// its repo (`${APPDATA}/<tool>`) answer under the project's name. Honored
    /// only from the private per-alias file: a cloned `.nix/segments.toml` must
    /// never point outside its own repo, and the global file has no alias to
    /// own it.
    target: []const u8 = "",
    /// origin is the file this block was read from — carried so the trust
    /// ledger can hash the exact declaration that asked to run something.
    origin: []const u8 = "",
};

/// SegFile is one parsed segments.toml: its contexts.
pub const SegFile = struct {
    contexts: []ContextDef = &.{},
};

/// The most directories a wildcard segment offers as a menu.
pub const max_candidates: usize = 200;

pub const ParsedSegment = struct {
    name: []const u8,
    value: []const u8 = "",
    has_value: bool = false,
};

// ---- parsing the seg@alias input -------------------------------------------

/// parseSegmentedAlias splits "seg1[:v1]@...@alias" into segments + alias.
pub fn parseSegmentedAlias(arena: std.mem.Allocator, input: []const u8) !struct { segs: []ParsedSegment, alias: []const u8 } {
    const at = std.mem.lastIndexOfScalar(u8, input, '@') orelse return .{ .segs = &.{}, .alias = input };
    const left = input[0..at];
    const alias = input[at + 1 ..];
    var segs: std.ArrayList(ParsedSegment) = .empty;
    var parts = std.mem.splitScalar(u8, left, '@');
    while (parts.next()) |s| {
        const t = std.mem.trim(u8, s, " \t");
        if (t.len == 0) continue;
        try segs.append(arena, parseToken(t));
    }
    return .{ .segs = segs.items, .alias = alias };
}

fn parseToken(tok: []const u8) ParsedSegment {
    if (std.mem.indexOfScalar(u8, tok, ':')) |j| {
        const value = tok[j + 1 ..];
        if (value.len == 0) return .{ .name = tok[0..j] };
        return .{ .name = tok[0..j], .value = value, .has_value = true };
    }
    return .{ .name = tok };
}

// ---- file paths -------------------------------------------------------------

pub fn globalPath(arena: std.mem.Allocator, home: []const u8) ![]const u8 {
    return std.fs.path.join(arena, &.{ home, "segments.toml" });
}

/// localPath: <aliasBase>/.nix/segments.toml (aliasBase is forward-slashed).
pub fn localPath(arena: std.mem.Allocator, alias_base: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/.nix/segments.toml", .{std.mem.trimEnd(u8, alias_base, "/")});
}

/// centralPath: <home>/segments/<lower alias>.toml
pub fn centralPath(arena: std.mem.Allocator, home: []const u8, alias: []const u8) ![]const u8 {
    return centralFile(arena, home, "segments", alias);
}

// ---- [[contexts]] parser ----------------------------------------------------

/// loadSegmentsFile parses one segments.toml into its [[contexts]]
/// array-of-tables. Missing file → empty. Handles
/// `[contexts.vars]` sub-tables for the static variable map.
pub fn loadSegmentsFile(arena: std.mem.Allocator, io: Io, path: []const u8) !SegFile {
    const data = Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited) catch |e| switch (e) {
        error.FileNotFound => return .{},
        else => return e,
    };
    return parseInto(arena, data, path);
}

/// parseInto is loadSegmentsFile's pure half: `origin` is stamped on every
/// block so the trust ledger can hash the exact file that asked to run
/// something. Split out so the array-of-tables and sub-table scoping rules are
/// testable without touching the filesystem.
///
/// Values are read STRICT (toml.unquote): a segment definition is data, and a
/// line whose string never closes defines nothing.
pub fn parseInto(arena: std.mem.Allocator, data: []const u8, path: []const u8) !SegFile {
    var contexts: std.ArrayList(ContextDef) = .empty;
    var cur: ?usize = null;
    var in_vars = false;
    var lines = toml.Lines.init(data);
    while (lines.next()) |item| {
        const kv = switch (item) {
            .header => |h| {
                if (h.array and std.mem.eql(u8, h.name, "contexts")) {
                    try contexts.append(arena, .{ .origin = path });
                    cur = contexts.items.len - 1;
                    in_vars = false;
                } else if (!h.array and std.mem.eql(u8, h.name, "contexts.vars")) {
                    in_vars = cur != null;
                } else {
                    cur = null;
                    in_vars = false;
                }
                continue;
            },
            .pair => |p| p,
            else => continue,
        };
        const key = kv.key;
        const val = (try toml.unquote(arena, kv.raw)) orelse continue;
        const idx = cur orelse continue;
        if (in_vars) {
            try contexts.items[idx].vars.append(arena, .{ .key = try arena.dupe(u8, key), .value = val });
        } else if (std.mem.eql(u8, key, "segment")) {
            contexts.items[idx].segment = val;
        } else if (std.mem.eql(u8, key, "scope")) {
            contexts.items[idx].scope = val;
        } else if (std.mem.eql(u8, key, "param")) {
            contexts.items[idx].param = val;
        } else if (std.mem.eql(u8, key, "source-template")) {
            contexts.items[idx].source_template = val;
        } else if (std.mem.eql(u8, key, "run") or std.mem.eql(u8, key, "uses")) {
            contexts.items[idx].removed = if (std.mem.eql(u8, key, "run")) "run" else "uses";
        } else if (std.mem.eql(u8, key, "depth")) {
            contexts.items[idx].depth = val;
        } else if (std.mem.eql(u8, key, "target")) {
            contexts.items[idx].target = val;
        }
    }
    return .{ .contexts = contexts.items };
}

// ---- lookup -----------------------------------------------------------------

pub fn lookupContext(contexts: []const ContextDef, name: []const u8) ?*const ContextDef {
    for (contexts) |*cd| {
        if (eqlFold(cd.segment, name)) return cd;
    }
    return null;
}

/// builtin_contexts answer after every segments file, so any file may redefine
/// them. `shared@<alias>` is the project's `.nix/shared/` - the drop where
/// agents and the user leave handoffs for each other.
pub const builtin_contexts = [_]ContextDef{
    .{ .segment = "shared", .scope = "global", .source_template = "/.nix/shared" },
};

/// builtin_self_contexts replace builtin_contexts for the built-in `.nix`
/// alias: nix's home is itself the `.nix` folder, so its drop is
/// `~/.nix/shared`, not `~/.nix/.nix/shared`.
pub const builtin_self_contexts = [_]ContextDef{
    .{ .segment = "shared", .scope = "global", .source_template = "/shared" },
};

pub fn lookupGlobalContext(contexts: []const ContextDef, name: []const u8) ?*const ContextDef {
    for (contexts) |*cd| {
        if (eqlFold(cd.segment, name) and eqlFold(cd.scope, "global")) return cd;
    }
    return null;
}

// ---- template expansion + guard --------------------------------------------

pub const ExpandError = error{ Unterminated, EmptyVar, Unresolved };

/// expandTemplate replaces every ${name} with lookup(name). Returns
/// error.Unresolved (etc.) on failure, like ExpandTemplate.
pub fn expandTemplate(
    arena: std.mem.Allocator,
    tmpl: []const u8,
    ctx: anytype,
    comptime lookup: fn (@TypeOf(ctx), []const u8) ?[]const u8,
) (ExpandError || std.mem.Allocator.Error)![]const u8 {
    if (std.mem.indexOf(u8, tmpl, "${") == null) return tmpl;
    var b: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < tmpl.len) {
        const c = tmpl[i];
        if (c != '$' or i + 1 >= tmpl.len or tmpl[i + 1] != '{') {
            try b.append(arena, c);
            i += 1;
            continue;
        }
        const rel = std.mem.indexOfScalar(u8, tmpl[i + 2 ..], '}') orelse return error.Unterminated;
        const name = tmpl[i + 2 .. i + 2 + rel];
        if (name.len == 0) return error.EmptyVar;
        const v = lookup(ctx, name) orelse return error.Unresolved;
        try b.appendSlice(arena, v);
        i += 2 + rel + 1;
    }
    return b.items;
}

/// checkTarget reports whether the target may replace this alias directory.
/// Invalid placement or a source is refused before any target expansion.
pub fn checkTarget(
    err: *Io.Writer,
    cd: *const ContextDef,
    typed: []const u8,
    central: []const u8,
    next_to_alias: bool,
) !bool {
    if (!std.mem.eql(u8, cd.origin, central)) {
        try err.print("nix: segment \"{s}\": `target` is honored only in {s}, never in a project's or the global segments file\n", .{ cd.segment, central });
        return false;
    }
    // Every segment to its right already named a place inside the alias, and
    // a target would silently throw that away.
    if (!next_to_alias) {
        try err.print("nix: segment \"{s}\": it sets `target`, so it must sit next to the alias ({s}@<alias>)\n", .{ cd.segment, typed });
        return false;
    }
    return true;
}

/// expandTarget expands a context's `target` into the absolute, forward-slashed
/// base it replaces the alias directory with. Null means refused on `err`.
pub fn expandTarget(
    arena: std.mem.Allocator,
    err: *Io.Writer,
    cd: *const ContextDef,
    typed: []const u8,
    central: []const u8,
    next_to_alias: bool,
    ctx: anytype,
    comptime lookup: fn (@TypeOf(ctx), []const u8) ?[]const u8,
) !?[]const u8 {
    if (!try checkTarget(err, cd, typed, central, next_to_alias)) return null;
    const raw = expandTemplate(arena, cd.target, ctx, lookup) catch |e| {
        try err.print("nix: segment \"{s}\": target \"{s}\": {s}\n", .{ cd.segment, cd.target, @errorName(e) });
        return null;
    };
    const slashed = try arena.dupe(u8, raw);
    std.mem.replaceScalar(u8, slashed, '\\', '/');
    if (!std.fs.path.isAbsolute(slashed) or std.mem.indexOfScalar(u8, slashed, 0) != null) {
        try err.print("nix: segment \"{s}\": target \"{s}\" is not an absolute path\n", .{ cd.segment, raw });
        return null;
    }
    const trimmed = std.mem.trimEnd(u8, slashed, "/");
    // Keep one separator when trimming the rest would turn a root into a
    // relative path (a drive root on Windows, or / on POSIX).
    return if (std.fs.path.isAbsolute(trimmed)) trimmed else slashed[0 .. trimmed.len + 1];
}

/// guardFragment rejects a fragment that would escape the alias dir.
pub fn guardFragment(fragment: []const u8) bool {
    if (std.mem.indexOfScalar(u8, fragment, 0) != null) return false;
    var rest = fragment;
    if (std.mem.startsWith(u8, rest, "/")) {
        rest = rest[1..];
        if (std.mem.startsWith(u8, rest, "/") or std.mem.startsWith(u8, rest, "\\")) return false;
    }
    if (std.mem.startsWith(u8, rest, "\\") or std.mem.startsWith(u8, rest, "~")) return false;
    if (rest.len >= 2 and std.ascii.isAlphabetic(rest[0]) and rest[1] == ':') return false;
    var it = std.mem.splitAny(u8, fragment, "/\\");
    while (it.next()) |part| if (std.mem.eql(u8, part, "..")) return false;
    return true;
}

// ---- tests ------------------------------------------------------------------

test "parseSegmentedAlias: no @ means whole input is the alias" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const r = try parseSegmentedAlias(a, "acme");
    try std.testing.expectEqual(@as(usize, 0), r.segs.len);
    try std.testing.expectEqualStrings("acme", r.alias);
}

test "parseSegmentedAlias: single and multi-segment, last @ splits alias" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const single = try parseSegmentedAlias(a, "docs@acme");
    try std.testing.expectEqual(@as(usize, 1), single.segs.len);
    try std.testing.expectEqualStrings("docs", single.segs[0].name);
    try std.testing.expectEqualStrings("acme", single.alias);

    // Innermost-first: segments keep input order; the final @ delimits the alias.
    const multi = try parseSegmentedAlias(a, "client@bob@projb");
    try std.testing.expectEqual(@as(usize, 2), multi.segs.len);
    try std.testing.expectEqualStrings("client", multi.segs[0].name);
    try std.testing.expectEqualStrings("bob", multi.segs[1].name);
    try std.testing.expectEqualStrings("projb", multi.alias);
}

test "parseSegmentedAlias: inline value, empty value, and whitespace" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const withval = try parseSegmentedAlias(a, "tasks:432@acme");
    try std.testing.expectEqualStrings("tasks", withval.segs[0].name);
    try std.testing.expect(withval.segs[0].has_value);
    try std.testing.expectEqualStrings("432", withval.segs[0].value);

    const empty = try parseSegmentedAlias(a, "tasks:@acme");
    try std.testing.expectEqualStrings("tasks", empty.segs[0].name);
    try std.testing.expect(!empty.segs[0].has_value);

    const spaced = try parseSegmentedAlias(a, "  docs  @acme");
    try std.testing.expectEqual(@as(usize, 1), spaced.segs.len);
    try std.testing.expectEqualStrings("docs", spaced.segs[0].name);
}

fn testLookup(map: []const Var, name: []const u8) ?[]const u8 {
    for (map) |kv| if (std.mem.eql(u8, kv.key, name)) return kv.value;
    return null;
}

test "expandTemplate: passthrough, substitution, and errors" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const vars_arr = [_]Var{ .{ .key = "tasks", .value = "432" }, .{ .key = "x", .value = "Y" } };
    const vars: []const Var = &vars_arr;

    // No ${} → returned verbatim.
    try std.testing.expectEqualStrings("/documentation", try expandTemplate(a, "/documentation", vars, testLookup));
    // Single + multiple substitutions.
    try std.testing.expectEqualStrings("/tickets/432", try expandTemplate(a, "/tickets/${tasks}", vars, testLookup));
    try std.testing.expectEqualStrings("432-Y", try expandTemplate(a, "${tasks}-${x}", vars, testLookup));
    // Error cases.
    try std.testing.expectError(error.Unterminated, expandTemplate(a, "/a/${tasks", vars, testLookup));
    try std.testing.expectError(error.EmptyVar, expandTemplate(a, "/a/${}", vars, testLookup));
    try std.testing.expectError(error.Unresolved, expandTemplate(a, "/a/${missing}", vars, testLookup));
}

// guardFragment is the traversal guard: a malicious or careless source-template
// must never resolve outside the alias directory. Reject everything escaping.
test "guardFragment: accepts legitimate subdirectory and suffix fragments" {
    try std.testing.expect(guardFragment("/sub"));
    try std.testing.expect(guardFragment("/tickets/432"));
    try std.testing.expect(guardFragment("_note.md"));
    try std.testing.expect(guardFragment("foo/bar"));
}

test "guardFragment: rejects traversal and absolute escapes" {
    try std.testing.expect(!guardFragment(".."));
    try std.testing.expect(!guardFragment("a/../b"));
    try std.testing.expect(!guardFragment("..\\b"));
    try std.testing.expect(!guardFragment("\\\\server\\share")); // UNC
    try std.testing.expect(!guardFragment("//x")); // double leading slash
    try std.testing.expect(!guardFragment("/\\x"));
    try std.testing.expect(!guardFragment("~"));
    try std.testing.expect(!guardFragment("C:\\windows")); // drive-absolute
    try std.testing.expect(!guardFragment("a\x00b")); // embedded NUL
}

test "parse: [contexts.vars] binds to the PRECEDING block" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const data =
        \\[[contexts]]
        \\segment = "a"
        \\source-template = "/${region}"
        \\
        \\[contexts.vars]
        \\region = "eu-west"
        \\
        \\[[contexts]]
        \\segment = "b"
        \\
    ;
    const ctxs = (try parseInto(a, data, "F")).contexts;
    try std.testing.expectEqual(@as(usize, 2), ctxs.len);
    try std.testing.expectEqualStrings("/${region}", ctxs[0].source_template);
    try std.testing.expectEqualStrings("F", ctxs[0].origin); // for the trust hash
    // The vars table attaches to "a"; "b", declared after it, gets none.
    try std.testing.expectEqual(@as(usize, 1), ctxs[0].vars.items.len);
    try std.testing.expectEqualStrings("eu-west", ctxs[0].vars.items[0].value);
    try std.testing.expectEqual(@as(usize, 0), ctxs[1].vars.items.len);
}

test "parse: unrelated headers close a context block" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "[other]", "[[other]]", "[contexts]", "[producers]", "[[producers]]", "[[contexts.vars]]" }) |header| {
        const data = try std.fmt.allocPrint(arena.allocator(), "[[contexts]]\nsegment = 'task'\nsource-template = '/t'\n[contexts.vars]\nregion = 'local'\n{s}\nsegment = 'wrong'\nsource-template = '/wrong'\n[contexts.vars]\nregion = 'wrong'\n", .{header});
        const sf = try parseInto(arena.allocator(), data, "segments.toml");
        try std.testing.expectEqual(@as(usize, 1), sf.contexts.len);
        try std.testing.expectEqualStrings("task", sf.contexts[0].segment);
        try std.testing.expectEqualStrings("/t", sf.contexts[0].source_template);
        try std.testing.expectEqual(@as(usize, 1), sf.contexts[0].vars.items.len);
    }
}

test "parse: a removed run or uses key is recorded, so resolution refuses the segment" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const sf = try parseInto(arena.allocator(), "[[contexts]]\nsegment = 'a'\nrun = 'lookup'\n[[contexts]]\nsegment = 'b'\nuses = 'ticket'\n[[contexts]]\nsegment = 'c'\nsource-template = '/c'\n", "segments.toml");
    try std.testing.expectEqualStrings("run", sf.contexts[0].removed);
    try std.testing.expectEqualStrings("uses", sf.contexts[1].removed);
    try std.testing.expectEqualStrings("", sf.contexts[2].removed);
}

test "lookupContext / lookupGlobalContext: fold match and global scope gate" {
    const ctxs = [_]ContextDef{
        .{ .segment = "Docs", .scope = "global" },
        .{ .segment = "src", .scope = "" }, // not global
    };
    // Case-insensitive segment match.
    try std.testing.expect(lookupContext(&ctxs, "docs") != null);
    try std.testing.expect(lookupContext(&ctxs, "SRC") != null);
    try std.testing.expect(lookupContext(&ctxs, "missing") == null);
    // Global lookup additionally requires scope == "global".
    try std.testing.expect(lookupGlobalContext(&ctxs, "docs") != null);
    try std.testing.expect(lookupGlobalContext(&ctxs, "src") == null);
}
