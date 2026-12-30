## The agenda's scan: open TODOs in .org / .md / .Rmd files, by rg, grep and
## the Nim walk alike.
import std/[os, sequtils, strutils]
import wkbagenda, wkbdelegate

let root = getTempDir() / "wkb-agenda-test"
removeDir(root)
createDir(root / "paper" / "sub")
createDir(root / ".hidden")
writeFile(root / "paper" / "notes.org", """#+TITLE: notes
* TODO [#A] Fix figure 2 [[file:x.org][see x]]   :paper:figs:
  DEADLINE: <2026-12-05 Fri> SCHEDULED: <2026-12-04 Thu>
* DONE Old thing
* NEXT Write methods
** WAITING Reply from coauthor
* Not a todo
*bold* TODO is not a headline
""")
writeFile(root / "paper" / "sub" / "analysis.Rmd", "# TODO Rerun model\n## Results\n")
writeFile(root / "readme.md", "## TODO Update README\ntext TODO here\n")
writeFile(root / "ignored.txt", "* TODO not searched\n")
writeFile(root / ".hidden" / "x.org", "* TODO hidden\n")

proc check(items: seq[AgendaItem]; how: string) =
  var titles: seq[string]
  for it in items: titles.add it.keyword & " " & it.title
  doAssert titles == @["TODO Fix figure 2 see x", "NEXT Write methods",
                       "WAITING Reply from coauthor", "TODO Rerun model",
                       "TODO Update README"], how & ": " & $titles
  let a = items[0]
  doAssert a.priority == "A" and a.tags == @["paper", "figs"], how
  doAssert a.deadline == "<2026-12-05 Fri>" and a.scheduled == "<2026-12-04 Thu>", how
  doAssert a.line == 2 and a.file == root / "paper" / "notes.org", how & " " & $a.line & " " & a.file
  echo how, " ok"

check(scanAgenda(root), "headlines (walk)")
check(scanAgenda(root, @["nothing"]), "headlines, an unused exclude")
doAssert scanAgenda(root, @["paper"]).len == 1    # only readme.md's

let txt = agendaText(root, scanAgenda(root))
doAssert "** TODO [#A] [[file:" & root / "paper" / "notes.org" & "::2][Fix figure 2 see x]]  :paper:figs:" in txt, txt
doAssert "   DEADLINE: <2026-12-05 Fri>  SCHEDULED: <2026-12-04 Thu>" in txt
echo txt
removeDir(root)

# -- code comments: TODO ----------------------------------------------------
proc todo(path, line: string): string =
  var it: AgendaItem
  if parseCodeTodo(path, line, it): it.title else: "-"

doAssert todo("a.nim", "  # TODO: fix the loop") == "fix the loop"
doAssert todo("a.nim", "x = 1  ## TODO rename") == "rename"
doAssert todo("a.c", "f(); // TODO(luis): free it") == "free it"
doAssert todo("a.c", "/* TODO tidy */") == "tidy"
doAssert todo("a.c", " * TODO in a block comment") == "in a block comment"
doAssert todo("a.lua", "-- TODO port") == "port"
doAssert todo("a.html", "<!-- TODO menu -->") == "menu"
doAssert todo("a.tex", "% TODO cite") == "cite"
doAssert todo("a.R", "fit <- lm(y ~ x) # TODO add covariates") == "add covariates"
doAssert todo("a.nim", "echo \"# TODO not a comment\"") == "-"
doAssert todo("a.nim", "check(\"x  # TODO in a string\")") == "-"
doAssert todo("a.nim", "echo \"a\"  # TODO after a string") == "after a string"
doAssert todo("a.nim", "* TODO a string line in Nim") == "-"   # `*` only in C-like files
doAssert todo("a.nim", "const OrgTodoOpen = 1  # TODOS") == "-"
doAssert todo("a.nim", "# a TODO mid-comment") == "-"
doAssert todo("a.nim", "# FIXME broken") == "-"

let repo = getTempDir() / "wkb-agenda-repo"
removeDir(repo)
createDir(repo / "src" / "vendor")
createDir(repo / "notes")
writeFile(repo / "src" / "main.nim", "proc f() =\n  # TODO: handle errors\n  echo \"# TODO no\"\n")
writeFile(repo / "src" / "vendor" / "lib.nim", "# TODO not ours\n")
writeFile(repo / "notes" / "plan.org", "* TODO Write the docs\n")
writeFile(repo / ".gitignore", "build/\n")
createDir(repo / "build")
writeFile(repo / "build" / "gen.c", "// TODO generated\n")
let haveGit = findExe("git").len > 0
if haveGit:
  doAssert execShellCmd("cd " & quoteShell(repo) & " && git init -q && git add -A") == 0
