## wkbenchless core: the editor model that user config can touch DIRECTLY -- the point
## of the pure-Nim rewrite. There is no ABI boundary: the host (wkbenchless.nim) does
## rendering, the user config (wkbconfig.nim) imports this module and calls
## defcommand / bindkey / registerRepl / addHook against the exact same App and
## SynEdit types the host uses. Commands are Nim procs; keys and languages are
## data; hooks fire at editor events.

import uirelays              # vendored: src/vendor/uirelays (see config.nims path)
import widgets/synedit          # our patched SynEdit (langR/langOrg, inline images)
when defined(wkbMatter):
  import wkbmatter
import wkbsession
import wkblsp                    # pure std/json LSP client -- portable, no GTK
import wkbref                    # reference context: prose/notes/paper by citekey
import wkbbabel/blocks           # #+PROPERTY header-args, dedent (wkb-babel's library half)
import wkbproc                   # runCmd: a missing tool is exit 127, never a crash
import wkbdoc                    # defcommand: a command and its ## doc comment
export wkbdoc.defcommand
import std/[tables, strutils, os, osproc, algorithm, times, sets, sequtils,
           json]
import checksums/sha1         # std/sha1 is deprecated (moves out of stdlib)
when defined(posix): import std/posix

export uirelays, synedit, wkbsession, wkblsp, wkbref, wkbproc   # config sees Event/SynEdit/ReplSpec/LspClient/gCorpusRoots/...
  # uirelays + `synedit` above come from the vendored tree in src/vendor/uirelays

type
  TabKind* = enum
    ## What a bottom-pane tab runs. Every kind is drawn the same way (a screen
    ## grid, one chip in the tab bar); the kind only says what is behind it.
    tkShell = "shell"                    ## a terminal: bash, an ssh login, ...
                                         ## (first: the default for a Terminal)
    tkAgent = "agent"                    ## a terminal running a coding agent (claude)
    tkRepl = "repl"                      ## a babel session (marker driver, jobs)
  TabState* = enum
    tsStarting = "starting"              ## spawning, logging in, priming
    tsReady = "ready"
    tsRunning = "running"                ## a job is in flight
    tsQueued = "queued"                  ## jobs wait, none running yet
    tsReconnecting = "reconnecting"      ## remote: the link is down, watch retries
    tsEnded = "ended"                    ## the process is gone
  TabInfo* = object
    ## One tab, whatever runs in it: what the chip shows and `ctl tabs` lists.
    key*: string                         ## the `tabKeys` key
    name*: string                        ## "r/default", "bash", "claude"
    kind*: TabKind
    host*: string                        ## "" = local
    state*: TabState
    detail*: string                      ## "job 7 +2", "retry 12s", "lockout?"

  Terminal* = object
    pty*: Pty                            ## the live PTY (host pumps/renders it)
    label*: string                       ## tab label ("bash", "claude", ...)
    cmd*: string                         ## the shell command it runs
    started*: bool                       ## host has spawned the PTY at least once
    kind*: TabKind                       ## tkShell or tkAgent
    host*: string                        ## remote host it logs in to ("" = local)

  JobKind* = enum jkEval, jkTask
  AppJob* = object
    ## An async run the editor tracks: an ad-hoc eval, or a task an extension
    ## queued (a babel block, say: wkb-babel), finished by its `onDone`.
    kind*: JobKind
    job*: RunJob
    sessKey*: string                      ## app.sessions key that runs it
    label*: string                        ## "r block @line 42" / "r eval"
    fromCtl*: bool                        ## started over the control socket (Claude)
    applied*: bool                        ## finished and dealt with (or given up)
    onDone*: proc(app: var App; aj: var AppJob) {.closure.}
      ## what to do once the run is done or interrupted (nil: nothing);
      ## it sets `applied`

  App* = object
    ed*, objects*, help*: SynEdit
    sessions*: Table[string, Session]     ## key: langId & "/" & sessionName
    jobs*: seq[AppJob]                    ## async runs: in flight + recent history
    lastJobIds*: seq[int]                 ## ids queued by the last babel command
    ranIn*: Table[string, HashSet[string]] ## session key -> block hashes run OK in it
    ctlOrigin*: bool                      ## a control-socket request is being handled
    ctlReturnTab*: int                    ## terminal tab to return to after ctl runs
    ctlReturnSet*: bool                   ## ctlReturnTab is pending
    curLang*, curSession*: string         ## the session objects/help track
    docLang*: string                      ## the buffer's LSP languageId ("" = none)
    font*: Font
    bigFont*: Font                        ## larger font for org headers/headings
    headingFonts*: array[3, Font]         ## org * / ** / *** headings, each a step smaller
    fontSize*: int                        ## desired editor font size (host applies)
    filePath*, msg*: string
    diskBase*: DiskVersion                ## the version on disk the buffer's text
                                          ## comes from (its last load/save)
    diskWarned*: DiskVersion              ## a newer one the user was told about
    pendingOverwrite*: DiskVersion        ## a save over this one awaits confirm...
    pendingOverwriteAt*: int              ## ...as long as the text stays the same
    running*: bool
    redraw*: bool                         ## a hook changed something visible
    shotPending*: bool                    ## a screenshot waits for the next frame
    srcEdit*: bool                        ## 4-quadrant (objects+help) vs plain
    pendingPrefix*: string
    lastBlockOutput*: string              ## captured output of the last babel run
    buffers*: seq[BufferState]            ## all open buffers (snapshots)
    curBuf*: int                          ## index of the active buffer
    pendingKill*: bool                    ## a kill-buffer of a dirty buffer awaits confirm
    pendingQuit*: bool                    ## a quit with unsaved buffer(s) awaits confirm
    pendingRevert*: bool                  ## a revert-buffer of a dirty buffer awaits confirm
    paletteActive*: bool
    paletteMode*: PaletteMode
    paletteQuery*: string
    paletteSel*: int
    paletteDir*: string                   ## current directory in pmFiles mode
    palettePrompt*: string                ## pmPrompt: the prompt text to show
    completionActive*: bool
    completionItems*: seq[string]
    completionSel*: int
    completionPrefix*: string
    searchActive*: bool                   ## find / find-replace minibuffer shown
    searchMode*: SearchMode
    searchField*: SearchField             ## which minibuffer field is being edited
    searchQuery*: string                  ## the needle
    searchReplace*: string                ## replacement text (smReplace)
    searchMatches*: seq[int]              ## buffer offsets of every match
    searchMatchEnds*: seq[int]            ## each match's end offset (exclusive)
    searchIdx*: int                       ## index into searchMatches (current)
    searchCase*: bool                     ## case-sensitive matching ("Aa")
    searchRegex*: bool                     ## the needle is a regex (".*")
    searchWord*: bool                      ## whole-word matches only ("ab")
    searchHistory*: seq[string]            ## past needles, newest first (Up in the panel)
    searchHistIdx*: int                    ## -1 = typing fresh; else index into history
    searchDraft*: string                   ## the half-typed needle saved on first Up
    replaceHistory*: seq[string]           ## past replacements, newest first
    replaceHistIdx*: int
    replaceDraft*: string
    snaps*: seq[tuple[t: float; text: string]]  ## time-versioned snapshots (history)
    histPreview*: int                     ## history palette entry being diff-previewed
    lastSeenDepth*: int                   ## undo depth last frame (activity tracking)
    lastActivity*: float                  ## epoch of the last buffer edit
    lastSnapAt*: float                    ## epoch of the last history snapshot
    focus*: string                        ## which pane gets keyboard events
    theme*: AppTheme                      ## active theme (chrome + editor)
    themeIdx*: int                        ## index into gThemes
    vimEnabled*: bool                     ## modal (vim) editing
    vimMode*: VimMode
    vimPending*: string                   ## pending operator/prefix (d, g, y)
    vimCountStr*: string                  ## a count being typed (3j, 2dd)
    vimHadCount*: bool                    ## the command now running had a count
    vimAnchor*: int                       ## visual mode: where the selection began
    vimEol*: bool                         ## after $: j/k go to the line ends
    sessionHidden*: bool                  ## bottom panel hidden (x on the tab bar)
    terminals*: seq[Terminal]             ## standalone terminals (bash, claude, ...), one tab each
    termActive*: int                      ## index into `terminals` shown now, -1 if none
    reloadPending*: bool                  ## recompile done -> host snapshots + re-execs
    reloadBin*, reloadFile*: string       ## the freshly built binary + file to reopen
    reloadLine*: int                      ## cursor line to restore
    # two-pane diff view (Claude/agents push a before/after via wkbenchless ctl)
    diffActive*: bool
    diffTitle*: string
    diffL*, diffR*: seq[string]           ## aligned old / new lines
    diffLK*, diffRK*: seq[char]           ## per row: ' ' same, '-' removed, '+' added
    diffScroll*: int
    diffPath*: string                     ## file the diff is about ("" if unknown)
    diffJumpLine*: int                    ## 0-based line of the first change in it
    diffTokens*: bool                     ## word-level inline view (prose) vs side-by-side
    diffInline*: seq[InlineRow]           ## the word-level view's content
    diffSerial*: int                      ## bumps on every showDiff (layout cache key)
    diffShownAt*: float                   ## epochTime the diff appeared
    diffPinned*: bool                     ## user interacted: no auto-close
    # src-edit (org-edit-special / tangle): the buffer temporarily *becomes* the
    # extracted code; on exit it is spliced/detangled back into the org doc.
    editMode*: EditMode
    editLang*, editSession*: string       ## the block's (C-e): where Ctrl+Enter sends
    orgSaved*: seq[string]                ## the org document, by line
    orgFilePath*: string
    orgDiskBase*: DiskVersion             ## the org file's diskBase, during src-edit
    orgChanged*: bool                     ## the org buffer had unsaved edits
    editRanges*: seq[tuple[a, b, indent: int]]  ## body ranges [a,b) in orgSaved
  InlineRow* = object
    ## One paragraph of the word-level diff: segments of (text, kind) with kind
    ## '=' unchanged, '-' removed, '+' added ("\n" inside text breaks the line);
    ## or a gap marker for `gap` unchanged lines that are not shown.
    segs*: seq[tuple[text: string; kind: char]]
    gap*: int
  Command* = object
    label*: string
    run*: proc(app: var App)
    doc*: string             ## its documentation (the run proc's ## comment)
    source*: string          ## "core", a package's name, or "config"
  Hook* = proc(app: var App)
  EditMode* = enum emNone, emBlock, emSession
  PaletteMode* = enum pmCommands, pmBuffers, pmFiles, pmThemes, pmOrg, pmRecent,
                   pmSaveAs, pmExport, pmHistory, pmPrompt, pmPicker
  ExportTarget* = tuple[id, label, cmd: string]   ## palette entry: id -> command
  SearchMode* = enum smFind, smReplace
  SearchField* = enum sfQuery, sfReplace
  VimMode* = enum vmNormal, vmInsert, vmVisual, vmVisualLine
  DiskVersion* = object
    ## One version of a file on disk. `path` is "" when there is none; `hash`
    ## (of the bytes) is "" when they were not read.
    path*: string
    mtime*: times.Time
    size*: BiggestInt
    hash*: string
  BufferState* = object
    ed*: SynEdit
    filePath*, docLang*: string
    diskBase*: DiskVersion
  Base16* = array[16, Color]   ## base00..base0F, a standard base16 palette
  AppTheme* = object
    ## One theme drives BOTH the editor buffers (`ed`: a SynEdit Theme) and the
    ## host chrome (panels, status bar, tabs, terminal, palette). Built from a
    ## base16 palette by `base16Theme`, or hand-tuned in the config.
    name*: string
    ed*: Theme                 ## editor/buffer colors (synedit)
    srcBlockBg*: Color         ## org src-block shading in the editor
    windowBg*, panelBg*, tabBarBg*: Color
    statusBg*, statusFg*: Color
    chipBg*, chipFg*, chipActiveBg*, chipActiveFg*: Color
    termFg*, dimFg*, dividerColor*: Color
    boxBg*, boxSelBg*, boxFg*: Color        ## palette / completion popups
    closeBg*, closeFg*: Color               ## the per-tab [X] close button
    minBg*: Color                           ## the [_] minimize button

var
  gCommands*: OrderedTable[string, Command]
  gLastCommand*: string                   ## last command run from the palette
                                          ## (M-x reopens preselecting it)
  gKeymap*: Table[string, string]         ## chord (or "C-c C-c") -> command name
  gReadingMargins*: Table[string, int]    ## file ext (no dot, lowercase) -> px side margin; 0/absent = none
  gRepls*: Table[string, ReplSpec]        ## langId -> interpreter spec
  gHooks*: Table[string, seq[Hook]]       ## event name -> hooks
  gObjectsQuery*: Table[string, string]   ## langId -> code listing the env
  gHelpQuery*: Table[string, string]      ## langId -> code, {word} substituted
  gRebuildCmd*: string                    ## shell command M-x rebuild runs
  gThemes*: seq[AppTheme]                 ## themes the config registers (palette picks one)
  gExtraPaths*: seq[string]               ## dirs to prepend to PATH (config; ~ ok)
  gLoadLoginPath* = true                  ## seed PATH from the login shell at startup
  gAgentCmds* = @["claude", "codex", "aider", "gemini", "opencode"]
                                           ## a terminal whose command starts with one
                                           ## of these is an agent tab (config)
  gSshPersist* = "600"                    ## seconds an ssh master connection persists
  gRemoteMethods*: Table[string, string]  ## TRAMP-style :dir method -> login command
                                          ## run on the host first (defineRemoteMethod)
  gRemoteLaunchTimeout* = 600             ## seconds to wait for each remote login
  gRemoteTmux* = true                     ## remote REPLs live in a tmux session on
                                          ## the host: they survive a dropped
                                          ## connection and are reattached
                                          ## step's shell (e.g. a qsub -I queue wait)
  gInlineImageWidth* = 0                   ## default inline image width in px
                                           ## (org #+ATTR_* :width overrides it);
  gBufferTabs* = false                     ## show a tab per open buffer in the top
                                           ## toolbar (click to switch, [x] to close)
  gToolbar* = true                         ## show the top bar (icons, buffer tabs,
                                           ## [☰]); M-x toggle-toolbar hides it all
  gHeaderBar* = false                      ## the top bar is the window's title bar
                                           ## (no system frame): set at start
                                           ## 0 = use each image's native size
  gLatexDpi* = 140                         ## dvipng resolution for M-x latex-preview
                                           ## math images (higher = larger/crisper)

# -- registry (the config surface) -----------------------------------------
var gCommandSource* = "core"
  ## Who is registering commands right now: the extensions loader sets a
  ## package's name around its `extend`, the config loader "config".

proc registerCommand*(name, label: string; run: proc(app: var App); doc = "") =
  ## Register a palette command. Code uses `defcommand`, which passes the run
  ## proc's ## comment as `doc`; this is for commands made from values.
  gCommands[name] = Command(label: label, run: run, doc: doc, source: gCommandSource)
proc bindkey*(chord, name: string) = gKeymap[chord] = name
proc openPalette*(app: var App; mode: PaletteMode)   # defined below; fwd for openExportPalette
proc loadHistory*(app: var App)               # fwd: document history, below
proc persistUndo*(app: var App)
proc takeSnapshot*(app: var App)
proc relTime*(t: float): string
var gExportTargets*: seq[ExportTarget]   ## registered Export-button targets
var gPromptHandler*: proc(app: var App; text: string)  ## pmPrompt accept callback
var gPromptChoices*: seq[tuple[id, label: string]]
  ## pmPrompt candidates (set after openPalette, which clears them): Enter hands
  ## the selected id to gPromptHandler. Empty = a plain free-text prompt.
var gStatusCircle*: Color = color(0xb0, 0xb0, 0xb0)  ## status circle: gray=offline
var gStatusCircleRect*: Rect = rect(0, 0, 0, 0)  ## clickable bounds (set during draw)
var gStatusCircleClick*: proc(app: var App)  ## run on a click on the status circle

type
  Picker* = object
    ## A list picker a package registers (registerPicker) and opens on demand
    ## (openPicker): the palette shows `entries`, filtered by what is typed,
    ## and Enter hands the selected id to `accept`.
    prompt*: string
    entries*: proc(app: App): seq[tuple[id, label: string]]
    accept*: proc(app: var App; id: string)
var gPickers*: Table[string, Picker]
var gActivePicker*: string   ## the picker pmPicker is showing

proc registerPicker*(id, prompt: string;
                     entries: proc(app: App): seq[tuple[id, label: string]];
                     accept: proc(app: var App; id: string)) =
  gPickers[id] = Picker(prompt: prompt, entries: entries, accept: accept)

proc openPicker*(app: var App; id: string) =
  ## Show a registered picker in the palette.
  if id notin gPickers:
    app.msg = "no picker named " & id; return
  gActivePicker = id
  openPalette(app, pmPicker)
proc registerExport*(id, label, cmd: string) =
  ## Add a target to the Export button's palette ("Export…" opens it).
  gExportTargets.add (id, label, cmd)
proc openExportPalette*(app: var App) =
  ## Export this buffer: pick a target (Word, HTML, PDF, ...) from a menu.
  ## The targets come from the editor and its packages; each runs the
  ## converter it names on the saved file.
  openPalette(app, pmExport)
proc setReadingMargin*(ext: string; px: int) =
  ## Side margin (px) for files with this extension (no dot), e.g. "org", "rmd".
  gReadingMargins[ext.toLowerAscii] = px
type
  OptionKind* = enum okString, okInt, okBool
  OptionEntry* = object
    ## A setting a package declares (registerOption), so the interpreted
    ## config can set it with setOpt and a reload can roll it back.
    kind*: OptionKind
    setStr*: proc(v: string)
    setInt*: proc(v: int)
    setBool*: proc(v: bool)
    save*: proc(): proc()      ## snapshot the value; the result restores it
var gOptions*: Table[string, OptionEntry]

template registerOption*(name: string; variable: typed) =
  ## Make a package's global `variable` (string, int or bool) settable from
  ## config.nim as `setOpt(name, value)`.
  when variable is string:
    gOptions[name] = OptionEntry(kind: okString,
      setStr: proc(v: string) = variable = v,
      save: proc(): proc() =
        let old = variable
        result = proc() = variable = old)
  elif variable is int:
    gOptions[name] = OptionEntry(kind: okInt,
      setInt: proc(v: int) = variable = v,
      save: proc(): proc() =
        let old = variable
        result = proc() = variable = old)
  elif variable is bool:
    gOptions[name] = OptionEntry(kind: okBool,
      setBool: proc(v: bool) = variable = v,
      save: proc(): proc() =
        let old = variable
        result = proc() = variable = old)
  else:
    {.error: "registerOption: " & name & " must be a string, int or bool".}

proc registerRepl*(langId: string; spec: ReplSpec) =
  gRepls[langId.toLowerAscii] = spec
proc defineRemoteMethod*(name, loginCmd: string) =
  ## A TRAMP-style method for `:dir "/ssh:host|NAME:user@host:/path"` (or
  ## `/NAME:user@host:/path`): after ssh logs in to host, `loginCmd` replaces the
  ## login shell (e.g. `qsub -I -q workq` -> an interactive job's shell on a
  ## compute node), and the interpreter is started in THAT shell, in the path.
  gRemoteMethods[name] = loginCmd
type CtlVerbProc* = proc(app: var App; args: seq[string]; body: string): string
var
  gCtlVerbs*: Table[string, CtlVerbProc]  ## extra `wkbenchless ctl` verbs (extensions register)
  gCtlVerbHelp*: Table[string, string]     ## verb -> one-line usage, for `wkbenchless ctl help`
proc registerCtlVerb*(name, help: string; handler: CtlVerbProc) =
  ## Extensions add control-socket verbs; wkbctrl dispatches unknown verbs here.
  ## `help` is surfaced by `wkbenchless ctl help` so agents can discover verbs at runtime.
  gCtlVerbs[name.toLowerAscii] = handler
  gCtlVerbHelp[name.toLowerAscii] = help
proc addHook*(name: string; h: Hook) =
  gHooks.mgetOrPut(name, @[]).add h
proc runHooks*(app: var App; name: string) =
  if gHooks.hasKey(name):
    for h in gHooks[name]: h(app)

proc addExecPath*(dir: string) =
  ## Config helper: add a directory to PATH for sessions/terminals (~ expanded).
  gExtraPaths.add dir

proc setupExecPath*() =
  ## Make the login shell's PATH (plus gExtraPaths) the process PATH, so
  ## sessions, terminals, and findExe locate the user's executables even when
  ## wkbenchless was launched from a GUI with a stripped-down environment.
  ## Called once at startup, after configure() so gExtraPaths is set, before any
  ## session or terminal spawns. Order: extra paths first (highest priority),
  ## then the login shell's PATH, then whatever we already inherited.
  var parts: seq[string]
  proc addDir(d: string) =
    let e = (if d.startsWith("~"): expandTilde(d) else: d)
    if e.len > 0 and e notin parts: parts.add e
  for p in gExtraPaths: addDir(p)
  if gLoadLoginPath and not defined(windows):   # (no login shell to ask there)
    let sh = getEnv("SHELL", "/bin/bash")
    try:
      let (outp, code) = runCmd(sh & " -lc 'printf %s \"$PATH\"'")
      if code == 0:
        for p in outp.strip.split(':'): addDir(p)
    except CatchableError: discard
  # PathSep, not ':' -- Windows separates with ';' and every C:\ path has a ':'.
  for p in getEnv("PATH").split(PathSep): addDir(p)
  if parts.len > 0: putEnv("PATH", parts.join($PathSep))

# -- themes: a base16 palette -> full editor + chrome theme ------------------
proc rgb*(hex: int): Color =
  ## 0xRRGGBB -> Color, so a config spells a palette the way base16 files do.
  color(uint8((hex shr 16) and 0xFF), uint8((hex shr 8) and 0xFF), uint8(hex and 0xFF))

proc nudged(c: Color; d: int): Color =
  ## Shift each channel toward the middle by `d` (for the src-block lift).
  proc n(v: int): uint8 = uint8(if v < 128: min(255, v + d) else: max(0, v - d))
  color(n(c.r.int), n(c.g.int), n(c.b.int))

proc base16Theme*(name: string; b: Base16): AppTheme =
  ## Derive a full theme from base16 slots using the standard styling guide:
  ## base00 bg .. base05 default fg; base08..0F the accent colors.
  result.name = name
  var t = default(Theme)
  for tc in low(TokenClass)..high(TokenClass): t.fg[tc] = b[0x5]   # default text
  t.fg[TokenClass.Keyword] = b[0xE]
  t.fg[TokenClass.Preprocessor] = b[0xE]
  t.fg[TokenClass.Directive] = b[0xC]
  t.fg[TokenClass.Comment] = b[0x3]
  t.fg[TokenClass.LongComment] = b[0x3]
  t.fg[TokenClass.MarkdownFence] = b[0x3]
  for tc in [TokenClass.StringLit, TokenClass.LongStringLit, TokenClass.CharLit,
             TokenClass.RawData, TokenClass.Backticks, TokenClass.Key]:
    t.fg[tc] = b[0xB]                                              # strings: green
  for tc in [TokenClass.DecNumber, TokenClass.BinNumber, TokenClass.HexNumber,
             TokenClass.OctNumber, TokenClass.FloatNumber, TokenClass.Value,
             TokenClass.Label, TokenClass.Reference]:
    t.fg[tc] = b[0x9]                                              # numbers: orange
  t.fg[TokenClass.EscapeSequence] = b[0xC]
  t.fg[TokenClass.RegularExpression] = b[0xC]
  t.fg[TokenClass.Link] = b[0xD]
  t.fg[TokenClass.Command] = b[0xD]     # function names / calls: blue
  t.fg[TokenClass.Rule] = b[0xA]
  for tc in [TokenClass.TagStart, TokenClass.TagStandalone, TokenClass.TagEnd,
             TokenClass.Assembler]:
    t.fg[tc] = b[0xA]
  t.fg[TokenClass.Green] = b[0xB]
  t.fg[TokenClass.Yellow] = b[0xA]
  t.fg[TokenClass.Red] = b[0x8]
  t.bg = b[0x0]
  t.selBg = b[0x2]
  t.bracketBg = b[0x3]
  t.cursorColor = b[0xD]
  t.lineNumColor = b[0x3]
  t.markerBg = b[0x2]
  t.scrollBarColor = b[0x2]
  t.scrollBarActiveColor = b[0x3]
  t.scrollTrackColor = b[0x1]
  t.activeLineBg = b[0x1]
  t.actionColor = b[0x2]
  t.closeColor = b[0xD]
  result.ed = t
  result.srcBlockBg = nudged(b[0x0], 8)
  # host chrome
  result.windowBg = b[0x0]; result.panelBg = b[0x0]; result.tabBarBg = b[0x1]
  result.statusBg = b[0x1]; result.statusFg = b[0x4]
  result.chipBg = b[0x1]; result.chipFg = b[0x5]
  result.chipActiveBg = b[0x2]; result.chipActiveFg = b[0xA]
  result.termFg = b[0x5]
  # On a light theme base03 (a pale grey) is too faint for dim text on the
  # near-white panel; use base04 so the scrollback/status hints stay readable.
  let light = b[0x0].r.int + b[0x0].g.int + b[0x0].b.int > 3 * 128
  result.dimFg = (if light: b[0x4] else: b[0x3])
  result.dividerColor = b[0x2]
  result.boxBg = b[0x1]; result.boxSelBg = b[0x2]; result.boxFg = b[0x5]
  result.closeBg = b[0x8]; result.closeFg = b[0x0]
  result.minBg = b[0xA]

proc registerTheme*(name: string; palette: Base16) =
  ## Register a base16 theme (the config surface). First registered = default.
  gThemes.add base16Theme(name, palette)
proc registerTheme*(t: AppTheme) = gThemes.add t   # a fully hand-tuned theme

proc applyTheme*(app: var App; idx: int) =
  ## Point every editor + the chrome at gThemes[idx].
  if idx < 0 or idx >= gThemes.len: return
  app.themeIdx = idx
  app.theme = gThemes[idx]
  let t = app.theme
  template paint(e: untyped) =
    e.theme = t.ed
    e.srcBlockBg = t.srcBlockBg
  paint(app.ed); paint(app.objects); paint(app.help)
  for b in app.buffers.mitems: paint(b.ed)
  app.msg = "theme: " & t.name

proc applyThemeByName*(app: var App; name: string) =
  for i in 0 ..< gThemes.len:
    if gThemes[i].name == name: applyTheme(app, i); return

proc defaultBase16*(): Base16 =
  ## A built-in dark palette (One-Dark-ish) so the app is never unstyled even
  ## if the config registers no theme. The config normally overrides this.
  [ rgb(0x15171b), rgb(0x20242d), rgb(0x2e3440), rgb(0x545b6b),
    rgb(0xa0a6b0), rgb(0xc8ccd4), rgb(0xe0e3e8), rgb(0xf0f2f5),
    rgb(0xe06c75), rgb(0xd19a66), rgb(0xe5c07b), rgb(0x98c379),
    rgb(0x56b6c2), rgb(0x61afef), rgb(0xc678dd), rgb(0xbe5046) ]

# -- persisted UI state (XDG config dir; e.g. ~/.config/wkbenchless/state.cfg) --
var gState*: Table[string, string]

proc stateDir*(): string = getConfigDir() / "wkbenchless"
proc statePath*(): string = stateDir() / "state.cfg"

proc loadState*() =
  gState.clear()
  let p = statePath()
  if fileExists(p):
    # Unreadable (a sandboxed run sees the file but may not open it): start
    # with defaults rather than die before the window opens.
    let text = try: readFile(p) except CatchableError: ""
    for line in text.splitLines():
      let eq = line.find('=')
      if eq > 0: gState[strutils.strip(line[0 ..< eq])] = strutils.strip(line[eq + 1 .. ^1])

proc setState*(key, val: string) =
  ## Remember a key and write the state file (created under the XDG config dir).
  gState[key] = val
  try:
    createDir(stateDir())
    var s = ""
    for k, v in gState: s.add k & " = " & v & "\n"
    writeFile(statePath(), s)
  except CatchableError as e:
    # In-memory state still holds the value for this session, but it will not
    # survive a restart -- say so instead of failing silently (a GUI has no
    # other channel here; stderr shows when run from a terminal).
    stderr.writeLine("wkbenchless: could not save state (" & e.msg & "): " &
      statePath())

proc sshControlPath*(): string =
  ## A per-user/host/port master socket shared by the interactive login and the
  ## marker sessions, so a password host is authenticated ONCE.
  ## (WKB_SSH_CONTROL_PATH overrides it: the tests point it at a fake master.)
  result = getEnv("WKB_SSH_CONTROL_PATH")
  if result.len == 0: result = getHomeDir() / ".ssh" / "wkb-cm-%C"

