## test_synedit_render -- SynEdit's drawing, headless: fake font and draw relays
## record every text run. Guards what the focim merges can break without any
## conflict: heading fonts, prose wrapping, no-wrap tables, folded blocks.
##   nim c -r --hints:off src/test_synedit_render.nim

import std/[sequtils, strutils, tables]
import uirelays
import widgets/synedit

var fails = 0
template check(name: string; cond: bool) =
  if cond: echo "ok   ", name
  else: echo "FAIL ", name; inc fails

type Run = tuple[font, x, y: int; text: string]
var runs: seq[Run]
const Ell = "\xE2\x80\xA6"

proc charW(f: Font): int = (if f.int == 2: 12 else: 8)
proc lineH(f: Font): int = (if f.int == 2: 24 else: 16)

fontRelays.getFontMetrics = proc (f: Font): FontMetrics =
  FontMetrics(ascent: lineH(f) - 4, descent: 4, lineHeight: lineH(f))
fontRelays.measureText = proc (f: Font; text: string): TextExtent =
  TextExtent(w: text.len * charW(f), h: lineH(f))
fontRelays.drawText = proc (f: Font; x, y: int; text: string; fg, bg: Color): TextExtent =
  runs.add (f.int, x, y, text)
  TextExtent(w: text.len * charW(f), h: lineH(f))
drawRelays.fillRect = proc (r: Rect; color: Color) = discard
windowRelays.saveState = proc () = discard
windowRelays.restoreState = proc () = discard
windowRelays.setClipRect = proc (r: Rect) = discard

proc draw(lang: SourceLanguage; text: string; w = 400; prep: proc (s: var SynEdit) = nil): seq[Run] =
  var s = createSynEdit(Font(1))
  s.bigFont = Font(2)
  s.captionFont = Font(3)
  s.lang = lang
  s.setText(text)
  discard
  let area = rect(0, 0, w, 600)
  render(s, area, false)
  if prep != nil: prep(s)
  runs.setLen 0
  render(s, area, false)
  result = runs

proc rowsOf(r: seq[Run]; needle: string): seq[int] =
  for x in r:
    if needle in x.text and x.y notin result: result.add x.y

proc joined(r: seq[Run]): string =
  for x in r: result.add x.text

block heading_fonts:
  let r = draw(langOrg, "#+title: Paper name\n\n* Heading text\n\nplain body\n")
  var title, body = -1
  for x in r:
    if "Paper" in x.text: title = x.font
    if "plain" in x.text: body = x.font
  check "a title keeps the big font", title == 2
  check "a body line keeps the base font", body == 1

block bold_font:
  let r = draw(langOrg, "some *loud* word\n", prep = proc (s: var SynEdit) = s.boldFont = Font(4))
  var loud = -1
  for x in r:
    if "loud" in x.text: loud = x.font
  check "bold text keeps the bold font", loud == 4

const prose = "Words in a sentence (with a bracket, and a comma) keep going " &
  "for long enough that this one line has to wrap onto a second row of the pane.\n"

block prose_wrapping:
  let r = draw(langOrg, prose)
  var xs: seq[int]
  for x in r:
    if x.text.strip.len > 0 and x.x notin xs: xs.add x.x
  var rows: seq[int]
  for x in r:
    if x.y notin rows: rows.add x.y
  check "the sentence wraps", rows.len >= 2
  check "wrapped prose has no ellipsis marker", Ell notin r.joined
  var leftOnRow2 = high(int)
  for x in r:
    if x.y == rows[1]: leftOnRow2 = min(leftOnRow2, x.x)
  var leftOnRow1 = high(int)
  for x in r:
    if x.y == rows[0]: leftOnRow1 = min(leftOnRow1, x.x)
  check "wrapped prose returns to the left edge", leftOnRow2 == leftOnRow1

block code_wrapping:
  let r = draw(langNim, "proc f(a, b: int; " & "x".repeat(120) & ")\n")
  check "wrapped code keeps upstream's ellipsis marker", Ell in r.joined

block tables:
  let r = draw(langOrg, "| " & "cell ".repeat(40) & " | end |\n", 300)
  var rows: seq[int]
  for x in r:
    if x.y notin rows: rows.add x.y
  check "a wide table row stays on one row", rows.len == 1

const fold = "before\n\n#+begin_src R\nHIDDENBODY <- 1\n#+end_src\n\nafter\n"

block folding:
  let open = draw(langOrg, fold)
  check "an open block draws its body", "HIDDENBODY" in open.joined
  let closed = draw(langOrg, fold, prep = proc (s: var SynEdit) = s.foldAllBlocks())
  check "a folded block hides its body", "HIDDENBODY" notin closed.joined
  check "a folded block keeps its header", "begin_src" in closed.joined
  check "text after a fold still draws", "after" in closed.joined

# A fake styler: every body byte becomes a keyword, and each call is counted.
var styled: seq[string]
proc fakeStyler(code: string; runs: var seq[StyleRun]) =
  styled.add code
  if code.len > 0: runs.add StyleRun(first: 0, last: code.high, tc: TokenClass.Keyword)

