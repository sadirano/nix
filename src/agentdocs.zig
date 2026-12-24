//! Command specs - the single source of truth for nix's own documentation.
//!
//! One Spec per topic feeds three renderings at three depths: `nix --help`
//! (one line each), ~/.nix/AGENTS.md (the command table plus standing
//! guidance), and `<cmd> --agent` / `nix --agent <topic>` (the full spec).
//! specForSlot is exhaustive over the shortcut slots and a test asserts it, so
//! a command cannot be documented in one rendering and missing from another.
//!
//! Agent-facing text uses CANONICAL forms (`nix <alias> --grep <pat>`), never
//! wrapper names: canonical flags are stable, while a wrapper name is whatever
//! [shortcuts] says it is on this machine. Only the lines addressed to the
//! user - suggest and examples - carry wrapper names, expanded from
//! `${cmd:<slot>}` placeholders at render time.

const std = @import("std");
const config = @import("config.zig");
const grammar = @import("grammar.zig");

/// Safety is the "can an agent run this itself?" tier. It is the first thing
/// a spec renders because it is the only field that changes what an agent
/// should DO rather than what it should know.
pub const Safety = enum {
    /// No picker, no GUI, no clipboard: an agent may run it unprompted.
    safe,
    /// Opens a picker. Without --no-prompt it can hang a non-interactive shell.
    blocks,
    /// Moves the user's shell, GUI, or clipboard. Ask before running it.
    user_surface,

    pub fn label(s: Safety) []const u8 {
        return switch (s) {
            .safe => "safe",
            .blocks => "blocks",
            .user_surface => "user-surface",
        };
    }

    pub fn note(s: Safety) []const u8 {
        return switch (s) {
            .safe => "No picker and no side effects on the user's desktop. Run it freely.",
            .blocks => "Opens a picker (fzf, or the native one) and waits for a keypress, which can hang a non-interactive shell. Use the safe form below instead.",
            .user_surface => "Acts on something the user owns - their shell, a GUI window, or the clipboard. Don't run it unprompted; suggest it instead.",
        };
    }
};

/// Spec is one documented topic: a wrapper command, a system flag, or a
/// concept addressable by name (`nix --agent segments`).
pub const Spec = struct {
    /// Shortcut slot ("y") when this topic is a wrapper command, "" otherwise.
    /// Non-empty slots are exactly the rows --help and the AGENTS.md table show.
    slot: []const u8 = "",
    /// The name `--agent <topic>` matches. For wrappers this is the slot.
    topic: []const u8,
    /// Argument sketch rendered after the command name.
    args: []const u8 = "",
    /// One line. The only field --help and the AGENTS.md table consume.
    summary: []const u8,
    safety: Safety,
    /// The non-interactive invocation, when the plain form would block or act
    /// on the user's desktop. Empty when the command is already safe, or when
    /// no safe equivalent exists.
    safe_form: []const u8 = "",
    /// What it does and how the grammar works.
    detail: []const u8,
    /// How an agent should use it - or what to reach for instead.
    agent_use: []const u8,
    /// Phrasing to hand the user when suggesting it. Wrapper names allowed.
    suggest: []const u8 = "",
    /// Example invocations. Wrapper names allowed.
    examples: []const []const u8 = &.{},
    see_also: []const []const u8 = &.{},
    /// External tools the command needs, probed for the "On this machine"
    /// block. Names as they appear on PATH.
    needs_tools: []const []const u8 = &.{},
};

/// Facts is the live "On this machine" block, gathered by the caller so this
/// module stays pure and its renderers stay trivially testable. Every field is
/// optional: an empty Facts renders no block at all.
pub const Facts = struct {
    /// Tools from the topic's needs_tools that were NOT found on PATH.
    missing_tools: []const []const u8 = &.{},
    /// Registered alias count, when the topic is about aliases.
    alias_count: ?usize = null,

    pub fn isEmpty(f: Facts) bool {
        return f.missing_tools.len == 0 and f.alias_count == null;
    }
};

// ---- the table --------------------------------------------------------------

