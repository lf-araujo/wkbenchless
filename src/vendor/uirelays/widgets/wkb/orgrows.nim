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
# The headings the top of the view sits under, for the breadcrumb strip the
# host draws under its header bar (it names the file there too).

proc prevLineStart(s: SynEdit; p: int): int =
  ## Where the line before the one starting at `p` begins (`p` > 0).
  result = p - 1
  while result > 0 and s[result - 1] != '\L': dec result

proc enclosingHeadings(s: SynEdit; top: int): seq[int] =
  ## Line starts of the headings that enclose the line starting at `top`,
  ## outermost first -- each a level above the next -- the line itself
  ## included when it is a heading.
  var need = high(int)
  let own = headingLevel(s, top)
  if own > 0:
    result.add top
    need = own
  var p = top
  while p > 0 and need > 1:
    p = s.prevLineStart(p)
    let lv = headingLevel(s, p)
    if lv > 0 and lv < need:
      result.insert(p, 0)
      need = lv

proc headingPathAtTop*(s: var SynEdit): seq[int] =
  ## The headings (line starts, outermost first) the first line of the view
  ## sits under, in an org / Markdown buffer. Cached per view position and
  ## edit: the walk up the buffer is not something to repeat each frame.
  if s.lang notin {langOrg, langMarkdown}: return @[]
  let top = s.firstLineOffset.int
  if s.stickyKey == (top, s.version): return s.stickyPath
  s.stickyKey = (top, s.version)
  s.stickyPath = s.enclosingHeadings(top)
  s.stickyPath

proc lineTextAt*(s: SynEdit; pos: int): string =
  ## The text of the line starting at `pos`.
  var e = pos
  while e < s.len and s[e] != '\L': inc e
  for k in pos ..< e: result.add s[k]

proc goToHeading*(s: var SynEdit; pos: int) =
  ## The caret to the line starting at `pos`, and that line to the top.
  s.gotoPos(pos)
  s.setFirstLine(s.currentLine.int)

