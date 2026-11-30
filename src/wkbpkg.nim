## Package manager: Package Control for wkbenchless.
##
## A *channel* is a git repo (or a local folder) holding `channel.json`:
##   {"schema": 1,
##    "packages": [{"name": "wkb-collab", "description": "...",
##                  "repo": "https://github.com/.../wkb-collab", "ref": "v0.1.0",
##                  "kind": "native", "requires": [], "minEditor": "0.6.0"}]}
## Channels are cloned or pulled into ~/.cache/wkbenchless/channels/<slug>/.
## Any URL git understands works, including keybase://private/<user>/<repo>.
## The config adds channels with addChannel(url); the public channel is there
## by default.
##
## A *package* is a git clone in the extensions dir (see wkbextensions.nim and
## wkbpkgmeta.nim). Installing one clones it and what it requires, fetches its
## nimble dependencies, and rebuilds the editor (compiled packages only enter
## the binary on a rebuild).
##
## Commands (palette) and ctl verbs: package-install, package-remove,
## package-upgrade, package-list, package-disable, package-enable.

import wkbcore
import wkbproc
import wkbpkgmeta
import std/[os, json, strutils, tables, algorithm, sequtils]

const
  wkbVersion* = block:
    ## The editor version, from wkbenchless.nimble (beside src/ in a checkout,
    ## beside this file in a nimble install).
    const here = currentSourcePath().parentDir
    const nimbleText =
      when fileExists(here & "/../wkbenchless.nimble"): staticRead(here & "/../wkbenchless.nimble")
      elif fileExists(here & "/wkbenchless.nimble"): staticRead(here & "/wkbenchless.nimble")
      else: ""
    var v = "0.0.0"
    for line in nimbleText.splitLines:
      let l = line.strip
      if l.startsWith("version") and '=' in l:
        v = l.split('=', 1)[1].strip.strip(chars = {'"'})
        break
    v
  defaultChannel* = "https://github.com/lf-araujo/wkbenchless-packages"

type
  ChannelEntry* = object
    name*, description*, repo*, gitRef*, kind*, minEditor*: string
    requires*: seq[string]
    channel*: string          ## the channel URL it came from

  PkgError* = object of CatchableError

var gChannels*: seq[string] = @[defaultChannel]  ## addChannel appends

proc addChannel*(url: string) =
  ## A channel to install packages from (config). Later channels win on a
  ## name clash, so a private channel can override a public package.
  if url notin gChannels: gChannels.add url

# -- pure parts (tested in test_pkgmgr) ----------------------------------------
proc versionTuple(v: string): seq[int] =
  for part in v.strip.split('.'):
    var n = 0
    for ch in part:
      if ch in Digits: n = n * 10 + (ord(ch) - ord('0')) else: break
    result.add n

proc versionAtLeast*(have, need: string): bool =
  ## "0.6.1" >= "0.6"? Missing parts count as 0; an empty `need` always holds.
  if need.strip.len == 0: return true
  var a = versionTuple(have)
  var b = versionTuple(need)
  while a.len < b.len: a.add 0
  while b.len < a.len: b.add 0
  for i in 0 ..< a.len:              # seqs have no ordering: compare part by part
    if a[i] != b[i]: return a[i] > b[i]
  true

proc parseChannel*(text, channelUrl: string): seq[ChannelEntry] =
  ## Read a channel.json. Raises PkgError on anything malformed.
  let j = try: parseJson(text)
          except JsonParsingError, ValueError:
            raise newException(PkgError, channelUrl & ": channel.json: " & getCurrentExceptionMsg())
  if j.kind != JObject or not j.hasKey("packages") or j["packages"].kind != JArray:
    raise newException(PkgError, channelUrl & ": channel.json needs a \"packages\" list")
  if j.hasKey("schema") and j["schema"].getInt(1) > 1:
    raise newException(PkgError, channelUrl & ": channel schema " & $j["schema"].getInt &
                       " is newer than this editor understands")
  for p in j["packages"]:
    if p.kind != JObject or p{"name"}.getStr.len == 0 or p{"repo"}.getStr.len == 0:
      raise newException(PkgError, channelUrl & ": every package needs a name and a repo")
    var e = ChannelEntry(name: p["name"].getStr, repo: p["repo"].getStr,
                         description: p{"description"}.getStr,
                         gitRef: p{"ref"}.getStr, kind: p{"kind"}.getStr("native"),
                         minEditor: p{"minEditor"}.getStr, channel: channelUrl)
    if p.hasKey("requires"):
      for r in p["requires"]: e.requires.add r.getStr
    result.add e

