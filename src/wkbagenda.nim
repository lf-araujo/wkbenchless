## The agenda: open TODOs in a read-mostly org buffer, *agenda*, grouped by
## file. Which folder it lists depends on where you are:
##
## - in a git repository (the current file's, or the launch folder with no
##   file): the whole repository -- org/Markdown TODO headlines, plus `TODO`
##   comments in code (`# TODO`, `// TODO: ...`, `-- TODO`, ...);
## - otherwise, the project folder (`gAgendaDir`,
##   `setOpt("gAgendaDir", "~/Documents/Projetos")` in config.nim): its
##   .org, .md and .Rmd files. A repository inside the project folder (or one
##   holding it, like a dotfiles repo at ~) counts as the project folder.
##
## A start with no file opens it in place of the welcome scratch; M-x agenda
## opens or refreshes it, M-x agenda-repo / agenda-projects pick the source.
## Folders named in `gAgendaExclude` (default: vendor, node_modules,
## third_party) are skipped, as are .gitignore'd files in a repository and
## hidden ones in a walked folder.
##
## Org headlines and Markdown headings count when they begin with an open
## keyword (TODO, NEXT, STARTED, WAITING, HOLD, PROJ), with the SCHEDULED /
## DEADLINE line under them. The search is Nim's own, on a thread (the editor
## stays responsive on a large tree): a repository's files are the ones git
## lists, any other folder is walked. Each entry links to its line (Ctrl+click
## or C-c C-o follows it); the org-modern pills of the editor draw the
## keywords, priorities, tags and dates.

import std/[algorithm, locks, os, osproc, streams, strutils]
import wkbcore, wkbdelegate

const
  AgendaBuffer* = "*agenda*"
  OpenKeywords = ["TODO", "NEXT", "STARTED", "WAITING", "HOLD", "PROJ"]

type
  AgendaItem* = object
    file*: string             ## absolute path
    line*: int                ## 1-based
    keyword*, priority*, title*: string
    tags*: seq[string]
    scheduled*, deadline*: string
    check*: string            ## the heading's :CHECK: (what dispatch hands 3code)
    code*: bool               ## a `TODO` comment in code, not a headline
    headline*: string         ## the heading line as written (to find it on a save)
    desc*: seq[string]        ## its description, up to MaxDescShown lines
    more*: int                ## description lines past those

# -- parsing ---------------------------------------------------------------------

proc linkLabels(s: string): string =
  ## `[[target][label]]` -> label, `[[target]]` -> target: a title can hold
  ## links, and the agenda wraps the whole title in one.
  var i = 0
  while i < s.len:
    if i + 1 < s.len and s[i] == '[' and s[i + 1] == '[':
      let close = s.find("]]", i + 2)
      if close > 0:
        let inner = s[i + 2 ..< close]
        let sep = inner.find("][")
        result.add(if sep >= 0: inner[sep + 2 .. ^1] else: inner)
        i = close + 2
        continue
    result.add s[i]
    inc i

proc parseHeadline*(text: string; item: var AgendaItem): bool =
  ## An org (`** TODO [#A] Title :tag:`) or Markdown (`## TODO Title`)
  ## heading with an open keyword.
  let mark = if text.startsWith("*"): '*' elif text.startsWith("#"): '#' else: '\0'
  if mark == '\0': return false
  var i = 0
  while i < text.len and text[i] == mark: inc i
  if i >= text.len or text[i] notin {' ', '\t'}: return false
  var rest = text[i .. ^1].strip()
  let sp = rest.find({' ', '\t'})
  let kw = if sp < 0: rest else: rest[0 ..< sp]
  if kw notin OpenKeywords: return false
  item.keyword = kw
  rest = if sp < 0: "" else: rest[sp .. ^1].strip()
  if rest.len >= 4 and rest.startsWith("[#") and rest[3] == ']':
    item.priority = $rest[2]
    rest = rest[4 .. ^1].strip()
  if mark == '*' and rest.endsWith(":"):          # org tags
    let sp2 = rest.rfind({' ', '\t'})
    let cand = if sp2 < 0: rest else: rest[sp2 + 1 .. ^1]
    if cand.len > 2 and cand.startsWith(":"):
      for t in cand.split(':'):
        if t.len > 0: item.tags.add t
      rest = if sp2 < 0: "" else: rest[0 ..< sp2].strip()
  item.title = linkLabels(rest)
  true

