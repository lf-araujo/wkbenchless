## nim-host -- the `nimteractive` warm Nim session, driven over wkbenchless's
## session text protocol instead of a python carrier or an external binary.
##
## Spawned as `wkbenchless nim-host` (see wkbenchless.nim's subcommand
## dispatch) and wired up as the `nimteractive` REPL in wkbagent.nim. On
## startup it prints the ready token; then for each `RUN <file> <nonce>` line
## it evals the file's code in the warm session (nimsession.nim) and brackets
## that block's captured output with the BEGIN/END markers + nonce the session
## reader (wkbsession.nim) keys on. `QUIT` exits.

import std/[strutils, os]
import nimsession
from wkbbabel/drivers import markerBegin, markerEnd, readyToken   # the session protocol

const
  BOR = markerBegin
  EOR = markerEnd
  RDY = readyToken

proc nimHost*(params: seq[string] = @[]): int =
  ## `--engine:builtin` (a `nimteractive` block): the editor's own compiler,
  ## else (a `nim` block) the system's `nim`.
  if "--engine:builtin" in params: gEngine = enBuiltin
  initGlobalSession()
  try: gSession.key = cacheKey(@[])   # version/lockfile-keyed persistent nimcache
  except CatchableError: discard
  stdout.writeLine(RDY)               # handshake: startSession waits for this
  stdout.flushFile()
  for raw in stdin.lines:
    let line = raw.strip()
    if line.len == 0: continue
    if line == "QUIT": break
    if not line.startsWith("RUN "): continue
    # "RUN <path> <nonce>": nonce is the last token, path is everything before.
    let rest = line[4 .. ^1].strip()
    let sp = rest.rfind(' ')
    if sp < 0: continue
    let path = rest[0 ..< sp].strip()
    let nonce = rest[sp + 1 .. ^1].strip()
    stdout.writeLine(BOR & " " & nonce)   # printed BEFORE eval redirects FD 1
    stdout.flushFile()
    var body = ""
    try:
      let code = readFile(path)
      let (outp, err) = gSession.evalBlock(code)
      body =
        if err.len > 0: (if outp.len > 0: outp & "\n" else: "") & err
        else: outp
      let note = takeNotice()
      if note.len > 0: body = note & "\n" & body
    except CatchableError:
      body = "nim-host error: " & getCurrentExceptionMsg()
    stdout.write(body)
    if body.len == 0 or body[^1] != '\n': stdout.write("\n")
    stdout.writeLine(EOR & " " & nonce)
    stdout.flushFile()
  0

proc nimDoctor*(params: seq[string] = @[]): int =
  ## `wkbenchless nim-doctor [--allow-vm]`: can this editor run Nim? Runs two
  ## blocks on the built-in engine (`nimteractive`) -- plain Nim, then C via
  ## libtcc -- and says what a `nim` block would use. Exit 0 when the
  ## built-in compiler (libtcc) works; with --allow-vm, also when only Nim's VM
  ## does. CI runs it on every platform with the libtcc it ships.
  gEngine = enBuiltin
  initGlobalSession()
  gSession.key = cacheKey(@["nim-doctor"])
  let (plain, plainErr) = gSession.evalBlock("echo 6 * 7")
  let inVm = takeNotice().len > 0
  let engine = if inVm: "Nim's VM (libtcc not found)" else: "built-in compiler + libtcc"
  echo "nimteractive: ", engine, ", Nim ", NimVersion
  let plainOk = plainErr.len == 0 and plain.strip == "42"
  echo "  plain Nim:  ", (if plainOk: "ok" else: "FAILED: " & plainErr & plain)
  var cOk = false
  if not inVm:
    let (c, cErr) = gSession.evalBlock(
      "proc strlen(s: cstring): csize_t {.importc, header: \"<string.h>\".}\n" &
      "echo strlen(\"hello\")")
    cOk = cErr.len == 0 and c.strip == "5"
    echo "  C (importc): ", (if cOk: "ok" else: "FAILED: " & cErr & c)
  let nimExe = findExe("nim")
  echo "nim blocks:   ", (if nimExe.len > 0: "system nim at " & nimExe
                           else: "no `nim` on the PATH (install Nim to use them)")
  if plainOk and (cOk or (inVm and "--allow-vm" in params)): 0 else: 1
