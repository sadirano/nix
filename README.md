# nix

**Name a project once, then open, search or run it by that name from any Windows terminal.**

```powershell
cd C:\code\api
nix api .              # name this folder "api"

# from now on, from any folder, in PowerShell, cmd or Git Bash:
x api npm test         # run a command in it, without leaving where you are
x api :deploy          # run a command you saved for it
o api                  # open a shell there
e api                  # open it in your editor
g api TODO             # search its code
```

Names are exact. `api` always means the folder you gave it, so the same line works for you, in a script, and for a coding agent.

## Install

With [Scoop](https://scoop.sh):

```powershell
scoop bucket add sadirano https://github.com/sadirano/bucket
scoop install nix
```

Then open a new terminal. Installing runs `nix --init`, which creates `~/.nix`, puts the short commands (`o`, `e`, `x`, `g`, ...) in `~/.nix/bin` and adds that folder to your user PATH. It doesn't touch your shell profile.

Searching (`g`) and finding files (`f`) use tools you may already have:

```powershell
scoop install ripgrep fd fzf bat
```

Without Scoop, download the zip from [Releases](https://github.com/sadirano/nix/releases), put `nix.exe` on your PATH and run `nix --init`. The binaries aren't signed, so Windows may warn you the first time. Every release is built in public by [GitHub Actions](https://github.com/sadirano/nix/actions).

**To uninstall:** run `scoop uninstall nix`, remove `~/.nix/bin` from your user PATH, and delete `~/.nix`. That folder holds everything nix saved, including your names.

## The daily commands

| Command | What it does |
|---|---|
| `nix api C:\code\api` | Name a folder |
| `nix --list` | Show every name |
| `x api <command>` | Run a command in the project |
| `x api :test` | Run a saved command |
| `o api` | Open a shell in the project (`exit` brings you back) |
| `e api` | Open it in your editor |
| `s api` | Open it in Explorer |
| `g api <text>` | Search its contents |
| `f api <name>` | Find a file in it |
| `y api` | Copy its path |
| `p api` | Save the clipboard into it, as an image, text or files |

If a letter clashes with something you use, [rename it](docs/GUIDE.md#19-rename-the-commands).

## Save the commands you repeat

Put them in the project, in `.nix/actions.toml`:

```toml
[actions]
# Run the unit tests.
test = "npm test"

# Build, then publish the site.
deploy = "npm run build && npm run publish-site"
```

`x api :test` now works from anywhere, and `x api :` lists what the project offers. Commit the file and everyone who clones the project gets the same commands.

nix shows you a project's saved command and asks before running it for the first time, and asks again if it changes. A repository you just cloned can't run its saved commands until you approve them.

## Coding agents

`nix --init` also writes `~/.nix/AGENTS.md`, a short guide that teaches a coding agent to use your project names and saved commands. nix doesn't connect it to anything by itself. For Claude Code, add this line to `~/.claude/CLAUDE.md`:

    @~/.nix/AGENTS.md

## More

- [The Guide](docs/GUIDE.md): from the first name to complete workflows, including environments, secrets, names for subfolders and tools you can call from anywhere.
- [Cookbook](COOKBOOK.md): short recipes to copy.
- [Reference](docs/REFERENCE.md): every option and edge case, and building from source.

nix is made for Windows. It also builds from source on Linux and macOS, with fewer features.

## License

[MIT](LICENSE)