proc sshKeepAliveOpts(): seq[string] =
  ## On every master-carrying invocation: keep the connection honest across
  ## laptop sleep (server-alive probes), and fail a black-holed network in 15s
  ## instead of hanging the session for minutes.
  @["-o", "ServerAliveInterval=30", "-o", "ServerAliveCountMax=6",
    "-o", "ConnectTimeout=15"]

type SshHostState* = object
  ## Per-host reconnect bookkeeping, ONE clock shared by every session and ctl
  ## caller in this process: repeated ssh attempts on a dead host are exactly
  ## what a fail2ban-style daemon extends a ban for.
  fails*: int
  nextTry*: float             ## epoch seconds: no probe before this
  lastFail*: float
  blocked*: bool              ## pre-banner close seen: only an explicit login retries

var
  gSshRetry*: Table[string, SshHostState]
  gSshWatch*: HashSet[string] ## hosts with dead sessions: probe + auto-reattach
  gSshProbing*: Table[string, float]  ## host -> probe launch time (in flight)
  gProbeProcs: seq[Process]          ## probe shells still to be reaped
  gSshNextWatch: float        ## rate limit for the watch poll
  gSessionRefusal*: string    ## why the last remote getSession refused (ctl eval)
  gSshPersistLogin* = "yes"   ## ControlPersist for the explicit remote-login master

proc tmuxSessionName*(sessName: string; base: ReplSpec): string =
  ## "wkb-<session>-<interpreter>", tmux-safe (no ':' or '.'): the same name on
  ## every reconnect is what lets `new-session -A` find the running REPL.
  result = "wkb-"
  for c in sessName & "-" & (if base.argv.len > 0: extractFilename(base.argv[0]) else: "repl"):
    result.add(if c.isAlphaNumeric or c in {'-', '_'}: c else: '_')

proc remoteSpec(base: ReplSpec; host: string; dir = ""; meth = "";
                tmuxName = ""): ReplSpec =
  ## Wrap a REPL spec to run on `host` over ssh, so an org block executes on a
  ## remote machine and its output is captured the same way. `ssh -tt` forces a
  ## remote pty; the spec's env (PS1=, PYTHON_BASIC_REPL=1) is set remotely via
  ## `env`; ControlPath reuses an already-authenticated master (no password
  ## prompt). `dir` (if given) is the remote working directory (cd + exec).
  ## `meth` names a defineRemoteMethod login step (qsub -I ...) run first.
  result = base
  let ctrl = @["ssh", "-tt",
               "-o", "ControlPath=" & sshControlPath(),
               "-o", "ControlMaster=auto",
               "-o", "ControlPersist=" & gSshPersist] & sshKeepAliveOpts() & @[host]
  var remote: seq[string]
  if base.env.len > 0:
    remote.add "env"
    for (k, v) in base.env: remote.add k & "=" & v
  remote.add base.argv
  var cmd = "exec"
  for a in remote: cmd.add " " & quoteShell(a)
  if tmuxName.len > 0:
    # ssh runs tmux in control mode (one channel, a line protocol -- see the
    # adapter in wkbpty), creating the host session or reattaching to it. The
    # probe line says which, so a reattach skips the login and just re-primes.
    # Login + interpreter are typed into the pane, as on a TRAMP-style hop.
    # The pane starts a plain `sh -l` (login PATH, no .bashrc): an interactive
    # shell with line-editor add-ons (ble.sh) takes our burst of typed lines
    # for a paste and turns Enter into "insert newline", so nothing runs.
    result.tmuxName = tmuxName
    result.argv = ctrl & @["tmux has-session -t " & tmuxName & " 2>/dev/null" &
      " && echo WKBx\"\"TMUXOLD || echo WKBx\"\"TMUXNEW;" &
      " exec tmux -CC new-session -A -s " & tmuxName & " '/bin/sh -l'"]
    let hasMeth = meth.len > 0 and gRemoteMethods.hasKey(meth)
    result.launch = (if hasMeth: @["exec " & gRemoteMethods[meth]] else: @[]) &
                    @[(if dir.len > 0: "cd " & quoteShell(dir) & "; " else: "") & cmd]
    if hasMeth: result.launchTimeoutMs = gRemoteLaunchTimeout * 1000
  elif meth.len > 0 and gRemoteMethods.hasKey(meth):
    # Like TRAMP: an interactive login shell, then the method's login command
    # replaces it (waiting in a queue if need be), then the interpreter.
    result.argv = ctrl
    result.launch = @["exec " & gRemoteMethods[meth],
                      (if dir.len > 0: "cd " & quoteShell(dir) & "; " else: "") & cmd]
    result.launchTimeoutMs = gRemoteLaunchTimeout * 1000
  elif dir.len > 0:
    # ssh joins its arguments into ONE string for the remote shell, so pass the
    # command as one string (a `sh -c "..."` argv would lose its quoting).
    result.argv = ctrl & @["cd " & quoteShell(dir) & " && " & cmd]
  else:
    result.argv = ctrl & remote
  result.env = @[]           # applied remotely via `env` above, not locally
  # The interpreter can't read a temp file on this machine: stage each run's
  # code into ~/.wkbenchless-run on the host through the SAME channel the
  # interactive REPL is already using (writeBytesCode), relative to `dir` so
  # it lands wherever that REPL's cwd is. A second ssh connection used to copy
  # it there instead; some hosts (this cluster included) cap sessions per
  # connection, so that second channel got refused outright no matter how
  # many times the one channel it does allow logged back in -- the interactive
  # shell was already using the only slot the server would grant.
  let tag = "s" & $getCurrentProcessId() & "-" & $(epochTime() * 1000).int64
  let send = proc(pty: var Pty; code, nonce: string): tuple[path, marker: string] =
    if base.writeBytesCode == nil: return ("", "")
    let f = ".wkbenchless-run/" & tag & "-" & nonce & ".src"
    let marker = "WKBSTAGE" & nonce
    var bytes = newSeq[byte](code.len)
    for i in 0 ..< code.len: bytes[i] = byte(code[i])
    pty.feed(base.writeBytesCode(bytes, f, marker))
    (f, marker)
  # Runs use `stageSend` and wait for the marker frame by frame; `stage`, which
  # waits here, is only for a synchronous `runBlock`.
  result.stageSend = if base.writeBytesCode == nil: nil else: send
  result.stage = proc(pty: var Pty; code, nonce: string): string =
    let (f, marker) = send(pty, code, nonce)
    if f.len == 0: return ""
    if marker in pty.readUntil(marker, timeoutMs = 15_000, mirror = false): f else: ""

proc specFor*(base: ReplSpec; name: string; dir = ""): ReplSpec =
  ## The spec a session called `name` runs: "name@user@host" (optionally
  ## "|method") is remote over ssh, a plain name local.
  let at = name.find('@')
  if at < 0 or at == name.len - 1: return base
  let target = name[at + 1 .. ^1]
  let bar = target.find('|')
  let tn = if gRemoteTmux: tmuxSessionName(name[0 ..< at], base) else: ""
  if bar < 0: remoteSpec(base, target, dir, tmuxName = tn)
  else: remoteSpec(base, target[0 ..< bar], dir, target[bar + 1 .. ^1], tn)

proc sshMasterUp(host: string): bool    # fwd: the ssh reconnect machinery, below
proc sshRefusal*(host: string): string   # fwd

proc sessionHost*(name: string): string =
  ## The ssh host of a remote session name "name@user@host|method": the part
  ## after the first '@', without the "|method" login step (qsub -I ...),
  ## which is run on the host, not part of its address.
  result = name[name.find('@') + 1 .. ^1]
  let bar = result.find('|')
  if bar >= 0: result.setLen bar

proc getSession*(app: var App; lang, name: string; dir = ""): Session =
  ## A session named "name@host" runs on `host` over ssh (remote REPL, in `dir`
  ## if given); a plain name runs locally. `dir` is used only when creating.
  gSessionRefusal = ""
  let key = lang.toLowerAscii & "/" & name
  if app.sessions.hasKey(key) and app.sessions[key] != nil:
    if app.sessions[key].pty.alive or app.sessions[key].busy:
      return app.sessions[key]       # (a dead one with runs left fails them first)
    app.sessions.del(key)            # its REPL exited: start a fresh one
  if not gRepls.hasKey(lang.toLowerAscii): return nil
  if '@' in name:
    # No blind polling: without a live master, refuse fast and clearly
    # instead of opening a fresh ssh attempt on every eval / block run
    # (fail2ban-style daemons ban for exactly that). The watch loop probes
    # the host with exponential backoff and reattaches the sessions once a
    # master is up; M-x remote-login <host> does it right now.
    let host = sessionHost(name)
    if not sshMasterUp(host):
      gSessionRefusal = sshRefusal(host)
      app.msg = "remote: " & gSessionRefusal
      gSshWatch.incl host
      return nil
    gSshRetry.del host               # a working master clears the clock
  var spec = specFor(gRepls[lang.toLowerAscii], name, dir)
  if '@' notin name:
    # Local REPLs start where org-babel starts them: in `:dir` if given (relative
    # to the file), else the org file's own directory -- not wherever the editor
    # process happens to be (often "/"), which broke every relative data path.
    let base = if app.filePath.len > 0: app.filePath.parentDir else: getCurrentDir()
    spec.cwd = if dir.len == 0: base elif dir.isAbsolute: dir else: base / dir
  let s = startSession(spec)
  if s != nil:
    app.sessions[key] = s
    app.ranIn.del(key)            # a fresh REPL has none of the earlier blocks' state
  s

proc headerArgTokens*(app: App; lang: string): seq[string] =
  ## Default header args for `lang` from the buffer's `#+PROPERTY: header-args`
  ## lines (wkb-babel's propertyHeaderArgs).
  var lines: seq[string]
  for i in 0 ..< app.ed.getLineCount(): lines.add app.ed.getLineText(i)
  propertyHeaderArgs(lines, lang)

proc currentSession*(app: var App): Session =
  ## The session the bottom pane tracks as a live terminal, or nil.
  let key = app.curLang.toLowerAscii & "/" & app.curSession   # keys use lower-lang
  if app.sessions.hasKey(key): app.sessions[key] else: nil

# -- keychords -------------------------------------------------------------
proc keyName*(k: KeyCode): string =
  if k in {KeyA..KeyZ}: return $chr(ord('a') + (ord(k) - ord(KeyA)))
  if k in {Key0..Key9}: return $chr(ord('0') + (ord(k) - ord(Key0)))
  if k in {KeyF1..KeyF12}: return "F" & $(ord(k) - ord(KeyF1) + 1)
  case k
  of KeyEnter: "Enter"
  of KeySpace: "Space"
  of KeySlash: "/"
  of KeyMinus: "-"
  of KeyEqual: "="
  of KeyPlus: "+"
  of KeyComma: ","
  of KeyPeriod: "."
  else: ""

proc chordOf*(e: Event): string =
  if e.kind != KeyDownEvent: return ""
  let kn = keyName(e.key)
  if kn.len == 0: return ""
  if CtrlPressed in e.mods: result &= "C-"
  if AltPressed in e.mods: result &= "M-"
  if ShiftPressed in e.mods: result &= "S-"
  result &= kn

proc isPrefix*(chord: string): bool =
  for k in gKeymap.keys:
    if k.startsWith(chord & " "): return true

# -- buffers ---------------------------------------------------------------
from std/unicode import runeAt, toUTF8

func shortPath*(path, home: string): string =
  ## A file's location the way fish/nicy prompts show it: the home folder as
  ## `~`, every folder but the last cut to its first letter (keeping a leading
  ## dot), then the file name: `/home/me/Documents/OneDrive/Coding/wkbenchless/
  ## src/x.nim` -> `~/D/O/C/w/src/x.nim`. "" stays "".
  if path.len == 0: return ""
  var p = path.replace('\\', '/')
  var h = home.replace('\\', '/')
  if h.len > 1 and h.endsWith('/'): h.setLen(h.len - 1)
  var prefix = ""
  if h.len > 0 and (p == h or p.startsWith(h & "/")):
    prefix = "~"
    p = p[h.len .. ^1]
  let parts = p.split('/')
  var outParts: seq[string]
  for i, part in parts:
    if i == 0 and part.len == 0:
      outParts.add ""                       # the root of an absolute path
    elif part.len == 0:
      discard
    elif i >= parts.len - 2:                # the last folder and the file name
      outParts.add part
    elif part[0] == '.' and part.len > 1:
      outParts.add part[0 .. 1]
    else:
      outParts.add part.runeAt(0).toUTF8     # a whole first character (UTF-8)
  result = prefix & outParts.join("/")
  if prefix.len == 0 and result.len == 0: result = "/"

proc bufName*(b: BufferState): string =
  if b.filePath.len > 0: extractFilename(b.filePath) else: "*scratch*"

proc extToLangId(ext: string): string =
  case ext.toLowerAscii
  of ".nim", ".nims": "nim"
  of ".py", ".pyw": "python"
  of ".r": "r"
  of ".c", ".h": "c"
  of ".cpp", ".cxx", ".hpp": "cpp"
  of ".js": "javascript"
  else: ""

proc diskVersion*(path: string): DiskVersion =
  ## The file as it is on disk now, not read (no hash).
  if path.len == 0: return
  try:
    let info = getFileInfo(path)
    if info.kind in {pcFile, pcLinkToFile}:
      result = DiskVersion(path: path, mtime: info.lastWriteTime, size: info.size)
  except OSError: discard

proc sameVersion(a, b: DiskVersion): bool =
  a.path == b.path and a.mtime == b.mtime and a.size == b.size

proc loadWithVersion(ed: var SynEdit; path: string): DiskVersion =
  ## Load `path` into `ed`; returns the version read. Its time is taken before
  ## reading, so a write in between shows up as a change afterwards.
  result = diskVersion(path)
  result.hash = $secureHash(ed.loadFromFile(path))

type FileBackend* = object
  ## Files that need more than a read and a write, from a package (wkb-gvfs:
  ## cloud drives). Registered when the package's module is imported, not in its
  ## `extend`: the file on the command line opens before that runs.
  name*: string
  owns*: proc(path: string): bool            ## is this file ours? Asked often: be quick
  resolve*: proc(path: string): string       ## the path to open it under
  unsent*: proc(path: string): bool          ## a save is kept that is not in the file yet
  load*: proc(ed: var SynEdit; path: string): DiskVersion   ## raises if it cannot
  save*: proc(app: var App): string
    ## Write app.ed to app.filePath and set app.diskBase; returns what to tell
    ## the user. Raises IOError / OSError when nothing was kept.
  release*: proc(app: var App)
    ## The user reverts: drop what is unsent. Raises to stop the revert.
  ## Following changes made elsewhere is the backend's own work, on the "tick"
  ## hook; app.redraw = true shows them.

var gFileBackends: seq[FileBackend]

proc registerFileBackend*(b: FileBackend) = gFileBackends.add b

proc findBackend(path: string; b: var FileBackend): bool =
  for x in gFileBackends:
    if x.owns(path): b = x; return true

proc hasBackend(path: string): bool =
  var b: FileBackend
  findBackend(path, b)

proc hasUnsent*(path: string): bool =
  ## Does a backend keep a save of `path` that is not in the file yet?
  var b: FileBackend
  findBackend(path, b) and b.unsent(path)

proc resolvePath*(path: string): string =
  var b: FileBackend
  if findBackend(path, b): b.resolve(path) else: path

var gSubcommands: Table[string, proc(args: seq[string]): int]

proc registerSubcommand*(name: string; run: proc(args: seq[string]): int) =
  ## `wkbenchless <name> <args>` runs this and exits, with no window: for a
  ## package's helper processes. At import, like registerFileBackend.
  gSubcommands[name] = run

proc runSubcommand*(params: seq[string]; code: var int): bool =
  if params.len == 0 or params[0] notin gSubcommands: return false
  code = gSubcommands[params[0]](params[1 .. ^1])
  true

proc loadVersion(ed: var SynEdit; path: string): DiskVersion =
  var b: FileBackend
  if findBackend(path, b): b.load(ed, path) else: loadWithVersion(ed, path)

proc loadActive*(app: var App) =
  ## (Re)load the active buffer from app.filePath. Raises if it cannot be read.
  app.diskBase = loadVersion(app.ed, app.filePath)

proc writeActive(app: var App): string =
  ## Write the active buffer to its file and note the version; returns what to
  ## tell the user. Raises IOError / OSError when it could not be written.
  app.pendingOverwrite = DiskVersion()
  var b: FileBackend
  if findBackend(app.filePath, b): return b.save(app)
  app.ed.saveToFile(app.filePath); app.ed.markSaved()
  app.diskBase = diskVersion(app.filePath)
  app.diskBase.hash = $secureHash(app.ed.fullText())
  "saved"

proc changedOnDisk(app: var App; now: var DiskVersion): bool =
  ## Is the active file on disk another version than the buffer's text comes
  ## from? Any difference counts, not only a later time: sync clients and git
  ## put files back with old ones. A file whose time moved but whose bytes did
  ## not (a cloud drive stamping an upload) is no change.
  now = diskVersion(app.filePath)
  if now.path.len == 0: return false            # no such file (or a *view*)
  if app.diskBase.path != app.filePath:         # not loaded through here
    app.diskBase = now
    return false
  if sameVersion(now, app.diskBase): return false
  if sameVersion(now, app.diskWarned): return true     # known: do not read it again
  if app.diskBase.hash.len > 0:
    try:
      if $secureHash(readFile(app.filePath)) == app.diskBase.hash:
        now.hash = app.diskBase.hash
        app.diskBase = now
        return false
    except CatchableError: discard
  true

proc syncActive*(app: var App) =
  ## Write the live active editor back into its buffer slot.
  if app.curBuf >= 0 and app.curBuf < app.buffers.len:
    app.buffers[app.curBuf] =
      BufferState(ed: app.ed, filePath: app.filePath, docLang: app.docLang,
                  diskBase: app.diskBase)

var gLastRevertCheck: float = 0.0        ## epochTime of last autoRevert poll
var gRevertEvery = 0.7                   ## seconds between polls (longer on slow drives)

proc activate(app: var App; idx: int) =
  let b = app.buffers[idx]
  app.ed = b.ed
  app.filePath = b.filePath
  app.docLang = b.docLang
  app.curBuf = idx
  app.diskBase = b.diskBase               # what THIS text comes from: a change made
                                          # while the tab was hidden still shows
  gLastRevertCheck = 0.0                  # look now

proc switchToBuffer*(app: var App; idx: int) =
  if idx < 0 or idx >= app.buffers.len or idx == app.curBuf: return
  app.syncActive()
  app.activate(idx)
  app.msg = "buffer: " & bufName(app.buffers[idx])

proc nextBuffer*(app: var App) =
  ## Cycle one buffer to the right (wraps) -- the toolbar's ▶, which reaches
  ## tabs overflowed off the tab line.
  if app.buffers.len < 2: app.msg = "no other buffers"; return
  switchToBuffer(app, (app.curBuf + 1) mod app.buffers.len)

proc prevBuffer*(app: var App) =
  ## Cycle one buffer to the left (wraps) -- the toolbar's ◀.
  if app.buffers.len < 2: app.msg = "no other buffers"; return
  switchToBuffer(app, (app.curBuf - 1 + app.buffers.len) mod app.buffers.len)

proc autoRevertActive*(app: var App): bool =
  ## Poll the active file; if it changed on disk since we last
  ## loaded/saved it AND the buffer has no unsaved edits, reload it in place
  ## (cursor preserved). Never clobbers unsaved edits — a modified buffer just
  ## gets a one-shot status message. Throttled so it costs nothing per frame.
  ## This is what keeps the buffer in sync when an external tool (an agent, a
  ## formatter, git) rewrites the file underneath the editor. Returns true if it
  ## changed anything visible (reloaded or set a status message), so the caller
  ## can redraw.
  if app.filePath.len == 0 or hasBackend(app.filePath): return false
  let start = epochTime()
  if start - gLastRevertCheck < gRevertEvery: return false
  var disk: DiskVersion
  let changed = changedOnDisk(app, disk)
  gLastRevertCheck = epochTime()
  # On a slow (network) drive the check itself blocks the editor: do it less
  # often there, so it never takes more than about a twentieth of the time.
  gRevertEvery = clamp(20 * (gLastRevertCheck - start), 0.7, 30.0)
  if not changed: return false
  if app.ed.changed:                     # unsaved edits — do not clobber
    if sameVersion(disk, app.diskWarned): return false   # said so already
    app.diskWarned = disk                # (diskBase stays: a save must still ask)
    app.msg = extractFilename(app.filePath) &
              " changed on disk (buffer modified — not reverted)"
    return true
  let pos = app.ed.cursor
  try: app.loadActive()
  except CatchableError:
    app.msg = "auto-revert: cannot read " & extractFilename(app.filePath); return true
  app.ed.markSaved()
  app.ed.gotoPos(min(pos, app.ed.len))
  takeSnapshot(app)                       # an external edit (agent/formatter/git) is a
                                          # moment worth remembering -> into file history
  app.msg = "reverted " & extractFilename(app.filePath) & " (disk changed)"
  result = true

proc recentFilesPath(): string = getCacheDir() / "wkbenchless" / "recent"

proc loadRecentFiles*(): seq[string] =
  try:
    for line in lines(recentFilesPath()):
      let p = strutils.strip(line)
      if p.len > 0 and (hasBackend(p) or fileExists(p)): result.add p   # do not ask a slow drive
  except CatchableError: discard

proc noteRecentFile*(path: string) =
  if path.len == 0: return
  let abs = try: absolutePath(path) except CatchableError: path
  var recent = loadRecentFiles()
  recent.insert(abs, 0)
  var seen: seq[string]
  for p in recent:
    if p notin seen: seen.add p
    if seen.len >= 30: break
  try:
    createDir(recentFilesPath().parentDir)
    writeFile(recentFilesPath(), seen.join("\n"))
  except CatchableError: discard

proc applyOrgStartup*(app: var App)   # fwd decl: honours #+STARTUP: on open

proc openFile*(app: var App; path: string) =
  let path = resolvePath(path)
  noteRecentFile(path)
  for i, b in app.buffers:
    if b.filePath == path: switchToBuffer(app, i); return   # already open
  var ed = createSynEdit(app.font)
  when defined(wkbMatter): wkbmatter.install(ed)
  ed.theme = app.ed.theme      # inherit the active theme so new buffers match
  ed.srcBlockBg = app.ed.srcBlockBg   # (kept apart from it: else the default's dark band)
  ed.bigFont = app.bigFont
  ed.headingFonts = app.headingFonts
  ed.setEmphasisFonts(app.ed.boldFont, app.ed.italicFont,
                      app.ed.boldItalicFont, app.ed.captionFont)
  ed.theme.fg[TokenClass.Link] = color(96, 160, 255)
  let ext = splitFile(path).ext
  ed.lang = fileExtToLanguage(ext)
  ed.showLineNumbers = ed.lang != langOrg   # on for code/prose; off for org
                                            # notebooks (toggle with C-c n)
  var base: DiskVersion
  let unsent = hasUnsent(path)
  try: base = loadVersion(ed, path)
  except CatchableError:
    app.msg = "could not open " & path; return
  if ed.lang in {langOrg, langMarkdown}:
    ed.setRenderFlag(rfInlineImages)          # [[file:x.bmp]] / ![](x.bmp) inline
    ed.imageBaseDir = parentDir(path)         # resolve relative image paths here
    ed.imageDefaultWidth = gInlineImageWidth  # 0 = native size
  if ed.lang in {langOrg, langMarkdown}:
    ed.foldAllPending = true
  app.syncActive()
  app.buffers.add BufferState(ed: ed, filePath: path, docLang: extToLangId(ext),
                              diskBase: base)
  app.activate(app.buffers.high)
  loadHistory(app)                             # snapshots + cross-session undo
  applyOrgStartup(app)                         # #+STARTUP: latexpreview / inlineimages
  app.msg = "opened " & extractFilename(path) &
            (if unsent: " -- your last save, not sent yet" else: "")

proc showInfoBuffer*(app: var App; name, text: string) =
  ## Show TEXT in a reusable, non-file info buffer named `*<name>*` (e.g.
  ## `*cite-context*`) -- always visible (unlike the src-edit-only side panes),
  ## org-fontified, and marked saved so a reload never writes it to disk.
  let tag = "*" & name & "*"
  var found = -1
  for i, b in app.buffers:
    if b.filePath == tag: found = i; break
  if found >= 0:
    switchToBuffer(app, found)
  else:
    var ed = createSynEdit(app.font)
    when defined(wkbMatter): wkbmatter.install(ed)
    ed.theme = app.ed.theme
    ed.srcBlockBg = app.ed.srcBlockBg
    ed.showLineNumbers = false
    ed.bigFont = app.bigFont
    ed.headingFonts = app.headingFonts
    ed.setEmphasisFonts(app.ed.boldFont, app.ed.italicFont,
                        app.ed.boldItalicFont, app.ed.captionFont)
    ed.lang = langOrg
    app.syncActive()
    app.buffers.add BufferState(ed: ed, filePath: tag, docLang: "")
    app.activate(app.buffers.high)
  app.ed.setText(text)
  app.ed.markSaved()                      # never dirty -> never saved on reload

# -- palette entries (commands / buffers / files) --------------------------
proc orgOutline*(app: App): seq[tuple[line: int; label: string]] =
  ## Navigable landmarks of the current org buffer: section headings, named /
  ## captioned src blocks, and figure / table captions. `line` is 0-based.
  var pendingName, pendingCaption = ""
  var pendingLine = -1
  let n = app.ed.getLineCount
  for i in 0 ..< n:
    let raw = app.ed.getLineText(i)
    let s = strutils.strip(raw)
    let low = s.toLowerAscii
    if s.len > 0 and s[0] == '*':
      var lvl = 0
      while lvl < s.len and s[lvl] == '*': inc lvl
      if lvl == s.len or s[lvl] == ' ':        # `*+ ` headline, not a *bold* line
        let title = strutils.strip(s[lvl .. ^1])
        result.add (i, repeat("  ", max(0, lvl - 1)) & "* " & title)
        pendingName = ""; pendingCaption = ""; pendingLine = -1
    elif low.startsWith("#+name:"):
      pendingName = strutils.strip(s["#+name:".len .. ^1])
      pendingLine = i
    elif low.startsWith("#+caption:"):
      pendingCaption = strutils.strip(s["#+caption:".len .. ^1])
      pendingLine = i
    elif low.startsWith("#+begin_src"):
      let parts = s.splitWhitespace()
      let lang = if parts.len >= 2: parts[1] else: ""
      let name = if pendingName.len > 0: pendingName
                 elif pendingCaption.len > 0: pendingCaption else: "(unnamed)"
      let jump = if pendingLine >= 0: pendingLine else: i
      result.add (jump, "  src[" & lang & "] " & name)
      pendingName = ""; pendingCaption = ""; pendingLine = -1
    elif low.startsWith("#+begin_") or low.startsWith("[[file:") or
         low.startsWith("#+results:"):
      if pendingCaption.len > 0:
        result.add ((if pendingLine >= 0: pendingLine else: i),
                    "  caption: " & pendingCaption)
      pendingName = ""; pendingCaption = ""; pendingLine = -1
    elif s.len == 0:
      pendingName = ""; pendingCaption = ""; pendingLine = -1

proc matchScore*(hay, needle: string): int =
  ## Rank a candidate against the (already lowercased) query: lower is better.
  ## Exact < prefix < word-boundary substring < plain substring; earlier hits
  ## rank above later ones. Assumes `needle` is non-empty and occurs in `hay`.
  let h = hay.toLowerAscii
  if h == needle: return 0
  if h.startsWith(needle): return 1
  let idx = h.find(needle)
  if idx < 0: return 100000
  if h[idx - 1] in {' ', '-', '_', '.', '/'}: return 100 + idx
  return 1000 + idx