pub const specs = [_]Spec{
    .{
        .slot = "o",
        .topic = "o",
        .args = "<alias> [path]",
        .summary = "cd into the alias dir; bare `o` opens ~/.nix",
        .safety = .user_surface,
        .safe_form = "nix <alias>",
        .needs_tools = &.{"fzf"},
        .detail =
        \\Navigation. `o <alias>` changes the user's CURRENT shell to the alias
        \\dir. `o <alias> <path>` registers the alias to that path first (asking
        \\before creating a directory that does not exist, and refusing without a
        \\console) and then lands there. `o <seg>@<alias>` navigates to a
        \\sub-alias segment.
        \\
        \\An unknown alias routes to a directory picker that REGISTERS it - `o` is
        \\how aliases get created, not just used.
        ,
        .agent_use =
        \\Don't run it. In your own shell it can only stack a subshell, which
        \\changes nothing the user sees and may leave you in a nested process.
        \\
        \\To get the path, run `nix <alias>` - it prints the absolute path and
        \\creates nothing. Inside a command started by `${cmd:x}`/`${cmd:o}`, $NIX_ALIAS and
        \\$NIX_ALIAS_PATH are already set, so no lookup is needed at all.
        ,
        .suggest = "Point the user at `${cmd:o} <alias>` when your work leaves them somewhere they'll want to be.",
        .examples = &.{
            "`${cmd:o} acme` - cd there",
            "`${cmd:o} acme ../new-project` - register and land in one step",
            "`nix acme` - what YOU should run instead",
        },
        .see_also = &.{ "--which", "segments" },
    },
    .{
        .slot = "e",
        .topic = "e",
        .args = "<alias> [file]",
        .summary = "open the dir (or a file) in your editor",
        .safety = .user_surface,
        .detail =
        \\Opens the alias dir, or one file under it, in the user's editor
        \\($EDITOR, then $VISUAL, then the first of nvim/vim/code/nano/notepad
        \\found on PATH). Bare `nix -e` opens ~/.nix itself for editing aliases
        \\and config.
        \\
        \\The colon forms EDIT where an action is defined, rather than running it
        \\(`${cmd:o}`/`${cmd:x}` run). `${cmd:e} :` opens the machine-wide
        \\~/.nix/actions/_default.toml, creating it from a commented template if
        \\it does not exist yet; `${cmd:e} :<name>` opens that same file AT the
        \\line that action is declared on, seeding an empty stub first when the
        \\name is new.
        \\`${cmd:e} <alias> :` opens that project's .nix/actions.toml, and
        \\CREATES it from a commented template when the alias has no actions yet -
        \\the one place a listing writes anything, and the reason
        \\`${cmd:o} <alias> :` / `${cmd:x} <alias> :` are the read-only forms of
        \\the same question.
        \\`${cmd:e} <alias> :<name>` opens a script action's file when that
        \\name resolves to a script. A toml action with the same name wins,
        \\and its `:<name>` still reaches the editor unchanged.
        ,
        .agent_use =
        \\Don't run it - it spawns a GUI window and takes the user's focus, and
        \\the colon forms write a file before they do.
        \\
        \\You already have file tools: resolve with `nix <alias>` and read or edit
        \\the file directly. Reach for `e` only in what you TELL the user.
        ,
        .suggest = "After changing code, name the entry point: `${cmd:e} <alias> src/main.zig`.",
        .examples = &.{
            "`${cmd:e} acme` - open the project",
            "`${cmd:e} acme src/server.zig` - open one file",
        },
        .see_also = &.{"o"},
    },
    .{
        .slot = "s",
        .topic = "s",
        .args = "<alias> [pat]",
        .summary = "open the dir in the file manager; with a pattern, pick files to open",
        .safety = .user_surface,
        .safe_form = "nix <alias> --no-prompt --explore <pat>",
        .needs_tools = &.{ "fzf", "fd" },
        .detail =
        \\Without a pattern, opens the alias dir in the OS file manager. With a
        \\pattern, fuzzy-finds under the dir and opens the picks with their
        \\default applications - PDFs in the PDF viewer, everything else in the
        \\editor. An exact filename short-circuits the picker and opens directly.
        ,
        .agent_use =
        \\Don't open things on the user's desktop unprompted. With a pattern it
        \\also blocks on fzf.
        \\
        \\The safe form prints the paths the picker would have offered and opens
        \\nothing, which makes it a usable "what matches this?" query.
        ,
        .suggest = "When your work produces a document to look at: `${cmd:s} <alias> report.pdf`.",
        .examples = &.{
            "`${cmd:s} acme` - open the folder",
            "`${cmd:s} acme invoice` - pick among matches, open the picks",
            "`nix acme --no-prompt --explore invoice` - list matches, open nothing",
        },
        .see_also = &.{ "f", "y" },
    },
    .{
        .slot = "y",
        .topic = "y",
        .args = "<alias> [pat]",
        .summary = "copy the path; with a pattern, pick files and copy the files",
        .safety = .user_surface,
        .safe_form = "nix <alias>",
        .needs_tools = &.{ "fzf", "fd" },
        .detail =
        \\Bare `y <alias>` copies the alias's PATH as text. With a pattern it
        \\fuzzy-finds under the dir and copies the matched FILES themselves (a
        \\real file-manager clipboard payload, so they paste into Explorer or a
        \\mail client as attachments, not as text).
        ,
        .agent_use =
        \\Don't run it. The clipboard belongs to the user and may be holding
        \\something they still need.
        \\
        \\If you want the path, `nix <alias>` prints it. To see what a pattern
        \\would match without touching the clipboard, use
        \\`nix <alias> --no-prompt --yank <pat>`.
        ,
        .suggest = "When the user will want to paste something elsewhere: `${cmd:y} <alias> <pat>`.",
        .examples = &.{
            "`${cmd:y} acme` - copy the path",
            "`${cmd:y} acme .pdf` - pick PDFs, copy the files",
            "`nix acme` - print the path, clipboard untouched",
        },
        .see_also = &.{ "p", "s" },
    },
    .{
        .slot = "p",
        .topic = "p",
        .args = "<alias> [name]",
        .summary = "save clipboard contents into the alias dir",
        .safety = .user_surface,
        .detail =
        \\Writes whatever the clipboard holds into the alias dir: text becomes a
        \\.md file, an image becomes a .png, and copied FILES are copied in as
        \\files. An optional name sets the basename.
        \\A private ~/.nix/hooks.toml hook may name or clean text pastes first; nix --doctor checks it.
        ,
        .agent_use =
        \\Don't run it. It materializes files from state you can't inspect, into
        \\a directory the user cares about.
        \\
        \\If you need to create a file, write it directly.
        ,
        .suggest = "When the user has just copied something they'll want saved: `${cmd:p} <alias> <name>`.",
        .examples = &.{
            "`${cmd:p} acme` - save the clipboard, auto-named",
            "`${cmd:p} acme design-notes` - save it under a name",
        },
        .see_also = &.{"y"},
    },
    .{
        .slot = "w",
        .topic = "w",
        .args = "<alias> <name>.<ext>",
        .summary = "save clipboard text as a script action",
        .safety = .user_surface,
        .detail =
        \\`w <alias> <name>.<ext>` saves the clipboard as a private script
        \\action. `w --global <name>.<ext>` saves one visible through every
        \\alias. The extension is required: .ps1, .py, .js, or .cmd. The name
        \\must be one path component, and an existing basename in that scope
        \\is never overwritten, even if its extension differs. An empty
        \\clipboard refuses. Capture never runs or approves the script.
        ,
        .agent_use =
        \\The clipboard belongs to the user. Write a reviewed script file
        \\directly for an agent handoff; suggest `w` when the user wants to
        \\capture what they copied. See `nix --agent jobs` for the header and
        \\first-run approval.
        ,
        .suggest = "After copying a script, use `${cmd:w} <alias> <name>.<ext>` to save it.",
        .examples = &.{
            "`${cmd:w} acme repair.ps1` - capture for one alias",
            "`${cmd:w} --global report.py` - capture for every alias",
        },
        .see_also = &.{ "jobs", "e", "x" },
    },
    .{
        .slot = "x",
        .topic = "x",
        .args = "<alias> <cmd...>",
        .summary = "run a command at the alias dir",
        .safety = .safe,
        .detail =
        \\Runs a command with the alias dir as the working directory, so nothing
        \\has to cd first. Canonical form: `nix <alias> --run <cmd...>`.
        \\
        \\Everything after --run is passed to the command VERBATIM, including
        \\flags that look like nix's own - `nix acme --run build --no-prompt`
        \\hands --no-prompt to build. nix's own flags must come before --run.
        \\
        \\`:<name>` runs a saved action from the project's .nix/actions.toml;
        \\`nix <alias> --run :` lists them - as does a trailing bare `:` after
        \\ANY command (`nix <alias> --edit :`), which opens a picker when someone
        \\can answer it and prints the table when nobody can (your shell
        \\included, so it is safe to run). A bare name matching a file in
        \\.nix/scripts/ runs that script. The child gets $NIX_ALIAS and
        \\$NIX_ALIAS_PATH.
        \\
        \\Actions take arguments (`--run :test -- --json`, appended to the
        \\command or substituted into its {args}) and chain in order, stopping at
        \\the first failure (`--run :build :test`). An action whose command
        \\starts with `sudo` runs elevated in a console of its own - it will
        \\raise a UAC prompt the user has to answer.
        \\
        \\`-o` / `--outside` starts the action in a new window and returns at
        \\once, with no exit code to report - never use it for work whose result
        \\you need.
        \\
        \\On FAILURE, nix waits for Enter if it is the only process attached to
        \\its console - a shortcut launch, where the window would otherwise close
        \\on the error message. It never holds in a shell you already had open,
        \\and never under --no-prompt or a piped stdin, so an agent shell is not
        \\affected. If you are spawning nix somewhere a stray console could
        \\exist, pass --no-prompt and it can never block.
        \\
        \\A leading `!` on the command (`x <alias> !git status`) holds the
        \\window after success too, with no timeout. It is for the user at a
        \\shortcut; never add it to a command you run yourself.
        ,
        .agent_use =
        \\This is the command to reach for: it is safe and scriptable, and it
        \\needs no cd first.
        \\
        \\When a project grows a recurring build/test/deploy command, add it to
        \\.nix/actions.toml under [actions] and hand the user `${cmd:x} <alias>
        \\:<name>` rather than the raw command line. See `--agent actions`.
        ,
        .suggest = "Give runnable work as an action, not a command line: `${cmd:x} <alias> :test`.",
        .examples = &.{
            "`${cmd:x} acme git status` - run at the project dir",
            "`${cmd:x} acme :deploy` - run a saved action",
            "`nix acme --run zig build test` - the canonical form",
        },
        .see_also = &.{"actions"},
    },
    .{
        .slot = "g",
        .topic = "g",
        .args = "<alias> <pat>",
        .summary = "ripgrep search under the alias dir (fzf UI)",
        .safety = .blocks,
        .safe_form = "nix <alias> --no-prompt --grep <pat>",
        .needs_tools = &.{ "rg", "fzf", "git" },
        .detail =
        \\Streams ripgrep into fzf over `file:line:text` rows with a bat preview,
        \\and opens the picks in the editor at the matched line. `--all` searches
        \\via ripgrep-all instead, reaching inside PDFs, office docs and archives.
        \\Configured [search] folders are included even when hidden or ignored.
        \\
        \\Search flags pass through to ripgrep: `nix acme --grep TODO -t zig`.
        \\
        \\`nix <alias> --grep <pattern> --rev <rev> [--rev <rev>...] [-i] [-F]
        \\[-- <path>...]` searches git revisions instead of the disk. It
        \\runs `git grep` with PCRE (or literal matching with -F), smart case like
        \\the ripgrep search, over the alias dir as each revision holds it. It
        \\takes no other search flag, opens no search picker, and never fetches or
        \\touches the index or working tree.
        \\
        \\A <rev> holding `*`, `?` or `[` is a glob over the short names of
        \\local branches, remote branches and tags (`*` stays inside one path
        \\segment). Anything else is one revision for git to resolve to a
        \\commit. Paths are relative to the alias dir.
        \\
        \\Output is one `== <rev> <short hash> <commit date>` header per group,
        \\then its `path:line:text` rows. Revisions whose matches are the same
        \\share a header; those with none are listed last under `== no match:`.
        \\
        \\Search keeps matching UTF-8 lines. A non-ASCII pattern also searches
        \\the single-byte `[git] legacy_codepage` (default 1252) and keeps matching
        \\lines that are invalid UTF-8. Binary files are skipped.
        \\Use (a|b) for non-ASCII character classes and \b for word boundaries.
        \\Non-ASCII regexes refuse inline options, comments, directives and \Q.
        \\
        \\Exit 0 is a match in some revision, 1 none in any, 2 bad usage, a
        \\revision git cannot resolve, or no git repository.
        ,
        .agent_use =
        \\The plain form blocks on fzf. The safe form runs the same ripgrep with
        \\the same flags and writes the rows to stdout instead, so you get the
        \\alias resolved and the search run in a single call.
        \\
        \\Search flags pass through to ripgrep; configured [search] folders are
        \\listed with hidden and ignore rules disabled inside those folders.
        \\
        \\`--rev <rev>` searches git revisions rather than the disk and opens
        \\no results picker. Use it to learn where a line went, or what a
        \\release branch still holds; `nix --agent --show` prints a whole file
        \\from a revision.
        ,
        .suggest = "Leave follow-ups findable: `${cmd:g} <alias> \"TODO(auth)\"`.",
        .examples = &.{
            "`${cmd:g} acme TODO` - search and pick interactively",
            "`nix acme --no-prompt --grep TODO` - print matches, open nothing",
            "`nix acme --no-prompt --grep TODO -t zig` - ripgrep flags pass through",
            "`${cmd:g} acme TODO --rev release/1` - search one git revision",
            "`nix acme --grep TODO --rev 'release/*' -F` - every branch named release/*",
        },
        .see_also = &.{ "f", "--show" },
    },
    .{
        .topic = "--show",
        .args = "<path> --rev <rev> [--rev <rev>...] [--lines A:B]",
        .summary = "print a file as it is in git revisions",
        .safety = .safe,
        .needs_tools = &.{"git"},
        .detail =
        \\`nix <alias> --show <path> --rev <rev>` prints a file from each
        \\revision of the alias dir's repository. It reads the object database
        \\only: nothing is fetched, checked out, or touched in the index or
        \\working tree. `<path>` is relative to the alias dir, in either slash
        \\style, and `--rev` is required.
        \\
        \\A <rev> holding `*`, `?` or `[` is a glob over the short names of
        \\local branches, remote branches and tags (`*` stays inside one path
        \\segment). Anything else is one revision for git to resolve to a
        \\commit.
        \\
        \\`--lines A:B` prints only those lines, 1-based and inclusive, with
        \\either end open (`A:`, `:B`) and no line number in front of them. Past
        \\the end of the file, what exists prints and stderr says so.
        \\
        \\Output is UTF-8: one `== <rev> <short hash> <commit date>` header per
        \\group, then the text. Revisions holding the same file share a header
        \\(the same selected lines, with --lines); those without the file are
        \\listed last under `== missing:`. Text that is not UTF-8 is read with
        \\`[git] legacy_codepage` (default 1252), and a UTF-16 file with a BOM
        \\is decoded. Binary files and blobs over 2147483647 bytes are refused.
        \\
        \\Exit 0 printed something, 1 found no revision with the path (or no
        \\line of the range), 2 is bad usage, a revision git cannot resolve, no
        \\git repository, or only binary files.
        ,
        .agent_use =
        \\The way to read a file as a branch, a tag or an older commit has it,
        \\with no checkout. Name several revisions to compare them in one call:
        \\copies that differ get a header each, and equal ones are collapsed.
        \\
        \\To search revisions for a pattern, use `nix <alias> --grep <pat>
        \\--rev <rev>`.
        ,
        .examples = &.{
            "`nix acme --show src/main.zig --rev HEAD` - the file as committed",
            "`nix acme --show config.toml --rev release/1 --rev main` - both copies, one header when they are equal",
            "`nix acme --show README.md --rev v1 --lines 1:20` - the top of the file at a tag",
        },
        .see_also = &.{"g"},
    },
    .{
        .slot = "f",
        .topic = "f",
        .args = "<alias> [pat]",
        .summary = "fuzzy-find files under the alias dir",
        .safety = .blocks,
        .safe_form = "nix <alias> --no-prompt --find <pat>",
        .needs_tools = &.{ "fzf", "fd" },
        .detail =
        \\Lists files under the alias dir (fd, else Everything's es on Windows,
        \\else POSIX find), picks in fzf with a preview, and opens the picks -
        \\default-app types via the OS handler, everything else in the editor.
        \\With fd, a pattern matches names or relative paths and configured [search] folders are included even when hidden or ignored.
        ,
        .agent_use =
        \\The plain form blocks on fzf. The safe form prints the matching paths
        \\and opens nothing.
        \\
        \\Paths print relative to the alias dir,
        \\matching what the picker would show - join them onto `nix <alias>` when
        \\you need absolute paths.
        ,
        .suggest = "When the user is hunting for a file: `${cmd:f} <alias> <pat>`.",
        .examples = &.{
            "`${cmd:f} acme .zig` - pick among matches, open the picks",
            "`nix acme --no-prompt --find .zig` - print matches, open nothing",
        },
        .see_also = &.{ "g", "s" },
    },
    .{
        .slot = "q",
        .topic = "q",
        .args = "[--dry-run]",
        .summary = "close the shell you typed it in",
        .safety = .user_surface,
        // No safe_form: there is no non-destructive way to DO this, and
        // `--dry-run` is a sub-flag of --quit rather than grammar of its own
        // (the same reason `--grep`'s `--all` is absent from safe forms). The
        // inspection form is in the examples instead.
        .detail =
        \\Terminates the process that started this one - your shell - which is
        \\the only thing a child process can do about a parent's prompt: `exit`
        \\in a command exits that command's own shell and nothing else.
        \\
        \\It refuses unless the process above really is a shell (cmd,
        \\powershell, pwsh, bash, sh, zsh, fish, nu). Started from Windows
        \\Terminal, an IDE or a shortcut, the process above can be the terminal
        \\host itself, and closing that takes every other tab with it.
        \\
        \\It also refuses when the parent is already gone: a pid is reused as
        \\soon as its process ends, so a parent whose start time is LATER than
        \\this process's is somebody else holding the number.
        \\
        \\A hard kill, on purpose: typing `exit` into the shell would leave a
        \\visible line behind in nested shells. History survives it (PSReadLine
        \\saves per command; clink merges a killed session's file at its next
        \\start). Windows-only: a POSIX shell integration is a function, where
        \\`exit` already does this properly.
        ,
        .agent_use =
        \\Never run it. It closes the terminal you are running in - which, in a
        \\tool-call shell, ends the session mid-task with no output.
        \\
        \\`--dry-run` names the target and touches nothing, if you need to show
        \\the user what it would close.
        ,
        .suggest = "To close that shell when you're done: `${cmd:q}`.",
        .examples = &.{
            "`${cmd:q}` - close this shell",
            "`${cmd:q} --dry-run` - name the process it would close",
        },
        .see_also = &.{"o"},
    },

    // ---- system commands ----

    .{
        .topic = "--list",
        .args = "",
        .summary = "list every alias with its path",
        .safety = .safe,
        .detail =
        \\`nix --list` prints every alias and its resolved path.
        \\`nix --list-names` prints bare names, one per line - the form to parse.
        \\
        \\`.nix` appears in both and is BUILT IN, marked "(built-in)" in --list:
        \\it always names nix's own home (~/.nix) and is not a line in
        \\aliases.toml. It cannot be registered or repointed. Use it to
        \\reach nix's own files without an absolute path - `e .nix config.toml`,
        \\`g .nix TODO`, or `nix .nix --run <cmd>` to run something at that
        \\directory (which is how a [notify] hook reaches a script in
        \\~/.nix/scripts portably).
        ,
        .agent_use =
        \\Run this BEFORE suggesting any alias, so you use the names the user
        \\actually has instead of inventing one. If nothing covers the directory
        \\you worked in, suggest registering it: `nix <name> <path>`.
        \\
        \\Registering a name that ALREADY exists repoints it, which forgets the
        \\path it had. nix asks first and refuses when it cannot (a pipe, an
        \\agent's shell, --no-prompt), so check --list before suggesting a
        \\registration and pick an unused name.
        ,
        .examples = &.{
            "`nix --list` - names and paths",
            "`nix --list-names` - bare names, one per line",
        },
        .see_also = &.{ "--which", "o" },
    },
    .{
        .topic = "--which",
        .args = "[path]",
        .summary = "print the alias containing a path (default: cwd)",
        .safety = .safe,
        .detail =
        \\Reverse lookup: given a path, print the alias whose directory contains
        \\it. With no argument it uses the current directory.
        ,
        .agent_use =
        \\This is how you name the place you are working. After editing files in
        \\a repo, `nix --which` tells you the alias to put in your summary, so
        \\the user gets `${cmd:x} acme :test` instead of an absolute path.
        ,
        .examples = &.{
            "`nix --which` - the alias for the current directory",
            "`nix --which C:\\\\repo\\\\acme\\\\src` - the alias containing a path",
        },
        .see_also = &.{ "--list", "o" },
    },
    .{
        .topic = "--history",
        .args = "[pat]",
        .summary = "every distinct command line nix ran, with counts",
        .safety = .safe,
        .detail =
        \\With `[history] enabled = true` in config.toml, every nix invocation
        \\appends its command line to ~/.nix/history (wrappers, `nix` itself and
        \\[bin] exports alike), quoted for PowerShell. `nix --history` folds the
        \\file into one row per distinct line (count, a tab, the line), most used
        \\first; a pattern keeps only lines containing it (case-insensitive).
        \\
        \\A line containing any `[history] ignore` word is never written. `q` is
        \\never recorded; `nix --which` only with `[history] which = true`. A run
        \\with NIX_NO_HISTORY set (non-empty) is not recorded: set it in scripts
        \\that call nix, so the history holds what a person ran.
        ,
        .agent_use =
        \\Use it to find real commands to test with: each line pastes back into
        \\PowerShell as the same invocation. Read-only. Replay against a scratch
        \\NIX_HOME, never the user's own, when a line writes state.
        ,
        .examples = &.{
            "`nix --history` - every distinct command, most used first",
            "`nix --history :build` - only lines mentioning :build",
        },
        .see_also = &.{ "state", "x" },
    },
    .{
        .topic = "--actions",
        .args = "[pat]",
        .summary = "every alias's actions in one picker; Enter runs the pick",
        .safety = .blocks,
        .safe_form = "nix --no-prompt --actions [pat]",
        .needs_tools = &.{"fzf"},
        .detail =
        \\`nix --actions` gathers every alias's actions into a single fzf view
        \\(`alias  :name  command  description`);
        \\Enter runs the pick in its own alias dir, exactly as
        \\`nix <alias> --run :<name>` would. An optional pattern pre-filters by
        \\alias, action name, command, or description text - plain
        \\case-insensitive substring, not fuzzy.
        \\
        \\A leading bare `:` is the same thing from any command (`nix :`, or the
        \\same colon after a shortcut), with anything after it as the pattern
        \\(`nix : deploy`). It is the
        \\alias-less form of `nix <alias> --run :` - with an alias the colon lists
        \\that project's actions, without one it lists every project's.
        \\
        \\Tab marks several. They then start in PARALLEL, each in a shell of its
        \\own (a new console window on Windows), and nix returns at once - two
        \\actions cannot share one terminal. A fan-out fires no [notify] hook and
        \\reports only that everything started.
        \\
        \\Machine-wide `_default` actions are deliberately absent: the palette
        \\maps deliberate per-project wiring, and a default would otherwise
        \\repeat under every alias. They stay reachable as
        \\`nix <any-alias> --run :<name>`.
        ,
        .agent_use =
        \\The safe form prints every action wired up on this machine; check it
        \\before writing a command of your own.
        \\
        \\Don't run the bare form - it blocks on fzf, and a pick RUNS something.
        ,
        .suggest = "When the user has a command wired up somewhere they may not recall: `nix --actions <pattern>`.",
        .examples = &.{
            "`nix --no-prompt --actions` - list every action, run nothing",
            "`nix --no-prompt --actions deploy` - what deploys, and where",
            "`nix --actions` - pick one and run it",
        },
        .see_also = &.{ "actions", "x" },
    },
    .{
        .topic = "--doctor",
        .args = "[-q]",
        .summary = "check tools/config and what the picker will use",
        .safety = .safe,
        .detail =
        \\Reports the external tools nix can find (fzf, rg, fd, es, bat), the
        \\config it loaded, PATH wiring, and which exclusion layers the picker
        \\will apply. `--doctor -q` keeps only problems and the summary.
        \\
        \\That -q is doctor's OWN quiet flag, unrelated to --no-prompt.
        ,
        .agent_use =
        \\Run it when a nix command behaved unexpectedly; it names missing tools
        \\directly.
        ,
        .examples = &.{
            "`nix --doctor` - the full report",
            "`nix --doctor -q` - problems and summary only",
        },
        .see_also = &.{"state"},
    },
    .{
        .topic = "--secret",
        .args = "set|rm|list [NAME]",
        .summary = "manage ${secret:NAME} values used by actions",
        .safety = .user_surface,
        .detail =
        \\Stores named secrets in the Windows Credential Manager for actions to
        \\reference as ${secret:NAME}. The value is never written to
        \\actions.toml, so the file stays safe to commit.
        ,
        .agent_use =
        \\Write ${secret:NAME} into an action when it needs a credential, and
        \\tell the user to run `nix --secret set NAME` themselves.
        \\
        \\Don't run `--secret set` yourself: it reads the value from a console
        \\with echo off, so only the user can answer it. `nix --secret list`
        \\(names only, no values) is safe.
        ,
        .suggest = "Tell the user to store it once: `nix --secret set DEPLOY_TOKEN`.",
        .examples = &.{
            "`nix --secret list` - names only, safe to run",
            "`nix --secret set DEPLOY_TOKEN` - the user runs this, not you",
        },
        .see_also = &.{ "actions", "env" },
    },
    .{
        .topic = "--sync-bin",
        .args = "",
        .summary = "install projects' [bin] exports into ~/.nix/bin",
        .safety = .safe,
        .detail =
        \\A project's .nix/actions.toml may declare [bin] entries pointing at
        \\built executables (`hoot = "zig-out/bin/hoot.exe"`) or at one of its
        \\own actions (`ship = ":deploy"`). `nix --sync-bin` installs them into
        \\~/.nix/bin, which is on PATH, so the tool - or the action - runs from
        \\anywhere by name. The comment directly above a [bin] entry is its
        \\summary in `nix --commands`. An action export installs a copy of nix that
        \\recognizes the name it was invoked under; it runs in the alias dir,
        \\takes the same arguments the action would, and passes them through
        \\untouched (`ship --no-prompt` reaches the command, not nix). The same
        \\line in ~/.nix/actions/_default.toml makes a personal global that runs
        \\in the CURRENT directory instead.
        ,
        .agent_use =
        \\When a project builds a binary the user will want globally, add it
        \\under [bin] and tell them to run `nix --sync-bin`. The install is a
        \\COPY of the exact bytes the user consented to, so the exported command
        \\keeps working while the source rebuilds - and picking up a rebuild
        \\means telling them to run `nix --sync-bin` again, since a new version
        \\needs new consent. Never run it for them: the command IS the consent.
        \\An action export follows the same rule, fingerprinted over the action's
        \\command text, so editing the action re-arms consent. Write only the
        \\bare `:name` form - flags and chains are refused. An action that
        \\resolves out of a committed actions.toml will not install at all until
        \\the user has run `nix --trust <alias>`, which is theirs to run.
        ,
        .examples = &.{
            "`nix --sync-bin` - install every project's [bin] exports",
            "`ship = \":deploy\"` in [bin] - `ship` runs that action from anywhere",
        },
        .see_also = &.{ "--commands", "actions", "state" },
    },
    .{
        .topic = "--commands",
        .args = "[text]",
        .summary = "index of installed [bin] tools (exact name shows detail)",
        .safety = .safe,
        .detail =
        \\Lists tools recorded in the ~/.nix/exports.toml manifest, one per line
        \\(`NAME  ALIAS  SUMMARY`), read-only with no PATH scan and no picker.
        \\Declared tools not yet installed are not listed. A tool whose installed
        \\file is gone is marked `(missing)`, and an unreachable alias directory
        \\does not fail the listing.
        \\
        \\The summary is the comment directly above the tool's [bin] entry in
        \\whichever file declares it (project, central, or _default), with
        \\control characters stripped; entries with no comment show
        \\`(no summary)`. Long summaries are truncated with `...` in the table.
        \\
        \\With `<text>`, an exact tool name (case-insensitive, `.exe` optional)
        \\prints its detail: name, owning alias, installed path, what it runs
        \\(source file or `:action`), and the full summary. Any other text
        \\filters by name, alias, or summary (case-insensitive substring).
        \\`--json` emits a JSON array of objects (`name`, `alias`, `path`,
        \\`summary`, `runs`, `missing`) with untruncated summaries, or `[]` when
        \\nothing matched.
        \\
        \\Exit 0 when something was listed, 1 when nothing matched or the
        \\manifest is empty, and 2 for bad usage.
        ,
        .agent_use =
        \\Check `nix --commands` (or `nix --commands --json`) to discover
        \\installed global tools and their summaries before running a tool's
        \\`--help`. Pass an exact tool name to inspect its full summary, owning
        \\alias, and source file or action.
        ,
        .examples = &.{
            "`nix --commands` - list every installed [bin] tool",
            "`nix --commands hoot` - full detail for one tool",
            "`nix --commands acme` - filter by name, alias, or summary",
            "`nix --commands --json` - machine-readable array",
        },
        .see_also = &.{ "--sync-bin", "--actions", "actions" },
    },

    // ---- concepts ----

    .{
        .topic = "actions",
        .summary = "saved per-project commands (.nix/actions.toml)",
        .safety = .safe,
        .detail =
        \\A project's .nix/actions.toml holds named commands under [actions]:
        \\
        \\    [actions]
        \\    test = "zig build test"
        \\    # Ships to production. Tags the release first.
        \\    deploy = "./scripts/deploy.ps1 --prod"
        \\    [bash]
        \\    lint = "./scripts/lint.sh"
        \\    [pwsh]
        \\    inspect = "Get-ChildItem"
        \\
        \\`[actions]` uses the platform default shell. `[bash]` and `[pwsh]`
        \\select those shells; a same-name entry overrides `[actions]` in that
        \\file. Executable paths are set in ~/.nix/config.toml under `[shells]`.
        \\An omitted path uses the shell from PATH, and a shell that cannot
        \\start is an error.
        \\
        \\The comment run directly above an action is its DESCRIPTION - joined
        \\into one line and shown by `--run :` and `nix --actions`. There is no
        \\other syntax for it; a blank line between comment and action detaches
        \\it.
        \\
        \\They run as `nix <alias> --run :test`. Longer scripts go in
        \\.nix/scripts/ and run by bare name (`nix <alias> --run build`);
        \\~/.nix/scripts/<alias>/ holds private ones for that alias only, and
        \\~/.nix/scripts/ ones for every alias, in that order after the project.
        \\Machine-wide personal actions live in ~/.nix/actions/_default.toml at
        \\lowest precedence, so they're available through any alias. Values may
        \\reference ${secret:NAME}; see `--agent --secret`.
        \\
        \\Arguments are appended to the command, or substituted into an {args}
        \\placeholder if it has one:
        \\
        \\    [actions]
        \\    test  = "zig build test"
        \\    serve = "npm run dev -- --port {args} --open"
        \\
        \\Several names chain in order and stop at the first failure:
        \\`nix <alias> --run :build :test`. Each action takes the words after
        \\it, up to the next `:name` (`--run :build --release :test --json`);
        \\after `--` every word is literal, `:words` included.
        \\
        \\A VALUE starting with `:name` is that action of the same alias, the
        \\rest of the line its arguments (`list = ":run list"`); several names
        \\chain (`ship = ":close --force :deploy"`), each link with its own words
        \\and the caller's going to the last. A .ps1 in .nix/scripts can open an
        \\action by bare name (`stop = "shelf -Stop {args}"`), a .ps1 path runs
        \\as written, and a relative path with `/` (`zig-out/bin/x.exe`) is
        \\handed to cmd with `\` - cmd cannot start it otherwise. Write these rather
        \\than repeating a sibling's command or spelling out
        \\`powershell -File .nix/scripts/x.ps1`: a run prints `nix: shorter:`
        \\for the long forms, and `nix --doctor` lists them all.
        \\
        \\A command starting with `sudo` is ELEVATED: it prompts through UAC and
        \\runs in an administrator console of its own. Write it when the command
        \\genuinely needs admin, and never to "make sure" something works.
        \\
        \\
        \\PROVENANCE: a project's actions.toml and .nix/scripts arrive with a
        \\clone, so the first run of an unapproved file shows the command and
        \\asks. The prompt also names the reviewable project files the command
        \\runs (`python tools/deploy.py` lists deploy.py), and those files are
        \\part of the approval - editing one re-arms the gate even when
        \\actions.toml is unchanged. `nix --trust <alias>` approves the current
        \\bytes of all of it; any edit re-arms it. Central and _default files are never gated - they live
        \\under ~/.nix and the user wrote them. An ELEVATED action is confirmed
        \\on EVERY run and cannot be pre-approved: UAC names the shell, not the
        \\command, so that prompt is the only place its line is ever shown.
        \\
        \\STANDING TRUST is the exception, and it is the user's to grant: an
        \\alias named in config.toml's `[trust] always` is never asked about,
        \\whatever changes and whichever shell runs it. So on some aliases the
        \\gate will simply not appear. `nix --doctor` lists which ones have it;
        \\`nix --trust <alias> --always` grants it and refuses without a console,
        \\exactly as `--trust` does, so it is not yours to run either.
        ,
        .agent_use =
        \\Prefer writing an action over handing the user a command line: it
        \\works from any directory and is listed for the next agent.
        \\
        \\An action you just wrote in a project is unapproved code like any
        \\other: running it non-interactively refuses with the `--trust`
        \\instruction. That is working as intended - ask the user to approve it,
        \\and never run `--trust` yourself, which refuses in your shell for the
        \\same reason. An elevated action you cannot run at all; hand it to the
        \\user.
        \\
        \\Write the comment above it too, especially when the command is long,
        \\slow, or not reversible - it is shown in every listing.
        \\
        \\Creating .nix/actions.toml and .nix/scripts/ inside a project is
        \\encouraged - unlike ~/.nix state, these belong to the repo.
        ,
        .suggest = "Wire the command once, then reference it: `${cmd:x} <alias> :test`.",
        .examples = &.{
            "`${cmd:x} acme :` - list this project's actions",
            "`${cmd:x} acme :test` - run one",
        },
        .see_also = &.{ "x", "--actions", "--secret", "--sync-bin", "env" },
    },
    .{
        .topic = "packs",
        .args = "install <file> | list | remove <name>",
        .summary = "tool packs: `x <alias> :<pack> <verb>` reaches a tool with the alias filled in",
        .safety = .safe,
        .detail =
        \\A pack is a versioned TOML file naming one executable (`exe`) and an
        \\allowlist of verbs, each an argv template under [verbs]. `{alias}` in a
        \\template is replaced by the alias it runs from; words written after the
        \\verb are appended untouched. The tool runs with no shell, in the alias
        \\dir, under the alias's run environment; `exe` is looked up on nix's own
        \\PATH, never in a project's .nix/scripts.
        \\
        \\A pack does nothing until `nix --pack install <file>` shows it, asks,
        \\and copies it to ~/.nix/packs/<name>.toml. Install needs a console.
        \\The installed copy IS the allowlist: `nix --agent <pack>` prints the
        \\tool's live spec beside it, and a verb the tool gained stays
        \\unreachable until a newer pack is installed. A pack and an action
        \\with the same name are an error, never a silent winner. Removing
        \\(`nix --pack remove <name>`) needs no console.
        ,
        .agent_use =
        \\Check `nix --pack list` for installed packs and read a pack's
        \\`nix --agent <pack>` before using a verb. Prefer `x <alias> :<pack>
        \\<verb>` over calling the tool directly: the alias is filled in for
        \\you. Installing is the user's: never run `nix --pack install`, tell
        \\them the command instead.
        ,
        .examples = &.{
            "`x gaze :kow status` - runs `kowalski status --project-key gaze`",
            "`x gaze :kow note \"half done\"` - keyless verb, words appended",
            "`nix --agent kow` - kowalski's live spec and the allowed verbs",
        },
        .see_also = &.{ "actions", "x" },
    },
    .{
        .topic = "jobs",
        .summary = "private script actions with optional use budgets",
        .safety = .safe,
        .detail =
        \\A script file is an action. Keep it in the private nix store:
        \\
        \\    ~/.nix/jobs/<alias>/<name>.<ext>    one alias
        \\    ~/.nix/jobs/_global/<name>.<ext>  every alias
        \\    ~/.nix/jobs/runs.log             starts, successes, approvals
        \\
        \\Extensions select the runner: .ps1 uses PowerShell with -NoProfile
        \\-ExecutionPolicy Bypass -File, .py uses python, .js node, and .cmd
        \\cmd. A missing runtime is an error, never a reason to substitute.
        \\The first line, or the second after a shebang, may contain a header in the
        \\script's comment syntax: `# nix: uses=3 - Re-seed the demo ladder`
        \\(`//` for .js, `::` for .cmd). A positive `uses=N` makes it
        \\disposable; without it the script is permanent. Only a successful
        \\run spends a use. A spent script still runs and warns. The first run
        \\and every content edit require approval after showing the script.
        \\Without a console, an unapproved script refuses to run.
        \\
        \\Run one as `nix <alias> --run :<name>`. Script lookup uses the
        \\alias scope before `_global`, after all toml action layers. A toml
        \\action can shadow a script; `--keep` still finds the script.
        \\Two files with the same basename in one scope are an error.
        \\`w <alias> <name>.<ext>` captures clipboard text into the alias
        \\scope, and `w --global <name>.<ext>` into `_global`. It refuses
        \\an empty clipboard or an existing basename and never runs or
        \\approves what it saves. `e <alias> :<name>` opens a script file
        \\only when run resolution picks that script; a shadowed script is
        \\not what `e` opens.
        \\
        \\`nix --clean` lists spent budgeted scripts and budgeted scripts
        \\whose file edit and last attempt are both older than 14 days.
        \\A never-run script uses its edit time. Permanent scripts are never
        \\candidates. At a console it asks once before deleting the listed
        \\files and their run-log lines. Without a console it lists only.
        \\Deletion stays directly inside a jobs scope and never follows a
        \\symlink or junction.
        \\
        \\`nix --keep <alias> :<name>` removes `uses=N` from the script's
        \\header, keeping its description. If the old content was approved,
        \\nix records approval for its own rewrite so the next run does not ask.
        ,
        .agent_use =
        \\When you would hand the user a command to paste, write the script
        \\under `~/.nix/jobs/<alias>/<name>.<ext>` with `uses=N` in its first
        \\line header (`# nix: uses=1 - What it does`, `//` for .js, `::`
        \\for .cmd). Give them `x <alias> :<name>`. The first run shows the
        \\whole script and asks for approval. Do not approve it for them.
        \\
        \\Use `nix --clean` to inspect candidates without a console. Give the
        \\user the same command at a console when they want to delete them.
        \\Use `nix --keep <alias> :<name>` when the script should remain
        \\available after its budget is spent.
        ,
        .examples = &.{
            "`w acme repair.ps1` - capture copied script text",
            "`e acme :repair` - open the script chosen by run resolution",
            "`nix --clean` - list candidates and ask before deletion at a console",
            "`nix --keep acme :repair` - make a budgeted script permanent",
        },
        .see_also = &.{ "actions", "x", "--doctor" },
    },
    .{
        .topic = "env",
        .summary = "per-project environment (.nix/env.toml)",
        .safety = .safe,
        .detail =
        \\Variables that follow the DIRECTORY instead of the shell. Two layers:
        \\
        \\    <alias-dir>/.nix/env.toml    committed with the project
        \\    ~/.nix/env/<alias>.toml      private to this machine
        \\
        \\    [env]
        \\    DATABASE_URL = "postgres://localhost/dev"
        \\    ACME_TOKEN   = "${secret:acme-api}"
        \\
        \\Both are injected into every `nix <alias> --run ...` and every
        \\`o <alias>` session. The PRIVATE central file wins per key - the
        \\committed file holds the project's defaults, and the central one is the
        \\only way to override a value without dirtying the repo. Names match
        \\case-insensitively.
        \\
        \\A value is literal text apart from ${secret:NAME}, which resolves at
        \\injection time and never appears in a listing. PATH, PATHEXT, COMSPEC
        \\and anything starting with NIX_ are refused: composing PATH is the job
        \\of .nix/scripts and [bin].
        \\
        \\`nix <alias> --env` prints the merged result with per-key provenance,
        \\showing secrets as the reference rather than the value.
        \\
        \\PROVENANCE: the project file arrives with a `git clone` and steers
        \\everything the project later runs, so it must be approved before it may
        \\set anything - `nix --trust <alias>` (or `nix --trust <alias> env`), and
        \\any edit re-arms it. Until then nix says so once and runs WITHOUT that
        \\layer; it never refuses to run or navigate over an env file. The central
        \\file is under ~/.nix and is never gated.
        ,
        .agent_use =
        \\Read it before assuming a command needs configuring: `nix <alias> --env`
        \\is safe and prints no credentials. Inside a command started by
        \\`--run`, the variables are simply there - don't re-read the file.
        \\
        \\Writing a project's .nix/env.toml is encouraged, like actions.toml. Put
        \\a ${secret:NAME} reference in it for anything credential-shaped and
        \\tell the user to run `nix --secret set NAME`, never a literal token.
        \\
        \\A file you just wrote is unapproved code like any other: it will not
        \\inject until the user runs --trust, which is theirs to run.
        ,
        .suggest = "When a project needs configuration to run: put it in .nix/env.toml and point them at `nix <alias> --env`.",
        .examples = &.{
            "`nix acme --env` - the merged environment, with provenance",
            "`nix --trust acme env` - the user approves the committed file",
        },
        .see_also = &.{ "actions", "--secret", "x" },
    },
    .{
        .topic = "segments",
        .summary = "sub-alias paths (<seg>@<alias>) and context sources",
        .safety = .safe,
        .detail =
        \\`<seg>@<alias>` resolves a named sub-path under an alias - `docs@acme`
        \\might be the project's docs dir. Segments are defined per-alias in the
        \\project's .nix/segments.toml, or globally in ~/.nix/segments.toml.
        \\
        \\A [[contexts]] segment can compute its path by running a script
        \\(`run`), for cases where the target depends on state - the current
        \\sprint directory, today's log folder. Results are cached with a TTL.
        \\Because executing a script is a real side effect, a context source's
        \\bytes must be approved with `nix --trust <alias> [segment]` before its
        \\run will execute, and any edit to the script re-arms that prompt.
        \\
        \\A source writes `KEY=VALUE` lines to $NIX_CONTEXT_OUT. A key written
        \\`secret:NAME=` declares that value a credential: it reaches the child
        \\and the path template like any other, but the result is not cached,
        \\since the cache is a plaintext file.
        \\
        \\A source may answer with SEVERAL blocks, separated by a `---` line,
        \\one per candidate ("which of my open tickets?"). One block resolves
        \\silently, several open a picker, and `_display` names each row.
        \\
        \\A source-template containing `*` SEARCHES instead of naming: each `*`
        \\matches directory names one level deep, and `${name=*}` binds the
        \\matched name as a variable. `source-template = "/${client=*}/${t=*}"`
        \\lets `t:1@tasks` find tasks/<whichever client>/1 with no script. One
        \\match resolves, several open the same picker, none is an error. It
        \\runs nothing, so it needs no approval. A component that is exactly
        \\`**` matches any number of levels, bounded by the context's `depth`
        \\(default 4), never descending into a match, and refusing once it has
        \\opened 5000 folders rather than answering from part of the tree.
        \\
        \\`target = "${APPDATA}/<tool>"` points a segment outside its alias (a
        \\tool's data or logs). It must expand to an absolute path, its segment
        \\must sit next to the alias, and only the private
        \\`~/.nix/segments/<alias>.toml` may set it.
        ,
        .agent_use =
        \\`nix <seg>@<alias>` resolves and prints, like any alias, whether or
        \\not the folder exists; `nix <seg>@<alias> --exists` exits 1 when
        \\nothing is there. `nix
        \\--contexts` lists the global segments.
        \\
        \\A segment whose source offers several candidates cannot be resolved
        \\without picking one, so it prints the rows and exits non-zero in your
        \\shell rather than hanging. Do not retry it: read the rows, then use
        \\the inline form (`nix <seg>:<value>@<alias>`), which never prompts.
        \\A wildcard segment is the exception: its inline value is a pattern,
        \\and several directories matching it still print and exit non-zero -
        \\use a more specific value, or name the parent segment explicitly.
        \\
        \\Do not run `--trust` on the user's behalf - and you cannot: it prints
        \\everything it would approve, asks once, and refuses outright without a
        \\console, which is the position your shell is in. The bare
        \\`nix --trust <alias>` form covers the alias's
        \\project actions and scripts as well as its context sources: it is the
        \\user saying they have read the repo.
        ,
        .examples = &.{
            "`nix docs@acme` - resolve a segment to its path",
            "`nix --contexts` - list global segments",
        },
        .see_also = &.{ "o", "state" },
    },
    .{
        .topic = "state",
        .summary = "what nix keeps in ~/.nix, and what not to touch",
        .safety = .safe,
        .detail =
        \\~/.nix holds aliases.toml (name -> path), config.toml
        \\([shortcuts], [picker], [grep], [notify], [bin], [history]), history
        \\(distinct command lines, when [history] enabled), segments.toml,
        \\trusted.toml + contexts-cache.toml (context approvals and
        \\their cached results), exports.toml (what --sync-bin installed), env/
        \\(private per-alias environment layers), bin/ (the command wrappers plus
        \\[bin] exports, on PATH), and AGENTS.md - this guide's short form,
        \\regenerated by --sync.
        \\
        \\Every store nix owns is written atomically (temp + rename), and nix
        \\never rewrites files it doesn't own: --init doesn't touch shell
        \\profiles.
        ,
        .agent_use =
        \\Read these freely; don't write them. Registering an alias is `nix
        \\<name> <path>`, not an edit to aliases.toml - going through the command
        \\keeps the wrapper set consistent.
        \\
        \\Never delete or hand-edit ~/.nix contents unless the user explicitly
        \\asks. Project-local .nix/ directories are the opposite: creating
        \\actions.toml, scripts/, and segments.toml there is encouraged.
        ,
        .examples = &.{
            "`nix acme C:\\\\repo\\\\acme` - register an alias the supported way",
        },
        .see_also = &.{ "--doctor", "actions" },
    },
};

// ---- lookup -----------------------------------------------------------------

/// find resolves a topic name to its spec. Exact matches are resolved FIRST,
/// across every spec, before the dashless convenience form is considered:
/// `--agent actions` must reach the `actions` CONCEPT even though the
/// `--actions` command would answer to the same bare word, and only
/// `--agent --actions` reaches the command. Without the two passes, declaration
/// order decides - which means adding a `--foo` command silently steals the
/// `foo` topic from a concept that already owned the name.
pub fn find(topic: []const u8) ?*const Spec {
    for (&specs) |*s| {
        if (std.mem.eql(u8, s.topic, topic)) return s;
    }
    // `--agent list` and `--agent --list` both reach the same spec.
    for (&specs) |*s| {
        if (std.mem.startsWith(u8, s.topic, "--") and std.mem.eql(u8, s.topic[2..], topic)) return s;
    }
    return null;
}

/// wrapperSpecs returns the shortcut-slot rows in declaration order - the ones
/// that --help and the AGENTS.md table render. The buffer is sized by the slot
/// table, so adding a slot cannot silently drop a row here.
pub fn wrapperSpecs(buf: *[config.builtinShortcuts().len]*const Spec) []*const Spec {
    var n: usize = 0;
    for (&specs) |*s| {
        if (s.slot.len == 0) continue;
        buf[n] = s;
        n += 1;
    }
    return buf[0..n];
}

// ---- rendering --------------------------------------------------------------

/// expand substitutes `${cmd:<slot>}` with this machine's effective command
/// name. Text with no placeholder is returned as-is (no allocation).
pub fn expand(arena: std.mem.Allocator, cfg: config.Config, text: []const u8) ![]const u8 {
    if (std.mem.indexOf(u8, text, "${cmd:") == null) return text;
    var b: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        const at = std.mem.indexOfPos(u8, text, i, "${cmd:") orelse {
            try b.appendSlice(arena, text[i..]);
            break;
        };
        try b.appendSlice(arena, text[i..at]);
        const close = std.mem.indexOfScalarPos(u8, text, at, '}') orelse {
            try b.appendSlice(arena, text[at..]);
            break;
        };
        try b.appendSlice(arena, config.shortcutFor(cfg, text[at + 6 .. close]));
        i = close + 1;
    }
    return b.items;
}

/// renderTopic writes one spec in full - the `<cmd> --agent` payload.
pub fn renderTopic(arena: std.mem.Allocator, cfg: config.Config, s: *const Spec, facts: Facts) ![]const u8 {
    var b: std.ArrayList(u8) = .empty;
    const name = if (s.slot.len > 0) config.shortcutFor(cfg, s.slot) else s.topic;

    if (s.args.len > 0) {
        try b.print(arena, "# {s} {s}\n\n{s}\n\n", .{ name, s.args, s.summary });
    } else {
        try b.print(arena, "# {s}\n\n{s}\n\n", .{ name, s.summary });
    }

    try b.print(arena, "**Agent safety: {s}.** {s}\n\n", .{ s.safety.label(), s.safety.note() });
    if (s.safe_form.len > 0) {
        try b.print(arena, "**Safe form:** `{s}`\n\n", .{s.safe_form});
    }

    try b.print(arena, "## What it does\n\n{s}\n\n", .{try expand(arena, cfg, s.detail)});
    try b.print(arena, "## Using it yourself\n\n{s}\n\n", .{try expand(arena, cfg, s.agent_use)});

    if (s.suggest.len > 0) {
        try b.print(arena, "## Suggesting it to the user\n\n{s}\n\n", .{try expand(arena, cfg, s.suggest)});
    }
    if (s.examples.len > 0) {
        try b.appendSlice(arena, "## Examples\n\n");
        for (s.examples) |ex| try b.print(arena, "- {s}\n", .{try expand(arena, cfg, ex)});
        try b.appendSlice(arena, "\n");
    }
    if (s.see_also.len > 0) {
        try b.appendSlice(arena, "## See also\n\n");
        for (s.see_also, 0..) |sa, i| {
            if (i > 0) try b.appendSlice(arena, ", ");
            try b.print(arena, "`nix --agent {s}`", .{sa});
        }
        try b.appendSlice(arena, "\n\n");
    }
    if (!facts.isEmpty()) {
        try b.appendSlice(arena, "## On this machine\n\n");
        for (facts.missing_tools) |t| {
            try b.print(arena, "- `{s}` is NOT on PATH; this command can't fully run until it is\n", .{t});
        }
        if (facts.alias_count) |n| try b.print(arena, "- {d} alias(es) registered (`nix --list-names`)\n", .{n});
        try b.appendSlice(arena, "\n");
    }
    return b.items;
}

/// renderIndex lists every topic - the payload of a bare `nix --agent`.
pub fn renderIndex(arena: std.mem.Allocator, cfg: config.Config) ![]const u8 {
    var b: std.ArrayList(u8) = .empty;
    try b.appendSlice(arena,
        \\# nix agent specs
        \\
        \\Every topic below has a full spec: `nix --agent <topic>`. Wrapper
        \\commands also answer to `<cmd> --agent` directly.
        \\
        \\Each spec states whether an agent may run the command itself, and gives
        \\the non-interactive form when there is one. The short standing guide is
        \\~/.nix/AGENTS.md.
        \\
        \\## Commands
        \\
        \\
    );
    for (&specs) |*s| {
        if (s.slot.len == 0) continue;
        try b.print(arena, "- `{s}` - {s} [{s}]\n", .{
            config.shortcutFor(cfg, s.slot), s.summary, s.safety.label(),
        });
    }
    try b.appendSlice(arena, "\n## System\n\n");
    for (&specs) |*s| {
        if (s.slot.len > 0 or !std.mem.startsWith(u8, s.topic, "--")) continue;
        try b.print(arena, "- `{s}` - {s}\n", .{ s.topic, s.summary });
    }
    try b.appendSlice(arena, "\n## Concepts\n\n");
    for (&specs) |*s| {
        if (s.slot.len > 0 or std.mem.startsWith(u8, s.topic, "--")) continue;
        try b.print(arena, "- `{s}` - {s}\n", .{ s.topic, s.summary });
    }
    try b.appendSlice(arena, "\n");
    return b.items;
}

// ---- tests ------------------------------------------------------------------

test "the grammar's spec pointers and the spec table agree" {
    // Forward: a command that claims a spec must have one. `.spec = ""` is the
    // deliberate "help line is enough" answer, and the field has no default, so
    // adding a command forces that call rather than defaulting to undocumented.
    for (grammar.system) |r| {
        if (r.spec.len == 0) continue;
        std.testing.expect(find(r.spec) != null) catch |e| {
            std.debug.print("no spec for grammar topic \"{s}\"\n", .{r.spec});
            return e;
        };
    }
    for (grammar.actions) |r| {
        if (r.spec.len == 0) continue;
        std.testing.expect(find(r.spec) != null) catch |e| {
            std.debug.print("no spec for grammar topic \"{s}\"\n", .{r.spec});
            return e;
        };
    }
    for (grammar.globals) |r| {
        if (r.spec.len == 0) continue;
        std.testing.expect(find(r.spec) != null) catch |e| {
            std.debug.print("no spec for grammar topic \"{s}\"\n", .{r.spec});
            return e;
        };
    }
    // Reverse: a spec whose topic is a FLAG must still be a flag nix parses -
    // otherwise renaming or dropping a command leaves an agent reading a spec
    // for something the binary no longer answers to.
    for (&specs) |*s| {
        if (!std.mem.startsWith(u8, s.topic, "--")) continue;
        std.testing.expect(grammar.knows(s.topic)) catch |e| {
            std.debug.print("spec topic \"{s}\" is not a flag nix parses\n", .{s.topic});
            return e;
        };
    }
}

test "every flag a safe form tells an agent to run is one nix parses" {
    // safe_form is the invocation an agent copies verbatim, so a flag rename
    // that misses this table hands agents a command that fails. Checked against
    // the parser's own tables rather than against a second list of flag names.
    // Only safe_form: `examples` legitimately carry the user's flags
    // (`--port`, `--prod`) for commands nix merely runs.
    for (&specs) |*s| {
        if (s.safe_form.len == 0) continue;
        try std.testing.expect(std.mem.startsWith(u8, s.safe_form, "nix ") or std.mem.eql(u8, s.safe_form, "nix"));
        var it = std.mem.tokenizeScalar(u8, s.safe_form, ' ');
        while (it.next()) |tok| {
            if (tok.len < 2 or tok[0] != '-') continue;
            std.testing.expect(grammar.knows(tok)) catch |e| {
                std.debug.print("safe_form for \"{s}\" uses unknown flag \"{s}\"\n", .{ s.topic, tok });
                return e;
            };
        }
    }
}

test "every shortcut slot has a spec" {
    for (config.builtinShortcuts()) |b| {
        try std.testing.expect(find(b.builtin) != null);
    }
    var buf: [config.builtinShortcuts().len]*const Spec = undefined;
    try std.testing.expectEqual(config.builtinShortcuts().len, wrapperSpecs(&buf).len);

    // Reverse: every spec with a slot corresponds to a valid builtin shortcut.
    for (&specs) |*s| {
        if (s.slot.len == 0) continue;
        var found = false;
        for (config.builtinShortcuts()) |b| {
            if (std.mem.eql(u8, b.builtin, s.slot)) {
                found = true;
                break;
            }
        }
        try std.testing.expect(found);
        try std.testing.expectEqualStrings(s.slot, s.topic);
    }
}

test "expand substitutes effective command names" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cfg = config.Config{ .shortcuts = &.{.{ .builtin = "x", .custom = "run" }} };
    try std.testing.expectEqualStrings("run acme :test", try expand(arena, cfg, "${cmd:x} acme :test"));
    // Unrenamed slots fall back to the slot name; text without a placeholder
    // is passed straight through.
    try std.testing.expectEqualStrings("g acme TODO", try expand(arena, cfg, "${cmd:g} acme TODO"));
    try std.testing.expectEqualStrings("no placeholder", try expand(arena, cfg, "no placeholder"));
}

test "renderTopic honours renames and states safety" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cfg = config.Config{ .shortcuts = &.{.{ .builtin = "y", .custom = "yank" }} };
    const out = try renderTopic(arena, cfg, find("y").?, .{});
    try std.testing.expect(std.mem.startsWith(u8, out, "# yank <alias> [pat]"));
    try std.testing.expect(std.mem.indexOf(u8, out, "**Agent safety: user-surface.**") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "**Safe form:** `nix <alias>`") != null);
    // The suggest line carries the renamed wrapper, not the slot name.
    try std.testing.expect(std.mem.indexOf(u8, out, "`yank <alias> <pat>`") != null);
}

test "renderTopic emits machine facts only when present" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const bare = try renderTopic(arena, .{}, find("g").?, .{});
    try std.testing.expect(std.mem.indexOf(u8, bare, "On this machine") == null);

    const with = try renderTopic(arena, .{}, find("g").?, .{ .missing_tools = &.{"rg"} });
    try std.testing.expect(std.mem.indexOf(u8, with, "`rg` is NOT on PATH") != null);
}

test "find matches system topics with and without dashes" {
    try std.testing.expect(find("--list") != null);
    try std.testing.expect(find("list") == find("--list"));
    try std.testing.expect(find("nope") == null);
}

test "find: an exact topic beats another spec's dashless form" {
    // "actions" (the concept) and "--actions" (the palette) both answer to the
    // bare word. The exact name must win, whatever the declaration order.
    const concept = find("actions").?;
    const command = find("--actions").?;
    try std.testing.expect(concept != command);
    try std.testing.expectEqualStrings("actions", concept.topic);
    try std.testing.expectEqualStrings("--actions", command.topic);
}

test "index lists every topic" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const out = try renderIndex(arena_state.allocator(), .{});
    for (&specs) |*s| {
        try std.testing.expect(std.mem.indexOf(u8, out, s.summary) != null);
    }
}

test "every see_also reference resolves to a spec" {
    for (&specs) |*s| {
        for (s.see_also) |sa| {
            std.testing.expect(find(sa) != null) catch |e| {
                std.debug.print("spec \"{s}\" has invalid see_also topic \"{s}\"\n", .{ s.topic, sa });
                return e;
            };
        }
    }
}

test "every spec topic is unique" {
    for (specs, 0..) |a, i| {
        for (specs[i + 1 ..]) |b| {
            try std.testing.expect(!std.mem.eql(u8, a.topic, b.topic));
        }
    }
}

test "every concept spec is reachable" {
    // A concept spec (no shortcut slot and no leading "--") must be reachable:
    // either directly mapped from a grammar row's .spec or referenced in
    // another spec's see_also list.
    for (&specs) |*s| {
        if (s.slot.len > 0 or std.mem.startsWith(u8, s.topic, "--")) continue;
        var reachable = false;
        for (grammar.system) |r| if (std.mem.eql(u8, r.spec, s.topic)) {
            reachable = true;
            break;
        };
        if (!reachable) for (grammar.actions) |r| if (std.mem.eql(u8, r.spec, s.topic)) {
            reachable = true;
            break;
        };
        if (!reachable) for (grammar.globals) |r| if (std.mem.eql(u8, r.spec, s.topic)) {
            reachable = true;
            break;
        };
        if (!reachable) outer: for (&specs) |*other| {
            if (other == s) continue;
            for (other.see_also) |sa| if (std.mem.eql(u8, sa, s.topic)) {
                reachable = true;
                break :outer;
            };
        };
        std.testing.expect(reachable) catch |e| {
            std.debug.print("concept spec \"{s}\" is unreachable\n", .{s.topic});
            return e;
        };
    }
}

test "system flag specs agree with grammar rows" {
    for (grammar.system) |r| {
        if (r.spec.len == 0) continue;
        if (find(r.spec)) |s| {
            if (std.mem.startsWith(u8, s.topic, "--") and std.mem.eql(u8, s.topic, r.flags[0])) {
                try std.testing.expect(std.mem.startsWith(u8, s.args, r.args));
            }
        }
    }
}
