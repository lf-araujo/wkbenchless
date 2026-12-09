# Working in wkbenchless (3code instructions)

wkbenchless is a native Nim literate editor. When you (3code) run **inside its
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
- `wkbenchless ctl blocks` — src blocks with their 1-based line numbers, one per line as
  `<line>: <header>`. Use the `<line>` as the argument to `run-block`.

## Run org src blocks — use the editor's babel, NOT eval
To run a specific block, position + run the editor's own `C-c C-c` so it
executes in the block's `:session`, respects its language, and **writes
`#+RESULTS:` back into the buffer**:
```sh
wkbenchless ctl run-block <line>     # <line> = the block's #+begin_src line (from `blocks`)
```
Do **not** grep code out of a block and pipe it to `wkbenchless ctl eval` — that ignores
the block's session/language and doesn't write results. Reserve `eval` for
ad-hoc, throwaway code:
```sh
echo 'summary(fit)' | wkbenchless ctl eval r default     # ad-hoc in the r/default session
```
`eval` takes `<lang> <session>` (defaults `r default`); the session's live
process is the same one shown in the bottom panel, so state carries over.

## Agent verbs (src/wkbagent.nim, built in)
Run `wkbenchless ctl help` to list these from the running editor — it is the source of
truth. Symbol intelligence over a persistent nimsuggest (locate without
reading files):
```sh
wkbenchless ctl symbols [file]                        # outline: "line: kind name"
wkbenchless ctl find-symbol submitEval                # project-wide: "path:line: kind name"
wkbenchless ctl references src/wkbcore.nim 2278 submitEval   # definition + usages
wkbenchless ctl def src/wkbctrl.nim 155 submitEval    # definition of the symbol at a site
wkbenchless ctl type-def src/wkbcore.nim 2278 submitEval     # its type's definition
```
Positions are `file line [word|col]`; the word locates the column for you. First
use per project spawns nimsuggest (analysis warms in the background; queries
answer "still warming up" until then — `symbols` works immediately).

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

## Hand the hard part to Claude (paid) — `delegate`
Your tokens are free, Claude's are not: explore and do the easy parts
yourself, then give Claude a brief, not the repository. Never run `claude`
directly.
```sh
wkbenchless ctl delegate [--model M] [--turns N] [--budget USD] \
                         [--check CMD] [--resume ID] < brief.md
```
The brief: `GOAL:`, `FILES: path:from-to, ...`, `FOUND:`, `CONSTRAINTS:`,
`DONE WHEN:` (see the skill `task-agenda-item.md`). The editor caps turns and
dollars, lets Claude read, edit and run only `--check`, and answers with a
short report (status, session id, cost, changed files, result). An agenda
item you were dispatched (an `AGENDA ITEM` packet) follows that skill.

## Find files — `find-file`, `related`, `recent-files` (wkb-file-search)
Locate files by name or content, or by what the user works on, instead of
`find` / `grep -r` over the disk (with the wkb-file-search package installed;
`wkbenchless ctl help` lists them):
```sh
wkbenchless ctl find-file <query...> [--limit N] [--in DIR]   # names, then contents; this project first
wkbenchless ctl related [file]          # used together with it, then similar (default: the open buffer)
wkbenchless ctl recent-files [--days N] # what the user used lately
```
One `path  [kind]` line per file; paths inside the project are relative to
it. Only the user's allowed folders are searched — an answer outside them
means "not there", not "look elsewhere".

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

## Run any editor command / reload
- `wkbenchless ctl command <name>` — run any `M-x` command; echoes `ok: <name> -- <status>`.
  Useful names: `save`, `babel-execute`, `run-line`, `undo`, `redo`,
  `list-buffers`, `open-file`, `find`, `replace`, `next-landmark`, `prev-landmark`,
  `diff-buffer`, `close-diff`, `toggle-vim`, `terminal`, `claude`,
  `show-panel`, `toggle-panel`, `rebuild`, `refresh-objects`, `show-help`,
  `complete`, `src-edit-block`, `src-edit-session`, `focus-next`,
  `switch-session`, `edit-config`, `reload-config`.
- `wkbenchless ctl rebuild` — after editing wkbenchless's own source, rebuild &
  hot-reload the running instance (sessions and terminals are preserved).

## Building this project
```sh
nim c --hints:off -o:wkbenchless src/wkbenchless.nim   # the editor
```
The editor bundles no extensions: they are packages installed into
`~/.config/wkbenchless/extensions/` (`wkbenchless ctl package-install <name>`);
a working copy is symlinked there and rebuilt. See README.org (Packages).
Windows is cross-checked with mingw (see the harness memory).