## The user config, compiled: ~/.config/wkbenchless/config.nim, built with the
## system's `nim` into a shared library that the editor loads.
##
## The config is compiled only when it (or anything beside it, or this editor
## build) changes; the library is cached under the cache dir, keyed on all of
## that, so a start just loads it -- milliseconds, however much the config
## imports. A change is compiled in the background at startup, or at once by
## M-x reload-config (C-c r); sessions keep running either way.
##
## The config compiles against src/wkbhost_native.nim (written as wkbhost.nim
## beside the cache): the same API as the interpreted config.nims, which stays
## the fallback where no `nim` is installed (wkbvmconfig). Only C values cross
## between the library and the editor (see HostApi).
##
## Safety: a config that fails to compile changes nothing. A new library is
## first loaded in a child process (`wkbenchless config-check <lib>`), so one
## that crashes while it runs is reported instead of taking the editor down.
## Loading is the transaction in wkbconfigshared: its requests are queued and
## committed on top of the restored baseline only when the load succeeds.

import wkbcore
import wkbconfigshared
import wkbpkg               # addChannel
import std/[os, osproc, strutils, hashes, dynlib, times, tables, streams]
when defined(wkbNimc): import wkbnimc   # the compiler + libtcc, in the editor

const
  apiSrc = staticRead("wkbhost_native.nim")
  docSrc = staticRead("wkbdoc.nim")      ## the config's defcommand reads ## docs with it
const libExt = when defined(windows): ".dll" elif defined(macosx): ".dylib" else: ".so"

type
  HostApi = object
    ## The order and types must match HostApi in wkbhost_native.nim.
    bindkey: proc(chord, command: cstring) {.cdecl.}
    unbindkey: proc(chord: cstring) {.cdecl.}
    defcommand: proc(name, label, doc: cstring; id: cint) {.cdecl.}
    addHook: proc(event: cstring; id: cint) {.cdecl.}
    defineRemoteMethod: proc(name, loginCmd: cstring) {.cdecl.}
    addExecPath: proc(dir: cstring) {.cdecl.}
    setReadingMargin: proc(ext: cstring; px: cint) {.cdecl.}
    addCorpusRoot: proc(dir: cstring) {.cdecl.}
    applyTheme: proc(name: cstring) {.cdecl.}
    addChannel: proc(url: cstring) {.cdecl.}
    setStringOpt: proc(name, value: cstring) {.cdecl.}
    setIntOpt: proc(name: cstring; value: int64) {.cdecl.}
    setBoolOpt: proc(name: cstring; value: cint) {.cdecl.}
    status: proc(msg: cstring) {.cdecl.}
    insertText: proc(text: cstring) {.cdecl.}
    runCommand: proc(name: cstring) {.cdecl.}
    currentFile: proc(): cstring {.cdecl.}
    envVar: proc(name: cstring): cstring {.cdecl.}
    formatNow: proc(format: cstring): cstring {.cdecl.}
  SetApiFn = proc(p: pointer) {.cdecl.}
  MainFn = proc() {.cdecl.}
  CallFn = proc(id: cint): cstring {.cdecl.}

type
  Loader = object
    ## The loader's state. A module variable, not a parameter: the C table
    ## gives the h* callbacks no context pointer, so they reach it from here.
    lib: LibHandle              ## the library now active (nil = none)
    libPath: string             ## the file it was loaded from
    loadingCall: CallFn         ## wkbConfigCall of the library being loaded
    loadErrors: seq[string]     ## unknown settings etc. found while loading
    ret: string                 ## storage for strings handed to the library
    compile: Process            ## a background compile, if one is running
    compileTarget: string       ## the library that compile produces
    pending: bool               ## a startup compile has not finished yet
    busy: int                   ## >0 while library code runs or a load commits
    reloadWanted: bool          ## a reload asked for while busy: run it after

var
  gCheckExe* = ""               ## the binary that runs config-check/-build (default: this one)
  loader: Loader

proc configPending*(): bool = loader.pending
  ## A startup compile has not finished yet (startup hooks wait for it).

