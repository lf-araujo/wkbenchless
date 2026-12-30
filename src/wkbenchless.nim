## wkbenchless: a pure-Nim, custom-rendered literate editor (org-babel + LSP +
## interactive sessions) on uirelays, targeting Windows/macOS/Linux. A native,
## deeply Nim-configurable "workbench-less" alternative to heavier IDEs.
##
## This module is the HOST: it owns the window, fonts, the NIF layout and the
## main event loop. The editor model lives in wkbcore (shared with user
## config); wkbconfig is the user's own Nim configuration.

import uirelays
import uirelays/layout
import wkbcore
import wkbcrumbs          # the breadcrumb strip under the header bar
import wkbconfig           # the built-in defaults; the user's own is config.nim
import wkbextensions
import wkbagent           # agent verbs: symbols, find-symbol, check, build, nim-run ...
import wkbpkg             # package manager: channels, package-install / -remove / ...
import wkbnativeconfig     # config.nim, compiled to a cached library
when defined(wkbVmConfig):
  import wkbvmconfig   # its fallback where it cannot be compiled
  import wkbnimvm      # `nim-vm`: a nimteractive block in the VM (no libtcc)
when defined(wkbNimc): import wkbnimc   # `config-build`: Nim + libtcc inside the editor
import wkbdesktop
import wkbheaderbar      # the header bar: layout and hit-testing
import wkbmenubar        # the menus in the system's (global) menu bar
import wkbagenda         # the project's open TODOs, in place of the scratch
import wkbdelegate       # `ctl delegate` -> claude -p: limits, report, ledger
import wkbdispatch       # agenda items -> 3code, one worktree each
import wkbpty
import wkbctrl
import wkbctlclient       # `wkbenchless ctl <verb>`: the control client
import nimhost            # `wkbenchless nim-host`: the warm nimteractive session
import warmnimbuild       # `wkbenchless warmnim-build`: its warm compiler, built on demand
import std/[os, tables, strutils, math, sets]
from std/times import epochTime   # blink pacing for the redraw gate

const fontPath =
  when defined(windows): "C:/Windows/Fonts/consola.ttf"
  elif defined(macosx): "/System/Library/Fonts/Menlo.ttc"
  else: "/usr/share/fonts/truetype/hack/Hack-Regular.ttf"

proc facePath(suffix: string): string =
  ## The bold/italic sibling of `fontPath` if it exists, else the regular font
  ## (so emphasis degrades to plain rather than failing to open).
  let cand = fontPath.replace("-Regular", "-" & suffix)
  if cand != fontPath and fileExists(cand): cand else: fontPath

const layoutBare =                         # no session yet: just the editor
  "(layout (editor) (divS (px 2)) (status (lines 1)))"

# The bottom (session) pane and the src-mode side column are user-resizable, so
# their sizes arrive as pixels and the layout string is rebuilt whenever a
# divider is dragged. The draggable dividers are divH1 (editor/session split),
# divH2 (objects/help split) and divV (width of the objects/help column). divS
# (above the status bar) stays a plain separator.
proc layoutPlainStr(sessionH: int): string =   # a session exists
  "(layout (editor) (divH1 (px 2)) (session (px " & $sessionH & "))" &
  " (divS (px 2)) (status (lines 1)))"

proc layoutSrcStr(sessionH, rightW, objectsH: int): string =   # 4-quadrant src env
  "(layout" &
  "  (cols" &
  "    (rows (editor (stretch 3)) (divH1 (px 2)) (session (px " & $sessionH & ")))" &
  "    (divV (px 2))" &
  "    (rows (px " & $rightW & ") (objects (px " & $objectsH & ")) (divH2 (px 2)) (help (stretch 1))))" &
  "  (divS (px 2))" &
  "  (status (lines 1)))"

const dividerNames = ["divH1", "divH2", "divV", "divS"]
const welcomeOrg = staticRead("welcome.org")   ## the scratch buffer's welcome page
  ## (in src/, so a nimble install carries it and M-x rebuild there embeds it too)

proc langIdOf(ext: string): string =
  ## The LSP languageId for a file extension ("" = none).
  case ext.toLowerAscii
  of ".nim", ".nims": "nim"
  of ".py", ".pyw": "python"
  of ".r": "r"
  of ".c", ".h": "c"
  of ".cpp", ".cxx", ".hpp": "cpp"
  of ".js": "javascript"
  else: ""

proc langLabel(app: App): string =
  ## The status line's language tag, Sublime-style ("Org", "Nim", "R" ...).
  case app.ed.lang
  of langOrg: "Org"
  of langNim: "Nim"
  of langPython: "Python"
  of langR: "R"
  of langBash: "Shell"
  of langRust: "Rust"
  of langMarkdown: "Markdown"
  of langJs: "JavaScript"
  of langC: "C"
  of langCpp: "C++"
  of langCsharp: "C#"
  of langJava: "Java"
  of langXml: "XML"
  of langHtml: "HTML"
  of langConsole: "Console"
  else:
    if app.docLang.len > 0: app.docLang.capitalizeAscii
    elif app.filePath.len > 0: splitFile(app.filePath).ext.strip(chars = {'.'}).toUpperAscii
    else: "Text"

proc fitText(font: Font; s: string; maxPx: int): string =
  ## Middle-ellipsize S to fit MAXPX pixels in FONT, keeping head + tail (so a
  ## long file name shows its distinguishing prefix and its extension).
  ## Prevents palette rows / the dir prompt from overflowing the box.
  if maxPx <= 0: return ""
  if measureText(font, s).w <= maxPx: return s
  const ell = "\u2026"
  var head = s.len div 2
  var tail = s.len - head
  while head + tail > 0:
    let cand = s[0 ..< head] & ell & s[s.len - tail ..< s.len]
    if measureText(font, cand).w <= maxPx: return cand
    if head >= tail and head > 0: dec head
    elif tail > 0: dec tail
    else: break
  ell

proc fitText(app: App; s: string; maxPx: int): string =
  fitText(app.font, s, maxPx)            # in the editor's font

# --- hand-drawn toolbar icons ------------------------------------------------
# The toolbar font is a monospace coding font (Hack/Consolas/Menlo) with no glyph
# fallback, so folder/save/find pictographs and emoji don't exist there. Draw the
# icons as vector shapes (fillRect/drawLine/drawPoint) -- the same approach as the
# [☰] menu -- so they look identical on Linux, macOS and Windows.

proc icoH(x, y, w: int; c: Color) = fillRect(rect(x, y, max(1, w), 1), c)
proc icoV(x, y, h: int; c: Color) = fillRect(rect(x, y, 1, max(1, h)), c)
proc icoBox(x, y, w, h: int; c: Color) =        # 1px rectangle outline
  icoH(x, y, w, c); icoH(x, y + h - 1, w, c)
  icoV(x, y, h, c); icoV(x + w - 1, y, h, c)
proc icoRing(cx, cy, r: int; c: Color) =        # midpoint-circle outline
  var x = r; var y = 0; var err = 1 - r
  while x >= y:
    for (px, py) in [(cx+x, cy+y), (cx+y, cy+x), (cx-y, cy+x), (cx-x, cy+y),
                     (cx-x, cy-y), (cx-y, cy-x), (cx+y, cy-x), (cx+x, cy-y)]:
      drawPoint(px, py, c)
    inc y
    if err < 0: err += 2 * y + 1
    else: (dec x; err += 2 * (y - x) + 1)

proc iconOrigin(r: Rect; s: int): (int, int) =
  (r.x + (r.w - s) div 2, r.y + (r.h - s) div 2)

proc drawOpenIcon(r: Rect; c: Color) =          # a folder with a tab
  const s = 14
  let (ix, iy) = iconOrigin(r, s)
  icoH(ix, iy + 1, 7, c)                         # tab top
  icoV(ix + 7, iy + 1, 2, c)                     # tab right edge
  icoBox(ix, iy + 3, s, s - 4, c)                # folder body

proc fillRounded(r: Rect; rad: int; c: Color) =
  ## A rectangle with rounded corners (a pill when `rad` is half its height),
  ## from one-pixel rows: the header bar's tabs and buttons, in the style of
  ## Merenda's document tabs and GNOME's header bars.
  let rad = min(rad, min(r.w, r.h) div 2)
  if rad <= 0: fillRect(r, c); return
  fillRect(rect(r.x, r.y + rad, r.w, r.h - 2 * rad), c)
  for i in 0 ..< rad:
    let dy = float(rad - i) - 0.5
    let inset = int(round(float(rad) - sqrt(max(0.0, float(rad * rad) - dy * dy))))
    fillRect(rect(r.x + inset, r.y + i, r.w - 2 * inset, 1), c)
    fillRect(rect(r.x + inset, r.y + r.h - 1 - i, r.w - 2 * inset, 1), c)

proc drawCross(r: Rect; c: Color; size: int) =
  ## A × of `size` px, two pixels thick, centred in `r` (close buttons).
  let cx = r.x + r.w div 2 - size div 2
  let cy = r.y + r.h div 2 - size div 2
  for t in 0 .. 1:
    drawLine(cx + t, cy, cx + size - 1 + t, cy + size - 1, c)
    drawLine(cx + size - 1 + t, cy, cx + t, cy + size - 1, c)

proc drawWindowControl(part: HeaderPart; r: Rect; c: Color; maximized: bool) =
  ## The glyph on a round window button: _ (minimize), □ or two overlapping
  ## squares (maximize / restore), × (close).
  let g = max(8, r.w * 2 div 5)
  let gx = r.x + (r.w - g) div 2
  let gy = r.y + (r.h - g) div 2
  case part
  of hpMinimize: fillRect(rect(gx, gy + g - 2, g, 2), c)
  of hpMaximize:
    if maximized:                        # restore: a square behind a square
      let o = 3
      fillRect(rect(gx + o, gy, g - o, 1), c)          # back square: top edge
      fillRect(rect(gx + g - 1, gy, 1, g - o), c)      # and right edge
      drawFrame(rect(gx, gy + o, g - o, g - o), c, 2)  # front square
    else: drawFrame(rect(gx, gy, g, g), c, 2)
  of hpClose: drawCross(r, c, g)
  else: discard

proc drawSaveIcon(r: Rect; c: Color) =          # a floppy disk
  const s = 14
  let (ix, iy) = iconOrigin(r, s)
  icoBox(ix, iy, s, s, c)                         # disk body
  icoH(ix, iy + 4, s, c)                          # shutter band
  fillRect(rect(ix + s - 6, iy + 1, 3, 3), c)     # metal slider (top-right)
  icoBox(ix + 3, iy + 7, s - 6, s - 8, c)         # label (bottom)

proc drawExportIcon(r: Rect; c: Color) =        # an arrow rising out of a tray
  const s = 14
  let (ix, iy) = iconOrigin(r, s)
  let cx = ix + s div 2
  icoV(cx, iy + 1, 7, c); icoV(cx - 1, iy + 1, 7, c)    # 2px shaft
  drawLine(cx, iy, cx - 4, iy + 4, c)            # arrowhead left
  drawLine(cx - 1, iy, cx - 5, iy + 4, c)
  drawLine(cx - 1, iy, cx + 3, iy + 4, c)        # arrowhead right
  drawLine(cx, iy, cx + 4, iy + 4, c)
  icoH(ix + 1, iy + s - 1, s - 2, c)             # tray floor
  icoV(ix + 1, iy + s - 5, 5, c)                 # tray left wall
  icoV(ix + s - 2, iy + s - 5, 5, c)             # tray right wall

proc drawFindIcon(r: Rect; c: Color) =          # a magnifier
  const s = 14
  let (ix, iy) = iconOrigin(r, s)
  let cx0 = ix + 5; let cy0 = iy + 5
  icoRing(cx0, cy0, 4, c)                         # lens
  drawLine(cx0 + 3, cy0 + 3, ix + s - 1, iy + s - 1, c)   # handle (2px)
  drawLine(cx0 + 4, cy0 + 3, ix + s - 1, iy + s - 2, c)

proc drawEditIcon(r: Rect; c: Color) =          # a pencil (tip lower-left, eraser upper-right)
  const s = 14
  let (ix, iy) = iconOrigin(r, s)
  # shaft: three parallel 45° strokes forming the pencil body
  drawLine(ix + 1, iy + 10, ix + 8, iy + 3, c)
  drawLine(ix + 2, iy + 11, ix + 9, iy + 4, c)
  drawLine(ix + 3, iy + 12, ix + 10, iy + 5, c)
  # tip: narrows to a point at the lower-left
  drawLine(ix, iy + 13, ix + 1, iy + 10, c)
  drawLine(ix, iy + 13, ix + 3, iy + 12, c)
  drawPoint(ix, iy + 13, c)
  # eraser: a short square cap at the upper-right end
  drawLine(ix + 9, iy + 2, ix + 11, iy + 4, c)
  drawLine(ix + 10, iy + 1, ix + 12, iy + 3, c)
  drawLine(ix + 9, iy + 2, ix + 10, iy + 1, c)
  drawLine(ix + 11, iy + 4, ix + 12, iy + 3, c)

# --- palette row icons (same 14 px vector style as the toolbar's) -----------

proc drawFileIcon(r: Rect; c: Color; filled = false) =  # a page, top-right corner folded
  const s = 14
  let (ix, iy) = iconOrigin(r, s)
  let x0 = ix + 2
  icoH(x0, iy, 7, c)                             # top edge, up to the fold
  icoV(x0, iy, s, c)                             # left edge
  icoH(x0, iy + s - 1, 10, c)                    # bottom edge
  icoV(x0 + 9, iy + 3, s - 3, c)                 # right edge, below the fold
  drawLine(x0 + 6, iy, x0 + 9, iy + 3, c)        # the fold's diagonal
  icoV(x0 + 6, iy, 4, c); icoH(x0 + 6, iy + 3, 4, c)   # the folded flap
  if filled:                                     # unsaved: a solid page
    fillRect(rect(x0 + 1, iy + 4, 8, s - 5), c)
    fillRect(rect(x0 + 1, iy + 1, 5, 3), c)
  else:                                          # two text lines
    icoH(x0 + 2, iy + 7, 6, c); icoH(x0 + 2, iy + 10, 6, c)

