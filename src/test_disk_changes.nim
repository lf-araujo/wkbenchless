## test_disk_changes -- a file rewritten underneath the editor (an agent, git, a
## sync client): the buffer follows it, and a save never silently overwrites it.
##   nim c -r --hints:off src/test_disk_changes.nim
import std/[os, strutils, tables, times]
let root = getTempDir() / ("wkb-disk-test-" & $getCurrentProcessId())
putEnv("XDG_CACHE_HOME", root / "cache")     # history sidecars: not the user's
import wkbcore

removeDir(root)
createDir(root)
let a = root / "a.org"
let b = root / "b.org"
var failures: seq[string]

template check(cond: untyped; what: string) =
  if not cond:
    failures.add what
    echo "FAIL ", what, " -- msg: ", app.msg

proc put(path, text: string; age: int) =
  ## Rewrite `path` as another program would, last modified `age` seconds ago.
  writeFile(path, text)
  setLastModificationTime(path, getTime() - initDuration(seconds = age))

proc poll(app: var App) =
  os.sleep(750)                               # past the check's throttle
  discard autoRevertActive(app)

proc start(): App =
  put(a, "a one\n", 100)
  put(b, "b one\n", 100)
  result = App()
  result.ed = createSynEdit(Font(0))
  result.objects = createSynEdit(Font(0))
  result.help = createSynEdit(Font(0))
  openFile(result, a)
  openFile(result, b)

proc edit(app: var App; text: string) =
  app.ed.gotoPos(0)
  app.ed.insertText(text)
  doAssert app.ed.changed

block a_background_tab_is_reloaded_when_shown:
  var app = start()                          # b is active
  put(a, "a two\n", 50)
  switchToBuffer(app, 0)
  poll(app)
  check "a two" in app.ed.fullText, "background tab reloaded"

block a_background_tab_with_edits_is_not_saved_over_a_newer_file:
  var app = start()
  switchToBuffer(app, 0)
  app.edit("mine ")
  switchToBuffer(app, 1)
  put(a, "a two\n", 50)
  switchToBuffer(app, 0)
  saveCmd(app)
  check readFile(a) == "a two\n", "background tab: save asks first"
  check "mine" in app.ed.fullText and app.ed.changed, "background tab: edits kept"

block an_older_timestamp_is_still_a_change:
  var app = start()
  put(b, "b restored\n", 5000)
  poll(app)
  check "b restored" in app.ed.fullText, "older timestamp reloaded"

block save_asks_before_overwriting:
  var app = start()
  app.edit("mine ")
  put(b, "b two\n", 50)
  poll(app)
  check "mine" in app.ed.fullText, "unsaved edits survive the check"
  check "changed on disk" in app.msg, "the change is announced"
  saveCmd(app)
  check readFile(b) == "b two\n", "first save does not overwrite"
  check app.ed.changed, "still unsaved after the refusal"
  put(b, "b three\n", 40)                    # changed again: asks again
  saveCmd(app)
  check readFile(b) == "b three\n", "a newer change asks again"
  saveCmd(app)
  check readFile(b).startsWith("mine "), "saving again overwrites"
  check not app.ed.changed, "saved"
  app.edit("more ")
  saveCmd(app)
  check readFile(b).startsWith("more mine "), "later saves do not ask"

block editing_after_the_question_asks_again:
  var app = start()
  app.edit("mine ")
  put(b, "b two\n", 50)
  saveCmd(app)
  app.edit("more ")
  saveCmd(app)
  check readFile(b) == "b two\n", "typing in between asks again"

block save_as_onto_the_same_file_asks_too:
  var app = start()
  app.edit("mine ")
  put(b, "b two\n", 50)
  saveBufferAs(app, b)
  check readFile(b) == "b two\n", "save-as to the same file asks"

block a_touched_file_with_the_same_text_is_no_change:
  var app = start()
  app.edit("mine ")
  put(b, "b one\n", 20)                      # e.g. a cloud drive stamping an upload
  app.msg = ""
  poll(app)
  check app.msg == "", "same text: no warning"
  saveCmd(app)
  check readFile(b).startsWith("mine "), "same text: save does not ask"

block tabs_and_crlf_do_not_look_like_a_change:
  var app = start()
  put(b, "x\ty\r\n", 90)                     # the editor normalises both
  poll(app)
  app.edit("mine ")
  put(b, "x\ty\r\n", 20)
  saveCmd(app)
  check readFile(b).startsWith("mine "), "normalised text: save does not ask"

block own_saves_do_not_reload:
  var app = start()
  app.edit("mine ")
  saveCmd(app)
  app.msg = ""
  poll(app)
  check app.msg == "", "own save not seen as a change"

block src_edit_changes_survive:
  var app = start()
  put(b, "#+begin_src sh\necho one\n#+end_src\n", 50)
  poll(app)
  app.ed.gotoLine(2, 0)
  srcEditBlock(app)
  check app.editMode != emNone, "src-edit entered"
  poll(app)
  app.edit("echo mine\n")
  srcEditBlock(app)
  poll(app)
  check "echo mine" in app.ed.fullText, "spliced block edits survive"
  check app.ed.changed, "spliced block edits count as unsaved"
  put(b, "#+begin_src sh\necho two\n#+end_src\n", 20)
  poll(app)
  check "echo mine" in app.ed.fullText, "spliced edits survive a change on disk"
  saveCmd(app)
  check "echo two" in readFile(b), "spliced edits: save asks first"

removeDir(root)
doAssert failures.len == 0, "\n  " & failures.join("\n  ")
echo "disk changes ok"
