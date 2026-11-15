## Package manager (wkbpkg): channel parsing, install plans, and the git
## operations end to end against local repos in a temp dir. The git part is
## skipped when git is not on PATH.
import wkbpkg, wkbpkgmeta, wkbproc
import std/[os, strutils, sequtils, json]

proc raisesWith(body: proc (); fragment: string) =
  try:
    body()
    doAssert false, "expected PkgError containing: " & fragment
  except PkgError as e:
    doAssert fragment in e.msg, "message `" & e.msg & "` lacks `" & fragment & "`"

# -- versions --------------------------------------------------------------------
block:
  doAssert versionAtLeast("0.6.1", "0.6")
  doAssert versionAtLeast("0.6.0", "0.6.0")
  doAssert not versionAtLeast("0.5.9", "0.6")
  doAssert versionAtLeast("1.0", "0.99.99")
  doAssert versionAtLeast("0.1", "")
  doAssert wkbVersion.count('.') >= 1, wkbVersion
  echo "versions ok (editor " & wkbVersion & ")"

# -- channels and plans ------------------------------------------------------------
proc entry(name: string; requires: seq[string] = @[]; minEditor = "";
           kind = "native"): ChannelEntry =
  ChannelEntry(name: name, repo: "/r/" & name, requires: requires,
               minEditor: minEditor, kind: kind)

block:
  let ch = parseChannel("""{"schema": 1, "packages": [
    {"name": "wkb-collab", "repo": "https://x/collab", "description": "P2P"},
    {"name": "wkb-dag", "repo": "https://x/dag", "ref": "v1", "requires": ["wkb-collab"]}]}""",
    "public")
  doAssert ch.mapIt(it.name) == @["wkb-collab", "wkb-dag"]
  doAssert ch[1].gitRef == "v1" and ch[1].requires == @["wkb-collab"] and ch[1].channel == "public"
  doAssert ch[0].kind == "native"
  raisesWith(proc () = discard parseChannel("{oops", "c"), "c: channel.json")
  raisesWith(proc () = discard parseChannel("""{"x": 1}""", "c"), "needs a \"packages\" list")
  raisesWith(proc () = discard parseChannel("""{"packages": [{"name": "a"}]}""", "c"), "name and a repo")
  raisesWith(proc () = discard parseChannel("""{"schema": 2, "packages": []}""", "c"), "schema 2")

  # a later channel overrides an earlier one's package of the same name
  var priv = entry("wkb-dag"); priv.repo = "keybase://private/me/wkb-dag"
  let merged = mergeChannels(@[@[entry("wkb-collab"), entry("wkb-dag")], @[priv]])
  doAssert merged.len == 2 and merged[1].repo == "keybase://private/me/wkb-dag"

  let avail = @[entry("collab"), entry("dag", @["collab"]), entry("export"),
                entry("tracked", @["export", "dag"])]
  doAssert installPlan("tracked", avail, @[]).mapIt(it.name) == @["export", "collab", "dag", "tracked"]
  doAssert installPlan("tracked", avail, @["collab"]).mapIt(it.name) == @["export", "dag", "tracked"]
  raisesWith(proc () = discard installPlan("nope", avail, @[]), "nope is in no channel")
  raisesWith(proc () = discard installPlan("x", @[entry("x", @["y"])], @[]), "x requires y, which is in no channel")
  raisesWith(proc () = discard installPlan("a", @[entry("a", @["b"]), entry("b", @["a"])], @[]),
             "requirement cycle: a -> b -> a")
  raisesWith(proc () = discard installPlan("new", @[entry("new", minEditor = "99.0")], @[]), "needs wkbenchless 99.0")
  raisesWith(proc () = discard installPlan("s", @[entry("s", kind = "script")], @[]), "script package")
  doAssert channelSlug("keybase://private/me/wkb-channel") == "keybase___private_me_wkb-channel"
  echo "channels and plans ok"

# -- end to end, with git ------------------------------------------------------------
if findExe("git").len == 0:
  echo "git operations: skipped (no git)"
