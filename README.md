# CMDPlus

CMDPlus is a small native terminal for Windows that hosts the real `cmd.exe`
with a modern, Windows-Terminal-style look — while staying compatible with
Windows XP-era APIs (no ConPTY).

## How it works

Instead of redirecting `cmd.exe` through pipes (which gives a non-interactive
shell with no cursor, colours or full-screen programs), CMDPlus gives **each tab
its own console-host helper process**:

1. For every tab the GUI re-launches itself as `CMDPlus.exe --conhost <shm>
   <guiPid>` (see `ConHost.pas`). The helper owns its **own** console via
   `AllocConsole` and runs `cmd.exe` inside it.
2. The helper mirrors its console screen buffer into a shared-memory block and
   reads back the keystrokes the GUI writes there (`ReadConsoleOutput` /
   `GetConsoleScreenBufferInfo` / `WriteConsoleInput`, polled ~30 ms).
3. The GUI just renders the active tab's shared buffer onto a custom-drawn
   character grid and forwards input — it never touches a console itself.

This per-tab helper design is what makes multi-tab work on **Windows XP**: a GUI
process there cannot `AttachConsole` to a child's console, but a process reading
its *own* console works fine. Because `cmd` runs in a true console, you also get
real inline editing (cmd's own line editor and history, plus Clink if
installed), colours, the cursor, and full-screen console programs (`more`,
`edit`, …). Every API used is available on Windows XP.

The mirror re-reads the console's *active* screen buffer each frame, so
full-screen apps that swap in their own buffer (file managers, editors) render
too — but such heavy TUIs are the edge of what the mirror model handles, and
some may not display perfectly.

## Features

- **Windows-Terminal-style look** — borderless window with a dark tab strip and
  window buttons, the Campbell colour scheme, a modern monospaced font
  (Cascadia Mono / Consolas, falling back to Lucida Console on XP), padding, and
  a blinking block cursor.
- **Resizable** — drag any edge or maximise/restore freely; **resizing never
  destroys your text**. The console buffer width only ever grows (a high-water
  mark), so making the window narrower — including un-maximizing — just clips the
  right of long lines out of view; widening (re-maximizing) brings them back
  intact. Drag-resizes are also applied once, when you let go. Maximise is
  limited to the work area so the taskbar stays visible. Note: as on any classic
  console, *existing* lines don't re-wrap to the new width — only new output
  uses it (so after un-maximizing, long lines are clipped on the right rather
  than re-flowed).
- **Scrollback** — mouse-wheel or drag the scrollbar; anchored to absolute
  buffer rows so history stays put as new output arrives.
- **Selection & clipboard** — drag to select, `Ctrl+C` / right-click to copy,
  `Ctrl+V` / right-click to paste. `Ctrl+C` with no selection sends a break to
  `cmd`, as usual.
- **Multiple tabs** — each tab is an independent `cmd` (its own helper process).
  Click `+` or `Ctrl+Shift+T` for a new tab, `Ctrl+Shift+W` or the tab's `x` to
  close one, `Ctrl+Tab` / `Ctrl+Shift+Tab` to cycle. Typing `exit` closes the
  tab; closing the last tab closes the app.