proc notePlanning(text: string; item: var AgendaItem) =
  ## SCHEDULED: <...> / DEADLINE: <...> on the line(s) under a headline.
  for (key, field) in [("SCHEDULED:", 0), ("DEADLINE:", 1)]:
    let k = text.find(key)
    if k < 0: continue
    let a = text.find({'<', '['}, k)
    if a < 0: continue
    let b = text.find({'>', ']'}, a)
    if b < 0: continue
    if field == 0: item.scheduled = text[a .. b] else: item.deadline = text[a .. b]

const CStyleExts = [".c", ".h", ".cc", ".cpp", ".hpp", ".cxx", ".m", ".mm",
  ".js", ".jsx", ".ts", ".tsx", ".java", ".go", ".rs", ".css", ".scss",
  ".scala", ".swift", ".kt", ".cs", ".php", ".stan"]

proc parseCodeTodo*(path, text: string; item: var AgendaItem): bool =
  ## A `TODO` comment: the word right after a comment marker (`#`, `//`,
  ## `--`, `;`, `/*`, `<!--`, `%`, or a ` * ` block-comment line in C-like
  ## files). A TODO inside a string (`"# TODO"`) or an identifier does not
  ## count.
  var k = text.find("TODO")
  while k >= 0:
    let after = k + 4
    if after >= text.len or text[after] notin IdentChars:
      var m = k - 1
      while m >= 0 and text[m] in {' ', '\t'}: dec m
      var mStart = -1                     # where the comment marker starts
      for mark in ["<!--", "/*", "//", "--", "#", ";", "%"]:
        if m - mark.len + 1 >= 0 and text[m - mark.len + 1 .. m] == mark:
          mStart = m - mark.len + 1
          while mStart > 0 and text[mStart - 1] == mark[0]: dec mStart   # ##, ;;, %%
          break
      if mStart < 0 and m >= 0 and text[m] == '*' and
         text[0 ..< m].strip().len == 0 and
         path.splitFile.ext.toLowerAscii in CStyleExts:
        mStart = m
      var quotes = 0                      # an odd count: the marker is in a string
      for q in 0 ..< max(mStart, 0):
        if text[q] == '"' and (q == 0 or text[q - 1] != '\\'): inc quotes
      if mStart >= 0 and quotes mod 2 == 0 and (mStart == 0 or text[mStart - 1] in {' ', '\t'} or
                          text[mStart - 1] notin {'"', '\'', '`'} + IdentChars):
        var rest = text[after .. ^1]
        if rest.startsWith("("):              # the `(name)` of TODO(name): ...
          let c = rest.find(')')
          if c > 0: rest = rest[c + 1 .. ^1]
        rest = rest.strip(chars = {' ', '\t', ':', '-'})
        for tail in ["-->", "*/"]:
          if rest.endsWith(tail): rest = rest[0 ..< rest.len - tail.len].strip()
        item.keyword = "TODO"
        item.code = true
        item.title = rest
        return true
    k = text.find("TODO", k + 4)

# -- searching ---------------------------------------------------------------------
#
# All in Nim, on every platform: a repository's files come from git (so
# .gitignore holds, and untracked files count), any other folder is walked;
# then each file is read here.

proc isAgendaFile(path: string): bool =
  path.splitFile.ext.toLowerAscii in [".org", ".md", ".rmd"]

proc byPlace(a, b: AgendaItem): int = cmp((a.file, a.line), (b.file, b.line))

proc gitRoot*(start: string): string =
  ## The nearest folder from `start` up holding `.git` (a folder, or a file
  ## in a worktree / submodule); "" outside a repository.
  var cur = start
  while cur.len > 0:
    if dirExists(cur / ".git") or fileExists(cur / ".git"): return cur
    let up = parentDir(cur)
    if up == cur or up.len == 0: break
    cur = up

proc excluded(rel: string; excludes: seq[string]; hidden: bool): bool =
  ## `rel` (a path under the scanned folder, `/`-separated) is under an
  ## excluded folder -- or, with `hidden`, under or named a dot-name.
  let r = "/" & rel
  if hidden and "/." in r: return true
  for e in excludes:
    if "/" & e & "/" in r: return true

