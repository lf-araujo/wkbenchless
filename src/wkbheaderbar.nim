## wkbheaderbar -- the header bar: the window's title bar, drawn by the editor
## (GNOME style), holding its buttons, the buffer tabs and the window controls.
##
## Layout and hit-testing only, so both stay testable without a window; the
## main loop draws from the layout and acts on `hitHeader`. A press on the
## bar's empty space moves the window, a double-click maximizes it, a right
## click opens the window menu; with the system frame gone, the window's edges
## resize it (`resizeEdgeAt`).
##
##   [icons ...]   [tab][tab][tab]  ◀ ▶        [☰]  ( _ ) ( □ ) ( × )

import uirelays/[coords, screen]

type
  HeaderPart* = enum
    hpNone,          ## below the bar
    hpDrag,          ## the bar's empty space: move / maximize / window menu
    hpButton,        ## a command button (`cmd`)
    hpTab,           ## a buffer tab (`idx`)
    hpTabClose,      ## a tab's close button (`idx`)
    hpPrev, hpNext,  ## ◀ ▶ when the tabs overflow
    hpMenu,          ## the [☰] menu
    hpMinimize, hpMaximize, hpClose   ## the window controls

  HeaderItem* = object
    part*: HeaderPart
    r*: Rect
    cmd*: string     ## hpButton: the command it runs
    idx*: int        ## hpTab / hpTabClose: the buffer
    closeR*: Rect    ## hpTab: its close button

  HeaderLayout* = object
    height*: int
    width*: int
    items*: seq[HeaderItem]
    tabsLeft*, tabsRight*: int   ## the run the tabs (or the title) sit in

  HeaderButton* = tuple[cmd: string; w: int]

const
  # The compact header bars of the user's GTK 3/4 apps (GNOME and XFCE,
  # ~/.config/gtk-{3,4}.0/gtk.css): a 36 px bar with 6 px side padding,
  # 26 px buttons (icon buttons 28 px wide), 22 px window controls with 2 px
  # margins.
  BarHeight* = 36
  SidePad* = 6
  ButtonH* = 26
  IconButtonW* = 28
  ControlSize* = 22
  ControlGap* = 4      ## between the window controls (2 px margin each)
  ResizeBorder* = FramelessResizeBorder  ## px from the edge that resize

proc headerHeight*(lineH: int): int =
  ## The bar's height: 36 px, or taller when the font's line would not fit
  ## in a button.
  max(BarHeight, lineH + BarHeight - ButtonH + 4)

proc controlSize*(height: int): int = ControlSize   ## a round window button

proc tabWindow*(widths: seq[int]; cur, avail, availWithArrows: int):
    tuple[first, last: int; arrows: bool] =
  ## Which tabs a tab bar shows. All of them when their widths (each already
  ## including its gap) fit in `avail`: no ◀ ▶. Otherwise ◀ ▶ take room
  ## (`availWithArrows` is left) and the bar shows a run of tabs that holds
  ## `cur`, as far left as it can; the arrows step to the hidden ones.
  if widths.len == 0: return (0, -1, false)
  var total = 0
  for w in widths: total += w
  if total <= avail: return (0, widths.high, false)
  let c = clamp(cur, 0, widths.high)
  var first = 0
  var span = 0
  for i in 0 .. c: span += widths[i]
  while first < c and span > availWithArrows:   # drop tabs off the left
    span -= widths[first]; inc first
  var last = c
  while last < widths.high and span + widths[last + 1] <= availWithArrows:
    inc last; span += widths[last]
  (first, last, true)