proc drawUpIcon(r: Rect; c: Color) =            # an arrow up: the parent folder
  const s = 14
  let (ix, iy) = iconOrigin(r, s)
  let cx = ix + s div 2
  icoV(cx, iy + 2, s - 2, c); icoV(cx - 1, iy + 2, s - 2, c)   # 2px shaft
  drawLine(cx, iy + 1, cx + 4, iy + 5, c); drawLine(cx, iy + 2, cx + 4, iy + 6, c)
  drawLine(cx - 1, iy + 1, cx - 5, iy + 5, c); drawLine(cx - 1, iy + 2, cx - 5, iy + 6, c)

proc drawChevronIcon(r: Rect; c: Color) =       # a run-this mark for plain commands
  const s = 14
  let (ix, iy) = iconOrigin(r, s)
  for d in 0 .. 1:
    drawLine(ix + 4 + d, iy + 3, ix + 8 + d, iy + 7, c)
    drawLine(ix + 8 + d, iy + 7, ix + 4 + d, iy + 11, c)

proc drawClockIcon(r: Rect; c: Color) =         # recent / history
  const s = 14
  let (ix, iy) = iconOrigin(r, s)
  let cx = ix + 7; let cy = iy + 7
  icoRing(cx, cy, 6, c)
  icoV(cx, cy - 4, 5, c)                         # minute hand (12 o'clock)
  icoH(cx, cy, 4, c)                             # hour hand (3 o'clock)

proc drawSwatchIcon(r: Rect; fill, ring: Color) =   # a theme: its background in a ring
  const s = 14
  let (ix, iy) = iconOrigin(r, s)
  let cx = ix + 7; let cy = iy + 7
  for dy in -5 .. 5:                             # filled disc, row by row
    var dx = 0
    while (dx + 1) * (dx + 1) + dy * dy <= 30: inc dx
    icoH(cx - dx, cy + dy, 2 * dx + 1, fill)
  icoRing(cx, cy, 6, ring)

proc drawHeadingIcon(r: Rect; c: Color) =       # an org heading: a bar over text lines
  const s = 14
  let (ix, iy) = iconOrigin(r, s)
  fillRect(rect(ix + 1, iy + 2, 12, 2), c)
  icoH(ix + 3, iy + 7, 10, c)
  icoH(ix + 3, iy + 11, 8, c)

proc drawBracesIcon(r: Rect; c: Color) =        # a src block: { }
  const s = 14
  let (ix, iy) = iconOrigin(r, s)
  for (x, dir) in [(ix + 4, -1), (ix + 9, 1)]:
    icoV(x, iy + 2, 4, c); icoV(x, iy + 8, 4, c)          # upper / lower stems
    drawPoint(x - dir, iy + 1, c); drawPoint(x - dir, iy + 12, c)   # hooks
    drawPoint(x + dir, iy + 6, c); drawPoint(x + dir, iy + 7, c)    # the point
  discard s

proc drawPictureIcon(r: Rect; c: Color) =       # a caption: a framed landscape
  const s = 14
  let (ix, iy) = iconOrigin(r, s)
  icoBox(ix, iy + 2, s, s - 4, c)
  drawLine(ix + 2, iy + 10, ix + 5, iy + 6, c)   # a hill
  drawLine(ix + 5, iy + 6, ix + 8, iy + 9, c)
  drawLine(ix + 7, iy + 8, ix + 9, iy + 6, c)
  drawLine(ix + 9, iy + 6, ix + 12, iy + 10, c)
  fillRect(rect(ix + 10, iy + 4, 2, 2), c)       # the sun

const paletteMenuCmds = ["export", "open-file", "save-as", "list-buffers",
                         "theme", "org-nav", "recent-files", "history"]
  ## commands that open another palette: drawn with a "more" chevron on the right

proc drawPaletteIcon(app: App; id, label: string; r: Rect; c: Color) =
  ## The icon at the start of a palette row, by palette mode and entry.
  case app.paletteMode
  of pmFiles, pmSaveAs:
    if id == "..": drawUpIcon(r, c)
    elif label.endsWith("/"): drawOpenIcon(r, c)
    else: drawFileIcon(r, c)
  of pmCommands:
    case id
    of "open-file": drawOpenIcon(r, c)
    of "save", "save-as": drawSaveIcon(r, c)
    of "export": drawExportIcon(r, c)
    of "find": drawFindIcon(r, c)
    of "src-edit-block": drawEditIcon(r, c)
    of "list-buffers": drawFileIcon(r, c)
    of "recent-files", "history": drawClockIcon(r, c)
    of "org-nav": drawHeadingIcon(r, c)
    of "theme": drawSwatchIcon(r, app.theme.windowBg, c)
    else: drawChevronIcon(r, c)
  of pmBuffers: drawFileIcon(r, c, filled = "[+]" in label)
  of pmRecent: drawFileIcon(r, c)
  of pmHistory: drawClockIcon(r, c)
  of pmThemes:
    let i = try: parseInt(id) except ValueError: -1
    let bg = if i >= 0 and i < gThemes.len: gThemes[i].windowBg else: app.theme.windowBg
    drawSwatchIcon(r, bg, c)
  of pmOrg:
    let s = label.strip
    if s.startsWith("src["): drawBracesIcon(r, c)
    elif s.startsWith("caption:"): drawPictureIcon(r, c)
    else: drawHeadingIcon(r, c)
  of pmExport: drawExportIcon(r, c)
  of pmPrompt, pmPicker: drawChevronIcon(r, c)

proc drawPalette(app: App; area: Rect; lineH: int) =
  let boxW = min(area.w - 60, 900)
  let bx = area.x + (area.w - boxW) div 2
  let by = area.y + 36
  let items = paletteEntries(app)
  const maxRows = 12
  let rows = min(items.len, maxRows)
  let boxBg = app.theme.boxBg
  fillRect(rect(bx, by, boxW, (rows + 1) * lineH + 20), boxBg)
  let prompt = case app.paletteMode
    of pmCommands: "> "
    of pmBuffers: "buffer: "
    of pmFiles: app.paletteDir & "/ "
    of pmSaveAs: "save as " & app.paletteDir & "/ "
    of pmThemes: "theme: "
    of pmOrg: "org: "
    of pmRecent: "recent: "
    of pmExport: "export: "
    of pmHistory: "history: "
    of pmPrompt: app.palettePrompt
    of pmPicker:
      (if gActivePicker in gPickers: gPickers[gActivePicker].prompt else: "") & ": "
  # Scroll the visible window so the selection stays in view.
  var top = 0
  if app.paletteSel >= maxRows: top = app.paletteSel - maxRows + 1
  top = clamp(top, 0, max(0, items.len - maxRows))
  let more = items.len - top - rows
  let countTag = if items.len > maxRows: "   (" & $(app.paletteSel + 1) & "/" & $items.len & ")" else: ""
  let helpHint = if app.paletteMode == pmCommands: "   C-h: help" else: ""
  let tailTxt = app.paletteQuery & countTag & helpHint
  let promptPx = boxW - 20 - measureText(app.font, tailTxt).w
  discard drawText(app.font, bx + 10, by + 8,
                   fitText(app, prompt, max(0, promptPx)) & tailTxt, app.theme.boxFg, boxBg)
  var y = by + 8 + lineH + 4
  const iconW = 14 + 8                   # icon + gap before the label
  const moreW = 16                       # room for the "opens a menu" chevron
  for i in top ..< top + rows:
    let rowBg = if i == app.paletteSel: app.theme.boxSelBg else: boxBg
    fillRect(rect(bx + 4, y, boxW - 8, lineH), rowBg)
    drawPaletteIcon(app, items[i][0], items[i][1], rect(bx + 10, y, 14, lineH),
                    app.theme.boxFg)
    let submenu = app.paletteMode == pmCommands and items[i][0] in paletteMenuCmds
    let suffix = if i == top + rows - 1 and more > 0: "   \u2026 +" & $more else: ""
    let lblPx = boxW - 20 - iconW - measureText(app.font, suffix).w -
                (if submenu: moreW else: 0)
    discard drawText(app.font, bx + 10 + iconW, y,
                     fitText(app, items[i][1], max(0, lblPx)) & suffix, app.theme.boxFg, rowBg)
    if submenu:
      drawChevronIcon(rect(bx + boxW - 8 - moreW, y, moreW, lineH), app.theme.dimFg)
    y += lineH

# The find / replace panel, styled after Sublime Text's: docked to the bottom
# over the status row, sharing its background; per row a right-aligned label,
# a field, and a button pair -- [Find][Replace] on the find row, [Find All]
# [Replace All] on the replace row, button columns aligned across rows. The
# "Aa" / ".*" / "ab" toggles sit at the far left of the find row. Hit rects are
# rebuilt every frame and consumed by the mouse handler in main().
var searchHitRects: seq[tuple[r: Rect; kind: char; id: int]]
var lastMouse = (x: 0, y: 0)          # live pointer position (hover hit-testing)

proc blend(a, b: Color; t: int): Color =
  ## Mix t% of b into a (per channel), for subtle diff/panel backgrounds.
  proc mix(x, y: uint8): uint8 = uint8((x.int * (100 - t) + y.int * t) div 100)
  color(mix(a.r, b.r), mix(a.g, b.g), mix(a.b, b.b))

proc drawSearch(app: App; sr: Rect; lineH: int; uiFont: Font; uiLineH: int) =
  let panelBg = app.theme.statusBg
  let fieldBg = app.theme.windowBg
  let btnBg = blend(panelBg, fieldBg, 50)
  let fg = app.theme.statusFg
  let dim = app.theme.dimFg
  let rows = 2                    # like Sublime's panel: find + replace rows
  let rowH = lineH + 12
  let panelH = rows * rowH + 4
  let pr = rect(sr.x, sr.y + sr.h - panelH, sr.w, panelH)
  fillRect(pr, panelBg)
  fillRect(rect(pr.x, pr.y, pr.w, 1), app.theme.dividerColor)
  searchHitRects = @[]

  let chipH = rowH - 8
  proc chipY(i: int): int = pr.y + 2 + i * rowH + 4

  # the ".*" / "Aa" / "ab" toggles, far left of the find row -- Sublime's
  # own order and glyphs: regex, case, whole word
  const togLabels = [".*", "Aa", "ab"]
  var togEnd = pr.x + 8
  for ti, tl in togLabels:
    let on = case ti
      of 0: app.searchRegex
      of 1: app.searchCase
      else: app.searchWord
    let tw = measureText(uiFont, tl).w + 12
    let tr = rect(togEnd, chipY(0), tw, chipH)
    if on: fillRect(tr, blend(panelBg, fg, 22))
    discard drawText(uiFont, tr.x + 6, tr.y + (chipH - uiLineH) div 2, tl,
                     if on: fg else: dim, if on: blend(panelBg, fg, 22) else: panelBg)
    searchHitRects.add (tr, 't', ti)
    togEnd += tw + 2

  # labels right-aligned at a shared field edge, fields, then the buttons
  let findLbl = "Find:"
  let replLbl = "Replace:"
  let lblW = max(measureText(uiFont, findLbl).w, measureText(uiFont, replLbl).w)
  let btn1W = max(measureText(uiFont, "Find").w,
                  measureText(uiFont, "Find All").w) + 18
  let btn2W = max(measureText(uiFont, "Replace").w,
                  measureText(uiFont, "Replace All").w) + 18
  let btn2X = pr.x + pr.w - 8 - btn2W
  let btn1X = btn2X - 6 - btn1W
  let fieldX = max(togEnd + lblW + 12, pr.x + 8 + lblW + 12)
  let fieldW = btn1X - 8 - fieldX
  if fieldW < 60: return                      # too narrow to be usable

  for i in 0 ..< rows:
    let isFindRow = i == 0
    let lbl = if isFindRow: findLbl else: replLbl
    discard drawText(uiFont, fieldX - 6 - measureText(uiFont, lbl).w,
                     chipY(i) + (chipH - uiLineH) div 2, lbl, fg, panelBg)
    # the field: query on row 0, replacement on row 1; a "\u2503" marks the
    # one being typed in, and the find field carries the live match count
    let fr = rect(fieldX, chipY(i), fieldW, chipH)
    fillRect(fr, fieldBg)
    let txt = if isFindRow: app.searchQuery else: app.searchReplace
    let cur = if (isFindRow and app.searchField == sfQuery) or
                 (not isFindRow and app.searchField == sfReplace): "\u2503" else: ""
    discard drawText(uiFont, fr.x + 6, fr.y + (chipH - uiLineH) div 2,
                     txt & cur, fg, fieldBg)
    if isFindRow and app.searchQuery.len > 0:
      let cnt = if app.searchMatches.len == 0: "no matches"
                else: $(app.searchIdx + 1) & " of " & $app.searchMatches.len
      discard drawText(uiFont, fr.x + fr.w - 8 - measureText(uiFont, cnt).w,
                       fr.y + (chipH - uiLineH) div 2, cnt, dim, fieldBg)
    searchHitRects.add (fr, 'f', if isFindRow: 0 else: 1)
    # the button pair, columns aligned across rows like Sublime's 2x2 grid;
    # each button gets Sublime's 1px darker rim so it reads as raised
    for bi, bl in (if isFindRow: ["Find", "Replace"] else: ["Find All", "Replace All"]):
      let bx = if bi == 0: btn1X else: btn2X
      let bw = if bi == 0: btn1W else: btn2W
      let br = rect(bx, chipY(i), bw, chipH)
      let hover = lastMouse.x >= br.x and lastMouse.x < br.x + br.w and
                  lastMouse.y >= br.y and lastMouse.y < br.y + br.h
      let body = if hover: blend(btnBg, fieldBg, 60) else: btnBg
      fillRect(br, blend(panelBg, body, 35))          # the 1px rim
      fillRect(rect(br.x + 1, br.y + 1, br.w - 2, br.h - 2), body)
      discard drawText(uiFont, br.x + 9, br.y + (chipH - uiLineH) div 2, bl, fg, body)
      searchHitRects.add (br, 'b', (if isFindRow: 0 else: 2) + bi)

