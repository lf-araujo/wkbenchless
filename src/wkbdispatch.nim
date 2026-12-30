## wkbdispatch -- agenda items to agents, from the editor (docs/agenda-agents.org).
##
##   wkbenchless ctl delegate [--model M] [--turns N] [--budget USD]
##                            [--check CMD] [--resume ID] < brief.md
##       hand a brief to `claude -p`; waits, prints a short report
##   wkbenchless ctl agenda-dispatch <file> <line> [options]
##       one TODO heading -> 3code in its own worktree (queued, returns at once)
##   wkbenchless ctl agenda-dispatch-all [dir] [options]
##       every TODO / NEXT under `dir` (default: this repository, else
##       gAgendaDir), not tagged :noagent:
##
## Dispatch options: --dry-run  --max N  --budget USD (per item)
##   --batch-budget USD (all items)  --check CMD  --tag TAG  --model M (3code's)
## A heading's :CHECK:, :BUDGET: and :AGENT: none properties override.
##
## Each item runs in <repo>/.wkb-agents/<slug> on branch agenda/<slug>, in the
## bash session agent-<repo> (one item at a time per repository, repositories
## in parallel). The outcome is appended to <repo>/.wkb-agents/log.org. The
## editor holds the money: `delegate` from inside a dispatched worktree is
## capped at what is left of the item's and the batch's budget, read from the
## ledger.

import wkbcore, wkbagenda, wkbdelegate
import std/[os, osproc, strutils, tables, times]

type DispatchRun = object
  worktree, batch: string
  itemBudget: float
  job: int

var
  gRuns: seq[DispatchRun]
  gBatchBudget: Table[string, float]
  gBatchSeq = 0
  gConfirmDir = ""             ## M-x agenda-dispatch-all: the dry run to confirm
  gLastAgentSession = ""       ## the session the last queued item went to
  gConfirmAt = 0.0
  gDispatchMinutes* = DefaultDispatchMinutes
    ## minutes an agenda-dispatch-all run may take before the watchdog stops it

registerOption("gDispatchMinutes", gDispatchMinutes)

proc findTool(name: string; fallbacks: openArray[string]): string =
  ## The editor may be started from a desktop launcher without ~/.local/bin
  ## on its PATH: look in the usual places too.
  result = findExe(name)
  if result.len > 0: return
  for f in fallbacks:
    let p = expandTilde(f)
    if fileExists(p): return p

proc claudeExe(): string = findTool("claude", ["~/.local/bin/claude", "~/.claude/local/claude"])
proc threecodeExe(): string = findTool("3code", ["~/.local/bin/3code", "~/.nimble/bin/3code"])

proc stateDir(): string = getCacheDir() / "wkbenchless" / "delegate"

proc repoRoot(dir: string): string =
  ## The main checkout `dir` belongs to (a worktree's is its main repo).
  let (o, code) = execCmdEx("git -C " & quoteShell(dir) &
                            " rev-parse --path-format=absolute --git-common-dir")
  if code == 0 and o.strip().len > 0: o.strip().parentDir else: dir

proc threecodeSandbox(threecode, root, dir: string): string =
  ## 3code's run: its config read, its sessions written.
  agentSandbox(threecode, root, dir, @[threecode, getAppFilename()],
               @[expandTilde("~/.local/share/3code")], @[expandTilde("~/.config/3code")])

proc claudeSandbox(threecode, claude, root, dir: string): string =
  ## A delegation: Claude's login and sessions in ~/.claude.
  agentSandbox(threecode, root, dir, @[claude, getAppFilename()],
               @[expandTilde("~/.claude")], @[])

proc readLedger(): string =
  try: readFile(ledgerPath()) except CatchableError: ""

proc runFor(dir: string): int =
  ## The dispatched item whose worktree holds `dir`, or -1.
  result = -1
  for i in countdown(gRuns.high, 0):
    let w = gRuns[i].worktree
    if dir == w or dir.startsWith(w & "/"): return i

proc money(x: float): string = "$" & formatFloat(x, ffDecimal, 2)

# -- ctl delegate -------------------------------------------------------------

