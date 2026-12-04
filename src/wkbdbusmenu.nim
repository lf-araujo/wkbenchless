## The menu bar over D-Bus, for a global menu (Linux): the menus are served
## as `com.canonical.dbusmenu` at /MenuBar and registered with
## `com.canonical.AppMenu.Registrar` -- the protocol Qt, Electron and
## libdbusmenu apps use, which Xfce's and KDE's appmenu panels and
## nim-globalmenu read. On Wayland the panel pairs the registration with the
## window by its process (window ids mean nothing there).
##
## libdbus-1 is loaded at run time (no build or start-up dependency: without
## it, or without a session bus, there is simply no global menu). A thread
## owns the connection and answers the panel at once -- it opens menus with
## blocking calls -- while the editor's loop only reads the clicks
## (`dbusMenuClicks`) and whether a registrar holds the menu
## (`dbusMenuActive`). The registrar is never started by us (no auto-start):
## it is there when the panel's global menu is.

import std/[atomics, dynlib, locks, posix, sequtils, strutils]
import wkbmenumodel

const
  MenuPath = "/MenuBar"
  MenuIface = "com.canonical.dbusmenu"
  RegName = "com.canonical.AppMenu.Registrar"
  RegPath = "/com/canonical/AppMenu/Registrar"
  PropsIface = "org.freedesktop.DBus.Properties"
  IntroIface = "org.freedesktop.DBus.Introspectable"
  # libdbus message types
  MsgCall = 1.cint
  MsgReturn = 2.cint
  MsgError = 3.cint
  MsgSignal = 4.cint

type
  Iter = object
    ## DBusMessageIter: opaque, 72 bytes on 64-bit; room to spare.
    data: array[16, uint64]
  DBusErr = object
    ## DBusError: name, message, flag bits, padding.
    name, message: cstring
    bits: cuint
    pad: pointer
  Conn = pointer
  Msg = pointer

  Node = object
    ## A menu item as the panel sees it: ids are indexes into `gNodes`.
    label, cmd: string
    sep, submenu: bool
    shortcut: seq[string]
    kids: seq[int32]

