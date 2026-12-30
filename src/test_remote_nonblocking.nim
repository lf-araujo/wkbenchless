## Remote sessions never freeze the editor: every wait on a slow or silent
## host happens frame by frame. Each case fakes a host that never answers --
## no server needed -- and checks the calls the host loop makes return at once.
##   nim c -r --hints:off src/test_remote_nonblocking.nim

import std/[strutils, times, net, sets, tables]
from std/os import getTempDir, removeFile, fileExists, `/`, putEnv, delEnv, getEnv,
  createDir, removeDir, setFilePermissions, FilePermission
from std/os as stdos import nil
template sleep(ms: int) = stdos.sleep(ms)
import wkbcore

proc took(t0: float): float = epochTime() - t0

# -- writes: a child that stops reading ---------------------------------------
when not defined(windows):
  var p = spawnPty(["sleep", "30"])
  doAssert p.alive
  let big = repeat("x", 1_000_000)
  let t0 = epochTime()
  p.feed(big)
  doAssert took(t0) < 0.1, "a write to a child that does not read waited " & $took(t0) & " s"
  doAssert p.wpend.len > 0, "what did not fit is kept for later"
  closePty(p)
  echo "write to a stalled child: returns at once, rest kept (", p.wpend.len, " bytes)"

  # ...and what is kept still arrives, in order, as the child reads
  var c = spawnPty(["sh", "-c", "wc -l"])
  sleep(100)
  var lines = ""
  for i in 0 ..< 50_000: lines.add "line\n"
  c.feed(lines & "\x04")                          # Ctrl-D: end of input
  var acc = ""
  let t1 = epochTime()
  while "50000" notin acc and took(t1) < 20:
    discard pollOnce(c, acc, mirror = false); sleep(2)
  doAssert "50000" in acc, "kept input reaches the child: " & acc[max(0, acc.len - 200) .. ^1]
  closePty(c)
  echo "kept input arrives whole"

# -- a remote REPL that never answers its handshake ----------------------------
block:
  var spec = bashSpec
  spec.argv = @["sh", "-c", "sleep 30"]           # an ssh link that went quiet
  spec.stage = proc(pty: var Pty; code, nonce: string): string = ""
  let t0 = epochTime()
  let s = startSession(spec)
  doAssert took(t0) < 0.2, "starting a remote session waited " & $took(t0) & " s"
  doAssert s != nil and s.phase == spPriming
  var worst = 0.0
  for i in 0 ..< 20:
    let t = epochTime(); discard pollSession(s); worst = max(worst, took(t)); sleep(5)
  doAssert worst < 0.05, "a poll waited " & $worst & " s"
  closeSession(s)
  echo "silent remote handshake: start and polls return at once"

# -- staging code on a host that never confirms --------------------------------
block:
  var spec = bashSpec
  spec.stageSend = proc(pty: var Pty; code, nonce: string): tuple[path, marker: string] =
    pty.feed("true\n")                            # the host says nothing
    ("/nowhere", "WKBSTAGE" & nonce)
  let s = startSession(spec)
  doAssert s != nil
  let t0 = epochTime()
  while s.phase != spReady and took(t0) < 10: (discard pollSession(s); sleep(10))
  doAssert s.phase == spReady, "the local stand-in got ready"
  gStageTimeout = 0.5
  let t1 = epochTime()
  let j = s.submit("echo hi")
  doAssert took(t1) < 0.05, "submitting waited for the host"
  var done: seq[RunJob]
  var worst = 0.0
  while done.len == 0 and took(t1) < 5:
    let t = epochTime(); done.add pollSession(s); worst = max(worst, took(t)); sleep(10)
  doAssert done.len == 1 and done[0] == j and "did not confirm" in j.output, j.output
  doAssert worst < 0.05, "a poll waited " & $worst & " s"
  echo "unconfirmed staging: fails after the timeout, never blocks (", j.output, ")"

  # a host that does confirm: the run starts once the marker comes back
  s.spec.stageSend = proc(pty: var Pty; code, nonce: string): tuple[path, marker: string] =
    let f = getTempDir() / ("wkb-stage-" & nonce & ".sh")
    writeFile(f, code)                            # what the host would write
    pty.feed("sleep 0.3; echo WKB''STAGE" & nonce & "\n")   # echo can't match the marker
    (f, "WKBSTAGE" & nonce)
  gStageTimeout = 10
  let k = s.submit("echo staged-ok")
  done.setLen 0
  let t2 = epochTime()
  while done.len == 0 and took(t2) < 10: (done.add pollSession(s); sleep(10))
  doAssert done.len == 1 and k.output == "staged-ok", "staged run: " & k.output
  echo "confirmed staging: runs once the host answers"

  # a quiet run (objects / help) keeps its output out of the pane
  let before = s.pty.outbuf.len
  let q = s.submit("echo quiet-output", quiet = true)
  done.setLen 0
  let t3 = epochTime()
  while done.len == 0 and took(t3) < 10: (done.add pollSession(s); sleep(10))
  doAssert q.output == "quiet-output", q.output
  doAssert "quiet-output" notin s.pty.outbuf[before .. ^1], "a quiet run stays out of the pane"
  echo "quiet run: output kept out of the pane"
  closeSession(s)