proc vDelegate(app: var App; args: seq[string]; body: string): string =
  ## args[0] is the caller's directory (the client sends it).
  if strip(body).len == 0: return "delegate: no brief on stdin"
  var o: DelegateOpts
  let err = parseDelegateArgs(if args.len > 0: args[0] else: "",
                              if args.len > 1: args[1 .. ^1] else: @[], o)
  if err.len > 0: return err
  let claude = claudeExe()
  if claude.len == 0: return "delegate: `claude` is not installed (not on PATH)"
  let r = runFor(o.dir)
  if r >= 0:                             # a dispatched item: the editor's caps
    let ledger = readLedger()
    let run = gRuns[r]
    # caps only where one was set (0 = none, the default on the subscription)
    let batchBudget = gBatchBudget.getOrDefault(run.batch, 0.0)
    if run.itemBudget > 0 or batchBudget > 0:
      let itemLeft = if run.itemBudget > 0: run.itemBudget - spentUnder(ledger, run.worktree)
                     else: Inf
      var batchSpent = 0.0
      for x in gRuns:
        if x.batch == run.batch: batchSpent += spentUnder(ledger, x.worktree)
      let batchLeft = if batchBudget > 0: batchBudget - batchSpent else: Inf
      let left = min(itemLeft, batchLeft)
      if left < 0.01:
        return "delegate: no budget left (item " & money(max(itemLeft, 0)) &
               ", batch " & money(max(batchLeft, 0)) & ") -- report STATUS: blocked"
      o.budget = if o.budget > 0: min(o.budget, left) else: left
  try: createDir(stateDir())
  except CatchableError: return "delegate: cannot create " & stateDir()
  let stem = stateDir() / now().format("yyyyMMdd'T'HHmmss") & "-" & $getCurrentProcessId() &
             "-" & $app.jobs.len
  try: writeFile(stem & ".brief.md", body)
  except CatchableError: return "delegate: cannot write the brief"
  # Claude writes only where it runs (and its own ~/.claude): the sandbox
  # is 3code's tool; without it, no delegation
  let threecode = threecodeExe()
  if threecode.len == 0:
    return "delegate: cannot sandbox Claude: 3code (its `sandbox` tool) is not installed"
  let script = delegateScript(getAppFilename(), claude, o, stem & ".brief.md",
                              stem & ".json", stem & ".err",
                              claudeSandbox(threecode, claude, repoRoot(o.dir), o.dir))
  let id = submitEval(app, "bash", "delegate", script)
  if id == 0: return "(no bash session could start)"
  "queued: job " & $id

# -- dispatch -----------------------------------------------------------------

type DispatchOpts = object
  dryRun: bool
  interactive: bool          ## 3code reads its tab (one item, someone there)
  maxItems: int
  budget, batchBudget: float
  check, tag, model: string

proc parseDispatchOpts(args: seq[string]; o: var DispatchOpts; rest: var seq[string]): string =
  o = DispatchOpts(maxItems: MaxBatchItems, budget: DefaultBudget,
                   batchBudget: DefaultBatchBudget)
  var i = 0
  proc value(i: var int; flag: string; v: var string): string =
    if i + 1 >= args.len or args[i + 1].len == 0: return "dispatch: " & flag & " needs a value"
    inc i
    v = args[i]
    ""
  while i < args.len:
    let a = args[i]
    var v = ""
    var e = ""
    case a
    of "": discard
    of "--dry-run": o.dryRun = true
    of "--interactive": o.interactive = true
    of "--max":
      e = value(i, a, v)
      if e.len == 0:
        try: o.maxItems = max(1, parseInt(v)) except ValueError: e = "dispatch: --max takes a number"
    of "--budget", "--batch-budget":
      e = value(i, a, v)
      if e.len == 0:
        try:
          let x = parseFloat(v.strip(chars = {'$', ' '}))
          if x <= 0: e = "dispatch: " & a & " must be above 0"
          elif a == "--budget": o.budget = x
          else: o.batchBudget = x
        except ValueError: e = "dispatch: " & a & " takes dollars, e.g. 0.50"
    of "--check":
      e = value(i, a, v)
      if e.len == 0:
        if '\n' in v or ')' in v: e = "dispatch: --check must be one command line without ')'"
        else: o.check = v.strip()
    of "--tag": e = value(i, a, v); o.tag = v
    of "--model": e = value(i, a, v); o.model = v
    else:
      if a.startsWith("--"): e = "dispatch: unknown option " & a
      else: rest.add a
    if e.len > 0: return e
    inc i
  ""

proc gitTop(dir: string): string =
  try:
    let (o, code) = execCmdEx("git -C " & quoteShell(dir) & " rev-parse --show-toplevel")
    if code == 0: o.strip() else: ""
  except CatchableError: ""

