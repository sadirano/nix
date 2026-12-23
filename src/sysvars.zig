//! System variables: `@name` tokens in the file argument of `e` and `f` that
//! nix expands before acting, so `f notes @today.md` opens `2026-12-23.md`.
//!
//! A variable's value comes from a template: literal text plus `{...}` date
//! patterns (`{yyyy-MM-dd}`). A name resolves its template from, highest first:
//! NIX_VAR_<NAME> in the environment, `[vars]` in config.toml, the built-in.
//! That is the precedence segment templates use (environment over
//! `[contexts.vars]`), so overriding one for a single command works the same
//! way: `NIX_VAR_TODAY={yyyyMMdd} e notes @today.md`.
//!
//! `@yesterday` and `@tomorrow` have no template of their own: they render
//! whatever `@today` resolves to, a day earlier or later, so a changed date
//! format changes all three. A name nix does not define stays as typed, which
//! keeps `user@host`-shaped arguments intact; `@@` is a literal `@`.

const std = @import("std");
const builtin = @import("builtin");
const app_zig = @import("app.zig");
const config = @import("config.zig");
const clipboard = @import("clipboard.zig");

const App = app_zig.App;
const VarDef = config.VarDef;

/// Builtin is a variable nix defines without configuration. A null template
/// follows `@today`'s, so one format setting covers the relative days.
pub const Builtin = struct { name: []const u8, offset_days: i64, template: ?[]const u8 };

pub const builtins = [_]Builtin{
    .{ .name = "today", .offset_days = 0, .template = "{yyyy-MM-dd}" },
    .{ .name = "yesterday", .offset_days = -1, .template = null },
    .{ .name = "tomorrow", .offset_days = 1, .template = null },
    .{ .name = "now", .offset_days = 0, .template = "{yyyy-MM-dd_HHmm}" },
};

fn findBuiltin(name: []const u8) ?Builtin {
    for (builtins) |b| if (std.ascii.eqlIgnoreCase(b.name, name)) return b;
    return null;
}

/// Moment is a civil date and time: no zone, already local.
pub const Moment = struct {
    year: i64,
    month: u8,
    day: u8,
    hour: u8 = 0,
    minute: u8 = 0,
    second: u8 = 0,
};

pub const Error = error{ Unterminated, OutOfMemory };

/// Diag names the variable whose template failed to render, for the message.
pub const Diag = struct { name: []const u8 = "" };

pub const Expanded = struct { text: []const u8, expanded: bool };

/// Resolver holds everything a value depends on, so tests can pin each part.
pub const Resolver = struct {
    config: []const VarDef = &.{},
    env: ?*const std.process.Environ.Map = null,
    now: Moment,

    /// expand rewrites every defined `@name` in `arg`. `expanded` is true when
    /// at least one variable was substituted; an `@@` escape alone is not one.
    pub fn expand(self: Resolver, arena: std.mem.Allocator, arg: []const u8, diag: *Diag) Error!Expanded {
        if (std.mem.indexOfScalar(u8, arg, '@') == null) return .{ .text = arg, .expanded = false };
        var out: std.ArrayList(u8) = .empty;
        var hit = false;
        var i: usize = 0;
        while (i < arg.len) {
            const c = arg[i];
            if (c != '@') {
                try out.append(arena, c);
                i += 1;
                continue;
            }
            if (i + 1 < arg.len and arg[i + 1] == '@') {
                try out.append(arena, '@');
                i += 2;
                continue;
            }
            var j = i + 1;
            while (j < arg.len and config.isVarNameChar(arg[j])) j += 1;
            const name = arg[i + 1 .. j];
            if (name.len > 0) {
                if (try self.value(arena, name, diag)) |v| {
                    try out.appendSlice(arena, v);
                    hit = true;
                    i = j;
                    continue;
                }
            }
            try out.append(arena, '@');
            i += 1;
        }
        return .{ .text = out.items, .expanded = hit };
    }

    /// value renders one variable, or null when nix does not define the name.
    pub fn value(self: Resolver, arena: std.mem.Allocator, name: []const u8, diag: *Diag) Error!?[]const u8 {
        const tmpl = (try self.templateFor(arena, name)) orelse return null;
        const offset: i64 = if (findBuiltin(name)) |b| b.offset_days else 0;
        return render(arena, tmpl, shift(self.now, offset)) catch |e| {
            diag.name = name;
            return e;
        };
    }

    fn templateFor(self: Resolver, arena: std.mem.Allocator, name: []const u8) std.mem.Allocator.Error!?[]const u8 {
        // An empty environment value reads as unset: `set NIX_VAR_TODAY=` in
        // cmd clears a variable, and an empty template would name nothing.
        if (self.env) |env| {
            if (env.get(try envKey(arena, name))) |v| if (v.len > 0) return v;
        }
        for (self.config) |v| if (std.ascii.eqlIgnoreCase(v.name, name)) return v.template;
        const b = findBuiltin(name) orelse return null;
        if (b.template) |t| return t;
        return self.templateFor(arena, "today");
    }
};

