## Included by synedit.nim: big Org headings and captions. wkbenchless only; kept out of
## that file so a sync with focim stays small.

proc headingLevel(s: SynEdit; i: int): int =
  ## The size step of the row at `i`: -1 for org #+title / #+author, the
  ## level of an org `*` headline or a Markdown `#` heading, 0 otherwise.
  if s.lang notin {langOrg, langMarkdown}: return 0
  var t = ""
  var j = i
  while j < s.len and s[j] != '\L' and t.len < 12:
    t.add s[j]; inc j
  let ls = t.strip(leading = true, trailing = false).toLowerAscii
  if s.lang == langMarkdown:
    # Markdown/Rmd ATX headings (# / ## / ###). Exclude '#' inside a code chunk
    # (```{r}), where R comments also start with '#'.
    if ls.len == 0 or ls[0] != '#' or s.inSrcBlock(i): return 0
    var k = 0
    while k < ls.len and ls[k] == '#': inc k
    return k
  if ls.startsWith("#+title") or ls.startsWith("#+author"): return -1
  if not isOrgHeadlineText(t): return 0        # `*+ ` headline, not `*bold*`
  var k = 0
  while k < t.len and t[k] == '*': inc k
  k

proc isCaptionLine(s: SynEdit; i: int): bool =
  ## org #+caption: lines render a touch larger (captionFont).
  if s.lang != langOrg: return false
  var t = ""
  var j = i
  while j < s.len and s[j] != '\L' and t.len < 12:
    t.add s[j]; inc j
  t.strip(leading = true, trailing = false).toLowerAscii.startsWith("#+caption")

proc rowFont(s: SynEdit; i: int): Font =
  ## Taller rows, bigger glyphs: the title largest, then each heading level a
  ## step smaller, down to the body size.
  let lv = headingLevel(s, i)
  if lv == -1: s.bigFont
  elif lv > 0:
    if s.headingFonts[0].int == 0: s.bigFont          # the host gave no steps
    elif lv <= s.headingFonts.len: s.headingFonts[lv - 1]
    else: s.font
  elif isCaptionLine(s, i) and s.captionFont.int != 0: s.captionFont
  else: s.font

proc applyReadingMargin(s: SynEdit; i: int; dim: var Rect; baseX, fullEndX: int) =
  ## Prose sits in a centered column; code blocks and tables span the full width
  ## (baseX..fullEndX) so wide content isn't cramped.
  let wide = s.readingMargin <= 0 or s.inSrcBlock(i) or
             isTableLine(s, i) or isImageLine(s, i)
  let lm = if wide: 0 else: s.readingMargin
  dim.x = baseX + lm
  dim.w = fullEndX - lm

proc skipFoldedBody(s: SynEdit; fold: Slice[int]; endX, lineY: int; i: var int;
                    renderLine: var Natural) =
  ## Mark the collapsed block and hop the buffer/line cursors past its body.
  discard drawText(s.font, endX - 60, lineY, "\u25b8 \u22ef",
                   s.theme.lineNumColor, s.srcBlockBg)
  var skipped = 0
  var j = i
  while j <= fold.b:
    if s[j] == '\L': inc skipped
    inc j
  i = fold.b + 1
  renderLine = (renderLine.int + skipped).Natural

proc drawGhostText(s: SynEdit; endX: int) =
  ## Copilot inline completion: greyed text after the cursor.
  if s.ghostText.len > 0 and s.cursorDim.h > 0:
    let gx = s.cursorDim.x
    let gy = s.cursorDim.y
    if gx + textWidth(s.font, s.ghostText) <= endX:
      discard drawText(s.font, gx, gy, s.ghostText, s.theme.lineNumColor, s.theme.bg)

# ---------------------------------------------------------------------------
# Sticky headings: the headings the top of the view sits under stay pinned
# above it, outermost first, so a long section still says where it is.
# ---------------------------------------------------------------------------

const MaxStickyRows = 3

proc prevLineStart(s: SynEdit; p: int): int =
  ## Where the line before the one starting at `p` begins (`p` > 0).
  result = p - 1
  while result > 0 and s[result - 1] != '\L': dec result