proc running(app: var App; job: int): bool =
  let f = jobStatus(app, job).split('\n')[0].split('\t')
  f.len > 1 and f[1] notin ["done", "interrupted", "unknown"]

proc prepareItem(file: string; line: int; title: string; o: DispatchOpts;
                 roots: var Table[string, string]; it: var DispatchItem): string =
  ## Fill `it` for the heading at file:line; "" if it can be dispatched, else
  ## why not.
  let dir = file.parentDir
  if not roots.hasKey(dir): roots[dir] = gitTop(dir)
  let root = roots[dir]
  if root.len == 0: return "not in a git repository"
  if file.splitFile.ext.toLowerAscii notin [".org", ".md"]:
    return "a TODO comment in code: not dispatched yet"
  let text = try: readFile(file) except CatchableError: return "cannot read the file"
  let ls = text.splitLines()
  if line < 1 or line > ls.len: return "no such line"
  let body = headingBody(text, line)
  if bodyProperty(body, "AGENT").toLowerAscii == "none": return ":AGENT: none"
  let slug = slugify(title, line, file)
  it = DispatchItem(file: file, line: line, headline: ls[line - 1], title: title,
                    body: body, root: root,
                    worktree: root / AgentsDir / slug, branch: "agenda/" & slug,
                    check: o.check, budget: o.budget)
  let c = bodyProperty(body, "CHECK")
  if checkUsable(c): it.check = c
  if it.check.len == 0:
    it.check = defaultCheck(root)
    it.defaultCheck = it.check.len > 0
  it.descLen = descLines(ls, headingParts(ls, line - 1)).len
  let b = bodyProperty(body, "BUDGET")
  if b.len > 0:
    try: it.budget = max(parseFloat(b.strip(chars = {'$', ' '})), 0.0)
    except ValueError: discard
  ""

proc limitFor(interactive: bool): int =
  ## Minutes a run may take: none when someone is at its tab to stop it.
  if interactive: 0 else: max(gDispatchMinutes, 0)

proc itemNotes*(it: DispatchItem): string =
  ## What may make an item hard for 3code, for the dry run: no check, no
  ## description, or a long one that may not be about the item.
  var notes: seq[string]
  if it.check.len == 0: notes.add "no :CHECK:"
  elif it.defaultCheck: notes.add "no :CHECK: (default: " & it.check & ")"
  if it.descLen == 0: notes.add "no description: 3code has only the title"
  elif it.descLen > 30: notes.add "a " & $it.descLen & "-line description: is all of it about this item?"
  if notes.len > 0: "  (" & notes.join("; ") & ")" else: ""

proc queueItem(app: var App; it: DispatchItem; batch, model: string;
               interactive = false): string =
  ## Queue one prepared item; returns its report line.
  for r in gRuns:
    if r.worktree == it.worktree and running(app, r.job):
      return "  skip  " & it.title & "  (already running: job " & $r.job & ")"
  let threecode = threecodeExe()
  if threecode.len == 0: return "  skip  " & it.title & "  (3code is not installed)"
  let pdir = getCacheDir() / "wkbenchless" / "dispatch"
  let slug = it.worktree.extractFilename
  try:
    createDir(pdir)
    writeFile(pdir / slug & ".packet", dispatchPacket(it, limitFor(interactive)))
  except CatchableError: return "  skip  " & it.title & "  (cannot write its packet)"
  let agents = it.root / AgentsDir
  let script = dispatchScript(getAppFilename(), threecode, model, it,
                              pdir / slug & ".packet", agents / slug & ".log",
                              agents / "log.org",
                              threecodeSandbox(threecode, it.root, it.worktree),
                              interactive, limitFor(interactive))
  let session = "agent-" & it.root.extractFilename
  let id = submitEval(app, "bash", session, script)
  if id == 0: return "  skip  " & it.title & "  (no bash session could start)"
  if gLastAgentSession.len == 0: gLastAgentSession = "bash/" & session
  gRuns.add DispatchRun(worktree: it.worktree, batch: batch, itemBudget: it.budget, job: id)
  "  job " & $id & "  " & it.title & "  -> " & it.branch

proc capOf(a, b: float): float =
  ## The tighter of two caps, where 0 is none.
  if a <= 0: b elif b <= 0: a else: min(a, b)

