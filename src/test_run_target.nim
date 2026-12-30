## test_run_target -- where Ctrl+Enter sends a line: a block's :session, in the
## org file and in its C-e edit buffer (which is a plain .R file, and went to
## r/default), the file's own language otherwise.
##   nim c -r --hints:off src/test_run_target.nim
import std/[os, strutils]
let root = getTempDir() / ("wkb-run-target-" & $getCurrentProcessId())
putEnv("XDG_CACHE_HOME", root / "cache")
import wkbcore

registerRepl("r", ReplSpec())                  # only that R has a REPL matters here
createDir(root)
writeFile(root / "a.org", "* Setup\n#+name: setup\n#+begin_src R :session z-model :results output none\nlibrary(x)\ny <- 2\n#+end_src\n")
var app = App()
app.ed = createSynEdit(Font(0))
openFile(app, root / "a.org")
app.ed.gotoLine(4, 0)                          # library(x), inside the block
var t = runTarget(app)
doAssert t.ok and t.lang == "r" and t.session == "z-model", $t
srcEditBlock(app)                              # C-e: the block on its own
doAssert app.filePath.endsWith(".R") and app.ed.getLineText(0) == "library(x)", app.filePath
app.ed.gotoLine(1, 0)
t = runTarget(app)
doAssert t.ok and t.session == "z-model", "the edit buffer sent to " & t.lang & "/" & t.session
app.curSession = "other"                       # a run elsewhere moved the current session
t = runTarget(app)
doAssert t.session == "z-model", $t
srcEditBlock(app)                              # back to the org file
writeFile(root / "b.R", "x <- 1\n")
openFile(app, root / "b.R")
app.docLang = "r"
t = runTarget(app)
doAssert t.ok and t.session == "default", "a plain .R file: its language's default"
removeDir(root)
echo "run target ok"
