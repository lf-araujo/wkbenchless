## The warm Nim compiler (warmnim) under a nimteractive session: blocks run
## through it once it is built (here: built first if it is not, ~1 min once
## per Nim version), state carries over, a compile error in a block is
## reported and the next block still runs, a later block may import more, a
## redefinition replaces the earlier one, and a block that needs nothing new
## from its imports recompiles only its own C.
##   nim c -r --hints:off src/test_warmnim.nim

import std/[os, strutils]
import nimsession, warmnimbuild

when defined(windows):
  echo "warmnim: not on Windows yet -- skipped"
  echo "ALL OK"
  quit 0

if warmnimState() != "ready":
  echo "building the warm compiler (once per Nim version)..."
  doAssert buildWarmnim() == 0, readFile(warmnimDir() / "failed")

let log = getTempDir() / "wkb-test-warmnim.log"
removeFile(log)
putEnv("WKB_WARMNIM_LOG", log)
initGlobalSession()
let s = gSession

proc run(code: string): tuple[stdout, err: string] =
  result = s.evalBlock(code)

var r = run("import std/[strutils, sequtils]\nlet xs = @[1, 2, 3]\necho xs.mapIt(it * 2).join(\",\")")
doAssert r.err == "" and r.stdout.strip == "2,4,6", $r
r = run("echo \"sum: \", xs.foldl(a + b)")
doAssert r.err == "" and r.stdout.strip == "sum: 6", $r
echo "state carries over ok"

r = run("echo undefinedThing + 1")
doAssert r.err.len > 0 and "undefinedThing" in r.err, $r
r = run("echo \"after the error: \", xs.len")
doAssert r.err == "" and r.stdout.strip == "after the error: 3", $r
echo "an error, then the next block ok"

r = run("import std/math\necho \"sqrt: \", sqrt(16.0)")
doAssert r.err == "" and r.stdout.strip == "sqrt: 4.0", $r
# (a name no earlier block uses: replay drops the earlier definition, so a
# history block that used it would no longer compile -- nimsession's rule)
r = run("let ys = @[1, 2]\necho ys.len")
doAssert r.err == "" and r.stdout.strip == "2", $r
r = run("let ys = @[10, 20, 30]\necho ys.len")
doAssert r.err == "" and r.stdout.strip == "3", $r
r = run("echo \"now: \", ys.foldl(a + b)")
doAssert r.err == "" and r.stdout.strip == "now: 60", $r
echo "a new import, a redefinition ok"

let trace = readFile(log)
doAssert "BUILD" in trace and "@@WARMNIM OK" in trace, trace
doAssert trace.count("start (") == 1, "one warm compiler for the whole session:\n" & trace
var lastOk = ""
for line in trace.splitLines:
  if "C to compile:" in line: lastOk = line
doAssert "C to compile: 1 of" in lastOk, "the last block needed only its own C:\n" & lastOk
echo "warm path used, one process, the last block recompiled only itself ok"
echo "ALL OK"
