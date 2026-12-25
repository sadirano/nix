# nix demo assets

Screen recordings and stills that showcase nix's capabilities, embedded in
`docs/REFERENCE.md` once captured.

These are **recorded by hand** (interactive fzf pickers, the Windows clipboard,
and Explorer don't reproduce faithfully under headless/scripted capture). The
recommended tool is [ScreenToGif](https://www.screentogif.com/) on Windows.

## Conventions

- **Content:** only made-up files and names on screen, never a real document,
  screenshot or dashboard.
- **Format:** GIF for motion, PNG for stills.
- **Names:** kebab-case, matching the storyboard below (e.g. `navigate.gif`).
- **Size:** record a terminal at ~**100×28** cells, export at **≤ 900 px** wide.
- **Frame rate:** 12–15 fps is plenty for a terminal and keeps files small.
- **Length:** keep each clip **under ~12 s** — one capability per clip.
- **Weight:** aim for **< 2 MB** per GIF (ScreenToGif → Save → reduce frame
  rate / remove duplicate frames / lossy-2). Large GIFs make the page crawl.

Set up a throwaway home first so nothing touches your real aliases:

```powershell
$env:NIX_HOME = "$env:TEMP\nix-demo"
nix --init
# register a couple of demo aliases pointing at a sample project + a docs folder
nix acme  C:\demo\acme
nix docs  C:\demo\acme\documentation
```

Use a clean prompt and a legible theme (the docs assume the default Tokyo Night
fzf colors). Clear the screen before each take.

## Storyboard

`navigate.gif` is embedded in the reference's Demos section.
Still planned:

- `run.gif` - for the top of the README: `x api npm test` and `x api :test`
  from an unrelated folder.
- `search-all.gif` - `g docs <pat> --all` finding text inside a PDF.
- `paste.gif` - `p acme shot` saving a screenshot.
- `segments.gif` - `o docs@acme` and `o tasks:432@acme` resolving `@`-segments,
  for the Demos section.

Give each one descriptive alt text (accessibility, and it shows if the image
fails to load).
