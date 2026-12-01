## The warm Nim compiler (src/warmnim.nim) for nimteractive sessions: built on
## demand against the Nim the session compiles with, and spoken to by
## nimsession instead of spawning `nim c` for every block.
##
## Building: the session's toolchain is found (`nim dump`: its lib/), its own
## `compiler/` sources are copied into the cache and patched (pipelines.nim
## keeps each module's analysed top-level statements, so codegen can be run
## again without re-analysis), lib/ config/ doc/ dist/ linked beside them, and
## warmnim compiled with that toolchain's nim. Keyed by the Nim version; a
## version the patch does not fit is marked unsupported and sessions keep the
## plain `nim c` path. `wkbenchless warmnim-build` runs it in the background.

import std/[os, osproc, strutils, streams]
import checksums/sha1

const
  warmnimSource = staticRead("warmnim.nim")
  patchAnchors = [
    ("proc processPipeline(graph: ModuleGraph; semNode: PNode; bModule: PPassContext): PNode =\n" &
     "  case graph.pipelinePass\n  of CgenPass:\n    result = semNode\n    if bModule != nil:\n" &
     "      genTopLevelStmt(BModule(bModule), result)",
     "var\n" &
     "  keepTopLevel* = false             ## warmnim: keep what codegen needs to replay a module\n" &
     "  keptTopLevel*: Table[int, seq[PNode]]   ## module position -> its analysed top-level statements\n" &
     "  keptFinal*: Table[int, PNode]           ## module position -> its closing node\n" &
     "  keptIdgen*: Table[int, IdGenerator]\n\n" &
     "proc processPipeline(graph: ModuleGraph; semNode: PNode; bModule: PPassContext): PNode =\n" &
     "  case graph.pipelinePass\n  of CgenPass:\n    result = semNode\n    if bModule != nil:\n" &
     "      if keepTopLevel:\n" &
     "        keptTopLevel.mgetOrPut(BModule(bModule).module.position, @[]).add copyTree(semNode)\n" &
     "      genTopLevelStmt(BModule(bModule), result)"),
    ("  let finalNode = closePContext(graph, ctx, nil)\n  case graph.pipelinePass\n  of CgenPass:\n" &
     "    if bModule != nil:\n      let m = BModule(bModule)",
     "  let finalNode = closePContext(graph, ctx, nil)\n  case graph.pipelinePass\n  of CgenPass:\n" &
     "    if bModule != nil:\n      let m = BModule(bModule)\n" &
     "      if keepTopLevel:\n" &
     "        keptFinal[module.position] = (if finalNode == nil: nil else: copyTree(finalNode))\n" &
     "        keptIdgen[module.position] = idgen")]
  readyLine = "@@WARMNIM READY"
  replyPrefix = "@@WARMNIM"

proc nimToolchain*(): string =
  ## The toolchain `nim` on the PATH belongs to (the folder holding lib/), "" if none.
  let (output, code) = execCmdEx("nim dump")
  if code != 0: return ""
  for line in output.splitLines:
    let l = line.strip
    if l.endsWith("lib") and fileExists(l / "system.nim"): return l.parentDir

proc nimVersionLine(): string =
  let (output, _) = execCmdEx("nim --version")
  output.splitLines[0]

proc warmnimDir*(): string =
  ## Where this Nim's warm compiler lives (keyed by its version line).
  getCacheDir() / "wkbenchless" / "warmnim" / ($secureHash(nimVersionLine()))[0 .. 11]

proc warmnimExe*(): string = warmnimDir() / "bin" / "warmnim" & ExeExt

proc warmnimState*(): string =
  ## "ready", "building", "unsupported" (a reason in the folder's `failed`), or "".
  let d = warmnimDir()
  if fileExists(d / "failed"): "unsupported"
  elif fileExists(warmnimExe()) and fileExists(d / "ok"): "ready"
  elif fileExists(d / "building"): "building"
  else: ""