# -- where things are ----------------------------------------------------------
proc configFile(): string = userConfigFile()

proc cacheRoot(): string = getCacheDir() / "wkbenchless" / "config-native"

proc nimExe(): string =
  result = getEnv("WKB_NIM")
  if result.len == 0: result = findExe("nim")

proc toolExitCode(): int =
  ## The builder's exit code for "libtcc failed" (wkbnimc.toolFailureExit).
  when defined(wkbNimc): toolFailureExit else: -1

proc builtIn(): bool =
  ## The editor compiles the config itself: its embedded compiler + libtcc.
  when defined(wkbNimc): getEnv("WKB_NIM").len == 0 and loadTcc() else: false

proc nativeConfigAvailable*(): bool = builtIn() or nimExe().len > 0

proc libKey(): string =
  ## Everything the library depends on: the config and its sibling .nim files,
  ## the API, this editor build and the Nim that compiles it.
  var h: Hash = hash(apiSrc) !& hash(docSrc) !& hash(CompileDate & CompileTime & NimVersion)
  let dir = configFile().parentDir
  if dirExists(dir):
    for f in walkFiles(dir / "*.nim"):
      h = h !& hash(f.extractFilename) !& hash(try: readFile(f) except IOError: "")
  h = h !& hash(getEnv("WKB_NIM")) !& hash(builtIn())
  toHex(!$h, 16)

proc libPathFor(key: string): string = cacheRoot() / ("config-" & key & libExt)

func firstError(log: string): string =
  for line in log.splitLines:
    if "Error:" in line: return line.strip
  for line in log.splitLines:
    if line.strip.len > 0: return line.strip

proc compileCommand(target: string; forceNim = false): (string, seq[string]) =
  ## The builder process and its arguments: the editor itself (its compiler +
  ## libtcc, `config-build`) when it can, else the system's `nim`.
  createDir(cacheRoot() / "api")
  for (file, src) in [("wkbhost.nim", apiSrc), ("wkbdoc.nim", docSrc)]:
    if not fileExists(cacheRoot() / "api" / file) or readFile(cacheRoot() / "api" / file) != src:
      writeFile(cacheRoot() / "api" / file, src)
  if builtIn() and not forceNim:
    let exe = if gCheckExe.len > 0: gCheckExe else: getAppFilename()
    (exe, @["config-build", configFile(), target, cacheRoot() / "nimcache-tcc",
            cacheRoot() / "api", configFile().parentDir])
  else:
    (nimExe(), @["c", "--app:lib", "--noMain", "-d:release", "--hints:off",
      "--warnings:off", "--nimcache:" & cacheRoot() / "nimcache",
      "--path:" & cacheRoot() / "api", "-o:" & target, configFile()])

# -- the host side of the API -----------------------------------------------------
func s(c: cstring): string = (if c == nil: "" else: $c)

proc callNative(a: var App; call: CallFn; id: cint) =
  let outer = gLiveApp
  gLiveApp = addr a
  inc loader.busy                      # its library must not be unloaded under it
  defer:
    gLiveApp = outer
    dec loader.busy
  let err = call(id)
  if err != nil: a.msg = "config: " & $err

proc hBindkey(chord, command: cstring) {.cdecl.} =
  let c = s(chord); let m = s(command)
  whenLoaded(proc(x: var App) = bindkey(c, m))
proc hUnbindkey(chord: cstring) {.cdecl.} =
  let c = s(chord)
  whenLoaded(proc(x: var App) = gKeymap.del(c))
proc hDefcommand(name, label, doc: cstring; id: cint) {.cdecl.} =
  let n = s(name); let l = s(label); let d = s(doc); let call = loader.loadingCall
  whenLoaded(proc(x: var App) =
    let saved = gCommandSource
    gCommandSource = "config"
    registerCommand(n, l, proc(z: var App) = callNative(z, call, id), d)
    gCommandSource = saved)
proc hAddHook(event: cstring; id: cint) {.cdecl.} =
  let e = s(event); let call = loader.loadingCall
  whenLoaded(proc(x: var App) =
    addHook(e, proc(z: var App) = callNative(z, call, id)))
