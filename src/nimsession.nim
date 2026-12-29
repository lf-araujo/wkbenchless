## nimsession -- a persistent *warm* Nim session: a growing script replayed
## through a real compiler on each eval. Vendored (and merged to one module)
## from lf-araujo/nimteractive (MIT) so wkbenchless needs no external
## `nimteractive` binary and no python carrier. Driven by `nimhost.nim`.
##
## Each eval re-runs imports+procs+history+newCode as one program: write a
## .nim, `nim c --app:lib` it against a persistent nimcache (keyed by
## imports/nim-version/lockfile), load the resulting .so/.dll (Nim runs NimMain
## as the library loads -- a POSIX constructor, DllMain on Windows -- so
## top-level statements and their stdout run as part of the load), capture
## stdout by pointing FD 1 at a temp file, unload, remove.
## State "persists" because the whole history is replayed every time; a block
## that redeclares a name hot-reloads (the old entry is dropped, see
## withoutShadowed). This replaced an earlier NimScript-VM design that had no
## FFI (so it could never import datamancer/arraymancer/fastsem-style packages).
##
## Two engines compile it (`gEngine`): `enSystem` -- the `nim` on the PATH
## (and its warm compiler), what a `#+begin_src nim` block runs on -- and
## `enBuiltin` -- the editor's own compiler with libtcc (`wkbenchless
## nim-build`, wkbnimc), what a `nimteractive` block runs on, with nothing
## installed. Where libtcc cannot be used, the built-in engine runs the same
## program in Nim's VM instead (`wkbenchless nim-vm`): no C there, but Nim.

import std/[dynlib, os, osproc, sha1, algorithm, strutils, sequtils]
import warmnimbuild        # the warm compiler: a session's imports analysed once

# FD-level stdout redirection: the C runtime's calls, spelled per platform.
when defined(windows):
  proc cDup(fd: cint): cint {.importc: "_dup", header: "<io.h>".}
  proc cDup2(fd, fd2: cint): cint {.importc: "_dup2", header: "<io.h>".}
  proc cClose(fd: cint): cint {.importc: "_close", header: "<io.h>".}
  proc cFileno(f: File): cint {.importc: "_fileno", header: "<stdio.h>".}
  const libExt = ".dll"
else:
  proc cDup(fd: cint): cint {.importc: "dup", header: "<unistd.h>".}
  proc cDup2(fd, fd2: cint): cint {.importc: "dup2", header: "<unistd.h>".}
  proc cClose(fd: cint): cint {.importc: "close", header: "<unistd.h>".}
  proc cFileno(f: File): cint {.importc: "fileno", header: "<stdio.h>".}
  const libExt = ".so"

# ---- cache keys / compile ---------------------------------------------------

type
  Engine* = enum
    enSystem    ## the `nim` on the PATH
    enBuiltin   ## the editor's compiler + libtcc; Nim's VM without libtcc

const
  VmErrorMarker* = "\x01WKB_NIM_VM_ERROR\x01"
    ## ends `nim-vm`'s output when the program failed (wkbnimvm)
  ToolFailureExit = 3
    ## `nim-build`'s exit code when libtcc, not the program, failed (wkbnimc)

var
  gEngine* = enSystem
  gInVm = false        ## the built-in engine fell back to the VM (no libtcc)
  gNotice = ""         ## said once, before the next block's output

proc takeNotice*(): string =
  ## A one-time note for the user (the VM fallback), "" when there is none.
  result = gNotice
  gNotice = ""

proc cacheDir(): string = getCacheDir() / "wkbenchless" / "nim-sessions"

proc nimVersion(): string =
  if gEngine == enBuiltin: return "builtin " & NimVersion
  let (output, _) = execCmdEx("nim --version")
  result = output.splitLines()[0]

proc lockfileHash(): string =
  let lf = getCurrentDir() / "nimble.lock"
  if fileExists(lf): $secureHash(readFile(lf))
  else: ""

proc cacheKey*(imports: seq[string]): string =
  let raw = imports.sorted.join("|") & "|" & nimVersion() & "|" & lockfileHash()
  result = ($secureHash(raw))[0..15]

proc sessionCacheDir(key: string): string = cacheDir() / key
proc tmpDir(key: string): string = sessionCacheDir(key) / "tmp"
proc nimcacheDir(key: string): string = sessionCacheDir(key) / "nimcache"