proc mergeChannels*(lists: seq[seq[ChannelEntry]]): seq[ChannelEntry] =
  ## One entry per name; a later channel replaces an earlier one's entry.
  var byName: OrderedTable[string, ChannelEntry]
  for l in lists:
    for e in l: byName[e.name] = e
  for _, e in byName: result.add e
  result.sort(proc (a, b: ChannelEntry): int = cmp(a.name, b.name))

proc installPlan*(name: string; available: seq[ChannelEntry];
                  installed: seq[string]): seq[ChannelEntry] =
  ## What to clone, requirements first, to install `name`. Packages already
  ## installed are left out. Raises PkgError for an unknown package, a cycle,
  ## or a package this editor is too old for.
  var visiting: seq[string]
  var plan: seq[ChannelEntry]
  proc find(n: string): int =
    for i, e in available:
      if e.name == n: return i
    -1
  proc visit(n: string; wanted: string) =
    if n in installed or plan.anyIt(it.name == n): return
    if n in visiting:
      raise newException(PkgError, "requirement cycle: " & (visiting & n).join(" -> "))
    let i = find(n)
    if i < 0:
      raise newException(PkgError, (if wanted.len > 0: wanted & " requires " & n & ", which " else: n & " ") &
                         "is in no channel")
    let e = available[i]
    if e.kind != "native":
      raise newException(PkgError, n & " is a " & e.kind & " package; this editor installs native ones")
    if not versionAtLeast(wkbVersion, e.minEditor):
      raise newException(PkgError, n & " needs wkbenchless " & e.minEditor &
                         " (this is " & wkbVersion & ")")
    visiting.add n
    for r in e.requires: visit(r, n)
    visiting.setLen(visiting.len - 1)
    plan.add e
  visit(name, "")
  plan

proc channelSlug*(url: string): string =
  ## A folder name for a channel's cache: readable and unique enough.
  for ch in url:
    result.add(if ch in {'a'..'z', 'A'..'Z', '0'..'9', '-', '_', '.'}: ch else: '_')
  result = result.strip(chars = {'_', '.'})
  if result.len > 80: result = result[^80 .. ^1]

# -- on disk -------------------------------------------------------------------
proc extensionsDir*(): string =
  ## Where packages live; the same rule as the compile-time loader.
  let env = getEnv("WKB_EXTENSIONS_DIR")
  if env.len > 0: expandTilde(env) else: getConfigDir() / "wkbenchless" / "extensions"

proc channelCacheDir(): string = getCacheDir() / "wkbenchless" / "channels"

proc git(args: string; dir = ""): tuple[output: string; exitCode: int] =
  runCmd("git " & args, workingDir = dir)

proc channelText(url: string): string =
  ## channel.json for one channel: read in place from a local folder, else
  ## cloned (first time) or pulled into the cache.
  let local = expandTilde(url)
  if dirExists(local):
    if not fileExists(local / "channel.json"):
      raise newException(PkgError, url & ": no channel.json")
    return readFile(local / "channel.json")
  let dir = channelCacheDir() / channelSlug(url)
  if dirExists(dir / ".git"):
    let (o, c) = git("pull --ff-only --quiet", dir)
    if c != 0 and not fileExists(dir / "channel.json"):
      raise newException(PkgError, url & ": git pull failed: " & o.strip)
  else:
    createDir(channelCacheDir())
    removeDir(dir)
    let (o, c) = git("clone --depth 1 --quiet " & quoteShell(url) & " " & quoteShell(dir))
    if c != 0: raise newException(PkgError, url & ": git clone failed: " & o.strip)
  if not fileExists(dir / "channel.json"):
    raise newException(PkgError, url & ": no channel.json")
  readFile(dir / "channel.json")

proc fetchChannels*(): tuple[entries: seq[ChannelEntry]; errors: seq[string]] =
  ## Every channel's packages, merged. A channel that fails is reported in
  ## `errors` and skipped, so one dead channel does not block the rest.
  var lists: seq[seq[ChannelEntry]]
  for url in gChannels:
    try: lists.add parseChannel(channelText(url), url)
    except PkgError, OSError, IOError:
      result.errors.add getCurrentExceptionMsg()
  result.entries = mergeChannels(lists)

