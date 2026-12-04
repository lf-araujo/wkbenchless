## The agenda's scan: open TODOs in .org / .md / .Rmd files, by rg, grep and
## the Nim walk alike.
import std/[os, strutils]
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

check(scanAgenda(root), "auto (rg if found)")
let saved = getEnv("PATH")
putEnv("PATH", "/usr/bin:/bin")             # grep, but no rg (unless in /usr/bin)
check(scanAgenda(root), "grep or rg")
putEnv("PATH", "")
check(scanAgenda(root), "nim walk")
putEnv("PATH", saved)

let txt = agendaText(root, scanAgenda(root))
doAssert "** TODO [#A] [[file:" & root / "paper" / "notes.org" & "::2][Fix figure 2 see x]]  :paper:figs:" in txt, txt
doAssert "   DEADLINE: <2026-12-05 Fri>  SCHEDULED: <2026-12-04 Thu>" in txt
echo txt
removeDir(root)
echo "ALL OK"
