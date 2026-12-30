## wkbcrumbs -- the breadcrumb strip under the header bar: where the view
## is, as `~ › D › O › P › 2024-VETSA › 2025-CLPM…217.org › Methods › Models`.
## The folders as the status bar used to show them (the home folder `~`, each
## folder but the last cut to its first letter), the file, then the headings
## the top of the view sits under. Too long for the window, it gives way in
## steps: the file name shortened in its middle, the folders folded into `…`,
## the outer headings shortened, then left out. Pure: the host measures and
## draws (wkbenchless.nim), the editor finds the headings (orgrows.nim).

import std/[strutils, unicode]

type
  CrumbKind* = enum ckRoot, ckFolder, ckFile, ckHeading, ckGap
  Crumb* = object
    kind*: CrumbKind
    text*: string       ## as shown
    target*: string     ## the folder (ckRoot / ckFolder) or file (ckFile)
    pos*: int           ## the heading's line start (ckHeading)

const
  Sep* = " \xE2\x80\xBA "          ## " › "
  Ellipsis* = "\xE2\x80\xA6"       ## "…"
  FileKeep = 17                    ## runes of a file name before it is shortened
  HeadingKeep = 16                 ## runes of an outer heading once shortened

proc firstLetter(part: string): string =
  ## A folder cut to its first letter (a leading dot kept: `.config` -> `.c`).
  if part.len == 0: return ""
  if part[0] == '.' and part.len > 1: return "." & $part.runeAt(1)
  $part.runeAt(0)

proc pathCrumbs*(path, home: string): seq[Crumb] =
  ## The folders and the file of `path`, each with the folder it opens.
  if path.len == 0: return
  let p = path.replace('\\', '/')
  var h = home.replace('\\', '/')
  if h.len > 1 and h.endsWith('/'): h.setLen(h.len - 1)
  var rest = p
  var base = ""                    # the folder reached so far
  if h.len > 0 and p.startsWith(h & "/"):
    result.add Crumb(kind: ckRoot, text: "~", target: h)
    rest = p[h.len + 1 .. ^1]
    base = h
  elif p.startsWith("/"):
    result.add Crumb(kind: ckRoot, text: "/", target: "/")
    rest = p[1 .. ^1]
    base = ""
  let absolute = p.startsWith("/")
  let parts = rest.split('/')
  for i, part in parts:
    if part.len == 0: continue
    base = if base.len > 0: base & "/" & part
           elif absolute: "/" & part
           else: part
    if i == parts.high:
      result.add Crumb(kind: ckFile, text: part, target: base)
    else:
      let last = i == parts.high - 1
      result.add Crumb(kind: ckFolder, text: (if last: part else: firstLetter(part)),
                       target: base)

proc headingTitle*(line: string): string =
  ## A heading line as a crumb: no stars / hashes, no tags, links by their
  ## description.
  var t = line.strip(trailing = false)
  var i = 0
  while i < t.len and t[i] in {'*', '#'}: inc i
  t = t[i .. ^1].strip()
  # trailing :tags:
  if t.endsWith(":"):
    let sp = t.rfind(' ')
    if sp > 0 and t[sp + 1] == ':' and ' ' notin t[sp + 1 .. ^1]:
      t = t[0 ..< sp].strip()
  # [[target][desc]] -> desc, [[target]] -> target
  var o = ""
  var k = 0
  while k < t.len:
    if t.continuesWith("[[", k):
      let close = t.find("]]", k + 2)
      if close > 0:
        let inner = t[k + 2 ..< close]
        let mid = inner.find("][")
        o.add (if mid >= 0: inner[mid + 2 .. ^1] else: inner)
        k = close + 2
        continue
    o.add t[k]
    inc k
  o.strip()

proc shorten*(s: string; keep: int): string =
  ## `s` cut to `keep` runes, ending in `…`.
  if s.runeLen <= keep: return s
  s.runeSubStr(0, max(1, keep - 1)).strip(leading = false) & Ellipsis

proc shortenMiddle*(name: string; keep = FileKeep): string =
  ## A file name shortened in its middle, its extension kept:
  ## `2025-CLPM-Z-ptau217.org` -> `2025-CLPM…217.org`.
  if name.runeLen <= keep: return name
  let dot = name.rfind('.')
  let (stem, ext) = if dot > 0: (name[0 ..< dot], name[dot .. ^1]) else: (name, "")
  let room = max(4, keep - ext.runeLen - 1)
  let tail = max(2, room div 4)
  let head = max(2, room - tail)
  stem.runeSubStr(0, head) & Ellipsis & stem.runeSubStr(stem.runeLen - tail) & ext

proc crumbsWidth*(cs: seq[Crumb]; measure: proc(s: string): int; pad: int): int =
  ## The strip's width: each crumb with `pad` on both sides, separators between.
  for i, c in cs:
    result += measure(c.text) + 2 * pad
    if i > 0: result += measure(Sep)

proc fitCrumbs*(cs: seq[Crumb]; avail: int; measure: proc(s: string): int;
                pad: int): seq[Crumb] =
  ## `cs` made to fit `avail` pixels, giving way step by step.
  result = cs
  template fits(): bool = crumbsWidth(result, measure, pad) <= avail
  if fits(): return
  for c in result.mitems:                       # 1. the file name
    if c.kind == ckFile: c.text = shortenMiddle(c.text)
  if fits(): return
  var folders = 0                               # 2. the folders into one `…`
  for c in result:
    if c.kind == ckFolder: inc folders
  if folders > 1:
    var o: seq[Crumb]                           # (the last one, the project, stays)
    var seen = 0
    for c in result:
      if c.kind == ckFolder:
        inc seen
        if seen == 1: o.add Crumb(kind: ckGap, text: Ellipsis)
        if seen == folders: o.add c
      else: o.add c
    result = o
  if fits(): return
  var hs: seq[int]                              # 3. outer headings shortened
  for i, c in result:
    if c.kind == ckHeading: hs.add i
  for k in 0 ..< max(0, hs.len - 1):
    result[hs[k]].text = shorten(result[hs[k]].text, HeadingKeep)
    if fits(): return
  while true:                                   # 4. outer headings left out
    var first = -1
    var n = 0
    for i, c in result:
      if c.kind == ckHeading:
        if first < 0: first = i
        inc n
    if n <= 1: break
    if first > 0 and result[first - 1].kind == ckGap:
      result.delete(first)
    else:
      result[first] = Crumb(kind: ckGap, text: Ellipsis)
    if fits(): return
  var o: seq[Crumb]                             # 5. the folders left out
  for c in result:
    if c.kind notin {ckRoot, ckFolder, ckGap}: o.add c
  result = o
  if fits(): return
  for c in result.mitems:                       # 6. what remains, shortened
    if c.kind == ckHeading: c.text = shorten(c.text, HeadingKeep)
    if c.kind == ckFile: c.text = shortenMiddle(c.text, 12)