const libFlags = ["--app:lib", "-d:release", "-d:ssl", "--hints:off", "--warnings:off"]

var gWarm: WarmCompiler   ## the warm compiler (warmnim) of this session, once built

proc compileToLib(key, source, tag: string): tuple[soPath: string, err: string] =
  ## Compile `source` into a shared library, reusing a persistent nimcache dir
  ## keyed by `key` so heavy imports only pay generic instantiation / C
  ## compilation once. `tag` is unique per call (caller's job). The warm
  ## compiler (warmnim: imports analysed once per session) does it when it is
  ## built for this Nim; until then, and where it is not, `nim c`.
  let dir = tmpDir(key)
  createDir(dir)
  createDir(nimcacheDir(key))
  let srcPath = dir / (tag & ".nim")
  let soPath = dir / (tag & libExt)
  writeFile(srcPath, source)
  if gEngine == enBuiltin:
    # the editor's compiler, in a child (its global state starts fresh)
    let (output, code) = execCmdEx(quoteShell(getAppFilename()) & " nim-build " &
      quoteShell(srcPath) & " " & quoteShell(soPath) & " " & quoteShell(nimcacheDir(key)))
    if code == ToolFailureExit: return ("", VmErrorMarker)    # no libtcc: the VM
    if code != 0: return ("", output.strip.replace("Error: ", ""))
    return (soPath, "")
  if findExe("nim").len == 0:
    return ("", "no `nim` on the PATH: a `nim` block runs the system's Nim. " &
                "A `nimteractive` block runs the one built into wkbenchless.")
  let (handled, warmErr) = gWarm.compile(key, nimcacheDir(key), srcPath, soPath, libFlags)
  if handled:
    return (if warmErr.len > 0: ("", warmErr) else: (soPath, ""))
  let cmd = "nim c " & libFlags.join(" ") & " " &
            "--nimcache:" & quoteShell(nimcacheDir(key)) & " " &
            "-o:" & quoteShell(soPath) & " " & quoteShell(srcPath)
  let (output, code) = execCmdEx(cmd)
  if code != 0: return ("", output)
  result = (soPath, "")

# ---- session ----------------------------------------------------------------

type
  HistEntry = object
    code: string
    names: seq[string]   ## top-level let/var/const/proc names this entry declares
    cached: string       ## :cache key: replayed from its saved values ("" = run)

  Session* = ref object
    key*: string
    blockCounter: int
    imports: string
    procs: string
    history: seq[HistEntry]

var gSession*: Session

proc newSession*(): Session = Session()
proc initGlobalSession*() = gSession = newSession()

proc declaredNames(code: string): seq[string] =
  ## Heuristic line scan for names a block declares at top level -- enough to
  ## drive redefinition-shadowing (see evalBlock); misses multi-line decls.
  for rawLine in code.splitLines:
    let line = rawLine.strip()
    for prefix in ["let ", "var ", "const "]:
      if line.startsWith(prefix):
        let rest = line[prefix.len..^1]
        let eqIdx = rest.find('=')
        let namesPart = if eqIdx >= 0: rest[0..<eqIdx] else: rest
        for n in namesPart.split(','):
          var nm = n.strip(chars = Whitespace + {'(', ')'})
          let colonIdx = nm.find(':')
          if colonIdx >= 0: nm = nm[0..<colonIdx].strip()
          if nm.len > 0 and nm[0] in {'a'..'z', 'A'..'Z', '_'}:
            result.add(nm)
    if line.startsWith("proc "):
      let rest = line[5..^1]
      var nameEnd = rest.len
      let parenIdx = rest.find('(')
      if parenIdx >= 0 and parenIdx < nameEnd: nameEnd = parenIdx
      let starIdx = rest.find('*')
      if starIdx >= 0 and starIdx < nameEnd: nameEnd = starIdx
      let nm = rest[0..<nameEnd].strip()
      if nm.len > 0: result.add(nm)

proc withoutShadowed(entries: seq[HistEntry], names: seq[string]): seq[HistEntry] =
  ## Drop any history entry that declares a name being redefined -- the "hot
  ## reload" mechanism: re-running an edited block replaces its old entry
  ## instead of erroring with "redefinition of ...".
  if names.len == 0: return entries
  for e in entries:
    var shadowed = false
    for n in e.names:
      if n in names: shadowed = true; break
    if not shadowed: result.add(e)

