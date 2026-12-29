# FigDraw + siwin backend driver. Uses siwin for window/input and FigDraw's
# atlas-backed renderer for drawing/text/images.

when defined(macosx):
  {.passC: "-Wno-incompatible-function-pointer-types".}

import std/[deques, hashes, math, monotimes, options, os, tables, times, unicode]

import pixie
import pixie/fonts
import vmath
import chroma
import bumpy

import siwin
import siwin/platforms/any/[clipboards]

import figdraw/commons
import figdraw/figrender
import figdraw/windowing/siwinshim
import figdraw/extras/systemfonts
import figdraw/common/[fontglyphs, fonttypes, fontutils, typefaces]

import ../coords, ../input, ../screen
import ./siwin_keys

when defined(linux):
  import std/importutils
  import siwin/platforms/wayland/window as siwinWayland
  import siwin/platforms/wayland/libdecor as siwinLibdecor
  import siwin/platforms/wayland/[protocol, libwayland, siwinGlobals]

type
  DrawState = object
    clipActive: bool
    clipRect: coords.Rect

  FontSlot = object
    uiFont: FigFont
    pixieFont: pixie.Font
    metrics: FontMetrics

  ImageSlot = object
    image: pixie.Image

  PixelUploadSlot = object
    key: Hash
    pixelsKey: Hash
    width, height: int
    generation: uint64

  DrawOpKind = enum
    dopFillRect
    dopLine
    dopPoint
    dopText
    dopImage
    dopPixels

  DrawOp = object
    state: DrawState
    case kind: DrawOpKind
    of dopFillRect:
      rect: coords.Rect
      fillColor: screen.Color
    of dopLine:
      x1, y1, x2, y2: int
      lineColor: screen.Color
    of dopPoint:
      px, py: int
      pointColor: screen.Color
    of dopText:
      font: screen.Font
      tx, ty: int
      text: string
      fg, bg: screen.Color
    of dopImage:
      image: screen.Image
      src, dst: coords.Rect
    of dopPixels:
      pixels: pixie.Image
      pixelsKey: Hash
      pixelsDst: coords.Rect

var
  appWindow: siwin.Window
  appGlobals: SiwinGlobals
  renderer: FigRenderer[SiwinRenderBackend]
  useAutoScale: bool
  decorationCloseRequested: bool
  eventQueue: Deque[input.Event]
  fontSlots: seq[FontSlot]
  images: seq[ImageSlot]
  drawOps: seq[DrawOp]
  stateStack: seq[DrawState]
  currentState: DrawState
  typefaceIdsByPath: Table[string, TypefaceId]
  # Text layout is CPU work; an editor redraws the same lines every frame
  # (scrolling is nothing but redraws), so lay each (font, text) out once.
  measureCache: Table[(int, string), TextExtent]
  layoutCache: Table[(int, string), GlyphArrangement]
  wheelAcc: float32           ## scroll lines not sent yet (a touchpad's fractions)
  siwinInitialized = false
  frameStarted = false
  presentationPending = false
  pixelUploadSlots: seq[PixelUploadSlot]
  roundCorners = false        ## frameless: draw the window with rounded corners
  shadowOn = false            ## the window has a margin for its drop shadow
  margin = 0                  ## that margin now (0 maximized, tiled, fullscreen)
  tiled = false               ## the compositor tiles (snaps) the window
  onEdge = false              ## the pointer is on a resize edge (cursor ours)
  appCursor = curDefault      ## the cursor the app last asked for

var shotPath = ""             ## save the next frame here (requestScreenshot)

proc figRequestScreenshot(path: string) = shotPath = path

const WindowCornerRadius = 12.0'f32   ## libadwaita's window radius, in px
const ShadowSize = 28       ## px around a frameless window for its shadow
const ShadowGrab = 10       ## of that, next to the window: grabs to resize
const ShadowBlur = 14.0'f32

proc toFigColor(c: screen.Color): chroma.Color =
  rgba(c.r, c.g, c.b, c.a).color

proc toFill(c: screen.Color): Fill =
  fill(rgba(c.r, c.g, c.b, c.a))

proc scaledF(v: int): float32 {.inline.} =
  scaled(v.float32)

proc scaledRect(r: coords.Rect): bumpy.Rect {.inline.} =
  rect(scaledF(r.x), scaledF(r.y), scaledF(r.w), scaledF(r.h))

proc currentScale(): float32 =
  if appWindow.isNil:
    return 1.0
  let scale = appWindow.inputDeviceScale()
  if scale > 0: scale else: 1.0

proc toLogicalCoord(v: float32): int =
  (v / currentScale()).round().int

proc toLogicalSize(v: int32): int =
  (v.float32 / currentScale()).round().int

proc queueEvent(e: input.Event) =
  eventQueue.addLast(e)

proc queueScroll(lines, dx: int) =
  ## A wheel event in lines. Merged into a wheel event still waiting in the
  ## queue: a touchpad fires far faster than frames render, and one frame per
  ## event left scrolling trailing behind the finger.
  if eventQueue.len > 0 and eventQueue[eventQueue.len - 1].kind == MouseWheelEvent:
    var last = addr eventQueue[eventQueue.len - 1]
    last.preciseLines += lines
    last.x += dx
    last.y = cmp(last.preciseLines, 0)
  else:
    queueEvent(input.Event(kind: MouseWheelEvent, x: dx, y: cmp(lines, 0),
                           preciseLines: lines))