var
  lib: LibHandle
  dbus_error_init: proc (e: ptr DBusErr) {.cdecl, gcsafe.}
  dbus_error_free: proc (e: ptr DBusErr) {.cdecl, gcsafe.}
  dbus_bus_get_private: proc (kind: cint; e: ptr DBusErr): Conn {.cdecl, gcsafe.}
  dbus_bus_add_match: proc (c: Conn; rule: cstring; e: ptr DBusErr) {.cdecl, gcsafe.}
  dbus_connection_set_exit_on_disconnect: proc (c: Conn; b: uint32) {.cdecl, gcsafe.}
  dbus_connection_read_write: proc (c: Conn; timeoutMs: cint): uint32 {.cdecl, gcsafe.}
  dbus_connection_pop_message: proc (c: Conn): Msg {.cdecl, gcsafe.}
  dbus_connection_send: proc (c: Conn; m: Msg; serial: ptr uint32): uint32 {.cdecl, gcsafe.}
  dbus_connection_flush: proc (c: Conn) {.cdecl, gcsafe.}
  dbus_connection_close: proc (c: Conn) {.cdecl, gcsafe.}
  dbus_connection_unref: proc (c: Conn) {.cdecl, gcsafe.}
  dbus_message_unref: proc (m: Msg) {.cdecl, gcsafe.}
  dbus_message_get_type: proc (m: Msg): cint {.cdecl, gcsafe.}
  dbus_message_get_path: proc (m: Msg): cstring {.cdecl, gcsafe.}
  dbus_message_get_interface: proc (m: Msg): cstring {.cdecl, gcsafe.}
  dbus_message_get_member: proc (m: Msg): cstring {.cdecl, gcsafe.}
  dbus_message_get_reply_serial: proc (m: Msg): uint32 {.cdecl, gcsafe.}
  dbus_message_new_method_return: proc (m: Msg): Msg {.cdecl, gcsafe.}
  dbus_message_new_error: proc (m: Msg; name, text: cstring): Msg {.cdecl, gcsafe.}
  dbus_message_new_method_call: proc (dest, path, iface, meth: cstring): Msg {.cdecl, gcsafe.}
  dbus_message_new_signal: proc (path, iface, name: cstring): Msg {.cdecl, gcsafe.}
  dbus_message_set_auto_start: proc (m: Msg; b: uint32) {.cdecl, gcsafe.}
  dbus_message_iter_init: proc (m: Msg; it: ptr Iter): uint32 {.cdecl, gcsafe.}
  dbus_message_iter_init_append: proc (m: Msg; it: ptr Iter) {.cdecl, gcsafe.}
  dbus_message_iter_get_arg_type: proc (it: ptr Iter): cint {.cdecl, gcsafe.}
  dbus_message_iter_get_basic: proc (it: ptr Iter; v: pointer) {.cdecl, gcsafe.}
  dbus_message_iter_next: proc (it: ptr Iter): uint32 {.cdecl, gcsafe.}
  dbus_message_iter_recurse: proc (it, sub: ptr Iter) {.cdecl, gcsafe.}
  dbus_message_iter_append_basic: proc (it: ptr Iter; t: cint; v: pointer): uint32 {.cdecl, gcsafe.}
  dbus_message_iter_open_container: proc (it: ptr Iter; t: cint; sig: cstring;
                                          sub: ptr Iter): uint32 {.cdecl, gcsafe.}
  dbus_message_iter_close_container: proc (it, sub: ptr Iter): uint32 {.cdecl, gcsafe.}

  conn: Conn
  thread: Thread[void]
  running, active: Atomic[bool]
  lock: Lock
  gNodes {.guard: lock.}: seq[Node]   # the menus, as last sent
  gRevision {.guard: lock.}: uint32
  gLayoutChanged {.guard: lock.}: bool
  gClicks {.guard: lock.}: seq[string]
  regSerial: uint32                    # the pending RegisterWindow call (thread)

proc loadDbus(): bool =
  lib = loadLib("libdbus-1.so.3")
  if lib == nil: return false
  template sym(v: untyped) =
    v = cast[typeof(v)](lib.symAddr(astToStr(v)))
    if v == nil: return false
  sym dbus_error_init; sym dbus_error_free
  sym dbus_bus_get_private; sym dbus_bus_add_match
  sym dbus_connection_set_exit_on_disconnect; sym dbus_connection_read_write
  sym dbus_connection_pop_message; sym dbus_connection_send
  sym dbus_connection_flush; sym dbus_connection_close; sym dbus_connection_unref
  sym dbus_message_unref; sym dbus_message_get_type; sym dbus_message_get_path
  sym dbus_message_get_interface; sym dbus_message_get_member
  sym dbus_message_get_reply_serial; sym dbus_message_new_method_return
  sym dbus_message_new_error; sym dbus_message_new_method_call
  sym dbus_message_new_signal; sym dbus_message_set_auto_start
  sym dbus_message_iter_init; sym dbus_message_iter_init_append
  sym dbus_message_iter_get_arg_type; sym dbus_message_iter_get_basic
  sym dbus_message_iter_next; sym dbus_message_iter_recurse
  sym dbus_message_iter_append_basic; sym dbus_message_iter_open_container
  sym dbus_message_iter_close_container
  true

# -- the menus as nodes ---------------------------------------------------------

proc flatten(menus: seq[MenuEntry]): seq[Node] =
  ## Node 0 is the root; every entry gets the next id, depth first.
  result.add Node(submenu: true)
  proc add(nodes: var seq[Node]; parent: int; e: MenuEntry) =
    let id = nodes.len
    var n = Node(label: e.label, cmd: e.cmd, sep: e.label == "-",
                 submenu: e.children.len > 0)
    for k in e.keys:
      let parts = chordParts(k)
      if parts.len > 0: n.shortcut = parts; break
    nodes.add n
    nodes[parent].kids.add id.int32
    for c in e.children: add(nodes, id, c)
  for m in menus: add(result, 0, m)

