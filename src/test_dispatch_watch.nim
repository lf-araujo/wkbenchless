## test_dispatch_watch -- the watchdog of an agenda run: it tees 3code's
## output into the run log and stops a run that goes past its limit, with
## everything it started, ending the log with STATUS: blocked.
##   nim c -r --hints:off src/test_dispatch_watch.nim
import std/[os, osproc, strutils, times]
import wkbdelegate

if paramCount() > 0 and paramStr(1) == "dispatch-watch":   # stands in for the editor
  quit(dispatchWatch(commandLineParams()[1 .. ^1]))

when defined(posix):
  let d = getTempDir() / "wkb-dispatch-watch"
  removeDir(d); createDir(d)
  let log = d / "run.log"
  let marker = d / "child-alive"
  # A fake 3code: prints, starts a long child (a build it left running), never ends.
  let fake = "echo working; (sleep 30; touch " & quoteShell(marker) & ") & " &
             "while true; do echo tick; sleep 0.2; done"
  let script = "pf=$(mktemp); { sh -c " & quoteShell(fake) & " & echo $! > \"$pf\"; wait $!; } | " &
               quoteShell(getAppFilename()) & " dispatch-watch \"$pf\" " & quoteShell(log) & " 0.05"
  let t0 = epochTime()
  let (o, code) = execCmdEx("bash -c " & quoteShell(script))
  let took = epochTime() - t0
  doAssert code == 0, o
  doAssert took < 15, "the run was not stopped (" & $took & " s)"
  doAssert "working" in o and "tick" in o, "the output reaches the tab"
  let l = readFile(log)
  doAssert "working" in l, "and the run log"
  doAssert "STATUS: blocked" in l and "0.05-minute limit" in l, l[max(0, l.len - 300) .. ^1]
  let st = parseAgentStatus(l)
  doAssert st.status == "blocked" and "stopped by the watchdog" in st.summary, $st
  sleep(300)
  let (left, _) = execCmdEx("pgrep -f " & quoteShell(marker))
  doAssert left.strip().len == 0, "what the run started was stopped too: " & left
  echo "time limit: stopped after ", formatFloat(took, ffDecimal, 1), " s"
  # A run that ends by itself: everything teed, no STATUS added.
  let (o2, _) = execCmdEx("bash -c " & quoteShell("pf=$(mktemp); { echo done-ok & echo $! > \"$pf\"; wait $!; } | " &
    quoteShell(getAppFilename()) & " dispatch-watch \"$pf\" " & quoteShell(log) & " 1"))
  doAssert "done-ok" in o2 and "watchdog" notin readFile(log)
  removeDir(d)
echo "dispatch watch ok"