else:
  let root = getTempDir() / "wkb-test-pkgmgr"
  removeDir(root)
  createDir(root)
  putEnv("WKB_EXTENSIONS_DIR", root / "extensions")
  putEnv("XDG_CACHE_HOME", root / "cache")
  const gitId = "git -c user.name=test -c user.email=test@example.com "

  proc sh(cmd: string; dir: string) =
    let (o, c) = runCmd(cmd, workingDir = dir)
    doAssert c == 0, cmd & " in " & dir & ":\n" & o

  proc makeRepo(name: string; files: openArray[(string, string)]): string =
    result = root / "repos" / name
    createDir(result)
    for (f, body) in files:
      createDir((result / f).parentDir)
      writeFile(result / f, body)
    sh("git init --quiet && git add -A && " & gitId & "commit --quiet -m init", result)

  let collab = makeRepo("wkb-collab", {"wkb_collab.nim": "proc extend*() = discard\n",
                                       "package.json": """{"name": "wkb-collab", "version": "0.1.0"}"""})
  let dag = makeRepo("wkb-dag", {"wkb_dag.nim": "proc extend*() = discard\n",
                                 "package.json": """{"name": "wkb-dag", "requires": ["wkb-collab"]}"""})
  let channelJson = $(%*{"schema": 1, "packages": [
    {"name": "wkb-collab", "repo": collab, "description": "collab"},
    {"name": "wkb-dag", "repo": dag, "requires": ["wkb-collab"]}]})

  # a channel as a plain folder, read in place
  let folderChannel = root / "channel-folder"
  createDir(folderChannel)
  writeFile(folderChannel / "channel.json", channelJson)
  gChannels = @[folderChannel]
  let (entries, errors) = fetchChannels()
  doAssert errors.len == 0 and entries.mapIt(it.name) == @["wkb-collab", "wkb-dag"], $errors

  # a channel as a git repo, cloned into the cache, then pulled
  let gitChannel = "file://" & makeRepo("channel", {"channel.json": channelJson})
  gChannels = @[gitChannel, root / "no-such-channel"]
  block:
    let (e2, err2) = fetchChannels()
    doAssert e2.len == 2, $err2
    doAssert err2.len == 1 and "no-such-channel" in err2[0], $err2   # one dead channel, reported
    doAssert dirExists(root / "cache" / "wkbenchless" / "channels" / channelSlug(gitChannel) / ".git")
    doAssert fetchChannels().entries.len == 2                         # second time: a pull

  # install pulls in the requirement first
  let msg = installPackage("wkb-dag")
  doAssert msg == "installed wkb-collab, wkb-dag", msg
  doAssert fileExists(root / "extensions" / "wkb-collab" / "wkb_collab.nim")
  doAssert installedPackages().mapIt(it.name) == @["wkb-collab", "wkb-dag"]
  doAssert installPackage("wkb-dag") == "wkb-dag is already installed"
  doAssert "wkb-collab 0.1.0" in listPackages()

  # remove refuses while required, and with local changes
  raisesWith(proc () = discard removePackage("wkb-collab"), "required by wkb-dag")
  writeFile(root / "extensions" / "wkb-dag" / "local.txt", "mine")
  raisesWith(proc () = discard removePackage("wkb-dag"), "uncommitted changes")
  doAssert removePackage("wkb-dag", force = true) == "removed wkb-dag"
  doAssert removePackage("wkb-collab") == "removed wkb-collab"
  doAssert installedPackages().len == 0

  # upgrade fast-forwards a clone after a new commit upstream
  discard installPackage("wkb-collab")
  doAssert upgradePackages() == "wkb-collab: up to date"
  writeFile(collab / "more.nim", "discard\n")
  sh("git add -A && " & gitId & "commit --quiet -m more", collab)
  let up = upgradePackages()
  doAssert up.startsWith("wkb-collab: ") and "->" in up, up
  doAssert fileExists(root / "extensions" / "wkb-collab" / "more.nim")

  # disable and enable rename the folder; a disabled requirement blocks nothing
  # it is not needed by, but cannot be disabled while required
  doAssert setEnabled("wkb-collab", false) == "disabled wkb-collab"
  doAssert dirExists(root / "extensions" / "_wkb-collab")
  doAssert "[disabled]" in listPackages()
  doAssert setEnabled("wkb-collab", true) == "enabled wkb-collab"
  doAssert dirExists(root / "extensions" / "wkb-collab")
  discard installPackage("wkb-dag")
  raisesWith(proc () = discard setEnabled("wkb-collab", false), "required by wkb-dag")

  # a symlinked working copy: upgrade leaves it alone, remove only unlinks it
  let work = root / "work" / "mine"
  createDir(work)
  writeFile(work / "mine.nim", "proc extend*() = discard\n")
  createSymlink(work, root / "extensions" / "mine")
  doAssert "mine: working copy, skipped" in upgradePackages()
  doAssert "[working copy]" in listPackages()
  doAssert removePackage("mine").startsWith("unlinked mine")
  doAssert fileExists(work / "mine.nim")
  echo "git operations ok"

echo "pkgmgr ok"