proc resolveFontPath(path: string): string =
  ## An empty path means "the platform default", and for this library that is
  ## a *monospaced* font: the native drivers pick Consolas (Windows) and
  ## fontconfig's `monospace` (X11), and the apps are text editors that expect
  ## a fixed advance. So the candidate lists here are mono-only too -- a
  ## proportional fallback would silently break column arithmetic.
  ##
  ## Only `.ttf`/`.otf` are listed: pixie's `readTypeface` rejects anything
  ## else, so macOS' `.ttc` collections (Menlo, Courier) are unreachable from
  ## here, and SFNSMono.ttf is a variable font whose default instance is the
  ## too-thin Light weight.
  if path.len > 0:
    return path

  when defined(windows):
    let candidates = [
      "Consolas",
      "consola.ttf",
      "Courier New",
      "cour.ttf"
    ]
  elif defined(macosx):
    let candidates = [
      "Monaco.ttf",
      "Andale Mono.ttf",
      "Courier New.ttf",
      "DejaVuSansMono.ttf"
    ]
  else:
    let candidates = [
      "DejaVuSansMono.ttf",
      "LiberationMono-Regular.ttf",
      "NotoSansMono[wdth,wght].ttf",
      "monospace"
    ]

  for candidate in candidates:
    if fileExists(candidate):
      return candidate
    let systemPath = findSystemFontFile([candidate, splitFile(candidate).name])
    if systemPath.len > 0:
      return systemPath

  ""

proc getFontSlot(f: screen.Font): ptr FontSlot =
  let idx = f.int - 1
  if idx >= 0 and idx < fontSlots.len:
    return fontSlots[idx].addr
  nil

proc getImageSlot(img: screen.Image): ptr ImageSlot =
  let idx = img.int - 1
  if idx >= 0 and idx < images.len:
    return images[idx].addr
  nil

proc pushCurrentRenderRequest() =
  queueEvent(input.Event(kind: NoEvent))

proc handleRenderRequest() =
  # refresh() requests one window service to present the submitted frame.
  # An expose requests an application repaint, but our own presentation must
  # not request another repaint and feed an event-driven redraw loop forever.
  if presentationPending:
    presentationPending = false
  else:
    pushCurrentRenderRequest()

proc queueTextEvent(text: string) =
  var e = input.Event(kind: TextInputEvent)
  if text.len > 0:
    for i in 0 .. min(3, text.high):
      e.text[i] = text[i]
  queueEvent(e)

proc sameClip(a, b: DrawState): bool =
  a.clipActive == b.clipActive and (not a.clipActive or a.clipRect == b.clipRect)

proc applyClip(ctx: BackendContext; state: DrawState) =
  ## Open a mask for `state`'s clip (the caller pops it when the clip changes).
  ctx.beginMask(scaledRect(state.clipRect), [0.0'f32, 0.0'f32, 0.0'f32, 0.0'f32])
  ctx.endMask()

