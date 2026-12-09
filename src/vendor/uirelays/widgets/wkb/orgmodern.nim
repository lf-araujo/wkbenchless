## Included by synedit.nim: org-modern-style labels in org buffers -- a
## headline's TODO keyword, its [#A] priority and its :tags:, and timestamps,
## drawn as rounded pills (`cfPill`; `drawToken` paints them). The markup
## around them (brackets, colons) is hidden, as org-modern does. Heading
## stars, list bullets, checkboxes, `-----` rules and the start of a progress
## cookie are drawn as symbols instead (`cfGlyph`; `orgGlyph` picks one), all
## ones the editor's font has (Hack has no U+2610 ballot boxes). Source blocks
## are left alone. wkbenchless only; kept out of synedit.nim so a sync with
## focim stays small.

from std/math import sqrt, round

const
  OrgTodoOpen* = ["TODO", "NEXT", "STARTED", "WAITING", "HOLD", "PROJ"]
    ## keywords of an open item (the agenda lists these)
  OrgTodoDone* = ["DONE", "CANCELLED", "CANCELED", "KILL"]
    ## keywords of a closed one

proc pillCells(s: var SynEdit; a, b: int; tc: TokenClass) =
  for k in a .. b:
    s.setCellStyle(k, tc)
    s.addCellFlags(k, {cfPill})

proc todoClass(word: string): TokenClass =
  ## A keyword's pill colour: open ones red (waiting / held ones yellow),
  ## closed ones grey.
  if word in ["WAITING", "HOLD"]: TokenClass.Yellow
  elif word in OrgTodoDone: TokenClass.Comment
  else: TokenClass.Red

const
  OrgStars = ["\u25C9", "\u25CB", "\u25C8", "\u25C7"]   ## ◉ ○ ◈ ◇ by level
  OrgPies = ["\u25CB", "\u25D4", "\u25D1", "\u25D5", "\u25CF"]  ## ○ ◔ ◑ ◕ ●

proc cookieFraction(s: SynEdit; i: int): float =
  ## How complete the progress cookie at `i` (its `[`) says it is: [2/4], [50%].
  var a, b = 0
  var j = i + 1
  while j < s.len and s[j] in Digits:
    a = a * 10 + (ord(s[j]) - ord('0')); inc j
  if j < s.len and s[j] == '%': return clamp(a / 100, 0.0, 1.0)
  inc j                                   # the '/'
  while j < s.len and s[j] in Digits:
    b = b * 10 + (ord(s[j]) - ord('0')); inc j
  if b == 0: 0.0 else: clamp(a / b, 0.0, 1.0)

proc orgGlyph(s: SynEdit; i: int): string =
  ## The symbol a `cfGlyph` cell draws in place of its character.
  let c = s[i]
  let prev = if i > 0: s[i - 1] else: '\L'
  let next = if i + 1 < s.len: s[i + 1] else: '\L'
  case c
  of '*':
    var a = i
    while a > 0 and s[a - 1] == '*': dec a
    if a == 0 or s[a - 1] == '\L':       # a headline: leading stars blank
      if next == '*': " " else: OrgStars[(i - a) mod OrgStars.len]
    else: "\u2022"                        # • an indented `*` list bullet
  of '-':
    if prev == '[': "\u25EB"              # ◫ a partly done checkbox
    elif prev == '-' or next == '-': "\u2500"   # ─ a horizontal rule
    else: "\u2013"                        # – a `-` list bullet
  of '+': "\u25E6"                        # ◦
  of ' ': "\u25A1"                        # □ an open checkbox
  of 'X', 'x': "\u22A0"                   # ⊠ a ticked one
  of '[':                                 # a progress cookie's pie
    let f = s.cookieFraction(i)
    if f <= 0.0: OrgPies[0]
    elif f >= 1.0: OrgPies[4]
    elif f < 0.375: OrgPies[1]
    elif f < 0.625: OrgPies[2]
    else: OrgPies[3]
  else: $c