# -- writing arguments ----------------------------------------------------------

proc t(c: char): cint = cint(ord(c))

proc appStr(it: ptr Iter; s: string; kind = 's') =
  var c: cstring = s.cstring
  discard dbus_message_iter_append_basic(it, t(kind), addr c)

proc appI32(it: ptr Iter; v: int32) =
  var x = v
  discard dbus_message_iter_append_basic(it, t('i'), addr x)

proc appU32(it: ptr Iter; v: uint32) =
  var x = v
  discard dbus_message_iter_append_basic(it, t('u'), addr x)

proc appBool(it: ptr Iter; v: bool) =
  var x = uint32(ord(v))
  discard dbus_message_iter_append_basic(it, t('b'), addr x)

template container(it: ptr Iter; kind: char; sig: string; sub, body: untyped) =
  var subIter: Iter
  let sub = addr subIter
  discard dbus_message_iter_open_container(it, t(kind),
            (if sig.len == 0: cstring(nil) else: cstring(sig)), sub)
  body
  discard dbus_message_iter_close_container(it, sub)

proc keyName(k: string): string =
  ## A chord's key as a GDK key name, as dbusmenu shortcuts carry it.
  case k
  of "+": "plus"
  of "-": "minus"
  of "=": "equal"
  of ",": "comma"
  of ".": "period"
  of "/": "slash"
  of "<": "less"
  of ">": "greater"
  of "SPC": "space"
  of "RET": "Return"
  of "TAB": "Tab"
  of "ESC": "Escape"
  of "DEL": "Delete"
  else: k

proc propNames(n: Node): seq[string] =
  if n.sep: return @["type"]
  if n.label.len > 0: result.add "label"
  if n.submenu: result.add "children-display"
  if n.shortcut.len > 0: result.add "shortcut"

proc appProp(it: ptr Iter; n: Node; name: string) =
  ## The value of property `name` of `n`, as a variant.
  case name
  of "type":
    container(it, 'v', "s", v):
      appStr(v, "separator")
  of "label":
    container(it, 'v', "s", v):
      appStr(v, n.label.replace("_", "__"))
  of "children-display":
    container(it, 'v', "s", v):
      appStr(v, "submenu")
  of "shortcut":
    container(it, 'v', "aas", v):
      container(v, 'a', "as", outer):
        container(outer, 'a', "s", combo):
          for i, p in n.shortcut:
            appStr(combo, if i == n.shortcut.high: keyName(p) else: p)
  else: discard

proc appProps(it: ptr Iter; n: Node; wanted: seq[string]) =
  container(it, 'a', "{sv}", dict):
    for name in propNames(n):
      if wanted.len == 0 or name in wanted:
        container(dict, 'e', "", entry):
          appStr(entry, name)
          appProp(entry, n, name)

proc appItem(it: ptr Iter; nodes: seq[Node]; id: int32; depth: int32;
             wanted: seq[string]) =
  ## `(ia{sv}av)`: the item, its properties, its children to `depth` (-1 all).
  container(it, 'r', "", st):
    appI32(st, id)
    appProps(st, nodes[id], wanted)
    container(st, 'a', "v", kids):
      if depth != 0:
        for k in nodes[id].kids:
          container(kids, 'v', "(ia{sv}av)", v):
            appItem(v, nodes, k, depth - 1, wanted)

# -- reading arguments ----------------------------------------------------------

proc argType(it: ptr Iter): char = char(dbus_message_iter_get_arg_type(it))

proc readI32(it: ptr Iter): int32 =
  if argType(it) in {'i', 'u'}: dbus_message_iter_get_basic(it, addr result)
  discard dbus_message_iter_next(it)