proc capText(x: float): string =
  if x > 0: money(x) else: "none (the subscription)"

proc newBatch(budget: float): string =
  inc gBatchSeq
  result = now().format("HHmmss") & "-" & $gBatchSeq
  gBatchBudget[result] = budget

proc dispatchOne(app: var App; file: string; line: int; o: DispatchOpts): string =
  let text = try: readFile(file) except CatchableError: return "dispatch: cannot read " & file
  let ls = text.splitLines()
  if line < 1 or line > ls.len: return "dispatch: " & file & " has no line " & $line
  var a: AgendaItem
  if not parseHeadline(ls[line - 1], a) or a.keyword notin DispatchKeywords:
    return "dispatch: line " & $line & " is not a TODO / NEXT heading"
  if NoAgentTag in a.tags: return "dispatch: the heading is tagged :" & NoAgentTag & ":"
  var roots: Table[string, string]
  var it: DispatchItem
  let why = prepareItem(file, line, a.title, o, roots, it)
  if why.len > 0: return "dispatch: " & a.title & " -- " & why
  if o.dryRun:
    return "dispatch (dry run): would queue\n  " & a.title & "  -> " & it.branch &
           itemNotes(it) & "\npacket:\n" & dispatchPacket(it, limitFor(o.interactive))
  let batch = newBatch(capOf(it.budget, o.batchBudget))
  "dispatch: 1 item, budget " & capText(it.budget) & "\n" &
    queueItem(app, it, batch, o.model, o.interactive)

proc dispatchAll(app: var App; dir: string; o: DispatchOpts): string =
  if not dirExists(dir): return "dispatch: no such folder: " & dir
  var roots: Table[string, string]
  var ready: seq[DispatchItem]
  var skipped: seq[string]
  for a in scanAgenda(dir):
    if a.keyword notin DispatchKeywords: continue
    if ("/" & AgentsDir & "/") in a.file: continue     # an agent's own worktree
    if NoAgentTag in a.tags: continue
    if o.tag.len > 0 and o.tag notin a.tags: continue
    var it: DispatchItem
    let why = prepareItem(a.file, a.line, a.title, o, roots, it)
    if why.len > 0: skipped.add "  skip  " & a.title & "  (" & why & ")"
    else: ready.add it
  if ready.len == 0:
    return "dispatch: nothing to dispatch under " & dir &
           (if skipped.len > 0: "\n" & skipped.join("\n") else: "")
  if ready.len > o.maxItems:
    return "dispatch: " & $ready.len & " items under " & dir & " -- more than " &
           $o.maxItems & "; narrow it (--tag, a folder) or pass --max " & $ready.len
  var total = 0.0
  for it in ready:
    if it.budget <= 0: total = Inf       # one item without a cap: no sum
    elif total < Inf: total += it.budget
  let cap = capOf(if total < Inf: total else: 0.0, o.batchBudget)
  result = "dispatch: " & $ready.len & " items under " & dir & "; Claude " &
           (if cap > 0: "at most " & money(cap) & " in all" else: "with no dollar cap (the subscription)") &
           (if o.dryRun: " -- dry run, nothing queued" else: "") & "\n"
  if o.dryRun:
    for it in ready:
      result.add "  would queue  " & it.title & "  -> " & it.branch & itemNotes(it) & "\n"
  else:
    let batch = newBatch(o.batchBudget)
    for it in ready: result.add queueItem(app, it, batch, o.model) & "\n"
  for s in skipped: result.add s & "\n"

proc defaultScope(start: string): string =
  ## This repository, else the agenda's project folder.
  result = gitTop(if dirExists(start): start else: start.parentDir)
  if result.len == 0 and gAgendaDir.len > 0: result = expandTilde(gAgendaDir).absolutePath

proc vDispatch(app: var App; args: seq[string]; body: string): string =
  ## agenda-dispatch <cwd> <file> <line> [options]
  var o: DispatchOpts
  var rest: seq[string]
  let e = parseDispatchOpts(if args.len > 1: args[1 .. ^1] else: @[], o, rest)
  if e.len > 0: return e
  if rest.len < 2: return "usage: ctl agenda-dispatch <file> <line> [options]"
  let cwd = if args.len > 0: args[0] else: getCurrentDir()
  let file = if rest[0].isAbsolute: rest[0] else: cwd / rest[0]
  let line = try: parseInt(rest[1]) except ValueError: return "dispatch: <line> must be a number"
  dispatchOne(app, file.normalizedPath, line, o)