proc hRemote(name, loginCmd: cstring) {.cdecl.} =
  let n = s(name); let c = s(loginCmd)
  whenLoaded(proc(x: var App) = defineRemoteMethod(n, c))
proc hExecPath(dir: cstring) {.cdecl.} =
  let d = s(dir)
  whenLoaded(proc(x: var App) = addExecPath(d))
proc hMargin(ext: cstring; px: cint) {.cdecl.} =
  let e = s(ext); let p = int(px)
  whenLoaded(proc(x: var App) = setReadingMargin(e, p))
proc hCorpus(dir: cstring) {.cdecl.} =
  let d = s(dir)
  whenLoaded(proc(x: var App) = gCorpusRoots.add d)
proc hTheme(name: cstring) {.cdecl.} =
  let n = s(name)
  whenLoaded(proc(x: var App) = applyThemeByName(x, n))
proc hChannel(url: cstring) {.cdecl.} =
  let u = s(url)
  whenLoaded(proc(x: var App) = addChannel(u))

proc trialSet[T](setter: proc(name: string; value: T): bool {.nimcall.}; name: string; value: T) =
  ## Reject an unknown setting now (it fails the load), apply it on commit.
  let saved = (gTerminalDir, gZoteroDir, gAgendaDir, gAgendaExclude, gRemoteLaunchTimeout, gLatexDpi, gBufferTabs)
  let undo = optionSaver(name)
  if not setter(name, value): loader.loadErrors.add "setOpt: unknown setting " & name
  (gTerminalDir, gZoteroDir, gAgendaDir, gAgendaExclude, gRemoteLaunchTimeout, gLatexDpi, gBufferTabs) = saved
  if undo != nil: undo()
  whenLoaded(proc(x: var App) = discard setter(name, value))

proc hStrOpt(name, value: cstring) {.cdecl.} = trialSet(setStringOption, s(name), s(value))
proc hIntOpt(name: cstring; value: int64) {.cdecl.} = trialSet(setIntOption, s(name), int(value))
proc hBoolOpt(name: cstring; value: cint) {.cdecl.} = trialSet(setBoolOption, s(name), value != 0)
proc hStatus(msg: cstring) {.cdecl.} =
  let m = s(msg)
  whenLoaded(proc(x: var App) = x.msg = m)
proc hInsert(text: cstring) {.cdecl.} =
  let t = s(text)
  whenLoaded(proc(x: var App) = x.ed.insertText(t))
proc hRun(name: cstring) {.cdecl.} =
  let n = s(name)
  whenLoaded(proc(x: var App) =
    if gCommands.hasKey(n): gCommands[n].run(x)
    else: x.msg = "config: no command named " & n)
proc hFile(): cstring {.cdecl.} =
  loader.ret = (if gLiveApp != nil: gLiveApp[].filePath else: "")
  loader.ret.cstring
proc hEnv(name: cstring): cstring {.cdecl.} =
  loader.ret = getEnv(s(name)); loader.ret.cstring
proc hNow(format: cstring): cstring {.cdecl.} =
  loader.ret = (try: now().format(s(format)) except CatchableError: ""); loader.ret.cstring

var gApi = HostApi(bindkey: hBindkey, unbindkey: hUnbindkey, defcommand: hDefcommand,
  addHook: hAddHook, defineRemoteMethod: hRemote, addExecPath: hExecPath,
  setReadingMargin: hMargin, addCorpusRoot: hCorpus, applyTheme: hTheme,
  addChannel: hChannel, setStringOpt: hStrOpt, setIntOpt: hIntOpt,
  setBoolOpt: hBoolOpt, status: hStatus, insertText: hInsert, runCommand: hRun,
  currentFile: hFile, envVar: hEnv, formatNow: hNow)

# -- the trial load, in a child process ---------------------------------------------
proc nop1(a: cstring) {.cdecl.} = discard
proc nop2(a, b: cstring) {.cdecl.} = discard
proc nopId(a: cstring; id: cint) {.cdecl.} = discard
proc nopDef(a, b, c: cstring; id: cint) {.cdecl.} = discard
proc nopInt(a: cstring; v: int64) {.cdecl.} = discard
proc nopCint(a: cstring; v: cint) {.cdecl.} = discard
var gCheckFile = ""             ## the current file, as the real load will see it
proc checkFile(): cstring {.cdecl.} = gCheckFile.cstring