proc installedPackages*(): seq[PkgMeta] =
  ## Packages in the extensions dir, enabled or not (a disabled one's `dir`
  ## starts with `_`). A folder with a broken package.json is skipped.
  let root = extensionsDir()
  if not dirExists(root): return
  for kind, path in walkDir(root):
    if kind notin {pcDir, pcLinkToDir}: continue
    let leaf = path.lastPathPart
    if leaf.startsWith("."): continue
    let manifest = if fileExists(path / "package.json"): readFile(path / "package.json") else: ""
    try:
      var m = parsePkgMeta(leaf.strip(leading = true, trailing = false, chars = {'_'}), manifest)
      m.dir = leaf
      result.add m
    except PkgMetaError: discard
  result.sort(proc (a, b: PkgMeta): int = cmp(a.name, b.name))

proc findInstalled(name: string): int =
  let all = installedPackages()
  for i, p in all:
    if p.name == name: return i
  -1

proc nimbleDeps(dir: string): string =
  ## Fetch a package's nimble dependencies, if it declares any.
  for kind, f in walkDir(dir):
    if kind == pcFile and f.endsWith(".nimble"):
      let (o, c) = runCmd("nimble install -d -y", workingDir = dir)
      if c != 0: raise newException(PkgError, dir.lastPathPart & ": nimble install -d failed: " &
                                    o.strip.splitLines[^1])
      return " (+ nimble dependencies)"
  ""

proc installPackage*(name: string): string =
  ## Clone `name` and what it requires into the extensions dir. Returns a
  ## summary; the caller rebuilds. Raises PkgError.
  let (entries, errors) = fetchChannels()
  if entries.len == 0 and errors.len > 0:
    raise newException(PkgError, errors.join("; "))
  let installed = installedPackages().mapIt(it.name)
  if name in installed: return name & " is already installed"
  let plan = installPlan(name, entries, installed)
  createDir(extensionsDir())
  var done: seq[string]
  for e in plan:
    let dest = extensionsDir() / e.name
    if dirExists(dest) or fileExists(dest):
      raise newException(PkgError, dest & " exists but is not the package " & e.name)
    let branch = if e.gitRef.len > 0: "--branch " & quoteShell(e.gitRef) & " " else: ""
    let (o, c) = git("clone --quiet " & branch & quoteShell(e.repo) & " " & quoteShell(dest))
    if c != 0:
      removeDir(dest)
      raise newException(PkgError, e.name & ": git clone failed: " & o.strip)
    done.add e.name & nimbleDeps(dest)
  "installed " & done.join(", ")

proc removePackage*(name: string; force = false): string =
  ## Delete an installed package. Refuses while another package requires it,
  ## and (unless `force`) when its clone has uncommitted changes. A symlinked
  ## package (a working copy) only loses its link.
  let all = installedPackages()
  let i = findInstalled(name)
  if i < 0: raise newException(PkgError, name & " is not installed")
  let users = dependents(all.filterIt(not it.dir.startsWith("_")), name)
  if users.len > 0:
    raise newException(PkgError, name & " is required by " & users.join(", "))
  let path = extensionsDir() / all[i].dir
  if symlinkExists(path):
    removeFile(path)
    return "unlinked " & name & " (the working copy is untouched)"
  if not force and dirExists(path / ".git"):
    let (o, c) = git("status --porcelain", path)
    if c == 0 and o.strip.len > 0:
      raise newException(PkgError, name & " has uncommitted changes (package-remove " &
                         name & " --force to delete anyway)")
  removeDir(path)
  "removed " & name