proc readStr(it: ptr Iter): string =
  if argType(it) in {'s', 'o'}:
    var c: cstring
    dbus_message_iter_get_basic(it, addr c)
    if c != nil: result = $c
  discard dbus_message_iter_next(it)

proc readStrs(it: ptr Iter): seq[string] =
  if argType(it) == 'a':
    var sub: Iter
    dbus_message_iter_recurse(it, addr sub)
    while argType(addr sub) == 's': result.add readStr(addr sub)
  discard dbus_message_iter_next(it)

proc readI32s(it: ptr Iter): seq[int32] =
  if argType(it) == 'a':
    var sub: Iter
    dbus_message_iter_recurse(it, addr sub)
    while argType(addr sub) == 'i': result.add readI32(addr sub)
  discard dbus_message_iter_next(it)

proc str(c: cstring): string = (if c == nil: "" else: $c)

# -- serving (the thread) -------------------------------------------------------

const MenuIntrospection = """<!DOCTYPE node PUBLIC "-//freedesktop//DTD D-BUS Object Introspection 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd">
<node>
  <interface name="com.canonical.dbusmenu">
    <property name="Version" type="u" access="read"/>
    <property name="TextDirection" type="s" access="read"/>
    <property name="Status" type="s" access="read"/>
    <property name="IconThemePath" type="as" access="read"/>
    <method name="GetLayout"><arg type="i" direction="in"/><arg type="i" direction="in"/><arg type="as" direction="in"/><arg type="u" direction="out"/><arg type="(ia{sv}av)" direction="out"/></method>
    <method name="GetGroupProperties"><arg type="ai" direction="in"/><arg type="as" direction="in"/><arg type="a(ia{sv})" direction="out"/></method>
    <method name="GetProperty"><arg type="i" direction="in"/><arg type="s" direction="in"/><arg type="v" direction="out"/></method>
    <method name="Event"><arg type="i" direction="in"/><arg type="s" direction="in"/><arg type="v" direction="in"/><arg type="u" direction="in"/></method>
    <method name="EventGroup"><arg type="a(isvu)" direction="in"/><arg type="ai" direction="out"/></method>
    <method name="AboutToShow"><arg type="i" direction="in"/><arg type="b" direction="out"/></method>
    <method name="AboutToShowGroup"><arg type="ai" direction="in"/><arg type="ai" direction="out"/><arg type="ai" direction="out"/></method>
    <signal name="ItemsPropertiesUpdated"><arg type="a(ia{sv})"/><arg type="a(ias)"/></signal>
    <signal name="LayoutUpdated"><arg type="u"/><arg type="i"/></signal>
    <signal name="ItemActivationRequested"><arg type="i"/><arg type="u"/></signal>
  </interface>
  <interface name="org.freedesktop.DBus.Properties">
    <method name="Get"><arg type="s" direction="in"/><arg type="s" direction="in"/><arg type="v" direction="out"/></method>
    <method name="GetAll"><arg type="s" direction="in"/><arg type="a{sv}" direction="out"/></method>
  </interface>
  <interface name="org.freedesktop.DBus.Introspectable">
    <method name="Introspect"><arg type="s" direction="out"/></method>
  </interface>
</node>
"""
const RootIntrospection = """<!DOCTYPE node PUBLIC "-//freedesktop//DTD D-BUS Object Introspection 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd">
<node><node name="MenuBar"/></node>
"""

proc send(m: Msg) =
  if m == nil: return
  discard dbus_connection_send(conn, m, nil)
  dbus_message_unref(m)

proc menuProperty(it: ptr Iter; name: string): bool =
  ## The menu object's own properties (not an item's).
  result = true
  case name
  of "Version":
    container(it, 'v', "u", v):
      appU32(v, 3)
  of "TextDirection":
    container(it, 'v', "s", v):
      appStr(v, "ltr")
  of "Status":
    container(it, 'v', "s", v):
      appStr(v, "normal")
  of "IconThemePath":
    container(it, 'v', "as", v):
      container(v, 'a', "s", arr):
        discard
  else: result = false