proc scriptFor(s: Session, entries: seq[HistEntry]): string =
  result = s.imports
  if s.procs != "": result &= "\n" & s.procs
  for entry in entries: result &= "\n" & entry.code

proc fullScript(s: Session): string = s.scriptFor(s.history)

var gBlockCounter = 0
  ## per process, not per session: a block's file, module and library are
  ## never named the same twice in one process -- macOS keeps a library
  ## dlopen'ed by path after dlclose, so a new session's block_1 would run the
  ## old session's block_1

proc nextTag(s: Session; suffix = ""): string =
  inc s.blockCounter
  inc gBlockCounter
  result = "block_" & $gBlockCounter
  if suffix != "": result &= "_" & suffix

proc runLib(soPath: string): tuple[stdout: string, err: string] =
  ## Load `soPath`: `--app:lib` runs NimMain as the library loads (a POSIX
  ## constructor; DllMain on Windows), so top-level statements -- and their
  ## stdout -- run inside loadLib itself; a built-in (tcc) library is built
  ## --noMain and its NimMain called here instead. FD 1 points at a temp file meanwhile:
  ## a file never fills up, where a pipe nobody reads until the load returns
  ## blocked the block's writes for good once it held 64 KB.
  let capPath = soPath & ".out"
  var cap: File
  if not open(cap, capPath, fmWrite): return ("", "could not create " & capPath)
  stdout.flushFile()
  let savedOut = cDup(1)
  discard cDup2(cFileno(cap), 1)   # the C runtime's fd (getFileHandle is an
                                    # OS HANDLE on Windows in newer Nims)
  var runErr = ""
  let lib = loadLib(soPath)
  if lib == nil: runErr = "could not load " & soPath
  else:
    if gEngine == enBuiltin:
      # built --noMain (wkbnimc): the program runs when called, not on load
      let main = cast[proc() {.cdecl, gcsafe.}](lib.symAddr("NimMain"))
      if main == nil: runErr = "no NimMain in " & soPath
      else: main()
    unloadLib(lib)
  stdout.flushFile()
  discard cDup2(savedOut, 1)
  discard cClose(savedOut)
  cap.close()
  let captured = try: readFile(capPath) except IOError: ""
  try: removeFile(capPath) except OSError: discard
  result = (captured.strip(leading = false), runErr)

proc runVm(key, script, tag: string): tuple[stdout: string, err: string] =
  ## The program in Nim's VM (`wkbenchless nim-vm`): output, then the error
  ## after `VmErrorMarker` if it failed.
  let dir = tmpDir(key)
  createDir(dir)
  let srcPath = dir / (tag & ".nim")
  writeFile(srcPath, script)
  let (output, _) = execCmdEx(quoteShell(getAppFilename()) & " nim-vm " & quoteShell(srcPath))
  try: removeFile(srcPath) except OSError: discard
  let m = output.find(VmErrorMarker)
  if m >= 0: ("", output[m + VmErrorMarker.len .. ^1].strip)
  else: (output, "")

proc evalRaw(s: Session, script, tag: string): tuple[stdout: string, err: string] =
  if gInVm: return runVm(s.key, script, tag)
  let (soPath, compileErr) = compileToLib(s.key, script, tag)
  if compileErr == VmErrorMarker:
    gInVm = true
    gNotice = "(libtcc not found: nimteractive runs in Nim's VM -- no C " &
      "imports; a `nim` block uses the system's Nim)"
    return runVm(s.key, script, tag)
  if compileErr != "": return ("", compileErr)
  result = runLib(soPath)
  removeFile(soPath)
  removeFile(s.key.tmpDir / (tag & ".nim"))

const
  RuntimeErrorMarker = "\x01NIMTERACTIVE_RUNTIME_ERROR\x01"
  BeginMarker = "\x02NIMTERACTIVE_BEGIN\x02"
  EndMarker = "\x02NIMTERACTIVE_END\x02"

