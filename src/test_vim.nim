## vim mode: Normal, Insert, Visual and Visual Line, driven by key events.
import std/strutils
import uirelays/input
import wkbcore

var clip = ""
clipboardRelays = ClipboardRelays(getText: proc (): string = clip,
                                  putText: proc (t: string) = clip = t)

var app: App
app.ed.setText("alpha beta gamma\nshort\nthe third line\n\nlast é line\n")
app.vimEnabled = true

proc keys(s: string) =
  for c in s:
    var e = Event(kind: TextInputEvent)
    e.text[0] = c
    discard vimHandle(app, e)
proc esc() = discard vimHandle(app, Event(kind: KeyDownEvent, key: KeyEsc))
proc at(): (int, int) =
  ## line and byte column of the caret itself
  (app.ed.currentLine, app.ed.caret - app.ed.lineStart(app.ed.currentLine))
proc text(): string = app.ed.fullText()

# -- motions ---------------------------------------------------------------------
keys "j";  doAssert at() == (1, 0), $at()          # the bug: j did not move
keys "j";  doAssert at() == (2, 0)
keys "k";  doAssert at() == (1, 0)
keys "gg"; keys "$"; doAssert at() == (0, 15), $at()
keys "j";  doAssert at() == (1, 4), $at()          # $ then j: end of the shorter line
keys "gg"; keys "llllllllll"; doAssert at() == (0, 10)
keys "j";  doAssert at() == (1, 4), $at()          # clamped onto "short"
keys "j";  doAssert at() == (2, 10), $at()         # back to the wanted column
keys "3k"; doAssert at() == (0, 10), $at()         # a count, clamped at the top
keys "0w"; doAssert at() == (0, 6), $at()
keys "e";  doAssert at() == (0, 9), $at()
keys "b";  doAssert at() == (0, 6), $at()
keys "G";  doAssert app.ed.currentLine == 5, $at()
keys "2G"; doAssert at() == (1, 0), $at()
keys "3j"; keys "w"; doAssert at() == (4, 5), $at()   # past the multibyte é
keys "w";  doAssert at() == (4, 8), $at()    # é is two bytes

# -- insert ------------------------------------------------------------------------
keys "gg"; keys "i"
doAssert app.vimMode == vmInsert
esc(); doAssert app.vimMode == vmNormal
keys "A"; doAssert app.vimMode == vmInsert and at() == (0, 16), $at()
esc(); doAssert at() == (0, 15), $at()

# -- operators -------------------------------------------------------------------
keys "0dw"; doAssert text().startsWith("beta gamma\n"), text()
doAssert clip == "alpha "
keys "u"; doAssert text().startsWith("alpha beta gamma\n")
keys "jdd"; doAssert text().splitLines()[1] == "the third line", text()
doAssert clip == "short\n"
keys "P"; doAssert text().splitLines()[1] == "short" and at() == (1, 0), text()
keys "yyjp"; doAssert text().splitLines()[3] == "short", text()
keys "u"; keys "gg0x"; doAssert text().startsWith("lpha"), text()
keys "u"

# -- visual ------------------------------------------------------------------------
keys "gg0vll"
doAssert app.vimMode == vmVisual and app.ed.getSelectedText() == "alp", app.ed.getSelectedText()
keys "y"; doAssert clip == "alp" and app.vimMode == vmNormal and at() == (0, 0)
keys "wve"; doAssert app.ed.getSelectedText() == "beta"
keys "d"; doAssert text().startsWith("alpha  gamma\n"), text()
keys "u"
keys "ggVj"
doAssert app.vimMode == vmVisualLine and app.ed.getSelectedText() == "alpha beta gamma\nshort", app.ed.getSelectedText()
keys "y"; doAssert clip == "alpha beta gamma\nshort\n", clip
keys "Vjd"; doAssert text().startsWith("the third line\n"), text()
keys "u"; doAssert text().startsWith("alpha beta gamma\nshort\n"), text()   # one undo
keys "vj"; esc(); doAssert app.vimMode == vmNormal and not app.ed.hasSelection
keys "ggwcw"; doAssert app.vimMode == vmInsert
app.ed.insertText("BETA"); esc(); doAssert text().startsWith("alpha BETA gamma\n"), text()

# -- text objects ------------------------------------------------------------------
app.ed.setText("first para line one\nline two here\n\n\nsecond para\nends here\n")
app.vimMode = vmNormal
keys "ggjw"                                      # on "two"
keys "vip"
doAssert app.vimMode == vmVisualLine and
  app.ed.getSelectedText() == "first para line one\nline two here", app.ed.getSelectedText()
keys "y"; doAssert clip == "first para line one\nline two here\n", clip
keys "jvap"
doAssert app.ed.getSelectedText() == "first para line one\nline two here\n\n", app.ed.getSelectedText()
esc()
keys "ggwviw"; doAssert app.vimMode == vmVisual and app.ed.getSelectedText() == "para"
keys "y"; doAssert clip == "para"
keys "vaw"; doAssert app.ed.getSelectedText() == "para ", app.ed.getSelectedText()
esc()
keys "0wdiw"; doAssert text().startsWith("first  line one\n"), text()
keys "u"; doAssert at() == (0, 6), $at()   # u: the start of the change
keys "daw"; doAssert text().startsWith("first line one\n"), text()
keys "u"; doAssert at() == (0, 6), $at()
keys "ciw"; doAssert app.vimMode == vmInsert
app.ed.insertText("PARA"); esc()
doAssert text().startsWith("first PARA line one\n"), text()
keys "dap"; doAssert text().startsWith("second para\n"), text()
keys "u"; keys "Gkyip"; doAssert clip == "second para\nends here\n", clip
keys "vp"; doAssert app.vimMode == vmNormal   # (no `i`/`a`: v then p still pastes)
keys "u"

# u and Ctrl-R land on the start of the change
app.ed.setText("one two three\n")
app.vimMode = vmNormal
keys "ggwdw"; doAssert text() == "one three\n"
keys "$u"; doAssert at() == (0, 4) and text() == "one two three\n", $at()
discard vimHandle(app, Event(kind: KeyDownEvent, key: KeyR, mods: {CtrlPressed}))
doAssert text() == "one three\n" and at() == (0, 4), $at()

echo "vim ok"