proc walkFiles(dir: string; excludes: seq[string]): seq[string] =
  ## Every file under `dir`, but hidden ones and excluded folders, which are
  ## not even entered.
  var stack = @[dir]
  while stack.len > 0:
    let d = stack.pop()
    for kind, path in walkDir(d, skipSpecial = true):
      let name = path.lastPathPart
      if name.startsWith(".") or (kind in {pcDir, pcLinkToDir} and name in excludes):
        continue
      case kind
      of pcFile, pcLinkToFile: result.add path
      of pcDir: stack.add path            # (a linked folder is not followed)
      else: discard

proc gitFiles(root: string; excludes: seq[string]; ok: var bool): seq[string] =
  ## The repository's files as git sees them: tracked, plus untracked ones
  ## .gitignore does not exclude. `ok` false when git cannot say.
  ok = false
  try:
    let p = startProcess("git", args = ["-C", root, "ls-files", "-z", "--cached",
      "--others", "--exclude-standard"], options = {poUsePath, poStdErrToStdOut})
    let outp = p.outputStream.readAll()
    let code = p.waitForExit()
    p.close()
    if code != 0: return
    ok = true
    var last = ""
    for rel in outp.split('\0'):
      if rel.len == 0 or rel == last: continue   # (a conflicted file is listed per stage)
      last = rel
      if excluded(rel, excludes, hidden = false): continue
      let path = root / rel
      if fileExists(path): result.add path     # (tracked, but deleted in the tree)
  except CatchableError, OSError:
    ok = false

proc readText(path: string; text: var string): bool =
  ## The file's text: false for a large or binary file, or one that cannot
  ## be read.
  try:
    if getFileSize(path) > 2_000_000: return false
    text = readFile(path)
  except CatchableError, OSError:
    return false
  '\0' notin text[0 ..< min(text.len, 8000)]

proc scanHeadlines(path, text: string; items: var seq[AgendaItem]) =
  ## The open TODO headlines of an org / Markdown text, each with the
  ## SCHEDULED / DEADLINE line(s) under it.
  let lines = text.splitLines()
  for i, ln in lines:
    if ln.len == 0 or ln[0] notin {'*', '#'}: continue
    var it = AgendaItem(file: path, line: i + 1)
    if not parseHeadline(ln, it): continue
    for k in i + 1 .. min(i + 2, lines.high):
      let t = lines[k].strip()
      if t.startsWith("*") or t.startsWith("#"): break
      notePlanning(t, it)
    # :CHECK: exactly as dispatch reads it, and the description under it.
    let p = headingParts(lines, i)
    it.check = p.check
    it.headline = ln
    let d = descLines(lines, p)
    it.desc = d[0 ..< min(d.len, MaxDescShown)]
    it.more = d.len - it.desc.len
    items.add it

proc scanComments(path, text: string; items: var seq[AgendaItem]) =
  ## The `TODO` comments of a code file.
  if "TODO" notin text: return
  var n = 0
  for ln in text.splitLines():
    inc n
    if "TODO" notin ln: continue
    var it = AgendaItem(file: path, line: n)
    if parseCodeTodo(path, ln, it): items.add it

proc scanFiles(files: seq[string]; code: bool): seq[AgendaItem] =
  ## Headlines in .org / .md / .Rmd files; with `code`, TODO comments in
  ## the others.
  var text: string
  for path in files:
    let agenda = isAgendaFile(path)
    if not (agenda or code) or not readText(path, text): continue
    if agenda: scanHeadlines(path, text, result)
    else: scanComments(path, text, result)
  result.sort(byPlace)

proc scanAgenda*(dir: string; excludes: seq[string] = @[]): seq[AgendaItem] =
  ## Every open headline under `dir` (a folder walked; hidden ones skipped),
  ## by file, then line.
  scanFiles(walkFiles(dir, excludes), code = false)

proc scanRepo*(root: string; excludes: seq[string] = @[]): seq[AgendaItem] =
  ## A repository's agenda: its TODO headlines and its code's TODO comments,
  ## in the files git lists (the folder walked when git cannot say).
  var ok: bool
  var files = gitFiles(root, excludes, ok)
  if not ok: files = walkFiles(root, excludes)
  scanFiles(files, code = true)

# -- the buffer ----------------------------------------------------------------------