proc styleAt(s: SynEdit; needle: string; text: string): TokenClass =
  s.getCell(text.find(needle)).s

const twoBlocks = "#+begin_src R\nrcode <- 1\n#+end_src\n\n#+begin_src python\npycode = 1\n#+end_src\n"

block code_styler_relay:
  let area = rect(0, 0, 400, 600)
  var plain = createSynEdit(Font(1))
  plain.lang = langOrg
  plain.setText(twoBlocks)
  render(plain, area, false)
  check "without a styler nothing is styled by it", styled.len == 0
  check "without a styler the tokenizer colors R",
    plain.styleAt("rcode", twoBlocks) != TokenClass.Keyword

  var s = createSynEdit(Font(1))
  s.markdownLangs["r"] = fakeStyler
  s.lang = langOrg
  s.setText(twoBlocks)
  render(s, area, false)
  echo "     styler calls: ", styled
  check "the styler gets a claimed block's body", styled.len > 0 and
    styled.allIt(it == "rcode <- 1\n")
  check "its runs reach the cells", s.styleAt("rcode", twoBlocks) == TokenClass.Keyword
  check "an unclaimed language keeps its tokenizer",
    s.styleAt("pycode", twoBlocks) != TokenClass.Keyword

  styled.setLen 0
  var f = createSynEdit(Font(1))
  f.markdownLangs["r"] = fakeStyler
  f.lang = langOrg
  f.foldAllPending = true
  f.setText(twoBlocks)
  render(f, area, false)
  check "a folded block is not styled", styled.len == 0
  check "block ranges are still found while folded", f.blockRangeAt(0).a == 0
  check "fold-all folded both blocks", f.foldedBlocks.len == 2
  f.toggleFold(f.foldedBlocks[0])
  render(f, area, false)
  check "opening a block styles it", styled == @["rcode <- 1\n"] and
    f.styleAt("rcode", twoBlocks) == TokenClass.Keyword
  styled.setLen 0
  f.foldAllBlocks()
  f.unfoldAll()
  render(f, area, false)
  check "unfold-all styles what it reveals", styled.len >= 1

  styled.setLen 0
  var rmd = createSynEdit(Font(1))
  rmd.markdownLangs["r"] = fakeStyler
  rmd.lang = langMarkdown
  rmd.setText("text\n\n```{r}\nchunk <- 1\n```\n")
  render(rmd, area, false)
  echo "     styler calls: ", styled
  check "an Rmd chunk reaches the styler", styled.len > 0 and
    styled.allIt(it == "chunk <- 1\n")

block org_modern_glyphs:
  proc line(r: seq[Run]; y: int): string =
    for x in r:
      if x.y == y: result.add x.text
  proc rowOf(r: seq[Run]; needle: string): string =
    let ys = rowsOf(r, needle)
    if ys.len > 0: line(r, ys[0]) else: ""
  let r = draw(langOrg, "* One\n** Two [1/2]\n*** Three\n" &
    "- dash item\n+ plus item\n  * star item\n" &
    "- [ ] open box\n- [X] done box\n- [-] half box\n1. [ ] numbered\n" &
    "-----\n*bold* not a heading\n" &
    "#+begin_src r\n- not a list\n* x\n#+end_src\n", w = 800)
  check "level 1 star is a bullet", rowOf(r, "One").startsWith("◉ One")
  check "level 2: blank leading star", rowOf(r, "Two").startsWith(" ○ Two")
  check "level 3: two blanks", rowOf(r, "Three").startsWith("  ◈ Three")
  check "a progress cookie: pie, then the count",
    "◑" in rowOf(r, "Two") and "1/2" in rowOf(r, "Two") and
    "[1/2]" notin rowOf(r, "Two")
  check "a - bullet", rowOf(r, "dash item").startsWith("– dash")
  check "a + bullet", rowOf(r, "plus item").startsWith("◦ plus")
  check "an indented * bullet", rowOf(r, "star item").startsWith("  • star")
  check "an open checkbox", rowOf(r, "open box").startsWith("– □ open")
  check "a ticked checkbox", rowOf(r, "done box").startsWith("– ⊠ done")
  check "a partial checkbox", rowOf(r, "half box").startsWith("– ◫ half")
  check "a checkbox in a numbered item", rowOf(r, "numbered").startsWith("1. □ numbered")
  check "a rule is one line", "─────" in joined(r)
  check "*bold* at a line start is not a heading", "◉" notin rowOf(r, "not a heading")
  check "a source block keeps its markup",
    "#+begin_src r- not a list* x#+end_src" in joined(r)