# -- an ssh master that never answers `ssh -O check` ---------------------------
when not defined(windows):
  if stdos.findExe("ssh").len > 0:
    let sock = getTempDir() / "wkb-fake-master.sock"
    if fileExists(sock): removeFile(sock)
    let server = newSocket(AF_UNIX, SOCK_STREAM, IPPROTO_IP)
    server.bindUnix(sock)
    server.listen()                     # accepts (the kernel queues it), never replies
    putEnv("WKB_SSH_CONTROL_PATH", sock)
    gSshCheckTimeout = 0.5
    let t0 = epochTime()
    let up = sshMasterUpForTest("fakehost")
    doAssert not up, "a master that never answers is not up"
    doAssert took(t0) < 1.5, "the check waited " & $took(t0) & " s"
    let t1 = epochTime()
    discard sshMasterUpForTest("fakehost")     # cached: no second wait
    doAssert took(t1) < 0.05
    gSshWatch.incl "fakehost2"
    var worst = 0.0
    for i in 0 ..< 30:                   # the watch loop's ticks
      let t = epochTime(); var app = App(); pollSshWatch(app); worst = max(worst, took(t))
      sleep(10)
    doAssert worst < 0.05, "a watch tick waited " & $worst & " s"
    gSshWatch.excl "fakehost2"
    server.close(); removeFile(sock); delEnv("WKB_SSH_CONTROL_PATH")
    echo "hung ssh master: bounded check, cached, watch ticks never wait"

# -- a reconnect probe to a host that takes long to answer --------------------
when not defined(windows):
  block:
    let bin = getTempDir() / "wkb-fake-ssh"
    createDir(bin)
    writeFile(bin / "ssh", "#!/bin/sh\ncase \"$*\" in *\"-O check\"*) exit 255;; esac\nsleep 3\nexit 255\n")
    setFilePermissions(bin / "ssh", {FilePermission.fpUserRead, fpUserWrite, fpUserExec})
    let savedPath = getEnv("PATH")
    putEnv("PATH", bin & ":" & savedPath)
    gSshWatch.incl "slowhost"
    var worst = 0.0
    let t0 = epochTime()
    while took(t0) < 8.0:               # long enough to check, probe and fail
      let t = epochTime(); var app = App(); pollSshWatch(app); worst = max(worst, took(t))
      if not gSshWatch.contains("slowhost") or
         gSshRetry.getOrDefault("slowhost").lastFail > 0: break
      sleep(20)
    doAssert worst < 0.1, "a watch tick waited " & $worst & " s (the probe ran in the frame)"
    doAssert gSshRetry.getOrDefault("slowhost").lastFail > 0, "the failed probe was noted"
    gSshWatch.excl "slowhost"
    putEnv("PATH", savedPath)
    removeDir(bin)
    echo "slow reconnect probe: runs in the background (worst tick ", worst, " s)"

echo "remote nonblocking ok"
