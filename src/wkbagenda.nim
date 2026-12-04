## The agenda: every open TODO under the project folder (`gAgendaDir`,
## `setOpt("gAgendaDir", "~/Documents/Projetos")` in config.nim), in a
## read-mostly org buffer, *agenda*, grouped by file. With a project folder
## set, a start with no file opens it in place of the welcome scratch;
## M-x agenda opens or refreshes it any time.
##
## Only .org, .md and .Rmd files are searched: org headlines and Markdown
## headings that begin with an open keyword (TODO, NEXT, STARTED, WAITING,
## HOLD, PROJ), with the SCHEDULED / DEADLINE line under them. The search runs
## ripgrep when it is installed, else grep, else a walk in Nim, on a thread:
## the editor stays responsive on a large tree. Each entry links to its line
## (Ctrl+click or C-c C-o follows it); the org-modern pills of the editor
## draw the keywords, priorities, tags and dates.

import std/[algorithm, locks, os, osproc, streams, strutils]
import wkbcore

const
  AgendaBuffer* = "*agenda*"
  OpenKeywords = ["TODO", "NEXT", "STARTED", "WAITING", "HOLD", "PROJ"]
  KeywordAlt = "TODO|NEXT|STARTED|WAITING|HOLD|PROJ"

type
  AgendaItem* = object
    file*: string             ## absolute path
    line*: int                ## 1-based
    keyword*, priority*, title*: string
    tags*: seq[string]
    scheduled*, deadline*: string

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

# -- searching ---------------------------------------------------------------------

proc isAgendaFile(path: string): bool =
  path.splitFile.ext.toLowerAscii in [".org", ".md", ".rmd"]

proc parseToolOutput(output: string): seq[AgendaItem] =
  ## `path\0NN:text` (a match) and `path\0NN-text` (a line after it), as
  ## `rg --null` and `grep --null` print them with `-A 2`.
  var planningOpen = false          # still under the last match's headline
  for ln in output.splitLines():
    let z = ln.find('\0')
    if z < 0: continue
    let path = ln[0 ..< z]
    var j = z + 1
    var num = 0
    while j < ln.len and ln[j] in Digits:
      num = num * 10 + ord(ln[j]) - ord('0'); inc j
    if j >= ln.len or ln[j] notin {':', '-'}: continue
    let text = ln[j + 1 .. ^1]
    if ln[j] == ':':
      var it = AgendaItem(file: path, line: num)
      if parseHeadline(text, it):
        result.add it
        planningOpen = true
      else:
        planningOpen = false
    elif planningOpen and result.len > 0 and result[^1].file == path:
      let t = text.strip()
      if t.startsWith("*") or t.startsWith("#"): planningOpen = false
      else: notePlanning(t, result[^1])

proc run(exe: string; args: seq[string]): (string, bool) =
  try:
    let p = startProcess(exe, args = args, options = {poUsePath})
    let outp = p.outputStream.readAll()
    let code = p.waitForExit()
    p.close()
    (outp, code in [0, 1])          # 1: nothing found
  except CatchableError, OSError:
    ("", false)

proc findRipgrep(): string =
  result = findExe("rg")
  if result.len > 0: return
  for d in [getHomeDir() / ".cargo/bin", "/usr/local/bin", "/opt/homebrew/bin",
            "/home/linuxbrew/.linuxbrew/bin"]:
    if fileExists(d / "rg"): return d / "rg"

proc scanWithNim(dir: string): seq[AgendaItem] =
  ## No rg, no grep (Windows): read the files here.
  for path in walkDirRec(dir, skipSpecial = true):
    if not isAgendaFile(path): continue
    if "/." in "/" & path.relativePath(dir).replace('\\', '/'): continue   # hidden
    var lines: seq[string]
    try: lines = readFile(path).splitLines()
    except IOError, OSError: continue
    var i = 0
    while i < lines.len:
      var it = AgendaItem(file: path, line: i + 1)
      if parseHeadline(lines[i], it):
        for k in i + 1 .. min(i + 2, lines.high):
          let t = lines[k].strip()
          if t.startsWith("*") or t.startsWith("#"): break
          notePlanning(t, it)
        result.add it
      inc i

