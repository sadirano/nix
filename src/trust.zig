//! The trust ledger's read half (`~/.nix/trusted.toml`) and the hashing it is
//! built on. Project actions, scripts and env.toml that arrive with a clone
//! may not run until their exact bytes are approved; provenance.zig decides
//! what to record and writes the ledger.

const std = @import("std");
const app_zig = @import("app.zig");
const proc = @import("proc.zig");
const actions = @import("actions.zig");
const util = @import("util.zig");

const App = app_zig.App;

/// sha256Hex hashes bytes to lowercase hex — the primitive behind every trust
/// record.
pub fn sha256Hex(arena: std.mem.Allocator, data: []const u8) ![]const u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    return std.fmt.allocPrint(arena, "{x}", .{&digest});
}

pub fn trustPath(arena: std.mem.Allocator, home: []const u8) ![]const u8 {
    return std.fs.path.join(arena, &.{ home, "trusted.toml" });
}

/// underHome reports whether a path lives inside the nix home. Declarations and
/// scripts that BOTH live there are implicitly trusted: the ledger exists to
/// gate code that arrived with a clone, not to make you approve the file you
/// just wrote yourself.
///
/// Compared case-insensitively on Windows AND with `/` equivalent to `\`. The
/// separator half is not cosmetic: the same directory arrives here spelled
/// differently depending on which resolver produced it - `aliases.toml` stores
/// forward slashes, a joined path carries the OS separator, and `$NIX_HOME` is
/// whatever the user typed. Separators are folded so the exemption does not
/// depend on spelling.
pub fn underHome(raw_home: []const u8, path: []const u8) bool {
    const trimmed = std.mem.trimEnd(u8, raw_home, "/\\");
    const home = if (std.fs.path.isAbsolute(raw_home) and !std.fs.path.isAbsolute(trimmed)) raw_home[0 .. trimmed.len + 1] else trimmed;
    if (path.len < home.len) return false;
    const head = path[0..home.len];
    const same = if (proc.is_windows) util.eqlPathAscii(head, home) else std.mem.eql(u8, head, home);
    if (!same) return false;
    if (path.len == home.len) return true;
    const c = path[home.len];
    return (home.len > 0 and (home[home.len - 1] == '/' or home[home.len - 1] == '\\')) or c == '/' or c == '\\';
}

fn loadTrusted(app: *App) ![]actions.Action {
    const path = try trustPath(app.arena, app.home);
    return actions.parseTable(app.arena, app_zig.readFileMaybe(app, path) orelse "", "trusted");
}

pub fn isTrusted(app: *App, record: []const u8) bool {
    const list = loadTrusted(app) catch return false;
    for (list) |a| if (std.mem.eql(u8, a.name, record)) return true;
    return false;
}

/// standing reports whether config.toml's `[trust] always` names this alias.
///
/// It answers a different question from `isTrusted`: not "have these bytes been
/// read" but "does the user own this repo". A `git clone` cannot put a name in
/// config.toml, so the two together still mean nobody else's code runs
/// unreviewed - but the user's own project stops re-arming on every edit.
///
/// An unreadable config means "not listed", so a broken file fails toward the
/// prompt (app.loadConfig caches only a successful parse, so that holds on
/// every call).
pub fn standing(app: *App, alias: []const u8) bool {
    if (alias.len == 0) return false;
    const cfg = app_zig.loadConfig(app) catch return false;
    for (cfg.trust_always) |a| if (util.eqlFoldAscii(a, alias)) return true;
    return false;
}

// recordTrust - the ledger's WRITE half - lives in provenance.zig, beside the
// policy that decides what to record and constructs the labels.

test "underHome: inside, outside, boundary, prefix trap" {
    try std.testing.expect(underHome("scratch/", "scratch/lib"));
    try std.testing.expect(underHome("scratch/", "scratch"));
    try std.testing.expect(!underHome("scratch/", "scratch-other/lib"));
    try std.testing.expect(underHome("C:/Users/x/.nix", "C:/Users/x/.nix/segments.toml"));
    try std.testing.expect(underHome("C:/Users/x/.nix", "C:/Users/x/.nix"));
    try std.testing.expect(!underHome("C:/Users/x/.nix", "C:/work/proj/.nix/segments.toml"));
    // "…/.nixon" must not count as inside "…/.nix".
    try std.testing.expect(!underHome("C:/Users/x/.nix", "C:/Users/x/.nixon/segments.toml"));
    // Mixed separators name the SAME directory. aliases.toml stores forward
    // slashes while a resolved path carries the OS separator, so both spellings
    // reach this function for one directory.
    if (proc.is_windows) {
        try std.testing.expect(underHome("C:\\Users\\x\\.nix", "C:/Users/x/.nix/lib"));
        try std.testing.expect(underHome("C:/Users/x/.nix", "C:\\Users\\x\\.nix\\lib"));
        try std.testing.expect(underHome("C:/Users/x/.nix", "C:\\Users\\x\\.nix"));
        // The prefix trap still has to hold with separators normalised.
        try std.testing.expect(!underHome("C:/Users/x/.nix", "C:\\Users\\x\\.nixon\\lib"));
    }
}
