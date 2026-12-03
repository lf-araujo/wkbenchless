## test_nativeconfig -- config.nim compiled to a cached library and loaded:
##   * a config.nims is migrated to config.nim; the startup compile runs in the
##     background and its bindings, commands and settings take effect;
##   * a command that raises reports in the status bar instead of crashing;
##   * a second start loads the cached library without compiling;
##   * a config that does not compile, one that crashes while it loads (caught
##     by the trial load in a child process), and one with an unknown setting
##     each leave the previous config active.
## Runs with the editor's own compiler + libtcc when both are available, and
## again through the system `nim` (WKB_NIM); skips a builder that is missing.
##   nim c -r --hints:off src/test_nativeconfig.nim
import std/[os, strutils, tables, times]
import wkbcore, wkbconfigshared, wkbnativeconfig
when defined(wkbNimc): import wkbnimc

if paramCount() >= 2 and paramStr(1) == "config-check":   # the trial-load child
  quit(runConfigCheck(paramStr(2), if paramCount() >= 3: paramStr(3) else: ""))
when defined(wkbNimc):
  if paramCount() >= 1 and paramStr(1) == "config-build":  # the builder child
    quit(runConfigBuild(commandLineParams()[1 .. ^1]))

proc execShellCmdEx(cmd: string): int = execShellCmd(cmd)
when defined(wkbNimc):
  if paramCount() >= 2 and paramStr(1) == "probe-fallback":
    putEnv("WKB_LIBTCC", paramStr(2) / (when defined(windows): "libtcc.dll"
                                        elif defined(macosx): "libtcc.dylib" else: "libtcc.so"))
    let root = paramStr(2) / "env"
    putEnv("XDG_CONFIG_HOME", root / "config"); putEnv("XDG_CACHE_HOME", root / "cache")
    gCheckExe = getAppFilename()
    createDir(getConfigDir() / "wkbenchless")
    writeFile(getConfigDir() / "wkbenchless" / "config.nim",
              "import wkbhost\nbindkey(\"C-c v\", \"palette\")\n")
    doAssert loadTcc(), "the broken copy still loads as a library"
    registerBuiltins(); captureBaseline()
    var a = App()
    let r = reloadNativeConfig(a)
    doAssert r.startsWith("config loaded"), "expected the nim fallback to load it: " & r
    doAssert gKeymap.getOrDefault("C-c v") == "palette"
    quit(0)

let builder = if getEnv("WKB_NIM").len > 0: "system nim (" & getEnv("WKB_NIM") & ")"
              else: "built-in compiler + libtcc"
when defined(wkbNimc):
  if getEnv("WKB_NIM").len == 0 and not loadTcc():
    echo "test_nativeconfig: no libtcc -- built-in builder skipped"; quit(0)
else:
  if getEnv("WKB_NIM").len == 0:
    echo "test_nativeconfig: no built-in compiler in this build -- skipped"; quit(0)
if not nativeConfigAvailable():
  echo "test_nativeconfig: no builder -- skipped"
  quit(0)
echo "builder: ", builder

let root = getTempDir() / ("wkb_test_nativeconfig" & (if getEnv("WKB_NIM").len > 0: "_nim" else: ""))
removeDir(root)
putEnv("XDG_CONFIG_HOME", root / "config")
putEnv("XDG_CACHE_HOME", root / "cache")
when defined(windows):
  putEnv("APPDATA", root / "config"); putEnv("LOCALAPPDATA", root / "cache")
delEnv("WKB_CONFIG")
gCheckExe = getAppFilename()
let cfgDir = getConfigDir() / "wkbenchless"
createDir(cfgDir)

writeFile(cfgDir / "config.nims", """
import wkbhost
import std/strutils          # free in a compiled config
bindkey("C-c z", "hello")
proc hello*() =
  ## Greets the world, loudly.
  status("hello " & "world".toUpperAscii)
defcommand("hello", "Say hello", "hello")
proc boom() = raise newException(ValueError, "boom!")
defcommand("boom", "Raise", boom)
setOpt("gLatexDpi", 222)
addExecPath("/opt/wkb-test-bin")
""")

var app = App()
proc waitCompile() =
  let t0 = epochTime()
  while configPending() and epochTime() - t0 < 300:
    discard nativeConfigTick(app)
    os.sleep(50)
  doAssert not configPending(), "the startup compile did not finish"

nativeConfigStartup(app)
doAssert fileExists(cfgDir / "config.nim") and fileExists(cfgDir / "config.nims.bak"),
  "config.nims migrated"
doAssert configPending(), "first start compiles in the background"
waitCompile()
doAssert "loaded" in app.msg, app.msg
doAssert gKeymap.getOrDefault("C-c z") == "hello"
doAssert gCommands.hasKey("hello") and gCommands.hasKey("boom")
# a config command's help: its proc's ## comment, from "config"
doAssert gCommands["hello"].doc == "Greets the world, loudly.", gCommands["hello"].doc
doAssert gCommands["hello"].source == "config"
doAssert gLatexDpi == 222
doAssert "/opt/wkb-test-bin" in gExtraPaths
gCommands["hello"].run(app)
doAssert app.msg == "hello WORLD", app.msg
gCommands["boom"].run(app)
doAssert app.msg == "config: boom!", app.msg
echo "compile + load + commands ok"

