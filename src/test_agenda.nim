## The agenda's scan: open TODOs in .org / .md / .Rmd files, by rg, grep and
## the Nim walk alike.
import std/[os, sequtils, strutils]
import wkbagenda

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