proc paletteEntries*(app: App): seq[tuple[id, label: string]] =
  let q = app.paletteQuery.toLowerAscii
  case app.paletteMode
  of pmCommands:
    # Match the command NAME as well as its description, and show the name -- so
    # typing e.g. "cite" finds `cite-context` even when its label doesn't contain
    # that word. Rank so the best match is first (the selector starts at the top,
    # so a search never needs scrolling to reach the obvious hit).
    # Export targets' own commands are not listed: `export` is their one entry
    # (Enter opens the targets, like a folder), and it also matches whatever a
    # target matches -- typing "pdf" offers `export`.
    var targetCmds: seq[string]
    var exportHit = false
    for t in gExportTargets:
      targetCmds.add t.cmd
      if q.len > 0 and (q in t.cmd.toLowerAscii or q in t.id.toLowerAscii or
                        q in t.label.toLowerAscii): exportHit = true
    var scored: seq[tuple[score: int; id, label: string]]
    for name, c in gCommands:
      if name in targetCmds: continue
      let nlow = name.toLowerAscii
      if q.len == 0 or q in nlow or q in c.label.toLowerAscii:
        let sc = if q.len == 0: 0
                 elif q in nlow: matchScore(name, q)
                 else: 100000 + matchScore(c.label, q)   # label-only hits rank last
        scored.add (sc, name, name & "  —  " & c.label)
      elif name == "export" and exportHit:
        scored.add (50000, name, name & "  —  " & c.label)
    scored.sort(proc(a, b: (int, string, string)): int =
      result = cmp(a[0], b[0])
      if result == 0: result = cmp(a[1], b[1]))          # stable: then by name
    for s in scored: result.add (s.id, s.label)
  of pmBuffers:
    for i, b in app.buffers:
      let nm = bufName(b)
      if q.len == 0 or q in nm.toLowerAscii:
        let dirty = if b.ed.changed: " [+]" else: ""
        result.add ($i, nm & dirty & (if i == app.curBuf: "  (current)" else: ""))
  of pmFiles, pmSaveAs:
    let filter = app.paletteMode == pmFiles
    let filtering = filter and q.len > 0
    # "../" only while browsing: once the user types a filter it would sit on
    # top and take the selection (Backspace to an empty query brings it back).
    if not filtering: result.add ("..", "../")
    var dirs, files: seq[tuple[id, label: string]]
    for kind, path in walkDir(app.paletteDir):
      let nm = extractFilename(path)
      if nm.startsWith("."): continue
      if filtering and q notin nm.toLowerAscii: continue
      if kind == pcDir: dirs.add (path, nm & "/")
      else: files.add (path, nm)
    if filtering:
      # one list, best match first (exact < prefix < word start < substring)
      var all = dirs & files
      all.sort(proc(a, b: (string, string)): int =
        result = cmp(matchScore(extractFilename(a[0]), q),
                     matchScore(extractFilename(b[0]), q))
        if result == 0: result = cmp(a[1], b[1]))
      result.add all
    else:
      dirs.sort(proc(a, b: (string, string)): int = cmp(a[1], b[1]))
      files.sort(proc(a, b: (string, string)): int = cmp(a[1], b[1]))
      result.add dirs; result.add files
  of pmThemes:
    for i in 0 ..< gThemes.len:
      let nm = gThemes[i].name
      if q.len == 0 or q in nm.toLowerAscii:
        result.add ($i, nm & (if i == app.themeIdx: "  (current)" else: ""))
  of pmHistory:
    # Snapshots newest first: id = index into app.snaps. The label shows the
    # age and the line delta vs the current buffer, so a scan of the list
    # already tells you where the text grew or shrank.
    let curLines = app.ed.getLineCount()
    for i in countdown(app.snaps.high, 0):
      let s = app.snaps[i]
      let lab = relTime(s.t)
      if q.len == 0 or q in lab.toLowerAscii:
        let dl = s.text.splitLines().len - curLines
        result.add ($i, lab & "  " & $s.text.splitLines().len & " lines" &
          (if dl != 0: "  (" & (if dl > 0: "+" else: "") & $dl & ")" else: "") &
          (if app.histPreview == i: "  [previewing -- Enter again to restore]" else: ""))
  of pmOrg:
    for (line, label) in orgOutline(app):
      if q.len == 0 or q in label.toLowerAscii:
        result.add ($line, label)
  of pmRecent:
    for p in loadRecentFiles():
      let nm = extractFilename(p)
      if q.len == 0 or q in p.toLowerAscii:
        result.add (p, nm & "    " & p.parentDir)
  of pmPrompt:
    # Free text, optionally with candidates (remote-login's hosts): matching
    # candidates first, best match on top, then the typed text itself, so a new
    # address is still one Down + Enter away (or just Enter when nothing matches).
    if gPromptChoices.len == 0: return
    var scored: seq[tuple[score: int; id, label: string]]
    for c in gPromptChoices:
      if q.len == 0 or q in c.label.toLowerAscii:
        scored.add ((if q.len == 0: 0 else: matchScore(c.label, q)), c.id, c.label)
    scored.sort(proc(a, b: (int, string, string)): int = cmp(a[0], b[0]))
    for x in scored: result.add (x.id, x.label)
    let typed = app.paletteQuery.strip
    var known = false
    for c in gPromptChoices:
      if c.id == typed: known = true
    if typed.len > 0 and not known:
      result.add (typed, typed & "    (as typed)")
  of pmPicker:
    if gActivePicker in gPickers and gPickers[gActivePicker].entries != nil:
      for e in gPickers[gActivePicker].entries(app):
        if q.len == 0 or q in e.label.toLowerAscii: result.add e
  of pmExport:
    # registered export targets (docx, notebook-html, ...): id -> command.
    # No match -> still show the list (the query is not a filter here), so the
    # palette works like a menu.
    for t in gExportTargets:
      result.add (t.id, t.label)

# -- objects / help panes --------------------------------------------------
proc cursorByte*(app: App): int =
  ## The cursor's byte offset in its line, to index `getLineText` with
  ## (`currentCol` counts graphemes, and is the column a vertical move aims
  ## for, not necessarily where the cursor is).
  app.ed.cursor - app.ed.lineStart(app.ed.currentLine)

proc isWordChar(c: char): bool = c in {'a'..'z', 'A'..'Z', '0'..'9', '_', '.'}

proc wordAtCursor*(app: App): string =
  let line = app.ed.getLineText(app.ed.currentLine)
  if line.len == 0: return ""
  var a = min(app.cursorByte, line.len - 1)
  if not isWordChar(line[a]) and a > 0: dec a   # cursor just past a word
  if not isWordChar(line[a]): return ""
  var s = a
  while s > 0 and isWordChar(line[s - 1]): dec s
  var e = a
  while e + 1 < line.len and isWordChar(line[e + 1]): inc e
  line[s .. e]

proc cleanOverstrike(s: string): string =
  ## R's Rd2txt renders bold/underline as "X\bX" / "_\bX"; drop the first glyph
  ## and the backspace, keeping what follows.
  var i = 0
  while i < s.len:
    if i + 1 < s.len and s[i + 1] == '\b': i += 2
    else: result.add s[i]; inc i

var gQuietQueries: seq[tuple[job: RunJob; apply: proc(app: var App; output: string)]]
  ## objects / help queries on a remote session: queued as quiet runs, so a
  ## slow host never holds the editor; `pollJobs` applies each as it finishes.

proc quietQuery(app: var App; s: Session; code: string;
                apply: proc(app: var App; output: string)) =
  for q in gQuietQueries:                 # one at a time per session
    if s.job == q.job or s.queue.anyIt(it == q.job): return
  gQuietQueries.add (s.submit(code, quiet = true), apply)

proc isRemote(s: Session): bool = s.spec.stage != nil or s.spec.stageSend != nil

proc refreshObjects*(app: var App) =
  ## Fill the Objects pane with the objects of the current language's
  ## session (by default R's `default` session): names, classes, sizes.
  let lang = (if app.curLang.len > 0: app.curLang else: "r").toLowerAscii
  if not gObjectsQuery.hasKey(lang):
    app.objects.setText("(no objects query for " & lang & ")"); return
  let s = getSession(app, lang, (if app.curSession.len > 0: app.curSession else: "default"))
  if s == nil: app.objects.setText("(no session)"); return
  if s.busy or s.phase != spReady:   # a synchronous query would eat the job's
                                      # output, or hit a REPL still logging in
    app.objects.setText("Objects [" & lang & "/" & app.curSession & "]\n(session busy)")
    return
  let title = "Objects [" & lang & "/" & app.curSession & "]\n"
  if s.isRemote:
    quietQuery(app, s, gObjectsQuery[lang], proc(a: var App; outp: string) =
      a.objects.setText(title & (if strutils.strip(outp).len > 0: outp else: "(none)")))
    return
  let outp = s.runBlock(gObjectsQuery[lang], quiet = true)   # keep off the terminal
  app.objects.setText(title & (if strutils.strip(outp).len > 0: outp else: "(none)"))

proc showHelp*(app: var App) =
  ## Look up the word at the cursor in the session's own help (R's `?`,
  ## Python's `help()`, ...) and show it in the Help pane.
  let w = wordAtCursor(app)
  if w.len == 0: app.msg = "no word at cursor"; return
  let lang = (if app.curLang.len > 0: app.curLang else: "r").toLowerAscii
  if not gHelpQuery.hasKey(lang):
    app.help.setText("(no help query for " & lang & ")"); return
  let s = getSession(app, lang, (if app.curSession.len > 0: app.curSession else: "default"))
  if s == nil: app.help.setText("(no session)"); return
  if s.busy or s.phase != spReady:
    app.help.setText("Help: " & w & "\n\n(session busy -- try again when the run finishes)"); return
  if s.isRemote:
    app.help.setText("Help: " & w & "\n\n(asking the host...)")
    quietQuery(app, s, gHelpQuery[lang].replace("{word}", w), proc(a: var App; outp: string) =
      a.help.setText("Help: " & w & "\n\n" & cleanOverstrike(outp)))
    app.msg = "help: " & w
    return
  let outp = cleanOverstrike(s.runBlock(gHelpQuery[lang].replace("{word}", w), quiet = true))
  app.help.setText("Help: " & w & "\n\n" & outp)
  app.msg = "help: " & w

# -- completion popup -------------------------------------------------------
# Filled by a package (wkb-lsp: completion as you type); the popup, its keys and
# accepting an item live here so any provider can use them.
proc completionAccept*(app: var App) =
  app.completionActive = false
  if app.completionSel < 0 or app.completionSel >= app.completionItems.len: return
  let label = app.completionItems[app.completionSel]
  for _ in 0 ..< app.completionPrefix.len: app.ed.backspace(false)
  app.ed.insertText(label)
  app.msg = "inserted " & label

proc setGhostText*(app: var App; text: string) =
  ## Set (or clear, with "") the ghost-text inline completion a completion
  ## provider (a package) offers at the cursor.
  app.ed.ghostText = text

proc ghostAccept*(app: var App) =
  ## Insert the ghost text (inline completion) at the cursor.
  if app.ed.ghostText.len == 0: (app.msg = "no ghost text"; return)
  let t = app.ed.ghostText
  app.ed.ghostText = ""
  app.ed.insertText(t)
  app.msg = "completion accepted"

proc ghostDismiss*(app: var App) =
  ## Hide the grey inline completion (ghost text) without inserting it.
  app.ed.ghostText = ""

# -- built-in commands -----------------------------------------------------

proc codeComplete(code: string): bool =
  ## True when `code` is a complete statement to send: balanced (), [], {}
  ## outside string literals / `# comments`, AND the last code line does not end
  ## with a continuation operator (a trailing pipe / `+` / `,` / `<-` / …).
  ## Used to gather a multi-line expression for run-line, RStudio-style.
  var stack: seq[char]
  var inStr = '\0'
  var tail = ""                                  # last few non-space code chars
  var i = 0
  while i < code.len:
    let c = code[i]
    if inStr != '\0':
      if c == '\\' and i + 1 < code.len: inc i   # skip escaped char
      elif c == inStr: inStr = '\0'
    else:
      case c
      of '"', '\'', '`': inStr = c               # ` = R backtick-quoted name
      of '#':                                     # comment: skip to end of line,
        while i < code.len and code[i] != '\n': inc i   # not the whole buffer
        continue
      of '(', '[', '{': stack.add c
      of ')', ']', '}':
        if stack.len == 0: return false
        let open = stack.pop()
        let expect = case c
          of ')': '('
          of ']': '['
          else: '{'
        if open != expect: return false
      else: discard
      if c notin {' ', '\t', '\n', '\r'}:        # remember the tail for the op check
        tail.add c
        if tail.len > 4: tail = tail[^4 .. ^1]
    inc i
  if inStr != '\0' or stack.len != 0: return false
  # A trailing continuation operator means the expression isn't finished yet.
  for op in ["%>%", "|>", "%in%", "<<-", "->>", "<-", "->", "&&", "||"]:
    if tail.endsWith(op): return false
  if tail.len > 0 and tail[^1] in {'+', '-', '*', '/', '^', '&', '|', ',', '~', '='}:
    return false
  true

# Defined later in this module; forward-declared so runLine can resolve the
# enclosing src block's language and :session.
proc findBlockAt(app: App; cur: int): tuple[b, e: int; header: string]
proc headerLangSession(app: App; header: string): (string, string)

proc runTarget*(app: var App): tuple[lang, session: string; stopAt: int; ok: bool] =
  ## Where Ctrl+Enter sends, and how far a multi-line statement may be gathered:
  ##   0. editing a block on its own (C-e / src-edit) -> the block's language
  ##      and session: the edit buffer is a plain file, so rule 2 would send
  ##      it to the language's `default` session instead;
  ##   1. inside a `#+begin_src <lang> :session` block / Rmd chunk -> that block's
  ##      language and session (gathering bounded to the block body);
  ##   2. otherwise a plain file whose own language has a registered REPL
  ##      (`.R` -> r, `.py` -> python, …) -> that language's default session;
  ##   3. otherwise the current live session, if any.
  ## `ok` is false when none apply (e.g. prose with no session).
  result.stopAt = app.ed.getLineCount()
  if app.editMode != emNone and gRepls.hasKey(app.editLang):          # 0.
    return (app.editLang, (if app.editSession.len > 0: app.editSession else: "default"),
            app.ed.getLineCount(), true)
  let blk = findBlockAt(app, app.ed.currentLine)
  if blk.b >= 0:                                   # 1. in a src block
    let (l, s) = headerLangSession(app, blk.header)
    if l.len > 0 and gRepls.hasKey(l.toLowerAscii):
      return (l.toLowerAscii, s, blk.e, true)      # stop at #+end_src / closing fence
  if app.docLang.len > 0 and gRepls.hasKey(app.docLang.toLowerAscii):
    return (app.docLang.toLowerAscii, "default", app.ed.getLineCount(), true)  # 2.
  if currentSession(app) != nil and gRepls.hasKey(app.curLang.toLowerAscii):
    return (app.curLang, app.curSession, app.ed.getLineCount(), true)          # 3.
  result.ok = false

proc submitEval*(app: var App; lang, name, code: string): int   # fwd: async queue, below

proc runLine*(app: var App) =
  ## Ctrl+Enter: send the current statement to the session for the language in
  ## context -- the enclosing src block's `:session`, else the file's own
  ## language (if it has a registered REPL), else the current session -- then
  ## advance to the next non-blank code line. A multi-line expression (unbalanced
  ## delimiters, or a trailing continuation operator like `%>%` / `+`) is
  ## gathered across lines until complete, bounded to the block body.
  let (lang, session, stopAt, ok) = runTarget(app)
  if not ok:
    app.msg = "Ctrl-Enter: no REPL in context -- open a code file or a src block"
    return
  var last = app.ed.currentLine
  var code = app.ed.getLineText(last)
  while not codeComplete(code) and last + 1 < stopAt:
    inc last
    code.add "\n"
    code.add app.ed.getLineText(last)
  if strutils.strip(code).len > 0:
    app.curLang = lang; app.curSession = session    # make this the current tab
    let id = submitEval(app, lang, session, code)   # queued: never blocks the editor
    if id == 0:
      app.msg = "could not start " & lang & " session"
      return
    app.msg = "sent line to " & lang & "/" & session & " (job " & $id & ")"
  # Advance to the next non-blank line so repeated C-Enter flows through the code
  # (bounded by stopAt, so inside a block we stop at #+end_src / the closing fence).
  var nxt = last + 1
  while nxt < stopAt and strutils.strip(app.ed.getLineText(nxt)).len == 0:
    inc nxt
  if nxt < stopAt:
    app.ed.gotoLine(nxt + 1, 0)       # gotoLine is 1-based
  elif last + 1 < app.ed.getLineCount():
    app.ed.gotoLine(last + 2, 0)      # only blanks left: just step down one

proc saveCmd*(app: var App) =
  ## Save the buffer to its file. A buffer with no file asks for a path
  ## (as save-as does). If the file changed on disk since it was loaded, the
  ## first save only says so; save again to overwrite it.
  if app.filePath.len > 1 and app.filePath[0] == '*' and app.filePath[^1] == '*' and
     not hasBackend(app.filePath):      # (a view a backend owns saves its own way: *agenda*)
    app.msg = app.filePath & " is a view, not a file: nothing to save"
    return
  if hasBackend(app.filePath):
    var told: string
    try: told = app.writeActive()
    except CatchableError as ex:
      app.msg = "NOT saved: " & ex.msg; return
    app.syncActive()
    takeSnapshot(app)
    app.msg = told
    app.runHooks("after-save")
  elif app.filePath.len > 0:
    var disk: DiskVersion
    if changedOnDisk(app, disk) and
       not (sameVersion(disk, app.pendingOverwrite) and
            app.pendingOverwriteAt == app.ed.editStamp()):
      app.pendingOverwrite = disk
      app.pendingOverwriteAt = app.ed.editStamp()
      app.msg = "NOT saved: " & extractFilename(app.filePath) &
                " changed on disk -- save again to overwrite it, diff-buffer to compare"
      return
    discard app.writeActive()              # our own save must not trigger a revert
    app.syncActive()                       # write the cleared dirty flag back into the
                                           # buffer snapshot the tab bar reads, else the
                                           # '*' lingers until the next buffer switch
    persistUndo(app)                       # buffer == file: the undo sidecar is valid
    takeSnapshot(app)                      # a save is a moment worth remembering
    app.msg = "saved"
    app.runHooks("after-save")
  else: app.msg = "no file (pass a path on the command line)"

proc quitCmd*(app: var App) =
  ## Quit the editor. With unsaved buffers it names them and asks you to
  ## quit again to discard them.
  app.syncActive()
  if not app.pendingQuit:
    var dirty: seq[string]
    for b in app.buffers:
      if b.ed.changed: dirty.add bufName(b)
    if dirty.len > 0:
      app.pendingQuit = true
      app.msg = "unsaved: " & dirty.join(", ") & " -- quit again to discard, or save first"
      return
  app.running = false

proc zoomIn*(app: var App) =
  ## Make the editor font one point larger (up to 48).
  app.fontSize = min(48, app.fontSize + 1); app.msg = "font " & $app.fontSize
proc zoomOut*(app: var App) =
  ## Make the editor font one point smaller (down to 8).
  app.fontSize = max(8, app.fontSize - 1); app.msg = "font " & $app.fontSize
proc zoomReset*(app: var App) =
  ## Set the editor font back to its default size.
  app.fontSize = 15; app.msg = "font " & $app.fontSize

proc openPalette(app: var App; mode: PaletteMode) =
  app.paletteMode = mode
  app.paletteActive = true
  app.paletteQuery = ""
  app.paletteSel = 0
  gPromptChoices = @[]       # a prompt that wants candidates sets them after this
  if mode == pmCommands and gLastCommand.len > 0:   # reopen on the last-used item
    let entries = paletteEntries(app)
    for i, e in entries:
      if e.id == gLastCommand: app.paletteSel = i; break

proc paletteCmd*(app: var App) =
  ## Open the command palette (M-x): type to filter the commands, Enter
  ## runs the highlighted one, C-h shows its help.
  openPalette(app, pmCommands)

proc saveBufferAs*(app: var App; path: string) =
  ## Save the buffer to PATH (becoming the buffer's file), for `save-as`.
  var p = expandTilde(path)
  if not isAbsolute(p): p = getCurrentDir() / p
  if app.filePath.len > 0 and p == absolutePath(app.filePath):
    saveCmd(app); return                   # a plain save, with its check
  let was = app.filePath
  try:
    app.filePath = p
    var told: string
    try: told = app.writeActive()
    except CatchableError: app.filePath = was; raise
    app.syncActive()                       # cleared dirty flag -> tab-bar snapshot
    app.runHooks("after-save")
    app.msg = "saved as " & extractFilename(p) & (if told != "saved": ": " & told else: "")
  except CatchableError as ex:
    app.msg = "save failed: " & ex.msg

proc saveAsCmd*(app: var App) =
  ## Prompt (file palette) for a target path, prefilled with the current name.
  openPalette(app, pmSaveAs)
  app.paletteDir = if app.filePath.len > 0: parentDir(app.filePath) else: getCurrentDir()
  app.paletteQuery = if app.filePath.len > 0: extractFilename(app.filePath) else: ""

proc orgNavCmd*(app: var App) =
  ## Jump within this org file: a palette of its headings, named src
  ## blocks and figure/table captions, filtered as you type.
  if app.editMode != emNone: app.msg = "exit src-edit first (C-c e)"; return
  openPalette(app, pmOrg)

proc openRecentCmd*(app: var App) =
  ## Open a file you had open recently: a palette of the last 30.
  if app.editMode != emNone: app.msg = "exit src-edit first (C-c e)"; return
  if loadRecentFiles().len == 0: app.msg = "no recent files"; return
  openPalette(app, pmRecent)

proc themeCmd*(app: var App) =
  ## Pick a colour theme from a palette (base16 and sixteen themes); it is
  ## remembered across restarts.
  if gThemes.len == 0: app.msg = "no themes registered (see wkbconfig)"; return
  openPalette(app, pmThemes)
  app.paletteSel = app.themeIdx        # reopen on the currently-active theme

proc listBuffers*(app: var App) =
  ## Switch to another open buffer, picked from a palette.
  if app.editMode != emNone: app.msg = "exit src-edit first (C-c e)"; return
  app.syncActive()                       # reflect the live active buffer
  openPalette(app, pmBuffers)

proc openFileCmd*(app: var App) =
  ## Open a file, browsing from the current file's folder: type to filter,
  ## Enter on a folder goes into it, Backspace on an empty filter goes up.
  if app.editMode != emNone: app.msg = "exit src-edit first (C-c e)"; return
  app.paletteDir = if app.filePath.len > 0: parentDir(app.filePath) else: getCurrentDir()
  openPalette(app, pmFiles)

# -- find / replace --------------------------------------------------------
# A tiny backtracking regex engine for the find panel's ".*" toggle: the
# everyday subset (literals, '.', '*', '+', '?', '[...]' classes, '^', '$',
# '|', '(...)', '\' escapes incl. \d \w \s). std/re would add a PCRE link-time
# dependency the dep-free mingw cross-build can't afford. Matching is
# continuation-passing: every node consumes input, then hands the rest of the
# pattern (as a closure) the new position, so alternation and repetition
# backtrack naturally.
type
  RxKind = enum rxChar, rxClass, rxAny, rxBol, rxEol, rxRep, rxAlt, rxGroup
  RxNode = ref object
    kind: RxKind
    ch: char                 ## rxChar
    neg: bool                ## rxClass: negate the set
    cs: array[32, uint8]     ## rxClass: 256-bit membership bitmap
    kid: RxNode              ## rxRep / rxGroup body
    alts: seq[RxNode]        ## rxAlt: one chain per option
    next: RxNode             ## concatenation: the rest of the pattern
    minR, maxR: int          ## rxRep counts (maxR < 0 = unbounded)