const
  Indent = "   "
  CheckKey = "check:"
  CheckNote = "  (not passed to 3code: one line, no ')')"
  MoreMark = "\xE2\x80\xA6"                    # …
  MoreTail = " more lines in the file"

proc agendaText*(dir: string; items: seq[AgendaItem]; repo = false): string =
  ## The agenda as org: a heading per file (a link to it), an entry per item
  ## (a link to its line), planning dates under it. `repo`: `dir` is a git
  ## repository, named in the title.
  let home = getHomeDir()
  let shown = if dir.startsWith(home): "~/" & dir[home.len .. ^1] else: dir
  var files = 0
  var last = ""
  for it in items:
    if it.file != last: (inc files; last = it.file)
  let where = if repo: " in the repository =" else: " under ="
  result = "#+TITLE: Agenda" & (if repo: ": " & dir.lastPathPart else: "") & "\n\n"
  if items.len == 0:
    result.add "No open items" & where & shown & "=.\n"
  else:
    result.add $items.len & " open item" & (if items.len == 1: "" else: "s") &
      " in " & $files & " file" & (if files == 1: "" else: "s") & where &
      shown & "=.\n"
  result.add "Ctrl+click an entry to open it; edit a check or description and " &
    "save to write it back; M-x agenda to refresh, " &
    (if repo: "M-x agenda-projects for the project folder.\n"
     else: "M-x agenda-repo for a repository's.\n")
  last = ""
  for it in items:
    if it.file != last:
      last = it.file
      result.add "\n* [[file:" & it.file & "][" & it.file.relativePath(dir) & "]]\n"
    result.add "** " & it.keyword & " "
    if it.priority.len > 0: result.add "[#" & it.priority & "] "
    let title = if it.title.len > 0: it.title else: "(untitled)"
    result.add "[[file:" & it.file & "::" & $it.line & "][" &
               title.replace("]", ")").replace("[", "(") & "]]"
    if it.tags.len > 0: result.add "  :" & it.tags.join(":") & ":"
    result.add "\n"
    var plan: seq[string]
    if it.deadline.len > 0: plan.add "DEADLINE: " & it.deadline
    if it.scheduled.len > 0: plan.add "SCHEDULED: " & it.scheduled
    if plan.len > 0: result.add "   " & plan.join("  ") & "\n"
    if it.code: continue
    # The check (in a repository, a slot to fill in) and the description:
    # edit them here and save, and they are written back to the item.
    if repo or it.check.len > 0:
      result.add "   " & CheckKey & " " & (if it.check.len > 0: "~" & it.check & "~" else: "") &
        (if it.check.len == 0 or checkUsable(it.check): "" else: CheckNote) & "\n"
    for d in it.desc: result.add (if d.strip().len == 0: "" else: Indent & d) & "\n"
    if it.more > 0: result.add Indent & MoreMark & " " & $it.more & MoreTail & "\n"

proc agendaEntryTarget*(line: string): tuple[file: string; line: int] =
  ## The file and line an agenda entry links to (`** TODO [[file:F::N][...]]`);
  ## ("", 0) when the line is not one.
  let a = line.find("[[file:")
  if a < 0: return ("", 0)
  let close = line.find("]", a + 7)
  if close < 0: return ("", 0)
  let target = line[a + 7 ..< close]
  let sep = target.rfind("::")
  if sep < 0: return ("", 0)
  let n = try: parseInt(target[sep + 2 .. ^1]) except ValueError: 0
  if n < 1: return ("", 0)
  (target[0 ..< sep], n)

# -- edits made in the agenda, written back -------------------------------------

type
  AgendaEdit* = object
    ## An entry of the agenda buffer as the user left it.
    file*: string
    line*: int
    hasCheck*: bool             ## a `check:` line is there
    check*: string
    desc*: seq[string]
  AgendaChange* = tuple[item: AgendaItem; edit: AgendaEdit; setCheck, setDesc: bool]

proc unindent(ln: string): string =
  if ln.startsWith(Indent): ln[Indent.len .. ^1] else: ln

proc blankEnds(d: var seq[string]) =
  while d.len > 0 and d[^1].strip().len == 0: d.setLen(d.len - 1)
  while d.len > 0 and d[0].strip().len == 0: d.delete(0)