proc handleCall(m: Msg) =
  let path = str(dbus_message_get_path(m))
  let iface = str(dbus_message_get_interface(m))
  let member = str(dbus_message_get_member(m))
  var args: Iter
  let hasArgs = dbus_message_iter_init(m, addr args) != 0
  let a = addr args
  var reply = dbus_message_new_method_return(m)
  var r: Iter
  dbus_message_iter_init_append(reply, addr r)
  let ri = addr r
  var ok = true
  if member == "Introspect" and iface in ["", IntroIface]:
    appStr(ri, if path == MenuPath: MenuIntrospection else: RootIntrospection)
  elif member == "Ping":
    discard
  elif path != MenuPath:
    ok = false
  elif iface == PropsIface or (iface == "" and member in ["Get", "GetAll"]):
    case member
    of "Get":
      discard readStr(a)
      ok = hasArgs and menuProperty(ri, readStr(a))
    of "GetAll":
      container(ri, 'a', "{sv}", dict):
        for name in ["Version", "TextDirection", "Status", "IconThemePath"]:
          container(dict, 'e', "", entry):
            appStr(entry, name)
            discard menuProperty(entry, name)
    else: ok = false
  elif iface in ["", MenuIface]:
    withLock lock:
      case member
      of "GetLayout":
        var parent = readI32(a)
        let depth = readI32(a)
        let wanted = readStrs(a)
        if parent < 0 or parent > gNodes.high: parent = 0
        appU32(ri, gRevision)
        appItem(ri, gNodes, parent, depth, wanted)
      of "GetGroupProperties":
        let ids = readI32s(a)
        let wanted = readStrs(a)
        container(ri, 'a', "(ia{sv})", arr):
          for id in (if ids.len == 0: toSeq(0'i32 .. gNodes.high.int32) else: ids):
            if id >= 0 and id <= gNodes.high:
              container(arr, 'r', "", st):
                appI32(st, id)
                appProps(st, gNodes[id], wanted)
      of "GetProperty":
        let id = readI32(a)
        let name = readStr(a)
        ok = id >= 0 and id <= gNodes.high and name in propNames(gNodes[id])
        if ok: appProp(ri, gNodes[id], name)
      of "Event":
        let id = readI32(a)
        let ev = readStr(a)
        if ev == "clicked" and id >= 0 and id <= gNodes.high and
           gNodes[id].cmd.len > 0:
          gClicks.add gNodes[id].cmd
      of "EventGroup":
        if argType(a) == 'a':
          var arr: Iter
          dbus_message_iter_recurse(a, addr arr)
          while argType(addr arr) == 'r':
            var st: Iter
            dbus_message_iter_recurse(addr arr, addr st)
            let id = readI32(addr st)
            let ev = readStr(addr st)
            if ev == "clicked" and id >= 0 and id <= gNodes.high and
               gNodes[id].cmd.len > 0:
              gClicks.add gNodes[id].cmd
            discard dbus_message_iter_next(addr arr)
        container(ri, 'a', "i", errs):
          discard
      of "AboutToShow":
        appBool(ri, false)
      of "AboutToShowGroup":
        container(ri, 'a', "i", upd):
          discard
        container(ri, 'a', "i", errs):
          discard
      else: ok = false
  else:
    ok = false
  if not ok:
    dbus_message_unref(reply)
    reply = dbus_message_new_error(m, "org.freedesktop.DBus.Error.UnknownMethod",
                                   cstring("no " & iface & "." & member & " at " & path))
  send(reply)

proc registerWindow() =
  ## Hand the menu to the registrar, if one runs (never start one).
  let m = dbus_message_new_method_call(RegName, RegPath, RegName, "RegisterWindow")
  if m == nil: return
  dbus_message_set_auto_start(m, 0)
  var it: Iter
  dbus_message_iter_init_append(m, addr it)
  appU32(addr it, uint32(getpid()))   # no window ids on Wayland: unique per app
  appStr(addr it, MenuPath, 'o')
  var serial: uint32
  discard dbus_connection_send(conn, m, addr serial)
  dbus_message_unref(m)
  regSerial = serial

proc handle(m: Msg) =
  case dbus_message_get_type(m)
  of MsgCall: handleCall(m)
  of MsgReturn, MsgError:
    if regSerial != 0 and dbus_message_get_reply_serial(m) == regSerial:
      regSerial = 0
      active.store(dbus_message_get_type(m) == MsgReturn)
  of MsgSignal:
    if str(dbus_message_get_member(m)) == "NameOwnerChanged":
      var it: Iter
      if dbus_message_iter_init(m, addr it) != 0:
        let name = readStr(addr it)
        discard readStr(addr it)
        let owner = readStr(addr it)
        if name == RegName:
          if owner.len > 0: registerWindow()   # a registrar (re)appeared
          else: active.store(false)            # the global menu went away
  else: discard

proc serve() {.thread.} =
  {.cast(gcsafe).}:
    registerWindow()
    dbus_connection_flush(conn)
    while running.load:
      if dbus_connection_read_write(conn, 200) == 0:
        active.store(false)                    # the bus went away
        break
      while true:
        let m = dbus_connection_pop_message(conn)
        if m == nil: break
        handle(m)
        dbus_message_unref(m)
      var changed = false
      var rev: uint32
      withLock lock:
        if gLayoutChanged:
          changed = true; rev = gRevision; gLayoutChanged = false
      if changed:
        let s = dbus_message_new_signal(MenuPath, MenuIface, "LayoutUpdated")
        if s != nil:
          var it: Iter
          dbus_message_iter_init_append(s, addr it)
          appU32(addr it, rev)
          appI32(addr it, 0)
          send(s)
      dbus_connection_flush(conn)

# -- the editor's side ------------------------------------------------------------

proc dbusMenuStart*(menus: seq[MenuEntry]): bool =
  ## Connect to the session bus and serve `menus`; false when there is no
  ## libdbus or no bus. Whether a panel shows them: `dbusMenuActive`.
  if running.load: return true
  if not loadDbus(): return false
  var err: DBusErr
  dbus_error_init(addr err)
  conn = dbus_bus_get_private(0, addr err)      # DBUS_BUS_SESSION
  if conn == nil:
    dbus_error_free(addr err)
    return false
  dbus_connection_set_exit_on_disconnect(conn, 0)   # a lost bus never quits us
  dbus_bus_add_match(conn, "type='signal',sender='org.freedesktop.DBus'," &
    "interface='org.freedesktop.DBus',member='NameOwnerChanged',arg0='" &
    RegName & "'", addr err)
  dbus_error_free(addr err)
  initLock(lock)
  withLock lock:
    gNodes = flatten(menus)
    gRevision = 1
  running.store(true)
  createThread(thread, serve)
  true

proc dbusMenuUpdate*(menus: seq[MenuEntry]) =
  ## Serve `menus` from now on (the panel is told if they changed).
  if not running.load: return
  let nodes = flatten(menus)
  withLock lock:
    if nodes != gNodes:
      gNodes = nodes
      inc gRevision
      gLayoutChanged = true

proc dbusMenuActive*(): bool =
  ## A registrar holds the menu: a global menu shows it.
  running.load and active.load

proc dbusMenuClicks*(): seq[string] =
  ## The commands chosen from the menu since the last call.
  if not running.load: return
  withLock lock:
    result = move gClicks
    gClicks = @[]

proc dbusMenuStop*() =
  if not running.load: return
  running.store(false)
  joinThread(thread)
  dbus_connection_close(conn)
  dbus_connection_unref(conn)
  active.store(false)