proc layoutHeader*(width, height: int; buttons: openArray[HeaderButton];
                   tabWidths: seq[int]; cur: int; windowControls: bool;
                   closeW: int; menuButton = true): HeaderLayout =
  ## Place the bar's parts. `tabWidths` are each tab's natural width (label
  ## and close button, no gap); `closeW` the close button's width inside a tab.
  ## `windowControls`: draw minimize / maximize / close (the system frame is
  ## off). `menuButton`: the [☰] (not while the system's menu bar shows the
  ## menus). A lone tab too wide for its room shrinks.
  result = HeaderLayout(height: height, width: width)
  let pad = SidePad
  let bh = max(ButtonH, height - (BarHeight - ButtonH))   # a button's height
  let by = (height - bh) div 2
  var x = pad
  for b in buttons:
    result.items.add HeaderItem(part: hpButton, r: rect(x, by, b.w, bh), cmd: b.cmd)
    x += b.w + 4
  x += 8                               # a gap before the tabs
  # right side, from the edge in: close, maximize, minimize, then [☰]
  var right = width - pad
  if windowControls:
    let cs = controlSize(height)
    let cy = (height - cs) div 2
    for part in [hpClose, hpMaximize, hpMinimize]:
      right -= cs
      result.items.add HeaderItem(part: part, r: rect(right, cy, cs, cs))
      right -= ControlGap
    right -= 8                         # set the controls apart
  if menuButton:
    let mw = IconButtonW
    right -= mw
    result.items.add HeaderItem(part: hpMenu, r: rect(right, by, mw, bh))
    right -= 8
  # the tabs, between the buttons and the right side
  const aw = 26                        # an arrow
  var widths: seq[int]
  for w in tabWidths: widths.add w + 4
  let roomAll = right - x
  let roomArrows = right - x - 2 * aw - 8
  let win = tabWindow(widths, cur, roomAll, roomArrows)
  if win.arrows:
    result.items.add HeaderItem(part: hpPrev, r: rect(right - 2 * aw - 4, by, aw, bh))
    result.items.add HeaderItem(part: hpNext, r: rect(right - aw, by, aw, bh))
  result.tabsLeft = x
  result.tabsRight = x + (if win.arrows: roomArrows else: roomAll)
  for i in win.first .. win.last:
    let avail = result.tabsRight - x
    if avail < 40 + closeW: break      # not even a stub fits
    let w = min(tabWidths[i], avail)
    result.items.add HeaderItem(part: hpTab, r: rect(x, by, w, bh), idx: i,
                                closeR: rect(x + w - closeW - 4, by + (bh - closeW) div 2,
                                             closeW, closeW))
    x += w + 4

proc inside(r: Rect; x, y: int): bool =
  x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h

proc hitHeader*(l: HeaderLayout; x, y: int): HeaderItem =
  ## What a pointer at (x, y) is on. Below the bar: hpNone; on the bar but on
  ## nothing: hpDrag. A tab's close button wins over its tab.
  if y < 0 or y >= l.height or x < 0 or x >= l.width: return HeaderItem(part: hpNone)
  for it in l.items:
    if it.part == hpTab and inside(it.closeR, x, y):
      return HeaderItem(part: hpTabClose, r: it.closeR, idx: it.idx)
    if inside(it.r, x, y): return it
  HeaderItem(part: hpDrag, r: rect(0, 0, l.width, l.height))

proc resizeEdgeAt*(width, height, x, y: int; border = ResizeBorder):
    tuple[hit: bool; edge: ResizeEdge] =
  ## The window edge or corner a pointer at (x, y) would resize from, for a
  ## frameless window. Corners take a larger square, so they are easy to grab.
  let c = border * 3
  let left = x < border
  let right = x >= width - border
  let top = y < border
  let bottom = y >= height - border
  let nearL = x < c
  let nearR = x >= width - c
  let nearT = y < c
  let nearB = y >= height - c
  if (top and nearL) or (left and nearT): return (true, reTopLeft)
  if (top and nearR) or (right and nearT): return (true, reTopRight)
  if (bottom and nearL) or (left and nearB): return (true, reBottomLeft)
  if (bottom and nearR) or (right and nearB): return (true, reBottomRight)
  if top: return (true, reTop)
  if bottom: return (true, reBottom)
  if left: return (true, reLeft)
  if right: return (true, reRight)
  (false, reBottomRight)