proc wrapGuarded(code: string): string =
  ## Run the block inside `try: ... except CatchableError, Defect:` (a bare
  ## `except:` would let a Defect like IndexDefect abort the whole host), with
  ## imports hoisted out (Nim only allows them at top level). Begin/End markers
  ## bracket this block's own output so runGuarded can extract exactly it.
  var imports, body: seq[string]
  for line in code.splitLines:
    let s = line.strip()
    if s.startsWith("import ") or s.startsWith("import\t") or s.startsWith("from "):
      imports.add(line)
    else:
      body.add(line)
  result = ""
  if imports.len > 0: result &= imports.join("\n") & "\n"
  result &= "echo \"" & BeginMarker & "\"\n"
  result &= "try:\n" & indent(body.join("\n"), 2) &
    "\nexcept CatchableError as e:\n" &       # `as e`, not getCurrentExceptionMsg:
    "  echo \"" & RuntimeErrorMarker & "\", e.msg\n" &   # the VM has only this
    "except Defect as e:\n" &
    "  echo \"" & RuntimeErrorMarker & "\", e.msg\n"
  result &= "echo \"" & EndMarker & "\""

proc runGuarded(s: Session; prefix, code, tag: string): tuple[stdout: string, err: string] =
  let (full, err) = s.evalRaw(prefix & "\n" & wrapGuarded(code), tag)
  if err != "": return ("", err)
  let beginIdx = full.find(BeginMarker)
  if beginIdx < 0:
    return ("", "internal error: output markers not found in: " & full)
  let contentStart = full.find('\n', beginIdx) + 1
  let endIdx = full.find(EndMarker, contentStart)
  let content = if endIdx >= 0: full[contentStart ..< endIdx] else: full[contentStart..^1]
  let runtimeIdx = content.find(RuntimeErrorMarker)
  if runtimeIdx >= 0:
    return ("", content[runtimeIdx + RuntimeErrorMarker.len ..^ 1].strip())
  result = (content.strip(leading = false), "")

proc setImports*(s: Session; imports: seq[string]): tuple[stdout: string, err: string] =
  s.imports = imports.mapIt("import " & it).join("\n")
  s.procs = ""
  s.history = @[]
  s.key = cacheKey(imports)
  result = s.evalRaw(s.imports, s.nextTag())

proc setProcs*(s: Session; code: string): tuple[stdout: string, err: string] =
  s.procs = code
  s.history = @[]
  result = s.evalRaw(s.imports & "\n" & s.procs, s.nextTag())

# ---- :cache -- a block's values kept, not recomputed on every replay ----------
# Replay re-runs every earlier block on each eval; for an expensive one (data
# read, a model fitted) that is the whole cost. A block sent with a first line
# `#%cache <key>` (wkb-babel does it for `:cache yes`, the key its content
# hash; `#%cache <key> run` when it wants the output: run and saved again)
# runs once and saves the values it declares; in every later replay its
# code sits in a proc that is only called when the saved file is missing, and
# the values come from the file. Its globals are not rewritten: they are
# declared again from the loaded tuple, as `let` or `var` as written (saved as
# JSON with std/jsonutils: objects, seqs, tables, refs). Only blocks whose
# top-level declarations are single-line let/var qualify.

const cacheDirective* = "#%cache "

proc evalBlock*(s: Session; code: string): tuple[stdout: string, err: string]

proc cacheFile(s: Session; key: string): string =
  sessionCacheDir(s.key) / "blocks" / (key & ".json")

proc cacheable(code: string): tuple[ok: bool; why: string; names: seq[(string, bool)]] =
  ## The values a block declares (name, is var), or why it cannot be cached.
  for raw in code.splitLines:
    if raw.len == 0 or raw[0] in Whitespace or raw.startsWith("#"): continue
    let word = raw.splitWhitespace()[0]
    case word
    of "let", "var":
      if raw.strip == word:
        return (false, "a multi-line " & word & " section", @[])
      for nm in declaredNames(raw): result.names.add (nm, word == "var")
    of "proc", "func", "template", "macro", "iterator", "method", "converter", "type", "const":
      return (false, "it declares a " & word & " (only let/var values are kept)", @[])
    else: discard
  if result.names.len == 0: return (false, "it declares no let/var values to keep", @[])
  result.ok = true

proc splitImports(code: string): tuple[imports, body: string] =
  var imps, body: seq[string]
  for line in code.splitLines:
    let t = line.strip()
    if t.startsWith("import ") or t.startsWith("from "): imps.add line else: body.add line
  (imps.join("\n"), body.join("\n"))

proc tupleOf(names: seq[(string, bool)]): string =
  var parts: seq[string]
  for (n, _) in names: parts.add n & ": " & n
  "(" & parts.join(", ") & (if parts.len == 1: ",)" else: ")")