/// envKey is the environment override for `name`: NIX_VAR_ plus the name in
/// upper case, the one spelling that works where variable names are
/// case-sensitive.
pub fn envKey(arena: std.mem.Allocator, name: []const u8) std.mem.Allocator.Error![]const u8 {
    const key = try std.fmt.allocPrint(arena, "NIX_VAR_{s}", .{name});
    for (key) |*c| c.* = std.ascii.toUpper(c.*);
    return key;
}

// ---- rendering ---------------------------------------------------------------

const month_names = [_][]const u8{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };
const day_names = [_][]const u8{ "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" };

/// render expands a template: text outside braces is literal, `{{` is a
/// literal brace, and each `{...}` is a date pattern.
pub fn render(arena: std.mem.Allocator, tmpl: []const u8, m: Moment) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < tmpl.len) {
        const c = tmpl[i];
        if (c == '{') {
            if (i + 1 < tmpl.len and tmpl[i + 1] == '{') {
                try out.append(arena, '{');
                i += 2;
                continue;
            }
            const close = std.mem.indexOfScalarPos(u8, tmpl, i + 1, '}') orelse return error.Unterminated;
            try renderPattern(arena, &out, tmpl[i + 1 .. close], m);
            i = close + 1;
            continue;
        }
        try out.append(arena, c);
        i += 1;
    }
    return out.items;
}

/// renderPattern writes one date pattern in the .NET custom-format letters
/// people already type (`yyyy-MM-dd`): y year, M month, d day, H hour (24h),
/// m minute, s second. The run length picks the form: `M`/`MM` number,
/// `MMM`/`MMMM` name; `ddd`/`dddd` weekday name. Quoted text ('de') and any
/// other character is copied as is.
fn renderPattern(arena: std.mem.Allocator, out: *std.ArrayList(u8), pat: []const u8, m: Moment) Error!void {
    var i: usize = 0;
    while (i < pat.len) {
        const c = pat[i];
        if (c == '\'') {
            const end = std.mem.indexOfScalarPos(u8, pat, i + 1, '\'') orelse pat.len;
            try out.appendSlice(arena, pat[i + 1 .. end]);
            i = @min(end + 1, pat.len);
            continue;
        }
        var n: usize = 1;
        while (i + n < pat.len and pat[i + n] == c) n += 1;
        switch (c) {
            'y' => if (n <= 2) {
                try pad(arena, out, @mod(m.year, 100), n);
            } else {
                try pad(arena, out, m.year, n);
            },
            'M' => if (n <= 2) {
                try pad(arena, out, m.month, n);
            } else {
                try writeName(arena, out, month_names[m.month - 1], n);
            },
            'd' => if (n <= 2) {
                try pad(arena, out, m.day, n);
            } else {
                try writeName(arena, out, day_names[weekday(m)], n);
            },
            'H' => try pad(arena, out, m.hour, @min(n, 2)),
            'm' => try pad(arena, out, m.minute, @min(n, 2)),
            's' => try pad(arena, out, m.second, @min(n, 2)),
            else => try out.appendSlice(arena, pat[i .. i + n]),
        }
        i += n;
    }
}

/// pad writes `v` zero-padded to `width` digits.
fn pad(arena: std.mem.Allocator, out: *std.ArrayList(u8), v: i64, width: usize) Error!void {
    var buf: [24]u8 = undefined;
    const digits = std.fmt.bufPrint(&buf, "{d}", .{v}) catch unreachable;
    var k = digits.len;
    while (k < width) : (k += 1) try out.append(arena, '0');
    try out.appendSlice(arena, digits);
}