proc rxInSet(n: RxNode; c: char): bool =
  result = (n.cs[c.uint8 shr 3] and (1'u8 shl (c.uint8 and 7))) != 0
  if n.neg: result = not result

proc rxMatch(n: RxNode; s: string; pos: int; ic: bool;
             k: proc(p: int): bool): bool =
  if n == nil: return k(pos)
  case n.kind
  of rxChar:
    if pos < s.len and (s[pos] == n.ch or
        ic and toLowerAscii(s[pos]) == toLowerAscii(n.ch)):
      return rxMatch(n.next, s, pos + 1, ic, k)
  of rxAny:
    if pos < s.len and s[pos] != '\n':   # PCRE: '.' never crosses lines
      return rxMatch(n.next, s, pos + 1, ic, k)
  of rxClass:
    if pos < s.len and (rxInSet(n, s[pos]) or
        ic and (rxInSet(n, toLowerAscii(s[pos])) or rxInSet(n, toUpperAscii(s[pos])))):
      return rxMatch(n.next, s, pos + 1, ic, k)
  of rxBol:
    if pos == 0 or s[pos - 1] == '\n': return rxMatch(n.next, s, pos, ic, k)
  of rxEol:
    if pos == s.len or s[pos] == '\n': return rxMatch(n.next, s, pos, ic, k)
  of rxGroup:
    return rxMatch(n.kid, s, pos, ic,
                   proc(p: int): bool = rxMatch(n.next, s, p, ic, k))
  of rxAlt:
    for opt in n.alts:
      if rxMatch(opt, s, pos, ic,
                 proc(p: int): bool = rxMatch(n.next, s, p, ic, k)):
        return true
  of rxRep:
    proc rep(p, count: int): bool =
      if n.maxR < 0 or count < n.maxR:
        if rxMatch(n.kid, s, p, ic, proc(p2: int): bool =
            if p2 > p: rep(p2, count + 1) else: false):
          return true
      if count >= n.minR: return rxMatch(n.next, s, p, ic, k)
      false
    return rep(pos, 0)
  false

proc rxBit(n: RxNode; c: char) =
  n.cs[c.uint8 shr 3] = n.cs[c.uint8 shr 3] or (1'u8 shl (c.uint8 and 7))

proc rxParse(pattern: string): RxNode =
  ## Compile `pattern` into a match chain; raises ValueError on bad syntax.
  var i = 0
  proc parseAlt(): RxNode
  proc parseAtom(): RxNode =
    result = nil
    if i >= pattern.len: return
    template classNode(): untyped = RxNode(kind: rxClass)
    let c = pattern[i]
    case c
    of '(':
      inc i
      let body = parseAlt()
      if i < pattern.len and pattern[i] == ')': inc i
      else: raise newException(ValueError, "unclosed (")
      result = RxNode(kind: rxGroup, kid: body)
    of '[':
      inc i
      result = classNode()
      if i < pattern.len and pattern[i] == '^': result.neg = true; inc i
      var first = true
      while i < pattern.len and (pattern[i] != ']' or first):
        first = false
        var a = pattern[i]; inc i
        if a == '\\' and i < pattern.len: a = pattern[i]; inc i
        if i + 1 < pattern.len and pattern[i] == '-' and pattern[i + 1] != ']':
          inc i
          var b = pattern[i]; inc i
          if b == '\\' and i < pattern.len: b = pattern[i]; inc i
          if b < a: raise newException(ValueError, "bad class range")
          for ch in a .. b: rxBit(result, ch)
        else:
          rxBit(result, a)
      if i < pattern.len: inc i
      else: raise newException(ValueError, "unclosed [")
    of '.':
      inc i; result = RxNode(kind: rxAny)
    of '^':
      inc i; result = RxNode(kind: rxBol)
    of '$':
      inc i; result = RxNode(kind: rxEol)
    of '\\':
      inc i
      if i >= pattern.len: raise newException(ValueError, "dangling \\")
      let e = pattern[i]; inc i
      case e
      of 'd':
        result = classNode()
        for ch in '0' .. '9': rxBit(result, ch)
      of 'w':
        result = classNode()
        for ch in {'a' .. 'z', 'A' .. 'Z', '0' .. '9', '_'}: rxBit(result, ch)
      of 's':
        result = classNode()
        for ch in {' ', '\t', '\n', '\r', '\f', '\v'}: rxBit(result, ch)
      else:
        result = RxNode(kind: rxChar, ch: e)   # \., \\, \( ... : the literal
    of '*', '+', '?':
      raise newException(ValueError, "nothing to repeat")
    else:
      inc i; result = RxNode(kind: rxChar, ch: c)
    if result != nil and i < pattern.len:
      case pattern[i]
      of '*': inc i; result = RxNode(kind: rxRep, kid: result, minR: 0, maxR: -1)
      of '+': inc i; result = RxNode(kind: rxRep, kid: result, minR: 1, maxR: -1)
      of '?': inc i; result = RxNode(kind: rxRep, kid: result, minR: 0, maxR: 1)
      else: discard
  proc parseConcat(): RxNode =
    var head, tail: RxNode
    while i < pattern.len and pattern[i] notin {'|', ')'}:
      let atom = parseAtom()
      if atom == nil: break
      if head == nil: head = atom
      else: tail.next = atom
      tail = atom
    head
  proc parseAlt(): RxNode =
    var opts = @[parseConcat()]
    while i < pattern.len and pattern[i] == '|':
      inc i
      opts.add parseConcat()
    if opts.len == 1: opts[0]
    else: RxNode(kind: rxAlt, alts: opts)
  result = parseAlt()
  if i < pattern.len: raise newException(ValueError, "unbalanced )")

proc rxSearch*(pattern, s: string; ic: bool): seq[tuple[a, e: int]] =
  ## Every non-overlapping match of `pattern` in `s`, as [start, end) pairs.
  ## Zero-width matches are reported (so "^$" finds empty lines) but the
  ## caller skips marking them.
  let re = rxParse(pattern)
  var start = 0
  while start <= s.len:
    var fin = -1
    if rxMatch(re, s, start, ic, proc(p: int): bool = fin = p; true):
      result.add (start, max(fin, start))
      start = if fin > start: fin else: start + 1
    else:
      inc start

proc isWordBounded*(s: string; a, e: int): bool =
  ## True when [a, e) has no word character glued to either end.
  proc wordy(c: char): bool =
    c in {'a' .. 'z', 'A' .. 'Z', '0' .. '9', '_'}
  (a == 0 or not s[a - 1].wordy) and (e >= s.len or not s[e].wordy)

proc recomputeMatches*(app: var App) =
  ## Rescan the buffer for the current needle -- plain or regex, honoring the
  ## case ("Aa") and whole-word ("ab") toggles -- refresh the highlight
  ## markers, and pick the match nearest the cursor as current.
  app.searchMatches.setLen 0
  app.searchMatchEnds.setLen 0
  app.ed.clearMarkers()
  if app.searchQuery.len == 0:
    app.searchIdx = -1
    return
  let hay = app.ed.fullText
  var badRx = false
  if app.searchRegex:
    try:
      for (a, e) in rxSearch(app.searchQuery, hay, not app.searchCase):
        if app.searchWord and not isWordBounded(hay, a, e): continue
        app.searchMatches.add a
        app.searchMatchEnds.add e
        if e > a: app.ed.addMarker(a, e - 1, app.theme.ed.selBg)
    except ValueError:
      badRx = true
  else:
    let needle = if app.searchCase: app.searchQuery else: app.searchQuery.toLowerAscii
    let hayL = if app.searchCase: hay else: hay.toLowerAscii
    var start = 0
    while true:
      let p = hayL.find(needle, start)
      if p < 0: break
      let e = p + needle.len
      start = e
      if app.searchWord and not isWordBounded(hay, p, e): continue
      app.searchMatches.add p
      app.searchMatchEnds.add e
      app.ed.addMarker(p, e - 1, app.theme.ed.selBg)
  if app.searchMatches.len == 0:
    app.searchIdx = -1
    if badRx: app.msg = "bad regex"
    return
  let cur = app.ed.cursor
  app.searchIdx = 0
  for i, p in app.searchMatches:
    if p >= cur: app.searchIdx = i; break
    app.searchIdx = i

proc gotoCurrentMatch*(app: var App) =
  if app.searchIdx < 0 or app.searchIdx >= app.searchMatches.len: return
  app.ed.gotoPos(app.searchMatches[app.searchIdx])
  app.msg = $(app.searchIdx + 1) & " of " & $app.searchMatches.len

proc searchNext*(app: var App) =
  if app.searchMatches.len == 0: app.msg = "no matches"; return
  app.searchIdx = (app.searchIdx + 1) mod app.searchMatches.len
  app.gotoCurrentMatch()

proc searchPrev*(app: var App) =
  if app.searchMatches.len == 0: app.msg = "no matches"; return
  app.searchIdx = (app.searchIdx - 1 + app.searchMatches.len) mod app.searchMatches.len
  app.gotoCurrentMatch()

proc endSearch*(app: var App) =
  app.searchActive = false
  app.ed.clearMarkers()
  # remember the queries for the panel's Up/Down history browsing
  if app.searchQuery.len > 0 and
      (app.searchHistory.len == 0 or app.searchQuery != app.searchHistory[0]):
    app.searchHistory.insert app.searchQuery
  if app.searchReplace.len > 0 and
      (app.replaceHistory.len == 0 or app.searchReplace != app.replaceHistory[0]):
    app.replaceHistory.insert app.searchReplace
  app.searchHistIdx = -1; app.replaceHistIdx = -1

proc browseSearchHistory*(app: var App; up: bool) =
  ## Up/Down in a panel field walks that field's past queries (newest first);
  ## stepping back below the newest restores what was being typed.
  let isQuery = app.searchField == sfQuery
  let hist = if isQuery: app.searchHistory else: app.replaceHistory
  var idx = if isQuery: app.searchHistIdx else: app.replaceHistIdx
  if hist.len == 0: return
  var txt: string
  if up:
    if idx < 0:
      if isQuery: app.searchDraft = app.searchQuery else: app.replaceDraft = app.searchReplace
      idx = 0
    elif idx < hist.high: inc idx
    txt = hist[idx]
  else:
    if idx >= 0: dec idx
    txt = if idx < 0: (if isQuery: app.searchDraft else: app.replaceDraft)
          else: hist[idx]
  if isQuery:
    app.searchHistIdx = idx
    app.searchQuery = txt
    recomputeMatches(app); gotoCurrentMatch(app)
  else:
    app.replaceHistIdx = idx
    app.searchReplace = txt

proc openFind*(app: var App) =
  ## Find in the buffer: opens the find bar at the bottom. Enter goes to
  ## the next match, Shift-Enter the previous; the toggles at its left set
  ## case, regex and whole-word matching.
  if app.editMode != emNone: app.msg = "exit src-edit first (C-c e)"; return
  app.searchActive = true
  app.searchMode = smFind
  app.searchField = sfQuery
  app.searchQuery = ""
  app.searchReplace = ""
  app.searchIdx = -1
  app.searchMatches.setLen 0
  app.searchHistIdx = -1; app.replaceHistIdx = -1
  app.ed.clearMarkers()

proc openReplace*(app: var App) =
  ## Find and replace in the buffer: the find bar with a replace field.
  ## Replace changes the current match; Replace All every match (one undo).
  openFind(app)
  app.searchMode = smReplace

proc replaceCurrent*(app: var App) =
  ## Replace the current match, then rescan (offsets shift) and advance.
  if app.searchIdx < 0 or app.searchIdx >= app.searchMatches.len:
    app.msg = "no match"; return
  let p = app.searchMatches[app.searchIdx]
  if app.searchMatchEnds[app.searchIdx] > p:       # zero-width regex match: insert only
    app.ed.selectRange(p, app.searchMatchEnds[app.searchIdx] - 1)
    app.ed.deleteSelection()
  app.ed.gotoPos(p)
  app.ed.insertText(app.searchReplace)
  app.ed.markChanged()
  app.recomputeMatches()
  app.gotoCurrentMatch()

proc replaceAll*(app: var App) =
  ## Replace every match in one pass, last to first so the earlier offsets
  ## stay valid. (Rescanning after each edit looped forever whenever the
  ## replacement itself contained the needle, e.g. "a" -> "aa".)
  if app.searchQuery.len == 0: return
  app.recomputeMatches()
  let starts = app.searchMatches
  let ends = app.searchMatchEnds
  if starts.len == 0: app.msg = "no matches"; return
  for k in countdown(starts.high, 0):
    if ends[k] > starts[k]:
      app.ed.selectRange(starts[k], ends[k] - 1)
      app.ed.deleteSelection()
    app.ed.gotoPos(starts[k])
    app.ed.insertText(app.searchReplace)
  app.ed.markChanged()
  app.msg = "replaced " & $starts.len
  app.endSearch()

proc searchFieldAdd*(app: var App; text: string) =
  ## Typed or pasted text goes to whichever panel field is active -- both
  ## rows are always shown, so the field decides, not how the panel opened.
  if app.searchField == sfReplace:
    app.searchReplace.add text
  else:
    app.searchQuery.add text
    recomputeMatches(app); gotoCurrentMatch(app)

proc searchFieldBackspace*(app: var App) =
  ## Delete the last character (whole UTF-8 sequence) of the active field.
  proc dropLast(s: var string) =
    var n = s.len
    while n > 0 and (s[n - 1].ord and 0xC0) == 0x80: dec n   # continuation bytes
    s.setLen max(n - 1, 0)
  if app.searchField == sfReplace:
    app.searchReplace.dropLast()
  elif app.searchQuery.len > 0:
    app.searchQuery.dropLast()
    recomputeMatches(app); gotoCurrentMatch(app)

proc findAllMatches*(app: var App) =
  ## The find panel's [Find All]: every match is already marker-highlighted
  ## live; land on the first and report the total (the editor has no
  ## multi-selection to grab them all at once like Sublime does).
  if app.searchMatches.len == 0:
    app.msg = "no matches"
    return
  app.searchIdx = 0
  app.ed.gotoPos(app.searchMatches[0])
  app.msg = $app.searchMatches.len & " matches"

proc orgLinkAt(line: string; col: int): string =
  ## The TARGET of the [[TARGET]] / [[TARGET][DESC]] link under `col`, or "".
  var i = 0
  while i < line.len - 1:
    if line[i] == '[' and line[i + 1] == '[':
      let start = i
      var j = i + 2
      while j < line.len - 1 and not (line[j] == ']' and line[j + 1] == ']'): inc j
      if j < line.len - 1:
        let endB = j + 1
        if col >= start and col <= endB:
          let inner = line[start + 2 ..< j]
          let sep = inner.find("][")
          return if sep >= 0: inner[0 ..< sep] else: inner
        i = endB + 1
        continue
    inc i

proc lineStartOffset(app: App; line: int): int =
  ## Buffer offset of the first char of `line` (0-based) via a single scan.
  let txt = app.ed.fullText
  var off = 0
  var n = 0
  while off < txt.len and n < line:
    if txt[off] == '\L': inc n
    inc off
  off

proc blockStartLineAtCursor(app: App): int =
  ## Line index of the #+begin_src / Rmd ```{r} that opens the block the cursor
  ## sits in, -1.
  let cur = app.ed.currentLine
  var i = cur.int     # an int, not currentLine's Natural: the walk ends at -1
  while i >= 0:
    let low = strutils.strip(app.ed.getLineText(i)).toLowerAscii
    if low.startsWith("#+begin_src"): return i
    if low.startsWith("```{r"): return i
    if low.startsWith("#+end_src") and i < cur: return -1
    if low.startsWith("```") and i < cur: return -1   # a plain ``` above: not in a chunk
    dec i
  -1

proc toggleFold*(app: var App) =
  ## Fold or unfold the src block (org) or chunk (Rmd) at the cursor.
  if app.ed.lang notin {langOrg, langMarkdown}:
    app.msg = "folding is for org / Rmd files"; return
  let line = blockStartLineAtCursor(app)
  if line < 0: app.msg = "not on a src block"; return
  let off = lineStartOffset(app, line)
  app.ed.toggleFold(off)
  app.msg = if app.ed.isFolded(off): "folded" else: "unfolded"

proc scrollRight*(app: var App) =
  ## Scroll the view right, for lines wider than the window (tables).
  app.ed.hScroll = min(app.ed.hScroll + 8, 400)
proc scrollLeft*(app: var App) =
  ## Scroll the view left.
  app.ed.hScroll = max(app.ed.hScroll - 8, 0)

proc foldAllSrc*(app: var App) =
  ## Fold every src block (org) or chunk (Rmd) in the buffer to its header line.
  if app.ed.lang in {langOrg, langMarkdown}: app.ed.foldAllBlocks(); app.msg = "all blocks folded"
proc unfoldAllSrc*(app: var App) =
  ## Unfold every folded block in the buffer.
  if app.ed.lang in {langOrg, langMarkdown}: app.ed.unfoldAll(); app.msg = "all blocks unfolded"

proc linkAtCursor*(app: App): string =
  ## The org link target under the cursor, or "" (for plain-click activation).
  orgLinkAt(app.ed.getLineText(app.ed.currentLine), app.cursorByte)

const editableExts = [".org", ".md", ".markdown", ".txt", ".text", ".nim", ".nims",
  ".py", ".pyw", ".r", ".jl", ".el", ".lisp", ".c", ".h", ".cpp", ".hpp", ".cc",
  ".js", ".ts", ".json", ".yaml", ".yml", ".toml", ".cfg", ".conf", ".ini", ".sh",
  ".bash", ".zsh", ".tex", ".bib", ".csv", ".tsv", ".html", ".css", ".xml", ".rs",
  ".go", ".lua", ".vim", ".sql", ".rmd", ".qmd", ".log"]

proc openExternally(target: string) =
  when defined(windows):
    discard execShellCmd("start \"\" " & quoteShell(target))
  else:
    let opener = when defined(macosx): "open" else: "xdg-open"
    discard execShellCmd(opener & " " & quoteShell(target) & " &")

proc openLink*(app: var App) =
  ## Follow the org link at the cursor. A file link to a text/source file opens
  ## IN wkbenchless (like org-open-at-point in Emacs); a URL, mailto, or a
  ## non-text file (pdf, image, ...) hands off to the system opener. `file:` is
  ## optional -- a bare relative/absolute path is treated as a file link too.
  let target = orgLinkAt(app.ed.getLineText(app.ed.currentLine), app.cursorByte)
  if target.len == 0: app.msg = "no link at cursor"; return

  # URLs and mailto go straight to the system handler.
  if target.find("://") >= 0 or target.startsWith("mailto:"):
    openExternally(target); app.msg = "opening " & target; return

  var t = target
  if t.startsWith("file:"): t = t[5 .. ^1]
  # an org `::anchor` selects a line number or a heading within the file
  var anchor = ""
  let ai = t.find("::")
  if ai >= 0: (anchor = t[ai + 2 .. ^1]; t = t[0 ..< ai])
  t = expandTilde(t)
  if not isAbsolute(t) and app.filePath.len > 0:
    t = parentDir(app.filePath) / t      # resolve relative to the current file

  if not fileExists(t):
    app.msg = "link target not found: " & t; return
  if t.splitFile.ext.toLowerAscii in editableExts:
    openFile(app, t)                     # open in the editor
    if anchor.len > 0:
      try: app.ed.gotoLine(parseInt(anchor.strip(chars = {'*', ' '})), 0)   # 1-based, like the anchor
      except ValueError: discard         # (heading anchors: jump left to future work)
    app.msg = "opened " & extractFilename(t)
  else:
    openExternally(t); app.msg = "opening " & extractFilename(t)

# -- CriticMarkup (tracked changes), cf. org-tracked-docx --------------------
proc stripAuthorTag(s: string): string =
  ## Tracked-change tokens carry a leading [Author] tag ({++[Elman, Jeremy]
  ## text++}, as org_tracked writes them); the tag is provenance, not prose,
  ## so it never survives into the kept text.
  if s.len > 0 and s[0] == '[':
    let e = s.find(']')
    if e > 0: return s[e + 1 .. ^1]
  s

proc applyCriticMarkup*(text: string; accept: bool; keepComments = false): string =
  ## Resolve every CriticMarkup token. accept: keep insertions & the NEW side of
  ## a substitution, drop deletions. reject: the opposite. Comments are dropped
  ## unless `keepComments` (the editor's accept/reject-all keeps them: in the
  ## coauthor workflow the comments ARE the open issues); a highlight always
  ## keeps its text (only the wrapper goes).
  ## A leading [Author] tag is stripped from whichever side is kept.
  ##   {++ins++}  {--del--}  {~~old~>new~~}  {>>comment<<}  {==highlight==}
  result = newStringOfCap(text.len)
  var i = 0
  proc closeOf(o, c: char): int =
    ## Index of the '}' ending `<o><o> ... <c><c>}` starting at i, or -1.
    var q = i + 3
    while q + 2 < text.len:
      if text[q] == c and text[q+1] == c and text[q+2] == '}': return q + 2
      inc q
    -1
  while i < text.len:
    if i + 4 < text.len and text[i] == '{':
      let a = text[i+1]; let b = text[i+2]
      if a == b and a in {'+', '-', '=', '~'}:
        let e = closeOf(a, a)
        if e >= 0:
          let inner = text[i+3 ..< e-2]
          case a
          of '+': (if accept: result.add stripAuthorTag(inner))
          of '-': (if not accept: result.add stripAuthorTag(inner))
          of '=': result.add inner
          of '~':
            let arrow = inner.find("~>")
            if arrow >= 0:
              result.add (if accept: stripAuthorTag(inner[arrow+2 .. ^1])
                          else: stripAuthorTag(inner[0 ..< arrow]))
            else: result.add inner
          else: discard
          i = e + 1; continue
      elif a == '>' and b == '>':          # {>>comment<<} -- asymmetric close
        let e = closeOf('<', '<')
        if e >= 0:
          if keepComments: result.add text[i .. e]
          i = e + 1; continue              # else drop the comment entirely
    result.add text[i]; inc i

proc collectLatexHeader(app: App): string =
  ## Extra preamble from the buffer's `#+LATEX_HEADER:` lines (org convention),
  ## so user macros / packages are available to previews.
  for i in 0 ..< app.ed.getLineCount():
    let s = strutils.strip(app.ed.getLineText(i))
    if s.toLowerAscii.startsWith("#+latex_header:"):
      result.add strutils.strip(s[s.find(':') + 1 .. ^1]) & "\n"

proc renderLatexFragment(inner, header, outPng: string): bool =
  ## Compile one display-math fragment to `outPng` via latex -> dvipng (black on
  ## white). Returns false if the toolchain is missing or compilation fails.
  let tmp = getTempDir() / "wkbenchless-ltx"
  try: createDir(tmp) except CatchableError: return false
  let tex = tmp / "frag.tex"
  writeFile(tex,
    "\\documentclass[12pt]{article}\n" &
    "\\usepackage{amsmath,amssymb,amsfonts}\n" & header &
    "\\pagestyle{empty}\n\\begin{document}\n\\[\n" & inner &
    "\n\\]\n\\end{document}\n")
  let (_, c1) = runCmd("latex -interaction=nonstopmode -halt-on-error " &
                          quoteShell(tex), workingDir = tmp)
  if c1 != 0: return false
  let (_, c2) = runCmd("dvipng -q -T tight -D " & $gLatexDpi &
                          " -bg White -o " & quoteShell(outPng) & " " &
                          quoteShell(tmp / "frag.dvi"), workingDir = tmp)
  result = c2 == 0 and fileExists(outPng)

proc enableLatexPreview(app: var App): bool =
  ## Turn on LaTeX previews and render every whole-line display-math fragment
  ## ($$..$$, \[..\], \(..\), $..$) to a cached PNG. Returns false (and leaves
  ## the flag off) when the toolchain is missing.
  ##
  ## The `#+LATEX_HEADER:` preamble is often written for the export, not for
  ## `latex` + `article` (a beamer theme, fontspec fonts for lualatex), and then
  ## breaks every fragment. So a fragment that fails with it is retried without
  ## it; if that works, the rest of the document is rendered without it too.
  if findExe("latex").len == 0 or findExe("dvipng").len == 0:
    app.msg = "latex preview needs `latex` and `dvipng` on PATH"; return false
  app.ed.setRenderFlag(rfLatexPreview, true)
  var header = collectLatexHeader(app)
  var headerDropped = false
  try: createDir(getCacheDir() / "wkbenchless" / "ltximg") except CatchableError: discard
  var made, failed = 0
  var off = 0
  while off < app.ed.len:
    var inner = ""
    var blockEnd = -1
    if latexDisplayMathAt(app.ed, off, inner, blockEnd):
      let outPng = ltxCachePath(inner)
      if not fileExists(outPng):
        if renderLatexFragment(inner, header, outPng): inc made
        elif header.len > 0 and renderLatexFragment(inner, "", outPng):
          header = ""; headerDropped = true; inc made
        else: inc failed
      off = blockEnd
    else:
      while off < app.ed.len and app.ed[off] != '\L': inc off
      if off < app.ed.len: inc off
  app.msg = "latex preview on (" & $made & " rendered" &
            (if failed > 0: ", " & $failed & " failed" else: "") &
            (if headerDropped: "; #+LATEX_HEADER skipped: it does not compile " &
               "with latex -- move export-only lines to #+LATEX_HEADER_EXTRA" else: "") & ")"
  true

proc latexPreview*(app: var App) =
  ## Toggle inline LaTeX previews (org-latex-preview style); the source returns
  ## while the cursor is on a line, or when toggled off.
  if rfLatexPreview in app.ed.flags:
    app.ed.setRenderFlag(rfLatexPreview, false); app.msg = "latex preview off"
  else:
    discard enableLatexPreview(app)

proc applyOrgStartup*(app: var App) =
  ## Honour Emacs `#+STARTUP:` toggles when a document is opened:
  ## `inlineimages` / `noinlineimages` and `latexpreview` (rendered on open,
  ## like org-startup-with-latex-preview). Unknown tokens are ignored.
  var toks: seq[string]
  for i in 0 ..< app.ed.getLineCount():
    let s = strutils.strip(app.ed.getLineText(i)).toLowerAscii
    if s.startsWith("#+startup:"):
      for t in strutils.splitWhitespace(s["#+startup:".len .. ^1]): toks.add t
  if "noinlineimages" in toks: app.ed.setRenderFlag(rfInlineImages, false)
  elif "inlineimages" in toks: app.ed.setRenderFlag(rfInlineImages, true)
  if "latexpreview" in toks: discard enableLatexPreview(app)

proc isChunkStart(line: string): bool =
  ## True if `line` opens a runnable chunk: org #+begin_src or an Rmd ```{r} fence.
  let low = line.strip.toLowerAscii
  low.startsWith("#+begin_src") or low.startsWith("```{r")

# Defined later in this module; forward-declared so isLandmark can test fences.
proc rmdChunkOpen(line: string): bool
proc rmdChunkClose(line: string): bool

proc isLandmark(line: string; star, hash: bool): tuple[hit: bool; label: string] =
  ## True if `line` starts a navigable unit: a section heading, a runnable
  ## chunk, or a CriticMarkup comment. One scanner backs the unified ▼/▲
  ## toolbar pair and its commands, so all three kinds interleave in true
  ## document order (a comment between two headings is not skipped over).
  ## `star` = detect org `*` headings; `hash` = markdown `#` headings.
  let s = strutils.strip(line)
  if s.len == 0: return (false, "")
  if star and s[0] == '*':
    var lvl = 0
    while lvl < s.len and s[lvl] == '*': inc lvl
    if lvl == s.len or s[lvl] == ' ':    # stars then a space: a heading, not *bold*
      return (true, "section: " & strutils.strip(s[lvl .. ^1]))
  if hash and s[0] == '#':
    var lvl = 0
    while lvl < s.len and s[lvl] == '#': inc lvl
    if lvl == s.len or s[lvl] == ' ':    # ATX heading; #+begin_src has no space after #
      return (true, "section: " & strutils.strip(s[lvl .. ^1]))
  let low = s.toLowerAscii
  if low.startsWith("#+begin_src") or rmdChunkOpen(low):
    return (true, "src block")
  if "{>>" in s:
    return (true, "comment")
  (false, "")

proc jumpLandmark*(app: var App; forward: bool) =
  ## Core of next/prev-landmark: jump to the nearest landmark strictly
  ## after (or before) the cursor. Landmark = section heading / src chunk /
  ## CriticMarkup comment; works in both org and Rmd/markdown files.
  ## Plain-text buffers (e.g. the scratch file) get BOTH heading syntaxes;
  ## code files get neither, so an R `# comment` is never mistaken for one.
  ## Lines INSIDE a chunk body are skipped (they are code, not structure):
  ## a `# comment` or a `*` bullet inside an R block must not stop the scan.
  ## Chunk fences are tracked in one forward pass, so the skip is correct in
  ## both directions (a backward walk cannot see the opening fence).
  let star = app.ed.lang in {langOrg, langNone}
  let hash = app.ed.lang in {langMarkdown, langNone}
  let n = app.ed.getLineCount()
  var marks: seq[tuple[line: int; label: string]]
  var inChunk = false            # set on #+begin_src / ```{...}, cleared on the closer
  for i in 0 ..< n:
    let raw = strutils.strip(app.ed.getLineText(i))
    let low = raw.toLowerAscii
    let opens = low.startsWith("#+begin_src") or rmdChunkOpen(low)
    if opens: inChunk = true
    elif inChunk and (low.startsWith("#+end_src") or rmdChunkClose(low)):
      inChunk = false
    if not inChunk or opens:
      let (hit, label) = isLandmark(raw, star, hash)
      if hit: marks.add (i, label)
  # pick the first mark strictly after (or before) the cursor
  let cur = app.ed.currentLine
  if forward:
    for m in marks:
      if m.line > cur:
        app.ed.gotoLine(m.line + 1, 0); app.msg = "next " & m.label; return  # gotoLine is 1-based
  else:
    for m in reversed(marks):
      if m.line < cur:
        app.ed.gotoLine(m.line + 1, 0); app.msg = "previous " & m.label; return
  app.msg = if forward: "no next section / block / comment" else: "no previous section / block / comment"

proc nextLandmark*(app: var App) =
  ## Go to the next landmark after the cursor: a heading, a src block or
  ## a CriticMarkup comment (org and Rmd).
  jumpLandmark(app, forward = true)
proc prevLandmark*(app: var App) =
  ## Go to the previous landmark before the cursor: a heading, a src block
  ## or a CriticMarkup comment (org and Rmd).
  jumpLandmark(app, forward = false)

proc nextChunk*(app: var App) =
  ## Jump to the next src block / Rmd chunk after the cursor.
  let n = app.ed.getLineCount()
  var i = app.ed.currentLine + 1
  while i < n:
    if isChunkStart(app.ed.getLineText(i)):
      app.ed.gotoLine(i + 1, 0); app.msg = "next src block"; return   # gotoLine is 1-based
    inc i
  app.msg = "no next src block"

proc prevChunk*(app: var App) =
  ## Jump to the previous src block / Rmd chunk before the cursor.
  var i = app.ed.currentLine - 1
  while i >= 0:
    if isChunkStart(app.ed.getLineText(i)):
      app.ed.gotoLine(i + 1, 0); app.msg = "previous src block"; return   # gotoLine is 1-based
    dec i
  app.msg = "no previous src block"

proc cancelOverlays*(app: var App) =
  ## Keyboard-quit (C-g): dismiss the command palette / find minibuffer overlays.
  app.paletteActive = false
  app.searchActive = false
  app.msg = ""

proc toggleInlineImages*(app: var App) =
  ## Toggle inline rendering of whole-line image links ([[file:x.bmp]] /
  ## ![](x.bmp)) in the current buffer, resolving relative paths against the
  ## file's directory (or the cwd for an unsaved buffer).
  let on = rfInlineImages notin app.ed.flags
  app.ed.setRenderFlag(rfInlineImages, on)
  app.ed.imageBaseDir =
    if app.filePath.len > 0: parentDir(app.filePath) else: getCurrentDir()
  app.ed.imageDefaultWidth = gInlineImageWidth
  app.msg = "inline images " & (if on: "on" else: "off")

proc criticAcceptAll*(app: var App) =
  ## Accept every tracked change in the buffer: insertions stay,
  ## deletions go, substitutions take the new text. Comments are kept (mark
  ## them done and clean them separately). One C-z undoes it.
  if app.ed.lang != langOrg: app.msg = "CriticMarkup is for org files"; return
  # replaceTextUndoable, not setText: setText clears the undo stack, so the
  # acceptance could not be undone with C-z. Comments survive -- they are the
  # open issues of the review round, resolved via Mark DONE / Clean DONE.
  app.ed.replaceTextUndoable(
    applyCriticMarkup(app.ed.fullText(), accept = true, keepComments = true))
  app.msg = "accepted all tracked changes (comments kept)"

proc criticRejectAll*(app: var App) =
  ## Reject every tracked change in the buffer: insertions go, deletions
  ## stay, substitutions keep the old text. Comments are kept. One C-z
  ## undoes it.
  if app.ed.lang != langOrg: app.msg = "CriticMarkup is for org files"; return
  app.ed.replaceTextUndoable(
    applyCriticMarkup(app.ed.fullText(), accept = false, keepComments = true))
  app.msg = "rejected all tracked changes (comments kept)"

proc lineStartOffset(app: App): int =
  ## Byte offset of the start of the current line in fullText.
  for i in 0 ..< app.ed.currentLine: result += app.ed.getLineText(i).len + 1

proc criticFindToken(text: string; fromOff: int): tuple[s, e: int] =
  ## First CriticMarkup token whose end is > FROMOFF (so a token enclosing the
  ## cursor is caught, else the next one after it); (-1,-1) if none. `e` is the
  ## index just past the closing brace.
  proc closeOf(o: int; c: char): int =
    var q = o + 3
    while q + 2 < text.len:
      if text[q] == c and text[q+1] == c and text[q+2] == '}': return q + 3
      inc q
    -1
  var i = 0
  while i < text.len:
    if text[i] == '{' and i + 4 < text.len:
      let a = text[i+1]; let b = text[i+2]
      var e = -1
      if a == b and a in {'+', '-', '=', '~'}: e = closeOf(i, a)
      elif a == '>' and b == '>': e = closeOf(i, '<')
      if e > 0:
        if e > fromOff: return (i, e)
        i = e; continue
    inc i
  (-1, -1)

proc criticResolveOne(app: var App; accept: bool) =
  if app.ed.lang != langOrg: app.msg = "CriticMarkup is for org files"; return
  let ft = app.ed.fullText()
  let (s, e) = criticFindToken(ft, lineStartOffset(app))
  if s < 0: app.msg = "no tracked change here"; return
  let piece = ft[s ..< e]
  if piece.startsWith("{>>"):
    app.msg = "that is a comment (use Mark DONE / Clean DONE)"; return
  app.ed.replaceTextUndoable(
    ft[0 ..< s] & applyCriticMarkup(piece, accept) & ft[e ..< ft.len])
  app.msg = (if accept: "accepted change" else: "rejected change")

proc criticAcceptOne*(app: var App) =
  ## Accept the tracked change ({++ ++}, {-- --}, {~~ ~> ~~}) at the cursor.
  criticResolveOne(app, true)
proc criticRejectOne*(app: var App) =
  ## Reject the tracked change ({++ ++}, {-- --}, {~~ ~> ~~}) at the cursor.
  criticResolveOne(app, false)

proc criticMarkDone*(app: var App) =
  ## Mark the comment at/after the cursor `[DONE]` (org-tracked-docx convention).
  if app.ed.lang != langOrg: app.msg = "CriticMarkup is for org files"; return
  let ft = app.ed.fullText()
  var off = lineStartOffset(app)
  while true:
    let (s, e) = criticFindToken(ft, off)
    if s < 0: app.msg = "no comment here"; return
    if ft[s ..< e].startsWith("{>>"):
      let inner = ft[s+3 ..< e-3]                 # between {>> and <<}
      if "[DONE]" in inner: (app.msg = "already DONE"; return)
      var ip = 0                                  # insert after a [Author] prefix
      if inner.startsWith("[") and ']' in inner:
        ip = inner.find(']') + 1
        while ip < inner.len and inner[ip] == ' ': inc ip
      let newInner = inner[0 ..< ip] & "[DONE] " & inner[ip ..< inner.len]
      app.ed.setText(ft[0 ..< s] & "{>>" & newInner & "<<}" & ft[e ..< ft.len])
      app.ed.markChanged(); app.msg = "marked DONE"; return
    off = e                                       # skip non-comment tokens

proc criticCleanDone*(app: var App) =
  ## Remove every comment already marked `[DONE]`; keep all other markup & text.
  if app.ed.lang != langOrg: app.msg = "CriticMarkup is for org files"; return
  let ft = app.ed.fullText()
  var res = newStringOfCap(ft.len)
  var i = 0
  var n = 0
  proc closeOf(o: int; c: char): int =
    var q = o + 3
    while q + 2 < ft.len:
      if ft[q] == c and ft[q+1] == c and ft[q+2] == '}': return q + 3
      inc q
    -1
  while i < ft.len:
    if ft[i] == '{' and i + 4 < ft.len and ft[i+1] == '>' and ft[i+2] == '>':
      let e = closeOf(i, '<')
      if e > 0:
        if "[DONE]" in ft[i+3 ..< e-3]: (inc n; i = e; continue)   # drop resolved
    res.add ft[i]; inc i
  if n == 0: app.msg = "no DONE comments to clean"; return
  app.ed.setText(res); app.ed.markChanged()
  app.msg = "cleaned " & $n & " DONE comment" & (if n == 1: "" else: "s")

proc nextComment*(app: var App) =
  ## Go to the next line with a CriticMarkup comment ({>> <<}).
  let n = app.ed.getLineCount()
  var i = app.ed.currentLine + 1
  while i < n:
    if "{>>" in app.ed.getLineText(i): (app.ed.gotoLine(i + 1, 0); app.msg = "next comment"; return)
    inc i
  app.msg = "no next comment"

proc prevComment*(app: var App) =
  ## Go to the previous line with a CriticMarkup comment ({>> <<}).
  var i = app.ed.currentLine - 1
  while i >= 0:
    if "{>>" in app.ed.getLineText(i): (app.ed.gotoLine(i + 1, 0); app.msg = "previous comment"; return)
    dec i
  app.msg = "no previous comment"

# -- two-pane diff (for agents to show before/after) -------------------------
proc lineDiff*(a, b: seq[string]): tuple[l, r: seq[string]; lk, rk: seq[char]] =
  ## LCS line alignment: each output row is (left, right) with a kind --
  ## ' ' unchanged, '-' removed (right blank), '+' added (left blank).
  let n = a.len; let m = b.len
  var dp = newSeq[seq[int]](n + 1)
  for i in 0 .. n: dp[i] = newSeq[int](m + 1)
  for i in countdown(n - 1, 0):
    for j in countdown(m - 1, 0):
      dp[i][j] = if a[i] == b[j]: dp[i+1][j+1] + 1 else: max(dp[i+1][j], dp[i][j+1])
  var i = 0; var j = 0
  while i < n and j < m:
    if a[i] == b[j]:
      result.l.add a[i]; result.r.add b[j]; result.lk.add ' '; result.rk.add ' '; inc i; inc j
    elif dp[i+1][j] >= dp[i][j+1]:
      result.l.add a[i]; result.r.add ""; result.lk.add '-'; result.rk.add ' '; inc i
    else:
      result.l.add ""; result.r.add b[j]; result.lk.add ' '; result.rk.add '+'; inc j
  while i < n: (result.l.add a[i]; result.r.add ""; result.lk.add '-'; result.rk.add ' '; inc i)
  while j < m: (result.l.add ""; result.r.add b[j]; result.lk.add ' '; result.rk.add '+'; inc j)

var gDiffAutoClose* = 20.0   ## seconds an untouched diff stays up (0 = until closed)


# -- three-way divergence review (collab reconnects) ---------------------------
type
  DivHunk = tuple[b0, b1: int; lines: seq[string]; mine: bool]
    ## base lines [b0, b1) replaced by `lines`; `mine` picks the side

proc splitKeepNl(s: string): seq[string] =
  ## Lines as atoms, each keeping its trailing newline -- concat is an exact
  ## round-trrip, so markup rendering never loses a trailing newline.
  var start = 0
  for i, c in s:
    if c == '\n': result.add s[start .. i]; start = i + 1
  if start < s.len: result.add s[start ..< s.len]

proc divHunks(base, x: seq[string]; mine: bool): seq[DivHunk] =
  ## Change hunks of base -> x, coalescing adjacent delete/insert rows of the
  ## LCS alignment into one substituted range.
  let d = lineDiff(base, x)
  var i = 0
  var b = 0                      # the base line the next row speaks of
  while i < d.l.len:
    if d.lk[i] == ' ' and d.rk[i] == ' ':      # unchanged row
      inc b; inc i; continue
    let b0 = b
    var lines: seq[string] = @[]
    while i < d.l.len and not (d.lk[i] == ' ' and d.rk[i] == ' '):
      if d.lk[i] == '-': inc b   # a base line dropped from x
      if d.rk[i] == '+': lines.add d.r[i]
      inc i
    result.add (b0, b, lines, mine)

proc gitUserName*(): string =
  ## This checkout's `git config user.name` ("" if unset) -- the default
  ## human-readable identity: collab divergence tags and dag reviewer IDs
  ## fall back to it so "some ID" is there without any setup.
  try:
    let (o, c) = runCmd("git config user.name")
    if c == 0: return o.strip()
  except CatchableError: discard
  ""

proc divergeMarkup*(base, mine, theirs: string; mySite, theirSite: int;
                    myTag = ""; theirTag = ""): string =
  ## A CriticMarkup review of a three-way divergence: `base` is the text both
  ## sides last agreed on (before the link dropped), `mine` and `theirs` the
  ## versions each edited offline. Every changed region is wrapped, tagged
  ## with the side that made it -- the peer's name when the handshake
  ## exchanged one ({++[Chandra] ... ++}), else its site number
  ## ({++[s2] ... ++}); changes both sides made identically are consensus and
  ## pass through plain. The result is meant for human resolution (critic
  ## accept/reject), not for silent merging -- that is what the live CRDT is
  ## for.
  proc tag(site: int; t: string): string =
    (if t.len > 0: "[" & t & "]" else: "[s" & $site & "]")
  let bl = splitKeepNl(base)
  var hunks = divHunks(bl, splitKeepNl(mine), true)
  hunks.add divHunks(bl, splitKeepNl(theirs), false)
  hunks.sort(proc (a, b: DivHunk): int =
    result = cmp(a.b0, b.b0)
    if result == 0: result = cmp(a.b1, b.b1))
  var bi = 0                     # next base line not yet emitted
  var hi = 0
  while hi < hunks.len:
    # one review region: every hunk touching (overlapping or adjacent) the first
    var grp = @[hunks[hi]]
    var gEnd = hunks[hi].b1
    inc hi
    while hi < hunks.len and hunks[hi].b0 <= gEnd:
      grp.add hunks[hi]; gEnd = max(gEnd, hunks[hi].b1); inc hi
    while bi < grp[0].b0:        # unchanged context passes through
      result.add bl[bi]; inc bi
    var mineLines, theirsLines: seq[string]
    var mineAte, theirsAte: bool
    for h in grp:
      if h.mine:
        mineLines.add h.lines
        if h.b1 > h.b0: mineAte = true
      else:
        theirsLines.add h.lines
        if h.b1 > h.b0: theirsAte = true
    if mineLines == theirsLines:
      # both sides made the same change (or deleted the same lines): consensus
      for l in mineLines: result.add l
    else:
      if bi < gEnd:              # base text one or both sides removed
        let delTag = if mineAte and theirsAte: ""
                     elif mineAte: tag(mySite, myTag)
                     else: tag(theirSite, theirTag)
        result.add "{--" & delTag
        for i in bi ..< gEnd: result.add bl[i]   # lines carry their newlines
        result.add "--}"
      if theirsLines.len > 0:
        result.add "{++" & tag(theirSite, theirTag)
        for l in theirsLines: result.add l
        result.add "++}"
      if mineLines.len > 0:
        result.add "{++" & tag(mySite, myTag)
        for l in mineLines: result.add l
        result.add "++}"
    bi = gEnd
  while bi < bl.len:              # trailing context
    result.add bl[bi]; inc bi

proc diffTokenize*(s: string): seq[string] =
  ## Words, whitespace runs, single punctuation, and "\n" as its own token.
  var i = 0
  while i < s.len:
    let c = s[i]
    var j = i + 1
    if c == '\n': discard
    elif c in {' ', '\t'}:
      while j < s.len and s[j] in {' ', '\t'}: inc j
    elif c.isAlphaNumeric or c == '_' or ord(c) >= 128:
      while j < s.len and (s[j].isAlphaNumeric or s[j] == '_' or ord(s[j]) >= 128): inc j
    result.add s[i ..< j]
    i = j

proc tokenDiff*(a, b: string): seq[tuple[text: string; kind: char]] =
  ## Word-level LCS of two texts, merged into runs of equal / removed / added.
  let x = diffTokenize(a)
  let y = diffTokenize(b)
  proc push(r: var seq[tuple[text: string; kind: char]]; t: string; k: char) =
    if r.len > 0 and r[^1].kind == k: r[^1].text.add t else: r.add (t, k)
  if x.len * y.len > 4_000_000:                  # too big for LCS: whole-block change
    if a.len > 0: result.push(a, '-')
    if b.len > 0: result.push(b, '+')
    return
  let n = x.len
  let m = y.len
  var dp = newSeq[seq[int32]](n + 1)
  for i in 0 .. n: dp[i] = newSeq[int32](m + 1)
  for i in countdown(n - 1, 0):
    for j in countdown(m - 1, 0):
      dp[i][j] = if x[i] == y[j]: dp[i+1][j+1] + 1 else: max(dp[i+1][j], dp[i][j+1])
  var i = 0
  var j = 0
  while i < n and j < m:
    if x[i] == y[j]: (result.push(x[i], '='); inc i; inc j)
    elif dp[i+1][j] >= dp[i][j+1]: (result.push(x[i], '-'); inc i)
    else: (result.push(y[j], '+'); inc j)
  while i < n: (result.push(x[i], '-'); inc i)
  while j < m: (result.push(y[j], '+'); inc j)

proc inlineRows(d: tuple[l, r: seq[string]; lk, rk: seq[char]]; context = 2): seq[InlineRow] =
  ## Word-level view: each run of changed lines becomes one paragraph diffed by
  ## token, with `context` unchanged lines around it; the rest collapse to gaps.
  let n = d.l.len
  var changed = newSeq[bool](n)
  for k in 0 ..< n: changed[k] = d.lk[k] == '-' or d.rk[k] == '+'
  var show = newSeq[bool](n)
  for k in 0 ..< n:
    if changed[k]:
      for c in max(0, k - context) .. min(n - 1, k + context): show[c] = true
  var k = 0
  var gap = 0
  while k < n:
    if not show[k]:
      inc gap; inc k; continue
    if gap > 0: (result.add InlineRow(gap: gap); gap = 0)
    if not changed[k]:
      result.add InlineRow(segs: @[(d.l[k], '=')]); inc k; continue
    var olds, news: seq[string]
    while k < n and changed[k]:
      if d.lk[k] == '-': olds.add d.l[k]
      if d.rk[k] == '+': news.add d.r[k]
      inc k
    result.add InlineRow(segs: tokenDiff(olds.join("\n"), news.join("\n")))
  if gap > 0: result.add InlineRow(gap: gap)

proc isProsePath(p: string): bool =
  p.toLowerAscii.splitFile.ext in [".org", ".md", ".markdown", ".txt", ".rmd", ".qmd", ".tex"]

proc showDiff*(app: var App; oldText, newText, title: string; path = "") =
  ## Populate and open the diff view: word-level for prose (org/markdown/text),
  ## side-by-side for code (`t` toggles). It opens at the first change, and
  ## unless the user touches it, closes itself after gDiffAutoClose seconds.
  let d = lineDiff(oldText.splitLines(), newText.splitLines())
  app.diffL = d.l; app.diffR = d.r; app.diffLK = d.lk; app.diffRK = d.rk
  app.diffTitle = if title.len > 0: title else: "diff"
  app.diffPath = path
  app.diffTokens = isProsePath(if path.len > 0: path else: title) or
                   (path.len == 0 and app.ed.lang == langOrg)
  app.diffInline = inlineRows(d)
  inc app.diffSerial
  # First change: scroll the side-by-side view there, and remember its line in
  # the NEW text so closing the diff puts the editor cursor on it.
  var first = -1
  var newLine = 0
  app.diffJumpLine = -1
  for k in 0 ..< d.l.len:
    if d.lk[k] == '-' or d.rk[k] == '+':
      if first < 0:
        first = k
        app.diffJumpLine = newLine
    if d.lk[k] != '-': inc newLine               # the row has a line in the new text
  app.diffScroll = if app.diffTokens: 0 else: max(0, first - 3)
  app.diffActive = true
  app.diffPinned = false
  app.diffShownAt = epochTime()
  app.focus = "diff"
  var adds, dels = 0
  for k in d.lk: (if k == '-': inc dels)
  for k in d.rk: (if k == '+': inc adds)
  app.msg = "diff: " & app.diffTitle & "  +" & $adds & " -" & $dels & "  (Esc to close)"

# ---- document history: persistent undo + time-versioned snapshots ----------
#
# Layer 1: the session's undo stack persists to a per-file sidecar (written on
# save, when the buffer matches the file) and reloads on open -- C-z reaches
# back across sessions. Layer 2: full-text snapshots taken at moments the
# user STOPPED (idle after edits, or a save), pruned to adaptive time density,
# browsable via M-x history with a diff preview before restore; restoring is
# itself one undoable edit, so a time-jump is never a trap. Snapshots also
# feed cite-history: what we wrote about a citation over time.

proc histDir(): string = getCacheDir() / "wkbenchless" / "history"

proc histKey(app: App): string =
  ## Sidecar names keyed by the sha1 of the absolute path: no collisions, and
  ## nothing pollutes the manuscript's own (synced) folder.
  ($secureHash(app.filePath)).toLowerAscii

proc relTime*(t: float): string =
  ## Human "how long ago" for the history palette.
  let d = epochTime() - t
  if d < 90: "just now"
  elif d < 90 * 60: $(int(d / 60)) & " min ago"
  elif d < 22 * 3600: format(fromUnix(t.int64).local, "HH:mm")
  elif d < 2 * 86400: "yesterday " & format(fromUnix(t.int64).local, "HH:mm")
  else: format(fromUnix(t.int64).local, "MMM d HH:mm")

proc loadHistory*(app: var App) =
  ## Read the sidecars for the open file. Snapshots always load (they are past
  ## states of the text, valid whatever happened since); the undo stack only
  ## when the file on disk still matches what it was when the records were
  ## taken -- undoing against a changed file would corrupt the text.
  app.snaps.setLen(0)
  app.histPreview = -1
  if app.filePath.len == 0 or not (hasBackend(app.filePath) or fileExists(app.filePath)): return
  try:
    let sj = parseJson(readFile(histDir() / histKey(app) & ".snaps.json"))
    for s in sj{"snaps"}:
      app.snaps.add (s{"t"}.getFloat, s{"text"}.getStr)
  except CatchableError: discard
  try:
    let uj = parseJson(readFile(histDir() / histKey(app) & ".undo.json"))
    if abs(getLastModificationTime(app.filePath).toUnixFloat -
           uj{"mtime"}.getFloat) < 0.5 and
       getFileSize(app.filePath) == uj{"size"}.getInt:
      var recs: seq[UndoRecord]
      for u in uj{"undo"}:
        recs.add UndoRecord(k: u{"k"}.getInt, pos: u{"pos"}.getInt,
                            version: u{"version"}.getInt, word: u{"word"}.getStr,
                            time: u{"time"}.getFloat)
      app.ed.loadUndoRecords(recs, uj{"undoAt"}.getInt)
      app.lastSeenDepth = app.ed.editStamp()
  except CatchableError: discard

proc persistUndo*(app: var App) =
  ## Write the undo sidecar. Call with a SAVED buffer: the records replay
  ## against the on-disk content, so the file's mtime/size are the guard a
  ## reload checks.
  if app.filePath.len == 0 or not fileExists(app.filePath): return
  try:
    createDir(histDir())
    var undo = newJArray()
    for r in app.ed.undoRecords():
      undo.add %*{"k": r.k, "pos": r.pos, "version": r.version,
                  "word": r.word, "time": r.time}
    writeFile(histDir() / histKey(app) & ".undo.json", $ %*{
      "file": app.filePath,
      "mtime": getLastModificationTime(app.filePath).toUnixFloat,
      "size": getFileSize(app.filePath),
      "undoAt": app.ed.undoIndex(), "undo": undo})
  except CatchableError: discard

proc persistSnaps(app: var App) =
  if app.filePath.len == 0: return
  try:
    createDir(histDir())
    var arr = newJArray()
    for s in app.snaps:
      arr.add %*{"t": s.t, "text": s.text}
    writeFile(histDir() / histKey(app) & ".snaps.json", $ %*{"snaps": arr})
  except CatchableError: discard

proc pruneSnaps(snaps: var seq[tuple[t: float; text: string]]) =
  ## Adaptive density, Time-Machine style: keep everything from the last two
  ## hours, then at most one per hour back to two days, then at most one per
  ## day, capped at 60 snapshots (oldest dropped).
  if snaps.len <= 1: return
  snaps.sort() do (a, b: tuple[t: float; text: string]) -> int:
    system.cmp(b.t, a.t)                    # newest first
  var kept: seq[tuple[t: float; text: string]]
  var lastHour = 0.0
  var lastDay = 0.0
  let now = epochTime()
  for s in snaps:
    let age = now - s.t
    let keep = age < 2 * 3600 or
               (age < 48 * 3600 and (lastHour == 0 or lastHour - s.t > 3600)) or
               (lastDay == 0 or lastDay - s.t > 24 * 3600)
    if keep:
      kept.add s
      if age >= 2 * 3600: lastHour = s.t
      if age >= 48 * 3600: lastDay = s.t
  if kept.len > 60: kept.setLen(60)
  snaps = kept

proc takeSnapshot*(app: var App) =
  ## Capture the buffer at a moment the user stopped, prune, persist.
  if app.filePath.len == 0: return
  let now = epochTime()
  app.snaps.add (now, app.ed.fullText())
  pruneSnaps(app.snaps)
  persistSnaps(app)
  app.lastSnapAt = now

proc historyCmd*(app: var App) =
  ## Browse this file's history: snapshots taken as you pause and save,
  ## newest first. Enter shows a snapshot against the buffer in the diff
  ## pane; Enter again on it restores it (C-z brings the present back).
  if app.snaps.len == 0:
    app.msg = "history: no snapshots yet -- they accrue as you pause and save"; return
  app.histPreview = -1
  openPalette(app, pmHistory)

proc citeHistory*(app: var App) =
  ## What we wrote about the citekey at point, over time: every snapshot's
  ## paragraphs citing it, newest first.
  let key = keyAtPoint(app.ed.getLineText(app.ed.currentLine), app.cursorByte)
  if key.len == 0:
    app.msg = "cite-history: put the cursor on a [cite:@key] citation"; return
  var outp = "Cite history: @" & key & "\n"
  for i in countdown(app.snaps.high, 0):
    var found = false
    for para in app.snaps[i].text.split("\n\n"):
      if ("@" & key) in para:
        if not found:
          outp.add "\n== " & relTime(app.snaps[i].t) & " ==\n"
          found = true
        outp.add para.strip & "\n\n"
  if outp == "Cite history: @" & key & "\n":
    app.msg = "cite-history: no mentions of @" & key & " in the snapshots"
    return
  showInfoBuffer(app, "cite-history", outp)
  app.msg = "cite-history @" & key

proc closeDiff*(app: var App) =
  ## Close the diff and, if it was about the active buffer, put the cursor on
  ## the change.
  let path = app.diffPath
  let jump = app.diffJumpLine
  app.diffActive = false
  app.diffL = @[]; app.diffR = @[]; app.diffLK = @[]; app.diffRK = @[]
  app.diffInline = @[]
  if app.focus == "diff": app.focus = "editor"
  if path.len > 0 and jump >= 0 and app.filePath.len > 0 and
     (try: absolutePath(app.filePath) == absolutePath(path) except CatchableError: false):
    app.ed.gotoLine(min(jump, app.ed.getLineCount() - 1) + 1, 0)

proc diffAutoClose*(app: var App): bool =
  ## Host loop: close an untouched diff after gDiffAutoClose seconds.
  if not app.diffActive or app.diffPinned or gDiffAutoClose <= 0: return false
  if epochTime() - app.diffShownAt < gDiffAutoClose: return false
  closeDiff(app)
  app.msg = "diff closed (untouched for " & $int(gDiffAutoClose) & "s)"
  true

proc diffSecondsLeft*(app: App): int =
  if app.diffPinned or gDiffAutoClose <= 0: -1
  else: max(0, int(gDiffAutoClose - (epochTime() - app.diffShownAt) + 0.999))

proc diffBuffer*(app: var App) =
  ## Diff the current buffer against its saved on-disk version.
  if app.filePath.len == 0 or not fileExists(app.filePath):
    app.msg = "no saved file to diff against"; return
  showDiff(app, readFile(app.filePath), app.ed.fullText(),
           extractFilename(app.filePath) & " (disk -> buffer)", app.filePath)

proc killBufferAt*(app: var App; idx: int) =
  ## Kill the buffer at `idx` (0-based), guarding unsaved work like killBuffer.
  if app.editMode != emNone: app.msg = "exit src-edit first (C-c e)"; return
  if idx < 0 or idx >= app.buffers.len: return
  if app.buffers.len <= 1: app.msg = "can't kill the last buffer"; return
  app.syncActive()
  if app.buffers[idx].ed.changed and not app.pendingKill:   # guard unsaved work
    app.pendingKill = true
    app.msg = "unsaved -- kill-buffer again to discard, or C-s to save"
    return
  app.pendingKill = false
  let killed = bufName(app.buffers[idx])
  app.buffers.delete(idx)
  if idx == app.curBuf: app.activate(max(0, idx - 1))
  elif idx < app.curBuf: dec app.curBuf
  app.msg = "killed " & killed

proc killBuffer*(app: var App) =
  ## Close the current buffer. With unsaved changes it asks first: run it
  ## again to discard them, or save.
  killBufferAt(app, app.curBuf)

# -- *Help*: a command's documentation ----------------------------------------
const HelpBufferName* = "Help"           ## shown as the read-only *Help* buffer
var gHelpReturnTo = ""                   ## the buffer *Help* was opened from

proc keysFor*(name: string): seq[string] =
  ## The chords bound to command `name`, shortest first.
  for chord, cmd in gKeymap:
    if cmd == name: result.add chord
  result.sort(proc (a, b: string): int = cmp((a.len, a), (b.len, b)))

proc orgDoc(doc: string): string =
  ## A ## doc comment as org text: `code` becomes ~code~.
  var inCode = false
  for c in doc:
    if c == '`': result.add '~'; inCode = not inCode
    else: result.add c

proc commandHelpText*(name: string): string =
  ## The *Help* text for command `name`: label, keys, where it comes from,
  ## the matching control-socket verb, and its documentation.
  if name notin gCommands: return "#+title: " & name & "\n\nNo command named " & name & ".\n"
  let c = gCommands[name]
  result = "#+title: " & name & "\n\n" & c.label & "\n\n"
  let keys = keysFor(name)
  result.add "- Keys :: " & (if keys.len > 0: keys.mapIt("~" & it & "~").join(", ")
                             else: "none (M-x " & name & ")") & "\n"
  result.add "- From :: " & (if c.source.len > 0: c.source else: "core") & "\n"
  if name in gCtlVerbs: result.add "- Control socket :: ~wkbenchless ctl " & name & "~\n"
  result.add "\n* Documentation\n"
  result.add (if c.doc.len > 0: orgDoc(c.doc) else: "(not documented)") & "\n"

proc describeCommand*(app: var App; name: string) =
  ## Open the read-only *Help* buffer on command `name`; q closes it.
  let fromBuf = if app.curBuf >= 0 and app.curBuf < app.buffers.len and
                   app.filePath != "*" & HelpBufferName & "*": app.filePath else: gHelpReturnTo
  showInfoBuffer(app, HelpBufferName, commandHelpText(name))
  gHelpReturnTo = fromBuf
  app.ed.readOnly = high(int) - 1          # every position protected
  app.ed.gotoPos(0)
  app.msg = "help: " & name & "  (q closes)"

proc isHelpBuffer*(app: App): bool = app.filePath == "*" & HelpBufferName & "*"

proc closeHelp*(app: var App) =
  ## Close *Help* and go back to the buffer it was opened from.
  if not app.isHelpBuffer: return
  let back = gHelpReturnTo
  if app.buffers.len <= 1: return
  killBufferAt(app, app.curBuf)
  for i, b in app.buffers:
    if b.filePath == back: switchToBuffer(app, i); break

proc revertBuffer*(app: var App) =
  ## Revert the current buffer to its file on disk, discarding unsaved edits.
  ## Guards unsaved work like killBuffer: on a modified buffer the first call
  ## only warns; invoke revert-buffer again to discard and reload. Mirrors the
  ## auto-revert path (loadFromFile + markSaved + preserve cursor), but is the
  ## explicit user-driven counterpart that *does* overwrite local edits.
  if app.editMode != emNone: app.msg = "exit src-edit first (C-c e)"; return
  if app.filePath.len == 0 or not fileExists(app.filePath):
    app.msg = "no file on disk to revert to"; return
  if (app.ed.changed or hasUnsent(app.filePath)) and not app.pendingRevert:   # guard unsaved work
    app.pendingRevert = true
    app.msg = "unsaved -- revert-buffer again to discard and reload from disk"
    return
  app.pendingRevert = false
  let pos = app.ed.cursor
  var b: FileBackend
  if findBackend(app.filePath, b) and b.unsent(app.filePath):
    takeSnapshot(app)                    # history keeps what is dropped
    try: b.release(app)
    except CatchableError as ex:
      app.msg = "revert: " & ex.msg; return
  try: app.loadActive()
  except CatchableError:
    app.msg = "revert: cannot read " & extractFilename(app.filePath); return
  app.ed.markSaved()
  app.ed.gotoPos(min(pos, app.ed.len))
  app.msg = "reverted " & extractFilename(app.filePath) & " from disk"

proc toggleSrcEdit*(app: var App) =
  ## Show/hide the objects+help right column (the "src-edit environment").
  app.srcEdit = not app.srcEdit
  if app.srcEdit: refreshObjects(app)
  app.msg = "src-edit: " & (if app.srcEdit: "on" else: "off")

var gBreadcrumbs* = true  ## the strip under the header bar: file and headings
registerOption("gBreadcrumbs", gBreadcrumbs)

proc toggleBreadcrumbs*(app: var App) =
  ## Show (or hide) the breadcrumb strip under the header bar: the file's
  ## folders, the file and the headings the top of the view is under. Hidden,
  ## the status bar names the file instead.
  gBreadcrumbs = not gBreadcrumbs
  setState("breadcrumbs", $gBreadcrumbs)   # remember across restarts
  app.msg = "breadcrumbs: " & (if gBreadcrumbs: "on" else: "off")

proc toggleBufferTabs*(app: var App) =
  ## Show/hide a tab per open buffer in the top toolbar.
  gBufferTabs = not gBufferTabs
  setState("bufferTabs", $gBufferTabs)      # remember across restarts
  app.msg = "buffer tabs: " & (if gBufferTabs: "on" else: "off")

proc toggleHeaderBar*(app: var App) =
  ## Switch between the header bar (the editor draws the window's title bar,
  ## GNOME style, with its buttons, tabs and window controls) and the system's
  ## title bar above the editor's toolbar. Takes effect at the next start.
  let on = gState.getOrDefault("headerBar", "true") != "false"
  setState("headerBar", $(not on))
  app.msg = "header bar: " & (if on: "off" else: "on") & " at the next start"

proc toggleToolbar*(app: var App) =
  ## Show/hide the whole top bar -- icons, buffer tabs, [☰] -- for a minimal
  ## window. Everything on it stays reachable from M-x. With the header bar
  ## (no system title bar) it stays: it is what moves and closes the window.
  if gHeaderBar and gToolbar:
    app.msg = "toolbar: it is the window's title bar here -- M-x toggle-header-bar, then restart"
    return
  gToolbar = not gToolbar
  setState("toolbar", $gToolbar)            # remember across restarts
  app.msg = "toolbar: " & (if gToolbar: "on" else: "off -- M-x toggle-toolbar brings it back")

# -- src-edit: org-edit-special + session tangle ---------------------------
proc commonIndent(lines: seq[string]): int =
  result = high(int)
  for ln in lines:
    if strutils.strip(ln).len == 0: continue
    var n = 0
    while n < ln.len and ln[n] in {' ', '\t'}: inc n
    result = min(result, n)
  if result == high(int): result = 0

proc langToExt(lang: string): string =
  case lang.toLowerAscii
  of "r": ".R"
  of "python": ".py"
  of "nim": ".nim"
  of "julia": ".jl"
  of "bash", "sh": ".sh"
  else: ".txt"

proc rmdChunkOpen(line: string): bool =
  ## True if `line` opens an Rmd chunk fence (```{lang ...} / ~~~{lang ...}).
  let s = strutils.strip(line)
  if s.startsWith("```") or s.startsWith("~~~"):
    let rest = s[3 .. ^1].strip
    return rest.len > 0 and rest[0] == '{'
  false

proc rmdChunkClose(line: string): bool =
  ## True if `line` is a plain Rmd fence closer (``` / ~~~ with nothing after).
  let s = strutils.strip(line)
  (s.startsWith("```") or s.startsWith("~~~")) and s[3 .. ^1].strip.len == 0

proc headerLangSession(app: App; header: string): (string, string) =
  ## Language and session of a src block / Rmd chunk header.  An org block
  ## without `:session` takes the document's `#+PROPERTY: header-args` default,
  ## as babel (and C-c C-c) does, before falling back to "default".
  let hdr = strutils.strip(header)
  if hdr.toLowerAscii.startsWith("#+begin_src"):
    let parts = strutils.splitWhitespace(hdr)
    let lang = if parts.len >= 2: parts[1] else: ""
    var sess = ""
    var k = 2
    while k < parts.len:
      if parts[k] == ":session" and k + 1 < parts.len: sess = parts[k + 1]
      inc k
    if sess.len == 0 and lang.len > 0:
      let defs = headerArgTokens(app, lang)
      for j in 0 ..< defs.len - 1:
        if defs[j] == ":session": sess = defs[j + 1]   # last one wins (lang-specific)
    if sess.len == 0: sess = "default"
    (lang, sess)
  else:
    # Rmd chunk header: ```{lang, opt=val, ...} / ~~~{lang ...}. The language is
    # the token after the brace; `session=name` (quotes optional) sets the session.
    var inner = hdr
    if inner.startsWith("```"): inner = inner[3 .. ^1]
    elif inner.startsWith("~~~"): inner = inner[3 .. ^1]
    inner = inner.strip
    if inner.startsWith("{"): inner = inner[1 .. ^1]
    if inner.endsWith("}"): inner = inner[0 .. ^2]
    inner = inner.strip
    var i = 0
    while i < inner.len and inner[i] notin {',', ' ', '\t'}: inc i
    let lang = inner[0 ..< i].strip
    var sess = "default"
    for p in inner.split(','):
      let kv = p.strip
      let eq = kv.find('=')
      if eq > 0 and kv[0 ..< eq].strip == "session":
        var v = kv[eq + 1 .. ^1].strip
        if v.len >= 2 and v[0] == '"' and v[^1] == '"': v = v[1 .. ^2]
        sess = v
    (lang, sess)

proc findBlockAt(app: App; cur: int): tuple[b, e: int; header: string] =
  result = (-1, -1, "")
  let total = app.ed.getLineCount()
  var isRmd = false
  for i in countdown(cur, 0):
    let low = strutils.strip(app.ed.getLineText(i)).toLowerAscii
    if low.startsWith("#+begin_src"):
      result.b = i; result.header = strutils.strip(app.ed.getLineText(i)); break
    if rmdChunkOpen(low):
      result.b = i; result.header = strutils.strip(app.ed.getLineText(i)); isRmd = true; break
    if low.startsWith("#+end_src") and i < cur: return
    if rmdChunkClose(low) and i < cur: return
  if result.b < 0: return
  for i in result.b + 1 ..< total:
    let low = strutils.strip(app.ed.getLineText(i)).toLowerAscii
    if (if isRmd: rmdChunkClose(low) else: low.startsWith("#+end_src")):
      result.e = i; break
  if result.e < 0 or cur > result.e: result = (-1, -1, "")

const blockSentinel = "#--- wkbenchless block "

proc srcEditEnter(app: var App; sessionWide: bool) =
  let cb = findBlockAt(app, app.ed.currentLine)
  if cb.b < 0: app.msg = "not in a src block"; return
  let (lang, sess) = headerLangSession(app, cb.header)
  let total = app.ed.getLineCount()
  app.editRanges = @[]
  if not sessionWide:
    var body: seq[string]
    for i in cb.b + 1 ..< cb.e: body.add app.ed.getLineText(i)
    app.editRanges.add (a: cb.b + 1, b: cb.e, indent: commonIndent(body))
  else:
    var i = 0
    while i < total:
      let low = strutils.strip(app.ed.getLineText(i)).toLowerAscii
      if low.startsWith("#+begin_src") or rmdChunkOpen(low):
        let isRmd = rmdChunkOpen(low)
        let (l2, s2) = headerLangSession(app, strutils.strip(app.ed.getLineText(i)))
        var e2 = -1
        for j in i + 1 ..< total:
          let lj = strutils.strip(app.ed.getLineText(j)).toLowerAscii
          if (if isRmd: rmdChunkClose(lj) else: lj.startsWith("#+end_src")):
            e2 = j; break
        if e2 < 0: break
        if l2.toLowerAscii == lang.toLowerAscii and s2 == sess:
          var body: seq[string]
          for k in i + 1 ..< e2: body.add app.ed.getLineText(k)
          app.editRanges.add (a: i + 1, b: e2, indent: commonIndent(body))
        i = e2 + 1
      else: inc i
  if app.editRanges.len == 0: app.msg = "no blocks for that session"; return

  app.orgSaved = @[]
  for i in 0 ..< total: app.orgSaved.add app.ed.getLineText(i)
  app.orgFilePath = app.filePath
  app.orgDiskBase = app.diskBase
  app.orgChanged = app.ed.changed

  var tang: seq[string]
  for idx, r in app.editRanges:
    if sessionWide: tang.add blockSentinel & $idx & " ---"
    var body: seq[string]
    for i in r.a ..< r.b: body.add app.orgSaved[i]
    tang.add dedentBody(body)
  let text = tang.join("\n")

  let ext = langToExt(lang)
  let tmp = getTempDir() / ("wkbenchless-edit" & ext)
  try: writeFile(tmp, text) except CatchableError: discard
  app.filePath = tmp
  app.ed.lang = fileExtToLanguage(ext)   # before setText, so it highlights right
  app.ed.setText(text)
  app.docLang = lang.toLowerAscii
  app.curLang = lang.toLowerAscii; app.curSession = sess
  app.editLang = lang.toLowerAscii; app.editSession = sess
  app.editMode = if sessionWide: emSession else: emBlock
  app.srcEdit = true
  refreshObjects(app)
  app.msg = (if sessionWide: "src-edit session '" & sess & "'" else: "src-edit block") &
            " (" & $app.editRanges.len & ")"

proc srcEditExit*(app: var App) =
  if app.editMode == emNone: return
  let edLines = app.ed.fullText().split('\n')
  var bodies: seq[seq[string]]
  if app.editMode == emBlock:
    bodies.add edLines
  else:
    var cur: seq[string]
    var started = false
    for ln in edLines:
      if strutils.strip(ln).startsWith(blockSentinel):
        if started: bodies.add cur
        cur = @[]; started = true
      elif started: cur.add ln
    if started: bodies.add cur
  # trim a trailing blank line off each body (fullText ends with \n)
  for b in bodies.mitems:
    while b.len > 0 and strutils.strip(b[^1]).len == 0: b.setLen(b.len - 1)

  var org = app.orgSaved
  for idx in countdown(app.editRanges.high, 0):
    if idx >= bodies.len: continue
    let r = app.editRanges[idx]
    var reindented: seq[string]
    for ln in bodies[idx]:
      reindented.add (if strutils.strip(ln).len == 0: "" else: spaces(r.indent) & ln)
    org[r.a ..< r.b] = reindented

  app.filePath = app.orgFilePath
  app.diskBase = app.orgDiskBase
  app.ed.lang = fileExtToLanguage(splitFile(app.orgFilePath).ext)  # before setText
  app.ed.setText(org.join("\n"))
  # setText clears the flag, but these edits are in no file yet: unmarked, a
  # quit or an auto-revert would drop them without a word.
  if app.orgChanged or org != app.orgSaved: app.ed.markChanged()
  app.docLang = ""
  app.editMode = emNone
  app.srcEdit = false
  app.editRanges = @[]
  app.msg = "src-edit: spliced back"

proc srcEditBlock*(app: var App) =
  ## Edit the src block at the cursor on its own, with its language's
  ## session and the Objects and Help panes beside it (org-edit-special).
  ## Run it again to go back to the org file.
  if app.editMode != emNone: srcEditExit(app) else: srcEditEnter(app, false)
proc srcEditSession*(app: var App) =
  ## Edit all the blocks of this block's session together, as one script
  ## (tangled); the changes go back into their blocks when you leave.
  ## Run it again to go back to the org file.
  if app.editMode != emNone: srcEditExit(app) else: srcEditEnter(app, true)

proc terminalTabKey*(i: int): string = "·term:" & $i   # tab key for terminal index i

proc sessionKeys*(app: App): seq[string] =
  for k in app.sessions.keys: result.add k
  sort(result)

proc tabKeys*(app: App): seq[string] =
  ## Every bottom-pane tab, in order: the REPL sessions, then each standalone
  ## terminal (one tab per open terminal). Used for rendering, clicking, cycling.
  result = app.sessionKeys()
  for i in 0 ..< app.terminals.len: result.add terminalTabKey(i)

proc currentTabKey*(app: App): string =
  ## Which tab the pane is showing right now.
  if app.termActive >= 0: terminalTabKey(app.termActive)
  else: app.curLang.toLowerAscii & "/" & app.curSession

proc displayHost*(target: string): string =
  ## "user@host|method" -> "host": the part of an ssh target worth a chip.
  result = target
  let bar = result.find('|')
  if bar >= 0: result.setLen(bar)
  let at = result.rfind('@')
  if at >= 0: result = result[at + 1 .. ^1]

proc tabInfo*(app: App; key: string): TabInfo =
  ## The one description of a tab -- session, shell or agent -- that the tab
  ## bar draws and `ctl tabs` lists.
  result.key = key
  if key.startsWith("·term:"):
    let idx = (try: parseInt(key["·term:".len .. ^1]) except: -1)
    if idx < 0 or idx >= app.terminals.len:
      result.name = key; result.state = tsEnded; return
    let t = app.terminals[idx]
    result.name = t.label; result.kind = t.kind; result.host = t.host
    result.state = if not t.started: tsStarting
                   elif t.pty.alive: tsReady
                   else: tsEnded
    return
  result.kind = tkRepl
  result.name = key
  let at = key.find('@')
  let target = if at >= 0: key[at + 1 .. ^1] else: ""
  if at >= 0:
    result.name = key[0 ..< at]; result.host = displayHost(target)
  let s = app.sessions.getOrDefault(key)
  if target.len > 0 and target in gSshWatch:
    # The link is down: blocked (possible lockout), backing off until the
    # next auto-retry, or waiting for a login to bring the master up.
    result.state = tsReconnecting
    let st = gSshRetry.getOrDefault(target)
    if st.blocked: result.detail = "lockout?"
    elif epochTime() < st.nextTry: result.detail = "retry " & $int(st.nextTry - epochTime()) & "s"
  elif s == nil or (not s.pty.alive and not s.busy):
    result.state = tsEnded
  elif s.phase notin {spReady, spFailed}:
    result.state = tsStarting
  elif s.job != nil:
    result.state = tsRunning
    result.detail = "job " & $s.job.id & (if s.queue.len > 0: " +" & $s.queue.len else: "")
  elif s.queue.len > 0:
    result.state = tsQueued
    result.detail = $s.queue.len & " queued"
  else:
    result.state = tsReady

proc tabsSummary*(app: App): string =
  ## `ctl tabs`: one line per tab -- key, kind, where, state, detail -- in
  ## tab-bar order, the current one marked with '*'.
  let cur = app.currentTabKey()
  var lines: seq[string]
  for k in app.tabKeys():
    let t = tabInfo(app, k)
    lines.add (if k == cur: "* " else: "  ") & t.key & "\t" & t.name & "\t" & $t.kind &
              "\t" & (if t.host.len > 0: t.host else: "local") & "\t" & $t.state &
              (if t.detail.len > 0: "\t" & t.detail else: "")
  if lines.len == 0: "(no tabs)" else: lines.join("\n")

proc selectTab*(app: var App; key: string) =
  ## Make `key` the current tab. Selecting a session turns the terminal off (and
  ## vice versa) -- the two were previously independent, so switching was
  ## invisible while the terminal was active.
  app.focus = "session"
  if key.startsWith("·term:"):
    let idx = (try: parseInt(key["·term:".len .. ^1]) except: -1)
    if idx >= 0 and idx < app.terminals.len:
      app.termActive = idx
      snapToTail(app.terminals[idx].pty)   # a freshly selected tab starts at the tail
      app.msg = "terminal: " & app.terminals[idx].label
    return
  app.termActive = -1
  let parts = key.split('/')
  app.curLang = parts[0]
  app.curSession = if parts.len > 1: parts[1] else: "default"
  if app.sessions.hasKey(key) and app.sessions[key] != nil:
    snapToTail(app.sessions[key].pty)
  refreshObjects(app)
  app.msg = "session: " & key

proc setSession*(app: var App; key: string) = selectTab(app, key)

proc closeTab*(app: var App; key: string) =
  ## Close a bottom-pane tab: kill a terminal, or shut down a REPL session. If
  ## the closed tab was current, fall back to the first remaining tab (or clear
  ## the pane when none are left).
  let wasCurrent = key == app.currentTabKey()
  if key.startsWith("·term:"):
    let idx = (try: parseInt(key["·term:".len .. ^1]) except: -1)
    if idx >= 0 and idx < app.terminals.len:
      closePty(app.terminals[idx].pty)
      app.terminals.delete(idx)
      if app.termActive == idx: app.termActive = -1
      elif app.termActive > idx: dec app.termActive
      app.msg = "closed terminal"
  elif app.sessions.hasKey(key):
    closeSession(app.sessions[key])
    app.sessions.del(key)
    app.msg = "closed session: " & key
  else:
    return
  if wasCurrent:
    let keys = app.tabKeys()
    if keys.len > 0: selectTab(app, keys[0])
    else:
      app.termActive = -1
      app.curLang = ""; app.curSession = ""
      app.focus = "editor"

proc switchSession*(app: var App) =
  ## Cycle to the next bottom-pane tab (sessions and the terminals alike).
  let keys = app.tabKeys()
  if keys.len == 0: app.msg = "no sessions yet"; return
  let cur = app.currentTabKey()
  var i = -1
  for k, name in keys:
    if name == cur: i = k
  selectTab(app, keys[(i + 1) mod keys.len])

proc focusNext*(app: var App) =
  ## Move the keyboard focus to the next pane: editor, session panel,
  ## Objects, Help.
  const order = ["editor", "session", "objects", "help"]
  var i = 0
  for k, name in order:
    if name == app.focus: i = k
  app.focus = order[(i + 1) mod order.len]
  app.msg = "focus: " & app.focus

proc openTerminal*(app: var App; cmd: string; kind = tkShell; host = "";
                   label = "")   # forward decl (defined below)

var
  gMasterSeen: Table[string, tuple[up: bool; at: float]]  ## host -> last check
  gMasterCheck: Table[string, tuple[p: Process; at: float]]  ## checks in flight
  gSshCheckTimeout* = 1.5     ## seconds `ssh -O check` may take before it counts as down

proc startMasterCheck(host: string): Process =
  try:
    startProcess("ssh", args = ["-O", "check", "-o", "ControlPath=" & sshControlPath(), host],
                 options = {poUsePath, poStdErrToStdOut})
  except OSError: nil

proc endCheck(p: Process; done: bool): bool =
  ## The answer of a finished check (true: the master is up); a check still
  ## running when given up on is killed and counts as down.
  if done: result = p.peekExitCode == 0
  else:
    try: (p.kill(); discard p.waitForExit(200)) except CatchableError: discard
  p.close()

proc sshMasterUp(host: string): bool =
  ## Is there a live, authenticated ssh master connection to `host`? Answered
  ## from a check at most 3 s old, else checked now -- for at most
  ## gSshCheckTimeout: a master stuck on a dead link can leave `ssh -O check`
  ## waiting on it, and that wait used to freeze the editor.
  let seen = gMasterSeen.getOrDefault(host, (false, 0.0))
  if epochTime() - seen.at < 3.0: return seen.up
  let p = startMasterCheck(host)
  if p == nil: return false
  let t0 = epochTime()
  while p.peekExitCode == -1 and epochTime() - t0 < gSshCheckTimeout: os.sleep 5
  result = endCheck(p, p.peekExitCode != -1)
  gMasterSeen[host] = (result, epochTime())

proc sshMasterUpForTest*(host: string): bool = sshMasterUp(host)
  ## (exported for test_remote_nonblocking)

proc masterUpAsync(host: string): int =
  ## The watch loop's check, never waiting: 1 up, 0 down, -1 not known yet
  ## (a check is running; ask again on a later tick).
  if gMasterCheck.hasKey(host):
    let c = gMasterCheck[host]
    let done = c.p.peekExitCode != -1
    if not done and epochTime() - c.at < 5.0: return -1
    gMasterCheck.del host
    let up = endCheck(c.p, done)
    gMasterSeen[host] = (up, epochTime())
    return ord(up)
  let p = startMasterCheck(host)
  if p == nil: return 0
  gMasterCheck[host] = (p, epochTime())
  -1

proc noteSshFailure*(host: string; blocked: bool) =
  var st = gSshRetry.mgetOrPut(host, SshHostState())
  inc st.fails
  st.lastFail = epochTime()
  st.nextTry = st.lastFail + min(1800.0, float(1 shl min(st.fails, 11)))
  if blocked: st.blocked = true
  gSshRetry[host] = st
  gSshWatch.incl host

proc sshRefusal*(host: string): string =
  ## The fail-fast message for eval / block runs when no master is up.
  let st = gSshRetry.getOrDefault(host)
  if st.blocked:
    return host & " refused connections (possible lockout); log in (M-x remote-login " & host & ")"
  result = "no ControlMaster for " & host & "; log in (M-x remote-login " & host & ")"
  if epochTime() < st.nextTry:
    result.add " [auto-retry in " & $int(st.nextTry - epochTime()) & "s]"

proc sshConfigHosts*(path = getHomeDir() / ".ssh" / "config"): seq[string] =
  ## The concrete `Host` aliases in an ssh config (patterns with * ? ! skipped).
  if not fileExists(path): return
  for raw in (try: readFile(path) except CatchableError: "").splitLines:
    let line = raw.strip
    if line.len < 5 or not line.toLowerAscii.startsWith("host") or
       line[4] notin {' ', '\t', '='}: continue
    for tok in line[5 .. ^1].replace('=', ' ').splitWhitespace:
      if tok.len > 0 and not tok.contains({'*', '?', '!'}) and tok notin result:
        result.add tok

proc remoteHostChoices*(app: App): seq[tuple[id, label: string]] =
  ## remote-login's candidates: the hosts of remote sessions open in this
  ## editor, then ~/.ssh/config's hosts. A `:dir` header still picks the
  ## method (workq, magma) per block; logging in only needs the host.
  var seen: seq[string]
  proc addNew(r: var seq[tuple[id, label: string]]; id, label: string) =
    if id.len > 0 and id notin seen:
      seen.add id; r.add (id, label)
  for key, _ in app.sessions:
    let at = key.find('@')
    if at < 0: continue
    var t = key[at + 1 .. ^1]
    let bar = t.find('|')
    if bar >= 0: t.setLen(bar)
    result.addNew(t, t)
  for t in sshConfigHosts(): result.addNew(t, t)

proc remoteLoginCmd*(app: var App; host: string) =
  ## THE login command: opens the terminal tab that creates the ControlMaster
  ## (explicit -M, the shared ControlPath, keep-alives, a persist that outlives
  ## the tab), shows ssh's exit code when it fails, and puts the host on the
  ## watch list so every dead session on it reattaches automatically once the
  ## master is up. A plain `ssh host` tab creates no control socket, so it
  ## never counts as a login -- only `ssh -O check` on the shared path does.
  if host.len == 0:
    app.palettePrompt = "remote-login host: "
    gPromptHandler = proc(app: var App; text: string) =
      if text.strip.len > 0: remoteLoginCmd(app, text.strip)
    openPalette(app, pmPrompt)
    gPromptChoices = remoteHostChoices(app)
    return
  gSshRetry.del(host)            # a fresh login resets the clock
  gSshWatch.incl host
  var ssh = "ssh -tt -M -o ControlPath=" & sshControlPath() &
            " -o ControlPersist=" & gSshPersistLogin
  for o in sshKeepAliveOpts(): ssh.add " " & o
  ssh.add " " & host
  openTerminal(app, "sh -c " & quoteShell(
    ssh & "; e=$?; echo; echo 'ssh exited with code '$e"),
    host = displayHost(host), label = "login")
  app.msg = "log in to " & host & " -- its sessions reattach once the master is up"

proc ensureSshMaster*(app: var App; host: string): bool =
  ## True if a master to `host` is up. Otherwise open the login tab (where the
  ## password prompt actually works) and return false -- the user authenticates
  ## once; the watch then reattaches the sessions on that host by itself.
  if sshMasterUp(host): return true
  try: createDir(getHomeDir() / ".ssh") except CatchableError: discard
  remoteLoginCmd(app, host)
  false

proc reattachHostSessions*(app: var App; host: string): int =
  ## Restart every dead session on HOST -- a tmux-backed one reattaches to the
  ## still-running remote REPL (`new-session -A`; its first probe line says
  ## whether the remote session and its job survived the drop). Returns how many.
  var keys: seq[string]
  for key, s in app.sessions:
    if key.endsWith("@" & host) and
       (s == nil or not s.pty.alive or s.phase == spFailed): keys.add key
  for key in keys:
    let slash = key.find('/')
    if slash < 0: continue
    if getSession(app, key[0 ..< slash], key[slash + 1 .. ^1]) != nil: inc result
  if result > 0:
    app.msg = "remote: master to " & host & " is up -- reattached " & $result &
              " session" & (if result == 1: "" else: "s")

proc probeFile(host: string): string =
  var safe = ""
  for c in host:
    if c.isAlphaNumeric or c in {'@', '.', '-', '_'}: safe.add c else: safe.add '_'
  getTempDir() / ("wkb-ssh-probe." & safe)

proc launchSshProbe(host: string) =
  ## Fire-and-forget BatchMode master attempt (never blocks the frame loop):
  ## the shell backgrounds ssh and writes its exit status + output to a temp
  ## file the watch loop reads on a later tick. BatchMode fails instead of
  ## prompting, so an unattended probe can never hang on a password.
  let f = probeFile(host)
  var ssh = "ssh -M -o ControlPath=" & sshControlPath() &
            " -o ControlPersist=" & gSshPersist &
            " -o BatchMode=yes"
  for o in sshKeepAliveOpts(): ssh.add " " & o
  ssh.add " " & host & " true"
  let inner = "rm -f " & quoteShell(f) & ".code; " &
    ssh & " > " & quoteShell(f) & ".out 2>&1; echo $? > " & quoteShell(f) & ".code"
  # startProcess, not `runCmd(... &)`: osproc leaves its pipes open in the
  # child (no close-on-exec), so a backgrounded ssh kept execCmdEx's output
  # pipe open and the call waited for the whole connection attempt -- the
  # frame loop froze for as long as an unreachable host took to time out.
  try:
    gProbeProcs.add startProcess("/bin/sh", args = ["-c", inner])
  except OSError:
    return
  gSshProbing[host] = epochTime()

proc reapProbes() =
  ## Close the probe shells that have exited (their result is in the file).
  var i = 0
  while i < gProbeProcs.len:
    if gProbeProcs[i].peekExitCode != -1:
      gProbeProcs[i].close()
      gProbeProcs.del i
    else: inc i

proc pollSshWatch*(app: var App) =
  ## Rate-limited (5s): for every host with dead sessions, notice a live master
  ## (the user logged in, or the network came back) and reattach; otherwise run
  ## the next backoff-gated probe. A pre-banner close (fail2ban) blocks the
  ## host -- no more probes until an explicit remote-login.
  if epochTime() < gSshNextWatch and gMasterCheck.len == 0: return
  if gMasterCheck.len == 0: gSshNextWatch = epochTime() + 5.0
  reapProbes()
  for host in toSeq(gSshWatch):
    let up = masterUpAsync(host)
    if up < 0: continue                  # its check is still running
    if up == 1:
      gSshWatch.excl host
      gSshRetry.del host
      discard reattachHostSessions(app, host)
      continue
    let st = gSshRetry.getOrDefault(host)
    if st.blocked: continue
    if gSshProbing.hasKey(host):
      let f = probeFile(host)
      if not fileExists(f & ".code"):
        if epochTime() - gSshProbing[host] > 60.0: gSshProbing.del host
        continue                       # still probing (or the write got lost)
      gSshProbing.del host
      let code = try: readFile(f & ".code").strip.parseInt except CatchableError: 1
      if code == 0:
        gSshWatch.excl host
        gSshRetry.del host
        discard reattachHostSessions(app, host)
      else:
        let outp = try: readFile(f & ".out") except CatchableError: ""
        let low = outp.toLowerAscii
        noteSshFailure(host, blocked =
          "kex_exchange_identification" in low or "closed by remote host" in low or
          "connection reset" in low)
      try: removeFile(f & ".code"); removeFile(f & ".out") except CatchableError: discard
      continue
    if epochTime() >= st.nextTry: launchSshProbe(host)

proc showSessionTab*(app: var App; sessKey: string) =
  ## Bring the session `lang/name` to the front of the bottom pane (shown if
  ## hidden), scrolled to its latest output.
  let parts = sessKey.split('/')
  app.termActive = -1
  app.curLang = parts[0]
  app.curSession = if parts.len > 1: parts[1] else: "default"
  app.sessionHidden = false
  if app.sessions.hasKey(sessKey) and app.sessions[sessKey] != nil:
    snapToTail(app.sessions[sessKey].pty)

proc noteCtlJob*(app: var App; sessKey: string) =
  ## A run started over the control socket (Claude in a terminal tab): show its
  ## session so the output is visible, and remember the tab to return to.
  if not app.ctlOrigin: return
  if not app.ctlReturnSet and app.termActive >= 0:
    app.ctlReturnTab = app.termActive
    app.ctlReturnSet = true
  showSessionTab(app, sessKey)

proc maybeReturnTab(app: var App): bool =
  ## Back to the terminal (Claude) once every control-socket run has finished.
  if not app.ctlReturnSet: return false
  for aj in app.jobs:
    if aj.fromCtl and not aj.applied: return false
  app.ctlReturnSet = false
  if app.ctlReturnTab >= 0 and app.ctlReturnTab < app.terminals.len:
    app.termActive = app.ctlReturnTab
  true

proc finishJob*(app: var App; i: int) =
  ## Deal with job `i` once its run is over (done or interrupted): its own
  ## `onDone` (which may queue more jobs), else just mark it applied.
  if app.jobs[i].onDone.isNil:
    app.jobs[i].applied = true
  else:
    var aj = app.jobs[i]
    aj.onDone(app, aj)
    aj.applied = true
    app.jobs[i] = aj

proc pollJobs*(app: var App): bool =
  ## Host loop, every frame: advance every session's runs without blocking and
  ## deliver finished ones. Returns true if anything finished (redraw).
  var done: seq[RunJob]
  for key, s in app.sessions.mpairs:       # collect first: finishing runs hooks
    done.add pollSession(s)
    if s != nil and '@' in key:
      let host = sessionHost(key)
      if s.phase == spFailed and s.startFailed.len > 0:
        # a remote login attempt died: count it on the host's shared clock (a
        # timeout or an abandoned prompt only backs off; the probe's own
        # output is what decides lockout blocking)
        if s.startFailed == "session ended during login" or
           s.startFailed == "login timed out":
          noteSshFailure(host, blocked = false)
        s.startFailed = ""               # note it once
      elif s.phase == spReady and not s.pty.alive:
        gSshWatch.incl host              # the link dropped mid-run: auto-reconnect
  pollSshWatch(app)                       # master-up probes + auto-reattach
  if done.len == 0: return maybeReturnTab(app)
  var userRuns = false
  for j in done:
    var quiet = false
    for i in countdown(gQuietQueries.high, 0):
      if gQuietQueries[i].job == j:
        let apply = gQuietQueries[i].apply
        gQuietQueries.delete(i)
        apply(app, j.output)
        quiet = true
    if not quiet: userRuns = true
  for j in done:
    for i in 0 ..< app.jobs.len:
      if app.jobs[i].job == j and not app.jobs[i].applied:
        finishJob(app, i)
        break
  # Keep a bounded history of finished jobs for `ctl status`.
  var keep: seq[AppJob]
  var finished = 0
  for i in countdown(app.jobs.high, 0):
    if app.jobs[i].applied:
      inc finished
      if finished > 200: continue
    keep.insert(app.jobs[i], 0)
  app.jobs = keep
  let cs = currentSession(app)
  if userRuns and cs != nil and not cs.busy: refreshObjects(app)   # not after its own query
  discard maybeReturnTab(app)
  true

proc findJob(app: var App; id: int): int =
  for i, aj in app.jobs:
    if aj.job.id == id: return i
  -1

proc submitEval*(app: var App; lang, name, code: string): int =
  ## Queue ad-hoc code in a session (ctl eval / Ctrl-Enter); returns the job id,
  ## or 0 if no session could be started.
  let s = getSession(app, lang, name)
  if s == nil: return 0
  let j = s.submit(code)
  app.jobs.add AppJob(kind: jkEval, job: j, sessKey: lang.toLowerAscii & "/" & name,
                      label: lang.toLowerAscii & " eval [" & name & "]",
                      fromCtl: app.ctlOrigin)
  noteCtlJob(app, lang.toLowerAscii & "/" & name)
  j.id

proc jobStateName(st: JobState): string =
  case st
  of jsQueued: "queued"
  of jsRunning: "running"
  of jsDone: "done"
  of jsInterrupted: "interrupted"

proc jobLine(aj: AppJob): string =
  let j = aj.job
  let t = if j.started == 0: 0.0
          elif j.finished > 0: j.finished - j.started
          else: epochTime() - j.started
  $j.id & "\t" & jobStateName(j.state) & "\t" & aj.label & "\t" &
    formatFloat(t, ffDecimal, 1) & "s"

proc jobStatus*(app: var App; id: int): string =
  ## `ctl status <id>`: "<id>\t<state>\t<label>\t<secs>", then the output once
  ## the job has finished.
  let i = findJob(app, id)
  if i < 0: return $id & "\tunknown"
  result = jobLine(app.jobs[i])
  if app.jobs[i].job.state in {jsDone, jsInterrupted}:
    result.add "\n" & app.jobs[i].job.output

proc jobsSummary*(app: App): string =
  ## `ctl jobs`: one line per tracked job, oldest first.
  for aj in app.jobs: result.add jobLine(aj) & "\n"
  if result.len == 0: result = "(no jobs)"

proc runningJobsLabel*(app: App): string =
  ## Short status-bar text while anything is queued or running, else "".
  var running, queued = 0
  for aj in app.jobs:
    case aj.job.state
    of jsRunning: inc running
    of jsQueued: inc queued
    else: discard
  if running + queued == 0: return ""
  $running & " running" & (if queued > 0: ", " & $queued & " queued" else: "")

proc jobStrip*(app: App): string =
  ## Session-panel tab-bar text: what is running (label, session, elapsed) and
  ## how many runs wait behind it -- so runs queued from anywhere (C-c C-c,
  ## `wkbenchless ctl`, an agent) are visible while they work, even when silent.
  var queued = 0
  var running: seq[string]
  for aj in app.jobs:
    case aj.job.state
    of jsQueued: inc queued
    of jsRunning:
      let secs = int(epochTime() - aj.job.started)
      let el = (if secs >= 3600: $(secs div 3600) & "h" & align($((secs mod 3600) div 60), 2, '0') & "m"
                else: $(secs div 60) & ":" & align($(secs mod 60), 2, '0'))
      let sess = aj.sessKey[aj.sessKey.find('/') + 1 .. ^1]
      let at = sess.find('@')
      let short = if at > 0: sess[0 ..< at] else: sess
      running.add "▶ " & aj.label & " [" & short & "] " & el
    else: discard
  if running.len == 0 and queued == 0: return ""
  result = running.join("  ")
  if queued > 0: result.add (if result.len > 0: "  ·  " else: "") & $queued & " queued"

proc interruptJob*(app: var App; id: int): string =
  ## Stop a queued or running job; a block's placeholder becomes the partial
  ## output plus "(interrupted)".
  let i = findJob(app, id)
  if i < 0: return "unknown job " & $id
  if app.jobs[i].job.state in {jsDone, jsInterrupted}: return "job " & $id & " already finished"
  let s = if app.sessions.hasKey(app.jobs[i].sessKey): app.sessions[app.jobs[i].sessKey] else: nil
  if s == nil or s.interrupt(id) == nil:
    # Orphaned (its session died or is gone): nothing to stop, just retire it so
    # it no longer blocks recompile or leaves its placeholder "running".
    app.jobs[i].job.state = jsInterrupted
    app.jobs[i].job.output = "(interrupted: its session had ended)"
    app.jobs[i].job.finished = epochTime()
  finishJob(app, i)
  "ok: interrupted job " & $id

proc detectRebuildCmd*(): string =
  ## The command M-x rebuild runs. Prefer a toolchain bundled under
  ## <appdir>/toolchain so hot-reload needs no system compiler: a Nim under
  ## toolchain/nim/bin (it finds its own stdlib beside it) and, if present, zig
  ## as the hermetic C backend (single binary, ships its own libc, cross-
  ## compiles -- the user's pick over tcc). Falls back to the system `nim`.
  let base = "c -d:release --hints:off -o:wkbenchless src/wkbenchless.nim"
  let dir = getAppDir()
  let bnim = dir / "toolchain" / "nim" / "bin" / "nim"
  let bzig = dir / "toolchain" / "zig" / "zig"
  var nimExe = if fileExists(bnim): bnim.quoteShell else: "nim"
  when defined(features.uirelays.figDrawSiwinGpu):
    # A GPU build needs Nim >= 2.4 (config.nims falls back to the CPU driver
    # below that). If the PATH `nim` is older, rebuild with the newest one
    # nimble installed as a package -- it fetches one for figdraw's deps --
    # rather than quietly turning this editor back into the CPU build.
    proc nimVer(exe: string): (int, int) =
      let (o, c) = runCmd(exe & " --version")
      if c != 0: return (0, 0)
      let v = o.splitLines()[0].split("Version ")
      if v.len < 2: return (0, 0)
      let p = v[1].split({'.', ' '})
      try: (parseInt(p[0]), parseInt(p[1])) except ValueError: (0, 0)
    if not fileExists(bnim) and nimVer("nim") < (2, 4):
      var best = ""
      var bestV = (0, 0)
      for d in walkDirs(getHomeDir() / ".nimble" / "pkgs2" / "nim-*"):
        let exe = d / "bin" / "nim"
        if fileExists(exe):
          let v = nimVer(exe.quoteShell)
          if v >= (2, 4) and v > bestV: best = exe; bestV = v
      if best.len > 0: nimExe = best.quoteShell
  if fileExists(bzig):
    let cc = (bzig & " cc").quoteShell     # Nim drives zig as a clang-alike
    result = nimExe & " " & "--cc:clang --clang.exe:" & cc &
             " --clang.linkerexe:" & cc & " " & base
  else:
    result = nimExe & " " & base

proc writeHandoff(app: var App): string =
  ## Preserve live REPL sessions and the terminal across the re-exec: clear
  ## FD_CLOEXEC on each pty master so it survives execv (the child processes stay
  ## alive on the slave side), and record fd+pid+identity in a temp file the new
  ## image adopts. Returns the file path ("" if nothing to hand off).
  when defined(posix):
    var blob = ""
    for key, s in app.sessions:
      # Only ready sessions: the new image adopts them AS ready. One still
      # logging in is dropped (a tmux one is just reattached on the next run).
      if s != nil and s.pty.alive and s.phase == spReady:
        discard fcntl(s.pty.master, F_SETFD, 0.cint)     # clear CLOEXEC
        let parts = key.split('/')
        blob.add "S\t" & $s.pty.master & "\t" & $s.pty.pid & "\t" &
                 parts[0] & "\t" & (if parts.len > 1: parts[1] else: "default") & "\n"
        for h in app.ranIn.getOrDefault(key):   # what already ran there stays fresh
          blob.add "H\t" & key & "\t" & h & "\n"
    for i, t in app.terminals:
      if t.pty.alive:
        discard fcntl(t.pty.master, F_SETFD, 0.cint)
        blob.add "T\t" & $t.pty.master & "\t" & $t.pty.pid & "\t" &
                 t.label & "\t" & $i & "\t" & $app.termActive & "\t" &
                 t.cmd & "\t" & $t.kind & "\t" & t.host & "\n"
    if blob.len == 0: return ""
    let path = getTempDir() / ("wkbenchless-handoff." & $getpid())
    writeFile(path, blob)
    path
  else: ""

proc adoptHandoff*(app: var App): tuple[terminals: seq[Terminal]; active: int] =
  ## If a hot reload handed off sessions/terminals (WKB_HANDOFF), rebuild the REPL
  ## sessions here and return the inherited terminals (fd/pid/label/cmd) for the
  ## host to adopt, plus the index that was active. Called once at startup after
  ## configure() (so gRepls is populated).
  result = (terminals: @[], active: -1)
  when defined(posix):
    let path = getEnv("WKB_HANDOFF")
    if path.len == 0 or not fileExists(path): return
    let blob = readFile(path)
    removeFile(path); delEnv("WKB_HANDOFF")
    for line in blob.splitLines():
      let f = line.split('\t')
      if f.len == 3 and f[0] == "H":
        app.ranIn.mgetOrPut(f[1], initHashSet[string]()).incl f[2]
        continue
      if f.len < 5: continue
      let fd = cint(parseInt(f[1]))
      discard fcntl(fd, F_SETFL, O_NONBLOCK)
      discard fcntl(fd, F_SETFD, FD_CLOEXEC)             # re-arm for the next reload
      if f[0] == "S" and gRepls.hasKey(f[3]):
        let sess = Session(pty: Pty(master: fd, pid: Pid(parseInt(f[2]))),
                           spec: specFor(gRepls[f[3]], f[4]))   # remote: keeps its stager
        sess.pty.useSessionView()
        if sess.spec.tmuxName.len > 0:
          # The child is `tmux -CC`, already in control mode: without the
          # adapter, the prime below would be sent to tmux AS commands.
          sess.pty.tmuxTarget = sess.spec.tmuxName
          sess.pty.ctlActive = true
        # Re-define the run driver so a reload also upgrades it in live sessions
        # (the REPL reads it once it is idle; its echo is filtered from the pane).
        sess.pty.feed(sess.spec.prime)
        app.sessions[f[3] & "/" & f[4]] = sess
      elif f[0] == "T":
        let idx = (if f.len > 4: (try: parseInt(f[4]) except: -1) else: -1)
        result.terminals.add Terminal(
          pty: Pty(master: fd, pid: Pid(parseInt(f[2]))),
          label: f[3], cmd: (if f.len > 6: f[6] else: f[3]), started: true,
          kind: (if f.len > 7: parseEnum[TabKind](f[7], tkShell) else: tkShell),
          host: (if f.len > 8: f[8] else: ""))
        if f.len > 5 and f[5] == $idx: result.active = idx

proc nimblePkgSourceDir(): string =
  ## For a binary put on PATH by `nimble install <github-url>` (which lands in
  ## ~/.nimble/bin while the sources live under ~/.nimble/pkgs2/<pkg>-<hash>/):
  ## the newest wkbenchless-* package dir that actually carries the source.
  for base in [getHomeDir() / ".nimble" / "pkgs2",
               getHomeDir() / ".nimble" / "pkgs"]:
    if not dirExists(base): continue
    var best = ""
    var bestT: times.Time
    for kind, path in walkDir(base):
      if kind != pcDir or not lastPathPart(path).startsWith("wkbenchless-"): continue
      # nimble flattens src/ into the package dir (wkbenchless.nim at its top)
      for main in [path / "src" / "wkbenchless.nim", path / "wkbenchless.nim"]:
        if fileExists(main):
          let t = getLastModificationTime(main)
          if best.len == 0 or t > bestT: best = path; bestT = t
          break
    if best.len > 0: return best

proc resolveBuildDir(): string =
  ## Directory to run the reload rebuild in -- one that actually has src/.
  ## In order: alongside the binary (working tree, or an install that kept its
  ## source); the git checkout this binary was compiled from; else the nimble
  ## package source dir (installed via a github URL). Falls back to getAppDir()
  ## so the caller's existing "no src -> fail" message still fires if all miss.
  if dirExists(getAppDir() / "src"): return getAppDir()
  # a nimble install: the binary sits in its package dir, with src/ flattened
  # beside it (wkbenchless.nim, src/config.nims, wkbbuild.nims, vendor/). A
  # later `nimble install` makes a new package dir: rebuild from the newest,
  # so M-x rebuild moves the running editor onto it (its own would rebuild
  # the old source, sessions kept but nothing new).
  if fileExists(getAppDir() / "wkbenchless.nim"):
    if "/.nimble/pkgs" in getAppDir().replace('\\', '/'):
      let newest = nimblePkgSourceDir()
      if newest.len > 0: return newest
    return getAppDir()
  const SourceRoot = currentSourcePath().parentDir.parentDir  # <repo>/src/.. = <repo>
  if dirExists(SourceRoot / ".git") and dirExists(SourceRoot / "src"):
    return SourceRoot
  let nimbleSrc = nimblePkgSourceDir()
  if nimbleSrc.len > 0: return nimbleSrc
  if dirExists(SourceRoot / "src"): return SourceRoot   # last resort: no .git, still there
  return getAppDir()

proc recompileConfig*(app: var App) =
  ## Rebuild the editor (with its packages and config) and restart into
  ## the new build, keeping the open file, the cursor, the sessions and the
  ## terminals. A compile error is shown in the panel and nothing changes.
  # (The xmonad model: rebuild the binary, re-exec ourselves on success.)
  when not defined(posix):
    app.msg = "rebuild: only implemented on POSIX so far"
    return
  else:
    let busy = runningJobsLabel(app)
    if busy.len > 0:              # jobs are not handed off: their results would be lost
      app.msg = "rebuild: jobs in progress (" & busy & ") -- wait, or interrupt them first"
      return
    app.msg = "recompiling..."
    # Rebuild from a directory that actually has the source (see resolveBuildDir).
    # When the binary was `nimble install`ed, getAppDir() can be a binary-only
    # dir with no src/, where rebuilding fails silently. This self-heals: a
    # successful reload re-execs the freshly built binary from the resolved dir.
    let dir = resolveBuildDir()
    if gRebuildCmd.len == 0: gRebuildCmd = detectRebuildCmd()
    var buildCmd = gRebuildCmd
    if not fileExists(dir / "src" / "wkbenchless.nim") and fileExists(dir / "wkbenchless.nim"):
      buildCmd = buildCmd.replace("src/wkbenchless.nim", "wkbenchless.nim")   # nimble layout
    # A machine that rebuilds has `nim`, and the rebuilt editor compiles
    # config.nim with it. The VM and the built-in builder (Nim's compiler
    # inside the editor, ~20 s of every build) exist for machines without
    # `nim`, so a rebuild leaves them out; nimble install and the releases keep
    # them. WKB_REBUILD_FULL=1 keeps them in a rebuild too.
    let lean = getEnv("WKB_REBUILD_FULL").len == 0 and getEnv("WKB_NO_VM_CONFIG").len == 0
    if lean: putEnv("WKB_NO_VM_CONFIG", "1")
    let (outp, code) = runCmd(buildCmd, workingDir = dir)
    if lean: delEnv("WKB_NO_VM_CONFIG")
    if code != 0:
      stderr.write("-- rebuild FAILED --\n$ " & buildCmd & "\n" & outp & "\n")
      # surface the first real error line in the status bar
      var firstErr = ""
      for ln in outp.splitLines():
        if "Error:" in ln or " error:" in ln: firstErr = strutils.strip(ln); break
      app.msg = "rebuild failed" & (if firstErr.len > 0: " -- " & firstErr else: " (see launch terminal)")
      return
    # persist the buffer so edits survive the exec
    var fileArg = app.filePath
    if fileArg.len == 0:
      fileArg = getTempDir() / "wkbenchless-scratch.org"
      writeFile(fileArg, app.ed.fullText())
    elif app.ed.changed:
      var disk: DiskVersion
      if not hasBackend(app.filePath) and changedOnDisk(app, disk):
        app.msg = "not reloaded: " & extractFilename(app.filePath) &
                  " changed on disk -- save or revert-buffer first"
        return
      discard app.writeActive()
    let line = app.ed.currentLine
    # Hand the live sessions + terminal off to the new image instead of killing
    # them: their pty masters survive execv (CLOEXEC cleared) and, because execv
    # keeps our PID, we stay the parent of those child processes.
    let handoff = writeHandoff(app)
    # Exec the freshly built binary by its known path, NOT getAppFilename():
    # the rebuild replaced our on-disk file, so /proc/self/exe now reads
    # ".../wkbenchless (deleted)", which would make execv fail with ENOENT. `dir` was
    # captured before the build, and the rebuild writes `-o:wkbenchless` into it.
    let bin = dir / "wkbenchless"
    if not fileExists(bin):
      app.msg = "rebuild: built binary not found at " & bin; return
    if handoff.len > 0: putEnv("WKB_HANDOFF", handoff)
    # Defer the execv to the host: it owns the terminal's screen grid, which it
    # snapshots (so a TUI looks identical after reload) just before re-exec.
    app.reloadBin = bin; app.reloadFile = fileArg; app.reloadLine = line
    app.reloadPending = true

proc execReload*(app: var App) =
  ## Re-exec the freshly built binary, restoring the file + cursor. Called by the
  ## host after it has stashed the terminal grid (WKB_TERMGRID) and sessions.
  when defined(posix):
    let argv = allocCStringArray(@[app.reloadBin, app.reloadFile, "--goto", $app.reloadLine])
    discard execv(app.reloadBin.cstring, argv)
    app.msg = "rebuild: exec failed (" & app.reloadBin & ")"   # only if execv failed
    app.reloadPending = false

const defaultConfigTemplate = staticRead("vmconfig_default.nims")  ## seeds config.nim
var gConfigReload*: proc(app: var App): string  ## M-x reload-config (set by the loader)

proc userConfigFile*(): string =
  ## The user's one config file: ~/.config/wkbenchless/config.nim, or WKB_CONFIG.
  ## Compiled into a cached library (wkbnativeconfig); interpreted by the VM
  ## where no `nim` is installed (wkbvmconfig). Deep changes go in a package.
  let env = getEnv("WKB_CONFIG")
  if env.len > 0: expandTilde(env)
  else: getConfigDir() / "wkbenchless" / "config.nim"

proc migrateConfigNims*(): bool =
  ## A config.nims from the interpreted-config days becomes config.nim (same
  ## API); the old file is kept as config.nims.bak. True when it moved.
  let nims = userConfigFile().changeFileExt("nims")
  if fileExists(userConfigFile()) or not fileExists(nims): return false
  try:
    copyFile(nims, userConfigFile())
    moveFile(nims, nims & ".bak")
    true
  except OSError, IOError: false

proc seedConfig*(): bool =
  ## Create config.nim from the built-in template if it does not exist yet.
  ## True when the file exists afterwards (created now or already there).
  let p = userConfigFile()
  if fileExists(p): return true
  try:
    createDir(p.parentDir)
    writeFile(p, defaultConfigTemplate)
    true
  except OSError, IOError:
    false

proc editConfig*(app: var App) =
  ## Open your config file (~/.config/wkbenchless/config.nim), creating it
  ## from the template on first use. reload-config applies it.
  if app.editMode != emNone: app.msg = "exit src-edit first (C-c e)"; return
  discard migrateConfigNims()
  let p = userConfigFile()
  var note = ""
  if not fileExists(p):
    if not seedConfig():
      app.msg = "could not create " & p; return
    note = "created " & p & " -- "
  app.filePath = p
  app.ed.lang = fileExtToLanguage(".nim")
  app.loadActive()
  app.docLang = "nim"
  app.msg = note & "editing config -- apply with C-c r (M-x reload-config)"

proc reloadConfig*(app: var App) =
  ## Apply config.nim in the running editor: no rebuild, no restart.
  if gConfigReload == nil:
    app.msg = "reload-config: this build cannot load a config (no nim, no VM)"
  else:
    app.msg = gConfigReload(app)

# -- terminal / panel ------------------------------------------------------
var gTerminalDir*: string   ## config override for the terminal cwd ("" = auto)
var gAgendaDir*: string     ## the project folder the agenda scans ("" = no agenda)
var gAgendaExclude* = "vendor node_modules third_party"  ## folders the agenda skips

proc projectRoot*(app: App): string =
  ## The nearest ancestor of the current file that contains .git (else the
  ## file's dir, else the cwd).
  var cur = if app.filePath.len > 0: parentDir(app.filePath) else: getCurrentDir()
  let startDir = cur
  while cur.len > 1:
    if dirExists(cur / ".git"): return cur
    let up = parentDir(cur)
    if up == cur: break
    cur = up
  startDir

proc terminalDir*(app: App): string =
  ## Where a new terminal starts: config gTerminalDir if set, else project root.
  if gTerminalDir.len > 0: expandTilde(gTerminalDir) else: projectRoot(app)

proc openTerminal*(app: var App; cmd: string; kind = tkShell; host = "";
                   label = "") =
  ## Open `cmd` in its own bottom-panel terminal tab. Reuses an existing tab
  ## running the same command (so M-t twice doesn't stack bash tabs); otherwise
  ## adds a new one. Each terminal keeps its own PTY, so opening claude after a
  ## bash terminal no longer kills the bash session. `kind`/`host` are what its
  ## chip shows (an agent; a login to a host); `label` overrides the default
  ## tab name, the command's first word ("claude", "bash", ...).
  let label = if label.len > 0: label else: cmd.splitWhitespace()[0]
  let kind = if kind == tkShell and cmd.splitWhitespace()[0] in gAgentCmds: tkAgent
             else: kind
  for i, t in app.terminals:
    if t.cmd == cmd:
      # The earlier run of this exact command already ended (an ssh drop,
      # say) -- respawn it instead of just focusing a dead pane. The auto-
      # retire below only drops a dead tab once the user has moved off it, so
      # reattaching (e.g. `ssh host tmux attach -t name` after the connection
      # comes back) needs this: reopening the SAME command is how it retries.
      if t.started and not t.pty.alive:
        closePty(app.terminals[i].pty)
        app.terminals[i].pty = notRunningPty()
        app.terminals[i].started = false
      app.termActive = i
      app.sessionHidden = false
      app.focus = "session"
      app.msg = "terminal: " & label
      return
  app.terminals.add Terminal(pty: notRunningPty(), label: label, cmd: cmd,
                            kind: kind, host: host)
  app.termActive = app.terminals.len - 1
  app.sessionHidden = false
  app.focus = "session"
  app.msg = "terminal: " & label

proc showPanel*(app: var App) =
  ## Show the bottom panel (sessions and terminals) and focus it.
  app.sessionHidden = false; app.focus = "session"; app.msg = "panel shown"

proc togglePanel*(app: var App) =
  ## Show or hide the bottom panel (sessions and terminals).
  app.sessionHidden = not app.sessionHidden
  if not app.sessionHidden: app.focus = "session"
  app.msg = "panel " & (if app.sessionHidden: "hidden" else: "shown")

# -- vim mode --------------------------------------------------------------
# Normal, Insert, Visual (v) and Visual Line (V). Positions are buffer offsets
# and columns count characters, so lines with multibyte text work; moves go
# through `moveCaret`, which scrolls only as far as the caret needs (up/down
# keep aiming at the column they started from, as vim's j/k do).

proc vimLineEnd(app: App; line: int): int =
  ## Offset of the end of 0-based `line` (its '\L', or the buffer's end).
  app.ed.lineStart(line) + app.ed.getLineText(line).len

proc vimNormalClamp(app: App; pos: int): int =
  ## Normal and visual modes sit ON a character, never past the last one
  ## (an empty line is the exception: there is nothing to sit on).
  let line = app.ed.lineOfOffset(pos)
  let a = app.ed.lineStart(line)
  let e = vimLineEnd(app, line)
  if e > a and pos >= e: app.ed.prevCharOffset(e) else: pos

proc vimUpdateVisual(app: var App) =
  ## Re-draw the selection from the anchor to the caret (inclusive), or whole
  ## lines in Visual Line.
  let c = app.ed.caret
  case app.vimMode
  of vmVisual:
    let a = min(app.vimAnchor, c)
    let b = max(app.vimAnchor, c)
    app.ed.setSelection(a, max(a, app.ed.nextCharOffset(b) - 1))
  of vmVisualLine:
    let l1 = min(app.ed.lineOfOffset(app.vimAnchor), app.ed.lineOfOffset(c))
    let l2 = max(app.ed.lineOfOffset(app.vimAnchor), app.ed.lineOfOffset(c))
    let e = vimLineEnd(app, l2)
    app.ed.setSelection(app.ed.lineStart(l1), if e > app.ed.lineStart(l1): e - 1 else: e)
  else: discard

proc vimPut(app: var App; pos: int; keepColumn = false) =
  ## Move the caret (clamped as the mode wants) and follow with the selection.
  let p = if app.vimMode == vmInsert: pos else: vimNormalClamp(app, pos)
  if not keepColumn: app.vimEol = false        # a sideways move ends "stick to $"
  app.ed.moveCaret(p, keepColumn)
  vimUpdateVisual(app)

proc vimVertical(app: var App; dLines: int) =
  ## j / k: the same column (the one the run of j/k started from) on the line
  ## `dLines` away, or the end of a shorter line.
  let line = clamp(app.ed.currentLine + dLines, 0, app.ed.getLineCount() - 1)
  let target = if app.vimEol: vimLineEnd(app, line)        # after $: line ends
               else: app.ed.columnOffset(line, app.ed.currentCol)
  vimPut(app, target, keepColumn = true)

proc vimHorizontal(app: var App; n: int) =
  ## h / l: within the line only.
  var p = app.ed.caret
  let line = app.ed.currentLine
  let a = app.ed.lineStart(line)
  let e = vimLineEnd(app, line)
  for _ in 0 ..< abs(n):
    if n < 0:
      if p > a: p = app.ed.prevCharOffset(p)
    elif p < e: p = app.ed.nextCharOffset(p)
  vimPut(app, p)

proc vimGotoLine(app: var App; line: int) =
  ## gg / G: the line's first non-blank.
  let ln = clamp(line, 0, app.ed.getLineCount() - 1)
  let t = app.ed.getLineText(ln)
  var i = 0
  while i < t.len and t[i] in {' ', '\t'}: inc i
  vimPut(app, app.ed.lineStart(ln) + i)

proc vimFirstNonBlank(app: var App) =
  vimGotoLine(app, app.ed.currentLine)

proc vimToEol(app: var App; append = false) =
  ## $ (on the last character) or, for A, past it.
  let e = vimLineEnd(app, app.ed.currentLine)
  if append: app.ed.moveCaret(e) else: vimPut(app, e)
  app.vimEol = true                        # j/k after $ stay at the line end

proc isVimWord(c: char): bool = c in {'a'..'z', 'A'..'Z', '0'..'9', '_'} or ord(c) >= 0x80

proc vimCharClass(c: char): int =
  ## 0 blank / newline, 1 word, 2 punctuation: a vim word is a run of one class.
  if c in {' ', '\t', '\L'}: 0 elif isVimWord(c): 1 else: 2

proc vimText(app: App; p: int): char =
  if p >= app.ed.len: '\L' else: app.ed[p]

proc vimWordForwardPos(app: App; start: int): int =
  ## w: the start of the next word (across lines; an empty line counts).
  var p = start
  let n = app.ed.len
  let cls = vimCharClass(vimText(app, p))
  if cls != 0:
    while p < n and vimCharClass(vimText(app, p)) == cls: inc p
  while p < n:
    let c = vimText(app, p)
    if c == '\L' and p + 1 <= n and vimText(app, p + 1) == '\L': return p + 1
    if vimCharClass(c) != 0: break
    inc p
  p

proc vimWordEndPos(app: App; start: int): int =
  ## e: the end of this word, or of the next one when already at an end.
  var p = start + 1
  let n = app.ed.len
  while p < n and vimCharClass(vimText(app, p)) == 0: inc p
  let cls = vimCharClass(vimText(app, p))
  while p + 1 < n and vimCharClass(vimText(app, p + 1)) == cls: inc p
  min(p, max(0, n - 1))

proc vimWordBackwardPos(app: App; start: int): int =
  ## b: the start of this word, or of the previous one when already at a start.
  var p = start - 1
  while p > 0 and vimCharClass(vimText(app, p)) == 0: dec p
  let cls = vimCharClass(vimText(app, p))
  while p > 0 and vimCharClass(vimText(app, p - 1)) == cls: dec p
  max(0, p)

proc vimCount(app: var App): int =
  ## The count typed before a command (1 when none), consumed.
  result = 1
  if app.vimCountStr.len > 0:
    try: result = max(1, parseInt(app.vimCountStr)) except ValueError: discard
  app.vimCountStr = ""

proc vimYank(app: var App; text: string) =
  ## The register is the system clipboard; a linewise yank ends in '\n'.
  putClipboardText(text)

proc vimLinesText(app: App; l1, l2: int): string =
  for l in l1 .. l2: result.add app.ed.getLineText(l) & "\n"

proc vimDeleteRange(app: var App; a, b: int; yank = true) =
  ## Delete [a, b) (charwise), yanking it first.
  if b <= a: return
  app.ed.setSelection(a, b - 1)
  if yank: vimYank(app, app.ed.getSelectedText())
  app.ed.deleteSelection()
  app.ed.moveCaret(a)

proc vimDeleteLines(app: var App; l1, l2: int) =
  ## dd / Vd: yank the lines, then delete them.
  ## One edit, so one `u` brings them all back.
  vimYank(app, vimLinesText(app, l1, l2))
  let e = vimLineEnd(app, l2)
  if e < app.ed.len:                              # take the lines and their '\L'
    vimDeleteRange(app, app.ed.lineStart(l1), e + 1, yank = false)
  elif l1 > 0:                                    # the last line: the '\L' before it
    vimDeleteRange(app, app.ed.lineStart(l1) - 1, e, yank = false)
  else:                                           # the whole buffer
    vimDeleteRange(app, 0, e, yank = false)
  vimGotoLine(app, min(l1, app.ed.getLineCount() - 1))

proc vimMotionEnd(app: var App; motion: char; n: int): int =
  ## Where an operator's motion (d{motion}, y{motion}, c{motion}) ends, -1 if
  ## it is not one: exclusive, as in vim.
  var p = app.ed.caret
  case motion
  of 'w':
    for _ in 0 ..< n: p = vimWordForwardPos(app, p)
    # dw at the last word of a line stops at the line's end, as in vim
    let e = vimLineEnd(app, app.ed.currentLine)
    if p > e and app.ed.caret < e: p = e
  of 'e':
    for _ in 0 ..< n: p = vimWordEndPos(app, p)
    p = app.ed.nextCharOffset(p)
  of '$': p = vimLineEnd(app, app.ed.currentLine)
  of 'l': p = min(vimLineEnd(app, app.ed.currentLine), p + n)
  else: p = -1
  p

proc vimEnterVisual(app: var App; mode: VimMode) =
  app.vimMode = mode
  app.vimAnchor = app.ed.caret
  vimUpdateVisual(app)

proc vimLeaveVisual(app: var App) =
  app.vimMode = vmNormal
  app.ed.deselect()

proc vimSelectionRange(app: App): (int, int) =
  ## The visual selection as [a, b) offsets.
  let c = app.ed.caret
  if app.vimMode == vmVisualLine:
    let l1 = min(app.ed.lineOfOffset(app.vimAnchor), app.ed.lineOfOffset(c))
    let l2 = max(app.ed.lineOfOffset(app.vimAnchor), app.ed.lineOfOffset(c))
    (l1, l2)
  else:
    let a = min(app.vimAnchor, c)
    (a, app.ed.nextCharOffset(max(app.vimAnchor, c)))

proc vimVisualOperator(app: var App; op: char) =
  ## d / x / y / c on the visual selection.
  let (a, b) = vimSelectionRange(app)
  let lines = app.vimMode == vmVisualLine
  app.ed.deselect()
  app.vimMode = vmNormal
  case op
  of 'y':
    if lines:
      vimYank(app, vimLinesText(app, a, b))
      vimGotoLine(app, a)
    else:
      app.ed.setSelection(a, b - 1)
      vimYank(app, app.ed.getSelectedText())
      app.ed.deselect()
      vimPut(app, a)
  of 'd', 'x':
    if lines: vimDeleteLines(app, a, b)
    else: vimDeleteRange(app, a, b); vimPut(app, a)
  of 'c':
    if lines:
      vimYank(app, vimLinesText(app, a, b))
      vimDeleteRange(app, app.ed.lineStart(a), vimLineEnd(app, b), yank = false)
    else: vimDeleteRange(app, a, b)
    app.vimMode = vmInsert
  else: discard

proc vimPaste(app: var App; before: bool) =
  ## p / P: a linewise register goes on its own line(s) below / above.
  let text = getClipboardText()
  if text.len == 0: return
  if text.endsWith("\n"):
    let line = app.ed.currentLine
    if before:
      app.ed.moveCaret(app.ed.lineStart(line))
      app.ed.insertText(text)
      vimGotoLine(app, line)
    else:
      app.ed.moveCaret(vimLineEnd(app, line))
      app.ed.insertText("\n" & text[0 ..< text.len - 1])
      vimGotoLine(app, line + 1)
  else:
    let at = if before or app.ed.caret >= vimLineEnd(app, app.ed.currentLine): app.ed.caret
             else: app.ed.nextCharOffset(app.ed.caret)
    app.ed.moveCaret(at)
    app.ed.insertText(text)
    vimPut(app, app.ed.prevCharOffset(app.ed.caret))

proc vimMotion(app: var App; c: char; n: int): bool =
  ## The moves shared by Normal and Visual; true if `c` was one.
  result = true
  case c
  of 'h': vimHorizontal(app, -n)
  of 'l', ' ': vimHorizontal(app, n)
  of 'j': vimVertical(app, n)
  of 'k': vimVertical(app, -n)
  of 'w':
    var p = app.ed.caret
    for _ in 0 ..< n: p = vimWordForwardPos(app, p)
    vimPut(app, p)
  of 'b':
    var p = app.ed.caret
    for _ in 0 ..< n: p = vimWordBackwardPos(app, p)
    vimPut(app, p)
  of 'e':
    var p = app.ed.caret
    for _ in 0 ..< n: p = vimWordEndPos(app, p)
    vimPut(app, p)
  of '0': vimPut(app, app.ed.lineStart(app.ed.currentLine))
  of '^': vimFirstNonBlank(app)
  of '$': vimToEol(app)
  of 'G': vimGotoLine(app, if app.vimHadCount: n - 1 else: app.ed.getLineCount() - 1)
  else: result = false

proc vimWordObject(app: App; around, big: bool): (int, int) =
  ## iw / aw (iW / aW: blank-separated WORDs) as [a, b) on the caret's line:
  ## the run of one character class under the caret; `around` adds the blanks
  ## after it (or, at the line's end, before it), or for a run of blanks the
  ## word after them.
  let line = app.ed.currentLine
  let ls = app.ed.lineStart(line)
  let le = vimLineEnd(app, line)
  if le == ls: return (ls, ls)
  proc cls(c: char): int =
    let k = vimCharClass(c)
    if big and k != 0: 1 else: k
  let p = min(app.ed.caret, le - 1)
  let k = cls(vimText(app, p))
  var a = p
  while a > ls and cls(vimText(app, a - 1)) == k: dec a
  var b = p
  while b < le and cls(vimText(app, b)) == k: inc b
  if around:
    if k != 0:
      var t = b
      while t < le and cls(vimText(app, t)) == 0: inc t
      if t > b: b = t
      else:
        while a > ls and cls(vimText(app, a - 1)) == 0: dec a
    elif b < le:
      let k2 = cls(vimText(app, b))
      while b < le and cls(vimText(app, b)) == k2: inc b
  (a, b)

proc vimBlankLine(app: App; line: int): bool =
  app.ed.getLineText(line).strip().len == 0

proc vimParagraphObject(app: App; around: bool): (int, int) =
  ## ip / ap as a line range: the run of non-blank (or blank) lines around
  ## the caret; `around` adds the blank lines after it (at the end of the
  ## buffer, those before it), or for blank lines the paragraph after them.
  let last = app.ed.getLineCount() - 1
  let cur = app.ed.currentLine
  let b = vimBlankLine(app, cur)
  var l1 = cur
  var l2 = cur
  while l1 > 0 and vimBlankLine(app, l1 - 1) == b: dec l1
  while l2 < last and vimBlankLine(app, l2 + 1) == b: inc l2
  if around:
    var t = l2
    if not b:
      while t < last and vimBlankLine(app, t + 1): inc t
      if t > l2: l2 = t
      else:
        while l1 > 0 and vimBlankLine(app, l1 - 1): dec l1
    else:
      while t < last and not vimBlankLine(app, t + 1): inc t
      l2 = t
  (l1, l2)

proc vimTextObject(app: var App; who: char; around: bool; obj: char) =
  ## A text object after `v` (who = 'v': select it) or an operator (d / y / c).
  case obj
  of 'w', 'W':
    let (a, b) = vimWordObject(app, around, big = obj == 'W')
    if b <= a: return
    if who == 'v':
      app.vimMode = vmVisual
      app.vimAnchor = a
      vimPut(app, app.ed.prevCharOffset(b))
      return
    case who
    of 'd': vimDeleteRange(app, a, b); vimPut(app, app.ed.caret)
    of 'y':
      app.ed.setSelection(a, b - 1)
      vimYank(app, app.ed.getSelectedText())
      app.ed.deselect()
      vimPut(app, a)
    of 'c': vimDeleteRange(app, a, b); app.vimMode = vmInsert
    else: discard
  of 'p':
    let (l1, l2) = vimParagraphObject(app, around)
    if who == 'v':                               # vip is linewise, as in vim
      app.vimMode = vmVisualLine
      app.vimAnchor = app.ed.lineStart(l1)
      vimPut(app, app.ed.lineStart(l2))
      return
    case who
    of 'd': vimDeleteLines(app, l1, l2)
    of 'y': vimYank(app, vimLinesText(app, l1, l2)); vimGotoLine(app, l1)
    of 'c':
      vimYank(app, vimLinesText(app, l1, l2))
      vimDeleteRange(app, app.ed.lineStart(l1), vimLineEnd(app, l2), yank = false)
      app.vimMode = vmInsert
    else: discard
  else: discard

proc vimNormalChar(app: var App; c: char) =
  # a count: 3j, 2dd ('0' alone is a motion)
  if c in {'1'..'9'} or (c == '0' and app.vimCountStr.len > 0):
    app.vimCountStr.add c
    return
  app.vimHadCount = app.vimCountStr.len > 0
  let n = vimCount(app)
  let visual = app.vimMode in {vmVisual, vmVisualLine}
  # the second key of g?, d?, y?, c?
  let pending = app.vimPending
  if pending.len > 0:
    app.vimPending = ""
    if pending == "g":
      if c == 'g': vimGotoLine(app, if app.vimHadCount: n - 1 else: 0)
      return
    if pending.len == 2:                            # di / ya / vi ...: `c` names the object
      vimTextObject(app, pending[0], pending[1] == 'a', c)
      return
    let op = pending[0]
    if c in {'i', 'a'}:                             # d / y / c, then a text object
      app.vimPending = pending & c
      return
    if c == op:                                     # dd yy cc: whole lines
      let l1 = app.ed.currentLine
      let l2 = min(l1 + n - 1, app.ed.getLineCount() - 1)
      case op
      of 'd': vimDeleteLines(app, l1, l2)
      of 'y': vimYank(app, vimLinesText(app, l1, l2))
      of 'c':
        vimYank(app, vimLinesText(app, l1, l2))
        let t = app.ed.getLineText(l1)
        var ind = 0
        while ind < t.len and t[ind] in {' ', '\t'}: inc ind
        vimDeleteRange(app, app.ed.lineStart(l1) + ind, vimLineEnd(app, l2), yank = false)
        app.vimMode = vmInsert
      else: discard
      return
    # cw acts like ce (vim's exception)
    let m = if op == 'c' and c == 'w': 'e' else: c
    let e = vimMotionEnd(app, m, n)
    if e < 0: return
    let a = app.ed.caret
    case op
    of 'd': vimDeleteRange(app, a, e); vimPut(app, app.ed.caret)
    of 'y':
      app.ed.setSelection(a, e - 1); vimYank(app, app.ed.getSelectedText())
      app.ed.deselect(); vimPut(app, a)
    of 'c': vimDeleteRange(app, a, e); app.vimMode = vmInsert
    else: discard
    return
  if vimMotion(app, c, n): return
  if visual:
    case c
    of 'd', 'x', 'y', 'c': vimVisualOperator(app, c)
    of 's': vimVisualOperator(app, 'c')
    of 'o':                                        # the other end
      let a = app.vimAnchor
      app.vimAnchor = app.ed.caret
      vimPut(app, a)
    of 'v':
      if app.vimMode == vmVisual: vimLeaveVisual(app)
      else: (app.vimMode = vmVisual; vimUpdateVisual(app))
    of 'V':
      if app.vimMode == vmVisualLine: vimLeaveVisual(app)
      else: (app.vimMode = vmVisualLine; vimUpdateVisual(app))
    of 'g': app.vimPending = "g"
    of 'i', 'a': app.vimPending = "v" & c          # vip, vaw ...
    of 'p', 'P':
      let (a, b) = vimSelectionRange(app)
      let lines = app.vimMode == vmVisualLine
      app.ed.deselect(); app.vimMode = vmNormal
      if lines: vimDeleteRange(app, app.ed.lineStart(a), vimLineEnd(app, b), yank = false)
      else: vimDeleteRange(app, a, b, yank = false)
      app.ed.insertText(getClipboardText())
    else: discard
    return
  case c
  of 'g', 'd', 'y', 'c':
    app.vimPending = $c
  of 'D': vimDeleteRange(app, app.ed.caret, vimLineEnd(app, app.ed.currentLine)); vimPut(app, app.ed.caret)
  of 'C': vimDeleteRange(app, app.ed.caret, vimLineEnd(app, app.ed.currentLine)); app.vimMode = vmInsert
  of 'x':
    let e = min(vimLineEnd(app, app.ed.currentLine),
                block:
                  var p = app.ed.caret
                  for _ in 0 ..< n: p = app.ed.nextCharOffset(p)
                  p)
    vimDeleteRange(app, app.ed.caret, e); vimPut(app, app.ed.caret)
  of 's':
    vimDeleteRange(app, app.ed.caret, min(vimLineEnd(app, app.ed.currentLine),
                                         app.ed.nextCharOffset(app.ed.caret)))
    app.vimMode = vmInsert
  of 'i': app.vimMode = vmInsert
  of 'I': vimFirstNonBlank(app); app.vimMode = vmInsert
  of 'a':
    app.vimMode = vmInsert
    if app.ed.caret < vimLineEnd(app, app.ed.currentLine):
      app.ed.moveCaret(app.ed.nextCharOffset(app.ed.caret))
  of 'A': app.vimMode = vmInsert; vimToEol(app, append = true)
  of 'o': app.ed.insertLineBelow(); app.vimMode = vmInsert
  of 'O': app.ed.insertLineAbove(); app.vimMode = vmInsert
  of 'v': vimEnterVisual(app, vmVisual)
  of 'V': vimEnterVisual(app, vmVisualLine)
  of 'u':                                          # the caret to where it changed
    for _ in 0 ..< n: app.ed.undo()
    vimPut(app, app.ed.lastChangeStart)
  of 'p': (for _ in 0 ..< n: vimPaste(app, before = false))
  of 'P': (for _ in 0 ..< n: vimPaste(app, before = true))
  of 'J': (for _ in 0 ..< n: app.ed.joinLines())
  else: discard

proc vimHandle*(app: var App; e: Event): bool =
  ## True if consumed. Insert mode takes only Esc (typing goes to the
  ## editor); Normal and Visual take every key.
  if app.vimMode == vmInsert:
    if e.kind == KeyDownEvent and e.key == KeyEsc:
      app.vimMode = vmNormal
      let p = app.ed.caret
      if p > app.ed.lineStart(app.ed.currentLine): vimPut(app, app.ed.prevCharOffset(p))
      else: vimPut(app, p)
      return true
    return false
  case e.kind
  of TextInputEvent:
    for ch in e.text:
      if ch != '\0': vimNormalChar(app, ch); break
    return true
  of KeyDownEvent:
    if CtrlPressed in e.mods:
      case e.key
      of KeyR: (app.ed.redo(); vimPut(app, app.ed.lastChangeStart); return true)
      of KeyD: (vimVertical(app, max(1, app.ed.span div 2)); return true)
      of KeyU: (vimVertical(app, -max(1, app.ed.span div 2)); return true)
      else: return false               # other Ctrl chords: the editor's commands
    case e.key
    of KeyEsc:
      app.vimPending = ""; app.vimCountStr = ""
      if app.vimMode in {vmVisual, vmVisualLine}: vimLeaveVisual(app)
    of KeyLeft, KeyBackspace: vimHorizontal(app, -1)
    of KeyRight: vimHorizontal(app, 1)
    of KeyUp: vimVertical(app, -1)
    of KeyDown, KeyEnter: vimVertical(app, 1)
    else: discard
    return true
  else: return false

proc toggleVim*(app: var App) =
  ## Turn vim-style modal editing on or off (it starts in Normal mode).
  app.vimEnabled = not app.vimEnabled
  app.vimMode = vmNormal
  app.vimPending = ""
  app.vimCountStr = ""
  app.ed.deselect()
  app.msg = "vim mode " & (if app.vimEnabled: "on (NORMAL)" else: "off")

proc registerBuiltins*() =
  gRepls["r"] = rSpec
  gRepls["python"] = pySpec
  gRepls["bash"] = bashSpec
  gRepls["julia"] = juliaSpec
  gRebuildCmd = detectRebuildCmd()   # config may override before first rebuild

  gObjectsQuery["bash"] = "compgen -v | sort | head -60\n"

  gObjectsQuery["r"] =
    "local({ ns <- ls(envir=.GlobalEnv); " &
    "if (length(ns)==0) cat('(none)\\n') else " &
    "for (n in ns) cat(n, '  <', paste(class(get(n, envir=.GlobalEnv)), collapse=','), '>\\n', sep='') })\n"
  gObjectsQuery["python"] =
    "print('\\n'.join(f'{k}  <{type(v).__name__}>' " &
    "for k,v in list(globals().items()) if not k.startswith('_')) or '(none)')\n"

  gHelpQuery["r"] =
    "local({ h <- tryCatch(utils:::.getHelpFile(as.character(help('{word}'))), " &
    "error=function(e) NULL); if (is.null(h)) cat('no help for {word}\\n') else tools::Rd2txt(h) })\n"
  gHelpQuery["python"] =
    "import pydoc as _pd\n" &
    "try:\n    print(_pd.render_doc('{word}', renderer=_pd.plaintext))\n" &
    "except Exception as _e:\n    print('no help for {word}:', _e)\n"

  defcommand("save", "Save", saveCmd)
  defcommand("export", "Export this buffer (choose target: docx, html, ...)", openExportPalette)
  defcommand("save-as", "Save the buffer to a new path", saveAsCmd)
  defcommand("quit", "Quit", quitCmd)
  defcommand("next-buffer", "Buffers: cycle to the next buffer", nextBuffer)
  defcommand("prev-buffer", "Buffers: cycle to the previous buffer", prevBuffer)
  defcommand("history", "History: browse this file's time-versioned snapshots", historyCmd)
  defcommand("cite-history", "References: what we wrote about this citation, over time", citeHistory)
  defcommand("run-line", "Run current line in R (default session), skip to next", runLine)
  defcommand("toggle-line-numbers", "Show/hide line numbers", proc(a: var App) =
    ## Show or hide line numbers in the current buffer.
    a.ed.showLineNumbers = not a.ed.showLineNumbers
    a.msg = (if a.ed.showLineNumbers: "line numbers on" else: "line numbers off"))
  defcommand("comment-toggle", "Comment: toggle line", proc(app: var App) =
    ## Comment out the current line (or the selected lines) in the
    ## language's comment syntax, or uncomment them if they already are.
    app.ed.toggleComment())
  defcommand("undo", "Undo", proc(app: var App) =
    ## Undo the last edit. Undo history is kept across sessions, per file.
    app.ed.undo())
  defcommand("redo", "Redo", proc(app: var App) =
    ## Redo the edit undo took back.
    app.ed.redo())
  defcommand("palette", "Command palette", paletteCmd)
  defcommand("theme", "Theme: pick a base16 / sixteen color theme", themeCmd)
  defcommand("list-buffers", "List / switch buffers", listBuffers)
  defcommand("open-file", "Open file (browse)", openFileCmd)
  defcommand("remote-login",
    "Remote: log in to a host (creates the ssh ControlMaster; its sessions reattach)",
    proc(app: var App) =
      ## Log in to a remote host (asked for): opens a terminal tab running ssh,
      ## where you type the password or 2FA code. The login is shared, so the
      ## host's remote sessions (blocks with :dir /ssh:host:) connect through
      ## it without asking again, and reconnect by themselves after it drops
      ## and you log in again.
      remoteLoginCmd(app, ""))
  defcommand("find", "Find in buffer", openFind)
  defcommand("replace", "Find & replace in buffer", openReplace)
  defcommand("org-nav", "Org: navigate headings / named blocks / captions", orgNavCmd)
  defcommand("recent-files", "Open a recent file", openRecentCmd)
  defcommand("toggle-fold", "Org: fold / unfold this src block", toggleFold)
  defcommand("fold-all", "Org: fold all src blocks", foldAllSrc)
  defcommand("unfold-all", "Org: unfold all src blocks", unfoldAllSrc)
  defcommand("scroll-right", "Scroll the view right (wide tables)", scrollRight)
  defcommand("scroll-left", "Scroll the view left", scrollLeft)
  defcommand("kill-buffer", "Kill the current buffer", killBuffer)
  defcommand("revert-buffer", "Revert buffer to file on disk (discard unsaved edits)", revertBuffer)
  defcommand("zoom-in", "Increase font size", zoomIn)
  defcommand("zoom-out", "Decrease font size", zoomOut)
  defcommand("zoom-reset", "Reset font size", zoomReset)
  defcommand("open-link", "Open org link at cursor", openLink)
  defcommand("toggle-inline-images", "Images: toggle inline [[file:x.png]] rendering", toggleInlineImages)
  defcommand("latex-preview", "LaTeX: toggle inline previews of display math", latexPreview)
  defcommand("cancel", "Cancel / dismiss the palette or find overlay (C-g)", cancelOverlays)
  defcommand("next-landmark", "Go to next section / src block / comment (org or Rmd)", nextLandmark)
  defcommand("prev-landmark", "Go to previous section / src block / comment (org or Rmd)", prevLandmark)
  defcommand("next-chunk", "Go to the next src block", nextChunk)
  defcommand("prev-chunk", "Go to the previous src block", prevChunk)
  defcommand("criticmarkup-accept-all", "CriticMarkup: accept all tracked changes", criticAcceptAll)
  defcommand("criticmarkup-reject-all", "CriticMarkup: reject all tracked changes", criticRejectAll)
  defcommand("criticmarkup-accept", "CriticMarkup: accept change at point", criticAcceptOne)
  defcommand("criticmarkup-reject", "CriticMarkup: reject change at point", criticRejectOne)
  defcommand("criticmarkup-mark-done", "CriticMarkup: mark comment at point [DONE]", criticMarkDone)
  defcommand("criticmarkup-clean-done", "CriticMarkup: remove all [DONE] comments", criticCleanDone)
  defcommand("next-comment", "Go to the next comment", nextComment)
  defcommand("prev-comment", "Go to the previous comment", prevComment)
  defcommand("diff-buffer", "Diff: buffer vs saved file (two panes)", diffBuffer)
  defcommand("close-diff", "Diff: close the diff view", closeDiff)
  defcommand("toggle-vim", "Toggle vim (modal) editing", toggleVim)
  defcommand("terminal", "Open a bash terminal in the bottom panel",
             proc(app: var App) =
               ## Open a bash terminal in a new bottom-panel tab, in the
               ## current file's folder.
               openTerminal(app, "bash --norc"))
  defcommand("show-panel", "Show the bottom panel", showPanel)
  defcommand("toggle-panel", "Show/hide the bottom panel", togglePanel)
  defcommand("rebuild", "Rebuild the app & restart", recompileConfig)
  defcommand("refresh-objects", "Objects: refresh from session", refreshObjects)
  defcommand("show-help", "Help: for word at cursor", showHelp)
  defcommand("ghost-accept", "Accept the inline (ghost-text) completion", ghostAccept)
  defcommand("ghost-dismiss", "Dismiss the inline (ghost-text) completion", ghostDismiss)
  defcommand("toggle-src-edit", "Toggle objects/help (src-edit)", toggleSrcEdit)
  defcommand("toggle-breadcrumbs", "Show the file and the headings in a strip under the header bar", toggleBreadcrumbs)
  defcommand("toggle-buffer-tabs", "Show/hide buffer tabs in the toolbar", toggleBufferTabs)
  defcommand("toggle-header-bar", "Window: header bar or the system title bar (next start)", toggleHeaderBar)
  defcommand("toggle-toolbar", "Show/hide the top bar (icons, tabs, menu) for a minimal window", toggleToolbar)
  defcommand("src-edit-block", "Src-edit: this block (org-edit-special)", srcEditBlock)
  defcommand("src-edit-session", "Src-edit: tangle this session's blocks", srcEditSession)
  defcommand("focus-next", "Focus next pane", focusNext)
  defcommand("switch-session", "Switch to next session", switchSession)
  defcommand("edit-config", "Edit the config (config.nim)", editConfig)
  defcommand("reload-config", "Reload config (no rebuild, no restart)", reloadConfig)
  registerCtlVerb("reload-config", "-- apply config.nim (no rebuild, no restart)",
    proc(app: var App; args: seq[string]; body: string): string =
      reloadConfig(app)
      app.msg)
  registerCtlVerb("rebuild", "-- rebuild the app and restart (sessions preserved)",
    proc(app: var App; args: seq[string]; body: string): string =
      recompileConfig(app)
      app.msg)
  # The default keymap lives in wkbconfig.nim (the built-in defaults); a user
  # changes it in config.nim (M-x edit-config, then C-c r). These two are a
  # recovery net kept here: a config that removes its binds can still open the
  # palette (and from there reload-config/edit-config) and quit.
  bindkey("M-x", "palette")
  bindkey("C-q", "quit")