proc parseAgendaEdits*(text: string): seq[AgendaEdit] =
  ## Each entry's check and description, as the agenda buffer has them.
  var bodies: seq[seq[string]]
  var cur = -1
  for ln in text.splitLines():
    if isHeading(ln):
      cur = -1
      let (f, n) = agendaEntryTarget(ln)
      if ln.startsWith("** ") and f.len > 0:
        result.add AgendaEdit(file: f, line: n)
        bodies.add @[]
        cur = result.high
    elif cur >= 0: bodies[cur].add ln
  for i, e in result.mpairs:
    let b = bodies[i]
    var k = 0
    while k < b.len and isPlanning(b[k].strip()): inc k
    if k < b.len and b[k].strip().startsWith(CheckKey):
      var c = b[k].strip()[CheckKey.len .. ^1].strip()
      if c.endsWith(CheckNote.strip()): c = c[0 ..< c.len - CheckNote.strip().len].strip()
      if c.len >= 2 and c[0] == '~' and c[^1] == '~': c = c[1 .. ^2].strip()   # shown as code
      e.hasCheck = true
      e.check = c
      inc k
    var d = b[k .. ^1]
    blankEnds(d)
    if d.len > 0 and d[^1].strip().startsWith(MoreMark) and d[^1].endsWith(MoreTail):
      d.setLen(d.len - 1)
      blankEnds(d)
    for ln in d: e.desc.add (if ln.strip().len == 0: "" else: unindent(ln))

proc agendaChanges*(shown: seq[AgendaItem]; edits: seq[AgendaEdit]): seq[AgendaChange] =
  ## The entries whose check or description the user changed.
  for e in edits:
    for it in shown:
      if it.code or it.file != e.file or it.line != e.line: continue
      var was: seq[string]
      for d in it.desc: was.add (if d.strip().len == 0: "" else: d)
      let check = if e.hasCheck: e.check else: ""
      let setCheck = check != it.check
      let setDesc = e.desc != was
      if setCheck or setDesc: result.add (it, e, setCheck, setDesc)
      break

proc writeAgendaChanges*(changes: seq[AgendaChange]): string =
  ## Write the changes into their files: all of them, or -- when one item's
  ## heading is no longer where the agenda found it -- none (raises IOError).
  ## Returns what to tell the user.
  var files: seq[string]
  for c in changes:
    if c.item.file notin files: files.add c.item.file
  var outs: seq[tuple[path, text: string]]
  for f in files:
    let text = try: readFile(f)
               except CatchableError: raise newException(IOError, "cannot read " & f)
    let nl = if "\r\n" in text: "\r\n" else: "\n"
    var lines = text.splitLines()
    var at: seq[tuple[h: int; c: AgendaChange]]
    for c in changes:
      if c.item.file != f: continue
      var h = c.item.line - 1
      if h < 0 or h >= lines.len or lines[h] != c.item.headline:
        var found: seq[int]
        for k, ln in lines:
          if ln == c.item.headline: found.add k
        if found.len != 1:
          raise newException(IOError, "\"" & c.item.title & "\" moved in " &
            f.extractFilename & " since the agenda was made: M-x agenda to refresh")
        h = found[0]
      at.add (h, c)
    at.sort(proc(a, b: tuple[h: int; c: AgendaChange]): int = cmp(b.h, a.h))
    let markdown = f.splitFile.ext.toLowerAscii != ".org"
    for x in at:       # bottom up: an edit leaves the lines above it in place
      let e = x.c.edit
      lines = rewriteHeading(lines, x.h, (if e.hasCheck: e.check else: ""), e.desc,
                             x.c.item.desc.len, markdown, x.c.setCheck, x.c.setDesc)
    outs.add (f, lines.join(nl))
  for o in outs:
    try: writeFile(o.path, o.text)
    except CatchableError: raise newException(IOError, "cannot write " & o.path)
  "agenda: wrote " & $changes.len & " item" & (if changes.len == 1: "" else: "s") &
    " back to " & $files.len & " file" & (if files.len == 1: "" else: "s")

type ScanJob = tuple[dir: string; repo: bool; excludes: seq[string]]