- **Persistent command history** — commands you type are appended to
  `%APPDATA%\CMDPlus\history.txt` (capped at 500, consecutive duplicates
  skipped) and reloaded on startup. With **Up / Down recall** enabled (default),
  the arrow keys cycle this shared, cross-session history right at the prompt —
  so commands from previous runs come back, even on XP without Clink. Toggle it
  in Settings (turn it off to defer to `cmd`/Clink's own recall, e.g. on Win10).
- **Tab completion** — two layers. For known commands CMDPlus offers its own
  **command-aware completion** driven by per-command JSON in
  `%APPDATA%\CMDPlus\completions\` (git, docker, ipconfig, curl, ssh ship by
  default — edit them or drop in your own). `git <Tab>` cycles subcommands,
  `git pu<Tab>` → `pull`/`push`, `git commit -<Tab>` → its flags, etc.; `Tab`
  cycles forward, `Shift+Tab` back. For everything else (and for file/path
  arguments) it falls through to `cmd`'s native filename completion, which
  CMDPlus enables for you on first run (see below) so it works on XP too.
- **Command highlighting (Clink-style)** — as you type, the command word is
  shown **bold red until it's a recognised command, then bold blue** (a cmd
  built-in or an executable on `PATH`). This is a CMDPlus-native overlay, so it
  works on XP without Clink.
  Toggle it in Settings. (Lookups use `PATH` + built-ins, not cmd's live working
  directory, so an executable that exists only in the current directory isn't
  recognised.)
- **Settings** — click the gear in the title bar or press `Ctrl+,` to change the
  font, font size, colour scheme, valid-command highlighting, and Up/Down
  history recall. Choices persist to `%APPDATA%\CMDPlus\settings.ini`. Built-in
  schemes: Campbell, One Half Dark, Solarized Dark, and Vintage.

## Tab completion on Windows XP

`cmd` only acts on `Tab` when its own completion is enabled. Modern Windows
enables it by default; Windows XP often does not. On startup CMDPlus enables it
for the current user automatically by writing the per-user registry values
`HKCU\Software\Microsoft\Command Processor\CompletionChar` and
`PathCompletionChar` (REG_DWORD `9` = Tab) — but **only if they don't already
exist**, so a deliberate preference is never overwritten. (If you've disabled
completion on purpose, that choice is kept; delete the values to let CMDPlus set
them again.)

## Command completion config

Each command is described by a JSON file in `%APPDATA%\CMDPlus\completions\`
(the bundled ones are written on first run; add or edit freely — changes load at
next launch):

```json
{
  "command": "git",
  "options": ["status", "commit", "pull", "push", "checkout"],
  "sub": {
    "commit": ["-m", "--amend", "--no-edit"],
    "push":   ["--force", "--tags", "-u", "origin"]
  }
}
```

- `options` — completions for the first word after the command (subcommands for
  git/docker; flags for ipconfig/curl/ssh).
- `sub` — per-subcommand completions for later words.

Completion is **static** for now (fixed lists). Dynamic results — e.g. live
`git` branches — would need running a helper command and aren't done yet.

## Build

From a RAD Studio command prompt:

```bat
dcc32 CMDPlus.dpr
```

Or with MSBuild after running `rsvars.bat`:

```bat
msbuild CMDPlus.dproj /t:Build /p:Config=Debug /p:Platform=Win32
```

The app uses only VCL and Win32 console APIs — no ConPTY and nothing else that
is XP-incompatible at the source level.

### Compiler / toolchain compatibility

Source compatibility isn't enough on its own: the binary's Windows XP support
depends on the **Delphi/RAD Studio version** you build with, because the RTL and
startup code linked in must themselves still target XP. Embarcadero dropped
Windows XP as a supported deployment target in later releases, so a newer
compiler produces an executable that won't run correctly on XP even though the
*code* is unchanged.

Practical guidance, from testing:

- **Delphi 10.2 Tokyo — known good.** This is the reference toolchain; the
  resulting binary builds and runs correctly on a real Windows XP VM.
- **Delphi 13.1 — breaks XP support.** It compiles fine, but the produced
  executable no longer works on XP (the RTL pulls in APIs XP doesn't provide).
- The exact version where XP support is lost sits somewhere between these two;
  if you need an XP-capable build, use a **10.x-era** toolchain. Delphi 10.x is
  also roughly the *oldest* that can compile the source as written, so the
  workable window is fairly narrow.

If you only care about Windows 10/11, any current Delphi will build and run it
fine — the constraint above applies solely to genuine XP compatibility.

## Notes

`MainForm.pipe.bak` preserves the original pipe-based implementation for
reference.