proc handleSearch(app: var App; e: Event) =
  if e.kind == KeyDownEvent:
    case e.key
    of KeyEsc: app.endSearch()
    of KeyEnter:
      # Sublime's keys: Ctrl+Alt+Enter replaces all, Enter in the replace
      # field replaces the current match, Shift+Enter steps back
      if CtrlPressed in e.mods and AltPressed in e.mods: replaceAll(app)
      elif ShiftPressed in e.mods: searchPrev(app)
      elif app.searchField == sfReplace: replaceCurrent(app)
      else: searchNext(app)
    of KeyTab:
      app.searchField = if app.searchField == sfQuery: sfReplace else: sfQuery
    of KeyUp, KeyDown:
      browseSearchHistory(app, e.key == KeyUp)
    of KeyBackspace:
      searchFieldBackspace(app)
    of KeyV:
      # paste into the active field; a trailing newline from a line copy
      # would never match, so drop it
      if CtrlPressed in e.mods or GuiPressed in e.mods:
        let text = getClipboardText().strip(leading = false, chars = {'\n', '\r'})
        if text.len > 0: searchFieldAdd(app, text)
    else: discard
  elif e.kind == TextInputEvent:
    var typed = ""
    for ch in e.text:
      if ch == '\0': break
      typed.add ch
    if typed.len > 0: searchFieldAdd(app, typed)

var gPaletteFromCommands = false  ## the open palette was entered from M-x

proc paletteAccept(app: var App) =
  # free-text prompts have no list to select from -- the query IS the
  # answer, so it must not pass through the entries guard below (an
  # empty list made Enter do nothing, ever, for pmPrompt)
  if app.paletteMode == pmPrompt:
    # With candidates, Enter takes the selected one (the typed text is listed
    # too); without, or with nothing listed, the query is the answer.
    let items = paletteEntries(app)
    let answer = if app.paletteSel >= 0 and app.paletteSel < items.len:
                   items[app.paletteSel].id
                 else: app.paletteQuery
    app.paletteActive = false
    if gPromptHandler != nil:
      gPromptHandler(app, answer)
    return
  let items = paletteEntries(app)
  if app.paletteSel < 0 or app.paletteSel >= items.len: return
  let id = items[app.paletteSel].id
  case app.paletteMode
  of pmCommands:
    app.paletteActive = false
    gLastCommand = id                       # so M-x reopens preselecting it
    gCommands[id].run(app)
    # a menu command (export, open-file, ...) opened its own palette: Backspace
    # on an empty query comes back here, like ../ from a folder
    gPaletteFromCommands = app.paletteActive and app.paletteMode != pmCommands
  of pmBuffers:
    app.paletteActive = false
    switchToBuffer(app, parseInt(id))
  of pmFiles:
    if id == "..":                          # navigate up, stay open
      app.paletteDir = parentDir(app.paletteDir); app.paletteQuery = ""; app.paletteSel = 0
    elif dirExists(id):                     # descend, stay open
      app.paletteDir = id; app.paletteQuery = ""; app.paletteSel = 0
    else:
      app.paletteActive = false
      openFile(app, id)
  of pmThemes:
    app.paletteActive = false
    applyTheme(app, parseInt(id))
    setState("theme", app.theme.name)      # remember across restarts
  of pmOrg:
    app.paletteActive = false
    app.ed.gotoLine(parseInt(id) + 1, 0)
  of pmRecent:
    app.paletteActive = false
    openFile(app, id)
  of pmExport:
    app.paletteActive = false
    for t in gExportTargets:
      if t.id == id and gCommands.hasKey(t.cmd):
        gCommands[t.cmd].run(app); break
  of pmHistory:
    # First Enter: diff-preview the snapshot (palette stays open, entry
    # marked). Second Enter on the same entry: restore -- one undoable edit,
    # so C-z comes right back to the present.
    let idx = parseInt(id)
    if app.histPreview == idx:
      app.paletteActive = false
      let snap = app.snaps[idx]
      app.ed.replaceTextUndoable(snap.text)
      app.ed.markChanged()
      app.histPreview = -1
      if app.diffActive: closeDiff(app)      # the preview is now the buffer
      app.msg = "history: restored " & relTime(snap.t) & " -- C-z returns to now"
    else:
      app.histPreview = idx
      let snap = app.snaps[idx]
      showDiff(app, snap.text, app.ed.fullText(),
               "history " & relTime(snap.t) & "  (Enter again to restore)",
               app.filePath)
  of pmSaveAs:
    if app.paletteQuery.len > 0 and not dirExists(app.paletteDir / app.paletteQuery):
      app.paletteActive = false
      saveBufferAs(app, app.paletteDir / app.paletteQuery)
    elif id == "..":
      app.paletteDir = parentDir(app.paletteDir); app.paletteQuery = ""; app.paletteSel = 0
    elif dirExists(id):
      app.paletteDir = id; app.paletteQuery = ""; app.paletteSel = 0
    else:
      app.paletteActive = false
      saveBufferAs(app, id)
  of pmPrompt: discard # unreachable: handled by the early return above
  of pmPicker:
    app.paletteActive = false
    if gActivePicker in gPickers and gPickers[gActivePicker].accept != nil:
      gPickers[gActivePicker].accept(app, id)

proc handlePalette(app: var App; e: Event) =
  if e.kind == KeyDownEvent:
    case e.key
    of KeyEsc: app.paletteActive = false
    of KeyEnter: paletteAccept(app)
    of KeyUp: app.paletteSel = max(0, app.paletteSel - 1)
    of KeyDown:
      app.paletteSel = min(max(0, paletteEntries(app).len - 1), app.paletteSel + 1)
    of KeyBackspace:
      if app.paletteQuery.len > 0:
        app.paletteQuery.setLen(app.paletteQuery.len - 1); app.paletteSel = 0
      elif gPaletteFromCommands and app.paletteMode != pmCommands:
        gPaletteFromCommands = false
        paletteCmd(app)                     # back to M-x, on the command we left
    of KeyH, KeyF1:
      # C-h / F1 on the highlighted verb: its documentation, instead of running it
      if app.paletteMode == pmCommands and (e.key == KeyF1 or CtrlPressed in e.mods):
        let items = paletteEntries(app)
        if app.paletteSel >= 0 and app.paletteSel < items.len:
          app.paletteActive = false
          describeCommand(app, items[app.paletteSel].id)
    of KeyV:
      # paste into the prompt (Ctrl-V / Cmd-V) -- a Tox ID is 76 chars,
      # nobody types that. Strip the newline a clipboard copy carries.
      if CtrlPressed in e.mods or GuiPressed in e.mods:
        let text = getClipboardText().strip()
        if text.len > 0:
          app.paletteQuery.add text
          app.paletteSel = 0
    else: discard
  elif e.kind == TextInputEvent:
    for ch in e.text:
      if ch == '\0': break
      app.paletteQuery.add ch
    app.paletteSel = 0
  if not app.paletteActive: gPaletteFromCommands = false

proc drawCompletion(app: App; area: Rect; lineH: int) =
  let rows = min(app.completionItems.len, 8)
  if rows == 0: return
  var chars = 8
  for i in 0 ..< rows: chars = max(chars, app.completionItems[i].len)
  let w = min(chars * (lineH div 2 + 1) + 16, area.w - 40)
  let h = rows * lineH + 8
  # Under the word being typed: its first letter lines up with the items'
  # (6 px in). Above the line when there is no room below; inside the editor.
  let c = app.ed.cursorRect
  var bx = area.x + 24
  var by = area.y + 24
  if c.h > 0:
    bx = c.x - measureText(app.font, app.completionPrefix).w - 6
    by = c.y + c.h
    if by + h > area.y + area.h and c.y - h >= area.y: by = c.y - h
  bx = max(area.x, min(bx, area.x + area.w - w))
  by = max(area.y, min(by, area.y + area.h - h))
  let boxBg = app.theme.boxBg
  fillRect(rect(bx, by, w, h), boxBg)
  var y = by + 4
  for i in 0 ..< rows:
    let rowBg = if i == app.completionSel: app.theme.boxSelBg else: boxBg
    fillRect(rect(bx + 2, y, w - 4, lineH), rowBg)
    discard drawText(app.font, bx + 6, y, app.completionItems[i], app.theme.boxFg, rowBg)
    y += lineH

proc handleCompletion(app: var App; e: Event): bool =
  ## Returns true if consumed. On a non-navigation key it dismisses the popup
  ## and returns false so the key reaches the editor.
  if e.kind != KeyDownEvent: return false
  case e.key
  of KeyEsc: app.completionActive = false; true
  of KeyTab: completionAccept(app); true
  of KeyUp: app.completionSel = max(0, app.completionSel - 1); true
  of KeyDown:
    app.completionSel = min(app.completionItems.len - 1, app.completionSel + 1); true
  of KeyEnter:
    # Enter accepts only if the user has moved into the list; otherwise it is a
    # newline so always-on suggestions never hijack the return key.
    if app.completionSel > 0: completionAccept(app); true
    else: app.completionActive = false; false
  else: false   # let the keystroke reach the editor; refresh happens post-draw

proc dispatch(app: var App; e: Event): bool =
  ## Route a key through the keymap (with prefix-sequence support). Returns
  ## true if the event was consumed by a command/prefix.
  let chord = chordOf(e)
  if chord.len == 0: return false
  # Let Ctrl+C copy a selection (SynEdit handles it) rather than starting the
  # org-babel prefix -- otherwise standard copy is shadowed by C-c C-c.
  if chord == "C-c" and app.pendingPrefix.len == 0 and app.ed.getSelectedText().len > 0:
    return false
  if app.pendingPrefix.len > 0:
    let full = app.pendingPrefix & " " & chord
    app.pendingPrefix = ""
    if gKeymap.hasKey(full): gCommands[gKeymap[full]].run(app)
    else: app.msg = full & " is unbound"
    return true
  if gKeymap.hasKey(chord):
    gCommands[gKeymap[chord]].run(app); return true
  if isPrefix(chord):
    app.pendingPrefix = chord; app.msg = chord & "-"; return true
  false

proc feedTerminalKey(t: var Pty; e: Event): bool =
  ## Translate a keystroke into the bytes a PTY expects. Shared by the standalone
  ## terminal and the live REPL-session terminal (both are just a `Pty`).
  if t.vt != nil and e.kind in {TextInputEvent, KeyDownEvent}:
    t.vt.viewOffset = 0          # any typing snaps the viewport back to the tail
  case e.kind
  of TextInputEvent:
    for ch in e.text:
      if ch != '\0': t.feed($ch)
    true
  of KeyDownEvent:
    case e.key
    of KeyEnter: t.feed("\r"); true
    of KeyBackspace: t.feed("\b"); true   # 0x08: the byte REPLs (R/Python) erase on
    of KeyTab: t.feed("\t"); true
    of KeyEsc: t.feed("\e"); true
    of KeyUp: t.feed("\e[A"); true
    of KeyDown: t.feed("\e[B"); true
    of KeyRight: t.feed("\e[C"); true
    of KeyLeft: t.feed("\e[D"); true
    of KeyV:
      # Paste clipboard into the terminal (Ctrl+V / Cmd+V). Wrap in bracketed
      # paste markers when the app has enabled them so multi-line pastes aren't
      # re-indented / re-executed by the shell's readline.
      if CtrlPressed in e.mods or GuiPressed in e.mods:
        let text = getClipboardText()
        if text.len > 0:
          if t.vt != nil and t.vt.bracketedPaste:
            t.feed("\e[200~" & text & "\e[201~")
          else:
            t.feed(text)
        true
      else: false
    else:
      if CtrlPressed in e.mods and e.key in {KeyA..KeyZ}:
        t.feed($chr(ord(e.key) - ord(KeyA) + 1))   # Ctrl-A..Ctrl-Z
        true
      else: false
  else: false

proc chipText(t: TabInfo): string =
  ## What a tab's chip says, the same for every kind of tab: its name, where it
  ## runs when that is not here, and what it is doing unless it is just ready
  ## (the dot's colour says that too, but not to everyone).
  result = t.name
  if t.host.len > 0: result.add " @" & t.host
  if t.detail.len > 0: result.add " " & t.detail
  elif t.state != tsReady: result.add " " & $t.state

proc stateColor(t: TabInfo): Color =
  ## The chip's state dot.
  case t.state
  of tsReady: color(80, 175, 90)
  of tsRunning, tsQueued: color(225, 165, 40)
  of tsStarting, tsReconnecting:
    if t.detail == "lockout?": color(215, 70, 60) else: color(80, 145, 225)
  of tsEnded: color(140, 140, 140)

proc dotSize(lineH: int): int = max(6, lineH div 3)

proc sessionBarH(lineH: int): int = lineH + 8
  ## The session tab bar's height: room around the pill tabs, like the header.

proc chipCloseW(lineH: int): int = max(12, lineH * 2 div 3)
  ## A session tab's close ×, a round button inside the pill.

proc chipWidth(app: App; t: TabInfo; lineH: int): int =
  ## Width of a whole pill: padding, state dot, text, its close ×.
  10 + dotSize(lineH) + 6 + measureText(app.font, chipText(t)).w + 6 +
    chipCloseW(lineH) + 6

proc sessionTabLayout(app: App; r: Rect; lineH: int):
    tuple[chips: seq[tuple[key: string; r, xr: Rect]]; prev, next, minimize: Rect] =
  ## The session tab bar's pill tabs (each with its close ×), its [_] and,
  ## when they overflow, its ◀ ▶ -- shared by drawing, hovering and clicking
  ## so they always agree.
  let keys = app.tabKeys()
  let bar = sessionBarH(lineH)
  let ph = lineH + 2                                   # a pill's height
  let py = r.y + (bar - ph) div 2
  let cw = chipCloseW(lineH)
  var widths: seq[int]
  for k in keys: widths.add chipWidth(app, tabInfo(app, k), lineH) + 4
  result.minimize = rect(r.x + r.w - ph - 6, py, ph, ph)
  let aw = ph                                          # one arrow button
  let right = result.minimize.x - 6                    # stop short of [_]
  let curIdx = max(0, keys.find(app.currentTabKey()))
  let win = tabWindow(widths, curIdx, right - (r.x + 6),
                      right - (r.x + 6) - 2 * aw - 8)
  var cx = r.x + 6
  for i in win.first .. win.last:
    let w = widths[i] - 4
    result.chips.add (keys[i], rect(cx, py, w, ph),
                      rect(cx + w - cw - 6, py + (ph - cw) div 2, cw, cw))
    cx += widths[i]
  if win.arrows:
    result.prev = rect(right - 2 * aw - 4, py, aw, ph)
    result.next = rect(right - aw, py, aw, ph)

proc stepTab(app: var App; delta: int) =
  ## The session bar's ◀ ▶: select the neighbouring tab (wraps).
  let keys = app.tabKeys()
  if keys.len == 0: return
  let i = max(0, keys.find(app.currentTabKey()))
  selectTab(app, keys[(i + delta + keys.len) mod keys.len])