else: createDir(repo / ".git")

proc checkRepo(items: seq[AgendaItem]; how: string) =
  var got: seq[string]
  for it in items: got.add it.file.relativePath(repo) & ":" & $it.line & " " & it.title
  doAssert got == @["notes/plan.org:1 Write the docs", "src/main.nim:2 handle errors"],
    how & ": " & $got
  echo how, " ok"

let ex = @["vendor"]
writeFile(repo / "src" / "new.R", "x <- 1  # TODO untracked, not ignored\n")
if haveGit:                                     # git's list: .gitignore holds
  var got = scanRepo(repo, ex)
  doAssert got.len == 3 and got[^1].title == "untracked, not ignored", $got
  got.setLen 2
  checkRepo(got, "repo, git's file list")
removeFile(repo / "src" / "new.R")
let saved = getEnv("PATH")
putEnv("PATH", "")                              # no git: the walk
checkRepo(scanRepo(repo, ex).filterIt("build" notin it.file), "repo, walk")
putEnv("PATH", saved)
doAssert "#+TITLE: Agenda: wkb-agenda-repo" in agendaText(repo, scanRepo(repo, ex), repo = true)

# -- which agenda -------------------------------------------------------------
let projects = getTempDir() / "wkb-agenda-projects"
removeDir(projects)
createDir(projects / "paper" / ".git")
createDir(projects / "loose")
doAssert agendaScope(repo / "src", projects) == (repo, true)
doAssert agendaScope(projects / "paper", projects) == (projects, false)  # a repo in Projetos
doAssert agendaScope(projects / "loose", projects) == (projects, false)
doAssert agendaScope(projects / "loose", "") == ("", false)
doAssert agendaScope(repo, "") == (repo, true)
removeDir(projects)
removeDir(repo)
echo "ALL OK"

# Dispatch from the agenda buffer: its entries' links, and its own folder as
# the scope (not the editor's start folder, which fell back to gAgendaDir).
doAssert agendaEntryTarget("** TODO [[file:/r/README.org::943][Plan line (x)]]  :gpu:") == ("/r/README.org", 943)
doAssert agendaEntryTarget("** TODO [#A] [[file:/a b/n.org::2][t]]") == ("/a b/n.org", 2)
doAssert agendaEntryTarget("* [[file:/r/README.org][README.org]]") == ("", 0)   # a file heading
doAssert agendaEntryTarget("Ctrl+click an entry to open it") == ("", 0)
doAssert dispatchStart(AgendaBuffer, "/home/u/Desktop/fastsem", "/home/u") == "/home/u/Desktop/fastsem"
doAssert dispatchStart(AgendaBuffer, "", "/home/u") == "/home/u"
doAssert dispatchStart("/home/u/p/notes.org", "/x", "/home/u") == "/home/u/p"
doAssert dispatchStart("*dispatch*", "/x", "/home/u") == "/home/u"
echo "agenda dispatch scope ok"

# :CHECK: in the agenda: read as dispatch reads it, shown under the entry,
# marked when dispatch would drop it.
block checks:
  let d = getTempDir() / "wkb-agenda-check"
  removeDir(d); createDir(d)
  let text = """* TODO Fix the parser  :gpu:
:PROPERTIES:
:CHECK: nim c -r tests/t.nim && FASTSEM_NO_GPU=1 build/t
:END:
Body text.
* TODO Bad check
:PROPERTIES:
:CHECK: make test (all)
:END:
* TODO No check
:PROPERTIES:
:CATEGORY: x
:END:
** TODO Child with its own
:PROPERTIES:
:CHECK: make child
:END:
"""
  writeFile(d / "t.org", text)
  let items = scanAgenda(d)
  doAssert items.len == 4, $items.len
  doAssert items[0].check == "nim c -r tests/t.nim && FASTSEM_NO_GPU=1 build/t", items[0].check
  doAssert items[1].check == "make test (all)"
  doAssert items[2].check == "", items[2].check            # stops at the child heading
  doAssert items[3].check == "make child"
  for it in items:                                          # the same value dispatch uses
    doAssert it.check == bodyProperty(headingBody(text, it.line), "CHECK"), it.title
  let txt = agendaText(d, items)
  doAssert "   check: ~nim c -r tests/t.nim && FASTSEM_NO_GPU=1 build/t~\n" in txt, txt
  doAssert "   check: ~make test (all)~  (not passed to 3code: one line, no ')')" in txt, txt
  doAssert checkUsable(items[0].check) and not checkUsable(items[1].check)
  removeDir(d)
  echo "agenda checks ok"