# -- an unchanged config is not re-run (NimMain runs once per library) -------------
doAssert reloadNativeConfig(app) == "config unchanged -- nothing to reload"
echo "unchanged reload ok"


# -- broken configs leave the previous one active ----------------------------------
proc tryConfig(src: string): string =
  writeFile(cfgDir / "config.nim", src)
  reloadNativeConfig(app)

var r = tryConfig("import wkbhost\nbindkey(\"C-c y\", \n")
doAssert r.startsWith("config error, previous config kept"), r
r = tryConfig("import wkbhost\nbindkey(\"C-c y\", \"x\")\nraise newException(IOError, \"at load\")\n")
doAssert r.startsWith("config error, previous config kept") and "failed while loading" in r, r
r = tryConfig("import wkbhost\nsetOpt(\"gNoSuchThing\", 1)\n")
doAssert r.startsWith("config error, previous config kept") and "gNoSuchThing" in r, r
doAssert gKeymap.getOrDefault("C-c z") == "hello" and not gKeymap.hasKey("C-c y"),
  "previous config still active"
echo "broken configs rejected ok"

# -- a good edit replaces the previous config: removed lines go away ------------------
r = tryConfig("import wkbhost\nbindkey(\"C-c y\", \"palette\")\n")
doAssert r.startsWith("config loaded"), r
doAssert gKeymap.getOrDefault("C-c y") == "palette"
doAssert not gKeymap.hasKey("C-c z") and not gCommands.hasKey("hello"), "old config gone"
doAssert gLatexDpi != 222
echo "replace ok"

# -- a reload asked for by a config command waits until the command returns --------
# (regression: it unloaded the library whose code was still running -- SIGSEGV)
registerBuiltins()               # reload-config itself, as in the editor
captureBaseline()
gConfigReload = reloadNativeConfig
r = tryConfig("""
import wkbhost, std/os
let cfgFile = getEnv("XDG_CONFIG_HOME") & "/wkbenchless/config.nim"
proc apply*() =
  writeFile(cfgFile, readFile(cfgFile) & "\n# edited\n")   # a changed config
  runCommand("reload-config")
  status("still running in the old library")
defcommand("apply", "Apply", "apply")
""")
doAssert r.startsWith("config loaded"), r
gCommands["apply"].run(app)
doAssert app.msg == "still running in the old library", app.msg
doAssert nativeConfigTick(app), "the deferred reload runs once the command returned"
doAssert app.msg.startsWith("config loaded"), app.msg
echo "reload from a config command ok"

# -- the trial load sees the real environment ---------------------------------------
# (regression: it answered envVar with "", so this passed the trial and the real
# load raised in the editor's own process)
putEnv("WKB_TEST_FLAG", "on")
r = tryConfig("import wkbhost\nif envVar(\"WKB_TEST_FLAG\") == \"on\": raise newException(ValueError, \"real env\")\n")
doAssert r.startsWith("config error, previous config kept") and "real env" in r, r
echo "trial load with the real environment ok"

block cache_not_writable:
  # (regression: an IOError/OSError writing the cache escaped and crashed the
  # editor at startup) -- now reported in the status bar
  let api = getCacheDir() / "wkbenchless" / "config-native" / "api"
  removeDir(api)
  createDir(api.parentDir)
  setFilePermissions(api.parentDir, {fpUserRead, fpUserExec})
  r = tryConfig("import wkbhost\nbindkey(\"C-c w\", \"palette\")\n")
  setFilePermissions(api.parentDir, {fpUserRead, fpUserWrite, fpUserExec})
  doAssert r.startsWith("config:") and "ermission" in r, r
  echo "unwritable cache reported ok"

when defined(wkbNimc):
  block libtcc_fails_falls_back_to_nim:
    # libtcc without its runtime (libtcc1.a) cannot link: not the config's
    # fault, so the build is retried with the system nim
    if getEnv("WKB_NIM").len == 0 and findExe("nim").len > 0:
      let fake = root / "faketcc"
      createDir(fake)
      for f in ["libtcc.so", "libtcc.dylib", "libtcc.dll"]:
        for dir in [getHomeDir() / ".local" / "lib", "/usr/local/lib", "/usr/lib"]:
          if fileExists(dir / f) and not fileExists(fake / f): copyFile(dir / f, fake / f)
      let probe = execShellCmdEx(quoteShell(getAppFilename()) & " probe-fallback " & quoteShell(fake))
      doAssert probe == 0, "fallback probe failed"
      echo "libtcc failure falls back to nim ok"

removeDir(root)
echo "ALL OK (", builder, ")"
if getEnv("WKB_NIM").len == 0 and findExe("nim").len > 0:   # the system-nim path too
  putEnv("WKB_NIM", findExe("nim"))
  let code = execShellCmd(quoteShell(getAppFilename()))
  quit(code)