type DiffPiece = tuple[x: int; text: string; kind: char]
var gDiffLayoutKey = (-1, -1)            ## (diffSerial, width) the cache was built for
var gDiffLayout: seq[seq[DiffPiece]]

proc diffLayout(app: App; width: int): seq[seq[DiffPiece]] =
  ## Wrap the word-level diff to `width` px: one entry per screen line, each a
  ## run of pieces (x offset, text, kind '=' / '-' / '+' / 'g' for gaps).
  if gDiffLayoutKey == (app.diffSerial, width): return gDiffLayout
  var lines: seq[seq[DiffPiece]]
  var cur: seq[DiffPiece]
  var x = 0
  proc flush() =
    lines.add cur
    cur = @[]
    x = 0
  for row in app.diffInline:
    if row.gap > 0:
      if cur.len > 0: flush()
      lines.add @[(0, "\u22EF " & $row.gap & " unchanged line" &
                      (if row.gap == 1: "" else: "s") & " \u22EF", 'g')]
      continue
    for seg in row.segs:
      for tok in diffTokenize(seg.text):
        if tok == "\n": flush(); continue
        let w = measureText(app.font, tok).w
        let blank = tok.strip().len == 0
        if x > 0 and x + w > width and not blank: flush()
        if x == 0 and blank and seg.kind == '=': continue   # no leading space after a wrap
        if cur.len > 0 and cur[^1].kind == seg.kind: cur[^1].text.add tok
        else: cur.add (x, tok, seg.kind)
        x += w
    flush()
  gDiffLayoutKey = (app.diffSerial, width)
  gDiffLayout = lines
  lines

when defined(wkbMatter):
  import wkbmatter