proc styleOrgCookies(s: var SynEdit; lineStart, lineEnd: int) =
  ## [2/4] / [50%] in a headline or list item: a pie, then the count as a
  ## label -- grey once complete, as a DONE keyword is.
  var j = lineStart
  while j < lineEnd:
    if s[j] == '[' and cfHidden notin s.getCell(j).f:
      var q = j + 1
      while q < lineEnd and s[q] in Digits: inc q
      var ok = false
      if q < lineEnd and s[q] == '%' and q > j + 1:
        inc q
        ok = q < lineEnd and s[q] == ']'
      elif q < lineEnd and s[q] == '/':
        inc q
        while q < lineEnd and s[q] in Digits: inc q
        ok = q < lineEnd and s[q] == ']'
      if ok:
        let tc = if s.cookieFraction(j) >= 1.0: TokenClass.Comment
                 else: TokenClass.Yellow
        s.setCellStyle(j, tc)
        s.addCellFlags(j, {cfGlyph})
        s.pillCells(j + 1, q - 1, tc)
        s.addCellFlags(q, {cfHidden})
        j = q + 1
        continue
    inc j

proc styleOrgRule(s: var SynEdit; lineStart, lineEnd: int): bool =
  ## `-----` (five or more dashes alone on a line): one unbroken line.
  var a = lineStart
  while a < lineEnd and s[a] in {' ', '\t'}: inc a
  var b = a
  while b < lineEnd and s[b] == '-': inc b
  var e = b
  while e < lineEnd and s[e] in {' ', '\t'}: inc e
  if b - a < 5 or e != lineEnd: return false
  for k in a ..< b:
    s.setCellStyle(k, TokenClass.Comment)
    s.addCellFlags(k, {cfGlyph})
  true

proc styleOrgListItem(s: var SynEdit; lineStart, lineEnd: int): bool =
  ## `- item`, `+ item`, `  * item`, `1. item`: the bullet as a symbol, and
  ## a `[ ]` / `[-]` / `[X]` checkbox after it as a box.
  var b = lineStart
  while b < lineEnd and s[b] in {' ', '\t'}: inc b
  if b >= lineEnd: return false
  var e = -1                              # the bullet's last character
  if s[b] in {'-', '+'} or (s[b] == '*' and b > lineStart):
    e = b
  elif s[b] in Digits:
    var d = b
    while d < lineEnd and s[d] in Digits: inc d
    if d < lineEnd and s[d] in {'.', ')'}: e = d
  if e < 0 or not (e + 1 == lineEnd or s[e + 1] == ' '): return false
  if e == b and s[b] in {'-', '+', '*'}:
    s.addCellFlags(b, {cfGlyph})
  let c = e + 2                           # a checkbox right after "- "
  if c + 2 < lineEnd and s[c] == '[' and s[c + 2] == ']' and
     s[c + 1] in {' ', 'X', 'x', '-'} and
     (c + 3 == lineEnd or s[c + 3] == ' '):
    s.addCellFlags(c, {cfHidden})
    s.addCellFlags(c + 2, {cfHidden})
    s.addCellFlags(c + 1, {cfGlyph})
    s.setCellStyle(c + 1, case s[c + 1]
                          of ' ': TokenClass.Keyword
                          of '-': TokenClass.Yellow
                          else: TokenClass.Comment)
  true

proc styleOrgTimestamps(s: var SynEdit; lineStart, lineEnd: int) =
  ## <2026-12-03 Thu> / [2026-12-03 Thu 10:00]: a pill, brackets hidden.
  var j = lineStart
  while j + 11 < lineEnd:
    if s[j] in {'<', '['} and s[j + 1] in Digits and s[j + 2] in Digits and
       s[j + 3] in Digits and s[j + 4] in Digits and s[j + 5] == '-' and
       not (cfHidden in s.getCell(j).f):
      let close = if s[j] == '<': '>' else: ']'
      var q = j + 6
      while q < lineEnd and s[q] != close and s[q] notin {'<', '['}: inc q
      if q < lineEnd and s[q] == close:
        s.addCellFlags(j, {cfHidden})
        s.addCellFlags(q, {cfHidden})
        s.pillCells(j + 1, q - 1, TokenClass.DecNumber)
        j = q + 1
        continue
    inc j

