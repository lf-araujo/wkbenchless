## test_headerbar -- the header bar's layout and hit-testing: buttons left,
## tabs between, [☰] and the window controls right; empty space drags; a
## tab's close button wins over the tab; edges of a frameless window resize.
##   nim c -r --hints:off src/test_headerbar.nim
import uirelays/[coords, screen]
import wkbheaderbar

let h = headerHeight(20)
doAssert h == 36                     # the user's GTK header bars
doAssert headerHeight(30) > 36       # a big font grows it
let btns = @[(cmd: "open-file", w: 30), (cmd: "save", w: 30)]

block layout_with_controls:
  let l = layoutHeader(1000, h, btns, @[120, 100, 140], 1, true, 16)
  proc find(p: HeaderPart): HeaderItem =
    for it in l.items:
      if it.part == p: return it
    doAssert false, "missing " & $p
  # window controls at the right, close outermost
  doAssert find(hpClose).r.x > find(hpMaximize).r.x
  doAssert find(hpMaximize).r.x > find(hpMinimize).r.x
  doAssert find(hpMinimize).r.x > find(hpMenu).r.x
  doAssert find(hpClose).r.x + find(hpClose).r.w == 1000 - SidePad
  doAssert find(hpClose).r.w == ControlSize and find(hpClose).r.h == ControlSize
  doAssert find(hpMaximize).r.x + ControlSize + ControlGap == find(hpClose).r.x
  doAssert find(hpMenu).r.w == IconButtonW and find(hpMenu).r.h == ButtonH
  doAssert find(hpMenu).r.y == (h - ButtonH) div 2
  # buttons first, then the three tabs, in order, before [☰]
  doAssert l.hitHeader(10, h div 2).cmd == "open-file"
  var tabs: seq[HeaderItem]
  for it in l.items:
    if it.part == hpTab: tabs.add it
  doAssert tabs.len == 3 and tabs[0].idx == 0 and tabs[2].idx == 2
  doAssert tabs[0].r.x > 70 and tabs[2].r.x + tabs[2].r.w < find(hpMenu).r.x
  # a tab's close button wins over the tab; the rest of the tab is the tab
  let t = tabs[1]
  doAssert l.hitHeader(t.closeR.x + 2, t.closeR.y + 2).part == hpTabClose
  doAssert l.hitHeader(t.closeR.x + 2, t.closeR.y + 2).idx == 1
  doAssert l.hitHeader(t.r.x + 4, t.r.y + 4).part == hpTab
  # empty bar space drags; below the bar is not the bar
  doAssert l.hitHeader(800, 2).part == hpDrag
  doAssert l.hitHeader(800, h + 1).part == hpNone

block no_controls_when_framed:
  let l = layoutHeader(1000, h, btns, @[120], 0, false, 16)
  for it in l.items: doAssert it.part notin {hpMinimize, hpMaximize, hpClose}

block overflow_arrows:
  var many: seq[int]
  for i in 0 ..< 30: many.add 150
  let l = layoutHeader(900, h, btns, many, 20, true, 16)
  var parts: seq[HeaderPart]
  var shown: seq[int]
  for it in l.items:
    parts.add it.part
    if it.part == hpTab:
      shown.add it.idx
      doAssert it.r.x + it.r.w <= l.tabsRight
  doAssert hpPrev in parts and hpNext in parts
  doAssert 20 in shown, $shown

block edges:
  doAssert resizeEdgeAt(800, 600, 2, 300) == (true, reLeft)
  doAssert resizeEdgeAt(800, 600, 799, 300) == (true, reRight)
  doAssert resizeEdgeAt(800, 600, 400, 1) == (true, reTop)
  doAssert resizeEdgeAt(800, 600, 400, 598) == (true, reBottom)
  doAssert resizeEdgeAt(800, 600, 1, 1) == (true, reTopLeft)
  doAssert resizeEdgeAt(800, 600, 10, 2) == (true, reTopLeft)     # a wide corner
  doAssert resizeEdgeAt(800, 600, 798, 598) == (true, reBottomRight)
  doAssert not resizeEdgeAt(800, 600, 400, 300).hit

block barDrag:
  var d = initBarDrag()
  doAssert d.press(100, 10, 1.0) == daNone          # a press only arms
  doAssert d.motion(102, 11) == daNone              # within the threshold
  doAssert d.motion(110, 10) == daMove              # a drag moves the window
  doAssert d.motion(140, 10) == daNone              # once
  d.release()
  # a double-click: release between the presses, as a real one has
  d = initBarDrag()
  doAssert d.press(100, 10, 5.0) == daNone
  d.release()
  doAssert d.press(101, 10, 5.25) == daToggleMaximize
  doAssert d.motion(130, 10) == daNone              # no move after it
  doAssert d.press(101, 10, 5.4) == daNone          # a third press starts afresh
  # too slow, or too far apart: two single presses
  d = initBarDrag()
  doAssert d.press(100, 10, 1.0) == daNone
  d.release()
  doAssert d.press(100, 10, 1.6) == daNone
  d = initBarDrag()
  doAssert d.press(100, 10, 1.0) == daNone
  d.release()
  doAssert d.press(200, 10, 1.1) == daNone
  # a drag is not the first half of a double-click
  d = initBarDrag()
  doAssert d.press(100, 10, 1.0) == daNone
  doAssert d.motion(120, 10) == daMove
  d.release()
  doAssert d.press(120, 10, 1.1) == daNone
  # a driver that counts clicks on the press
  d = initBarDrag()
  doAssert d.press(100, 10, 1.0, clicks = 2) == daToggleMaximize
  # released without a drag: no move later
  d = initBarDrag()
  doAssert d.press(100, 10, 1.0) == daNone
  d.release()
  doAssert d.motion(150, 10) == daNone

echo "headerbar ok"