proc scanAgenda*(dir: string): seq[AgendaItem] =
  ## Every open item under `dir`, by file, then line.
  let pattern = "^(\\*+|#{1,6})[ \\t]+(" & KeywordAlt & ")([ \\t]|$)"
  let rg = findRipgrep()
  var done = false
  if rg.len > 0:
    let (o, ok) = run(rg, @["--no-heading", "--line-number", "--with-filename",
      "--null", "--color", "never", "--no-messages", "--glob-case-insensitive",
      "-g", "*.org", "-g", "*.md", "-g", "*.rmd", "-A", "2", "-e", pattern, dir])
    if ok: (result = parseToolOutput(o); done = true)
  if not done and findExe("grep").len > 0:
    let ere = "^(\\*+|#{1,6})[[:space:]]+(" & KeywordAlt & ")([[:space:]]|$)"
    let (o, ok) = run("grep", @["-rnIE", "--null", "-A", "2", "--include=*.org",
      "--include=*.md", "--include=*.Rmd", "--include=*.rmd",
      "--exclude-dir=.*", "-e", ere, dir])
    if ok: (result = parseToolOutput(o); done = true)
  if not done: result = scanWithNim(dir)
  result.sort(proc (a, b: AgendaItem): int = cmp((a.file, a.line), (b.file, b.line)))

# -- the buffer ----------------------------------------------------------------------

proc agendaText*(dir: string; items: seq[AgendaItem]): string =
  ## The agenda as org: a heading per file (a link to it), an entry per item
  ## (a link to its line), planning dates under it.
  let home = getHomeDir()
  let shown = if dir.startsWith(home): "~/" & dir[home.len .. ^1] else: dir
  var files = 0
  var last = ""
  for it in items:
    if it.file != last: (inc files; last = it.file)
  result = "#+TITLE: Agenda\n\n"
  if items.len == 0:
    result.add "No open items under =" & shown & "=.\n"
  else:
    result.add $items.len & " open item" & (if items.len == 1: "" else: "s") &
      " in " & $files & " file" & (if files == 1: "" else: "s") & " under =" &
      shown & "=.\n"
  result.add "Ctrl+click an entry to open it; M-x agenda to refresh.\n"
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

var
  scanLock: Lock
  scanThread: Thread[string]
  scanBusy: bool                          # a scan runs (main thread's view)
  scanStarted: bool                       # scanThread was created once
  scanReady {.guard: scanLock.}: bool
  scanItems {.guard: scanLock.}: seq[AgendaItem]

proc scanWorker(dir: string) {.thread.} =
  {.cast(gcsafe).}:
    let items = scanAgenda(dir)
    withLock scanLock:
      scanItems = items
      scanReady = true

proc agendaDir(): string = expandTilde(gAgendaDir).absolutePath()

proc agendaIndex(app: App): int =
  for i, b in app.buffers:
    if b.filePath == AgendaBuffer: return i
  -1

proc setAgendaText(app: var App; text: string) =
  let i = agendaIndex(app)
  if i < 0: return
  if i == app.curBuf:
    let line = app.ed.currentLine
    app.ed.setText(text)
    app.ed.markSaved()
    app.ed.gotoLine(min(line, app.ed.getLineCount() - 1), 0)
    app.syncActive()
  else:
    app.buffers[i].ed.setText(text)
    app.buffers[i].ed.markSaved()

proc startScan(app: var App) =
  if scanBusy: return
  scanBusy = true
  if scanStarted: joinThread(scanThread)  # (the previous one has finished)
  scanStarted = true
  createThread(scanThread, scanWorker, agendaDir())
  app.msg = "agenda: scanning " & gAgendaDir & " ..."

proc openAgenda*(app: var App) =
  ## M-x agenda: show the agenda buffer (made if needed) and rescan.
  if gAgendaDir.len == 0:
    app.msg = "agenda: no project folder -- setOpt(\"gAgendaDir\", \"~/...\") in config.nim"
    return
  if not dirExists(agendaDir()):
    app.msg = "agenda: no such folder: " & gAgendaDir; return
  let i = agendaIndex(app)
  if i >= 0: switchToBuffer(app, i)
  else: showInfoBuffer(app, "agenda", "#+TITLE: Agenda\n\nScanning " & gAgendaDir & " ...\n")
  startScan(app)

proc agendaAtStartup*(app: var App) =
  ## With a project folder set, the untouched welcome scratch of a start with
  ## no file becomes the agenda.
  if gAgendaDir.len == 0 or not dirExists(agendaDir()): return
  if app.buffers.len != 1 or app.filePath.len > 0 or app.ed.changed: return
  app.filePath = AgendaBuffer
  app.ed.setText("#+TITLE: Agenda\n\nScanning " & gAgendaDir & " ...\n")
  app.ed.markSaved()
  app.syncActive()
  startScan(app)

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
  setAgendaText(app, agendaText(agendaDir(), items))
  app.msg = "agenda: " & $items.len & " open item" & (if items.len == 1: "" else: "s")
  true

initLock(scanLock)
