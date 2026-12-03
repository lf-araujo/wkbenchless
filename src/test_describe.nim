## test_describe -- a command's help: `defcommand` reads the ## comment of the
## proc it registers (or, for a one-line wrapper, of the proc it calls), and
## describeCommand shows it in a read-only *Help* buffer that q closes.
##   nim c -r --hints:off src/test_describe.nim
import std/[strutils, tables]
import wkbcore

proc documented(app: var App) =
  ## Does a thing.
  ## On two lines, with `code`.
  app.msg = "ran"
proc wrapped(app: var App; n = 1): int {.discardable.} =
  ## The real work.
  app.msg = $n
  n
proc wrapper(app: var App) = wrapped(app)
proc withArgs(app: var App) = wrapped(app, 2)    # its own verb: no borrowed doc
proc bare(app: var App) = app.msg = "bare"

defcommand("t-documented", "Test: documented", documented)
defcommand("t-wrapper", "Test: wrapper", wrapper)
defcommand("t-bare", "Test: bare", bare)
defcommand("t-args", "Test: wrapper adding arguments", withArgs)
defcommand("t-lambda", "Test: lambda", proc(app: var App) =
  ## A lambda's doc.
  app.msg = "lambda")

block extraction:
  doAssert gCommands["t-documented"].doc == "Does a thing.\nOn two lines, with `code`.",
    gCommands["t-documented"].doc
  doAssert gCommands["t-wrapper"].doc == "The real work.", gCommands["t-wrapper"].doc
  doAssert gCommands["t-bare"].doc == ""
  doAssert gCommands["t-args"].doc == "", gCommands["t-args"].doc
  doAssert gCommands["t-lambda"].doc == "A lambda's doc."
  doAssert gCommands["t-documented"].source == "core"

block every_builtin_is_documented:
  registerBuiltins()
  var missing: seq[string]
  for name, c in gCommands:
    if c.doc.len == 0 and not name.startsWith("t-"): missing.add name
  doAssert missing.len == 0, "undocumented commands: " & missing.join(", ")

block source_follows_the_registrar:
  gCommandSource = "wkb-example"
  defcommand("t-pkg", "Test: from a package", documented)
  gCommandSource = "core"
  doAssert gCommands["t-pkg"].source == "wkb-example"
  registerCommand("t-value", "Test: by value", bare, "Given doc.")
  doAssert gCommands["t-value"].doc == "Given doc."

block help_text:
  bindkey("C-c t", "t-documented")
  bindkey("C-c C-t d", "t-documented")
  let t = commandHelpText("t-documented")
  doAssert t.startsWith("#+title: t-documented\n\nTest: documented\n"), t
  doAssert "- Keys :: ~C-c t~, ~C-c C-t d~" in t, t
  doAssert "- From :: core" in t, t
  doAssert "* Documentation\nDoes a thing.\nOn two lines, with ~code~." in t, t
  doAssert "none (M-x t-bare)" in commandHelpText("t-bare")
  doAssert "(not documented)" in commandHelpText("t-bare")
  doAssert "No command named" in commandHelpText("t-nope")

block help_buffer:
  var app = App()
  app.ed = createSynEdit(Font(0))
  app.ed.setText("my notes\n")
  app.buffers.add BufferState(ed: app.ed, filePath: "/tmp/notes.org")
  app.filePath = "/tmp/notes.org"
  app.curBuf = 0
  describeCommand(app, "t-documented")
  doAssert app.isHelpBuffer
  doAssert app.buffers.len == 2
  doAssert app.ed.fullText.startsWith("#+title: t-documented")
  # read-only: typing and deleting change nothing
  let before = app.ed.fullText
  app.ed.gotoPos(app.ed.len)
  app.ed.insertText("x")
  app.ed.gotoPos(3)
  app.ed.backspace(false)
  app.ed.deleteKey()
  doAssert app.ed.fullText == before
  doAssert not app.ed.changed
  # a second help reuses the buffer, and still returns to the notes
  describeCommand(app, "t-wrapper")
  doAssert app.buffers.len == 2
  doAssert "The real work." in app.ed.fullText
  closeHelp(app)
  doAssert app.buffers.len == 1
  doAssert app.filePath == "/tmp/notes.org"
  doAssert app.ed.fullText == "my notes\n"

echo "describe ok"