proc buildWarmnim*(): int =
  ## Build the warm compiler for the `nim` on the PATH (`wkbenchless
  ## warmnim-build`); 0 when it is ready. A failure is recorded, not retried.
  when defined(windows):
    return 1                                   # not yet: the linked folders
  let d = warmnimDir()
  createDir(d)
  proc fail(why: string): int =
    writeFile(d / "failed", why & "\n")
    removeFile(d / "building")
    stderr.writeLine "warmnim: " & why
    1
  writeFile(d / "building", $getCurrentProcessId())
  let tc = nimToolchain()
  if tc.len == 0 or not dirExists(tc / "compiler"):
    return fail("no compiler sources beside this Nim (" & tc & ")")
  removeDir(d / "compiler")
  copyDir(tc / "compiler", d / "compiler")
  var pipelines = readFile(d / "compiler" / "pipelines.nim")
  for (anchor, patched) in patchAnchors:
    if anchor notin pipelines:
      return fail("this Nim's pipelines.nim does not fit the warm-compiler patch")
    pipelines = pipelines.replace(anchor, patched)
  writeFile(d / "compiler" / "pipelines.nim", pipelines)
  for sub in ["lib", "config", "doc", "dist"]:
    if dirExists(tc / sub):
      removeFile(d / sub)
      createSymlink(tc / sub, d / sub)
  createDir(d / "src")
  createDir(d / "bin")
  writeFile(d / "src" / "warmnim.nim", warmnimSource)
  let nim = if fileExists(tc / "bin" / "nim"): tc / "bin" / "nim" else: "nim"
  let (output, code) = execCmdEx(quoteShell(nim) & " c -d:release --hints:off --warnings:off " &
    "--path:" & quoteShell(d) & " -d:nimcore -d:useStdoutAsStdmsg --threads:on " &
    "-o:" & quoteShell(warmnimExe()) & " " & quoteShell(d / "src" / "warmnim.nim"))
  if code != 0: return fail("building warmnim failed:\n" & output)
  writeFile(d / "ok", nimVersionLine() & "\n")
  removeFile(d / "building")
  0

# -- the client: one warm compiler per session nimcache ------------------------

type WarmCompiler* = ref object
  p: Process
  key: string

var
  startedBuild = false
  autoBuild* = false
    ## the editor sets it: a first use builds the warm compiler in the
    ## background by running the editor again (`warmnim-build`). Off in any
    ## other program, which would only run itself again.

proc trace(msg: string) =
  ## WKB_WARMNIM_LOG=<file>: what the warm compiler client does, one line each.
  let f = getEnv("WKB_WARMNIM_LOG")
  if f.len > 0:
    try:
      let fh = open(f, fmAppend)
      fh.writeLine msg
      fh.close()
    except IOError: discard

proc ensureBuild() =
  ## First use: build the warm compiler in the background (the editor binary's
  ## `warmnim-build`); until it is ready, sessions use plain `nim c`.
  if not autoBuild or startedBuild or warmnimState() != "": return
  startedBuild = true
  try:
    discard startProcess(getAppFilename(), args = ["warmnim-build"],
                         options = {poDaemon, poStdErrToStdOut})
  except OSError: discard

proc close*(w: WarmCompiler) =
  if w != nil and w.p != nil:
    try:
      w.p.inputStream.writeLine "QUIT"
      w.p.inputStream.flush()
      discard w.p.waitForExit(2000)
    except CatchableError: discard
    w.p.close()
    w.p = nil

proc compile*(w: var WarmCompiler; key, nimcache, source, output: string;
              flags: openArray[string]): tuple[handled: bool; err: string] =
  ## Build `source` into `output` with the warm compiler. `handled` false: it
  ## is not available (yet) -- the caller compiles with `nim c` itself.
  when defined(windows): return (false, "")
  let state = warmnimState()
  if state != "ready":
    trace "not ready (" & state & "): nim c"
    ensureBuild()
    return (false, "")
  if w == nil: w = WarmCompiler()
  if w.p == nil or w.key != key or not w.p.running:
    trace "start (" & (if w.p == nil: "none" elif w.key != key: "new key" else: "it had exited") & ")"
    w.close()
    var args = @["c"] & @flags                 # the compiler wants its command first
    args.add "--nimcache:" & nimcache
    try:
      # in the sources' folder: configs come from there and its parents, as
      # with `nim c <source>` -- never from the editor's working directory
      w.p = startProcess(warmnimExe(), workingDir = source.parentDir, args = args,
                         options = {poStdErrToStdOut})
    except OSError: return (false, "")
    w.key = key
    var line = ""
    while w.p.outputStream.readLine(line):
      if line == readyLine: break
    if line != readyLine:
      w.close()
      return (false, "")
  try:
    w.p.inputStream.writeLine "BUILD " & source & " " & output
    w.p.inputStream.flush()
  except CatchableError:
    w.close()
    return (false, "")
  var messages: seq[string]
  var line = ""
  var reply = ""
  while w.p.outputStream.readLine(line):
    if line.startsWith(replyPrefix):
      reply = line
      break
    messages.add line
  trace "BUILD " & source.extractFilename & " -> " & reply & (if messages.len > 0: "\n  " & messages.join("\n  ") else: "")
  if reply.len == 0:                            # it died: next time, a fresh one
    w.close()
    return (true, messages.join("\n"))
  if "RESTART" in reply: w.close()
  if reply == replyPrefix & " OK": (true, "")
  else: (true, (if messages.len > 0: messages.join("\n") else: reply))