/// name writes a month or weekday name: three letters for a run of three,
/// the whole word for four or more.
fn writeName(arena: std.mem.Allocator, out: *std.ArrayList(u8), full: []const u8, n: usize) Error!void {
    try out.appendSlice(arena, if (n == 3) full[0..3] else full);
}

// ---- calendar arithmetic -----------------------------------------------------
//
// Days since 1970-01-01 in the proleptic Gregorian calendar (H. Hinnant's
// days_from_civil / civil_from_days). Floor division keeps the eras right for
// any year, so no branch is needed for dates before the epoch.

pub fn daysFromCivil(year: i64, month: u8, day: u8) i64 {
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp: i64 = if (month > 2) @as(i64, month) - 3 else @as(i64, month) + 9;
    const doy = @divFloor(153 * mp + 2, 5) + @as(i64, day) - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

pub fn civilFromDays(days: i64) Moment {
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const d = doy - @divFloor(153 * mp + 2, 5) + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    return .{
        .year = yoe + era * 400 + @as(i64, if (m <= 2) 1 else 0),
        .month = @intCast(m),
        .day = @intCast(d),
    };
}

/// weekday is 0 for Sunday; 1970-01-01 was a Thursday.
pub fn weekday(m: Moment) usize {
    return @intCast(@mod(daysFromCivil(m.year, m.month, m.day) + 4, 7));
}

/// shift moves a moment by whole days, keeping its time of day.
pub fn shift(m: Moment, days: i64) Moment {
    if (days == 0) return m;
    var out = civilFromDays(daysFromCivil(m.year, m.month, m.day) + days);
    out.hour = m.hour;
    out.minute = m.minute;
    out.second = m.second;
    return out;
}

pub fn fromEpochSeconds(secs: i64) Moment {
    const days = @divFloor(secs, 86400);
    const rem = secs - days * 86400;
    var m = civilFromDays(days);
    m.hour = @intCast(@divFloor(rem, 3600));
    m.minute = @intCast(@divFloor(@mod(rem, 3600), 60));
    m.second = @intCast(@mod(rem, 60));
    return m;
}

/// parseDate reads YYYY-MM-DD, refusing a day the month does not have.
pub fn parseDate(raw: []const u8) ?Moment {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len != 10 or s[4] != '-' or s[7] != '-') return null;
    const year = std.fmt.parseInt(i64, s[0..4], 10) catch return null;
    const month = std.fmt.parseInt(u8, s[5..7], 10) catch return null;
    const day = std.fmt.parseInt(u8, s[8..10], 10) catch return null;
    if (month < 1 or month > 12 or day < 1) return null;
    const back = civilFromDays(daysFromCivil(year, month, day));
    if (back.month != month or back.day != day) return null;
    return .{ .year = year, .month = month, .day = day };
}

// ---- the App seam ------------------------------------------------------------

/// localNow is the wall clock in the user's zone on Windows (GetLocalTime).
/// Elsewhere it is UTC, the same fallback clipboard.localTimestamp uses.
fn localNow(io: std.Io) Moment {
    if (builtin.os.tag == .windows) {
        var st: clipboard.SystemTime = undefined;
        clipboard.GetLocalTime(&st);
        return .{
            .year = st.wYear,
            .month = @intCast(st.wMonth),
            .day = @intCast(st.wDay),
            .hour = @intCast(st.wHour),
            .minute = @intCast(st.wMinute),
            .second = @intCast(st.wSecond),
        };
    }
    const secs: i64 = @intCast(@divFloor(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s));
    return fromEpochSeconds(secs);
}

/// nowFor is the moment variables render at. NIX_DATE=YYYY-MM-DD pins the
/// date, so a script or test gets the same answer on any day.
fn nowFor(app: *App) !?Moment {
    if (app.getEnv("NIX_DATE")) |raw| {
        if (parseDate(raw)) |m| return m;
        try app.err.print("nix: NIX_DATE \"{s}\" is not a YYYY-MM-DD date\n", .{raw});
        return null;
    }
    return localNow(app.io);
}