proc styleOrgHeadline(s: var SynEdit; lineStart, lineEnd: int) =
  ## `** TODO [#A] Title  :tag1:tag2:` -- keyword, priority, tags as pills.
  var k = lineStart
  while k < lineEnd and s[k] == '*': inc k
  if k == lineStart or k >= lineEnd or s[k] != ' ': return
  for j in lineStart ..< k: s.addCellFlags(j, {cfGlyph})   # ◉ ○ ◈ ◇
  var w = k
  while w < lineEnd and s[w] == ' ': inc w
  # the TODO keyword
  var e = w
  while e < lineEnd and s[e] in {'A'..'Z', '-'}: inc e
  if e > w and (e == lineEnd or s[e] == ' '):
    var word = ""
    for j in w ..< e: word.add s[j]
    if word in OrgTodoOpen or word in OrgTodoDone:
      s.pillCells(w, e - 1, todoClass(word))
      w = e
      while w < lineEnd and s[w] == ' ': inc w
  # the priority cookie
  if w + 3 < lineEnd and s[w] == '[' and s[w + 1] == '#' and s[w + 3] == ']':
    let tc = case s[w + 2]
             of 'A': TokenClass.Red
             of 'B': TokenClass.Yellow
             else: TokenClass.Green
    s.addCellFlags(w, {cfHidden}); s.addCellFlags(w + 1, {cfHidden})
    s.addCellFlags(w + 3, {cfHidden})
    s.pillCells(w + 2, w + 2, tc)
  # trailing tags :a:b:
  var t = lineEnd - 1
  while t > k and s[t] in {' ', '\t'}: dec t
  if t > k and s[t] == ':':
    var u = t - 1
    while u > k and s[u] notin {' ', '\t'}: dec u
    if s[u] in {' ', '\t'} and s[u + 1] == ':' and u + 1 < t:
      var ok = true
      for j in u + 1 .. t:
        if s[j] notin {'a'..'z', 'A'..'Z', '0'..'9', '_', '@', '#', '%', ':'}:
          ok = false; break
      if ok:
        var j = u + 1
        while j <= t:
          if s[j] == ':':
            s.addCellFlags(j, {cfHidden}); inc j
          else:
            let a = j
            while j <= t and s[j] != ':': inc j
            s.pillCells(a, j - 1, TokenClass.Directive)

proc styleOrgModern(s: var SynEdit; first, last: int) =
  ## The org-modern pass over lines first..last (after links and emphasis).
  var pos = first
  while pos > 0 and s[pos - 1] != '\L': dec pos
  while pos <= last:
    let lineStart = pos
    var lineEnd = pos
    while lineEnd <= last and s[lineEnd] != '\L': inc lineEnd
    if not s.inSrcBlock(lineStart):
      if s[lineStart] == '*':
        s.styleOrgHeadline(lineStart, lineEnd)
        s.styleOrgCookies(lineStart, lineEnd)
      elif s.styleOrgRule(lineStart, lineEnd): discard
      elif s.styleOrgListItem(lineStart, lineEnd):
        s.styleOrgCookies(lineStart, lineEnd)
      s.styleOrgTimestamps(lineStart, lineEnd)
    pos = lineEnd + 1

proc fillPill(r: Rect; c: Color) =
  ## A rounded rectangle (radius: half its height, at most 6 px), from rows.
  let rad = min(6, min(r.w, r.h) div 2)
  if rad <= 0: fillRect(r, c); return
  fillRect(rect(r.x, r.y + rad, r.w, r.h - 2 * rad), c)
  for i in 0 ..< rad:
    let dy = float(rad - i) - 0.5
    let inset = int(round(float(rad) - sqrt(max(0.0, float(rad * rad) - dy * dy))))
    fillRect(rect(r.x + inset, r.y + i, r.w - 2 * inset, 1), c)
    fillRect(rect(r.x + inset, r.y + r.h - 1 - i, r.w - 2 * inset, 1), c)