proc replayText(ctx: BackendContext; op: DrawOp) =
  let slot = getFontSlot(op.font)
  if slot.isNil or op.text.len == 0:
    return

  let key = (op.font.int, op.text)
  if key notin layoutCache:
    if layoutCache.len > 20_000: layoutCache.clear()   # bound it; refills on use
    let textBox = rect(0.0'f32, 0.0'f32, 1_000_000.0'f32, 1_000_000.0'f32)
    layoutCache[key] = typeset(
      textBox,
      [span(slot.uiFont, toFill(op.fg), op.text)],   # (fill unused: replay colours)
      hAlign = Left,
      vAlign = Top,
      minContent = false,
      wrap = false,
    )
  let layout = layoutCache[key]
  let ext = layout.bounding
  if ext.w > 0 and ext.h > 0 and op.bg.a > 0'u8:
    ctx.drawRect(
      rect(scaledF(op.tx), scaledF(op.ty), scaled(ext.w), scaled(ext.h)),
      toFigColor(op.bg),
    )

  let lcdFiltering = renderer.textLcdFiltering()
  let subpixelPositioning = renderer.textSubpixelPositioning()
  let glyphVariants = subpixelPositioning and renderer.textSubpixelGlyphVariants()

  for glyph in layout.glyphs():
    if unicode.isWhiteSpace(glyph.rune):
      continue
    var
      glyphPos = vec2(glyph.pos.x, glyph.pos.y - glyph.descent)
      subpixelShift = 0.0'f32
      subpixelVariant = 0
    if subpixelPositioning:
      let snappedX = floor(glyphPos.x)
      let fractionalX = max(0.0'f32, min(glyphPos.x - snappedX, 0.999'f32))
      glyphPos.x = snappedX
      if glyphVariants:
        subpixelVariant = toGlyphVariantSubpixelStep(fractionalX)
      else:
        subpixelShift = fractionalX

    let glyphId = glyph.hash(
      lcdFiltering = lcdFiltering,
      subpixelVariant = subpixelVariant,
    )
    renderer.ctx.setTextSubpixelShift(subpixelShift)
    if glyphId notin renderer.ctx.entries():
      let img = glyph.generateGlyph(
        lcdFiltering = lcdFiltering,
        subpixelVariant = subpixelVariant,
        force = true,
        upload = false,
      )
      if img != nil:
        renderer.ctx.putImage(glyphId, img)
    if glyphId in renderer.ctx.entries():
      renderer.ctx.drawImage(
        glyphId,
        vec2(scaledF(op.tx) + scaled(glyphPos.x), scaledF(op.ty) + scaled(glyphPos.y)),
        [rgba(op.fg.r, op.fg.g, op.fg.b, op.fg.a),
         rgba(op.fg.r, op.fg.g, op.fg.b, op.fg.a),
         rgba(op.fg.r, op.fg.g, op.fg.b, op.fg.a),
         rgba(op.fg.r, op.fg.g, op.fg.b, op.fg.a)],
        false,
      )
    renderer.ctx.setTextSubpixelShift(0.0'f32)

proc replayImage(ctx: BackendContext; op: DrawOp) =
  let slot = getImageSlot(op.image)
  if slot.isNil or slot.image.isNil:
    return
  let key = hash((op.image.int, op.src.x, op.src.y, op.src.w, op.src.h))
  if key notin ctx.entries():
    let cropped =
      if op.src.w <= 0 or op.src.h <= 0 or
         (op.src.x == 0 and op.src.y == 0 and
          op.src.w == slot.image.width and op.src.h == slot.image.height):
        slot.image
      else:
        try:
          slot.image.subImage(op.src.x, op.src.y, op.src.w, op.src.h)
        except PixieError:
          return
    ctx.putImage(key, cropped)
  ctx.drawImage(
    key,
    vec2(scaledF(op.dst.x), scaledF(op.dst.y)),
    toFigColor(color(255, 255, 255, 255)),
    vec2(scaledF(op.dst.w), scaledF(op.dst.h)),
    false,
  )

proc replayPixels(ctx: BackendContext; op: DrawOp; index: int) =
  ## One atlas slot per blit position in a frame, reused across animation frames.
  ## Content hashes avoid uploads for unchanged pictures; changed pixels update
  ## the same rectangle instead of growing the atlas for every animation frame.
  if op.pixels.isNil:
    return
  if index >= pixelUploadSlots.len:
    pixelUploadSlots.setLen(index + 1)
    pixelUploadSlots[index].key = hash(("uirelays-pixel-slot", index))
  let slot = addr pixelUploadSlots[index]
  if slot.key notin ctx.entries() or slot.width != op.pixels.width or
      slot.height != op.pixels.height:
    if slot.key in ctx.entries():
      ctx.removeAtlasEntry(slot.key)
    ctx.putImage(slot.key, op.pixels)
  elif slot.generation != ctx.atlasGeneration() or slot.pixelsKey != op.pixelsKey:
    ctx.updateImage(slot.key, op.pixels)
  slot.pixelsKey = op.pixelsKey
  slot.width = op.pixels.width
  slot.height = op.pixels.height
  slot.generation = ctx.atlasGeneration()
  ctx.drawImage(
    slot.key,
    vec2(scaledF(op.pixelsDst.x), scaledF(op.pixelsDst.y)),
    toFigColor(color(255, 255, 255, 255)),
    vec2(scaledF(op.pixelsDst.w), scaledF(op.pixelsDst.h)),
    false,
  )

proc renderQueuedOps() =
  if appWindow.isNil or appWindow.closed or renderer.isNil:
    return
  renderer.beginFrame()
  let frameSize = appWindow.logicalSize()
  renderer.ctx.beginFrame(
    frameSize.scaled(),
    clearMain = true,
    clearMainColor = rgba(0, 0, 0, 0).color,
  )
  let ctx: BackendContext = renderer.ctx
  ctx.saveTransform()
  ctx.scale(ctx.pixelScale)
  # A frameless window draws its own rounded corners, like a GTK 4 window: the
  # whole frame is masked to a rounded rect, the transparent clear shows
  # through outside it. Square when maximized or fullscreen.
  let rounded = roundCorners and not appWindow.maximized and
                not appWindow.fullscreen and not tiled
  let m = margin.float32
  let cw = scaled(frameSize.x - 2 * m)
  let ch = scaled(frameSize.y - 2 * m)
  let r = scaled(WindowCornerRadius)
  if m > 0:
    # the drop shadow: a soft dark blur under the window, a little lower
    ctx.translate(vec2(scaled(m), scaled(m)))
    let blur = scaled(ShadowBlur)
    let pad = round(1.5'f32 * blur)
    let box = rect(0.0'f32, scaled(2.0'f32), cw, ch)
    ctx.drawRoundedRectSdf(
      rect = rect(box.x - pad, box.y - pad, box.w + 2 * pad, box.h + 2 * pad),
      color = rgba(0, 0, 0, 80).color,
      radii = [r, r, r, r],
      mode = SdfMode.sdfModeDropShadow,
      factor = blur,
      spread = 0.0'f32,
      shapeSize = box.wh,
    )
  if rounded:
    ctx.beginRectMask(rect(0.0'f32, 0.0'f32, cw, ch), [r, r, r, r])
  # A mask per op made every frame thousands of stencil passes (nearly every
  # op is clipped to its pane): open one only where the clip changes.
  var open = DrawState()
  var pixelIndex = 0
  for op in drawOps:
    if not sameClip(op.state, open):
      if open.clipActive: ctx.popMask()
      if op.state.clipActive: applyClip(ctx, op.state)
      open = op.state
    case op.kind
    of dopFillRect:
      ctx.drawRect(scaledRect(op.rect), toFigColor(op.fillColor))
    of dopLine:
      let dx = scaledF(op.x2 - op.x1)
      let dy = scaledF(op.y2 - op.y1)
      let length = hypot(dx, dy)
      if length > 0.0:
        ctx.saveTransform()
        ctx.translate(vec2(scaledF(op.x1), scaledF(op.y1)))
        ctx.rotate(arctan2(dy, dx))
        ctx.drawRect(
          rect(0.0'f32, -scaled(0.5'f32), length, scaled(1.0'f32)),
          toFigColor(op.lineColor),
        )
        ctx.restoreTransform()
    of dopPoint:
      ctx.drawRect(
        rect(scaledF(op.px), scaledF(op.py), scaled(1.0'f32), scaled(1.0'f32)),
        toFigColor(op.pointColor),
      )
    of dopText:
      replayText(ctx, op)
    of dopImage:
      replayImage(ctx, op)
    of dopPixels:
      replayPixels(ctx, op, pixelIndex)
      inc pixelIndex
  if open.clipActive: ctx.popMask()
  if rounded: ctx.popRectMask()
  ctx.restoreTransform()
  ctx.endFrame()
  if shotPath.len > 0:
    # Read the frame back before it is presented (GL draws to the back buffer
    # until the swap), without the shadow margin around the window.
    let path = shotPath
    shotPath = ""
    try:
      let img = renderer.takeOneFrameScreenshot(
        rect(scaled(m), scaled(m), cw, ch))
      img.writeFile(path)
      screenshotResult = "ok: " & path & " (" & $img.width & "x" & $img.height & ")"
    except CatchableError as err:
      screenshotResult = "error: " & err.msg
  renderer.endFrame()
  drawOps.setLen(0)

proc deferDecorationClose(window: siwin.Window) =
  ## siwin's libdecor `close` callback releases the window on the spot, but
  ## libdecor calls it from inside its own pointer_button handler and then
  ## commits the frame through siwin's `commit` callback: on the surface just
  ## destroyed, a nil deref that segfaults every click on the title bar's close
  ## button. libdecor reads the callbacks through a pointer to this per-window
  ## struct, so replace `close` with a request `pumpWindowStep` honors once
  ## libdecor has returned. (Not `m_closed`: the pump stops stepping a closed
  ## window, so nothing would ever finish the close.)
  when defined(linux):
    if window of WindowWayland:
      privateAccess WindowWayland
      let wl = WindowWayland(window)
      if wl.useLibdecor:
        wl.libdecorFrameIface.close =
          proc(frame: LibdecorFrame; userData: pointer) {.cdecl.} =
            decorationCloseRequested = true

proc edgeAt(x, y: int): tuple[hit, outside: bool; edge: ResizeEdge] =
  ## Whether a pointer at surface position (x, y) is on a frameless window's
  ## resize edge -- the shadow margin's grab band, or the `FramelessResizeBorder`
  ## px just inside the window -- and the edge it resizes from. `outside`: on
  ## the margin, so the driver handles a press there (inside, the app does;
  ## same geometry as its own test). The rest of the shadow lets clicks
  ## through (the input region).
  result = (false, false, reBottomRight)
  if appWindow.isNil or not roundCorners or appWindow.maximized or
     appWindow.fullscreen: return
  let size = appWindow.logicalSize()
  let w = size.x.round().int - 2 * margin   # the window, without its shadow
  let h = size.y.round().int - 2 * margin
  let xi = x - margin
  let yi = y - margin
  const b = FramelessResizeBorder
  const c = 3 * b                           # corners: generous squares
  let left = xi < b
  let right = xi >= w - b
  let top = yi < b
  let bottom = yi >= h - b
  if not (left or right or top or bottom): return
  let nearL = xi < c
  let nearR = xi >= w - c
  let nearT = yi < c
  let nearB = yi >= h - c
  let edge =
    if nearT and nearL: reTopLeft
    elif nearT and nearR: reTopRight
    elif nearB and nearL: reBottomLeft
    elif nearB and nearR: reBottomRight
    elif top: reTop
    elif bottom: reBottom
    elif left: reLeft
    else: reRight
  result = (true, xi < 0 or yi < 0 or xi >= w or yi >= h, edge)

proc edgeCursor(e: ResizeEdge): BuiltinCursor =
  case e
  of reLeft, reRight: BuiltinCursor.sizeHorizontal
  of reTop, reBottom: BuiltinCursor.sizeVertical
  of reTopLeft: BuiltinCursor.sizeTopLeft
  of reTopRight: BuiltinCursor.sizeTopRight
  of reBottomLeft: BuiltinCursor.sizeBottomLeft
  of reBottomRight: BuiltinCursor.sizeBottomRight

when defined(linux):
  var shapeDevice: Wp_cursor_shape_device_v1   ## ours (siwin keeps its own private)
  var shapeShown: tuple[serial: uint32; shape: `Wp_cursor_shape_device_v1 / Shape`]

proc showCursor(b: BuiltinCursor) =
  ## Put cursor `b` on the window. siwin's Wayland `cursor=` is a stub (it
  ## only ever sets the default shape, on pointer enter): there, ask the
  ## compositor for the shape ourselves (cursor-shape-v1), against the
  ## pointer's enter serial, and only when it changes.
  appWindow.cursor = Cursor(kind: siwin.CursorKind.builtin, builtin: b)
  when defined(linux):
    if not (appWindow of WindowWayland): return
    privateAccess WindowWayland
    let wl = WindowWayland(appWindow)
    let g = wl.globals
    if g == nil or g.cursorShapeManager == nil or g.seat_pointer == nil: return
    if shapeDevice == nil:
      shapeDevice = g.cursorShapeManager.get_pointer(g.seat_pointer)
    type S = `Wp_cursor_shape_device_v1 / Shape`
    let shape = case b
      of BuiltinCursor.text: S.text
      of BuiltinCursor.wait, BuiltinCursor.arrowWait: S.wait
      of BuiltinCursor.cross: S.crosshair
      of BuiltinCursor.pointingHand: S.pointer
      of BuiltinCursor.grab: S.grab
      of BuiltinCursor.sizeAll: S.all_resize
      of BuiltinCursor.sizeHorizontal: S.ew_resize
      of BuiltinCursor.sizeVertical: S.ns_resize
      of BuiltinCursor.sizeTopLeft: S.nw_resize
      of BuiltinCursor.sizeTopRight: S.ne_resize
      of BuiltinCursor.sizeBottomLeft: S.sw_resize
      of BuiltinCursor.sizeBottomRight: S.se_resize
      else: S.default
    # (siwin resets to the default on every enter, with a new serial)
    if shapeShown == (wl.enterSerial, shape): return
    shapeShown = (wl.enterSerial, shape)
    shapeDevice.set_shape(wl.enterSerial, shape)

proc figSetCursor(c: screen.CursorKind)
proc figWindowOp(op: WindowOp; edge: ResizeEdge): bool

proc applyWindowGeometry() =
  ## Tell the compositor where the window is inside its surface (the shadow
  ## is not part of it: snapping, tiling and placement use the window), and
  ## let clicks on the outer shadow through to what is below.
  when defined(linux):
    if not shadowOn or appWindow.isNil: return
    privateAccess WindowWayland
    let wl = WindowWayland(appWindow)
    let size = appWindow.logicalSize()
    let w = size.x.round().int32
    let h = size.y.round().int32
    let m = margin.int32
    if w <= 2 * m or h <= 2 * m: return
    wl.xdgSurface.set_window_geometry(m, m, w - 2 * m, h - 2 * m)
    let g = max(0'i32, m - ShadowGrab)
    let sc = currentScale()
    appWindow.setInputRegion(vec2(g.float32 * sc, g.float32 * sc),
                             vec2((w - 2 * g).float32 * sc, (h - 2 * g).float32 * sc))

proc installShadow(window: siwin.Window) =
  ## A frameless Wayland window draws its own drop shadow in a margin around
  ## it. The compositor sizes the window (configure) without it: hook the
  ## configure to add the margin to the surface, and drop it while the
  ## window is maximized, tiled or fullscreen.
  when defined(linux):
    if not (window of WindowWayland): return
    privateAccess WindowWayland
    let wl = WindowWayland(window)
    if wl.useLibdecor or wl.xdgToplevel == nil or wl.xdgSurface == nil: return
    let cb = cast[ptr `Xdg_toplevel / Callbacks`](wl.xdgToplevel.proxy.raw.impl)
    let inner = cb.configure
    if inner == nil: return
    cb.configure = proc(width, height: int32; states: Wl_array) =
      var flat = false
      var isTiled = false
      for st in states.toSeq(`Xdg_toplevel / State`):
        case st
        of `Xdg_toplevel / State`.maximized, `Xdg_toplevel / State`.fullscreen:
          flat = true
        of `Xdg_toplevel / State`.tiled_left, `Xdg_toplevel / State`.tiled_right,
           `Xdg_toplevel / State`.tiled_top, `Xdg_toplevel / State`.tiled_bottom:
          isTiled = true
        else: discard
      tiled = isTiled
      let m = if flat or isTiled: 0'i32 else: ShadowSize.int32
      let grow = 2 * (m - margin.int32)
      margin = m
      if width > 0 and height > 0:
        inner(width + 2 * m, height + 2 * m, states)
      else:
        # the compositor leaves the size to us: keep the window, resize the
        # surface for the new margin
        if grow != 0:
          let size = wl.logicalSize()
          inner(int32(size.x.round()) + grow, int32(size.y.round()) + grow, states)
        else:
          inner(width, height, states)
      applyWindowGeometry()
    shadowOn = true

proc figCreateWindow(layout: var ScreenLayout; icon: pointer; iconLen: int) =
  # MaxWindowWidth/MaxWindowHeight arrive as negative sizes. Neither backend
  # is available to test against here, so this driver does the safe half of
  # the contract: it substitutes a sane size instead of handing a negative one
  # to the toolkit. The window is then merely large, not maximized -- wiring
  # that up is a one-liner once the backend's own maximize can be verified.
  if layout.width < 0: layout.width = 1024
  if layout.height < 0: layout.height = 768
  roundCorners = layout.frameless
  if not siwinInitialized:
    # siwin takes the X11 WM_CLASS / Wayland app_id from the window's initial
    # title, so open it under the program's own name (as the X11 driver sets
    # WM_CLASS): docks match that to the .desktop entry's StartupWMClass.
    # The app sets its real title right after.
    let appName = block:
      let n = getAppFilename().extractFilename.changeFileExt("")
      if n.len > 0: n else: "uirelays"
    # OpenGL needs the window (its context current) before the renderer, which
    # queries GL limits as it starts; Vulkan creates the renderer first and
    # hands it to the window (figdraw's own siwin examples do the same).
    when UseVulkanBackend:
      renderer = newFigRenderer(atlasSize = 1024, backendState = SiwinRenderBackend())
      appWindow = newSiwinWindow(
        renderer,
        size = ivec2(layout.width.int32, layout.height.int32),
        fullscreen = layout.fullScreen,
        frameless = layout.frameless,
        transparent = layout.frameless,   # its corners are see-through
        title = appName,
      )
    else:
      appWindow = newSiwinWindow(
        size = ivec2(layout.width.int32, layout.height.int32),
        fullscreen = layout.fullScreen,
        frameless = layout.frameless,
        transparent = layout.frameless,   # its corners are see-through
        title = appName,
      )
      renderer = newFigRenderer(atlasSize = 1024, backendState = SiwinRenderBackend())
    deferDecorationClose(appWindow)
    if layout.frameless: installShadow(appWindow)
    useAutoScale = appWindow.configureUiScale()
    appGlobals = sharedSiwinGlobals()
    renderer.setupBackend(appWindow)
    appWindow.eventsHandler = WindowEventsHandler(
      onClose: proc(e: CloseEvent) =
        queueEvent(input.Event(kind: WindowCloseEvent)),
      onRender: proc(e: RenderEvent) =
        handleRenderRequest(),
      onResize: proc(e: ResizeEvent) =
        appWindow.refreshUiScale(useAutoScale)
        let scale = currentScale().round().int
        queueEvent(input.Event(
          kind: WindowMetricsEvent,
          x: toLogicalSize(e.size.x) - 2 * margin,
          y: toLogicalSize(e.size.y) - 2 * margin,
          scaleX: scale,
          scaleY: scale,
          uiScale: 100,
        )),
      onStateBoolChanged: proc(e: StateBoolChangedEvent) =
        case e.kind
        of siwin.StateBoolChangedEventKind.focus:
          queueEvent(input.Event(
            kind: if e.value: WindowFocusGainedEvent else: WindowFocusLostEvent
          ))
        else:
          discard,
      onKey: proc(e: KeyEvent) =
        queueEvent(input.Event(
          kind: if e.pressed: KeyDownEvent else: KeyUpEvent,
          key: translateKey(e.key),
          mods: translateMods(e.modifiers),
        )),
      onTextInput: proc(e: siwin.TextInputEvent) =
        queueTextEvent(e.text),
      onMouseMove: proc(e: siwin.MouseMoveEvent) =
        let x = toLogicalCoord(e.pos.x)
        let y = toLogicalCoord(e.pos.y)
        let edge = edgeAt(x, y)
        if edge.hit:
          # the window manager's resize cursor over the edge, as on a framed
          # window; inside the window the app still sees the move
          onEdge = true
          showCursor(edgeCursor(edge.edge))
          if edge.outside: return
        elif onEdge:
          onEdge = false
          figSetCursor(appCursor)
        queueEvent(input.Event(
          kind: MouseMoveEvent,
          x: x - margin,
          y: y - margin,
        )),
      onMouseButton: proc(e: siwin.MouseButtonEvent) =
        let x = toLogicalCoord(e.window.mouse.pos.x)
        let y = toLogicalCoord(e.window.mouse.pos.y)
        let edge = edgeAt(x, y)
        if edge.outside:
          if e.pressed and e.button == siwin.MouseButton.left:
            discard figWindowOp(woResize, edge.edge)
          return
        queueEvent(input.Event(
          kind: if e.pressed: MouseDownEvent else: MouseUpEvent,
          x: x - margin,
          y: y - margin,
          button: translateButton(e.button),
          clicks: 1,
        )),
      onClick: proc(e: siwin.ClickEvent) =
        if eventQueue.len > 0:
          var last = eventQueue.popLast()
          if last.kind == MouseDownEvent or last.kind == MouseUpEvent:
            last.clicks = if e.double: 2 else: 1
          eventQueue.addLast(last),
      onScroll: proc(e: siwin.ScrollEvent) =
        # siwin reports notches: 1 a wheel click, fractions from a touchpad.
        # Count lines (3 a notch, the editor's wheel step) and carry what is
        # left over, so a touchpad's small steps add up to one-line scrolls
        # instead of each rounding to nothing. siwin's sign is positive =
        # down (Wayland's axis value, X11's button 5); uirelays' is positive =
        # up, so negate -- the compositor has already applied each device's
        # natural-scrolling setting.
        wheelAcc -= e.delta * 3
        let lines = wheelAcc.int            # truncates toward 0
        wheelAcc -= lines.float32
        let dx = e.deltaX.round().int
        if lines != 0 or dx != 0: queueScroll(lines, dx),
    )
    appWindow.firstStep()
    siwinInitialized = true
    frameStarted = true

  appWindow.refreshUiScale(useAutoScale)
  let size = appWindow.logicalSize()
  layout.width = size.x.round().int - 2 * margin
  layout.height = size.y.round().int - 2 * margin
  # FigDraw already rasterizes at the window's scale, fractional values
  # included, so the app draws in logical units and enlarges nothing.
  layout.scaleX = currentScale().round().int
  layout.scaleY = currentScale().round().int
  layout.uiScale = 100

proc figGetWindowLayout(): ScreenLayout =
  if appWindow.isNil:
    return ScreenLayout(scaleX: 1, scaleY: 1, uiScale: 100)
  let size = appWindow.logicalSize()
  let scale = currentScale().round().int
  ScreenLayout(width: size.x.round().int - 2 * margin,
               height: size.y.round().int - 2 * margin,
               scaleX: scale, scaleY: scale, uiScale: 100)

proc figRefresh() =
  if appWindow.isNil or appWindow.closed:
    drawOps.setLen(0)
    return
  renderQueuedOps()
  presentationPending = true
  appWindow.redraw()

proc figSaveState() =
  stateStack.add currentState

proc figRestoreState() =
  if stateStack.len > 0:
    currentState = stateStack.pop()
  else:
    currentState = DrawState()

proc figSetClipRect(r: coords.Rect) =
  currentState.clipActive = true
  currentState.clipRect = r

proc figOpenFont(path: string; size: int; style: FontStyles;
                 metrics: var FontMetrics): screen.Font =
  # `style` is accepted and ignored: pixie draws the typeface in the file it
  # was handed and has nothing to synthesize a bold or an italic cut with, so
  # styled text comes out upright here. Picking a sibling file -- the
  # `-Bold.ttf` next to the `-Regular.ttf` -- is the way to fix that, once
  # there is a machine to try it on.
  let resolvedPath = resolveFontPath(path)
  if resolvedPath.len == 0:
    return screen.Font(0)
  let typefaceId =
    if resolvedPath in typefaceIdsByPath:
      typefaceIdsByPath[resolvedPath]
    else:
      try:
        let id = loadTypeface(resolvedPath)
        typefaceIdsByPath[resolvedPath] = id
        id
      except PixieError:
        return screen.Font(0)
  let uiFont = FigFont(typefaceId: typefaceId, size: size.float32)
  let (_, pf) = convertFont(uiFont)
  metrics.ascent = round(pf.typeface.ascent * pf.scale).int
  metrics.descent = round(pf.typeface.descent * pf.scale).int
  metrics.lineHeight = round(
    if pf.lineHeight > 0: pf.lineHeight else: pf.defaultLineHeight()
  ).int
  fontSlots.add FontSlot(uiFont: uiFont, pixieFont: pf, metrics: metrics)
  screen.Font(fontSlots.len)

proc figCloseFont(f: screen.Font) =
  discard f

proc figMeasureText(f: screen.Font; text: string): TextExtent =
  let slot = getFontSlot(f)
  if slot.isNil or text.len == 0:
    return
  let key = (f.int, text)
  measureCache.withValue(key, hit):
    return hit[]
  if measureCache.len > 20_000: measureCache.clear()
  let bounds = slot.pixieFont.typeset(text).layoutBounds()
  result = TextExtent(w: ceil(bounds.x).int, h: ceil(bounds.y).int)
  measureCache[key] = result

proc figDrawText(f: screen.Font; x, y: int; text: string;
                 fg, bg: screen.Color): TextExtent =
  result = figMeasureText(f, text)
  drawOps.add DrawOp(
    kind: dopText,
    state: currentState,
    font: f,
    tx: x,
    ty: y,
    text: text,
    fg: fg,
    bg: bg,
  )

proc figRenderText(f: screen.Font; text: string; fg: screen.Color;
                   pixels: var seq[uint32]): TextExtent =
  ## Pixie fills the run into an image of its own, premultiplied as the
  ## pixels `renderText` hands out are.
  pixels.setLen 0
  let slot = getFontSlot(f)
  if slot.isNil or slot.pixieFont.isNil or text.len == 0:
    return
  let size = figMeasureText(f, text)
  if size.w <= 0 or size.h <= 0:
    return
  let font = slot.pixieFont.copy()
  font.paint = toFigColor(fg)
  let image = newImage(size.w, size.h)
  try:
    image.fillText(font.typeset(text))
  except PixieError:
    return
  pixels.setLen size.w * size.h
  for i, c in image.data:
    pixels[i] = (c.a.uint32 shl 24) or (c.r.uint32 shl 16) or
                (c.g.uint32 shl 8) or c.b.uint32
  result = size

proc figGetFontMetrics(f: screen.Font): FontMetrics =
  let slot = getFontSlot(f)
  if not slot.isNil:
    result = slot.metrics

proc figFillRect(r: coords.Rect; color: screen.Color) =
  drawOps.add DrawOp(kind: dopFillRect, state: currentState, rect: r, fillColor: color)

proc figDrawLine(x1, y1, x2, y2: int; color: screen.Color) =
  drawOps.add DrawOp(
    kind: dopLine,
    state: currentState,
    x1: x1, y1: y1, x2: x2, y2: y2,
    lineColor: color,
  )

proc figDrawPoint(x, y: int; color: screen.Color) =
  drawOps.add DrawOp(kind: dopPoint, state: currentState, px: x, py: y, pointColor: color)

proc figLoadImage(path: string): screen.Image =
  try:
    images.add ImageSlot(image: pixie.readImage(path))
    screen.Image(images.len)
  except PixieError:
    screen.Image(0)

proc figFreeImage(img: screen.Image) =
  let idx = img.int - 1
  if idx >= 0 and idx < images.len:
    images[idx].image = nil

proc figDrawImage(img: screen.Image; src, dst: coords.Rect) =
  if img == screen.Image(0):
    return
  drawOps.add DrawOp(kind: dopImage, state: currentState, image: img, src: src, dst: dst)

proc figImageSize(img: screen.Image): tuple[w, h: int] =
  ## Without this a caller can crop a picture but cannot ask for all of it,
  ## because "all of it" is a rectangle in the picture's own pixels and it had
  ## no way to learn how many there are.
  let slot = getImageSlot(img)
  if slot.isNil or slot.image.isNil: (0, 0)
  else: (slot.image.width, slot.image.height)

proc queueRGBA(pixels: ptr UncheckedArray[uint32]; w, h, stride: int;
               dst: coords.Rect; format: RGBAFormat): bool =
  if pixels == nil or w <= 0 or h <= 0 or dst.w <= 0 or dst.h <= 0:
    return false
  # Deferred replay owns a copy; the caller may reuse its buffer on return.
  var img = pixie.newImage(w, h)
  var key = hash((w, h, format))
  for y in 0 ..< h:
    for x in 0 ..< w:
      let p = pixels[y * stride + x]
      img.data[y * w + x] = rgbx(uint8((p shr 16) and 0xFF),
                                uint8((p shr 8) and 0xFF),
                                uint8(p and 0xFF),
                                if format == RGBAFormat.argbPremultiplied: uint8(p shr 24) else: 255'u8)
      key = key !& hash(p)
  drawOps.add DrawOp(kind: dopPixels, state: currentState,
                    pixels: img, pixelsKey: !$key, pixelsDst: dst)
  true

proc figDrawRGBA(pixels: ptr UncheckedArray[uint32]; w, h: int;
                 dst: coords.Rect; format: RGBAFormat): bool =
  queueRGBA(pixels, w, h, w, dst, format)

proc figBlitRGBA(pixels: ptr UncheckedArray[uint32]; w, h: int;
                 dst: coords.Rect; format: RGBAFormat): bool =
  if pixels == nil or w <= 0 or h <= 0 or dst.w <= 0 or dst.h <= 0:
    return false
  # Preserve blitRGBA's clipping-only contract, including the source stride.
  let cw = min(w, dst.w)
  let ch = min(h, dst.h)
  queueRGBA(pixels, cw, ch, w, coords.rect(dst.x, dst.y, cw, ch), format)


proc figSetCursor(c: screen.CursorKind) =
  appCursor = c
  if appWindow.isNil or appWindow.closed or onEdge:
    return
  showCursor(case c
    of curDefault, curArrow: BuiltinCursor.arrow
    of curIbeam: BuiltinCursor.text
    of curWait: BuiltinCursor.wait
    of curCrosshair: BuiltinCursor.cross
    of curHand: BuiltinCursor.pointingHand
    of curSizeNS: BuiltinCursor.sizeVertical
    of curSizeWE: BuiltinCursor.sizeHorizontal)

proc figWindowOp(op: WindowOp; edge: ResizeEdge): bool =
  ## Header-bar requests, handed to the compositor / window manager (it moves
  ## and resizes, so snapping and tiling work as for any window). Called while
  ## the pointer press that started it is still current: Wayland checks it.
  if appWindow.isNil or not appWindow.opened: return false
  result = true
  case op
  of woMove: appWindow.startInteractiveMove(none Vec2)
  of woResize:
    let e = case edge
      of reLeft: Edge.left
      of reRight: Edge.right
      of reTop: Edge.top
      of reBottom: Edge.bottom
      of reTopLeft: Edge.topLeft
      of reTopRight: Edge.topRight
      of reBottomLeft: Edge.bottomLeft
      of reBottomRight: Edge.bottomRight
    appWindow.startInteractiveResize(e, none Vec2)
  of woMinimize: appWindow.minimized = true
  of woToggleMaximize: appWindow.maximized = not appWindow.maximized
  of woClose: queueEvent(input.Event(kind: WindowCloseEvent))
  of woMenu: appWindow.showWindowMenu(none Vec2)

proc figIsMaximized(): bool =
  not appWindow.isNil and appWindow.maximized

proc figSetWindowTitle(title: string) =
  if not appWindow.isNil and appWindow.opened:
    appWindow.title = title

var lastPutText: string   ## what we last put on the clipboard

proc figGetClipboardText(): string =
  ## The clipboard's text. On Wayland, siwin reads "" for our own selection
  ## until the compositor offers it back to us -- GNOME may not do that for a
  ## while -- so a copy then paste in this window (vim's `yy` `p`) got nothing.
  ## Then the text we put is the answer; another app's copy comes with a real
  ## offer and is read as usual.
  if appWindow.isNil: return ""
  result = appWindow.clipboard.text
  if result.len == 0: result = lastPutText

proc figPutClipboardText(text: string) =
  if not appWindow.isNil:
    appWindow.clipboard.text = text
    lastPutText = text

proc pumpWindowEvents() =
  if not appWindow.isNil and appWindow.opened:
    if decorationCloseRequested:
      decorationCloseRequested = false
      appWindow.close()
      return
    discard appGlobals.pollEvents()
    appWindow.serviceWindow()

proc figPollEvent(e: var input.Event; flags: set[InputFlag]): bool =
  discard flags
  if eventQueue.len == 0:
    pumpWindowEvents()
  if eventQueue.len == 0:
    return false
  e = eventQueue.popFirst()
  true

proc figWaitEvent(e: var input.Event; timeoutMs: int; flags: set[InputFlag]): bool =
  let deadline = getMonoTime() + initDuration(milliseconds = max(timeoutMs, 0))
  if figPollEvent(e, flags):
    return true
  while not appWindow.isNil and appWindow.opened:
    let remaining =
      if timeoutMs < 0: high(Duration)
      else: deadline - getMonoTime()
    if timeoutMs >= 0 and remaining.inNanoseconds <= 0:
      return false
    let activity = appGlobals.waitEvents(remaining)
    if appWindow.opened:
      appWindow.serviceWindow()
    if eventQueue.len > 0:
      e = eventQueue.popFirst()
      return true
    if activity == eventTimeout:
      return false
  false

proc figGetTicks(): int =
  (epochTime() * 1000).int

proc figDelay(ms: int) =
  os.sleep(ms)

proc figShutdown() =
  if not appWindow.isNil and appWindow.opened:
    close(appWindow)
  appWindow = nil
  appGlobals = nil
  renderer = nil
  eventQueue.clear()
  drawOps.setLen(0)
  stateStack.setLen(0)
  currentState = DrawState()
  fontSlots.setLen(0)
  images.setLen(0)
  typefaceIdsByPath.clear()
  pixelUploadSlots.setLen(0)
  siwinInitialized = false
  frameStarted = false
  presentationPending = false

proc initFigDrawSiwinDriver*() =
  screenshotRelay = figRequestScreenshot
  windowRelays = WindowRelays(
    createWindow: figCreateWindow,
    getWindowLayout: figGetWindowLayout,
    refresh: figRefresh,
    saveState: figSaveState,
    restoreState: figRestoreState,
    setClipRect: figSetClipRect,
    setCursor: figSetCursor,
    setWindowTitle: figSetWindowTitle,
    windowOp: figWindowOp,
    isMaximized: figIsMaximized,
  )
  fontRelays = FontRelays(
    openFont: figOpenFont,
    closeFont: figCloseFont,
    getFontMetrics: figGetFontMetrics,
    measureText: figMeasureText,
    drawText: figDrawText,
    renderText: figRenderText,
  )
  drawRelays = DrawRelays(
    fillRect: figFillRect,
    drawLine: figDrawLine,
    drawPoint: figDrawPoint,
    loadImage: figLoadImage,
    freeImage: figFreeImage,
    drawImage: figDrawImage,
    imageSize: figImageSize,
    blitRGBA: figBlitRGBA,
    drawRGBA: figDrawRGBA,
  )
  inputRelays = InputRelays(
    pollEvent: figPollEvent,
    waitEvent: figWaitEvent,
    getTicks: figGetTicks,
    sleep: figDelay,
    shutdown: figShutdown,
  )
  clipboardRelays = ClipboardRelays(
    getText: figGetClipboardText,
    putText: figPutClipboardText,
  )