proc vDispatchAll(app: var App; args: seq[string]; body: string): string =
  ## agenda-dispatch-all <cwd> [dir] [options]
  var o: DispatchOpts
  var rest: seq[string]
  let e = parseDispatchOpts(if args.len > 1: args[1 .. ^1] else: @[], o, rest)
  if e.len > 0: return e
  let cwd = if args.len > 0: args[0] else: getCurrentDir()
  let dir = if rest.len > 0: (if rest[0].isAbsolute: rest[0] else: cwd / rest[0]).normalizedPath
            else: defaultScope(cwd)
  if dir.len == 0: return "dispatch: not in a repository and no gAgendaDir -- give a folder"
  dispatchAll(app, dir, o)

# -- M-x ----------------------------------------------------------------------

proc dispatchAtCursor*(app: var App) =
  ## M-x agenda-dispatch: the TODO heading at the cursor, to 3code. In the
  ## agenda buffer: the entry at the cursor, in its own file.
  var file = app.filePath
  var line = app.ed.currentLine + 1
  if app.filePath == AgendaBuffer:
    let t = agendaEntryTarget(app.ed.getLineText(app.ed.currentLine))
    if t.file.len == 0:
      app.msg = "agenda-dispatch: put the cursor on an agenda entry"; return
    file = t.file; line = t.line
  elif app.filePath.len == 0 or app.filePath.startsWith("*"):
    app.msg = "agenda-dispatch: the buffer has no file"; return
  var o: DispatchOpts
  var rest: seq[string]
  discard parseDispatchOpts(@[], o, rest)
  o.interactive = true       # from the editor: the user is there, in its tab
  gLastAgentSession = ""
  let report = dispatchOne(app, file.absolutePath, line, o)
  if gLastAgentSession.len > 0: showSessionTab(app, gLastAgentSession)   # 3code, live
  app.msg = report.splitLines()[^1].strip()
  if report.splitLines().len > 1: showInfoBuffer(app, "dispatch", report)

proc dispatchAllCmd*(app: var App) =
  ## M-x agenda-dispatch-all: every open TODO of this repository (else of
  ## gAgendaDir), to 3code, each in its own worktree.
  let start = dispatchStart(app.filePath, agendaShownDir(), getCurrentDir())
  let dir = defaultScope(start)
  if dir.len == 0:
    app.msg = "agenda-dispatch-all: not in a repository and no gAgendaDir"; return
  var o: DispatchOpts
  var rest: seq[string]
  discard parseDispatchOpts(@[], o, rest)
  # Twice to spend: the first call is a dry run, a second within a minute
  # (same folder) queues the items.
  let now = epochTime()
  o.dryRun = not (gConfirmDir == dir and now - gConfirmAt <= 60)
  gLastAgentSession = ""
  var report = dispatchAll(app, dir, o)
  # Like agenda-dispatch: the agent session's tab comes up, so the runs can
  # be followed live (the first repository's, when the scope spans several).
  if gLastAgentSession.len > 0: showSessionTab(app, gLastAgentSession)
  if o.dryRun:
    gConfirmDir = dir; gConfirmAt = now
    report.add "\nM-x agenda-dispatch-all again within a minute to queue these.\n"
    app.msg = "agenda-dispatch-all: dry run -- run it again to queue"
  else:
    gConfirmDir = ""
    app.msg = "agenda-dispatch-all: queued"
  showInfoBuffer(app, "dispatch", report)

proc registerDispatch*(app: var App) =
  registerCtlVerb("delegate",
    "[--model M] [--turns N] [--budget USD] [--check CMD] [--resume ID] < brief" &
    " -- hand a brief to claude -p (capped); waits, prints a short report", vDelegate)
  registerCtlVerb("agenda-dispatch",
    "<file> <line> [--dry-run] [--interactive] [--budget USD] [--check CMD] [--model M]" &
    " -- one TODO heading to 3code, in its own worktree (--interactive: 3code" &
    " reads its tab, the run ends at :q)", vDispatch)
  registerCtlVerb("agenda-dispatch-all",
    "[dir] [--dry-run] [--max N] [--budget USD] [--batch-budget USD] [--check CMD]" &
    " [--tag T] [--model M] -- every TODO/NEXT to 3code, one worktree each", vDispatchAll)
