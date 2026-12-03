## Extension loader.
##
## Extensions are discovered at COMPILE time and run right after the user
## config, so M-x rebuild compiles in any new, changed or removed one. Each
## defines
##   proc extend*(app: var App)
## and shares wkbcore's whole API -- it can `defcommand`, `bindkey`, `addHook`,
## `registerRepl`, `registerTheme`, spawn sessions, drive an LSP, etc.
##
## Two kinds live in an extensions directory:
##   * a package: a folder (usually a git clone) with an entry module and an
##     optional package.json declaring its name and the packages it requires
##     (see wkbpkgmeta.nim). Packages load in dependency order.
##   * a loose `name.nim` file: a quick personal extension, loaded after the
##     packages.
## Names starting with `_` or `.` are skipped, so renaming a package folder
## to `_name` disables it.
##
## The one directory scanned is the user's ~/.config/wkbenchless/extensions
## (XDG_CONFIG_HOME, or %APPDATA% on Windows; WKB_EXTENSIONS_DIR overrides it).
## The editor bundles no extensions: they are packages (see wkbpkg.nim), and a
## working copy is developed in place by symlinking it into that directory.
## wkbbuild.nims puts each package folder (and its src/) on the module path,
## so packages import each other and their own modules by name.

import wkbcore
export wkbcore
import std/[macros, os, strutils]
import wkbpkgmeta

proc userExtensionsDir(): string {.compileTime.} =
  if getEnv("WKB_EXTENSIONS_DIR").len > 0: return getEnv("WKB_EXTENSIONS_DIR")
  let base =
    when defined(windows): getEnv("APPDATA")
    else: (if getEnv("XDG_CONFIG_HOME").len > 0: getEnv("XDG_CONFIG_HOME")
           else: getEnv("HOME") & "/.config")
  if base.len > 0: base & "/wkbenchless/extensions" else: ""

macro genLoadExtensions(): untyped =
  ## Emit an aliased `import` for every package entry and loose extension
  ## module, plus a `loadExtensions(app)` calling each one's `extend(app)`.
  ## Aliases (wkbpkg_N, wkbext_N) keep folder names like `wkb-collab` legal and
  ## two same-named modules apart.
  var loose: seq[(string, string)]           # (module name, file)
  var pkgs: seq[PkgMeta]
  var pkgRoot: seq[string]                   # extensions dir of pkgs[i]
  for dir in [userExtensionsDir()]:
    if dir.len == 0 or not dirExists(dir): continue
    let listing = staticExec("ls -1 " & quoteShell(dir) & " 2>/dev/null")
    for raw in listing.splitLines():
      let name = raw.strip()
      if name.len == 0 or name.startsWith("_") or name.startsWith("."): continue
      let path = dir & "/" & name
      if name.endsWith(".nim") and fileExists(path):
        let modName = name[0 ..< name.len - 4]
        var replaced = false
        for c in loose.mitems:
          if c[0] == modName: c[1] = path; replaced = true
        if not replaced: loose.add (modName, path)
      elif dirExists(path):
        let manifest =
          if fileExists(path & "/package.json"): readFile(path & "/package.json") else: ""
        var meta: PkgMeta
        try: meta = parsePkgMeta(name, manifest)
        except PkgMetaError as e: error("extensions: " & e.msg)
        if meta.kind != "native": continue   # script packages: not loaded here
        if not fileExists(path & "/" & meta.entry):
          error("extensions: package " & meta.name & " has no entry module " &
                path & "/" & meta.entry & " (set \"entry\" in package.json)")
        var replaced = false
        for i, p in pkgs:
          if p.name == meta.name: pkgs[i] = meta; pkgRoot[i] = dir; replaced = true
        if not replaced: pkgs.add meta; pkgRoot.add dir
  var ordered: seq[PkgMeta]
  try: ordered = loadOrder(pkgs)
  except PkgMetaError as e: error("extensions: " & e.msg)

  var imports = newStmtList()
  var calls = newStmtList()
  proc addModule(file, alias, source: string) =
    when defined(wkbListExtensions):         # nim c -d:wkbListExtensions ...
      hint("extension " & alias & ": " & file)
    imports.add nnkImportStmt.newTree(
      nnkImportAs.newTree(newLit(file), ident(alias)))
    # the commands it registers say where they come from (describe shows it)
    calls.add newAssignment(ident("gCommandSource"), newLit(source))
    calls.add newCall(newDotExpr(ident(alias), ident("extend")), ident("app"))
    calls.add newAssignment(ident("gCommandSource"), newLit("core"))
  for n, p in ordered:
    var root = ""
    for i, q in pkgs:
      if q.name == p.name: root = pkgRoot[i]
    addModule(root & "/" & p.dir & "/" & p.entry, "wkbpkg_" & $n, p.name)
  for n, (name, file) in loose:
    addModule(file, "wkbext_" & $n, name)
  if calls.len == 0: calls.add nnkDiscardStmt.newTree(newEmptyNode())
  result = imports
  result.add newProc(
    name = postfix(ident("loadExtensions"), "*"),
    params = @[newEmptyNode(), newIdentDefs(ident("app"), nnkVarTy.newTree(ident("App")))],
    body = calls)

genLoadExtensions()