proc main() =
  # Multi-call binary: `wkbenchless ctl <verb...>` runs the control client and
  # exits, so shipping just `wkbenchless` is enough. Checked before any GUI init.
  block ctlDispatch:
    let params = commandLineParams()
    let asCtl = params.len > 0 and params[0] == "ctl"
    if params.len > 0 and params[0] == "edit-diff":   # Claude Code hook entry point
      quit(editDiff(params[1 .. ^1]))
    if params.len > 1 and params[0] == "config-check": # trial-load a config library
      quit(runConfigCheck(params[1], if params.len > 2: params[2] else: ""))
    when defined(wkbNimc):
      if params.len > 0 and params[0] == "config-build":  # compile config.nim, in-process
        quit(runConfigBuild(params[1 .. ^1]))
      if params.len > 0 and params[0] == "nim-build":     # a nimteractive block, in-process
        quit(runConfigBuild(params[1 .. ^1], session = true))
    else:
      if params.len > 0 and params[0] in ["config-build", "nim-build"]:
        # built without the compiler sources: say so (exit 3: "the tool, not
        # the program"), never fall through to opening a window
        stderr.writeLine "Error: this wkbenchless was built without its Nim compiler"
        quit(3)
    when defined(wkbVmConfig):
      if params.len > 0 and params[0] == "nim-vm":        # ... in Nim's VM (no libtcc)
        quit(runNimVm(params[1 .. ^1]))
    else:
      if params.len > 0 and params[0] == "nim-vm":
        echo "\n\x01WKB_NIM_VM_ERROR\x01this wkbenchless was built without Nim's VM"
        quit(1)
    if params.len > 0 and params[0] == "nim-doctor":  # can this editor run Nim? (CI, users)
      quit(nimDoctor(params[1 .. ^1]))
    if params.len > 0 and params[0] == "nim-host":    # warm `nim` / `nimteractive` session
      autoBuild = true            # its first use builds the warm compiler (us, warmnim-build)
      quit(nimHost(params[1 .. ^1]))
    var code = 0
    if runSubcommand(params, code): quit(code)        # a package's helper process
    if params.len > 0 and params[0] == "warmnim-build":   # build the warm Nim compiler (background)
      quit(buildWarmnim())
    if params.len > 0 and params[0] == "install-desktop":   # icon + launcher (Linux)
      quit(installDesktop())
    if params.len > 0 and params[0] == "delegate-report":   # last step of `ctl delegate`
      quit(delegateReport(params[1 .. ^1]))
    if params.len > 0 and params[0] == "dispatch-report":   # last step of an agenda dispatch
      quit(dispatchReport(params[1 .. ^1]))
    if params.len > 0 and params[0] == "dispatch-watch":    # tees and watches an agenda run
      quit(dispatchWatch(params[1 .. ^1]))
    if asCtl:
      when defined(windows):
        # A GUI-subsystem exe has no console; attach the parent terminal's so
        # `ctl` output (blocks / buffer / …) is visible when run from a shell.
        proc attachConsole(pid: uint32): int32
          {.importc: "AttachConsole", stdcall, dynlib: "kernel32.dll".}
        proc freopen(path, mode: cstring; stream: File): File
          {.importc, header: "<stdio.h>".}
        if attachConsole(0xFFFFFFFF'u32) != 0:      # ATTACH_PARENT_PROCESS
          discard freopen("CONOUT$", "w", stdout)
          discard freopen("CONOUT$", "w", stderr)
      quit(ctlClient(params[1 .. ^1]))

  # The header bar replaces the system title bar where the driver can hand
  # moving and resizing to the compositor (the GPU driver); M-x
  # toggle-header-bar (next start) or WKB_HEADER_BAR=0 keeps the system's.
  loadState()
  let wantHeaderBar = getEnv("WKB_HEADER_BAR") != "0" and
                      gState.getOrDefault("headerBar", "true") != "false"
  var screen = createWindow(960, 700, frameless = wantHeaderBar)
  gHeaderBar = screen.frameless           # honoured: the editor draws the frame
  setWindowTitle("wkbenchless")
  var metrics, bigMetrics: FontMetrics
  var fontSize = 16   # ~12pt at 96dpi
  var font = openFont(fontPath, fontSize, metrics)
  var bigFont = openFont(fontPath, fontSize * 3 div 2, bigMetrics)   # ~1.5x
  proc openHeadingFonts(fs: int): array[3, Font] =
    ## * / ** / *** headings: about 1.3x, 1.15x, 1.07x the body, each at least
    ## a pixel apart (so the steps survive a small zoom), all below the title.
    var m: FontMetrics
    let h3 = max(fs + 1, (fs * 107 + 50) div 100)
    let h2 = max(h3 + 1, (fs * 115 + 50) div 100)
    let h1 = min(max(h2 + 1, (fs * 13 + 5) div 10), fs * 3 div 2 - 1)
    [openFont(fontPath, h1, m), openFont(fontPath, h2, m), openFont(fontPath, h3, m)]
  var headingFonts = openHeadingFonts(fontSize)
  var lineH = metrics.lineHeight
  var emMetrics: FontMetrics
  var boldFont = openFont(facePath("Bold"), fontSize, emMetrics)
  var italicFont = openFont(facePath("Italic"), fontSize, emMetrics)
  var boldItalicFont = openFont(facePath("BoldItalic"), fontSize, emMetrics)
  var captionFont = openFont(fontPath, fontSize + 2, emMetrics)
  var uiMetrics: FontMetrics
  var uiFont = openFont(fontPath, max(9, fontSize - 4), uiMetrics)  # chrome text
  var uiLineH = uiMetrics.lineHeight
  var uiBoldMetrics: FontMetrics                # the header bar's window title
  var uiBoldFont = openFont(facePath("Bold"), max(9, fontSize - 4), uiBoldMetrics)
  var crumbMetrics: FontMetrics                 # the breadcrumb strip: smaller still
  var crumbFont = openFont(fontPath, max(8, fontSize - 6), crumbMetrics)
  var crumbLineH = crumbMetrics.lineHeight
  proc applyEmphasisFonts(ed: var SynEdit) =
    ed.setEmphasisFonts(boldFont, italicFont, boldItalicFont, captionFont)

  registerBuiltins()
  defcommand("agenda", "Agenda: the open TODOs of this repository, else of the project folder (gAgendaDir)",
             openAgenda)
  defcommand("agenda-projects", "Agenda: the open TODOs under the project folder (gAgendaDir)",
             openAgendaProjects)
  defcommand("agenda-repo", "Agenda: the open TODOs (headlines and code comments) of this git repository",
             openAgendaRepo)
  var app = App(ed: createSynEdit(font),
                objects: createSynEdit(font), help: createSynEdit(font),
                curLang: "r", curSession: "default", focus: "editor",
                font: font, bigFont: bigFont, fontSize: fontSize,
                termActive: -1, running: true, msg: "ready")
  app.ed.bigFont = bigFont
  app.headingFonts = headingFonts
  app.ed.headingFonts = headingFonts
  applyEmphasisFonts(app.ed)
  app.objects.setText("Objects\n(run a block: C-c C-c)\n")
  app.help.setText("Help\n(F1 on a word)\n")
  when defined(wkbMatter): wkbmatter.install(app.ed)
  # `--screenshot PATH [--screenshot-delay MS]`: start, draw, save the window
  # as a PNG and quit -- for docs and for checking UI work without a desktop
  # screenshot tool (GNOME keeps those out).
  var cliFiles: seq[string]
  var shotPath = ""
  var shotDelay = 1500
  block:
    var i = 1
    while i <= paramCount():
      let p = paramStr(i)
      if p in ["--goto", "--screenshot", "--screenshot-delay"]:
        let v = if i < paramCount(): paramStr(i + 1) else: ""
        if p == "--screenshot": shotPath = absolutePath(v)
        elif p == "--screenshot-delay":
          try: shotDelay = max(0, parseInt(v)) except ValueError: discard
        i += 2; continue
      if not p.startsWith("-"): cliFiles.add p
      inc i
  if shotPath.len > 0 and not canScreenshot():
    stderr.writeLine "wkbenchless: --screenshot needs the GPU driver"
    quit(2)
  let shotAt = epochTime() + shotDelay / 1000
  if cliFiles.len >= 1 and (fileExists(cliFiles[0]) or hasUnsent(cliFiles[0])):
    app.filePath = resolvePath(cliFiles[0])
    let ext = splitFile(app.filePath).ext
    app.ed.lang = fileExtToLanguage(ext)   # set before load: setText highlights now
    app.docLang = langIdOf(ext)            # for LSP
    app.loadActive()
    noteRecentFile(app.filePath)
    if app.ed.lang in {langOrg, langMarkdown}:
      # Match openFile: inline figures on, base dir for relative image paths.
      # (#+STARTUP: noinlineimages via applyOrgStartup below can still turn it off.)
      app.ed.setRenderFlag(rfInlineImages)
      app.ed.imageBaseDir = parentDir(absolutePath(app.filePath))
      app.ed.foldAllPending = true
  else:
    app.ed.lang = langOrg                  # before setText, so org highlights now
    app.docLang = ""
    app.ed.setText(welcomeOrg)
    app.ed.imageDefaultWidth = gInlineImageWidth
    app.ed.setRenderFlag(rfInlineImages)   # for the figure its demo block draws
    app.ed.foldAllPending = true
  app.ed.showLineNumbers = app.ed.lang != langOrg   # on for code/prose; off for org
  app.buffers = @[BufferState(ed: app.ed, filePath: app.filePath, docLang: app.docLang,
                              diskBase: app.diskBase)]
  app.curBuf = 0
  loadHistory(app)                       # snapshots + cross-session undo

  # `--goto N`: restore the cursor line after a recompile re-exec.
  for i in 1 .. paramCount() - 1:
    if paramStr(i) == "--goto":
      try: app.ed.gotoLine(parseInt(paramStr(i + 1)) + 1, 0)   # a 0-based line; gotoLine is 1-based
      except ValueError: discard
  # More files on the command line: each in a buffer (tab) of its own, the
  # first one staying in front.
  if app.filePath.len > 0:
    for p in cliFiles[1 .. ^1]:
      if fileExists(p): openFile(app, absolutePath(p))
    if app.curBuf != 0: switchToBuffer(app, 0)

  configure(app)            # user config (wkbconfig.nim) -- full-typed, no ABI
  app.ed.imageDefaultWidth = gInlineImageWidth   # config may set gInlineImageWidth
  registerAgentTools(app)   # core agent verbs (before packages, so one can override)
  registerDispatch(app)     # delegate / agenda-dispatch(-all): agenda items to agents
  defcommand("agenda-dispatch", "Agenda: send the TODO heading at the cursor to 3code (own worktree)",
             dispatchAtCursor)
  defcommand("agenda-dispatch-all", "Agenda: send every open TODO of this repository to 3code (dry run first)",
             dispatchAllCmd)
  registerPackageCommands(app)   # package-install / -remove / -upgrade / -list ...
  loadExtensions(app)       # packages + loose extensions, each with proc extend*(app)
  # config.nim is loaded right after the first frame, not here: the window
  # should not wait for it (a changed config compiles in the background).
  setupExecPath()           # seed PATH from the login shell (+ config paths)
  app.applyOrgStartup()     # #+STARTUP: latexpreview/inlineimages -- AFTER PATH
                            # is seeded, so latex/dvipng are found
  # Themes come from the config; guarantee one so the chrome is never unstyled,
  # and honor a default the config may already have applied.
  if gThemes.len == 0: registerTheme("default", defaultBase16())
  if app.theme.name.len == 0: applyTheme(app, 0)
  loadState()                               # persisted UI state (XDG config dir)
  proc restoreChoices(app: var App) =
    ## What the user last picked wins over the configs' defaults.
    if gState.hasKey("theme"):              # start in the last theme the user picked
      applyThemeByName(app, gState["theme"])
    if gState.hasKey("bufferTabs"):         # restore whether buffer tabs were on
      gBufferTabs = gState["bufferTabs"] == "true"
    if gState.hasKey("breadcrumbs"):       # restore whether the strip shows
      gBreadcrumbs = gState["breadcrumbs"] == "true"
    if gState.hasKey("toolbar"):           # restore whether the top bar shows
      gToolbar = gState["toolbar"] == "true"
    if gState.hasKey("fontSize"):          # restore the last font size
      try: app.fontSize = max(8, min(48, parseInt(gState["fontSize"])))
      except ValueError: discard
  restoreChoices(app)
  var configNotStarted = true   # config.nim: loaded after the first frame
  var startupHooksPending = true  # run once the config is in (its hooks too)

  # Resizable panels (the host owns the layout): pixel sizes for the draggable
  # panes, seeded from persisted UI state so they survive a restart and a hot
  # reload, and written back when a drag ends.
  proc stateInt(key: string; fallback: int): int =
    if gState.hasKey(key):
      try: return max(1, parseInt(gState[key]))
      except ValueError: discard
    fallback
  proc clampi(v, lo, hi: int): int = max(lo, min(v, hi))
  var paneSessionH = stateInt("pane.sessionH", 12 * lineH + 12)  # ~ old (lines 12)
  var paneRightW   = stateInt("pane.rightW", 320)
  var paneObjectsH = stateInt("pane.objectsH", 6 * lineH)
  var dragDiv = ""                                     # divider being dragged, "" = none

  let layBare = parseLayout(layoutBare)
  var layPlain = parseLayout(layoutPlainStr(paneSessionH))
  var laySrc   = parseLayout(layoutSrcStr(paneSessionH, paneRightW, paneObjectsH))
  proc rebuildLayouts() =
    layPlain = parseLayout(layoutPlainStr(paneSessionH))
    laySrc   = parseLayout(layoutSrcStr(paneSessionH, paneRightW, paneObjectsH))
  var toolbarMenuOpen = false             # the header [☰] menu is showing
  var crumbRects: seq[tuple[r: Rect; c: Crumb]]   # the strip's crumbs, last drawn
  var toolbarMenuX = 0                    # its right edge (menu grows left from here)
  var barDrag = initBarDrag()             # the bar's empty space: drag / double-click
  var ctrl = startControl()              # control socket for `wkbenchless ctl` / agents
  let termGridPath = getTempDir() / "wkbenchless-termgrid"
  var termRepaintFrames = 0              # fallback nudge if no grid snapshot exists
  block:                                 # adopt sessions/terminals from a hot reload
    let ti = adoptHandoff(app)
    for t in ti.terminals:
      var nt = t
      when defined(posix):                 # fd-handoff hot reload is POSIX-only;
                                           # adoptHandoff yields no terminals on Windows
        nt.pty = adoptTerminal(t.pty.master, t.pty.pid.int, app.theme.termFg, app.theme.panelBg)
      app.terminals.add nt
    if ti.active >= 0 and ti.active < app.terminals.len:
      app.termActive = ti.active
    if app.terminals.len > 0:
      if getEnv("WKB_TERMGRID").len > 0 and fileExists(getEnv("WKB_TERMGRID")):
        app.terminals[app.termActive].pty.vt.restore(readFile(getEnv("WKB_TERMGRID")))
        removeFile(getEnv("WKB_TERMGRID")); delEnv("WKB_TERMGRID")
      else:
        termRepaintFrames = 3            # no snapshot: fall back to SIGWINCH nudges
    if app.sessions.len > 0 or app.terminals.len > 0:
      app.sessionHidden = false
      app.msg = "reloaded -- sessions & terminals preserved"
  # Terminal text selection (drag to select, copy on release). Coords are
  # (row, col) within the drawn terminal body.
  var selecting = false
  var selHas = false
  var selA, selB = (r: 0, c: 0)

  # The bottom pane is a live terminal on whichever Pty is current: the active
  # standalone terminal tab, or else the current REPL session.
  proc activePtyPtr(): ptr Pty =
    if app.termActive >= 0 and app.termActive < app.terminals.len:
      addr app.terminals[app.termActive].pty
    else:
      let cs = currentSession(app)
      if cs != nil: addr cs.pty else: nil
  var suppressText = false   # swallow the TextInput that follows a prefix chord
  let noEvent = Event(kind: NoEvent)

  var e: Event
  # Redraw gate: only re-render when something actually changed. A software
  # renderer that repaints every frame pins a core; the driver keeps the last
  # frame in a back buffer and re-blits it on Expose, so skipping idle frames is
  # safe. needRedraw starts true so the first frame paints.
  var needRedraw = true
  var lastBlink = epochTime()
  var lastDiffTick = 0.0
  var lastJobTick = 0.0
  # The [☰] menu's commands in the system's menu bar: the global menu over
  # D-Bus (Linux, when a registrar takes it) or the macOS menu bar.
  discard menubarStart(buildMenus(keysFor))
  var lastMenuTick = epochTime()
  var menuActive = menubarActive()
  while app.running:
    let livePane = not app.sessionHidden and
                   (app.termActive >= 0 or currentSession(app) != nil)
    # A timeout so we still poll the pty and the control socket while idle.
    if not waitEvent(e, if livePane: 30 else: 100):
      e = Event(kind: NoEvent)
    if e.kind in {WindowCloseEvent, QuitEvent}: break
    if e.kind != NoEvent: needRedraw = true   # any real input/resize/focus event
    app.runHooks("tick")                      # extensions poll their worlds here
                                       # (tox queues, LSP, ...) each wake
    if app.redraw: needRedraw = true; app.redraw = false

    # Start a freshly opened terminal (one the host hasn't spawned yet).
    for i in 0 ..< app.terminals.len:
      if not app.terminals[i].started:
        app.terminals[i].pty = startPty(app.terminals[i].cmd, terminalDir(app),
                                        app.theme.termFg, app.theme.panelBg)
        app.terminals[i].started = true
        needRedraw = true                     # a pane appeared
        if not app.terminals[i].pty.alive:
          app.msg = "could not start " & app.terminals[i].cmd
    # Retire a terminal tab once its process has ended and we've moved off it.
    var i = 0
    while i < app.terminals.len:
      if app.terminals[i].started and not app.terminals[i].pty.alive and
         i != app.termActive:
        closePty(app.terminals[i].pty)
        app.terminals.delete(i)
        if app.termActive > i: dec app.termActive
        needRedraw = true                     # a pane vanished
      else:
        inc i
    block:                                    # drain the live pane's pty each frame
      let ap = activePtyPtr()
      if ap != nil and pump(ap[]): needRedraw = true   # new terminal/session output
    # ...and every background terminal tab. An undrained pty fills (a macOS pty
    # holds ~1 KB) and its child blocks writing: harmless for a local shell, but
    # an ssh login tab is usually the ControlMaster every remote session and
    # stager rides on, so blocking it froze ALL of them until the tab was shown.
    for i in 0 ..< app.terminals.len:
      if i != app.termActive and app.terminals[i].started and app.terminals[i].pty.alive:
        discard pump(app.terminals[i].pty)
    if pollJobs(app): needRedraw = true       # async babel/eval runs finished
    if diffAutoClose(app): needRedraw = true  # an untouched diff times out
    if app.diffActive and not app.diffPinned and epochTime() - lastDiffTick >= 1.0:
      needRedraw = true; lastDiffTick = epochTime()   # tick the countdown
    if agendaTick(app): needRedraw = true     # a project scan finished
    for cmd in menubarClicks():               # chosen from the menu bar
      if gCommands.hasKey(cmd): gCommands[cmd].run(app)
      needRedraw = true
    if epochTime() - lastMenuTick >= 1.0:
      lastMenuTick = epochTime()
      menubarUpdate(buildMenus(keysFor))      # shortcuts follow the keymap
    if menubarActive() != menuActive:         # the global menu came or went
      menuActive = not menuActive
      needRedraw = true
    if not app.sessionHidden and epochTime() - lastJobTick >= 1.0 and
       runningJobsLabel(app).len > 0:
      needRedraw = true; lastJobTick = epochTime()    # tick the job strip's clock
    if poll(ctrl, app): needRedraw = true     # a ctl / agent request touched state
    # Document history: snapshot when the user PAUSES with unsaved edits -- a
    # moment they stopped, not a dumb timer tick.
    if app.filePath.len > 0 and app.ed.changed:
      let stamp = app.ed.editStamp()
      if stamp != app.lastSeenDepth:
        app.lastSeenDepth = stamp
        app.lastActivity = epochTime()
      elif app.lastActivity > 0 and epochTime() - app.lastActivity > 10 and
           epochTime() - app.lastSnapAt > 10:
        takeSnapshot(app)
        needRedraw = true
    if autoRevertActive(app): needRedraw = true  # buffer reloaded from disk

    # Blink the editor caret without pinning the CPU: force a repaint ~2x/sec
    # only while the editor is focused; every other idle frame is skipped.
    if app.focus == "editor" and epochTime() - lastBlink >= 0.5:
      needRedraw = true; lastBlink = epochTime()

    # Skip the whole frame when nothing changed (idle CPU ~0). A pending reload
    # must still run its re-exec, so never skip while it's queued.
    if shotPath.len > 0: needRedraw = true   # --screenshot: keep drawing till it's taken
    if not needRedraw and not app.reloadPending: continue
    needRedraw = false

    if app.reloadPending:                     # recompile finished -> snapshot & re-exec
      if app.termActive >= 0 and app.termActive < app.terminals.len and
         app.terminals[app.termActive].pty.vt != nil and
         app.terminals[app.termActive].pty.alive:
        try:
          writeFile(termGridPath, app.terminals[app.termActive].pty.vt.serialize())
          putEnv("WKB_TERMGRID", termGridPath)
        except CatchableError: discard
      putEnv("WKB_CTL_KEEP", "1")             # the new image keeps our port + token
      execReload(app)                         # execv; only returns on failure
      delEnv("WKB_CTL_KEEP")
      app.reloadPending = false

    var consumed = false
    if app.diffActive and app.focus != "session":
      # The diff occupies the editor pane. Esc/q closes it; other editor-directed
      # keys are swallowed so the hidden buffer isn't edited. Mouse events pass
      # through (so you can click the session pane), and once focus is the
      # session, this is skipped -- you keep talking to the terminal/Claude.
      if e.kind == KeyDownEvent:
        if e.key in {KeyEsc, KeyQ}:
          closeDiff(app)
          # `q` also arrives as a TextInput; swallow it so it isn't typed into the
          # buffer now that the diff (which was consuming keys) is gone. (Esc has
          # no TextInput.)
          if e.key == KeyQ: suppressText = true
        else:
          app.diffPinned = true               # touched: it stays until Esc/q
          if e.key == KeyT:                   # word-level <-> side-by-side
            app.diffTokens = not app.diffTokens
            app.diffScroll = 0
      if e.kind in {KeyDownEvent, TextInputEvent}: consumed = true
    if not consumed and suppressText:
      suppressText = false
      if e.kind == TextInputEvent: consumed = true   # the char after e.g. "C-c e"
    # *Help* is read-only: q closes it (and goes back to where it was opened)
    if not consumed and app.focus == "editor" and app.isHelpBuffer and
       not app.paletteActive and not app.searchActive and e.kind == KeyDownEvent and
       e.key == KeyQ and e.mods * {CtrlPressed, AltPressed, GuiPressed} == {}:
      closeHelp(app); consumed = true; suppressText = true
    if not consumed:
      if app.searchActive and e.kind in {KeyDownEvent, TextInputEvent}:
        handleSearch(app, e); consumed = true
        # mouse events fall through: the panel's own handler (toggles, fields,
        # buttons) and the click-in-buffer-ends-search rule live further down
      elif app.paletteActive:
        handlePalette(app, e); consumed = true
      elif app.completionActive:
        consumed = handleCompletion(app, e)
    # Tab accepts the Copilot ghost-text completion when one is showing.
    if not consumed and app.focus == "editor" and not app.completionActive and
       e.kind == KeyDownEvent and e.key == KeyTab and app.ed.ghostText.len > 0:
      ghostAccept(app); consumed = true; suppressText = true
    # Tab on a block-opener line folds/unfolds instead of indenting: an org
    # #+begin_src header, or an Rmd ```{r} chunk fence (langMarkdown).
    if not consumed and app.focus == "editor" and not app.completionActive and
       e.kind == KeyDownEvent and e.key == KeyTab and
       app.ed.lang in {langOrg, langMarkdown}:
      let ln = strutils.strip(app.ed.getLineText(app.ed.currentLine)).toLowerAscii
      if ln.startsWith("#+begin_src") or ln.startsWith("```{r"):
        toggleFold(app); consumed = true; suppressText = true

    if not consumed and not app.paletteActive and not app.searchActive:
      if dispatch(app, e):
        consumed = true
        # A command/prefix ran from this keystroke; swallow the TextInput it may
        # also emit (e.g. M-x -> 'x', C-c e -> 'e') so it isn't typed anywhere.
        if e.kind == KeyDownEvent: suppressText = true

    # Vim modal editing (after commands, so bound chords still work).
    if not consumed and app.vimEnabled and app.focus == "editor" and
       not app.paletteActive and not app.completionActive and not app.searchActive:
      consumed = vimHandle(app, e)

    # Session-focused input goes straight to the live pane's pty (the standalone
    # terminal, or the current REPL session -- both are a Pty).
    if not consumed and not app.paletteActive and not app.completionActive and
       not app.searchActive and app.focus == "session":
      let ap = activePtyPtr()
      if ap != nil and ap[].alive:
        consumed = feedTerminalKey(ap[], e)

    if e.kind in {MouseMoveEvent, MouseDownEvent, MouseUpEvent}:
      lastMouse = (e.x, e.y)   # live proof of pointer delivery (XWayland check)

    if app.fontSize != fontSize:                 # zoom: re-open the fonts
      fontSize = app.fontSize
      setState("fontSize", $fontSize)            # remember across restarts
      font = openFont(fontPath, fontSize, metrics)
      bigFont = openFont(fontPath, fontSize * 3 div 2, bigMetrics)
      headingFonts = openHeadingFonts(fontSize)
      app.headingFonts = headingFonts
      boldFont = openFont(facePath("Bold"), fontSize, emMetrics)
      italicFont = openFont(facePath("Italic"), fontSize, emMetrics)
      boldItalicFont = openFont(facePath("BoldItalic"), fontSize, emMetrics)
      captionFont = openFont(fontPath, fontSize + 2, emMetrics)
      uiFont = openFont(fontPath, max(9, fontSize - 4), uiMetrics)
      uiLineH = uiMetrics.lineHeight
      uiBoldFont = openFont(facePath("Bold"), max(9, fontSize - 4), uiBoldMetrics)
      crumbFont = openFont(fontPath, max(8, fontSize - 6), crumbMetrics)
      crumbLineH = crumbMetrics.lineHeight
      lineH = metrics.lineHeight
      app.font = font; app.bigFont = bigFont
      app.ed.setFont(font)
      app.objects.setFont(font); app.help.setFont(font)
      app.ed.bigFont = bigFont; app.ed.headingFonts = headingFonts
      applyEmphasisFonts(app.ed)
      for b in app.buffers.mitems:
        b.ed.setFont(font); b.ed.bigFont = bigFont; b.ed.headingFonts = headingFonts
        applyEmphasisFonts(b.ed)

    screen = getWindowLayout()
    let lay = if app.srcEdit: laySrc
              elif (app.sessions.len > 0 or app.terminals.len > 0) and not app.sessionHidden: layPlain
              else: layBare
    # The top bar: the header bar (the window's title bar, when the system's
    # is off) or the toolbar under the system's; hidden only when it is not
    # what moves the window.
    let toolbarH = if gToolbar or gHeaderBar: headerHeight(uiLineH) else: 0
    if toolbarH == 0: toolbarMenuOpen = false      # its [☰] menu goes with it
    if menuActive: toolbarMenuOpen = false         # the menus are in the menu bar
    # The breadcrumb strip: a thin band of chrome under the header bar naming
    # the file and the headings the view is in (wkbcrumbs).
    # The strip shows only under a heading: at the top level of the file there
    # is no path into it, and the status bar names the file instead.
    let crumbH = if gBreadcrumbs and app.ed.headingPathAtTop().len > 0: crumbLineH + 6
                 else: 0
    var cells = resolve(lay, screen.width, screen.height - toolbarH - crumbH, lineH)
    for _, c in cells.mpairs: c.y += toolbarH + crumbH   # panes below the bars

    # --- header toolbar: chips that run commands, plus a [☰] menu -----------
    const tbBtns = [("Open", "open-file"), ("Save", "save"),
                    ("Export", "export"), ("Find", "find"),
                    ("▲", "prev-landmark"), ("▼", "next-landmark"),
                    ("Edit", "src-edit-block")]
    const tbMenu = [("Save As\u2026", "save-as"),
                    ("Accept change", "criticmarkup-accept"),
                    ("Reject change", "criticmarkup-reject"),
                    ("Accept all", "criticmarkup-accept-all"),
                    ("Reject all", "criticmarkup-reject-all"),
                    ("Mark DONE", "criticmarkup-mark-done"),
                    ("Clean DONE", "criticmarkup-clean-done"),
                    ("Increase font", "zoom-in"), ("Decrease font", "zoom-out")]
    const iconCmds = ["open-file", "save", "export", "find",   # hand-drawn icons
                      "src-edit-block"]
    let tabCloseW = 16                       # a tab's close button
    var header: HeaderLayout
    template buildHeader() =
      if toolbarH > 0:
        var btns: seq[HeaderButton]
        for (label, cmd) in tbBtns:
          btns.add (cmd, if cmd in iconCmds: IconButtonW
                         else: measureText(uiFont, label).w + 16)
        var tw: seq[int]
        if gBufferTabs:
          for b in app.buffers:
            let nm = (if b.ed.changed: "*" else: "") & bufName(b)
            tw.add measureText(uiFont, nm).w + 22 + tabCloseW
        header = layoutHeader(screen.width, toolbarH, btns, tw, app.curBuf,
                              gHeaderBar, tabCloseW, not menuActive)
    buildHeader()
    var menuRects: seq[tuple[r: Rect; cmd, label: string]]
    if toolbarMenuOpen:
      var mw = 24
      for (label, _) in tbMenu: mw = max(mw, measureText(app.font, label).w + 24)
      var my = toolbarH
      for (label, cmd) in tbMenu:
        menuRects.add (rect(toolbarMenuX - mw, my, mw, lineH + 6), cmd, label)
        my += lineH + 6

    # Toolbar / menu clicks -- run a command, toggle the menu, or dismiss it.
    if e.kind == MouseDownEvent and e.button == LeftButton and
       gStatusCircleClick != nil and not toolbarMenuOpen and
       e.x >= gStatusCircleRect.x and e.x < gStatusCircleRect.x + gStatusCircleRect.w and
       e.y >= gStatusCircleRect.y and e.y < gStatusCircleRect.y + gStatusCircleRect.h:
      gStatusCircleClick(app)
      consumed = true
    # A press held on the header bar's empty space: dragging it moves the
    # window (started here, not on the press, so a double-click still arrives).
    if barDrag.armed:
      if e.kind == MouseMoveEvent:
        if barDrag.motion(e.x, e.y) == daMove:
          discard windowOp(woMove)
          barDrag.release()
        consumed = true
      elif e.kind in {MouseUpEvent, MouseDownEvent}:
        barDrag.release()
        if e.kind == MouseUpEvent: consumed = true
    # No system frame: the window's edges resize it, before anything below
    # takes the press (the compositor does the resizing).
    if gHeaderBar and not consumed and e.kind == MouseDownEvent and
       e.button == LeftButton and not isMaximized():
      let (onEdge, edge) = resizeEdgeAt(screen.width, screen.height, e.x, e.y)
      if onEdge and windowOp(woResize, edge): consumed = true
    proc closeTab(app: var App; idx: int) =
      if app.buffers.len <= 1: quitCmd(app)   # the last tab closes the window
      else: killBufferAt(app, idx)
    if e.kind == MouseDownEvent and not consumed and
       (toolbarMenuOpen or (toolbarH > 0 and e.y < toolbarH)):
      var chromeHit = true
      if toolbarMenuOpen:                   # any click resolves the open menu
        if e.button == LeftButton:
          for it in menuRects:
            if e.x >= it.r.x and e.x < it.r.x + it.r.w and
               e.y >= it.r.y and e.y < it.r.y + it.r.h:
              if gCommands.hasKey(it.cmd): gCommands[it.cmd].run(app)
              break
        toolbarMenuOpen = false
      else:
        let it = header.hitHeader(e.x, e.y)
        case e.button
        of LeftButton:
          case it.part
          of hpButton:
            if gCommands.hasKey(it.cmd): gCommands[it.cmd].run(app)
            else: app.msg = it.cmd & " unavailable"
          of hpMenu: toolbarMenuOpen = true; toolbarMenuX = it.r.x + it.r.w
          of hpPrev: prevBuffer(app)
          of hpNext: nextBuffer(app)
          of hpTab: switchToBuffer(app, it.idx)
          of hpTabClose: closeTab(app, it.idx)
          of hpMinimize: discard windowOp(woMinimize)
          of hpMaximize: discard windowOp(woToggleMaximize)
          of hpClose: discard windowOp(woClose)   # as the system's close: unsaved work is guarded
          of hpDrag:
            if gHeaderBar:                    # GNOME: drag moves, double-click maximizes
              if barDrag.press(e.x, e.y, epochTime(), e.clicks) == daToggleMaximize:
                discard windowOp(woToggleMaximize)
          of hpNone: chromeHit = false
        of RightButton:
          if it.part == hpDrag and gHeaderBar: discard windowOp(woMenu)
        of MiddleButton:
          if it.part in {hpTab, hpTabClose}: closeTab(app, it.idx)
        buildHeader()                         # a tab may have gone, or the buffer changed
      if chromeHit: consumed = true
    if e.kind == MouseDownEvent and not consumed and crumbH > 0 and
       e.y >= toolbarH and e.y < toolbarH + crumbH:
      consumed = true                       # the strip is chrome: never the text's
      if e.button == LeftButton:
        for (r, c) in crumbRects:
          if e.x >= r.x and e.x < r.x + r.w:
            case c.kind
            of ckHeading: app.ed.goToHeading(c.pos); app.focus = "editor"
            of ckFile: app.ed.goToHeading(0); app.focus = "editor"
            of ckRoot, ckFolder:            # a folder: open a file from it
              app.paletteDir = c.target
              openPalette(app, pmFiles)
            of ckGap: discard
            break

    # --- find/replace panel: its toggles, fields and buttons -----------------
    if app.searchActive and e.kind == MouseDownEvent and e.button == LeftButton and
       not consumed:
      for h in searchHitRects:
        if e.x >= h.r.x and e.x < h.r.x + h.r.w and
           e.y >= h.r.y and e.y < h.r.y + h.r.h:
          case h.kind
          of 't':
            case h.id
            of 0: app.searchRegex = not app.searchRegex
            of 1: app.searchCase = not app.searchCase
            else: app.searchWord = not app.searchWord
            recomputeMatches(app); gotoCurrentMatch(app)
          of 'f':
            app.searchField = if h.id == 0: sfQuery else: sfReplace
          of 'b':
            case h.id
            of 0: searchNext(app)
            of 1: replaceCurrent(app)
            of 2: findAllMatches(app)
            else: replaceAll(app)
          else: discard
          consumed = true
          break

    # --- Draggable panel dividers -------------------------------------------
    # Grab a divider (with a few px of tolerance around the 2px hairline), drag
    # to resize the fixed pane, and persist the sizes on release. `cells` still
    # holds this frame's geometry, so a move computes the new pixel size from
    # the pane edge that stays put; the rebuilt layout tracks the pointer.
    if e.kind == MouseDownEvent and e.button == LeftButton and dragDiv.len == 0 and
       not consumed:
      for dn in ["divH1", "divH2", "divV"]:
        if cells.hasKey(dn):
          let r = cells[dn]
          if e.x >= r.x - 3 and e.x < r.x + r.w + 3 and
             e.y >= r.y - 3 and e.y < r.y + r.h + 3:
            dragDiv = dn; consumed = true; break
    elif e.kind == MouseUpEvent and dragDiv.len > 0:
      setState("pane.sessionH", $paneSessionH)
      setState("pane.rightW", $paneRightW)
      setState("pane.objectsH", $paneObjectsH)
      dragDiv = ""; consumed = true
    elif e.kind == MouseMoveEvent and dragDiv.len > 0:
      case dragDiv
      of "divH1":                         # editor/session split: bottom pane height
        if cells.hasKey("session"):
          let s = cells["session"]
          paneSessionH = clampi((s.y + s.h) - e.y, 3 * lineH, screen.height - 6 * lineH)
      of "divH2":                         # objects/help split: objects height
        if cells.hasKey("objects"):
          let o = cells["objects"]
          paneObjectsH = clampi(e.y - o.y, 2 * lineH, screen.height - 6 * lineH)
      of "divV":                          # left/right split: side-column width
        paneRightW = clampi(screen.width - e.x, 160, screen.width - 240)
      else: discard
      rebuildLayouts()
      consumed = true

    if e.kind == MouseDownEvent and dragDiv.len == 0 and not consumed:  # click a pane to focus it
      # Clicking back into the buffer dismisses the find panel (like Esc);
      # panel clicks were consumed above, so this only catches the buffer.
      if app.searchActive and cells.hasKey("editor"):
        let er = cells["editor"]
        if e.x >= er.x and e.x < er.x + er.w and e.y >= er.y and e.y < er.y + er.h:
          app.endSearch()
      for nm in ["editor", "session", "objects", "help"]:
        if cells.hasKey(nm):
          let r = cells[nm]
          if e.x >= r.x and e.x < r.x + r.w and e.y >= r.y and e.y < r.y + r.h:
            app.focus = nm
      # click on the session tab bar: [_] to minimize, a chip to select, or the
      # chip's [x] to close that one tab.
      if cells.hasKey("session"):
        let r = cells["session"]
        if e.y >= r.y and e.y < r.y + sessionBarH(lineH):
          let lay = sessionTabLayout(app, r, lineH)
          if e.x >= lay.minimize.x - 3:         # [_] minimize the panel
            app.sessionHidden = true; app.focus = "editor"
          else:
            if lay.prev.w > 0 and e.x >= lay.prev.x and e.x < lay.prev.x + lay.prev.w:
              stepTab(app, -1)                  # ◀
            elif lay.next.w > 0 and e.x >= lay.next.x and e.x < lay.next.x + lay.next.w:
              stepTab(app, 1)                   # ▶
            else:
              for c in lay.chips:
                if e.x >= c.r.x and e.x < c.r.x + c.r.w:
                  if e.x >= c.xr.x - 3 and e.x < c.xr.x + c.xr.w + 3:
                    closeTab(app, c.key)        # the tab's ×
                  else: selectTab(app, c.key)
                  break
    # Chrome colors from the active theme (re-read each frame so a palette
    # theme-switch takes effect immediately).
    let bg = app.theme.windowBg
    let sessBg = app.theme.panelBg
    let statusBg = app.theme.statusBg
    let statusFg = app.theme.statusFg
    fillRect(rect(0, 0, screen.width, screen.height), bg)

    var editorRect = rect(0, 0, screen.width, screen.height)
    # Route: a wheel goes to the pane under the pointer; other unconsumed input
    # goes to the focused pane. Everything else gets noEvent.
    # The completion popup is NON-MODAL: it floats over the editor but must not
    # block typing (you keep typing and it refines). Only the palette and search
    # minibuffers are true modal overlays that capture editor input.
    let overlay = app.paletteActive or app.searchActive
    proc evFor(name: string): Event =
      if overlay: return noEvent
      if e.kind == MouseWheelEvent:
        if cells.hasKey(name):
          let r = cells[name]
          if lastMouse.x >= r.x and lastMouse.x < r.x + r.w and
             lastMouse.y >= r.y and lastMouse.y < r.y + r.h: return e
        return noEvent
      if not consumed and name == app.focus: return e
      return noEvent

    if cells.hasKey("editor") and app.diffActive:
      # Two-pane diff, drawn INTO the editor cell (the session/terminal pane
      # below stays live so you can keep interacting). Removed lines red (left),
      # added green (right); wheel over it scrolls; Esc/q closes.
      let r = cells["editor"]
      editorRect = r
      let charW = max(1, measureText(app.font, "0").w)
      fillRect(r, bg)
      fillRect(rect(r.x, r.y, r.w, lineH), app.theme.tabBarBg)
      let left = diffSecondsLeft(app)
      discard drawText(app.font, r.x + 6, r.y,
        "DIFF  " & app.diffTitle & "     " &
        (if app.diffTokens: "words" else: "side-by-side") & " (t) · Esc/q close · wheel scroll" &
        (if left >= 0: " · closes in " & $left & "s unless touched" else: " · pinned"),
        app.theme.chipActiveFg, app.theme.tabBarBg)
      let bodyY = r.y + lineH
      let rows = max(1, (r.h - lineH) div lineH)
      let overDiff = lastMouse.x >= r.x and lastMouse.x < r.x + r.w and
                     lastMouse.y >= r.y and lastMouse.y < r.y + r.h
      if overDiff and e.kind in {MouseWheelEvent, MouseDownEvent}:
        app.diffPinned = true                 # touched: it stays until Esc/q
      if e.kind == MouseWheelEvent and overDiff:
        app.diffScroll -= e.wheelLines   # wheel up (positive) = earlier lines
      let redFg = app.theme.ed.fg[TokenClass.Red]
      let greenFg = app.theme.ed.fg[TokenClass.Green]
      let removedBg = blend(bg, redFg, 22)
      let addedBg = blend(bg, greenFg, 22)
      let gapBg = blend(bg, app.theme.dimFg, 12)
      if app.diffTokens:
        # Word-level: one column, paragraphs wrapped to the pane, removed words
        # red and added words green in place; unchanged stretches collapse.
        let layout = diffLayout(app, r.w - 16)
        app.diffScroll = max(0, min(app.diffScroll, max(0, layout.len - rows)))
        var y = bodyY
        for li in app.diffScroll ..< min(layout.len, app.diffScroll + rows):
          for piece in layout[li]:
            let (fg, pbg) = case piece.kind
              of '-': (redFg, removedBg)
              of '+': (greenFg, addedBg)
              of 'g': (app.theme.dimFg, gapBg)
              else: (app.theme.ed.fg[TokenClass.None], bg)
            if pbg != bg:
              fillRect(rect(r.x + 8 + piece.x, y, measureText(app.font, piece.text).w, lineH), pbg)
            discard drawText(app.font, r.x + 8 + piece.x, y, piece.text, fg, pbg)
          y += lineH
      else:
        let total = app.diffL.len
        app.diffScroll = max(0, min(app.diffScroll, max(0, total - rows)))
        let colW = (r.w - 4) div 2
        let leftX = r.x
        let rightX = r.x + colW + 4
        fillRect(rect(r.x + colW + 1, bodyY, 2, r.h - lineH), app.theme.dividerColor)
        var y = bodyY
        for idx in app.diffScroll ..< min(total, app.diffScroll + rows):
          let lk = app.diffLK[idx]; let rk = app.diffRK[idx]
          let lbg = if lk == '-': removedBg elif rk == '+': gapBg else: bg
          let rbg = if rk == '+': addedBg elif lk == '-': gapBg else: bg
          let lfg = if lk == '-': redFg else: app.theme.ed.fg[TokenClass.None]
          let rfg = if rk == '+': greenFg else: app.theme.ed.fg[TokenClass.None]
          fillRect(rect(leftX, y, colW, lineH), lbg)
          fillRect(rect(rightX, y, r.x + r.w - rightX, lineH), rbg)
          discard drawText(app.font, leftX + 4, y,
            (if lk == '-': "- " else: "  ") & app.diffL[idx], lfg, lbg)
          discard drawText(app.font, rightX + 4, y,
            (if rk == '+': "+ " else: "  ") & app.diffR[idx], rfg, rbg)
          y += lineH
    elif cells.hasKey("editor"):
      editorRect = cells["editor"]
      block:                           # per-extension reading margin: the editor
        # applies it per line (prose only; code blocks & tables stay full width).
        var ext = splitFile(app.filePath).ext.toLowerAscii.strip(chars = {'.'})
        if ext.len == 0:               # *scratch*, *Help*: no file, go by the mode
          ext = case app.ed.lang
                of langOrg: "org"
                of langMarkdown: "md"
                else: ""
        let want = gReadingMargins.getOrDefault(ext, 0)
        app.ed.readingMargin = min(want, max(0, (editorRect.w - 240) div 2))  # keep >=240px of text
      let act = app.ed.draw(evFor("editor"), editorRect, focused = app.focus == "editor" and not overlay)
      if act.kind == ctrlClick:              # Ctrl+click: an org link opens it,
        app.ed.gotoPos(act.pos)              # a [cite:@key] jumps to its BibTeX
        if linkAtCursor(app).len == 0:
          let key = keyAtPoint(app.ed.getLineText(app.ed.currentLine),
                               app.cursorByte, maxDist = 12)
          if key.len > 0:
            app.msg = citeGoto(app, key)
          else:
            openLink(app)                    # else the link behaviour (or its
        else: openLink(app)                  # "no link at cursor" message)
      elif e.kind == MouseDownEvent and e.button == LeftButton and
           not overlay and app.focus == "editor" and app.ed.lang == langOrg and
           e.x >= editorRect.x and e.x < editorRect.x + editorRect.w and
           e.y >= editorRect.y and e.y < editorRect.y + editorRect.h and
           linkAtCursor(app).len > 0:
        openLink(app)              # plain click on an org link follows it
      # Always-on completion: after a printable edit reaches the editor, refresh
      # Completion providers (packages: wkb-lsp's popup, wkb-copilot's ghost
      # text) hear about each typed char / backspace through "after-edit";
      # they must not wait on a server here (see their tick hooks).
      if not overlay and app.focus == "editor" and app.docLang.len > 0:
        let edited =
          (e.kind == TextInputEvent and not consumed) or
          (e.kind == KeyDownEvent and e.key == KeyBackspace)
        if edited:
          app.runHooks("after-edit")   # Copilot ghost-text suggestion, etc.
    if cells.hasKey("session"):
      let r = cells["session"]
      fillRect(r, sessBg)
      let bh = sessionBarH(lineH)          # top row = session tab bar
      # tab bar, in the header bar's style: pill tabs (the current one filled,
      # the hovered one tinted) with a state dot and a close × shown on the
      # current and hovered ones, flat buttons that light up under the pointer.
      let barBg = app.theme.tabBarBg
      fillRect(rect(r.x, r.y, r.w, bh), barBg)
      fillRect(rect(r.x, r.y + bh - 1, r.w, 1), app.theme.dividerColor)
      let curKey = app.currentTabKey()
      let tabLay = sessionTabLayout(app, r, lineH)
      proc hover(q: Rect): bool =
        q.w > 0 and lastMouse.x >= q.x and lastMouse.x < q.x + q.w and
          lastMouse.y >= q.y and lastMouse.y < q.y + q.h
      var cx = r.x + 6                     # where the tabs end (job strip after)
      for c in tabLay.chips:
        let active = c.key == curKey
        let hot = hover(c.r)
        var chipBg = barBg
        if active: chipBg = app.theme.chipActiveBg
        elif hot: chipBg = app.theme.chipBg
        if chipBg != barBg: fillRounded(c.r, c.r.h div 2, chipBg)
        let chipFg = if active: app.theme.chipActiveFg else: app.theme.chipFg
        let t = tabInfo(app, c.key)
        let d = dotSize(lineH)
        fillRounded(rect(c.r.x + 10, c.r.y + (c.r.h - d) div 2, d, d), d div 2,
                    stateColor(t))
        let tx = c.r.x + 10 + d + 6
        discard drawText(app.font, tx, c.r.y + (c.r.h - lineH) div 2,
                         fitText(app.font, chipText(t), c.xr.x - 6 - tx),
                         chipFg, chipBg)
        if active or hot:                  # the close ×, red under the pointer
          let cs = max(8, c.xr.w div 2)
          if hover(c.xr):
            fillRounded(c.xr, c.xr.w div 2, app.theme.closeBg)
            drawCross(c.xr, color(255, 255, 255), cs)
          else:
            drawCross(c.xr, chipFg, cs)
        cx = c.r.x + c.r.w + 4
      for (ar, glyph) in [(tabLay.prev, "◀"), (tabLay.next, "▶")]:
        if ar.w == 0: continue             # everything fits: no arrows
        let abg = if hover(ar): app.theme.chipBg else: barBg
        if abg != barBg: fillRounded(ar, 6, abg)
        let gw = measureText(app.font, glyph).w
        discard drawText(app.font, ar.x + (ar.w - gw) div 2,
                         ar.y + (ar.h - lineH) div 2, glyph, app.theme.chipFg, abg)
      if tabLay.prev.w > 0: cx = r.x + r.w   # arrows fill the bar: no job strip
      let mr = tabLay.minimize             # [_] minimize button
      block jobStripDraw:            # right-aligned: the run(s) in flight + queue
        let strip = jobStrip(app)
        if strip.len == 0: break jobStripDraw
        let sw = measureText(app.font, strip).w
        let sx = max(cx + 8, mr.x - sw - 8)
        if sx + 40 < mr.x:           # (drop it rather than overlap the tabs)
          discard drawText(app.font, sx, r.y + (bh - lineH) div 2, strip,
                           app.theme.chipActiveFg, barBg)
      if hover(mr): fillRounded(mr, 6, app.theme.chipBg)
      # the "_" as a short bar, low in the button, like the window's minimize
      let uw = max(8, mr.w * 2 div 5)
      fillRect(rect(mr.x + (mr.w - uw) div 2, mr.y + (mr.h + uw) div 2 - 2, uw, 2),
               app.theme.chipFg)
      let body = rect(r.x, r.y + bh, r.w, max(lineH, r.h - bh))
      let rows = max(1, body.h div lineH)
      let charW = max(1, measureText(app.font, "0").w)
      let ap = activePtyPtr()
      var visText: seq[string]     # text of each drawn body row (for select/copy)
      var copyNow = false
      block termSelect:            # drag to select, copy on release
        if ap == nil: break termSelect
        let inBody = lastMouse.x >= body.x and lastMouse.x < body.x + body.w and
                     lastMouse.y >= body.y and lastMouse.y < body.y + body.h
        let sr = max(0, (lastMouse.y - body.y) div lineH)
        let sc = max(0, (lastMouse.x - body.x) div charW)
        if e.kind == MouseDownEvent and e.button == LeftButton and inBody:
          selecting = true; selHas = false; selA = (sr, sc); selB = (sr, sc)
        elif e.kind == MouseMoveEvent and selecting:
          selB = (sr, sc)
        elif e.kind == MouseUpEvent and selecting:
          selecting = false; selHas = selA != selB; copyNow = selHas
      if ap != nil and ap[].vt != nil:
        # Every tab -- REPL session, shell, agent -- is a screen-grid emulator
        # (cursor-addressed TUIs like claude render here; a session's grid
        # leaves out its run driver's lines). Colored cell runs + block cursor.
        let vt = ap[].vt
        if ap[].alive: setPtySize(ap[], rows, max(1, body.w div charW))
        if termRepaintFrames > 0:          # post-reload: repaint once sized
          nudgeRepaint(ap[]); dec termRepaintFrames
        setVtColors(ap[], app.theme.termFg, app.theme.panelBg)
        # Wheel: on the primary screen scroll our own scrollback; on the alt
        # screen (TUIs) hand the wheel to the app -- as an encoded mouse event
        # if it asked for mouse reporting, else as arrow keys ("alt scroll").
        let overBody = lastMouse.x >= body.x and lastMouse.x < body.x + body.w and
                       lastMouse.y >= body.y and lastMouse.y < body.y + body.h
        if e.kind == MouseWheelEvent and overBody and ap[].alive:
          if vt.mouseRep:
            let btn = if e.y > 0: 64 else: 65      # 64 = wheel up, 65 = wheel down
            let col = max(1, (lastMouse.x - body.x) div charW + 1)
            let row = max(1, (lastMouse.y - body.y) div lineH + 1)
            let ev = if vt.mouseSgr: "\e[<" & $btn & ";" & $col & ";" & $row & "M"
                     else: "\e[M" & $chr(32 + btn) & $chr(32 + col) & $chr(32 + row)
            for _ in 0 ..< abs(e.wheelLines): feed(ap[], ev)
          elif vt.inAlt:
            let arrow = if e.y > 0: "\e[A" else: "\e[B"
            for _ in 0 ..< abs(e.wheelLines): feed(ap[], arrow)
          else:
            vt.scrollView(e.wheelLines)
        let atTail = vt.viewOffset == 0
        for ry in 0 ..< vt.rows:
          let vrow = vt.viewRow(ry)
          var cxp = 0
          while cxp < vt.cols:                  # coalesce same-attribute cells
            let c0 = vrow[cxp]
            var run = ""
            var cxe = cxp
            while cxe < vt.cols:
              let c = vrow[cxe]
              if c.fg != c0.fg or c.bg != c0.bg or c.inv != c0.inv: break
              run.add (if c.ch.len == 0: " " else: c.ch)
              inc cxe
            let fg = if c0.inv: c0.bg else: c0.fg
            let bg = if c0.inv: c0.fg else: c0.bg
            discard drawText(app.font, body.x + cxp * charW, body.y + ry * lineH, run, fg, bg)
            cxp = cxe
          var rowStr = ""                       # full-width row text (for selection)
          for c in vrow: rowStr.add (if c.ch.len == 0: " " else: c.ch)
          visText.add rowStr
        if ap[].alive and atTail:               # block cursor (inverse cell)
          let cc = vt.grid[vt.cy][vt.cursorCol]
          let cxr = body.x + vt.cursorCol * charW
          let cyr = body.y + vt.cy * lineH
          fillRect(rect(cxr, cyr, charW, lineH), app.theme.termFg)
          discard drawText(app.font, cxr, cyr, (if cc.ch.len == 0: " " else: cc.ch),
                           app.theme.panelBg, app.theme.termFg)
        if vt.viewOffset > 0:                    # scrollback indicator
          discard drawText(app.font, body.x + body.w - 7 * charW, body.y,
            "[+" & $vt.viewOffset & "]", app.theme.dimFg, app.theme.panelBg)
        if not ap[].alive:
          let hint = if ap[].driverView: "[session ended -- its next run starts a fresh one]"
                     else: "[process ended -- Esc-hide, reopen with M-x terminal]"
          discard drawText(app.font, body.x + 4, body.y + (vt.rows) * lineH,
            hint, app.theme.dimFg, sessBg)
      else:
        discard drawText(app.font, body.x + 4, body.y,
          "no session yet -- run a src block (C-c C-c) or M-x terminal",
          app.theme.dimFg, sessBg)
      # selection highlight + copy-on-release (over whichever content was drawn)
      if (selecting or selHas or copyNow) and visText.len > 0:
        var a = selA
        var b = selB
        if (a.r, a.c) > (b.r, b.c): swap a, b
        var txt = ""
        for row in a.r .. b.r:
          if row < 0 or row >= visText.len: continue
          let line = visText[row]
          let cS = (if row == a.r: min(a.c, line.len) else: 0)
          let cE = (if row == b.r: min(b.c, line.len) else: line.len)
          if cE > cS:
            let hx = body.x + cS * charW
            fillRect(rect(hx, body.y + row * lineH, (cE - cS) * charW, lineH), app.theme.ed.selBg)
            discard drawText(app.font, hx, body.y + row * lineH,
                             line[cS ..< cE], app.theme.termFg, app.theme.ed.selBg)
          if copyNow:
            txt.add line[cS ..< max(cS, cE)].strip(leading = false, trailing = true)
            if row < b.r: txt.add "\n"
        if copyNow and txt.len > 0:
          putClipboardText(txt); app.msg = "copied " & $txt.len & " chars"
    if cells.hasKey("objects"):
      fillRect(cells["objects"], sessBg)
      discard app.objects.draw(evFor("objects"), cells["objects"], focused = app.focus == "objects")
    if cells.hasKey("help"):
      fillRect(cells["help"], sessBg)
      discard app.help.draw(evFor("help"), cells["help"], focused = app.focus == "help")
    for dn in dividerNames:
      if cells.hasKey(dn):
        fillRect(cells[dn], if dn == dragDiv: statusFg else: app.theme.dividerColor)
    if cells.hasKey("status") and app.searchActive:
      drawSearch(app, cells["status"], lineH, uiFont, uiLineH)
    elif cells.hasKey("status"):
      # A doom-modeline-style status line. Left: a thin bar showing where the
      # visible lines sit in the buffer, then line:col, the vim mode, running
      # jobs and the message. Right, inward from the edge: the status circle,
      # the language, the indentation ("spc: 2") and the file's location in
      # fish/nicy style (~/D/O/C/wkbenchless/README.org). The left text is cut
      # with an ellipsis rather than run under the right side.
      let sr = cells["status"]
      fillRect(sr, statusBg)
      let ty = sr.y + (sr.h - uiLineH) div 2
      # -- position bar: the track is the whole buffer, the thumb what is visible
      let barW = 6
      let track = rect(sr.x + 6, sr.y + 3, barW, max(4, sr.h - 6))
      fillRect(track, blend(statusBg, statusFg, 18))
      block:
        let total = max(1, app.ed.getLineCount())
        let visible = clamp(app.ed.span, 1, total)
        let thumbH = max(3, track.h * visible div total)
        let room = track.h - thumbH
        let maxFirst = max(1, total - visible)
        let thumbY = track.y + room * min(app.ed.firstLine.int, maxFirst) div maxFirst
        fillRect(rect(track.x, thumbY, barW, thumbH), blend(statusBg, statusFg, 70))
      # -- right side, outward from the edge
      let circleR = 6
      let circleGap = 10              # padding on each side of the circle
      let circleW = circleR * 2 + circleGap
      block:
        let circleColor = gStatusCircle
        let cx = sr.x + sr.w - circleGap - circleR
        let cy = ty + uiLineH div 2
        gStatusCircleRect = rect(cx - circleR - 2, cy - circleR - 2,
                                 circleR * 2 + 5, circleR * 2 + 5)
        for dy in -circleR .. circleR:
          let dx = sqrt(float(circleR*circleR - dy*dy)).int
          fillRect(rect(cx - dx, cy + dy, dx * 2, 1), circleColor)
      let gap = 14
      var rx = sr.x + sr.w - circleW - 8   # the right edge of the next item
      # The path lives in the breadcrumb strip when it is on.
      let where = if crumbH > 0: (if app.ed.changed: "[+]" else: "")
                  else: (if app.filePath.len > 0: shortPath(app.filePath, getHomeDir())
                         else: "*scratch*") & (if app.ed.changed: " [+]" else: "")
      for item in [langLabel(app), "spc: " & $app.ed.tabSize, where]:
        if item.len == 0: continue
        let w = measureText(uiFont, item).w
        discard drawText(uiFont, rx - w, ty, item, statusFg, statusBg)
        rx -= w + gap
      # -- left side: position, mode, jobs, message -- cut to what fits
      let vimTag =
        if not app.vimEnabled: ""
        else:
          case app.vimMode
          of vmInsert: "   -- INSERT --"
          of vmVisual: "   -- VISUAL --"
          of vmVisualLine: "   -- VISUAL LINE --"
          of vmNormal: "   -- NORMAL --"
      let jobsTag = runningJobsLabel(app)
      var left = $(app.ed.currentLine + 1) & ":" & $(app.ed.currentCol + 1) & vimTag &
        (if jobsTag.len > 0: "   [jobs: " & jobsTag & "]" else: "") &
        (if app.msg.len > 0: "   " & app.msg else: "")
      let lx = track.x + barW + 8
      let room = rx + gap - 12 - lx
      if measureText(uiFont, left).w > room:
        while left.len > 0 and measureText(uiFont, left & "\u2026").w > room:
          var n = left.len - 1              # drop one whole UTF-8 character
          while n > 0 and (left[n].ord and 0xC0) == 0x80: dec n
          left.setLen(n)
        left.add "\u2026"
      discard drawText(uiFont, lx, ty, left, statusFg, statusBg)

    if app.completionActive:
      drawCompletion(app, editorRect, lineH)
    if app.paletteActive:
      drawPalette(app, editorRect, lineH)

    # --- the breadcrumb strip, under the header bar ---------------------------
    crumbRects.setLen 0
    if crumbH > 0:
      let y0 = toolbarH
      # A shade darker than the header bar above it, so it reads as its own
      # band of the chrome (more on a dark theme, where a step barely shows).
      let hb = app.theme.tabBarBg
      let light = (hb.r.int + hb.g.int + hb.b.int) > 3 * 128
      let barBg = blend(hb, color(0, 0, 0), if light: 14 else: 30)
      fillRect(rect(0, y0, screen.width, crumbH), barBg)
      var cs: seq[Crumb]
      if app.filePath.len > 0 and not app.filePath.startsWith("*"):
        cs = pathCrumbs(app.filePath, getHomeDir())
      else:
        cs = @[Crumb(kind: ckFile, text: (if app.filePath.len > 0: app.filePath else: "*scratch*"))]
      for pos in app.ed.headingPathAtTop():
        cs.add Crumb(kind: ckHeading, text: headingTitle(app.ed.lineTextAt(pos)), pos: pos)
      let pad = 5
      let measure = proc(t: string): int = measureText(crumbFont, t).w
      cs = fitCrumbs(cs, screen.width - 24, measure, pad)
      let sepW = measure(Sep)
      let ty = y0 + (crumbH - crumbLineH) div 2
      let dim = blend(barBg, app.theme.chipFg, 62)       # folders: a step back
      let sepFg = blend(barBg, app.theme.chipFg, 40)
      var x = 12
      for i, c in cs:
        if i > 0:
          discard drawText(crumbFont, x, ty, Sep, sepFg, barBg)
          x += sepW
        let r = rect(x, y0 + 2, measure(c.text) + 2 * pad, crumbH - 4)
        let hover = c.kind != ckGap and lastMouse.y >= y0 and lastMouse.y < y0 + crumbH and
                    lastMouse.x >= r.x and lastMouse.x < r.x + r.w
        let bg = if hover: blend(barBg, app.theme.chipFg, 12) else: barBg
        if hover: fillRounded(r, 6, bg)
        let fg = if c.kind in {ckFile, ckHeading}: app.theme.chipFg else: dim
        discard drawText(crumbFont, x + pad, ty, c.text, fg, bg)
        crumbRects.add (r, c)
        x += r.w

    # --- the header bar (drawn above the panes) + its [☰] menu ---------------
    # Flat buttons that light up under the pointer, pill tabs (the current
    # one filled, a close × on it and on the one hovered), round window
    # controls: GNOME's header bar with Merenda's document tabs.
    if toolbarH > 0:
      let barBg = app.theme.tabBarBg
      fillRect(rect(0, 0, screen.width, toolbarH), barBg)
      if crumbH == 0:                       # (else the strip below ends the chrome)
        fillRect(rect(0, toolbarH - 1, screen.width, 1), app.theme.dividerColor)
      let hot = if lastMouse.y >= 0 and lastMouse.y < toolbarH:
                  header.hitHeader(lastMouse.x, lastMouse.y)
                else: HeaderItem(part: hpNone)
      let textY = (toolbarH - uiLineH) div 2    # the bar's text: the UI font
      var hasTabs = false
      for it in header.items:
        if it.part == hpTab: hasTabs = true
      if not hasTabs and app.buffers.len > 0:
        # no tabs: the document's name, centred, as a window title
        let t = (if app.ed.changed: "*" else: "") &
                bufName(app.buffers[clamp(app.curBuf, 0, app.buffers.high)])
        let tw = measureText(uiBoldFont, t).w
        let tx = max(header.tabsLeft, (screen.width - tw) div 2)
        if tx + tw <= header.tabsRight:
          discard drawText(uiBoldFont, tx, textY, t, app.theme.chipFg, barBg)
      for it in header.items:
        let isHot = hot.part == it.part and hot.r == it.r or
                    (it.part == hpTab and hot.part == hpTabClose and hot.idx == it.idx)
        case it.part
        of hpButton, hpMenu, hpPrev, hpNext:
          var bg = barBg
          if isHot or (it.part == hpMenu and toolbarMenuOpen):
            bg = app.theme.chipBg
            fillRounded(it.r, 6, bg)
          let fg = app.theme.chipFg
          if it.part == hpMenu:                  # three bars
            let bx = it.r.x + it.r.w div 2 - 7
            let by = it.r.y + it.r.h div 2 - 5
            for k in 0 .. 2: fillRect(rect(bx, by + k * 5, 14, 2), fg)
          elif it.part in {hpPrev, hpNext}:
            let lbl = if it.part == hpPrev: "◀" else: "▶"
            let tw = measureText(uiFont, lbl).w
            discard drawText(uiFont, it.r.x + (it.r.w - tw) div 2, textY, lbl, fg, bg)
          else:
            case it.cmd
            of "open-file":   drawOpenIcon(it.r, fg)
            of "save":        drawSaveIcon(it.r, fg)
            of "export":      drawExportIcon(it.r, fg)
            of "find":        drawFindIcon(it.r, fg)
            of "src-edit-block": drawEditIcon(it.r, fg)
            else:
              var lbl = it.cmd
              for (l, c) in tbBtns:
                if c == it.cmd: lbl = l
              let tw = measureText(uiFont, lbl).w
              discard drawText(uiFont, it.r.x + (it.r.w - tw) div 2, textY, lbl, fg, bg)
        of hpTab:
          let active = it.idx == app.curBuf
          var bg = barBg
          if active: bg = app.theme.chipActiveBg
          elif isHot: bg = app.theme.chipBg
          if bg != barBg: fillRounded(it.r, 8, bg)
          let fg = if active: app.theme.chipActiveFg else: app.theme.chipFg
          let b = app.buffers[it.idx]
          let nm = (if b.ed.changed: "*" else: "") & bufName(b)
          let room = it.r.w - tabCloseW - 18
          discard drawText(uiFont, it.r.x + 10, textY, fitText(uiFont, nm, room), fg, bg)
          if active or isHot:
            if hot.part == hpTabClose and hot.idx == it.idx:
              fillRounded(it.closeR, it.closeR.w div 2, app.theme.closeBg)
              drawCross(it.closeR, color(255, 255, 255), it.closeR.w div 2)
            else:
              drawCross(it.closeR, fg, it.closeR.w div 2)
        of hpMinimize, hpMaximize, hpClose:
          let bg = if isHot and it.part == hpClose: app.theme.closeBg
                   elif isHot: blend(barBg, app.theme.chipFg, 22)
                   else: blend(barBg, app.theme.chipFg, 12)  # GNOME's grey disc
          let fg = if isHot and it.part == hpClose: color(255, 255, 255)
                   else: app.theme.chipFg
          fillRounded(it.r, it.r.w div 2, bg)
          drawWindowControl(it.part, it.r, fg, isMaximized())
        else: discard
      if toolbarMenuOpen and menuRects.len > 0:
        let m0 = menuRects[0].r
        let bh = (menuRects[^1].r.y + menuRects[^1].r.h) - m0.y
        fillRect(rect(m0.x - 2, m0.y, m0.w + 4, bh + 2), app.theme.boxBg)
        for it in menuRects:
          let hover = lastMouse.x >= it.r.x and lastMouse.x < it.r.x + it.r.w and
                      lastMouse.y >= it.r.y and lastMouse.y < it.r.y + it.r.h
          let rbg = if hover: app.theme.chipActiveBg else: app.theme.boxBg
          let rfg = if hover: app.theme.chipActiveFg else: app.theme.boxFg
          fillRect(it.r, rbg)
          discard drawText(app.font, it.r.x + 8, it.r.y + 3, it.label, rfg, rbg)

    refresh()
    if app.shotPending and screenshotResult.len > 0:   # `ctl screenshot` answered
      app.shotPending = false
      app.msg = "screenshot " & screenshotResult
    if shotPath.len > 0:                   # --screenshot: once settled, then quit
      if screenshotResult.len > 0 and not app.shotPending:
        let ok = screenshotResult.startsWith("ok")
        (if ok: stdout else: stderr).writeLine screenshotResult
        if ok: app.running = false
        else: quit(1)
      elif epochTime() >= shotAt and not app.shotPending and
           screenshotResult.len == 0:
        discard requestScreenshot(shotPath)
        app.shotPending = true
        needRedraw = true

    if configNotStarted:                   # the window is up: now config.nim
      configNotStarted = false
      let pathsBefore = gExtraPaths.len
      if nativeConfigAvailable(): nativeConfigStartup(app)
      else:
        when defined(wkbVmConfig): vmConfigStartup(app)   # no nim: the VM
      if gExtraPaths.len != pathsBefore: setupExecPath()   # its addExecPath dirs
      restoreChoices(app)
      needRedraw = true
    if nativeConfigTick(app):              # a background compile finished
      restoreChoices(app)
      needRedraw = true
    if startupHooksPending and not configNotStarted and not configPending():
      startupHooksPending = false
      app.runHooks("startup")              # once, with the config's hooks in
      agendaAtStartup(app)                 # in a repo / gAgendaDir set: the agenda
      needRedraw = true

  stopControl()                          # a real quit: drop instances/<pid>
  menubarStop()
  for t in app.terminals.mitems: closePty(t.pty)
  for s in app.sessions.values: closeSession(s)
  closeFont(font)

when isMainModule:
  main()