proc runConfigCheck*(lib: string; currentFile = ""): int =
  ## `wkbenchless config-check <lib> [file]`: run the library's top-level code
  ## against an API that changes nothing but answers like the real one (the
  ## environment, the time, the current file), so code that branches on those
  ## takes the same path it will in the editor. Exit 0 = it loads; a crash
  ## fails only this process.
  gCheckFile = currentFile
  var dummy = HostApi(bindkey: nop2, unbindkey: nop1, defcommand: nopDef, addHook: nopId,
    defineRemoteMethod: nop2, addExecPath: nop1, setReadingMargin: nopCint,
    addCorpusRoot: nop1, applyTheme: nop1, addChannel: nop1, setStringOpt: nop2,
    setIntOpt: nopInt, setBoolOpt: nopCint, status: nop1, insertText: nop1,
    runCommand: nop1, currentFile: checkFile, envVar: hEnv, formatNow: hNow)
  let h = loadLib(lib)
  if h == nil: return 2
  let setApi = cast[SetApiFn](h.symAddr("wkbConfigSetApi"))
  let main = cast[MainFn](h.symAddr("NimMain"))
  if setApi == nil or main == nil: return 3
  setApi(addr dummy)
  main()
  0


type ConfigError = object of CatchableError
  ## The config is at fault: it does not compile or fails while loading. The
  ## previous config stays active and the message says why.

proc trialLoad(lib: string) =
  ## Load the library in a child process first: raises ConfigError when it
  ## fails or never finishes there. The child sees this process's environment
  ## and current file.
  let exe = if gCheckExe.len > 0: gCheckExe else: getAppFilename()
  let file = if gLiveApp != nil: gLiveApp[].filePath else: ""
  let p = startProcess(exe, args = ["config-check", lib, file],
                       options = {poStdErrToStdOut, poUsePath})
  try:
    var waited = 0
    while p.running and waited < 15000:
      os.sleep(20); waited += 20
    if p.running:
      p.kill()
      raise newException(ConfigError, "the config did not finish loading (does it loop?)")
    let code = p.peekExitCode
    if code != 0:
      let outp = p.outputStream.readAll
      raise newException(ConfigError, "the config failed while loading: " &
        (if outp.strip.len > 0: firstError(outp) else: "exit code " & $code))
  finally:
    p.close()

# -- load / commit ---------------------------------------------------------------------
proc loadLibrary(app: var App; lib: string; atStartup: bool): bool =
  ## Trial-load in a child every time -- a config that loaded before can fail
  ## with another file open or another environment -- then load and commit.
  ## False when `lib` is already the active library (NimMain runs once per
  ## library); raises ConfigError when the config is at fault.
  if lib == loader.libPath and loader.lib != nil: return false
  trialLoad(lib)
  let h = loadLib(lib)
  if h == nil: raise newException(ConfigError, "cannot load " & lib)
  let setApi = cast[SetApiFn](h.symAddr("wkbConfigSetApi"))
  let main = cast[MainFn](h.symAddr("NimMain"))
  let call = cast[CallFn](h.symAddr("wkbConfigCall"))
  if setApi == nil or main == nil or call == nil:
    unloadLib(h)
    raise newException(ConfigError, lib & " is not a config library")
  gOps = @[]
  loader.loadErrors = @[]
  loader.loadingCall = call
  gLoading = true
  inc loader.busy
  try:
    setApi(addr gApi)
    main()
  finally:
    gLoading = false
    dec loader.busy
  if loader.loadErrors.len > 0:
    gOps = @[]
    unloadLib(h)
    raise newException(ConfigError, loader.loadErrors[0])
  let ops = gOps
  gOps = @[]
  restoreBaseline()
  let previous = loader.lib
  loader.lib = h
  loader.libPath = lib
  for op in ops: op(app)
  if previous != nil: unloadLib(previous)
  if not atStartup: applyNewExecPaths()
  for f in walkFiles(cacheRoot() / ("config-*" & libExt)):   # older builds
    if f != lib:
      try: removeFile(f) except OSError: discard              # best effort
  true