var
  scanLock: Lock
  scanThread: Thread[ScanJob]
  scanBusy: bool                          # a scan runs (main thread's view)
  scanStarted: bool                       # scanThread was created once
  scanReady {.guard: scanLock.}: bool
  scanItems {.guard: scanLock.}: seq[AgendaItem]
  shownDir: string                        # what the agenda buffer lists
  shownRepo: bool
  lastRepo: string                        # the last repository listed
  shownItems: seq[AgendaItem]             # what the agenda buffer was made from
  dropEdits: bool                         # M-x agenda twice: drop unsaved edits
  jobDir: string                          # what the running scan lists
  jobRepo: bool

proc scanWorker(job: ScanJob) {.thread.} =
  {.cast(gcsafe).}:
    let items = if job.repo: scanRepo(job.dir, job.excludes)
                else: scanAgenda(job.dir, job.excludes)
    withLock scanLock:
      scanItems = items
      scanReady = true

proc agendaDir(): string =
  if gAgendaDir.len == 0: "" else: expandTilde(gAgendaDir).absolutePath()

proc excludes(): seq[string] =
  for e in gAgendaExclude.split({' ', ',', '\t'}):
    if e.len > 0: result.add e.strip(chars = {'/'})

proc within(path, dir: string): bool =
  path == dir or path.startsWith(dir & DirSep)

proc agendaScope*(start, projects: string): tuple[dir: string; repo: bool] =
  ## The agenda for `start` (a folder): its git repository, unless that is
  ## inside the project folder `projects` or holds it; else `projects` ("" =
  ## none).
  let root = gitRoot(start)
  let inProjects = projects.len > 0 and root.len > 0 and
                   (root.within(projects) or projects.within(root))
  if root.len > 0 and not inProjects: (root, true)
  elif projects.len > 0 and dirExists(projects): (projects, false)
  else: ("", false)

proc agendaShownDir*(): string =
  ## The folder the agenda buffer lists ("" before the first agenda).
  shownDir

proc dispatchStart*(filePath, agendaDir, cwd: string): string =
  ## Where agenda dispatch looks for its repository: the agenda's own folder
  ## from the agenda buffer, the file's folder from a file, else `cwd`.
  ## (The agenda buffer's "path" is its name: taken as a path it led to the
  ## editor's start folder, so dispatch fell back to gAgendaDir.)
  if filePath == AgendaBuffer and agendaDir.len > 0: agendaDir
  elif filePath.len > 0 and not filePath.startsWith("*"): filePath.absolutePath.parentDir
  else: cwd

proc agendaIndex(app: App): int =
  for i, b in app.buffers:
    if b.filePath == AgendaBuffer: return i
  -1

proc startDir(app: App): string =
  ## Where the scope is looked up from: the current file's folder, else the
  ## folder the editor was started in.
  if app.filePath.len > 0 and not app.filePath.startsWith("*"):
    parentDir(app.filePath.absolutePath())
  else: getCurrentDir()

proc setAgendaText(app: var App; text: string) =
  let i = agendaIndex(app)
  if i < 0: return
  if i == app.curBuf:
    let line = app.ed.currentLine
    app.ed.setText(text)
    app.ed.markSaved()
    app.ed.gotoLine(min(line, app.ed.getLineCount() - 1) + 1, 0)   # gotoLine is 1-based
    app.syncActive()
  else:
    app.buffers[i].ed.setText(text)
    app.buffers[i].ed.markSaved()

proc scanningText(dir: string; repo: bool): string =
  "#+TITLE: Agenda" & (if repo: ": " & dir.lastPathPart else: "") &
    "\n\nScanning " & dir & " ...\n"

proc startScan(app: var App; dir: string; repo: bool) =
  shownDir = dir; shownRepo = repo
  if repo: lastRepo = dir
  if scanBusy: return         # agendaTick restarts it for the new folder
  scanBusy = true
  if scanStarted: joinThread(scanThread)  # (the previous one has finished)
  scanStarted = true
  jobDir = dir; jobRepo = repo
  createThread(scanThread, scanWorker, (dir, repo, excludes()))
  app.msg = "agenda: scanning " & dir & " ..."

proc showAgenda(app: var App; dir: string; repo: bool) =
  let i = agendaIndex(app)
  if i >= 0: switchToBuffer(app, i)
  else: showInfoBuffer(app, "agenda", scanningText(dir, repo))
  startScan(app, dir, repo)