block sticky_headings:
  # The headings the top line sits under stay pinned over the first rows,
  # outermost first; a click on one goes there.
  var text = "#+title: T\n* Intro\n"
  for i in 0 ..< 5: text.add "intro " & $i & "\n"
  text.add "* Methods\n** Sample\nsample\n** Models\n*** Cholesky\n"
  for i in 0 ..< 60: text.add "body " & $i & "\n"
  let area = rect(0, 0, 400, 600)
  proc frame(s: var SynEdit; cursor = false): seq[Run] =
    runs.setLen 0
    render(s, area, cursor)
    runs
  var s = createSynEdit(Font(1))
  s.bigFont = Font(2)
  s.lang = langOrg
  s.setText(text)
  s.stickyHeadings = true
  render(s, area, false)
  let bodyTop = s.getLineCount() - 40            # "body 21": deep in Cholesky
  s.scrollTo(bodyTop)
  var r = s.frame()
  proc yOf(r: seq[Run]; needle: string): int =
    result = -1
    for x in r:
      if needle in x.text: return x.y
  let (ym, yd, yc) = (r.yOf("Methods"), r.yOf("Models"), r.yOf("Cholesky"))
  check "the path is pinned, outermost first",
    ym >= 0 and ym < yd and yd < yc and yc < 100
  check "a sibling section that closed is not in the path", r.yOf("Sample") < 0
  check "the first section is not in the path", "Intro" notin joined(r)
  s.stickyHeadings = false
  check "off: nothing pinned", "Methods" notin joined(s.frame())
  s.stickyHeadings = true
  # The caret on the top row: the headings would cover it, so they stand aside.
  s.gotoLine(bodyTop + 1, 0)
  s.scrollTo(bodyTop)
  r = s.frame(cursor = true)
  check "a caret under the overlay is not covered", "Methods" notin joined(r)
  # A click on the pinned "Models" row: caret to that heading, heading on top.
  s.gotoLine(s.getLineCount() - 2, 0)
  s.scrollTo(bodyTop)
  r = s.frame(cursor = true)
  var modelsY = -1
  for x in r:
    if "Models" in x.text: modelsY = x.y
  check "Models is pinned before the click", modelsY >= 0
  if modelsY >= 0:
    discard s.draw(Event(kind: MouseDownEvent, x: 100, y: modelsY + 2, clicks: 1,
                         button: LeftButton), area, focused = true)
    check "a click on a pinned heading goes to it",
      s.getLineText(s.currentLine) == "** Models"
    check "and puts it at the top of the view", s.firstLine == s.currentLine

block bash_tokenizer:
  let area = rect(0, 0, 600, 600)
  const sh = "#!/bin/sh\n# note\nfor f in *.R; do\n  n=$((n + 1)) # count\n" &
             "  echo \"file $f and ${HOME}\" 'lit $x'\ndone\nurl=a#b\nawk '{\n print $1\n}'\nafter=1\n"
  var s = createSynEdit(Font(1))
  s.lang = fileExtToLanguage(".sh")
  s.setText(sh)
  render(s, area, false)
  check "sh: a comment line", s.styleAt("note", sh) == TokenClass.Comment
  check "sh: keywords", s.styleAt("for", sh) == TokenClass.Keyword and
    s.styleAt("done", sh) == TokenClass.Keyword
  check "sh: a trailing comment", s.styleAt("count", sh) == TokenClass.Comment
  check "sh: # inside a word is not a comment", s.styleAt("b\n", sh) != TokenClass.Comment
  check "sh: a double-quoted string", s.styleAt("file", sh) == TokenClass.StringLit
  check "sh: its $variables stand out", s.styleAt("$f", sh) == TokenClass.Preprocessor and
    s.styleAt("${HOME}", sh) == TokenClass.Preprocessor
  check "sh: the string goes on after one", s.styleAt(" and", sh) == TokenClass.StringLit
  check "sh: single quotes are literal", s.styleAt("$x", sh) == TokenClass.StringLit
  check "sh: an assignment", s.styleAt("n=", sh) == TokenClass.Key
  check "sh: a '...' string spans lines", s.styleAt("print", sh) == TokenClass.StringLit
  check "sh: and ends", s.styleAt("after", sh) == TokenClass.Key
  const org = "#+begin_src sh\nfor x in a; do echo \"$x\"; done\n#+end_src\n"
  var o = createSynEdit(Font(1))
  o.lang = langOrg
  o.setText(org)
  render(o, area, false)
  check "an org sh block is colored as shell", o.styleAt("for", org) == TokenClass.Keyword and
    o.styleAt("$x", org) == TokenClass.Preprocessor

block caret_far_below:
  # vim's G from the top of a long buffer: the view follows the caret down
  # (it used to walk one screen and then give up, leaving the view at the top).
  var s = createSynEdit(Font(1))
  s.lang = langNim
  var text = ""
  for i in 0 ..< 500: text.add "line " & $i & "\n"
  s.setText(text)
  let area = rect(0, 0, 400, 320)              # 20 rows of 16 px
  render(s, area, true)
  s.moveCaret(s.lineStart(499))
  render(s, area, true)
  check "caret far below: the view scrolls to it",
    s.firstLine > 400 and s.firstLine <= 499
  check "caret far below: the caret line is in the view", s.firstLine + 20 > 499
  s.moveCaret(0)
  render(s, area, true)
  check "and back to the top", s.firstLine == 0

if fails > 0:
  echo "test_synedit_render: ", fails, " FAILED"
  quit(1)
echo "test_synedit_render: all assertions passed"