/// expandArgs rewrites `args` in place. It returns whether any variable was
/// substituted, or null when NIX_DATE or a template was malformed (already
/// reported). Arguments without an `@` cost no config read and no clock.
pub fn expandArgs(app: *App, args: [][]const u8) !?bool {
    const any_at = for (args) |a| {
        if (std.mem.indexOfScalar(u8, a, '@') != null) break true;
    } else false;
    if (!any_at) return false;
    const cfg = try app_zig.loadConfig(app);
    const now = (try nowFor(app)) orelse return null;
    const r: Resolver = .{ .config = cfg.vars, .env = app.env(), .now = now };
    var hit = false;
    for (args) |*a| {
        var diag: Diag = .{};
        const e = r.expand(app.arena, a.*, &diag) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Unterminated => {
                try app.err.print("nix: @{s}: its template has a '{{' with no closing '}}'\n", .{diag.name});
                return null;
            },
        };
        a.* = e.text;
        hit = hit or e.expanded;
    }
    return hit;
}

// ---- tests -------------------------------------------------------------------

const testing = std.testing;
const pinned: Moment = .{ .year = 2026, .month = 12, .day = 23, .hour = 9, .minute = 5, .second = 7 };

test "civil date round-trips across leap days, centuries and the epoch" {
    try testing.expectEqual(@as(i64, 0), daysFromCivil(1970, 1, 1));
    try testing.expectEqual(@as(i64, -1), daysFromCivil(1969, 12, 31));
    try testing.expectEqual(@as(i64, 11017), daysFromCivil(2000, 3, 1));
    const cases = [_][3]i64{ .{ 2024, 2, 29 }, .{ 2000, 2, 29 }, .{ 1900, 3, 1 }, .{ 2026, 12, 31 }, .{ 1601, 1, 1 } };
    for (cases) |cs| {
        const m = civilFromDays(daysFromCivil(cs[0], @intCast(cs[1]), @intCast(cs[2])));
        try testing.expectEqual(cs[0], m.year);
        try testing.expectEqual(@as(u8, @intCast(cs[1])), m.month);
        try testing.expectEqual(@as(u8, @intCast(cs[2])), m.day);
    }
}

test "weekday of known dates" {
    try testing.expectEqual(@as(usize, 4), weekday(.{ .year = 1970, .month = 1, .day = 1 }));
    try testing.expectEqual(@as(usize, 3), weekday(pinned)); // 2026-12-23 is a Wednesday
}

test "shift crosses month and year ends and keeps the time of day" {
    const ny = shift(.{ .year = 2026, .month = 12, .day = 31, .hour = 23 }, 1);
    try testing.expectEqual(@as(i64, 2027), ny.year);
    try testing.expectEqual(@as(u8, 1), ny.month);
    try testing.expectEqual(@as(u8, 1), ny.day);
    try testing.expectEqual(@as(u8, 23), ny.hour);
    const leap = shift(.{ .year = 2028, .month = 3, .day = 1 }, -1);
    try testing.expectEqual(@as(u8, 2), leap.month);
    try testing.expectEqual(@as(u8, 29), leap.day);
}

test "fromEpochSeconds splits the day and the time" {
    const m = fromEpochSeconds(1798016707); // 2026-12-23T09:05:07Z
    try testing.expectEqual(pinned, m);
    const before = fromEpochSeconds(-1);
    try testing.expectEqual(@as(i64, 1969), before.year);
    try testing.expectEqual(@as(u8, 23), before.hour);
    try testing.expectEqual(@as(u8, 59), before.second);
}

test "parseDate takes YYYY-MM-DD and refuses impossible days" {
    try testing.expectEqual(Moment{ .year = 2026, .month = 1, .day = 2 }, parseDate("2026-01-02").?);
    try testing.expect(parseDate("2026-02-29") == null);
    try testing.expect(parseDate("2026-13-01") == null);
    try testing.expect(parseDate("2026-1-02") == null);
    try testing.expect(parseDate("today") == null);
}

