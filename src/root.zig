//! Library root for the `nix` module: re-exports the tool's subsystems for
//! programmatic use. The CLI itself lives in main.zig.

pub const store = @import("store.zig");
pub const toml = @import("toml.zig");
pub const cmd_registry = @import("cmd_registry.zig");
pub const segments = @import("segments.zig");
pub const segwalk = @import("segwalk.zig");
pub const context = @import("context.zig");
pub const actions = @import("actions.zig");
pub const jobs = @import("jobs.zig");
pub const provenance = @import("provenance.zig");
pub const packs = @import("packs.zig");
pub const config = @import("config.zig");
pub const clipboard = @import("clipboard.zig");
pub const hook = @import("hook.zig");
pub const editor = @import("editor.zig");
pub const snippet = @import("snippet.zig");
pub const agents = @import("agents.zig");
pub const refs = @import("refs.zig");
pub const interrupt = @import("interrupt.zig");
pub const proc = @import("proc.zig");
pub const spawn = @import("spawn.zig");
pub const history = @import("history.zig");
pub const commands = @import("commands.zig");
pub const hold = @import("hold.zig");
pub const png = @import("png.zig");
pub const winpath = @import("winpath.zig");
pub const compose = @import("compose.zig");
pub const ignore = @import("ignore.zig");
pub const walk = @import("walk.zig");
pub const glean_pick = @import("glean_pick.zig");

test {
    // Compile-check the whole library surface in the module test binary (the
    // exe test binary references the same files through main.zig).
    @import("std").testing.refAllDecls(@This());
    // A test-only file, so nothing imports it in the exe: pull it in here, or
    // its tests exist and never run.
    _ = @import("proc_test.zig");
    _ = @import("ctxcache.zig");
}