proc upgradePackages*(names: seq[string] = @[]): string =
  ## `git pull --ff-only` each installed package (all when `names` is empty).
  ## Symlinked working copies are yours to update and are skipped.
  var lines: seq[string]
  for p in installedPackages():
    if names.len > 0 and p.name notin names: continue
    let path = extensionsDir() / p.dir
    if symlinkExists(path): lines.add p.name & ": working copy, skipped"; continue
    if not dirExists(path / ".git"): lines.add p.name & ": not a git clone, skipped"; continue
    let before = git("rev-parse HEAD", path).output.strip
    let (o, c) = git("pull --ff-only --quiet", path)
    if c != 0: lines.add p.name & ": pull failed: " & o.strip.splitLines[^1]; continue
    let after = git("rev-parse HEAD", path).output.strip
    if before == after: lines.add p.name & ": up to date"
    else:
      var extra = ""
      try: extra = nimbleDeps(path)
      except PkgError as e: extra = " (" & e.msg & ")"
      lines.add p.name & ": " & before[0 ..< min(7, before.len)] & " -> " &
                after[0 ..< min(7, after.len)] & extra
  if lines.len == 0: "no packages installed" else: lines.join("\n")

proc setEnabled*(name: string; enabled: bool): string =
  ## Disable a package by renaming its folder to `_name` (the loader skips
  ## it), or enable it again. Takes effect on the next rebuild.
  let i = findInstalled(name)
  if i < 0: raise newException(PkgError, name & " is not installed")
  let dir = installedPackages()[i].dir
  let isOff = dir.startsWith("_")
  if enabled == not isOff: return name & " is already " & (if enabled: "enabled" else: "disabled")
  if not enabled:
    let users = dependents(installedPackages().filterIt(not it.dir.startsWith("_")), name)
    if users.len > 0: raise newException(PkgError, name & " is required by " & users.join(", "))
  let target = if enabled: dir.strip(leading = true, trailing = false, chars = {'_'}) else: "_" & dir
  let src = extensionsDir() / dir
  if symlinkExists(src): moveFile(src, extensionsDir() / target)   # renames the link itself
  else: moveDir(src, extensionsDir() / target)
  (if enabled: "enabled " else: "disabled ") & name

proc listPackages*(): string =
  ## Installed packages, then what the channels offer besides.
  var lines: seq[string]
  let mine = installedPackages()
  lines.add "installed (" & extensionsDir() & "):"
  if mine.len == 0: lines.add "  (none)"
  for p in mine:
    let flags = (if p.dir.startsWith("_"): "  [disabled]" else: "") &
                (if symlinkExists(extensionsDir() / p.dir): "  [working copy]" else: "")
    lines.add "  " & p.name & (if p.version.len > 0: " " & p.version else: "") & flags
  let (entries, errors) = fetchChannels()
  lines.add "available:"
  var any = false
  for e in entries:
    if mine.anyIt(it.name == e.name): continue
    any = true
    lines.add "  " & e.name & (if e.description.len > 0: " -- " & e.description else: "")
  if not any: lines.add "  (nothing new)"
  for err in errors: lines.add "channel error: " & err
  lines.join("\n")

# -- editor commands -----------------------------------------------------------
var gAvailable: seq[ChannelEntry]   ## fetched when package-install opens

proc rebuildAfter(app: var App; summary: string) =
  ## Compiled packages enter the binary on a rebuild: do it now. A failed
  ## build keeps the running editor, so a bad package costs nothing.
  app.msg = summary & " -- rebuilding"
  recompileConfig(app)

proc installEntries(a: App): seq[tuple[id, label: string]] =
  for e in gAvailable:
    result.add (e.name, e.name & (if e.description.len > 0: "  --  " & e.description else: ""))

proc installedEntries(a: App): seq[tuple[id, label: string]] =
  for p in installedPackages(): result.add (p.name, p.name)

proc enabledEntries(a: App): seq[tuple[id, label: string]] =
  for p in installedPackages():
    if not p.dir.startsWith("_"): result.add (p.name, p.name)

proc disabledEntries(a: App): seq[tuple[id, label: string]] =
  for p in installedPackages():
    if p.dir.startsWith("_"): result.add (p.name, p.name)

proc acceptInstall(a: var App; id: string) =
  try: rebuildAfter(a, installPackage(id))
  except PkgError, OSError, IOError: a.msg = "package-install: " & getCurrentExceptionMsg()

proc acceptRemove(a: var App; id: string) =
  try: rebuildAfter(a, removePackage(id))
  except PkgError, OSError, IOError: a.msg = "package-remove: " & getCurrentExceptionMsg()

proc acceptDisable(a: var App; id: string) =
  try: rebuildAfter(a, setEnabled(id, false))
  except PkgError, OSError, IOError: a.msg = "package-disable: " & getCurrentExceptionMsg()