# Descriptions in the agenda, and edits made there written back on save.
block editsInTheAgenda:
  let d = getTempDir() / "wkb-agenda-edit"
  removeDir(d); createDir(d)
  let org = """#+TITLE: Notes
* TODO Fix the parser  :gpu:
SCHEDULED: <2026-12-04 Thu>
:PROPERTIES:
:CHECK: make test
:END:
It fails on empty input.
  - see parse.nim

* TODO Bare item
* DONE Closed one
* TODO Long one
""" & (block:
    var t = ""
    for i in 1 .. MaxDescShown + 5: t.add "line " & $i & "\n"
    t)
  writeFile(d / "notes.org", org)
  writeFile(d / "plan.md", "# Plan\n## TODO Port it\nPort the thing.\n")
  var items = scanAgenda(d)
  doAssert items.mapIt(it.title) == @["Fix the parser", "Bare item", "Long one", "Port it"], $items.mapIt(it.title)
  doAssert items[0].desc == @["It fails on empty input.", "  - see parse.nim"], $items[0].desc
  doAssert items[1].desc.len == 0 and items[2].desc.len == MaxDescShown and items[2].more == 5
  let txt = agendaText(d, items, repo = true)
  doAssert "   SCHEDULED: <2026-12-04 Thu>\n   check: ~make test~\n   It fails on empty input.\n     - see parse.nim\n" in txt, txt
  doAssert "Bare item]]\n   check: \n" in txt, "a slot to fill in, in a repository"
  doAssert "   \xE2\x80\xA6 5 more lines in the file\n" in txt
  doAssert agendaText(d, items, repo = false).count("check:") == 1, "outside a repository: only real checks"
  # unedited: no changes
  doAssert agendaChanges(items, parseAgendaEdits(txt)).len == 0
  # edit: a check for the bare item, a new description for the parser, the
  # long one's first line, and the Markdown item's check
  var ed = txt.replace("Bare item]]\n   check: \n", "Bare item]]\n   check: nim check src/x.nim\n   Make it bare no more.\n")
  ed = ed.replace("   It fails on empty input.\n     - see parse.nim\n", "   It fails on empty input and on a lone comma.\n")
  ed = ed.replace("   line 1\n", "   first line\n")
  ed = ed.replace("Port it]]\n   check: \n", "Port it]]\n   check: make port\n")
  let changes = agendaChanges(items, parseAgendaEdits(ed))
  doAssert changes.len == 4, $changes.len
  doAssert writeAgendaChanges(changes) == "agenda: wrote 4 items back to 2 files"
  let after = readFile(d / "notes.org")
  doAssert "* TODO Fix the parser  :gpu:\nSCHEDULED: <2026-12-04 Thu>\n:PROPERTIES:\n:CHECK: make test\n:END:\nIt fails on empty input and on a lone comma.\n\n* TODO Bare item\n:PROPERTIES:\n:CHECK: nim check src/x.nim\n:END:\nMake it bare no more.\n* DONE Closed one\n" in after, after
  doAssert "* TODO Long one\nfirst line\nline 2\n" in after and "line 25\n" in after, "the lines not shown are kept"
  doAssert readFile(d / "plan.md") == "# Plan\n## TODO Port it\n:CHECK: make port\nPort the thing.\n", readFile(d / "plan.md")
  # what dispatch now reads
  let t2 = readFile(d / "notes.org")
  doAssert bodyProperty(headingBody(t2, 9), "CHECK") == "nim check src/x.nim"
  # rescanned, the agenda shows the edits and has no changes of its own
  items = scanAgenda(d)
  let txt2 = agendaText(d, items, repo = true)
  doAssert "   check: ~nim check src/x.nim~\n   Make it bare no more.\n" in txt2
  doAssert agendaChanges(items, parseAgendaEdits(txt2)).len == 0
  # the file changed under the agenda: nothing is written, the user is told
  let stale = items
  writeFile(d / "notes.org", readFile(d / "notes.org").replace("* TODO Bare item", "* TODO Renamed item"))
  let before = readFile(d / "notes.org")
  let ed2 = agendaText(d, stale, repo = true).replace("   Make it bare no more.\n", "   Changed.\n").
            replace("   check: ~make port~\n", "   check: make port2\n")
  var raised = false
  try: discard writeAgendaChanges(agendaChanges(stale, parseAgendaEdits(ed2)))
  except IOError as e:
    raised = true
    doAssert "moved in notes.org" in e.msg, e.msg
  doAssert raised and readFile(d / "notes.org") == before
  doAssert "make port\n" in readFile(d / "plan.md"), "all or nothing: plan.md untouched too"
  removeDir(d)
  echo "agenda edits ok"