proc enclosingHeadings(s: SynEdit; top: int): seq[int] =
  ## Line starts of the headings that enclose the line starting at `top`,
  ## outermost first -- each a level above the next. The line itself, if it
  ## is a heading, is not among them: it is on screen already.
  var need = high(int)
  var p = top
  while p > 0 and need > 1:
    p = s.prevLineStart(p)
    let lv = headingLevel(s, p)
    if lv > 0 and lv < need:
      result.insert(p, 0)
      need = lv

proc lineAfter(s: SynEdit; p: int; n: int): int =
  ## The start of the line `n` lines below the one starting at `p`.
  result = p
  for _ in 1 .. n:
    while result < s.len and s[result] != '\L': inc result
    if result >= s.len: return
    inc result

proc stickyHeadingsAt(s: var SynEdit; top: int): seq[int] =
  ## The pinned headings for a view whose first line starts at `top`. They
  ## cover the rows they are drawn over, so what they name is the section
  ## of the first line still showing below them. Cached per view position
  ## and edit: the walk up the buffer is not something to repeat each frame.
  if s.stickyKey == (top, s.version): return s.stickyPath
  var path = s.enclosingHeadings(top)
  for _ in 1 .. 3:                     # settles in a step or two
    let shown = min(path.len, MaxStickyRows)
    let next = s.enclosingHeadings(s.lineAfter(top, shown))
    if next == path: break
    path = next
  if path.len > MaxStickyRows: path = path[^MaxStickyRows .. ^1]   # innermost
  s.stickyKey = (top, s.version)
  s.stickyPath = path
  path

proc clickStickyHeading(s: var SynEdit; area: Rect) =
  ## A click on a pinned heading goes to it: the caret to its start and the
  ## heading to the top of the view. Checked before the pass, which would
  ## otherwise hand the click to the text hidden underneath.
  if s.clicks == 0 or s.stickyRows.len == 0 or s.stickyArea != area: return
  if s.mouseX < area.x or s.mouseX >= area.x + area.w: return
  for r in s.stickyRows:
    if s.mouseY >= r.y and s.mouseY < r.y + r.h:
      s.cursor = r.pos.Natural
      s.setCurrentLine()
      s.clicks = 0
      s.selected = (-1, -1)
      s.mouseDragging = false
      s.cursorMoved()
      s.setFirstLine(s.currentLine.int)
      s.stickyRows.setLen 0
      return

proc drawStickyHeadings(s: var SynEdit; area: Rect;
                        edgeX, baseX, fullEndX, py: int) =
  ## Draw the pinned headings over the top rows, each as the row it is, and
  ## a rule under them. Rows that would cover the caret are left out.
  s.stickyRows.setLen 0
  s.stickyArea = area
  if not s.stickyHeadings or s.lang notin {langOrg, langMarkdown} or
     s.firstLineOffset == 0:
    return
  let path = s.stickyHeadingsAt(s.firstLineOffset.int)
  if path.len == 0: return
  let caretY = if s.cursorDim.h > 0: s.cursorDim.y else: high(int)
  let savedFont = s.font
  let savedDim = s.cursorDim
  let savedClicks = s.clicks
  s.clicks = 0
  let top = area.y + py
  let lineH = max(1, fontLineSkip(s.font))
  proc rowEdge(y: int): int =
    ## The overlay ends on a text row's edge: no half-hidden row peeks out.
    top + (y - top + lineH - 1) div lineH * lineH
  var y = top
  for pos in path:
    let f = s.rowFont(pos)
    let h = fontLineSkip(f)
    if rowEdge(y + h) > caretY or y + h > area.y + area.h - h: break
    fillRect(rect(area.x, y, edgeX - area.x + 1, h), s.theme.bg)
    var d = rect(baseX, y, fullEndX, y + h)
    s.applyReadingMargin(pos, d, baseX, fullEndX)
    s.font = f
    discard s.drawTextLine(pos, d, blink = false)
    s.font = savedFont
    s.stickyRows.add (y, h, pos)
    inc y, h
  s.cursorDim = savedDim
  s.clicks = savedClicks
  if s.stickyRows.len > 0:
    let bottom = rowEdge(y)
    if py > 0: fillRect(rect(area.x, area.y, edgeX - area.x + 1, py), s.theme.bg)
    if bottom > y: fillRect(rect(area.x, y, edgeX - area.x + 1, bottom - y), s.theme.bg)
    s.stickyRows[^1].h += bottom - y          # the gap clicks as the last heading
    fillRect(rect(area.x, bottom - 1, edgeX - area.x + 1, 1), s.theme.lineNumColor)
