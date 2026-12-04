## Nim inside the editor: compile a Nim program to a shared library with no
## `nim` and no C compiler installed. Nim's compiler runs in-process (the same
## compiler sources the VM fallback embeds) against the embedded stdlib
## (wkbstdlib), and the C it generates is compiled and linked by libtcc, the
## Tiny C Compiler as a library, loaded at runtime from beside the editor or
## the usual library folders (LGPL: kept a separate library, never linked in).
##
## Used for the user config (wkbnativeconfig), as `wkbenchless config-build`
## in a child process: the window never waits for it, and the compiler's
## global state never accumulates in the editor across reloads.
##
## tcc code is unoptimised, which suits a config and glue code; a program that
## needs speed, or C a tcc cannot compile, still wants gcc/clang via `nim`.

import std/[os, strutils, parseopt, json, dynlib]
import compiler/[options, commands, modulegraphs, idents, main,
                 pathutils, msgs, cmdlinehelper, lineinfos]
when (NimMajor, NimMinor) >= (2, 4):
  # Nim 2.4's compiler keeps its AST tags in a NIF table that must be filled
  # before it compiles anything; 2.2's compiler has no ast2nif module.
  from compiler/ast2nif import registerNifAstTags
import wkbstdlib

type
  NimCompileError = object of CatchableError
    ## The program does not compile (its own error, for the user to fix).
  ToolError = object of CatchableError
    ## libtcc is missing or failed: not the program's fault, so a caller may
    ## build it another way (the system `nim`).

const toolFailureExit* = 3   ## `config-build` exit code for a ToolError

# -- libtcc, found and loaded at runtime -----------------------------------------------
type
  TccStateObj {.incompleteStruct.} = object   ## libtcc's TCCState, opaque
  TccState = ptr TccStateObj
var
  tccNew: proc(): TccState {.cdecl.}
  tccDelete: proc(s: TccState) {.cdecl.}
  tccSetOptions: proc(s: TccState; opts: cstring) {.cdecl.}
  tccAddIncludePath: proc(s: TccState; p: cstring): cint {.cdecl.}
  tccAddFile: proc(s: TccState; f: cstring): cint {.cdecl.}
  tccSetOutputType: proc(s: TccState; t: cint): cint {.cdecl.}
  tccAddLibrary: proc(s: TccState; l: cstring): cint {.cdecl.}
  tccSetLibPath: proc(s: TccState; p: cstring) {.cdecl.}
  tccOutputFile: proc(s: TccState; f: cstring): cint {.cdecl.}
  tccSetErrorFunc: proc(s: TccState; opaque: pointer;
                        f: proc(o: pointer; msg: cstring) {.cdecl.}) {.cdecl.}
  gTcc: LibHandle
  gTccDir: string            ## tcc's own lib dir (libtcc1.a, include/)

const tccLibName = when defined(windows): "libtcc.dll"
                   elif defined(macosx): "libtcc.dylib"
                   else: "libtcc.so"

proc tccCandidates(): seq[string] =
  ## $WKB_LIBTCC, beside the editor, then the usual library folders.
  if getEnv("WKB_LIBTCC").len > 0: result.add getEnv("WKB_LIBTCC")
  let app = getAppDir()
  result.add [app / tccLibName, app / "tcc" / tccLibName,
              getHomeDir() / ".local" / "lib" / tccLibName,
              "/usr/local/lib" / tccLibName, "/usr/lib64" / tccLibName,
              "/usr/lib" / tccLibName, "/opt/homebrew/lib" / tccLibName]

proc tccRuntimeDir(libDir: string): string =
  ## tcc's own runtime (libtcc1.a, include/): beside the library, else where
  ## distributions put it.
  for d in [libDir / "tcc", libDir, "/usr/local/lib/tcc", "/usr/lib/tcc",
            "/usr/lib/x86_64-linux-gnu/tcc", "/usr/lib64/tcc"]:
    if fileExists(d / "libtcc1.a"): return d
  libDir

proc sym[T](h: LibHandle; v: var T; name: string): bool =
  ## (top level, not nested in bindTcc: Nim 2.2 cannot bind a nested generic's
  ## captured `h`)
  v = cast[T](h.symAddr(name))
  v != nil

proc bindTcc(h: LibHandle): bool =
  ## Resolve every libtcc entry point used here; false if any is missing.
  h.sym(tccNew, "tcc_new") and h.sym(tccDelete, "tcc_delete") and
    h.sym(tccSetOptions, "tcc_set_options") and
    h.sym(tccAddIncludePath, "tcc_add_include_path") and
    h.sym(tccAddFile, "tcc_add_file") and h.sym(tccSetOutputType, "tcc_set_output_type") and
    h.sym(tccAddLibrary, "tcc_add_library") and h.sym(tccSetLibPath, "tcc_set_lib_path") and
    h.sym(tccOutputFile, "tcc_output_file") and h.sym(tccSetErrorFunc, "tcc_set_error_func")

proc tryTcc(path: string): bool =
  ## Load libtcc from `path` (a bare name: the system loader's search).
  if path == tccLibName or fileExists(path):
    let h = loadLib(path)
    if h != nil:
      if bindTcc(h):
        gTcc = h
        gTccDir = tccRuntimeDir(if path == tccLibName: "/usr/lib" else: path.parentDir)
        result = true
      else:
        unloadLib(h)

