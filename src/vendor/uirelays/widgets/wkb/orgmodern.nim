## Included by synedit.nim: org-modern-style labels in org buffers -- a
## headline's TODO keyword, its [#A] priority and its :tags:, and timestamps,
## drawn as rounded pills (`cfPill`; `drawToken` paints them). The markup
## around them (brackets, colons) is hidden, as org-modern does. wkbenchless
## only; kept out of synedit.nim so a sync with focim stays small.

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
      if s[lineStart] == '*': s.styleOrgHeadline(lineStart, lineEnd)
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