proc acceptEnable(a: var App; id: string) =
  try: rebuildAfter(a, setEnabled(id, true))
  except PkgError, OSError, IOError: a.msg = "package-enable: " & getCurrentExceptionMsg()

proc registerPackageCommands*(app: var App) =
  registerPicker("package-install", "install package", installEntries, acceptInstall)
  registerPicker("package-remove", "remove package", installedEntries, acceptRemove)
  registerPicker("package-disable", "disable package", enabledEntries, acceptDisable)
  registerPicker("package-enable", "enable package", disabledEntries, acceptEnable)

  defcommand("package-install", "Packages: install from the channels", proc(a: var App) =
    let (entries, errors) = fetchChannels()
    let mine = installedPackages().mapIt(it.name)
    gAvailable = entries.filterIt(it.name notin mine)
    if gAvailable.len == 0:
      a.msg = "package-install: nothing to install" &
              (if errors.len > 0: " (" & errors.join("; ") & ")" else: "")
    else: openPicker(a, "package-install"))
  defcommand("package-remove", "Packages: remove one", proc(a: var App) =
    openPicker(a, "package-remove"))
  defcommand("package-disable", "Packages: disable one (keeps it installed)", proc(a: var App) =
    openPicker(a, "package-disable"))
  defcommand("package-enable", "Packages: enable a disabled one", proc(a: var App) =
    openPicker(a, "package-enable"))
  defcommand("package-upgrade", "Packages: upgrade all, then rebuild", proc(a: var App) =
    let report = upgradePackages()
    if report.splitLines.anyIt("->" in it): rebuildAfter(a, "upgraded")
    else: a.msg = "packages: " & report.splitLines.join("; "))

  # ctl verbs: the same operations for scripts and agents. They do not rebuild
  # unless asked (--rebuild), so a batch of changes costs one build.
  proc withRebuild(a: var App; args: seq[string]; op: proc(rest: seq[string]): string): string =
    let rest = args.filterIt(it != "--rebuild")
    try:
      result = op(rest)
      if "--rebuild" in args: rebuildAfter(a, result)
      else: result &= "\n(wkbenchless ctl rebuild to load the change)"
    except PkgError, OSError, IOError:
      result = "error: " & getCurrentExceptionMsg()
  registerCtlVerb("package-install", "<name> [--rebuild] -- install a package and what it requires",
    proc(a: var App; args: seq[string]; body: string): string =
      if args.filterIt(not it.startsWith("--")).len == 0: return "usage: package-install <name> [--rebuild]"
      withRebuild(a, args, proc(r: seq[string]): string = installPackage(r[0])))
  registerCtlVerb("package-remove", "<name> [--force] [--rebuild] -- remove a package",
    proc(a: var App; args: seq[string]; body: string): string =
      let names = args.filterIt(not it.startsWith("--"))
      if names.len == 0: return "usage: package-remove <name> [--force] [--rebuild]"
      withRebuild(a, args, proc(r: seq[string]): string =
        removePackage(names[0], force = "--force" in args)))
  registerCtlVerb("package-upgrade", "[name...] [--rebuild] -- git pull installed packages",
    proc(a: var App; args: seq[string]; body: string): string =
      withRebuild(a, args, proc(r: seq[string]): string = upgradePackages(r)))
  registerCtlVerb("package-disable", "<name> [--rebuild] -- disable a package (rename to _name)",
    proc(a: var App; args: seq[string]; body: string): string =
      let names = args.filterIt(not it.startsWith("--"))
      if names.len == 0: return "usage: package-disable <name> [--rebuild]"
      withRebuild(a, args, proc(r: seq[string]): string = setEnabled(names[0], false)))
  registerCtlVerb("package-enable", "<name> [--rebuild] -- enable a disabled package",
    proc(a: var App; args: seq[string]; body: string): string =
      let names = args.filterIt(not it.startsWith("--"))
      if names.len == 0: return "usage: package-enable <name> [--rebuild]"
      withRebuild(a, args, proc(r: seq[string]): string = setEnabled(names[0], true)))
  registerCtlVerb("package-list", "-- installed packages and what the channels offer",
    proc(a: var App; args: seq[string]; body: string): string =
      try: listPackages()
      except PkgError, OSError, IOError: "error: " & getCurrentExceptionMsg())
