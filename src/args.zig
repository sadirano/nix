//! Splicing a call's arguments into an action's command string.

const std = @import("std");
const actions = @import("actions.zig");
const proc = @import("proc.zig");

/// applyArgs splices a call's arguments into a command string: into every
/// `{args}` placeholder if there is one, else onto the end. Arguments arrive
/// already split by the user's shell, so one containing a space is re-quoted
/// to stay a single word for the shell this string is handed to.
pub fn applyArgs(arena: std.mem.Allocator, command: []const u8, args: []const []const u8, shell: actions.Shell) ![]const u8 {
    const joined = try joinArgs(arena, args, proc.is_windows and shell == .default);
    if (std.mem.indexOf(u8, command, "{args}") != null)
        return std.mem.replaceOwned(u8, arena, command, "{args}", joined);
    if (joined.len == 0) return command;
    return std.fmt.allocPrint(arena, "{s} {s}", .{ command, joined });
}

fn joinArgs(arena: std.mem.Allocator, args: []const []const u8, cmd: bool) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    for (args, 0..) |a, i| {
        if (i > 0) try buf.append(arena, ' ');
        // Whitespace, and the characters cmd reads as structure before the
        // child ever sees them: an unquoted `&` would end the command and run
        // the rest as a command of its own.
        //
        // Quoting only. Nothing is escaped INSIDE the quotes, because this
        // string is handed to `cmd /c` (proc.runShellInherit) and cmd does not
        // read `\"` as an escaped quote the way a CRT does - writing one there
        // sends a literal backslash to the child.
        //
        // An argument that already carries its own quotes keeps them: the user
        // quoted it deliberately, and re-wrapping would nest them. cmd toggles
        // its quote state at each `"`, so a structure character that falls
        // outside those quotes is caret-escaped instead. The caret means
        // nothing to the other shells.
        if (cmd and std.mem.indexOfScalar(u8, a, '"') != null) {
            var quoted = false;
            for (a) |c| {
                if (c == '"') quoted = !quoted;
                if (!quoted and std.mem.indexOfScalar(u8, cmd_structure, c) != null) try buf.append(arena, '^');
                try buf.append(arena, c);
            }
            continue;
        }
        const needs = (a.len == 0 or std.mem.indexOfAny(u8, a, " \t" ++ cmd_structure) != null) and
            std.mem.indexOfScalar(u8, a, '"') == null;
        if (needs) try buf.append(arena, '"');
        try buf.appendSlice(arena, a);
        if (needs) try buf.append(arena, '"');
    }
    return buf.items;
}

const cmd_structure = "&|<>()^";

test "applyArgs: appended by default, substituted where the command asks" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const none: []const []const u8 = &.{};
    try std.testing.expectEqualStrings("zig build test", try applyArgs(a, "zig build test", none, .default));
    try std.testing.expectEqualStrings(
        "zig build test --summary all",
        try applyArgs(a, "zig build test", &.{ "--summary", "all" }, .default),
    );
    // A placeholder takes the args instead, wherever it sits - and every
    // occurrence gets them, so a command can use them twice.
    try std.testing.expectEqualStrings(
        "npm run dev -- --port 8080 --open",
        try applyArgs(a, "npm run dev -- --port {args} --open", &.{"8080"}, .default),
    );
    try std.testing.expectEqualStrings("echo x x", try applyArgs(a, "echo {args} {args}", &.{"x"}, .default));
    // No args and a placeholder: it resolves to nothing, not to the literal text.
    try std.testing.expectEqualStrings("zig build test ", try applyArgs(a, "zig build test {args}", none, .default));
    // A word that was one word in the user's shell stays one word in ours.
    try std.testing.expectEqualStrings(
        "git commit -m \"two words\"",
        try applyArgs(a, "git commit", &.{ "-m", "two words" }, .default),
    );
    // An argument that carries its own quotes is passed through untouched.
    try std.testing.expectEqualStrings(
        "echo \"already quoted\"",
        try applyArgs(a, "echo", &.{"\"already quoted\""}, .default),
    );
    // Unquoted, cmd would read these as structure: `a&b` would reach the child
    // as `a`, and `b` would run as a command of its own.
    try std.testing.expectEqualStrings("echo \"a&b\"", try applyArgs(a, "echo", &.{"a&b"}, .default));
    try std.testing.expectEqualStrings("echo \"a|b\"", try applyArgs(a, "echo", &.{"a|b"}, .default));
    try std.testing.expectEqualStrings("echo \"a>b\"", try applyArgs(a, "echo", &.{"a>b"}, .default));
    try std.testing.expectEqualStrings("echo \"(x)\"", try applyArgs(a, "echo", &.{"(x)"}, .default));
    // Ordinary arguments are still handed over bare - quoting everything would
    // change what a cmd builtin prints.
    try std.testing.expectEqualStrings("echo plain", try applyArgs(a, "echo", &.{"plain"}, .default));
    // No backslash escaping: cmd does not read `\"` as a quote, so an argument
    // carrying one is left exactly as the user typed it.
    try std.testing.expectEqualStrings("echo a\"b", try applyArgs(a, "echo", &.{"a\"b"}, .default));
    // For cmd, structure outside the user's own quotes is caret-escaped and
    // inside them is not; other shells get the argument as typed.
    if (proc.is_windows) {
        try std.testing.expectEqualStrings(
            "git commit -m fix \"a\" ^& calc",
            try applyArgs(a, "git commit -m", &.{"fix \"a\" & calc"}, .default),
        );
        try std.testing.expectEqualStrings("echo \"a & b\"^|x", try applyArgs(a, "echo", &.{"\"a & b\"|x"}, .default));
    }
    try std.testing.expectEqualStrings("echo fix \"a\" & calc", try applyArgs(a, "echo", &.{"fix \"a\" & calc"}, .bash));
}
