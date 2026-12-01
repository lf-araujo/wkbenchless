## `:cache` in a nimteractive session: a cached block runs once and saves the
## values it declares; later replays (every eval re-runs the history) and a
## new session load them instead of recomputing; editing the block (a new key)
## recomputes; a block that declares procs is run as usual and says why it is
## not cached.
##   nim c -r --hints:off src/test_nimcache.nim

import std/[os, strutils]
import nimsession

let runs = getTempDir() / "wkb-test-nimcache-runs.txt"
removeFile(runs)
removeDir(getCacheDir() / "wkbenchless" / "nim-sessions")

proc countRuns(): int =
  if fileExists(runs): readFile(runs).count('x') else: 0

let heavy = "let model = block:\n" &
            "  writeFile(" & runs.escape & ", (if fileExists(" & runs.escape & "): readFile(" &
            runs.escape & ") else: \"\") & \"x\")\n" &
            "  @[0.41, 0.23, 0.35]\n" &
            "var total = 0.0\n" &
            "for x in model: total += x\n" &
            "echo \"fitted\""
let cached = cacheDirective & "abc123def456\nimport std/os\n" & heavy

initGlobalSession()
var s = gSession
var r = s.evalBlock(cached)
doAssert r.err == "" and r.stdout.strip == "fitted", $r
doAssert countRuns() == 1
r = s.evalBlock("echo \"h2: \", model[0], \" total: \", total")
doAssert r.err == "" and r.stdout.strip == "h2: 0.41 total: 0.99", $r
r = s.evalBlock("total += 1.0\necho total")
doAssert r.err == "" and r.stdout.strip == "1.99", $r           # a cached var stays a var
doAssert countRuns() == 1, "replays loaded the saved values: " & $countRuns()
echo "runs once, replays load it ok"

initGlobalSession()                                  # a new session, same key
s = gSession
r = s.evalBlock(cached)
doAssert r.err == "" and countRuns() == 1, $r & " runs: " & $countRuns()
r = s.evalBlock("echo model.len")
doAssert r.err == "" and r.stdout.strip == "3", $r
echo "a new session loads it ok"

initGlobalSession()          # (a fresh history: a redefinition drops the old one,
s = gSession                 #  and a block that used it would no longer replay)
r = s.evalBlock(cacheDirective & "ffff0000aaaa\nimport std/os\n" & heavy)  # edited: a new key
doAssert r.err == "" and countRuns() == 2, $r & " runs: " & $countRuns()
echo "a new key recomputes ok"

r = s.evalBlock(cacheDirective & "0123abcd0123\nproc f(): int = 3\nlet y = f()\necho y")
doAssert r.err == "" and "not cached" in r.stdout and "3" in r.stdout, $r
echo "a block with a proc runs uncached ok"
echo "ALL OK"