proc loadTcc*(): bool =
  ## Find and load libtcc once; true when it is usable. Colocated or known
  ## paths first, then the system loader's own search (a distribution's
  ## multiarch folder, ldconfig).
  result = gTcc != nil
  for path in tccCandidates() & @[tccLibName]:
    if not result: result = tryTcc(path)

var gTccErrors: seq[string]
proc onTccError(o: pointer; msg: cstring) {.cdecl.} = gTccErrors.add $msg

proc isSharedObject(path: string): bool =
  ## Linux: the file is an ELF shared object (e_type == ET_DYN). Elsewhere the
  ## loader is the check.
  when defined(linux):
    try:
      let head = readFile(path)
      head.len > 17 and head[0 .. 3] == "\x7FELF" and head[16] == '\x03' and head[17] == '\x00'
    except IOError: false
  else: fileExists(path)

proc tccFailed(what: string) {.noreturn.} =
  raise newException(ToolError,
    "tcc: " & (if gTccErrors.len > 0: gTccErrors[0] else: what))

proc linkWithTcc(nimcache, outLib: string; dllType: cint = 4) =
  ## Compile every C file the compile listed (its .json build file) into a
  ## shared library. libtcc renumbered its output types (0.9.28: DLL 4;
  ## 0.9.27: DLL 3): a result that is not a shared object is rebuilt with the
  ## older number.
  var buildJson: JsonNode
  for f in walkFiles(nimcache / "*.json"): buildJson = parseFile(f)
  if buildJson == nil: raise newException(ToolError, "no build file in " & nimcache)
  gTccErrors = @[]
  let s = tccNew()
  defer: tccDelete(s)
  tccSetErrorFunc(s, nil, onTccError)
  tccSetLibPath(s, gTccDir)
  tccSetOptions(s, "-w -fPIC")
  discard tccAddIncludePath(s, stdlibDir())
  discard tccSetOutputType(s, dllType)
  for c in buildJson["compile"]:
    if tccAddFile(s, c[0].getStr) != 0: tccFailed("cannot compile " & c[0].getStr)
  when not defined(windows):
    for l in ["m", "dl"]: discard tccAddLibrary(s, l)
  if tccOutputFile(s, outLib) != 0: tccFailed("cannot write " & outLib)
  if not isSharedObject(outLib):
    if dllType == 4: linkWithTcc(nimcache, outLib, 3)
    else: tccFailed(outLib & " is not a shared library (unknown libtcc version)")

# -- Nim -> C, in this process ------------------------------------------------------------
var gArgs: string          ## the "command line" of the in-process compile

proc processCmdLine(pass: TCmdLinePass, cmd: string; config: ConfigRef) =
  var p = parseopt.initOptParser(gArgs)
  var argsCount = 0
  config.commandLine.setLen 0
  while true:
    parseopt.next(p)
    case p.kind
    of cmdEnd: break
    of cmdLongOption, cmdShortOption: processSwitch(pass, p, config)
    of cmdArgument:
      if processArgument(pass, p, argsCount, config): break

proc compileToC(args: string) =
  ## `nim <args>`, in-process; raises NimCompileError with the first error.
  gArgs = args
  var errors: seq[string]
  let cache = newIdentCache()
  let conf = newConfigRef()
  conf.writelnHook = proc(msg: string) =
    # Speculative checks (`compiles(...)`) fail with output silenced: those
    # errors are meant to be quiet and do not fail the compile.
    if "Error:" in msg and conf.m.errorOutputs != {}: errors.add msg.strip
  let self = NimProg(supportsStdinFile: false, processCmdLine: processCmdLine)
  self.initDefinesProg(conf, "nim_compiler")
  self.processCmdLineAndProjectPath(conf)
  let graph = newModuleGraph(cache, conf)
  if not self.loadConfigsAndProcessCmdLine(cache, conf, graph):
    raise newException(ToolError, "nim: bad options")
  if conf.selectedGC == gcUnselected: initOrcDefines(conf)
  mainCommand(graph)
  if conf.errorCounter > 0:
    raise newException(NimCompileError,
      if errors.len > 0: errors[0] else: "nim: compile failed")

proc buildLibrary(project, target, nimcache: string; paths: seq[string] = @[]) =
  ## project.nim -> target (a shared library), with no external tools.
  ## Raises NimCompileError (the program) or ToolError (libtcc).
  if not loadTcc(): raise newException(ToolError, "tcc: libtcc not found (" & tccLibName & ")")
  var args = "c --compileOnly --app:lib --noMain --threads:off -d:release " &
    "--hints:off --warnings:off --cc:tcc --lib:" & stdlibDir().quoteShell &
    " --nimcache:" & nimcache.quoteShell
  for p in paths: args.add " --path:" & p.quoteShell
  args.add " " & project.quoteShell
  removeDir(nimcache)                     # a stale build file would be linked too
  compileToC(args)
  linkWithTcc(nimcache, target)

proc runConfigBuild*(params: seq[string]): int =
  ## `wkbenchless config-build <project.nim> <target> <nimcache> [path...]`:
  ## the process boundary. Exit 0 with the library written; 1 with the
  ## program's first error; toolFailureExit when libtcc failed.
  when declared(registerNifAstTags): registerNifAstTags()
  if params.len < 3:
    stderr.writeLine "usage: config-build <project.nim> <target> <nimcache> [path...]"
    return 2
  try:
    buildLibrary(params[0], params[1], params[2], params[3 .. ^1])
    0
  except ToolError as e:
    stderr.writeLine "Error: " & e.msg
    toolFailureExit
  except CatchableError as e:
    stderr.writeLine "Error: " & e.msg
    1