proc loaderCode(s: Session; key, code: string; names: seq[(string, bool)]): string =
  ## The block as replayed: its code in a proc called only without a saved
  ## file, its values declared again from the loaded (or computed) tuple.
  let (imps, body) = splitImports(code)
  let f = s.cacheFile(key)
  result = (if imps.len > 0: imps & "\n" else: "") & "import std/[os, json, jsonutils]\n" &
    "proc wkbCached_" & key & "(): auto =\n" & indent(body, 2) & "\n  " & tupleOf(names) & "\n" &
    "let wkbCacheV_" & key & " = (if fileExists(" & f.escape & "): parseJson(readFile(" & f.escape & ")" &
    ").jsonTo(typeof(wkbCached_" & key & "())) else: wkbCached_" & key & "())\n"
  for (n, isVar) in names:
    result.add (if isVar: "var " else: "let ") & n & " = wkbCacheV_" & key & "." & n & "\n"

proc saverCode(s: Session; key, code: string; names: seq[(string, bool)]): string =
  ## The block's first run: as written, then its values saved.
  let f = s.cacheFile(key)
  # (NimScript, the VM fallback, spells createDir mkDir)
  code & "\nimport std/[os, json, jsonutils]\nwhen defined(nimscript): mkDir(" & f.parentDir.escape &
    ")\nelse: createDir(" & f.parentDir.escape & ")\n" &
    "writeFile(" & f.escape & ", $" & tupleOf(names) & ".toJson)"

proc evalCached(s: Session; key, code: string; rerun: bool): tuple[stdout: string, err: string] =
  ## A `:cache` block: loaded when saved before (a new session, or replayed),
  ## else run and saved; `rerun` (`#%cache <key> run`: the editor wants its
  ## output) always runs and saves it again. History keeps the loader.
  let (ok, why, names) = cacheable(code)
  if not ok:
    var r = s.evalBlock(code)
    if r.err == "": r.stdout = "(not cached: " & why & ")\n" & r.stdout
    return r
  let declared = names.mapIt(it[0])
  let hist = s.history.withoutShadowed(declared)
  let loader = s.loaderCode(key, code, names)
  let first = if fileExists(s.cacheFile(key)) and not rerun: loader
              else: s.saverCode(key, code, names)
  let (output, err) = s.runGuarded(s.scriptFor(hist), first, s.nextTag("cache"))
  if err != "": return ("", err)
  s.history = hist & HistEntry(code: loader, names: declared, cached: key)
  (output, "")

proc evalBlock*(s: Session; code: string): tuple[stdout: string, err: string] =
  ## Append to history, replay the full script, return this block's own output.
  ## Hot-reload: a new entry redeclaring an earlier name drops the earlier
  ## entry first. If the expression "has to be used", retry wrapped in `echo`
  ## (prints the value like a REPL), then `discard` for types with no `$`.
  let trimmed = code.strip()
  if trimmed.startsWith(cacheDirective):              # `:cache yes`: see evalCached
    let nl = trimmed.find('\n')
    let words = trimmed[cacheDirective.len ..< (if nl < 0: trimmed.len else: nl)].splitWhitespace()
    if words.len > 0 and words[0].allCharsInSet(Letters + Digits):
      return s.evalCached(words[0], (if nl < 0: "" else: trimmed[nl + 1 .. ^1]),
                          rerun = words.len > 1 and words[1] == "run")
  block:
    let names = declaredNames(trimmed)
    let candidateHist = s.history.withoutShadowed(names)
    let (output, err) = s.runGuarded(s.scriptFor(candidateHist), trimmed, s.nextTag())
    if err == "":
      s.history = candidateHist & HistEntry(code: trimmed, names: names)
      return (output, "")
    elif "has to be used" notin err:
      return ("", err)
  block:
    let echoCode = "echo " & trimmed
    let (output, err) = s.runGuarded(s.fullScript(), echoCode, s.nextTag("echo"))
    if err == "":
      s.history.add HistEntry(code: echoCode, names: @[])
      return (output, "")
  block:
    let discardCode = "discard " & trimmed
    let (output, err) = s.runGuarded(s.fullScript(), discardCode, s.nextTag("discard"))
    if err == "":
      s.history.add HistEntry(code: discardCode, names: @[])
      return (output, "")
  result = ("", "error: " & trimmed)

proc resetSession*(s: Session) =
  s.imports = ""
  s.procs = ""
  s.history = @[]
