## The application menu bar: the [☰] menu's commands (and the header bar's
## buttons), organised as File / Edit / Review / View, shown by the system
## where it has a menu bar of its own:
##
## - Linux: exported over D-Bus (`com.canonical.dbusmenu`) and registered with
##   `com.canonical.AppMenu.Registrar`, for a global menu in the panel (Xfce's
##   appmenu plugin, KDE's, nim-globalmenu). Only while a registrar takes the
##   registration -- otherwise the header keeps its [☰].
## - macOS: the menus go in the system menu bar, after the app menu.
## - Windows: no system menu bar to use: the header keeps its [☰].
##
## The editor polls `menubarClicks` from its loop and runs the commands.

import wkbmenumodel
export wkbmenumodel

const MenuSpec* = [
  ("File", @[("Open…", "open-file"), ("Save", "save"),
             ("Save As…", "save-as"), ("Export…", "export"),
             ("-", ""), ("Quit", "quit")]),
  ("Edit", @[("Find", "find"), ("Edit source block", "src-edit-block")]),
  ("Review", @[("Accept change", "criticmarkup-accept"),
               ("Reject change", "criticmarkup-reject"),
               ("Accept all", "criticmarkup-accept-all"),
               ("Reject all", "criticmarkup-reject-all"),
               ("-", ""),
               ("Mark DONE", "criticmarkup-mark-done"),
               ("Clean DONE", "criticmarkup-clean-done")]),
  ("View", @[("Increase font", "zoom-in"), ("Decrease font", "zoom-out"),
             ("-", ""),
             ("Previous landmark", "prev-landmark"),
             ("Next landmark", "next-landmark")])]
  ## The menu bar. Edit here: the platforms all build from it.

proc buildMenus*(keysFor: proc (cmd: string): seq[string]): seq[MenuEntry] =
  ## `MenuSpec` with each command's key chords (`keysFor`, e.g. "C-x C-s").
  ## macOS has Quit in its app menu: File leaves it out there.
  for (title, items) in MenuSpec:
    var m = MenuEntry(label: title)
    for (label, cmd) in items:
      when defined(macosx):
        if cmd == "quit":
          if m.children.len > 0 and m.children[^1].label == "-":
            m.children.setLen(m.children.len - 1)
          continue
      m.children.add MenuEntry(label: label, cmd: cmd,
                               keys: if cmd.len > 0: keysFor(cmd) else: @[])
    result.add m

when defined(linux):
  import wkbdbusmenu
  proc menubarStart*(menus: seq[MenuEntry]): bool = dbusMenuStart(menus)
  proc menubarUpdate*(menus: seq[MenuEntry]) = dbusMenuUpdate(menus)
  proc menubarActive*(): bool = dbusMenuActive()
  proc menubarClicks*(): seq[string] = dbusMenuClicks()
  proc menubarStop*() = dbusMenuStop()
elif defined(macosx):
  import wkbmacmenu
  proc menubarStart*(menus: seq[MenuEntry]): bool = macMenuStart(menus)
  proc menubarUpdate*(menus: seq[MenuEntry]) = macMenuUpdate(menus)
  proc menubarActive*(): bool = macMenuActive()
  proc menubarClicks*(): seq[string] = macMenuClicks()
  proc menubarStop*() = discard
else:
  proc menubarStart*(menus: seq[MenuEntry]): bool = false
  proc menubarUpdate*(menus: seq[MenuEntry]) = discard
  proc menubarActive*(): bool = false
  proc menubarClicks*(): seq[string] = @[]
  proc menubarStop*() = discard