proc compileNow(target: string; forceNim = false) =
  ## Compile synchronously; raises ConfigError with the first error. A build
  ## that libtcc fails (not the config) is retried with the system `nim`.
  let (exe, args) = compileCommand(target, forceNim)
  let p = startProcess(exe, workingDir = configFile().parentDir,
                       args = args, options = {poStdErrToStdOut})
  var outp: string
  var code: int
  try:
    outp = p.outputStream.readAll
    code = p.waitForExit()
  finally:
    p.close()
  if code == 0 and fileExists(target): return
  if not forceNim and builtIn() and code == toolExitCode() and nimExe().len > 0:
    compileNow(target, forceNim = true)
  else:
    let e = firstError(outp)
    raise newException(ConfigError, if e.len > 0: e else: "the build failed (exit " & $code & ")")

template boundary(body: untyped): string =
  ## Where the loader meets the editor: every failure becomes the status
  ## message, so neither a broken config nor a full disk takes the editor down.
  try:
    body
  except ConfigError as e:
    "config error, previous config kept: " & e.msg
  except CatchableError as e:
    "config: " & e.msg

proc reloadNativeConfig*(app: var App): string =
  ## M-x reload-config: compile if needed, then load. Sessions keep running.
  ## Asked for from config code (a command that reloads), it waits until that
  ## code has returned: its library must not be unloaded while it runs.
  if loader.busy > 0:
    loader.reloadWanted = true
    return "config: reloading when this command finishes"
  if not fileExists(configFile()):
    return "no config at " & configFile() & " -- M-x edit-config creates it"
  if not nativeConfigAvailable():
    return "reload-config: cannot compile " & configFile() & " (no libtcc, no `nim`)"
  boundary:
    let target = libPathFor(libKey())
    if not fileExists(target): compileNow(target)
    if loadLibrary(app, target, atStartup = false): "config loaded from " & configFile()
    else: "config unchanged -- nothing to reload"

proc nativeConfigStartup*(app: var App) =
  ## Called once after the first frame: load the cached library, or start a
  ## background compile that nativeConfigTick picks up.
  captureBaseline()
  gConfigReload = reloadNativeConfig
  if migrateConfigNims():
    app.msg = "config.nims is now config.nim (the old file is config.nims.bak)"
  if not seedConfig(): return
  let outcome = boundary:
    let target = libPathFor(libKey())
    if fileExists(target):
      discard loadLibrary(app, target, atStartup = true)
      ""
    else:
      let (exe, args) = compileCommand(target)
      loader.compile = startProcess(exe, workingDir = configFile().parentDir,
                              args = args, options = {poStdErrToStdOut})
      loader.compileTarget = target
      loader.pending = true
      "compiling config.nim ..."
  if outcome.len > 0: app.msg = outcome

proc nativeConfigTick*(app: var App): bool =
  ## Run a reload that config code asked for, and poll the startup compile;
  ## load the library when it is done. True when something changed (redraw).
  if loader.reloadWanted and loader.busy == 0:
    loader.reloadWanted = false
    app.msg = reloadNativeConfig(app)
    return true
  if loader.compile == nil or loader.compile.running: return false
  let p = loader.compile
  loader.compile = nil
  loader.pending = false
  app.msg = boundary:
    var outp: string
    var code: int
    try:
      code = p.peekExitCode
      outp = p.outputStream.readAll
    finally:
      p.close()
    if code == toolExitCode() and nimExe().len > 0:
      compileNow(loader.compileTarget, forceNim = true)     # libtcc failed, not the config
    elif code != 0 or not fileExists(loader.compileTarget):
      let e = firstError(outp)
      raise newException(ConfigError, if e.len > 0: e else: "the build failed (exit " & $code & ")")
    discard loadLibrary(app, loader.compileTarget, atStartup = false)
    "config compiled and loaded"
  true