test "render covers numbers, names, quoted text and literal braces" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectEqualStrings("2026-12-23", try render(a, "{yyyy-MM-dd}", pinned));
    try testing.expectEqualStrings("23.12.26", try render(a, "{dd.MM.yy}", pinned));
    try testing.expectEqualStrings("notes/2026/12", try render(a, "notes/{yyyy}/{MM}", pinned));
    try testing.expectEqualStrings("Wed 23 Dec", try render(a, "{ddd d MMM}", pinned));
    try testing.expectEqualStrings("Wednesday, 23 de December", try render(a, "{dddd, d 'de' MMMM}", pinned));
    try testing.expectEqualStrings("2026-12-23_0905", try render(a, "{yyyy-MM-dd_HHmm}", pinned));
    try testing.expectEqualStrings("09:05:07", try render(a, "{HH:mm:ss}", pinned));
    try testing.expectEqualStrings("1/3", try render(a, "{M/d}", .{ .year = 2027, .month = 1, .day = 3 }));
    try testing.expectEqualStrings("{x}-2026", try render(a, "{{x}-{yyyy}", pinned));
    try testing.expectEqualStrings("plain", try render(a, "plain", pinned));
    try testing.expectError(error.Unterminated, render(a, "{yyyy", pinned));
}

test "expand substitutes defined names only and keeps the text around them" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const r: Resolver = .{ .now = pinned };
    var diag: Diag = .{};

    var e = try r.expand(a, "@today.md", &diag);
    try testing.expectEqualStrings("2026-12-23.md", e.text);
    try testing.expect(e.expanded);

    e = try r.expand(a, "journal/@yesterday-@tomorrow.txt", &diag);
    try testing.expectEqualStrings("journal/2026-12-22-2026-12-24.txt", e.text);

    e = try r.expand(a, "@TODAY.md", &diag);
    try testing.expectEqualStrings("2026-12-23.md", e.text);

    // Unknown names, a bare @, and paths with none stay as typed.
    e = try r.expand(a, "me@example.md", &diag);
    try testing.expectEqualStrings("me@example.md", e.text);
    try testing.expect(!e.expanded);
    e = try r.expand(a, "a @ b", &diag);
    try testing.expectEqualStrings("a @ b", e.text);
    e = try r.expand(a, "src/main.zig", &diag);
    try testing.expectEqualStrings("src/main.zig", e.text);

    // `@@` is a literal @, and does not count as a substitution.
    e = try r.expand(a, "@@today.md", &diag);
    try testing.expectEqualStrings("@today.md", e.text);
    try testing.expect(!e.expanded);
}

test "config overrides a built-in, @yesterday follows today's format, env outranks config" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var diag: Diag = .{};
    const vars = [_]VarDef{
        .{ .name = "today", .template = "{dd.MM.yyyy}" },
        .{ .name = "month", .template = "notes/{yyyy-MM}" },
    };
    var r: Resolver = .{ .config = &vars, .now = pinned };
    try testing.expectEqualStrings("23.12.2026.md", (try r.expand(a, "@today.md", &diag)).text);
    try testing.expectEqualStrings("22.12.2026", (try r.value(a, "yesterday", &diag)).?);
    try testing.expectEqualStrings("notes/2026-12/x", (try r.expand(a, "@month/x", &diag)).text);
    try testing.expect((try r.value(a, "nosuch", &diag)) == null);

    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("NIX_VAR_TODAY", "{yyyyMMdd}");
    try env.put("NIX_VAR_MONTH", "");
    r.env = &env;
    try testing.expectEqualStrings("20261223", (try r.value(a, "today", &diag)).?);
    try testing.expectEqualStrings("20261224", (try r.value(a, "tomorrow", &diag)).?);
    // An empty environment value reads as unset.
    try testing.expectEqualStrings("notes/2026-12", (try r.value(a, "month", &diag)).?);
}

test "a malformed template reports which variable it belongs to" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const vars = [_]VarDef{.{ .name = "today", .template = "{yyyy-MM" }};
    const r: Resolver = .{ .config = &vars, .now = pinned };
    var diag: Diag = .{};
    try testing.expectError(error.Unterminated, r.expand(arena_state.allocator(), "x/@today.md", &diag));
    try testing.expectEqualStrings("today", diag.name);
}

test "envKey upper-cases the name" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings("NIX_VAR_WEEK_NOTE", try envKey(arena_state.allocator(), "week_note"));
}
