## test_file_backend -- a package can take over the files it owns (load, save,
## revert), register before `extend` runs, and add a subcommand.
##   nim c -r --hints:off src/test_file_backend.nim
import std/[os, strutils, tables]
let root = getTempDir() / ("wkb-backend-test-" & $getCurrentProcessId())
putEnv("XDG_CACHE_HOME", root / "cache")
import wkbcore

var store = {"mem:/a.org": "one\n"}.toTable
var pending: Table[string, string]
var full = false

registerFileBackend(FileBackend(
  name: "mem",
  owns: proc(p: string): bool = p.startsWith("mem:"),
  resolve: proc(p: string): string = p.replace("mem:/id1", "mem:/a.org"),
  unsent: proc(p: string): bool = p in pending,
  load: proc(ed: var SynEdit; p: string): DiskVersion =
    ed.setText(if p in pending: pending[p] else: store[p])
    DiskVersion(path: p),
  save: proc(app: var App): string =
    if full: raise newException(IOError, "full")
    pending[app.filePath] = app.ed.fullText()
    app.ed.markSaved()
    "kept",
  release: proc(app: var App) = pending.del app.filePath))
registerSubcommand("mem-worker", proc(args: seq[string]): int = args.len)

var app = App()
app.ed = createSynEdit(Font(0))
openFile(app, "mem:/id1")
doAssert app.filePath == "mem:/a.org" and app.ed.fullText.startsWith("one"), app.msg

app.ed.insertText("mine ")
full = true
saveCmd(app)
doAssert "NOT saved: full" in app.msg and app.ed.changed, app.msg
full = false
saveCmd(app)
doAssert app.msg == "kept" and pending["mem:/a.org"].startsWith("mine one"), app.msg
doAssert hasUnsent("mem:/a.org") and not hasUnsent("/tmp/x.org")

revertBuffer(app)                          # unsent: asks first
doAssert "mem:/a.org" in pending, app.msg
revertBuffer(app)

var code = -1
doAssert runSubcommand(@["mem-worker", "x", "y"], code) and code == 2
doAssert not runSubcommand(@["paper.org"], code) and not runSubcommand(@[], code)
removeDir(root)
echo "file backends ok"