proc openAgenda*(app: var App) =
  ## M-x agenda: the agenda of where you are (see the module doc), made if
  ## needed, rescanned. From the agenda itself it refreshes what it lists.
  if app.filePath == AgendaBuffer and shownDir.len > 0:
    if app.ed.changed and not dropEdits:
      dropEdits = true
      app.msg = "agenda: unsaved edits -- save to write them back, or M-x agenda again to drop them"
      return
    startScan(app, shownDir, shownRepo); return
  let (dir, repo) = agendaScope(startDir(app), agendaDir())
  if dir.len == 0:
    app.msg = "agenda: not in a repository, and no project folder -- " &
              "setOpt(\"gAgendaDir\", \"~/...\") in config.nim"
    return
  showAgenda(app, dir, repo)

proc openAgendaProjects*(app: var App) =
  ## M-x agenda-projects: the project folder's agenda, wherever you are.
  let dir = agendaDir()
  if dir.len == 0:
    app.msg = "agenda: no project folder -- setOpt(\"gAgendaDir\", \"~/...\") in config.nim"
  elif not dirExists(dir): app.msg = "agenda: no such folder: " & gAgendaDir
  else: showAgenda(app, dir, false)

proc openAgendaRepo*(app: var App) =
  ## M-x agenda-repo: the current file's repository (from the agenda, the one
  ## last listed; else the start folder's).
  var root = ""
  if app.filePath == AgendaBuffer: root = lastRepo
  if root.len == 0: root = gitRoot(startDir(app))
  if root.len == 0: app.msg = "agenda: not in a git repository"
  else: showAgenda(app, root, true)

proc agendaAtStartup*(app: var App) =
  ## A start with no file, in a repository or with a project folder set: the
  ## untouched welcome scratch becomes the agenda.
  if app.buffers.len != 1 or app.filePath.len > 0 or app.ed.changed: return
  let (dir, repo) = agendaScope(getCurrentDir(), agendaDir())
  if dir.len == 0: return
  app.filePath = AgendaBuffer
  app.ed.setText(scanningText(dir, repo))
  app.ed.markSaved()
  app.syncActive()
  startScan(app, dir, repo)

proc agendaTick*(app: var App): bool =
  ## Put a finished scan in the buffer; true when it did (redraw).
  if not scanBusy: return false
  var ready = false
  var items: seq[AgendaItem]
  withLock scanLock:
    if scanReady:
      ready = true
      scanReady = false
      items = move scanItems
  if not ready: return false
  scanBusy = false
  if (jobDir, jobRepo) != (shownDir, shownRepo):   # switched while it ran
    startScan(app, shownDir, shownRepo)
    return false
  let i = agendaIndex(app)
  let edited = i >= 0 and (if i == app.curBuf: app.ed.changed else: app.buffers[i].ed.changed)
  if edited and not dropEdits:
    app.msg = "agenda: not refreshed -- it has unsaved edits: save them (written " &
              "back to the items), or M-x agenda again to drop them"
    dropEdits = true
    return true
  dropEdits = false
  setAgendaText(app, agendaText(jobDir, items, jobRepo))
  shownItems = items
  app.msg = "agenda: " & $items.len & " open item" & (if items.len == 1: "" else: "s")
  true

initLock(scanLock)

proc saveAgenda(app: var App): string =
  ## Saving the agenda buffer: the checks and descriptions edited in it go to
  ## their items' files, then the agenda is made again (line numbers move).
  let changes = agendaChanges(shownItems, parseAgendaEdits(app.ed.fullText()))
  if changes.len == 0:
    app.ed.markSaved()
    return "agenda: nothing to write back (only checks and descriptions are)"
  for c in changes:
    for b in app.buffers:
      if b.filePath == c.item.file and b.ed.changed:
        raise newException(IOError, c.item.file.extractFilename &
          " has unsaved edits in the editor: save or revert it first")
  result = writeAgendaChanges(changes)
  app.ed.markSaved()
  app.diskBase = DiskVersion()
  dropEdits = false
  startScan(app, shownDir, shownRepo)

registerFileBackend(FileBackend(name: "agenda",
  owns: proc(path: string): bool = path == AgendaBuffer,
  resolve: proc(path: string): string = path,
  unsent: proc(path: string): bool = false,
  load: proc(ed: var SynEdit; path: string): DiskVersion =
    raise newException(IOError, "the agenda is made by M-x agenda, not read from a file"),
  save: saveAgenda,
  release: proc(app: var App) = discard))
