# Working in wkbenchless (agent instructions)

wkbenchless is a native Nim literate editor. When you (Claude) run **inside its
embedded terminal**, drive the live editor over its control socket with
**`wkbenchless ctl`** instead of editing files blind or grep-and-piping code.

## Detect it
The socket is live when this responds:
```sh
wkbenchless ctl blocks    # lists #+begin_src blocks as "  <line>: <header>"
```
If it isn't found or errors, wkbenchless isn't running here — work with files
normally. (The editor puts its own folder first on its terminals' PATH, so
`wkbenchless` there is the running editor, and `WKB_CTL_PORT` / `WKB_CTL_TOKEN`
point the client at it.)

## Read the live buffer
- `wkbenchless ctl buffer` — the current buffer's full text (use this, not the file on
  disk; the buffer may have unsaved edits).
- `wkbenchless ctl blocks` — src blocks with their 1-based line numbers.

## Run org src blocks — use the editor's babel, NOT eval
To run a specific block, position + run the editor's own `C-c C-c` so it
executes in the block's `:session`, respects its language, and **writes
`#+RESULTS:` back into the buffer**:
```sh
wkbenchless ctl run-block <line>     # <line> = the block's #+begin_src line (from `blocks`)
```
Runs are **asynchronous** in the editor: `C-c C-c` / `run-block` queue the block
in its session, `#+RESULTS:` shows `: [running: job N]` until it finishes, and
the editor (and this socket) stay responsive however long it takes — there is no
timeout. The CLI still *waits* for you by polling (`run-block`, `run-all` and
`eval` return when their jobs finish); add `--async` to get the job id(s) at once.
```sh
wkbenchless ctl run-block 120 --async        # -> queued: job 7
wkbenchless ctl jobs                         # id, state, label, elapsed for each job
wkbenchless ctl tabs                         # bottom-pane tabs: key, name, kind, host, state
wkbenchless ctl status 7                     # state line, then the output once done
wkbenchless ctl wait 7 8                     # block until those jobs finish, with a report
wkbenchless ctl interrupt 7                  # Ctrl-C a running job / drop a queued one
```
Runs in one session execute in order (FIFO); different sessions run in parallel.
While a run started over `wkbenchless ctl` is going, the bottom pane shows its session
tab (output streams there live); it switches back to the terminal tab when the
runs finish.

### Dependencies, staleness and caching
- Name blocks with `#+name:` and list what they need with `:depends a b` (org's
  `:var x=a` also counts). A name with spaces is referenced with `_` for spaces.
- Results carry a content hash, `#+RESULTS[<hash>]:`, over the code, header args
  and the dependencies' hashes: editing a block makes everything downstream stale.
- `wkbenchless ctl run-block <line> --deps` runs the block after its stale dependencies;
  `wkbenchless ctl run-stale` runs every stale block (changed, or not yet run in the live
  session -- e.g. after a restart); `--force` ignores `:cache`.
- `:cache yes`: an unchanged block is not re-run. For R, the objects it assigns
  are saved to `.wkb-cache/<hash>.RData` next to the file and restored when a
  new session needs them, instead of refitting.
- `wkbenchless ctl infer-deps` (palette: `infer-block-deps`) infers R dependencies from
  the code (names read vs. assigned by earlier blocks) and rewrites the
  `:depends` / `#+name:` headers; the change is shown in the diff pane. NSE
  column names can add a spurious edge -- edit the header if so.

Do **not** grep code out of a block and pipe it to `wkbenchless ctl eval` — that ignores
the block's session/language and doesn't write results. Reserve `eval` for
ad-hoc, throwaway code:
```sh
echo 'summary(fit)' | wkbenchless ctl eval r default     # ad-hoc in the r/default session
```

## Agent verbs (src/wkbagent.nim, built in)
Run `wkbenchless ctl help` to list these from the running editor — it is the source of
truth. Symbol intelligence over a persistent nimsuggest (locate without
reading files; positions are `file line [word|col]`, the word locates the
column for you):
```sh
wkbenchless ctl symbols [file]                              # outline: "line: kind name"
wkbenchless ctl find-symbol submitEval                      # project-wide symbol search
wkbenchless ctl references src/wkbcore.nim 2278 submitEval  # definition + usages
wkbenchless ctl def src/wkbctrl.nim 155 submitEval           # definition of the symbol at a site
wkbenchless ctl type-def src/wkbcore.nim 2278 submitEval    # its type's definition
```
First use per project spawns nimsuggest (analysis warms in the background;
queries answer "still warming up" until then — `symbols` works immediately).

Check / build / run — queued in the bash session (visible in the panel, focus
returns to the terminal when done) with a crisp pass/fail last line:
```sh
wkbenchless ctl check [file]                          # nim check + "check: ok|FAILED"
wkbenchless ctl check-project                         # nim check on the project's main file
wkbenchless ctl build [nim c args...]                 # project build + "build: ok|FAILED"
echo 'ls -la' | wkbenchless ctl sh                    # bash in the session panel
echo 'echo 1+1' | wkbenchless ctl nim-run             # Nim via the warm nimteractive session
```
`nim-run` (and `eval nim`) use nimteractive when installed (warm nimcache,
incremental recompile); without it they fall back to `scratch.nim` + `nim r`
from the project root. Prefer these over raw shell-outs — the user sees the
run live in the panel.

## Edit the buffer
- `echo TEXT | wkbenchless ctl set-buffer` — replace the whole buffer.
- `echo TEXT | wkbenchless ctl insert <line>` — insert before 1-based `<line>`.
- `echo TEXT | wkbenchless ctl replace <from> <to>` — replace 1-based lines `[from..to]`.
- `wkbenchless ctl goto <line>` — move the cursor.

## Show the user changes — use the diff panel
When you change files, show them in the editor's diff pane (renders in the top
editor area; the terminal stays live):
```sh
git show HEAD:path/file > /tmp/old && wkbenchless ctl diff /tmp/old path/file "what changed"
```
Prose files (.org/.md/.txt/.tex) open in a word-level view (removed words red,
added green, unchanged stretches collapsed); code opens side-by-side at the
first change (`t` toggles). An untouched diff closes itself after 20 s
(`gDiffAutoClose`, 0 = never); any key, scroll or click pins it until Esc/q.
Closing it puts the editor cursor on the change when the diff is about the
active buffer (the client sends the new file's path).

## Run any editor command / reload
- `wkbenchless ctl command <name>` — run any `M-x` command.
- `wkbenchless ctl reload-config` — apply `~/.config/wkbenchless/config.nims` in the
  running editor (no rebuild, no restart). Prints the outcome, including any
  config error with its line number.
- `wkbenchless ctl rebuild` — after editing wkbenchless's own source or the compiled
  `wkbconfig.nim`, rebuild & hot-reload the running instance (sessions and
  terminals are preserved). `recompile` is the same command under its old name.

## Building this project
```sh
nim c --hints:off -o:wkbenchless src/wkbenchless.nim   # the editor
# Linux builds the GPU driver (FigDraw + siwin) with Nim >= 2.4; an older nim
# prints a note and builds the CPU X11 driver (-d:wkbX11 forces that).
```
The editor bundles no extensions: they are packages (git repos) installed
into `~/.config/wkbenchless/extensions/` with `wkbenchless ctl package-install
<name>` (or M-x package-install), listed in channels (`addChannel` in
config.nims). To work on one, symlink its working copy into that folder and
rebuild; `nimble test` also runs installed packages' `tests/test_*.nim`. See
README.org (Packages) and the wkb-package-template repo.
Windows is cross-checked with mingw (see the harness memory).
